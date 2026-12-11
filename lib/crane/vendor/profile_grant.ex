# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.ProfileGrant do
  @moduledoc """
  Grant gate for vendor profiles marked grant_required. Such a profile is closed unless a live
  vendor_profile:route key matches the job's principal, its segments (channel, plane,
  initiative, correlation root, job), or the global holder. The module decides admission,
  refuses calls with no matching key, and can steer a job to another admitted, routable
  profile. It issues and revokes grants through the mandate registries and reports the status
  of each gated profile. Refusals, steers, and skipped steers are appended to the job's event
  log.
  - require/4 returns an error when no key admits the profile.
  - admission/3 finds the first matching key and records its first use per job.
  - steer/3 switches a job to another admitted profile that is routable.
  - open/3 and close/3 issue and revoke grants.
  - status/0 lists gated profiles with their open or closed state.
  """

  use Crane.Introspectable,
    name: "vendor_profile_grants",
    summary:
      "grant-gated vendor profiles (anthropic): closed, or open to which actor/segment/global keys until when",
    via: :status

  require Logger

  alias Crane.{ContextBuffer, EventLog, Mandate}
  alias Crane.Auditor.Freeze
  alias Crane.Mandate.{Gate, PrivilegeRegistry, Registry}
  alias Crane.Vendor.Profiles

  @action "vendor_profile:route"
  @segment_prefix "segment:"
  @global_holder "segment:all"
  @segment_kinds [:channel, :plane, :initiative, :correlation_root, :job]

  @type scope :: {:actor, String.t()} | {atom(), String.t()} | :all
  @type admission ::
          {:actor | {:segment, String.t()} | :global | :health_probe,
           {:mandate, Mandate.t()} | {:privilege, Crane.Mandate.Privilege.t()} | nil}

  @spec action() :: String.t()
  def action, do: @action

  @spec instance(atom() | String.t(), String.t() | nil) :: map()
  def instance(profile_id, shape \\ nil)
  def instance(profile_id, nil), do: %{"profile" => to_string(profile_id)}

  def instance(profile_id, shape) when is_binary(shape),
    do: %{"profile" => to_string(profile_id), "shape" => shape}

  @spec holder(scope()) :: {:ok, String.t()} | {:error, :bad_scope}
  def holder(:all), do: {:ok, @global_holder}

  def holder({:actor, id}) when is_binary(id) and id != "" do
    if String.starts_with?(id, @segment_prefix), do: {:error, :bad_scope}, else: {:ok, id}
  end

  def holder({kind, value}) when kind in @segment_kinds and is_binary(value) do
    case Freeze.parse_selector({kind, value}) do
      {:ok, sel} -> {:ok, @segment_prefix <> Freeze.describe_selector(sel)}
      _ -> {:error, :bad_scope}
    end
  end

  def holder("all"), do: holder(:all)

  def holder(s) when is_binary(s) do
    case String.split(s, ":", parts: 2) do
      ["actor", id] ->
        holder({:actor, id})

      [kind, value] ->
        parse_kind(kind) |> then(&if(&1, do: holder({&1, value}), else: {:error, :bad_scope}))

      _ ->
        {:error, :bad_scope}
    end
  end

  def holder(_), do: {:error, :bad_scope}

  defp parse_kind(kind), do: Enum.find(@segment_kinds, &(Atom.to_string(&1) == kind))

  @spec gated?(map() | atom()) :: boolean()
  def gated?(%{grant_required: true}), do: true
  def gated?(%{}), do: false

  def gated?(profile_id) when is_atom(profile_id) do
    case Profiles.fetch(profile_id) do
      {:ok, p} -> gated?(p)
      _ -> false
    end
  end

  def gated?(_), do: false

  @spec require(String.t() | nil, map(), map(), keyword()) ::
          :ok | {:error, {:profile_grant_required, atom()}}
  def require(job_id, profile, params \\ %{}, opts \\ [])

  def require(job_id, %{id: profile_id} = profile, params, opts) do
    cond do
      not gated?(profile) ->
        :ok

      Map.get(params || %{}, "__health_probe__") == true and any_live?(profile_id) ->
        :ok

      match?({:ok, _}, admission(job_id, profile_id, shape: Keyword.get(opts, :shape))) ->
        :ok

      true ->
        Logger.info(
          "[profile_grant] #{inspect(job_id)} refused #{inspect(profile_id)}: no vendor_profile:route key at any scope"
        )

        safe_append(job_id, "vendor_profile_refused", %{profile: profile_id, action: @action})
        {:error, {:profile_grant_required, profile_id}}
    end
  end

  @spec admission(String.t() | nil, atom(), keyword()) :: {:ok, admission()} | :none
  def admission(job_id, profile_id, opts \\ []) when is_atom(profile_id) do
    ctx = if is_binary(job_id), do: Gate.context_for(job_id), else: %{}
    channel = Map.get(ctx, :channel)
    record? = Keyword.get(opts, :record, true)
    inst = instance(profile_id, Keyword.get(opts, :shape))

    job_id
    |> candidates(ctx)
    |> Enum.find_value(:none, fn {rung, holder} ->
      case key_for(@action, holder, inst, channel) do
        {:mandate, m} = key ->
          if record? and first_use?(job_id, m.id),
            do:
              Registry.use(m.id, %{job: job_id, channel: channel, profile: to_string(profile_id)})

          {:ok, {rung, key}}

        {:privilege, p} = key ->
          if record? and first_use?(job_id, p.id),
            do:
              PrivilegeRegistry.note_used(p, %{
                job: job_id,
                channel: channel,
                profile: to_string(profile_id)
              })

          {:ok, {rung, key}}

        nil ->
          nil
      end
    end)
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  defp first_use?(job_id, key_id) when is_binary(job_id) do
    used = Map.get(job_meta(job_id), :profile_keys_used, [])

    if key_id in used do
      false
    else
      ContextBuffer.merge_job_meta(job_id, %{profile_keys_used: [key_id | used]})
      true
    end
  end

  defp first_use?(_job_id, _key_id), do: true
  @doc false
  def candidates(job_id, ctx) do
    meta = if is_binary(job_id), do: job_meta(job_id), else: %{}
    principal = Map.get(ctx, :principal)

    actor =
      if is_binary(principal) and principal != "" and
           not String.starts_with?(principal, @segment_prefix),
         do: [{:actor, principal}],
         else: []

    attrs = %{
      channel: Map.get(ctx, :channel),
      plane: meta[:plane_id],
      initiative: meta[:orchestrator_initiative],
      correlation_root: meta[:correlation_root],
      job: job_id
    }

    segments =
      for kind <- @segment_kinds,
          value = Map.get(attrs, kind),
          is_binary(value) and value != "",
          {:ok, h} <- [holder({kind, value})],
          do: {{:segment, h}, h}

    actor ++ segments ++ [{:global, @global_holder}]
  end

  @doc false
  def key_for(action, holder, inst, channel) do
    case Registry.check(action, inst, holder) do
      {:ok, m} ->
        {:mandate, m}

      _ ->
        case PrivilegeRegistry.check(action, inst, holder, channel: channel) do
          {:ok, p} -> {:privilege, p}
          _ -> nil
        end
    end
  end

  @spec any_live?(atom()) :: boolean()
  def any_live?(profile_id), do: live_keys(profile_id) != []

  @spec steer(String.t() | nil, atom(), String.t() | nil) :: {:steered, atom()} | :unchanged
  def steer(job_id, deployment_profile, shape \\ nil)

  def steer(job_id, deployment_profile, shape) when is_binary(job_id) do
    Profiles.configured_ids()
    |> Enum.reject(&(&1 == deployment_profile))
    |> Enum.find(fn id ->
      gated?(id) and match?({:ok, _}, admission(job_id, id, record: false, shape: shape))
    end)
    |> case do
      nil ->
        :unchanged

      id ->
        if Crane.Vendor.ProfileHealth.routable?(id) do
          note_steered(job_id, id, deployment_profile)
          {:steered, id}
        else
          note_skipped(job_id, id, deployment_profile)
          :unchanged
        end
    end
  rescue
    _ -> :unchanged
  catch
    :exit, _ -> :unchanged
  end

  def steer(_job_id, _deployment_profile, _shape), do: :unchanged

  defp note_steered(job_id, id, from) do
    case job_meta(job_id) do
      %{profile_steered: ^id} ->
        :ok

      %{} = _meta ->
        ContextBuffer.merge_job_meta(job_id, %{profile_steered: id})
        safe_append(job_id, "vendor_profile_steered", %{profile: id, from: from, action: @action})

        Logger.info(
          "[profile_grant] #{job_id} planner steered #{inspect(from)} -> #{inspect(id)}"
        )

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_skipped(job_id, id, from) do
    case job_meta(job_id) do
      %{profile_steer_skipped: ^id} ->
        :ok

      %{} ->
        info = Crane.Vendor.ProfileHealth.down_info(id) || %{}
        ContextBuffer.merge_job_meta(job_id, %{profile_steer_skipped: id})

        safe_append(job_id, "vendor_profile_steer_skipped", %{
          profile: id,
          fallback: from,
          cause: Map.get(info, :cause),
          action: @action
        })

        Logger.info(
          "[profile_grant] #{job_id} not steered to #{inspect(id)}: profile down (#{inspect(Map.get(info, :cause))})"
        )

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def note_fallback(job_id, steered, deployment_profile, reason) do
    Logger.warning(
      "[profile_grant] #{job_id} steered step on #{inspect(steered)} failed (#{inspect(reason)}) — " <>
        "retrying on #{inspect(deployment_profile)}"
    )

    text = if is_binary(reason), do: reason, else: inspect(reason)

    safe_append(job_id, "vendor_profile_steer_fallback", %{
      profile: steered,
      fallback: deployment_profile,
      reason: String.slice(text, 0, 300),
      reason_clipped: String.length(text) > 300
    })
  end

  @spec open(atom(), scope() | String.t(), keyword()) :: {:ok, Mandate.t()} | {:error, term()}
  def open(profile_id, scope, opts \\ []) when is_atom(profile_id) do
    shape = Keyword.get(opts, :shape)

    with true <-
           gated?(profile_id) or not configured?(profile_id) || {:error, {:not_gated, profile_id}},
         true <-
           is_nil(shape) or Crane.Routing.ProfileShape.known?(shape) ||
             {:error, {:unknown_shape, shape}},
         {:ok, h} <- holder(scope) do
      cycle =
        case scope do
          {:job, j} -> %{type: :job, ref: j}
          "job:" <> j -> %{type: :job, ref: j}
          _ -> %{type: :window, ref: nil}
        end

      by = Keyword.get(opts, :by, "operator")

      Registry.issue(%{
        action: @action,
        instance: instance(profile_id, shape),
        holder: h,
        source: %{type: :authority, ref: by},
        cycle: cycle,
        ttl_seconds: Keyword.get(opts, :ttl_seconds),
        issued_by: by,
        note: Keyword.get(opts, :note)
      })
    end
  end

  defp configured?(profile_id), do: match?({:ok, _}, Profiles.fetch(profile_id))

  @spec close(String.t(), String.t(), String.t()) :: {:ok, Mandate.t()} | {:error, term()}
  def close(mandate_id, by \\ "operator", reason \\ "closed") do
    case Registry.get(mandate_id) do
      %Mandate{action: @action} -> Registry.revoke(mandate_id, by, reason)
      %Mandate{} -> {:error, :not_a_profile_grant}
      nil -> {:error, :not_found}
    end
  end

  @spec status() :: %{profiles: [map()]}
  def status do
    profiles =
      for id <- Profiles.configured_ids(), gated?(id) do
        keys = live_keys(id)
        %{profile: id, state: if(keys == [], do: :closed, else: :open), keys: keys}
      end

    %{profiles: profiles}
  end

  defp live_keys(profile_id) do
    inst = instance(profile_id)
    now = DateTime.utc_now()

    mandates =
      Registry.list(action: @action, status: :active)
      |> Enum.filter(
        &(Mandate.live?(&1, now) and Mandate.fits?(&1, @action, with_shape(inst, &1)))
      )
      |> Enum.map(fn m ->
        %{
          kind: :mandate,
          id: m.id,
          holder: m.holder,
          scope: scope_of(m.holder),
          shape: shape_of(m),
          expires_at: m.expires_at,
          note: m.note
        }
      end)

    privileges =
      PrivilegeRegistry.list(status: :active)
      |> Enum.filter(&Crane.Mandate.Privilege.fits?(&1, @action, with_shape(inst, &1)))
      |> Enum.map(fn p ->
        %{
          kind: :privilege,
          id: p.id,
          holder: p.holder,
          scope: scope_of(p.holder),
          shape: shape_of(p),
          expires_at: nil,
          note: p.note
        }
      end)

    mandates ++ privileges
  rescue
    e ->
      Crane.FailSoft.record("profile_grant.live_keys", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("profile_grant.live_keys", {:exit, reason})
      []
  end

  defp with_shape(inst, %{instance: %{"shape" => s}}), do: Map.put(inst, "shape", s)
  defp with_shape(inst, _key), do: inst

  defp shape_of(%{instance: %{"shape" => s}}) when is_binary(s), do: s
  defp shape_of(_key), do: nil

  defp scope_of(@global_holder), do: :global
  defp scope_of(@segment_prefix <> _), do: :segment
  defp scope_of(_), do: :actor

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("profile_grant.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("profile_grant.job_meta", {:exit, reason})
      %{}
  end

  defp safe_append(job_id, type, payload) when is_binary(job_id) do
    if is_map(ContextBuffer.get_job_meta(job_id)),
      do: EventLog.append("job:#{job_id}", type, payload)

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_append(_job_id, _type, _payload), do: :ok
end
