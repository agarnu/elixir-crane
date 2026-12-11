# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Decision do
  @moduledoc """
  Holds the data model for a governance decision, a proposal that collects votes from actors
  and ends as decided, escalated, rejected, or enacted. It defines the decision types,
  statuses, and per-type quorum rules. It owns vote recording, the checks that decide approval
  or rejection from the tally, escalation to a human for the human-only rule, and the move to
  enacted. It also converts decisions to and from the string-keyed event payload map.
  - propose/4 builds a new decision with a default quorum and quorum rule for its type.
  - record_vote/3 adds one vote, rejects a repeat voter, and decides the outcome once quorum
    is met or rejection is reached.
  - escalate/2 marks a decision as escalated with a reason.
  - mark_enacted/1 moves an approved, decided decision to enacted.
  - to_event_payload/1 and from_event_payload/1 convert between the struct and the event
    payload.
  """

  alias Crane.Governance.VoteTally

  @type decision_type ::
          :skill_merge
          | :skill_demote
          | :initiative_approve
          | :initiative_abandon
          | :resource_realloc
          | :actor_promote
          | :actor_demote
          | :actor_capability_change
          | :escalate_human
          | :phase_reopen

  @type status :: :proposed | :voting | :decided | :enacted | :rejected | :escalated

  @type t :: %__MODULE__{
          id: String.t(),
          type: decision_type(),
          status: status(),
          subject: map(),
          proposed_by: String.t(),
          proposed_at: DateTime.t(),
          votes: %{String.t() => :approve | :reject | :abstain},
          quorum_required: non_neg_integer(),
          quorum_rule: :simple_majority | :supermajority | :unanimous | :human_only,
          decided_at: DateTime.t() | nil,
          enacted_at: DateTime.t() | nil,
          outcome: :approved | :rejected | :escalated | nil,
          escalation_reason: String.t() | nil,
          metadata: map()
        }

  defstruct [
    :id,
    :type,
    status: :proposed,
    subject: %{},
    proposed_by: nil,
    proposed_at: nil,
    votes: %{},
    quorum_required: 1,
    quorum_rule: :simple_majority,
    decided_at: nil,
    enacted_at: nil,
    outcome: nil,
    escalation_reason: nil,
    metadata: %{}
  ]

  @spec propose(decision_type(), map(), String.t(), keyword()) :: t()
  def propose(type, subject, proposed_by, opts \\ []) do
    id = opts[:id] || generate_id(type)
    quorum_rule = quorum_rule_for(type)

    %__MODULE__{
      id: id,
      type: type,
      status: :proposed,
      subject: subject,
      proposed_by: proposed_by,
      proposed_at: DateTime.utc_now(),
      quorum_required: opts[:quorum_required] || default_quorum(type),
      quorum_rule: quorum_rule,
      metadata: opts[:metadata] || %{}
    }
  end

  @spec record_vote(t(), String.t(), :approve | :reject | :abstain) ::
          {:ok, t()} | {:error, :already_decided} | {:error, :already_voted}
  def record_vote(%__MODULE__{status: status}, _voter, _vote)
      when status in [:decided, :enacted, :rejected, :escalated] do
    {:error, :already_decided}
  end

  def record_vote(%__MODULE__{votes: votes} = decision, voter_id, vote)
      when vote in [:approve, :reject, :abstain] do
    if Map.has_key?(votes, voter_id) do
      {:error, :already_voted}
    else
      updated = %{decision | votes: Map.put(votes, voter_id, vote), status: :voting}
      {:ok, maybe_decide(updated)}
    end
  end

  @spec escalate(t(), String.t()) :: t()
  def escalate(%__MODULE__{} = decision, reason) do
    %{
      decision
      | status: :escalated,
        outcome: :escalated,
        escalation_reason: reason,
        decided_at: DateTime.utc_now()
    }
  end

  @spec mark_enacted(t()) :: {:ok, t()} | {:error, :not_decided}
  def mark_enacted(%__MODULE__{status: :decided, outcome: :approved} = decision) do
    {:ok, %{decision | status: :enacted, enacted_at: DateTime.utc_now()}}
  end

  def mark_enacted(_), do: {:error, :not_decided}

  @spec quorum_met?(t()) :: boolean()
  def quorum_met?(%__MODULE__{votes: votes, quorum_required: required, quorum_rule: rule}) do
    tally = VoteTally.from_votes(Map.values(votes), :approve, :reject, :abstain)

    case rule do
      :human_only -> false
      rule -> VoteTally.met?(rule, tally, required)
    end
  end

  @spec should_reject?(t()) :: boolean()
  def should_reject?(%__MODULE__{votes: votes, quorum_required: required}) do
    reject_count = votes |> Map.values() |> Enum.count(&(&1 == :reject))
    reject_count >= required
  end

  @spec to_event_payload(t()) :: map()
  def to_event_payload(%__MODULE__{} = d) do
    %{
      "id" => d.id,
      "type" => Atom.to_string(d.type),
      "status" => Atom.to_string(d.status),
      "subject" => stringify_keys(d.subject),
      "proposed_by" => d.proposed_by,
      "proposed_at" => d.proposed_at && DateTime.to_iso8601(d.proposed_at),
      "votes" => serialize_votes(d.votes),
      "quorum_required" => d.quorum_required,
      "quorum_rule" => Atom.to_string(d.quorum_rule),
      "decided_at" => d.decided_at && DateTime.to_iso8601(d.decided_at),
      "enacted_at" => d.enacted_at && DateTime.to_iso8601(d.enacted_at),
      "outcome" => d.outcome && Atom.to_string(d.outcome),
      "escalation_reason" => d.escalation_reason,
      "metadata" => d.metadata
    }
  end

  @spec from_event_payload(map()) :: t()
  def from_event_payload(payload) when is_map(payload) do
    %__MODULE__{
      id: payload["id"],
      type: safe_to_atom(payload["type"]),
      status: safe_to_atom(payload["status"]),
      subject: payload["subject"] || %{},
      proposed_by: payload["proposed_by"],
      proposed_at: parse_dt(payload["proposed_at"]),
      votes: deserialize_votes(payload["votes"] || %{}),
      quorum_required: payload["quorum_required"] || 1,
      quorum_rule: safe_to_atom(payload["quorum_rule"] || "simple_majority"),
      decided_at: parse_dt(payload["decided_at"]),
      enacted_at: parse_dt(payload["enacted_at"]),
      outcome: safe_to_atom(payload["outcome"]),
      escalation_reason: payload["escalation_reason"],
      metadata: payload["metadata"] || %{}
    }
  end

  defp maybe_decide(%__MODULE__{} = decision) do
    cond do
      quorum_met?(decision) ->
        %{decision | status: :decided, outcome: :approved, decided_at: DateTime.utc_now()}

      should_reject?(decision) ->
        %{decision | status: :decided, outcome: :rejected, decided_at: DateTime.utc_now()}

      decision.quorum_rule == :human_only ->
        escalate(decision, "human_only quorum rule — requires Operator's decision")

      true ->
        decision
    end
  end

  defp quorum_rule_for(:escalate_human), do: :human_only
  defp quorum_rule_for(:initiative_abandon), do: :supermajority
  defp quorum_rule_for(:phase_reopen), do: :supermajority
  defp quorum_rule_for(:resource_realloc), do: :simple_majority
  defp quorum_rule_for(:actor_capability_change), do: :simple_majority
  defp quorum_rule_for(_), do: :simple_majority
  defp default_quorum(:skill_merge), do: 3
  defp default_quorum(:skill_demote), do: 3
  defp default_quorum(:initiative_approve), do: 1
  defp default_quorum(:initiative_abandon), do: 3
  defp default_quorum(:resource_realloc), do: 3
  defp default_quorum(:actor_promote), do: 3
  defp default_quorum(:actor_demote), do: 3
  defp default_quorum(:actor_capability_change), do: 3
  defp default_quorum(:escalate_human), do: 1
  defp default_quorum(:phase_reopen), do: 3
  defp default_quorum(_), do: 1

  defp generate_id(type) do
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "gov-#{type}-#{suffix}"
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp stringify_keys(other), do: other

  defp serialize_votes(votes) do
    Map.new(votes, fn {k, v} -> {k, Atom.to_string(v)} end)
  end

  defp deserialize_votes(votes) do
    Map.new(votes, fn {k, v} -> {k, safe_to_atom(v)} end)
  end

  defp safe_to_atom(nil), do: nil
  defp safe_to_atom(v) when is_atom(v), do: v

  defp safe_to_atom(v) when is_binary(v) do
    String.to_existing_atom(v)
  rescue
    ArgumentError -> String.to_atom(v)
  end

  defp parse_dt(nil), do: nil
  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end
