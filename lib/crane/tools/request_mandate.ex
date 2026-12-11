# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.RequestMandate do
  @moduledoc """
  Implements the request_mandate tool, which lets a job ask for permission to perform one
  specific locked action after another tool has refused it for lack of a mandate. It
  dispatches on the `action` parameter (open, claim, status, withdraw, approve, reject) and
  builds the petition context, such as origin, depth, and provenance, from the calling job.
  The module grants nothing by itself: opening a petition can yield an immediate grant, an
  already-open or rejected state, or a passed petition that must be claimed. A granted mandate
  is scoped to the exact action and instance and lasts until the job finishes.
  - execute/1 with action 'open' resolves the requested tool, refuses spawn actions,
    normalizes the instance, and calls Petition.open.
  - action 'claim' turns a passed petition into a live mandate.
  - action 'status' reports held mandates and pending sign-offs, and 'withdraw' retracts one
    of the job's own open petitions.
  - action 'approve' and 'reject' record the user's stated decision on a petition.
  - petition_state/2 maps internal statuses to the state names returned to the caller.
  """

  @behaviour Crane.Tool
  @while_waiting "While it waits: finish every part of the task that does not need this " <>
                   "permission. If a DIFFERENT tool you are already permitted genuinely does the " <>
                   "same thing, you may use it and say which one you used; a weaker substitute " <>
                   "(e.g. a caption for a look) must be reported as the weaker thing, never as " <>
                   "what was asked. Then end honestly with what is done and what waits: your job " <>
                   "is parked on the decision, spends nothing, blocks nothing, and resumes when it lands."

  require Logger

  alias Crane.ContextBuffer
  alias Crane.Jobs.AsOf
  alias Crane.Mandate
  alias Crane.Mandate.{OperatorSignoff, Petition, Registry}

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_petition, :governance_operator_signoff, :improvement_read],
      key: ["action"],
      read_when: [%{"action" => "status"}],
      opens:
        {:async,
         handle: "pipeline", when: [{"opened", ["true"]}, {"petition_state", ["open", "passed"]}]},
      settles:
        {:async,
         handle: "pipeline",
         terminal: {"petition_state", ~w(claimed rejected withdrawn overridden lapsed)},
         lost: []},
      note:
        "opens a petition pipeline; it grants nothing, and the petitioner is excluded from " <>
          "its own electorate. approve/reject record the OPERATOR's own decision on a " <>
          "petition seated on the operator alone, and only from the operator's own channel"
    )
  end

  @impl true
  def describe do
    %{
      name: "request_mandate",
      capabilities: [
        "mandate-petition",
        "request-permission",
        "locked-tool-access",
        "governance-permission"
      ],
      description:
        "Ask for permission to perform ONE specific locked action, when a tool has refused " <>
          "you for want of a mandate. action=open opens a petition your plane votes on " <>
          "(name the tool in `for_action` and the exact parameters in `instance`); " <>
          "action=claim turns a passed petition into the actual permission; action=status " <>
          "lists what you hold, plus what awaits the USER's sign-off (with `pipeline`: that " <>
          "petition's fate, whoever opened it); action=withdraw retracts " <>
          "one of your own still-open petitions (name it in `pipeline`). The permission is " <>
          "scoped to that exact use and lasts until this job finishes. It is NOT granted by " <>
          "asking — someone else must pass it. action=approve/reject record the USER's own " <>
          "just-stated decision (the user's words or the id in `pipeline`); never your own opinion.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "one of: open, claim, status, withdraw, approve, reject",
          default: nil
        },
        %{
          name: "for_action",
          type: "string",
          required: false,
          description:
            "the tool (or governance action) you need, e.g. 'shell_exec' (required for open)",
          default: nil
        },
        %{
          name: "instance",
          type: "object",
          required: false,
          description:
            "the exact parameters you need it for, e.g. {\"command\": \"ls /data\"}. " <>
              "Omit only if you genuinely need the whole tool; a narrower request is likelier to pass.",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: false,
          description: "why you need it — this is what the voters read",
          default: nil
        },
        %{
          name: "pipeline",
          type: "string",
          required: false,
          description:
            "FULL id 'pipe-mandate-<8 hex>', e.g. 'pipe-mandate-0a1b2c3d' — copy it whole " <>
              "(a bare '0a1b2c3d' also resolves). For approve/reject the user's own words work too.",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "open"} = params) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, for_action} <- require_param(params, "for_action"),
         {:ok, for_action} <- registered_action(for_action),
         :ok <- not_a_spawn(for_action),
         instance = normalize_instance(Map.get(params, "instance")),
         :needed <- mandate_needed(for_action, instance, Map.get(params, "__job_id__")) do
      job_id = Map.get(params, "__job_id__")

      ctx = Crane.Mandate.Gate.context_for(job_id)

      opts = [
        rationale: Map.get(params, "rationale", ""),
        cycle: %{type: :job, ref: job_id},
        depth: Crane.Delegation.Authority.depth_of(job_id),
        origin: Crane.Mandate.Origin.of_job(job_id, ctx[:channel], ctx[:principal]),
        provenance: Crane.Mandate.Provenance.of_job(job_id)
      ]

      case Petition.open(actor, for_action, instance, opts) do
        {:ok, %{mandate: mandate_id} = result} when is_binary(mandate_id) ->
          {:ok,
           Map.merge(result, %{
             opened: false,
             granted: true,
             for_action: for_action,
             instance: instance,
             note:
               "GRANTED immediately by the economic system (#{result.strength_rule}); no vote was " <>
                 "needed. Mandate #{mandate_id} is live for this job: retry your original call now " <>
                 "with the SAME parameters."
           })}

        {:ok, %{already_open: true, preapproval: true} = result} ->
          {:ok,
           Map.merge(result, %{
             opened: false,
             petition_state: petition_state(:open, false),
             for_action: for_action,
             instance: instance,
             note:
               "This call is covered by a pre-approval request (#{result.pipeline}) already put " <>
                 "to #{result.arbiter || "the electorate"} before this job started. Nothing new " <>
                 "was opened, and you do not need to ask again. When it passes it is claimed for " <>
                 "you and your original call, retried with the SAME parameters, is admitted. " <>
                 @while_waiting
           })}

        {:ok, %{already_open: true} = result} ->
          {:ok,
           Map.merge(result, %{
             opened: false,
             petition_state: petition_state(:open, false),
             for_action: for_action,
             instance: instance,
             note:
               "You have ALREADY opened this exact petition (#{result.pipeline}) and it is still " <>
                 "waiting. Nothing was opened and nothing changed. Calling request_mandate " <>
                 "again will not advance it — only " <>
                 "#{result.arbiter || "the electorate"} can. Stop asking and call done: say " <>
                 "the petition is open, name its id, and say who has to pass it."
           })}

        {:ok, %{status: :passed, pipeline: pipeline_id} = result} ->
          case Petition.claim(pipeline_id, actor) do
            {:ok, m} ->
              {:ok,
               Map.merge(result, %{
                 opened: true,
                 granted: true,
                 petition_state: petition_state(:passed, true),
                 mandate: m.id,
                 for_action: for_action,
                 instance: instance,
                 note:
                   "PASSED at open: the electorate (#{Enum.map_join(result.positions, ", ", & &1.actor)}) " <>
                     "reviewed the instance you attached and every stance assented — see `positions` " <>
                     "for what each signer said. Mandate #{m.id} is live for this job: retry your " <>
                     "original call now with the SAME parameters."
               })}

            {:error, reason} ->
              {:ok,
               Map.merge(result, %{
                 opened: true,
                 petition_state: petition_state(:passed, false),
                 for_action: for_action,
                 instance: instance,
                 note:
                   "PASSED at open (#{inspect(reason)} on the immediate claim). Call request_mandate " <>
                     "with action='claim' and pipeline #{pipeline_id}, then retry your original call " <>
                     "with the SAME parameters."
               })}
          end

        {:ok, %{same_rejection: true} = result} ->
          {:ok,
           Map.merge(result, %{
             opened: false,
             granted: false,
             petition_state: petition_state(:rejected, false),
             for_action: for_action,
             instance: instance,
             note:
               "NOT OPENED: this job already had petition #{result.pipeline} for '#{for_action}' " <>
                 "REJECTED at open, and the stakeholders' review of the instance you attached now comes " <>
                 "out IDENTICAL: " <>
                 Enum.map_join(result.positions, " | ", fn p ->
                   "#{p.actor} (#{p.stance}): #{p.defense}"
                 end) <>
                 " Nothing new was opened and nothing changed. The sign-off has refused " <>
                 "#{result.rejected_in_job} proposal(s) for this action in this job " <>
                 "(#{result.distinct_rejections_in_job} distinct reason(s)); re-asking with another wording " <>
                 "of the same shape gets this same answer. Either change exactly what the defenses name, " <>
                 "or call done and report this as blocked — name the petition id and quote the reason. " <>
                 "Do not call request_mandate again for this unchanged."
           })}

        {:ok, %{status: :rejected} = result} ->
          {:ok,
           Map.merge(result, %{
             opened: true,
             granted: false,
             petition_state: petition_state(:rejected, false),
             for_action: for_action,
             instance: instance,
             note:
               "REJECTED at open by the electorate's own review of the instance you attached: " <>
                 Enum.map_join(result.positions, " | ", fn p ->
                   "#{p.actor} (#{p.stance}): #{p.defense}"
                 end) <>
                 " Nothing is waiting on anyone. Either apply what the defenses ask and open a NEW " <>
                 "petition with the corrected instance, or drop the action; do not re-open this one unchanged." <>
                 prior_rejections_note(result, for_action)
           })}

        {:ok, result} ->
          {:ok,
           Map.merge(result, %{
             opened: true,
             petition_state: petition_state(Map.get(result, :status, :open), false),
             for_action: for_action,
             instance: instance,
             note:
               "This does NOT permit the action yet, and opening it a second time will not " <>
                 "help — do not call request_mandate again for this. What decides it: " <>
                 "#{result.strength_rule}. #{passer(result)} must " <>
                 "pass it. When the petition passes, call request_mandate with " <>
                 "action='claim' and this pipeline id, then retry your original call with " <>
                 "the SAME parameters. " <> @while_waiting
           })}

        {:error, {:internal_process, info}} ->
          {:error, :execution,
           "NOT OPENED, and nobody is being asked: '#{for_action}' here is an internal-process " <>
             "restriction of this channel (tier '#{info.strength}', reach #{inspect(info.reach)}), not a " <>
             "security, governance or structure decision, and the only one who could pass a petition " <>
             "for it is the operator (#{info.would_seat}) — whose sign-off is reserved for those. So " <>
             "there is no vote to wait for and asking again will not change it. '#{for_action}' is " <>
             "unavailable to you on this channel in this job: use another tool, or call done and say " <>
             "plainly that it is not available here (do NOT say a petition is pending, or that anyone's " <>
             "vote is awaited)."}

        {:error, {:economic, reason}} ->
          {:error, :execution,
           "refused by the economic system: the vendor budget is #{reason} " <>
             "(Crane.VendorBudget). This is a routine vendor call, so it is governed by the budget, " <>
             "not by a vote — no petition can open it. It will not change within this job unless the " <>
             "budget is re-armed by the operator."}

        {:error, reason} ->
          {:error, :execution, "could not open a mandate petition: #{inspect(reason)}"}
      end
    end
  end

  @doc false
  @spec petition_state(atom() | String.t(), boolean()) :: String.t()
  def petition_state(status, claimed?)
  def petition_state(:passed, true), do: "claimed"
  def petition_state("passed", true), do: "claimed"

  def petition_state(status, _) when is_atom(status) and not is_nil(status),
    do: Atom.to_string(status)

  def petition_state(status, _) when is_binary(status), do: status
  def petition_state(_, _), do: "open"

  defp prior_rejections_note(%{prior_rejections: n}, for_action) when is_integer(n) and n > 0 do
    " Earlier in this job the sign-off refused #{n} other proposal(s) for '#{for_action}', for " <>
      "different reasons — read every reason you have been given before re-opening; a proposal that " <>
      "draws one of them again is not opened at all."
  end

  defp prior_rejections_note(_result, _for_action), do: ""

  def execute(%{"action" => "claim"} = params) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, pipeline_id} <- require_param(params, "pipeline") do
      case Petition.claim(pipeline_id, actor) do
        {:ok, %Mandate{} = m} ->
          {:ok,
           %{
             claimed: true,
             pipeline: pipeline_id,
             petition_state: petition_state(:passed, true),
             mandate: m.id,
             action: m.action,
             instance: m.instance,
             expires_at: m.expires_at,
             cycle: "#{m.cycle.type}:#{m.cycle.ref || "-"}",
             note: "Retry your original call now, with the same parameters."
           }}

        {:error, {:not_passed, :open}} ->
          {:error, :execution,
           "NOT CLAIMED, and nothing changed. Petition #{pipeline_id} EXISTS and is still OPEN — " <>
             "do not report it as missing or unknown. Claiming is not approving: `claim` is how " <>
             "its own petitioner turns an ALREADY-PASSED petition into a key, so it cannot " <>
             "record anyone's approval and calling it again will not. " <>
             signoff_hint(pipeline_id) <>
             " Do NOT retry this call."}

        {:error, {:not_passed, status}} ->
          {:error, :execution,
           "NOT CLAIMED: petition #{pipeline_id} is #{status}, not passed, so there is nothing " <>
             "to claim and nothing is waiting on anyone. Do not retry — report the status."}

        {:error, :already_claimed} ->
          already_claimed(pipeline_id, actor)

        {:error, :not_the_petitioner} ->
          {:error, :execution,
           "NOT CLAIMED: petition #{pipeline_id} belongs to someone else, and only its own " <>
             "petitioner can claim it — a mandate is issued to the actor that asked for it. " <>
             "Nothing changed, and retrying will not change it."}

        {:error, :not_found} ->
          {:error, :execution,
           "no mandate petition matches '#{pipeline_id}'. Ids are shaped 'pipe-mandate-' + 8 hex " <>
             "characters (e.g. 'pipe-mandate-0a1b2c3d'); a bare suffix is accepted too, so a " <>
             "dropped prefix is NOT the problem here. " <>
             own_petitions_hint(actor) <>
             " Do not search for it with find_capability — that tool lists tools and actors, " <>
             "never petitions."}

        {:error, {:ambiguous, ids}} ->
          {:error, :execution,
           "'#{pipeline_id}' matches more than one petition (#{Enum.join(ids, ", ")}) — nothing " <>
             "was claimed. Call again with the full id."}

        {:error, reason} ->
          {:error, :execution, "could not claim #{pipeline_id}: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "withdraw"} = params) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, pipeline_id} <- require_param(params, "pipeline") do
      case Petition.withdraw(pipeline_id, actor,
             self_only: true,
             reason: "withdrawn by its petitioner via request_mandate"
           ) do
        {:ok, result} ->
          {:ok,
           result
           |> Map.put(
             :petition_state,
             petition_state(Map.get(result, :status, :withdrawn), false)
           )
           |> Map.put(
             :note,
             "Petition #{pipeline_id} is withdrawn: it can no longer be voted on or claimed. " <>
               "Open a new petition if you still need the permission."
           )}

        {:error, :not_the_petitioner} ->
          {:error, :execution,
           "petition #{pipeline_id} is not yours to withdraw — only its own petitioner can " <>
             "retract it from here"}

        {:error, {:not_withdrawable, status}} ->
          {:error, :execution,
           "petition #{pipeline_id} is #{status}, and a resolved petition is not retractable by " <>
             "one party — withdrawal only applies while it is still open"}

        {:error, reason} ->
          {:error, :execution, "could not withdraw #{pipeline_id}: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "status", "pipeline" => ref} = params)
      when is_binary(ref) and ref != "" do
    as_of = AsOf.of(params)

    with {:ok, actor} <- acting_actor(params) do
      case Petition.lifecycle(ref, as_of: as_of) do
        {:ok, %{holder: holder} = life} ->
          if holder == actor or operator_trusted?(params_channel(params)) do
            life =
              Map.put(life, :petition_state, petition_state(life.status, life.claimed == true))

            {:ok, if(as_of, do: Map.put(life, :as_of, AsOf.note(as_of, 0)), else: life)}
          else
            {:error, :execution,
             "petition #{life.pipeline} belongs to #{holder}, and another actor's petition can only be " <>
               "read on the operator's own channel. Its petitioner can read it with this same call."}
          end

        {:error, {:not_yet, proposed_at}} ->
          {:ok,
           %{
             found: false,
             pipeline: ref,
             as_of:
               AsOf.note(as_of, 1) <>
                 " Petition #{ref} was opened later (#{proposed_at}): at that " <>
                 "moment it did not exist, so nothing had been decided, claimed or run under it."
           }}

        {:error, :not_found} ->
          {:error, :execution,
           "no mandate petition matches #{inspect(ref)} — copy its FULL id 'pipe-mandate-<8 hex>'. " <>
             own_petitions_hint(actor) <>
             " Do not call status again with the same id; it will not appear."}

        {:error, reason} ->
          {:error, :execution, "could not read petition #{inspect(ref)}: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "status"} = params) do
    as_of = AsOf.of(params)

    with {:ok, actor} <- acting_actor(params) do
      held =
        actor
        |> Registry.live_for(if(as_of, do: [now: as_of], else: []))
        |> Enum.reject(&AsOf.after?(&1.issued_at, as_of))
        |> Enum.map(fn m ->
          %{
            mandate: m.id,
            action: m.action,
            instance: m.instance,
            expires_at: m.expires_at,
            cycle: "#{m.cycle.type}:#{m.cycle.ref || "-"}"
          }
        end)

      base = %{
        actor: actor,
        held: held,
        petitions: Petition.list_for(actor, as_of: as_of),
        scope:
          "only #{actor}'s OWN mandates and petitions. A petition another actor opened is not listed " <>
            "here — pass its id in `pipeline` to see whether it was decided, claimed and used."
      }

      base = if as_of, do: Map.put(base, :as_of, AsOf.note(as_of, 0)), else: base

      case if(as_of, do: [], else: awaiting_for(params_channel(params))) do
        [] ->
          {:ok, base}

        proposals ->
          {:ok,
           Map.merge(base, %{
             awaiting_your_signoff: proposals,
             note:
               "#{length(proposals)} sign-off(s) await the USER. Put them to the user by NAME first, " <>
                 "id second. If the user approves one, call request_mandate action='approve' with " <>
                 "the user's own words in `pipeline`."
           })}
      end
    end
  end

  def execute(%{"action" => action} = params) when action in ["approve", "reject"] do
    if question_turn?(params) do
      {:error, :execution,
       "NOT RECORDED: this turn began as the user's QUESTION about a sign-off request, not as an answer " <>
         "to it, so the request stays open and this call changes nothing. Answer the question. The user decides " <>
         "with a plain yes or no to the request itself. Do not retry."}
    else
      decide_for_operator(action, params)
    end
  end

  def execute(%{"action" => other}),
    do:
      {:error, :schema,
       "unknown action #{inspect(other)} — expected one of: open, claim, status, withdraw, " <>
         "approve, reject"}

  def execute(_), do: {:error, :schema, "missing required param 'action' (string)"}

  defp question_turn?(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{goal: goal} -> Crane.Mandate.Proposal.question_turn?(goal)
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  defp question_turn?(_), do: false

  defp decide_for_operator(action, params) do
    stance = if action == "approve", do: :assent, else: :dissent
    channel = params_channel(params)

    opts =
      case params["rationale"] do
        r when is_binary(r) and r != "" -> [defense: r]
        _ -> []
      end

    case OperatorSignoff.decide(params["pipeline"], stance, channel, opts) do
      {:ok, result} ->
        {:ok, result}

      {:error, {:not_operator_channel, ch, trust}} ->
        {:error, :execution,
         "NOT RECORDED, and nothing changed. This is the '#{ch || "unknown"}' channel (trust " <>
           "#{inspect(trust)}); a sign-off is only recordable from the operator's own channel, " <>
           "or anyone who can send a message here could cast the operator's vote. Tell the sender plainly " <>
           "that an approval cannot be taken on this channel, and do not retry."}

      {:error, {:asker_cannot_grant, ch}} ->
        {:error, :execution,
         "NOT RECORDED, and nothing changed. That sign-off was raised from this same '#{ch}' channel, " <>
           "and the channel that asks cannot also grant. The operator decides it directly: a reply to " <>
           "the request on the operator's own chat, or the operator's bearer token. Tell the sender that, and do not retry."}

      {:error, :none_pending} ->
        {:error, :execution,
         "NOT RECORDED: nothing is waiting on the user's sign-off, so there is nothing " <>
           "to approve. Do not retry and do not pick a petition to apply this to — tell the user " <>
           "there is no open sign-off; if one was expected, it is already decided."}

      {:error, :no_match} ->
        {:error, :execution,
         "NOT RECORDED: could not tell which sign-off was meant, and guessing at an approval is " <>
           "worse than asking. What awaits the user: " <>
           awaiting_line() <>
           " Ask the user which one, by name."}

      {:error, {:ambiguous, renders}} ->
        {:error, :execution,
         "NOT RECORDED: more than one pending sign-off matches what the user said — " <>
           Enum.map_join(renders, " | ", fn r -> "#{r.name} (#{r.id})" end) <>
           ". Nothing was decided. Ask the user which of these is meant, by name."}

      {:error, {:pipeline_rejected, reason}} ->
        {:error, :execution,
         "NOT RECORDED: the pipeline refused the position (#{inspect(reason)}); the petition is " <>
           "unchanged. Report this rather than retrying."}

      {:error, :not_operator_seated} ->
        {:error, :execution,
         "NOT RECORDED: that petition is not one the user decides alone, so the user's say-so does " <>
           "not resolve it. Report who does (governance_board shows the electorate)."}

      {:error, reason} ->
        {:error, :execution, "could not record the sign-off: #{inspect(reason)}"}
    end
  end

  defp signoff_hint(pipeline_id) do
    if Petition.operator_decides?(pipeline_id) do
      "If the USER has just said they approve it, that is a sign-off, not a claim: call " <>
        "request_mandate with action='approve' and pipeline='#{pipeline_id}'. " <>
        "Otherwise it is still waiting on the user."
    else
      "It is waiting on its electorate; governance_board shows who."
    end
  end

  defp awaiting_for(channel) do
    if operator_trusted?(channel), do: OperatorSignoff.awaiting_proposals(), else: []
  rescue
    e ->
      Crane.FailSoft.record("request_mandate.awaiting_for", e)
      []
  end

  defp operator_trusted?(channel) when is_binary(channel) do
    Crane.Mandate.Standing.operator_trust?(Crane.Permissions.ChannelPolicy.profile(channel))
  rescue
    _ -> false
  end

  defp operator_trusted?(_), do: false

  defp awaiting_line do
    case OperatorSignoff.awaiting_proposals() do
      [] -> "nothing."
      ps -> Enum.map_join(ps, " | ", fn p -> "#{p.name} (#{p.id})" end)
    end
  rescue
    _ -> "could not be listed."
  end

  defp own_petitions_hint(actor) do
    case Petition.list_for(actor) do
      [] ->
        "You have no petitions of your own open."

      petitions ->
        "Your own petitions are: " <> Enum.map_join(petitions, ", ", & &1.pipeline) <> "."
    end
  rescue
    _ -> "Call request_mandate action='status' to list your own petitions."
  end

  defp passer(%{electorate: "arbiter", arbiter: a}) when is_binary(a), do: a

  defp passer(%{electorate: "roster", voters: voters, positions: positions})
       when is_list(voters) and voters != [] do
    cast = Enum.map(positions || [], & &1.actor)

    case Enum.reject(voters, &(&1 in cast)) do
      [] -> "the electorate (#{Enum.join(voters, ", ")})"
      pending -> "the electorate (#{Enum.join(pending, ", ")} still to cast)"
    end
  end

  defp passer(_), do: "the plane"

  defp already_claimed(pipeline_id, actor) do
    case Petition.claimed_state(pipeline_id, actor) do
      {:held, %Mandate{} = m} ->
        {:ok,
         %{
           claimed: false,
           already_held: true,
           granted: true,
           mandate: m.id,
           action: m.action,
           instance: m.instance,
           expires_at: m.expires_at,
           cycle: "#{m.cycle.type}:#{m.cycle.ref || "-"}",
           note:
             "ALREADY YOURS — nothing was rejected and nothing is pending. Petition #{pipeline_id} " <>
               "PASSED and its key was already issued to you as mandate #{m.id}, which is LIVE now " <>
               "for '#{m.action}' (a petition that passes at open is claimed inside that same call). " <>
               "Do not call claim again. Retry your original '#{m.action}' call now, with the SAME " <>
               "parameters."
         }}

      {:spent, %Mandate{} = m} ->
        {:error, :execution,
         "NOT CLAIMED: petition #{pipeline_id} PASSED — it was not rejected — and its one-shot key " <>
           "was already issued as mandate #{m.id}, which is no longer live (#{m.status}" <>
           if(m.closed_reason, do: ": #{m.closed_reason}", else: "") <>
           "). Claiming again cannot re-issue it. If you still need '#{m.action}', open a NEW " <>
           "petition; call request_mandate action='status' to see what you hold."}

      {:not_the_petitioner, _holder} ->
        {:error, :execution,
         "NOT CLAIMED: petition #{pipeline_id} is not yours — it belongs to another actor, it " <>
           "passed, and its own petitioner has already claimed it. Nothing about it can be claimed " <>
           "by you, and retrying will not change that. If you need the action, open your own petition."}

      _ ->
        {:error, :execution,
         "NOT CLAIMED: petition #{pipeline_id} passed and was already claimed — the key is one-shot " <>
           "and has been issued. Call request_mandate action='status' to see what you hold."}
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case ContextBuffer.get_job_meta(job_id)[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :execution,
         "this job carries no attributable actor identity, and a mandate must belong to " <>
           "someone — a petition with a forgeable holder is worse than none"}
    end
  rescue
    _ -> {:error, :execution, "could not resolve the acting actor"}
  end

  defp acting_actor(_), do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  defp require_param(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, :schema, "missing required param '#{key}' (string)"}
    end
  end

  defp not_a_spawn("spawn_actor") do
    {:error, :execution,
     "a new actor is not petitioned per job: the electorate votes on building it. Call capability_request " <>
       "with action \"propose\" and capability \"<the missing capability>\" — it returns the builder's " <>
       "questionnaire; submit it filled and the vote opens. A passed vote builds the actor, which starts " <>
       "shadow and serves later requests after its admission and tests. `check` first: the need may already be on file."}
  end

  defp not_a_spawn(_), do: :ok

  defp registered_action(for_action) do
    case Petition.near_miss(for_action) do
      {:known, registered} ->
        {:ok, registered}

      {:near_miss, nearest, score} ->
        {:error, :schema,
         "'#{for_action}' is not a registered tool or governance action — the nearest registered " <>
           "name is '#{nearest}' (similarity #{Float.round(score, 2)}). Nothing was opened: a petition " <>
           "for an unregistered name opens at the wrong strength, declares no reach, seats no " <>
           "stakeholders and, even if passed, permits no call. If you meant '#{nearest}', call " <>
           "request_mandate again with for_action='#{nearest}' and the exact parameters you will " <>
           "call it with; if you meant something else, name a tool find_capability lists."}

      :unknown ->
        {:ok, for_action}
    end
  end

  defp mandate_needed(for_action, instance, job_id) do
    channel = channel_of(job_id)

    with profile when not is_nil(profile) <- Crane.Permissions.ChannelPolicy.profile(channel),
         {:ok, %{locks: []}} <- Crane.Permissions.manifest_for(for_action),
         [] <- Crane.Permissions.locks_for(channel, for_action, instance) do
      internal_gate_answer(for_action, instance, job_id, fn ->
        {:ok,
         %{
           opened: false,
           needed: false,
           for_action: for_action,
           instance: instance,
           note:
             "NOT NEEDED — nothing was opened. '#{for_action}' is already permitted on channel " <>
               "'#{channel}' for these parameters, with no lock for a mandate to lift, so a " <>
               "petition would wait on someone for nothing. Call #{for_action} directly now. If " <>
               "that call fails, its error is about the call itself (a missing template, a bad " <>
               "parameter), not about permission: fix what it says rather than petitioning."
         }}
      end)
    else
      _ -> standing_grant_answer(for_action, instance, job_id)
    end
  rescue
    _ -> :needed
  end

  defp standing_grant_answer(for_action, instance, job_id) do
    ctx = Crane.Mandate.Gate.context_for(job_id)

    with channel when is_binary(channel) <- ctx[:channel],
         {:allow, admissions} <-
           allow_shape(Crane.Mandate.Gate.decide(for_action, instance, ctx, record: false)) do
      base = %{opened: false, needed: false, for_action: for_action, instance: instance}

      case Enum.find(admissions, &match?({:privilege, _}, &1)) do
        {:privilege, p} ->
          {:ok,
           Map.merge(base, %{
             privilege: p.id,
             note:
               "NOT NEEDED — nothing was opened. You hold a standing grant for '#{for_action}' on " <>
                 "channel '#{channel}' (#{p.id}), so the call is already admitted for you. Call " <>
                 "#{for_action} directly now with these parameters. If that call fails, its error " <>
                 "is about the call itself, not about permission: fix what it says."
           })}

        nil ->
          if not is_nil(Crane.Permissions.ChannelPolicy.profile(channel)) and
               registered_tool?(for_action) do
            label = admission_label(admissions)

            internal_gate_answer(for_action, instance, job_id, fn ->
              {:ok,
               Map.merge(base, %{
                 admission: label,
                 note:
                   "NOT NEEDED — nothing was opened. The permission gate already admits '#{for_action}' " <>
                     "with these parameters for you on channel '#{channel}' (#{label}): no lock on it is " <>
                     "tripped by this instance, so a petition would wait on someone for nothing. Call " <>
                     "#{for_action} directly now with these parameters. If that call fails, its error is " <>
                     "about the call itself (a sandbox rule, a bad parameter, a missing library), not " <>
                     "about permission: fix what it says rather than petitioning."
               })}
            end)
          else
            :needed
          end
      end
    else
      _ -> :needed
    end
  rescue
    e ->
      Logger.warning(
        "[request_mandate] admission check for #{for_action} raised #{Exception.message(e)}; treating as needed"
      )

      :needed
  catch
    :exit, _ -> :needed
  end

  defp internal_gate_answer(for_action, instance, job_id, channel_answer) do
    if internally_gated?(for_action) do
      ctx = Crane.Mandate.Gate.context_for(job_id)
      base = %{opened: false, needed: false, for_action: for_action, instance: instance}

      case Crane.Mandate.Gate.require(for_action, instance, ctx[:principal],
             record: false,
             channel: ctx[:channel]
           ) do
        {:ok, {kind, %{id: id}}} when kind in [:mandate, :privilege] ->
          {:ok,
           Map.merge(base, %{
             admission: id,
             note:
               "NOT NEEDED — nothing was opened. You already hold #{id}, which #{for_action}'s own " <>
                 "gate admits for these parameters. Call #{for_action} directly now with the same parameters."
           })}

        _ ->
          :needed
      end
    else
      channel_answer.()
    end
  end

  defp internally_gated?(for_action) do
    Map.has_key?(Crane.Mandate.Strength.tool_action_strength(), for_action) and
      case Crane.Permissions.manifest_for(for_action) do
        {:ok, %{locks: [], reach: reach}} -> :governance_petition not in reach
        _ -> false
      end
  end

  defp allow_shape(:allow), do: {:allow, []}
  defp allow_shape(other), do: other

  defp registered_tool?(for_action) do
    match?({:ok, _}, Crane.Permissions.manifest_for(for_action))
  rescue
    _ -> false
  end

  defp admission_label(admissions) do
    admissions
    |> Enum.map(fn
      {:ceiling, tier} -> "the channel's ceiling admits the #{tier} tier"
      {:standing, principal} -> "standing admission as #{principal}"
      {:mandate, %{id: id}} -> "mandate #{id}, which you already hold"
      {:privilege, %{id: id}} -> "standing grant #{id}"
      other -> inspect(other)
    end)
    |> case do
      [] -> "admitted by the gate with nothing to lift"
      labels -> Enum.join(labels, "; ")
    end
  end

  defp channel_of(job_id) when is_binary(job_id), do: ContextBuffer.get_job_meta(job_id)[:channel]
  defp channel_of(_), do: nil
  defp params_channel(%{"__job_id__" => job_id}) when is_binary(job_id), do: channel_of(job_id)
  defp params_channel(_), do: nil

  defp normalize_instance(nil), do: %{}
  defp normalize_instance(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp normalize_instance(_), do: %{}
end
