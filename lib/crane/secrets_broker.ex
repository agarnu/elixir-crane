# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SecretsBroker do
  @moduledoc """
  Client for a local secrets broker that performs outbound calls on the application's behalf.
  Each public function builds a request with a verb and parameters, sends it as a
  length-prefixed JSON frame over a Unix domain socket, and decodes the reply into a status
  and body or a result. An optional token is read from an environment variable and attached to
  each request. Failures are normalized into error tuples and recorded to the connector error
  log under the secrets_broker source. The socket path and an optional call-function override
  are read from the crane application environment.
  - vendor_call/4: sends a chat-style request with optional generation settings
  - vendor_models/2: requests the list of available models for a profile
  - telegram_send/3, telegram_upload/4, telegram_file/2: relay messaging and file operations
    through the broker
  - configured?/0: reports whether a socket path is set
  """

  require Logger
  @token_env "CRANE_SECRETS_BROKER_TOKEN"

  @connect_timeout 5_000
  @default_timeout_ms 300_000
  @recv_grace_ms 30_000
  @discovery_timeout_ms 30_000

  @type response :: {:ok, non_neg_integer(), binary()} | {:error, term()}

  @spec vendor_call(atom() | String.t(), String.t(), [map()], keyword()) :: response()
  def vendor_call(profile_id, model, messages, opts \\ [])
      when is_list(messages) and messages != [] do
    params =
      %{
        "profile" => to_string(profile_id),
        "model" => model,
        "messages" => messages,
        "timeout_ms" => Keyword.get(opts, :timeout_ms, @default_timeout_ms)
      }
      |> put_optional("max_tokens", Keyword.get(opts, :max_tokens))
      |> put_optional("temperature", Keyword.get(opts, :temperature))
      |> put_optional("response_format", Keyword.get(opts, :response_format))
      |> put_optional("reasoning_effort", Keyword.get(opts, :reasoning_effort))
      |> put_optional("system", Keyword.get(opts, :system))
      |> put_optional("cache_control", Keyword.get(opts, :cache_control))

    call("vendor_call", params)
  end

  @spec telegram_send(String.t(), map(), keyword()) :: response()
  def telegram_send(method, args, opts \\ []) when is_binary(method) and is_map(args) do
    call("telegram_send", %{
      "method" => method,
      "args" => args,
      "timeout_ms" => Keyword.get(opts, :timeout_ms, 30_000)
    })
  end

  @spec telegram_upload(String.t(), map(), [map()], keyword()) :: response()
  def telegram_upload(method, fields, files, opts \\ [])
      when is_binary(method) and is_map(fields) and is_list(files) and files != [] do
    call("telegram_upload", %{
      "method" => method,
      "fields" => fields,
      "files" => files,
      "timeout_ms" => Keyword.get(opts, :timeout_ms, 120_000)
    })
  end

  @spec telegram_file(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def telegram_file(file_path, opts \\ []) when is_binary(file_path) do
    call_full("telegram_file", %{
      "file_path" => file_path,
      "timeout_ms" => Keyword.get(opts, :timeout_ms, 60_000)
    })
  end

  @spec vendor_models(atom() | String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def vendor_models(profile_id, opts \\ []) do
    call_full("vendor_models", %{
      "profile" => to_string(profile_id),
      "timeout_ms" => Keyword.get(opts, :timeout_ms, @discovery_timeout_ms)
    })
  end

  @spec configured?() :: boolean()
  def configured?, do: is_binary(socket_path()) and socket_path() != ""

  defp call(verb, params), do: dispatch(verb, params, &decode_status_body/1)
  defp call_full(verb, params), do: dispatch(verb, params, &decode_result/1)

  defp dispatch(verb, params, decoder) do
    result =
      case Application.get_env(:crane, :secrets_broker_call_fn) do
        nil -> default_call(verb, params, decoder)
        call_fn when is_function(call_fn, 2) -> call_fn.(verb, params)
      end

    case result do
      {:error, {:broker_error, kind, message}} ->
        Crane.Connectors.ErrorLog.record(
          "secrets_broker",
          "broker_#{kind}",
          message,
          error_meta(verb, params)
        )

      {:error, {tag, detail}} when is_atom(tag) ->
        Crane.Connectors.ErrorLog.record(
          "secrets_broker",
          Atom.to_string(tag),
          detail,
          error_meta(verb, params)
        )

      _ ->
        :ok
    end

    result
  end

  @meta_params ~w(method profile model)

  defp error_meta(verb, params) do
    Enum.reduce(@meta_params, %{verb: verb}, fn key, meta ->
      case Map.get(params, key) do
        value when is_binary(value) -> Map.put(meta, key, value)
        _ -> meta
      end
    end)
  end

  defp default_call(verb, params, decoder) do
    case socket_path() do
      path when is_binary(path) and path != "" -> do_call(path, verb, params, decoder)
      _ -> {:error, :broker_not_configured}
    end
  end

  defp do_call(path, verb, params, decoder) do
    request =
      %{
        "id" => Integer.to_string(:erlang.unique_integer([:positive, :monotonic])),
        "verb" => verb,
        "params" => params
      }
      |> put_token()

    recv_timeout = Map.get(params, "timeout_ms", @default_timeout_ms) + @recv_grace_ms

    with {:ok, sock} <- connect(path),
         :ok <- send_frame(sock, request, recv_timeout),
         {:ok, reply} <- recv_frame(sock, recv_timeout) do
      :gen_tcp.close(sock)
      decoder.(reply)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp connect(path) do
    case :gen_tcp.connect(
           {:local, path},
           0,
           [:binary, active: false, packet: 4],
           @connect_timeout
         ) do
      {:ok, sock} -> {:ok, sock}
      {:error, reason} -> {:error, {:broker_unreachable, reason}}
    end
  end

  defp send_frame(sock, request, _timeout) do
    case :gen_tcp.send(sock, Jason.encode!(request)) do
      :ok ->
        :ok

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:error, {:broker_send_failed, reason}}
    end
  end

  defp recv_frame(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        {:ok, data}

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:error, {:broker_recv_failed, reason}}
    end
  end

  defp decode_status_body(raw) do
    decode(raw, fn
      %{"status" => status, "body" => body} -> {:ok, status, body}
      other -> {:error, {:broker_malformed_reply, inspect(other)}}
    end)
  end

  defp decode_result(raw), do: decode(raw, &{:ok, &1})

  defp decode(raw, on_result) do
    case Jason.decode(raw) do
      {:ok, %{"ok" => true, "result" => result}} ->
        on_result.(result)

      {:ok, %{"ok" => false, "error" => %{"kind" => kind, "message" => message}}} ->
        {:error, {:broker_error, kind, message}}

      {:ok, other} ->
        {:error, {:broker_malformed_reply, inspect(other)}}

      {:error, reason} ->
        {:error, {:broker_undecodable_reply, inspect(reason)}}
    end
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp put_token(request) do
    case System.get_env(@token_env) do
      token when is_binary(token) and token != "" -> Map.put(request, "token", token)
      _ -> request
    end
  end

  defp socket_path, do: Application.get_env(:crane, :secrets_broker_socket)
end
