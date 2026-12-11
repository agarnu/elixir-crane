# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.CharacterizationSweep do
  @moduledoc """
  Runs a periodic sweep over the record of callers refused for having an uncharacterized
  channel, meaning a channel that is neither an internal identity nor a characterized channel
  profile. For each such channel without an open review item, the sweep creates a pending item
  on the address board and appends a summary event to the characterization event stream. The
  sweep runs on a timer and can also be triggered on demand, and a failed sweep is logged
  without stopping the process.
  - run_now/1 runs a sweep immediately and returns the channels for which new review items
    were raised.
  - last_run_at/1 returns the time of the most recent sweep, or nil if none has run.
  - build_item_attrs/1 builds the review item attributes for one uncharacterized channel.
  - The :characterization_sweep_interval_hours config key sets the interval in hours (default
    6), and the :interval_hours start option overrides it.
  """

  use GenServer
  require Logger

  alias Crane.{AddressBoard, EventLog}
  alias Crane.Permissions.Characterization

  @default_interval_hours 6

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec run_now(GenServer.server()) :: {:ok, [String.t()]}
  def run_now(server \\ __MODULE__), do: GenServer.call(server, :run)

  def last_run_at(server \\ __MODULE__), do: GenServer.call(server, :last_run_at)

  @spec build_item_attrs(map()) :: map()
  def build_item_attrs(%{channel: channel} = entry) do
    %{
      "title" => "Uncharacterized caller identity: #{channel}",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => Characterization.source_id(channel),
      "context" =>
        "Jobs arrived with channel #{inspect(channel)}, which is neither an internal identity " <>
          "nor a characterized channel profile, so they were refused with zero trust. " <>
          "#{entry.count} sighting(s) between #{entry.first_seen} and #{entry.last_seen}; " <>
          "seen at #{inspect(entry.sites)}; tools attempted: #{inspect(entry.tools)}; " <>
          "principals: #{inspect(entry.principals)}. Full history on the " <>
          "#{Characterization.stream()} event stream.",
      "next_step" =>
        "Decide what this caller is. Either characterize it in Crane.Permissions.ChannelPolicy " <>
          "(add a profile with a ceiling and a mandates flag, or — only for crane's own trusted " <>
          "core — add it to the internal set), or leave it denied. Nothing changes until you do.",
      "tags" => ["crane", "permissions", "characterization", "zero-trust"]
    }
  end

  @impl true
  def init(opts) do
    table = Characterization.table()

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    end

    rehydrated = Characterization.rehydrate()

    interval_hours =
      Keyword.get(
        opts,
        :interval_hours,
        Application.get_env(
          :crane,
          :characterization_sweep_interval_hours,
          @default_interval_hours
        )
      )

    state = %{last_run_at: nil, interval_ms: round(interval_hours * 3_600_000)}
    schedule(state)

    Logger.info(
      "[characterization] sweep started (every #{interval_hours}h, #{rehydrated} sighting(s) rehydrated)"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_raised, state} = do_sweep(state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:run, _from, state) do
    {raised, state} = do_sweep(state)
    {:reply, {:ok, raised}, state}
  end

  def handle_call(:last_run_at, _from, state), do: {:reply, state.last_run_at, state}

  defp do_sweep(state) do
    findings = Characterization.sightings()

    pending =
      AddressBoard.all_pending()
      |> Enum.map(&Map.get(&1, "source_id"))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    raised =
      findings
      |> Enum.reject(&MapSet.member?(pending, Characterization.source_id(&1.channel)))
      |> Enum.flat_map(fn entry ->
        case AddressBoard.create(build_item_attrs(entry)) do
          {:ok, _item} ->
            [entry.channel]

          {:error, why} ->
            Logger.warning(
              "[characterization] board create failed for #{inspect(entry.channel)}: #{inspect(why)}"
            )

            []
        end
      end)

    EventLog.append(Characterization.stream(), "characterization_sweep", %{
      finding_count: length(findings),
      channels: Enum.map(findings, & &1.channel),
      raised: raised
    })

    if raised != [] do
      Logger.warning(
        "[characterization] raised review items for uncharacterized channels: #{inspect(raised)}"
      )
    end

    {raised, %{state | last_run_at: DateTime.utc_now()}}
  rescue
    e ->
      Logger.warning("[characterization] sweep failed: #{inspect(e)}")
      {[], %{state | last_run_at: DateTime.utc_now()}}
  catch
    :exit, reason ->
      Logger.warning("[characterization] sweep failed: #{inspect(reason)}")
      {[], %{state | last_run_at: DateTime.utc_now()}}
  end

  defp schedule(%{interval_ms: ms}), do: Process.send_after(self(), :sweep, ms)
end
