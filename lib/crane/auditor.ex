# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor do
  @moduledoc """
  Entry point for auditor sessions. It validates the requested audit kind and scope, then
  starts a session under a dynamic supervisor, or returns the id of a session already opening
  or deliberating for the same kind and scope. It also lists and reads sessions, requests
  their abort, lists and fetches reports, and assembles a combined status view. Failing reads
  in the status view are reported as unavailable rather than raised.
  - request/2 validates the kind and scope, then starts a session or returns the id of one
    already running.
  - sessions/0 and get/1 read session status from the session registry.
  - abort/3 asks a session to stop, recording the requesting actor and an optional reason.
  - status/0 combines sessions with freeze, docket, budget, and report counts.
  - reports/0 and report/1 list stored reports and fetch one by id.
  """

  alias Crane.Auditor.{Docket, Freeze, Reports, Scope, Session}

  @kinds Session.kinds()

  @spec request(term(), keyword()) ::
          {:ok, String.t()} | {:ok, String.t(), :already_running} | {:error, term()}
  def request(scope, opts \\ []) do
    kind = Keyword.get(opts, :kind, :general_functioning)

    with {:ok, scope} <- Scope.parse(scope),
         :ok <- check_kind(kind) do
      case running(kind, scope) do
        [%{id: id} | _] ->
          {:ok, id, :already_running}

        [] ->
          id = new_id()

          spec = %{
            id: id,
            kind: kind,
            scope: scope,
            trigger: normalize_trigger(Keyword.get(opts, :trigger)),
            question: Keyword.get(opts, :question),
            items: Keyword.get(opts, :items, []),
            opts: Keyword.drop(opts, [:kind, :trigger, :question, :items])
          }

          case DynamicSupervisor.start_child(Crane.Auditor.SessionSupervisor, {Session, spec}) do
            {:ok, _pid} -> {:ok, id}
            {:error, {:already_started, _}} -> {:ok, id, :already_running}
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  @spec sessions() :: [map()]
  def sessions do
    Registry.select(Crane.Auditor.SessionRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.map(&Session.status/1)
    |> Enum.reject(&is_nil/1)
  rescue
    e ->
      Crane.FailSoft.record("auditor.sessions", e)
      []
  end

  def get(id) when is_binary(id), do: Session.status(id)

  @spec abort(String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def abort(id, by, reason \\ nil), do: Session.abort(id, by, reason)

  def status do
    %{
      sessions: sessions(),
      freeze: safe(fn -> Freeze.status() end),
      docket: safe(fn -> Docket.status() end),
      budget: safe(fn -> Crane.Auditor.Budget.status() end),
      reports: safe(fn -> length(Reports.list()) end)
    }
  end

  def reports, do: Reports.list()

  def report(id), do: Reports.get(id)

  def kinds, do: @kinds

  defp running(kind, scope) do
    wire = Scope.describe(scope)

    sessions()
    |> Enum.filter(
      &(&1.kind == kind and &1.scope == wire and &1.status in [:opening, :deliberating])
    )
  end

  defp check_kind(kind) when kind in @kinds, do: :ok
  defp check_kind(kind), do: {:error, {:bad_kind, kind}}

  defp normalize_trigger(nil), do: %{source: :unspecified, ref: nil, by: nil}

  defp normalize_trigger(%{} = t),
    do:
      Map.merge(
        %{source: :unspecified, ref: nil, by: nil},
        Map.new(t, fn {k, v} -> {to_atom(k), v} end)
      )

  defp to_atom(k) when is_atom(k), do: k
  defp to_atom(k) when is_binary(k), do: String.to_atom(k)

  defp new_id do
    date = Date.utc_today() |> Date.to_iso8601(:basic)
    "audit-#{date}-" <> (:crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower))
  end

  defp safe(fun) do
    fun.()
  rescue
    e -> {:unavailable, Exception.message(e)}
  catch
    :exit, _ -> :unavailable
  end
end
