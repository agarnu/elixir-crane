# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.Gauge do
  @moduledoc """
  Reads the process count and memory use of the container a watch seat runs in, and decides
  which of those readings should raise a warning. The read step combines runtime process
  status with memory figures from the cgroup filesystem, and returns an unavailable marker
  when either source cannot be read. The fire step takes a reading and a ring of recent
  readings and returns the warning messages that apply, or :blind when no usable reading
  exists. Alert thresholds come from application config, with defaults.

  - ring_size/0: number of recent readings the ring holds
  - pids_pct/0, rise_pct/0, zombies/0: alert thresholds read from application env
  - read/0: current process and memory reading, or an unavailable reason
  - fire/2: warning messages for a reading and ring, or :blind
  """

  @ring 15
  @default_pids_pct 50
  @default_rise_pct 15
  @default_zombies 50
  @cgroup "/sys/fs/cgroup"

  def ring_size, do: @ring
  def pids_pct, do: Application.get_env(:crane, :orchestrator_watch_pids_pct, @default_pids_pct)

  def rise_pct,
    do: Application.get_env(:crane, :orchestrator_watch_pids_rise_pct, @default_rise_pct)

  def zombies, do: Application.get_env(:crane, :orchestrator_watch_zombies, @default_zombies)

  @spec read() :: map()
  def read do
    case Crane.Runtime.Pids.status() do
      %{current: cur, max: max, pct: pct, zombies: z} when is_integer(cur) ->
        Map.merge(%{pids: cur, pids_max: max, pids_pct: pct, zombies: z}, memory())

      %{reason: reason} ->
        %{unavailable: inspect(reason)}

      other ->
        %{unavailable: inspect(other)}
    end
  rescue
    e -> %{unavailable: Exception.message(e)}
  end

  defp memory do
    dir = Application.get_env(:crane, :pids_cgroup_dir, @cgroup)

    with {:ok, cur} <- int(Path.join(dir, "memory.current")) do
      case int(Path.join(dir, "memory.max")) do
        {:ok, max} when max > 0 ->
          %{
            mem_mb: div(cur, 1_048_576),
            mem_max_mb: div(max, 1_048_576),
            mem_pct: Float.round(cur * 100 / max, 1)
          }

        _ ->
          %{mem_mb: div(cur, 1_048_576), mem_max_mb: nil, mem_pct: nil}
      end
    else
      _ -> %{mem_mb: nil, mem_max_mb: nil, mem_pct: nil}
    end
  end

  defp int(path) do
    with {:ok, body} <- File.read(path),
         {n, _} <- Integer.parse(String.trim(body)) do
      {:ok, n}
    else
      _ -> :error
    end
  end

  @spec fire([map()], map()) :: [String.t()] | :blind
  def fire(_ring, %{unavailable: _}), do: :blind

  def fire(ring, %{pids: cur} = r) do
    max = if is_integer(r[:pids_max]) and r[:pids_max] > 0, do: r[:pids_max], else: nil
    pct = r[:pids_pct]

    level =
      if is_number(pct) and pct >= pids_pct(),
        do: [
          "the process count is at #{pct} per cent of the container's limit (#{cur} of #{max})"
        ],
        else: []

    lowest =
      ring
      |> Enum.flat_map(fn x -> if is_integer(x[:pids]), do: [x.pids], else: [] end)
      |> Enum.min(fn -> nil end)

    rise =
      if max && lowest && (cur - lowest) * 100 / max >= rise_pct(),
        do: [
          "the process count rose from #{lowest} to #{cur} inside the last #{length(ring)} minutes " <>
            "(#{Float.round((cur - lowest) * 100 / max, 1)} points of the limit of #{max})"
        ],
        else: []

    defunct =
      if is_integer(r[:zombies]) and r[:zombies] >= zombies(),
        do: [
          "#{r.zombies} processes are defunct and not reaped; each one counts against the limit"
        ],
        else: []

    level ++ rise ++ defunct
  end

  def fire(_ring, _reading), do: :blind
end
