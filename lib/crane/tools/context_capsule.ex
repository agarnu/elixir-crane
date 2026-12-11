# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ContextCapsule do
  @moduledoc """
  Implements the context_capsule tool, which writes a compact eight-section markdown snapshot
  of a job's working state so work can resume after context compaction. The job_id,
  active_task, and goal parameters are required strings, and empty job_id or active_task
  values are rejected. The other sections are optional and fall back to placeholder text when
  absent. Capsules are written to the directory set by the :context_capsule_dir application
  environment key, using a temporary file that is renamed into place.
  - execute/1 validates the parameters and writes the capsule for the given job.
  - describe/0 returns the tool name, capabilities, and parameter list.
  - render_capsule/4 builds the markdown, including a front-matter header with the job ID and
    an update timestamp.
  - The file name is the job ID with non-alphanumeric characters replaced by underscores,
    truncated to 100 characters.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:filesystem_write],
      key: ["name"],
      note:
        "the default /data/capsules is not a mounted volume, and a container started with --rm loses writes there on the next restart. CONTEXT_CAPSULE_DIR must point under a mounted volume first: the mount is the prerequisite, the permission is secondary. /health persistence.at_risk shows whether the directory persists"
    )
  end

  @default_capsule_dir "/data/capsules"

  defp capsule_dir, do: Application.get_env(:crane, :context_capsule_dir, @default_capsule_dir)

  @impl true
  def describe do
    %{
      name: "context_capsule",
      capabilities: ["context-preservation", "state-snapshot", "compaction-survival"],
      description:
        "Write a structured context capsule that captures current working state " <>
          "for resumption after context compaction. Produces a compact 8-section markdown snapshot.",
      params: [
        %{
          name: "job_id",
          type: "string",
          required: true,
          description: "job ID this capsule belongs to",
          default: nil
        },
        %{
          name: "active_task",
          type: "string",
          required: true,
          description:
            "the most important field: what is the current task (verbatim instructions + inferred intent)",
          default: nil
        },
        %{
          name: "goal",
          type: "string",
          required: true,
          description: "what we're trying to accomplish",
          default: nil
        },
        %{
          name: "completed_actions",
          type: "string",
          required: false,
          description: "numbered list of completed actions with outcomes",
          default: nil
        },
        %{
          name: "active_state",
          type: "string",
          required: false,
          description: "modified files, running processes, background tasks",
          default: nil
        },
        %{
          name: "in_progress",
          type: "string",
          required: false,
          description: "what was underway; exact error messages if blocked",
          default: nil
        },
        %{
          name: "key_decisions",
          type: "string",
          required: false,
          description: "reasoning that shouldn't be re-derived on resume",
          default: nil
        },
        %{
          name: "resolved_asks",
          type: "string",
          required: false,
          description: "questions already answered (to avoid re-answering); open requests",
          default: nil
        },
        %{
          name: "remaining_work",
          type: "string",
          required: false,
          description: "what's left — framed as context, not instructions",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"job_id" => job_id, "active_task" => active_task, "goal" => goal} = params)
      when is_binary(job_id) and is_binary(active_task) and is_binary(goal) do
    if String.trim(job_id) == "" or String.trim(active_task) == "" do
      {:error, :schema, "job_id and active_task cannot be empty"}
    else
      capsule = render_capsule(job_id, active_task, goal, params)
      write_capsule(job_id, capsule)
    end
  end

  def execute(_),
    do: {:error, :schema, "missing required params 'job_id', 'active_task', and 'goal'"}

  @doc false
  def render_capsule(job_id, active_task, goal, params) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    """
    ---
    job_id: #{job_id}
    updated: #{now}
    ---

    ## Active Task
    #{active_task}

    ## Goal
    #{goal}

    ## Completed Actions
    #{Map.get(params, "completed_actions") || "None yet."}

    ## Active State
    #{Map.get(params, "active_state") || "No tracked state."}

    ## In Progress / Blocked
    #{Map.get(params, "in_progress") || "Nothing in progress."}

    ## Key Decisions
    #{Map.get(params, "key_decisions") || "No decisions recorded."}

    ## Resolved / Pending User Asks
    #{Map.get(params, "resolved_asks") || "None."}

    ## Remaining Work
    #{Map.get(params, "remaining_work") || "Not specified."}
    """
  end

  defp write_capsule(job_id, content) do
    safe_id =
      job_id
      |> String.replace(~r/[^a-zA-Z0-9_\-]/, "_")
      |> String.slice(0, 100)

    path = Path.join(capsule_dir(), "#{safe_id}.md")
    tmp_path = path <> ".tmp"

    with :ok <- File.mkdir_p(capsule_dir()),
         :ok <- File.write(tmp_path, content),
         :ok <- File.rename(tmp_path, path) do
      {:ok, %{path: path, job_id: job_id, bytes: byte_size(content)}}
    else
      {:error, reason} ->
        File.rm(tmp_path)
        {:error, :execution, "capsule write failed: #{inspect(reason)}"}
    end
  end
end
