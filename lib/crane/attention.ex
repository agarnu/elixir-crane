# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Attention do
  @moduledoc """
  Tells a person that something is waiting on them.

  Two calls, both taking a map:

    * `blocked/1` — work cannot go on until a person decides (a petition, a
      vote seated on them, a revocation to acknowledge).
    * `needs_clarification/1` — work went on, but a person should look (a
      passed change that lapsed, a finding to confirm).

  Attributes: `:question` (required, the text the person reads),
  `:default_action` (optional, what happens or is recommended if they do
  nothing), `:context` (optional map; `:initiative_id`, `:job_id` and
  `:pipeline_id` in it are surfaced), and `:to` (optional principal id; by
  default `Crane.Principals.responsible/0`).

  Each call appends one event to the `attention` stream of the event log and
  pushes exactly one message to that principal's `Crane.Channels.Outbox`.
  Nothing is batched or delayed. A failure is logged and returned, never
  raised.
  """

  require Logger

  alias Crane.Channels.Outbox
  alias Crane.Principals

  @stream "attention"

  @doc "Surfaces a decision that blocks work; returns `:ok` or `{:error, reason}`."
  @spec blocked(map()) :: :ok | {:error, term()}
  def blocked(attrs) when is_map(attrs), do: surface(:blocked, attrs)

  @doc "Surfaces something a person should look at; returns `:ok` or `{:error, reason}`."
  @spec needs_clarification(map()) :: :ok | {:error, term()}
  def needs_clarification(attrs) when is_map(attrs), do: surface(:needs_clarification, attrs)

  @doc "How the seated principal decides pipeline `id` over HTTP, as one sentence."
  @spec decide_hint(String.t(), String.t()) :: String.t()
  def decide_hint(id, "operator") do
    "Decide as operator: POST /operator/decisions {\"ref\": \"#{id}\", \"stance\": \"assent\"|\"dissent\", " <>
      "\"reason\": \"...\"} with the operator token (or `crane decide #{id} assent|dissent`)."
  end

  def decide_hint(id, "engineer") do
    "Decide as engineer: POST /governance/pipelines/#{id}/position {\"stance\": \"assent\"|\"dissent\"} " <>
      "with the engineer token (the position is cast as the token's identity, never a body-supplied one)."
  end

  def decide_hint(id, arbiter), do: "Pipeline #{id} waits on #{arbiter}'s position."

  @doc "The event-log stream attention events are written to."
  @spec stream() :: String.t()
  def stream, do: @stream

  defp surface(kind, attrs) do
    to = recipient(attrs[:to])
    question = to_string(Map.fetch!(attrs, :question))
    context = context_map(attrs[:context])
    initiative_id = context["initiative_id"]
    job_id = context["job_id"]

    record(kind, %{
      "to" => to,
      "question" => Crane.Channels.Outbox.clip(question, 400),
      "initiative_id" => initiative_id,
      "job_id" => job_id,
      "pipeline_id" => context["pipeline_id"]
    })

    case Outbox.push(to, %{
           text: format(kind, question, attrs[:default_action], initiative_id, job_id),
           source: "attention",
           kind: to_string(kind),
           initiative_id: initiative_id,
           context: context
         }) do
      :ok ->
        :ok

      {:error, reason} = err ->
        Logger.error("[attention] #{kind} for #{to} not queued: #{inspect(reason)}")
        err
    end
  rescue
    e ->
      Logger.error("[attention] #{kind} failed: #{Exception.message(e)}")
      {:error, {:exception, Exception.message(e)}}
  end

  defp recipient(to) when is_binary(to) do
    if to in Principals.all(), do: to, else: Principals.responsible()
  end

  defp recipient(_), do: Principals.responsible()

  defp context_map(%{} = c),
    do: c |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Crane.JsonSafe.sanitize()

  defp context_map(_), do: %{}

  defp record(kind, payload) do
    Crane.EventLog.append(@stream, to_string(kind), payload)
  rescue
    e -> Logger.warning("[attention] event not recorded: #{Exception.message(e)}")
  catch
    :exit, reason -> Logger.warning("[attention] event not recorded: #{inspect(reason)}")
  end

  defp format(kind, question, default_action, initiative_id, job_id) do
    head = if kind == :blocked, do: "BLOCKED", else: "NEEDS CLARIFICATION"
    initiative = if initiative_id, do: " (initiative: #{initiative_id})", else: ""
    job = if job_id, do: " [job: #{job_id}]", else: ""

    recommended =
      if is_binary(default_action) and default_action != "",
        do: "\n(Recommended: #{default_action})",
        else: ""

    "#{head}#{initiative}#{job}: #{question}#{recommended}"
  end
end
