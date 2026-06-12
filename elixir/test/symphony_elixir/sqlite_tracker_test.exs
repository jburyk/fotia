defmodule SymphonyElixir.SqliteTrackerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Tracker.Sqlite
  alias SymphonyElixir.Tracker.Sqlite.NifLoader

  setup do
    db_path = sqlite_db_path()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: db_path,
      tracker_active_states: ["Todo", "In Progress"],
      tracker_terminal_states: ["Done", "Cancelled"]
    )

    on_exit(fn -> cleanup_db(db_path) end)

    %{db_path: db_path}
  end

  test "config accepts the sqlite tracker kind without Linear credentials" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_api_token: nil,
      tracker_project_slug: nil
    )

    assert :ok = Config.validate!()
    assert Config.settings!().tracker.database == "symphony.db"
    assert Tracker.adapter() == Sqlite
  end

  test "config rejects a blank sqlite database path" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "sqlite", tracker_database: " ")

    assert {:error, :missing_sqlite_database} = Config.validate!()
  end

  test "create_issue assigns sequential identifiers, defaults, and branch names" do
    assert {:ok, first} = Sqlite.create_issue(%{title: "  First issue!  "})
    assert {:ok, second} = Sqlite.create_issue(%{title: "Second"})

    assert first.identifier == "SYM-1"
    assert second.identifier == "SYM-2"
    assert first.title == "First issue!"
    assert first.state == "Todo"
    assert first.priority == 0
    assert first.labels == []
    assert first.description == nil
    assert first.assigned_to_worker
    assert first.branch_name == "sym-1-first-issue"
    assert %DateTime{} = first.created_at
    assert %DateTime{} = first.updated_at
    assert is_binary(first.id) and first.id != second.id
  end

  test "create_issue applies explicit fields and normalizes labels and priority" do
    assert {:ok, issue} =
             Sqlite.create_issue(%{
               title: "Styled",
               description: "Some body",
               priority: "2",
               state: "In Progress",
               labels: ["agent", " agent ", "", "infra"],
               assigned_to_worker: false
             })

    assert issue.state == "In Progress"
    assert issue.priority == 2
    assert issue.description == "Some body"
    assert issue.labels == ["agent", "infra"]
    refute issue.assigned_to_worker

    assert {:ok, fallback} = Sqlite.create_issue(%{title: "***", priority: "nope", state: "  ", description: "  "})
    assert fallback.state == "Todo"
    assert fallback.priority == 0
    assert fallback.description == nil
    assert fallback.branch_name == "sym-2"
  end

  test "create_issue requires a title" do
    assert {:error, :title_required} = Sqlite.create_issue(%{})
    assert {:error, :title_required} = Sqlite.create_issue(%{title: "   "})
    assert {:error, :title_required} = Sqlite.create_issue(%{title: 42})
  end

  test "list_issues orders by priority then creation" do
    {:ok, none} = Sqlite.create_issue(%{title: "No priority", priority: 0})
    {:ok, low} = Sqlite.create_issue(%{title: "Low", priority: 4})
    {:ok, urgent} = Sqlite.create_issue(%{title: "Urgent", priority: 1})

    assert {:ok, issues} = Sqlite.list_issues()
    assert Enum.map(issues, & &1.id) == [urgent.id, low.id, none.id]
  end

  test "get_issue returns the issue or an error" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Find me"})

    assert {:ok, found} = Sqlite.get_issue(issue.id)
    assert found.identifier == issue.identifier
    assert {:error, :issue_not_found} = Sqlite.get_issue("missing")
  end

  test "update_issue updates the provided fields only" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Original", description: "Keep me"})

    assert {:ok, updated} =
             Sqlite.update_issue(issue.id, %{
               title: "Renamed",
               priority: 1,
               state: "In Progress",
               labels: ["x"],
               assigned_to_worker: false,
               ignored: "value"
             })

    assert updated.title == "Renamed"
    assert updated.priority == 1
    assert updated.state == "In Progress"
    assert updated.labels == ["x"]
    refute updated.assigned_to_worker
    assert updated.description == "Keep me"
    assert updated.branch_name == issue.branch_name

    assert {:ok, cleared} = Sqlite.update_issue(issue.id, %{description: "  "})
    assert cleared.description == nil
  end

  test "update_issue validates input and target" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Valid"})

    assert {:error, :title_required} = Sqlite.update_issue(issue.id, %{title: " "})
    assert {:error, :issue_not_found} = Sqlite.update_issue("missing", %{title: "New"})
  end

  test "update_issue_state moves the issue between states" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Movable"})

    assert :ok = Sqlite.update_issue_state(issue.id, "Done")
    assert {:ok, moved} = Sqlite.get_issue(issue.id)
    assert moved.state == "Done"

    assert {:error, :issue_not_found} = Sqlite.update_issue_state("missing", "Done")
  end

  test "create_comment stores comments readable via list_comments" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Discussed"})

    assert :ok = Sqlite.create_comment(issue.id, "First note")
    assert :ok = Sqlite.create_comment(issue.id, "Second note")
    assert {:error, :issue_not_found} = Sqlite.create_comment("missing", "Nope")

    assert {:ok, comments} = Sqlite.list_comments(issue.id)
    assert Enum.map(comments, & &1.body) == ["First note", "Second note"]
    assert Enum.all?(comments, &match?(%DateTime{}, &1.created_at))
    assert {:ok, []} = Sqlite.list_comments("missing")
  end

  test "fetch_candidate_issues returns only issues in active states" do
    {:ok, todo} = Sqlite.create_issue(%{title: "Todo issue", state: "Todo"})
    {:ok, _done} = Sqlite.create_issue(%{title: "Done issue", state: "Done"})

    assert {:ok, candidates} = Sqlite.fetch_candidate_issues()
    assert Enum.map(candidates, & &1.id) == [todo.id]
  end

  test "fetch_issues_by_states matches states case-insensitively" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Cased", state: "In Progress"})

    assert {:ok, [matched]} = Sqlite.fetch_issues_by_states(["in progress", "IN PROGRESS", " "])
    assert matched.id == issue.id
    assert {:ok, []} = Sqlite.fetch_issues_by_states([])
    assert {:ok, []} = Sqlite.fetch_issues_by_states(["Unknown"])
  end

  test "fetch_issue_states_by_ids returns the requested issues" do
    {:ok, first} = Sqlite.create_issue(%{title: "One"})
    {:ok, _second} = Sqlite.create_issue(%{title: "Two"})

    assert {:ok, [fetched]} = Sqlite.fetch_issue_states_by_ids([first.id, first.id, "missing"])
    assert fetched.id == first.id
    assert {:ok, []} = Sqlite.fetch_issue_states_by_ids([])
  end

  test "tracker facade routes through the sqlite adapter" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Via facade"})

    assert :ok = Tracker.update_issue_state(issue.id, "Done")
    assert {:ok, [fetched]} = Tracker.fetch_issue_states_by_ids([issue.id])
    assert fetched.state == "Done"
    assert {:ok, []} = Tracker.fetch_candidate_issues()
    assert {:ok, [_done]} = Tracker.fetch_issues_by_states(["done"])
    assert :ok = Tracker.create_comment(issue.id, "From facade")
  end

  test "writes broadcast change notifications to subscribers" do
    assert :ok = Sqlite.subscribe()

    {:ok, issue} = Sqlite.create_issue(%{title: "Notify"})
    assert_receive :tracker_issues_changed

    {:ok, _updated} = Sqlite.update_issue(issue.id, %{priority: 1})
    assert_receive :tracker_issues_changed

    :ok = Sqlite.update_issue_state(issue.id, "Done")
    assert_receive :tracker_issues_changed

    :ok = Sqlite.create_comment(issue.id, "Ping")
    assert_receive :tracker_issues_changed
  end

  test "resolve_database_path expands home references and falls back to the default" do
    assert Sqlite.resolve_database_path(nil) == Path.expand("symphony.db")
    assert Sqlite.resolve_database_path("") == Path.expand("symphony.db")
    assert Sqlite.resolve_database_path(123) == Path.expand("symphony.db")
    assert Sqlite.resolve_database_path("relative/issues.db") == Path.expand("relative/issues.db")
    assert Sqlite.resolve_database_path("~/issues.db") == Path.expand(Path.join(System.user_home!(), "issues.db"))
  end

  test "create_issue uses Todo when no active states are configured", %{db_path: db_path} do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: db_path,
      tracker_active_states: []
    )

    assert {:ok, issue} = Sqlite.create_issue(%{title: "Stateless"})
    assert issue.state == "Todo"
  end

  test "fetch_issues_by_states ignores non-binary state names" do
    assert {:ok, []} = Sqlite.fetch_issues_by_states([nil, 42])
  end

  test "create_issue rolls back when the identifier collides", %{db_path: db_path} do
    {:ok, _first} = Sqlite.create_issue(%{title: "First"})
    run_sql!(db_path, "UPDATE issue_sequence SET next_value = 0 WHERE id = 1")

    assert {:error, _reason} = Sqlite.create_issue(%{title: "Collides"})

    run_sql!(db_path, "UPDATE issue_sequence SET next_value = 1 WHERE id = 1")
    assert {:ok, second} = Sqlite.create_issue(%{title: "Recovered"})
    assert second.identifier == "SYM-2"
  end

  test "issues tolerate corrupted labels and timestamps", %{db_path: db_path} do
    {:ok, issue} = Sqlite.create_issue(%{title: "Corruptible", labels: ["ok"]})

    run_sql!(db_path, "UPDATE issues SET labels = 'not json', created_at = 'not a timestamp'")

    assert {:ok, fetched} = Sqlite.get_issue(issue.id)
    assert fetched.labels == []
    assert fetched.created_at == nil
  end

  test "operations surface database open failures" do
    invalid_dir = Path.join(System.tmp_dir!(), "symphony-sqlite-not-a-dir-#{System.unique_integer([:positive])}")
    File.write!(invalid_dir, "occupied")
    on_exit(fn -> File.rm(invalid_dir) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: normalize_path(Path.join(invalid_dir, "nested/issues.db"))
    )

    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.list_issues()
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.get_issue("any")
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.create_issue(%{title: "Doomed"})
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.update_issue("any", %{title: "Doomed"})
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.update_issue_state("any", "Done")
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.create_comment("any", "Doomed")
    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.list_comments("any")
  end

  test "operations surface unopenable database files" do
    db_dir = Path.join(System.tmp_dir!(), "symphony-sqlite-dir-#{System.unique_integer([:positive])}")
    File.mkdir_p!(db_dir)
    on_exit(fn -> File.rmdir(db_dir) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: normalize_path(db_dir)
    )

    assert {:error, {:sqlite_open_failed, _reason}} = Sqlite.list_issues()
  end

  test "operations surface schema initialization failures" do
    db_path = sqlite_db_path()
    on_exit(fn -> cleanup_db(db_path) end)
    run_sql!(db_path, "CREATE TABLE issue_sequence (wrong_column TEXT)")

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: db_path
    )

    assert {:error, _reason} = Sqlite.list_issues()
  end

  test "nif loader resolves the exqlite library on disk under mix" do
    assert NifLoader.ensure_available() == :ok
    assert NifLoader.nif_on_disk?()
    refute NifLoader.nif_on_disk?(:no_such_application)
    assert NifLoader.escript_dir(fn -> ~c"/opt/symphony/bin/symphony" end) == "/opt/symphony/bin"
    assert NifLoader.escript_dir(fn -> throw(:not_an_escript) end) == nil
  end

  test "nif loader errors when no candidate directory exists" do
    saved = System.get_env("SYMPHONY_EXQLITE_DIR")
    System.delete_env("SYMPHONY_EXQLITE_DIR")
    on_exit(fn -> restore_env("SYMPHONY_EXQLITE_DIR", saved) end)

    assert NifLoader.ensure_available(false) ==
             {:error, :exqlite_nif_unavailable}
  end

  test "nif loader builds candidate directories from the env override and escript location" do
    assert NifLoader.candidate_ebin_dirs(nil, nil) == []
    assert NifLoader.candidate_ebin_dirs(nil, "") == []

    assert NifLoader.candidate_ebin_dirs("/opt/symphony/bin", "/custom/exqlite") == [
             Path.join("/custom/exqlite", "ebin"),
             Path.join(["/opt/symphony/bin", "exqlite", "ebin"]),
             Path.expand("/opt/symphony/_build/dev/lib/exqlite/ebin"),
             Path.expand("/opt/symphony/_build/prod/lib/exqlite/ebin")
           ]
  end

  test "nif loader adds the first existing candidate to the code path" do
    missing = Path.join(System.tmp_dir!(), "symphony-missing-#{System.unique_integer([:positive])}")
    existing = Path.join(System.tmp_dir!(), "symphony-nif-ebin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(existing)

    on_exit(fn ->
      :code.del_path(String.to_charlist(existing))
      File.rmdir(existing)
    end)

    assert NifLoader.add_first_existing([missing]) == {:error, :exqlite_nif_unavailable}
    assert NifLoader.add_first_existing([missing, existing]) == :ok

    normalized_existing = existing |> Path.expand() |> String.downcase()

    assert Enum.any?(:code.get_path(), fn entry ->
             entry |> to_string() |> Path.expand() |> String.downcase() == normalized_existing
           end)
  end

  defp run_sql!(db_path, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(db_path)
    :ok = Exqlite.Sqlite3.execute(conn, sql)
    :ok = Exqlite.Sqlite3.close(conn)
  end

  defp sqlite_db_path do
    System.tmp_dir!()
    |> Path.join("symphony-sqlite-test-#{System.unique_integer([:positive])}.db")
    |> normalize_path()
  end

  defp normalize_path(path), do: String.replace(path, "\\", "/")

  defp cleanup_db(db_path) do
    Enum.each([db_path, db_path <> "-wal", db_path <> "-shm", db_path <> "-journal"], &File.rm/1)
  end
end
