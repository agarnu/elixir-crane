# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ShareOpinionToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{CouncilServer, OpinionServer}
  alias Crane.Tools.ShareOpinion

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("share-opinion-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "share_opinion test"})
    job_id
  end

  test "share_opinion resolves via the hyphenated builtin actor id" do
    assert ShareOpinion = EDS.resolve_tool_module("share_opinion")
    assert "share_opinion" in EDS.list_tools()
    assert {:direct, "share-opinion", ShareOpinion} = EDS.dispatch("share-opinion")
  end

  test "sharing an opinion on a council topic casts NO position on it" do
    actor = uid("actor")
    scope = "plane:#{uid("P")}"

    assert {:ok, result} =
             ShareOpinion.execute(%{
               "__job_id__" => job_for(actor),
               "subject" => "topic:governance-stance",
               "body" => "Directed looks right for now, but I want to hear the objection first."
             })

    assert result.shared == true
    assert result.cast == false
    assert result.note =~ "NO position was cast"
    assert CouncilServer.position_of(CouncilServer, "governance-stance", actor, scope) == nil

    {:ok, tally} = CouncilServer.tally(CouncilServer, "governance-stance", scope)
    assert tally.participants == 0
    assert tally.counts == %{}
  end

  test "the opinion is recorded where opinions live, and only there" do
    actor = uid("actor")
    subject = "open:#{uid("subj")}"

    assert {:ok, _} =
             ShareOpinion.execute(%{
               "__job_id__" => job_for(actor),
               "subject" => subject,
               "body" => "This should be a topic."
             })

    assert [%{actor: ^actor, body: "This should be a topic."}] =
             OpinionServer.for_subject(OpinionServer, subject)

    assert %{opinions: 1, voices: 1} =
             OpinionServer.discussion_summary(OpinionServer, subject)
  end

  test "repeated opinions accumulate rather than superseding each other" do
    actor = uid("actor")
    subject = "open:#{uid("subj")}"
    job = job_for(actor)

    assert {:ok, _} =
             ShareOpinion.execute(%{"__job_id__" => job, "subject" => subject, "body" => "one"})

    assert {:ok, _} =
             ShareOpinion.execute(%{"__job_id__" => job, "subject" => subject, "body" => "two"})

    assert ["two", "one"] =
             OpinionServer.for_subject(OpinionServer, subject) |> Enum.map(& &1.body)
  end

  test "a 'stance' param is refused with a pointer to cast_position" do
    assert {:error, :schema, msg} =
             ShareOpinion.execute(%{
               "__job_id__" => job_for(uid("actor")),
               "subject" => "topic:governance-stance",
               "body" => "I think directed.",
               "stance" => "directed"
             })

    assert msg =~ "cast_position"
    assert msg =~ "stance"
  end

  test "a 'position' param is likewise refused" do
    assert {:error, :schema, msg} =
             ShareOpinion.execute(%{
               "__job_id__" => job_for(uid("actor")),
               "subject" => "pipeline:pl-1",
               "body" => "I lean assent.",
               "position" => "assent"
             })

    assert msg =~ "cast_position"
  end

  test "refusal happens before anything is recorded" do
    actor = uid("actor")
    subject = "open:#{uid("subj")}"

    assert {:error, :schema, _} =
             ShareOpinion.execute(%{
               "__job_id__" => job_for(actor),
               "subject" => subject,
               "body" => "I lean assent.",
               "stance" => "assent"
             })

    assert OpinionServer.for_subject(OpinionServer, subject) == []
  end

  test "no __job_id__ is unattributable" do
    assert {:error, :unattributable, msg} =
             ShareOpinion.execute(%{"subject" => "topic:t", "body" => "anonymous"})

    assert msg =~ "__job_id__"
  end

  test "a job whose meta lacks an actor_id is unattributable" do
    job_id = uid("no-actor-job")
    ContextBuffer.register_job(job_id, %{goal: "anonymous work"})

    assert {:error, :unattributable, _} =
             ShareOpinion.execute(%{
               "__job_id__" => job_id,
               "subject" => "topic:t",
               "body" => "anonymous"
             })
  end

  test "subject and body are both required" do
    job = job_for(uid("actor"))

    assert {:error, :schema, _} =
             ShareOpinion.execute(%{"__job_id__" => job, "body" => "no subj"})

    assert {:error, :schema, _} =
             ShareOpinion.execute(%{"__job_id__" => job, "subject" => "topic:t"})
  end

  test "describe/0 tells the model this is not a vote" do
    described = ShareOpinion.describe()

    assert described.name == "share_opinion"
    assert described.description =~ "WITHOUT voting"
    assert described.description =~ "cast_position"
  end
end
