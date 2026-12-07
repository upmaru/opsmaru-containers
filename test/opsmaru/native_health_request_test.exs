defmodule Opsmaru.Containers.Native.HealthRequestTest do
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native.{HealthRequest, Target, Translate}

  @image %{
    "Config" => %{
      "Healthcheck" => %{
        "Test" => ["CMD-SHELL", "check"],
        "Interval" => 2_000_000,
        "StartInterval" => 3_000_000,
        "Retries" => 3
      }
    }
  }

  @translated %{
    spec: %{"version" => 2, "dns" => %{"upstreams" => []}, "mounts" => []},
    docker: %{"Config" => %{"Hostname" => "fixture"}}
  }

  test "health settings inherit by field and preserve other V2 components" do
    body = %{"Healthcheck" => %{"test" => [], "interval" => 0, "Timeout" => 1_000_000}}
    assert {:ok, plan} = HealthRequest.prepare(body, "1.57")
    assert {:ok, translated} = HealthRequest.apply(@translated, plan, @image, verified_shim())

    assert translated.spec == %{
             "version" => 2,
             "dns" => %{"upstreams" => []},
             "mounts" => [],
             "healthcheck" => %{
               "test" => ["CMD-SHELL", "check"],
               "interval" => 2_000_000,
               "start_interval" => 3_000_000,
               "timeout" => 1_000_000,
               "retries" => 3
             }
           }

    assert translated.docker["Config"] == %{
             "Hostname" => "fixture",
             "Healthcheck" => %{
               "Test" => ["CMD-SHELL", "check"],
               "Interval" => 2_000_000,
               "StartInterval" => 3_000_000,
               "Timeout" => 1_000_000,
               "Retries" => 3
             }
           }
  end

  test "request StartInterval is discarded below 1.44 before inheriting the image" do
    body = %{"Healthcheck" => %{"StartInterval" => 1}}
    assert {:ok, plan} = HealthRequest.prepare(body, "1.43")
    assert {:ok, translated} = HealthRequest.apply(@translated, plan, @image, verified_shim())
    assert translated.spec["healthcheck"]["start_interval"] == 3_000_000

    assert {:error, 400, message} = HealthRequest.prepare(body, "1.44")
    assert message =~ "StartInterval must be at least 1 ms"

    assert {:ok, plan} =
             HealthRequest.prepare(%{"Healthcheck" => %{"StartInterval" => 4_000_000}}, "1.44")

    assert {:ok, translated} = HealthRequest.apply(@translated, plan, @image, verified_shim())
    assert translated.spec["healthcheck"]["start_interval"] == 4_000_000
  end

  test "a disabled check and a missing check leave version 1 unchanged" do
    old = put_in(@translated.spec, %{"version" => 1})

    assert {:ok, disabled} =
             HealthRequest.prepare(%{"Healthcheck" => %{"Test" => ["NONE"]}}, "1.57")

    assert {:ok, translated} = HealthRequest.apply(old, disabled, @image, verified_shim())
    assert translated.docker["Config"]["Healthcheck"]["Test"] == ["NONE"]
    assert translated.spec == old.spec

    assert {:ok, no_request} = HealthRequest.prepare(%{}, "1.57")
    assert {:ok, ^old} = HealthRequest.apply(old, no_request, %{}, verified_shim())
  end

  test "requires the selected shim and guards shell-form health checks" do
    old = %{sha256: String.duplicate("0", 64)}
    assert {:ok, plan} = HealthRequest.prepare(%{}, "1.57")
    assert {:ok, @translated} = HealthRequest.apply(@translated, plan, @image, old)

    custom_shell = put_in(@image["Config"]["Shell"], ["/bin/bash", "-c"])

    assert {:error, 400, message} =
             HealthRequest.apply(@translated, plan, custom_shell, verified_shim())

    assert message =~ "CMD-SHELL requires /bin/sh -c"

    body = %{"Image" => "fixture", "Healthcheck" => %{"Test" => ["CMD", "/check", ""]}}

    assert {:error, 400, "native engine cannot honour: Healthcheck"} =
             Translate.prepare(body, nil)

    assert {:ok, plan} = HealthRequest.prepare(body, "1.57")

    assert {:error, 400, "native engine cannot honour: Healthcheck"} =
             HealthRequest.apply(@translated, plan, @image, old)

    assert {:ok, translated} =
             HealthRequest.apply(@translated, plan, custom_shell, verified_shim())

    assert translated.spec["healthcheck"]["test"] == ["CMD", "/check", ""]
  end

  test "rejects options the Go health parser cannot use" do
    invalid = [
      %{"Test" => ["NONE", "x"]},
      %{"Test" => ["CMD", ""]},
      %{"Test" => ["CMD-SHELL"]},
      %{"Test" => ["CMD", "check", <<0>>]},
      %{"Timeout" => 1},
      %{"Retries" => -1},
      %{"Retries" => 9_223_372_036_854_775_808},
      %{"Interval" => 1_000_000, "interval" => 2_000_000}
    ]

    for health <- invalid do
      assert {:error, 400, "native engine: Healthcheck " <> _} =
               HealthRequest.prepare(%{"Healthcheck" => health}, "1.57")
    end
  end

  defp verified_shim, do: %{sha256: Target.digests()["aarch64"]}
end
