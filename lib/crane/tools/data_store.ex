# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DataStore do
  @moduledoc """
  This module is the tool that lets an agent build and query its own SQL data stores through
  structured actions instead of raw SQL. It implements the tool behaviour, with manifest/0
  declaring reach and lock rules keyed on action and store, and describe/0 listing
  capabilities and parameters. execute/1 checks the action name, resolves the store, and
  verifies the caller's access level before delegating to the data store and access modules.
  Query results are clipped to an observation window and annotated when empty or truncated.
  - manifest/0: declares reach and lock rules for the permission gate
  - describe/0: returns name, capabilities, examples, and parameter specs
  - execute/1: validates the action and store, checks access, then runs it
  """
  @behaviour Crane.Tool

  alias Crane.DataStore

  alias Crane.DataStore.Access

  @read ~w(list_stores describe query access)
  @write ~w(insert update delete)
  @ddl ~w(create_store create_table alter_table drop_table drop_store)
  @admin ~w(grant revoke set_open_read)
  @request ~w(request_access)
  @actions @read ++ @write ++ @ddl ++ @admin ++ @request
  @needs %{
    "describe" => :none,
    "access" => :none,
    "query" => :read,
    "insert" => :write,
    "update" => :write,
    "delete" => :write,
    "create_table" => :owner,
    "alter_table" => :owner,
    "drop_table" => :owner,
    "drop_store" => :owner
  }

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:data_store_read, :registry_read, :eventlog_append],
      locks: [
        [
          when: %{"action" => {:in, @write}},
          reach: [:data_store_write],
          key: ["action", "store"],
          note:
            "insert / update / delete rows in a store's table: serialized by the store's process, quota-bounded, audited"
        ],
        [
          when: %{"action" => {:in, @ddl}},
          reach: [:data_store_ddl],
          key: ["action", "store"],
          note:
            "create or drop a store (a Postgres schema + a type: store actor) or change its tables; " <>
              "the crane_data role owns only ds_* schemas, so no DDL here can touch eventstore or public"
        ],
        [
          when: %{"action" => {:in, @admin}},
          reach: [:data_store_ddl],
          key: ["action", "store"],
          note:
            "grant / revoke access to a store, or open it to every reader: the store's owners or an operator"
        ],
        [
          when: %{"action" => {:in, @request}},
          reach: [:data_store_access_request],
          key: ["action", "store"],
          note:
            "ask a store's owners for read/write access: opens a :store_access petition, grants nothing by itself"
        ]
      ],
      key: ["action", "store"],
      receipt: ["receipt"],
      note:
        "structured DDL/DML/query over crane-authored Postgres schemas through Crane.DataStore; " <>
          "no SQL text from the model, every value a bind parameter, 5 s statement timeout, " <>
          "#{Crane.DataStore.Spec.max_limit()}-row result cap"
    )
  end

  @impl true
  def describe do
    %{
      name: "data_store",
      capabilities: [
        "sql-database",
        "data-store",
        "create-table",
        "structured-query",
        "insert-rows",
        "aggregate-query",
        "schema-design"
      ],
      neighborhood: ["find_capability", "event_stats", "job_record"],
      examples: [
        "make a table of every job we ran with its tool and parameters",
        "how many rows per category are in the catalog",
        "store these records somewhere I can query later",
        "which records mention a given word in their notes"
      ],
      interface: %{needs: %{}, gives: ["rows", "receipt"]},
      description:
        "Build and query your own SQL data stores. A store is an actor (find_capability finds it and " <>
          "returns its schema). Actions: list_stores | describe | query | insert | update | delete | " <>
          "create_store | create_table | alter_table | drop_table | drop_store | access | grant | revoke | " <>
          "set_open_read | request_access. A store's creator owns it; others need a grant — ask with " <>
          "request_access (a petition to its owners). No raw SQL: tables are " <>
          "specs {name, columns:[{name,type}]}, queries are {table, select, where:[{column,op,value}], " <>
          "group_by, order_by, limit, join}. Types: #{Enum.join(Crane.DataStore.Spec.types(), "|")}.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: Enum.join(@actions, "|"),
          default: nil
        },
        %{
          name: "store",
          type: "string",
          required: false,
          description: "store id (kebab-case); required for every action but list_stores",
          default: nil
        },
        %{
          name: "table",
          type: "string|object",
          required: false,
          description:
            "table name; for create_table a spec {name, columns:[{name,type,nullable?,unique?}], primary_key?, indexes?}",
          default: nil
        },
        %{
          name: "query",
          type: "object",
          required: false,
          description:
            "for query: {table, select?:[col|{fn,column,as}], where?:[{column,op,value}], group_by?, order_by?:[\"-col\"], limit?, offset?, join?:{table,on:[l,r],type?}}; a key in a json column is col.key (e.g. params.label), usable in select/where/group_by/order_by",
          default: nil
        },
        %{
          name: "rows",
          type: "array",
          required: false,
          description:
            "for insert: list of {column: value} maps (≤ #{Crane.DataStore.Spec.max_rows_per_call()})",
          default: nil
        },
        %{
          name: "set",
          type: "object",
          required: false,
          description: "for update: {column: value}",
          default: nil
        },
        %{
          name: "where",
          type: "array",
          required: false,
          description:
            "for update/delete: [{column, op, value}] — required; ops: #{Enum.join(Crane.DataStore.Spec.ops(), " ")}",
          default: nil
        },
        %{
          name: "add_columns",
          type: "array",
          required: false,
          description: "for alter_table: column specs to add (added nullable)",
          default: nil
        },
        %{
          name: "drop_columns",
          type: "array",
          required: false,
          description: "for alter_table: column names to drop",
          default: nil
        },
        %{
          name: "add_indexes",
          type: "array",
          required: false,
          description: "for alter_table: column names to index",
          default: nil
        },
        %{
          name: "description",
          type: "string",
          required: false,
          description: "for create_store: what the store holds (becomes its soul)",
          default: nil
        },
        %{
          name: "capabilities",
          type: "array|string",
          required: false,
          description:
            "for create_store: kebab-case phrases find_capability should match, e.g. quarterly-report",
          default: nil
        },
        %{
          name: "tags",
          type: "array|string",
          required: false,
          description: "for create_store: optional directory tags",
          default: nil
        },
        %{
          name: "confirm",
          type: "boolean",
          required: false,
          description: "for drop_store: must be true",
          default: nil
        },
        %{
          name: "grantee",
          type: "string",
          required: false,
          description:
            "for grant/revoke: an actor id, or channel:<name> for every job on that channel",
          default: nil
        },
        %{
          name: "access",
          type: "string",
          required: false,
          description: "for grant: read|write|owner; for request_access: read|write",
          default: nil
        },
        %{
          name: "scope",
          type: "string",
          required: false,
          description:
            "for request_access: actor (default, for you) | channel (for every job on your channel)",
          default: nil
        },
        %{
          name: "open_read",
          type: "boolean",
          required: false,
          description: "for set_open_read: true lets every caller read the store",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: false,
          description: "for request_access: why you need it (shown to the owners who vote)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    action = Map.get(params, "action")

    ctx =
      Map.merge(%{actor: acting_actor(params), channel: job_channel(params)}, job_lineage(params))

    cond do
      action in [nil, ""] ->
        {:error, :schema, "action is required: #{Enum.join(@actions, " | ")}"}

      action not in @actions ->
        {:error, :schema,
         "action #{inspect(action) |> String.slice(0, 60)} is not one of #{Enum.join(@actions, " | ")} (exact, lower-case)"}

      action == "list_stores" ->
        list_stores(ctx)

      true ->
        with(
          {:ok, store} <- store(params),
          {:ok, _} <- standing(action, store, ctx),
          do: run(action, store, params, ctx)
        )
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map with action"}

  defp standing(action, store, ctx) do
    case Map.fetch(@needs, action) do
      {:ok, need} -> Access.authorize(store, need, ctx, action)
      :error -> {:ok, :checked_by_action}
    end
  end

  defp run("describe", store, _p, _ctx), do: DataStore.describe(store) |> annotate()

  defp run("query", store, p, _ctx) do
    case get(p, "query") do
      %{} = q ->
        DataStore.query(store, q) |> fit()

      nil ->
        {:error, :schema,
         "query needs query: a map with at least table (describe the store to see its tables)"}

      other ->
        {:error, :schema, "query must be a map, got #{inspect(other) |> String.slice(0, 60)}"}
    end
  end

  defp run("insert", store, p, %{actor: by}) do
    with {:ok, table} <- table_name(p) do
      DataStore.insert(store, table, get(p, "rows"), by) |> annotate()
    end
  end

  defp run("update", store, p, %{actor: by}) do
    with {:ok, table} <- table_name(p) do
      DataStore.update(store, table, get(p, "set"), get(p, "where"), by) |> annotate()
    end
  end

  defp run("delete", store, p, %{actor: by}) do
    with {:ok, table} <- table_name(p) do
      DataStore.delete(store, table, get(p, "where"), by) |> annotate()
    end
  end

  defp run("create_store", store, p, %{actor: by}) do
    attrs = %{
      "description" => get(p, "description"),
      "capabilities" => get(p, "capabilities"),
      "tags" => get(p, "tags")
    }

    case DataStore.create(store, attrs, by) do
      {:ok, r} ->
        {:ok,
         Map.put(
           r,
           :note,
           "store #{store} is registered as a type: store actor; find_capability(#{inspect(hd(List.wrap(get(p, "capabilities") || [store])))}) returns its schema. Next: create_table."
         )}

      e ->
        e
    end
  end

  defp run("create_table", store, p, %{actor: by}) do
    case get(p, "table") do
      %{} = spec ->
        DataStore.create_table(store, spec, by) |> annotate()

      name when is_binary(name) ->
        {:error, :schema,
         "create_table needs table as a spec map: {name: #{inspect(name)}, columns: [{name, type}, ...]}"}

      _ ->
        {:error, :schema,
         "create_table needs table: {name, columns: [{name, type, nullable?, unique?}], primary_key?, indexes?}"}
    end
  end

  defp run("alter_table", store, p, %{actor: by}) do
    with {:ok, table} <- table_name(p) do
      spec = %{
        "add_columns" => get(p, "add_columns"),
        "drop_columns" => get(p, "drop_columns"),
        "add_indexes" => get(p, "add_indexes")
      }

      DataStore.alter_table(store, table, spec, by) |> annotate()
    end
  end

  defp run("drop_table", store, p, %{actor: by}) do
    with {:ok, table} <- table_name(p) do
      DataStore.drop_table(store, table, by) |> annotate()
    end
  end

  defp run("drop_store", store, p, %{actor: by}) do
    if get(p, "confirm") in [true, "true"],
      do: DataStore.drop(store, by) |> annotate(),
      else:
        {:error, :schema,
         "drop_store deletes every table in #{store}; pass confirm: true to proceed"}
  end

  defp run("access", store, _p, ctx), do: Access.describe_access(store, ctx)

  defp run("grant", store, p, ctx) do
    case get(p, "access") do
      a when a in ["read", "write", "owner"] ->
        Access.grant(store, get(p, "grantee"), a, ctx)

      _ ->
        {:error, :schema,
         "grant needs access: read | write | owner, and grantee: an actor id or channel:<name>"}
    end
  end

  defp run("revoke", store, p, ctx), do: Access.revoke(store, get(p, "grantee"), ctx)

  defp run("set_open_read", store, p, ctx) do
    case get(p, "open_read") do
      v when v in [true, "true"] -> Access.set_open_read(store, true, ctx)
      v when v in [false, "false"] -> Access.set_open_read(store, false, ctx)
      _ -> {:error, :schema, "set_open_read needs open_read: true | false"}
    end
  end

  defp run("request_access", store, p, ctx) do
    Access.request(store, to_s(get(p, "access")), get(p, "scope"), ctx,
      rationale: to_s(get(p, "rationale"))
    )
  end

  defp list_stores(ctx) do
    if DataStore.available?() do
      stores = Enum.map(DataStore.list(), &Map.put(&1, :your_access, your_access(&1.store, ctx)))

      {:ok,
       %{
         stores: stores,
         count: length(stores),
         note:
           if(stores == [],
             do: "no stores exist on this node yet (a measured 0); create_store makes one",
             else: "describe a store for its tables; find_capability finds one by what it holds"
           )
       }}
    else
      {:error, :execution, DataStore.unavailable_message()}
    end
  end

  defp store(p) do
    case Map.get(p, "store") do
      s when is_binary(s) and s != "" ->
        {:ok, s}

      _ ->
        case Map.get(p, "query") do
          %{"store" => s} when is_binary(s) ->
            {:error, :schema,
             "store goes beside action, not inside query: {action: \"query\", store: #{inspect(s)}, query: {...}}"}

          _ ->
            {:error, :schema,
             "store is required beside action: the store id (list_stores shows them)"}
        end
    end
  end

  defp table_name(p) do
    case get(p, "table") do
      s when is_binary(s) and s != "" -> {:ok, String.trim(s)}
      %{} = m when is_map_key(m, "name") -> {:ok, to_s(m["name"])}
      _ -> {:error, :schema, "table is required: the table name"}
    end
  end

  defp fit({:ok, %{rows: rows} = result}) do
    {shown, truncated?} = clip_rows(result, rows)
    out = Map.merge(result, %{rows: shown, count: length(rows), shown: length(shown)})

    out =
      cond do
        truncated? ->
          Map.merge(out, %{
            truncated: true,
            note:
              "#{length(rows)} rows returned, #{length(shown)} shown (observation window); narrow select/where or lower limit to see the rest"
          })

        rows == [] ->
          Map.put(
            out,
            :note,
            "0 rows matched — a measured result, not a failure; describe the store for its tables and counts"
          )

        length(rows) == result.limit ->
          Map.put(
            out,
            :note,
            "exactly limit (#{result.limit}) rows returned; there may be more — raise offset to page"
          )

        true ->
          out
      end

    {:ok, out}
  end

  defp fit(other), do: other

  defp clip_rows(result, rows) do
    Enum.reduce_while(rows, {[], false}, fn row, {acc, _} ->
      candidate =
        Map.merge(result, %{rows: acc ++ [row], truncated: true, note: String.duplicate("x", 120)})

      if fits_window?(candidate),
        do: {:cont, {acc ++ [row], false}},
        else: {:halt, {acc, true}}
    end)
  end

  defp fits_window?(result) do
    case Jason.encode(result) do
      {:ok, json} -> byte_size(json) <= Crane.LlmPrompt.observation_clip() - 150
      _ -> false
    end
  end

  defp annotate({:ok, r}), do: {:ok, r}
  defp annotate(other), do: other

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    try do
      case Crane.ContextBuffer.get_job_meta(job_id) do
        %{actor_id: id} when is_binary(id) and id != "" -> id
        _ -> "unknown"
      end
    rescue
      _ -> "unknown"
    catch
      :exit, _ -> "unknown"
    end
  end

  defp acting_actor(_), do: "unknown"

  defp job_channel(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{channel: c} when is_binary(c) and c != "" -> c
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp job_channel(_), do: nil

  defp job_lineage(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{} = meta ->
        %{
          operator_standing: Access.standing_from_meta(meta),
          operator_scope: Map.get(meta, :operator_store_scope),
          parent_job: Map.get(meta, :parent_job)
        }

      _ ->
        %{operator_standing: false}
    end
  rescue
    _ -> %{operator_standing: false}
  catch
    :exit, _ -> %{operator_standing: false}
  end

  defp job_lineage(_), do: %{operator_standing: false}

  defp your_access(store, ctx) do
    if Access.operator?(ctx) do
      "operator"
    else
      case Crane.ExpertiseDirectoryServer.get_soul(store) do
        %{} = soul -> soul |> Access.level(ctx) |> elem(0) |> to_string()
        _ -> "none"
      end
    end
  rescue
    _ -> "none"
  end

  defp get(params, key), do: Map.get(params, key, Map.get(params, safe_atom(key)))

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__no_such_key__
  end

  defp to_s(nil), do: ""
  defp to_s(v) when is_binary(v), do: String.trim(v)
  defp to_s(v), do: v |> to_string() |> String.trim()
end
