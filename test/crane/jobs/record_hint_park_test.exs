# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RecordHintParkTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Jobs.RecordHint

  defp obs(tool, value, meta \\ %{}) do
    %{
      role: "observation",
      content: %{ok: true, value: value},
      at: nil,
      meta: Map.merge(%{step: 1, tool_name: tool, failure_class: nil, recovered: false}, meta)
    }
  end

  defp call(tool) do
    %{
      role: "tool_call",
      content: Jason.encode!(%{thought: "t", tool: tool, params: %{}}),
      at: nil,
      meta: %{step: 1, tool_name: tool, failure_class: nil, recovered: false}
    }
  end

  test "a PARKED sub-job renders its own line with the concrete resume instruction" do
    turns = [
      call("delegate"),
      obs("delegate", %{
        sub_job_id: "job-77-abc",
        needs_input: true,
        question: "Which size should the render be?",
        completed: false,
        status: "needs_input"
      })
    ]

    %{line: line} = RecordHint.build(turns)
    assert line =~ "PARKED holding its work"
    assert line =~ ~s(resume_job_id "job-77-abc")
    assert line =~ "Which size should the render be?"
    assert RecordHint.parked_wait_lines(turns) != []
    assert RecordHint.sub_job_questions(turns) == []
  end

  test "regression control: an ENDED sub-job's question still renders through the pre-existing line" do
    turns = [
      call("delegate"),
      obs("delegate", %{
        sub_job_id: "job-78-def",
        question: "Which image should I evaluate?",
        completed: false,
        status: "blocked"
      })
    ]

    %{line: line} = RecordHint.build(turns)
    assert line =~ "ended NEEDING something from you"
    assert line =~ "job-78-def asked"
    assert RecordHint.parked_wait_lines(turns) == []
  end

  test "a later delegate call (the resume) clears the parked line" do
    turns = [
      call("delegate"),
      obs("delegate", %{
        sub_job_id: "job-77-abc",
        needs_input: true,
        question: "Which size?",
        completed: false
      }),
      call("delegate")
    ]

    assert RecordHint.parked_wait_lines(turns) == []
  end

  test "a resumed job reads its requester's answer at the tail until it ends" do
    turns = [
      call("done"),
      obs("resume", %{requester_answer: "1024x768, landscape", from_job: "job-parent"})
    ]

    %{line: line} = RecordHint.build(turns)
    assert line =~ "your requester ANSWERED"
    assert line =~ "1024x768, landscape"
    assert line =~ "do not re-ask"
  end

  test "no parked line, no answer line, when nothing parked or answered" do
    assert RecordHint.parked_wait_lines([]) == []
    assert RecordHint.requester_answer_line([]) == nil

    turns = [
      call("delegate"),
      obs("delegate", %{sub_job_id: "job-1", completed: true, result: "fine"})
    ]

    %{line: line} = RecordHint.build(turns)
    refute (line || "") =~ "PARKED"
    refute (line || "") =~ "ANSWERED"
  end
end
