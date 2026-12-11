# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.JsonSafe do
  @moduledoc """
  Produces JSON-encodable versions of arbitrary Elixir terms. It first tries a plain Jason
  encode and only rewrites the term when that fails: invalid UTF-8 binaries become a note with
  their byte size and leading bytes, structs become maps tagged with their module name, tuples
  become lists, and values that cannot be represented directly are inspected into strings.
  Encoding failures and exceptions are caught; encode!/1 never raises and instead returns a
  JSON error object holding the inspected reason and a truncated inspection of the original
  term.
  - sanitize/1 returns the sanitized term without encoding it.
  - encode/1 returns {:ok, json} or {:error, reason}.
  - encode!/1 always returns a JSON string.
  - ensure_encodable/1 returns the original term if it encodes, otherwise its sanitized form.
  - binary_note/1 formats the placeholder used for non-UTF-8 binaries.
  """
  @preview_bytes 8

  @spec sanitize(term()) :: term()
  def sanitize(term), do: do_sanitize(term)

  @spec encode(term()) :: {:ok, String.t()} | {:error, term()}
  def encode(term) do
    case safe_encode(term) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> safe_encode(sanitize(term))
    end
  end

  @spec encode!(term()) :: String.t()
  def encode!(term) do
    case encode(term) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Jason.encode!(%{
          json_safe_error: inspect(reason),
          inspected: String.slice(inspect(term, limit: 200, printable_limit: 2000), 0, 4000)
        })
    end
  end

  @spec ensure_encodable(term()) :: term()
  def ensure_encodable(term) do
    case safe_encode(term) do
      {:ok, _json} -> term
      {:error, _} -> sanitize(term)
    end
  end

  @spec binary_note(binary()) :: String.t()
  def binary_note(bin) when is_binary(bin) do
    preview =
      bin
      |> binary_part(0, min(byte_size(bin), @preview_bytes))
      |> :binary.bin_to_list()
      |> Enum.map_join(" ", &String.pad_leading(Integer.to_string(&1, 16), 2, "0"))

    "<<non-UTF8 binary: #{byte_size(bin)} bytes, starts #{preview}>>"
  end

  defp safe_encode(term) do
    case Jason.encode(term) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp do_sanitize(bin) when is_binary(bin) do
    if String.valid?(bin), do: Crane.BinaryDetach.binary(bin), else: binary_note(bin)
  end

  defp do_sanitize(term)
       when is_atom(term) or is_number(term),
       do: term

  defp do_sanitize(list) when is_list(list), do: Enum.map(list, &do_sanitize/1)

  defp do_sanitize(%mod{} = struct)
       when mod in [Date, DateTime, NaiveDateTime, Time, Decimal],
       do: struct

  defp do_sanitize(%mod{} = struct) do
    struct
    |> Map.from_struct()
    |> do_sanitize()
    |> Map.put("__struct__", inspect(mod))
  end

  defp do_sanitize(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {sanitize_key(k), do_sanitize(v)} end)
  end

  defp do_sanitize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> do_sanitize()

  defp do_sanitize(other), do: inspect(other)

  defp sanitize_key(k) when is_atom(k) or is_number(k), do: k

  defp sanitize_key(k) when is_binary(k) do
    if String.valid?(k), do: k, else: binary_note(k)
  end

  defp sanitize_key(k), do: inspect(k)
end
