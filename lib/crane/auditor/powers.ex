# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Powers do
  @moduledoc """
  Defines the emergency levers the auditor role can pull and applies an exercised lever to the
  matching subsystem. Levers are either unilateral (freeze, unfreeze, release_freeze) or
  committee-only, and committee-only levers require a unanimous or majority basis. Each act is
  checked for a valid warrant and basis, applied, and then recorded to the event stream, the
  audit log, and the warning log. Kill requests are refused when the job's channel is
  protected and the edge exemption applies, and override, restore, and audit-extension levers
  require an explicit reason.
  - levers/0 lists every lever name, unilateral ones first.
  - parse_lever/1 accepts an atom or string and returns the matching lever or an unknown-lever
    error.
  - exercise/4 validates the warrant and basis, applies the lever, records the act, and
    returns the outcome.
  - Named guards (kill_guard, override_guard, grant_guard, cascade_guard, evolution) can be
    set to observe or enforce mode through set_guard_mode.
  - The pipeline server, job metadata reader, and event emitter are read from application
    config with defaults.
  """

  require Logger

  alias Crane.Auditor.{Freeze, Warrant}

  @unilateral [:freeze, :unfreeze, :release_freeze]
  @committee [
    :kill_job,
    :revoke_privilege,
    :release_cascade_hold,
    :hold_correlations,
    :withdraw_petition,
    :set_guard_mode,
    :clear_audit_gate,
    :extend_audit_gate,
    :restore_pipeline,
    :override_pipeline
  ]
  @stream "auditor:public"
  @default_reason "auditor emergency act"
  @guards %{
    "kill_guard" => Crane.KillGuard,
    "override_guard" => Crane.Governance.OverrideGuard,
    "grant_guard" => Crane.Governance.GrantGuard,
    "cascade_guard" => Crane.Governance.CascadeGuard,
    "evolution" => Crane.Evolution
  }

  def levers, do: @unilateral ++ @committee

  def unilateral, do: @unilateral

  def committee_only, do: @committee

  @spec parse_lever(term()) :: {:ok, atom()} | {:error, {:unknown_lever, term()}}
  def parse_lever(lever)
      when (is_atom(lever) and lever in @unilateral) or (is_atom(lever) and lever in @committee),
      do: {:ok, lever}

  def parse_lever(lever) when is_binary(lever) do
    case Enum.find(levers(), &(to_string(&1) == lever)) do
      nil -> {:error, {:unknown_lever, lever}}
      l -> {:ok, l}
    end
  end

  def parse_lever(other), do: {:error, {:unknown_lever, other}}

  @spec exercise(Warrant.t(), atom() | String.t(), map(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def exercise(warrant, lever, args \\ %{}, opts \\ []) when is_map(args) do
    basis = Keyword.get(opts, :basis, :unilateral)

    reason =
      Keyword.get(opts, :reason) || Map.get(args, :reason) || Map.get(args, "reason") ||
        @default_reason

    with {:ok, lever} <- parse_lever(lever),
         {:ok, principal} <- Warrant.validate(warrant),
         :ok <- check_basis(lever, basis) do
      result = apply_lever(lever, warrant, principal, args, reason)

      record(opts, %{
        lever: lever,
        by: principal,
        basis: basis,
        args: Crane.JsonSafe.sanitize(Map.drop(args, [:reason])),
        reason: reason,
        outcome: Crane.JsonSafe.sanitize(result)
      })

      result
    end
  end

  defp check_basis(lever, _basis) when lever in @unilateral, do: :ok
  defp check_basis(_lever, basis) when basis in [:unanimous, :majority], do: :ok
  defp check_basis(lever, basis), do: {:error, {:committee_basis_required, lever, basis}}

  defp apply_lever(:freeze, warrant, _principal, args, reason) do
    case Freeze.freeze(warrant,
           reason: reason,
           exempt: List.wrap(arg(args, :exempt, [])),
           include_interactive: arg(args, :include_interactive, false) == true
         ) do
      :ok -> {:ok, :frozen}
      err -> err
    end
  end

  defp apply_lever(:unfreeze, warrant, _principal, args, _reason) do
    case Freeze.unfreeze(warrant, arg(args, :target) || arg(args, :selector)) do
      :ok -> {:ok, :unfrozen}
      err -> err
    end
  end

  defp apply_lever(:release_freeze, warrant, _principal, _args, reason) do
    Freeze.release(warrant, reason)
  end

  defp apply_lever(:kill_job, _warrant, principal, args, reason) do
    case arg(args, :target) || arg(args, :job_id) do
      job when is_binary(job) ->
        meta = job_meta(job)

        case Map.get(meta, :channel) || Map.get(meta, "channel") do
          channel when is_binary(channel) ->
            if Crane.Governance.Protected.channel?(channel) and
                 Crane.Governance.EdgeExemption.edge?(meta) do
              Crane.Governance.Protected.refuse(:kill_job, job, %{
                channel: channel,
                by: principal,
                reason: reason
              })
            else
              do_kill(job, principal, reason)
            end

          _ ->
            do_kill(job, principal, reason)
        end

      _ ->
        {:error, :target_required}
    end
  end

  defp apply_lever(:revoke_privilege, _warrant, principal, args, reason) do
    case arg(args, :target) || arg(args, :id) do
      id when is_binary(id) -> Crane.Mandate.PrivilegeRegistry.revoke(id, principal, reason)
      _ -> {:error, :target_required}
    end
  end

  defp apply_lever(:release_cascade_hold, _warrant, principal, _args, _reason) do
    Crane.AuditGate.release_correlations(principal)
  end

  defp apply_lever(:hold_correlations, _warrant, principal, args, _reason) do
    roots = List.wrap(arg(args, :target) || arg(args, :roots))

    case Crane.AuditGate.hold_correlations(principal, roots) do
      :ok -> {:ok, {:held, roots}}
      err -> err
    end
  end

  defp apply_lever(:withdraw_petition, _warrant, principal, args, reason) do
    case arg(args, :target) || arg(args, :pipeline) do
      id when is_binary(id) -> Crane.Governance.PipelineServer.withdraw(id, principal, reason)
      _ -> {:error, :target_required}
    end
  end

  defp apply_lever(:set_guard_mode, _warrant, _principal, args, _reason) do
    with {:ok, {guard, mode}} <- guard_and_mode(args) do
      {:ok, {guard, mode, guard.set_mode(mode)}}
    end
  end

  defp apply_lever(:clear_audit_gate, _warrant, principal, _args, _reason) do
    Crane.AuditGate.clear_audit(principal)
  end

  defp apply_lever(:extend_audit_gate, _warrant, _principal, _args, @default_reason),
    do: {:error, :reason_required}

  defp apply_lever(:extend_audit_gate, _warrant, principal, args, reason) do
    case audit_duration(arg(args, :target) || arg(args, :duration)) do
      {:ok, duration} -> Crane.AuditGate.extend_audit(principal, duration, reason)
      :error -> {:error, :bad_duration}
    end
  end

  defp apply_lever(lever, _warrant, _principal, _args, @default_reason)
       when lever in [:restore_pipeline, :override_pipeline],
       do: {:error, :reason_required}

  defp apply_lever(:restore_pipeline, warrant, _principal, args, reason) do
    case arg(args, :target) || arg(args, :pipeline) do
      id when is_binary(id) ->
        case Crane.Governance.PipelineServer.restore_override(
               pipeline_server(),
               id,
               warrant,
               reason
             ) do
          {:ok, p} -> {:ok, {:restored, p.id, p.status}}
          err -> err
        end

      _ ->
        {:error, :target_required}
    end
  end

  defp apply_lever(:override_pipeline, warrant, principal, args, reason) do
    alias Crane.Governance.{Pipeline, PipelineServer}

    server = pipeline_server()

    with {:ok, {id, outcome}} <- pipeline_and_outcome(args),
         %Pipeline{} = p <- PipelineServer.get(server, id) || {:error, :not_found},
         false <-
           Pipeline.external_position?(p) &&
             {:error, {:outside_reach, :operator_or_engineer_position}},
         {:ok, record} <- PipelineServer.contemplate_override(server, id, principal),
         {:ok, done} <-
           PipelineServer.override(server, id, principal, outcome, reason,
             auditor_warrant: warrant,
             seen: record.seen
           ) do
      {:ok, {:overridden, done.id, to_string(record.class)}}
    end
  end

  defp pipeline_server,
    do: Application.get_env(:crane, :auditor_pipeline_server, Crane.Governance.PipelineServer)

  defp pipeline_and_outcome(args) do
    {id, outcome} =
      case arg(args, :target) || arg(args, :pipeline) do
        t when is_binary(t) ->
          case String.split(t, ":", parts: 2) do
            [id, outcome] -> {id, outcome}
            [id] -> {id, arg(args, :outcome)}
          end

        _ ->
          {nil, nil}
      end

    cond do
      not is_binary(id) or id == "" -> {:error, :target_required}
      not is_binary(outcome) or String.trim(outcome) == "" -> {:error, :outcome_required}
      true -> {:ok, {id, String.trim(outcome)}}
    end
  end

  @doc false
  def audit_duration(d) when is_integer(d) and d > 0, do: {:ok, d * 1000}

  def audit_duration(d) when is_binary(d) do
    case Regex.run(~r/^\s*(indefinite|(\d+)\s*([smhd]?))\s*$/i, d) do
      [_, "indefinite"] ->
        {:ok, :indefinite}

      [_, _, n, unit] ->
        {:ok, String.to_integer(n) * unit_ms(String.downcase(unit))}

      _ ->
        if String.downcase(String.trim(d)) == "indefinite", do: {:ok, :indefinite}, else: :error
    end
    |> case do
      {:ok, 0} -> :error
      other -> other
    end
  end

  def audit_duration(_), do: :error

  defp unit_ms("m"), do: 60_000
  defp unit_ms("h"), do: 3_600_000
  defp unit_ms("d"), do: 86_400_000
  defp unit_ms(_), do: 1000

  defp guard_and_mode(args) do
    {guard_name, mode} =
      case arg(args, :target) do
        t when is_binary(t) ->
          case String.split(t, ":", parts: 2) do
            [g, m] -> {g, m}
            _ -> {arg(args, :guard), arg(args, :mode)}
          end

        _ ->
          {arg(args, :guard), arg(args, :mode)}
      end

    with {:ok, guard} <- Map.fetch(@guards, to_string(guard_name)),
         m when m in ["observe", "enforce"] <- to_string(mode) do
      {:ok, {guard, String.to_existing_atom(m)}}
    else
      _ -> {:error, {:bad_guard_or_mode, guard_name, mode}}
    end
  end

  defp do_kill(job, principal, reason) do
    case Crane.JobQueue.kill_job(job, :auditor, "#{principal}: #{reason}") do
      :ok -> {:ok, {:killed, job}}
      err -> err
    end
  end

  @doc false
  def job_channel(job_id) do
    meta = job_meta(job_id)
    Map.get(meta, :channel) || Map.get(meta, "channel")
  end

  @doc false
  def job_meta(job_id) do
    reader =
      Application.get_env(:crane, :auditor_job_meta_fn, &Crane.ContextBuffer.get_job_meta/1)

    case reader.(job_id) do
      meta when is_map(meta) -> meta
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("powers.job_meta", e)
      %{}
  catch
    kind, reason ->
      Crane.FailSoft.record("powers.job_meta", {kind, reason})
      %{}
  end

  defp arg(args, key, default \\ nil),
    do: Map.get(args, key) || Map.get(args, to_string(key)) || default

  defp record(opts, payload) do
    emitter = Keyword.get(opts, :emitter, &Crane.EventLog.append/3)
    emitter.(@stream, "emergency_act", payload)
    Crane.Audit.log("auditor", "emergency_act", Map.take(payload, [:lever, :by, :basis, :reason]))

    Logger.warning(
      "[auditor] EMERGENCY ACT #{payload.lever} by #{payload.by} (#{payload.basis}): #{payload.reason} → #{inspect(payload.outcome)}"
    )

    :ok
  rescue
    e -> Logger.warning("[auditor] emergency act record failed: #{Exception.message(e)}")
  end
end
