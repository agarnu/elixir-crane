# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Redact do
  @moduledoc """
  Redacts secrets from text and structured data before they are stored or shown. It collects
  known secret values from environment variables whose names look sensitive, along with
  passwords embedded in URLs, and replaces those values wherever they appear. Free text is
  also scrubbed for URL userinfo passwords, JWTs, and tokens with recognizable prefixes or
  long mixed alphanumeric segments. Maps, lists, tuples, and structs are walked so that values
  stored under secret-like keys are replaced with a fixed marker. Variables whose names end in
  location-style suffixes such as path, directory, or port are excluded from the secret set.
  - known_secrets/1 lists secret values from an environment map, longest first.
  - scrub/2 returns the scrubbed text and the number of replacements made.
  - term/1 redacts secret-keyed values in nested data.
  - secret_token?/1 reports whether a single token looks like a credential.
  - marker/0 returns the replacement string.
  """

  @marker "[redacted]"
  @secret_env ~r/(token|secret|passw|cookie|credential|(^|[_-])key($|[_-])|authorization|bearer)/i
  @secret_key ~r/(token|secret|passw|cookie|credential|api[_-]?key|private[_-]?key|authorization|bearer|userinfo)/i
  @not_a_value ~r/_(PATH|DIR|FILE|SOCKET|SOCK|PROFILES?|ENABLED|MODE|HOST|PORT|IDS?|NAMES?|TTL|URL|URI|SOURCE)$/i
  @prefixes ~w(sk- sk_ pk_ rk_ ghp_ gho_ ghs_ github_pat_ xoxb- xoxp- xoxa- AKIA hf_ eyJ)
  @token ~r/[A-Za-z0-9+\/=_\-]+/
  @userinfo ~r/([a-z][a-z0-9+.\-]*:\/\/[^\/\s:@]+):(?!\[redacted\]@)[^\/\s@]+@/i
  @jwt ~r/eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}/
  @min_exact 6
  @long_segment 20

  def marker, do: @marker

  @spec known_secrets(map()) :: [String.t()]
  def known_secrets(env \\ System.get_env()) do
    named =
      for {k, v} <- env,
          is_binary(v),
          Regex.match?(@secret_env, k),
          not Regex.match?(@not_a_value, k),
          part <- split_list(v),
          do: part

    in_urls =
      for {_k, v} <- env, is_binary(v), pw <- url_passwords(v), do: pw

    (named ++ in_urls)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(String.length(&1) >= @min_exact))
    |> Enum.uniq()
    |> Enum.sort_by(&(-String.length(&1)))
  end

  defp split_list(v), do: [v | String.split(v, [",", ";", " "], trim: true)]

  defp url_passwords(v) do
    Regex.scan(~r/[a-z][a-z0-9+.\-]*:\/\/[^\/\s:@]+:([^\/\s@]+)@/i, v)
    |> Enum.map(fn [_, pw] -> URI.decode(pw) end)
    |> Enum.flat_map(fn pw -> [pw, URI.encode_www_form(pw)] end)
    |> Enum.uniq()
  end

  @spec scrub(String.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  def scrub(text, secrets \\ known_secrets()) when is_binary(text) do
    {text, n1} = scrub_exact(text, secrets)
    {text, n2} = scrub_userinfo(text)
    {text, n4} = scrub_jwt(text)
    {text, n3} = scrub_tokens(text)
    {text, n1 + n2 + n3 + n4}
  end

  defp scrub_exact(text, secrets) do
    Enum.reduce(secrets, {text, 0}, fn secret, {acc, n} ->
      parts = String.split(acc, secret)

      case length(parts) - 1 do
        0 -> {acc, n}
        hits -> {Enum.join(parts, @marker), n + hits}
      end
    end)
  end

  defp scrub_userinfo(text) do
    hits = length(Regex.scan(@userinfo, text))
    {Regex.replace(@userinfo, text, "\\1:#{@marker}@"), hits}
  end

  defp scrub_jwt(text) do
    hits = length(Regex.scan(@jwt, text))
    {Regex.replace(@jwt, text, @marker), hits}
  end

  defp scrub_tokens(text) do
    hits = @token |> Regex.scan(text) |> Enum.count(fn [token] -> secret_token?(token) end)

    {Regex.replace(@token, text, fn token -> if secret_token?(token), do: @marker, else: token end),
     hits}
  end

  @spec secret_token?(String.t()) :: boolean()
  def secret_token?(token) when is_binary(token) do
    cond do
      token == @marker ->
        false

      byte_size(token) < 16 ->
        false

      Enum.any?(@prefixes, &String.starts_with?(token, &1)) and byte_size(token) >= 20 and
          Enum.any?(String.split(token, ["_", "-"]), &(byte_size(&1) >= 16)) ->
        true

      true ->
        Enum.any?(String.split(token, ["_", "-", "/"]), &long_mixed_segment?/1)
    end
  end

  defp long_mixed_segment?(seg) do
    byte_size(seg) >= @long_segment and Regex.match?(~r/[0-9]/, seg) and
      Regex.match?(~r/[A-Za-z]/, seg)
  end

  @spec term(term()) :: term()
  def term(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} -> {k, under(k, v)} end)
  end

  def term(%mod{} = value) when mod in [DateTime, NaiveDateTime, Date, Time, Version, Regex],
    do: value

  def term(%_{} = struct), do: struct |> Map.from_struct() |> term()

  def term(list) when is_list(list), do: Enum.map(list, &term/1)
  def term({k, v}) when is_atom(k) or is_binary(k), do: {k, under(k, v)}

  def term(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&term/1) |> List.to_tuple()

  def term(other), do: other

  defp under(key, value) do
    cond do
      not secret_key?(key) ->
        term(value)

      is_binary(value) ->
        @marker

      is_list(value) and value != [] and Enum.all?(value, &is_binary/1) ->
        Enum.map(value, fn _ -> @marker end)

      true ->
        term(value)
    end
  end

  defp secret_key?(k) when is_atom(k), do: secret_key?(Atom.to_string(k))
  defp secret_key?(k) when is_binary(k), do: Regex.match?(@secret_key, k)
  defp secret_key?(_), do: false
end
