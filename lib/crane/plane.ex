# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Plane do
  @moduledoc """
  Defines the Plane struct, a named grouping with an id, optional parent, lifecycle status,
  origin, purpose, and the overlay and bindings that attach it to other entities. It owns
  creating planes, loading them from JSON maps, and validating their contents. Overlays may
  only use the params, priors, and behavior keys, and only under a wildcard scope; keys that
  set agency, soul, tool, capability, or grant values are rejected. Bindings must name a known
  binding type and a non-empty ref, and dag_fragment bindings also carry a fragment.
  - new/1 builds a drafting plane and raises on an invalid origin, purpose, overlay, or
    binding.
  - from_json_map/1 loads a stored plane, logging and dropping an invalid overlay and skipping
    invalid bindings.
  - normalize_overlay/1 and normalize_binding/1 validate raw overlay and binding input.
  - statuses/0, valid_status?/1, and binding_types/0 list the allowed values.
  """

  require Logger

  @statuses [:drafting, :active, :dormant, :dissolved]
  @origins [:explicit, :seceded, :builtin, :group]
  @purposes [:standing, :temporary]
  @overlay_keys ~w(params priors behavior)
  @binding_types ~w(initiative dag_fragment actor capability plane)
  @forbidden_overlay_keys ~w(agency_level soul soul_md allow_tools grant_tools capabilities grants)

  @derive Jason.Encoder
  defstruct id: nil,
            name: nil,
            status: :drafting,
            parent_id: nil,
            origin: :explicit,
            origin_ref: nil,
            purpose: :standing,
            overlay: %{},
            bindings: [],
            created_at: nil,
            updated_at: nil

  @type status :: :drafting | :active | :dormant | :dissolved
  @type origin :: :explicit | :seceded | :builtin | :group
  @type purpose :: :standing | :temporary

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          status: status(),
          parent_id: String.t() | nil,
          origin: origin(),
          origin_ref: String.t() | nil,
          purpose: purpose(),
          overlay: map(),
          bindings: [map()],
          created_at: String.t(),
          updated_at: String.t()
        }

  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @spec valid_status?(term()) :: boolean()
  def valid_status?(status), do: status in @statuses

  @spec binding_types() :: [String.t()]
  def binding_types, do: @binding_types

  @spec new(map()) :: t()
  def new(attrs) when is_map(attrs) do
    now = Crane.Initiative.iso_now()

    overlay =
      case normalize_overlay(Map.get(attrs, :overlay, %{})) do
        {:ok, overlay} -> overlay
        {:error, reason} -> raise ArgumentError, "invalid plane overlay: #{inspect(reason)}"
      end

    bindings =
      Map.get(attrs, :bindings, [])
      |> Enum.map(fn binding ->
        case normalize_binding(binding) do
          {:ok, normalized} ->
            normalized

          {:error, reason} ->
            raise ArgumentError, "invalid plane binding (#{inspect(reason)}): #{inspect(binding)}"
        end
      end)

    %__MODULE__{
      id: Map.get(attrs, :id) || generate_id(),
      name: Map.fetch!(attrs, :name),
      status: :drafting,
      parent_id: Map.get(attrs, :parent_id),
      origin: normalize_origin(Map.get(attrs, :origin, :explicit)),
      origin_ref: Map.get(attrs, :origin_ref),
      purpose: normalize_purpose(Map.get(attrs, :purpose, :standing)),
      overlay: overlay,
      bindings: bindings,
      created_at: now,
      updated_at: now
    }
  end

  @spec from_json_map(map()) :: t()
  def from_json_map(map) when is_map(map) do
    overlay =
      case normalize_overlay(Map.get(map, "overlay", %{})) do
        {:ok, overlay} ->
          overlay

        {:error, reason} ->
          Logger.warning(
            "[plane] dropping invalid overlay on load for #{inspect(Map.get(map, "id"))}: #{inspect(reason)}"
          )

          %{}
      end

    bindings =
      Map.get(map, "bindings", [])
      |> Enum.flat_map(fn binding ->
        case normalize_binding(binding) do
          {:ok, normalized} -> [normalized]
          {:error, _reason} -> []
        end
      end)

    %__MODULE__{
      id: Map.get(map, "id"),
      name: Map.get(map, "name"),
      status: parse_status(Map.get(map, "status")),
      parent_id: Map.get(map, "parent_id"),
      origin: parse_origin(Map.get(map, "origin")),
      origin_ref: Map.get(map, "origin_ref"),
      purpose: parse_purpose(Map.get(map, "purpose")),
      overlay: overlay,
      bindings: bindings,
      created_at: Map.get(map, "created_at"),
      updated_at: Map.get(map, "updated_at")
    }
  end

  @spec normalize_overlay(map()) :: {:ok, map()} | {:error, term()}
  def normalize_overlay(overlay) when is_map(overlay) do
    Enum.reduce_while(overlay, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      key = to_string(key)

      cond do
        key not in @overlay_keys ->
          {:halt, {:error, {:unknown_overlay_key, key}}}

        not is_map(value) ->
          {:halt, {:error, {:overlay_value_not_a_map, key}}}

        true ->
          case normalize_overlay_scope(value) do
            {:ok, scoped} -> {:cont, {:ok, Map.put(acc, key, scoped)}}
            {:error, _} = error -> {:halt, error}
          end
      end
    end)
  end

  def normalize_overlay(_other), do: {:error, :overlay_not_a_map}

  defp normalize_overlay_scope(scope_map) do
    Enum.reduce_while(scope_map, {:ok, %{}}, fn {scope_key, settings}, {:ok, acc} ->
      scope_key = to_string(scope_key)

      cond do
        scope_key != "*" ->
          {:halt, {:error, {:actor_keyed_overlay, scope_key}}}

        not is_map(settings) ->
          {:halt, {:error, {:overlay_settings_not_a_map, scope_key}}}

        true ->
          case forbidden_key(settings) do
            nil ->
              normalized = Map.new(settings, fn {k, v} -> {to_string(k), v} end)
              {:cont, {:ok, Map.put(acc, scope_key, normalized)}}

            key ->
              {:halt, {:error, {:forbidden_overlay_key, key}}}
          end
      end
    end)
  end

  defp forbidden_key(settings) do
    Enum.find_value(settings, fn {k, _v} ->
      key = to_string(k)
      if key in @forbidden_overlay_keys, do: key
    end)
  end

  @spec normalize_binding(map()) :: {:ok, map()} | {:error, term()}
  def normalize_binding(binding) when is_map(binding) do
    type = fetch_binding_attr(binding, "type")
    ref = fetch_binding_attr(binding, "ref")
    type = if is_atom(type), do: to_string(type), else: type

    cond do
      type not in @binding_types ->
        {:error, {:unknown_binding_type, type}}

      not is_binary(ref) or ref == "" ->
        {:error, :missing_binding_ref}

      type == "dag_fragment" ->
        fragment = fetch_binding_attr(binding, "fragment") || "*"

        if is_binary(fragment) and fragment != "" do
          {:ok, %{"type" => type, "ref" => ref, "fragment" => fragment}}
        else
          {:error, :invalid_binding_fragment}
        end

      true ->
        {:ok, %{"type" => type, "ref" => ref}}
    end
  end

  def normalize_binding(_other), do: {:error, :binding_not_a_map}

  defp fetch_binding_attr(binding, key),
    do: Map.get(binding, key) || Map.get(binding, binding_atom_key(key))

  defp binding_atom_key("type"), do: :type
  defp binding_atom_key("ref"), do: :ref
  defp binding_atom_key("fragment"), do: :fragment

  defp generate_id, do: "plane-#{System.unique_integer([:positive, :monotonic])}"

  defp normalize_origin(origin) when origin in @origins, do: origin

  defp normalize_origin(other),
    do: raise(ArgumentError, "invalid plane origin: #{inspect(other)}")

  defp normalize_purpose(purpose) when purpose in @purposes, do: purpose

  defp normalize_purpose(other),
    do: raise(ArgumentError, "invalid plane purpose: #{inspect(other)}")

  @doc false
  @spec parse_status(term()) :: status()
  def parse_status("drafting"), do: :drafting
  def parse_status("active"), do: :active
  def parse_status("dormant"), do: :dormant
  def parse_status("dissolved"), do: :dissolved
  def parse_status(_other), do: :drafting

  @doc false
  @spec parse_origin(term()) :: origin()
  def parse_origin("explicit"), do: :explicit
  def parse_origin("seceded"), do: :seceded
  def parse_origin("builtin"), do: :builtin
  def parse_origin("group"), do: :group
  def parse_origin(_other), do: :explicit
  @doc false
  @spec parse_purpose(term()) :: purpose()
  def parse_purpose("temporary"), do: :temporary
  def parse_purpose(_other), do: :standing
end
