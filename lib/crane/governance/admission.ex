# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Admission do
  @moduledoc """
  Decides whether an actor may be admitted into the actor graph. A direct admission is enacted
  when the requester holds standing for the admit_actor action. Otherwise the request becomes
  a petition: either a graph patch pipeline awaiting an arbiter, or a privilege grant pipeline
  for actors holding standing privileges. Self-dealing is refused, privileged actors need
  operator sign-off, and behavior follows the configured admission mode (observe, petition, or
  enact). Outcomes are emitted to the governance event stream.
  - request/3: admits directly or falls back to a petition
  - admit/3: direct admission, validated and enacted through GraphPatch
  - petition/3: opens or reports an open admission pipeline
  - classify/1: reports whether an actor holds standing privileges
  - staff/2: resolves shadow holders and returns a disposition line
  """

  require Logger

  alias Crane.Governance.{GraphPatch, Pipeline, PipelineServer, Protected}
  alias Crane.Governance.GraphPatch.Validator
  alias Crane.Mandate.Gate

  @action "admit_actor"
  @stream "governance"
  @modes [:observe, :petition, :enact]
  @orchestrator "orchestrator:engine"

  def action, do: @action

  @spec mode() :: :observe | :petition | :enact
  def mode do
    case Application.get_env(:crane, :admission_mode, :observe) do
      m when m in @modes -> m
      _ -> :observe
    end
  end

  @spec request(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def request(actor_id, principal, opts \\ []) when is_binary(actor_id) do
    case admit(actor_id, principal, opts) do
      {:ok, _} = ok ->
        ok

      {:error, reason} when reason in [:no_standing, :self_dealing, :no_principal] ->
        petition_or_audit(actor_id, principal, opts, reason)

      {:error, {:operator_signoff_required, _} = reason} ->
        petition_or_audit(actor_id, principal, opts, reason)

      {:error, _} = err ->
        err
    end
  end

  @spec classify(String.t()) :: %{class: :plain | :privileged, reasons: [String.t()]}
  def classify(actor_id) when is_binary(actor_id) do
    reasons = List.wrap(privilege_reason(actor_id))
    %{class: if(reasons == [], do: :plain, else: :privileged), reasons: reasons}
  end

  @spec operator_signoff_reasons(map()) :: [String.t()]
  def operator_signoff_reasons(record) when is_map(record) do
    record
    |> ops_of()
    |> Enum.flat_map(fn
      %{"op" => "admit_actor", "id" => id} when is_binary(id) ->
        classify(id).reasons |> Enum.map(&("admits #{id} — " <> &1))

      _ ->
        []
    end)
  rescue
    e ->
      Crane.FailSoft.record("governance_admission.operator_signoff_reasons", e)
      []
  end

  def operator_signoff_reasons(_), do: []

  defp privilege_reason(actor_id) do
    ids = identities(actor_id)

    held =
      Crane.Mandate.PrivilegeRegistry.list()
      |> Enum.filter(&(Map.get(&1, :holder) in ids and Map.get(&1, :status) != :revoked))
      |> Enum.map(&"#{&1.id} (#{&1.action})")

    if held != [],
      do:
        "it is the named holder of standing privilege #{Enum.join(held, ", ")} — " <>
          "mandate-bound action it may take without petitioning"
  rescue
    _ ->
      "the privilege registry could not be read, so it cannot be shown to hold no standing privilege"
  catch
    :exit, _ ->
      "the privilege registry could not be read, so it cannot be shown to hold no standing privilege"
  end

  defp identities(actor_id), do: [actor_id, actor_id <> ":engine"]

  defp ops_of(%{"ops" => ops}) when is_list(ops), do: ops
  defp ops_of(%{ops: ops}) when is_list(ops), do: ops

  defp ops_of(%{"patch_json" => json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"ops" => ops}} when is_list(ops) -> ops
      _ -> []
    end
  end

  defp ops_of(_), do: []

  defp would_seat(proposer) do
    arbiter = Application.get_env(:crane, :graph_patch_arbiter, Crane.Principals.responsible())

    if proposer == arbiter,
      do: Application.get_env(:crane, :graph_patch_conflict_arbiter, "operator"),
      else: arbiter
  end

  defp petition_or_audit(actor_id, principal, opts, direct_refused) do
    cls = classify(actor_id)
    proposer = if is_binary(principal) and principal != "", do: principal, else: "unattributed"

    audited =
      if cls.class == :plain and Protected.principal?(would_seat(proposer)) and
           not self_dealing?(actor_id, @orchestrator) and is_nil(open_admission(actor_id)) do
        reason =
          "plain admission on behalf of #{proposer} (no standing privilege held): " <>
            (Keyword.get(opts, :reason) || "admission requested by #{proposer}")

        admit(
          actor_id,
          @orchestrator,
          opts
          |> Keyword.put(:channel, nil)
          |> Keyword.put(:reason, reason)
          |> Keyword.put(:on_behalf_of, proposer)
        )
      else
        :not_applicable
      end

    case audited do
      {:ok, r} ->
        {:ok, r |> Map.put(:direct_refused, direct_refused) |> Map.put(:on_behalf_of, proposer)}

      other ->
        case petition(actor_id, principal, opts) do
          {:ok, p} ->
            p = Map.put(p, :direct_refused, direct_refused)

            {:ok,
             if(match?({:error, _}, other),
               do: Map.put(p, :audited_route_refused, elem(other, 1)),
               else: p
             )}

          err ->
            err
        end
    end
  end

  @spec standing(String.t(), String.t() | nil, keyword()) :: {:ok, term()} | {:error, term()}
  def standing(_actor_id, principal, _opts) when not is_binary(principal),
    do: {:error, :no_principal}

  def standing(actor_id, principal, opts) do
    channel = Keyword.get(opts, :channel)

    case Gate.require(@action, instance(actor_id), principal, record: false, channel: channel) do
      {:ok, {:authority, _}} when not is_nil(channel) -> {:error, :no_standing}
      {:ok, route} -> {:ok, route}
      {:error, :registry_down} -> {:error, :registry_down}
      {:error, _} -> {:error, :no_standing}
    end
  rescue
    _ -> {:error, :no_standing}
  catch
    :exit, _ -> {:error, :no_standing}
  end

  @spec admit(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def admit(actor_id, principal, opts \\ []) when is_binary(actor_id) do
    channel = Keyword.get(opts, :channel)
    reason = Keyword.get(opts, :reason) || "admission requested by #{inspect(principal)}"

    cls = classify(actor_id)

    with :ok <- refuse_self_dealing(actor_id, principal),
         :ok <- operator_signs(cls, principal),
         {:ok, route} <- standing(actor_id, principal, opts),
         :ok <- admissible(actor_id, principal),
         {:ok, _} <- record_admission(actor_id, principal, channel, route, opts),
         {:ok, result} <- enact_direct(actor_id, principal, reason) do
      Gate.complete(@action, instance(actor_id), principal,
        reason: "admission of #{actor_id} enacted"
      )

      via = route_label(route)

      emit("actor_admission", %{
        actor_id: actor_id,
        by: principal,
        channel: channel,
        route: "direct",
        via: via,
        job_id: Keyword.get(opts, :job_id),
        applied: result.applied,
        mode: result.mode,
        class: cls.class,
        privileged_because: cls.reasons,
        on_behalf_of: Keyword.get(opts, :on_behalf_of),
        reason: reason
      })

      {:ok,
       %{
         route: :direct,
         class: cls.class,
         via: via,
         admitted: result.applied,
         mode: result.mode,
         summary: result.summary
       }}
    else
      {:error, _} = err ->
        emit("actor_admission_refused", %{
          actor_id: actor_id,
          by: principal,
          channel: channel,
          reason: inspect(elem(err, 1))
        })

        err
    end
  end

  @spec petition(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def petition(actor_id, principal, opts \\ []) when is_binary(actor_id) do
    proposer = if is_binary(principal) and principal != "", do: principal, else: "unattributed"
    reason = Keyword.get(opts, :reason) || "admission requested by #{proposer}"
    cls = classify(actor_id)

    case open_admission(actor_id) do
      %Pipeline{kind: :privilege_grant, id: id, subject: subject} ->
        {:ok,
         %{
           route: :petition,
           class: :privileged,
           pipeline: id,
           stage: subject["stage"],
           arbiter: subject["ratifier"],
           ratifier: subject["ratifier"],
           already_open: true,
           proposed_by: subject["proposed_by"]
         }}

      %Pipeline{id: id, subject: subject} ->
        {:ok,
         %{
           route: :petition,
           pipeline: id,
           arbiter: subject["arbiter"] || arbiter_of(id),
           already_open: true,
           proposed_by: subject["requesting_actor"]
         }}

      nil when cls.class == :privileged ->
        petition_privileged(actor_id, proposer, reason, cls, opts)

      nil ->
        case GraphPatch.propose(%{
               requesting_actor: proposer,
               rationale: "admit #{actor_id}: " <> reason,
               ops: [admit_op(actor_id)]
             }) do
          {:ok, %{ref: ref, routed_to: arbiter, status: status}} ->
            emit("actor_admission", %{
              actor_id: actor_id,
              by: proposer,
              channel: Keyword.get(opts, :channel),
              route: "petition",
              pipeline: ref,
              arbiter: arbiter,
              job_id: Keyword.get(opts, :job_id),
              class: cls.class,
              privileged_because: cls.reasons,
              reason: reason
            })

            {:ok,
             %{
               route: :petition,
               class: cls.class,
               pipeline: ref,
               arbiter: arbiter,
               status: status,
               already_open: false,
               proposed_by: proposer
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  defp petition_privileged(actor_id, proposer, reason, cls, opts) do
    case Crane.Mandate.PrivilegeGrant.propose_admission(actor_id, proposer,
           rationale: reason,
           channel: Keyword.get(opts, :channel),
           job_id: Keyword.get(opts, :job_id)
         ) do
      {:ok, v} ->
        emit("actor_admission", %{
          actor_id: actor_id,
          by: proposer,
          channel: Keyword.get(opts, :channel),
          route: "petition",
          pipeline: v.pipeline,
          stage: v.stage,
          electorate: v.electorate,
          required: v.required,
          arbiter: v.arbiter,
          ratifier: v.ratifier,
          job_id: Keyword.get(opts, :job_id),
          class: cls.class,
          privileged_because: cls.reasons,
          reason: reason
        })

        {:ok,
         %{
           route: :petition,
           class: :privileged,
           pipeline: v.pipeline,
           stage: v.stage,
           status: v.status,
           electorate: v.electorate,
           required: v.required,
           voters: v.voters,
           arbiter: v.ratifier,
           ratifier: v.ratifier,
           stage_one_arbiter: v.arbiter,
           already_open: v.already_open,
           proposed_by: proposer
         }}

      {:error, _} = err ->
        err
    end
  end

  @spec open_admission(String.t()) :: Pipeline.t() | nil
  def open_admission(actor_id) when is_binary(actor_id) do
    PipelineServer.list()
    |> Enum.find(fn
      %Pipeline{kind: :graph_patch, status: :open, subject: s} ->
        admits?(s, actor_id)

      %Pipeline{
        kind: :privilege_grant,
        status: :open,
        subject: %{"grant_kind" => "admission", "actor" => a}
      } ->
        a == actor_id

      _ ->
        false
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec self_dealing?(String.t(), term()) :: boolean()
  def self_dealing?(actor_id, principal) when is_binary(actor_id) and is_binary(principal) do
    principal == actor_id or principal == actor_id <> ":engine"
  end

  def self_dealing?(_, _), do: false

  @spec on_pipeline_passed(term()) :: :ok
  def on_pipeline_passed(%Pipeline{kind: :graph_patch, status: :passed, id: id}) do
    if GraphPatch.mode() != :off do
      spawn(fn ->
        outcome =
          try do
            GraphPatch.enact(id)
          rescue
            e -> {:error, {:raised, Exception.message(e)}}
          catch
            :exit, reason -> {:error, {:exit, reason}}
          end

        emit("graph_patch_enact_on_pass", %{
          ref: id,
          outcome: if(match?({:ok, _}, outcome), do: "enacted", else: "refused"),
          detail: inspect(outcome, limit: 20)
        })
      end)
    end

    :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec staff([map()], keyword()) :: map()
  def staff(holders, ctx \\ []) do
    target = pick_target(holders)
    from = ctx[:from_actor]
    mode = mode()
    lookup_only? = ctx[:lookup_only] == true

    {disposition, detail} =
      case {mode, target} do
        {_, nil} ->
          {:told, %{}}

        {_, _} when lookup_only? ->
          {:told, %{lookup_only: true}}

        {:observe, _} ->
          {:told, %{}}

        {:petition, t} ->
          case petition_or_audit(
                 t.id,
                 from || @orchestrator,
                 [reason: seam_reason(ctx), channel: ctx[:channel], job_id: ctx[:job_id]],
                 :seam
               ) do
            {:ok, %{route: :direct, admitted: true} = r} ->
              {:admitted, Map.take(r, [:via, :on_behalf_of])}

            {:ok, %{route: :direct} = r} ->
              {:told, %{mode: r.mode}}

            {:ok, p} ->
              {:petitioned, Map.take(p, [:pipeline, :arbiter, :already_open, :stage, :ratifier])}

            {:error, reason} ->
              {:told, %{error: inspect(reason)}}
          end

        {:enact, t} ->
          case admit(t.id, @orchestrator,
                 reason: seam_reason(ctx),
                 channel: nil,
                 job_id: ctx[:job_id]
               ) do
            {:ok, %{admitted: true} = r} ->
              {:admitted, Map.take(r, [:via])}

            {:ok, r} ->
              {:told, %{mode: r.mode}}

            {:error, reason} ->
              case petition(t.id, @orchestrator, reason: seam_reason(ctx), job_id: ctx[:job_id]) do
                {:ok, p} ->
                  {:petitioned,
                   Map.take(p, [:pipeline, :arbiter, :already_open, :stage, :ratifier])
                   |> Map.put(:direct_refused, inspect(reason))}

                {:error, r2} ->
                  {:told, %{error: inspect({reason, r2})}}
              end
          end
      end

    emit("shadow_actor_reached", %{
      actor_id: target && target.id,
      holders: Enum.map(holders, & &1.id),
      capability: ctx[:capability],
      seam: ctx[:seam],
      from_actor: from,
      channel: ctx[:channel],
      job_id: ctx[:job_id],
      mode: mode,
      lookup_only: lookup_only?,
      disposition: disposition,
      detail: Crane.JsonSafe.sanitize(detail)
    })

    %{disposition: disposition, target: target, line: line(disposition, target, detail)}
  rescue
    e ->
      Logger.warning("[admission] staff seam failed: #{Exception.message(e)}")
      %{disposition: :told, target: nil, line: ""}
  catch
    :exit, reason ->
      Logger.warning("[admission] staff seam exited: #{inspect(reason)}")
      %{disposition: :told, target: nil, line: ""}
  end

  @spec door_line(String.t()) :: String.t()
  def door_line(actor_id) when is_binary(actor_id) do
    "To staff it, call admit_actor with actor \"#{actor_id}\" and a one-line reason: " <>
      "that admits it at once if you hold standing for admit_actor, and otherwise opens its " <>
      "admission for the arbiter's review (governance_board shows the outcome)."
  end

  defp instance(actor_id), do: %{"actor" => actor_id}

  defp refuse_self_dealing(actor_id, principal) do
    if self_dealing?(actor_id, principal), do: {:error, :self_dealing}, else: :ok
  end

  defp operator_signs(%{class: :plain}, _principal), do: :ok

  defp operator_signs(%{class: :privileged, reasons: reasons}, principal),
    do: Crane.Mandate.PrivilegeGrant.direct_conferral(principal, reasons)

  defp admit_op(actor_id), do: %{"op" => "admit_actor", "id" => actor_id}

  defp record_admission(actor_id, principal, channel, _route, opts) do
    Gate.require(@action, instance(actor_id), principal,
      record: true,
      channel: channel,
      context: %{actor: actor_id, job: Keyword.get(opts, :job_id)}
    )
  end

  defp admissible(actor_id, principal) do
    case Validator.validate([admit_op(actor_id)], GraphPatch.graph_snapshot(),
           artifact_exists?: &GraphPatch.artifact_exists?/1,
           proposer: principal
         ) do
      {:ok, _} -> :ok
      {:error, {:invalid_patch, reasons}} -> {:error, {:invalid_patch, reasons}}
    end
  end

  defp enact_direct(actor_id, principal, reason, attempt \\ 1) do
    ops = [admit_op(actor_id)]
    snapshot = GraphPatch.graph_snapshot()

    case Validator.validate(ops, snapshot,
           artifact_exists?: &GraphPatch.artifact_exists?/1,
           proposer: principal
         ) do
      {:ok, _} ->
        record = %{
          "requesting_actor" => principal,
          "rationale" => "admit #{actor_id}: " <> reason,
          "op_count" => 1,
          "base_version" => Validator.fingerprint(snapshot, ops),
          "patch_json" => Jason.encode!(%{"ops" => ops}),
          "admitted_by" => principal,
          "route" => "direct"
        }

        case GraphPatch.enact(record) do
          {:ok, %{applied: applied, mode: mode, summary: summary}} ->
            {:ok, %{applied: applied, mode: mode, summary: summary}}

          {:error, {:stale_base, _}} when attempt == 1 ->
            enact_direct(actor_id, principal, reason, 2)

          {:error, _} = err ->
            err
        end

      {:error, {:invalid_patch, reasons}} ->
        {:error, {:invalid_patch, reasons}}
    end
  end

  defp route_label({:mandate, %{id: id}}), do: "mandate:" <> id
  defp route_label({:privilege, %{id: id}}), do: "privilege:" <> id
  defp route_label({:authority, who}), do: "authority:" <> to_string(who)
  defp route_label(other), do: inspect(other)

  defp admits?(subject, actor_id) when is_map(subject) do
    case Jason.decode(subject["patch_json"] || "") do
      {:ok, %{"ops" => ops}} when is_list(ops) ->
        Enum.any?(ops, &(is_map(&1) and &1["op"] == "admit_actor" and &1["id"] == actor_id))

      _ ->
        false
    end
  end

  defp admits?(_, _), do: false

  defp arbiter_of(id) do
    case PipelineServer.get(id) do
      %Pipeline{scope: %{descriptor: %{"arbiter" => a}}} -> a
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp pick_target(holders) when is_list(holders) do
    shadow = Enum.filter(holders, &(to_string(Map.get(&1, :status, "")) == "shadow"))
    pool = if shadow == [], do: holders, else: shadow

    Enum.find(pool, &is_nil(Map.get(&1, :module))) || List.first(pool)
  end

  defp pick_target(_), do: nil

  defp seam_reason(ctx) do
    "reached for at the #{ctx[:seam] || :needs} seam" <>
      if(ctx[:capability], do: " for '#{ctx[:capability]}'", else: "") <>
      if(ctx[:from_actor], do: " by #{ctx[:from_actor]}", else: "") <>
      if(ctx[:job_id], do: " (job #{ctx[:job_id]})", else: "")
  end

  defp line(_disposition, nil, _detail), do: ""

  defp line(:told, target, _detail), do: door_line(target.id)

  defp line(:petitioned, target, %{
         pipeline: id,
         stage: stage,
         ratifier: ratifier,
         already_open: open?
       })
       when is_binary(stage) do
    "Its admission #{if open?, do: "was already", else: "has been"} proposed as pipeline #{id}: it holds a " <>
      "standing privilege, so the electorate votes first (stage: #{stage}) and only a passed vote goes to " <>
      "#{ratifier || "the operator"} to ratify; ratified, '#{target.id}' becomes routable for the NEXT request (not this one)."
  end

  defp line(:petitioned, target, %{pipeline: id, arbiter: arbiter, already_open: open?}) do
    "Its admission #{if open?, do: "was already", else: "has been"} proposed as pipeline #{id}, " <>
      "awaiting #{arbiter || "the arbiter"}'s assent; once passed it is enacted at once and " <>
      "'#{target.id}' becomes routable for the NEXT request (not this one)."
  end

  defp line(:petitioned, target, _detail),
    do: "Its admission has been proposed for review; '#{target.id}' is not routable yet."

  defp line(:admitted, target, _detail),
    do:
      "'#{target.id}' has just been admitted (shadow → active) by the orchestrator under its " <>
        "audited privilege; find_capability/delegate will route to it from now on."

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :admission_emitter, &Crane.EventLog.append/3)
    emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[admission] #{type} record failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[admission] #{type} record failed: #{inspect(reason)}")
      :ok
  end
end
