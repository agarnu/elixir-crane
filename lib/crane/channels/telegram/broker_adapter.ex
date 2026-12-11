# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Telegram.BrokerAdapter do
  @moduledoc """
  This module is an ExGram adapter that sends Telegram Bot API calls through
  Crane.SecretsBroker instead of making HTTP requests itself. It uses a placeholder token in
  place of a real one, which is managed by the broker. It turns ExGram request bodies into
  JSON or base64-encoded multipart payloads, applies per-method timeouts (long polling for
  getUpdates adds a grace period, and uploads get a longer limit), and decodes broker replies
  into ExGram results or errors. After a failed getUpdates call it sleeps for a configurable
  backoff. File read and encoding exceptions are caught and returned as adapter errors.
  - placeholder_token/0 returns the placeholder string used in place of a bot token.
  - enabled?/0 reports whether the telegram_broker_managed application setting is true.
  - request/4 is the ExGram.Adapter callback that sends a method call and returns its decoded
    result.
  - The telegram_broker_poll_backoff_ms application setting controls the sleep after a failed
    getUpdates call.
  """

  @behaviour ExGram.Adapter
  @placeholder "broker-managed"

  @default_timeout_ms 60_000
  @upload_timeout_ms 120_000
  @poll_grace_ms 15_000
  @default_poll_backoff_ms 5_000

  @spec placeholder_token() :: String.t()
  def placeholder_token, do: @placeholder

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :telegram_broker_managed, false) == true

  @impl ExGram.Adapter
  def request(_http_method, path, body, _opts) do
    method = path |> String.split("/") |> List.last()

    result =
      case body do
        {:multipart, parts} -> upload(method, parts)
        body when is_map(body) -> send_json(method, body)
      end

    reply =
      case result do
        {:ok, status, raw} ->
          decode(status, raw)

        {:error, reason} ->
          {:error,
           %ExGram.Error{code: :broker_error, message: "secrets broker: #{inspect(reason)}"}}
      end

    with {:error, _} <- reply, "getUpdates" <- method, do: Process.sleep(poll_backoff_ms())
    reply
  rescue
    e in [File.Error, Jason.EncodeError, Protocol.UndefinedError, ArgumentError] ->
      {:error, %ExGram.Error{code: :broker_adapter, message: Exception.message(e)}}
  end

  defp send_json(method, body) do
    args = Map.new(body, fn {k, v} -> {to_string(k), ExGram.Adapter.encode(v)} end)
    Crane.SecretsBroker.telegram_send(method, args, timeout_ms: json_timeout(method, args))
  end

  defp json_timeout("getUpdates", %{"timeout" => secs}) when is_integer(secs),
    do: secs * 1000 + @poll_grace_ms

  defp json_timeout(_method, _args), do: @default_timeout_ms

  defp upload(method, parts) do
    {files, fields} =
      Enum.reduce(parts, {[], %{}}, fn
        {:file, name, path}, {files, fields} ->
          {[file_part(name, Path.basename(path), File.read!(path)) | files], fields}

        {:file_content, name, content, filename}, {files, fields} ->
          {[file_part(name, filename, IO.iodata_to_binary(content)) | files], fields}

        {name, value}, {files, fields} ->
          {files, Map.put(fields, to_string(name), to_string(value))}
      end)

    Crane.SecretsBroker.telegram_upload(method, fields, Enum.reverse(files),
      timeout_ms: @upload_timeout_ms
    )
  end

  defp file_part(name, filename, bytes) do
    %{
      "field" => to_string(name),
      "filename" => to_string(filename),
      "content_b64" => Base.encode64(bytes)
    }
  end

  defp decode(status, raw) do
    case ExGram.Encoder.decode(raw, keys: :atoms) do
      {:ok, %{ok: true, result: result}} when status in 200..299 ->
        {:ok, result}

      {:ok, %{ok: false, description: description, error_code: code} = body} ->
        {:error,
         %ExGram.Error{
           code: code,
           message: description,
           metadata: %{parameters: error_parameters(body)}
         }}

      {:ok, other} ->
        {:error,
         %ExGram.Error{code: :response_status_not_match, message: ExGram.Adapter.encode(other)}}

      {:error, _} ->
        {:error,
         %ExGram.Error{
           code: :response_status_not_match,
           message: "undecodable reply (HTTP #{status})"
         }}
    end
  end

  defp error_parameters(%{parameters: parameters}) do
    case ExGram.Cast.cast(parameters, {:array, ExGram.Model.ResponseParameters}) do
      {:ok, parameters} -> parameters
      _ -> []
    end
  end

  defp error_parameters(_), do: []

  defp poll_backoff_ms,
    do: Application.get_env(:crane, :telegram_broker_poll_backoff_ms, @default_poll_backoff_ms)
end
