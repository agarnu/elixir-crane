# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.KernelTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Rescue
  alias Crane.Rescue.Profile

  @planned [
    :container,
    :health,
    :store,
    :runtime,
    :supervision,
    :processes,
    :introspection,
    :crash_dump
  ]

  defmodule RaisingIntro do
    def read_all, do: raise("introspection exploded on purpose")
  end

  defmodule FineIntro do
    def read_all, do: [%{name: "fake_subject", state: %{depth: 1}}]
  end

  defmodule SecretIntro do
    def read_all, do: [%{name: "creds", state: %{api_token: "do-not-print-me", plain: "visible"}}]
  end

  defp put_rescue_env(kv) do
    prev = Application.fetch_env(:crane, Crane.Rescue)
    Application.put_env(:crane, Crane.Rescue, kv)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:crane, Crane.Rescue, v)
        :error -> Application.delete_env(:crane, Crane.Rescue)
      end
    end)
  end

  defp ids(dump), do: Enum.map(dump.findings, & &1.id)

  describe "collect/1" do
    @tag timeout: 120_000
    test "returns every planned section with a status, reach :live, and a store that is not reachable here" do
      d = Rescue.collect()
      assert d.reach == :live
      assert Enum.sort(d.section_order) == Enum.sort(@planned)
      assert Enum.sort(Map.keys(d.sections)) == Enum.sort(@planned)

      for {name, s} <- d.sections do
        assert s.status in [:ok, :skipped, :unavailable], "#{name}: #{inspect(s)}"
        if s.status != :ok, do: assert(is_binary(s.reason), "#{name} has no reason")
      end

      assert %{status: :ok, data: %{reachable: false}} = d.sections.store
      assert Enum.any?(ids(d), &(&1 in ["store_unreachable", "store_not_configured"]))

      for n <- [:runtime, :supervision, :processes],
          do: assert(d.sections[n].status == :ok, "#{n}: #{inspect(d.sections[n])}")

      assert d.console == :not_tried
      assert is_list(d.findings)
    end

    test "only: [:container] reads the container section alone" do
      d = Rescue.collect(%{only: [:container]})
      assert d.section_order == [:container]
      assert Map.keys(d.sections) == [:container]
      assert d.sections.container.status == :ok
      assert Map.has_key?(d.sections.container.data, :fork)
    end

    test "a raising introspection module is :unavailable with a reason and a finding; other sections are still read" do
      put_rescue_env(introspection: inspect(RaisingIntro))
      d = Rescue.collect(%{only: [:introspection, :container, :runtime]})

      assert %{status: :unavailable, reason: reason} = d.sections.introspection
      assert reason =~ "introspection exploded on purpose"
      assert "section_unavailable:introspection" in ids(d)
      assert d.sections.container.status == :ok
      assert d.sections.runtime.status == :ok
    end

    test "positive control: a working introspection module is read and raises no finding" do
      put_rescue_env(introspection: inspect(FineIntro))
      d = Rescue.collect(%{only: [:introspection]})
      assert %{status: :ok, data: [%{name: "fake_subject"}]} = d.sections.introspection
      refute "section_unavailable:introspection" in ids(d)
    end

    test "a missing introspection module is :skipped, not :unavailable" do
      put_rescue_env(introspection: "Crane.RescueKernelTest.NoSuchModule")
      d = Rescue.collect(%{only: [:introspection]})
      assert %{status: :skipped, reason: _} = d.sections.introspection
      refute "section_unavailable:introspection" in ids(d)
    end

    test "with a root supervisor that is not running, reach is :offline and node sections are skipped with the reason" do
      put_rescue_env(root_supervisor: "Crane.RescueKernelTest.NoSuchSupervisor")
      d = Rescue.collect(%{only: [:runtime, :supervision, :container]})
      assert d.reach == :offline
      assert %{status: :skipped, reason: r} = d.sections.runtime
      assert r =~ "not on the service node"
      assert d.sections.supervision.status == :skipped
      assert d.sections.container.status == :ok
    end
  end

  describe "run/1" do
    test "returns :text, :status and :redactions; the text carries the count, not the placeholder" do
      r = Rescue.run(%{only: [:container, :crash_dump]})
      assert r.status in [:ok, :warn, :critical]
      assert is_integer(r.redactions) and r.redactions >= 0
      assert is_binary(r.text)
      refute r.text =~ "{{redactions}}"
      assert r.text =~ "redactions applied to this document: #{r.redactions}"
      assert String.starts_with?(r.text, "# Rescue dump")
    end

    test "a value replaced by key name while collecting is counted; a clean run counts zero for it" do
      put_rescue_env(introspection: inspect(SecretIntro))
      r = Rescue.run(%{only: [:introspection]})
      assert r.text =~ "api_token: [redacted]"
      refute r.text =~ "do-not-print-me"
      assert r.redactions == 1
      assert r.text =~ "redactions applied to this document: 1"

      put_rescue_env(introspection: inspect(FineIntro))
      r2 = Rescue.run(%{only: [:introspection]})
      assert r2.redactions == 0
      assert r2.text =~ "redactions applied to this document: 0"
    end

    test "the console signal from the wrapper reaches the dump" do
      prev = System.get_env("CRANE_RESCUE_CONSOLE")

      on_exit(fn ->
        if prev,
          do: System.put_env("CRANE_RESCUE_CONSOLE", prev),
          else: System.delete_env("CRANE_RESCUE_CONSOLE")
      end)

      System.put_env("CRANE_RESCUE_CONSOLE", "failed")
      assert Rescue.collect(%{only: [:crash_dump]}).console == :failed
      System.delete_env("CRANE_RESCUE_CONSOLE")
      assert Rescue.collect(%{only: [:crash_dump]}).console == :not_tried
    end
  end

  describe "Profile" do
    test "load/0 with no app config: defaults overlaid by the priv file, _source names the file" do
      put_rescue_env([])
      Application.delete_env(:crane, Crane.Rescue)

      {:ok, file} = Profile.priv_path("profile.json") |> File.read!() |> Jason.decode()
      p = Profile.load()

      for {k, v} <- file do
        assert p[k] == v, "priv value for #{k} not applied"
      end

      assert Enum.any?(file, fn {k, v} -> Profile.defaults()[k] != v end)
      assert p["root_supervisor"] == Profile.defaults()["root_supervisor"]
      assert p["_source"] == Profile.priv_path("profile.json")
    end

    test "load/0: app config wins over the file and deep-merges thresholds; _source says so" do
      put_rescue_env(job_open_events: ["only_this"], thresholds: %{"queue_warn" => 5})
      p = Profile.load()
      assert p["job_open_events"] == ["only_this"]
      assert p["thresholds"]["queue_warn"] == 5
      assert p["thresholds"]["pids_warn_pct"] == Profile.defaults()["thresholds"]["pids_warn_pct"]
      assert p["_source"] =~ "+ application config"
    end

    test "module/2 resolves a loaded module and returns nil for an unknown one" do
      assert Profile.module(%{"x" => "Crane.Rescue.Redact"}, "x") == Crane.Rescue.Redact
      assert Profile.module(%{"x" => Crane.Rescue.Redact}, "x") == Crane.Rescue.Redact
      assert Profile.module(%{"x" => "Crane.Rescue.NoSuchThing"}, "x") == nil
      assert Profile.module(%{"x" => ""}, "x") == nil
      assert Profile.module(%{}, "x") == nil
    end
  end
end
