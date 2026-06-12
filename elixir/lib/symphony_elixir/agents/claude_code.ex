defmodule SymphonyElixir.Agents.ClaudeCode do
  @moduledoc """
  Agent plugin that drives Claude Code in headless mode.

  Each turn runs `claude -p <prompt> --output-format stream-json --verbose` in
  the issue workspace and parses the emitted JSON lines. The session id from the
  first turn is reused with `--resume` so follow-up turns keep the conversation
  context. Configured through the `claude_code` section of `WORKFLOW.md`:

      agent:
        kind: claude_code
      claude_code:
        command: claude
        permission_mode: acceptEdits
        allowed_tools: []
        extra_args: []
        turn_timeout_ms: 3600000
  """

  @behaviour SymphonyElixir.Agent.Plugin

  require Logger
  alias SymphonyElixir.Agent.{CliTurn, WorkspaceCwd}
  alias SymphonyElixir.Config

  @impl true
  def start_session(workspace, opts) do
    worker_host = Keyword.get(opts, :worker_host)

    with {:ok, validated_workspace} <- WorkspaceCwd.validate(workspace, worker_host) do
      {:ok,
       %{
         workspace: validated_workspace,
         worker_host: worker_host,
         session_id: nil,
         usage_totals: %{"input_tokens" => 0, "output_tokens" => 0, "total_tokens" => 0}
       }}
    end
  end

  @impl true
  def run_turn(session, prompt, issue, opts) do
    on_message = Keyword.get(opts, :on_message, fn _message -> :ok end)
    settings = Config.settings!().claude_code
    command = build_command(settings, prompt, session.session_id)

    Logger.info("Claude Code turn starting for #{issue_context(issue)} resume=#{inspect(session.session_id)}")

    acc = %{
      session_id: session.session_id,
      result: nil,
      usage: nil,
      started_emitted: false
    }

    run_result =
      CliTurn.run(
        session.workspace,
        session.worker_host,
        command,
        on_line: &handle_line(&1, &2, on_message),
        acc: acc,
        timeout_ms: settings.turn_timeout_ms
      )

    case run_result do
      {:ok, exit_status, acc} ->
        finish_turn(session, issue, acc, exit_status, on_message)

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

  defp finish_turn(session, issue, acc, exit_status, on_message) do
    session = %{session | session_id: acc.session_id || session.session_id}

    case acc.result do
      %{"subtype" => "success"} = result ->
        session = accumulate_usage(session, acc.usage)

        emit(on_message, :turn_completed, %{
          payload: %{"method" => "turn/completed", "usage" => session.usage_totals},
          details: result
        })

        Logger.info("Claude Code turn completed for #{issue_context(issue)} session_id=#{session.session_id}")

        {:ok,
         %{
           result: Map.get(result, "result"),
           session_id: session.session_id
         }, session}

      %{"subtype" => error_subtype} = result ->
        emit(on_message, :turn_failed, %{details: result})
        {:error, {:turn_failed, error_subtype, result}}

      nil when exit_status == 0 ->
        emit(on_message, :turn_failed, %{reason: :missing_result_event})
        {:error, {:turn_failed, :missing_result_event}}

      nil ->
        emit(on_message, :turn_failed, %{reason: {:agent_exit, exit_status}})
        {:error, {:agent_exit, exit_status}}
    end
  end

  defp handle_line(line, acc, on_message) do
    case Jason.decode(line) do
      {:ok, %{"type" => "system", "subtype" => "init"} = payload} ->
        session_id = Map.get(payload, "session_id")

        unless acc.started_emitted do
          emit(on_message, :session_started, %{session_id: session_id, payload: payload})
        end

        %{acc | session_id: session_id || acc.session_id, started_emitted: true}

      {:ok, %{"type" => "result"} = payload} ->
        %{
          acc
          | result: payload,
            session_id: Map.get(payload, "session_id") || acc.session_id,
            usage: Map.get(payload, "usage")
        }

      {:ok, %{"type" => _other} = payload} ->
        emit(on_message, :notification, %{payload: payload})
        acc

      {:ok, _payload} ->
        acc

      {:error, _reason} ->
        log_non_json_line(line)
        acc
    end
  end

  defp build_command(settings, prompt, session_id) do
    [
      settings.command,
      "-p",
      "--output-format stream-json",
      "--verbose",
      permission_mode_args(settings.permission_mode),
      allowed_tools_args(settings.allowed_tools),
      resume_args(session_id),
      Enum.join(settings.extra_args, " "),
      CliTurn.shell_escape(prompt)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp permission_mode_args(mode) when is_binary(mode) and mode != "",
    do: "--permission-mode #{CliTurn.shell_escape(mode)}"

  defp permission_mode_args(_mode), do: nil

  defp allowed_tools_args([]), do: nil

  defp allowed_tools_args(tools) when is_list(tools),
    do: "--allowedTools #{CliTurn.shell_escape(Enum.join(tools, ","))}"

  defp resume_args(session_id) when is_binary(session_id) and session_id != "",
    do: "--resume #{CliTurn.shell_escape(session_id)}"

  defp resume_args(_session_id), do: nil

  defp accumulate_usage(session, usage) when is_map(usage) do
    input = integer_usage(usage, "input_tokens")
    output = integer_usage(usage, "output_tokens")

    totals = %{
      "input_tokens" => session.usage_totals["input_tokens"] + input,
      "output_tokens" => session.usage_totals["output_tokens"] + output,
      "total_tokens" => session.usage_totals["total_tokens"] + input + output
    }

    %{session | usage_totals: totals}
  end

  defp accumulate_usage(session, _usage), do: session

  defp integer_usage(usage, key) do
    case Map.get(usage, key) do
      value when is_integer(value) and value >= 0 -> value
      _ -> 0
    end
  end

  defp emit(on_message, event, details) when is_function(on_message, 1) do
    message =
      details
      |> Map.put(:event, event)
      |> Map.put(:timestamp, DateTime.utc_now())

    on_message.(message)
  end

  defp log_non_json_line(line) do
    text = line |> String.trim() |> String.slice(0, 1_000)

    if text != "" do
      Logger.debug("Claude Code stream output: #{text}")
    end
  end

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
