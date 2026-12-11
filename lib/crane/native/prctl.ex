# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Native.Prctl do
  @moduledoc """
  Loads the crane_prctl native library, which exposes process-level prctl operations, into the
  running VM. ensure_loaded/0 loads the NIF from the application's priv directory once,
  records success in persistent_term, and treats an already-loaded reload as success.
  get_dumpable/0 and set_dumpable/1 are NIF stubs that raise :nif_not_loaded until that
  library is loaded.
  - ensure_loaded/0 returns :ok or {:error, reason} and skips reloading after a successful
    load
  - get_dumpable/0 reads the process dumpable setting through the NIF
  - set_dumpable/1 sets the process dumpable setting through the NIF
  """

  @spec ensure_loaded() :: :ok | {:error, term()}
  def ensure_loaded do
    case :persistent_term.get({__MODULE__, :loaded}, nil) do
      :ok ->
        :ok

      _ ->
        path = :filename.join(:code.priv_dir(:crane), ~c"native/crane_prctl")

        result =
          case :erlang.load_nif(path, 0) do
            :ok -> :ok
            {:error, {:reload, _}} -> :ok
            {:error, reason} -> {:error, reason}
          end

        if result == :ok, do: :persistent_term.put({__MODULE__, :loaded}, :ok)
        result
    end
  end

  def get_dumpable, do: :erlang.nif_error(:nif_not_loaded)

  def set_dumpable(_value), do: :erlang.nif_error(:nif_not_loaded)
end
