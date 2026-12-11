# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Introspection do
  @moduledoc """
  Discovers the modules in the :crane application that implement the Introspectable behaviour
  and reads their state for inspection. The subject list is scanned once and cached until
  refresh/0 is called. Each subject's introspect call runs in a monitored process with a
  timeout, so a failing subject is reported as unavailable instead of crashing the caller.
  Read state passes through redact/1, which truncates long lists and strings, replaces
  non-printable binaries and secret-shaped strings, converts structs to maps, and redacts URI
  userinfo. Additional subjects can be supplied through the :extra_introspection_subjects
  application key.
  - subjects/0 and names/0 list the discovered subjects
  - subject/1 looks up a subject by normalised name
  - read/1 returns one subject's redacted state
  - read_all/0 reads every subject concurrently and marks failures as unavailable
  - refresh/0 clears the cached subject list
  """

  require Logger

  alias Crane.Introspectable

  @cache_key {__MODULE__, :subjects}
  @read_timeout 5_000
  @max_entries 25
  @max_string 400

  @spec subjects() :: [map()]
  def subjects do
    case :persistent_term.get(@cache_key, nil) do
      nil ->
        found = scan()
        :persistent_term.put(@cache_key, found)
        found

      cached ->
        cached
    end
  end

  @spec refresh() :: :ok
  def refresh do
    _ = :persistent_term.erase(@cache_key)
    :ok
  end

  @spec names() :: [String.t()]
  def names, do: Enum.map(subjects(), & &1.name)

  @spec subject(String.t()) :: map() | nil
  def subject(name) when is_binary(name) do
    normalised = normalise(name)
    Enum.find(subjects(), &(normalise(&1.name) == normalised))
  end

  @spec read(String.t()) :: {:ok, map()} | {:error, term()}
  def read(name) when is_binary(name) do
    case subject(name) do
      nil ->
        {:error, :unknown_subject}

      %{module: module} = subj ->
        with {:ok, state} <- invoke(module) do
          {:ok, Map.put(subj_view(subj), :state, redact(state))}
        end
    end
  end

  @spec read_all() :: [map()]
  def read_all do
    subjects()
    |> Task.async_stream(&one/1,
      timeout: @read_timeout * 2,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(subjects())
    |> Enum.map(fn
      {{:ok, result}, _subj} -> result
      {{:exit, reason}, subj} -> Map.put(subj_view(subj), :unavailable, inspect(reason))
    end)
  end

  defp one(%{module: module} = subj) do
    case invoke(module) do
      {:ok, state} -> Map.put(subj_view(subj), :state, redact(state))
      {:error, {:unavailable, reason}} -> Map.put(subj_view(subj), :unavailable, inspect(reason))
    end
  end

  defp subj_view(subj), do: Map.take(subj, [:name, :summary])

  defp invoke(module) do
    parent = self()
    ref = make_ref()
    {pid, mon} = spawn_monitor(fn -> send(parent, {ref, module.introspect()}) end)

    receive do
      {^ref, state} ->
        Process.demonitor(mon, [:flush])
        {:ok, Introspectable.as_map(state)}

      {:DOWN, ^mon, :process, ^pid, reason} ->
        {:error, {:unavailable, exit_reason(reason)}}
    after
      @read_timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        {:error, {:unavailable, :timeout}}
    end
  end

  defp exit_reason({reason, {GenServer, :call, _}}), do: reason
  defp exit_reason({:timeout, _}), do: :timeout

  defp exit_reason({%{__exception__: true} = e, stack}) when is_list(stack),
    do: Exception.message(e)

  defp exit_reason(reason), do: reason

  @spec redact(term()) :: term()
  def redact(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} -> {k, redact(v)} end)
  end

  @value_structs [DateTime, NaiveDateTime, Date, Time, Decimal, Version]
  def redact(%mod{} = value) when mod in @value_structs, do: value

  def redact(%URI{} = uri) do
    uri
    |> Map.from_struct()
    |> Map.update(:userinfo, nil, fn u -> if is_nil(u), do: nil, else: "[redacted]" end)
    |> redact()
  end

  def redact(%_{} = struct), do: struct |> Map.from_struct() |> redact()

  def redact(list) when is_list(list) do
    case Enum.split(list, @max_entries) do
      {head, []} -> Enum.map(head, &redact/1)
      {head, rest} -> Enum.map(head, &redact/1) ++ [%{truncated: length(rest)}]
    end
  end

  def redact(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&redact/1) |> List.to_tuple()

  def redact(string) when is_binary(string) do
    cond do
      not String.printable?(string) -> "[binary #{byte_size(string)}B]"
      secret_shaped?(string) -> "[redacted]"
      String.length(string) > @max_string -> String.slice(string, 0, @max_string) <> "…"
      true -> string
    end
  end

  def redact(other), do: other
  @prefixes ~w(sk- sk_ pk_ ghp_ gho_ github_pat_ xoxb- xoxp- AKIA hf_ Bearer)
  @entropy_min 24

  @doc false
  @spec secret_shaped?(String.t()) :: boolean()
  def secret_shaped?(string) do
    trimmed = String.trim(string)

    Enum.any?(@prefixes, &String.starts_with?(trimmed, &1)) or
      Regex.match?(~r<^[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@>i, trimmed) or
      high_entropy_run?(trimmed)
  end

  defp high_entropy_run?(string) do
    Regex.match?(~r<^[A-Za-z0-9+/=_]{#{@entropy_min},}$>, string) and
      Regex.match?(~r<[0-9]>, string) and Regex.match?(~r<[A-Za-z]>, string)
  end

  defp scan do
    (modules() ++ Application.get_env(:crane, :extra_introspection_subjects, []))
    |> Enum.filter(&implements?/1)
    |> Enum.uniq()
    |> Enum.map(&declared/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.name)
  end

  @spec modules() :: [module()]
  def modules do
    case :application.get_key(:crane, :modules) do
      {:ok, mods} -> mods
      _ -> []
    end
  end

  @spec implements?(module()) :: boolean()
  def implements?(module) do
    Introspectable in behaviours(module)
  end

  @spec behaviours(module()) :: [module()]
  def behaviours(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :module_info, 1) do
      module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
    else
      []
    end
  end

  defp declared(module) do
    case module.introspect_subject() do
      %{name: name, summary: summary} = decl when is_binary(name) and is_binary(summary) ->
        %{name: name, summary: summary, module: module, via: Map.get(decl, :via)}

      other ->
        Logger.warning(
          "#{inspect(module)} declared a malformed introspect_subject: #{inspect(other)}"
        )

        nil
    end
  end

  defp normalise(name),
    do: name |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_")
end
