# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DeclareTopicToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.CouncilServer
  alias Crane.ToolRunner
  alias Crane.Tools.DeclareTopic

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("declare-topic-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "declare_topic test"})
    job_id
  end

  test "declare_topic resolves via the hyphenated builtin actor id" do
    assert DeclareTopic = EDS.resolve_tool_module("declare_topic")
    assert "declare_topic" in EDS.list_tools()
    assert {:direct, "declare-topic", DeclareTopic} = EDS.dispatch("declare-topic")
  end

  test "no __job_id__ / unregistered job / meta without actor_id are unattributable" do
    params = %{"topic" => uid("t"), "question" => "q?", "stances" => ["a", "b"]}

    assert {:error, :unattributable, msg} = DeclareTopic.execute(params)
    assert msg =~ "__job_id__"

    assert {:error, :unattributable, _} =
             DeclareTopic.execute(Map.put(params, "__job_id__", uid("never-registered")))

    anon = uid("anon-job")
    ContextBuffer.register_job(anon, %{goal: "anonymous"})

    assert {:error, :unattributable, _} =
             DeclareTopic.execute(Map.put(params, "__job_id__", anon))
  end

  test "a self-reported 'actor' param is ignored and flagged; declared_by is the job's actor" do
    actor = uid("dt-real")
    job_id = job_for(actor)
    topic = uid("dt-topic")

    assert {:ok, result} =
             DeclareTopic.execute(%{
               "__job_id__" => job_id,
               "actor" => "somebody-else",
               "topic" => topic,
               "question" => "does the ignored actor param stay ignored on declare #{topic}?",
               "stances" => ["yes", "no"]
             })

    assert result.declared == true
    assert result.declared_by == actor
    assert result.note =~ "ignored"

    declared = Enum.find(CouncilServer.topics(CouncilServer), &(&1.id == topic))
    assert declared.declared_by == actor
    assert declared.meta == %{"declared_via" => "tool"}
  end

  test "ToolRunner dispatch: a plane-scoped topic lands in the global CouncilServer and is castable" do
    actor = uid("dt-declarer")
    voter = uid("dt-voter")
    job_id = job_for(actor)
    topic = uid("dt-plane-topic")

    assert {:ok, result} =
             ToolRunner.call(job_id, "declare_topic", %{
               "topic" => topic,
               "question" => "which retry policy should plane workers adopt #{topic}?",
               "stances" => ["linear", "exponential", "none"],
               "scope_kind" => "plane",
               "ordinal" => true
             })

    assert result.declared == true
    assert result.scope_kind == "plane"

    declared = Enum.find(CouncilServer.topics(CouncilServer), &(&1.id == topic))
    assert declared.scope_kind == :plane
    assert declared.ordinal == true
    scope = "plane:#{uid("dt-p")}"
    assert :ok = CouncilServer.cast(CouncilServer, topic, voter, "exponential", scope: scope)
    assert {:ok, t} = CouncilServer.tally(CouncilServer, topic, scope)
    assert t.raw_counts == %{"exponential" => 1}
  end

  test "create-only: an existing topic cannot be re-declared through the tool" do
    job_id = job_for(uid("dt-rewriter"))

    assert {:error, msg} =
             DeclareTopic.execute(%{
               "__job_id__" => job_id,
               "topic" => "governance-stance",
               "question" => "a rewritten question?",
               "stances" => ["yes", "no"]
             })

    assert msg =~ "already exists"
    assert msg =~ "create-only"
    seeded = Enum.find(CouncilServer.topics(CouncilServer), &(&1.id == "governance-stance"))
    refute seeded.question =~ "rewritten"
  end

  test "bad scope_kind and missing params are schema errors" do
    job_id = job_for(uid("dt-schema"))

    assert {:error, :schema, msg} =
             DeclareTopic.execute(%{
               "__job_id__" => job_id,
               "topic" => uid("t"),
               "question" => "q?",
               "stances" => ["a", "b"],
               "scope_kind" => "galaxy"
             })

    assert msg =~ "scope_kind"

    assert {:error, :schema, _} = DeclareTopic.execute(%{"__job_id__" => job_id})
  end

  test "council refusals (bad stances) are relayed, not swallowed" do
    job_id = job_for(uid("dt-badstances"))

    assert {:error, msg} =
             DeclareTopic.execute(%{
               "__job_id__" => job_id,
               "topic" => uid("t"),
               "question" => "a question with no valid stances?",
               "stances" => []
             })

    assert msg =~ "bad_stances"
  end

  test "a near-duplicate question declares fine but carries a warning naming the sibling" do
    actor = uid("dt-dup")
    job_id = job_for(actor)
    marker = uid("marker")
    first = uid("dt-orig")
    second = uid("dt-copy")

    {:ok, r1} =
      DeclareTopic.execute(%{
        "__job_id__" => job_id,
        "topic" => first,
        "question" => "should crane adopt canary deployments #{marker}?",
        "stances" => ["yes", "no"]
      })

    refute Map.has_key?(r1, :warning)

    {:ok, r2} =
      DeclareTopic.execute(%{
        "__job_id__" => job_id,
        "topic" => second,
        "question" => "should crane adopt canary deployments everywhere #{marker}?",
        "stances" => ["yes", "no"]
      })

    assert r2.declared == true
    assert %{warning: %{similar: similar, reason: reason}} = r2
    assert Enum.any?(similar, &(&1.topic == first))
    assert reason =~ "not a semantic judgment"
  end

  test "the cap refuses the N+1th declaration and destroys nothing" do
    cap = 2
    prior = Application.get_env(:crane, :council_actor_topic_cap)
    Application.put_env(:crane, :council_actor_topic_cap, cap)

    on_exit(fn ->
      case prior do
        nil -> Application.delete_env(:crane, :council_actor_topic_cap)
        v -> Application.put_env(:crane, :council_actor_topic_cap, v)
      end
    end)

    actor = uid("dt-prolific")
    job_id = job_for(actor)
    prefix = uid("dt-cap")

    for i <- 1..cap do
      assert {:ok, %{declared: true}} =
               DeclareTopic.execute(%{
                 "__job_id__" => job_id,
                 "topic" => "#{prefix}-#{i}",
                 "question" => "entirely distinct capped matter number #{i} #{prefix}?",
                 "stances" => ["yes", "no"]
               })
    end

    assert {:error, msg} =
             DeclareTopic.execute(%{
               "__job_id__" => job_id,
               "topic" => "#{prefix}-over",
               "question" => "the one declaration too many #{prefix}?",
               "stances" => ["yes", "no"]
             })

    assert msg =~ "#{cap} active declared topics"
    assert msg =~ "refusal"
    ids = CouncilServer.topics(CouncilServer) |> Enum.map(& &1.id)
    for i <- 1..cap, do: assert("#{prefix}-#{i}" in ids)
    refute "#{prefix}-over" in ids
    other_job = job_for(uid("dt-modest"))

    assert {:ok, %{declared: true}} =
             DeclareTopic.execute(%{
               "__job_id__" => other_job,
               "topic" => "#{prefix}-other",
               "question" => "an unrelated declaration by someone else #{prefix}?",
               "stances" => ["yes", "no"]
             })
  end
end
