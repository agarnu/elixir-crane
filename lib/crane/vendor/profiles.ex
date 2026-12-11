# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.Profiles do
  @moduledoc """
  Resolves named model-API profiles into normalized maps that carry connection, cost, and
  request settings. The :default profile is built from application environment values for the
  API URL, key, and model name. Any other profile is a stanza in this module's keyword
  configuration, filled in with defaults for wire shape, cost fields, failure billing, breaker
  key, prompt caching, and token parameter name. Credentials and base URLs can be given
  literally or as the name of an environment variable, which is read at lookup time.
  - fetch/1 returns {:ok, profile} for a configured id or {:error, {:unknown_profile, id}}.
  - configured_ids/0 lists :default followed by the configured profile ids.
  - Stanza keys include base_url, auth, default_model, cost_field, spend_cap, omit_params, and
    grant_required.
  """

  @type profile :: %{
          id: atom(),
          base_url: String.t() | nil,
          api_key: String.t() | nil,
          broker_profile: String.t() | nil,
          wire_shape: :openai | :anthropic,
          default_model: String.t() | nil,
          cost_field: String.t() | nil,
          cost_subfield: String.t() | nil,
          cost_currency: atom(),
          failure_billing: :charged | :not_charged,
          budget_scope: :api,
          breaker_key: atom(),
          prompt_cache: boolean(),
          omit_params: [atom()],
          spend_cap: map() | nil,
          grant_required: boolean(),
          max_tokens_param: :max_tokens | :max_completion_tokens
        }

  @spec fetch(atom()) :: {:ok, profile()} | {:error, {:unknown_profile, atom()}}
  def fetch(:default), do: {:ok, default_profile()}

  def fetch(profile_id) when is_atom(profile_id) do
    config = Application.get_env(:crane, __MODULE__, [])

    case Keyword.get(config, profile_id) do
      stanza when is_map(stanza) -> {:ok, normalize(profile_id, stanza)}
      _ -> {:error, {:unknown_profile, profile_id}}
    end
  end

  @spec configured_ids() :: [atom()]
  def configured_ids do
    config = Application.get_env(:crane, __MODULE__, [])
    ids = if Keyword.keyword?(config), do: Keyword.keys(config), else: []
    Enum.uniq([:default | Enum.filter(ids, &is_atom/1)])
  end

  defp default_profile do
    %{
      id: :default,
      base_url: Application.get_env(:crane, :vendor_model_api_url),
      api_key: Application.get_env(:crane, :vendor_model_api_key),
      broker_profile: nil,
      wire_shape: :openai,
      default_model: Application.get_env(:crane, :vendor_model_name),
      cost_field: nil,
      cost_subfield: nil,
      cost_currency: :USD,
      failure_billing: :charged,
      budget_scope: :api,
      breaker_key: :default,
      prompt_cache: false,
      omit_params: [],
      spend_cap: nil,
      grant_required: false,
      max_tokens_param: :max_tokens
    }
  end

  defp normalize(profile_id, stanza) do
    %{
      id: profile_id,
      base_url: resolve_base_url(Map.get(stanza, :base_url)),
      api_key: resolve_auth(Map.get(stanza, :auth)),
      broker_profile: nil,
      wire_shape: Map.get(stanza, :wire_shape, :openai),
      default_model: Map.fetch!(stanza, :default_model),
      cost_field: Map.get(stanza, :cost_field),
      cost_subfield: Map.get(stanza, :cost_subfield),
      cost_currency: Map.get(stanza, :cost_currency, :USD),
      failure_billing: Map.get(stanza, :failure_billing, :charged),
      budget_scope: :api,
      breaker_key: Map.get(stanza, :breaker_key, profile_id),
      prompt_cache: Map.get(stanza, :prompt_cache, false) == true,
      omit_params: Map.get(stanza, :omit_params, []),
      spend_cap: Map.get(stanza, :spend_cap),
      grant_required: Map.get(stanza, :grant_required, false) == true,
      max_tokens_param: max_tokens_param(Map.get(stanza, :max_tokens_param))
    }
  end

  defp max_tokens_param(:max_completion_tokens), do: :max_completion_tokens
  defp max_tokens_param(_), do: :max_tokens

  defp resolve_auth({:key, key}) when is_binary(key), do: key
  defp resolve_auth({:bearer_env, env_var}) when is_binary(env_var), do: System.get_env(env_var)
  defp resolve_auth(nil), do: nil

  defp resolve_base_url({:env, env_var}) when is_binary(env_var), do: System.get_env(env_var)
  defp resolve_base_url(url) when is_binary(url), do: url
  defp resolve_base_url(nil), do: nil
end
