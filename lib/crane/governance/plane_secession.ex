# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PlaneSecession do
  @moduledoc """
  Governs splitting part of a plane's bindings off into a new child plane. Validation checks
  that the parent exists and is not dissolved, that the moved bindings belong to it, that it
  keeps at least one binding, that lineage depth stays within the limit, that the overlay
  delta does not widen the parent's overlay, and that referenced actors, initiatives, and
  planes exist. Accepted proposals go through a plane_secession pipeline voted on by the
  roster when it has at least seven members, otherwise by a single arbiter. Enactment moves
  the bindings and creates the child.
  - propose/3 validates a proposal and opens the pipeline.
  - enact/2 creates the child and moves its bindings once the pipeline has passed.
  - Configuration keys: :plane_secession_electorate, :plane_secession_arbiter,
    :plane_secession_conflict_arbiter.
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.{Plane, PlaneOverlay, Planes}
  @max_lineage_depth 4

  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}
  @min_roster_for_vote 7

  @type proposal :: %{
          parent_id: String.t(),
          child_name: String.t(),
          bindings_to_move: [map()],
          overlay_delta: map()
        }

  @spec max_lineage_depth() :: pos_integer()
  def max_lineage_depth, do: @max_lineage_depth

  @spec validate(map()) :: {:ok, map()} | {:error, term()}
  def validate(proposal) when is_map(proposal) do
    with {:ok, parent_id} <- fetch_string(proposal, :parent_id, :missing_parent_id),
         {:ok, child_name} <- fetch_string(proposal, :child_name, :missing_child_name),
         {:ok, parent} <- fetch_parent(parent_id),
         {:ok, moving} <- normalize_moving(proposal),
         :ok <- check_bindings_belong(parent, moving),
         :ok <- check_parent_retains(parent, moving),
         :ok <- check_lineage(parent),
         {:ok, delta} <- normalize_delta(proposal),
         :ok <- check_narrowing(parent, delta),
         :ok <- check_references(moving) do
      {:ok,
       %{
         parent_id: parent_id,
         child_name: child_name,
         bindings_to_move: moving,
         overlay_delta: delta
       }}
    end
  end

  def validate(_other), do: {:error, :proposal_not_a_map}

  defp fetch_string(proposal, key, error) do
    case Map.get(proposal, key) || Map.get(proposal, to_string(key)) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, error}
    end
  end

  defp fetch_parent(parent_id) do
    case Planes.get(parent_id) do
      %Plane{status: :dissolved} -> {:error, {:parent_dissolved, parent_id}}
      %Plane{} = parent -> {:ok, parent}
      nil -> {:error, {:unknown_parent, parent_id}}
    end
  end

  defp normalize_moving(proposal) do
    raw = Map.get(proposal, :bindings_to_move) || Map.get(proposal, "bindings_to_move") || []

    cond do
      not is_list(raw) ->
        {:error, :bindings_to_move_not_a_list}

      raw == [] ->
        {:error, :no_bindings_to_move}

      true ->
        Enum.reduce_while(raw, {:ok, []}, fn binding, {:ok, acc} ->
          case Plane.normalize_binding(binding) do
            {:ok, normalized} -> {:cont, {:ok, acc ++ [normalized]}}
            {:error, reason} -> {:halt, {:error, {:invalid_binding, reason, binding}}}
          end
        end)
    end
  end

  defp check_bindings_belong(%Plane{bindings: owned}, moving) do
    case Enum.reject(moving, &(&1 in owned)) do
      [] -> :ok
      strays -> {:error, {:bindings_not_owned_by_parent, strays}}
    end
  end

  defp check_parent_retains(%Plane{bindings: owned}, moving) do
    if Enum.reject(owned, &(&1 in moving)) == [] do
      {:error, :parent_would_retain_nothing}
    else
      :ok
    end
  end

  defp check_lineage(%Plane{} = parent) do
    case depth(parent, 1, MapSet.new([parent.id])) do
      {:ok, parent_depth} when parent_depth + 1 <= @max_lineage_depth -> :ok
      {:ok, parent_depth} -> {:error, {:lineage_too_deep, parent_depth + 1, @max_lineage_depth}}
      {:error, _} = err -> err
    end
  end

  defp depth(%Plane{parent_id: nil}, acc, _seen), do: {:ok, acc}

  defp depth(%Plane{parent_id: parent_id}, acc, seen) do
    cond do
      MapSet.member?(seen, parent_id) ->
        {:error, {:lineage_cycle, parent_id}}

      acc >= @max_lineage_depth ->
        {:ok, acc}

      true ->
        case Planes.get(parent_id) do
          nil -> {:ok, acc}
          ancestor -> depth(ancestor, acc + 1, MapSet.put(seen, parent_id))
        end
    end
  end

  defp normalize_delta(proposal) do
    raw = Map.get(proposal, :overlay_delta) || Map.get(proposal, "overlay_delta") || %{}

    case Plane.normalize_overlay(raw) do
      {:ok, delta} -> {:ok, delta}
      {:error, reason} -> {:error, {:invalid_overlay_delta, reason}}
    end
  end

  defp check_narrowing(%Plane{overlay: parent_overlay}, delta) do
    case PlaneOverlay.narrowing_violations(parent_overlay, delta) do
      [] -> :ok
      violations -> {:error, {:overlay_delta_widens, violations}}
    end
  end

  defp check_references(moving) do
    moving
    |> Enum.flat_map(&missing_reference/1)
    |> case do
      [] -> :ok
      missing -> {:error, {:unknown_references, missing}}
    end
  end

  defp missing_reference(%{"type" => "actor", "ref" => ref}) do
    if actor_exists?(ref), do: [], else: [{"actor", ref}]
  end

  defp missing_reference(%{"type" => type, "ref" => ref})
       when type in ["initiative", "dag_fragment"] do
    if initiative_exists?(ref), do: [], else: [{type, ref}]
  end

  defp missing_reference(%{"type" => "plane", "ref" => ref}) do
    if Planes.get(ref), do: [], else: [{"plane", ref}]
  end

  defp missing_reference(_binding), do: []

  defp actor_exists?(ref) do
    Crane.ExpertiseDirectoryServer.get_soul(ref) != nil
  rescue
    _ -> true
  end

  defp initiative_exists?(ref) do
    Crane.Initiatives.get(ref) != nil
  rescue
    _ -> true
  end

  @spec propose(map(), String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, term()}
  def propose(proposal, proposed_by, opts \\ []) do
    with {:ok, normalized} <- validate(proposal) do
      roster = Planes.member_ids_of(normalized.parent_id)
      {regime, fallback} = electorate_regime(roster, opts)

      subject =
        %{
          "parent_id" => normalized.parent_id,
          "child_name" => normalized.child_name,
          "secession_json" =>
            Jason.encode!(%{
              "bindings_to_move" => normalized.bindings_to_move,
              "overlay_delta" => normalized.overlay_delta
            }),
          "roster_size" => length(roster),
          "proposed_by" => proposed_by,
          "electorate" => regime
        }
        |> then(fn s -> if fallback, do: Map.put(s, "electorate_fallback", fallback), else: s end)

      {threshold, scope} = regime_scope(regime, roster, proposed_by, normalized.parent_id)

      PipelineServer.propose(
        Keyword.get(opts, :server, PipelineServer),
        :plane_secession,
        subject,
        proposed_by,
        threshold: threshold,
        scope: scope
      )
    end
  end

  defp electorate_regime(roster, opts) do
    configured =
      Keyword.get(
        opts,
        :electorate,
        Application.get_env(:crane, :plane_secession_electorate, "arbiter")
      )

    cond do
      configured != "roster" -> {"arbiter", nil}
      length(roster) >= @min_roster_for_vote -> {"roster", nil}
      true -> {"arbiter", "roster_below_minimum_#{@min_roster_for_vote}"}
    end
  end

  defp regime_scope("roster", roster, _proposed_by, parent_id) do
    required = max(ceil(length(roster) / 3), 1)

    {{:quorum, %{rule: :simple_majority, required: required}},
     %{
       descriptor: %{
         "electorate" => "roster",
         "plane" => parent_id,
         "roster" => roster
       },
       member?: fn a -> a in roster end
     }}
  end

  defp regime_scope("arbiter", roster, proposed_by, parent_id) do
    arbiter = arbiter_for(proposed_by)

    {@quorum_of_one,
     %{
       descriptor: %{
         "arbiter" => arbiter,
         "electorate" => "arbiter",
         "plane" => parent_id,
         "roster" => roster
       },
       member?: fn a -> a == arbiter end
     }}
  end

  @spec arbiter_for(String.t() | nil) :: String.t()
  def arbiter_for(proposer) do
    arbiter = Application.get_env(:crane, :plane_secession_arbiter, Crane.Principals.responsible())

    if proposer == arbiter do
      Application.get_env(:crane, :plane_secession_conflict_arbiter, "operator")
    else
      arbiter
    end
  end

  @spec enact(String.t(), keyword()) :: {:ok, Plane.t()} | {:error, term()}
  def enact(pipeline_id, opts \\ []) when is_binary(pipeline_id) do
    server = Keyword.get(opts, :server, PipelineServer)

    with {:ok, subject} <- fetch_passed(server, pipeline_id),
         {:ok, proposal} <- decode_subject(subject),
         {:ok, normalized} <- validate(proposal),
         {:ok, child} <- create_child(normalized, pipeline_id) do
      Enum.each(normalized.bindings_to_move, fn binding ->
        Planes.remove_binding(normalized.parent_id, binding["type"], binding["ref"])
      end)

      case PipelineServer.enact(server, pipeline_id) do
        {:ok, _} ->
          {:ok, child}

        {:error, reason} ->
          Logger.warning(
            "[plane_secession] child #{child.id} created and bindings moved, but marking " <>
              "pipeline #{pipeline_id} enacted failed: #{inspect(reason)}"
          )

          {:ok, child}
      end
    end
  end

  defp fetch_passed(server, pipeline_id) do
    case PipelineServer.get(server, pipeline_id) do
      %Pipeline{kind: :plane_secession, status: :passed, subject: subject} -> {:ok, subject}
      %Pipeline{kind: :plane_secession, status: status} -> {:error, {:not_passed, status}}
      %Pipeline{} -> {:error, :not_a_secession}
      nil -> {:error, :not_found}
    end
  end

  defp decode_subject(%{"secession_json" => json} = subject) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = decoded} ->
        {:ok,
         %{
           parent_id: subject["parent_id"],
           child_name: subject["child_name"],
           bindings_to_move: decoded["bindings_to_move"],
           overlay_delta: decoded["overlay_delta"] || %{}
         }}

      _ ->
        {:error, :malformed_secession_json}
    end
  end

  defp decode_subject(_subject), do: {:error, :malformed_secession_json}

  defp create_child(normalized, pipeline_id) do
    attrs = %{
      name: normalized.child_name,
      parent_id: normalized.parent_id,
      origin: :seceded,
      origin_ref: pipeline_id,
      overlay: normalized.overlay_delta,
      bindings: normalized.bindings_to_move
    }

    case Planes.create(attrs) do
      {:ok, child} ->
        Planes.update_status(child.id, :active)
        {:ok, %{child | status: :active}}

      {:error, _} = err ->
        err
    end
  end
end
