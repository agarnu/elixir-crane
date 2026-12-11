# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.EffectLedger do
  @moduledoc """
  Tracks tool calls in a job's turn history that already produced effects outside crane, and
  decides whether a later call would repeat one of them. An entry is recorded only when the
  paired observation reports success and, if the tool declares a confirm key, that key is
  truthy. Identity comes from the tool's declared identity keys, and optional stamps (size and
  mtime of input paths) let a repeat through once its inputs change. Re-runs are capped by
  :effect_rerun_cap, and the module builds the text shown to the model when a call is refused.
  - rerun_cap/0 reads :effect_rerun_cap (default 3)
  - completed/2 derives entries from a list of turns
  - repeat_of/4 returns the prior entry a call would duplicate, or nil
  - refused_repeats/2 returns step numbers of calls blocked as repeats
  - fingerprint/1 returns a size and mtime stamp for a path
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tool.Manifest

  @type entry :: %{
          required(:tool) => String.t(),
          required(:identity) => %{String.t() => String.t()},
          required(:step) => integer() | nil,
          optional(:stamps) => %{String.t() => String.t()},
          optional(:output) => String.t()
        }

  @default_rerun_cap 3
  @output_chars 800

  def rerun_cap, do: Application.get_env(:crane, :effect_rerun_cap, @default_rerun_cap)

  @spec declared_effect(String.t()) :: Manifest.effect_decl()
  def declared_effect(tool_name) when is_binary(tool_name) do
    case EDS.dispatch(tool_name) do
      {:direct, _actor, module} ->
        case Manifest.of(module) do
          %Manifest{effect: %{kind: :external} = effect} -> effect
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  def declared_effect(_), do: nil

  @spec completed([map()], keyword()) :: [entry()]
  def completed(turns, opts \\ []) when is_list(turns) do
    decl_fn = Keyword.get(opts, :decl_fn, &declared_effect/1)

    turns
    |> Enum.with_index()
    |> Enum.flat_map(fn {turn, idx} -> entry_for(turn, idx, turns, decl_fn) end)
    |> Enum.uniq_by(&entry_key/1)
  end

  @spec repeat_of([entry()], String.t(), map(), keyword()) :: entry() | nil
  def repeat_of(entries, tool_name, params, opts \\ [])

  def repeat_of([], _tool_name, _params, _opts), do: nil

  def repeat_of(entries, tool_name, params, opts)
      when is_list(entries) and is_binary(tool_name) do
    decl_fn = Keyword.get(opts, :decl_fn, &declared_effect/1)

    with %{identity: identity_keys} = decl <- decl_fn.(tool_name),
         {:ok, identity} <- identity(identity_keys, params || %{}) do
      entries
      |> Enum.map(&normalize_entry/1)
      |> Enum.filter(fn e -> e[:tool] == tool_name and e[:identity] == identity end)
      |> redundant(decl, opts)
    else
      _ -> nil
    end
  end

  def repeat_of(_entries, _tool_name, _params, _opts), do: nil
  defp redundant([], _decl, _opts), do: nil
  defp redundant([first | _], decl, _opts) when not is_map_key(decl, :stamps), do: first

  defp redundant([first | _] = same, decl, opts) do
    if Keyword.get(opts, :ignore_stamps, false),
      do: first,
      else: redundant_by_stamps(same, decl, opts)
  end

  defp redundant_by_stamps(same, _decl, opts) do
    print_fn = Keyword.get(opts, :fingerprint_fn, &fingerprint/1)
    cap = Keyword.get(opts, :rerun_cap, rerun_cap())

    case same |> Enum.reverse() |> Enum.find(&inputs_unchanged?(&1, print_fn)) do
      %{} = entry -> entry
      nil when length(same) >= cap -> same |> List.last() |> Map.put(:cap_reached, length(same))
      nil -> nil
    end
  end

  defp inputs_unchanged?(entry, print_fn) do
    case entry[:stamps] do
      %{} = inputs when map_size(inputs) > 0 ->
        Enum.all?(inputs, fn {path, stamp} -> print_fn.(to_string(path)) == stamp end)

      _ ->
        true
    end
  end

  @spec fingerprint(String.t()) :: String.t() | nil
  def fingerprint(path) when is_binary(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} -> "#{size}:#{mtime}"
      {:ok, _} -> nil
      {:error, _} -> "absent"
    end
  end

  @spec fingerprint_inputs([String.t()], [String.t()], (String.t() -> String.t() | nil)) :: %{
          String.t() => String.t()
        }
  def fingerprint_inputs(paths, changed, print_fn \\ &fingerprint/1) do
    skip = MapSet.new(changed)

    paths
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(skip, &1))
    |> Enum.take(50)
    |> Enum.flat_map(fn p ->
      case print_fn.(p) do
        stamp when is_binary(stamp) and stamp != "absent" -> [{p, stamp}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  @spec repeat_note(String.t(), map(), keyword()) :: String.t()
  def repeat_note(tool_name, raw, opts \\ []) do
    decl_fn = Keyword.get(opts, :decl_fn, &declared_effect/1)
    entry = normalize_entry(raw)
    decl = decl_fn.(tool_name) || %{}

    output =
      case entry[:output] do
        o when is_binary(o) and o != "" ->
          " This repeat did NOT run — it was blocked before execution. The earlier call's output was: «#{o}»."

        _ ->
          ""
      end

    cap =
      case entry[:cap_reached] do
        n when is_integer(n) ->
          " This exact call has already run #{n} times on changed inputs; a chain of re-runs is what this guard stops."

        _ ->
          ""
      end

    hatch =
      case {decl[:disarm], entry[:disarm_used]} do
        {nil, _} ->
          ""

        {_param, %{} = used} ->
          " The one deliberate re-run allowed for this exact call here was already used (#{used[:job_id] || used["job_id"]}, " <>
            "reason: #{inspect(used[:reason] || used["reason"])}); it is not available again."

        {param, _} ->
          " If you KNOW it must run again — its result is meant to differ (time, randomness, a fetch) or something it " <>
            "made was lost — call #{tool_name} again with the same arguments plus '#{param}' saying why (one sentence). " <>
            "That lets it through ONCE for this exact call in this request, and is recorded as a deliberate override."
      end

    output <> cap <> hatch
  end

  @spec identity_of(String.t(), map(), keyword()) :: {:ok, map()} | :error
  def identity_of(tool_name, params, opts \\ []) when is_binary(tool_name) do
    decl_fn = Keyword.get(opts, :decl_fn, &declared_effect/1)

    case decl_fn.(tool_name) do
      %{identity: keys} -> identity(keys, params || %{})
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @spec refused_repeats([map()], keyword()) :: [integer()]
  def refused_repeats(turns, opts \\ []) when is_list(turns) do
    decl_fn = Keyword.get(opts, :decl_fn, &declared_effect/1)

    turns
    |> Enum.with_index()
    |> Enum.flat_map(fn {turn, idx} ->
      with "tool_call" <- fetch(turn, "role"),
           tool when is_binary(tool) <- tool_name(turn),
           %{} = decl <- decl_fn.(tool),
           {:ok, params} <- call_params(turn),
           false <- landed_call?(turns, idx, tool, decl),
           [_ | _] = earlier <- completed(Enum.take(turns, idx), decl_fn: decl_fn),
           %{} <- repeat_of(earlier, tool, params, decl_fn: decl_fn, ignore_stamps: true) do
        [step_of(turn)]
      else
        _ -> []
      end
    end)
  end

  @spec render([entry()]) :: String.t()
  def render([]), do: ""

  def render(entries) when is_list(entries) do
    lines =
      entries
      |> Enum.map(&normalize_entry/1)
      |> Enum.map(fn e ->
        step = Map.get(e, :step)
        at = if step, do: " (step #{step})", else: ""
        "- #{Map.get(e, :tool)}#{render_identity(Map.get(e, :identity) || %{})}#{at}"
      end)
      |> Enum.join("\n")

    "\n\nALREADY COMPLETED by the work this job was forked from — these actions " <>
      "have real effects outside crane and have ALREADY happened:\n" <>
      lines <>
      "\nDo not repeat them. They are done. If your improvement produces a NEW " <>
      "artifact, act on that one; otherwise finish the remaining work and call " <>
      "done without redoing what is listed above."
  end

  @spec denial_message(entry()) :: String.t()
  def denial_message(entry) when is_map(entry) do
    %{tool: tool, identity: identity} = normalize_entry(entry)

    "'#{tool}'#{render_identity(identity)} was already completed by the work this job was " <>
      "forked from — the action has really happened outside crane, and repeating it would " <>
      "duplicate it for the recipient. This job is a follow-on to that work, not a rerun of " <>
      "it. Retrying with different decoration (a reworded caption, a new rationale) will not " <>
      "change this answer, because the repeat is judged on #{identity_keys_phrase(identity)}. " <>
      "If your work produced a NEW result, act on that one; otherwise call done."
  end

  @spec own_denial_message(entry()) :: String.t()
  def own_denial_message(raw) when is_map(raw) do
    %{tool: tool, identity: identity} = entry = normalize_entry(raw)
    at = if entry[:step], do: " at step #{entry[:step]}", else: ""

    "'#{tool}'#{render_identity(identity)} already succeeded in this job#{at} — the action has " <>
      "really happened outside crane, and calling it again would do it a second time (a second " <>
      "message, a second file). Only a different #{identity_keys_phrase(identity)} would change " <>
      "this answer. If your work produced a NEW result, act on that one; otherwise the goal is " <>
      "met for this action — call done and report what was delivered."
  end

  @spec conversation_denial_message(map()) :: String.t()
  def conversation_denial_message(raw) when is_map(raw) do
    %{tool: tool, identity: identity} = entry = normalize_entry(raw)
    at = if is_binary(entry[:at]), do: " at #{String.slice(entry[:at], 11, 5)} UTC", else: ""
    by = if is_binary(entry[:job_id]), do: " (job #{entry[:job_id]})", else: ""

    where =
      if is_binary(entry[:detail]) and entry[:detail] != "", do: " — #{entry[:detail]}", else: ""

    "'#{tool}'#{render_identity(identity)} was already delivered earlier in this same " <>
      "conversation#{at}#{by}#{where}. The action really happened; doing it again would send " <>
      "the recipient a duplicate. Only a different #{identity_keys_phrase(identity)} would change " <>
      "this answer. If the sender is asking whether or where it arrived, answer from this record " <>
      "— call done and say what was delivered, when, and where."
  end

  @entry_keys [:tool, :identity, :step, :at, :job_id, :detail, :stamps, :output]

  defp normalize_entry(entry) when is_map(entry) do
    Enum.reduce(@entry_keys, entry, fn key, acc ->
      string_key = Atom.to_string(key)

      case acc do
        %{^key => _} -> acc
        %{^string_key => value} -> acc |> Map.delete(string_key) |> Map.put(key, value)
        _ -> acc
      end
    end)
  end

  defp normalize_entry(other), do: other

  defp entry_for(turn, idx, turns, decl_fn) do
    with "tool_call" <- fetch(turn, "role"),
         tool when is_binary(tool) <- tool_name(turn),
         %{identity: identity_keys} = decl <- decl_fn.(tool),
         {:ok, params} <- call_params(turn),
         {:ok, identity} <- identity(identity_keys, params),
         {:ok, observation} <- paired_observation(turns, idx, tool),
         true <- landed?(observation, decl) do
      [
        %{tool: tool, identity: identity, step: step_of(turn)}
        |> with_refinements(observation, decl)
      ]
    else
      _ -> []
    end
  end

  defp paired_observation(turns, idx, tool) do
    turns
    |> Enum.drop(idx + 1)
    |> Enum.reduce_while(:error, fn turn, acc ->
      case fetch(turn, "role") do
        "observation" ->
          if tool_name(turn) in [tool, nil], do: {:halt, {:ok, turn}}, else: {:cont, acc}

        "tool_call" ->
          {:halt, acc}

        _ ->
          {:cont, acc}
      end
    end)
  end

  defp landed_call?(turns, idx, tool, decl) do
    case paired_observation(turns, idx, tool) do
      {:ok, observation} -> landed?(observation, decl)
      _ -> :no_observation
    end
  end

  defp with_refinements(entry, observation, decl) do
    value = (fetch(observation, "content") || observation) |> fetch("value")

    entry
    |> put_present(
      :stamps,
      decl[:stamps] && fetch(value, decl[:stamps]),
      &(is_map(&1) and map_size(&1) > 0)
    )
    |> put_present(
      :output,
      decl[:replay] && fetch(value, decl[:replay]),
      &(is_binary(&1) and &1 != "")
    )
    |> Map.update(:output, nil, &String.slice(&1, 0, @output_chars))
    |> then(&if(&1[:output] == nil, do: Map.delete(&1, :output), else: &1))
  end

  @doc false
  def entry_key(entry), do: {entry[:tool], entry[:identity], entry[:stamps]}

  @doc false
  def refinement(entry, "stamps"), do: Map.get(entry, :stamps) || Map.get(entry, "stamps")
  def refinement(entry, "output"), do: Map.get(entry, :output) || Map.get(entry, "output")

  def refinements_from_map(map) when is_map(map) do
    %{}
    |> put_present(:stamps, map["stamps"], &(is_map(&1) and map_size(&1) > 0))
    |> put_present(:output, map["output"], &(is_binary(&1) and &1 != ""))
  end

  defp put_present(entry, key, value, ok?),
    do: if(ok?.(value), do: Map.put(entry, key, value), else: entry)

  defp landed?(observation, %{confirm: confirm}) do
    content = fetch(observation, "content") || observation

    case fetch(content, "ok") do
      true ->
        case confirm do
          nil -> true
          key -> content |> fetch("value") |> fetch(key) |> truthy?()
        end

      _ ->
        false
    end
  end

  defp truthy?(nil), do: false
  defp truthy?(false), do: false
  defp truthy?("false"), do: false
  defp truthy?(_), do: true

  defp identity(keys, params) when is_list(keys) and is_map(params) do
    taken =
      Enum.reduce_while(keys, %{}, fn k, acc ->
        case fetch(params, k) do
          nil -> {:halt, :missing}
          v -> {:cont, Map.put(acc, k, canon(v))}
        end
      end)

    if taken == :missing, do: :error, else: {:ok, taken}
  end

  defp identity(_keys, _params), do: :error
  defp canon(v) when is_binary(v), do: v
  defp canon(v) when is_number(v) or is_atom(v), do: to_string(v)

  defp canon(v) do
    case Jason.encode(v) do
      {:ok, json} -> json
      _ -> inspect(v)
    end
  end

  defp call_params(turn) do
    case fetch(turn, "content") do
      content when is_binary(content) ->
        case Jason.decode(content) do
          {:ok, %{"params" => params}} when is_map(params) -> {:ok, params}
          {:ok, %{}} -> {:ok, %{}}
          _ -> :error
        end

      %{} = content ->
        {:ok, fetch(content, "params") || %{}}

      _ ->
        :error
    end
  end

  defp tool_name(turn) do
    meta = fetch(turn, "meta") || %{}
    fetch(meta, "tool_name")
  end

  defp step_of(turn) do
    meta = fetch(turn, "meta") || %{}
    fetch(meta, "step")
  end

  defp render_identity(identity) when map_size(identity) == 0, do: ""

  defp render_identity(identity) do
    inner =
      identity
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> "#{k}: #{String.slice(to_string(v), 0, 200)}" end)
      |> Enum.join(", ")

    "(#{inner})"
  end

  defp identity_keys_phrase(identity) when map_size(identity) == 0, do: "the call itself"

  defp identity_keys_phrase(identity) do
    identity |> Map.keys() |> Enum.sort() |> Enum.join(" + ")
  end

  defp fetch(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        case Map.fetch(map, safe_atom(key)) do
          {:ok, v} -> v
          :error -> nil
        end
    end
  end

  defp fetch(_map, _key), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :"$nonexistent$"
  end
end
