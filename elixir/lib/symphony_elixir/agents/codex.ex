defmodule SymphonyElixir.Agents.Codex do
  @moduledoc """
  Default agent plugin: drives Codex through its app-server JSON-RPC stream.

  Thin adapter over `SymphonyElixir.Codex.AppServer`; configured through the
  `codex` section of `WORKFLOW.md`.
  """

  @behaviour SymphonyElixir.Agent.Plugin

  alias SymphonyElixir.Codex.AppServer

  @impl true
  def start_session(workspace, opts), do: AppServer.start_session(workspace, opts)

  @impl true
  def run_turn(session, prompt, issue, opts) do
    with {:ok, result} <- AppServer.run_turn(session, prompt, issue, opts) do
      {:ok, result, session}
    end
  end

  @impl true
  def stop_session(session), do: AppServer.stop_session(session)
end
