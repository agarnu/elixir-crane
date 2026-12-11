# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.AdmitActor do
  @moduledoc """
  Tool that lets an agent request admission of a shadow actor, a parked actor that is not yet
  routable, so work can be sent to it. The requesting principal is resolved from the job
  context, and any self-reported principal is ignored. If the caller holds standing for
  admit_actor on that actor, the admission is applied directly and serves the next request.
  Otherwise an admission petition is opened for the governance pipeline and enacted only when
  it passes. The module never creates actors.
  - execute/1 requires a non-empty "actor" id and a resolvable job context
  - The direct route enacts the admission when the caller has standing
  - The petition route opens a new admission or reports one already under review
  - Unknown or non-shadow actors are refused with a descriptive error
  """

  @behaviour Crane.Tool

  alias Crane.ContextBuffer
  alias Crane.Governance.Admission

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_petition],
      key: ["actor"],
      note:
        "asks for a shadow actor's admission; enacts it only under the caller's own standing " <>
          "for admit_actor (mandate or privilege), otherwise opens the arbiter's pipeline"
    )
  end

  @impl true
  def describe do
    %{
      name: "admit_actor",
      capabilities: ["admit-actor", "staff-shadow-actor"],
      description:
        "Ask for a parked (status shadow) actor to be admitted to service so work can be routed " <>
          "to it. Admitted at once if you hold standing for admit_actor on it; otherwise its " <>
          "admission is opened for the arbiter (see governance_board) and enacted when it passes. " <>
          "Never creates an actor; an admitted actor serves the NEXT request.",
      params: [
        %{
          name: "actor",
          type: "string",
          required: true,
          description: "the shadow actor's id",
          default: nil
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "what work is waiting on it",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"actor" => actor_id} = params) when is_binary(actor_id) and actor_id != "" do
    with {:ok, principal, meta} <- acting(params) do
      reason =
        case params["reason"] do
          r when is_binary(r) and r != "" -> String.slice(r, 0, 500)
          _ -> "requested by #{principal}"
        end

      case Admission.request(actor_id, principal,
             reason: reason,
             channel: meta[:channel],
             job_id: params["__job_id__"]
           ) do
        {:ok, %{route: :direct} = r} ->
          {:ok,
           flag_ignored(
             %{
               actor: actor_id,
               by: principal,
               route: "direct",
               class: r.class,
               via: r.via,
               admitted: r.admitted,
               note:
                 if(r.admitted,
                   do:
                     "'#{actor_id}' is now active: routable, delegable and attested for the NEXT request" <>
                       if(r[:on_behalf_of],
                         do:
                           " (enacted under the orchestrator's audited privilege — nobody's vote is awaited).",
                         else: "."
                       ),
                   else: "graph-patch mode is #{r.mode}: the admission was recorded, not applied."
                 )
             },
             params
           )}

        {:ok, %{route: :petition} = r} ->
          {:ok,
           flag_ignored(
             %{
               actor: actor_id,
               by: principal,
               route: "petition",
               class: r[:class],
               privileged_because: privileged_because(r),
               pipeline: r.pipeline,
               arbiter: r.arbiter,
               stage: r[:stage],
               already_open: r.already_open,
               admitted: false,
               note:
                 cond do
                   r.already_open and is_binary(r[:stage]) ->
                     "an admission for '#{actor_id}' is already open as #{r.pipeline} (proposed by #{r.proposed_by}, stage #{r[:stage]}); do not open another — the electorate votes, then #{r.arbiter || "the operator"} ratifies."

                   r.already_open ->
                     "an admission for '#{actor_id}' is already open as #{r.pipeline} (proposed by #{r.proposed_by}); do not open another — it awaits #{r.arbiter || "the arbiter"}."

                   is_binary(r[:stage]) ->
                     "'#{actor_id}' holds a standing privilege, so it stays shadow until the electorate passes #{r.pipeline} (#{r[:required] || "?"} of #{length(r[:voters] || [])}) AND #{r.arbiter || "the operator"} then ratifies; a failed vote never reaches the ratifier."

                   true ->
                     "'#{actor_id}' stays shadow until #{r.arbiter || "the arbiter"} assents on #{r.pipeline}; it is enacted the moment that passes."
                 end
             },
             params
           )}

        {:error, {:invalid_patch, reasons}} ->
          {:error, :execution, "admission refused: #{describe_reasons(reasons)}"}

        {:error, reason} ->
          {:error, :execution, "admission could not be requested: #{inspect(reason)}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'actor' (the shadow actor's id)"}

  defp acting(%{"__job_id__" => job_id}) when is_binary(job_id) do
    meta =
      try do
        ContextBuffer.get_job_meta(job_id) || %{}
      rescue
        e ->
          Crane.FailSoft.record("admit_actor.acting", e)
          %{}
      catch
        :exit, reason ->
          Crane.FailSoft.record("admit_actor.acting", {:exit, reason})
          %{}
      end

    case meta[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, meta}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — an admission request needs attributable identity"}
    end
  end

  defp acting(_), do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp privileged_because(%{direct_refused: {:operator_signoff_required, reasons}}), do: reasons
  defp privileged_because(_), do: nil

  defp flag_ignored(result, params) do
    if Map.has_key?(params, "principal") or Map.has_key?(params, "by"),
      do:
        Map.put(
          result,
          :ignored,
          "self-reported principal/by ignored; identity comes from job context"
        ),
      else: result
  end

  defp describe_reasons(reasons) when is_list(reasons) do
    Enum.map_join(reasons, "; ", fn
      {:unknown_actor, id} ->
        "no actor '#{id}' in the directory"

      {:not_shadow, id, status} ->
        "'#{id}' is status #{inspect(status)}, not shadow — nothing to admit"

      other ->
        inspect(other)
    end)
  end

  defp describe_reasons(other), do: inspect(other)
end
