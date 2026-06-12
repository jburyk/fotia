# Symphony Service Specification

Status: Draft v2 (language-agnostic)

Purpose: Define a service that orchestrates coding agents to get project work done, including an
embedded ticketing system with a kanban board UI, pluggable coding-agent backends, and
customizable sandbox profiles.

## Normative Language

The key words `MUST`, `MUST NOT`, `REQUIRED`, `SHOULD`, `SHOULD NOT`, `RECOMMENDED`, `MAY`, and
`OPTIONAL` in this document are to be interpreted as described in RFC 2119.

`Implementation-defined` means the behavior is part of the implementation contract, but this
specification does not prescribe one universal policy. Implementations MUST document the selected
behavior.

## 1. Problem Statement

Symphony is a long-running automation service with its own embedded ticketing system. It
continuously reads work from the embedded ticket store, creates an isolated workspace for each
issue, and runs a coding agent session for that issue inside the workspace, using a configurable
agent plugin and a configurable sandbox profile. Humans create, edit, and track tickets on a
built-in kanban board UI.

The service solves five operational problems:

- It turns issue execution into a repeatable daemon workflow instead of manual scripts.
- It gives humans a kanban board to create, edit, and track the tickets the agents work on, without
  depending on an external issue tracker.
- It isolates agent execution in per-issue workspaces and configurable sandbox profiles so agent
  commands run only where the operator allows.
- It keeps the workflow policy in-repo (`WORKFLOW.md`) so teams version the agent prompt, agent
  plugin selection, sandbox profiles, and runtime settings with their code.
- It provides enough observability to operate and debug multiple concurrent agent runs.

Implementations are expected to document their trust and safety posture explicitly. This
specification does not require a single approval, sandbox, or operator-confirmation policy; the
sandbox profile mechanism (Section 5.3.7) exists so one deployment can mix high-trust and
restricted configurations.

Important boundary:

- Symphony owns the ticket lifecycle end to end: tickets are created and edited in its embedded
  ticketing system (kanban UI or REST API) and consumed by the orchestrator.
- Ticket writes (state transitions, comments, PR links) go through the embedded ticket store's
  validated write operations, whether initiated by a human in the UI, an API caller, or the coding
  agent via the `ticket_api` client-side tool.
- A successful run can end at a workflow-defined handoff state (for example `Human Review`), not
  necessarily `Done`.

## 2. Goals and Non-Goals

### 2.1 Goals

- Provide an embedded ticketing system with durable local persistence.
- Provide a web UI with a kanban board for tracking ticket state and creating/editing tickets.
- Poll the embedded ticket store on a fixed cadence and dispatch work with bounded concurrency.
- Support multiple coding agents (for example Codex, Claude Code, OpenCode) through a plugin
  system, selectable per deployment and per ticket.
- Support multiple, customizable sandbox profiles so different agents/tickets can run with
  different isolation levels.
- Maintain a single authoritative orchestrator state for dispatch, retries, and reconciliation.
- Create deterministic per-issue workspaces and preserve them across runs.
- Stop active runs when issue state changes make them ineligible.
- Recover from transient failures with exponential backoff.
- Load runtime behavior from a repository-owned `WORKFLOW.md` contract.
- Expose operator-visible observability (at minimum structured logs).
- Support ticket-store/filesystem-driven restart recovery; ticket data is durable, but exact
  in-memory scheduler state is not restored.

### 2.2 Non-Goals

- Multi-tenant control plane or hosted multi-user SaaS features.
- Synchronization with external issue trackers (Linear, Jira, GitHub Issues, etc.).
- Prescribing a specific UI technology or visual design (the kanban board's behavior is specified;
  its implementation is not).
- General-purpose workflow engine or distributed job scheduler.
- Built-in business logic for when to edit tickets, PRs, or comments. (The embedded ticketing
  system provides the storage, UI, and APIs; the policy lives in the workflow prompt and agent
  tooling.)
- Prescribing a single sandbox technology; sandbox drivers are pluggable and
  implementation-defined beyond the baseline contract in Section 5.3.7.
- Mandating a single default approval, sandbox, or operator-confirmation posture for all
  implementations.

## 3. System Overview

### 3.1 Main Components

1. `Workflow Loader`
   - Reads `WORKFLOW.md`.
   - Parses YAML front matter and prompt body.
   - Returns `{config, prompt_template}`.

2. `Config Layer`
   - Exposes typed getters for workflow config values.
   - Applies defaults and environment variable indirection.
   - Performs validation used by the orchestrator before dispatch.

3. `Embedded Ticket Store`
   - Persists tickets durably on the local filesystem.
   - Mints human-readable ticket identifiers.
   - Fetches candidate issues in active states.
   - Fetches current states for specific issue IDs (reconciliation).
   - Fetches terminal-state issues during startup cleanup.
   - Validates and applies ticket writes (create, edit, state transition, comment).
   - Normalizes stored payloads into a stable issue model.

4. `Orchestrator`
   - Owns the poll tick.
   - Owns the in-memory runtime state.
   - Decides which issues to dispatch, retry, stop, or release.
   - Tracks session metrics and retry queue state.

5. `Workspace Manager`
   - Maps issue identifiers to workspace paths.
   - Ensures per-issue workspace directories exist.
   - Runs workspace lifecycle hooks.
   - Cleans workspaces for terminal issues.

6. `Agent Plugin Registry`
   - Resolves named agent definitions (`agents.<name>`) to protocol adapters.
   - Documents which plugins are available and how new ones are added.

7. `Sandbox Manager`
   - Resolves named sandbox profiles (`sandboxes.<name>`) to sandbox drivers.
   - Prepares and launches agent subprocesses inside the selected sandbox.

8. `Agent Runner`
   - Creates workspace.
   - Builds prompt from issue + workflow template.
   - Resolves the agent plugin and sandbox profile for the issue.
   - Launches the agent's app-server client inside the sandbox.
   - Streams agent updates back to the orchestrator.

9. `Ticketing UI + HTTP API`
   - Serves the kanban board for tracking ticket state.
   - Supports creating and editing tickets from the UI.
   - Exposes the ticket and runtime REST APIs.

10. `Status Surface` (OPTIONAL)
    - Presents additional human-readable runtime status (for example terminal output or other
      operator-facing view).

11. `Logging`
    - Emits structured runtime logs to one or more configured sinks.

### 3.2 Abstraction Levels

Symphony is easiest to port when kept in these layers:

1. `Policy Layer` (repo-defined)
   - `WORKFLOW.md` prompt body.
   - Team-specific rules for ticket handling, validation, and handoff.

