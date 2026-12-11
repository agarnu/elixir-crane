# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Eligibility do
  @moduledoc """
  Determines whether a consumer is currently eligible and how heavily it is weighted, based on
  the UTC hour. Windows are configured under the :crane application key for this module as
  {start_hour, end_hour, label} tuples, and a window whose start hour is later than its end
  hour wraps past midnight. Weights are looked up by {consumer, window label} in a configured
  map, and 1.0 is used when no window matches, when no weight is configured, or when the
  lookup raises. A consumer is eligible when its weight is greater than zero. The module reads
  the clock and configuration on each call and keeps no state of its own.
  - eligible?/1 returns whether the consumer's current weight is above zero.
  - weight/1 and weight_at/2 return the consumer's weight for the current time or for a given
    DateTime.
  - current_window_label/0 returns the label of the active window, or nil if none matches.
  - status/1 returns a map with the consumer, window label, weight, eligibility, UTC hour, and
    check time.
  """

  require Logger

  @type consumer :: atom()
  @type weight :: float()

  @spec eligible?(consumer()) :: boolean()
  def eligible?(consumer) do
    weight(consumer) > 0
  end

  @spec weight(consumer()) :: weight()
  def weight(consumer) do
    weight_at(consumer, DateTime.utc_now())
  end

  @spec weight_at(consumer(), DateTime.t()) :: weight()
  def weight_at(consumer, %DateTime{} = now) do
    config = Application.get_env(:crane, __MODULE__, [])
    windows = Keyword.get(config, :windows, [])
    weights = Keyword.get(config, :weights, %{})

    case current_window(windows, now) do
      nil ->
        1.0

      label ->
        Map.get(weights, {consumer, label}, 1.0)
    end
  rescue
    _ -> 1.0
  end

  @spec current_window_label() :: String.t() | nil
  def current_window_label do
    config = Application.get_env(:crane, __MODULE__, [])
    windows = Keyword.get(config, :windows, [])
    current_window(windows, DateTime.utc_now())
  end

  @spec status(consumer()) :: map()
  def status(consumer) do
    now = DateTime.utc_now()
    config = Application.get_env(:crane, __MODULE__, [])
    windows = Keyword.get(config, :windows, [])
    label = current_window(windows, now)

    %{
      consumer: consumer,
      window: label || "default",
      weight: weight_at(consumer, now),
      eligible: weight_at(consumer, now) > 0,
      utc_hour: now.hour,
      checked_at: DateTime.to_iso8601(now)
    }
  end

  @doc false
  @spec current_window([{non_neg_integer(), non_neg_integer(), String.t()}], DateTime.t()) ::
          String.t() | nil
  def current_window([], _now), do: nil

  def current_window(windows, %DateTime{} = now) do
    hour = now.hour

    Enum.find_value(windows, fn
      {start_h, end_h, label} when start_h < end_h ->
        if hour >= start_h and hour < end_h, do: label

      {start_h, end_h, label} when start_h > end_h ->
        if hour >= start_h or hour < end_h, do: label

      {same, same, label} ->
        label

      _other ->
        nil
    end)
  end
end
