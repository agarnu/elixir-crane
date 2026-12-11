# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.IntakeReportWaitTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Channels.Intake
  alias Crane.{ContextBuffer, StepBudget}

  @moduletag :intake

  defp policy(overrides) do
    Map.merge(
      %{
        class: :interactive,
        report_after_ms: 30,
        report_every_ms: nil,
        deliver_within_ms: 100_000,
        stale_after_ms: nil
      },
      Map.new(overrides)
    )
  end

  defp running_job(after_ms) do
    job_id = "t5-#{System.unique_integer([:positive])}"
    :ok = StepBudget.register(job_id, 35)

    ContextBuffer.push(job_id, "observation", %{ok: true, value: %{"result" => "the answer"}}, %{
      tool_name: "done"
    })

    if after_ms do
      spawn(fn ->
        Process.sleep(after_ms)
        StepBudget.done(job_id)
      end)
    end

    job_id
  end

  defp collector do
    me = self()
    fn text -> send(me, {:progress, text}) end
  end

  defp collected(acc \\ []) do
    receive do
      {:progress, text} -> collected([text | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a job that finishes before the report deadline delivers silently" do
    job_id = running_job(40)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(report_after_ms: 10_000),
        poll_ms: 5,
        progress_fn: collector()
      )

    assert result == "the answer"
    assert collected() == [], "no interim note should go out before the report deadline"
  end

  test "passing the report deadline notifies once and still delivers the real answer" do
    job_id = running_job(200)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(report_after_ms: 20),
        poll_ms: 5,
        progress_fn: collector()
      )

    assert [note] = collected()
    assert note =~ "still working on this"
    assert result =~ "the answer"
    assert result =~ "took longer than expected"
  end

  test "a repeating policy keeps reporting while the job stays silent" do
    job_id = running_job(300)

    Intake.wait_for_result(job_id,
      policy: policy(class: :task, report_after_ms: 20, report_every_ms: 20),
      poll_ms: 5,
      progress_fn: collector()
    )

    notes = collected()
    assert length(notes) >= 3, "expected a repeating cadence, got #{length(notes)} note(s)"
    [first | rest] = notes
    assert first =~ "taking longer than usual"
    assert Enum.all?(rest, &(&1 =~ "still going"))
  end

  test "a one-shot policy reports once and then stays quiet" do
    job_id = running_job(300)

    Intake.wait_for_result(job_id,
      policy: policy(report_after_ms: 20, report_every_ms: nil),
      poll_ms: 5,
      progress_fn: collector()
    )

    assert length(collected()) == 1
  end

  test "the delivery bound stops the wait without killing the job" do
    job_id = running_job(nil)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(report_after_ms: 10, deliver_within_ms: 60),
        poll_ms: 5,
        progress_fn: collector()
      )

    assert result =~ "was not killed"
    assert result =~ "job log"
    assert %{used: _, max: _} = StepBudget.status(job_id)

    StepBudget.done(job_id)
  end

  test "a progress_fn that blows up cannot cost the sender the answer" do
    job_id = running_job(200)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(report_after_ms: 20),
        poll_ms: 5,
        progress_fn: fn _ -> raise "Bot API is down" end
      )

    assert result =~ "the answer"
  end

  test "a wait with no progress_fn runs its clocks silently and still delivers" do
    job_id = running_job(150)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(class: :scheduled_review, report_after_ms: 20),
        poll_ms: 5
      )

    assert result =~ "the answer"
  end

  test "a staleness alert never leaks onto the sender's progress channel" do
    job_id = running_job(200)

    Intake.wait_for_result(job_id,
      policy: policy(class: :task, report_after_ms: 10_000, stale_after_ms: 20),
      poll_ms: 5,
      progress_fn: collector()
    )

    assert collected() == [],
           "the staleness clock fired but its alert reached the sender's channel"
  end

  test "a stale wait still delivers the real answer, having changed no clock" do
    job_id = running_job(150)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(class: :scheduled_review, report_after_ms: 10_000, stale_after_ms: 20),
        poll_ms: 5
      )

    assert result == "the answer"
  end

  test "a policy with no staleness clock runs the loop unchanged" do
    job_id = running_job(60)

    result =
      Intake.wait_for_result(job_id,
        policy: policy(report_after_ms: 10_000),
        poll_ms: 5,
        progress_fn: collector()
      )

    assert result == "the answer"
    assert collected() == []
  end

  test "an unknown job_class falls back to interactive rather than crashing the wait" do
    job_id = running_job(30)

    assert Intake.wait_for_result(job_id, job_class: :nonsense, poll_ms: 5) == "the answer"
  end
end