2. `Configuration Layer` (typed getters)
   - Parses front matter into typed runtime settings.
   - Handles defaults, environment tokens, and path normalization.

3. `Coordination Layer` (orchestrator)
   - Polling loop, issue eligibility, concurrency, retries, reconciliation.

4. `Execution Layer` (workspace + sandbox + agent plugin)
   - Filesystem lifecycle, workspace preparation, sandbox launch, agent protocol adapters.

5. `Ticketing Layer` (embedded ticket store + UI)
   - Ticket persistence, queries, validated writes, and normalization.
   - Kanban board UI and ticket REST API.

6. `Observability Layer` (logs + OPTIONAL status surface)
   - Operator visibility into orchestrator and agent behavior.

### 3.3 External Dependencies

- Local filesystem for the ticket store, workspaces, and logs.
- HTTP listener for the ticketing UI and REST API.
- OPTIONAL workspace population tooling (for example Git CLI, if used).
- One coding-agent executable per configured agent definition, each supporting the protocol mode
  its plugin targets.
- OPTIONAL sandbox tooling required by configured sandbox drivers (for example a container
  runtime).
- Host environment authentication for the configured coding agents.

## 4. Core Domain Model

### 4.1 Entities

#### 4.1.1 Issue (Ticket)

Normalized ticket record used by orchestration, prompt rendering, and observability output. This
specification uses `ticket` and `issue` interchangeably: the embedded ticketing system stores
tickets, and the orchestrator consumes them as issues.

Fields:

- `id` (string)
  - Stable store-internal ID minted at creation.
- `identifier` (string)
  - Human-readable ticket key minted by the embedded ticket store (example: `TKT-123`).
- `title` (string)
- `description` (string or null)
- `priority` (integer or null)
  - Lower numbers are higher priority in dispatch sorting.
- `state` (string)
  - Current ticket state name; MUST be one of the configured `tickets.states`.
- `agent` (string or null)
  - OPTIONAL agent definition name (`agents.<name>`) requested for this ticket.
  - `null` means use the configured default agent.
- `sandbox` (string or null)
  - OPTIONAL sandbox profile name (`sandboxes.<name>`) requested for this ticket.
  - `null` means use the agent's or global default profile.
- `branch_name` (string or null)
  - Branch metadata stored on the ticket, if set.
- `url` (string or null)
  - URL of the ticket in the embedded UI (for example `/tickets/TKT-123`).
- `labels` (list of strings)
  - Normalized to lowercase.
- `blocked_by` (list of blocker refs)
  - Each blocker ref contains:
    - `id` (string or null)
    - `identifier` (string or null)
    - `state` (string or null)
- `comments` (list of comment records)
  - Each comment contains:
    - `author` (string)
    - `body` (string)
    - `created_at` (timestamp)
- `created_at` (timestamp or null)
- `updated_at` (timestamp or null)

#### 4.1.2 Workflow Definition

Parsed `WORKFLOW.md` payload:

- `config` (map)
  - YAML front matter root object.
- `prompt_template` (string)
  - Markdown body after front matter, trimmed.

#### 4.1.3 Service Config (Typed View)

Typed runtime values derived from `WorkflowDefinition.config` plus environment resolution.

Examples:

- poll interval
- workspace root
- ticket store path, states, and kanban column order
- concurrency limits
- agent definitions (plugin, command, timeouts, settings)
- sandbox profiles
- workspace hooks
- HTTP server port

#### 4.1.4 Workspace

Filesystem workspace assigned to one issue identifier.

Fields (logical):

- `path` (absolute workspace path)
- `workspace_key` (sanitized issue identifier)
- `created_now` (boolean, used to gate `after_create` hook)

#### 4.1.5 Run Attempt

One execution attempt for one issue.

Fields (logical):

- `issue_id`
- `issue_identifier`
- `attempt` (integer or null, `null` for first run, `>=1` for retries/continuation)
- `workspace_path`
- `agent_name` (resolved agent definition name)
- `sandbox_name` (resolved sandbox profile name)
- `started_at`
- `status`
- `error` (OPTIONAL)

#### 4.1.6 Live Session (Agent Session Metadata)

State tracked while a coding-agent subprocess is running.

Fields:

- `session_id` (string, `<thread_id>-<turn_id>`)
- `thread_id` (string)
- `turn_id` (string)
- `agent_name` (string, resolved agent definition name)
- `sandbox_name` (string, resolved sandbox profile name)
- `agent_pid` (string or null)
- `last_agent_event` (string/enum or null)
- `last_agent_timestamp` (timestamp or null)
- `last_agent_message` (summarized payload)
- `agent_input_tokens` (integer)
- `agent_output_tokens` (integer)
- `agent_total_tokens` (integer)
- `last_reported_input_tokens` (integer)
- `last_reported_output_tokens` (integer)
- `last_reported_total_tokens` (integer)
- `turn_count` (integer)
  - Number of coding-agent turns started within the current worker lifetime.

#### 4.1.7 Retry Entry

Scheduled retry state for an issue.

Fields:

- `issue_id`
- `identifier` (best-effort human ID for status surfaces/logs)
- `attempt` (integer, 1-based for retry queue)
- `due_at_ms` (monotonic clock timestamp)
- `timer_handle` (runtime-specific timer reference)
- `error` (string or null)

#### 4.1.8 Orchestrator Runtime State

Single authoritative in-memory state owned by the orchestrator.

Fields:

- `poll_interval_ms` (current effective poll interval)
- `max_concurrent_agents` (current effective global concurrency limit)
- `running` (map `issue_id -> running entry`)
- `claimed` (set of issue IDs reserved/running/retrying)
- `retry_attempts` (map `issue_id -> RetryEntry`)
- `completed` (set of issue IDs; bookkeeping only, not dispatch gating)
- `agent_totals` (aggregate tokens + runtime seconds; MAY additionally be tracked per agent
  definition)
- `agent_rate_limits` (latest rate-limit snapshot from agent events, keyed by agent definition
  when multiple agents are configured)

### 4.2 Stable Identifiers and Normalization Rules

- `Issue ID`
  - Use for ticket store lookups and internal map keys.
- `Issue Identifier`
  - Use for human-readable logs and workspace naming.
- `Workspace Key`
  - Derive from `issue.identifier` by replacing any character not in `[A-Za-z0-9._-]` with `_`.
  - Use the sanitized value for the workspace directory name.
- `Normalized Issue State`
  - Compare states after `lowercase`.
