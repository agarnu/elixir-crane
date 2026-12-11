# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.TraversalShapeExtractor do
  @moduledoc """
  Extracts recurring traversal shapes from correlation chains in the durable log over a
  configurable time window. A shape is the sequence of actor roles in a chain with consecutive
  repeats collapsed. Shapes that occur at least a threshold number of times are reported, and
  those spanning two or more distinct roles can be pushed as attention questions, with a
  resurfacing cooldown recorded in the event log. Only chains whose provenance scope permits
  experience use are counted, and chains in mentor scope are tallied separately.
  - tick/1 runs one extraction pass and returns a summary map; failures are caught and
    reported in that map
  - extract_shape/1 and extract_shapes/1 derive role sequences from correlation ids
  - frequent_shapes/2 groups shapes by role sequence and applies the threshold
  - chain_to_roles/1 and /2 map actor ids to roles
  - surfaceable?/1 requires at least two distinct roles
  """

  require Logger

  alias Crane.DurableLog
  alias Crane.ExpertiseDirectoryServer
  @surfaced_stream "improvement:n5"

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    window_days = Application.get_env(:crane, :n5_window_days, 7)
    threshold = Application.get_env(:crane, :n5_frequency_threshold, 3)
    limit = Application.get_env(:crane, :n5_scan_limit, 5000)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.add(now, -window_days, :day)
    window_fn = Keyword.get(opts, :window_fn, &DurableLog.correlation_window/2)

    case window_fn.(since, limit) do
      {:ok, %{chains: chains, read: read, oldest_at: oldest_at}} ->
        role_fn = Keyword.get_lazy(opts, :role_fn, fn -> role_lookup(chains) end)
        scope_fn = Keyword.get(opts, :scope_fn, &chain_scope/1)
        scopes = Map.new(chains, fn {cid, _} -> {cid, scope_fn.(cid)} end)

        {counted, left_out} =
          Enum.split_with(chains, fn {cid, _} ->
            Crane.Context.Provenance.counts?(scopes[cid], :experience)
          end)

        mentor = for {cid, _} <- counted, scopes[cid] == "mentor", into: MapSet.new(), do: cid

        shapes =
          for {cid, events} <- counted,
              roles = chain_to_roles(events, role_fn),
              roles != [],
              do: {cid, roles}

        frequent =
          shapes
          |> frequent_shapes(threshold)
          |> Enum.map(&Map.put(&1, :mentor, mentor_count(&1, shapes, mentor)))

        surfaceable = Enum.filter(frequent, &surfaceable?(&1.roles))

        surfaced =
          if Keyword.get(opts, :surface, Application.get_env(:crane, :n5_surface_shapes, false)) do
            memo = Keyword.get_lazy(opts, :memo, fn -> recently_surfaced(now) end)
            push = Keyword.get(opts, :push_fn, &Crane.Attention.blocked/1)

            surfaceable
            |> Enum.reject(&MapSet.member?(memo, &1.shape_id))
            |> Enum.count(&surface_shape(&1, push))
          else
            0
          end

        if frequent != [] do
          Logger.info(
            "[traversal_shape_extractor] tick: #{map_size(chains)} chains examined, " <>
              "#{length(frequent)} shapes above threshold #{threshold}, " <>
              "#{length(surfaceable)} surfaceable, #{surfaced} surfaced"
          )
        end

        %{
          examined: map_size(chains),
          left_out: length(left_out),
          mentor: MapSet.size(mentor),
          shapes: length(shapes),
          frequent: length(frequent),
          surfaceable: length(surfaceable),
          surfaced: surfaced,
          window_events: read,
          window_oldest_at: oldest_at && DateTime.to_iso8601(oldest_at),
          window_short:
            read >= limit and oldest_at != nil and DateTime.compare(oldest_at, since) == :gt
        }

      {:error, reason} ->
        Logger.warning("[traversal_shape_extractor] window read failed: #{inspect(reason)}")
        %{examined: 0, error: "window read failed: #{inspect(reason)}"}
    end
  rescue
    e ->
      Logger.warning("[traversal_shape_extractor] tick crashed: #{Exception.message(e)}")

      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[traversal_shape_extractor] tick exited: #{inspect(reason)}")

      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec surfaceable?([String.t()]) :: boolean()
  def surfaceable?(roles), do: roles |> Enum.uniq() |> length() >= 2

  @spec chain_scope(term()) :: String.t() | nil
  def chain_scope("job:" <> job_id) when job_id != "" do
    Crane.Context.Provenance.durable_scope(job_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def chain_scope(_), do: nil

  defp mentor_count(shape, shapes, mentor) do
    Enum.count(shapes, fn {cid, roles} -> roles == shape.roles and MapSet.member?(mentor, cid) end)
  end

  defp recently_surfaced(now) do
    cutoff = DateTime.add(now, -Application.get_env(:crane, :n5_resurface_days, 7), :day)

    @surfaced_stream
    |> Crane.EventLog.recent(500)
    |> Enum.filter(&(&1.type == "n5_shape_surfaced" and after?(&1.at, cutoff)))
    |> MapSet.new(&(Map.get(&1.payload, "shape_id") || Map.get(&1.payload, :shape_id)))
  end

  defp after?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) == :gt

  defp after?(at, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> after?(dt, cutoff)
      _ -> false
    end
  end

  defp after?(_, _), do: false

  defp role_lookup(chains) do
    roles =
      chains
      |> Map.values()
      |> List.flatten()
      |> Enum.map(&extract_actor_id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(&{&1, lookup_role(&1)})

    &Map.get(roles, &1)
  end

  @spec extract_shape(String.t()) :: {String.t(), [String.t()]} | nil
  def extract_shape(correlation_id) do
    events = DurableLog.chain(correlation_id)
    roles = chain_to_roles(events)

    case roles do
      [] -> nil
      _ -> {correlation_id, roles}
    end
  end

  @spec extract_shapes([String.t()]) :: [{String.t(), [String.t()]}]
  def extract_shapes(correlation_ids) do
    correlation_ids
    |> Enum.map(&extract_shape/1)
    |> Enum.reject(&is_nil/1)
  end

  @spec frequent_shapes([{String.t(), [String.t()]}], pos_integer()) :: [map()]
  def frequent_shapes(shapes, threshold) do
    shapes
    |> Enum.group_by(fn {_cid, roles} -> roles end)
    |> Enum.filter(fn {_roles, group} -> length(group) >= threshold end)
    |> Enum.map(fn {roles, group} ->
      sample_ids = group |> Enum.take(3) |> Enum.map(fn {cid, _} -> cid end)

      %{
        shape_id: shape_id(roles),
        roles: roles,
        count: length(group),
        sample_ids: sample_ids
      }
    end)
  end

  @spec chain_to_roles([map()]) :: [String.t()]
  def chain_to_roles(events) do
    chain_to_roles(events, &lookup_role/1)
  end

  @spec chain_to_roles([map()], (String.t() -> String.t() | nil)) :: [String.t()]
  def chain_to_roles(events, role_fn) do
    events
    |> Enum.map(&extract_actor_id/1)
    |> Enum.reject(&is_nil/1)
    |> dedup_consecutive()
    |> Enum.map(fn actor_id ->
      role_fn.(actor_id) || "unknown"
    end)
  end

  @spec shape_id([String.t()]) :: String.t()
  def shape_id(roles) do
    "shape:" <> Enum.join(roles, "→")
  end

  defp extract_actor_id(%{payload: payload}) when is_map(payload) do
    Map.get(payload, "actor_id") || Map.get(payload, :actor_id)
  end

  defp extract_actor_id(_), do: nil

  defp dedup_consecutive([]), do: []

  defp dedup_consecutive([first | rest]) do
    Enum.reduce(rest, [first], fn item, [prev | _] = acc ->
      if item == prev, do: acc, else: [item | acc]
    end)
    |> Enum.reverse()
  end

  defp lookup_role(actor_id) do
    case ExpertiseDirectoryServer.get_soul(actor_id) do
      nil -> nil
      soul -> Map.get(soul, :type) |> to_string_or_nil()
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(val), do: to_string(val)

  defp mentor_note(shape) do
    case Map.get(shape, :mentor, 0) do
      0 -> ""
      n when n == shape.count -> " (all in mentoring sessions)"
      n -> " (#{n} in mentoring sessions)"
    end
  end

  defp surface_shape(shape, push) do
    question =
      "Recurring traversal shape detected: #{shape.shape_id}\n" <>
        "Role sequence: #{inspect(shape.roles)}\n" <>
        "Occurrences in window: #{shape.count}#{mentor_note(shape)}\n" <>
        "Sample correlation_ids: #{Enum.join(shape.sample_ids, ", ")}\n" <>
        "(A shape is surfaced at most once every " <>
        "#{Application.get_env(:crane, :n5_resurface_days, 7)} days.)"

    try do
      :ok =
        push.(%{
          question: question,
          context: %{
            source: "n5_traversal_shape",
            shape_id: shape.shape_id,
            roles: shape.roles,
            count: shape.count,
            mentor: Map.get(shape, :mentor, 0),
            sample_ids: shape.sample_ids
          }
        })

      Crane.EventLog.append(@surfaced_stream, "n5_shape_surfaced", %{
        shape_id: shape.shape_id,
        roles: shape.roles,
        count: shape.count,
        mentor: Map.get(shape, :mentor, 0),
        sample_ids: shape.sample_ids
      })

      true
    rescue
      e ->
        Logger.warning("[traversal_shape_extractor] surfacing failed: #{Exception.message(e)}")

        false
    catch
      :exit, reason ->
        Logger.warning("[traversal_shape_extractor] surfacing exited: #{inspect(reason)}")

        false
    end
  end
end
