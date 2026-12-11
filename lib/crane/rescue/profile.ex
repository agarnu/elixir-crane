# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Profile do
  @moduledoc """
  Loads the rescue profile, a string-keyed map of settings read by the rescue tooling.
  Built-in defaults are merged with an optional profile.json from the application's rescue
  priv directory, then with overrides from the :crane application config under Crane.Rescue,
  with later sources winning key by key and nested maps merged recursively. The loader records
  where the settings came from in a _source key. The module also reads an optional levers.md
  text file, resolves configured module names to loaded modules, and looks up numeric
  thresholds.
  - load/0 builds the merged profile map
  - levers/0 returns the levers.md text or nil
  - module/2 resolves a configured module name to a loaded module or nil
  - threshold/2 reads a value from the thresholds section
  - defaults/0 returns the built-in default map
  """

  @defaults %{
    "app" => "crane",
    "root_supervisor" => "Crane.Supervisor",
    "health_path" => "/health",
    "port_env" => "PORT",
    "default_port" => 4001,
    "store_repo" => "Crane.Repo",
    "store_schema_from" => "Crane.EventStore",
    "store_url_env" => "DATABASE_URL",
    "job_stream_prefix" => "job:",
    "job_open_events" => ["job_submitted", "job_started"],
    "job_terminal_events" => ["job_completed", "job_failed", "job_cancelled"],
    "error_event_pattern" =>
      "error|fail|denied|refused|halt|abort|exceeded|unavailable|degrad|timeout|crash",
    "error_event_exclude" => nil,
    "introspection" => "Crane.Introspection",
    "completion" => "Crane.RoutedCompletion",
    "local_backends" => "Crane.LocalBackends",
    "event_log" => "Crane.EventLog",
    "record_stream" => "runtime:rescue",
    "record_event" => "rescue_ran",
    "thresholds" => %{
      "store_silent_minutes" => 30,
      "pids_warn_pct" => 70,
      "pids_critical_pct" => 90,
      "memory_warn_pct" => 90,
      "limit_warn_pct" => 80,
      "queue_warn" => 1000,
      "open_job_silent_minutes" => 60,
      "open_job_max_age_days" => 7,
      "error_burst_per_hour" => 10
    }
  }

  def defaults, do: @defaults

  @spec load() :: map()
  def load do
    {file, source} = read_file()

    overrides =
      :crane
      |> Application.get_env(Crane.Rescue, [])
      |> stringify()

    @defaults
    |> deep_merge(file)
    |> deep_merge(overrides)
    |> Map.put(
      "_source",
      if(overrides == %{}, do: source, else: source <> " + application config")
    )
  end

  defp stringify(kv) when is_map(kv) or is_list(kv) do
    if is_map(kv) or Keyword.keyword?(kv),
      do:
        Map.new(kv, fn {k, v} ->
          {to_string(k),
           if(is_map(v) or (is_list(v) and v != [] and Keyword.keyword?(v)),
             do: stringify(v),
             else: v
           )}
        end),
      else: kv
  end

  defp read_file do
    path = priv_path("profile.json")

    with {:ok, body} <- File.read(path),
         {:ok, %{} = map} <- decode(body) do
      {map, path}
    else
      {:error, reason} -> {%{}, "built-in defaults (#{path}: #{inspect(reason)})"}
      other -> {%{}, "built-in defaults (#{path}: #{inspect(other)})"}
    end
  end

  defp decode(body) do
    if Code.ensure_loaded?(Jason), do: Jason.decode(body), else: {:error, :no_json_library}
  end

  def priv_path(name) do
    base =
      case :code.priv_dir(:crane) do
        {:error, _} -> Path.join(File.cwd!(), "priv")
        dir -> List.to_string(dir)
      end

    Path.join([base, "rescue", name])
  end

  @spec levers() :: String.t() | nil
  def levers do
    case File.read(priv_path("levers.md")) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  @spec module(map(), String.t()) :: module() | nil
  def module(profile, key) do
    case Map.get(profile, key) do
      name when is_binary(name) and name != "" ->
        mod = Module.concat([name])
        if Code.ensure_loaded?(mod), do: mod, else: nil

      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod), do: mod, else: nil

      _ ->
        nil
    end
  end

  def threshold(profile, key), do: get_in(profile, ["thresholds", key])

  defp deep_merge(a, b) when is_map(a) and is_map(b) do
    Map.merge(a, b, fn _k, x, y -> if is_map(x) and is_map(y), do: deep_merge(x, y), else: y end)
  end
end
