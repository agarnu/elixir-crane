# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Call do
  @moduledoc """
  Coordinates a signed vote over an auditor scope. Members of the scope's roster sign a quorum
  pipeline of kind audit_call. The module finds the open pipeline for a scope or opens one,
  records each signature through the pipeline server, and reports the tally and the required
  count. Scopes with fewer members than the required signatories are rejected. When the
  pipeline passes, it enacts the pipeline and requests a general_functioning audit session for
  the scope, returning that session id. If the audit request fails, it logs a warning and
  returns nil.
  - sign/3 records a signature from a named signer and returns the pipeline status, tally, and
    audit session.
  - open_call/2 finds the open audit_call pipeline for a scope, or returns nil.
  - Options: :server (pipeline server), :members (roster override), :reason (recorded with the
    signature), :request_fn (audit request callback).
  """

  require Logger

  alias Crane.Auditor.Scope
  alias Crane.Governance.{Pipeline, PipelineServer}

  @kind :audit_call

  def kind, do: @kind

  @spec sign(Scope.t() | String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def sign(scope, signer, opts \\ []) when is_binary(signer) do
    server = Keyword.get(opts, :server, PipelineServer)

    with {:ok, scope} <- Scope.parse(scope),
         {:ok, pipeline} <- open_or_existing(server, scope, opts) do
      case PipelineServer.position(server, pipeline.id, signer, :assent,
             defense: Keyword.get(opts, :reason)
           ) do
        {:ok, %Pipeline{} = after_op} ->
          audit = maybe_open_audit(after_op, scope, opts)

          {:ok,
           %{
             pipeline: after_op.id,
             status: after_op.status,
             signatures: Pipeline.tally(after_op).assent,
             required: required_of(after_op),
             scope: Scope.describe(scope),
             audit: audit
           }}

        {:error, :not_in_scope} ->
          {:error, {:not_in_scope, Scope.describe(scope)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec open_call(Scope.t(), keyword()) :: Pipeline.t() | nil
  def open_call(scope, opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    wire = Scope.describe(scope)

    PipelineServer.list(server)
    |> Enum.find(fn
      %Pipeline{kind: @kind, status: :open, subject: %{"scope" => ^wire}} -> true
      _ -> false
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp open_or_existing(server, scope, opts) do
    case open_call(scope, server: server) do
      %Pipeline{} = p -> {:ok, p}
      nil -> open(server, scope, opts)
    end
  end

  defp open(server, scope, opts) do
    members = Keyword.get_lazy(opts, :members, fn -> Scope.members(scope) end)
    n = length(members)
    required = Scope.required_signatories(n)

    if n < required do
      {:error, {:scope_too_small, n, required}}
    else
      subject = %{
        "scope" => Scope.describe(scope),
        "level" => to_string(Scope.level(scope)),
        "electorate" => "roster",
        "required" => required,
        "electorate_size" => n
      }

      PipelineServer.propose(server, @kind, subject, "auditor:call",
        threshold: {:quorum, %{rule: :signatories, required: required}},
        hold_veto: false,
        scope: %{
          descriptor: %{
            "electorate" => "roster",
            "roster" => members,
            "audit_scope" => Scope.describe(scope)
          },
          member?: fn a -> a in members end
        }
      )
    end
  end

  defp maybe_open_audit(%Pipeline{status: :passed} = p, scope, opts) do
    server = Keyword.get(opts, :server, PipelineServer)
    request_fn = Keyword.get(opts, :request_fn, &Crane.Auditor.request/2)

    case PipelineServer.enact(server, p.id) do
      {:ok, _} ->
        case request_fn.(scope,
               kind: :general_functioning,
               trigger: %{source: :vote, ref: p.id, by: "auditor:call"}
             ) do
          {:ok, session_id} ->
            session_id

          {:ok, session_id, :already_running} ->
            session_id

          {:error, reason} ->
            Logger.warning(
              "[auditor] vote #{p.id} passed but the audit could not open: #{inspect(reason)}"
            )

            nil
        end

      {:error, _already} ->
        nil
    end
  end

  defp maybe_open_audit(_p, _scope, _opts), do: nil

  defp required_of(%Pipeline{threshold: {:quorum, %{required: n}}}), do: n
  defp required_of(_), do: 1
end
