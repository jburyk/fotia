defmodule SymphonyElixir.MCP.Server do
  @moduledoc """
  Stateless MCP (Model Context Protocol) JSON-RPC handler.

  Implements the subset of MCP needed to expose Symphony's ticket tools over
  the streamable HTTP transport: `initialize`, `ping`, `tools/list`, and
  `tools/call`. Served at `POST /mcp` by the optional Phoenix server, so MCP
  clients (Claude Code, Codex, OpenCode, ...) can read, create, and edit
  tickets in the configured tracker.

  The server is stateless: every request is self-contained and no session ids
  are issued, which the streamable HTTP transport explicitly allows.
  """

  alias SymphonyElixir.MCP.TicketTools

  @protocol_version "2025-06-18"
  @supported_protocol_versions [@protocol_version, "2025-03-26", "2024-11-05"]
  @server_info %{
    "name" => "symphony",
    "title" => "Symphony Tickets",
    "version" => "0.1.0"
  }

  @typedoc "Decoded JSON-RPC request or notification payload."
  @type payload :: map()

  @doc """
  Handles one decoded JSON-RPC payload.

  Returns `{:reply, response_map}` for requests, `:noreply` for notifications
  and client responses, or `{:error, response_map}` for protocol violations.
  """
  @spec handle(payload()) :: {:reply, map()} | :noreply | {:error, map()}
  def handle(%{"jsonrpc" => "2.0", "method" => method} = payload) when is_binary(method) do
    id = Map.get(payload, "id")
    params = Map.get(payload, "params") || %{}

    cond do
      is_nil(id) ->
        :noreply

      not is_map(params) ->
        {:reply, error_response(id, -32_602, "params must be an object")}

      true ->
        {:reply, dispatch(method, id, params)}
    end
  end

  def handle(%{"jsonrpc" => "2.0"} = payload)
      when is_map_key(payload, "result") or is_map_key(payload, "error") do
    :noreply
  end

  def handle(payload) when is_map(payload) do
    {:error, error_response(Map.get(payload, "id"), -32_600, "Invalid JSON-RPC request")}
  end

  def handle(_payload) do
    {:error, error_response(nil, -32_600, "Invalid JSON-RPC request")}
  end

  @doc "Builds a JSON-RPC parse error response for undecodable request bodies."
  @spec parse_error() :: map()
  def parse_error do
    error_response(nil, -32_700, "Parse error: request body is not valid JSON")
  end

  defp dispatch("initialize", id, params) do
    requested_version = Map.get(params, "protocolVersion")

    negotiated_version =
      if requested_version in @supported_protocol_versions do
        requested_version
      else
        @protocol_version
      end

    result_response(id, %{
      "protocolVersion" => negotiated_version,
      "capabilities" => %{"tools" => %{"listChanged" => false}},
      "serverInfo" => @server_info,
      "instructions" =>
        "Exposes Symphony's issue tracker as tickets. Use list_tickets/get_ticket to read, " <>
          "create_ticket to add, and update_ticket to edit title, description, or state."
    })
  end

  defp dispatch("ping", id, _params) do
    result_response(id, %{})
  end

  defp dispatch("tools/list", id, _params) do
    result_response(id, %{"tools" => TicketTools.tool_specs()})
  end

  defp dispatch("tools/call", id, %{"name" => tool_name} = params) when is_binary(tool_name) do
    arguments =
      case Map.get(params, "arguments") do
        %{} = args -> args
        _ -> %{}
      end

    case TicketTools.call(tool_name, arguments) do
      {:ok, payload} ->
        result_response(id, tool_result(payload, false))

      {:error, :unknown_tool} ->
        error_response(id, -32_602, "Unknown tool: #{tool_name}")

      {:error, message} when is_binary(message) ->
        result_response(id, tool_result(%{"error" => message}, true))
    end
  end

  defp dispatch("tools/call", id, _params) do
    error_response(id, -32_602, "tools/call requires a string tool name")
  end

  defp dispatch(method, id, _params) do
    error_response(id, -32_601, "Method not found: #{method}")
  end

  defp tool_result(payload, is_error) do
    %{
      "content" => [%{"type" => "text", "text" => Jason.encode!(payload, pretty: true)}],
      "structuredContent" => payload,
      "isError" => is_error
    }
  end

  defp result_response(id, result) do
    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  defp error_response(id, code, message) do
    %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
  end
end
