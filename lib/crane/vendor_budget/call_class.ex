# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.VendorBudget.CallClass do
  @moduledoc """
  Classifies vendor calls into budget classes (planner, operator, reading, memory) based on
  their purpose, and holds the policy values for those classes. Each class has a shed
  threshold as a percentage of a call envelope, a per-minute rate line, and a sustain window
  and runaway shed duration, all overridable through application config. Rate tracking counts
  calls per class in one-minute buckets so sustained high activity can be detected. Unknown
  purposes and classes default to the planner class.
  - for_purpose/1 maps a purpose atom or string to its class.
  - shed_at_envelope?/3 reports whether a class has reached its shed percentage of the maximum
    call count.
  - note/3 records a call in the rate buckets, and in_current_minute/3 reads the current
    minute's count.
  - runaway?/3 reports whether a class met its rate line in every minute of the sustain
    window.
  - recent_rates/2 returns each class's per-minute counts across the sustain window.
  """

  @classes [:planner, :operator, :reading, :memory]
  @shed_order [:memory, :reading]
  @shed_pct %{memory: 80, reading: 90}
  @lines %{reading: 50, memory: 60, planner: 90}
  @sustain_minutes 2
  @runaway_shed_ms 10 * 60_000
  @bucket_ms 60_000

  @reading_purposes [
    :request_reading,
    :instruction_reading,
    :ask_reading,
    :claim_reading,
    :reply_coverage,
    :teaching_reading,
    :denial_binding_reading
  ]
  @memory_purposes [:prior_relation_reading]
  @operator_purposes [
    :react_bypass,
    :clarification,
    :governance_qa,
    :blackboard_qa,
    :delegation_guard_qa,
    :standing,
    :vision
  ]

  @type class :: :planner | :operator | :reading | :memory

  @spec classes() :: [class()]
  def classes, do: @classes

  @spec shed_order() :: [class()]
  def shed_order, do: @shed_order

  @spec for_purpose(atom() | String.t() | nil) :: class()
  def for_purpose(purpose) when is_binary(purpose) do
    case Enum.find(
           @reading_purposes ++ @memory_purposes ++ @operator_purposes,
           &(Atom.to_string(&1) == purpose)
         ) do
      nil -> :planner
      atom -> for_purpose(atom)
    end
  end

  def for_purpose(purpose) when purpose in @reading_purposes, do: :reading
  def for_purpose(purpose) when purpose in @memory_purposes, do: :memory
  def for_purpose(purpose) when purpose in @operator_purposes, do: :operator
  def for_purpose(_), do: :planner

  @spec normalize(term()) :: class()
  def normalize(class) when class in @classes, do: class
  def normalize(_), do: :planner

  @spec shed_pct(class()) :: pos_integer() | nil
  def shed_pct(class), do: Map.get(@shed_pct, class)

  @spec shed_at_envelope?(class(), non_neg_integer(), pos_integer()) :: boolean()
  def shed_at_envelope?(class, calls_used, max_calls)
      when is_integer(calls_used) and is_integer(max_calls) and max_calls > 0 do
    case shed_pct(class) do
      nil -> false
      pct -> calls_used * 100 >= pct * max_calls
    end
  end

  def shed_at_envelope?(_, _, _), do: false

  @spec line(class()) :: pos_integer() | nil
  def line(class) do
    case Application.get_env(:crane, :vendor_class_lines) do
      %{} = m -> Map.get(m, class, Map.get(@lines, class))
      _ -> Map.get(@lines, class)
    end
  end

  def sustain_minutes,
    do: Application.get_env(:crane, :vendor_class_sustain_minutes, @sustain_minutes)

  def runaway_shed_ms,
    do: Application.get_env(:crane, :vendor_class_runaway_shed_ms, @runaway_shed_ms)

  def bucket_ms, do: Application.get_env(:crane, :vendor_class_bucket_ms, @bucket_ms)

  @spec runaway_sheds?(class()) :: boolean()
  def runaway_sheds?(class), do: class in @shed_order

  defmodule Rate do
    @moduledoc false
    defstruct buckets: %{}, bucket_ms: 60_000
    @type t :: %__MODULE__{}
  end

  @spec new_rate(pos_integer()) :: Rate.t()
  def new_rate(bucket_ms \\ nil), do: %Rate{bucket_ms: bucket_ms || bucket_ms()}

  @spec note(Rate.t(), class(), integer()) :: Rate.t()
  def note(%Rate{buckets: b, bucket_ms: w} = rate, class, now_ms) when is_integer(now_ms) do
    k = div(now_ms, w)
    keep = sustain_minutes() + 1

    per_class =
      b
      |> Map.get(class, %{})
      |> Map.update(k, 1, &(&1 + 1))
      |> Enum.reject(fn {bk, _} -> bk < k - keep end)
      |> Map.new()

    %{rate | buckets: Map.put(b, class, per_class)}
  end

  @spec in_current_minute(Rate.t(), class(), integer()) :: non_neg_integer()
  def in_current_minute(%Rate{buckets: b, bucket_ms: w}, class, now_ms) do
    b |> Map.get(class, %{}) |> Map.get(div(now_ms, w), 0)
  end

  @spec runaway?(Rate.t(), class(), integer()) :: boolean()
  def runaway?(%Rate{buckets: b, bucket_ms: w}, class, now_ms) do
    case line(class) do
      nil ->
        false

      line ->
        k = div(now_ms, w)
        per_class = Map.get(b, class, %{})
        Enum.all?(0..(sustain_minutes() - 1), fn i -> Map.get(per_class, k - i, 0) >= line end)
    end
  end

  @spec recent_rates(Rate.t(), integer()) :: %{class() => [non_neg_integer()]}
  def recent_rates(%Rate{buckets: b, bucket_ms: w}, now_ms) do
    k = div(now_ms, w)

    Map.new(@classes, fn class ->
      per_class = Map.get(b, class, %{})
      {class, Enum.map((sustain_minutes() - 1)..0//-1, fn i -> Map.get(per_class, k - i, 0) end)}
    end)
  end
end
