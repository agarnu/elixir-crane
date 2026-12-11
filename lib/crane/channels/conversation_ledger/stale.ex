# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.ConversationLedger.Stale do
  @moduledoc """
  Periodic sweep over open items in conversation ledgers. It scans recently modified
  conversation history files for telegram and engineer channels, finds open items that have
  gone stale, and classifies each one as closed, still resolving, escalated, or due for a call
  to its owner, subject to a per-tick call budget. Probe conversations and probe items are
  excluded from routing and only counted. Each sweep with results is recorded to the event
  log. Failures go to the fail-soft recorder and tick returns :error instead of raising.

  - tick/1 runs one sweep and returns counts, or :disabled when the ledger is turned off.
  - conversations/1 lists the non-probe conversations found in the scan window.
  - stale?/2 reports whether an open item started long enough ago to count as stale.
  - Config keys: conversation_ledger, conversation_ledger_calls_per_tick,
    conversation_ledger_sweep_days.
  """

  require Logger

  alias Crane.Channels.{ConversationHistory, ConversationLedger}
  alias Crane.Context.Provenance

  @default_calls_per_tick 3
  @default_recheck_ms 24 * 3_600_000
  @default_silent_ms 15 * 60_000
  @default_sweep_days 7
  @loop_warnings 2
  @default_retry_ms 50 * 60_000
  @carry_fresh_bytes 24_000
  @carry_quote 300
  @routing_routes ["owner_called", "still_resolving", "escalated"]

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Application.get_env(:crane, :conversation_ledger, true) == false do
      :disabled
    else
      now = Keyword.get(opts, :now, DateTime.utc_now())

      {convs, probe_convs} =
        case Keyword.fetch(opts, :conversations) do
          {:ok, given} ->
            {given, 0}

          :error ->
            Enum.split_with(scan(opts), fn {_ch, conv} -> not probe_conversation?(conv) end)
            |> then(fn {k, p} -> {k, length(p)} end)
        end

      budget =
        Application.get_env(:crane, :conversation_ledger_calls_per_tick, @default_calls_per_tick)

      {counts, _budget} =
        Enum.reduce(
          convs,
          {%{
             examined: 0,
             closed: 0,
             resolving: 0,
             escalated: 0,
             called: 0,
             capped: 0,
             probe_items: 0
           }, budget},
          fn {ch, conv}, {acc, b} ->
            {c, b} = sweep(ch, conv, now, b, opts)
            {Map.merge(acc, c, fn _k, x, y -> x + y end), b}
          end
        )

      counts = Map.put(counts, :probe_conversations, probe_convs)

      if counts.examined > 0 or probe_convs > 0 or counts.probe_items > 0 do
        Crane.EventLog.append(
          "channel:conversation_ledger",
          "ledger_sweep",
          Map.put(counts, :conversations, length(convs))
        )
      end

      counts
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger_stale.tick", e)
      :error
  end

  @spec conversations(keyword()) :: [{String.t(), String.t()}]
  def conversations(opts \\ []),
    do: Enum.reject(scan(opts), fn {_ch, conv} -> probe_conversation?(conv) end)

  defp probe_conversation?(conv),
    do: not Provenance.counts?(Provenance.conversation_scope(to_string(conv)), :demand)

  defp probe_item?(%{quote: q}, turns, asked_at) do
    msg =
      is_binary(asked_at) && Enum.find(turns, &(&1["role"] == "user" and &1["at"] == asked_at))

    not Provenance.counts?(Provenance.text_scope((msg && msg["text"]) || q), :demand)
  end

  defp probe_item?(_, _, _), do: false

  defp scan(opts) do
    dir = ConversationHistory.base_path()
    days = Application.get_env(:crane, :conversation_ledger_sweep_days, @default_sweep_days)
    cutoff = System.os_time(:second) - days * 86_400

    files =
      case File.ls(dir) do
        {:ok, files} -> files
        {:error, :enoent} -> []
        {:error, reason} -> raise File.Error, reason: reason, action: "list directory", path: dir
      end

    for file <- files,
        String.starts_with?(file, ["conv-telegram-", "conv-engineer-", "conv-operator-"]),
        String.ends_with?(file, ".jsonl"),
        path = Path.join(dir, file),
        {:ok, %{mtime: mt}} <- [File.stat(path, time: :posix)],
        mt >= cutoff,
        {ch, conv} <- [scope_of(path, opts)],
        ConversationLedger.enabled?(ch),
        do: {ch, conv}
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger_stale.scan", e)
      []
  end

  defp scope_of(path, _opts) do
    tail = path |> File.read!() |> String.split("\n", trim: true) |> Enum.take(-60)

    tail
    |> Enum.reverse()
    |> Enum.find_value({nil, nil}, fn line ->
      case Jason.decode(line) do
        {:ok, %{"role" => "user", "channel" => ch, "conversation_id" => c}} -> {ch, c}
        _ -> nil
      end
    end)
  rescue
    _ -> {nil, nil}
  end

  defp sweep(channel, conv, now, budget, opts) do
    turns = Keyword.get(opts, :turns_fn, &ConversationHistory.turns/2).(channel, conv)
    open = ConversationLedger.items(turns, channel: channel, open_only: true)

    {probe, due} =
      open
      |> Enum.filter(&stale?(&1, now))
      |> Enum.split_with(&probe_item?(&1, turns, &1.asked_at))

    stale = Enum.reject(due, &recently_routed?(turns, &1, now))

    classified = Enum.map(stale, fn i -> {i, classify(i, turns, opts)} end)

    counts = %{
      examined: length(stale),
      closed: 0,
      resolving: 0,
      escalated: 0,
      called: 0,
      capped: 0,
      probe_items: length(probe)
    }

    if stale == [] do
      {counts, budget}
    else
      {closes, rest} = Enum.split_with(classified, &match?({_, {:closed, _}}, &1))
      {resolving, rest} = Enum.split_with(rest, &match?({_, :resolving}, &1))
      {escalate, to_owner} = Enum.split_with(rest, &match?({_, {:escalate, _}}, &1))

      escalated =
        Enum.map(escalate, fn {i, {:escalate, why}} ->
          {i, escalate(channel, conv, i, why, opts)}
        end)

      {called, capped, budget} =
        to_owner
        |> Enum.group_by(fn {i, _} -> i.owner || ConversationLedger.channel_actor(channel) end)
        |> Enum.reduce({[], [], budget}, fn {owner, group}, {c, k, b} ->
          if b > 0 do
            job = call_owner(channel, conv, owner, group, turns, now, opts)
            {[{owner, group, job} | c], k, b - 1}
          else
            {c, k ++ group, b}
          end
        end)

      called_items = Enum.flat_map(called, fn {_owner, g, _job} -> g end)
      held = Enum.filter(capped, fn {i, _} -> carry_due?(turns, i) end)

      r = %{
        closes: Enum.map(closes, fn {i, {:closed, ev}} -> %{"id" => i.id, "evidence" => ev} end),
        routed:
          Enum.map(resolving, fn {i, _} -> %{"id" => i.id, "route" => "still_resolving"} end) ++
            Enum.map(escalated, fn {i, r} ->
              %{"id" => i.id, "route" => "escalated", "board" => r}
            end) ++
            Enum.flat_map(called, fn {owner, g, job} ->
              Enum.map(g, fn {i, why} ->
                %{
                  "id" => i.id,
                  "route" => "owner_called",
                  "owner" => owner,
                  "job_id" => job,
                  "read" => inspect(why)
                }
              end)
            end),
        carry:
          Enum.map(resolving ++ escalate ++ called_items, fn {i, _} ->
            carry(i, routings(turns, i) + 1)
          end) ++
            Enum.map(held, fn {i, _} -> carry(i, routings(turns, i)) end),
        capped: length(capped)
      }

      if r.closes != [] or r.routed != [] or r.carry != [], do: record(channel, conv, r, opts)

      {%{
         counts
         | closed: length(closes),
           resolving: length(resolving),
           escalated: length(escalated),
           called: length(called),
           capped: length(capped)
       }, budget}
    end
  end

  @spec stale?(map(), DateTime.t()) :: boolean()
  def stale?(%{opened_at: at, handle: h} = i, now) do
    started = at || i[:asked_at]

    case started && DateTime.from_iso8601(started) do
      {:ok, dt, _} ->
        DateTime.diff(now, dt, :millisecond) > ConversationLedger.horizon_ms(handle_kind(h, i))

      _ ->
        false
    end
  end

  defp handle_kind("obligation:" <> _, _), do: "obligation"
  defp handle_kind("job:" <> _, _), do: "job"
  defp handle_kind(_, %{state: "asked-back"}), do: "asked"
  defp handle_kind(_, _), do: "reply"
  @max_backoff 5

  defp recently_routed?(turns, item, now) do
    base = Application.get_env(:crane, :conversation_ledger_recheck_ms, @default_recheck_ms)
    n = routings(turns, item)
    routes = routes_of(turns, item)

    case List.last(routes) do
      nil ->
        false

      {at, "owner_unavailable"} ->
        failed =
          routes
          |> Enum.reverse()
          |> Enum.reject(fn {_, r} -> r == "owner_called" end)
          |> Enum.take_while(fn {_, r} -> r == "owner_unavailable" end)
          |> length()

        retry = Application.get_env(:crane, :conversation_ledger_retry_ms, @default_retry_ms)
        within?(at, now, min(base, retry * Integer.pow(2, min(failed - 1, 8))))

      {at, _} ->
        within?(at, now, base * Integer.pow(2, min(max(n - 1, 0), @max_backoff)))
    end
  end

  defp routes_of(turns, item) do
    for %{"path" => "ledger", "ledger" => "disposition", "routed" => routed, "at" => at} <- turns,
        is_list(routed),
        %{"id" => id, "route" => route} <- routed,
        id == item.id,
        do: {at, route}
  end

  @spec routings([map()], map()) :: non_neg_integer()
  def routings(turns, item) do
    routes = routes_of(turns, item)
    counted = Enum.count(routes, fn {_, r} -> r in @routing_routes end)
    given_back = Enum.count(routes, fn {_, r} -> r == "owner_unavailable" end)

    max(max(counted - given_back, 0), Map.get(item, :routed_n) || 0)
  end

  @spec carry_due?([map()], map()) :: boolean()
  def carry_due?(turns, item) do
    turns
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn t, bytes ->
      carried? =
        t["path"] == "ledger" and is_list(t["carry"]) and
          Enum.any?(t["carry"], &(is_map(&1) and &1["id"] == item.id))

      cond do
        carried? -> {:halt, :fresh}
        bytes > @carry_fresh_bytes -> {:halt, :due}
        true -> {:cont, bytes + turn_bytes(t)}
      end
    end)
    |> case do
      :fresh -> false
      _ -> true
    end
  end

  defp turn_bytes(t) do
    case Jason.encode(t) do
      {:ok, s} -> byte_size(s)
      _ -> 0
    end
  end

  defp within?(at, now, ms) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.diff(now, dt, :millisecond) < ms
      _ -> false
    end
  end

  @spec classify(map(), [map()], keyword()) :: term()
  def classify(%{handle: "job:" <> job_id}, _turns, opts) do
    if live?(job_id, opts) do
      events = events(job_id, opts)
      loops = Enum.count(events, &(type(&1) == "loop_warning"))
      silent = silent_ms(events, Keyword.get(opts, :now, DateTime.utc_now()))
      bound = Application.get_env(:crane, :conversation_ledger_silent_ms, @default_silent_ms)

      cond do
        loops >= @loop_warnings ->
          {:escalate, "job #{job_id} is live and has written #{loops} loop_warning events"}

        is_integer(silent) and silent > bound ->
          {:escalate, "job #{job_id} is live and silent for #{div(silent, 60_000)} min"}

        true ->
          :resolving
      end
    else
      {:decayed, "job #{job_id} has ended and no record of its result reached this chat"}
    end
  end

  def classify(%{handle: "obligation:" <> h} = item, turns, _opts) do
    latest =
      turns
      |> Enum.reverse()
      |> Enum.find_value(fn t -> Enum.find(List.wrap(t["obligations"]), &(&1["handle"] == h)) end)

    cond do
      latest && latest["status"] == "open" ->
        {:decayed, "operation #{String.slice(h, 0, 8)} is open and nothing is watching it"}

      latest && latest["status"] == "lost" ->
        {:decayed,
         "operation #{String.slice(h, 0, 8)} is lost (the system that ran it no longer knows it)"}

      true ->
        {:decayed,
         "operation #{String.slice(h, 0, 8)} finished and was never delivered (#{item.note})"}
    end
  end

  def classify(%{state: "asked-back"}, _turns, _opts), do: :resolving

  def classify(%{handle: "reply:" <> j}, _turns, _opts),
    do: {:decide, "the reply #{j} left it unmet and no later record answers it"}

  def classify(_, _, _), do: {:decide, "no record says what became of it"}

  defp live?(job_id, opts), do: Keyword.get(opts, :live_fn, &default_live?/1).(job_id)
  defp default_live?(job_id), do: Registry.lookup(Crane.JobRegistry, job_id) != []

  defp events(job_id, opts),
    do: Keyword.get(opts, :events_fn, &Crane.EventLog.recent(&1, 50)).("job:" <> job_id)

  defp type(%{type: t}), do: to_string(t)
  defp type(%{"type" => t}), do: to_string(t)
  defp type(_), do: nil

  defp silent_ms([], _now), do: nil

  defp silent_ms(events, now) do
    events
    |> Enum.map(fn e -> Map.get(e, :at) || Map.get(e, "at") end)
    |> Enum.map(&to_dt/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      dts -> DateTime.diff(now, Enum.max(dts, DateTime), :millisecond)
    end
  end

  defp to_dt(%DateTime{} = d), do: d
  defp to_dt(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end

  defp to_dt(_), do: nil

  @spec board_attrs(String.t(), term(), map(), String.t()) :: map()
  def board_attrs(channel, conv, item, why) do
    %{
      "title" => "Stuck conversation item on #{channel}: #{item.id}",
      "role" => "arbiter",
      "addressee" => Crane.Orchestrator.CompromiseBridge.arbiter(),
      "kind" => "ledger_stale",
      "from" => "runtime:conversation_ledger",
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "ledger-stale:" <> item.id,
      "context" =>
        "In #{channel} conversation #{conv}, the sender's #{item.kind} \"#{String.slice(to_string(item.quote), 0, 200)}\" " <>
          "(asked #{item.asked_at}) is #{item.state}, past its horizon. Read in code: #{why}.",
      "next_step" =>
        "Reassign or unstick the work holding it, or give its owner (#{item.owner || "?"}) further guidance. " <>
          "A sign-off, mandate, spawn or retirement goes through its own door with its own vote.",
      "tags" => ["crane", "conversation-ledger", "stale-item", "orchestrator"]
    }
  end

  defp escalate(channel, conv, item, why, opts) do
    board = Keyword.get(opts, :board_fn, &default_board/1)

    case board.(board_attrs(channel, conv, item, why)) do
      {:ok, id, _} -> id
      {:ok, %{"id" => id}} -> id
      other -> "not posted: #{inspect(other) |> String.slice(0, 120)}"
    end
  end

  defp default_board(attrs) do
    case Enum.find(Crane.AddressBoard.all(), &(&1["source_id"] == attrs["source_id"])) do
      %{"id" => id} -> {:ok, id, :existing}
      nil -> Crane.AddressBoard.create(attrs)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, inspect(r)}
  end

  @spec goal(String.t(), term(), String.t(), [{map(), term()}], DateTime.t()) :: String.t()
  def goal(channel, conv, owner, group, now) do
    rows =
      Enum.map_join(group, "\n", fn {i, read} ->
        said =
          case i.quote do
            q when is_binary(q) and q != "" ->
              "the sender's #{i.kind} #{ConversationLedger.when_phrase(i.asked_at, now)}: \"#{String.slice(q, 0, @carry_quote)}\""

            _ ->
              "an #{i.kind} of work started #{ConversationLedger.when_phrase(i.opened_at, now)} (the message that started it is no longer in view)"
          end

        "- #{i.id} — #{said}\n  state #{i.state}; read by the runtime: #{why(read)}"
      end)

    "STALE CONVERSATION ITEMS — DISPOSITION (#{owner}, #{channel} conversation #{conv}). These items have been " <>
      "open past their expected horizon. They do not expire: you hold them and you decide what becomes of each.\n" <>
      rows <>
      "\n\nFor EACH item write one line, exactly:\n" <>
      "DISPOSITION <item id>: <one of>\n" <>
      "  still-resolving: you are still on it (say what you are waiting for)\n" <>
      "  answered \"<exact words>\": it was answered already; copy the exact words of the earlier reply in this chat " <>
      "that answer it (the runtime checks that they are there, and closes the item only if they are)\n" <>
      "  reactivated: it decayed, and you resumed it in this job with your tools\n" <>
      "  escalate: you are stuck, or it needs reassigning or guidance; the runtime posts it to the orchestrator\n" <>
      "  governance <door>: it needs a sign-off or mandate (call request_mandate in this job; its own vote applies), " <>
      "or a new actor, a retirement or a group (write the door: spawn, retire or group; this channel cannot reach those " <>
      "tools, so the runtime posts the request to the orchestrator, which launches it through that door's own vote)\n" <>
      "If you are answering one or more items for the sender now, add a last line `MESSAGE:` followed by the " <>
      "message for them. The runtime sends it, with a note saying what it is about and when it was asked. " <>
      "Nothing else you write reaches the sender. Then call done with these lines as your result."
  end

  defp why({_, w}) when is_binary(w), do: w
  defp why(w), do: inspect(w)

  defp call_owner(channel, conv, owner, group, _turns, now, opts) do
    payload = %{
      "goal" => goal(channel, conv, owner, group, now),
      "channel" => channel,
      "actor_id" => owner_actor(owner, channel),
      "dialogue" => false,
      "conversation_id" => conv,
      "max_steps" => 12,
      "ledger_disposition" => %{
        "channel" => channel,
        "conversation_id" => to_string(conv),
        "items" => Enum.map(group, fn {i, _} -> i.id end)
      }
    }

    enqueue = Keyword.get(opts, :enqueue_fn, &default_enqueue/1)

    case enqueue.(payload) do
      {:ok, job_id} -> job_id
      other -> "not started: #{inspect(other) |> String.slice(0, 120)}"
    end
  end

  defp owner_actor("job-" <> _, channel), do: ConversationLedger.channel_actor(channel)
  defp owner_actor(owner, _channel) when is_binary(owner) and owner != "", do: owner
  defp owner_actor(_, channel), do: ConversationLedger.channel_actor(channel)

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @spec parse(String.t() | nil) :: %{dispositions: [map()], message: String.t() | nil}
  def parse(nil), do: %{dispositions: [], message: nil}

  def parse(text) when is_binary(text) do
    {before, message} =
      case Regex.split(~r/^\s*MESSAGE:\s*/mu, text, parts: 2) do
        [b, m] -> {b, String.trim(m)}
        [b] -> {b, nil}
      end

    ds =
      Regex.scan(
        ~r/DISPOSITION\s+(m:[0-9a-f]+#[\w:.-]+)\s*:\s*(still-resolving|answered|reactivated|escalate|governance)\b(.*)$/mu,
        before
      )
      |> Enum.map(fn [_, id, verb, rest] -> %{id: id, verb: verb, arg: String.trim(rest)} end)

    %{dispositions: ds, message: if(message in [nil, ""], do: nil, else: message)}
  end

  @spec verify_answered([map()], map(), String.t()) :: {:ok, String.t()} | :error
  def verify_answered(turns, item, words) do
    w =
      words
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("“")
      |> String.trim("”")
      |> collapse()

    at = item.asked_at || ""

    if String.length(w) < 12 do
      :error
    else
      Enum.find_value(turns, :error, fn t ->
        if (t["role"] == "assistant" or t["path"] == "push") and is_binary(t["at"]) and
             t["at"] > at and
             String.contains?(collapse(to_string(t["text"])), w),
           do:
             {:ok,
              "answered at #{String.slice(t["at"], 11, 5)}Z (the owner cited the reply's words; verified in the transcript)"}
      end)
    end
  end

  defp collapse(s), do: s |> String.replace(~r/\s+/u, " ") |> String.trim()

  @spec note_completion(String.t(), map(), term(), keyword()) :: :ok
  def note_completion(job_id, payload, outcome, opts \\ []) do
    case disposition(payload) do
      nil -> :ok
      d -> act(job_id, d, outcome, opts)
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger_stale.note_completion", e)
      :ok
  end

  defp disposition(payload) when is_map(payload) do
    case Map.get(payload, "ledger_disposition") || Map.get(payload, :ledger_disposition) do
      %{} = d -> Map.new(d, fn {k, v} -> {to_string(k), v} end)
      _ -> nil
    end
  end

  defp disposition(_), do: nil

  defp act(job_id, d, outcome, opts) do
    case unavailable(outcome) do
      nil -> act_on_answer(job_id, d, outcome, opts)
      why -> act_on_unavailable(job_id, d, why, opts)
    end
  end

  @spec unavailable(term()) :: String.t() | nil
  defdelegate unavailable(outcome), to: Crane.Jobs.Ending, as: :unanswered

  defp act_on_unavailable(job_id, d, why, opts) do
    channel = d["channel"]
    conv = d["conversation_id"]
    turns = Keyword.get(opts, :turns_fn, &ConversationHistory.turns/2).(channel, conv)

    open =
      ConversationLedger.items(turns, channel: channel, open_only: true) |> Map.new(&{&1.id, &1})

    mine = for id <- d["items"] || [], i = open[id], do: i

    record(
      channel,
      conv,
      %{
        closes: [],
        routed:
          Enum.map(mine, fn i ->
            %{"id" => i.id, "route" => "owner_unavailable", "said" => why, "job_id" => job_id}
          end),
        carry: Enum.map(mine, fn i -> carry(i, max(routings(turns, i) - 1, 0)) end)
      },
      opts
    )

    Crane.EventLog.append("job:#{job_id}", "ledger_disposition", %{
      channel: channel,
      items: length(mine),
      parsed: 0,
      closed: 0,
      message: false,
      sent: false,
      unavailable: why
    })
  end

  defp act_on_answer(job_id, d, outcome, opts) do
    channel = d["channel"]
    conv = d["conversation_id"]
    text = result_text(outcome)
    parsed = parse(text)
    turns = Keyword.get(opts, :turns_fn, &ConversationHistory.turns/2).(channel, conv)

    open =
      ConversationLedger.items(turns, channel: channel, open_only: true) |> Map.new(&{&1.id, &1})

    mine = Enum.filter(d["items"] || [], &Map.has_key?(open, &1))
    by_id = Map.new(parsed.dispositions, &{&1.id, &1})

    rows =
      Enum.map(mine, fn id ->
        item = open[id]

        case by_id[id] do
          nil ->
            {item, "no disposition stated", nil}

          %{verb: "answered", arg: arg} ->
            case verify_answered(turns, item, arg) do
              {:ok, ev} ->
                {item, "answered (verified)", ev}

              :error ->
                {item, "answered, but the cited words are not in a later reply; left open", nil}
            end

          %{verb: "escalate", arg: arg} ->
            {item,
             "escalated: board #{escalate(channel, conv, item, "the owner asked: " <> String.slice(arg, 0, 200), opts)}",
             nil}

          %{verb: "governance", arg: arg} = d ->
            if Regex.match?(~r/spawn|retire|group|workshop/i, arg) do
              why =
                "the owner asks for a governance call through the #{String.slice(arg, 0, 120)} door"

              {item,
               "governance via the orchestrator: board #{escalate(channel, conv, item, why, opts)}",
               nil}
            else
              {item, "#{d.verb} #{String.slice(arg, 0, 160)}" |> String.trim(), nil}
            end

          %{verb: verb, arg: arg} ->
            {item, "#{verb} #{String.slice(arg, 0, 160)}" |> String.trim(), nil}
        end
      end)

    closes = for {i, _, ev} <- rows, is_binary(ev), do: %{"id" => i.id, "evidence" => ev}

    sent =
      case parsed.message do
        nil ->
          nil

        msg ->
          answering =
            for {i, route, nil} <- rows,
                not String.starts_with?(route, ["still-resolving", "escalated", "governance"]),
                do: i

          case answering do
            [] ->
              nil

            is ->
              handles = is |> Enum.map(& &1.handle) |> Enum.uniq()

              ConversationLedger.deliver(
                channel,
                conv,
                handles,
                msg,
                Keyword.merge(opts, only: Enum.map(is, & &1.id), turns: turns)
              )
          end
      end

    record(
      channel,
      conv,
      %{
        closes: closes,
        routed:
          Enum.map(rows, fn {i, route, _} ->
            %{"id" => i.id, "route" => "owner_answered", "said" => route, "job_id" => job_id}
          end),
        carry: for({i, _, nil} <- rows, do: carry(i, routings(turns, i))),
        sent: match?({:sent, _, _}, sent)
      },
      opts
    )

    Crane.EventLog.append("job:#{job_id}", "ledger_disposition", %{
      channel: channel,
      items: length(mine),
      parsed: length(parsed.dispositions),
      closed: length(closes),
      message: not is_nil(parsed.message),
      sent: match?({:sent, _, _}, sent)
    })
  end

  defp result_text({:done, %{result: t}}) when is_binary(t), do: t
  defp result_text({:done, %{"result" => t}}) when is_binary(t), do: t
  defp result_text({:done, t}) when is_binary(t), do: t
  defp result_text(_), do: nil

  defp carry(i, routed_n) do
    i
    |> Map.take([
      :id,
      :kind,
      :quote,
      :asked_at,
      :message_sha,
      :state,
      :handle,
      :owner,
      :source,
      :opened_at,
      :note
    ])
    |> Map.new(fn {k, v} ->
      {to_string(k),
       if(k == :quote and is_binary(v), do: String.slice(v, 0, @carry_quote), else: v)}
    end)
    |> Map.put("routed_n", routed_n)
  end

  defp record(channel, conv, r, opts) do
    text =
      "[ledger] " <>
        Enum.join(
          Enum.reject(
            [
              if(r.closes != [],
                do: "closed on a record: #{Enum.map_join(r.closes, ", ", & &1["id"])}"
              ),
              if(r.routed != [],
                do:
                  Enum.map_join(r.routed, "; ", fn x ->
                    "#{x["id"]} → #{x["route"]}#{route_detail(x)}"
                  end)
              ),
              if(Map.get(r, :capped, 0) > 0,
                do:
                  "#{r.capped} item(s) not handed to an owner this sweep (per-sweep call limit); next sweep"
              )
            ],
            &is_nil/1
          ),
          ". "
        )

    meta =
      %{
        "path" => "ledger",
        "ledger" => "disposition",
        "closes" => r.closes,
        "routed" => r.routed,
        "carry" => r.carry
      }

    Keyword.get(opts, :record_fn, &ConversationHistory.record/5).(
      channel,
      conv,
      "system",
      text,
      meta
    )
  end

  defp route_detail(%{"board" => b}), do: " (board #{b})"
  defp route_detail(%{"job_id" => j, "said" => s}), do: " (#{j}: #{s})"
  defp route_detail(%{"job_id" => j, "owner" => o}), do: " (#{o}, job #{j})"
  defp route_detail(_), do: ""
end
