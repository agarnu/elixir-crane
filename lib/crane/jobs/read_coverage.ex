# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReadCoverage do
  @moduledoc """
  Works out how much of each job a reasoning run has read, from a stored event log or a list
  of conversation turns. It pairs each tool call with its result and collects the job
  identifiers that read calls asked for or that appear in digest headers. Each job is recorded
  as whole or partial. A job is partial when a read was truncated, when a page cut reported
  steps not shown, or when a later page is still pending. Action tools and results reporting
  found: false are skipped. Lookups accept a job id prefix and a near match on the hex suffix.
  - of_events/1 builds coverage from events, reversing them when they arrive newest first.
  - of_turns/1 builds coverage from turns.
  - read?/2 reports whether a job id was read at all.
  - lookup/2 returns :whole, :partial, or nil for an id.
  """

  @type coverage :: :whole | :partial
  @action_tools ~w(notify create_initiative report_gap improvement_topics
                   governance_board soul_sync patch_skill delegate send_media request_mandate
                   escalate chat_read cast_position decide_task)

  @id ~r/(?<![\w-])(?:job-\d+-[0-9a-f]{4,}|task-\d+|topic-\d+(?:-[A-Za-z0-9]+)?|pipe-[a-z_]+-[0-9a-f]{6,})(?![\w-])/i
  @digest_head ~r/(?:\A|\n|\\n|")JOB (job-\d+-[0-9a-f]{4,}),/
  @page_cut ~r/(?:\A|\n|\\n)…?\s*\d+ more step line\(s\) not shown:? get with from:? (\d+)/
  @read_truncated "READ TRUNCATED"

  @spec of_events([map()]) :: %{String.t() => coverage()}
  def of_events(events) when is_list(events),
    do: events |> chronological() |> calls_from_events() |> coverage()

  def of_events(_), do: %{}

  defp chronological([%{id: a}, %{id: b} | _] = events)
       when is_integer(a) and is_integer(b) and a > b,
       do: Enum.reverse(events)

  defp chronological(events), do: events

  @spec of_turns([map()]) :: %{String.t() => coverage()}
  def of_turns(turns) when is_list(turns), do: turns |> calls_from_turns() |> coverage()
  def of_turns(_), do: %{}

  @spec read?(%{String.t() => coverage()}, String.t()) :: boolean()
  def read?(cov, id), do: lookup(cov, id) != nil

  @spec lookup(%{String.t() => coverage()}, String.t()) :: coverage() | nil
  def lookup(cov, id) when is_map(cov) and is_binary(id) do
    id = String.downcase(id)

    case Map.fetch(cov, id) do
      {:ok, c} ->
        c

      :error ->
        cov
        |> Enum.filter(fn {k, _} -> String.starts_with?(k, id <> "-") or slip?(k, id) end)
        |> Enum.map(&elem(&1, 1))
        |> case do
          [] -> nil
          cs -> if :partial in cs, do: :partial, else: :whole
        end
    end
  end

  def lookup(_, _), do: nil

  defp slip?(fetched, named) do
    with [_, n1, s1] <- Regex.run(~r/\A(job-\d+)-([0-9a-f]+)\z/, fetched),
         [_, ^n1, s2] <- Regex.run(~r/\A(job-\d+)-([0-9a-f]+)\z/, named) do
      String.jaro_distance(s1, s2) >= 0.8
    else
      _ -> false
    end
  end

  defp coverage(calls) do
    {fetched, pending, truncated} =
      Enum.reduce(calls, {MapSet.new(), %{}, MapSet.new()}, fn {tool, params, ok?, text},
                                                               {f, p, t} ->
        if ok? and tool not in @action_tools and not miss?(text) do
          asked = ids_in(params)
          from = from_of(params)

          heads =
            Regex.scan(@digest_head, text)
            |> Enum.map(fn [_, id] -> String.downcase(id) end)
            |> Enum.uniq()

          p =
            if from,
              do:
                Enum.reduce(
                  asked ++ heads,
                  p,
                  &Map.update(&2, &1, MapSet.new(), fn s -> MapSet.delete(s, from) end)
                ),
              else: p

          cuts = Regex.scan(@page_cut, text) |> Enum.map(fn [_, k] -> String.to_integer(k) end)

          on =
            if heads != [], do: heads, else: Enum.filter(asked, &String.starts_with?(&1, "job-"))

          p =
            Enum.reduce(on, p, fn id, acc ->
              Map.update(acc, id, MapSet.new(cuts), &MapSet.union(&1, MapSet.new(cuts)))
            end)

          t =
            if String.contains?(text, @read_truncated),
              do: Enum.reduce(on, t, &MapSet.put(&2, &1)),
              else: t

          {Enum.reduce(asked ++ heads, f, &MapSet.put(&2, &1)), p, t}
        else
          {f, p, t}
        end
      end)

    Map.new(fetched, fn id ->
      partial =
        MapSet.member?(truncated, id) or MapSet.size(Map.get(pending, id, MapSet.new())) > 0

      {id, if(partial, do: :partial, else: :whole)}
    end)
  end

  defp ids_in(params) when is_map(params) do
    params
    |> Enum.reject(fn {k, _} -> to_string(k) |> String.starts_with?("__") end)
    |> Enum.flat_map(fn {_, v} ->
      if is_binary(v), do: Regex.scan(@id, v) |> Enum.map(&String.downcase(hd(&1))), else: []
    end)
    |> Enum.uniq()
  end

  defp ids_in(_), do: []

  defp from_of(params) when is_map(params) do
    case Map.get(params, "from", Map.get(params, :from)) do
      n when is_integer(n) ->
        n

      s when is_binary(s) ->
        case Integer.parse(String.trim(s)) do
          {n, ""} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp from_of(_), do: nil

  defp miss?(text) do
    head = text |> String.slice(0, 160) |> String.downcase()
    String.contains?(head, "found: false") or String.contains?(head, "\"found\": false")
  end

  defp calls_from_events(events) do
    events
    |> Enum.reduce({%{}, []}, fn e, {open, acc} ->
      p = payload(e)

      case type(e) do
        "tool_call" ->
          tool = to_string(get(p, :tool))

          {Map.update(open, tool, [params(get(p, :params))], &(&1 ++ [params(get(p, :params))])),
           acc}

        "tool_result" ->
          tool = to_string(get(p, :tool))

          {params, open} =
            case Map.get(open, tool, []) do
              [first | rest] -> {first, Map.put(open, tool, rest)}
              [] -> {%{}, open}
            end

          {open, [{tool, params, get(p, :ok) == true, text(get(p, :value))} | acc]}

        _ ->
          {open, acc}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp calls_from_turns(turns) do
    turns
    |> Enum.reduce({nil, []}, fn t, {last_call, acc} ->
      case Map.get(t, :role) || Map.get(t, "role") do
        "tool_call" ->
          {call_of(t), acc}

        "observation" ->
          meta = Map.get(t, :meta) || %{}
          content = Map.get(t, :content)
          tool = to_string(Map.get(meta, :tool_name) || (last_call && elem(last_call, 0)) || "")
          params = if last_call && elem(last_call, 0) == tool, do: elem(last_call, 1), else: %{}
          {ok?, value} = observed(content)
          {nil, [{tool, params, ok?, text(value)} | acc]}

        _ ->
          {last_call, acc}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp call_of(t) do
    content = Map.get(t, :content)

    decoded =
      cond do
        is_map(content) ->
          content

        is_binary(content) ->
          case Jason.decode(content) do
            {:ok, m} when is_map(m) -> m
            _ -> %{}
          end

        true ->
          %{}
      end

    tool = to_string(get(decoded, :tool) || get(Map.get(t, :meta) || %{}, :tool_name) || "")
    {tool, params(get(decoded, :params))}
  end

  defp observed(%{} = c), do: {get(c, :ok) == true, get(c, :value)}
  defp observed({:ok, v}), do: {true, v}
  defp observed(other), do: {false, other}

  defp params(p) when is_map(p), do: Map.new(p, fn {k, v} -> {to_string(k), v} end)
  defp params(_), do: %{}

  defp text(nil), do: ""
  defp text(v) when is_binary(v), do: v
  defp text(v), do: inspect(v, limit: :infinity, printable_limit: :infinity)

  defp type(%{type: t}), do: t
  defp type(%{"type" => t}), do: t
  defp type(_), do: nil

  defp payload(%{payload: p}) when is_map(p), do: p
  defp payload(%{"payload" => p}) when is_map(p), do: p
  defp payload(%{data: p}) when is_map(p), do: p
  defp payload(_), do: %{}

  defp get(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp get(_, _), do: nil
end
