defmodule SymphonyElixirWeb.MCPController do
  @moduledoc """
  HTTP transport for the MCP server at `POST /mcp` (streamable HTTP, stateless,
  JSON responses only).
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.MCP.Server

  @spec handle(Conn.t(), map()) :: Conn.t()
  def handle(conn, _params) do
    case decoded_body(conn) do
      {:ok, payload} ->
        case Server.handle(payload) do
          {:reply, response} ->
            json(conn, response)

          :noreply ->
            Conn.send_resp(conn, 202, "")

          {:error, response} ->
            conn
            |> Conn.put_status(400)
            |> json(response)
        end

      :error ->
        conn
        |> Conn.put_status(400)
        |> json(Server.parse_error())
    end
  end

  @spec method_not_allowed(Conn.t(), map()) :: Conn.t()
  def method_not_allowed(conn, _params) do
    conn
    |> Conn.put_status(405)
    |> json(%{error: %{code: "method_not_allowed", message: "Use POST for MCP requests"}})
  end

  # Plug.Parsers stores decoded JSON in body_params; an unparsable body has
  # already been rejected by the parser, so this only guards non-object shapes
  # (JSON arrays arrive wrapped under "_json"; MCP 2025-06-18 drops batching).
  defp decoded_body(%Conn{body_params: %Conn.Unfetched{}}), do: :error
  defp decoded_body(%Conn{body_params: %{"_json" => _not_an_object}}), do: :error
  defp decoded_body(%Conn{body_params: body_params}) when is_map(body_params), do: {:ok, body_params}
end
