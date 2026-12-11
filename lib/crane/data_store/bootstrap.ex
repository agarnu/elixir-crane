# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.Bootstrap do
  @moduledoc """
  Provisions the restricted database role that data stores connect with on each boot. It
  checks that Crane.Repo is running, then in one transaction creates the crane_data login role
  if needed, removes superuser and related attributes, sets a fresh random password, limits
  connections and session timeouts, empties the search path, and revokes public schema and
  database create rights. On success the role's connection options are kept in persistent term
  storage. On failure the module logs an error and data stores are unavailable for that boot.

  - credentials/0 returns the stored connection options or :error
  - ready?/0 reports whether credentials are available
  - run/0 performs provisioning and returns {:ok, :ready} or {:error, reason}
  - statement_timeout_ms/0 returns the configured statement timeout
  """

  require Logger

  @role "crane_data"
  @connection_limit 8
  @statement_timeout_ms 5_000
  @lock_timeout_ms 2_000
  @idle_txn_timeout_ms 15_000
  @temp_file_limit_kb 65_536
  @term {__MODULE__, :credentials}

  def role, do: @role
  def statement_timeout_ms, do: @statement_timeout_ms

  def child_spec(_opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, []}, restart: :transient, type: :worker}
  end

  def start_link do
    run()
    :ignore
  end

  @spec credentials() :: {:ok, keyword()} | :error
  def credentials do
    case :persistent_term.get(@term, nil) do
      nil -> :error
      creds -> {:ok, creds}
    end
  end

  def ready?, do: credentials() != :error

  @doc false
  def forget, do: :persistent_term.erase(@term)

  @spec run() :: {:ok, :ready} | {:error, term()}
  def run do
    if Process.whereis(Crane.Repo) == nil do
      Logger.warning("[data_store] Crane.Repo is not running — data stores unavailable this boot")
      {:error, :no_repo}
    else
      password = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)

      try do
        Crane.Repo.transaction(fn ->
          Enum.each(statements(password), &Crane.Repo.query!/1)
        end)

        base = Crane.Repo.config()

        creds =
          [
            hostname: Keyword.get(base, :hostname),
            port: Keyword.get(base, :port),
            database: Keyword.get(base, :database),
            username: @role,
            password: password
          ]
          |> Keyword.merge(
            Keyword.take(base, [:ssl, :ssl_opts, :socket_dir, :socket, :parameters])
          )
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)

        :persistent_term.put(@term, creds)

        Logger.info(
          "[data_store] role #{@role} ready (rekeyed for this boot; statement_timeout #{@statement_timeout_ms}ms)"
        )

        {:ok, :ready}
      rescue
        e ->
          Logger.error(
            "[data_store] bootstrap failed — data stores unavailable this boot: #{Exception.message(e) |> String.slice(0, 300)}"
          )

          {:error, e}
      catch
        :exit, reason ->
          Logger.error(
            "[data_store] bootstrap exited — data stores unavailable this boot: #{inspect(reason) |> String.slice(0, 300)}"
          )

          {:error, reason}
      end
    end
  end

  @doc false
  def statements(password) do
    unless Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, password),
      do: raise(ArgumentError, "password alphabet")

    [
      """
      DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}') THEN
          CREATE ROLE #{@role} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
        END IF;
      END $$
      """,
      attribute_statement(),
      "ALTER ROLE #{@role} WITH LOGIN NOCREATEROLE NOINHERIT " <>
        "CONNECTION LIMIT #{@connection_limit} PASSWORD '#{password}'",
      membership_statement(),
      "ALTER ROLE #{@role} SET statement_timeout = '#{@statement_timeout_ms}ms'",
      "ALTER ROLE #{@role} SET lock_timeout = '#{@lock_timeout_ms}ms'",
      "ALTER ROLE #{@role} SET idle_in_transaction_session_timeout = '#{@idle_txn_timeout_ms}ms'",
      "ALTER ROLE #{@role} SET temp_file_limit = '#{@temp_file_limit_kb}kB'",
      "ALTER ROLE #{@role} SET search_path = ''",
      "REVOKE ALL ON SCHEMA public FROM #{@role}",
      "REVOKE CREATE ON DATABASE \"#{database_name()}\" FROM #{@role}"
    ]
  end

  defp attribute_statement do
    """
    DO $$ BEGIN
      IF (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        ALTER ROLE #{@role} WITH NOSUPERUSER NOCREATEDB NOBYPASSRLS NOREPLICATION;
      ELSIF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}'
                      AND (rolsuper OR rolcreatedb OR rolbypassrls OR rolreplication)) THEN
        RAISE EXCEPTION '#{@role} carries SUPERUSER, CREATEDB, BYPASSRLS or REPLICATION and % cannot clear it', current_user;
      END IF;
    END $$
    """
  end

  defp membership_statement do
    """
    DO $$ BEGIN
      IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        GRANT #{@role} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE;
      END IF;
    END $$
    """
  end

  defp database_name do
    Crane.Repo.config() |> Keyword.get(:database, "crane_events") |> String.replace("\"", "")
  end
end
