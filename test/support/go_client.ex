defmodule Opsmaru.Containers.TestSupport.GoClient do
  @moduledoc """
  Builds and runs `test/support/go/tls_hijack_client.go`, the Go
  `crypto/tls` client the Docker CLI's hijack behaves like. Its observations
  come back as a map of `HEAD`, `OUTPUT`, `READ`, `WROTE` and `CLOSEWRITE`.
  """

  import ExUnit.Assertions

  @doc "Build the client once per call into a private directory removed on exit."
  def build! do
    go = System.find_executable("go")
    if is_nil(go), do: flunk("Go is required for the TLS half-close fixture (mise install)")

    output = Path.join(System.tmp_dir!(), "occ-go-#{System.unique_integer([:positive])}")
    File.mkdir_p!(output)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(output) end)
    binary = Path.join(output, "tls_hijack_client")
    source = Path.expand("go/tls_hijack_client.go", __DIR__)

    {log, status} =
      System.cmd(go, ["build", "-o", binary, source],
        stderr_to_stdout: true,
        env: [{"GOFLAGS", "-mod=mod"}, {"GO111MODULE", "off"}]
      )

    assert status == 0, log
    binary
  end

  @doc "Start the client against `listener` in `mode`; returns its port."
  def run(binary, listener, mode) do
    Port.open({:spawn_executable, binary}, [
      :binary,
      :exit_status,
      {:line, 4_194_304},
      args: ["127.0.0.1:#{listener.port}", listener.identity.cafile, mode]
    ])
  end

  @doc "Collect the client's observation lines until it exits 0."
  def lines(port, acc \\ %{}) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        [key, value] = String.split(line, " ", parts: 2)
        {unquoted, _} = Code.eval_string(value)
        lines(port, Map.put(acc, key, unquoted))

      {^port, {:exit_status, 0}} ->
        acc

      {^port, {:exit_status, status}} ->
        flunk("Go client exited #{status}: #{inspect(acc)}")
    after
      10_000 -> flunk("Go client timed out: #{inspect(acc)}")
    end
  end
end
