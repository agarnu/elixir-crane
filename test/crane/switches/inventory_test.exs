# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.InventoryTest do
  use ExUnit.Case, async: true
  import Plug.Test

  @root Path.expand("../../..", __DIR__)
  @runtime Path.join(@root, "config/runtime.exs")
  @doc_path Path.join(@root, "docs/SWITCHES.md")

  defp runtime_source, do: File.read!(@runtime)

  defp lib_source do
    Path.join(@root, "lib/**/*.ex") |> Path.wildcard() |> Enum.map_join("\n", &File.read!/1)
  end

  defp env_reads(source) do
    ~r/System\.get_env\(\s*"([A-Z0-9_]+)"/
    |> Regex.scan(source, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  test "every mode-style variable config/runtime.exs reads is in the table" do
    source = runtime_source()
    validated = ~r/"([A-Z0-9_]+) (must be|has unknown)/ |> Regex.scan(source, capture: :all_but_first)
    validated = validated |> Enum.map(&hd/1)
    mode_style = source |> env_reads() |> Enum.filter(&String.ends_with?(&1, "_MODE"))
    listed = Crane.Switches.env_vars()

    # validated settings that are values, not switches
    not_switches = ~w(VENDOR_MODEL_PRICE_CURRENCY)
    missing = (Enum.uniq(validated ++ mode_style) -- listed) -- not_switches

    assert missing == [],
           "config/runtime.exs reads #{inspect(missing)} but Crane.Switches does not list them"
  end

  test "every variable in the table is read somewhere, and every key has a reader" do
    named =
      ~r/"([A-Z][A-Z0-9_]{2,})"/
      |> Regex.scan(runtime_source() <> lib_source(), capture: :all_but_first)
      |> List.flatten()

    assert Crane.Switches.env_vars() -- named == []

    lib = lib_source()

    for %{key: key} <- Crane.Switches.all(), key != nil do
      name = key |> List.wrap() |> hd() |> Atom.to_string()
      assert lib =~ ":#{name}", "no reader in lib/ for :#{name}"
    end
  end

  test "rows are well formed and unique" do
    rows = Crane.Switches.all()
    assert length(rows) >= 100

    for row <- rows do
      assert row.class in Crane.Switches.classes(), inspect(row)
      assert is_binary(row.gates) and row.gates != ""
      assert is_binary(row.default)
      assert row.env != nil or row.key != nil
    end

    envs = Crane.Switches.env_vars()
    assert envs == Enum.uniq(envs)
    keys = rows |> Enum.map(& &1.key) |> Enum.reject(&is_nil/1)
    assert keys == Enum.uniq(keys)
  end

  test "the inventory reports the value in force and encodes as JSON" do
    inventory = Crane.Switches.inventory()
    assert {:ok, _} = Jason.encode(inventory)
    row = Enum.find(inventory, &(&1.env == "CRANE_MEMORY_LESSONS"))
    assert Map.has_key?(row, :current)
  end

  test "GET /switches serves the table" do
    conn = Crane.Router.call(conn(:get, "/switches"), Crane.Router.init([]))
    assert conn.status == 200
    assert %{"switches" => [_ | _] = rows} = Jason.decode!(conn.resp_body)
    assert Enum.any?(rows, &(&1["env"] == "CRANE_SANDBOX_REQUIRE_FENCE"))
  end

  test "docs/SWITCHES.md is current (regenerate with mix crane.switches.doc)" do
    assert File.read!(@doc_path) == Crane.Switches.markdown()
  end
end
