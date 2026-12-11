# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.SelfKnowledgeDrift do
  @moduledoc """
  Compares the system's self-knowledge with the code it is running. It records a fingerprint
  of loaded modules (checksums and exports), reports what was added, removed, or changed since
  the last record, and appends baseline or change events to the self-knowledge event stream.
  It also extracts references to modules, functions, tools, pipelines, and denials from souls,
  notebooks, board entries, and reflexion principles, and flags statements that no longer
  match the running code. The operating mode comes from application configuration and can be
  enact, observe, or off.
  - mode/0 returns the configured mode, defaulting to enact.
  - record_build/1 writes the current module fingerprint and emits a build event.
  - check/1 returns findings such as missing_code, unknown_tool, and denial_lifted.
  - records/1 gathers the self-knowledge records to be checked.
  - last_build_record/0 returns the most recent build event.
  """

  require Logger

  alias Crane.{ActorNotebook, AddressBoard, EventLog, SelfModel, TrajectoryExtractor}
  alias Crane.Improvement.ReviewStanding
  alias Crane.Reflexion.LessonTags

  @stream "improvement:self_knowledge"
  @annotation "drift_check"
  @max_topics_per_pass 3
  @topic_cooldown_days 7
  @confirmed_current_days 30
  @source "self_knowledge_drift"
  @curiosity_stream "improvement:curiosity"
  @replay_window 10_000
  @enactable ~w(reflexion)
  @fix_record_diff "succeeded after changing:"
  @title_shape ~r/^Self-knowledge drift: (\S+) (\S+) may no longer match my running code$/
  @board_kinds ~w(blocker_live blocker_built_unwired dependency_closed pipeline_decided topic_closed changed_since_record)
  @topic_kinds ~w(blocker_live missing_code unknown_tool denial_lifted changed_since_record)

  @full_ref ~r/\bCrane(?:\.[A-Z][A-Za-z0-9]*)+(?:\.[a-z_][a-z0-9_]*[?!]?(?:\/\d+)?)?/
  @short_ref ~r/\b[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]+)+\b/
  @pipe_ref ~r/\bpipe-[a-z_]+-[0-9a-f]{8}\b/
  @topic_ref ~r/\btopic-\d+\b/
  @denial_ref ~r/['`]?([a-z][a-z0-9_]{2,})['`]?(?: tool| capability)? is (?:not permitted|DENIED|denied) on (?:the )?(?:channel )?['`]?([a-z][a-z0-9_]*)['`]?/
  @tool_ref ~r/`([a-z][a-z0-9_]{2,})`\s+tool\b|\btool\s+`([a-z][a-z0-9_]{2,})`/

  @spec mode() :: :enact | :observe | :off
  def mode do
    case Application.get_env(:crane, :self_knowledge_drift_mode, :enact) do
      m when m in [:enact, :observe, :off] -> m
      _ -> :enact
    end
  end

  def fingerprint_path,
    do:
      Application.get_env(:crane, :self_fingerprint_path, "/data/reflexion/self_fingerprint.json")

  @spec record_build(keyword()) :: map()
  def record_build(opts \\ []) do
    path = Keyword.get(opts, :path, fingerprint_path())
    current = Keyword.get_lazy(opts, :fingerprint, &SelfModel.fingerprint/0)
    today = opts |> Keyword.get(:today, Date.utc_today()) |> Date.to_iso8601()

    prior = read_json(path)
    prior_mods = prior["modules"] || %{}
    baseline? = prior_mods == %{}

    diff =
      SelfModel.diff(
        Map.new(prior_mods, fn {m, v} -> {m, Map.take(v, ["md5", "exports"])} end),
        current
      )

    modules =
      Map.new(current, fn {m, v} ->
        old = prior_mods[m]

        dates =
          cond do
            baseline? ->
              %{"first_seen" => nil, "last_changed" => nil}

            is_nil(old) ->
              %{"first_seen" => today, "last_changed" => today}

            old["md5"] != v["md5"] ->
              %{"first_seen" => old["first_seen"], "last_changed" => today}

            true ->
              Map.take(old, ["first_seen", "last_changed"])
          end

        {m, Map.merge(v, dates)}
      end)

    write_json(path, %{
      "taken_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "history_since" => prior["history_since"] || today,
      "modules" => modules
    })

    payload = %{
      "baseline" => baseline?,
      "history_since" => prior["history_since"] || today,
      "modules" => map_size(current),
      "counts" => %{
        "added" => length(diff["added"]),
        "removed" => length(diff["removed"]),
        "changed" => length(diff["changed"])
      },
      "added" => Enum.take(diff["added"], 60),
      "summaries" =>
        if(baseline?,
          do: %{},
          else:
            diff["added"]
            |> Enum.take(30)
            |> Map.new(&{&1, module_summary(&1)})
            |> Map.reject(fn {_, v} -> is_nil(v) end)
        ),
      "removed" => Enum.take(diff["removed"], 60),
      "changed" => Enum.take(diff["changed"], 120),
      "exports" => diff["exports"] |> Enum.take(60) |> Map.new()
    }

    changed? = diff["added"] != [] or diff["removed"] != [] or diff["changed"] != []

    cond do
      baseline? -> append("self_build_baseline", payload)
      changed? -> append("self_build_changed", payload)
      true -> :ok
    end

    Map.put(payload, "changed", if(baseline?, do: [], else: payload["changed"]))
    |> Map.put("any_change", changed? and not baseline?)
  end

  @spec history(String.t()) :: map()
  def history(path \\ fingerprint_path()), do: read_json(path)["modules"] || %{}

  @spec last_build_record() :: map() | nil
  def last_build_record do
    @stream
    |> EventLog.recent(50)
    |> Enum.find(&(event_type(&1) in ["self_build_changed", "self_build_baseline"]))
    |> case do
      nil ->
        nil

      e ->
        (Map.get(e, :payload) || %{})
        |> Map.put("event", event_type(e))
        |> Map.put("at", Map.get(e, :at))
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec check(keyword()) :: [map()]
  def check(opts \\ []) do
    mods = Keyword.get_lazy(opts, :modules, &SelfModel.modules/0)

    ctx = %{
      mods: mods,
      xref: Keyword.get_lazy(opts, :xref, fn -> SelfModel.xref(mods) end),
      history: Keyword.get_lazy(opts, :history, fn -> history() end),
      pipelines: Keyword.get_lazy(opts, :pipelines, &pipeline_statuses/0),
      topics: Keyword.get_lazy(opts, :topics, &topic_statuses/0),
      board: Keyword.get_lazy(opts, :board, &board_all/0),
      tools: Keyword.get_lazy(opts, :tools, &tool_names/0),
      channels:
        Keyword.get_lazy(opts, :channels, fn ->
          safe(fn -> Crane.Permissions.gated_channels() end, [])
        end),
      denied?: Keyword.get(opts, :denied?, &denied_now?/2)
    }

    opts
    |> Keyword.get_lazy(:records, fn -> records(ctx.board) end)
    |> Enum.flat_map(&check_record(&1, ctx))
  end

  @spec records([map()]) :: [map()]
  def records(board \\ board_all()) do
    records_from(%{
      board: board,
      souls: read_souls(),
      global_soul: safe(fn -> Crane.GlobalSoul.body() end, nil),
      tools: safe(fn -> Crane.ExpertiseDirectoryServer.describe_all_tools() end, []),
      principles: safe(fn -> TrajectoryExtractor.list_all() end, []),
      notebooks: read_notebooks()
    })
  end

  @spec records_from(map()) :: [map()]
  def records_from(src) do
    board_records(Map.get(src, :board, [])) ++
      soul_records(Map.get(src, :souls, []), Map.get(src, :global_soul)) ++
      tool_records(Map.get(src, :tools, [])) ++
      reflexion_records(Map.get(src, :principles, [])) ++
      notebook_records(Map.get(src, :notebooks, %{}))
  end

  defp check_record(rec, ctx) do
    code = code_findings(rec, ctx)
    board = if rec.store == "board", do: board_findings(rec, ctx), else: []
    tools = if rec.store in ["soul", "global_soul", "tool"], do: tool_findings(rec, ctx), else: []
    denials = if rec.store in ["reflexion", "notebook"], do: denial_findings(rec, ctx), else: []
    Enum.uniq_by(code ++ board ++ tools ++ denials, &{&1["kind"], &1["ref"]})
  end

  defp code_findings(rec, ctx) do
    rec.text
    |> code_refs()
    |> Enum.reject(&String.ends_with?(&1.module, "Test"))
    |> Enum.flat_map(fn ref ->
      case SelfModel.resolve(ref.module, ctx.mods) do
        nil ->
          [
            finding(
              rec,
              "missing_code",
              ref.raw,
              "#{ref.module} is not a module in my running code",
              missing_certainty(rec)
            )
          ]

        mod ->
          fun = ref.fun && String.to_atom(ref.fun)
          name = "#{ref.fun}#{if ref.arity, do: "/#{ref.arity}", else: ""}"

          cond do
            is_nil(fun) or SelfModel.export?(mod, fun, ref.arity) ->
              changed_since(rec, mod, ref.raw, ctx)

            true ->
              case SelfModel.local_status(mod, fun, ref.arity) do
                :yes ->
                  changed_since(rec, mod, ref.raw, ctx)

                :no ->
                  [
                    finding(
                      rec,
                      "missing_code",
                      ref.raw,
                      "#{ref.module} exists but has no function #{name}",
                      missing_certainty(rec)
                    )
                  ]

                :unknown ->
                  [
                    finding(
                      rec,
                      "missing_code",
                      ref.raw,
                      "#{ref.module} exists but does not export #{name} (it may be private: this build strips the local-function table)",
                      "info"
                    )
                  ]
              end
          end
      end
    end)
  end

  defp missing_certainty(%{store: store}) when store in ["soul", "global_soul", "tool"],
    do: "candidate"

  defp missing_certainty(_), do: "info"

  defp changed_since(%{date: date} = rec, mod, raw, ctx) when is_binary(date) and date != "" do
    case get_in(ctx.history, [inspect(mod), "last_changed"]) do
      changed when is_binary(changed) ->
        if changed > String.slice(date, 0, 10) do
          [
            finding(
              rec,
              "changed_since_record",
              raw,
              "#{inspect(mod)} changed on #{changed}, after this record's date #{String.slice(date, 0, 10)}",
              "candidate"
            )
          ]
        else
          []
        end

      _ ->
        []
    end
  end

  defp changed_since(_rec, _mod, _raw, _ctx), do: []

  defp board_findings(rec, ctx) do
    blocker = rec.blocked_by || ""

    blocker_findings(rec, blocker, ctx) ++
      dependency_findings(rec, blocker, ctx) ++ reference_findings(rec, ctx)
  end

  defp blocker_findings(_rec, "", _ctx), do: []

  defp blocker_findings(rec, blocker, ctx) do
    full = blocker |> code_refs() |> Enum.map(& &1.module)
    short = @short_ref |> Regex.scan(blocker) |> List.flatten()

    (full ++ short)
    |> Enum.map(&{&1, SelfModel.resolve(&1, ctx.mods)})
    |> Enum.reject(fn {_name, mod} -> is_nil(mod) end)
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(fn {name, mod} ->
      case SelfModel.caller_chain(ctx.xref, mod) do
        [] ->
          finding(
            rec,
            "blocker_built_unwired",
            name,
            "the blocker names #{inspect(mod)}, which exists in my running code but has no static caller (built, not wired, unless it is called dynamically)",
            "candidate"
          )

        chain ->
          finding(
            rec,
            "blocker_live",
            name,
            "the blocker names #{inspect(mod)}, which exists in my running code and is called: " <>
              Enum.map_join([mod | chain], " ← ", &inspect/1) <> ". The blocker may have cleared",
            "candidate"
          )
      end
    end)
  end

  defp dependency_findings(rec, blocker, ctx) do
    ctx.board
    |> Enum.filter(fn item ->
      id = item["id"]

      is_binary(id) and id != rec.id and String.contains?(blocker, id) and
        AddressBoard.terminal_status?(item["status"])
    end)
    |> Enum.map(fn item ->
      finding(
        rec,
        "dependency_closed",
        item["id"],
        "it is blocked by board item #{item["id"]}, which is now #{item["status"]}",
        "relation"
      )
    end)
  end

  defp reference_findings(rec, ctx) do
    pipes =
      @pipe_ref
      |> Regex.scan(rec.text)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.flat_map(fn pid ->
        case Map.get(ctx.pipelines, pid) do
          status when is_binary(status) and status != "open" ->
            [
              finding(
                rec,
                "pipeline_decided",
                pid,
                "it names governance pipeline #{pid}, which is now #{status}",
                "relation"
              )
            ]

          _ ->
            []
        end
      end)

    topics =
      @topic_ref
      |> Regex.scan(rec.text)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.flat_map(fn tid ->
        case Map.get(ctx.topics, tid) do
          status when status in ["abandoned", "resolved"] ->
            [
              finding(
                rec,
                "topic_closed",
                tid,
                "it names curiosity topic #{tid}, which is now #{status}",
                "relation"
              )
            ]

          _ ->
            []
        end
      end)

    pipes ++ topics
  end

  defp tool_findings(_rec, %{tools: []}), do: []

  defp tool_findings(rec, ctx) do
    known = MapSet.new(ctx.tools)

    @tool_ref
    |> Regex.scan(rec.text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 == "" or MapSet.member?(known, &1)))
    |> Enum.uniq()
    |> Enum.map(
      &finding(
        rec,
        "unknown_tool",
        &1,
        "it calls `#{&1}` a tool, and no tool of that name is registered",
        "candidate"
      )
    )
  end

  defp denial_findings(rec, ctx) do
    known_tools = MapSet.new(ctx.tools)

    @denial_ref
    |> Regex.scan(denial_text(rec.text), capture: :all_but_first)
    |> Enum.uniq()
    |> Enum.filter(fn [tool, channel] ->
      MapSet.member?(known_tools, tool) and channel in ctx.channels
    end)
    |> Enum.reject(fn [tool, channel] -> ctx.denied?.(channel, tool) end)
    |> Enum.map(fn [tool, channel] ->
      finding(
        rec,
        "denial_lifted",
        "#{tool}@#{channel}",
        "it records that #{tool} is not permitted on channel #{channel}, and my channel policy now admits #{tool} there with no lock",
        "candidate"
      )
    end)
  end

  defp denial_text(text) do
    case String.split(text, @fix_record_diff, parts: 2) do
      ["FIX RECORD (mechanical" <> _ = error_part, _diff] -> error_part
      _ -> text
    end
  end

  @spec code_refs(String.t() | nil) :: [map()]
  def code_refs(nil), do: []

  def code_refs(text) when is_binary(text) do
    @full_ref
    |> Regex.scan(text, return: :index)
    |> List.flatten()
    |> Enum.reject(fn {i, n} ->
      clipped_after?(binary_part(text, i + n, byte_size(text) - i - n))
    end)
    |> Enum.map(fn {i, n} -> binary_part(text, i, n) end)
    |> Enum.uniq()
    |> Enum.map(fn raw ->
      trimmed = String.trim_trailing(raw, ".")
      {mod_segs, fun_segs} = trimmed |> String.split(".") |> Enum.split_while(&(&1 =~ ~r/^[A-Z]/))

      {fun, arity} =
        case fun_segs do
          [f | _] ->
            case String.split(f, "/") do
              [name, a] -> {name, String.to_integer(a)}
              [name] -> {name, nil}
            end

          [] ->
            {nil, nil}
        end

      %{raw: trimmed, module: Enum.join(mod_segs, "."), fun: fun, arity: arity}
    end)
  end

  defp clipped_after?("..." <> _), do: true
  defp clipped_after?("…" <> _), do: true
  defp clipped_after?(_), do: false

  defp finding(rec, kind, ref, evidence, certainty) do
    %{
      "store" => rec.store,
      "id" => rec.id,
      "kind" => kind,
      "ref" => ref,
      "evidence" => evidence,
      "certainty" => certainty,
      "record_date" => rec[:date],
      "record_text" => rec.text && String.slice(rec.text, 0, 400)
    }
  end

  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    started = System.monotonic_time(:millisecond)
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      %{"mode" => "off"}
    else
      findings = check(opts)
      board = Keyword.get_lazy(opts, :board, &board_all/0)

      {annotated, cleared, topics, withdrawn, held, tagged} =
        if mode == :enact do
          {a, c} =
            annotate_board(
              findings,
              board,
              Keyword.get(opts, :annotate_fn, &AddressBoard.annotate/3)
            )

          events = Keyword.get_lazy(opts, :curiosity_events, &curiosity_events/0)
          standing = standing_verdicts(events)
          today = Keyword.get(opts, :today, Date.utc_today())

          tags =
            Keyword.get_lazy(opts, :lesson_tags, fn -> safe(&LessonTags.all_active/0, %{}) end)

          w =
            enact_settled(findings, standing, tags, Keyword.get(opts, :withdraw_fn, &withdraw/2))

          gone = MapSet.new(w, &{&1["store"], &1["id"]})
          left = Enum.reject(findings, &MapSet.member?(gone, {&1["store"], &1["id"]}))
          tg = tag_disputed(left, standing, tags, Keyword.get(opts, :tag_fn, &tag_lesson/3))
          h = held_back(left, standing, today, tags)
          holding = MapSet.new(h, &{&1["store"], &1["id"]})

          t =
            left
            |> Enum.reject(&MapSet.member?(holding, {&1["store"], &1["id"]}))
            |> queue_topics(
              Keyword.get(opts, :add_topic_fn, &Crane.Improvement.CuriosityLoop.add_topic/1),
              Keyword.get_lazy(opts, :topic_titles, fn -> recent_topic_titles(events) end)
            )

          {a, c, t, w, h, tg}
        else
          {[], [], [], [], [], []}
        end

      payload = %{
        "mode" => to_string(mode),
        "findings" => length(findings),
        "by_kind" => findings |> Enum.frequencies_by(& &1["kind"]),
        "by_store" => findings |> Enum.frequencies_by(& &1["store"]),
        "sample" => findings |> Enum.sort_by(&certainty_rank/1) |> Enum.take(40),
        "annotated" => annotated,
        "cleared" => cleared,
        "topics" => topics,
        "withdrawn" => withdrawn,
        "tagged" => tagged,
        "held" => held,
        "duration_ms" => System.monotonic_time(:millisecond) - started
      }

      append("self_knowledge_checked", payload)

      Logger.info(
        "[self_knowledge] #{mode}: #{payload["findings"]} finding(s) #{inspect(payload["by_kind"])}, annotated #{length(annotated)}, topics #{length(topics)}, withdrawn #{length(withdrawn)}, tagged #{length(tagged)}, held #{length(held)}"
      )

      payload
    end
  rescue
    e ->
      Logger.warning("[self_knowledge] pass failed: #{Exception.message(e)}")
      %{"mode" => "error", "error" => Exception.message(e)}
  end

  defp certainty_rank(%{"certainty" => "relation"}), do: 0
  defp certainty_rank(%{"certainty" => "candidate"}), do: 1
  defp certainty_rank(_), do: 2

  @spec standing_verdicts([map()]) :: %{{String.t(), String.t()} => map()}
  def standing_verdicts(events) when is_list(events) do
    oldest_first = Enum.reverse(events)

    records =
      for %{
            type: "topic_added",
            payload: %{"source" => @source, "topic_id" => tid, "title" => title}
          } <- oldest_first,
          is_binary(title),
          [_, store, id] <- [Regex.run(@title_shape, title)],
          into: %{},
          do: {tid, {store, id}}

    grades = ReviewStanding.latest_grades(oldest_first, :oldest_first)

    Enum.reduce(oldest_first, %{}, fn
      %{
        type: "topic_updated",
        at: at,
        payload: %{"topic_id" => tid, "job_id" => job, "changes" => %{"sub_claims" => claims}}
      },
      acc
      when is_binary(job) and is_list(claims) ->
        statuses = Enum.map(claims, &(is_map(&1) && &1["status"]))
        verdict = Enum.find(["keep", "discard"], &(&1 in statuses))

        case {Map.get(records, tid), verdict, ReviewStanding.void_grade?(Map.get(grades, job))} do
          {{_store, _id} = key, v, false} when is_binary(v) ->
            prior =
              case Map.get(acc, key) do
                %{"job_id" => ^job, "prior" => p} -> p
                %{"verdict" => p} -> p
                nil -> nil
              end

            history =
              (acc
               |> Map.get(key, %{})
               |> Map.get("history", [])
               |> Enum.reject(&(&1["job_id"] == job))) ++
                [
                  %{
                    "verdict" => v,
                    "job_id" => job,
                    "topic_id" => tid,
                    "at" => day(at),
                    "reviewed" => Map.get(grades, job) == "real"
                  }
                ]

            Map.put(acc, key, %{
              "verdict" => v,
              "at" => day(at),
              "job_id" => job,
              "topic_id" => tid,
              "prior" => prior,
              "confirmed" => v == "keep" and prior == "keep",
              "history" => history
            })

          _ ->
            acc
        end

      %{
        type: "topic_updated",
        payload: %{"topic_id" => tid, "changes" => %{"sub_claims" => [_ | _] = claims}} = payload
      },
      acc ->
        key = Map.get(records, tid)
        decided? = Enum.any?(claims, &(is_map(&1) and &1["status"] in ["keep", "discard"]))

        cond do
          is_binary(payload["job_id"]) or decided? ->
            acc

          match?(%{"topic_id" => ^tid}, Map.get(acc, key)) ->
            Map.delete(acc, key)

          is_map(Map.get(acc, key)) ->
            Map.update!(acc, key, fn v ->
              Map.update(v, "history", [], fn h -> Enum.reject(h, &(&1["topic_id"] == tid)) end)
            end)

          true ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  def standing_verdicts(_), do: %{}

  defp day(%DateTime{} = at), do: at |> DateTime.to_date() |> Date.to_iso8601()
  defp day(at), do: at |> to_string() |> String.slice(0, 10)

  @spec tally(map() | nil) :: %{
          wrong: non_neg_integer(),
          holds: non_neg_integer(),
          reviewed: non_neg_integer()
        }
  def tally(%{"history" => history}) when is_list(history) do
    keeps = Enum.filter(history, &(&1["verdict"] == "keep"))

    %{
      wrong: length(keeps),
      holds: Enum.count(history, &(&1["verdict"] == "discard")),
      reviewed: Enum.count(keeps, &(&1["reviewed"] == true))
    }
  end

  def tally(_), do: %{wrong: 0, holds: 0, reviewed: 0}

  defp settled_by(%{"store" => "reflexion", "id" => id}, v, tags) do
    last = (v && v["at"]) || ""

    tags
    |> Map.get(id, [])
    |> Enum.filter(
      &(is_binary(&1["by"]) and &1["by"] != @source and &1["auto"] != true and
          String.slice(to_string(&1["at"]), 0, 10) >= last)
    )
    |> List.last()
  end

  defp settled_by(_, _, _), do: nil

  defp held_back(findings, standing, today, tags) do
    findings
    |> Enum.filter(&(&1["kind"] in @topic_kinds and &1["certainty"] == "candidate"))
    |> Enum.uniq_by(&{&1["store"], &1["id"]})
    |> Enum.flat_map(fn f ->
      v = Map.get(standing, {f["store"], f["id"]})

      case {settled_by(f, v, tags), v} do
        {%{} = tag, _} ->
          [
            hold(
              f,
              v || %{},
              "tagged ##{tag["tag"]} by #{tag["by"]} on #{String.slice(to_string(tag["at"]), 0, 10)}: read by a person, not asked again while that tag stands"
            )
          ]

        {nil, %{"verdict" => "keep"} = v} ->
          cond do
            record_changed_since?(f, v["at"]) ->
              []

            f["store"] in @enactable and tally(v).wrong < LessonTags.min_consistent_verdicts() ->
              []

            true ->
              [hold(f, v, "judged wrong on #{v["at"]} and unchanged since")]
          end

        {nil, %{"verdict" => "discard"} = v} ->
          cond do
            days_since(v["at"], today) >= @confirmed_current_days ->
              []

            v["prior"] == "keep" ->
              [
                hold(
                  f,
                  v,
                  "judged still true on #{v["at"]} after being judged wrong: the verdicts disagree, a person should read it; not asked again for #{@confirmed_current_days} days"
                )
              ]

            true ->
              [
                hold(
                  f,
                  v,
                  "judged still true on #{v["at"]}, not asked again for #{@confirmed_current_days} days"
                )
              ]
          end

        _ ->
          []
      end
    end)
  end

  defp hold(f, v, why),
    do: %{
      "store" => f["store"],
      "id" => f["id"],
      "verdict" => v["verdict"],
      "says" => says(v["verdict"]),
      "prior" => v["prior"],
      "at" => v["at"],
      "job_id" => v["job_id"],
      "topic_id" => v["topic_id"],
      "why" => why
    }

  defp says("keep"), do: "the record is wrong"
  defp says("discard"), do: "the record still holds"
  defp says(_), do: nil

  defp record_changed_since?(%{"record_date" => date}, at) when is_binary(date) and date != "",
    do: String.slice(date, 0, 10) > at

  defp record_changed_since?(_, _), do: false

  defp days_since(at, today) do
    case Date.from_iso8601(at) do
      {:ok, d} -> Date.diff(today, d)
      _ -> @confirmed_current_days
    end
  end

  defp enact_settled(findings, standing, tags, withdraw) do
    findings
    |> Enum.filter(
      &(&1["store"] in @enactable and &1["kind"] in @topic_kinds and
          &1["certainty"] == "candidate")
    )
    |> Enum.uniq_by(&{&1["store"], &1["id"]})
    |> Enum.flat_map(fn f ->
      case Map.get(standing, {f["store"], f["id"]}) do
        %{"verdict" => "keep"} = v ->
          clears? = LessonTags.consistent(tally(v)) == :ok

          if record_changed_since?(f, v["at"]) or not clears? or settled_by(f, v, tags) != nil do
            []
          else
            case safe(fn -> withdraw.(f, v) end, {:error, :raised}) do
              :ok ->
                [
                  %{
                    "store" => f["store"],
                    "id" => f["id"],
                    "topic_id" => v["topic_id"],
                    "job_id" => v["job_id"],
                    "judged" => v["at"],
                    "verdicts" => stringify(tally(v))
                  }
                ]

              _ ->
                []
            end
          end

        _ ->
          []
      end
    end)
  end

  defp consistent_basis(v) do
    [
      basis: "consistent",
      evidence: v |> verdict_jobs("keep") |> Enum.take(-6),
      verdicts: tally(v),
      by: @source
    ]
  end

  defp verdict_jobs(v, verdict),
    do:
      for(
        %{"verdict" => ^verdict, "job_id" => job} <- v["history"] || [],
        is_binary(job),
        do: job
      )

  defp stringify(%{wrong: w, holds: h, reviewed: r}),
    do: %{"wrong" => w, "holds" => h, "reviewed" => r}

  defp withdraw(%{"store" => "reflexion", "id" => id}, v) do
    case TrajectoryExtractor.retract(id, withdrawal_note(v), @source, consistent_basis(v)) do
      {:ok, n} when n > 0 -> :ok
      other -> other
    end
  end

  defp withdraw(_, _), do: :skip

  defp withdrawal_note(v) do
    t = tally(v)

    "no longer true of the running code: judged so by #{t.wrong} curiosity jobs with none judging it still true " <>
      "(the last: #{v["job_id"]} on #{v["topic_id"]}, #{v["at"]}); that job's close says what is true now"
  end

  defp tag_disputed(findings, standing, tags, tag_fn) do
    findings
    |> Enum.filter(
      &(&1["store"] in @enactable and &1["kind"] in @topic_kinds and
          &1["certainty"] == "candidate")
    )
    |> Enum.uniq_by(&{&1["store"], &1["id"]})
    |> Enum.flat_map(fn f ->
      v = Map.get(standing, {f["store"], f["id"]})
      t = tally(v)

      cond do
        v == nil or t.wrong == 0 -> []
        settled_by(f, v, tags) != nil -> []
        record_changed_since?(f, v["at"]) -> []
        true -> put_tag(f, v, t, tag_fn)
      end
    end)
  end

  defp put_tag(f, v, t, tag_fn) do
    wrong = verdict_jobs(v, "keep")
    holds = verdict_jobs(v, "discard")

    {tag, reason, evidence} =
      cond do
        t.holds > 0 ->
          {"under_litigation",
           "my own drift investigations disagree about this lesson: #{t.wrong} judged it no longer true of my running code, #{t.holds} judged it still true",
           Enum.take(wrong, -3) ++ Enum.take(holds, -3)}

        t.wrong == 1 ->
          {"under_litigation",
           "one drift investigation judged this lesson no longer true of my running code; not yet confirmed by a second",
           wrong}

        true ->
          {"candidate_for_removal",
           "#{t.wrong} drift investigations judged this lesson no longer true of my running code and none judged it still true",
           Enum.take(wrong, -6)}
      end

    case safe(
           fn ->
             tag_fn.(f, tag, %{reason: reason, evidence: evidence, by: @source, auto: true})
           end,
           {:error, :raised}
         ) do
      result when result in [:ok, :unchanged] ->
        [
          %{
            "store" => f["store"],
            "id" => f["id"],
            "tag" => tag,
            "new" => result == :ok,
            "verdicts" => stringify(t)
          }
        ]

      _ ->
        []
    end
  end

  defp tag_lesson(%{"store" => "reflexion", "id" => id}, tag, attrs) do
    other =
      if tag == "candidate_for_removal", do: "under_litigation", else: "candidate_for_removal"

    if Enum.any?(
         LessonTags.active(id),
         &(&1["tag"] == other and &1["by"] == @source and &1["scope"] == nil)
       ),
       do:
         LessonTags.clear(id, other,
           reason: "the verdicts on record now read #{tag}",
           by: @source
         )

    case LessonTags.tag(id, tag, attrs) do
      {:ok, :unchanged} -> :unchanged
      {:ok, _} -> :ok
      other -> other
    end
  end

  defp tag_lesson(_, _, _), do: :skip

  defp annotate_board(findings, board, annotate) do
    today = Date.to_iso8601(Date.utc_today())

    wanted =
      findings
      |> Enum.filter(&(&1["store"] == "board" and &1["kind"] in @board_kinds))
      |> Enum.group_by(& &1["id"], & &1["evidence"])

    written =
      for {id, notes} <- wanted,
          item = Enum.find(board, &(&1["id"] == id)),
          get_in(item, [@annotation, "notes"]) != notes do
        annotate.(id, @annotation, %{
          "checked_at" => today,
          "by" => "self_knowledge_drift",
          "notes" => notes,
          "read_as" =>
            "checked against my running code; strong evidence, not proof. The item's own fields are unchanged"
        })

        id
      end

    cleared =
      for item <- board,
          is_map(item[@annotation]),
          not Map.has_key?(wanted, item["id"]) do
        annotate.(item["id"], @annotation, nil)
        item["id"]
      end

    {Enum.sort(written), Enum.sort(cleared)}
  end

  defp queue_topics(findings, add_topic, recent_titles) do
    findings
    |> Enum.filter(&(&1["kind"] in @topic_kinds and &1["certainty"] == "candidate"))
    |> Enum.group_by(&{&1["store"], &1["id"]})
    |> Enum.sort_by(fn {_k, fs} ->
      fs |> Enum.map(&Enum.find_index(@topic_kinds, fn k -> k == &1["kind"] end)) |> Enum.min()
    end)
    |> Enum.map(fn {{store, id}, fs} -> {topic_title(store, id), fs} end)
    |> Enum.reject(fn {title, _} -> MapSet.member?(recent_titles, title) end)
    |> Enum.take(@max_topics_per_pass)
    |> Enum.flat_map(fn {title, fs} ->
      claims =
        fs
        |> Enum.take(4)
        |> Enum.with_index(1)
        |> Enum.map(fn {f, i} ->
          %{
            "id" => "sk-#{i}",
            "status" => "open",
            "kind" => "checkable",
            "referents" => Enum.filter([f["id"]], &is_binary/1),
            "instrument" => instrument_for(f["store"]),
            "text" =>
              "Drift claim: the record below no longer matches my running code. " <>
                "#{describe_record(f)}: #{f["evidence"]}. #{how_to_check(f)}KEEP if the record is now wrong " <>
                "(the drift claim holds; #{on_keep(f)}), " <>
                "DISCARD if the record still holds (no drift), GENUINELY_OPEN if you could not check."
          }
        end)

      case add_topic.(%{
             title: title,
             source: "self_knowledge_drift",
             priority: 1,
             sub_claims: claims
           }) do
        {:ok, topic_id} -> [topic_id]
        _ -> []
      end
    end)
  end

  defp on_keep(%{"store" => store}) when store in @enactable,
    do:
      "then say in your close what the record says and what is true now, and which part of it, if any, still holds: my reconciler flags the record as disputed and withdraws it only when three investigations agree with none against, so do not notify engineer about it"

  defp on_keep(_), do: "then notify engineer with the record id, what it says and what is true now"

  defp topic_title(store, id),
    do: "Self-knowledge drift: #{store} #{id} may no longer match my running code"

  defp instrument_for("board"), do: "blackboard"
  defp instrument_for(store) when store in ["soul", "tool", "global_soul"], do: "find_capability"
  defp instrument_for("notebook"), do: "notebook"
  defp instrument_for(_), do: nil
  defp describe_record(%{"store" => "board", "id" => id}), do: "Blackboard item #{id}"
  defp describe_record(%{"store" => "soul", "id" => id}), do: "Actor #{id}'s soul.md"
  defp describe_record(%{"store" => "global_soul"}), do: "The global soul"
  defp describe_record(%{"store" => "tool", "id" => id}), do: "Tool #{id}'s description"
  defp describe_record(%{"store" => store, "id" => id}), do: "#{store} record #{id}"

  defp how_to_check(%{"store" => "board", "id" => id} = f) do
    quoted = f["record_text"] || ""

    "Read it with blackboard \"#{id}\" (governance_board is a different board — " <>
      "do not call it; do not pass this id to job_record). Its text when this was filed: \"#{quoted}\". "
  end

  defp how_to_check(%{"store" => "reflexion"} = f) do
    quoted = f["record_text"] || ""

    "No tool here reads this record by id (governance_board is a different board — " <>
      "do not call it; do not pass this id to job_record). Judge from its text: \"#{quoted}\". "
  end

  defp how_to_check(%{"store" => store, "id" => id}) when store in ["soul", "tool"],
    do: "Read it with find_capability \"#{id}\". "

  defp how_to_check(_), do: ""

  defp board_all, do: safe(fn -> AddressBoard.all() end, [])

  defp board_records(board) do
    board
    |> Enum.reject(&AddressBoard.terminal_status?(&1["status"]))
    |> Enum.map(fn item ->
      %{
        store: "board",
        id: item["id"],
        status: item["status"],
        date: item["updated"],
        blocked_by: blocked_by_text(item["blocked_by"]),
        text:
          Enum.map_join(~w(title next_step context blocked_by), "\n", &blocked_by_text(item[&1]))
      }
    end)
  end

  defp blocked_by_text(v) when is_binary(v), do: v
  defp blocked_by_text(v) when is_list(v), do: Enum.map_join(v, ", ", &to_string/1)
  defp blocked_by_text(_), do: ""

  defp read_souls do
    root = safe(fn -> Crane.ExpertiseDirectoryServer.actors_root() end, nil)

    if is_binary(root) and File.dir?(root) do
      root
      |> File.ls!()
      |> Enum.sort()
      |> Enum.flat_map(fn actor ->
        case File.read(Path.join([root, actor, "soul.md"])) do
          {:ok, text} -> [{actor, text}]
          _ -> []
        end
      end)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("self_knowledge_drift.read_souls", e)
      []
  end

  defp read_notebooks do
    safe(fn -> ActorNotebook.actors_with_notebooks() end, [])
    |> Map.new(fn actor -> {actor, safe(fn -> ActorNotebook.entries(actor) end, [])} end)
  end

  defp soul_records(souls, global) do
    actors =
      for {actor, text} <- souls,
          do: %{store: "soul", id: actor, text: text, status: nil, date: nil, blocked_by: nil}

    case global do
      text when is_binary(text) and text != "" ->
        actors ++
          [
            %{
              store: "global_soul",
              id: "global",
              text: text,
              status: nil,
              date: nil,
              blocked_by: nil
            }
          ]

      _ ->
        actors
    end
  end

  defp tool_records(tools) do
    Enum.map(tools, fn d ->
      params =
        d
        |> dget(:params)
        |> List.wrap()
        |> Enum.map_join("\n", &to_string(dget(&1, :description) || ""))

      %{
        store: "tool",
        id: to_string(dget(d, :name)),
        text: to_string(dget(d, :description) || "") <> "\n" <> params,
        status: nil,
        date: nil,
        blocked_by: nil
      }
    end)
  end

  defp reflexion_records(principles) do
    Enum.map(principles, fn p ->
      %{
        store: "reflexion",
        id: p["principle_id"] || "?",
        text: p["principle"] || "",
        status: p["outcome"],
        date: p["extracted_at"],
        blocked_by: nil
      }
    end)
  end

  defp notebook_records(notebooks) do
    for {actor, entries} <- notebooks, e <- entries, e["status"] == "open" do
      %{
        store: "notebook",
        id: "#{actor}/#{e["id"]}",
        text: e["text"] || "",
        status: e["kind"],
        date: e["at"],
        blocked_by: nil
      }
    end
  end

  defp dget(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, to_string(k)))
  defp dget(_, _), do: nil

  defp denied_now?(channel, tool) do
    Crane.Permissions.channel_denied?(channel, tool) or
      Crane.Permissions.locks_for(channel, tool, %{}) != []
  rescue
    _ -> true
  end

  defp tool_names do
    safe(
      fn ->
        Crane.ExpertiseDirectoryServer.describe_all_tools()
        |> Enum.map(&to_string(dget(&1, :name)))
      end,
      []
    )
  end

  defp pipeline_statuses do
    safe(fn -> Crane.Governance.PipelineServer.list() end, [])
    |> Map.new(fn p -> {to_string(field(p, :id)), to_string(field(p, :status))} end)
  end

  defp topic_statuses do
    safe(
      fn ->
        "improvement:curiosity"
        |> EventLog.recent(2000)
        |> Crane.Improvement.CuriosityLoop.reconstruct_topics()
        |> Map.new(fn {id, t} -> {id, t["status"]} end)
      end,
      %{}
    )
  end

  defp curiosity_events,
    do: safe(fn -> EventLog.recent(@curiosity_stream, @replay_window) end, [])

  defp recent_topic_titles(events) do
    cutoff = Date.utc_today() |> Date.add(-@topic_cooldown_days) |> Date.to_iso8601()

    safe(
      fn ->
        events
        |> Crane.Improvement.CuriosityLoop.reconstruct_topics()
        |> Map.values()
        |> Enum.filter(fn t ->
          t["status"] not in ["resolved", "abandoned"] or to_string(t["added_at"]) >= cutoff
        end)
        |> MapSet.new(& &1["title"])
      end,
      MapSet.new()
    )
  end

  defp module_summary(name) do
    mod = String.to_existing_atom("Elixir." <> name)
    SelfModel.summary(mod)
  rescue
    _ -> nil
  end

  defp field(%{} = m, k), do: Map.get(m, k, Map.get(m, to_string(k)))

  defp event_type(e), do: to_string(Map.get(e, :type))

  defp append(type, payload) do
    safe(fn -> EventLog.append(@stream, type, payload) end, :ok)
  end

  defp read_json(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{} = m} <- Jason.decode(raw),
         do: m,
         else: (_ -> %{})
  end

  defp write_json(path, data) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(data))
    File.rename!(tmp, path)
  rescue
    e ->
      Logger.warning(
        "[self_knowledge] could not persist fingerprint at #{path}: #{Exception.message(e)}"
      )
  end

  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
