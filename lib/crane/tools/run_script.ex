# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.RunScript do
  @moduledoc """
  Provides the run_script tool, which runs a previously published script by name and returns
  its result. The script is resolved from the publication registry by name and optional owner.
  The call is refused if the runtime does not match the publication or if the file on disk no
  longer matches its published sha256. Execution runs under the kernel sandbox with a
  wall-clock timeout. The action 'list' returns what is published. Drafting and publishing are
  handled by other tools.
  - execute/1 handles action 'list' and action 'run' with name, owner, args, runtime and
    timeout_ms
  - manifest/0 declares the sandboxed reach and a lock for non-python runtimes keyed on
    runtime
  - describe/0 gives the tool's name, capabilities and parameter schema
  """
  @behaviour Crane.Tool

  alias Crane.{ContextBuffer, ScriptRunner, Scripts}

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:script_exec_sandboxed],
      locks: [
        [
          when: %{"runtime" => {:not, {:in, ["python", nil]}}},
          reach: [:script_exec_foreign_runtime],
          key: ["runtime"],
          note:
            "a runtime other than python: same Landlock launcher; separately switchable (script_runtimes_other)"
        ]
      ],
      key: ["name"],
      note: "runs only a published, hash-verified script; the draft form is code_act's job"
    )
  end

  @impl true
  def describe do
    %{
      name: "run_script",
      capabilities: ["script-execution", "reusable-computation", "python"],
      description:
        "Run a PUBLISHED script by name under the kernel sandbox (writes only in the write workspace, " <>
          "no network, no /proc). Pass 'runtime' only for non-python scripts (must match the publication). " <>
          "'list' shows what is published. To create one: write a draft under the workspace's " <>
          "script-drafts/<you>/ and call script_publish.",
      params: [
        %{
          name: "name",
          type: "string",
          required: false,
          description: "published script name (omit with action=list)",
          default: nil
        },
        %{
          name: "action",
          type: "string",
          required: false,
          description: "'run' (default) or 'list'",
          default: "run"
        },
        %{
          name: "owner",
          type: "string",
          required: false,
          description: "publishing actor (default: yours, else the unique owner)",
          default: nil
        },
        %{
          name: "args",
          type: "array",
          required: false,
          description: "string arguments passed to the script",
          default: []
        },
        %{
          name: "runtime",
          type: "string",
          required: false,
          description: "python (default) | sh | perl — must match the publication",
          default: nil
        },
        %{
          name: "timeout_ms",
          type: "integer",
          required: false,
          description: "wall-clock limit (default 30000, max 600000)",
          default: 30_000
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "list"} = params) do
    caller = calling_actor(params)

    entries =
      Scripts.list()
      |> Enum.map(&Map.take(&1, [:name, :owner, :runtime, :sha256, :description, :published_at]))

    {:ok, %{scripts: entries, count: length(entries), you: caller}}
  end

  def execute(%{"name" => name} = params) when is_binary(name) do
    caller = calling_actor(params)

    with {:ok, entry} <- resolve(name, Map.get(params, "owner"), caller),
         :ok <- check_runtime(entry, Map.get(params, "runtime")),
         :ok <- check_intact(entry),
         {:ok, args} <- args(Map.get(params, "args", [])) do
      timeout = Map.get(params, "timeout_ms", 30_000)

      case ScriptRunner.run(entry.path, entry.runtime, args, timeout_ms: timeout) do
        {:ok, result} ->
          {:ok,
           Map.merge(result, %{script: entry.name, owner: entry.owner, sha256: entry.sha256})}

        {:error, {:sandbox_failed, status}} ->
          {:error, :execution,
           "run_script refused: the sandbox did not arm or did not hold (#{inspect(status)})"}

        {:error, {:timeout, ms}} ->
          {:error, :timeout, "script exceeded #{ms} ms and was killed"}

        {:error, reason} ->
          {:error, :execution, "run_script failed: #{inspect(reason)}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "'name' is required (or action: 'list')"}

  defp resolve(name, owner, caller) do
    result =
      if is_binary(owner), do: Scripts.fetch(owner, name), else: Scripts.resolve(name, caller)

    case result do
      {:ok, e} ->
        {:ok, e}

      {:error, :not_found} ->
        {:error, :schema,
         "no published script named #{inspect(name)}#{if owner, do: " for owner #{inspect(owner)}", else: ""}; run_script action=list shows what exists"}

      {:error, :ambiguous, owners} ->
        {:error, :schema,
         "#{inspect(name)} is published by several owners #{inspect(owners)}; pass 'owner'"}
    end
  end

  defp check_runtime(%{runtime: "python"}, nil), do: :ok
  defp check_runtime(%{runtime: rt}, rt), do: :ok

  defp check_runtime(%{runtime: rt}, stated),
    do:
      {:error, :schema,
       "this script is published as runtime #{inspect(rt)}; you passed #{inspect(stated)} — state the runtime it was published with"}

  defp check_intact(entry) do
    if Scripts.intact?(entry),
      do: :ok,
      else:
        {:error, :execution,
         "run_script refused: #{entry.owner}/#{entry.name} on disk does not hash to the published sha256 #{entry.sha256}; it must be re-published"}
  end

  defp args(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) or is_number(&1))),
      do: {:ok, Enum.map(list, &to_string/1)},
      else: {:error, :schema, "args must be a list of strings or numbers"}
  end

  defp args(_), do: {:error, :schema, "args must be a list"}

  defp calling_actor(params) do
    case Map.get(params, "__job_id__") do
      job_id when is_binary(job_id) ->
        case ContextBuffer.get_job_meta(job_id) do
          %{actor_id: a} when is_binary(a) -> a
          _ -> nil
        end

      _ ->
        nil
    end
  catch
    :exit, _ -> nil
  end
end
