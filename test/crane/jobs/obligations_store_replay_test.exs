# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ObligationsStoreReplayTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Jobs.{Obligations, ReportCheck}

  @moduletag :replay

  defp atomise_turn(t) do
    %{
      role: t["role"],
      at: t["at"] || "",
      meta: atomise_keys(t["meta"] || %{}),
      content: atomise_content(t["content"])
    }
  end

  defp atomise_keys(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {String.to_atom(k), atomise_value(k, v)} end)

  defp atomise_value("tool_name", v), do: v
  defp atomise_value("failure_class", v) when is_binary(v), do: String.to_atom(v)
  defp atomise_value(_, v), do: v

  defp atomise_content(%{"ok" => _} = c) do
    Map.new(c, fn
      {"value", v} when is_map(v) ->
        {:value, Map.new(v, fn {k, val} -> {String.to_atom(k), val} end)}

      {"failure_class", v} when is_binary(v) ->
        {:failure_class, String.to_atom(v)}

      {k, v} ->
        {String.to_atom(k), v}
    end)
  end

  defp atomise_content(c), do: c

  defp turns_of(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{"turns" => turns}} -> turns
        _ -> []
      end
    end)
    |> Enum.map(&atomise_turn/1)
    |> Enum.uniq_by(fn t -> {t.meta[:step], t.role, t.meta[:tool_name], t.at} end)
    |> Enum.sort_by(fn t -> {t.at, if(t.role == "tool_call", do: 0, else: 1)} end)
  end

  defp done(turns) do
    turns
    |> Enum.reverse()
    |> Enum.find(fn
      %{role: "observation", meta: %{tool_name: "done"}, content: %{ok: true}} -> true
      _ -> false
    end)
  end

  defp call_params(%{content: c}) when is_binary(c) do
    case Jason.decode(c) do
      {:ok, %{"params" => p}} when is_map(p) -> p
      _ -> %{}
    end
  end

  defp call_params(_), do: %{}

  defp replay(job, turns) do
    root = "replay:#{job}:#{System.unique_integer([:positive])}"

    turns
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.each(fn
      [
        %{role: "tool_call", meta: %{step: s, tool_name: tool}} = call,
        %{role: "observation", meta: %{tool_name: tool}} = obs
      ]
      when tool != "done" ->
        Obligations.observe(root, job, tool, call_params(call), obs.content, s)

      _ ->
        :ok
    end)

    root
  end

  defp label(:unchecked), do: "unchecked"
  defp label({:grounded, _}), do: "grounded"
  defp label({:unverified, _}), do: "unverified"
  defp label({:contradicted, [%{kind: k} | _]}), do: "contradicted:#{k}"
  defp label(other), do: inspect(other)

  test "whole-store replay (CRANE_REPLAY_STORE)" do
    case System.get_env("CRANE_REPLAY_STORE") do
      nil ->
        :ok

      dir ->
        Obligations.ensure_table()

        rows =
          dir
          |> Path.join("job-*.jsonl")
          |> Path.wildcard()
          |> Enum.sort()
          |> Enum.flat_map(fn path ->
            job = Path.basename(path, ".jsonl")
            turns = turns_of(path)

            case done(turns) do
              %{content: %{value: v}} = d when is_map(v) ->
                text = v[:result]

                if is_binary(text) do
                  status = Map.get(d.meta, :done_status) || Crane.Jobs.DoneStatus.unstated()
                  root = replay(job, turns)
                  before = ReportCheck.check(text, turns, inherited: [])

                  after_ =
                    ReportCheck.check(text, turns,
                      inherited: [],
                      status: status,
                      open: Obligations.open(root),
                      requested: nil,
                      started:
                        max(Obligations.started_count(root), Obligations.artefact_count(root))
                    )

                  detail =
                    case after_ do
                      {:contradicted, evs} ->
                        evs |> Enum.map(&(&1.detail || &1.clause)) |> Enum.join(" / ")

                      _ ->
                        ""
                    end

                  [{job, status, label(before), label(after_), detail}]
                else
                  []
                end

              _ ->
                []
            end
          end)

        Enum.each(rows, fn {job, status, b, a, d} ->
          IO.puts("REPLAY|#{job}|#{status}|#{b}|#{a}|#{String.slice(d, 0, 200)}")
        end)

        flips = Enum.count(rows, fn {_, _, b, a, _} -> b != a end)
        IO.puts("REPLAY_SUMMARY|rows=#{length(rows)}|flips=#{flips}")

        dir
        |> Path.join("conversations/*.jsonl")
        |> Path.wildcard()
        |> Enum.sort()
        |> Enum.each(fn path ->
          conv = Path.basename(path, ".jsonl")

          path
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.each(fn line ->
            case Jason.decode(line) do
              {:ok, %{"role" => "user", "text" => text}} when is_binary(text) ->
                case Obligations.requested_outputs(text) do
                  nil ->
                    :ok

                  n ->
                    IO.puts(
                      "COUNT|#{conv}|#{n}|#{text |> String.replace("\n", " ") |> String.slice(0, 160)}"
                    )
                end

              _ ->
                :ok
            end
          end)
        end)

        assert is_list(rows)
    end
  end
end
