# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Runtime.Hardening do
  @moduledoc """
  Hardens the running BEAM process at boot and reports its hardening state. When the
  :beam_nondumpable config is enabled, it marks the VM non-dumpable through a native prctl
  call so same-user processes cannot read its environment or memory, and it records the
  outcome for later lookup. It also reports the dumpable flag, whether the shell-exec fence
  binary is present, and whether the release cookie is readable from disk, then turns those
  checks into a health summary that lists weakened conditions.
  - harden_at_boot/0 applies the non-dumpable setting and stores the result.
  - dumpable/0 returns the current dumpable flag, or nil if it cannot be read.
  - fence_path/0 returns the fence binary path when it is an executable regular file.
  - release_cookie/1 reports whether the cookie file is readable or available only through the
    environment.
  - status/0 and degraded_reasons/1 build the health summary and list weakened conditions.
  """

  require Logger

  alias Crane.Native.Prctl

  @boot_key {__MODULE__, :boot}

  @spec harden_at_boot() :: :ok | {:error, term()} | :skipped
  def harden_at_boot do
    result =
      if Application.get_env(:crane, :beam_nondumpable, true) do
        set_nondumpable()
      else
        :skipped
      end

    case result do
      :ok ->
        Logger.info(
          "[hardening] BEAM is non-dumpable: same-uid processes cannot read /proc/<beam>/{environ,mem}"
        )

      :skipped ->
        Logger.warning("[hardening] :beam_nondumpable is false — the BEAM stays dumpable")

      {:error, reason} ->
        Logger.error(
          "[hardening] could not make the BEAM non-dumpable (#{inspect(reason)}) — any same-uid " <>
            "process can read /proc/<beam>/environ and /proc/<beam>/mem; /health reports beam_dumpable"
        )
    end

    :persistent_term.put(@boot_key, result)
    result
  end

  defp set_nondumpable do
    with :ok <- Prctl.ensure_loaded(),
         {:ok, 0} <- Prctl.set_dumpable(0) do
      :ok
    else
      {:ok, other} -> {:error, {:read_back, other}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  end

  @spec dumpable() :: 0 | 1 | nil
  def dumpable do
    with :ok <- Prctl.ensure_loaded(),
         {:ok, v} <- Prctl.get_dumpable() do
      v
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @spec fence_path() :: String.t() | nil
  def fence_path do
    path = Application.app_dir(:crane, "priv/native/crane-fence")

    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0 -> path
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @spec release_cookie() :: %{state: atom()} | %{state: atom(), path: String.t()}
  def release_cookie(root \\ to_string(:code.root_dir())) do
    if Node.alive?() do
      cookie_state(Path.join([root, "releases", "COOKIE"]), Atom.to_string(Node.get_cookie()))
    else
      %{state: :not_distributed}
    end
  end

  @doc false
  def cookie_state(path, live_cookie) do
    case File.read(path) do
      {:ok, contents} ->
        if String.trim(contents) == live_cookie,
          do: %{state: :file_readable, path: path},
          else: %{state: :env_only, path: path}

      {:error, _} ->
        %{state: :env_only, path: path}
    end
  end

  def status do
    boot =
      case :persistent_term.get(@boot_key, :not_run) do
        :ok -> "nondumpable"
        :skipped -> "skipped (config :beam_nondumpable false)"
        :not_run -> "not_run"
        {:error, reason} -> "failed: #{inspect(reason)}"
      end

    %{
      beam_dumpable: dumpable(),
      boot: boot,
      fence_present: fence_path() != nil,
      release_cookie: release_cookie().state
    }
  end

  def degraded_reasons(%{} = s) do
    [
      if(s.beam_dumpable != 0, do: "beam_dumpable"),
      if(s.fence_present != true, do: "shell_exec_fence_missing"),
      if(s.release_cookie == :file_readable, do: "release_cookie_file_readable")
    ]
    |> Enum.reject(&is_nil/1)
  end
end
