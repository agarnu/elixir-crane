# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate do
  @moduledoc """
  Represents a scoped, time-limited grant that authorizes a named action for a holder,
  optionally restricted to an instance pattern. The module owns construction and validation of
  mandates, including TTL bounds and source, cycle, and lineage references. It also owns
  integrity and liveness checks, matching a mandate against an action and its parameters or
  lock keys, and conversion to and from a string-keyed payload with a SHA-256 digest over the
  canonical fields. Trusted issuing principals are read from application configuration.
  - new/1 builds a mandate from action, holder, instance pattern, source, cycle, optional TTL,
    and lineage.
  - fits?/3 and fits_lock?/4 check whether a mandate covers an action and its parameters.
  - live?/2 checks active status and expiry; intact?/1 verifies the stored digest.
  - to_payload/1 and from_payload/1 convert to and from the payload form.
  - authorities/0 returns the principals allowed to issue mandates, from the
    :mandate_authorities config key.
  """

  alias Crane.Tool.Lock

  @type source_type :: :pipeline | :authority | :orchestrator | :economic | :inherited | :probe
  @type cycle_type :: :job | :pipeline | :action | :window
  @type status :: :active | :consumed | :revoked | :expired

  @type t :: %__MODULE__{
          id: String.t(),
          digest: String.t(),
          action: String.t(),
          instance: map(),
          holder: String.t(),
          source: %{type: source_type(), ref: String.t() | nil},
          cycle: %{type: cycle_type(), ref: String.t() | nil},
          issued_at: String.t(),
          expires_at: String.t(),
          issued_by: String.t() | nil,
          note: String.t() | nil,
          status: status(),
          uses: non_neg_integer(),
          closed_at: String.t() | nil,
          closed_reason: String.t() | nil,
          origin: String.t() | nil,
          hops: non_neg_integer()
        }

  defstruct id: nil,
            digest: nil,
            action: nil,
            instance: %{},
            holder: nil,
            source: %{type: :authority, ref: nil},
            cycle: %{type: :window, ref: nil},
            issued_at: nil,
            expires_at: nil,
            issued_by: nil,
            note: nil,
            status: :active,
            uses: 0,
            closed_at: nil,
            closed_reason: nil,
            origin: nil,
            hops: 0

  @source_types [:pipeline, :authority, :orchestrator, :economic, :inherited, :probe]
  @cycle_types [:job, :pipeline, :action, :window]
  @default_ttl_seconds 24 * 3600
  @max_ttl_seconds 30 * 24 * 3600

  @spec authorities() :: [String.t()]
  def authorities do
    Application.get_env(:crane, :mandate_authorities, [
      "orchestrator:engine",
      "operator",
      "engineer"
    ])
  end

  @spec authority?(term()) :: boolean()
  def authority?(principal) when is_binary(principal), do: principal in authorities()
  def authority?(_), do: false

  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    now = Map.get(attrs, :now) || DateTime.utc_now()
    ttl = normalize_ttl(Map.get(attrs, :ttl_seconds))

    with {:ok, action} <- require_binary(attrs, :action),
         {:ok, holder} <- require_binary(attrs, :holder),
         {:ok, instance} <- normalize_instance(Map.get(attrs, :instance, %{})),
         {:ok, source} <- normalize_ref(Map.get(attrs, :source), @source_types, :source),
         {:ok, cycle} <-
           normalize_ref(Map.get(attrs, :cycle) || %{type: :window}, @cycle_types, :cycle),
         {:ok, {origin, hops}} <- normalize_lineage(attrs),
         {:ok, ttl} <- ttl do
      issued_at = DateTime.to_iso8601(now)
      expires_at = now |> DateTime.add(ttl, :second) |> DateTime.to_iso8601()

      m = %__MODULE__{
        action: action,
        instance: instance,
        holder: holder,
        source: source,
        cycle: cycle,
        issued_at: issued_at,
        expires_at: expires_at,
        issued_by: Map.get(attrs, :issued_by),
        note: Map.get(attrs, :note),
        status: :active,
        origin: origin,
        hops: hops
      }

      digest = digest(m)
      {:ok, %{m | digest: digest, id: "mnd-" <> binary_part(digest, 0, 16)}}
    end
  end

  @spec fits?(t(), String.t(), map()) :: boolean()
  def fits?(%__MODULE__{action: a, instance: pattern}, action, instance_params)
      when is_binary(action) and is_map(instance_params) do
    a == action and Lock.pattern_matches?(pattern, instance_params)
  end

  @spec fits_lock?(t(), String.t(), [String.t()], map()) :: boolean()
  def fits_lock?(%__MODULE__{action: a, instance: pattern}, action, lock_key, params)
      when is_binary(action) and is_map(params) do
    a == action and pattern_fits_lock?(pattern, lock_key, params)
  end

  def fits_lock?(_, _, _, _), do: false

  @spec pattern_fits_lock?(map(), [String.t()] | nil, map()) :: boolean()
  def pattern_fits_lock?(pattern, lock_key, params) when is_map(pattern) and is_map(params) do
    key = lock_key || []

    Lock.pattern_matches?(pattern, Map.take(params, key)) or
      (covers_key?(pattern, key) and Lock.pattern_matches?(pattern, params))
  end

  def pattern_fits_lock?(_, _, _), do: false

  defp covers_key?(pattern, lock_key) when is_map(pattern) and is_list(lock_key) do
    keys = Map.keys(pattern)
    Enum.all?(lock_key, &(&1 in keys))
  end

  defp covers_key?(_, _), do: false

  @spec live?(t(), DateTime.t()) :: boolean()
  def live?(%__MODULE__{status: :active, expires_at: exp}, %DateTime{} = now) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> DateTime.compare(dt, now) == :gt
      _ -> false
    end
  end

  def live?(%__MODULE__{}, _now), do: false

  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = m) do
    canonical =
      m
      |> to_payload()
      |> Map.drop(["id", "digest", "status", "uses", "closed_at", "closed_reason"])

    :crypto.hash(:sha256, :erlang.term_to_binary(canonical, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @spec intact?(t()) :: boolean()
  def intact?(%__MODULE__{digest: d} = m), do: is_binary(d) and digest(m) == d

  @spec to_payload(t()) :: map()
  def to_payload(%__MODULE__{} = m) do
    %{
      "id" => m.id,
      "digest" => m.digest,
      "action" => m.action,
      "instance" => encode_pattern(m.instance),
      "holder" => m.holder,
      "source" => %{"type" => to_string(m.source.type), "ref" => m.source.ref},
      "cycle" => %{"type" => to_string(m.cycle.type), "ref" => m.cycle.ref},
      "issued_at" => m.issued_at,
      "expires_at" => m.expires_at,
      "issued_by" => m.issued_by,
      "note" => m.note,
      "status" => to_string(m.status),
      "uses" => m.uses,
      "closed_at" => m.closed_at,
      "closed_reason" => m.closed_reason
    }
    |> put_lineage(m)
  end

  defp put_lineage(payload, %__MODULE__{origin: nil, hops: 0}), do: payload

  defp put_lineage(payload, %__MODULE__{origin: origin, hops: hops}),
    do: Map.merge(payload, %{"origin" => origin, "hops" => hops})

  @spec from_payload(map()) :: {:ok, t()} | {:error, term()}
  def from_payload(payload) when is_map(payload) do
    p = stringify(payload)

    with {:ok, source} <- normalize_ref(p["source"], @source_types, :source),
         {:ok, cycle} <- normalize_ref(p["cycle"], @cycle_types, :cycle),
         {:ok, instance} <- decode_pattern(p["instance"] || %{}) do
      {:ok,
       %__MODULE__{
         id: p["id"],
         digest: p["digest"],
         action: p["action"],
         instance: instance,
         holder: p["holder"],
         source: source,
         cycle: cycle,
         issued_at: p["issued_at"],
         expires_at: p["expires_at"],
         issued_by: p["issued_by"],
         note: p["note"],
         status: status_atom(p["status"]),
         uses: p["uses"] || 0,
         closed_at: p["closed_at"],
         closed_reason: p["closed_reason"],
         origin: p["origin"],
         hops: if(is_integer(p["hops"]) and p["hops"] >= 0, do: p["hops"], else: 0)
       }}
    end
  end

  @spec encode_pattern(map()) :: map()
  def encode_pattern(pattern) when is_map(pattern) do
    Map.new(pattern, fn {k, v} -> {to_string(k), encode_matcher(v)} end)
  end

  @spec decode_pattern(map()) :: {:ok, map()} | {:error, term()}
  def decode_pattern(encoded) when is_map(encoded) do
    Enum.reduce_while(encoded, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case decode_matcher(v) do
        {:ok, m} -> {:cont, {:ok, Map.put(acc, to_string(k), m)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_pattern(_), do: {:error, :bad_instance}

  defp encode_matcher(:any), do: %{"$op" => "any"}
  defp encode_matcher({:not, m}), do: %{"$op" => "not", "arg" => encode_matcher(m)}
  defp encode_matcher({:in, list}) when is_list(list), do: %{"$op" => "in", "arg" => list}

  defp encode_matcher({op, n}) when op in [:gt, :gte, :lt, :lte] and is_number(n),
    do: %{"$op" => to_string(op), "arg" => n}

  defp encode_matcher({:path_under, roots}) when is_list(roots),
    do: %{"$op" => "path_under", "arg" => roots}

  defp encode_matcher({:contains, x}), do: %{"$op" => "contains", "arg" => x}
  defp encode_matcher(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v)
  defp encode_matcher(v), do: v

  defp decode_matcher(%{"$op" => "any"}), do: {:ok, :any}

  defp decode_matcher(%{"$op" => "not", "arg" => a}) do
    with {:ok, m} <- decode_matcher(a), do: {:ok, {:not, m}}
  end

  defp decode_matcher(%{"$op" => "in", "arg" => l}) when is_list(l), do: {:ok, {:in, l}}

  defp decode_matcher(%{"$op" => "path_under", "arg" => roots}) when is_list(roots) do
    m = {:path_under, roots}

    if Crane.Tool.Lock.valid_matcher?(m),
      do: {:ok, m},
      else: {:error, {:bad_matcher, "path_under"}}
  end

  defp decode_matcher(%{"$op" => "contains", "arg" => x}) when not is_nil(x),
    do: {:ok, {:contains, x}}

  defp decode_matcher(%{"$op" => op, "arg" => n}) when op in ~w(gt gte lt lte) and is_number(n),
    do: {:ok, {String.to_existing_atom(op), n}}

  defp decode_matcher(%{"$op" => other}), do: {:error, {:unknown_matcher, other}}
  defp decode_matcher(v), do: {:ok, v}

  @spec normalize_source(term()) ::
          {:ok, %{type: source_type(), ref: String.t() | nil}} | {:error, term()}
  def normalize_source(source), do: normalize_ref(source, @source_types, :source)

  defp require_binary(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing, key}}
    end
  end

  defp normalize_instance(instance) when is_map(instance) do
    if Enum.all?(instance, fn {k, _} -> is_binary(k) or is_atom(k) end) do
      {:ok, Map.new(instance, fn {k, v} -> {to_string(k), v} end)}
    else
      {:error, :bad_instance}
    end
  end

  defp normalize_instance(_), do: {:error, :bad_instance}

  defp normalize_ref(nil, _types, field), do: {:error, {:missing, field}}

  defp normalize_ref(%{} = ref, types, field) do
    r = stringify(ref)
    type = ref_type(r["type"], types)
    refv = r["ref"]

    cond do
      is_nil(type) -> {:error, {:bad_ref_type, field, r["type"]}}
      not (is_nil(refv) or is_binary(refv)) -> {:error, {:bad_ref, field}}
      is_nil(refv) and type not in [:window, :orchestrator] -> {:error, {:missing_ref, field}}
      true -> {:ok, %{type: type, ref: refv}}
    end
  end

  defp normalize_ref({type, ref}, types, field),
    do: normalize_ref(%{type: type, ref: ref}, types, field)

  defp normalize_ref(_, _types, field), do: {:error, {:bad_ref, field}}

  defp ref_type(t, types) when is_atom(t), do: if(t in types, do: t, else: nil)
  defp ref_type(t, types) when is_binary(t), do: Enum.find(types, &(to_string(&1) == t))
  defp ref_type(_, _), do: nil

  defp normalize_lineage(attrs) do
    origin = Map.get(attrs, :origin) || Map.get(attrs, "origin")
    hops = Map.get(attrs, :hops) || Map.get(attrs, "hops") || 0

    cond do
      is_nil(origin) and hops == 0 -> {:ok, {nil, 0}}
      is_binary(origin) and is_integer(hops) and hops > 0 -> {:ok, {origin, hops}}
      true -> {:error, :bad_lineage}
    end
  end

  defp normalize_ttl(nil), do: {:ok, @default_ttl_seconds}

  defp normalize_ttl(ttl) when is_integer(ttl) and ttl > 0 and ttl <= @max_ttl_seconds,
    do: {:ok, ttl}

  defp normalize_ttl(_), do: {:error, :bad_ttl}

  defp status_atom(s) when s in ["active", "consumed", "revoked", "expired"],
    do: String.to_existing_atom(s)

  defp status_atom(s) when s in [:active, :consumed, :revoked, :expired], do: s
  defp status_atom(_), do: :revoked

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  def default_ttl_seconds, do: @default_ttl_seconds
end
