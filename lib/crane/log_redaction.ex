# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LogRedaction do
  @moduledoc """
  This module keeps secrets out of log output. It adds primary logger filters that replace a
  chat bot token, or any caller-supplied secret, with a placeholder in log messages, and it
  passes events through unchanged when the secret is absent. It also provides helpers that
  mask the token segment of bot API URLs and format HTTP request and response log lines with
  that masking applied. The bot token filter is skipped when the broker adapter is enabled;
  otherwise the token is read from application configuration.
  - install/1 adds the bot token filter, and remove/0 removes it.
  - install_secret_filter/2 adds a filter under a given id that masks one secret.
  - redact_bot_url/1 replaces the path segment that follows "/bot" in a URL.
  - filter/2 and secret_filter/2 ignore events that do not contain the secret or that cannot
    be processed.
  """

  @filter_id :crane_telegram_token_redaction
  @redacted "<redacted-bot-token>"

  @spec install_telegram_token_filter() :: :ok
  def install_telegram_token_filter do
    if Crane.Channels.Telegram.BrokerAdapter.enabled?() do
      :ok
    else
      case Application.get_env(:ex_gram, :token) do
        token when is_binary(token) and token != "" -> install(token)
        _ -> :ok
      end
    end
  end

  @doc false
  def install(token) when is_binary(token) and token != "" do
    :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, token})
    :ok
  end

  @doc false
  def remove do
    :logger.remove_primary_filter(@filter_id)
    :ok
  end

  @doc false
  def filter(%{msg: {:string, chardata}} = event, token) do
    msg = IO.chardata_to_string(chardata)

    if String.contains?(msg, token) do
      %{event | msg: {:string, String.replace(msg, token, @redacted)}}
    else
      :ignore
    end
  rescue
    _ -> :ignore
  end

  def filter(_event, _token), do: :ignore

  @doc "Installs a logger filter, under `id`, that masks `secret` in every log message."
  @spec install_secret_filter(atom(), String.t()) :: :ok
  def install_secret_filter(id, secret) when is_atom(id) and is_binary(secret) and secret != "" do
    _ = :logger.remove_primary_filter(id)
    :ok = :logger.add_primary_filter(id, {&__MODULE__.secret_filter/2, secret})
  end

  @doc false
  def secret_filter(%{msg: msg} = event, secret) do
    text =
      case msg do
        {:string, chardata} -> IO.chardata_to_string(chardata)
        {:report, report} -> inspect(report, limit: :infinity, printable_limit: :infinity)
        {format, args} when is_list(args) -> IO.chardata_to_string(:io_lib.format(format, args))
      end

    if String.contains?(text, secret),
      do: %{event | msg: {:string, String.replace(text, secret, "<redacted>")}},
      else: :ignore
  rescue
    _ -> :ignore
  end

  def secret_filter(_event, _secret), do: :ignore

  @spec redact_bot_url(term) :: term
  def redact_bot_url(url) when is_binary(url),
    do: Regex.replace(~r{/bot[^/?#]+}, url, "/bot" <> @redacted)

  def redact_bot_url(other), do: other

  @spec tesla_log_format(Tesla.Env.t(), Tesla.Env.result(), integer) :: IO.chardata()
  def tesla_log_format(request, response, time) do
    status =
      case response do
        {:ok, env} -> to_string(env.status)
        {:error, reason} -> "error: " <> redact_bot_url(inspect(reason))
      end

    [
      request.method |> to_string() |> String.upcase(),
      " ",
      redact_bot_url(request.url),
      " -> ",
      status,
      " (",
      :io_lib.format("~.3f", [time / 1000]),
      " ms)"
    ]
  end
end
