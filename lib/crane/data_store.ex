# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore do
  @moduledoc """
  Manages named data stores, each backed by its own database schema and a supervised per-store
  server. It owns store creation and removal, including id validation, schema setup, quota
  checks, and registration of the store's actor record. It routes table, row, and query
  operations to the running server for the requested store, checks availability first, and
  returns failures as tagged error tuples.
  - create/3 and drop/2 manage a store's lifecycle
  - list/0 and describe/1 report registered stores
  - create_table/3, alter_table/4, drop_table/3, insert/4, update/5, and delete/4 change a
    store's tables and rows
  - query/2 runs a validated query against a store
  """

  require Logger

  alias Crane.DataStore.{Server, Soul, Spec}
  alias Crane.ExpertiseDirectoryServer, as: EDS

  @max_stores 32

  def database_configured? do
    Application.get_env(:crane, Crane.Repo, []) |> Keyword.get(:url, "") |> then(&(&1 != ""))
  end

  def available?, do: Process.whereis(Crane.DataRepo) != nil

  def unavailable_message do
    "data stores are unavailable on this node: the crane_data role could not be set up or " <>
      "there is no database. This proves nothing about any store's content."
  end

  def max_stores, do: @max_stores

  def store_souls do
    EDS.directory_entries()
    |> Enum.filter(fn {_id, soul} ->
      to_string(Map.get(soul, :type, "")) == "store" and
        to_string(Map.get(soul, :status, "")) == "active"
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  def list do
    Enum.map(store_souls(), fn {id, soul} ->
      %{
        store: id,
        status: to_string(Map.get(soul, :status, "?")),
        running: Server.whereis(id) != nil,
        description: Map.get(soul, :description),
        capabilities: Map.get(soul, :capabilities, [])
      }
    end)
  end

  def describe(id) do
    with {:ok, id} <- Spec.store_id(id), :ok <- ensure_available() do
      Server.describe(id) |> no_such_store(id)
    end
  end

  @spec create(String.t(), map(), String.t() | nil) :: {:ok, map()} | {:error, atom(), String.t()}
  def create(id, attrs, by) do
    capabilities = attrs |> Map.get("capabilities") |> to_list()
    tags = attrs |> Map.get("tags") |> to_list()

    with {:ok, id} <- Spec.store_id(id),
         :ok <- ensure_available(),
         {:ok, description} <- description(Map.get(attrs, "description")),
         :ok <-
           if(capabilities == [],
             do:
               {:error, :schema,
                "capabilities is required: at least one kebab-case phrase, e.g. quarterly-report"},
             else: :ok
           ),
         {:ok, capabilities} <- Spec.map_ok(capabilities, &capability/1),
         {:ok, tags} <- Spec.map_ok(tags, &capability/1) do
      :global.trans(
        {__MODULE__, :create},
        fn -> do_create(id, description, capabilities, tags, by) end,
        [node()],
        3
      )
      |> case do
        :aborted -> {:error, :execution, "another store is being created; retry"}
        result -> result
      end
    end
  end

  defp do_create(id, description, capabilities, tags, by) do
    with :ok <- under_store_quota(),
         :ok <- id_free(id),
         :ok <- create_schema(id),
         {:ok, path} <- register_soul(id, description, capabilities, tags, by),
         {:ok, _pid} <- start_server(id) do
      Server.refresh_soul(id)

      Crane.EventLog.append("datastore:#{id}", "store_created", %{
        store: id,
        actor: by || "unknown",
        capabilities: capabilities,
        schema: Spec.schema_name(id)
      })

      {:ok,
       %{
         store: id,
         schema: Spec.schema_name(id),
         soul_path: path,
         receipt: "ds:#{id}:store:create@#{now()}"
       }}
    else
      {:error, _, _} = e -> e
      {:error, reason} -> {:error, :execution, Server.describe_error(reason)}
    end
  end

  @spec drop(String.t(), String.t() | nil) :: {:ok, map()} | {:error, atom(), String.t()}
  def drop(id, by) do
    with {:ok, id} <- Spec.store_id(id),
         :ok <- ensure_available(),
         {:ok, _soul} <- registered_store(id) do
      stop_server(id)

      case Crane.Repo.query(
             "DROP SCHEMA IF EXISTS #{Crane.DataStore.SQL.q(Spec.schema_name(id))} CASCADE",
             []
           ) do
        {:ok, _} ->
          EDS.governance_update(id, %{status: "ossified", prior_status: "active"})
          EDS.deregister(id)

          Crane.EventLog.append("datastore:#{id}", "store_dropped", %{
            store: id,
            actor: by || "unknown"
          })

          {:ok, %{store: id, dropped: true, receipt: "ds:#{id}:store:drop@#{now()}"}}

        {:error, reason} ->
          {:error, :execution, Server.describe_error(reason)}
      end
    end
  end

  def create_table(id, spec, by), do: via_server(id, &Server.create_table(&1, spec, by))

  def alter_table(id, table, spec, by),
    do: via_server(id, &Server.alter_table(&1, table, spec, by))

  def drop_table(id, table, by), do: via_server(id, &Server.drop_table(&1, table, by))

  def insert(id, table, rows, by), do: via_server(id, &Server.insert(&1, table, rows, by))

  def update(id, table, set, where, by),
    do: via_server(id, &Server.update(&1, table, set, where, by))

  def delete(id, table, where, by), do: via_server(id, &Server.delete(&1, table, where, by))

  def query(id, raw) do
    with {:ok, id} <- Spec.store_id(id),
         :ok <- ensure_available(),
         {:ok, ticket} <- Server.ticket(id) |> no_such_store(id),
         {:ok, q} <- Spec.query(raw, ticket.catalog),
         {:ok, {rows, cols}} <- Server.run_query(ticket, q) |> exec_error() do
      {:ok,
       %{
         store: id,
         table: q.table,
         columns: cols,
         rows: Enum.map(rows, &json_safe/1),
         count: length(rows),
         limit: q.limit,
         offset: q.offset
       }}
    end
  end

  @doc false
  def start_server(id) do
    case Server.whereis(id) do
      nil ->
        case DynamicSupervisor.start_child(Crane.DataStore.StoreSupervisor, Server.child_spec(id)) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end

      pid ->
        {:ok, pid}
    end
  end

  @doc false
  def stop_server(id) do
    case Server.whereis(id) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(Crane.DataStore.StoreSupervisor, pid)
    end
  end

  defp ensure_available,
    do: if(available?(), do: :ok, else: {:error, :execution, unavailable_message()})

  defp via_server(id, fun) do
    with {:ok, id} <- Spec.store_id(id), :ok <- ensure_available() do
      fun.(id) |> no_such_store(id)
    end
  end

  defp no_such_store({:error, :no_such_store}, id) do
    known = store_souls() |> Enum.map(&elem(&1, 0))

    {:error, :schema,
     "no running store #{inspect(id)}; stores on this node: #{inspect(known)}. " <>
       "list_stores shows them; create_store makes a new one"}
  end

  defp no_such_store(other, _id), do: other

  defp exec_error({:error, reason}), do: {:error, :execution, Server.describe_error(reason)}
  defp exec_error(other), do: other

  defp under_store_quota do
    if length(store_souls()) >= @max_stores,
      do:
        {:error, :schema,
         "this node is at its store quota (#{@max_stores}); drop_store one first"},
      else: :ok
  end

  defp id_free(id) do
    cond do
      is_map(EDS.get_soul(id)) ->
        {:error, :schema, "an actor named #{inspect(id)} already exists; choose another store id"}

      true ->
        :ok
    end
  end

  defp registered_store(id) do
    case EDS.get_soul(id) do
      %{} = soul ->
        if to_string(Map.get(soul, :type, "")) == "store",
          do: {:ok, soul},
          else:
            {:error, :schema,
             "#{inspect(id)} is a #{Map.get(soul, :type, "?")} actor, not a store"}

      _ ->
        {:error, :schema, "no store #{inspect(id)}"}
    end
  end

  defp create_schema(id) do
    schema = Spec.schema_name(id)

    case Crane.Repo.query(
           "CREATE SCHEMA #{Crane.DataStore.SQL.q(schema)} AUTHORIZATION #{Crane.DataStore.Bootstrap.role()}",
           []
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp register_soul(id, description, capabilities, tags, by) do
    now = now()
    fm = Soul.frontmatter(id, description, capabilities, tags, by, now)

    state = %{
      id: id,
      schema: Spec.schema_name(id),
      catalog: %{},
      description: description,
      created_by: by || "unknown",
      created_at: now,
      quotas: Server.quotas()
    }

    case EDS.create_actor(id, fm, Soul.body(state, %{})) do
      {:ok, path} ->
        {:ok, path}

      {:error, reason} ->
        Crane.Repo.query(
          "DROP SCHEMA IF EXISTS #{Crane.DataStore.SQL.q(Spec.schema_name(id))} CASCADE",
          []
        )

        {:error, :execution, "could not register the store actor: #{inspect(reason)}"}
    end
  end

  @doc false
  def description(raw) do
    text =
      raw
      |> to_string()
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, 400)

    cond do
      text == "" ->
        {:error, :schema, "description is required: one or two sentences on what the store holds"}

      String.contains?(text, "---") ->
        {:error, :schema, "description may not contain ---"}

      not String.valid?(text) ->
        {:error, :schema, "description must be valid UTF-8"}

      true ->
        {:ok, text}
    end
  end

  defp capability(c) when is_binary(c) do
    c = c |> String.trim() |> String.downcase()

    if Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,60}\z/, c),
      do: {:ok, c},
      else: {:error, :schema, "capability/tag #{inspect(c)} must be kebab-case ([a-z0-9_-])"}
  end

  defp capability(c),
    do:
      {:error, :schema,
       "capability/tag must be a string, got #{inspect(c) |> String.slice(0, 40)}"}

  defp to_list(nil), do: []
  defp to_list(list) when is_list(list), do: list

  defp to_list(s) when is_binary(s),
    do: s |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp to_list(_), do: []

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp json_safe(row) when is_list(row), do: Enum.map(row, &json_safe_value/1)

  defp json_safe_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp json_safe_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp json_safe_value(%Date{} = d), do: Date.to_iso8601(d)
  defp json_safe_value(%Decimal{} = d), do: Decimal.to_string(d)
  defp json_safe_value(v), do: v
end
