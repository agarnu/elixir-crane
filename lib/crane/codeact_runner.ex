# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CodeactRunner do
  @moduledoc """
  Runs Python code strings in a separate interpreter process and exchanges JSON lines with it
  over an Erlang port. The module owns that child process: it starts the runner, sends exec
  requests carrying the code, a capability list, a timeout, and an output limit, and stops the
  process. It also decides how the child is confined. It uses a workspace sandbox with write
  roots and a network flag, or a ptrace fence wrapper when sandboxing is disabled, and it
  limits the child's environment to a small allowlist. Sandbox state from the runner's startup
  banner is checked by sandboxed? to confirm that filesystem, network, and subprocess
  restrictions match what was requested.
  - start/1 launches the runner and waits for its ready banner.
  - exec/4 sends one request and returns the decoded response with the updated struct.
  - stop/1 asks the runner to exit and closes the port.
  - sandboxed?/2 reports whether the running sandbox matches the requested network and
    subprocess settings.
  """

  require Logger

  @enforce_keys [:port]
  defstruct [:port, buf: "", landlock: nil, launch_caps: []]

  @type t :: %__MODULE__{
          port: port(),
          buf: binary(),
          landlock: map() | nil,
          launch_caps: [String.t()]
        }

  @type sandbox_opt ::
          {:sandbox, :workspace | :none}
          | {:write_roots, [String.t()]}
          | {:network, boolean()}
          | {:capabilities, [String.t()]}
  @env_allowlist ~w(PATH HOME HOSTNAME container)

  @startup_timeout_ms 15_000
  @exec_grace_ms 5_000

  @spec start([sandbox_opt()]) :: {:ok, t()} | {:error, term()}
  def start(opts \\ []) do
    with {:ok, python} <- find_python(),
         {:ok, script} <- find_script(),
         {:ok, port} <- open_port(python, script, opts) do
      case recv_line(%__MODULE__{port: port}, @startup_timeout_ms) do
        {:ok, line, runner} ->
          case Jason.decode(line) do
            {:ok, %{"ready" => true} = banner} ->
              {:ok,
               %{
                 runner
                 | landlock: Map.get(banner, "landlock"),
                   launch_caps: opts |> Keyword.get(:capabilities, []) |> List.wrap()
               }}

            other ->
              close(runner)
              {:error, {:bad_startup_banner, other}}
          end

        {:error, reason, runner} ->
          close(runner)
          {:error, {:startup_failed, reason}}
      end
    end
  end

  defp open_port(python, script, opts) do
    with {:ok, {exe, args}} <- fenced(python, ["-I", "-u", script | sandbox_args(opts)], opts) do
      {:ok,
       Port.open({:spawn_executable, exe}, [
         :binary,
         :exit_status,
         :hide,
         args: args,
         env: scoped_env(),
         cd: System.tmp_dir!()
       ])}
    end
  rescue
    e ->
      case Crane.Runtime.SpawnFailure.reason_of(e) do
        nil ->
          reraise e, __STACKTRACE__

        errno ->
          {:error, {:process_spawn_failed, errno, Crane.Runtime.SpawnFailure.message(errno)}}
      end
  end

  @spec exec(t(), String.t(), [String.t()], keyword()) ::
          {{:ok, map()} | {:error, term()}, t()}
  def exec(%__MODULE__{} = runner, code, capabilities, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 30_000)
    max_output_chars = Keyword.get(opts, :max_output_chars, 6_000)

    request =
      Jason.encode!(%{
        op: "exec",
        code: code,
        capabilities: capabilities,
        timeout_ms: timeout_ms,
        max_output_chars: max_output_chars
      })

    Port.command(runner.port, request <> "\n")

    case recv_line(runner, timeout_ms + @exec_grace_ms) do
      {:ok, line, runner} ->
        case Jason.decode(line) do
          {:ok, resp} -> {{:ok, resp}, runner}
          {:error, _} -> {{:error, {:bad_response, line}}, runner}
        end

      {:error, reason, runner} ->
        {{:error, reason}, runner}
    end
  rescue
    e -> {{:error, {:port_gone, Exception.message(e)}}, runner}
  end

  @spec stop(t()) :: :ok
  def stop(%__MODULE__{} = runner) do
    _ =
      try do
        Port.command(runner.port, Jason.encode!(%{op: "exit"}) <> "\n")
      rescue
        _ -> :ok
      end

    close(runner)
  end

  @spec sandboxed?(t(), keyword()) :: boolean()
  def sandboxed?(%__MODULE__{landlock: ll, launch_caps: caps}, opts \\ []) do
    network? = Keyword.get(opts, :network, false)
    subprocess? = "subprocess" in List.wrap(caps)

    case ll do
      %{"enabled" => true, "fs" => true, "net" => net} ->
        net_ok = (network? and net == "allowed") or (not network? and net == "denied")

        exec_ok =
          subprocess? or
            (Map.get(ll, "exec") == "denied" and Map.get(ll, "exec_syscalls") == "denied")

        net_ok and exec_ok

      _ ->
        false
    end
  end

  defp fenced(python, args, opts) do
    case Keyword.get(opts, :sandbox, :workspace) do
      :none ->
        case Crane.Runtime.Hardening.fence_path() do
          nil ->
            {:error,
             {:startup_failed,
              "ptrace fence (priv/native/crane-fence) missing from this build"}}

          fence ->
            {:ok, {fence, ["--", python | args]}}
        end

      _ ->
        {:ok, {python, args}}
    end
  end

  defp sandbox_args(opts) do
    caps = "--caps=" <> (opts |> Keyword.get(:capabilities, []) |> List.wrap() |> Enum.join(","))

    case Keyword.get(opts, :sandbox, :workspace) do
      :none ->
        ["--sandbox=none", caps]

      :workspace ->
        roots = Keyword.get(opts, :write_roots) || Crane.Permissions.Workspace.roots()
        net = if Keyword.get(opts, :network, false), do: "allow", else: "deny"
        ["--sandbox=workspace", "--write-roots=" <> Enum.join(roots, ":"), "--net=" <> net, caps]
    end
  end

  defp close(%__MODULE__{port: port}) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end

    :ok
  end

  defp recv_line(%__MODULE__{} = runner, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_recv_line(runner, deadline)
  end

  defp do_recv_line(%__MODULE__{buf: buf} = runner, deadline) do
    case :binary.split(buf, "\n") do
      [line, rest] ->
        {:ok, line, %{runner | buf: rest}}

      [_partial] ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout, runner}
        else
          port = runner.port

          receive do
            {^port, {:data, data}} ->
              do_recv_line(%{runner | buf: buf <> data}, deadline)

            {^port, {:exit_status, status}} ->
              {:error, {:runner_exited, status}, runner}
          after
            remaining -> {:error, :timeout, runner}
          end
        end
    end
  end

  defp find_python do
    configured = Application.get_env(:crane, :codeact_python_path)

    cond do
      is_binary(configured) and File.exists?(configured) -> {:ok, configured}
      is_binary(configured) -> {:error, {:python_not_found, configured}}
      path = System.find_executable("python3") -> {:ok, path}
      true -> {:error, {:python_not_found, "python3 not on PATH"}}
    end
  end

  defp find_script do
    path = Path.join(:code.priv_dir(:crane), "codeact_runner.py")
    if File.exists?(path), do: {:ok, path}, else: {:error, {:runner_script_missing, path}}
  end

  @doc false
  def scoped_env do
    allowed = MapSet.new(@env_allowlist)

    System.get_env()
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> Enum.map(&{String.to_charlist(&1), false})
  end
end
