# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.GapDetector do
  @moduledoc """
  Detects gaps in actor behavior and routes them into follow-up work. Each detected gap is
  appended to the improvement gap stream. Escalated gaps are appended to the escalation stream
  and, when the governance ledger is running, proposed there for human review. The module also
  classifies the severity of proposed frontmatter changes using the permission table, flags
  phrases that signal skipped verification or early research closure, and submits actor
  patches through the patch skill (fork, patch, propose_merge), logging each proposal to the
  patch stream.
  - detect/1 appends a gap_detected event and returns the GapEvent.
  - classify_severity/1 returns :low or :high, ignoring the section, content, and body keys.
  - detect_research_rationalization/1 returns the first matching phrase, or nil.
  - propose_patch/4 creates a gap-fix branch and runs the fork, patch, and propose_merge
    actions as the submitter.
  - escalate/2 appends a gap_escalated event and attempts an escalate_human governance
    proposal.
  """

  alias Crane.Improvement.GapEvent
  alias Crane.EventLog

  require Logger

  @gap_stream "improvement:gaps"
  @escalation_stream "improvement:escalation"
  @patch_stream "improvement:patches"

  @spec detect(map()) :: GapEvent.t()
  def detect(attrs) when is_map(attrs) do
    event = GapEvent.new(attrs)

    EventLog.append(
      @gap_stream,
      "gap_detected",
      GapEvent.to_payload(event)
    )

    Logger.info(
      "[gap_detector] gap detected: #{event.gap_type} in #{event.actor_id} " <>
        "(severity: #{event.severity}, by: #{event.detecting_actor}" <>
        if(event.kind, do: ", kind: #{event.kind})", else: ")")
    )

    event
  end

  @non_frontmatter_keys ~w(section content body)

  @spec classify_severity(map()) :: :low | :high
  def classify_severity(proposed_change) when is_map(proposed_change) do
    proposed_change
    |> Map.drop(@non_frontmatter_keys)
    |> Map.drop(Enum.map(@non_frontmatter_keys, &String.to_atom/1))
    |> Crane.Governance.PermissionTable.classify_severity()
  end

  @rationalization_phrases [
    "close enough",
    "testing would be overkill",
    "probably fine",
    "good enough for now",
    "not worth the effort to verify",
    "no need to test this",
    "edge case is unlikely",
    "we can fix this later",
    "should be fine without checking",
    "skip verification"
  ]
  @research_closure_phrases [
    "no further investigation needed",
    "no need to dig deeper",
    "seems reasonable to conclude",
    "safe to assume",
    "this settles the question",
    "sufficiently confirmed",
    "unlikely to change the conclusion",
    "not worth pursuing further"
  ]

  @research_rationalization_phrases @rationalization_phrases ++ @research_closure_phrases

  @spec detect_research_rationalization(String.t() | nil) :: String.t() | nil
  def detect_research_rationalization(text) when is_binary(text) do
    normalized = String.downcase(text)

    Enum.find(@research_rationalization_phrases, fn phrase ->
      String.contains?(normalized, phrase)
    end)
  end

  def detect_research_rationalization(_), do: nil

  @spec propose_patch(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def propose_patch(actor_id, section, new_content, submitter) do
    branch = "gap-fix-#{:crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)}"

    with {:ok, _fork} <- call_patch_skill("fork", actor_id, branch, submitter),
         {:ok, _patch} <-
           call_patch_skill("patch", actor_id, branch, submitter,
             section: section,
             content: new_content
           ),
         {:ok, result} <- call_patch_skill("propose_merge", actor_id, branch, submitter) do
      EventLog.append(@patch_stream, "patch_proposed", %{
        actor_id: actor_id,
        branch: branch,
        section: section,
        submitter: submitter,
        merge_result: result[:action] || "proposed"
      })

      Logger.info("[gap_detector] patch proposed: #{actor_id}:#{branch} (section: #{section})")

      {:ok, %{actor_id: actor_id, branch: branch, section: section, result: result}}
    else
      {:error, reason} ->
        Logger.warning("[gap_detector] patch proposal failed for #{actor_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @spec escalate(GapEvent.t(), String.t()) :: GapEvent.t()
  def escalate(%GapEvent{} = event, reason \\ "auto-escalated by gap detector") do
    EventLog.append(@escalation_stream, "gap_escalated", %{
      actor_id: event.actor_id,
      gap_type: Atom.to_string(event.gap_type),
      severity: Atom.to_string(event.severity),
      evidence: event.evidence,
      escalation_reason: reason
    })

    try_governance_proposal(event, reason)

    Logger.info("[gap_detector] escalated gap: #{event.actor_id} (#{event.gap_type}) — #{reason}")

    event
  end

  defp call_patch_skill(action, actor_id, branch, submitter, opts \\ []) do
    params = %{"action" => action, "actor_id" => actor_id, "branch" => branch}

    params =
      if opts[:section],
        do: Map.merge(params, %{"section" => opts[:section], "content" => opts[:content]}),
        else: params

    case Crane.Tools.PatchSkill.execute_as(submitter, params) do
      {:ok, result} -> {:ok, result}
      {:error, _kind, msg} -> {:error, msg}
    end
  end

  defp try_governance_proposal(%GapEvent{} = event, reason) do
    if Code.ensure_loaded?(Crane.Governance.Ledger) and
         Process.whereis(Crane.Governance.Ledger) != nil do
      try do
        Crane.Governance.Ledger.propose(
          :escalate_human,
          %{
            actor_id: event.actor_id,
            gap_type: Atom.to_string(event.gap_type),
            evidence: event.evidence,
            section: event.section
          },
          event.detecting_actor,
          metadata: %{escalation_reason: reason}
        )
      rescue
        _ -> :ok
      end
    end
  end
end
