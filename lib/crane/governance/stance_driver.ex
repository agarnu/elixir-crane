# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.StanceDriver do
  @moduledoc """
  Coordinates stance-driver modules for governance pipelines. It discovers the configured
  driver modules, asks them which actors they drive and which actions they handle, and
  collects stances (assent, dissent, or abstain) from them for a given set of actors. Driver
  calls are wrapped so that raised exceptions or malformed results are recorded or turned into
  nil, empty lists, or error tuples instead of crashing the caller. Only well-formed stance
  maps with a binary actor, a valid stance atom, and a binary defense are kept.

  - drivers/0: driver modules from the :crane, :stance_drivers application env, with a default
    fallback
  - stakeholder_actions/0: map from action name to the driver module that resolves its
    stakeholders
  - stakeholders_for/1: resolves a roster for a context whose action has a stakeholder driver
  - driver_for/2 and driven_members/2: find which driver claims a given actor or roster member
  - stances_of/3: returns well-formed stances for the listed actors, or an error tuple
  """

  alias Crane.Governance.Pipeline

  @type stance :: %{
          required(:actor) => String.t(),
          required(:stance) => :assent | :dissent | :abstain,
          required(:defense) => String.t(),
          optional(:evidence) => map(),
          optional(:hold) => boolean()
        }

  @callback drives(Pipeline.t()) :: [String.t()]

  @callback stances(Pipeline.t()) :: [stance()]

  @callback actions() :: [String.t()]

  @callback stakeholders(context :: map()) ::
              {:ok, Crane.Governance.Stakeholders.resolution()} | :none

  @optional_callbacks actions: 0, stakeholders: 1

  @default_drivers [Crane.DataStore.Access]

  @spec drivers() :: [module()]
  def drivers do
    case Application.get_env(:crane, :stance_drivers, @default_drivers) do
      list when is_list(list) -> Enum.filter(list, &is_atom/1)
      _ -> @default_drivers
    end
  end

  @spec stakeholder_actions() :: %{String.t() => module()}
  def stakeholder_actions do
    for mod <- drivers(),
        Code.ensure_loaded?(mod),
        function_exported?(mod, :actions, 0),
        function_exported?(mod, :stakeholders, 1),
        action <- safe_actions(mod),
        into: %{},
        do: {action, mod}
  end

  @spec stakeholders_for(map()) :: {module(), Crane.Governance.Stakeholders.resolution()} | nil
  def stakeholders_for(%{action: action} = ctx) when is_binary(action) do
    case Map.fetch(stakeholder_actions(), action) do
      {:ok, mod} ->
        case safe_stakeholders(mod, ctx) do
          {:ok, %{roster: roster} = resolution} when is_list(roster) -> {mod, resolution}
          _ -> nil
        end

      :error ->
        nil
    end
  end

  def stakeholders_for(_), do: nil

  @spec driver_for(Pipeline.t(), String.t()) :: module() | nil
  def driver_for(%Pipeline{} = p, actor) when is_binary(actor) do
    Enum.find(drivers(), fn mod -> actor in safe_drives(mod, p) end)
  end

  @spec driven_members(Pipeline.t(), [String.t()]) :: [{String.t(), module()}]
  def driven_members(%Pipeline{} = p, roster) when is_list(roster) do
    claims = for mod <- drivers(), actor <- safe_drives(mod, p), do: {actor, mod}

    roster
    |> Enum.flat_map(fn actor ->
      case Enum.find(claims, fn {a, _} -> a == actor end) do
        nil -> []
        pair -> [pair]
      end
    end)
  end

  @spec decided_at_open?(String.t(), String.t() | nil) :: boolean()
  def decided_at_open?(action, holder) when is_binary(action) do
    case stakeholders_for(%{action: action, holder: holder, plane_id: nil, instance: %{}}) do
      {mod, %{roster: [_ | _] = roster}} ->
        probe = %Pipeline{
          kind: :mandate,
          subject: %{"action" => action, "holder" => holder},
          scope: %{descriptor: %{"roster" => roster, "electorate" => "roster"}}
        }

        driven = safe_drives(mod, probe)
        Enum.all?(roster, &(&1 in driven))

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def decided_at_open?(_action, _holder), do: false

  @spec stances_of(module(), Pipeline.t(), [String.t()]) :: {:ok, [stance()]} | {:error, term()}
  def stances_of(mod, %Pipeline{} = p, actors) when is_atom(mod) and is_list(actors) do
    case mod.stances(p) do
      list when is_list(list) ->
        {:ok,
         list
         |> Enum.filter(&well_formed?/1)
         |> Enum.filter(&(&1.actor in actors))}

      other ->
        {:error, {:malformed_stances, other}}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp safe_actions(mod) do
    case mod.actions() do
      list when is_list(list) -> list |> Enum.filter(&is_binary/1) |> Enum.uniq()
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("stance_driver.safe_actions", e)
      []
  catch
    kind, reason ->
      Crane.FailSoft.record("stance_driver.safe_actions", {kind, reason})
      []
  end

  defp safe_stakeholders(mod, ctx) do
    mod.stakeholders(ctx)
  rescue
    _ -> :none
  catch
    _, _ -> :none
  end

  defp safe_drives(mod, p) do
    case mod.drives(p) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("stance_driver.safe_drives", e)
      []
  catch
    kind, reason ->
      Crane.FailSoft.record("stance_driver.safe_drives", {kind, reason})
      []
  end

  defp well_formed?(%{actor: a, stance: s, defense: d})
       when is_binary(a) and s in [:assent, :dissent, :abstain] and is_binary(d),
       do: true

  defp well_formed?(_), do: false
end
