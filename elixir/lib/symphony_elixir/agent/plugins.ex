defmodule SymphonyElixir.Agent.Plugins do
  @moduledoc """
  Registry that resolves the configured coding agent plugin module.

  The plugin is selected through the `agent` section of `WORKFLOW.md`:

      agent:
        kind: claude_code

  or, for plugins shipped outside this codebase:

      agent:
        module: MyApp.AgentPlugin

  `agent.module` takes precedence over `agent.kind`. The module must implement
  the `SymphonyElixir.Agent.Plugin` behaviour.
  """

  alias SymphonyElixir.Agent.Plugin

  @builtin %{
    "codex" => SymphonyElixir.Agents.Codex,
    "claude_code" => SymphonyElixir.Agents.ClaudeCode,
    "opencode" => SymphonyElixir.Agents.OpenCode
  }

  @kind_aliases %{
    "claude" => "claude_code",
    "claudecode" => "claude_code",
    "open_code" => "opencode"
  }

  @default_kind "codex"

  @spec builtin_kinds() :: [String.t()]
  def builtin_kinds, do: Map.keys(@builtin) |> Enum.sort()

  @spec resolve(map()) :: {:ok, module()} | {:error, term()}
  def resolve(settings) do
    agent_settings = Map.get(settings, :agent) || %{}

    case Map.get(agent_settings, :module) do
      module_name when is_binary(module_name) and module_name != "" ->
        resolve_module(module_name)

      _ ->
        resolve_kind(Map.get(agent_settings, :kind))
    end
  end

  @spec resolve!(map()) :: module()
  def resolve!(settings) do
    case resolve(settings) do
      {:ok, plugin} ->
        plugin

      {:error, reason} ->
        raise ArgumentError, message: "Unable to resolve agent plugin: #{inspect(reason)}"
    end
  end

  defp resolve_kind(kind) do
    normalized = normalize_kind(kind)

    case Map.fetch(@builtin, normalized) do
      {:ok, plugin} ->
        {:ok, plugin}

      :error ->
        {:error, {:unsupported_agent_kind, kind, known: builtin_kinds()}}
    end
  end

  defp normalize_kind(kind) when is_binary(kind) do
    normalized =
      kind
      |> String.trim()
      |> String.downcase()
      |> String.replace("-", "_")

    Map.get(@kind_aliases, normalized, normalized)
  end

  defp normalize_kind(_kind), do: @default_kind

  defp resolve_module(module_name) do
    module =
      case module_name do
        "Elixir." <> _rest -> module_name
        _ -> "Elixir." <> module_name
      end
      |> String.to_atom()

    cond do
      not Code.ensure_loaded?(module) ->
        {:error, {:agent_plugin_module_not_found, module_name}}

      not implements_plugin_behaviour?(module) ->
        {:error, {:agent_plugin_behaviour_not_implemented, module_name}}

      true ->
        {:ok, module}
    end
  end

  defp implements_plugin_behaviour?(module) do
    Plugin.behaviour_info(:callbacks)
    |> Enum.all?(fn {name, arity} -> function_exported?(module, name, arity) end)
  end
end
