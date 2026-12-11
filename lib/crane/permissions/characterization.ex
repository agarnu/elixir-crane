# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.Characterization do
  @moduledoc """
  Finds channel name literals in source text and tracks those that the permission channel
  policy does not characterize. Each sighting is counted per channel in an ETS table and
  appended to the permissions characterization event stream, with the site, tool, principal,
  and job when available. The module can rebuild the table from recent events and produce an
  audit report that combines sightings with the policy's vocabulary and internal channels.
  Recording failures are logged or reported and do not propagate.

  - scan/1 returns each channel literal found in a string with its line number.
  - uncharacterized_in/1 and uncharacterized_in_files/1 keep only literals the policy does not
    characterize.
  - sighting/2 records one uncharacterized channel.
  - sightings/0 and audit/0 read the recorded sightings.
  - rehydrate/1 reloads sightings from the most recent events.
  """

  require Logger

  alias Crane.EventLog
  alias Crane.Permissions.ChannelPolicy

  @stream "permissions:characterization"
  @table :crane_characterization_sightings

  def stream, do: @stream

  def table, do: @table

  @literal_patterns [
    ~r/"channel"\s*=>\s*"([^"]+)"/,
    ~r/\bchannel:\s*"([^"]+)"/,
    ~r/@\w*channel\s+"([^"]+)"/,
    ~r/Audit\.log\(\s*"([^"]+)"/
  ]

  @spec scan(String.t()) :: [{String.t(), pos_integer()}]
  def scan(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, n} ->
      @literal_patterns
      |> Enum.flat_map(&Regex.scan(&1, line, capture: :all_but_first))
      |> List.flatten()
      |> Enum.map(&{&1, n})
    end)
  end

  @spec uncharacterized_in(String.t()) :: [{String.t(), pos_integer()}]
  def uncharacterized_in(text) when is_binary(text) do
    text
    |> scan()
    |> Enum.reject(fn {literal, _} -> ChannelPolicy.characterized_literal?(literal) end)
  end

  @spec uncharacterized_in_files([Path.t()]) :: [{Path.t(), String.t(), pos_integer()}]
  def uncharacterized_in_files(paths) when is_list(paths) do
    Enum.flat_map(paths, fn path ->
      case File.read(path) do
        {:ok, text} -> Enum.map(uncharacterized_in(text), fn {lit, n} -> {path, lit, n} end)
        _ -> []
      end
    end)
  end

  @spec sighting(term(), map()) :: :ok
  def sighting(channel, ctx \\ %{}) when is_map(ctx) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    key = normalize_channel(channel)
    record_in_table(key, ctx, now)

    EventLog.append(@stream, "channel_uncharacterized", %{
      channel: key,
      site: Map.get(ctx, :site),
      tool: Map.get(ctx, :tool),
      principal: Map.get(ctx, :principal),
      job: Map.get(ctx, :job),
      at: now
    })

    :ok
  rescue
    e ->
      Logger.warning(
        "[characterization] failed to record sighting of #{inspect(channel)}: #{inspect(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[characterization] failed to record sighting of #{inspect(channel)}: #{inspect(reason)}"
      )

      :ok
  end

  @spec sightings() :: [map()]
  def sightings do
    @table
    |> :ets.tab2list()
    |> Enum.map(fn {_key, entry} -> entry end)
    |> Enum.sort_by(& &1.last_seen, :desc)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("characterization.sightings", e)
      []
  end

  @spec clear_sightings() :: :ok
  def clear_sightings do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec audit() :: %{uncharacterized_channels: [map()], vocabulary: map(), internal: [term()]}
  def audit do
    %{
      uncharacterized_channels: sightings(),
      vocabulary: ChannelPolicy.vocabulary(),
      internal: ChannelPolicy.internal_channels()
    }
  end

  @spec source_id(String.t()) :: String.t()
  def source_id(channel) when is_binary(channel), do: "characterization:channel:#{channel}"

  @spec rehydrate(pos_integer()) :: non_neg_integer()
  def rehydrate(limit \\ 500) do
    @stream
    |> EventLog.recent(limit)
    |> Enum.filter(
      &(to_string(Map.get(&1, :type) || Map.get(&1, "type")) == "channel_uncharacterized")
    )
    |> Enum.map(fn ev ->
      payload = Map.get(ev, :payload) || Map.get(ev, "payload") || %{}
      get = fn k -> Map.get(payload, k) || Map.get(payload, to_string(k)) end

      record_in_table(
        normalize_channel(get.(:channel)),
        %{site: get.(:site), tool: get.(:tool), principal: get.(:principal), job: get.(:job)},
        get.(:at) || DateTime.utc_now() |> DateTime.to_iso8601()
      )
    end)
    |> length()
  rescue
    e ->
      Crane.FailSoft.record("characterization.rehydrate", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("characterization.rehydrate", {:exit, reason})
      0
  end

  defp normalize_channel(nil), do: "<nil>"
  defp normalize_channel(ch) when is_binary(ch), do: ch
  defp normalize_channel(other), do: inspect(other)

  defp record_in_table(key, ctx, now) do
    entry =
      case :ets.lookup(@table, key) do
        [{^key, existing}] ->
          %{
            existing
            | count: existing.count + 1,
              last_seen: max(existing.last_seen, now),
              first_seen: min(existing.first_seen, now),
              sites: add(existing.sites, Map.get(ctx, :site)),
              tools: add(existing.tools, Map.get(ctx, :tool)),
              principals: add(existing.principals, Map.get(ctx, :principal))
          }

        [] ->
          %{
            channel: key,
            count: 1,
            first_seen: now,
            last_seen: now,
            sites: add([], Map.get(ctx, :site)),
            tools: add([], Map.get(ctx, :tool)),
            principals: add([], Map.get(ctx, :principal))
          }
      end

    :ets.insert(@table, {key, entry})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp add(list, nil), do: list

  defp add(list, v) do
    s = to_string(v)
    if s in list, do: list, else: Enum.take(list ++ [s], 20)
  end
end
