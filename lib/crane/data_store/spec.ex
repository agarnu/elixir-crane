# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.Spec do
  @moduledoc """
  Validates data store specifications before they reach the database. It checks table, column,
  and store names, logical column types, primary keys, and indexes, and maps logical types to
  Postgres types and back. It also enforces size limits on columns, rows, filters, selects,
  and IN lists, and validates rows, filters, and update maps against a table catalog.
  - identifier/2 enforces the name pattern, rejects SQL keywords, and rejects pg_ and crane_
    prefixes.
  - table/1 and columns/1 build validated table specs with a primary key and indexes.
  - query/2 and set_values/2 check query and update maps against a catalog.
  - pg_type/1 and logical_type/1 translate between logical and Postgres types.
  - store_id/1 and schema_name/1 map kebab-case store ids to ds_ schema names.
  """

  @identifier ~r/\A[a-z][a-z0-9_]{0,40}\z/
  @max_columns 64
  @max_text_bytes 64 * 1024
  @max_rows_per_call 500
  @max_limit 200
  @default_limit 50
  @max_where 16
  @max_select 32
  @max_in_values 200

  @types %{
    "text" => "text",
    "integer" => "bigint",
    "float" => "double precision",
    "boolean" => "boolean",
    "timestamp" => "timestamptz",
    "date" => "date",
    "json" => "jsonb"
  }
  @pg_to_logical %{
    "text" => "text",
    "character varying" => "text",
    "bigint" => "integer",
    "integer" => "integer",
    "smallint" => "integer",
    "double precision" => "float",
    "real" => "float",
    "numeric" => "float",
    "boolean" => "boolean",
    "timestamp with time zone" => "timestamp",
    "timestamp without time zone" => "timestamp",
    "date" => "date",
    "jsonb" => "json",
    "json" => "json"
  }

  @ops ~w(= != > >= < <= like ilike in not_in is_null not_null)
  @aggregates ~w(count sum avg min max)
  @directions ~w(asc desc)
  @join_types ~w(inner left)
  @reserved MapSet.new(~w(
    all alter analyse analyze and any array as asc authorization between
    binary both by case cast check collate column concurrently constraint
    create cross current_date current_role current_time current_timestamp
    current_user default deferrable delete desc distinct do drop else end
    except false fetch for foreign freeze from full grant group having ilike
    in initially inner insert intersect into is isnull join lateral leading
    left like limit localtime localtimestamp natural not notnull null offset
    on only or order outer overlaps placing primary references returning
    right select session_user set similar some symmetric table tablesample
    then to trailing true union unique update user using values variadic
    verbose when where window with
  ))

  @type column :: %{name: String.t(), type: String.t(), nullable: boolean(), unique: boolean()}
  @type table_spec :: %{
          name: String.t(),
          columns: [column()],
          primary_key: String.t() | nil,
          indexes: [String.t()]
        }
  @type catalog :: %{String.t() => %{columns: [column()], primary_key: String.t() | nil}}

  def types, do: Map.keys(@types) |> Enum.sort()
  def pg_type(logical), do: Map.fetch!(@types, logical)
  def logical_type(pg), do: Map.get(@pg_to_logical, pg, "text")
  def ops, do: @ops
  def aggregates, do: @aggregates
  def max_columns, do: @max_columns
  def max_rows_per_call, do: @max_rows_per_call
  def max_limit, do: @max_limit
  def default_limit, do: @default_limit

  @spec identifier(term(), String.t()) :: {:ok, String.t()} | {:error, :schema, String.t()}
  def identifier(name, what \\ "identifier")

  def identifier(name, what) when is_binary(name) do
    cond do
      not Regex.match?(@identifier, name) ->
        {:error, :schema,
         "#{what} #{inspect(name)} must match [a-z][a-z0-9_]{0,40}: a-z, digits and " <>
           "underscores, starting with a letter, at most 41 characters"}

      MapSet.member?(@reserved, name) ->
        {:error, :schema,
         "#{what} #{inspect(name)} is a SQL keyword; choose another name (e.g. #{name}_value)"}

      String.starts_with?(name, "pg_") or String.starts_with?(name, "crane_") ->
        {:error, :schema,
         "#{what} #{inspect(name)} may not start with pg_ or crane_ (reserved prefixes)"}

      true ->
        {:ok, name}
    end
  end

  def identifier(name, what),
    do: {:error, :schema, "#{what} must be a string, got #{inspect(name) |> String.slice(0, 60)}"}

  @spec store_id(term()) :: {:ok, String.t()} | {:error, :schema, String.t()}
  def store_id(id) when is_binary(id) do
    if Regex.match?(~r/\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z/, id) and not String.contains?(id, "--"),
      do: {:ok, id},
      else:
        {:error, :schema,
         "store #{inspect(id)} must be kebab-case ([a-z0-9-], start with a letter, end alphanumeric, 3..40 chars)"}
  end

  def store_id(id),
    do: {:error, :schema, "store must be a string, got #{inspect(id) |> String.slice(0, 60)}"}

  @spec schema_name(String.t()) :: String.t()
  def schema_name(store_id), do: "ds_" <> String.replace(store_id, "-", "_")

  @spec store_id_from_schema(String.t()) :: {:ok, String.t()} | :error
  def store_id_from_schema("ds_" <> rest), do: {:ok, String.replace(rest, "_", "-")}
  def store_id_from_schema(_), do: :error

  @spec table(term()) :: {:ok, table_spec()} | {:error, :schema, String.t()}
  def table(%{} = spec) do
    with {:ok, name} <- identifier(get(spec, "name"), "table name"),
         {:ok, columns} <- columns(get(spec, "columns")),
         {:ok, pk} <- primary_key(get(spec, "primary_key"), columns),
         {:ok, indexes} <- index_list(get(spec, "indexes"), columns, pk) do
      {:ok, %{name: name, columns: columns, primary_key: pk, indexes: indexes}}
    end
  end

  def table(_), do: {:error, :schema, "a table spec is a map with name and columns"}

  @spec columns(term()) :: {:ok, [column()]} | {:error, :schema, String.t()}
  def columns(list) when is_list(list) and list != [] do
    if length(list) > @max_columns do
      {:error, :schema, "at most #{@max_columns} columns per table, got #{length(list)}"}
    else
      with {:ok, cols} <- map_ok(list, &column/1) do
        names = Enum.map(cols, & &1.name)

        case names -- Enum.uniq(names) do
          [] -> {:ok, cols}
          dups -> {:error, :schema, "duplicate column names: #{inspect(Enum.uniq(dups))}"}
        end
      end
    end
  end

  def columns(_),
    do:
      {:error, :schema,
       "columns must be a non-empty list of {name, type[, nullable, unique]} maps"}

  @doc false
  def column(%{} = c) do
    with {:ok, name} <- identifier(get(c, "name"), "column name"),
         {:ok, type} <- type(get(c, "type")) do
      {:ok,
       %{
         name: name,
         type: type,
         nullable: bool(get(c, "nullable"), true),
         unique: bool(get(c, "unique"), false)
       }}
    end
  end

  def column(other),
    do:
      {:error, :schema,
       "a column is a map with name and type, got #{inspect(other) |> String.slice(0, 80)}"}

  @doc false
  def type(t) when is_binary(t) do
    key = t |> String.trim() |> String.downcase()

    if Map.has_key?(@types, key),
      do: {:ok, key},
      else: {:error, :schema, "type #{inspect(t)} is not one of #{Enum.join(types(), " | ")}"}
  end

  def type(t),
    do: {:error, :schema, "type must be one of #{Enum.join(types(), " | ")}, got #{inspect(t)}"}

  defp primary_key(nil, columns) do
    if Enum.any?(columns, &(&1.name == "id")),
      do:
        {:error, :schema,
         "a column named id is implicit (bigserial primary key); rename yours or declare it as primary_key"},
      else: {:ok, nil}
  end

  defp primary_key(pk, columns) when is_binary(pk) do
    case Enum.find(columns, &(&1.name == pk)) do
      nil ->
        {:error, :schema, "primary_key #{inspect(pk)} is not one of the declared columns"}

      %{type: t} when t in ["text", "integer"] ->
        {:ok, pk}

      %{type: t} ->
        {:error, :schema, "primary_key #{inspect(pk)} must be text or integer, is #{t}"}
    end
  end

  defp primary_key(pk, _),
    do: {:error, :schema, "primary_key must be a column name, got #{inspect(pk)}"}

  defp index_list(nil, _cols, _pk), do: {:ok, []}

  defp index_list(list, cols, pk) when is_list(list) do
    names = Enum.map(cols, & &1.name)

    map_ok(list, fn ix ->
      with {:ok, name} <- identifier(ix, "index column") do
        cond do
          name == pk ->
            {:error, :schema, "index on #{inspect(name)}: the primary key is already indexed"}

          name in names ->
            {:ok, name}

          true ->
            {:error, :schema, "index column #{inspect(name)} is not a declared column"}
        end
      end
    end)
  end

  defp index_list(other, _, _),
    do:
      {:error, :schema,
       "indexes must be a list of column names, got #{inspect(other) |> String.slice(0, 60)}"}

  @spec alteration(term(), %{columns: [column()], primary_key: String.t() | nil}) ::
          {:ok, %{add_columns: [column()], drop_columns: [String.t()], add_indexes: [String.t()]}}
          | {:error, :schema, String.t()}
  def alteration(%{} = spec, %{columns: existing} = tab) do
    existing_names = Enum.map(existing, & &1.name)
    pk = Map.get(tab, :primary_key) || "id"

    with {:ok, adds} <- optional_columns(get(spec, "add_columns")),
         {:ok, drops} <- optional_names(get(spec, "drop_columns"), "drop_columns"),
         {:ok, ixs} <- optional_names(get(spec, "add_indexes"), "add_indexes") do
      add_names = Enum.map(adds, & &1.name)

      cond do
        adds == [] and drops == [] and ixs == [] ->
          {:error, :schema, "alter_table needs add_columns, drop_columns or add_indexes"}

        length(existing) + length(adds) - length(drops) > @max_columns ->
          {:error, :schema, "at most #{@max_columns} columns per table"}

        (clash = Enum.find(add_names, &(&1 in existing_names))) != nil ->
          {:error, :schema, "column #{inspect(clash)} already exists"}

        (missing = Enum.find(drops, &(&1 not in existing_names))) != nil ->
          {:error, :schema, "cannot drop #{inspect(missing)}: no such column"}

        pk in drops ->
          {:error, :schema, "cannot drop the primary key column #{inspect(pk)}"}

        (missing = Enum.find(ixs, &(&1 not in existing_names and &1 not in add_names))) != nil ->
          {:error, :schema, "cannot index #{inspect(missing)}: no such column"}

        true ->
          {:ok, %{add_columns: adds, drop_columns: drops, add_indexes: ixs}}
      end
    end
  end

  def alteration(_, _),
    do:
      {:error, :schema,
       "an alter_table spec is a map with add_columns / drop_columns / add_indexes"}

  defp optional_columns(nil), do: {:ok, []}
  defp optional_columns([]), do: {:ok, []}
  defp optional_columns(list), do: columns(list)

  defp optional_names(nil, _), do: {:ok, []}

  defp optional_names(list, what) when is_list(list),
    do: map_ok(list, &identifier(&1, "#{what} entry"))

  defp optional_names(other, what),
    do:
      {:error, :schema,
       "#{what} must be a list of column names, got #{inspect(other) |> String.slice(0, 60)}"}

  @spec rows(term(), %{columns: [column()], primary_key: String.t() | nil}) ::
          {:ok, %{columns: [String.t()], values: [[term()]]}} | {:error, :schema, String.t()}
  def rows(rows, %{columns: cols} = tab) when is_list(rows) and rows != [] do
    cond do
      length(rows) > @max_rows_per_call ->
        {:error, :schema,
         "at most #{@max_rows_per_call} rows per insert, got #{length(rows)}; split the batch"}

      not Enum.all?(rows, &is_map/1) ->
        {:error, :schema, "every row must be a map of column => value"}

      true ->
        by_name = Map.new(cols, &{&1.name, &1})
        used = rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()
        pk = Map.get(tab, :primary_key)

        with :ok <- known_columns(used, by_name, pk),
             {:ok, values} <- map_ok(rows, &row_values(&1, used, by_name)) do
          {:ok, %{columns: used, values: values}}
        end
    end
  end

  def rows(_, _), do: {:error, :schema, "rows must be a non-empty list of maps"}

  defp known_columns(used, by_name, pk) do
    required =
      by_name
      |> Map.values()
      |> Enum.reject(&(&1.nullable or &1.name == "id"))
      |> Enum.map(& &1.name)

    cond do
      "id" in used and pk == nil ->
        {:error, :schema, "id is assigned by the store (bigserial); do not set it"}

      (unknown = Enum.find(used, &(not Map.has_key?(by_name, &1)))) != nil ->
        {:error, :schema,
         "unknown column #{inspect(unknown)}; the table has #{by_name |> Map.keys() |> Enum.sort() |> inspect()}"}

      (missing = Enum.find(required, &(&1 not in used))) != nil ->
        {:error, :schema,
         "column #{inspect(missing)} is NOT NULL and the row has no value for it"}

      used == [] ->
        {:error, :schema, "rows carry no columns"}

      true ->
        :ok
    end
  end

  defp row_values(row, used, by_name) do
    map_ok(used, fn name ->
      col = Map.fetch!(by_name, name)
      cast(Map.get(row, name), col)
    end)
  end

  @spec cast(term(), column()) :: {:ok, term()} | {:error, :schema, String.t()}
  def cast(nil, %{nullable: true}), do: {:ok, nil}

  def cast(nil, %{name: n}),
    do: {:error, :schema, "column #{inspect(n)} is NOT NULL and the row has no value for it"}

  def cast(v, %{type: "text"} = c) do
    s =
      case v do
        s when is_binary(s) -> s
        n when is_number(n) -> to_string(n)
        b when is_boolean(b) -> to_string(b)
        _ -> nil
      end

    cond do
      is_nil(s) ->
        wrong_type(c, v)

      byte_size(s) > @max_text_bytes ->
        {:error, :schema,
         "column #{inspect(c.name)}: text value exceeds #{@max_text_bytes} bytes"}

      not String.valid?(s) ->
        {:error, :schema, "column #{inspect(c.name)}: text value is not valid UTF-8"}

      true ->
        {:ok, s}
    end
  end

  @bigint_min -9_223_372_036_854_775_808
  @bigint_max 9_223_372_036_854_775_807

  def cast(v, %{type: "integer"} = c) do
    parsed =
      case v do
        i when is_integer(i) ->
          {:ok, i}

        f when is_float(f) and f == trunc(f) ->
          {:ok, trunc(f)}

        s when is_binary(s) ->
          case Integer.parse(String.trim(s)) do
            {i, ""} -> {:ok, i}
            _ -> :error
          end

        _ ->
          :error
      end

    case parsed do
      {:ok, i} when i >= @bigint_min and i <= @bigint_max ->
        {:ok, i}

      {:ok, _} ->
        {:error, :schema,
         "column #{inspect(c.name)} is integer (64-bit); #{inspect(v) |> String.slice(0, 40)} is out of range"}

      :error ->
        wrong_type(c, v)
    end
  end

  def cast(v, %{type: "float"} = c) do
    case v do
      n when is_number(n) ->
        {:ok, n / 1}

      s when is_binary(s) ->
        case Float.parse(String.trim(s)) do
          {f, ""} -> {:ok, f}
          _ -> wrong_type(c, v)
        end

      _ ->
        wrong_type(c, v)
    end
  end

  def cast(v, %{type: "boolean"} = c) do
    case v do
      b when is_boolean(b) -> {:ok, b}
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      _ -> wrong_type(c, v)
    end
  end

  def cast(v, %{type: "timestamp"} = c) when is_binary(v) do
    case parse_time(v) do
      {:ok, dt} -> {:ok, dt}
      :error -> wrong_type(c, v)
    end
  end

  def cast(v, %{type: "date"} = c) when is_binary(v) do
    case Date.from_iso8601(v) do
      {:ok, d} -> {:ok, d}
      _ -> wrong_type(c, v)
    end
  end

  def cast(v, %{type: "json"} = c) do
    case Jason.encode(v) do
      {:ok, json} when byte_size(json) > @max_text_bytes ->
        {:error, :schema,
         "column #{inspect(c.name)}: json value exceeds #{@max_text_bytes} bytes encoded"}

      {:ok, _} ->
        {:ok, v}

      _ ->
        {:error, :schema, "column #{inspect(c.name)}: json value is not JSON-encodable"}
    end
  end

  def cast(v, c), do: wrong_type(c, v)

  defp wrong_type(%{name: n, type: t}, v),
    do:
      {:error, :schema, "column #{inspect(n)} is #{t}; got #{inspect(v) |> String.slice(0, 60)}"}

  @spec parse_time(String.t()) :: {:ok, DateTime.t()} | :error
  def parse_time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(text) do
          {:ok, d} ->
            {:ok, DateTime.new!(d, ~T[00:00:00], "Etc/UTC")}

          _ ->
            case NaiveDateTime.from_iso8601(text) do
              {:ok, n} -> {:ok, DateTime.from_naive!(n, "Etc/UTC")}
              _ -> :error
            end
        end
    end
  end

  @spec where(term(), %{String.t() => %{columns: [column()]}}, String.t()) ::
          {:ok, [%{column: {String.t(), String.t()}, op: String.t(), value: term()}]}
          | {:error, :schema, String.t()}
  def where(nil, _tables, _default), do: {:ok, []}
  def where([], _tables, _default), do: {:ok, []}

  def where(list, tables, default) when is_list(list) do
    if length(list) > @max_where do
      {:error, :schema, "at most #{@max_where} where conditions"}
    else
      map_ok(list, &condition(&1, tables, default))
    end
  end

  def where(other, _, _),
    do:
      {:error, :schema,
       "where must be a list of {column, op, value} maps, got #{inspect(other) |> String.slice(0, 60)}"}

  defp condition(%{} = c, tables, default) do
    op = c |> get("op") |> to_s() |> String.downcase()

    with :ok <- op_known(op),
         {:ok, {t, col}} <- column_ref(get(c, "column"), tables, default),
         {:ok, value} <- condition_value(op, get(c, "value"), col) do
      {:ok, %{column: {t, col.name}, op: op, value: value}}
    end
  end

  defp condition(other, _, _),
    do:
      {:error, :schema,
       "a condition is a map with column, op and value, got #{inspect(other) |> String.slice(0, 60)}"}

  defp op_known(op) do
    if op in @ops,
      do: :ok,
      else: {:error, :schema, "op #{inspect(op)} is not one of #{Enum.join(@ops, " | ")}"}
  end

  defp condition_value(op, _v, _col) when op in ["is_null", "not_null"], do: {:ok, nil}

  defp condition_value(op, v, _col) when op in ["like", "ilike"] do
    case v do
      s when is_binary(s) and byte_size(s) <= 1024 ->
        {:ok, s}

      _ ->
        {:error, :schema,
         "#{op} needs a text pattern (use % as the wildcard), got #{inspect(v) |> String.slice(0, 60)}"}
    end
  end

  defp condition_value(op, v, col) when op in ["in", "not_in"] do
    case v do
      list when is_list(list) and list != [] and length(list) <= @max_in_values ->
        map_ok(list, &cast(&1, %{col | nullable: false}))

      _ ->
        {:error, :schema, "#{op} needs a non-empty list of at most #{@max_in_values} values"}
    end
  end

  defp condition_value(_op, v, col), do: cast(v, %{col | nullable: false})

  @spec column_ref(term(), %{String.t() => %{columns: [column()]}}, String.t()) ::
          {:ok, {String.t(), column()}} | {:error, :schema, String.t()}
  def column_ref(ref, tables, default) when is_binary(ref) do
    cond do
      ref == "*" ->
        {:error, :schema,
         "select is optional: omit it to get every column, or list column names (\"*\" is not a column)"}

      String.contains?(ref, "->") ->
        {:error, :schema,
         "json keys are written column.key, e.g. #{json_hint(ref)} — not with ->> (got #{inspect(String.slice(ref, 0, 40))}); " <>
           "an alias is not part of a column reference (only aggregates take as:)"}

      String.contains?(ref, " as ") or String.contains?(ref, " AS ") ->
        {:error, :schema,
         "a column reference has no alias (got #{inspect(String.slice(ref, 0, 40))}); write the column name alone " <>
           "(json key: column.key) — only aggregates take as: {\"fn\": \"count\", \"as\": \"n\"}"}

      true ->
        column_ref_segments(ref, tables, default)
    end
  end

  def column_ref(ref, _, _),
    do: {:error, :schema, "column must be a string, got #{inspect(ref) |> String.slice(0, 60)}"}

  defp json_hint(ref) do
    case Regex.run(~r/\A\s*([a-z][a-z0-9_]*)\s*->>?\s*'?([a-z][a-z0-9_]*)'?/, ref) do
      [_, col, key] -> col <> "." <> key
      _ -> "params.label"
    end
  end

  defp column_ref_segments(ref, tables, default) do
    case String.split(ref, ".", parts: 2) do
      [t, c] ->
        with {:ok, t} <- identifier(t, "table"),
             {:ok, c} <- identifier(c, "column") do
          case in_scope(t, tables) do
            {:ok, tab} ->
              with {:ok, col} <- find_col(tab, c, t), do: {:ok, {t, col}}

            {:error, :schema, _} = not_a_table ->
              json_key_ref(t, c, tables, default, not_a_table)
          end
        end

      [c] ->
        with {:ok, c} <- identifier(c, "column") do
          holders =
            tables
            |> Enum.filter(fn {_t, tab} -> Enum.any?(tab.columns, &(&1.name == c)) end)
            |> Enum.map(&elem(&1, 0))

          case holders do
            [t] ->
              {:ok, {t, Enum.find(Map.fetch!(tables, t).columns, &(&1.name == c))}}

            [] when map_size(tables) == 1 ->
              with {:ok, col} <- find_col(Map.fetch!(tables, default), c, default),
                   do: {:ok, {default, col}}

            [] ->
              {:error, :schema,
               "column #{inspect(c)} is in none of #{tables |> Map.keys() |> Enum.sort() |> inspect()}"}

            many ->
              {:error, :schema,
               "column #{inspect(c)} is ambiguous (#{Enum.join(Enum.sort(many), ", ")}); qualify it as table.column"}
          end
        end
    end
  end

  defp in_scope(t, tables) do
    case Map.fetch(tables, t) do
      {:ok, tab} ->
        {:ok, tab}

      :error ->
        {:error, :schema,
         "table #{inspect(t)} is not in this query (#{tables |> Map.keys() |> Enum.sort() |> inspect()})"}
    end
  end

  defp json_key_ref(c, key, tables, default, not_a_table) do
    holders =
      tables
      |> Enum.filter(fn {_t, tab} ->
        Enum.any?(tab.columns, &(&1.name == c and &1.type in ["json", "jsonb"]))
      end)
      |> Enum.map(&elem(&1, 0))

    case holders do
      [t] ->
        col = Enum.find(Map.fetch!(tables, t).columns, &(&1.name == c))
        {:ok, {t, %{col | name: {c, key}, type: "text"}}}

      [] ->
        if Map.has_key?(tables, default) and
             Enum.any?(Map.fetch!(tables, default).columns, &(&1.name == c)) do
          {:error, :schema,
           "#{inspect(c)} is a #{Enum.find(Map.fetch!(tables, default).columns, &(&1.name == c)).type} column, not json; " <>
             "only a json column can be read by key as #{c}.#{key}"}
        else
          not_a_table
        end

      many ->
        {:error, :schema,
         "json column #{inspect(c)} is ambiguous (#{Enum.join(Enum.sort(many), ", ")}); qualify it as table.column — by-key reads of a joined table's json column are not supported"}
    end
  end

  def out_name({c, key}), do: c <> "_" <> key
  def out_name(c) when is_binary(c), do: c

  defp find_col(tab, c, t) do
    case Enum.find(tab.columns, &(&1.name == c)) do
      nil ->
        {:error, :schema,
         "table #{inspect(t)} has no column #{inspect(c)}; it has #{tab.columns |> Enum.map(& &1.name) |> inspect()}"}

      col ->
        {:ok, col}
    end
  end

  @spec query(term(), catalog()) :: {:ok, map()} | {:error, :schema, String.t()}
  def query(%{} = q, catalog) when is_map(catalog) do
    with {:ok, table} <- identifier(get(q, "table"), "table"),
         {:ok, _} <- table_in_catalog(table, catalog),
         {:ok, join} <- join(get(q, "join"), table, catalog),
         tables = scope(table, join, catalog),
         {:ok, select} <- select(get(q, "select"), tables, table),
         {:ok, where} <- where(get(q, "where"), tables, table),
         {:ok, group_by} <- group_by(get(q, "group_by"), tables, table, select),
         {:ok, order_by} <- order_by(get(q, "order_by"), tables, table, select),
         {:ok, limit} <- limit(get(q, "limit")),
         {:ok, offset} <- offset(get(q, "offset")) do
      {:ok,
       %{
         table: table,
         join: join,
         select: select,
         where: where,
         group_by: group_by,
         order_by: order_by,
         limit: limit,
         offset: offset
       }}
    end
  end

  def query(_, _), do: {:error, :schema, "query must be a map with at least table"}

  defp table_in_catalog(table, catalog) do
    case Map.fetch(catalog, table) do
      {:ok, tab} ->
        {:ok, tab}

      :error ->
        {:error, :schema,
         "no table #{inspect(table)} in this store; it has #{catalog |> Map.keys() |> Enum.sort() |> inspect()}"}
    end
  end

  defp join(nil, _table, _catalog), do: {:ok, nil}

  defp join(%{} = j, table, catalog) do
    type =
      j
      |> get("type")
      |> to_s()
      |> String.downcase()
      |> then(&if(&1 == "", do: "inner", else: &1))

    with {:ok, other} <- identifier(get(j, "table"), "join table"),
         {:ok, _} <- table_in_catalog(other, catalog),
         :ok <-
           if(other == table, do: {:error, :schema, "cannot join a table to itself"}, else: :ok),
         :ok <-
           if(type in @join_types,
             do: :ok,
             else: {:error, :schema, "join type must be inner or left"}
           ),
         {:ok, {l, r}} <- join_on(get(j, "on"), table, other, catalog) do
      {:ok, %{table: other, type: type, on: {l, r}}}
    end
  end

  defp join(other, _, _),
    do:
      {:error, :schema,
       "join must be a map with table, on: [left_column, right_column] and optional type, got #{inspect(other) |> String.slice(0, 60)}"}

  defp join_on([l, r], table, other, catalog) when is_binary(l) and is_binary(r) do
    scope = %{table => Map.fetch!(catalog, table), other => Map.fetch!(catalog, other)}

    with {:ok, {lt, lc}} <- column_ref(qualify(l, table), scope, table),
         {:ok, {rt, rc}} <- column_ref(qualify(r, other), scope, other) do
      cond do
        lt != table ->
          {:error, :schema, "join on: the first column must belong to #{inspect(table)}"}

        rt != other ->
          {:error, :schema, "join on: the second column must belong to #{inspect(other)}"}

        lc.type != rc.type ->
          {:error, :schema,
           "join on: #{lc.name} is #{lc.type} and #{rc.name} is #{rc.type}; join columns must share a type"}

        true ->
          {:ok, {lc.name, rc.name}}
      end
    end
  end

  defp join_on(_, _, _, _), do: {:error, :schema, "join on must be [left_column, right_column]"}

  defp qualify(ref, table), do: if(String.contains?(ref, "."), do: ref, else: table <> "." <> ref)

  defp scope(table, nil, catalog), do: %{table => Map.fetch!(catalog, table)}

  defp scope(table, %{table: other}, catalog),
    do: %{table => Map.fetch!(catalog, table), other => Map.fetch!(catalog, other)}

  defp select(nil, tables, default), do: {:ok, all_columns(tables, default)}
  defp select([], tables, default), do: {:ok, all_columns(tables, default)}

  defp select(list, tables, default) when is_list(list) do
    if length(list) > @max_select do
      {:error, :schema, "at most #{@max_select} select entries"}
    else
      with {:ok, items} <- map_ok(list, &select_item(&1, tables, default)) do
        aliases = Enum.map(items, & &1.as)

        case aliases -- Enum.uniq(aliases) do
          [] ->
            {:ok, items}

          dups ->
            {:error, :schema,
             "duplicate output names #{inspect(Enum.uniq(dups))}; use as: to alias"}
        end
      end
    end
  end

  defp select(other, _, _),
    do:
      {:error, :schema,
       "select must be a list of column names and/or aggregate maps, got #{inspect(other) |> String.slice(0, 60)}"}

  defp all_columns(tables, default) do
    tables
    |> Enum.sort_by(fn {t, _} -> if(t == default, do: 0, else: 1) end)
    |> Enum.flat_map(fn {t, tab} ->
      Enum.map(tab.columns, fn col ->
        as = if map_size(tables) == 1, do: col.name, else: "#{t}.#{col.name}"
        %{kind: :column, column: {t, col.name}, as: as}
      end)
    end)
  end

  defp select_item(ref, tables, default) when is_binary(ref) do
    cond do
      String.contains?(ref, "(") ->
        {:error, :schema,
         "a select entry is a column name, not SQL text (got #{inspect(String.slice(ref, 0, 40))}); " <>
           "aggregates are maps: {\"fn\": \"count\", \"as\": \"n\"} or {\"fn\": \"avg\", \"column\": \"duration_ms\", \"as\": \"mean_duration_ms\"}"}

      true ->
        with {:ok, {t, col}} <- column_ref(ref, tables, default) do
          name = out_name(col.name)
          as = if map_size(tables) == 1, do: name, else: "#{t}.#{name}"
          {:ok, %{kind: :column, column: {t, col.name}, as: as}}
        end
    end
  end

  defp select_item(%{} = agg, tables, default) do
    fun = agg |> get("fn") |> to_s() |> String.downcase()

    cond do
      fun not in @aggregates ->
        {:error, :schema,
         "fn must be one of #{Enum.join(@aggregates, " | ")}, got #{inspect(fun)}"}

      fun == "count" and is_nil(get(agg, "column")) ->
        with {:ok, as} <- alias_name(get(agg, "as"), "count") do
          {:ok, %{kind: :aggregate, fn: "count", column: nil, as: as}}
        end

      true ->
        with {:ok, {t, col}} <- column_ref(get(agg, "column"), tables, default),
             :ok <- aggregate_type(fun, col),
             {:ok, as} <- alias_name(get(agg, "as"), "#{fun}_#{out_name(col.name)}") do
          {:ok, %{kind: :aggregate, fn: fun, column: {t, col.name}, as: as}}
        end
    end
  end

  defp select_item(other, _, _),
    do:
      {:error, :schema,
       "a select entry is a column name or an aggregate map {fn, column, as}, got #{inspect(other) |> String.slice(0, 60)}"}

  defp aggregate_type(fun, %{type: t, name: n})
       when fun in ["sum", "avg"] and t not in ["integer", "float"],
       do:
         {:error, :schema,
          "#{fun} needs a numeric column; #{out_name(n)} is #{t}" <>
            if(is_tuple(n), do: " (a json key is read as text)", else: "")}

  defp aggregate_type(_, _), do: :ok

  defp alias_name(nil, default), do: {:ok, default}
  defp alias_name(as, _), do: identifier(as, "as")

  defp group_by(empty, _, _, select) when empty in [nil, []] do
    plain = select |> Enum.filter(&(&1.kind == :column)) |> Enum.map(& &1.as)

    if plain != [] and Enum.any?(select, &(&1.kind == :aggregate)),
      do:
        {:error, :schema,
         "selected columns #{inspect(plain)} must appear in group_by or be aggregated"},
      else: {:ok, []}
  end

  defp group_by(list, tables, default, select) when is_list(list) do
    with {:ok, refs} <- map_ok(list, &column_ref(&1, tables, default)) do
      cols = Enum.map(refs, fn {t, col} -> {t, col.name} end)

      ungrouped =
        select
        |> Enum.filter(&(&1.kind == :column and &1.column not in cols))
        |> Enum.map(& &1.as)

      if ungrouped == [],
        do: {:ok, cols},
        else:
          {:error, :schema,
           "selected columns #{inspect(ungrouped)} must appear in group_by or be aggregated"}
    end
  end

  defp group_by(other, _, _, _),
    do:
      {:error, :schema,
       "group_by must be a list of column names, got #{inspect(other) |> String.slice(0, 60)}"}

  defp order_by(nil, _, _, _), do: {:ok, []}
  defp order_by([], _, _, _), do: {:ok, []}

  defp order_by(list, tables, default, select) when is_list(list) do
    map_ok(list, fn
      "-" <> ref ->
        order_ref(ref, "desc", tables, default, select)

      ref when is_binary(ref) ->
        order_ref(ref, "asc", tables, default, select)

      %{} = m ->
        order_ref(
          get(m, "column"),
          m
          |> get("dir")
          |> to_s()
          |> String.downcase()
          |> then(&if(&1 == "", do: "asc", else: &1)),
          tables,
          default,
          select
        )

      other ->
        {:error, :schema,
         "order_by entries are column names (\"-col\" for desc) or {column, dir} maps, got #{inspect(other) |> String.slice(0, 60)}"}
    end)
  end

  defp order_by(other, _, _, _),
    do: {:error, :schema, "order_by must be a list, got #{inspect(other) |> String.slice(0, 60)}"}

  defp order_ref(ref, dir, tables, default, select) do
    cond do
      dir not in @directions ->
        {:error, :schema, "dir must be asc or desc"}

      is_binary(ref) and Enum.any?(select, &(&1.as == ref)) ->
        {:ok, %{alias: ref, dir: dir}}

      true ->
        with {:ok, {t, col}} <- column_ref(ref, tables, default) do
          case Enum.find(select, &(&1.kind == :column and &1.column == {t, col.name})) do
            %{as: as} -> {:ok, %{alias: as, dir: dir}}
            nil -> {:ok, %{column: {t, col.name}, dir: dir}}
          end
        end
    end
  end

  defp limit(nil), do: {:ok, @default_limit}

  defp limit(n) do
    case to_int(n) do
      {:ok, i} when i >= 1 and i <= @max_limit -> {:ok, i}
      {:ok, i} when i > @max_limit -> {:ok, @max_limit}
      _ -> {:error, :schema, "limit must be an integer 1..#{@max_limit}"}
    end
  end

  defp offset(nil), do: {:ok, 0}

  defp offset(n) do
    case to_int(n) do
      {:ok, i} when i >= 0 and i <= 1_000_000 -> {:ok, i}
      _ -> {:error, :schema, "offset must be an integer 0..1000000"}
    end
  end

  @spec set_values(term(), %{columns: [column()], primary_key: String.t() | nil}) ::
          {:ok, [{String.t(), term()}]} | {:error, :schema, String.t()}
  def set_values(%{} = set, %{columns: cols} = tab) when map_size(set) > 0 do
    by_name = Map.new(cols, &{&1.name, &1})
    pk = Map.get(tab, :primary_key) || "id"

    set
    |> Enum.sort_by(&elem(&1, 0))
    |> map_ok(fn {k, v} ->
      cond do
        not is_binary(k) -> {:error, :schema, "set keys must be column names"}
        k == pk -> {:error, :schema, "cannot update the primary key column #{inspect(k)}"}
        not Map.has_key?(by_name, k) -> {:error, :schema, "unknown column #{inspect(k)}"}
        true -> with({:ok, cast} <- cast(v, Map.fetch!(by_name, k)), do: {:ok, {k, cast}})
      end
    end)
  end

  def set_values(_, _), do: {:error, :schema, "set must be a non-empty map of column => value"}

  @doc false
  def get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, safe_atom(key)))
  def get(_, _), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__no_such_key__
  end

  defp bool(nil, default), do: default
  defp bool(b, _) when is_boolean(b), do: b
  defp bool("true", _), do: true
  defp bool("false", _), do: false
  defp bool(_, default), do: default

  defp to_s(nil), do: ""
  defp to_s(v) when is_binary(v), do: String.trim(v)
  defp to_s(v), do: v |> to_string() |> String.trim()

  defp to_int(i) when is_integer(i), do: {:ok, i}
  defp to_int(f) when is_float(f) and f == trunc(f), do: {:ok, trunc(f)}

  defp to_int(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {i, ""} -> {:ok, i}
      _ -> :error
    end
  end

  defp to_int(_), do: :error

  @doc false
  def map_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, _, _} = e -> {:halt, e}
        {:error, reason} -> {:halt, {:error, :schema, to_string(reason)}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end
end
