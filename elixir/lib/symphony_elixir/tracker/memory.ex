defmodule SymphonyElixir.Tracker.Memory do
  @moduledoc """
  In-memory tracker adapter used for tests and local development.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.Linear.Issue

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    {:ok, issue_entries()}
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) do
    normalized_states =
      state_names
      |> Enum.map(&normalize_state/1)
      |> MapSet.new()

    {:ok,
     Enum.filter(issue_entries(), fn %Issue{state: state} ->
       MapSet.member?(normalized_states, normalize_state(state))
     end)}
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) do
    wanted_ids = MapSet.new(issue_ids)

    {:ok,
     Enum.filter(issue_entries(), fn %Issue{id: id} ->
       MapSet.member?(wanted_ids, id)
     end)}
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) do
    send_event({:memory_tracker_comment, issue_id, body})
    :ok
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) do
    send_event({:memory_tracker_state_update, issue_id, state_name})
    :ok
  end

  @spec create_issue(SymphonyElixir.Tracker.issue_attrs()) :: {:ok, Issue.t()} | {:error, term()}
  def create_issue(attrs) when is_map(attrs) do
    case Map.get(attrs, :title) do
      title when is_binary(title) and title != "" ->
        sequence = System.unique_integer([:positive, :monotonic])

        issue = %Issue{
          id: "memory-#{sequence}",
          identifier: "MEM-#{sequence}",
          title: title,
          description: Map.get(attrs, :description),
          state: Map.get(attrs, :state) || "Todo",
          labels: [],
          created_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        }

        Application.put_env(:symphony_elixir, :memory_tracker_issues, configured_issues() ++ [issue])
        send_event({:memory_tracker_issue_created, issue})
        {:ok, issue}

      _ ->
        {:error, :missing_title}
    end
  end

  @spec update_issue(String.t(), SymphonyElixir.Tracker.issue_attrs()) :: {:ok, Issue.t()} | {:error, term()}
  def update_issue(issue_id, attrs) when is_binary(issue_id) and is_map(attrs) do
    case Enum.find(issue_entries(), &(&1.id == issue_id)) do
      %Issue{} = issue ->
        updated_issue =
          issue
          |> maybe_put(:title, Map.get(attrs, :title))
          |> maybe_put(:description, Map.get(attrs, :description))
          |> maybe_put(:state, Map.get(attrs, :state))
          |> Map.put(:updated_at, DateTime.utc_now())

        updated_issues =
          Enum.map(configured_issues(), fn
            %Issue{id: ^issue_id} -> updated_issue
            other -> other
          end)

        Application.put_env(:symphony_elixir, :memory_tracker_issues, updated_issues)
        send_event({:memory_tracker_issue_updated, updated_issue})
        {:ok, updated_issue}

      nil ->
        {:error, :issue_not_found}
    end
  end

  defp maybe_put(issue, _key, nil), do: issue
  defp maybe_put(issue, key, value), do: Map.put(issue, key, value)

  defp configured_issues do
    Application.get_env(:symphony_elixir, :memory_tracker_issues, [])
  end

  defp issue_entries do
    Enum.filter(configured_issues(), &match?(%Issue{}, &1))
  end

  defp send_event(message) do
    case Application.get_env(:symphony_elixir, :memory_tracker_recipient) do
      pid when is_pid(pid) -> send(pid, message)
      _ -> :ok
    end
  end

  defp normalize_state(state) when is_binary(state) do
    state
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_state(_state), do: ""
end