- `Session ID`
  - Compose from coding-agent `thread_id` and `turn_id` as `<thread_id>-<turn_id>`.
- `Agent Name` / `Sandbox Name`
  - Keys of the `agents` / `sandboxes` config maps. Compared case-sensitively as written in
    config; MUST match `[A-Za-z0-9._-]+`.

## 5. Workflow Specification (Repository Contract)

### 5.1 File Discovery and Path Resolution

Workflow file path precedence:

1. Explicit application/runtime setting (set by CLI startup path).
2. Default: `WORKFLOW.md` in the current process working directory.

Loader behavior:

- If the file cannot be read, return `missing_workflow_file` error.
- The workflow file is expected to be repository-owned and version-controlled.

### 5.2 File Format

`WORKFLOW.md` is a Markdown file with OPTIONAL YAML front matter.

Design note:

- `WORKFLOW.md` SHOULD be self-contained enough to describe and run different workflows (prompt,
  runtime settings, hooks, ticketing config, agent definitions, and sandbox profiles) without
  requiring out-of-band service-specific configuration.

Parsing rules:

- If file starts with `---`, parse lines until the next `---` as YAML front matter.
- Remaining lines become the prompt body.
- If front matter is absent, treat the entire file as prompt body and use an empty config map.
- YAML front matter MUST decode to a map/object; non-map YAML is an error.
- Prompt body is trimmed before use.

Returned workflow object:

- `config`: front matter root object (not nested under a `config` key).
- `prompt_template`: trimmed Markdown body.

### 5.3 Front Matter Schema

Top-level keys:

- `tickets`
- `polling`
- `workspace`
- `hooks`
- `agent`
- `agents`
- `sandboxes`
- `server`

Unknown keys SHOULD be ignored for forward compatibility.

Note:

- The workflow front matter is extensible. Extensions MAY define additional top-level keys without
  changing the core schema above.
- Extensions SHOULD document their field schema, defaults, validation rules, and whether changes
  apply dynamically or require restart.

#### 5.3.1 `tickets` (object)

Configures the embedded ticketing system.

Fields:

- `store_path` (path string or `$VAR`)
  - Default: `./tickets.db` resolved relative to the directory containing `WORKFLOW.md`.
  - Location of the embedded ticket store's durable on-disk state.
  - Storage format is implementation-defined; ticket data MUST survive process restarts.
- `identifier_prefix` (string)
  - Default: `TKT`
  - Used to mint human-readable ticket identifiers (`TKT-1`, `TKT-2`, ...).
  - MUST contain only characters in `[A-Za-z0-9._-]`.
- `states` (ordered list of strings)
  - Default: `Todo`, `In Progress`, `Human Review`, `Done`, `Cancelled`
  - Defines the set of valid ticket states and the kanban board column order.
- `required_labels` (list of strings)
  - Default: `[]`.
  - An issue MUST contain every configured label to dispatch or continue.
  - Matching ignores case and surrounding whitespace.
  - A blank configured label matches no issue.
- `active_states` (list of strings)
  - Default: `Todo`, `In Progress`
  - MUST be a subset of `tickets.states`.
- `terminal_states` (list of strings)
  - Default: `Done`, `Cancelled`
  - MUST be a subset of `tickets.states` and MUST NOT overlap `active_states`.

#### 5.3.2 `polling` (object)

Fields:

- `interval_ms` (integer)
  - Default: `30000`
  - Changes SHOULD be re-applied at runtime and affect future tick scheduling without restart.

#### 5.3.3 `workspace` (object)

Fields:

- `root` (path string or `$VAR`)
  - Default: `<system-temp>/symphony_workspaces`
  - `~` is expanded.
  - Relative paths are resolved relative to the directory containing `WORKFLOW.md`.
  - The effective workspace root is normalized to an absolute path before use.

#### 5.3.4 `hooks` (object)

Fields:

- `after_create` (multiline shell script string, OPTIONAL)
  - Runs only when a workspace directory is newly created.
  - Failure aborts workspace creation.
- `before_run` (multiline shell script string, OPTIONAL)
  - Runs before each agent attempt after workspace preparation and before launching the coding
    agent.
  - Failure aborts the current attempt.
- `after_run` (multiline shell script string, OPTIONAL)
  - Runs after each agent attempt (success, failure, timeout, or cancellation) once the workspace
    exists.
  - Failure is logged but ignored.
- `before_remove` (multiline shell script string, OPTIONAL)
  - Runs before workspace deletion if the directory exists.
  - Failure is logged but ignored; cleanup still proceeds.
- `timeout_ms` (integer, OPTIONAL)
  - Default: `60000`
  - Applies to all workspace hooks.
  - Invalid values fail configuration validation.
  - Changes SHOULD be re-applied at runtime for future hook executions.

#### 5.3.5 `agent` (object)

Orchestration limits and defaults that apply across all agent definitions.

Fields:

- `max_concurrent_agents` (integer)
  - Default: `10`
  - Changes SHOULD be re-applied at runtime and affect subsequent dispatch decisions.
- `max_turns` (positive integer)
  - Default: `20`
  - Limits the number of coding-agent turns within one worker session.
  - Invalid values fail configuration validation.
- `max_retry_backoff_ms` (integer)
  - Default: `300000` (5 minutes)
  - Changes SHOULD be re-applied at runtime and affect future retry scheduling.
- `max_concurrent_agents_by_state` (map `state_name -> positive integer`)
  - Default: empty map.
  - State keys are normalized (`lowercase`) for lookup.
  - Invalid entries (non-positive or non-numeric) are ignored.
- `default_agent` (string)
  - Name of the agent definition used when a ticket does not select one.
  - REQUIRED when more than one entry exists in `agents`; defaults to the single entry otherwise.
- `default_sandbox` (string)
  - Default: `none` (the built-in host-execution profile, Section 5.3.7).
  - Sandbox profile used when neither the ticket nor the agent definition selects one.

#### 5.3.6 `agents` (map `agent_name -> agent definition`)

Defines the coding agents available to this deployment. Symphony integrates coding agents through
a plugin system: each agent definition names a protocol plugin that adapts one agent product's
native session protocol (for example the Codex app-server protocol, the Claude Code/Agent SDK
protocol, or the OpenCode server protocol) to the runner contract in Section 10.

At least one agent definition is REQUIRED for dispatch.

Example:

```yaml
agents:
  codex:
    plugin: codex-app-server
    command: codex app-server
    settings:
      approval_policy: never
  claude_code:
    plugin: claude-code
    command: claude-code app-server
    sandbox: restricted_container
  opencode:
    plugin: opencode
    command: opencode serve --stdio
```

