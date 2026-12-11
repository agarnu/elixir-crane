# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.TierGrant do
  @moduledoc """
  Manages grants that let a job draw on the escalation model tier, identified by the action
  model_tier:escalate. Admission is resolved per job from its candidate profile grants, and
  the first matching mandate or privilege is returned, with its use recorded in the registries
  unless recording is disabled. Lookup errors and exits resolve to no admission, so a job
  without a valid grant stays on the ordinary tier. The module also issues and revokes
  escalation mandates, and it writes escalation and unavailability events to the job's event
  log when the job is registered.
  - admission/2 returns {:ok, admission} or :none for a job
  - escalated?/1 reports whether a job currently holds an escalation admission
  - note_escalated/5 and note_unavailable/4 log and append tier events
  - open/2 issues an escalation mandate for a profile scope or job holder
  - close/3 revokes an escalation mandate and rejects other action types
  """

  require Logger

  alias Crane.{ContextBuffer, EventLog, Mandate}
  alias Crane.Mandate.{Gate, PrivilegeRegistry, Registry}
  alias Crane.Vendor.ProfileGrant

  @action "model_tier:escalate"
  @tier "escalation"

  @type admission ::
          {:mandate, Mandate.t()} | {:privilege, Crane.Mandate.Privilege.t()} | {:signal, atom()}

  @spec action() :: String.t()
  def action, do: @action

  @spec instance() :: map()
  def instance, do: %{"tier" => @tier}

  @spec admission(String.t() | nil, keyword()) :: {:ok, admission()} | :none
  def admission(job_id, opts \\ [])

  def admission(job_id, opts) when is_binary(job_id) do
    ctx = Gate.context_for(job_id)
    channel = Map.get(ctx, :channel)
    record? = Keyword.get(opts, :record, true)
    inst = instance()

    job_id
    |> ProfileGrant.candidates(ctx)
    |> Enum.find_value(:none, fn {_rung, holder} ->
      case ProfileGrant.key_for(@action, holder, inst, channel) do
        {:mandate, m} = key ->
          if record?, do: Registry.use(m.id, %{job: job_id, channel: channel, tier: @tier})
          {:ok, key}

        {:privilege, p} = key ->
          if record?,
            do: PrivilegeRegistry.note_used(p, %{job: job_id, channel: channel, tier: @tier})

          {:ok, key}

        nil ->
          nil
      end
    end)
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  def admission(_job_id, _opts), do: :none

  @spec escalated?(String.t() | nil) :: boolean()
  def escalated?(job_id), do: match?({:ok, _}, admission(job_id, record: false))

  @doc false
  def note_escalated(job_id, admission, vendor, model, detail \\ %{}) do
    standing_in = if p = detail[:fallback_for], do: ", fallback for #{p}", else: ""

    Logger.info(
      "[tier_grant] #{job_id} draws #{model} (#{vendor}, :escalation#{standing_in}) under #{describe(admission)}"
    )

    safe_append(
      job_id,
      "model_tier_escalated",
      Map.merge(detail, %{
        tier: @tier,
        vendor: vendor,
        model: model,
        admission: describe(admission)
      })
    )
  end

  @doc false
  def note_unavailable(job_id, admission, vendor, reason) do
    Logger.warning(
      "[tier_grant] #{job_id} holds #{describe(admission)} but the escalation tier is unavailable " <>
        "for #{vendor} (#{reason}) — ordinary draw used"
    )

    safe_append(job_id, "model_tier_unavailable", %{
      tier: @tier,
      vendor: vendor,
      reason: reason,
      admission: describe(admission)
    })
  end

  @spec describe(admission()) :: String.t()
  def describe({:mandate, %Mandate{id: id, source: %{type: t}, holder: "segment:" <> _ = h}}),
    do: "mandate:#{id} (#{t}) #{h}"

  def describe({:mandate, %Mandate{id: id, source: %{type: t}}}), do: "mandate:#{id} (#{t})"
  def describe({:privilege, %{id: id, holder: "segment:" <> _ = h}}), do: "privilege:#{id} #{h}"
  def describe({:privilege, %{id: id}}), do: "privilege:#{id}"
  def describe({:signal, signal}) when is_atom(signal), do: "signal:#{signal}"
  def describe(other), do: inspect(other)

  @spec open(ProfileGrant.scope() | String.t(), keyword()) ::
          {:ok, Mandate.t()} | {:error, term()}
  def open(scope, opts \\ []) do
    with {:ok, h} <- ProfileGrant.holder(scope) do
      by = Keyword.get(opts, :by, "operator")

      cycle =
        case h do
          "segment:job:" <> j -> %{type: :job, ref: j}
          _ -> %{type: :window, ref: nil}
        end

      Registry.issue(%{
        action: @action,
        instance: instance(),
        holder: h,
        source: %{type: :authority, ref: by},
        cycle: cycle,
        ttl_seconds: Keyword.get(opts, :ttl_seconds),
        issued_by: by,
        note: Keyword.get(opts, :note)
      })
    end
  end

  @spec close(String.t(), String.t(), String.t()) :: {:ok, Mandate.t()} | {:error, term()}
  def close(mandate_id, by \\ "operator", reason \\ "closed") do
    case Registry.get(mandate_id) do
      %Mandate{action: @action} -> Registry.revoke(mandate_id, by, reason)
      %Mandate{} -> {:error, :not_a_tier_grant}
      nil -> {:error, :not_found}
    end
  end

  defp safe_append(job_id, type, payload) do
    if registered?(job_id), do: EventLog.append("job:#{job_id}", type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp registered?(job_id) do
    is_map(ContextBuffer.get_job_meta(job_id))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
