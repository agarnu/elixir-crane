# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DeclareComplete do
  @moduledoc """
  Tool module that lets an agent declare a phase scope's work complete, which is the
  governance completion signal. The actor's identity comes from the calling job's context, and
  the scope defaults to that job's dispatch scope. Registering completion does not stop actors
  with unfinished work from continuing.
  - execute/1 validates the params and routes the call based on the optional group param.
  - A sitting group leader's declaration is registered directly through the work-completion
    governance module.
  - Other group calls, or calls without a group, open a work_complete ballot on the group
    roster or among the scope's participants.
  - Known failure reasons are mapped to readable refusals, and a self-reported actor param is
    ignored and noted in the result.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance])
  end

  alias Crane.ContextBuffer
  alias Crane.Governance.WorkCompletion
  alias Crane.{Groups, JobQueue}

  @impl true
  def describe do
    %{
      name: "declare_complete",
      capabilities: ["work-completion-declaration", "completion-ballot", "scope-complete"],
      description:
        "Register (or move to register) a scope's work as COMPLETE — the " <>
          "governance completion signal. If you name a 'group' and you are its " <>
          "sitting leader, the completion is registered directly under your " <>
          "mandate. Otherwise this opens a work_complete ballot — on the " <>
          "group's roster if 'group' is given, else among the actors active in " <>
          "the phase scope — and voters use cast_position on the returned " <>
          "pipeline id. 'scope' defaults to your own job's dispatch scope. " <>
          "Registration stops nobody: actors with unfinished work may " <>
          "continue even after completion is registered. Your identity is " <>
          "taken from your job context.",
      params: [
        %{
          name: "scope",
          type: "string",
          required: false,
          description:
            "the phase scope (correlation id or job id) to register complete; " <>
              "defaults to the calling job's own scope",
          default: nil
        },
        %{
          name: "group",
          type: "string",
          required: false,
          description:
            "a group id: sitting leaders register directly, members open a " <>
              "roster ballot",
          default: nil
        },
        %{
          name: "summary",
          type: "string",
          required: false,
          description: "optional one-line summary of what was completed",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with {:ok, actor, job_id} <- acting_actor(params),
         {:ok, scope} <- resolve_scope(params, job_id) do
      opts = summary_opts(params)

      route =
        case params["group"] do
          group when is_binary(group) and group != "" ->
            with :ok <- enabled(), do: via_group(group, actor, scope, opts)

          _ ->
            via_scope(scope, actor, opts)
        end

      case route do
        {:ok, result} -> {:ok, flag_ignored_actor(result, params)}
        {:error, reason} when not is_binary(reason) -> {:error, refusal(reason)}
        {:error, text} -> {:error, text}
      end
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map"}

  defp via_group(group, actor, scope, opts) do
    case WorkCompletion.declare_completion(group, actor, scope, opts) do
      {:ok, completed} ->
        {:ok, registered(scope, completed)}

      {:error, reason} when reason == :no_leader or elem(reason, 0) == :not_the_leader ->
        with {:ok, pipeline} <-
               WorkCompletion.propose_completion(scope, actor, Keyword.put(opts, :group, group)),
             do: {:ok, opened(pipeline, scope)}

      {:error, _} = err ->
        err
    end
  end

  defp via_scope(scope, actor, opts) do
    with {:ok, pipeline} <- WorkCompletion.propose_completion(scope, actor, opts),
         do: {:ok, opened(pipeline, scope)}
  end

  defp registered(scope, completed) do
    %{
      registered: true,
      scope: to_string(scope),
      authority: completed,
      allowance:
        "completion is registered, not enforced — actors with unfinished " <>
          "work in this scope are allowed to continue"
    }
  end

  defp opened(pipeline, scope) do
    %{
      opened: true,
      pipeline: pipeline.id,
      kind: pipeline.kind,
      scope: to_string(scope),
      electorate: pipeline.scope.descriptor["roster"],
      required: threshold_required(pipeline),
      next_step:
        "voters use the cast_position tool: params {\"pipeline\": " <>
          "\"#{pipeline.id}\", \"stance\": \"assent\"}; a majority passes, " <>
          "and the completion is registered automatically by the hourly sweep"
    }
  end

  defp threshold_required(%{threshold: {:quorum, %{required: n}}}), do: n
  defp threshold_required(_), do: nil

  defp refusal(:already_complete),
    do: "this scope is already registered complete — nothing further to declare"

  defp refusal({:vote_already_open, id}),
    do:
      "a completion ballot is already open for this scope (pipeline '#{id}') " <>
        "— vote on it with cast_position instead of opening a rival"

  defp refusal(:no_participants),
    do:
      "no actors are marked in this phase scope yet, so there is no " <>
        "electorate — either work in the scope first (marks register you) or " <>
        "route through a group ('group' param)"

  defp refusal({:not_a_participant, actor}),
    do:
      "'#{actor}' is not marked in this phase scope — only the scope's " <>
        "participants may open its completion ballot"

  defp refusal({:unknown_group, id}), do: "no group '#{id}' exists"

  defp refusal({:group_not_live, status}),
    do: "the group is #{status} — only live groups can act"

  defp refusal({:not_a_member, actor}),
    do: "'#{actor}' is not a member of this group — only members may open its ballots"

  defp refusal({:group_not_in_scope, group}),
    do:
      "no member of group '#{group}' is working in this scope — a group may " <>
        "only declare work complete in a scope it has a stake in, so it cannot " <>
        "speak for another team's work"

  defp refusal(:phase_state_unavailable), do: "phase state unavailable"

  defp refusal({:phase_state_unavailable, _} = r), do: "phase state unavailable: #{inspect(r)}"

  defp refusal({:groups_unavailable, _} = r), do: "groups registry unavailable: #{inspect(r)}"
  defp refusal(:groups_unavailable), do: "groups registry unavailable"

  defp refusal({:pipelines_unavailable, _} = r),
    do: "governance pipelines unavailable: #{inspect(r)}"

  defp refusal(:pipelines_unavailable), do: "governance pipelines unavailable"

  defp refusal(reason), do: "could not register or propose completion: #{inspect(reason)}"

  defp resolve_scope(%{"scope" => scope}, _job_id) when is_binary(scope) and scope != "",
    do: {:ok, scope}

  defp resolve_scope(_params, job_id), do: {:ok, JobQueue.scope_of_job(job_id)}

  defp summary_opts(%{"summary" => summary}) when is_binary(summary) and summary != "",
    do: [summary: summary]

  defp summary_opts(_), do: []

  defp enabled do
    if Groups.enabled?() do
      :ok
    else
      {:error,
       "the groups layer is disabled on this system (:groups_enabled) — " <>
         "omit the 'group' param to open a scope-participant ballot instead"}
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, job_id}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "declaring completion requires attributable identity"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp flag_ignored_actor(result, %{"actor" => _}),
    do:
      Map.put(
        result,
        :note,
        "self-reported 'actor' param ignored; identity comes from job context"
      )

  defp flag_ignored_actor(result, _params), do: result
end
