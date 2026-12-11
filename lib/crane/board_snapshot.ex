# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.BoardSnapshot do
  @moduledoc """
  Renders a plain-text listing of blackboard work items from the address board, fitted to a
  character budget. Items named by id in a question are shown first in full, then open items
  follow, most recently updated first. Newer items show all fields while older ones get
  one-line index entries, and anything that does not fit is cut from the oldest end with an
  explicit note. Finished items are only counted, not listed.
  - live/1 renders the current board contents.
  - render/2 builds the listing; it requires :budget and accepts :question, :title, :fields,
    :drift and :after_header.
  - names_item?/2 and names_other_record?/1 detect board ids and job or pipe record ids in
    text.
  """
  @fit_steps [40, 30, 20, 12, 6, 3, 0]
  @index_title_clip 60
  @label_clip 80
  @detail_clip 200
  @max_named 8

  @default_fields ~w(context next_step blocked_by)

  @slice_marker "\n  [the runtime cut this block here to fit: what follows is NOT shown, which does not mean it is absent]"

  def fit_steps, do: @fit_steps

  @spec live(keyword()) :: String.t()
  def live(opts \\ []), do: render(Crane.AddressBoard.all(), opts)

  @spec render([map()], keyword()) :: String.t()
  def render(items, opts) do
    budget = Keyword.fetch!(opts, :budget)
    items = Enum.filter(items, &is_map/1)
    {terminal, open} = Enum.split_with(items, &Crane.AddressBoard.terminal_status?(&1["status"]))
    named = named_items(items, Keyword.get(opts, :question))
    named_ids = MapSet.new(named, & &1["id"])
    ordered = open |> Enum.reject(&MapSet.member?(named_ids, &1["id"])) |> sort_recent()

    ctx = %{
      opts: opts,
      all: items,
      open: open,
      terminal: terminal,
      named: named,
      ordered: ordered
    }

    attempts =
      for full <- @fit_steps do
        {full, @index_title_clip}
      end ++ [{0, 0}]

    Enum.find_value(attempts, fn {full, clip} ->
      text = compose(ctx, full, clip, length(ordered))
      if String.length(text) <= budget, do: text
    end) || cut_to_fit(ctx, budget)
  end

  def sort_recent(items) do
    items
    |> Enum.sort_by(&str(&1["id"]))
    |> Enum.sort_by(&{str(&1["updated"]), str(&1["updated_at"]), str(&1["created"])}, :desc)
  end

  defp compose(ctx, full, clip, kept) do
    {listed, _dropped} = Enum.split(ctx.ordered, kept)
    {full_items, index_items} = Enum.split(listed, full)
    cut = length(ctx.ordered) - kept

    named_lines =
      case ctx.named do
        [] ->
          []

        named ->
          ["  Items named in the question (shown in full, whatever their status):"] ++
            Enum.flat_map(named, &full_lines(&1, ctx.opts))
      end

    open_heading =
      cond do
        ctx.open == [] -> ["  (no open items on the board)"]
        ctx.ordered == [] -> []
        true -> ["  Open items, most recently updated first:"]
      end

    body =
      named_lines ++
        open_heading ++
        Enum.flat_map(full_items, &full_lines(&1, ctx.opts)) ++
        Enum.map(index_items, &index_line(&1, clip)) ++
        if(cut > 0, do: [cut_marker(cut)], else: [])

    Enum.join(
      [header(ctx, length(full_items), length(index_items), cut, clip)] ++
        Keyword.get(ctx.opts, :after_header, []) ++ body,
      "\n"
    )
  end

  defp cut_to_fit(ctx, budget) do
    fits = fn kept -> String.length(compose(ctx, 0, 0, kept)) <= budget end

    kept =
      if fits.(0) do
        bsearch(0, length(ctx.ordered), fits)
      else
        0
      end

    text = compose(ctx, 0, 0, kept)

    if String.length(text) <= budget,
      do: text,
      else: String.slice(text, 0, max(budget - String.length(@slice_marker), 0)) <> @slice_marker
  end

  defp cut_marker(cut),
    do:
      "  [the runtime cut this listing here to fit: the #{cut} least recently updated open items are " <>
        "NOT shown, which does not mean they do not exist — ask for an item by its exact id to see it]"

  defp bsearch(lo, hi, _fits) when lo >= hi, do: lo

  defp bsearch(lo, hi, fits) do
    mid = div(lo + hi + 1, 2)
    if fits.(mid), do: bsearch(mid, hi, fits), else: bsearch(lo, mid - 1, fits)
  end

  defp header(ctx, full_n, index_n, cut, clip) do
    title = Keyword.get(ctx.opts, :title, "Blackboard work items")
    open_n = length(ctx.open)

    counts =
      ctx.all
      |> Enum.frequencies_by(&(&1["status"] || "unknown"))
      |> Enum.sort()
      |> Enum.map_join(", ", fn {status, n} -> "#{status}: #{n}" end)

    named_open = Enum.count(ctx.named, &(not Crane.AddressBoard.terminal_status?(&1["status"])))

    row =
      if clip > 0,
        do: "id, status, last-updated date, title",
        else: "id, status, last-updated date"

    listing =
      cond do
        open_n == 0 ->
          "there are no open items"

        cut == 0 and index_n == 0 ->
          "all #{open_n} open items are listed below with their fields"

        cut == 0 ->
          "all #{open_n} open items are listed below — #{plural(full_n + named_open, "item")} with their fields, " <>
            "the other #{index_n} one line each (#{row})"

        true ->
          "#{open_n - cut} of #{open_n} open items are listed below; the #{cut} least recently updated " <>
            "were cut to fit and are NOT shown, so an open item missing from this list may still exist"
      end

    finished =
      if ctx.terminal == [], do: "", else: " Finished items are counted above but not listed."

    named =
      case Keyword.get(ctx.opts, :question) do
        nil ->
          ""

        _ when ctx.named == [] ->
          " No board item id appears in the question."

        _ ->
          " Every board item whose id appears in the question is shown first, whatever its status."
      end

    "#{title} (#{length(ctx.all)} total: #{open_n} open, #{length(ctx.terminal)} finished — " <>
      "#{if counts == "", do: "none", else: counts}). Listing: #{listing}.#{finished}#{named}"
  end

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp full_lines(item, opts) do
    {label_field, label} = label(item)

    label_line =
      "  - #{item["id"]} [#{item["status"]}]: " <>
        String.slice(label, 0, @label_clip) <> updated_suffix(item)

    fields = Keyword.get(opts, :fields, @default_fields)

    details =
      fields
      |> Enum.reject(&(&1 == label_field))
      |> Enum.flat_map(fn key ->
        case field_text(item[key]) do
          "" -> []
          v -> ["      #{key}: #{String.slice(v, 0, @detail_clip)}"]
        end
      end)

    drift = if Keyword.get(opts, :drift, false), do: drift_lines(item), else: []
    [label_line | details] ++ drift ++ self_graded_lines(item)
  end

  defp index_line(item, 0),
    do: "  - #{item["id"]} [#{item["status"]}]" <> updated_suffix(item) <> blocked_suffix(item)

  defp index_line(item, clip) do
    {_f, label} = label(item)

    "  - #{item["id"]} [#{item["status"]}]: " <>
      String.slice(label, 0, clip) <>
      updated_suffix(item) <>
      blocked_suffix(item)
  end

  defp blocked_suffix(item) do
    case field_text(item["blocked_by"]) do
      "" -> ""
      v -> " · blocked_by: #{String.slice(v, 0, @index_title_clip)}"
    end
  end

  defp updated_suffix(item) do
    case str(item["updated"]) do
      "" -> ""
      d -> " (updated #{String.slice(d, 0, 10)})"
    end
  end

  defp label(item) do
    Enum.find_value(~w(title next_step context), {nil, ""}, fn key ->
      v = item[key]
      if is_binary(v) and v != "", do: {key, v}
    end)
  end

  defp field_text(v) when is_binary(v), do: v
  defp field_text([_ | _] = l), do: l |> Enum.filter(&is_binary/1) |> Enum.join(", ")
  defp field_text(_), do: ""

  defp drift_lines(%{"drift_check" => %{"notes" => [_ | _] = notes} = dc}) do
    text =
      "checked #{dc["checked_at"]} against my running code (the item itself was not updated): " <>
        Enum.join(notes, "; ")

    ["      drift_check: #{String.slice(text, 0, @detail_clip)}"]
  end

  defp drift_lines(_), do: []

  defp self_graded_lines(%{"self_graded" => %{"grade" => grade} = sg}) when is_binary(grade) do
    demoted =
      if is_binary(sg["demoted_from"]),
        do: "; priority lowered from #{sg["demoted_from"]}",
        else: ""

    note = if is_binary(sg["note"]) and sg["note"] != "", do: ": #{sg["note"]}", else: ""

    text =
      "cycle graded #{String.upcase(grade)} by #{sg["by"] || "its supervisor"}#{note}#{demoted}"

    ["      self_graded: #{String.slice(text, 0, @detail_clip)}"]
  end

  defp self_graded_lines(_), do: []
  @other_record_re ~r/\b(?:job-\d+-[0-9a-f]{6}|pipe-[a-z_]+-[0-9a-f]{8})\b/i

  @spec names_other_record?(String.t()) :: boolean()
  def names_other_record?(text) when is_binary(text), do: Regex.match?(@other_record_re, text)
  def names_other_record?(_), do: false

  @spec names_item?([map()], String.t()) :: boolean()
  def names_item?(items, text) when is_list(items) and is_binary(text) do
    q = String.downcase(text)

    items
    |> Enum.filter(fn item ->
      id = item["id"]
      is_binary(id) and id != "" and String.contains?(q, String.downcase(id))
    end)
    |> named_items(text)
    |> Kernel.!=([])
  end

  def names_item?(_items, _text), do: false
  defp named_items(_items, nil), do: []

  defp named_items(items, question) when is_binary(question) do
    q = String.downcase(question)

    items
    |> Enum.filter(&(is_binary(&1["id"]) and &1["id"] != ""))
    |> Enum.flat_map(fn item ->
      id = String.downcase(item["id"])

      case Regex.run(~r/(?<![\w-])#{Regex.escape(id)}(?![\w-])/u, q, return: :index) do
        [{pos, _}] -> [{pos, item}]
        _ -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq_by(& &1["id"])
    |> Enum.take(@max_named)
  end

  defp named_items(_items, _), do: []

  defp str(v) when is_binary(v), do: v
  defp str(_), do: ""
end
