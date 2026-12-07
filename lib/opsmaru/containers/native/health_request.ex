defmodule Opsmaru.Containers.Native.HealthRequest do
  @moduledoc false

  alias Opsmaru.Containers.Docker.Version
  alias Opsmaru.Containers.Native.Target

  @fields %{
    "Test" => "test",
    "Interval" => "interval",
    "Timeout" => "timeout",
    "Retries" => "retries",
    "StartPeriod" => "start_period",
    "StartInterval" => "start_interval"
  }
  @canonical Map.new(@fields, fn {name, _} -> {String.downcase(name), name} end)
  @durations ~w(Interval Timeout StartPeriod StartInterval)
  @min_duration 1_000_000
  @max_integer 9_223_372_036_854_775_807
  @spec_limit 1_048_576

  def prepare(_, nil), do: {:ok, nil}

  def prepare(top, api_version) do
    with {:ok, version} <- Version.parse(api_version),
         {:ok, request} <- decode(top["Healthcheck"]),
         request = version_request(request, version),
         :ok <- validate(request) do
      {:ok, %{request: request, shell: top["Shell"]}}
    end
  end

  defp version_request(request, version) when is_map(request) and version < {1, 44},
    do: Map.delete(request, "StartInterval")

  defp version_request(request, _), do: request

  def apply(translated, nil, _, _), do: {:ok, translated}

  def apply(translated, plan, image, shim) do
    cond do
      Target.healthchecks?(shim) ->
        translate(translated, plan, image["Config"] || %{})

      plan.request in [nil, %{}] ->
        {:ok, translated}

      true ->
        {:error, 400, "native engine cannot honour: Healthcheck"}
    end
  end

  defp translate(translated, plan, image) do
    with {:ok, inherited} <- decode(image["Healthcheck"]),
         health = merge(plan.request, inherited),
         :ok <- validate(health),
         :ok <- validate_shell(health, shell(plan.shell, image["Shell"])) do
      project(translated, health)
    end
  end

  defp decode(nil), do: {:ok, nil}

  defp decode(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, &decode_field/2)
  end

  defp decode(_), do: invalid("must be an object")

  defp decode_field({spelling, value}, {:ok, fields}) do
    with {:ok, name} <- Map.fetch(@canonical, String.downcase(spelling, :ascii)),
         false <- Map.has_key?(fields, name),
         true <- wire_value?(name, value) do
      {:cont, {:ok, Map.put(fields, name, value)}}
    else
      _ -> {:halt, invalid("invalid, duplicate or unsupported field #{inspect(spelling)}")}
    end
  end

  defp wire_value?(_, nil), do: true
  defp wire_value?("Test", value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp wire_value?(_, value),
    do: is_integer(value) and value in (-@max_integer - 1)..@max_integer

  # Docker merges each empty Test and zero timing value independently.
  defp merge(nil, nil), do: nil

  defp merge(request, inherited) do
    Map.merge(inherited || %{}, request || %{}, fn _, image, body ->
      if body in [nil, [], 0], do: image, else: body
    end)
    |> Map.reject(fn {_, value} -> value in [nil, [], 0] end)
  end

  defp validate(nil), do: :ok

  defp validate(config) do
    with :ok <- validate_test(config["Test"]),
         :ok <- validate_duration(config),
         true <- (config["Retries"] || 0) >= 0 do
      :ok
    else
      false -> invalid("Retries must be nonnegative")
      error -> error
    end
  end

  defp validate_duration(config) do
    case Enum.find(@durations, &((config[&1] || 0) != 0 and config[&1] < @min_duration)) do
      nil -> :ok
      field -> invalid("#{field} must be at least 1 ms")
    end
  end

  defp validate_test(test) when test in [nil, [], ["NONE"]], do: :ok

  defp validate_test(["CMD", command | args]) when command != "",
    do: validate_args([command | args])

  defp validate_test(["CMD-SHELL", command | args]), do: validate_args([command | args])

  defp validate_test(_), do: invalid("Test must specify NONE, CMD or CMD-SHELL with a command")

  defp validate_args(args) do
    if Enum.any?(args, &String.contains?(&1, <<0>>)),
      do: invalid("Test arguments must not contain a NUL byte"),
      else: :ok
  end

  defp shell(request, image) when request in [nil, []], do: image
  defp shell(request, _), do: request

  defp validate_shell(%{"Test" => ["CMD-SHELL" | _]}, shell)
       when shell not in [nil, [], ["/bin/sh", "-c"]],
       do: invalid("CMD-SHELL requires /bin/sh -c on the native engine")

  defp validate_shell(_, _), do: :ok

  defp project(translated, nil), do: {:ok, translated}

  defp project(translated, health) do
    translated = put_in(translated.docker["Config"]["Healthcheck"], health)

    case health["Test"] do
      [mode | _] when mode in ["CMD", "CMD-SHELL"] -> put_probe(translated, health)
      _ -> {:ok, translated}
    end
  end

  defp put_probe(translated, health) do
    wire = Map.new(health, fn {key, value} -> {Map.fetch!(@fields, key), value} end)
    spec = translated.spec |> Map.put("version", 2) |> Map.put("healthcheck", wire)
    hostname = Map.get(translated, :hostname) || "000000000000"
    encoded = spec |> Map.put("hostname", hostname) |> Jason.encode!()

    if byte_size(encoded) <= @spec_limit,
      do: {:ok, %{translated | spec: spec}},
      else: invalid("the native shim spec exceeds 1 MiB")
  end

  defp invalid(message), do: {:error, 400, "native engine: Healthcheck #{message}"}
end
