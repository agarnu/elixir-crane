# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.SubClaim do
  @moduledoc """
  Normalizes and validates the sub-claims attached to an improvement topic. Each claim becomes
  a map with an id, text, status, kind, referents, and an optional instrument. Claims are
  either checkable (verified against named referents) or guidance (not checkable). An explicit
  kind is kept; otherwise the kind is inferred from referents, KEEP/DISCARD rule wording, and
  whether the topic is a record topic. The module also checks claim lists for duplicate ids
  and missing checkable claims, and renders or scopes them for display.
  - normalize/2: coerces raw claims (maps or strings) into the normalized map shape
  - validate/3: returns :ok or an error tuple for duplicate ids or unreferenced checkable
    claims
  - record_topic?/1: tells whether a topic is audit-sourced or cites job or cerr record ids
  - render/1: formats one claim as a summary line noting missing referents and instrument
    hints
  """

  require Logger

  alias Crane.Improvement.CycleGrounding

  @kinds ~w(checkable guidance)
  @guidance_marker " || "
  @rule_re ~r/\b(?:KEEP|DISCARD)\b\s+(?:only\s+)?if\b|\bif\b[^.\n]{0,80}\b(?:KEEP|DISCARD)\b/i
  @record_id_re ~r/\b(job-\d+-[0-9a-f]{4,}|cerr-[0-9a-f]{6,})\b/

  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @spec normalize([term()], map()) :: [map()]
  def normalize(claims, topic \\ %{})

  def normalize(claims, topic) when is_list(claims) do
    maps =
      claims
      |> Enum.with_index(1)
      |> Enum.flat_map(fn
        {%{} = c, _} -> [stringify(c)]
        {s, i} when is_binary(s) and s != "" -> [%{"id" => "c-#{i}", "text" => s}]
        _ -> []
      end)

    record? = record_topic?(Map.put(topic, "sub_claims", maps))
    Enum.map(maps, &normalize_one(&1, record?))
  end

  def normalize(_, _), do: []

  defp normalize_one(c, record?) do
    text = to_string(c["text"] || c["claim"] || "")

    explicit =
      for r <- List.wrap(c["referents"]), is_binary(r), String.trim(r) != "", do: String.trim(r)

    refs = Enum.uniq(explicit ++ CycleGrounding.referents_in(text))

    kind =
      case c["kind"] do
        k when k in @kinds -> k
        _ -> infer_kind(text, explicit, record?)
      end

    c
    |> Map.put("id", to_string(c["id"] || "?"))
    |> Map.put("text", text)
    |> Map.put_new("status", "open")
    |> Map.put("kind", kind)
    |> Map.put("referents", refs)
    |> Map.put("instrument", instrument_of(c["instrument"]))
  end

  defp stringify(c), do: Map.new(c, fn {k, v} -> {to_string(k), v} end)

  defp instrument_of(i) when is_binary(i) and i != "", do: i
  defp instrument_of(_), do: nil

  defp infer_kind(text, explicit, record?) do
    own = text |> String.split(@guidance_marker, parts: 2) |> hd()

    cond do
      explicit != [] -> "checkable"
      CycleGrounding.referents_in(own) != [] -> "checkable"
      Regex.match?(@rule_re, own) -> "checkable"
      not record? -> "checkable"
      true -> "guidance"
    end
  end

  @spec validate([map()], map(), boolean()) :: :ok | {:error, term()}
  def validate(claims, topic, explicit?) when is_list(claims) do
    ids = Enum.map(claims, & &1["id"])
    record? = record_topic?(Map.put(topic, "sub_claims", claims))
    unreferenced = Enum.find(checkables(claims), &(&1["referents"] == []))

    cond do
      length(Enum.uniq(ids)) != length(ids) ->
        {:error, {:duplicate_claim_id, Enum.uniq(ids -- Enum.uniq(ids))}}

      record? and explicit? and claims != [] and checkables(claims) == [] ->
        {:error, :no_checkable_claim}

      record? and explicit? and unreferenced != nil ->
        {:error, {:claim_without_referents, unreferenced["id"]}}

      true ->
        :ok
    end
  end

  @spec shape_warning([map()], map()) :: String.t() | nil
  def shape_warning(claims, topic) when is_list(claims) do
    if claims != [] and record_topic?(Map.put(topic, "sub_claims", claims)) and
         checkables(claims) == [],
       do: "no_checkable_claim",
       else: nil
  end

  @spec explicit?([term()]) :: boolean()
  def explicit?(claims) when is_list(claims),
    do: Enum.any?(claims, fn c -> is_map(c) and (c["kind"] || c[:kind]) in @kinds end)

  def explicit?(_), do: false

  @doc false
  def checkable?(%{"kind" => "guidance"}), do: false
  def checkable?(%{}), do: true
  def checkable?(_), do: false

  @spec checkables([map()]) :: [map()]
  def checkables(claims) when is_list(claims), do: Enum.filter(claims, &checkable?/1)

  @spec guidance([map()]) :: [map()]
  def guidance(claims) when is_list(claims), do: Enum.reject(claims, &checkable?/1)

  @spec record_topic?(map()) :: boolean()
  def record_topic?(topic) when is_map(topic) do
    text =
      to_string(topic["title"] || topic[:title]) <>
        "\n" <>
        Enum.map_join(List.wrap(topic["sub_claims"] || topic[:sub_claims]), "\n", fn
          %{} = c -> to_string(c["text"] || c[:text])
          s when is_binary(s) -> s
          _ -> ""
        end)

    String.contains?(to_string(topic["source"] || topic[:source]), "audit") or
      Regex.match?(@record_id_re, text)
  end

  def record_topic?(_), do: false

  @spec render(map()) :: String.t()
  def render(%{} = c) do
    text = to_string(c["text"] || "")
    base = "- #{c["id"] || "?"}: #{c["status"] || "open"}"
    base = if text != "", do: base <> " — " <> text, else: base
    down = String.downcase(text)

    missing = Enum.reject(List.wrap(c["referents"]), &String.contains?(down, String.downcase(&1)))
    records = if missing == [], do: "", else: " Records: " <> Enum.join(missing, ", ") <> "."

    instrument =
      case c["instrument"] do
        i when is_binary(i) and i != "" ->
          if String.contains?(down, String.downcase(i)), do: "", else: " Read with: #{i}."

        _ ->
          ""
      end

    base <> records <> instrument
  end

  @spec scope_referents([map()]) :: %{String.t() => [String.t()]}
  def scope_referents(claims) when is_list(claims) do
    for %{"id" => id, "referents" => refs} = c <- claims,
        checkable?(c),
        is_list(refs) and refs != [],
        into: %{},
        do: {id, Enum.map(refs, &String.downcase/1)}
  end
end
