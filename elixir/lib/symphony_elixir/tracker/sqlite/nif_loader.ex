defmodule SymphonyElixir.Tracker.Sqlite.NifLoader do
  @moduledoc """
  Locates the exqlite native library when Symphony runs as an escript.

  Escript archives cannot carry native libraries, so `mix build` copies the
  compiled exqlite application next to the escript (`bin/exqlite`). Before the
  SQLite tracker opens a database, this module makes sure exqlite's on-disk
  directory is on the code path so the NIF can load. The lookup order is:

  1. The directory already resolved by the VM (regular `mix` runs)
  2. `$SYMPHONY_EXQLITE_DIR` (a directory containing `ebin` and `priv`)
  3. `exqlite/` next to the running escript (created by `mix build`)
  4. `../_build/<env>/lib/exqlite` relative to the escript (running from a checkout)
  """

  @spec ensure_available() :: :ok | {:error, :exqlite_nif_unavailable}
  def ensure_available do
    ensure_available(nif_on_disk?())
  end

  @doc false
  @spec ensure_available(boolean()) :: :ok | {:error, :exqlite_nif_unavailable}
  def ensure_available(true), do: :ok

  def ensure_available(false) do
    add_first_existing(candidate_ebin_dirs(escript_dir(), System.get_env("SYMPHONY_EXQLITE_DIR")))
  end

  @doc false
  @spec nif_on_disk?(atom()) :: boolean()
  def nif_on_disk?(app \\ :exqlite) do
    case :code.priv_dir(app) do
      {:error, _reason} -> false
      path -> File.dir?(path)
    end
  end

  @doc false
  @spec candidate_ebin_dirs(Path.t() | nil, String.t() | nil) :: [Path.t()]
  def candidate_ebin_dirs(escript_dir, env_override) do
    env_candidates = if env_override in [nil, ""], do: [], else: [Path.join(env_override, "ebin")]

    escript_candidates =
      case escript_dir do
        nil ->
          []

        dir ->
          [
            Path.join([dir, "exqlite", "ebin"]),
            Path.expand(Path.join([dir, "..", "_build", "dev", "lib", "exqlite", "ebin"])),
            Path.expand(Path.join([dir, "..", "_build", "prod", "lib", "exqlite", "ebin"]))
          ]
      end

    env_candidates ++ escript_candidates
  end

  @doc false
  @spec add_first_existing([Path.t()]) :: :ok | {:error, :exqlite_nif_unavailable}
  def add_first_existing(dirs) do
    case Enum.find(dirs, &File.dir?/1) do
      nil ->
        {:error, :exqlite_nif_unavailable}

      dir ->
        true = :code.add_patha(String.to_charlist(dir))
        :ok
    end
  end

  @doc false
  @spec escript_dir((-> charlist())) :: Path.t() | nil
  def escript_dir(script_name \\ &:escript.script_name/0) do
    Path.dirname(to_string(script_name.()))
  catch
    _kind, _reason -> nil
  end
end
