# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Builder do
  @moduledoc """
  Runs isolated builds of proposed code changes and records their outcome. For each proposal
  it copies a toolchain source tree into a scratch workspace, writes the proposed files, and
  runs compile plus a selected set of tests in a write-restricted, network-denied sandbox
  under time limits. When selected tests fail, it re-runs them against an unmodified baseline,
  and it runs a control with only the proposed test files. Builds are serialized through a
  GenServer that claims an id and checks memory and process headroom before starting, and each
  build writes a JSON record and governance events. Workspaces are deleted afterward.
  - build/2 runs a proposal build and returns its record.
  - fetch/1 loads a stored record by id.
  - select_tests/3 picks test files from :auto, a caller list, or :none.
  - checks/2 reports removed modules and runs that selected no tests.
  """

  use GenServer
  require Logger

  alias Crane.Code.Policy
  alias Crane.Governance.CodeProposal

  @default_toolchain "/opt/crane-toolchain"
  @default_erlang_bin "/usr/local/lib/erlang/bin"
  @compile_limit_s 300
  @test_limit_s 600
  @max_tail 6_000
  @max_test_files 12
  @max_failed_names 30
  @default_min_free_mb 2_048
  @default_schedulers 4
  @test_suffix "_" <> "test.exs"

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  def toolchain_root, do: Application.get_env(:crane, :code_toolchain_root, @default_toolchain)

  def builds_root,
    do: Application.get_env(:crane, :code_builds_root, Path.join(CodeProposal.root(), "builds"))

  @spec available() :: :ok | {:error, term()}
  def available do
    root = toolchain_root()

    cond do
      not File.dir?(Path.join(root, "src/_build/test")) ->
        {:error, {:toolchain_missing, root}}

      not File.exists?(Path.join(root, "elixir/bin/mix")) ->
        {:error, {:mix_missing, root}}

      not File.exists?(Path.join(erlang_bin(), "erl")) ->
        {:error, {:erlang_missing, erlang_bin()}}

      true ->
        :ok
    end
  end

  def base do
    case File.read(Path.join(toolchain_root(), "BASE")) do
      {:ok, s} -> String.trim(s)
      _ -> nil
    end
  end

  @spec build([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def build(files, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)

    with {:ok, files} <- CodeProposal.validate_files(files),
         :ok <- available(),
         :ok <- headroom(),
         {:ok, id} <- claim(server) do
      try do
        run(id, files, opts)
      after
        release(server, id)
      end
    end
  end

  @spec fetch(String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id) when is_binary(id) do
    with true <- Regex.match?(~r/^cb-[0-9a-f]{12}$/, id),
         {:ok, json} <- File.read(Path.join(builds_root(), id <> ".json")),
         {:ok, %{} = r} <- Jason.decode(json) do
      {:ok, r}
    else
      _ -> {:error, :not_found}
    end
  end

  @impl true
  def init(:ok), do: {:ok, %{running: nil, ref: nil}}

  defp claim(server) do
    case GenServer.whereis(server) do
      nil -> {:error, :builder_not_running}
      _ -> GenServer.call(server, :claim)
    end
  end

  defp release(server, id), do: GenServer.cast(server, {:release, id})

  @impl true
  def handle_call(:claim, {pid, _}, %{running: nil} = state) do
    id = "cb-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
    {:reply, {:ok, id}, %{state | running: id, ref: Process.monitor(pid)}}
  end

  def handle_call(:claim, _from, %{running: id} = state),
    do: {:reply, {:error, {:builder_busy, id}}, state}

  def handle_call(:status, _from, state), do: {:reply, Map.take(state, [:running]), state}

  @impl true
  def handle_cast({:release, id}, %{running: id, ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    {:noreply, %{state | running: nil, ref: nil}}
  end

  def handle_cast({:release, _}, state), do: {:noreply, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{ref: ref} = state),
    do: {:noreply, %{state | running: nil, ref: nil}}

  def handle_info(_, state), do: {:noreply, state}

  def headroom(dir \\ Application.get_env(:crane, :code_build_cgroup_dir, "/sys/fs/cgroup")) do
    min_mb = Application.get_env(:crane, :code_build_min_free_mb, @default_min_free_mb)

    with {:ok, max} <- read_cg(Path.join(dir, "memory.max")),
         {:ok, cur} <- read_cg(Path.join(dir, "memory.current")) do
      free_mb = if max == :max, do: :unlimited, else: div(max - cur, 1_048_576)
      pids = Crane.Runtime.Pids.status(dir)

      cond do
        free_mb != :unlimited and free_mb < min_mb ->
          {:error, {:insufficient_memory, free_mb, min_mb}}

        is_number(pids[:pct]) and pids[:pct] >= 80 ->
          {:error, {:pids_near_limit, pids[:current], pids[:max]}}

        true ->
          :ok
      end
    else
      {:error, reason} -> {:error, {:cgroup_unreadable, reason}}
    end
  end

  defp read_cg(path) do
    case File.read(path) do
      {:ok, s} ->
        case String.trim(s) do
          "max" ->
            {:ok, :max}

          v ->
            case Integer.parse(v),
              do: (
                {n, ""} -> {:ok, n}
                _ -> {:error, {:unparseable, path}}
              )
        end

      {:error, r} ->
        {:error, {r, path}}
    end
  end

  defp run(id, files, opts) do
    started = System.monotonic_time(:millisecond)
    by = Keyword.get(opts, :by)
    policy = Policy.report(files)

    Crane.EventLog.append("governance", "code_build_started", %{
      id: id,
      by: by,
      proposal: Keyword.get(opts, :proposal_id),
      files: Enum.map(files, & &1["path"]),
      class: policy.class
    })

    ws = workspace(id)

    try do
      :ok = prepare(ws, files)
      compile = step(ws, ["compile"], @compile_limit_s)

      tests =
        if compile.exit_code == 0 do
          case select_tests(ws, files, Keyword.get(opts, :tests, :auto)) do
            %{run: []} = sel ->
              Map.put(sel, :result, nil)

            %{run: run_files} = sel ->
              Map.put(
                sel,
                :result,
                step(ws, ["test" | run_files], @test_limit_s) |> parse_tests()
              )
          end
        end

      baseline =
        if Keyword.get(opts, :baseline, true) and failed?(tests) do
          existing =
            Enum.filter(tests.run, &File.exists?(Path.join([toolchain_root(), "src", &1])))

          if existing != [], do: baseline_run(id, existing)
        end

      checks = checks(files, tests)
      control = control(id, files, compile, tests, opts)

      record = %{
        "id" => id,
        "by" => by,
        "proposal" => Keyword.get(opts, :proposal_id),
        "base" => base(),
        "files" => Enum.map(files, &Map.take(&1, ["path", "delete", "bytes"])),
        "files_sha256" => CodeProposal.files_sha256(files),
        "file_sha256" =>
          Map.new(files, fn f -> {f["path"], sha256(Map.get(f, "content", ""))} end),
        "compile" => summarize(compile),
        "tests" => tests && tests_record(tests),
        "baseline" => baseline,
        "policy" => policy_record(policy),
        "checks" => checks,
        "control" => control,
        "status" => status(compile, tests, baseline),
        "wall_ms" => System.monotonic_time(:millisecond) - started,
        "at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      :ok = write(record)

      Crane.EventLog.append("governance", "code_build_completed", %{
        id: id,
        by: by,
        proposal: record["proposal"],
        status: record["status"],
        base: record["base"],
        files_sha256: record["files_sha256"],
        compile_exit: compile.exit_code,
        tests: record["tests"] && Map.take(record["tests"], ["tests", "failures", "files"]),
        baseline_failures: baseline && baseline["failures"],
        class: record["policy"]["class"],
        concerns: record["policy"]["concerns"],
        checks: checks["concerns"],
        removed: Enum.map(checks["findings"], & &1["text"]),
        control: control_summary(control),
        wall_ms: record["wall_ms"]
      })

      {:ok, record}
    after
      File.rm_rf(ws)
    end
  end

  defp workspace(id) do
    root = Application.get_env(:crane, :code_workspace_root) || default_workspace_root()
    Path.join(root, id)
  end

  defp default_workspace_root do
    if File.dir?("/data/code"),
      do: "/data/code/workspaces",
      else: Path.join(System.tmp_dir!(), "crane-code-ws")
  end

  defp prepare(ws, files) do
    File.mkdir_p!(Path.dirname(ws))

    {_, 0} =
      System.cmd("cp", ["-a", Path.join(toolchain_root(), "src"), ws], stderr_to_stdout: true)

    Enum.each(~w(home tmp data), &File.mkdir_p!(Path.join(ws, &1)))

    Enum.each(files, fn
      %{"path" => p, "delete" => true} ->
        File.rm(Path.join(ws, p))

      %{"path" => p, "content" => c} ->
        dest = Path.join(ws, p)
        File.mkdir_p!(Path.dirname(dest))
        File.write!(dest, c)
    end)
  end

  defp baseline_run(id, test_files) do
    ws = workspace(id <> "-base")

    try do
      :ok = prepare(ws, [])
      r = step(ws, ["test" | test_files], @test_limit_s) |> parse_tests()

      %{
        "files" => test_files,
        "tests" => r.tests,
        "failures" => r.failures,
        "failed" => r.failed,
        "exit_code" => r.exit_code
      }
    after
      File.rm_rf(ws)
    end
  end

  @spec control(String.t(), [map()], map(), map() | nil, keyword()) :: map()
  def control(id, files, compile, tests, opts \\ []) do
    case control_plan(files, compile, tests, Keyword.get(opts, :control, :auto)) do
      {:skip, why} ->
        %{"ran" => false, "why" => why}

      {:run, test_files} ->
        case headroom() do
          :ok -> control_run(id, files, test_files)
          {:error, reason} -> %{"ran" => false, "why" => "headroom: " <> headroom_reason(reason)}
        end
    end
  rescue
    e -> control_error(Exception.message(e))
  catch
    kind, value -> control_error("#{kind} #{inspect(value)}")
  end

  @spec control_plan([map()], map(), map() | nil, :auto | false) ::
          {:run, [String.t()]} | {:skip, String.t()}
  def control_plan(files, compile, tests, setting) do
    test_files =
      for %{"path" => "test/" <> _ = p} = f <- files, f["delete"] != true, test_file?(p), do: p

    lib? = Enum.any?(files, &String.starts_with?(&1["path"], "lib/"))

    cond do
      setting == false -> {:skip, "turned off"}
      test_files == [] -> {:skip, "no test file in the change"}
      not lib? -> {:skip, "no lib file in the change"}
      status(compile, tests, nil) != "passed" -> {:skip, "the main run did not pass"}
      true -> {:run, test_files}
    end
  end

  defp control_run(id, files, test_files) do
    started = System.monotonic_time(:millisecond)
    ws = workspace(id <> "-control")

    try do
      :ok = prepare(ws, Enum.filter(files, &String.starts_with?(&1["path"], "test/")))
      compile = step(ws, ["compile"], @compile_limit_s)

      cond do
        compile.sandbox_failed ->
          control_error(
            "the control's compile step failed in the sandbox (exit #{compile.exit_code})"
          )

        compile.deadline_hit ->
          control_error("the control's compile step hit its #{@compile_limit_s} s deadline")

        compile.exit_code != 0 ->
          control_red(
            compile.exit_code,
            nil,
            "compile_error",
            compile.output,
            test_files,
            0,
            started
          )

        true ->
          control_tests(ws, files, test_files, started)
      end
    after
      File.rm_rf(ws)
    end
  end

  defp control_tests(ws, files, test_files, started) do
    case select_tests(ws, files, test_files) do
      %{run: []} = sel ->
        control_error(
          "no runnable test file among #{Enum.join(test_files, ", ")} (excluded: #{inspect(sel.excluded)})"
        )

      %{run: run, capped: capped} ->
        r = step(ws, ["test" | run], @test_limit_s) |> parse_tests()

        cond do
          r.sandbox_failed ->
            control_error("the control's test step failed in the sandbox (exit #{r.exit_code})")

          r.deadline_hit ->
            control_error("the control's test step hit its #{@test_limit_s} s deadline")

          is_integer(r.failures) and r.failures > 0 ->
            control_red(0, r, "failures", r.output, run, capped, started)

          r.tests == 0 ->
            control_error("the change's test files ran 0 tests")

          is_integer(r.failures) and r.exit_code == 0 ->
            control_red(0, r, "green", r.output, run, capped, started)

          is_integer(r.failures) ->
            control_error("the test run reported 0 failures but exited #{r.exit_code}")

          compile_error?(r.output) ->
            control_red(0, r, "compile_error", r.output, run, capped, started)

          true ->
            control_error("the test run exited #{r.exit_code} with no ExUnit summary")
        end
    end
  end

  defp control_red(compile_exit, r, kind, output, files, capped, started) do
    %{
      "ran" => true,
      "files" => files,
      "capped" => capped,
      "compile_exit" => compile_exit,
      "tests" => r && r.tests,
      "failures" => r && r.failures,
      "failed" => (r && r.failed) || [],
      "red" => kind != "green",
      "kind" => kind,
      "ms" => System.monotonic_time(:millisecond) - started,
      "tail" => tail(output)
    }
  end

  defp compile_error?(out),
    do: Regex.match?(~r/\*\* \(CompileError\)|^== Compilation error in file /m, out)

  defp control_error(msg) do
    short = if String.length(msg) > 200, do: String.slice(msg, 0, 200) <> "…", else: msg
    %{"ran" => false, "why" => "error: " <> short}
  end

  defp headroom_reason({:insufficient_memory, free, need}),
    do: "insufficient memory (#{free} MB free, #{need} MB needed)"

  defp headroom_reason({:pids_near_limit, cur, max}), do: "pids near the limit (#{cur} of #{max})"
  defp headroom_reason({:cgroup_unreadable, r}), do: "cgroup unreadable (#{inspect(r)})"
  defp headroom_reason(other), do: inspect(other)

  def control_summary(%{"ran" => true} = c), do: %{ran: true, red: c["red"], kind: c["kind"]}
  def control_summary(%{"ran" => false} = c), do: %{ran: false, why: c["why"]}
  def control_summary(_), do: nil

  defp step(ws, mix_args, limit_s) do
    launcher = Path.join(:code.priv_dir(:crane), "sandbox_exec.py")
    mix = Path.join([toolchain_root(), "elixir", "bin", "mix"])

    argv =
      [
        "-I",
        launcher,
        "--write-roots=" <> ws,
        "--net=deny",
        "--",
        "/usr/bin/timeout",
        "-k",
        "10",
        Integer.to_string(limit_s),
        mix | mix_args
      ]

    t0 = System.monotonic_time(:millisecond)

    {out, code} =
      try do
        System.cmd(python(), argv, stderr_to_stdout: true, cd: ws, env: env(ws))
      rescue
        e -> {"spawn failed: " <> Exception.message(e), 127}
      end

    %{
      exit_code: code,
      ms: System.monotonic_time(:millisecond) - t0,
      output: strip_ansi(out),
      sandbox_failed: code in [96, 97, 98],
      deadline_hit: code in [124, 137]
    }
  end

  defp env(ws) do
    tc = toolchain_root()

    Crane.ScriptRunner.scoped_env() ++
      [
        {"PATH", Enum.join([erlang_bin(), Path.join(tc, "elixir/bin"), "/usr/bin", "/bin"], ":")},
        {"HOME", Path.join(ws, "home")},
        {"TMPDIR", Path.join(ws, "tmp")},
        {"MIX_HOME", Path.join(tc, "mix-home")},
        {"MIX_ENV", "test"},
        {"HEX_OFFLINE", "1"},
        {"LANG", "C.UTF-8"},
        {"BUMBLEBEE_OFFLINE", "1"},
        {"ERL_FLAGS", "+S #{schedulers()}:#{schedulers()}"},
        {"CRANE_TEST_DATA_ROOT", Path.join(ws, "data")},
        {"ACTORS_PATH", Path.join(ws, "data/no-baked-actors")}
      ]
  end

  defp schedulers, do: Application.get_env(:crane, :code_build_schedulers, @default_schedulers)
  defp erlang_bin, do: Application.get_env(:crane, :code_erlang_bin, @default_erlang_bin)

  defp python do
    Application.get_env(:crane, :codeact_python_path) || System.find_executable("python3") ||
      "/usr/bin/python3"
  end

  @doc false
  def select_tests(_ws, _files, :none),
    do: %{run: [], selected_by: "none", excluded: [], capped: 0}

  def select_tests(ws, _files, list) when is_list(list) do
    {run, excluded} =
      list
      |> Enum.filter(&safe_test_path?/1)
      |> Enum.uniq()
      |> Enum.split_with(&(&1 not in host_artefact_tests()))

    run = Enum.filter(run, &File.exists?(Path.join(ws, &1)))

    %{
      run: Enum.take(run, @max_test_files),
      selected_by: "caller",
      excluded: excluded,
      capped: max(length(run) - @max_test_files, 0)
    }
  end

  def select_tests(ws, files, :auto) do
    changed_tests =
      for %{"path" => "test/" <> _ = p} = f <- files, not f["delete"], test_file?(p), do: p

    modules = files |> module_diff() |> Enum.flat_map(&(&1.baseline ++ &1.new)) |> Enum.uniq()

    stems = for %{"path" => "lib/" <> rest} <- files, do: Path.rootname(rest) <> @test_suffix
    basenames = Enum.map(stems, &("/" <> Path.basename(&1)))

    mentioning =
      Path.wildcard(Path.join(ws, "test/**/*.exs"))
      |> Enum.map(&Path.relative_to(&1, ws))
      |> Enum.filter(&test_file?/1)
      |> Enum.filter(fn rel ->
        Enum.any?(stems, &String.ends_with?(rel, &1)) or
          Enum.any?(basenames, &String.ends_with?(rel, &1)) or
          mentions_any?(Path.join(ws, rel), modules)
      end)

    {run, excluded} =
      Enum.uniq(changed_tests ++ Enum.sort(mentioning))
      |> order_by_relevance(files)
      |> Enum.split_with(&(&1 not in host_artefact_tests()))

    %{
      run: Enum.take(run, @max_test_files),
      selected_by: "auto",
      excluded: excluded,
      capped: max(length(run) - @max_test_files, 0)
    }
  end

  @spec order_by_relevance([String.t()], [map()]) :: [String.t()]
  def order_by_relevance(paths, files) do
    changed =
      MapSet.new(for %{"path" => "test/" <> _ = p} = f <- files, f["delete"] != true, do: p)

    stems = for %{"path" => "lib/" <> rest} <- files, do: Path.basename(rest, Path.extname(rest))

    stem_match? = fn p ->
      base = Path.basename(p)

      Enum.any?(
        stems,
        &(base == &1 <> @test_suffix or
            (String.starts_with?(base, &1 <> "_") and test_file?(base)))
      )
    end

    rank = fn p ->
      cond do
        MapSet.member?(changed, p) -> 0
        stem_match?.(p) -> 1
        true -> 2
      end
    end

    Enum.sort_by(paths, rank)
  end

  defp test_file?(p), do: String.ends_with?(p, @test_suffix)

  @spec module_diff([map()]) :: [
          %{path: String.t(), baseline: [String.t()], new: [String.t()], removed: [String.t()]}
        ]
  def module_diff(files) do
    for %{"path" => "lib/" <> _ = p} = f <- files, String.ends_with?(p, ".ex") do
      baseline = baseline_modules(p)
      new = if is_binary(f["content"]), do: defmodules(f["content"]), else: []
      %{path: p, baseline: baseline, new: new, removed: baseline -- new}
    end
  end

  defp defmodules(c),
    do: Regex.scan(~r/defmodule\s+([A-Z][\w.]*)/, c) |> Enum.map(&List.last/1) |> Enum.uniq()

  defp baseline_modules(p) do
    case File.read(Path.join([toolchain_root(), "src", p])) do
      {:ok, c} -> defmodules(c)
      _ -> []
    end
  end

  @spec checks([map()], map() | nil) :: %{String.t() => list()}
  def checks(files, tests) do
    removed =
      for %{path: p, removed: rs} <- module_diff(files), m <- rs do
        %{
          "path" => p,
          "kind" => "module_removed",
          "text" => m,
          "concern" => "module_removed",
          "detail" =>
            "the baseline file defines #{m}; the new content does not — every caller of it breaks"
        }
      end

    lib_changed = Enum.any?(files, &String.starts_with?(&1["path"], "lib/"))

    untested =
      case tests do
        %{run: []} = t when lib_changed ->
          [
            %{
              "path" => nil,
              "kind" => "no_tests_selected",
              "text" => "no tests ran",
              "concern" => "no_tests_selected",
              "detail" =>
                "a lib/ file changed and the selected test set is empty (selected_by: #{t[:selected_by]}); " <>
                  "this record is evidence of a compile, not of behaviour"
            }
          ]

        nil when lib_changed ->
          []

        _ ->
          []
      end

    findings = removed ++ untested
    %{"concerns" => findings |> Enum.map(& &1["concern"]) |> Enum.uniq(), "findings" => findings}
  end

  defp mentions_any?(_path, []), do: false

  defp mentions_any?(path, modules),
    do: (s = File.read!(path)) && Enum.any?(modules, &String.contains?(s, &1))

  defp safe_test_path?(p) when is_binary(p),
    do:
      String.starts_with?(p, "test/") and CodeProposal.allowed_path?(p) and
        String.ends_with?(p, ".exs")

  defp safe_test_path?(_), do: false

  def max_test_files, do: @max_test_files

  def host_artefact_tests do
    case File.read(Path.join(toolchain_root(), "host-artefact-tests.list")) do
      {:ok, s} -> String.split(s, "\n", trim: true)
      _ -> []
    end
  end

  @doc false
  def parse_tests(%{output: out} = step) do
    {tests, failures} =
      case Regex.run(~r/(\d+) tests?, (\d+) failures?/, out) do
        [_, t, f] -> {String.to_integer(t), String.to_integer(f)}
        _ -> {nil, nil}
      end

    failed =
      Regex.scan(~r/^\s+\d+\) test (.+) \(([\w.]+)\)$/m, out)
      |> Enum.map(fn [_, name, mod] -> "#{mod}: #{name}" end)
      |> Enum.take(@max_failed_names)

    Map.merge(step, %{tests: tests, failures: failures, failed: failed})
  end

  defp failed?(%{result: %{failures: f}}) when is_integer(f) and f > 0, do: true
  defp failed?(%{result: %{exit_code: c}}) when c != 0, do: true
  defp failed?(_), do: false

  defp status(%{sandbox_failed: true}, _, _), do: "sandbox_failed"
  defp status(%{deadline_hit: true}, _, _), do: "deadline_hit"
  defp status(%{exit_code: c}, _, _) when c != 0, do: "compile_failed"
  defp status(_, %{result: nil}, _), do: "compiled"
  defp status(_, nil, _), do: "compiled"
  defp status(_, %{result: %{deadline_hit: true}}, _), do: "deadline_hit"
  defp status(_, %{result: %{failures: 0, exit_code: 0}}, _), do: "passed"

  defp status(_, %{result: %{failed: failed}}, %{"failed" => base_failed})
       when failed != [] and is_list(base_failed) do
    if Enum.all?(failed, &(&1 in base_failed)),
      do: "passed_with_baseline_failures",
      else: "tests_failed"
  end

  defp status(_, _, _), do: "tests_failed"

  defp summarize(%{} = s) do
    %{
      "exit_code" => s.exit_code,
      "ms" => s.ms,
      "warnings" => count_warnings(s.output),
      "undefined" => undefined_refs(s.output),
      "tail" => tail(s.output)
    }
  end

  defp tests_record(%{result: nil} = t),
    do: %{"files" => [], "selected_by" => t.selected_by, "excluded" => t.excluded}

  defp tests_record(%{result: r} = t) do
    %{
      "files" => t.run,
      "selected_by" => t.selected_by,
      "excluded" => t.excluded,
      "capped" => t.capped,
      "tests" => r.tests,
      "failures" => r.failures,
      "failed" => r.failed,
      "exit_code" => r.exit_code,
      "ms" => r.ms,
      "tail" => tail(r.output)
    }
  end

  defp policy_record(p) do
    %{
      "class" => Atom.to_string(p.class),
      "concerns" => Enum.map(p.concerns, &Atom.to_string/1),
      "findings" =>
        Enum.map(
          p.findings,
          &%{
            "path" => &1.path,
            "kind" => Atom.to_string(&1.kind),
            "line" => &1.line,
            "text" => &1.text,
            "concern" => Atom.to_string(&1.concern)
          }
        ),
      "unparsed" => p.unparsed
    }
  end

  @doc false
  def count_warnings(out), do: length(Regex.scan(~r/^\s*warning: /m, out))

  @doc false
  def undefined_refs(out) do
    Regex.scan(~r/^\s*warning: (\S+) is undefined(?: \(module (\S+) is not available)?/m, out)
    |> Enum.map(fn
      [_, ref, mod] -> "#{ref} (module #{mod} is not available)"
      [_, ref] -> ref
    end)
    |> Enum.uniq()
    |> Enum.take(@max_failed_names)
  end

  defp tail(out) do
    if byte_size(out) > @max_tail,
      do: "[…]" <> binary_part(out, byte_size(out) - @max_tail, @max_tail),
      else: out
  end

  defp strip_ansi(s), do: s |> String.replace(~r/\e\[[0-9;]*m/, "") |> String.replace_invalid()

  defp sha256(c), do: :crypto.hash(:sha256, c) |> Base.encode16(case: :lower)

  defp write(%{"id" => id} = r) do
    File.mkdir_p!(builds_root())
    File.write(Path.join(builds_root(), id <> ".json"), Jason.encode!(r, pretty: true))
  end
end
