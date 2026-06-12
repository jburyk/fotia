defmodule SymphonyElixir.Tracker.Sqlite do
  @moduledoc """
  SQLite-backed tracker adapter that stores issues in a local database file.

  The database location comes from `tracker.database` in `WORKFLOW.md`. The
  orchestrator consumes issues through the `SymphonyElixir.Tracker` behaviour,
  while the Kanban board (`/board`) uses the additional CRUD functions in this
  module to list, create, and edit issues.
  """

  @behaviour SymphonyElixir.Tracker

  alias Exqlite.Sqlite3
  alias SymphonyElixir.Config
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Tracker.Sqlite.NifLoader

  @identifier_prefix "SYM"
  @pubsub_topic "tracker:sqlite"
  @default_database "symphony.db"

  @issue_columns "id, identifier, title, description, priority, state, labels, assignee_id, " <>
                   "assigned_to_worker, branch_name, url, created_at, updated_at"

  @issue_order "CASE WHEN priority = 0 THEN 99 ELSE priority END ASC, created_at ASC, identifier ASC"

  @schema_statements [
    """
    CREATE TABLE IF NOT EXISTS issues (
      id TEXT PRIMARY KEY,
      identifier TEXT NOT NULL UNIQUE,
      title TEXT NOT NULL,
      description TEXT,
      priority INTEGER NOT NULL DEFAULT 0,
      state TEXT NOT NULL,
      labels TEXT NOT NULL DEFAULT '[]',
      assignee_id TEXT,
      assigned_to_worker INTEGER NOT NULL DEFAULT 1,
      branch_name TEXT,
      url TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS issue_comments (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      issue_id TEXT NOT NULL,
      body TEXT NOT NULL,
      created_at TEXT NOT NULL
    )
    """,
    "CREATE TABLE IF NOT EXISTS issue_sequence (id INTEGER PRIMARY KEY CHECK (id = 1), next_value INTEGER NOT NULL)",
    "INSERT OR IGNORE INTO issue_sequence (id, next_value) VALUES (1, 0)",
    "CREATE INDEX IF NOT EXISTS issues_state_idx ON issues (state)",
    "CREATE INDEX IF NOT EXISTS issue_comments_issue_idx ON issue_comments (issue_id)"
  ]

  @type comment :: %{id: integer(), body: String.t(), created_at: DateTime.t() | nil}

  ## Tracker behaviour

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    fetch_issues_by_states(Config.settings!().tracker.active_states)
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized =
      state_names
      |> Enum.map(&normalize_state/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if normalized == [] do
      {:ok, []}
    else
      sql =
        "SELECT #{@issue_columns} FROM issues WHERE lower(state) IN (#{placeholders(normalized)}) ORDER BY #{@issue_order}"

      issue_query(sql, normalized)
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = Enum.uniq(issue_ids)

    if ids == [] do
      {:ok, []}
    else
      sql = "SELECT #{@issue_columns} FROM issues WHERE id IN (#{placeholders(ids)}) ORDER BY #{@issue_order}"
      issue_query(sql, ids)
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    result =
      with_db(fn conn ->
        if issue_exists?(conn, issue_id) do
          exec(conn, "INSERT INTO issue_comments (issue_id, body, created_at) VALUES (?, ?, ?)", [
            issue_id,
            body,
            now_iso()
          ])
        else
          {:error, :issue_not_found}
        end
      end)

    broadcast_on_success(result)
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) when is_binary(issue_id) and is_binary(state_name) do
    result = with_db(&do_update_issue_state(&1, issue_id, state_name))
    broadcast_on_success(result)
  end

  ## Board CRUD

  @spec list_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def list_issues do
    issue_query("SELECT #{@issue_columns} FROM issues ORDER BY #{@issue_order}", [])
  end

  @spec get_issue(String.t()) :: {:ok, Issue.t()} | {:error, term()}
  def get_issue(issue_id) when is_binary(issue_id) do
    with {:ok, issues} <- issue_query("SELECT #{@issue_columns} FROM issues WHERE id = ?", [issue_id]) do
      case issues do
        [issue] -> {:ok, issue}
        [] -> {:error, :issue_not_found}
      end
    end
  end

  @spec create_issue(map()) :: {:ok, Issue.t()} | {:error, term()}
  def create_issue(attrs) when is_map(attrs) do
    with {:ok, title} <- required_title(Map.get(attrs, :title)) do
      state = default_state(Map.get(attrs, :state))
      now = now_iso()
      id = generate_id()

      result = with_db(&do_create_issue(&1, id, title, state, now, attrs))
      broadcast_on_success(result)
    end
  end

  @spec update_issue(String.t(), map()) :: {:ok, Issue.t()} | {:error, term()}
  def update_issue(issue_id, attrs) when is_binary(issue_id) and is_map(attrs) do
    with {:ok, assignments, params} <- update_assignments(attrs) do
      result = with_db(&do_update_issue(&1, issue_id, assignments, params))
      broadcast_on_success(result)
    end
  end

  @spec list_comments(String.t()) :: {:ok, [comment()]} | {:error, term()}
  def list_comments(issue_id) when is_binary(issue_id) do
    result =
      with_db(fn conn ->
        query_rows(conn, "SELECT id, body, created_at FROM issue_comments WHERE issue_id = ? ORDER BY id ASC", [
          issue_id
        ])
      end)

    with {:ok, rows} <- result do
      {:ok, Enum.map(rows, fn [id, body, created_at] -> %{id: id, body: body, created_at: parse_datetime(created_at)} end)}
    end
  end

  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(SymphonyElixir.PubSub, @pubsub_topic)
  end

  ## Internals

  defp do_update_issue_state(conn, issue_id, state_name) do
    with :ok <-
           exec(conn, "UPDATE issues SET state = ?, updated_at = ? WHERE id = ?", [
             state_name,
             now_iso(),
             issue_id
           ]) do
      if Sqlite3.changes(conn) == {:ok, 1}, do: :ok, else: {:error, :issue_not_found}
    end
  end

  defp do_create_issue(conn, id, title, state, now, attrs) do
    with :ok <- exec(conn, "BEGIN IMMEDIATE", []),
         {:ok, sequence} <- next_sequence(conn),
         identifier = "#{@identifier_prefix}-#{sequence}",
         :ok <-
           exec(
             conn,
             """
             INSERT INTO issues
               (id, identifier, title, description, priority, state, labels, assignee_id,
                assigned_to_worker, branch_name, url, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             """,
             [
               id,
               identifier,
               title,
               normalize_optional_text(Map.get(attrs, :description)),
               normalize_priority(Map.get(attrs, :priority)),
               state,
               encode_labels(Map.get(attrs, :labels)),
               nil,
               bool_to_int(Map.get(attrs, :assigned_to_worker, true)),
               branch_name(identifier, title),
               nil,
               now,
               now
             ]
           ),
         :ok <- exec(conn, "COMMIT", []) do
      fetch_one(conn, id)
    else
      error ->
        _ = exec(conn, "ROLLBACK", [])
        error
    end
  end

  defp do_update_issue(conn, issue_id, assignments, params) do
    sql = "UPDATE issues SET #{Enum.join(assignments, ", ")} WHERE id = ?"

    with :ok <- exec(conn, sql, params ++ [issue_id]) do
      if Sqlite3.changes(conn) == {:ok, 1} do
        fetch_one(conn, issue_id)
      else
        {:error, :issue_not_found}
      end
    end
  end

  defp issue_query(sql, params) do
    with {:ok, rows} <- with_db(fn conn -> query_rows(conn, sql, params) end) do
      {:ok, Enum.map(rows, &row_to_issue/1)}
    end
  end

  # Only called right after a successful insert or update on the same
  # connection, so the row is guaranteed to exist.
  defp fetch_one(conn, issue_id) do
    with {:ok, [row]} <- query_rows(conn, "SELECT #{@issue_columns} FROM issues WHERE id = ?", [issue_id]) do
      {:ok, row_to_issue(row)}
    end
  end

  defp issue_exists?(conn, issue_id) do
    match?({:ok, [[1]]}, query_rows(conn, "SELECT 1 FROM issues WHERE id = ?", [issue_id]))
  end

  # The sequence row is seeded by ensure_schema, so the update always returns it.
  defp next_sequence(conn) do
    with {:ok, [[sequence]]} <-
           query_rows(conn, "UPDATE issue_sequence SET next_value = next_value + 1 WHERE id = 1 RETURNING next_value", []) do
      {:ok, sequence}
    end
  end

  defp update_assignments(attrs) do
    base =
      Enum.reduce_while(attrs, {:ok, [], []}, fn
        {:title, value}, {:ok, assignments, params} ->
          case required_title(value) do
            {:ok, title} -> {:cont, {:ok, ["title = ?" | assignments], [title | params]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:description, value}, {:ok, assignments, params} ->
          {:cont, {:ok, ["description = ?" | assignments], [normalize_optional_text(value) | params]}}

        {:priority, value}, {:ok, assignments, params} ->
          {:cont, {:ok, ["priority = ?" | assignments], [normalize_priority(value) | params]}}

        {:state, value}, {:ok, assignments, params} ->
          {:cont, {:ok, ["state = ?" | assignments], [default_state(value) | params]}}

        {:labels, value}, {:ok, assignments, params} ->
          {:cont, {:ok, ["labels = ?" | assignments], [encode_labels(value) | params]}}

        {:assigned_to_worker, value}, {:ok, assignments, params} ->
          {:cont, {:ok, ["assigned_to_worker = ?" | assignments], [bool_to_int(value) | params]}}

        {_key, _value}, acc ->
          {:cont, acc}
      end)

    case base do
      {:ok, assignments, params} ->
        {:ok, Enum.reverse(["updated_at = ?" | assignments]), Enum.reverse([now_iso() | params])}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp with_db(fun) do
    path = database_path()

    with :ok <- NifLoader.ensure_available(),
         :ok <- ensure_parent_dir(path) do
      case Sqlite3.open(path) do
        {:ok, conn} ->
          try do
            with :ok <- Sqlite3.execute(conn, "PRAGMA busy_timeout = 5000"),
                 :ok <- ensure_schema(conn) do
              fun.(conn)
            end
          after
            Sqlite3.close(conn)
          end

        {:error, reason} ->
          {:error, {:sqlite_open_failed, reason}}
      end
    end
  end

  defp ensure_parent_dir(path) do
    case File.mkdir_p(Path.dirname(path)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:sqlite_open_failed, reason}}
    end
  end

  defp ensure_schema(conn) do
    Enum.reduce_while(@schema_statements, :ok, fn statement, :ok ->
      case Sqlite3.execute(conn, statement) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc false
  @spec resolve_database_path(term()) :: Path.t()
  def resolve_database_path(configured) do
    raw = if is_binary(configured) and configured != "", do: configured, else: @default_database

    raw
    |> expand_home()
    |> Path.expand()
  end

  defp database_path do
    resolve_database_path(Config.settings!().tracker.database)
  end

  defp expand_home("~/" <> rest), do: Path.join(System.user_home!(), rest)
  defp expand_home(path), do: path

  defp normalize_state(state) when is_binary(state) do
    state
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_state(_state), do: ""

  defp query_rows(conn, sql, params) do
    with {:ok, statement} <- Sqlite3.prepare(conn, sql),
         :ok <- Sqlite3.bind(statement, params),
         {:ok, rows} <- Sqlite3.fetch_all(conn, statement),
         :ok <- Sqlite3.release(conn, statement) do
      {:ok, rows}
    end
  end

  defp exec(conn, sql, params) do
    case query_rows(conn, sql, params) do
      {:ok, _rows} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp placeholders(values) do
    Enum.map_join(values, ", ", fn _value -> "?" end)
  end

  defp row_to_issue([
         id,
         identifier,
         title,
         description,
         priority,
         state,
         labels,
         assignee_id,
         assigned_to_worker,
         branch_name,
         url,
         created_at,
         updated_at
       ]) do
    %Issue{
      id: id,
      identifier: identifier,
      title: title,
      description: description,
      priority: priority,
      state: state,
      labels: decode_labels(labels),
      assignee_id: assignee_id,
      assigned_to_worker: assigned_to_worker == 1,
      branch_name: branch_name,
      url: url,
      blocked_by: [],
      created_at: parse_datetime(created_at),
      updated_at: parse_datetime(updated_at)
    }
  end

  defp required_title(title) when is_binary(title) do
    case String.trim(title) do
      "" -> {:error, :title_required}
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_title(_title), do: {:error, :title_required}

  defp default_state(state) when is_binary(state) do
    case String.trim(state) do
      "" -> first_active_state()
      trimmed -> trimmed
    end
  end

  defp default_state(_state), do: first_active_state()

  defp first_active_state do
    case Config.settings!().tracker.active_states do
      [first | _rest] -> first
      _empty -> "Todo"
    end
  end

  defp normalize_optional_text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp normalize_optional_text(_value), do: nil

  defp normalize_priority(value) when is_integer(value) and value >= 0 and value <= 4, do: value

  defp normalize_priority(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> normalize_priority(parsed)
      _other -> 0
    end
  end

  defp normalize_priority(_value), do: 0

  defp encode_labels(labels) when is_list(labels) do
    labels
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Jason.encode!()
  end

  defp encode_labels(_labels), do: "[]"

  defp decode_labels(labels) when is_binary(labels) do
    case Jason.decode(labels) do
      {:ok, decoded} when is_list(decoded) -> Enum.filter(decoded, &is_binary/1)
      _other -> []
    end
  end

  defp bool_to_int(value) when value in [true, "true", 1], do: 1
  defp bool_to_int(_value), do: 0

  defp branch_name(identifier, title) do
    slug =
      title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)
      |> String.trim("-")

    base = String.downcase(identifier)
    if slug == "", do: base, else: "#{base}-#{slug}"
  end

  defp generate_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp now_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, parsed, _offset} -> parsed
      _error -> nil
    end
  end

  defp broadcast_on_success({:error, _reason} = error), do: error

  defp broadcast_on_success(result) do
    if Process.whereis(SymphonyElixir.PubSub) do
      Phoenix.PubSub.broadcast(SymphonyElixir.PubSub, @pubsub_topic, :tracker_issues_changed)
    end

    result
  end
end
