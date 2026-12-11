# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.PipelineRead do
  @moduledoc """
  Read-only tool that returns one governance pipeline in full so a voter can review it before
  taking a position. It renders the pipeline's metadata, its positions, and every subject
  field, with each string or encoded structure cut to a fixed maximum length. When the subject
  names an actor or a trial job, it also attaches that actor's soul document and the trial
  job's record. Job records that the proposal points to are listed as context entries and can
  be read individually, optionally from a given step, but only if the proposal references
  them. Failures come back as tagged error tuples instead of raising.
  - execute/1 returns the whole proposal, or one referenced job record when job is given
  - readable_jobs/1 lists the job ids that may be opened: those the proposal references plus
    its trial job
  - Subject fields are capped at 6000 characters and soul bodies at 12000
  """

  @behaviour Crane.Tool

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{Pipeline, PipelineServer, VoteContext}

  @field_max 6_000
  @soul_max 12_000

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_read, :registry_read, :filesystem_read, :job_record_read],
      note:
        "reads one pipeline's subject whole, the actor's soul it names, its trial job and one record it points to per call; writes nothing"
    )
  end

  @impl true
  def describe do
    %{
      name: "pipeline_read",
      capabilities: ["vote-subject-reading", "governance-record-reading"],
      description:
        "Read one governance pipeline WHOLE before you vote on it: every subject field untruncated, the positions " <>
          "so far, and — when it names them — the actor's soul and the trial job's record. The result lists the " <>
          "records the proposal points to (context); read one with job=<id> (add from=<n> to continue a long " <>
          "record). Params: pipeline (the id, e.g. pipe-graph_patch-…); job (optional, one of the context ids); " <>
          "from (optional, with job). Read-only.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "pipeline" => %{"type" => "string", "description" => "the pipeline id"},
          "job" => %{
            "type" => "string",
            "description" =>
              "a job the proposal points to (from the context list): return its record instead"
          },
          "from" => %{
            "type" => "integer",
            "description" => "with job: continue the record from this step number"
          }
        },
        "required" => ["pipeline"]
      }
    }
  end

  @impl true
  def execute(%{"pipeline" => id} = params) when is_binary(id) and id != "" do
    server = Map.get(params, "__server__", PipelineServer)

    case PipelineServer.get(server, String.trim(id)) do
      %Pipeline{} = p ->
        case Map.get(params, "job") do
          job when is_binary(job) and job != "" ->
            record_of(p, String.trim(job), Map.get(params, "from"))

          _ ->
            whole(p)
        end

      nil ->
        {:error, :execution,
         "no pipeline '#{id}' — governance_board lists the open ones you are in scope for"}
    end
  rescue
    e -> {:error, :execution, "pipeline_read failed: #{Exception.message(e)}"}
  catch
    :exit, reason -> {:error, :execution, "pipeline_read failed: #{inspect(reason)}"}
  end

  def execute(_), do: {:error, :schema, "pipeline_read needs pipeline: the pipeline id"}

  @spec readable_jobs(Pipeline.t()) :: [String.t()]
  def readable_jobs(%Pipeline{} = p) do
    trial =
      if is_binary(subject(p, "trial_job")),
        do: [String.downcase(subject(p, "trial_job"))],
        else: []

    Enum.uniq(VoteContext.job_refs(p) ++ trial)
  end

  defp subject(%Pipeline{subject: %{} = subject}, key), do: Map.get(subject, key)
  defp subject(_, _), do: nil

  defp whole(%Pipeline{} = p) do
    actor = subject(p, "actor") || subject(p, "actor_id")
    refs = VoteContext.refs(p)

    {:ok,
     %{
       pipeline: render(p),
       soul: if(is_binary(actor), do: soul(actor)),
       trial: if(is_binary(subject(p, "trial_job")), do: trial(subject(p, "trial_job"))),
       context:
         case refs do
           [] -> nil
           refs -> Enum.map(refs, &context_entry(p, &1))
         end
     }
     |> Enum.reject(fn {_, v} -> is_nil(v) end)
     |> Map.new()}
  end

  defp context_entry(%Pipeline{id: id}, "job-" <> _ = job),
    do: %{record: job, read: "pipeline_read pipeline=\"#{id}\" job=\"#{job}\""}

  defp context_entry(_p, "pipe-" <> _ = other),
    do: %{record: other, read: "pipeline_read pipeline=\"#{other}\""}

  defp context_entry(_p, other),
    do: %{record: other, read: "named by the proposal; no reader on this channel"}

  defp record_of(%Pipeline{id: id} = p, job, from) do
    allowed = readable_jobs(p)

    if String.downcase(job) in allowed do
      params = %{"action" => "get", "job_id" => job}
      params = if from, do: Map.put(params, "from", from), else: params

      case Crane.Tools.JobRecord.execute(params) do
        {:ok, r} ->
          {:ok, %{pipeline: id, job: job, record: r}}

        {:error, _, msg} ->
          {:error, :execution, "pipeline_read: the record of #{job} could not be read: #{msg}"}

        other ->
          {:error, :execution,
           "pipeline_read: the record of #{job} could not be read: #{inspect(other, limit: 10)}"}
      end
    else
      {:error, :schema,
       "pipeline_read reads only the records the proposal points to" <>
         case allowed do
           [] -> " — #{id} points to none; its subject is the whole proposal"
           ids -> ": #{Enum.join(ids, ", ")}. Pass one of those as job."
         end}
    end
  end

  defp render(%Pipeline{} = p) do
    %{
      id: p.id,
      kind: to_string(p.kind),
      status: to_string(p.status),
      proposed_by: p.proposed_by,
      proposed_at: p.proposed_at && to_string(p.proposed_at),
      threshold: inspect(p.threshold),
      electorate: p.scope && p.scope.descriptor["electorate"],
      roster: (p.scope && p.scope.descriptor["roster"]) || [],
      positions:
        p
        |> Pipeline.effective_positions()
        |> Enum.map(fn {a, r} -> %{actor: a, stance: to_string(r.stance), defense: r.defense} end),
      subject: subject_fields(p.subject)
    }
  end

  defp subject_fields(subject) when is_map(subject),
    do: Map.new(subject, fn {k, v} -> {k, field(v)} end)

  defp subject_fields(subject), do: field(subject)

  defp field(v) when is_binary(v), do: String.slice(v, 0, @field_max)

  defp field(v) when is_map(v) or is_list(v),
    do: v |> Jason.encode!() |> String.slice(0, @field_max)

  defp field(v), do: v

  defp soul(actor) do
    case EDS.get_soul(actor) do
      nil ->
        %{actor: actor, found: false}

      s ->
        path = s[:path] || Path.join([EDS.actors_root(), actor, "soul.md"])

        body =
          cond do
            is_binary(path) and File.exists?(path) -> File.read!(path)
            is_binary(s[:body]) -> s[:body]
            true -> ""
          end

        %{
          actor: actor,
          found: true,
          status: s[:status],
          agency_level: s[:agency_level],
          capabilities: s[:capabilities] || [],
          neighborhood: s[:neighborhood] || [],
          soul: String.slice(body, 0, @soul_max)
        }
    end
  rescue
    _ -> %{actor: actor, found: false}
  end

  defp trial(job_id) do
    case Crane.Tools.JobRecord.execute(%{"action" => "get", "job_id" => job_id}) do
      {:ok, r} -> r
      other -> %{job_id: job_id, unreadable: inspect(other, limit: 10)}
    end
  rescue
    _ -> %{job_id: job_id, unreadable: true}
  end
end
