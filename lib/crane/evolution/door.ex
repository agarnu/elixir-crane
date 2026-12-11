# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Door do
  @moduledoc """
  This module defines the behaviour for evolution doors, the modules that handle one kind of
  proposed change. A door validates a product, opens a change with a decision and artefact
  reference, reports the change's status, and enacts and verifies it. Doors may also implement
  readback and revert. The module also resolves a kind string to its door module. The registry
  merges eight built-in doors with any extra modules set under the :evolution_door_modules
  application key, keeping only modules that can be loaded.
  - for_kind/1 returns the door module for a kind string, or :error.
  - modules/0 returns the kind-to-module map, combining built-in and configured doors.
  - Required callbacks: kind/0, validate/2, open/2, status/1, enact/1, verify/2.
  - Optional callbacks: readback/1 and revert/2.
  """

  @type product :: map()
  @type ctx :: map()
  @type change :: map()
  @type decision ::
          nil | %{required(:kind) => :pipeline | :proposal | :record, required(:id) => String.t()}

  @callback kind() :: String.t()
  @callback validate(product(), ctx()) :: {:ok, product()} | {:error, atom(), String.t()}
  @callback open(product(), ctx()) ::
              {:ok,
               %{
                 decision: decision(),
                 artefact: %{ref: String.t(), sha256: String.t() | nil},
                 note: String.t()
               }}
              | {:error, atom(), String.t()}
  @callback status(change()) :: :deciding | :passed | :rejected | :lapsed | {:held, String.t()}
  @callback enact(change()) :: {:ok, map()} | {:error, term()}
  @callback verify(change(), map()) :: :ok | {:error, term()}
  @callback readback(change()) :: map() | nil
  @callback revert(change(), String.t()) :: :ok | {:error, term()}

  @optional_callbacks readback: 1, revert: 2

  @spec for_kind(String.t()) :: {:ok, module()} | :error
  def for_kind(kind) when is_binary(kind) do
    Map.fetch(modules(), kind)
  end

  def for_kind(_), do: :error

  def modules do
    builtin = %{
      "script" => Crane.Evolution.Doors.Script,
      "soul" => Crane.Evolution.Doors.Soul,
      "role" => Crane.Evolution.Doors.Role,
      "form" => Crane.Evolution.Doors.Form,
      "experiment" => Crane.Evolution.Doors.Experiment,
      "code" => Crane.Evolution.Doors.Code,
      "spawn" => Crane.Evolution.Doors.Spawn,
      "close" => Crane.Evolution.Doors.Close
    }

    builtin
    |> Map.merge(Map.new(Application.get_env(:crane, :evolution_door_modules, %{})))
    |> Enum.filter(fn {_k, mod} -> Code.ensure_loaded?(mod) end)
    |> Map.new()
  end
end
