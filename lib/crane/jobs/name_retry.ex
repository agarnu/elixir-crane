# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.NameRetry do
  @moduledoc """
  Tracks repeated failed lookups of named things, such as a tool or actor name that does not
  exist. It takes the miss parsed by Naming.miss/1 from each observation and counts misses per
  noun across a job's steps. Each call returns a verdict: none, a miss below the cap, an
  escape at the cap, or a halt past it. The cap comes from the :name_retry_cap config key,
  bounded by RepeatGuard's ceiling, and defaults to 3. Escape and halt verdicts produce
  guidance text that lists the names already tried and any alternatives offered in the error,
  and escape observations carry name_escape details.
  - track/4 records a miss for an observation and returns the updated misses with a verdict
  - cap/0 returns the effective retry limit
  - signal?/1 reports whether a verdict is an escape or a halt
  - escape_observation/3 attaches guidance and escape metadata to an observation
  - halt_text/3 builds the message for a job stopped after repeated misses
  """

  alias Crane.Naming

  @default_cap 3
  @tried_shown 4

  @type attempt :: %{tool: String.t(), name: String.t(), step: non_neg_integer()}
  @type misses :: %{optional(String.t()) => [attempt()]}
  @type verdict ::
          :none
          | {:miss, String.t(), pos_integer()}
          | {:escape, String.t(), [attempt()]}
          | {:halt, String.t(), [attempt()]}

  def cap,
    do:
      min(
        Application.get_env(:crane, :name_retry_cap, @default_cap),
        Crane.Jobs.RepeatGuard.default_ceiling()
      )

  @spec miss(map()) :: {String.t(), String.t()} | nil
  def miss(%{ok: false, error: error}), do: Naming.miss(error)
  def miss(_), do: nil

  @spec track(misses() | nil, String.t(), map(), non_neg_integer()) :: {misses(), verdict()}
  def track(misses, tool, observation, step) do
    misses = if is_map(misses), do: misses, else: %{}

    case miss(observation) do
      nil ->
        {misses, :none}

      {noun, name} ->
        attempts = Map.get(misses, noun, []) ++ [%{tool: tool, name: name, step: step}]
        n = length(attempts)

        verdict =
          cond do
            n < cap() -> {:miss, noun, n}
            n == cap() -> {:escape, noun, attempts}
            true -> {:halt, noun, attempts}
          end

        {Map.put(misses, noun, attempts), verdict}
    end
  end

  def signal?({:escape, _, _}), do: true
  def signal?({:halt, _, _}), do: true
  def signal?(_), do: false

  @spec escape_observation(map(), String.t(), [attempt()]) :: map()
  def escape_observation(observation, noun, attempts) do
    observation
    |> Map.put(:error, escape_text(noun, attempts, Map.get(observation, :error)))
    |> Map.put(:name_escape, %{noun: noun, attempts: attempts, cap: cap()})
  end

  @spec escape_text(String.t(), [attempt()], term()) :: String.t()
  def escape_text(noun, attempts, error) do
    "STOP GUESSING #{String.upcase(noun)} NAMES: #{length(attempts)} calls have named a #{noun} that does not " <>
      "exist (#{tried(attempts)}). Decide now, and do one of these: use one of the real names offered (below), " <>
      "exactly as written; or find the right one by what it does rather than by guessing its name; " <>
      "or call done reporting this as blocked, saying what you looked for. One more #{noun} name that does " <>
      "not exist ends this job. " <> offered(error)
  end

  @spec halt_text(String.t(), [attempt()], term()) :: String.t()
  def halt_text(noun, attempts, error) do
    "Stopped: #{length(attempts)} calls named a #{noun} that does not exist (#{tried(attempts)}), the last " <>
      "after a warning to stop guessing. #{offered(error)}This job could not find the #{noun} it was looking " <>
      "for — say which #{noun} is meant, or what should be done instead."
  end

  defp offered(error) when is_binary(error) do
    case String.split(error, ~r/`[^`]+` is not a registered [a-z][a-z _-]*?\./, parts: 2) do
      [_, rest] ->
        case String.trim(rest) do
          "" -> ""
          text -> "Offered: " <> ensure_space(text)
        end

      _ ->
        ""
    end
  end

  defp offered(_), do: ""

  defp ensure_space(text), do: if(String.ends_with?(text, " "), do: text, else: text <> " ")

  defp tried(attempts) do
    attempts
    |> Enum.take(-@tried_shown)
    |> Enum.map(fn %{tool: tool, name: name} ->
      if tool == name, do: "`#{clip(name, 60)}`", else: "`#{clip(name, 60)}` via #{tool}"
    end)
    |> Enum.join("; ")
  end

  defp clip(text, n),
    do: if(String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text)
end
