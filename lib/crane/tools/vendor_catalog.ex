# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.VendorCatalog do
  @moduledoc """
  Read-only tool that lists the models a configured vendor profile offers, based on the last
  stored catalogue digest. It never refreshes the catalogue or contacts the vendor. Each model
  is classified as approved, catalog-only or unregistered, and the result includes listed and
  shown counts, a stale flag and a rendered text document. The module owns profile resolution,
  status and substring filtering, and the error messages returned when no profile is
  configured, the catalogue has not been fetched yet, or it is unavailable.
  - profile: selects a vendor profile and may be omitted when exactly one is configured
  - only: restricts results to approved, catalog or unregistered models
  - match: keeps models whose id contains the given substring, compared case-insensitively
  """

  @behaviour Crane.Tool

  alias Crane.Vendor.Catalog

  @statuses ~w(approved catalog unregistered)

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:vendor_catalog_read],
      note:
        "read-only: the last stored vendor catalogue; never refreshes, never contacts the vendor"
    )
  end

  @impl true
  def describe do
    %{
      name: "vendor_catalog",
      capabilities: ["vendor-catalog", "model-discovery"],
      description:
        "List the models a vendor offers today, each marked approved, catalog-only or " <>
          "unregistered, with context length and capabilities. For deciding which model to " <>
          "use or propose — calling an unregistered one needs a mandate.",
      params: [
        %{
          name: "profile",
          type: "string",
          required: false,
          description: "vendor profile, e.g. primary",
          default: nil
        },
        %{
          name: "only",
          type: "string",
          required: false,
          description: "approved|catalog|unregistered",
          default: nil
        },
        %{
          name: "match",
          type: "string",
          required: false,
          description: "substring of the model id",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with {:ok, profile} <- resolve_profile(params["profile"]),
         {:ok, only} <- parse_only(params["only"]),
         {:ok, digest} <- fetch_digest(profile) do
      match = normalize_match(params["match"])
      shown = Enum.filter(digest.models, &(keep_status?(&1, only) and keep_match?(&1, match)))

      {:ok,
       %{
         profile: to_string(profile),
         listed_count: digest.listed_count,
         shown_count: length(shown),
         filter: filter_label(only, match),
         stale: digest.stale?,
         document:
           Catalog.to_text(%{digest | models: shown}) <> filter_note(digest, shown, only, match)
       }}
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map"}

  defp resolve_profile(requested) do
    profiles = Catalog.discoverable_profiles()

    case {blank?(requested), profiles} do
      {_, []} ->
        {:error, :execution,
         "no broker-managed vendor profile is configured on this node, so there is no catalogue to read"}

      {true, [only]} ->
        {:ok, only}

      {true, many} ->
        {:error, :schema,
         "several vendor profiles exist; pass 'profile' as one of: #{names(many)}"}

      {false, _} ->
        wanted = requested |> String.trim() |> String.downcase()

        case Enum.find(profiles, &(to_string(&1) == wanted)) do
          nil ->
            {:error, :schema, "unknown vendor profile '#{requested}'; known: #{names(profiles)}"}

          profile ->
            {:ok, profile}
        end
    end
  end

  defp parse_only(v) do
    cond do
      blank?(v) -> {:ok, nil}
      (s = v |> String.trim() |> String.downcase()) in @statuses -> {:ok, s}
      true -> {:error, :schema, "'only' must be one of: #{Enum.join(@statuses, ", ")}"}
    end
  end

  defp fetch_digest(profile) do
    case Catalog.digest(profile) do
      {:ok, d} ->
        {:ok, d}

      {:error, :never_fetched} ->
        {:error, :execution,
         "the #{profile} catalogue has not been fetched yet on this node (it refreshes on a timer). " <>
           "This is 'not yet known', NOT 'the vendor offers nothing' — do not conclude a model is absent."}

      {:error, reason} ->
        {:error, :execution, "the #{profile} catalogue is unavailable: #{inspect(reason)}"}
    end
  rescue
    _ -> {:error, :execution, "the vendor catalogue is unavailable"}
  catch
    :exit, _ -> {:error, :execution, "the vendor catalogue is unavailable"}
  end

  defp keep_status?(_m, nil), do: true
  defp keep_status?(m, "approved"), do: m.approved? == true
  defp keep_status?(m, "catalog"), do: m.registry_status == :catalog and m.approved? != true
  defp keep_status?(m, "unregistered"), do: m.registry_status == :unregistered

  defp keep_match?(_m, nil), do: true
  defp keep_match?(m, match), do: String.contains?(String.downcase(m.id), match)

  defp normalize_match(v) do
    if blank?(v), do: nil, else: v |> String.trim() |> String.downcase()
  end

  defp filter_label(nil, nil), do: nil
  defp filter_label(only, match), do: %{only: only, match: match}

  defp filter_note(_d, _shown, nil, nil), do: ""

  defp filter_note(d, shown, only, match) do
    "\nFILTERED VIEW: #{length(shown)} of #{d.listed_count} listed models shown " <>
      "(only: #{only || "any"}, match: #{match || "any"}). The governance counts above are for the whole catalogue.\n"
  end

  defp names(profiles), do: Enum.map_join(profiles, ", ", &to_string/1)

  defp blank?(v), do: not is_binary(v) or String.trim(v) == ""
end
