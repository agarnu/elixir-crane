# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Needs.GapNotice do
  @moduledoc """
  Turns a detected gap in crane's capabilities into a routing decision. Given a gap map, it
  chooses a disposition (log_only, specialist, workshop, or defer), selects the live actors
  who should act on it, and records the decision to the improvement:gaps event stream. In
  enact mode it also posts pending notices to the address board and closes or opens matching
  trace entries. Behavior is controlled by the gap_notice_mode and gap_notice_builders
  application settings, and with mode :off nothing is recorded or sent.
  - mode/0 returns the configured :off, :observe, or :enact mode, defaulting to :observe.
  - notice/2 plans a gap, appends its row to the event log, and in enact mode delivers
    notices.
  - plan/2 returns the disposition, specialists, footholds, and reason without writing records
    or notices.
  - specialists/2 lists the live actors holding the capabilities that own a gap kind.
  - owner_capabilities/0 maps gap kinds to owning capabilities, adding builder capabilities
    when gap_notice_builders is enabled.
  """

  require Logger

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @stream "improvement:gaps"
  @modes [:off, :observe, :enact]
  @owner_capability %{
    "actor" => "specialist-design",
    "skill" => "soul-authoring",
    "tool" => "novel-tool-escalation",
    "check" => "system-engineering-escalation",
    "permission" => "system-engineering-escalation"
  }
  @builder_capability %{
    "tool" => "code-execution",
    "check" => "code-change-drafting"
  }
  @builder_step %{
    "code-execution" =>
      "You can build this yourself: write the missing tool as a script and hand it to `evolve` with door=script. " <>
        "If a script cannot meet it, decline with the reason. No reply means nothing changes.",
    "code-change-drafting" =>
      "You can draft this yourself: hand it to `evolve` with door=code as a need for a code change. " <>
        "If it is not a code change, decline with the reason. No reply means nothing changes."
  }
  @not_footholds ~w(gap-triage engineer)
  @max_footholds 3
  @max_specialists 2

  def mode do
    case Application.get_env(:crane, :gap_notice_mode, :observe) do
      m when m in @modes -> m
      _ -> :observe
    end
  end

  def stream, do: @stream

  def owner_capabilities do
    if builders?(),
      do:
        Map.merge(
          @owner_capability,
          Map.new(@builder_capability, fn {k, b} -> {k, [b, @owner_capability[k]]} end)
        ),
      else: @owner_capability
  end

  def owner_capability_list(kind), do: List.wrap(Map.get(owner_capabilities(), kind))

  def builders?, do: Application.get_env(:crane, :gap_notice_builders, true) == true

  def notice(gap, opts \\ []) when is_map(gap) do
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      %{disposition: "off", notify: []}
    else
      p = plan(gap, opts)
      gap = Map.put(gap, :origin, notice_origin(gap))

      created =
        if mode == :enact,
          do: Enum.map(p.notify, &notify(&1, gap, p, opts)),
          else: []

      row =
        %{
          "kind" => gap[:kind],
          "need" => gap[:need],
          "key" => gap[:key],
          "finding" => gap[:finding],
          "source" => gap[:source],
          "detected_by" => List.wrap(gap[:detected_by]),
          "already" => gap[:disposition],
          "notified_by_seam" => List.wrap(gap[:notified]),
          "patched" => gap[:patched] == true,
          "buildable" => Crane.Needs.BuildAttempt.builder_for(gap[:kind]) != nil,
          "job_id" => gap[:job_id],
          "detail" => gap[:detail] && String.slice(to_string(gap[:detail]), 0, 400),
          "disposition" => p.disposition,
          "specialists" => p.specialists,
          "footholds" => p.footholds,
          "foothold_lookup" => p.foothold_lookup,
          "notify" => p.notify,
          "reason" => p.reason,
          "delivery" => if(p.notify == [], do: "log", else: "board_pull"),
          "created" => created,
          "mode" => to_string(mode)
        }

      log(opts).append(@stream, "gap_noticed", row)
      trace_gap(gap, p, row)
      Map.put(p, :created, created)
    end
  rescue
    e ->
      Crane.FailSoft.record("gap_notice.notice", e)
      %{disposition: "error", notify: [], reason: Exception.message(e)}
  end

  defp trace_gap(gap, plan, row) do
    kind = "gap:" <> if is_binary(gap[:kind]) and gap[:kind] != "", do: gap[:kind], else: "need"

    key =
      (is_binary(gap[:key]) and gap[:key] != "" and gap[:key]) ||
        Crane.Needs.GapName.key(gap[:need] || "")

    cond do
      not Crane.Trace.kind?(kind) or key == "" ->
        :ok

      gap[:patched] == true ->
        Crane.Trace.close_by("gap:need", key, %{
          by: "gap_notice",
          how: "patched",
          reason: plan.reason
        })

        Crane.Trace.close_by(kind, key, %{
          by: "gap_notice",
          disposition: row["disposition"],
          reason: plan.reason
        })

        Crane.Orchestrator.Engine.gap_closed(key, %{
          how: "patched",
          by: "gap_notice",
          detail: plan.reason,
          need: gap[:need],
          job_id: gap[:job_id]
        })

      plan.disposition == "log_only" ->
        Crane.Trace.close_by("gap:need", key, %{
          by: "gap_notice",
          how: "log_only",
          reason: plan.reason
        })

      true ->
        if kind != "gap:need",
          do:
            Crane.Trace.close_by("gap:need", key, %{by: "gap_notice", how: "triaged", kind: kind})

        Crane.Trace.open(kind, %{
          key: key,
          text: gap[:need] || gap[:finding],
          written_by: gap[:source],
          detected_by: List.wrap(gap[:detected_by]),
          candidates: plan.specialists,
          job_id: gap[:job_id],
          origin: gap[:origin],
          source: %{
            stream: @stream,
            type: "gap_noticed",
            disposition: plan.disposition,
            delivery: row["delivery"]
          }
        })
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("gap_notice.trace_gap", e)
      :ok
  end

  def plan(gap, opts \\ []) do
    detected = List.wrap(gap[:detected_by])
    already = MapSet.new(List.wrap(gap[:notified]) ++ detected)
    base = %{specialists: [], footholds: [], foothold_lookup: nil, notify: []}

    cond do
      gap[:patched] == true ->
        Map.merge(base, %{
          disposition: "log_only",
          reason: "patched in flight: #{gap[:disposition] || "built"}"
        })

      gap[:log_only] == true ->
        Map.merge(base, %{
          disposition: "log_only",
          reason: "not a need to act on: #{gap[:finding] || gap[:disposition] || "no finding"}"
        })

      (held = specialists_by_capability(gap[:kind], opts)) != [] ->
        owners = Enum.map(held, &elem(&1, 0))

        Map.merge(base, %{
          disposition: "specialist",
          specialists: owners,
          notify: Enum.reject(owners, &MapSet.member?(already, &1)),
          reason:
            "#{gap[:kind]} is #{Enum.join(owners, ", ")}'s to act on (#{Enum.join(owner_capability_list(gap[:kind]), ", ")})"
        })
        |> put_builders(held)

      true ->
        case footholds(gap[:need], detected, opts) do
          {:ok, [_ | _] = fs} ->
            Map.merge(base, %{
              disposition: "workshop",
              footholds: fs,
              foothold_lookup: "read",
              notify: Enum.reject(fs, &MapSet.member?(already, &1)),
              reason:
                "no #{gap[:kind] || "kind"} owner; #{Enum.join(fs, ", ")} claim part of '#{gap[:need]}' — the knowledge is partly inside crane"
            })

          {:ok, []} ->
            Map.merge(base, %{
              disposition: "defer",
              foothold_lookup: "read",
              notify: Enum.reject([Crane.Principals.responsible()], &MapSet.member?(already, &1)),
              reason:
                "no #{gap[:kind] || "kind"} owner and no actor in crane claims any part of '#{gap[:need]}' — the knowledge lives outside crane"
            })

          {:error, why} ->
            Map.merge(base, %{
              disposition: "defer",
              foothold_lookup: "failed",
              notify: Enum.reject([Crane.Principals.responsible()], &MapSet.member?(already, &1)),
              reason:
                "no owner, and the foothold lookup failed (#{String.slice(to_string(why), 0, 120)}) — deferred, never read as a group having it"
            })
        end
    end
  end

  def specialists(kind, opts \\ []),
    do: kind |> specialists_by_capability(opts) |> Enum.map(&elem(&1, 0))

  defp specialists_by_capability(kind, opts) do
    who = Keyword.get(opts, :who_knows_fn, &EDS.who_knows/1)

    case Map.get(owner_capabilities(), kind) do
      nil ->
        []

      [_ | _] = caps ->
        caps
        |> Enum.flat_map(fn cap ->
          cap |> live_holders(who) |> Enum.take(1) |> Enum.map(&{&1, cap})
        end)
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.take(@max_specialists)

      cap ->
        cap |> live_holders(who) |> Enum.take(@max_specialists) |> Enum.map(&{&1, cap})
    end
  rescue
    e ->
      Crane.FailSoft.record("gap_notice.specialists", e)
      []
  end

  defp live_holders(cap, who) do
    cap
    |> who.()
    |> Enum.filter(&(to_string(&1[:status]) in ["active", "idle"]))
    |> Enum.map(&to_string(&1[:id]))
  end

  defp put_builders(plan, held) do
    case for({id, cap} <- held, Map.has_key?(@builder_step, cap), into: %{}, do: {id, cap}) do
      b when b == %{} -> plan
      b -> Map.put(plan, :builders, b)
    end
  end

  @doc false
  def footholds(need, detected, opts) do
    if is_binary(need) and String.trim(need) != "" do
      fs = Keyword.get(opts, :footholds_fn, &discover/1).(need)

      case fs do
        {:error, _} = err ->
          err

        ids when is_list(ids) ->
          {:ok,
           ids
           |> Enum.reject(&(&1 in @not_footholds or &1 in detected))
           |> Enum.uniq()
           |> Enum.take(@max_footholds)}
      end
    else
      {:ok, []}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp discover(need) do
    cands =
      case Crane.Discovery.resolve(need, limit: 5) do
        {:confident, c, _how, _meta} -> [c]
        {:candidates, cs, _meta} -> cs
        {:nothing, _} -> []
      end

    for c <- cands,
        c[:kind] == :actor,
        to_string(c[:status]) in ["active", "idle"],
        do: c[:id] || c[:name]
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, inspect(reason, limit: 5)}
  end

  defp notify(to, gap, p, opts) do
    board_fn = Keyword.get(opts, :board_fn, &Crane.AddressBoard.create/1)
    pending_fn = Keyword.get(opts, :pending_fn, &pending/0)
    source_id = "gap-notice:#{gap[:key] || gap[:need]}:#{to}"

    if Enum.any?(pending_fn.(), &(Map.get(&1, "source_id") == source_id)) do
      %{"to" => to, "created" => false, "why" => "already pending"}
    else
      case board_fn.(item(to, gap, p, source_id)) do
        {:ok, it} -> %{"to" => to, "created" => true, "id" => it["id"]}
        other -> %{"to" => to, "created" => false, "why" => inspect(other, limit: 6)}
      end
    end
  rescue
    e -> %{"to" => to, "created" => false, "why" => Exception.message(e)}
  end

  @doc false
  def item(to, gap, p, source_id) do
    others = (p.footholds ++ p.specialists) -- [to]

    role =
      case p.disposition do
        "specialist" ->
          "You are the relevant specialist for this kind of gap"

        "workshop" ->
          "No actor owns this kind of gap; you claim part of the need" <>
            if(others == [], do: "", else: ", as do #{Enum.join(others, ", ")}")

        "defer" ->
          "Nobody in crane claims any part of this need; it is deferred to the self-improvement plane"

        d ->
          d
      end

    %{
      "title" =>
        "Gap noticed: '#{gap[:need]}' (#{gap[:kind] || "unclassified"}, #{gap[:finding] || "no finding"})"
        |> String.slice(0, 200),
      "role" => "actor",
      "addressee" => to,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id,
      "context" =>
        "Detected by #{Enum.join(List.wrap(gap[:detected_by]), ", ")} (source #{gap[:source] || "?"}). " <>
          "Already done at the seam: #{gap[:disposition] || "nothing"}. #{role}. " <>
          if(gap[:detail],
            do: "Detail: #{String.slice(to_string(gap[:detail]), 0, 600)}",
            else: ""
          ),
      "next_step" =>
        case {p.disposition, Map.get(Map.get(p, :builders, %{}), to)} do
          {"defer", _} ->
            "Self-improvement: decide whether this is worth building (research, a tool, a soul) or decline with a reason."

          {_, cap} when is_binary(cap) ->
            @builder_step[cap]

          _ ->
            "Act on it if it is yours to act on (build, alias, register, fix the check), or decline with a reason. No reply means nothing changes."
        end,
      "tags" => ["crane", "gap-notice", p.disposition, gap[:kind] || "unclassified"],
      "job_id" => gap[:job_id],
      "origin" => gap[:origin] || Crane.Trace.job_origin(gap[:job_id])
    }
  end

  defp pending do
    Crane.AddressBoard.all_pending()
  rescue
    e ->
      Crane.FailSoft.record("gap_notice.pending", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("gap_notice.pending", {:exit, reason})
      []
  end

  defp log(opts), do: Keyword.get(opts, :log, Crane.EventLog)

  defp notice_origin(gap),
    do: Crane.Trace.least_trusted([gap[:origin], Crane.Trace.job_origin(gap[:job_id])])
end
