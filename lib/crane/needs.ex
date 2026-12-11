# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Needs do
  @moduledoc """
  Resolves a capability requested during a job into a single outcome that says what the caller
  should do next: in_flight, routable, unstaffed, spawn_warranted, or escalate. It owns the
  in-flight join check, the staffing and spawn-evidence decisions it reports, the rendering of
  results for callers, and the demand events written when a delegate needs a capability
  nothing provides.
  - resolve/2 returns the need map for a capability and its context
  - render/1 strips internal fields before a need is shown
  - join_mode/0 reads the needs_join_mode setting, observe or enact
  - question_in/1 pulls a question sentence out of text
  """

  require Logger

  alias Crane.{EventLog, ExpertiseDirectoryServer, WorkRegistry}
  alias Crane.Needs.SpawnPolicy

  @type need :: %{
          required(:outcome) =>
            :in_flight | :routable | :unstaffed | :spawn_warranted | :escalate,
          required(:capability) => String.t(),
          required(:next) => String.t(),
          optional(atom()) => term()
        }
  @goal_similarity_floor 0.72

  @spec resolve(String.t(), keyword()) :: need()
  def resolve(capability, ctx \\ [])

  def resolve(capability, ctx) when is_binary(capability) and capability != "" do
    job_id = ctx[:job_id]
    root = ctx[:root] || root_of(job_id)
    goal = ctx[:goal]

    flight = in_flight(root, capability, job_id, goal, ctx[:work_tags])

    need =
      cond do
        flight.match != nil ->
          in_flight_need(capability, flight.match, join_mode())

        (hit = routable(capability, ctx)) != nil ->
          {via, actor_id} = hit

          %{
            outcome: :routable,
            capability: capability,
            actor_id: actor_id,
            via: via,
            next:
              "actor '#{actor_id}' holds '#{capability}' and is routable (via #{via}): " <>
                "delegate to it with capability \"#{capability}\" and a goal that names exactly what you need back."
          }

        (holders = unroutable_holders(capability)) != [] ->
          staffing =
            Crane.Governance.Admission.staff(holders,
              capability: capability,
              from_actor: ctx[:from_actor],
              channel: ctx[:channel],
              job_id: job_id,
              seam: ctx[:seam] || :needs
            )

          %{
            outcome: :unstaffed,
            capability: capability,
            holders: holders,
            disposition: staffing.disposition,
            next:
              "'#{capability}' is DECLARED by #{Enum.map_join(holders, ", ", &"#{&1.id} (#{&1.status})")} " <>
                "but none is routable — the capability exists and is unstaffed. Do not create another " <>
                "actor for it. " <>
                staffing.line <>
                " Even once admitted it serves the NEXT request, " <>
                "not this one. For this job: " <> escalate_sentence(ctx)
          }

        (cands = near_candidates(ctx)) != [] ->
          %{
            outcome: :escalate,
            capability: capability,
            reason: :near_candidates,
            to: escalate_to(ctx),
            candidates: cands,
            spawn_evidence: shadowed_spawn_evidence(capability, cands, ctx),
            next: miss_sentence(capability, :near_candidates, ctx) <> escalate_sentence(ctx)
          }

        true ->
          case SpawnPolicy.assess(capability, ctx) do
            {:warranted, evidence} ->
              record_spawn_warranted(capability, evidence, ctx)

              %{
                outcome: :spawn_warranted,
                capability: capability,
                evidence: evidence,
                next:
                  "no actor or tool provides '#{capability}' and this need has recurred " <>
                    "(#{evidence[:occasions] || evidence.jobs} distinct occasions, #{evidence.jobs} jobs, in " <>
                    "#{evidence.window_h} h). A new specialist appears " <>
                    "warranted — creating one is governance-gated (spawn_actor is :locked, strength :strong): " <>
                    "the route is request_mandate for spawn_actor, never a direct spawn, and a new actor " <>
                    "starts shadow and cannot serve THIS job. For this job: " <>
                    escalate_sentence(ctx)
              }

            {:not_warranted, reason} ->
              %{
                outcome: :escalate,
                capability: capability,
                reason: reason,
                to: escalate_to(ctx),
                next: miss_sentence(capability, reason, ctx) <> escalate_sentence(ctx)
              }
          end
      end

    need = with_advice(need, flight)
    emit(need, ctx)
    need
  rescue
    e ->
      Logger.warning("[needs] resolve failed for #{inspect(capability)}: #{Exception.message(e)}")

      %{
        outcome: :escalate,
        capability: capability,
        reason: :error,
        to: escalate_to(ctx),
        next: escalate_sentence(ctx)
      }
  catch
    :exit, reason ->
      Logger.warning("[needs] resolve exited for #{inspect(capability)}: #{inspect(reason)}")

      %{
        outcome: :escalate,
        capability: capability,
        reason: :error,
        to: escalate_to(ctx),
        next: escalate_sentence(ctx)
      }
  end

  def resolve(capability, ctx) do
    %{
      outcome: :escalate,
      capability: to_string(capability),
      reason: :no_capability,
      to: escalate_to(ctx),
      next: escalate_sentence(ctx)
    }
  end

  @spec reached_shadow([map()], keyword()) :: map()
  def reached_shadow(holders, ctx \\ []) when is_list(holders) do
    Crane.Governance.Admission.staff(holders, Keyword.put_new(ctx, :seam, :delegate))
  end

  @spec join_mode() :: :observe | :enact
  def join_mode do
    case Application.get_env(:crane, :needs_join_mode, :observe) do
      :enact -> :enact
      _ -> :observe
    end
  end

  @spec render(need()) :: map()
  def render(%{advice: %{} = a} = n),
    do: n |> Map.delete(:advice) |> render() |> Map.put(:in_flight_advice, a)

  def render(%{outcome: :in_flight} = n),
    do: %{
      outcome: :in_flight,
      job_id: n.job_id,
      actor_id: n.actor_id,
      since_s: n.since_s,
      what_next: n.next
    }

  def render(%{outcome: :routable} = n),
    do: %{outcome: :routable, actor_id: n.actor_id, via: n.via, what_next: n.next}

  def render(%{outcome: :unstaffed} = n),
    do: %{outcome: :unstaffed, holders: n.holders, admission: n[:disposition], what_next: n.next}

  def render(%{outcome: :spawn_warranted} = n),
    do: %{outcome: :spawn_warranted, evidence: n.evidence, what_next: n.next}

  def render(%{outcome: :escalate} = n), do: %{outcome: :escalate, to: n.to, what_next: n.next}

  @spec question_in(String.t() | nil) :: String.t() | nil
  def question_in(text) when is_binary(text) do
    sentences =
      text
      |> String.replace(~r/\s+/, " ")
      |> String.split(~r/(?<=[.?!])\s+/)
      |> Enum.map(&String.trim/1)

    Enum.find(sentences, fn s ->
      String.ends_with?(s, "?") or
        Regex.match?(
          ~r/^\s*(please\s+)?(provide|specify|clarify|confirm|tell me|let me know|i need (to know|the))\b/i,
          s
        )
    end)
    |> case do
      nil -> nil
      q -> String.slice(q, 0, 300)
    end
  end

  def question_in(_), do: nil

  defp in_flight(root, capability, job_id, goal, tags) when is_binary(root) do
    entries = WorkRegistry.in_flight(root, capability, job_id)

    Enum.reduce_while(entries, %{match: nil, advice: nil}, fn e, acc ->
      verdict =
        Crane.WorkIdentity.same_work?(
          Crane.WorkIdentity.manifest(goal, nil, tags),
          Crane.WorkIdentity.manifest(e.goal, nil, e[:tags])
        )

      case verdict do
        {:match, why} ->
          {:halt, %{acc | match: Map.put(e, :identity, why)}}

        {:distinct, why} ->
          jaro = Crane.WorkIdentity.jaro(goal, e.goal)
          advisory? = advisory?(verdict, goal, e.goal, jaro)
          note_declined(job_id, capability, e, goal, why, jaro, advisory?)

          if advisory? and acc.advice == nil,
            do: {:cont, %{acc | advice: e |> Map.put(:reason, why) |> Map.put(:jaro, jaro)}},
            else: {:cont, acc}
      end
    end)
  end

  defp in_flight(_, _, _, _, _), do: %{match: nil, advice: nil}
  defp advisory?({:distinct, {:advisory, _}}, _, _, _), do: true
  defp advisory?({:distinct, {:handles_differ, _}}, _, _, _), do: false
  defp advisory?({:distinct, :different_work_key}, _, _, _), do: false

  defp advisory?(_, goal, sibling_goal, jaro),
    do: is_nil(goal) or is_nil(sibling_goal) or jaro >= @goal_similarity_floor

  defp note_declined(job_id, capability, entry, goal, why, jaro, advisory?)
       when is_binary(job_id) do
    EventLog.append("job:#{job_id}", "join_declined", %{
      capability: capability,
      sibling: entry.job_id,
      reason: inspect(why),
      jaro: Float.round(jaro, 3),
      advisory: advisory?,
      old_rule_joined: is_nil(goal) or is_nil(entry.goal) or jaro >= @goal_similarity_floor
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_declined(_, _, _, _, _, _, _), do: :ok

  defp with_advice(need, %{advice: %{} = e}) do
    since_s = div(System.monotonic_time(:millisecond) - e.since_ms, 1000)

    Map.put(need, :advice, %{
      job_id: e.job_id,
      actor_id: e.actor_id,
      goal: e.goal,
      since_s: since_s,
      reason: e[:reason],
      jaro: e[:jaro] && Float.round(e[:jaro], 3),
      what_next:
        "job #{e.job_id} (#{e.actor_id || "generic"}) is working on something CLOSE to this under the same " <>
          "request (started #{since_s} s ago, goal: #{short(e.goal)}) but not provably the same work, so no " <>
          "join was made. If its result is what you need, collect it with join_job_ids [\"#{e.job_id}\"] " <>
          "instead of starting your own; otherwise proceed."
    })
  end

  defp with_advice(need, _), do: need

  defp in_flight_need(capability, entry, mode) do
    since_s = div(System.monotonic_time(:millisecond) - entry.since_ms, 1000)
    parked_q = parked_question(entry.job_id)
    mode = if parked_q, do: :observe, else: mode

    next =
      cond do
        parked_q ->
          "job #{entry.job_id} (#{entry.actor_id || "generic"}) holds '#{capability}' for this same request " <>
            "but is PARKED, waiting for its own requester's answer to: #{short(parked_q)} (started " <>
            "#{since_s} s ago). It resumes when answered, or ends with that question shortly. Do not wait " <>
            "on it and do not start a duplicate: do what does not depend on it, and if nothing else " <>
            "remains end with status \"partial\" naming that job."

        mode == :enact ->
          "job #{entry.job_id} (#{entry.actor_id || "generic"}) is already producing '#{capability}' for this " <>
            "same request (#{since_s} s in); a delegate for it now WAITS on that job and returns its result " <>
            "instead of starting a duplicate."

        true ->
          "job #{entry.job_id} (#{entry.actor_id || "generic"}) is already producing '#{capability}' for this " <>
            "same request (started #{since_s} s ago, goal: #{short(entry.goal)}). Do not start another: " <>
            "its result reaches this request when it finishes — do what does not depend on it, and if " <>
            "nothing else remains end with status \"partial\" naming that job."
      end

    %{
      outcome: :in_flight,
      capability: capability,
      job_id: entry.job_id,
      actor_id: entry.actor_id,
      goal: entry.goal,
      since_s: since_s,
      mode: mode,
      identity: entry[:identity],
      parked: parked_q != nil,
      next: next
    }
  end

  defp parked_question(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{parked: %{question: q}} when is_binary(q) -> q
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp routable(capability, ctx) do
    route =
      case ctx[:route] do
        nil ->
          opts =
            if is_binary(ctx[:from_actor]) and ctx[:from_actor] != "",
              do: [from: ctx[:from_actor]],
              else: []

          ExpertiseDirectoryServer.route(capability, opts)

        r ->
          r
      end

    case route do
      {via, id} when via in [:connection, :neighborhood, :directory] -> {via, id}
      _ -> nil
    end
  end

  defp unroutable_holders(capability) do
    ExpertiseDirectoryServer.unroutable_holders(capability)
  rescue
    e ->
      Crane.FailSoft.record("needs.unroutable_holders", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("needs.unroutable_holders", {:exit, reason})
      []
  end

  defp escalate_to(ctx) do
    cond do
      ctx[:seam] == :sub_job -> :parent
      is_binary(ctx[:parent_job]) -> :parent
      is_binary(ctx[:job_id]) and parent_of(ctx[:job_id]) != nil -> :parent
      true -> :sender
    end
  end

  @spec escalate_sentence(keyword() | map()) :: String.t()
  def escalate_sentence(ctx) do
    case escalate_to(ctx) do
      :parent ->
        "the requester of this sub-task holds the context you lack: end with status \"blocked\" and " <>
          "make the result ONE concrete question naming exactly what you need (it is carried back " <>
          "to the requester mechanically); do not guess a value and do not delegate the same need onward."

      :sender ->
        "do what does not depend on it, then end with status \"partial\" or \"blocked\" and put ONE " <>
          "concrete question for the sender in the result; do not invent a value and do not repeat the lookup."
    end
  end

  defp near_candidates(ctx) do
    case ctx[:candidates] do
      [_ | _] = cands -> cands |> Enum.filter(&is_binary/1) |> Enum.uniq()
      _ -> []
    end
  end

  defp miss_sentence(capability, reason, ctx) do
    case {ctx[:mentioned_by], near_candidates(ctx)} do
      {[%{tool: tool, param: param} | _], _} ->
        "'#{capability}' is not an actor or a capability — it is a VALUE that #{tool}'s own " <>
          "`#{param}` parameter names: a lookup cannot verify a parameter value, only the call can. " <>
          "Call #{tool} now with #{param} \"#{capability}\" (every render setting inside params); if THAT " <>
          "call fails, report its exact error, never that '#{capability}' does not exist. Otherwise "

      {_, [_ | _] = cands} ->
        "the closest registered entries to '#{capability}' are " <>
          Enum.join(Enum.take(cands, 4), ", ") <>
          ", and all of them are callable on this channel right now — a capability lookup names " <>
          "actors and tools, never a subject like '#{capability}', so a second lookup returns this " <>
          "same list. Decide which of those tools does the work and call IT now with its own " <>
          "parameters (a template, model or parameter name belongs in that tool's params, not in " <>
          "another lookup); if that call fails, report its exact error. Otherwise "

      _ ->
        "no actor or tool provides '#{capability}' (#{reason}). "
    end
  end

  defp short(nil), do: "(none)"
  defp short(s), do: String.slice(s, 0, 120)

  defp root_of(nil), do: nil

  defp root_of(job_id) do
    meta = Crane.ContextBuffer.get_job_meta(job_id) || %{}
    Crane.Jobs.LineageEffects.root_for(meta, job_id)
  rescue
    _ -> "job:#{job_id}"
  catch
    :exit, _ -> "job:#{job_id}"
  end

  defp parent_of(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id)[:parent_job]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp shadowed_spawn_evidence(capability, cands, ctx) do
    case ctx[:mentioned_by] do
      [_ | _] ->
        nil

      _ ->
        case SpawnPolicy.assess(capability, ctx) do
          {:warranted, evidence} ->
            record_spawn_warranted(
              capability,
              evidence,
              Keyword.merge(ctx, shadowed_by: :near_candidates, candidates: Enum.take(cands, 5))
            )

            evidence

          _ ->
            nil
        end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp record_spawn_warranted(capability, evidence, ctx) do
    Crane.Trace.open("staffing", %{
      key: Crane.Needs.GapName.key(capability),
      text: capability,
      written_by: ctx[:from_actor],
      job_id: ctx[:job_id],
      source: %{stream: "governance", type: "spawn_warranted", seam: ctx[:seam]}
    })

    EventLog.append("governance", "spawn_warranted", %{
      capability: capability,
      evidence: evidence,
      job_id: ctx[:job_id],
      actor_id: ctx[:from_actor],
      channel: ctx[:channel],
      seam: ctx[:seam],
      shadowed_by: ctx[:shadowed_by],
      candidates: ctx[:shadowed_by] && ctx[:candidates],
      at: DateTime.to_iso8601(DateTime.utc_now())
    })

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp emit(need, ctx) do
    if is_binary(ctx[:job_id]) do
      EventLog.append("job:#{ctx[:job_id]}", "need_resolved", %{
        capability: need.capability,
        outcome: need.outcome,
        seam: ctx[:seam],
        to: need[:to],
        job: need[:job_id],
        actor: need[:actor_id],
        holders: need[:holders],
        mode: need[:mode],
        identity: need[:identity],
        advice: need[:advice] && need.advice.job_id
      })

      note_demand(need, ctx)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_demand(%{outcome: :escalate, capability: cap} = need, ctx) when is_binary(cap) do
    job_id = ctx[:job_id]

    if ctx[:seam] == :delegate and is_binary(job_id) and cap != "" and
         not String.starts_with?(cap, "actor:") do
      now = DateTime.utc_now()
      conv = Crane.Context.Provenance.conversation_id(job_id)
      SpawnPolicy.note_gap(cap, job_id, now, source: "delegate", conversation: conv)

      EventLog.append(SpawnPolicy.capability_stream(), "capability_demand", %{
        capability: cap,
        job_id: job_id,
        source: "delegate",
        seam: "delegate",
        reason: need[:reason] && to_string(need[:reason]),
        actor_id: ctx[:from_actor],
        channel: ctx[:channel],
        conversation_id: conv,
        scope: Crane.Context.Provenance.scope(job_id),
        at: DateTime.to_iso8601(now)
      })
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_demand(_need, _ctx), do: :ok
end
