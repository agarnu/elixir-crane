# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PetitionRelay do
  @moduledoc """
  This module decides which pending operator sign-off requests should be relayed to the
  operator by a dispatcher instead of being re-sent as reminders. A request counts as
  dispatcher-relayed when its provenance conversation starts with a configured prefix or its
  asked text matches the probe check, and relay mode is not off. compile/1 collects open
  sign-offs that are dispatcher-relayed, or unanswered past the reminder cap and age
  threshold, and digest/1 renders them as a plain-text summary. Each entry records the
  request's id, headline, action, holder, age, reminder count, and whether the petitioning job
  is still waiting.
  - mode/0 reads :petition_relay_mode (default :enact); :off disables dispatcher detection.
  - prefixes/0 reads :petition_relay_conversation_prefixes (default none).
  - after_hours/0 reads :petition_relay_after_hours (default 24).
  - dispatcher_relayed?/1 checks a pipeline or subject map for relayed traffic.
  """

  alias Crane.Context.Provenance
  alias Crane.Governance.Pipeline
  alias Crane.Mandate.{OperatorSignoff, PetitionReminder, Proposal}

  @default_prefixes []
  @default_after_hours 24

  def mode, do: Application.get_env(:crane, :petition_relay_mode, :enact)

  def prefixes,
    do: Application.get_env(:crane, :petition_relay_conversation_prefixes, @default_prefixes)

  def after_hours,
    do: Application.get_env(:crane, :petition_relay_after_hours, @default_after_hours)

  @spec dispatcher_relayed?(map() | Pipeline.t()) :: boolean()
  def dispatcher_relayed?(%Pipeline{subject: s}), do: dispatcher_relayed?(s || %{})

  def dispatcher_relayed?(subject) when is_map(subject) do
    mode() != :off and dispatched_traffic?(subject["provenance"] || %{})
  end

  def dispatcher_relayed?(_), do: false

  defp dispatched_traffic?(prov) when is_map(prov) do
    conv = prov["conversation"]

    (is_binary(conv) and
       Enum.any?(prefixes(), &String.starts_with?(String.downcase(conv), String.downcase(&1)))) or
      Provenance.probe_text?(prov["asked"])
  end

  defp dispatched_traffic?(_), do: false

  @spec compile(keyword()) :: [map()]
  def compile(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    open = opts |> Keyword.get(:awaiting, &OperatorSignoff.awaiting/0) |> resolve()
    history = opts |> Keyword.get(:history, &PetitionReminder.history/0) |> resolve()
    cap = Keyword.get(opts, :max_reminders, PetitionReminder.max_count())

    open
    |> Enum.flat_map(fn %Pipeline{id: id, subject: subject} = p ->
      age_h = age_hours(p, now)
      sent = Enum.count(history, fn {pid, _} -> pid == id end)

      reason =
        cond do
          dispatcher_relayed?(p) -> "dispatcher"
          sent >= cap and age_h >= after_hours() -> "unanswered"
          true -> nil
        end

      if reason, do: [entry(p, subject || %{}, reason, age_h, sent)], else: []
    end)
  end

  @spec digest([map()]) :: String.t()
  def digest([]), do: ""

  def digest(entries) do
    lines =
      Enum.map(entries, fn e ->
        why =
          case e.reason do
            "dispatcher" -> "raised by #{e.conversation || "an external dispatcher"}"
            _ -> "unanswered #{e.age_hours} h, reminded #{e.reminders_sent}×"
          end

        waiting =
          if e.job_waiting,
            do: "its job is parked and resumes on your answer",
            else: "its job has ended"

        "• #{e.headline} (#{e.id}) — #{why}; #{waiting}."
      end)

    Enum.join(
      ["#{length(entries)} sign-off(s) waiting on you, relayed rather than re-sent:" | lines] ++
        [
          "Answer each by replying to its request on Telegram, or \"approve …\" / \"reject …\" there with its name."
        ],
      "\n"
    )
  end

  defp entry(%Pipeline{id: id} = p, subject, reason, age_h, sent) do
    prov = subject["provenance"] || %{}

    %{
      id: id,
      headline: safe_headline(p),
      action: subject["action"],
      holder: subject["holder"],
      reason: reason,
      age_hours: age_h,
      reminders_sent: sent,
      conversation: prov["conversation"],
      job: subject["cycle_ref"],
      dispatch: get_in(subject, ["preapproval", "dispatch"]) || prov["dispatch"],
      preapproval: is_map(subject["preapproval"]),
      job_waiting: Crane.Mandate.Petition.petitioner_waiting?(subject),
      decide:
        "reply to the request on Telegram (or \"approve\"/\"reject\" with its name there); " <>
          "or POST /governance/pipelines/#{id}/position with the operator's own bearer token"
    }
  end

  defp safe_headline(p) do
    Proposal.headline(p, "")
  rescue
    _ -> p.id
  end

  defp age_hours(%Pipeline{proposed_at: at}, now) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, opened, _} -> div(DateTime.diff(now, opened, :second), 3600)
      _ -> 0
    end
  end

  defp resolve(f) when is_function(f, 0), do: f.()
  defp resolve(v), do: v
end
