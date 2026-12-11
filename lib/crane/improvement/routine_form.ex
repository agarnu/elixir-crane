# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RoutineForm do
  @moduledoc """
  Holds the routine form records that let a routine use a stored prefetch rule set or tier
  spec in place of the default agentic form. Each change is appended as an event to the
  routine_form stream and folded into a cached state keyed by routine key and form kind.
  Embedding requires origin, via, and by fields, rejects inside_out origins, respects
  cooldowns, and refuses guard prefixes that overlap another form under the same caller;
  prefetch rules must be read-only. Repeated fallbacks within a window auto-revert the form
  with a cooldown, and job outcomes are tracked for coverage.
  - embed/3 and embed_form/4 install a prefetch or tier form.
  - revert/2 and fallback/4 remove a form; fallback reverts once the limit is reached.
  - escalate/5 and applied/5 record job outcomes; coverage/2 summarizes them.
  - apply_env/1 syncs configured prefetch keys with stored forms.
  - boot/1 rebuilds the cache from the event log.
  """

  require Logger

  alias Crane.Improvement.RoutineProfile

  @stream "improvement:routine_form"
  @embedded "routine_form_embedded"
  @reverted "routine_form_reverted"
  @fallback "routine_form_fallback"
  @escalated "routine_form_escalated"
  @applied "routine_form_applied"
  @skipped "routine_form_env_skipped"
  @origins [:outside_in, :top_down, :bottom_up, :inside_out]
  @kinds ["prefetch", "tier"]
  @cache {__MODULE__, :state}

  @defaults %{
    fallback_limit: 3,
    fallback_window_days: 7,
    fallback_cooldown_days: 7,
    ledger_read: 5_000
  }

  def params, do: Map.merge(@defaults, Map.new(Application.get_env(:crane, :routine_form, [])))

  def stream, do: @stream

  def origins, do: @origins

  def kinds, do: @kinds

  @spec embed(String.t(), [map()], keyword() | map()) :: {:ok, map()} | {:error, term()}
  def embed(key, rules, attrs), do: embed_form(key, "prefetch", rules, attrs)

  @spec embed_form(String.t(), String.t(), term(), keyword() | map()) ::
          {:ok, map()} | {:error, term()}
  def embed_form(key, kind, spec, attrs) when is_binary(key) and kind in @kinds do
    attrs = Map.new(attrs)
    st = ensure_loaded()
    now = Map.get(attrs, :now, DateTime.utc_now())

    with :ok <- door(attrs),
         :ok <- if(attrs.origin == :inside_out, do: {:error, :self_embed}, else: :ok),
         :ok <- cooldown(st, {key, kind}, now),
         {:ok, guard} <- guard(attrs[:guard]),
         :ok <- overlap(st, key, kind, guard),
         {:ok, body} <- kind_check(kind, spec, attrs) do
      payload =
        Map.merge(body, %{
          key: key,
          form: kind,
          guard: guard,
          origin: Atom.to_string(attrs.origin),
          via: attrs.via,
          by: attrs.by,
          evidence: Map.get(attrs, :evidence, %{})
        })

      write(attrs, @embedded, payload)
      update_cache(&apply_event(&1, %{type: @embedded, payload: stringify(payload), at: now}))
      {:ok, current(key, kind)}
    end
  end

  def embed_form(_key, _kind, _spec, _attrs), do: {:error, :door_required}

  defp kind_check("prefetch", rules, attrs) do
    with {:ok, rules} <- read_only_rules(rules, attrs), do: {:ok, %{rules: rules}}
  end

  defp kind_check("tier", spec, attrs) do
    with {:ok, spec} <- Crane.Improvement.RoutineTier.check_spec(spec, attrs),
         do: {:ok, %{spec: spec}}
  end

  @spec revert(String.t(), keyword() | map()) :: {:ok, map()} | {:error, atom()}
  def revert(key, attrs) when is_binary(key) do
    attrs = Map.new(attrs)
    kind = Map.get(attrs, :form, "prefetch")
    ensure_loaded()

    with :ok <- door(attrs),
         true <- kind in @kinds || {:error, :unknown_form} do
      case current(key, kind) do
        %{form: ^kind} ->
          now = Map.get(attrs, :now, DateTime.utc_now())

          payload = %{
            key: key,
            from: kind,
            origin: Atom.to_string(attrs.origin),
            via: attrs.via,
            by: attrs.by,
            reason: Map.get(attrs, :reason),
            cooldown_until: Map.get(attrs, :cooldown_until)
          }

          write(attrs, @reverted, payload)
          update_cache(&apply_event(&1, %{type: @reverted, payload: stringify(payload), at: now}))
          {:ok, current(key, kind)}

        form ->
          {:ok, form}
      end
    end
  end

  def revert(_key, _attrs), do: {:error, :door_required}

  @spec fallback(String.t(), String.t(), String.t(), keyword()) :: :ok | {:reverted, map()}
  def fallback(key, job_id, reason, opts \\ []) do
    ensure_loaded()
    kind = Keyword.get(opts, :form, "prefetch")
    now = Keyword.get(opts, :now, DateTime.utc_now())
    attrs = opts |> Keyword.delete(:form) |> Map.new()
    payload = %{key: key, form: kind, job_id: job_id, reason: reason}
    write(attrs, @fallback, payload)
    update_cache(&apply_event(&1, %{type: @fallback, payload: stringify(payload), at: now}))

    p = params()
    n = fallbacks_within(state(), key, now, p.fallback_window_days, kind)

    if n >= p.fallback_limit and current(key, kind).form == kind do
      until = now |> DateTime.add(p.fallback_cooldown_days, :day) |> DateTime.to_iso8601()

      {:ok, form} =
        revert(
          key,
          Map.merge(attrs, %{
            form: kind,
            origin: :top_down,
            via: "runtime:deopt",
            by: "routine_form",
            reason:
              "#{n} fallbacks within #{p.fallback_window_days} days (limit #{p.fallback_limit}); last: #{reason}",
            cooldown_until: until,
            now: now
          })
        )

      {:reverted, form}
    else
      :ok
    end
  end

  @spec escalate(String.t(), String.t(), String.t(), String.t(), keyword()) :: :ok
  def escalate(key, kind, job_id, reason, opts \\ []) do
    ensure_loaded()
    now = Keyword.get(opts, :now, DateTime.utc_now())
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
    payload = %{key: key, form: kind, job_id: job_id, reason: reason, to: Keyword.get(opts, :to)}
    append.(@stream, @escalated, payload)
    if is_binary(job_id), do: append.("job:" <> job_id, @escalated, payload)
    update_cache(&apply_event(&1, %{type: @escalated, payload: stringify(payload), at: now}))
    :ok
  rescue
    e ->
      Crane.FailSoft.record("routine_form.escalate", e)
      :ok
  catch
    kind, reason ->
      Crane.FailSoft.record("routine_form.escalate", {kind, reason})
      :ok
  end

  @spec applied(String.t(), String.t(), String.t(), String.t() | nil, keyword()) :: :ok
  def applied(key, kind, job_id, arm \\ nil, opts \\ []) do
    ensure_loaded()
    now = Keyword.get(opts, :now, DateTime.utc_now())
    payload = %{key: key, form: kind, job_id: job_id, arm: arm}
    write(Map.new(Keyword.take(opts, [:append])), @applied, payload)
    update_cache(&apply_event(&1, %{type: @applied, payload: stringify(payload), at: now}))
    :ok
  rescue
    e ->
      Crane.FailSoft.record("routine_form.applied", e)
      :ok
  end

  @doc false
  def env_skipped(key, kind, why, opts) do
    {reason, until, other} =
      case why do
        {:cooldown, until} -> {"deopt_cooldown", until, nil}
        {:guard_overlap, other} -> {"guard_overlap", nil, other}
        other -> {to_string(other), nil, nil}
      end

    write(Map.new(Keyword.take(opts, [:append])), @skipped, %{
      key: key,
      reason: reason,
      until: until,
      other: other,
      form: kind
    })

    reason
  end

  @spec fallbacks_within(map(), String.t(), DateTime.t(), number(), String.t()) ::
          non_neg_integer()
  def fallbacks_within(st, key, now, days, kind \\ "prefetch") do
    cutoff = DateTime.add(now, -round(days * 86_400), :second)

    st.fallbacks
    |> Map.get({key, kind}, [])
    |> Enum.count(fn {_job, at} -> at_after?(at, cutoff) end)
  end

  defp door(%{origin: o, via: v, by: b})
       when o in @origins and is_binary(v) and v != "" and is_binary(b) and b != "",
       do: :ok

  defp door(_), do: {:error, :door_required}

  defp cooldown(st, unit, now) do
    case st.cooldowns[unit] do
      until when is_binary(until) ->
        if at_after?(until, now), do: {:error, {:cooldown, until}}, else: :ok

      _ ->
        :ok
    end
  end

  defp overlap(st, key, kind, %{goal_prefix: p}) do
    caller = caller_of(key)

    Enum.find_value(st.forms, :ok, fn
      {{other, ^kind}, %{form: ^kind, guard: %{goal_prefix: q}}} when other != key ->
        if caller_of(other) == caller and
             (String.starts_with?(p, q) or String.starts_with?(q, p)),
           do: {:error, {:guard_overlap, other}}

      _ ->
        nil
    end)
  end

  @doc false
  def caller_of(key) do
    case String.split(key, ":") do
      [_] -> key
      parts -> parts |> Enum.drop(-1) |> Enum.join(":")
    end
  end

  defp guard(g) do
    case normalize_guard(g) do
      %{goal_prefix: _} = guard -> {:ok, guard}
      nil -> {:error, :no_guard}
    end
  end

  @spec normalize_guard(term()) :: %{goal_prefix: String.t()} | nil
  def normalize_guard(%{goal_prefix: p}) when is_binary(p) and p != "", do: %{goal_prefix: p}
  def normalize_guard(%{"goal_prefix" => p}) when is_binary(p) and p != "", do: %{goal_prefix: p}
  def normalize_guard(_), do: nil

  defp read_only_rules(rules, attrs) when is_list(rules) and rules != [] do
    normalized = Enum.map(rules, &RoutineProfile.normalize_rule/1)
    opts = if attrs[:manifest_fn], do: [manifest_fn: attrs.manifest_fn], else: []

    cond do
      Enum.any?(normalized, &is_nil/1) ->
        {:error, :no_rules}

      Enum.all?(normalized, &RoutineProfile.read_only?(&1, opts)) ->
        {:ok, Enum.map(normalized, &%{&1 | read_only: true})}

      true ->
        {:error, :not_read_only}
    end
  end

  defp read_only_rules(_, _), do: {:error, :no_rules}

  defp write(attrs, type, payload) do
    append = Map.get(attrs, :append, &Crane.EventLog.append/3)
    append.(@stream, type, payload)
  end

  @spec current(String.t()) :: map()
  def current(key) when is_binary(key), do: current(key, "prefetch")

  @spec current(String.t(), String.t()) :: map()
  def current(key, kind) when is_binary(key) do
    Map.get(ensure_loaded().forms, {key, kind}, agentic(kind))
  end

  defp ensure_loaded do
    st = state()
    if st.loaded, do: st, else: boot(apply_env: false)
  end

  @spec prefetch_keys(String.t() | nil) :: [{String.t(), map()}]
  def prefetch_keys(caller), do: keys_in(caller, "prefetch")

  @spec keys_in(String.t() | nil, String.t()) :: [{String.t(), map()}]
  def keys_in(caller, kind) when is_binary(caller) do
    prefix = caller <> ":"

    for {{key, ^kind}, %{form: ^kind} = f} <- state().forms,
        String.starts_with?(key, prefix),
        do: {key, f}
  end

  def keys_in(_, _), do: []

  @spec all_in(String.t()) :: [{String.t(), map()}]
  def all_in(kind) do
    for {{key, ^kind}, %{form: ^kind} = f} <- ensure_loaded().forms, do: {key, f}
  end

  @spec coverage(String.t(), String.t()) :: map()
  def coverage(key, kind),
    do: coverage_of(Map.get(ensure_loaded().outcomes, {key, kind}, empty_outcomes()))

  @doc false
  def coverage_of(o) do
    applied = MapSet.size(o.applied_jobs)
    faults = MapSet.size(o.fault_jobs)
    escalated_only = Map.drop(o.escalated_jobs, MapSet.to_list(o.fault_jobs))
    escalated = map_size(escalated_only)
    covered = max(applied - escalated - faults, 0)

    %{
      applied: applied,
      escalated: escalated,
      faults: faults,
      covered: covered,
      covered_share: if(applied == 0, do: nil, else: Float.round(covered / applied, 3)),
      escalation_reasons: escalated_only |> Map.values() |> Enum.frequencies()
    }
  end

  @spec escalated?(String.t(), String.t(), String.t()) :: boolean()
  def escalated?(key, kind, job_id) do
    o = Map.get(ensure_loaded().outcomes, {key, kind}, empty_outcomes())
    Map.has_key?(o.escalated_jobs, job_id)
  end

  @spec faulted?(String.t(), String.t(), String.t()) :: boolean()
  def faulted?(key, kind, job_id) do
    o = Map.get(ensure_loaded().outcomes, {key, kind}, empty_outcomes())
    MapSet.member?(o.fault_jobs, job_id)
  end

  defp agentic(kind),
    do: %{
      form: "agentic",
      kind: kind,
      rules: [],
      spec: nil,
      guard: nil,
      since: nil,
      origin: nil,
      via: nil
    }

  @spec fold([map()]) :: map()
  def fold(events), do: Enum.reduce(events, empty(), &apply_event(&2, &1))

  defp empty, do: %{forms: %{}, fallbacks: %{}, cooldowns: %{}, outcomes: %{}, loaded: false}

  defp empty_outcomes,
    do: %{applied_jobs: MapSet.new(), escalated_jobs: %{}, fault_jobs: MapSet.new()}

  defp kind_of(p, field \\ "form") do
    case p[field] do
      k when k in @kinds -> k
      nil -> "prefetch"
      other -> other
    end
  end

  defp apply_event(st, %{type: @embedded, payload: p} = e) do
    kind = kind_of(p)
    unit = {p["key"], kind}

    form =
      %{
        form: kind,
        kind: kind,
        rules: [],
        spec: nil,
        guard: normalize_guard(p["guard"]),
        since: iso(e[:at]),
        origin: p["origin"],
        via: p["via"]
      }
      |> Map.merge(embedded_body(kind, p))

    %{
      st
      | forms: Map.put(st.forms, unit, form),
        outcomes: Map.put(st.outcomes, unit, empty_outcomes())
    }
  end

  defp apply_event(st, %{type: @reverted, payload: p} = e) do
    kind = kind_of(p, "from")
    unit = {p["key"], kind}
    form = %{agentic(kind) | since: iso(e[:at]), origin: p["origin"], via: p["via"]}

    cooldowns =
      if p["cooldown_until"],
        do: Map.put(st.cooldowns, unit, p["cooldown_until"]),
        else: st.cooldowns

    %{
      st
      | forms: Map.put(st.forms, unit, form),
        fallbacks: Map.delete(st.fallbacks, unit),
        cooldowns: cooldowns
    }
  end

  defp apply_event(st, %{type: @fallback, payload: p} = e) do
    kind = kind_of(p)
    unit = {p["key"], kind}

    case st.forms[unit] do
      %{form: ^kind} ->
        entry = {p["job_id"], iso(e[:at])}

        %{
          st
          | fallbacks: Map.update(st.fallbacks, unit, [entry], &[entry | &1]),
            outcomes:
              bump(st.outcomes, unit, fn o ->
                %{o | fault_jobs: MapSet.put(o.fault_jobs, p["job_id"])}
              end)
        }

      _ ->
        st
    end
  end

  defp apply_event(st, %{type: @escalated, payload: p}) do
    unit = {p["key"], kind_of(p)}
    class = reason_class(p["reason"])

    %{
      st
      | outcomes:
          bump(st.outcomes, unit, fn o ->
            %{o | escalated_jobs: Map.put_new(o.escalated_jobs, p["job_id"], class)}
          end)
    }
  end

  defp apply_event(st, %{type: @applied, payload: p}) do
    %{
      st
      | outcomes:
          bump(
            st.outcomes,
            {p["key"], kind_of(p)},
            &%{&1 | applied_jobs: MapSet.put(&1.applied_jobs, p["job_id"])}
          )
    }
  end

  defp apply_event(st, _), do: st

  defp embedded_body("tier", p),
    do: %{spec: Crane.Improvement.RoutineTier.normalize_spec(p["spec"])}

  defp embedded_body(_, p),
    do: %{
      rules:
        (p["rules"] || []) |> Enum.map(&RoutineProfile.normalize_rule/1) |> Enum.reject(&is_nil/1)
    }

  defp bump(outcomes, unit, f),
    do: Map.put(outcomes, unit, f.(Map.get(outcomes, unit, empty_outcomes())))

  @spec reason_class(term()) :: String.t()
  def reason_class(reason) when is_binary(reason),
    do: reason |> String.split(":", parts: 2) |> hd() |> String.trim()

  def reason_class(_), do: "unknown"

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at) <> "Z"
  defp iso(at) when is_binary(at), do: at
  defp iso(_), do: nil

  defp at_after?(at, %DateTime{} = ref) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, ref) == :gt
      _ -> false
    end
  end

  defp at_after?(_, _), do: false

  defp stringify(payload), do: payload |> Jason.encode!() |> Jason.decode!()

  defp state, do: :persistent_term.get(@cache, empty())

  defp update_cache(f) do
    st = state()
    :persistent_term.put(@cache, %{f.(st) | loaded: st.loaded})
  end

  @doc false
  def reset(opts \\ []) do
    :persistent_term.put(@cache, %{empty() | loaded: Keyword.get(opts, :loaded, true)})
    :ok
  end

  @doc false
  def loaded?, do: state().loaded

  @spec boot(keyword()) :: map()
  def boot(opts \\ []) do
    p = params()
    fetch = Keyword.get(opts, :fetch_fn, fn -> Crane.EventLog.fetch(@stream, p.ledger_read) end)

    st =
      case fetch.() do
        {:ok, events, _} ->
          events |> Enum.sort_by(&(&1[:id] || 0)) |> fold() |> Map.put(:loaded, true)

        other ->
          Logger.warning(
            "[routine_form] ledger read failed, every routine reads agentic: #{inspect(other) |> String.slice(0, 200)}"
          )

          %{empty() | loaded: true}
      end

    :persistent_term.put(@cache, st)

    if Keyword.get(opts, :apply_env, true) do
      apply_env(opts)
      Crane.Improvement.RoutineTier.apply_env(opts)
    end

    state()
  rescue
    e ->
      Crane.FailSoft.record("routine_form.boot", e)
      :persistent_term.put(@cache, %{empty() | loaded: true})
      state()
  end

  @spec apply_env(keyword()) :: [{String.t(), term()}]
  def apply_env(opts \\ []) do
    keys =
      Keyword.get_lazy(opts, :keys, fn ->
        Application.get_env(:crane, :routine_prefetch_keys, [])
      end)

    now = Keyword.get(opts, :now, DateTime.utc_now())
    row_fn = Keyword.get(opts, :row_fn, &RoutineProfile.newest_row/1)
    base = Map.new(Keyword.take(opts, [:append, :manifest_fn]) ++ [now: now])
    door = Map.merge(base, %{origin: :outside_in, via: "operator:env", by: "operator"})
    st = state()

    removed =
      for {{key, "prefetch"}, %{form: "prefetch", via: "operator:env"}} <- st.forms,
          key not in keys do
        {key, revert(key, Map.put(door, :reason, "removed from CRANE_ROUTINE_PREFETCH_KEYS"))}
      end

    added =
      for key <- keys, current(key).form != "prefetch" do
        row = row_fn.(key) || %{}
        rules = (row["rules"] || row[:rules] || []) |> Enum.map(&RoutineProfile.normalize_rule/1)
        ro = Enum.filter(rules, &(&1 && &1.read_only))
        guard = normalize_guard(row["guard"] || row[:guard])

        outcome =
          cond do
            ro == [] ->
              {:error, :no_profile_rule}

            is_nil(guard) ->
              {:error, :no_guard}

            true ->
              embed(
                key,
                ro,
                Map.merge(door, %{
                  guard: guard,
                  evidence: %{source: "routine_profiled", rules: length(rules)}
                })
              )
          end

        case outcome do
          {:ok, form} ->
            {key, {:ok, form}}

          {:error, why} ->
            reason = env_skipped(key, "prefetch", why, Keyword.take(opts, [:append]))

            Logger.warning(
              "[routine_form] #{key} listed in CRANE_ROUTINE_PREFETCH_KEYS not embedded: #{reason}"
            )

            {key, {:skipped, reason}}
        end
      end

    removed ++ added
  end
end
