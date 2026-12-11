# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.OperatorEndpoint do
  @moduledoc """
  The operator's conversation over HTTP: `POST /channel/operator/message`
  with `{"text": "...", "conversation_id": "..."}` (the conversation id is
  optional; default `"console"`).

  The request must carry the operator bearer token
  (`CRANE_OPERATOR_ALLOWED_TOKENS`); the engineer's token is refused. The
  message enters `Crane.Channels.Intake` on the `"operator"` channel, whose
  policy is the operator's own chat profile, as the concierge persona. The
  replies are returned in the response body once the turn completes and are
  also queued in the operator's outbox (`GET /channel/operator/outbox`), as
  are later installments and investigation results for the conversation.
  Attachments are not accepted on this route.
  """

  @behaviour Plug
  import Plug.Conn

  alias Crane.{Audit, SenderAllowlist}
  alias Crane.Channels.Intake

  @channel "operator"
  @actor_id "concierge"
  @default_conversation "console"
  @text_max 20_000

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case bearer_token(conn) do
      nil ->
        deny(conn, false)

      token ->
        header = get_req_header(conn, "x-crane-principal")

        if header in [[], ["operator"]] and SenderAllowlist.allowed?("operator", token) and
             not SenderAllowlist.allowed?("engineer", token),
           do: handle_message(conn),
           else: deny(conn, true)
    end
  end

  defp deny(conn, token_present?) do
    Audit.log(@channel, "request_denied", %{token_present: token_present?})
    send_json(conn, 401, %{error: "unauthorized"})
  end

  defp handle_message(%{method: "POST"} = conn) do
    body = conn.body_params
    text = body["text"]

    cond do
      not is_binary(text) or String.trim(text) == "" ->
        send_json(conn, 400, %{error: "missing or empty required field 'text' (string)"})

      String.length(text) > @text_max ->
        send_json(conn, 413, %{error: "text longer than #{@text_max} characters"})

      true ->
        conversation_id =
          case body["conversation_id"] do
            id when is_binary(id) and id != "" -> String.slice(id, 0, 120)
            _ -> @default_conversation
          end

        Audit.log(@channel, "request_allowed", %{
          text_len: String.length(text),
          conversation_id: conversation_id
        })

        payload = %{
          channel: @channel,
          sender_id: "operator",
          conversation_id: conversation_id,
          actor_id: @actor_id,
          text: text,
          attachments: [],
          attribution: %{role: :human_interface, channel: @channel}
        }

        {:ok, replies} = Intake.process(payload)

        text_reply = replies |> List.wrap() |> Enum.map_join("\n\n---\n\n", &if(is_binary(&1), do: &1, else: inspect(&1)))

        if String.trim(text_reply) != "" do
          Crane.Channels.Outbox.push("operator", %{
            text: text_reply,
            source: "conversation",
            conversation_id: conversation_id
          })
        end

        send_json(conn, 200, %{
          replies: replies,
          channel: @channel,
          conversation_id: conversation_id
        })
    end
  end

  defp handle_message(conn), do: send_json(conn, 405, %{error: "use POST"})

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(Crane.JsonSafe.sanitize(body)))
    |> halt()
  end
end
