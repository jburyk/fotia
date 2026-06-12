defmodule SymphonyElixir.AgentPluginsTest.TestPlugin do
  @moduledoc false
  @behaviour SymphonyElixir.Agent.Plugin

  @impl true
  def start_session(workspace, opts) do
    notify({:test_plugin_session_started, workspace, opts})
    {:ok, %{workspace: workspace, turns: 0}}
  end

  @impl true
  def run_turn(session, prompt, issue, _opts) do
    notify({:test_plugin_turn, session.turns + 1, prompt, issue})
    {:ok, %{result: "done", session_id: "test-session"}, %{session | turns: session.turns + 1}}
  end

  @impl true
  def stop_session(session) do
    notify({:test_plugin_session_stopped, session})
    :ok
  end

  defp notify(message) do
    case :persistent_term.get({__MODULE__, :test_pid}, nil) do
      pid when is_pid(pid) -> send(pid, message)
      _ -> :ok
    end
  end
end

defmodule SymphonyElixir.AgentPluginsTest.NotAPlugin do
  @moduledoc false
  def hello, do: :world
end

defmodule SymphonyElixir.AgentPluginsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Agent.Plugins
  alias SymphonyElixir.AgentPluginsTest.TestPlugin
  alias SymphonyElixir.Agents.ClaudeCode
  alias SymphonyElixir.Agents.OpenCode

  describe "plugin resolution" do
    test "defaults to the codex plugin" do
      assert {:ok, settings} = Config.settings()
      assert {:ok, SymphonyElixir.Agents.Codex} = Plugins.resolve(settings)
    end

    test "resolves built-in kinds including aliases" do
      for {kind, plugin} <- [
            {"codex", SymphonyElixir.Agents.Codex},
            {"claude_code", ClaudeCode},
            {"claude-code", ClaudeCode},
            {"claude", ClaudeCode},
            {"Claude_Code", ClaudeCode},
            {"opencode", OpenCode},
            {"open-code", OpenCode}
          ] do
        write_workflow_file!(Workflow.workflow_file_path(), agent_kind: kind)
        assert {:ok, settings} = Config.settings()
        assert {:ok, ^plugin} = Plugins.resolve(settings)
      end
    end

    test "rejects unknown agent kinds" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "cursor")

      assert {:ok, settings} = Config.settings()
      assert {:error, {:unsupported_agent_kind, "cursor", _known}} = Plugins.resolve(settings)
      assert {:error, {:unsupported_agent_kind, "cursor", _known}} = Config.validate!()
    end

    test "resolves a custom plugin module" do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_module: "SymphonyElixir.AgentPluginsTest.TestPlugin"
      )

      assert {:ok, settings} = Config.settings()
      assert {:ok, TestPlugin} = Plugins.resolve(settings)
      assert :ok = Config.validate!()
    end

    test "custom module takes precedence over kind" do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_kind: "opencode",
        agent_module: "SymphonyElixir.AgentPluginsTest.TestPlugin"
      )

      assert {:ok, settings} = Config.settings()
      assert {:ok, TestPlugin} = Plugins.resolve(settings)
    end

    test "rejects missing or non-conforming plugin modules" do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_module: "SymphonyElixir.NoSuchPluginModule"
      )

      assert {:ok, settings} = Config.settings()
      assert {:error, {:agent_plugin_module_not_found, _name}} = Plugins.resolve(settings)

      write_workflow_file!(Workflow.workflow_file_path(),
        agent_module: "SymphonyElixir.AgentPluginsTest.NotAPlugin"
      )

      assert {:ok, settings} = Config.settings()
      assert {:error, {:agent_plugin_behaviour_not_implemented, _name}} = Plugins.resolve(settings)
    end
  end

  describe "plugin configuration" do
    test "claude_code section parses with defaults" do
      assert {:ok, settings} = Config.settings()
      assert settings.claude_code.command == "claude"
      assert settings.claude_code.permission_mode == "acceptEdits"
      assert settings.claude_code.allowed_tools == []
      assert settings.claude_code.extra_args == []
      assert settings.claude_code.turn_timeout_ms == 3_600_000
    end

    test "claude_code and opencode sections parse overrides" do
      write_workflow_file!(Workflow.workflow_file_path(),
        claude_code: %{
          command: "claude-canary",
          permission_mode: "bypassPermissions",
          allowed_tools: ["Bash", "Edit"],
          turn_timeout_ms: 120_000
        },
        opencode: %{command: "opencode-dev", model: "anthropic/claude-sonnet-4-6"}
      )

      assert {:ok, settings} = Config.settings()
      assert settings.claude_code.command == "claude-canary"
      assert settings.claude_code.permission_mode == "bypassPermissions"
      assert settings.claude_code.allowed_tools == ["Bash", "Edit"]
      assert settings.claude_code.turn_timeout_ms == 120_000
      assert settings.opencode.command == "opencode-dev"
      assert settings.opencode.model == "anthropic/claude-sonnet-4-6"
      assert settings.opencode.turn_timeout_ms == 3_600_000
    end
  end

  describe "claude code plugin" do
    test "runs a turn, captures the session id, and resumes on the next turn" do
      test_root = unique_root("claude-success")

      try do
        {workspace_root, workspace} = make_workspace!(test_root)
        trace_file = Path.join(test_root, "trace.log")

        fake_claude =
          write_script!(test_root, "fake-claude", """
          #!/usr/bin/env bash
          printf 'ARGS:%s\\n' "$*" >> #{trace_file}
          echo '{"type":"system","subtype":"init","session_id":"sess-123"}'
          echo '{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}'
          echo '{"type":"result","subtype":"success","result":"all done","session_id":"sess-123","usage":{"input_tokens":7,"output_tokens":3}}'
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code: %{command: fake_claude}
        )

        test_pid = self()
        on_message = fn message -> send(test_pid, {:agent_msg, message}) end

        assert {:ok, session} = ClaudeCode.start_session(workspace, worker_host: nil)
        assert session.session_id == nil

        assert {:ok, result, session} = ClaudeCode.run_turn(session, "fix the bug", issue(), on_message: on_message)

        assert result.result == "all done"
        assert result.session_id == "sess-123"
        assert session.session_id == "sess-123"

        assert_received {:agent_msg, %{event: :session_started, session_id: "sess-123"}}
        assert_received {:agent_msg, %{event: :notification}}

        assert_received {:agent_msg,
                         %{
                           event: :turn_completed,
                           payload: %{"method" => "turn/completed", "usage" => usage}
                         }}

        assert usage == %{"input_tokens" => 7, "output_tokens" => 3, "total_tokens" => 10}

        assert {:ok, _result, session} = ClaudeCode.run_turn(session, "continue", issue(), on_message: on_message)

        # Cumulative usage across both turns of the session.
        assert_received {:agent_msg, %{event: :session_started}}

        assert_received {:agent_msg, %{event: :turn_completed, payload: %{"usage" => %{"total_tokens" => 20}}}}

        [first_args, second_args] =
          trace_file |> File.read!() |> String.split("\n", trim: true)

        refute first_args =~ "--resume"
        assert first_args =~ "--output-format stream-json"
        assert first_args =~ "--permission-mode acceptEdits"
        assert first_args =~ "fix the bug"
        assert second_args =~ "--resume sess-123"
        assert session.session_id == "sess-123"

        assert :ok = ClaudeCode.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end

    test "reports failed results and abnormal exits" do
      test_root = unique_root("claude-failure")

      try do
        {workspace_root, workspace} = make_workspace!(test_root)

        failing_claude =
          write_script!(test_root, "fake-claude-fail", """
          #!/usr/bin/env bash
          echo '{"type":"system","subtype":"init","session_id":"sess-fail"}'
          echo '{"type":"result","subtype":"error_during_execution","session_id":"sess-fail"}'
          """)

        crashing_claude =
          write_script!(test_root, "fake-claude-crash", """
          #!/usr/bin/env bash
          echo 'claude: boom'
          exit 7
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code: %{command: failing_claude}
        )

        test_pid = self()
        on_message = fn message -> send(test_pid, {:agent_msg, message}) end

        assert {:ok, session} = ClaudeCode.start_session(workspace, worker_host: nil)

        assert {:error, {:turn_failed, "error_during_execution", _details}} =
                 ClaudeCode.run_turn(session, "fix", issue(), on_message: on_message)

        assert_received {:agent_msg, %{event: :turn_failed}}

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code",
          claude_code: %{command: crashing_claude}
        )

        assert {:error, {:agent_exit, 7}} = ClaudeCode.run_turn(session, "fix", issue(), on_message: on_message)
        assert_received {:agent_msg, %{event: :turn_failed}}
      after
        File.rm_rf(test_root)
      end
    end

    test "rejects workspaces outside the configured root" do
      test_root = unique_root("claude-guard")

      try do
        {workspace_root, _workspace} = make_workspace!(test_root)
        outside = Path.join(test_root, "outside")
        File.mkdir_p!(outside)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "claude_code"
        )

        assert {:error, {:invalid_workspace_cwd, :outside_workspace_root, _path, _root}} =
                 ClaudeCode.start_session(outside, worker_host: nil)
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "opencode plugin" do
    test "runs a turn and continues the session on the next turn" do
      test_root = unique_root("opencode-success")

      try do
        {workspace_root, workspace} = make_workspace!(test_root)
        trace_file = Path.join(test_root, "trace.log")

        fake_opencode =
          write_script!(test_root, "fake-opencode", """
          #!/usr/bin/env bash
          printf 'ARGS:%s\\n' "$*" >> #{trace_file}
          echo 'planning the change'
          echo 'change applied'
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "opencode",
          opencode: %{command: fake_opencode, model: "anthropic/claude-sonnet-4-6"}
        )

        test_pid = self()
        on_message = fn message -> send(test_pid, {:agent_msg, message}) end

        assert {:ok, session} = OpenCode.start_session(workspace, worker_host: nil)
        assert {:ok, result, session} = OpenCode.run_turn(session, "fix the bug", issue(), on_message: on_message)

        assert result.result =~ "change applied"
        assert session.turn_count == 1

        assert_received {:agent_msg, %{event: :session_started}}
        assert_received {:agent_msg, %{event: :notification, payload: %{"output" => "planning the change"}}}
        assert_received {:agent_msg, %{event: :turn_completed}}

        assert {:ok, _result, session} = OpenCode.run_turn(session, "continue", issue(), on_message: on_message)
        assert session.turn_count == 2

        [first_args, second_args] =
          trace_file |> File.read!() |> String.split("\n", trim: true)

        assert first_args =~ "run"
        assert first_args =~ "--model anthropic/claude-sonnet-4-6"
        refute first_args =~ "--continue"
        assert second_args =~ "--continue"

        assert :ok = OpenCode.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end

    test "reports failing turns" do
      test_root = unique_root("opencode-failure")

      try do
        {workspace_root, workspace} = make_workspace!(test_root)

        failing_opencode =
          write_script!(test_root, "fake-opencode-fail", """
          #!/usr/bin/env bash
          echo 'fatal: provider unavailable'
          exit 3
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_kind: "opencode",
          opencode: %{command: failing_opencode}
        )

        test_pid = self()
        on_message = fn message -> send(test_pid, {:agent_msg, message}) end

        assert {:ok, session} = OpenCode.start_session(workspace, worker_host: nil)

        assert {:error, {:agent_exit, 3, output}} =
                 OpenCode.run_turn(session, "fix", issue(), on_message: on_message)

        assert output =~ "provider unavailable"
        assert_received {:agent_msg, %{event: :turn_failed}}
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "agent runner integration" do
    test "runs issues through a custom plugin configured via agent.module" do
      test_root = unique_root("runner-custom-plugin")
      :persistent_term.put({TestPlugin, :test_pid}, self())

      try do
        workspace_root = Path.join(test_root, "workspaces")
        File.mkdir_p!(workspace_root)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_module: "SymphonyElixir.AgentPluginsTest.TestPlugin"
        )

        issue = issue()

        assert :ok =
                 AgentRunner.run(issue, nil,
                   max_turns: 1,
                   issue_state_fetcher: fn _ids -> {:ok, []} end
                 )

        assert_received {:test_plugin_session_started, workspace, _opts}
        assert String.starts_with?(workspace, workspace_root)
        assert_received {:test_plugin_turn, 1, prompt, %Issue{identifier: "MT-42"}}
        assert prompt =~ "agent for this repository"
        assert_received {:test_plugin_session_stopped, _session}
      after
        :persistent_term.erase({TestPlugin, :test_pid})
        File.rm_rf(test_root)
      end
    end
  end

  defp issue do
    %Issue{
      id: "issue-42",
      identifier: "MT-42",
      title: "Fix the bug",
      description: "There is a bug",
      state: "In Progress",
      url: "https://example.org/issues/MT-42",
      labels: ["backend"]
    }
  end

  defp unique_root(label) do
    Path.join(
      System.tmp_dir!(),
      "symphony-elixir-agent-plugins-#{label}-#{System.unique_integer([:positive])}"
    )
  end

  defp make_workspace!(test_root) do
    workspace_root = Path.join(test_root, "workspaces")
    workspace = Path.join(workspace_root, "MT-42")
    File.mkdir_p!(workspace)
    {workspace_root, workspace}
  end

  defp write_script!(test_root, name, contents) do
    File.mkdir_p!(test_root)
    path = Path.join(test_root, name)
    File.write!(path, contents)
    File.chmod!(path, 0o755)
    path
  end
end
