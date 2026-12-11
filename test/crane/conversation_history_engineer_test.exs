# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ConversationHistoryEngineerTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Channels.ConversationHistory, as: CH

  setup do
    prev = Application.fetch_env(:crane, :conversation_memory_channels)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:crane, :conversation_memory_channels, v)
        :error -> Application.delete_env(:crane, :conversation_memory_channels)
      end
    end)

    :ok
  end

  test "telegram and engineer are the default memory channels; mcp is not" do
    Application.delete_env(:crane, :conversation_memory_channels)
    assert "telegram" in CH.memory_channels()
    assert "engineer" in CH.memory_channels()
    refute "mcp" in CH.memory_channels()
  end

  test "an explicit channel list overrides the default (positive control)" do
    Application.put_env(:crane, :conversation_memory_channels, ["telegram"])
    refute "engineer" in CH.memory_channels()
  end

  test "the engineer endpoint's constant sender threads every message under one key" do
    payload = %{channel: "engineer", sender_id: "engineer", actor_id: "engineer"}
    assert Crane.Channels.Intake.conversation_id(payload) == "engineer"
    assert CH.key("engineer", "engineer") == "conv-engineer-engineer"
  end
end
