# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.WorkIdentity do
  @moduledoc """
  Computes identity fingerprints for units of work from their goal text. A manifest bundles a
  normalised goal digest, an optional work key, extracted handles (job ids, UUIDs, URLs,
  paths, names, quoted strings, numbers) and tags. same_work? compares two goals or manifests
  and returns a match with its reason or a distinct result with its reason; job id handles
  decide identity, while handles in the advisory classes only mark a mismatch as advisory.
  When only a shared referent links two goals, a Jaro similarity floor decides whether they
  match.
  - manifest/3 builds the manifest for a goal, work key and tag list.
  - digest/2 returns a 32-character SHA-256 prefix of the work key and normalised goal.
  - handles/1 extracts the handle classes from goal text.
  - same_work?/2 compares two goals or manifests.
  - advisory?/1 reports whether a distinct result rests only on advisory handles.
  """

  @jaro_floor 0.72

  @job_re ~r/\bjob-(\d+)(?:-[0-9a-f]{4,})?\b/i
  @uuid_re ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  @url_re ~r{\bhttps?://[^\s"'`<>)\]]+}i
  @path_re ~r"(?:~|\.{1,2})?(?:/[A-Za-z0-9_.\-]+){2,}/?|\b[A-Za-z0-9_\-]+\.(?:md|json|jsonl|png|jpe?g|webp|csv|ya?ml|exs?|py)\b"
  @name_re ~r/(?<![A-Za-z0-9])'([A-Za-z0-9_.\-:\/]{2,80})'|`([A-Za-z0-9_.\-:\/]{2,80})`/
  @quoted_re ~r/"([^"\n]{1,80})"/
  @number_re ~r/(?<![A-Za-z0-9])-?\d+(?:\.\d+)?/
  @determinative_classes [:job_ids]
  @advisory_classes [:uuids, :urls, :paths, :names]
  @classes [:job_ids, :uuids, :urls, :paths, :names, :quoted, :numbers]

  @type handles :: %{
          job_ids: MapSet.t(),
          uuids: MapSet.t(),
          urls: MapSet.t(),
          paths: MapSet.t(),
          names: MapSet.t(),
          quoted: MapSet.t(),
          numbers: MapSet.t()
        }
  @type manifest :: %{
          digest: String.t() | nil,
          work_key: String.t() | nil,
          handles: handles(),
          goal: String.t() | nil,
          tags: MapSet.t()
        }

  @spec manifest(String.t() | nil, String.t() | nil, [String.t()] | nil) :: manifest()
  def manifest(goal, work_key \\ nil, tags \\ nil)

  def manifest(goal, work_key, tags) when is_binary(goal) do
    %{
      digest: digest(goal, work_key),
      work_key: work_key,
      handles: handles(goal),
      goal: goal,
      tags: tag_set(tags)
    }
  end

  def manifest(_, work_key, tags),
    do: %{digest: nil, work_key: work_key, handles: empty(), goal: nil, tags: tag_set(tags)}

  @spec digest(String.t(), String.t() | nil) :: String.t()
  def digest(goal, work_key \\ nil) when is_binary(goal) do
    :crypto.hash(:sha256, [to_string(work_key || ""), 0, normalise(goal)])
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  @spec normalise(String.t()) :: String.t()
  def normalise(goal) when is_binary(goal) do
    goal
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.trim_trailing(".")
    |> String.trim()
  end

  @spec tag_set(term()) :: MapSet.t()
  def tag_set(tags) when is_list(tags) do
    tags
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.downcase() |> String.replace(~r/\s+/u, " ") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.take(24)
    |> MapSet.new()
  end

  def tag_set(_), do: MapSet.new()

  @spec handles(String.t() | nil) :: handles()
  def handles(goal) when is_binary(goal) do
    {job_ids, rest} = take(goal, @job_re, fn [_, n | _] -> "job-" <> n end)
    {uuids, rest} = take(rest, @uuid_re, fn [u | _] -> String.downcase(u) end)
    {urls, rest} = take(rest, @url_re, fn [u | _] -> String.trim_trailing(u, ".") end)

    {names, rest} =
      take(rest, @name_re, fn m ->
        m |> tl() |> Enum.find("", &(&1 != "")) |> String.downcase()
      end)

    {paths, rest} = take(rest, @path_re, fn [p | _] -> String.trim_trailing(p, ".") end)

    {quoted, rest} =
      take(rest, @quoted_re, fn m ->
        m |> tl() |> Enum.find("", &(&1 != "")) |> String.downcase()
      end)

    {numbers, _} = take(rest, @number_re, fn [n | _] -> canon_number(n) end)

    %{
      job_ids: job_ids,
      uuids: uuids,
      urls: urls,
      paths: paths,
      names: names,
      quoted: quoted,
      numbers: numbers
    }
  rescue
    _ -> empty()
  end

  def handles(_), do: empty()

  @spec same_work?(String.t() | manifest() | nil, String.t() | manifest() | nil) ::
          {:match, :identical_goal | :declared_tags | :shared_referent} | {:distinct, term()}
  def same_work?(a, b) do
    ma = as_manifest(a)
    mb = as_manifest(b)

    cond do
      is_nil(ma.goal) or is_nil(mb.goal) ->
        {:distinct, :no_goal}

      ma.work_key != mb.work_key and not is_nil(ma.work_key) and not is_nil(mb.work_key) ->
        {:distinct, :different_work_key}

      (class = disagreeing_class(ma.handles, mb.handles)) != nil ->
        {:distinct, {:handles_differ, class}}

      normalise(ma.goal) == normalise(mb.goal) and any_handle?(ma.handles) ->
        {:match, :identical_goal}

      normalise(ma.goal) == normalise(mb.goal) ->
        {:distinct, :identical_but_not_self_contained}

      MapSet.size(ma.tags) > 0 and MapSet.size(mb.tags) > 0 and MapSet.equal?(ma.tags, mb.tags) ->
        {:match, :declared_tags}

      shared_referent?(ma.handles, mb.handles, @determinative_classes) ->
        if jaro(ma.goal, mb.goal) >= @jaro_floor,
          do: {:match, :shared_referent},
          else: {:distinct, :shared_referent_but_different_task}

      (class = shared_class(ma.handles, mb.handles, @advisory_classes)) != nil ->
        {:distinct, {:advisory, class}}

      true ->
        {:distinct, :no_shared_identity}
    end
  rescue
    _ -> {:distinct, :error}
  end

  @spec advisory?({:match, term()} | {:distinct, term()}) :: boolean()
  def advisory?({:distinct, {:advisory, _}}), do: true
  def advisory?(_), do: false

  @spec jaro(String.t() | nil, String.t() | nil) :: float()
  def jaro(a, b) when is_binary(a) and is_binary(b) do
    String.jaro_distance(jaro_norm(a), jaro_norm(b))
  end

  def jaro(_, _), do: 0.0

  @spec render_handles(handles()) :: map()
  def render_handles(h) when is_map(h) do
    for c <- @classes, s = Map.get(h, c, MapSet.new()), MapSet.size(s) > 0, into: %{} do
      {c, s |> MapSet.to_list() |> Enum.sort() |> Enum.take(12)}
    end
  end

  defp as_manifest(%{handles: _, goal: _} = m), do: Map.put_new(m, :tags, MapSet.new())
  defp as_manifest(goal), do: manifest(goal)

  defp empty, do: Map.new(@classes, &{&1, MapSet.new()})

  defp take(text, re, fun) do
    found =
      re |> Regex.scan(text) |> Enum.map(fun) |> Enum.reject(&(&1 in [nil, ""])) |> MapSet.new()

    {found, Regex.replace(re, text, " ")}
  end

  defp canon_number(n) do
    case Float.parse(n) do
      {f, ""} ->
        if f == Float.round(f) and abs(f) < 1.0e15,
          do: Integer.to_string(trunc(f)),
          else: f |> Float.to_string() |> String.trim_trailing("0")

      _ ->
        n
    end
  end

  defp disagreeing_class(a, b) do
    Enum.find(@classes, fn c ->
      sa = Map.get(a, c, MapSet.new())
      sb = Map.get(b, c, MapSet.new())
      MapSet.size(sa) > 0 and MapSet.size(sb) > 0 and not Enum.all?(sa, &MapSet.member?(sb, &1))
    end)
  end

  defp any_handle?(h), do: Enum.any?(@classes, &(MapSet.size(Map.get(h, &1, MapSet.new())) > 0))

  defp shared_referent?(a, b, classes), do: shared_class(a, b, classes) != nil

  defp shared_class(a, b, classes) do
    Enum.find(classes, fn c ->
      MapSet.size(MapSet.intersection(Map.get(a, c, MapSet.new()), Map.get(b, c, MapSet.new()))) >
        0
    end)
  end

  defp jaro_norm(s),
    do: s |> String.downcase() |> String.replace(~r/[^a-z0-9 ]+/, " ") |> String.slice(0, 300)
end
