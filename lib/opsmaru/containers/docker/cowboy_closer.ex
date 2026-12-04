if Code.ensure_loaded?(:cowboy_req) do
  defmodule Opsmaru.Containers.Docker.CowboyCloser do
    @moduledoc false
    # The `switch_protocol` takeover a cancelled Plug request's guard asks
    # Cowboy for (design decision 4 of add-teals-frontend-and-relay-cancel).
    # Cowboy has already stopped the request process and sent nothing more:
    # no 101 once a response started, no terminating chunk. Closing the
    # socket ends the connection, so a chunked response reads as truncated.

    def takeover(_parent, _ref, socket, transport, _opts, _buffer, _state) do
      _ = transport.close(socket)
      exit(:normal)
    end
  end
end
