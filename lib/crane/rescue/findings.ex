# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Findings do
  @moduledoc """
  Turns a rescue dump of a running node into triage findings. Each rule inspects one section
  of the dump (reachability, store, container, health, runtime, supervision, mailboxes, open
  jobs, error events, introspection, crash dump) and returns a finding with an id, severity,
  summary, evidence pointer, and suggested next step. A rule that raises is reported as a
  warning finding instead of aborting the run. Thresholds are read from the rescue profile.
  - run/2 applies all rules to a dump and profile and returns findings sorted critical first.
  - status/1 reduces a list of findings to :ok, :warn, or :critical.
  - Thresholds such as pids_critical_pct, memory_warn_pct, queue_warn, and
    error_burst_per_hour come from the profile.
  - A section that is unavailable produces a finding saying its contents are unknown.
  """

  alias Crane.Rescue.Profile

  @boot_grace_s 180

  @type finding :: %{
          id: String.t(),
          severity: :critical | :warn | :info,
          summary: String.t(),
          evidence: String.t(),
          next: String.t()
        }

  @spec run(map(), map()) :: [finding()]
  def run(dump, profile) do
    [
      &reach/2,
      &unavailable_sections/2,
      &store/2,
      &container/2,
      &health/2,
      &runtime/2,
      &supervision/2,
      &mailboxes/2,
      &open_jobs/2,
      &error_events/2,
      &introspection/2,
      &crash_dump/2
    ]
    |> Enum.flat_map(fn rule ->
      try do
        rule.(dump, profile)
      rescue
        e ->
          [
            f(
              "rule_failed",
              :warn,
              "A triage rule raised: #{Exception.message(e)}",
              "findings",
              "This is a defect in the rescue tool; the sections themselves are still valid."
            )
          ]
      end
    end)
    |> Enum.sort_by(&rank/1)
  end

  @spec status([finding()]) :: :ok | :warn | :critical
  def status(findings) do
    cond do
      Enum.any?(findings, &(&1.severity == :critical)) -> :critical
      Enum.any?(findings, &(&1.severity == :warn)) -> :warn
      true -> :ok
    end
  end

  defp rank(%{severity: :critical}), do: 0
  defp rank(%{severity: :warn}), do: 1
  defp rank(_), do: 2

  defp f(id, severity, summary, evidence, next),
    do: %{id: id, severity: severity, summary: summary, evidence: evidence, next: next}

  defp data(dump, name) do
    case dump[:sections][name] do
      %{status: :ok, data: data} -> data
      _ -> nil
    end
  end

  defp reach(dump, _profile) do
    health = data(dump, :health)
    answered = is_map(health) and health[:answered] == true

    case {dump[:reach], answered, dump[:console]} do
      {:live, _, _} ->
        []

      {:offline, true, console} when console != :failed ->
        [
          f(
            "node_alive_rescue_ran_outside",
            :info,
            "The service answers HTTP. This rescue ran outside the node without trying the console, so node sections are skipped.",
            "health",
            "Run it without the offline switch to include the node's own sections."
          )
        ]

      {:offline, true, _} ->
        [
          f(
            "node_alive_console_unreachable",
            :critical,
            "The service answers HTTP but this rescue could not run inside it: the console path to the node is down while the node is up.",
            "health",
            "Check the container's process limit (container section) and the node's distribution settings. Node-level sections of this dump are missing for this reason."
          )
        ]

      {:offline, false, _} ->
        [
          f(
            "node_down",
            :critical,
            "The service node is not running or not answering: no console path and no HTTP answer.",
            "health",
            "Read the container's log for the last boot attempt, then the crash-dump and store sections below. A restart is the operator's decision; take this dump first."
          )
        ]

      _ ->
        []
    end
  end

  defp unavailable_sections(dump, _profile) do
    for {name, %{status: :unavailable, reason: reason}} <- dump[:sections] || %{} do
      severity = if name == :store, do: :critical, else: :warn

      f(
        "section_unavailable:#{name}",
        severity,
        "The #{name} section could not be read: #{reason}",
        "#{name}",
        "Nothing below is evidence about #{name}; treat it as unknown, not as healthy."
      )
    end
  end

  defp store(dump, profile) do
    case data(dump, :store) do
      nil ->
        []

      %{reachable: false, configured: false} ->
        [
          f(
            "store_not_configured",
            :info,
            "No event store is configured for this install.",
            "store",
            "Expected only on an install that runs without one."
          )
        ]

      %{reachable: false, configured: true, error: error} = s when not is_map_key(s, :tcp) ->
        [
          f(
            "store_misconfigured",
            :critical,
            "The event store's configuration cannot be used (#{error}); no connection was tried.",
            "store",
            "Check the store URL and schema name in the install's configuration."
          )
        ]

      %{reachable: false} = s ->
        [
          f(
            "store_unreachable",
            :critical,
            "The event store cannot be reached (#{s[:tcp] || s[:error]}). Nothing durable can be written or read.",
            "store",
            "Check that the database container or host is up and on the same network; the node buffers or drops events while this lasts."
          )
        ]

      %{error: error} ->
        [
          f(
            "store_unreadable",
            :critical,
            "The event store accepts connections but could not be read: #{inspect(error)}",
            "store",
            "Check credentials and that the store's schema exists."
          )
        ]

      %{reachable: true} = s ->
        silent = Profile.threshold(profile, "store_silent_minutes") * 60

        parts =
          for {k, %{error: e}} <- s,
              do:
                f(
                  "store_part_failed:#{k}",
                  :warn,
                  "Store query `#{k}` failed: #{e}",
                  "store",
                  "The rest of the store section is still valid."
                )

        age = get_in(s, [:tail, :last_event_age_s])

        stale =
          if is_integer(age) and age > silent and dump[:reach] == :live do
            [
              f(
                "store_silent",
                :warn,
                "The node is up but the newest event in the store is #{minutes(age)} old.",
                "store.tail",
                "Either the node is idle or its appends are failing. Compare with the health section's event-log fields and the node's fallback buffer."
              )
            ]
          else
            []
          end

        parts ++ stale

      _ ->
        []
    end
  end

  defp container(dump, profile) do
    case data(dump, :container) do
      nil ->
        []

      c ->
        pids =
          case c[:pids] do
            %{pct: pct, current: cur, max: max} when is_number(pct) ->
              cond do
                pct >= Profile.threshold(profile, "pids_critical_pct") ->
                  [
                    f(
                      "pids_near_limit",
                      :critical,
                      "The container is at #{pct}% of its process limit (#{cur}/#{max}). At the limit every fork fails while HTTP keeps answering.",
                      "container.pids",
                      "Find what keeps creating processes it never ends (the defunct count is beside it). Only a restart or reaping frees them."
                    )
                  ]

                pct >= Profile.threshold(profile, "pids_warn_pct") ->
                  [
                    f(
                      "pids_high",
                      :warn,
                      "The container is at #{pct}% of its process limit (#{cur}/#{max}).",
                      "container.pids",
                      "Follow the trend; check the defunct count."
                    )
                  ]

                true ->
                  []
              end

            _ ->
              []
          end

        fork =
          case c[:fork] do
            "failed" <> _ = why ->
              [
                f(
                  "fork_failing",
                  :critical,
                  "The container cannot start a child process (#{why}). Every tool that forks is failing.",
                  "container.fork",
                  "This is the process-limit failure in effect, whatever the gauge says."
                )
              ]

            _ ->
              []
          end

        mem =
          case c[:memory_mb] do
            %{pct: pct} when is_number(pct) ->
              if pct >= Profile.threshold(profile, "memory_warn_pct"),
                do: [
                  f(
                    "memory_high",
                    :warn,
                    "The container is at #{pct}% of its memory limit.",
                    "container.memory_mb",
                    "See the largest processes in the processes section."
                  )
                ],
                else: []

            _ ->
              []
          end

        zombies =
          case c[:zombies] do
            n when is_integer(n) and n >= 20 ->
              [
                f(
                  "zombies",
                  :warn,
                  "#{n} defunct processes are waiting to be reaped.",
                  "container.zombies",
                  "Something is not reaping its children; they count against the process limit."
                )
              ]

            _ ->
              []
          end

        pids ++ fork ++ mem ++ zombies
    end
  end

  defp health(dump, _profile) do
    case data(dump, :health) do
      %{answered: true} = h ->
        status =
          case h[:http_status] do
            200 ->
              []

            code ->
              [
                f(
                  "health_http_#{code}",
                  :critical,
                  "The health endpoint answered HTTP #{code}.",
                  "health",
                  "Read its body in the health section."
                )
              ]
          end

        degraded =
          case h[:body] do
            %{"degraded" => [_ | _] = reasons} ->
              for r <- reasons do
                f(
                  "health_degraded",
                  :warn,
                  "The service reports itself degraded: #{inspect(r)}",
                  "health.body.degraded",
                  "This is the service's own statement; the field it names is in the health section."
                )
              end

            _ ->
              []
          end

        status ++ degraded

      _ ->
        []
    end
  end

  defp runtime(dump, profile) do
    case data(dump, :runtime) do
      nil ->
        []

      r ->
        limit = Profile.threshold(profile, "limit_warn_pct")

        for key <- [:processes, :ports, :atoms],
            g = r[key],
            is_map(g),
            is_number(g[:pct]),
            g[:pct] >= limit do
          f(
            "vm_#{key}_high",
            :warn,
            "The VM is at #{g.pct}% of its #{key} limit (#{g.count}/#{g.limit}).",
            "runtime.#{key}",
            "A VM that reaches this limit stops; find what is creating #{key}."
          )
        end
    end
  end

  defp supervision(dump, _profile) do
    case data(dump, :supervision) do
      %{supervisors: sups} ->
        Enum.flat_map(sups, fn
          %{restarting: [_ | _] = ids, supervisor: path} ->
            [
              f(
                "child_restarting",
                :critical,
                "#{path} is restarting #{Enum.join(ids, ", ")} right now.",
                "supervision",
                "A child that keeps restarting takes its supervisor down when the restart budget runs out. Its crash reason is in the node's log."
              )
            ]

          %{unavailable: reason, supervisor: path} ->
            case get_in(data(dump, :runtime) || %{}, [:uptime_s]) do
              up when is_integer(up) and up < @boot_grace_s ->
                [
                  f(
                    "supervisor_busy_at_boot",
                    :warn,
                    "#{path} did not answer (#{reason}); the node started #{up} s ago and may still be booting.",
                    "supervision / runtime.uptime_s",
                    "Run this again in a minute. If it still does not answer, a child is hanging in its start: the node's log names it."
                  )
                ]

              _ ->
                [
                  f(
                    "supervisor_unresponsive",
                    :critical,
                    "#{path} did not answer: #{reason}",
                    "supervision",
                    "A supervisor that does not answer is itself stuck, usually inside the start of one child. The node's log names the last child it started."
                  )
                ]
            end

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  defp mailboxes(dump, profile) do
    case data(dump, :processes) do
      %{by_mailbox: procs} ->
        limit = Profile.threshold(profile, "queue_warn")

        for p <- procs, p.mailbox >= limit do
          f(
            "mailbox_backlog",
            :warn,
            "#{p.name} has #{p.mailbox} waiting messages (at #{p.at}).",
            "processes.by_mailbox",
            "A growing mailbox means the process is slower than its callers, or stuck in the call shown."
          )
        end

      _ ->
        []
    end
  end

  defp open_jobs(dump, profile) do
    with %{open_jobs: %{jobs: jobs} = oj} <- data(dump, :store) do
      silent = Profile.threshold(profile, "open_job_silent_minutes") * 60
      max_age = Profile.threshold(profile, "open_job_max_age_days") * 86_400
      silent_jobs = Enum.filter(jobs, &(is_integer(&1.silent_s) and &1.silent_s > silent))
      {stale, old} = Enum.split_with(silent_jobs, &(&1.opened_age_s <= max_age))

      case stale do
        [] ->
          if old == [],
            do: [],
            else: [
              f(
                "jobs_open_long_ago",
                :info,
                "#{length(old)} job(s) opened more than #{div(max_age, 86_400)} days ago have no closing record. Listed, not flagged.",
                "store.open_jobs",
                "History unless one of them is the job you are looking for."
              )
            ]

        _ ->
          names = stale |> Enum.take(5) |> Enum.map_join(", ", & &1.stream)

          [
            f(
              "jobs_open_and_silent",
              :warn,
              "#{length(stale)} job(s) were opened, never closed, and have been silent for over #{div(silent, 60)} min (of #{oj.open_unclosed} open among the last #{oj.streams_scanned} job streams): #{names}#{if length(stale) > 5, do: ", ...", else: ""}",
              "store.open_jobs",
              "A job in this state either waits on someone, or ended without its closing record (for example the node restarted under it). The node's own running-jobs view tells the two apart."
            )
          ]
      end
    else
      _ -> []
    end
  end

  defp error_events(dump, profile) do
    with %{window: %{by_type: types}, errors: %{pattern: pattern} = errors} <- data(dump, :store),
         {:ok, re} <- Regex.compile(pattern, "i"),
         {:ok, not_re} <- Regex.compile(errors[:exclude] || "^$", "i") do
      burst = Profile.threshold(profile, "error_burst_per_hour")

      for %{type: type, last_hour: n} <- types,
          n >= burst,
          Regex.match?(re, type),
          not Regex.match?(not_re, type) do
        f(
          "error_burst",
          :warn,
          "#{n} `#{type}` events in the last hour.",
          "store.window / store.errors",
          "The newest samples are in the store section's error list."
        )
      end
    else
      _ -> []
    end
  end

  defp introspection(dump, _profile) do
    case data(dump, :introspection) do
      subjects when is_list(subjects) ->
        for %{unavailable: reason} = s <- subjects do
          f(
            "subject_unavailable",
            :info,
            "Runtime subject `#{s[:name]}` did not answer: #{reason}",
            "introspection",
            "Routine when that component is switched off in this install; a finding when it should be running."
          )
        end

      _ ->
        []
    end
  end

  defp crash_dump(dump, _profile) do
    case data(dump, :crash_dump) do
      %{present: true, age_s: age} = d ->
        [
          f(
            "crash_dump_present",
            if(age < 86_400, do: :warn, else: :info),
            "The VM left a crash dump #{minutes(age)} ago (#{d.path}).",
            "crash_dump",
            "Its first lines (the stated cause) are in the crash_dump section. A crash dump can hold process state: do not share the file itself."
          )
        ]

      _ ->
        []
    end
  end

  defp minutes(s), do: Crane.Rescue.Render.span(s)
end
