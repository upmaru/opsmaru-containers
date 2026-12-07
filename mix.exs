defmodule OpsmaruContainers.MixProject do
  use Mix.Project

  @version "0.5.0"
  @source_url "https://github.com/upmaru/opsmaru-containers"

  def project do
    [
      app: :opsmaru_containers,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: false,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: "Container engine APIs (Docker first) served from Incus through opsmaru_incus",
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: docs()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # A pure library: no application callback, so loading or starting it
  # never creates processes, listeners, state or backend connections.
  def application do
    [extra_applications: [:logger]]
  end

  # Hex is the only distribution route.
  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"},
      files: ~w(lib priv docs mix.exs README.md CHANGELOG.md LICENSE NOTICE)
    ]
  end

  defp docs do
    [main: "readme", source_ref: "v#{@version}", extras: ["README.md", "CHANGELOG.md"]]
  end

  # Ranges, not exact pins: consumers (Macus, central Opsmaru) resolve the
  # exact versions in their own lockfiles.
  defp deps do
    [
      # The only route to Incus. This library never opens its own backend
      # connection; hosts pass opsmaru_incus connections on every call.
      {:opsmaru_incus, "~> 0.2.11"},
      {:jason, "~> 1.4"},
      {:yamerl, "~> 0.10"},
      {:telemetry, "~> 1.3", optional: true},
      {:plug, "~> 1.16", optional: true, runtime: false},
      {:plug_cowboy, "~> 2.7", only: :test},
      # Tests run the Cowboy handler on a real Teals.Ranch (rustls) listener.
      # Hosts that serve on teals depend on it themselves; the library only
      # handles its socket messages through the Ranch transport it is given.
      {:teals, "~> 0.1.0", only: :test},
      {:cowboy, "~> 2.12", optional: true, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end
end