Fields per agent definition:

- `plugin` (string)
  - REQUIRED. Identifier of a protocol plugin from the implementation's plugin registry.
  - Unknown plugin identifiers fail configuration validation.
- `command` (string shell command)
  - The command that launches the agent process in its server/protocol mode.
  - REQUIRED unless the plugin documents a default command.
  - The runtime launches this command via `bash -lc` in the workspace directory, inside the
    resolved sandbox.
  - The launched process MUST speak the protocol targeted by the selected plugin.
- `sandbox` (string, OPTIONAL)
  - Default sandbox profile name for runs using this agent.
- `turn_timeout_ms` (integer)
  - Default: `3600000` (1 hour)
- `read_timeout_ms` (integer)
  - Default: `5000`
- `stall_timeout_ms` (integer)
  - Default: `300000` (5 minutes)
  - If `<= 0`, stall detection is disabled.
- `settings` (map, OPTIONAL)
  - Plugin-defined pass-through configuration (for example approval policy, agent-native sandbox
    modes, model selection).
  - Symphony treats these values as opaque; the plugin owns their schema and SHOULD reject
    clearly invalid settings at session startup.
  - Implementations MAY validate known settings locally for stricter startup checks.

Plugin registry:

- Plugin discovery/registration is implementation-defined (compiled-in registry, external adapter
  executables, or dynamically loaded modules).
- Implementations MUST document which plugins are available and how to add new ones.
- Implementations MUST ship at least one plugin and SHOULD make adding plugins possible without
  modifying orchestrator code (the plugin boundary is the runner contract in Section 10).
- RECOMMENDED plugin identifiers for common agents: `codex-app-server` (Codex), `claude-code`
  (Claude Code), `opencode` (OpenCode).

#### 5.3.7 `sandboxes` (map `sandbox_name -> sandbox profile`)

Defines named, customizable sandbox profiles. A sandbox profile describes the isolation applied to
the agent subprocess (and everything it spawns) for one run attempt. Multiple profiles can coexist
so different agents and tickets run with different isolation levels.

Built-in profile:

- A profile named `none` (kind `none`, host execution, no added isolation) is implicitly defined.
- Explicitly defining `sandboxes.none` overrides the built-in profile.

Example:

```yaml
sandboxes:
  trusted_host:
    kind: none
  restricted_container:
    kind: container
    network: restricted
    network_allowlist:
      - api.github.com
    env:
      NODE_ENV: development
    resource_limits:
      cpu_cores: 2
      memory_mb: 4096
    settings:
      image: ghcr.io/acme/dev:latest
```

Fields per sandbox profile:

- `kind` (string)
  - REQUIRED. Identifier of a sandbox driver.
  - Baseline driver REQUIRED of all implementations: `none` (run directly on the host).
  - RECOMMENDED additional driver: `container` (OCI container execution).
  - Further drivers (VM, jail, seccomp wrapper, etc.) are implementation-defined; the driver
    registry MUST be documented. Unknown kinds fail configuration validation.
- `network` (string, OPTIONAL)
  - One of `full`, `none`, `restricted`. Default: `full`.
  - `restricted` limits egress to `network_allowlist`.
- `network_allowlist` (list of host strings, OPTIONAL)
  - Only meaningful with `network: restricted`.
- `writable_paths` (list of paths, OPTIONAL)
  - Default: `[]`. Host paths writable inside the sandbox in addition to the workspace.
- `read_only_paths` (list of paths, OPTIONAL)
  - Host paths visible read-only inside the sandbox.
- `env` (map, OPTIONAL)
  - Environment variables injected into the sandboxed process. Values MAY use `$VAR` indirection.
- `resource_limits` (object, OPTIONAL)
  - `cpu_cores`, `memory_mb`, `disk_mb` (all OPTIONAL positive numbers).
  - Drivers SHOULD enforce configured limits and MUST document which limits they support.
- `settings` (map, OPTIONAL)
  - Driver-specific pass-through configuration (for example container image, mounts, user).

Sandbox contract (all drivers):

- The per-issue workspace MUST be visible and writable inside the sandbox, and the agent's working
  directory inside the sandbox MUST be the workspace path (or a documented stable mapping of it).
- Writes outside the workspace MUST be limited to the configured `writable_paths`.
- The `none` driver is exempt from write confinement (it provides no isolation) but MUST still
  satisfy the workspace cwd invariants of Section 9.5.
- Common fields (`network`, `writable_paths`, `read_only_paths`, `env`, `resource_limits`) SHOULD
  be honored by every driver that can express them; a driver MUST document any field it ignores.
- Sandbox setup or teardown failure fails the current run attempt (normal retry path); it MUST NOT
  crash the orchestrator.

Sandbox selection precedence (first match wins):

1. `issue.sandbox` (ticket-level override)
2. `agents.<resolved agent>.sandbox`
3. `agent.default_sandbox`
4. Built-in `none`

References to undefined profile names fail configuration validation (for config-level references)
or make the ticket ineligible for dispatch with an operator-visible error (for ticket-level
references).

#### 5.3.8 `server` (object)

Fields:

- `port` (integer)
  - Default: `8080`
  - HTTP listener port for the ticketing UI and REST APIs.
  - `0` requests an ephemeral port for local development and tests.
  - CLI `--port` overrides `server.port` when both are present.

### 5.4 Prompt Template Contract

The Markdown body of `WORKFLOW.md` is the per-issue prompt template.

Rendering requirements:

- Use a strict template engine (Liquid-compatible semantics are sufficient).
- Unknown variables MUST fail rendering.
- Unknown filters MUST fail rendering.

Template input variables:

- `issue` (object)
  - Includes all normalized issue fields, including labels, blockers, and the resolved
    `agent`/`sandbox` names.
- `attempt` (integer or null)
  - `null`/absent on first attempt.
  - Integer on retry or continuation run.

Fallback prompt behavior:

- If the workflow prompt body is empty, the runtime MAY use a minimal default prompt
  (`You are working on an issue from the ticketing system.`).
- Workflow file read/parse failures are configuration/validation errors and SHOULD NOT silently fall
  back to a prompt.

### 5.5 Workflow Validation and Error Surface

Error classes:

- `missing_workflow_file`
- `workflow_parse_error`
- `workflow_front_matter_not_a_map`
- `template_parse_error` (during prompt rendering)
- `template_render_error` (unknown variable/filter, invalid interpolation)

Dispatch gating behavior:

- Workflow file read/YAML errors block new dispatches until fixed.
- Template errors fail only the affected run attempt.

