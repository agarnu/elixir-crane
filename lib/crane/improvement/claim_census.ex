# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ClaimCensus do
  @moduledoc """
  Takes a census of live claims across five populations in the improvement loop (sub-claims,
  actor notebook entries, priors, ballot rows, and board items) and sorts each one into a
  class: mechanical, judged, advisory, or unshaped. It owns the classification rules, the
  detection of board checkpoints that mark rows as grounded, and the census shape. Population
  readers fail soft, so an unavailable source yields an empty population instead of an error.
  The tick function appends a census event to the improvement claims stream only when
  per-population counts differ from the last recorded snapshot.
  - census/1 builds the full census from live rows, capping the unshaped ids shown
  - classify/2 assigns a class and reason to one row
  - summary/0 and counts/1 return reduced views of a census
  - tick/1 appends a census event when counts change
  """

  alias Crane.Improvement.{CycleGrounding, SubClaim}

  @populations [:sub_claim, :notebook, :prior, :ballot, :board]
  @classes [:mechanical, :judged, :advisory, :unshaped]
  @stream "improvement:claims"
  @event "claim_census"
  @ids_shown 20

  @type population :: :sub_claim | :notebook | :prior | :ballot | :board
  @type class :: :mechanical | :judged | :advisory | :unshaped

  @spec populations() :: [population()]
  def populations, do: @populations

  @spec classes() :: [class()]
  def classes, do: @classes

  def stream, do: @stream
  def event, do: @event

  @spec classify(population(), term()) :: {class(), String.t() | atom()}
  def classify(:sub_claim, {%{} = claim, topic}) when is_map(topic) do
    [c] = SubClaim.normalize([claim], stringify(topic))
    classify_sub_claim(c)
  end

  def classify(:sub_claim, %{} = claim), do: classify(:sub_claim, {claim, %{}})

  def classify(:notebook, %{} = e) do
    text = to_string(e["text"])

    cond do
      auto_hint?(e) -> {:mechanical, "goal_key"}
      CycleGrounding.referents_in(text) != [] -> {:judged, "notebook"}
      true -> {:advisory, to_string(e["kind"] || "note")}
    end
  end

  def classify(:prior, %{} = p) do
    text = to_string(p["text"] || p["quote"])

    if CycleGrounding.referents_in(text) == [],
      do: {:advisory, "prior"},
      else: {:judged, "exposure"}
  end

  def classify(:ballot, p) when is_map(p) do
    if Crane.Governance.VoteContext.malformed?(p),
      do: {:unshaped, :malformed},
      else: {:mechanical, "pipeline_read"}
  end

  def classify(:board, %{} = it) do
    text =
      Enum.map_join(["title", "context", "next_step", "description"], " ", &to_string(it[&1]))

    cond do
      board_checkpoint(it, text) != nil -> {:mechanical, "host-commands/git"}
      CycleGrounding.referents_in(text) != [] -> {:judged, "blackboard"}
      true -> {:advisory, "board"}
    end
  end

  def classify(_population, _row), do: {:unshaped, :unreadable}

  defp classify_sub_claim(c) do
    cond do
      not SubClaim.checkable?(c) -> {:advisory, "guidance"}
      c["referents"] != [] and is_binary(c["instrument"]) -> {:mechanical, c["instrument"]}
      c["referents"] != [] -> {:judged, "unnamed"}
      true -> {:unshaped, :no_referents}
    end
  end

  @spec auto_hint?(map()) :: boolean()
  def auto_hint?(%{} = e),
    do: e["auto"] == true and e["kind"] == "problem" and is_binary(e["key"])

  @spec board_checkpoint(map(), String.t()) :: {:sha, String.t()} | nil
  def board_checkpoint(%{} = _it, text) when is_binary(text) do
    cond do
      m =
          Regex.run(
            ~r/\b(?:after|once|when|until|needs|awaits|carr(?:y|ies|ying))\b[^.]{0,80}\b([0-9a-f]{7,40})\b/i,
            text
          ) ->
        {:sha, Enum.at(m, 1)}

      true ->
        nil
    end
  end

  @spec live?(population(), term()) :: boolean()
  def live?(:sub_claim, {%{} = c, topic}) when is_map(topic) do
    t = stringify(topic)

    to_string(t["status"] || "open") not in ~w(resolved abandoned) and
      to_string(c["status"] || "open") == "open"
  end

  def live?(:notebook, %{} = e), do: e["status"] in [nil, "open"]
  def live?(:prior, %{} = p), do: to_string(p["status"] || "active") == "active"
  def live?(:ballot, %_{status: status}), do: to_string(status || "open") == "open"
  def live?(:ballot, %{} = p), do: to_string(p["status"] || "open") == "open"
  def live?(:board, %{} = it), do: to_string(it["status"]) in ~w(pending in_progress blocked open)
  def live?(_, _), do: false

  @spec census(keyword()) :: map()
  def census(opts \\ []) do
    rows = Keyword.get_lazy(opts, :rows, &live_rows/0)

    pops =
      Map.new(@populations, fn pop ->
        all = List.wrap(rows[pop])
        {live, history} = Enum.split_with(all, &live?(pop, &1))
        classes = Enum.map(live, &classify(pop, &1))
        counts = Enum.frequencies_by(classes, &elem(&1, 0))

        unshaped_ids =
          live
          |> Enum.zip(classes)
          |> Enum.filter(fn {_, {k, _}} -> k == :unshaped end)
          |> Enum.map(fn {row, {_, why}} -> "#{row_id(pop, row)} #{why}" end)

        base = Map.new(@classes, &{&1, counts[&1] || 0})

        {pop,
         Map.merge(base, %{
           n: length(live),
           history: length(history),
           grounded: Enum.count(live, &grounded?(pop, &1)),
           unshaped_total: length(unshaped_ids),
           unshaped_ids: Enum.take(unshaped_ids, @ids_shown)
         })}
      end)

    topics =
      rows |> Map.get(:sub_claim, []) |> Enum.map(fn {_, t} -> t end) |> Enum.uniq_by(&topic_id/1)

    bare =
      Enum.count(List.wrap(rows[:bare_topics]), &(List.wrap(stringify(&1)["sub_claims"]) == []))

    %{
      populations: pops,
      bare_topics: bare,
      topics: length(topics) + bare,
      at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @spec summary() :: map()
  def summary do
    c = census()

    %{
      populations: Map.new(c.populations, fn {k, v} -> {k, Map.drop(v, [:unshaped_ids])} end),
      bare_topics: c.bare_topics,
      topics: c.topics,
      at: c.at
    }
  end

  @spec counts(map()) :: map()
  def counts(%{populations: pops} = c) do
    %{
      populations:
        Map.new(pops, fn {k, v} -> {k, Map.take(v, [:n | @classes] ++ [:grounded, :history])} end),
      bare_topics: c[:bare_topics] || 0
    }
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
    current = census(Keyword.take(opts, [:rows]))
    last = Keyword.get_lazy(opts, :last, &last_snapshot/0)
    now = counts(current)
    before = if is_map(last), do: counts(atomize(last)), else: nil

    moved =
      if before == nil,
        do: @populations,
        else: Enum.filter(@populations, &(now.populations[&1] != before.populations[&1]))

    moved =
      if before != nil and now.bare_topics != before.bare_topics,
        do: Enum.uniq(moved ++ [:sub_claim]),
        else: moved

    if moved != [] do
      append.(@stream, @event, Map.put(current, :moved, Enum.map(moved, &to_string/1)))
    end

    %{
      examined: length(moved),
      unshaped: Enum.sum(for {_, v} <- current.populations, do: v.unshaped_total)
    }
  end

  defp last_snapshot do
    case Crane.EventLog.recent(@stream, 1) do
      [%{payload: p} | _] -> p
      [%{"payload" => p} | _] -> p
      _ -> nil
    end
  rescue
    e ->
      Crane.FailSoft.record("claim_census.last_snapshot", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("claim_census.last_snapshot", {:exit, reason})
      nil
  end

  defp atomize(%{} = m) do
    Map.new(m, fn {k, v} ->
      key =
        cond do
          is_atom(k) ->
            k

          k in ~w(populations bare_topics topics at moved n history grounded unshaped_total unshaped_ids) ->
            String.to_atom(k)

          k in Enum.map(@populations ++ @classes, &to_string/1) ->
            String.to_atom(k)

          true ->
            k
        end

      {key, if(is_map(v), do: atomize(v), else: v)}
    end)
  end

  @doc false
  def live_rows do
    topics = read(:sub_claim, fn -> Crane.Improvement.CuriosityLoop.list_topics() end)

    %{
      sub_claim: for(t <- topics, c <- List.wrap(t["sub_claims"]), is_map(c), do: {c, t}),
      bare_topics: Enum.filter(topics, &(List.wrap(&1["sub_claims"]) == [])),
      notebook:
        read(:notebook, fn ->
          for a <- Crane.ActorNotebook.actors_with_notebooks(),
              e <- Crane.ActorNotebook.entries(a),
              do: Map.put(e, "_actor", a)
        end),
      prior: read(:prior, fn -> Crane.Priors.all() end),
      ballot: read(:ballot, fn -> Crane.Governance.PipelineServer.list() end),
      board: read(:board, fn -> Crane.AddressBoard.all() end)
    }
  end

  defp read(pop, fun) do
    fun.()
  rescue
    e ->
      Crane.FailSoft.record("claim_census.#{pop}", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("claim_census.#{pop}", {:exit, reason})
      []
  end

  defp grounded?(:notebook, e), do: auto_hint?(e)

  defp grounded?(:board, it),
    do:
      board_checkpoint(
        it,
        Enum.map_join(["title", "context", "next_step", "description"], " ", &to_string(it[&1]))
      ) != nil

  defp grounded?(_, _), do: false

  defp row_id(:sub_claim, {c, t}), do: "#{c["id"] || c[:id] || "?"}@#{topic_id(t)}"
  defp row_id(:ballot, %_{id: id}), do: to_string(id || "?")
  defp row_id(:ballot, %{} = p), do: to_string(p["id"] || "?")
  defp row_id(_, %{} = r), do: to_string(r["id"] || r[:id] || "?")
  defp row_id(_, _), do: "?"

  defp topic_id(t) do
    t = stringify(t)
    to_string(t["topic_id"] || t["id"] || "?")
  end

  defp stringify(%_{} = s), do: s |> Map.from_struct() |> stringify()
  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
