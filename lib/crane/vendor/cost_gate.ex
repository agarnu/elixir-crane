# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.CostGate do
  @moduledoc """
  This module computes monetary cost figures in micro USD for model calls. Before a call, it
  estimates cost from message text, image parts, and the output token limit, using a
  four-characters-per-token heuristic. After a call, it settles the charge from reported
  usage: either an exact cost amount, or token counts priced by input, output, and cache read
  and write rates, with cache rates defaulting from the input rate when unset. Untrusted usage
  falls back to the estimate or a floor, and a long-context rate tier applies when the prompt
  exceeds a threshold. It also decides what a failed call costs based on whether it reached
  egress and its billing status.
  - estimate/3 returns the pre-call cost estimate.
  - settle_amount/4 returns the final charge from reported usage.
  - failure_settlement/3 returns the charge for a failed call.
  - tier_for/2 selects the long-context rate when prompt tokens exceed its threshold.
  """

  alias Crane.Vendor.{PriceBook, Usage}

  @type rate :: PriceBook.normalized_rate()
  @chars_per_token 4
  @default_estimate_output_tokens 512
  @image_tokens 1_600

  @spec estimate([map()], keyword(), %{rate: rate(), book_version: String.t()}) ::
          {:ok, non_neg_integer()} | {:error, {:invalid_messages, term()}}
  def estimate(messages, opts, %{rate: rate}) when is_list(messages) do
    est_input =
      messages
      |> Enum.map(&(estimate_tokens(message_text(&1)) + image_tokens(&1)))
      |> Enum.sum()

    est_output = Keyword.get(opts, :max_tokens, @default_estimate_output_tokens)
    rate = tier_for(rate, est_input)

    est =
      max(
        round(
          est_input * rate.input_micro_usd_per_tok + est_output * rate.output_micro_usd_per_tok
        ),
        0
      )

    {:ok, est}
  end

  def estimate(messages, _opts, _price), do: {:error, {:invalid_messages, messages}}

  @spec settle_amount(Usage.t(), rate(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  def settle_amount(usage, rate, est_micro_usd, floor \\ 0)

  def settle_amount(
        %Usage{source: :vendor_cost, vendor_cost: {amount, currency}},
        _rate,
        _est,
        _floor
      ) do
    PriceBook.cost_to_micro_usd(amount, currency)
  end

  def settle_amount(
        %Usage{source: :vendor_tokens, input_tokens: in_t, output_tokens: out_t} = usage,
        rate,
        _est,
        _floor
      )
      when is_integer(in_t) and is_integer(out_t) do
    written = usage.cache_write_tokens || 0
    read = usage.cache_read_tokens || 0
    rate = tier_for(rate, in_t + written + read)

    [
      {in_t, per_tok(rate, :input)},
      {out_t, per_tok(rate, :output)},
      {written, per_tok(rate, :cache_write)},
      {read, per_tok(rate, :cache_read)}
    ]
    |> Enum.reduce(Decimal.new(0), fn {n, r}, acc -> Decimal.add(acc, Decimal.mult(n, r)) end)
    |> Decimal.round(0)
    |> Decimal.to_integer()
    |> max(0)
  end

  def settle_amount(%Usage{source: :untrusted}, _rate, est_micro_usd, floor) do
    max(max(est_micro_usd, floor), 0)
  end

  @spec failure_settlement(non_neg_integer(), :charged | :not_charged, pre_egress? :: boolean()) ::
          non_neg_integer()
  def failure_settlement(_est_micro_usd, _failure_billing, true = _pre_egress?), do: 0
  def failure_settlement(_est_micro_usd, :not_charged, false), do: 0
  def failure_settlement(est_micro_usd, :charged, false), do: max(est_micro_usd, 0)
  @doc false
  def tier_for(%{long_context: %{above_input_tokens: n} = long}, prompt_tokens)
      when is_integer(prompt_tokens) and prompt_tokens > n,
      do: long

  def tier_for(rate, _prompt_tokens), do: rate

  defp per_tok(rate, class) do
    exact = Map.get(rate, :exact, %{})

    case {class, Map.get(exact, class), integer_field(rate, class)} do
      {_, %Decimal{} = d, _} -> d
      {_, _, n} when is_integer(n) -> Decimal.new(n)
      {:cache_write, _, nil} -> Decimal.mult(per_tok(rate, :input), 2)
      {:cache_read, _, nil} -> per_tok(rate, :input)
    end
  end

  defp integer_field(rate, :input), do: Map.get(rate, :input_micro_usd_per_tok)
  defp integer_field(rate, :output), do: Map.get(rate, :output_micro_usd_per_tok)
  defp integer_field(rate, :cache_write), do: Map.get(rate, :cache_write_micro_usd_per_tok)
  defp integer_field(rate, :cache_read), do: Map.get(rate, :cache_read_micro_usd_per_tok)
  defp message_text(%{"content" => content}), do: content_text(content)
  defp message_text(%{content: content}), do: content_text(content)
  defp message_text(_), do: ""

  defp content_text(text) when is_binary(text), do: text

  defp content_text(parts) when is_list(parts) do
    parts |> Enum.map(&part_text/1) |> Enum.join(" ")
  end

  defp content_text(_), do: ""
  defp part_text(%{"text" => text}) when is_binary(text), do: text
  defp part_text(%{text: text}) when is_binary(text), do: text
  defp part_text(_), do: ""
  defp image_tokens(%{"content" => content}), do: count_images(content) * @image_tokens
  defp image_tokens(%{content: content}), do: count_images(content) * @image_tokens
  defp image_tokens(_), do: 0

  defp count_images(parts) when is_list(parts), do: Enum.count(parts, &image_part?/1)
  defp count_images(_), do: 0

  defp image_part?(%{"type" => "image_url"}), do: true
  defp image_part?(%{type: "image_url"}), do: true
  defp image_part?(%{"image_url" => _}), do: true
  defp image_part?(%{image_url: _}), do: true
  defp image_part?(_), do: false

  defp estimate_tokens(""), do: 0

  defp estimate_tokens(text) when is_binary(text),
    do: max(1, div(byte_size(text), @chars_per_token))
end
