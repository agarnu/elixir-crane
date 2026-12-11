# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PetitionPassed do
  @moduledoc """
  Notifies a running petitioner job when a mandate petition pipeline passes. When a passed
  mandate pipeline arrives, it checks the pipeline's subject for a job cycle and whether that
  job is still registered. If the job is live and not parked on the petition, it pushes an
  observation with a note into the job's context buffer, records petition_passed metadata on
  the job, and appends events to the job and governance logs. If the job is parked on the
  petition, it records a parked delivery instead. Otherwise it records an undelivered outcome
  with the reason. Exits and exceptions are caught and sent to the fail-soft recorder.
  - on_pipeline_passed/1: entry point for passed mandate pipelines; other terms are ignored
  - notice/2: decides between delivery and an unheard outcome; accepts a :job_live? override
  - note_text/2: builds the instruction text sent to the petitioner job
  """

  require Logger

  alias Crane.{ContextBuffer, EventLog}
  alias Crane.Governance.Pipeline

  @stream "governance:mandate"

  @spec on_pipeline_passed(Pipeline.t() | term()) :: :ok
  def on_pipeline_passed(%Pipeline{kind: :mandate, status: :passed} = p) do
    case notice(p) do
      {:deliver, job_id, note} ->
        if Crane.Mandate.PetitionWatch.parked_on?(job_id, p.id),
          do: record(p, job_id, true, :parked),
          else: deliver(p, job_id, note)

      {:unheard, reason, job_id} ->
        record(p, job_id, false, reason)
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("petition_passed.on_pipeline_passed", e)
      Logger.warning("[petition-passed] #{inspect(p.id)}: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition_passed.on_pipeline_passed", reason)
      :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec notice(Pipeline.t(), keyword()) ::
          {:deliver, String.t(), String.t()}
          | {:unheard, :petitioner_gone | :no_job_cycle, String.t() | nil}
  def notice(%Pipeline{subject: subject} = p, opts \\ []) do
    subject = subject || %{}

    case {subject["cycle_type"], subject["cycle_ref"]} do
      {"job", job_id} when is_binary(job_id) and job_id != "" ->
        live? = Keyword.get(opts, :job_live?, &job_live?/1)

        if live?.(job_id),
          do: {:deliver, job_id, note_text(p, subject)},
          else: {:unheard, :petitioner_gone, job_id}

      _ ->
        {:unheard, :no_job_cycle, nil}
    end
  end

  @spec note_text(Pipeline.t(), map()) :: String.t()
  def note_text(%Pipeline{id: id}, subject) do
    action = subject["action"] || "the action you petitioned for"

    "Your mandate petition #{id} PASSED while this job was running. Nothing has run under it yet: " <>
      "call request_mandate with action='claim' and pipeline '#{id}', then retry your original " <>
      "'#{action}' call with the SAME parameters. Do not open another petition for it."
  end

  defp deliver(%Pipeline{id: id, subject: subject} = p, job_id, note) do
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    ContextBuffer.push(
      job_id,
      "observation",
      %{
        ok: true,
        value: %{petition: id, status: "passed", action: subject["action"], note: note}
      },
      %{step: nil, tool_name: "petition_passed", failure_class: nil, recovered: false}
    )

    ContextBuffer.merge_job_meta(job_id, %{petition_passed: %{pipeline: id, at: at}})

    EventLog.append("job:#{job_id}", "petition_passed_noticed", %{
      pipeline: id,
      action: subject["action"],
      holder: subject["holder"]
    })

    Logger.info("[petition-passed] #{id} passed; told its running petitioner job #{job_id}")
    record(p, job_id, true, :running)
  end

  defp record(%Pipeline{id: id, subject: subject}, job_id, delivered?, reason) do
    EventLog.append(@stream, "petition_pass_delivery", %{
      pipeline: id,
      job: job_id,
      holder: (subject || %{})["holder"],
      action: (subject || %{})["action"],
      delivered: delivered?,
      reason: to_string(reason)
    })
  end

  defp job_live?(job_id), do: Elixir.Registry.lookup(Crane.JobRegistry, job_id) != []
end
