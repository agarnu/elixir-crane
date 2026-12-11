# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Bulletin do
  @moduledoc """
  Provides the bulletin tool, which lets one actor leave a lasting, attributed message on
  another actor's public bulletin board, read a board, or acknowledge a message left on the
  caller's own board. Writes are gated: the author's identity comes from the job context and
  must pass an attested standing check on every write, and each message is mirrored to the
  recipient's event stream. Reads are ungated. The module validates parameters, rejects
  self-addressed messages, refuses to repeat an identical unacknowledged message, enforces a
  per-pair limit, and delegates storage to the actor bulletin module.
  - manifest/0 declares the tool's reach, locks, and gating notes
  - describe/0 gives the tool name, capabilities, and parameters (action, to, text, id)
  - execute/1 dispatches the read, leave, and ack actions
  """

  @behaviour Crane.Tool

  @write_actions ~w(leave ack)

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:actor_bulletin_read, :registry_read],
      key: ["action"],
      locks: [
        [
          when: %{"action" => {:in, @write_actions}},
          reach: [:actor_bulletin],
          key: ["action"],
          note:
            "leaves an attributed message on ANOTHER actor's bulletin board (or acknowledges one on " <>
              "the caller's own). Author identity comes from job context, fail-closed, and is " <>
              "re-checked against Crane.Mandate.Standing by ActorBulletin.post/4 on every channel; " <>
              "mirrored to the bulletin:<owner> EventLog stream"
        ]
      ],
      note:
        "reads any actor's board (ungated, as notebooks are); leaves messages on another actor's, " <>
          "gated by ceiling AND by unconditional attested standing on the author"
    )
  end

  alias Crane.ActorBulletin
  alias Crane.ContextBuffer
  alias Crane.Mandate.Standing

  @actions @write_actions ++ ["read"]

  @impl true
  def describe do
    %{
      name: "bulletin",
      capabilities: [
        "bulletin-board",
        "actor-to-actor-message",
        "leave-a-message",
        "message-another-actor",
        "relationship-memory",
        "contact-notes",
        "reply-to-actor"
      ],
      description:
        "Bulletin boards between actors: leave a lasting message on another actor's board (to, text), " <>
          "read a board (to, default yours), ack one of yours by id. Public, not private.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "leave|read|ack",
          default: nil
        },
        %{name: "to", type: "string", required: false, description: "whose board", default: nil},
        %{
          name: "text",
          type: "string",
          required: false,
          description: "the message",
          default: nil
        },
        %{name: "id", type: "string", required: false, description: "for ack", default: nil}
      ]
    }
  end

  @impl true
  def execute(%{"action" => action} = params) when action in @actions do
    with {:ok, actor} <- acting_actor(params) do
      run(action, actor, params)
    end
  end

  def execute(%{"action" => other}) when is_binary(other) do
    {:error, :schema, "action must be one of #{Enum.join(@actions, ", ")}; got #{inspect(other)}"}
  end

  def execute(_), do: {:error, :schema, "requires 'action' (#{Enum.join(@actions, " | ")})"}

  defp run("read", actor, params) do
    with {:ok, owner} <- target_board(actor, params) do
      peer = params |> Map.get("peer") |> normalize()
      messages = ActorBulletin.open(owner, peer)

      result = %{
        board: owner,
        open:
          Enum.map(messages, fn e ->
            %{id: e["id"], from: e["from"], text: e["text"], at: e["at"], job_id: e["job_id"]}
          end),
        correspondents: ActorBulletin.correspondents(owner),
        stats: ActorBulletin.stats(owner)
      }

      result =
        result
        |> maybe_put(:peer, peer)
        |> maybe_put(:read_as, if(owner == actor, do: nil, else: actor))
        |> Map.put(
          :note,
          "boards are public — any actor may read any board. Narrow to one correspondent with " <>
            "'peer'. Acknowledge a message on YOUR board with action ack and its id."
        )

      {:ok, result}
    end
  end

  defp run("leave", actor, %{"to" => to, "text" => text} = params)
       when is_binary(to) and is_binary(text) do
    job_id = Map.get(params, "__job_id__")
    in_reply_to = params |> Map.get("in_reply_to") |> normalize()

    case ActorBulletin.post(normalize(to) || "", actor, text, %{
           job_id: job_id,
           in_reply_to: in_reply_to
         }) do
      {:ok, entry} ->
        {:ok,
         %{
           left: true,
           id: entry["id"],
           to: entry["to"],
           from: actor,
           text: entry["text"],
           recipient_status: recipient_status(entry["to"]),
           message:
             "left on #{entry["to"]}'s board. They will see it at the start of their next job; " <>
               "they acknowledge it when it is dealt with. Do not wait for a reply."
         }}

      {:duplicate, entry} ->
        {:ok,
         %{
           left: false,
           duplicate_of: entry["id"],
           to: entry["to"],
           message:
             "an identical message from you is already unacknowledged on #{entry["to"]}'s board " <>
               "(#{entry["id"]}) — it has not been read yet, do not repeat it"
         }}

      {:error, :self_post} ->
        {:error, :execution,
         "a bulletin board is for messages from OTHER actors; your own notes to yourself go in " <>
           "your notebook (the `notebook` tool)"}

      {:error, {:author_not_attested, why}} ->
        {:error, :unattributable, attestation_refusal(actor, why)}

      {:error, {:unknown_recipient, id}} ->
        {:error, :not_found,
         "no actor #{inspect(id)} is registered, so it has no bulletin board" <>
           Crane.Naming.Actors.hint(to_string(id), prefix_length: 60)}

      {:error, {:board_full, n}} ->
        {:error, :execution,
         "#{n} messages from you are already unacknowledged on #{to}'s board (the per-pair limit is " <>
           "#{ActorBulletin.max_open_per_pair()}). They have not read the earlier ones; repeating " <>
           "will not help. Wait, or reach them another way (notify, delegate)."}

      {:error, :schema, msg} ->
        {:error, :schema, msg}

      {:error, reason} ->
        {:error, :execution, "bulletin write failed: #{inspect(reason)}"}
    end
  end

  defp run("leave", _actor, _params),
    do:
      {:error, :schema,
       "action 'leave' requires 'to' (the actor whose board to leave it on) and 'text' (the message)"}

  defp run("ack", actor, %{"id" => id} = params) when is_binary(id) and id != "" do
    job_id = Map.get(params, "__job_id__")

    case attested(actor) do
      {:error, why} ->
        {:error, :unattributable, attestation_refusal(actor, why)}

      :ok ->
        case ActorBulletin.ack(actor, id, Map.get(params, "text"), %{job_id: job_id}) do
          {:ok, entry} ->
            {:ok,
             %{
               acked: true,
               id: entry["id"],
               from: entry["from"],
               text: entry["text"],
               note: entry["ack_note"]
             }}

          {:error, :not_found} ->
            {:error, :not_found,
             "no message #{inspect(id)} on your board (#{actor}) — you acknowledge only messages left " <>
               "for you; use action 'read' to see their ids"}

          {:error, :already_acked} ->
            {:error, :execution, "message #{id} is already acknowledged"}

          {:error, reason} ->
            {:error, :execution, "could not acknowledge #{id}: #{inspect(reason)}"}
        end
    end
  end

  defp run("ack", _actor, _params),
    do:
      {:error, :schema,
       "action 'ack' requires 'id' (the bl-… message id); optional 'text' as a note"}

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — a bulletin message is addressed " <>
           "BY someone TO someone, so it requires attributable identity"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp target_board(actor, params) do
    case params |> Map.get("to") |> normalize() do
      nil ->
        {:ok, actor}

      ^actor ->
        {:ok, actor}

      other ->
        if ActorBulletin.registered?(other) do
          {:ok, other}
        else
          {:error, :not_found,
           "no actor #{inspect(other)} is registered, so it has no bulletin board — omit 'to' to read " <>
             "your own (#{actor})"}
        end
    end
  end

  defp attested(actor) do
    case Standing.check(actor) do
      {:ok, _} -> :ok
      {:error, :no_principal} -> {:error, :no_principal}
      {:error, {:not_attested, why}} -> {:error, why}
    end
  end

  defp attestation_refusal(actor, why) do
    reason =
      case why do
        :unregistered_actor -> "#{inspect(actor)} is not registered in the expertise directory"
        :inactive_actor -> "#{inspect(actor)} is registered but not in an acting status"
        _ -> "no attributable actor identity"
      end

    "a bulletin message lands in another actor's harness, so its author must have " <>
      Standing.describe() <> " — #{reason}"
  end

  defp recipient_status(to) do
    case Crane.ExpertiseDirectoryServer.get_soul(to) do
      soul when is_map(soul) ->
        to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")

      _ ->
        "unknown"
    end
  rescue
    _ -> "unknown"
  catch
    :exit, _ -> "unknown"
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(_), do: nil
end
