# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Investigation do
  @moduledoc """
  Routes chat questions that ask what happened, such as a request that did not land, to a
  separate read-only investigation job. It decides whether a message is investigative or an
  action request, starts the job with a goal built from the chat transcript and the ids it
  names, and sets the order in which the job reads records. When the job finishes, it grades
  the answer against the records it read, formats a status-tagged message, logs the outcome,
  and pushes the message back to the originating channel. It also builds the in-chat notice
  shown while the job runs.

  - classify/1 returns investigate, action, or nil for a message
  - maybe_start/3 enqueues an investigation job for an eligible chat message
  - goal/4 builds the job's instructions and read order
  - note_completion/3 grades a finished job and pushes its findings to the chat
  - chat_section/1 builds the in-chat notice for a started job
  """

  require Logger

  alias Crane.Channels.ConversationHistory
  alias Crane.Improvement.CycleGrounding
  alias Crane.{EventLog, JobQueue}

  @actor_id "investigator"
  @max_steps 25
  @default_channels ["telegram_operator", "operator"]
  @pointer_cap 12
  @push_clip 2_800
  @stream "investigation"
  @ref_keys ~w(petition job_id cycle_id)

  @tool_syntax "Tool syntax, exactly: `job_record` takes `action` get | conversation — `action=get job_id=<job-…>` for a job's record, `action=get job_id=<job-…> event=<n>` for one timeline entry whole, `action=conversation conversation=<channel>/<id>` for a chat's recent turns. There is no `action=event`, no tool named `conversation`, and a petition or cycle id is never a `job_id`."

  @read_only "READ ONLY. This job reads records and writes one answer. Do not call evaluate, delegate, send_media or any other tool that acts: the asking channel refuses them to this job, and a refusal spends a step. The one acting call that is yours is `notify` to engineer (kind escalation), once, after the records are read, when the finding needs a code or configuration change. If the answer itself needs an action, name it in the result and stop."
  @imperative_re ~r/\broot[\s-]cause\b|\bRCA\b|\binvestigat(?:e|ion)\b|\bchase\s+the\s+evidence\b|\bascertain\s+(?:if|whether)\b|\bcheck\s+(?:again\b|if\b|whether\b|where\b|what\s+happened\b)|\bverify\s+(?:if|whether|that)\b|\bfind\s+out\s+(?:if|whether|why|what\s+happened)\b|\bwhat\s+happened\s+(?:to|with)\b|\bwhere\s+(?:did\s+)?(?:it|they|the\s+\w+)\s+(?:stop|fail|go|end\s+up)|\bexplain\s+(?:to\s+me\s+)?why\s+(?:no|not|nothing|it|they|the|my|your|this|that)\b|\bwhy\s+(?:did(?:n't|\s+not)?|was(?:n't)?|were(?:n't)?|has(?:n't)?|have(?:n't)?)\s+(?:no|not|it|they|the|my|your|this|that|there)\b|\b(?:didn't|did\s+not|never)\s+(?:receive|get|arrive|land|reach)\b|\bis\s+it\s+blocked\s+still\b|\bor\s+is\s+it\s+blocked\b/iu
  @question_re ~r/\bdid\s+(?:you|it|they|that|this|the|my|your)\b[^.?!]{0,80}?\b(?:land|reach|arrive|register|run|happen|work|go\s+through|move\s+on|get\s+(?:sent|enacted|delivered|done|through)|actually|properly|ever)\b|\b(was|were)\s+(?:it|they|that|this|the|my|your|there)\b[^.?!]{0,60}?\b(?:sent|delivered|dispatched|generated|queued|enacted|registered|run|received|completed|passed\s+on)\b|\bdid\s+(?:some|an?)\s+error\b/iu
  @action_re ~r/\b(?:try\s+to|please|now)\s+(?:generate|make|render|create|produce)\b|\bcan\s+you\s+(?:make|generate|render|produce|create)\s+(?:me\s+)?(?:an?|another|two|some|the)\b|\blaunch\s+(?:a|the|some)\b|\brun\s+the\s+tests?\b|\bapprove\b/iu

  @id_re ~r/\b(?:job-\d+-[0-9a-f]{6}|pipe-[a-z_]+-[0-9a-f]{8}|topic-\d+|task-\d+|cycle-[0-9a-f]+|audit-[0-9a-f-]{8,})\b/u

  @spec classify(String.t() | nil) :: {:investigate, String.t()} | {:action, String.t()} | nil
  def classify(text) when is_binary(text) do
    case investigative_match(text) do
      nil -> nil
      m -> if Regex.match?(@action_re, text), do: {:action, m}, else: {:investigate, m}
    end
  end

  def classify(_), do: nil

  defp investigative_match(text) do
    case Regex.run(@imperative_re, text) do
      [m | _] ->
        m

      nil ->
        text
        |> String.split(~r/(?<=[.?!])\s+/u)
        |> Enum.find_value(fn sentence ->
          if String.ends_with?(String.trim(sentence), "?") do
            case Regex.run(@question_re, sentence) do
              [m | _] -> m
              _ -> nil
            end
          end
        end)
    end
  end

  @spec channels() :: [String.t()]
  def channels do
    case Application.get_env(:crane, :investigation_channels, @default_channels) do
      l when is_list(l) -> Enum.map(l, &to_string/1)
      _ -> @default_channels
    end
  end

  def mode do
    case Application.get_env(:crane, :investigation_route, :off) do
      :on -> :on
      "on" -> :on
      _ -> :off
    end
  end

  def actor_id, do: @actor_id
  def max_steps, do: @max_steps

  @spec maybe_start(String.t(), map(), keyword()) :: {:started, String.t()} | :none
  def maybe_start(text, payload, opts \\ []) do
    channel = Map.get(payload, :channel)

    with :on <- mode(),
         true <- channel in channels(),
         {:investigate, matched} <- classify(text) do
      start(text, matched, payload, opts)
    else
      _ -> :none
    end
  rescue
    e ->
      Logger.warning("[investigation] route failed (non-fatal): #{Exception.message(e)}")
      :none
  catch
    :exit, _ -> :none
  end

  defp start(text, matched, payload, opts) do
    channel = Map.get(payload, :channel)
    conv_id = Crane.Channels.Intake.conversation_id(payload)
    turns = turns(channel, conv_id, opts)
    pointers = pointers(turns, text)
    goal = goal(text, pointers, channel, conv_id)

    job_payload = %{
      "goal" => goal,
      "max_steps" => @max_steps,
      "channel" => channel,
      "actor_id" => @actor_id,
      "dialogue" => false,
      "routing_profile" => "stronger",
      "conversation_id" => conv_id,
      "attribution" => %{role: :operator, channel: channel},
      "request_turns" => Crane.Jobs.RequestBinding.request_turns(turns),
      "investigation" => %{
        "channel" => channel,
        "conversation_id" => to_string(conv_id),
        "question" => String.slice(text, 0, 600),
        "matched" => matched,
        "pointers" => Enum.map(pointers, &elem(&1, 1))
      }
    }

    enqueue_fn = Keyword.get(opts, :enqueue_fn, &default_enqueue/2)

    case enqueue_fn.(goal, job_payload) do
      {:ok, job_id} ->
        EventLog.append(@stream, "investigation_started", %{
          job_id: job_id,
          channel: channel,
          conversation_id: to_string(conv_id),
          matched: matched,
          pointers: length(pointers)
        })

        Crane.Channels.ConversationLedger.tie(channel, conv_id, "job:" <> job_id, %{
          "kind" => "investigation",
          "owner" => @actor_id,
          "message_at" => Map.get(payload, :received_at),
          "message_text" => text
        })

        {:started, job_id}

      other ->
        Logger.warning("[investigation] enqueue returned #{inspect(other)}")
        :none
    end
  end

  defp default_enqueue(_goal, job_payload) do
    JobQueue.enqueue("llm_react", job_payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: @max_steps
    )
  end

  defp turns(channel, conv_id, opts) do
    case Keyword.get(opts, :turns) do
      l when is_list(l) -> l
      _ -> ConversationHistory.turns(channel, conv_id)
    end
  rescue
    e ->
      Crane.FailSoft.record("investigation.turns", e)
      []
  end

  @spec pointers([map()], String.t()) :: [{String.t(), String.t()}]
  def pointers(turns, text) do
    from_message = text |> ids_in() |> Enum.map(&{"named in the question", &1})

    from_turns =
      turns
      |> Enum.reverse()
      |> Enum.flat_map(fn t ->
        at = clock(t["at"])

        role_ptr =
          case {t["role"], t["job_id"]} do
            {"assistant", id} when is_binary(id) and id != "" -> [{"the reply at #{at}", id}]
            _ -> []
          end

        ref_ptrs =
          case t["ref"] do
            %{} = ref ->
              ref = Map.new(ref, fn {k, v} -> {to_string(k), v} end)

              @ref_keys
              |> Enum.flat_map(fn k ->
                case Map.get(ref, k) do
                  v when is_binary(v) and v != "" -> [{"the #{k} of the push at #{at}", v}]
                  _ -> []
                end
              end)

            _ ->
              []
          end

        text_ptrs =
          (t["text"] || "")
          |> ids_in()
          |> Enum.map(&{"written in the #{who(t)} line at #{at}", &1})

        role_ptr ++ ref_ptrs ++ text_ptrs
      end)

    (from_message ++ from_turns)
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.take(@pointer_cap)
  end

  defp ids_in(text) when is_binary(text),
    do: @id_re |> Regex.scan(text) |> Enum.map(&hd/1) |> Enum.uniq()

  defp ids_in(_), do: []

  defp who(%{"role" => "assistant"}), do: "you:"
  defp who(%{"role" => "user"}), do: "them:"
  defp who(_), do: "system"

  defp clock(at) when is_binary(at), do: String.slice(at, 11, 5)
  defp clock(_), do: "??:??"

  @spec goal(String.t(), [{String.t(), String.t()}], String.t(), term()) :: String.t()
  def goal(text, pointers, channel, conv_id) do
    pointer_block = read_order(pointers, channel, conv_id)

    """
    INVESTIGATION for the operator channel. The sender asked, in the live chat:

    "#{String.trim(text)}"

    You are not the chat turn: the chat is being answered separately, and what you establish will be pushed into the chat when you call done. Your job is to find out, from the records, what actually happened — not what should have happened, not what a reply said. Read before you judge; read the body of a record, not its ending; "it did not happen" is a finding, not a failure to find, and it is often the true answer.

    #{pointer_block}

    #{@tool_syntax}

    #{@read_only}

    When you call done, the "result" is the text the sender will read. Write it as an answer to the question, in plain prose, with every claim carrying the record it rests on (job id and step/event, petition id, timestamp). Say what you read and what you did not. Status is a report, not a wish: `complete` only when the question is answered from records you read in this job; `partial` names what is missing; `blocked` only when a tool refused you in this job, quoting the refusal.
    """
    |> String.trim()
  end

  @doc false
  def read_order([], channel, conv_id) do
    "No job, petition or topic id is in sight. Start with `job_record action=conversation conversation=#{channel}/#{conv_id}`: it lists this chat's recent turns with the job behind each reply."
  end

  def read_order(ptrs, channel, conv_id) do
    first = Enum.find(ptrs, fn {_where, id} -> readable?(id) end)
    reply = Enum.find(ptrs, fn {where, _id} -> String.starts_with?(where, "the reply at") end)
    second = if reply && first && elem(reply, 1) != elem(first, 1), do: reply, else: nil

    head =
      case {first, second} do
        {nil, _} ->
          "Ids the transcript holds, newest first; none of them is a record a tool here reads on its own:"

        {{where1, id1}, nil} ->
          "Read in this order (the job the question is about is often in this list while another record looks more relevant; read this one first):\n1. FIRST: #{id1} (#{where1}) — #{call_for(id1)}. Quote what it holds before any other read.\n2. Then the rest, as the first record points you (newest first):"

        {{where1, id1}, {where2, id2}} ->
          "Read in this order (the job the question is about is often in this list while another record looks more relevant; read this one first):\n1. FIRST: #{id1} (#{where1}) — #{call_for(id1)}. Quote what it holds before any other read.\n2. SECOND: #{id2} (#{where2}) — the newest reply's own job, the job that was supposed to do the thing the question is about — #{call_for(id2)}.\n3. Then the rest, as those two point you (newest first):"
      end

    rest =
      ptrs
      |> Enum.reject(fn ptr -> ptr == first or ptr == second end)
      |> Enum.map_join("\n", fn {where, id} -> "- #{id} (#{where}) — #{kind_note(id)}" end)

    [
      head,
      rest,
      "If none of these is the job the question is about, `job_record action=conversation conversation=#{channel}/#{conv_id}` lists the recent turns of this chat with the job behind each reply."
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp readable?("job-" <> _), do: true
  defp readable?("pipe-" <> _), do: true
  defp readable?("topic-" <> _), do: true
  defp readable?("audit-" <> _), do: true
  defp readable?(_), do: false

  defp call_for("job-" <> _ = id), do: "`job_record action=get job_id=#{id}`"

  defp call_for("pipe-" <> _ = id),
    do:
      "`request_mandate action=status pipeline=#{id}`; its lifecycle names the job that asked (`cycle_ref`) — read that job next"

  defp call_for("topic-" <> _ = id), do: "`improvement_topics` (the curiosity topic #{id})"
  defp call_for("audit-" <> _ = id), do: "`audit_reports` (#{id})"
  defp call_for(id), do: "no tool here reads #{id} directly"

  defp kind_note("job-" <> _), do: "a job: `job_record action=get`"

  defp kind_note("pipe-" <> _),
    do: "a petition: `request_mandate action=status`, then its `cycle_ref` job"

  defp kind_note("topic-" <> _), do: "a curiosity topic: `improvement_topics`"
  defp kind_note("audit-" <> _), do: "an audit: `audit_reports`"

  defp kind_note("task-" <> _), do: "a Engineer-side task id — nothing here reads it"
  defp kind_note("cycle-" <> _), do: "a cycle id — not a job_id; read the job the same line names"
  defp kind_note(_), do: "not a job_id"

  @spec note_completion(String.t(), map(), term()) :: :ok
  def note_completion(job_id, payload, result) do
    case investigation(payload) do
      nil -> :ok
      inv -> deliver(job_id, inv, payload, result)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[investigation] note_completion failed for #{job_id}: #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, _ -> :ok
  end

  defp investigation(payload) when is_map(payload) do
    case Map.get(payload, "investigation") || Map.get(payload, :investigation) do
      %{} = inv -> Map.new(inv, fn {k, v} -> {to_string(k), v} end)
      _ -> nil
    end
  end

  defp investigation(_), do: nil

  defp deliver(job_id, inv, payload, result) do
    events = EventLog.recent("job:#{job_id}", 500)
    goal = Map.get(payload, "goal") || Map.get(payload, :goal)
    {text, status} = close(result)
    turns = Map.get(payload, "request_turns") || Map.get(payload, :request_turns)
    {grade, reads} = grade(text, events, goal, job_id, turns)
    message = message(job_id, text, status, grade, reads, inv)

    message =
      case Crane.Channels.ConversationLedger.anchor_for(
             inv["channel"],
             inv["conversation_id"],
             "job:" <> job_id
           ) do
        a when is_binary(a) -> a <> "\n" <> message
        _ -> message
      end

    EventLog.append(@stream, "investigation_delivered", %{
      job_id: job_id,
      channel: inv["channel"],
      conversation_id: inv["conversation_id"],
      status: status,
      grounding: grade.class,
      reads: reads,
      chars: String.length(message),
      read_anchors: Enum.take(grade.read, 8),
      named_unread: grade.named_unread,
      cut_read: grade.cut_read
    })

    push(inv["channel"], inv["conversation_id"], message, job_id, status, grade.class)
  end

  @spec grade(String.t() | nil, [map()], String.t() | nil, String.t(), [map()] | nil) ::
          {map(), non_neg_integer()}
  def grade(text, events, goal, job_id, request_turns \\ nil) do
    evidence = CycleGrounding.evidence(events, job_id)
    reads = Crane.Jobs.ReadCoverage.of_events(events)
    records = Crane.Jobs.RecordContradiction.records_from_events(events)

    {CycleGrounding.classify(text, evidence, goal, job_id,
       reads: reads,
       records: records,
       request_turns: request_turns
     ), length(evidence)}
  end

  @spec message(String.t(), String.t(), String.t(), map(), non_neg_integer(), map()) :: String.t()
  def message(job_id, text, status, grade, reads, inv) do
    body = text |> to_string() |> String.trim() |> clip()
    reads_note = "#{reads} record#{if reads == 1, do: "", else: "s"} read"

    head =
      case {status, grade.class} do
        {"complete", :grounded} ->
          "[investigation #{job_id} — #{reads_note}]"

        {"complete", :contradicted} ->
          "[investigation #{job_id} — CONTRADICTED by a record it read (#{reads_note}): " <>
            "#{grade.contradicted |> List.first() |> Map.get(:detail)}; do not take the answer below as the finding on that point]"

        {"complete", :partly_read} ->
          "[investigation #{job_id} — PARTLY READ (#{reads_note}): #{partly_read_note(grade)}; " <>
            "what the answer says about #{if length(grade.named_unread ++ grade.cut_read) == 1, do: "it", else: "them"} is not a finding]"

        {"complete", _} ->
          "[investigation #{job_id} — UNVERIFIED: this answer names nothing the job read (#{reads_note}); treat it as a guess, not a finding]"

        {"partial", _} ->
          "[investigation #{job_id} — PARTIAL (#{reads_note}): the job could not answer in full; what it did and did not establish follows]"

        {"blocked", _} ->
          "[investigation #{job_id} — BLOCKED (#{reads_note}): a tool refused the job; what it established before that follows]"

        {"error", _} ->
          "[investigation #{job_id} — ENDED WITHOUT AN ANSWER (#{reads_note}): the job stopped before calling done]"

        {"halted", _} ->
          "[investigation #{job_id} — HALTED by the runtime (#{reads_note}): the job repeated one call until the guard stopped it, before writing an answer; the runtime's note and the last record it held follow]"

        {other, _} ->
          "[investigation #{job_id} — #{String.upcase(to_string(other))} (#{reads_note})]"
      end

    body =
      if body == "" do
        case inv["question"] do
          q when is_binary(q) ->
            "Nothing was established about: \"#{String.slice(q, 0, 200)}\". The record of the attempt is job_record get #{job_id}."

          _ ->
            "Nothing was established. The record of the attempt is job_record get #{job_id}."
        end
      else
        body
      end

    head <> "\n" <> body
  end

  defp partly_read_note(grade) do
    [
      if(grade.named_unread != [],
        do:
          "it names #{Enum.join(grade.named_unread, ", ")} without having read #{if length(grade.named_unread) == 1, do: "it", else: "them"}"
      ),
      if(grade.cut_read != [],
        do:
          "it says what is absent from #{Enum.join(grade.cut_read, ", ")} past a page break (\"N more step line(s) not shown\") it did not follow"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp clip(s) when byte_size(s) > @push_clip, do: String.slice(s, 0, @push_clip) <> " …"
  defp clip(s), do: s
  @doc false
  def close({:done, %{} = r}), do: close(r)
  def close(%{auto_done: :completion_condition} = r), do: close(Map.delete(r, :auto_done))

  def close(%{auto_done: reason, result: text}) when not is_nil(reason),
    do: {to_string(text || ""), "halted"}

  def close(%{result: text, status: status}),
    do: {to_string(text || ""), to_string(status || "complete")}

  def close(%{"result" => text, "status" => status}),
    do: {to_string(text || ""), to_string(status || "complete")}

  def close(%{result: text}), do: {to_string(text || ""), "complete"}
  def close({:error, :budget_exceeded}), do: {"", "partial"}
  def close({:error, _reason}), do: {"", "error"}
  def close(_), do: {"", "error"}

  defp push("telegram_operator", conv_id, message, job_id, status, class) do
    push_fn =
      Application.get_env(:crane, :investigation_push_fn, &Crane.Channels.Telegram.push_reply/4)

    push_fn.(conv_id, message, "investigator",
      record: %{
        kind: "investigation",
        origin: "investigator",
        ref: %{job_id: job_id},
        summary: "investigation #{job_id}: #{status}, #{class}",
        solicits_reply: false
      }
    )
  end

  defp push("operator" = channel, conv_id, message, job_id, status, class) do
    ConversationHistory.record_push(channel, conv_id, message, %{
      "push_kind" => "investigation",
      "origin" => "investigator",
      "ref" => %{"job_id" => job_id},
      "summary" => "investigation #{job_id}: #{status}, #{class}"
    })

    Crane.Channels.Outbox.push("operator", %{
      text: message,
      source: "investigation",
      conversation_id: conv_id && to_string(conv_id),
      context: %{job_id: job_id, status: status}
    })
  end

  defp push(channel, conv_id, message, job_id, status, class) when is_binary(channel) do
    ConversationHistory.record_push(channel, conv_id, message, %{
      "push_kind" => "investigation",
      "origin" => "investigator",
      "ref" => %{"job_id" => job_id},
      "summary" => "investigation #{job_id}: #{status}, #{class}"
    })
  end

  defp push(_, _, _, _, _, _), do: :ok

  @spec chat_section({:started, String.t()} | term()) :: [{atom(), String.t()}]
  def chat_section({:started, job_id}) do
    [
      {:investigation,
       "[INVESTIGATION UNDER WAY]\nThis message asks what happened. A separate investigation job, #{job_id}, is reading the records on a stronger model and its findings will be pushed into this chat when it finishes (a message starting \"[investigation #{job_id}\"). In your reply, say that in one sentence and name the job id. Do not investigate yourself and do not guess at the answer: anything you say about what happened that the investigation later contradicts is a false report."}
    ]
  end

  def chat_section(_), do: []
end
