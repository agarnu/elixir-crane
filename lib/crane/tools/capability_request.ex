# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CapabilityRequest do
  @moduledoc """
  Tool through which an actor reports a capability that no existing actor supplies. It reads
  the on-file record for a need (check), records an occurrence of that need in the capability
  stream (file), and opens a request for a new actor (propose). Proposals go to SpawnProposal,
  which may return a questionnaire, route the request to triage, or open an :actor_spawn vote.
  The module shapes the reply and does not build actors itself.
  - check: returns the record on file for a capability and its spawn assessment
  - file: appends capability_gap and capability_request events to the capability stream
  - propose: returns the questionnaire when no form is given, otherwise opens a proposal
  - propose with soul: requires an `id` in the soul's frontmatter and proposes the actor from
    that text
  """

  @behaviour Crane.Tool

  alias Crane.{ContextBuffer, EventLog, JobIdentity}
  alias Crane.Governance.SpawnProposal
  alias Crane.Needs.{GapName, SpawnPolicy}

  require Logger

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append],
      key: ["action", "capability"],
      locks: [
        [
          when: %{"action" => "propose"},
          reach: [:governance_petition],
          key: ["action", "capability"],
          note:
            "opens an :actor_spawn vote (Crane.Governance.SpawnProposal) — a vote request, not a vote; " <>
              "the electorate decides at the :strong tier"
        ]
      ],
      note:
        "check reads the gap record; file appends a capability_gap + capability_request row; propose opens a vote by lock"
    )
  end

  @impl true
  def describe do
    %{
      name: "capability_request",
      capabilities: [
        "capability-request",
        "missing-capability-log",
        "actor-request",
        "spawn-request"
      ],
      description:
        "The log of capabilities nobody supplies. check: what is on file for a need. file: add your " <>
          "occurrence or context to it. propose: ask for an actor to be built (the electorate votes; " <>
          "without `form` you get the questionnaire).",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "check | file | propose",
          default: "check"
        },
        %{
          name: "capability",
          type: "string",
          required: true,
          description: "the missing capability",
          default: nil
        },
        %{
          name: "context",
          type: "string",
          required: false,
          description: "file: what you needed it for",
          default: nil
        },
        %{
          name: "group",
          type: "string",
          required: false,
          description: "the group asking, if any",
          default: nil
        },
        %{
          name: "form",
          type: "object",
          required: false,
          description: "propose: the filled questionnaire",
          default: nil
        },
        %{
          name: "soul",
          type: "string",
          required: false,
          description:
            "propose, instead of form: the whole soul.md you wrote for the new actor (frontmatter with id, capabilities; then the body)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    action =
      params |> Map.get("action", "check") |> to_string() |> String.trim() |> String.downcase()

    capability = params |> Map.get("capability") |> to_string() |> String.trim()

    cond do
      capability == "" ->
        {:error, :schema,
         "capability is required: the missing capability, as you would look it up"}

      action == "check" ->
        check(capability)

      action == "file" ->
        file(capability, params)

      action == "propose" ->
        propose(capability, params)

      true ->
        {:error, :schema, "action must be check, file or propose (got '#{action}')"}
    end
  end

  def execute(_), do: {:error, :schema, "params must be an object with action and capability"}

  defp check(capability) do
    rec = SpawnPolicy.on_file(capability)

    {:ok,
     %{
       action: "check",
       capability: capability,
       on_file: render(rec),
       spawn_assessment: assessment(capability),
       what_next:
         if(rec,
           do:
             "this need is on file as '#{rec.need}'. If you hit it too, `file` adds your occurrence (and " <>
               "`context` what you need it for) to THAT record; do not file it under a new name.",
           else:
             "nothing is on file for '#{capability}' under any related name. `file` starts the record; " <>
               "`propose` asks for an actor to be built (the electorate votes)."
         )
     }}
  end

  defp file(capability, params) do
    job_id = Map.get(params, "__job_id__")
    actor = acting(params)
    context = params |> Map.get("context") |> to_string() |> String.trim()
    prior = SpawnPolicy.on_file(capability)

    relation =
      cond do
        prior && context != "" -> "append"
        true -> SpawnPolicy.relation(prior, job_id)
      end

    at = DateTime.to_iso8601(DateTime.utc_now())
    stamp = Crane.Context.Provenance.stamp(job_id)

    if is_binary(job_id) and relation != "insist" do
      EventLog.append(SpawnPolicy.capability_stream(), "capability_gap", %{
        capability: capability,
        capability_key: GapName.key(capability),
        job_id: job_id,
        actor_id: actor,
        channel: meta(job_id)[:channel],
        scope: stamp.scope,
        conversation_id: stamp.conversation_id,
        seam: "request",
        resolution: "requested",
        relation: relation,
        joins: prior && prior.need,
        at: at
      })

      SpawnPolicy.note_gap(capability, job_id, DateTime.utc_now(),
        conversation: stamp.conversation_id,
        source: "request"
      )
    end

    EventLog.append(SpawnPolicy.capability_stream(), "capability_request", %{
      capability: capability,
      capability_key: GapName.key(capability),
      relation: relation,
      joins: prior && prior.need,
      context: String.slice(context, 0, 2000),
      group: Map.get(params, "group"),
      job_id: job_id,
      actor_id: actor,
      at: at
    })

    rec = SpawnPolicy.on_file(capability)

    {:ok,
     %{
       action: "file",
       filed: true,
       relation: relation,
       joined: prior && prior.need,
       on_file: render(rec),
       spawn_assessment: assessment(capability),
       what_next:
         case relation do
           "insist" ->
             "this job had already filed it; recorded again as insistence, but distinct jobs are what count."

           "new" ->
             "a new record was started for '#{capability}'. It counts toward a new actor once " <>
               "#{SpawnPolicy.min_distinct_jobs()} distinct occasions (conversations, not turns of one) need it " <>
               "within #{SpawnPolicy.window_hours()} h."

           _ ->
             "added to the existing record '#{(prior && prior.need) || capability}'."
         end
     }}
  end

  defp propose(capability, params) do
    job_id = Map.get(params, "__job_id__")
    proposer = acting(params)

    form =
      case Map.get(params, "form") do
        %{} = f ->
          Map.put_new(f, "need", capability)

        s when is_binary(s) and s != "" ->
          case Jason.decode(s) do
            {:ok, %{} = f} -> f
            _ -> %{}
          end
          |> Map.put_new("need", capability)

        _ ->
          nil
      end

    soul = Map.get(params, "soul")

    cond do
      is_binary(soul) and String.trim(soul) != "" ->
        propose_soul(capability, soul, params)

      is_nil(form) or map_size(Map.delete(form, "need")) == 0 ->
        {:ok,
         %{
           action: "propose",
           proposed: false,
           questionnaire:
             Enum.map(
               SpawnProposal.questionnaire(),
               &Map.take(&1, [:name, :required, :description])
             ),
           on_file: render(SpawnPolicy.on_file(capability)),
           what_next:
             "fill this questionnaire and call propose again with it as `form` — it is what the actor will be " <>
               "built from, and what the electorate votes on. Quote real requests in example_tasks."
         }}

      not is_binary(proposer) ->
        {:error, :execution,
         "no requesting actor could be identified for this job; a proposal needs one"}

      true ->
        case SpawnProposal.propose(form, proposer,
               source: :request,
               group: Map.get(params, "group"),
               job_id: job_id,
               channel: meta(job_id)[:channel]
             ) do
          {:ok, %{routed: "triage"} = r} ->
            {:ok, routed_to_triage(r)}

          {:ok, r} ->
            {:ok,
             %{
               action: "propose",
               proposed: not r.already_open,
               pipeline: r.pipeline,
               status: r.status,
               electorate: r.electorate,
               required: r.required,
               actor_id: r.actor_id,
               what_next:
                 if(r.already_open,
                   do:
                     "a vote on this need is already open (#{r.pipeline}); nothing new was opened.",
                   else:
                     "the electorate is voting (#{r.pipeline}). If it passes, '#{r.actor_id}' is built, starts " <>
                       "shadow and serves LATER requests after its admission and tests — not this job."
                 )
             }}

          {:error, {:form, problems}} ->
            {:error, :schema, "the questionnaire is incomplete: " <> Enum.join(problems, "; ")}

          {:error, {:pre_check, rung, detail}} ->
            {:error, :execution, "a new actor is not the remedy here (#{rung}): #{detail}"}

          {:error, :off} ->
            {:error, :execution, "actor spawning is switched off (:spawn_proposal_mode :off)"}

          {:error, reason} ->
            {:error, :execution, "the proposal could not be opened: #{inspect(reason)}"}
        end
    end
  end

  defp routed_to_triage(r) do
    %{
      action: "propose",
      proposed: false,
      routed: "triage",
      need: r.need,
      key: r.key,
      actor_id: r[:actor_id],
      what_next:
        "filed as an explicit request for '#{r.need}'. gap-triage reads it (and the jobs that hit the need) within " <>
          "the hour and decides what kind of remedy it is: a missing tool, a template, an existing actor under " <>
          "another name, or a role nobody owns. Only a role leads to a new actor — created shadow, tested, then put " <>
          "to the electorate's vote on its admission. Nothing serves THIS job; carry on with what exists."
    }
  end

  defp propose_soul(capability, soul, params) do
    with {:ok, %JobIdentity{} = me} <- JobIdentity.resolve(params) do
      case SpawnProposal.soul_id(soul) do
        nil ->
          {:error, :schema,
           "the soul's frontmatter must name the new actor: add `id: <kebab-case-id>` to its `---` block"}

        actor_id ->
          case SpawnProposal.propose_soul(actor_id, soul, me.actor,
                 door: :job,
                 operator?: me.operator?,
                 basis: "job",
                 group: Map.get(params, "group"),
                 job_id: me.job_id,
                 channel: me.channel
               ) do
            {:ok, %{routed: "triage"} = r} ->
              {:ok, Map.put(routed_to_triage(r), :requested_for, capability)}

            {:ok, r} ->
              {:ok,
               %{
                 action: "propose",
                 proposed: not r.already_open,
                 pipeline: r.pipeline,
                 status: r.status,
                 electorate: r.electorate,
                 required: r.required,
                 actor_id: r.actor_id,
                 need: r.need,
                 requested_for: capability,
                 ignored_fields: r.ignored,
                 what_next:
                   if(r.already_open,
                     do:
                       "a decision on '#{r.actor_id}' or its need is already open (#{r.pipeline}); nothing new was opened.",
                     else:
                       "the electorate is voting on your soul for '#{r.actor_id}' (#{r.pipeline}). If it passes, the " <>
                         "actor is built from that text, starts shadow and serves LATER requests — not this job."
                   )
               }}

            {:error, {:soul, problems}} ->
              {:error, :schema,
               "the soul cannot be created as written (#{length(problems)} problem(s)): " <>
                 Enum.join(problems, "; ")}

            {:error, {:guard, labels}} ->
              {:error, :execution,
               "the soul text was refused by the skill guard (#{Enum.join(labels, ", ")}); nothing was proposed"}

            {:error, {:pre_check, rung, detail}} ->
              {:error, :execution, "a new actor is not the remedy here (#{rung}): #{detail}"}

            {:error, :off} ->
              {:error, :execution, "actor spawning is switched off (:spawn_proposal_mode :off)"}

            {:error, reason} ->
              {:error, :execution, "the proposal could not be opened: #{inspect(reason)}"}
          end
      end
    end
  end

  defp acting(params) do
    case JobIdentity.resolve(params) do
      {:ok, %JobIdentity{actor: actor}} ->
        actor

      _ ->
        if(is_binary(Map.get(params, "__job_id__")),
          do: nil,
          else: Map.get(params, "__actor_id__")
        )
    end
  end

  defp render(nil), do: nil

  defp render(rec) do
    Map.take(rec, [:need, :spellings, :jobs, :occurrences, :first_seen, :last_seen, :window_h])
  end

  defp assessment(capability) do
    case SpawnPolicy.assess(capability) do
      {:warranted, ev} ->
        %{
          warranted: true,
          jobs: ev.jobs,
          occasions: ev[:occasions] || ev.jobs,
          window_h: ev.window_h
        }

      {:not_warranted, reason} ->
        %{warranted: false, reason: reason}
    end
  rescue
    _ -> nil
  end

  defp meta(job_id) when is_binary(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("capability_request.meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_request.meta", {:exit, reason})
      %{}
  end

  defp meta(_), do: %{}
end
