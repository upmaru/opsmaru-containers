defmodule Opsmaru.Containers.Native.BackendStateTest do
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native.Incus, as: NativeIncus
  alias Opsmaru.Incus

  @project "native"
  @name "oc-0123456789ab"
  @instance "/1.0/instances/" <> @name
  @state @instance <> "/state"
  @stopped %{
    "status" => "Stopped",
    "status_code" => 102,
    "pid" => 0,
    "processes" => 0,
    "started_at" => "0001-01-01T00:00:00Z"
  }
  @running %{"status" => "Running", "status_code" => 103, "pid" => 840, "processes" => 2}
  @previous %{
    "name" => @name,
    "status" => "Stopped",
    "config" => %{"boot.autostart" => "false", "volatile.last_state.power" => "RUNNING"}
  }

  defmodule HTTPFixture do
    @moduledoc false

    def init(request, {queue, observer} = state) do
      key = {
        :cowboy_req.method(request),
        :cowboy_req.path(request),
        :cowboy_req.parse_qs(request) |> Map.new() |> Map.get("project")
      }

      send(observer, {:incus_request, key})

      {status, body} =
        Agent.get_and_update(queue, fn
          [{^key, response} | remaining] -> {response, remaining}
          remaining -> {error(400, "Unexpected fixture request"), remaining}
        end)

      request =
        :cowboy_req.reply(
          status,
          %{"content-type" => "application/json"},
          Jason.encode!(body),
          request
        )

      {:ok, request, state}
    end

    def sync(data), do: {200, %{"type" => "sync", "status_code" => 200, "metadata" => data}}

    def error(status, message),
      do: {status, %{"type" => "error", "error_code" => status, "error" => message}}
  end

  test "a stable stopped instance uses current state instead of its pre-shutdown power" do
    observe_stopped(HTTPFixture.sync(@stopped), {:ok, @stopped})
  end

  test "a stopped sample followed by Incus's transient invalid PID is still stopping" do
    observe_stopped(HTTPFixture.error(500, "Invalid PID -1"), {:ok, %{"status" => "Stopping"}})
  end

  test "a stopped sample followed by a live sample does not appear stopped" do
    observe_stopped(HTTPFixture.sync(@running), {:ok, @running})
  end

  test "an absent instance does not trigger a confirmation read" do
    script = [get(@state, HTTPFixture.error(404, "Instance not found"))]
    observe(script, {:error, :not_found})
  end

  test "ambiguous state does not provoke a late read after the caller deadline" do
    observe(stopped_samples(), {:error, :deadline}, 450)
  end

  defp observe_stopped(confirmation, expected) do
    observe(stopped_samples() ++ [get(@state, confirmation)], expected)
  end

  defp stopped_samples do
    [get(@state, HTTPFixture.sync(@stopped)), get(@instance, HTTPFixture.sync(@previous))]
  end

  defp get(path, response), do: {{"GET", path, @project}, response}

  defp observe(script, expected, timeout \\ 3_000) do
    queue = start_supervised!({Agent, fn -> script end})
    socket = Path.join(System.tmp_dir!(), "ib-#{System.unique_integer([:positive])}.sock")
    listener = {__MODULE__, make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{:_, HTTPFixture, {queue, self()}}]}])

    {:ok, _} =
      :cowboy.start_clear(
        listener,
        %{num_acceptors: 1, socket_opts: [ip: {:local, String.to_charlist(socket)}, port: 0]},
        %{env: %{dispatch: dispatch}}
      )

    on_exit(fn ->
      :cowboy.stop_listener(listener)
      File.rm(socket)
    end)

    client = %Incus{
      connection: Incus.Connection.unix!(socket, owner: :state_fixture, project: @project),
      context: Incus.Context.new!(owner: :state_fixture, identity: :host, ready?: fn -> true end),
      server: nil
    }

    deadline = System.monotonic_time(:millisecond) + timeout
    assert NativeIncus.instance_state(client, @name, deadline) == expected

    for {request, _} <- script do
      assert_received {:incus_request, ^request}
    end

    refute_received {:incus_request, _}
    assert Agent.get(queue, & &1) == []
  end
end
