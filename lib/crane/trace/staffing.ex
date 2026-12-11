# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Staffing do
  @moduledoc """
  Handles traces that no actor has taken up after every tier has been tried. For such a trace
  it emits a trace_orphaned event with the stimulus, the tiers tried, and the attempts made.
  The mode decides what follows: off does nothing, enact also opens a board item for a human
  decision and a docket note for the auditor, and any other mode emits the event only. It
  keeps a per-trace reservation in a public ETS table so the same trace is not staffed again
  within a seven-day window. Failures in emission, board, or docket calls are recorded and
  returned as errors rather than raised.
  - reserve/2 claims a trace for staffing once per window and returns false if it is already
    claimed.
  - note/2 records an externally supplied time against a trace's reservation.
  - respond/2 emits the orphan event and, in enact mode, creates the board item and docket
    note.
  - item_attrs/3 builds the attributes of the board item for human review.
  - reason/0 returns the fixed reason string used in emitted events.
  """

  alias Crane.Trace

  @table :crane_trace_staffing
  @window_s 7 * 86_400
  @reason "no_holder_at_any_tier"
  @title_text_max 80

  def reason, do: @reason

  def ensure_table do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set])
    :ok
  rescue
    ArgumentError -> :ok
  end

  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  @spec reserve(String.t(), DateTime.t()) :: boolean()
  def reserve(trace_id, now \\ DateTime.utc_now()) do
    ensure_table()
    now_s = DateTime.to_unix(now)

    case :ets.lookup(@table, trace_id) do
      [{_, at}] when now_s - at < @window_s ->
        false

      _ ->
        :ets.insert(@table, {trace_id, now_s})
        true
    end
  rescue
    _ -> false
  end

  def note(trace_id, at) when is_binary(trace_id) do
    ensure_table()

    at_s =
      case at && DateTime.from_iso8601(at) do
        {:ok, dt, _} -> DateTime.to_unix(dt)
        _ -> System.system_time(:second)
      end

    :ets.insert(@table, {trace_id, at_s})
    :ok
  rescue
    _ -> :ok
  end

  @spec respond(Trace.t(), keyword()) :: :off | {:ok, map()} | {:error, term()}
  def respond(trace, opts \\ []) do
    mode = Keyword.get(opts, :mode, Crane.Evolution.mode())
    now = Keyword.get(opts, :now, DateTime.utc_now())

    if mode == :off do
      :off
    else
      offer = Keyword.get(opts, :offer) || %{}
      emit = Keyword.get(opts, :emit, &default_emit/2)

      emit.("trace_orphaned", %{
        trace_id: trace.id,
        kind: trace.kind,
        key: trace.key,
        reason: @reason,
        s: offer[:s] || Trace.stimulus(trace, now),
        origin: Trace.origin(trace),
        tiers_tried: tiers_tried(offer),
        tiers_empty: offer[:tiers_empty] || [],
        marks: marks(trace),
        mode: to_string(mode),
        at: DateTime.to_iso8601(now)
      })

      if mode == :enact do
        board =
          safe(
            fn ->
              Keyword.get(opts, :board_fn, &Crane.AddressBoard.create/1).(
                item_attrs(trace, offer, now)
              )
            end,
            "board"
          )

        docket =
          safe(
            fn ->
              Keyword.get(opts, :docket_fn, &Crane.Auditor.Docket.note/1).(%{
                orchestrator_escalation: true,
                principal: "orchestrator:engine",
                action: "trace_orphaned",
                trace_id: trace.id,
                kind: trace.kind,
                key: trace.key
              })
            end,
            "docket"
          )

        {:ok, %{mode: mode, board: board, docket: docket}}
      else
        {:ok, %{mode: mode, board: nil, docket: nil}}
      end
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_staffing.respond", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_staffing.respond", {:exit, reason})
      {:error, :failed}
  end

  @spec item_attrs(Trace.t(), map(), DateTime.t()) :: map()
  def item_attrs(trace, offer \\ %{}, now \\ DateTime.utc_now()) do
    need = trace.text || trace.key

    tried =
      case marks(trace) do
        [] -> "nobody (no actor was eligible at any tier)"
        ms -> Enum.map_join(ms, "; ", &"#{&1.actor}: #{&1.outcome}")
      end

    empty = offer[:tiers_empty] || []

    %{
      "title" => "No crane actor takes this need: #{trace.kind} \"#{short(need)}\"",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "trace-orphan:" <> trace.id,
      "context" =>
        "Trace #{trace.id} (kind #{trace.kind}, key #{trace.key}) has been open " <>
          "#{Float.round(Trace.open_hours(trace, now) * 1.0, 1)} h and its stimulus passed the last tier " <>
          "(8δ) with no holder. The need: #{need}. Who tried: #{tried}." <>
          if(empty == [],
            do: "",
            else: " Tiers with no candidate: #{Enum.join(Enum.map(empty, &to_string/1), ", ")}."
          ),
      "next_step" =>
        "A human can decide one of: which actor should own this kind of need (address an item to it), " <>
          "whether a new specialist should be staffed for it, or that it is not wanted (close the trace).",
      "tags" => ["crane", "trace-orphan", trace.kind]
    }
  end

  defp tiers_tried(offer) do
    ((offer[:candidates] || []) ++ (offer[:excluded] || []))
    |> Enum.map(&to_string(&1[:tier]))
    |> Enum.uniq()
  end

  defp marks(trace) do
    Enum.map(trace.attempted || [], fn m ->
      %{actor: m[:actor] || m["actor"], outcome: m[:outcome] || m["outcome"]}
    end)
  end

  defp short(text) when is_binary(text) do
    if String.length(text) > @title_text_max,
      do: String.slice(text, 0, @title_text_max) <> "…",
      else: text
  end

  defp short(other), do: short(to_string(other))

  defp safe(fun, what) do
    fun.()
  rescue
    e ->
      Crane.FailSoft.record("trace_staffing.#{what}", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_staffing.#{what}", {:exit, reason})
      {:error, :failed}
  end

  defp default_emit(type, payload),
    do: Crane.EventLog.append(Trace.stream(), type, Crane.JsonSafe.sanitize(payload))
end
