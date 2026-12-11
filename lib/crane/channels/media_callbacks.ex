# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.MediaCallbacks do
  @moduledoc """
  This module keeps an in-memory registry of media callback functions in a named, public ETS
  table. Callbacks are keyed either by a job id or by a pair of channel and conversation id,
  where the conversation id is normalized to a string. The table is created on first use, and
  register or lookup calls with arguments that do not match the guards are ignored or return
  not found. The module stores and retrieves the callbacks but does not invoke them.
  - init_table/0 creates the backing table if it does not exist.
  - register/2, lookup/1 and unregister/1 manage callbacks keyed by job id.
  - register_conversation/3, lookup_conversation/2 and unregister_conversation/2 manage
    callbacks keyed by channel and conversation id.
  """

  @table :crane_media_callbacks

  @spec init_table() :: :ok
  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec register_conversation(String.t() | nil, term(), function() | nil) :: :ok
  def register_conversation(channel, conversation_id, media_fn)
      when is_binary(channel) and not is_nil(conversation_id) and is_function(media_fn, 2) do
    ensure_table()
    :ets.insert(@table, {conversation_key(channel, conversation_id), media_fn})
    :ok
  end

  def register_conversation(_channel, _conversation_id, _media_fn), do: :ok

  @spec lookup_conversation(String.t() | nil, term()) :: {:ok, function()} | :not_found
  def lookup_conversation(channel, conversation_id)
      when is_binary(channel) and not is_nil(conversation_id) do
    ensure_table()
    key = conversation_key(channel, conversation_id)

    case :ets.lookup(@table, key) do
      [{^key, media_fn}] -> {:ok, media_fn}
      [] -> :not_found
    end
  end

  def lookup_conversation(_channel, _conversation_id), do: :not_found

  @spec unregister_conversation(String.t(), term()) :: :ok
  def unregister_conversation(channel, conversation_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, conversation_key(channel, conversation_id))
    end

    :ok
  end

  defp conversation_key(channel, conversation_id),
    do: {:conversation, channel, to_string(conversation_id)}

  @spec register(String.t(), function()) :: :ok
  def register(job_id, media_fn) when is_binary(job_id) and is_function(media_fn, 2) do
    ensure_table()
    :ets.insert(@table, {job_id, media_fn})
    :ok
  end

  @spec lookup(String.t()) :: {:ok, function()} | :not_found
  def lookup(job_id) when is_binary(job_id) do
    ensure_table()

    case :ets.lookup(@table, job_id) do
      [{^job_id, media_fn}] -> {:ok, media_fn}
      [] -> :not_found
    end
  end

  @spec unregister(String.t()) :: :ok
  def unregister(job_id) when is_binary(job_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, job_id)
    end

    :ok
  end
end
