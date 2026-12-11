# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GrantGuardTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Governance.GrantGuard

  defp start_guard(opts \\ []) do
    test = self()

    default_opts = [
      name: nil,
      emitter: fn stream, type, payload -> send(test, {:emitted, stream, type, payload}) end,
      audit_fn: fn started_by, audit_opts -> send(test, {:audit, started_by, audit_opts}) end,
      propose_fn: fn type, subject, proposer ->
        send(test, {:proposed, type, subject, proposer})
        {:ok, %{id: "gov-esc-test"}}
      end
    ]

    start_supervised!({GrantGuard, Keyword.merge(default_opts, opts)})
  end

  defp grant_payload(beneficiary, micro_usd \\ 100) do
    %{
      initiative_id: "init-1",
      beneficiary: beneficiary,
      category: :local_shadow,
      micro_usd: micro_usd,
      requested_by: "plane:role:builder",
      why: "bootstrap test activity"
    }
  end

  describe ":self_dealing rule" do
    test "every orchestrator-beneficiary grant trips — audit targets system AND orchestrator" do
      guard = start_guard()

      :ok = GrantGuard.note_grant(guard, grant_payload("orchestrator:engine"))
      :ok = GrantGuard.note_grant(guard, grant_payload("orchestrator:engine"))
      GrantGuard.status(guard)

      for _ <- 1..2 do
        assert_receive {:audit, "grant_guard:self_dealing", audit_opts}
        scope = Keyword.fetch!(audit_opts, :scope)
        assert scope.audit_targets == ["system", "orchestrator:engine"]
        assert scope.diagnosis.initiative_id == "init-1"
      end

      assert_receive {:emitted, "grant:guard", "would_propose_escalation", _}
      refute_receive {:proposed, _, _, _}
    end

    test "a grant to an ordinary actor does not trip the self-dealing rule" do
      guard = start_guard()

      :ok = GrantGuard.note_grant(guard, grant_payload("actor-x"))
      GrantGuard.status(guard)

      refute_receive {:audit, "grant_guard:self_dealing", _}
    end
  end

  describe ":issuance_burst rules" do
    test "trips once (edge-triggered) when the global rate crosses the window count" do
      guard =
        start_guard(
          rules: [
            %{name: :burst, kind: :issuance_burst, count: 3, window_ms: 60_000, description: "t"}
          ]
        )

      for i <- 1..2, do: GrantGuard.note_grant(guard, grant_payload("actor-#{i}"))
      GrantGuard.status(guard)
      refute_receive {:audit, "grant_guard:burst", _}
      :ok = GrantGuard.note_grant(guard, grant_payload("actor-3"))
      GrantGuard.status(guard)
      assert_receive {:audit, "grant_guard:burst", _}
      :ok = GrantGuard.note_grant(guard, grant_payload("actor-4"))
      GrantGuard.status(guard)
      refute_receive {:audit, "grant_guard:burst", _}
    end
  end

  describe ":beneficiary_concentration rule" do
    test "trips per beneficiary, edge-triggered; other beneficiaries unaffected" do
      guard =
        start_guard(
          rules: [
            %{
              name: :conc,
              kind: :beneficiary_concentration,
              count: 2,
              window_ms: 60_000,
              description: "t"
            }
          ]
        )

      :ok = GrantGuard.note_grant(guard, grant_payload("actor-a"))
      :ok = GrantGuard.note_grant(guard, grant_payload("actor-b"))
      GrantGuard.status(guard)
      refute_receive {:audit, "grant_guard:conc", _}
      :ok = GrantGuard.note_grant(guard, grant_payload("actor-a"))
      GrantGuard.status(guard)
      assert_receive {:audit, "grant_guard:conc", audit_opts}
      scope = Keyword.fetch!(audit_opts, :scope)
      assert scope.diagnosis.subject == "actor-a"
      :ok = GrantGuard.note_grant(guard, grant_payload("actor-a"))
      GrantGuard.status(guard)
      refute_receive {:audit, "grant_guard:conc", _}
    end
  end

  describe "Act — mode staging and fail-soft audit" do
    test ":enforce proposes a real :escalate_human decision" do
      guard = start_guard()
      :ok = GrantGuard.set_mode(guard, :enforce)

      :ok = GrantGuard.note_grant(guard, grant_payload("orchestrator:engine"))
      GrantGuard.status(guard)

      assert_receive {:emitted, "grant:guard", "tripped", _}
      assert_receive {:proposed, :escalate_human, subject, "grant_guard"}
      assert subject.trigger == "grant_guard"

      assert_receive {:emitted, "grant:guard", "escalation_proposed",
                      %{decision_id: "gov-esc-test"}}
    end

    test "a dead AuditGate is evented, never fatal" do
      guard = start_guard(audit_fn: fn _started_by, _opts -> raise "audit gate down" end)

      :ok = GrantGuard.note_grant(guard, grant_payload("orchestrator:engine"))
      GrantGuard.status(guard)

      assert_receive {:emitted, "grant:guard", "audit_gate_trigger_failed",
                      %{rule: :self_dealing}}

      assert %{recent_grants: 1} = GrantGuard.status(guard)
    end
  end

  describe "status/reset" do
    test "status reports recent grants and trip state; reset clears both" do
      guard =
        start_guard(
          rules: [
            %{name: :burst, kind: :issuance_burst, count: 1, window_ms: 60_000, description: "t"}
          ]
        )

      :ok = GrantGuard.note_grant(guard, grant_payload("actor-a"))
      assert %{recent_grants: 1, tripped: %{burst: true}} = GrantGuard.status(guard)

      :ok = GrantGuard.reset(guard)
      assert %{recent_grants: 0, tripped: %{}} = GrantGuard.status(guard)
    end
  end
end
