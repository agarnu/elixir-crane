# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.AddressBoard do
  @moduledoc """
  Shared work board that holds work items, their status, and which actor they are addressed to
  or claimed by. Reads are served directly from an ETS table, while writes are serialized
  through this GenServer. Items move through a set of statuses and terminal states, and
  expired items are hidden from lookups and listings. Claims are tracked with heartbeats so
  that claim age and liveness can be measured. The module also reports queue depth and claim
  health through the introspection health interface.
  - create/1 adds a new item and returns :duplicate_id on an id collision
  - claim/2 and heartbeat/2 manage an actor's claim on an item
  - address/3 and decline/3 route an item to an addressee, who may refuse it
  - record_decision/3 closes an item with a terminal status
  - claim_liveness/2 reports claim and heartbeat ages in seconds
  """

  use GenServer

  use Crane.Introspectable,
    name: "address_board",
    summary: "shared work board liveness: queue depth and claim health",
    via: :health

  require Logger

  @table :crane_blackboard
  @terminal_statuses ~w(completed resolved archived superseded cancelled dropped abandoned)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec all() :: [map()]
  def all do
    :ets.tab2list(@table)
    |> Enum.map(fn {_id, item} -> item end)
    |> Enum.reject(&expired?/1)
  end

  def all_pending do
    :ets.tab2list(@table)
    |> Enum.map(fn {_id, item} -> item end)
    |> Enum.reject(&(&1["status"] == "done"))
    |> Enum.reject(&expired?/1)
    |> Enum.sort_by(&Map.get(&1, "priority", "normal"), &priority_order/2)
  end

  @spec for_addressee(String.t()) :: [map()]
  def for_addressee(addressee) when is_binary(addressee) do
    Enum.filter(all_pending(), &(Map.get(&1, "addressee") == addressee))
  end

  def get(id) do
    case :ets.lookup(@table, id) do
      [{^id, item}] -> if expired?(item), do: nil, else: item
      [] -> nil
    end
  end

  def update_status(id, status) when status in ["pending", "in_progress", "blocked", "done"] do
    GenServer.call(__MODULE__, {:update, id, %{"status" => status, "updated" => date_today()}})
  end

  def update_next_step(id, next_step) do
    GenServer.call(
      __MODULE__,
      {:update, id, %{"next_step" => next_step, "updated" => date_today()}}
    )
  end

  @spec annotate(String.t(), String.t(), term()) :: :ok | {:error, :not_found}
  def annotate(id, field, value) when is_binary(id) and is_binary(field) do
    GenServer.call(__MODULE__, {:update, id, %{field => value}})
  end

  @spec record_decision(String.t(), String.t(), map()) ::
          :ok | {:error, :not_found | :not_terminal}
  def record_decision(id, status, fields \\ %{})
      when is_binary(id) and is_binary(status) and is_map(fields) do
    if terminal_status?(status) do
      patch =
        fields
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
        |> Map.merge(%{
          "status" => status,
          "updated" => date_today(),
          "decided_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

      GenServer.call(__MODULE__, {:update, id, patch})
    else
      {:error, :not_terminal}
    end
  end

  @spec reopen_provisional(String.t(), String.t()) ::
          :ok | {:error, :not_found | :not_provisional}
  def reopen_provisional(id, note) when is_binary(id) and is_binary(note) do
    case get(id) do
      nil ->
        {:error, :not_found}

      %{"provisional" => true, "status" => status} = item ->
        if terminal_status?(status) do
          prior =
            Map.take(item, [
              "status",
              "resolution",
              "decided_by",
              "decided_at",
              "provisional_window"
            ])

          entry =
            Map.merge(prior, %{"at" => DateTime.to_iso8601(DateTime.utc_now()), "note" => note})

          GenServer.call(
            __MODULE__,
            {:update, id,
             %{
               "status" => "pending",
               "provisional" => nil,
               "resolution" => nil,
               "decided_at" => nil,
               "reopened" => (item["reopened"] || []) ++ [entry],
               "updated" => date_today()
             }}
          )
        else
          {:error, :not_provisional}
        end

      _ ->
        {:error, :not_provisional}
    end
  end

  def archive(id) do
    GenServer.call(__MODULE__, {:archive, id})
  end

  def claim(id, claimant) do
    GenServer.call(__MODULE__, {:claim, id, claimant})
  end

  @spec heartbeat(String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :terminal | {:not_claimant, String.t() | nil}}
  def heartbeat(id, actor) when is_binary(id) and is_binary(actor) do
    GenServer.call(__MODULE__, {:heartbeat, id, actor})
  end

  @spec claim_liveness(map(), DateTime.t()) :: map() | nil
  def claim_liveness(item, now \\ DateTime.utc_now())

  def claim_liveness(%{"claimed_by" => claimant} = item, now) when is_binary(claimant) do
    claimed_at = item["claimed_at"]
    heartbeat_at = item["heartbeat_at"] || claimed_at

    %{
      claimed_at: claimed_at,
      claim_age_s: age_s(claimed_at, now),
      heartbeat_at: heartbeat_at,
      heartbeat_age_s: age_s(heartbeat_at, now)
    }
  end

  def claim_liveness(_item, _now), do: nil

  defp age_s(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> max(DateTime.diff(now, t, :second), 0)
      _ -> nil
    end
  end

  defp age_s(_, _), do: nil

  @spec pick_up(String.t(), String.t(), String.t() | nil) ::
          {:ok, [map()]} | {:error, :not_found | :terminal}
  def pick_up(id, actor, note \\ nil) when is_binary(id) and is_binary(actor) do
    GenServer.call(__MODULE__, {:pick_up, id, actor, note})
  end

  @spec drop_pickup(String.t(), String.t()) ::
          {:ok, [map()]} | {:error, :not_found | :not_picked_up}
  def drop_pickup(id, actor) when is_binary(id) and is_binary(actor) do
    GenServer.call(__MODULE__, {:drop_pickup, id, actor})
  end

  @spec address(String.t(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :terminal
             | {:already_addressed, String.t()}
             | {:already_claimed, String.t()}}
  def address(id, addressee, record \\ %{})
      when is_binary(id) and is_binary(addressee) and is_map(record) do
    GenServer.call(__MODULE__, {:address, id, addressee, record})
  end

  @spec decline(String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :terminal | :not_addressee}
  def decline(id, actor, reason \\ nil) when is_binary(id) and is_binary(actor) do
    GenServer.call(__MODULE__, {:decline, id, actor, reason})
  end

  @spec release(String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :terminal | {:not_claimant, String.t() | nil}}
  def release(id, actor, reason \\ nil) when is_binary(id) and is_binary(actor) do
    GenServer.call(__MODULE__, {:release, id, actor, reason})
  end

  @spec pickups(String.t()) :: [map()]
  def pickups(id) do
    case get(id) do
      nil -> []
      item -> pickup_list(item)
    end
  end

  @spec terminal_status?(String.t() | nil) :: boolean()
  def terminal_status?(status) do
    s = status |> to_string() |> String.downcase()
    String.starts_with?(s, "done") or s in @terminal_statuses
  end

  @spec create(map()) :: {:ok, map()} | {:error, :duplicate_id}
  def create(attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:create, attrs})
  end

  @spec health() :: %{
          path: String.t(),
          in_memory: non_neg_integer(),
          persist_error: String.t() | nil,
          durable?: boolean()
        }
  def health, do: GenServer.call(__MODULE__, :health)

  @spec degraded_reasons() :: [String.t()]
  def degraded_reasons do
    case health() do
      %{durable?: false} = h ->
        [
          "board_memory_only (#{h.in_memory} items, writes to #{h.path} failing: " <>
            "#{h.persist_error}; lost at restart)"
        ]

      _ ->
        []
    end
  rescue
    e -> ["board_health_unavailable (#{inspect(e.__struct__)})"]
  catch
    :exit, _ -> ["board_health_unavailable (exit)"]
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    path = Application.get_env(:crane, :blackboard_path, "/data/blackboard.json")
    loaded = load_from_file(path)

    state =
      loaded
      |> Map.put(:persist_error, nil)
      |> Map.put(:synced, loaded.items)
      |> Map.put(:file_sig, file_sig(path))
      |> Map.put(:external_edits, 0)
      |> Map.put(:last_external_sync, nil)

    Logger.info("[board] loaded #{map_size(state.items)} items from #{path}")
    schedule_sync()
    {:ok, state}
  end

  @impl true
  def handle_info(:sync_tick, state) do
    schedule_sync()
    {:noreply, sync_external(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:health, _from, state) do
    {:reply,
     %{
       path: state.path,
       in_memory: map_size(state.items),
       persist_error: state.persist_error,
       durable?: is_nil(state.persist_error),
       external_edits: Map.get(state, :external_edits, 0),
       last_external_sync: Map.get(state, :last_external_sync)
     }, state}
  end

  def handle_call(:sync_external, _from, state) do
    state = sync_external(state)
    {:reply, Map.get(state, :external_edits, 0), state}
  end

  def handle_call({:inject, id, item}, _from, state) do
    :ets.insert(@table, {id, item})
    new_items = Map.put(state.items, id, item)
    new_state = %{state | items: new_items}
    new_state = persist(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:create, attrs}, _from, state) do
    id = Map.get(attrs, "id") || fresh_id(state.items)

    if Map.has_key?(state.items, id) do
      {:reply, {:error, :duplicate_id}, state}
    else
      today = date_today()

      item =
        attrs
        |> Map.put("id", id)
        |> Map.put_new("status", "pending")
        |> Map.put_new("priority", "normal")
        |> Map.put_new("created", today)
        |> Map.put_new("updated", today)

      :ets.insert(@table, {id, item})
      new_items = Map.put(state.items, id, item)
      new_state = %{state | items: new_items}
      new_state = persist(new_state)
      Crane.Governance.Wake.on_item_addressed(item)
      trace_item_addressed(item)
      {:reply, {:ok, item}, new_state}
    end
  end

  def handle_call({:claim, id, claimant}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, %{"status" => "pending"} = item} ->
        now = now_iso()

        updated =
          Map.merge(item, %{
            "status" => "in_progress",
            "claimed_by" => to_string(claimant),
            "claimed_at" => now,
            "heartbeat_at" => now,
            "updated" => date_today()
          })

        new_items = Map.put(state.items, id, updated)
        :ets.insert(@table, {id, updated})
        new_state = %{state | items: new_items}
        new_state = persist(new_state)
        trace_item_closed(id, "claimed", to_string(claimant))
        {:reply, :ok, new_state}

      {:ok, _} ->
        {:reply, {:error, :not_pending}, state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:heartbeat, id, actor}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        claimant = Map.get(item, "claimed_by")

        cond do
          terminal_status?(item["status"]) ->
            {:reply, {:error, :terminal}, state}

          claimant != actor ->
            {:reply, {:error, {:not_claimant, claimant}}, state}

          true ->
            updated = Map.put(item, "heartbeat_at", now_iso())
            {:reply, {:ok, updated}, put_item(state, id, updated)}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:pick_up, id, actor, note}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        if terminal_status?(item["status"]) do
          {:reply, {:error, :terminal}, state}
        else
          existing = pickup_list(item)
          now = now_iso()

          updated_pickups =
            if Enum.any?(existing, &(&1["actor"] == actor)) do
              Enum.map(existing, fn
                %{"actor" => ^actor} = p -> Map.merge(p, %{"note" => note, "updated" => now})
                p -> p
              end)
            else
              existing ++ [%{"actor" => actor, "since" => now, "note" => note, "updated" => now}]
            end

          new_state = put_item(state, id, Map.put(item, "pickups", updated_pickups))
          trace_item_closed(id, "picked_up", actor)
          {:reply, {:ok, updated_pickups}, new_state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:drop_pickup, id, actor}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        existing = pickup_list(item)

        if Enum.any?(existing, &(&1["actor"] == actor)) do
          remaining = Enum.reject(existing, &(&1["actor"] == actor))
          new_state = put_item(state, id, Map.put(item, "pickups", remaining))
          {:reply, {:ok, remaining}, new_state}
        else
          {:reply, {:error, :not_picked_up}, state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:address, id, addressee, record}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        current = Map.get(item, "addressee")
        claimant = Map.get(item, "claimed_by")

        cond do
          terminal_status?(item["status"]) ->
            {:reply, {:error, :terminal}, state}

          is_binary(current) and current != addressee ->
            {:reply, {:error, {:already_addressed, current}}, state}

          is_binary(claimant) and claimant != addressee ->
            {:reply, {:error, {:already_claimed, claimant}}, state}

          true ->
            record = Map.put(record, "at", now_iso())

            updated =
              item
              |> Map.put("addressee", addressee)
              |> Map.put("assignment", record)
              |> Map.put("updated", date_today())

            Crane.Governance.Wake.on_item_addressed(updated)
            trace_item_addressed(updated)
            {:reply, {:ok, updated}, put_item(state, id, updated)}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:decline, id, actor, reason}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        cond do
          Map.get(item, "addressee") != actor ->
            {:reply, {:error, :not_addressee}, state}

          terminal_status?(item["status"]) ->
            {:reply, {:error, :terminal}, state}

          true ->
            entry = %{
              "actor" => actor,
              "reason" => reason,
              "declined" => Map.get(item, "assignment"),
              "at" => now_iso()
            }

            updated =
              item
              |> Map.put("addressee", nil)
              |> Map.put("assignment", nil)
              |> Map.put("declines", decline_list(item) ++ [entry])
              |> Map.put("updated", date_today())

            Crane.Trace.attempted("item", id, actor, "declined")
            {:reply, {:ok, updated}, put_item(state, id, updated)}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:release, id, actor, reason}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        claimant = Map.get(item, "claimed_by")

        cond do
          terminal_status?(item["status"]) ->
            {:reply, {:error, :terminal}, state}

          claimant != actor ->
            {:reply, {:error, {:not_claimant, claimant}}, state}

          true ->
            entry = %{"actor" => actor, "reason" => reason, "at" => now_iso()}

            updated =
              item
              |> Map.put("status", "pending")
              |> Map.put("claimed_by", nil)
              |> Map.drop(["claimed_at", "heartbeat_at"])
              |> Map.put("releases", release_list(item) ++ [entry])
              |> Map.put("updated", date_today())

            {:reply, {:ok, updated}, put_item(state, id, updated)}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:update, id, patch}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        updated_item = Map.merge(item, patch)
        new_items = Map.put(state.items, id, updated_item)
        :ets.insert(@table, {id, updated_item})
        new_state = %{state | items: new_items}
        new_state = persist(new_state)

        if terminal_status?(updated_item["status"]),
          do: trace_item_closed(id, to_string(updated_item["status"]), "board_update")

        {:reply, :ok, new_state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:archive, id}, _from, state) do
    case Map.fetch(state.items, id) do
      {:ok, item} ->
        new_items = Map.delete(state.items, id)
        archived = [Map.put(item, "status", "done") | state.archived]
        :ets.delete(@table, id)
        new_state = %{state | items: new_items, archived: archived}
        new_state = persist(new_state)
        trace_item_closed(id, "archived", "board_archive")
        {:reply, :ok, new_state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @doc false
  def fresh_id(
        items,
        next_fn \\ fn -> "task-#{System.unique_integer([:positive, :monotonic])}" end,
        tries \\ 10_000
      ) do
    id = next_fn.()

    cond do
      not Map.has_key?(items, id) ->
        id

      tries <= 0 ->
        "task-#{System.system_time(:nanosecond)}-#{:erlang.unique_integer([:positive])}"

      true ->
        fresh_id(items, next_fn, tries - 1)
    end
  end

  @doc false
  def item_trace_attrs(%{"id" => id, "addressee" => addressee} = item) do
    %{
      key: id,
      text: item["title"] || item["task"],
      candidates: [addressee],
      written_by: item["created_by"] || item["from"] || item["source"],
      job_id: item["job_id"],
      origin: item["origin"],
      probe:
        not Crane.Context.Provenance.counts?(
          Crane.Context.Provenance.text_scope(item["title"] || item["task"]),
          :demand
        ),
      source: %{stream: "board", type: "item_addressed", source_id: item["source_id"]}
    }
  end

  defp trace_item_addressed(%{"id" => id, "addressee" => addressee} = item)
       when is_binary(id) and is_binary(addressee) do
    if not terminal_status?(item["status"]) and
         Crane.ExpertiseDirectoryServer.get_soul(addressee) != nil do
      Crane.Trace.open("item", item_trace_attrs(item))
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("address_board.trace_item_addressed", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("address_board.trace_item_addressed", {:exit, reason})
      :ok
  end

  defp trace_item_addressed(_item), do: :ok

  defp trace_item_closed(id, how, by) when is_binary(id) do
    Crane.Trace.close_by("item", id, %{by: by, how: how})
    :ok
  end

  defp trace_item_closed(_, _, _), do: :ok

  defp load_from_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw) do
      {stray, meta} = split_stray_items(parsed)

      array_items =
        (parsed["items"] || [])
        |> Enum.map(fn item -> {item["id"], item} end)
        |> Enum.into(%{})

      items = Map.merge(stray, array_items)
      {shadowed, adopted} = Map.split(stray, Map.keys(array_items))

      if adopted != %{} do
        Logger.warning(
          "[board] adopted #{map_size(adopted)} work item(s) found as top-level JSON keys " <>
            "instead of entries in \"items\": #{Enum.join(Map.keys(adopted), ", ")} — " <>
            "now on the board, and written back into \"items\" on the next persist"
        )
      end

      if shadowed != %{} do
        Logger.warning(
          "[board] ignoring #{map_size(shadowed)} top-level JSON key(s) duplicating an id " <>
            "already in \"items\": #{Enum.join(Map.keys(shadowed), ", ")} — the array copy " <>
            "wins and the top-level copy is dropped at the next persist"
        )
      end

      Enum.each(items, fn {id, item} -> :ets.insert(@table, {id, item}) end)

      %{path: path, items: items, archived: parsed["archived_items"] || [], meta: meta}
    else
      {:error, :enoent} ->
        Logger.warning("[board] blackboard.json not found at #{path} — starting empty")
        %{path: path, items: %{}, archived: [], meta: %{"version" => "1"}}

      {:error, reason} ->
        Logger.error("[board] failed to parse blackboard.json: #{inspect(reason)}")
        %{path: path, items: %{}, archived: [], meta: %{"version" => "1"}}
    end
  end

  defp persist(state) do
    %{path: path, items: items, archived: archived, meta: meta} = state = sync_external(state)

    updated =
      Map.merge(meta, %{
        "updated_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "items" => Map.values(items),
        "archived_items" => archived
      })

    case Jason.encode(updated, pretty: true) do
      {:ok, json} ->
        payload = json <> "\n"

        case write_durable(path, payload) do
          nil ->
            %{state | persist_error: nil}
            |> Map.merge(%{synced: items, file_sig: :erlang.md5(payload)})

          err ->
            %{state | persist_error: err}
        end

      {:error, reason} ->
        Logger.error("[board] JSON encode failed: #{inspect(reason)}")
        %{state | persist_error: "JSON encode failed: #{inspect(reason)}"}
    end
  end

  @doc false
  def sync_now, do: GenServer.call(__MODULE__, :sync_external)

  defp schedule_sync do
    case Application.get_env(:crane, :board_sync_interval_ms, 15_000) do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :sync_tick, ms)
      _ -> :ok
    end
  end

  defp file_sig(path) do
    case File.read(path) do
      {:ok, raw} -> :erlang.md5(raw)
      _ -> nil
    end
  end

  defp sync_external(%{path: path} = state) do
    with {:ok, raw} <- File.read(path),
         sig when sig != state.file_sig <- :erlang.md5(raw),
         {:ok, parsed} <- Jason.decode(raw),
         true <- is_list(parsed["items"]) do
      {stray, meta} = split_stray_items(parsed)
      file_items = Map.merge(stray, Map.new(parsed["items"], &{&1["id"], &1}))
      merge_external(state, file_items, parsed["archived_items"] || [], meta, sig)
    else
      _ -> state
    end
  rescue
    e ->
      Logger.warning("[board] external sync skipped: #{Exception.message(e)}")
      state
  end

  defp merge_external(state, file_items, file_archived, meta, sig) do
    synced = state.synced
    ids = Enum.uniq(Map.keys(file_items) ++ Map.keys(synced) ++ Map.keys(state.items))

    {items, adopted} =
      Enum.reduce(ids, {state.items, []}, fn id, {acc, adopted} ->
        base = Map.get(synced, id)
        theirs = Map.get(file_items, id)
        mine = Map.get(state.items, id)

        cond do
          theirs == base ->
            {acc, adopted}

          mine == base ->
            {put_or_drop(acc, id, theirs), [{id, change_kind(base, theirs)} | adopted]}

          mine == theirs ->
            {acc, adopted}

          true ->
            {put_or_drop(acc, id, merge_fields(base || %{}, mine, theirs)),
             [{id, :merged} | adopted]}
        end
      end)

    Enum.each(adopted, fn {id, _} ->
      case Map.get(items, id) do
        nil ->
          :ets.delete(@table, id)
          trace_item_closed(id, "removed", "board_external")

        item ->
          :ets.insert(@table, {id, item})

          if terminal_status?(item["status"]),
            do: trace_item_closed(id, to_string(item["status"]), "board_external")
      end
    end)

    archived_ids = MapSet.new(file_archived, &Map.get(&1, "id"))

    archived =
      file_archived ++
        Enum.reject(state.archived, &MapSet.member?(archived_ids, Map.get(&1, "id")))

    state =
      %{state | items: items, archived: archived, meta: meta}
      |> Map.merge(%{synced: file_items, file_sig: sig})

    if adopted == [] do
      state
    else
      counts = Enum.frequencies_by(adopted, fn {_, kind} -> kind end)

      Logger.info(
        "[board] adopted #{length(adopted)} external edit(s) from #{state.path}: #{inspect(counts)}"
      )

      try do
        Crane.EventLog.append("board:sync", "board_external_sync", %{
          "ids" => adopted |> Enum.map(&elem(&1, 0)) |> Enum.take(50),
          "counts" => Map.new(counts, fn {k, v} -> {to_string(k), v} end)
        })
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end

      state
      |> Map.put(:external_edits, Map.get(state, :external_edits, 0) + length(adopted))
      |> Map.put(:last_external_sync, now_iso())
    end
  end

  defp put_or_drop(items, id, nil), do: Map.delete(items, id)
  defp put_or_drop(items, id, item), do: Map.put(items, id, item)

  defp change_kind(nil, _theirs), do: :added
  defp change_kind(_base, nil), do: :removed
  defp change_kind(_base, _theirs), do: :updated
  defp merge_fields(_base, mine, nil), do: mine
  defp merge_fields(_base, nil, theirs), do: theirs

  defp merge_fields(base, mine, theirs) do
    Enum.reduce(mine, theirs, fn {k, v}, acc ->
      if Map.get(base, k) == v, do: acc, else: Map.put(acc, k, v)
    end)
  end

  defp write_durable(path, payload) do
    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"

    try do
      File.write!(tmp_path, payload)
      File.rename!(tmp_path, path)
      nil
    rescue
      e ->
        File.rm(tmp_path)
        write_in_place(path, payload, e)
    end
  end

  defp write_in_place(path, payload, rename_error) do
    case File.write(path, payload) do
      :ok ->
        Logger.debug(
          "[board] persisted in place (rename unavailable: #{Exception.message(rename_error)})"
        )

        nil

      {:error, reason} ->
        msg =
          "rename: #{Exception.message(rename_error)}; " <>
            "in-place write: #{:file.format_error(reason)} (#{inspect(reason)})"

        Logger.error("[board] persist failed, board is MEMORY-ONLY — #{msg}")
        msg
    end
  end

  @schema_top_level ~w(version updated_at updated items archived_items design)

  defp split_stray_items(parsed) do
    {stray, meta} =
      Enum.split_with(parsed, fn {key, value} ->
        key not in @schema_top_level and is_map(value) and is_map_key(value, "status")
      end)

    stray = Map.new(stray, fn {id, item} -> {id, Map.put_new(item, "id", id)} end)

    {stray, Map.new(meta)}
  end

  defp priority_order("high", _), do: true
  defp priority_order(_, "high"), do: false
  defp priority_order("normal", _), do: true
  defp priority_order(_, "normal"), do: false
  defp priority_order(_, _), do: true

  defp date_today, do: Date.to_iso8601(Date.utc_today())

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp put_item(state, id, item) do
    :ets.insert(@table, {id, item})
    persist(%{state | items: Map.put(state.items, id, item)})
  end

  defp pickup_list(item) do
    case Map.get(item, "pickups") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp release_list(item) do
    case Map.get(item, "releases") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp decline_list(item) do
    case Map.get(item, "declines") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp expired?(%{"expires_at" => expires_at}) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, dt, _offset} ->
        DateTime.compare(dt, DateTime.utc_now()) == :lt

      {:error, _} ->
        case Date.from_iso8601(expires_at) do
          {:ok, d} -> Date.compare(d, Date.utc_today()) == :lt
          _ -> false
        end
    end
  end

  defp expired?(_item), do: false
end
