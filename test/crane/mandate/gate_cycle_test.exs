# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.GateCycleTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Governance.PipelineServer
  alias Crane.Mandate.{Gate, Registry}

  @action "proof-test:cycle"

  setup do
    on_exit(fn ->
      Registry.list()
      |> Enum.filter(&(&1.status == :active and String.starts_with?(&1.holder, "proof-cycle")))
      |> Enum.each(&Registry.revoke(&1.id, "test", "cleanup"))
    end)

    %{holder: "proof-cycle-holder-#{System.unique_integer([:positive])}"}
  end

  defp issue!(holder, cycle, attrs \\ %{}) do
    {:ok, m} =
      Registry.issue(
        Map.merge(
          %{
            action: @action,
            instance: %{"target" => "t1"},
            holder: holder,
            source: %{type: :authority, ref: "operator"},
            cycle: cycle,
            ttl_seconds: 600,
            issued_by: "test"
          },
          attrs
        )
      )

    m
  end

  test "an :action key admits repeatedly within the cycle and is spent by completion; a :window key is not",
       %{holder: holder} do
    m = issue!(holder, %{type: :action, ref: "erase-t1"})
    assert {:ok, {:mandate, %{id: id}}} = Gate.require(@action, %{"target" => "t1"}, holder)
    assert id == m.id
    assert {:ok, {:mandate, %{id: ^id}}} = Gate.require(@action, %{"target" => "t1"}, holder)
    assert {:ok, [^id]} = Gate.complete(@action, %{"target" => "t1"}, holder)
    assert %{status: :consumed} = Registry.get(id)

    assert {:error, :no_mandate} =
             Gate.require(@action, %{"target" => "t1"}, holder, record: false)

    assert {:ok, []} = Gate.complete(@action, %{"target" => "t1"}, holder)
    w = issue!(holder, %{type: :window, ref: nil})
    assert {:ok, {:mandate, %{id: wid}}} = Gate.require(@action, %{"target" => "t1"}, holder)
    assert wid == w.id
    assert {:ok, []} = Gate.complete(@action, %{"target" => "t1"}, holder)
    assert %{status: :active} = Registry.get(w.id)

    assert {:ok, {:mandate, %{id: ^wid}}} =
             Gate.require(@action, %{"target" => "t1"}, holder, record: false)
  end

  test "completion is scoped to the lock: an :action key for another instance is untouched", %{
    holder: holder
  } do
    a = issue!(holder, %{type: :action, ref: "a"}, %{instance: %{"target" => "t1"}})
    b = issue!(holder, %{type: :action, ref: "b"}, %{instance: %{"target" => "t2"}})

    assert {:ok, [aid]} = Gate.complete(@action, %{"target" => "t1"}, holder)
    assert aid == a.id
    assert %{status: :active} = Registry.get(b.id)

    assert {:ok, {:mandate, %{id: bid}}} =
             Gate.require(@action, %{"target" => "t2"}, holder, record: false)

    assert bid == b.id
  end

  test "enacting a pipeline closes :pipeline-cycle keys scoped to it, and no other", %{
    holder: holder
  } do
    server = start_supervised!({PipelineServer, [name: nil, emitter: fn _s, _t, _p -> :ok end]})

    {:ok, p} =
      PipelineServer.propose(server, :test, "s", "me",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}}
      )

    {:ok, q} =
      PipelineServer.propose(server, :test, "s2", "me",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}}
      )

    scoped = issue!(holder, %{type: :pipeline, ref: p.id})
    other = issue!(holder, %{type: :pipeline, ref: q.id}, %{instance: %{"target" => "t9"}})

    {:ok, %{status: :passed}} = PipelineServer.position(server, p.id, "voter", :assent)
    assert %{status: :active} = Registry.get(scoped.id)

    {:ok, _} = PipelineServer.enact(server, p.id)
    assert %{status: :consumed, closed_reason: "cycle pipeline:" <> _} = Registry.get(scoped.id)
    assert %{status: :active} = Registry.get(other.id)
  end

  test "end to end: an :action key authorises exactly one override and is consumed; a :window key is not",
       %{holder: holder} do
    server = start_supervised!({PipelineServer, [name: nil, emitter: fn _s, _t, _p -> :ok end]})
    {:ok, p1} = PipelineServer.propose(server, :test, "s1", "me", threshold: {:stimulus, %{}})
    {:ok, p2} = PipelineServer.propose(server, :test, "s2", "me", threshold: {:stimulus, %{}})
    refute Crane.Mandate.authority?(holder)

    one_shot =
      issue!(holder, %{type: :action, ref: "override-#{p1.id}"}, %{
        action: "pipeline:override",
        instance: %{"pipeline" => p1.id}
      })

    assert {:ok, %{status: :overridden}} =
             PipelineServer.override(server, p1.id, holder, :forced, "voted")

    assert %{status: :consumed} = Registry.get(one_shot.id)

    assert {:error, {:not_authorized, :no_mandate}} =
             PipelineServer.override(server, p1.id, holder, :reversed, "again")

    span =
      issue!(holder, %{type: :window, ref: nil}, %{
        action: "pipeline:override",
        instance: %{"pipeline" => p2.id}
      })

    assert {:ok, %{status: :overridden}} =
             PipelineServer.override(server, p2.id, holder, :forced, "voted")

    assert %{status: :active} = Registry.get(span.id)
  end
end
