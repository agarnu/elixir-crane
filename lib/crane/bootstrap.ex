# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Bootstrap do
  @moduledoc """
  Inspects the running system and turns what it finds into bootstrap work. It builds an
  inventory of actors, tools, channels, initiatives, plane modes, and LLM budget status, then
  checks that inventory for gaps such as an empty initiative store, a disabled MCP channel,
  planes not in active mode, or a disarmed budget. Kickstart records each detected gap,
  creates an initiative and a curiosity topic for it, and skips gaps that already have a
  bootstrap-marked initiative. It can also attach onboarding questions for the user about
  goals, channels, and spend policy.
  - inventory/0 returns the summary map used by the other functions.
  - detect_gaps/1 returns gap maps sorted by severity, highest first.
  - kickstart/1 creates initiatives for new gaps, up to a limit, and appends events to the
    event log.
  - onboarding_questions/1 lists the questions that apply to the current inventory.
  """

  alias Crane.{ExpertiseDirectoryServer, Initiatives}
  alias Crane.Improvement.CuriosityLoop
  require Logger

  @severity_priority %{high: 2, medium: 1, low: 0}

  @spec inventory() :: map()
  def inventory do
    souls =
      ExpertiseDirectoryServer.list_actors()
      |> Enum.map(fn %{id: id} -> ExpertiseDirectoryServer.get_soul(id) end)
      |> Enum.reject(&is_nil/1)

    initiatives = Initiatives.list()
    budget = safe_budget_status()

    %{
      actors: %{
        total: length(souls),
        by_type: count_by(souls, &Map.get(&1, :type, "unknown")),
        by_status: count_by(souls, &Map.get(&1, :status, "unknown")),
        specialists:
          souls
          |> Enum.filter(&(Map.get(&1, :type) == "specialist"))
          |> Enum.map(& &1.id)
          |> Enum.sort()
      },
      tools:
        souls
        |> Enum.filter(&(Map.get(&1, :type) == "tool" or Map.has_key?(&1, :module)))
        |> Enum.map(& &1.id)
        |> Enum.sort(),
      channels: %{
        channel_actors:
          souls
          |> Enum.filter(&(Map.get(&1, :type) == "channel"))
          |> Enum.map(& &1.id)
          |> Enum.sort(),
        mcp_server_enabled: Application.get_env(:crane, :mcp_server_enabled, false)
      },
      initiatives: %{
        total: length(initiatives),
        by_status: count_by(initiatives, & &1.status)
      },
      planes: Crane.Planes.mode_map(),
      llm_budget: budget
    }
  end

  @spec detect_gaps() :: [map()]
  def detect_gaps, do: detect_gaps(inventory())

  @spec detect_gaps(map()) :: [map()]
  def detect_gaps(inv) do
    plane_checks =
      inv.planes
      |> Enum.sort_by(fn {key, _mode} -> Atom.to_string(key) end)
      |> Enum.map(fn {key, _mode} ->
        plane_gap(inv, key, Crane.Planes.observe_gap_id(key))
      end)

    checks =
      [no_initiatives_gap(inv), mcp_gap(inv)] ++ plane_checks ++ [budget_gap(inv)]

    checks
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(&Map.fetch!(@severity_priority, &1.severity), :desc)
  end

  defp no_initiatives_gap(%{initiatives: %{total: 0}}) do
    %{
      id: "no_initiatives",
      severity: :high,
      evidence:
        "The initiative store is completely empty: the planes are dispatch-capable " <>
          "but there is no durable goal for the system to pursue.",
      proposed_goal: "Seed the initiative backlog with the system's first real goals",
      proposed_summary:
        "Review this bootstrap run's other drafted initiatives, promote the ones that " <>
          "matter, and add the goals only the user knows about."
    }
  end

  defp no_initiatives_gap(_), do: nil

  defp mcp_gap(%{channels: %{mcp_server_enabled: false}}) do
    %{
      id: "mcp_channel_stubbed",
      severity: :medium,
      evidence:
        "mcp_server_enabled is false: the MCP endpoint code exists but the channel is " <>
          "stubbed — external MCP clients cannot reach the system.",
      proposed_goal: "Decide whether to wire the MCP channel live, and do it if so",
      proposed_summary:
        "Enabling is a config flip plus a security review of the mcp channel allowlist."
    }
  end

  defp mcp_gap(_), do: nil

  defp plane_gap(inv, key, gap_id) do
    if inv.planes[key] != :active do
      %{
        id: gap_id,
        severity: :medium,
        evidence:
          "#{key} is #{inspect(inv.planes[key])} — the plane logs instead of dispatching.",
        proposed_goal: "Review readiness and flip #{key} to :active",
        proposed_summary: "Mode flip is deliberate; check the plane's observe-mode logs first."
      }
    end
  end

  defp budget_gap(%{llm_budget: %{enabled: false}}) do
    %{
      id: "llm_budget_disarmed",
      severity: :medium,
      evidence:
        "Crane.LlmBudget is disarmed: plane modes may be :active but no autonomous LLM " <>
          "call can actually run until the budget breaker is armed.",
      proposed_goal: "Define and wire the operating-window/budget arming policy",
      proposed_summary:
        "Autonomous dispatch is spend — arming policy is a deliberate operator decision."
    }
  end

  defp budget_gap(_), do: nil

  @spec kickstart(keyword()) :: map()
  def kickstart(opts \\ []) do
    created_by = Keyword.get(opts, :created_by, "bootstrap")
    limit = Keyword.get(opts, :limit, 5)
    mode = Keyword.get(opts, :mode, :current)

    inv = inventory()
    gaps = detect_gaps(inv)
    existing_markers = existing_bootstrap_markers()

    {actionable, skipped} =
      Enum.split_with(gaps, fn gap -> not MapSet.member?(existing_markers, gap.id) end)

    results =
      actionable
      |> Enum.take(limit)
      |> Enum.map(fn gap -> kickstart_gap(gap, created_by) end)

    created = for {:ok, id, _topic} <- results, do: id
    topics = for {:ok, _id, {:ok, topic_id}} <- results, do: topic_id
    failed = for {:error, gap_id, reason} <- results, do: %{gap: gap_id, reason: reason}

    questions =
      if mode == :generic do
        attach_onboarding_questions(inv, created_by)
      else
        0
      end

    summary = %{
      mode: mode,
      gaps_detected: length(gaps),
      initiatives_created: created,
      topics_added: topics,
      skipped_existing: Enum.map(skipped, & &1.id),
      failed: failed,
      onboarding_questions_attached: questions
    }

    Crane.EventLog.append("bootstrap", "kickstart_completed", %{
      "created_by" => created_by,
      "mode" => to_string(mode),
      "gaps_detected" => length(gaps),
      "initiatives_created" => created,
      "skipped_existing" => summary.skipped_existing
    })

    Logger.info(
      "[bootstrap] kickstart by #{created_by}: #{length(gaps)} gap(s), " <>
        "#{length(created)} initiative(s) created, #{length(summary.skipped_existing)} skipped"
    )

    summary
  end

  defp kickstart_gap(gap, created_by) do
    Crane.EventLog.append("bootstrap", "gap_detected", %{
      "gap_id" => gap.id,
      "severity" => to_string(gap.severity),
      "evidence" => gap.evidence,
      "detected_by" => created_by
    })

    tool_result =
      Crane.Tools.CreateInitiative.execute(%{
        "goal" => "[bootstrap:#{gap.id}] #{gap.proposed_goal}",
        "rationale" => gap.evidence,
        "summary" => gap.proposed_summary,
        "created_by" => created_by
      })

    case tool_result do
      {:ok, %{initiative_id: initiative_id}} ->
        topic =
          CuriosityLoop.add_topic(%{
            title: "[bootstrap] #{gap.proposed_goal}",
            source: "bootstrap",
            priority: Map.fetch!(@severity_priority, gap.severity)
          })

        topic_result =
          case topic do
            {:ok, topic_id} -> {:ok, topic_id}
            {:duplicate, topic_id} -> {:duplicate, topic_id}
            other -> other
          end

        {:ok, initiative_id, topic_result}

      {:error, _class, reason} ->
        {:error, gap.id, reason}
    end
  end

  defp existing_bootstrap_markers do
    Initiatives.list()
    |> Enum.flat_map(fn initiative ->
      case Regex.run(~r/^\[bootstrap:([a-z0-9_]+)\]/, initiative.goal) do
        [_, gap_id] -> [gap_id]
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  @spec onboarding_questions(map()) :: [map()]
  def onboarding_questions(inv) do
    base = [
      %{
        text:
          "Who is the primary user of this system, and what should it know about your " <>
            "goals and working patterns to be useful?",
        default_action: "Operate with generic defaults until told otherwise."
      }
    ]

    channel_q =
      if inv.channels.channel_actors == [] do
        [
          %{
            text:
              "No external channel is wired (this build has no channel actors). Which " <>
                "channels should the system reach you on, and with what credentials?",
            default_action: "Remain reachable only via direct/internal job submission."
          }
        ]
      else
        []
      end

    goals_q =
      if inv.initiatives.total == 0 do
        [
          %{
            text:
              "What are the first 2-3 durable goals this system should pursue? These " <>
                "become its initial initiatives.",
            default_action: "Pursue only self-detected gaps until goals are provided."
          }
        ]
      else
        []
      end

    budget_q =
      if match?(%{enabled: false}, inv.llm_budget) do
        [
          %{
            text:
              "What LLM spend policy should autonomous work use (budget size, operating " <>
                "window, arming rules)?",
            default_action: "Keep the budget disarmed; autonomous LLM work stays paused."
          }
        ]
      else
        []
      end

    base ++ goals_q ++ channel_q ++ budget_q
  end

  @onboarding_marker "[bootstrap:onboarding]"

  defp attach_onboarding_questions(inv, created_by) do
    initiative_id =
      case Enum.find(Initiatives.list(), &String.starts_with?(&1.goal, @onboarding_marker)) do
        %{id: id} ->
          id

        nil ->
          {:ok, %{initiative_id: id}} =
            Crane.Tools.CreateInitiative.execute(%{
              "goal" =>
                "#{@onboarding_marker} Onboard the user: gather the knowledge only they have",
              "rationale" =>
                "Generic-build bootstrap: the system can inventory itself but cannot know " <>
                  "its user's goals, channels, or spend policy without asking.",
              "summary" => "Answers land as resolved open questions on this initiative.",
              "created_by" => created_by
            })

          id
      end

    existing_texts =
      case Initiatives.get(initiative_id) do
        nil -> MapSet.new()
        initiative -> MapSet.new(initiative.open_questions, & &1["text"])
      end

    inv
    |> onboarding_questions()
    |> Enum.reject(&MapSet.member?(existing_texts, &1.text))
    |> Enum.map(fn q ->
      {:ok, _qid} =
        Initiatives.add_open_question(initiative_id, %{
          text: q.text,
          priority: :non_blocking,
          raised_by: created_by,
          default_action: q.default_action
        })
    end)
    |> length()
  end

  defp count_by(items, fun) do
    Enum.reduce(items, %{}, fn item, acc ->
      Map.update(acc, fun.(item), 1, &(&1 + 1))
    end)
  end

  defp safe_budget_status do
    case Process.whereis(Crane.LlmBudget) do
      nil -> %{enabled: :unknown}
      _pid -> Map.take(Crane.LlmBudget.status(), [:enabled, :calls_remaining])
    end
  end
end
