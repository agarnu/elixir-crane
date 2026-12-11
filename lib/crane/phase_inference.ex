# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseInference do
  @moduledoc """
  Classifies agent activity into the ordered phases exploration, coordination, exploitation,
  checking, and decision. It maps tool names to phases through a fixed table and classifies
  shell commands by pattern: checks and tests as checking, mutating commands as exploitation,
  and read-only binaries as exploration. It also infers a phase from a sequence of tool calls,
  from the most common recent phase, or from turn records, parses phase declarations from free
  text, and computes transition statistics (forward, backward, lateral moves) for a phase
  sequence.
  - phases/0 and phase_index/1 expose the ordered phase list and each phase's position.
  - classify_tool/2 returns the phase for one tool name, optionally with a shell command.
  - infer_sequence/1 and infer_current/2 derive a collapsed phase sequence and the dominant
    recent phase.
  - parse_self_report/1 reads an explicit phase tag or a phrase like "entering checking phase"
    from text.
  - artifact_phase/1 and coherence/1 infer a phase from turn records and summarize how a phase
    sequence moves over time.
  """

  @phases [:exploration, :coordination, :exploitation, :checking, :decision]

  @tool_map %{
    "find_capability" => :exploration,
    "file_read" => :exploration,
    "bootstrap_scan" => :exploration,
    "delegate" => :coordination,
    "spawn_actor" => :coordination,
    "create_initiative" => :coordination,
    "file_write" => :exploitation,
    "llm_complete" => :exploitation,
    "llm_generate" => :exploitation,
    "patch_skill" => :exploitation,
    "vendor_model" => :exploitation,
    "calculate" => :exploitation,
    "data_analysis" => :exploitation,
    "verify" => :checking,
    "evaluate" => :checking,
    "reflexion_loop" => :checking,
    "done" => :decision
  }
  @check_cmd ~r/\b(mix\s+test|pytest|diff\b|--version\b|healthz|curl\s+[^|]*\/(health|status))\b/
  @mutate_cmd ~r/(^|[;&|]\s*)(rm|mv|cp|mkdir|touch|tee|chmod|chown|ln|pip3?|npm|apt(-get)?|sed\s+-i|git\s+(add|commit|push|checkout))\b|>>?\s*\S/
  @readonly_bins ~w(ls cat grep head tail find wc stat du df ps env which pwd file tree sort uniq jq echo)

  @spec phases() :: [atom()]
  def phases, do: @phases

  @spec phase_index(atom()) :: non_neg_integer()
  def phase_index(phase),
    do:
      Enum.find_index(@phases, &(&1 == phase)) ||
        raise(ArgumentError, "unknown phase #{inspect(phase)}")

  @spec classify_tool(String.t(), String.t() | nil) :: atom()
  def classify_tool(tool_name, command \\ nil)
  def classify_tool(nil, _), do: :unknown

  def classify_tool(tool_name, command) do
    name = String.replace(tool_name, "-", "_")

    cond do
      name == "shell_exec" -> classify_shell(command)
      phase = Map.get(@tool_map, name) -> phase
      true -> :unknown
    end
  end

  defp classify_shell(nil), do: :exploitation

  defp classify_shell(command) do
    first_bin =
      command
      |> String.trim()
      |> String.split(~r/\s+/, parts: 2)
      |> List.first()
      |> Kernel.||("")

    cond do
      Regex.match?(@check_cmd, command) -> :checking
      Regex.match?(@mutate_cmd, command) -> :exploitation
      first_bin in @readonly_bins -> :exploration
      true -> :exploitation
    end
  end

  @spec infer_sequence([String.t() | {String.t(), String.t() | nil}]) :: [atom()]
  def infer_sequence(tools) do
    tools
    |> Enum.map(fn
      {name, cmd} -> classify_tool(name, cmd)
      name -> classify_tool(name)
    end)
    |> Enum.reject(&(&1 == :unknown))
    |> collapse()
  end

  @spec infer_current([String.t() | {String.t(), String.t() | nil}], pos_integer()) :: atom()
  def infer_current(tools, window \\ 5) do
    recent =
      tools
      |> Enum.take(-window)
      |> Enum.map(fn
        {name, cmd} -> classify_tool(name, cmd)
        name -> classify_tool(name)
      end)
      |> Enum.reject(&(&1 == :unknown))

    case recent do
      [] ->
        :unknown

      phases ->
        phases
        |> Enum.frequencies()
        |> Enum.max_by(fn {phase, count} ->
          last_seen =
            length(phases) - 1 - (phases |> Enum.reverse() |> Enum.find_index(&(&1 == phase)))

          {count, last_seen}
        end)
        |> elem(0)
    end
  end

  @spec parse_self_report(String.t()) :: {:ok, atom()} | :none
  def parse_self_report(text) when is_binary(text) do
    inline = Regex.run(~r/\[phase:\s*(\w+)\s*\]/i, text)

    natural =
      Regex.run(
        ~r/(?:moving (?:in)?to|entering|now in|beginning|starting)(?:\s+\w+){0,2}?\s+(exploration|coordination|exploitation|checking|decision)\s+phase/i,
        text
      )

    with [_, raw] <- inline || natural,
         phase = String.downcase(raw) |> String.to_existing_atom(),
         true <- phase in @phases do
      {:ok, phase}
    else
      _ -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @spec artifact_phase([map()]) :: atom()
  def artifact_phase(turns) when is_list(turns) do
    obs_tools =
      for %{role: "observation"} = t <- turns,
          tn = tool_name_of(t),
          not is_nil(tn),
          do: {String.replace(tn, "-", "_"), t}

    has_obs? = fn name -> Enum.any?(obs_tools, fn {tn, _} -> tn == name end) end

    artifact? =
      Enum.any?(obs_tools, fn {tn, t} ->
        tn == "file_write" and not failed?(t)
      end)

    delegated? =
      Enum.any?(turns, fn t -> t[:role] == "tool_call" and tool_name_of(t) == "delegate" end)

    cond do
      has_obs?.("done") -> :decision
      has_obs?.("verify") or has_obs?.("evaluate") -> :checking
      artifact? -> :exploitation
      delegated? -> :coordination
      true -> :exploration
    end
  end

  defp tool_name_of(%{meta: meta}) when is_map(meta), do: meta[:tool_name] || meta["tool_name"]
  defp tool_name_of(_), do: nil

  defp failed?(%{meta: meta}) when is_map(meta),
    do: not is_nil(meta[:failure_class] || meta["failure_class"])

  defp failed?(_), do: false

  @spec coherence([atom()]) :: map()
  def coherence(phase_seq) when is_list(phase_seq) do
    collapsed = collapse(phase_seq)

    transitions = Enum.zip(collapsed, Enum.drop(collapsed, 1))

    {fwd, bwd, lat} =
      Enum.reduce(transitions, {0, 0, 0}, fn {a, b}, {f, w, l} ->
        cond do
          a == :coordination or b == :coordination -> {f, w, l + 1}
          phase_index(b) > phase_index(a) -> {f + 1, w, l}
          true -> {f, w + 1, l}
        end
      end)

    total = length(transitions)

    first_decision = Enum.find_index(phase_seq, &(&1 == :decision))

    post_decision =
      case first_decision do
        nil -> 0
        i -> length(phase_seq) - i - 1
      end

    %{
      length: length(phase_seq),
      runs: length(collapsed),
      distinct: collapsed |> Enum.uniq() |> length(),
      forward: fwd,
      backward: bwd,
      lateral: lat,
      backward_ratio: if(total == 0, do: 0.0, else: Float.round(bwd / total, 3)),
      ends_in_decision: List.last(collapsed) == :decision,
      post_decision_calls: post_decision
    }
  end

  defp collapse(seq), do: Enum.dedup(seq)
end
