defmodule SymphonyElixir.Agent.CliTurn do
  @moduledoc """
  Shared runner for CLI-based agent plugins that execute one agent process per
  turn (Claude Code, OpenCode, ...).

  Spawns the agent command in the issue workspace (locally through `bash -lc`
  or remotely over SSH), streams stdout/stderr lines back to the caller's line
  handler, and resolves with the process exit status. Plugins own command
  construction and line interpretation; this module owns the port mechanics.
  """

  alias SymphonyElixir.SSH

  @port_line_bytes 1_048_576

  @type line_handler :: (String.t(), acc :: term() -> term())

  @doc """
  Runs `command` in `workspace` and streams output lines through `:on_line`.

  Options:

    * `:on_line` - `fn line, acc -> acc end`, called for each complete output line
    * `:acc` - initial accumulator for `:on_line` (default `%{}`)
    * `:timeout_ms` - overall turn timeout (default 3_600_000)

  Returns `{:ok, exit_status, acc}` once the process exits, or
  `{:error, :turn_timeout, acc}` when no exit arrives in time.
  """
  @spec run(Path.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, non_neg_integer(), term()} | {:error, term(), term()} | {:error, term()}
  def run(workspace, worker_host, command, opts \\ []) do
    on_line = Keyword.get(opts, :on_line, fn _line, acc -> acc end)
    acc = Keyword.get(opts, :acc, %{})
    timeout_ms = Keyword.get(opts, :timeout_ms, 3_600_000)

    case start_port(workspace, worker_host, command) do
      {:ok, port} ->
        try do
          receive_loop(port, on_line, acc, "", timeout_ms)
        after
          stop_port(port)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec shell_escape(String.t()) :: String.t()
  def shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp start_port(workspace, nil, command) do
    executable = System.find_executable("bash")

    if is_nil(executable) do
      {:error, :bash_not_found}
    else
      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [~c"-lc", String.to_charlist(command)],
            cd: String.to_charlist(workspace),
            line: @port_line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp start_port(workspace, worker_host, command) when is_binary(worker_host) do
    remote_command =
      [
        "cd #{shell_escape(workspace)}",
        "exec #{command}"
      ]
      |> Enum.join(" && ")

    SSH.start_port(worker_host, remote_command, line: @port_line_bytes)
  end

  defp receive_loop(port, on_line, acc, pending_line, timeout_ms) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        acc = on_line.(pending_line <> to_string(chunk), acc)
        receive_loop(port, on_line, acc, "", timeout_ms)

      {^port, {:data, {:noeol, chunk}}} ->
        receive_loop(port, on_line, acc, pending_line <> to_string(chunk), timeout_ms)

      {^port, {:exit_status, status}} ->
        acc = flush_pending_line(on_line, acc, pending_line)
        {:ok, status, acc}
    after
      timeout_ms ->
        {:error, :turn_timeout, acc}
    end
  end

  defp flush_pending_line(_on_line, acc, ""), do: acc
  defp flush_pending_line(on_line, acc, pending_line), do: on_line.(pending_line, acc)

  defp stop_port(port) when is_port(port) do
    case :erlang.port_info(port) do
      :undefined ->
        :ok

      _ ->
        try do
          Port.close(port)
          :ok
        rescue
          ArgumentError ->
            :ok
        end
    end
  end
end
