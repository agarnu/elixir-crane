# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Workshop do
  @moduledoc """
  Tool module for the workshop action, which lets an actor convene a group around one trace
  when a single actor is not enough. Each call performs one action: convene, contribute,
  decline, critique, finalize, or read. Acts are attributed to the acting job's actor, refused
  on external channels, and accepted only from that actor's workshop job. State changes go
  through the Workshop context and its server; this module validates input, shapes replies,
  and hides other members' proposals and reviews during blind rounds.
  - convene: opens a workshop on a trace, with a note saying why a group is needed
  - contribute: records a product and summary, or declines with a reason
  - critique: records a sound or flawed verdict on a peer's proposal
  - finalize: the convener selects or merges one proposal for its door
  - read: shows the state the caller may see in the current round
  """

  @behaviour Crane.Tool

  alias Crane.ContextBuffer
  alias Crane.Workshop

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:board_write, :eventlog_append, :registry_read])
  end

  @impl true
  def describe do
    %{
      name: "workshop",
      capabilities: [
        "convene-a-workshop",
        "group-proposal",
        "review-peer-proposals",
        "finalize-group-proposal"
      ],
      description:
        "Work on one open need with a group when one actor is not enough: convene a workshop around a trace, " <>
          "contribute a proposal or decline, critique the others', and the convener finalizes one for its door. " <>
          "action: convene | contribute | decline | critique | finalize | read.",
      examples: [
        "convene a workshop on this trace: I can do only part of it",
        "critique the other proposals in my workshop",
        "contribute my script proposal to the workshop"
      ],
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "convene | contribute | decline | critique | finalize | read",
          default: nil
        },
        %{
          name: "trace",
          type: "string",
          required: false,
          description: "convene: the trace id",
          default: nil
        },
        %{
          name: "workshop",
          type: "string",
          required: false,
          description: "the workshop id (wks-…)",
          default: nil
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "convene: why a group; critique: the line and why",
          default: nil
        },
        %{
          name: "summary",
          type: "string",
          required: false,
          description: "contribute/finalize: one line",
          default: nil
        },
        %{
          name: "product",
          type: "object",
          required: false,
          description: "contribute/finalize: {door, …that door's fields}",
          default: nil
        },
        %{
          name: "proposal",
          type: "string",
          required: false,
          description: "critique/finalize: a proposal id from the workshop",
          default: nil
        },
        %{
          name: "verdict",
          type: "string",
          required: false,
          description: "critique: sound | flawed",
          default: nil
        },
        %{
          name: "why",
          type: "string",
          required: false,
          description: "decline: what you looked at",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with {:ok, actor, job_id, channel, meta} <- acting(params),
         :ok <- not_external(channel) do
      act = fn fun -> fn w, a -> own_job(w, a, meta, fn -> fun.(w, a) end) end end

      case params["action"] do
        "convene" ->
          convene(params, actor, job_id, channel)

        "contribute" ->
          with_workshop(params, actor, act.(fn w, a -> contribute(w, a, params, job_id) end))

        "decline" ->
          with_workshop(params, actor, act.(fn w, a -> decline(w, a, params) end))

        "critique" ->
          with_workshop(params, actor, act.(fn w, a -> critique(w, a, params) end))

        "finalize" ->
          with_workshop(params, actor, act.(fn w, a -> finalize(w, a, params, job_id) end))

        "read" ->
          with_workshop(params, actor, &read(&1, &2))

        _ ->
          {:error, :schema,
           "requires 'action': convene | contribute | decline | critique | finalize | read"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "requires 'action'"}

  defp convene(%{"trace" => trace_id} = params, actor, job_id, channel)
       when is_binary(trace_id) and trace_id != "" do
    note = Workshop.clip(params["note"], 300)

    case Workshop.convene(trace_id, actor,
           by: actor,
           job_id: job_id,
           channel: channel,
           note: note
         ) do
      {:ok, w} ->
        p = Workshop.params()

        {:ok,
         %{
           convened: true,
           workshop: w["id"],
           trace: trace_id,
           convener: actor,
           invited: Enum.map(w["invited"], &%{actor: &1["actor"], via: &1["via"]}),
           next_step:
             "the runtime starts one bounded job for each invited actor and one for you (round 1, proposing: up to " <>
               "#{max(round(p.round_ms / 60_000), 1)} min), then a review round, then you finalise in round 3. The trace is held " <>
               "for the workshop. Nothing more is needed in this job: call done."
         }}

      {:error, reason} ->
        {:error, convene_refusal(reason, trace_id)}
    end
  end

  defp convene(_, _, _, _),
    do:
      {:error, :schema,
       "action 'convene' requires 'trace' (the trace id) and a 'note' (why a group)"}

  defp convene_refusal(reason, trace_id) do
    alone =
      "act on it alone with your own tools, or hand it back: claim_trace action=release trace=#{trace_id} note=<…>"

    case reason do
      :off ->
        "workshops are off on this node (evolution mode off). Instead: " <> alone

      :observe ->
        "evolution is in observe mode: this convene was recorded as one that would have happened, and nothing started. Instead: " <>
          alone

      :not_found ->
        "trace '#{trace_id}' is not open (closed, or never existed). Nothing to convene: call done."

      :not_open ->
        "trace '#{trace_id}' is closed. Nothing to convene: call done."

      :probe ->
        "trace '#{trace_id}' is a probe's trace, held by nobody: no workshop is convened on it. Call done."

      :external_origin ->
        "trace '#{trace_id}' came from an open channel; no workshop is convened on it. Instead: " <>
          alone

      :external_channel ->
        "a workshop is convened only from a job on an internal or operator channel. Call done."

      :already_convened ->
        already(trace_id)

      :max_running ->
        "#{Workshop.params().max_running} workshops are already running (the cap). Instead: " <>
          alone

      :claimed ->
        "trace '#{trace_id}' is claimed by another actor; only its holder, or anyone once it is unclaimed, may convene. Call done, or claim_trace trace=#{trace_id} later."

      :allowance_exhausted ->
        "today's workshop allowance is used up. Instead: " <> alone

      :no_quorum ->
        "fewer than #{Workshop.params().min_agentic} acting judging actors could be seated for this need, even after a random draw. Instead: " <>
          alone

      other ->
        "could not convene a workshop on '#{trace_id}': #{Workshop.short(other)}. Instead: " <>
          alone
    end
  end

  defp already(trace_id) do
    case Workshop.for_trace(trace_id) do
      %{"id" => id, "state" => s} ->
        "a workshop is already open on trace '#{trace_id}': #{id} (#{s}). See it: workshop action=read workshop=#{id}"

      _ ->
        "a workshop is already open on trace '#{trace_id}'."
    end
  end

  defp with_workshop(%{"workshop" => id}, actor, fun) when is_binary(id) and id != "" do
    case Workshop.get(id) do
      nil ->
        {:error,
         "no workshop '#{id}' (ids look like wks-1a2b3c4d; a workshop you convened or were invited to is named in your goal)"}

      w ->
        fun.(w, actor)
    end
  end

  defp with_workshop(_, _, _),
    do: {:error, :schema, "requires 'workshop' (the workshop id, wks-…)"}

  defp contribute(w, actor, params, job_id) do
    summary = Workshop.clip(params["summary"], 300)

    cond do
      Workshop.check_act(w, actor, :contribute) != :ok ->
        refuse(w, actor, Workshop.check_act(w, actor, :contribute))

      not (is_binary(summary) and String.trim(summary) != "") ->
        {:error, :schema,
         "contribute requires 'summary' (one line: what it changes and why) and 'product' ({door, …})"}

      true ->
        case Workshop.validate_product(params["product"], %{
               by: actor,
               workshop: w["id"],
               trace: w["trace_id"],
               job_id: job_id
             }) do
          {:ok, product, sha} ->
            reply(
              w,
              actor,
              Crane.Workshop.Server.act(w["id"], actor, :contribute, %{
                "product" => product,
                "sha256" => sha,
                "summary" => summary
              }),
              fn updated ->
                prop = Workshop.proposal_by(updated, actor)

                %{
                  contributed: true,
                  workshop: updated["id"],
                  proposal: prop["id"],
                  door: prop["door"],
                  sha256: prop["sha256"],
                  next_step:
                    "recorded (a second contribute replaces it until the round ends). The review round starts when every member's job has ended; call done."
                }
              end
            )

          {:error, reason, hint} ->
            {:error,
             "the product was refused (#{reason}): #{hint}. Fix it and call workshop action=contribute workshop=#{w["id"]} " <>
               "summary=<…> product=<…> again, or decline: workshop action=decline workshop=#{w["id"]} why=<…>"}
        end
    end
  end

  defp decline(w, actor, params) do
    why = Workshop.clip(params["why"], 400)

    if not (is_binary(why) and String.trim(why) != "") do
      {:error, :schema,
       "decline requires 'why': what you looked at and why there is nothing to propose"}
    else
      reply(
        w,
        actor,
        Crane.Workshop.Server.act(w["id"], actor, :decline, %{"why" => why}),
        fn updated ->
          %{
            declined: true,
            workshop: updated["id"],
            next_step: "recorded: found nothing is information. Call done."
          }
        end
      )
    end
  end

  defp critique(w, actor, params) do
    args = %{
      "proposal" => params["proposal"],
      "verdict" => params["verdict"],
      "note" => Workshop.clip(params["note"], 600)
    }

    reply(w, actor, Crane.Workshop.Server.act(w["id"], actor, :critique, args), fn updated ->
      mine =
        Enum.find(updated["reviews"], &(&1["by"] == actor and &1["proposal"] == args["proposal"])) ||
          %{}

      left =
        Workshop.reviewable(updated, actor) --
          Enum.map(Enum.filter(updated["reviews"], &(&1["by"] == actor)), & &1["proposal"])

      %{
        reviewed: true,
        workshop: updated["id"],
        proposal: args["proposal"],
        verdict: args["verdict"],
        unreasoned: mine["unreasoned"] == true,
        sign_off:
          if(mine["unreasoned"] == true and args["verdict"] == "sound",
            do:
              "recorded without a stated reason (a note under #{Workshop.flawed_note_min()} chars): it does not count as your sign-off at the door"
          ),
        next_step:
          if(left == [],
            do: "you have reviewed every proposal; call done",
            else: "still to review: #{Enum.join(left, ", ")}"
          )
      }
    end)
  end

  defp finalize(w, actor, params, job_id) do
    summary = Workshop.clip(params["summary"], 300)

    args =
      case params["proposal"] do
        pid when is_binary(pid) and pid != "" ->
          {:ok, %{"proposal" => pid, "summary" => summary}}

        _ ->
          if Workshop.check_act(w, actor, :finalize, %{"product" => params["product"]}) == :ok do
            case Workshop.validate_product(params["product"], %{
                   by: actor,
                   workshop: w["id"],
                   trace: w["trace_id"],
                   job_id: job_id
                 }) do
              {:ok, product, sha} ->
                {:ok, %{"product" => product, "sha256" => sha, "summary" => summary}}

              {:error, reason, hint} ->
                {:error,
                 "the merged product was refused (#{reason}): #{hint}. Fix it and finalize again, or finalize one proposal as written: workshop action=finalize workshop=#{w["id"]} proposal=<id>"}
            end
          else
            {:ok, %{"product" => params["product"], "summary" => summary}}
          end
      end

    case args do
      {:ok, args} ->
        reply(w, actor, Crane.Workshop.Server.act(w["id"], actor, :finalize, args), fn updated ->
          %{
            finalized: true,
            workshop: updated["id"],
            final: Map.take(updated["final"] || %{}, ["proposal", "merged", "sha256"]),
            signers: Workshop.signers(updated),
            next_step:
              "the product goes to its door now; the door's governance decides it, not this workshop. Call done."
          }
        end)

      err ->
        err
    end
  end

  defp read(w, actor) do
    hide? = w["state"] == "proposing"
    blind? = w["state"] in ["proposing", "reviewing"]
    own_reviews = Enum.filter(w["reviews"], &(&1["by"] == actor))

    proposals =
      Enum.map(w["proposals"], fn p ->
        if hide? and p["by"] != actor,
          do: nil,
          else: Map.take(p, ["id", "by", "door", "summary", "product", "sha256"])
      end)
      |> Enum.reject(&is_nil/1)

    {:ok,
     %{
       workshop: w["id"],
       state: w["state"],
       outcome: w["outcome"],
       close_reason: w["close_reason"],
       trace: w["trace_id"],
       need: w["need"],
       convener: w["convener"],
       invited: w["invited"],
       members: w["members"],
       declined: w["declined"],
       proposals: proposals,
       proposals_hidden: if(hide?, do: length(w["proposals"]) - length(proposals), else: 0),
       reviews: if(blind?, do: own_reviews, else: w["reviews"]),
       reviews_hidden: if(blind?, do: length(w["reviews"]) - length(own_reviews), else: 0),
       tally: if(blind?, do: [], else: Workshop.tally(w)),
       final: w["final"],
       change_id: w["change_id"],
       note:
         cond do
           hide? ->
             "during proposing, other members' proposals are hidden (counts only); you see them in the review round"

           blind? ->
             "during reviewing, other reviewers' verdicts are hidden (counts only): record your own first; the convener sees them all in converging"

           true ->
             nil
         end,
       available_now: available(w, actor)
     }}
  end

  defp reply(_w, _actor, {:ok, updated}, ok_fun), do: {:ok, ok_fun.(updated)}

  defp reply(_w, actor, {:error, reason, updated}, _),
    do: refuse(updated, actor, {:error, reason})

  defp reply(w, actor, {:error, :not_running}, _),
    do: refuse(Workshop.get(w["id"]) || w, actor, {:error, :not_running})

  defp refuse(w, actor, {:error, reason}) do
    {:error,
     "workshop #{w["id"]} is in #{w["state"]}#{outcome(w)}; #{why(reason, w, actor)}. Available to you now: #{available(w, actor)}"}
  end

  defp outcome(%{"state" => "closed", "outcome" => o}), do: " (#{o})"
  defp outcome(_), do: ""

  defp why(:wrong_state, _w, _actor), do: "that act belongs to another round"

  defp why(:not_invited, _w, _actor),
    do: "only invited actors and the convener contribute or decline"

  defp why(:already_contributed, _w, _actor),
    do: "you already contributed; a second contribute replaces it"

  defp why(:not_reviewer, w, _actor),
    do:
      "only contributors and the adversarial reviewer#{if a = Workshop.adversary_of(w), do: " (#{a})", else: ""} critique"

  defp why(:own_proposal, _w, _actor), do: "nobody reviews their own proposal"

  defp why(:already_reviewed, _w, _actor),
    do:
      "you already recorded a critique of that proposal, and a critique is final: it is not revised in this round"

  defp why(:unknown_proposal, w, _actor),
    do:
      "no such proposal (proposals: #{w["proposals"] |> Enum.map(& &1["id"]) |> Enum.join(", ")})"

  defp why(:bad_verdict, _w, _actor), do: "verdict must be sound or flawed"

  defp why(:note_too_short, _w, _actor),
    do:
      "a flawed verdict needs a note of at least #{Workshop.flawed_note_min()} characters naming the line and why"

  defp why(:not_convener, w, _actor), do: "only the convener (#{w["convener"]}) finalizes"

  defp why(:no_product, _w, _actor),
    do: "finalize needs 'proposal' (an id) or 'product' (a merged product)"

  defp why(:not_running, _w, _actor), do: "its rounds are not running"
  defp why(other, _w, _actor), do: Workshop.short(other)

  @doc false
  def available(w, actor) do
    id = w["id"]
    read = "workshop action=read workshop=#{id}"
    member? = actor == w["convener"] or actor in Workshop.invited_ids(w)
    convener? = actor == w["convener"]

    case w["state"] do
      "proposing" when member? ->
        if Workshop.proposal_by(w, actor),
          do:
            "workshop action=contribute workshop=#{id} summary=<…> product=<…> (replaces yours), or call done and wait for the review round",
          else:
            "workshop action=contribute workshop=#{id} summary=<…> product={door: …}, or workshop action=decline workshop=#{id} why=<…>"

      "reviewing" ->
        if Workshop.reviewer?(w, actor) do
          done = for r <- w["reviews"], r["by"] == actor, do: r["proposal"]

          case Workshop.reviewable(w, actor) -- done do
            [] ->
              "nothing left for you to review; call done"

            ids ->
              "workshop action=critique workshop=#{id} proposal=<#{Enum.join(ids, " | ")}> verdict=sound|flawed note=<…>"
          end
        else
          read <> " (nothing else is open to you in reviewing)"
        end

      "converging" when convener? ->
        "workshop action=finalize workshop=#{id} proposal=<id> summary=<…>, or product=<a merged product>"

      "closed" ->
        read <> " (it is closed)"

      state ->
        read <> " (nothing else is open to you in #{state})"
    end
  end

  defp not_external(channel) do
    if Crane.Trace.channel_origin(channel) == "external",
      do:
        {:error,
         "the workshop tool is not available to a job on #{inspect(channel)} (an open-channel origin): a workshop never runs for, or takes text from, an external need. Call done."},
      else: :ok
  end

  defp own_job(w, actor, meta, fun) do
    if workshop_of(meta) == w["id"] do
      fun.()
    else
      {:error,
       "workshop #{w["id"]} is in #{w["state"]}; its acts are accepted only from the job the workshop started for you " <>
         "(this job is not one of its jobs). The runtime starts that job in each round you are part of. Available to you now: " <>
         "workshop action=read workshop=#{w["id"]}"}
    end
  end

  defp workshop_of(meta) do
    case meta[:trace_activation] || meta["trace_activation"] do
      %{"workshop" => id} when is_binary(id) -> id
      %{workshop: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  defp acting(%{"__job_id__" => job_id}) when is_binary(job_id) do
    meta = job_meta(job_id)

    case meta[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, job_id, meta[:channel] && to_string(meta[:channel]), meta}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — a workshop act requires attributable identity"}
    end
  end

  defp acting(_), do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("workshop_tool.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop_tool.job_meta", {:exit, reason})
      %{}
  end
end
