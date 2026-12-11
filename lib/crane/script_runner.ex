# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ScriptRunner do
  @moduledoc """
  Runs a script file in a Python child process through a sandbox launcher and returns its exit
  code and captured output. It owns runtime selection by file extension, the child process
  environment (every variable is removed except a fixed allowlist), write-root and network
  settings, timeout clamping, and output truncation. Launcher and sandbox failures (exit codes
  96 to 98) are returned as errors rather than normal results. The runtimes defined here are
  python, sh, and perl.
  - run/4: executes a script with optional timeout_ms, write_roots, network, and
    max_output_chars settings.
  - runtimes/0: returns the runtime table.
  - runtime_for_extension/1: maps a file extension to a runtime name.
  - foreign?/1: reports whether a runtime is marked as foreign.
  - scoped_env/0: returns the environment entries that are unset for the child process.
  """

  require Logger

  @env_allowlist ~w(PATH HOME HOSTNAME container)

  @runtimes %{
    "python" => %{argv: ["python3", "-I"], extensions: ["py"], foreign: false},
    "sh" => %{argv: ["/bin/sh"], extensions: ["sh"], foreign: true},
    "perl" => %{argv: ["perl"], extensions: ["pl"], foreign: true}
  }

  @default_timeout_ms 30_000
  @max_timeout_ms 600_000
  @max_output_chars 8_000

  @type run_result :: %{
          exit_code: integer(),
          output: String.t(),
          truncated: boolean(),
          sandbox: map() | nil,
          runtime: String.t(),
          duration_ms: non_neg_integer()
        }

  @spec runtimes() :: %{String.t() => map()}
  def runtimes, do: @runtimes

  @spec runtime_for_extension(String.t()) :: String.t() | nil
  def runtime_for_extension(ext) when is_binary(ext) do
    ext = String.trim_leading(ext, ".")
    Enum.find_value(@runtimes, fn {name, %{extensions: exts}} -> if ext in exts, do: name end)
  end

  @spec foreign?(String.t()) :: boolean()
  def foreign?(runtime), do: match?(%{foreign: true}, Map.get(@runtimes, runtime))

  @spec run(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, run_result()} | {:error, term()}
  def run(script_path, runtime, args \\ [], opts \\ [])
      when is_binary(script_path) and is_list(args) do
    with {:ok, rt} <- fetch_runtime(runtime),
         {:ok, python} <- find_python(),
         {:ok, launcher} <- find_launcher(),
         :ok <- interpreter_present(rt) do
      timeout =
        opts |> Keyword.get(:timeout_ms, @default_timeout_ms) |> clamp(1_000, @max_timeout_ms)

      roots = Keyword.get(opts, :write_roots) || Crane.Permissions.Workspace.roots()
      net = if Keyword.get(opts, :network, false), do: "allow", else: "deny"
      max_chars = Keyword.get(opts, :max_output_chars, @max_output_chars)

      argv =
        ["-I", launcher, "--write-roots=" <> Enum.join(roots, ":"), "--net=" <> net, "--"] ++
          rt.argv ++ [script_path | Enum.map(args, &to_string/1)]

      started = System.monotonic_time(:millisecond)

      task =
        Task.async(fn ->
          try do
            {:ok,
             System.cmd(python, argv,
               stderr_to_stdout: true,
               env: scoped_env(),
               cd: System.tmp_dir!()
             )}
          rescue
            e -> {:raised, e}
          end
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, {output, code}}} ->
          duration = System.monotonic_time(:millisecond) - started
          interpret(output, code, runtime, duration, max_chars)

        {:ok, {:raised, e}} ->
          case Crane.Runtime.SpawnFailure.reason_of(e) do
            nil ->
              {:error, {:spawn_failed, Exception.message(e)}}

            errno ->
              {:error, {:process_spawn_failed, errno, Crane.Runtime.SpawnFailure.message(errno)}}
          end

        nil ->
          {:error, {:timeout, timeout}}
      end
    end
  end

  defp interpret(output, code, runtime, duration, max_chars) when code in [96, 97, 98] do
    status =
      output
      |> String.split("\n")
      |> Enum.find_value(fn line ->
        case Jason.decode(line) do
          {:ok, %{"sandbox_exec" => s}} -> s
          _ -> nil
        end
      end)

    reason = if code == 96, do: :launcher_failed, else: :sandbox_failed
    Logger.warning("[script_runner] #{reason} (exit #{code}) for #{runtime}: #{inspect(status)}")
    {:error, {reason, status || String.slice(output, 0, 300)}}
  end

  defp interpret(output, code, runtime, duration, max_chars) do
    {out, truncated} =
      if String.length(output) > max_chars,
        do:
          {String.slice(output, 0, max_chars) <> "\n[...truncated at #{max_chars} chars]", true},
        else: {output, false}

    {:ok,
     %{
       exit_code: code,
       output: out,
       truncated: truncated,
       sandbox: nil,
       runtime: runtime,
       duration_ms: duration
     }}
  end

  defp fetch_runtime(runtime) do
    case Map.fetch(@runtimes, runtime) do
      {:ok, rt} -> {:ok, rt}
      :error -> {:error, {:unknown_runtime, runtime, Map.keys(@runtimes) |> Enum.sort()}}
    end
  end

  defp interpreter_present(%{argv: [bin | _]}) do
    cond do
      String.starts_with?(bin, "/") and File.exists?(bin) -> :ok
      String.starts_with?(bin, "/") -> {:error, {:interpreter_missing, bin}}
      System.find_executable(bin) -> :ok
      true -> {:error, {:interpreter_missing, bin}}
    end
  end

  defp find_python do
    configured = Application.get_env(:crane, :codeact_python_path)

    cond do
      is_binary(configured) and File.exists?(configured) -> {:ok, configured}
      path = System.find_executable("python3") -> {:ok, path}
      true -> {:error, {:python_not_found, "python3 not on PATH"}}
    end
  end

  defp find_launcher do
    path = Path.join(:code.priv_dir(:crane), "sandbox_exec.py")
    if File.exists?(path), do: {:ok, path}, else: {:error, {:launcher_missing, path}}
  end

  @doc false
  def scoped_env do
    allowed = MapSet.new(@env_allowlist)

    System.get_env()
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> Enum.map(&{&1, nil})
  end

  defp clamp(v, lo, hi) when is_integer(v), do: v |> max(lo) |> min(hi)
  defp clamp(_, lo, _), do: lo
end
