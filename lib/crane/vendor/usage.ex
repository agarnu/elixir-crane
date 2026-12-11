# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.Usage do
  @moduledoc """
  Extracts usage figures from a provider response map: token counts and, when present, a
  vendor-reported cost. A configured cost field is preferred when it parses to a non-negative
  decimal. Otherwise the token fields are read and checked for negative values, malformed
  shape, and implausible sizes relative to a max_tokens option and a local input estimate. The
  result is a struct tagged with source :vendor_cost, :vendor_tokens, or :untrusted, along
  with any anomaly and the raw response.
  - extract/3 returns the usage struct, recording malformed or implausible token data as an
    anomaly.
  - Profile keys :cost_field, :cost_subfield, and :cost_currency select the vendor cost;
    currency defaults to USD.
  - Option :max_tokens caps output tokens, allowing 8 tokens of slack.
  - Options :local_estimate_tokens and :input_slack_pct bound input tokens; the slack defaults
    to 0.40.
  """

  alias Decimal

  @type source :: :vendor_cost | :vendor_tokens | :untrusted
  @type anomaly :: :absent | {:malformed, term()} | {:negative, term()} | {:implausible, term()}

  @type t :: %__MODULE__{
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          cache_write_tokens: non_neg_integer() | nil,
          cache_read_tokens: non_neg_integer() | nil,
          vendor_cost: {Decimal.t(), currency :: atom()} | nil,
          source: source(),
          anomaly: anomaly() | nil,
          raw: map()
        }

  @enforce_keys [:source, :raw]
  defstruct input_tokens: nil,
            output_tokens: nil,
            cache_write_tokens: nil,
            cache_read_tokens: nil,
            vendor_cost: nil,
            source: :untrusted,
            anomaly: nil,
            raw: %{}

  @default_input_slack_pct 0.40
  @output_slack_tokens 8

  @spec extract(map(), map(), keyword()) :: t()
  def extract(profile, response, opts \\ []) when is_map(profile) and is_map(response) do
    case extract_vendor_cost(profile, response) do
      {:ok, usage} ->
        usage

      :error ->
        case extract_token_usage(response, opts) do
          {:ok, usage} -> usage
          {:error, anomaly} -> %__MODULE__{source: :untrusted, anomaly: anomaly, raw: response}
        end
    end
  end

  defp extract_vendor_cost(%{cost_field: field} = profile, response) when is_binary(field) do
    case Map.get(response, field) do
      nil ->
        :error

      value ->
        value =
          case Map.get(profile, :cost_subfield) do
            nil -> value
            subfield when is_binary(subfield) and is_map(value) -> Map.get(value, subfield)
            _ -> value
          end

        case parse_decimal(value) do
          {:ok, amount} ->
            if Decimal.negative?(amount) do
              :error
            else
              currency =
                response
                |> Map.get("cost_field_currency")
                |> currency_or_default(Map.get(profile, :cost_currency, :USD))

              usage = Map.get(response, "usage", %{})

              {:ok,
               %__MODULE__{
                 source: :vendor_cost,
                 vendor_cost: {amount, currency},
                 input_tokens: token_field(usage, ["prompt_tokens", "input_tokens"]),
                 output_tokens: token_field(usage, ["completion_tokens", "output_tokens"]),
                 raw: response
               }}
            end

          :error ->
            :error
        end
    end
  end

  defp extract_vendor_cost(_profile, _response), do: :error

  defp currency_or_default(nil, default), do: default

  defp currency_or_default(currency, _default) when is_binary(currency),
    do: String.to_atom(currency)

  defp currency_or_default(currency, _default) when is_atom(currency), do: currency

  defp token_field(usage, keys) do
    Enum.find_value(keys, fn key -> Map.get(usage, key) end)
  end

  defp extract_token_usage(response, opts) do
    case Map.get(response, "usage") do
      nil ->
        {:error, :absent}

      usage when map_size(usage) == 0 ->
        {:error, :absent}

      %{"prompt_tokens" => in_t, "completion_tokens" => out_t} = usage
      when is_integer(in_t) and is_integer(out_t) ->
        plausible_tokens(in_t, out_t, usage, response, opts)

      %{"input_tokens" => in_t, "output_tokens" => out_t} = usage
      when is_integer(in_t) and is_integer(out_t) ->
        plausible_tokens(in_t, out_t, usage, response, opts)

      malformed ->
        {:error, {:malformed, malformed}}
    end
  end

  defp plausible_tokens(in_t, out_t, usage, response, opts) do
    cond do
      in_t < 0 or out_t < 0 ->
        {:error, {:negative, {in_t, out_t}}}

      not plausible_output?(out_t, opts) ->
        {:error, {:implausible, {:output_tokens, out_t}}}

      not plausible_input?(in_t, opts) ->
        {:error, {:implausible, {:input_tokens, in_t}}}

      true ->
        {:ok,
         %__MODULE__{
           source: :vendor_tokens,
           input_tokens: in_t,
           output_tokens: out_t,
           cache_write_tokens: cache_count(usage, "cache_creation_input_tokens"),
           cache_read_tokens: cache_count(usage, "cache_read_input_tokens"),
           raw: response
         }}
    end
  end

  defp cache_count(usage, key) do
    case Map.get(usage, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp plausible_output?(out_t, opts) do
    case Keyword.get(opts, :max_tokens) do
      max when is_integer(max) and max > 0 -> out_t <= max + @output_slack_tokens
      _ -> true
    end
  end

  defp plausible_input?(in_t, opts) do
    case Keyword.get(opts, :local_estimate_tokens) do
      est when is_integer(est) and est > 0 ->
        slack = Keyword.get(opts, :input_slack_pct, @default_input_slack_pct)
        abs(in_t - est) <= est * slack

      _ ->
        true
    end
  end

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp parse_decimal(value) when is_integer(value) or is_float(value) do
    {:ok, Decimal.new(to_string(value))}
  rescue
    _ -> :error
  end

  defp parse_decimal(_), do: :error
end
