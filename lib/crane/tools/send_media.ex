# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.SendMedia do
  @moduledoc """
  Sends a local file back to the requester of the current job, exposed to the reasoning loop
  as a tool. It checks that the path names an existing regular file, appends an outbound_media
  event to the job's event stream, and delivers through the media callback registered for the
  job's conversation. If no callback is registered, delivery falls through to the standing
  media channel, which may refuse the send under conversation rules such as probe, mentor,
  fork continuation, switched-off mode, or hourly cap. Refused and failed sends are still
  recorded and returned with sent set to false, and every attempt is written to the deliveries
  store with its destination, path, caption, and any receipt message id.
  - execute/1 requires file_path and the injected __job_id__; caption is optional.
  - The route is resolved by job first, then by channel and conversation; otherwise it goes to
    StandingMedia.deliver/3.
  - Declined or failed sends return {:ok, ...} with sent: false and an explanatory note, not
    an error tuple.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:media_out, :filesystem_read, :eventlog_append],
      effect: {:external, identity: ["file_path"], confirm: "sent"},
      receipt: ["message_id"],
      refutes: [{["sent"], false, "the send was declined: nothing was delivered"}],
      note:
        "destination is bounded by media_fn / StandingMedia; with no media_fn registered it falls through to StandingMedia, which is why it is a cross-channel bridge on mcp"
    )
  end

  alias Crane.Channels.MediaCallbacks
  alias Crane.Channels.StandingMedia
  require Logger

  @impl true
  def describe do
    %{
      name: "send_media",
      capabilities: [
        "media-delivery",
        "send-file-to-requester",
        "deliver-image",
        "share-document"
      ],
      description:
        "Send a file (image or document) back to the requester through the " <>
          "originating channel. The file must exist on the local filesystem. " <>
          "Use after generating or processing a file that the requester should receive. " <>
          "Images (jpg/png/gif/webp) are sent as photos; other files as documents.",
      params: [
        %{
          name: "file_path",
          type: "string",
          required: true,
          description: "absolute path to the file to send",
          default: nil
        },
        %{
          name: "caption",
          type: "string",
          required: false,
          description:
            "What the recipient should know that they cannot see for themselves: what this file is " <>
              "for, and what your tool results say about it (max 1024 chars). " <>
              "Do not describe how an image looks unless a tool result told you.",
          default: ""
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "file_path" => file_path} = params)
      when is_binary(file_path) do
    caption = params["caption"] || ""

    with :ok <- validate_file(file_path) do
      Crane.EventLog.append("job:#{job_id}", "outbound_media", %{
        path: file_path,
        caption: caption,
        basename: Path.basename(file_path)
      })

      media_route(job_id)
      |> deliver(job_id, file_path, caption)
    end
  end

  def execute(%{"file_path" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required param: file_path (string)"}

  defp deliver(route, job_id, file_path, caption) do
    case route do
      {:ok, media_fn} ->
        case safe_send(media_fn, file_path, caption) do
          {:ok, receipt} ->
            note_delivered(job_id, "conversation", receipt[:message_id], file_path, caption)

            {:ok,
             %{sent: true, recorded: true, path: file_path, destination: "conversation"}
             |> Map.merge(receipt)}

          {:error, reason} ->
            Logger.warning(
              "[send_media] channel send failed (recorded anyway): #{inspect(reason) |> String.slice(0, 120)}"
            )

            {:ok,
             %{
               sent: false,
               recorded: true,
               path: file_path,
               note: "channel send failed: #{inspect(reason) |> String.slice(0, 80)}"
             }}
        end

      :not_found ->
        standing_send(job_id, file_path, caption)
    end
  end

  defp note_delivered(job_id, destination, message_id, file_path, caption) do
    {origin_channel, conversation_id} =
      case conversation_of(job_id) do
        {channel, conv} -> {channel, conv}
        _ -> {nil, nil}
      end

    Crane.Deliveries.record(%{
      job_id: job_id,
      destination: destination,
      message_id: message_id,
      path: file_path,
      caption: caption,
      origin_channel: origin_channel,
      conversation_id: conversation_id,
      source: "send_media"
    })
  end

  defp standing_send(job_id, file_path, caption) do
    refusal = conversation_refusal(job_id)

    declined_or_sent =
      cond do
        refusal != nil ->
          {:error, refusal}

        fork_continuation?(job_id) ->
          {:error, :fork_continuation}

        true ->
          StandingMedia.deliver(file_path, caption, push_origin(job_id))
      end

    case declined_or_sent do
      {:ok, meta} ->
        note_delivered(job_id, "standing", meta[:message_id], file_path, caption)

        {:ok,
         %{
           sent: true,
           recorded: true,
           path: file_path,
           destination: "standing",
           message_id: meta[:message_id]
         }}

      {:error, reason} ->
        Logger.info(
          "[send_media] standing delivery declined (#{inspect(reason) |> String.slice(0, 80)})"
        )

        {:ok,
         %{
           sent: false,
           recorded: true,
           path: file_path,
           note: standing_note(reason)
         }}
    end
  end

  defp push_origin(job_id) do
    meta =
      try do
        Crane.ContextBuffer.get_job_meta(job_id) || %{}
      rescue
        e ->
          Crane.FailSoft.record("send_media.push_origin", e)
          %{}
      catch
        :exit, reason ->
          Crane.FailSoft.record("send_media.push_origin", {:exit, reason})
          %{}
      end

    if is_binary(meta[:channel]),
      do: %{"job_id" => job_id, "channel" => meta[:channel]},
      else: %{"job_id" => job_id}
  end

  defp standing_note(:mode_off),
    do: "standing media delivery is switched off — event recorded to job stream"

  defp standing_note(:hourly_cap_reached),
    do: "standing media hourly cap reached — event recorded, file not sent"

  defp standing_note(:no_allowlisted_sender),
    do: "no standing destination configured (CRANE_TELEGRAM_ALLOWED_IDS empty) — event recorded"

  defp standing_note(:fork_continuation),
    do:
      "this job is a phase-fork continuation of a delegated sub-job: it has no delivery route of its " <>
        "own and the standing destination is refused to it — the file is recorded; name it in " <>
        "your done result so the scope's merge offer carries it. Do not retry."

  defp standing_note(:probe_conversation),
    do:
      "probe conversation — standing delivery refused (it reaches the operator's real chat); " <>
        "event recorded, file not sent"

  defp standing_note(:mentor_conversation),
    do:
      "mentoring conversation — standing delivery refused (it reaches the operator's real chat); " <>
        "event recorded, file not sent. Name the file's path in your reply instead."

  defp standing_note(reason),
    do: "standing delivery failed: #{inspect(reason) |> String.slice(0, 100)} — event recorded"

  defp validate_file(path) do
    case File.stat(path) do
      {:ok, %{type: :regular}} ->
        :ok

      {:ok, %{type: type}} ->
        {:error, :schema, "#{path} is a #{type}, not a regular file"}

      {:error, :enoent} ->
        {:error, :schema,
         Crane.Tool.PathResolution.message("file not found: #{path}", path)}

      {:error, reason} ->
        {:error, :execution, "cannot access #{path}: #{inspect(reason)}"}
    end
  end

  defp conversation_refusal(job_id) do
    alias Crane.Context.Provenance

    conv = Provenance.conversation_id(job_id)

    cond do
      Provenance.conversation_scope(conv) == "probe" and not Provenance.delivery_opt_in?(conv) ->
        :probe_conversation

      Provenance.conversation_scope(conv) == "mentor" or Provenance.scope(job_id) == "mentor" ->
        :mentor_conversation

      true ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp fork_continuation?(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{fork_of: origin, fork_lineage: "subjob"} when is_binary(origin) -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp media_route(job_id) do
    with :not_found <- MediaCallbacks.lookup(job_id),
         {channel, conversation_id} <- conversation_of(job_id) do
      MediaCallbacks.lookup_conversation(channel, conversation_id)
    else
      {:ok, _} = found -> found
      _ -> :not_found
    end
  end

  defp conversation_of(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{channel: channel, conversation_id: conv} when is_binary(channel) and not is_nil(conv) ->
        {channel, conv}

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_send(media_fn, file_path, caption) do
    case media_fn.(file_path, caption) do
      :ok -> {:ok, %{}}
      {:ok, message} -> {:ok, receipt_of(message)}
      :error -> {:error, :send_failed}
      {:error, _} = err -> err
      other -> {:error, {:unexpected_result, other}}
    end
  rescue
    e ->
      {:error, {:send_exception, Exception.message(e)}}
  end

  defp receipt_of(%{message_id: id}) when is_integer(id), do: %{message_id: id}
  defp receipt_of(%{"message_id" => id}) when is_integer(id), do: %{message_id: id}
  defp receipt_of(_), do: %{}
end
