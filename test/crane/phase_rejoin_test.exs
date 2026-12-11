# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseRejoinTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{PhaseRejoin, PhaseState}

  setup do
    ps = start_supervised!(PhaseState)

    rj =
      start_supervised!(
        {PhaseRejoin, name: :"rejoin_test_#{System.unique_integer([:positive])}", phase_state: ps}
      )

    %{ps: ps, rj: rj}
  end

  defp scope, do: "rejoin-#{System.unique_integer([:positive])}"

  defp fork_meta(scope, overrides \\ %{}) do
    Map.merge(
      %{
        scope: scope,
        reason: :merge_window_missed,
        record_id: "rec-#{System.unique_integer([:positive])}",
        actor: "actor-m",
        dissent_id: nil,
        from_epoch: 0
      },
      overrides
    )
  end

  defp complete(rj, meta, result \\ "fork result") do
    :ok = PhaseRejoin.note_completion(rj, "fork-job-1", %{phase_fork_meta: meta}, result)
  end

  describe "note_completion/4" do
    test "non-fork jobs are ignored", %{rj: rj} do
      s = scope()
      :ok = PhaseRejoin.note_completion(rj, "plain-job", %{some: :payload}, "done")
      assert [] = PhaseRejoin.list_offers(rj, s, :all)
    end

    test "B-fork completion registers an active merge offer", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta)

      assert [offer] = PhaseRejoin.list_offers(rj, s, :active)
      assert offer.reason == :merge_window_missed
      assert offer.record_id == meta.record_id
      assert offer.actor == "actor-m"
      assert offer.fork_job_id == "fork-job-1"
      assert offer.result_ref == "fork result"
      assert offer.origin_epoch == 0
    end

    test "A-fork completion carries the dissent_id", %{ps: ps, rj: rj} do
      s = scope()
      {:ok, d} = PhaseState.record_dissent(ps, s, %{actor: "dis", position: "wait"})

      complete(rj, fork_meta(s, %{reason: :dissent_refused, dissent_id: d.dissent_id}))

      assert [offer] = PhaseRejoin.list_offers(rj, s, :active)
      assert offer.reason == :dissent_refused
      assert offer.dissent_id == d.dissent_id
    end

    test "string-keyed meta (payload round-tripped) still registers", %{rj: rj} do
      s = scope()

      meta = %{
        "scope" => s,
        "reason" => "merge_window_missed",
        "record_id" => "rec-str",
        "actor" => "actor-s",
        "from_epoch" => 0
      }

      :ok = PhaseRejoin.note_completion(rj, "fj", %{"phase_fork_meta" => meta}, "ok")

      assert [%{record_id: "rec-str", reason: :merge_window_missed}] =
               PhaseRejoin.list_offers(rj, s, :active)
    end

    test "duplicate completion does not duplicate the offer", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta)
      complete(rj, meta)
      assert [_only_one] = PhaseRejoin.list_offers(rj, s, :all)
    end
  end

  describe "note_advance/3 decay" do
    test "offers decay at 2 epoch advances, not before", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta)
      :ok = PhaseRejoin.note_advance(rj, s, 1)
      assert [_] = PhaseRejoin.list_offers(rj, s, :active)
      :ok = PhaseRejoin.note_advance(rj, s, 2)
      assert [] = PhaseRejoin.list_offers(rj, s, :active)
      assert [%{record_id: rid, status: :decayed}] = PhaseRejoin.list_offers(rj, s, :decayed)
      assert rid == meta.record_id
    end

    test "decay is scoped — other scopes untouched", %{rj: rj} do
      s1 = scope()
      s2 = scope()
      complete(rj, fork_meta(s1))
      complete(rj, fork_meta(s2))

      :ok = PhaseRejoin.note_advance(rj, s1, 5)
      assert [] = PhaseRejoin.list_offers(rj, s1, :active)
      assert [_] = PhaseRejoin.list_offers(rj, s2, :active)
    end
  end

  describe "note_rollover/3 (R7)" do
    test "rollover-born B offers skip the advance clock, decay at the NEXT rollover", %{rj: rj} do
      s = scope()
      meta = fork_meta(s, %{from_epoch: 0})
      :ok = PhaseRejoin.note_fork(rj, Map.merge(meta, %{job_id: "fj-b", payload: %{goal: "g"}}))
      :ok = PhaseRejoin.note_rollover(rj, s, 2)
      complete(rj, meta)

      assert [%{rollover_epoch: 2}] = PhaseRejoin.list_offers(rj, s, :active)
      :ok = PhaseRejoin.note_advance(rj, s, 10)
      assert [%{status: :active}] = PhaseRejoin.list_offers(rj, s, :active)
      :ok = PhaseRejoin.note_rollover(rj, s, 2)
      assert [_] = PhaseRejoin.list_offers(rj, s, :active)
      :ok = PhaseRejoin.note_rollover(rj, s, 7)
      assert [] = PhaseRejoin.list_offers(rj, s, :active)
      assert [%{status: :decayed}] = PhaseRejoin.list_offers(rj, s, :decayed)
    end

    test "forks cut before the rollover boundary stay on the advance clock", %{rj: rj} do
      s = scope()
      meta = fork_meta(s, %{from_epoch: 0})
      :ok = PhaseRejoin.note_fork(rj, Map.merge(meta, %{job_id: "fj-old", payload: %{goal: "g"}}))
      :ok = PhaseRejoin.note_rollover(rj, s, 5)
      complete(rj, meta)

      assert [%{rollover_epoch: nil}] = PhaseRejoin.list_offers(rj, s, :active)

      :ok = PhaseRejoin.note_advance(rj, s, 6)
      assert [] = PhaseRejoin.list_offers(rj, s, :active)
      assert [%{status: :decayed}] = PhaseRejoin.list_offers(rj, s, :decayed)
    end

    test "A offers (:dissent_refused) keep the 2-advance horizon regardless of rollovers", %{
      ps: ps,
      rj: rj
    } do
      s = scope()
      {:ok, d} = PhaseState.record_dissent(ps, s, %{actor: "dis", position: "hold on"})
      meta = fork_meta(s, %{reason: :dissent_refused, dissent_id: d.dissent_id, from_epoch: 0})
      :ok = PhaseRejoin.note_fork(rj, Map.merge(meta, %{job_id: "fj-a", payload: %{goal: "g"}}))
      :ok = PhaseRejoin.note_rollover(rj, s, 2)
      complete(rj, meta)

      :ok = PhaseRejoin.note_advance(rj, s, 2)
      assert [] = PhaseRejoin.list_offers(rj, s, :active)
      assert [%{status: :decayed}] = PhaseRejoin.list_offers(rj, s, :decayed)
    end
  end

  describe "accept_offer/5 and decline_offer/4" do
    test "unknown offer", %{rj: rj} do
      assert {:error, :offer_not_found} =
               PhaseRejoin.accept_offer(rj, scope(), "rec-none", "me", [])
    end

    test "A-offer accept supersedes the dissent (no longer :open)", %{ps: ps, rj: rj} do
      s = scope()
      {:ok, d} = PhaseState.record_dissent(ps, s, %{actor: "dis", position: "not done"})
      meta = fork_meta(s, %{reason: :dissent_refused, dissent_id: d.dissent_id})
      complete(rj, meta)

      assert {:ok, :accepted} = PhaseRejoin.accept_offer(rj, s, meta.record_id, "acceptor", [])
      assert PhaseState.list_dissents(ps, s, :open) == []

      assert {:error, {:offer_not_active, :accepted}} =
               PhaseRejoin.accept_offer(rj, s, meta.record_id, "acceptor", [])
    end

    test "A-offer decline is final for the lineage", %{ps: ps, rj: rj} do
      s = scope()
      {:ok, d} = PhaseState.record_dissent(ps, s, %{actor: "dis", position: "still no"})
      meta = fork_meta(s, %{reason: :dissent_refused, dissent_id: d.dissent_id})
      complete(rj, meta)

      assert {:ok, :declined} = PhaseRejoin.decline_offer(rj, s, meta.record_id, "decliner")

      assert {:error, {:offer_not_active, :declined}} =
               PhaseRejoin.accept_offer(rj, s, meta.record_id, "late", [])
    end

    test "B-offer plain accept", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta)

      assert {:ok, :accepted} = PhaseRejoin.accept_offer(rj, s, meta.record_id, "acceptor", [])
      assert [%{status: :accepted}] = PhaseRejoin.list_offers(rj, s, :accepted)
    end

    test "B-offer accept with skill_target routes through the forge seam", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta, "artifact body")
      test_pid = self()

      forge = fn actor_id, branch, by, ref, content ->
        send(test_pid, {:forged, actor_id, branch, by, ref, content})
        {:ok, "/priv/actors/actor-x/branch-1.md"}
      end

      assert {:ok, :accepted} =
               PhaseRejoin.accept_offer(rj, s, meta.record_id, "acceptor",
                 skill_target: {"actor-x", "branch-1"},
                 skill_forge_fn: forge
               )

      assert_receive {:forged, "actor-x", "branch-1", "acceptor", ref, "artifact body"}
      assert ref =~ meta.record_id
    end

    test "forge failure keeps the offer active", %{rj: rj} do
      s = scope()
      meta = fork_meta(s)
      complete(rj, meta)

      forge = fn _, _, _, _, _ -> {:error, :disk_full} end

      assert {:error, {:skill_versioning_failed, :disk_full}} =
               PhaseRejoin.accept_offer(rj, s, meta.record_id, "acceptor",
                 skill_target: {"a", "b"},
                 skill_forge_fn: forge
               )

      assert [%{status: :active}] = PhaseRejoin.list_offers(rj, s, :active)
    end
  end

  describe "handoff/3" do
    test "at-most-once re-enqueue from the stored payload; A-fork re-attends dissent",
         %{ps: ps, rj: rj} do
      s = scope()
      {:ok, d} = PhaseState.record_dissent(ps, s, %{actor: "dis", position: "unfinished"})

      meta =
        fork_meta(s, %{reason: :dissent_refused, dissent_id: d.dissent_id})
        |> Map.merge(%{job_id: "dead-job", payload: %{goal: "resume the fork", max_steps: 3}})

      :ok = PhaseRejoin.note_fork(rj, meta)

      test_pid = self()

      enqueue = fn payload ->
        send(test_pid, {:enqueued, payload})
        {:ok, "job-new"}
      end

      assert {:ok, "job-new"} = PhaseRejoin.handoff(rj, meta.record_id, enqueue_fn: enqueue)
      assert_receive {:enqueued, %{goal: "resume the fork"}}
      assert PhaseState.list_dissents(ps, s, :open) == []

      assert {:error, :already_handed_off} =
               PhaseRejoin.handoff(rj, meta.record_id, enqueue_fn: enqueue)
    end

    test "unknown and completed forks are refused", %{rj: rj} do
      assert {:error, :unknown_fork} = PhaseRejoin.handoff(rj, "rec-ghost", [])

      s = scope()
      meta = fork_meta(s) |> Map.merge(%{job_id: "fj", payload: %{goal: "g"}})
      :ok = PhaseRejoin.note_fork(rj, meta)
      complete(rj, meta)

      assert {:error, :already_completed} = PhaseRejoin.handoff(rj, meta.record_id, [])
    end

    test "enqueue failure leaves the fork hand-off-able", %{rj: rj} do
      s = scope()
      meta = fork_meta(s) |> Map.merge(%{job_id: "fj", payload: %{goal: "g"}})
      :ok = PhaseRejoin.note_fork(rj, meta)

      assert {:error, {:enqueue_failed, {:error, :queue_closed}}} =
               PhaseRejoin.handoff(rj, meta.record_id,
                 enqueue_fn: fn _ -> {:error, :queue_closed} end
               )

      assert {:ok, "j2"} =
               PhaseRejoin.handoff(rj, meta.record_id, enqueue_fn: fn _ -> {:ok, "j2"} end)
    end
  end
end
