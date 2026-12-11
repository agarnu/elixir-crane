# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.RoutedCompletion do
  @moduledoc """
  Routes a chat completion request to either a local LLM backend or a remote vendor profile,
  using the routing decision for the given routing profile. If the chosen route fails and
  degradation is enabled, it retries on the other route when one is available, and otherwise
  returns the original error. It normalizes successful responses into a common result map and
  translates local-only options for remote calls, including a token ceiling and an optional
  structured-output response format. It also decodes a JSON object from model text, tolerating
  fenced blocks, surrounding prose, and leaked chat-template markers.
  - chat/3 runs routed completion over a list of messages with options and metadata.
  - decode_object/1 extracts a JSON object map from raw model output.
  - structured_output?/1 reports whether a profile supports schema-constrained output.
  - response_format_for/2 builds the remote response_format for a JSON schema option.
  """

  require Logger

  @type result :: %{
          content: String.t(),
          truncated: boolean(),
          finish_reason: String.t() | nil,
          route: :local | :remote,
          model: String.t() | nil,
          tokens: non_neg_integer() | nil,
          schema_enforced: boolean(),
          response_mode: :json_schema | :json_object | :grammar | :none
        }
  @local_only_opts [
    :grammar,
    :json_schema,
    :enable_thinking,
    :thinking_budget,
    :thinking_budget_tokens,
    :host,
    :port
  ]

  @default_remote_max_tokens 4_096

  @spec chat([map()], map(), keyword()) :: {:ok, result()} | {:error, term()}
  def chat(messages, opts \\ %{}, meta \\ [])

  def chat([_ | _] = messages, opts, meta) when is_map(opts) and is_list(meta) do
    routing_profile = Keyword.get(meta, :routing_profile)
    draw_profile = Keyword.get(meta, :draw_profile, routing_profile)

    case decide(routing_profile, messages, meta) do
      {:local, _model} ->
        case local_call(messages, opts, meta) do
          {:ok, _} = ok -> ok
          {:error, reason} -> maybe_degrade(:local, reason, messages, opts, meta, draw_profile)
        end

      {:remote, profile_id, _model} ->
        case remote_call(messages, opts, meta, profile_id, draw_profile) do
          {:ok, _} = ok -> ok
          {:error, reason} -> maybe_degrade(:remote, reason, messages, opts, meta, draw_profile)
        end

      {:error, reason} ->
        {:error, {:no_llm_backend, reason}}
    end
  end

  def chat(_, _, _), do: {:error, :no_messages}

  defp decide(routing_profile, messages, meta) do
    case Application.get_env(:crane, :routed_completion_decide_fn) do
      fun when is_function(fun, 1) ->
        fun.(routing_profile)

      _ ->
        Crane.Routing.decide(:planner, routing_profile,
          job_id: Keyword.get(meta, :job_id),
          prompt_tokens: fn -> messages_tokens(messages) end
        )
    end
  end

  defp messages_tokens(messages) do
    messages
    |> Enum.map(fn m ->
      case Map.get(m, :content, Map.get(m, "content")) do
        text when is_binary(text) ->
          text

        parts when is_list(parts) ->
          Enum.map_join(parts, " ", &(Map.get(&1, :text) || Map.get(&1, "text") || ""))

        _ ->
          ""
      end
    end)
    |> Enum.join("\n")
    |> Crane.LlmPrompt.estimate_tokens()
  end

  defp maybe_degrade(failed, reason, messages, opts, meta, routing_profile) do
    if Crane.Routing.degrades?() do
      degrade(failed, reason, messages, opts, meta, routing_profile)
    else
      {:error, reason}
    end
  end

  defp degrade(:local, reason, messages, opts, meta, routing_profile) do
    case Crane.Routing.availability() do
      %{remote: {:ok, profile_id, _model}} ->
        Logger.warning(
          "[routed_completion] local backend failed (#{inspect(reason)}) — degrading to remote profile #{profile_id}"
        )

        case remote_call(messages, opts, meta, profile_id, routing_profile) do
          {:ok, _} = ok -> ok
          {:error, _} -> {:error, reason}
        end

      _ ->
        {:error, reason}
    end
  end

  defp degrade(:remote, reason, messages, opts, meta, _routing_profile) do
    case Crane.Routing.availability() do
      %{local: true} ->
        Logger.warning(
          "[routed_completion] remote deliberation failed (#{inspect(reason)}) — degrading to local"
        )

        case local_call(messages, opts, meta) do
          {:ok, _} = ok -> ok
          {:error, _} -> {:error, reason}
        end

      _ ->
        {:error, reason}
    end
  end

  defp local_call(messages, opts, meta) do
    case Crane.LlmAdapter.chat_complete(Keyword.get(meta, :job_id), messages, opts) do
      {:ok, %{content: content} = res} when is_binary(content) and content != "" ->
        {:ok,
         %{
           content: content,
           truncated: Map.get(res, :truncated, false),
           finish_reason: Map.get(res, :finish_reason),
           route: :local,
           model: Map.get(opts, :model),
           tokens: Map.get(res, :tokens_predicted),
           schema_enforced: Map.has_key?(opts, :grammar) or Map.has_key?(opts, :json_schema),
           response_mode: local_response_mode(opts)
         }}

      {:ok, other} ->
        {:error, {:empty_completion, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remote_call(messages, opts, meta, profile_id, routing_profile) do
    purpose = Keyword.get(meta, :purpose, :routed_completion)

    job_id =
      case Keyword.get(meta, :job_id) do
        id when is_binary(id) and id != "" -> id
        _ -> "#{purpose}-#{System.unique_integer([:positive, :monotonic])}"
      end

    response_format = response_format_for(profile_id, opts)

    vendor_opts =
      opts
      |> Map.drop(@local_only_opts)
      |> maybe_put_response_format(response_format)
      |> Map.put(:max_tokens, remote_max_tokens(opts))
      |> Map.put(:routing_profile, routing_profile)
      |> Map.put(:code_drafting, Crane.Routing.Criticality.drafting_purpose?(purpose))
      |> Map.put(:call_class, Crane.VendorBudget.CallClass.for_purpose(purpose))
      |> Map.delete(:model)

    case Crane.Tools.VendorModel.chat_metered(job_id, profile_id, messages, vendor_opts) do
      {:ok, %{content: content} = res} when is_binary(content) and content != "" ->
        finish_reason = Map.get(res, :finish_reason)
        response_mode = Map.get(res, :response_mode, :none)

        {:ok,
         %{
           content: content,
           truncated: finish_reason == "length",
           finish_reason: finish_reason,
           route: :remote,
           model: Map.get(res, :model),
           tokens: Map.get(res, :tokens),
           schema_enforced: response_mode == :json_schema,
           response_mode: response_mode
         }}

      {:ok, other} ->
        {:error, {:empty_completion, other}}

      {:error, class, message} ->
        {:error, {class, message}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp local_response_mode(opts) do
    cond do
      Map.has_key?(opts, :grammar) -> :grammar
      Map.has_key?(opts, :json_schema) -> :json_schema
      true -> :none
    end
  end

  @spec structured_output?(atom()) :: boolean()
  def structured_output?(profile_id) when is_atom(profile_id) do
    profile_id in Application.get_env(:crane, :vendor_structured_output_profiles, [])
  end

  def structured_output?(_), do: false

  @spec response_format_for(atom(), map()) :: map() | nil
  def response_format_for(profile_id, opts) when is_map(opts) do
    case Map.get(opts, :json_schema) do
      %{} = schema when map_size(schema) > 0 ->
        if structured_output?(profile_id) do
          %{
            "type" => "json_schema",
            "json_schema" => %{
              "name" => to_string(Map.get(opts, :schema_name, "crane")),
              "schema" => schema,
              "strict" => true
            }
          }
        end

      _ ->
        nil
    end
  end

  defp maybe_put_response_format(vendor_opts, nil), do: vendor_opts
  defp maybe_put_response_format(vendor_opts, rf), do: Map.put(vendor_opts, :response_format, rf)

  defp remote_max_tokens(opts) do
    ceiling = Application.get_env(:crane, :routing_remote_max_tokens, @default_remote_max_tokens)

    case Map.get(opts, :max_tokens) do
      n when is_integer(n) and n > 0 -> min(n, ceiling)
      _ -> ceiling
    end
  end

  @fenced_re ~r/```(?:json)?\s*(?<body>\{.*\})\s*```/s
  @bare_object_re ~r/(?<body>\{.*\})/s

  @spec decode_object(String.t()) :: {:ok, map()} | {:error, term()}
  def decode_object(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = map} ->
        {:ok, map}

      _ ->
        with {:error, _} <- decode_capture(@fenced_re, raw),
             {:error, _} <- decode_capture(@bare_object_re, raw),
             {:error, _} = err <- decode_sanitized(raw) do
          err
        end
    end
  end

  defp decode_sanitized(raw) do
    case Crane.LlmOutputSanitizer.sanitize(raw) do
      {_, []} ->
        {:error, :no_json_object}

      {cleaned, repairs} ->
        result =
          case Jason.decode(cleaned) do
            {:ok, %{} = map} ->
              {:ok, map}

            _ ->
              with {:error, _} <- decode_capture(@fenced_re, cleaned) do
                decode_capture(@bare_object_re, cleaned)
              end
          end

        with {:ok, %{}} <- result do
          Logger.info(
            "[routed_completion] decoded only after stripping a leaked chat template " <>
              "(#{Enum.map_join(repairs, ",", &to_string/1)}) — see Crane.LlmOutputSanitizer"
          )

          result
        end
    end
  end

  def decode_object(other), do: {:error, {:not_a_string, other}}

  defp decode_capture(re, raw) do
    case Regex.named_captures(re, raw) do
      %{"body" => body} ->
        case Jason.decode(body) do
          {:ok, %{} = map} -> {:ok, map}
          {:ok, other} -> {:error, {:not_an_object, other}}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:error, :no_json_object}
    end
  end
end
