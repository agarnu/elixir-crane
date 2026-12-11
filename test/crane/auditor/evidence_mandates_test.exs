# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.EvidenceMandatesTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Auditor.Evidence
  alias Crane.Mandate.Registry

  defp mandates_text do
    Evidence.bundle(:docket_review, :global, items: [])
    |> Enum.find(&String.starts_with?(&1.text, "Live mandates"))
    |> Map.fetch!(:text)
  end

  defp issue(holder) do
    {:ok, m} =
      Registry.issue(%{
        action: "evidence_test:act",
        instance: %{},
        holder: holder,
        source: %{type: :authority, ref: "operator"},
        ttl_seconds: 600
      })

    m
  end

  test "a closed mandate is counted, not listed as live; a live one is listed" do
    live_holder = "ev-live-#{System.unique_integer([:positive])}"
    closed_holder = "ev-closed-#{System.unique_integer([:positive])}"

    live = issue(live_holder)
    closed = issue(closed_holder)
    {:ok, _} = Registry.revoke(closed.id, "test", "done")

    text = mandates_text()
    assert text =~ live_holder
    refute text =~ closed_holder
    assert text =~ ~r/closed, not standing authority: .*revoked=\d+/

    live_count = Registry.list() |> Enum.count(&Crane.Mandate.live?(&1, DateTime.utc_now()))
    assert text =~ "count=#{live_count}\n"
    assert live_count < length(Registry.list())

    {:ok, _} = Registry.revoke(live.id, "test", "cleanup")
    refute mandates_text() =~ live_holder
  end

  test "the guard and budget labels say what each one watches" do
    texts = Evidence.bundle(:docket_review, :global, items: []) |> Enum.map(& &1.text)

    assert Enum.any?(
             texts,
             &String.starts_with?(
               &1,
               "OverrideGuard (pipeline overrides and authority bypasses, plus audited privilege uses: a use with an expected rate"
             )
           )

    assert Enum.any?(
             texts,
             &String.starts_with?(&1, "GrantGuard (the orchestrator's micro-USD grants only")
           )

    assert Enum.any?(texts, &(&1 =~ ~r/^VendorBudget .*current window's only/))
  end
end
