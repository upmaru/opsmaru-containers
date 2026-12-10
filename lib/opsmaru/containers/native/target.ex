defmodule Opsmaru.Containers.Native.Target do
  @moduledoc """
  Host-selected Incus client for native containers, and the verified init
  shim binaries.

  The client's project is the native project. It must differ from the nested
  engine's project and share its owner and identity. Build the target with
  `new/2`, which reads each shim binary once and refuses one whose SHA-256 is
  not listed in `priv/native_init/README.md` for its architecture.

  The target also holds the host's default log rotation for native
  containers, as dockerd's `log-opts` do: a create that sets no `max-size` or
  `max-file` gets this size or count. Without the option it is 20 MiB × 5,
  Docker's `local` driver default.
  """

  alias Opsmaru.Containers.Native.{NetworkRegistry, NetworkRequest}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context}

  @readme Path.expand("../../../../priv/native_init/README.md", __DIR__)
  @external_resource @readme

  @architectures %{"linux/arm64" => "aarch64", "linux/amd64" => "x86_64"}
  @aliases %{
    "aarch64" => "aarch64",
    "arm64" => "aarch64",
    "x86_64" => "x86_64",
    "amd64" => "x86_64"
  }

  @digests (for line <- File.read!(@readme) |> String.split("\n"),
                [target, digest] <-
                  [
                    Regex.run(~r/\A\| (linux\/\w+) \| `([0-9a-f]{64})` \|\z/, line,
                      capture: :all_but_first
                    )
                  ],
                into: %{} do
              {Map.fetch!(@architectures, target), digest}
            end)

  if map_size(@digests) != map_size(@architectures),
    do: raise("priv/native_init/README.md must list one digest per architecture")

  # A digest is eligible for mounts only after the associated shim and
  # appliance have completed the production mount qualification. The digest
  # is still checked against the normal architecture pin and loaded bytes.
  @mount_digests File.read!(@readme)
                 |> String.split("\n")
                 |> Enum.flat_map(fn line ->
                   Regex.run(~r/\ANative mounts V2: `([0-9a-f]{64})`\z/, line,
                     capture: :all_but_first
                   ) || []
                 end)

  # Interactive attach is enabled only for the exact measured shim.
  @attach_digests File.read!(@readme)
                  |> String.split("\n")
                  |> Enum.flat_map(fn line ->
                    Regex.run(~r/\ANative attach V2: \x60([0-9a-f]{64})\x60\z/, line,
                      capture: :all_but_first
                    ) || []
                  end)

  @generated_file_digests for line <- String.split(File.read!(@readme), "\n"),
                              [digest] <-
                                [
                                  Regex.run(
                                    ~r/\ANative generated files V2: `([0-9a-f]{64})`\z/,
                                    line,
                                    capture: :all_but_first
                                  )
                                ],
                              do: digest

  # The shim's own bounds for rotation (`priv/native_init/spec.go`).
  @min_log_size 4_096
  @max_log_files 10_000
  @default_log %{max_size: 20_971_520, max_files: 5}
  @default_ports 49_153..60_999

  @enforce_keys [:client, :init]
  # `backend` is the module making Incus calls. Tests replace it.
  defstruct [
    :client,
    :init,
    :network_registry,
    :proxy_registry,
    :storage_pool,
    :host_gateway,
    events?: false,
    ports: @default_ports,
    log: @default_log,
    backend: Opsmaru.Containers.Native.Incus
  ]

  @type architecture :: String.t()
  @type shim :: %{path: Path.t(), sha256: String.t()}
  @type log :: %{max_size: pos_integer(), max_files: pos_integer()}
  @type t :: %__MODULE__{
          client: Incus.t(),
          init: %{architecture() => shim()},
          log: log(),
          network_registry: NetworkRegistry.t() | nil,
          proxy_registry: NetworkRegistry.t() | nil,
          storage_pool: String.t() | nil,
          host_gateway: String.t() | nil,
          events?: boolean(),
          ports: Range.t(),
          backend: module()
        }

  @doc """
  Verifies the shim binaries and returns the target.

  `init` maps Incus architecture names (`"aarch64"`, `"x86_64"`) to absolute
  paths. At least one architecture is required.

  Options:

    * `:log` - the default log rotation, `%{max_size: bytes, max_files: count}`.
      Either key may be left out to keep its default (20 MiB and 5 files).
      `max_size` must be at least 4,096 bytes and `max_files` 1 to 10,000.
    * `:network_registry` - optional trusted Incus client for the same
      backend's `default` project. Supply it only for a restricted workload
      project whose native network access the host has explicitly enabled.
    * `:proxy_registry` - optional trusted default-project Incus client for
      standalone IPv4 TCP publications, without enabling managed networks.
      The host qualifies the workload project. Runtime admission still
      verifies its live network restrictions and proxy permission.
    * `:storage_pool` - the optional Incus storage pool for native volumes.
      It must be a nonempty pool name if provided.
    * `:host_gateway` - the IPv4 address of the host's default bridge for the
      Docker `host-gateway` alias. Required only when a workload uses that alias.
    * `:events` - opt in to explicit native event collection. Building a
      target never opens a subscription.
    * `:ports` - an ascending, contiguous range within 1–65535 for ephemeral
      published ports. Defaults to 49153–60999.
  """
  @spec new(Incus.t(), %{architecture() => Path.t()}, keyword()) ::
          {:ok, t()} | {:error, term()}
  def new(client, init, options \\ []), do: build(client, init, @digests, options)

  @doc false
  def digests, do: @digests

  @doc "Whether this target declares a native publication capability."
  def published_ports?(target), do: match?(%NetworkRegistry{}, proxy_authority(target))

  @doc false
  def proxy_authority(%__MODULE__{
        proxy_registry: %NetworkRegistry{} = registry,
        client: workload
      }) do
    if valid_proxy_registry?(registry, workload), do: registry
  end

  def proxy_authority(%__MODULE__{proxy_registry: nil, network_registry: registry}), do: registry
  def proxy_authority(_), do: nil

  @doc false
  def mounts_supported?(%__MODULE__{storage_pool: pool, init: init}) when is_binary(pool),
    do: Enum.any?(init, fn {_, shim} -> mounts_supported?(shim) end)

  def mounts_supported?(%{sha256: digest}), do: digest in @mount_digests
  def mounts_supported?(_), do: false

  @doc false
  def attach_supported?(digest), do: Enum.member?(@attach_digests, digest)

  @doc false
  def attach_configured?(%__MODULE__{init: init}),
    do: Enum.any?(init, fn {_, shim} -> attach_supported?(shim.sha256) end)

  @doc false
  def default_log, do: @default_log

  @doc false
  # Every exact current architecture build contains the V2 health writer.
  def healthchecks?(%__MODULE__{init: init}),
    do: Enum.any?(init, fn {_, shim} -> healthchecks?(shim) end)

  def healthchecks?(%{sha256: digest}), do: digest in Map.values(@digests)
  def healthchecks?(_), do: false

  @doc false
  def generated_files?(%__MODULE__{init: init}),
    do: Enum.any?(init, fn {_, shim} -> generated_files?(shim) end)

  def generated_files?(%{sha256: digest}), do: digest in @generated_file_digests
  def generated_files?(_), do: false

  @doc false
  # The shipped architecture builds contain the V2 restart supervisor.
  def restart_policies?(%__MODULE__{init: init}),
    do: Enum.any?(init, fn {_, shim} -> restart_policies?(shim) end)

  def restart_policies?(%{sha256: digest}), do: digest in Map.values(@digests)
  def restart_policies?(_), do: false

  @doc false
  # Whether a rotation is one the shim accepts.
  def log?(%{max_size: size, max_files: files} = log)
      when map_size(log) == 2 and is_integer(size) and size >= @min_log_size and
             is_integer(files) and files in 1..@max_log_files,
      do: true

  def log?(_), do: false

  @doc false
  def build(client, init, digests, options \\ [])

  def build(%Incus{} = client, init, digests, options)
      when is_map(init) and map_size(init) > 0 and is_list(options) do
    storage_pool = Keyword.get(options, :storage_pool)
    host_gateway = Keyword.get(options, :host_gateway)
    ports = Keyword.get(options, :ports, @default_ports)
    events? = Keyword.get(options, :events, false)

    with :ok <- validate_events(events?),
         {:ok, log} <- log_option(Keyword.get(options, :log, %{})),
         :ok <- validate_storage_pool(storage_pool),
         :ok <- validate_host_gateway(host_gateway),
         :ok <- validate_ports(ports),
         {:ok, registry} <- NetworkRegistry.new(Keyword.get(options, :network_registry), client),
         {:ok, proxy_registry} <-
           new_proxy_registry(Keyword.get(options, :proxy_registry), client),
         {:ok, verified} <- verify_all(init, digests) do
      {:ok,
       %__MODULE__{
         client: client,
         init: verified,
         log: log,
         events?: events?,
         network_registry: registry,
         proxy_registry: proxy_registry,
         storage_pool: storage_pool,
         host_gateway: host_gateway,
         ports: ports
       }}
    end
  end

  def build(_, _, _, _), do: {:error, :invalid_native_target}

  defp new_proxy_registry(client, workload) do
    with {:ok, registry} <- NetworkRegistry.new(client, workload),
         true <- valid_proxy_registry?(registry, workload) do
      {:ok, registry}
    else
      _ -> {:error, :invalid_native_proxy_registry}
    end
  end

  defp valid_proxy_registry?(nil, _), do: true

  defp valid_proxy_registry?(
         %NetworkRegistry{
           client: %Incus{
             connection: %Connection{member: member},
             context: %Context{identity: identity}
           }
         } = registry,
         %Incus{
           connection: %Connection{member: member},
           context: %Context{identity: identity}
         } = workload
       ),
       do: NetworkRegistry.valid?(registry, workload)

  defp valid_proxy_registry?(_, _), do: false

  defp validate_events(value) when is_boolean(value), do: :ok
  defp validate_events(_), do: {:error, :invalid_native_events}

  defp validate_storage_pool(nil), do: :ok

  defp validate_storage_pool(pool) when is_binary(pool) and byte_size(pool) > 0 do
    if String.valid?(pool) and String.trim(pool) == pool,
      do: :ok,
      else: {:error, {:invalid_native_storage_pool, pool}}
  end

  defp validate_storage_pool(pool), do: {:error, {:invalid_native_storage_pool, pool}}

  defp validate_host_gateway(nil), do: :ok

  defp validate_host_gateway(address) do
    with true <- is_binary(address) and String.valid?(address),
         {:ok, value} <- NetworkRequest.address(address),
         true <- value in 0x0100_0000..0x7EFF_FFFF or value in 0x8000_0000..0xDFFF_FFFF do
      :ok
    else
      _ -> {:error, {:invalid_native_host_gateway, address}}
    end
  end

  defp validate_ports(%Range{first: first, last: last, step: 1})
       when first in 1..65_535 and last in 1..65_535 and first <= last,
       do: :ok

  defp validate_ports(ports), do: {:error, {:invalid_native_ports, ports}}

  defp verify_all(init, digests) do
    Enum.reduce_while(init, {:ok, %{}}, fn {architecture, path}, {:ok, verified} ->
      case verify(architecture, path, digests) do
        {:ok, shim} -> {:cont, {:ok, Map.put(verified, architecture, shim)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp log_option(option) when is_map(option) do
    log = Map.merge(@default_log, option)
    if log?(log), do: {:ok, log}, else: {:error, {:invalid_native_log, option}}
  end

  defp log_option(option), do: {:error, {:invalid_native_log, option}}

  defp verify(architecture, path, digests) do
    with {:ok, expected} <- Map.fetch(digests, architecture) |> known(architecture),
         :ok <- absolute(path),
         {:ok, bytes} <- read(path) do
      digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

      if digest == expected,
        do: {:ok, %{path: path, sha256: digest}},
        else: {:error, {:unknown_native_init, architecture, digest}}
    end
  end

  defp known({:ok, digest}, _), do: {:ok, digest}
  defp known(:error, architecture), do: {:error, {:unsupported_architecture, architecture}}

  defp absolute(path) when is_binary(path) do
    if Path.type(path) == :absolute, do: :ok, else: {:error, {:invalid_native_init_path, path}}
  end

  defp absolute(path), do: {:error, {:invalid_native_init_path, path}}

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, {:native_init_unreadable, path, reason}}
    end
  end

  @doc """
  The verified shim for an image architecture. Docker and Incus names are both
  accepted (`arm64` or `aarch64`, `amd64` or `x86_64`).
  """
  @spec shim(t(), String.t()) :: {:ok, shim()} | {:error, {:no_native_init, String.t()}}
  def shim(%__MODULE__{init: init}, architecture) do
    with {:ok, name} <- Map.fetch(@aliases, architecture),
         {:ok, shim} <- Map.fetch(init, name) do
      {:ok, shim}
    else
      :error -> {:error, {:no_native_init, architecture}}
    end
  end

  @doc false
  # Checked on every request, so it does not read the binaries again. They are
  # read in full, and hashed, when they are pushed into a container.
  def valid?(
        %__MODULE__{
          client:
            %Incus{
              connection: %Connection{owner: owner, project: project},
              context: %Context{owner: owner, identity: identity}
            } = workload,
          init: init,
          log: log,
          network_registry: registry,
          proxy_registry: proxy_registry,
          storage_pool: storage_pool,
          host_gateway: host_gateway,
          ports: ports,
          events?: events?,
          backend: backend
        },
        %Incus{
          connection: %Connection{owner: owner, project: nested_project},
          context: %Context{identity: identity}
        }
      )
      when is_map(init) and map_size(init) > 0 and is_atom(backend) and not is_nil(backend) do
    is_binary(project) and project != "" and project != nested_project and
      valid_options?(log, storage_pool, ports, events?, host_gateway) and
      Enum.all?(init, &verified?/1) and valid_registries?(registry, proxy_registry, workload)
  end

  def valid?(_, _), do: false

  defp valid_registries?(registry, proxy_registry, workload),
    do:
      NetworkRegistry.valid?(registry, workload) and
        valid_proxy_registry?(proxy_registry, workload)

  defp valid_options?(log, storage_pool, ports, events?, host_gateway) do
    log?(log) and validate_storage_pool(storage_pool) == :ok and validate_ports(ports) == :ok and
      validate_events(events?) == :ok and validate_host_gateway(host_gateway) == :ok
  end

  defp verified?({architecture, %{path: path, sha256: digest}}) when is_binary(path),
    do: Map.get(@digests, architecture) == digest and Path.type(path) == :absolute

  defp verified?(_), do: false
end
