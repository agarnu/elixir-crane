# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ShellExec do
  @moduledoc """
  Tool implementation for shell_exec, which runs a shell command and returns its combined
  output and exit code. It rejects empty commands and refuses commands matching a blocklist,
  checked against the raw text and against forms with quotes removed and simple assignments
  substituted. Runs are bounded by a timeout between 1 and 1800 seconds, output is truncated
  at 64KB, and the child environment is reduced to a small allowlist. Each run is wrapped with
  no_new_privs and a ptrace fence, and runs under bwrap when it is on the path.
  - execute/1 validates the command and runs it or returns an error
  - blocked?/1 applies the blocklist to each resolved form
  - run_command/2 selects the wrapper and falls back to plain bash if bwrap cannot create its
    namespace
  - scoped_env/0 unsets every variable outside PATH, HOME, HOSTNAME, and container
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:process_exec, :shell],
      key: ["command"],
      note:
        "never reachable from a gated channel: the model inside crane has no prompt-injection defenses. A mandate keys on the exact command string"
    )
  end

  require Logger
  @default_timeout_ms 30_000
  @max_timeout_ms 1_800_000
  @bwrap_bin "bwrap"
  @setpriv_bin "setpriv"
  @setpriv_argv ["--no-new-privs", "--"]
  @env_allowlist ~w(PATH HOME HOSTNAME container)
  @blocked_patterns [
    ~r/\b(podman|docker|nsenter|chroot|unshare)\b/,
    ~r/\b(sudo|su|doas|pkexec)\b/,
    ~r/\bchmod\s+.*\+s\b/,
    ~r/\bchown\s+root\b/,
    ~r/\brm\s+(-[a-zA-Z]*f[a-zA-Z]*\s+)?\//,
    ~r/\b(mkfs|fdisk|dd\s+if=)\b/,
    ~r/\b(reboot|shutdown|halt|poweroff)\b/,
    ~r/>\s*\/dev\/sd/,
    ~r/\b(iptables|ip6tables|nft|nftables)\b/,
    ~r/\b(nc|ncat)\s+-[a-z]*l/i,
    ~r/\bsocat\b/,
    ~r/\b(kill\s+-9|killall|pkill)\b/,
    ~r/\b(curl|wget).*\|\s*(sh|bash|zsh|python)\b/,
    ~r/\beval\b.*\$\(/,
    ~r/\bbase64\s+(-[a-zA-Z]*[dD][a-zA-Z]*|--decode)\b.*\|\s*(sh|bash|zsh|dash|python[0-9.]*)\b/,
    ~r/\b(sh|bash|zsh|dash|python[0-9.]*|eval)\b[^)]*(\$\(|<\(|`)[^)]*\bbase64\s+(-[a-zA-Z]*[dD][a-zA-Z]*|--decode)\b/,
    ~r/\bcat\s+.*\/(\.env|shadow|passwd|credentials)\b/,
    ~r/\bprintenv\b.*(_KEY|_TOKEN|_SECRET|_PASSWORD)\b/i,
    ~r/(^|;|&&|\|\||\|)\s*env\s*($|;|&&|\|\||\|)/,
    ~r/(^|;|&&|\|\||\|)\s*printenv\s*($|;|&&|\|\||\|)/,
    ~r/(^|;|&&|\|\||\|)\s*set\s*($|;|&&|\|\||\|)/,
    ~r/(^|;|&&|\|\||\|)\s*export\s+-p\b/,
    ~r/\bdeclare\s+-x\s*($|;|&&|\|\||\|)/,
    ~r/\/proc\/(self|[0-9]+)(\/task\/[0-9]+)?\/environ\b/,
    ~r/>\s*\/(etc|usr|bin|sbin)\//,
    ~r/\btee\s+\/(etc|usr|bin|sbin)\//
  ]

  @impl true
  def describe do
    %{
      name: "shell_exec",
      capabilities: ["shell-execution", "command-running", "data-processing"],
      description:
        "Execute a shell command. Returns stdout, stderr, and exit code. Dangerous commands are blocked.",
      params: [
        %{
          name: "command",
          type: "string",
          required: true,
          description: "shell command to execute",
          default: nil
        },
        %{
          name: "timeout_ms",
          type: "integer",
          required: false,
          description: "timeout in milliseconds (default 30000, max 300000)",
          default: @default_timeout_ms
        }
      ]
    }
  end

  def blocked_message, do: "command blocked by security policy"

  @impl true
  def execute(%{"command" => command} = params) when is_binary(command) do
    timeout =
      params
      |> Map.get("timeout_ms", @default_timeout_ms)
      |> min(@max_timeout_ms)
      |> max(1000)

    cond do
      String.trim(command) == "" ->
        {:error, :schema, "command cannot be empty"}

      blocked?(command) ->
        Logger.warning("[shell_exec] BLOCKED: #{String.slice(command, 0, 100)}")
        {:error, :schema, blocked_message()}

      true ->
        run_command(command, timeout)
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'command' (string)"}

  defp blocked?(command) do
    forms = resolved_forms(command)

    Enum.any?(forms, fn form ->
      Enum.any?(@blocked_patterns, &Regex.match?(&1, form))
    end) or Enum.any?(forms, &proc_environ_leaf_risk?/1)
  end

  @subst_passes 3

  defp resolved_forms(command) do
    unquoted = String.replace(command, ~r/['"]/, "")

    [command, unquoted]
    |> Enum.flat_map(&[&1, substitute_assignments(&1)])
    |> Enum.uniq()
  end

  defp substitute_assignments(command) do
    assignments =
      ~r/(?:^|[\s;&|(])([A-Za-z_][A-Za-z0-9_]*)=([^\s;&|()]*)/
      |> Regex.scan(command)
      |> Map.new(fn [_full, name, value] -> {name, String.replace(value, ~r/['"]/, "")} end)

    Enum.reduce(1..@subst_passes, command, fn _pass, acc ->
      Enum.reduce(assignments, acc, fn {name, value}, form ->
        form
        |> String.replace("${#{name}}", value)
        |> String.replace("$#{name}", value)
      end)
    end)
  end

  @dynamic_metachars ~w(* ? [ ] { } $ `)

  defp proc_environ_leaf_risk?(form) do
    tokens = String.split(form, ~r/[\s;&|()<>]+/, trim: true)

    mentions_proc? =
      Enum.any?(tokens, fn token ->
        String.contains?(token, "/proc/") or String.trim_trailing(token, "/") == "/proc"
      end)

    Enum.any?(tokens, fn token ->
      leaf = token |> String.trim_trailing("/") |> Path.basename()

      cond do
        mentions_proc? and leaf == "environ" -> true
        not String.contains?(token, "/proc/") -> false
        leaf == "environ" -> true
        true -> String.contains?(leaf, @dynamic_metachars)
      end
    end)
  end

  defp run_command(command, timeout) do
    {bin, args} = command_argv(command)

    case exec(bin, args, timeout) do
      {:ok, %{output: output, exit_code: exit_code}} = result ->
        if used_bwrap?(bin) and bwrap_setup_failed?(output, exit_code) do
          Logger.warning(
            "[shell_exec] bwrap is on PATH but could not create its namespace under this " <>
              "container's privilege profile; this call runs inside the application container " <>
              "without the inner wrapper. bwrap output: " <>
              "#{inspect(String.slice(output, 0, 200))}"
          )

          exec("bash", ["-c", command], timeout)
        else
          result
        end

      other ->
        other
    end
  end

  defp exec(bin, args, timeout) do
    with {:ok, {bin, args}} <- {bin, args} |> no_new_privs() |> ptrace_fence() do
      run_task(bin, args, timeout)
    end
  end

  defp run_task(bin, args, timeout) do
    task =
      Task.async(fn ->
        try do
          {:ok, System.cmd(bin, args, stderr_to_stdout: true, env: scoped_env())}
        rescue
          e -> {:raised, e}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:raised, e}} ->
        Crane.Runtime.SpawnFailure.tool_error(e) ||
          {:error, :execution, "command failed: #{Exception.message(e)}"}

      {:ok, {:ok, {"{\"crane_fence\":" <> _ = output, code}}} when code in 96..98 ->
        Logger.error(
          "[shell_exec] ptrace fence did not arm — command NOT run: #{String.slice(output, 0, 200)}"
        )

        {:error, :execution,
         "shell_exec refused: the ptrace fence did not arm, so the command was not run: " <>
           String.slice(output, 0, 200)}

      {:ok, {:ok, {output, exit_code}}} ->
        truncated =
          if byte_size(output) > 65_536 do
            String.slice(output, 0, 65_536) <> "\n... [truncated at 64KB]"
          else
            output
          end

        {:ok,
         %{
           output: truncated,
           exit_code: exit_code,
           truncated: byte_size(output) > 65_536
         }}

      nil ->
        {:error, :timeout, "command timed out after #{timeout}ms"}

      {:exit, reason} ->
        Crane.Runtime.SpawnFailure.tool_error(reason) ||
          {:error, :execution, "command exited: #{inspect(reason)}"}
    end
  rescue
    e ->
      Crane.Runtime.SpawnFailure.tool_error(e) ||
        {:error, :execution, "command failed: #{Exception.message(e)}"}
  end

  defp scoped_env do
    allowed = MapSet.new(@env_allowlist)

    System.get_env()
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> Enum.map(&{&1, nil})
  end

  defp used_bwrap?(bin), do: Path.basename(bin) == @bwrap_bin
  @doc false
  def no_new_privs({bin, args}) do
    case setpriv_check_fn().(@setpriv_bin) do
      nil ->
        Logger.warning("[shell_exec] setpriv not found on PATH — child runs without no_new_privs")
        {bin, args}

      setpriv_path ->
        {setpriv_path, @setpriv_argv ++ [bin | args]}
    end
  end

  @doc false
  def ptrace_fence({bin, args}) do
    case fence_path_fn().() do
      nil ->
        Logger.error("[shell_exec] crane-fence missing from this build — command refused")

        {:error, :execution,
         "shell_exec refused: the ptrace fence (priv/native/crane-fence) is missing from this build"}

      fence ->
        {:ok, {fence, ["--", bin | args]}}
    end
  end

  defp fence_path_fn do
    Application.get_env(:crane, :shell_exec_fence_path_fn, &Crane.Runtime.Hardening.fence_path/0)
  end

  defp setpriv_check_fn do
    Application.get_env(:crane, :shell_exec_setpriv_check_fn, &System.find_executable/1)
  end

  defp bwrap_setup_failed?(output, exit_code) do
    exit_code != 0 and String.contains?(output, "bwrap: Creating new namespace failed")
  end

  defp command_argv(command) do
    case bwrap_check_fn().(@bwrap_bin) do
      nil ->
        note_no_inner_wrapper()
        {"bash", ["-c", command]}

      bwrap_path ->
        {bwrap_path, bwrap_argv() ++ ["bash", "-c", command]}
    end
  end

  @no_wrapper_noted_key {__MODULE__, :no_inner_wrapper_noted}

  defp note_no_inner_wrapper do
    unless :persistent_term.get(@no_wrapper_noted_key, false) do
      :persistent_term.put(@no_wrapper_noted_key, true)

      Logger.info(
        "[shell_exec] commands run inside the application container, which is their boundary; " <>
          "no inner sandbox wrapper is installed"
      )
    end
  end

  defp bwrap_argv do
    [
      "--ro-bind",
      "/",
      "/",
      "--dev",
      "/dev",
      "--proc",
      "/proc",
      "--tmpfs",
      "/tmp",
      "--unshare-pid",
      "--unshare-uts",
      "--unshare-ipc",
      "--die-with-parent"
    ]
  end

  defp bwrap_check_fn,
    do: Application.get_env(:crane, :shell_exec_bwrap_check_fn, &System.find_executable/1)
end
