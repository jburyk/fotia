defmodule SymphonyElixir.MCPServerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.Adapter
  alias SymphonyElixir.MCP.Server

  defmodule FakeLinearClient do
    def graphql(query, variables) do
      send(self(), {:graphql_called, query, variables})

      case Process.get({__MODULE__, :graphql_results}) do
        [result | rest] ->
          Process.put({__MODULE__, :graphql_results}, rest)
          result

        _ ->
          {:error, :no_fake_result}
      end
    end

    def queue_results(results) when is_list(results) do
      Process.put({__MODULE__, :graphql_results}, results)
    end
  end

  setup do
    previous_client = Application.get_env(:symphony_elixir, :linear_client_module)
    previous_issues = Application.get_env(:symphony_elixir, :memory_tracker_issues)

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_client)
      restore_app_env(:memory_tracker_issues, previous_issues)
    end)

    :ok
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)

  defp use_memory_tracker!(issues) do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)
  end

  defp request(method, params, id \\ 1) do
    %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
  end

  defp call_tool(name, arguments) do
    assert {:reply, %{"id" => 1} = response} =
             Server.handle(request("tools/call", %{"name" => name, "arguments" => arguments}))

    response
  end

  defp tool_payload(response) do
    assert %{"result" => %{"structuredContent" => payload, "isError" => is_error, "content" => [content]}} = response
    assert %{"type" => "text", "text" => text} = content
    assert Jason.decode!(text) == payload
    {payload, is_error}
  end

  defp memory_issue(id, attrs \\ %{}) do
    struct!(
      %Issue{
        id: id,
        identifier: String.upcase(id),
        title: "Ticket #{id}",
        description: "Body of #{id}",
        state: "Todo",
        url: "https://example.org/#{id}",
        labels: []
      },
      attrs
    )
  end

  describe "protocol" do
    test "initialize negotiates protocol version and advertises tools" do
      assert {:reply, %{"id" => 1, "result" => result}} =
               Server.handle(request("initialize", %{"protocolVersion" => "2025-06-18"}))

      assert result["protocolVersion"] == "2025-06-18"
      assert result["capabilities"] == %{"tools" => %{"listChanged" => false}}
      assert result["serverInfo"]["name"] == "symphony"

      assert {:reply, %{"result" => %{"protocolVersion" => "2025-06-18"}}} =
               Server.handle(request("initialize", %{"protocolVersion" => "1999-01-01"}))
    end

    test "ping, notifications, unknown methods, and invalid payloads" do
      assert {:reply, %{"id" => 1, "result" => %{}}} = Server.handle(request("ping", %{}))

      assert :noreply =
               Server.handle(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert :noreply = Server.handle(%{"jsonrpc" => "2.0", "id" => 9, "result" => %{}})

      assert {:reply, %{"error" => %{"code" => -32_601}}} = Server.handle(request("resources/list", %{}))
      assert {:error, %{"error" => %{"code" => -32_600}}} = Server.handle(%{"not" => "jsonrpc"})
      assert %{"error" => %{"code" => -32_700}} = Server.parse_error()
    end

    test "tools/list exposes the ticket tools with schemas" do
      assert {:reply, %{"result" => %{"tools" => tools}}} = Server.handle(request("tools/list", %{}))

      assert Enum.map(tools, & &1["name"]) == [
               "list_tickets",
               "get_ticket",
               "create_ticket",
               "update_ticket"
             ]

      assert Enum.all?(tools, fn tool ->
               is_binary(tool["description"]) and tool["inputSchema"]["type"] == "object"
             end)
    end

    test "tools/call rejects unknown tools" do
      assert {:reply, %{"error" => %{"code" => -32_602, "message" => message}}} =
               Server.handle(request("tools/call", %{"name" => "drop_database"}))

      assert message =~ "drop_database"
    end
  end

  describe "ticket tools on the memory tracker" do
    test "list_tickets returns tickets, optionally filtered by state" do
      use_memory_tracker!([
        memory_issue("mem-1"),
        memory_issue("mem-2", %{state: "Done"})
      ])

      {payload, false} = tool_payload(call_tool("list_tickets", %{}))
      assert Enum.map(payload["tickets"], & &1["id"]) == ["mem-1", "mem-2"]

      {payload, false} = tool_payload(call_tool("list_tickets", %{"states" => ["Done"]}))
      assert [%{"id" => "mem-2", "state" => "Done"}] = payload["tickets"]
      assert payload["states"] == ["Done"]
    end

    test "get_ticket reads one ticket and reports missing ids" do
      use_memory_tracker!([memory_issue("mem-1")])

      {payload, false} = tool_payload(call_tool("get_ticket", %{"id" => "mem-1"}))
      assert %{"id" => "mem-1", "title" => "Ticket mem-1", "state" => "Todo"} = payload["ticket"]

      {payload, true} = tool_payload(call_tool("get_ticket", %{"id" => "mem-404"}))
      assert payload["error"] =~ "not found"

      {payload, true} = tool_payload(call_tool("get_ticket", %{}))
      assert payload["error"] =~ "id"
    end

    test "create_ticket adds a ticket that later reads return" do
      use_memory_tracker!([])

      {payload, false} =
        tool_payload(
          call_tool("create_ticket", %{
            "title" => "New ticket",
            "description" => "Do the thing",
            "state" => "In Progress"
          })
        )

      assert %{"id" => id, "title" => "New ticket", "state" => "In Progress"} = payload["ticket"]

      {payload, false} = tool_payload(call_tool("get_ticket", %{"id" => id}))
      assert payload["ticket"]["description"] == "Do the thing"

      {payload, true} = tool_payload(call_tool("create_ticket", %{}))
      assert payload["error"] =~ "title"
    end

    test "update_ticket edits fields and validates input" do
      use_memory_tracker!([memory_issue("mem-1")])

      {payload, false} =
        tool_payload(call_tool("update_ticket", %{"id" => "mem-1", "title" => "Renamed", "state" => "Done"}))

      assert %{"title" => "Renamed", "state" => "Done", "description" => "Body of mem-1"} =
               payload["ticket"]

      {payload, false} = tool_payload(call_tool("get_ticket", %{"id" => "mem-1"}))
      assert payload["ticket"]["title"] == "Renamed"

      {payload, true} = tool_payload(call_tool("update_ticket", %{"id" => "mem-1"}))
      assert payload["error"] =~ "at least one"

      {payload, true} = tool_payload(call_tool("update_ticket", %{"id" => "mem-404", "title" => "X"}))
      assert payload["error"] =~ "issue_not_found"
    end
  end

  describe "linear adapter ticket writes" do
    test "create_issue resolves project, team, and state before the mutation" do
      Application.put_env(:symphony_elixir, :linear_client_module, FakeLinearClient)

      FakeLinearClient.queue_results([
        {:ok,
         %{
           "data" => %{
             "projects" => %{
               "nodes" => [%{"id" => "project-1", "teams" => %{"nodes" => [%{"id" => "team-1"}]}}]
             }
           }
         }},
        {:ok, %{"data" => %{"workflowStates" => %{"nodes" => [%{"id" => "state-todo"}]}}}},
        {:ok,
         %{
           "data" => %{
             "issueCreate" => %{
               "success" => true,
               "issue" => %{
                 "id" => "lin-1",
                 "identifier" => "SYM-1",
                 "title" => "New ticket",
                 "state" => %{"name" => "Todo"}
               }
             }
           }
         }}
      ])

      assert {:ok, %Issue{id: "lin-1", identifier: "SYM-1", state: "Todo"}} =
               Adapter.create_issue(%{title: "New ticket", description: "Body", state: "Todo"})

      assert_received {:graphql_called, project_query, %{projectSlug: "project"}}
      assert project_query =~ "projects(filter: {slugId: {eq: $projectSlug}}"

      assert_received {:graphql_called, state_query, %{teamId: "team-1", stateName: "Todo"}}
      assert state_query =~ "workflowStates"

      assert_received {:graphql_called, create_mutation, %{input: input}}
      assert create_mutation =~ "issueCreate"

      assert input == %{
               "teamId" => "team-1",
               "projectId" => "project-1",
               "title" => "New ticket",
               "description" => "Body",
               "stateId" => "state-todo"
             }
    end

    test "update_issue sends only provided fields and resolves state via the issue team" do
      Application.put_env(:symphony_elixir, :linear_client_module, FakeLinearClient)

      FakeLinearClient.queue_results([
        {:ok,
         %{
           "data" => %{
             "issue" => %{"team" => %{"states" => %{"nodes" => [%{"id" => "state-done"}]}}}
           }
         }},
        {:ok,
         %{
           "data" => %{
             "issueUpdate" => %{
               "success" => true,
               "issue" => %{"id" => "lin-1", "identifier" => "SYM-1", "state" => %{"name" => "Done"}}
             }
           }
         }}
      ])

      assert {:ok, %Issue{id: "lin-1", state: "Done"}} =
               Adapter.update_issue("lin-1", %{state: "Done"})

      assert_received {:graphql_called, _state_query, %{issueId: "lin-1", stateName: "Done"}}
      assert_received {:graphql_called, update_mutation, %{issueId: "lin-1", input: input}}
      assert update_mutation =~ "issueUpdate"
      assert input == %{"stateId" => "state-done"}

      assert {:error, :no_fields_to_update} = Adapter.update_issue("lin-1", %{})
      assert {:error, :missing_title} = Adapter.create_issue(%{description: "no title"})
    end
  end

  describe "http transport" do
    test "serves MCP over POST /mcp and rejects other methods" do
      use_memory_tracker!([memory_issue("mem-1")])

      server_opts = [port: 0, orchestrator: nil, snapshot_timeout_ms: 100]
      start_supervised!({HttpServer, server_opts})
      port = HttpServer.bound_port()
      assert is_integer(port)

      initialize =
        Req.post!("http://127.0.0.1:#{port}/mcp",
          json: request("initialize", %{"protocolVersion" => "2025-06-18"})
        )

      assert initialize.status == 200
      assert initialize.body["result"]["serverInfo"]["name"] == "symphony"

      notification =
        Req.post!("http://127.0.0.1:#{port}/mcp",
          json: %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
        )

      assert notification.status == 202

      list_response =
        Req.post!("http://127.0.0.1:#{port}/mcp",
          json: request("tools/call", %{"name" => "list_tickets", "arguments" => %{}})
        )

      assert list_response.status == 200
      assert %{"result" => %{"structuredContent" => %{"tickets" => [ticket]}}} = list_response.body
      assert ticket["id"] == "mem-1"

      get_response = Req.get!("http://127.0.0.1:#{port}/mcp")
      assert get_response.status == 405
    end
  end
end
