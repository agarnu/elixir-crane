# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ImprovementTopics do
  @moduledoc """
  Exposes the self-improvement task queue to agents as the improvement_topics tool. Reads are
  open to any channel. Writes are limited to the verified operator or the plane itself, with
  the admission decided by the tool manifest and the job's attributed identity. Filing a topic
  only queues it: the improvement plane's own loop decides when to take it up. When the queue
  cannot be read, the result is reported as unreadable, not as empty.
  - list: shows open topics, or all topics with include_resolved, optionally as of a point in
    time
  - read: returns one topic with its sub-claims and decision fields
  - add: files a topic and reports duplicates of an open title without adding them
  - update: changes priority, sub_claims, or status; abandoning requires a reason
  """

  @behaviour Crane.Tool

  alias Crane.Jobs.AsOf
  alias Crane.Improvement.CuriosityLoop
  alias Crane.Mandate.Gate

  @write_actions ~w(add update)

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:improvement_read],
      key: ["action"],
      locks: [
        [
          when: %{"action" => {:in, @write_actions}},
          reach: [:improvement_topic],
          key: ["action"],
          admit: :operator,
          note:
            "files or revises a topic in the self-improvement plane's own queue " <>
              "(Crane.Improvement.CuriosityLoop, improvement:curiosity stream). Executes nothing: " <>
              "the plane's dispatch loop takes topics up on its own schedule. Admitted by channel " <>
              "ceiling where :append is within it (engineer, curiosity_loop), otherwise by attested " <>
              "OPERATOR standing — never by :standing alone, which cannot tell " <>
              "telegram_operator from telegram"
        ]
      ],
      effect: {:external, identity: ["title"], confirm: "visible"},
      receipt: ["topic_id"],
      note:
        "reads the self-improvement task queue on every channel; writes only for the verified " <>
          "operator or the plane itself. Identity and channel come from job context, fail-closed"
    )
  end

  @impl true
  def describe do
    %{
      name: "improvement_topics",
      capabilities: [
        "self-improvement",
        "self-improvement-topics",
        "improvement-queue",
        "open-topics",
        "research-agenda"
      ],
      description:
        "crane's self-improvement task queue — what it is working on improving about itself. " <>
          "list (open topics; include_resolved for the rest) | read one with its sub-claims | " <>
          "add a new one | update an open one's priority/sub_claims/status. Anyone may read; " <>
          "only the verified operator or the plane itself may write, and no vote is needed. " <>
          "Filing does NOT run it — the plane's loop takes topics up on its own schedule.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "list | read | add | update",
          default: nil
        },
        %{
          name: "topic_id",
          type: "string",
          required: false,
          description: "read, update",
          default: nil
        },
        %{
          name: "title",
          type: "string",
          required: false,
          description: "one line naming what to investigate (add)",
          default: nil
        },
        %{
          name: "priority",
          type: "number",
          required: false,
          description: "higher is sooner, default 0",
          default: nil
        },
        %{
          name: "sub_claims",
          type: "array",
          required: false,
          description:
            "[{\"id\":..,\"text\":..,\"referents\":[record ids],\"kind\":\"checkable\"|\"guidance\"}] — a checkable claim " <>
              "names the records that decide it; guidance is answered in prose, never verdicted",
          default: nil
        },
        %{
          name: "status",
          type: "string",
          required: false,
          description: "open | abandoned (resolved is the investigation's own verdict)",
          default: nil
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "update: why — kept on the topic; required to abandon",
          default: nil
        },
        %{
          name: "include_resolved",
          type: "boolean",
          required: false,
          description: "list: show resolved/abandoned too",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "list"} = params) do
    as_of = AsOf.of(params)

    with {:ok, all} <- topics() do
      {all, hidden} = AsOf.cut(all, as_of, & &1["added_at"])

      topics =
        if truthy?(Map.get(params, "include_resolved")),
          do: all,
          else: Enum.filter(all, &(&1["status"] == "open"))

      {:ok,
       %{
         topics: Enum.map(topics, &summarize/1),
         count: length(topics),
         total: length(all),
         mode: safe_mode(),
         note:
           "#{length(topics)} of #{length(all)} topics shown" <>
             if(truthy?(Map.get(params, "include_resolved")),
               do: ".",
               else: " (open only; pass include_resolved to see the rest)."
             )
       }
       |> then(fn r ->
         if as_of,
           do:
             Map.put(
               r,
               :as_of,
               AsOf.note(as_of, hidden) <>
                 " Each topic's status is TODAY's, and that this call worked " <>
                 "says this channel can read the queue TODAY — neither is evidence about #{DateTime.to_iso8601(as_of)}."
             ),
           else: r
       end)}
    end
  end

  def execute(%{"action" => "read"} = params) do
    with {:ok, id} <- require_param(params, "topic_id"),
         {:ok, all} <- topics() do
      case Enum.find(all, &(&1["topic_id"] == id)) do
        nil ->
          {:error, :execution,
           "no topic '#{id}'. Call this tool with action=list to see the ids that exist."}

        topic ->
          {:ok,
           topic
           |> summarize()
           |> Map.put(:sub_claims, topic["sub_claims"] || [])
           |> Map.merge(decision_fields(topic))}
      end
    end
  end

  def execute(%{"action" => "add"} = params) do
    with {:ok, ctx} <- identity(params),
         {:ok, title} <- require_param(params, "title") do
      attrs = %{
        title: title,
        source: source_for(ctx),
        priority: number_or(Map.get(params, "priority"), 0),
        sub_claims: list_or(Map.get(params, "sub_claims"), [])
      }

      case CuriosityLoop.add_topic(attrs) do
        {:ok, topic_id} ->
          readable_back? = topic_readable_back?(topic_id)

          {:ok,
           %{
             topic_id: topic_id,
             title: title,
             source: attrs.source,
             filed_by: ctx.principal,
             visible: readable_back?,
             note:
               if readable_back? do
                 "Topic #{topic_id} is on the self-improvement queue. It is NOT running: the " <>
                   "plane's loop selects topics on its own schedule, and may raise questions or " <>
                   "push back on the framing. Use action=list to see where it stands."
               else
                 "Topic #{topic_id} was accepted but is NOT yet readable back from the queue — " <>
                   "the append is asynchronous and may still be in flight, or may have failed. " <>
                   "Do not report it as filed: call action=list to check before saying so."
               end
           }}

        {:duplicate, existing} ->
          {:ok,
           %{
             topic_id: existing,
             duplicate: true,
             title: title,
             note:
               "An open topic with this exact title already exists (#{existing}); nothing was " <>
                 "added. Use action=update to change its priority or sub-claims."
           }}

        {:error, :missing_title} ->
          {:error, :schema, "'title' is required to file a topic"}

        {:error, reason} ->
          {:error, :execution, "could not file the topic: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => "update"} = params) do
    with {:ok, ctx} <- identity(params),
         {:ok, id} <- require_param(params, "topic_id"),
         {:ok, changes} <- update_changes(params),
         {:ok, changes} <- with_reason(changes, params, ctx) do
      case CuriosityLoop.update_topic(id, changes) do
        {:ok, topic_id} ->
          {:ok,
           %{
             topic_id: topic_id,
             changed: Map.keys(changes) |> Enum.sort(),
             updated_by: ctx.principal,
             note: "Topic #{topic_id} updated. Use action=read to see it."
           }}

        {:error, :unknown_topic} ->
          {:error, :execution,
           "no topic '#{id}'. Call this tool with action=list to see the ids that exist."}

        {:error, {:unsettable_status, s}} ->
          {:error, :schema,
           "status '#{s}' cannot be set here — use 'open' or 'abandoned'. A topic becomes " <>
             "'resolved' only when an investigation cycle records its verdicts."}

        {:error, {:unsupported_changes, keys}} ->
          {:error, :schema,
           "nothing updatable was given#{if keys == [], do: "", else: " (#{Enum.join(keys, ", ")} cannot be changed)"}. " <>
             "Updatable fields: priority, sub_claims, status."}

        {:error, reason} ->
          {:error, :execution, "could not update the topic: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"action" => other}) when is_binary(other),
    do: {:error, :schema, "unknown action '#{other}'. Use: list, read, add, update"}

  def execute(_), do: {:error, :schema, "missing required param 'action'"}

  defp identity(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case Gate.context_for(job_id) do
      %{principal: p} = ctx when is_binary(p) and p != "" ->
        {:ok, ctx}

      _ ->
        {:error, :unattributable,
         "this job carries no actor identity; a topic cannot be filed anonymously"}
    end
  end

  defp identity(_), do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp source_for(%{channel: channel}) when is_binary(channel) do
    if Crane.Mandate.Standing.operator_trust?(Crane.Permissions.ChannelPolicy.profile(channel)),
      do: "operator:#{channel}",
      else: "channel:#{channel}"
  end

  defp source_for(_), do: "internal"

  defp update_changes(params) do
    changes =
      %{}
      |> put_if("priority", number_or(Map.get(params, "priority"), nil))
      |> put_if("sub_claims", list_or(Map.get(params, "sub_claims"), nil))
      |> put_if("status", string_or(Map.get(params, "status")))

    if map_size(changes) == 0 do
      {:error, :schema,
       "give at least one of: priority, sub_claims, status. To see the topic first, use action=read."}
    else
      {:ok, changes}
    end
  end

  @min_abandon_reason 15

  defp with_reason(changes, params, ctx) do
    reason = string_or(Map.get(params, "reason"))

    cond do
      changes["status"] == "abandoned" and
          (is_nil(reason) or String.length(reason) < @min_abandon_reason) ->
        {:error, :schema,
         "abandoning a topic needs a 'reason' (at least #{@min_abandon_reason} characters): the record that " <>
           "supports it — a prior review, a capability wall, a resolved sibling. It is kept on the topic."}

      is_binary(reason) ->
        {:ok, Map.merge(changes, %{"reason" => reason, "decided_by" => ctx.principal})}

      true ->
        {:ok, changes}
    end
  end

  defp put_if(map, _k, nil), do: map
  defp put_if(map, k, v), do: Map.put(map, k, v)

  defp decision_fields(topic) do
    for {k, v} <- [
          reason: topic["reason"],
          decided_by: topic["decided_by"],
          decided_at: topic["decided_at"]
        ],
        is_binary(v),
        into: %{},
        do: {k, v}
  end

  defp summarize(topic) do
    %{
      topic_id: topic["topic_id"],
      title: topic["title"],
      status: topic["status"],
      priority: topic["priority"],
      source: topic["source"],
      added_at: topic["added_at"],
      in_flight: topic["in_flight"],
      dispatch_count: topic["dispatch_count"],
      last_outcome: topic["last_completed_outcome"],
      sub_claim_count: length(topic["sub_claims"] || [])
    }
  end

  @visibility_attempts 20
  @visibility_sleep_ms 25

  defp topic_readable_back?(topic_id, attempts \\ @visibility_attempts) do
    case CuriosityLoop.fetch_topics() do
      {:ok, topics} ->
        cond do
          Enum.any?(topics, &(&1["topic_id"] == topic_id)) ->
            true

          attempts > 1 ->
            Process.sleep(@visibility_sleep_ms)
            topic_readable_back?(topic_id, attempts - 1)

          true ->
            false
        end

      {:error, _} when attempts > 1 ->
        Process.sleep(@visibility_sleep_ms)
        topic_readable_back?(topic_id, attempts - 1)

      {:error, _} ->
        false
    end
  end

  defp topics do
    case CuriosityLoop.fetch_topics() do
      {:ok, topics} ->
        {:ok, topics}

      {:error, reason} ->
        {:error, :execution,
         "the self-improvement queue could not be read (#{inspect(reason)}). This is NOT the same " <>
           "as the queue being empty, and it must not be reported as such: say the queue is " <>
           "currently unreadable and that the topics are unknown."}
    end
  end

  defp safe_mode do
    CuriosityLoop.mode()
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  defp require_param(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, :schema, "'#{key}' is required for this action"}
    end
  end

  defp number_or(v, _default) when is_number(v), do: v

  defp number_or(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp number_or(_, default), do: default

  defp list_or(v, _default) when is_list(v), do: v
  defp list_or(_, default), do: default

  defp string_or(v) when is_binary(v) and v != "", do: v
  defp string_or(_), do: nil

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(_), do: false
end
