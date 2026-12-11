# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Probes do
  @moduledoc """
  Collects runtime health snapshots for the rescue tooling: BEAM VM statistics, process
  rankings by mailbox length and memory, bounded supervision tree walks, container resource
  and zombie-process counts, a fork check, an HTTP health probe of the running application,
  and a summary of any Erlang crash dump. Process-facing probes run under a timeout so an
  unresponsive target cannot block the caller. Results are plain maps meant for reporting.
  - runtime/1 reports node, OTP and Elixir versions, uptime, memory, and process, port, and
    atom usage.
  - processes/1 lists the top processes by mailbox length and by memory.
  - supervision/2 walks supervisor children to a bounded depth.
  - health/1 requests the configured health URL and decodes its JSON body.
  - crash_dump/0 reports the presence, size, age, and first lines of the crash dump file.
  """

  @top 10
  @depth 3
  @call_timeout 5_000

  def bounds, do: %{top_processes: @top, supervision_depth: @depth}

  def runtime(profile) do
    {uptime_ms, _} = :erlang.statistics(:wall_clock)
    app = String.to_atom(Map.get(profile, "app", "crane"))

    %{
      node: Node.self(),
      otp_release: List.to_string(:erlang.system_info(:otp_release)),
      elixir: System.version(),
      app_version: app |> Application.spec(:vsn) |> to_string(),
      uptime_s: div(uptime_ms, 1000),
      memory_mb: Map.new(:erlang.memory(), fn {k, v} -> {k, div(v, 1_048_576)} end),
      processes: gauge(:erlang.system_info(:process_count), :erlang.system_info(:process_limit)),
      ports: gauge(:erlang.system_info(:port_count), :erlang.system_info(:port_limit)),
      atoms: gauge(:erlang.system_info(:atom_count), :erlang.system_info(:atom_limit)),
      ets_tables: length(:ets.all()),
      run_queue: :erlang.statistics(:run_queue),
      schedulers_online: :erlang.system_info(:schedulers_online)
    }
  end

  defp gauge(count, limit),
    do: %{count: count, limit: limit, pct: Float.round(count * 100 / max(limit, 1), 1)}

  def processes(_profile) do
    infos =
      for pid <- Process.list(),
          info =
            Process.info(pid, [
              :message_queue_len,
              :memory,
              :registered_name,
              :current_function,
              :initial_call,
              :status
            ]),
          is_list(info),
          do: Map.new(info)

    %{
      total: length(infos),
      with_backlog: Enum.count(infos, &(&1.message_queue_len > 0)),
      by_mailbox:
        infos
        |> Enum.filter(&(&1.message_queue_len > 0))
        |> Enum.sort_by(&(-&1.message_queue_len))
        |> Enum.take(@top)
        |> Enum.map(&proc_view/1),
      by_memory: infos |> Enum.sort_by(&(-&1.memory)) |> Enum.take(@top) |> Enum.map(&proc_view/1)
    }
  end

  defp proc_view(info) do
    name =
      case info.registered_name do
        [] -> mfa(info.initial_call)
        name -> inspect(name)
      end

    %{
      name: name,
      mailbox: info.message_queue_len,
      memory_kb: div(info.memory, 1024),
      status: info.status,
      at: mfa(info.current_function)
    }
  end

  defp mfa({m, f, a}), do: "#{inspect(m)}.#{f}/#{a}"
  defp mfa(other), do: inspect(other)

  def supervision(root, depth \\ @depth) do
    case Process.whereis(root) do
      nil -> %{root: inspect(root), alive: false}
      _pid -> %{root: inspect(root), alive: true, supervisors: walk(root, inspect(root), depth)}
    end
  end

  defp walk(_sup, _path, 0), do: []

  defp walk(sup, path, depth) do
    case call(fn -> Supervisor.which_children(sup) end) do
      {:ok, children} ->
        here = %{
          supervisor: path,
          children: length(children),
          running: Enum.count(children, fn {_, pid, _, _} -> is_pid(pid) end),
          restarting: for({id, :restarting, _, _} <- children, do: inspect(id)),
          not_running: for({id, :undefined, _, _} <- children, do: inspect(id))
        }

        below =
          for {id, pid, :supervisor, _} <- children,
              is_pid(pid),
              entry <- walk(pid, path <> "/" <> inspect(id), depth - 1),
              do: entry

        [here | below]

      {:error, reason} ->
        [%{supervisor: path, unavailable: reason}]
    end
  end

  def introspection(mod) do
    cond do
      is_nil(mod) -> {:skipped, "no introspection module in this release"}
      not function_exported?(mod, :read_all, 0) -> {:skipped, "#{inspect(mod)} has no read_all/0"}
      true -> {:ok, mod.read_all()}
    end
  end

  def container do
    pids = limit_gauge("/sys/fs/cgroup/pids.current", "/sys/fs/cgroup/pids.max")
    mem = limit_gauge("/sys/fs/cgroup/memory.current", "/sys/fs/cgroup/memory.max")

    %{
      pids: pids,
      memory_mb:
        case mem do
          %{current: c, max: m} = g ->
            %{
              g
              | current: div(c, 1_048_576),
                max: if(is_integer(m), do: div(m, 1_048_576), else: m)
            }

          other ->
            other
        end,
      zombies: zombies(),
      fork: fork_probe()
    }
  end

  defp limit_gauge(current_path, max_path) do
    with {:ok, cur} <- read_int(current_path) do
      case read_int(max_path) do
        {:ok, max} -> %{current: cur, max: max, pct: Float.round(cur * 100 / max(max, 1), 1)}
        _ -> %{current: cur, max: "unlimited", pct: nil}
      end
    else
      {:error, reason} -> %{unavailable: "#{current_path}: #{inspect(reason)}"}
    end
  end

  defp read_int(path) do
    with {:ok, body} <- File.read(path),
         {n, _} <- Integer.parse(String.trim(body)) do
      {:ok, n}
    else
      :error -> {:error, :not_a_number}
      {:error, reason} -> {:error, reason}
    end
  end

  defp zombies do
    case File.ls("/proc") do
      {:ok, entries} ->
        entries
        |> Enum.filter(&Regex.match?(~r/^[0-9]+$/, &1))
        |> Enum.count(fn pid ->
          case File.read("/proc/#{pid}/stat") do
            {:ok, stat} -> stat |> String.split(") ") |> List.last() |> String.starts_with?("Z")
            _ -> false
          end
        end)

      {:error, reason} ->
        "unavailable: #{inspect(reason)}"
    end
  end

  defp fork_probe do
    case System.find_executable("true") do
      nil ->
        "skipped: no `true` executable"

      exe ->
        case call(fn -> System.cmd(exe, []) end) do
          {:ok, {_, 0}} -> "ok"
          {:ok, {_, code}} -> "failed: exit #{code}"
          {:error, reason} -> "failed: #{reason}"
        end
    end
  end

  def health(profile) do
    port =
      System.get_env(Map.get(profile, "port_env", "PORT")) ||
        to_string(Map.get(profile, "default_port", 4001))

    url =
      Map.get(profile, "health_url") ||
        "http://127.0.0.1:#{port}#{Map.get(profile, "health_path", "/health")}"

    _ = :inets.start()

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [timeout: 6_000, connect_timeout: 2_000],
           body_format: :binary
         ) do
      {:ok, {{_, code, _}, _headers, body}} ->
        %{url: url, answered: true, http_status: code, body: decode(body)}

      {:error, reason} ->
        %{url: url, answered: false, error: short(reason)}
    end
  end

  defp decode(body) do
    with true <- Code.ensure_loaded?(Jason),
         {:ok, json} <- Jason.decode(body) do
      json
    else
      _ -> String.slice(body, 0, 2_000)
    end
  end

  def crash_dump do
    path = System.get_env("ERL_CRASH_DUMP") || Path.join(File.cwd!(), "erl_crash.dump")

    case File.stat(path, time: :posix) do
      {:ok, stat} ->
        head =
          case File.open(path, [:read, :binary], &:file.read(&1, 600)) do
            {:ok, {:ok, data}} when is_binary(data) ->
              data |> String.split("\n") |> Enum.take(4) |> Enum.join("\n")

            _ ->
              nil
          end

        %{
          present: true,
          path: path,
          size_mb: div(stat.size, 1_048_576),
          age_s: System.os_time(:second) - stat.mtime,
          head: head
        }

      {:error, :enoent} ->
        %{present: false, path: path}

      {:error, reason} ->
        %{present: "unknown", path: path, error: inspect(reason)}
    end
  end

  defp call(fun) do
    {pid, ref} =
      spawn_monitor(fn ->
        exit({:rescue_result, fun.()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:rescue_result, value}} -> {:ok, value}
      {:DOWN, ^ref, :process, ^pid, reason} -> {:error, short(reason)}
    after
      @call_timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, "timeout after #{@call_timeout}ms"}
    end
  end

  defp short(reason) do
    text =
      if is_exception(reason),
        do: Exception.message(reason),
        else: inspect(reason, limit: 8, printable_limit: 200)

    String.slice(text, 0, 300)
  end
end
