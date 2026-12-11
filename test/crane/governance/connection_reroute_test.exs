# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.ConnectionRerouteTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Crane.AddressBoard
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.ConnectionReroute
  alias Crane.Governance.GraphPatch.{Enforcer, Validator}
  alias Crane.Planes

  setup %{tmp_dir: tmp_dir} do
    original_board = Application.get_env(:crane, :blackboard_path)
    original_planes = Application.get_env(:crane, :planes_path)

    on_exit(fn ->
      restore_env(:blackboard_path, original_board)
      restore_env(:planes_path, original_planes)
      restart(Crane.AddressBoard)
      restart(Crane.Planes)
    end)

    Application.put_env(:crane, :blackboard_path, Path.join(tmp_dir, "blackboard.json"))
    Application.put_env(:crane, :planes_path, Path.join(tmp_dir, "planes.json"))
    restart(Crane.AddressBoard)
    restart(Crane.Planes)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:crane, key)
  defp restore_env(key, value), do: Application.put_env(:crane, key, value)

  defp restart(module) do
    Supervisor.terminate_child(Crane.Supervisor, module)
    {:ok, _pid} = Supervisor.restart_child(Crane.Supervisor, module)
    :ok
  end

  defp uid(prefix), do: "reroute-#{prefix}#{System.unique_integer([:positive])}"

  defp register(id, attrs \\ %{}) do
    :ok = EDS.register(id, Map.merge(%{type: "agent", capabilities: [], neighborhood: []}, attrs))

    on_exit(fn ->
      EDS.deregister(id)
      File.rm_rf(Path.join(EDS.actors_root(), id))
    end)

    id
  end

  defp sync, do: :sys.get_state(EDS)

  defp connect(from, to, function, scope) do
    for _ <- 1..4, do: EDS.record_interaction(from, to)
    sync()
    :ok = EDS.propose_connection(from, to, function, scope)
    :ok = EDS.accept_connection(from, to, function, scope, to)
  end

  defp create_on_disk(id, caps) do
    {:ok, _path} =
      EDS.create_actor(id, %{status: "active", capabilities: caps, neighborhood: []}, "Fixture.")

    on_exit(fn ->
      EDS.deregister(id)
      File.rm_rf(Path.join(EDS.actors_root(), id))
    end)

    id
  end

  defp snap_node(caps, neighbors, status \\ "active") do
    %{status: status, capabilities: caps, neighborhood: MapSet.new(neighbors)}
  end

  defp record(ops, snap, proposer) do
    %{
      "requesting_actor" => proposer,
      "base_version" => Validator.fingerprint(snap, ops),
      "patch_json" => Jason.encode!(%{"ops" => ops})
    }
  end

  defp plane_binding_actor(actor_id) do
    {:ok, plane} =
      Planes.create(%{
        id: uid("plane"),
        name: "Test plane",
        bindings: [%{"type" => "actor", "ref" => actor_id}]
      })

    :ok = Planes.update_status(plane.id, :active)
    plane.id
  end

  describe "build_requests/1" do
    test "notifies obliging holders and stays silent about consult-only ones" do
      requests =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{
            "deleg" => [{"delegate", "parsing"}],
            "reader" => [{"consult", "docs"}],
            "both" => [{"consult", "docs"}, {"maintain", "parser-src"}]
          },
          planes_by_holder: %{},
          lost_capabilities: ["parsing"],
          candidates: ["new"],
          ref: "ref-1"
        })

      assert Enum.map(requests, & &1["addressee"]) == ["both", "deleg"]
      both = Enum.find(requests, &(&1["addressee"] == "both"))
      assert both["arcs"] == ["maintain=parser-src"]
      assert both["retiree"] == "old"
      assert both["lost_capabilities"] == ["parsing"]
      assert both["candidates"] == ["new"]
      assert both["governance_ref"] == "ref-1"
      assert both["role"] == "actor"
      assert both["status"] == "pending"
    end

    test "a holder bound by two planes gets one request per plane" do
      requests =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"holder" => [{"delegate", "parsing"}]},
          planes_by_holder: %{"holder" => ["p1", "p2"]},
          lost_capabilities: [],
          candidates: [],
          ref: nil
        })

      assert length(requests) == 2
      assert Enum.map(requests, & &1["plane_id"]) == ["p1", "p2"]
      assert Enum.uniq(Enum.map(requests, & &1["source_id"])) |> length() == 2
    end

    test "an unbound holder gets exactly one unscoped request, not zero" do
      [request] =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"holder" => [{"evaluate", "code-review"}]},
          planes_by_holder: %{"holder" => []},
          lost_capabilities: [],
          candidates: [],
          ref: nil
        })

      assert request["plane_id"] == nil
      assert request["source_id"] == ConnectionReroute.source_id("old", "holder", nil)
      assert request["context"] =~ "unscoped"
    end

    test "says so plainly when nothing else holds the lost capabilities" do
      [request] =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"holder" => [{"delegate", "parsing"}]},
          planes_by_holder: %{},
          lost_capabilities: ["parsing"],
          candidates: [],
          ref: nil
        })

      assert request["context"] =~ "No other registered actor"
    end

    test "a tutored ward's request is addressed to its tutor, and still names the ward" do
      [request] =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"ward" => [{"delegate", "parsing"}]},
          tutors_by_holder: %{"ward" => "tutor"},
          planes_by_holder: %{},
          lost_capabilities: [],
          candidates: [],
          ref: nil
        })

      assert request["addressee"] == "tutor"
      assert request["holder"] == "ward"
      assert request["tutor"] == "tutor"
      assert request["context"] =~ "Your ward ward's"
      assert request["source_id"] == ConnectionReroute.source_id("old", "ward", nil)
    end

    test "an orphaned ward escalates to the user instead of being addressed" do
      [request] =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"ward" => [{"delegate", "parsing"}]},
          orphaned_wards: ["ward"],
          planes_by_holder: %{},
          lost_capabilities: [],
          candidates: [],
          ref: nil
        })

      assert request["role"] == "user"
      assert request["addressee"] == nil
      assert request["holder"] == "ward"
      assert request["tutor"] == nil
      assert request["orphaned_ward"] == true
      assert request["context"] =~ "Orphaned ward ward's"
      assert request["context"] =~ "no live tutor"
      assert request["next_step"] =~ "give ward a tutor"
      assert request["source_id"] == ConnectionReroute.source_id("old", "ward", nil)
    end

    test "an untutored holder is addressed directly, in the second person" do
      [request] =
        ConnectionReroute.build_requests(%{
          retiree: "old",
          incoming: %{"holder" => [{"delegate", "parsing"}]}
        })

      assert request["addressee"] == "holder"
      assert request["holder"] == "holder"
      assert request["tutor"] == nil
      assert request["context"] =~ "Your delegate=parsing connection"
    end

    test "a self-arc and an empty incoming map produce nothing" do
      assert ConnectionReroute.build_requests(%{retiree: "old", incoming: %{}}) == []

      assert ConnectionReroute.build_requests(%{
               retiree: "old",
               incoming: %{"old" => [{"delegate", "parsing"}]}
             }) == []
    end
  end

  describe "requests_for/2" do
    test "reads incoming arcs, the retiree's capabilities, and live replacements" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      reader = register(uid("reader"))
      successor = register(uid("successor"), %{capabilities: ["parsing"]})

      connect(holder, retiree, "delegate", "parsing")
      connect(reader, retiree, "consult", "parsing")

      [request] = ConnectionReroute.requests_for(retiree, "ref-9")

      assert request["addressee"] == holder
      assert request["arcs"] == ["delegate=parsing"]
      assert request["lost_capabilities"] == ["parsing"]
      assert successor in request["candidates"]
      refute retiree in request["candidates"]
      assert request["context"] =~ "graph_patch ref-9"
    end

    test "plane scoping comes from the HOLDER's own actor binding" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      connect(holder, retiree, "delegate", "parsing")

      plane_id = plane_binding_actor(holder)

      [request] = ConnectionReroute.requests_for(retiree)
      assert request["plane_id"] == plane_id
    end

    test "routes a non-agentic ward's request to its live tutor" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      ward = register(uid("ward"), %{agency_level: 0})
      tutor = register(uid("tutor"), %{agency_level: 2})

      connect(ward, retiree, "delegate", "parsing")
      :ok = EDS.assign_tutor(ward, tutor, tutor)

      [request] = ConnectionReroute.requests_for(retiree)
      assert request["addressee"] == tutor
      assert request["holder"] == ward
    end

    test "a ward whose tutor has lapsed escalates to the user" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      ward = register(uid("ward"), %{agency_level: 0})
      tutor = uid("tutor")
      :ok = EDS.register(tutor, %{type: "agent", agency_level: 2, neighborhood: []})

      connect(ward, retiree, "delegate", "parsing")
      :ok = EDS.assign_tutor(ward, tutor, tutor)
      :ok = EDS.deregister(tutor)
      assert EDS.tutor(ward) == nil
      assert EDS.get_soul(ward).tutor == tutor

      [request] = ConnectionReroute.requests_for(retiree)
      assert request["role"] == "user"
      assert request["addressee"] == nil
      assert request["holder"] == ward
      assert request["orphaned_ward"] == true
    end

    test "a module-backed holder escalates: there is no LLM loop to address" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      tool = register(uid("tool"), %{type: "tool", module: Crane.Tools.Echo})
      connect(tool, retiree, "delegate", "parsing")

      [request] = ConnectionReroute.requests_for(retiree)
      assert request["role"] == "user"
      assert request["orphaned_ward"] == true
    end

    test "an ordinary untutored holder is NOT escalated, whatever its agency level" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"), %{agency_level: 0})
      connect(holder, retiree, "delegate", "parsing")

      assert EDS.tutor(holder) == nil
      [request] = ConnectionReroute.requests_for(retiree)
      assert request["role"] == "actor"
      assert request["addressee"] == holder
      assert request["orphaned_ward"] == false
    end

    test "escalated items reach the user's board and no actor's inbox" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      tool = register(uid("tool"), %{type: "tool", module: Crane.Tools.Echo})
      connect(tool, retiree, "delegate", "parsing")

      [item] = ConnectionReroute.dispatch(retiree, "ref-orphan")

      assert item["role"] == "user"
      assert AddressBoard.for_addressee(tool) == []
      assert item["id"] in Enum.map(AddressBoard.all_pending(), & &1["id"])
    end
  end

  describe "dispatch/2" do
    test "creates an addressed board item without severing the connection" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      connect(holder, retiree, "maintain", "parsing")

      [item] = ConnectionReroute.dispatch(retiree, "ref-3")

      assert item["addressee"] == holder
      assert AddressBoard.for_addressee(holder) == [item]
      assert EDS.connected?(holder, retiree, "maintain", "parsing")
    end

    test "is idempotent — re-enacting the same retirement creates nothing new" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      connect(holder, retiree, "delegate", "parsing")

      assert [_item] = ConnectionReroute.dispatch(retiree, "ref-4")
      assert ConnectionReroute.dispatch(retiree, "ref-4") == []
      assert length(AddressBoard.for_addressee(holder)) == 1
    end

    test "a resolved request does not suppress a later, genuinely new one" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      connect(holder, retiree, "delegate", "parsing")

      [item] = ConnectionReroute.dispatch(retiree, "ref-5")
      :ok = AddressBoard.update_status(item["id"], "done")
      assert [new_item] = ConnectionReroute.dispatch(retiree, "ref-5")
      assert new_item["id"] != item["id"]
    end

    test "degrades to [] instead of raising when the board is down" do
      retiree = register(uid("retiree"), %{capabilities: ["parsing"]})
      holder = register(uid("holder"))
      connect(holder, retiree, "delegate", "parsing")

      :ok = Supervisor.terminate_child(Crane.Supervisor, Crane.AddressBoard)

      assert ConnectionReroute.dispatch(retiree, "ref-6") == []

      {:ok, _pid} = Supervisor.restart_child(Crane.Supervisor, Crane.AddressBoard)
    end
  end

  describe "Enforcer ossify" do
    test "raises the request as part of enacting a retirement, severing nothing" do
      cap = uid("cap")
      retiree = create_on_disk(uid("retiree"), [cap])
      holder = create_on_disk(uid("holder"), [cap])

      connect(holder, retiree, "delegate", cap)

      snap = %{
        retiree => snap_node([cap], [holder]),
        holder => snap_node([cap], [retiree])
      }

      ops = [%{"op" => "retire_actor", "id" => retiree}]

      assert {:ok, %{applied: true}} =
               Enforcer.apply_patch("ref-ossify", record(ops, snap, "operator"), snapshot: snap)

      assert EDS.get_soul(retiree).status == "ossified"
      assert EDS.connections(retiree) == %{}
      assert EDS.connected?(holder, retiree, "delegate", cap)

      assert [request] = AddressBoard.for_addressee(holder)
      assert request["retiree"] == retiree
      assert request["arcs"] == ["delegate=#{cap}"]
      assert request["governance_ref"] == "ref-ossify"
    end

    test "a consult-only holder is not asked to reroute anything" do
      cap = uid("cap")
      retiree = create_on_disk(uid("retiree"), [cap])
      reader = create_on_disk(uid("reader"), [cap])

      connect(reader, retiree, "consult", cap)

      snap = %{retiree => snap_node([cap], [reader]), reader => snap_node([cap], [retiree])}
      ops = [%{"op" => "retire_actor", "id" => retiree}]

      assert {:ok, %{applied: true}} =
               Enforcer.apply_patch(nil, record(ops, snap, "operator"), snapshot: snap)

      assert AddressBoard.for_addressee(reader) == []
      assert EDS.connected?(reader, retiree, "consult", cap)
    end
  end

  describe "AddressBoard.for_addressee/1" do
    test "returns only items addressed to the caller, never broadcasts" do
      {:ok, addressed} =
        AddressBoard.create(%{"title" => "for me", "addressee" => "me", "source_id" => uid("s")})

      {:ok, _other} =
        AddressBoard.create(%{"title" => "for you", "addressee" => "you", "source_id" => uid("s")})

      {:ok, _broadcast} = AddressBoard.create(%{"title" => "for everyone"})

      assert AddressBoard.for_addressee("me") == [addressed]
      assert AddressBoard.for_addressee("nobody") == []
    end
  end
end
