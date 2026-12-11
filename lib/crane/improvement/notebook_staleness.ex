# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.NotebookStaleness do
  @moduledoc """
  Runs a periodic sweep over actor notebook entries that are at least 14 days old and were
  shown to jobs at least 10 times in the last 14 days. Those entries are queued as curiosity
  topics asking whether they still hold, and entries that a curiosity job judges no longer
  current with a KEEP verdict are expired. Open goal-continuation hints that no later job has
  retried within 7 days are also expired. The sweep runs in enact, observe, or off mode and
  records each run as a notebook_staleness_checked event.
  - mode/0 reads the configured mode
  - run/1 performs one pass and returns its summary
  - candidates/3 ranks stale entries by read count
  - reads/1 counts how often entries were shown since a timestamp
  - unretried_goal_hints/3 lists goal hints not asked again
  """

  require Logger

  alias Crane.{ActorNotebook, EventLog}
  alias Crane.Improvement.{CuriosityLoop, ReviewStanding}

  @stream "improvement:notebook_staleness"
  @source "notebook_staleness"
  @curiosity_stream "improvement:curiosity"
  @replay_window 10_000

  @goal_retry_days 7
  @min_age_days 14
  @read_window_days 14
  @min_reads 10
  @max_topics_per_pass 1
  @max_claims_per_topic 3
  @max_open_topics 2
  @topic_cooldown_days 7
  @confirmed_current_days 30
  @quote_clip 600
  @sample 20

  @spec mode() :: :enact | :observe | :off
  def mode do
    case Application.get_env(:crane, :notebook_staleness_mode, :enact) do
      m when m in [:enact, :observe, :off] -> m
      _ -> :enact
    end
  end

  def source, do: @source

  @spec candidates(map(), map(), DateTime.t()) :: [map()]
  def candidates(notebooks, reads, now \\ DateTime.utc_now()) do
    for {actor, entries} <- notebooks,
        e <- entries,
        e["status"] == "open",
        age = age_days(e["at"], now),
        is_integer(age) and age >= @min_age_days,
        n = Map.get(reads, {actor, e["id"]}, 0),
        n >= @min_reads do
      %{
        actor: actor,
        id: e["id"],
        kind: e["kind"],
        text: e["text"] || "",
        at: e["at"],
        job_id: e["job_id"],
        age_days: age,
        reads: n
      }
    end
    |> Enum.sort_by(&{-&1.reads, &1.at})
  end

  @spec reads(DateTime.t()) :: {:ok, map()} | {:error, term()}
  def reads(since) do
    sql = """
    SELECT e.data->>'actor_id', s.id, count(*)
    FROM eventstore.events e, jsonb_array_elements_text(e.data->'shown') s(id)
    WHERE e.event_type = 'notebook_injected'
      AND e.created_at >= $1::text::timestamptz
      AND jsonb_typeof(e.data->'shown') = 'array'
    GROUP BY 1, 2
    """

    case Crane.Repo.query(sql, [DateTime.to_iso8601(since)]) do
      {:ok, %{rows: rows}} -> {:ok, Map.new(rows, fn [actor, id, n] -> {{actor, id}, n} end)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec unretried_goal_hints(map(), Enumerable.t(), DateTime.t()) :: [map()]
  def unretried_goal_hints(notebooks, asked_keys, now \\ DateTime.utc_now()) do
    asked = MapSet.new(asked_keys)

    for {actor, entries} <- notebooks,
        e <- entries,
        goal_hint?(e),
        age = age_days(e["at"], now),
        is_integer(age) and age >= @goal_retry_days,
        not MapSet.member?(asked, e["key"]) do
      %{
        "actor" => actor,
        "id" => e["id"],
        "key" => e["key"],
        "at" => e["at"],
        "job_id" => e["job_id"],
        "age_days" => age
      }
    end
    |> Enum.sort_by(& &1["at"])
  end

  defp goal_hint?(e),
    do:
      e["status"] == "open" and e["auto"] == true and e["kind"] == "problem" and
        is_binary(e["key"]) and String.starts_with?(e["key"], "goal:")

  @spec asked_goal_keys(DateTime.t()) :: {:ok, [String.t()]} | {:error, term()}
  def asked_goal_keys(since) do
    sql = """
    SELECT e.data->>'goal'
    FROM eventstore.events e
    WHERE e.event_type = 'job_asked'
      AND e.created_at >= $1::text::timestamptz
    """

    case Crane.Repo.query(sql, [DateTime.to_iso8601(since)]) do
      {:ok, %{rows: rows}} -> {:ok, for([g] <- rows, is_binary(g), do: asked_key(g))}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc false
  def asked_key(goal), do: goal |> ActorNotebook.original_goal() |> ActorNotebook.goal_key()

  defp sweep_goal_hints(mode, notebooks, attempts, now, expire) do
    hints = for {_a, es} <- notebooks, e <- es, goal_hint?(e), do: e

    base = %{
      "retry_days" => @goal_retry_days,
      "hints_open" => length(hints),
      "young" => Enum.count(hints, &((age_days(&1["at"], now) || 0) < @goal_retry_days))
    }

    case attempts do
      {:ok, []} ->
        {[],
         Map.merge(base, %{
           "jobs_in_window" => 0,
           "error" => "no job_asked in the window: cannot tell never-retried from not-recorded"
         })}

      {:ok, keys} ->
        due = unretried_goal_hints(notebooks, keys, now)
        old = base["hints_open"] - base["young"]

        summary =
          Map.merge(base, %{
            "jobs_in_window" => length(keys),
            "retried" => old - length(due),
            "error" => nil
          })

        done =
          if mode == :enact do
            Enum.flat_map(due, fn h ->
              note =
                "goal never retried: no job asked this goal (#{h["key"]}) in the #{@goal_retry_days} days " <>
                  "before #{String.slice(DateTime.to_iso8601(now), 0, 10)}; a continuation hint for a next attempt that did not come"

              case expire.(h["actor"], h["id"], note, %{by: @source}) do
                {:ok, _} -> [h]
                _ -> []
              end
            end)
          else
            due
          end

        {done, summary}

      {:error, reason} ->
        {[], Map.merge(base, %{"jobs_in_window" => nil, "error" => inspect(reason)})}
    end
  end

  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    started = System.monotonic_time(:millisecond)
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      %{"mode" => "off"}
    else
      now = Keyword.get(opts, :now, DateTime.utc_now())

      events =
        Keyword.get_lazy(opts, :curiosity_events, fn ->
          safe(fn -> EventLog.recent(@curiosity_stream, @replay_window) end, [])
        end)

      topics = own_topics(events)
      voided = ReviewStanding.voided_jobs(events, :newest_first)
      standing_events = ReviewStanding.drop_voided_syncs(events, voided)
      standing_topics = if voided == %{}, do: topics, else: own_topics(standing_events)

      notebooks = Keyword.get_lazy(opts, :notebooks, &read_notebooks/0)
      expire_fn = Keyword.get(opts, :expire_fn, &ActorNotebook.expire/4)

      attempts =
        Keyword.get_lazy(opts, :goal_attempts, fn ->
          asked_goal_keys(DateTime.add(now, -@goal_retry_days * 86_400, :second))
        end)

      {goal_done, goal_summary} = sweep_goal_hints(mode, notebooks, attempts, now, expire_fn)
      goal_expired = if mode == :enact, do: goal_done, else: []
      notebooks = drop_expired(notebooks, goal_expired)

      settled = settled_verdicts(standing_topics, standing_events, notebooks)
      held = held_by_review(settled_verdicts(topics, events, notebooks), settled, voided)

      expired =
        if mode == :enact,
          do: enact(settled, expire_fn),
          else: []

      all_expired = goal_expired ++ expired

      notebooks =
        if all_expired != [] and not Keyword.has_key?(opts, :notebooks),
          do: read_notebooks(),
          else: drop_expired(notebooks, all_expired)

      reads_result =
        case Keyword.get_lazy(opts, :reads, fn ->
               reads(DateTime.add(now, -@read_window_days * 86_400, :second))
             end) do
          %{} = m -> {:ok, m}
          other -> other
        end

      {candidates, reads_error} =
        case reads_result do
          {:ok, reads} -> {candidates(notebooks, reads, now), nil}
          {:error, reason} -> {[], inspect(reason)}
        end

      blocked = cooldown_ids(topics, now, standing_topics)

      discards_voided =
        discards_voided(
          topics,
          events,
          MapSet.difference(cooldown_ids(topics, now), blocked),
          voided
        )

      eligible = Enum.reject(candidates, &MapSet.member?(blocked, &1.id))
      open_now = Enum.count(topics, &holds_slot?(&1, notebooks))
      slots = min(@max_topics_per_pass, max(@max_open_topics - open_now, 0))
      planned = plan_topics(eligible, slots)

      queued =
        if mode == :enact,
          do: queue(planned, Keyword.get(opts, :add_topic_fn, &CuriosityLoop.add_topic/1)),
          else: []

      planned_ids = planned |> Enum.flat_map(& &1.entries) |> MapSet.new(& &1.id)

      acted =
        if mode == :enact,
          do: %{"queued" => queued, "expired" => expired, "goal_key_expired" => goal_done},
          else: %{
            "would_queue" =>
              Enum.map(
                planned,
                &%{"title" => &1.title, "ids" => Enum.map(&1.entries, fn c -> c.id end)}
              ),
            "would_expire" =>
              Enum.map(settled, &Map.take(&1, ["actor", "id", "topic_id", "job_id"])),
            "would_expire_goal_key" => goal_done
          }

      payload =
        %{
          "mode" => to_string(mode),
          "thresholds" => %{
            "min_age_days" => @min_age_days,
            "read_window_days" => @read_window_days,
            "min_reads" => @min_reads,
            "max_topics_per_pass" => @max_topics_per_pass,
            "max_claims_per_topic" => @max_claims_per_topic,
            "max_open_topics" => @max_open_topics
          },
          "goal_key" => goal_summary,
          "held_by_review" => held,
          "discards_voided" => discards_voided,
          "reads_error" => reads_error,
          "entries_open" =>
            notebooks |> Map.values() |> List.flatten() |> Enum.count(&(&1["status"] == "open")),
          "candidates" => length(candidates),
          "in_cooldown" => length(candidates) - length(eligible),
          "open_topics" => open_now,
          "deferred" => Enum.count(eligible, &(not MapSet.member?(planned_ids, &1.id))),
          "sample" => candidates |> Enum.take(@sample) |> Enum.map(&describe/1),
          "duration_ms" => System.monotonic_time(:millisecond) - started
        }
        |> Map.merge(acted)

      safe(fn -> EventLog.append(@stream, "notebook_staleness_checked", payload) end, :ok)

      Logger.info(
        "[notebook_staleness] #{mode}: #{payload["candidates"]} candidate(s), deferred #{payload["deferred"]}, " <>
          "queued #{length(queued)}, expired #{length(expired)}, held by review #{length(held)}, goal-key #{length(goal_done)}" <>
          "#{if goal_summary["error"], do: " (goal-key skipped: #{goal_summary["error"]})", else: ""}#{if reads_error, do: " (reads unavailable: #{reads_error})", else: ""}"
      )

      payload
    end
  rescue
    e ->
      Logger.warning("[notebook_staleness] pass failed: #{Exception.message(e)}")
      %{"mode" => "error", "error" => Exception.message(e)}
  end

  @doc false
  def settled_verdicts(topics, events, notebooks) do
    jobs = verdict_jobs(events)
    owner = for {actor, entries} <- notebooks, e <- entries, into: %{}, do: {e["id"], actor}

    for t <- topics,
        c <- t["sub_claims"] || [],
        c["status"] == "keep",
        job = Map.get(jobs, {t["topic_id"], c["id"]}),
        is_binary(job),
        id <- c["referents"] || [],
        actor = Map.get(owner, id),
        is_binary(actor) do
      %{
        "actor" => actor,
        "id" => id,
        "topic_id" => t["topic_id"],
        "claim_id" => c["id"],
        "job_id" => job
      }
    end
    |> Enum.uniq_by(&{&1["actor"], &1["id"]})
  end

  defp verdict_jobs(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn
      %{
        type: "topic_updated",
        payload: %{"job_id" => job, "topic_id" => tid, "changes" => %{"sub_claims" => claims}}
      },
      acc
      when is_binary(job) and is_list(claims) ->
        Enum.reduce(claims, acc, fn
          %{"id" => cid, "status" => "keep"}, a -> Map.put(a, {tid, cid}, job)
          %{"id" => cid}, a -> Map.delete(a, {tid, cid})
          _, a -> a
        end)

      _, acc ->
        acc
    end)
  end

  @doc false
  def held_by_review(as_synced, standing, voided) do
    settled = MapSet.new(standing, &{&1["actor"], &1["id"]})

    for s <- as_synced,
        not MapSet.member?(settled, {s["actor"], s["id"]}),
        grade = Map.get(voided, s["job_id"]),
        is_binary(grade),
        do:
          s
          |> Map.take(["actor", "id", "topic_id", "claim_id", "job_id"])
          |> Map.put("grade", grade)
  end

  defp discards_voided(topics, events, released, voided) do
    if MapSet.size(released) == 0 do
      []
    else
      jobs = sync_jobs(events)

      for t <- topics,
          c <- t["sub_claims"] || [],
          c["status"] == "discard",
          job = Map.get(jobs, {t["topic_id"], c["id"]}),
          grade = Map.get(voided, job),
          is_binary(grade),
          id <- c["referents"] || [],
          MapSet.member?(released, id),
          do: %{
            "id" => id,
            "topic_id" => t["topic_id"],
            "claim_id" => c["id"],
            "job_id" => job,
            "grade" => grade
          }
    end
  end

  defp sync_jobs(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn
      %{
        type: "topic_updated",
        payload: %{"job_id" => job, "topic_id" => tid, "changes" => %{"sub_claims" => claims}}
      },
      acc
      when is_binary(job) and is_list(claims) ->
        Enum.reduce(claims, acc, fn
          %{"id" => cid}, a -> Map.put(a, {tid, cid}, job)
          _, a -> a
        end)

      _, acc ->
        acc
    end)
  end

  defp enact(settled, expire) do
    Enum.flat_map(settled, fn s ->
      note =
        "no longer current: judged by curiosity job #{s["job_id"]} on #{s["topic_id"]} " <>
          "(grounded KEEP on #{s["claim_id"]}); that job's close says why"

      case expire.(s["actor"], s["id"], note, %{by: @source, job_id: s["job_id"]}) do
        {:ok, _} -> [Map.take(s, ["actor", "id", "topic_id", "job_id"])]
        _ -> []
      end
    end)
  end

  defp drop_expired(notebooks, []), do: notebooks

  defp drop_expired(notebooks, expired) do
    gone = MapSet.new(expired, &{&1["actor"], &1["id"]})

    Map.new(notebooks, fn {a, es} ->
      {a, Enum.reject(es, &MapSet.member?(gone, {a, &1["id"]}))}
    end)
  end

  defp own_topics(events) do
    events
    |> CuriosityLoop.reconstruct_topics()
    |> Map.values()
    |> Enum.filter(&(&1["source"] == @source))
  end

  defp topic_open?(t), do: t["status"] not in ["resolved", "abandoned"]

  @doc false
  def holds_slot?(t, notebooks) do
    ids = for c <- t["sub_claims"] || [], id <- c["referents"] || [], do: id

    cond do
      not topic_open?(t) ->
        false

      ids == [] or notebooks == %{} ->
        true

      true ->
        live =
          for {_a, es} <- notebooks,
              e <- es,
              e["status"] == "open",
              into: MapSet.new(),
              do: e["id"]

        Enum.any?(ids, &MapSet.member?(live, &1))
    end
  end

  @doc false
  def cooldown_ids(topics, now, standing \\ nil) do
    recent = now |> DateTime.add(-@topic_cooldown_days * 86_400, :second) |> DateTime.to_iso8601()

    confirmed =
      now |> DateTime.add(-@confirmed_current_days * 86_400, :second) |> DateTime.to_iso8601()

    status =
      for t <- standing || topics,
          c <- t["sub_claims"] || [],
          into: %{},
          do: {{t["topic_id"], c["id"]}, c["status"]}

    for t <- topics,
        c <- t["sub_claims"] || [],
        added = to_string(t["added_at"]),
        topic_open?(t) or added >= recent or
          (Map.get(status, {t["topic_id"], c["id"]}) == "discard" and added >= confirmed),
        id <- c["referents"] || [],
        into: MapSet.new(),
        do: id
  end

  @doc false
  def plan_topics(_eligible, slots) when slots <= 0, do: []

  def plan_topics(eligible, slots) do
    eligible
    |> Enum.group_by(& &1.actor)
    |> Enum.sort_by(fn {_a, cs} -> -Enum.max_by(cs, & &1.reads).reads end)
    |> Enum.take(slots)
    |> Enum.map(fn {actor, cs} ->
      entries = Enum.take(cs, @max_claims_per_topic)
      %{actor: actor, entries: entries, title: topic_title(actor, entries)}
    end)
  end

  defp queue(planned, add_topic) do
    Enum.flat_map(planned, fn %{title: title, entries: entries} ->
      claims =
        entries
        |> Enum.with_index(1)
        |> Enum.map(fn {c, i} ->
          %{
            "id" => "ns-#{i}",
            "status" => "open",
            "kind" => "checkable",
            "referents" => [c.id],
            "instrument" => "notebook",
            "text" => claim_text(c)
          }
        end)

      case add_topic.(%{title: title, source: @source, priority: 1, sub_claims: claims}) do
        {:ok, topic_id} -> [%{"topic_id" => topic_id, "ids" => Enum.map(entries, & &1.id)}]
        _ -> []
      end
    end)
  end

  defp topic_title(actor, entries),
    do:
      "Notebook staleness: #{actor}'s #{Enum.map_join(entries, ", ", & &1.id)} may no longer be current"

  @doc false
  def claim_text(c) do
    origin = if is_binary(c.job_id) and c.job_id != "", do: " by #{c.job_id}", else: ""

    "Notebook entry #{c.id} in #{c.actor}'s notebook no longer holds today. " <>
      "It is a #{c.kind}, written #{String.slice(to_string(c.at), 0, 10)}#{origin}, and was put in front of " <>
      "#{c.reads} of #{c.actor}'s jobs in the last #{@read_window_days} days as part of their memory. " <>
      "Its text: \"#{quote_text(c.text)}\". " <>
      "Read it with notebook action=read id=#{c.id} actor=#{c.actor} (and job_record get on any job it names), then check " <>
      "what it says against the record as it stands today. It no longer holds if what it states about the " <>
      "system, a job, a conversation or a pending task has moved on, so a job reading it now would be misled. " <>
      "A lesson about how to work that still applies holds, however old the incident it cites. " <>
      "You cannot resolve, retract or expire another actor's entry, so do not try: your verdict is what acts. " <>
      "KEEP if it no longer holds (it is then expired, citing this job — say in your close what changed), " <>
      "DISCARD if it still holds, GENUINELY_OPEN if you could not check."
  end

  defp quote_text(text) do
    if String.length(text) > @quote_clip,
      do: String.slice(text, 0, @quote_clip) <> " …[clipped; read the whole entry]",
      else: text
  end

  defp describe(c) do
    %{
      "actor" => c.actor,
      "id" => c.id,
      "kind" => c.kind,
      "age_days" => c.age_days,
      "reads" => c.reads,
      "text" => String.slice(c.text, 0, 120)
    }
  end

  defp read_notebooks do
    safe(fn -> ActorNotebook.actors_with_notebooks() end, [])
    |> Map.new(fn actor -> {actor, safe(fn -> ActorNotebook.entries(actor) end, [])} end)
  end

  defp age_days(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> div(DateTime.diff(now, dt, :second), 86_400)
      _ -> nil
    end
  end

  defp age_days(_, _), do: nil

  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
