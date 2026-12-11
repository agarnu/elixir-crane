# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SenderAllowlist do
  @moduledoc """
  Decides whether an inbound sender on a named channel is allowed to act. Allowed senders come
  from comma-separated environment variables per channel, and some channels also have a
  separate operator list. Labeled channels accept label:secret entries, and the label is used
  for identification. Matching uses constant-time comparison against raw entries and against
  SHA-256 hex digests, and malformed digests are ignored.
  - allowed?/2 checks a sender id against raw and hashed entries for a channel
  - identify/2 returns the label of a matching labeled entry
  - operator?/2 checks operator membership on top of allowed?/2
  - parse/2 splits a label:secret entry
  - warn_malformed_hashes/0 logs invalid hash entries
  """

  require Logger

  @channel_env %{
    "telegram" => "CRANE_TELEGRAM_ALLOWED_IDS",
    "mcp" => "CRANE_MCP_ALLOWED_TOKENS",
    "tasks" => "CRANE_TASKS_ALLOWED_TOKENS",
    "engineer" => "CRANE_ENGINEER_ALLOWED_TOKENS",
    "operator" => "CRANE_OPERATOR_ALLOWED_TOKENS"
  }
  @operator_env %{
    "telegram" => "CRANE_TELEGRAM_OPERATOR_IDS"
  }
  @labeled_channels ~w(tasks)
  @label_re ~r/\A[a-z0-9][a-z0-9_-]*\z/
  @hash_env %{
    "engineer" => "CRANE_ENGINEER_ALLOWED_TOKEN_SHA256",
    "operator" => "CRANE_OPERATOR_ALLOWED_TOKEN_SHA256"
  }

  @sha256_hex_re ~r/\A[0-9a-f]{64}\z/

  @spec allowed?(String.t(), String.t() | integer()) :: boolean()
  def allowed?(channel, sender_id) do
    presented = to_string(sender_id)
    raw_match?(channel, presented) or hash_match?(channel, presented)
  end

  defp raw_match?(channel, presented) do
    channel
    |> entries()
    |> Enum.any?(fn entry -> Plug.Crypto.secure_compare(secret_of(channel, entry), presented) end)
  end

  defp hash_match?(channel, presented) do
    case hash_entries(channel) do
      [] ->
        false

      hashes ->
        digest = :crypto.hash(:sha256, presented) |> Base.encode16(case: :lower)
        Enum.any?(hashes, &Plug.Crypto.secure_compare(&1, digest))
    end
  end

  @spec hash_env(String.t()) :: String.t() | nil
  def hash_env(channel), do: Map.get(@hash_env, channel)

  @spec warn_malformed_hashes() :: :ok
  def warn_malformed_hashes do
    for {channel, env_var} <- @hash_env,
        {entry, idx} <- Enum.with_index(env_entries(env_var), 1),
        not Regex.match?(@sha256_hex_re, entry) do
      Logger.warning(
        "[sender_allowlist] #{env_var} entry #{idx} is not 64 lowercase hex " <>
          "characters; ignored (channel #{channel} hash-at-rest)"
      )
    end

    :ok
  end

  @spec identify(String.t(), String.t() | integer()) :: String.t() | nil
  def identify(channel, sender_id) do
    presented = to_string(sender_id)

    channel
    |> entries()
    |> Enum.find_value(fn entry ->
      case parse(channel, entry) do
        {label, ^presented} -> label
        _ -> nil
      end
    end)
  end

  @spec operator?(String.t(), String.t() | integer() | nil) :: boolean()
  def operator?(channel, sender_id) do
    case Map.fetch(@operator_env, channel) do
      {:ok, env_var} ->
        allowed?(channel, sender_id) and to_string(sender_id) in env_entries(env_var)

      :error ->
        false
    end
  end

  @spec operator_env(String.t()) :: String.t() | nil
  def operator_env(channel), do: Map.get(@operator_env, channel)

  @spec parse(String.t(), String.t()) :: {String.t() | nil, String.t()}
  def parse(channel, entry) when is_binary(entry) do
    with true <- channel in @labeled_channels,
         [label, secret] when secret != "" <- String.split(entry, ":", parts: 2),
         true <- Regex.match?(@label_re, label) do
      {label, secret}
    else
      _ -> {nil, entry}
    end
  end

  @spec labeled_channels() :: [String.t()]
  def labeled_channels, do: @labeled_channels

  defp secret_of(channel, entry), do: channel |> parse(entry) |> elem(1)

  defp entries(channel) do
    case Map.fetch(@channel_env, channel) do
      {:ok, env_var} -> env_entries(env_var)
      :error -> []
    end
  end

  defp hash_entries(channel) do
    case Map.fetch(@hash_env, channel) do
      {:ok, env_var} -> env_var |> env_entries() |> Enum.filter(&Regex.match?(@sha256_hex_re, &1))
      :error -> []
    end
  end

  defp env_entries(env_var) do
    System.get_env(env_var, "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
