# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.NumberProvenance do
  @moduledoc """
  Measures how well the numbers in a job's final result and file writes are backed by that
  job's own evidence. Numeric tokens are sorted into counts, percentages, decimals, and areas,
  then each is checked against the goal, plan, context summary, and successful tool inputs and
  observations, or against a simple sum or difference of sourced values. Output from
  model-generation tools is tagged as model text and excluded as evidence when the
  model_text_not_evidence setting is on. Non-claim statuses and proposal-style text are
  skipped, and the module builds the per-step event payload that records each analysis.
  """
  @model_text_tools %{
    "llm_generate" => "returns the job's own model generation for a prompt the job wrote",
    "llm_complete" => "returns a model completion of a prompt the job wrote",
    "vendor_model" => "returns a vendor model's reply to a prompt the job wrote",
    "done" => "echoes the close text back as an observation"
  }

  @spec model_text_tools() :: %{String.t() => String.t()}
  def model_text_tools, do: @model_text_tools

  @spec model_text_tool?(term()) :: boolean()
  def model_text_tool?(tool) when is_binary(tool), do: Map.has_key?(@model_text_tools, tool)
  def model_text_tool?(_), do: false

  @spec model_text?(map() | term()) :: boolean()
  def model_text?(%{} = turn) do
    meta = field(turn, :meta) || %{}

    field(turn, :role) == "observation" and
      (field(meta, :evidence_class) in [:model_text, "model_text"] or
         model_text_tool?(field(meta, :tool_name)))
  rescue
    _ -> false
  end

  def model_text?(_), do: false

  @spec tag(map(), term()) :: map()
  def tag(meta, tool) when is_map(meta) do
    if tool != "done" and model_text_tool?(tool),
      do: Map.put(meta, :evidence_class, :model_text),
      else: meta
  end

  def tag(meta, _), do: meta

  @spec event_payload(map(), String.t(), term()) :: map()
  def event_payload(analysis, job_id, step) do
    %{
      job: job_id,
      step: step,
      status: analysis[:status],
      skipped: analysis[:skipped],
      claimed: length(analysis[:claimed] || []),
      unsourced: analysis[:unsourced] || [],
      derived: analysis[:derived] || [],
      share: analysis[:share],
      percents_claimed: length(get_in(analysis, [:percents, :claimed]) || []),
      percents_unsourced: get_in(analysis, [:percents, :unsourced]) || [],
      decimals_claimed: length(get_in(analysis, [:decimals, :claimed]) || []),
      decimals_unsourced: get_in(analysis, [:decimals, :unsourced]) || [],
      file_writes: analysis[:file_writes] || 0,
      model_text_tools_used: analysis[:model_text_tools_used] || []
    }
  end

  @spec evidence?(map() | term()) :: boolean()
  def evidence?(turn) do
    not (Application.get_env(:crane, :model_text_not_evidence, true) and model_text?(turn))
  end

  @claim_statuses ["complete", "partial", "unstated"]
  @proposal_re ~r/(?:^|\n)\s*TOPIC:/

  @spec proposal?(term()) :: boolean()
  def proposal?(text) when is_binary(text), do: Regex.match?(@proposal_re, text)
  def proposal?(_), do: false

  @strip [
    ~r/\bjob-\d+(?:-[0-9a-f]+)?\b/iu,
    ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/iu,
    ~r/\b(?=[0-9a-f]*[a-f])(?=[0-9a-f]*\d)[0-9a-f]{7,}\b/iu,
    ~r/\b\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?\b/u,
    ~r/\b\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?\b/u,
    ~r/\b\d{2,5}\s*[x×]\s*\d{2,5}\b/u,
    ~r/\b\d+\s*(?:steps?|step budget)\b/iu,
    ~r/\bstep\s+\d+(?:\s+of\s+\d+)?\b/iu,
    ~r/\b(?:wip|principle|nb|mnd|prv|topic|task)-[\w-]+/iu,
    ~r/(?<![\w&])#\d{1,5}\b/u
  ]
  @cut_note_re ~r/\bfirst\s+\d[\d,]*\s+of\s+\d[\d,]*\s+characters\b/iu
  @size_re ~r/\b(\d{2,5})\s*[x×]\s*(\d{2,5})\b/u

  @num_re ~r/(?<![\w.\/-])(\d{1,3}(?:,\d{3})+|\d+)(\.\d+)?(\s*%)?(?![\w\/-]|\.\d)/u

  @type tokens :: %{
          counts: MapSet.t(),
          percents: MapSet.t(),
          decimals: MapSet.t(),
          small: MapSet.t(),
          areas: MapSet.t()
        }

  @spec tokens(term()) :: tokens()
  def tokens(value) do
    value
    |> leaves([])
    |> Enum.reduce(empty(), fn
      n, acc when is_integer(n) -> add_int(acc, n)
      f, acc when is_float(f) -> %{acc | decimals: MapSet.put(acc.decimals, norm_decimal(f))}
      s, acc when is_binary(s) -> text_tokens(s, acc)
      _, acc -> acc
    end)
  rescue
    _ -> empty()
  end

  @spec analyse([map()], term(), term(), term()) :: map()
  def analyse(turns, goal, result_text, status) when is_list(turns) do
    status = to_string(status || "unstated")
    turns = Enum.filter(turns, &is_map/1)
    ok_by_step = ok_by_step(turns)

    {sources, fw_claims, model_tools, fw_count} =
      Enum.reduce(turns, {all(tokens(goal)), [], MapSet.new(), 0}, fn t, {src, claims, mt, fws} ->
        meta = field(t, :meta) || %{}
        tool = field(meta, :tool_name)
        step = field(meta, :step)

        case field(t, :role) do
          role when role in ["plan", "context_summary"] ->
            {MapSet.union(src, all(tokens(field(t, :content)))), claims, mt, fws}

          "observation" ->
            if model_text?(t) do
              mt = if tool != "done", do: MapSet.put(mt, tool), else: mt
              {src, claims, mt, fws}
            else
              {MapSet.union(src, all(tokens(field(t, :content)))), claims, mt, fws}
            end

          "tool_call" ->
            params = call_params(field(t, :content))
            ok? = Map.get(ok_by_step, {step, tool}) == true

            cond do
              tool == "file_write" and ok? ->
                body = field(params, :content)
                path_src = all(tokens(field(params, :path)))

                {MapSet.union(src, path_src), [{tokens(body), src, text_of(body)} | claims], mt,
                 fws + 1}

              tool == "file_write" or tool == "done" or model_text_tool?(tool) ->
                {src, claims, mt, fws}

              ok? ->
                {MapSet.union(src, all(tokens(params))), claims, mt, fws}

              true ->
                {src, claims, mt, fws}
            end

          _ ->
            {src, claims, mt, fws}
        end
      end)

    skipped =
      cond do
        status not in @claim_statuses -> :status
        proposal?(result_text) -> :proposal
        true -> nil
      end

    done_claims =
      if skipped == nil and is_binary(result_text),
        do: [{tokens(result_text), sources, result_text}],
        else: []

    claims = done_claims ++ Enum.reverse(fw_claims)

    counts = classify(claims, :counts)
    percents = classify(claims, :percents)
    decimals = classify(claims, :decimals)

    %{
      claimed: counts.claimed,
      unsourced: counts.unsourced,
      derived: counts.derived,
      share: share(counts),
      percents: percents,
      decimals: decimals,
      sources: MapSet.size(sources),
      file_writes: fw_count,
      model_text_tools_used: model_tools |> MapSet.to_list() |> Enum.sort(),
      skipped: skipped,
      status: status
    }
  rescue
    e -> Map.put(empty_analysis(), :error, Exception.message(e))
  end

  def analyse(_, _, _, _), do: Map.put(empty_analysis(), :error, "no trajectory")

  @spec empty_analysis() :: map()
  def empty_analysis do
    %{
      claimed: [],
      unsourced: [],
      derived: [],
      share: nil,
      percents: %{claimed: [], unsourced: []},
      decimals: %{claimed: [], unsourced: []},
      sources: 0,
      file_writes: 0,
      model_text_tools_used: [],
      skipped: nil,
      status: nil
    }
  end

  defp classify(claims, class) do
    claimed =
      claims
      |> Enum.flat_map(fn {toks, _, _} -> MapSet.to_list(Map.fetch!(toks, class)) end)
      |> Enum.uniq()

    verdicts =
      Map.new(claimed, fn tok ->
        texts =
          Enum.filter(claims, fn {toks, _, _} -> MapSet.member?(Map.fetch!(toks, class), tok) end)

        cond do
          Enum.any?(texts, fn {_, src, _} -> MapSet.member?(src, tok) end) -> {tok, :sourced}
          class == :counts and Enum.any?(texts, &derived?(tok, &1)) -> {tok, :derived}
          true -> {tok, :unsourced}
        end
      end)

    pick = fn v -> claimed |> Enum.filter(&(verdicts[&1] == v)) |> sort_num() end
    %{claimed: sort_num(claimed), unsourced: pick.(:unsourced), derived: pick.(:derived)}
  end

  @sum_re ~r/(?<![\w.])(\d+)\b[^\n+]{0,48}?\+\s*(\d+)\b[^\n]{0,48}?=\s*(\d+)(?![\w.])/u

  defp derived?(tok, {toks, src, text}) do
    n = String.to_integer(tok)

    operands =
      toks.counts |> Enum.filter(&MapSet.member?(src, &1)) |> Enum.map(&String.to_integer/1)

    pair? =
      Enum.any?(operands, fn a -> Enum.any?(operands, fn b -> a + b == n or a - b == n end) end)

    pair? or
      Enum.any?(Regex.scan(@sum_re, text), fn [_, a, b, c] ->
        c == tok and MapSet.member?(src, a) and MapSet.member?(src, b) and
          String.to_integer(a) + String.to_integer(b) == n
      end)
  rescue
    _ -> false
  end

  defp text_of(v) when is_binary(v), do: v
  defp text_of(_), do: ""

  defp share(%{claimed: []}), do: nil
  defp share(%{claimed: c, unsourced: u}), do: Float.round(length(u) / length(c), 3)

  defp sort_num(list), do: Enum.sort_by(list, &numeric_key/1)

  defp numeric_key(tok) do
    case Float.parse(tok) do
      {f, _} -> {f, tok}
      :error -> {0.0, tok}
    end
  end

  defp ok_by_step(turns) do
    turns
    |> Enum.filter(&(field(&1, :role) == "observation"))
    |> Map.new(fn t ->
      meta = field(t, :meta) || %{}
      {{field(meta, :step), field(meta, :tool_name)}, ok?(field(t, :content))}
    end)
  end

  defp ok?(%{} = content), do: field(content, :ok) == true
  defp ok?(_), do: false

  defp call_params(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{} = m} -> field(m, :params) || %{}
      _ -> %{}
    end
  end

  defp call_params(%{} = content), do: field(content, :params) || %{}
  defp call_params(_), do: %{}

  defp leaves(v, acc) when is_binary(v) or is_number(v), do: [v | acc]
  defp leaves(%_{} = struct, acc), do: leaves(Map.from_struct(struct), acc)
  defp leaves(%{} = m, acc), do: Enum.reduce(m, acc, fn {_k, v}, a -> leaves(v, a) end)
  defp leaves(l, acc) when is_list(l), do: Enum.reduce(l, acc, &leaves/2)
  defp leaves(t, acc) when is_tuple(t), do: leaves(Tuple.to_list(t), acc)
  defp leaves(_, acc), do: acc

  defp text_tokens(text, acc) do
    areas =
      @size_re
      |> Regex.scan(text)
      |> Enum.map(fn [_, w, h] ->
        Integer.to_string(String.to_integer(w) * String.to_integer(h))
      end)

    acc = %{acc | areas: MapSet.union(acc.areas, MapSet.new(areas))}
    text = Enum.reduce([@cut_note_re | @strip], text, &Regex.replace(&1, &2, " "))

    @num_re
    |> Regex.scan(text)
    |> Enum.reduce(acc, fn
      [_, int, fraction, pct | _], acc when pct != "" ->
        %{acc | percents: MapSet.put(acc.percents, norm(int, fraction))}

      [_, int, fraction | _], acc when fraction != "" ->
        %{acc | decimals: MapSet.put(acc.decimals, norm(int, fraction))}

      [_, int | _], acc ->
        case Integer.parse(String.replace(int, ",", "")) do
          {n, ""} -> add_int(acc, n)
          _ -> acc
        end
    end)
  end

  defp add_int(acc, n) when n >= 10,
    do: %{acc | counts: MapSet.put(acc.counts, Integer.to_string(n))}

  defp add_int(acc, n), do: %{acc | small: MapSet.put(acc.small, Integer.to_string(n))}

  defp norm(int, fraction) do
    int =
      int
      |> String.replace(",", "")
      |> String.trim_leading("0")
      |> then(&if(&1 == "", do: "0", else: &1))

    case fraction |> to_string() |> String.trim_leading(".") |> String.trim_trailing("0") do
      "" -> int
      f -> int <> "." <> f
    end
  end

  defp norm_decimal(f) do
    s = :erlang.float_to_binary(f, [:short])

    case String.split(s, ".", parts: 2) do
      [i, fr] -> norm(i, "." <> fr)
      [i] -> norm(i, "")
    end
  end

  defp empty,
    do: %{
      counts: MapSet.new(),
      percents: MapSet.new(),
      decimals: MapSet.new(),
      small: MapSet.new(),
      areas: MapSet.new()
    }

  defp all(toks) do
    [toks.percents, toks.decimals, toks.small, toks.areas]
    |> Enum.reduce(toks.counts, &MapSet.union/2)
  end

  defp field(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_, _), do: nil
end
