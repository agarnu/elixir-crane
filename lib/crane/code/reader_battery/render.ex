# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.ReaderBattery.Render do
  @moduledoc """
  Builds the governance goal that asks the reader actor to review one code-change case in a
  battery run. From a case map, it derives a stable proposal id and a hash of the changed
  files, optionally attaches build evidence with a rebuild record, and runs a proposal preview
  whose baseline and gate checks come from the case's before-state and base reference. It then
  opens a mandate pipeline over a fixed roster and returns the wake goal, the change view, and
  a context flag computed from the diff.
  - goal/2 returns {:ok, map} with :goal, :proposal, :change, and :context? keys, or an error
    tuple.
  - reader/0 returns the reader actor identifier.
  - Case keys id, title, rationale, files, and before are required; build, need, and base_ref
    are optional.
  - base_ref defaults to `battery-base` when not supplied.
  - The electorate is a fixed roster that requires a supermajority quorum of five.
  """

  alias Crane.Code.ChangeDigest
  alias Crane.Governance.{CodeProposal, Pipeline, Wake}
  alias Crane.Mandate.Strength

  @action "code_change:ratify"
  @proposer "code-author"
  @reader "analyst"
  @roster ~w(analyst code-runner writer board-closer doubt security-reviewer vision-evaluator)
  @at "1970-01-01T00:00:00.000000Z"

  @type kase :: %{
          required(:id) => String.t(),
          required(:title) => String.t(),
          required(:rationale) => String.t(),
          required(:files) => [map()],
          required(:before) => %{String.t() => String.t()},
          optional(:build) => map() | nil,
          optional(:need) => String.t() | nil,
          optional(:base_ref) => String.t()
        }

  def reader, do: @reader

  @spec goal(kase(), keyword()) :: {:ok, map()} | {:error, term()}
  def goal(%{id: id, files: files, before: before} = c, _opts \\ []) do
    base_ref = Map.get(c, :base_ref, "battery-base")
    tag = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    pid = "cp-" <> tag

    build = Map.get(c, :build)

    sha =
      case CodeProposal.validate_files(files) do
        {:ok, checked} -> CodeProposal.files_sha256(checked)
        _ -> CodeProposal.files_sha256(files)
      end

    build =
      if is_map(build),
        do: Map.merge(build, %{"id" => "cb-" <> tag, "files_sha256" => sha, "base" => base_ref}),
        else: nil

    rebuild =
      if build,
        do:
          build
          |> Map.put("id", "cb-" <> tag <> "-r")
          |> CodeProposal.build_evidence(build["files_sha256"])
          |> Map.merge(%{"by" => "system:code-rebuild", "at" => @at}),
        else: nil

    gate_opts = [
      baseline: fn path -> if is_binary(before[path]), do: {:ok, before[path]}, else: :absent end,
      open_proposals: fn -> [] end,
      resolve: fn need -> {:found, "board item #{need}, open"} end,
      running_base: fn -> base_ref end
    ]

    attrs =
      %{"title" => c.title, "rationale" => c.rationale, "files" => files}
      |> then(fn a -> if is_binary(c[:need]), do: Map.put(a, "need", c.need), else: a end)

    opts =
      [
        id: pid,
        created_at: @at,
        digest_base: fn path ->
          if is_binary(before[path]), do: {:ok, before[path], base_ref}, else: :error
        end,
        gate_opts: gate_opts,
        channel: "engineer",
        rebuild_record: rebuild
      ]
      |> then(fn o -> if build, do: Keyword.put(o, :build, build), else: o end)

    with {:ok, p} <- CodeProposal.preview(@proposer, attrs, opts) do
      change = CodeProposal.change_view(p)
      instance = %{"proposal" => pid}
      strength = Strength.for_action(@action, instance)

      subject = %{
        "action" => @action,
        "instance" => Jason.encode!(instance),
        "mandate_instance" => Jason.encode!(instance),
        "holder" => @proposer,
        "cycle_type" => "window",
        "cycle_ref" => nil,
        "ttl_seconds" => 86_400,
        "rationale" => p["rationale"],
        "electorate" => "roster",
        "plane" => nil,
        "strength" => to_string(strength),
        "strength_rule" =>
          Strength.describe_in_force(strength, "roster", %{
            arbiter: nil,
            eligible: length(@roster)
          }),
        "tier_rule" => Strength.describe(strength),
        "reach" => @action |> Strength.reach_for(instance) |> Enum.map(&to_string/1),
        "change" => change
      }

      descriptor = %{
        "plane" => nil,
        "roster" => @roster,
        "resolver" => "escalated",
        "electorate" => "roster",
        "roster_source" => "escalated",
        "escalation" => %{
          "drawn" => [%{"level" => "global", "actors" => @roster}],
          "status" => "widened",
          "recruited" => @roster,
          "base_roster" => []
        }
      }

      {:ok, pipe, _events} =
        Pipeline.propose(:mandate, subject, @proposer,
          id: "pipe-mandate-" <> binary_part(tag, 0, 8),
          threshold: {:quorum, %{rule: :supermajority, required: 5}},
          scope: %{descriptor: descriptor, member?: &(&1 in @roster)}
        )

      pipe = %{pipe | proposed_at: @at}

      {:ok,
       %{
         goal: Wake.wake_goal(pipe, @reader),
         proposal: p,
         change: change,
         context?: ChangeDigest.with_context?(change["diff"])
       }}
    end
  end
end
