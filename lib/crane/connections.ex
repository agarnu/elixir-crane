# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Connections do
  @moduledoc """
  This module defines connections between peers as directed arcs, each pairing a function type
  with a scope. The function types are delegate, evaluate, maintain, consult, and notify, and
  a scope must match a lowercase identifier grammar of letters, digits, underscores, and
  hyphens. It converts between a map of peer names to arcs and a compact comma-separated
  string encoding, discarding malformed tokens and duplicates. It also adds, removes, and
  checks arcs in a decoded map. It derives pending connection proposals from a list of events,
  where accepted, declined, or withdrawn events clear a proposal. Delegate, evaluate, and
  maintain are the function types that oblige their target.
  """

  @function_types ~w(delegate evaluate maintain consult notify)
  @obliging_types ~w(delegate evaluate maintain)
  @scope_grammar ~r/^[a-z0-9][a-z0-9_-]*$/

  @type function_type :: String.t()

  @type scope :: String.t()

  @type arc :: {function_type(), scope()}

  @type decoded :: %{optional(String.t()) => [arc()]}

  @type encoded :: %{optional(String.t()) => String.t()}

  @spec function_types() :: [function_type()]
  def function_types, do: @function_types

  @spec valid_function?(term()) :: boolean()
  def valid_function?(function), do: is_binary(function) and function in @function_types

  @spec valid_scope?(term()) :: boolean()
  def valid_scope?(scope), do: is_binary(scope) and Regex.match?(@scope_grammar, scope)

  @spec obliges_target?(function_type()) :: boolean()
  def obliges_target?(function), do: function in @obliging_types

  @spec decode(term()) :: decoded()
  def decode(nil), do: %{}

  def decode(map) when is_map(map) do
    map
    |> Enum.reduce(%{}, fn {peer, value}, acc ->
      arcs =
        value
        |> split_tokens()
        |> Enum.map(&parse_token/1)
        |> Enum.filter(&valid_arc?/1)
        |> Enum.sort()
        |> Enum.uniq()

      if is_binary(peer) and arcs != [], do: Map.put(acc, peer, arcs), else: acc
    end)
  end

  def decode(_other), do: %{}

  @spec encode(decoded()) :: encoded()
  def encode(decoded) when is_map(decoded) do
    decoded
    |> Enum.reduce(%{}, fn {peer, arcs}, acc ->
      arcs = arcs |> Enum.filter(&valid_arc?/1) |> Enum.sort() |> Enum.uniq()

      if arcs == [] do
        acc
      else
        Map.put(acc, peer, Enum.map_join(arcs, ",", fn {f, s} -> "#{f}=#{s}" end))
      end
    end)
  end

  @spec put_arc(decoded(), String.t(), function_type(), scope()) :: decoded()
  def put_arc(decoded, peer, function, scope) do
    Map.update(decoded, peer, [{function, scope}], fn existing ->
      [{function, scope} | existing] |> Enum.sort() |> Enum.uniq()
    end)
  end

  @spec delete_arc(decoded(), String.t(), function_type(), scope()) :: decoded()
  def delete_arc(decoded, peer, function, scope) do
    case Map.get(decoded, peer) do
      nil ->
        decoded

      arcs ->
        case List.delete(arcs, {function, scope}) do
          [] -> Map.delete(decoded, peer)
          rest -> Map.put(decoded, peer, rest)
        end
    end
  end

  @spec has_arc?(decoded(), String.t(), function_type(), scope()) :: boolean()
  def has_arc?(decoded, peer, function, scope),
    do: {function, scope} in Map.get(decoded, peer, [])

  @spec proposal_state_from_events([map()]) ::
          %{optional({String.t(), String.t(), String.t(), String.t()}) => map()}
  def proposal_state_from_events(events) when is_list(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn event, acc ->
      payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
      type = Map.get(event, :type) || Map.get(event, "type")

      from = payload_field(payload, :from)
      to = payload_field(payload, :to)
      function = payload_field(payload, :function)
      scope = payload_field(payload, :scope)

      cond do
        not (is_binary(from) and is_binary(to) and valid_function?(function) and
                 valid_scope?(scope)) ->
          acc

        type == "connection_proposed" ->
          Map.put(acc, {from, to, function, scope}, payload)

        type in ~w(connection_accepted connection_declined connection_withdrawn) ->
          Map.delete(acc, {from, to, function, scope})

        true ->
          acc
      end
    end)
  end

  defp payload_field(payload, key),
    do: Map.get(payload, Atom.to_string(key)) || Map.get(payload, key)

  defp valid_arc?({function, scope}), do: valid_function?(function) and valid_scope?(scope)
  defp valid_arc?(_other), do: false

  defp parse_token(token) when is_binary(token) do
    case String.split(token, "=", parts: 2) do
      [function, scope] -> {String.trim(function), String.trim(scope)}
      _ -> :invalid
    end
  end

  defp parse_token(_other), do: :invalid

  defp split_tokens(value) when is_binary(value) do
    value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp split_tokens(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  defp split_tokens(_other), do: []
end
