# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.EngineerEndpoint do
  @moduledoc """
  This module is a Plug that exposes the engineer channel over HTTP. It returns 404 unless the
  engineer channel is enabled in application config, and it checks a Bearer token against the
  sender allowlist for that channel, auditing both allowed and denied requests. For accepted
  requests it requires a non-empty text field, optionally enriches the text with a referenced
  initiative's context, and passes the payload to Intake, returning its replies as JSON.
  Processing itself belongs to Intake; this module owns the HTTP boundary and the mapping from
  request to payload.
  - call/2 gates on enablement, then authentication, then text validation.
  - initiative_id adds the initiative's goal, summary, recent decisions, open questions,
    constraints, and status to the text, and records a history entry.
  - attachments are mapped to photo, document, or unsupported kinds.
  - probe_grant is forwarded to the intake payload when it is a non-empty string.
  """
  @behaviour Plug
  import Plug.Conn
  require Logger

  alias Crane.{Audit, SenderAllowlist, Initiatives}
  alias Crane.Channels.Intake

  @channel "engineer"
  @actor_id "engineer"
  @max_steps 35

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if enabled?() do
      authorize(conn)
    else
      send_json(conn, 404, %{error: "not found"})
    end
  end

  defp authorize(conn) do
    case bearer_token(conn) do
      nil ->
        deny(conn, false)

      token ->
        if SenderAllowlist.allowed?(@channel, token) do
          handle_message(conn)
        else
          deny(conn, true)
        end
    end
  end

  defp deny(conn, token_present?) do
    Audit.log(@channel, "request_denied", %{token_present: token_present?})
    send_json(conn, 401, %{error: "unauthorized"})
  end

  defp handle_message(conn) do
    body = conn.body_params

    text = body["text"]

    if is_nil(text) or not is_binary(text) or String.trim(text) == "" do
      send_json(conn, 400, %{error: "missing or empty required field 'text' (string)"})
    else
      initiative_id = body["initiative_id"]
      intent = body["intent"] || "dialogue"

      Audit.log(@channel, "request_allowed", %{
        method: conn.method,
        path: conn.request_path,
        has_initiative_id: not is_nil(initiative_id),
        text_len: String.length(text),
        attachment_count: length(body["attachments"] || [])
      })

      case maybe_enrich_with_initiative(text, initiative_id, intent) do
        {:ok, enriched_text} ->
          dispatch_to_intake(conn, enriched_text, body)

        {:error, :not_found} ->
          send_json(conn, 404, %{error: "initiative not found"})
      end
    end
  end

  defp maybe_enrich_with_initiative(text, nil, _intent), do: {:ok, text}

  defp maybe_enrich_with_initiative(text, initiative_id, intent) do
    case Initiatives.get(initiative_id) do
      nil ->
        {:error, :not_found}

      initiative ->
        enriched =
          """
          [Initiative context — #{initiative.id}]
          Goal: #{initiative.goal}
          Current summary: #{initiative.summary}
          Recent decisions: #{format_decisions(initiative.decisions, 5)}
          Open questions: #{format_open_questions(initiative.open_questions)}
          Constraints: #{Enum.join(initiative.constraints || [], "; ")}
          Status: #{initiative.status}
          [End initiative context]

          Sender message: #{text}
          """

        Initiatives.append_history(initiative_id, %{
          type: :engineer_message,
          text_len: String.length(text),
          intent: intent,
          from: "engineer"
        })

        {:ok, enriched}
    end
  end

  defp format_decisions(decisions, limit) do
    decisions
    |> Enum.take(-limit)
    |> Enum.map_join("; ", fn d -> d["text"] || "" end)
    |> case do
      "" -> "(none)"
      s -> s
    end
  end

  defp format_open_questions(questions) do
    questions
    |> Enum.map_join("; ", fn q -> q["text"] || "" end)
    |> case do
      "" -> "(none)"
      s -> s
    end
  end

  defp dispatch_to_intake(conn, goal, body) do
    Crane.LlmBudget.maybe_autoarm(:session_start)
    Crane.VendorBudget.maybe_autoarm(:session_start)

    initiative_id = body["initiative_id"]

    payload = %{
      channel: @channel,
      sender_id: @actor_id,
      actor_id: @actor_id,
      text: goal,
      attachments: parse_attachments(body["attachments"] || []),
      attribution: %{role: :human_interface, channel: @channel}
    }

    payload =
      case body["probe_grant"] do
        id when is_binary(id) and id != "" -> Map.put(payload, :probe_grant, id)
        _ -> payload
      end

    case Intake.process(payload) do
      {:ok, replies} ->
        if initiative_id do
          :ok
        end

        send_json(conn, 200, %{
          replies: replies,
          initiative_id: initiative_id,
          channel: @channel
        })
    end
  end

  defp parse_attachments(raw) when is_list(raw) do
    Enum.map(raw, fn att ->
      %{
        kind: parse_kind(att["kind"]),
        path: att["path"],
        mime: att["mime"],
        filename: att["filename"]
      }
    end)
  end

  defp parse_attachments(_), do: []

  defp parse_kind("photo"), do: :photo
  defp parse_kind("document"), do: :document
  defp parse_kind(_), do: :unsupported

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp enabled?, do: Application.get_env(:crane, :engineer_channel_enabled, false)
end
