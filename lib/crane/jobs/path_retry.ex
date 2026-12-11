# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.PathRetry do
  @moduledoc """
  Tracks repeated failed attempts by a job to name a path that does not exist. When a tool
  result reports a missing path, the failed attempt is recorded under the nearest existing
  ancestor directory. Once the attempts for one directory reach the cap, the module returns an
  escape verdict. Further misses under that directory return a halt verdict. A successful call
  that reads a path under a directory clears that directory's recorded misses. The module also
  builds the guidance text sent back to the job and annotates the observation with the escape
  details.
  - cap/0 reads the :path_retry_cap application setting (default 3), bounded by the
    RepeatGuard default ceiling.
  - track/5 records a failed attempt and returns {misses, verdict}, where the verdict is
    :none, {:miss, dir, n}, {:escape, dir, attempts}, or {:halt, dir, attempts}.
  - signal?/1 reports whether a verdict is an escape or a halt.
  - escape_observation/3 adds the :path_escape details to an observation.
  - escape_text/3 and halt_text/3 build the messages shown to the job.
  """

  alias Crane.Tool.PathResolution

  @default_cap 3
  @tried_shown 4

  @type attempt :: %{tool: String.t(), path: String.t() | nil, step: non_neg_integer()}
  @type misses :: %{optional(String.t()) => [attempt()]}
  @type verdict ::
          :none
          | {:miss, String.t(), pos_integer()}
          | {:escape, String.t(), [attempt()]}
          | {:halt, String.t(), [attempt()]}

  def cap,
    do:
      min(
        Application.get_env(:crane, :path_retry_cap, @default_cap),
        Crane.Jobs.RepeatGuard.default_ceiling()
      )

  @spec miss_ancestor(map()) :: String.t() | nil
  def miss_ancestor(%{ok: false, error: error}), do: PathResolution.ancestor(error)
  def miss_ancestor(_), do: nil

  @spec track(misses() | nil, String.t(), term(), map(), non_neg_integer()) ::
          {misses(), verdict()}
  def track(misses, tool, params, observation, step) do
    misses = if is_map(misses), do: misses, else: %{}

    case observation do
      %{ok: true} ->
        {clear(misses, params), :none}

      %{ok: false} ->
        case miss_ancestor(observation) do
          nil ->
            {misses, :none}

          dir ->
            attempt = %{
              tool: tool,
              path: asked_path(params, dir, Map.get(observation, :error)),
              step: step
            }

            attempts = Map.get(misses, dir, []) ++ [attempt]
            n = length(attempts)

            verdict =
              cond do
                n < cap() -> {:miss, dir, n}
                n == cap() -> {:escape, dir, attempts}
                true -> {:halt, dir, attempts}
              end

            {Map.put(misses, dir, attempts), verdict}
        end

      _ ->
        {misses, :none}
    end
  end

  def signal?({:escape, _, _}), do: true
  def signal?({:halt, _, _}), do: true
  def signal?(_), do: false

  @spec escape_observation(map(), String.t(), [attempt()]) :: map()
  def escape_observation(observation, dir, attempts) do
    observation
    |> Map.put(:error, escape_text(dir, attempts, Map.get(observation, :error)))
    |> Map.put(:path_escape, %{directory: dir, attempts: attempts, cap: cap()})
  end

  @spec escape_text(String.t(), [attempt()], term()) :: String.t()
  def escape_text(dir, attempts, error) do
    "STOP GUESSING PATHS: #{length(attempts)} attempts to name a path under `#{dir}` have failed " <>
      "(#{tried(dir, attempts)}). Decide now, and do one of these: take a name from what is there " <>
      "(below), or narrow it with file_read path #{inspect(dir)} and match \"<part of a name>\"; " <>
      "ask which file is meant; or call done reporting this as blocked, saying what you looked for " <>
      "and where. One more path under `#{dir}` that does not exist ends this job. " <>
      found_there(error)
  end

  @spec halt_text(String.t(), [attempt()], term()) :: String.t()
  def halt_text(dir, attempts, error) do
    "Stopped: #{length(attempts)} attempts to find a path under #{dir} failed (#{tried(dir, attempts)}), " <>
      "the last after a warning to stop guessing. #{found_there(error)}This job could not find what " <>
      "it was looking for there — say which file or directory is meant, or where it should be."
  end

  defp found_there(error) when is_binary(error) do
    case String.split(
           error,
           ~r/nearest existing directory: `[^`]+`(?:; below it, `[^`]*` does not exist)?\./,
           parts: 2
         ) do
      [_, rest] ->
        case String.trim(rest) do
          "" ->
            ""

          text ->
            "What is there: " <> (text |> String.replace_prefix("It ", "it ") |> ensure_space())
        end

      _ ->
        ""
    end
  end

  defp found_there(_), do: ""

  defp ensure_space(text), do: if(String.ends_with?(text, " "), do: text, else: text <> " ")

  defp tried(dir, attempts) do
    attempts
    |> Enum.take(-@tried_shown)
    |> Enum.map(fn %{tool: tool, path: path} -> "`#{clip(relative(dir, path), 80)}` #{tool}" end)
    |> Enum.join("; ")
  end

  defp clip(text, n),
    do: if(String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text)

  defp relative(_dir, nil), do: "?"

  defp relative(dir, path) do
    case Path.relative_to(path, dir) do
      ^path -> path
      "" -> path
      rel -> rel
    end
  end

  defp asked_path(params, dir, error) do
    candidates = path_strings(params) |> Enum.filter(&under_or_at?(&1, dir))
    text = if is_binary(error), do: error, else: ""

    Enum.find(candidates, &String.contains?(text, String.trim_trailing(&1, "/"))) ||
      List.first(candidates)
  end

  defp clear(misses, params) do
    paths = path_strings(params)
    Map.reject(misses, fn {dir, _} -> Enum.any?(paths, &strictly_under?(&1, dir)) end)
  end

  defp under_or_at?(path, dir), do: path == dir or strictly_under?(path, dir)

  defp strictly_under?(path, "/"),
    do: String.starts_with?(path, "/") and String.trim(path, "/") != ""

  defp strictly_under?(path, dir) do
    String.starts_with?(path, dir <> "/") and String.trim_trailing(path, "/") != dir
  end

  defp path_strings(params) when is_map(params) do
    Enum.flat_map(params, fn
      {_, v} when is_binary(v) -> [v]
      {_, v} when is_list(v) -> Enum.filter(v, &is_binary/1)
      {_, v} when is_map(v) -> v |> Map.values() |> Enum.filter(&is_binary/1)
      _ -> []
    end)
    |> Enum.filter(&String.starts_with?(&1, "/"))
  end

  defp path_strings(_), do: []
end
