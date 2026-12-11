# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DeclareTopic do
  @moduledoc """
  Tool that lets an actor declare a new council topic, a question that actors can take
  standing stances on. It validates the topic id, question, stances, scope_kind and ordinal
  flag, then sends a create-only declaration to the council server with the per-actor topic
  cap enforced. The acting identity comes from the job's context rather than from request
  parameters, and any self-reported actor is ignored. Replies may include a warning listing
  existing topics with token overlap to the new question, so callers can prefer casting on an
  existing topic.
  - manifest/0: declares the governance and governance_read reach this tool needs
  - describe/0: returns the tool name, capabilities and parameter schema
  - execute/1: declares the topic and returns the result, with any similar-topic warning or
    error
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance, :governance_read])
  end

  alias Crane.ContextBuffer
  alias Crane.Governance.CouncilServer

  @impl true
  def describe do
    %{
      name: "declare_topic",
      capabilities: ["declare-topic", "topic-proposal"],
      description:
        "Declare a new council topic for actors to take standing stances on. " <>
          "Give a topic id (new — you cannot redeclare an existing topic), the " <>
          "question, the list of allowed stances, and a scope_kind: 'global' " <>
          "(one system-wide stance per actor), 'plane' (one stance per plane, " <>
          "cast with scope 'plane:<id>'), or 'group' (one stance per group, " <>
          "cast with scope 'group:<id>'). Nobody is required to take a stance; " <>
          "topics are perception, not verdicts. The reply may include a warning " <>
          "listing lexically similar existing topics — check governance_board " <>
          "first and prefer casting on an existing topic over declaring a near-" <>
          "duplicate. Your identity is taken from your job context.",
      params: [
        %{
          name: "topic",
          type: "string",
          required: true,
          description: "new topic id (short, kebab-case)",
          default: nil
        },
        %{
          name: "question",
          type: "string",
          required: true,
          description: "the question this topic asks",
          default: nil
        },
        %{
          name: "stances",
          type: "array",
          required: true,
          description: "allowed stances (non-empty list of unique short strings)",
          default: nil
        },
        %{
          name: "scope_kind",
          type: "string",
          required: false,
          description: "'global' (default), 'plane' or 'group'",
          default: "global"
        },
        %{
          name: "ordinal",
          type: "boolean",
          required: false,
          description: "true if the stances form an ordered scale (enables median in tallies)",
          default: false
        }
      ]
    }
  end

  @impl true
  def execute(%{"topic" => topic_id, "question" => question, "stances" => stances} = params)
      when is_binary(topic_id) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, scope_kind} <- parse_scope_kind(params["scope_kind"]) do
      attrs = %{
        question: question,
        stances: stances,
        scope_kind: scope_kind,
        ordinal: params["ordinal"] == true,
        declared_by: actor,
        meta: %{"declared_via" => "tool"},
        create_only: true,
        enforce_actor_cap: true
      }

      similar = similar(question)

      case CouncilServer.declare_topic(CouncilServer, topic_id, attrs) do
        :ok ->
          result = %{
            declared: true,
            topic: topic_id,
            question: question,
            stances: stances,
            scope_kind: to_string(scope_kind),
            declared_by: actor
          }

          result =
            case similar do
              [] ->
                result

              sim ->
                Map.put(result, :warning, %{
                  reason:
                    "lexically similar topics already exist (token overlap, not a " <>
                      "semantic judgment) — if one already asks your question, " <>
                      "prefer casting there and consider proposing a merge",
                  similar: sim
                })
            end

          {:ok, flag_ignored_actor(result, params)}

        {:error, {:topic_exists, id}} ->
          {:error,
           "topic '#{id}' already exists — declaration is create-only; " <>
             "cast a stance on it instead" <> similar_suffix(similar)}

        {:error, {:actor_topic_cap, cap}} ->
          {:error,
           "you already hold #{cap} active declared topics (the cap) — " <>
             "this refusal protects the shared field; propose merging or " <>
             "retiring your existing topics first" <> similar_suffix(similar)}

        {:error, reason} ->
          {:error, "council rejected the declaration: #{inspect(reason)}"}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "requires 'topic' (string), 'question' (string), 'stances' (array)"}

  defp parse_scope_kind(nil), do: {:ok, :global}
  defp parse_scope_kind(""), do: {:ok, :global}
  defp parse_scope_kind("global"), do: {:ok, :global}
  defp parse_scope_kind("plane"), do: {:ok, :plane}
  defp parse_scope_kind("group"), do: {:ok, :group}

  defp parse_scope_kind(other),
    do:
      {:error, :schema,
       "'scope_kind' must be 'global', 'plane' or 'group', got: #{inspect(other)}"}

  defp similar(question) do
    for {id, score} <- CouncilServer.similar_topics(CouncilServer, question),
        do: %{topic: id, similarity: Float.round(score * 1.0, 3)}
  rescue
    e ->
      Crane.FailSoft.record("declare_topic.similar", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("declare_topic.similar", {:exit, reason})
      []
  end

  defp similar_suffix([]), do: ""

  defp similar_suffix(sim) do
    ids = Enum.map_join(sim, ", ", & &1.topic)
    " (similar existing topics: #{ids})"
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "topic declaration requires attributable identity"}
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
