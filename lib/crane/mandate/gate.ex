# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Gate do
  @moduledoc """
  Decides whether a tool call may proceed. Given a tool name, its parameters and a context of
  channel, principal and job, it applies the locks that match and returns either an allow with
  the admissions that justify it, or a deny with a reason and a message for the caller.
  Admissions come from channel ceilings, standing, privileges, mandates or the authority
  route, and the gate fails closed when the mandate registry is unavailable. It also records
  denials and admissions.
  - decide/4: evaluates a tool call against channel policy, locks and admissions.
  - decide_for_job/4: builds the context from a job id, then calls decide/4.
  - require/4: checks an action and instance for a principal and returns the admission.
  - complete/4: consumes an action-cycle mandate once the action finishes.
  - context_for/2: reads a job's channel and principal, with overrides.
  """

  require Logger

  alias Crane.{ContextBuffer, Mandate, Permissions}
  alias Crane.Mandate.{Actuator, Privilege, PrivilegeRegistry, Registry, Standing, Strength}
  alias Crane.Permissions.{ChannelPolicy, Characterization, Reach}

  @type ctx :: %{
          optional(:channel) => String.t() | nil,
          optional(:principal) => String.t() | nil,
          optional(:job_id) => String.t() | nil
        }

  @type admission ::
          {:ceiling, atom()}
          | {:standing, String.t()}
          | {:privilege, Privilege.t()}
          | {:mandate, Mandate.t()}
          | {:authority, String.t()}

  @type decision ::
          :allow
          | {:allow, [admission()]}
          | {:deny,
             :channel
             | :external_channel
             | :uncharacterized_channel
             | :excluded_reach
             | :no_mandate
             | :no_principal
             | :actuator_rework
             | :registry_down, String.t()}

  @spec context_for(String.t() | nil, keyword()) :: ctx()
  def context_for(job_id, overrides \\ []) do
    meta =
      if is_binary(job_id) do
        try do
          ContextBuffer.get_job_meta(job_id) || %{}
        rescue
          e ->
            Crane.FailSoft.record("gate.context_for", e)
            %{}
        catch
          :exit, reason ->
            Crane.FailSoft.record("gate.context_for", {:exit, reason})
            %{}
        end
      else
        %{}
      end

    %{
      job_id: job_id,
      channel: Keyword.get(overrides, :channel, meta[:channel]),
      principal: Keyword.get(overrides, :principal, meta[:actor_id])
    }
  end

  @spec decide(String.t(), map(), ctx(), keyword()) :: decision()
  def decide(tool, params, ctx, opts \\ []) when is_binary(tool) and is_map(params) do
    channel = Map.get(ctx, :channel)
    principal = Map.get(ctx, :principal)
    record? = Keyword.get(opts, :record, true)

    switch_block =
      Crane.Permissions.Switches.blocking(Strength.reach_for(tool, params), Map.get(ctx, :job_id),
        tool: tool
      )

    case (switch_block && :switched_off) || Permissions.locks_for(channel, tool, params) do
      :switched_off ->
        if record? do
          Registry.note_denied(%{
            principal: principal,
            action: tool,
            instance: Mandate.encode_pattern(Map.take(params, ["__switch__"])),
            lock_kind: :switch,
            channel: channel,
            job: Map.get(ctx, :job_id),
            reason: {:switched_off, elem(switch_block, 0)}
          })
        end

        {:deny, {:switched_off, elem(switch_block, 0)},
         Crane.Permissions.Switches.message(switch_block)}

      [] ->
        :allow

      locks ->
        profile = ChannelPolicy.profile(channel)

        results =
          Enum.map(locks, fn lock ->
            {lock,
             satisfy(lock, tool, profile, channel, principal, params, Map.get(ctx, :job_id))}
          end)

        case Enum.find(results, fn {_lock, r} -> match?({:deny, _, _}, r) end) do
          nil ->
            admissions = Enum.map(results, fn {_lock, {:ok, adm}} -> adm end)
            if record?, do: record_admissions(admissions, tool, params, ctx)
            {:allow, admissions}

          {lock, {:deny, reason, msg}} ->
            if record? and reason == :uncharacterized_channel do
              Characterization.sighting(channel, %{
                site: :gate,
                tool: tool,
                principal: principal,
                job: Map.get(ctx, :job_id)
              })
            end

            if record? do
              Registry.note_denied(%{
                principal: principal,
                action: tool,
                instance: Mandate.encode_pattern(lock.instance),
                lock_kind: lock.kind,
                channel: channel,
                job: Map.get(ctx, :job_id),
                reason: reason
              })
            end

            {:deny, reason, msg}
        end
    end
  end

  @spec decide_for_job(String.t() | nil, String.t(), map(), keyword()) :: decision()
  def decide_for_job(job_id, tool, params, overrides \\ []) do
    decide(
      tool,
      params,
      context_for(job_id, overrides),
      Keyword.drop(overrides, [:channel, :principal])
    )
  end

  @spec require(String.t(), map(), String.t() | nil, keyword()) ::
          {:ok, admission()}
          | {:error,
             :no_principal
             | :no_mandate
             | :registry_down
             | {:revoked, String.t()}
             | {:repeat_needs_justification, map()}}
  def require(action, instance, principal, opts \\ [])
      when is_binary(action) and is_map(instance) do
    record? = Keyword.get(opts, :record, true)
    channel = Keyword.get(opts, :channel)
    extra = Map.merge(Keyword.get(opts, :context, %{}), require_attestation(principal))

    switch_block =
      Crane.Permissions.Switches.blocking_action(action, instance, Map.get(extra, :job_id))

    case (switch_block && {:error, {:switched_off, elem(switch_block, 0)}}) ||
           Registry.check(action, instance, principal) do
      {:error, {:switched_off, switch}} = err ->
        if record?, do: deny_record(principal, action, instance, {:switched_off, switch}, extra)
        err

      {:ok, m} ->
        if record?,
          do: Registry.use(m.id, Map.merge(%{instance: Mandate.encode_pattern(instance)}, extra))

        {:ok, {:mandate, m}}

      {:error, _} = err ->
        case PrivilegeRegistry.check(action, instance, principal, channel: channel) do
          {:ok, p} ->
            ctx =
              Map.merge(%{instance: Mandate.encode_pattern(instance), channel: channel}, extra)

            case admit_privilege_use(
                   p,
                   instance,
                   ctx,
                   record?,
                   Keyword.get(opts, :revalidate, false)
                 ) do
              :ok ->
                {:ok, {:privilege, p}}

              {:error, reason} = refused ->
                if record?, do: deny_record(principal, action, instance, reason, extra)
                refused
            end

          _ ->
            cond do
              Mandate.authority?(principal) ->
                authority_route(action, instance, principal, record?, extra)

              err == {:error, :registry_down} ->
                err

              true ->
                if record?, do: deny_record(principal, action, instance, elem(err, 1), extra)
                err
            end
        end
    end
  end

  defp require_attestation(principal) when is_binary(principal) do
    if Crane.Mandate.AuthorityClass.external_name?(principal) or Mandate.authority?(principal),
      do:
        Crane.Mandate.AuthorityClass.attest(principal, Crane.Mandate.AuthorityClass.caller_seam()),
      else: %{}
  end

  defp require_attestation(_), do: %{}

  defp admit_privilege_use(%{repeat: nil} = p, _instance, ctx, record?, _revalidate?) do
    if record?, do: PrivilegeRegistry.note_used(p, ctx)
    :ok
  end

  defp admit_privilege_use(_p, _instance, _ctx, _record?, true), do: :ok

  defp admit_privilege_use(p, instance, ctx, true, false),
    do: PrivilegeRegistry.use_with_repeat(p, instance, ctx)

  defp admit_privilege_use(p, instance, ctx, false, false) do
    case PrivilegeRegistry.repeat_status(p, instance) do
      :first ->
        :ok

      {:repeat, info} ->
        if PrivilegeRegistry.justified?(ctx),
          do: :ok,
          else: {:error, {:repeat_needs_justification, info}}
    end
  end

  defp authority_route(action, instance, principal, record?, extra) do
    case PrivilegeRegistry.revoked_for(action, instance, principal) do
      {:revoked, p} ->
        if Crane.Mandate.AuthorityClass.external_record?(extra) do
          if record?,
            do:
              bypass(
                principal,
                action,
                instance,
                nil,
                Map.put(extra, :revocation_not_binding_external, p.id)
              )

          {:ok, {:authority, principal}}
        else
          refuse_revoked(p, action, instance, principal, record?, extra)
        end

      _ ->
        if record?, do: bypass(principal, action, instance, nil, extra)
        {:ok, {:authority, principal}}
    end
  end

  defp refuse_revoked(p, action, instance, principal, record?, extra) do
    if record?, do: deny_record(principal, action, instance, {:privilege_revoked, p.id}, extra)

    Logger.warning(
      "[mandate] authority #{principal} REFUSED #{action} #{inspect(instance)}: standing revoked " <>
        "(#{p.id}, by #{inspect(p.revoked_by)}: #{p.revoked_reason}); the audited bypass is withheld"
    )

    {:error, {:revoked, p.id}}
  end

  defp deny_record(principal, action, instance, reason, extra) do
    Registry.note_denied(
      Map.merge(
        %{
          principal: principal,
          action: action,
          instance: Mandate.encode_pattern(instance),
          lock_kind: :governance,
          reason: reason
        },
        extra
      )
    )
  end

  @spec complete(String.t(), map(), String.t() | nil, keyword()) :: {:ok, [String.t()]}
  def complete(action, instance, principal, opts \\ [])
      when is_binary(action) and is_map(instance) do
    registry = Keyword.get(opts, :registry, Registry)
    reason = Keyword.get(opts, :reason, "action cycle #{action} completed")

    case Registry.check(action, instance, principal) do
      {:ok, %Mandate{cycle: %{type: :action}} = m} ->
        case Registry.consume(registry, m.id, reason) do
          {:ok, _} -> {:ok, [m.id]}
          {:error, _} -> {:ok, []}
        end

      _ ->
        {:ok, []}
    end
  rescue
    e ->
      Crane.FailSoft.record("gate.complete", e)
      {:ok, []}
  catch
    :exit, reason ->
      Crane.FailSoft.record("gate.complete", {:exit, reason})
      {:ok, []}
  end

  defp satisfy(
         %{kind: kind, lock: lock, instance: instance},
         tool,
         profile,
         channel,
         principal,
         params,
         job_id
       ) do
    lock_tier = Reach.tier(lock.reach)
    fit = [lock_key: lock.key || [], call_params: params]

    cond do
      is_nil(profile) ->
        case Registry.check(tool, instance, principal, fit) do
          {:ok, m} ->
            {:ok, {:mandate, m}}

          _ ->
            case privilege_route(
                   kind,
                   tool,
                   instance,
                   principal,
                   channel,
                   fit ++ [job_id: job_id]
                 ) do
              {:ok, p} -> {:ok, {:privilege, p}}
              _ -> {:ok, {:authority, principal || "unattributed"}}
            end
        end

      ChannelPolicy.zero_trust?(profile) ->
        {:deny, :uncharacterized_channel, uncharacterized_message(kind, tool, channel)}

      excluded = ChannelPolicy.excluded_class(profile, lock.reach) ->
        {:deny, :excluded_reach, excluded_reach_message(tool, channel, excluded)}

      kind == :explicit and Reach.within?(lock_tier, profile.ceiling) and
          not standing_bound?(lock, profile) ->
        {:ok, {:ceiling, lock_tier}}

      kind == :explicit and lock.admit == :standing and Standing.admits?(profile, principal) ->
        {:ok, {:standing, principal}}

      kind == :explicit and lock.admit == :operator and
          Standing.operator_admits?(profile, principal) ->
        {:ok, {:standing, principal}}

      true ->
        case privilege_route(kind, tool, instance, principal, channel, fit ++ [job_id: job_id]) do
          {:ok, p} ->
            {:ok, {:privilege, p}}

          route ->
            cond do
              profile.mandates == false ->
                {:deny, :external_channel, external_message(kind, tool, channel, lock, profile)}

              true ->
                case Registry.check(tool, instance, principal, fit) do
                  {:ok, m} ->
                    {:ok, {:mandate, m}}

                  {:error, :no_principal} ->
                    {:deny, :no_principal,
                     no_principal_message(kind, tool, lock, instance, channel)}

                  {:error, :registry_down} ->
                    {:deny, :registry_down,
                     "tool '#{tool}' requires a mandate and the mandate registry is unavailable — refusing (fail closed)."}

                  {:error, :no_mandate} ->
                    deny_after_privilege(route, kind, tool, lock, instance, channel, principal)
                end
            end
        end
    end
  end

  defp deny_after_privilege(
         {:rework, p, findings},
         _kind,
         tool,
         _lock,
         _instance,
         _channel,
         _principal
       ) do
    {:deny, :actuator_rework,
     Actuator.rework_message(p.holder, findings) <>
       " The '#{tool}' submission is returned unchanged; fix the named parameters and resubmit, " <>
       "or obtain a mandate for this specific instance (the 'unless justified otherwise' route)."}
  end

  defp deny_after_privilege(_route, kind, tool, lock, instance, channel, principal) do
    {:deny, deny_reason(kind), no_mandate_message(kind, tool, lock, instance, channel, principal)}
  end

  defp privilege_route(:hold, _tool, _instance, _principal, _channel, _fit), do: :none

  defp privilege_route(_kind, tool, instance, principal, channel, fit) do
    PrivilegeRegistry.check(tool, instance, principal, [channel: channel] ++ fit)
  end

  defp standing_bound?(%{admit: admit}, profile) when admit in [:standing, :operator] do
    profile.mandates == false and not is_nil(ChannelPolicy.channel_actor(profile))
  end

  defp standing_bound?(_lock, _profile), do: false

  defp deny_reason(:whole_tool), do: :channel
  defp deny_reason(_), do: :no_mandate

  defp excluded_reach_message(tool, channel, class) do
    "tool '#{tool}' is not permitted on channel '#{channel}': this channel excludes the " <>
      "reach class #{inspect(class)} (#{Reach.classes()[class][:doc] || "excluded by policy"}). " <>
      "This is a category-level restriction, not a judgment about this call: it is checked " <>
      "before the tool runs, no mandate, privilege or standing opens it, retrying with " <>
      "different parameters will fail identically, and delegating it to a sub-job will also " <>
      "fail (sub-jobs inherit this channel). " <>
      permitted_hint(channel) <>
      " Use a different tool, or call done and say plainly that this is unavailable here."
  end

  defp external_message(:whole_tool, tool, channel, _lock, _profile) do
    "tool '#{tool}' is not permitted on channel '#{channel}'. " <>
      "This is a permanent channel-level restriction, checked before the tool runs: " <>
      "retrying it with different parameters will fail identically, and delegating it " <>
      "to a sub-job will also fail (sub-jobs inherit this channel). " <>
      permitted_hint(channel) <>
      " Use a different tool, or call done and say plainly that this is unavailable here."
  end

  defp external_message(_kind, tool, channel, %{admit: :standing} = lock, profile) do
    "this use of tool '#{tool}' (#{lock.note || "locked instance"}) is not permitted on channel " <>
      "'#{channel}': it is admitted here only for #{Standing.describe(profile)}, and this job does " <>
      "not carry it. No vote can substitute for it and no mandate opens locks on this channel, so " <>
      "retrying with different parameters will fail identically."
  end

  defp external_message(_kind, tool, channel, %{admit: :operator} = lock, profile) do
    missing =
      if Standing.operator_trust?(profile) do
        "this job does not carry #{Standing.describe(profile)}"
      else
        "channel '#{channel}' is not an operator-verified caller identity, so no job on it " <>
          "carries operator standing, whatever actor it runs as"
      end

    "this use of tool '#{tool}' (#{lock.note || "locked instance"}) is not permitted on channel " <>
      "'#{channel}': it is admitted only for the verified operator (#{Standing.describe(profile)}, " <>
      "on a channel whose trust is one of #{inspect(Standing.operator_trust())}), and #{missing}. " <>
      "No vote can substitute for it and no mandate opens locks on this channel, so retrying with " <>
      "different parameters will fail identically."
  end

  defp external_message(_kind, tool, channel, lock, _profile) do
    "this use of tool '#{tool}' (#{lock.note || "locked instance"}) is not permitted on channel '#{channel}', " <>
      "and no mandate can open it on this channel. This is permanent: retrying with " <>
      "different parameters will fail identically."
  end

  defp uncharacterized_message(_kind, tool, channel) do
    "tool '#{tool}' is not permitted: channel #{inspect(channel)} is not a characterized " <>
      "caller identity, so this job has zero trust (no tool is permitted and no mandate can " <>
      "open one). This is permanent for this job: retrying with different parameters or a " <>
      "different tool will fail identically. The sighting has been recorded for review."
  end

  defp no_mandate_message(:whole_tool, tool, _lock, _instance, channel, principal) do
    "tool '#{tool}' is not permitted on channel '#{channel}' without a mandate. " <>
      "This is a channel-level restriction, checked before the tool runs: retrying with " <>
      "different parameters will fail identically. " <>
      permitted_hint(channel) <>
      " " <>
      Crane.Mandate.Remedy.delegate_sentence(tool, principal, channel) <>
      "A mandate for this specific use can be requested with request_mandate (action='open', " <>
      "for_action='#{tool}', instance = the parameters you will call it with) or issued by an " <>
      "authority. " <>
      Crane.Mandate.Remedy.petition_sentence(tool, principal) <>
      " Otherwise use a different tool, or call done and say plainly that this is unavailable here."
  end

  defp no_mandate_message(kind, tool, lock, instance, _channel, _principal) do
    why = if kind == :hold, do: lock.note, else: lock.note || "this instance is locked"

    "this use of tool '#{tool}' (#{inspect(instance)}) requires a mandate: #{why}. " <>
      "You hold no mandate that fits it. Request one with request_mandate (a plane vote " <>
      "scoped to this exact use and this job), or use a different parameterisation: " <>
      "retrying with the SAME locked parameters will fail identically."
  end

  defp no_principal_message(kind, tool, lock, instance, channel) do
    base =
      if kind == :whole_tool,
        do: "tool '#{tool}' is not permitted on channel '#{channel}' without a mandate",
        else:
          "this use of tool '#{tool}' (#{inspect(instance)}) requires a mandate: #{lock.note || "locked instance"}"

    base <>
      ", and this job carries no attributable actor identity, so no mandate can fit it. " <>
      "This will not change within this job: use a different tool or parameterisation."
  end

  defp permitted_hint(channel) do
    case Permissions.allowed_tools(channel) do
      {:ok, tools} when tools != [] ->
        "The tools permitted on this channel are exactly: " <> Enum.join(tools, ", ") <> "."

      _ ->
        ""
    end
  end

  defp record_admissions(admissions, tool, params, ctx) do
    Enum.each(admissions, fn
      {:mandate, m} ->
        Registry.use(m.id, %{
          tool: tool,
          job: Map.get(ctx, :job_id),
          channel: Map.get(ctx, :channel)
        })

      {:authority, principal} ->
        bypass(principal, tool, safe_params(params), Map.get(ctx, :job_id), %{
          channel: Map.get(ctx, :channel),
          authority?: Mandate.authority?(principal)
        })

      {:standing, principal} ->
        Registry.note_standing_admission(%{
          principal: principal,
          action: tool,
          instance: Mandate.encode_pattern(safe_params(params)),
          job: Map.get(ctx, :job_id),
          channel: Map.get(ctx, :channel),
          basis: Standing.describe()
        })

      {:privilege, p} ->
        PrivilegeRegistry.note_used(p, %{
          tool: tool,
          instance: Mandate.encode_pattern(safe_params(params)),
          job: Map.get(ctx, :job_id),
          channel: Map.get(ctx, :channel),
          principal: Map.get(ctx, :principal)
        })

      {:ceiling, _} ->
        :ok
    end)
  end

  defp bypass(principal, action, instance, job_id, extra) do
    Registry.note_authority_bypass(
      Map.merge(
        %{
          principal: principal,
          authority: principal,
          action: action,
          instance: Mandate.encode_pattern(instance),
          job: job_id,
          reason: "authority used a locked action with no mandate",
          democratic_reversal: false
        },
        extra
      )
    )
  end

  defp safe_params(params) do
    params
    |> Map.drop(["__job_id__"])
    |> Enum.take(8)
    |> Map.new(fn {k, v} -> {to_string(k), truncate(v)} end)
  end

  defp truncate(v) when is_binary(v) and byte_size(v) > 120, do: binary_part(v, 0, 120) <> "…"
  defp truncate(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp truncate(v), do: inspect(v) |> truncate()
end
