defmodule Opsmaru.Containers.Host do
  @moduledoc """
  Host-owned Docker request policy. Both listener adapters call the same policy.

  Context, authorization and bind mapping perform local policy checks and
  share an admission deadline. Backend access begins after admission.
  """

  alias Opsmaru.Containers.Context

  @callback context(request :: map()) :: {:ok, Context.t()} | {:error, term()}
  @callback authorize(Context.t(), classified_request :: map()) :: :allow | :deny
  @callback map_bind_source(Context.t(), String.t()) :: {:ok, String.t()} | :deny

  @doc """
  Chooses the engine for a container, network or volume create.

  The request is the classified request with `:route` and the decoded create
  body under `:body`. Container creates also carry `:references`, a list of
  resolved `t:Opsmaru.Containers.Native.create_reference/0` entries. Missing references
  have no canonical name or ID. Reference reads and selection share the
  admission deadline. The selected engine must match resolved ownership.

  When the trusted context supplies Compose placement, the selector receives
  `:compose_project` for a retained native project. It must return `:native`
  for that create to proceed. Nested placement uses the nested engine with
  the usual checks. For other requests, a missing callback, a failing or late
  answer, or any value other than `:native` selects `:nested`.
  """
  @callback select_engine(Context.t(), create_request :: map()) :: :nested | :native

  @doc """
  Resolves placement for a Compose-labelled create of an unlisted project.

  The host must supply a placement map in its admitted context to opt in.
  This callback runs in the request process under the existing absolute,
  monotonic selection deadline in milliseconds. The host must bound its
  work to that deadline and keep any durable placement synchronized with
  its other creates. The callback chooses an engine on the admitted target.

  A successful choice is visible to the selector in the request-local map.
  A refusal must use a 4xx or 5xx status and a nonempty UTF-8 message of at
  most 1024 bytes. Any other result or a late answer refuses the create.
  """
  @callback place_compose(Context.t(), project :: String.t(), deadline :: integer()) ::
              {:ok, :native | :nested} | {:error, 400..599, String.t()}

  @doc """
  Receives the bound ports for a native container after a lifecycle change.

  Each binding has `IP`, `PrivatePort`, `PublicPort` and `Type` keys, as in
  Docker's container listing. These are the Incus guest's listeners. The
  list is empty when the container has no bound ports. The callback's result
  does not change the Docker response.
  """
  @callback ports_changed(Context.t(), container_id :: String.t(), ports :: list()) :: term()

  @optional_callbacks map_bind_source: 2, select_engine: 2, place_compose: 3, ports_changed: 3

  @doc false
  def place_compose(module, context, project, deadline) do
    if remaining(deadline) > 0 do
      result = invoke(module, :place_compose, [context, project, deadline])
      if remaining(deadline) > 0, do: result, else: :error
    else
      :error
    end
  end

  @doc false
  def decide(module, function, args, deadline) do
    case call(module, function, args, deadline) do
      :callback_failed -> {:ok, :deny}
      result -> result
    end
  end

  @doc false
  def call(module, function, args, deadline) do
    if remaining(deadline) > 0 do
      reply_to = Process.alias()

      {pid, monitor} =
        spawn_monitor(fn ->
          result = invoke(module, function, args)
          send(reply_to, {reply_to, result})
        end)

      try do
        receive do
          {^reply_to, result} ->
            if remaining(deadline) > 0, do: result, else: :error

          {:DOWN, ^monitor, :process, ^pid, _} ->
            :error
        after
          remaining(deadline) ->
            :error
        end
      after
        Process.unalias(reply_to)
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])

        receive do
          {^reply_to, _} -> :ok
        after
          0 -> :ok
        end
      end
    else
      :error
    end
  end

  defp invoke(module, function, args) do
    {:ok, apply(module, function, args)}
  rescue
    _ -> :callback_failed
  catch
    _, _ -> :callback_failed
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
