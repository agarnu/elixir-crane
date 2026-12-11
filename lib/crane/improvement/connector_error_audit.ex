# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ConnectorErrorAudit do
  @moduledoc """
  Turns connector errors that no one has decided on into review topics for the
  self-improvement loop. It groups undecided ErrorLog records by connector and kind, keeps the
  twelve largest groups, and builds one priority topic per group. Each topic holds checkable
  sub-claims that point at the newest error and the jobs that received it, plus a guidance
  item on the smallest fix. Each group is filed through the curiosity loop, and its records
  are marked filed with the result noted. Failures are logged rather than raised.
  - route/1 files the topics; options are :add_fn (default CuriosityLoop.add_topic/1) and :by
    (default "system_sweep")
  - The application key :connector_error_audit_topics set to false skips filing and records
    :not_filed
  - topic/3 builds the topic map for one connector and kind group
  - title/2 builds the topic title
  """

  require Logger

  alias Crane.Connectors.ErrorLog
  alias Crane.Improvement.CuriosityLoop

  @source "connector_error_audit"
  @quote_chars 600
  @max_groups 12

  @spec route(keyword()) :: [{map(), term()}]
  def route(opts \\ []) do
    add_fn = Keyword.get(opts, :add_fn, &CuriosityLoop.add_topic/1)
    by = Keyword.get(opts, :by, "system_sweep")
    file? = Application.get_env(:crane, :connector_error_audit_topics, true)

    ErrorLog.undecided()
    |> Enum.group_by(&{&1.connector, &1.kind})
    |> Enum.sort_by(fn {_k, recs} -> -length(recs) end)
    |> Enum.take(@max_groups)
    |> Enum.map(fn {{connector, kind}, recs} ->
      topic = topic(connector, kind, recs)

      result =
        if file? do
          try do
            add_fn.(topic)
          rescue
            e -> {:error, Exception.message(e)}
          catch
            :exit, r -> {:error, {:exit, r}}
          end
        else
          :not_filed
        end

      note = "studied by the system sweep: #{result_note(result)}"
      Enum.each(recs, fn r -> ErrorLog.decide(r.id, "filed", by, note) end)
      {topic, result}
    end)
  rescue
    e ->
      Logger.warning("[connector_error_audit] route failed: #{Exception.message(e)}")
      []
  catch
    :exit, r ->
      Logger.warning("[connector_error_audit] route exited: #{inspect(r)}")
      []
  end

  @spec title(String.t(), String.t()) :: String.t()
  def title(connector, kind),
    do: "Connector error: #{connector}/#{kind} — received by crane, undecided"

  @doc false
  def topic(connector, kind, recs) do
    newest = List.first(recs)

    jobs =
      recs
      |> Enum.map(&Map.get(&1.meta, "job_id"))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.take(8)

    quote_text =
      String.slice(newest.raw, 0, @quote_chars) <>
        if(byte_size(newest.raw) > @quote_chars, do: "…", else: "")

    ce_1 =
      %{
        "id" => "ce-1",
        "status" => "open",
        "kind" => "checkable",
        "referents" => [newest.id | jobs],
        "instrument" => "connector_errors",
        "text" =>
          "#{length(recs)} #{connector} error(s) of kind #{kind} were received and nobody decided what to do " <>
            "about them (newest #{newest.id} at #{newest.at}#{jobs_text(jobs)}). The newest reads: #{quote_text} " <>
            "— read the whole record with the connector_errors tool (`get`) and quote what it says. KEEP if " <>
            "the record shows an error crane should handle and nothing handled it; DISCARD if the record " <>
            "shows it was handled, was a probe, or needs nothing; GENUINELY_OPEN if you could not read it."
      }

    ce_2 =
      if jobs == [] do
        []
      else
        [
          %{
            "id" => "ce-2",
            "status" => "open",
            "kind" => "checkable",
            "referents" => jobs,
            "instrument" => "job_record",
            "text" =>
              "The job(s) that received it (#{Enum.join(jobs, ", ")}) ended as if it had not happened: " <>
                "read each with job_record get and quote its ending (done text and status) against the error " <>
                "text. KEEP if a quoted ending neither mentions the error nor acts on it; DISCARD if every " <>
                "receiving job acted on it or reported it; GENUINELY_OPEN if you read no ending."
          }
        ]
      end

    ce_3 =
      %{
        "id" => "ce-3",
        "status" => "open",
        "kind" => "guidance",
        "text" =>
          "If ce-1 holds, name the smallest change that would make this kind of error handled at the " <>
            "point it arrives (a tool result that says what to do, a template fix, an operator note), and " <>
            "the control that would go red without it, citing the record. Say in one line what you did not read."
      }

    %{
      title: title(connector, kind),
      source: @source,
      priority: 1,
      sub_claims: [ce_1] ++ ce_2 ++ [ce_3]
    }
  end

  defp jobs_text([]), do: ""
  defp jobs_text(jobs), do: ", jobs " <> Enum.join(jobs, ", ")

  defp result_note({:ok, id}), do: "topic #{inspect(id)}"
  defp result_note({:duplicate, id}), do: "already open as #{inspect(id)}"
  defp result_note(other), do: inspect(other) |> String.slice(0, 120)
end
