# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Catalog do
  @moduledoc """
  Chooses which tool descriptions are shown in full and which are deferred, so the tool
  catalog fits a token budget. The ceiling comes from the :crane :catalog_token_budget setting
  (default 10,000) and, when a backend is given, is capped at half that backend's max prompt
  tokens. stage/2 reserves the cost of the done-status prompt entry, then fills the budget in
  order: find_capability and delegate always, then any caller-supplied priority names, then
  the rest alphabetically. Descriptions that do not fit are marked deferred and charged their
  deferred-entry size instead. The module owns only this selection logic.
  - budget/0 and budget/1 return the configured token ceiling, the latter capped at half the
    backend's max prompt tokens.
  - stage/2 returns the descriptions in their original order, with a :deferred flag set where
    the budget ran out.
  - deferred_names/1 lists the names of descriptions flagged as deferred.
  """

  alias Crane.LlmPrompt
  @default_budget 10_000
  @never_deferred ["find_capability", "delegate"]

  def budget do
    case Application.fetch_env(:crane, :catalog_token_budget) do
      {:ok, v} -> v
      :error -> @default_budget
    end
  end

  @spec budget(atom()) :: pos_integer() | nil
  def budget(backend) do
    case budget() do
      nil -> nil
      ceiling -> min(ceiling, div(LlmPrompt.budget(backend).max_prompt_tokens, 2))
    end
  end

  @spec stage([map()], keyword()) :: [map()]
  def stage(descriptions, opts \\ []) when is_list(descriptions) do
    budget = Keyword.get_lazy(opts, :budget, &budget/0)

    if is_nil(budget) or descriptions == [] do
      descriptions
    else
      budget = budget - LlmPrompt.estimate_tokens(Crane.Jobs.DoneStatus.prompt_entry())
      priority = @never_deferred ++ Keyword.get(opts, :priority, [])
      by_name = Map.new(descriptions, &{&1.name, &1})

      ordered =
        (priority |> Enum.uniq() |> Enum.filter(&Map.has_key?(by_name, &1))) ++
          (descriptions |> Enum.map(& &1.name) |> Enum.reject(&(&1 in priority)) |> Enum.sort())

      {staged, _spent} =
        Enum.map_reduce(ordered, 0, fn name, spent ->
          desc = Map.fetch!(by_name, name)
          cost = LlmPrompt.estimate_tokens(LlmPrompt.format_tool_entry(desc))

          cond do
            name in @never_deferred ->
              {desc, spent + cost}

            spent + cost <= budget ->
              {desc, spent + cost}

            true ->
              {Map.put(desc, :deferred, true),
               spent + LlmPrompt.estimate_tokens(LlmPrompt.format_deferred_entry(desc))}
          end
        end)

      staged_by_name = Map.new(staged, &{&1.name, &1})
      Enum.map(descriptions, &Map.fetch!(staged_by_name, &1.name))
    end
  end

  @spec deferred_names([map()]) :: [String.t()]
  def deferred_names(descriptions),
    do: descriptions |> Enum.filter(&Map.get(&1, :deferred, false)) |> Enum.map(& &1.name)
end
