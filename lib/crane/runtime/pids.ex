# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Runtime.Pids do
  @moduledoc """
  Reports process-count pressure for the runtime's container. It reads the current and maximum
  process counts from the cgroup pids controller, computes the percentage in use, and counts
  zombie processes by scanning process status entries. Both locations are set through
  application config keys. Readings at or above the near-limit threshold produce a
  human-readable degraded reason, and unreadable or unparseable values are returned as error
  reasons rather than raised.

  - status/1: snapshot of current, max, pct, zombies, near_limit, and reason on failure
  - zombie_count/1: counts process entries in state Z
  - degraded_reasons/1: reason strings when near the limit, otherwise an empty list
  - near_limit_pct/0: the threshold percentage
  """

  @default_dir "/sys/fs/cgroup"
  @near_limit_pct 90

  def near_limit_pct, do: @near_limit_pct

  def status(dir \\ Application.get_env(:crane, :pids_cgroup_dir, @default_dir)) do
    with {:ok, current} <- read_int(Path.join(dir, "pids.current")),
         {:ok, max} <- read_max(Path.join(dir, "pids.max")) do
      pct =
        case max do
          m when is_integer(m) and m > 0 -> Float.round(current * 100 / m, 1)
          _ -> nil
        end

      %{
        current: current,
        max: max,
        pct: pct,
        zombies: zombie_count(),
        near_limit: is_number(pct) and pct >= @near_limit_pct
      }
    else
      {:error, reason} ->
        %{current: nil, max: nil, pct: nil, zombies: nil, near_limit: false, reason: reason}
    end
  end

  def degraded_reasons(%{near_limit: true, current: c, max: m, zombies: z}) do
    [
      "pids_near_limit (#{c}/#{m}, zombies=#{z || "?"}; bin/crane rpc leaks pids without an init process)"
    ]
  end

  def degraded_reasons(_), do: []

  def zombie_count(proc \\ Application.get_env(:crane, :pids_proc_dir, "/proc")) do
    case File.ls(proc) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.match?(&1, ~r/^\d+$/))
        |> Enum.count(fn pid -> zombie?(Path.join([proc, pid, "stat"])) end)

      {:error, _} ->
        nil
    end
  end

  defp zombie?(stat_path) do
    case File.read(stat_path) do
      {:ok, line} ->
        case :binary.split(line, ") ", [:global]) |> List.last() do
          <<"Z", _::binary>> -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp read_int(path) do
    case File.read(path) do
      {:ok, s} ->
        case Integer.parse(String.trim(s)) do
          {n, ""} -> {:ok, n}
          _ -> {:error, "pids_cgroup_unparseable (#{Path.basename(path)})"}
        end

      {:error, e} ->
        {:error, "pids_cgroup_unreadable (#{Path.basename(path)}: #{e})"}
    end
  end

  defp read_max(path) do
    case File.read(path) do
      {:ok, s} ->
        case String.trim(s) do
          "max" ->
            {:ok, :unlimited}

          t ->
            case Integer.parse(t) do
              {n, ""} -> {:ok, n}
              _ -> {:error, "pids_cgroup_unparseable (pids.max)"}
            end
        end

      {:error, e} ->
        {:error, "pids_cgroup_unreadable (pids.max: #{e})"}
    end
  end
end
