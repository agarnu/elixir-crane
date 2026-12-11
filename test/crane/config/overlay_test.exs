# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Config.OverlayTest do
  use ExUnit.Case, async: false

  alias Crane.Config.Overlay
  alias Crane.Tools.VendorModel
  alias Crane.Vendor.{HealthGate, ModelRegistry, ModelTiers, PriceBook, Profiles}
  alias Crane.{Routing, VendorBudget}

  @env_keys [
    Profiles,
    PriceBook,
    ModelRegistry,
    ModelTiers,
    Overlay,
    :routing_remote_profile,
    :routing_mode,
    :vendor_structured_output_profiles,
    :vision_chain,
    :auditor_seats,
    :auditor_committee_size,
    :orchestrator_watch_model,
    :teaching_draw_models,
    :cost_ledger,
    :cost_ledger_burn_rate_line_micro_usd,
    :vendor_model_http_fn,
    :vendor_model_api_url,
    :vendor_model_api_key,
    :vendor_model_name
  ]

  @root "http://gateway.test:8787/p"
  @messages [%{role: "system", content: "be brief"}, %{role: "user", content: "say ok"}]

  setup do
    saved = Map.new(@env_keys, &{&1, Application.fetch_env(:crane, &1)})
    saved_json = System.get_env("CRANE_CONFIG_JSON")
    saved_token = System.get_env("CRANE_GATEWAY_TOKEN")
    System.delete_env("CRANE_GATEWAY_TOKEN")
    dir = Path.join(System.tmp_dir!(), "overlay-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    VendorBudget.disarm()
    HealthGate.reset()
    Routing.reset()

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:crane, k, v)
        {k, :error} -> Application.delete_env(:crane, k)
      end)

      if saved_json,
        do: System.put_env("CRANE_CONFIG_JSON", saved_json),
        else: System.delete_env("CRANE_CONFIG_JSON")

      if saved_token,
        do: System.put_env("CRANE_GATEWAY_TOKEN", saved_token),
        else: System.delete_env("CRANE_GATEWAY_TOKEN")

      :logger.remove_primary_filter(:crane_gateway_token_redaction)
      File.rm_rf!(dir)
      VendorBudget.disarm()
      PriceBook.reset()
      HealthGate.reset()
      Routing.reset()
    end)

    {:ok, dir: dir}
  end

  defp config(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "providers" => [
          %{
            "id" => "alpha",
            "wire" => "openai",
            "base_url" => "#{@root}/alpha",
            "api_key" => "held-by-gateway",
            "max_tokens_param" => "max_completion_tokens",
            "models" => [
              model("m-work", %{"json_mode" => true}),
              model("m-spare", %{"input_per_mtok" => "1.5", "currency" => "EUR"})
            ]
          },
          %{
            "id" => "beta",
            "wire" => "anthropic",
            "base_url" => "#{@root}/beta/",
            "api_key" => "held-by-gateway",
            "models" => [
              model("b-strong", %{"vision" => true, "input_per_mtok" => "3"}),
              model("b-esc", %{"input_per_mtok" => "5", "output_per_mtok" => "25"})
            ]
          }
        ],
        "roles" => %{
          "workhorse" => [pm("alpha", "m-work")],
          "stronger" => [pm("beta", "b-strong")],
          "escalation" => [pm("beta", "b-esc")],
          "small" => [pm("alpha", "m-work")],
          "vision" => [pm("beta", "b-strong")],
          "audit" => [pm("alpha", "m-work"), pm("beta", "b-strong")]
        },
        "budget" => %{"mode" => "enforce", "monthly_usd" => "20", "hourly_burn_usd" => "2"},
        "identity" => %{"name" => "crane", "concierge_name" => "Concierge"}
      },
      overrides
    )
  end

  defp model(id, extra) do
    Map.merge(
      %{"id" => id, "input_per_mtok" => "0", "output_per_mtok" => "0", "currency" => "USD"},
      extra
    )
  end

  defp pm(provider, model), do: %{"provider" => provider, "model" => model}

  defp write!(dir, data) do
    path = Path.join(dir, "config-#{System.unique_integer([:positive])}.json")
    File.write!(path, if(is_binary(data), do: data, else: Jason.encode!(data)))
    path
  end

  defp apply!(dir, data \\ nil), do: Overlay.apply_file!(write!(dir, data || config()))

  defp script_http do
    test_pid = self()

    Application.put_env(:crane, :vendor_model_http_fn, fn url, key, payload, headers ->
      send(test_pid, {:request, url, key, payload, Map.new(headers)})

      body =
        if String.ends_with?(url, "/messages") do
          %{
            "id" => "msg_1",
            "model" => payload.model,
            "content" => [%{"type" => "text", "text" => "ok from messages"}],
            "stop_reason" => "end_turn",
            "usage" => %{"input_tokens" => 12, "output_tokens" => 3}
          }
        else
          %{
            "choices" => [
              %{"message" => %{"content" => "ok from chat"}, "finish_reason" => "stop"}
            ],
            "usage" => %{"prompt_tokens" => 12, "completion_tokens" => 3}
          }
        end

      {:ok, 200, Jason.encode!(body)}
    end)

    Application.put_env(:crane, :routing_mode, :remote_only)
    {:ok, _} = VendorBudget.arm(500, 60_000)
  end

  describe "applied from a file" do
    test "profiles carry the full URL per wire, the placeholder key and the wire quirks", %{dir: dir} do
      assert :ok = apply!(dir)

      {:ok, alpha} = Profiles.fetch(:alpha)
      assert alpha.base_url == "#{@root}/alpha/chat/completions"
      assert alpha.api_key == "held-by-gateway"
      assert alpha.wire_shape == :openai
      assert alpha.default_model == "m-work"
      assert alpha.max_tokens_param == :max_completion_tokens
      assert alpha.broker_profile == nil
      refute alpha.grant_required

      {:ok, beta} = Profiles.fetch(:beta)
      assert beta.base_url == "#{@root}/beta/messages"
      assert beta.wire_shape == :anthropic
      assert beta.default_model == "b-strong"
      assert beta.omit_params == [:temperature]
      assert beta.max_tokens_param == :max_tokens
    end

    test "every configured model is priced and an unconfigured one is not", %{dir: dir} do
      apply!(dir)

      assert {:ok, %{rate: %{input_micro_usd_per_tok: 0}}} = PriceBook.fetch({:alpha, "m-work"})
      assert {:ok, %{rate: %{output_micro_usd_per_tok: 25}}} = PriceBook.fetch({:beta, "b-esc"})
      assert {:ok, %{rate: %{input_micro_usd_per_tok: 2}}} = PriceBook.fetch({:alpha, "m-spare"})
      assert {:error, {:unpriced_model, _}} = PriceBook.fetch({:alpha, "not-configured"})
    end

    test "the tier draws return the models of their roles", %{dir: dir} do
      apply!(dir)

      assert {:ok, "m-work"} = ModelRegistry.pick(:alpha, :mid_tier_workhorse)
      assert {:ok, "b-strong"} = ModelRegistry.pick(:beta, :mid_tier_workhorse, profile: :stronger)
      assert {:ok, "b-esc"} = ModelRegistry.pick_escalated(:beta)
      assert {:ok, %{model: "m-work"}} = ModelTiers.resolve("[model_2a]", :alpha)
      assert {:ok, %{model: "b-strong"}} = ModelTiers.resolve("[model_3a]", :beta)
      assert {:ok, %{model: "b-strong"}} = ModelTiers.resolve("[model_2b]", :beta)
      assert ModelRegistry.structured_output_modes(:alpha, "m-work") == [:json_object]
      assert ModelRegistry.structured_output_modes(:alpha, "m-spare") == []
      assert "m-spare" in ModelRegistry.approved_models()
      assert :alpha in Application.get_env(:crane, :vendor_structured_output_profiles)
    end

    test "routing, roles, watch seat and teaching draw follow the roles", %{dir: dir} do
      apply!(dir)

      assert Application.get_env(:crane, :routing_remote_profile) == :alpha
      assert Overlay.role_profile(:stronger, :alpha) == :beta
      assert Overlay.role_profile(:escalation, :alpha) == :beta
      assert Overlay.role_profile(:workhorse, :alpha) == :alpha
      assert Overlay.role_profile(:stronger, :beta) == :beta
      assert Application.get_env(:crane, :orchestrator_watch_model) == {:alpha, "m-work"}
      assert Application.get_env(:crane, :teaching_draw_models) == ["b-strong", "b-esc"]
    end

    test "the vision chain is the vision role", %{dir: dir} do
      apply!(dir)

      assert {:ok, %{profile: :beta, models: ["b-strong"], chain: [{:beta, "b-strong"}]}} =
               Crane.ModelProfile.vision_models("vision-remote", prefer: false)
    end

    test "with no vision role the chain is empty", %{dir: dir} do
      roles = Map.put(config()["roles"], "vision", [])
      apply!(dir, config(%{"roles" => roles}))

      assert {:ok, %{chain: [], models: []}} =
               Crane.ModelProfile.vision_models("vision-remote", prefer: false)
    end

    test "two distinct audit models still seat three, marked degraded", %{dir: dir} do
      apply!(dir)

      assert {:ok, specs} = Crane.Auditor.Seats.assign()
      assert Enum.map(specs, &{&1.profile, &1.model}) ==
               [{:alpha, "m-work"}, {:beta, "b-strong"}, {:alpha, "m-work"}]

      assert Crane.Auditor.Seats.diversity(specs) == :degraded
    end

    test "three distinct audit models seat as distinct", %{dir: dir} do
      roles = Map.put(config()["roles"], "audit", [
          pm("alpha", "m-work"),
          pm("beta", "b-strong"),
          pm("beta", "b-esc")
        ])

      apply!(dir, config(%{"roles" => roles}))
      assert {:ok, specs} = Crane.Auditor.Seats.assign()
      assert length(specs) == 3
      assert Crane.Auditor.Seats.diversity(specs) == :distinct
    end

    test "the ledger takes its mode, envelopes and burn line from the budget", %{dir: dir} do
      apply!(dir)

      ledger = Application.get_env(:crane, :cost_ledger)
      assert ledger[:mode] == :enforce
      assert ledger[:envelopes].api == %{monthly: 20_000_000, weekly: 7_000_000, daily: 2_100_000}
      assert Application.get_env(:crane, :cost_ledger_burn_rate_line_micro_usd) == 2_000_000
    end
  end

  describe "refused configurations" do
    defp refused(dir, data, pattern) do
      before = Application.get_env(:crane, Profiles)
      assert_raise ArgumentError, pattern, fn -> Overlay.apply_file!(write!(dir, data)) end
      assert Application.get_env(:crane, Profiles) == before
    end

    defp provider(i, changes), do: Map.merge(Enum.at(config()["providers"], i), changes)

    test "a missing file", %{dir: dir} do
      assert_raise ArgumentError, ~r/cannot read/, fn ->
        Overlay.apply_file!(Path.join(dir, "absent.json"))
      end
    end

    test "not JSON", %{dir: dir}, do: refused(dir, "{not json", ~r/not valid JSON/)
    test "not an object", %{dir: dir}, do: refused(dir, "[1, 2]", ~r/not a JSON object/)

    test "an unknown version", %{dir: dir},
      do: refused(dir, config(%{"version" => 2}), ~r/unknown version 2/)

    test "no providers", %{dir: dir},
      do: refused(dir, config(%{"providers" => []}), ~r/at least one provider/)

    test "a malformed provider id", %{dir: dir} do
      providers = [provider(0, %{"id" => "Alpha-1"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/id must match/)
    end

    test "a reserved provider id", %{dir: dir} do
      providers = [provider(0, %{"id" => "gateway"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/reserved/)
    end

    test "a duplicated provider id", %{dir: dir} do
      providers = [provider(0, %{}), provider(1, %{"id" => "alpha"})]
      refused(dir, config(%{"providers" => providers}), ~r/used 2 times/)
    end

    test "an unknown wire", %{dir: dir} do
      providers = [provider(0, %{"wire" => "grpc"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/wire "grpc" is not one of/)
    end

    test "a non-http URL", %{dir: dir} do
      providers = [provider(0, %{"base_url" => "ftp://x/p"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/http\(s\) URL/)
    end

    test "a URL that already names the endpoint", %{dir: dir} do
      providers = [provider(0, %{"base_url" => "#{@root}/alpha/chat/completions"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/route root/)
    end

    test "an empty key", %{dir: dir} do
      providers = [provider(0, %{"api_key" => ""}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/api_key/)
    end

    test "an unknown max_tokens_param", %{dir: dir} do
      providers = [provider(0, %{"max_tokens_param" => "limit"}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/max_tokens_param/)
    end

    test "a negative or unparseable price", %{dir: dir} do
      for bad <- ["-1", "abc", "1e3", nil] do
        models = [model("m-work", %{"output_per_mtok" => bad})]
        providers = [provider(0, %{"models" => models}), provider(1, %{})]
        refused(dir, config(%{"providers" => providers}), ~r/output_per_mtok must be/)
      end
    end

    test "an unknown currency", %{dir: dir} do
      models = [model("m-work", %{"currency" => "GBP"})]
      providers = [provider(0, %{"models" => models}), provider(1, %{})]
      refused(dir, config(%{"providers" => providers}), ~r/currency must be USD or EUR/)
    end

    test "a role naming a model that is not configured", %{dir: dir} do
      roles = Map.put(config()["roles"], "stronger", [pm("beta", "b-missing")])
      refused(dir, config(%{"roles" => roles}), ~r/roles.stronger\[0\].*not a configured/)
    end

    test "an empty workhorse", %{dir: dir} do
      roles = Map.put(config()["roles"], "workhorse", [])
      refused(dir, config(%{"roles" => roles}), ~r/roles.workhorse is empty/)
    end

    test "a vision model not marked vision", %{dir: dir} do
      roles = Map.put(config()["roles"], "vision", [pm("alpha", "m-work")])
      refused(dir, config(%{"roles" => roles}), ~r/not marked vision: true/)
    end

    test "a single-provider role spread over two providers", %{dir: dir} do
      roles = Map.put(config()["roles"], "stronger", [pm("beta", "b-strong"), pm("alpha", "m-spare")])
      refused(dir, config(%{"roles" => roles}), ~r/roles.stronger lists models on more than one/)
    end

    test "more than 32 providers", %{dir: dir} do
      providers = for i <- 1..33, do: provider(0, %{"id" => "p#{i}"})
      refused(dir, config(%{"providers" => providers}), ~r/at most 32/)
    end

    test "a bad budget", %{dir: dir} do
      budget = %{"mode" => "spend", "monthly_usd" => "0", "hourly_burn_usd" => "2"}
      refused(dir, config(%{"budget" => budget}), ~r/budget.mode.*\n.*budget.monthly_usd/s)
    end
  end

  describe "without any provider" do
    test "no CRANE_CONFIG_JSON changes nothing and model calls say no provider is configured" do
      System.delete_env("CRANE_CONFIG_JSON")
      Enum.each([:vendor_model_api_url, :vendor_model_api_key, :vendor_model_name], &Application.delete_env(:crane, &1))
      Application.delete_env(:crane, Overlay)
      before = Application.get_env(:crane, Profiles)

      assert :ok = Overlay.apply!()
      assert Application.get_env(:crane, Profiles) == before
      assert Overlay.roles() == %{}

      Application.put_env(:crane, :routing_mode, :remote_only)
      Application.put_env(:crane, :routing_remote_profile, :default)
      Routing.reset()

      assert {:error, :no_provider_configured} = Routing.decide(:planner)
      assert {:error, :execution, msg} = VendorModel.chat_metered("no-provider", :default, @messages)
      assert msg =~ "no provider configured"
    end
  end

  describe "end to end through VendorModel" do
    test "an OpenAI-wire completion goes to the route root plus /chat/completions", %{dir: dir} do
      apply!(dir)
      script_http()

      assert {:ok, %{content: "ok from chat", model: "m-work"}} =
               VendorModel.chat_metered("e2e-openai", :alpha, @messages, %{max_tokens: 100})

      assert_received {:request, url, "held-by-gateway", payload, headers}
      assert url == "#{@root}/alpha/chat/completions"
      assert headers["authorization"] == "Bearer held-by-gateway"
      assert payload.model == "m-work"
      assert payload.max_completion_tokens == 100
      refute Map.has_key?(payload, :max_tokens)
    end

    test "an Anthropic-wire completion goes to /messages with x-api-key", %{dir: dir} do
      apply!(dir)
      script_http()

      assert {:ok, %{content: "ok from messages", model: "b-esc", tokens: 3}} =
               VendorModel.chat_metered("e2e-anthropic", :beta, @messages, %{
                 model: "b-esc",
                 max_tokens: 100
               })

      assert_received {:request, url, _key, payload, headers}
      assert url == "#{@root}/beta/messages"
      assert headers["x-api-key"] == "held-by-gateway"
      assert headers["anthropic-version"] == "2023-06-01"
      refute Map.has_key?(headers, "authorization")
      assert payload.system == "be brief"
      assert payload.max_tokens == 100
      refute Map.has_key?(payload, :temperature)
    end

    test "a stronger step on the workhorse's provider is drawn on the stronger provider", %{dir: dir} do
      apply!(dir)
      script_http()

      assert {:ok, %{model: "b-strong"}} =
               VendorModel.chat_metered("e2e-stronger", :alpha, @messages, %{
                 routing_profile: :stronger,
                 max_tokens: 100
               })

      assert_received {:request, url, _key, %{model: "b-strong"}, _headers}
      assert url == "#{@root}/beta/messages"
    end

    test "an ordinary step stays on the workhorse's provider", %{dir: dir} do
      apply!(dir)
      script_http()

      assert {:ok, %{model: "m-work"}} =
               VendorModel.chat_metered("e2e-plain", :alpha, @messages, %{max_tokens: 100})

      assert_received {:request, "http://gateway.test:8787/p/alpha/chat/completions", _, _, _}
    end

    test "an unpriced model is refused before any request", %{dir: dir} do
      apply!(dir)
      script_http()

      assert {:error, :execution, msg} =
               VendorModel.chat_metered("e2e-unpriced", :alpha, @messages, %{model: "unknown-model"})

      assert msg =~ "no PriceBook entry"
      refute_received {:request, _, _, _, _}
    end

    test "an audit seat on another provider answers through its own provider", %{dir: dir} do
      apply!(dir)
      script_http()

      seat = %{id: "B", kind: :vendor, profile: :beta, model: "b-strong", temperature: 0.2}
      ask = Crane.Auditor.Seats.ask_fn(seat, "s1", budget_check: fn -> :ok end)

      assert {:ok, "ok from messages"} = ask.(@messages)
      assert_received {:request, "http://gateway.test:8787/p/beta/messages", _, _, _}
    end

    test "image input is served by the vision role's provider", %{dir: dir} do
      apply!(dir)
      script_http()
      image = Path.join(dir, "pixel.png")
      File.write!(image, <<137, 80, 78, 71, 13, 10, 26, 10>>)

      assert {:ok, %{text: "ok from messages", model: "b-strong"}} =
               Crane.Vision.see(image, "what is this?", privilege_fn: fn _ -> :ok end)

      assert_received {:request, "http://gateway.test:8787/p/beta/messages", _, payload, _}
      assert [%{content: [%{type: "text"}, %{type: "image"}]}] = payload.messages
    end
  end

  describe "the gateway token" do
    @sentinel "sentinel-gateway-token-7f3a"

    test "replaces the file's key in the credential header of both wires", %{dir: dir} do
      System.put_env("CRANE_GATEWAY_TOKEN", @sentinel)
      apply!(dir)
      script_http()

      refute inspect(Application.get_all_env(:crane), limit: :infinity) =~ @sentinel

      assert {:ok, _} = VendorModel.chat_metered("tok-openai", :alpha, @messages, %{max_tokens: 50})
      assert_received {:request, _, @sentinel, _, %{"authorization" => "Bearer " <> @sentinel}}

      assert {:ok, _} =
               VendorModel.chat_metered("tok-anthropic", :beta, @messages, %{
                 model: "b-esc",
                 max_tokens: 50
               })

      assert_received {:request, _, _, _, %{"x-api-key" => @sentinel} = headers}
      refute Map.has_key?(headers, "authorization")
    end

    test "never appears in the logs or errors of failing calls", %{dir: dir} do
      System.put_env("CRANE_GATEWAY_TOKEN", @sentinel)
      apply!(dir)
      script_http()
      test_pid = self()

      Application.put_env(:crane, :vendor_model_http_fn, fn url, key, _payload, headers ->
        send(test_pid, {:failing, key, headers})

        if String.ends_with?(url, "/messages"),
          do: {:error, {:httpc, :econnrefused}},
          else: {:ok, 401, ~s({"error":{"message":"bad key","type":"auth"}})}
      end)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          assert {:error, _, msg1} =
                   VendorModel.chat_metered("tok-fail-1", :alpha, @messages, %{max_tokens: 50})

          assert {:error, _, msg2} =
                   VendorModel.chat_metered("tok-fail-2", :beta, @messages, %{
                     model: "b-esc",
                     max_tokens: 50
                   })

          refute msg1 =~ @sentinel
          refute msg2 =~ @sentinel
          require Logger
          Logger.warning("a line that carries #{@sentinel} by mistake")
        end)

      assert_received {:failing, @sentinel, _}
      assert log =~ "a line that carries <redacted> by mistake"
      refute log =~ @sentinel
    end
  end
end
