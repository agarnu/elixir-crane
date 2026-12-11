# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReportPolicy do
  @moduledoc """
  Decides how a job's progress is reported while it runs. Each job class (interactive, task,
  scheduled_review) has a policy with timing values: when the first report is due, how often
  task reports repeat, when delivery is overdue, and when a stale-job alert fires. Values come
  from application config with built-in defaults. It also words the progress, abandoned, and
  late-answer notes, and decides whether milestones are sent, held, or capped. A final
  progress summary is built from milestone and evaluation observations in a job's turns.
  - classify/1 maps job options to a class, defaulting to interactive.
  - for_class/1 returns the timing policy for a class.
  - next_report_at/2 and report_due?/3 schedule repeating reports.
  - milestone_send_due?/4 returns :send, :hold, or :capped.
  - final_summary/1 renders milestones and scores as a summary block.
  """

  @type class :: :interactive | :task | :scheduled_review

  @type t :: %{
          class: class(),
          report_after_ms: pos_integer(),
          report_every_ms: pos_integer() | nil,
          deliver_within_ms: pos_integer(),
          stale_after_ms: pos_integer() | nil,
          milestone_every_ms: pos_integer(),
          milestone_cap: pos_integer()
        }

  @minute 60_000
  @hour 3_600_000

  @class_names [:interactive, :task, :scheduled_review]
  @repeating_classes [:task]
  @unsupervised_classes [:task, :scheduled_review]
  @default_first_report_ms 30 * @minute

  @default_task_report_every_ms 30 * @minute
  @default_interactive_deliver_within_ms 30 * @minute + 6 * @hour
  @default_task_deliver_within_ms 12 * @hour
  @default_scheduled_review_deliver_within_ms 30 * @minute + 6 * @hour
  @stale_check_floor_ms 1 * @hour
  @stale_check_ceiling_ms 2 * @hour
  @milestone_forwarding_classes [:interactive, :task]
  @default_milestone_step_threshold 8
  @default_milestone_min_interval_ms @minute
  @default_milestone_max_per_job 12
  @default_window_interval_hours 6

  @spec classes() :: [class()]
  def classes, do: @class_names

  @spec classify(keyword()) :: class()
  def classify(opts) when is_list(opts) do
    case Keyword.get(opts, :job_class) do
      class when class in @class_names -> class
      _ -> :interactive
    end
  end

  @spec for_class(class()) :: t()
  def for_class(class) when class in @class_names do
    %{
      class: class,
      report_after_ms: configured(:report_policy_first_report_ms, @default_first_report_ms),
      report_every_ms: report_every_ms(class),
      deliver_within_ms: deliver_within_ms(class),
      stale_after_ms: stale_after_ms(class),
      milestone_every_ms:
        configured(:milestone_min_interval_ms, @default_milestone_min_interval_ms),
      milestone_cap: configured(:milestone_max_per_job, @default_milestone_max_per_job)
    }
  end

  def for_class(_unknown), do: for_class(:interactive)

  defp report_every_ms(class) when class in @repeating_classes,
    do: configured(:report_policy_task_report_every_ms, @default_task_report_every_ms)

  defp report_every_ms(_), do: nil

  defp deliver_within_ms(:interactive),
    do:
      configured(
        :report_policy_interactive_deliver_within_ms,
        @default_interactive_deliver_within_ms
      )

  defp deliver_within_ms(:task),
    do: configured(:report_policy_task_deliver_within_ms, @default_task_deliver_within_ms)

  defp deliver_within_ms(:scheduled_review),
    do:
      configured(
        :report_policy_scheduled_review_deliver_within_ms,
        @default_scheduled_review_deliver_within_ms
      )

  defp configured(key, default) do
    case Application.get_env(:crane, key) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> default
    end
  end

  @spec resolve(keyword()) :: t()
  def resolve(opts) when is_list(opts), do: opts |> classify() |> for_class()

  @spec next_report_at(t(), non_neg_integer()) :: pos_integer() | :never
  def next_report_at(%{report_after_ms: first}, 0), do: first
  def next_report_at(%{report_every_ms: nil}, _sent), do: :never

  def next_report_at(%{report_after_ms: first, report_every_ms: every}, sent)
      when is_integer(sent) and sent > 0,
      do: first + every * sent

  @spec report_due?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def report_due?(policy, elapsed_ms, reports_sent) do
    case next_report_at(policy, reports_sent) do
      :never -> false
      due -> elapsed_ms >= due
    end
  end

  @spec delivery_expired?(t(), non_neg_integer()) :: boolean()
  def delivery_expired?(%{deliver_within_ms: bound}, elapsed_ms),
    do: elapsed_ms >= bound

  @spec stale_after_ms(class()) :: pos_integer() | nil
  def stale_after_ms(class) when class in @unsupervised_classes do
    case Application.get_env(:crane, :report_policy_stale_check_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> derive_stale_check_ms(@default_window_interval_hours * @hour)
    end
  end

  def stale_after_ms(_supervised_or_unknown), do: nil

  @spec derive_stale_check_ms(pos_integer()) :: pos_integer()
  def derive_stale_check_ms(window_ms) when is_integer(window_ms) and window_ms > 0 do
    candidate =
      window_ms
      |> div(4)
      |> max(@stale_check_floor_ms)
      |> min(@stale_check_ceiling_ms)

    if candidate >= window_ms, do: div(window_ms, 2), else: candidate
  end

  @spec stale_due?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def stale_due?(policy, elapsed_ms, alerts_sent) when is_map(policy) do
    case Map.get(policy, :stale_after_ms) do
      ms when is_integer(ms) and ms > 0 -> alerts_sent == 0 and elapsed_ms >= ms
      _ -> false
    end
  end

  @spec report_note(t(), map()) :: String.t()
  def report_note(%{class: class}, progress) when is_map(progress) do
    elapsed = Map.get(progress, :elapsed_ms, 0)
    repeat? = Map.get(progress, :reports_sent, 0) > 0

    opener =
      if repeat? do
        "(still going — #{humanize_ms(elapsed)} in"
      else
        "(still working on this — it's taking longer than usual, #{humanize_ms(elapsed)} so far"
      end

    opener <> steps_clause(progress) <> ".) " <> closer(class)
  end

  defp steps_clause(%{used: used, max: max})
       when is_integer(used) and is_integer(max) and max > 0,
       do: ", step #{used} of #{max}"

  defp steps_clause(_), do: ""

  defp closer(:interactive), do: "I'll send the answer when it's ready."

  defp closer(:task),
    do: "I'll report again if it keeps running, and send the result when it lands."

  defp closer(:scheduled_review), do: "The review will be delivered when it completes."

  @spec abandon_note(t()) :: String.t()
  def abandon_note(%{deliver_within_ms: bound}) do
    "(no answer yet — the job is still running after #{humanize_ms(bound)}. " <>
      "I stopped waiting for it, but it was not killed; its result will land in the job log.)"
  end

  @spec late_prefix() :: String.t()
  def late_prefix, do: "(this took longer than expected — here's the answer)\n\n"

  @doc false
  @spec humanize_ms(non_neg_integer()) :: String.t()
  def humanize_ms(ms) when ms >= @hour do
    hours = ms / @hour
    rounded = Float.round(hours, 1)

    if rounded == Float.round(rounded, 0) do
      "#{trunc(rounded)}h"
    else
      "#{rounded}h"
    end
  end

  def humanize_ms(ms) when ms >= @minute, do: "#{div(ms, @minute)} min"
  def humanize_ms(ms), do: "#{div(ms, 1000)}s"

  @spec milestones_enabled?(t(), non_neg_integer()) :: boolean()
  def milestones_enabled?(%{class: class}, step_budget)
      when is_integer(step_budget) do
    class in @milestone_forwarding_classes and
      step_budget >= milestone_step_threshold()
  end

  def milestones_enabled?(_, _), do: false

  defp milestone_step_threshold do
    configured(:milestone_step_threshold, @default_milestone_step_threshold)
  end

  @spec milestones_mode() :: :observe | :live
  def milestones_mode do
    case Application.get_env(:crane, :progress_milestones_mode) do
      :live -> :live
      _ -> :observe
    end
  end

  @spec milestone_send_due?(t(), integer() | nil, integer(), non_neg_integer()) ::
          :send | :hold | :capped
  def milestone_send_due?(%{milestone_cap: cap}, _last_sent_at, _now, forwarded)
      when forwarded >= cap,
      do: :capped

  def milestone_send_due?(%{milestone_every_ms: interval}, nil, _now, _forwarded)
      when is_integer(interval),
      do: :send

  def milestone_send_due?(%{milestone_every_ms: interval}, last_sent_at, now, _forwarded)
      when is_integer(interval) and is_integer(last_sent_at) and is_integer(now) do
    if now - last_sent_at >= interval, do: :send, else: :hold
  end

  @spec milestone_note([map()], map()) :: String.t()
  def milestone_note(milestones, progress) when is_list(milestones) do
    milestones
    |> Enum.map(&format_one_milestone(&1, progress))
    |> Enum.join("\n")
  end

  defp format_one_milestone(m, progress) do
    stage_prefix =
      case Map.get(m, :stage) do
        s when is_binary(s) and s != "" -> "progress — #{s}: "
        _ -> "progress: "
      end

    artifact_suffix =
      case Map.get(m, :artifact) do
        a when is_binary(a) and a != "" -> " → #{a}"
        _ -> ""
      end

    stage_prefix <> Map.get(m, :note, "") <> artifact_suffix <> steps_clause(progress)
  end

  @spec final_summary([map()]) :: String.t() | nil
  def final_summary(turns) when is_list(turns) do
    milestones = extract_milestone_turns(turns)
    evaluations = extract_evaluate_turns(turns)

    if milestones == [] and evaluations == [] do
      nil
    else
      lines = []

      lines =
        if milestones != [] do
          milestone_lines =
            Enum.map(milestones, fn m ->
              stage = Map.get(m, :stage, "—")
              note = Map.get(m, :note, "")
              artifact = Map.get(m, :artifact)

              line = "#{String.pad_trailing(stage, 9)}✓ #{note}"
              if artifact, do: line <> " → #{artifact}", else: line
            end)

          lines ++ milestone_lines
        else
          lines
        end

      lines =
        if evaluations != [] do
          eval_lines =
            Enum.map(evaluations, fn e ->
              scores =
                e
                |> Enum.filter(fn {k, v} -> k not in [:tool_name, :step] and is_number(v) end)
                |> Enum.map(fn {k, v} -> "#{k} #{Float.round(v / 1, 2)}" end)
                |> Enum.join(", ")

              "critic    #{scores}"
            end)

          lines ++ eval_lines
        else
          lines
        end

      if lines == [] do
        nil
      else
        "\n─ progress summary ─\n" <> Enum.join(lines, "\n")
      end
    end
  end

  @doc false
  def extract_milestone_turns(turns) do
    turns
    |> Enum.filter(fn t ->
      t.role == "observation" and Map.get(t.meta, :tool_name) == "report_progress"
    end)
    |> Enum.map(fn t ->
      case t.content do
        %{ok: true, value: v} when is_map(v) ->
          %{
            note: v["note"] || Map.get(v, :note, ""),
            stage: v["stage"] || Map.get(v, :stage),
            artifact: v["artifact"] || Map.get(v, :artifact)
          }

        _ ->
          %{note: "(milestone)", stage: nil, artifact: nil}
      end
    end)
  end

  @doc false
  def extract_evaluate_turns(turns) do
    turns
    |> Enum.filter(fn t ->
      t.role == "observation" and Map.get(t.meta, :tool_name) == "evaluate"
    end)
    |> Enum.map(fn t ->
      case t.content do
        %{ok: true, value: v} when is_map(v) -> v
        _ -> %{}
      end
    end)
    |> Enum.reject(&(&1 == %{}))
  end
end
