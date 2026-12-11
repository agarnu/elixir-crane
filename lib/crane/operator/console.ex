# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Operator.Console do
  @moduledoc """
  The operator's HTTP console: what waits on the operator, and recording the
  operator's decision on it.

  Served by `Crane.Router` under `GET /operator/pending` and
  `POST /operator/decisions`, both behind the operator bearer token
  (`CRANE_OPERATOR_ALLOWED_TOKENS`). Decisions are cast as the `"operator"`
  principal on the `"operator"` channel, whose policy is the operator's own
  chat profile (`Crane.Permissions.ChannelPolicy`).

  Board items count as waiting on the operator when addressed to `"operator"`
  or `"user"`, and also to `"engineer"` while the engineer channel is not
  enabled. Each list in `pending/1` is capped at 200 entries; a capped list is marked
  with `truncated: true` in `counts`.
  """

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Mandate.{OperatorSignoff, Proposal}

  @operator "operator"
  @channel "operator"
  @list_cap 200

  @doc "Everything currently waiting on the operator, as one JSON-ready map."
  @spec pending(keyword()) :: map()
  def pending(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    signoffs = OperatorSignoff.awaiting(opts)
    seen = MapSet.new(signoffs, & &1.id)

    pipelines =
      opts
      |> Keyword.get(:server, PipelineServer)
      |> PipelineServer.list()
      |> Enum.filter(&(seated_on_operator?(&1) and not MapSet.member?(seen, &1.id)))
      |> Enum.sort_by(& &1.proposed_at)

    board =
      safe(fn -> Enum.flat_map(board_addressees(), &Crane.AddressBoard.for_addressee/1) end, [])
    outbox = Crane.Channels.Outbox.pending(@operator)

    {s, s_cut} = cap(Enum.map(signoffs, &signoff_view(&1, now)))
    {p, p_cut} = cap(Enum.map(pipelines, &pipeline_view(&1, now)))
    {b, b_cut} = cap(Enum.map(board, &board_view/1))
    {o, o_cut} = cap(outbox)

    %{
      signoffs: s,
      pipelines: p,
      board: b,
      outbox: o,
      counts: %{
        signoffs: length(signoffs),
        pipelines: length(pipelines),
        board: length(board),
        outbox: length(outbox),
        truncated: s_cut or p_cut or b_cut or o_cut
      }
    }
  end

  @doc """
  Records the operator's `stance` on `ref` and returns `{http_status, body}`.

  A mandate petition seated on the operator goes through
  `Crane.Mandate.OperatorSignoff.decide/4` on the operator channel; another
  open pipeline whose recorded arbiter is the operator gets the operator's
  position directly. `ref` must be the id (or its unique suffix), not a name.
  """
  @spec decide(String.t(), :assent | :dissent, String.t(), keyword()) :: {pos_integer(), map()}
  def decide(ref, stance, reason, opts \\ []) when stance in [:assent, :dissent] do
    server = Keyword.get(opts, :server, PipelineServer)
    defense = defense(reason)

    case Proposal.resolve(ref, OperatorSignoff.awaiting(opts)) do
      {:ok, _p, how} when how != :id ->
        {400, %{ok: false, error: "ref_not_an_id", detail: "give the petition id, not its name"}}

      _ ->
        case safe(fn -> PipelineServer.get(server, ref) end, nil) do
          %Pipeline{kind: kind, status: :open} = p when kind != :mandate ->
            if seated_on_operator?(p),
              do: cast(server, p, stance, defense),
              else: signoff(ref, stance, defense, opts)

          _ ->
            signoff(ref, stance, defense, opts)
        end
    end
  end

  defp signoff(ref, stance, defense, opts) do
    case OperatorSignoff.decide(ref, stance, @channel, Keyword.put(opts, :defense, defense)) do
      {:ok, result} -> {200, Map.merge(%{ok: true, channel: @channel}, result)}
      {:error, reason} -> {status_for(reason), %{ok: false, error: error_text(reason)}}
    end
  end

  defp cast(server, %Pipeline{id: id, kind: kind}, stance, defense) do
    case PipelineServer.position(server, id, @operator, stance, defense: defense) do
      {:ok, %Pipeline{} = after_op} ->
        {200,
         %{
           ok: true,
           decided: true,
           stance: to_string(stance),
           as: @operator,
           channel: @channel,
           pipeline: id,
           kind: to_string(kind),
           status: to_string(after_op.status)
         }}

      {:error, reason} ->
        {409, %{ok: false, error: error_text({:pipeline_rejected, reason})}}
    end
  end

  defp defense(""), do: "operator console (HTTP)"
  defp defense(reason),
    do: "operator console (HTTP): " <> Crane.Channels.Outbox.clip(reason, 2_000)

  defp status_for(:none_pending), do: 404
  defp status_for(:no_match), do: 404
  defp status_for({:not_operator_channel, _, _}), do: 403
  defp status_for({:asker_cannot_grant, _}), do: 403
  defp status_for(_), do: 409

  defp error_text(:none_pending), do: "nothing is waiting on the operator under that ref"
  defp error_text(:no_match), do: "no open sign-off matches that ref"
  defp error_text(:not_operator_seated), do: "not seated on the operator"
  defp error_text({:ambiguous, _}), do: "the ref matches more than one sign-off"
  defp error_text(other), do: inspect(other, limit: 20, printable_limit: 400)

  defp board_addressees do
    if Crane.Principals.engineer_enabled?(),
      do: [@operator, "user"],
      else: [@operator, "user", "engineer"]
  end

  defp seated_on_operator?(%Pipeline{status: :open, scope: %{descriptor: %{"arbiter" => @operator}}}),
    do: true

  defp seated_on_operator?(_), do: false

  defp signoff_view(%Pipeline{} = p, now) do
    r = Proposal.render(p)
    subject = p.subject || %{}

    %{
      ref: p.id,
      kind: "mandate",
      asked: r.name,
      action: r.action,
      instance: subject["instance"],
      by: r.holder,
      why: r.why,
      because: r.because,
      recommendation: subject["recommendation"],
      opened_at: p.proposed_at,
      age_seconds: age(p.proposed_at, now)
    }
  end

  defp pipeline_view(%Pipeline{} = p, now) do
    subject = if is_map(p.subject), do: p.subject, else: %{}

    asked =
      (subject["summary"] || subject["goal"] || subject["rationale"] || subject["why"] || "")
      |> to_string()
      |> Crane.Channels.Outbox.clip(400)

    %{
      ref: p.id,
      kind: to_string(p.kind),
      asked: asked,
      instance: subject["instance"],
      by: subject["requesting_actor"] || p.proposed_by,
      recommendation: subject["recommendation"],
      opened_at: p.proposed_at,
      age_seconds: age(p.proposed_at, now)
    }
  end

  defp board_view(item) when is_map(item),
    do:
      Map.take(
        item,
        ~w(id title addressee status priority context next_step source_id created_at from submitter)
      )

  defp age(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> max(DateTime.diff(now, dt, :second), 0)
      _ -> nil
    end
  end

  defp age(%DateTime{} = at, now), do: max(DateTime.diff(now, at, :second), 0)
  defp age(_, _), do: nil

  defp cap(list) when length(list) > @list_cap, do: {Enum.take(list, @list_cap), true}
  defp cap(list), do: {list, false}

  defp safe(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
  end
end
