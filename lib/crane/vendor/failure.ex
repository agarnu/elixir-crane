# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.Failure do
  @moduledoc """
  Classifies failed responses from upstream model vendor APIs into failure classes such as
  billing exhaustion, unknown model, unsupported response format, authentication failure, rate
  limiting, provider error, and other client errors. It reads the HTTP status and a decoded or
  raw response body, extracting the vendor code, type, message, parameter, retry-after hint,
  and billing amounts. It also decides which classes are retryable, computes bounded wait
  times before a retry, and builds a description and metadata map for logging.
  - classify/2 returns a failure map for an HTTP status and response body.
  - retryable?/1 and failure_class/1 map a failure to a retry decision and a timeout or
    execution class.
  - wait_ms/2 and wait/1 compute and sleep for a capped retry delay.
  - describe/3 renders a human-readable message and meta/1 returns a metadata map.
  - The wait cap is read from the :crane application environment under this module's key, as
    wait_cap_ms.
  """

  @type class ::
          :billing_exhausted
          | :model_not_found
          | :model_not_capable
          | :auth_failed
          | :rate_limited
          | :provider_error
          | :client_error
          | :unknown

  @type t :: %{
          class: class(),
          status: integer() | nil,
          code: String.t() | nil,
          type: String.t() | nil,
          message: String.t() | nil,
          param: String.t() | nil,
          retry_after_s: number() | nil,
          required: float() | nil,
          available: float() | nil,
          currency: String.t() | nil
        }

  @billing_types ~w(billing_error)
  @billing_codes ~w(insufficient_credits insufficient_quota billing_hard_limit_reached billing_not_active)
  @billing_message ~r/insufficient credits|credit balance is too low|insufficient_quota|exceeded your current quota|out of credits/i
  @amounts ~r/Required:\s*([0-9]+(?:\.[0-9]+)?)\s*([A-Z]{3})?.*?Available:\s*([0-9]+(?:\.[0-9]+)?)\s*([A-Z]{3})?/i

  @rate_codes ~w(rate_limit_exceeded rate_limited too_many_requests)
  @not_capable_codes ~w(model_not_capable unsupported_response_format)
  @not_capable_params ~w(response_format response_format.type response_format.json_schema)
  @not_capable_message ~r/does not support (?:json[ _]?schema|json[ _]?object|structured output|response_format)/i
  @rate_types ~w(rate_limit_error)
  @auth_types ~w(authentication_error permission_error)
  @auth_codes ~w(invalid_api_key unauthorized authentication_error api_key_expired api_key_revoked invalid_authentication account_deactivated)
  @auth_message ~r/invalid (x-)?api[ _-]?key|incorrect api key|api key (has )?(expired|been revoked|revoked|disabled)|authentication failed|unauthori(s|z)ed/i

  @provider_statuses [500, 502, 503, 504, 529]
  @provider_types ~w(server_error overloaded_error api_error)
  @provider_codes ~w(provider_error)

  @retryable [:rate_limited, :provider_error]

  @default_wait_cap_ms 3_000
  @wait_floor_ms 250
  @provider_wait_ms 1_000

  @spec classify(integer() | nil, binary() | map() | nil) :: t()
  def classify(status, body) do
    map = decode(body)
    code = downcase(field(map, ["code"]) || field(map, ["error", "code"]))
    type = downcase(field(map, ["error", "type"]) || field(map, ["type"]))
    message = field(map, ["message"]) || field(map, ["error", "message"]) || text_head(body)
    param = downcase(field(map, ["param"]) || field(map, ["error", "param"]))

    base = %{
      class: :unknown,
      status: status,
      code: code,
      type: type,
      message: message,
      param: param,
      retry_after_s: retry_after(map),
      required: nil,
      available: nil,
      currency: nil
    }

    cond do
      billing?(type, code, message) ->
        Map.merge(base, Map.put(amounts(message), :class, :billing_exhausted))

      model_not_found?(status, body) ->
        %{base | class: :model_not_found}

      model_not_capable?(status, code, param, message) ->
        %{base | class: :model_not_capable}

      auth_failed?(status, type, code, message) ->
        %{base | class: :auth_failed}

      status == 429 or code in @rate_codes or type in @rate_types ->
        %{base | class: :rate_limited}

      status in @provider_statuses or type in @provider_types or code in @provider_codes ->
        %{base | class: :provider_error}

      is_integer(status) and status >= 400 and status < 500 ->
        %{base | class: :client_error}

      true ->
        base
    end
  rescue
    _ ->
      %{
        class: :unknown,
        status: status,
        code: nil,
        type: nil,
        message: text_head(body),
        param: nil,
        retry_after_s: nil,
        required: nil,
        available: nil,
        currency: nil
      }
  end

  @spec retryable?(class() | t()) :: boolean()
  def retryable?(%{class: class}), do: retryable?(class)
  def retryable?(class), do: class in @retryable

  @spec failure_class(class() | t()) :: :timeout | :execution
  def failure_class(failure), do: if(retryable?(failure), do: :timeout, else: :execution)

  @spec wait_ms(t(), non_neg_integer()) :: non_neg_integer()
  def wait_ms(failure, cap_ms \\ wait_cap_ms())

  def wait_ms(_failure, cap_ms) when not is_integer(cap_ms) or cap_ms <= 0, do: 0

  def wait_ms(%{class: :rate_limited, retry_after_s: s}, cap_ms) do
    asked = if(is_number(s), do: round(s * 1000), else: @provider_wait_ms)
    asked |> max(@wait_floor_ms) |> min(cap_ms)
  end

  def wait_ms(%{class: :provider_error}, cap_ms),
    do: @provider_wait_ms |> max(@wait_floor_ms) |> min(cap_ms)

  def wait_ms(_failure, _cap_ms), do: 0

  @spec wait_cap_ms() :: non_neg_integer()
  def wait_cap_ms do
    case Application.get_env(:crane, __MODULE__, [])
         |> Keyword.get(:wait_cap_ms, @default_wait_cap_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_wait_cap_ms
    end
  end

  @spec wait(t()) :: non_neg_integer()
  def wait(failure) do
    ms = wait_ms(failure)
    if ms > 0, do: Process.sleep(ms)
    ms
  end

  @spec describe(t(), term(), atom() | String.t() | nil) :: String.t()
  def describe(failure, body, profile_id \\ nil)

  def describe(%{class: :billing_exhausted} = f, body, profile_id) do
    "vendor billing exhausted on #{profile_id || "the profile"}: " <>
      "required #{amount(f.required, f.currency)}, available #{amount(f.available, f.currency)} " <>
      "(HTTP #{f.status}: #{inspect(body)})"
  end

  def describe(%{class: :rate_limited} = f, body, _profile_id) do
    "vendor API rate limited (retry_after #{inspect(f.retry_after_s)}s), HTTP #{f.status}: #{inspect(body)}"
  end

  def describe(%{class: :provider_error} = f, body, _profile_id) do
    "vendor API provider error (#{f.code || f.type || "server"}), HTTP #{f.status}: #{inspect(body)}"
  end

  def describe(%{status: status}, body, _profile_id),
    do: "vendor API returned HTTP #{status}: #{inspect(body)}"

  @spec meta(t()) :: map()
  def meta(f) do
    %{failure: f.class, vendor_code: f.code, vendor_type: f.type, retry_after_s: f.retry_after_s}
    |> maybe_put(:param, Map.get(f, :param))
    |> maybe_put(:required, f.required)
    |> maybe_put(:available, f.available)
    |> maybe_put(:currency, f.currency)
  end

  @spec model_not_capable?(term(), term(), term(), term()) :: boolean()
  def model_not_capable?(status, code, param, message)
      when is_integer(status) and status >= 400 and status < 500 do
    code in @not_capable_codes or
      (is_binary(param) and param in @not_capable_params and
         is_binary(message) and Regex.match?(@not_capable_message, message))
  end

  def model_not_capable?(_status, _code, _param, _msg), do: false

  @spec model_not_found?(term(), term()) :: boolean()
  def model_not_found?(404, body) when is_binary(body) do
    String.contains?(body, "model_not_found") or Regex.match?(~r/model not found/i, body)
  end

  def model_not_found?(404, body) when is_map(body) do
    model_not_found?(404, Jason.encode!(body))
  rescue
    _ -> false
  end

  def model_not_found?(_status, _body), do: false

  @spec auth_failed?(term(), term(), term(), term()) :: boolean()
  def auth_failed?(401, _type, _code, _msg), do: true

  def auth_failed?(status, type, code, message)
      when is_integer(status) and status >= 400 and status < 500 do
    type in @auth_types or code in @auth_codes or
      (is_binary(message) and Regex.match?(@auth_message, message))
  end

  def auth_failed?(_status, _type, _code, _msg), do: false

  defp billing?(type, code, message) do
    type in @billing_types or code in @billing_codes or
      (is_binary(message) and Regex.match?(@billing_message, message))
  end

  defp amounts(message) when is_binary(message) do
    case Regex.run(@amounts, message) do
      [_, req, cur1, avail | rest] ->
        cur2 = List.first(rest)

        %{
          required: to_float(req),
          available: to_float(avail),
          currency: blank_to_nil(cur1) || blank_to_nil(cur2)
        }

      _ ->
        %{required: nil, available: nil, currency: nil}
    end
  end

  defp amounts(_), do: %{required: nil, available: nil, currency: nil}

  defp retry_after(map) when is_map(map) do
    v =
      field(map, ["details", "retry_after"]) || field(map, ["error", "retry_after"]) ||
        field(map, ["retry_after"])

    case v do
      n when is_number(n) and n >= 0 ->
        n

      s when is_binary(s) ->
        with f when is_number(f) and f >= 0 <- to_float(s), do: f, else: (_ -> nil)

      _ ->
        nil
    end
  end

  defp retry_after(_), do: nil

  defp decode(body) when is_map(body), do: body

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  defp field(map, path) when is_map(map) do
    case get_in(map, path) do
      v when is_binary(v) or is_number(v) -> v
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp field(_, _), do: nil

  defp downcase(v) when is_binary(v), do: String.downcase(v)
  defp downcase(_), do: nil

  defp text_head(body) when is_binary(body), do: String.slice(body, 0, 200)

  defp text_head(body) when is_map(body),
    do: body |> inspect(limit: 20, printable_limit: 200) |> String.slice(0, 200)

  defp text_head(_), do: nil

  defp to_float(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp to_float(n) when is_number(n), do: n * 1.0
  defp to_float(_), do: nil

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(s), do: s

  defp amount(nil, _cur), do: "?"
  defp amount(v, nil), do: :erlang.float_to_binary(v * 1.0, decimals: 4)
  defp amount(v, cur), do: amount(v, nil) <> " " <> cur

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
end
