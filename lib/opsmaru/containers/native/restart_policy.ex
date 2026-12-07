defmodule Opsmaru.Containers.Native.RestartPolicy do
  @moduledoc false

  alias Opsmaru.Containers.Native.{Container, ExitHistory, RunRecord, Target}

  @active ~w(always unless-stopped on-failure)
  @retry_limit 4_294_967_295
  @autostart "boot.autostart"

  def prepare(_, false), do: {:ok, :legacy}

  def prepare(host, true) do
    with {:ok, policy} <- normalize(host["RestartPolicy"]),
         :ok <- compatible(policy, host["AutoRemove"]) do
      {:ok, policy}
    end
  end

  defp normalize(nil), do: normalize(%{})

  defp normalize(policy) when is_map(policy) do
    with {:ok, fields} <- policy_fields(policy),
         {:ok, name} <- normalize_name(fields["name"]),
         {:ok, retries} <- retries(name, fields["maximumretrycount"]) do
      {:ok, %{"Name" => name, "MaximumRetryCount" => retries}}
    end
  end

  defp normalize(_), do: invalid("expected an object")

  defp policy_fields(policy) do
    Enum.reduce_while(policy, {:ok, %{}}, fn {key, value}, {:ok, fields} ->
      name = String.downcase(key)

      if name in ["name", "maximumretrycount"] and not Map.has_key?(fields, name),
        do: {:cont, {:ok, Map.put(fields, name, value)}},
        else: {:halt, invalid("unexpected or duplicate field")}
    end)
  end

  defp normalize_name(name) when name in [nil, "", "no"], do: {:ok, "no"}
  defp normalize_name(name) when name in @active, do: {:ok, name}
  defp normalize_name(_), do: invalid("unknown policy name")

  defp retries(_, nil), do: {:ok, 0}

  defp retries("on-failure", count) when is_integer(count) and count in 0..@retry_limit,
    do: {:ok, count}

  defp retries(_, 0), do: {:ok, 0}

  defp retries("on-failure", _),
    do: invalid("maximum retry count must fit an unsigned 32-bit integer")

  defp retries(_, _), do: invalid("maximum retry count requires on-failure")

  defp compatible(%{"Name" => name}, true) when name in @active,
    do: {:error, 400, "can't create 'AutoRemove' container with restart policy"}

  defp compatible(_, _), do: :ok

  defp invalid(reason), do: {:error, 400, "native engine: invalid restart policy: " <> reason}

  def apply(translated, :legacy, _), do: {:ok, translated}

  def apply(translated, %{"Name" => name} = policy, shim) do
    cond do
      Target.restart_policies?(shim) ->
        {:ok, configure(translated, policy)}

      name in @active ->
        {:error, 400, "native engine cannot honour: HostConfig.RestartPolicy"}

      true ->
        {:ok, translated}
    end
  end

  defp configure(translated, %{"Name" => name, "MaximumRetryCount" => retries} = policy) do
    config =
      if name == "unless-stopped",
        do: translated.config,
        else: Map.put(translated.config, @autostart, "false")

    spec =
      if name in @active do
        Map.merge(translated.spec, %{
          "version" => 2,
          "restart" => %{"name" => name, "maximum_retry_count" => retries}
        })
      else
        translated.spec
      end

    %{translated | config: config, spec: spec, docker: replace_policy(translated.docker, policy)}
  end

  defp replace_policy(docker, policy), do: put_in(docker["HostConfig"]["RestartPolicy"], policy)

  def active?(container), do: name(container) in @active
  defp name(container), do: get_in(container.config, ["HostConfig", "RestartPolicy", "Name"])

  # A nonzero retry count is scoped to one init invocation. A completed
  # earlier run from that invocation proves a child launched before this
  # retry failed. A cancellation before launch cannot produce a retry.
  def prior_child?(
        native,
        container,
        previous,
        %RunRecord{version: 2, run: current, pid: nil, restart_count: count},
        deadline
      )
      when count > 0 and current > count do
    first = max(previous + 1, current - count)

    with true <- active?(container),
         {:ok, exits} <- ExitHistory.read(native, container.instance, deadline) do
      Enum.any?(exits, &(&1.run >= first and &1.run < current))
    else
      _ -> false
    end
  end

  def prior_child?(_, _, _, _, _), do: false

  def started(native, container, true, deadline) do
    if name(container) == "always",
      do: enable_autostart(native, container, deadline),
      else: :ok
  end

  def started(_, container, false, _) do
    if name(container) == "always", do: autostart_error(container), else: :ok
  end

  defp enable_autostart(native, container, deadline) do
    update = fn config ->
      case autostart(config, container) do
        "false" -> {:ok, %{@autostart => "true"}, :enabled}
        "true" -> {:refuse, :already_enabled}
        _ -> {:refuse, :unverified}
      end
    end

    case native.backend.update_config(native.client, container.instance, update, deadline) do
      {:ok, :enabled} -> :ok
      {:refused, :already_enabled} -> :ok
      {:error, :uncertain} -> confirm_autostart(native, container, deadline)
      _ -> autostart_error(container)
    end
  end

  defp confirm_autostart(native, container, deadline) do
    with {:ok, %{"config" => config}, _} <-
           native.backend.get_instance(native.client, container.instance, deadline),
         "true" <- autostart(config, container) do
      :ok
    else
      _ -> autostart_error(container)
    end
  end

  defp autostart(config, container) do
    with {:ok, owner} <-
           Container.from_instance(%{"name" => container.instance, "config" => config}),
         true <- owner.id == container.id and owner.init == container.init,
         "always" <- name(owner) do
      config[@autostart]
    end
  end

  defp autostart_error(container),
    do:
      {:error, 500,
       "native engine: container #{container.id} started but autostart is unconfirmed"}
end
