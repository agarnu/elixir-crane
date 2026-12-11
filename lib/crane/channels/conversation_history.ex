# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.ConversationHistory do
  @moduledoc """
  Stores and reads conversation transcripts for chat channels as append-only JSON lines, one
  file per channel and conversation. It only operates on channels allowed by the memory
  channel configuration and can be switched off by config. Writes cover user and assistant
  turns, push notices, and outcomes of background continuation jobs, with reported obligations
  stamped and long text clipped before storage. Reads list turns, open obligations, and recent
  effects, and build a bounded history block with optional semantic recall of older turns.
  Write failures are logged and the caller still receives :ok.

  - record/5 and record_exchange/6 append user and assistant turns
  - record_push/4 appends system notices marked as pushes
  - note_continuation/3 records how a background continuation job ended
  - turns/2, recent/3 and block/3 read history back for prompts
  - fit/2 and render/2 bound and format turns for context
  """

  require Logger

  alias Crane.Discovery.{Index, Lexical}
  alias Crane.Permissions.ChannelPolicy
  alias Crane.Retrieval.Fusion
  @default_channels ["telegram", "engineer", "operator"]
  @default_recent 12
  @tail_bytes 64_000
  @turn_clip 400
  @block_chars 4_000
  @store_clip 4_000
  @default_semantic_floor 0.60
  @default_semantic_limit 3
  @warm_turns_per_conversation 400

  @type turn :: %{String.t() => term()}

  @spec memory_channels() :: [String.t()]
  def memory_channels, do: config(:conversation_memory_channels, @default_channels)

  @spec enabled?(term()) :: boolean()
  def enabled?(channel) do
    base = ChannelPolicy.base_channel(channel)
    config(:conversation_memory, true) and is_binary(base) and base in memory_channels()
  end

  @spec base_path() :: String.t()
  def base_path do
    case config(:conversation_history_path, nil) do
      path when is_binary(path) ->
        path

      _ ->
        Path.join(config(:context_history_path, "/tmp/crane-context-history"), "conversations")
    end
  end

  @spec key(String.t(), term()) :: String.t()
  def key(channel, conversation_id) do
    "conv-" <> safe(ChannelPolicy.base_channel(channel)) <> "-" <> safe(conversation_id)
  end

  @spec record(String.t(), term(), String.t(), String.t(), map()) :: :ok
  def record(channel, conversation_id, role, text, meta \\ %{})

  def record(channel, conversation_id, role, text, meta)
      when is_binary(text) and is_binary(role) do
    trimmed = String.trim(text)

    if trimmed == "" or is_nil(conversation_id) do
      :ok
    else
      turn =
        %{
          "at" => DateTime.to_iso8601(DateTime.utc_now()),
          "role" => role,
          "text" => store_text(trimmed),
          "channel" => channel,
          "conversation_id" => to_string(conversation_id)
        }
        |> Map.merge(stringify(meta))

      path = path_for(channel, conversation_id)
      File.mkdir_p!(Path.dirname(path))

      case File.write(path, Jason.encode!(turn) <> "\n", [:append]) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[conv_hist] append failed for #{Path.basename(path)}: #{inspect(reason)}"
          )

          :ok
      end
    end
  rescue
    e ->
      Logger.warning("[conv_hist] record crashed: #{Exception.message(e)}")
      :ok
  end

  def record(_channel, _conversation_id, _role, _text, _meta), do: :ok

  @spec record_exchange(String.t(), term(), String.t(), String.t(), map()) :: :ok
  def record_exchange(
        channel,
        conversation_id,
        user_text,
        reply_text,
        meta \\ %{},
        user_meta \\ %{}
      ) do
    if enabled?(channel) do
      user_meta = stringify(user_meta || %{})
      record(channel, conversation_id, "user", user_text, user_meta)

      meta =
        case user_meta do
          %{"at" => at} when is_binary(at) -> Map.put_new(stringify(meta || %{}), "asked_at", at)
          _ -> meta
        end

      record(
        channel,
        conversation_id,
        "assistant",
        reply_text,
        stamp_reported(channel, conversation_id, reply_text, meta)
      )
    end

    :ok
  end

  defp stamp_reported(channel, conversation_id, text, meta) do
    meta = stringify(meta || %{})

    with true <- Crane.Channels.ConversationLedger.path_report_channel?(channel),
         [_ | _] = snapshot <- meta["obligations"],
         mark = %{
           "by" => "path",
           "at" => DateTime.to_iso8601(DateTime.utc_now()),
           "job_id" => meta["job_id"]
         },
         {marked, [_ | _] = handles} <-
           Crane.Jobs.Obligations.mark_reported(snapshot, to_string(text), mark) do
      for %{"handle" => h, "root" => root, "reported" => [m | _]} <- marked,
          h in handles,
          is_binary(root),
          do: Crane.Jobs.Obligations.note_reported(root, h, m)

      Crane.EventLog.append("channel:conversation_ledger", "obligation_reported", %{
        channel: channel,
        conversation_id: to_string(conversation_id),
        job_id: meta["job_id"],
        handles: handles,
        names: for(%{"handle" => h, "reported" => [m | _]} <- marked, h in handles, do: m["name"])
      })

      Map.put(meta, "obligations", marked)
    else
      _ -> meta
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.stamp_reported", e)
      stringify(meta || %{})
  end

  @spec record_push(String.t(), term(), String.t(), map()) :: :ok
  def record_push(channel, conversation_id, text, meta \\ %{}) do
    if enabled?(channel) do
      meta = stringify(meta)

      text =
        case String.trim(to_string(text || "")) do
          "" -> "(no caption)"
          t -> t
        end

      record(
        channel,
        conversation_id,
        "system",
        text,
        meta |> Map.put("path", "push") |> Map.put_new("push_kind", "notice")
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec push?(turn()) :: boolean()
  def push?(%{"role" => "system", "path" => "push"}), do: true
  def push?(_), do: false

  @spec note_continuation(String.t(), map(), {:done, term()} | {:error, term()}) :: :ok | :ignored
  def note_continuation(job_id, payload, outcome) when is_binary(job_id) and is_map(payload) do
    fork_meta = get(payload, :phase_fork_meta)
    channel = get(payload, :channel)
    conversation_id = get(payload, :conversation_id)

    if is_map(fork_meta) and is_binary(channel) and not is_nil(conversation_id) and
         enabled?(channel) do
      meta = job_id |> safe_job_meta() |> ensure_ending_record(job_id, payload)
      effects = Map.get(meta, :effects) || []
      ledger = Map.get(meta, :effect_ledger) || []
      obligations = Map.get(meta, :obligations) || []
      v = Map.get(meta, :verification) || %{}
      origin = get(fork_meta, :record_id)
      outstanding = safe_outstanding(obligations)

      status =
        case outcome do
          {:done, _} -> to_string(Map.get(v, :done_status) || "unstated")
          {:error, :budget_exceeded} -> "stopped at its step limit"
          {:error, _} -> "failed"
        end

      text =
        "background job #{job_id} (a continuation of " <>
          origin_phrase(channel, conversation_id, get(fork_meta, :origin_job_id), origin) <>
          ") ended #{status}" <>
          case {effects, Map.get(meta, :failure)} do
            {[], f} when is_binary(f) and f != "" ->
              " with no external effect — record: " <> f <> "."

            {[], _} ->
              " with no external effect."

            {es, _} ->
              " — record: " <> Enum.join(es, "; ") <> "."
          end <>
          case outstanding do
            [] -> ""
            lines -> " Still outstanding from this request: " <> Enum.join(lines, "; ") <> "."
          end

      record(channel, conversation_id, "system", text, %{
        "path" => "continuation",
        "job_id" => job_id,
        "done_status" => status,
        "effects" => effects,
        "effect_ledger" => Enum.map(ledger, &ledger_entry_to_map/1),
        "obligations" => obligations
      })

      Logger.info(
        "[conv_hist] recorded continuation #{job_id} into #{key(channel, conversation_id)}"
      )

      :ok
    else
      :ignored
    end
  rescue
    e ->
      Logger.warning(
        "[conv_hist] note_continuation crashed for #{job_id}: #{Exception.message(e)}"
      )

      :ignored
  catch
    :exit, _ -> :ignored
  end

  def note_continuation(_job_id, _payload, _outcome), do: :ignored

  defp ensure_ending_record(meta, job_id, payload) do
    if Map.has_key?(meta, :effects) do
      meta
    else
      turns = safely(fn -> Crane.ContextBuffer.get(job_id) end, [])

      Map.merge(meta, %{
        effects: safely(fn -> Crane.Jobs.ReportCheck.effects(turns) end, []),
        failure: safely(fn -> Crane.Jobs.ReportCheck.last_failure(turns) end, nil),
        effect_ledger: safely(fn -> Crane.Jobs.EffectLedger.completed(turns) end, []),
        obligations:
          safely(
            fn ->
              payload
              |> Crane.Jobs.Obligations.root_for(job_id)
              |> Crane.Jobs.Obligations.snapshot()
            end,
            []
          )
      })
    end
  end

  defp safely(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end

  defp safe_outstanding(obligations) when is_list(obligations) do
    [obligations]
    |> Crane.Jobs.Obligations.fold_outstanding()
    |> Crane.Jobs.Obligations.render_outstanding()
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.safe_outstanding", e)
      []
  end

  defp safe_outstanding(_), do: []

  @spec open_obligations(String.t(), term()) :: [map()]
  def open_obligations(channel, conversation_id) do
    if enabled?(channel) do
      all = channel |> turns(conversation_id) |> Enum.reject(&push?/1)
      snapshots = fn ts -> Enum.map(ts, fn t -> t["obligations"] || [] end) end

      all
      |> Enum.take(-config(:conversation_recent, @default_recent))
      |> Enum.reverse()
      |> snapshots.()
      |> Crane.Jobs.Obligations.fold_inheritable(snapshots.(all))
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.open_obligations", e)
      []
  end

  defp origin_phrase(channel, conversation_id, origin_job_id, record_id)
       when is_binary(origin_job_id) do
    turns = turns(channel, conversation_id)

    case Enum.find_index(turns, fn t ->
           t["role"] == "assistant" and t["job_id"] == origin_job_id
         end) do
      nil ->
        "your earlier reply (job #{origin_job_id}#{if record_id, do: ", #{record_id}", else: ""})"

      idx ->
        reply = Enum.at(turns, idx)
        asked = asked_turn(turns, idx)

        ask =
          case asked do
            %{"role" => "user", "text" => t} when is_binary(t) and t != "" ->
              " to \"#{String.slice(t, 0, 80)}#{if String.length(t) > 80, do: "…", else: ""}\""

            _ ->
              ""
          end

        "your #{clock(reply["at"])} reply#{ask} (job #{origin_job_id})"
    end
  rescue
    _ -> "your earlier reply (job #{origin_job_id})"
  end

  defp origin_phrase(_channel, _conversation_id, _origin_job_id, record_id),
    do: "your earlier reply" <> if(record_id, do: ", #{record_id}", else: "")

  @spec asked_turn([turn()], non_neg_integer()) :: turn() | nil
  def asked_turn(turns, idx) when is_list(turns) and is_integer(idx) and idx >= 0 do
    reply = Enum.at(turns, idx) || %{}
    before = turns |> Enum.take(idx) |> Enum.reverse()

    by_stamp =
      case reply["asked_at"] do
        at when is_binary(at) -> Enum.find(before, &(&1["role"] == "user" and &1["at"] == at))
        _ -> nil
      end

    by_stamp ||
      Enum.reduce_while(before, nil, fn
        %{"role" => "user"} = t, _ -> {:halt, t}
        %{"role" => "assistant"}, _ -> {:halt, nil}
        _, acc -> {:cont, acc}
      end)
  end

  def asked_turn(_, _), do: nil

  @spec list() :: [{String.t(), String.t(), [turn()]}]
  def list do
    base = base_path()

    case File.ls(base) do
      {:ok, names} ->
        names
        |> Enum.filter(&(String.starts_with?(&1, "conv-") and String.ends_with?(&1, ".jsonl")))
        |> Enum.sort()
        |> Enum.flat_map(fn name ->
          turns = tail_turns(Path.join(base, name))

          case Enum.find(turns, &(is_binary(&1["channel"]) and is_binary(&1["conversation_id"]))) do
            %{"channel" => ch, "conversation_id" => id} -> [{ch, id, turns}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.list", e)
      []
  end

  @spec recent_effects?(String.t(), term()) :: {true, pos_integer()} | false
  def recent_effects?(channel, conversation_id) do
    if enabled?(channel) do
      n =
        channel
        |> recent(conversation_id)
        |> Enum.count(fn t -> match?([_ | _], t["effects"]) end)

      if n > 0, do: {true, n}, else: false
    else
      false
    end
  rescue
    _ -> false
  end

  @spec inherited_effects(String.t(), term()) :: [map()]
  def inherited_effects(channel, conversation_id) do
    if enabled?(channel) do
      channel
      |> recent(conversation_id)
      |> Enum.flat_map(fn t ->
        (t["effect_ledger"] || [])
        |> Enum.flat_map(&ledger_entry_from_map(&1, t))
      end)
      |> Enum.uniq_by(&Crane.Jobs.EffectLedger.entry_key/1)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.inherited_effects", e)
      []
  end

  defp ledger_entry_to_map(%{} = e) do
    %{
      "tool" => Map.get(e, :tool) || Map.get(e, "tool"),
      "identity" => Map.get(e, :identity) || Map.get(e, "identity") || %{},
      "step" => Map.get(e, :step) || Map.get(e, "step")
    }
    |> put_if("stamps", Crane.Jobs.EffectLedger.refinement(e, "stamps"))
    |> put_if(
      "output",
      e
      |> Crane.Jobs.EffectLedger.refinement("output")
      |> then(&(is_binary(&1) && String.slice(&1, 0, 600)))
    )
  end

  defp ledger_entry_to_map(_), do: %{}

  defp put_if(map, _key, v) when v in [nil, false, "", %{}], do: map
  defp put_if(map, key, v), do: Map.put(map, key, v)

  defp ledger_entry_from_map(%{"tool" => tool, "identity" => identity} = entry, turn)
       when is_binary(tool) and is_map(identity) do
    [
      %{
        tool: tool,
        identity: identity,
        step: nil,
        source: :conversation,
        at: turn["at"],
        job_id: turn["job_id"],
        detail: Enum.find(turn["effects"] || [], &String.starts_with?(&1, tool <> " ok"))
      }
      |> Map.merge(Crane.Jobs.EffectLedger.refinements_from_map(entry))
    ]
  end

  defp ledger_entry_from_map(_, _), do: []

  defp safe_job_meta(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.safe_job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("conversation_history.safe_job_meta", {:exit, reason})
      %{}
  end

  defp get(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp get(_, _), do: nil

  @spec turns(String.t(), term()) :: [turn()]
  def turns(channel, conversation_id) do
    tail_turns(path_for(channel, conversation_id))
  end

  defp tail_turns(path) do
    case File.stat(path) do
      {:ok, %{size: size}} ->
        offset = max(size - @tail_bytes, 0)

        path
        |> read_from(offset)
        |> String.split("\n", trim: true)
        |> then(fn lines -> if offset > 0, do: Enum.drop(lines, 1), else: lines end)
        |> Crane.Jsonl.rows_of(tag: "conversation_history.tail", file: path, accept: &turn?/1)
        |> chronological()

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.tail_turns", e)
      []
  end

  defp chronological(turns) do
    if Enum.all?(turns, &is_binary(&1["at"])),
      do: Enum.sort_by(turns, & &1["at"]),
      else: turns
  end

  @spec recent(String.t(), term(), pos_integer()) :: [turn()]
  def recent(channel, conversation_id, limit \\ nil) do
    limit = limit || config(:conversation_recent, @default_recent)
    channel |> turns(conversation_id) |> Enum.reject(&push?/1) |> Enum.take(-limit)
  end

  @spec conversations() :: [String.t()]
  def conversations do
    base_path()
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
    |> Enum.map(&Path.basename(&1, ".jsonl"))
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.conversations", e)
      []
  end

  @preamble """
  RECENT CONVERSATION — the verbatim transcript of this same chat, recorded \
  by the channel adapter as the messages were exchanged and read mechanically \
  at answer time. Authoritative: answer "what did I say", "what did we just \
  discuss", "repeat that" and any other question about earlier messages from \
  these lines. Lines marked `them:` are the sender's earlier messages; lines \
  marked `you:` are your own earlier replies — a record of what you SAID, not \
  of what is true. Lines marked `system:` are the runtime's own mechanical \
  record of what a background continuation of one of your replies did \
  afterwards (what it delivered, where, with what receipt): facts, not \
  claims, and they supersede any earlier `you` line that said the work was \
  still pending. A `system:` line that opens with [crane sent this chat …] \
  is a message or file crane itself sent into this chat outside a reply — a \
  sign-off request, a delivery, a notice — with the petition or job \
  it came from. The sender has seen it, and their next message is often \
  their answer to it: read "that one", "the second image", "approve", \
  "yes" against the latest of these lines first, and act on the id the line \
  names. Each day's lines sit under a date header that says how long ago \
  that day was. The message to answer is the one given after this \
  transcript, and only that one: a question from an earlier day is history \
  however it ended, to be taken up again only if the new message asks for \
  it. A `you` line tagged [reported blocked …], [claimed …, \
  unverified] or [answered without tools] was a claim you made then with no \
  checked tool result behind it: it does not establish that the block still \
  holds, and you must not repeat it without re-checking with a tool now. A tag \
  saying CONTRADICTED means your own tool record showed the opposite of what \
  you said. A {record: …} note is the mechanical record of what that reply's \
  job actually did: the effects it landed, or — on a reply that reported \
  blocked or partial — the last tool call that failed and the error it \
  returned. Trust it over the words next to it; where a {record: …} names a \
  different error than the words beside it do, the record is what happened \
  and the words are not, and you must not carry those words forward as this \
  turn's reason. A {job: …} note is the runtime's too: the job behind that \
  reply and the tools it called ("called no tool": it checked and changed \
  nothing). Asked whether something was done, read that job with \
  job_record, not the words. A note \
  reading {claimed, not a record: …} or [claimed, not a \
  record: …] inside one of your own lines is text you wrote then in the \
  record's format — it is not the runtime's record and backs nothing. Do NOT invent \
  messages that are not listed, and do not claim you have no memory of this \
  conversation — the lines below ARE your memory of it. If what is being asked \
  about is not in the lines below, say that it is not in the part of the \
  conversation you can see, rather than guessing at it.
  """

  @recall_preamble """
  EARLIER IN THIS CONVERSATION — older messages retrieved because they \
  resemble the current one. They may be from a much earlier session and are \
  NOT contiguous with the transcript above; treat them as recalled fragments, \
  quote them only if relevant, and never present them as recent.
  """

  @spec block(String.t(), term(), String.t()) :: String.t() | nil
  def block(channel, conversation_id, query \\ "") do
    if enabled?(channel) do
      all = channel |> turns(conversation_id) |> coalesce_pushes()
      limit = config(:conversation_recent, @default_recent)
      window = Enum.take(all, -limit)
      now = DateTime.utc_now()

      case window do
        [] ->
          nil

        _ ->
          older = all |> Enum.take(max(length(all) - limit, 0)) |> Enum.reject(&push?/1)
          recalled = semantic_recall(query, older)

          [
            if(recalled != [], do: @recall_preamble <> "\n" <> render(recalled, now)),
            @preamble <> "\n" <> render(fit(window, now), now) <> "\n" <> now_line(now)
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n\n")
      end
    end
  rescue
    e ->
      Logger.warning("[conv_hist] block build failed: #{Exception.message(e)}")
      nil
  end

  @doc false
  def block_preamble, do: @preamble

  @doc false
  def fit(window, now \\ nil) do
    tail = if now, do: String.length(now_line(now)) + 1, else: 0

    Enum.reduce_while(0..max(length(window) - 1, 0), window, fn drop, _acc ->
      kept = Enum.drop(window, drop)

      if String.length(render(kept, now)) + tail <= @block_chars or length(kept) <= 1,
        do: {:halt, kept},
        else: {:cont, kept}
    end)
  end

  @doc false
  def render(turns, now \\ nil)

  def render(turns, nil), do: Enum.map_join(turns, "\n", &render_turn/1)

  def render(turns, %DateTime{} = now) do
    turns
    |> Enum.chunk_by(&day(&1["at"]))
    |> Enum.map_join("\n", fn [first | _] = group ->
      lines = Enum.map_join(group, "\n", &render_turn/1)

      case day_header(day(first["at"]), now) do
        nil -> lines
        header -> header <> "\n" <> lines
      end
    end)
  end

  @doc false
  def now_line(%DateTime{} = now),
    do:
      "— now: #{Date.to_iso8601(DateTime.to_date(now))} #{now |> DateTime.to_iso8601() |> clock()} UTC —"

  defp day(at) when is_binary(at) do
    case Date.from_iso8601(String.slice(at, 0, 10)) do
      {:ok, d} -> d
      _ -> nil
    end
  end

  defp day(_), do: nil

  defp day_header(nil, _now), do: nil

  defp day_header(%Date{} = d, now) do
    age =
      case Date.diff(DateTime.to_date(now), d) do
        0 -> "today"
        1 -> "yesterday"
        n when n > 1 -> "#{n} days ago"
        _ -> nil
      end

    "— #{Date.to_iso8601(d)}#{if age, do: ", " <> age, else: ""} —"
  end

  @doc false
  def coalesce_pushes(turns) do
    turns
    |> Enum.reduce([], fn t, acc ->
      case {media_push?(t), acc} do
        {true, [%{"items" => items} = group | rest]} ->
          if push_group(group) == push_group(t),
            do: [Map.put(group, "items", items ++ [push_item(t)]) | rest],
            else: [Map.put(t, "items", [push_item(t)]) | acc]

        {true, _} ->
          [Map.put(t, "items", [push_item(t)]) | acc]

        _ ->
          [t | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp media_push?(t), do: push?(t) and t["push_kind"] == "media"
  defp push_group(t), do: {t["origin"], group_ref(t["ref"]), day(t["at"])}

  defp group_ref(%{} = ref), do: Map.delete(ref, "test")
  defp group_ref(ref), do: ref

  defp push_item(t),
    do: %{"file" => t["file"], "text" => t["text"], "message_id" => t["message_id"]}

  @doc false
  def render_turn(t) do
    case t["role"] do
      "assistant" ->
        try do
          "[#{clock(t["at"])}] you#{tag(t)}: #{body(t)}#{record_note(t)}#{job_note(t)}"
        rescue
          e ->
            Logger.warning(
              "[conv_hist] turn annotation failed (#{Exception.message(e)}); rendering the line untagged"
            )

            "[#{clock(t["at"])}] you [annotation unavailable]: #{clip_turn(t["text"] || "")}"
        end

      "system" ->
        if push?(t) do
          try do
            "[#{clock(t["at"])}] system: #{push_lead(t)} #{push_body(t)}"
          rescue
            _ ->
              "[#{clock(t["at"])}] system: [crane sent this chat a message] #{clip_turn(t["text"] || "")}"
          end
        else
          "[#{clock(t["at"])}] system: #{clip_turn(t["text"] || "")}"
        end

      _ ->
        "[#{clock(t["at"])}] them: #{clip_turn(t["text"] || "")}"
    end
  end

  @push_clip 600
  @push_item_clip 220
  @push_items_shown 12

  defp push_lead(t) do
    what =
      case {t["push_kind"], t["items"]} do
        {"signoff_request", _} -> "a sign-off request"
        {"signoff_explain", _} -> "the explanation of a sign-off request"
        {"signoff_decided", _} -> "the receipt for a sign-off answer it enacted"
        {"signoff_query", _} -> "the note that a question about a sign-off left it open"
        {"signoff_reminder", _} -> "a reminder of a sign-off still waiting"
        {"media", [_, _ | _] = items} -> "#{length(items)} files, in this order"
        {"media", _} -> "a file"
        {"closing_note", _} -> "a closing note"
        _ -> "a notice"
      end

    ref = if match?([_, _ | _], t["items"]), do: group_ref(t["ref"]), else: t["ref"]

    from =
      [origin_label(t["origin"]) | ref_labels(ref)]
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> ""
        parts -> " — " <> Enum.join(parts, ", ")
      end

    asks = if t["solicits_reply"] == true, do: "; it asks for a reply", else: ""
    "[crane sent this chat #{what}#{from}#{asks}]"
  end

  defp origin_label(o) when is_binary(o) do
    if o == "" or Regex.match?(~r/^-?\d+$/, o), do: nil, else: "from " <> o
  end

  defp origin_label(_), do: nil

  @ref_words [
    {"petition", "petition"},
    {"job_id", "job"},
    {"channel", "on channel"},
    {"experiment", "experiment"}
  ]

  defp ref_labels(%{} = ref) do
    for {k, words} <- @ref_words, v = ref[k], is_binary(v) or is_integer(v), do: "#{words} #{v}"
  end

  defp ref_labels(_), do: []

  defp push_body(%{"items" => [_, _ | _] = items}) do
    shown = Enum.take(items, @push_items_shown)

    listed =
      shown
      |> Enum.with_index(1)
      |> Enum.map_join(" ", fn {i, n} ->
        "#{n}. #{i["file"] || "file"} \"#{i["text"] |> to_string() |> one_line() |> clip_middle(@push_item_clip)}\""
      end)

    more = length(items) - length(shown)
    listed <> if(more > 0, do: " (and #{more} more)", else: "")
  end

  defp push_body(%{"push_kind" => "media"} = t),
    do:
      "#{t["file"] || "file"} \"#{t["text"] |> to_string() |> one_line() |> String.slice(0, @turn_clip)}\""

  defp push_body(%{"summary" => summary}) when is_binary(summary) and summary != "",
    do: String.slice(summary, 0, @push_clip)

  defp push_body(t), do: String.slice(t["text"] || "", 0, @push_clip)

  defp clip_middle(text, n) do
    if String.length(text) <= n do
      text
    else
      half = div(n - 3, 2)
      String.slice(text, 0, half) <> " … " <> String.slice(text, -half, half)
    end
  end

  defp one_line(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  @claim_marking_default :marked

  defp marking, do: config(:conversation_claim_marking, @claim_marking_default)

  @doc false
  def tag(t) do
    if marking() == :plain, do: "", else: claim_tag(t)
  end

  defp claim_tag(t) do
    status = t["done_status"]
    verdict = t["report_verdict"]
    effects = t["effects"] || []

    cond do
      t["path"] == "bypass" ->
        " [answered without tools — an unchecked reply]"

      t["path"] == "interceptor" ->
        " [answered from injected source or state — no tool ran]"

      t["path"] == "vision" ->
        " [an image analysis from one completion — no tool ran]"

      t["auto_done"] == true ->
        " [halted by the repeat guard — not an answer]"

      verdict == "contradicted" ->
        " [reported #{status || "done"} — CONTRADICTED by your own record: " <>
          Enum.join(t["report_evidence"] || [], "; ") <> "]"

      status == "blocked" and verdict == "grounded" ->
        " [reported blocked — a tool result backed it then]"

      status == "blocked" ->
        " [reported blocked — your claim then, unverified]"

      status == "partial" ->
        " [reported partial]"

      verdict == "unverified" and status in ["complete", "unstated"] ->
        clauses =
          (t["report_evidence"] || [])
          |> Enum.take(2)
          |> Enum.map_join("; ", &"\"#{String.slice(&1, 0, 100)}\"")

        " [claimed #{status} — unverified; the record backs none of: " <> clauses <> "]"

      status in ["complete", "unstated"] and t["evidence"] in ["none", nil] and effects != [] ->
        " [claimed complete, unverified]"

      true ->
        ""
    end
  end

  defp body(t) do
    if marking() == :omit and withhold?(t) do
      "[withheld: a claim of inability you made then that no tool result backed — re-check with a tool]"
    else
      (t["text"] || "") |> clip_turn() |> neutralise_forged_record()
    end
  end

  defp clip_turn(text) do
    n = String.length(text)

    if n > @turn_clip,
      do:
        String.slice(text, 0, @turn_clip) <>
          " [… #{n - @turn_clip} more characters of this turn not shown here]",
      else: text
  end

  @doc false
  def store_text(text) do
    n = String.length(text)

    if n > @store_clip,
      do:
        String.slice(text, 0, @store_clip) <>
          " [… #{n - @store_clip} more characters of this turn were not stored]",
      else: text
  end

  @forged_record_re ~r/([\{\[])\s*(?:record|job)\s*:/i

  @doc false
  def neutralise_forged_record(text) when is_binary(text),
    do: Regex.replace(@forged_record_re, text, "\\1claimed, not a record:")

  def neutralise_forged_record(other), do: other

  defp withhold?(t) do
    t["report_verdict"] == "contradicted" or
      (t["done_status"] == "blocked" and t["report_verdict"] != "grounded") or
      (t["path"] == "bypass" and t["denial"] == true)
  end

  defp record_note(t) do
    if marking() == :plain do
      ""
    else
      case {t["effects"], failure_note(t)} do
        {[_ | _] = effects, _} ->
          " {record: " <> Enum.join(effects, "; ") <> "}"

        {_, f} when is_binary(f) and f != "" ->
          " {record: " <> String.slice(f, 0, @turn_clip) <> "}"

        _ ->
          ""
      end
    end
  end

  defp failure_note(t) do
    if t["done_status"] in ["blocked", "partial"], do: t["failure"]
  end

  @job_note_tools 4

  defp job_note(t) do
    case {marking(), t["job_id"]} do
      {:plain, _} ->
        ""

      {_, id} when is_binary(id) and id != "" ->
        case t["tools_called"] do
          [] ->
            " {job: #{id}; called no tool}"

          [_ | _] = tools ->
            more = if length(tools) > @job_note_tools, do: ", …", else: ""

            " {job: #{id}; called #{tools |> Enum.take(@job_note_tools) |> Enum.join(", ")}#{more}}"

          _ ->
            " {job: #{id}}"
        end

      _ ->
        ""
    end
  end

  @spec semantic_recall(String.t(), [turn()], keyword()) :: [turn()]
  def semantic_recall(query, older, opts \\ [])

  def semantic_recall(query, older, opts) when is_binary(query) and is_list(older) do
    cond do
      not config(:conversation_semantic_recall, false) -> []
      older == [] or String.trim(query) == "" -> []
      true -> do_recall(query, older, opts)
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.semantic_recall", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("conversation_history.semantic_recall", {:exit, reason})
      []
  end

  def semantic_recall(_query, _older, _opts), do: []

  defp do_recall(query, older, opts) do
    floor = config(:conversation_relevance_floor, @default_semantic_floor)
    limit = Keyword.get(opts, :limit, config(:conversation_recall_limit, @default_semantic_limit))

    entries = entries(older)
    by_name = Map.new(entries, &{&1.name, &1})

    case Index.score(query, entries, Keyword.take(opts, [:embed_query])) do
      {:ok, %{scores: scores}} when map_size(scores) > 0 ->
        candidates =
          scores
          |> Enum.filter(fn {_n, s} -> s >= floor end)
          |> Enum.map(&elem(&1, 0))
          |> MapSet.new()

        if MapSet.size(candidates) == 0 do
          []
        else
          semantic_ranked =
            scores
            |> Enum.filter(fn {n, _} -> MapSet.member?(candidates, n) end)
            |> Enum.sort_by(fn {_n, s} -> -s end)
            |> Enum.map(&elem(&1, 0))

          lexical_ranked =
            query
            |> Lexical.rank(entries)
            |> Enum.filter(&MapSet.member?(candidates, &1.entry.name))
            |> Enum.map(& &1.entry.name)

          Fusion.rrf_ranked([lexical_ranked, semantic_ranked])
          |> Enum.take(limit)
          |> Enum.map(fn {name, _} -> Map.fetch!(by_name, name).turn end)
          |> Enum.sort_by(& &1["at"])
        end

      _ ->
        []
    end
  end

  @spec entries([turn()]) :: [map()]
  def entries(turns) do
    turns
    |> Enum.with_index()
    |> Enum.map(fn {t, i} ->
      text = t["text"] || ""

      %{
        name: "turn-#{i}-#{:erlang.phash2(t["at"])}",
        id: "turn-#{i}",
        kind: :turn,
        description: text,
        capabilities: [],
        tags: [],
        params: [],
        chunks: [{:turn, text}],
        turn: t
      }
    end)
  end

  @spec chunk_texts() :: [String.t()]
  def chunk_texts do
    if config(:conversation_semantic_recall, false) do
      base = base_path()

      conversations()
      |> Enum.flat_map(fn key ->
        base
        |> Path.join(key <> ".jsonl")
        |> Crane.Jsonl.rows(tag: "conversation_history.chunk_texts", accept: &turn?/1)
        |> Enum.take(-@warm_turns_per_conversation)
        |> Enum.map(& &1["text"])
      end)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_history.chunk_texts", e)
      []
  end

  defp path_for(channel, conversation_id) do
    Path.join(base_path(), key(channel, conversation_id) <> ".jsonl")
  end

  defp read_from(path, 0), do: File.read!(path)

  defp read_from(path, offset) do
    {:ok, fd} = :file.open(path, [:read, :binary])

    try do
      {:ok, data} = :file.pread(fd, offset, @tail_bytes + 1)
      data
    after
      :file.close(fd)
    end
  end

  defp turn?(%{"role" => _, "text" => _}), do: true
  defp turn?(_), do: false

  defp clock(at) when is_binary(at), do: String.slice(at, 11, 5)
  defp clock(_), do: "--:--"

  defp safe(nil), do: "unknown"

  defp safe(value) do
    value
    |> to_string()
    |> String.replace(~r/[^A-Za-z0-9_-]/, "_")
    |> String.slice(0, 64)
  end

  defp stringify(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp stringify(_), do: %{}

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
