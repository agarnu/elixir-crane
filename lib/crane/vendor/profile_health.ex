# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.ProfileHealth do
  @moduledoc """
  Tracks the health of vendor profiles, the per-provider credentials used for model calls.
  Failed calls are counted per profile; a run of failures marks a profile suspect, and suspect
  or down profiles are probed with a listing request and a minimal chat request. Probe results
  are diagnosed into a cause, such as an invalid or missing credential, exhausted billing,
  rate limiting, or an outage, which sets whether the profile is down for an operator or
  transiently and when it is rechecked. Under enforce mode, down profiles are skipped in
  routing until a probe answers. State changes are appended to the vendor:profile_health event
  stream, and operator-facing alerts are raised on the address board.
  """

  use GenServer

  use Crane.Introspectable,
    name: "vendor_profile_health",
    summary:
      "provider-level vendor health: which profiles are healthy, suspect or down, the diagnosed cause and the next recheck",
    via: :status

  require Logger

  alias Crane.EventLog

  @stream "vendor:profile_health"
  @rehydrate_window 500
  @profile_classes [
    :auth_failed,
    :credential_missing,
    :billing_exhausted,
    :rate_limited,
    :provider_error,
    :timeout,
    :unreachable
  ]
  @alive_classes [:model_not_found, :model_not_capable, :client_error]

  @human_causes [:credential_invalid, :credential_missing, :billing_exhausted]
  @transient_causes [:rate_limited, :inference_outage, :outage]

  @min 60_000
  @defaults %{
    mode: :enforce,
    min_failures: 3,
    min_span_ms: 60_000,
    auth_min_failures: 2,
    schedule: %{
      transient: [2 * @min, 5 * @min, 15 * @min, 60 * @min, 240 * @min],
      operator: [30 * @min, 120 * @min, 360 * @min, 1_440 * @min]
    },
    escalate_after_ms: 6 * 60 * @min,
    tick_ms: 60_000,
    enforce_deployment: false,
    rehydrate: false,
    probe_models: %{},
    alert: true
  }

  @type cause ::
          :credential_invalid
          | :credential_missing
          | :billing_exhausted
          | :rate_limited
          | :inference_outage
          | :outage

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec observe(GenServer.server(), atom(), atom()) :: :ok
  def observe(server \\ __MODULE__, profile_id, signal) when is_atom(signal) do
    GenServer.cast(server, {:observe, profile_id, signal, now()})
  catch
    _, _ -> :ok
  end

  @spec transport_signal(term()) :: atom()
  def transport_signal({:broker_error, "timeout", _}), do: :timeout

  def transport_signal({:broker_error, kind, _})
      when kind in ["transport", "upstream_dropped", "internal"],
      do: :unreachable

  def transport_signal({:broker_error, "unknown_profile", _}), do: :credential_missing
  def transport_signal(_), do: :ignore

  @spec routable?(GenServer.server(), atom()) :: boolean()
  def routable?(server \\ __MODULE__, profile_id) do
    case GenServer.call(server, {:routable?, profile_id, deployment_profile()}, 2_000) do
      true -> true
      _ -> false
    end
  catch
    :exit, _ -> true
  end

  @spec down_info(GenServer.server(), atom()) :: map() | nil
  def down_info(server \\ __MODULE__, profile_id) do
    case Map.get(status(server), profile_id) do
      %{status: :down} = e -> e
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    {due, escalate} = GenServer.call(server, {:claim_due, now()})

    Enum.each(escalate, fn p -> GenServer.cast(server, {:escalate, p}) end)

    Enum.each(due, fn profile_id ->
      run = fn -> run_probe(server, profile_id, opts) end
      if Keyword.get(opts, :sync, false), do: run.(), else: Task.start(run)
    end)

    %{probed: due, escalated: escalate}
  end

  def configure(server \\ __MODULE__, opts),
    do: GenServer.call(server, {:configure, Map.new(opts)})

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @spec degraded_reasons(GenServer.server()) :: [String.t()]
  def degraded_reasons(server \\ __MODULE__) do
    for {profile, %{status: :down} = e} <- status(server) do
      "vendor profile down: #{profile} (#{e.cause}, #{e.persistence}) since #{iso(e.down_at)}; next recheck #{iso(e.recheck_at)}"
    end
    |> Enum.sort()
  catch
    :exit, reason ->
      Crane.FailSoft.record("profile_health.degraded_reasons", {:exit, reason})
      []
  end

  @spec suspect?(map(), map()) :: boolean()
  def suspect?(%{count: 0}, _cfg), do: false

  def suspect?(run, cfg) do
    auth = Map.get(run.classes, :auth_failed, 0) + Map.get(run.classes, :credential_missing, 0)

    (auth > 0 and auth == run.count and run.count >= cfg.auth_min_failures) or
      (run.count >= cfg.min_failures and run.last_ms - run.first_ms >= cfg.min_span_ms)
  end

  @spec diagnose(atom(), atom()) :: {:clear, atom()} | {:down, cause()} | {:undetermined, atom()}
  def diagnose(listing, chat) do
    cond do
      chat == :ok ->
        {:clear, :chat_answered}

      chat in @alive_classes ->
        {:clear, :model_scope}

      :auth_failed in [chat, listing] ->
        {:down, :credential_invalid}

      :credential_missing in [chat, listing] ->
        {:down, :credential_missing}

      chat == :billing_exhausted ->
        {:down, :billing_exhausted}

      chat == :rate_limited ->
        {:down, :rate_limited}

      chat in [:provider_error, :timeout, :unreachable] and listing == :ok ->
        {:down, :inference_outage}

      chat in [:provider_error, :timeout, :unreachable] ->
        {:down, :outage}

      chat == :not_probed and listing in [:timeout, :unreachable, :provider_error] ->
        {:down, :outage}

      true ->
        {:undetermined, :no_test_reached_the_vendor}
    end
  end

  @spec persistence(cause()) :: :operator | :transient
  def persistence(cause) when cause in @human_causes, do: :operator
  def persistence(cause) when cause in @transient_causes, do: :transient

  @spec recheck_delay(map(), :operator | :transient, non_neg_integer()) :: pos_integer()
  def recheck_delay(cfg, persistence, n) do
    list = Map.fetch!(cfg.schedule, persistence)
    Enum.at(list, n) || List.last(list)
  end

  @spec chat_result(term()) :: atom()
  def chat_result({:ok, _}), do: :ok
  def chat_result({:error, :schema, _}), do: :not_probed

  def chat_result({:error, _class, reason}) when is_binary(reason) do
    cond do
      Crane.Vendor.HealthGate.refused_before_wire?(:execution, reason) and
          not String.starts_with?(reason, "vendor billing exhausted") ->
        :not_probed

      String.starts_with?(reason, "vendor billing exhausted") ->
        :billing_exhausted

      String.starts_with?(reason, "vendor API rate limited") ->
        :rate_limited

      String.starts_with?(reason, "vendor API provider error") ->
        :provider_error

      String.starts_with?(reason, "vendor API returned HTTP ") ->
        case Regex.run(~r/^vendor API returned HTTP (\d{3}): (.*)$/s, reason) do
          [_, status, body] ->
            Crane.Vendor.Failure.classify(String.to_integer(status), unquote_body(body)).class

          _ ->
            :unknown
        end

      String.starts_with?(reason, "vendor API request failed: ") ->
        cond do
          reason =~ ~s("timeout") ->
            :timeout

          reason =~ ~s("unknown_profile") ->
            :credential_missing

          reason =~ ~s("transport") or reason =~ ~s("upstream_dropped") or
              reason =~ ~s("internal") ->
            :unreachable

          true ->
            :not_probed
        end

      true ->
        :unknown
    end
  end

  def chat_result(_), do: :unknown

  @spec listing_result(term()) :: atom()
  def listing_result({:ok, _}), do: :ok
  def listing_result({:error, {:vendor_status, s}}) when s in [401, 403], do: :auth_failed
  def listing_result({:error, {:vendor_status, 402}}), do: :billing_exhausted
  def listing_result({:error, {:vendor_status, 429}}), do: :rate_limited

  def listing_result({:error, {:vendor_status, s}}) when is_integer(s) and s >= 500,
    do: :provider_error

  def listing_result({:error, {:vendor_status, _}}), do: :ok
  def listing_result({:error, reason}), do: listing_transport(transport_signal(reason))
  def listing_result(_), do: :not_probed

  defp listing_transport(:ignore), do: :not_probed
  defp listing_transport(signal), do: signal

  @impl true
  def init(opts) do
    cfg = build_cfg(opts)
    state = %{cfg: cfg, profiles: %{}, probe_fn: Keyword.get(opts, :probe_fn)}

    if is_integer(cfg.tick_ms) and cfg.tick_ms > 0,
      do: Process.send_after(self(), :tick, cfg.tick_ms)

    if cfg.rehydrate, do: {:ok, state, {:continue, :rehydrate}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:rehydrate, state) do
    {:noreply, %{state | profiles: rehydrate(state.cfg)}}
  end

  @impl true
  def handle_cast({:observe, _profile_id, _signal, _at}, %{cfg: %{mode: :off}} = state),
    do: {:noreply, state}

  def handle_cast({:observe, profile_id, signal, at}, state) do
    entry = Map.get(state.profiles, profile_id, new_entry())

    entry =
      cond do
        signal == :ok or signal in @alive_classes ->
          answered(profile_id, entry, signal, at)

        signal in @profile_classes ->
          failed(profile_id, entry, signal, at, state.cfg)

        true ->
          entry
      end

    {:noreply, put_in(state.profiles[profile_id], entry)}
  end

  def handle_cast({:escalate, profile_id}, state) do
    case Map.get(state.profiles, profile_id) do
      %{status: :down, alert_item: nil} = e ->
        item =
          alert(profile_id, Map.put(e, :down_for_ms, now() - e.down_at), state.cfg, :long_outage)

        {:noreply, put_in(state.profiles[profile_id], %{e | alert_item: item || :failed})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:probe_result, profile_id, listing, chat, at}, state) do
    entry = Map.get(state.profiles, profile_id, new_entry())

    {:noreply,
     put_in(
       state.profiles[profile_id],
       apply_probe(profile_id, entry, listing, chat, at, state.cfg)
     )}
  end

  @impl true
  def handle_call({:routable?, profile_id, deployment}, _from, state) do
    reply =
      case {state.cfg.mode, Map.get(state.profiles, profile_id)} do
        {:enforce, %{status: :down}} ->
          profile_id == deployment and not state.cfg.enforce_deployment

        _ ->
          true
      end

    {:reply, reply, state}
  end

  def handle_call({:claim_due, at}, _from, state) do
    cfg = state.cfg

    due =
      for {p, e} <- state.profiles,
          not e.probing,
          e.status == :suspect or (e.status == :down and e.recheck_at <= at),
          do: p

    escalate =
      for {p, %{status: :down, persistence: :transient, alert_item: nil} = e} <- state.profiles,
          at - e.down_at >= cfg.escalate_after_ms,
          do: p

    profiles = Enum.reduce(due, state.profiles, fn p, acc -> put_in(acc[p].probing, true) end)
    {:reply, {due, escalate}, %{state | profiles: profiles}}
  end

  def handle_call(:probe_fn, _from, state), do: {:reply, state.probe_fn, state}

  def handle_call(:status, _from, state) do
    reply =
      Map.new(state.profiles, fn {p, e} ->
        {p,
         Map.take(e, [
           :status,
           :cause,
           :persistence,
           :down_at,
           :recheck_at,
           :rechecks,
           :run,
           :last_tests,
           :alert_item,
           :probing
         ])}
      end)

    {:reply, reply, state}
  end

  def handle_call({:configure, opts}, _from, state) do
    {probe_fn, opts} = Map.pop(opts, :probe_fn, state.probe_fn)

    {:reply, :ok,
     %{state | cfg: Map.merge(state.cfg, Map.take(opts, Map.keys(@defaults))), probe_fn: probe_fn}}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | cfg: build_cfg([]), profiles: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.cfg.tick_ms)
    me = self()
    Task.start(fn -> tick(server: me) end)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp new_entry do
    %{
      status: :healthy,
      cause: nil,
      persistence: nil,
      down_at: nil,
      recheck_at: nil,
      rechecks: 0,
      run: empty_run(),
      last_tests: nil,
      alert_item: nil,
      probing: false
    }
  end

  defp empty_run, do: %{count: 0, first_ms: nil, last_ms: nil, classes: %{}}

  defp answered(profile_id, %{status: :down} = entry, signal, at) do
    reinstate(profile_id, entry, at, %{by: :live_call, signal: signal})
  end

  defp answered(profile_id, %{status: :suspect} = entry, signal, _at) do
    Logger.info("[profile_health] #{profile_id} answered (#{signal}) — suspicion cleared")
    %{entry | status: :healthy, run: empty_run()}
  end

  defp answered(_profile_id, entry, _signal, _at), do: %{entry | run: empty_run()}

  defp failed(profile_id, entry, signal, at, cfg) do
    run = entry.run

    run = %{
      count: run.count + 1,
      first_ms: run.first_ms || at,
      last_ms: at,
      classes: Map.update(run.classes, signal, 1, &(&1 + 1))
    }

    entry = %{entry | run: run}

    if entry.status == :healthy and suspect?(run, cfg) do
      Logger.warning(
        "[profile_health] #{profile_id} SUSPECT — #{run.count} failures without an answer (#{inspect(run.classes)})"
      )

      emit("vendor_profile_suspect", profile_id, %{run: run_payload(run)})
      %{entry | status: :suspect}
    else
      entry
    end
  end

  defp apply_probe(profile_id, entry, listing, chat, at, cfg) do
    entry = %{entry | probing: false, last_tests: %{listing: listing, chat: chat, at: at}}

    case {entry.status, diagnose(listing, chat)} do
      {:down, {:clear, why}} ->
        reinstate(profile_id, entry, at, %{by: :recheck, why: why, listing: listing, chat: chat})

      {:healthy, {:clear, _cause_note}} ->
        %{entry | run: empty_run()}

      {_, {:clear, why}} ->
        emit("vendor_profile_cleared", profile_id, %{
          why: why,
          listing: listing,
          chat: chat,
          run: run_payload(entry.run)
        })

        %{entry | status: :healthy, run: empty_run()}

      {:down, {:down, cause}} ->
        n = entry.rechecks + 1
        persistence = persistence(cause)
        next = at + recheck_delay(cfg, persistence, n)

        emit("vendor_profile_recheck_failed", profile_id, %{
          cause: cause,
          listing: listing,
          chat: chat,
          rechecks: n,
          recheck_at: iso(next)
        })

        %{entry | cause: cause, persistence: persistence, rechecks: n, recheck_at: next}

      {_, {:down, cause}} ->
        go_down(profile_id, entry, cause, listing, chat, at, cfg)

      {:down, {:undetermined, why}} ->
        next = at + recheck_delay(cfg, entry.persistence || :transient, entry.rechecks)

        emit("vendor_profile_recheck_undetermined", profile_id, %{
          why: why,
          listing: listing,
          chat: chat,
          recheck_at: iso(next)
        })

        %{entry | recheck_at: next}

      {_, {:undetermined, _cause_note}} ->
        entry
    end
  end

  defp go_down(profile_id, entry, cause, listing, chat, at, cfg) do
    persistence = persistence(cause)
    next = at + recheck_delay(cfg, persistence, 0)

    Logger.warning(
      "[profile_health] #{profile_id} DOWN — #{cause} (#{persistence}); listing=#{listing} chat=#{chat}; recheck #{iso(next)}"
    )

    emit("vendor_profile_down", profile_id, %{
      cause: cause,
      persistence: persistence,
      listing: listing,
      chat: chat,
      run: run_payload(entry.run),
      recheck_at: iso(next),
      mode: cfg.mode,
      routing_effect: routing_effect(profile_id, cfg)
    })

    entry = %{
      entry
      | status: :down,
        cause: cause,
        persistence: persistence,
        down_at: at,
        recheck_at: next,
        rechecks: 0
    }

    item =
      if persistence == :operator and cause != :billing_exhausted,
        do: alert(profile_id, entry, cfg, :operator_cause)

    %{entry | alert_item: item}
  end

  defp reinstate(profile_id, entry, at, how) do
    Logger.info(
      "[profile_health] #{profile_id} REINSTATED (#{inspect(how)}) after #{entry.cause}"
    )

    emit(
      "vendor_profile_reinstated",
      profile_id,
      Map.merge(how, %{
        cause: entry.cause,
        down_for_s: if(entry.down_at, do: div(at - entry.down_at, 1000)),
        rechecks: entry.rechecks
      })
    )

    note_alert_resolved(entry.alert_item, profile_id, at)
    new_entry()
  end

  defp routing_effect(profile_id, cfg) do
    cond do
      cfg.mode != :enforce ->
        "none (mode #{cfg.mode})"

      profile_id == deployment_profile() and not cfg.enforce_deployment ->
        "none (deployment profile, enforce_deployment: false)"

      true ->
        "steering skips it; calls naming it are refused before the wire"
    end
  end

  defp run_probe(server, profile_id, opts) do
    probe_fn =
      Keyword.get(opts, :probe_fn) || GenServer.call(server, :probe_fn) || (&default_probe/1)

    %{listing: listing, chat: chat} =
      try do
        probe_fn.(profile_id)
      rescue
        e ->
          Logger.warning(
            "[profile_health] probe of #{profile_id} raised: #{Exception.message(e)}"
          )

          %{listing: :not_probed, chat: :not_probed}
      end

    GenServer.cast(server, {:probe_result, profile_id, listing, chat, now()})
  end

  @doc false
  def default_probe(profile_id) do
    listing =
      safely(fn ->
        if profile_id in Crane.Vendor.Catalog.discoverable_profiles(),
          do: listing_result(Crane.Vendor.Catalog.refresh(profile_id)),
          else: :not_probed
      end)

    chat =
      safely(fn ->
        chat_result(
          Crane.Tools.VendorModel.execute(%{
            "__job_id__" => "profile-health-probe-#{:erlang.unique_integer([:positive])}",
            "prompt" => "Reply with the single word: ok",
            "profile" => Atom.to_string(profile_id),
            "model" => probe_model(profile_id),
            "max_tokens" => 64,
            "__health_probe__" => true
          })
        )
      end)

    %{listing: listing, chat: chat}
  end

  defp safely(fun) do
    fun.()
  rescue
    _ -> :not_probed
  catch
    _, _ -> :not_probed
  end

  defp probe_model(profile_id) do
    cfg = Application.get_env(:crane, __MODULE__, [])

    case get_in(Map.new(cfg), [:probe_models, profile_id]) do
      m when is_binary(m) ->
        m

      _ ->
        case Crane.Vendor.Profiles.fetch(profile_id) do
          {:ok, %{default_model: m}} when is_binary(m) -> m
          _ -> nil
        end
    end
  end

  defp alert(_profile_id, _entry, %{alert: false}, _cause_note), do: nil

  defp alert(profile_id, entry, _cfg, why) do
    attrs = board_attrs(profile_id, entry, why)

    if Enum.any?(
         Crane.AddressBoard.all_pending(),
         &(Map.get(&1, "source_id") == attrs["source_id"])
       ) do
      nil
    else
      case Crane.AddressBoard.create(attrs) do
        {:ok, item} -> item["id"]
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  def board_attrs(profile_id, entry, why) do
    ask =
      case entry.cause do
        :credential_invalid ->
          "the #{profile_id} API key was refused (expired, revoked or out of scope) — it needs rotating"

        :credential_missing ->
          "the secrets broker holds no #{profile_id} profile — its credential needs provisioning"

        :billing_exhausted ->
          "the #{profile_id} account is out of credit — it needs more credit added"

        other ->
          "#{profile_id} has been unreachable (#{other}) for over #{div(Map.get(entry, :down_for_ms) || 0, 3_600_000)} h — check the vendor's status page"
      end

    %{
      "title" => "[vendor] #{profile_id} delisted: #{entry.cause}",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:vendor_profile_health",
      "source_id" => "vendor-profile-down:#{profile_id}",
      "context" =>
        "Crane.Vendor.ProfileHealth took #{profile_id} out of routing (#{why}): #{ask}. Evidence: the failure run " <>
          "#{inspect(run_payload(entry.run))} and two tests (listing + one minimal chat) on the " <>
          "`vendor:profile_health` stream (`vendor_profile_down`). Steered steps go to the deployment profile meanwhile; " <>
          "it is re-tested on a #{entry.persistence} backoff and reinstated automatically when a test answers.",
      "next_step" =>
        "Tell Operator: #{ask}. Nothing else is needed — the profile comes back on its own once a recheck answers " <>
          "(`vendor_profile_reinstated`).",
      "tags" => ["crane", "vendor", "profile_health", to_string(profile_id)]
    }
  end

  defp note_alert_resolved(item, profile_id, at) when is_binary(item) do
    Crane.AddressBoard.update_next_step(
      item,
      "RESOLVED #{iso(at)}: #{profile_id} answered a recheck and was reinstated automatically — close this."
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp note_alert_resolved(_item, _profile_id, _at), do: :ok

  @doc false
  def rehydrate(cfg, events \\ nil) do
    events =
      events ||
        EventLog.recent(@stream, @rehydrate_window)
        |> tap(fn evs ->
          if length(evs) >= @rehydrate_window,
            do:
              Logger.warning(
                "[profile_health] rehydrate read a full window of #{@rehydrate_window} events — older state not restored"
              )
        end)

    at = now()

    events
    |> Enum.filter(&(&1.type in ["vendor_profile_down", "vendor_profile_reinstated"]))
    |> Enum.reduce(%{}, fn e, acc ->
      p = e.payload["profile"] || e.payload[:profile]
      key = to_profile_atom(p)
      if is_nil(key) or Map.has_key?(acc, key), do: acc, else: Map.put(acc, key, e)
    end)
    |> Enum.flat_map(fn
      {p, %{type: "vendor_profile_down", payload: pl}} ->
        cause = to_cause(pl["cause"] || pl[:cause])

        if cause do
          Logger.info(
            "[profile_health] #{p} rehydrated DOWN (#{cause}) — re-testing on the first tick"
          )

          [
            {p,
             %{
               new_entry()
               | status: :down,
                 cause: cause,
                 persistence: persistence(cause),
                 down_at: at,
                 recheck_at: at,
                 alert_item: if(cfg.alert, do: :rehydrated)
             }}
          ]
        else
          []
        end

      _ ->
        []
    end)
    |> Map.new()
  rescue
    e ->
      Logger.warning("[profile_health] rehydrate failed: #{Exception.message(e)}")
      %{}
  end

  defp to_profile_atom(p) when is_atom(p) and not is_nil(p), do: p

  defp to_profile_atom(p) when is_binary(p) do
    Enum.find(Crane.Vendor.Profiles.configured_ids(), &(Atom.to_string(&1) == p))
  end

  defp to_profile_atom(_), do: nil

  defp to_cause(c) when is_atom(c) and c in @human_causes, do: c
  defp to_cause(c) when is_atom(c) and c in @transient_causes, do: c

  defp to_cause(c) when is_binary(c) do
    Enum.find(@human_causes ++ @transient_causes, &(Atom.to_string(&1) == c))
  end

  defp to_cause(_), do: nil

  defp build_cfg(opts) do
    app = Application.get_env(:crane, __MODULE__, []) |> Map.new()

    Map.merge(@defaults, Map.take(app, Map.keys(@defaults)))
    |> Map.merge(Map.take(Map.new(opts), Map.keys(@defaults)))
  end

  defp deployment_profile, do: Application.get_env(:crane, :routing_remote_profile, :default)

  defp run_payload(run) do
    %{
      failures: run.count,
      span_s: if(run.first_ms, do: div(run.last_ms - run.first_ms, 1000), else: 0),
      classes: Map.new(run.classes, fn {k, v} -> {Atom.to_string(k), v} end)
    }
  end

  defp emit(type, profile_id, payload) do
    EventLog.append(@stream, type, Map.put(payload, :profile, profile_id))
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp now, do: System.system_time(:millisecond)

  defp iso(nil), do: nil

  defp iso(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  rescue
    _ -> inspect(ms)
  end

  defp iso(other), do: inspect(other)

  defp unquote_body("\"" <> _ = quoted) do
    case Code.string_to_quoted(quoted) do
      {:ok, s} when is_binary(s) -> s
      _ -> quoted
    end
  rescue
    _ -> quoted
  end

  defp unquote_body(body), do: body
end
