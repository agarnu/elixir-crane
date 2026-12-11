# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Notify do
  @moduledoc """
  Lets a running job send an addressed notification by creating an item on the coordination
  board. Each item records the kind (question, petition, escalation, or fyi), the sending
  actor resolved from the job context, and an optional suggested next step. If the acting
  actor cannot be resolved, the call fails rather than creating an unattributed item. A
  pending notification with the same recipient and title is not created again; the existing
  item id is returned instead. The tool does not wait for an answer.
  - execute/1 validates arguments and creates the item.
  - manifest/0 declares board read and write reach and the external effect, keyed on recipient
    and title.
  - describe/0 gives the tool name, capabilities, and parameter schema.
  - source_id/2 computes the deduplication key from recipient and title.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:board_write, :board_read],
      effect: {:external, identity: ["to", "title"], confirm: "notified"},
      receipt: ["item"],
      note: "one addressed, declinable AddressBoard item"
    )
  end

  alias Crane.AddressBoard
  alias Crane.ContextBuffer

  @kinds ~w(question petition escalation fyi)

  @impl true
  def describe do
    %{
      name: "notify",
      capabilities: [
        "notification",
        "escalate-to-operator",
        "ask-for-decision",
        "clarifying-question-to-human",
        "message-operator"
      ],
      description:
        "Send an addressed notification: create a board item addressed to a " <>
          "named recipient (e.g. 'engineer' for the engineering agent, 'user' for " <>
          "the operator, or another actor's id). Use this mid-job when you are " <>
          "blocked, need a decision or clarification, or want to escalate a " <>
          "bug-fix petition — instead of guessing or silently dropping the " <>
          "question. Your identity is taken from your job context.",
      params: [
        %{
          name: "to",
          type: "string",
          required: true,
          description: "addressee: 'engineer', 'user' (the operator), or an actor id",
          default: nil
        },
        %{
          name: "title",
          type: "string",
          required: true,
          description: "short one-line summary of the question/petition",
          default: nil
        },
        %{
          name: "context",
          type: "string",
          required: true,
          description: "what you were doing, what you need, and why it matters",
          default: nil
        },
        %{
          name: "kind",
          type: "string",
          required: false,
          description: "question (default) | petition | escalation | fyi",
          default: "question"
        },
        %{
          name: "next_step",
          type: "string",
          required: false,
          description: "what you suggest the addressee do",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"to" => to, "title" => title, "context" => context} = params)
      when is_binary(to) and is_binary(title) and is_binary(context) do
    if String.trim(to) == "" or String.trim(title) == "" or String.trim(context) == "" do
      {:error, :schema, "'to', 'title' and 'context' cannot be empty"}
    else
      with {:ok, sender} <- acting_sender(params) do
        kind = parse_kind(Map.get(params, "kind"))
        source_id = source_id(to, title)

        case find_pending_duplicate(source_id) do
          %{"id" => existing_id} ->
            {:ok,
             %{
               notified: false,
               duplicate: true,
               item: existing_id,
               message:
                 "an identical pending notification to '#{to}' already exists " <>
                   "(item #{existing_id}) — it has not been answered yet, do not re-send"
             }}

          nil ->
            create_item(to, title, context, kind, sender, source_id, params)
        end
      end
    end
  end

  def execute(_),
    do:
      {:error, :schema,
       "requires 'to' (string), 'title' (string), 'context' (string); " <>
         "optional 'kind' (question|petition|escalation|fyi), 'next_step' (string)"}

  defp create_item(to, title, context, kind, sender, source_id, params) do
    attrs = %{
      "title" => "[#{kind}] #{title}",
      "role" => if(to in ["user", "operator", "engineer"], do: "user", else: "actor"),
      "channel" => "crane",
      "status" => "pending",
      "priority" => if(kind == "escalation", do: "high", else: "normal"),
      "addressee" => to,
      "kind" => kind,
      "from" => sender,
      "source_id" => source_id,
      "context" => context,
      "next_step" => Map.get(params, "next_step"),
      "tags" => ["crane", "notify", kind],
      "job_id" => Map.get(params, "__job_id__")
    }

    attrs = Map.merge(attrs, provenance_stamp(params))

    case AddressBoard.create(attrs) do
      {:ok, item} ->
        {:ok,
         %{
           notified: true,
           item: item["id"],
           addressee: to,
           kind: kind,
           message:
             "notification created and addressed to '#{to}'. It will appear on " <>
               "their board; continue your work or finish the job — do not busy-wait " <>
               "for an answer."
         }}

      {:error, reason} ->
        {:error, :execution, "board create failed: #{inspect(reason)}"}
    end
  rescue
    _ -> {:error, :execution, "the coordination board is unavailable"}
  catch
    :exit, _ -> {:error, :execution, "the coordination board is unavailable"}
  end

  defp parse_kind(kind) when kind in @kinds, do: kind
  defp parse_kind(_), do: "question"

  @spec source_id(String.t(), String.t()) :: String.t()
  def source_id(to, title) do
    hash =
      :crypto.hash(:sha256, to <> "\n" <> title)
      |> Base.encode16(case: :lower)
      |> String.slice(0, 16)

    "notify:#{hash}"
  end

  defp find_pending_duplicate(source_id) do
    AddressBoard.all_pending()
    |> Enum.find(&(Map.get(&1, "source_id") == source_id))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp provenance_stamp(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case ContextBuffer.get_job_meta(job_id)[:orchestrator_initiative] do
      initiative when is_binary(initiative) -> Crane.Planes.provenance_stamp(initiative)
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("notify.provenance_stamp", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("notify.provenance_stamp", {:exit, reason})
      %{}
  end

  defp provenance_stamp(_params), do: %{}

  defp acting_sender(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      sender when is_binary(sender) and sender != "" ->
        {:ok, sender}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "an addressed notification requires attributable sender identity"}
    end
  end

  defp acting_sender(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
