# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.AssignmentRevision do
  @moduledoc """
  Decides what happens to a sub-goal after its actor returns a result: reroute it to another
  declared actor, split off a remainder sub-goal, park it on a condition or capability gap,
  retry it, or stall it for review. It reads the reported status, the capability the actor
  says it lacks, and the sub-goal's revision history, and returns a verdict map. It also
  builds the follow-on sub-goal and records round, attempted actors, and remainder depth in
  metadata. Candidate actors come from a configurable lookup that fails soft to an empty list.
  - decide/3 returns the verdict for a result map and accepts max_rounds, max_remainder_depth,
    candidates_fn, and gap_routed? options.
  - apply_reroute/2 and remainder_node/2 build the next sub-goal from a verdict.
  - note_attempt/1 records the actor that ran a sub-goal.
  - capability_name/1 turns a free-text missing statement into a capability name or nil.
  - Config keys: :assignment_revision_mode, :assignment_revision_max_remainder_depth, and
    :assignment_revision_candidates_fn.
  """

  alias Crane.Orchestrator.SubGoal

  @default_max_rounds 3
  @default_max_remainder_depth 2
  @name_max_tokens 6
  @name_max_chars 64

  @type action :: :reroute | :remainder | :park | :retry | :stall
  @type verdict :: %{
          required(:action) => action(),
          required(:reason) => String.t(),
          required(:reported) => String.t() | nil,
          required(:round) => non_neg_integer(),
          required(:attempted) => [String.t()],
          optional(:actor_id) => String.t(),
          optional(:capability) => String.t(),
          optional(:remaining) => String.t(),
          optional(:missing_stated) => String.t(),
          optional(:condition) => String.t(),
          optional(:condition_from_missing) => true,
          optional(:park) => true,
          optional(:candidates) => [String.t()]
        }

  @spec candidates_for(String.t() | nil) :: [String.t()]
  def candidates_for(capability) when is_binary(capability) and capability != "" do
    fun =
      Application.get_env(
        :crane,
        :assignment_revision_candidates_fn,
        &Crane.Orchestrator.CapabilityRouting.acting_agent_holders/1
      )

    candidates(fun, capability)
  end

  def candidates_for(_), do: []

  @spec max_remainder_depth() :: non_neg_integer()
  def max_remainder_depth,
    do:
      Application.get_env(
        :crane,
        :assignment_revision_max_remainder_depth,
        @default_max_remainder_depth
      )

  @spec mode() :: :observe | :enact
  def mode do
    case Application.get_env(:crane, :assignment_revision_mode, :observe) do
      :enact -> :enact
      _ -> :observe
    end
  end

  @spec record(SubGoal.t()) :: %{
          round: non_neg_integer(),
          attempted: [String.t()],
          remainder_depth: non_neg_integer()
        }
  def record(%SubGoal{metadata: meta}) do
    rev = get(meta || %{}, :revision) || %{}

    %{
      round: get(rev, :round) || 0,
      attempted: List.wrap(get(rev, :attempted)) |> Enum.filter(&is_binary/1),
      remainder_depth: get(rev, :remainder_depth) || 0
    }
  end

  @spec ran_as(SubGoal.t()) :: String.t() | nil
  def ran_as(%SubGoal{actor_id: id}) when is_binary(id) and id != "", do: id

  def ran_as(%SubGoal{metadata: meta}) do
    case get(meta || %{}, :routing) do
      %{} = routing ->
        case get(routing, :actor_id) do
          id when is_binary(id) and id != "" -> id
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @spec decide(SubGoal.t(), map(), keyword()) :: verdict()
  def decide(%SubGoal{} = sg, result, opts \\ []) when is_map(result) do
    rec = record(sg)
    ran = ran_as(sg)
    attempted = Enum.uniq(rec.attempted ++ List.wrap(ran))
    reported = text(get(result, :reported))
    remaining = text(get(result, :remaining))
    missing_stated = text(get(result, :missing))
    missing = capability_name(missing_stated)
    blocked_on = text(get(result, :blocked_on))

    condition_from_missing =
      blocked_on == nil and is_binary(missing) and condition_like?(missing_stated)

    condition = blocked_on || (condition_from_missing && missing_stated) || nil
    max_rounds = Keyword.get(opts, :max_rounds, @default_max_rounds)
    depth_cap = Keyword.get(opts, :max_remainder_depth, max_remainder_depth())

    candidates_fn =
      Keyword.get(
        opts,
        :candidates_fn,
        Application.get_env(
          :crane,
          :assignment_revision_candidates_fn,
          &Crane.Orchestrator.CapabilityRouting.acting_agent_holders/1
        )
      )

    gap_routed = Keyword.get(opts, :gap_routed?, gap_routed?(sg))

    base =
      %{reported: reported, round: rec.round, attempted: attempted}
      |> put_present(:missing_stated, missing_stated)

    capability = text(sg.capability)

    same_cap_cands =
      if is_binary(capability), do: candidates(candidates_fn, capability) -- attempted, else: []

    missing_cands =
      if is_binary(missing), do: candidates(candidates_fn, missing) -- attempted, else: []

    cond do
      rec.round >= max_rounds ->
        verdict(
          base,
          :stall,
          "#{rec.round} reassignment rounds already spent (cap #{max_rounds})"
        )

      reported == "partial" and is_binary(remaining) and
        (is_binary(missing) or is_binary(condition)) and
        rec.remainder_depth < depth_cap and not same_text?(remaining, sg.goal) ->
        cond do
          missing_cands != [] ->
            [actor | _] = missing_cands

            base
            |> verdict(
              :remainder,
              "the actor reported partial, named what remains and named '#{missing}' as what it lacked; '#{actor}' declares it and takes the remainder"
            )
            |> Map.merge(%{
              remaining: remaining,
              capability: missing,
              actor_id: actor,
              candidates: missing_cands
            })

          is_binary(condition) ->
            base
            |> verdict(
              :remainder,
              "the actor reported partial, named what remains and a condition it could not get past (#{condition_how(condition_from_missing)}); the remainder is parked on that condition"
            )
            |> Map.merge(%{remaining: remaining, condition: condition, park: true})
            |> put_present(:condition_from_missing, condition_from_missing || nil)

          true ->
            base
            |> verdict(
              :remainder,
              "the actor reported partial, named what remains and named '#{missing}' as what it lacked; no acting agent declares it, so the remainder is parked on the gap"
            )
            |> Map.merge(%{remaining: remaining, capability: missing, park: true})
        end

      missing_cands != [] ->
        [actor | _] = missing_cands

        base
        |> verdict(
          :reroute,
          "the actor named '#{missing}' as what it lacked; '#{actor}' declares it"
        )
        |> Map.merge(%{actor_id: actor, capability: missing, candidates: missing_cands})

      is_binary(condition) ->
        base
        |> verdict(
          :park,
          "the actor stopped on a condition outside the plan (#{condition_how(condition_from_missing)}): #{String.slice(condition, 0, 200)}"
        )
        |> Map.put(:condition, condition)
        |> put_present(:condition_from_missing, condition_from_missing || nil)

      is_binary(missing) ->
        base
        |> verdict(
          :park,
          "the actor named '#{missing}' as what it lacked and no acting agent declares it"
        )
        |> Map.put(:capability, missing)

      reported == "partial" and is_binary(remaining) ->
        cond do
          rec.remainder_depth >= depth_cap ->
            verdict(
              base,
              :stall,
              "partial again at remainder depth #{rec.remainder_depth} (cap #{depth_cap})"
            )

          same_text?(remaining, sg.goal) ->
            verdict(
              base,
              :stall,
              "the remainder named is the sub-goal's own goal text: partial without progress"
            )

          true ->
            base
            |> verdict(:remainder, "the actor reported partial and named what remains")
            |> Map.put(:remaining, remaining)
        end

      reported == "blocked" and gap_routed and is_binary(capability) ->
        base
        |> verdict(
          :park,
          "generic stand-in for the missing specialist '#{capability}' reported blocked"
        )
        |> Map.put(:capability, capability)

      (reported == "blocked" or not SubGoal.retryable?(sg)) and same_cap_cands != [] ->
        [actor | _] = same_cap_cands

        base
        |> verdict(:reroute, "'#{capability}' has another acting agent not yet tried")
        |> Map.merge(%{actor_id: actor, capability: capability, candidates: same_cap_cands})

      step_budget_spent?(result) ->
        verdict(
          base,
          :stall,
          "the job spent its whole step budget without an ending; the same text to the same actor would spend it again — the reviewer decides (decompose, accept_partial)" <>
            unnamed_note(missing_stated, missing)
        )

      SubGoal.retryable?(sg) ->
        verdict(
          base,
          :retry,
          "retries left (#{sg.retry_count}/#{sg.max_retries}); nothing stated that changes the routing" <>
            unnamed_note(missing_stated, missing)
        )

      true ->
        verdict(
          base,
          :stall,
          "no retries left, no other declaring actor, nothing stated to act on" <>
            unnamed_note(missing_stated, missing)
        )
    end
  end

  @spec capability_name(String.t() | nil) :: String.t() | nil
  def capability_name(nil), do: nil

  def capability_name(statement) when is_binary(statement) do
    head =
      statement
      |> String.trim()
      |> String.split(~r/\s\(|:|\s[—–-]\s|,|;|\.(?=\s|$)|\n/u, parts: 2)
      |> List.first()
      |> to_string()
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[\s_]+/u, "-")
      |> String.trim("-")

    tokens = String.split(head, "-", trim: true)

    cond do
      head == "" -> nil
      String.length(head) > @name_max_chars -> nil
      length(tokens) > @name_max_tokens -> nil
      not Regex.match?(~r/^[a-z0-9][a-z0-9.-]*$/, head) -> nil
      true -> head
    end
  end

  def capability_name(_), do: nil

  @condition_words ~w(transport unreachable unreached broker socket connection connectivity network offline timeout timed-out enablement downtime)

  @spec condition_like?(String.t() | nil) :: boolean()
  def condition_like?(statement) when is_binary(statement) do
    case capability_name(statement) do
      nil -> false
      head -> head |> String.split("-", trim: true) |> Enum.any?(&(&1 in @condition_words))
    end
  end

  def condition_like?(_), do: false

  @doc false
  def condition_words, do: @condition_words

  defp condition_how(true),
    do: "its `missing` named a transport or service, which is a condition, not a capability"

  defp condition_how(_), do: "stated as `blocked_on`"

  @spec remainder_node(SubGoal.t(), verdict()) :: SubGoal.t()
  def remainder_node(%SubGoal{} = parent, %{action: :remainder, remaining: remaining} = verdict) do
    rec = record(parent)
    depth = rec.remainder_depth + 1

    SubGoal.new(
      "rem-#{parent.id}-#{depth}",
      remaining,
      capability: Map.get(verdict, :capability) || parent.capability,
      actor_id: Map.get(verdict, :actor_id),
      priority: parent.priority,
      max_retries: parent.max_retries,
      constraints: parent.constraints || %{},
      origin: :remainder,
      metadata: %{
        revision: %{
          round: 0,
          attempted: verdict.attempted,
          remainder_depth: depth,
          remainder_of: parent.id,
          clipped: String.length(remaining) >= 2_000,
          last: %{
            action: "remainder",
            reason: verdict.reason,
            at: DateTime.to_iso8601(DateTime.utc_now())
          }
        }
      }
    )
  end

  defp same_text?(a, b) when is_binary(a) and is_binary(b),
    do: fold(a) != [] and fold(a) == fold(b)

  defp same_text?(_, _), do: false

  defp fold(text), do: text |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)

  defp unnamed_note(nil, _), do: ""
  defp unnamed_note(_text, name) when is_binary(name), do: ""

  defp unnamed_note(_text, nil),
    do: "; the stated 'missing' is not a capability name (carried as missing_stated)"

  defp step_budget_spent?(result) do
    [get(result, :error), get(result, :reason), get(result, :halt_reason)]
    |> Enum.any?(fn
      v when is_binary(v) -> String.contains?(v, "budget_exceeded")
      v when is_atom(v) and not is_nil(v) -> v == :budget_exceeded
      _ -> false
    end)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, v), do: Map.put(map, key, v)

  @spec apply_reroute(SubGoal.t(), verdict()) :: SubGoal.t()
  def apply_reroute(%SubGoal{} = sg, %{action: :reroute, actor_id: actor} = verdict) do
    rec = record(sg)

    revision = %{
      round: rec.round + 1,
      attempted: Enum.uniq(verdict.attempted ++ [actor]),
      remainder_depth: rec.remainder_depth,
      last: %{
        action: "reroute",
        reason: verdict.reason,
        at: DateTime.to_iso8601(DateTime.utc_now())
      }
    }

    retried = SubGoal.prepare_retry(sg)
    %{retried | actor_id: actor, metadata: Map.put(retried.metadata || %{}, :revision, revision)}
  end

  @spec note_attempt(SubGoal.t()) :: SubGoal.t()
  def note_attempt(%SubGoal{} = sg) do
    rec = record(sg)
    attempted = Enum.uniq(rec.attempted ++ List.wrap(ran_as(sg)))
    rev = get(sg.metadata || %{}, :revision) || %{}
    rev = rev |> Map.delete("attempted") |> Map.put(:attempted, attempted)
    %{sg | metadata: Map.put(sg.metadata || %{}, :revision, rev)}
  end

  @spec render(verdict()) :: map()
  def render(verdict) when is_map(verdict) do
    verdict
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new(fn {k, v} -> {to_string(k), if(is_atom(v), do: to_string(v), else: v)} end)
  end

  defp verdict(base, action, reason), do: Map.merge(base, %{action: action, reason: reason})

  defp candidates(fun, capability) do
    fun.(capability)
    |> List.wrap()
    |> Enum.map(fn
      %{id: id} -> id
      %{"id" => id} -> id
      id when is_binary(id) -> id
      _ -> nil
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("assignment_revision.candidates", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("assignment_revision.candidates", {:exit, reason})
      []
  end

  defp gap_routed?(%SubGoal{metadata: meta}) do
    case get(meta || %{}, :routing) do
      %{} = routing -> to_string(get(routing, :cause) || "") == "specialist_gap"
      _ -> false
    end
  end

  defp text(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  defp text(_), do: nil

  defp get(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp get(_, _), do: nil
end
