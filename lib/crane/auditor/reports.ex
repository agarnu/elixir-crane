# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Reports do
  @moduledoc """
  Holds the audit reports written by the auditor. A GenServer keeps reports in a public ETS
  table, rehydrates them from the auditor report event stream at startup, and serves them
  through list and get. Publishing and amending require a validated warrant, and each change
  is appended to the event stream. When file writing is enabled, reports are also saved as
  JSON and rendered as markdown. Published reports create summary and recommendation items on
  the address board, and cascade-report items are marked done once the cascade hold they
  describe is released.
  - publish/3 and amend/4 validate a warrant, then store the report or patch and emit an
    event.
  - list/1 and get/2 read reports from the ETS table.
  - cascade_cleared/2 and reconcile_cascade/1 decide open cascade-report board items when
    holds are released.
  - reset/1 clears the table.
  - Options include :table, :emitter, :board_fn, :write_files, :replay, and
    :boot_reconcile_ms.
  """

  use GenServer
  require Logger

  alias Crane.Auditor.{Store, Warrant}

  @table :crane_auditor_reports
  @stream "auditor:reports"
  @replay_limit 500

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec publish(GenServer.server(), Warrant.t(), map()) :: {:ok, map()} | {:error, term()}
  def publish(server \\ __MODULE__, warrant, report) when is_map(report) do
    with {:ok, principal} <- Warrant.validate(warrant) do
      GenServer.call(server, {:publish, principal, report})
    end
  end

  @spec amend(GenServer.server(), Warrant.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def amend(server \\ __MODULE__, warrant, id, patch) when is_binary(id) and is_map(patch) do
    with {:ok, principal} <- Warrant.validate(warrant) do
      GenServer.call(server, {:amend, principal, id, patch})
    end
  end

  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    :ets.tab2list(table)
    |> Enum.map(fn {_id, r} -> r end)
    |> Enum.sort_by(& &1["published_at"], :desc)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("reports.list", e)
      []
  end

  def get(id, opts \\ []) when is_binary(id) do
    table = Keyword.get(opts, :table, @table)

    case :ets.lookup(table, id) do
      [{_, r}] -> r
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec cascade_cleared(GenServer.server(), map()) :: :ok
  def cascade_cleared(server \\ __MODULE__, info) when is_map(info) do
    GenServer.cast(server, {:cascade_cleared, info})
  end

  @spec reconcile_cascade(GenServer.server()) :: [String.t()]
  def reconcile_cascade(server \\ __MODULE__),
    do: GenServer.call(server, {:reconcile_cascade, %{}})

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  def stream, do: @stream

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    state = %{
      table: table,
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      board_fn: Keyword.get(opts, :board_fn, &Crane.AddressBoard.create/1),
      write_files: Keyword.get(opts, :write_files, true),
      docket_fn: Keyword.get(opts, :docket_fn, &Crane.Auditor.Docket.get/1),
      hold_status_fn: Keyword.get(opts, :hold_status_fn, &Crane.AuditGate.status/0),
      board_all_fn: Keyword.get(opts, :board_all_fn, &Crane.AddressBoard.all/0),
      decide_fn: Keyword.get(opts, :decide_fn, &Crane.AddressBoard.record_decision/3),
      annotate_fn: Keyword.get(opts, :annotate_fn, &Crane.AddressBoard.annotate/3)
    }

    replayed = replay(Keyword.get(opts, :replay), table)

    if replayed > 0,
      do: Logger.info("[auditor] #{replayed} report event(s) rehydrated from #{@stream}")

    case Keyword.get(opts, :boot_reconcile_ms, 60_000) do
      ms when is_integer(ms) and ms >= 0 -> Process.send_after(self(), :boot_reconcile, ms)
      _ -> :ok
    end

    {:ok, state}
  end

  @impl true
  def handle_cast({:cascade_cleared, info}, state) do
    decide_cleared(state, stringify(info))
    {:noreply, state}
  end

  @impl true
  def handle_info(:boot_reconcile, state) do
    decide_cleared(state, %{})
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:publish, principal, report}, _from, state) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    id =
      Map.get(report, "id") || Map.get(report, :id) ||
        "audr-" <> (:crypto.strong_rand_bytes(5) |> Base.encode16(case: :lower))

    report =
      report
      |> stringify()
      |> Map.merge(%{
        "id" => id,
        "published_by" => principal,
        "published_at" => now,
        "amendments" => []
      })
      |> Crane.JsonSafe.sanitize()

    :ets.insert(state.table, {id, report})
    emit(state, "report_published", report)
    if state.write_files, do: Store.write_report(id, report, render_markdown(report))

    if board_items?() do
      post_to_board(state, report)
      decide_cleared(state, %{})
    end

    Logger.warning(
      "[auditor] REPORT PUBLISHED #{id} (#{report["kind"]}, #{report["scope"]}): #{report["verdict"]} by #{report["basis"]}"
    )

    {:reply, {:ok, report}, state}
  end

  def handle_call({:amend, principal, id, patch}, _from, state) do
    case :ets.lookup(state.table, id) do
      [] ->
        {:reply, {:error, :not_found}, state}

      [{_, report}] ->
        now = DateTime.to_iso8601(DateTime.utc_now())

        patch =
          patch |> stringify() |> Map.drop(["id", "published_at", "published_by", "amendments"])

        amended =
          report
          |> Map.merge(patch)
          |> Map.update(
            "amendments",
            [],
            &(&1 ++ [%{"by" => principal, "at" => now, "keys" => Map.keys(patch)}])
          )
          |> Crane.JsonSafe.sanitize()

        :ets.insert(state.table, {id, amended})

        emit(state, "report_amended", %{
          "id" => id,
          "by" => principal,
          "at" => now,
          "patch" => patch
        })

        if state.write_files, do: Store.write_report(id, amended, render_markdown(amended))
        {:reply, {:ok, amended}, state}
    end
  end

  def handle_call({:reconcile_cascade, info}, _from, state) do
    {:reply, decide_cleared(state, info), state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(state.table)
    {:reply, :ok, state}
  end

  defp post_to_board(state, report) do
    id = report["id"]
    scope = report["scope"] || "global"
    roots = cascade_roots(state, report)

    summary_item =
      %{
        "id" => "audit-report-#{id}",
        "title" => "Audit report #{id}: #{report["verdict"]} (#{report["basis"]}) — #{scope}",
        "description" => summary_text(report),
        "role" => "user",
        "channel" => "governance",
        "source_id" => "auditor:#{id}",
        "tags" => ["audit", "report"],
        "priority" => if(report["verdict"] in ["correct", "escalate"], do: "high", else: "normal")
      }
      |> then(fn item ->
        if roots == [], do: item, else: Map.put(item, "cascade_roots", roots)
      end)

    safe_create(state, summary_item)

    report["recommendations"]
    |> List.wrap()
    |> Enum.with_index(1)
    |> Enum.each(fn {rec, n} ->
      text = String.slice(to_string(rec), 0, 1_500)

      safe_create(state, %{
        "id" => "audit-rec-#{id}-#{n}",
        "title" => "Audit recommendation (#{id} ##{n})",
        "description" => text,
        "report_id" => id,
        "context" =>
          "Recommendation ##{n} of audit report #{id} (read the report with audit_reports, id=#{id}; " <>
            "this board item's id is not a report id): " <> String.slice(text, 0, 600),
        "role" => "actor",
        "channel" => "governance",
        "source_id" => "auditor:#{id}:#{n}",
        "tags" => ["audit", "recommendation", scope],
        "priority" => "normal"
      })
    end)
  end

  defp summary_text(report) do
    acts =
      [
        {"Already enacted by the committee", report["corrections_enacted"]},
        {"Proposed, not enacted", report["corrections_declined"]}
      ]
      |> Enum.flat_map(fn {label, list} ->
        case List.wrap(list) |> Enum.map(&lever_line/1) |> Enum.reject(&(&1 == "")) do
          [] -> []
          lines -> ["#{label}: " <> Enum.join(lines, "; ") <> "."]
        end
      end)

    body =
      String.slice(to_string(report["summary"] || ""), 0, if(acts == [], do: 1_500, else: 1_100))

    Enum.join([body | acts], "\n\n") |> String.slice(0, 1_500)
  end

  defp lever_line(%{} = c) do
    c = stringify(c)

    case c["lever"] do
      nil -> ""
      lever -> to_string(lever) <> if(c["declined"], do: " (#{c["declined"]})", else: "")
    end
  end

  defp lever_line(_), do: ""

  defp cascade_roots(state, report) do
    report["docket_items"]
    |> List.wrap()
    |> Enum.flat_map(fn dk ->
      case safe_call(fn -> state.docket_fn.(dk) end, nil) do
        %{} = item ->
          item = stringify(item)
          payload = stringify(item["payload"] || %{})

          if to_string(item["action"]) == "cascade:intervene",
            do: payload["roots"] |> List.wrap() |> Enum.filter(&is_binary/1),
            else: []

        _ ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp decide_cleared(state, info) do
    if board_items?() do
      case safe_call(fn -> state.hold_status_fn.() end, :unreadable) do
        %{} = status ->
          held =
            if Map.get(status, :cascade_active) || Map.get(status, "cascade_active"),
              do: List.wrap(Map.get(status, :cascade_roots) || Map.get(status, "cascade_roots")),
              else: []

          safe_call(fn -> state.board_all_fn.() end, [])
          |> Enum.filter(&open_cascade_item?/1)
          |> Enum.reject(fn item -> Enum.any?(item["cascade_roots"], &(&1 in held)) end)
          |> Enum.flat_map(&decide_item(state, &1, info))

        _ ->
          Logger.warning(
            "[auditor] hold state unreadable — cascade report items left as they are"
          )

          []
      end
    else
      []
    end
  end

  defp open_cascade_item?(item) do
    is_binary(item["source_id"]) and String.starts_with?(item["source_id"], "auditor:") and
      is_list(item["cascade_roots"]) and item["cascade_roots"] != [] and
      not Crane.AddressBoard.terminal_status?(item["status"])
  end

  defp decide_item(state, item, info) do
    "auditor:" <> report_id = item["source_id"]
    report = get(report_id, table: state.table) || %{}
    now = DateTime.to_iso8601(DateTime.utc_now())
    {by, how} = released_by(info, report)
    at = info["at"] || now

    resolution =
      "DECIDED #{now} (auditor reports, hold lifecycle): the cascade hold this report describes " <>
        "(roots #{Enum.join(item["cascade_roots"], ", ")}) is no longer held — #{how}" <>
        if(info["at"], do: " at #{at}", else: ", seen at #{now}") <>
        ". No operator action is needed on the hold. The verdict stands as the record; its " <>
        "recommendation items are not decided by this and stay open."

    case safe_call(
           fn ->
             state.decide_fn.(item["id"], "done_verified", %{
               "resolution" => resolution,
               "decided_by" => "auditor:reports"
             })
           end,
           :error
         ) do
      :ok ->
        note =
          "#{now}: the cascade hold this was written during (#{Enum.join(item["cascade_roots"], ", ")}) " <>
            "is released — #{how}. A recommendation to release that hold is moot; any other still needs a decision."

        report["recommendations"]
        |> List.wrap()
        |> Enum.with_index(1)
        |> Enum.each(fn {_rec, n} ->
          safe_call(
            fn -> state.annotate_fn.("audit-rec-#{report_id}-#{n}", "hold_context", note) end,
            :error
          )
        end)

        emit(state, "report_board_decided", %{
          "id" => report_id,
          "item" => item["id"],
          "released_by" => by,
          "at" => at,
          "decided_at" => now
        })

        [item["id"]]

      other ->
        Logger.warning("[auditor] could not decide #{item["id"]}: #{inspect(other)}")
        []
    end
  end

  defp released_by(%{"cleared_by" => by}, _report) when is_binary(by),
    do: {by, release_phrase(by)}

  defp released_by(_info, report) do
    by_committee? =
      report["corrections_enacted"]
      |> List.wrap()
      |> Enum.any?(&(is_map(&1) and to_string(stringify(&1)["lever"]) == "release_cascade_hold"))

    if by_committee?,
      do: {"auditor:#{report["session"]}", release_phrase("auditor:#{report["session"]}")},
      else:
        {nil,
         "released before this check (by the hold's TTL or an operator; the release event names which)"}
  end

  defp release_phrase("cascade_guard:ttl"),
    do: "self-released by CascadeGuard's 30-minute TTL, as designed"

  defp release_phrase("auditor:" <> _ = by),
    do: "released by the audit committee's own release_cascade_hold correction (#{by})"

  defp release_phrase(by), do: "released by #{by}"

  defp board_items?, do: Application.get_env(:crane, :auditor_board_items, true)

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end

  defp safe_create(%{board_fn: create}, attrs) do
    case create.(attrs) do
      {:ok, _} ->
        :ok

      {:error, :duplicate_id} ->
        :ok

      {:error, why} ->
        Logger.warning("[auditor] board item for #{attrs["id"]} failed: #{inspect(why)}")
    end
  rescue
    e -> Logger.warning("[auditor] board item for #{attrs["id"]} failed: #{Exception.message(e)}")
  catch
    :exit, r -> Logger.warning("[auditor] board item for #{attrs["id"]} exited: #{inspect(r)}")
  end

  @spec render_markdown(map()) :: String.t()
  def render_markdown(r) do
    lines =
      [
        "# Audit report #{r["id"]}",
        "",
        "- kind: #{r["kind"]} · scope: #{r["scope"]} · trigger: #{inspect(r["trigger"])}",
        "- session: #{r["session"]} · opened: #{r["opened_at"]} · closed: #{r["closed_at"]}",
        "- verdict: **#{r["verdict"]}** by **#{r["basis"]}** after #{r["rounds_run"]} round(s); seats: #{inspect(r["seats"])} (diversity: #{r["diversity"]})",
        "",
        "## Summary",
        to_string(r["summary"] || ""),
        "",
        "## Findings",
        bullets(r["findings"]),
        "",
        "## Corrections enacted (emergency, bounded)",
        bullets(r["corrections_enacted"]),
        "",
        "## Corrections proposed but not enacted",
        bullets(r["corrections_declined"]),
        "",
        "## Recommendations (for the system's specialists)",
        bullets(r["recommendations"]),
        "",
        "## Dissent",
        bullets(r["dissent"]),
        "",
        "## Emergency acts during the audit",
        bullets(r["emergency_acts"]),
        "",
        "## Docket items reviewed",
        bullets(r["docket_items"]),
        ""
      ]

    Enum.join(lines, "\n")
  end

  defp bullets(nil), do: "- (none)"
  defp bullets([]), do: "- (none)"

  defp bullets(items) when is_list(items) do
    Enum.map_join(items, "\n", fn
      s when is_binary(s) -> "- " <> s
      other -> "- " <> inspect(other, limit: 40, printable_limit: 400)
    end)
  end

  defp bullets(other), do: "- " <> inspect(other)

  defp replay(nil, _table), do: 0

  defp replay(reader, table) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.reduce(0, fn e, n ->
      type = Map.get(e, :type) || Map.get(e, "type")
      payload = stringify(Map.get(e, :payload) || Map.get(e, "payload") || %{})

      case {type, payload} do
        {"report_published", %{"id" => id} = r} when is_binary(id) ->
          :ets.insert(table, {id, r})
          n + 1

        {"report_amended", %{"id" => id, "patch" => patch}}
        when is_binary(id) and is_map(patch) ->
          case :ets.lookup(table, id) do
            [{_, r}] ->
              :ets.insert(table, {id, Map.merge(r, stringify(patch))})
              n + 1

            [] ->
              n
          end

        _ ->
          n
      end
    end)
  rescue
    e ->
      Logger.error("[auditor] report replay failed (starting empty): #{Exception.message(e)}")
      0
  end

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, payload)
    :ok
  rescue
    e ->
      Logger.warning("[auditor] report emit #{type} failed: #{Exception.message(e)}")
      :ok
  end
end
