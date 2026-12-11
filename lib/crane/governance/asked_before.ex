# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.AskedBefore do
  @moduledoc """
  Finds earlier governance pipelines that asked the same question, summarizes how they were
  decided, and renders that history as a text block for the deciding actor. Pipelines are
  matched on a question key derived from their kind and subject: the job scope for
  work_complete, the action, holder, instance, reach, strength and plane for mandate, and the
  patch JSON for graph_patch. The module computes the number of earlier asks, their outcome
  counts, and the time since the last one, and it truncates each recorded rationale to a fixed
  length. The mode comes from the :asked_before_mode application setting (:off, :observe or
  :enact, defaulting to :observe), and the row function reports whether the block is shown.
  """

  alias Crane.Governance.Pipeline

  @shown_earlier 3
  @defense_chars 500

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :asked_before_mode, :observe) do
      m when m in [:off, :observe, :enact] -> m
      _ -> :observe
    end
  end

  @spec question_key(Pipeline.t()) :: {atom() | String.t(), term()}
  def question_key(%Pipeline{kind: kind, subject: subject}) do
    {kind, key_of(to_string(kind), subject)}
  end

  defp key_of("work_complete", %{} = s),
    do: s |> field("scope") |> to_string() |> String.replace_prefix("job:", "")

  defp key_of("mandate", %{} = s),
    do: Enum.map(~w(action holder instance reach strength plane), &field(s, &1))

  defp key_of("graph_patch", %{} = s), do: field(s, "patch_json")
  defp key_of(_kind, subject), do: subject

  defp field(%{} = m, k) do
    case Map.fetch(m, k) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(m, fn {mk, v} -> if is_atom(mk) and Atom.to_string(mk) == k, do: v end)
    end
  end

  @spec earlier([Pipeline.t()], Pipeline.t()) :: [Pipeline.t()]
  def earlier(pipelines, %Pipeline{} = p) when is_list(pipelines) do
    key = question_key(p)

    pipelines
    |> Enum.filter(fn
      %Pipeline{id: id} = q -> id != p.id and question_key(q) == key and before?(q, p)
      _ -> false
    end)
    |> Enum.sort_by(&to_string(&1.proposed_at))
  end

  defp before?(%Pipeline{proposed_at: a, id: qid}, %Pipeline{proposed_at: b, id: pid})
       when is_binary(a) and is_binary(b),
       do: {a, to_string(qid)} < {b, to_string(pid)}

  defp before?(_, _), do: true

  @spec summary([Pipeline.t()], Pipeline.t()) :: map() | nil
  def summary(pipelines, %Pipeline{} = p) do
    case earlier(pipelines, p) do
      [] ->
        nil

      prev ->
        last = List.last(prev)

        %{
          asks: length(prev),
          outcomes: prev |> Enum.map(&to_string(&1.status)) |> Enum.frequencies(),
          first_at: hd(prev).proposed_at,
          last_at: last.proposed_at,
          seconds_since_last: seconds_between(settled_at(last), p.proposed_at),
          recent: prev |> Enum.reverse() |> Enum.take(@shown_earlier) |> Enum.map(&one/1)
        }
    end
  end

  defp one(%Pipeline{} = q) do
    positions =
      q
      |> Pipeline.effective_positions()
      |> Enum.map(fn {actor, rec} ->
        %{actor: to_string(actor), stance: to_string(rec.stance), defense: rec[:defense]}
      end)
      |> Enum.sort_by(& &1.actor)

    %{
      id: q.id,
      outcome: to_string(q.status),
      proposed_at: q.proposed_at,
      settled_at: settled_at(q),
      positions: positions
    }
  end

  @spec settled_at(Pipeline.t()) :: String.t() | nil
  def settled_at(%Pipeline{positions: [%{at: at} | _]}) when is_binary(at), do: at
  def settled_at(%Pipeline{proposed_at: at}), do: at

  @spec seconds_between(term(), term()) :: integer() | nil
  def seconds_between(a, b) when is_binary(a) and is_binary(b) do
    with {:ok, ta, _} <- DateTime.from_iso8601(a),
         {:ok, tb, _} <- DateTime.from_iso8601(b) do
      DateTime.diff(tb, ta, :second)
    else
      _ -> nil
    end
  end

  def seconds_between(_, _), do: nil

  @spec block(map() | nil) :: String.t()
  def block(nil), do: ""

  def block(%{asks: n, outcomes: outcomes, recent: recent} = s) do
    counts =
      outcomes
      |> Enum.sort_by(fn {k, v} -> {-v, k} end)
      |> Enum.map_join(", ", fn {k, v} -> "#{k} #{v}" end)

    lines =
      Enum.map_join(recent, "\n", fn r ->
        cast =
          case r.positions do
            [] -> "no position was cast"
            ps -> Enum.map_join(ps, "; ", &"#{&1.actor}: #{&1.stance}#{reason(&1.defense)}")
          end

        "- #{r.id}, asked #{r.proposed_at}, ended #{r.outcome} — #{cast}"
      end)

    older = if n > length(recent), do: " The #{length(recent)} most recent:", else: ""

    "\n\nASKED BEFORE. This same question was put to a vote #{times(n)} before this one#{since(s)}: #{counts}.#{older}\n" <>
      lines <>
      "\nA different roster may have decided each of those, and none of them binds you. Read the record and judge it " <>
      "yourself. If you reach a different position from the earlier votes, say in your rationale what is different " <>
      "now from what they read."
  end

  defp times(1), do: "once"
  defp times(n), do: "#{n} times"

  defp since(%{seconds_since_last: s}) when is_integer(s) and s >= 0,
    do: " (the last one #{ago(s)} ago)"

  defp since(_), do: ""

  defp ago(s) when s < 120, do: "#{s} seconds"
  defp ago(s) when s < 7200, do: "#{div(s, 60)} minutes"
  defp ago(s) when s < 172_800, do: "#{div(s, 3600)} hours"
  defp ago(s), do: "#{div(s, 86_400)} days"

  defp reason(d) when is_binary(d) and d != "" do
    d = d |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(d) > @defense_chars,
      do:
        " — #{String.slice(d, 0, @defense_chars)} [… cut, #{String.length(d) - @defense_chars} more characters; pipeline_read returns it whole]",
      else: " — #{d}"
  end

  defp reason(_), do: ""

  @spec row(Pipeline.t(), map(), :observe | :enact) :: map()
  def row(%Pipeline{} = p, %{} = s, mode) do
    %{
      pipeline: p.id,
      kind: to_string(p.kind),
      proposed_by: to_string(p.proposed_by),
      asks_before: s.asks,
      outcomes: s.outcomes,
      last: s.recent |> List.first() |> Map.take([:id, :outcome]),
      seconds_since_last: s.seconds_since_last,
      shown: mode == :enact,
      mode: to_string(mode)
    }
  end
end
