# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace do
  @moduledoc """
  Facade over the governance trace store, which keeps open work items such as gaps, questions,
  routine and self-review needs in the governance:traces stream. It validates trace kinds and
  keys, derives each trace's origin and plane from its job, and clips long text. It sets
  whether traces are observed, enacted, or off, and which channels may enact them. It scores
  traces as stimulus against tier thresholds and works out which actors may take them. State
  changes go through Crane.Trace.Router, and failures are recorded and returned as errors
  rather than raised.
  - open/2 and close_by/3 open and close traces by kind and key
  - claim/4, release_claim/5 and hold_for/4 manage which actor holds a trace
  - stimulus/2 and fires?/2 compare a trace's score with its tier threshold
  - ineligible_reason/2 explains why an actor may not take a trace
  """

  alias Crane.Governance.StimulusLaw

  @stream "governance:traces"
  @modes [:observe, :enact, :off]
  @tiers [:addressed, :interest, :learned, :neighbourhood, :discovery, :closer, :orchestrator]
  @tier_multiple %{
    addressed: 1,
    interest: 1,
    learned: 1,
    neighbourhood: 2,
    discovery: 2,
    closer: 4,
    orchestrator: 8
  }
  @base_kinds ~w(standing_request gap question item staffing systemic_failure routine improvement self_review)
  @gap_subkinds ~w(tool skill actor check permission capability condition need code)
  @statuses ~w(open claimed unmet closed)
  @never_candidates ~w(engineer operator telegram_operator orchestrator)
  @origins ~w(internal operator external)
  @internal_origin_channels ~w(engineer curiosity_loop wake activation)
  @operator_origin_channels ~w(operator telegram_operator)
  @single_actor_kinds ~w(routine self_review gap:need)
  @long_text_kinds ~w(self_review routine)
  @long_text_max 3000
  @hold_prefixes ["change:", "workshop:"]

  @type t :: %{
          id: String.t(),
          kind: String.t(),
          key: String.t(),
          text: String.t() | nil,
          plane: String.t() | nil,
          lineage_root: String.t() | nil,
          conversation_id: String.t() | nil,
          written_by: String.t() | nil,
          detected_by: [String.t()],
          candidates: [String.t()],
          waiting_on: [String.t()],
          recurrences: non_neg_integer(),
          attempted: [map()],
          status: String.t(),
          resolution: map() | nil,
          probe: boolean(),
          source: map(),
          opened_at: String.t(),
          closed_at: String.t() | nil,
          claimed_by: String.t() | nil,
          claim_expires_at: String.t() | nil,
          origin: String.t()
        }

  def stream, do: @stream

  @spec mode() :: :observe | :enact | :off
  def mode do
    case Application.get_env(:crane, :trace_mode, :off) do
      m when m in @modes -> m
      _ -> :off
    end
  end

  def active?, do: mode() != :off

  @spec enact_channels() :: [String.t()]
  def enact_channels, do: channel_list(:trace_enact_channels)

  @spec closer_view_channels() :: [String.t()]
  def closer_view_channels, do: channel_list(:trace_closer_view_channels)

  defp channel_list(key) do
    case Application.get_env(:crane, key, []) do
      list when is_list(list) ->
        Enum.map(list, &to_string/1)

      bin when is_binary(bin) ->
        bin |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  @spec enacted_on?(String.t() | atom() | nil) :: boolean()
  def enacted_on?(channel) do
    active?() and
      (mode() == :enact or
         (is_binary(to_s(channel)) and
            (to_s(channel) in enact_channels() or
               to_s(channel) in ["activation", "activation_ext"])))
  end

  @spec closer_view?(String.t() | atom() | nil) :: boolean()
  def closer_view?(channel),
    do: active?() and is_binary(to_s(channel)) and to_s(channel) in closer_view_channels()

  defp to_s(nil), do: nil
  defp to_s(c) when is_atom(c), do: Atom.to_string(c)
  defp to_s(c) when is_binary(c), do: c
  defp to_s(_), do: nil

  @spec triage_animation() :: :observe | :enact
  def triage_animation do
    case Application.get_env(:crane, :trace_triage_animation, :observe) do
      :enact -> :enact
      "enact" -> :enact
      _ -> :observe
    end
  end

  @spec activation_kinds() :: [String.t()]
  def activation_kinds do
    raw =
      case Application.get_env(:crane, :trace_activation_kinds, []) do
        list when is_list(list) -> list
        bin when is_binary(bin) -> String.split(bin, ",")
        _ -> []
      end
      |> Enum.map(&(&1 |> to_string() |> String.trim()))

    if "all" in raw, do: kinds() -- ["gap:need"], else: Enum.filter(raw, &kind?/1)
  end

  @spec activation_enacted?(String.t()) :: boolean()
  def activation_enacted?("gap:need"), do: false
  def activation_enacted?(kind) when is_binary(kind), do: active?() and kind in activation_kinds()
  def activation_enacted?(_), do: false

  def activation_channel, do: "activation"

  @spec activation_channel(map()) :: String.t()
  def activation_channel(trace),
    do: if(origin(trace) == "external", do: "activation_ext", else: "activation")

  def origins, do: @origins

  @spec origin(map()) :: String.t()
  def origin(%{origin: o}) when o in @origins, do: o
  def origin(%{"origin" => o}) when o in @origins, do: o
  def origin(row), do: legacy_origin(row)

  @spec legacy_origin(map()) :: String.t()
  def legacy_origin(row) when is_map(row) do
    source = row[:source] || row["source"] || %{}
    job = is_map(source) && (source["job_id"] || source[:job_id])
    if is_binary(job) and job != "", do: job_origin(job), else: "internal"
  rescue
    _ -> "external"
  end

  def legacy_origin(_), do: "internal"

  @spec channel_origin(term()) :: String.t()
  def channel_origin(channel) do
    case to_s(channel) do
      nil -> "internal"
      c when c in @internal_origin_channels -> "internal"
      c when c in @operator_origin_channels -> "operator"
      _ -> "external"
    end
  end

  def enact_search_tiers?,
    do: Application.get_env(:crane, :trace_enact_search_tiers, true) in [true, "true"]

  def enacted_tiers do
    [:addressed, :interest, :learned] ++
      if(enact_search_tiers?(), do: [:neighbourhood, :discovery], else: []) ++ [:closer]
  end

  @spec own_actor(map()) :: String.t() | nil
  def own_actor(%{kind: "self_review", key: key}) when is_binary(key) and key != "", do: key

  def own_actor(%{kind: "routine", key: key}) when is_binary(key) do
    with [caller, _hex] <- String.split(key, ":", parts: 2),
         actor when actor != "" <- caller |> String.split("/") |> List.last() do
      actor
    else
      _ -> nil
    end
  end

  def own_actor(_), do: nil

  def own_need?(trace, actor) when is_binary(actor), do: own_actor(trace) == actor
  def own_need?(_, _), do: false

  def closers do
    case Application.get_env(:crane, :trace_closers, ["board-closer"]) do
      list when is_list(list) ->
        Enum.filter(list, &is_binary/1)

      bin when is_binary(bin) ->
        bin |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  def convenes?(kind), do: kind not in @single_actor_kinds

  def hold_holder?(holder) when is_binary(holder), do: String.starts_with?(holder, @hold_prefixes)
  def hold_holder?(_), do: false

  def held?(trace, now \\ DateTime.utc_now()),
    do: claimed?(trace, now) and hold_holder?(trace.claimed_by)

  def tiers, do: @tiers
  def tier_multiple, do: @tier_multiple

  def params do
    base = %{
      delta: StimulusLaw.defaults().delta,
      age_hours: 24,
      age_cap: 4,
      claim_ttl_seconds: 2 * 3600,
      discovery_ttl_hours: 24,
      animation_cap_per_hour: 2,
      animation_max_running: 3,
      activation_claim_ttl_seconds: 3600
    }

    Map.merge(base, Map.new(Application.get_env(:crane, :trace_params, %{})))
  end

  @spec kind?(term()) :: boolean()
  def kind?("gap:" <> sub), do: sub in @gap_subkinds
  def kind?(k) when is_binary(k), do: k in @base_kinds and k != "gap"
  def kind?(_), do: false

  def kinds, do: (@base_kinds -- ["gap"]) ++ Enum.map(@gap_subkinds, &"gap:#{&1}")

  @spec new(map()) :: {:ok, t()} | {:error, :bad_kind | :bad_key}
  def new(attrs) when is_map(attrs) do
    kind = attrs[:kind]
    key = attrs[:key]

    cond do
      not kind?(kind) -> {:error, :bad_kind}
      not (is_binary(key) and key != "") -> {:error, :bad_key}
      true -> {:ok, build(kind, key, attrs)}
    end
  end

  defp build(kind, key, attrs) do
    now = attrs[:now] || DateTime.utc_now()
    job_id = attrs[:job_id]

    %{
      id: attrs[:id] || id_for(kind, key, now),
      kind: kind,
      key: key,
      text: clip(kind, attrs[:text]),
      plane: attrs[:plane] || (job_id && job_plane(job_id)),
      lineage_root: attrs[:lineage_root] || (job_id && lineage_root_of(job_id)),
      conversation_id: attrs[:conversation_id] || (job_id && conversation_of(job_id)),
      written_by: attrs[:written_by],
      detected_by:
        Enum.uniq(List.wrap(attrs[:detected_by]) ++ List.wrap(attrs[:written_by]))
        |> Enum.filter(&is_binary/1),
      candidates: List.wrap(attrs[:candidates]) |> Enum.filter(&is_binary/1),
      waiting_on: List.wrap(attrs[:waiting_on]) |> Enum.filter(&is_binary/1) |> Enum.uniq(),
      recurrences: 0,
      attempted: [],
      status: "open",
      resolution: nil,
      probe: probe?(attrs, job_id),
      source:
        Map.new(attrs[:source] || %{}, fn {k, v} -> {to_string(k), v} end)
        |> Map.put_new("job_id", job_id),
      opened_at: DateTime.to_iso8601(now),
      closed_at: nil,
      claimed_by: nil,
      claim_expires_at: nil,
      origin: origin_for(attrs, job_id)
    }
  end

  defp origin_for(attrs, job_id) do
    derived = derive_origin(job_id)

    case to_s(attrs[:origin]) do
      o when o in @origins -> least_trusted(o, derived)
      _ -> derived
    end
  end

  defp least_trusted(a, b),
    do: Enum.max_by([a, b], &Enum.find_index(@origins, fn o -> o == &1 end))

  defp derive_origin(job_id) when is_binary(job_id) do
    case Crane.Context.Provenance.durable_channel(job_id) do
      {:ok, channel} -> channel_origin(channel)
      _ -> "external"
    end
  rescue
    _ -> "external"
  catch
    :exit, _ -> "external"
  end

  defp derive_origin(_), do: "internal"

  @spec job_origin(String.t() | nil) :: String.t()
  def job_origin(job_id), do: derive_origin(job_id)

  @spec least_trusted([term()]) :: String.t()
  def least_trusted(list) when is_list(list) do
    list
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn o -> if to_s(o) in @origins, do: to_s(o), else: "external" end)
    |> Enum.reduce("internal", &least_trusted/2)
  end

  @text_max 400
  defp clip(kind, t) when kind in @long_text_kinds and is_binary(t) do
    if String.length(t) > @long_text_max,
      do: String.slice(t, 0, @long_text_max) <> " [… cut at #{@long_text_max} chars]",
      else: t
  end

  defp clip(_kind, t), do: clip(t)
  defp clip(nil), do: nil

  defp clip(t) when is_binary(t) do
    if String.length(t) > @text_max,
      do: String.slice(t, 0, @text_max) <> " [… cut at #{@text_max} chars]",
      else: t
  end

  defp clip(t), do: clip(to_string(t))

  def text_max, do: @text_max

  def text_max(kind) when kind in @long_text_kinds, do: @long_text_max
  def text_max(_kind), do: @text_max

  defp id_for(kind, key, now) do
    short =
      :erlang.phash2(
        {kind, key, DateTime.to_unix(now, :millisecond), System.unique_integer()},
        16_777_216
      )

    ("trace-" <> String.replace(kind, ":", "-") <> "-" <> Integer.to_string(short, 16))
    |> String.downcase()
  end

  @spec probe?(map(), String.t() | nil) :: boolean()
  def probe?(attrs, job_id) do
    alias Crane.Context.Provenance

    attrs[:probe] == true or
      not Provenance.counts?(Provenance.text_scope(attrs[:text]), :demand) or
      not Provenance.counts?(Provenance.conversation_scope(attrs[:conversation_id]), :demand) or
      (is_binary(job_id) and safe_probe_job?(job_id))
  end

  defp safe_probe_job?(job_id) do
    not Crane.Context.Provenance.counts_job?(job_id, :demand)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp lineage_root_of(job_id) do
    case Crane.WorkRegistry.lineage_of(job_id) do
      [_ | _] = lineage -> List.last(lineage)
      _ -> job_id
    end
  rescue
    _ -> job_id
  catch
    :exit, _ -> job_id
  end

  defp conversation_of(job_id) do
    Crane.Context.Provenance.conversation_id(job_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @max_plane_hops 8
  @doc false
  def job_plane(job_id) when is_binary(job_id), do: job_plane(job_id, 0)
  def job_plane(_), do: nil

  defp job_plane(job_id, hops) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{plane_id: plane} when is_binary(plane) and plane != "" ->
        plane

      %{parent_job: parent} when is_binary(parent) and hops < @max_plane_hops ->
        job_plane(parent, hops + 1)

      %{fork_of: origin} when is_binary(origin) and hops < @max_plane_hops ->
        job_plane(origin, hops + 1)

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec stimulus(t(), DateTime.t()) :: float()
  def stimulus(trace, now \\ DateTime.utc_now()) do
    p = params()
    p.delta * (1 + trace.recurrences + length(trace.waiting_on)) + age_term(trace, now, p)
  end

  @spec age_term(t(), DateTime.t(), map()) :: float()
  def age_term(trace, now \\ DateTime.utc_now(), p \\ params()) do
    hours = open_hours(trace, now)
    min(p.age_cap * p.delta, p.delta * (hours / p.age_hours)) * 1.0
  end

  def open_hours(%{opened_at: at}, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> max(0, DateTime.diff(now, dt, :second)) / 3600
      _ -> 0.0
    end
  end

  def open_hours(_, _), do: 0.0

  @spec theta_seed(atom()) :: float()
  def theta_seed(tier) when tier in @tiers, do: params().delta * @tier_multiple[tier] * 1.0

  def fires?(s, theta) when is_number(s) and is_number(theta), do: s > theta

  @spec ineligible_reason(map() | nil, t()) :: atom() | nil
  def ineligible_reason(nil, _trace), do: :unknown

  def ineligible_reason(soul, trace) do
    id = field(soul, :id)
    status = to_string(field(soul, :status) || "active")
    agency = field(soul, :agency_level) || 0

    cond do
      trace.probe -> :probe
      id in @never_candidates -> :channel
      status not in ~w(active idle) -> :not_acting
      not is_integer(agency) or agency < 1 -> :not_agentic
      id in trace.detected_by -> :detector
      Enum.any?(trace.attempted, &(attempted_actor(&1) == id)) -> :attempted
      true -> nil
    end
  end

  defp attempted_actor(%{actor: a}), do: a
  defp attempted_actor(%{"actor" => a}), do: a
  defp attempted_actor(_), do: nil

  @spec interests(map() | nil) :: [String.t()]
  def interests(nil), do: []

  def interests(soul) do
    (field(soul, :interested_in) || [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @spec interested?([String.t()], String.t()) :: boolean()
  def interested?(interests, kind) when is_list(interests) and is_binary(kind) do
    Enum.any?(interests, fn
      "*" -> true
      ^kind -> true
      "gap" -> String.starts_with?(kind, "gap:")
      _ -> false
    end)
  end

  def field(soul, key) when is_map(soul) and is_atom(key),
    do: Map.get(soul, key) || Map.get(soul, Atom.to_string(key))

  def field(_, _), do: nil

  def statuses, do: @statuses

  @spec open(String.t(), map()) :: {:ok, t(), :opened | :recurred} | {:error, term()} | :off
  def open(kind, attrs) when is_binary(kind) and is_map(attrs) do
    if active?(), do: Crane.Trace.Router.open(Map.put(attrs, :kind, kind)), else: :off
  rescue
    e ->
      Crane.FailSoft.record("trace.open", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.open", {:exit, reason})
      {:error, :failed}
  end

  @spec close_by(String.t(), String.t(), map()) :: :ok | {:error, :not_found} | :off
  def close_by(kind, key, resolution \\ %{}) when is_binary(kind) and is_binary(key) do
    if active?(), do: Crane.Trace.Router.close_by(kind, key, resolution), else: :off
  rescue
    e ->
      Crane.FailSoft.record("trace.close_by", e)
      {:error, :not_found}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.close_by", {:exit, reason})
      {:error, :not_found}
  end

  @spec release(String.t(), String.t(), String.t(), map()) :: :ok | {:error, :not_found} | :off
  def release(kind, key, node, resolution \\ %{})
      when is_binary(kind) and is_binary(key) and is_binary(node) do
    if active?(), do: Crane.Trace.Router.release(kind, key, node, resolution), else: :off
  rescue
    e ->
      Crane.FailSoft.record("trace.release", e)
      {:error, :not_found}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.release", {:exit, reason})
      {:error, :not_found}
  end

  @spec claim_standing?(t(), DateTime.t()) :: boolean()
  def claim_standing?(trace, now \\ DateTime.utc_now())

  def claim_standing?(%{claimed_by: actor, claim_expires_at: exp}, now)
      when is_binary(actor) and is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> DateTime.compare(dt, now) == :gt
      _ -> false
    end
  end

  def claim_standing?(_trace, _now), do: false

  @spec claimed?(t(), DateTime.t()) :: boolean()
  def claimed?(trace, now \\ DateTime.utc_now())
  def claimed?(%{status: "claimed"} = trace, now), do: claim_standing?(trace, now)
  def claimed?(_trace, _now), do: false

  @spec get(String.t()) :: t() | nil
  def get(id) when is_binary(id) do
    if active?(), do: Crane.Trace.Router.get(id), else: nil
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec claim(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def claim(id, actor, job_id \\ nil, note \\ nil) when is_binary(id) and is_binary(actor) do
    if active?(), do: Crane.Trace.Router.claim(id, actor, job_id, note), else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.claim", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.claim", {:exit, reason})
      {:error, :failed}
  end

  @spec release_claim(String.t(), String.t(), String.t(), String.t() | nil, map()) ::
          :ok | {:error, term()}
  def release_claim(id, actor, outcome \\ "released", note \\ nil, extra \\ %{})
      when is_binary(id) and is_binary(actor) do
    if active?(),
      do: Crane.Trace.Router.release_claim(id, actor, to_string(outcome), note, extra),
      else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.release_claim", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.release_claim", {:exit, reason})
      {:error, :failed}
  end

  @spec request_close(String.t(), String.t(), String.t() | nil, String.t(), String.t() | nil) ::
          :ok | {:error, term()}
  def request_close(id, actor, job_id, resolution, evidence \\ nil)
      when is_binary(id) and is_binary(actor) do
    if active?(),
      do: Crane.Trace.Router.request_close(id, actor, job_id, resolution, evidence),
      else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.request_close", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.request_close", {:exit, reason})
      {:error, :failed}
  end

  @spec pass_on(String.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def pass_on(id, actor, to, why) when is_binary(id) and is_binary(actor) and is_binary(to) do
    if active?(), do: Crane.Trace.Router.pass_on(id, actor, to, why), else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.pass_on", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.pass_on", {:exit, reason})
      {:error, :failed}
  end

  @spec boost(String.t(), integer(), String.t() | nil, String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def boost(id, deltas, by, why) when is_binary(id) do
    if active?(), do: Crane.Trace.Router.boost(id, deltas, by, why), else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.boost", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.boost", {:exit, reason})
      {:error, :failed}
  end

  @spec hold_for(String.t(), String.t(), DateTime.t() | String.t(), String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def hold_for(id, holder, until, why) when is_binary(id) do
    if active?(), do: Crane.Trace.Router.hold_for(id, holder, until, why), else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.hold_for", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.hold_for", {:exit, reason})
      {:error, :failed}
  end

  @spec release_hold(String.t(), String.t(), String.t(), map() | keyword()) ::
          :ok | {:error, term()}
  def release_hold(id, holder, outcome, opts \\ %{}) when is_binary(id) do
    if active?(),
      do: Crane.Trace.Router.release_hold(id, holder, to_string(outcome), opts),
      else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.release_hold", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.release_hold", {:exit, reason})
      {:error, :failed}
  end

  @spec close_verified(String.t(), map(), [map()]) :: :ok | {:error, term()}
  def close_verified(id, resolution, credits \\ []) when is_binary(id) do
    if active?(),
      do: Crane.Trace.Router.close_verified(id, resolution || %{}, credits || []),
      else: {:error, :off}
  rescue
    e ->
      Crane.FailSoft.record("trace.close_verified", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.close_verified", {:exit, reason})
      {:error, :failed}
  end

  @spec attempted(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :not_found} | :off
  def attempted(kind, key, actor, outcome)
      when is_binary(kind) and is_binary(key) and is_binary(actor) do
    if active?(),
      do: Crane.Trace.Router.attempted(kind, key, actor, to_string(outcome)),
      else: :off
  rescue
    e ->
      Crane.FailSoft.record("trace.attempted", e)
      {:error, :not_found}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace.attempted", {:exit, reason})
      {:error, :not_found}
  end
end
