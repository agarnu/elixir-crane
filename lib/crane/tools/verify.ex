# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Verify do
  @moduledoc """
  Deterministic verification tool. It runs one of a fixed set of non-LLM checks (file_exists,
  process_running, http_ok, shell_exit_0, still_fresh) and records the pass or fail result
  against an actor's credibility for a given domain. It owns the check dispatch, the default
  process, HTTP and shell probes, and the per-check permission locks declared in its manifest.
  - execute/1 requires check, actor_id and domain, and returns passed, detail, or a classed
    error.
  - shell_exit_0 runs through Crane.ToolRunner and ShellExec, so the inner call is gated and
    audited as shell execution, and the manifest lock gates the outer call the same way.
  - http_ok performs an outbound GET and is locked to network egress; process_running runs
    pgrep with the name as a single argument.
  - still_fresh compares a verified_at timestamp against max_age_seconds.
  - The probe functions can be replaced through the application environment keys
    verify_process_check_fn, verify_http_check_fn and verify_record_outcome_fn.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:filesystem_read, :eventlog_append],
      key: ["check"],
      locks: [
        [
          when: %{"check" => "shell_exit_0"},
          reach: [:process_exec, :shell],
          key: ["check", "command"],
          note:
            "this check runs a shell command through Crane.Tools.ShellExec. The inner call goes " <>
              "through ToolRunner, which gates and audits it as shell_exec, and this lock gates " <>
              "the outer call too, so allowing 'verify' on a channel never hands it shell " <>
              "execution under a benign name."
        ],
        [
          when: %{"check" => "http_ok"},
          reach: [:network_egress],
          key: ["check", "url"],
          note: "an arbitrary outbound GET from inside crane's network namespace"
        ],
        [
          when: %{"check" => "process_running"},
          reach: [:process_inspect],
          key: ["check", "name"],
          note: "runs pgrep -f with the name as a single execv argument (no shell interpolation)"
        ]
      ]
    )
  end

  alias Crane.{ExpertiseDirectoryServer, Tools.ShellExec}
  @default_http_timeout_ms 15_000
  @default_max_age_seconds 3_600

  @impl true
  def describe do
    %{
      name: "verify",
      capabilities: ["verification", "deterministic-check", "health-check"],
      description:
        "Run a deterministic, non-LLM check (file_exists, process_running, http_ok, " <>
          "shell_exit_0, still_fresh) and record the pass/fail outcome against an actor's domain " <>
          "credibility. Use for anything with an objectively checkable answer instead of spending " <>
          "an LLM evaluation on it.",
      params: [
        %{
          name: "check",
          type: "string",
          required: true,
          description: "one of: file_exists, process_running, http_ok, shell_exit_0, still_fresh",
          default: nil
        },
        %{
          name: "actor_id",
          type: "string",
          required: true,
          description: "actor whose domain credibility this verification updates",
          default: nil
        },
        %{
          name: "domain",
          type: "string",
          required: true,
          description: "capability/domain being verified (passed to record_outcome/3)",
          default: nil
        },
        %{
          name: "path",
          type: "string",
          required: false,
          description: "required for check=file_exists",
          default: nil
        },
        %{
          name: "name",
          type: "string",
          required: false,
          description: "process name/pattern, required for check=process_running",
          default: nil
        },
        %{
          name: "url",
          type: "string",
          required: false,
          description: "required for check=http_ok",
          default: nil
        },
        %{
          name: "command",
          type: "string",
          required: false,
          description: "required for check=shell_exit_0 (runs via the shell_exec tool)",
          default: nil
        },
        %{
          name: "timeout_ms",
          type: "integer",
          required: false,
          description: "timeout for http_ok/shell_exit_0 (default 5000/30000)",
          default: nil
        },
        %{
          name: "verified_at",
          type: "string",
          required: false,
          description: "ISO8601 timestamp, required for check=still_fresh",
          default: nil
        },
        %{
          name: "max_age_seconds",
          type: "integer",
          required: false,
          description: "max age for check=still_fresh (default #{@default_max_age_seconds})",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"check" => check, "actor_id" => actor_id, "domain" => domain} = params)
      when is_binary(check) and is_binary(actor_id) and is_binary(domain) do
    if String.trim(actor_id) == "" or String.trim(domain) == "" do
      {:error, :schema, "actor_id and domain cannot be empty"}
    else
      case run_check(check, params) do
        {:ok, passed, detail} ->
          outcome = if passed, do: :success, else: :failure
          record_outcome_fn().(actor_id, domain, outcome)

          {:ok,
           %{check: check, actor_id: actor_id, domain: domain, passed: passed, detail: detail}}

        {:error, failure_class, reason} ->
          {:error, failure_class, reason}
      end
    end
  end

  def execute(%{"check" => _}),
    do: {:error, :schema, "missing required params 'actor_id' and 'domain'"}

  def execute(_),
    do: {:error, :schema, "missing required params 'check', 'actor_id', 'domain'"}

  defp run_check("file_exists", %{"path" => path}) when is_binary(path) and path != "" do
    {:ok, File.exists?(path), %{path: path}}
  end

  defp run_check("file_exists", _),
    do: {:error, :schema, "check=file_exists requires a non-empty 'path'"}

  defp run_check("process_running", %{"name" => name}) when is_binary(name) and name != "" do
    case process_check_fn().(name) do
      {:ok, running?} -> {:ok, running?, %{name: name}}
      {:error, reason} -> {:error, :execution, "process_running check failed: #{inspect(reason)}"}
    end
  end

  defp run_check("process_running", _),
    do: {:error, :schema, "check=process_running requires a non-empty 'name'"}

  defp run_check("http_ok", %{"url" => url} = params) when is_binary(url) and url != "" do
    timeout = Map.get(params, "timeout_ms", @default_http_timeout_ms)

    case http_check_fn().(url, timeout) do
      {:ok, status} when status >= 200 and status < 300 ->
        {:ok, true, %{url: url, status: status}}

      {:ok, status} ->
        {:ok, false, %{url: url, status: status}}

      {:error, reason} ->
        {:ok, false, %{url: url, error: inspect(reason)}}
    end
  end

  defp run_check("http_ok", _),
    do: {:error, :schema, "check=http_ok requires a non-empty 'url'"}

  defp run_check("shell_exit_0", %{"command" => command} = params)
       when is_binary(command) and command != "" do
    shell_params =
      %{"command" => command}
      |> maybe_put("timeout_ms", Map.get(params, "timeout_ms"))

    case run_shell(Map.get(params, "__job_id__"), shell_params) do
      {:ok, %{exit_code: 0} = result} -> {:ok, true, result}
      {:ok, result} -> {:ok, false, result}
      {:error, :timeout, reason} -> {:ok, false, %{error: "timeout: #{inspect(reason)}"}}
      {:error, :schema, reason} -> {:error, :schema, reason}
      {:error, class, reason} -> {:error, class, reason}
    end
  end

  defp run_check("shell_exit_0", _),
    do: {:error, :schema, "check=shell_exit_0 requires a non-empty 'command'"}

  defp run_check("still_fresh", %{"verified_at" => verified_at} = params)
       when is_binary(verified_at) and verified_at != "" do
    max_age = Map.get(params, "max_age_seconds", @default_max_age_seconds)

    case DateTime.from_iso8601(verified_at) do
      {:ok, parsed, _offset} ->
        age = DateTime.diff(DateTime.utc_now(), parsed, :second)
        passed = age >= 0 and age <= max_age
        {:ok, passed, %{verified_at: verified_at, age_seconds: age, max_age_seconds: max_age}}

      {:error, reason} ->
        {:error, :schema,
         "check=still_fresh requires a valid ISO8601 'verified_at': #{inspect(reason)}"}
    end
  end

  defp run_check("still_fresh", _),
    do: {:error, :schema, "check=still_fresh requires a non-empty 'verified_at'"}

  defp run_check(other, _),
    do:
      {:error, :schema,
       "unknown check '#{other}' — expected file_exists, process_running, http_ok, shell_exit_0, or still_fresh"}

  defp run_shell(job_id, shell_params) do
    job_id =
      if is_binary(job_id),
        do: job_id,
        else: "verify-#{System.unique_integer([:positive, :monotonic])}"

    Crane.ToolRunner.run(job_id, "shell_exec", ShellExec, shell_params)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp default_process_check(name) do
    case System.cmd("pgrep", ["-f", name], stderr_to_stdout: true) do
      {_output, 0} -> {:ok, true}
      {_output, 1} -> {:ok, false}
      {output, code} -> {:error, "pgrep exited #{code}: #{output}"}
    end
  rescue
    e ->
      case Crane.Runtime.SpawnFailure.reason_of(e) do
        nil -> {:error, Exception.message(e)}
        errno -> {:error, Crane.Runtime.SpawnFailure.message(errno)}
      end
  end

  defp default_http_check(url, timeout_ms) do
    :inets.start()

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [{:timeout, timeout_ms}, {:connect_timeout, min(timeout_ms, 5_000)}],
           [{:body_format, :binary}]
         ) do
      {:ok, {{_, status, _}, _headers, _body}} -> {:ok, status}
      {:error, reason} -> {:error, reason}
    end
  end

  defp process_check_fn,
    do: Application.get_env(:crane, :verify_process_check_fn, &default_process_check/1)

  defp http_check_fn,
    do: Application.get_env(:crane, :verify_http_check_fn, &default_http_check/2)

  defp record_outcome_fn,
    do:
      Application.get_env(
        :crane,
        :verify_record_outcome_fn,
        &ExpertiseDirectoryServer.record_outcome/3
      )
end
