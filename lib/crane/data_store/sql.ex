# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.SQL do
  @moduledoc """
  Builds parameterized SQL text and ordered parameter lists for the data store. It renders DDL
  for creating and altering tables and indexes, and DML for inserts, updates, deletes, and
  selects with optional joins, grouping, ordering, and limit/offset. Identifiers are
  double-quoted, and values are passed as numbered placeholders rather than interpolated. The
  module only produces statements and does not execute them. It also provides queries for
  reading column catalog information and table sizes.
  - q/1 quotes an identifier or a JSON key path
  - create_table/2 and alter_table/3 render table and index DDL
  - insert/4, update/4, and delete/3 render write statements with bound parameters
  - select/2 renders a query with joins, aggregates, filters, and ordering
  - catalog_sql/0 and size_sql/0 return introspection queries
  """

  alias Crane.DataStore.Spec

  @type rendered :: {String.t(), [term()]}

  @ops %{
    "=" => "=",
    "!=" => "<>",
    ">" => ">",
    ">=" => ">=",
    "<" => "<",
    "<=" => "<=",
    "like" => "LIKE",
    "ilike" => "ILIKE"
  }

  @spec q(String.t()) :: String.t()
  def q(ident) when is_binary(ident), do: ~s(") <> ident <> ~s(")

  def q({column, key}) when is_binary(column) and is_binary(key),
    do: q(column) <> "->>'" <> key <> "'"

  @spec qt(String.t(), String.t()) :: String.t()
  def qt(schema, table), do: q(schema) <> "." <> q(table)

  @spec create_table(String.t(), Spec.table_spec()) :: [String.t()]
  def create_table(schema, %{name: name, columns: cols, primary_key: pk, indexes: ixs}) do
    id_col = if pk, do: [], else: [~s("id" bigserial PRIMARY KEY)]

    col_defs =
      Enum.map(cols, fn c ->
        parts = [q(c.name), Spec.pg_type(c.type)]
        parts = if c.name == pk, do: parts ++ ["PRIMARY KEY"], else: parts
        parts = if c.nullable or c.name == pk, do: parts, else: parts ++ ["NOT NULL"]
        parts = if c.unique and c.name != pk, do: parts ++ ["UNIQUE"], else: parts
        Enum.join(parts, " ")
      end)

    create = "CREATE TABLE #{qt(schema, name)} (" <> Enum.join(id_col ++ col_defs, ", ") <> ")"
    [create | Enum.map(ixs, &create_index(schema, name, &1))]
  end

  @spec create_index(String.t(), String.t(), String.t()) :: String.t()
  def create_index(schema, table, column),
    do: "CREATE INDEX #{q("#{table}_#{column}_idx")} ON #{qt(schema, table)} (#{q(column)})"

  @spec alter_table(String.t(), String.t(), map()) :: [String.t()]
  def alter_table(schema, table, %{add_columns: adds, drop_columns: drops, add_indexes: ixs}) do
    add_stmts =
      Enum.map(adds, fn c ->
        parts = ["ALTER TABLE #{qt(schema, table)} ADD COLUMN", q(c.name), Spec.pg_type(c.type)]
        parts = if c.unique, do: parts ++ ["UNIQUE"], else: parts
        Enum.join(parts, " ")
      end)

    drop_stmts = Enum.map(drops, &"ALTER TABLE #{qt(schema, table)} DROP COLUMN #{q(&1)}")
    ix_stmts = Enum.map(ixs, &create_index(schema, table, &1))
    add_stmts ++ drop_stmts ++ ix_stmts
  end

  @spec drop_table(String.t(), String.t()) :: String.t()
  def drop_table(schema, table), do: "DROP TABLE #{qt(schema, table)}"

  @spec insert(
          String.t(),
          String.t(),
          %{columns: [String.t()], values: [[term()]]},
          String.t() | nil
        ) :: rendered()
  def insert(schema, table, %{columns: cols, values: rows}, pk) do
    width = length(cols)

    {tuples, params, _} =
      Enum.reduce(rows, {[], [], 1}, fn row, {tuples, params, n} ->
        placeholders = Enum.map_join(0..(width - 1), ", ", &"$#{n + &1}")
        {["(" <> placeholders <> ")" | tuples], Enum.reverse(row) ++ params, n + width}
      end)

    sql =
      "INSERT INTO #{qt(schema, table)} (" <>
        Enum.map_join(cols, ", ", &q/1) <>
        ") values " <> Enum.join(Enum.reverse(tuples), ", ") <> " RETURNING #{q(pk || "id")}"

    {sql, Enum.reverse(params)}
  end

  @spec update(String.t(), String.t(), [{String.t(), term()}], [map()]) :: rendered()
  def update(schema, table, sets, where) do
    {set_sql, params, n} =
      Enum.reduce(sets, {[], [], 1}, fn {col, v}, {acc, params, n} ->
        {[q(col) <> " = $#{n}" | acc], [v | params], n + 1}
      end)

    {where_sql, where_params, _} = where_clause(where, n, false)

    {"UPDATE #{qt(schema, table)} SET " <> Enum.join(Enum.reverse(set_sql), ", ") <> where_sql,
     Enum.reverse(params) ++ where_params}
  end

  @spec delete(String.t(), String.t(), [map()]) :: rendered()
  def delete(schema, table, where) do
    {where_sql, params, _} = where_clause(where, 1, false)
    {"DELETE FROM #{qt(schema, table)}" <> where_sql, params}
  end

  @spec select(String.t(), map()) :: rendered()
  def select(schema, %{table: table} = query) do
    qualified? = query.join != nil

    select_sql =
      Enum.map_join(query.select, ", ", fn
        %{kind: :column, column: {t, c}, as: as} ->
          expr = col(t, c)
          if as == c and not qualified?, do: expr, else: expr <> " AS " <> q(as)

        %{kind: :aggregate, fn: "count", column: nil, as: as} ->
          "count(*) AS " <> q(as)

        %{kind: :aggregate, fn: f, column: {t, c}, as: as} ->
          "#{f}(#{col(t, c)}) AS " <> q(as)
      end)

    from_sql = " FROM " <> qt(schema, table) <> " AS " <> q(table)

    join_sql =
      case query.join do
        nil ->
          ""

        %{table: other, type: type, on: {l, r}} ->
          kw = if type == "left", do: "LEFT JOIN", else: "INNER JOIN"
          " #{kw} #{qt(schema, other)} AS #{q(other)} ON #{col(table, l)} = #{col(other, r)}"
      end

    {where_sql, params, n} = where_clause(query.where, 1, true)

    group_sql =
      case query.group_by do
        [] -> ""
        cols -> " GROUP BY " <> Enum.map_join(cols, ", ", fn {t, c} -> col(t, c) end)
      end

    order_sql =
      case query.order_by do
        [] ->
          ""

        items ->
          " ORDER BY " <>
            Enum.map_join(items, ", ", fn
              %{alias: a, dir: d} -> q(a) <> " " <> String.upcase(d)
              %{column: {t, c}, dir: d} -> col(t, c) <> " " <> String.upcase(d)
            end)
      end

    limit_sql = " LIMIT $#{n} OFFSET $#{n + 1}"

    {"SELECT " <>
       select_sql <> from_sql <> join_sql <> where_sql <> group_sql <> order_sql <> limit_sql,
     params ++ [query.limit, query.offset]}
  end

  defp col(t, {c, key}), do: q(t) <> "." <> q(c) <> "->>'" <> key <> "'"
  defp col(t, c), do: q(t) <> "." <> q(c)
  defp where_clause([], n, _), do: {"", [], n}

  defp where_clause(conds, n, qualified?) do
    {parts, params, n} =
      Enum.reduce(conds, {[], [], n}, fn %{column: {t, c}, op: op, value: v},
                                         {parts, params, n} ->
        ref = if qualified?, do: col(t, c), else: q(c)

        case op do
          "is_null" ->
            {[ref <> " IS NULL" | parts], params, n}

          "not_null" ->
            {[ref <> " IS NOT NULL" | parts], params, n}

          "in" ->
            {[ref <> " = ANY($#{n})" | parts], [v | params], n + 1}

          "not_in" ->
            {["NOT (" <> ref <> " = ANY($#{n}))" | parts], [v | params], n + 1}

          other ->
            {[ref <> " " <> Map.fetch!(@ops, other) <> " $#{n}" | parts], [v | params], n + 1}
        end
      end)

    {" WHERE " <> Enum.join(Enum.reverse(parts), " AND "), Enum.reverse(params), n}
  end

  def catalog_sql do
    """
    SELECT c.table_name, c.column_name, c.data_type, c.is_nullable,
           EXISTS (SELECT 1 FROM information_schema.table_constraints tc
                   JOIN information_schema.key_column_usage k
                     ON k.constraint_name = tc.constraint_name AND k.table_schema = tc.table_schema
                   WHERE tc.table_schema = c.table_schema AND tc.table_name = c.table_name
                     AND k.column_name = c.column_name AND tc.constraint_type = 'PRIMARY KEY') AS is_pk
    FROM information_schema.columns c
    WHERE c.table_schema = $1
    ORDER BY c.table_name, c.ordinal_position
    """
  end

  def count_sql(schema, table), do: "SELECT count(*) FROM #{qt(schema, table)}"

  def size_sql do
    """
    SELECT COALESCE(sum(pg_total_relation_size(c.oid)), 0)::bigint
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = $1 AND c.relkind IN ('r', 'p')
    """
  end
end
