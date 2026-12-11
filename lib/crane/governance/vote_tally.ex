# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.VoteTally do
  @moduledoc """
  Tallies governance votes and decides whether a tally meets a threshold rule. A tally holds
  for, against, and abstain counts, the number of counted votes (for plus against), and the
  share of counted votes that are for, which is nil when no votes were counted. Tallies can be
  built from explicit counts or from a list of vote values. Abstentions are recorded but are
  not counted toward the share.
  - rules/0 lists the supported threshold rules.
  - new/3 builds a tally from for, against, and abstain counts.
  - from_votes/4 counts matching for, against, and abstain values in a list of votes.
  - met?/3 checks a tally against a rule and a required count, and returns false for unknown
    rules.
  - seats_floor/1 returns the smallest number of seats that is more than half of the given
    seats.
  """

  @type rule :: :simple_majority | :signatories | :majority | :supermajority | :unanimous
  @type t :: %{
          for: non_neg_integer(),
          against: non_neg_integer(),
          abstain: non_neg_integer(),
          counted: non_neg_integer(),
          share: float() | nil
        }

  @rules [:simple_majority, :signatories, :majority, :supermajority, :unanimous]

  @spec rules() :: [rule()]
  def rules, do: @rules

  @spec new(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: t()
  def new(for, against, abstain \\ 0)
      when is_integer(for) and for >= 0 and is_integer(against) and against >= 0 and
             is_integer(abstain) and abstain >= 0 do
    counted = for + against
    %{for: for, against: against, abstain: abstain, counted: counted, share: share(for, counted)}
  end

  @spec from_votes([term()], term(), term(), term()) :: t()
  def from_votes(votes, for_value, against_value, abstain_value) when is_list(votes) do
    new(
      Enum.count(votes, &(&1 == for_value)),
      Enum.count(votes, &(&1 == against_value)),
      Enum.count(votes, &(&1 == abstain_value))
    )
  end

  @spec share(t()) :: float() | nil
  def share(%{for: for, counted: counted}), do: share(for, counted)

  defp share(_for, 0), do: nil
  defp share(for, counted), do: for / counted

  @spec met?(rule() | term(), t(), non_neg_integer()) :: boolean()
  def met?(rule, tally, required) when is_integer(required) and required >= 0 do
    case rule do
      :simple_majority ->
        tally.for >= required

      :signatories ->
        tally.for >= required

      :majority ->
        tally.counted >= required and tally.for * 2 > tally.counted

      :supermajority ->
        tally.for > 0 and tally.counted >= required and tally.for * 3 >= tally.counted * 2

      :unanimous ->
        tally.against == 0 and tally.for >= max(required, 1)

      _ ->
        false
    end
  end

  @spec unanimous?(t(), non_neg_integer()) :: boolean()
  def unanimous?(tally, required), do: met?(:unanimous, tally, required)

  @spec seats_floor(pos_integer()) :: pos_integer()
  def seats_floor(seats) when is_integer(seats) and seats > 0, do: div(seats, 2) + 1
end
