# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Pipeline do
  @moduledoc """
  Holds the state of one governance proposal and the rules that move it between states. A
  proposal is opened with a threshold (a stimulus law, a quorum rule, or a custom function),
  and scoped members acknowledge it, take positions of assent, dissent, or abstain, and may
  hold a dissent or name an alternative. Positions are tallied against the threshold,
  abstaining members can be given a second round, and passed proposals can be withdrawn,
  lapsed, overridden, or enacted. Each change returns the events it produced, and the struct
  can be rebuilt from persisted form or from its event list.
  - propose/4 creates a proposal from a kind, subject, proposer, and options.
  - position/4 records a member's stance, with optional alternative, defense, and hold.
  - open_second_round/4 opens a round for members who have abstained.
  - check/1 reports the current outcome; enact/1 applies a passed outcome once.
  - from_events/1 rebuilds a proposal from its recorded events.
  """

  alias Crane.Governance.StimulusLaw
  alias Crane.Governance.VoteTally
  require Logger

  @stances [:assent, :dissent, :abstain]

  @type stance :: :assent | :dissent | :abstain
  @type threshold ::
          {:stimulus, map()}
          | {:quorum,
             %{
               required(:rule) =>
                 :simple_majority | :majority | :supermajority | :unanimous | :signatories,
               required(:required) => pos_integer(),
               optional(:min_assent) => pos_integer()
             }}
          | {:fun, (map() -> :pending | {:passed, term()} | :rejected)}

  @type event :: {String.t(), map()}

  @type t :: %__MODULE__{}

  defstruct [
    :id,
    :kind,
    :subject,
    :proposed_by,
    :proposed_at,
    :scope,
    :threshold,
    :stimulus,
    alternatives: [],
    hold_veto: true,
    status: :open,
    outcome: nil,
    resolved_by: nil,
    enacted_at: nil,
    acks: %{},
    positions: [],
    events: [],
    second_round: nil
  ]

  @spec propose(atom(), term(), term(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def propose(kind, subject, proposed_by, opts \\ []) do
    case validate_threshold(Keyword.fetch(opts, :threshold)) do
      {:ok, threshold} ->
        scope = normalize_scope(Keyword.get(opts, :scope))

        p = %__MODULE__{
          id: Keyword.get(opts, :id, generate_id(kind)),
          kind: kind,
          subject: subject,
          proposed_by: proposed_by,
          proposed_at: now(),
          scope: scope,
          threshold: threshold,
          stimulus: init_stimulus(threshold),
          alternatives: Keyword.get(opts, :alternatives, []),
          hold_veto: Keyword.get(opts, :hold_veto, true)
        }

        record(p, "pipeline_proposed", %{
          id: p.id,
          kind: kind,
          subject: subject,
          proposed_by: proposed_by,
          scope: scope.descriptor,
          threshold: describe_threshold(threshold),
          alternatives: p.alternatives
        })

      {:error, _} = err ->
        err
    end
  end

  @spec acknowledge(t(), term()) :: {:ok, t(), [event()]} | {:error, :closed | :not_in_scope}
  def acknowledge(%__MODULE__{status: status}, _actor) when status != :open, do: {:error, :closed}

  def acknowledge(%__MODULE__{} = p, actor) do
    cond do
      not member?(p, actor) ->
        {:error, :not_in_scope}

      Map.has_key?(p.acks, actor) ->
        {:ok, p, []}

      true ->
        p = %{p | acks: Map.put(p.acks, actor, now())}
        record(p, "proposal_acknowledged", %{id: p.id, actor: actor})
    end
  end

  @spec position(t(), term(), stance(), keyword()) ::
          {:ok, t(), [event()]}
          | {:error,
             :closed
             | :not_in_scope
             | :invalid_stance
             | :unknown_alternative
             | :hold_requires_dissent
             | :abstention_not_allowed}
  def position(p, actor, stance, opts \\ [])

  def position(%__MODULE__{status: status}, _actor, _stance, _opts) when status != :open,
    do: {:error, :closed}

  def position(%__MODULE__{}, _actor, stance, _opts) when stance not in @stances,
    do: {:error, :invalid_stance}

  def position(%__MODULE__{} = p, actor, stance, opts) do
    alternative = Keyword.get(opts, :alternative)
    hold = Keyword.get(opts, :hold, false)

    cond do
      not member?(p, actor) ->
        {:error, :not_in_scope}

      stance == :abstain and second_round_member?(p, actor) ->
        {:error, :abstention_not_allowed}

      hold and stance != :dissent ->
        {:error, :hold_requires_dissent}

      alternative != nil and p.alternatives != [] and alternative not in p.alternatives ->
        {:error, :unknown_alternative}

      true ->
        prev = effective_position(p, actor)

        rec = %{
          position_id: "pos-#{System.unique_integer([:positive])}",
          actor: actor,
          stance: stance,
          alternative: alternative,
          defense: Keyword.get(opts, :defense),
          hold: hold,
          evidence: Keyword.get(opts, :evidence),
          supersedes: prev && prev.position_id,
          at: now()
        }

        p = %{p | positions: [rec | p.positions]}
        p = update_stimulus(p, rec)

        {:ok, p, events} =
          record(p, "position_recorded", %{
            id: p.id,
            position_id: rec.position_id,
            actor: actor,
            stance: stance,
            alternative: alternative,
            hold: hold,
            defense: rec.defense,
            supersedes: rec.supersedes
          })

        maybe_resolve(p, events)
    end
  end

  @spec open_second_round(t(), [term()], term(), keyword()) ::
          {:ok, t(), [event()]}
          | {:error, :closed | :second_round_already_held | :no_members | :not_abstaining}
  def open_second_round(p, members, by, opts \\ [])

  def open_second_round(%__MODULE__{status: status}, _members, _by, _opts) when status != :open,
    do: {:error, :closed}

  def open_second_round(%__MODULE__{second_round: %{}}, _members, _by, _opts),
    do: {:error, :second_round_already_held}

  def open_second_round(%__MODULE__{} = p, members, by, opts) when is_list(members) do
    members = Enum.uniq(members)

    cond do
      members == [] ->
        {:error, :no_members}

      not Enum.all?(members, &match?(%{stance: :abstain}, effective_position(p, &1))) ->
        {:error, :not_abstaining}

      true ->
        until = Keyword.get(opts, :until)
        round = %{members: members, opened_at: now(), by: by, until: until}
        p = %{p | second_round: round, acks: Map.drop(p.acks, members)}
        record(p, "second_round_opened", %{id: p.id, members: members, by: by, until: until})
    end
  end

  @spec second_round_member?(t(), term()) :: boolean()
  def second_round_member?(%__MODULE__{second_round: %{members: members}}, actor),
    do: actor in members

  def second_round_member?(%__MODULE__{}, _actor), do: false

  @spec owes_second_round?(t(), term()) :: boolean()
  def owes_second_round?(%__MODULE__{} = p, actor) do
    second_round_member?(p, actor) and match?(%{stance: :abstain}, effective_position(p, actor))
  end

  @spec broadcast(t()) :: map()
  def broadcast(%__MODULE__{} = p) do
    t = tally(p)

    %{
      id: p.id,
      kind: p.kind,
      subject: p.subject,
      status: p.status,
      outcome: p.outcome,
      assent: t.assent,
      dissent: t.dissent,
      abstain: t.abstain,
      holds: t.holds,
      leading: t.modal_alternative,
      imminent: imminent?(p)
    }
  end

  @spec imminent?(t()) :: boolean()
  def imminent?(%__MODULE__{status: :open, stimulus: %{} = law}), do: StimulusLaw.imminent?(law)
  def imminent?(%__MODULE__{}), do: false

  @spec tally(t()) :: map()
  def tally(%__MODULE__{} = p) do
    effective = effective_positions(p)
    stances = Enum.map(effective, fn {_actor, rec} -> rec.stance end)

    %{
      recorded: length(p.positions),
      actors: map_size(effective),
      effective:
        Map.new(effective, fn {a, r} ->
          {a, Map.take(r, [:stance, :alternative, :hold, :defense])}
        end),
      assent: Enum.count(stances, &(&1 == :assent)),
      dissent: Enum.count(stances, &(&1 == :dissent)),
      abstain: Enum.count(stances, &(&1 == :abstain)),
      holds: for({a, %{hold: true}} <- effective, do: a),
      modal_alternative: modal_alternative(p),
      stimulus: p.stimulus && Map.take(p.stimulus, [:s, :theta])
    }
  end

  @spec check(t()) :: :pending | {:passed, term()} | :rejected | :held | :withdrawn | :lapsed
  def check(%__MODULE__{status: :passed, outcome: outcome}), do: {:passed, outcome}
  def check(%__MODULE__{status: :rejected}), do: :rejected
  def check(%__MODULE__{status: :overridden, outcome: outcome}), do: {:passed, outcome}
  def check(%__MODULE__{status: :withdrawn}), do: :withdrawn
  def check(%__MODULE__{status: :lapsed}), do: :lapsed

  def check(%__MODULE__{status: :open} = p) do
    raw = raw_check(p)

    case raw do
      {:passed, _} ->
        if p.hold_veto and active_holds?(p) and match?({:quorum, _}, p.threshold),
          do: :held,
          else: raw

      {:passed_fun_held, _} ->
        :held

      other ->
        other
    end
  end

  @spec withdraw(t(), term(), String.t() | nil) ::
          {:ok, t(), [event()]} | {:error, {:not_withdrawable, atom()} | :already_enacted}
  def withdraw(%__MODULE__{enacted_at: at}, _by, _reason) when not is_nil(at),
    do: {:error, :already_enacted}

  def withdraw(%__MODULE__{status: :open} = p, by, reason) do
    p = %{p | status: :withdrawn, resolved_by: by}

    record(p, "pipeline_withdrawn", %{
      id: p.id,
      by: by,
      reason: reason,
      previous_status: "open"
    })
  end

  def withdraw(%__MODULE__{status: :overridden} = p, by, reason) do
    record(p, "pipeline_withdrawal_noted", %{
      id: p.id,
      by: by,
      reason: reason,
      previous_status: "overridden",
      override_rereview: true,
      overridden_by: p.resolved_by
    })
  end

  def withdraw(%__MODULE__{status: status}, _by, _reason),
    do: {:error, {:not_withdrawable, status}}

  @spec lapse(t(), term(), term()) ::
          {:ok, t(), [event()]} | {:error, :already_enacted | {:not_lapsable, atom()}}
  def lapse(%__MODULE__{enacted_at: at}, _by, _reason) when not is_nil(at),
    do: {:error, :already_enacted}

  def lapse(%__MODULE__{status: :passed} = p, by, reason) do
    p = %{p | status: :lapsed}

    record(p, "pipeline_lapsed", %{
      id: p.id,
      kind: p.kind,
      by: by,
      reason: reason,
      previous_status: "passed"
    })
  end

  def lapse(%__MODULE__{status: status}, _by, _reason), do: {:error, {:not_lapsable, status}}

  @spec override(t(), term(), term(), String.t() | nil) ::
          {:ok, t(), [event()]} | {:error, :already_overridden}
  def override(%__MODULE__{status: :overridden}, _authority, _outcome, _reason),
    do: {:error, :already_overridden}

  def override(%__MODULE__{} = p, authority, outcome, reason),
    do: override(p, authority, outcome, reason, %{})

  def override(%__MODULE__{status: :overridden}, _authority, _outcome, _reason, _attestation),
    do: {:error, :already_overridden}

  def override(%__MODULE__{} = p, authority, outcome, reason, attestation)
      when is_map(attestation) do
    previous = %{status: p.status, outcome: p.outcome}
    democratic_reversal = p.status in [:passed, :rejected]
    class = override_class(p)
    standing = standing_counts(p)

    p = %{p | status: :overridden, outcome: outcome, resolved_by: authority}

    record(
      p,
      "pipeline_overridden",
      Map.merge(
        %{
          id: p.id,
          authority: authority,
          forced_outcome: outcome,
          previous: previous,
          democratic_reversal: democratic_reversal,
          reason: reason,
          audit_required: true,
          overridden_at: now(),
          class: to_string(class),
          standing: standing
        },
        Map.take(attestation, [
          :authority_class,
          :authority_seam,
          :external_name_unattested,
          :on_behalf_of,
          :warrant
        ])
      )
    )
  end

  @restorable ~w(open passed rejected)

  @spec restore_override(t(), term(), String.t() | nil) ::
          {:ok, t(), [event()]} | {:error, term()}
  def restore_override(%__MODULE__{status: :overridden} = p, by, reason) do
    case last_override(p) do
      nil ->
        {:error, :no_override_record}

      ov ->
        prev = stringify_keys(ov["previous"])
        status = to_string(prev["status"])

        cond do
          Crane.Mandate.AuthorityClass.external_record?(ov) ->
            {:error, :external_override}

          is_nil(ov["authority_class"]) ->
            {:error, :unattested_override}

          not displaced_vote_row?(ov, status) ->
            {:error, :displaced_nothing}

          status not in @restorable ->
            {:error, {:not_restorable, prev["status"]}}

          true ->
            restored = %{
              p
              | status: String.to_existing_atom(status),
                outcome: prev["outcome"],
                resolved_by: nil
            }

            record(restored, "pipeline_override_reversed", %{
              id: p.id,
              by: by,
              reason: reason,
              restored: %{status: status, outcome: prev["outcome"]},
              overridden_by: ov["authority"],
              overridden_at: ov["overridden_at"],
              forced_outcome: p.outcome,
              reversed_at: now()
            })
        end
    end
  end

  def restore_override(%__MODULE__{}, _by, _reason), do: {:error, :not_overridden}

  defp displaced_vote_row?(%{"class" => class}, _status) when is_binary(class),
    do: class in ["reversal", "preemption"]

  defp displaced_vote_row?(_ov, status), do: status in ["passed", "rejected"]

  @spec external_position?(t()) :: boolean()
  def external_position?(%__MODULE__{} = p) do
    p
    |> effective_positions()
    |> Map.keys()
    |> Enum.any?(&Crane.Mandate.AuthorityClass.external_name?(to_string(&1)))
  end

  @spec last_override(t()) :: map() | nil
  def last_override(%__MODULE__{events: events}) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      {"pipeline_overridden", payload} -> stringify_keys(payload)
      _ -> nil
    end)
  end

  @spec override_class(t()) :: :reversal | :preemption | :housekeeping | :aftermath
  def override_class(%__MODULE__{status: s}) when s in [:passed, :rejected], do: :reversal

  def override_class(%__MODULE__{status: :open} = p) do
    if map_size(effective_positions(p)) > 0, do: :preemption, else: :housekeeping
  end

  def override_class(%__MODULE__{}), do: :aftermath

  @spec displaces_vote?(t()) :: boolean()
  def displaces_vote?(%__MODULE__{} = p), do: override_class(p) in [:reversal, :preemption]

  @spec prior_record(t()) :: map()
  def prior_record(%__MODULE__{} = p) do
    positions =
      p
      |> effective_positions()
      |> Enum.map(fn {actor, rec} ->
        %{
          actor: actor,
          stance: rec.stance,
          hold: rec[:hold] == true,
          alternative: rec[:alternative],
          defense: rec[:defense]
        }
      end)
      |> Enum.sort_by(&to_string(&1.actor))

    record = %{
      id: p.id,
      kind: p.kind,
      subject: p.subject,
      proposed_by: p.proposed_by,
      proposed_at: p.proposed_at,
      threshold: describe_threshold(p.threshold),
      status: p.status,
      outcome: p.outcome,
      resolved_by: p.resolved_by,
      enacted_at: p.enacted_at,
      class: override_class(p),
      standing: standing_counts(p),
      positions: positions
    }

    Map.put(record, :seen, digest(record))
  end

  @spec prior_digest(t()) :: String.t()
  def prior_digest(%__MODULE__{} = p), do: prior_record(p).seen

  defp standing_counts(%__MODULE__{} = p) do
    stances =
      p |> effective_positions() |> Enum.map(fn {_actor, rec} -> to_string(rec.stance) end)

    stances |> Enum.frequencies() |> Map.put("positions", length(stances))
  end

  defp digest(record) do
    :crypto.hash(:sha256, :erlang.term_to_binary(record, [:deterministic]))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @spec enact(t()) :: {:ok, t(), [event()]} | {:error, :already_enacted | :not_passed}
  def enact(%__MODULE__{enacted_at: at}) when not is_nil(at), do: {:error, :already_enacted}

  def enact(%__MODULE__{status: :passed} = p) do
    p = %{p | enacted_at: now()}
    record(p, "pipeline_enacted", %{id: p.id, kind: p.kind, outcome: p.outcome})
  end

  def enact(%__MODULE__{}), do: {:error, :not_passed}

  @spec effective_position(t(), term()) :: map() | nil
  def effective_position(%__MODULE__{} = p, actor),
    do: Enum.find(p.positions, &(&1.actor == actor))

  @spec effective_positions(t()) :: map()
  def effective_positions(%__MODULE__{} = p) do
    Enum.reduce(Enum.reverse(p.positions), %{}, fn rec, acc -> Map.put(acc, rec.actor, rec) end)
  end

  @spec modal_alternative(t()) :: term() | nil
  def modal_alternative(%__MODULE__{} = p) do
    named = for %{stance: :assent, alternative: alt} <- p.positions, alt != nil, do: alt

    case named do
      [] ->
        nil

      named ->
        order = p.alternatives

        named
        |> Enum.frequencies()
        |> Enum.max_by(fn {alt, count} -> {count, -alt_index(order, alt)} end)
        |> elem(0)
    end
  end

  @spec to_persisted(t()) :: map() | :unsupported
  def to_persisted(%__MODULE__{threshold: {:fun, _}}), do: :unsupported

  def to_persisted(%__MODULE__{} = p) do
    %{
      "id" => p.id,
      "kind" => to_string(p.kind),
      "subject" => p.subject,
      "proposed_by" => p.proposed_by,
      "proposed_at" => p.proposed_at,
      "scope" => scope_to_json(p.scope),
      "threshold" => describe_threshold(p.threshold) |> stringify_threshold(),
      "stimulus" => p.stimulus,
      "alternatives" => p.alternatives,
      "hold_veto" => p.hold_veto,
      "status" => to_string(p.status),
      "outcome" => p.outcome,
      "resolved_by" => p.resolved_by,
      "enacted_at" => p.enacted_at,
      "acks" => p.acks,
      "second_round" => second_round_to_json(p.second_round),
      "positions" => Enum.map(p.positions, &position_to_json/1),
      "events" =>
        Enum.map(p.events, fn {type, payload} -> %{"type" => type, "payload" => payload} end)
    }
  end

  @spec from_persisted(map()) :: t()
  def from_persisted(m) when is_map(m) do
    %__MODULE__{
      id: m["id"],
      kind: safe_to_atom(m["kind"]),
      subject: m["subject"],
      proposed_by: m["proposed_by"],
      proposed_at: m["proposed_at"],
      scope: scope_from_json(m["scope"]),
      threshold: threshold_from_json(m["threshold"]),
      stimulus: m["stimulus"],
      alternatives: m["alternatives"] || [],
      hold_veto: Map.get(m, "hold_veto", true),
      status: safe_to_atom(m["status"]),
      outcome: m["outcome"],
      resolved_by: m["resolved_by"],
      enacted_at: m["enacted_at"],
      acks: m["acks"] || %{},
      second_round: second_round_from_json(m["second_round"]),
      positions: Enum.map(m["positions"] || [], &position_from_json/1),
      events: Enum.map(m["events"] || [], fn e -> {e["type"], e["payload"]} end)
    }
  end

  @spec from_events([{String.t(), map(), term()}]) :: %{optional(String.t()) => t()}
  def from_events(events) when is_list(events) do
    {proposals, rest} =
      Enum.split_with(events, fn {type, _payload, _at} -> type == "pipeline_proposed" end)

    Enum.reduce(proposals ++ rest, %{}, fn {type, payload, at}, acc ->
      apply_replay(acc, type, stringify_keys(payload), at)
    end)
  end

  defp apply_replay(acc, "pipeline_proposed", payload, at) do
    threshold = replay_threshold(payload["threshold"])

    p = %__MODULE__{
      id: payload["id"],
      kind: safe_to_atom(payload["kind"]),
      subject: payload["subject"],
      proposed_by: payload["proposed_by"],
      proposed_at: at,
      scope: scope_from_json(%{"descriptor" => payload["scope"]}),
      threshold: threshold,
      stimulus: init_stimulus(threshold),
      alternatives: payload["alternatives"] || [],
      events: [{"pipeline_proposed", payload}]
    }

    Map.put(acc, p.id, p)
  end

  defp apply_replay(acc, "proposal_acknowledged" = type, payload, at) do
    update_replayed(acc, payload, type, fn p ->
      %{p | acks: Map.put(p.acks, payload["actor"], at)}
    end)
  end

  defp apply_replay(acc, "position_recorded" = type, payload, at) do
    update_replayed(acc, payload, type, fn p ->
      rec = %{
        position_id: payload["position_id"],
        actor: payload["actor"],
        stance: safe_to_atom(payload["stance"]),
        alternative: payload["alternative"],
        defense: payload["defense"],
        hold: payload["hold"] || false,
        evidence: nil,
        supersedes: payload["supersedes"],
        at: at
      }

      update_stimulus(%{p | positions: [rec | p.positions]}, rec)
    end)
  end

  defp apply_replay(acc, "second_round_opened" = type, payload, at) do
    update_replayed(acc, payload, type, fn p ->
      members = List.wrap(payload["members"])
      round = %{members: members, opened_at: at, by: payload["by"], until: payload["until"]}
      %{p | second_round: round, acks: Map.drop(p.acks, members)}
    end)
  end

  defp apply_replay(acc, "pipeline_resolved" = type, payload, _at) do
    update_replayed(acc, payload, type, fn p ->
      case to_string(payload["result"]) do
        "passed" -> %{p | status: :passed, outcome: payload["outcome"]}
        "rejected" -> %{p | status: :rejected}
        _ -> p
      end
    end)
  end

  defp apply_replay(acc, "pipeline_overridden" = type, payload, at) do
    payload =
      if is_nil(payload["overridden_at"]) and not is_nil(at),
        do: Map.put(payload, "overridden_at", at),
        else: payload

    update_replayed(acc, payload, type, fn p ->
      %{
        p
        | status: :overridden,
          outcome: payload["forced_outcome"],
          resolved_by: payload["authority"]
      }
    end)
  end

  defp apply_replay(acc, "pipeline_override_reversed" = type, payload, _at) do
    restored = stringify_keys(payload["restored"])

    update_replayed(acc, payload, type, fn p ->
      case to_string(restored["status"]) do
        status when status in @restorable ->
          %{
            p
            | status: String.to_existing_atom(status),
              outcome: restored["outcome"],
              resolved_by: nil
          }

        _ ->
          p
      end
    end)
  end

  defp apply_replay(acc, "pipeline_withdrawn" = type, payload, _at) do
    update_replayed(acc, payload, type, fn p ->
      %{p | status: :withdrawn, resolved_by: payload["by"]}
    end)
  end

  defp apply_replay(acc, "pipeline_lapsed" = type, payload, _at) do
    update_replayed(acc, payload, type, fn p -> %{p | status: :lapsed} end)
  end

  defp apply_replay(acc, "pipeline_withdrawal_noted" = type, payload, _at) do
    update_replayed(acc, payload, type, fn p -> p end)
  end

  defp apply_replay(acc, "pipeline_enacted" = type, payload, at) do
    update_replayed(acc, payload, type, fn p -> %{p | enacted_at: at} end)
  end

  defp apply_replay(acc, _unknown_type, _payload, _at), do: acc

  defp update_replayed(acc, payload, type, fun) do
    case Map.fetch(acc, payload["id"]) do
      :error ->
        acc

      {:ok, p} ->
        p = fun.(p)
        Map.put(acc, p.id, %{p | events: p.events ++ [{type, payload}]})
    end
  end

  defp replay_threshold(%{"type" => _} = t), do: threshold_from_json(t)

  defp replay_threshold(%{type: :quorum, rule: rule, required: required} = t),
    do:
      {:quorum,
       put_min_assent(%{rule: safe_to_atom(rule), required: required}, Map.get(t, :min_assent))}

  defp replay_threshold(%{type: :stimulus, params: params}), do: {:stimulus, params}
  defp replay_threshold(_), do: threshold_from_json(nil)

  defp stringify_keys(payload) when is_map(payload),
    do: Map.new(payload, fn {k, v} -> {to_string(k), v} end)

  defp stringify_keys(_), do: %{}

  defp scope_to_json(%{descriptor: descriptor, member?: member_fun}) do
    json_descriptor = json_safe_descriptor(descriptor)

    if member_fun && not reconstructable_descriptor?(json_descriptor) do
      Logger.warning(
        "[pipeline] scope.member? predicate for descriptor #{inspect(descriptor)} cannot be " <>
          "persisted (only the %{\"arbiter\" => id} single-arbiter and %{\"roster\" => [ids]} " <>
          "multi-member conventions round-trip) — this pipeline's membership check will " <>
          "default to \"any actor\" after a reload"
      )
    end

    %{"descriptor" => json_descriptor}
  end

  defp reconstructable_descriptor?(%{"arbiter" => _}), do: true
  defp reconstructable_descriptor?(%{"roster" => roster}), do: is_list(roster)
  defp reconstructable_descriptor?(_), do: false

  defp json_safe_descriptor(:unscoped), do: "unscoped"
  defp json_safe_descriptor(d) when is_map(d) or is_binary(d), do: d
  defp json_safe_descriptor(d) when is_atom(d), do: to_string(d)

  defp json_safe_descriptor(d) do
    Logger.warning(
      "[pipeline] non-JSON-safe scope descriptor #{inspect(d)} persisted via inspect/1"
    )

    inspect(d)
  end

  defp scope_from_json(%{"descriptor" => %{"arbiter" => arbiter} = descriptor}) do
    %{descriptor: descriptor, member?: fn a -> a == arbiter end}
  end

  defp scope_from_json(%{"descriptor" => %{"roster" => roster} = descriptor})
       when is_list(roster) do
    %{descriptor: descriptor, member?: fn a -> a in roster end}
  end

  defp scope_from_json(%{"descriptor" => "unscoped"}), do: %{descriptor: :unscoped, member?: nil}
  defp scope_from_json(%{"descriptor" => descriptor}), do: %{descriptor: descriptor, member?: nil}
  defp scope_from_json(_), do: %{descriptor: :unscoped, member?: nil}

  defp stringify_threshold(%{type: :quorum, rule: rule, required: required} = t) do
    base = %{"type" => "quorum", "rule" => to_string(rule), "required" => required}

    case Map.get(t, :min_assent) do
      n when is_integer(n) -> Map.put(base, "min_assent", n)
      _ -> base
    end
  end

  defp stringify_threshold(%{type: :stimulus, params: params}),
    do: %{"type" => "stimulus", "params" => params}

  defp stringify_threshold(%{type: :custom}), do: %{"type" => "custom"}

  defp threshold_from_json(%{"type" => "quorum", "rule" => rule, "required" => required} = t),
    do:
      {:quorum, put_min_assent(%{rule: safe_to_atom(rule), required: required}, t["min_assent"])}

  defp threshold_from_json(%{"type" => "stimulus", "params" => params}) do
    Logger.warning(
      "[pipeline] reloaded a {:stimulus, _} threshold pipeline — no live kind persists one yet, params kept as-decoded (string keys)"
    )

    {:stimulus, params}
  end

  defp threshold_from_json(_), do: {:quorum, %{rule: :simple_majority, required: 1}}

  defp put_min_assent(spec, n) when is_integer(n) and n > 0, do: Map.put(spec, :min_assent, n)
  defp put_min_assent(spec, _), do: spec

  defp second_round_to_json(nil), do: nil

  defp second_round_to_json(%{} = r) do
    %{"members" => r.members, "opened_at" => r.opened_at, "by" => r.by, "until" => r.until}
  end

  defp second_round_from_json(%{"members" => members} = r) when is_list(members) do
    %{members: members, opened_at: r["opened_at"], by: r["by"], until: r["until"]}
  end

  defp second_round_from_json(_), do: nil

  defp position_to_json(rec) do
    %{
      "position_id" => rec.position_id,
      "actor" => rec.actor,
      "stance" => to_string(rec.stance),
      "alternative" => rec.alternative,
      "defense" => rec.defense,
      "hold" => rec.hold,
      "evidence" => rec.evidence,
      "supersedes" => rec.supersedes,
      "at" => rec.at
    }
  end

  defp position_from_json(m) do
    %{
      position_id: m["position_id"],
      actor: m["actor"],
      stance: safe_to_atom(m["stance"]),
      alternative: m["alternative"],
      defense: m["defense"],
      hold: m["hold"] || false,
      evidence: m["evidence"],
      supersedes: m["supersedes"],
      at: m["at"]
    }
  end

  defp safe_to_atom(nil), do: nil
  defp safe_to_atom(v) when is_atom(v), do: v

  defp safe_to_atom(v) when is_binary(v) do
    String.to_existing_atom(v)
  rescue
    ArgumentError -> String.to_atom(v)
  end

  defp validate_threshold({:ok, {:stimulus, params}}) when is_map(params),
    do: {:ok, {:stimulus, params}}

  defp validate_threshold({:ok, {:quorum, %{rule: rule, required: req} = spec}})
       when rule in [:simple_majority, :majority, :supermajority, :unanimous, :signatories] and
              is_integer(req) and
              req > 0 do
    case Map.get(spec, :min_assent) do
      nil ->
        {:ok, {:quorum, %{rule: rule, required: req}}}

      n when is_integer(n) and n > 0 ->
        {:ok, {:quorum, %{rule: rule, required: req, min_assent: n}}}

      _ ->
        {:error, {:invalid_threshold, {:quorum, spec}}}
    end
  end

  defp validate_threshold({:ok, {:fun, fun}}) when is_function(fun, 1), do: {:ok, {:fun, fun}}
  defp validate_threshold(:error), do: {:error, :threshold_required}
  defp validate_threshold({:ok, other}), do: {:error, {:invalid_threshold, other}}

  defp normalize_scope(nil), do: %{descriptor: :unscoped, member?: nil}
  defp normalize_scope(%{descriptor: _} = scope), do: Map.put_new(scope, :member?, nil)
  defp normalize_scope(descriptor), do: %{descriptor: descriptor, member?: nil}
  defp member?(%__MODULE__{scope: %{member?: nil}}, _actor), do: true
  defp member?(%__MODULE__{scope: %{member?: pred}}, actor), do: pred.(actor)

  defp init_stimulus({:stimulus, params}), do: StimulusLaw.new(params)
  defp init_stimulus(_), do: nil

  defp update_stimulus(%__MODULE__{stimulus: nil} = p, _rec), do: p

  defp update_stimulus(%__MODULE__{stimulus: law} = p, rec) do
    law =
      cond do
        rec.stance == :assent -> StimulusLaw.support(law)
        rec.hold and p.hold_veto -> law |> StimulusLaw.decay() |> StimulusLaw.rebate()
        true -> StimulusLaw.decay(law)
      end

    %{p | stimulus: law}
  end

  defp raw_check(%__MODULE__{threshold: {:stimulus, _}, stimulus: law} = p) do
    if StimulusLaw.fires?(law) and Enum.any?(p.positions, &(&1.stance == :assent)) do
      {:passed, modal_alternative(p) || p.subject}
    else
      :pending
    end
  end

  defp raw_check(%__MODULE__{threshold: {:quorum, %{rule: rule, required: required} = spec}} = p) do
    t = tally(p)
    min_assent = Map.get(spec, :min_assent, 0)
    votes = VoteTally.new(t.assent, t.dissent, t.abstain)

    cond do
      rule != :signatories and t.dissent >= required ->
        :rejected

      VoteTally.met?(rule, votes, required) and t.assent >= min_assent ->
        {:passed, modal_alternative(p) || p.subject}

      true ->
        :pending
    end
  end

  defp raw_check(%__MODULE__{threshold: {:fun, fun}} = p) do
    case fun.(tally(p)) do
      {:passed, outcome} ->
        if p.hold_veto and active_holds?(p),
          do: {:passed_fun_held, outcome},
          else: {:passed, outcome}

      other when other in [:pending, :rejected] ->
        other
    end
  end

  defp active_holds?(p), do: Enum.any?(effective_positions(p), fn {_a, r} -> r.hold end)

  defp maybe_resolve(%__MODULE__{} = p, events) do
    case check(p) do
      {:passed, outcome} ->
        p = %{p | status: :passed, outcome: outcome}

        {:ok, p, more} =
          record(p, "pipeline_resolved", %{id: p.id, outcome: outcome, result: :passed})

        {:ok, p, events ++ more}

      :rejected ->
        p = %{p | status: :rejected}

        {:ok, p, more} =
          record(p, "pipeline_resolved", %{id: p.id, outcome: nil, result: :rejected})

        {:ok, p, events ++ more}

      held_or_pending when held_or_pending in [:pending, :held] ->
        {:ok, p, events}
    end
  end

  defp record(%__MODULE__{} = p, type, payload) do
    event = {type, payload}
    {:ok, %{p | events: p.events ++ [event]}, [event]}
  end

  defp alt_index(order, alt), do: Enum.find_index(order, &(&1 == alt)) || 0

  defp generate_id(kind) do
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "pipe-#{kind}-#{suffix}"
  end

  defp describe_threshold({:stimulus, params}), do: %{type: :stimulus, params: params}

  defp describe_threshold({:quorum, spec}) do
    base = %{type: :quorum, rule: spec.rule, required: spec.required}

    case Map.get(spec, :min_assent) do
      n when is_integer(n) -> Map.put(base, :min_assent, n)
      _ -> base
    end
  end

  defp describe_threshold({:fun, _}), do: %{type: :custom}

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
