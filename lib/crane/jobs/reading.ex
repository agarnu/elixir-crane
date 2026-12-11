# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.Reading do
  @moduledoc """
  Behaviour and runner for reading modules, which turn an input into an answer by asking a
  completion model and decoding its reply. get/3 returns a memoised answer from a shared ETS
  table, keyed by a cache key (a SHA-256 of the trimmed text by default), and computes it on a
  miss. If the model call fails or the reading is disabled in application config, it returns
  the module's fallback instead. Callers can pass memo_only to read the cache without calling
  the model, refresh to bypass it, and job_id to record each reading in that job's event log.
  Answers are cached for 24 hours by default, or 5 minutes when they came from the fallback,
  and modules can override both TTLs.
  - get/3: memoised answer, with fallback on any error
  - read/3: run the model once and decode its reply
  - peek/2: return a cached answer without computing one
  - reset/0: clear the cache
  - enabled?/1: whether the reading is switched on
  """

  require Logger

  @type t :: module()

  @callback question(input :: term()) :: [map()]

  @callback decode(raw :: String.t(), model :: String.t() | nil) ::
              {:ok, term()} | {:error, term()}

  @callback fallback(input :: term()) :: term()

  @callback purpose() :: atom()

  @callback cache_key(input :: term()) :: String.t() | nil

  @callback completion_opts() :: map()

  @callback ttl_ms() :: pos_integer()

  @callback fallback_ttl_ms() :: pos_integer()

  @optional_callbacks cache_key: 1, completion_opts: 0, ttl_ms: 0, fallback_ttl_ms: 0

  @table :crane_readings
  @default_ttl_ms 24 * 60 * 60 * 1000
  @default_fallback_ttl_ms 5 * 60 * 1000
  @default_completion_opts %{max_tokens: 300, temperature: 0.0, timeout_ms: 20_000}

  @spec get(t(), term(), keyword()) :: term()
  def get(module, input, opts \\ []) do
    if enabled?(module) do
      case key_for(module, input) do
        nil ->
          {answer, source, model} =
            if memo_only?(opts),
              do: {safe_fallback(module, input), :memo_miss, nil},
              else: compute(module, input, opts)

          emit(module, opts, answer, source, model, false)
          answer

        key ->
          memoised(module, input, key, opts)
      end
    else
      module.fallback(input)
    end
  rescue
    e ->
      Logger.info(
        "[reading] #{inspect(module)} failed: #{Exception.message(e) |> String.slice(0, 200)}"
      )

      safe_fallback(module, input)
  catch
    :exit, _ -> safe_fallback(module, input)
  end

  @spec read(t(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def read(module, input, opts \\ []) do
    complete =
      Keyword.get(opts, :complete_fn) ||
        Application.get_env(:crane, :"#{module.purpose()}_complete_fn") ||
        fn messages -> default_complete(module, messages) end

    case complete.(module.question(input)) do
      {:ok, raw, model} when is_binary(raw) -> module.decode(raw, model)
      {:ok, raw} when is_binary(raw) -> module.decode(raw, nil)
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_completion_shape, other}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec peek(t(), term()) :: term() | nil
  def peek(module, input) do
    case key_for(module, input) do
      nil ->
        nil

      key ->
        case :ets.whereis(@table) do
          :undefined -> nil
          _ -> lookup({module, key}, System.system_time(:millisecond))
        end
    end
  rescue
    _ -> nil
  end

  @spec enabled?(t()) :: boolean()
  def enabled?(module), do: Application.get_env(:crane, module.purpose(), true) != false

  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ -> :ets.delete_all_objects(@table) && :ok
    end
  end

  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp memoised(module, input, key, opts) do
    ensure_table()
    now = System.system_time(:millisecond)
    full_key = {module, key}

    cached = if Keyword.get(opts, :refresh, false), do: nil, else: lookup(full_key, now)

    case cached do
      nil ->
        if memo_only?(opts) do
          answer = safe_fallback(module, input)
          emit(module, opts, answer, :memo_miss, nil, false)
          answer
        else
          {answer, source, model} = compute(module, input, opts)
          ttl = if source == :llm, do: ttl_ms(module), else: fallback_ttl_ms(module)
          prune(now)
          :ets.insert(@table, {full_key, answer, now + ttl})
          emit(module, opts, answer, source, model, false)
          answer
        end

      answer ->
        emit(module, opts, answer, nil, nil, true)
        answer
    end
  end

  defp compute(module, input, opts) do
    case read(module, input, opts) do
      {:ok, answer} ->
        {answer, :llm, model_of(answer)}

      {:error, reason} ->
        Logger.info(
          "[reading] #{module.purpose()} model read failed " <>
            "(#{inspect(reason) |> String.slice(0, 200)}); using the fallback"
        )

        {safe_fallback(module, input), :fallback, nil}
    end
  end

  defp memo_only?(opts), do: Keyword.get(opts, :memo_only, false) == true

  defp prune(now) do
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
  rescue
    e ->
      Crane.FailSoft.record("reading_my_reading.prune", e)
      0
  end

  defp model_of(%{model: m}) when is_binary(m), do: m
  defp model_of(_), do: nil

  defp safe_fallback(module, input) do
    module.fallback(input)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp emit(module, opts, answer, computed_via, model, cached?) do
    case Keyword.get(opts, :job_id) do
      job_id when is_binary(job_id) ->
        Crane.EventLog.append("job:#{job_id}", "reading", %{
          purpose: module.purpose(),
          source: answer_source(answer),
          computed_via: computed_via,
          cached: cached?,
          model: model || answer_model(answer)
        })

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp answer_source(%{source: s}) when is_atom(s), do: s
  defp answer_source(_), do: :unknown

  defp answer_model(%{model: m}) when is_binary(m), do: m
  defp answer_model(_), do: nil

  defp default_complete(module, messages) do
    case Crane.RoutedCompletion.chat(messages, completion_opts(module), purpose: module.purpose()) do
      {:ok, %{content: content} = r} when is_binary(content) and content != "" ->
        {:ok, content, Map.get(r, :model)}

      {:ok, other} ->
        {:error, {:empty_reading, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp key_for(module, input) do
    if function_exported?(module, :cache_key, 1) do
      module.cache_key(input)
    else
      default_cache_key(input)
    end
  end

  @doc false
  def default_cache_key(input) when is_binary(input) do
    case String.trim(input) do
      "" -> nil
      text -> :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
    end
  end

  def default_cache_key(_), do: nil

  defp completion_opts(module) do
    if function_exported?(module, :completion_opts, 0),
      do: module.completion_opts(),
      else: @default_completion_opts
  end

  defp ttl_ms(module) do
    if function_exported?(module, :ttl_ms, 0), do: module.ttl_ms(), else: @default_ttl_ms
  end

  defp fallback_ttl_ms(module) do
    if function_exported?(module, :fallback_ttl_ms, 0),
      do: module.fallback_ttl_ms(),
      else: @default_fallback_ttl_ms
  end

  defp lookup(key, now) do
    case :ets.lookup(@table, key) do
      [{_, answer, expires}] when expires > now -> answer
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
