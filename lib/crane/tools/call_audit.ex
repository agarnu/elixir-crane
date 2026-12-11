# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CallAudit do
  @moduledoc """
  Tool module that lets an actor request an independent audit of a scope: global, a plane, or
  a graph rooted at an actor. The sign action records the acting actor's signature toward that
  request and opens the audit once a third of the scope's eligible actors, with a minimum of
  seven, have signed. The status action reports the scope, any open call, the signature tally,
  and the electorate size. The acting actor is taken from the job's metadata, and a call
  without an attributable actor is refused.
  - execute/1 with action 'sign': records a signature for the scope, with an optional reason.
  - execute/1 with action 'status': reports the open call and its tally for the scope.
  - scope: global (default), plane:<id>, or graph:<actor>.
  - reason: optional text stating why an audit is warranted.
  """

  @behaviour Crane.Tool
  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_petition, :governance_read, :registry_read],
      key: ["action", "scope"],
      note:
        "signs an audit-call pipeline; the audit opens only when one third (min 7) of the scope's actors have signed"
    )
  end

  alias Crane.Auditor.{Call, Scope}
  alias Crane.ContextBuffer
  alias Crane.Governance.Pipeline

  @impl true
  def describe do
    %{
      name: "call_audit",
      capabilities: ["call-audit", "request-audit", "audit-the-system", "governance-oversight"],
      description:
        "Sign a call for an independent audit of a scope (global, plane:<id>, graph:<actor>). " <>
          "The audit opens when a third of the scope's actors (min 7) have signed. action=sign|status.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "sign | status",
          default: nil
        },
        %{
          name: "scope",
          type: "string",
          required: false,
          description: "global (default) | plane:<id> | graph:<actor>",
          default: "global"
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "why an audit is warranted",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "sign"} = params) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, scope} <- scope_param(params) do
      case Call.sign(scope, actor, reason: Map.get(params, "reason")) do
        {:ok, result} ->
          {:ok,
           Map.merge(result, %{
             signer: actor,
             note:
               if(result.audit,
                 do:
                   "threshold reached — audit #{result.audit} opened; its report will be published (audit_reports)",
                 else: "signature recorded: #{result.signatures}/#{result.required} needed"
               )
           })}

        {:error, {:not_in_scope, wire}} ->
          {:error, :execution,
           "#{actor} is not in the electorate of scope #{wire} (registered, acting, agentic actors only)"}

        {:error, {:scope_too_small, n, required}} ->
          {:error, :execution,
           "scope has #{n} eligible actor(s) but #{required} signatures are needed (minimum 7): sign a wider scope, " <>
             "or ask the operator to open the audit directly"}

        {:error, :closed} ->
          {:error, :execution, "this audit call has already passed"}

        {:error, reason} ->
          {:error, :execution, "could not sign: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "status"} = params) do
    with {:ok, _actor} <- acting_actor(params),
         {:ok, scope} <- scope_param(params) do
      members = Scope.members(scope)
      required = Scope.required_signatories(length(members))

      case Call.open_call(scope) do
        nil ->
          {:ok,
           %{
             scope: Scope.describe(scope),
             open_call: nil,
             electorate_size: length(members),
             required: required
           }}

        %Pipeline{} = p ->
          t = Pipeline.tally(p)

          {:ok,
           %{
             scope: Scope.describe(scope),
             open_call: p.id,
             signatures: t.assent,
             required: required,
             electorate_size: length(members)
           }}
      end
    end
  end

  def execute(%{"action" => other}) when is_binary(other),
    do: {:error, :schema, "action must be sign or status; got #{inspect(other)}"}

  def execute(_), do: {:error, :schema, "requires 'action' (sign | status)"}

  defp scope_param(params) do
    case Scope.parse(Map.get(params, "scope") || "global") do
      {:ok, scope} -> {:ok, scope}
      {:error, _} -> {:error, :schema, "scope must be global, plane:<id> or graph:<actor>"}
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case ContextBuffer.get_job_meta(job_id)[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :execution,
         "this job carries no attributable actor identity; a signature must belong to someone"}
    end
  rescue
    _ -> {:error, :execution, "could not resolve the acting actor"}
  end

  defp acting_actor(_), do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}
end
