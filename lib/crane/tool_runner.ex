# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ToolRunner do
  @moduledoc """
  Runs tool calls for a job and records each call and its result in that job's event log. A
  call first passes through the tool module's optional normalize_params/1, then through the
  permission gate and a delegation depth check, unless the gate option is disabled. Admitted
  calls execute the resolved tool module, and failures are tagged with one of the module's
  failure classes. The module also maps failure classes to exit codes, classifies those codes
  as retryable or halting, and truncates stored result values to a configurable size.
  - call/4 resolves a tool name to its module and runs it.
  - run/5 runs a given tool module and appends tool_call and tool_result events.
  - stored_value/2 renders a value for storage, cut at the tool_result_stored_max_chars limit.
  - exit_code/1 maps a failure class to an integer code.
  - retryable?/1 and halt?/1 classify those codes.
  """

  require Logger

  alias Crane.{EventLog, ExpertiseDirectoryServer}
  alias Crane.Mandate.Gate

  @type failure_class ::
          :not_found
          | :schema
          | :execution
          | :timeout
          | :malformed_output
          | :wrong_tool
          | :stale_context
          | :contradictory
          | :semantic
          | :loop
          | :unattributable
          | :permission

  @failure_classes [
    :schema,
    :execution,
    :timeout,
    :malformed_output,
    :not_found,
    :wrong_tool,
    :stale_context,
    :contradictory,
    :semantic,
    :loop,
    :unattributable,
    :permission
  ]

  @spec failure_classes() :: [failure_class()]
  def failure_classes, do: @failure_classes
  @stored_value_max_chars 200_000

  @doc false
  @spec stored_value(term(), keyword()) :: String.t()
  def stored_value(value, opts \\ []) do
    text = inspect(value, limit: :infinity, printable_limit: :infinity)
    max = Application.get_env(:crane, :tool_result_stored_max_chars, @stored_value_max_chars)
    by = Keyword.get(opts, :by, "Crane.ToolRunner")
    whole_to = Keyword.get(opts, :whole_to, "the calling job")

    case String.length(text) do
      n when n <= max ->
        text

      n ->
        tail = if whole_to, do: "; #{whole_to} received the whole value]", else: "]"

        String.slice(text, 0, max) <>
          " …[stored value cut by #{by} at #{max} of #{n} characters" <> tail
    end
  end

  @spec call(String.t(), String.t(), map(), keyword()) ::
          {:ok, term()} | {:error, failure_class(), term()}
  def call(job_id, tool_name, params \\ %{}, opts \\ []) do
    module = ExpertiseDirectoryServer.resolve_tool_module(tool_name)
    run(job_id, tool_name, module, params, opts)
  end

  @spec run(String.t(), String.t(), module() | nil, map(), keyword()) ::
          {:ok, term()} | {:error, failure_class(), term()}
  def run(job_id, tool_name, module, params \\ %{}, opts \\ []) do
    case normalize_params(module, params) do
      {:ok, params} ->
        run_normalized(job_id, tool_name, module, params, opts)

      {:error, failure_class, reason} ->
        EventLog.append("job:#{job_id}", "tool_call", %{tool: tool_name, params: params})

        EventLog.append("job:#{job_id}", "tool_result", %{
          tool: tool_name,
          ok: false,
          failure_class: failure_class,
          error: reason
        })

        {:error, failure_class, reason}
    end
  end

  @doc false
  def normalize_params(module, params)
      when is_atom(module) and not is_nil(module) and is_map(params) do
    if Code.ensure_loaded?(module) and function_exported?(module, :normalize_params, 1) do
      case module.normalize_params(params) do
        {:ok, normalized} when is_map(normalized) -> {:ok, normalized}
        {:error, fc, reason} when fc in @failure_classes -> {:error, fc, reason}
        {:error, reason} -> {:error, :schema, reason}
        other -> {:error, :malformed_output, "normalize_params returned #{inspect(other)}"}
      end
    else
      {:ok, params}
    end
  end

  def normalize_params(_module, params), do: {:ok, params}

  defp run_normalized(job_id, tool_name, module, params, opts) do
    EventLog.append("job:#{job_id}", "tool_call", %{tool: tool_name, params: params})
    Logger.debug("[tools] #{job_id} → #{tool_name}(#{inspect(params)})")

    case gate_decision(job_id, tool_name, params, opts) do
      {:deny, deny_reason, message} ->
        EventLog.append("job:#{job_id}", "tool_result", %{
          tool: tool_name,
          ok: false,
          denied: true,
          failure_class: :schema,
          deny_reason: deny_reason,
          error: message
        })

        {:error, :schema, message}

      _admitted ->
        Crane.Connectors.ErrorLog.put_current_job(job_id)

        case run_module(job_id, tool_name, module, params) do
          {:ok, value} = outcome ->
            EventLog.append("job:#{job_id}", "tool_result", %{
              tool: tool_name,
              ok: true,
              value: stored_value(value)
            })

            Crane.Jobs.RestrictionRefusal.note(job_id, tool_name, params, outcome)
            {:ok, value}

          {:error, failure_class, reason} ->
            EventLog.append("job:#{job_id}", "tool_result", %{
              tool: tool_name,
              ok: false,
              failure_class: failure_class,
              error:
                if(is_binary(reason),
                  do: reason,
                  else: inspect(reason, limit: :infinity, printable_limit: :infinity)
                )
            })

            Crane.Jobs.RestrictionRefusal.note(
              job_id,
              tool_name,
              params,
              {:error, failure_class, reason}
            )

            {:error, failure_class, reason}
        end
    end
  end

  defp gate_decision(job_id, tool_name, params, opts) do
    if Keyword.get(opts, :gate, true) do
      case Gate.decide_for_job(
             job_id,
             tool_name,
             Map.drop(params, ["__job_id__"]),
             Keyword.take(opts, [:channel, :principal])
           ) do
        {:deny, _, _} = deny ->
          deny

        admitted ->
          case Crane.Delegation.Authority.depth_denial_for_job(
                 job_id,
                 tool_name,
                 Map.drop(params, ["__job_id__"])
               ) do
            nil -> admitted
            {_free, message} -> {:deny, :delegation_depth, message}
          end
      end
    else
      :allow
    end
  end

  defp run_module(job_id, tool_name, module, params) do
    case module do
      nil ->
        {:error, :not_found, Crane.Naming.ToolNames.unknown_message(tool_name, params)}

      module ->
        merged = Map.put(params, "__job_id__", job_id)

        try do
          case module.execute(merged) do
            {:ok, value} ->
              {:ok,
               Crane.Jobs.AsOf.mark(
                 value,
                 Crane.Jobs.AsOf.caveat(tool_name, Crane.Jobs.AsOf.of(merged))
               )}

            {:error, fc, reason} when fc in @failure_classes ->
              {:error, fc, reason}

            {:error, reason} ->
              {:error, :execution, reason}

            other ->
              {:error, :malformed_output, "unexpected: #{inspect(other)}"}
          end
        rescue
          e ->
            Crane.Runtime.SpawnFailure.tool_error(e) || {:error, :execution, Exception.message(e)}
        end
    end
  end

  @spec exit_code(:ok | failure_class()) :: non_neg_integer()
  def exit_code(:ok), do: 0
  def exit_code(:schema), do: 2
  def exit_code(:not_found), do: 3
  def exit_code(:timeout), do: 4
  def exit_code(:execution), do: 5
  def exit_code(:malformed_output), do: 6
  def exit_code(:loop), do: 7
  def exit_code(:wrong_tool), do: 8
  def exit_code(:stale_context), do: 9
  def exit_code(:contradictory), do: 10
  def exit_code(:semantic), do: 11
  def exit_code(:unattributable), do: 12
  def exit_code(:permission), do: 13
  def exit_code(_unknown), do: 5

  @spec retryable?(non_neg_integer()) :: boolean()
  def retryable?(code) when code in [4, 5, 6], do: true
  def retryable?(_), do: false

  @spec halt?(non_neg_integer()) :: boolean()
  def halt?(code) when code >= 7, do: true
  def halt?(_), do: false
end