## 6. Configuration Specification

### 6.1 Configuration Resolution Pipeline

Configuration is resolved in this order:

1. Select the workflow file path (explicit runtime setting, otherwise cwd default).
2. Parse YAML front matter into a raw config map.
3. Apply built-in defaults for missing OPTIONAL fields.
4. Resolve `$VAR_NAME` indirection only for config values that explicitly contain `$VAR_NAME`.
5. Coerce and validate typed values.

Environment variables do not globally override YAML values. They are used only when a config value
explicitly references them.

Value coercion semantics:

- Path/command fields support:
  - `~` home expansion
  - `$VAR` expansion for env-backed path values
  - Apply expansion only to values intended to be local filesystem paths; do not rewrite URIs or
    arbitrary shell command strings.
- Relative `workspace.root` and `tickets.store_path` values resolve relative to the directory
  containing the selected `WORKFLOW.md`.

### 6.2 Dynamic Reload Semantics

Dynamic reload is REQUIRED:

- The software MUST detect `WORKFLOW.md` changes.
- On change, it MUST re-read and re-apply workflow config and prompt template without restart.
- The software MUST attempt to adjust live behavior to the new config (for example polling
  cadence, concurrency limits, active/terminal states, agent definitions, sandbox profiles,
  workspace paths/hooks, and prompt content for future runs).
- Reloaded config applies to future dispatch, retry scheduling, reconciliation decisions, hook
  execution, sandbox launches, and agent launches.
- Implementations are not REQUIRED to restart in-flight agent sessions automatically when config
  changes; running sessions keep the agent definition and sandbox profile they started with.
- Extensions that manage their own listeners/resources (for example an HTTP server port change) MAY
  require restart unless the implementation explicitly supports live rebind.
- Implementations SHOULD also re-validate/reload defensively during runtime operations (for example
  before dispatch) in case filesystem watch events are missed.
- Invalid reloads MUST NOT crash the service; keep operating with the last known good effective
  configuration and emit an operator-visible error.

### 6.3 Dispatch Preflight Validation

This validation is a scheduler preflight run before attempting to dispatch new work. It validates
the workflow/config needed to poll and launch workers, not a full audit of all possible workflow
behavior.

Startup validation:

- Validate configuration before starting the scheduling loop.
- If startup validation fails, fail startup and emit an operator-visible error.

Per-tick dispatch validation:

- Re-validate before each dispatch cycle.
- If validation fails, skip dispatch for that tick, keep reconciliation active, and emit an
  operator-visible error.

Validation checks:

- Workflow file can be loaded and parsed.
- `tickets.store_path` resolves to a usable location (existing store, or a parent directory where
  the store can be created).
- `tickets.active_states` and `tickets.terminal_states` are disjoint subsets of `tickets.states`.
- At least one agent definition exists in `agents`.
- `agent.default_agent` resolves to a defined agent (or exactly one agent is defined).
- Every agent definition references a known `plugin` and has a non-empty effective `command`.
- All config-level sandbox references (`agents.<name>.sandbox`, `agent.default_sandbox`) resolve
  to defined profiles, and every profile's `kind` names a known driver.

### 6.4 Core Config Fields Summary (Cheat Sheet)

This section is intentionally redundant so a coding agent can implement the config layer quickly.
Extension fields are documented in the extension section that defines them. Core conformance does
not require recognizing or validating extension fields unless that extension is implemented.

- `tickets.store_path`: path resolved to absolute, default `./tickets.db` next to `WORKFLOW.md`
- `tickets.identifier_prefix`: string, default `TKT`
- `tickets.states`: ordered list of strings, default `["Todo", "In Progress", "Human Review", "Done", "Cancelled"]`
- `tickets.required_labels`: list of strings, default `[]`
- `tickets.active_states`: list of strings, default `["Todo", "In Progress"]`
- `tickets.terminal_states`: list of strings, default `["Done", "Cancelled"]`
- `polling.interval_ms`: integer, default `30000`
- `workspace.root`: path resolved to absolute, default `<system-temp>/symphony_workspaces`
- `hooks.after_create`: shell script or null
- `hooks.before_run`: shell script or null
- `hooks.after_run`: shell script or null
- `hooks.before_remove`: shell script or null
- `hooks.timeout_ms`: integer, default `60000`
- `agent.max_concurrent_agents`: integer, default `10`
- `agent.max_turns`: integer, default `20`
- `agent.max_retry_backoff_ms`: integer, default `300000` (5m)
- `agent.max_concurrent_agents_by_state`: map of positive integers, default `{}`
- `agent.default_agent`: string, REQUIRED when multiple agent definitions exist
- `agent.default_sandbox`: string, default `none`
- `agents.<name>.plugin`: string, REQUIRED, plugin registry identifier
- `agents.<name>.command`: shell command string, REQUIRED unless the plugin defines a default
- `agents.<name>.sandbox`: string, OPTIONAL sandbox profile name
- `agents.<name>.turn_timeout_ms`: integer, default `3600000`
- `agents.<name>.read_timeout_ms`: integer, default `5000`
- `agents.<name>.stall_timeout_ms`: integer, default `300000`
- `agents.<name>.settings`: map, OPTIONAL plugin-defined pass-through
- `sandboxes.<name>.kind`: string, REQUIRED, sandbox driver identifier (`none` baseline)
- `sandboxes.<name>.network`: `full` | `none` | `restricted`, default `full`
- `sandboxes.<name>.network_allowlist`: list of host strings, OPTIONAL
- `sandboxes.<name>.writable_paths`: list of paths, default `[]`
- `sandboxes.<name>.read_only_paths`: list of paths, OPTIONAL
- `sandboxes.<name>.env`: map, OPTIONAL
- `sandboxes.<name>.resource_limits`: object (`cpu_cores`, `memory_mb`, `disk_mb`), OPTIONAL
- `sandboxes.<name>.settings`: map, OPTIONAL driver-defined pass-through
- `server.port`: integer, default `8080`

## 7. Orchestration State Machine

The orchestrator is the only component that mutates scheduling state. All worker outcomes are
reported back to it and converted into explicit state transitions.

### 7.1 Issue Orchestration States

This is not the same as ticket states (`Todo`, `In Progress`, etc.). This is the service's internal
claim state.

1. `Unclaimed`
   - Issue is not running and has no retry scheduled.

2. `Claimed`
   - Orchestrator has reserved the issue to prevent duplicate dispatch.
   - In practice, claimed issues are either `Running` or `RetryQueued`.

