# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.StoreTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Rescue.{Profile, Store}

  @var "CRANE_RESCUE_STORE_TEST_URL"

  defp profile(over \\ %{}) do
    Profile.defaults()
    |> Map.merge(%{"store_repo" => "Crane.RescueStoreTest.NoRepo", "store_url_env" => @var})
    |> Map.merge(over)
  end

  defp put_os_env(name, value) do
    prev = System.get_env(name)
    System.put_env(name, value)
    on_exit(fn -> if prev, do: System.put_env(name, prev), else: System.delete_env(name) end)
  end

  defp unset_os_env(name) do
    prev = System.get_env(name)
    System.delete_env(name)
    on_exit(fn -> if prev, do: System.put_env(name, prev) end)
  end

  defp closed_port do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(sock)
    :ok = :gen_tcp.close(sock)
    port
  end

  describe "from_url/1" do
    test "with a port" do
      assert {:ok, opts} = Store.from_url("postgres://u:p@db.example.org:6543/events")
      assert opts[:hostname] == "db.example.org"
      assert opts[:port] == 6543
      assert opts[:database] == "events"
      assert opts[:username] == "u"
      assert opts[:password] == "p"
    end

    test "without a port defaults to 5432; without userinfo has no credentials" do
      assert {:ok, opts} = Store.from_url("postgres://db.example.org/events")
      assert opts[:port] == 5432
      refute Keyword.has_key?(opts, :username)
      refute Keyword.has_key?(opts, :password)
    end

    test "a percent-encoded password is decoded" do
      assert {:ok, opts} = Store.from_url("postgres://u:p%40ss%2Fw%3Ard@h/db")
      assert opts[:password] == "p@ss/w:rd"
    end

    test "a URL with no database (or no host) is an error" do
      assert {:error, :unparseable_store_url} = Store.from_url("postgres://u:p@h")
      assert {:error, :unparseable_store_url} = Store.from_url("postgres://u:p@h/")
      assert {:error, :unparseable_store_url} = Store.from_url("not a url")
    end
  end

  describe "schema/1" do
    test "rejects an injection-shaped name, accepts a plain one" do
      bad =
        profile(%{
          "store_schema_from" => "Crane.RescueStoreTest.NoStore",
          "store_schema" => "evil; drop"
        })

      assert {:error, {:bad_schema_name, "evil; drop"}} = Store.schema(bad)

      good =
        profile(%{
          "store_schema_from" => "Crane.RescueStoreTest.NoStore",
          "store_schema" => "my_schema"
        })

      assert {:ok, "my_schema"} = Store.schema(good)

      none = profile(%{"store_schema_from" => "Crane.RescueStoreTest.NoStore"})
      assert {:ok, "public"} = Store.schema(none)
    end
  end

  describe "collect/2" do
    test "no URL configured: reachable false, configured false" do
      unset_os_env(@var)
      assert {:error, :not_configured} = Store.conn_opts(profile())
      assert %{reachable: false, configured: false} = Store.collect(profile(), %{})
    end

    test "a URL on a closed loopback port: reachable false with a tcp reason" do
      port = closed_port()
      put_os_env(@var, "postgres://u:pw-for-test@127.0.0.1:#{port}/db")
      assert {:ok, conn} = Store.conn_opts(profile())
      assert conn[:port] == port

      result = Store.collect(profile(), %{})
      assert result.reachable == false
      assert result.tcp =~ "econnrefused"
      assert result.port == port
      refute Map.get(result, :configured) == false
    end

    test "an unparseable URL is reported as configured but unusable" do
      put_os_env(@var, "postgres://u:p@h")
      assert %{reachable: false, configured: true, error: err} = Store.collect(profile(), %{})
      assert err =~ "unparseable"
    end
  end
end
