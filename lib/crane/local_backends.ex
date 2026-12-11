# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LocalBackends do
  @moduledoc """
  Looks up named local backends from the application environment under the crane LocalBackends
  key. Each backend is fetched by atom id and returned as a normalized map holding its id,
  host, port, and wire shape. A missing or non-map entry yields an unknown backend error, and
  a stanza lacking host or port raises. The module keeps no state and reads configuration at
  call time.
  - fetch/1 takes a backend id atom and returns an ok tuple with the backend map, or an error
    tuple naming the unknown backend.
  - Each stanza must provide host and port.
  - The wire_shape key is optional and takes a default when omitted.
  """

  @type backend :: %{
          id: atom(),
          host: String.t(),
          port: pos_integer(),
          wire_shape: :openai
        }

  @spec fetch(atom()) :: {:ok, backend()} | {:error, {:unknown_backend, atom()}}
  def fetch(backend_id) when is_atom(backend_id) do
    config = Application.get_env(:crane, __MODULE__, [])

    case Keyword.get(config, backend_id) do
      stanza when is_map(stanza) -> {:ok, normalize(backend_id, stanza)}
      _ -> {:error, {:unknown_backend, backend_id}}
    end
  end

  defp normalize(backend_id, stanza) do
    %{
      id: backend_id,
      host: Map.fetch!(stanza, :host),
      port: Map.fetch!(stanza, :port),
      wire_shape: Map.get(stanza, :wire_shape, :openai)
    }
  end
end
