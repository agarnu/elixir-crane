# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReflexionBridge do
  @moduledoc """
  Turns reflexion principles backed by trajectory evidence into proposed soul.md guidance
  changes for one target actor. Each principle's success rate is tested against the corpus
  baseline with a two-sided binomial test and Benjamini-Hochberg correction. Principles are
  declined when attribution is weak, spread across actors, or points the other way. Drafts
  come from a routed completion that may refuse, then go onto a forked skill branch and into
  the governance pipeline, subject to a cooldown and a per-scan cap. Decisions are appended to
  an event stream.
  - scan/1 evaluates the evidence and drafts proposals.
  - preview/1 reports candidates and routing decisions without drafting.
  - triggers/1 selects principles with enough uses and applies the FDR correction.
  - mode/0 returns :propose, :observe, or :off; only :propose submits proposals.
  """

  require Logger

  alias Crane.{
    TrajectoryExtractor,
    ExpertiseDirectoryServer,
    SkillForge,
    RoutedCompletion,
    EventLog
  }

  alias Crane.Governance.{SoulPatch, PipelineServer}
  alias Crane.Improvement.ReflexionBridge.Evidence

  @stream "improvement:bridge"
  @requesting_actor "improvement:reflexion_bridge"
  @min_uses 5
  @fdr_q 0.10
  @min_actors 2
  @target_share 0.5
  @cooldown_hours 168
  @max_drafts_per_scan 3

  @spec scan(keyword()) :: {:ok, [map()]} | {:error, term()}
  def scan(opts \\ []) do
    started = System.monotonic_time(:millisecond)

    case Evidence.build(opts) do
      {:ok, ev} ->
        candidates = triggers(ev)
        store = Map.new(TrajectoryExtractor.list_all(), &{&1["principle_id"], &1})
        cooling = recently_drafted()

        {results, _drafts} =
          Enum.map_reduce(candidates, 0, fn c, drafts ->
            evaluate(
              c,
              ev,
              Map.get(store, c.principle_id, %{"principle_id" => c.principle_id}),
              cooling,
              drafts
            )
          end)

        summary = summary(ev, candidates, results, started)
        emit_event("bridge_scan_completed", summary)

        Logger.info(
          "[reflexion_bridge] scan (#{summary.mode}): #{summary.triggered} triggered of " <>
            "#{summary.eligible} eligible, #{summary.drafted} drafted, #{summary.proposed} proposed " <>
            "(baseline=#{Float.round(ev.baseline, 4)}, #{ev.jobs} jobs, #{ev.halted_excluded} halted excluded)"
        )

        {:ok, results}

      {:error, reason} ->
        Logger.warning("[reflexion_bridge] scan aborted, no evidence: #{inspect(reason)}")
        emit_event("bridge_scan_failed", %{reason: inspect(reason), mode: to_string(mode())})
        {:error, reason}
    end
  end

  @spec preview(keyword()) :: {:ok, map()} | {:error, term()}
  def preview(opts \\ []) do
    with {:ok, ev} <- Evidence.build(opts) do
      candidates =
        Enum.map(triggers(ev), fn c ->
          decision =
            case resolve_target(c, ev.baseline) do
              {:ok, actor, dir} -> %{target_actor: actor, direction: dir}
              {:declined, reason} -> %{declined: reason}
            end

          c
          |> Map.take([:principle_id, :uses, :successes, :p_value, :direction])
          |> Map.merge(decision)
          |> Map.put(:by_actor, actor_breakdown(c.by_actor))
        end)

      {:ok,
       %{
         evidence: shape(ev),
         eligible: Enum.count(ev.principles, fn {_, e} -> e.uses >= @min_uses end),
         candidates: candidates,
         config: config()
       }}
    end
  end

  @spec triggers(Evidence.t()) :: [map()]
  def triggers(%{principles: principles, baseline: baseline}) do
    tested =
      for {id, e} <- principles, e.uses >= @min_uses do
        %{
          principle_id: id,
          uses: e.uses,
          successes: e.successes,
          by_actor: e.by_actor,
          jobs: e.jobs,
          p_value: p_value(e.successes, e.uses, baseline),
          direction: direction(e.successes, e.uses, baseline),
          credibility: (e.successes + 2 * baseline) / (e.uses + 2)
        }
      end

    benjamini_hochberg(tested, @fdr_q)
  end

  @spec p_value(non_neg_integer(), pos_integer(), float()) :: float()
  def p_value(successes, uses, baseline) when uses > 0 and baseline > 0 and baseline < 1 do
    pmf = binomial_pmf(uses, baseline)
    upper = pmf |> Enum.drop(successes) |> Enum.sum()
    lower = pmf |> Enum.take(successes + 1) |> Enum.sum()
    min(1.0, 2 * min(upper, lower))
  end

  def p_value(_successes, _uses, _baseline), do: 1.0

  @spec direction(non_neg_integer(), non_neg_integer(), float()) :: :add | :retire | :none
  def direction(successes, uses, baseline) do
    expected = baseline * uses

    cond do
      successes > expected -> :add
      successes < expected -> :retire
      true -> :none
    end
  end

  @spec resolve_target(map(), float()) :: {:ok, String.t(), :add | :retire} | {:declined, atom()}
  def resolve_target(%{by_actor: by_actor, uses: uses, direction: dir}, baseline) do
    attributed = Enum.reject(by_actor, fn {actor, _} -> actor in [nil, ""] end)

    cond do
      dir not in [:add, :retire] ->
        {:declined, :no_direction}

      length(attributed) < @min_actors ->
        {:declined, :insufficient_actor_evidence}

      true ->
        {top, top_e} = Enum.max_by(attributed, fn {actor, e} -> {e.uses, actor} end)

        cond do
          top_e.uses < @target_share * uses ->
            {:declined, :system_level_lesson}

          ExpertiseDirectoryServer.get_soul(top) == nil ->
            {:declined, :actor_not_registered}

          direction(top_e.successes, top_e.uses, baseline) != dir ->
            {:declined, :target_evidence_disagrees}

          true ->
            {:ok, top, dir}
        end
    end
  end

  @spec draft_proposal(map(), String.t(), :add | :retire, float()) :: map()
  def draft_proposal(principle, target_actor, direction, baseline) do
    soul_path = soul_file_path(target_actor)

    case File.read(soul_path) do
      {:ok, content} ->
        sections = SkillForge.list_sections(content)

        if sections == [] do
          %{
            status: :refused,
            reason: :no_sections,
            note: "target actor '#{target_actor}' soul.md has no ## sections to patch"
          }
        else
          call_drafter(principle, target_actor, direction, baseline, content, sections)
        end

      {:error, _} ->
        %{
          status: :refused,
          reason: :soul_unreadable,
          note: "could not read soul.md for '#{target_actor}'"
        }
    end
  end

  @spec config() :: map()
  def config do
    %{
      min_uses: @min_uses,
      fdr_q: @fdr_q,
      min_actors: @min_actors,
      target_share: @target_share,
      cooldown_hours: @cooldown_hours,
      max_drafts_per_scan: @max_drafts_per_scan,
      mode: mode(),
      requesting_actor: @requesting_actor
    }
  end

  @spec mode() :: :propose | :observe | :off
  def mode do
    case Application.get_env(:crane, :reflexion_bridge_mode, :observe) do
      m when m in [:propose, :observe, :off] -> m
      _ -> :observe
    end
  end

  def stream, do: @stream

  defp evaluate(c, ev, row, cooling, drafts) do
    baseline = ev.baseline
    principle = Map.put(row, "bridge_evidence", bridge_evidence(c, ev))

    case resolve_target(c, baseline) do
      {:declined, reason} ->
        emit_event(
          "bridge_scan_declined",
          Map.merge(event_numbers(c, baseline), %{reason: reason})
        )

        {%{principle_id: c.principle_id, declined: reason}, drafts}

      {:ok, target, dir} ->
        base = %{principle_id: c.principle_id, target_actor: target, direction: dir}

        cond do
          MapSet.member?(cooling, c.principle_id) ->
            {Map.put(base, :skipped, :cooldown), drafts}

          drafts >= @max_drafts_per_scan ->
            {Map.put(base, :skipped, :draft_cap), drafts}

          true ->
            draft = draft_proposal(principle, target, dir, baseline)

            emit_event(
              "bridge_scan_result",
              Map.merge(event_numbers(c, baseline), %{
                target_actor: target,
                direction: dir,
                result: draft
              })
            )

            proposal = propose_draft(draft, principle, baseline)
            {Map.merge(base, %{result: draft, proposal: proposal}), drafts + 1}
        end
    end
  end

  defp bridge_evidence(c, ev) do
    %{
      uses: c.uses,
      successes: c.successes,
      p_value: c.p_value,
      fdr_q: @fdr_q,
      by_actor: actor_breakdown(c.by_actor),
      jobs: c.jobs |> Enum.reverse() |> Enum.take(-20),
      since: ev.since
    }
  end

  defp event_numbers(c, baseline) do
    %{
      principle_id: c.principle_id,
      credibility: c.credibility,
      baseline: baseline,
      uses: c.uses,
      successes: c.successes,
      p_value: c.p_value,
      by_actor: actor_breakdown(c.by_actor)
    }
  end

  defp actor_breakdown(by_actor) do
    Map.new(by_actor, fn {actor, e} ->
      {actor || "(unattributed)", %{uses: e.uses, successes: e.successes}}
    end)
  end

  defp shape(ev), do: Map.drop(ev, [:principles])

  defp summary(ev, candidates, results, started) do
    declined = for %{declined: r} <- results, do: r
    drafted = for %{result: %{status: :drafted}} <- results, do: 1
    proposed = for %{proposal: {:ok, _}} <- results, do: 1
    skipped = for %{skipped: r} <- results, do: r

    ev
    |> shape()
    |> Map.merge(%{
      mode: to_string(mode()),
      eligible: Enum.count(ev.principles, fn {_, e} -> e.uses >= @min_uses end),
      triggered: length(candidates),
      declined: Enum.frequencies(declined),
      skipped: Enum.frequencies(skipped),
      drafted: length(drafted),
      refused: Enum.count(results, &match?(%{result: %{status: :refused}}, &1)),
      proposed: length(proposed),
      fdr_q: @fdr_q,
      duration_ms: System.monotonic_time(:millisecond) - started
    })
  end

  defp recently_drafted do
    cutoff = DateTime.add(DateTime.utc_now(), -@cooldown_hours * 3600, :second)

    EventLog.recent(@stream, 500)
    |> Enum.filter(fn e ->
      e.type == "bridge_scan_result" and match?(%DateTime{}, e.at) and
        DateTime.compare(e.at, cutoff) == :gt
    end)
    |> MapSet.new(fn e -> e.payload["principle_id"] || e.payload[:principle_id] end)
  rescue
    e ->
      Crane.FailSoft.record("reflexion_bridge.recently_drafted", e)
      MapSet.new()
  catch
    :exit, reason ->
      Crane.FailSoft.record("reflexion_bridge.recently_drafted", {:exit, reason})
      MapSet.new()
  end

  defp benjamini_hochberg([], _q), do: []

  defp benjamini_hochberg(tested, q) do
    m = length(tested)
    sorted = Enum.sort_by(tested, & &1.p_value)

    k =
      sorted
      |> Enum.with_index(1)
      |> Enum.reduce(0, fn {t, i}, k -> if t.p_value <= q * i / m, do: i, else: k end)

    Enum.take(sorted, k)
  end

  defp binomial_pmf(n, p) do
    lp = :math.log(p)
    lq = :math.log(1 - p)

    {_, logs} =
      Enum.reduce(0..n, {0.0, []}, fn k, {log_c, acc} ->
        log_c = if k == 0, do: 0.0, else: log_c + :math.log(n - k + 1) - :math.log(k)
        {log_c, [log_c + k * lp + (n - k) * lq | acc]}
      end)

    logs |> Enum.reverse() |> Enum.map(&:math.exp/1)
  end

  @spec propose_draft(map(), map(), float()) ::
          {:ok, map()} | {:skipped, atom()} | {:error, term()}
  def propose_draft(draft, principle, baseline)

  def propose_draft(%{status: :drafted} = draft, principle, baseline) do
    principle_id = principle_id(principle)

    cond do
      mode() != :propose ->
        {:skipped, :observe_mode}

      principle_id == "" ->
        {:skipped, :no_principle_id}

      not valid_draft?(draft) ->
        {:skipped, :incomplete_draft}

      already_proposed?(principle_id) ->
        {:skipped, :already_proposed}

      true ->
        do_propose(draft, principle, baseline, principle_id)
    end
  rescue
    e ->
      soft_fail(principle_id(principle), {:exception, Exception.message(e)})
  catch
    :exit, reason ->
      soft_fail(principle_id(principle), {:exit, reason})
  end

  def propose_draft(_draft, _principle, _baseline), do: {:skipped, :not_drafted}

  defp do_propose(draft, principle, baseline, principle_id) do
    target_actor = draft.target_actor
    section = draft.section
    branch = branch_name(principle_id)

    case SkillForge.fork(target_actor, branch, @requesting_actor, from: "stable") do
      {:ok, _path} ->
        case patch_and_propose(draft, principle, baseline, branch, principle_id) do
          {:ok, result} ->
            emit_event("bridge_proposed", %{
              principle_id: principle_id,
              target_actor: target_actor,
              section: section,
              branch: branch,
              pipeline_id: result.pipeline_id,
              routed_to: result.routed_to
            })

            Logger.info(
              "[reflexion_bridge] proposed soul-patch for #{target_actor} #{section} " <>
                "(principle #{principle_id}) → pipeline #{result.pipeline_id}, " <>
                "arbiter #{result.routed_to}"
            )

            {:ok, result}

          {:error, reason} ->
            emit_event("bridge_orphan_branch", %{
              principle_id: principle_id,
              target_actor: target_actor,
              branch: branch,
              reason: inspect(reason)
            })

            soft_fail(principle_id, reason)
        end

      {:error, reason} ->
        soft_fail(principle_id, {:fork_failed, reason})
    end
  end

  defp patch_and_propose(draft, principle, baseline, branch, principle_id) do
    with {:ok, _path} <-
           SkillForge.patch(draft.target_actor, branch, @requesting_actor, :replace, %{
             section: draft.section,
             content: draft.new_content
           }),
         {:ok, result} <-
           SoulPatch.propose(%{
             requesting_actor: @requesting_actor,
             target_actor: draft.target_actor,
             branch: branch,
             section: draft.section,
             direction: to_string(draft.direction),
             why: why_text(draft, principle, baseline, principle_id),
             evidence: evidence(draft, principle, baseline, principle_id)
           }) do
      {:ok, result}
    end
  end

  defp evidence(draft, principle, baseline, principle_id) do
    %{
      principle_id: principle_id,
      principle_text: to_string(Map.get(principle, "principle") || ""),
      source_job: to_string(Map.get(principle, "source_job") || ""),
      attributed_actor_id: to_string(Map.get(principle, "actor_id") || ""),
      a3_use_count: Map.get(principle, "a3_use_count") || 0,
      a3_success_count: Map.get(principle, "a3_success_count") || 0,
      credibility: credibility(principle, baseline),
      corpus_baseline: baseline,
      drafter_rationale: to_string(Map.get(draft, :rationale) || "")
    }
    |> Map.merge(bridge_scalars(Map.get(principle, "bridge_evidence")))
  end

  defp bridge_scalars(%{uses: u, successes: s, p_value: p, by_actor: by_actor}) do
    %{
      evidence_uses: u,
      evidence_successes: s,
      p_value: p,
      by_actor: Enum.map_join(by_actor, ", ", fn {a, e} -> "#{a} #{e.successes}/#{e.uses}" end)
    }
  end

  defp bridge_scalars(_), do: %{}

  defp why_text(draft, principle, baseline, principle_id) do
    cred = credibility(principle, baseline)
    verb = if draft.direction == :add, do: "adding", else: "retiring/weakening"

    {numbers, caveat} =
      case Map.get(principle, "bridge_evidence") do
        %{uses: u, successes: s, p_value: p, by_actor: by_actor} ->
          {"over #{u} credited jobs since #{Map.get(principle["bridge_evidence"], :since)} " <>
             "(#{s} credited successes; two-sided binomial p = #{Float.round(p * 1.0, 5)}, " <>
             "kept at FDR q = #{@fdr_q})",
           "by actor (successes/jobs): " <>
             Enum.map_join(by_actor, ", ", fn {a, e} -> "#{a} #{e.successes}/#{e.uses}" end) <>
             ". Each job was shown up to five lessons at once, so this is how the jobs it " <>
             "appeared in ended, not proof the lesson caused it"}

        _ ->
          {"over #{Map.get(principle, "a3_use_count") || 0} post-epoch uses " <>
             "(#{Map.get(principle, "a3_success_count") || 0} clean successes)",
           "a3_use_count/a3_success_count are corpus-global counters, not per-actor " <>
             "ones, and multiple principles co-injected into one job all receive the same " <>
             "success credit. Please confirm this principle's evidence actually came from " <>
             "#{draft.target_actor}'s work"}
      end

    "Reflexion principle #{principle_id} sits at credibility " <>
      "#{Float.round(cred * 1.0, 4)} against a baseline of " <>
      "#{Float.round(baseline * 1.0, 4)} #{numbers}, which is why the bridge is #{verb} " <>
      "guidance in #{draft.section}. Drafter's rationale: " <>
      "#{Map.get(draft, :rationale) || "(none given)"} " <>
      "— ATTRIBUTION CAVEAT: #{caveat} before assenting."
  end

  defp already_proposed?(principle_id) do
    PipelineServer.list()
    |> Enum.any?(fn p ->
      p.kind == :soul_patch and
        p.status in [:open, :passed] and
        is_map(p.subject["evidence"]) and
        get_in(p.subject, ["evidence", "principle_id"]) == principle_id
    end)
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp branch_name(principle_id) do
    safe =
      principle_id
      |> String.replace(~r/[^A-Za-z0-9_-]/, "-")
      |> String.slice(0, 80)

    "reflexion-#{safe}"
  end

  defp valid_draft?(draft) do
    is_binary(Map.get(draft, :section)) and Map.get(draft, :section) != "" and
      is_binary(Map.get(draft, :new_content)) and Map.get(draft, :new_content) != "" and
      is_binary(Map.get(draft, :target_actor)) and Map.get(draft, :target_actor) != ""
  end

  defp principle_id(principle) do
    to_string(Map.get(principle, "principle_id") || Map.get(principle, :principle_id) || "")
  end

  defp soft_fail(principle_id, reason) do
    Logger.warning(
      "[reflexion_bridge] D3 proposal failed for #{principle_id}: #{inspect(reason)}"
    )

    emit_event("bridge_propose_failed", %{
      principle_id: principle_id,
      reason: inspect(reason)
    })

    {:error, reason}
  end

  defp call_drafter(principle, target_actor, direction, baseline, soul_content, sections) do
    cred = credibility(principle, baseline)
    principle_text = Map.get(principle, "principle") || ""

    prompt =
      build_draft_prompt(
        principle_text,
        target_actor,
        direction,
        cred,
        baseline,
        sections,
        soul_content,
        Map.get(principle, "bridge_evidence")
      )

    messages = [
      %{role: "system", content: system_prompt()},
      %{role: "user", content: prompt}
    ]

    case RoutedCompletion.chat(messages, %{max_tokens: 800, temperature: 0.2},
           purpose: :reflexion_bridge_draft
         ) do
      {:ok, %{truncated: true}} ->
        %{
          status: :refused,
          reason: :truncated_response,
          note: "the drafter's reply hit its token limit; a cut-off section is not a draft"
        }

      {:ok, %{content: response} = r} when is_binary(response) ->
        response
        |> parse_draft_response(target_actor, principle, direction)
        |> Map.put(:route, r[:route])

      {:ok, other} ->
        %{
          status: :refused,
          reason: :unparseable_response,
          note: "unexpected drafter return: #{inspect(other) |> String.slice(0, 200)}"
        }

      {:error, reason} ->
        Logger.warning("[reflexion_bridge] LLM drafting failed: #{inspect(reason)}")

        %{
          status: :refused,
          reason: :llm_unavailable,
          note: "LLM call failed (#{inspect(reason)}); drafting deferred"
        }
    end
  end

  defp system_prompt do
    """
    You are a soul.md governance assistant. Your task is to evaluate whether \
    a reflexion principle warrants a change to an actor's soul.md guidance, \
    and if so, draft the change.

    IMPORTANT: Refusal is a normal, expected outcome. If you cannot ground \
    the change in a specific existing section, or if the principle is too \
    generic to produce actionable guidance, you MUST refuse rather than \
    force a change.

    Output format (JSON only, no markdown fences):
    - If proposing: {"decision": "propose", "section": "## SectionName", \
    "new_content": "the replacement text for that section", "rationale": "why"}
    - If refusing: {"decision": "refuse", "rationale": "why this principle \
    does not warrant a soul.md change"}
    """
  end

  @doc false
  def build_draft_prompt(
        principle_text,
        target_actor,
        direction,
        cred,
        baseline,
        sections,
        soul_content,
        evidence \\ nil
      ) do
    dir_label =
      if direction == :add,
        do: "ADDING new guidance",
        else: "RETIRING/WEAKENING existing guidance"

    """
    ## Principle under review

    Text: "#{principle_text}"
    Direction: #{dir_label}
    Credibility score: #{Float.round(cred * 1.0, 4)} (baseline: #{Float.round(baseline * 1.0, 4)})
    #{evidence_lines(evidence, baseline)}
    ## Target actor: #{target_actor}

    Current soul.md sections:
    #{Enum.join(sections, "\n")}

    ## Full soul.md content

    #{soul_content}

    ## Instructions

    1. Determine whether this principle maps to a specific existing section above.
    2. If direction is RETIRING: find the existing guidance that CORRESPONDS to \
    the principle — guidance that recommends what the principle recommends, or \
    would lead the actor to the same behaviour — and draft replacement content \
    for that section that weakens or removes it: jobs shown this lesson ended \
    well less often than jobs generally did. If no section carries guidance \
    corresponding to the principle, REFUSE: there is nothing to retire.
    3. If direction is ADDING: draft replacement content that incorporates the \
    principle's lesson into the most relevant section.
    4. If the principle is too generic, contradicts the actor's core purpose, or \
    cannot be grounded in any specific section, REFUSE.
    5. Keep the replacement text concise and in the style of the existing soul.md.
    """
  end

  defp evidence_lines(nil, _baseline), do: ""

  defp evidence_lines(ev, baseline) do
    actors =
      ev.by_actor
      |> Enum.sort_by(fn {_a, e} -> -e.uses end)
      |> Enum.map_join(", ", fn {a, e} -> "#{a} #{e.successes}/#{e.uses}" end)

    """

    ## Evidence

    Shown to #{ev.uses} jobs since #{ev.since}; #{ev.successes} ended in a credited \
    success (rate #{Float.round(ev.successes / max(ev.uses, 1), 3)}, against \
    #{Float.round(baseline * 1.0, 3)} for all jobs). Two-sided binomial p = \
    #{Float.round(ev.p_value * 1.0, 5)}, kept by Benjamini-Hochberg at q = #{ev.fdr_q} \
    across every principle tested.
    By actor (successes/jobs): #{actors}.
    Caveat: each job was shown up to five lessons at once, so this is how the \
    jobs it appeared in ended, not proof the lesson caused it.
    """
  end

  @doc false
  def parse_draft_response(response, target_actor, principle, direction) do
    case RoutedCompletion.decode_object(response) do
      {:ok,
       %{
         "decision" => "propose",
         "section" => section,
         "new_content" => content,
         "rationale" => rationale
       }} ->
        %{
          status: :drafted,
          direction: direction,
          target_actor: target_actor,
          section: section,
          new_content: content,
          rationale: rationale,
          principle_id: Map.get(principle, "principle_id"),
          evidence: %{
            principle_text: Map.get(principle, "principle"),
            source_job: Map.get(principle, "source_job"),
            actor_id: Map.get(principle, "actor_id"),
            a3_use_count: Map.get(principle, "a3_use_count"),
            a3_success_count: Map.get(principle, "a3_success_count"),
            bridge: Map.get(principle, "bridge_evidence")
          }
        }

      {:ok, %{"decision" => "refuse", "rationale" => rationale}} ->
        %{status: :refused, reason: :drafter_refused, rationale: rationale}

      {:ok, _other} ->
        %{
          status: :refused,
          reason: :unparseable_response,
          note: "LLM response was valid JSON but not in expected format"
        }

      {:error, _} ->
        %{
          status: :refused,
          reason: :unparseable_response,
          note: "LLM response was not valid JSON",
          raw: String.slice(response, 0..200)
        }
    end
  end

  defp credibility(principle, baseline) do
    case Map.get(principle, "bridge_evidence") do
      %{uses: u, successes: s} -> (s + 2 * baseline) / (u + 2)
      _ -> TrajectoryExtractor.credibility_score(principle, baseline)
    end
  end

  defp emit_event(type, payload) do
    try do
      EventLog.append(@stream, type, payload)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  defp soul_file_path(actor_id) do
    writable = Application.get_env(:crane, :writable_actors_path, "/data/actors")

    base =
      if File.dir?(writable),
        do: writable,
        else: Application.get_env(:crane, :actors_path, "/tmp/crane-actors")

    Path.join([base, actor_id, "soul.md"])
  end
end
