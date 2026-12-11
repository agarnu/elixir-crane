# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.SoulSync do
  @moduledoc """
  Tool that lets an actor review and adopt newer versions of its own soul.md, or of an actor
  it tutors, once a candidate has been staged upstream. It exposes three actions and resolves
  the caller from job context, failing closed when identity cannot be resolved. Adoption is
  gated by a route computed from the caller, operator status, tutor, and agency level, and
  runs under the soul_adoption lock. The tool never edits soul text and never changes bonds,
  tutor, agency, status, or store ownership.
  - pending: lists every staged upstream soul candidate with the grace configuration
  - diff: shows what a staged candidate changes for the target actor
  - adopt: brings the staged candidate live for the target actor, subject to route
    authorization and the merge gate
  - actor_id: optional target actor, defaulting to the caller
  """
  @behaviour Crane.Tool

  alias Crane.{ExpertiseDirectoryServer, JobIdentity, SoulUpstream}

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:registry_read],
      key: ["action", "actor_id"],
      locks: [
        [
          when: %{"action" => "adopt"},
          reach: [:soul_adoption],
          key: ["action", "actor_id"],
          note:
            "brings a STAGED upstream soul.md live for the acting actor, one of its wards, or (orchestrator) an " <>
              "agency-0 actor — runtime fields kept from stable, SkillGuard + PermissionTable still gate, old stable " <>
              "archived; recorded as soul_adopted with decided_by + route"
        ]
      ],
      note:
        "pending/diff read the directory; adopt is :soul_adoption (:append) by lock; identity from job context, fail-closed"
    )
  end

  @impl true
  def describe do
    %{
      name: "soul_sync",
      capabilities: ["soul-sync", "soul-update", "self-update", "soul-adoption"],
      description:
        "Your own soul.md updates, at your discretion. When a newer version of an actor's soul.md has been staged " <>
          "upstream (your prompt announces it), `diff` shows what it changes and `adopt` brings it live " <>
          "for you — your own soul, an actor you tutor, or (orchestrator) a non-agentic actor. `pending` lists every " <>
          "staged candidate. It cannot edit text (use patch_skill), cannot change code, and never touches bonds, " <>
          "tutor, agency, status or store ownership — those stay as they are live.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "pending | diff | adopt",
          default: nil
        },
        %{
          name: "actor_id",
          type: "string",
          required: false,
          description: "the actor whose staged soul to diff/adopt (defaults to yourself)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "pending"}) do
    entries = SoulUpstream.pending()

    {:ok,
     %{
       action: "pending",
       count: length(entries),
       pending: entries,
       grace: SoulUpstream.config()
     }}
  end

  def execute(%{"action" => "diff"} = params) do
    with {:ok, target} <- target(params) do
      case SoulUpstream.diff(target) do
        {:ok, d} ->
          {:ok, Map.put(d, :action, "diff")}

        {:error, :no_candidate} ->
          {:error, :execution, "no staged upstream soul for #{target} — nothing to adopt"}

        {:error, reason} ->
          {:error, :execution, "diff failed: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "adopt"} = params) do
    with {:ok, target} <- target(params),
         {:ok, %JobIdentity{actor: caller, operator?: operator?}} <- JobIdentity.resolve(params),
         {:ok, route} <- authorize(caller, operator?, target) do
      case SoulUpstream.adopt(target, caller, route) do
        {:ok, payload} ->
          {:ok, Map.put(payload, :action, "adopt")}

        {:error, :no_candidate} ->
          {:error, :execution, "no staged upstream soul for #{target} — nothing to adopt"}

        {:error, {:merge_failed, reason}} ->
          {:error, :execution, "adoption refused by the merge gate: #{inspect(reason)}"}

        {:error, reason} ->
          {:error, :execution, "adopt failed: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => other}) when is_binary(other),
    do: {:error, :schema, "unknown action '#{other}'. Use: pending, diff, adopt"}

  def execute(_), do: {:error, :schema, "missing required param 'action'"}

  defp target(params) do
    case Map.get(params, "actor_id") do
      id when is_binary(id) and id != "" ->
        {:ok, id}

      _ ->
        case JobIdentity.resolve(params) do
          {:ok, %JobIdentity{actor: caller}} -> {:ok, caller}
          err -> err
        end
    end
  end

  defp authorize(caller, operator?, target) do
    tutor = safe(fn -> ExpertiseDirectoryServer.tutor(target) end, nil)
    agency = safe(fn -> agency_level(ExpertiseDirectoryServer.get_soul(target)) end, nil)

    case SoulUpstream.route_for(caller, operator?, target, tutor, agency) do
      {:ok, route} ->
        {:ok, route}

      {:error, :not_authorized} ->
        hint =
          cond do
            is_binary(tutor) ->
              "its tutor is #{tutor}"

            agency == 0 ->
              "it is non-agentic; the orchestrator or its tutor adopts for it"

            true ->
              "only #{target} itself, its tutor, or the operator (a delegated sub-job needs its parent's explicit scope) may adopt it"
          end

        {:error, :execution, "#{caller} may not adopt #{target}'s soul update — #{hint}"}
    end
  end

  defp agency_level(nil), do: nil

  defp agency_level(soul) do
    case Map.get(soul, :agency_level, Map.get(soul, "agency_level", 0)) do
      n when is_integer(n) -> n
      s when is_binary(s) -> Integer.parse(s) |> elem(0)
      _ -> 0
    end
  end

  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
