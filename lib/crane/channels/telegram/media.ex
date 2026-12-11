# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Telegram.Media do
  @moduledoc """
  Handles media attachments for the chat channel in both directions. Incoming messages are
  scanned for photos and documents, which are downloaded under a size limit and timeout into a
  per-channel inbox directory with sanitized file names, while other media kinds are recorded
  as unsupported. Downloads go through an injectable fetch function, the secrets broker when
  enabled, or a direct HTTP request, and failures are logged with bot URLs redacted. Outbound
  files are checked against size limits and sent as photos or documents, with oversized photos
  switched to document sending.
  - extract/1: lists attachments in an incoming message and marks unsupported media
  - download/3: fetches an attachment into the inbox and returns its local path and metadata
  - send_photo/3 and send_document/3: send a local file after an outbound size check
  - send_auto/3: chooses photo or document by file extension
  """

  require Logger

  @max_file_bytes 10 * 1024 * 1024
  @download_timeout_ms 60_000
  @max_photo_bytes 10 * 1024 * 1024
  @photo_as_document_threshold 2 * 1024 * 1024
  @max_document_bytes 50 * 1024 * 1024
  @bot_name :crane_telegram_bot

  @spec extract(map()) :: [map()]
  def extract(msg) do
    photo = largest_photo(Map.get(msg, :photo))
    doc = Map.get(msg, :document)

    supported =
      Enum.reject(
        [
          photo &&
            %{kind: :photo, file_id: Map.get(photo, :file_id), mime: "image/jpeg", filename: nil},
          doc &&
            %{
              kind: :document,
              file_id: Map.get(doc, :file_id),
              mime: Map.get(doc, :mime_type),
              filename: Map.get(doc, :file_name)
            }
        ],
        &is_nil/1
      )

    unsupported =
      [
        {Map.get(msg, :voice), "a voice message"},
        {Map.get(msg, :audio), "an audio file"},
        {Map.get(msg, :video), "a video"},
        {Map.get(msg, :video_note), "a video note"},
        {Map.get(msg, :sticker), "a sticker"}
      ]
      |> Enum.filter(fn {field, _} -> field != nil end)
      |> Enum.map(fn {_, note} -> unsupported(note) end)

    supported ++ unsupported
  end

  @spec download(map(), String.t(), keyword()) :: map()
  def download(attachment, channel, opts \\ [])

  def download(%{kind: :unsupported} = att, _channel, _opts), do: att

  def download(%{kind: kind, file_id: file_id} = att, channel, opts) do
    get_file_fn = Keyword.get(opts, :get_file_fn, &default_get_file/1)
    fetch_fn = Keyword.get(opts, :fetch_fn)

    with {:ok, info} <- get_file_fn.(file_id),
         :ok <- check_size(Map.get(info, :file_size)),
         {:ok, remote_path} <- fetch_remote_path(info),
         {:ok, bytes} <- fetch_bytes(remote_path, fetch_fn),
         {:ok, local_path} <- write_inbox(channel, att, remote_path, bytes) do
      %{
        kind: kind,
        path: local_path,
        mime: att[:mime],
        filename: att[:filename] || Path.basename(local_path)
      }
    else
      {:error, reason} ->
        Logger.warning(
          "[telegram/media] download failed for #{kind}: #{reason |> inspect() |> Crane.LogRedaction.redact_bot_url()}"
        )

        unsupported("#{kind} (download failed: #{safe_reason(reason)})")
    end
  end

  defp default_get_file(file_id) do
    case ExGram.get_file(file_id) do
      {:ok, file} ->
        {:ok, %{file_path: Map.get(file, :file_path), file_size: Map.get(file, :file_size)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp default_fetch(url) do
    request = {String.to_charlist(url), []}
    http_opts = [timeout: @download_timeout_ms, connect_timeout: 10_000]

    case :httpc.request(:get, request, http_opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _headers, body}} -> {:ok, body}
      {:ok, {{_, status, _}, _headers, _body}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp file_url(remote_path) do
    token = Application.get_env(:ex_gram, :token, "")
    "https://api.telegram.org/file/bot#{token}/#{remote_path}"
  end

  defp fetch_bytes(remote_path, fetch_fn) when is_function(fetch_fn, 1),
    do: fetch_fn.(file_url(remote_path))

  defp fetch_bytes(remote_path, nil) do
    if Crane.Channels.Telegram.BrokerAdapter.enabled?(),
      do: broker_fetch(remote_path),
      else: default_fetch(file_url(remote_path))
  end

  defp broker_fetch(remote_path) do
    case Crane.SecretsBroker.telegram_file(remote_path, timeout_ms: @download_timeout_ms) do
      {:ok, %{"status" => status, "content_b64" => b64}} when status in 200..299 ->
        case Base.decode64(b64) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :undecodable_broker_file}
        end

      {:ok, %{"status" => status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_size(nil), do: :ok
  defp check_size(size) when is_integer(size) and size <= @max_file_bytes, do: :ok
  defp check_size(size), do: {:error, {:too_large, size}}

  defp fetch_remote_path(%{file_path: p}) when is_binary(p) and p != "", do: {:ok, p}
  defp fetch_remote_path(_), do: {:error, :no_file_path}

  defp write_inbox(channel, att, remote_path, bytes) do
    dir = Path.join(inbox_root(), channel)

    with :ok <- File.mkdir_p(dir) do
      name = sanitize(att[:filename] || Path.basename(remote_path))
      stamp = System.os_time(:millisecond)
      path = Path.join(dir, "#{stamp}-#{name}")

      case File.write(path, bytes) do
        :ok -> {:ok, path}
        {:error, reason} -> {:error, {:write_failed, reason}}
      end
    end
  end

  defp inbox_root do
    Application.get_env(:crane, :channel_inbox_path, "/tmp/crane-channel-inbox")
  end

  defp sanitize(name) do
    name
    |> Path.basename()
    |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
    |> String.slice(0, 100)
    |> case do
      "" -> "file"
      s -> s
    end
  end

  defp unsupported(note),
    do: %{kind: :unsupported, note: note, path: nil, mime: nil, filename: nil}

  defp largest_photo(nil), do: nil
  defp largest_photo([]), do: nil

  defp largest_photo(photos) when is_list(photos) do
    Enum.max_by(photos, fn p -> Map.get(p, :file_size) || 0 end, fn -> List.last(photos) end)
  end

  defp safe_reason(reason),
    do: reason |> inspect() |> Crane.LogRedaction.redact_bot_url() |> String.slice(0, 80)

  @image_extensions ~w(.jpg .jpeg .png .gif .webp .bmp)

  @spec send_photo(integer(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def send_photo(chat_id, file_path, opts \\ []) do
    caption = Keyword.get(opts, :caption, "")

    with {:ok, size} <- file_size(file_path),
         :ok <- check_outbound_size(size, :photo) do
      if size > @photo_as_document_threshold do
        Logger.info(
          "[telegram/media] photo #{byte_size_label(size)} exceeds threshold, sending as document"
        )

        send_document(chat_id, file_path, opts)
      else
        do_send_photo(chat_id, file_path, caption, opts)
      end
    end
  end

  @spec send_document(integer(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def send_document(chat_id, file_path, opts \\ []) do
    caption = Keyword.get(opts, :caption, "")

    with {:ok, size} <- file_size(file_path),
         :ok <- check_outbound_size(size, :document) do
      do_send_document(chat_id, file_path, caption, opts)
    end
  end

  @spec send_auto(integer(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def send_auto(chat_id, file_path, opts \\ []) do
    ext = file_path |> Path.extname() |> String.downcase()

    if ext in @image_extensions do
      send_photo(chat_id, file_path, opts)
    else
      send_document(chat_id, file_path, opts)
    end
  end

  defp do_send_photo(chat_id, file_path, caption, opts) do
    send_fn = Keyword.get(opts, :send_photo_fn, &default_send_photo/3)

    case send_fn.(chat_id, {:file, file_path}, caption: caption, bot: @bot_name) do
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
      other -> {:error, {:unexpected_send_result, other}}
    end
  rescue
    e -> {:error, e}
  end

  defp do_send_document(chat_id, file_path, caption, opts) do
    send_fn = Keyword.get(opts, :send_document_fn, &default_send_document/3)

    case send_fn.(chat_id, {:file, file_path}, caption: caption, bot: @bot_name) do
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
      other -> {:error, {:unexpected_send_result, other}}
    end
  rescue
    e -> {:error, e}
  end

  defp default_send_photo(chat_id, photo, kw_opts),
    do: ExGram.send_photo(chat_id, photo, kw_opts)

  defp default_send_document(chat_id, document, kw_opts),
    do: ExGram.send_document(chat_id, document, kw_opts)

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> {:ok, size}
      {:error, reason} -> {:error, {:file_not_found, path, reason}}
    end
  end

  defp check_outbound_size(size, :photo) when size > @max_photo_bytes,
    do: {:error, {:file_too_large, size, @max_photo_bytes}}

  defp check_outbound_size(size, :document) when size > @max_document_bytes,
    do: {:error, {:file_too_large, size, @max_document_bytes}}

  defp check_outbound_size(_size, _kind), do: :ok

  defp byte_size_label(bytes) when bytes > 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp byte_size_label(bytes),
    do: "#{Float.round(bytes / 1024, 1)} KB"
end
