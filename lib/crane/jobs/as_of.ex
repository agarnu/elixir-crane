# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.AsOf do
  @moduledoc """
  Supports replaying a job as it stood at a chosen moment. It parses timestamps, reads a job's
  as-of time from its metadata in the context buffer, and hides list entries recorded after
  that time. It also builds the note that tells a reader the view is historical and how many
  later entries were hidden. For tools that cannot answer as of a past moment, it attaches a
  caveat that the result reflects the present and is not evidence about the replay point.
  - parse/1 turns a DateTime or ISO 8601 string into a DateTime, or nil.
  - of/1 returns the as-of time stored for a job id, or nil.
  - cut/3 splits a list into kept entries and a count of hidden ones.
  - caveat/2 and mark/2 attach the historical-limitation caveat to tool results.
  - aware?/1 reports whether a tool is among those that can answer as of a past moment.
  """

  alias Crane.ContextBuffer

  @aware ~w(job_record request_mandate improvement_topics done)

  @spec parse(term()) :: DateTime.t() | nil
  def parse(%DateTime{} = t), do: t

  def parse(s) when is_binary(s) and s != "" do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  def parse(_), do: nil

  @spec of(map()) :: DateTime.t() | nil
  def of(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      %{as_of: %DateTime{} = t} -> t
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def of(_), do: nil

  @spec after?(term(), DateTime.t() | nil) :: boolean()
  def after?(_at, nil), do: false

  def after?(at, %DateTime{} = t) do
    case to_dt(at) do
      %DateTime{} = d -> DateTime.compare(d, t) == :gt
      nil -> false
    end
  end

  @spec cut(list(), DateTime.t() | nil, (term() -> term())) :: {list(), non_neg_integer()}
  def cut(list, nil, _at_fun), do: {list, 0}

  def cut(list, %DateTime{} = t, at_fun) do
    {kept, hidden} = Enum.split_with(list, fn x -> not after?(at_fun.(x), t) end)
    {kept, length(hidden)}
  end

  @spec note(DateTime.t(), non_neg_integer()) :: String.t()
  def note(%DateTime{} = t, hidden) do
    "REPLAY AS OF #{iso(t)}: this read shows the record as it stood at that moment" <>
      if(hidden > 0,
        do: "; #{hidden} later entr#{if hidden == 1, do: "y", else: "ies"} hidden.",
        else: "."
      )
  end

  @spec aware?(String.t()) :: boolean()
  def aware?(tool), do: tool in @aware

  @spec caveat(String.t(), DateTime.t() | nil) :: String.t() | nil
  def caveat(_tool, nil), do: nil

  def caveat(tool, %DateTime{} = t) do
    if aware?(tool),
      do: nil,
      else:
        "REPLAY AS OF #{iso(t)}: #{tool} cannot answer as of that moment — this result is from NOW " <>
          "(#{iso(DateTime.utc_now())}). Whether the call worked, and what it returned, describe the " <>
          "system today, not at #{iso(t)}; do not use it as evidence about then."
  end

  @spec mark(term(), String.t() | nil) :: term()
  def mark(value, nil), do: value

  def mark(%{} = value, caveat) when not is_struct(value),
    do: Map.put(value, :as_of_caveat, caveat)

  def mark(value, caveat), do: %{value: value, as_of_caveat: caveat}

  defp iso(%DateTime{} = t), do: t |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp to_dt(%DateTime{} = d), do: d
  defp to_dt(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} ->
        d

      _ ->
        case NaiveDateTime.from_iso8601(s) do
          {:ok, n} -> DateTime.from_naive!(n, "Etc/UTC")
          _ -> nil
        end
    end
  end

  defp to_dt(_), do: nil
end
