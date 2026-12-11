# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.SelfReview do
  @moduledoc """
  Builds a periodic self-review for each specialist actor from its own activity over the last
  14 days. It groups job, trace, gap, routine and change events into evidence items, such as
  repeated tool failures, reports sent back and unconfirmed completions, and renders a bounded
  card where each line names its source record. An actor is due when its evidence reaches the
  threshold, is outside cooldown and has evidence not already reported. In observe mode it
  records would-open events only; in enact mode it opens or recurs a self_review trace, at
  most two actors per tick. Mode off disables the pass.
  - tick/1 runs one pass and returns a summary of counts.
  - card/2 builds the evidence card for one actor.
  """

  require Logger

  alias Crane.Evolution
  alias Crane.Evolution.FixFamilies

  @days 14
  @per_tick 2
  @read_limit 20_000
  @card_max 3_000
  @line_clip 240
  @per_kind 6
  @keys_kept 60
  @never ~w(steward engineer operator orchestrator telegram_operator)

  def card_max, do: @card_max

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    case Keyword.get_lazy(opts, :mode, &Evolution.mode/0) do
      :off -> %{disabled: "evolution_mode off"}
      mode -> run(mode, opts)
    end
  rescue
    e ->
      Logger.warning("[self_review] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason -> %{examined: 0, error: "exit: #{inspect(reason) |> String.slice(0, 200)}"}
  end

  defp run(mode, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    p = Keyword.get_lazy(opts, :params, &Evolution.params/0)
    since = DateTime.add(now, -@days, :day)

    with {:window, {:ok, %{jobs: jobs} = w}} <-
           {:window,
            Keyword.get(opts, :window_fn, &FixFamilies.read_window/2).(since, @read_limit)},
         {:traces, {:ok, trace_rows}} <-
           {:traces,
            Keyword.get(opts, :trace_rows_fn, fn -> fetch(Crane.Trace.stream(), @read_limit) end).()},
         {:own, {:ok, own_rows}} <-
           {:own, Keyword.get(opts, :own_rows_fn, fn -> fetch(Evolution.stream(), 5_000) end).()} do
      actors = Keyword.get(opts, :actors_fn, &default_actors/0).()
      gaps = soft(Keyword.get(opts, :gaps_fn, fn -> fetch("improvement:gaps", 5_000) end))

      routines =
        soft(
          Keyword.get(opts, :routines_fn, fn ->
            fetch(Crane.Improvement.RoutineShapes.stream(), 2_000)
          end)
        )

      changes_fn = Keyword.get(opts, :changes_fn, &default_changes/1)
      open_fn = Keyword.get(opts, :open_fn, &Crane.Trace.open/2)
      append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
      open_now = Keyword.get(opts, :open_traces_fn, &default_open/0).()

      ctx = %{
        since: since,
        now: now,
        jobs: jobs |> Enum.reject(&(&1.scope == "probe")) |> Enum.group_by(& &1.actor),
        trace_rows: Enum.filter(trace_rows, &after?(&1, since)),
        gaps: gaps,
        routines: routines,
        changes_fn: changes_fn,
        locate_fn: Keyword.get(opts, :locate_fn, &FixFamilies.locate/1),
        tool_known_fn: Keyword.get(opts, :tool_known_fn, &default_tool_known?/1),
        capped: Map.get(w, :capped, false)
      }

      cooldown_from = DateTime.add(now, -p.self_review_cooldown_days, :day)
      closed_recently = closed_since(trace_rows, cooldown_from)
      open_keys = MapSet.new(open_now, &field(&1, :key))
      last_keys = last_opened_keys(own_rows)

      cards = Enum.map(actors, &card(&1, ctx))

      {due, cooling, unchanged} =
        Enum.reduce(cards, {[], 0, 0}, fn c, {due, cooling, unchanged} ->
          new_keys =
            MapSet.difference(MapSet.new(c.keys), MapSet.new(Map.get(last_keys, c.actor, [])))

          cond do
            length(c.keys) < p.self_review_threshold ->
              {due, cooling, unchanged}

            MapSet.member?(closed_recently, c.actor) ->
              {due, cooling + 1, unchanged}

            MapSet.member?(open_keys, c.actor) and MapSet.size(new_keys) == 0 ->
              {due, cooling, unchanged + 1}

            not MapSet.member?(open_keys, c.actor) and Map.has_key?(last_keys, c.actor) and
              MapSet.size(new_keys) == 0 and mode == :observe ->
              {due, cooling, unchanged + 1}

            true ->
              {[c | due], cooling, unchanged}
          end
        end)

      due = Enum.sort_by(due, &{-length(&1.keys), &1.actor})
      {act, capped} = Enum.split(due, @per_tick)

      results = Enum.map(act, &act_on(mode, &1, p, open_fn, append))

      %{
        examined: length(actors),
        jobs_read: length(jobs),
        window_short: ctx.capped,
        over_threshold: length(due) + cooling + unchanged,
        opened: Enum.count(results, &(&1 == :opened)),
        recurred: Enum.count(results, &(&1 == :recurred)),
        observed: Enum.count(results, &(&1 == :observed)),
        failed: Enum.count(results, &(&1 == :failed)),
        cooling: cooling,
        unchanged: unchanged,
        capped: length(capped)
      }
    else
      {step, {:error, reason}} ->
        Logger.warning(
          "[self_review] #{step} read failed: #{inspect(reason) |> String.slice(0, 200)}"
        )

        %{examined: 0, error: "#{step} read failed: #{inspect(reason) |> String.slice(0, 200)}"}

      {step, other} ->
        %{examined: 0, error: "#{step} read returned #{inspect(other) |> String.slice(0, 200)}"}
    end
  end

  defp act_on(mode, c, p, open_fn, append) do
    row = %{
      "actor" => c.actor,
      "items" => length(c.keys),
      "threshold" => p.self_review_threshold,
      "evidence_keys" => Enum.take(c.keys, @keys_kept),
      "card" => c.text,
      "pathway" => "inside_out"
    }

    case mode do
      :observe ->
        append.(Evolution.stream(), "self_review_would_open", row)
        :observed

      :enact ->
        attrs = %{
          key: c.actor,
          candidates: [c.actor],
          text: c.text,
          written_by: "self_review",
          source: %{
            "type" => "self_review",
            "items" => length(c.keys),
            "window_days" => @days,
            "pathway" => "inside_out"
          }
        }

        case open_fn.("self_review", attrs) do
          {:ok, t, how} when how in [:opened, :recurred] ->
            append.(
              Evolution.stream(),
              "self_review_opened",
              Map.merge(row, %{"trace_id" => field(t, :id), "how" => to_string(how)})
            )

            how

          other ->
            Logger.info(
              "[self_review] #{c.actor}: trace not opened: #{inspect(other) |> String.slice(0, 200)}"
            )

            :failed
        end
    end
  end

  @spec card(String.t(), map()) :: map()
  def card(actor, ctx) do
    jobs = Map.get(ctx.jobs, actor, [])

    families =
      FixFamilies.measure(jobs, locate_fn: ctx.locate_fn, cache: %{})
      |> Map.fetch!(:families)
      |> Enum.filter(fn {_k, d} -> d.n >= 2 end)
      |> Enum.sort_by(fn {k, d} -> {-d.n, k} end)
      |> Enum.map(fn {k, d} ->
        {class, _} = FixFamilies.classify(d)
        tool = tool_name(d.tool, Map.get(ctx, :tool_known_fn, &default_tool_known?/1))

        at =
          case Regex.run(~r/\A[a-z0-9_]{1,40}@([A-Za-z0-9_\/.\-]{1,120}:\d{1,6})\z/, to_string(k)) do
            [_, loc] -> " at #{loc}"
            _ -> ""
          end

        {"family:" <> k,
         "tool failure #{tool} (error class #{FixFamilies.error_class(d.fc)}, #{class})#{at}: #{d.n} failures in #{MapSet.size(d.jobs)} of your jobs (#{d.job_ids |> Enum.map(&job_id/1) |> Enum.join(", ")}); the next call of the tool succeeded #{d.rep} of #{d.n} times"}
      end)

    reworks =
      for j <- jobs,
          j.reworks > 0,
          do:
            {"rework:" <> j.job_id,
             "report sent back: #{job_id(j.job_id)} — its done report was contradicted by the job's own record (#{j.reworks} report_rework row(s))"}

    capped =
      for j <- jobs,
          FixFamilies.step_capped?(j),
          do:
            {"cap:" <> j.job_id,
             "step cap: #{job_id(j.job_id)} used all #{j.max_steps} of its steps"}

    unverified =
      case ctx.gaps do
        {:ok, events} ->
          for %{
                type: "gap_detected",
                payload: %{"gap_type" => "unverified_completion", "actor_id" => ^actor} = g
              } = e <- events,
              after?(e, ctx.since),
              uniq: true,
              do:
                {"unverified:" <> to_string(g["detecting_job"]),
                 "completion not confirmed: #{job_id(g["detecting_job"])} — the verification gate found no fresh evidence of it"}

        {:not_read, _} ->
          []
      end

    no_effect =
      for %{
            type: "trace_activation_ended",
            payload: %{"actor" => ^actor, "outcome" => "no_effect"} = r
          } <- ctx.trace_rows,
          uniq: true,
          do:
            {"no_effect:#{r["trace_id"]}:#{r["job_id"]}",
             "activation with no effect: #{job_id(r["job_id"])} on trace #{closed(r["trace_id"], 60)} (kind #{closed(r["kind"], 40)})"}

    routines =
      case ctx.routines do
        {:ok, events} ->
          events
          |> Enum.filter(
            &(&1.type == "routine_shape_observed" and after?(&1, ctx.since) and
                own_caller?(&1.payload["caller"], actor))
          )
          |> Enum.uniq_by(& &1.payload["key"])
          |> Enum.map(fn %{payload: r} ->
            {"routine:" <> to_string(r["key"]),
             "recurring routine #{closed(r["key"], 80)} on #{int(r["days"])} days (~#{int(r["mean_llm_calls"])} model calls a job)"}
          end)

        {:not_read, _} ->
          []
      end

    dissents =
      case safe_changes(ctx.changes_fn, actor) do
        {:ok, list} ->
          for c <- list,
              field(c, :status) |> to_string() == "rejected" or
                List.wrap(field(c, :dissents)) != [] do
            n = length(List.wrap(field(c, :dissents)))

            {"dissent:#{field(c, :id)}",
             "your change #{closed(field(c, :id), 60)} (#{closed(field(c, :door), 20)} door) is #{closed(field(c, :status), 20)}#{if n > 0, do: " with #{n} dissent(s)", else: ""}"}
          end

        {:error, _} ->
          []
      end

    groups = [
      {"Tool failures you met more than once", families},
      {"Reports sent back", reworks},
      {"Completions the verification gate did not confirm", unverified, ctx.gaps},
      {"Jobs that ended at the step cap", capped},
      {"Your activations that ended with no effect", no_effect},
      {"Your recurring routines", routines, ctx.routines},
      {"Your changes rejected or dissented", dissents}
    ]

    keys =
      groups |> Enum.flat_map(fn g -> elem(g, 1) end) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    %{actor: actor, keys: keys, text: render(actor, groups, length(keys))}
  end

  defp closed(v, n),
    do:
      v
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_:.\/\-]/, "")
      |> String.slice(0, n)

  defp job_id(v),
    do: v |> to_string() |> String.replace(~r/[^a-z0-9\-]/, "") |> String.slice(0, 40)

  defp int(n) when is_number(n), do: round(n)
  defp int(_), do: "?"

  defp tool_name(tool, known_fn) do
    t =
      tool
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_]/, "")
      |> String.slice(0, 40)

    if t != "" and safe_known?(known_fn, t), do: t, else: "an unregistered tool"
  end

  defp safe_known?(fun, t) do
    fun.(t) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  def default_tool_known?(name),
    do: Crane.ExpertiseDirectoryServer.resolve_tool_module(name) != nil

  defp own_caller?(caller, actor) when is_binary(caller),
    do: String.ends_with?(caller, "/" <> actor)

  defp own_caller?(_, _), do: false

  @endings """
  What you may do now (one of these, then end):
  If a note to yourself would have prevented one of these: `evolve door=role product={…}`.
  If one section of your soul is wrong or missing a rule: `evolve door=soul product={…}`.
  If you want to test a change on your own next jobs before keeping it: `evolve door=experiment product={…}`.
  If the same steps recur and could be a script others run: `evolve door=script product={…}`.
  If none of these would have helped: `claim_trace action=release found_nothing=true note=<why>`.
  The evolve tool's refusal names any field a product is missing.
  """

  @doc false
  def endings, do: @endings

  defp render(actor, groups, total) do
    head =
      "Self-review for #{actor}: what your own record of the last #{@days} days shows. The runtime wrote this from the event store; every line names its record. " <>
        "#{total} evidence item(s).\n"

    budget = @card_max - String.length(head) - String.length(@endings) - 80

    {lines, _n} =
      Enum.flat_map_reduce(groups, 0, fn g, n ->
        {title, items} = {elem(g, 0), elem(g, 1)}
        nr = if tuple_size(g) == 3, do: elem(g, 2), else: nil

        case {items, nr} do
          {[], {:not_read, why}} ->
            {[
               "#{title}: UNREAD (#{String.slice(inspect(why), 0, 80)}); this says nothing about whether there were any."
             ], n}

          {[], _} ->
            {[], n}

          _ ->
            shown = Enum.take(items, @per_kind)

            numbered =
              shown
              |> Enum.with_index(n + 1)
              |> Enum.map(fn {{_k, t}, i} -> clip("E#{i} #{t}", @line_clip) end)

            more =
              if length(items) > @per_kind,
                do: ["  (#{length(items) - @per_kind} more of this kind not listed)"],
                else: []

            {["#{title}:" | numbered] ++ more, n + length(shown)}
        end
      end)

    {kept, _} =
      Enum.reduce_while(lines, {[], 0}, fn l, {acc, used} ->
        len = String.length(l) + 1
        if used + len <= budget, do: {:cont, {[l | acc], used + len}}, else: {:halt, {acc, used}}
      end)

    kept = Enum.reverse(kept)

    cut =
      if length(kept) < length(lines),
        do:
          "[card cut at #{@card_max} chars: #{length(lines) - length(kept)} more evidence line(s) not shown]\n",
        else: ""

    String.slice(head <> cut <> Enum.join(kept, "\n") <> "\n\n" <> @endings, 0, @card_max)
  end

  defp closed_since(rows, from) do
    for %{type: "trace_closed", payload: %{"kind" => "self_review", "key" => k}} = e <- rows,
        after?(e, from),
        into: MapSet.new(),
        do: k
  end

  defp last_opened_keys(rows) do
    rows
    |> Enum.filter(&(&1.type in ["self_review_opened", "self_review_would_open"]))
    |> Enum.reduce(%{}, fn %{payload: p}, acc ->
      Map.put_new(acc, p["actor"], List.wrap(p["evidence_keys"]))
    end)
  end

  defp soft(fun) do
    case fun.() do
      {:ok, ev} -> {:ok, ev}
      {:error, r} -> {:not_read, r}
      other -> {:not_read, other}
    end
  rescue
    e -> {:not_read, Exception.message(e)}
  catch
    :exit, r -> {:not_read, r}
  end

  defp safe_changes(fun, actor) do
    fun.(actor)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, r}
  end

  defp fetch(stream, limit) do
    case Crane.EventLog.fetch(stream, limit) do
      {:ok, events, _} -> {:ok, events}
      {:error, r} -> {:error, r}
    end
  end

  @doc false
  def default_actors do
    Crane.ExpertiseDirectoryServer.list_actors()
    |> Enum.filter(fn %{id: id, agency_level: a, status: s} ->
      is_integer(a) and a >= 1 and id not in @never and
        to_string(s) not in ["retired", "archived", "disabled"] and
        Crane.ExpertiseDirectoryServer.get_soul(id) |> field(:type) |> to_string() == "specialist"
    end)
    |> Enum.map(& &1.id)
  end

  defp default_open do
    if Crane.Trace.active?(), do: Crane.Trace.Router.list_open("self_review"), else: []
  end

  defp default_changes(actor) do
    if function_exported?(Crane.Evolution.Ledger, :list, 1),
      do: {:ok, Crane.Evolution.Ledger.list(%{by: actor})},
      else: {:error, :not_built}
  end

  defp field(m, key) when is_map(m), do: Map.get(m, key, Map.get(m, Atom.to_string(key)))
  defp field(_, _), do: nil

  defp clip(t, n), do: if(String.length(t) > n, do: String.slice(t, 0, n - 1) <> "…", else: t)

  defp after?(%{at: %DateTime{} = at}, cutoff), do: DateTime.compare(at, cutoff) == :gt

  defp after?(%{at: %NaiveDateTime{} = at}, cutoff),
    do: after?(%{at: DateTime.from_naive!(at, "Etc/UTC")}, cutoff)

  defp after?(%{at: at}, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> after?(%{at: dt}, cutoff)
      _ -> false
    end
  end

  defp after?(_, _), do: false
end
