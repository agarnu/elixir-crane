# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ShareOpinion do
  @moduledoc """
  Records discussion-only opinions about governance subjects. It does not cast a vote or
  change any tally. A job uses it to share a view on a council topic, an open pipeline
  decision, or other free-text subject. The acting actor is resolved from the job's context,
  not from the parameters. The tool refuses position or stance parameters, so votes must go
  through the separate position-casting tool.

  - execute/1 requires non-empty string 'subject' and 'body' params and returns a result with
    cast set to false.
  - Rejects any 'position' or 'stance' param with a schema error.
  - Resolves the actor id from the job's metadata in the context buffer, and fails as
    unattributable if it cannot.
  - manifest/0 declares governance as the tool's reach.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance],
      note: "discussion of governance is governance"
    )
  end

  alias Crane.ContextBuffer
  alias Crane.Governance.OpinionServer

  @impl true
  def describe do
    %{
      name: "share_opinion",
      capabilities: ["share-opinion", "governance-discussion"],
      description:
        "Say what you think about a governance subject WITHOUT voting. Give " <>
          "subject ('topic:<id>' for a council topic, 'pipeline:<id>' for an open " <>
          "decision, or free text for anything else) and body (your view, in prose). " <>
          "This records discussion only: it casts no position, changes no tally, and " <>
          "commits you to nothing. To actually vote or take a standing stance, use " <>
          "cast_position instead. Your identity comes from your job context.",
      params: [
        %{
          name: "subject",
          type: "string",
          required: true,
          description: "what you are discussing: 'topic:<id>', 'pipeline:<id>', or free text",
          default: nil
        },
        %{
          name: "body",
          type: "string",
          required: true,
          description: "your opinion, in prose (max 2000 bytes)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with :ok <- refuse_stance_params(params),
         {:ok, actor} <- acting_actor(params),
         {:ok, subject} <- require_string(params["subject"], "subject"),
         {:ok, body} <- require_string(params["body"], "body") do
      case OpinionServer.share(OpinionServer, subject, actor, body) do
        :ok ->
          {:ok,
           %{
             shared: true,
             cast: false,
             actor: actor,
             subject: subject,
             note:
               "Opinion recorded as discussion only. NO position was cast and no tally " <>
                 "changed. Use cast_position if you mean to vote or take a standing stance."
           }}

        {:error, reason} ->
          {:error, "opinion rejected: #{inspect(reason)}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "give 'subject' and 'body'"}

  defp refuse_stance_params(params) do
    case Enum.find(["position", "stance"], &(not is_nil(Map.get(params, &1)))) do
      nil ->
        :ok

      key ->
        {:error, :schema,
         "share_opinion takes no '#{key}' — it records discussion, not votes. " <>
           "Use cast_position to cast a #{key}."}
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable, "cannot resolve the acting actor from this job's context"}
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

  defp require_string(v, _name) when is_binary(v) and v != "", do: {:ok, v}

  defp require_string(_, name),
    do: {:error, :schema, "missing required param '#{name}' (string)"}
end
