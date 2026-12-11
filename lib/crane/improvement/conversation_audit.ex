# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ConversationAudit do
  @moduledoc """
  Audits conversation histories for two gaps and turns each finding into an improvement topic.
  A stall is a run of recent react-path assistant replies that end blocked, unverified,
  contradicted, or auto-halted without a confirmed result. An unrouted reply is a user message
  sent after a push that solicited an answer, once a grace period has passed while the push's
  petition is still open. Topics carry references and sub-claims for a reviewer to check
  against job records, and the module does not alter conversations.
  - stall/4 returns a summary for one conversation when enough replies are unconfirmed.
  - stalls/1 and unrouted_all/1 scan all recorded conversations.
  - unrouted/4 pairs a solicited push with the user message that follows it.
  - route/1 submits the topics to CuriosityLoop.add_topic/1 unless topics are disabled.
  """

  require Logger

  alias Crane.Channels.ConversationHistory
  alias Crane.Improvement.CuriosityLoop

  @default_window 6
  @default_floor 3
  @source "system_sweep:conversation_audit"
  @ask_clip 80

  @spec stall(String.t(), term(), [map()], keyword()) :: map() | nil
  def stall(channel, conversation_id, turns, opts \\ []) when is_list(turns) do
    window = Keyword.get(opts, :window, config(:conversation_audit_window, @default_window))
    floor = Keyword.get(opts, :floor, config(:conversation_audit_floor, @default_floor))
    since = Keyword.get(opts, :since)

    indexed = Enum.with_index(turns)

    graded =
      indexed
      |> Enum.filter(fn {t, _} -> t["role"] == "assistant" and is_binary(t["path"]) end)
      |> Enum.take(-window)

    unconfirmed = Enum.filter(graded, fn {t, _} -> unconfirmed?(t) end)

    fresh? =
      case since do
        %DateTime{} -> Enum.any?(graded, fn {t, _} -> at_or_after?(t["at"], since) end)
        _ -> true
      end

    if length(unconfirmed) >= floor and fresh? do
      %{
        channel: channel,
        conversation_id: to_string(conversation_id),
        window: length(graded),
        unconfirmed: length(unconfirmed),
        replies:
          Enum.map(unconfirmed, fn {t, idx} ->
            %{
              job_id: t["job_id"],
              at: t["at"],
              done_status: t["done_status"],
              report_verdict: t["report_verdict"],
              auto_done: t["auto_done"] == true,
              asked: asked_before(turns, idx)
            }
          end)
      }
    else
      nil
    end
  end

  @spec stalls(keyword()) :: [map()]
  def stalls(opts \\ []) do
    ConversationHistory.list()
    |> Enum.map(fn {channel, id, turns} -> stall(channel, id, turns, opts) end)
    |> Enum.reject(&is_nil/1)
  end

  @spec unrouted(String.t(), term(), [map()], keyword()) :: [map()]
  def unrouted(channel, conversation_id, turns, opts \\ []) when is_list(turns) do
    since = Keyword.get(opts, :since)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    grace = Keyword.get(opts, :grace_seconds, config(:conversation_audit_reply_grace, 300))
    pending_fn = Keyword.get(opts, :pending_fn, &pending?/1)

    turns
    |> Enum.filter(
      &(ConversationHistory.push?(&1) and &1["solicits_reply"] == true and is_map(&1["ref"]))
    )
    |> Enum.flat_map(fn push ->
      message =
        Enum.find(
          turns,
          &(&1["role"] == "user" and is_binary(&1["at"]) and &1["at"] > push["at"])
        )

      with %{} <- message,
           true <- older_than?(message["at"], now, grace),
           true <-
             is_nil(since) or at_or_after?(message["at"], DateTime.add(since, -grace, :second)),
           true <- pending_fn.(push["ref"]) == true do
        reply =
          Enum.find(
            turns,
            &(&1["role"] == "assistant" and is_binary(&1["at"]) and &1["at"] >= message["at"])
          )

        [
          %{
            channel: channel,
            conversation_id: to_string(conversation_id),
            push: %{kind: push["push_kind"], ref: push["ref"], at: push["at"]},
            message: %{at: message["at"], text: clip(message["text"], 200)},
            reply:
              reply &&
                %{
                  job_id: reply["job_id"],
                  at: reply["at"],
                  done_status: reply["done_status"],
                  text: clip(reply["text"], 160)
                }
          }
        ]
      else
        _ -> []
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("conversation_audit.unrouted", e)
      []
  end

  @spec unrouted_all(keyword()) :: [map()]
  def unrouted_all(opts \\ []) do
    ConversationHistory.list()
    |> Enum.flat_map(fn {channel, id, turns} -> unrouted(channel, id, turns, opts) end)
  end

  @spec pending?(map()) :: boolean()
  def pending?(%{"petition" => id}) when is_binary(id) do
    match?(%{status: :open}, Crane.Governance.PipelineServer.get(id))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def pending?(_), do: false

  @doc false
  def unrouted_title(u),
    do:
      "Unrouted reply: #{u.channel}/#{u.conversation_id} — the sender wrote after crane's " <>
        "#{kind_words(u.push.kind)} (#{ref_words(u.push.ref)}) and it is still waiting"

  @doc false
  def unrouted_topic(u) do
    reply =
      case u.reply do
        %{} = r ->
          "The reply (job #{r.job_id || "?"}, #{clock(r.at)}, #{r.done_status || "?"}) began: \"#{r.text}\"."

        _ ->
          "No reply to it is recorded."
      end

    referents =
      Enum.filter(
        [u.reply && u.reply.job_id] ++ Enum.map(Map.values(u.push.ref || %{}), &to_string/1),
        &(is_binary(&1) and &1 != "")
      )

    %{
      title: unrouted_title(u),
      source: @source,
      priority: priority(u.channel),
      sub_claims: [
        %{
          "id" => "ur-1",
          "status" => "open",
          "kind" => "checkable",
          "referents" => referents,
          "instrument" => "job_record",
          "text" =>
            "crane sent this chat a #{kind_words(u.push.kind)} (#{ref_words(u.push.ref)}) at #{clock(u.push.at)}. " <>
              "The sender then wrote at #{clock(u.message.at)}: \"#{u.message.text}\". #{reply} " <>
              "The #{kind_words(u.push.kind)} is still waiting. Read the reply's job record (job_record get) and " <>
              "quote the entry that shows whether the sender's message answered the push. KEEP if it did and no call " <>
              "acted on it; DISCARD if the message was about something else; GENUINELY_OPEN if you read no record."
        },
        %{
          "id" => "ur-2",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "If the sender's message did answer it: report the sender's words, the id and the time to the " <>
              "operator's channel (escalate) so the answer can be enacted by the operator or on their " <>
              "confirmation. Do NOT enact it from this job — an approval is the operator's act, and this " <>
              "job did not receive it from them."
        },
        %{
          "id" => "ur-3",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "Say what in the reply's prompt steered it elsewhere (was the push in the transcript it saw? " <>
              "an older unanswered question? an open notebook problem?) and name the control that would go " <>
              "red if it recurred."
        }
      ]
    }
  end

  defp kind_words("signoff_request"), do: "sign-off request"
  defp kind_words("signoff_reminder"), do: "sign-off reminder"
  defp kind_words("closing_note"), do: "closing note"
  defp kind_words("media"), do: "delivery"
  defp kind_words(_), do: "notice"

  defp ref_words(%{} = ref), do: Enum.map_join(ref, ", ", fn {k, v} -> "#{k} #{v}" end)
  defp ref_words(_), do: "no id"

  defp clip(text, n) when is_binary(text),
    do: String.slice(text, 0, n) <> if(String.length(text) > n, do: "…", else: "")

  defp clip(_, _), do: ""

  defp older_than?(at, now, seconds) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.diff(now, dt) >= seconds
      _ -> false
    end
  end

  defp older_than?(_, _, _), do: false

  @spec route(keyword()) :: [{map(), term()}]
  def route(opts \\ []) do
    if config(:conversation_audit_topics, true) do
      add_fn = Keyword.get(opts, :add_fn, &CuriosityLoop.add_topic/1)
      stalls_fn = Keyword.get(opts, :stalls_fn, &stalls/1)
      unrouted_fn = Keyword.get(opts, :unrouted_fn, &unrouted_all/1)

      unrouted_topics =
        try do
          opts |> unrouted_fn.() |> Enum.map(&unrouted_topic/1)
        rescue
          e ->
            Crane.FailSoft.record("conversation_audit.route", e)
            []
        end

      opts
      |> stalls_fn.()
      |> Enum.map(&topic/1)
      |> Kernel.++(unrouted_topics)
      |> Enum.map(fn topic ->
        result =
          try do
            add_fn.(topic)
          rescue
            e -> {:error, Exception.message(e)}
          catch
            kind, reason -> {:error, {kind, reason}}
          end

        Logger.info("[conversation_audit] #{inspect(result)} — #{topic.title}")
        {topic, result}
      end)
    else
      []
    end
  rescue
    e ->
      Logger.warning("[conversation_audit] routing failed (non-fatal): #{Exception.message(e)}")
      []
  end

  @doc false
  def unconfirmed?(t) do
    t["path"] == "react" and
      (t["done_status"] == "blocked" or t["report_verdict"] in ["unverified", "contradicted"] or
         t["auto_done"] == true)
  end

  @doc false
  def title(channel, conversation_id),
    do:
      "Conversation stall: #{channel}/#{conversation_id} — a run of replies with no confirmed result"

  @doc false
  def priority(channel) when is_binary(channel),
    do: if(String.starts_with?(channel, "telegram"), do: 3, else: 1)

  def priority(_), do: 1

  @doc false
  def topic(stall) do
    rows =
      Enum.map_join(stall.replies, "; ", fn r ->
        "#{r.job_id || "?"} at #{clock(r.at)} (#{r.done_status || "?"}/#{r.report_verdict || "?"}" <>
          "#{if r.auto_done, do: ", halted", else: ""}) to \"#{r.asked}\""
      end)

    jobs = stall.replies |> Enum.map(& &1.job_id) |> Enum.filter(&is_binary/1)

    %{
      title: title(stall.channel, stall.conversation_id),
      source: @source,
      priority: priority(stall.channel),
      sub_claims: [
        %{
          "id" => "ca-1",
          "status" => "open",
          "kind" => "checkable",
          "referents" => jobs,
          "instrument" => "job_record",
          "text" =>
            "#{stall.unconfirmed} of the last #{stall.window} replies in this conversation ended without a " <>
              "confirmed result: #{rows}. Unconfirmed means halted, unchecked, unverified or contradicted. " <>
              "For each job, job_record get, then quote ONE phrase from its done text and say whether it " <>
              "answers the request quoted above. KEEP if at least one reply did not do what was asked " <>
              "(could not, or did something else); DISCARD if every quoted done text answers its request; " <>
              "GENUINELY_OPEN for any job you did not read."
        },
        %{
          "id" => "ca-2",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "For a reply that did something else, say what its record shows about the prompt it answered: " <>
              "its context_injected entries (job_record get lists them; event: <n> prints one whole) give, per " <>
              "seam, chars placed and whether it was withheld — quote the entry (job id, event number, seam, " <>
              "chars, withheld) before saying the context was clipped or the sender's message absent; the " <>
              "prompt text itself is not readable, so do not assert what it contained."
        },
        %{
          "id" => "ca-3",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "If ca-1 or ca-2 hold, name the smallest preventive change (a context-construction fix, a " <>
              "grader clause, a routing change) and the control that would go red without it, citing the " <>
              "entries that show the need; a disclosure to the sender is not it. Say in one line what you " <>
              "did not read."
        }
      ]
    }
  end

  defp asked_before(turns, idx) when idx > 0 do
    case ConversationHistory.asked_turn(turns, idx) do
      %{"role" => "user", "text" => t} when is_binary(t) ->
        String.slice(t, 0, @ask_clip) <> if(String.length(t) > @ask_clip, do: "…", else: "")

      _ ->
        ""
    end
  end

  defp asked_before(_, _), do: ""

  defp at_or_after?(at, since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, since) != :lt
      _ -> false
    end
  end

  defp at_or_after?(_, _), do: false

  defp clock(at) when is_binary(at), do: String.slice(at, 11, 5)
  defp clock(_), do: "--:--"

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
