# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.ReviewCadence do
  @moduledoc """
  Decides whether a periodic review is due for an event stream. It reads recent events from
  the stream, finds the most recent event of a given marker type whose payload satisfies an
  optional matcher, and compares that event's timestamp with an interval in seconds. Results
  are tagged as due, not due, or unreadable. Read errors, unexpected return values,
  exceptions, and exits are reported as unreadable and recorded through the fail-soft recorder
  rather than raised. The module does not write events.
  - due/4 returns {:due, last} when no matching event exists or the interval has elapsed,
    otherwise {:not_due, last}
  - Options: :now (reference time), :fetch (stream reader, defaults to the event log), :match
    (payload predicate), :read (number of events to read)
  """

  alias Crane.EventLog

  @read 500

  @type answer :: {:due, DateTime.t() | nil} | {:not_due, DateTime.t()} | {:unreadable, term()}

  @spec due(String.t(), String.t(), pos_integer(), keyword()) :: answer()
  def due(stream, marker, interval_s, opts \\ []) when is_binary(stream) and is_binary(marker) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    fetch = Keyword.get(opts, :fetch, &EventLog.fetch/2)
    match = Keyword.get(opts, :match, fn _payload -> true end)

    case fetch.(stream, Keyword.get(opts, :read, @read)) do
      {:ok, events, _meta} ->
        last =
          events
          |> Enum.filter(
            &(Map.get(&1, :type) == marker and match.(Map.get(&1, :payload) || %{}) == true)
          )
          |> Enum.map(&Map.get(&1, :at))
          |> Enum.filter(&match?(%DateTime{}, &1))
          |> Enum.max(DateTime, fn -> nil end)

        if is_nil(last) or DateTime.diff(now, last) >= interval_s,
          do: {:due, last},
          else: {:not_due, last}

      {:error, reason} ->
        {:unreadable, reason}

      other ->
        {:unreadable, {:unexpected, other}}
    end
  rescue
    e ->
      Crane.FailSoft.record("review_cadence.due", e)
      {:unreadable, Exception.message(e)}
  catch
    :exit, reason ->
      Crane.FailSoft.record("review_cadence.due", {:exit, reason})
      {:unreadable, {:exit, reason}}
  end
end
