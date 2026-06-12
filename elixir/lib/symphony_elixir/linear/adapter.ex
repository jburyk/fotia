defmodule SymphonyElixir.Linear.Adapter do
  @moduledoc """
  Linear-backed tracker adapter.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.Config
  alias SymphonyElixir.Linear.Client

  @issue_node_fields """
  id
  identifier
  title
  description
  priority
  state {
    name
  }
  branchName
  url
  assignee {
    id
  }
  labels {
    nodes {
      name
    }
  }
  createdAt
  updatedAt
  """

  @create_comment_mutation """
  mutation SymphonyCreateComment($issueId: String!, $body: String!) {
    commentCreate(input: {issueId: $issueId, body: $body}) {
      success
    }
  }
  """

  @update_state_mutation """
  mutation SymphonyUpdateIssueState($issueId: String!, $stateId: String!) {
    issueUpdate(id: $issueId, input: {stateId: $stateId}) {
      success
    }
  }
  """

  @state_lookup_query """
  query SymphonyResolveStateId($issueId: String!, $stateName: String!) {
    issue(id: $issueId) {
      team {
        states(filter: {name: {eq: $stateName}}, first: 1) {
          nodes {
            id
          }
        }
      }
    }
  }
  """

  @spec fetch_candidate_issues() :: {:ok, [term()]} | {:error, term()}
  def fetch_candidate_issues, do: client_module().fetch_candidate_issues()

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issues_by_states(states), do: client_module().fetch_issues_by_states(states)

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids), do: client_module().fetch_issue_states_by_ids(issue_ids)

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, response} <- client_module().graphql(@create_comment_mutation, %{issueId: issue_id, body: body}),
         true <- get_in(response, ["data", "commentCreate", "success"]) == true do
      :ok
    else
      false -> {:error, :comment_create_failed}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :comment_create_failed}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, state_id} <- resolve_state_id(issue_id, state_name),
         {:ok, response} <-
           client_module().graphql(@update_state_mutation, %{issueId: issue_id, stateId: state_id}),
         true <- get_in(response, ["data", "issueUpdate", "success"]) == true do
      :ok
    else
      false -> {:error, :issue_update_failed}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :issue_update_failed}
    end
  end

  @spec create_issue(SymphonyElixir.Tracker.issue_attrs()) :: {:ok, term()} | {:error, term()}
  def create_issue(attrs) when is_map(attrs) do
    with {:ok, title} <- required_title(attrs),
         {:ok, project_id, team_id} <- resolve_project_and_team(),
         {:ok, state_input} <- team_state_input(team_id, Map.get(attrs, :state)) do
      input =
        %{"teamId" => team_id, "projectId" => project_id, "title" => title}
        |> maybe_put_input("description", Map.get(attrs, :description))
        |> Map.merge(state_input)

      mutation = """
      mutation SymphonyCreateIssue($input: IssueCreateInput!) {
        issueCreate(input: $input) {
          success
          issue {
            #{@issue_node_fields}
          }
        }
      }
      """

      issue_mutation_result(mutation, %{input: input}, "issueCreate", :issue_create_failed)
    end
  end

  @spec update_issue(String.t(), SymphonyElixir.Tracker.issue_attrs()) :: {:ok, term()} | {:error, term()}
  def update_issue(issue_id, attrs) when is_binary(issue_id) and is_map(attrs) do
    with {:ok, state_input} <- issue_state_input(issue_id, Map.get(attrs, :state)) do
      input =
        %{}
        |> maybe_put_input("title", Map.get(attrs, :title))
        |> maybe_put_input("description", Map.get(attrs, :description))
        |> Map.merge(state_input)

      if input == %{} do
        {:error, :no_fields_to_update}
      else
        mutation = """
        mutation SymphonyUpdateIssue($issueId: String!, $input: IssueUpdateInput!) {
          issueUpdate(id: $issueId, input: $input) {
            success
            issue {
              #{@issue_node_fields}
            }
          }
        }
        """

        issue_mutation_result(mutation, %{issueId: issue_id, input: input}, "issueUpdate", :issue_update_failed)
      end
    end
  end

  defp issue_mutation_result(mutation, variables, mutation_field, failure_reason) do
    with {:ok, response} <- client_module().graphql(mutation, variables),
         true <- get_in(response, ["data", mutation_field, "success"]) == true,
         %SymphonyElixir.Linear.Issue{} = issue <-
           Client.normalize_issue_node(get_in(response, ["data", mutation_field, "issue"]) || %{}) do
      {:ok, issue}
    else
      false -> {:error, failure_reason}
      {:error, reason} -> {:error, reason}
      _ -> {:error, failure_reason}
    end
  end

  defp required_title(attrs) do
    case Map.get(attrs, :title) do
      title when is_binary(title) and title != "" -> {:ok, title}
      _ -> {:error, :missing_title}
    end
  end

  defp maybe_put_input(input, _key, nil), do: input
  defp maybe_put_input(input, key, value) when is_binary(value), do: Map.put(input, key, value)

  defp resolve_project_and_team do
    project_slug = Config.settings!().tracker.project_slug

    query = """
    query SymphonyResolveProject($projectSlug: String!) {
      projects(filter: {slugId: {eq: $projectSlug}}, first: 1) {
        nodes {
          id
          teams(first: 1) {
            nodes {
              id
            }
          }
        }
      }
    }
    """

    with slug when is_binary(slug) <- project_slug,
         {:ok, response} <- client_module().graphql(query, %{projectSlug: slug}),
         %{"id" => project_id} = project_node <-
           get_in(response, ["data", "projects", "nodes", Access.at(0)]),
         %{"id" => team_id} <- get_in(project_node, ["teams", "nodes", Access.at(0)]) do
      {:ok, project_id, team_id}
    else
      nil -> {:error, :project_not_found}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :project_not_found}
    end
  end

  defp team_state_input(_team_id, nil), do: {:ok, %{}}

  defp team_state_input(team_id, state_name) when is_binary(state_name) do
    query = """
    query SymphonyResolveTeamStateId($teamId: ID!, $stateName: String!) {
      workflowStates(filter: {team: {id: {eq: $teamId}}, name: {eq: $stateName}}, first: 1) {
        nodes {
          id
        }
      }
    }
    """

    with {:ok, response} <- client_module().graphql(query, %{teamId: team_id, stateName: state_name}),
         state_id when is_binary(state_id) <-
           get_in(response, ["data", "workflowStates", "nodes", Access.at(0), "id"]) do
      {:ok, %{"stateId" => state_id}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :state_not_found}
    end
  end

  defp issue_state_input(_issue_id, nil), do: {:ok, %{}}

  defp issue_state_input(issue_id, state_name) when is_binary(state_name) do
    case resolve_state_id(issue_id, state_name) do
      {:ok, state_id} -> {:ok, %{"stateId" => state_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp client_module do
    Application.get_env(:symphony_elixir, :linear_client_module, Client)
  end

  defp resolve_state_id(issue_id, state_name) do
    with {:ok, response} <-
           client_module().graphql(@state_lookup_query, %{issueId: issue_id, stateName: state_name}),
         state_id when is_binary(state_id) <-
           get_in(response, ["data", "issue", "team", "states", "nodes", Access.at(0), "id"]) do
      {:ok, state_id}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :state_not_found}
    end
  end
end
