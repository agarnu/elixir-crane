# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PetitionReminder do
  @moduledoc """
  Builds and sends reminders for operator sign-offs on mandate proposals that are still
  waiting for a decision. A tick skips sign-offs already relayed by the dispatcher and sends a
  digest only when the backoff since the last reminder has elapsed, the count is under the
  cap, and the current UTC hour is in the waking window. Each sent reminder is recorded in an
  event stream so later ticks can compute the next interval and avoid repeats. If no
  destination is available or the push fails, nothing is recorded and the attempt is retried
  later. The module never approves or rejects; it only asks the operator to reply.

  - tick/1 runs one pass and returns counts or a skip reason
  - due?/3 applies the doubling interval up to the maximum gap
  - message/3 builds the reminder text
  - mode/0 and max_count/0 read :petition_reminder_mode and :petition_reminder_max_count
  - Config keys: :petition_reminder_first_hours, :petition_reminder_max_gap_hours,
    :petition_reminder_waking_hours_utc
  """

  require Logger

  alias Crane.Governance.Pipeline
  alias Crane.Mandate.{OperatorSignoff, Petition, Proposal}

  @stream "petition_reminders"
  @event "petition_reminder_sent"
  @read_limit 500
  @first_hours 24
  @max_count 1
  @max_gap_hours 168
  @waking_hours 0..23

  def mode, do: Application.get_env(:crane, :petition_reminder_mode, :enact)

  def max_count, do: Application.get_env(:crane, :petition_reminder_max_count, @max_count)

  def stream, do: @stream

  @spec due?(DateTime.t(), [DateTime.t()], DateTime.t()) :: boolean()
  def due?(opened, sent, now) do
    first = Application.get_env(:crane, :petition_reminder_first_hours, @first_hours)
    cap = Application.get_env(:crane, :petition_reminder_max_gap_hours, @max_gap_hours)

    n = length(sent)
    gap_h = min(first * Integer.pow(2, n), max(cap, first))
    since = List.last(sent) || opened

    DateTime.diff(now, since, :second) >= gap_h * 3600
  end

  @spec waking?(DateTime.t()) :: boolean()
  def waking?(%DateTime{hour: hour}) do
    hour in Application.get_env(:crane, :petition_reminder_waking_hours_utc, @waking_hours)
  end

  @spec message([Pipeline.t()], DateTime.t(), (Pipeline.t() -> boolean())) :: String.t() | nil
  def message(due, now, waiting? \\ fn _ -> true end)
  def message([], _now, _waiting?), do: nil

  def message([%Pipeline{} = p], now, waiting?) do
    [
      "Reminder: a sign-off has been waiting on you for #{age(p, now)}. It has not run, and nothing else is held up by it.",
      item(p, now, waiting?),
      "Reply to THIS message with 👍 or 👎, or with a question or a change you want (it stays open). It will not decide itself."
    ]
    |> Enum.join("\n\n")
  end

  def message(due, now, waiting?) do
    [
      "Reminder: #{length(due)} sign-offs are waiting on you. None has run, and nothing else is held up by them.",
      Enum.map_join(due, "\n", &item(&1, now, waiting?)),
      "Reply to each one's original request, or write \"approve …\" / \"reject …\" with its name or id. None will decide itself."
    ]
    |> Enum.join("\n\n")
  end

  defp item(%Pipeline{id: id} = p, now, waiting?) do
    ended =
      if waiting?.(p),
        do: "",
        else: "\n  The job that asked has ended, so a yes will not run it by itself."

    "• #{Proposal.headline(p, "")} (#{age(p, now)}, #{id})#{ended}"
  end

  defp age(%Pipeline{proposed_at: at}, now) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, opened, _} ->
        hours = div(DateTime.diff(now, opened, :second), 3600)
        if hours >= 48, do: "#{div(hours, 24)} days", else: "#{hours} h"

      _ ->
        "an unknown time"
    end
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    cond do
      mode() == :off -> %{examined: 0, decided: 0, skipped: "off"}
      not waking?(now) -> %{examined: 0, decided: 0, skipped: "hours"}
      true -> run(now, opts)
    end
  rescue
    e ->
      Logger.warning("[petition-reminder] tick failed: #{Exception.message(e)}")
      %{examined: 0, decided: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[petition-reminder] tick exited: #{inspect(reason)}")
      %{examined: 0, decided: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run(now, opts) do
    open = opts |> Keyword.get(:awaiting, &OperatorSignoff.awaiting/0) |> resolve()
    history = opts |> Keyword.get(:history, &history/0) |> resolve()

    cap = max_count()

    due =
      open
      |> Enum.reject(&Crane.Mandate.PetitionRelay.dispatcher_relayed?/1)
      |> Enum.filter(fn %Pipeline{id: id, proposed_at: at} ->
        sent = sent_for(history, id)

        case DateTime.from_iso8601(to_string(at)) do
          {:ok, opened, _} -> length(sent) < cap and due?(opened, sent, now)
          _ -> false
        end
      end)

    %{examined: length(open), decided: send_digest(due, now, opts)}
  end

  defp resolve(f) when is_function(f, 0), do: f.()
  defp resolve(value), do: value

  defp send_digest([], _now, _opts), do: 0

  defp send_digest(due, now, opts) do
    destination =
      Keyword.get_lazy(opts, :destination, &Crane.Channels.StandingMedia.destination/0)

    push = Keyword.get(opts, :push_fn, &Crane.Channels.Telegram.push_reply/4)
    emit = Keyword.get(opts, :emit, &Crane.EventLog.append/3)

    with {:ok, chat_id} <- destination,
         :ok <-
           push.(chat_id, message(due, now, &job_can_use_it?/1), "mandate-petition",
             record: %{kind: "signoff_reminder", ref: reminder_ref(due), solicits_reply: true}
           ) do
      Enum.each(due, fn %Pipeline{id: id} ->
        emit.(@stream, @event, %{pipeline: id, at: DateTime.to_iso8601(now)})
      end)

      length(due)
    else
      other ->
        Logger.warning("[petition-reminder] not sent, will retry next tick: #{inspect(other)}")
        0
    end
  end

  defp reminder_ref([%Pipeline{id: id}]), do: %{"petition" => id}
  defp reminder_ref(_), do: %{}

  defp job_can_use_it?(%Pipeline{subject: %{"change" => %{}}}), do: true

  defp job_can_use_it?(%Pipeline{subject: subject}),
    do: Petition.petitioner_waiting?(subject || %{})

  defp sent_for(history, id) do
    history
    |> Enum.filter(fn {pipeline, _at} -> pipeline == id end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort(DateTime)
  end

  @spec history() :: [{String.t(), DateTime.t()}]
  def history do
    @stream
    |> Crane.EventLog.recent(@read_limit)
    |> Enum.flat_map(fn event ->
      data = Map.get(event, :payload) || %{}

      with id when is_binary(id) <- data[:pipeline] || data["pipeline"],
           at when is_binary(at) <- data[:at] || data["at"],
           {:ok, dt, _} <- DateTime.from_iso8601(at) do
        [{id, dt}]
      else
        _ -> []
      end
    end)
  end
end
