# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseShadow do
  @moduledoc """
  Observational phase tracker, run as a GenServer, that never changes how tool calls are
  executed. For each observed tool call it derives up to three phase readings for a job's
  scope: a self-report taken from the phase field or the thought text, an inference from the
  sequence of tool calls, and a reading from the turns artifact. Each reading is validated and
  recorded through PhaseState marks, and every observation is appended as one JSON line to a
  configurable log. The module also supplies the prompt text, the grammar for structured
  tool-call output, and the hold instruction that governs deferring a pending phase
  transition.
  - observe/2 casts an observation for a job and logs, rather than crashes on, any failure.
  - sync/1 is a call that returns once earlier casts have been processed.
  - enabled?/0 and grammar_enabled?/0 read the phase_shadow_enabled and phase_grammar_enabled
    application keys.
  - prompt_instruction/0, tool_call_grammar/0, and hold_instruction/0 return prompt and
    grammar text.
  - The phase_shadow_log key sets the NDJSON log path.
  """

  use GenServer
  require Logger

  alias Crane.{PhaseInference, PhaseState}

  @kinds [:self_report, :inferred, :artifact]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def enabled?, do: Application.get_env(:crane, :phase_shadow_enabled, false)

  def prompt_instruction do
    "PHASE FIELD (observational, optional): you may add an optional " <>
      "\"phase\" field to your JSON response, alongside \"thought\"/\"tool\"/\"params\", " <>
      "stating your current working phase — one of exploration, coordination, " <>
      "exploitation, checking, decision. Example: " <>
      "{\"thought\": \"...\", \"phase\": \"exploration\", \"tool\": \"file_read\", \"params\": {...}}. " <>
      "It never changes how your action is executed."
  end

  def tool_call_grammar do
    phase_alts = Enum.map_join(PhaseInference.phases(), " | ", &~s("#{&1}"))

    """
    root ::= "{" ws ["] "thought" ["] ws ":" ws string ws "," ws ["] "phase" ["] ws ":" ws phase ws "," ws ["] "hold" ["] ws ":" ws ("false" | "true" | string) ws "," ws ["] "tool" ["] ws ":" ws string ws "," ws ["] "params" ["] ws ":" ws object ws "}"
    phase ::= ["] (#{phase_alts}) ["]
    object ::= "{" ws ( member ( "," ws member )* )? "}"
    member ::= string ws ":" ws value ws
    array ::= "[" ws ( value ws ( "," ws value ws )* )? "]"
    value ::= object | array | string | number | "true" | "false" | "null"
    string ::= ["] char* ["]
    char ::= [^"\\\\\\x7F\\x00-\\x1F] | "\\\\" (["\\\\bfnrt/] | "u" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F])
    number ::= "-"? ("0" | [1-9] [0-9]*) ("." [0-9]+)? ([eE] [-+]? [0-9]+)?
    ws ::= [ \\t\\n]{0,20}
    """
  end

  def grammar_enabled?, do: Application.get_env(:crane, :phase_grammar_enabled, false)

  def hold_instruction do
    budget = Crane.PhaseState.hold_budget()

    "HOLD FIELD (required by the response format): \"hold\" concerns the scope's " <>
      "pending phase transition, if one is announced in your prompt. " <>
      "\"hold\": false is the normal answer and means a transition would interrupt " <>
      "nothing. Answer \"hold\": \"<reason>\" ONLY if you can name the specific " <>
      "unfinished step a transition would cut off — the exact file, question, or " <>
      "check you will complete next. If you cannot name that next step, you have no " <>
      "hold: answer false. A bare \"hold\": true counts only when the scope's own " <>
      "record already shows you behind the pending transition; from anyone else it " <>
      "is recorded and ignored. Holds are budgeted (#{budget} per cycle, not " <>
      "replenished per transition); an unspent budget is not a resource to use up, " <>
      "and work protected by an unhonored hold is handed off to a follow-up fork, " <>
      "never silently dropped."
  end

  def observe(job_id, attrs) do
    GenServer.cast(__MODULE__, {:observe, job_id, Map.new(attrs)})
    :ok
  end

  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync)

  @impl true
  def init(opts) do
    log_path =
      Keyword.get(opts, :log_path) ||
        Application.get_env(:crane, :phase_shadow_log, "/data/phase-shadow.ndjson")

    File.mkdir_p(Path.dirname(log_path))

    states =
      Map.new(@kinds, fn kind ->
        {:ok, pid} = PhaseState.start_link([])
        {kind, pid}
      end)

    Logger.info("[phase_shadow] enabled, record-only; log: #{log_path}")
    {:ok, %{log_path: log_path, states: states, tools: %{}}}
  end

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_cast({:observe, job_id, attrs}, state) do
    state =
      try do
        do_observe(job_id, attrs, state)
      rescue
        e ->
          Logger.warning("[phase_shadow] observe failed (non-fatal): #{Exception.message(e)}")
          state
      end

    {:noreply, state}
  end

  defp do_observe(job_id, attrs, state) do
    scope = attrs[:scope] || job_id
    actor = attrs[:actor] || "unknown"
    tool = attrs[:tool]
    command = command_of(attrs[:params])

    tools = Map.get(state.tools, job_id, []) ++ [{tool, command}]

    thought_report =
      case PhaseInference.parse_self_report(attrs[:thought] || "") do
        {:ok, phase} -> phase
        :none -> nil
      end

    field_report = validate_phase(attrs[:phase])

    self_report_source =
      cond do
        field_report != nil -> "field"
        thought_report != nil -> "thought"
        true -> nil
      end

    readings = %{
      self_report: field_report || thought_report,
      inferred:
        case PhaseInference.infer_current(tools) do
          :unknown -> nil
          phase -> phase
        end,
      artifact: PhaseInference.artifact_phase(attrs[:turns] || [])
    }

    marks =
      Map.new(readings, fn
        {kind, nil} ->
          {kind, nil}

        {kind, phase} ->
          {:ok, outcome} = PhaseState.mark(state.states[kind], scope, actor, phase, kind)
          {kind, mark_outcome(outcome)}
      end)

    record = %{
      at: DateTime.utc_now() |> DateTime.to_iso8601(),
      job_id: job_id,
      scope: scope,
      actor: actor,
      step: attrs[:step],
      tool: tool,
      self_report: readings.self_report,
      self_report_source: self_report_source,
      inferred: readings.inferred,
      artifact: readings.artifact,
      marks: marks
    }

    File.write!(state.log_path, Jason.encode!(record) <> "\n", [:append])

    %{state | tools: Map.put(state.tools, job_id, tools)}
  end

  defp validate_phase(phase) when is_atom(phase) and phase != nil do
    if phase in PhaseInference.phases(), do: phase, else: nil
  end

  defp validate_phase(_), do: nil

  defp mark_outcome(:marked), do: "marked"

  defp mark_outcome({:epoch_advanced, epoch, phase}),
    do: "epoch_advanced:#{epoch}:#{phase}"

  defp command_of(%{"command" => cmd}) when is_binary(cmd), do: cmd
  defp command_of(%{command: cmd}) when is_binary(cmd), do: cmd
  defp command_of(_), do: nil
end
