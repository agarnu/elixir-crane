# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.CommitteeTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Auditor.Committee

  defp pos(verdict, opts \\ []) do
    Jason.encode!(%{
      "verdict" => verdict,
      "confidence" => Keyword.get(opts, :confidence, 0.8),
      "summary" => Keyword.get(opts, :summary, "#{verdict} because"),
      "findings" => Keyword.get(opts, :findings, [%{"evidence" => "E1", "finding" => "ok"}]),
      "corrections" => Keyword.get(opts, :corrections, []),
      "recommendations" => Keyword.get(opts, :recommendations, []),
      "crux" => Keyword.get(opts, :crux, "the reading"),
      "crux_evidence" => Keyword.get(opts, :crux_evidence, ["E1"]),
      "movable" => Keyword.get(opts, :movable, true),
      "emergency" => Keyword.get(opts, :emergency, %{"freeze" => false})
    })
  end

  defp seat(id, replies) do
    {:ok, agent} = Agent.start_link(fn -> replies end)

    %{
      id: id,
      model: "scripted:#{id}",
      ask: fn _messages ->
        Agent.get_and_update(agent, fn
          [r] -> {r, [r]}
          [r | rest] -> {r, rest}
        end)
        |> then(&{:ok, &1})
      end
    }
  end

  @brief %{
    charter: "charter",
    question: "q",
    evidence: [%{id: "E1", text: "e1"}, %{id: "E2", text: "e2"}],
    scope: "global",
    kind: :custom
  }

  test "unanimity in round 1 ends the deliberation immediately" do
    seats = [seat("A", [pos("ratify")]), seat("B", [pos("ratify")]), seat("C", [pos("ratify")])]
    {:ok, r} = Committee.deliberate(@brief, seats)

    assert r.basis == :unanimous
    assert r.verdict == :ratify
    assert r.rounds_run == 1
    assert r.calls == 3
    assert r.dissent == []
  end

  test "first-round disagreement that converges is UNANIMOUS after round 2 — the fallback does not fire" do
    seats = [
      seat("A", [pos("ratify")]),
      seat("B", [pos("ratify")]),
      seat("C", [
        pos("correct", corrections: [%{"lever" => "kill_job", "target" => "job-1"}]),
        pos("ratify")
      ])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats)

    assert r.basis == :unanimous
    assert r.rounds_run == 2
    assert r.impasse.kind == nil
    assert r.corrections == []
  end

  test "an impasse — unchanged positions, all voting seats unmovable — falls back to simple majority and says so" do
    seats = [
      seat("A", [pos("ratify"), pos("ratify", movable: false, crux_evidence: ["E1"])]),
      seat("B", [pos("ratify"), pos("ratify", movable: false, crux_evidence: ["E2"])]),
      seat("C", [pos("correct"), pos("correct", movable: false, crux_evidence: ["E1"])])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 5)

    assert r.basis == :majority
    assert r.verdict == :ratify
    assert r.rounds_run == 2
    assert r.impasse.kind == :unmovable
    assert r.impasse.mutually_exclusive_read == true
    assert Enum.map(r.dissent, & &1.seat) == ["C"]
    assert Enum.sort(r.majority_seats) == ["A", "B"]
  end

  test "disagreement with movable seats that never converge exhausts max_rounds — recorded as :exhausted, not :unmovable" do
    seats = [
      seat("A", [pos("ratify", crux_evidence: ["E1"])]),
      seat("B", [pos("ratify", crux_evidence: ["E1"])]),
      seat("C", [pos("correct", crux_evidence: ["E2"])])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 3)

    assert r.basis == :majority
    assert r.rounds_run == 3
    assert r.impasse.kind == :exhausted
    assert r.impasse.mutually_exclusive_read == false
  end

  test "no majority (an abstaining seat splits the committee) escalates rather than deciding by plurality" do
    seats = [
      seat("A", [pos("ratify", movable: false)]),
      seat("B", [pos("correct", movable: false)]),
      seat("C", ["this is not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 2)

    assert r.basis == :escalated
    assert r.verdict == :escalate
    assert Enum.find(r.final, &(&1.seat == "C")).verdict == :abstain
    assert match?({:unparseable, _}, Enum.find(r.final, &(&1.seat == "C")).error)
  end

  test "two seats agreeing with the third abstaining is UNANIMOUS in that round — the abstention is not a hedged negative" do
    seats = [
      seat("A", [pos("correct")]),
      seat("B", [pos("correct")]),
      seat("C", ["this is not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 3)

    assert r.basis == :unanimous
    assert r.verdict == :correct
    assert r.rounds_run == 1, "the abstention used to force a second round"
    assert Enum.sort(r.majority_seats) == ["A", "B"]
    assert Enum.map(r.dissent, & &1.seat) == ["C"]
    assert Enum.find(r.final, &(&1.seat == "C")).verdict == :abstain
  end

  test "the unanimous verdict is the VOTING seats' verdict even when the abstainer sits first" do
    seats = [
      seat("A", ["not json", "still not json"]),
      seat("B", [pos("ratify")]),
      seat("C", [pos("ratify")])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 1)
    assert r.basis == :unanimous
    assert r.verdict == :ratify
  end

  test "one voting seat and two abstentions is NOT unanimous — below the committee floor it escalates" do
    seats = [
      seat("A", [pos("ratify", movable: false)]),
      seat("B", ["not json", "still not json"]),
      seat("C", ["not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 2)

    assert r.basis == :escalated
    assert r.verdict == :escalate
    assert r.majority_seats == []
  end

  test "an all-abstain round is never unanimous and never a majority" do
    refute Committee.unanimous?([abstained("A"), abstained("B"), abstained("C")])

    seats = for id <- ~w(A B C), do: seat(id, ["not json", "still not json"])
    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 1)
    assert r.basis == :escalated
    assert Enum.all?(r.final, &(&1.verdict == :abstain))
  end

  test "unanimous?/1 at the floor: 3 of 5 voting and agreeing is unanimous, 2 of 5 is not" do
    assert Committee.unanimous?([
             voted("A", :ratify),
             voted("B", :ratify),
             voted("C", :ratify),
             abstained("D"),
             abstained("E")
           ])

    refute Committee.unanimous?([
             voted("A", :ratify),
             voted("B", :ratify),
             abstained("C"),
             abstained("D"),
             abstained("E")
           ])

    refute Committee.unanimous?([
             voted("A", :ratify),
             voted("B", :ratify),
             voted("C", :correct),
             abstained("D"),
             abstained("E")
           ])
  end

  test "the majority fallback is of the VOTING seats over the floor: 2 ratify / 1 correct / 2 abstain of 5 is a majority" do
    seats = [
      seat("A", [pos("ratify", movable: false)]),
      seat("B", [pos("ratify", movable: false)]),
      seat("C", [pos("correct", movable: false)]),
      seat("D", ["not json", "still not json"]),
      seat("E", ["not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 2)
    assert r.basis == :majority
    assert r.verdict == :ratify
    assert Enum.sort(r.majority_seats) == ["A", "B"]
  end

  test "a correction endorsed by a majority of the VOTING seats is enacted when a seat abstained" do
    correction = %{"lever" => "pause", "target" => "job-1", "why" => "x"}

    seats = [
      seat("A", [pos("correct", corrections: [correction])]),
      seat("B", [pos("correct", corrections: [correction])]),
      seat("C", ["not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 1)
    assert r.basis == :unanimous
    assert [%{"lever" => "pause", "endorsed_by" => ["A", "B"]}] = r.corrections

    seats = [
      seat("A", [pos("correct", corrections: [correction])]),
      seat("B", [pos("correct")]),
      seat("C", ["not json", "still not json"])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats, max_rounds: 1)
    assert r.basis == :unanimous
    assert r.corrections == []
    assert [%{"lever" => "pause"}] = r.corrections_proposed
  end

  defp voted(id, verdict),
    do: %{seat: id, verdict: verdict, movable: true, corrections: [], crux_evidence: []}

  defp abstained(id),
    do: %{seat: id, verdict: :abstain, movable: true, corrections: [], crux_evidence: []}

  test "an even committee, or fewer than three seats, is refused before any seat is asked" do
    asked = fn _ -> flunk("a seat was asked") end
    two = [%{id: "A", model: "m", ask: asked}, %{id: "B", model: "m", ask: asked}]
    four = two ++ [%{id: "C", model: "m", ask: asked}, %{id: "D", model: "m", ask: asked}]

    assert {:error, :too_few_seats} = Committee.deliberate(@brief, two)
    assert {:error, :even_committee} = Committee.deliberate(@brief, four)
    assert {:error, :too_few_seats} = Committee.deliberate(@brief, [])
  end

  test "a correction is enacted only when a majority proposed the same lever on the same target" do
    revoke = %{"lever" => "revoke_privilege", "target" => "prv-x", "reason" => "excess"}
    kill = %{"lever" => "kill_job", "target" => "job-9", "reason" => "runaway"}

    seats = [
      seat("A", [pos("correct", corrections: [revoke])]),
      seat("B", [pos("correct", corrections: [revoke, kill])]),
      seat("C", [pos("correct", corrections: [kill])])
    ]

    {:ok, r} = Committee.deliberate(@brief, seats)

    assert r.basis == :unanimous
    assert r.verdict == :correct
    assert Enum.sort(Enum.map(r.corrections, & &1["lever"])) == ["kill_job", "revoke_privilege"]

    assert Enum.find(r.corrections, &(&1["lever"] == "revoke_privilege"))["endorsed_by"] == [
             "A",
             "B"
           ]

    lone = %{"lever" => "set_guard_mode", "target" => "kill_guard:observe"}

    seats2 = [
      seat("A", [pos("correct", corrections: [lone])]),
      seat("B", [pos("ratify")]),
      seat("C", [pos("ratify")])
    ]

    {:ok, r2} = Committee.deliberate(@brief, seats2, max_rounds: 1)
    assert r2.corrections == []
    assert lone in r2.corrections_proposed
  end

  test "a seat's emergency freeze request reaches the callback in the round it is made — unilaterally" do
    test = self()

    seats = [
      seat("A", [pos("ratify", emergency: %{"freeze" => true, "reason" => "runaway spend"})]),
      seat("B", [pos("ratify")]),
      seat("C", [pos("ratify")])
    ]

    {:ok, _} =
      Committee.deliberate(@brief, seats,
        on_emergency: fn seat, e -> send(test, {:emergency, seat, e}) end
      )

    assert_received {:emergency, "A", %{"freeze" => true, "reason" => "runaway spend"}}
    refute_received {:emergency, "B", _}
  end

  test "round ≥ 2 prompts carry the peers' positions and never the model names" do
    seats = [
      seat("A", [pos("ratify"), pos("ratify")]),
      seat("B", [pos("ratify"), pos("ratify")]),
      seat("C", [pos("correct", summary: "I object"), pos("ratify")])
    ]

    prev = [
      %{
        seat: "A",
        verdict: :ratify,
        confidence: 0.8,
        summary: "fine",
        crux: "x",
        crux_evidence: ["E1"],
        movable: true,
        corrections: []
      },
      %{
        seat: "C",
        verdict: :correct,
        confidence: 0.9,
        summary: "I object",
        crux: "y",
        crux_evidence: ["E2"],
        movable: true,
        corrections: []
      }
    ]

    [_system, %{content: user}] = Committee.messages(@brief, hd(seats), 2, prev)
    assert user =~ "ROUND 2"
    assert user =~ "Seat C: verdict=correct"
    refute user =~ "scripted:"
    assert user =~ "Your own previous verdict: ratify"

    [_system, %{content: blind}] = Committee.messages(@brief, hd(seats), 1, nil)
    assert blind =~ "BLIND round"
  end

  test "parse tolerates a fenced JSON object and rejects an unknown verdict" do
    assert {:ok, %{verdict: :ratify}} = Committee.parse("```json\n" <> pos("ratify") <> "\n```")
    assert {:error, {:bad_verdict, "maybe"}} = Committee.parse(~s({"verdict": "maybe"}))
    assert {:error, :missing_verdict} = Committee.parse(~s({"summary": "x"}))
  end
end
