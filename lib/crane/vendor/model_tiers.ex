# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.ModelTiers do
  @moduledoc """
  Maps abstract model tiers to concrete model rosters for each vendor and resolves placeholder
  strings into a specific model choice. It owns the tier registry, the purposes that route to
  vendor models, dated roster history with per-model weights, and the ranking rules that order
  models within a tier, where a weight of zero retires a model. It also parses placeholder
  syntax with optional date, rank, and inline override settings, validates override keys, and
  merges call defaults that can be set through application configuration.

  - tier_ids/0 and tier_name/1 list and look up tier identifiers
  - roster/3 and ranked/3 return a vendor's weighted models for a tier, optionally as of a
    date
  - primary/3 returns the top-ranked model for a tier
  - resolve/3 turns a placeholder into a model choice, skipping withdrawn models
  - normalize_model_param/3 rewrites the model field of a params map and merges overrides
  """

  @type tier_id :: String.t()
  @type roster :: [{String.t(), non_neg_integer()}]
  @type row :: %{
          from: Date.t(),
          vendor: atom(),
          tier: tier_id(),
          roster: roster(),
          source: String.t()
        }

  @tier_names %{
    "1a" => {:small_tier, nil},
    "2a" => {:mid_tier_workhorse, nil},
    "3a" => {:mid_tier_workhorse, :stronger},
    "4a" => {:escalation, nil},
    "2b" => {:vision_analysis, nil}
  }
  @purposes %{"a" => :language, "b" => :vision_to_text}
  @reserved_purposes %{"c" => :text_encoding, "d" => :embeddings, "e" => :audio}

  @override_keys ~w(temperature max_tokens reasoning_effort timeout_ms)
  @history []

  @call_defaults %{max_tokens: 4096, temperature: 0.5, timeout_ms: 300_000}

  @spec tier_ids() :: [tier_id()]
  def tier_ids, do: @tier_names |> Map.keys() |> Enum.sort_by(&{String.last(&1), &1})

  @spec purposes() :: %{routed: map(), reserved: map()}
  def purposes, do: %{routed: @purposes, reserved: @reserved_purposes}

  @spec tier_name(tier_id()) :: {:ok, {atom(), atom() | nil}} | {:error, :unknown_tier}
  def tier_name(id) do
    case Map.fetch(@tier_names, id) do
      {:ok, pair} -> {:ok, pair}
      :error -> {:error, :unknown_tier}
    end
  end

  @spec tier_id(atom(), atom() | nil) :: tier_id() | nil
  def tier_id(:mid_tier_workhorse, :stronger), do: "3a"
  def tier_id(:mid_tier_workhorse, _profile), do: "2a"
  def tier_id(:small_tier, _), do: "1a"
  def tier_id(:escalation, _), do: "4a"
  def tier_id(:vision_analysis, _), do: "2b"
  def tier_id(_, _), do: nil

  @spec history() :: [row()]
  def history do
    extra = Application.get_env(:crane, __MODULE__, [])[:extra_history] || []
    @history ++ extra
  end

  @spec rows(atom(), tier_id()) :: [row()]
  def rows(vendor, tier), do: Enum.filter(history(), &(&1.vendor == vendor and &1.tier == tier))

  @spec roster(atom(), tier_id(), Date.t() | nil) ::
          {:ok, roster(), :dated | :current} | {:error, :no_rows}
  def roster(vendor, tier, date \\ nil) do
    case rows(vendor, tier) do
      [] ->
        {:error, :no_rows}

      rows ->
        dated =
          if date, do: rows |> Enum.filter(&(Date.compare(&1.from, date) != :gt)) |> List.last()

        case dated do
          nil -> {:ok, List.last(rows).roster, :current}
          row -> {:ok, row.roster, :dated}
        end
    end
  end

  @spec current_weights(atom(), atom(), atom() | nil) :: %{String.t() => non_neg_integer()}
  def current_weights(vendor, registry_tier, profile \\ nil) do
    with n when not is_nil(n) <- tier_id(registry_tier, profile),
         {:ok, roster, _} <- roster(vendor, n) do
      Map.new(roster)
    else
      _ -> %{}
    end
  end

  @spec ranked(atom(), tier_id(), Date.t() | nil) :: [String.t()]
  def ranked(vendor, tier, date \\ nil),
    do: drawn(vendor, tier, date) ++ retired(vendor, tier, date)

  @spec drawn(atom(), tier_id(), Date.t() | nil) :: [String.t()]
  def drawn(vendor, tier, date \\ nil) do
    case roster(vendor, tier, date) do
      {:ok, roster, _} -> ranked_models(roster)
      _ -> []
    end
  end

  @spec retired(atom(), tier_id(), Date.t() | nil) :: [String.t()]
  def retired(vendor, tier, date \\ nil) do
    case roster(vendor, tier, date) do
      {:ok, roster, _} -> for {m, 0} <- roster, do: m
      _ -> []
    end
  end

  @spec primary(atom(), tier_id(), Date.t() | nil) ::
          {:ok, String.t()} | {:error, :no_rows | :tier_empty}
  def primary(vendor, tier, date \\ nil) do
    case roster(vendor, tier, date) do
      {:error, _} = e ->
        e

      {:ok, roster, _} ->
        case ranked_models(roster) do
          [m | _] -> {:ok, m}
          [] -> {:error, :tier_empty}
        end
    end
  end

  defp ranked_models(roster) do
    roster
    |> Enum.with_index()
    |> Enum.filter(fn {{_m, w}, _i} -> w > 0 end)
    |> Enum.sort_by(fn {{_m, w}, i} -> {-w, i} end)
    |> Enum.map(fn {{m, _w}, _i} -> m end)
  end

  @spec call_defaults() :: %{
          max_tokens: pos_integer(),
          temperature: float(),
          timeout_ms: pos_integer()
        }
  def call_defaults,
    do:
      Map.merge(
        @call_defaults,
        Map.new(Application.get_env(:crane, __MODULE__, [])[:call_defaults] || %{})
      )

  @spec override_keys() :: [String.t()]
  def override_keys, do: @override_keys

  @placeholder ~r/^\s*\[model_(?<cap>\d+)(?<purpose>[a-z]?)(?:\.(?<rank>\d+))?(?:_(?<date>\d{8}))?(?:\((?<ovs>[^()\]]*)\))?\]\s*$/

  @spec placeholder?(term()) :: boolean()
  def placeholder?(s) when is_binary(s), do: Regex.match?(@placeholder, s)
  def placeholder?(_), do: false

  @spec parse(String.t()) ::
          {:ok,
           %{
             tier: tier_id(),
             capability: pos_integer(),
             purpose: atom(),
             rank: pos_integer(),
             date: Date.t() | nil,
             overrides: map()
           }}
          | {:error,
             :not_a_placeholder
             | {:missing_purpose_letter, pos_integer()}
             | {:purpose_not_vendor_routed, String.t()}
             | {:unknown_purpose, String.t()}
             | {:unsupported_override, String.t()}
             | {:malformed_override, String.t()}}
  def parse(s) when is_binary(s) do
    case Regex.named_captures(@placeholder, s) do
      nil ->
        {:error, :not_a_placeholder}

      %{"cap" => cap, "purpose" => letter, "rank" => rank, "date" => date, "ovs" => ovs} ->
        cap = String.to_integer(cap)

        with {:ok, purpose} <- parse_purpose(letter, cap),
             {:ok, overrides} <- parse_overrides(ovs) do
          {:ok,
           %{
             tier: "#{cap}#{letter}",
             capability: cap,
             purpose: purpose,
             rank: if(rank == "", do: 1, else: String.to_integer(rank)),
             date: parse_date(date),
             overrides: overrides
           }}
        end
    end
  end

  defp parse_purpose("", cap), do: {:error, {:missing_purpose_letter, cap}}

  defp parse_purpose(letter, _cap) do
    cond do
      Map.has_key?(@purposes, letter) -> {:ok, Map.fetch!(@purposes, letter)}
      Map.has_key?(@reserved_purposes, letter) -> {:error, {:purpose_not_vendor_routed, letter}}
      true -> {:error, {:unknown_purpose, letter}}
    end
  end

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil

  defp parse_date(<<y::binary-size(4), m::binary-size(2), d::binary-size(2)>>) do
    case Date.from_iso8601("#{y}-#{m}-#{d}") do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_overrides(nil), do: {:ok, %{}}
  defp parse_overrides(""), do: {:ok, %{}}

  defp parse_overrides(s) do
    s
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn pair, {:ok, acc} ->
      case String.split(pair, "=", parts: 2) do
        [k, v] ->
          k = String.trim(k)
          v = String.trim(v)

          cond do
            k not in @override_keys -> {:halt, {:error, {:unsupported_override, k}}}
            v == "" -> {:halt, {:error, {:malformed_override, pair}}}
            true -> {:cont, {:ok, Map.put(acc, k, typed(v))}}
          end

        _ ->
          {:halt, {:error, {:malformed_override, String.trim(pair)}}}
      end
    end)
  end

  defp typed(v) do
    cond do
      Regex.match?(~r/^-?\d+$/, v) -> String.to_integer(v)
      Regex.match?(~r/^-?\d+\.\d+$/, v) -> String.to_float(v)
      v in ["true", "false"] -> v == "true"
      true -> String.trim(v, "\"")
    end
  end

  @spec resolve(String.t(), atom(), keyword()) :: {:ok, map()} | {:error, term()}
  def resolve(placeholder, vendor, opts \\ []) do
    withdrawn = Keyword.get(opts, :withdrawn, [])

    with {:ok, p} <- parse(placeholder),
         {:ok, _pair} <- tier_name(p.tier),
         {:ok, roster, matched} <- roster(vendor, p.tier, p.date) do
      case ranked_models(roster) -- withdrawn do
        [] ->
          {:error, :tier_empty}

        ranked ->
          case Enum.at(ranked, p.rank - 1) do
            nil ->
              {:error, {:rank_out_of_range, p.rank}}

            model ->
              {:ok,
               %{
                 model: model,
                 vendor: vendor,
                 tier: p.tier,
                 rank: p.rank,
                 date: p.date,
                 matched: matched,
                 overrides: p.overrides
               }}
          end
      end
    end
  end

  @spec normalize_model_param(map(), atom(), keyword()) :: {:ok, map()} | {:error, term()}
  def normalize_model_param(params, vendor, opts \\ []) when is_map(params) do
    case Map.get(params, "model") do
      s when is_binary(s) ->
        if placeholder?(s) do
          with {:ok, r} <- resolve(s, vendor, opts) do
            {:ok,
             params
             |> Map.put("model", r.model)
             |> Map.put("model_placeholder", s)
             |> Map.merge(r.overrides)}
          end
        else
          {:ok, params}
        end

      _ ->
        {:ok, params}
    end
  end
end
