defmodule ReplicantServer.Sync.RefusalChannel do
  @moduledoc """
  Any other `sync:*` topic, such as a client on another protocol version joining its own. The join is refused with
  the fatal `update_required`, so the client stops and asks for an update instead of retrying.
  """

  use Phoenix.Channel

  alias ReplicantServer.Sync.Envelope

  @impl true
  def join(_topic, _params, _socket), do: {:error, Envelope.error("update_required")}
end
