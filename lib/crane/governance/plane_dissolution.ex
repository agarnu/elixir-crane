# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PlaneDissolution do
  @moduledoc """
  Governance helper for proposing and enacting the dissolution of a plane, a unit that groups
  bindings and a roster of members. A dissolution is proposed as a pipeline of kind
  plane_dissolution whose electorate is a single arbiter, so the quorum threshold is one vote.
  Proposal checks that the plane exists and is not already dissolved, that any named inheritor
  is an active plane other than the one being dissolved, and that no signoff for the same
  plane is still open. Enactment reads the signed-off pipeline and calls the planes context to
  dissolve the plane, passing the pipeline id and any inheritor. Lookup and listing failures
  are returned as error tuples rather than raised.

  - propose/3 opens a signoff pipeline for a plane dissolution
  - enact/2 dissolves the plane recorded on a signed-off pipeline
  - arbiter/1 resolves the arbiter from options or application config, defaulting to operator
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.{Plane, Planes}

  @kind :plane_dissolution
  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}

  @spec kind() :: atom()
  def kind, do: @kind

  @spec propose(String.t(), String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, term()}
  def propose(plane_id, proposed_by, opts \\ [])
      when is_binary(plane_id) and is_binary(proposed_by) do
    with {:ok, plane} <- fetch_plane(plane_id),
         :ok <- check_inheritor(Keyword.get(opts, :inherits_to), plane_id),
         :ok <- check_no_open_pipeline(plane_id, opts) do
      arbiter = arbiter(opts)
      roster = Planes.member_ids_of(plane_id)

      subject =
        %{
          "plane" => plane_id,
          "plane_name" => plane.name,
          "purpose" => to_string(plane.purpose),
          "binding_count" => length(plane.bindings),
          "roster_size" => length(roster),
          "proposed_by" => proposed_by,
          "reason" => Keyword.get(opts, :reason, "unspecified")
        }
        |> maybe_put("inherits_to", Keyword.get(opts, :inherits_to))

      scope = %{
        descriptor: %{
          "arbiter" => arbiter,
          "electorate" => "arbiter",
          "plane" => plane_id,
          "roster" => roster
        },
        member?: fn a -> a == arbiter end
      }

      PipelineServer.propose(
        pipelines_server(opts),
        @kind,
        subject,
        proposed_by,
        threshold: @quorum_of_one,
        scope: scope
      )
    end
  end

  @spec enact(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(pipeline_id, opts \\ []) when is_binary(pipeline_id) do
    case PipelineServer.get(pipelines_server(opts), pipeline_id) do
      %Pipeline{kind: @kind, subject: subject} ->
        Planes.dissolve(
          subject["plane"],
          opts
          |> Keyword.put(:signoff, pipeline_id)
          |> Keyword.put(:inherits_to, subject["inherits_to"])
          |> Keyword.put_new(:reason, subject["reason"] || "user_signoff")
        )

      %Pipeline{kind: kind} ->
        {:error, {:not_a_plane_dissolution, kind}}

      nil ->
        {:error, :not_found}
    end
  rescue
    e -> {:error, {:pipelines_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :pipelines_unavailable}
  end

  @spec arbiter(keyword()) :: String.t()
  def arbiter(opts \\ []) do
    Keyword.get(opts, :arbiter) ||
      Application.get_env(:crane, :plane_dissolution_arbiter, "operator")
  end

  defp fetch_plane(plane_id) do
    case Planes.get(plane_id) do
      nil -> {:error, {:unknown_plane, plane_id}}
      %Plane{status: :dissolved} -> {:error, :already_dissolved}
      %Plane{} = plane -> {:ok, plane}
    end
  rescue
    _ -> {:error, :planes_unavailable}
  catch
    :exit, _ -> {:error, :planes_unavailable}
  end

  defp check_inheritor(nil, _plane_id), do: :ok

  defp check_inheritor(inheritor, plane_id) when is_binary(inheritor) do
    cond do
      inheritor == plane_id ->
        {:error, {:invalid_inheritor, :self_inheritance}}

      true ->
        case Planes.get(inheritor) do
          %Plane{status: :active} -> :ok
          %Plane{status: status} -> {:error, {:invalid_inheritor, {:not_live, inheritor, status}}}
          nil -> {:error, {:invalid_inheritor, {:unknown_plane, inheritor}}}
        end
    end
  end

  defp check_inheritor(other, _plane_id),
    do: {:error, {:invalid_inheritor, {:not_a_plane_id, other}}}

  defp check_no_open_pipeline(plane_id, opts) do
    pipelines_server(opts)
    |> PipelineServer.list()
    |> Enum.find(fn p ->
      p.kind == @kind and p.status == :open and p.subject["plane"] == plane_id
    end)
    |> case do
      nil -> :ok
      p -> {:error, {:signoff_already_open, p.id}}
    end
  rescue
    e -> {:error, {:pipelines_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :pipelines_unavailable}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp pipelines_server(opts), do: Keyword.get(opts, :pipelines, PipelineServer)
end
