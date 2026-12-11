# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CodeReview do
  @moduledoc """
  Tool module that lets a job record its verdict on a filed code proposal, either a pass or a
  dissent. The reviewer identity comes from the calling job's actor metadata, and a call
  without an attributable actor is refused. Recording is delegated to the governance proposal
  module, and the tool returns a trimmed summary of the proposal. The manifest and description
  state that a dissent holds the proposal and that an author cannot review their own proposal.
  - manifest/0 declares the tool's reach and key.
  - describe/0 gives the tool name, capabilities, and parameters.
  - execute/1 validates proposal_id and verdict, then records the review.
  - reviewer/1 resolves the calling job's actor id from context buffer metadata.
  """
  @behaviour Crane.Tool

  alias Crane.ContextBuffer
  alias Crane.Governance.CodeProposal

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:code_review, :eventlog_append],
      key: ["proposal_id"],
      note: "writes a review record on a proposal; a dissent holds it; never by the author"
    )
  end

  @impl true
  def describe do
    %{
      name: "code_review",
      capabilities: ["code-review", "self-modification-review"],
      description:
        "Record your verdict on a filed code proposal (cp-…): 'pass' or 'dissent'. Rebuild it first with code_build " <>
          "(proposal_id) and pass that build_id. A dissent must say which line and why (≥20 chars) and holds the " <>
          "proposal. You cannot review your own proposal.",
      params: [
        %{name: "proposal_id", type: "string", required: true, description: "cp-…", default: nil},
        %{
          name: "verdict",
          type: "string",
          required: true,
          description: "pass | dissent",
          default: nil
        },
        %{
          name: "build_id",
          type: "string",
          required: false,
          description: "cb-… — your rebuild of the proposal",
          default: nil
        },
        %{
          name: "notes",
          type: "string",
          required: false,
          description: "what you checked; for a dissent, the line and the reason",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"proposal_id" => id, "verdict" => verdict} = params)
      when is_binary(id) and is_binary(verdict) do
    case reviewer(params) do
      nil ->
        {:error, :schema, "code_review denied: this job carries no attributable actor identity"}

      who ->
        case CodeProposal.review(id, who, verdict,
               build_id: params["build_id"],
               notes: params["notes"]
             ) do
          {:ok, p} ->
            {:ok,
             CodeProposal.summary(p) |> Map.take(["id", "status", "class", "reviews", "evidence"])}

          {:error, reason} ->
            {:error, :schema, "code_review refused: #{inspect(reason)}"}
        end
    end
  end

  def execute(_),
    do: {:error, :schema, "'proposal_id' and 'verdict' (pass | dissent) are required"}

  defp reviewer(params) do
    with job when is_binary(job) <- Map.get(params, "__job_id__"),
         %{actor_id: a} when is_binary(a) <- ContextBuffer.get_job_meta(job) do
      a
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end
end
