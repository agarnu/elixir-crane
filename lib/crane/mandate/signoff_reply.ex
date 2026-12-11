# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.SignoffReply do
  @moduledoc """
  Interprets an operator's chat reply to a governance sign-off request. It intercepts inbound
  messages from operator-trusted channels, ignores forwarded ones, and classifies the text as
  an approval, a rejection, a question, or neither. Decisions are recorded through
  OperatorSignoff, while questions are relayed to the petitioner as an address-board item and
  the request stays open. Replies are matched to a request by the petition id on the
  replied-to push message in conversation history, and hedged or over-length messages are
  never treated as decisions.
  - intercept/5: entry point, returns :handled or {:continue, text}.
  - classify/2: returns {:decision, :assent | :dissent, rest} or :not_a_decision.
  - question_section/2: builds the prompt section that answers an operator question about an
    open request.
  - Options: :server, :channel, :turns, :relay_fn, :push_fn.
  """

  require Logger

  alias Crane.Channels.ConversationHistory
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Mandate.{OperatorSignoff, Proposal}
  @history_channel "telegram"
  @request_kinds ["signoff_request", "signoff_explain", "signoff_query", "signoff_reminder"]
  @max_len 300

  @verb_re ~r/\A(?:i\s+)?(approve[sd]?|accept(?:ed)?|reject(?:ed|s)?|den(?:y|ied|ies)|declined?)\b(.*)\z/isu
  @reply_word_re ~r/\A(yes|yep|yeah|ok|okay|sure|go ahead|do it|no|nope|nah)\b(.*)\z/isu
  @emoji_re ~r/\A(👍|✅|👌|👎|❌)(.*)\z/su

  @assent_words [
    "approve",
    "approves",
    "approved",
    "accept",
    "accepted",
    "yes",
    "yep",
    "yeah",
    "ok",
    "okay",
    "sure",
    "go ahead",
    "do it"
  ]
  @hedges MapSet.new(~w(if but unless only except after before when until instead wait later not
               dont don't never perhaps probably should would could why what how
               cannot can't won't hold hmm unsure once first provided assuming))
  @reply_tail MapSet.new(
                ~w(thanks thank you please pls go ahead do it that this one the approve approved
                   accept accepted reject rejected deny denied decline declined fine good great
                   perfect right correct lgtm looks sounds ok okay yes yep sure no nope run)
              )

  @question_clip 200

  @spec intercept(String.t(), map(), term(), term(), keyword()) ::
          :handled | {:continue, String.t()}
  def intercept(text, msg, sender_id, chat_id, opts \\ []) do
    channel =
      Keyword.get_lazy(opts, :channel, fn -> Crane.Channels.Telegram.job_channel(sender_id) end)

    if forwarded?(msg) or not operator_channel?(channel) do
      {:continue, text}
    else
      replied = replied_petition(msg, chat_id, opts)

      case {classify(text, replied != nil), replied} do
        {:not_a_decision, nil} ->
          {:continue, text}

        {:not_a_decision, petition} ->
          question(petition, text, sender_id, chat_id, opts)

        {{:decision, stance, rest}, petition} ->
          enact(stance, petition, rest, text, channel, sender_id, chat_id, opts)
      end
    end
  rescue
    e ->
      Logger.error("[signoff-reply] intercept failed: #{Exception.message(e)}")
      {:continue, text}
  end

  @spec classify(String.t(), boolean()) ::
          {:decision, :assent | :dissent, String.t()} | :not_a_decision
  def classify(text, reply_to_request? \\ false)

  def classify(text, reply_to_request?) when is_binary(text) do
    t = String.trim(text)

    cond do
      t == "" or String.length(t) > @max_len -> :not_a_decision
      String.contains?(t, "?") -> :not_a_decision
      true -> leading(t, reply_to_request?)
    end
  end

  def classify(_, _), do: :not_a_decision

  defp leading(t, reply?) do
    case Regex.run(@verb_re, t) do
      [_, word, rest] ->
        decision(word, strip_modifiers(rest))

      nil ->
        case reply? && (Regex.run(@emoji_re, t) || Regex.run(@reply_word_re, t)) do
          [_, word, rest] ->
            rest = strip_modifiers(rest)
            if bare_tail?(rest), do: decision(word, rest), else: :not_a_decision

          _ ->
            :not_a_decision
        end
    end
  end

  defp decision(word, rest) do
    if hedged?(rest), do: :not_a_decision, else: {:decision, stance(word), String.trim(rest)}
  end

  defp bare_tail?(rest) do
    rest
    |> String.downcase()
    |> String.split(~r/[^\p{L}']+/u, trim: true)
    |> Enum.all?(&MapSet.member?(@reply_tail, &1))
  end

  defp stance(word) do
    w = String.downcase(word)

    if w in ["👍", "✅", "👌"] or Enum.any?(@assent_words, &(&1 == w)),
      do: :assent,
      else: :dissent
  end

  defp strip_modifiers(rest), do: String.replace(rest, ~r/[\x{1F3FB}-\x{1F3FF}\x{FE0F}]/u, "")
  @may_be ~r/\bmay ?be\b/

  defp hedged?(rest) do
    rest = String.downcase(rest)

    Regex.match?(@may_be, rest) or
      rest
      |> String.split(~r/[^a-z']+/, trim: true)
      |> Enum.any?(&MapSet.member?(@hedges, &1))
  end

  defp enact(stance, replied, rest, text, channel, sender_id, chat_id, opts) do
    ref = replied || rest

    case replied && still_awaiting(replied, opts) do
      {:no, status} ->
        respond(
          text,
          channel,
          sender_id,
          chat_id,
          opts,
          replied,
          "already_#{status}",
          "Nothing recorded: that sign-off request (#{replied}) is already #{status}."
        )

      _ ->
        case OperatorSignoff.decide(ref, stance, channel, Keyword.take(opts, [:server])) do
          {:ok, result} ->
            how = if replied, do: :reply_to_request, else: result.resolved_by

            respond(
              text,
              channel,
              sender_id,
              chat_id,
              opts,
              result.pipeline,
              "decided",
              ack(result, how)
            )

          {:error, {:ambiguous, renders}} ->
            respond(
              text,
              channel,
              sender_id,
              chat_id,
              opts,
              nil,
              "ambiguous",
              "Nothing recorded yet — that matches more than one request waiting on you:\n" <>
                Enum.map_join(renders, "\n", &"• #{&1.name} (#{&1.id})") <>
                "\nReply to the one you mean, or quote its id."
            )

          {:error, {:pipeline_rejected, reason}} ->
            respond(
              text,
              channel,
              sender_id,
              chat_id,
              opts,
              replied,
              "pipeline_rejected",
              "Nothing recorded: the petition refused the decision (#{inspect(reason)})."
            )

          {:error, _} ->
            {:continue, text}
        end
    end
  end

  defp ack(result, how) do
    verb = if result.stance == "assent", do: "✅ Approved", else: "❌ Rejected"

    "#{verb}: #{Proposal.headline(result.proposal, "")} (#{result.pipeline}).\n" <>
      "#{result.note}\n(Matched by #{matched_by(how)}.)"
  end

  defp matched_by(:reply_to_request), do: "your reply to the request"
  defp matched_by(:id), do: "the id you quoted"
  defp matched_by(:name), do: "its name"
  defp matched_by(:only_pending), do: "being the only request waiting on you"
  defp matched_by(other), do: to_string(other)

  defp question(petition, text, sender_id, chat_id, opts) do
    case still_awaiting(petition, opts) do
      {:no, status} ->
        {:continue, "[replying to sign-off request #{petition}, already #{status}] " <> text}

      _ ->
        relayed = relay(petition, text, opts)

        Crane.Audit.log(Keyword.get(opts, :channel) || "telegram", "signoff_reply", %{
          sender: sender_id,
          outcome: "question",
          relayed: relayed == :ok,
          pipeline: petition
        })

        push = Keyword.get(opts, :push_fn, &Crane.Channels.Telegram.push_reply/4)

        push.(chat_id, question_note(relayed), sender_id,
          record: %{kind: "signoff_query", ref: %{"petition" => petition}, solicits_reply: true}
        )

        {:continue, Proposal.question_marker(petition) <> text}
    end
  end

  defp question_note(relayed) do
    where =
      if relayed == :ok,
        do:
          "Concierge will answer from the record, and your words are on Engineer's board for its next session.",
        else:
          "Concierge will answer from the record. Posting your words to Engineer's board FAILED, so nobody else has them."

    "⏳ Still open: not taken as a yes or a no. #{where}\nReply 👍 or 👎 to this message whenever you are ready."
  end

  defp relay(petition, text, opts) do
    server = Keyword.get(opts, :server, PipelineServer)
    relay_fn = Keyword.get(opts, :relay_fn, &relay_to_petitioner/2)

    case PipelineServer.get(server, petition) do
      %Pipeline{} = p -> relay_fn.(p, text)
      _ -> {:error, :not_found}
    end
  rescue
    e ->
      Crane.FailSoft.record("signoff_reply.relay", e)
      {:error, :raised}
  catch
    :exit, reason ->
      Crane.FailSoft.record("signoff_reply.relay", {:exit, reason})
      {:error, :exit}
  end

  defp relay_to_petitioner(%Pipeline{id: id, subject: subject} = p, text) do
    holder = subject["holder"] || "the petitioner"
    tag = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 8)

    Crane.EventLog.append("governance", "petition_query", %{
      pipeline: id,
      holder: holder,
      text: text
    })

    %{
      "title" => "Operator asks about sign-off #{id}: #{clip_question(text)}",
      "role" => "actor",
      "addressee" => holder,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "high",
      "source_id" => "petition-query:#{id}:#{tag}",
      "context" =>
        "The operator replied to the sign-off request without deciding it. The reply, whole: " <>
          "#{text}\n\nConcierge answered what the record could. The request is still open and " <>
          "only the operator decides it.\n\nWhat the operator was asked:\n#{Proposal.record_text(p)}",
      "next_step" =>
        "Answer the operator on Telegram, or make the change the operator asks for: a petition's " <>
          "request cannot be edited, so withdraw it and file the corrected one, which asks the " <>
          "operator again. This item closes itself when the operator decides.",
      "tags" => ["crane", "governance", "mandate-petition", "petition-query"]
    }
    |> Crane.AddressBoard.create()
    |> case do
      {:ok, _item} -> :ok
      :ok -> :ok
      other -> {:error, other}
    end
  end

  defp clip_question(text) do
    t = String.trim(text)

    if String.length(t) > @question_clip,
      do: String.slice(t, 0, @question_clip - 1) <> "…",
      else: t
  end

  @spec question_section(String.t(), keyword()) :: {:signoff_question, String.t()} | nil
  def question_section(text, opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)

    with id when is_binary(id) <- Proposal.question_petition(text),
         %Pipeline{} = p <- PipelineServer.get(server, id) do
      {:signoff_question,
       """
       [Sign-off question] The operator is asking about a sign-off request, not deciding it, and it \
       stays open. Answer what the operator asked from the record below. If the record does not hold \
       the answer, say that plainly: the operator's words have already been posted for Engineer. \
       request_mandate approve and reject are refused in this turn. Do not call them. The operator \
       decides with a plain yes or no to the request.

       #{Proposal.record_text(p)}
       """
       |> String.trim()}
    else
      _ -> nil
    end
  rescue
    e ->
      Crane.FailSoft.record("signoff_reply.question_section", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("signoff_reply.question_section", {:exit, reason})
      nil
  end

  defp respond(text, channel, sender_id, chat_id, opts, petition, outcome, reply) do
    ConversationHistory.record(channel, to_string(chat_id), "user", text, %{
      "path" => "signoff_reply"
    })

    Crane.Audit.log(channel || "telegram", "signoff_reply", %{
      sender: sender_id,
      outcome: outcome,
      pipeline: petition
    })

    push = Keyword.get(opts, :push_fn, &Crane.Channels.Telegram.push_reply/4)

    push.(chat_id, reply, sender_id,
      record: %{
        kind: "signoff_decided",
        ref: if(petition, do: %{"petition" => petition}, else: %{})
      }
    )

    :handled
  end

  defp replied_petition(msg, chat_id, opts) do
    with %{message_id: mid} when is_integer(mid) <- Map.get(msg, :reply_to_message),
         false <- is_nil(chat_id) do
      opts
      |> Keyword.get_lazy(:turns, fn ->
        ConversationHistory.turns(@history_channel, to_string(chat_id))
      end)
      |> Enum.find_value(fn
        %{
          "path" => "push",
          "push_kind" => kind,
          "message_id" => ^mid,
          "ref" => %{"petition" => id}
        }
        when kind in @request_kinds and is_binary(id) ->
          id

        _ ->
          nil
      end)
    else
      _ -> nil
    end
  end

  defp still_awaiting(id, opts) do
    server = Keyword.get(opts, :server, PipelineServer)

    case PipelineServer.get(server, id) do
      %Pipeline{} = p ->
        if OperatorSignoff.operator_seated?(p), do: :yes, else: {:no, p.status}

      _ ->
        {:no, :gone}
    end
  end

  defp operator_channel?(channel) when is_binary(channel) do
    case Crane.Permissions.ChannelPolicy.profile(channel) do
      %{} = profile -> Crane.Mandate.Standing.operator_trust?(profile)
      _ -> false
    end
  end

  defp operator_channel?(_), do: false

  defp forwarded?(msg) when is_map(msg) do
    Enum.any?([:forward_origin, :forward_from, :forward_date, :forward_sender_name], fn k ->
      Map.get(msg, k) not in [nil, false]
    end)
  end

  defp forwarded?(_), do: false
end
