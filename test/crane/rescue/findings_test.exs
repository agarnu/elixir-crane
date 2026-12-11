# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.FindingsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Rescue.{Findings, Profile}

  defp profile, do: Profile.defaults()

  defp ok(data), do: %{status: :ok, data: data}

  defp dump(sections, opts \\ []) do
    %{
      reach: Keyword.get(opts, :reach, :live),
      console: Keyword.get(opts, :console, :not_tried),
      sections: Map.new(sections),
      section_order: Enum.map(sections, &elem(&1, 0))
    }
  end

  defp run(d), do: Findings.run(d, profile())
  defp ids(d), do: d |> run() |> Enum.map(& &1.id)
  defp find(d, id), do: Enum.find(run(d), &(&1.id == id))

  defp health_up,
    do:
      ok(%{
        url: "http://127.0.0.1:4001/health",
        answered: true,
        http_status: 200,
        body: %{"status" => "ok"}
      })

  defp health_down,
    do: ok(%{url: "http://127.0.0.1:4001/health", answered: false, error: ":econnrefused"})

  describe "reach" do
    test "offline and no HTTP answer: node_down (critical); live: nothing" do
      d = dump([health: health_down()], reach: :offline)
      assert %{severity: :critical} = find(d, "node_down")
      assert ids(dump([health: health_down()], reach: :live)) == []
    end

    test "offline, HTTP answers, console failed: node_alive_console_unreachable (critical)" do
      d = dump([health: health_up()], reach: :offline, console: :failed)
      assert %{severity: :critical} = find(d, "node_alive_console_unreachable")
      refute "node_alive_rescue_ran_outside" in ids(d)
      refute "node_down" in ids(d)
    end

    test "offline, HTTP answers, console not tried: node_alive_rescue_ran_outside (info), not the critical one" do
      d = dump([health: health_up()], reach: :offline, console: :not_tried)
      assert %{severity: :info} = find(d, "node_alive_rescue_ran_outside")
      refute "node_alive_console_unreachable" in ids(d)
      assert Findings.status(run(d)) == :ok
    end

    test "offline with the health section itself unreadable counts as no answer (node_down)" do
      d =
        dump([health: %{status: :unavailable, reason: "timeout"}],
          reach: :offline,
          console: :failed
        )

      assert "node_down" in ids(d)
      refute "node_alive_console_unreachable" in ids(d)
    end
  end

  describe "section_unavailable" do
    test "fires for an :unavailable section, not for a :skipped or :ok one" do
      d =
        dump(
          runtime: %{status: :unavailable, reason: "boom"},
          processes: %{status: :skipped, reason: "not on the service node"},
          container: ok(%{})
        )

      assert ids(d) == ["section_unavailable:runtime"]
      assert %{severity: :warn, summary: s} = find(d, "section_unavailable:runtime")
      assert s =~ "boom"
    end

    test "an unavailable store section is critical, other unavailable sections are warn" do
      d =
        dump(
          store: %{status: :unavailable, reason: "timeout after 25 s"},
          crash_dump: %{status: :unavailable, reason: "eacces"}
        )

      assert %{severity: :critical} = find(d, "section_unavailable:store")
      assert %{severity: :warn} = find(d, "section_unavailable:crash_dump")
      assert Findings.status(run(d)) == :critical
      assert ids(dump(store: %{status: :skipped, reason: "r"})) == []
    end
  end

  describe "store" do
    test "store_unreachable (critical) when configured and not reachable" do
      d = dump(store: ok(%{reachable: false, tcp: ":econnrefused", host: "db", port: 5432}))
      assert %{severity: :critical, summary: s} = find(d, "store_unreachable")
      assert s =~ "econnrefused"
      refute "store_not_configured" in ids(d)
    end

    test "store_not_configured (info) when nothing is configured, not store_unreachable" do
      d = dump(store: ok(%{reachable: false, configured: false, error: ":not_configured"}))
      assert %{severity: :info} = find(d, "store_not_configured")
      refute "store_unreachable" in ids(d)
    end

    test "store_misconfigured (critical) when the configuration is unusable and no connection was tried" do
      d =
        dump(
          store:
            ok(%{reachable: false, configured: true, error: "{:bad_schema_name, \"evil; drop\"}"})
        )

      assert %{severity: :critical, summary: s} = find(d, "store_misconfigured")
      assert s =~ "no connection was tried"
      refute "store_unreachable" in ids(d)

      refute "store_misconfigured" in ids(
               dump(store: ok(%{reachable: false, tcp: ":econnrefused", host: "db", port: 5432}))
             )
    end

    test "store_unreadable when reachable but the head query errored" do
      d = dump(store: ok(%{reachable: true, schema: "public", error: "relation does not exist"}))
      assert %{severity: :critical} = find(d, "store_unreadable")
      assert ids(dump(store: ok(healthy_store(30)))) == []
    end

    test "store_silent only when reach is :live and the newest event is older than the threshold" do
      old = 31 * 60

      assert %{severity: :warn} =
               find(dump([store: ok(healthy_store(old))], reach: :live), "store_silent")

      refute "store_silent" in ids(
               dump([store: ok(healthy_store(old))], reach: :offline, console: :not_tried)
             )

      refute "store_silent" in ids(dump([store: ok(healthy_store(29 * 60))], reach: :live))
    end

    test "store_part_failed:<k> for each part that carries an error, and only those" do
      s =
        healthy_store(10)
        |> Map.put(:window, %{error: "canceling statement due to statement timeout"})

      d = dump(store: ok(s))
      assert ids(d) == ["store_part_failed:window"]
      assert find(d, "store_part_failed:window").summary =~ "statement timeout"
    end
  end

  describe "container" do
    test "pids_near_limit at >= critical pct, pids_high at >= warn pct, nothing below" do
      g = fn pct -> dump(container: ok(%{pids: %{pct: pct, current: round(pct), max: 100}})) end
      assert %{severity: :critical} = find(g.(95.0), "pids_near_limit")
      refute "pids_high" in ids(g.(95.0))
      assert %{severity: :warn} = find(g.(75.0), "pids_high")
      refute "pids_near_limit" in ids(g.(75.0))
      assert ids(g.(50.0)) == []
    end

    test "an unlimited pids gauge (pct nil) fires nothing" do
      assert ids(dump(container: ok(%{pids: %{current: 10, max: "unlimited", pct: nil}}))) == []
    end

    test "fork_failing when the fork probe failed; ok fork is silent" do
      assert %{severity: :critical} =
               find(dump(container: ok(%{fork: "failed: eagain"})), "fork_failing")

      assert ids(dump(container: ok(%{fork: "ok"}))) == []
      assert ids(dump(container: ok(%{fork: "skipped: no `true` executable"}))) == []
    end

    test "memory_high at the threshold, not below" do
      assert %{severity: :warn} =
               find(
                 dump(container: ok(%{memory_mb: %{pct: 91.0, current: 91, max: 100}})),
                 "memory_high"
               )

      assert ids(dump(container: ok(%{memory_mb: %{pct: 50.0, current: 50, max: 100}}))) == []
    end

    test "zombies at 20 or more, not below, and not when the count is unavailable" do
      assert %{severity: :warn} = find(dump(container: ok(%{zombies: 20})), "zombies")
      assert ids(dump(container: ok(%{zombies: 19}))) == []
      assert ids(dump(container: ok(%{zombies: "unavailable: :eacces"}))) == []
    end
  end

  describe "health" do
    test "health_http_<code> (critical) for a non-200 answer" do
      d = dump(health: ok(%{answered: true, http_status: 503, body: "busy"}))
      assert %{severity: :critical} = find(d, "health_http_503")
      assert ids(dump(health: health_up())) == []
    end

    test "a non-200 answer that also carries a degraded list reports both" do
      d =
        dump(
          health: ok(%{answered: true, http_status: 503, body: %{"degraded" => ["event_log"]}})
        )

      assert "health_http_503" in ids(d)
      assert "health_degraded" in ids(d)
    end

    test "health_degraded (warn) once per reason in the body's degraded list; empty list is silent" do
      d =
        dump(
          health:
            ok(%{answered: true, http_status: 200, body: %{"degraded" => ["event_log", "vendor"]}})
        )

      assert Enum.count(run(d), &(&1.id == "health_degraded")) == 2

      assert ids(dump(health: ok(%{answered: true, http_status: 200, body: %{"degraded" => []}}))) ==
               []
    end
  end

  describe "runtime" do
    test "vm_processes_high at the limit pct, not below" do
      hi = %{
        processes: %{count: 850, limit: 1000, pct: 85.0},
        ports: %{count: 1, limit: 100, pct: 1.0}
      }

      lo = %{
        processes: %{count: 100, limit: 1000, pct: 10.0},
        ports: %{count: 1, limit: 100, pct: 1.0}
      }

      assert ids(dump(runtime: ok(hi))) == ["vm_processes_high"]
      assert ids(dump(runtime: ok(lo))) == []
    end
  end

  describe "supervision" do
    test "child_restarting fires; not_running children alone do not" do
      restarting = %{
        supervisors: [%{supervisor: "Crane.Supervisor", restarting: ["Foo"], not_running: []}]
      }

      not_running = %{
        supervisors: [
          %{supervisor: "Crane.Supervisor", restarting: [], not_running: ["Bar", "Baz"]}
        ]
      }

      assert %{severity: :critical} = find(dump(supervision: ok(restarting)), "child_restarting")
      assert ids(dump(supervision: ok(not_running))) == []
    end

    defp unresponsive,
      do:
        ok(%{
          supervisors: [%{supervisor: "Crane.Supervisor/X", unavailable: "timeout after 5000ms"}]
        })

    test "supervisor_unresponsive (critical) for a supervisor that did not answer, with no runtime section" do
      d = dump(supervision: unresponsive())
      assert %{severity: :critical} = find(d, "supervisor_unresponsive")
      refute "supervisor_busy_at_boot" in ids(d)

      ok_sup =
        ok(%{supervisors: [%{supervisor: "Crane.Supervisor", restarting: [], not_running: []}]})

      assert ids(dump(supervision: ok_sup, runtime: ok(%{uptime_s: 10}))) == []
    end

    test "uptime below 180 s: supervisor_busy_at_boot (warn), not supervisor_unresponsive" do
      d = dump(supervision: unresponsive(), runtime: ok(%{uptime_s: 179}))
      assert %{severity: :warn, summary: s} = find(d, "supervisor_busy_at_boot")
      assert s =~ "179 s ago"
      refute "supervisor_unresponsive" in ids(d)
    end

    test "uptime at or above 180 s: supervisor_unresponsive (critical), not busy_at_boot" do
      for up <- [180, 3600] do
        d = dump(supervision: unresponsive(), runtime: ok(%{uptime_s: up}))
        assert %{severity: :critical} = find(d, "supervisor_unresponsive")
        refute "supervisor_busy_at_boot" in ids(d)
      end
    end

    test "a runtime section that was not read gives no boot grace" do
      d =
        dump(
          supervision: unresponsive(),
          runtime: %{status: :skipped, reason: "r", data: %{uptime_s: 5}}
        )

      assert "supervisor_unresponsive" in ids(d)
      refute "supervisor_busy_at_boot" in ids(d)
    end
  end

  describe "processes" do
    test "mailbox_backlog at queue_warn or more, not below" do
      p = fn n ->
        dump(
          processes:
            ok(%{by_mailbox: [%{name: "Crane.X", mailbox: n, at: "Crane.X.handle_call/3"}]})
        )
      end

      assert %{severity: :warn} = find(p.(1000), "mailbox_backlog")
      assert ids(p.(999)) == []
    end
  end

  describe "open jobs" do
    defp jobs_store(jobs) do
      healthy_store(10)
      |> Map.put(:open_jobs, %{
        prefix: "job:",
        streams_scanned: 50,
        scan_limit: 5000,
        opened: 10,
        open_unclosed: length(jobs),
        shown: length(jobs),
        jobs: jobs
      })
    end

    defp job(silent_s, opened_age_s),
      do: %{
        stream: "job:#{System.unique_integer([:positive])}",
        silent_s: silent_s,
        opened_age_s: opened_age_s
      }

    test "jobs_open_and_silent for a recent job silent past the threshold" do
      d = dump(store: ok(jobs_store([job(2 * 3600, 3 * 3600)])))
      assert %{severity: :warn} = find(d, "jobs_open_and_silent")
      refute "jobs_open_long_ago" in ids(d)
    end

    test "jobs_open_long_ago (info) instead when the job was opened past the age cap" do
      d = dump(store: ok(jobs_store([job(10 * 86_400, 10 * 86_400)])))
      assert %{severity: :info} = find(d, "jobs_open_long_ago")
      refute "jobs_open_and_silent" in ids(d)
    end

    test "nothing when the open job is still active" do
      assert ids(dump(store: ok(jobs_store([job(60, 3600)])))) == []
      assert ids(dump(store: ok(jobs_store([])))) == []
    end
  end

  describe "error events" do
    defp err_store(type, n) do
      healthy_store(10)
      |> Map.put(:window, %{
        by_type: [%{type: type, count: n, last_hour: n, last_24h: n, last_at: "x"}]
      })
      |> Map.put(:errors, %{pattern: Profile.defaults()["error_event_pattern"], samples: []})
    end

    test "error_burst for an error-like type at the hourly threshold; not below, not for a plain type" do
      assert %{severity: :warn} =
               find(dump(store: ok(err_store("job_failed", 10))), "error_burst")

      assert ids(dump(store: ok(err_store("job_failed", 9)))) == []
      assert ids(dump(store: ok(err_store("job_started", 500)))) == []
    end

    test "an excluded error-like type does not raise error_burst; the same type without the exclusion does" do
      type = "error_decided"
      excluded = err_store(type, 50) |> put_in([:errors, :exclude], "_decided$")
      assert ids(dump(store: ok(excluded))) == []
      noop = err_store(type, 50) |> put_in([:errors, :exclude], "^$")
      assert "error_burst" in ids(dump(store: ok(noop)))
      assert "error_burst" in ids(dump(store: ok(err_store(type, 50))))

      both =
        excluded
        |> Map.update!(:window, fn w ->
          %{
            w
            | by_type:
                w.by_type ++
                  [%{type: "job_failed", count: 50, last_hour: 50, last_24h: 50, last_at: "x"}]
          }
        end)

      assert [%{id: "error_burst", summary: s}] = run(dump(store: ok(both)))
      assert s =~ "job_failed"
    end
  end

  describe "introspection" do
    test "subject_unavailable for a subject that did not answer; answering subjects are silent" do
      d =
        dump(
          introspection:
            ok([%{name: "queue", unavailable: ":noproc"}, %{name: "board", state: %{}}])
        )

      assert [%{id: "subject_unavailable", severity: :info, summary: s}] = run(d)
      assert s =~ "queue"
      assert ids(dump(introspection: ok([%{name: "board", state: %{}}]))) == []
    end
  end

  describe "crash dump" do
    test "warn when younger than 24 h, info when older, nothing when absent" do
      d = fn age ->
        dump(crash_dump: ok(%{present: true, age_s: age, path: "/app/erl_crash.dump"}))
      end

      assert %{severity: :warn} = find(d.(3600), "crash_dump_present")
      assert %{severity: :info} = find(d.(2 * 86_400), "crash_dump_present")
      assert ids(dump(crash_dump: ok(%{present: false, path: "/app/erl_crash.dump"}))) == []
    end
  end

  describe "sections that were not read" do
    test "no rule fires on data carried by an :unavailable or :skipped section" do
      firing = %{pids: %{pct: 99.0, current: 99, max: 100}, fork: "failed: eagain", zombies: 50}

      for st <- [:unavailable, :skipped] do
        d =
          dump(
            container: %{status: st, reason: "r", data: firing},
            crash_dump: %{status: st, reason: "r", data: %{present: true, age_s: 1, path: "p"}}
          )

        got = ids(d)
        refute "pids_near_limit" in got
        refute "fork_failing" in got
        refute "zombies" in got
        refute "crash_dump_present" in got
      end

      got = ids(dump(container: ok(firing)))
      assert "pids_near_limit" in got and "fork_failing" in got and "zombies" in got
    end
  end

  describe "ordering and status/1" do
    test "findings come back most severe first" do
      d =
        dump(
          crash_dump: ok(%{present: true, age_s: 3 * 86_400, path: "p"}),
          container: ok(%{zombies: 25, fork: "failed: eagain"}),
          introspection: ok([%{name: "x", unavailable: "y"}])
        )

      sev = d |> run() |> Enum.map(& &1.severity)
      assert sev == [:critical, :warn, :info, :info]
    end

    test "status/1 for ok, warn and critical" do
      assert Findings.status([]) == :ok
      assert Findings.status([%{severity: :info}]) == :ok
      assert Findings.status([%{severity: :info}, %{severity: :warn}]) == :warn

      assert Findings.status([%{severity: :warn}, %{severity: :critical}, %{severity: :info}]) ==
               :critical
    end
  end

  defp healthy_store(age_s) do
    %{
      reachable: true,
      tcp: "ok",
      schema: "eventstore",
      events_total: 100,
      host: "db",
      tail: %{requested: 1, returned: 1, last_event_age_s: age_s, events: []}
    }
  end
end
