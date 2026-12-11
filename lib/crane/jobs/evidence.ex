# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.Evidence do
  @moduledoc """
  Builds evidence units from successful tool observations in a job's turns and checks the
  claims in its reasoning against them. Each unit records the tool, its step, the result text,
  the arguments that were supplied, and whether the tool is a readout or read-only call. A
  claim counts as supported when its anchors (quoted text, versions, numbers, paths,
  identifiers, or snake_case names) appear in a readout result and were not already present in
  the arguments. Claims about effects or promises are never accepted from tool output, and
  clauses that no evidence source covers are reported as unsupported.
  - units/2 builds the evidence list from a turn list and returns an empty list for other
    input.
  - support/2 finds a unit that backs a clause, and action_support/2 does the same for claims
    of having read or searched.
  - partition/3 splits clauses into unsupported and supported lists, pairing each supported
    clause with its evidence ref.
  """

  alias Crane.ExpertiseDirectoryServer

  @enforce_keys [:ref, :tool, :step]
  defstruct [
    :ref,
    :tool,
    :step,
    :at,
    readout?: false,
    read?: false,
    text: "",
    supplied: "",
    call: ""
  ]

  @path_re ~r<(?:/[\w.\-]+){2,}|[\w.\-]+(?:/[\w.\-]+)+\.[A-Za-z0-9]{1,10}>
  @uuid_re ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  @job_re ~r/\bjob-\d+(?:-[0-9a-f]+)?\b/

  @quoted_re ~r/[`'"\x{201c}\x{201d}\x{2018}\x{2019}]([^`'"\x{201c}\x{201d}\x{2018}\x{2019}\n]{2,80}?)[`'"\x{201c}\x{201d}\x{2018}\x{2019}]/u
  @version_re ~r/\b\d+(?:\.\d+){1,3}\b/
  @number_re ~r/(?<![\w.])\d{2,}(?![\w.])/
  @alnum_re ~r/\b(?=[A-Za-z0-9_]*[A-Za-z])(?=[A-Za-z0-9_]*\d)[A-Za-z0-9_]{3,}\b/
  @snake_re ~r/\b[a-z][a-z0-9]*(?:_[a-z0-9]+)+\b/
  @caps_re ~r/\b[A-Z]{3,}\b/

  @effect_or_promise_re ~r/\b(?:has|have|had|was|were)\s+(?:been\s+|now\s+|already\s+|just\s+)?(?:successfully\s+)?(?:generated|rendered|sent|delivered|submitted|queued|uploaded|downloaded|posted|dispatched|delegated|spawned|processed|completed|created|saved|written|transmitted|attached|extracted|stored|recorded|executed|run|started|stopped|restarted|deployed|installed|uninstalled|enabled|disabled|configured|registered|retracted|upgraded|updated|changed|fixed|applied|removed|deleted|notified)\b|\b(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|now\s+)?(?:successfully\s+)?(?:generated|rendered|sent|delivered|submitted|queued|uploaded|posted|dispatched|delegated|spawned|created|saved|wrote|written|transmitted|attached|checked|verified|confirmed|recorded|ran|executed|started|stopped|restarted|deployed|installed|enabled|disabled|configured|registered|upgraded|updated|changed|fixed|applied|removed|deleted|notified)\b|\bsuccessfully\b|\bdelivered\b|\b(?:I|we)(?:'ll|\s+will|'m|\s+am)\b/i

  @type t :: %__MODULE__{
          ref: String.t(),
          tool: String.t(),
          step: non_neg_integer() | nil,
          at: term(),
          readout?: boolean(),
          read?: boolean(),
          text: String.t(),
          supplied: String.t(),
          call: String.t()
        }

  @spec units([map()] | term(), keyword()) :: [t()]
  def units(turns, opts \\ [])

  def units(turns, opts) when is_list(turns) do
    readout_fn = Keyword.get(opts, :readout_fn, &readout?/1)
    read_fn = Keyword.get(opts, :read_fn, &read_call?/2)

    calls = Enum.filter(turns, &(&1.role == "tool_call"))
    supplied_by_step = Map.new(calls, fn t -> {step_of(t), render(t.content)} end)
    params_by_step = Map.new(calls, fn t -> {step_of(t), params_of(t.content)} end)

    turns
    |> Enum.filter(fn t ->
      t.role == "observation" and is_binary(tool_of(t)) and tool_of(t) != "done" and
        ok?(t.content) and
        Crane.Jobs.NumberProvenance.evidence?(t)
    end)
    |> Enum.map(fn t ->
      tool = tool_of(t)
      step = step_of(t)
      params = Map.get(params_by_step, step, %{})

      %__MODULE__{
        ref: "#{tool}@#{step || "?"}",
        tool: tool,
        step: step,
        at: Map.get(t, :at),
        readout?: safe_bool(readout_fn, tool),
        read?: safe_bool2(read_fn, tool, params),
        text: t.content |> value_of() |> render() |> normalise(),
        supplied: supplied_by_step |> Map.get(step, "") |> normalise(),
        call: normalise(tool <> " " <> flat(params))
      }
    end)
  rescue
    e ->
      Crane.FailSoft.record("evidence.units", e)
      []
  end

  def units(_, _), do: []

  @spec support(String.t(), [t()]) :: t() | nil
  def support(clause, units) when is_binary(clause) and is_list(units) do
    {subject, attribute} = anchors(clause)

    if attribute == [] or Regex.match?(@effect_or_promise_re, clause) do
      nil
    else
      Enum.find(units, fn u ->
        u.readout? and Enum.all?(subject ++ attribute, &has?(u.text, &1)) and
          Enum.any?(attribute, &(not has?(u.supplied, &1)))
      end)
    end
  rescue
    _ -> nil
  end

  def support(_, _), do: nil

  @spec partition([String.t()], [t()], keyword()) :: {[String.t()], [{String.t(), String.t()}]}
  def partition(clauses, units, opts \\ []) when is_list(clauses) do
    conversation = Keyword.get(opts, :conversation, [])
    actions? = Keyword.get(opts, :actions, false)
    records = Keyword.get(opts, :records, [])
    referent = Keyword.get(opts, :referent, fn _ -> nil end)

    Enum.reduce(clauses, {[], []}, fn clause, {unsupported, supported} ->
      source =
        case source_of(clause, units, conversation, actions?) do
          nil when records != [] ->
            case Crane.Jobs.RecordEvidence.support(clause, records, referent) do
              %Crane.Jobs.RecordEvidence{ref: ref} -> ref
              _ -> nil
            end

          ref ->
            ref
        end

      case source do
        ref when is_binary(ref) -> {unsupported, [{clause, ref} | supported]}
        nil -> {[clause | unsupported], supported}
      end
    end)
    |> then(fn {u, s} -> {Enum.reverse(u), Enum.reverse(s)} end)
  end

  defp source_of(clause, units, conversation, actions?) do
    case Crane.Jobs.ConversationEvidence.check(clause, conversation) do
      {:supported, ref} ->
        ref

      {:unsupported, _} ->
        nil

      :none ->
        case support(clause, units) do
          %__MODULE__{ref: ref} ->
            ref

          nil ->
            case actions? && action_support(clause, units) do
              %__MODULE__{ref: ref} -> ref <> " (ran)"
              _ -> nil
            end
        end
    end
  end

  @spec readout_ref?(String.t()) :: boolean()
  def readout_ref?(line) when is_binary(line) do
    ref = line |> String.split(" ← ") |> List.last()
    Regex.match?(~r/\A[\w.\-]+@\d+\z/, ref)
  end

  def readout_ref?(_), do: false

  @action_re ~r/\b(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|also\s+|first\s+|now\s+|then\s+|personally\s+)?(?<verb>checked|read|re-read|reviewed|looked\s+(?:at|up|into|through|over)|searched(?:\s+for|\s+through)?|inspected|queried|pulled(?:\s+up)?|consulted|examined|went\s+(?:through|over))\s+(?<object>[^.;:!?\n\x{2014}\x{2013}]{1,80})/iu
  @action_head_re ~r/\b(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|also\s+|first\s+|now\s+|then\s+|personally\s+)?(?:checked|read|re-read|reviewed|looked\s+(?:at|up|into|through|over)|searched(?:\s+for|\s+through)?|inspected|queried|pulled(?:\s+up)?|consulted|examined|went\s+(?:through|over))\b/iu
  @object_stop ~w(the a an actual real relevant your my our its their those these this that all both every each
                  current latest last recent stored saved full original exact earlier previous own whole again
                  first carefully directly also it them what which there here for into at with from on in of and
                  to again everything anything something more any some just only same other another very by)

  @spec action_support(String.t(), [t()]) :: t() | nil
  def action_support(clause, units) when is_binary(clause) and is_list(units) do
    with %{"object" => object} <- Regex.named_captures(@action_re, clause),
         false <- String.contains?(clause, "?"),
         true <- action_only?(clause, object),
         {subject, []} <- anchors(clause),
         rest = String.replace(clause, @action_head_re, " ", global: false),
         false <- Regex.match?(@effect_or_promise_re, rest),
         [_ | _] = words <- object_words(object) do
      Enum.find(units, fn u ->
        u.read? and not empty_result?(u.text) and
          Enum.any?(words, &(&1 in call_words(u.call))) and
          Enum.all?(subject, &(has?(u.call, &1) or has?(u.text, &1)))
      end)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def action_support(_, _), do: nil

  @finding_re ~r/\A\s*(?:that|whether|if|how|why|what)\b|\b(?:and|but|so|which|where|whether|because|since|while|found|find|finds|saw|see|sees|show(?:s|ed|ing)?|confirm(?:s|ed|ing)?|reveal(?:s|ed|ing)?|indicat(?:es|ed|ing)|is|are|was|were|has|had|does|did|no|not|nothing|none|never)\b/iu
  @prefix_claim_re ~r/\b(?:is|are|was|were|has|have|had|did|does|do|shows?|showed|found|seems?|said|says|came|ranked|scored)\b/iu

  defp action_only?(clause, object) do
    [prefix | _] = String.split(clause, @action_head_re, parts: 2)
    prefix = String.trim(prefix)

    not Regex.match?(@finding_re, object) and
      (prefix == "" or
         (String.length(prefix) <= 80 and Regex.match?(~r/[:,\x{2014}\x{2013}\-]\z/u, prefix) and
            not Regex.match?(@prefix_claim_re, prefix)))
  end

  defp object_words(object) do
    object
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
    |> Enum.take_while(&(&1 not in ~w(and but so because since then which that while to)))
    |> Enum.reject(&(&1 in @object_stop or String.length(&1) < 3))
    |> Enum.map(&fold/1)
    |> Enum.uniq()
  end

  defp call_words(call) do
    call
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.map(&fold/1)
  end

  defp fold(w) do
    cond do
      String.ends_with?(w, "ies") and String.length(w) > 4 ->
        String.slice(w, 0..-4//1) <> "y"

      String.ends_with?(w, ~w(ches shes sses xes)) ->
        String.slice(w, 0..-3//1)

      String.ends_with?(w, "s") and not String.ends_with?(w, "ss") and String.length(w) > 3 ->
        String.slice(w, 0..-2//1)

      true ->
        w
    end
  end

  defp empty_result?(text),
    do: String.trim(text) in ["", "nil", "[]", "%{}", "\"\"", "{}", "null"]

  @spec anchors(String.t()) :: {[String.t()], [String.t()]}
  def anchors(clause) when is_binary(clause) do
    subject =
      [@path_re, @uuid_re, @job_re]
      |> Enum.flat_map(&(Regex.scan(&1, clause) |> Enum.map(fn [m | _] -> m end)))
      |> Enum.uniq()

    rest = Enum.reduce(subject, clause, &String.replace(&2, &1, " "))

    attribute =
      [
        @quoted_re |> Regex.scan(rest) |> Enum.map(fn [_, t] -> t end),
        @version_re |> Regex.scan(rest) |> Enum.map(&hd/1),
        @number_re |> Regex.scan(rest) |> Enum.map(&hd/1),
        @alnum_re |> Regex.scan(rest) |> Enum.map(&hd/1),
        @snake_re |> Regex.scan(rest) |> Enum.map(&hd/1),
        @caps_re |> Regex.scan(rest) |> Enum.map(&hd/1)
      ]
      |> List.flatten()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or &1 in subject or tool_name?(&1)))
      |> Enum.uniq()

    attribute =
      Enum.reject(attribute, fn a ->
        Enum.any?(attribute, &(&1 != a and String.contains?(&1, a)))
      end)

    {subject, attribute}
  end

  @spec readout?(String.t()) :: boolean()
  def readout?(tool) when is_binary(tool) do
    case ExpertiseDirectoryServer.dispatch(tool) do
      {:direct, _actor, module} ->
        match?(%Crane.Tool.Manifest{readout: true}, Crane.Tool.Manifest.of(module))

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def readout?(_), do: false

  @spec read_call?(String.t(), map()) :: boolean()
  def read_call?(tool, params) when is_binary(tool) and is_map(params) do
    case ExpertiseDirectoryServer.resolve_tool_module(tool) do
      nil -> false
      module -> Crane.Tool.Manifest.read_only?(Crane.Tool.Manifest.of(module), params)
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def read_call?(_, _), do: false

  defp has?(text, anchor) do
    Regex.match?(~r/(?<![\w.])#{Regex.escape(normalise(anchor))}(?![\w]|\.\w)/u, text)
  end

  defp tool_name?(token) do
    ExpertiseDirectoryServer.tool_registered?(token)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_bool(fun, tool) do
    fun.(tool) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_bool2(fun, tool, params) do
    fun.(tool, params) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp params_of(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"params" => %{} = p}} -> p
      _ -> %{}
    end
  end

  defp params_of(%{"params" => %{} = p}), do: p
  defp params_of(%{params: %{} = p}), do: p
  defp params_of(_), do: %{}
  defp flat(%{} = m), do: Enum.map_join(m, " ", fn {_k, v} -> flat(v) end)
  defp flat(l) when is_list(l), do: Enum.map_join(l, " ", &flat/1)
  defp flat(v) when is_binary(v), do: v
  defp flat(v), do: inspect(v)

  defp value_of(%{value: v}), do: v
  defp value_of(%{"value" => v}), do: v
  defp value_of(other), do: other

  defp render(v) when is_binary(v), do: v
  defp render(v), do: inspect(v, limit: :infinity, printable_limit: :infinity)

  defp normalise(text), do: text |> String.replace(~r/\s+/u, " ") |> String.downcase()

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step)
  defp step_of(_), do: nil

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false
end
