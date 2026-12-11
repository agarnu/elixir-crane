# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.IsolationTest do
  @moduledoc false
  use ExUnit.Case, async: false
  @moduletag :db

  alias Crane.DataRepo
  alias Crane.Repo

  @probe_schema "ds_isolation_probe"

  setup_all do
    assert Crane.DataStore.available?(),
           "Crane.DataRepo must be running: bootstrap failed or no DATABASE_URL"

    Repo.query!("CREATE SCHEMA IF NOT EXISTS eventstore")

    Repo.query!(
      "CREATE TABLE IF NOT EXISTS eventstore.events (event_id serial PRIMARY KEY, data jsonb)"
    )

    Repo.query!(
      "INSERT INTO eventstore.events (data) SELECT '{\"probe\": true}'::jsonb WHERE NOT EXISTS (SELECT 1 FROM eventstore.events)"
    )

    Repo.query!(
      "CREATE TABLE IF NOT EXISTS public.isolation_probe_chunks (id serial PRIMARY KEY, body text)"
    )

    Repo.query!("INSERT INTO public.isolation_probe_chunks (body) VALUES ('chunk')")
    Repo.query!("DROP SCHEMA IF EXISTS #{@probe_schema} CASCADE")

    Repo.query!(
      "CREATE SCHEMA #{@probe_schema} AUTHORIZATION #{Crane.DataStore.Bootstrap.role()}"
    )

    on_exit(fn ->
      Repo.query!("DROP SCHEMA IF EXISTS #{@probe_schema} CASCADE")
      Repo.query!("DROP TABLE IF EXISTS public.isolation_probe_chunks")
    end)

    :ok
  end

  defp as_data(sql, params \\ []) do
    DataRepo.query(sql, params)
  end

  defp denied?(result) do
    case result do
      {:error, %Postgrex.Error{postgres: %{code: code}}} ->
        code in [
          :insufficient_privilege,
          :invalid_schema_name,
          :undefined_table,
          :undefined_function
        ]

      _ ->
        false
    end
  end

  test "the connection really is the least-privilege role" do
    role = Crane.DataStore.Bootstrap.role()

    assert {:ok, %{rows: [[^role, false, false, false, false]]}} =
             as_data(
               "SELECT current_user, r.rolsuper, r.rolcreatedb, r.rolcreaterole, r.rolbypassrls FROM pg_roles r WHERE r.rolname = current_user"
             )

    assert {:ok, %{rows: [["5s", ~s("")]]}} =
             as_data(
               "SELECT current_setting('statement_timeout'), current_setting('search_path')"
             )
  end

  test "positive control: inside its own schema the role has full DDL/DML" do
    assert {:ok, _} =
             as_data(~s(CREATE TABLE "#{@probe_schema}"."t" \(id serial PRIMARY KEY, name text\)))

    assert {:ok, %{num_rows: 1}} =
             as_data(~s(INSERT INTO "#{@probe_schema}"."t" \(name\) VALUES \($1\)), ["ok"])

    assert {:ok, %{rows: [[1, "ok"]]}} = as_data(~s(SELECT id, name FROM "#{@probe_schema}"."t"))
    assert {:ok, _} = as_data(~s(DROP TABLE "#{@probe_schema}"."t"))
  end

  test "cannot read the event store" do
    r = as_data("SELECT count(*) FROM eventstore.events")
    assert denied?(r), inspect(r)
    assert {:error, %Postgrex.Error{postgres: %{message: msg}}} = r
    assert msg =~ "permission denied for schema eventstore"
  end

  test "cannot write the event store" do
    assert denied?(as_data("INSERT INTO eventstore.events (data) VALUES ('{}')"))
    assert denied?(as_data("DELETE FROM eventstore.events"))
  end

  test "cannot read or create in public" do
    assert denied?(as_data("SELECT count(*) FROM public.isolation_probe_chunks"))
    assert denied?(as_data("CREATE TABLE public.probe_evil (x int)"))
  end

  test "cannot create a schema, drop one it does not own, or alter the database" do
    assert denied?(as_data("CREATE SCHEMA probe_evil"))
    r = as_data("DROP SCHEMA eventstore CASCADE")
    assert match?({:error, %Postgrex.Error{}}, r)

    assert match?(
             {:error, %Postgrex.Error{}},
             as_data("ALTER DATABASE #{db_name()} SET statement_timeout = 0")
           )
  end

  test "cannot reach the server's files, COPY to a file, or import a large object" do
    assert denied?(as_data("SELECT pg_read_file('/etc/passwd')"))
    r = as_data(~s(COPY \(SELECT 1\) TO '/tmp/probe'))

    assert match?({:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}}, r),
           inspect(r)

    assert denied?(as_data("SELECT lo_import('/etc/passwd')"))
  end

  test "cannot escalate: no superuser, no SET ROLE, no reading the password catalog" do
    assert match?(
             {:error, %Postgrex.Error{}},
             as_data("ALTER ROLE #{Crane.DataStore.Bootstrap.role()} SUPERUSER")
           )

    assert match?({:error, %Postgrex.Error{}}, as_data("SET ROLE crane"))
    assert denied?(as_data("SELECT rolpassword FROM pg_authid LIMIT 1"))

    assert match?(
             {:error, %Postgrex.Error{}},
             as_data("GRANT ALL ON SCHEMA eventstore TO #{Crane.DataStore.Bootstrap.role()}")
           )
  end

  test "a long statement is cancelled by the role's timeout" do
    r = as_data("SELECT pg_sleep(7)")
    assert {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}} = r
  end

  test "information_schema shows the role only its own tables" do
    assert {:ok, %{rows: rows}} =
             as_data(
               "SELECT table_schema FROM information_schema.tables WHERE table_schema IN ('eventstore', 'public')"
             )

    assert rows == []
  end

  test "known residual: a role may raise its own timeout — which is why no model SQL reaches it" do
    {:ok, setting} =
      DataRepo.transaction(fn ->
        DataRepo.query!("SET LOCAL statement_timeout = 0")
        DataRepo.query!("SELECT current_setting('statement_timeout')").rows |> hd() |> hd()
      end)

    assert setting == "0"
    assert {:ok, %{rows: [["5s"]]}} = as_data("SELECT current_setting('statement_timeout')")
  end

  defp db_name, do: Repo.config() |> Keyword.get(:database)
end
