# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.OperatorSignoff do
  @moduledoc """
  Lets an operator record a vote on an open mandate petition on behalf of the arbiter seated
  for that pipeline. A pipeline counts only if it is of the mandate kind, is open, and names a
  protected principal as its arbiter. Before casting, the module requires the calling channel
  to have operator trust and, unless configured otherwise, to differ from the channel that
  asked for the mandate. The vote is recorded through the pipeline server with a defense
  string, an audit entry is written, and a plain-language outcome note is returned.
  - awaiting/1 lists open mandate pipelines that have a seated arbiter, oldest first.
  - awaiting_proposals/1 renders those pipelines as proposals.
  - operator_seated?/1 reports whether a pipeline has a seated arbiter.
  - decide/4 casts an :assent or :dissent vote for the seated arbiter after the channel and
    ownership checks pass.
  - The :operator_signoff_same_channel application key permits same-channel sign-off when set
    to :allow; otherwise it is closed.
  """

  alias Crane.Governance.{Pipeline, PipelineServer, Protected}
  alias Crane.Mandate.{Petition, Proposal}

  @kind :mandate

  @spec awaiting(keyword()) :: [Pipeline.t()]
  def awaiting(opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)

    server
    |> PipelineServer.list()
    |> Enum.filter(&operator_seated?/1)
    |> Enum.sort_by(& &1.proposed_at)
  end

  @spec awaiting_proposals(keyword()) :: [map()]
  def awaiting_proposals(opts \\ []), do: awaiting(opts) |> Enum.map(&Proposal.render/1)

  @spec operator_seated?(Pipeline.t()) :: boolean()
  def operator_seated?(%Pipeline{kind: @kind, status: :open} = p),
    do: not is_nil(seated_arbiter(p))

  def operator_seated?(_), do: false

  @spec decide(String.t() | nil, :assent | :dissent, String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def decide(ref, stance, channel, opts \\ []) when stance in [:assent, :dissent] do
    server = Keyword.get(opts, :server, PipelineServer)

    with :ok <- check_operator_channel(channel),
         {:ok, p, how} <- Proposal.resolve(ref, awaiting(opts)),
         :ok <- check_not_own_ask(channel, p),
         arbiter when is_binary(arbiter) <- seated_arbiter(p),
         {:ok, after_op} <- cast(server, p, arbiter, stance, opts) do
      proposal = Proposal.render(p)

      Crane.Audit.log(channel || "unknown", "operator_signoff_cast", %{
        pipeline: p.id,
        arbiter: arbiter,
        stance: stance,
        resolved_by: how,
        status: after_op.status
      })

      {:ok,
       %{
         decided: true,
         stance: to_string(stance),
         as: arbiter,
         resolved_by: how,
         proposal: proposal,
         pipeline: p.id,
         status: to_string(after_op.status),
         holder: proposal.holder,
         note: outcome_note(stance, after_op, proposal, Keyword.take(opts, [:job_live?])),
         petitioner_waiting:
           Petition.petitioner_waiting?(after_op.subject || %{}, Keyword.take(opts, [:job_live?]))
       }}
    else
      nil -> {:error, :not_operator_seated}
      {:error, _} = err -> err
    end
  end

  defp check_operator_channel(channel) when is_binary(channel) do
    case Crane.Permissions.ChannelPolicy.profile(channel) do
      %{trust: trust} = profile ->
        if Crane.Mandate.Standing.operator_trust?(profile),
          do: :ok,
          else: {:error, {:not_operator_channel, channel, trust}}

      _ ->
        {:error, {:not_operator_channel, channel, :unknown}}
    end
  end

  defp check_operator_channel(_), do: {:error, {:not_operator_channel, nil, :unknown}}

  defp check_not_own_ask(channel, %Pipeline{subject: subject}) when is_binary(channel) do
    profile = Crane.Permissions.ChannelPolicy.profile(channel) || %{}
    subject = subject || %{}
    origin = get_in(subject, ["provenance", "channel"])
    persona = Map.get(profile, :channel_actor) || channel

    cond do
      Application.get_env(:crane, :operator_signoff_same_channel, :closed) == :allow ->
        :ok

      Map.get(profile, :trust) == :operator_verified ->
        :ok

      origin == channel or subject["holder"] in [channel, persona] ->
        {:error, {:asker_cannot_grant, channel}}

      true ->
        :ok
    end
  end

  defp check_not_own_ask(_channel, _p), do: :ok

  defp seated_arbiter(%Pipeline{kind: @kind, scope: %{descriptor: d}}) when is_map(d) do
    with "arbiter" <- d["electorate"],
         arbiter when is_binary(arbiter) <- d["arbiter"],
         true <- Protected.principal?(arbiter) do
      arbiter
    else
      _ -> nil
    end
  end

  defp seated_arbiter(_), do: nil

  defp cast(server, %Pipeline{id: id}, arbiter, stance, opts) do
    defense =
      Keyword.get(opts, :defense) ||
        "recorded from #{arbiter}'s own operator channel via operator_signoff"

    case PipelineServer.position(server, id, arbiter, stance, defense: defense) do
      {:ok, %Pipeline{} = after_op} -> {:ok, after_op}
      {:error, reason} -> {:error, {:pipeline_rejected, reason}}
    end
  end

  defp outcome_note(
         :assent,
         %Pipeline{status: :passed, subject: %{"change" => %{"proposal" => id}}},
         _proposal,
         _opts
       ) do
    "Approved and recorded: the vote on #{id} has PASSED. Nothing has been applied. It still has to be " <>
      "ratified, then built into a rebuild."
  end

  defp outcome_note(:assent, %Pipeline{status: :passed, subject: subject}, proposal, opts) do
    if Petition.petitioner_waiting?(subject || %{}, opts) do
      "Approved and recorded. The petition has PASSED; #{proposal.holder} can now claim it " <>
        "(request_mandate action='claim' pipeline='#{proposal.id}') and retry the original call."
    else
      "Approved and recorded, and the petition has PASSED — but nothing will use it yet: the job " <>
        "that asked for it (#{subject["cycle_ref"]}) had already ended, and only #{proposal.holder}'s " <>
        "own call can claim it. The '#{subject["action"]}' call has NOT run. To have it run, ask for " <>
        "the original task again; a #{proposal.holder} run can claim this approval."
    end
  end

  defp outcome_note(:assent, %Pipeline{status: status}, _proposal, _opts),
    do: "Assent recorded. The petition is #{status}."

  defp outcome_note(:dissent, %Pipeline{status: status}, _proposal, _opts),
    do: "Rejection recorded. The petition is #{status}; nothing is waiting on anyone."
end
