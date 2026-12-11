# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Report do
  @moduledoc """
  Builds and delivers the daily evolution session report. It renders a session map as markdown
  covering the survey, the plan, each item's outcome, changes, items awaiting the owner, and
  API spend, and writes it to a file named by date. It also reads stored reports back by date,
  and delivers a summary by creating a board item and, depending on the notice setting,
  sending a short chat notice. Board and push access are injectable so delivery can run
  without side effects.
  - dir/0 and notice_mode/0 read the reports directory and notice mode settings.
  - render/1 builds the markdown without I/O.
  - write/2 stores a rendered report under its date.
  - read/2 returns a stored report by date.
  - deliver/3 creates the board item and sends the notice.
  """

  require Logger

  @notice_max 600
  @stream "evolution:sessions"

  def dir,
    do: Application.get_env(:crane, :evolution_reports_dir, "/data/governance/evolution/reports")

  def notice_mode do
    case Application.get_env(:crane, :evolution_report_notice, :board_and_operator) do
      m when m in [:board_and_operator, :board, :off] -> m
      _ -> :off
    end
  end

  def path_for(date, d \\ dir()) do
    if is_binary(date) and Regex.match?(~r/^\d{4}-\d{2}-\d{2}$/, date),
      do: {:ok, Path.join(d, date <> ".md")},
      else: {:error, :bad_date}
  end

  def read(date, d \\ dir()) do
    with {:ok, path} <- path_for(date, d) do
      case File.read(path) do
        {:ok, text} -> {:ok, %{date: date, path: path, text: text}}
        {:error, :enoent} -> {:error, :not_found}
        {:error, r} -> {:error, r}
      end
    end
  end

  @spec write(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def write(session, opts \\ []) do
    d = Keyword.get(opts, :reports_dir, dir())
    {:ok, path} = path_for(session["date"], d)

    with :ok <- File.mkdir_p(d),
         :ok <- File.write(path, render(session)) do
      {:ok, path}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @spec render(map()) :: String.t()
  def render(s) do
    snap = s["snapshot"] || %{}

    [
      "# Evolution session #{s["date"]} (#{s["session_id"]})\n\n",
      "Started #{s["started_at"]} by the #{s["trigger"]} trigger#{if s["by"], do: " (asked by #{s["by"]})", else: ""}, in #{s["mode"]} mode. ",
      ending(s),
      "\n\n",
      earlier(s["earlier_stops"]),
      "## What was surveyed\n\n",
      surveyed(snap),
      "\n## The plan\n\n",
      plan(s["plan"]),
      "\n## What each item became\n\n",
      became(s["items"] || [], s["followed"], s["mode"]),
      "\n## Changes\n\n",
      changes(snap["changes"], s["readback"]),
      "\n## What waits on the owner\n\n",
      waits(snap),
      "\n## Spend\n\n",
      spend(snap["spend"]),
      "\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp ending(%{"stopped" => %{"at_phase" => p, "reason" => r}}),
    do: "It STOPPED in its #{p} phase: #{r}."

  defp ending(_), do: "It ran to its report."

  defp earlier([_ | _] = stops) do
    lines =
      Enum.map_join(
        stops,
        "",
        &"- #{&1["session_id"]} stopped in its #{&1["at_phase"]} phase: #{&1["reason"]}\n"
      )

    "## Earlier sessions that stopped before their report\n\n" <> lines <> "\n"
  end

  defp earlier(_), do: ""

  defp surveyed(snap) when map_size(snap) == 0,
    do: "Nothing was surveyed: the session stopped before its survey.\n"

  defp surveyed(snap) do
    [
      section_line("Open needs (traces)", snap["traces"], fn t ->
        "#{t["open"]} open, #{t["stuck"]} stuck, #{length(t["orphaned"] || [])} orphaned in 14 days; #{length(t["rows"])} listed for the plan."
      end),
      section_line("Tool-failure families", snap["fix_families"], fn f ->
        offer = Enum.count(f["rows"], & &1["offerable"])

        "#{f["families_over_bar"]} families over the bar, #{length(f["rows"])} listed, #{offer} of them offerable as items."
      end),
      section_line("Changes", snap["changes"], fn c ->
        "#{c["in_flight"]} at their door, #{c["verified_7d"]} verified in 7 days, readbacks owed #{c["readbacks_owed"]}, done #{c["readbacks_done"]}."
      end),
      section_line("Routine forms", snap["forms"], fn f -> "#{length(f["rows"])} listed." end),
      section_line("Experiments", snap["experiments"], fn e ->
        "#{length(e["rows"])} open listed."
      end),
      section_line("Build items", snap["build_items"], fn b -> "#{b["open"]} open." end),
      section_line("Allowance", snap["allowance"], fn a -> allowance_text(a["value"]) end)
    ]
  end

  defp section_line(name, %{"status" => "ok"} = s, fun),
    do:
      "- #{name}: #{fun.(s)}#{if s["population"], do: " Population: #{s["population"]}.", else: ""}\n"

  defp section_line(name, %{"status" => "not_read", "reason" => r}, _fun),
    do: "- #{name}: UNREAD (#{r}). This says nothing about whether any exist.\n"

  defp section_line(name, _, _), do: "- #{name}: not in the snapshot.\n"

  defp plan(nil), do: "No plan: the session stopped before its plan phase.\n"

  defp plan(%{"parsed" => false} = p) do
    "The plan could not be used: #{p["reason"]}. Nothing was dispatched.#{job(p)}\n" <>
      if(p["raw"],
        do: "\nWhat the plan job returned (cut at 2,000 chars):\n\n```\n#{p["raw"]}\n```\n",
        else: ""
      )
  end

  defp plan(%{"items" => []} = p), do: "The plan chose no item. #{p["note"] || ""}#{job(p)}\n"

  defp plan(p) do
    refused = Enum.count(p["items"], &(&1["status"] == "refused"))

    "The steward's plan has #{length(p["items"])} item(s); #{refused} refused by the runtime.#{job(p)}" <>
      if(p["note"], do: " Its note: #{p["note"]}", else: "") <>
      "\n\n" <>
      Enum.map_join(p["items"], "", fn i ->
        base =
          "- #{i["row"]}: #{i["response"]}#{if i["actor"], do: " (actor #{i["actor"]})", else: ""} — #{i["why"] || "no reason given"}"

        if i["status"] == "refused",
          do: base <> ". REFUSED: #{i["reason"]}.\n",
          else: base <> ".\n"
      end)
  end

  defp job(%{"plan_job" => j}) when is_binary(j), do: " Plan job: #{j}."
  defp job(_), do: ""

  defp became([], _followed, _mode), do: "No item was dispatched.\n"

  defp became(items, followed, mode) do
    states = Map.new((followed && followed["items"]) || [], &{&1["row"], &1["became"]})

    lines =
      Enum.map_join(items, "", fn i ->
        st =
          case states[i["row"]] do
            %{"state" => s} = b ->
              " By the end of the follow: #{s}#{if b["holder"], do: " (#{b["holder"]})", else: ""}#{changes_of(b)}."

            _ ->
              ""
          end

        trace = if i["trace_id"], do: " trace #{i["trace_id"]}", else: ""

        "- #{i["row"]} #{i["response"]}: #{i["outcome"]}#{trace}.#{if i["detail"], do: " " <> i["detail"] <> ".", else: ""}#{st}\n"
      end)

    head =
      if mode == "observe",
        do:
          "Observe mode: nothing was dispatched; this is what each valid item would have done.\n\n",
        else: ""

    head <>
      lines <>
      if(followed && followed["settled"] == false,
        do: "\nThe follow ended at its deadline with some items still open.\n",
        else: ""
      )
  end

  defp changes_of(%{"changes" => [_ | _] = cs}),
    do: "; changes " <> Enum.map_join(cs, ", ", &"#{&1["change_id"]} #{&1["status"]}")

  defp changes_of(_), do: ""

  defp changes(%{"status" => "ok", "rows" => rows}, readback) do
    enacted = Enum.filter(rows, &(&1["status"] in ["enacted", "verified", "read_back"]))

    a =
      case enacted do
        [] ->
          "No change was enacted or verified in the survey's window.\n"

        list ->
          Enum.map_join(
            list,
            "",
            &"- #{&1["change_id"]} through the #{&1["door"]} door, #{&1["status"]}, decided by #{&1["decided_by"] || "not recorded"}#{readback_line(&1)}\n"
          )
      end

    a <> moved(readback)
  end

  defp changes(%{"status" => "not_read", "reason" => r}, readback),
    do: "The ledger was UNREAD (#{r}).\n" <> moved(readback)

  defp changes(_, readback), do: "The ledger was not surveyed.\n" <> moved(readback)

  defp readback_line(%{"readback" => %{} = rb}) do
    spec = rb[:spec] || rb["spec"] || %{}
    due = rb[:due_at] || rb["due_at"]
    result = rb[:result] || rb["result"]

    "; readback: #{spec["metric"] || "a count"} of #{spec["event_type"] || "events"} over #{spec["window_days"] || spec["after_days"] || "?"} days" <>
      if(result == nil,
        do: ", due #{String.slice(to_string(due), 0, 10)}",
        else: ", read: #{inspect(result, limit: 6)}"
      )
  end

  defp allowance_text(%{} = a) do
    act = a[:activations] || a["activations"] || %{}
    ws = a[:workshops] || a["workshops"] || %{}
    band = act[:closer_band] || act["closer_band"] || %{}

    "#{act[:used] || act["used"] || 0} of #{act[:limit] || act["limit"] || "?"} activations used today" <>
      if(map_size(band) > 0,
        do:
          " (#{band[:used] || band["used"] || 0} of #{band[:limit] || band["limit"] || "?"} in the closer band)",
        else: ""
      ) <>
      ", #{ws[:used] || ws["used"] || 0} of #{ws[:limit] || ws["limit"] || "?"} workshops, #{a[:earned] || a["earned"] || 0} earned by verified closes; mode #{a[:mode] || a["mode"] || "?"}"
  end

  defp allowance_text(other), do: inspect(other, limit: 12)
  defp readback_line(_), do: ""

  defp moved(%{"moved" => [_ | _] = m}),
    do:
      "\nMoved during this session: " <>
        Enum.map_join(m, "; ", &"#{&1["change_id"]} #{&1["from"]} → #{&1["to"]}") <> ".\n"

  defp moved(%{"changes_after" => "not_read" <> _ = u}),
    do: "\nAfter the ledger's tick the ledger was #{u}.\n"

  defp moved(%{}), do: "\nNo change moved during this session.\n"
  defp moved(_), do: ""

  defp waits(snap) do
    code =
      case snap["changes"] do
        %{"status" => "ok", "rows" => rows} ->
          case Enum.filter(
                 rows,
                 &(&1["door"] == "code" and &1["status"] in ["deciding", "passed"])
               ) do
            [] ->
              "- No code change awaits ratification.\n"

            list ->
              "- Code changes awaiting ratification: " <>
                Enum.map_join(list, ", ", & &1["change_id"]) <> ".\n"
          end

        _ ->
          "- Code changes awaiting ratification: the ledger was not read.\n"
      end

    orphans =
      case snap["traces"] do
        %{"status" => "ok", "orphaned" => [_ | _] = o} ->
          "- Orphaned traces (no holder at any tier, 14 days): " <>
            (o
             |> Enum.uniq_by(& &1["trace_id"])
             |> Enum.map_join(", ", &"#{&1["trace_id"]} (#{&1["kind"]})")) <> ".\n"

        %{"status" => "ok"} ->
          "- No trace was orphaned in 14 days.\n"

        _ ->
          "- Orphaned traces: the trace rows were not read.\n"
      end

    build =
      case snap["build_items"] do
        %{"status" => "ok", "open" => n} -> "- #{n} build item(s) addressed to engineer are open.\n"
        _ -> "- Build items: the board was not read.\n"
      end

    [code, orphans, build]
  end

  defp spend(%{"status" => "ok"} = s) do
    ws =
      for {w, v} <- s["windows"] || %{},
          do: "#{w} #{usd(v["spent_micro_usd"])} of #{usd(v["cap_micro_usd"])}"

    y =
      case s["yesterday"] do
        %{"status" => "ok"} = y ->
          " Yesterday (#{y["day"]}): #{usd(y["activation_micro_usd"])} on the activation channel and #{usd(y["session_jobs_micro_usd"])} on the previous session's jobs, of #{usd(y["all_jobs_micro_usd"])} on all jobs."

        %{"reason" => r} ->
          " Yesterday's spend was UNREAD (#{r})."

        _ ->
          ""
      end

    "API envelope (#{s["mode"]} mode): #{Enum.join(ws, "; ")}.#{y}\n"
  end

  defp spend(%{"status" => "not_read", "reason" => r}), do: "Spend was UNREAD (#{r}).\n"
  defp spend(_), do: "Spend was not surveyed.\n"

  defp usd(n) when is_integer(n), do: "$" <> :erlang.float_to_binary(n / 1_000_000, decimals: 2)
  defp usd(other), do: to_string(other || "n/a")

  @spec deliver(map(), String.t(), keyword()) :: map()
  def deliver(session, path, opts \\ []) do
    case Keyword.get(opts, :mode, notice_mode()) do
      :off ->
        %{board: :off, notice: :off}

      :board ->
        %{board: board(session, path, opts), notice: :board_only}

      :board_and_operator ->
        %{board: board(session, path, opts), notice: notice(session, path, opts)}
    end
  end

  def board_attrs(session, path) do
    date = session["date"]

    %{
      "title" => "[evolution] daily session #{date}: #{headline(session)}",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:evolution_session",
      "source_id" => "evolution-report:#{date}",
      "context" => String.slice(summary(session), 0, 1_500),
      "next_step" =>
        "Read the report: GET /improvement/evolution/reports/#{date} (file #{path}).",
      "tags" => ["crane", "evolution", "self-improvement"]
    }
  end

  defp board(session, path, opts) do
    attrs = board_attrs(session, path)
    pending = Keyword.get(opts, :board_pending, &Crane.AddressBoard.all_pending/0)
    create = Keyword.get(opts, :board_create, &Crane.AddressBoard.create/1)

    if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      :duplicate
    else
      case create.(attrs) do
        {:ok, item} -> {:created, item["id"]}
        other -> {:error, other}
      end
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp notice(session, path, opts) do
    date = session["date"]

    case Keyword.get(opts, :rows, :not_read) do
      :not_read ->
        :rows_not_read

      rows ->
        if Enum.any?(rows, &(&1.type == "report_notice_sent" and &1.payload["date"] == date)) do
          :already_sent_today
        else
          send_notice(session, path, opts)
        end
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp send_notice(session, path, opts) do
    destination =
      Keyword.get_lazy(opts, :destination, &Crane.Channels.StandingMedia.destination/0)

    push = Keyword.get(opts, :push_fn, &Crane.Channels.Telegram.push_reply/4)
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)

    case destination do
      {:ok, chat_id} ->
        result = push.(chat_id, notice_text(session, path), "evolution_session", record: false)

        append.(@stream, "report_notice_sent", %{
          "date" => session["date"],
          "session_id" => session["session_id"],
          "result" => inspect(result) |> String.slice(0, 200)
        })

        {:sent, result}

      other ->
        {:no_destination, other}
    end
  end

  def notice_text(session, path) do
    tail = " Report: #{path}. [system notice, not part of the chat]"
    head = "crane evolution session #{session["date"]}: " <> summary(session)
    room = @notice_max - String.length(tail)
    head = if String.length(head) > room, do: String.slice(head, 0, room - 2) <> " …", else: head
    head <> tail
  end

  defp headline(s) do
    items = get_in(s, ["plan", "items"]) || []
    valid = Enum.count(items, &(&1["status"] == "valid"))
    refused = length(items) - valid

    "#{valid} item(s) planned, #{refused} refused" <>
      if(s["stopped"], do: ", stopped early", else: "")
  end

  @doc false
  def summary(s) do
    snap = s["snapshot"] || %{}
    t = snap["traces"] || %{}
    f = snap["fix_families"] || %{}

    surveyed =
      [
        if(t["status"] == "ok",
          do: "#{t["open"]} open needs (#{t["stuck"]} stuck)",
          else: "needs not read"
        ),
        if(f["status"] == "ok",
          do: "#{f["families_over_bar"]} tool-failure families over the bar",
          else: "failure families not read"
        )
      ]
      |> Enum.join(", ")

    plan =
      case s["plan"] do
        %{"parsed" => false, "reason" => r} ->
          "no usable plan (#{r})"

        %{"items" => items} ->
          ("plan: " <>
             Enum.map_join(
               Enum.filter(items, &(&1["status"] == "valid")),
               "; ",
               &"#{&1["row"]} #{&1["response"]}"
             ))
          |> then(&if(&1 == "plan: ", do: "plan: no item", else: &1))

        _ ->
          "no plan"
      end

    outcomes =
      case s["items"] || [] do
        [] ->
          ""

        items ->
          " Outcomes: " <> Enum.map_join(items, "; ", &"#{&1["row"]} #{&1["outcome"]}") <> "."
      end

    stopped =
      if s["stopped"],
        do: " Stopped in #{s["stopped"]["at_phase"]}: #{s["stopped"]["reason"]}.",
        else: ""

    "surveyed #{surveyed}; #{headline(s)}; #{plan}.#{outcomes}#{stopped}"
  end
end
