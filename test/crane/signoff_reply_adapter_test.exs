# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SignoffReplyAdapterTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Mandate.Petition
  alias ExGram.Model.{Chat, Message, Update, User}

  @sender 515_151
  @reply_within 15_000

  setup context do
    dir = Path.join(System.tmp_dir!(), "signoff-adapter-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    env_keys = [
      :conversation_history_path,
      :conversation_memory,
      :conversation_memory_channels,
      :telegram_send_fn,
      :telegram_intake_opts,
      :telegram_chat_action_fn
    ]

    prev_env = for k <- env_keys, do: {k, Application.fetch_env(:crane, k)}

    prev_os =
      for k <- ~w(CRANE_TELEGRAM_ALLOWED_IDS CRANE_TELEGRAM_OPERATOR_IDS),
          do: {k, System.get_env(k)}

    System.put_env("CRANE_TELEGRAM_ALLOWED_IDS", to_string(@sender))
    System.put_env("CRANE_TELEGRAM_OPERATOR_IDS", to_string(@sender))
    Application.put_env(:crane, :conversation_history_path, dir)
    Application.put_env(:crane, :conversation_memory, true)
    Application.put_env(:crane, :conversation_memory_channels, ["telegram", "engineer"])
    Application.put_env(:crane, :telegram_chat_action_fn, fn _ -> {:ok, true} end)

    test_pid = self()
    counter = :counters.new(1, [])

    Application.put_env(:crane, :telegram_send_fn, fn chat_id, text ->
      :counters.add(counter, 1, 1)
      mid = 600 + :counters.get(counter, 1)
      send(test_pid, {:sent, chat_id, mid, text})
      {:ok, %{message_id: mid}}
    end)

    Application.put_env(:crane, :telegram_intake_opts,
      enqueue_fn: fn goal, _payload ->
        send(test_pid, {:intake, goal})
        {:ok, "job-x"}
      end,
      wait_fn: fn _ -> "model reply" end
    )

    on_exit(fn ->
      File.rm_rf(dir)

      Enum.each(prev_env, fn
        {k, {:ok, v}} -> Application.put_env(:crane, k, v)
        {k, :error} -> Application.delete_env(:crane, k)
      end)

      Enum.each(prev_os, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    start_supervised!({ExGram, []})
    start_supervised!(ExGram.Adapter.Test)
    {bot_name, _} = ExGram.Test.start_bot(context, Crane.Channels.Telegram)
    {:ok, bot: bot_name}
  end

  defp update(id, text, reply_to) do
    %Update{
      update_id: id,
      message: %Message{
        message_id: id,
        date: 0,
        text: text,
        chat: %Chat{id: @sender, type: "private"},
        from: %User{id: @sender, is_bot: false, first_name: "A"},
        reply_to_message:
          reply_to &&
            %Message{message_id: reply_to, date: 0, chat: %Chat{id: @sender, type: "private"}}
      }
    }
  end

  defp open_petition do
    command = "ls /data/adapter-#{System.unique_integer([:positive])}"

    {:ok, opened} =
      Petition.open("engineer", "shell_exec", %{"command" => command}, rationale: "adapter replay")

    on_exit(fn ->
      Petition.withdraw(opened.pipeline, "engineer", self_only: true, reason: "test cleanup")
    end)

    assert_receive {:sent, @sender, _explain_mid, _}
    assert_receive {:sent, @sender, decision_mid, decision}
    assert decision =~ "Reply to THIS message"
    {opened.pipeline, decision_mid}
  end

  test "a 👍 reply to the request is enacted by the channel, without a model turn", %{bot: bot} do
    {id, decision_mid} = open_petition()

    ExGram.Updates.Test.push_update(bot, update(9001, "👍", decision_mid))

    assert_receive {:sent, @sender, _, ack}, @reply_within
    assert ack =~ "✅ Approved"
    assert ack =~ id
    assert %Pipeline{status: :passed} = PipelineServer.get(PipelineServer, id)
    refute_received {:intake, _}
  end

  test "control: a question in reply to the request reaches the model, told which petition", %{
    bot: bot
  } do
    {id, decision_mid} = open_petition()

    ExGram.Updates.Test.push_update(bot, update(9002, "what would this list?", decision_mid))

    assert_receive {:intake, goal}, @reply_within
    assert goal =~ Crane.Mandate.Proposal.question_marker(id) <> "what would this list?"
    assert %Pipeline{status: :open} = PipelineServer.get(PipelineServer, id)
  end
end
