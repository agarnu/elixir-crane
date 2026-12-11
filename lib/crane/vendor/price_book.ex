# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.PriceBook do
  @moduledoc """
  Holds the per-token price table used to cost model calls, keyed by a {profile, model} pair.
  Rates come from the application config under this module's name, overlaid on built-in
  defaults, and are converted into integer micro-USD per token, using FX pins for non-USD
  currencies. It also supports cached-token rates and long-context tiers, and rejects wildcard
  model keys. The loaded book is cached in persistent_term and can be reloaded, reconfigured,
  or reset.
  - fetch/1 returns the normalized rate and book version for a key, or an unpriced-model
    error.
  - cost_to_micro_usd/2 converts an amount in a given currency to non-negative micro-USD.
  - priced_models/1 lists the concrete model ids priced for a profile.
  - configure/1 merges version, fx, and override entries into the loaded book.
  - reload/0 and reset/0 reload the book from config or clear the cached copy.
  """

  @type profile_id :: atom()
  @type key :: {profile_id(), String.t()}
  @type currency :: atom()
  @type money :: {Decimal.t(), currency()}
  @type rate ::
          %{unit: :per_mtok, input: money(), output: money()}
          | %{
              unit: :per_mtok_cached,
              input: money(),
              output: money(),
              cache_write: money(),
              cache_read: money()
            }
  @type normalized_rate :: %{
          required(:unit) => atom(),
          required(:input_micro_usd_per_tok) => non_neg_integer(),
          required(:output_micro_usd_per_tok) => non_neg_integer(),
          optional(:cache_write_micro_usd_per_tok) => non_neg_integer(),
          optional(:cache_read_micro_usd_per_tok) => non_neg_integer(),
          optional(:exact) => %{atom() => Decimal.t()},
          optional(:long_context) => map()
        }

  @book_version "v0"
  @persistent_key {__MODULE__, :book}
  @defaults %{}
  @default_fx %{EUR: Decimal.new("1.10")}

  @spec fetch(key()) ::
          {:ok, %{rate: normalized_rate(), book_version: String.t()}}
          | {:error, {:unpriced_model, key()}}
  def fetch({profile_id, model} = key) when is_atom(profile_id) and is_binary(model) do
    book = ensure_loaded()

    case Map.get(book.overrides, key) || Map.get(@defaults, key) do
      nil -> {:error, {:unpriced_model, key}}
      rate -> {:ok, %{rate: normalize_rate(rate, book.fx), book_version: book.version}}
    end
  end

  defp normalize_rate(%{long_context: %{above_input_tokens: n} = long} = rate, fx)
       when is_integer(n) and n > 0 do
    base = rate |> Map.delete(:long_context) |> normalize_rate(fx)

    tier =
      long |> Map.delete(:above_input_tokens) |> Map.put(:unit, base.unit) |> normalize_rate(fx)

    Map.put(base, :long_context, Map.put(tier, :above_input_tokens, n))
  end

  defp normalize_rate(%{unit: :per_mtok, input: {in_amt, in_cur}, output: {out_amt, out_cur}}, fx) do
    %{
      unit: :per_mtok,
      input_micro_usd_per_tok: rate_to_micro_usd_per_tok(in_amt, in_cur, fx),
      output_micro_usd_per_tok: rate_to_micro_usd_per_tok(out_amt, out_cur, fx),
      exact: %{
        input: exact_micro_usd_per_tok(in_amt, in_cur, fx),
        output: exact_micro_usd_per_tok(out_amt, out_cur, fx)
      }
    }
  end

  defp normalize_rate(
         %{
           unit: :per_mtok_cached,
           input: {in_amt, in_cur},
           output: {out_amt, out_cur},
           cache_write: {cw_amt, cw_cur},
           cache_read: {cr_amt, cr_cur}
         },
         fx
       ) do
    %{
      unit: :per_mtok_cached,
      input_micro_usd_per_tok: rate_to_micro_usd_per_tok(in_amt, in_cur, fx),
      output_micro_usd_per_tok: rate_to_micro_usd_per_tok(out_amt, out_cur, fx),
      cache_write_micro_usd_per_tok: rate_to_micro_usd_per_tok(cw_amt, cw_cur, fx),
      cache_read_micro_usd_per_tok: rate_to_micro_usd_per_tok(cr_amt, cr_cur, fx),
      exact: %{
        input: exact_micro_usd_per_tok(in_amt, in_cur, fx),
        output: exact_micro_usd_per_tok(out_amt, out_cur, fx),
        cache_write: exact_micro_usd_per_tok(cw_amt, cw_cur, fx),
        cache_read: exact_micro_usd_per_tok(cr_amt, cr_cur, fx)
      }
    }
  end

  defp exact_micro_usd_per_tok(amount, :USD, _fx), do: amount

  defp exact_micro_usd_per_tok(amount, currency, fx) do
    case Map.fetch(fx, currency) do
      {:ok, rate} ->
        Decimal.mult(amount, rate)

      :error ->
        raise ArgumentError,
              "Crane.Vendor.PriceBook: no FX pin configured for currency #{inspect(currency)}"
    end
  end

  defp rate_to_micro_usd_per_tok(amount, :USD, _fx) do
    amount |> Decimal.round(6) |> Decimal.to_float() |> round() |> floor_nonzero(amount)
  end

  defp rate_to_micro_usd_per_tok(amount, currency, fx) do
    case Map.fetch(fx, currency) do
      {:ok, rate} ->
        amount
        |> Decimal.mult(rate)
        |> Decimal.round(6)
        |> Decimal.to_float()
        |> round()
        |> floor_nonzero(amount)

      :error ->
        raise ArgumentError,
              "Crane.Vendor.PriceBook: no FX pin configured for currency #{inspect(currency)} " <>
                "(config :crane, #{inspect(__MODULE__)}, fx: %{#{inspect(currency)} => Decimal.new(\"...\")})"
    end
  end

  defp floor_nonzero(0, amount) do
    if Decimal.compare(amount, Decimal.new(0)) == :gt, do: 1, else: 0
  end

  defp floor_nonzero(n, _amount), do: n

  @spec cost_to_micro_usd(Decimal.t(), currency()) :: non_neg_integer()
  def cost_to_micro_usd(amount, :USD) do
    amount
    |> Decimal.mult(Decimal.new(1_000_000))
    |> Decimal.round(0)
    |> Decimal.to_integer()
    |> max(0)
  end

  def cost_to_micro_usd(amount, currency) do
    book = ensure_loaded()

    case Map.fetch(book.fx, currency) do
      {:ok, rate} ->
        amount
        |> Decimal.mult(rate)
        |> Decimal.mult(Decimal.new(1_000_000))
        |> Decimal.round(0)
        |> Decimal.to_integer()
        |> max(0)

      :error ->
        raise ArgumentError,
              "Crane.Vendor.PriceBook: no FX pin configured for currency #{inspect(currency)}"
    end
  end

  defp ensure_loaded do
    case :persistent_term.get(@persistent_key, nil) do
      nil -> load()
      book -> book
    end
  end

  @spec reload() :: :ok
  def reload do
    load()
    :ok
  end

  @spec priced_models(atom()) :: [String.t()]
  def priced_models(profile_id) when is_atom(profile_id) do
    ensure_loaded()
    |> Map.get(:overrides, %{})
    |> Enum.flat_map(fn
      {{^profile_id, model}, _rate} when is_binary(model) -> [model]
      _ -> []
    end)
    |> Enum.sort()
  end

  defp load do
    config = Application.get_env(:crane, __MODULE__, [])
    version = Keyword.get(config, :version, @book_version)
    fx = Keyword.get(config, :fx, @default_fx)
    overrides = config |> Keyword.get(:overrides, %{}) |> validate_overrides!()

    book = %{version: version, fx: fx, overrides: overrides}
    :persistent_term.put(@persistent_key, book)
    book
  end

  defp validate_overrides!(overrides) do
    Enum.each(overrides, fn {key, _rate} -> validate_key!(key) end)
    Map.new(overrides, fn {key, rate} -> {key, decimalize_rate(rate)} end)
  end

  defp decimalize_rate(rate) do
    Map.new(rate, fn
      {k, {amt, cur}} when is_binary(amt) -> {k, {Decimal.new(amt), cur}}
      {k, %{} = nested} -> {k, decimalize_rate(nested)}
      {k, v} -> {k, v}
    end)
  end

  defp validate_key!({profile_id, model}) when is_atom(profile_id) and is_binary(model) do
    if String.starts_with?(model, "~") do
      raise ArgumentError,
            "Crane.Vendor.PriceBook refuses floating/wildcard model keys — got #{inspect(model)} " <>
              "for profile #{inspect(profile_id)}; pin a concrete model id in the profile config instead"
    end

    :ok
  end

  defp validate_key!(key) do
    raise ArgumentError,
          "Crane.Vendor.PriceBook override key must be {profile_id :: atom, model :: String.t()}, got #{inspect(key)}"
  end

  @spec configure(map()) :: :ok
  def configure(overrides) when is_map(overrides) do
    book = ensure_loaded()

    merged =
      book
      |> Map.merge(Map.take(overrides, [:version, :fx]))
      |> Map.update(:overrides, %{}, fn existing ->
        Map.merge(existing, Map.get(overrides, :overrides, %{}) |> validate_overrides!())
      end)

    :persistent_term.put(@persistent_key, merged)
    :ok
  end

  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@persistent_key)
    :ok
  end
end
