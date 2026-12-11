# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmAdapter do
  @moduledoc """
  Calls a local HTTP LLM completion server and turns its responses into result maps. Each call
  is first checked against a budget circuit breaker, and blocked calls return an llm_budget
  error. On success it parses token counts, timing, and content with reasoning blocks
  stripped, appends an llm_call event when a job id is given, and records cost metering.
  Failures are logged to the error log. It also saves and restores server KV slots,
  remembering servers that do not support that feature.
  - complete/3 sends a raw prompt and chat_complete/3 sends chat messages, with options such
    as max_tokens, temperature, timeout_ms, stop, enable_thinking, grammar, and json_schema.
  - slot_save/2 and slot_restore/2 persist and restore slot state by filename.
  - health/2 queries the server's /health endpoint.
  - strip_think_blocks/1 removes think sections from model output.
  """

  require Logger
  alias Crane.EventLog
  @fallback_host "127.0.0.1"
  @fallback_port 30000
  @default_tokens 200
  @default_temp 0.3
  @default_timeout 600_000
  @type result :: %{
          content: String.t(),
          tokens_predicted: non_neg_integer(),
          tokens_evaluated: non_neg_integer(),
          ms_per_token: float(),
          elapsed_ms: non_neg_integer()
        }

  @spec complete(String.t() | nil, String.t(), map()) ::
          {:ok, result()} | {:error, term()}
  def complete(job_id \\ nil, prompt, opts \\ %{}) do
    case Crane.LlmBudget.check() do
      {:error, reason} ->
        Logger.warning(
          "[llm] call blocked by circuit breaker (#{reason}) — arm via POST /llm/arm"
        )

        {:error, {:llm_budget, reason}}

      :ok ->
        {default_host, default_port} = default_backend()
        host = Map.get(opts, :host, default_host)
        port = Map.get(opts, :port, default_port)
        max_tokens = Map.get(opts, :max_tokens, @default_tokens)
        temp = Map.get(opts, :temperature, @default_temp)
        timeout = Map.get(opts, :timeout_ms, @default_timeout)
        stop = Map.get(opts, :stop, [])

        payload =
          Jason.encode!(%{
            prompt: prompt,
            n_predict: max_tokens,
            temperature: temp,
            stream: false,
            stop: stop
          })

        t0 = System.monotonic_time(:millisecond)

        case http_post(host, port, "/completion", payload, timeout) do
          {:ok, body} ->
            elapsed = System.monotonic_time(:millisecond) - t0
            parse_response(body, elapsed, job_id, opts)

          {:error, reason} ->
            Logger.warning("[llm] request failed: #{inspect(reason)}")

            Crane.Connectors.ErrorLog.record("llamacpp", "completion_failed", reason, %{
              job_id: job_id,
              host: host,
              port: port
            })

            {:error, reason}
        end
    end
  end

  @spec chat_complete(String.t() | nil, list(map()), map()) ::
          {:ok, result()} | {:error, term()}
  def chat_complete(job_id \\ nil, messages, opts \\ %{}) do
    case Crane.LlmBudget.check() do
      {:error, reason} ->
        Logger.warning(
          "[llm] call blocked by circuit breaker (#{reason}) — arm via POST /llm/arm"
        )

        {:error, {:llm_budget, reason}}

      :ok ->
        {default_host, default_port} = default_backend()
        host = Map.get(opts, :host, default_host)
        port = Map.get(opts, :port, default_port)
        max_tokens = Map.get(opts, :max_tokens, @default_tokens)
        temp = Map.get(opts, :temperature, @default_temp)
        timeout = Map.get(opts, :timeout_ms, @default_timeout)
        thinking = Map.get(opts, :enable_thinking, false)
        thinking_budget_tokens = Map.get(opts, :thinking_budget_tokens)

        model_name = Map.get(opts, :model, "local")

        payload_map = %{
          model: model_name,
          messages: messages,
          max_tokens: max_tokens,
          temperature: temp,
          stream: false
        }

        payload_map =
          if thinking do
            payload_map = Map.put(payload_map, :reasoning_format, "auto")

            case thinking_budget_tokens do
              n when is_integer(n) and n > 0 ->
                payload_map
                |> Map.put(:thinking_budget_tokens, n)
                |> Map.put(:reasoning_budget_tokens, n)

              _ ->
                payload_map
            end
          else
            payload_map
            |> Map.put(:reasoning_format, "none")
            |> Map.put(:chat_template_kwargs, %{enable_thinking: false})
          end

        payload_map =
          [:grammar, :json_schema]
          |> Enum.reduce(payload_map, fn key, acc ->
            case Map.get(opts, key) do
              nil -> acc
              value -> Map.put(acc, key, value)
            end
          end)

        payload = Jason.encode!(payload_map)

        t0 = System.monotonic_time(:millisecond)

        case http_post(host, port, "/v1/chat/completions", payload, timeout) do
          {:ok, body} ->
            elapsed = System.monotonic_time(:millisecond) - t0
            parse_chat_response(body, elapsed, job_id, model_name)

          {:error, reason} ->
            Logger.warning("[llm] chat request failed: #{inspect(reason)}")

            Crane.Connectors.ErrorLog.record("llamacpp", "chat_failed", reason, %{
              job_id: job_id,
              host: host,
              port: port,
              model: model_name
            })

            {:error, reason}
        end
    end
  end

  @slots_unsupported_key {__MODULE__, :slots_unsupported}

  @spec slot_save(non_neg_integer(), map()) :: :ok | {:error, term()}
  def slot_save(slot_id \\ 0, opts \\ %{}) do
    slot_action(slot_id, opts, "save", fn filename ->
      Logger.info("[llm] slot #{slot_id} saved as #{filename}")
    end)
  end

  @spec slot_restore(non_neg_integer(), map()) :: :ok | {:error, term()}
  def slot_restore(slot_id \\ 0, opts \\ %{}) do
    slot_action(slot_id, opts, "restore", fn _filename ->
      Logger.info("[llm] slot #{slot_id} restored")
    end)
  end

  defp slot_action(slot_id, opts, action, ok_log) do
    {default_host, default_port} = default_backend()
    host = Map.get(opts, :host, default_host)
    port = Map.get(opts, :port, default_port)

    if slots_unsupported?(host, port) do
      {:error, :slots_unsupported}
    else
      filename = Map.get(opts, :filename, "slot-#{slot_id}")
      body = Jason.encode!(%{"filename" => filename})

      case http_post(host, port, "/slots/#{slot_id}?action=#{action}", body, 10_000) do
        {:ok, _body} ->
          ok_log.(filename)
          :ok

        {:error, reason} ->
          if slots_not_supported_error?(reason) do
            mark_slots_unsupported(host, port)
            {:error, :slots_unsupported}
          else
            Logger.warning("[llm] slot #{action} failed: #{inspect(reason)}")
            {:error, reason}
          end
      end
    end
  end

  defp slots_not_supported_error?({:http, 501, _reason, resp_body}) when is_binary(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"error" => %{"code" => 501, "type" => "not_supported_error"}}} -> true
      _ -> false
    end
  end

  defp slots_not_supported_error?(_), do: false

  defp slots_unsupported?(host, port) do
    MapSet.member?(:persistent_term.get(@slots_unsupported_key, MapSet.new()), {host, port})
  end

  defp mark_slots_unsupported(host, port) do
    Logger.info(
      "[llm] server #{host}:#{port} does not support slot save/restore " <>
        "(multimodal build, 501 not_supported_error) — disabling slot persistence for this server"
    )

    set = :persistent_term.get(@slots_unsupported_key, MapSet.new())
    :persistent_term.put(@slots_unsupported_key, MapSet.put(set, {host, port}))
  end

  @doc false
  def reset_slots_unsupported do
    :persistent_term.erase(@slots_unsupported_key)
    :ok
  end

  @spec health(String.t() | nil, non_neg_integer() | nil) :: {:ok, :healthy} | {:error, term()}
  def health(host \\ nil, port \\ nil) do
    {default_host, default_port} = default_backend()
    host = host || default_host
    port = port || default_port

    case http_get(host, port, "/health", 5_000) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"status" => "ok"}} -> {:ok, :healthy}
          {:ok, other} -> {:error, {:unexpected_status, other}}
          _ -> {:ok, :healthy}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp default_backend do
    case Crane.LocalBackends.fetch(:llamacpp) do
      {:ok, %{host: host, port: port}} -> {host, port}
      {:error, {:unknown_backend, _}} -> {@fallback_host, @fallback_port}
    end
  end

  defp parse_response(body, elapsed_ms, job_id, opts) do
    case Jason.decode(body) do
      {:ok, result} ->
        tokens = result["tokens_predicted"] || 0
        evaluated = result["tokens_evaluated"] || 0
        timings = result["timings"] || %{}
        pred_ms = timings["predicted_ms"] || 0.0
        ms_per_tok = if tokens > 0, do: pred_ms / tokens, else: 0.0

        summary = %{
          content: result["content"] || "",
          tokens_predicted: tokens,
          tokens_evaluated: evaluated,
          ms_per_token: Float.round(ms_per_tok, 1),
          elapsed_ms: elapsed_ms
        }

        Logger.info(
          "[llm] #{tokens} tokens | #{elapsed_ms}ms elapsed | #{Float.round(ms_per_tok, 1)}ms/tok"
        )

        if job_id do
          EventLog.append("job:#{job_id}", "llm_call", %{
            tokens: tokens,
            elapsed_ms: elapsed_ms,
            ms_per_token: Float.round(ms_per_tok, 1)
          })
        end

        Crane.CostLedger.meter(%{
          backend: :llamacpp,
          model: Map.get(opts, :model, "local"),
          tokens_in: evaluated,
          tokens_out: tokens,
          tokens_cached: 0,
          gpu_ms: elapsed_ms,
          queue_wait_ms: 0,
          waiters: 0,
          attribution: job_attribution(job_id)
        })

        {:ok, summary}

      {:error, reason} ->
        {:error, {:json_decode, reason, body}}
    end
  end

  @think_block_re ~r/<think>.*?<\/think>\s*/s

  @doc false
  def strip_think_blocks(content) when is_binary(content) do
    content |> String.replace(@think_block_re, "") |> String.trim_leading()
  end

  defp parse_chat_response(body, elapsed_ms, job_id, model_name) do
    case Jason.decode(body) do
      {:ok, %{"choices" => [%{"message" => %{"content" => content}} = choice | _]} = result} ->
        usage = result["usage"] || %{}
        timings = result["timings"] || %{}
        tokens = usage["completion_tokens"] || 0
        prompt_n = usage["prompt_tokens"] || 0
        cached = get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0
        pred_ms = timings["predicted_ms"] || 0.0
        ms_per_tok = if tokens > 0, do: pred_ms / tokens, else: 0.0
        finish_reason = choice["finish_reason"]
        truncated = finish_reason == "length"

        summary = %{
          content: strip_think_blocks(content || ""),
          finish_reason: finish_reason,
          truncated: truncated,
          tokens_predicted: tokens,
          tokens_evaluated: prompt_n,
          tokens_cached: cached,
          ms_per_token: Float.round(ms_per_tok, 1),
          elapsed_ms: elapsed_ms
        }

        Logger.info(
          "[llm] chat #{tokens} tok | #{elapsed_ms}ms | #{Float.round(ms_per_tok, 1)}ms/tok | cached=#{cached}/#{prompt_n}"
        )

        if job_id do
          EventLog.append("job:#{job_id}", "llm_call", %{
            tokens: tokens,
            prompt_tokens: prompt_n,
            cached_tokens: cached,
            elapsed_ms: elapsed_ms,
            ms_per_token: Float.round(ms_per_tok, 1)
          })
        end

        Crane.CostLedger.meter(%{
          backend: :llamacpp,
          model: model_name,
          tokens_in: prompt_n,
          tokens_out: tokens,
          tokens_cached: cached,
          gpu_ms: elapsed_ms,
          queue_wait_ms: 0,
          waiters: 0,
          attribution: job_attribution(job_id)
        })

        {:ok, summary}

      {:ok, %{"error" => error}} ->
        {:error, {:llm_error, error}}

      {:ok, other} ->
        {:error, {:unexpected_response, other}}

      {:error, reason} ->
        {:error, {:json_decode, reason, body}}
    end
  end

  @spec job_attribution(String.t() | nil) :: map()
  def job_attribution(nil), do: %{}

  def job_attribution(job_id) do
    meta = Crane.ContextBuffer.get_job_meta(job_id)

    base = %{
      job_id: job_id,
      actor_id: Map.get(meta, :actor_id),
      channel: Map.get(meta, :channel),
      priority: Map.get(meta, :priority)
    }

    case Map.get(meta, :role) do
      nil -> base
      role -> Map.put(base, :role, role)
    end
  rescue
    _ -> %{job_id: job_id}
  catch
    :exit, _ -> %{job_id: job_id}
  end

  defp http_post(host, port, path, body, timeout_ms) do
    url = ~c"http://#{host}:#{port}#{path}"
    headers = [{~c"content-type", ~c"application/json"}, {~c"connection", ~c"close"}]

    :inets.start()

    case :httpc.request(
           :post,
           {url, headers, ~c"application/json", body},
           [{:timeout, timeout_ms}, {:connect_timeout, 5_000}],
           [{:body_format, :binary}]
         ) do
      {:ok, {{_, 200, _}, _hdrs, resp_body}} -> {:ok, resp_body}
      {:ok, {{_, status, reason}, _, rb}} -> {:error, {:http, status, reason, rb}}
      {:error, reason} -> {:error, {:httpc, reason}}
    end
  end

  defp http_get(host, port, path, timeout_ms) do
    url = ~c"http://#{host}:#{port}#{path}"
    :inets.start()

    case :httpc.request(:get, {url, []}, [{:timeout, timeout_ms}], [{:body_format, :binary}]) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
      {:error, reason} -> {:error, {:httpc, reason}}
    end
  end
end
