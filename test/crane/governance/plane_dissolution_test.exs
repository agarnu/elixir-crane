# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PlaneDissolutionTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Crane.Governance.{Pipeline, PipelineServer, PlaneDissolution}
  alias Crane.Planes

  setup %{tmp_dir: tmp_dir} do
    original_path = Application.get_env(:crane, :planes_path)

    on_exit(fn ->
      if original_path,
        do: Application.put_env(:crane, :planes_path, original_path),
        else: Application.delete_env(:crane, :planes_path)

      restart_store()
    end)

    :ok = restart_store(Path.join(tmp_dir, "planes.json"))

    pipelines = start_supervised!({PipelineServer, name: nil})
    {:ok, groups} = Crane.GroupsServer.start_link(name: nil, sweep_interval_ms: 0)

    %{opts: [pipelines: pipelines, groups: groups], pipelines: pipelines, groups: groups}
  end

  defp restart_store(path \\ nil) do
    if path, do: Application.put_env(:crane, :planes_path, path)
    Supervisor.terminate_child(Crane.Supervisor, Crane.Planes)
    {:ok, _pid} = Supervisor.restart_child(Crane.Supervisor, Crane.Planes)
    :ok
  end

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp plane!(attrs) do
    id = uid("plane")
    {:ok, _} = Planes.create(Map.merge(%{id: id, name: "P #{id}"}, attrs))
    id
  end

  describe "propose/3" do
    test "opens a quorum-of-one, arbiter-first pipeline defaulting to operator",
         %{opts: opts, pipelines: pipelines} do
      plane = plane!(%{})
      :ok = Planes.add_binding(plane, %{"type" => "initiative", "ref" => "init-1"})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :reason, "obsolete"))

      assert %Pipeline{kind: :plane_dissolution, status: :open} = p
      assert p.subject["plane"] == plane
      assert p.subject["purpose"] == "standing"
      assert p.subject["binding_count"] == 1
      assert p.subject["reason"] == "obsolete"
      refute Map.has_key?(p.subject, "inherits_to")
      assert p.threshold == {:quorum, %{rule: :simple_majority, required: 1}}

      d = p.scope.descriptor
      assert d["arbiter"] == "operator"
      assert d["electorate"] == "arbiter"
      assert d["plane"] == plane
      assert {:error, :not_in_scope} = PipelineServer.position(pipelines, p.id, "engineer", :assent)

      assert {:ok, %{status: :passed}} =
               PipelineServer.position(pipelines, p.id, "operator", :assent)
    end

    test "the :arbiter seam overrides the default", %{opts: opts} do
      plane = plane!(%{})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :arbiter, "custom"))
      assert p.scope.descriptor["arbiter"] == "custom"
    end

    test "a valid inherits_to is recorded on the subject; an invalid one refuses at proposal time",
         %{opts: opts} do
      plane = plane!(%{})
      heir = plane!(%{})
      :ok = Planes.update_status(heir, :active)
      dormant = plane!(%{})
      :ok = Planes.update_status(dormant, :dormant)

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :inherits_to, heir))
      assert p.subject["inherits_to"] == heir

      assert {:error, {:invalid_inheritor, {:unknown_plane, "ghost"}}} =
               PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :inherits_to, "ghost"))

      assert {:error, {:invalid_inheritor, {:not_live, ^dormant, :dormant}}} =
               PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :inherits_to, dormant))

      assert {:error, {:invalid_inheritor, :self_inheritance}} =
               PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :inherits_to, plane))
    end

    test "refusals: unknown plane, already dissolved, one open sign-off per plane",
         %{opts: opts, groups: groups} do
      assert {:error, {:unknown_plane, "ghost"}} =
               PlaneDissolution.propose("ghost", "engineer", opts)

      gone = plane!(%{purpose: :temporary})
      {:ok, _} = Planes.dissolve(gone, groups: groups)
      assert {:error, :already_dissolved} = PlaneDissolution.propose(gone, "engineer", opts)

      plane = plane!(%{})
      {:ok, open} = PlaneDissolution.propose(plane, "engineer", opts)

      assert {:error, {:signoff_already_open, open_id}} =
               PlaneDissolution.propose(plane, "engineer", opts)

      assert open_id == open.id
    end
  end

  describe "enact/2 — the deferred-burn credential" do
    test "a passed sign-off authorizes dissolution of a :standing plane, then burns",
         %{opts: opts, pipelines: pipelines} do
      plane = plane!(%{})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", opts)

      assert {:error, {:invalid_signoff, {:not_passed, :open}}} =
               Planes.dissolve(plane, Keyword.put(opts, :signoff, p.id))

      {:ok, %{status: :passed}} = PipelineServer.position(pipelines, p.id, "operator", :assent)
      assert %Pipeline{status: :passed, enacted_at: nil} = PipelineServer.get(pipelines, p.id)

      assert {:ok, %{authorized_by: [:signoff]}} = PlaneDissolution.enact(p.id, opts)
      assert Planes.get(plane).status == :dissolved
      assert %Pipeline{enacted_at: at} = PipelineServer.get(pipelines, p.id)
      refute is_nil(at)
    end

    test "enact passes the subject's inherits_to through to the dissolution",
         %{opts: opts, pipelines: pipelines} do
      plane = plane!(%{})
      heir = plane!(%{})
      :ok = Planes.update_status(heir, :active)
      :ok = Planes.add_binding(plane, %{"type" => "initiative", "ref" => "init-1"})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", Keyword.put(opts, :inherits_to, heir))
      {:ok, %{status: :passed}} = PipelineServer.position(pipelines, p.id, "operator", :assent)

      assert {:ok, result} = PlaneDissolution.enact(p.id, opts)
      assert Enum.sort(result.authorized_by) == [:inheritor, :signoff]
      assert %{"type" => "initiative", "ref" => "init-1"} in Planes.get(heir).bindings
    end

    test "a spent sign-off can never dissolve twice; one credential, one deletion",
         %{opts: opts, pipelines: pipelines} do
      plane = plane!(%{})
      other = plane!(%{})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", opts)
      {:ok, %{status: :passed}} = PipelineServer.position(pipelines, p.id, "operator", :assent)
      {:ok, _} = PlaneDissolution.enact(p.id, opts)
      assert {:error, :already_dissolved} = PlaneDissolution.enact(p.id, opts)

      assert {:error, {:invalid_signoff, {:already_spent, _}}} =
               Planes.dissolve(other, Keyword.put(opts, :signoff, p.id))
    end

    test "a sign-off for plane A cannot dissolve plane B", %{opts: opts, pipelines: pipelines} do
      a = plane!(%{})
      b = plane!(%{})

      {:ok, p} = PlaneDissolution.propose(a, "engineer", opts)
      {:ok, %{status: :passed}} = PipelineServer.position(pipelines, p.id, "operator", :assent)

      assert {:error, {:invalid_signoff, {:signs_off_other_plane, ^a}}} =
               Planes.dissolve(b, Keyword.put(opts, :signoff, p.id))
    end

    test "wrong-kind and unknown pipelines are refused", %{opts: opts, pipelines: pipelines} do
      assert {:error, :not_found} = PlaneDissolution.enact("nope", opts)

      {:ok, other} =
        PipelineServer.propose(pipelines, :other_kind, %{"x" => 1}, "ada",
          threshold: {:quorum, %{rule: :simple_majority, required: 1}}
        )

      assert {:error, {:not_a_plane_dissolution, :other_kind}} =
               PlaneDissolution.enact(other.id, opts)
    end

    test "a failed dissolution leaves the credential spendable for the retry",
         %{opts: opts, pipelines: pipelines} do
      plane = plane!(%{})

      {:ok, p} = PlaneDissolution.propose(plane, "engineer", opts)
      {:ok, %{status: :passed}} = PipelineServer.position(pipelines, p.id, "operator", :assent)
      dead = spawn(fn -> :ok end)

      assert {:error, _} =
               PlaneDissolution.enact(p.id, Keyword.put(opts, :groups, dead))

      assert %Pipeline{enacted_at: nil} = PipelineServer.get(pipelines, p.id)
      assert {:ok, %{authorized_by: [:signoff]}} = PlaneDissolution.enact(p.id, opts)
      assert Planes.get(plane).status == :dissolved
    end
  end
end
