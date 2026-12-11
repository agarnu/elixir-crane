# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.TrainingData do
  @moduledoc """
  Builds labeled training examples from recorded per-job context histories. It reads one job's
  JSONL history or all of them, and pairs each tool call with the observation that immediately
  follows it. A pair is labeled positive when the observation reports ok with no failure
  class, and negative otherwise. The examples can be written out as JSON lines.
  - from_job/1 returns the labeled pairs for one job id.
  - from_all/0 combines pairs across all job histories and returns counts of total, positive,
    negative, and jobs.
  - export/2 writes examples to a file, one JSON object per line.
  - The history directory comes from the :context_history_path application config key.
  """

  require Logger

  defp context_history_path do
    Application.get_env(:crane, :context_history_path, "/data/context-history")
  end

  @spec from_job(String.t()) :: {:ok, [map()]} | {:error, term()}
  def from_job(job_id) do
    path = Path.join(context_history_path(), "#{job_id}.jsonl")

    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} ->
            examples = extract_pairs(job_id, data)
            {:ok, examples}

          {:error, reason} ->
            {:error, {:json_decode, reason}}
        end

      {:error, reason} ->
        {:error, {:file_read, reason}}
    end
  end

  @spec from_all() :: {:ok, [map()], map()}
  def from_all do
    base = context_history_path()

    case File.ls(base) do
      {:ok, files} ->
        jsonl_files =
          files
          |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
          |> Enum.map(fn f -> String.replace(f, ".jsonl", "") end)

        {examples, stats} =
          Enum.reduce(
            jsonl_files,
            {[], %{total: 0, positive: 0, negative: 0, jobs: 0}},
            fn job_id, {acc, stats} ->
              case from_job(job_id) do
                {:ok, pairs} ->
                  pos = Enum.count(pairs, &(&1.label == "positive"))
                  neg = Enum.count(pairs, &(&1.label == "negative"))

                  {acc ++ pairs,
                   %{
                     stats
                     | total: stats.total + length(pairs),
                       positive: stats.positive + pos,
                       negative: stats.negative + neg,
                       jobs: stats.jobs + 1
                   }}

                {:error, _} ->
                  {acc, stats}
              end
            end
          )

        {:ok, examples, stats}

      {:error, reason} ->
        {:ok, [], %{error: reason}}
    end
  end

  @spec export(String.t(), [map()]) :: :ok | {:error, term()}
  def export(output_path, examples) do
    content =
      examples
      |> Enum.map(&Jason.encode!/1)
      |> Enum.join("\n")

    File.write(output_path, content <> "\n")
  end

  defp extract_pairs(job_id, %{"turns" => turns}) when is_list(turns) do
    sorted =
      Enum.sort_by(turns, fn t ->
        Map.get(Map.get(t, "meta", %{}), "step", 0)
      end)

    sorted
    |> pair_call_obs([])
    |> Enum.map(fn {call, obs} ->
      meta = Map.get(obs, "meta", %{})
      content = Map.get(obs, "content", %{})

      ok =
        cond do
          is_map(content) -> Map.get(content, "ok", false)
          true -> false
        end

      failure_class = Map.get(meta, "failure_class")
      tool_name = Map.get(meta, "tool_name", "unknown")
      step = Map.get(meta, "step", 0)

      %{
        messages: [
          %{role: "assistant", content: format_call(call)}
        ],
        label: if(ok and is_nil(failure_class), do: "positive", else: "negative"),
        failure_class: failure_class,
        job_id: job_id,
        step: step,
        tool: tool_name
      }
    end)
  end

  defp extract_pairs(_job_id, _data), do: []
  defp pair_call_obs([], acc), do: Enum.reverse(acc)

  defp pair_call_obs(
         [%{"role" => "tool_call"} = call, %{"role" => "observation"} = obs | rest],
         acc
       ) do
    pair_call_obs(rest, [{call, obs} | acc])
  end

  defp pair_call_obs([_ | rest], acc), do: pair_call_obs(rest, acc)

  defp format_call(%{"content" => content}) when is_binary(content), do: content
  defp format_call(%{"content" => content}) when is_map(content), do: Jason.encode!(content)
  defp format_call(_), do: ""
end
