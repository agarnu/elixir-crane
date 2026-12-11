# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue do
  @moduledoc """
  Collects a diagnostic snapshot of the running system and turns it into a redacted report.
  Each section (container, health, store, runtime, supervision, processes, introspection,
  crash dump) is probed in its own monitored process with a timeout, and its data is scrubbed
  before it is kept. Probes that need the live service node are marked as skipped when the
  root supervisor is not running in this VM. The module also derives findings, renders the
  snapshot as text with a redaction count and overall status, and can append a summary event
  to the configured event log.
  - collect/1 gathers all sections concurrently, honoring an optional list of section names.
  - run/1 returns the collected dump with its rendered text, status, and redaction count.
  - record/2 appends a summary event to the event log when one is reachable from this VM.
  - Configuration is read from the profile, including the root supervisor name, the event log
    module, and the record stream and event names.
  """

  alias Crane.Rescue.{Findings, Probes, Profile, Redact, Render, Store}

  @section_timeout 25_000

  @spec collect(map()) :: map()
  def collect(opts \\ %{}) do
    profile = Profile.load()
    root = Module.concat([Map.get(profile, "root_supervisor", "Crane.Supervisor")])
    reach = if is_pid(Process.whereis(root)), do: :live, else: :offline
    only = Map.get(opts, :only)

    node_only = fn fun ->
      if reach == :live,
        do: fun,
        else: fn -> {:skipped, "not on the service node (reach: offline)"} end
    end

    plan = [
      container: fn -> Probes.container() end,
      health: fn -> Probes.health(profile) end,
      store: fn -> Store.collect(profile, opts) end,
      runtime: node_only.(fn -> Probes.runtime(profile) end),
      supervision: node_only.(fn -> Probes.supervision(root) end),
      processes: node_only.(fn -> Probes.processes(profile) end),
      introspection:
        node_only.(fn -> Probes.introspection(Profile.module(profile, "introspection")) end),
      crash_dump: fn -> Probes.crash_dump() end
    ]

    sections =
      plan
      |> Enum.filter(fn {name, _} -> is_nil(only) or name in only end)
      |> Enum.map(fn {name, fun} -> {name, Task.async(fn -> section(fun) end)} end)
      |> Enum.map(fn {name, task} ->
        case Task.yield(task, @section_timeout + 2_000) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> {name, result}
          _ -> {name, %{status: :unavailable, reason: "the section did not return"}}
        end
      end)

    dump = %{
      generated_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      reach: reach,
      console:
        if(System.get_env("CRANE_RESCUE_CONSOLE") == "failed", do: :failed, else: :not_tried),
      profile_source: profile["_source"],
      options: %{
        payloads: Map.get(opts, :payloads, :clipped),
        events: Map.get(opts, :events, 60),
        window: Map.get(opts, :window, 20_000)
      },
      bounds: Map.merge(Probes.bounds(), Store.bounds()),
      sections: Map.new(sections),
      section_order: Enum.map(sections, &elem(&1, 0))
    }

    Map.put(dump, :findings, Findings.run(dump, profile))
  end

  defp section(fun) do
    {pid, ref} =
      spawn_monitor(fn ->
        exit({:rescue_section, fun.()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:rescue_section, {:skipped, reason}}} ->
        %{status: :skipped, reason: reason}

      {:DOWN, ^ref, :process, ^pid, {:rescue_section, {:ok, data}}} ->
        scrubbed(data)

      {:DOWN, ^ref, :process, ^pid, {:rescue_section, data}} ->
        scrubbed(data)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        %{status: :unavailable, reason: reason(reason)}
    after
      @section_timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        %{status: :unavailable, reason: "timeout after #{div(@section_timeout, 1000)} s"}
    end
  end

  defp scrubbed(data) do
    %{status: :ok, data: Redact.term(data)}
  rescue
    e ->
      %{
        status: :unavailable,
        reason: "could not be scrubbed: " <> String.slice(Exception.message(e), 0, 200)
      }
  catch
    kind, _ -> %{status: :unavailable, reason: "could not be scrubbed (#{kind})"}
  end

  defp reason({%{__exception__: true} = e, _stack}),
    do: Exception.message(e) |> String.slice(0, 300)

  defp reason(other), do: other |> inspect(limit: 8, printable_limit: 200) |> String.slice(0, 300)

  @spec run(map()) :: map()
  def run(opts \\ %{}) do
    dump = collect(opts)
    {text, _} = dump |> Render.document(Profile.levers()) |> Redact.scrub()

    redactions =
      max(length(String.split(text, Redact.marker())) - 1 - Render.marker_mentions(), 0)

    dump
    |> Map.put(:status, Findings.status(dump.findings))
    |> Map.put(:redactions, redactions)
    |> Map.put(:text, Render.stamp(text, redactions))
  end

  @spec record(map(), map()) :: :ok | {:skipped, String.t()}
  def record(result, extra \\ %{}) do
    profile = Profile.load()

    with :live <- result.reach,
         mod when not is_nil(mod) <- Profile.module(profile, "event_log"),
         true <- function_exported?(mod, :append, 3) do
      mod.append(
        profile["record_stream"],
        profile["record_event"],
        Map.merge(
          %{
            status: result[:status],
            reach: result.reach,
            findings: Enum.map(result.findings, &%{id: &1.id, severity: &1.severity}),
            redactions: result[:redactions],
            payloads: result.options.payloads
          },
          extra
        )
      )

      :ok
    else
      _ -> {:skipped, "no event log reachable from this VM"}
    end
  rescue
    e -> {:skipped, Exception.message(e)}
  end
end
