# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RestrictionRefusal do
  @moduledoc """
  Records and summarizes refusals from the permission and sandbox layers. It turns denied tool
  outcomes into compact descriptions: sandbox construct denials from code_act results, shell
  policy blocks from shell_exec, and started processes that lacked the subprocess capability.
  Each refusal is appended to the job's event stream under a restriction_refused or
  restriction_passed type. Failures while recording are caught and logged without raising. It
  also turns stored denial events (channel, capability, mandate, store access, restriction)
  into a short view of the tool, what was refused, and any quoted lines.
  - note/5 classifies a tool outcome and appends it to the job's event log.
  - detect/3 builds the refusal description for code_act and shell_exec outcomes.
  - attempt/3 turns a stored denial event into a summary for a job.
  - watched_types/0 lists the denial event types this module tracks.
  - call_target/1 picks a short label for the target from call parameters.
  """

  alias Crane.EventLog

  @row_type "restriction_refused"
  @passed_type "restriction_passed"
  @watched ~w(channel_denied capability_denied mandate_denied store_access_denied restriction_refused restriction_passed)
  @quoted_lines 6
  @line_chars 160
  @max_what 8

  def type, do: @row_type

  def passed_type, do: @passed_type

  def watched_types, do: @watched

  def watched?(type) when is_binary(type), do: type in @watched
  def watched?(type) when is_atom(type), do: Atom.to_string(type) in @watched
  def watched?(_), do: false

  @spec note(String.t(), String.t(), map(), term(), keyword()) :: :ok
  def note(job_id, tool_name, params, outcome, opts \\ []) do
    case detect(tool_name, params, outcome) do
      nil ->
        :ok

      refusal ->
        payload = Map.put(refusal, :job_id, job_id)
        passed? = Map.get(refusal, :passed, false)

        case {Keyword.get(opts, :append), passed?} do
          {nil, false} -> EventLog.append("job:#{job_id}", "restriction_refused", payload)
          {nil, true} -> EventLog.append("job:#{job_id}", "restriction_passed", payload)
          {append, false} -> append.("job:#{job_id}", @row_type, payload)
          {append, true} -> append.("job:#{job_id}", @passed_type, payload)
        end

        :ok
    end
  rescue
    e ->
      Crane.FailSoft.record("restriction_refusal.note", e)
      :ok
  end

  @spec detect(String.t(), map(), term()) :: map() | nil
  def detect("code_act", params, {:ok, %{} = value}) do
    blocks =
      case value do
        %{denied: [_ | _] = d} ->
          [{d, Map.get(params, "code")}]

        %{transcript: [_ | _] = t} ->
          for %{denied: [_ | _] = d} = step <- t, do: {d, Map.get(step, :code)}

        _ ->
          []
      end

    case blocks do
      [] ->
        spawned_without_capability(params, value)

      _ ->
        entries =
          Enum.flat_map(blocks, fn {denied, code} -> Enum.map(denied, &entry(&1, code)) end)

        %{
          layer: "code_sandbox",
          tool: "code_act",
          what: entries |> Enum.map(& &1.what) |> Enum.uniq() |> Enum.take(@max_what),
          requires: entries |> Enum.map(& &1.requires) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
          lines:
            entries
            |> Enum.flat_map(&[&1.line, &1.use])
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> Enum.take(@quoted_lines),
          refused_constructs: length(entries),
          blocks: length(blocks)
        }
    end
  end

  def detect("shell_exec", params, {:error, :schema, message}) when is_binary(message) do
    if message == Crane.Tools.ShellExec.blocked_message() do
      %{
        layer: "shell_policy",
        tool: "shell_exec",
        what: ["command blocked by the shell policy"],
        requires: [],
        lines: [clip(to_string(Map.get(params, "command", "")))],
        refused_constructs: 1,
        blocks: 1
      }
    end
  end

  def detect(_tool, _params, _outcome), do: nil

  defp spawned_without_capability(params, value) do
    asked = params |> Map.get("capabilities", []) |> List.wrap() |> Enum.map(&to_string/1)

    effects =
      case value do
        %{transcript: [_ | _] = t} -> Enum.flat_map(t, &List.wrap(Map.get(&1, :side_effects)))
        _ -> List.wrap(Map.get(value, :side_effects))
      end

    started =
      for %{} = e <- effects, (Map.get(e, "kind") || Map.get(e, :kind)) == "process" do
        clip(to_string(Map.get(e, "target") || Map.get(e, :target) || "?"))
      end

    if started != [] and "subprocess" not in asked and
         Map.get(params, "sandbox", "workspace") != "none" do
      %{
        layer: "code_sandbox",
        tool: "code_act",
        passed: true,
        what: ["process started without the subprocess capability"],
        requires: ["subprocess"],
        lines:
          started |> Enum.uniq() |> Enum.take(@quoted_lines) |> Enum.map(&("started: " <> &1)),
        refused_constructs: 0,
        blocks: 1
      }
    end
  end

  defp entry(denied, code) do
    construct = to_string(Map.get(denied, "construct") || Map.get(denied, :construct) || "?")

    what =
      case Map.get(denied, "source") || Map.get(denied, :source) do
        nil ->
          construct

        source ->
          at =
            case Map.get(denied, "source_line") || Map.get(denied, :source_line) do
              n when is_integer(n) -> " (its line #{n})"
              _ -> ""
            end

          "#{String.split(construct, " (", parts: 2) |> hd()} via file #{source}#{at}"
      end

    %{
      what: what,
      requires: Map.get(denied, "requires") || Map.get(denied, :requires),
      line: source_line(code, Map.get(denied, "line") || Map.get(denied, :line)),
      use: source_line(code, Map.get(denied, "use_line") || Map.get(denied, :use_line))
    }
  end

  defp source_line(code, n) when is_binary(code) and is_integer(n) and n >= 1 do
    case code |> String.split("\n") |> Enum.at(n - 1) do
      nil -> nil
      line -> clip(String.trim(line))
    end
  end

  defp source_line(_code, _n), do: nil

  defp clip(text) do
    n = String.length(text)

    if n > @line_chars,
      do: String.slice(text, 0, @line_chars) <> " …[cut at #{@line_chars} of #{n} characters]",
      else: text
  end

  @spec attempt(String.t(), String.t(), map()) :: map() | nil
  def attempt(stream, type, payload) when is_binary(stream) and is_map(payload) do
    type = to_string(type)

    job =
      case stream do
        "job:" <> id -> id
        _ -> str(get(payload, :job_id)) || str(get(payload, :job))
      end

    if is_nil(job) or type not in @watched do
      nil
    else
      {tool, whats} = named(type, payload)

      %{
        job: job,
        type: type,
        tool: tool,
        what: whats,
        routes: Enum.map(whats, &Enum.join([type, tool, route_word(&1)], "/")),
        lines: quoted(type, payload)
      }
    end
  end

  def attempt(_stream, _type, _payload), do: nil

  defp quoted(type, p) when type in [@row_type, @passed_type],
    do: p |> get(:lines) |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.take(@quoted_lines)

  defp quoted(_type, p) do
    case str(get(p, :target)) do
      nil -> []
      target -> ["target: " <> clip(target)]
    end
  end

  @target_keys ~w(file_path path item id job_id task_id pipeline pipeline_id action capability actor_id to command)

  @spec call_target(map() | term()) :: String.t() | nil
  def call_target(params) when is_map(params) do
    Enum.find_value(@target_keys, fn k ->
      case Map.get(params, k) do
        v when is_binary(v) and v != "" -> "#{k}=" <> clip(v)
        v when is_number(v) -> "#{k}=#{v}"
        _ -> nil
      end
    end)
  end

  def call_target(_), do: nil

  defp named(type, p) when type in [@row_type, @passed_type],
    do:
      {str(get(p, :tool)) || "?",
       p |> get(:what) |> List.wrap() |> Enum.map(&to_string/1) |> non_empty("refused")}

  defp named("channel_denied", p),
    do: {str(get(p, :tool)) || "?", [str(get(p, :reason)) || "channel"]}

  defp named("capability_denied", p),
    do: {str(get(p, :tool)) || "?", ["not permitted to this asker"]}

  defp named("mandate_denied", p),
    do: {str(get(p, :action)) || "?", [str(get(p, :reason)) || "no mandate"]}

  defp named(_type, p), do: {str(get(p, :tool)) || "?", [str(get(p, :reason)) || "refused"]}

  defp non_empty([], default), do: [default]
  defp non_empty(list, _default), do: list
  defp route_word(what), do: what |> String.split(" (", parts: 2) |> hd() |> String.slice(0, 60)

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp str(nil), do: nil
  defp str(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp str(v) when is_atom(v), do: Atom.to_string(v)
  defp str(v), do: inspect(v)
end
