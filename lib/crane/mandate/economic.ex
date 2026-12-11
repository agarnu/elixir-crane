# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Economic do
  @moduledoc """
  Grants mandates that the economic system issues without a vote, and only while the vendor
  budget is armed with calls remaining. permit/0 reads the status from Crane.VendorBudget and
  returns :ok or a tagged error ({:economic, reason}) when the budget is exhausted, disarmed,
  unavailable, or disarmed for a stated reason. grant/4 checks that permit, then issues a
  mandate through the registry with a fixed economic source and note, and returns a summary
  with an empty voter list and a required count of zero. The module owns only this gate and
  the summary shape; the registry and budget status come from other modules.
  - source/0 returns the fixed economic source tag.
  - permit/0 returns :ok or {:error, {:economic, reason}}.
  - grant/4 issues a mandate for a holder and action, and accepts the options :registry,
    :cycle, :ttl_seconds, :rationale, and :reach.
  """

  require Logger

  alias Crane.Mandate
  alias Crane.Mandate.Registry

  @source %{type: :economic, ref: "vendor_budget"}

  def source, do: @source

  @spec permit() :: :ok | {:error, {:economic, atom()}}
  def permit do
    case Crane.VendorBudget.status() do
      %{enabled: true, calls_remaining: n} when is_integer(n) and n > 0 ->
        :ok

      %{enabled: true} ->
        {:error, {:economic, :exhausted}}

      %{disarm_reason: reason} when is_atom(reason) and not is_nil(reason) ->
        {:error, {:economic, reason}}

      _ ->
        {:error, {:economic, :disarmed}}
    end
  rescue
    _ -> {:error, {:economic, :unavailable}}
  catch
    :exit, _ -> {:error, {:economic, :unavailable}}
  end

  @spec grant(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def grant(holder, action, instance, opts \\ [])
      when is_binary(holder) and is_binary(action) and is_map(instance) do
    registry = Keyword.get(opts, :registry, Registry)
    cycle = Keyword.get(opts, :cycle) || %{type: :window, ref: nil}

    with :ok <- permit(),
         {:ok, %Mandate{} = m} <-
           Registry.issue(registry, %{
             action: action,
             instance: instance,
             holder: holder,
             source: @source,
             cycle: cycle,
             ttl_seconds: Keyword.get(opts, :ttl_seconds),
             issued_by: "economic:vendor_budget",
             note:
               "routine vendor call, granted by the economic system (VendorBudget armed); " <>
                 to_string(Keyword.get(opts, :rationale, ""))
           }) do
      Logger.info(
        "[mandate] economic grant #{m.id}: #{holder} may #{action} #{inspect(instance)} (no vote)"
      )

      {:ok,
       %{
         pipeline: nil,
         electorate: "economic",
         required: 0,
         voters: [],
         arbiter: nil,
         strength: :economic,
         strength_rule: Crane.Mandate.Strength.describe(:economic),
         reach: Keyword.get(opts, :reach, []),
         mandate: m.id
       }}
    end
  end
end
