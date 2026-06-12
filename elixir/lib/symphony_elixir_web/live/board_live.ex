defmodule SymphonyElixirWeb.BoardLive do
  @moduledoc """
  Kanban board for the SQLite-backed issue tracker.

  Renders one column per configured workflow state, supports creating and
  editing issues through a modal form, and moves issues between states via
  drag and drop (see `priv/static/board.js`).
  """

  use Phoenix.LiveView, layout: {SymphonyElixirWeb.Layouts, :app}

  alias SymphonyElixir.Config
  alias SymphonyElixir.Tracker.Sqlite

  @priority_options [{"None", 0}, {"Urgent", 1}, {"High", 2}, {"Medium", 3}, {"Low", 4}]
  @priority_names %{0 => "None", 1 => "Urgent", 2 => "High", 3 => "Medium", 4 => "Low"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:modal, nil)
      |> assign(:board_error, nil)
      |> load_settings()

    if connected?(socket) and socket.assigns.tracker_kind == "sqlite" do
      :ok = Sqlite.subscribe()
    end

    {:ok, load_board(socket)}
  end

  @impl true
  def handle_info(:tracker_issues_changed, socket) do
    {:noreply, load_board(socket)}
  end

  @impl true
  def handle_event("new_issue", params, socket) do
    issue_params = %{
      "title" => "",
      "description" => "",
      "priority" => "0",
      "state" => Map.get(params, "state", default_state(socket)),
      "labels" => "",
      "assigned_to_worker" => "true"
    }

    modal = %{mode: :new, issue_id: nil, comments: [], form_error: nil, params: issue_params}
    {:noreply, assign(socket, :modal, modal)}
  end

  @impl true
  def handle_event("edit_issue", %{"id" => issue_id}, socket) do
    case Sqlite.get_issue(issue_id) do
      {:ok, issue} ->
        comments =
          case Sqlite.list_comments(issue_id) do
            {:ok, listed} -> listed
            {:error, _reason} -> []
          end

        issue_params = %{
          "title" => issue.title || "",
          "description" => issue.description || "",
          "priority" => to_string(issue.priority || 0),
          "state" => issue.state || default_state(socket),
          "labels" => Enum.join(issue.labels, ", "),
          "assigned_to_worker" => to_string(issue.assigned_to_worker)
        }

        modal = %{mode: :edit, issue_id: issue.id, identifier: issue.identifier, comments: comments, form_error: nil, params: issue_params}
        {:noreply, assign(socket, :modal, modal)}

      {:error, reason} ->
        {:noreply, socket |> assign(:board_error, describe_error(reason)) |> load_board()}
    end
  end

  @impl true
  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, :modal, nil)}
  end

  @impl true
  def handle_event("save_issue", %{"issue" => issue_params}, socket) do
    attrs = %{
      title: Map.get(issue_params, "title", ""),
      description: Map.get(issue_params, "description", ""),
      priority: Map.get(issue_params, "priority", "0"),
      state: Map.get(issue_params, "state", ""),
      labels: parse_labels(Map.get(issue_params, "labels", "")),
      assigned_to_worker: Map.get(issue_params, "assigned_to_worker", "false") == "true"
    }

    result =
      case socket.assigns.modal do
        %{mode: :edit, issue_id: issue_id} when is_binary(issue_id) -> Sqlite.update_issue(issue_id, attrs)
        _new -> Sqlite.create_issue(attrs)
      end

    case result do
      {:ok, _issue} ->
        {:noreply, socket |> assign(:modal, nil) |> load_board()}

      {:error, reason} ->
        modal = %{socket.assigns.modal | form_error: describe_error(reason), params: issue_params}
        {:noreply, assign(socket, :modal, modal)}
    end
  end

  @impl true
  def handle_event("move_issue", %{"id" => issue_id, "state" => state}, socket) do
    case Sqlite.update_issue_state(issue_id, state) do
      :ok ->
        {:noreply, socket |> assign(:board_error, nil) |> load_board()}

      {:error, reason} ->
        {:noreply, socket |> assign(:board_error, describe_error(reason)) |> load_board()}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section class="dashboard-shell">
      <header class="hero-card">
        <div class="hero-grid">
          <div>
            <p class="eyebrow">
              Symphony Issues
            </p>
            <h1 class="hero-title">
              Kanban Board
            </h1>
            <p class="hero-copy">
              Issues stored in the local SQLite tracker. Drag cards between columns or click a card to edit it.
            </p>
          </div>

          <div class="status-stack">
            <a class="board-nav-link" href="/">Operations dashboard</a>
            <%= if @tracker_kind == "sqlite" do %>
              <button type="button" phx-click="new_issue">
                New issue
              </button>
            <% end %>
          </div>
        </div>
      </header>

      <%= if @tracker_kind != "sqlite" do %>
        <section class="error-card">
          <h2 class="error-title">
            Kanban board unavailable
          </h2>
          <p class="error-copy">
            The board requires the SQLite tracker. Set <code>tracker.kind: sqlite</code> in <code>WORKFLOW.md</code>
            (current tracker kind: <strong><%= @tracker_kind || "not configured" %></strong>).
          </p>
        </section>
      <% else %>
        <%= if @board_error do %>
          <section class="error-card">
            <h2 class="error-title">
              Board update failed
            </h2>
            <p class="error-copy"><%= @board_error %></p>
          </section>
        <% end %>

        <div class="kanban-board" id="kanban-board" phx-hook="KanbanBoard">
          <section :for={{state, issues} <- @columns} class="kanban-column" data-column-state={state}>
            <header class="kanban-column-header">
              <h2 class="kanban-column-title"><%= state %></h2>
              <div class="kanban-column-meta">
                <span class="kanban-column-count numeric"><%= length(issues) %></span>
                <button
                  type="button"
                  class="subtle-button"
                  phx-click="new_issue"
                  phx-value-state={state}
                  aria-label={"Add issue to #{state}"}
                >
                  +
                </button>
              </div>
            </header>

            <div class="kanban-column-cards">
              <article
                :for={issue <- issues}
                class="kanban-card"
                draggable="true"
                data-issue-id={issue.id}
                phx-click="edit_issue"
                phx-value-id={issue.id}
              >
                <div class="kanban-card-top">
                  <span class="issue-id"><%= issue.identifier %></span>
                  <span :if={issue.priority not in [nil, 0]} class={priority_badge_class(issue.priority)}>
                    <%= priority_name(issue.priority) %>
                  </span>
                </div>
                <p class="kanban-card-title"><%= issue.title %></p>
                <div :if={issue.labels != []} class="kanban-card-labels">
                  <span :for={label <- issue.labels} class="kanban-label"><%= label %></span>
                </div>
              </article>

              <p :if={issues == []} class="empty-state kanban-empty">No issues.</p>
            </div>
          </section>
        </div>

        <%= if @modal do %>
          <div class="board-modal-backdrop" phx-click="close_modal">
            <div class="board-modal" phx-click-away="close_modal" onclick="event.stopPropagation()">
              <header class="board-modal-header">
                <h2 class="section-title">
                  <%= if @modal.mode == :edit do %>
                    Edit <%= @modal.identifier %>
                  <% else %>
                    New issue
                  <% end %>
                </h2>
                <button type="button" class="subtle-button" phx-click="close_modal" aria-label="Close">
                  Close
                </button>
              </header>

              <%= if @modal.form_error do %>
                <p class="board-form-error"><%= @modal.form_error %></p>
              <% end %>

              <form phx-submit="save_issue">
                <label class="board-field">
                  <span class="board-field-label">Title</span>
                  <input type="text" name="issue[title]" value={@modal.params["title"]} autocomplete="off" />
                </label>

                <label class="board-field">
                  <span class="board-field-label">Description</span>
                  <textarea name="issue[description]" rows="6"><%= @modal.params["description"] %></textarea>
                </label>

                <div class="board-field-row">
                  <label class="board-field">
                    <span class="board-field-label">State</span>
                    <select name="issue[state]">
                      <option
                        :for={state <- @states}
                        value={state}
                        selected={same_state?(state, @modal.params["state"])}
                      >
                        <%= state %>
                      </option>
                    </select>
                  </label>

                  <label class="board-field">
                    <span class="board-field-label">Priority</span>
                    <select name="issue[priority]">
                      <option
                        :for={{name, value} <- priority_options()}
                        value={value}
                        selected={to_string(value) == @modal.params["priority"]}
                      >
                        <%= name %>
                      </option>
                    </select>
                  </label>
                </div>

                <label class="board-field">
                  <span class="board-field-label">Labels (comma separated)</span>
                  <input type="text" name="issue[labels]" value={@modal.params["labels"]} autocomplete="off" />
                </label>

                <label class="board-field board-field-checkbox">
                  <input type="hidden" name="issue[assigned_to_worker]" value="false" />
                  <input
                    type="checkbox"
                    name="issue[assigned_to_worker]"
                    value="true"
                    checked={@modal.params["assigned_to_worker"] == "true"}
                  />
                  <span class="board-field-label">Route to Symphony agents</span>
                </label>

                <footer class="board-modal-footer">
                  <button type="button" class="subtle-button" phx-click="close_modal">Cancel</button>
                  <button type="submit">
                    <%= if @modal.mode == :edit, do: "Save changes", else: "Create issue" %>
                  </button>
                </footer>
              </form>

              <%= if @modal.mode == :edit do %>
                <section class="board-comments">
                  <h3 class="board-comments-title">Comments</h3>
                  <%= if @modal.comments == [] do %>
                    <p class="empty-state">No comments yet.</p>
                  <% else %>
                    <article :for={comment <- @modal.comments} class="board-comment">
                      <p class="board-comment-meta mono">
                        <%= format_comment_timestamp(comment.created_at) %>
                      </p>
                      <pre class="board-comment-body"><%= comment.body %></pre>
                    </article>
                  <% end %>
                </section>
              <% end %>
            </div>
          </div>
        <% end %>
      <% end %>
    </section>
    """
  end

  defp load_settings(socket) do
    case Config.settings() do
      {:ok, settings} ->
        socket
        |> assign(:tracker_kind, settings.tracker.kind)
        |> assign(:states, board_states(settings))

      {:error, _reason} ->
        socket
        |> assign(:tracker_kind, nil)
        |> assign(:states, [])
    end
  end

  defp load_board(%{assigns: %{tracker_kind: "sqlite"}} = socket) do
    case Sqlite.list_issues() do
      {:ok, issues} ->
        states = with_issue_states(socket.assigns.states, issues)

        columns =
          Enum.map(states, fn state ->
            {state, Enum.filter(issues, &same_state?(state, &1.state))}
          end)

        socket
        |> assign(:states, states)
        |> assign(:columns, columns)

      {:error, reason} ->
        socket
        |> assign(:columns, Enum.map(socket.assigns.states, &{&1, []}))
        |> assign(:board_error, describe_error(reason))
    end
  end

  defp load_board(socket), do: assign(socket, :columns, [])

  defp board_states(settings) do
    dedupe_states(settings.tracker.active_states ++ settings.tracker.terminal_states)
  end

  defp with_issue_states(states, issues) do
    issue_states =
      issues
      |> Enum.map(& &1.state)
      |> Enum.filter(&is_binary/1)

    dedupe_states(states ++ issue_states)
  end

  defp dedupe_states(states) do
    {deduped, _seen} =
      Enum.reduce(states, {[], MapSet.new()}, fn state, {acc, seen} ->
        key = state |> String.trim() |> String.downcase()

        if key == "" or MapSet.member?(seen, key) do
          {acc, seen}
        else
          {[String.trim(state) | acc], MapSet.put(seen, key)}
        end
      end)

    Enum.reverse(deduped)
  end

  defp same_state?(left, right) when is_binary(left) and is_binary(right) do
    normalize_state(left) == normalize_state(right)
  end

  defp same_state?(_left, _right), do: false

  defp normalize_state(state) do
    state |> String.trim() |> String.downcase()
  end

  defp default_state(socket) do
    case socket.assigns.states do
      [first | _rest] -> first
      _empty -> "Todo"
    end
  end

  defp parse_labels(labels) when is_binary(labels) do
    labels
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp priority_options, do: @priority_options

  defp priority_name(priority), do: Map.get(@priority_names, priority, "None")

  defp priority_badge_class(1), do: "kanban-priority kanban-priority-urgent"
  defp priority_badge_class(2), do: "kanban-priority kanban-priority-high"
  defp priority_badge_class(_priority), do: "kanban-priority"

  defp format_comment_timestamp(%DateTime{} = timestamp) do
    timestamp |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  defp format_comment_timestamp(_timestamp), do: "n/a"

  defp describe_error(:title_required), do: "Title is required."
  defp describe_error(:issue_not_found), do: "Issue not found. It may have been removed."
  defp describe_error(reason), do: "Tracker operation failed: #{inspect(reason)}"
end
