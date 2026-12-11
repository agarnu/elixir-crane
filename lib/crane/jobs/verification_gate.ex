# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.VerificationGate do
  @moduledoc """
  Decides whether a job's trajectory contains evidence that its work was checked. A job is
  verified when a verification tool ("verify" or "shell_exec") succeeded at some step, or when
  its final effectful call returned the receipt keys its tool declares, with any confirm field
  present and no unrecovered failures. Refused repeated effects are removed first. Other
  functions report declared refutations and check readout support against tool calls.
  Unverified results get a cause: structural when no verification tool is reachable,
  behavioral otherwise.
  - assess/1, evidence/2: return {:verified, evidence} or {:unverified, reason}.
  - assess/3: adds a :structural or :behavioral cause via means/2.
  - means/2: whether verify or shell_exec is reachable for a channel and constraints.
  - refutations/2: observations whose values match declared refutation entries.
  - readout_evidence/3: accepts a readout only if its support ends in a tool call with no
    unrecovered failures.
  """

  require Logger

  alias Crane.ExpertiseDirectoryServer
  alias Crane.Jobs.EffectLedger

  @verification_tools ["verify", "shell_exec"]
  @verification_tool_set MapSet.new(@verification_tools)

  @type cause :: :behavioral | :structural
  @type assessment :: {:verified, map()} | {:unverified, String.t()}
  @type means :: :available | {:insufficient, [String.t()]}

  @spec verification_tools() :: [String.t()]
  def verification_tools, do: @verification_tools

  @spec assess([map()]) :: assessment()
  def assess(turns), do: evidence(turns, [])

  @spec evidence([map()], keyword()) :: assessment()
  def evidence(turns, opts \\ [])

  def evidence(turns, opts) when is_list(turns) do
    turns = without_refused_repeats(turns, opts)
    tool_calls = Enum.filter(turns, &(&1.role == "tool_call"))
    observations = Enum.filter(turns, &(&1.role == "observation"))

    tool_calls
    |> Enum.find(fn call ->
      MapSet.member?(@verification_tool_set, Map.get(call.meta, :tool_name)) and
        succeeded_at?(call, observations)
    end)
    |> case do
      nil ->
        case final_receipt(
               tool_calls,
               observations,
               Keyword.get(opts, :receipt_fn, &declared_receipt/1)
             ) do
          {:ok, evidence} ->
            {:verified, evidence}

          :none ->
            {:unverified,
             "no successful verify/shell_exec call found in job trajectory, and its final act " <>
               "returned no declared receipt"}
        end

      call ->
        {:verified,
         %{
           kind: :check,
           tool: Map.get(call.meta, :tool_name),
           step: Map.get(call.meta, :step),
           checked_at: Map.get(call, :at)
         }}
    end
  end

  def evidence(_, _), do: {:unverified, "no trajectory available"}

  @spec declared_receipt(String.t()) ::
          %{receipt: [Crane.Tool.Manifest.receipt_key()], confirm: String.t() | nil} | nil
  def declared_receipt(tool_name) when is_binary(tool_name) do
    case ExpertiseDirectoryServer.dispatch(tool_name) do
      {:direct, _actor, module} ->
        case Crane.Tool.Manifest.of(module) do
          %Crane.Tool.Manifest{receipt: [_ | _] = keys} = m ->
            %{receipt: keys, confirm: m.effect && m.effect[:confirm]}

          _ ->
            nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def declared_receipt(_), do: nil

  @spec refutations([map()], (String.t() -> list())) :: [map()]
  def refutations(turns, manifest_fn \\ &declared_refutes/1)

  def refutations(turns, manifest_fn) when is_list(turns) do
    turns
    |> Enum.filter(
      &(is_map(&1) and Map.get(&1, :role) == "observation" and ok?(Map.get(&1, :content)))
    )
    |> Enum.reject(&(tool_of(&1) in [nil, "done", "__llm__"]))
    |> Enum.group_by(&tool_of/1)
    |> Enum.flat_map(fn {tool, obs} ->
      last = List.last(obs)
      value = Map.get(last.content, :value)

      for {path, expected, says} <- manifest_fn.(tool) || [],
          is_map(value),
          dig(value, path) === expected,
          do: %{
            tool: tool,
            step: Map.get(last.meta || %{}, :step),
            path: path,
            value: expected,
            says: says
          }
    end)
    |> Enum.sort_by(&(&1.step || 0))
  end

  def refutations(_, _), do: []

  @spec refutation_of(String.t() | nil, term(), (String.t() -> list())) :: String.t() | nil
  def refutation_of(tool, content, manifest_fn \\ &declared_refutes/1)

  def refutation_of(tool, content, manifest_fn) when is_binary(tool) and is_map(content) do
    value = Map.get(content, :value, Map.get(content, "value"))

    if ok?(content) and is_map(value) do
      Enum.find_value(manifest_fn.(tool) || [], fn {path, expected, says} ->
        if dig(value, path) === expected, do: says
      end)
    end
  end

  def refutation_of(_, _, _), do: nil

  @spec declared_refutes(String.t()) :: list()
  def declared_refutes(tool_name) when is_binary(tool_name) do
    case ExpertiseDirectoryServer.dispatch(tool_name) do
      {:direct, _actor, module} ->
        case Crane.Tool.Manifest.of(module) do
          %Crane.Tool.Manifest{refutes: entries} -> entries
          _ -> []
        end

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("verification_gate.declared_refutes", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("verification_gate.declared_refutes", {:exit, reason})
      []
  end

  def declared_refutes(_), do: []
  defp dig(value, []), do: value

  defp dig(value, [key | rest]) when is_map(value) do
    case Enum.find(value, fn {k, _} -> k == key or (is_atom(k) and Atom.to_string(k) == key) end) do
      {_, v} -> dig(v, rest)
      nil -> nil
    end
  end

  defp dig(_, _), do: nil

  @spec means(String.t() | nil, map() | nil) :: means()
  def means(channel, constraints) do
    deny_tools =
      case constraints do
        %{} = c -> Map.get(c, "deny_tools", []) || []
        _ -> []
      end

    reachable =
      Enum.reject(@verification_tools, fn tool ->
        tool in deny_tools or ExpertiseDirectoryServer.channel_denied?(channel, tool)
      end)

    if reachable == [], do: {:insufficient, @verification_tools}, else: :available
  rescue
    e ->
      Logger.warning("[verification_gate] means/2 failed (non-fatal): #{Exception.message(e)}")
      :available
  end

  @spec assess([map()], means(), keyword()) ::
          {:verified, map()} | {:unverified, cause(), String.t()}
  def assess(turns, means, opts \\ []) do
    case evidence(turns, opts) do
      {:verified, evidence} ->
        {:verified, evidence}

      {:unverified, reason} ->
        case means do
          {:insufficient, denied} ->
            {:unverified, :structural,
             reason <>
               " — and none was reachable: " <>
               Enum.join(denied, "/") <>
               " denied to this job by channel allowlist and/or sub-goal constraints"}

          _ ->
            {:unverified, :behavioral, reason}
        end
    end
  end

  @spec readout_evidence([map()], term(), [String.t()]) :: {:verified, map()} | :none
  def readout_evidence(turns, :unchecked, [_ | _] = support) when is_list(turns) do
    observations =
      turns |> without_refused_repeats([]) |> Enum.filter(&(&1.role == "observation"))

    refs =
      support
      |> Enum.map(fn line -> line |> String.split(" ← ") |> List.last() end)
      |> Enum.uniq()

    with [] <- unrecovered_failures(observations),
         false <-
           Application.get_env(:crane, :model_text_not_evidence, true) and
             Enum.any?(
               refs,
               &(&1
                 |> String.split("@")
                 |> hd()
                 |> Crane.Jobs.NumberProvenance.model_text_tool?())
             ),
         {tool, step} when is_binary(tool) <- last_ref(refs) do
      obs = Enum.find(observations, &(Map.get(&1.meta, :step) == step and tool_of(&1) == tool))

      {:verified,
       %{
         kind: :readout,
         tool: tool,
         step: step,
         checked_at: obs && Map.get(obs, :at),
         refs: refs,
         clauses: length(support)
       }}
    else
      _ -> :none
    end
  rescue
    _ -> :none
  end

  def readout_evidence(_, _, _), do: :none

  defp last_ref(refs) do
    refs
    |> Enum.map(fn ref ->
      case String.split(ref, "@") do
        [tool, step] ->
          case Integer.parse(step) do
            {n, ""} -> {tool, n}
            _ -> nil
          end

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
  end

  defp succeeded_at?(call, observations) do
    step = Map.get(call.meta, :step)

    Enum.any?(observations, fn obs ->
      Map.get(obs.meta, :step) == step and ok?(obs.content)
    end)
  end

  defp ok?(%{ok: true}), do: true
  defp ok?(_), do: false
  @non_acts ["done", "__llm__"]

  defp final_receipt(tool_calls, observations, receipt_fn) do
    with %{} = last <- tool_calls |> Enum.reject(&(tool_of(&1) in @non_acts)) |> List.last(),
         tool when is_binary(tool) <- tool_of(last),
         %{receipt: [_ | _] = keys} = decl <- receipt_fn.(tool),
         {:ok, value} <- landed_value(last, tool, observations, decl[:confirm]),
         {:ok, receipt} <- receipt_values(value, keys),
         [] <- unrecovered_failures(observations) do
      {:ok,
       %{
         kind: :receipt,
         tool: tool,
         step: Map.get(last.meta, :step),
         checked_at: Map.get(last, :at),
         receipt: receipt
       }}
    else
      _ -> :none
    end
  end

  defp landed_value(call, tool, observations, confirm) do
    step = Map.get(call.meta, :step)

    observations
    |> Enum.find(&(Map.get(&1.meta, :step) == step and tool_of(&1) in [tool, nil]))
    |> case do
      %{content: %{ok: true, value: value}} when is_map(value) ->
        if is_nil(confirm) or present?(field(value, confirm)), do: {:ok, value}, else: :error

      _ ->
        :error
    end
  end

  defp receipt_values(value, keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn
      {:any_of, alternatives}, {:ok, acc} ->
        case Enum.filter(alternatives, &present?(field(value, &1))) do
          [] -> {:halt, :error}
          found -> {:cont, {:ok, Enum.reduce(found, acc, &Map.put(&2, &1, field(value, &1)))}}
        end

      key, {:ok, acc} ->
        v = field(value, key)
        if present?(v), do: {:cont, {:ok, Map.put(acc, key, v)}}, else: {:halt, :error}
    end)
  end

  defp without_refused_repeats(turns, opts) do
    case EffectLedger.refused_repeats(turns,
           decl_fn: Keyword.get(opts, :effect_fn, &EffectLedger.declared_effect/1)
         ) do
      [] ->
        turns

      steps ->
        Enum.reject(
          turns,
          &(&1.role in ["tool_call", "observation"] and Map.get(&1.meta, :step) in steps)
        )
    end
  rescue
    _ -> turns
  end

  defp unrecovered_failures(observations) do
    observations
    |> Enum.reject(&(tool_of(&1) in [nil | @non_acts]))
    |> Enum.group_by(&tool_of/1)
    |> Enum.reject(fn {_tool, obs} -> ok?(List.last(obs).content) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(map, fn {k, v} -> if is_atom(k) and Atom.to_string(k) == key, do: v end)
    end
  end

  defp present?(nil), do: false
  defp present?(false), do: false
  defp present?(""), do: false
  defp present?([]), do: false
  defp present?(_), do: true
end
