# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Telegram do
  @moduledoc """
  Telegram channel adapter for the bot. It receives updates, drops messages from senders not
  on the allowlist, and accepts each permitted message into a supervised task that runs the
  intake pipeline and sends the reply. It also owns outbound delivery: splitting long replies
  to fit the length limit, retrying text and media sends on a backoff, showing a typing
  indicator while work runs, and recording pushes into conversation history. Inbound,
  outbound, and failure events are written to the audit log. If the intake pipeline crashes, a
  fallback path enqueues an llm_react job instead.
  - handle/2 dispatches Telegram update tuples
  - job_channel/1 maps a sender to the operator or ordinary channel
  - push_reply/4 sends a text reply with retries
  - deliver_media/4 sends a file with a caption
  - reply_parts/1 splits text into numbered parts
  """
  use ExGram.Bot, name: :crane_telegram_bot, setup_commands: false

  alias Crane.{Audit, SenderAllowlist, JobQueue}
  alias Crane.Channels.Intake
  alias Crane.Channels.Telegram.Media
  alias Crane.Mandate.SignoffReply
  require Logger

  @channel "telegram"
  @operator_channel "telegram_operator"
  @actor_id "concierge"
  @bot_name :crane_telegram_bot

  @spec actor_id() :: String.t()
  def actor_id, do: @actor_id
  @max_steps 60
  @reply_cap 3_900
  @send_retry_backoff_ms [2_000, 10_000, 30_000]
  @typing_refresh_ms 4_000

  def handle({:text, text, msg}, context), do: handle_inbound(text, msg, context)
  def handle({:message, msg}, context), do: handle_inbound("", msg, context)

  def handle(other, _context) do
    Audit.log(@channel, "update_unhandled", %{shape: shape_tag(other)})
    :ok
  end

  defp handle_inbound(text, msg, _context) do
    sender_id =
      case Map.get(msg, :from) do
        %{id: id} -> id
        _ -> nil
      end

    Audit.log(@channel, "message_in", %{
      sender: sender_id,
      len: String.length(text),
      media: media_tags(msg)
    })

    if SenderAllowlist.allowed?(@channel, sender_id) do
      accept(text, msg, sender_id)
    else
      Audit.log(@channel, "message_denied", %{sender: sender_id})
      Logger.info("[telegram] dropped message from unrecognized sender #{inspect(sender_id)}")
      :ok
    end
  rescue
    e ->
      Logger.error(
        "[telegram] inbound handling crashed: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      Audit.log(@channel, "inbound_crashed", %{
        error: Exception.message(e) |> String.slice(0, 120)
      })

      :ok
  end

  defp accept(text, msg, sender_id) do
    chat_id = extract_chat_id(msg)

    case Task.Supervisor.start_child(
           Crane.Channels.TaskSupervisor,
           fn ->
             with {:continue, text} <- SignoffReply.intercept(text, msg, sender_id, chat_id) do
               process_and_reply(text, msg, sender_id, chat_id)
             else
               :handled -> :ok
             end
           end
         ) do
      {:ok, _pid} ->
        Audit.log(@channel, "job_accepted", %{sender: sender_id})
        :ok

      {:error, reason} ->
        Logger.error("[telegram] could not start pipeline task: #{inspect(reason)}")

        Audit.log(@channel, "job_accept_failed", %{
          sender: sender_id,
          reason: inspect(reason) |> String.slice(0, 120)
        })

        :ok
    end
  end

  @spec job_channel(String.t() | integer() | nil) :: String.t()
  def job_channel(sender_id) do
    if SenderAllowlist.operator?(@channel, sender_id), do: @operator_channel, else: @channel
  end

  defp extract_chat_id(msg) do
    case Map.get(msg, :chat) do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp process_and_reply(text, msg, sender_id, chat_id) do
    typing = start_typing(chat_id)

    try do
      do_process_and_reply(text, msg, sender_id, chat_id)
    after
      stop_typing(typing)
    end
  end

  defp do_process_and_reply(text, msg, sender_id, chat_id) do
    attachments =
      msg
      |> Media.extract()
      |> Enum.map(&Media.download(&1, @channel))

    payload = %{
      channel: job_channel(sender_id),
      sender_id: to_string(sender_id),
      conversation_id: chat_id && to_string(chat_id),
      actor_id: @actor_id,
      text: text,
      attachments: attachments
    }

    opts =
      intake_opts() ++
        [
          progress_fn: fn text -> push_reply(chat_id, text, sender_id, record: false) end,
          media_fn: fn file_path, caption ->
            deliver_media(chat_id, file_path, sender_id, caption: caption, record: false)
          end
        ]

    {:ok, replies} = Intake.process(payload, opts)
    reply = format_replies(replies)
    parts = reply_parts(reply)

    Audit.log(@channel, "message_out", %{
      sender: sender_id,
      len: String.length(reply),
      parts: length(parts)
    })

    parts |> Enum.map(&push_reply(chat_id, &1, sender_id, record: false)) |> List.last()
  rescue
    e ->
      Logger.error(
        "[telegram] intake pipeline crashed, falling back to legacy path: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      Audit.log(@channel, "intake_crashed", %{
        sender: sender_id,
        error: Exception.message(e) |> String.slice(0, 120)
      })

      try do
        legacy_fn().(text, sender_id, chat_id)
      rescue
        e2 ->
          Logger.error(
            "[telegram] legacy fallback also crashed: " <>
              Exception.format(:error, e2, __STACKTRACE__)
          )

          Audit.log(@channel, "pipeline_crashed", %{
            sender: sender_id,
            error: Exception.message(e2) |> String.slice(0, 120)
          })

          push_reply(
            chat_id,
            "⚠️ Something went wrong handling that message — it was received but could not be processed.",
            sender_id
          )
      end
  end

  defp intake_opts, do: Application.get_env(:crane, :telegram_intake_opts, [])

  defp legacy_fn,
    do: Application.get_env(:crane, :telegram_legacy_fn, &legacy_process_and_reply/3)

  defp format_replies([single]), do: single
  defp format_replies(replies), do: Enum.join(replies, "\n\n---\n\n")
  @doc false
  def reply_parts(text) do
    if String.length(text) <= @reply_cap do
      [text]
    else
      chunks = split_fitting(text, @reply_cap - 12, [])
      n = length(chunks)
      chunks |> Enum.with_index(1) |> Enum.map(fn {c, i} -> "(#{i}/#{n}) " <> c end)
    end
  end

  defp split_fitting(text, max, acc) do
    if String.length(text) <= max do
      Enum.reverse([text | acc])
    else
      head = String.slice(text, 0, max)
      at = break_at(head, max)
      {part, rest} = String.split_at(text, at)
      split_fitting(String.trim_leading(rest), max, [String.trim_trailing(part) | acc])
    end
  end

  defp break_at(head, max) do
    Enum.find_value(["\n\n", "\n", ". ", " "], max, fn sep ->
      case :binary.matches(head, sep) do
        [] ->
          nil

        ms ->
          {pos, len} = List.last(ms)
          at = String.length(binary_part(head, 0, pos + len))
          if at > div(max, 2), do: at, else: nil
      end
    end)
  end

  @spec push_reply(term(), String.t(), term(), keyword()) :: :ok | :error
  def push_reply(chat_id, text, sender_id, opts \\ [])

  def push_reply(nil, _text, sender_id, _opts) do
    Audit.log(@channel, "reply_undeliverable", %{sender: sender_id, reason: "no_chat_id"})
    :error
  end

  def push_reply(chat_id, text, sender_id, opts) do
    case attempt_send(chat_id, text, sender_id, [0 | send_retry_backoff()]) do
      {:ok, sent} ->
        note_push(
          chat_id,
          text,
          sender_id,
          Keyword.get(opts, :record, %{}),
          message_id_extra(sent)
        )

        :ok

      :error ->
        :error
    end
  end

  defp message_id_extra(sent) do
    case sent_message_id(sent) do
      id when is_integer(id) -> %{"message_id" => id}
      _ -> %{}
    end
  end

  defp note_push(_chat_id, _text, _sender_id, false, _extra), do: :ok

  defp note_push(chat_id, text, sender_id, record, extra) do
    record = if is_map(record), do: Map.new(record, fn {k, v} -> {to_string(k), v} end), else: %{}

    meta =
      %{
        "push_kind" => record["kind"] || extra["push_kind"] || "notice",
        "origin" => record["origin"] || to_string(sender_id),
        "ref" => record["ref"] || %{},
        "solicits_reply" => record["solicits_reply"] == true
      }
      |> then(fn m ->
        if is_binary(record["summary"]), do: Map.put(m, "summary", record["summary"]), else: m
      end)
      |> Map.merge(Map.drop(extra, ["push_kind"]))

    Crane.Channels.ConversationHistory.record_push(@channel, to_string(chat_id), text, meta)
  rescue
    e ->
      Logger.warning("[telegram] recording a push failed (non-fatal): #{Exception.message(e)}")
      :ok
  end

  defp attempt_send(chat_id, text, sender_id, [delay | rest]) do
    if delay > 0, do: :timer.sleep(delay)

    case safe_send(chat_id, text) do
      {:ok, sent} ->
        {:ok, sent}

      {:error, reason} when rest == [] ->
        Logger.error("[telegram] reply send failed permanently: #{inspect(reason)}")

        Audit.log(@channel, "reply_dropped", %{
          sender: sender_id,
          reason: inspect(reason) |> String.slice(0, 120)
        })

        :error

      {:error, reason} ->
        Logger.warning(
          "[telegram] reply send failed (#{inspect(reason)}), " <>
            "retrying in #{hd(rest)}ms (#{length(rest)} attempts left)"
        )

        attempt_send(chat_id, text, sender_id, rest)
    end
  end

  defp safe_send(chat_id, text) do
    send_fn = Application.get_env(:crane, :telegram_send_fn, &default_send/2)

    case send_fn.(chat_id, text) do
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
      other -> {:error, {:unexpected_send_result, other}}
    end
  rescue
    e -> {:error, e}
  end

  defp default_send(chat_id, text) do
    if broker_managed?() do
      broker_send("sendMessage", %{"chat_id" => chat_id, "text" => text})
    else
      ExGram.send_message(chat_id, text, bot: @bot_name)
    end
  end

  defp broker_managed?, do: Application.get_env(:crane, :telegram_broker_managed, false)

  defp broker_send(method, args) do
    case Crane.SecretsBroker.telegram_send(method, args) do
      {:ok, status, body} when status >= 200 and status < 300 ->
        case Jason.decode(body) do
          {:ok, %{"ok" => true, "result" => result}} -> {:ok, result}
          {:ok, other} -> {:error, {:telegram_api, other}}
          {:error, reason} -> {:error, {:undecodable_telegram_response, reason}}
        end

      {:ok, status, body} ->
        Crane.Connectors.ErrorLog.record("telegram", "http_#{status}", body, %{
          method: method,
          status: status
        })

        {:error, {:telegram_http, status, String.slice(body, 0, 200)}}

      {:error, reason} ->
        Crane.Connectors.ErrorLog.record("telegram", "send_failed", reason, %{method: method})
        {:error, reason}
    end
  end

  def push_media_reply(chat_id, file_path, sender_id, opts \\ []) do
    case deliver_media(chat_id, file_path, sender_id, opts) do
      {:ok, _} -> :ok
      {:error, _} -> :error
    end
  end

  @spec deliver_media(term(), String.t(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def deliver_media(chat_id, file_path, sender_id, opts \\ []) do
    {record, opts} = Keyword.pop(opts, :record, %{})

    case attempt_media_send(chat_id, file_path, sender_id, opts, [0 | send_retry_backoff()]) do
      {:ok, result} = ok ->
        note_push(chat_id, Keyword.get(opts, :caption, ""), sender_id, record, %{
          "push_kind" => "media",
          "file" => Path.basename(file_path),
          "message_id" => sent_message_id(result)
        })

        ok

      other ->
        other
    end
  end

  defp sent_message_id(%{message_id: id}) when is_integer(id), do: id
  defp sent_message_id(%{"message_id" => id}) when is_integer(id), do: id
  defp sent_message_id(_), do: nil

  defp attempt_media_send(chat_id, file_path, sender_id, opts, [delay | rest]) do
    if delay > 0, do: :timer.sleep(delay)

    case safe_media_send(chat_id, file_path, opts) do
      {:ok, result} ->
        Audit.log(@channel, "media_out", %{
          sender: sender_id,
          file: Path.basename(file_path),
          caption_len: String.length(Keyword.get(opts, :caption, ""))
        })

        {:ok, result}

      {:error, reason} when rest == [] ->
        Logger.error("[telegram] media send failed permanently: #{inspect(reason)}")

        Audit.log(@channel, "media_dropped", %{
          sender: sender_id,
          file: Path.basename(file_path),
          reason: inspect(reason) |> String.slice(0, 120)
        })

        {:error, reason}

      {:error, reason} ->
        Logger.warning(
          "[telegram] media send failed (#{inspect(reason)}), " <>
            "retrying in #{hd(rest)}ms (#{length(rest)} attempts left)"
        )

        attempt_media_send(chat_id, file_path, sender_id, opts, rest)
    end
  end

  defp safe_media_send(chat_id, file_path, opts) do
    send_media_fn = Application.get_env(:crane, :telegram_send_media_fn)

    if send_media_fn do
      case send_media_fn.(chat_id, file_path, opts) do
        {:ok, _} = ok -> ok
        {:error, _} = err -> err
        other -> {:error, {:unexpected_send_result, other}}
      end
    else
      Media.send_auto(chat_id, file_path, opts)
    end
  rescue
    e -> {:error, e}
  end

  defp start_typing(nil), do: nil

  defp start_typing(chat_id) do
    parent = self()

    spawn(fn ->
      ref = Process.monitor(parent)
      typing_loop(chat_id, ref)
    end)
  end

  defp typing_loop(chat_id, ref) do
    send_typing_action(chat_id)

    receive do
      :stop -> :ok
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      typing_refresh_ms() -> typing_loop(chat_id, ref)
    end
  end

  defp stop_typing(nil), do: :ok
  defp stop_typing(pid), do: send(pid, :stop)

  defp send_typing_action(chat_id) do
    action_fn = Application.get_env(:crane, :telegram_chat_action_fn, &default_chat_action/1)

    try do
      action_fn.(chat_id)
    rescue
      e -> Logger.debug("[telegram] sendChatAction failed: #{Exception.message(e)}")
    catch
      kind, reason ->
        Logger.debug("[telegram] sendChatAction failed: #{inspect({kind, reason})}")
    end
  end

  defp default_chat_action(chat_id) do
    if broker_managed?() do
      broker_send("sendChatAction", %{"chat_id" => chat_id, "action" => "typing"})
    else
      ExGram.send_chat_action(chat_id, "typing", bot: @bot_name)
    end
  end

  defp typing_refresh_ms,
    do: Application.get_env(:crane, :telegram_typing_refresh_ms, @typing_refresh_ms)

  defp send_retry_backoff,
    do: Application.get_env(:crane, :telegram_send_retry_backoff_ms, @send_retry_backoff_ms)

  defp media_tags(msg) do
    [:photo, :document, :voice, :audio, :video, :video_note, :sticker]
    |> Enum.filter(fn k -> Map.get(msg, k) not in [nil, []] end)
    |> Enum.map(&to_string/1)
  end

  defp shape_tag(tuple) when is_tuple(tuple), do: tuple |> elem(0) |> to_string()
  defp shape_tag(other), do: other |> inspect() |> String.slice(0, 40)

  defp legacy_process_and_reply(text, sender_id, chat_id) do
    %{max_steps: max_steps} = Crane.ResourceBudget.assign(@actor_id, @max_steps)

    case JobQueue.enqueue(
           "llm_react",
           %{"goal" => text, "max_steps" => max_steps, "channel" => job_channel(sender_id)},
           handler: Crane.Jobs.LlmReact,
           max_steps: max_steps
         ) do
      {:ok, job_id} ->
        Audit.log(@channel, "job_dispatched", %{sender: sender_id, job_id: job_id, legacy: true})
        reply = wait_for_result(job_id, chat_id, sender_id)

        Audit.log(@channel, "message_out", %{
          sender: sender_id,
          job_id: job_id,
          len: String.length(reply)
        })

        push_reply(chat_id, reply, sender_id, record: false)

      {:error, reason} ->
        Logger.error(
          "[telegram] failed to enqueue job for #{inspect(sender_id)}: #{inspect(reason)}"
        )

        Audit.log(@channel, "job_enqueue_failed", %{sender: sender_id, reason: inspect(reason)})
        :ok
    end
  end

  defp wait_for_result(job_id, chat_id, sender_id) do
    Intake.wait_for_result(job_id,
      job_class: :interactive,
      progress_fn: fn text -> push_reply(chat_id, text, sender_id, record: false) end,
      channel: @channel
    )
  end
end
