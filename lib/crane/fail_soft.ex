# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.FailSoft do
  @moduledoc """
  Tracks fail-soft defaults: places where a failed read, call, or exit was replaced by a
  fallback value such as an empty list or zero. read/3 runs a function and returns the given
  default on raise, exit, or throw, and records the event. Each tag's count, last time, and a
  short description of the reason are kept in a named public ETS table owned by this
  GenServer. Warnings are logged at most once per minute per tag, and tick/1 appends a
  snapshot of the counts to the improvement event log.
  - read/3 runs a function and returns a default when it fails
  - record/3 counts a failure under a tag and logs it at most once a minute
  - counts/0 and summary/0 report failures by tag since boot
  - degraded_reasons/1 lists tags that fired within the last hour
  - tick/1 appends the current summary to the improvement:fail_soft stream
  """

  use GenServer
  require Logger

  use Crane.Introspectable,
    name: "fail_soft",
    summary:
      "fail-soft defaults that fired since boot, by call site: a [] or 0 somewhere that was really a failed read",
    via: :summary

  @table :crane_fail_soft
  @log_every_ms 60_000
  @recent_ms 3_600_000
  @describe_max 240

  @type kind :: :timeout | :down | :error

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    table =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    {:ok, table}
  end

  @spec read(String.t(), term(), (-> term())) :: term()
  def read(tag, default, fun) when is_binary(tag) and is_function(fun, 0) do
    fun.()
  rescue
    e ->
      record(tag, e)
      default
  catch
    :exit, reason ->
      record(tag, {:exit, reason})
      default

    :throw, value ->
      record(tag, {:throw, value})
      default
  end

  @spec record(String.t(), term(), integer()) :: :ok
  def record(tag, reason, now_ms \\ System.system_time(:millisecond)) when is_binary(tag) do
    desc = describe(reason)

    try do
      count = :ets.update_counter(@table, tag, {2, 1}, {tag, 0, 0, "", 0})
      :ets.update_element(@table, tag, [{3, now_ms}, {4, desc}])

      case :ets.lookup(@table, tag) do
        [{^tag, _, _, _, logged_ms}] when now_ms - logged_ms >= @log_every_ms ->
          :ets.update_element(@table, tag, {5, now_ms})
          log(tag, desc, count)

        _ ->
          :ok
      end
    rescue
      ArgumentError -> log(tag, desc, nil)
    end

    :ok
  end

  defp log(tag, desc, count) do
    suffix = if count, do: " — #{count} since boot", else: ""
    Logger.warning("[fail_soft] #{tag}: default returned instead of a result (#{desc})#{suffix}")
  end

  @spec counts() :: %{
          String.t() => %{count: pos_integer(), last_at: String.t(), last_reason: String.t()}
        }
  def counts do
    @table
    |> :ets.tab2list()
    |> Map.new(fn {tag, count, last_ms, desc, _} ->
      {tag, %{count: count, last_at: iso(last_ms), last_reason: desc}}
    end)
  rescue
    ArgumentError -> %{}
  end

  @spec summary() :: map()
  def summary do
    by_tag = counts()

    %{
      total: by_tag |> Map.values() |> Enum.map(& &1.count) |> Enum.sum(),
      tags: map_size(by_tag),
      by_tag: by_tag
    }
  end

  @spec degraded_reasons(integer()) :: [String.t()]
  def degraded_reasons(now_ms \\ System.system_time(:millisecond)) do
    @table
    |> :ets.tab2list()
    |> Enum.filter(fn {_tag, _count, last_ms, _desc, _} -> now_ms - last_ms < @recent_ms end)
    |> Enum.sort_by(fn {tag, _, _, _, _} -> tag end)
    |> Enum.map(fn {tag, count, last_ms, desc, _} ->
      "fail_soft: #{tag} ×#{count} since boot (last #{iso(last_ms)}: #{desc})"
    end)
  rescue
    ArgumentError -> []
  end

  @doc false
  def reset,
    do:
      (try do
         :ets.delete_all_objects(@table)
       rescue
         ArgumentError -> true
       end)

  @stream "improvement:fail_soft"
  @event "fail_soft_snapshot"

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
    %{total: total, tags: tags, by_tag: by_tag} = summary()
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    if tags > 0 do
      append.(@stream, @event, %{
        total: total,
        tags: tags,
        by_tag: by_tag,
        uptime_s: div(uptime_ms, 1000),
        at: DateTime.utc_now() |> DateTime.to_iso8601()
      })
    end

    %{examined: tags, fired: total}
  end

  @spec describe(term()) :: String.t()
  def describe({:exit, {:timeout, {GenServer, :call, [server, _req, timeout]}}}),
    do: "timeout after #{timeout} ms calling #{name_of(server)}"

  def describe({:exit, {:timeout, {GenServer, :call, [server, _req]}}}),
    do: "timeout calling #{name_of(server)}"

  def describe({:exit, {:noproc, {GenServer, :call, [server | _]}}}),
    do: "#{name_of(server)} is not running"

  def describe({:exit, {{reason, _}, {GenServer, :call, [server | _]}}}) when is_atom(reason),
    do: "#{name_of(server)} exited (#{reason}) during the call"

  def describe({:exit, {reason, {GenServer, :call, [server | _]}}}),
    do: clip("#{name_of(server)} exited during the call: #{insp(reason)}")

  def describe({:exit, reason}), do: clip("exit: " <> insp(reason))
  def describe({:throw, value}), do: clip("throw: " <> insp(value))

  def describe({:read_failed, path, reason}), do: clip("could not read #{path}: #{insp(reason)}")

  def describe({:undecodable_lines, n, file}),
    do: "#{n} undecodable line#{if n == 1, do: "", else: "s"} dropped from #{file}"

  def describe(%{__struct__: mod} = e) when is_exception(e),
    do: clip("#{inspect(mod)}: #{Exception.message(e)}")

  def describe(other), do: clip(insp(other))
  defp insp(term), do: inspect(term, limit: 24, printable_limit: @describe_max)

  @spec kind(term()) :: kind()
  def kind({:exit, {:timeout, _}}), do: :timeout
  def kind({:exit, {:noproc, _}}), do: :down
  def kind(_), do: :error

  defp name_of(name) when is_atom(name), do: inspect(name)
  defp name_of({:global, name}), do: inspect(name)
  defp name_of({:via, _, name}), do: inspect(name)
  defp name_of(pid) when is_pid(pid), do: inspect(pid)
  defp name_of(other), do: inspect(other)

  defp clip(text) when byte_size(text) <= @describe_max, do: text

  defp clip(text) do
    kept = String.slice(text, 0, @describe_max)
    "#{kept} [… #{String.length(text) - String.length(kept)} more chars]"
  end

  defp iso(ms) when is_integer(ms) and ms > 0,
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp iso(_), do: nil
end
