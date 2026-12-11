# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Deliveries do
  @moduledoc """
  Records files that crane delivered to a recipient. Each delivery is appended as one event to
  the event log stream channel:deliveries after the send has succeeded. The module normalizes
  each record (destination, derived recipient, file basename, caption cut to 120 characters)
  and reads back the newest 400 for summaries. Those summaries group deliveries by UTC day and
  produce both a status map and a text block, and they state what part of the record they
  cover. Declined or failed sends are not recorded here, and a job's outbound media entry is
  its intent rather than a delivery.

  - record/1 appends a delivery event; failures are logged and do not raise
  - recent/1 reads and normalizes stored deliveries
  - status/0 and status/1 return per-day counts, times, destinations and file names
  - block/1 renders the delivery summary as plain text
  - payload/1 builds the stored map from send attributes
  """

  alias Crane.EventLog
  require Logger

  use Crane.Introspectable,
    name: "deliveries",
    summary:
      "files crane delivered to a person (what was sent to whom, when): per UTC day count, times, " <>
        "destination, file names, message ids; today's items in full",
    via: :status

  @stream "channel:deliveries"
  @event_type "media_delivered"
  @recent_limit 400
  @ids_shown 12
  @caption_chars 120
  @status_items 20

  @spec stream() :: String.t()
  def stream, do: @stream

  @spec event_type() :: String.t()
  def event_type, do: @event_type

  @spec record(map()) :: :ok
  def record(attrs) when is_map(attrs) do
    EventLog.append(@stream, @event_type, payload(attrs))
  rescue
    e ->
      Logger.warning("[deliveries] record failed (non-fatal): #{Exception.message(e)}")
      :ok
  end

  @spec payload(map()) :: map()
  def payload(attrs) do
    dest = to_string(attrs[:destination] || "unknown")
    path = attrs[:path]

    %{
      job_id: attrs[:job_id],
      destination: dest,
      to: attrs[:to] || derive_to(dest, attrs[:origin_channel], attrs[:conversation_id]),
      origin_channel: attrs[:origin_channel],
      conversation_id: attrs[:conversation_id],
      message_id: attrs[:message_id],
      path: path,
      basename: if(is_binary(path), do: Path.basename(path), else: nil),
      caption: cut_caption(attrs[:caption]),
      source: attrs[:source] || "send_media"
    }
  end

  defp derive_to("conversation", channel, conv) when is_binary(channel) and not is_nil(conv),
    do: "#{channel}:#{conv}"

  defp derive_to("conversation", _channel, _conv), do: "conversation"
  defp derive_to("standing", _channel, _conv), do: "telegram:standing"
  defp derive_to(other, _channel, _conv), do: other

  defp cut_caption(nil), do: nil

  defp cut_caption(caption) when is_binary(caption) do
    one_line = caption |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(one_line) > @caption_chars,
      do: String.slice(one_line, 0, @caption_chars) <> "…",
      else: one_line
  end

  defp cut_caption(other), do: other |> to_string() |> cut_caption()

  @spec recent(pos_integer()) :: {:ok, [map()], atom()} | {:error, term()}
  def recent(limit \\ @recent_limit) do
    case EventLog.fetch(@stream, limit) do
      {:ok, events, %{status: status}} -> {:ok, Enum.map(events, &normalize/1), status}
      {:error, _} = err -> err
    end
  end

  @doc false
  def normalize(%{payload: payload} = e) do
    at = e[:at] || e["at"]

    %{
      at: at,
      job_id: get(payload, :job_id),
      destination: get(payload, :destination),
      to: get(payload, :to),
      origin_channel: get(payload, :origin_channel),
      conversation_id: get(payload, :conversation_id),
      message_id: get(payload, :message_id),
      path: get(payload, :path),
      basename: get(payload, :basename),
      caption: get(payload, :caption),
      source: get(payload, :source)
    }
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_, _), do: nil

  @spec status() :: map()
  def status, do: status(DateTime.utc_now())

  @doc false
  def status(%DateTime{} = now) do
    case recent() do
      {:ok, events, stream_status} ->
        summary(events, now, stream_status)

      {:error, reason} ->
        %{
          available: false,
          note:
            "the delivery record could not be read: #{inspect(reason) |> String.slice(0, 120)}; nothing is known either way"
        }
    end
  end

  @spec summary([map()], DateTime.t(), atom()) :: map()
  def summary(events, %DateTime{} = now, stream_status \\ :stream_has_events) do
    today = DateTime.to_date(now)
    by_day = group_by_day(events)
    todays = Map.get(by_day, today, [])

    %{
      available: true,
      record: coverage_words(events, stream_status),
      today: %{
        date: Date.to_iso8601(today),
        count: length(todays),
        items:
          todays
          |> Enum.sort_by(& &1.at, {:asc, DateTime})
          |> Enum.take(@status_items)
          |> Enum.map(&item/1),
        items_not_shown: max(length(todays) - @status_items, 0)
      },
      last_7_days:
        for d <- 0..6, day = Date.add(today, -d), items = Map.get(by_day, day, []), items != [] do
          %{date: Date.to_iso8601(day), count: length(items), to: destinations(items)}
        end,
      most_recent: events |> List.first() |> then(&if(&1, do: item(&1), else: nil)),
      note:
        "each item is one file that actually reached its recipient (recorded after the send succeeded). " <>
          "Declined or failed sends are not here; a job's own outbound_media row is its intent, not a delivery."
    }
  end

  defp item(e) do
    %{
      at: iso(e.at),
      to: e.to,
      id: e.basename,
      job_id: e.job_id,
      message_id: e.message_id,
      caption: e.caption
    }
  end

  @spec block(keyword()) :: String.t()
  def block(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case recent() do
      {:ok, events, stream_status} -> block_text(events, now, stream_status, opts)
      {:error, _} -> unavailable_line()
    end
  rescue
    _ -> unavailable_line()
  end

  defp unavailable_line,
    do:
      "Delivery record: unavailable in this exchange (the store could not be read) — nothing is known " <>
        "either way about what was sent; do not say nothing was sent."

  @doc false
  def block_text(events, %DateTime{} = now, stream_status \\ :stream_has_events, opts \\ []) do
    today = DateTime.to_date(now)
    by_day = group_by_day(events)
    mine = Keyword.get(opts, :conversation)

    day_line = fn label, day ->
      items = Map.get(by_day, day, [])

      case items do
        [] ->
          "  #{label} #{Date.to_iso8601(day)} (UTC): 0 files recorded"

        _ ->
          sorted = Enum.sort_by(items, & &1.at, {:asc, DateTime})
          first = List.first(sorted)
          last = List.last(sorted)
          ids = Enum.map(sorted, &(&1.basename || "?"))
          shown = Enum.take(ids, @ids_shown)

          more =
            if length(ids) > @ids_shown,
              do: " (+#{length(ids) - @ids_shown} more, not listed)",
              else: ""

          jobs = sorted |> Enum.map(& &1.job_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

          "  #{label} #{Date.to_iso8601(day)} (UTC): #{length(items)} file(s), #{hm(first.at)}–#{hm(last.at)}Z, " <>
            "to #{destinations_words(items, mine)} — #{Enum.join(shown, ", ")}#{more}" <>
            if(jobs != [], do: " (sent by job #{Enum.join(Enum.take(jobs, 3), ", ")})", else: "")
      end
    end

    week =
      for d <- 0..6,
          day = Date.add(today, -d),
          items = Map.get(by_day, day, []),
          items != [],
          reduce: 0 do
        acc -> acc + length(items)
      end

    most_recent =
      case List.first(events) do
        nil -> "none recorded"
        e -> "#{iso(e.at)} (#{e.basename}, to #{e.to})"
      end

    Enum.join(
      [
        "Deliveries recorded (files crane actually sent to a person; one line per UTC day; a file is " <>
          "counted only after its send succeeded):",
        day_line.("today", today),
        day_line.("yesterday", Date.add(today, -1)),
        "  last 7 days: #{week} file(s); most recent: #{most_recent}",
        "Record coverage: #{coverage_words(events, stream_status)} Declined or failed sends are not " <>
          "deliveries and are not counted here. For a delivery's caption and message id: introspect " <>
          "subject=deliveries."
      ],
      "\n"
    )
  end

  defp coverage_words([], :empty_stream),
    do:
      "the delivery record is EMPTY — no delivery has been recorded since the record began (this build); " <>
        "deliveries before it began are NOT in it and are not known here."

  defp coverage_words([], _),
    do: "no delivery is recorded; deliveries before the record began are not known here."

  defp coverage_words(events, _) do
    oldest = List.last(events)

    cut =
      if length(events) >= @recent_limit,
        do: " (the newest #{@recent_limit} are read; older ones exist and are not summarised)",
        else: ""

    "deliveries since #{iso(oldest.at)}#{cut}; nothing before that is in this record."
  end

  defp group_by_day(events) do
    events
    |> Enum.filter(&match?(%DateTime{}, &1.at))
    |> Enum.group_by(&DateTime.to_date(&1.at))
  end

  defp destinations(items) do
    items |> Enum.map(& &1.to) |> Enum.reject(&is_nil/1) |> Enum.frequencies()
  end

  defp destinations_words(items, mine) do
    items
    |> destinations()
    |> Enum.map(fn {to, n} -> "#{to_words(to, mine)} (#{n})" end)
    |> Enum.join(", ")
  end

  defp to_words("telegram:standing", _mine),
    do: "the standing Telegram destination (the operator's chat)"

  defp to_words(to, {channel, conv}) when is_binary(to) do
    if to == "#{channel}:#{conv}", do: "this conversation (#{to})", else: "conversation #{to}"
  end

  defp to_words(to, _mine) when is_binary(to), do: "conversation #{to}"
  defp to_words(_, _), do: "an unrecorded destination"

  defp hm(%DateTime{} = dt), do: Calendar.strftime(dt, "%H:%M")
  defp hm(_), do: "??:??"

  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp iso(other), do: inspect(other)
end