3. `Running`
   - Worker task exists and the issue is tracked in `running` map.

4. `RetryQueued`
   - Worker is not running, but a retry timer exists in `retry_attempts`.

5. `Released`
   - Claim removed because issue is terminal, non-active, missing, or retry path completed without
     re-dispatch.

Important nuance:

- A successful worker exit does not mean the issue is done forever.
- The worker MAY continue through multiple back-to-back coding-agent turns before it exits.
- After each normal turn completion, the worker re-checks the ticket state in the store.
- If the issue is still in an active state, the worker SHOULD start another turn on the same live
  coding-agent thread in the same workspace, up to `agent.max_turns`.
- The first turn SHOULD use the full rendered task prompt.
- Continuation turns SHOULD send only continuation guidance to the existing thread, not resend the
  original task prompt that is already present in thread history.
- Once the worker exits normally, the orchestrator still schedules a short continuation retry
  (about 1 second) so it can re-check whether the issue remains active and needs another worker
  session.

### 7.2 Run Attempt Lifecycle

A run attempt transitions through these phases:

1. `PreparingWorkspace`
2. `PreparingSandbox`
3. `BuildingPrompt`
4. `LaunchingAgentProcess`
5. `InitializingSession`
6. `StreamingTurn`
7. `Finishing`
8. `Succeeded`
9. `Failed`
10. `TimedOut`
11. `Stalled`
12. `CanceledByReconciliation`

Distinct terminal reasons are important because retry logic and logs differ.

### 7.3 Transition Triggers

- `Poll Tick`
  - Reconcile active runs.
  - Validate config.
  - Fetch candidate issues.
  - Dispatch until slots are exhausted.

- `Worker Exit (normal)`
  - Remove running entry.
  - Update aggregate runtime totals.
  - Schedule continuation retry (attempt `1`) after the worker exhausts or finishes its in-process
    turn loop.

- `Worker Exit (abnormal)`
  - Remove running entry.
  - Update aggregate runtime totals.
  - Schedule exponential-backoff retry.

- `Agent Update Event`
  - Update live session fields, token counters, and rate limits.

- `Retry Timer Fired`
  - Re-fetch active candidates and attempt re-dispatch, or release claim if no longer eligible.

- `Reconciliation State Refresh`
  - Stop runs whose issue states are terminal or no longer active.

- `Stall Timeout`
  - Kill worker and schedule retry.

### 7.4 Idempotency and Recovery Rules

- The orchestrator serializes state mutations through one authority to avoid duplicate dispatch.
- `claimed` and `running` checks are REQUIRED before launching any worker.
- Reconciliation runs before dispatch on every tick.
- Restart recovery is ticket-store-driven and filesystem-driven (without a durable scheduler
  database; the ticket store itself is durable).
- Startup terminal cleanup removes stale workspaces for issues already in terminal states.

## 8. Polling, Scheduling, and Reconciliation

### 8.1 Poll Loop

At startup, the service validates config, performs startup cleanup, schedules an immediate tick, and
then repeats every `polling.interval_ms`.

The effective poll interval SHOULD be updated when workflow config changes are re-applied.

Tick sequence:

1. Reconcile running issues.
2. Run dispatch preflight validation.
3. Fetch candidate issues from the ticket store using active states.
4. Sort issues by dispatch priority.
5. Dispatch eligible issues while slots remain.
6. Notify observability/status consumers of state changes.

If per-tick validation fails, dispatch is skipped for that tick, but reconciliation still happens
first.

### 8.2 Candidate Selection Rules

An issue is dispatch-eligible only if all are true:

- It has `id`, `identifier`, `title`, and `state`.
- Its state is in `active_states` and not in `terminal_states`.
- It contains every label in `tickets.required_labels`.
- Its `agent` reference (if set) resolves to a configured agent definition, and its `sandbox`
  reference (if set) resolves to a configured sandbox profile. Unresolvable references make the
  issue ineligible; the error SHOULD be surfaced on the ticket (Section 13.7.1) and in logs.
- It is not already in `running`.
- It is not already in `claimed`.
- Global concurrency slots are available.
- Per-state concurrency slots are available.
- Blocker rule for `Todo` state passes:
  - If the issue state is `Todo`, do not dispatch when any blocker is non-terminal.

Sorting order (stable intent):

1. `priority` ascending (1..4 are preferred; null/unknown sorts last)
2. `created_at` oldest first
3. `identifier` lexicographic tie-breaker

### 8.3 Concurrency Control

Global limit:

- `available_slots = max(max_concurrent_agents - running_count, 0)`

Per-state limit:

- `max_concurrent_agents_by_state[state]` if present (state key normalized)
- otherwise fallback to global limit

The runtime counts issues by their current tracked state in the `running` map.

### 8.4 Retry and Backoff

Retry entry creation:

- Cancel any existing retry timer for the same issue.
- Store `attempt`, `identifier`, `error`, `due_at_ms`, and new timer handle.

Backoff formula:

- Normal continuation retries after a clean worker exit use a short fixed delay of `1000` ms.
- Failure-driven retries use `delay = min(10000 * 2^(attempt - 1), agent.max_retry_backoff_ms)`.
- Power is capped by the configured max retry backoff (default `300000` / 5m).

Retry handling behavior:

1. Fetch active candidate issues (not all issues).
2. Find the specific issue by `issue_id`.
3. If not found, release claim.
4. If found and still candidate-eligible:
   - Dispatch if slots are available.
   - Otherwise requeue with error `no available orchestrator slots`.
5. If found but no longer active, release claim.

Note:

- Terminal-state workspace cleanup is handled by startup cleanup and active-run reconciliation
  (including terminal transitions for currently running issues).
- Retry handling mainly operates on active candidates and releases claims when the issue is absent,
  rather than performing terminal cleanup itself.

### 8.5 Active Run Reconciliation

Reconciliation runs every tick and has two parts.

Part A: Stall detection

- For each running issue, compute `elapsed_ms` since:
  - `last_agent_timestamp` if any event has been seen, else
  - `started_at`
