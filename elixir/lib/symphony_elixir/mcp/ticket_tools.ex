defmodule SymphonyElixir.MCP.TicketTools do
  @moduledoc """
  MCP tool definitions and execution for reading, adding, and editing tickets
  in the configured tracker (Linear or memory).
  """

  alias SymphonyElixir.{Config, Linear.Issue, Tracker}

  @doc "MCP tool specifications served by `tools/list`."
  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => "list_tickets",
        "title" => "List tickets",
        "description" =>
          "Lists tickets in the configured tracker project. Optionally filter by state names; " <>
            "defaults to every configured active and terminal state.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "states" => %{
              "type" => "array",
              "items" => %{"type" => "string"},
              "description" => "State names to filter by, e.g. [\"Todo\", \"In Progress\"]"
            }
          },
          "additionalProperties" => false
        }
      },
      %{
        "name" => "get_ticket",
        "title" => "Get ticket",
        "description" => "Reads one ticket by its tracker id.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "id" => %{"type" => "string", "description" => "Tracker id of the ticket"}
          },
          "required" => ["id"],
          "additionalProperties" => false
        }
      },
      %{
        "name" => "create_ticket",
        "title" => "Create ticket",
        "description" => "Adds a new ticket to the configured tracker project.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "title" => %{"type" => "string", "description" => "Ticket title"},
            "description" => %{"type" => "string", "description" => "Ticket body in Markdown"},
            "state" => %{"type" => "string", "description" => "Initial state name, e.g. \"Todo\""}
          },
          "required" => ["title"],
          "additionalProperties" => false
        }
      },
      %{
        "name" => "update_ticket",
        "title" => "Update ticket",
        "description" => "Edits an existing ticket. Provide at least one of title, description, or state.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "id" => %{"type" => "string", "description" => "Tracker id of the ticket"},
            "title" => %{"type" => "string", "description" => "New ticket title"},
            "description" => %{"type" => "string", "description" => "New ticket body in Markdown"},
            "state" => %{"type" => "string", "description" => "New state name, e.g. \"Done\""}
          },
          "required" => ["id"],
          "additionalProperties" => false
        }
      }
    ]
  end

  @doc """
  Executes a tool call. Returns `{:ok, payload}` with a JSON-encodable result,
  `{:error, message}` for tool-level failures, or `{:error, :unknown_tool}`.
  """
  @spec call(String.t(), map()) :: {:ok, map()} | {:error, String.t() | :unknown_tool}
  def call("list_tickets", arguments) do
    states =
      case Map.get(arguments, "states") do
        states when is_list(states) and states != [] -> Enum.map(states, &to_string/1)
        _ -> default_states()
      end

    case Tracker.fetch_issues_by_states(states) do
      {:ok, issues} ->
        {:ok, %{"tickets" => Enum.map(issues, &render_ticket/1), "states" => states}}

      {:error, reason} ->
        {:error, "Failed to list tickets: #{inspect(reason)}"}
    end
  end

  def call("get_ticket", %{"id" => id}) when is_binary(id) and id != "" do
    case Tracker.fetch_issue_states_by_ids([id]) do
      {:ok, [issue | _]} -> {:ok, %{"ticket" => render_ticket(issue)}}
      {:ok, []} -> {:error, "Ticket not found: #{id}"}
      {:error, reason} -> {:error, "Failed to read ticket: #{inspect(reason)}"}
    end
  end

  def call("get_ticket", _arguments), do: {:error, "get_ticket requires a non-empty string id"}

  def call("create_ticket", arguments) do
    case issue_attrs(arguments) do
      %{title: title} = attrs when is_binary(title) and title != "" ->
        case Tracker.create_issue(attrs) do
          {:ok, issue} -> {:ok, %{"ticket" => render_ticket(issue)}}
          {:error, reason} -> {:error, "Failed to create ticket: #{inspect(reason)}"}
        end

      _ ->
        {:error, "create_ticket requires a non-empty string title"}
    end
  end

  def call("update_ticket", %{"id" => id} = arguments) when is_binary(id) and id != "" do
    case issue_attrs(arguments) do
      attrs when attrs == %{} ->
        {:error, "update_ticket requires at least one of title, description, or state"}

      attrs ->
        case Tracker.update_issue(id, attrs) do
          {:ok, issue} -> {:ok, %{"ticket" => render_ticket(issue)}}
          {:error, reason} -> {:error, "Failed to update ticket: #{inspect(reason)}"}
        end
    end
  end

  def call("update_ticket", _arguments), do: {:error, "update_ticket requires a non-empty string id"}

  def call(_tool_name, _arguments), do: {:error, :unknown_tool}

  defp issue_attrs(arguments) do
    [:title, :description, :state]
    |> Enum.reduce(%{}, fn key, attrs ->
      case Map.get(arguments, Atom.to_string(key)) do
        value when is_binary(value) and value != "" -> Map.put(attrs, key, value)
        _ -> attrs
      end
    end)
  end

  defp default_states do
    tracker = Config.settings!().tracker
    Enum.uniq(tracker.active_states ++ tracker.terminal_states)
  end

  defp render_ticket(%Issue{} = issue) do
    %{
      "id" => issue.id,
      "identifier" => issue.identifier,
      "title" => issue.title,
      "description" => issue.description,
      "state" => issue.state,
      "priority" => issue.priority,
      "labels" => issue.labels,
      "url" => issue.url,
      "created_at" => render_datetime(issue.created_at),
      "updated_at" => render_datetime(issue.updated_at)
    }
  end

  defp render_ticket(issue) when is_map(issue), do: issue

  defp render_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp render_datetime(_datetime), do: nil
end
