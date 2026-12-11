# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CodeAct do
  @moduledoc """
  Provides the code_act tool, which runs Python either as one supplied block or as a
  model-driven loop in which each block sees the previous block's output. It enforces the
  admission checks before any code runs: operator enablement, an actor allowlist, and
  capability grants for subprocess and network use. It also selects the sandbox mode, runs
  blocks through the CodeAct runner, and annotates results with sandbox status and refusal
  notes.
  - execute/1: runs the admission checks, then the single-block or task loop.
  - describe/0: parameter schema for task, code, capabilities, max_steps, timeout_ms, sandbox
    and rerun_reason.
  - manifest/0: declares reach, effect metadata and locks for subprocess, network and
    unsandboxed runs.
  - Config keys: :codeact_enabled, :codeact_allowed_actors, :codeact_capabilities.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:code_exec_sandboxed, :llm_routed],
      locks: [
        [
          when: %{"capabilities" => {:contains, "subprocess"}},
          reach: [:code_exec, :process_exec],
          key: ["capabilities"],
          note:
            "the subprocess capability: generated code may spawn processes (still inside the Landlock domain and the container)"
        ],
        [
          when: %{"capabilities" => {:contains, "network"}},
          reach: [:code_exec, :network_egress],
          key: ["capabilities"],
          note:
            "the network capability: TCP is left unrestricted by Landlock; the egress firewall still bounds it"
        ],
        [
          when: %{"sandbox" => "none"},
          reach: [:code_exec, :filesystem_write],
          key: ["sandbox"],
          note:
            "no Landlock scope: the code may write anywhere crane's uid can (souls, governance, audit), so it needs a mandate"
        ]
      ],
      key: ["code"],
      effect:
        {:external,
         identity: ["code"],
         confirm: "side_effects",
         stamps: "read_stamps",
         replay: "stdout",
         disarm: "rerun_reason"},
      note:
        "three existing gates stay in force; the channel tier admits the SANDBOXED base only, and the " <>
          "three locks above are the instances that can leave the scope"
    )
  end

  require Logger

  alias Crane.{CodeactRunner, ContextBuffer}

  @sandbox_modes ~w(workspace none)

  @known_capabilities ~w(subprocess network)

  @default_max_steps 5
  @max_max_steps 12
  @default_timeout_ms 30_000
  @max_timeout_ms 600_000
  @max_output_chars 6_000

  @impl true
  def describe do
    %{
      name: "code_act",
      capabilities: ["code-execution", "python", "data-transformation"],
      description:
        "Solve a task by writing and running Python, one step at a time, with each step seeing " <>
          "the previous step's output. Supply 'code' to run a single block, or 'task' to let the " <>
          "model iterate. Disabled by default; requires operator enablement.",
      params: [
        %{
          name: "task",
          type: "string",
          required: false,
          description: "natural-language task to solve by iterating on Python",
          default: nil
        },
        %{
          name: "code",
          type: "string",
          required: false,
          description:
            "a single Python block to execute (skips the model loop). To run a .py file, the block " <>
              "calls run_file(\"/path/file.py\"): the file is checked by the same rules as a block.",
          default: nil
        },
        %{
          name: "capabilities",
          type: "array",
          required: false,
          description:
            "extra capabilities to request: 'subprocess', 'network'. Each must be enabled by " <>
              "the operator or the call is refused.",
          default: []
        },
        %{
          name: "max_steps",
          type: "integer",
          required: false,
          description: "max loop iterations in task mode (default 5, max 12)",
          default: @default_max_steps
        },
        %{
          name: "timeout_ms",
          type: "integer",
          required: false,
          description: "per-block execution timeout (default 30000, max 600000)",
          default: @default_timeout_ms
        },
        %{
          name: "rerun_reason",
          type: "string",
          required: false,
          description:
            "ONLY after a 'code' block was refused as a repeat of one that already changed something: why " <>
              "this exact block must run again (its result is meant to differ, or something it made was lost). " <>
              "Honoured once per block per request, and recorded as a deliberate override.",
          default: nil
        },
        %{
          name: "sandbox",
          type: "string",
          required: false,
          description:
            "'workspace' (default): Landlock scope — writes only under /data/artifact-features " <>
              "and /tmp, no network, no /proc. 'none' removes the scope and needs a mandate.",
          default: "workspace"
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with :ok <- check_enabled(),
         :ok <- check_actor(params),
         {:ok, capabilities} <- check_capabilities(params),
         {:ok, sandbox} <- resolve_sandbox(params),
         {:ok, mode} <- resolve_mode(params) do
      run(mode, capabilities, sandbox, params)
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map"}

  defp check_enabled do
    if Application.get_env(:crane, :codeact_enabled, false) do
      :ok
    else
      {:error, :schema,
       "code_act is disabled (set :codeact_enabled / CRANE_CODEACT_ENABLED=1 to enable)"}
    end
  end

  defp check_actor(params) do
    case Application.get_env(:crane, :codeact_allowed_actors, []) do
      :all ->
        :ok

      allowed when is_list(allowed) ->
        actor = calling_actor(params)

        cond do
          actor != nil and actor in allowed ->
            :ok

          actor == nil ->
            enabled =
              case allowed do
                [] -> "no actor is enabled on this node"
                list -> "enabled: " <> Enum.join(list, ", ")
              end

            {:error, :schema,
             "code_act denied: no actor could be resolved for this job, and " <>
               ":codeact_allowed_actors is not :all — code_act runs only under an enabled actor " <>
               "(#{enabled}). A standing setting for this job, so do not retry it: delegate the code " <>
               "with `actor_id` set to an enabled actor, or use the tools you do hold."}

          true ->
            enabled =
              case allowed do
                [] -> "no actor is enabled on this node"
                list -> "enabled: " <> Enum.join(list, ", ")
              end

            {:error, :schema,
             "code_act denied: actor #{inspect(actor)} is not enabled for code_act — a standing " <>
               "setting for this job, not a transient error: every further code_act call here will " <>
               "be refused the same way, so do not retry it. Delegate the code with `actor_id` set to " <>
               "an actor that is enabled for code_act (#{enabled}) — the `actor_id` slot, not " <>
               "`capability` — or use the tools you do hold."}
        end

      other ->
        {:error, :execution, "invalid :codeact_allowed_actors config: #{inspect(other)}"}
    end
  end

  defp calling_actor(params) do
    case Map.get(params, "__job_id__") do
      job_id when is_binary(job_id) ->
        case ContextBuffer.get_job_meta(job_id) do
          %{actor_id: actor} when is_binary(actor) -> actor
          _ -> nil
        end

      _ ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  defp check_capabilities(params) do
    requested =
      params
      |> Map.get("capabilities", [])
      |> normalize_capabilities()

    enabled = Application.get_env(:crane, :codeact_capabilities, [])

    unknown = requested -- @known_capabilities
    not_enabled = requested -- enabled

    cond do
      unknown != [] ->
        {:error, :schema, "unknown code_act capability: #{Enum.join(unknown, ", ")}"}

      not_enabled != [] ->
        {:error, :schema,
         "code_act capability not enabled by operator: #{Enum.join(not_enabled, ", ")}"}

      true ->
        {:ok, requested}
    end
  end

  defp normalize_capabilities(caps) when is_list(caps),
    do: caps |> Enum.filter(&is_binary/1) |> Enum.uniq()

  defp normalize_capabilities(cap) when is_binary(cap) do
    cap |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp normalize_capabilities(_), do: []

  defp resolve_sandbox(params) do
    case Map.get(params, "sandbox", "workspace") do
      nil ->
        {:ok, :workspace}

      "workspace" ->
        {:ok, :workspace}

      "none" ->
        {:ok, :none}

      other ->
        {:error, :schema,
         "sandbox must be one of #{inspect(@sandbox_modes)}; got #{inspect(other)}"}
    end
  end

  defp resolve_mode(params) do
    code = params |> Map.get("code") |> presence()
    task = params |> Map.get("task") |> presence()

    case {code, task} do
      {nil, nil} -> {:error, :schema, "one of 'code' or 'task' is required"}
      {code, nil} -> {:ok, {:code, code}}
      {nil, task} -> {:ok, {:task, task}}
      {_, _} -> {:error, :schema, "supply 'code' or 'task', not both"}
    end
  end

  defp presence(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      _ -> s
    end
  end

  defp presence(_), do: nil

  defp run(mode, capabilities, sandbox, params) do
    timeout_ms =
      params |> Map.get("timeout_ms", @default_timeout_ms) |> clamp(1_000, @max_timeout_ms)

    network? = "network" in capabilities

    case CodeactRunner.start(sandbox: sandbox, network: network?, capabilities: capabilities) do
      {:ok, runner} ->
        try do
          fenced? = CodeactRunner.sandboxed?(runner, network: network?)

          if sandbox == :workspace and not fenced? and Crane.Sandbox.require_fence?() do
            {:error, :execution,
             "code_act refused: the kernel fence (Landlock) is not available or did not arm on " <>
               "this host (runner reported #{inspect(runner.landlock)}), and " <>
               "CRANE_SANDBOX_REQUIRE_FENCE=true requires it. A sandboxed run cannot proceed " <>
               "unconfined. An unsandboxed run is `sandbox: \"none\"` and needs a mandate."}
          else
            do_run(mode, runner, capabilities, timeout_ms, params)
            |> annotate_sandbox(runner, sandbox, fenced?)
          end
        after
          CodeactRunner.stop(runner)
        end

      {:error, reason} ->
        {:error, :execution, "could not start the CodeAct runner: #{inspect(reason)}"}
    end
  end

  defp annotate_sandbox({:ok, result}, runner, sandbox, fenced?) when is_map(result) do
    result =
      Map.put(result, :sandbox, %{
        mode: Atom.to_string(sandbox),
        landlock: runner.landlock,
        fenced: fenced?
      })

    if sandbox == :workspace and not fenced? do
      {:ok,
       Map.put(
         result,
         :warning,
         "UNFENCED: this code ran without the kernel fence (Landlock is not available on this " <>
           "host and CRANE_SANDBOX_REQUIRE_FENCE=false); its file and network reach were not " <>
           "restricted by the kernel."
       )}
    else
      {:ok, result}
    end
  end

  defp annotate_sandbox(other, _runner, _sandbox, _fenced?), do: other

  defp do_run({:code, code}, runner, capabilities, timeout_ms, _params) do
    case exec_block(runner, code, capabilities, timeout_ms) do
      {:ok, obs, _runner} -> {:ok, obs |> Map.put(:steps, 1) |> annotate_code_mode()}
      {:error, reason, _runner} -> {:error, :execution, reason}
    end
  end

  defp annotate_code_mode(%{denied: [_ | _] = denied} = obs),
    do: Map.put(obs, :note, denial_note(denied))

  defp annotate_code_mode(%{ok: true, final_answer: answer} = obs) when is_binary(answer),
    do:
      Map.put(
        obs,
        :note,
        "final_answer was called: this block's answer is final. Report it; do not run the block again."
      )

  defp annotate_code_mode(%{ok: true} = obs),
    do:
      Map.put(
        obs,
        :note,
        "This block ran to completion: `stdout` above IS its result, and any file it wrote is written. " <>
          "Do not run the same block again — a repeat only re-runs the same effects for the same " <>
          "output. Report the output now (call done with it; if your task says to use final_answer, " <>
          "call final_answer(\"...\") in your NEXT block, not this one again)."
      )

  defp annotate_code_mode(%{ok: false, exception: exc} = obs) when is_binary(exc) and exc != "",
    do:
      Map.put(
        obs,
        :note,
        "The block raised (see `exception`): fix the code and run a DIFFERENT block. Running this " <>
          "one unchanged raises the same way."
      )

  defp annotate_code_mode(obs), do: obs

  defp denial_note(denied) do
    {unconditional, by_capability} = Enum.split_with(denied, &is_nil(Map.get(&1, "requires")))

    uncond =
      case unconditional do
        [] ->
          nil

        list ->
          "SANDBOX RULE, not a permission: " <>
            Enum.map_join(list, ", ", &"`#{Map.get(&1, "construct")}`") <>
            " is refused by the code sandbox unconditionally — no mandate, capability or approval " <>
            "lifts it, so do not petition for one. Rewrite the block without it: plain " <>
            "`import x` / `from x import y` statements are allowed (use them instead of " <>
            "__import__/importlib), and every dunder attribute has a non-dunder spelling (len(x), " <>
            "not x.__len__())."
      end

    caps =
      case by_capability do
        [] ->
          nil

        list ->
          list
          |> Enum.uniq_by(&{Map.get(&1, "construct"), Map.get(&1, "requires")})
          |> Enum.map_join(" ", fn d ->
            "`#{Map.get(d, "construct")}` needs the '#{Map.get(d, "requires")}' capability, which " <>
              "this job's code_act does not carry; that is a configured grant, not something a " <>
              "mandate petition opens — do the task without it, or say in your result that it is needed."
          end)
      end

    [uncond, caps, where_note(denied), run_file_note(denied)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp where_note(denied) do
    files = denied |> Enum.map(&Map.get(&1, "source")) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    cond do
      files != [] ->
        "Refused inside #{Enum.join(files, ", ")} (line numbers above are that file's): nothing in it " <>
          "ran. Edit the file, not the block."

      Enum.any?(denied, &(Map.get(&1, "where") == "runtime")) ->
        "This was refused while the block ran, at the point named; anything before it in the block did run."

      true ->
        nil
    end
  end

  @run_file_hint ~r/exec|eval|compile|import|subprocess|system|popen|spawn|runpy|process start/

  defp run_file_note(denied) do
    if Enum.any?(denied, &(to_string(Map.get(&1, "construct")) =~ @run_file_hint)) do
      "To run a Python file you wrote, call run_file(\"/path/to/file.py\") in a block: the file is " <>
        "checked by the same rules as a block and runs as __main__ (pass argv=[...] for arguments)."
    end
  end

  defp do_run({:task, task}, runner, capabilities, timeout_ms, params) do
    max_steps = params |> Map.get("max_steps", @default_max_steps) |> clamp(1, @max_max_steps)
    job_id = Map.get(params, "__job_id__")

    loop(runner, task, capabilities, timeout_ms, job_id, max_steps, 1, [])
  end

  defp loop(_runner, _task, _caps, _timeout, _job_id, max_steps, step, transcript)
       when step > max_steps do
    {:ok,
     %{
       final_answer: nil,
       exhausted: true,
       steps: max_steps,
       transcript: Enum.reverse(transcript)
     }}
  end

  defp loop(runner, task, caps, timeout, job_id, max_steps, step, transcript) do
    case next_block(task, transcript, job_id, caps) do
      {:ok, code} ->
        case exec_block(runner, code, caps, timeout) do
          {:ok, obs, runner} ->
            entry = Map.put(obs, :code, code)
            transcript = [entry | transcript]

            case obs[:final_answer] do
              answer when is_binary(answer) ->
                {:ok,
                 %{
                   final_answer: answer,
                   exhausted: false,
                   steps: step,
                   transcript: Enum.reverse(transcript)
                 }}

              _ ->
                loop(runner, task, caps, timeout, job_id, max_steps, step + 1, transcript)
            end

          {:error, reason, _runner} ->
            {:error, :execution, reason}
        end

      {:error, class, reason} ->
        {:error, class, reason}
    end
  end

  defp exec_block(runner, code, capabilities, timeout_ms) do
    case CodeactRunner.exec(runner, code, capabilities,
           timeout_ms: timeout_ms,
           max_output_chars: @max_output_chars
         ) do
      {{:ok, resp}, runner} ->
        effects = side_effects(resp["side_effects"])

        {:ok,
         %{
           ok: resp["ok"],
           stdout: resp["stdout"],
           stderr: resp["stderr"],
           exception: resp["exception"],
           final_answer: resp["final_answer"],
           denied: resp["denied"] || [],
           side_effects: effects
         }
         |> put_inputs(code, resp["reads"], effects), runner}

      {{:error, reason}, runner} ->
        {:error, "CodeAct runner failed: #{inspect(reason)}", runner}
    end
  end

  @path_literal ~r/["'](\/[^"'\n\r]{1,299})["']/

  defp put_inputs(obs, _code, _reads, nil), do: obs

  defp put_inputs(obs, code, reads, effects) do
    literals = @path_literal |> Regex.scan(code, capture: :all_but_first) |> List.flatten()

    changed =
      effects
      |> Enum.filter(&(&1["kind"] in ["write", "remove", "rename"]))
      |> Enum.map(& &1["target"])

    case Crane.Jobs.EffectLedger.fingerprint_inputs(List.wrap(reads) ++ literals, changed) do
      inputs when map_size(inputs) == 0 -> obs
      inputs -> Map.put(obs, :read_stamps, inputs)
    end
  rescue
    _ -> obs
  end

  defp side_effects([_ | _] = effects), do: effects
  defp side_effects(_), do: nil

  @system_prompt """
  You solve tasks by writing Python, one block at a time. After each block you
  see its stdout, stderr and any exception, then write the next block.

  Rules:
  - Reply with exactly one Python code block in triple backticks. No prose outside it.
  - Variables persist between blocks. Print what you want to observe.
  - Call final_answer("...") when you have the answer. That ends the task.
  - You are sandboxed. Subprocess and network access are refused unless explicitly
    granted; if a construct is denied, do not try to work around it — report it via
    final_answer instead.
  - The filesystem is scoped by the kernel: you may write only under the write
    workspace (/data/artifact-features and /tmp by default); /proc, /sys and /run are
    unreadable. A PermissionError elsewhere is the scope working, not a bug — report it.
  - To run a Python file, call run_file("/path/file.py") — it is checked by the same
    rules as a block. Do not use exec, importlib or subprocess for that.
  """

  defp next_block(task, transcript, job_id, capabilities) do
    messages =
      [%{role: "system", content: @system_prompt}] ++
        [%{role: "user", content: task_prompt(task, capabilities)}] ++
        transcript_messages(transcript)

    opts = %{max_tokens: 800, temperature: 0.2, timeout_ms: 120_000}

    case Crane.ToolCompletion.chat(job_id, messages, opts, purpose: :code_act) do
      {:ok, %{content: content}} ->
        case extract_code(content) do
          nil -> {:error, :malformed_output, "model returned no Python block"}
          code -> {:ok, code}
        end

      {:error, {:llm_budget, reason}} ->
        {:error, :execution, "LLM circuit breaker active: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, :timeout, "LLM call failed: #{inspect(reason)}"}
    end
  end

  defp task_prompt(task, []), do: "Task: #{task}\n\nNo extra capabilities are granted."

  defp task_prompt(task, caps),
    do: "Task: #{task}\n\nGranted capabilities: #{Enum.join(caps, ", ")}."

  defp transcript_messages(transcript) do
    transcript
    |> Enum.reverse()
    |> Enum.flat_map(fn entry ->
      [
        %{role: "assistant", content: "```python\n#{entry.code}\n```"},
        %{role: "user", content: observation_text(entry)}
      ]
    end)
  end

  defp observation_text(entry) do
    denied =
      case entry.denied do
        [] -> ""
        list -> "DENIED: " <> Enum.map_join(list, "; ", & &1["construct"]) <> "\n"
      end

    denied <>
      "stdout:\n#{entry.stdout}\n" <>
      if(entry.stderr in [nil, ""], do: "", else: "stderr:\n#{entry.stderr}\n") <>
      if(entry.exception in [nil, ""], do: "", else: "exception:\n#{entry.exception}\n")
  end

  defp extract_code(content) when is_binary(content) do
    case Regex.run(~r/```(?:python)?\s*\n(.*?)```/s, content) do
      [_, code] -> String.trim(code)
      _ -> nil
    end
  end

  defp extract_code(_), do: nil

  defp clamp(value, lo, hi) when is_integer(value), do: value |> max(lo) |> min(hi)
  defp clamp(_, lo, _hi), do: lo
end