- If `elapsed_ms > stall_timeout_ms` (from the run's agent definition), terminate the worker and
  queue a retry.
- If `stall_timeout_ms <= 0`, skip stall detection entirely.

Part B: Ticket state refresh

- Fetch current issue states for all running issue IDs.
- For each running issue:
  - If ticket state is terminal: terminate worker and clean workspace.
  - If ticket state is still active: update the in-memory issue snapshot.
  - If ticket state is neither active nor terminal: terminate worker without workspace cleanup.
- If state refresh fails, keep workers running and try again on the next tick.

### 8.6 Startup Terminal Workspace Cleanup

When the service starts:

1. Query the ticket store for issues in terminal states.
2. For each returned issue identifier, remove the corresponding workspace directory.
3. If the terminal-issues fetch fails, log a warning and continue startup.

This prevents stale terminal workspaces from accumulating after restarts.

## 9. Workspace Management and Safety

### 9.1 Workspace Layout

Workspace root:

- `workspace.root` (normalized absolute path)

Per-issue workspace path:

- `<workspace.root>/<sanitized_issue_identifier>`

Workspace persistence:

- Workspaces are reused across runs for the same issue.
- Successful runs do not auto-delete workspaces.

### 9.2 Workspace Creation and Reuse

Input: `issue.identifier`

Algorithm summary:

1. Sanitize identifier to `workspace_key`.
2. Compute workspace path under workspace root.
3. Ensure the workspace path exists as a directory.
4. Mark `created_now=true` only if the directory was created during this call; otherwise
   `created_now=false`.
5. If `created_now=true`, run `after_create` hook if configured.

Notes:

- This section does not assume any specific repository/VCS workflow.
- Workspace preparation beyond directory creation (for example dependency bootstrap, checkout/sync,
  code generation) is implementation-defined and is typically handled via hooks.

### 9.3 OPTIONAL Workspace Population (Implementation-Defined)

The spec does not require any built-in VCS or repository bootstrap behavior.

Implementations MAY populate or synchronize the workspace using implementation-defined logic and/or
hooks (for example `after_create` and/or `before_run`).

Failure handling:

- Workspace population/synchronization failures return an error for the current attempt.
- If failure happens while creating a brand-new workspace, implementations MAY remove the partially
  prepared directory.
- Reused workspaces SHOULD NOT be destructively reset on population failure unless that policy is
  explicitly chosen and documented.

### 9.4 Workspace Hooks

Supported hooks:

- `hooks.after_create`
- `hooks.before_run`
- `hooks.after_run`
- `hooks.before_remove`

Execution contract:

- Execute in a local shell context appropriate to the host OS, with the workspace directory as
  `cwd`.
- On POSIX systems, `sh -lc <script>` (or a stricter equivalent such as `bash -lc <script>`) is a
  conforming default.
- Hooks run on the host (outside the sandbox); they are operator-trusted configuration. An
  implementation MAY additionally support sandboxed hook execution, documented as an extension.
- Hook timeout uses `hooks.timeout_ms`; default: `60000 ms`.
- Log hook start, failures, and timeouts.

Failure semantics:

- `after_create` failure or timeout is fatal to workspace creation.
- `before_run` failure or timeout is fatal to the current run attempt.
- `after_run` failure or timeout is logged and ignored.
- `before_remove` failure or timeout is logged and ignored.

### 9.5 Safety Invariants

This is the most important portability constraint.

Invariant 1: Run the coding agent only in the per-issue workspace path.

- Before launching the coding-agent subprocess, validate:
  - `cwd == workspace_path` (or the sandbox driver's documented stable mapping of it)

Invariant 2: Workspace path MUST stay inside workspace root.

- Normalize both paths to absolute.
- Require `workspace_path` to have `workspace_root` as a prefix directory.
- Reject any path outside the workspace root.

Invariant 3: Workspace key is sanitized.

- Only `[A-Za-z0-9._-]` allowed in workspace directory names.
- Replace all other characters with `_`.

Invariant 4: Sandbox write confinement.

- For any sandbox driver other than `none`, agent writes outside the workspace MUST be limited to
  the profile's configured `writable_paths`.

## 10. Agent Plugin Protocol (Coding Agent Integration)

This section defines Symphony's language-neutral responsibilities when integrating coding agents
through protocol plugins. Each plugin adapts one agent product's native session protocol — for
example the Codex app-server protocol, the Claude Code/Agent SDK protocol, or the OpenCode server
protocol — to the runner contract below.

Protocol source of truth:

- For protocol schemas, message payloads, transport framing, and method names, the targeted
  agent's native protocol documentation (or generated schema) is the source of truth for that
  plugin.
- Implementations MUST send messages that are valid for the agent version the plugin targets.
- If this specification appears to conflict with a targeted agent protocol, the agent protocol
  controls protocol shape and transport behavior.
- Symphony-specific requirements in this section still control orchestration behavior, workspace
  selection, sandbox launch, prompt construction, continuation handling, and observability
  extraction.

### 10.1 Plugin Contract

A plugin MUST provide, behind a uniform interface:

1. `launch(agent_definition, workspace, sandbox)` — start the agent subprocess.
2. `start_session(cwd, settings)` — initialize the protocol session/thread.
3. `run_turn(session, prompt, on_event)` — run one turn, streaming normalized events.
4. `continue_turn(session, guidance, on_event)` — run a continuation turn on the live thread.
5. `stop_session(session)` — terminate the session and subprocess cleanly.
6. Event normalization — translate native protocol events into the runtime events of
   Section 10.5, including token usage and rate-limit extraction.

Plugins are selected per run attempt from the resolved agent definition (`agents.<name>.plugin`).
One orchestrator process MUST support running different plugins concurrently for different issues.

### 10.2 Launch Contract

Subprocess launch parameters:

- Command: the agent definition's effective `command`
- Invocation: `bash -lc <command>`
- Working directory: workspace path
- Isolation: the resolved sandbox profile (Section 5.3.7); the subprocess and all its children run
  inside the sandbox
- Transport/framing: as required by the plugin's targeted protocol

RECOMMENDED additional process settings:

- Max line size: 10 MB (for safe buffering of stdio transports)

### 10.3 Session Startup Responsibilities

Reference: the targeted agent's protocol documentation for the selected plugin.

Startup MUST follow the targeted protocol. Symphony additionally requires the plugin client to:

- Start the agent subprocess in the per-issue workspace, inside the resolved sandbox.
- Initialize the session using the targeted protocol.
- Create or resume a coding-agent thread according to the targeted protocol.
- Supply the absolute per-issue workspace path as the thread/turn working directory wherever the
  targeted protocol accepts cwd.
- Start the first turn with the rendered issue prompt.
- Start later in-worker continuation turns on the same live thread with continuation guidance
  rather than resending the original issue prompt.
- Pass the agent definition's `settings` (for example approval and agent-native sandbox policy)
  using fields supported by the targeted protocol.
- Include issue-identifying metadata, such as `<issue.identifier>: <issue.title>`, when the
  targeted protocol supports turn or session titles.
- Advertise implemented client-side tools (Section 10.6) using the targeted protocol.

Session identifiers:

- Extract `thread_id` from the thread identity returned by the targeted protocol.
- Extract `turn_id` from each turn identity returned by the targeted protocol.
- Emit `session_id = "<thread_id>-<turn_id>"`
- Reuse the same `thread_id` for all continuation turns inside one worker run.
- Plugins whose targeted protocol lacks native thread/turn identities MUST synthesize stable
  equivalents and document the mapping.

### 10.4 Streaming Turn Processing

The client processes protocol updates according to the targeted protocol until the active turn
terminates.

Completion conditions:

- Targeted-protocol turn completion signal -> success
- Targeted-protocol turn failure signal -> failure
- Targeted-protocol turn cancellation signal -> failure
- turn timeout (`turn_timeout_ms`) -> failure
- subprocess exit -> failure

Continuation processing:

- If the worker decides to continue after a successful turn, it SHOULD start another turn on the
  same live thread using the targeted protocol.
- The agent subprocess SHOULD remain alive across those continuation turns and be stopped only
  when the worker run is ending.

Transport handling requirements:

- Follow the transport and framing rules of the targeted protocol.
- For stdio-based transports, keep protocol stream handling separate from diagnostic stderr
  handling unless the targeted protocol specifies otherwise.

### 10.5 Emitted Runtime Events (Upstream to Orchestrator)

The plugin client emits structured events to the orchestrator callback. Each event SHOULD include:

- `event` (enum/string)
- `timestamp` (UTC timestamp)
- `agent_name` (resolved agent definition name)
- `agent_pid` (if available)
- OPTIONAL `usage` map (token counts)
- payload fields as needed

Important emitted events include, for example:

- `session_started`
- `startup_failed`
- `turn_completed`
- `turn_failed`
- `turn_cancelled`
- `turn_ended_with_error`
- `turn_input_required`
- `approval_auto_approved`
- `unsupported_tool_call`
- `notification`
- `other_message`
- `malformed`

Plugins MUST normalize their native event streams into this set; orchestrator logic MUST NOT
depend on plugin-specific event names.

### 10.6 Approval, Tool Calls, and User Input Policy

Approval, sandbox, and user-input behavior is implementation-defined per deployment, configured
through agent `settings` and sandbox profiles.

Policy requirements:

- Each implementation MUST document its chosen approval, sandbox, and operator-confirmation
  posture.
- Approval requests and user-input-required events MUST NOT leave a run stalled indefinitely. An
  implementation MAY either satisfy them, surface them to an operator, auto-resolve them, or
  fail the run according to its documented policy.

Example high-trust behavior:

- Auto-approve command execution approvals for the session.
- Auto-approve file-change approvals for the session.
- Treat user-input-required turns as hard failure.

Unsupported dynamic tool calls:

- Supported dynamic tool calls that are explicitly implemented and advertised by the runtime SHOULD
  be handled according to their extension contract.
- If the agent requests a dynamic tool call that is not supported, return a tool failure response
  using the targeted protocol and continue the session.
- This prevents the session from stalling on unsupported tool execution paths.

Optional client-side tool extension:

- An implementation MAY expose a limited set of client-side tools to the agent session.
- Current standardized optional tool: `ticket_api`.
- If implemented, supported tools SHOULD be advertised to the session during startup using the
  mechanism supported by the targeted protocol; plugins whose targeted protocol cannot express
  client-side tools MUST document that limitation.
- Unsupported tool names SHOULD still return a failure result using the targeted protocol and
  continue the session.

`ticket_api` extension contract:

- Purpose: let the coding agent read and mutate tickets in the embedded ticketing system for the
  current session.
- All writes go through the same validated ticket store operations as the UI and REST API
  (Section 11).
- Preferred input shape:

  ```json
  {
    "operation": "get_ticket | list_tickets | update_ticket | transition_ticket | add_comment",
    "params": {
      "optional": "operation-specific parameters"
    }
  }
  ```

- `operation` MUST be a non-empty string naming exactly one supported operation.
- `params` is OPTIONAL and, when present, MUST be a JSON object.
- Minimum operations when the tool is implemented:
  - `get_ticket` (`identifier`): return the normalized ticket.
  - `list_tickets` (`states`, `labels`, both OPTIONAL): return matching normalized tickets.
  - `update_ticket` (`identifier` plus editable fields): edit title, description, priority,
    labels, blockers, or branch_name.
  - `transition_ticket` (`identifier`, `state`): move the ticket to another configured state.
  - `add_comment` (`identifier`, `body`): append a comment attributed to the agent session.
- Execute one operation per tool call; unknown operations are rejected as invalid input.
- Tool result semantics:
  - store operation succeeded -> `success=true` with the resulting ticket/comment payload
  - validation failure (unknown ticket, invalid state, malformed params) -> `success=false` with a
    structured error payload
  - store I/O failure -> `success=false` with an error payload
- Return structured tool output that the model can inspect in-session.
- State transitions made through this tool are observed by reconciliation like any other ticket
  write.

User-input-required policy:

- Implementations MUST document how targeted-protocol user-input-required signals are handled.
- A run MUST NOT stall indefinitely waiting for user input.
- A conforming implementation MAY fail the run, surface the request to an operator, satisfy it
  through an approved operator channel, or auto-resolve it according to its documented policy.
- The example high-trust behavior above fails user-input-required turns immediately.

### 10.7 Timeouts and Error Mapping

Timeouts (all from the run's agent definition):

- `read_timeout_ms`: request/response timeout during startup and sync requests
- `turn_timeout_ms`: total turn stream timeout
- `stall_timeout_ms`: enforced by orchestrator based on event inactivity

Error mapping (RECOMMENDED normalized categories):

- `plugin_not_found`
- `agent_not_found` (agent executable/command failed to start)
- `sandbox_setup_failed`
- `invalid_workspace_cwd`
- `response_timeout`
- `turn_timeout`
- `port_exit`
- `response_error`
- `turn_failed`
- `turn_cancelled`
- `turn_input_required`

### 10.8 Agent Runner Contract

The `Agent Runner` wraps workspace + sandbox + prompt + plugin client.

Behavior:

1. Create/reuse workspace for issue.
2. Resolve the agent definition and sandbox profile for the issue.
3. Build prompt from workflow template.
4. Start the plugin session inside the sandbox.
5. Forward normalized events to orchestrator.
6. On any error, fail the worker attempt (the orchestrator will retry).

Note:

- Workspaces are intentionally preserved after successful runs.
