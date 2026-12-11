# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Preapproval do
  @moduledoc """
  Opens and claims pre-approval mandates, which let a named holder (default "engineer") run
  one dispatched action for a bounded time window. It validates the action, dispatch,
  rationale, holder, time-to-live and instance pattern, then opens a petition and logs the
  event to the governance mandate stream. It also claims the resulting mandate once the
  petition's pipeline passes.
  - open/3 validates the attributes and opens a petition with a window cycle; the TTL must be
    1 to 72 hours and defaults to 24.
  - preapproval?/1 reports whether a pipeline or subject carries a preapproval block.
  - claim_on_pass/2 claims the mandate for a passed mandate pipeline that is a pre-approval,
    running the claim in a separate task by default.
  - Failures in claim_on_pass are recorded through the fail-soft handler and never raised to
    the caller.
  """

  require Logger

  alias Crane.Governance.Pipeline
  alias Crane.Mandate
  alias Crane.Mandate.Petition

  @default_ttl_hours 24
  @max_ttl_hours 72

  @spec open(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def open(attrs, requested_by, opts \\ []) when is_map(attrs) and is_binary(requested_by) do
    get = fn k -> Map.get(attrs, k) || Map.get(attrs, to_string(k)) end

    with {:ok, action} <- required_string(get.(:action), :action),
         {:ok, dispatch} <- required_string(get.(:dispatch), :dispatch),
         {:ok, rationale} <- required_string(get.(:rationale), :rationale),
         {:ok, holder} <- holder(get.(:holder)),
         {:ok, ttl_h} <- ttl_hours(get.(:ttl_hours)),
         {:ok, pattern} <- pattern(get.(:instance)) do
      scope_note = get.(:conversations)

      block =
        %{
          "dispatch" => String.slice(dispatch, 0, 80),
          "requested_by" => requested_by,
          "ttl_hours" => ttl_h
        }
        |> then(fn b ->
          if is_binary(scope_note) and scope_note != "",
            do: Map.put(b, "conversations", String.slice(scope_note, 0, 120)),
            else: b
        end)

      petition_opts =
        [
          rationale: "[pre-approval for dispatch #{block["dispatch"]}, #{ttl_h} h] " <> rationale,
          cycle: %{type: :window, ref: nil},
          ttl_seconds: ttl_h * 3600,
          provenance: %{
            "channel" => "engineer",
            "dispatch" => block["dispatch"],
            "asked" =>
              "[pre-approval] dispatch #{block["dispatch"]}: " <> String.slice(rationale, 0, 300)
          },
          preapproval: block
        ] ++ Keyword.take(opts, [:server])

      case Petition.open(holder, action, pattern, petition_opts) do
        {:ok, result} ->
          Crane.EventLog.append("governance:mandate", "preapproval_opened", %{
            pipeline: result[:pipeline],
            action: action,
            holder: holder,
            dispatch: block["dispatch"],
            ttl_hours: ttl_h,
            arbiter: result[:arbiter],
            electorate: result[:electorate]
          })

          {:ok, Map.merge(result, %{ttl_hours: ttl_h, dispatch: block["dispatch"]})}

        {:error, {:internal_process, info}} ->
          {:error, {:not_operator_class, info}}

        {:error, _} = err ->
          err
      end
    end
  rescue
    e -> {:error, {:preapproval_failed, Exception.message(e)}}
  end

  @spec preapproval?(map() | Pipeline.t()) :: boolean()
  def preapproval?(%Pipeline{subject: s}), do: preapproval?(s || %{})
  def preapproval?(%{"preapproval" => %{}}), do: true
  def preapproval?(_), do: false

  @spec claim_on_pass(Pipeline.t() | term(), keyword()) :: :ok
  def claim_on_pass(p, opts \\ [])

  def claim_on_pass(
        %Pipeline{kind: :mandate, status: :passed, id: id, subject: subject} = p,
        opts
      ) do
    if preapproval?(p) do
      claim = Keyword.get(opts, :claim_fn, &Petition.claim/2)
      run = Keyword.get(opts, :run_fn, fn f -> Task.start(f) end)

      run.(fn ->
        outcome =
          case claim.(id, subject["holder"]) do
            {:ok, %Mandate{id: mid, expires_at: exp}} ->
              %{claimed: true, mandate: mid, expires_at: exp}

            {:error, reason} ->
              %{claimed: false, reason: inspect(reason)}
          end

        Crane.EventLog.append(
          "governance:mandate",
          "preapproval_claimed",
          Map.put(outcome, :pipeline, id)
        )

        Logger.info("[preapproval] #{id} passed → #{inspect(outcome)}")
      end)
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("preapproval.claim_on_pass", e)
      :ok
  end

  def claim_on_pass(_, _opts), do: :ok

  defp required_string(v, _k) when is_binary(v) and v != "", do: {:ok, String.trim(v)}
  defp required_string(_v, k), do: {:error, {:missing, k}}

  defp holder(nil), do: {:ok, "engineer"}
  defp holder(h) when is_binary(h) and h != "" and h != "*", do: {:ok, h}
  defp holder(_), do: {:error, :bad_holder}

  defp ttl_hours(nil), do: {:ok, @default_ttl_hours}
  defp ttl_hours(h) when is_integer(h) and h >= 1 and h <= @max_ttl_hours, do: {:ok, h}

  defp ttl_hours(h) when is_binary(h),
    do:
      h
      |> Integer.parse()
      |> then(fn
        {n, ""} -> ttl_hours(n)
        _ -> {:error, :bad_ttl_hours}
      end)

  defp ttl_hours(_), do: {:error, {:bad_ttl_hours, "1..#{@max_ttl_hours}"}}

  defp pattern(nil), do: {:ok, %{}}

  defp pattern(m) when is_map(m) do
    with {:ok, d} <- Mandate.decode_pattern(Map.new(m, fn {k, v} -> {to_string(k), v} end)) do
      if Enum.all?(d, fn {_k, mm} -> Crane.Tool.Lock.valid_matcher?(mm) end),
        do: {:ok, d},
        else: {:error, :bad_instance}
    end
  end

  defp pattern(_), do: {:error, :bad_instance}
end
