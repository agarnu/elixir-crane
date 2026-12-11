# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Ask do
  @moduledoc """
  Tool that lets a reasoning job ask a clarifying question instead of guessing. It checks that
  the question text is non-empty, passes it to the clarification router along with the job id
  and an optional needed_for capability, and returns the router's outcome. The outcome reports
  whether the question was resolved, the answer and its source, whether it was escalated to
  the sender, and the lookups tried, plus guidance on the next step. The manifest declares
  that the tool may append to the event log and delegate to other tools.
  - execute/1 takes a required question string and an optional needed_for string
  - An empty question returns a schema error
  - The manifest note gives the routing order: conversation context, then a specialist via
    delegate, then the sender
  """
  @behaviour Crane.Tool

  alias Crane.ClarificationRouter

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append, :delegation],
      note:
        "routes a question: context, then a specialist via delegate (its own gates), then the sender"
    )
  end

  @impl true
  def describe do
    %{
      name: "ask",
      capabilities: ["clarification", "missing-information", "question-routing"],
      description:
        "Missing a fact or a choice? Ask here before guessing or refusing: answered from the conversation, " <>
          "records or a specialist, else put to the sender for you (then end partial).",
      params: [
        %{
          name: "question",
          type: "string",
          required: true,
          description: "what you need to know",
          default: nil
        },
        %{
          name: "needed_for",
          type: "string",
          required: false,
          description: "capability it unblocks",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"question" => question} = params) when is_binary(question) do
    q = String.trim(question)

    if q == "" do
      {:error, :schema, "question must not be empty"}
    else
      job_id = Map.get(params, "__job_id__") || "ask-#{System.unique_integer([:positive])}"
      needed_for = Map.get(params, "needed_for")

      outcome =
        ClarificationRouter.resolve(
          job_id,
          q,
          if(is_binary(needed_for), do: String.trim(needed_for), else: nil)
        )

      {:ok,
       %{
         resolved: outcome.resolved,
         answer: outcome.answer,
         source: outcome.source,
         escalated: outcome.escalated,
         question: q,
         tried: outcome.tried,
         next:
           cond do
             outcome.resolved ->
               "Use the answer and continue. Do not ask the sender this."

             outcome.escalated ->
               "The system checked and does not know; the question has been put to the sender and will be " <>
                 "carried in your reply. Do what does not depend on the answer, then call done with status " <>
                 "\"partial\" saying what waits on it. Do not guess the answer and do not call ask again for it."

             true ->
               "Not resolved and not escalated (this is a lookup sub-job): answer what you can and call done " <>
                 "with status \"blocked\" saying what you could not find."
           end
       }}
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'question' (string)"}
end
