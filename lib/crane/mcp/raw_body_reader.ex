# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mcp.RawBodyReader do
  @moduledoc """
  Reads a request body and keeps an unparsed copy of it on the connection. read_body/2 calls
  the standard connection body read with the given options, stores the bytes it returns in the
  connection's assigns under :raw_body, and returns the updated connection. Any result other
  than a successful read fails the match and raises.

  - read_body/2 reads the body using the given options and assigns the result to :raw_body
  """

  @spec read_body(Plug.Conn.t(), keyword()) :: {:ok, binary(), Plug.Conn.t()}
  def read_body(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, opts)
    {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
  end
end
