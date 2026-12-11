# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.JobIdentity do
  @moduledoc """
  Resolves which actor is acting for a tool call made by a job. The calling job id is injected
  by the tool runner as '__job_id__', and the actor, channel, parent job, and operator flag
  are read from that job's registered context. The actor is never taken from request
  parameters. If the job id is missing or no actor is registered for the job, resolution fails
  closed with an :unattributable error. Lookup failures are recorded through the fail-soft
  reporter and treated as absent metadata.
  - resolve/1 returns {:ok, struct} on success or {:error, :unattributable, reason} on
    failure.
  - The struct holds job_id, actor, channel, parent_job, operator?, and meta.
  """

  alias Crane.ContextBuffer
  alias Crane.DataStore.Access

  @enforce_keys [:job_id, :actor]
  defstruct [:job_id, :actor, :channel, :parent_job, operator?: false, meta: %{}]

  @type t :: %__MODULE__{
          job_id: String.t(),
          actor: String.t(),
          channel: String.t() | nil,
          parent_job: String.t() | nil,
          operator?: boolean(),
          meta: map()
        }

  @spec resolve(map()) :: {:ok, t()} | {:error, :unattributable, String.t()}
  def resolve(%{"__job_id__" => job_id}) when is_binary(job_id) and job_id != "" do
    meta = job_meta(job_id)
    channel = stringify(meta[:channel])

    case meta[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok,
         %__MODULE__{
           job_id: job_id,
           actor: actor,
           channel: channel,
           parent_job: meta[:parent_job],
           operator?: Access.operator_meta?(Map.put(meta, :channel, channel)),
           meta: meta
         }}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from job #{job_id}'s registered context — this action is " <>
           "recorded against a named actor and is never taken from a parameter"}
    end
  end

  def resolve(_),
    do:
      {:error, :unattributable,
       "no calling job ('__job_id__' is injected by ToolRunner) — identity cannot be resolved"}

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("job_identity.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("job_identity.job_meta", {:exit, reason})
      %{}
  end

  defp stringify(nil), do: nil
  defp stringify(c) when is_binary(c), do: c
  defp stringify(c) when is_atom(c), do: Atom.to_string(c)
  defp stringify(c), do: to_string(c)
end
