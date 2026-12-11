# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.ConversationLedger do
  @moduledoc """
  Tracks the items that remain open in a conversation channel, such as unmet requests, pending
  obligations, and questions waiting for a reply. It derives these items from stored
  conversation turns, gives each one a stable id built from a hash of the message plus a quote
  offset or handle, and marks each as pending or answered. Configuration covers the enabled
  channels, the earliest timestamp considered, per-kind time horizons, and the delay before an
  anchor is added. Errors during derivation are recorded through the fail-soft reporter and
  produce an empty list instead of raising.
  - items/2 derives the ledger from a list of turns
  - open_items/3 loads a conversation's turns and returns only unanswered items
  - horizon_ms/1 returns the time horizon for an item kind
  - message_sha/1 hashes normalized message text into a short id
  """

  require Logger

  alias Crane.Channels.ConversationHistory

  @default_channels ["telegram_operator", "engineer", "operator"]
  @rows_shown 12
  @quote_clip 160
  @anchor_clip 70
  @default_horizons %{
    "obligation" => 60 * 60_000,
    "job" => 65 * 60_000,
    "reply" => 12 * 3_600_000,
    "asked" => 24 * 3_600_000
  }

  @type item :: %{
          id: String.t(),
          kind: String.t(),
          quote: String.t() | nil,
          asked_at: String.t() | nil,
          message_sha: String.t() | nil,
          state: String.t(),
          handle: String.t() | nil,
          owner: String.t() | nil,
          source: String.t(),
          opened_at: String.t() | nil,
          evidence: String.t() | nil,
          note: String.t() | nil
        }

  def channels, do: Application.get_env(:crane, :conversation_ledger_channels, @default_channels)

  def enabled?(channel) do
    Application.get_env(:crane, :conversation_ledger, true) != false and is_binary(channel) and
      channel in channels()
  end

  def since, do: Application.get_env(:crane, :conversation_ledger_since)

  def horizon_ms(kind) do
    Map.merge(@default_horizons, Application.get_env(:crane, :conversation_ledger_horizons, %{}))
    |> Map.get(kind, @default_horizons["reply"])
  end

  def channel_actor("engineer"), do: "engineer"
  def channel_actor(_), do: "concierge"
  @path_report_channels ["engineer"]

  def path_report_channel?(channel), do: channel in @path_report_channels

  def anchor_after_ms,
    do: Application.get_env(:crane, :conversation_ledger_anchor_after_ms, 30 * 60_000)

  @spec message_sha(String.t()) :: String.t()
  def message_sha(text) when is_binary(text) do
    stored = text |> String.trim() |> ConversationHistory.store_text()
    :crypto.hash(:sha256, stored) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  @spec item_id(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def item_id(sha, message_text, quote_or_handle)

  def item_id(sha, _text, "h:" <> _ = h), do: "m:#{sha}##{h}"

  def item_id(sha, text, quote) when is_binary(text) and is_binary(quote) do
    "m:#{sha}##{offset(text, quote)}"
  end

  def item_id(sha, _text, quote),
    do:
      "m:#{sha}#q" <>
        (:crypto.hash(:sha256, to_string(quote))
         |> Base.encode16(case: :lower)
         |> binary_part(0, 8))

  defp offset(text, quote) do
    t = collapse(text)
    q = collapse(quote)

    case :binary.match(t, q) do
      {byte, _} ->
        t |> binary_part(0, byte) |> String.length() |> Integer.to_string()

      :nomatch ->
        "q" <> (:crypto.hash(:sha256, q) |> Base.encode16(case: :lower) |> binary_part(0, 8))
    end
  end

  defp collapse(s), do: s |> String.replace(~r/\s+/u, " ") |> String.trim()

  @spec items([map()], keyword()) :: [item()]
  def items(turns, opts \\ []) when is_list(turns) do
    since = Keyword.get(opts, :since, since())
    channel = Keyword.get(opts, :channel)
    users = Enum.filter(turns, &sender_turn?/1)

    replies =
      for %{"role" => "assistant", "job_id" => j} = t when is_binary(j) <- turns,
          into: %{},
          do: {j, t}

    ctx = %{users: users, replies: replies, turns: turns, channel: channel}

    carried = carried_items(ctx)
    routed_n = Enum.reduce(carried, %{}, fn c, acc -> Map.put(acc, c.id, c.routed_n) end)
    canonical = canonical_ids(carried)

    opened =
      coverage_items(ctx) ++
        obligation_items(ctx) ++
        tie_items(ctx) ++ asked_items(ctx) ++ carried

    opened
    |> Enum.reject(fn i ->
      handle_keyed?(i.handle) and Map.get(canonical, i.handle, i.id) != i.id
    end)
    |> Enum.reduce({[], MapSet.new()}, fn i, {acc, seen} ->
      if MapSet.member?(seen, i.id), do: {acc, seen}, else: {[i | acc], MapSet.put(seen, i.id)}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.reject(&before?(&1.asked_at || &1.opened_at, since))
    |> Enum.map(&Map.put(&1, :routed_n, Map.get(routed_n, &1.id, 0)))
    |> Enum.map(&close(&1, ctx))
    |> then(fn is ->
      if opts[:open_only], do: Enum.reject(is, &(&1.state == "answered")), else: is
    end)
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.items", e)
      []
  end

  @spec open_items(String.t(), term(), keyword()) :: [item()]
  def open_items(channel, conversation_id, opts \\ []) do
    if enabled?(channel) and not is_nil(conversation_id) do
      turns =
        Keyword.get_lazy(opts, :turns, fn ->
          ConversationHistory.turns(channel, conversation_id)
        end)

      items(
        turns,
        Keyword.merge([channel: channel, open_only: true], Keyword.take(opts, [:since]))
      )
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.open_items", e)
      []
  end

  defp sender_turn?(%{"role" => "user", "text" => t} = turn) when is_binary(t),
    do: turn["path"] not in ["signoff_reply"]

  defp sender_turn?(_), do: false
  defp message_at(_ctx, nil), do: nil

  defp message_at(ctx, at) when is_binary(at) do
    Enum.find(ctx.users, &(&1["at"] == at)) ||
      ctx.users |> Enum.filter(&(is_binary(&1["at"]) and &1["at"] <= at)) |> List.last()
  end

  defp message_of_job(ctx, job_id) do
    case Map.get(ctx.replies, job_id) do
      %{"asked_at" => a} when is_binary(a) -> message_at(ctx, a)
      %{"at" => a} -> message_at(ctx, a)
      _ -> nil
    end
  end

  defp base(msg, quote_or_handle, fields) do
    text = msg && msg["text"]
    sha = if text, do: message_sha(text), else: fields[:message_sha] || "unknown"

    Map.merge(
      %{
        id: item_id(sha, text, quote_or_handle),
        quote: nil,
        asked_at: msg && msg["at"],
        message_sha: sha,
        owner: nil,
        opened_at: nil,
        evidence: nil,
        note: nil
      },
      fields
    )
  end

  defp coverage_items(ctx) do
    for %{"role" => "system", "path" => "coverage", "unmet" => unmet} = t <- ctx.turns,
        is_list(unmet),
        msg = message_at(ctx, t["asked_at"]),
        %{"quote" => q} = u when is_binary(q) <- unmet do
      base(msg, q, %{
        kind: u["kind"] || "request",
        quote: q,
        state: "pending:reply:#{t["job_id"]}",
        handle: "reply:#{t["job_id"]}",
        owner: channel_actor(ctx.channel || t["channel"]),
        source: "coverage",
        opened_at: t["at"],
        note: u["status"]
      })
    end
  end

  defp obligation_items(ctx) do
    snaps =
      ctx.turns
      |> Enum.flat_map(fn t -> if is_list(t["obligations"]), do: t["obligations"], else: [] end)
      |> Enum.filter(&(is_map(&1) and is_binary(&1["handle"])))

    first_root = snaps |> Enum.uniq_by(& &1["handle"]) |> Map.new(&{&1["handle"], &1["root"]})

    snaps
    |> Enum.reverse()
    |> Enum.uniq_by(& &1["handle"])
    |> Enum.flat_map(fn ob ->
      msg =
        source_message(message_of_job(ctx, ob["opened_by"]), ob) ||
          source_message(message_of_job(ctx, root_job(first_root[ob["handle"]])), ob)

      if is_nil(msg) and not is_binary(ob["opened_at"]) do
        []
      else
        [
          base(msg, "h:" <> ob["handle"], %{
            kind: "outcome",
            quote: msg && msg["text"],
            state: "pending:obligation:#{ob["handle"]}",
            handle: "obligation:#{ob["handle"]}",
            owner: ob["opened_by"],
            source: "obligation",
            opened_at: ob["opened_at"],
            note: "#{ob["tool"]} started by #{ob["opened_by"]}"
          })
        ]
      end
    end)
  end

  defp source_message(nil, _ob), do: nil

  defp source_message(msg, ob) do
    case {msg["at"], ob["opened_at"]} do
      {at, opened} when is_binary(at) and is_binary(opened) and at > opened -> nil
      _ -> msg
    end
  end

  defp handle_keyed?("obligation:" <> _), do: true
  defp handle_keyed?("job:" <> _), do: true
  defp handle_keyed?(_), do: false

  defp canonical_ids(carried) do
    Enum.reduce(carried, %{}, fn c, acc ->
      if handle_keyed?(c.handle), do: Map.put_new(acc, c.handle, c.id), else: acc
    end)
  end

  defp tie_items(ctx) do
    for %{"role" => "system", "path" => "ledger", "ledger" => "tie", "handle" => h} = t <-
          ctx.turns,
        is_binary(h) do
      msg = Enum.find(ctx.users, &(is_binary(t["message_at"]) and &1["at"] == t["message_at"]))

      base(msg, "h:" <> h, %{
        kind: t["kind"] || "delegated",
        quote: (msg && msg["text"]) || t["message_excerpt"],
        asked_at: (msg && msg["at"]) || t["message_at"],
        message_sha: t["message_sha"],
        state: "pending:#{h}",
        handle: h,
        owner: t["owner"],
        source: "tie",
        opened_at: t["at"],
        note: t["text"]
      })
    end
  end

  defp asked_items(ctx) do
    for %{"role" => "system", "path" => "push", "solicits_reply" => true} = t <- ctx.turns do
      text = t["summary"] || t["text"] || ""
      sha = message_sha("push:" <> (t["at"] || "") <> text)

      %{
        id: "m:#{sha}#0",
        kind: "crane_question",
        quote: text,
        asked_at: t["at"],
        message_sha: sha,
        state: "asked-back",
        handle: asked_handle(t),
        owner: t["origin"],
        source: "push",
        opened_at: t["at"],
        evidence: nil,
        note: t["push_kind"]
      }
    end
  end

  defp asked_handle(%{"ref" => %{"petition" => p}}) when is_binary(p), do: "petition:" <> p
  defp asked_handle(%{"message_id" => m}) when not is_nil(m), do: "message:#{m}"
  defp asked_handle(_), do: nil

  defp carried_items(ctx) do
    for %{"role" => "system", "path" => "ledger", "carry" => carry} <- ctx.turns,
        is_list(carry),
        %{"id" => id} = c <- carry do
      %{
        id: id,
        kind: c["kind"] || "request",
        quote: c["quote"],
        asked_at: c["asked_at"],
        message_sha: c["message_sha"],
        state: c["state"] || "pending:" <> to_string(c["handle"]),
        handle: c["handle"],
        owner: c["owner"],
        source: c["source"] || "carried",
        opened_at: c["opened_at"],
        evidence: nil,
        note: c["note"],
        routed_n: c["routed_n"] || 0
      }
    end
  end

  defp close(%{state: "answered"} = i, _ctx), do: i

  defp close(item, ctx) do
    case evidence(item, ctx) do
      nil -> item
      ev -> %{item | state: "answered", evidence: ev}
    end
  end

  defp evidence(item, ctx) do
    installment_evidence(item, ctx) || disposition_evidence(item, ctx) ||
      handle_evidence(item, ctx)
  end

  defp installment_evidence(item, ctx) do
    Enum.find_value(ctx.turns, fn
      %{
        "role" => "system",
        "path" => "push",
        "push_kind" => "installment",
        "ref" => %{"items" => ids}
      } = t
      when is_list(ids) ->
        if item.id in ids, do: "installment sent at #{clock(t["at"])}"

      _ ->
        nil
    end)
  end

  defp disposition_evidence(item, ctx) do
    Enum.find_value(ctx.turns, fn
      %{"role" => "system", "path" => "ledger", "closes" => closes} when is_list(closes) ->
        Enum.find_value(closes, fn
          %{"id" => id, "evidence" => ev} when id == item.id -> ev
          _ -> nil
        end)

      _ ->
        nil
    end)
  end

  defp handle_evidence(%{handle: "obligation:" <> h}, ctx) do
    snaps =
      for t <- ctx.turns,
          is_list(t["obligations"]),
          %{"handle" => ^h} = ob <- t["obligations"],
          do: ob

    reported = if path_report_channel?(ctx.channel), do: reported_mark(snaps)

    cond do
      Enum.any?(snaps, &(is_list(&1["delivered"]) and &1["delivered"] != [])) ->
        "delivered (obligation #{short(h)})"

      Enum.any?(snaps, &(&1["status"] == "settled" and (&1["artefacts"] || []) == [])) ->
        "finished with nothing to deliver (obligation #{short(h)})"

      reported != nil ->
        "reported by path at #{clock(reported["at"])} (on the obligation record: the reply of #{reported["job_id"] || "?"} names the file; this channel has no media route)"

      true ->
        path_report_evidence(snaps, ctx)
    end
  end

  defp handle_evidence(%{handle: "job:" <> j}, ctx) do
    Enum.find_value(ctx.turns, fn
      %{"role" => "assistant", "job_id" => ^j} = t ->
        "replied at #{clock(t["at"])}"

      %{"role" => "system", "path" => "push", "ref" => %{"job_id" => ^j}} = t ->
        "result pushed at #{clock(t["at"])} (#{t["push_kind"]})"

      %{"role" => "system", "path" => "continuation", "job_id" => ^j, "effects" => [_ | _]} = t ->
        "continuation ended with effects at #{clock(t["at"])}"

      _ ->
        nil
    end)
  end

  defp handle_evidence(%{handle: "petition:" <> p, asked_at: at}, ctx) do
    Enum.find_value(ctx.turns, fn
      %{"path" => "signoff_reply"} = t when is_binary(at) ->
        if t["at"] > at, do: "the sender replied at #{clock(t["at"])}"

      %{"path" => "push", "push_kind" => "signoff_decided", "ref" => %{"petition" => ^p}} = t ->
        "decided at #{clock(t["at"])}"

      _ ->
        nil
    end)
  end

  defp handle_evidence(%{handle: "message:" <> _, asked_at: at}, ctx) when is_binary(at) do
    Enum.find_value(ctx.users, fn u ->
      if u["at"] > at, do: "the sender wrote at #{clock(u["at"])}"
    end)
  end

  defp handle_evidence(_, _), do: nil

  defp path_report_evidence(snaps, ctx) do
    if path_report_channel?(ctx.channel) do
      names =
        for ob <- snaps,
            a <- List.wrap(ob["artefacts"]),
            is_binary(a),
            n <- [a, Path.basename(a)],
            String.length(n) >= 8,
            uniq: true,
            do: n

      Enum.find_value(ctx.turns, fn t ->
        text = t["text"]

        if (t["role"] == "assistant" or t["path"] == "push") and is_binary(text) and names != [] and
             String.contains?(text, names),
           do:
             "reported by path at #{clock(t["at"])} (the reply names the file; this channel has no media route)"
      end)
    end
  end

  defp reported_mark(snaps) do
    Enum.find_value(snaps, fn
      %{"reported" => [%{} = r | _]} -> r
      _ -> nil
    end)
  end

  defp root_job("job:" <> j), do: j
  defp root_job(_), do: nil

  @spec section(String.t(), term(), keyword()) :: [{:conversation_ledger, String.t()}]
  def section(channel, conversation_id, opts \\ []) do
    case open_items(channel, conversation_id, opts) do
      [] ->
        []

      items ->
        [{:conversation_ledger, render(items, Keyword.get(opts, :now, DateTime.utc_now()))}]
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.section", e)
      []
  end

  @spec render([item()], DateTime.t()) :: String.t()
  def render(items, now) do
    shown = items |> Enum.sort_by(&(&1.asked_at || ""), :desc) |> Enum.take(@rows_shown)

    more =
      case length(items) - length(shown) do
        0 -> []
        n -> ["(#{n} older open item(s) are not shown here; they stay in the ledger.)"]
      end

    head =
      "[open items in this conversation — folded by the runtime from its own records (obligations, " <>
        "coverage readings of earlier replies, delegated jobs, crane's own questions). A record of what is " <>
        "still pending and who holds it, not a list to work through: an item closes only on a record " <>
        "(a delivery, a filing, a pushed result), never on a reply saying it is done.]"

    Enum.join([head | Enum.map(shown, &row(&1, now))] ++ more, "\n")
  end

  defp row(i, now) do
    "- #{i.id} (#{i.kind}, #{when_phrase(i.asked_at, now)}) " <>
      quoted(i.quote, @quote_clip) <> " — " <> state_phrase(i)
  end

  defp state_phrase(%{state: "asked-back"} = i),
    do: "asked-back: crane asked the sender (#{i.note || "push"}) and has no reply on record"

  defp state_phrase(%{handle: "reply:" <> j, note: n}),
    do: "pending:reply:#{j} (the reply #{reply_note(n)})"

  defp state_phrase(%{handle: "obligation:" <> _} = i),
    do: "#{i.state} (#{i.note}; not delivered)"

  defp state_phrase(%{handle: "job:" <> j} = i),
    do: "#{i.state} (#{i.kind} job #{j} has not reported back into this chat)"

  defp state_phrase(i), do: i.state

  defp reply_note("deferred"), do: "only promised it for later"
  defp reply_note("dropped"), do: "did not address it"
  defp reply_note("distorted"), do: "answered something else"
  defp reply_note("withheld"), do: "declined it although the record shows a result"
  defp reply_note(nil), do: "has not answered it"
  defp reply_note(other), do: "left it #{other}"

  @spec anchor_needed?([map()], item(), [item()], DateTime.t()) :: {boolean(), [atom()]}
  def anchor_needed?(turns, item, open_items, now \\ DateTime.utc_now()) do
    at = item.asked_at || ""
    own_handle = item.handle

    later_message =
      Enum.any?(turns, &(sender_turn?(&1) and is_binary(&1["at"]) and &1["at"] > at))

    other_open = Enum.any?(open_items, &(&1.message_sha != item.message_sha and &1.id != item.id))

    reply_at =
      turns
      |> Enum.filter(&(&1["role"] == "assistant" and &1["asked_at"] == item.asked_at))
      |> Enum.map(& &1["at"])
      |> Enum.max(fn -> at end)

    other_activity =
      Enum.any?(turns, fn t ->
        t["role"] == "system" and t["path"] == "push" and is_binary(t["at"]) and
          t["at"] > reply_at and
          not about?(t, own_handle)
      end)

    late =
      case DateTime.from_iso8601(to_string(reply_at)) do
        {:ok, dt, _} -> DateTime.diff(now, dt, :millisecond) > anchor_after_ms()
        _ -> false
      end

    reasons =
      [
        later_message: later_message,
        other_open: other_open,
        other_activity: other_activity,
        late: late
      ]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    {reasons != [], reasons}
  end

  defp about?(%{"ref" => %{"job_id" => j}}, "job:" <> j), do: true
  defp about?(%{"ref" => %{"handle" => h}}, h), do: true
  defp about?(_, _), do: false

  @spec anchor(item(), DateTime.t()) :: String.t()
  def anchor(item, now) do
    case item do
      %{quote: q} when is_binary(q) and q != "" ->
        "About your message #{when_phrase(item.asked_at, now)} (#{quoted(q, @anchor_clip)}):"

      %{asked_at: nil, opened_at: o} when is_binary(o) ->
        "About work started #{when_phrase(o, now)}:"

      _ ->
        "About your message #{when_phrase(item.asked_at, now)}:"
    end
  end

  def when_phrase(nil, _now), do: "earlier"

  def when_phrase(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} ->
        days = Date.diff(DateTime.to_date(now), DateTime.to_date(dt))
        hhmm = String.slice(at, 11, 5) <> " UTC"

        cond do
          days <= 0 -> "at #{hhmm}"
          days == 1 -> "of yesterday at #{hhmm}"
          true -> "of #{Calendar.strftime(dt, "%Y-%m-%d")} at #{hhmm}"
        end

      _ ->
        "earlier"
    end
  end

  @spec deliver(String.t(), term(), String.t(), String.t(), keyword()) ::
          {:sent, String.t(), [String.t()]} | {:skip, atom()} | {:error, term()}
  def deliver(channel, conversation_id, handle, body, opts \\ []) do
    with true <- enabled?(channel) || {:skip, :off_scope},
         turns =
           Keyword.get_lazy(opts, :turns, fn ->
             ConversationHistory.turns(channel, conversation_id)
           end),
         open =
           items(turns,
             channel: channel,
             open_only: true,
             since: Keyword.get(opts, :since, since())
           ),
         only = Keyword.get(opts, :only),
         [_ | _] = tied <-
           Enum.filter(open, &(&1.handle in List.wrap(handle) and (only == nil or &1.id in only))),
         body when is_binary(body) and body != "" <- String.trim(to_string(body)) do
      now = Keyword.get(opts, :now, DateTime.utc_now())
      first = Enum.min_by(tied, &(&1.asked_at || ""))
      {need?, reasons} = anchor_needed?(turns, first, open, now)
      text = if need?, do: anchor(first, now) <> "\n" <> body, else: body
      ids = Enum.map(tied, & &1.id)

      record = %{
        "kind" => "installment",
        "origin" => "conversation_ledger",
        "ref" => %{"items" => ids, "handle" => List.first(List.wrap(handle))},
        "summary" =>
          "installment for #{length(ids)} item(s)#{if need?, do: " (anchored: #{Enum.join(reasons, ", ")})", else: ""}",
        "solicits_reply" => false
      }

      push_fn =
        Keyword.get(
          opts,
          :push_fn,
          Application.get_env(:crane, :conversation_ledger_push_fn, &default_push/4)
        )

      case push_fn.(channel, conversation_id, text, record) do
        :ok ->
          Crane.EventLog.append("channel:conversation_ledger", "ledger_installment", %{
            channel: channel,
            conversation_id: to_string(conversation_id),
            handle: record["ref"]["handle"],
            items: ids,
            anchored: need?,
            reasons: reasons,
            chars: String.length(text)
          })

          {:sent, text, ids}

        other ->
          {:error, other}
      end
    else
      {:skip, _} = s -> s
      [] -> {:skip, :no_open_item}
      _ -> {:skip, :empty_body}
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.deliver", e)
      {:error, Exception.message(e)}
  end

  @spec anchor_for(String.t(), term(), String.t(), keyword()) :: String.t() | nil
  def anchor_for(channel, conversation_id, handle, opts \\ []) do
    if enabled?(channel) and not is_nil(conversation_id) do
      turns =
        Keyword.get_lazy(opts, :turns, fn ->
          ConversationHistory.turns(channel, conversation_id)
        end)

      open =
        items(turns, channel: channel, open_only: true, since: Keyword.get(opts, :since, since()))

      now = Keyword.get(opts, :now, DateTime.utc_now())

      with %{} = item <-
             open
             |> Enum.filter(&(&1.handle == handle))
             |> Enum.min_by(&(&1.asked_at || ""), fn -> nil end),
           {true, _} <- anchor_needed?(turns, item, open, now) do
        anchor(item, now)
      else
        _ -> nil
      end
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.anchor_for", e)
      nil
  end

  defp default_push("telegram_operator", conv, text, record) do
    Crane.Channels.Telegram.push_reply(conv, text, "conversation_ledger", record: record)
  end

  defp default_push("engineer" = ch, conv, text, record) do
    ConversationHistory.record_push(ch, conv, text, Map.put(record, "push_kind", "installment"))

    Crane.Channels.EngineerOutbox.push(%{
      id: "installment-" <> Integer.to_string(System.unique_integer([:positive])),
      initiative_id: nil,
      text: text,
      generated_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      source: "installment",
      conversation_id: to_string(conv)
    })

    :ok
  end

  defp default_push("operator" = ch, conv, text, record) do
    ConversationHistory.record_push(ch, conv, text, Map.put(record, "push_kind", "installment"))

    Crane.Channels.Outbox.push("operator", %{
      text: text,
      source: "installment",
      conversation_id: to_string(conv)
    })

    :ok
  end

  defp default_push(_, _, _, _), do: :error

  @spec tie(String.t(), term(), String.t(), map()) :: :ok
  def tie(channel, conversation_id, handle, meta) do
    if enabled?(channel) and not is_nil(conversation_id) and is_binary(handle) do
      text = meta["message_text"]

      ConversationHistory.record(
        channel,
        conversation_id,
        "system",
        "the runtime tied #{handle} (#{meta["kind"] || "delegated"}, held by #{meta["owner"] || "?"}) to the message" <>
          at_phrase(meta["message_at"]) <>
          "; it stays open in the ledger until a record of its result reaches this chat.",
        %{
          "path" => "ledger",
          "ledger" => "tie",
          "handle" => handle,
          "kind" => meta["kind"] || "delegated",
          "owner" => meta["owner"],
          "message_at" => meta["message_at"],
          "message_sha" => if(is_binary(text), do: message_sha(text)),
          "message_excerpt" => if(is_binary(text), do: String.slice(text, 0, @quote_clip))
        }
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec plan_installment(String.t(), term(), String.t(), String.t(), keyword()) ::
          :ok | :skip | :error
  def plan_installment(channel, conversation_id, job_id, note, opts \\ []) do
    note = String.trim(to_string(note || ""))

    if enabled?(channel) and not is_nil(conversation_id) and note != "" do
      handle = "job:" <> job_id

      tie(channel, conversation_id, handle, %{
        "kind" => "plan",
        "owner" => opts[:owner],
        "message_at" => opts[:received_at],
        "message_text" => opts[:message_text]
      })

      anchor = anchor_for(channel, conversation_id, handle, Keyword.take(opts, [:turns, :now]))
      text = if anchor, do: anchor <> "\n" <> note, else: note

      record = %{
        "kind" => "installment",
        "origin" => "conversation_ledger",
        "ref" => %{"items" => [], "handle" => handle, "stage" => "plan"},
        "summary" => "plan before the work (#{job_id})",
        "solicits_reply" => false
      }

      push_fn =
        Keyword.get(
          opts,
          :push_fn,
          Application.get_env(:crane, :conversation_ledger_push_fn, &default_push/4)
        )

      result = push_fn.(channel, conversation_id, text, record)

      Crane.EventLog.append("job:#{job_id}", "ledger_plan_installment", %{
        channel: channel,
        anchored: not is_nil(anchor),
        chars: String.length(text),
        sent: result == :ok
      })

      if result == :ok, do: :ok, else: :error
    else
      :skip
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.plan_installment", e)
      :error
  end

  @spec note_outcome(String.t(), map(), term(), keyword()) :: term()
  def note_outcome(job_id, payload, outcome, opts \\ [])

  def note_outcome(job_id, payload, outcome, opts) when is_binary(job_id) and is_map(payload) do
    channel = get(payload, :channel)
    conv = get(payload, :conversation_id)
    origin = get(get(payload, :phase_fork_meta) || %{}, :origin_job_id)

    with true <- enabled?(channel) and not is_nil(conv),
         false <- get(payload, :dialogue) == true,
         nil <- get(payload, :investigation),
         nil <- get(payload, :ledger_disposition),
         {:done, result} <- outcome,
         {text, "complete"} <- result_text(result),
         false <- delivered_into_chat?(job_id, opts) do
      handles = ["job:" <> job_id] ++ if(is_binary(origin), do: ["reply:" <> origin], else: [])
      deliver(channel, conv, handles, text, opts)
    else
      _ -> :ignored
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_ledger.note_outcome", e)
      :ignored
  end

  def note_outcome(_, _, _, _), do: :ignored

  defp result_text(%{result: t} = r) when is_binary(t),
    do: {String.trim(t), to_string(Map.get(r, :status) || "complete")}

  defp result_text(%{"result" => t} = r) when is_binary(t),
    do: {String.trim(t), to_string(r["status"] || "complete")}

  defp result_text(_), do: nil

  defp delivered_into_chat?(job_id, opts) do
    effects =
      Keyword.get_lazy(opts, :effects, fn ->
        Crane.Jobs.ReportCheck.effects(Crane.ContextBuffer.get(job_id))
      end)

    Enum.any?(
      effects,
      &(String.starts_with?(&1, "send_media ok") and
          String.contains?(&1, "destination=conversation"))
    )
  rescue
    _ -> true
  end

  defp before?(_at, nil), do: false
  defp before?(nil, _since), do: false
  defp before?(at, since) when is_binary(at) and is_binary(since), do: at < since
  defp before?(_, _), do: false

  defp quoted(nil, _), do: "\"\""

  defp quoted(text, clip) do
    t = collapse(to_string(text))
    "\"" <> if(String.length(t) > clip, do: String.slice(t, 0, clip) <> "…", else: t) <> "\""
  end

  defp at_phrase(at) when is_binary(at) and byte_size(at) >= 16,
    do: " that arrived at " <> String.slice(at, 11, 5) <> "Z"

  defp at_phrase(_), do: ""

  defp clock(at) when is_binary(at) and byte_size(at) >= 16, do: String.slice(at, 11, 5) <> "Z"
  defp clock(_), do: "--:--"

  defp short(h) when is_binary(h), do: String.slice(h, 0, 8)

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_, _), do: nil
end
