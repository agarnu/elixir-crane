# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Wake do
  @moduledoc """
  Plans and, when enabled, carries out the waking of governance actors for open pipelines and
  for items addressed to them. It decides which roster members to wake, which to drive through
  a stance driver, and which to skip, and records each decision on the wake channel. The
  wake_mode setting selects observe (record only), enact (also cast positions, acknowledge
  pipelines and dispatch wakes) or off. Targets are capped per pipeline, and skipped members
  are labelled over_cap, no_context or unknown. It also builds the wake payloads and goal text
  for second-round votes and code-change ratifications.
  - channel/0 returns the event channel name.
  - mode/0 reads the wake_mode application key, defaulting to observe.
  - on_pipeline_opened/1 plans wakes when a pipeline opens and may return operations to apply.
  - on_item_addressed/1 records a would-wake event for an addressee without dispatching it.
  - tick/0 re-examines open pipelines under a per-tick budget.
  """

  require Logger

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{AskedBefore, Pipeline, PipelineServer, StanceDriver, VoteContext}

  @stream "governance"
  @channel "wake"
  @acting ~w(active idle)
  @default_max_targets 5
  @default_max_per_tick 5
  @wake_max_steps 6
  @subject_budget 1800
  @gate_note " An assent or a dissent from a job that has read neither the proposal nor a record it points to " <>
               "is refused; an abstain needs no read."
  @second_round_gate_note " An assent or a dissent from a job that has read neither the proposal nor a record it " <>
                            "points to is refused."
  @modes [:observe, :enact, :off]

  @spec channel() :: String.t()
  def channel, do: @channel

  @spec mode() :: :observe | :enact | :off
  def mode do
    case Application.get_env(:crane, :wake_mode, :observe) do
      m when m in @modes -> m
      _ -> :observe
    end
  end

  @spec on_pipeline_opened(term()) :: :ok | {:ops, [term()]}
  def on_pipeline_opened(%Pipeline{status: :open} = p) do
    case mode() do
      :off ->
        :ok

      :observe ->
        case would_wake_for(p) do
          %{targets: [], driven: [], skipped: []} -> :ok
          plan -> emit("would_wake", plan)
        end

      :enact ->
        case would_wake_for(p) do
          %{targets: [], driven: [], skipped: []} ->
            :ok

          plan ->
            {position_ops, driven_done, driver_skips} = driven_ops(p, plan)
            {ack_ops, woken, wake_skips} = dispatch_wakes(p, plan, :spawn)

            emit(
              "wake",
              plan
              |> Map.put(:driven, driven_done)
              |> Map.put(:woken, woken)
              |> Map.update!(:skipped, &(&1 ++ driver_skips ++ wake_skips))
            )

            return_malformed(p, plan, :spawn)

            case position_ops ++ ack_ops do
              [] -> :ok
              ops -> {:ops, ops}
            end
        end
    end
  rescue
    e ->
      Logger.warning("[wake] on_pipeline_opened failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[wake] on_pipeline_opened exited: #{inspect(reason)}")
      :ok
  end

  def on_pipeline_opened(_), do: :ok

  @spec on_item_addressed(map()) :: :ok
  def on_item_addressed(%{"addressee" => addressee} = item) when is_binary(addressee) do
    if mode() != :off do
      case classify(addressee, nil, []) do
        {:ok, id} ->
          emit("would_wake", %{
            occasion: "item_addressed",
            item_id: item["id"],
            item_title: item["title"] || item["task"],
            targets: [id],
            driven: [],
            skipped: [],
            enact_arm:
              "board pickup is not granted on the wake channel (it grants cast_position only)"
          })

        {:skip, _id, :unknown} ->
          :ok

        {:skip, id, reason} ->
          emit("would_wake", %{
            occasion: "item_addressed",
            item_id: item["id"],
            item_title: item["title"] || item["task"],
            targets: [],
            driven: [],
            skipped: [%{id: id, reason: to_string(reason)}]
          })
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("[wake] on_item_addressed failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[wake] on_item_addressed exited: #{inspect(reason)}")
      :ok
  end

  def on_item_addressed(_), do: :ok

  @spec would_wake_for(Pipeline.t()) :: map()
  def would_wake_for(%Pipeline{} = p) do
    roster = roster_of(p)
    cap = max_targets()
    driven = StanceDriver.driven_members(p, List.delete(roster, p.proposed_by))
    driven_ids = Enum.map(driven, &elem(&1, 0))

    {targets, skipped} =
      roster
      |> Enum.reject(&(&1 in driven_ids))
      |> Enum.map(&classify(&1, p.proposed_by, []))
      |> Enum.reduce({[], []}, fn
        {:ok, id}, {t, s} -> {[id | t], s}
        {:skip, id, reason}, {t, s} -> {t, [%{id: id, reason: to_string(reason)} | s]}
      end)

    targets = Enum.reverse(targets)
    malformed? = VoteContext.malformed?(p)
    {targets, no_context} = if malformed?, do: {[], targets}, else: {targets, []}

    {kept, over} = Enum.split(targets, cap)

    stakeholders = stakeholders_of(p)

    %{
      occasion: "pipeline_opened",
      pipeline: p.id,
      kind: to_string(p.kind),
      electorate: electorate_of(p),
      proposed_by: p.proposed_by,
      targets: kept,
      driven: Enum.map(driven, fn {actor, mod} -> %{actor: actor, driver: inspect(mod)} end),
      skipped:
        Enum.reverse(skipped) ++
          Enum.map(over, &%{id: &1, reason: "over_cap"}) ++
          Enum.map(no_context, &%{id: &1, reason: "no_context"}),
      max_targets: cap,
      context: VoteContext.refs(p),
      level: Map.get(stakeholders, "level"),
      active_now: Enum.filter(kept, &(&1 in (Map.get(stakeholders, "active_now") || [])))
    }
  end

  @spec tick() :: map()
  def tick do
    if mode() == :enact do
      open = Enum.filter(PipelineServer.list(), &(&1.status == :open and roster_of(&1) != []))

      open
      |> Enum.reduce(%{driven: 0, woken: 0, skipped: 0, budget: max_per_tick()}, &backstop/2)
      |> Map.delete(:budget)
      |> Map.put(:examined, length(open))
    else
      %{driven: 0, woken: 0, skipped: 0, disabled: ":wake_mode #{inspect(mode())}"}
    end
  rescue
    e ->
      Logger.warning("[wake] tick failed: #{Exception.message(e)}")
      %{driven: 0, woken: 0, skipped: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[wake] tick failed: #{inspect(reason)}")
      %{driven: 0, woken: 0, skipped: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp backstop(%Pipeline{} = p, acc) do
    plan = would_wake_for(p)
    pending_driven = Enum.reject(plan.driven, &Pipeline.effective_position(p, &1.actor))
    {position_ops, driven_done, driver_skips} = driven_ops(p, %{plan | driven: pending_driven})

    cast =
      Enum.count(position_ops, fn {:position, actor, stance, opts} ->
        match?({:ok, _}, PipelineServer.position(PipelineServer, p.id, actor, stance, opts))
      end)

    over_cap = for %{reason: "over_cap", id: id} <- plan.skipped, do: id

    pending_targets =
      (plan.targets ++ over_cap)
      |> Enum.reject(fn a ->
        Map.has_key?(p.acks, a) or
          (Pipeline.effective_position(p, a) != nil and not Pipeline.owes_second_round?(p, a))
      end)
      |> Enum.take(acc.budget)

    {ack_ops, woken, wake_skips} = dispatch_wakes(p, %{plan | targets: pending_targets}, :sync)

    Enum.each(ack_ops, fn {:acknowledge, actor} ->
      PipelineServer.acknowledge(PipelineServer, p.id, actor)
    end)

    return_malformed(p, plan, :sync)

    if cast > 0 or woken != [] or driver_skips != [] or wake_skips != [] do
      emit("wake", %{
        occasion: "backstop",
        pipeline: p.id,
        kind: to_string(p.kind),
        driven: driven_done,
        woken: woken,
        skipped: driver_skips ++ wake_skips
      })
    end

    %{
      acc
      | driven: acc.driven + cast,
        woken: acc.woken + length(woken),
        skipped: acc.skipped + length(driver_skips) + length(wake_skips),
        budget: acc.budget - length(woken)
    }
  rescue
    e ->
      Logger.warning("[wake] backstop failed for #{p.id}: #{Exception.message(e)}")
      acc
  catch
    :exit, reason ->
      Logger.warning("[wake] backstop exited for #{p.id}: #{inspect(reason)}")
      acc
  end

  @spec wake_second_round(Pipeline.t(), GenServer.server()) :: [String.t()]
  def wake_second_round(p, server \\ PipelineServer)

  def wake_second_round(%Pipeline{second_round: %{members: members}} = p, server) do
    targets =
      Enum.filter(
        members,
        &(is_binary(&1) and Pipeline.owes_second_round?(p, &1) and not Map.has_key?(p.acks, &1))
      )

    plan = %{
      occasion: "second_round",
      pipeline: p.id,
      kind: to_string(p.kind),
      targets: targets,
      skipped: []
    }

    case mode() do
      :enact ->
        {ack_ops, woken, skips} = dispatch_wakes(p, %{targets: targets}, :sync)

        Enum.each(ack_ops, fn {:acknowledge, actor} ->
          PipelineServer.acknowledge(server, p.id, actor)
        end)

        emit("wake", %{plan | skipped: skips} |> Map.put(:woken, woken))
        woken

      :observe ->
        emit("would_wake", plan)
        []

      :off ->
        []
    end
  rescue
    e ->
      Logger.warning("[wake] wake_second_round failed for #{p.id}: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("[wake] wake_second_round exited for #{p.id}: #{inspect(reason)}")
      []
  end

  def wake_second_round(%Pipeline{}, _server), do: []

  @spec wake_job_payload(Pipeline.t(), String.t(), String.t()) :: map()
  def wake_job_payload(%Pipeline{} = p, actor, asked \\ "")
      when is_binary(actor) and is_binary(asked) do
    %{
      "goal" => wake_goal(p, actor, asked),
      "max_steps" => @wake_max_steps,
      "channel" => @channel,
      "actor_id" => actor,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: @channel},
      "completion_condition" => {:position_cast, p.id},
      "routing_profile" => "stronger",
      "code_reading" => code_vote?(p),
      "wake" => %{
        "occasion" =>
          if(Pipeline.second_round_member?(p, actor), do: "second_round", else: "pipeline_opened"),
        "pipeline" => p.id
      }
    }
  end

  @spec code_vote?(Pipeline.t()) :: boolean()
  def code_vote?(%Pipeline{subject: %{"action" => "code_change:ratify"}}), do: true
  def code_vote?(%Pipeline{}), do: false

  @doc false
  def wake_goal(%Pipeline{} = p, actor, asked \\ "") do
    if Pipeline.second_round_member?(p, actor),
      do: second_round_goal(p, actor, asked),
      else: first_round_goal(p, actor, asked)
  end

  @spec asked_before_block(Pipeline.t(), boolean()) :: String.t()
  def asked_before_block(%Pipeline{} = p, row?) do
    case AskedBefore.mode() do
      :off ->
        ""

      mode ->
        list_fn = Application.get_env(:crane, :asked_before_list_fn, &PipelineServer.list/0)

        case AskedBefore.summary(list_fn.(), p) do
          nil ->
            ""

          summary ->
            if row?, do: emit("asked_before", AskedBefore.row(p, summary, mode))
            if mode == :enact, do: AskedBefore.block(summary), else: ""
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("wake.asked_before_block", e)
      ""
  catch
    kind, reason ->
      Crane.FailSoft.record("wake.asked_before_block", {kind, reason})
      ""
  end

  defp with_asked_before(payload, %Pipeline{} = p, actor, row?) do
    case asked_before_block(p, row?) do
      "" -> payload
      asked -> Map.put(payload, "goal", wake_goal(p, actor, asked))
    end
  rescue
    e ->
      Crane.FailSoft.record("wake.with_asked_before", e)
      payload
  end

  defp first_round_goal(%Pipeline{} = p, actor, asked) do
    {:quorum, %{required: required, rule: rule}} =
      case p.threshold do
        {:quorum, _} = q -> q
        _ -> {:quorum, %{required: 1, rule: :simple_majority}}
      end

    roster = roster_of(p)

    cast_so_far =
      case Pipeline.effective_positions(p) do
        none when map_size(none) == 0 ->
          "none yet"

        positions ->
          Enum.map_join(positions, "; ", fn {a, r} ->
            "#{a}: #{r.stance}" <>
              if(is_binary(r.defense), do: " — #{truncate(r.defense, 200)}", else: "")
          end)
      end

    """
    GOVERNANCE VOTE — a request for your judgment, not for your agreement. You are \
    #{actor}, #{membership_phrase(p, actor)}, and your vote is asked on pipeline #{p.id} \
    (kind: #{p.kind}), proposed by #{p.proposed_by} at #{p.proposed_at}. Threshold: \
    #{required} of #{length(roster)} (#{rule}). Roster: #{Enum.join(roster, ", ")}.

    Proposal:
    #{render_subject(p.subject)}#{code_change_block(p.subject)}

    Positions so far: #{cast_so_far}.#{read_line(p)}#{asked}

    You were reached because you are a member of this electorate, not because an answer \
    is expected of you. No position is the right one in advance: assent, dissent and \
    abstain are equally valid outcomes of this job, and nobody has asked you to approve. \
    Judge the proposal on its merits, against what you know and what you would need from \
    it in your own work; a dissent with a reason is as useful as an assent. If the matter \
    is outside your knowledge or your judgment, abstain and say so.

    Cast exactly one position with cast_position (pipeline="#{p.id}", position="assent" | \
    "dissent" | "abstain", rationale=one or two sentences in your own words, naming what you \
    read). This job is only your vote: do not do the work the proposal describes, do not \
    delegate, do not research beyond the proposal and the records it points to. One cast \
    is the whole job: it ends as soon as cast_position returns cast: true, and a second \
    cast would only replace your first. If cast_position says the pipeline is closed, it \
    was decided without you: call done with status "blocked" and say so.
    """
    |> String.trim()
  end

  defp second_round_goal(%Pipeline{} = p, actor, asked) do
    {:quorum, %{required: required, rule: rule}} =
      case p.threshold do
        {:quorum, _} = q -> q
        _ -> {:quorum, %{required: 1, rule: :simple_majority}}
      end

    roster = roster_of(p)
    members = p.second_round.members

    cast_so_far =
      p
      |> Pipeline.effective_positions()
      |> Enum.map_join("; ", fn {a, r} ->
        "#{a}: #{r.stance}" <>
          if(is_binary(r.defense), do: " — #{truncate(r.defense, 200)}", else: "")
      end)

    """
    GOVERNANCE VOTE, SECOND ROUND — a request for your judgment, not for your agreement. You are \
    #{actor}, #{membership_phrase(p, actor)}. Pipeline #{p.id} (kind: #{p.kind}), proposed by \
    #{p.proposed_by} at #{p.proposed_at}, is deadlocked because of abstentions: with the abstentions \
    standing, neither side can reach #{required} of #{length(roster)} (#{rule}). Roster: #{Enum.join(roster, ", ")}.

    Proposal:
    #{render_subject(p.subject)}#{code_change_block(p.subject)}

    Positions so far: #{cast_so_far}.#{read_line(p, :second_round)}#{asked}

    You abstained in the first round. This second round asks only the members who abstained \
    (#{Enum.join(members, ", ")}); the positions others took stand and are not asked again, and nobody new \
    is added. In this round abstention is NOT a legal move: the pipeline refuses it. Take a side — assent or \
    dissent — on the merits, against what you know and what you would need from it in your own work. Neither \
    side is expected of you; a dissent with a reason is as useful as an assent. If you are unsure, read the \
    proposal and the records it points to, then decide which side the evidence you read supports better, \
    and say what still leaves you unsure in your rationale.

    Cast exactly one position with cast_position (pipeline="#{p.id}", position="assent" | "dissent", \
    rationale=one or two sentences in your own words, naming what you read). This job is only your vote: do \
    not do the work the proposal describes, do not delegate, do not research beyond the proposal and the \
    records it points to. One cast is the whole job: it ends as soon as cast_position returns cast: true. If \
    cast_position says the pipeline is closed, it was decided without you: call done with status "blocked" \
    and say so.
    """
    |> String.trim()
  end

  defp read_line(%Pipeline{} = p, :second_round) do
    p |> read_line() |> String.replace(@gate_note, @second_round_gate_note)
  end

  defp read_line(%Pipeline{id: id, subject: %{"readable" => r}}) when is_binary(r) do
    "\n\nThe proposal above is cut to a summary. Read it whole FIRST: pipeline_read pipeline=\"#{id}\" — " <>
      "#{String.slice(r, 0, 300)}. Reading this one record is part of voting on it; nothing else is." <>
      @gate_note
  end

  defp read_line(%Pipeline{id: id} = p) do
    case VoteContext.refs(p) do
      [] ->
        "\n\nRead the proposal whole FIRST: pipeline_read pipeline=\"#{id}\"." <> @gate_note

      refs ->
        shown = Enum.take(refs, 4)
        more = if length(refs) > 4, do: " (and #{length(refs) - 4} more)", else: ""

        "\n\nThis proposal is about #{Enum.join(shown, ", ")}#{more}. Read #{if length(refs) == 1, do: "it", else: "them"} FIRST: " <>
          "pipeline_read pipeline=\"#{id}\" returns the proposal whole and lists what it points to; " <>
          "pipeline_read pipeline=\"#{id}\" job=\"<id>\" returns one record it points to (add from=<n> to continue a long one). " <>
          "Reading what the proposal points to is part of voting on it; nothing else is." <>
          @gate_note
    end
  end

  defp membership_phrase(%Pipeline{} = p, actor) do
    case recruited_level(p, actor) do
      level when is_binary(level) ->
        "drawn by random sample from the #{level} level: this proposal's own electorate could not reach " <>
          "its quorum, so it was widened to the next level of aggregation, and your seat counts like any other"

      nil ->
        membership_phrase(p)
    end
  end

  defp membership_phrase(%Pipeline{} = p) do
    case stakeholders_of(p) do
      %{"level" => "plane", "planes" => [_ | _] = planes} ->
        "a member of plane #{Enum.join(planes, ", ")} (this proposal affects the whole plane, " <>
          "including work of yours that does not touch it directly)"

      %{"level" => level} when is_binary(level) ->
        "a member of the #{level}-level electorate this proposal affects"

      _ ->
        "a member of the electorate"
    end
  end

  defp render_subject(subject) when is_map(subject) do
    subject
    |> without_digest()
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join("\n", fn {k, v} -> "  #{k}: #{truncate(render_value(v), 500)}" end)
    |> truncate(@subject_budget)
  end

  defp render_subject(other), do: truncate(inspect(other), @subject_budget)
  @digest_budget 2_400

  defp without_digest(
         %{"action" => "code_change:ratify", "change" => %{"digest" => [_ | _]}} = subject
       ),
       do: Map.drop(subject, ["change", "rationale"])

  defp without_digest(%{"change" => %{} = c} = subject),
    do: Map.put(subject, "change", Map.drop(c, ["digest", "diff"]))

  defp without_digest(subject), do: subject

  @spec code_change_text(map()) :: String.t()
  def code_change_text(subject) when is_map(subject), do: code_change_block(subject)

  defp code_change_block(
         %{"action" => "code_change:ratify", "change" => %{"digest" => [_ | _] = lines} = change} =
           subject
       ) do
    sentences =
      lines |> Enum.map_join("\n", &("    - " <> &1)) |> cut_block(@digest_budget, "digest")

    changed =
      case change["diff"] do
        d when is_binary(d) and d != "" ->
          heading =
            if Crane.Code.ChangeDigest.with_context?(d),
              do:
                "The changed lines, each with two unchanged lines around it (- before, + after, a space = unchanged; @@ starts a new place in the file):",
              else: "The changed lines (- before, + after):"

          "\n  " <>
            heading <> "\n" <> (d |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1)))

        _ ->
          ""
      end

    "\n\n  The author's account of the change (its own words, as filed):\n" <>
      account(change["title"], subject["rationale"]) <>
      "\n  The change, as crane's own records hold it (computed by crane, not written by its author):\n" <>
      change_facts(change) <>
      "\n  What the change does to the code (computed by crane from the old and the new source, " <>
      "not written by its author):\n" <>
      sentences <>
      changed <>
      "\n  The rationale above is the author's account of the change; the digest is the change. " <>
      "Judge the change: if the digest shows something the rationale does not account for, or says " <>
      "does not happen, name that line in your rationale. On a code change one reasoned dissent " <>
      "holds the proposal until its author files a corrected one or the operator overrides it."
  end

  defp code_change_block(%{"action" => "code_change:ratify"}),
    do:
      "\n\n  (This code change carries no digest of what it changes: judge it from the changed lines " <>
        "pipeline_read shows, or the author's record, not from the rationale alone.)"

  defp code_change_block(_), do: ""

  defp cut_block(text, budget, what) do
    if String.length(text) > budget,
      do:
        String.slice(text, 0, budget) <>
          "… [#{what} cut here at #{budget} characters; pipeline_read shows them whole]",
      else: text
  end

  @rationale_budget 2_400

  @gates_are_codes "The gates are computed by code, and a proposal whose rung's gates are not all met needs " <>
                     "the operator's sign-off whatever this vote decides; they are not yours to enforce. " <>
                     "Your vote is on the change itself."

  defp account(title, rationale) do
    [
      is_binary(title) && title != "" && "    title: #{truncate(title, 300)}",
      is_binary(rationale) && rationale != "" &&
        "    rationale: " <> cut_block(rationale, @rationale_budget, "rationale")
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  defp change_facts(change) do
    [
      fact("files", files_line(change["files"])),
      fact("build", build_line(change["evidence"])),
      fact("answers", need_line(change["need"])),
      fact("class", class_line(change)),
      fact("ladder", ladder_line(change)),
      fact("reviews", reviews_line(change["reviews"]))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp fact(_label, nil), do: nil
  defp fact(_label, ""), do: nil
  defp fact(label, value), do: "    #{label}: #{truncate(value, 900)}"

  defp files_line([_ | _] = files) do
    Enum.map_join(files, ", ", fn f ->
      to_string(f["path"]) <> if(f["delete"] == true, do: " (deleted)", else: "")
    end)
  end

  defp files_line(_), do: nil

  defp build_line(%{"build_id" => id} = ev) when is_binary(id) do
    files = ev["test_files"]
    in_files = if is_list(files), do: " in #{length(files)} test file(s)", else: ""

    matches =
      case ev["matches"] do
        true -> "the build is of the filed bytes"
        false -> "the build is NOT of the filed bytes"
        _ -> "whether the build is of the filed bytes is not recorded"
      end

    "#{id}, status #{ev["status"]}, compile exit #{inspect(ev["compile_exit"])}, " <>
      "#{inspect(ev["tests"])} tests and #{inspect(ev["failures"])} failures#{in_files}; #{matches}"
  end

  defp build_line(_), do: "no build was filed with it"

  defp need_line(%{"id" => id} = need) when is_binary(id),
    do: "#{id} (#{need["kind"] || "kind not recorded"})"

  defp need_line(_), do: nil

  defp class_line(change) do
    parts =
      [
        change["class"] && "class #{change["class"]}",
        change["zone"] && "zone #{change["zone"]}",
        change["touches_governance"] == true && "touches governance code",
        match?([_ | _], change["concerns"]) &&
          "policy concerns: #{Enum.join(change["concerns"], ", ")}"
      ]
      |> Enum.filter(&is_binary/1)

    if parts == [], do: nil, else: Enum.join(parts, "; ")
  end

  defp ladder_line(%{"rung" => rung, "gates" => %{} = gates}) when is_binary(rung) do
    states = fn names ->
      Enum.map_join(names, ", ", &"#{&1} (#{Map.get(gates, &1) || "not recorded"})")
    end

    case Enum.find(Crane.Code.Ladder.rungs(), &(Atom.to_string(&1.id) == rung)) do
      %{gates: required, name: name} ->
        required = Enum.map(required, &Atom.to_string/1)
        unmet = Enum.reject(required, &(Map.get(gates, &1) in ["met", "n/a"]))
        other = gates |> Map.keys() |> Enum.sort() |> Enum.reject(&(&1 in required))

        required_part =
          if unmet == [],
            do: "every gate this rung requires is met (#{Enum.join(required, ", ")})",
            else:
              "of the gates this rung requires, not met: #{Enum.join(unmet, ", ")}; met: " <>
                (required |> Enum.reject(&(&1 in unmet)) |> Enum.join(", "))

        other_part =
          if other == [], do: "", else: "; not required at this rung: #{states.(other)}"

        "rung #{rung} (#{name}); " <> required_part <> other_part <> ". " <> @gates_are_codes

      nil ->
        "#{rung}: not one of the ladder's rungs, so no gate set applies; gates as computed: #{states.(Enum.sort(Map.keys(gates)))}. " <>
          @gates_are_codes
    end
  end

  defp ladder_line(_), do: nil

  defp reviews_line([_ | _] = reviews) do
    Enum.map_join(reviews, "; ", fn r ->
      "#{r["reviewer"]}: #{r["verdict"]}" <>
        if(r["notes"], do: " — #{truncate(to_string(r["notes"]), 200)}", else: "")
    end)
  end

  defp reviews_line(_), do: nil

  defp render_value(v) when is_binary(v), do: v
  defp render_value(v), do: inspect(v, limit: 40, printable_limit: 400)

  defp truncate(s, n) when is_binary(s) and byte_size(s) > n, do: binary_part(s, 0, n) <> "…"
  defp truncate(s, _n) when is_binary(s), do: s

  defp return_malformed(%Pipeline{} = p, %{skipped: skipped} = plan, how) do
    withheld = for %{reason: "no_context", id: id} <- skipped, do: id

    if withheld != [] do
      author? = is_binary(p.proposed_by) and EDS.get_soul(p.proposed_by) != nil
      nobody_else? = Map.get(plan, :driven, []) == [] and Map.get(plan, :targets, []) == []

      reason =
        "returned to #{p.proposed_by}: the subject names no record, no actor and no author's text (VoteContext.malformed?/1); #{length(withheld)} voter(s) withheld"

      returned =
        if author? do
          board_fn = Application.get_env(:crane, :wake_board_fn, &Crane.AddressBoard.create/1)

          case board_fn.(%{
                 "title" => "Revise vote call #{p.id}: it points at nothing to judge",
                 "addressee" => p.proposed_by,
                 "channel" => "governance",
                 "source_id" => "vote-call-malformed:#{p.id}",
                 "context" =>
                   "Your #{p.kind} proposal #{p.id} names no record, no actor and no summary, so none of its " <>
                     "#{length(withheld)} voter(s) (#{Enum.join(withheld, ", ")}) was woken: a vote on an empty question " <>
                     "is a guess. It was withdrawn. Propose again with what the vote is about — the records it concerns " <>
                     "(subject \"context\": [ids]) and a summary of why."
               }) do
            {:ok, _} -> p.proposed_by
            _ -> nil
          end
        end

      withdrawn =
        if nobody_else? and p.status == :open do
          case how do
            :spawn ->
              spawn(fn -> PipelineServer.withdraw(PipelineServer, p.id, "system:wake", reason) end)

              :requested

            :sync ->
              case PipelineServer.withdraw(PipelineServer, p.id, "system:wake", reason) do
                {:ok, _} -> true
                _ -> false
              end
          end
        else
          false
        end

      emit("vote_call_malformed", %{
        pipeline: p.id,
        kind: to_string(p.kind),
        proposed_by: p.proposed_by,
        withheld: withheld,
        returned_to: returned,
        withdrawn: withdrawn,
        reason: reason
      })
    end

    :ok
  rescue
    e ->
      Logger.warning("[wake] malformed-call return failed for #{p.id}: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[wake] malformed-call return exited for #{p.id}: #{inspect(reason)}")
      :ok
  end

  defp driven_ops(%Pipeline{} = p, %{driven: driven}) do
    driven
    |> Enum.group_by(& &1.driver, & &1.actor)
    |> Enum.reduce({[], [], []}, fn {driver_name, actors}, {ops, done, skips} ->
      mod = Enum.find(StanceDriver.drivers(), &(inspect(&1) == driver_name))

      case mod && StanceDriver.stances_of(mod, p, actors) do
        {:ok, stances} ->
          new_ops =
            Enum.map(stances, fn s ->
              {:position, s.actor, s.stance,
               [
                 defense: s.defense,
                 evidence: Map.merge(Map.get(s, :evidence) || %{}, %{"driven_by" => driver_name}),
                 hold: Map.get(s, :hold, false) == true and s.stance == :dissent
               ]}
            end)

          computed =
            Enum.map(
              stances,
              &%{actor: &1.actor, driver: driver_name, stance: to_string(&1.stance)}
            )

          missing = actors -- Enum.map(stances, & &1.actor)

          {ops ++ new_ops, done ++ computed,
           skips ++ Enum.map(missing, &%{id: &1, reason: "driver_no_stance"})}

        {:error, reason} ->
          {ops, done,
           skips ++
             Enum.map(
               actors,
               &%{id: &1, reason: "driver_failed", detail: inspect(reason, limit: 20)}
             )}

        nil ->
          {ops, done, skips ++ Enum.map(actors, &%{id: &1, reason: "driver_unregistered"})}
      end
    end)
  end

  defp dispatch_wakes(_p, %{targets: []}, _how), do: {[], [], []}

  defp dispatch_wakes(%Pipeline{} = p, %{targets: targets}, how) do
    if Crane.Eligibility.eligible?(:wake) do
      targets
      |> Enum.with_index()
      |> Enum.reduce({[], [], []}, fn {actor, index}, {acks, woken, skips} ->
        payload = wake_job_payload(p, actor)
        row? = index == 0

        case how do
          :spawn ->
            spawn(fn -> payload |> with_asked_before(p, actor, row?) |> enqueue(p, actor) end)
            {acks ++ [{:acknowledge, actor}], woken ++ [actor], skips}

          :sync ->
            case payload |> with_asked_before(p, actor, row?) |> enqueue(p, actor) do
              {:ok, _job} ->
                {acks ++ [{:acknowledge, actor}], woken ++ [actor], skips}

              {:error, reason} ->
                {acks, woken,
                 skips ++
                   [%{id: actor, reason: "enqueue_failed", detail: inspect(reason, limit: 20)}]}
            end
        end
      end)
    else
      {[], [], Enum.map(targets, &%{id: &1, reason: "ineligible_window"})}
    end
  end

  defp enqueue(payload, p, actor) do
    enqueue_fn = Application.get_env(:crane, :wake_enqueue_fn, &default_enqueue/1)

    case enqueue_fn.(payload) do
      {:ok, job_id} = ok ->
        emit("wake_dispatched", %{pipeline: p.id, actor: actor, job_id: job_id})
        ok

      {:error, reason} = err ->
        emit("wake_enqueue_failed", %{
          pipeline: p.id,
          actor: actor,
          reason: inspect(reason, limit: 20)
        })

        err

      other ->
        emit("wake_enqueue_failed", %{
          pipeline: p.id,
          actor: actor,
          reason: inspect(other, limit: 20)
        })

        {:error, other}
    end
  rescue
    e ->
      emit("wake_enqueue_failed", %{pipeline: p.id, actor: actor, reason: Exception.message(e)})
      {:error, e}
  catch
    :exit, reason ->
      emit("wake_enqueue_failed", %{
        pipeline: p.id,
        actor: actor,
        reason: inspect(reason, limit: 20)
      })

      {:error, {:exit, reason}}
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp roster_of(%Pipeline{scope: %{descriptor: %{"roster" => roster}}}) when is_list(roster),
    do: Enum.filter(roster, &is_binary/1)

  defp roster_of(_), do: []

  defp electorate_of(%Pipeline{scope: %{descriptor: %{"electorate" => e}}}) when is_binary(e),
    do: e

  defp electorate_of(_), do: nil

  defp stakeholders_of(%Pipeline{scope: %{descriptor: %{"stakeholders" => block}}})
       when is_map(block),
       do: block

  defp stakeholders_of(_), do: %{}

  defp recruited_level(
         %Pipeline{scope: %{descriptor: %{"escalation" => %{"drawn" => drawn}}}},
         actor
       )
       when is_list(drawn) do
    Enum.find_value(drawn, fn
      %{"level" => level, "actors" => actors} when is_list(actors) ->
        if actor in actors, do: to_string(level)

      _ ->
        nil
    end)
  end

  defp recruited_level(_, _), do: nil

  defp classify(id, proposer, _opts) when is_binary(id) do
    cond do
      id == proposer ->
        {:skip, id, :proposer}

      true ->
        case EDS.get_soul(id) do
          nil ->
            {:skip, id, :unknown}

          soul ->
            status = to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
            agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0

            cond do
              status not in @acting -> {:skip, id, :not_acting}
              agency < 1 -> {:skip, id, :not_agentic}
              true -> {:ok, id}
            end
        end
    end
  end

  defp classify(id, _proposer, _opts), do: {:skip, inspect(id), :unknown}

  defp max_targets, do: Application.get_env(:crane, :wake_max_targets, @default_max_targets)
  defp max_per_tick, do: Application.get_env(:crane, :wake_max_per_tick, @default_max_per_tick)

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :wake_emitter, &Crane.EventLog.append/3)
    emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[wake] #{type} record failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[wake] #{type} record failed: #{inspect(reason)}")
      :ok
  end
end
