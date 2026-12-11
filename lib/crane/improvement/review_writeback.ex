# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReviewWriteback do
  @moduledoc """
  Applies a review grade to the address-board items raised by one cycle. The entry point is
  after_review/5, which plans per-item annotations under the self_graded field, optionally
  demotes qualifying items, logs the result to the event log, and returns a summary map. The
  mode setting controls whether it enacts changes, only annotates, or does nothing, and the
  tag_principle setting controls whether the cycle's source principle is tagged. Terminal
  items are skipped. Ungrounded grades can lower an unclaimed high-priority pending escalation
  once, capped per review. Exceptions and exits are caught and reported in the returned map.
  - after_review/5: grades one cycle and returns the writeback summary
  - plan/4: computes per-item actions without applying them
  - mode/0: reads the curiosity_review_writeback_mode setting (enact, annotate, or off)
  - tag_principle?/0: reads the curiosity_review_writeback_tag_principle setting
  - negative_grades/0: lists the grades treated as negative (ungrounded, restatement, harmful)
  """

  require Logger

  alias Crane.{AddressBoard, EventLog, TrajectoryExtractor}

  @stream "improvement:curiosity"
  @event "review_written_back"
  @field "self_graded"
  @negative ~w(ungrounded restatement harmful)
  @demoting ~w(ungrounded)
  @modes [:enact, :annotate, :off]
  @max_demotions_per_review 3
  @note_clip 300

  @spec mode() :: :enact | :annotate | :off
  def mode do
    case Application.get_env(:crane, :curiosity_review_writeback_mode, :enact) do
      m when m in @modes -> m
      _ -> :enact
    end
  end

  @spec tag_principle?() :: boolean()
  def tag_principle?,
    do: Application.get_env(:crane, :curiosity_review_writeback_tag_principle, true) != false

  @doc false
  def negative_grades, do: @negative

  @doc false
  def max_demotions_per_review, do: @max_demotions_per_review

  @spec after_review(String.t(), String.t(), String.t() | nil, String.t() | nil, keyword()) ::
          map()
  def after_review(job_id, grade, note, by, opts \\ [])
      when is_binary(job_id) and is_binary(grade) do
    grade = String.downcase(grade)
    mode = Keyword.get(opts, :mode, mode())
    now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)

    payload =
      if mode == :off do
        %{
          "job_id" => job_id,
          "grade" => grade,
          "by" => by,
          "mode" => "off",
          "items" => [],
          "tagged" => [],
          "retracted" => [],
          "skipped" => "mode_off"
        }
      else
        items = Keyword.get_lazy(opts, :items, fn -> safely(&AddressBoard.all/0, []) end)
        raised = Enum.filter(items, &(is_map(&1) and &1["job_id"] == job_id))

        actions =
          plan(raised, grade, mode, %{"by" => by, "note" => note, "job_id" => job_id, "at" => now})

        annotate = Keyword.get(opts, :annotate_fn, &AddressBoard.annotate/3)
        applied = Enum.map(actions, &apply_action(&1, annotate))

        tag? = Keyword.get(opts, :tag_principle, tag_principle?())

        tagged =
          if mode == :enact and grade in @demoting,
            do: tag_own_principle(job_id, grade, by, tag?, opts),
            else: []

        skipped =
          cond do
            raised == [] ->
              "no_items"

            grade not in @negative and Enum.all?(applied, &(&1["action"] == "skip")) ->
              "grade_not_negative"

            true ->
              nil
          end

        %{
          "job_id" => job_id,
          "grade" => grade,
          "by" => by,
          "mode" => Atom.to_string(mode),
          "items" => applied,
          "tagged" => tagged,
          "retracted" => [],
          "skipped" => skipped
        }
      end

    log(payload)
    payload
  rescue
    e ->
      Logger.warning("[review_writeback] #{job_id}: #{Exception.message(e)}")

      %{
        "job_id" => job_id,
        "grade" => grade,
        "error" => Exception.message(e),
        "items" => [],
        "retracted" => []
      }
  catch
    :exit, reason ->
      Logger.warning("[review_writeback] #{job_id}: exit #{inspect(reason)}")

      %{
        "job_id" => job_id,
        "grade" => grade,
        "error" => inspect(reason),
        "items" => [],
        "retracted" => []
      }
  end

  @spec plan([map()], String.t(), atom(), map()) :: [map()]
  def plan(items, grade, mode, meta) do
    grade = String.downcase(grade)

    {out, _demoted} =
      Enum.map_reduce(items, 0, fn item, demoted ->
        cond do
          AddressBoard.terminal_status?(item["status"] || "") ->
            {skip(item, "terminal"), demoted}

          grade not in @negative and not is_map(item[@field]) ->
            {skip(item, "grade_not_negative"), demoted}

          true ->
            demote? =
              mode == :enact and grade in @demoting and demoted < @max_demotions_per_review and
                demotable?(item)

            ann = annotation(item, grade, meta, demote?)

            {%{
               "id" => item["id"],
               "action" => if(demote?, do: "annotate+demote", else: "annotate"),
               "reason" => nil,
               "annotation" => ann
             }, if(demote?, do: demoted + 1, else: demoted)}
        end
      end)

    out
  end

  defp skip(item, reason),
    do: %{"id" => item["id"], "action" => "skip", "reason" => reason, "annotation" => nil}

  defp demotable?(item) do
    item["kind"] == "escalation" and item["priority"] == "high" and item["status"] == "pending" and
      not is_binary(item["claimed_by"]) and is_nil(get_in(item, [@field, "demoted_from"]))
  end

  defp annotation(item, grade, meta, demote?) do
    prior = if is_map(item[@field]), do: item[@field], else: %{}
    {note, cut?} = clip(meta["note"])

    base = %{
      "grade" => grade,
      "by" => meta["by"],
      "job_id" => meta["job_id"],
      "note" => note,
      "note_cut" => cut?,
      "at" => meta["at"],
      "read_as" => read_as(grade, meta)
    }

    base =
      cond do
        demote? ->
          Map.merge(base, %{"demoted_from" => item["priority"], "demoted_at" => meta["at"]})

        is_binary(prior["demoted_from"]) ->
          Map.merge(base, Map.take(prior, ["demoted_from", "demoted_at"]))

        true ->
          base
      end

    if prior != %{} and prior["grade"] != grade,
      do: Map.put(base, "previous", Map.take(prior, ["grade", "by", "at"])),
      else: base
  end

  defp read_as(grade, meta) do
    who = if is_binary(meta["by"]) and meta["by"] != "", do: meta["by"], else: "its supervisor"

    "the cycle that raised this item (#{meta["job_id"]}) was graded #{String.upcase(grade)} by #{who}; " <>
      "the item's own fields are unchanged — read its claim against that job's trail before acting on it" <>
      if(grade in @demoting,
        do:
          ". An UNGROUNDED grade lowers an unclaimed escalation's priority once and never raises it again",
        else: ""
      )
  end

  defp clip(nil), do: {nil, false}

  defp clip(note) when is_binary(note) do
    if String.length(note) > @note_clip,
      do: {String.slice(note, 0, @note_clip) <> " […cut]", true},
      else: {note, false}
  end

  defp clip(_), do: {nil, false}

  defp apply_action(%{"action" => "skip"} = a, _annotate), do: Map.delete(a, "annotation")

  defp apply_action(%{"id" => id, "action" => action, "annotation" => ann} = a, annotate) do
    r1 = annotate.(id, @field, ann)

    r2 =
      if action == "annotate+demote",
        do: annotate.(id, "priority", "normal"),
        else: :ok

    a
    |> Map.delete("annotation")
    |> Map.put("result", result_text(r1, r2))
  rescue
    e -> a |> Map.delete("annotation") |> Map.put("result", "error: #{Exception.message(e)}")
  catch
    :exit, reason ->
      a |> Map.delete("annotation") |> Map.put("result", "error: exit #{inspect(reason)}")
  end

  defp result_text(:ok, :ok), do: "ok"
  defp result_text(r1, r2), do: "#{inspect(r1)}/#{inspect(r2)}"

  defp tag_own_principle(job_id, grade, by, tag?, opts) do
    principles =
      Keyword.get_lazy(opts, :principles, fn -> safely(&TrajectoryExtractor.list_all/0, []) end)

    tag = Keyword.get(opts, :tag_fn, &Crane.Reflexion.LessonTags.tag/3)

    principles
    |> Enum.filter(&(is_map(&1) and &1["source_job"] == job_id and &1["outcome"] == "success"))
    |> Enum.take(1)
    |> Enum.map(fn p ->
      attrs = %{
        reason:
          "its source cycle #{job_id} was graded #{String.upcase(grade)} by a supervised review: the verdicts that cycle reported were not backed by what it read",
        evidence: [job_id],
        by: by || "review_writeback",
        auto: true
      }

      result =
        if tag? do
          try do
            tag.(p["principle_id"], "under_litigation", attrs)
          rescue
            e -> {:error, Exception.message(e)}
          catch
            :exit, r -> {:error, inspect(r)}
          end
        else
          :would_tag
        end

      result =
        case result do
          {:ok, %{} = entry} -> {:ok, entry["tag"]}
          other -> other
        end

      %{"principle_id" => p["principle_id"], "result" => inspect(result)}
    end)
  end

  defp log(payload) do
    EventLog.append(@stream, @event, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safely(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
