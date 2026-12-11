# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Plugs.NetworkOrigin do
  @moduledoc """
  Plug that limits the HTTP surface to clients whose remote IPv4 address falls inside a
  configured CIDR allowlist. Requests from other origins get a 404 JSON response, are halted,
  and are logged as warnings. The allowlist comes from the CRANE_TRUSTED_ORIGIN_CIDRS
  environment variable (default 127.0.0.0/8; an empty value disables the check) and is cached
  in persistent_term until reset_cache/0 is called. On first load, self_check/1 compares the
  host's non-loopback IPv4 addresses with the allowlist and logs errors or warnings if none
  match or if more than one is present. Non-IPv4 addresses are never denied.
  - call/2: refuses requests whose remote IP is outside the allowlist
  - denied?/1: reports whether an IP is outside the allowlist
  - configured_cidrs/1: parses the raw CIDR list and skips unparseable entries
  - self_check/1: checks the allowlist against the host's own interface addresses
  - reset_cache/0: clears the cached allowlist
  """

  @behaviour Plug

  import Bitwise, only: [&&&: 2, <<<: 2]
  import Plug.Conn
  require Logger

  @default_cidrs "127.0.0.0/8"
  @pt_key {__MODULE__, :cidrs}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if denied?(conn.remote_ip) do
      Logger.warning(
        "network_origin: refused #{conn.method} #{conn.request_path} from " <>
          "#{:inet.ntoa(conn.remote_ip)} (origin outside CRANE_TRUSTED_ORIGIN_CIDRS)"
      )

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(404, ~s({"error":"not found"}))
      |> halt()
    else
      conn
    end
  end

  def denied?({_, _, _, _} = ip) do
    case cidrs() do
      [] -> false
      list -> not Enum.any?(list, fn {net, mask} -> band(ip, mask) == net end)
    end
  end

  def denied?(_), do: false

  def reset_cache, do: :persistent_term.erase(@pt_key)

  @spec self_check([{tuple(), tuple()}]) ::
          :ok | {:renumbered, [tuple()]} | {:multi_homed, [tuple()]}
  def self_check(allowlist) do
    own = own_ipv4_addresses()

    cond do
      allowlist == [] or own == [] ->
        :ok

      not Enum.any?(own, fn ip ->
        Enum.any?(allowlist, fn {net, mask} -> band(ip, mask) == net end)
      end) ->
        Logger.error(
          "network_origin: NONE of crane's own addresses " <>
            "(#{format_ips(own)}) fall inside CRANE_TRUSTED_ORIGIN_CIDRS. " <>
            "Host-forwarded traffic is SNATed to crane's own address, so the " <>
            "API is about to 404 for the host too. Update the allowlist."
        )

        {:renumbered, own}

      length(own) > 1 ->
        Logger.warning(
          "network_origin: crane holds #{length(own)} non-loopback addresses " <>
            "(#{format_ips(own)}) — it is attached to more than one network. " <>
            "A second attachment exposes crane's unauthenticated HTTP surface to that " <>
            "network. Verify the extra attachment is intended."
        )

        {:multi_homed, own}

      true ->
        :ok
    end
  end

  defp own_ipv4_addresses do
    case :inet.getifaddrs() do
      {:ok, ifaces} ->
        for {_name, opts} <- ifaces,
            {:addr, {_, _, _, _} = ip} <- opts,
            ip != {127, 0, 0, 1},
            elem(ip, 0) != 127,
            do: ip

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("network_origin.own_ipv4_addresses", e)
      []
  end

  defp format_ips(ips), do: ips |> Enum.map_join(", ", &:inet.ntoa/1)

  defp cidrs do
    case :persistent_term.get(@pt_key, :miss) do
      :miss ->
        parsed = configured_cidrs(System.get_env("CRANE_TRUSTED_ORIGIN_CIDRS"))
        self_check(parsed)
        :persistent_term.put(@pt_key, parsed)
        parsed

      parsed ->
        parsed
    end
  end

  @doc false
  def configured_cidrs(nil), do: parse_cidrs(@default_cidrs)

  def configured_cidrs(raw) do
    case {String.trim(raw), parse_cidrs(raw)} do
      {"", _} ->
        []

      {_, []} ->
        Logger.error(
          "network_origin: no CIDR in CRANE_TRUSTED_ORIGIN_CIDRS could be read; " <>
            "falling back to #{@default_cidrs}"
        )

        parse_cidrs(@default_cidrs)

      {_, parsed} ->
        parsed
    end
  end

  defp parse_cidrs(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(fn cidr ->
      case parse_cidr(cidr) do
        {:ok, parsed} ->
          [parsed]

        :error ->
          Logger.error("network_origin: ignoring unparseable CIDR #{inspect(cidr)}")
          []
      end
    end)
  end

  defp parse_cidr(cidr) do
    with [addr, bits] <- String.split(cidr, "/"),
         {:ok, {_, _, _, _} = ip} <- :inet.parse_ipv4_address(String.to_charlist(addr)),
         {bits, ""} when bits in 0..32 <- Integer.parse(bits) do
      mask = mask_tuple(bits)
      {:ok, {band(ip, mask), mask}}
    else
      _ -> :error
    end
  end

  defp mask_tuple(bits) do
    value = 0xFFFFFFFF <<< (32 - bits) &&& 0xFFFFFFFF
    <<a, b, c, d>> = <<value::32>>
    {a, b, c, d}
  end

  defp band({a, b, c, d}, {ma, mb, mc, md}),
    do: {a &&& ma, b &&& mb, c &&& mc, d &&& md}
end
