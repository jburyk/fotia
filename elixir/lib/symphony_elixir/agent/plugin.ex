defmodule SymphonyElixir.Agent.Plugin do
  @moduledoc """
  Behaviour for coding agent plugins.

  A plugin drives one coding agent (Codex, Claude Code, OpenCode, ...) inside an
  issue workspace. The orchestration layer stays agent-agnostic: it starts a
  session, runs prompt turns until the tracker issue leaves an active state, and
  stops the session.

  `run_turn/4` receives the session returned by `start_session/2` (or by the
  previous `run_turn/4`) and returns the possibly-updated session so plugins can
  carry per-session state (thread ids, resume tokens, ...) across turns.

  Plugins report progress through the `:on_message` callback in `opts`. Messages
  must be maps with at least `:event` and `:timestamp` keys. Events understood by
  the orchestrator include `:session_started`, `:turn_completed`, `:turn_failed`,
  `:turn_input_required`, `:approval_required`, and `:notification`; token usage
  is read from a `:usage` map when present.

  Built-in plugins are registered in `SymphonyElixir.Agent.Plugins`. External
  plugins can be configured through `agent.module` in `WORKFLOW.md`.
  """

  @typedoc "Opaque per-session plugin state threaded through turns."
  @type session :: term()

  @typedoc "Tracker issue map with at least `:id`, `:identifier`, and `:title`."
  @type issue :: map()

  @doc """
  Starts an agent session rooted at `workspace`.

  Options include `:worker_host` (SSH host string or `nil` for local execution).
  """
  @callback start_session(workspace :: Path.t(), opts :: keyword()) ::
              {:ok, session()} | {:error, term()}

  @doc """
  Runs one prompt turn in the session.

  Options include `:on_message` (progress callback). Returns the turn result
  (a map that should include `:session_id` when available) along with the
  updated session.
  """
  @callback run_turn(session(), prompt :: String.t(), issue(), opts :: keyword()) ::
              {:ok, result :: map(), session()} | {:error, term()}

  @doc """
  Releases session resources. Must accept any session snapshot returned by
  `start_session/2` or `run_turn/4` and must be idempotent.
  """
  @callback stop_session(session()) :: :ok
end
