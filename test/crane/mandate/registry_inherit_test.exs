# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.RegistryInheritTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Mandate
  alias Crane.Mandate.Registry

  defp start_registry(_ctx) do
    table = :"inherit_mandates_#{System.unique_integer([:positive])}"
    parent = self()

    {:ok, pid} =
      start_supervised(
        {Registry,
         name: nil,
         table: table,
         sweep: false,
         emitter: fn stream, type, payload -> send(parent, {:event, stream, type, payload}) end},
        id: table
      )

    %{registry: pid, table: table}
  end

  setup :start_registry

  defp issue!(r, overrides \\ %{}) do
    {:ok, m} =
      Registry.issue(
        r,
        Map.merge(
          %{
            action: "file_write",
            instance: %{"path" => "/data/report.md"},
            holder: "inherit-parent",
            source: %{type: :authority, ref: "engineer"},
            cycle: %{type: :job, ref: "job-root"},
            ttl_seconds: 600
          },
          overrides
        )
      )

    m
  end

  test "a child key carries the parent's lock, one hop deeper, never wider", %{
    registry: r,
    table: t
  } do
    parent = issue!(r)

    assert {:ok, child} =
             Registry.inherit(r, parent.id, %{
               holder: "inherit-child",
               cycle: %{type: :job, ref: "job-parent"},
               max_hops: 1,
               by: "inherit-parent"
             })

    assert child.action == parent.action
    assert child.instance == parent.instance
    assert child.holder == "inherit-child"
    assert child.origin == parent.id
    assert child.hops == 1
    assert child.source == %{type: :inherited, ref: parent.id}
    assert Mandate.intact?(child)

    assert {:ok, _} =
             Registry.check("file_write", %{"path" => "/data/report.md"}, "inherit-child",
               table: t
             )

    assert Registry.get(parent.id, table: t).status == :active
  end

  test "the hop budget is a hard floor: hop 1 admitted, hop 2 refused at max_hops 1", %{
    registry: r
  } do
    parent = issue!(r)

    {:ok, child} =
      Registry.inherit(r, parent.id, %{
        holder: "hop-1",
        cycle: %{type: :job, ref: "j1"},
        max_hops: 1
      })

    assert child.hops == 1

    assert {:error, {:hop_budget_exhausted, 2, 1}} =
             Registry.inherit(r, child.id, %{
               holder: "hop-2",
               cycle: %{type: :job, ref: "j2"},
               max_hops: 1
             })

    assert_received {:event, _, "mandate_inherit_refused", %{parent: refused_parent}}
    assert refused_parent == child.id
  end

  test "max_hops 0 means the key never travels (:unanimous/:economic shape)", %{registry: r} do
    parent = issue!(r, %{action: "graph_patch:erase", instance: %{"actor" => "x"}})

    assert {:error, {:hop_budget_exhausted, 1, 0}} =
             Registry.inherit(r, parent.id, %{
               holder: "anyone",
               cycle: %{type: :job, ref: "j"},
               max_hops: 0
             })
  end

  test "the derivation cap bounds LIVE breadth, not lifetime", %{registry: r} do
    parent = issue!(r)

    opts = fn i ->
      %{holder: "fan-#{i}", cycle: %{type: :job, ref: "j"}, max_hops: 1, max_derivations: 2}
    end

    {:ok, a} = Registry.inherit(r, parent.id, opts.(1))
    {:ok, _b} = Registry.inherit(r, parent.id, opts.(2))
    assert {:error, {:derivation_cap, 2}} = Registry.inherit(r, parent.id, opts.(3))
    {:ok, _} = Registry.revoke(r, a.id, "test", "executor finished")
    assert {:ok, _} = Registry.inherit(r, parent.id, opts.(4))
  end

  test "a derived key never outlives its parent", %{registry: r} do
    parent = issue!(r, %{ttl_seconds: 30})

    {:ok, child} =
      Registry.inherit(r, parent.id, %{
        holder: "short",
        cycle: %{type: :job, ref: "j"},
        max_hops: 1,
        ttl_seconds: 3600
      })

    {:ok, child_exp, _} = DateTime.from_iso8601(child.expires_at)
    {:ok, parent_exp, _} = DateTime.from_iso8601(parent.expires_at)
    assert DateTime.compare(child_exp, parent_exp) in [:lt, :eq]
  end

  test "a dead or missing parent seeds nothing", %{registry: r} do
    parent = issue!(r)
    {:ok, _} = Registry.revoke(r, parent.id, "test", "gone")

    assert {:error, {:not_active, :revoked}} =
             Registry.inherit(r, parent.id, %{
               holder: "x",
               cycle: %{type: :job, ref: "j"},
               max_hops: 3
             })

    assert {:error, :not_found} =
             Registry.inherit(r, "mnd-nope", %{
               holder: "x",
               cycle: %{type: :job, ref: "j"},
               max_hops: 3
             })
  end

  test "transfer moves the key: parent closes, and motion skips the derivation cap", %{
    registry: r,
    table: t
  } do
    parent = issue!(r)

    assert {:ok, child} =
             Registry.inherit(r, parent.id, %{
               holder: "transferee",
               cycle: %{type: :job, ref: "j"},
               max_hops: 1,
               max_derivations: 0,
               mode: :transfer
             })

    assert child.hops == 1
    assert Registry.get(parent.id, table: t).status == :consumed
    assert Registry.get(parent.id, table: t).closed_reason == "transferred to #{child.id}"
  end

  test "lineage cannot be minted by hand through issue/2", %{registry: r} do
    assert {:error, :use_inherit} =
             Registry.issue(r, %{
               action: "file_write",
               instance: %{},
               holder: "forger",
               source: %{type: :inherited, ref: "mnd-fake"},
               cycle: %{type: :window, ref: nil}
             })
  end

  test "digest back-compat: a pre-lineage payload still verifies, a derived one round-trips", %{
    registry: r
  } do
    plain = issue!(r)
    payload = Mandate.to_payload(plain)
    refute Map.has_key?(payload, "hops")
    refute Map.has_key?(payload, "origin")
    assert {:ok, rebuilt} = Mandate.from_payload(payload)
    assert Mandate.intact?(rebuilt)

    {:ok, child} =
      Registry.inherit(r, plain.id, %{holder: "rt", cycle: %{type: :job, ref: "j"}, max_hops: 1})

    child_payload = Mandate.to_payload(child)
    assert child_payload["hops"] == 1
    assert child_payload["origin"] == plain.id
    assert {:ok, child_rebuilt} = Mandate.from_payload(child_payload)
    assert Mandate.intact?(child_rebuilt)
    assert child_rebuilt.hops == 1
  end

  defp child!(r, parent, holder, opts \\ []) do
    {:ok, c} =
      Registry.inherit(
        r,
        parent.id,
        Map.merge(
          %{holder: holder, cycle: %{type: :job, ref: "job-#{holder}"}, max_hops: 3},
          Map.new(opts)
        )
      )

    c
  end

  test "revoking a parent revokes its live derivations, recursively", %{registry: r} do
    parent = issue!(r, %{cycle: %{type: :window, ref: nil}})
    child = child!(r, parent, "casc-child")
    grandchild = child!(r, child, "casc-grandchild")
    unrelated = issue!(r, %{holder: "casc-unrelated", cycle: %{type: :window, ref: nil}})

    {:ok, _} = Registry.revoke(r, parent.id, "engineer", "no longer needed")

    assert Registry.get(child.id, table: table_of(r)).status == :revoked
    assert Registry.get(grandchild.id, table: table_of(r)).status == :revoked
    assert Registry.get(unrelated.id, table: table_of(r)).status == :active

    assert_received {:event, _, "mandate_revoked", %{id: id1, reason: reason}}
                    when id1 == parent.id

    assert reason == "no longer needed"

    assert_received {:event, _, "mandate_revoked", %{id: id2, reason: "parent " <> _}}
                    when id2 == child.id
  end

  test "a pipeline key closed at enactment takes its loans with it — and each closes once", %{
    registry: r
  } do
    parent = issue!(r, %{cycle: %{type: :pipeline, ref: "pl-casc"}})
    child = child!(r, parent, "casc-pl-child")

    assert [parent.id] == Registry.complete_cycle(r, %{type: :pipeline, ref: "pl-casc"})
    assert Registry.get(child.id, table: table_of(r)).status == :consumed

    closes = collect_closes()
    assert Enum.count(closes, &(&1 == child.id)) == 1
    assert Enum.count(closes, &(&1 == parent.id)) == 1
  end

  test "a cycle holding both parent and child closes each exactly once", %{registry: r} do
    parent = issue!(r, %{cycle: %{type: :job, ref: "job-shared"}})
    child = child!(r, parent, "casc-shared", cycle: %{type: :job, ref: "job-shared"})

    closed = Registry.complete_cycle(r, %{type: :job, ref: "job-shared"})
    assert parent.id in closed
    assert Registry.get(child.id, table: table_of(r)).status == :consumed

    closes = collect_closes()
    assert Enum.count(closes, &(&1 == child.id)) == 1
  end

  test "transfer does NOT cascade: the transferred key survives its closed parent (control)", %{
    registry: r
  } do
    parent = issue!(r, %{cycle: %{type: :window, ref: nil}})

    {:ok, moved} =
      Registry.inherit(r, parent.id, %{holder: "casc-moved", max_hops: 3, mode: :transfer})

    assert Registry.get(parent.id, table: table_of(r)).status == :consumed
    assert Registry.get(moved.id, table: table_of(r)).status == :active
  end

  defp table_of(r), do: :sys.get_state(r).table

  defp collect_closes(acc \\ []) do
    receive do
      {:event, _, "mandate_" <> kind, %{id: id}}
      when kind in ["consumed", "revoked", "expired"] ->
        collect_closes([id | acc])

      {:event, _, _, _} ->
        collect_closes(acc)
    after
      0 -> acc
    end
  end
end
