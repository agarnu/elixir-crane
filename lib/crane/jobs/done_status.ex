# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.DoneStatus do
  @moduledoc """
  Vocabulary and normalization for the status a job reports when it ends through the done
  tool. It maps free-form status words to the canonical values complete, partial, blocked, or
  unstated, derives the actual outcome from that status, and reads the optional remaining,
  missing and blocked_on params. It also parses plan review verdicts into a normalized map and
  builds the prompt text that describes the done tool, with extra parameter sections for
  reviewers and orchestrators.
  - normalize/1: canonical status from a params map
  - normalize_value/1: canonical status from a single value
  - claims_completion?/1: whether a status asserts completion
  - review_verdict/1: validated review verdict with clipped text fields
  - prompt_entry/1: done tool prompt text, optionally with reviewer or orchestrator params
  """

  @vocabulary ~w(complete partial blocked)
  @unstated "unstated"

  @complete_synonyms ~w(complete completed done success successful finished ok)
  @partial_synonyms ~w(partial partially incomplete in_progress in-progress pending progress)
  @blocked_synonyms ~w(blocked block unable cannot failed failure fail error denied impossible stuck)

  @type status :: String.t()

  @spec vocabulary() :: [status()]
  def vocabulary, do: @vocabulary

  @spec unstated() :: status()
  def unstated, do: @unstated

  @spec normalize(map() | term()) :: status()
  def normalize(params) when is_map(params) do
    raw = Map.get(params, "status") || Map.get(params, :status)
    normalize_value(raw)
  end

  def normalize(_), do: @unstated

  @spec normalize_value(term()) :: status()
  def normalize_value(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: value |> Atom.to_string() |> normalize_value()

  def normalize_value(value) when is_binary(value) do
    word = value |> String.trim() |> String.downcase()

    cond do
      word in @complete_synonyms -> "complete"
      word in @partial_synonyms -> "partial"
      word in @blocked_synonyms -> "blocked"
      true -> @unstated
    end
  end

  def normalize_value(_), do: @unstated

  @spec claims_completion?(status() | nil) :: boolean()
  def claims_completion?("complete"), do: true
  def claims_completion?(@unstated), do: true
  def claims_completion?(nil), do: true
  def claims_completion?(_), do: false

  @spec actual_outcome(status()) :: String.t()
  def actual_outcome("partial"), do: "reported_partial"
  def actual_outcome("blocked"), do: "reported_blocked"
  def actual_outcome(_), do: "success"

  @spec stated(map() | term(), :remaining | :missing | :blocked_on) :: String.t() | nil
  def stated(params, key) when is_map(params) and key in [:remaining, :missing, :blocked_on] do
    case Map.get(params, Atom.to_string(key)) || Map.get(params, key) do
      v when is_binary(v) ->
        case String.trim(v) do
          "" -> nil
          t -> String.slice(t, 0, 2_000)
        end

      _ ->
        nil
    end
  end

  def stated(_, _), do: nil

  @spec orchestrator_note() :: String.t()
  def orchestrator_note do
    "THIS JOB IS ONE SUB-GOAL OF AN ORCHESTRATED PLAN. If you end it \"partial\", put what is NOT done " <>
      "in done's `remaining` param, worded as a task someone else can pick up; if you end it \"blocked\" " <>
      "or \"partial\" because a capability, specialist or role you do not have would be needed, name it " <>
      "in done's `missing` param (a capability name, e.g. \"pdf-table-extraction\"). The orchestrator " <>
      "reads both: a `missing` that another actor declares is reassigned to that actor, one nobody " <>
      "declares is parked on the gap and built; a `remaining` becomes its own sub-goal. If this task is " <>
      "plainly not yours, say so with done(status: \"blocked\", missing: …) at your FIRST step, before " <>
      "calling any tool — that costs one step and loses nothing. " <>
      "BEFORE GIVING UP on a step because a tool, service or transport you use does not answer (a broker " <>
      "unreachable, an endpoint down, a refused grant): that is not a missing capability, and you are not " <>
      "the only route — first find_capability for another actor that can perform that step and delegate it " <>
      "there if one exists; if the step needs a grant you lack, request_mandate (action: open) for it; only " <>
      "then end \"blocked\" or \"partial\" with done's `blocked_on` param stating the CONDITION in one line " <>
      "(what does not answer, or which grant was refused) — the orchestrator parks the sub-goal on that " <>
      "condition, tells the plane that can fix it, and re-tries when it may have changed. Keep `missing` for " <>
      "a capability nobody here has."
  end

  @orchestrator_params "\n  - remaining (string, optional): with status \"partial\" — what is NOT done, as a task " <>
                         "text someone else can take up\n  - missing (string, optional): with status " <>
                         "\"blocked\" or \"partial\" — the capability, specialist or role this needed and " <>
                         "you lack (a capability name)\n  - blocked_on (string, optional): with status " <>
                         "\"blocked\" or \"partial\" — a CONDITION outside your control that stopped the step " <>
                         "(a service or transport that does not answer, an input that is not there, a grant " <>
                         "refused), one line; not a capability"
  @review_verdicts ~w(reassign decompose accept_partial workaround park defer abandon escalate)
  @review_text_fields ~w(actor workaround gap condition why next_worker_instructions)
  @review_field_max 2_000

  @reviewer_params "\n  - verdict (string, required for a plan review): one of " <>
                     Enum.map_join(@review_verdicts, " | ", &"\"#{&1}\"") <>
                     ". reassign = the same node goes to another actor; decompose = the remainder becomes " <>
                     "smaller sub-goals; accept_partial = what was done stands and the node closes; workaround = " <>
                     "take a named near-match, the gap stays open; park = wait for a missing capability to be " <>
                     "built; defer = wait for a named condition outside the plan; abandon = drop the node; " <>
                     "escalate = only a person can decide or supply this" <>
                     "\n  - actor (string): for reassign/workaround — an actor id from ACTORS AVAILABLE, or " <>
                     "\"NEW:<specialty>\" if none fits" <>
                     "\n  - pieces (string): for decompose — the ordered sub-goals, one sentence each, separated by \" | \"" <>
                     "\n  - workaround (string): for workaround — what exactly is done and what it cannot do" <>
                     "\n  - gap (string): the capability still missing after this decision, if any" <>
                     "\n  - condition (string): for defer — what is being waited on" <>
                     "\n  - why (string, required for a plan review): at most 120 words, the facts that decide this" <>
                     "\n  - next_worker_instructions (string): at most 80 words, what the next worker must do"

  @spec review_verdicts() :: [String.t()]
  def review_verdicts, do: @review_verdicts

  @spec review_verdict(map() | term()) :: map() | nil
  def review_verdict(params) when is_map(params) do
    verdict = params |> read("verdict") |> normalize_verdict()

    if verdict in @review_verdicts do
      fields =
        Map.new(@review_text_fields, fn f ->
          {String.to_atom(f), params |> read(f) |> clip()}
        end)

      pieces =
        case params |> read("pieces") do
          v when is_binary(v) ->
            v
            |> String.split("|")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.map(&String.slice(&1, 0, @review_field_max))

          v when is_list(v) ->
            v |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

          _ ->
            []
        end

      fields |> Map.put(:verdict, verdict) |> Map.put(:pieces, pieces)
    else
      nil
    end
  end

  def review_verdict(_), do: nil

  defp read(params, key), do: Map.get(params, key) || Map.get(params, String.to_atom(key))

  defp normalize_verdict(v) when is_binary(v),
    do: v |> String.trim() |> String.downcase() |> String.replace(~r/[\s-]+/, "_")

  defp normalize_verdict(v) when is_atom(v) and not is_nil(v),
    do: normalize_verdict(Atom.to_string(v))

  defp normalize_verdict(_), do: nil

  defp clip(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> String.slice(t, 0, @review_field_max)
    end
  end

  defp clip(_), do: nil

  @spec prompt_entry(keyword()) :: String.t()
  def prompt_entry(opts) when is_list(opts) do
    cond do
      Keyword.get(opts, :reviewer, false) -> prompt_entry() <> @reviewer_params
      Keyword.get(opts, :orchestrator, false) -> prompt_entry() <> @orchestrator_params
      true -> prompt_entry()
    end
  end

  @spec prompt_entry() :: String.t()
  def prompt_entry do
    "### done\n" <>
      "End the job and report how it ended. Call it as soon as you have the answer, or as soon as " <>
      "you know you cannot get it. The result is what the requester receives.\n" <>
      "Params:\n" <>
      "  - status (string, required): one of \"complete\" | \"partial\" | \"blocked\". " <>
      "\"complete\" only when the goal is met — the deliverable exists and, if it had to be sent, was sent. " <>
      "\"partial\" when some of it is done and the result says what is not (a submitted-but-pending job is partial, not complete). " <>
      "\"blocked\" when you could not do it — say why in the result.\n" <>
      "  - result (string, required): the final answer, or what was and was not done and why"
  end
end
