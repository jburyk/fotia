defmodule SymphonyElixirWeb.BoardLiveTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias SymphonyElixir.Tracker.Sqlite

  @endpoint SymphonyElixirWeb.Endpoint

  setup do
    db_path = sqlite_db_path()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "sqlite",
      tracker_database: db_path,
      tracker_active_states: ["Todo", "In Progress"],
      tracker_terminal_states: ["Done"]
    )

    start_test_endpoint()

    on_exit(fn -> cleanup_db(db_path) end)

    %{db_path: db_path}
  end

  test "renders one column per configured state" do
    {:ok, _view, html} = live(build_conn(), "/board")

    assert html =~ "Kanban Board"
    assert html =~ ~s(data-column-state="Todo")
    assert html =~ ~s(data-column-state="In Progress")
    assert html =~ ~s(data-column-state="Done")
    assert html =~ "No issues."
  end

  test "shows a notice when the tracker is not sqlite" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear")

    {:ok, _view, html} = live(build_conn(), "/board")

    assert html =~ "Kanban board unavailable"
    refute html =~ "kanban-board"
  end

  test "shows a notice when configuration is invalid" do
    write_workflow_file!(Workflow.workflow_file_path(), poll_interval_ms: -5)

    {:ok, _view, html} = live(build_conn(), "/board")

    assert html =~ "Kanban board unavailable"
    assert html =~ "not configured"
  end

  test "creates an issue through the modal form" do
    {:ok, view, _html} = live(build_conn(), "/board")

    view |> element("button[phx-click=new_issue][phx-value-state='In Progress']") |> render_click()

    html =
      view
      |> form("form")
      |> render_submit(%{
        "issue" => %{
          "title" => "Board created issue",
          "description" => "Through the modal",
          "priority" => "1",
          "state" => "In Progress",
          "labels" => "agent, infra",
          "assigned_to_worker" => "true"
        }
      })

    assert html =~ "Board created issue"
    assert html =~ "SYM-1"
    assert html =~ "Urgent"
    assert html =~ "agent"

    assert {:ok, [issue]} = Sqlite.list_issues()
    assert issue.state == "In Progress"
    assert issue.labels == ["agent", "infra"]
  end

  test "rejects an issue without a title and keeps the modal open" do
    {:ok, view, _html} = live(build_conn(), "/board")

    view |> element("header.hero-card button[phx-click=new_issue]") |> render_click()

    html =
      view
      |> form("form")
      |> render_submit(%{"issue" => %{"title" => "  ", "state" => "Todo"}})

    assert html =~ "Title is required."
    assert {:ok, []} = Sqlite.list_issues()
  end

  test "edits an existing issue from the card modal" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Editable", state: "Todo"})
    :ok = Sqlite.create_comment(issue.id, "Agent progress note")

    {:ok, view, html} = live(build_conn(), "/board")
    assert html =~ "Editable"

    modal_html = view |> element("article[data-issue-id='#{issue.id}']") |> render_click()
    assert modal_html =~ "Edit #{issue.identifier}"
    assert modal_html =~ "Agent progress note"

    html =
      view
      |> form("form")
      |> render_submit(%{
        "issue" => %{
          "title" => "Edited title",
          "description" => "",
          "priority" => "3",
          "state" => "Done",
          "labels" => "",
          "assigned_to_worker" => "false"
        }
      })

    assert html =~ "Edited title"
    refute html =~ "Editable"

    assert {:ok, updated} = Sqlite.get_issue(issue.id)
    assert updated.title == "Edited title"
    assert updated.state == "Done"
    refute updated.assigned_to_worker
  end

  test "closing the modal discards the form" do
    {:ok, view, _html} = live(build_conn(), "/board")

    view |> element("header.hero-card button[phx-click=new_issue]") |> render_click()
    html = view |> element("footer.board-modal-footer button[phx-click=close_modal]") |> render_click()

    refute html =~ "board-modal"
  end

  test "editing a removed issue surfaces a board error" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Ghost"})
    {:ok, view, _html} = live(build_conn(), "/board")

    html = render_hook(view, "move_issue", %{"id" => "missing", "state" => "Done"})
    assert html =~ "Issue not found"

    html = render_hook(view, "move_issue", %{"id" => issue.id, "state" => "Done"})
    refute html =~ "Issue not found"
  end

  test "moves an issue between columns via the drag-and-drop hook" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Draggable", state: "Todo"})
    {:ok, view, _html} = live(build_conn(), "/board")

    render_hook(view, "move_issue", %{"id" => issue.id, "state" => "In Progress"})

    assert {:ok, moved} = Sqlite.get_issue(issue.id)
    assert moved.state == "In Progress"
  end

  test "renders columns for issue states missing from the configuration" do
    {:ok, _issue} = Sqlite.create_issue(%{title: "Strange state", state: "Triage"})

    {:ok, _view, html} = live(build_conn(), "/board")

    assert html =~ ~s(data-column-state="Triage")
  end

  test "edit modal handles a missing issue gracefully" do
    {:ok, issue} = Sqlite.create_issue(%{title: "Temporary"})
    {:ok, view, _html} = live(build_conn(), "/board")

    :ok = Sqlite.update_issue_state(issue.id, "Done")
    html = render_click(view, "edit_issue", %{"id" => "missing"})

    assert html =~ "Issue not found"
  end

  test "refreshes when the tracker broadcasts a change" do
    {:ok, view, html} = live(build_conn(), "/board")
    refute html =~ "Late arrival"

    {:ok, _issue} = Sqlite.create_issue(%{title: "Late arrival"})
    send(view.pid, :tracker_issues_changed)

    assert render(view) =~ "Late arrival"
  end

  test "serves the board drag-and-drop script" do
    response = response(get(build_conn(), "/board.js"), 200)
    assert response =~ "SymphonyHooks"
    assert response =~ "KanbanBoard"

    html = html_response(get(build_conn(), "/board"), 200)
    assert html =~ ~r|/board\.js\?v=[0-9a-f]{12}|
    assert html =~ "hooks: window.SymphonyHooks || {}"
  end

  defp start_test_endpoint do
    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
  end

  defp sqlite_db_path do
    System.tmp_dir!()
    |> Path.join("symphony-board-test-#{System.unique_integer([:positive])}.db")
    |> String.replace("\\", "/")
  end

  defp cleanup_db(db_path) do
    Enum.each([db_path, db_path <> "-wal", db_path <> "-shm", db_path <> "-journal"], &File.rm/1)
  end
end
