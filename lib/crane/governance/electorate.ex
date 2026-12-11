# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Electorate do
  @moduledoc """
  Compares the roster frozen in a pipeline's scope descriptor with the live membership of its
  electorate. Live members come from a caller-supplied :live_members option or from a named
  resolver registered under the :electorate_resolvers application config, and resolver
  failures are captured rather than raised. Results are :not_applicable, :in_sync,
  {:unresolvable, reason}, or {:drift, details} listing joined and departed members. The
  module also builds the event payload for drift and a signature for comparing drift events.

  - check/2 returns the comparison result for a pipeline, scope, or descriptor.
  - resolver_name/1 reads the descriptor's resolver key, defaulting to plane_members when a
    plane is present.
  - resolvers/0 returns the configured resolver registry.
  - misconfigured?/2 classifies unresolvable reasons.
  - event_payload/3 builds the string-keyed map for a drift event.
  """

  require Logger

  alias Crane.Governance.Pipeline

  @default_resolver "plane_members"

  @type membership :: [term()]
  @type drift :: %{
          joined: [term()],
          departed: [term()],
          frozen: membership(),
          live: membership(),
          resolver: String.t(),
          plane: term()
        }
  @type result ::
          :not_applicable
          | :in_sync
          | {:unresolvable, term()}
          | {:drift, drift()}

  @spec check(Pipeline.t() | map(), keyword()) :: result()
  def check(pipeline_or_scope, opts \\ [])

  def check(%Pipeline{scope: scope}, opts), do: check(scope, opts)

  def check(%{descriptor: descriptor}, opts), do: check_descriptor(descriptor, opts)
  def check(%{"roster" => _} = descriptor, opts), do: check_descriptor(descriptor, opts)

  def check(_other, _opts), do: :not_applicable

  defp check_descriptor(%{"roster" => frozen} = descriptor, opts) when is_list(frozen) do
    case resolve(descriptor, opts) do
      {:ok, live, resolver} -> compare(frozen, live, resolver, descriptor)
      {:error, reason} -> {:unresolvable, reason}
    end
  end

  defp check_descriptor(_descriptor, _opts), do: :not_applicable

  defp compare(frozen, live, resolver, descriptor) do
    frozen_set = MapSet.new(frozen)
    live_set = MapSet.new(live)

    if MapSet.equal?(frozen_set, live_set) do
      :in_sync
    else
      {:drift,
       %{
         joined: live_set |> MapSet.difference(frozen_set) |> Enum.to_list(),
         departed: frozen_set |> MapSet.difference(live_set) |> Enum.to_list(),
         frozen: Enum.to_list(frozen_set),
         live: Enum.to_list(live_set),
         resolver: resolver,
         plane: descriptor["plane"]
       }}
    end
  end

  defp resolve(descriptor, opts) do
    resolver = resolver_name(descriptor)

    case Keyword.fetch(opts, :live_members) do
      {:ok, live} when is_list(live) ->
        {:ok, live, "caller"}

      {:ok, other} ->
        {:error, {:bad_resolver_result, other}}

      :error ->
        invoke(resolver, descriptor, opts)
    end
  end

  defp invoke(nil, _descriptor, _opts), do: {:error, :no_resolver}

  defp invoke(resolver, descriptor, opts) do
    registry = Keyword.get_lazy(opts, :resolvers, &resolvers/0)

    case Map.fetch(registry, resolver) do
      :error ->
        {:error, :no_resolver}

      {:ok, fun} ->
        case safe_apply(fun, descriptor) do
          {:returned, {:ok, live}} when is_list(live) -> {:ok, live, resolver}
          {:returned, {:error, reason}} -> {:error, {:resolver_error, reason}}
          {:returned, other} -> {:error, {:bad_resolver_result, other}}
          {:raised, reason} -> {:error, {:resolver_raised, reason}}
        end
    end
  end

  defp safe_apply(fun, descriptor) do
    try do
      case fun do
        f when is_function(f, 1) -> {:returned, f.(descriptor)}
        {mod, name} -> {:returned, apply(mod, name, [descriptor])}
        {mod, name, extra} -> {:returned, apply(mod, name, [descriptor | extra])}
        other -> {:raised, "not a resolver: #{inspect(other)}"}
      end
    rescue
      e -> {:raised, Exception.message(e)}
    catch
      kind, value -> {:raised, "#{kind}: #{inspect(value)}"}
    end
  end

  @spec resolver_name(map()) :: String.t() | nil
  def resolver_name(%{"resolver" => name}) when is_binary(name), do: name
  def resolver_name(%{"plane" => _}), do: @default_resolver
  def resolver_name(_), do: nil

  @spec resolvers() :: map()
  def resolvers, do: Application.get_env(:crane, :electorate_resolvers, %{})

  @spec misconfigured?(map(), term()) :: boolean()
  def misconfigured?(descriptor, :no_resolver), do: is_map_key(descriptor, "resolver")
  def misconfigured?(_descriptor, _reason), do: true

  @spec signature(drift()) :: term()
  def signature(%{joined: joined, departed: departed}),
    do: {Enum.sort(joined), Enum.sort(departed)}

  @spec event_payload(String.t(), drift(), keyword()) :: map()
  def event_payload(pipeline_id, %{} = drift, extra \\ []) do
    extra
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.merge(%{
      "id" => pipeline_id,
      "plane" => drift.plane,
      "resolver" => drift.resolver,
      "joined" => drift.joined,
      "departed" => drift.departed,
      "frozen_size" => length(drift.frozen),
      "live_size" => length(drift.live)
    })
  end
end
