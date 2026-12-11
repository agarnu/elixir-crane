# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.CharacterizationTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{AddressBoard, ContextBuffer}
  alias Crane.Mandate.Gate
  alias Crane.Permissions
  alias Crane.Permissions.{Characterization, CharacterizationSweep, ChannelPolicy, Reach}

  setup do
    Characterization.clear_sightings()
    on_exit(fn -> Characterization.clear_sightings() end)
    :ok
  end

  describe "standing" do
    test "nil is the internal identity; named profiles are gated; everything else is uncharacterized" do
      assert ChannelPolicy.standing(nil) == :internal
      assert {:gated, %{ceiling: :trusted}} = ChannelPolicy.standing("engineer")
      assert {:gated, %{ceiling: :open, mandates: false}} = ChannelPolicy.standing("tasks")
      assert {:gated, %{ceiling: :open, mandates: false}} = ChannelPolicy.standing("http")

      for id <- [
            "peer-crane",
            "mentee",
            "cron",
            "crane",
            "governance",
            "",
            "engineer ",
            :engineer,
            42
          ] do
        assert ChannelPolicy.standing(id) == :uncharacterized,
               "#{inspect(id)} should be uncharacterized"
      end
    end

    test "the internal set is small and explicit" do
      assert ChannelPolicy.internal_channels() == [nil]
      assert ChannelPolicy.default_internal() == [nil]
    end

    test "an uncharacterized identity resolves to the zero-trust profile, whose ceiling admits no tier" do
      profile = ChannelPolicy.profile("peer-crane")
      assert ChannelPolicy.zero_trust?(profile)
      assert profile.ceiling == :none
      refute profile.mandates
      assert profile.grants == %{}

      for tier <- Reach.tiers() do
        refute Reach.within?(tier, :none), "#{tier} is within the :none ceiling"
      end

      assert Reach.within?(:open, :open)
      refute ChannelPolicy.zero_trust?(ChannelPolicy.profile("engineer"))
      assert is_nil(ChannelPolicy.profile(nil))
    end

    test "board provenance labels and audit stream names are NOT caller identities" do
      for label <- ~w(cron crane governance) do
        assert label in ChannelPolicy.vocabulary().board_provenance
        assert ChannelPolicy.uncharacterized?(label)
        assert Permissions.channel_denied?(label, "echo")
      end
    end
  end

  describe "zero trust everywhere the policy is read" do
    test "no tool is statically permitted, not even a :pure one" do
      assert Permissions.channel_denied?("peer-crane", "echo")
      assert Permissions.channel_denied?("peer-crane", "calculate")
      assert Permissions.channel_denied?("peer-crane", "shell_exec")
      assert Permissions.allowed_tools("peer-crane") == {:ok, []}

      assert {:deny, :uncharacterized_channel} =
               Permissions.static_decision(ChannelPolicy.profile("peer-crane"), "echo")

      refute Permissions.channel_denied?("telegram", "echo")
      refute Permissions.channel_denied?(nil, "shell_exec")
      assert Permissions.allowed_tools(nil) == :ungated
      assert {:ok, [_ | _]} = Permissions.allowed_tools("telegram")
    end

    test "the gate denies with its own reason and records a sighting; internal and gated controls pass" do
      job = "char-test-#{System.unique_integer([:positive])}"

      ContextBuffer.register_job(job, %{
        goal: "t",
        actor_id: "char-test-actor",
        channel: "peer-crane"
      })

      ctx = %{job_id: job, channel: "peer-crane", principal: "char-test-actor"}

      assert {:deny, :uncharacterized_channel, msg} =
               Gate.decide("echo", %{"message" => "hi"}, ctx)

      assert msg =~ "not a characterized caller identity"
      assert msg =~ "zero trust"

      assert [%{channel: "peer-crane", count: 1, sites: ["gate"], tools: ["echo"]}] =
               Characterization.sightings()

      assert :allow =
               Gate.decide("echo", %{"message" => "hi"}, %{ctx | channel: nil}, record: false)

      assert :allow =
               Gate.decide("echo", %{"message" => "hi"}, %{ctx | channel: "telegram"},
                 record: false
               )
    end

    test "discovery reports an uncharacterized channel's tools as :denied, never :mandate" do
      entry = %{kind: :tool, name: "echo"}
      assert Crane.Discovery.availability(entry, "peer-crane") == :denied
      assert Crane.Discovery.availability(entry, "telegram") == :available

      assert Crane.Discovery.availability(%{kind: :tool, name: "shell_exec"}, "engineer") ==
               :mandate
    end

    test "LlmReact refuses an uncharacterized job at step 1, before any model call" do
      job = "char-test-job-#{System.unique_integer([:positive])}"

      assert {:done, %{refused: :uncharacterized_channel, steps: 0, result: result}} =
               Crane.Jobs.LlmReact.handle_step(job, %{
                 "goal" => "say hello",
                 "channel" => "peer-crane",
                 "actor_id" => "char-test-actor",
                 "max_steps" => 3,
                 step: 1
               })

      assert result =~ "zero trust"

      assert [%{channel: "peer-crane", sites: ["llm_react"], principals: ["char-test-actor"]}] =
               Characterization.sightings()

      refute Map.get(ContextBuffer.get_job_meta(job) || %{}, :goal)
    end
  end

  describe "the static audit (the regex half)" do
    test "every channel literal in lib/ is characterized in some namespace" do
      files = Path.wildcard(Path.join([File.cwd!(), "lib", "**", "*.ex"]))
      assert files != [], "no source files found — the audit has nothing to scan"

      findings = Characterization.uncharacterized_in_files(files)

      assert findings == [],
             "channel literals with no characterization (add each to " <>
               "Crane.Permissions.ChannelPolicy — a profile, the internal set, board " <>
               "provenance or an audit stream — or rename it):\n" <>
               Enum.map_join(findings, "\n", fn {p, lit, n} ->
                 "  #{Path.relative_to_cwd(p)}:#{n} #{inspect(lit)}"
               end)
    end

    test "positive control: the scanner finds every spelling, and flags an unknown literal" do
      snippet = """
      payload = %{"channel" => "engineer"}
      opts = [channel: "telegram"]
      @channel "mcp"
      Audit.log("tasks", "x", %{})
      other = %{"channel" => "nobody-characterized-this"}
      """

      assert Characterization.scan(snippet) |> Enum.map(&elem(&1, 0)) ==
               ~w(engineer telegram mcp tasks nobody-characterized-this)

      assert [{"nobody-characterized-this", 5}] = Characterization.uncharacterized_in(snippet)
      assert Characterization.uncharacterized_in(~s("channel" => "cron")) == []
    end

    test "the vocabulary covers every gated channel and nothing is characterized by accident" do
      vocab = ChannelPolicy.vocabulary()
      assert Enum.sort(ChannelPolicy.gated_channels()) -- vocab.job_channels == []
      refute ChannelPolicy.characterized_literal?("peer-crane")
      assert ChannelPolicy.characterized_literal?("cron")
      assert ChannelPolicy.characterized_literal?("http")
    end
  end

  describe "the runtime audit (the sweep)" do
    test "sightings accumulate per identity" do
      Characterization.sighting("peer-crane", %{site: :gate, tool: "echo"})
      Characterization.sighting("peer-crane", %{site: :llm_react, principal: "p1"})
      Characterization.sighting("mentee", %{site: :gate, tool: "shell_exec"})

      by = Map.new(Characterization.sightings(), &{&1.channel, &1})
      assert by["peer-crane"].count == 2
      assert Enum.sort(by["peer-crane"].sites) == ["gate", "llm_react"]
      assert by["mentee"].tools == ["shell_exec"]
      assert Characterization.audit().uncharacterized_channels |> length() == 2
    end

    test "the sweep raises ONE board item per identity, addressed to a human, and never duplicates it" do
      id = "char-sweep-#{System.unique_integer([:positive])}"
      Characterization.sighting(id, %{site: :gate, tool: "file_read", principal: "someone"})

      assert {:ok, [^id]} = CharacterizationSweep.run_now()

      item =
        AddressBoard.all_pending()
        |> Enum.find(&(&1["source_id"] == Characterization.source_id(id)))

      assert item, "no board item raised for #{id}"
      assert item["role"] == "user"
      assert item["channel"] == "cron"
      assert item["title"] =~ id
      assert item["context"] =~ "zero trust"
      assert item["context"] =~ "file_read"
      assert item["next_step"] =~ "ChannelPolicy"
      assert "zero-trust" in item["tags"]
      Characterization.sighting(id, %{site: :gate, tool: "echo"})
      assert {:ok, []} = CharacterizationSweep.run_now()

      assert Enum.count(
               AddressBoard.all_pending(),
               &(&1["source_id"] == Characterization.source_id(id))
             ) == 1

      assert %DateTime{} = CharacterizationSweep.last_run_at()

      AddressBoard.archive(item["id"])
    end

    test "positive control: with no sightings the sweep raises nothing" do
      assert {:ok, []} = CharacterizationSweep.run_now()
    end

    test "the board item never adjusts anything: it asks" do
      attrs =
        CharacterizationSweep.build_item_attrs(%{
          channel: "peer-crane",
          count: 3,
          first_seen: "a",
          last_seen: "b",
          sites: ["gate"],
          tools: ["echo"],
          principals: []
        })

      assert attrs["role"] == "user"
      assert attrs["status"] == "pending"
      assert attrs["source_id"] == "characterization:channel:peer-crane"
      assert attrs["next_step"] =~ "Nothing changes until you do"
    end
  end
end
