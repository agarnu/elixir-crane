# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.ProbeGrant do
  @moduledoc """
  Issues, checks, and records use of probe grants: short-lived mandates that let a named,
  sanctioned probe capability run within a fixed scope. Sanctioned capabilities are declared
  in a static catalog, each with allowed channels, holders, default and maximum TTL, and a
  maximum use count. A grant is issued into the Mandate registry, and a job's payload that
  names one is admitted only if the capability, action, channel, holder, live status, digest,
  and remaining uses all match. Refusals are logged once per job to the event log, and each
  use is recorded until the grant is consumed at its use limit.
  - catalog/0 and entry/1: list or look up sanctioned capabilities
  - issue/2: create a grant for a sanctioned capability
  - authorise/2: validate the attributes of a grant request
  - admit/4: check a grant named in a job payload
  - record_use/3: count a use and consume the grant at its limit
  """

  require Logger

  alias Crane.{EventLog, Mandate}
  alias Crane.Mandate.{Gate, Registry}

  @catalog %{
    "teaching_draw" => %{
      channels: ["engineer"],
      holders: ["engineer"],
      default_ttl_seconds: 900,
      max_ttl_seconds: 3600,
      max_uses: 5,
      opens:
        "Crane.Routing.TeachingDraw's channel list, for the dialogue jobs that name the grant: " <>
          "a long deliverable-free message draws from the teaching-draw models as on telegram_operator",
      ruling:
        "a harmless capability that repeats often gets a sanctioned opt-in: verifying the teaching " <>
          "draw from a probe is harmless (≤5 escalated dialogue turns, no outward " <>
          "effect beyond the reply and a notebook lesson)"
    }
  }

  @spec catalog() :: %{String.t() => map()}
  def catalog, do: @catalog

  @spec entry(String.t()) :: map() | nil
  def entry(capability) when is_binary(capability), do: Map.get(@catalog, capability)
  def entry(_), do: nil

  @spec action(String.t()) :: String.t()
  def action(capability) when is_binary(capability), do: "probe:" <> capability

  @spec issue(String.t(), keyword()) :: {:ok, Mandate.t()} | {:error, term()}
  def issue(capability, opts \\ []) when is_binary(capability) do
    case entry(capability) do
      nil ->
        {:error, {:probe_not_sanctioned, capability}}

      e ->
        Registry.issue(Keyword.get(opts, :registry, Registry), %{
          action: action(capability),
          instance: %{"channel" => Keyword.get(opts, :channel, hd(e.channels))},
          holder: Keyword.get(opts, :holder, hd(e.holders)),
          source: %{type: :probe, ref: capability},
          cycle: %{type: :window, ref: nil},
          ttl_seconds: Keyword.get(opts, :ttl_seconds, e.default_ttl_seconds),
          issued_by: Keyword.get(opts, :by, "engineer"),
          note: Keyword.get(opts, :reason)
        })
    end
  end

  @spec authorise(map(), String.t() | nil) :: :ok | {:error, term()}
  def authorise(attrs, capability) do
    get = fn k -> Map.get(attrs, k) || Map.get(attrs, to_string(k)) end

    with {:ok, e} <- sanctioned(capability),
         :ok <- expect(get.(:action) == action(capability), {:probe_action, get.(:action)}),
         :ok <-
           expect(channel_of(get.(:instance)) in e.channels, {:probe_scope, get.(:instance)}),
         :ok <- expect(get.(:holder) in e.holders, {:probe_holder, get.(:holder)}),
         :ok <-
           expect(Mandate.authority?(get.(:issued_by)), {:not_an_authority, get.(:issued_by)}),
         :ok <-
           expect(
             is_binary(get.(:note)) and String.trim(get.(:note)) != "",
             :probe_reason_required
           ),
         :ok <- expect(window?(get.(:cycle)), :probe_cycle_must_be_window) do
      ttl = get.(:ttl_seconds)

      expect(
        is_integer(ttl) and ttl > 0 and ttl <= e.max_ttl_seconds,
        {:probe_ttl, ttl, e.max_ttl_seconds}
      )
    end
  end

  @spec admit(String.t(), String.t() | nil, map(), keyword()) ::
          :none | {:ok, Mandate.t()} | {:refused, term()}
  def admit(capability, job_id, payload, opts \\ [])

  def admit(capability, job_id, payload, opts) when is_map(payload) do
    case Map.get(payload, :probe_grant) || Map.get(payload, "probe_grant") do
      id when is_binary(id) and id != "" ->
        case check(capability, id, job_id, payload, opts) do
          :ok -> {:ok, Registry.get(id, Keyword.take(opts, [:table]))}
          {:error, reason} -> refused(job_id, capability, id, reason)
        end

      _ ->
        :none
    end
  rescue
    e -> {:refused, {:raised, Exception.message(e)}}
  catch
    :exit, _ -> {:refused, :registry_down}
  end

  def admit(_capability, _job_id, _payload, _opts), do: :none

  @spec record_use(Mandate.t(), String.t() | nil, keyword()) :: :ok
  def record_use(%Mandate{id: id, uses: uses, source: %{ref: capability}}, job_id, opts \\ []) do
    server = Keyword.get(opts, :registry, Registry)
    Registry.use(server, id, %{job: job_id, capability: capability})

    case entry(capability) do
      %{max_uses: max} when uses + 1 >= max ->
        Registry.consume(server, id, "probe grant: #{max} uses reached")

      _ ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp check(capability, id, job_id, payload, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ctx = Gate.context_for(job_id)
    principal = ctx.principal || Map.get(payload, :actor_id)
    channel = Map.get(payload, :channel) || ctx.channel

    with {:ok, e} <- sanctioned(capability),
         %Mandate{} = m <- Registry.get(id, Keyword.take(opts, [:table])) || {:error, :not_found},
         :ok <-
           expect(
             m.source == %{type: :probe, ref: capability} and m.action == action(capability),
             :wrong_capability
           ),
         :ok <- expect(Mandate.intact?(m), :digest_mismatch),
         :ok <- expect(Mandate.live?(m, now), {:not_live, m.status}),
         :ok <- expect(is_binary(principal) and principal == m.holder, {:not_holder, principal}),
         :ok <-
           expect(
             channel == channel_of(m.instance) and channel in e.channels,
             {:wrong_channel, channel}
           ) do
      expect(m.uses < e.max_uses, :used_up)
    end
  end

  defp refused(job_id, capability, id, reason) do
    key = {__MODULE__, :refused, job_id, id}

    unless Process.get(key) do
      Process.put(key, true)

      Logger.warning(
        "[probe_grant] #{job_id} named #{id} for #{capability}: refused (#{inspect(reason)})"
      )

      if is_binary(job_id) do
        try do
          EventLog.append("job:#{job_id}", "probe_grant_refused", %{
            capability: capability,
            grant: id,
            reason: inspect(reason)
          })
        rescue
          _ -> :ok
        catch
          :exit, _ -> :ok
        end
      end
    end

    {:refused, reason}
  end

  defp sanctioned(capability) do
    case entry(capability) do
      nil -> {:error, {:probe_not_sanctioned, capability}}
      e -> {:ok, e}
    end
  end

  defp channel_of(%{} = instance) do
    case Map.new(instance, fn {k, v} -> {to_string(k), v} end) do
      %{"channel" => ch} = i when map_size(i) == 1 and is_binary(ch) -> ch
      _ -> nil
    end
  end

  defp channel_of(_), do: nil

  defp window?(nil), do: true
  defp window?(%{type: :window}), do: true
  defp window?(%{"type" => "window"}), do: true
  defp window?(_), do: false

  defp expect(true, _reason), do: :ok
  defp expect(_, reason), do: {:error, reason}
end
