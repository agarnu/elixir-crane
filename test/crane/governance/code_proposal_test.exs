# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.CodeProposalTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Governance.{CodeProposal, PipelineServer}
  alias Crane.Tools.ProposeCodeChange

  setup do
    root = Path.join(System.tmp_dir!(), "cp-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:crane, :code_proposals_root, root)

    on_exit(fn ->
      Application.delete_env(:crane, :code_proposals_root)
      File.rm_rf(root)
    end)

    %{root: root}
  end

  defmodule StubPipelines do
    use GenServer
    def start_link(map), do: GenServer.start_link(__MODULE__, map)
    def init(map), do: {:ok, map}
    def handle_call({:get, id}, _f, map), do: {:reply, Map.get(map, id), map}
  end

  @files [
    %{
      "path" => "lib/crane/mandate/gate.ex",
      "content" => "defmodule Crane.Mandate.Gate do\nend\n"
    }
  ]
  @rationale String.duplicate("why ", 10)

  describe "paths" do
    test "relative paths in the proposable tree are allowed; absolute, traversal and foreign roots are not" do
      assert CodeProposal.allowed_path?("lib/crane/mandate/gate.ex")
      assert CodeProposal.allowed_path?("priv/sandbox_exec.py")
      assert CodeProposal.allowed_path?("Containerfile")
      refute CodeProposal.allowed_path?("/etc/passwd")
      refute CodeProposal.allowed_path?("lib/../../.ssh/id_rsa")
      refute CodeProposal.allowed_path?("scripts/x.sh")
      refute CodeProposal.allowed_path?("lib/crane/\0x.ex")
    end
  end

  describe "propose/3" do
    test "files a record with the governance flag, without opening a vote when asked", %{
      root: root
    } do
      {:ok, p} =
        CodeProposal.propose(
          "proposer-a",
          %{"title" => "Tighten the gate", "rationale" => @rationale, "files" => @files},
          petition: false
        )

      assert p["status"] == "proposed" and p["touches_governance"] == true and
               p["petition"] == nil

      assert File.exists?(Path.join(root, p["id"] <> ".json"))
      assert [%{"id" => id}] = CodeProposal.list()
      assert id == p["id"]
    end

    test "refuses a foreign path, an empty file list and a thin rationale" do
      assert {:error, {:path_not_allowed, "/etc/passwd"}} =
               CodeProposal.propose(
                 "p",
                 %{
                   "title" => "x y z",
                   "rationale" => @rationale,
                   "files" => [%{"path" => "/etc/passwd", "content" => ""}]
                 },
                 petition: false
               )

      assert {:error, :no_files} =
               CodeProposal.propose(
                 "p",
                 %{"title" => "x y z", "rationale" => @rationale, "files" => []},
                 petition: false
               )

      assert {:error, {:bad_length, "rationale", 20, 8000}} =
               CodeProposal.propose(
                 "p",
                 %{"title" => "x y z", "rationale" => "short", "files" => @files},
                 petition: false
               )
    end

    test "opens the ratification petition for the real action, as :strong" do
      server = start_supervised!({PipelineServer, [name: nil, emitter: fn _s, _t, _p -> :ok end]})

      {:ok, p} =
        CodeProposal.propose(
          "proposer-b",
          %{"title" => "Widen x", "rationale" => @rationale, "files" => @files},
          server: server
        )

      assert is_binary(p["petition"])
      assert %{subject: subject} = PipelineServer.get(server, p["petition"])
      assert subject["action"] == "code_change:ratify"

      instance =
        if is_binary(subject["instance"]),
          do: Jason.decode!(subject["instance"]),
          else: subject["instance"]

      assert instance == %{"proposal" => p["id"]}
      assert to_string(subject["strength"]) == "strong"
    end
  end

  describe "ratify/3 — quorum AND the user, in that order" do
    setup do
      {:ok, p} =
        CodeProposal.propose(
          "proposer-c",
          %{"title" => "Change gate", "rationale" => @rationale, "files" => @files},
          petition: false
        )

      %{p: p}
    end

    test "refused with no petition, with an open petition, and by a non-protected principal even after a passed vote",
         %{p: p} do
      assert {:error, :no_petition} = CodeProposal.ratify(p["id"], "operator")

      {:ok, open} = StubPipelines.start_link(%{"pipe-1" => %{status: :open}})
      {:ok, passed} = StubPipelines.start_link(%{"pipe-1" => %{status: :passed}})

      File.write!(
        Path.join(CodeProposal.root(), p["id"] <> ".json"),
        Jason.encode!(Map.put(p, "petition", "pipe-1"))
      )

      assert {:error, {:vote_not_passed, "pipe-1", :open}} =
               CodeProposal.ratify(p["id"], "operator", server: open)

      assert {:error, {:not_a_protected_principal, "engineer"}} =
               CodeProposal.ratify(p["id"], "engineer", server: passed)

      assert {:error, {:not_a_protected_principal, "orchestrator:engine"}} =
               CodeProposal.ratify(p["id"], "orchestrator:engine", server: passed)

      assert {:error, {:not_a_protected_principal, "proposer-c"}} =
               CodeProposal.ratify(p["id"], "proposer-c", server: passed)

      assert {:ok, %{"status" => "proposed"}} = CodeProposal.fetch(p["id"])
    end

    test "ratified by the protected principal after a passed vote; exported; then immutable", %{
      p: p
    } do
      {:ok, passed} = StubPipelines.start_link(%{"pipe-2" => %{status: :passed}})

      File.write!(
        Path.join(CodeProposal.root(), p["id"] <> ".json"),
        Jason.encode!(Map.put(p, "petition", "pipe-2"))
      )

      assert {:ok,
              %{"status" => "ratified", "ratified_by" => "operator", "relayed_by" => "engineer"}} =
               CodeProposal.ratify(p["id"], "operator", server: passed, relayed_by: "engineer")

      assert File.exists?(Path.join([CodeProposal.root(), "ratified", p["id"] <> ".json"]))

      assert {:error, {:wrong_status, "ratified", "proposed"}} =
               CodeProposal.ratify(p["id"], "operator", server: passed)

      assert {:error, {:wrong_status, "ratified", "proposed|held"}} =
               CodeProposal.withdraw(p["id"], "proposer-c")

      assert {:ok, %{"status" => "applied"}} =
               CodeProposal.applied(p["id"], %{"commit" => "abc123"})
    end

    test "the proposal's OWN files cannot reach the running gate: the record is data under the store root, never code",
         %{p: p} do
      {:ok, on_disk} = CodeProposal.fetch(p["id"])
      assert [%{"path" => "lib/crane/mandate/gate.ex", "content" => _}] = on_disk["files"]
      assert Code.ensure_loaded?(Crane.Mandate.Gate)
      assert function_exported?(Crane.Mandate.Gate, :decide, 4)
    end
  end

  describe "the tool" do
    test "has no parameter that names the ratifier, and cannot ratify" do
      names = Enum.map(ProposeCodeChange.describe().params, & &1.name)
      refute "by" in names

      assert {:error, :schema, msg} =
               ProposeCodeChange.execute(%{"action" => "ratify", "id" => "cp-000000000000"})

      assert msg =~ "unknown action"
    end

    test "identity is the job's actor, fail-closed" do
      assert {:error, :schema, msg} =
               ProposeCodeChange.execute(%{
                 "action" => "propose",
                 "title" => "t t t",
                 "rationale" => @rationale,
                 "files" => @files
               })

      assert msg =~ "no attributable actor identity"

      id = "cpj-#{System.unique_integer([:positive])}"
      ContextBuffer.register_job(id, %{goal: "g", actor_id: "actor-z", channel: "engineer"})

      case ProposeCodeChange.execute(%{
             "action" => "propose",
             "title" => "t t t",
             "rationale" => @rationale,
             "files" => @files,
             "__job_id__" => id
           }) do
        {:ok, %{"proposer" => "actor-z", "status" => "proposed"} = p} ->
          assert {:ok, %{"proposer" => "actor-z"}} = CodeProposal.fetch(p["id"])

          assert {:ok, _} =
                   ProposeCodeChange.execute(%{
                     "action" => "withdraw",
                     "id" => p["id"],
                     "__job_id__" => id
                   })

        {:error, :schema, msg} ->
          assert msg =~ "petition" or msg =~ "refused"
      end
    end
  end
end
