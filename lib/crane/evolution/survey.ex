# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Survey do
  @moduledoc """
  Builds a point-in-time snapshot of the inputs an evolution pass reasons over. Each section
  is read independently, and one that raises or exits is recorded as not_read with a reason
  instead of failing the snapshot. Trace entries from external origins have their keys
  replaced by a hash and their text withheld. Open traces are flagged as stuck when their
  stimulus is high and they show repeated attempts or re-offers without activation. The module
  owns the snapshot shape and its bounds on row counts and text length.
  - snapshot/1 assembles the sections and assigns ids
  - digest/1 renders the snapshot as text up to digest_max characters
  - reduce_key/1 hashes a trace key for external origins
  - withheld/0 returns the placeholder used in place of open-channel text
  """

  require Logger

  alias Crane.Evolution.FixFamilies

  @text_clip 200
  @max_traces 30
  @max_changes 20
  @max_rows 15
  @trace_rows_read 20_000
  @fix_days 28
  @fix_read_limit 20_000
  @rows_days 14
  @digest_max 6_000
  @row_text_clip 260

  @withheld "[text withheld: open-channel origin]"

  def withheld, do: @withheld

  @spec reduce_key(term()) :: String.t()
  def reduce_key(key) do
    "ext-" <>
      (:crypto.hash(:sha256, to_string(key)) |> Base.encode16(case: :lower) |> binary_part(0, 10))
  end

  def digest_max, do: @digest_max

  @spec snapshot(keyword()) :: map()
  def snapshot(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with_ids(%{
      "at" => DateTime.to_iso8601(now),
      "traces" => section("traces", fn -> traces(opts, now) end),
      "fix_families" => section("fix_families", fn -> fix_families(opts, now) end),
      "changes" => section("changes", fn -> changes(opts, now) end),
      "forms" => section("forms", fn -> forms(opts) end),
      "experiments" => section("experiments", fn -> experiments(opts) end),
      "build_items" => section("build_items", fn -> build_items(opts) end),
      "spend" => section("spend", fn -> spend(opts, now) end),
      "allowance" => section("allowance", fn -> allowance(opts) end)
    })
  end

  defp section(name, fun) do
    case fun.() do
      {:ok, %{} = s} -> Map.put(s, "status", "ok")
      {:error, reason} -> not_read_section(reason)
      other -> not_read_section({:unexpected, other})
    end
  rescue
    e ->
      Crane.FailSoft.record("evolution_survey.#{name}", e)
      not_read_section(Exception.message(e))
  catch
    :exit, reason ->
      Crane.FailSoft.record("evolution_survey.#{name}", {:exit, reason})
      not_read_section({:exit, reason})
  end

  defp not_read_section(reason) when is_binary(reason),
    do: %{"status" => "not_read", "reason" => String.slice(reason, 0, 300)}

  defp not_read_section(reason),
    do: not_read_section(inspect(reason, limit: 20, printable_limit: 200))

  defp traces(opts, now) do
    with {:ok, open} <- Keyword.get(opts, :traces_fn, &default_open_traces/0).(),
         {:ok, events} <- Keyword.get(opts, :trace_rows_fn, &default_trace_rows/0).() do
      cutoff = DateTime.add(now, -@rows_days, :day)
      recent = Enum.filter(events, &after?(&1, cutoff))
      delta = Crane.Trace.params().delta

      reoffers = count_by(recent, ["activation_offered", "would_activate"])
      activated = count_by(recent, ["trace_activated"])

      orphaned =
        for %{type: "trace_orphaned", payload: p} = e <- recent,
            do: %{
              "trace_id" => p["trace_id"],
              "kind" => p["kind"],
              "key" => p["key"],
              "reason" => p["reason"],
              "at" => iso(e.at)
            }

      orphan_ids = MapSet.new(orphaned, & &1["trace_id"])

      {kept, left_out} =
        Enum.split_with(open, fn t ->
          not truthy(field(t, :probe)) and field(t, :kind) != "self_review"
        end)

      rows =
        kept
        |> Enum.map(fn t ->
          id = field(t, :id)
          s = safe_stimulus(t, now)

          attempted =
            List.wrap(field(t, :attempted))
            |> Enum.map(&%{"actor" => field(&1, :actor), "outcome" => field(&1, :outcome)})

          re = Map.get(reoffers, id, 0)
          origin = Crane.Trace.origin(t)
          external? = origin == "external"

          %{
            "trace_id" => id,
            "kind" => field(t, :kind),
            "key" => if(external?, do: reduce_key(field(t, :key)), else: field(t, :key)),
            "text" => if(external?, do: @withheld, else: clip(field(t, :text), @text_clip)),
            "s" => Float.round(s * 1.0, 1),
            "age_hours" => Float.round(Crane.Trace.open_hours(atomize(t), now) * 1.0, 1),
            "recurrences" => field(t, :recurrences) || 0,
            "attempted" => attempted,
            "held_by" => field(t, :claimed_by),
            "origin" => origin,
            "reoffers_14d" => re,
            "activations_14d" => Map.get(activated, id, 0),
            "stuck" =>
              s >= 4 * delta and
                (length(attempted) >= 3 or (re >= 5 and Map.get(activated, id, 0) == 0)),
            "orphaned" => MapSet.member?(orphan_ids, id)
          }
        end)
        |> Enum.sort_by(&{-&1["s"], &1["trace_id"]})

      shown = Enum.take(rows, @max_traces)

      {:ok,
       %{
         "rows" => shown,
         "orphaned" => orphaned,
         "open" => length(open),
         "left_out" => %{
           "probe" => Enum.count(left_out, &truthy(field(&1, :probe))),
           "self_review" =>
             Enum.count(
               left_out,
               &(field(&1, :kind) == "self_review" and not truthy(field(&1, :probe)))
             )
         },
         "cut" => max(length(rows) - @max_traces, 0),
         "stuck" => Enum.count(rows, & &1["stuck"]),
         "trace_rows_read" => length(events),
         "trace_rows_short" =>
           length(events) >= @trace_rows_read and not older_than?(events, cutoff),
         "population" =>
           "#{length(open)} open traces in the router's projection; re-offers and orphans from the newest #{length(events)} governance:traces rows" <>
             if(length(events) >= @trace_rows_read and not older_than?(events, cutoff),
               do:
                 " (the read filled its bound before reaching #{@rows_days} days back: re-offer counts are low)",
               else: " (#{@rows_days} days)"
             )
       }}
    end
  end

  defp count_by(events, types) do
    Enum.reduce(events, %{}, fn
      %{type: t, payload: %{"trace_id" => id}}, acc when is_binary(id) ->
        if t in types, do: Map.update(acc, id, 1, &(&1 + 1)), else: acc

      _, acc ->
        acc
    end)
  end

  defp older_than?(events, cutoff), do: Enum.any?(events, &(not after?(&1, cutoff)))

  defp safe_stimulus(t, now) do
    Crane.Trace.stimulus(atomize(t), now)
  rescue
    e ->
      Crane.FailSoft.record("evolution_survey.safe_stimulus", e)
      0.0
  end

  defp atomize(t) do
    %{
      recurrences: field(t, :recurrences) || 0,
      waiting_on: List.wrap(field(t, :waiting_on)),
      opened_at: field(t, :opened_at)
    }
  end

  defp default_open_traces do
    cond do
      not Crane.Trace.active?() -> {:error, "trace_mode is off: the router holds no projection"}
      Process.whereis(Crane.Trace.Router) == nil -> {:error, "Crane.Trace.Router is not running"}
      true -> {:ok, Crane.Trace.Router.list_open()}
    end
  end

  defp default_trace_rows do
    case Crane.EventLog.fetch(Crane.Trace.stream(), @trace_rows_read) do
      {:ok, events, _} -> {:ok, events}
      {:error, r} -> {:error, r}
    end
  end

  defp fix_families(opts, now) do
    since = DateTime.add(now, -@fix_days, :day)
    read = Keyword.get(opts, :fix_window_fn, &FixFamilies.read_window/2)

    case read.(since, @fix_read_limit) do
      {:ok, %{jobs: jobs} = w} ->
        m = FixFamilies.measure(jobs, Keyword.take(opts, [:locate_fn, :cache]))
        ranked = FixFamilies.rank(m, @fix_days)

        {:ok,
         %{
           "rows" => Enum.map(ranked.rows, &(&1 |> stringify() |> withhold_family())),
           "days" => @fix_days,
           "failed_results" => m.total,
           "jobs_read" => length(jobs),
           "jobs_with_failures" => m.jobs_with_failures,
           "families_over_bar" => ranked.considered,
           "cut" => ranked.dropped,
           "capped" => Map.get(w, :capped, false),
           "population" =>
             "#{m.total} failed tool results in #{m.jobs_with_failures} of #{length(jobs)} non-probe jobs asked in #{@fix_days} days" <>
               if(Map.get(w, :capped),
                 do: " (the read filled its #{@fix_read_limit}-job bound: older jobs not read)",
                 else: ""
               )
         }}

      {:error, r} ->
        {:error, r}
    end
  end

  defp withhold_family(%{"origin" => "external"} = r) do
    if located_registered?(r) do
      %{r | "error" => @withheld, "origin" => "internal"} |> Map.put("met_on_open_channel", true)
    else
      %{r | "error" => @withheld, "key" => reduce_key(r["key"])}
    end
  end

  defp withhold_family(r), do: r

  @located_key ~r/\A([a-z0-9_]{1,40})@[A-Za-z0-9_\/.\-]{1,120}:\d{1,6}\z/

  defp located_registered?(r) do
    case Regex.run(@located_key, to_string(r["key"])) do
      [_, tool] -> Crane.ExpertiseDirectoryServer.resolve_tool_module(tool) != nil
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @non_terminal ~w(proposed deciding passed enacted)
  defp decided_by(c) do
    decision = field(c, :decision)
    door = to_string(field(c, :door))
    workshop = field(c, :workshop)
    seat = field(c, :adversarial_seat)
    signers = List.wrap(field(c, :signers))

    cond do
      is_binary(field(c, :decided_by)) ->
        field(c, :decided_by)

      is_map(decision) and is_binary(field(decision, :id)) ->
        "#{field(decision, :kind)} #{field(decision, :id)}"

      is_binary(workshop) and is_binary(seat) and seat in signers ->
        "workshop #{workshop} (its adversarial seat, #{seat}, found it sound)"

      is_binary(workshop) ->
        "workshop #{workshop}"

      door == "close" ->
        "the plane's closer (#{field(c, :by)})"

      door in ["role", "experiment"] ->
        "its own author (#{field(c, :by)}): the change is the actor's own to make"

      true ->
        nil
    end
  end

  defp changes(opts, now) do
    case Keyword.get(opts, :changes_fn, &default_changes/0).() do
      {:ok, list} ->
        week = DateTime.add(now, -7, :day)
        rows = Enum.map(list, &change_row/1)

        in_flight = Enum.filter(rows, &(&1["status"] in @non_terminal))

        verified =
          Enum.filter(rows, fn r ->
            r["status"] in ["verified", "read_back"] and
              (r["at"] == nil or after?(%{at: r["at"]}, week))
          end)

        listed = Enum.take(in_flight ++ verified, @max_changes)

        {:ok,
         %{
           "rows" => listed,
           "in_flight" => length(in_flight),
           "verified_7d" => length(verified),
           "readbacks_owed" => Enum.count(rows, &(&1["status"] == "verified")),
           "readbacks_done" => Enum.count(rows, &(&1["status"] == "read_back")),
           "by_status" => Enum.frequencies_by(rows, & &1["status"]),
           "cut" => max(length(in_flight) + length(verified) - @max_changes, 0),
           "population" => "#{length(rows)} changes on the evolution ledger"
         }}

      {:error, r} ->
        {:error, r}
    end
  end

  defp change_row(c) do
    status = to_string(field(c, :status) || "unknown")

    %{
      "change_id" => field(c, :id),
      "door" => field(c, :door),
      "status" => status,
      "pathway" => field(c, :pathway) && to_string(field(c, :pathway)),
      "by" => field(c, :by) || field(c, :proposer),
      "trace" => field(c, :trace) || field(c, :trace_id),
      "workshop" => field(c, :workshop),
      "decided_by" => decided_by(c),
      "readback" => field(c, :readback),
      "waits_on" => field(c, :waits_on) || waits_on(status),
      "at" => field(c, :updated_at) || field(c, :verified_at) || field(c, :at)
    }
  end

  defp waits_on("proposed"), do: "its door to open the decision"
  defp waits_on("deciding"), do: "the decision"
  defp waits_on("passed"), do: "enactment by the runtime"
  defp waits_on("enacted"), do: "verification of the artefact"
  defp waits_on("verified"), do: "its readback"
  defp waits_on(_), do: nil

  defp default_changes do
    with {:stream, {:ok, _, _}} <- {:stream, Crane.EventLog.fetch(Crane.Evolution.stream(), 1)},
         true <-
           Code.ensure_loaded?(Crane.Evolution.Ledger) and
             function_exported?(Crane.Evolution.Ledger, :list, 1) do
      {:ok, Crane.Evolution.Ledger.list(%{})}
    else
      {:stream, {:error, r}} ->
        {:error,
         "the evolution:changes stream could not be read: #{inspect(r) |> String.slice(0, 200)}"}

      false ->
        {:error, "Crane.Evolution.Ledger.list/1 is not in this build"}
    end
  end

  defp forms(opts) do
    case Keyword.get(opts, :forms_fn, &default_forms/0).() do
      {:ok, rows} ->
        listed = Enum.take(rows, @max_rows)

        {:ok,
         %{
           "rows" => listed,
           "cut" => max(length(rows) - @max_rows, 0),
           "population" =>
             "#{length(rows)} embedded routine forms; counts are cases since each form's newest embed"
         }}

      {:error, r} ->
        {:error, r}
    end
  end

  defp default_forms do
    alias Crane.Improvement.RoutineForm

    case Crane.EventLog.fetch(RoutineForm.stream(), RoutineForm.params().ledger_read) do
      {:ok, events, _} ->
        st = events |> Enum.sort_by(&(&1[:id] || 0)) |> RoutineForm.fold()

        rows =
          for {{key, kind}, form} <- st.forms, field(form, :form) not in [nil, "agentic"] do
            cov =
              RoutineForm.coverage_of(
                Map.get(st.outcomes, {key, kind}) ||
                  %{applied_jobs: MapSet.new(), escalated_jobs: %{}, fault_jobs: MapSet.new()}
              )

            %{
              "key" => key,
              "kind" => kind,
              "since" => iso(field(form, :since)),
              "applied" => cov.applied,
              "covered" => cov.covered,
              "escalated" => cov.escalated,
              "faults" => cov.faults
            }
          end

        {:ok, Enum.sort_by(rows, &{-&1["faults"], &1["key"]})}

      {:error, r} ->
        {:error, r}
    end
  end

  defp experiments(opts) do
    case Keyword.get(opts, :experiments_fn, &default_experiments/0).() do
      {:ok, rows} ->
        {:ok,
         %{
           "rows" => Enum.take(rows, @max_rows),
           "cut" => max(length(rows) - @max_rows, 0),
           "population" => "#{length(rows)} open experiments on the ledger"
         }}

      {:error, r} ->
        {:error, r}
    end
  end

  defp default_experiments do
    case Crane.Experiment.current() do
      {:ok, ledger} ->
        rows =
          for {id, x} <- ledger, field(x, :status) == "open" do
            design = field(x, :design) || %{}
            readout = field(x, :last_readout)

            arms =
              case readout && (field(readout, :arms) || field(readout, :n_by_arm)) do
                %{} = a ->
                  Map.new(a, fn {arm, v} ->
                    {to_string(arm), (is_map(v) && (field(v, :n) || field(v, :units))) || v}
                  end)

                _ ->
                  nil
              end

            %{
              "experiment_id" => id,
              "readout_by" => design["readout_by"],
              "arms" => arms,
              "hypothesis" => clip(design["hypothesis"], 160)
            }
          end

        {:ok, Enum.sort_by(rows, & &1["experiment_id"])}

      {:error, r} ->
        {:error, r}
    end
  end

  @build_prefixes ["audit-followup:", "gap-triage"]

  defp build_items(opts) do
    case Keyword.get(opts, :board_fn, &default_board/0).() do
      {:ok, items} ->
        rows =
          items
          |> Enum.filter(fn i ->
            i["addressee"] in Crane.Principals.all() and is_binary(i["source_id"]) and
              Enum.any?(@build_prefixes, &String.starts_with?(i["source_id"], &1)) and
              not Crane.AddressBoard.terminal_status?(i["status"])
          end)
          |> Enum.sort_by(&to_string(&1["created"] || &1["id"]))
          |> Enum.map(fn i ->
            origin = if i["origin"] in Crane.Trace.origins(), do: i["origin"], else: "external"

            %{
              "item_id" => i["id"],
              "source_id" =>
                if(origin == "external", do: reduce_key(i["source_id"]), else: i["source_id"]),
              "title" => if(origin == "external", do: @withheld, else: clip(i["title"], 200)),
              "created" => i["created"],
              "origin" => origin
            }
          end)

        {:ok,
         %{
           "rows" => Enum.take(rows, @max_rows),
           "open" => length(rows),
           "cut" => max(length(rows) - @max_rows, 0),
           "population" =>
             "#{length(rows)} open board items addressed to engineer from the audit follow-up or gap triage"
         }}

      {:error, r} ->
        {:error, r}
    end
  end

  defp default_board do
    if Process.whereis(Crane.AddressBoard),
      do: {:ok, Crane.AddressBoard.all_pending()},
      else: {:error, "Crane.AddressBoard is not running"}
  end

  defp spend(opts, now) do
    jobs = Keyword.get(opts, :session_jobs, [])

    with {:ok, envelope} <- Keyword.get(opts, :envelope_fn, &default_envelope/0).() do
      yesterday =
        case Keyword.get(opts, :spend_fn, &default_spend_yesterday/2).(now, jobs) do
          {:ok, y} -> Map.put(y, "status", "ok")
          {:error, r} -> not_read_section(r)
        end

      {:ok,
       Map.merge(envelope, %{
         "yesterday" => yesterday,
         "population" =>
           "the API envelope of Crane.CostLedger; yesterday = the previous UTC day's vendor calls on job streams"
       })}
    end
  end

  defp default_envelope do
    s = Crane.CostLedger.status()
    caps = get_in(s, [:envelopes, :api]) || %{}
    spent = get_in(s, [:spend_micro_usd, :api]) || %{}

    windows =
      for w <- [:daily, :weekly], into: %{} do
        cap = Map.get(caps, w)
        used = Map.get(spent, w, 0)

        {to_string(w),
         %{
           "cap_micro_usd" => cap,
           "spent_micro_usd" => used,
           "headroom_micro_usd" => if(is_integer(cap), do: cap - used)
         }}
      end

    {:ok, %{"mode" => to_string(s[:mode]), "windows" => windows}}
  catch
    :exit, r ->
      {:error, "Crane.CostLedger.status/0 exited: #{inspect(r) |> String.slice(0, 160)}"}
  end

  @doc false
  def spend_sql do
    """
    WITH calls AS (
      SELECT s.stream_uuid st,
        CASE WHEN jsonb_typeof(e.data->'micro_usd') = 'number' THEN (e.data->>'micro_usd')::numeric ELSE 0 END usd
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.event_type = 'vendor_llm_call' AND s.stream_uuid LIKE 'job:%'
        AND e.created_at >= $1::text::timestamptz AND e.created_at < $2::text::timestamptz
    ),
    asked AS (
      SELECT DISTINCT ON (s.stream_uuid) s.stream_uuid st, e.data->>'channel' ch
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.event_type = 'job_asked' AND s.stream_uuid IN (SELECT DISTINCT st FROM calls)
      ORDER BY s.stream_uuid, se.stream_version
    )
    SELECT coalesce(sum(c.usd), 0)::bigint, coalesce(sum(c.usd) FILTER (WHERE a.ch = 'activation'), 0)::bigint,
      coalesce(sum(c.usd) FILTER (WHERE substr(c.st, 5) = ANY($3::text[])), 0)::bigint, count(*)
    FROM calls c LEFT JOIN asked a USING (st)
    """
  end

  defp default_spend_yesterday(now, session_jobs) do
    today = DateTime.new!(DateTime.to_date(now), ~T[00:00:00], "Etc/UTC")
    from = DateTime.add(today, -1, :day)

    case Crane.Repo.query(
           spend_sql(),
           [DateTime.to_iso8601(from), DateTime.to_iso8601(today), session_jobs],
           timeout: 30_000
         ) do
      {:ok, %{rows: [[all, activation, session, calls]]}} ->
        {:ok,
         %{
           "day" => Date.to_iso8601(DateTime.to_date(from)),
           "all_jobs_micro_usd" => all,
           "activation_micro_usd" => activation,
           "session_jobs_micro_usd" => session,
           "session_jobs" => session_jobs,
           "vendor_calls" => calls
         }}

      {:error, r} ->
        {:error, r}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp allowance(opts) do
    case Keyword.get(opts, :allowance_fn, &default_allowance/0).() do
      {:ok, %{} = s} -> {:ok, %{"value" => Crane.JsonSafe.sanitize(s)}}
      {:error, r} -> {:error, r}
    end
  end

  defp default_allowance do
    mod = Crane.Trace.Allowance

    if Code.ensure_loaded?(mod) and function_exported?(mod, :status, 0),
      do: {:ok, Map.new(apply(mod, :status, []))},
      else: {:error, "Crane.Trace.Allowance.status/0 is not in this build"}
  end

  @prefixes [
    {"traces", "T"},
    {"fix_families", "F"},
    {"changes", "C"},
    {"forms", "M"},
    {"experiments", "E"},
    {"build_items", "B"}
  ]

  @spec with_ids(map()) :: map()
  def with_ids(snap) do
    Enum.reduce(@prefixes, snap, fn {sec, p}, acc ->
      case acc[sec] do
        %{"status" => "ok", "rows" => rows} = s ->
          rows =
            rows |> Enum.with_index(1) |> Enum.map(fn {r, i} -> Map.put(r, "id", "#{p}#{i}") end)

          Map.put(acc, sec, %{s | "rows" => rows})

        _ ->
          acc
      end
    end)
  end

  @spec ids(map()) :: %{String.t() => {String.t(), map()}}
  def ids(snap) do
    for {sec, _p} <- @prefixes,
        %{"status" => "ok", "rows" => rows} <- [snap[sec]],
        r <- rows,
        is_binary(r["id"]),
        into: %{} do
      {r["id"], {sec, r}}
    end
  end

  @spec plannable?(map()) :: boolean()
  def plannable?(snap) do
    Enum.any?(ids(snap), fn
      {_, {"traces", _}} -> true
      {_, {"fix_families", r}} -> r["offerable"] == true
      {_, {"build_items", _}} -> true
      _ -> false
    end)
  end

  @spec counts(map()) :: map()
  def counts(snap) do
    for {sec, _} <- @prefixes ++ [{"spend", nil}, {"allowance", nil}], into: %{} do
      case snap[sec] do
        %{"status" => "ok", "rows" => rows} = s ->
          {sec, %{"listed" => length(rows), "cut" => s["cut"] || 0}}

        %{"status" => "ok"} ->
          {sec, "read"}

        %{"status" => "not_read", "reason" => r} ->
          {sec, "not read: " <> r}

        _ ->
          {sec, "absent"}
      end
    end
  end

  @spec digest(map()) :: String.t()
  def digest(snap) do
    snap = with_ids(snap)

    blocks = [
      {"Open needs (traces)", lines_traces(snap["traces"])},
      {"Recurring tool-failure families (#{@fix_days} days)", lines_fix(snap["fix_families"])},
      {"Changes on the evolution ledger", lines_changes(snap["changes"])},
      {"Embedded routine forms", lines_simple(snap["forms"], &form_line/1)},
      {"Open experiments", lines_simple(snap["experiments"], &experiment_line/1)},
      {"Build items crane cannot yet work itself (addressed to engineer)",
       lines_simple(snap["build_items"], &build_line/1)},
      {"Spend", lines_spend(snap["spend"])},
      {"Activation allowance", lines_allowance(snap["allowance"])}
    ]

    budget = @digest_max - 200
    {rendered, cut_sections} = fit(blocks, budget)

    head =
      case cut_sections do
        [] ->
          ""

        names ->
          "[digest cut at #{@digest_max} chars: #{Enum.join(names, "; ")} show fewer rows than the survey holds]\n\n"
      end

    String.slice(head <> rendered, 0, @digest_max)
  end

  defp fit(blocks, budget) do
    {_, out, cuts} =
      blocks
      |> Enum.with_index()
      |> Enum.reduce({budget, [], []}, fn {{title, {fixed, rows}}, i}, {left, out, cuts} ->
        share = div(left, length(blocks) - i)
        head = "## #{title}\n" <> Enum.map_join(fixed, "", &(&1 <> "\n"))
        room = share - String.length(head)

        {kept, _used} =
          Enum.reduce_while(rows, {[], 0}, fn line, {acc, used} ->
            l = String.length(line) + 1
            if used + l <= room, do: {:cont, {[line | acc], used + l}}, else: {:halt, {acc, used}}
          end)

        kept = Enum.reverse(kept)
        dropped = length(rows) - length(kept)

        tail =
          if dropped > 0,
            do: "[cut: #{dropped} more row(s) of this section not shown]\n",
            else: ""

        text = head <> Enum.map_join(kept, "", &(&1 <> "\n")) <> tail <> "\n"
        cuts = if dropped > 0, do: cuts ++ [title], else: cuts
        {left - String.length(text), [out, text], cuts}
      end)

    {IO.iodata_to_binary(out), cuts}
  end

  defp not_read_lines(%{"status" => "not_read", "reason" => r}),
    do: {["UNREAD: #{r}. This says nothing about whether any exist."], []}

  defp not_read_lines(_),
    do:
      {[
         "UNREAD: the section is absent from the snapshot. This says nothing about whether any exist."
       ], []}

  defp lines_traces(%{"status" => "ok"} = s) do
    lo = s["left_out"] || %{}

    fixed =
      [
        "#{s["open"]} open; #{s["stuck"]} stuck; #{length(s["orphaned"] || [])} orphaned in 14 days; left out: #{lo["probe"] || 0} probe, #{lo["self_review"] || 0} self_review" <>
          cut_note(s)
      ]

    rows =
      Enum.map(s["rows"] || [], fn r ->
        flags =
          [r["stuck"] && "STUCK", r["orphaned"] && "ORPHANED"]
          |> Enum.filter(& &1)
          |> Enum.join(",")

        tried =
          r["attempted"]
          |> Enum.map_join(", ", &"#{&1["actor"]}:#{&1["outcome"]}")
          |> blank("nobody")

        clip(
          "#{r["id"]} #{r["kind"]} key=#{r["key"]} s=#{r["s"]} age=#{r["age_hours"]}h recurrences=#{r["recurrences"]} " <>
            "re-offered=#{r["reoffers_14d"]} activated=#{r["activations_14d"]} tried=#{tried} held_by=#{r["held_by"] || "nobody"} " <>
            "origin=#{r["origin"]}#{if flags != "", do: " " <> flags, else: ""} — #{r["text"]}",
          @row_text_clip
        )
      end)

    {fixed, rows}
  end

  defp lines_traces(s), do: not_read_lines(s)

  defp lines_fix(%{"status" => "ok"} = s) do
    fixed = [
      "#{s["population"]}; #{s["families_over_bar"] || 0} families met by >= 3 jobs costing >= 2 calls a week" <>
        cut_note(s)
    ]

    rows =
      Enum.map(s["rows"] || [], fn r ->
        offer = if r["offerable"], do: "", else: " NOT AN ITEM: #{r["bar"]}."

        offer =
          offer <> if(r["origin"] == "external", do: " origin=external (only drop)", else: "")

        clip(
          "#{r["id"]} #{r["key"]} class=#{r["class"]} jobs=#{r["jobs"]} failures=#{r["failures"]} repaired_next_call=#{r["repaired"]}/#{r["failures"]} " <>
            "repeats_in_job=#{r["repeats"]} calls/week=#{r["calls_per_week"]} removable/week=#{r["gain"]} actors=#{Enum.join(r["top_actors"], ",")}" <>
            "#{offer} \"#{String.slice(to_string(r["error"]), 0, 90)}\"",
          @row_text_clip
        )
      end)

    {fixed, rows}
  end

  defp lines_fix(s), do: not_read_lines(s)

  defp lines_changes(%{"status" => "ok"} = s) do
    fixed = [
      "#{s["in_flight"]} at their door; #{s["verified_7d"]} verified in 7 days; readbacks owed #{s["readbacks_owed"]}, done #{s["readbacks_done"]}" <>
        cut_note(s)
    ]

    rows =
      Enum.map(s["rows"] || [], fn r ->
        clip(
          "#{r["id"]} #{r["change_id"]} door=#{r["door"]} status=#{r["status"]} by=#{r["by"]} trace=#{r["trace"] || "-"} waits on: #{r["waits_on"] || "-"}",
          @row_text_clip
        )
      end)

    {fixed, rows}
  end

  defp lines_changes(s), do: not_read_lines(s)

  defp lines_simple(%{"status" => "ok"} = s, fun),
    do:
      {["#{s["population"]}" <> cut_note(s)],
       Enum.map(s["rows"] || [], &clip(fun.(&1), @row_text_clip))}

  defp lines_simple(s, _fun), do: not_read_lines(s)

  defp form_line(r),
    do:
      "#{r["id"]} #{r["key"]} (#{r["kind"]}) applied=#{r["applied"]} covered=#{r["covered"]} escalated=#{r["escalated"]} faults=#{r["faults"]}"

  defp experiment_line(r) do
    arms =
      if is_map(r["arms"]),
        do: Enum.map_join(r["arms"], " ", fn {a, n} -> "#{a}=#{inspect(n)}" end),
        else: "no readout yet"

    "#{r["id"]} #{r["experiment_id"]} readout_by=#{r["readout_by"]} arms: #{arms} — #{r["hypothesis"]}"
  end

  defp build_line(r),
    do:
      "#{r["id"]} #{r["item_id"]} (#{r["source_id"]}) origin=#{r["origin"]}#{if r["origin"] == "external", do: " (only drop)", else: ""} #{r["title"]}"

  defp lines_spend(%{"status" => "ok"} = s) do
    ws =
      for {w, v} <- s["windows"] || %{} do
        "#{w}: #{usd(v["spent_micro_usd"])} of #{usd(v["cap_micro_usd"])} (headroom #{usd(v["headroom_micro_usd"])})"
      end

    y =
      case s["yesterday"] do
        %{"status" => "ok"} = y ->
          "yesterday (#{y["day"]}): #{usd(y["all_jobs_micro_usd"])} on all jobs, #{usd(y["activation_micro_usd"])} on the activation channel, #{usd(y["session_jobs_micro_usd"])} on the session's own jobs"

        %{"reason" => r} ->
          "yesterday: UNREAD (#{r}). This says nothing about what was spent."
      end

    {["API envelope (#{s["mode"]} mode): " <> Enum.join(ws, "; "), y], []}
  end

  defp lines_spend(s), do: not_read_lines(s)

  defp lines_allowance(%{"status" => "ok", "value" => v}),
    do: {[clip(inspect(v, limit: 12), 300)], []}

  defp lines_allowance(s), do: not_read_lines(s)

  defp cut_note(%{"cut" => n}) when is_integer(n) and n > 0,
    do: " (#{n} more not listed by the survey)"

  defp cut_note(_), do: ""

  defp usd(n) when is_integer(n), do: "$" <> :erlang.float_to_binary(n / 1_000_000, decimals: 2)
  defp usd(nil), do: "n/a"
  defp usd(other), do: to_string(other)

  defp blank("", d), do: d
  defp blank(s, _), do: s

  @doc false
  def clip(nil, _), do: nil

  def clip(t, n) do
    t = to_string(t)
    if String.length(t) > n, do: String.slice(t, 0, n - 1) <> "…", else: t
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp truthy(v), do: v == true

  @doc false
  def field(m, key) when is_map(m) and is_atom(key),
    do: Map.get(m, key, Map.get(m, Atom.to_string(key)))

  def field(_, _), do: nil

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

  defp iso(%DateTime{} = d), do: DateTime.to_iso8601(d)
  defp iso(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d) <> "Z"
  defp iso(other), do: other
end
