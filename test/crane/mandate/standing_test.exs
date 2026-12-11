# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.StandingTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Mandate.Standing
  alias Crane.Tool.Lock

  defp register(status, agency \\ 0) do
    id = "standing-#{System.unique_integer([:positive])}"

    EDS.register(id, %{
      "capabilities" => [],
      "agency_level" => agency,
      "neighborhood" => [],
      "status" => status
    })

    on_exit(fn -> :ets.delete(:crane_actor_directory, id) end)
    id
  end

  describe "attested?/1" do
    test "a registered, acting actor has standing — at any agency level" do
      assert Standing.attested?(register("active", 0))
      assert Standing.attested?(register("active", 3))
      assert Standing.attested?(register("idle", 0))
      assert Standing.attested?(register("offline", 0))
    end

    test "an unregistered id does not, however plausible it looks" do
      refute Standing.attested?("engineer-lookalike-#{System.unique_integer([:positive])}")
      refute Standing.attested?("Crane.Tools.ShellExec")
    end

    test "an unattributable principal does not" do
      refute Standing.attested?(nil)
      refute Standing.attested?("")
      refute Standing.attested?(:engineer)
      refute Standing.attested?(%{id: "engineer"})
    end

    test "a directory entry that exists but does not act does not" do
      for status <- Standing.inactive_statuses() do
        refute Standing.attested?(register(status)), "status #{status} should not carry standing"
      end
    end
  end

  describe "check/1" do
    test "names what is missing, so a refusal can say it" do
      assert {:ok, id} = Standing.check(register("active"))
      assert is_binary(id)

      assert {:error, :no_principal} = Standing.check(nil)

      assert {:error, {:not_attested, :unregistered_actor}} =
               Standing.check("nobody-#{System.unique_integer([:positive])}")

      assert {:error, {:not_attested, :inactive_actor}} = Standing.check(register("shadow"))
    end
  end

  describe "the lock declaration that opts into it" do
    test "admit is nil by default and :standing when declared" do
      assert Lock.new(when: %{"a" => :any}).admit == nil
      assert Lock.new(when: %{"a" => :any}, admit: :standing).admit == :standing
    end

    test "a typo'd admission route raises rather than reading as 'no route'" do
      assert_raise ArgumentError, ~r/malformed lock admit/, fn ->
        Lock.new(when: %{"a" => :any}, admit: :stnading)
      end

      assert_raise ArgumentError, ~r/malformed lock admit/, fn ->
        Lock.new(when: %{"a" => :any}, admit: true)
      end
    end
  end
end
