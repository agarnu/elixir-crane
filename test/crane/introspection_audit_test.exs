# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.IntrospectionAuditTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Introspection.Audit

  defmodule UndeclaredStatefulThing do
    @moduledoc false
    use GenServer
    def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, %{})
    def init(s), do: {:ok, s}
    def status, do: %{armed: false}
  end

  defmodule PlainModuleWithStatus do
    @moduledoc false
    def status, do: %{armed: false}
  end

  defmodule StaleViaSubject do
    @moduledoc false
    use Crane.Introspectable, name: "qqzz_stale_via", summary: "control", via: :status
    def status(_renamed_to_take_a_key), do: %{}
  end

  defmodule PerKeyStatefulThing do
    @moduledoc false
    use GenServer
    def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, %{})
    def init(s), do: {:ok, s}
    def status(job_id), do: %{job: job_id}
  end

  describe "coverage" do
    test "no stateful module is left with neither a subject nor an exemption" do
      assert Audit.sweep() == [],
             "these modules expose runtime state that nothing can be asked about — " <>
               "either `use Crane.Introspectable` or add an exemption with a reason: " <>
               inspect(Audit.sweep())
    end

    test "POSITIVE CONTROL: the audit goes red on a module that is still missing" do
      assert Audit.candidate?(UndeclaredStatefulThing)
      assert Audit.gap?(UndeclaredStatefulThing)
    end

    test "CONTROL: a stateless module with status/0 is not a candidate" do
      refute Audit.candidate?(PlainModuleWithStatus)
      refute Audit.gap?(PlainModuleWithStatus)
    end

    test "CONTROL: a per-key read is not a module-level state question" do
      refute Audit.candidate?(PerKeyStatefulThing)
    end

    test "a declared subject stops being a gap" do
      assert Audit.candidate?(Crane.VendorBudget)
      refute Audit.gap?(Crane.VendorBudget)
    end
  end

  describe "the exemption table" do
    test "every exemption names a module that is really a candidate" do
      stale =
        Audit.exempt()
        |> Map.keys()
        |> Enum.reject(&Audit.candidate?/1)

      assert stale == [], "exemptions for modules that are not candidates: #{inspect(stale)}"
    end

    test "every exemption carries a non-trivial reason" do
      assert Enum.all?(Audit.exempt(), fn {_m, reason} ->
               is_binary(reason) and String.length(reason) > 20
             end)
    end

    test "governance content stays behind governance_board, not this tool" do
      assert Map.has_key?(Audit.exempt(), Crane.Governance.PipelineServer)
      refute "pipeline_server" in Crane.Introspection.names()
    end
  end

  describe "forwarding" do
    defp stale_via?(%{module: module, via: via}),
      do: is_atom(via) and not is_nil(via) and not function_exported?(module, via, 0)

    test "every subject's via: names an exported zero-arity read" do
      stale =
        Crane.Introspection.subjects()
        |> Enum.filter(&stale_via?/1)
        |> Enum.map(&{&1.name, &1.module, &1.via})

      assert stale == [],
             "these subjects forward to a read that no longer exists at arity 0: #{inspect(stale)}"
    end

    test "POSITIVE CONTROL: a via: whose read changed arity is caught" do
      Code.ensure_loaded!(StaleViaSubject)
      assert stale_via?(%{module: StaleViaSubject, via: :status})
      refute stale_via?(%{module: Crane.VendorBudget, via: :status})
    end
  end

  describe "read-only" do
    test "no subject's introspect/0 reaches beyond a read" do
      assert Audit.reach_gaps() == [],
             "an introspect/0 implementation observes consequential reach: " <>
               inspect(Audit.reach_gaps())
    end

    test "POSITIVE CONTROL: the scoped walk actually sees a consequential call" do
      {:ok, observed} =
        Crane.Tool.ReachAudit.observe(Crane.Tools.FileWrite, only: [{:execute, 1}])

      assert :filesystem_write in observed.reach
      refute observed.reach -- Audit.read_only_reach() == []
    end

    test "the :only option really narrows the walk" do
      {:ok, whole} = Crane.Tool.ReachAudit.observe(Crane.VendorBudget)
      {:ok, scoped} = Crane.Tool.ReachAudit.observe(Crane.VendorBudget, only: [{:introspect, 0}])
      refute whole.calls == []
      assert scoped.reach -- Audit.read_only_reach() == []
    end
  end
end
