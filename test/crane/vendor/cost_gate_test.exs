# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.CostGateTest do
  @moduledoc false
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Crane.Vendor.{CostGate, Usage}

  @rate %{unit: :per_mtok, input_micro_usd_per_tok: 3, output_micro_usd_per_tok: 15}

  property "settlement is always non-negative, and only settles below the estimate when trusted" do
    check all(
            est <- integer(0..1_000_000),
            source <- member_of([:vendor_cost, :vendor_tokens, :untrusted]),
            in_t <- integer(0..100_000),
            out_t <- integer(0..100_000),
            cost_amount <- integer(0..1_000_000)
          ) do
      usage = build_usage(source, in_t, out_t, cost_amount)
      settlement = CostGate.settle_amount(usage, @rate, est)

      assert settlement >= 0

      if settlement < est do
        assert source in [:vendor_cost, :vendor_tokens]
      end
    end
  end

  defp build_usage(:vendor_cost, _in_t, _out_t, cost_amount) do
    %Usage{
      source: :vendor_cost,
      vendor_cost: {Decimal.new(cost_amount) |> Decimal.div(Decimal.new(1_000_000)), :USD},
      raw: %{}
    }
  end

  defp build_usage(:vendor_tokens, in_t, out_t, _cost_amount) do
    %Usage{source: :vendor_tokens, input_tokens: in_t, output_tokens: out_t, raw: %{}}
  end

  defp build_usage(:untrusted, _in_t, _out_t, _cost_amount) do
    %Usage{source: :untrusted, anomaly: :absent, raw: %{}}
  end

  describe "settle_amount/4" do
    test "tier 1 (:vendor_cost) settles at the vendor's own invoiced amount, converted to micro-USD" do
      usage = %Usage{source: :vendor_cost, vendor_cost: {Decimal.new("0.0034"), :USD}, raw: %{}}
      assert CostGate.settle_amount(usage, @rate, 10_000) == 3_400
    end

    test "tier 1 can settle BELOW the estimate (trusted ground truth wins)" do
      usage = %Usage{source: :vendor_cost, vendor_cost: {Decimal.new("0.000001"), :USD}, raw: %{}}
      assert CostGate.settle_amount(usage, @rate, 10_000) == 1
    end

    test "tier 2 (:vendor_tokens) settles at tokens x rate" do
      usage = %Usage{source: :vendor_tokens, input_tokens: 100, output_tokens: 50, raw: %{}}
      assert CostGate.settle_amount(usage, @rate, 999_999) == 1050
    end

    test "tier 2 can settle below the estimate" do
      usage = %Usage{source: :vendor_tokens, input_tokens: 1, output_tokens: 1, raw: %{}}
      assert CostGate.settle_amount(usage, @rate, 999_999) < 999_999
    end

    test "tier 3 (:untrusted) always settles at max(estimate, floor), never below the estimate" do
      usage = %Usage{source: :untrusted, anomaly: :absent, raw: %{}}
      assert CostGate.settle_amount(usage, @rate, 5_000) == 5_000
      assert CostGate.settle_amount(usage, @rate, 5_000, 8_000) == 8_000
    end
  end

  describe "estimate/3" do
    test "returns a non-negative integer estimate from message text length and max_tokens" do
      messages = [%{"content" => String.duplicate("a", 400)}]
      price = %{rate: @rate, book_version: "test"}

      assert {:ok, est} = CostGate.estimate(messages, [max_tokens: 100], price)
      assert is_integer(est)
      assert est >= 0
    end

    test "refuses non-list messages" do
      assert {:error, {:invalid_messages, "not a list"}} =
               CostGate.estimate("not a list", [], %{rate: @rate, book_version: "test"})
    end

    test "multimodal content estimates non-zero input, not zero" do
      price = %{rate: @rate, book_version: "test"}
      opts = [max_tokens: 0]

      multimodal = [
        %{
          role: "user",
          content: [
            %{type: "text", text: String.duplicate("b", 400)},
            %{type: "image_url", image_url: %{url: "data:image/png;base64,AAAA"}}
          ]
        }
      ]

      assert {:ok, est} = CostGate.estimate(multimodal, opts, price)
      assert est > 0, "multimodal input must not estimate as zero tokens"
      text_only = [%{role: "user", content: [%{type: "text", text: String.duplicate("b", 400)}]}]
      assert {:ok, text_est} = CostGate.estimate(text_only, opts, price)
      assert est > text_est
    end

    test "multimodal text parts are counted, both key styles" do
      price = %{rate: @rate, book_version: "test"}
      opts = [max_tokens: 0]

      atom_keyed = [%{content: [%{type: "text", text: String.duplicate("c", 4_000)}]}]

      string_keyed = [
        %{"content" => [%{"type" => "text", "text" => String.duplicate("c", 4_000)}]}
      ]

      assert {:ok, atom_est} = CostGate.estimate(atom_keyed, opts, price)
      assert {:ok, string_est} = CostGate.estimate(string_keyed, opts, price)
      assert atom_est == string_est
      assert atom_est > 0
    end

    test "each image in a message adds to the estimate" do
      price = %{rate: @rate, book_version: "test"}
      opts = [max_tokens: 0]
      img = %{type: "image_url", image_url: %{url: "data:image/png;base64,AAAA"}}

      assert {:ok, one} = CostGate.estimate([%{content: [img]}], opts, price)
      assert {:ok, two} = CostGate.estimate([%{content: [img, img]}], opts, price)
      assert two > one
    end

    test "image estimate does not scale with base64 payload length" do
      price = %{rate: @rate, book_version: "test"}
      opts = [max_tokens: 0]

      small = %{type: "image_url", image_url: %{url: "data:image/png;base64,AAAA"}}

      large = %{
        type: "image_url",
        image_url: %{url: "data:image/png;base64," <> String.duplicate("A", 1_000_000)}
      }

      assert {:ok, small_est} = CostGate.estimate([%{content: [small]}], opts, price)
      assert {:ok, large_est} = CostGate.estimate([%{content: [large]}], opts, price)
      assert small_est == large_est
    end
  end

  describe "failure_settlement/3" do
    test "pre-egress failures always release at zero, regardless of policy" do
      assert CostGate.failure_settlement(10_000, :charged, true) == 0
      assert CostGate.failure_settlement(10_000, :not_charged, true) == 0
    end

    test "post-egress failures settle at the full estimate when :charged (pessimistic default)" do
      assert CostGate.failure_settlement(10_000, :charged, false) == 10_000
    end

    test "post-egress failures release at zero when the profile declares :not_charged" do
      assert CostGate.failure_settlement(10_000, :not_charged, false) == 0
    end
  end
end
