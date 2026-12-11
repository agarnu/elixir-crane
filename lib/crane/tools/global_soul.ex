# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.GlobalSoul do
  @moduledoc """
  Tool module through which an actor reads, proposes, enacts, or withdraws amendments to the
  global soul, the shared text every actor reads. Identity and channel come from the job
  context, and calls fail closed when no actor identity is present. Read, status, propose, and
  withdraw are trusted; enact is the only action that writes the file and requires a
  soul_mutation lock and a global_soul:amend mandate.
  - read: returns the head, sections, action, and plane id
  - propose: stages an amendment routed to the plane, to global, or direct, and opens a
    petition when routed to a vote
  - status: lists proposals visible to the calling principal, without their bodies
  - enact: applies a staged proposal
  - withdraw: retracts a proposal
  """

  @behaviour Crane.Tool

  alias Crane.GlobalSoul
  alias Crane.Mandate.Gate

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_read, :governance_petition],
      key: ["action"],
      locks: [
        [
          when: %{"action" => "enact"},
          reach: [:soul_mutation],
          key: ["action"],
          note:
            "APPLIES a staged amendment to the GLOBAL soul every actor reads. The only action " <>
              "that writes the file. Proves Gate.require(\"global_soul:amend\") internally as " <>
              "well, and Crane.GlobalSoul.enact/3 refuses any channel that does not honour " <>
              "mandates before that — this lock is the outermost of three"
        ]
      ],
      note:
        "amends the GLOBAL soul behind Gate.require(\"global_soul:amend\"); identity and channel " <>
          "come from job context, fail-closed. read/status/propose/withdraw are :trusted; enact " <>
          "carries :soul_mutation by lock"
    )
  end

  @impl true
  def describe do
    %{
      name: "global_soul",
      capabilities: ["global-soul-amendment", "shared-canon", "self-improvement"],
      description:
        "Read or propose amendments to the GLOBAL soul (the text every actor shares). " <>
          "propose with route plane|global opens a vote; enact applies a passed/privileged proposal.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "read | propose | status | enact | withdraw",
          default: nil
        },
        %{
          name: "summary",
          type: "string",
          required: false,
          description: "one line saying what changes and why (propose)",
          default: nil
        },
        %{
          name: "body",
          type: "string",
          required: false,
          description: "the complete new body (propose; alternative to section+content)",
          default: nil
        },
        %{
          name: "section",
          type: "string",
          required: false,
          description: "an existing '## Section' header to replace (propose)",
          default: nil
        },
        %{
          name: "content",
          type: "string",
          required: false,
          description: "the section's new content (propose, with section)",
          default: nil
        },
        %{
          name: "route",
          type: "string",
          required: false,
          description:
            "plane (self-improvement plane votes) | global (all actors vote) | direct (no vote; privilege holders)",
          default: "plane"
        },
        %{
          name: "proposal",
          type: "string",
          required: false,
          description: "proposal id (enact, withdraw)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "read"}) do
    {:ok,
     %{
       head: GlobalSoul.head(),
       sections: GlobalSoul.sections(),
       action: GlobalSoul.action(),
       plane: GlobalSoul.plane_id()
     }}
  end

  def execute(%{"action" => "status"} = params) do
    with {:ok, %{principal: me}} <- identity(params) do
      proposals =
        GlobalSoul.proposals()
        |> Enum.map(&Map.drop(&1, ["body"]))

      {:ok, %{me: me, proposals: proposals, head: GlobalSoul.head()}}
    end
  end

  def execute(%{"action" => "propose"} = params) do
    with {:ok, %{principal: me, channel: channel}} <- identity(params),
         {:ok, summary} <- require_param(params, "summary") do
      attrs =
        %{
          "proposed_by" => me,
          "summary" => summary,
          "route" => Map.get(params, "route") || "plane"
        }
        |> Map.merge(Map.take(params, ["body", "section", "content"]))

      case GlobalSoul.propose(attrs, channel: channel) do
        {:ok, %{"pipeline" => pipeline} = p} when is_binary(pipeline) ->
          {:ok,
           Map.drop(p, ["body"])
           |> Map.put(
             :note,
             "Proposal #{p["id"]} staged and petition #{pipeline} opened (#{p["electorate"]}, " <>
               "#{p["required"]} required" <>
               if(p["arbiter"], do: ", arbiter #{p["arbiter"]}", else: "") <>
               "). When it PASSES, call enact with this proposal id. Do not re-propose."
           )}

        {:ok, p} ->
          {:ok,
           Map.drop(p, ["body"])
           |> Map.put(
             :note,
             "Proposal #{p["id"]} staged with no vote (route direct). enact will succeed only " <>
               "for a principal holding global_soul:amend — the orchestrator's audited privilege " <>
               "or the operator; otherwise re-propose with route plane or global."
           )}

        {:error, reason} ->
          {:error, :execution, "propose refused: #{format(reason)}"}
      end
    end
  end

  def execute(%{"action" => "enact"} = params) do
    with {:ok, %{principal: me, channel: channel}} <- identity(params),
         {:ok, id} <- require_param(params, "proposal") do
      case GlobalSoul.enact(id, me, channel: channel) do
        {:ok, result} ->
          {:ok,
           Map.merge(result, %{
             proposal: id,
             note:
               "Global soul is now v#{result.version} (#{result.route}: #{result.admission}). Every later job reads it."
           })}

        {:error, :no_mandate} ->
          {:error, :execution,
           "enact refused: no mandate, privilege or standing for global_soul:amend as #{me}. " <>
             "If your petition is still open, wait for it to pass; if it was rejected, the change is declined."}

        {:error, reason} ->
          {:error, :execution, "enact refused: #{format(reason)}"}
      end
    end
  end

  def execute(%{"action" => "withdraw"} = params) do
    with {:ok, %{principal: me}} <- identity(params),
         {:ok, id} <- require_param(params, "proposal") do
      case GlobalSoul.withdraw(id, me) do
        {:ok, p} -> {:ok, Map.drop(p, ["body"])}
        {:error, reason} -> {:error, :execution, "withdraw refused: #{format(reason)}"}
      end
    end
  end

  def execute(%{"action" => other}) when is_binary(other),
    do:
      {:error, :schema, "unknown action '#{other}'. Use: read, propose, status, enact, withdraw"}

  def execute(_), do: {:error, :schema, "missing required param 'action'"}

  defp identity(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case Gate.context_for(job_id) do
      %{principal: p} = ctx when is_binary(p) and p != "" ->
        {:ok, ctx}

      _ ->
        {:error, :unattributable,
         "this job carries no actor identity; the global soul cannot be amended anonymously"}
    end
  end

  defp identity(_), do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp require_param(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, :schema, "'#{key}' is required for this action"}
    end
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
