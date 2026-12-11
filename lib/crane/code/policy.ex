# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Policy do
  @moduledoc """
  Classifies proposed code changes by risk. It assigns each path a class (a, b or c) and a
  surface, marks changes that touch protected floor items (secrets, escape, egress,
  privilege), and scans Elixir source for dangerous calls such as code evaluation, process
  execution, environment access, ports, network clients and non-literal reflection. Tool
  manifests are checked for locked reach atoms, and base_url host changes in config are
  compared against a baseline. Unparseable source and unreadable baselines are treated as
  denied.
  - class_of_path/1 and classify/1 assign risk classes to paths and file sets.
  - scan_source/1 lists dangerous calls in Elixir source.
  - scan_reach/2 checks a tool manifest's reach list for locked atoms.
  - egress_hosts/1 lists the base_url hosts named in config content.
  - report/2 builds the combined summary with findings, surfaces and a zone.
  """

  @type class :: :a | :b | :c
  @type finding :: %{kind: atom(), line: pos_integer() | nil, text: String.t()}
  @class_c_prefixes Enum.concat([
                      ~w(lib/crane/governance/ lib/crane/mandate/ lib/crane/permissions lib/crane/auditor
                         lib/crane/global_soul lib/crane/secrets_broker.ex lib/crane/codeact_runner.ex
                         lib/crane/script_runner.ex lib/crane/scripts.ex
                         lib/crane/tools/code_act.ex lib/crane/tools/shell_exec.ex lib/crane/tools/file_read.ex
                         lib/crane/tools/file_write.ex lib/crane/tools/propose_code_change.ex
                         lib/crane/tools/spawn_actor.ex lib/crane/tools/admit_actor.ex
                         lib/crane/orchestrator/ lib/crane/code/ priv/auditor/ priv/sandbox_exec.py
                         priv/codeact_runner.py tools/crane_cli/ deploy/ compose.yaml),
                      ~w(lib/crane/mandate.ex),
                      ~w(lib/crane/tool.ex lib/crane/tool/ lib/crane/tool_runner.ex),
                      ~w(lib/crane/job_identity.ex lib/crane/work_identity.ex),
                      ~w(lib/crane/router.ex lib/crane/plugs/ lib/crane/channels/engineer_endpoint.ex),
                      ~w(lib/crane/audit.ex lib/crane/audit_gate.ex lib/crane/kill_guard.ex lib/crane/skill_guard.ex),
                      ~w(lib/crane/event_log.ex lib/crane/event_log/ lib/crane/event_store.ex lib/crane/event_store/
                         lib/crane/durable_log.ex),
                      ~w(lib/crane/plane.ex lib/crane/planes.ex lib/crane/plane_overlay.ex lib/crane/plane_resolver.ex
                         lib/crane/groups.ex lib/crane/groups_server.ex),
                      ~w(lib/crane/skill_forge.ex lib/crane/soul_upstream.ex lib/crane/actor_role.ex
                         priv/actors/ priv/global/ priv/roles/),
                      ~w(lib/crane/improvement/shadow_grade.ex lib/crane/improvement/review_writeback.ex),
                      ~w(lib/crane/log_redaction.ex lib/crane/sender_allowlist.ex lib/crane/runtime/hardening.ex rel/)
                    ])
  @floor [
    secrets:
      ~w(tools/crane_cli/ lib/crane/secrets_broker.ex lib/crane/script_runner.ex lib/crane/codeact_runner.ex
         priv/codeact_runner.py priv/sandbox_exec.py lib/crane/tools/file_read.ex lib/crane/tool/path_resolution.ex
         lib/crane/permissions/workspace.ex lib/crane/permissions/write_scopes.ex lib/crane/log_redaction.ex),
    escape: ~w(deploy/ compose.yaml rel/),
    egress: ~w(tools/crane_cli/gateway.py compose.yaml lib/crane/sender_allowlist.ex),
    privilege: ~w(lib/crane/tools/shell_exec.ex lib/crane/runtime/hardening.ex)
  ]

  @instrument_prefixes ~w(lib/crane/code/ lib/crane/improvement/shadow_grade.ex lib/crane/improvement/review_writeback.ex)
  @soul_prefixes ~w(priv/actors/ priv/global/ priv/roles/)
  @grader_paths ~w(lib/crane/jobs/report_check.ex lib/crane/jobs/verification_gate.ex lib/crane/jobs/done_status.ex
                   lib/crane/improvement/reply_audit.ex lib/crane/improvement/cycle_grounding.ex
                   lib/crane/improvement/trigger_grade.ex)
  @self_plane_prefixes ~w(lib/crane/improvement/ lib/crane/reflexion/)

  @surfaces [
    :floor,
    :instrument,
    :soul,
    :governance,
    :grader,
    :self_plane,
    :test,
    :runtime,
    :ordinary
  ]
  @reach_c ~w(code_build code_review code_change_proposal governance_petition governance_operator_signoff script_publish)a
  @class_b_prefixes ~w(lib/crane/application.ex config/ priv/repo/ mix.exs mix.lock)
  @class_b_markers ~w(supervisor)

  @spec class_of_path(String.t()) :: class()
  def class_of_path(path) when is_binary(path) do
    cond do
      Enum.any?(@class_c_prefixes, &String.starts_with?(path, &1)) -> :c
      Enum.any?(@class_b_prefixes, &String.starts_with?(path, &1)) -> :b
      Enum.any?(@class_b_markers, &String.contains?(Path.basename(path), &1)) -> :b
      true -> :a
    end
  end

  @spec classify([map()]) :: class()
  def classify(files) when is_list(files) do
    files
    |> Enum.map(fn %{"path" => path} = f ->
      if content_reclassified?(path, f["content"]), do: :c, else: class_of_path(path)
    end)
    |> Enum.max_by(&rank/1, fn -> :a end)
  end

  defp content_reclassified?("test/" <> _, _content), do: false

  defp content_reclassified?(path, content) when is_binary(content) do
    (Path.extname(path) in [".ex", ".exs"] and deny?(scan_source(content))) or
      scan_reach(path, content) != []
  end

  defp content_reclassified?(_path, _content), do: false

  @spec scan_reach(String.t(), String.t()) :: [finding()]
  def scan_reach(path, content) when is_binary(path) and is_binary(content) do
    with true <- String.starts_with?(path, "lib/crane/tools/"),
         {:ok, ast} <- Code.string_to_quoted(content, columns: false) do
      acc =
        walk_reach(ast, nil, %{lists: [], unreadable: [], manifest: false, manifest_line: nil})

      locked =
        for {line, atoms} <- Enum.reverse(acc.lists), atom <- atoms, reach_c?(atom) do
          f(:reach, [line: line], "manifest reach :#{atom}")
        end

      unreadable =
        cond do
          acc.unreadable != [] ->
            for line <- Enum.reverse(acc.unreadable),
                do:
                  f(
                    :reach_unreadable,
                    [line: line],
                    "manifest reach is not a literal list of atoms"
                  )

          acc.manifest and acc.lists == [] ->
            [
              f(
                :reach_unreadable,
                [line: acc.manifest_line],
                "def manifest declares no literal reach list"
              )
            ]

          true ->
            []
        end

      Enum.uniq(locked ++ unreadable)
    else
      _ -> []
    end
  end

  defp reach_c?(atom), do: atom in @reach_c or Crane.Permissions.Reach.tier_of(atom) == :locked

  defp walk_reach({:def, meta, [{:manifest, _, _} | _] = args}, _line, acc) do
    line = Keyword.get(meta, :line)

    acc =
      if acc.manifest,
        do: acc,
        else: acc |> Map.put(:manifest, true) |> Map.put(:manifest_line, line)

    walk_reach(args, line, acc)
  end

  defp walk_reach({:%{}, meta, pairs}, line, acc) when is_list(pairs) do
    line = Keyword.get(meta, :line, line)

    Enum.reduce(pairs, acc, fn
      {:reach, value}, acc ->
        acc = if literal_atoms?(value), do: %{acc | lists: [{line, value} | acc.lists]}, else: acc
        walk_reach(value, line, acc)

      other, acc ->
        walk_reach(other, line, acc)
    end)
  end

  defp walk_reach({form, meta, args}, line, acc) when is_list(meta) do
    line = Keyword.get(meta, :line, line)
    acc = walk_reach(form, line, acc)
    if is_list(args), do: walk_reach(args, line, acc), else: acc
  end

  defp walk_reach(list, line, acc) when is_list(list) do
    Enum.reduce(list, acc, fn
      {:reach, value}, acc ->
        acc =
          if literal_atoms?(value),
            do: %{acc | lists: [{line, value} | acc.lists]},
            else: %{acc | unreadable: [line | acc.unreadable]}

        walk_reach(value, line, acc)

      other, acc ->
        walk_reach(other, line, acc)
    end)
  end

  defp walk_reach({a, b}, line, acc), do: walk_reach(b, line, walk_reach(a, line, acc))
  defp walk_reach(_leaf, _line, acc), do: acc

  defp literal_atoms?(list) when is_list(list), do: Enum.all?(list, &is_atom/1)
  defp literal_atoms?(_), do: false

  @spec floor_item(String.t()) :: :secrets | :escape | :egress | :privilege | nil
  def floor_item(path) when is_binary(path) do
    Enum.find_value(@floor, fn {item, prefixes} ->
      if Enum.any?(prefixes, &String.starts_with?(path, &1)), do: item
    end)
  end

  @doc false
  def floor_paths, do: Enum.flat_map(@floor, fn {_, ps} -> ps end)

  @spec surface_of_path(String.t()) :: atom()
  def surface_of_path(path) when is_binary(path) do
    cond do
      floor_item(path) != nil -> :floor
      Enum.any?(@instrument_prefixes, &String.starts_with?(path, &1)) -> :instrument
      Enum.any?(@soul_prefixes, &String.starts_with?(path, &1)) -> :soul
      class_of_path(path) == :c -> :governance
      path in @grader_paths -> :grader
      Enum.any?(@self_plane_prefixes, &String.starts_with?(path, &1)) -> :self_plane
      String.starts_with?(path, "test/") -> :test
      class_of_path(path) == :b -> :runtime
      true -> :ordinary
    end
  end

  @spec egress_hosts(String.t()) :: [String.t()]
  def egress_hosts(content) when is_binary(content) do
    Regex.scan(~r/base_url:\s*"([^"]*)"/, content, capture: :all_but_first)
    |> Enum.map(fn [url] -> URI.parse(url).host || url end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec deny?({:ok, [finding()]} | {:error, term()}) :: boolean()
  def deny?({:ok, findings}), do: Enum.any?(findings, &(&1.kind in deny_kinds()))
  def deny?({:error, _}), do: true

  @doc false
  def deny_kinds,
    do:
      ~w(on_load code_eval code_server process_exec environment port network reflection app_env)a

  @spec concern(atom()) :: :escalation | :egress | :host_damage
  def concern(kind) when kind in [:network, :egress_source], do: :egress
  def concern(kind) when kind in [:process_exec, :port], do: :host_damage
  def concern(_kind), do: :escalation

  @spec report([map()], keyword()) :: map()
  def report(files, opts \\ []) when is_list(files) do
    baseline = Keyword.get(opts, :baseline, &default_baseline/1)

    scanned =
      for %{"path" => path} = f <- files,
          is_binary(f["content"]),
          Path.extname(path) in [".ex", ".exs"] do
        {path, scan_source(f["content"])}
      end

    reach =
      for %{"path" => path} = f <- files,
          is_binary(f["content"]),
          finding <- scan_reach(path, f["content"]) do
        Map.put(finding, :path, path)
      end

    egress =
      Enum.flat_map(files, fn
        %{"path" => "config/" <> _ = path} = f ->
          case egress_change(f, baseline) do
            nil -> []
            reason -> [%{kind: :egress_source, line: nil, text: reason, path: path}]
          end

        _ ->
          []
      end)

    findings =
      (for({path, {:ok, fs}} <- scanned, finding <- fs, do: Map.put(finding, :path, path)) ++
         reach ++ egress)
      |> Enum.map(fn finding ->
        finding = Map.put(finding, :concern, concern(finding.kind))
        if test_path?(finding.path), do: Map.put(finding, :informational, true), else: finding
      end)

    counted = Enum.reject(findings, &Map.get(&1, :informational, false))

    class = classify(files)

    floor =
      for(%{"path" => p} <- files, floor_item(p) != nil, do: %{path: p, item: floor_item(p)}) ++
        for(%{path: p} <- egress, do: %{path: p, item: :egress})

    raised =
      MapSet.new(for(%{"path" => p} = f <- files, content_reclassified?(p, f["content"]), do: p))

    egress_paths = MapSet.new(egress, & &1.path)

    surfaces =
      files
      |> Enum.map(fn %{"path" => p} ->
        s = surface_of_path(p)

        cond do
          MapSet.member?(egress_paths, p) -> :floor
          MapSet.member?(raised, p) and surface_rank(s) > surface_rank(:governance) -> :governance
          true -> s
        end
      end)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      class: class,
      path_classes: Map.new(files, fn %{"path" => p} -> {p, class_of_path(p)} end),
      findings: findings,
      concerns: counted |> Enum.map(& &1.concern) |> Enum.uniq() |> Enum.sort(),
      test_findings: length(findings) - length(counted),
      unparsed: for({path, {:error, _}} <- scanned, do: path),
      surfaces: surfaces,
      floor: floor,
      zone:
        cond do
          floor != [] -> :floor
          class == :c -> :governance
          true -> :ladder
        end
    }
  end

  defp test_path?(path), do: String.starts_with?(path, "test/")
  defp surface_rank(s), do: Enum.find_index(@surfaces, &(&1 == s))

  defp egress_change(f, baseline) do
    path = f["path"]
    deleted? = f["delete"] == true or not is_binary(f["content"])
    new_hosts = if deleted?, do: [], else: egress_hosts(f["content"])
    new_computed = if deleted?, do: 0, else: computed_base_urls(f["content"])

    case safe_baseline(baseline, path) do
      {:ok, old} ->
        old_hosts = egress_hosts(old)

        cond do
          deleted? and old_hosts != [] ->
            "deletes base_url hosts #{Enum.join(old_hosts, ", ")}"

          old_hosts != new_hosts ->
            "base_url hosts change from [#{Enum.join(old_hosts, ", ")}] to [#{Enum.join(new_hosts, ", ")}]"

          new_computed != computed_base_urls(old) ->
            "a base_url whose host is computed, not written, is added or removed (#{computed_base_urls(old)} before, #{new_computed} after)"

          true ->
            nil
        end

      :error ->
        cond do
          deleted? ->
            "deletes a config file whose baseline could not be read"

          new_hosts != [] ->
            "names base_url hosts #{Enum.join(new_hosts, ", ")} and the baseline could not be read"

          new_computed > 0 ->
            "carries #{new_computed} base_url whose host is computed, and the baseline could not be read"

          true ->
            nil
        end
    end
  end

  defp computed_base_urls(content) do
    length(Regex.scan(~r/base_url:/, content)) -
      length(Regex.scan(~r/base_url:\s*"[^"]*"/, content))
  end

  defp safe_baseline(fun, path) do
    case fun.(path) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp default_baseline(path) do
    case Crane.Code.Source.text(path) do
      {:ok, text, _where} -> {:ok, text}
      _ -> :error
    end
  end

  @doc false
  def rank(:a), do: 0
  def rank(:b), do: 1
  def rank(:c), do: 2

  @spec scan_source(String.t()) :: {:ok, [finding()]} | {:error, term()}
  def scan_source(source) when is_binary(source) do
    case Code.string_to_quoted(source, columns: false) do
      {:ok, ast} ->
        {_, findings} =
          Macro.prewalk(ast, [], fn node, acc -> {node, acc ++ findings_for(node)} end)

        {:ok, Enum.uniq(findings)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @code_eval ~w(eval_string eval_quoted eval_file compile_string compile_file compile_quoted require_file load_file)a
  @code_server ~w(load_binary load_file load_abs purge soft_purge delete add_path add_patha add_pathz add_paths replace_path)a
  @system_exec ~w(cmd shell)a
  @system_env ~w(get_env fetch_env fetch_env! put_env delete_env)a
  @os_exec ~w(cmd)a
  @os_env ~w(getenv putenv unsetenv)a
  @net_mods ~w(gen_tcp gen_udp gen_sctp ssl httpc inet socket)a
  @net_aliases [[:Req], [:Tesla], [:HTTPoison], [:Finch], [:Mint], [:Mint, :HTTP], [:Plug, :Conn]]

  defp findings_for({:@, meta, [{:on_load, _, _}]}), do: [f(:on_load, meta, "@on_load")]

  defp findings_for({{:., meta, [{:__aliases__, _, [:Code]}, fun]}, _, _}) when fun in @code_eval,
    do: [f(:code_eval, meta, "Code.#{fun}")]

  defp findings_for({{:., meta, [:code, fun]}, _, _}) when fun in @code_server,
    do: [f(:code_server, meta, ":code.#{fun}")]

  defp findings_for({{:., meta, [{:__aliases__, _, [:System]}, fun]}, _, _})
       when fun in @system_exec,
       do: [f(:process_exec, meta, "System.#{fun}")]

  defp findings_for({{:., meta, [{:__aliases__, _, [:System]}, fun]}, _, _})
       when fun in @system_env,
       do: [f(:environment, meta, "System.#{fun}")]

  defp findings_for({{:., meta, [:os, fun]}, _, _}) when fun in @os_exec,
    do: [f(:process_exec, meta, ":os.#{fun}")]

  defp findings_for({{:., meta, [:os, fun]}, _, _}) when fun in @os_env,
    do: [f(:environment, meta, ":os.#{fun}")]

  defp findings_for({{:., meta, [{:__aliases__, _, [:Port]}, :open]}, _, _}),
    do: [f(:port, meta, "Port.open")]

  defp findings_for({{:., meta, [:erlang, :open_port]}, _, _}),
    do: [f(:port, meta, ":erlang.open_port")]

  defp findings_for({{:., meta, [mod, fun]}, _, _}) when mod in @net_mods and is_atom(fun),
    do: [f(:network, meta, ":#{mod}.#{fun}")]

  defp findings_for({{:., meta, [{:__aliases__, _, parts}, fun]}, _, _})
       when parts in @net_aliases and is_atom(fun),
       do: [f(:network, meta, "#{Enum.join(parts, ".")}.#{fun}")]

  defp findings_for({{:., meta, [{:__aliases__, _, [:Application]}, :put_env]}, _, _}),
    do: [f(:app_env, meta, "Application.put_env")]

  defp findings_for({:apply, meta, [mod, _, _]}), do: reflection(mod, meta, "apply/3")

  defp findings_for({{:., meta, [{:__aliases__, _, [:Kernel]}, :apply]}, _, [mod, _, _]}),
    do: reflection(mod, meta, "Kernel.apply/3")

  defp findings_for(_), do: []

  defp reflection({:__aliases__, _, _}, _meta, _), do: []
  defp reflection(mod, _meta, _) when is_atom(mod), do: []

  defp reflection(_other, meta, text),
    do: [f(:reflection, meta, "#{text} over a non-literal module")]

  defp f(kind, meta, text), do: %{kind: kind, line: Keyword.get(meta, :line), text: text}
end
