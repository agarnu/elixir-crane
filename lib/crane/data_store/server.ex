# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.Server do
  @moduledoc """
  Runs one data store as a GenServer registered under its store id. It owns that store's
  database schema and its catalog of tables. Schema changes and row writes are serialized
  through the process, each inside a transaction with a statement timeout, and reads run in
  read-only transactions. Requests are checked against table definitions and the store's
  quotas on tables, rows, and bytes. Successful changes are recorded to the event log with the
  acting party, and the store's soul document is rewritten after changes, after a short delay.
  A store whose schema is missing or whose catalog cannot be loaded does not start.
  - create_table/3, alter_table/4, drop_table/3: schema changes, each followed by a catalog
    reload
  - insert/4, update/5, delete/4: row writes; update and delete require a where list
  - describe/1: tables, row counts, quotas, and byte usage
  - run_query/2 and count/2: read-only access
  - quotas/0: the per-store limits
  """
  use GenServer
  require Logger

  alias Crane.DataStore.{Spec, SQL, Soul}

  @registry Crane.DataStore.Registry
  @statement_timeout_ms 5_000
  @quotas %{max_tables: 16, max_rows_per_table: 200_000, max_bytes: 256 * 1024 * 1024}

  defstruct [
    :id,
    :schema,
    :catalog,
    :description,
    :capabilities,
    :created_by,
    :created_at,
    quotas: @quotas,
    soul_refresh: nil
  ]

  @soul_refresh_ms 1_500

  def child_spec(id) do
    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [id]},
      restart: :transient,
      type: :worker
    }
  end

  def start_link(id), do: GenServer.start_link(__MODULE__, id, name: via(id))

  def via(id), do: {:via, Registry, {@registry, id}}

  def whereis(id) do
    case Registry.lookup(@registry, id) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  def quotas, do: @quotas

  @impl true
  def init(id) do
    schema = Spec.schema_name(id)

    with {:ok, true} <- schema_exists?(schema),
         {:ok, catalog} <- load_catalog(schema) do
      soul = Crane.ExpertiseDirectoryServer.get_soul(id) || %{}

      state = %__MODULE__{
        id: id,
        schema: schema,
        catalog: catalog,
        description: Map.get(soul, :description),
        capabilities: Map.get(soul, :capabilities, []),
        created_by: Map.get(soul, :created_by),
        created_at: Map.get(soul, :created_at)
      }

      {:ok, publish(state)}
    else
      {:ok, false} ->
        Logger.warning(
          "[data_store] #{id}: no Postgres schema #{schema} — phantom store, not started"
        )

        {:stop, {:catalog_unavailable, :no_schema}}

      {:error, reason} ->
        Logger.warning(
          "[data_store] #{id}: catalog load failed, store not started: #{inspect(reason) |> String.slice(0, 200)}"
        )

        {:stop, {:catalog_unavailable, reason}}
    end
  end

  defp publish(state) do
    Registry.update_value(@registry, state.id, fn _ ->
      %{schema: state.schema, catalog: state.catalog}
    end)

    state
  end

  defp schema_exists?(schema) do
    case read_only(fn ->
           Crane.DataRepo.query!(
             "SELECT 1 FROM information_schema.schemata WHERE schema_name = $1",
             [schema]
           ).num_rows
         end) do
      {:ok, n} -> {:ok, n > 0}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec ticket(String.t()) ::
          {:ok, %{schema: String.t(), catalog: map()}} | {:error, :no_such_store}
  def ticket(id) do
    case Registry.lookup(@registry, id) do
      [{_pid, %{schema: _, catalog: _} = t}] -> {:ok, t}
      _ -> {:error, :no_such_store}
    end
  end

  def run_query(%{schema: schema}, query) do
    {sql, params} = SQL.select(schema, query)

    read_only(fn ->
      %{rows: rows, columns: cols} = Crane.DataRepo.query!(sql, params)
      {rows, cols}
    end)
  end

  def count(%{schema: schema}, table) do
    read_only(fn ->
      %{rows: [[n]]} = Crane.DataRepo.query!(SQL.count_sql(schema, table))
      n
    end)
  end

  def describe(id), do: call(id, :describe)

  def create_table(id, spec, by), do: call(id, {:create_table, spec, by})
  def alter_table(id, table, spec, by), do: call(id, {:alter_table, table, spec, by})
  def drop_table(id, table, by), do: call(id, {:drop_table, table, by})
  def insert(id, table, rows, by), do: call(id, {:insert, table, rows, by})
  def update(id, table, set, where, by), do: call(id, {:update, table, set, where, by})
  def delete(id, table, where, by), do: call(id, {:delete, table, where, by})

  def refresh_soul(id), do: call(id, :refresh_soul)

  defp call(id, msg) do
    case whereis(id) do
      nil -> {:error, :no_such_store}
      pid -> GenServer.call(pid, msg, @statement_timeout_ms * 4)
    end
  catch
    :exit, {:timeout, _} ->
      {:error, :execution,
       "store #{id} is busy (a write is holding it past #{@statement_timeout_ms * 4} ms); retry"}

    :exit, reason ->
      {:error, :execution,
       "store #{id} is not answering: #{inspect(reason) |> String.slice(0, 120)}"}
  end

  @impl true
  def handle_call(:describe, _from, state) do
    usage = usage(state)

    {:reply,
     {:ok,
      %{
        store: state.id,
        schema: state.schema,
        tables: describe_tables(state, usage),
        quotas: state.quotas,
        bytes_used: usage.bytes,
        description: state.description,
        capabilities: state.capabilities
      }}, state}
  end

  def handle_call(:refresh_soul, _from, state) do
    {:reply, write_soul(state), state}
  end

  def handle_call({:create_table, raw, by}, _from, state) do
    with {:ok, spec} <- Spec.table(raw),
         :ok <- table_absent(state, spec.name),
         :ok <- under_table_quota(state),
         :ok <- ddl(state, SQL.create_table(state.schema, spec)),
         {:ok, state} <- reload(state) do
      audit(state, "table_created", by, %{table: spec.name, columns: length(spec.columns)})
      write_soul(state)

      {:reply,
       {:ok,
        %{
          table: spec.name,
          columns: column_names(state, spec.name),
          receipt: receipt(state, "create_table", spec.name)
        }}, state}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  def handle_call({:alter_table, table, raw, by}, _from, state) do
    with {:ok, table} <- Spec.identifier(table, "table"),
         {:ok, tab} <- table_present(state, table),
         {:ok, spec} <- Spec.alteration(raw, tab),
         :ok <- ddl(state, SQL.alter_table(state.schema, table, spec)),
         {:ok, state} <- reload(state) do
      audit(state, "table_altered", by, %{
        table: table,
        added: length(spec.add_columns),
        dropped: length(spec.drop_columns),
        indexed: length(spec.add_indexes)
      })

      write_soul(state)

      {:reply,
       {:ok,
        %{
          table: table,
          columns: column_names(state, table),
          receipt: receipt(state, "alter_table", table)
        }}, state}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  def handle_call({:drop_table, table, by}, _from, state) do
    with {:ok, table} <- Spec.identifier(table, "table"),
         {:ok, _} <- table_present(state, table),
         :ok <- ddl(state, [SQL.drop_table(state.schema, table)]),
         {:ok, state} <- reload(state) do
      audit(state, "table_dropped", by, %{table: table})
      write_soul(state)

      {:reply,
       {:ok, %{table: table, dropped: true, receipt: receipt(state, "drop_table", table)}}, state}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  def handle_call({:insert, table, rows, by}, _from, state) do
    with {:ok, table} <- Spec.identifier(table, "table"),
         {:ok, tab} <- table_present(state, table),
         {:ok, batch} <- Spec.rows(rows, tab),
         :ok <- under_row_quota(state, table, length(batch.values)),
         :ok <- under_byte_quota(state, estimate_bytes(batch)),
         {sql, params} = SQL.insert(state.schema, table, batch, tab.primary_key),
         {:ok, ids} <- write(fn -> Crane.DataRepo.query!(sql, params).rows |> Enum.map(&hd/1) end) do
      audit(state, "rows_inserted", by, %{table: table, rows: length(ids)})

      {:reply,
       {:ok,
        %{
          table: table,
          inserted: length(ids),
          ids: Enum.take(ids, 20),
          receipt: receipt(state, "insert", table, length(ids))
        }}, schedule_soul_refresh(state)}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  def handle_call({:update, table, set, where, by}, _from, state) do
    with {:ok, table} <- Spec.identifier(table, "table"),
         {:ok, tab} <- table_present(state, table),
         {:ok, sets} <- Spec.set_values(set, tab),
         {:ok, conds} <- Spec.where(where, %{table => tab}, table),
         :ok <- needs_where(conds, "update"),
         {sql, params} = SQL.update(state.schema, table, sets, conds),
         {:ok, n} <- write(fn -> Crane.DataRepo.query!(sql, params).num_rows end) do
      audit(state, "rows_updated", by, %{table: table, rows: n})

      {:reply, {:ok, %{table: table, updated: n, receipt: receipt(state, "update", table, n)}},
       schedule_soul_refresh(state)}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  def handle_call({:delete, table, where, by}, _from, state) do
    with {:ok, table} <- Spec.identifier(table, "table"),
         {:ok, tab} <- table_present(state, table),
         {:ok, conds} <- Spec.where(where, %{table => tab}, table),
         :ok <- needs_where(conds, "delete"),
         {sql, params} = SQL.delete(state.schema, table, conds),
         {:ok, n} <- write(fn -> Crane.DataRepo.query!(sql, params).num_rows end) do
      audit(state, "rows_deleted", by, %{table: table, rows: n})

      {:reply, {:ok, %{table: table, deleted: n, receipt: receipt(state, "delete", table, n)}},
       schedule_soul_refresh(state)}
    else
      {:error, _, _} = e -> {:reply, e, state}
      {:error, reason} -> {:reply, {:error, :execution, describe_error(reason)}, state}
    end
  end

  @impl true
  def handle_info(:refresh_soul, state) do
    write_soul(state)
    {:noreply, %{state | soul_refresh: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule_soul_refresh(%{soul_refresh: nil} = state) do
    %{state | soul_refresh: Process.send_after(self(), :refresh_soul, @soul_refresh_ms)}
  end

  defp schedule_soul_refresh(state), do: state

  defp table_absent(state, name) do
    if Map.has_key?(state.catalog, name),
      do:
        {:error, :schema,
         "table #{inspect(name)} already exists in store #{state.id}; alter_table or drop_table it"},
      else: :ok
  end

  defp table_present(state, name) do
    case Map.fetch(state.catalog, name) do
      {:ok, tab} ->
        {:ok, tab}

      :error ->
        {:error, :schema,
         "store #{state.id} has no table #{inspect(name)}; it has #{state.catalog |> Map.keys() |> Enum.sort() |> inspect()}"}
    end
  end

  defp under_table_quota(state) do
    if map_size(state.catalog) >= state.quotas.max_tables,
      do:
        {:error, :schema,
         "store #{state.id} is at its table quota (#{state.quotas.max_tables}); drop a table first"},
      else: :ok
  end

  defp under_row_quota(state, table, adding) do
    case count(state, table) do
      {:ok, current} when current + adding > state.quotas.max_rows_per_table ->
        {:error, :schema,
         "table #{inspect(table)} holds #{current} rows; #{adding} more would exceed the quota of #{state.quotas.max_rows_per_table}"}

      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp under_byte_quota(state, adding) do
    bytes = usage(state).bytes

    if bytes + adding > state.quotas.max_bytes,
      do:
        {:error, :schema,
         "store #{state.id} uses #{bytes} bytes; this write (~#{adding}) would exceed the quota of #{state.quotas.max_bytes}; delete rows, drop a table, or send less"},
      else: :ok
  end

  defp estimate_bytes(%{values: values}) do
    case Jason.encode(values) do
      {:ok, json} -> byte_size(json)
      _ -> :erlang.external_size(values)
    end
  end

  defp needs_where([], op),
    do:
      {:error, :schema,
       "#{op} needs a where list; to touch every row, pass where: [{\"column\": \"id\", \"op\": \"not_null\"}]"}

  defp needs_where(_, _), do: :ok

  defp ddl(_state, statements) do
    case write(fn ->
           Enum.each(statements, &Crane.DataRepo.query!(&1, []))
           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp write(fun) do
    case Crane.DataRepo.transaction(
           fn ->
             Crane.DataRepo.query!("SET LOCAL statement_timeout = #{@statement_timeout_ms}", [])
             fun.()
           end,
           timeout: @statement_timeout_ms + 2_000
         ) do
      {:ok, v} -> {:ok, v}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp read_only(fun) do
    case Crane.DataRepo.transaction(
           fn ->
             Crane.DataRepo.query!("SET TRANSACTION READ ONLY", [])
             Crane.DataRepo.query!("SET LOCAL statement_timeout = #{@statement_timeout_ms}", [])
             fun.()
           end,
           timeout: @statement_timeout_ms + 2_000
         ) do
      {:ok, v} -> {:ok, v}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  def load_catalog(schema) do
    case read_only(fn -> Crane.DataRepo.query!(SQL.catalog_sql(), [schema]).rows end) do
      {:ok, rows} ->
        catalog =
          rows
          |> Enum.group_by(&hd/1)
          |> Map.new(fn {table, cols} ->
            columns =
              Enum.map(cols, fn [_t, name, pg_type, nullable, _pk] ->
                %{
                  name: name,
                  type: Spec.logical_type(pg_type),
                  nullable: nullable == "YES",
                  unique: false
                }
              end)

            pk = cols |> Enum.find(fn [_, _, _, _, pk] -> pk end) |> then(&(&1 && Enum.at(&1, 1)))
            {table, %{columns: columns, primary_key: if(pk == "id", do: nil, else: pk)}}
          end)

        {:ok, catalog}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reload(state) do
    case load_catalog(state.schema) do
      {:ok, catalog} -> {:ok, publish(%{state | catalog: catalog})}
      {:error, reason} -> {:error, reason}
    end
  end

  defp usage(state) do
    bytes =
      case read_only(fn -> Crane.DataRepo.query!(SQL.size_sql(), [state.schema]).rows end) do
        {:ok, [[n]]} -> n
        _ -> 0
      end

    %{bytes: bytes}
  end

  defp describe_tables(state, _usage) do
    state.catalog
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, tab} ->
      rows =
        case count(state, name) do
          {:ok, n} -> n
          _ -> nil
        end

      %{
        name: name,
        rows: rows,
        primary_key: tab.primary_key || "id",
        columns:
          Enum.map(tab.columns, &"#{&1.name}:#{&1.type}#{if &1.nullable, do: "", else: "!"}")
      }
    end)
  end

  defp column_names(state, table) do
    case Map.fetch(state.catalog, table) do
      {:ok, tab} -> Enum.map(tab.columns, & &1.name)
      :error -> []
    end
  end

  defp write_soul(state) do
    rows =
      Map.new(state.catalog, fn {name, _} ->
        {name,
         case count(state, name) do
           {:ok, n} -> n
           _ -> nil
         end}
      end)

    body = Soul.body(state, rows)

    case Crane.ExpertiseDirectoryServer.rewrite_body(state.id, body) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[data_store] #{state.id}: soul body rewrite failed: #{inspect(reason) |> String.slice(0, 200)}"
        )

        {:error, reason}
    end
  end

  defp audit(state, event, by, data) do
    Crane.EventLog.append(
      "datastore:#{state.id}",
      event,
      Map.merge(data, %{store: state.id, actor: by || "unknown"})
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp receipt(state, action, table, n \\ nil) do
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    "ds:#{state.id}:#{table}:#{action}#{if n, do: ":#{n}", else: ""}@#{at}"
  end

  @doc false
  def describe_error(%Postgrex.Error{postgres: %{message: m, code: code}}),
    do: "postgres #{code}: #{m}"

  def describe_error(%Postgrex.Error{message: m}) when is_binary(m), do: "postgres: #{m}"
  def describe_error(%{__exception__: true} = e), do: Exception.message(e) |> String.slice(0, 300)
  def describe_error(other), do: inspect(other) |> String.slice(0, 300)
end
