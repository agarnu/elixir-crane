# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.MemoryContradiction do
  @moduledoc """
  Finds contradictions between a newly recorded actor lesson or reflexion principle and the
  existing lessons, principles, and priors it could conflict with. Each check gathers
  neighboring records, asks a relation reader to classify each pair, and returns the
  contradicting, unchecked, and neighboring results. Behavior is set per store by the notebook
  and reflexion contradiction mode keys: observe only logs results, enact also marks
  conflicting notebook lessons as contested and raises pending address board items, and off
  skips the check. Principles from sub-jobs are skipped when the reflexion contradiction scope
  is set to roots.
  - after_lesson/2 checks a notebook entry after it is written.
  - after_principle/2 checks a reflexion principle, honoring its lineage.
  - check_lesson/3 and check_principle/2 run the checks and return the result map.
  - mode/1 reads the configured mode for a store.
  """

  require Logger

  alias Crane.{ActorNotebook, AddressBoard, EventLog, Priors}
  alias Crane.MemoryContradiction.Records
  alias Crane.Priors.{Admission, RelationReading}
  alias Crane.Reflexion.PrincipleSources

  @modes [:enact, :observe, :off]
  @reflexion_stream "reflexion:contradictions"

  @spec mode(:notebook | :reflexion) :: :enact | :observe | :off
  def mode(:notebook), do: read_mode(:notebook_contradiction_mode, :enact)
  def mode(:reflexion), do: read_mode(:reflexion_contradiction_mode, :observe)

  defp read_mode(key, default) do
    case Application.get_env(:crane, key, default) do
      m when m in @modes -> m
      _ -> default
    end
  end

  @spec after_lesson(String.t(), map()) :: :ok
  def after_lesson(actor_id, entry), do: run(:notebook, fn -> check_lesson(actor_id, entry) end)

  @spec after_principle(map(), keyword()) :: :ok
  def after_principle(principle, opts \\ []) do
    lineage = Keyword.get(opts, :lineage, :root)

    if lineage == :subjob and principle_scope() == :roots do
      p = stringify(principle)
      log_skip(p["principle_id"], lineage)
      :ok
    else
      run(:reflexion, fn -> check_principle(principle) end)
    end
  end

  @spec principle_scope() :: :roots | :all
  def principle_scope do
    case Application.get_env(:crane, :reflexion_contradiction_scope, :roots) do
      :all -> :all
      _ -> :roots
    end
  end

  defp log_skip(principle_id, lineage) do
    EventLog.append(@reflexion_stream, "reflexion_contradiction_skipped", %{
      id: principle_id,
      lineage: Atom.to_string(lineage),
      mode: Atom.to_string(mode(:reflexion)),
      scope: Atom.to_string(principle_scope())
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp run(store, fun) do
    if mode(store) != :off do
      if Application.get_env(:crane, :memory_contradiction_async, true),
        do: Crane.Background.start(:memory_contradiction, fun),
        else: fun.()
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec check_lesson(String.t(), map(), keyword()) :: map()
  def check_lesson(actor_id, entry, opts \\ []) do
    lessons =
      ActorNotebook.entries(actor_id)
      |> Enum.filter(
        &(&1["kind"] == "lesson" and &1["id"] not in [entry["id"], entry["supersedes"]])
      )
      |> Enum.map(&as_record(&1, "lesson"))

    store = lessons ++ priors(opts)
    result = judge(as_record(entry, "lesson"), store, opts)
    m = mode(:notebook)

    log("notebook:#{actor_id}", "notebook_contradiction_checked", entry["id"], result, m)

    if m == :enact do
      for {other, why} <- result.contradicts do
        if other["store"] == "lesson",
          do: ActorNotebook.contest(actor_id, entry["id"], other["id"], why)

        surface(:notebook, actor_id, entry, other, why)
      end
    end

    result
  rescue
    e ->
      Logger.warning("[memory_contradiction] lesson #{entry["id"]}: #{Exception.message(e)}")
      empty()
  catch
    :exit, _ -> empty()
  end

  @spec check_principle(map(), keyword()) :: map()
  def check_principle(principle, opts \\ []) do
    p = stringify(principle)

    others =
      Keyword.get_lazy(opts, :principles, &Crane.TrajectoryExtractor.list_all/0)
      |> Enum.map(&stringify/1)
      |> Enum.reject(
        &(&1["principle_id"] == p["principle_id"] or
            (is_binary(p["source_job"]) and &1["source_job"] == p["source_job"]))
      )

    sources = Keyword.get_lazy(opts, :sources, fn -> sources_for([p | others]) end)

    rel =
      Keyword.get(
        opts,
        :relation_fn,
        &RelationReading.relation(&1, Keyword.take(opts, [:job_id]))
      )

    {nominated, meta} = Records.nominate_with_meta(p, others, sources)

    findings =
      nominated
      |> Enum.map(fn {o, route, score} ->
        {old_text, old_sel} = Records.record_text(o, p, sources)
        {new_text, new_sel} = Records.record_text(p, o, sources)
        r = rel.({:record, old_text, new_text})

        {r.relation, as_record(o, "principle"), r.why,
         %{
           "route" => Atom.to_string(route),
           "score" => score,
           "selected" => old_sel or new_sel,
           "model" => r[:model]
         }}
      end)

    result = %{
      contradicts: for({:contradicts, other, why, _} <- findings, do: {other, why}),
      unchecked: for({:unknown, other, _, _} <- findings, do: other["id"]),
      neighbours:
        Enum.map(findings, fn {r, other, why, extra} ->
          Map.merge(%{"id" => other["id"], "relation" => Atom.to_string(r), "why" => why}, extra)
        end)
    }

    m = mode(:reflexion)

    log(@reflexion_stream, "reflexion_contradiction_checked", p["principle_id"], result, m, %{
      reading: "record",
      above_floor: meta.above_floor,
      denied_tools: meta.denied_tools
    })

    if m == :enact do
      for {other, why} <- result.contradicts,
          do: surface(:reflexion, nil, as_record(p, "principle"), other, why)
    end

    result
  rescue
    e ->
      Logger.warning("[memory_contradiction] principle: #{Exception.message(e)}")
      empty()
  catch
    :exit, _ -> empty()
  end

  defp sources_for(rows) do
    known = PrincipleSources.all()
    missing = Enum.reject(rows, &Map.has_key?(known, &1["principle_id"]))

    if missing != [] and Application.get_env(:crane, :reflexion_sources_backfill, true) do
      missing
      |> PrincipleSources.backfill()
      |> Enum.reduce(known, &Map.put(&2, &1["principle_id"], &1))
    else
      known
    end
  end

  defp judge(cand, store, opts) do
    findings =
      Admission.neighbour_findings(cand, store, Keyword.take(opts, [:relation_fn, :embed_query]))

    %{
      contradicts: for({:contradicts, other, why} <- findings, do: {other, why}),
      unchecked: for({:unknown, other, _} <- findings, do: other["id"]),
      neighbours:
        Enum.map(findings, fn {rel, other, why} ->
          %{"id" => other["id"], "relation" => Atom.to_string(rel), "why" => why}
        end)
    }
  end

  defp empty, do: %{contradicts: [], unchecked: [], neighbours: []}

  defp priors(opts),
    do:
      opts
      |> Keyword.get_lazy(:priors, &Priors.offerable/0)
      |> Enum.map(&Map.put(&1, "store", "prior"))

  @doc false
  def as_record(%{"principle" => text} = p, "principle"),
    do: %{
      "id" => p["principle_id"],
      "text" => text,
      "when" => nil,
      "anchors" => [],
      "store" => "principle",
      "source_job" => p["source_job"],
      "outcome" => p["outcome"]
    }

  def as_record(e, "lesson"),
    do: %{
      "id" => e["id"],
      "text" => e["text"],
      "when" => nil,
      "anchors" => [],
      "store" => "lesson",
      "at" => e["at"],
      "job_id" => e["job_id"]
    }

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp log(stream, type, id, result, mode, extra \\ %{}) do
    EventLog.append(
      stream,
      type,
      Map.merge(
        %{
          id: id,
          mode: Atom.to_string(mode),
          contradicts:
            Enum.map(result.contradicts, fn {o, why} ->
              %{id: o["id"], store: o["store"], why: why}
            end),
          unchecked: result.unchecked,
          neighbours: result.neighbours
        },
        extra
      )
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp surface(store, actor_id, new, other, why) do
    attrs = item(store, actor_id, new, other, why)
    board = Application.get_env(:crane, :memory_contradiction_board_fn, &AddressBoard.create/1)

    pending? =
      try do
        Enum.any?(AddressBoard.all_pending(), &(&1["source_id"] == attrs["source_id"]))
      rescue
        _ -> false
      catch
        :exit, _ -> false
      end

    unless pending?, do: board.(attrs)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def item(store, actor_id, new, other, why) do
    pair = Enum.sort([new["id"], other["id"]]) |> Enum.join("|")
    where = if store == :notebook, do: "#{actor_id}'s notebook", else: "the reflexion store"
    reason = if is_binary(why) and why != "", do: " The reading: #{why}.", else: ""

    {next, tags} =
      case store do
        :notebook ->
          {"Both stay in the notebook, marked CONTESTED, until one is settled. Keep the right one and " <>
             "retract the other (notebook tool action retract, or say which and crane will).",
           ["crane", "notebook"]}

        :reflexion ->
          {"Both stay in retrieval. If one looks wrong, tag it (Crane.Reflexion.LessonTags.tag/3 or POST /reflexion/tags: " <>
             "under_litigation, partially_disproven or candidate_for_removal, with a reason and where the evidence is); " <>
             "it stays live with the flag. A retraction needs a stated basis (TrajectoryExtractor.retract/4).",
           ["crane", "reflexion"]}
      end

    %{
      "title" =>
        "Contradiction in #{where}: #{new["text"] |> to_string() |> String.slice(0, 80)}",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "contradiction:" <> pair,
      "context" =>
        "Crane recorded #{new["id"]}: \"#{new["text"]}\". It seems to contradict #{other["id"]} " <>
          "(#{other["store"]}): \"#{other["text"]}\".#{reason}",
      "next_step" => next,
      "tags" => tags
    }
  end
end
