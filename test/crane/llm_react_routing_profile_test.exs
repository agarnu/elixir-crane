# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.LlmReactRoutingProfileTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Jobs.LlmReact

  describe "routing_profile normalization" do
    test "string key is picked up and resolved to the profile atom" do
      payload =
        LlmReact.normalize_payload(%{
          "goal" => "investigate the topic",
          "routing_profile" => "stronger"
        })

      assert payload.routing_profile == :stronger
    end

    test "atom key is picked up too (the across-steps carry path)" do
      payload = LlmReact.normalize_payload(%{goal: "g", routing_profile: :stronger})
      assert payload.routing_profile == :stronger
    end

    test "survives a normalize → carry-forward → normalize round trip" do
      first = LlmReact.normalize_payload(%{"goal" => "g", "routing_profile" => "stronger"})
      second = LlmReact.normalize_payload(%{first | step: 2})
      assert second.routing_profile == :stronger
    end

    test "nil for every job that does not ask (the overwhelming majority)" do
      payload = LlmReact.normalize_payload(%{"goal" => "hello", "channel" => "telegram"})
      assert payload.routing_profile == nil
    end

    test "an unrecognised hint normalizes to nil rather than halting the job" do
      payload =
        LlmReact.normalize_payload(%{"goal" => "g", "routing_profile" => "no_such_profile"})

      assert payload.routing_profile == nil
    end

    test "a hostile payload cannot inject a preference atom through the hint" do
      for hostile <- ["prefer_remote", "remote_only", :prefer_remote, 42, %{}] do
        payload = LlmReact.normalize_payload(%{"goal" => "g", "routing_profile" => hostile})
        assert payload.routing_profile == nil
      end
    end
  end
end
