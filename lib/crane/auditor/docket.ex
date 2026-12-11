# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Docket do
  @moduledoc """
  Holds the auditor's docket of items awaiting review. Notes sent to the docket are classified
  by kind, such as overrides, privilege use, authority bypass, or plan review.
  Operator-originated and external records are ignored. Each queued item is stored in a named
  ETS table, emitted to the docket event stream, and rehydrated from that stream on startup.
  Items flagged as emergency trigger an automatic docket review request. Resolving an item
  sets its status to ratified, corrected, escalated, or dismissed.
  - note/2 casts a payload into the docket as a new pending item.
  - pending/1 and all/1 read items from the table, sorted by timestamp.
  - resolve/5 moves pending items to a final status with a session and note.
  - status/1 reports total, pending, and emergency-pending counts.
  - Emergency classification and auto-review are configured through the :crane application
    keys auditor_emergency_actions and auditor_auto_review.
  """

  use GenServer
  require Logger

  @table :crane_auditor_docket
  @stream "auditor:docket"
  @replay_limit 2_000
  @default_emergency_actions [
    "cascade:intervene",
    "global_soul:amend",
    "privilege:derogate",
    "code_change:ratify_by_ladder"
  ]

  @type status :: :pending | :ratified | :corrected | :escalated | :dismissed

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec note(GenServer.server(), map()) :: :ok
  def note(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:note, payload, DateTime.utc_now()})
    :ok
  end

  @spec pending(keyword()) :: [map()]
  def pending(opts \\ []) do
    all(opts) |> Enum.filter(&(&1.status == :pending))
  end

  @spec all(keyword()) :: [map()]
  def all(opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    :ets.tab2list(table)
    |> Enum.map(fn {_id, item} -> item end)
    |> Enum.sort_by(& &1.at)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("docket.all", e)
      []
  end

  def get(id, opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    case :ets.lookup(table, id) do
      [{_, item}] -> item
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec resolve(GenServer.server(), [String.t()], status(), String.t(), String.t() | nil) :: :ok
  def resolve(server \\ __MODULE__, ids, status, session_id, note)
      when is_list(ids) and status in [:ratified, :corrected, :escalated, :dismissed] do
    GenServer.call(server, {:resolve, ids, status, session_id, note})
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  def stream, do: @stream

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    state = %{
      table: table,
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      request_fn: Keyword.get(opts, :request_fn, &Crane.Auditor.request/2),
      auto_review: Keyword.get(opts, :auto_review, nil)
    }

    replayed = replay(Keyword.get(opts, :replay), table)

    if replayed > 0,
      do: Logger.info("[auditor] docket rehydrated #{replayed} event(s) from #{@stream}")

    {:ok, state}
  end

  @impl true
  def handle_cast({:note, payload, at}, state) do
    case classify(payload) do
      nil ->
        {:noreply, state}

      {_kind, principal, _action} when principal == "operator" ->
        {:noreply, state}

      {kind, principal, action} ->
        if Crane.Mandate.AuthorityClass.external_record?(payload) do
          {:noreply, state}
        else
          queue(state, kind, principal, action, payload, at)
        end
    end
  end

  defp queue(state, kind, principal, action, payload, at) do
    item = %{
      id: "dk-" <> (:crypto.strong_rand_bytes(5) |> Base.encode16(case: :lower)),
      kind: kind,
      principal: principal,
      action: action,
      instance: safe(payload[:instance] || payload["instance"]),
      at: DateTime.to_iso8601(at),
      payload: safe_payload(payload),
      emergency: emergency?(kind, action, payload),
      status: :pending,
      session: nil,
      resolution: nil
    }

    :ets.insert(state.table, {item.id, item})
    emit(state, "docket_item", item)

    if item.emergency do
      Logger.warning(
        "[auditor] EMERGENCY-class docket item #{item.id}: #{principal} #{action} — opening an immediate review"
      )

      maybe_auto_review(state, item)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:resolve, ids, status, session_id, note}, _from, state) do
    at = DateTime.to_iso8601(DateTime.utc_now())

    Enum.each(ids, fn id ->
      case :ets.lookup(state.table, id) do
        [{_, %{status: :pending} = item}] ->
          resolved = %{
            item
            | status: status,
              session: session_id,
              resolution: %{note: note, at: at}
          }

          :ets.insert(state.table, {id, resolved})

          emit(state, "docket_item_resolved", %{
            id: id,
            status: status,
            session: session_id,
            note: note
          })

        _ ->
          :ok
      end
    end)

    {:reply, :ok, state}
  end

  def handle_call(:status, _from, state) do
    items = all(table: state.table)

    {:reply,
     %{
       total: length(items),
       pending: Enum.count(items, &(&1.status == :pending)),
       emergency_pending: Enum.count(items, &(&1.status == :pending and &1.emergency)),
       by_status: items |> Enum.frequencies_by(& &1.status)
     }, state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(state.table)
    {:reply, :ok, state}
  end

  @doc false
  def classify(payload) when is_map(payload) do
    p = Map.new(payload, fn {k, v} -> {to_string(k), v} end)

    cond do
      p["vote_collapse"] == true ->
        {:vote_collapse, to_string(p["principal"] || "unknown"),
         to_string(p["action"] || "vote:collapse")}

      p["self_change"] == true ->
        {:self_change, to_string(p["by"] || p["principal"] || "unknown"),
         to_string(p["action"] || "self_change")}

      p["orchestrator_escalation"] == true ->
        {:orchestrator_escalation, to_string(p["principal"] || "orchestrator:engine"),
         to_string(p["action"] || "escalate_human")}

      p["plan_review"] == true ->
        {:plan_review, to_string(p["principal"] || "orchestrator:engine"),
         to_string(p["action"] || "plan_review")}

      Map.has_key?(p, "forced_outcome") ->
        {:override, to_string(p["authority"] || "unknown"), "pipeline:override"}

      p["override_rereview"] == true ->
        {:override_rereview, to_string(p["by"] || "unknown"), "petition:withdraw"}

      Map.has_key?(p, "holder") and Map.has_key?(p, "audit") ->
        {:privilege_use, to_string(p["holder"]), to_string(p["action"] || "unknown")}

      Map.has_key?(p, "authority") and Map.has_key?(p, "action") ->
        {:authority_bypass, to_string(p["principal"] || p["authority"]), to_string(p["action"])}

      Map.has_key?(p, "principal") and Map.has_key?(p, "action") ->
        {:authority_bypass, to_string(p["principal"]), to_string(p["action"])}

      true ->
        nil
    end
  end

  defp emergency?(:override, _action, payload) do
    (payload[:democratic_reversal] || payload["democratic_reversal"]) == true
  end

  defp emergency?(:privilege_use, action, payload) do
    not is_nil(payload[:repeat_of] || payload["repeat_of"]) or action in emergency_actions()
  end

  defp emergency?(_kind, action, _payload), do: action in emergency_actions()

  def emergency_actions do
    Application.get_env(:crane, :auditor_emergency_actions, @default_emergency_actions)
  end

  defp maybe_auto_review(state, item) do
    enabled =
      case state.auto_review do
        nil -> Application.get_env(:crane, :auditor_auto_review, true)
        v -> v
      end

    if enabled do
      request_fn = state.request_fn
      pending_ids = pending(table: state.table) |> Enum.map(& &1.id)

      Task.Supervisor.start_child(Crane.Auditor.TaskSupervisor, fn ->
        request_fn.(:global,
          kind: :docket_review,
          trigger: %{source: :docket, ref: item.id, by: "auditor:docket"},
          items: pending_ids
        )
      end)
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp replay(nil, _table), do: 0

  defp replay(reader, table) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.reduce(0, fn e, n ->
      type = Map.get(e, :type) || Map.get(e, "type")
      payload = Map.get(e, :payload) || Map.get(e, "payload") || %{}
      apply_replay(table, type, stringify(payload), n)
    end)
  rescue
    e ->
      Logger.error("[auditor] docket replay failed (starting empty): #{Exception.message(e)}")
      0
  end

  defp apply_replay(table, "docket_item", %{"id" => id} = p, n) when is_binary(id) do
    item = %{
      id: p["id"],
      kind: safe_atom(p["kind"], :unknown),
      principal: p["principal"],
      action: p["action"],
      instance: p["instance"],
      at: p["at"],
      payload: p["payload"] || %{},
      emergency: p["emergency"] == true,
      status: safe_atom(p["status"], :pending),
      session: p["session"],
      resolution: p["resolution"]
    }

    :ets.insert(table, {item.id, item})
    n + 1
  end

  defp apply_replay(table, "docket_item_resolved", %{"id" => id} = p, n) when is_binary(id) do
    case :ets.lookup(table, p["id"]) do
      [{id, item}] ->
        :ets.insert(
          table,
          {id,
           %{
             item
             | status: safe_atom(p["status"], :ratified),
               session: p["session"],
               resolution: %{note: p["note"], at: nil}
           }}
        )

        n + 1

      [] ->
        n
    end
  end

  defp apply_replay(_table, _type, _p, n), do: n

  @known_kinds [
    :override,
    :override_rereview,
    :privilege_use,
    :authority_bypass,
    :orchestrator_escalation,
    :plan_review,
    :vote_collapse,
    :self_change
  ]
  @known_statuses [:pending, :ratified, :corrected, :escalated, :dismissed]

  defp safe_atom(v, _default) when v in @known_kinds or v in @known_statuses, do: v

  defp safe_atom(v, default) when is_binary(v) do
    Enum.find(@known_kinds ++ @known_statuses, default, &(to_string(&1) == v))
  end

  defp safe_atom(_, default), do: default

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  defp safe_payload(payload) do
    payload
    |> Enum.take(24)
    |> Map.new(fn {k, v} -> {to_string(k), safe(v)} end)
  end

  defp safe(v) when is_binary(v) and byte_size(v) > 400, do: binary_part(v, 0, 400) <> "…"
  defp safe(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp safe(v) when is_atom(v), do: to_string(v)

  defp safe(v) when is_map(v),
    do: v |> Enum.take(24) |> Map.new(fn {k, x} -> {to_string(k), safe(x)} end)

  defp safe(v) when is_list(v), do: v |> Enum.take(24) |> Enum.map(&safe/1)
  defp safe(v), do: inspect(v)

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[auditor] docket emit #{type} failed: #{Exception.message(e)}")
      :ok
  end
end
