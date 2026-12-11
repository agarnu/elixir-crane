# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SourceCitation do
  @moduledoc """
  This module checks that quotes and identifiers in generated answers are supported by the
  source text they came from. It builds an index of labelled sources, with whitespace
  collapsed and documentation prose removed from a second copy, so matches can be classified
  as code or prose. It verifies that a quote appears in a source and reports whether it was
  found in code or only in prose, and it extracts module-qualified functions, module names,
  and atoms from an answer to list any that no source contains. It also formats the note text
  appended to answers whose support is prose-only, unverified, or names unconfirmed
  identifiers.

  - index/1 builds the labelled source index
  - verify/3 checks a quote and returns its label and :code or :doc provenance
  - unsupported_identifiers/2 lists identifiers in an answer that no source contains
  - code_note/2, prose_note/2, unverified_note/1, and unsupported_note/1 format caveat text
  """

  @default_min_quote_len 10

  @type labelled_source :: {String.t(), String.t()}

  @type index :: [{String.t(), String.t(), String.t()}]

  @type provenance :: :code | :doc

  @spec index([labelled_source()]) :: index()
  def index(sources) when is_list(sources) do
    Enum.map(sources, fn {label, src} ->
      {label, collapse_ws(src), src |> strip_prose() |> collapse_ws()}
    end)
  end

  @spec verify(index(), String.t(), pos_integer()) ::
          {:ok, String.t(), provenance()} | :error
  def verify(index, quote, min_len \\ @default_min_quote_len) when is_binary(quote) do
    nq = collapse_ws(quote)

    if String.length(nq) < min_len do
      :error
    else
      case Enum.find(index, fn {_label, whole, _code} -> String.contains?(whole, nq) end) do
        {label, _whole, code} ->
          {:ok, label, if(String.contains?(code, nq), do: :code, else: :doc)}

        nil ->
          :error
      end
    end
  end

  @spec code_note(String.t(), String.t()) :: String.t()
  def code_note(label, quote) do
    "\n\n(source, #{label}: `#{collapse_ws(quote)}`)"
  end

  @spec prose_note(String.t(), String.t()) :: String.t()
  def prose_note(label, quote) do
    "\n\n[note: the only supporting text I could find for this is " <>
      "documentation prose in #{label}, not implemented code — so this " <>
      "answer may be describing a mechanism that does not govern what " <>
      "you asked about. Treat it as unverified.]\n\n(prose, #{label}: " <>
      "`#{collapse_ws(quote)}`)"
  end

  @spec unverified_note(String.t()) :: String.t()
  def unverified_note(source_desc) do
    "\n\n[note: I could not verify the supporting quote against " <>
      "#{source_desc} — treat this answer with caution.]"
  end

  @mf_re ~r/(?:[A-Z][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*\.[a-z_][A-Za-z0-9_?!]*\/\d+/
  @mod_re ~r/[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+/
  @atom_re ~r/(?<![\w:.])(:[a-z_][A-Za-z0-9_?!]*)/

  @spec unsupported_identifiers(index(), String.t()) :: [String.t()]
  def unsupported_identifiers(index, answer) when is_binary(answer) do
    answer
    |> identifiers()
    |> Enum.reject(fn ident -> Enum.any?(index, &supported?(ident, &1)) end)
    |> Enum.map(&elem(&1, 1))
  end

  def unsupported_identifiers(_index, _answer), do: []

  @spec unsupported_note([String.t()]) :: String.t()
  def unsupported_note([]), do: ""

  def unsupported_note(idents) do
    "\n\n[note: this answer names " <>
      Enum.map_join(idents, ", ", &"`#{&1}`") <>
      ", which I cannot confirm against the source I answered from — those " <>
      "parts specifically may be invented even if the rest of the answer holds.]"
  end

  defp identifiers(answer) do
    tag = fn re, kind, capture ->
      re |> Regex.scan(answer) |> Enum.map(&{kind, Enum.at(&1, capture)})
    end

    (tag.(@mf_re, :mf, 0) ++ tag.(@mod_re, :mod, 0) ++ tag.(@atom_re, :atom, 1))
    |> Enum.uniq_by(&elem(&1, 1))
  end

  defp supported?({:mf, ident}, {_label, whole, _code}) do
    [qualified, _arity] = String.split(ident, "/", parts: 2)
    parts = String.split(qualified, ".")

    word?(whole, List.last(parts)) and
      module_present?(whole, parts |> Enum.drop(-1) |> Enum.join("."))
  end

  defp supported?({:mod, ident}, {_label, whole, _code}), do: module_present?(whole, ident)
  defp supported?({:atom, ident}, {_label, whole, _code}), do: word?(whole, ident)
  defp module_present?(_whole, ""), do: true

  defp module_present?(whole, alias_str) do
    word?(whole, alias_str) or word?(whole, alias_str |> String.split(".") |> List.last())
  end

  defp word?(haystack, needle) do
    Regex.match?(~r/(?<![A-Za-z0-9_.])#{Regex.escape(needle)}(?![A-Za-z0-9_])/, haystack)
  end

  @spec collapse_ws(String.t()) :: String.t()
  def collapse_ws(s), do: s |> String.replace(~r/\s+/, " ") |> String.trim()

  defp strip_prose(src) do
    src
    |> String.replace(~r/@(?:module)?doc\s+~?S?"""[\s\S]*?"""/, " ")
    |> String.replace(~r/@(?:module)?doc\s+false/, " ")
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
  end
end
