# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.TelegramReplyPartsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Channels.Telegram

  defp unmark(p), do: String.replace(p, ~r/^\(\d+\/\d+\) /, "")

  test "a reply that fits is sent as it is, unmarked" do
    assert Telegram.reply_parts("short answer") == ["short answer"]
    fits = String.duplicate("a", 3_900)
    assert Telegram.reply_parts(fits) == [fits]
  end

  test "a long reply is sent whole, in numbered parts that each fit, split at paragraph breaks" do
    paras = for i <- 1..30, do: "Paragraph #{i}. " <> String.trim(String.duplicate("word ", 60))
    text = Enum.join(paras, "\n\n")
    assert String.length(text) > 3_900

    parts = Telegram.reply_parts(text)
    n = length(parts)
    assert n > 1
    assert Enum.all?(parts, &(String.length(&1) <= 4_096))

    parts
    |> Enum.with_index(1)
    |> Enum.each(fn {p, i} -> assert String.starts_with?(p, "(#{i}/#{n}) ") end)

    assert parts |> Enum.map(&unmark/1) |> Enum.join("\n\n") == text
    assert Enum.all?(parts, &String.ends_with?(&1, "word"))
  end

  test "text with no break at all is still sent whole, cut hard only where it must be" do
    text = String.duplicate("x", 9_000)
    parts = Telegram.reply_parts(text)
    assert length(parts) == 3
    assert parts |> Enum.map(&unmark/1) |> Enum.join() == text
  end
end
