# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PrivilegeRegistry do
  @moduledoc """
  Holds the registry of privileges that actors are granted, recording each privilege's holder,
  scope, and status, in an ETS table that checks read directly. Grant, revoke, and veto
  changes are handled through a GenServer, and the module defines a named event stream for
  governance privilege events. A check returns the matching active, non-vetoed privilege for a
  holder, action, instance, and channel, and non-standing privileges go through an Actuator
  review that can return rework findings. The module also answers revocation queries and
  tracks repeated use of a privilege within a time window.
  - grant/2 and revoke/4 add and end privileges
  - veto/5 and lift_veto/5 block or unblock a privilege for an instance pattern
  - check/4 returns the matching privilege, a rework result, or an error
  - revoked_for/4 and revoked_since/5 report revocations that cover an action
  - repeat_status/3 and note_used/3 track uses within a configured window
  """

  use GenServer

  use Crane.Introspectable,
    name: "privilege_registry",
    summary: "privileges currently held, with holder and scope",
    via: :list

  require Logger

  alias Crane.Mandate
  alias Crane.Mandate.{Actuator, Privilege}
  alias Crane.Tool.Lock

  @table :crane_privileges
  @stream "governance:privilege"
  @replay_limit 50_000

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec grant(GenServer.server(), map()) :: {:ok, Privilege.t()} | {:error, term()}
  def grant(server \\ __MODULE__, attrs) when is_map(attrs) do
    GenServer.call(server, {:grant, attrs})
  end

  @spec revoke(GenServer.server(), String.t(), String.t(), String.t()) ::
          {:ok, Privilege.t()} | {:error, term()}
  def revoke(server \\ __MODULE__, id, by, reason) when is_binary(id) do
    GenServer.call(server, {:revoke, id, by, reason})
  end

  @spec veto(GenServer.server(), String.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def veto(server \\ __MODULE__, id, pattern, by, reason)
      when is_binary(id) and is_map(pattern) and is_binary(by) do
    GenServer.call(server, {:veto, id, pattern, by, reason})
  end

  @spec lift_veto(GenServer.server(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def lift_veto(server \\ __MODULE__, id, veto_id, by, reason)
      when is_binary(id) and is_binary(veto_id) and is_binary(by) do
    GenServer.call(server, {:lift_veto, id, veto_id, by, reason})
  end

  @spec vetoes(String.t(), keyword()) :: [map()]
  def vetoes(id, opts \\ []) when is_binary(id) do
    table = opts |> Keyword.get(:table, @table) |> vetoes_table()

    table
    |> :ets.match_object({{id, :_}, :_})
    |> Enum.map(fn {_k, v} -> v end)
    |> Enum.sort_by(& &1.at)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("privilege_registry.vetoes", e)
      []
  end

  @doc false
  def vetoes_table(table), do: :"#{table}_vetoes"

  @spec check(String.t(), map(), String.t() | nil, keyword()) ::
          {:ok, Privilege.t()}
          | {:rework, Privilege.t(), [Crane.Mandate.Actuator.finding()]}
          | {:error, :no_privilege | :registry_down | :no_principal}
  def check(action, instance, holder, opts \\ [])

  def check(_action, _instance, holder, _opts) when not is_binary(holder),
    do: {:error, :no_principal}

  def check(action, instance, holder, opts) when is_binary(action) and is_map(instance) do
    table = Keyword.get(opts, :table, @table)
    channel = Keyword.get(opts, :channel, :unspecified_channel)

    try do
      table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, p} -> p end)
      |> Enum.filter(fn p ->
        Privilege.held_by?(p, holder) and Privilege.active?(p) and
          fits_here?(p, action, instance, opts) and Privilege.applies_on?(p, channel) and
          frame_ok?(p, opts) and not vetoed?(vetoes_table(table), p.id, instance)
      end)
      |> Enum.sort_by(& &1.id)
      |> case do
        [] ->
          {:error, :no_privilege}

        candidates ->
          case Enum.split_with(candidates, &(&1.kind == :standing)) do
            {[p | _], _} ->
              {:ok, p}

            {[], [p | _]} ->
              case Crane.Mandate.Actuator.review(p, instance) do
                :ok -> {:ok, p}
                {:rework, findings} -> {:rework, p, findings}
                {:error, _} -> {:error, :no_privilege}
              end
          end
      end
    rescue
      ArgumentError -> {:error, :registry_down}
    end
  end

  @spec revoked_for(String.t(), map(), String.t() | nil, keyword()) ::
          {:revoked, Privilege.t()} | :none | {:error, :registry_down}
  def revoked_for(action, instance, holder, opts \\ [])

  def revoked_for(_action, _instance, holder, _opts) when not is_binary(holder), do: :none

  def revoked_for(action, instance, holder, opts) when is_binary(action) and is_map(instance) do
    table = Keyword.get(opts, :table, @table)

    try do
      covering =
        table
        |> :ets.tab2list()
        |> Enum.map(fn {_id, p} -> p end)
        |> Enum.filter(&(&1.holder == holder and fits_here?(&1, action, instance, opts)))

      cond do
        Enum.any?(covering, &Privilege.active?/1) ->
          :none

        true ->
          case covering
               |> Enum.filter(&(&1.status == :revoked))
               |> Enum.sort_by(&(&1.revoked_at || ""), :desc) do
            [] -> :none
            [p | _] -> {:revoked, p}
          end
      end
    rescue
      ArgumentError -> {:error, :registry_down}
    end
  end

  @spec revoked_since(String.t(), map(), String.t() | nil, String.t() | DateTime.t(), keyword()) ::
          {:revoked, Privilege.t()} | :none | {:error, :registry_down}
  def revoked_since(action, instance, holder, since, opts \\ [])

  def revoked_since(_action, _instance, holder, _since, _opts) when not is_binary(holder),
    do: :none

  def revoked_since(action, instance, holder, since, opts)
      when is_binary(action) and is_map(instance) do
    table = Keyword.get(opts, :table, @table)
    since = to_datetime(since)

    try do
      table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, p} -> p end)
      |> Enum.filter(fn p ->
        p.holder == holder and p.status == :revoked and fits_here?(p, action, instance, opts) and
          revoked_on_or_after?(p.revoked_at, since)
      end)
      |> Enum.sort_by(&(&1.revoked_at || ""), :desc)
      |> case do
        [] -> :none
        [p | _] -> {:revoked, p}
      end
    rescue
      ArgumentError -> {:error, :registry_down}
    end
  end

  defp revoked_on_or_after?(_revoked_at, nil), do: true

  defp revoked_on_or_after?(revoked_at, %DateTime{} = since) do
    case to_datetime(revoked_at) do
      nil -> true
      at -> DateTime.compare(at, since) != :lt
    end
  end

  @spec repeat_status(Privilege.t(), map(), keyword()) :: :first | {:repeat, map()}
  def repeat_status(%Privilege{} = p, instance, opts \\ []) do
    uses = uses_table(Keyword.get(opts, :table, @table))
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case {p.repeat, Privilege.repeat_value(p, encode(instance))} do
      {nil, _} ->
        :first

      {_, nil} ->
        :first

      {%{key: key, window_s: window}, value} ->
        cutoff = DateTime.add(now, -window, :second)

        uses
        |> :ets.match_object({{p.holder, p.action, :_}, :_, :_})
        |> Enum.filter(fn {{_, _, inst}, at, _id} ->
          Map.get(inst, key) == value and
            match?(%DateTime{}, to_datetime(at)) and
            DateTime.compare(to_datetime(at), cutoff) == :gt
        end)
        |> Enum.max_by(fn {_, at, _} -> at end, fn -> nil end)
        |> case do
          nil ->
            :first

          {_, at, id} ->
            {:repeat, %{at: at, privilege: id, key: key, value: value, window_s: window}}
        end
    end
  rescue
    ArgumentError -> {:repeat, %{at: nil, privilege: nil, unknown: :uses_table_down}}
  end

  @spec use_with_repeat(GenServer.server(), Privilege.t(), map(), map()) :: :ok | {:error, term()}
  def use_with_repeat(server \\ __MODULE__, %Privilege{} = p, instance, ctx) when is_map(ctx) do
    GenServer.call(server, {:use_with_repeat, p.id, instance, ctx})
  end

  @spec justified?(map()) :: boolean()
  def justified?(ctx) when is_map(ctx) do
    case Map.get(ctx, :justification) || Map.get(ctx, "justification") do
      j when is_binary(j) -> String.trim(j) != ""
      _ -> false
    end
  end

  def justified?(_), do: false

  @spec surface_revocation(map()) :: :ok
  def surface_revocation(%{id: id, holder: holder, action: action} = rev) do
    Crane.Attention.blocked(%{
      question:
        "Privilege REVOKED: #{id} (#{holder} may no longer #{action}) by #{rev[:by]} at #{rev[:at]}. " <>
          "Reason: #{String.slice(to_string(rev[:reason] || ""), 0, 400)} " <>
          "Anything resting on this standing now refuses: a governance act that needs it is denied, " <>
          "and a passed graph patch proposed under it lapses at the next hourly tick. A revoked holder " <>
          "cannot re-grant itself. The operator restores it, or a vote the electorate passes and the " <>
          "operator ratifies (Crane.Mandate.PrivilegeGrant). Read the auditor report on auditor:public if `by` " <>
          "is an auditor session.",
      context: %{
        privilege: id,
        holder: holder,
        action: action,
        by: rev[:by],
        revoked_at: rev[:at]
      }
    })

    :ok
  rescue
    e ->
      Logger.warning(
        "[privilege] revocation notice failed (revocation stands): #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[privilege] revocation notice failed (revocation stands): #{inspect(reason)}"
      )

      :ok
  end

  def surface_revocation(_), do: :ok

  @spec note_used(GenServer.server(), Privilege.t(), map()) :: :ok
  def note_used(server \\ __MODULE__, %Privilege{} = p, ctx) when is_map(ctx) do
    GenServer.cast(server, {:used, p.id, ctx})
  end

  @spec get(String.t(), keyword()) :: Privilege.t() | nil
  def get(id, opts \\ []) when is_binary(id) do
    table = Keyword.get(opts, :table, @table)

    case :ets.lookup(table, id) do
      [{_id, p}] -> p
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec list(keyword()) :: [Privilege.t()]
  def list(opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    :ets.tab2list(table)
    |> Enum.map(fn {_id, p} -> p end)
    |> Enum.filter(fn p ->
      Enum.all?([:holder, :status, :action], fn k ->
        case Keyword.fetch(opts, k) do
          {:ok, v} -> Map.get(p, k) == v
          :error -> true
        end
      end)
    end)
    |> Enum.sort_by(& &1.id)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("privilege_registry.list", e)
      []
  end

  @spec standing_holders(String.t(), keyword()) :: [String.t()]
  def standing_holders(action, opts \\ []) when is_binary(action) do
    opts
    |> Keyword.merge(action: action, status: :active)
    |> list()
    |> Enum.filter(&(&1.kind == :standing and not Privilege.wildcard?(&1)))
    |> Enum.map(& &1.holder)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def table, do: @table

  def stream, do: @stream

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    uses = uses_table(table)
    ^uses = :ets.new(uses, [:named_table, :public, :set, read_concurrency: true])
    vetoes = vetoes_table(table)
    ^vetoes = :ets.new(vetoes, [:named_table, :public, :set, read_concurrency: true])

    state = %{
      table: table,
      uses: uses,
      vetoes: vetoes,
      emitter: Keyword.get(opts, :emitter, fn _s, _t, _p -> :ok end),
      on_audit: Keyword.get(opts, :on_audit),
      on_revoked: Keyword.get(opts, :on_revoked),
      pipeline_lookup: Keyword.get(opts, :pipeline_lookup, &__MODULE__.default_pipeline_lookup/1)
    }

    seeds =
      if Keyword.get(opts, :seed, true) do
        Privilege.seeds()
        |> Enum.filter(fn p ->
          case Actuator.validate_grant(p) do
            :ok ->
              true

            {:error, reason} ->
              Logger.error(
                "[privilege] REFUSING seed #{p.id} (#{p.holder}/#{p.action}): #{inspect(reason)} " <>
                  "— the grant is not loaded, so the capability is denied"
              )

              false
          end
        end)
        |> reject_self_excluded()
      else
        []
      end

    Enum.each(seeds, fn p -> :ets.insert(table, {p.id, p}) end)

    replayed = replay(Keyword.get(opts, :replay), table, uses, vetoes)

    if length(seeds) > 0 or replayed > 0 do
      Logger.info(
        "[privilege] #{length(seeds)} seed grant(s) loaded, #{replayed} event(s) replayed from #{@stream}"
      )
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:grant, attrs}, _from, state) do
    with :ok <- authorise_source(attrs),
         :ok <- wildcard_is_operator_only(attrs),
         :ok <- refuse_self_grant(attrs),
         :ok <- conferral_allowed(state, attrs),
         {:ok, p} <- Privilege.new(attrs),
         :ok <- Actuator.validate_grant(p),
         :ok <- check_actuator_exclusions(state.table, p) do
      :ets.insert(state.table, {p.id, p})
      emit(state, "privilege_granted", Privilege.to_payload(p))

      Logger.info(
        "[privilege] granted #{p.id}: #{p.holder} may #{p.action} #{inspect(p.instance)} " <>
          "standing (#{p.source.type}, audit: #{p.audit}, channels: #{inspect(p.channels)})"
      )

      {:reply, {:ok, p}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:revoke, id, by, reason}, _from, state) do
    case :ets.lookup(state.table, id) do
      [] ->
        {:reply, {:error, :not_found}, state}

      [{_, %Privilege{status: :revoked} = p}] ->
        {:reply, {:error, {:already_revoked, p.revoked_at}}, state}

      [{_, %Privilege{holder: holder} = p}] ->
        if Crane.Governance.Protected.principal?(holder) do
          reply =
            Crane.Governance.Protected.refuse(
              :revoke_privilege,
              holder,
              %{privilege: id, action: p.action, by: by, reason: reason},
              emitter: state.emitter
            )

          {:reply, reply, state}
        else
          at = DateTime.to_iso8601(DateTime.utc_now())

          revoked = %{
            p
            | status: :revoked,
              revoked_at: at,
              revoked_by: by,
              revoked_reason: reason
          }

          :ets.insert(state.table, {id, revoked})
          rev = %{id: id, action: p.action, holder: holder, by: by, reason: reason, at: at}
          emit(state, "privilege_revoked", rev)

          Logger.warning(
            "[privilege] REVOKED #{id} (#{holder}/#{p.action}) by #{inspect(by)}: #{reason}"
          )

          run_revoked_hook(state, rev)
          {:reply, {:ok, revoked}, state}
        end
    end
  end

  def handle_call({:veto, id, pattern, by, reason}, _from, state) do
    with [{_, %Privilege{}}] <- :ets.lookup(state.table, id),
         {:ok, pattern} <- validate_veto_pattern(pattern) do
      encoded = Mandate.encode_pattern(pattern)

      veto_id =
        "veto-" <>
          (:crypto.hash(:sha256, id <> Jason.encode!(encoded))
           |> Base.encode16(case: :lower)
           |> binary_part(0, 12))

      at = DateTime.to_iso8601(DateTime.utc_now())
      veto = %{id: veto_id, privilege: id, pattern: pattern, by: by, reason: reason, at: at}
      :ets.insert(state.vetoes, {{id, veto_id}, veto})
      emit(state, "privilege_vetoed", %{veto | pattern: encoded})

      Logger.warning(
        "[privilege] VETO #{veto_id} on #{id} by #{inspect(by)}: #{inspect(pattern)} — #{reason}"
      )

      {:reply, {:ok, veto}, state}
    else
      [] -> {:reply, {:error, :not_found}, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:lift_veto, id, veto_id, by, reason}, _from, state) do
    cond do
      not Crane.Governance.Protected.principal?(by) ->
        {:reply, {:error, {:operator_only, :lift_veto}}, state}

      :ets.lookup(state.vetoes, {id, veto_id}) == [] ->
        {:reply, {:error, :not_found}, state}

      true ->
        [{_, veto}] = :ets.lookup(state.vetoes, {id, veto_id})
        :ets.delete(state.vetoes, {id, veto_id})
        at = DateTime.to_iso8601(DateTime.utc_now())

        emit(state, "privilege_veto_lifted", %{
          id: veto_id,
          privilege: id,
          by: by,
          reason: reason,
          at: at
        })

        Logger.warning("[privilege] veto #{veto_id} on #{id} LIFTED by #{inspect(by)}: #{reason}")
        {:reply, {:ok, veto}, state}
    end
  end

  def handle_call({:use_with_repeat, id, instance, ctx}, _from, state) do
    case :ets.lookup(state.table, id) do
      [{_, %Privilege{status: :active} = p}] ->
        case repeat_status(p, instance, table: state.table) do
          :first ->
            record_use(state, p, ctx)
            {:reply, :ok, state}

          {:repeat, info} ->
            if justified?(ctx) do
              record_use(state, p, Map.put(ctx, :repeat_of, info))
              {:reply, :ok, state}
            else
              {:reply, {:error, {:repeat_needs_justification, info}}, state}
            end
        end

      [{_, %Privilege{status: :revoked} = p}] ->
        {:reply, {:error, {:revoked, p.id}}, state}

      [] ->
        {:reply, {:error, :no_privilege}, state}
    end
  end

  @impl true
  def handle_cast({:used, id, ctx}, state) do
    case :ets.lookup(state.table, id) do
      [{_, %Privilege{status: :active} = p}] -> record_use(state, p, ctx)
      _ -> :ok
    end

    {:noreply, state}
  end

  defp record_use(state, %Privilege{id: id} = p, ctx) do
    at = DateTime.to_iso8601(DateTime.utc_now())
    :ets.insert(state.table, {id, %{p | uses: p.uses + 1}})

    remember_use(
      state.uses,
      use_holder(p, ctx),
      p.action,
      Map.get(ctx, :instance) || Map.get(ctx, "instance"),
      at,
      id
    )

    payload =
      Map.merge(
        %{id: id, action: p.action, holder: p.holder, audit: p.audit},
        ctx
      )

    emit(state, "privilege_used", payload)
    if state.table == @table, do: Crane.Mandate.StandingReview.note_use(payload)

    if p.audit do
      run_audit_hook(state, payload |> Map.put(:audit_required, true) |> with_expected_rate(p))
    end

    :ok
  end

  defp with_expected_rate(payload, p) do
    case Privilege.expected_rate(p) do
      {terms, from} -> Map.merge(payload, %{expected_rate: terms, rate_from: from})
      nil -> payload
    end
  rescue
    _ -> payload
  end

  defp remember_use(uses, holder, action, instance, at, id)
       when is_binary(holder) and is_binary(action) do
    inst = encode(instance || %{})
    key = {holder, action, inst}

    case :ets.lookup(uses, key) do
      [{^key, prev, _}] when is_binary(prev) and prev >= at -> :ok
      _ -> :ets.insert(uses, {key, at, id})
    end

    :ok
  rescue
    _ -> :ok
  end

  defp remember_use(_uses, _holder, _action, _instance, _at, _id), do: :ok

  defp encode(instance) when is_map(instance),
    do: Map.new(instance, fn {k, v} -> {to_string(k), v} end)

  defp encode(_), do: %{}

  @doc false
  def uses_table(table), do: :"#{table}_uses"

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp to_datetime(_), do: nil

  defp iso(at) do
    case to_datetime(at) do
      nil -> nil
      dt -> DateTime.to_iso8601(dt)
    end
  end

  defp run_revoked_hook(%{on_revoked: hook}, rev) when is_function(hook, 1) do
    hook.(rev)
  rescue
    e -> Logger.error("[privilege] on_revoked hook failed: #{Exception.message(e)}")
  catch
    :exit, r -> Logger.error("[privilege] on_revoked hook exited: #{inspect(r)}")
  end

  defp run_revoked_hook(_state, _rev), do: :ok

  defp frame_ok?(p, opts) do
    not Privilege.frame_grant?(p) or
      Crane.Trace.FrameGrants.frame_job?(Keyword.get(opts, :job_id))
  end

  defp fits_here?(%Privilege{action: a, instance: pattern} = p, action, instance, opts) do
    case {Keyword.get(opts, :lock_key), Keyword.get(opts, :call_params)} do
      {key, params} when is_list(key) and is_map(params) ->
        a == action and Mandate.pattern_fits_lock?(pattern, key, params)

      _ ->
        Privilege.fits?(p, action, instance)
    end
  end

  defp check_actuator_exclusions(table, %Privilege{} = p) do
    held = list(table: table, holder: p.holder)

    case Actuator.excluded?(held, p.action) do
      {true, by} -> {:error, {:excluded_by_actuator_role, by.id, p.action}}
      false -> :ok
    end
  end

  defp reject_self_excluded(seeds) do
    Enum.reject(seeds, fn p ->
      peers = Enum.filter(seeds, &(&1.holder == p.holder and &1.id != p.id))

      case Actuator.excluded?(peers, p.action) do
        {true, by} ->
          Logger.error(
            "[privilege] REFUSING seed #{p.id}: action #{inspect(p.action)} is excluded by " <>
              "#{p.holder}'s actuator grant #{by.id} — an actuator's authoring boundary may not " <>
              "be widened by a second grant beside it"
          )

          true

        false ->
          false
      end
    end)
  end

  defp refuse_self_grant(attrs) do
    holder = Map.get(attrs, :holder) || Map.get(attrs, "holder")

    case Map.get(attrs, :source) || Map.get(attrs, "source") do
      %{type: :authority, ref: who} when who == holder -> {:error, {:self_grant, who}}
      %{"type" => "authority", "ref" => who} when who == holder -> {:error, {:self_grant, who}}
      _ -> :ok
    end
  end

  defp conferral_allowed(state, attrs) do
    holder = Map.get(attrs, :holder) || Map.get(attrs, "holder")
    action = Map.get(attrs, :action) || Map.get(attrs, "action")
    instance = Map.get(attrs, :instance) || Map.get(attrs, "instance") || %{}

    case Map.get(attrs, :source) || Map.get(attrs, "source") do
      %{type: :authority, ref: who} ->
        Crane.Mandate.PrivilegeGrant.direct_conferral(who, [
          Crane.Mandate.PrivilegeGrant.grant_reason(attrs)
        ])

      %{"type" => "authority", "ref" => who} ->
        Crane.Mandate.PrivilegeGrant.direct_conferral(who, [
          Crane.Mandate.PrivilegeGrant.grant_reason(attrs)
        ])

      %{type: :pipeline, ref: ref} ->
        verify_ratification(state, ref, holder, action, instance)

      %{"type" => "pipeline", "ref" => ref} ->
        verify_ratification(state, ref, holder, action, instance)

      _ ->
        :ok
    end
  end

  defp verify_ratification(state, ref, holder, action, instance) do
    encoded = instance |> Mandate.encode_pattern() |> Jason.encode!()

    case safe_lookup(state.pipeline_lookup, ref) do
      %Crane.Governance.Pipeline{
        kind: :privilege_grant,
        status: :passed,
        enacted_at: nil,
        subject: %{"stage" => "ratification", "grant_kind" => "privilege"} = s
      } ->
        if s["holder"] == holder and s["action"] == action and s["instance"] == encoded,
          do: :ok,
          else:
            {:error,
             {:pipeline_mismatch, ref,
              %{holder: s["holder"], action: s["action"], instance: s["instance"]}}}

      %Crane.Governance.Pipeline{
        kind: :privilege_grant,
        status: status,
        enacted_at: at,
        subject: s
      } ->
        {:error,
         {:pipeline_not_ratified, ref,
          %{
            status: status,
            stage: s["stage"],
            grant_kind: s["grant_kind"],
            enacted: not is_nil(at)
          }}}

      %Crane.Governance.Pipeline{kind: kind} ->
        {:error, {:pipeline_not_a_privilege_grant, ref, kind}}

      nil ->
        {:error, {:pipeline_unknown, ref}}

      {:error, _} ->
        {:error, :pipeline_server_down}
    end
  end

  defp safe_lookup(lookup, ref) do
    lookup.(ref)
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  def default_pipeline_lookup(ref),
    do: Crane.Governance.PipelineServer.get(Crane.Governance.PipelineServer, ref)

  defp authorise_source(attrs) do
    case Map.get(attrs, :source) || Map.get(attrs, "source") do
      %{type: :authority, ref: who} ->
        if Mandate.authority?(who), do: :ok, else: {:error, {:not_an_authority, who}}

      %{"type" => "authority", "ref" => who} ->
        if Mandate.authority?(who), do: :ok, else: {:error, {:not_an_authority, who}}

      %{type: :pipeline, ref: ref} when is_binary(ref) ->
        :ok

      %{"type" => "pipeline", "ref" => ref} when is_binary(ref) ->
        :ok

      %{type: :seed} ->
        {:error, :seeds_are_code}

      %{"type" => "seed"} ->
        {:error, :seeds_are_code}

      other ->
        {:error, {:bad_source, other}}
    end
  end

  defp run_audit_hook(%{on_audit: hook}, payload) when is_function(hook, 1) do
    hook.(payload)
  rescue
    e -> Logger.error("[privilege] on_audit hook failed: #{Exception.message(e)}")
  catch
    :exit, r -> Logger.error("[privilege] on_audit hook exited: #{inspect(r)}")
  end

  defp run_audit_hook(_state, _payload), do: :ok

  defp wildcard_is_operator_only(attrs) do
    holder = Map.get(attrs, :holder) || Map.get(attrs, "holder")

    if holder == Privilege.any_holder() do
      case Map.get(attrs, :source) || Map.get(attrs, "source") do
        %{type: :authority, ref: who} when is_binary(who) ->
          if Crane.Governance.Protected.principal?(who),
            do: :ok,
            else: {:error, {:operator_only, :wildcard_grant}}

        %{"type" => "authority", "ref" => who} when is_binary(who) ->
          if Crane.Governance.Protected.principal?(who),
            do: :ok,
            else: {:error, {:operator_only, :wildcard_grant}}

        _ ->
          {:error, {:operator_only, :wildcard_grant}}
      end
    else
      :ok
    end
  end

  defp use_holder(%Privilege{} = p, ctx) do
    if Privilege.wildcard?(p),
      do: Map.get(ctx, :principal) || Map.get(ctx, "principal") || p.holder,
      else: p.holder
  end

  defp vetoed?(vetoes, id, instance) do
    vetoes
    |> :ets.match_object({{id, :_}, :_})
    |> Enum.any?(fn {_k, %{pattern: pattern}} -> Lock.pattern_matches?(pattern, instance) end)
  rescue
    ArgumentError -> true
  end

  defp validate_veto_pattern(pattern) when map_size(pattern) == 0,
    do: {:error, :empty_veto_pattern}

  defp validate_veto_pattern(pattern) do
    decoded =
      case Mandate.decode_pattern(Map.new(pattern, fn {k, v} -> {to_string(k), v} end)) do
        {:ok, d} -> d
        {:error, _} = err -> err
      end

    case decoded do
      {:error, _} = err ->
        err

      d ->
        if Enum.all?(d, fn {_k, m} -> Lock.valid_matcher?(m) end),
          do: {:ok, d},
          else: {:error, :bad_veto_pattern}
    end
  end

  defp replay_veto(vetoes, "privilege_vetoed", payload, count) do
    get = fn k -> Map.get(payload, k) || Map.get(payload, to_string(k)) end

    with id when is_binary(id) <- get.(:privilege),
         veto_id when is_binary(veto_id) <- get.(:id),
         {:ok, pattern} <- Mandate.decode_pattern(get.(:pattern) || %{}) do
      :ets.insert(
        vetoes,
        {{id, veto_id},
         %{
           id: veto_id,
           privilege: id,
           pattern: pattern,
           by: get.(:by),
           reason: get.(:reason),
           at: get.(:at)
         }}
      )

      count + 1
    else
      _ ->
        Logger.error(
          "[privilege] replay skipped an unreadable privilege_vetoed: #{inspect(payload)}"
        )

        count
    end
  end

  defp replay_veto(vetoes, "privilege_veto_lifted", payload, count) do
    get = fn k -> Map.get(payload, k) || Map.get(payload, to_string(k)) end

    if Crane.Governance.Protected.principal?(get.(:by)) do
      :ets.delete(vetoes, {get.(:privilege), get.(:id)})
      count + 1
    else
      Logger.warning(
        "[privilege] replay IGNORED a veto lift by #{inspect(get.(:by))} — operator only"
      )

      count
    end
  end

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, payload)
  rescue
    e -> Logger.error("[privilege] emit #{type} failed: #{Exception.message(e)}")
  end

  defp replay(nil, _table, _uses, _vetoes), do: 0

  defp replay(reader, table, uses, vetoes) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.reduce(0, fn e, count ->
      type = Map.get(e, :type) || Map.get(e, "type")
      payload = Map.get(e, :payload) || Map.get(e, "payload") || %{}
      at = Map.get(e, :at) || Map.get(e, "at")

      if type in ["privilege_vetoed", "privilege_veto_lifted"],
        do: replay_veto(vetoes, type, payload, count),
        else: replay_event(table, uses, type, payload, at, count)
    end)
  rescue
    e ->
      Logger.error(
        "[privilege] replay from #{@stream} failed (seeds only): #{Exception.message(e)}"
      )

      0
  end

  defp replay_event(table, _uses, "privilege_granted", payload, _at, count) do
    case Privilege.from_payload(payload) do
      {:ok, %Privilege{id: id} = p} ->
        if is_binary(id) and id == "prv-" <> binary_part(Privilege.digest(p), 0, 16) do
          :ets.insert(table, {id, %{p | status: :active}})
          count + 1
        else
          Logger.error(
            "[privilege] replay REFUSED #{inspect(id)}: id/digest mismatch (record tampered or corrupt)"
          )

          count
        end

      {:error, reason} ->
        Logger.error(
          "[privilege] replay skipped an unreadable privilege_granted: #{inspect(reason)}"
        )

        count
    end
  end

  defp replay_event(table, _uses, "privilege_revoked", payload, at, count) do
    id = Map.get(payload, :id) || Map.get(payload, "id")

    case is_binary(id) && :ets.lookup(table, id) do
      [{_, %Privilege{holder: holder} = p}] ->
        if Crane.Governance.Protected.principal?(holder) do
          Logger.warning(
            "[privilege] replay IGNORED a recorded revocation of #{id} (#{inspect(holder)}) — " <>
              "a protected principal, whose grants cannot be revoked; the grant stays active"
          )

          count
        else
          :ets.insert(
            table,
            {id,
             %{
               p
               | status: :revoked,
                 revoked_at:
                   p.revoked_at || iso(Map.get(payload, :at) || Map.get(payload, "at")) || iso(at),
                 revoked_by: Map.get(payload, :by) || Map.get(payload, "by"),
                 revoked_reason: Map.get(payload, :reason) || Map.get(payload, "reason")
             }}
          )

          count + 1
        end

      _ ->
        count
    end
  end

  defp replay_event(table, uses, "privilege_used", payload, at, count) do
    id = Map.get(payload, :id) || Map.get(payload, "id")

    case is_binary(id) && :ets.lookup(table, id) do
      [{_, %Privilege{} = p}] -> :ets.insert(table, {id, %{p | uses: p.uses + 1}})
      _ -> :ok
    end

    remember_use(
      uses,
      Map.get(payload, :principal) || Map.get(payload, "principal") || Map.get(payload, :holder) ||
        Map.get(payload, "holder"),
      Map.get(payload, :action) || Map.get(payload, "action"),
      Map.get(payload, :instance) || Map.get(payload, "instance"),
      iso(at),
      id
    )

    count
  end

  defp replay_event(_table, _uses, _type, _payload, _at, count), do: count
end
