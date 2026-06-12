defmodule SymphonyElixir.Agents.OpenCode do
  @moduledoc """
  Agent plugin that drives OpenCode in headless mode.

  Each turn runs `opencode run <prompt>` in the issue workspace. Follow-up
  turns pass `--continue` so OpenCode resumes the most recent session for that
  workspace. Output is streamed as plain text notifications; the turn succeeds
  when the process exits with status 0. Configured through the `opencode`
  section of `WORKFLOW.md`:

      agent:
        kind: opencode
      opencode:
        command: opencode
        model: anthropic/claude-sonnet-4-6
        extra_args: []
        turn_timeout_ms: 3600000
  """

  @behaviour SymphonyElixir.Agent.Plugin

  require Logger
  alias SymphonyElixir.Agent.{CliTurn, WorkspaceCwd}
  alias SymphonyElixir.Config

  @max_result_lines 50

  @impl true
  def start_session(workspace, opts) do
    worker_host = Keyword.get(opts, :worker_host)

    with {:ok, validated_workspace} <- WorkspaceCwd.validate(workspace, worker_host) do
      {:ok,
       %{
         workspace: validated_workspace,
         worker_host: worker_host,
         turn_count: 0
       }}
    end
  end

  @impl true
  def run_turn(session, prompt, issue, opts) do
    on_message = Keyword.get(opts, :on_message, fn _message -> :ok end)
    settings = Config.settings!().opencode
    command = build_command(settings, prompt, session.turn_count)
    session_id = "opencode-#{issue_identifier(issue)}-turn-#{session.turn_count + 1}"

    Logger.info("OpenCode turn starting for #{issue_context(issue)} continue=#{session.turn_count > 0}")
    emit(on_message, :session_started, %{session_id: session_id})

    run_result =
      CliTurn.run(
        session.workspace,
        session.worker_host,
        command,
        on_line: &handle_line(&1, &2, on_message),
        acc: %{lines: []},
        timeout_ms: settings.turn_timeout_ms
      )

    session = %{session | turn_count: session.turn_count + 1}

    case run_result do
      {:ok, 0, acc} ->
        emit(on_message, :turn_completed, %{payload: %{"method" => "turn/completed"}})
        Logger.info("OpenCode turn completed for #{issue_context(issue)} session_id=#{session_id}")

        {:ok,
         %{
           result: acc.lines |> Enum.reverse() |> Enum.join("\n"),
           session_id: session_id
         }, session}

      {:ok, exit_status, acc} ->
        emit(on_message, :turn_failed, %{reason: {:agent_exit, exit_status}})
        {:error, {:agent_exit, exit_status, tail_output(acc.lines)}}

      {:error, :turn_timeout, _acc} ->
        emit(on_message, :turn_failed, %{reason: :turn_timeout})
        {:error, :turn_timeout}

      {:error, reason} ->
        emit(on_message, :startup_failed, %{reason: reason})
        {:error, reason}
    end
  end

  @impl true
  def stop_session(_session), do: :ok

  defp handle_line(line, acc, on_message) do
    text = String.trim_trailing(line)

    if String.trim(text) != "" do
      emit(on_message, :notification, %{payload: %{"output" => String.slice(text, 0, 1_000)}})
    end

    %{acc | lines: [text | Enum.take(acc.lines, @max_result_lines - 1)]}
  end

  defp build_command(settings, prompt, turn_count) do
    [
      settings.command,
      "run",
      model_args(settings.model),
      continue_args(turn_count),
      Enum.join(settings.extra_args, " "),
      CliTurn.shell_escape(prompt)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp model_args(model) when is_binary(model) and model != "",
    do: "--model #{CliTurn.shell_escape(model)}"

  defp model_args(_model), do: nil

  defp continue_args(turn_count) when turn_count > 0, do: "--continue"
  defp continue_args(_turn_count), do: nil

  defp tail_output(lines) do
    lines |> Enum.take(10) |> Enum.reverse() |> Enum.join("\n")
  end

  defp emit(on_message, event, details) when is_function(on_message, 1) do
    message =
      details
      |> Map.put(:event, event)
      |> Map.put(:timestamp, DateTime.utc_now())

    on_message.(message)
  end

  defp issue_identifier(%{identifier: identifier}) when is_binary(identifier), do: identifier
  defp issue_identifier(_issue), do: "issue"

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
