# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Config.Overlay do
  @moduledoc """
  Applies the provider configuration written by the installer.

  `apply!/0` runs first thing at boot. It reads the JSON file named by the
  `CRANE_CONFIG_JSON` environment variable (schema version 1: `providers`,
  `roles`, `budget`, `identity`) and turns it into the settings the
  model-calling modules already read: one vendor profile per provider, the
  price book, the model registry and tier rosters, the remote routing
  profile, the vision chain, the audit committee's seats, the watch seat's
  model, the teaching-draw models and the cost ledger's envelopes.

  Every provider's credential is the value of the `CRANE_GATEWAY_TOKEN`
  environment variable when it is set (the token the egress gateway expects on
  its provider routes; it is read from the environment at call time, never
  stored in the application environment, and masked in log messages), else
  the file's `api_key`, normally the placeholder `held-by-gateway`. The real
  provider keys stay with the gateway.

  Without `CRANE_CONFIG_JSON` nothing is changed: the node then knows only
  the single endpoint configured through `VENDOR_MODEL_API_URL`,
  `VENDOR_MODEL_API_KEY` and `VENDOR_MODEL_NAME`, or no provider at all.

  A file that cannot be read, is not JSON, has an unknown `version` or fails
  validation stops the boot with a message listing every problem found;
  nothing from it is applied.

  Roles: `workhorse` serves ordinary steps, `stronger` critical steps,
  `escalation` granted escalations, `small` the watch seat, `vision` image
  input and `audit` the audit committee's seats. Each of `workhorse`,
  `stronger`, `escalation` and `small` must list models on one provider, but
  the four may use different providers; `vision` and `audit` entries may mix
  providers freely.
  """

  require Logger

  alias Crane.Vendor.{ModelRegistry, ModelTiers, PriceBook, Profiles}

  @env "CRANE_CONFIG_JSON"
  @token_env "CRANE_GATEWAY_TOKEN"
  @version 1
  @id_re ~r/^[a-z][a-z0-9_]{0,30}$/
  @reserved_ids ~w(gateway default)
  @max_providers 32
  @max_audit_seats 9
  @wires %{"openai" => :openai, "anthropic" => :anthropic}
  @wire_paths %{openai: "/chat/completions", anthropic: "/messages"}
  @currencies %{"USD" => :USD, "EUR" => :EUR}
  @budget_modes %{"observe" => :observe, "alert" => :alert, "enforce" => :enforce}
  @max_tokens_params %{
    "max_tokens" => :max_tokens,
    "max_completion_tokens" => :max_completion_tokens
  }
  @roles [:workhorse, :stronger, :escalation, :small, :vision, :audit]
  @single_provider_roles [:workhorse, :stronger, :escalation, :small]
  @decimal_re ~r/^\d{1,12}(\.\d{1,12})?$/
  @tier_from ~D[2000-01-01]

  @doc "Reads and applies the file named by `CRANE_CONFIG_JSON`; does nothing when it is unset."
  @spec apply!() :: :ok
  def apply! do
    case System.get_env(@env) do
      nil -> :ok
      "" -> :ok
      path -> apply_file!(path)
    end
  end

  @doc "Reads, validates and applies one configuration file; raises with every problem found."
  @spec apply_file!(Path.t()) :: :ok
  def apply_file!(path) do
    case load(path) do
      {:ok, config} ->
        install(config)

        Logger.info(
          "[config] provider configuration applied from #{path}: " <>
            "#{length(config.providers)} provider(s), workhorse on #{inspect(workhorse_provider(config.roles))}"
        )

        :ok

      {:error, problems} ->
        message =
          "provider configuration #{path} refused, the node does not start with it:\n" <>
            Enum.map_join(problems, "\n", &("  - " <> &1))

        Logger.error("[config] " <> message)
        raise ArgumentError, message
    end
  end

  @doc "Reads and validates a configuration file without applying it."
  @spec load(Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def load(path) do
    with {:ok, body} <- read(path),
         {:ok, raw} <- decode(body) do
      validate(raw)
    end
  end

  @doc "Validates a decoded configuration; on success returns it with provider ids as atoms."
  @spec validate(term()) :: {:ok, map()} | {:error, [String.t()]}
  def validate(%{"version" => @version} = raw) do
    {providers, provider_errors} = providers(Map.get(raw, "providers"))
    {roles, role_errors} = roles(Map.get(raw, "roles"), providers)
    {budget, budget_errors} = budget(Map.get(raw, "budget"))

    case provider_errors ++ role_errors ++ budget_errors do
      [] ->
        ids = Map.new(providers, &{&1.id, String.to_atom(&1.id)})

        {:ok,
         %{
           providers: Enum.map(providers, &%{&1 | id: Map.fetch!(ids, &1.id)}),
           roles:
             Map.new(roles, fn {role, entries} ->
               {role, Enum.map(entries, fn {p, m} -> {Map.fetch!(ids, p), m} end)}
             end),
           budget: budget
         }}

      problems ->
        {:error, problems}
    end
  end

  def validate(%{"version" => other}),
    do: {:error, ["unknown version #{inspect(other)}; this node reads version #{@version}"]}

  def validate(%{}), do: {:error, ["\"version\" is missing"]}
  def validate(_), do: {:error, ["the configuration is not a JSON object"]}

  @doc "The roles applied at boot, as `role => [{provider, model}]`, or an empty map."
  @spec roles() :: %{atom() => [{atom(), String.t()}]}
  def roles do
    Application.get_env(:crane, __MODULE__, []) |> Keyword.get(:roles, %{})
  end

  @doc """
  The provider that serves `role` for calls addressed to `profile_id`.

  Returns the role's provider when `profile_id` is the workhorse's provider,
  otherwise `profile_id` unchanged (a call addressed to another provider is
  never redirected).
  """
  @spec role_profile(atom(), atom()) :: atom()
  def role_profile(role, profile_id) when is_atom(role) and is_atom(profile_id) do
    roles = roles()

    with [{^profile_id, _} | _] <- Map.get(roles, :workhorse, []),
         [{provider, _} | _] <- Map.get(roles, role, []) do
      provider
    else
      _ -> profile_id
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, ["cannot read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _} -> {:error, ["the configuration is not a JSON object"]}
      {:error, error} -> {:error, ["not valid JSON: #{Exception.message(error)}"]}
    end
  end

  defp providers(list) when is_list(list) and length(list) > @max_providers,
    do: {[], ["#{length(list)} providers configured; at most #{@max_providers} are accepted"]}

  defp providers([_ | _] = list) do
    {providers, errors} =
      list
      |> Enum.with_index()
      |> Enum.map(fn {p, i} -> provider(p, "providers[#{i}]") end)
      |> Enum.unzip()

    providers = Enum.reject(providers, &is_nil/1)

    duplicates =
      for {id, n} <- Enum.frequencies_by(providers, & &1.id), n > 1,
          do: "provider id #{inspect(id)} is used #{n} times"

    {providers, List.flatten(errors) ++ duplicates}
  end

  defp providers([]), do: {[], ["\"providers\" is empty; at least one provider is required"]}
  defp providers(nil), do: {[], ["\"providers\" is missing"]}
  defp providers(_), do: {[], ["\"providers\" is not a list"]}

  defp provider(%{} = p, at) do
    id = Map.get(p, "id")
    at = if is_binary(id), do: "provider #{inspect(id)}", else: at
    wire = Map.get(@wires, Map.get(p, "wire"))
    base_url = Map.get(p, "base_url")
    api_key = Map.get(p, "api_key")
    max_tokens_param = Map.get(p, "max_tokens_param", "max_tokens")
    {models, model_errors} = models(Map.get(p, "models"), at)

    errors =
      [
        id_error(id, at),
        if(is_nil(wire),
          do: "#{at}: wire #{inspect(Map.get(p, "wire"))} is not one of openai, anthropic"
        ),
        url_error(base_url, at),
        if(not (is_binary(api_key) and api_key != ""),
          do: "#{at}: api_key must be a non-empty string"
        ),
        if(not Map.has_key?(@max_tokens_params, max_tokens_param),
          do:
            "#{at}: max_tokens_param #{inspect(max_tokens_param)} is not one of max_tokens, max_completion_tokens"
        )
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(model_errors)

    case errors do
      [] ->
        {%{
           id: id,
           wire: wire,
           base_url: String.trim_trailing(base_url, "/"),
           api_key: api_key,
           max_tokens_param: Map.fetch!(@max_tokens_params, max_tokens_param),
           models: models
         }, []}

      errors ->
        {nil, errors}
    end
  end

  defp provider(_, at), do: {nil, ["#{at} is not an object"]}

  defp id_error(id, at) do
    cond do
      not is_binary(id) -> "#{at}: id is missing"
      not Regex.match?(@id_re, id) -> "#{at}: id must match ^[a-z][a-z0-9_]{0,30}$"
      id in @reserved_ids -> "#{at}: id #{inspect(id)} is reserved"
      true -> nil
    end
  end

  defp url_error(url, at) when is_binary(url) do
    uri = URI.parse(url)
    trimmed = String.trim_trailing(url, "/")

    cond do
      uri.scheme not in ["http", "https"] -> "#{at}: base_url must be an http(s) URL"
      uri.host in [nil, ""] -> "#{at}: base_url has no host"
      String.ends_with?(trimmed, ["/chat/completions", "/messages"]) ->
        "#{at}: base_url must be the route root, without /chat/completions or /messages"

      true ->
        nil
    end
  end

  defp url_error(_, at), do: "#{at}: base_url must be an http(s) URL"

  defp models([_ | _] = list, at) do
    {models, errors} =
      list
      |> Enum.with_index()
      |> Enum.map(fn {m, i} -> model(m, "#{at} models[#{i}]") end)
      |> Enum.unzip()

    models = Enum.reject(models, &is_nil/1)

    duplicates =
      for {id, n} <- Enum.frequencies_by(models, & &1.id), n > 1,
          do: "#{at}: model #{inspect(id)} is listed #{n} times"

    {models, List.flatten(errors) ++ duplicates}
  end

  defp models(_, at), do: {[], ["#{at}: models must be a non-empty list"]}

  defp model(%{} = m, at) do
    id = Map.get(m, "id")
    at = if is_binary(id), do: "#{at} (#{inspect(id)})", else: at
    input = price(Map.get(m, "input_per_mtok"))
    output = price(Map.get(m, "output_per_mtok"))
    currency = Map.get(@currencies, Map.get(m, "currency"))
    context = Map.get(m, "context")

    errors =
      [
        if(not (is_binary(id) and id != "" and String.length(id) <= 200),
          do: "#{at}: id must be a non-empty string of at most 200 characters"
        ),
        if(is_nil(input), do: "#{at}: input_per_mtok must be a non-negative decimal"),
        if(is_nil(output), do: "#{at}: output_per_mtok must be a non-negative decimal"),
        if(is_nil(currency), do: "#{at}: currency must be USD or EUR"),
        if(not (is_nil(context) or (is_integer(context) and context > 0)),
          do: "#{at}: context must be a positive integer"
        ),
        if(Map.get(m, "vision", false) not in [true, false],
          do: "#{at}: vision must be true or false"
        ),
        if(Map.get(m, "json_mode", false) not in [true, false],
          do: "#{at}: json_mode must be true or false"
        )
      ]
      |> Enum.reject(&is_nil/1)

    case errors do
      [] ->
        {%{
           id: id,
           input: input,
           output: output,
           currency: currency,
           context: context,
           vision: Map.get(m, "vision", false) == true,
           json_mode: Map.get(m, "json_mode", false) == true
         }, []}

      errors ->
        {nil, errors}
    end
  end

  defp model(_, at), do: {nil, ["#{at} is not an object"]}

  defp price(n) when is_integer(n) and n >= 0, do: Integer.to_string(n)

  defp price(n) when is_float(n) and n >= 0,
    do: n |> Decimal.from_float() |> Decimal.to_string(:normal)

  defp price(s) when is_binary(s) do
    s = String.trim(s)
    if Regex.match?(@decimal_re, s), do: s
  end

  defp price(_), do: nil

  defp roles(%{} = raw, providers) do
    known = for p <- providers, m <- p.models, into: %{}, do: {{p.id, m.id}, m}

    {roles, errors} =
      Enum.map_reduce(@roles, [], fn role, errors ->
        {entries, role_errors} = role_entries(Map.get(raw, Atom.to_string(role)), role, known)
        {{role, entries}, errors ++ role_errors}
      end)

    roles = Map.new(roles)

    spread =
      for role <- @single_provider_roles,
          providers = roles |> Map.fetch!(role) |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
          length(providers) > 1,
          do:
            "roles.#{role} lists models on more than one provider (#{Enum.join(providers, ", ")}); " <>
              "each of workhorse, stronger, escalation and small must stay on one provider"

    empty =
      if roles.workhorse == [] and not Enum.any?(errors, &String.starts_with?(&1, "roles.workhorse")),
        do: ["roles.workhorse is empty; it must name at least one model"],
        else: []

    {roles, errors ++ spread ++ empty}
  end

  defp roles(nil, _providers), do: {%{}, ["\"roles\" is missing"]}
  defp roles(_, _providers), do: {%{}, ["\"roles\" is not an object"]}

  defp role_entries(nil, _role, _known), do: {[], []}

  defp role_entries(list, role, known) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map(fn {entry, i} -> role_entry(entry, "roles.#{role}[#{i}]", role, known) end)
    |> Enum.reduce({[], []}, fn
      {:ok, pm}, {ok, errors} -> {ok ++ [pm], errors}
      {:error, e}, {ok, errors} -> {ok, errors ++ [e]}
    end)
  end

  defp role_entries(_, role, _known), do: {[], ["roles.#{role} is not a list"]}

  defp role_entry(%{"provider" => p, "model" => m}, at, role, known)
       when is_binary(p) and is_binary(m) do
    case Map.fetch(known, {p, m}) do
      {:ok, %{vision: false}} when role == :vision ->
        {:error, "#{at}: model #{inspect(m)} on #{inspect(p)} is not marked vision: true"}

      {:ok, _} ->
        {:ok, {p, m}}

      :error ->
        {:error, "#{at}: #{inspect(p)}/#{inspect(m)} is not a configured provider and model"}
    end
  end

  defp role_entry(_, at, _role, _known),
    do: {:error, "#{at} must be an object with string fields provider and model"}

  defp budget(nil), do: {nil, []}

  defp budget(%{} = b) do
    mode = Map.get(@budget_modes, Map.get(b, "mode"))
    monthly = positive_micro_usd(Map.get(b, "monthly_usd"))
    burn = positive_micro_usd(Map.get(b, "hourly_burn_usd"))

    errors =
      [
        if(is_nil(mode), do: "budget.mode must be observe, alert or enforce"),
        if(is_nil(monthly), do: "budget.monthly_usd must be a decimal greater than 0"),
        if(is_nil(burn), do: "budget.hourly_burn_usd must be a decimal greater than 0")
      ]
      |> Enum.reject(&is_nil/1)

    case errors do
      [] -> {%{mode: mode, monthly_micro_usd: monthly, hourly_burn_micro_usd: burn}, []}
      errors -> {nil, errors}
    end
  end

  defp budget(_), do: {nil, ["\"budget\" is not an object"]}

  defp positive_micro_usd(value) do
    case price(value) do
      nil ->
        nil

      s ->
        micro = s |> Decimal.new() |> Decimal.mult(1_000_000) |> Decimal.round(0) |> Decimal.to_integer()
        if micro > 0, do: micro
    end
  end

  defp install(%{providers: providers, roles: roles, budget: budget}) do
    case gateway_token() do
      nil -> :ok
      token -> Crane.LogRedaction.install_secret_filter(:crane_gateway_token_redaction, token)
    end

    put_profiles(providers, roles)
    put_prices(providers)
    put_registry(providers, roles)
    put_routing(roles)
    put_structured_output(providers)
    Application.put_env(:crane, :vision_chain, roles.vision)
    put_audit(roles)
    put_watch_and_teaching(roles)
    put_budget(budget)
    Application.put_env(:crane, __MODULE__, roles: roles, providers: Enum.map(providers, & &1.id))
    Crane.Routing.reset()
    :ok
  end

  defp workhorse_provider(%{workhorse: [{p, _} | _]}), do: p

  defp gateway_token do
    case System.get_env(@token_env) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end

  defp put_profiles(providers, roles) do
    workhorse = Map.new(roles.workhorse)

    stanzas =
      for p <- providers do
        default_model =
          case Map.fetch(workhorse, p.id) do
            {:ok, model} -> model
            :error -> hd(p.models).id
          end

        {p.id,
         %{
           base_url: p.base_url <> Map.fetch!(@wire_paths, p.wire),
           auth: if(gateway_token(), do: {:bearer_env, @token_env}, else: {:key, p.api_key}),
           wire_shape: p.wire,
           default_model: default_model,
           cost_field: nil,
           cost_currency: :USD,
           failure_billing: :charged,
           breaker_key: p.id,
           prompt_cache: false,
           omit_params: if(p.wire == :anthropic, do: [:temperature], else: []),
           grant_required: false,
           max_tokens_param: p.max_tokens_param
         }}
      end

    Application.put_env(:crane, Profiles, stanzas)
  end

  defp put_prices(providers) do
    overrides =
      for p <- providers, m <- p.models, into: %{} do
        {{p.id, m.id},
         %{unit: :per_mtok, input: {m.input, m.currency}, output: {m.output, m.currency}}}
      end

    config = Application.get_env(:crane, PriceBook, [])

    merged =
      config
      |> Keyword.get(:overrides, %{})
      |> Map.merge(overrides)

    Application.put_env(:crane, PriceBook, Keyword.put(config, :overrides, merged))
    PriceBook.reload()
  end

  @tier_of %{
    workhorse: :mid_tier_workhorse,
    stronger: :mid_tier_workhorse,
    escalation: :escalation,
    small: :small_tier,
    vision: :vision_analysis
  }

  defp put_registry(providers, roles) do
    entries =
      for p <- providers, m <- p.models do
        tiers =
          for {role, tier} <- @tier_of,
              {p.id, m.id} in Map.fetch!(roles, role),
              uniq: true,
              do: tier

        %{
          vendor: p.id,
          model: m.id,
          status: :greenlit,
          tiers: Enum.sort(tiers),
          structured_output: if(m.json_mode, do: [:json_object]),
          reasoning: false
        }
      end

    registry = Application.get_env(:crane, ModelRegistry, [])
    Application.put_env(:crane, ModelRegistry, Keyword.put(registry, :extra_entries, entries))

    tiers = Application.get_env(:crane, ModelTiers, [])
    Application.put_env(:crane, ModelTiers, Keyword.put(tiers, :extra_history, rosters(providers, roles)))
  end

  defp rosters(providers, roles) do
    for p <- providers,
        {tier, roster} <- provider_rosters(p.id, roles),
        roster != [] do
      %{from: @tier_from, vendor: p.id, tier: tier, roster: roster, source: "configuration"}
    end
  end

  defp provider_rosters(id, roles) do
    on = fn role -> for {^id, m} <- Map.fetch!(roles, role), uniq: true, do: m end
    workhorse = on.(:workhorse)
    stronger = on.(:stronger)
    one = &Enum.map(&1, fn m -> {m, 1} end)
    zero = &Enum.map(&1, fn m -> {m, 0} end)

    [
      {"1a", one.(on.(:small))},
      {"2a", one.(workhorse) ++ zero.(stronger -- workhorse)},
      {"3a",
       if(stronger == [], do: [], else: one.(stronger) ++ zero.(workhorse -- stronger))},
      {"4a", one.(on.(:escalation))},
      {"2b", one.(on.(:vision))}
    ]
  end

  defp put_routing(roles) do
    Application.put_env(:crane, :routing_remote_profile, workhorse_provider(roles))

    if System.get_env("CRANE_ROUTING_MODE") in [nil, ""],
      do: Application.put_env(:crane, :routing_mode, :remote_only)
  end

  defp put_structured_output(providers) do
    json = for p <- providers, Enum.any?(p.models, & &1.json_mode), do: p.id
    existing = Application.get_env(:crane, :vendor_structured_output_profiles, [])
    Application.put_env(:crane, :vendor_structured_output_profiles, Enum.uniq(existing ++ json))
  end

  defp put_audit(roles) do
    base =
      case roles.audit do
        [] -> Enum.take(roles.stronger ++ roles.workhorse, 1)
        seats -> seats
      end

    seats = audit_seats(base)

    if length(seats) < length(base) do
      Logger.warning(
        "[config] roles.audit lists #{length(base)} seats; the committee seats #{length(seats)} " <>
          "(an odd number, at most #{@max_audit_seats})"
      )
    end

    specs =
      seats
      |> Enum.with_index()
      |> Enum.map(fn {{p, m} = pm, i} ->
        %{
          kind: :vendor,
          profile: p,
          model: m,
          diversity: if(pm in Enum.take(seats, i), do: :repeated, else: :distinct)
        }
      end)

    Application.put_env(:crane, :auditor_seats, specs)
    Application.put_env(:crane, :auditor_committee_size, length(specs))
  end

  defp audit_seats(base) do
    base = Enum.take(base, @max_audit_seats)

    cond do
      length(base) < 3 -> Enum.take(Stream.cycle(base), 3)
      rem(length(base), 2) == 0 -> Enum.drop(base, -1)
      true -> base
    end
  end

  defp put_watch_and_teaching(roles) do
    case roles.small ++ roles.workhorse do
      [pm | _] -> Application.put_env(:crane, :orchestrator_watch_model, pm)
    end

    teaching = for {_p, m} <- roles.stronger ++ roles.escalation, uniq: true, do: m
    Application.put_env(:crane, :teaching_draw_models, teaching)
  end

  defp put_budget(nil), do: :ok

  defp put_budget(budget) do
    ledger = Application.get_env(:crane, :cost_ledger, [])

    Application.put_env(
      :crane,
      :cost_ledger,
      Keyword.merge(ledger,
        mode: budget.mode,
        envelopes: Crane.CostLedger.envelopes_for_monthly(budget.monthly_micro_usd)
      )
    )

    Application.put_env(:crane, :cost_ledger_burn_rate_line_micro_usd, budget.hourly_burn_micro_usd)
  end
end
