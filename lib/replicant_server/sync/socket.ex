defmodule ReplicantServer.Sync.Socket do
  @moduledoc """
  Protocol v2 sync socket: version-checked at connect, one channel topic (`sync:v2`).

  A client on another protocol version (2 or later) connects and is refused at join with `update_required`,
  because a browser can't read the status of a refused websocket upgrade. Older clients get HTTP 426 at connect.
  """

  use Phoenix.Socket

  alias ReplicantServer.Sync.Envelope

  channel "sync:v2", ReplicantServer.Sync.Channel
  channel "sync:*", ReplicantServer.Sync.RefusalChannel

  @protocol_version 2
  # The first protocol version whose clients treat a join refused with update_required as fatal.
  @join_refusal_since 2

  @impl true
  def connect(%{"protocol_version" => version} = params, socket, _connect_info) do
    case parse_version(version) do
      @protocol_version ->
        {:ok,
         assign(socket,
           protocol_version: @protocol_version,
           client_id: cast_uuid(params["client_id"])
         )}

      other when is_integer(other) and other >= @join_refusal_since ->
        {:ok, assign(socket, protocol_version: other, refusal: "update_required")}

      _other ->
        {:error, :update_required}
    end
  end

  def connect(_params, _socket, _connect_info), do: {:error, :update_required}

  @impl true
  def id(_socket), do: nil

  @doc "Websocket transport `error_handler` for a refused connect: replies HTTP 426."
  def handle_error(conn, :update_required) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(426, Jason.encode!(Envelope.error("update_required")))
  end

  defp parse_version(version) when is_integer(version), do: version

  defp parse_version(version) when is_binary(version) do
    case Integer.parse(version) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_version(_), do: nil

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
