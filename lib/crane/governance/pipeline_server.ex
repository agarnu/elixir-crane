# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PipelineServer do
  @moduledoc """
  Governance pipeline registry, implemented as a GenServer that holds the state of proposals
  and their lifecycle. It accepts proposals, acknowledgements, positions, second rounds,
  overrides, withdrawals, lapses and enactments, applies each through the Pipeline module, and
  emits the resulting events to the governance pipeline stream. Overrides are checked against
  mandate authorization or committee auditor warrants, and an override that displaces a
  recorded vote must carry a reason and a matching seen marker unless warrant enforcement is
  in observe mode. State is rebuilt at startup from stream replay merged with an optional JSON
  file, which is written atomically after each change. The module also checks the electorate
  roster of open pipelines for drift and runs caller-supplied hooks, logging their failures
  instead of raising them.
  """

  use GenServer
  require Logger

  alias Crane.Governance.Electorate
  alias Crane.Governance.Pipeline

  @stream "governance:pipeline"
  @max_open 50
  @replay_limit 2_000

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def propose(server \\ __MODULE__, kind, subject, proposed_by, opts \\ []) do
    GenServer.call(server, {:propose, kind, subject, proposed_by, opts})
  end

  def acknowledge(server \\ __MODULE__, id, actor) do
    GenServer.call(server, {:op, id, {:acknowledge, actor}})
  end

  def position(server \\ __MODULE__, id, actor, stance, opts \\ []) do
    GenServer.call(server, {:op, id, {:position, actor, stance, opts}})
  end

  def open_second_round(server \\ __MODULE__, id, members, by, opts \\ []) do
    GenServer.call(server, {:op, id, {:open_second_round, members, by, opts}})
  end

  def override(server \\ __MODULE__, id, authority, outcome, reason \\ nil, opts \\ []) do
    attestation = override_attestation(authority, opts)

    with :ok <- authorize_override(id, authority, opts),
         {:ok, attestation} <- warrant_override(server, id, reason, attestation, opts),
         {:ok, _} = ok <-
           GenServer.call(server, {:op, id, {:override, authority, outcome, reason, attestation}}) do
      if opts != [authorize: false] and not committee_opts?(opts) do
        Crane.Mandate.Gate.complete("pipeline:override", %{"pipeline" => id}, authority)
      end

      ok
    end
  end

  defp override_attestation(authority, opts) when is_list(opts) do
    seam =
      if Keyword.get(opts, :attested_seam) == :operator_directive,
        do: :operator_directive,
        else: Crane.Mandate.AuthorityClass.caller_seam()

    Crane.Mandate.AuthorityClass.attest(authority, seam)
  end

  defp override_attestation(authority, _opts),
    do: Crane.Mandate.AuthorityClass.attest(authority, Crane.Mandate.AuthorityClass.caller_seam())

  @spec contemplate_override(GenServer.server(), String.t(), term()) ::
          {:ok, map()} | {:error, :not_found}
  def contemplate_override(server \\ __MODULE__, id, authority) do
    GenServer.call(server, {:contemplate_override, id, authority})
  end

  def override_warrant_mode, do: Application.get_env(:crane, :override_warrant_mode, :enforce)

  defp warrant_override(_server, _id, _reason, attestation, authorize: false),
    do: {:ok, attestation}

  defp warrant_override(server, id, reason, attestation, opts) do
    cond do
      Crane.Mandate.AuthorityClass.external_record?(attestation) ->
        {:ok, attestation}

      true ->
        case GenServer.call(server, {:get, id}) do
          nil ->
            {:ok, attestation}

          p ->
            if Pipeline.displaces_vote?(p),
              do: check_warrant(p, reason, attestation, opts),
              else: {:ok, attestation}
        end
    end
  end

  defp check_warrant(p, reason, attestation, opts) do
    record = Pipeline.prior_record(p)
    seen = if is_list(opts), do: Keyword.get(opts, :seen)
    reasoned? = is_binary(reason) and String.trim(reason) != ""

    missing =
      [if(not reasoned?, do: :reason), if(seen != record.seen, do: :seen)]
      |> Enum.reject(&is_nil/1)

    cond do
      missing == [] ->
        {:ok,
         Map.put(attestation, :warrant, %{
           status: "given",
           seen: record.seen,
           class: to_string(record.class)
         })}

      override_warrant_mode() == :observe ->
        {:ok,
         Map.put(attestation, :warrant, %{
           status: "absent",
           missing: Enum.map(missing, &to_string/1),
           class: to_string(record.class)
         })}

      true ->
        {:error, {:warrant_required, %{missing: missing, prior_decision: record}}}
    end
  end

  defp authorize_override(_id, _authority, authorize: false), do: :ok

  defp authorize_override(id, authority, opts) when is_binary(authority) do
    if committee_opts?(opts) do
      case Crane.Auditor.Warrant.validate(Keyword.get(opts, :auditor_warrant)) do
        {:ok, ^authority} -> :ok
        {:ok, other} -> {:error, {:not_authorized, {:warrant_names, other}}}
        {:error, reason} -> {:error, {:not_authorized, reason}}
      end
    else
      case Crane.Mandate.Gate.require("pipeline:override", %{"pipeline" => id}, authority,
             context: %{pipeline: id}
           ) do
        {:ok, _admission} -> :ok
        {:error, reason} -> {:error, {:not_authorized, reason}}
      end
    end
  end

  defp authorize_override(_id, authority, _opts),
    do: {:error, {:not_authorized, {:bad_authority, authority}}}

  defp committee_opts?(opts),
    do: is_list(opts) and Keyword.keyword?(opts) and Keyword.has_key?(opts, :auditor_warrant)

  @spec restore_override(GenServer.server(), String.t(), term(), String.t() | nil) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def restore_override(server \\ __MODULE__, id, warrant, reason) do
    with {:ok, principal} <- Crane.Auditor.Warrant.validate(warrant),
         true <- (is_binary(reason) and String.trim(reason) != "") || {:error, :reason_required} do
      GenServer.call(server, {:op, id, {:restore_override, principal, reason}})
    end
  end

  def enact(server \\ __MODULE__, id) do
    GenServer.call(server, {:op, id, :enact})
  end

  def withdraw(server \\ __MODULE__, id, by, reason \\ nil) do
    GenServer.call(server, {:op, id, {:withdraw, by, reason}})
  end

  def lapse(server \\ __MODULE__, id, by, reason) do
    GenServer.call(server, {:op, id, {:lapse, by, reason}})
  end

  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id})

  def broadcast(server \\ __MODULE__, id), do: GenServer.call(server, {:broadcast, id})

  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @spec resolve(GenServer.server(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :not_found | {:ambiguous, [String.t()]}}
  def resolve(server \\ __MODULE__, ref, opts \\ [])

  def resolve(server, ref, opts) when is_binary(ref) and ref != "" do
    kind = Keyword.get(opts, :kind)

    case get(server, ref) do
      %Pipeline{} -> {:ok, ref}
      _ -> resolve_by_tail(server, ref, kind)
    end
  end

  def resolve(_server, _ref, _opts), do: {:error, :not_found}

  defp resolve_by_tail(server, ref, kind) do
    tail = "-" <> ref

    candidates =
      server
      |> list()
      |> Enum.filter(fn %Pipeline{id: id, kind: k} ->
        (is_nil(kind) or k == kind) and String.ends_with?(id, tail)
      end)
      |> Enum.map(& &1.id)

    case candidates do
      [one] -> {:ok, one}
      [] -> {:error, :not_found}
      many -> {:error, {:ambiguous, Enum.sort(many)}}
    end
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path)
    replayed = replay(Keyword.get(opts, :replay))
    from_file = if path, do: load_from_file(path), else: %{}
    pipelines = Map.merge(replayed, from_file)

    if path do
      Logger.info("[pipeline] loaded #{map_size(from_file)} pipeline(s) from #{path}")
    end

    recovered = map_size(pipelines) - map_size(from_file)

    if recovered > 0 do
      Logger.warning(
        "[pipeline] recovered #{recovered} pipeline(s) from #{@stream} that #{path || "the persist file"} " <>
          "did not have — durable-event replay is covering a persistence gap"
      )
    end

    {:ok,
     %{
       pipelines: pipelines,
       path: path,
       max_open:
         Keyword.get(opts, :max_open, Application.get_env(:crane, :pipeline_max_open, @max_open)),
       emitter: Keyword.get(opts, :emitter, fn _stream, _type, _payload -> :ok end),
       on_override: Keyword.get(opts, :on_override),
       on_passed: Keyword.get(opts, :on_passed),
       on_opened: Keyword.get(opts, :on_opened),
       on_resolved: Keyword.get(opts, :on_resolved),
       on_electorate_drift: Keyword.get(opts, :on_electorate_drift),
       electorate_resolvers: Keyword.get(opts, :electorate_resolvers),
       drift_seen: %{}
     }}
  end

  @impl true
  def handle_call({:propose, kind, subject, proposed_by, opts}, _from, state) do
    open = Enum.count(state.pipelines, fn {_id, p} -> p.status == :open end)

    if open >= state.max_open do
      open_by_kind =
        state.pipelines
        |> Enum.filter(fn {_id, p} -> p.status == :open end)
        |> Enum.frequencies_by(fn {_id, p} -> to_string(p.kind) end)

      Logger.warning(
        "[pipeline] refused #{kind} proposal by #{proposed_by}: #{open} open pipelines at the " <>
          "cap of #{state.max_open} (open by kind: #{inspect(open_by_kind)})"
      )

      emit_all(state, [
        {"pipeline_refused",
         %{
           kind: kind,
           proposed_by: proposed_by,
           reason: "too_many_open",
           open: open,
           max_open: state.max_open,
           open_by_kind: open_by_kind
         }}
      ])

      {:reply, {:error, :too_many_open}, state}
    else
      case Pipeline.propose(kind, subject, proposed_by, opts) do
        {:ok, p, events} ->
          emit_all(state, events)

          p =
            case run_hook(state.on_opened, :on_opened, p) do
              {:ops, ops} when is_list(ops) -> apply_opened_ops(state, p, ops)
              _ -> p
            end

          if p.status == :passed, do: run_hook(state.on_passed, :on_passed, p)
          if p.status != :open, do: run_hook(state.on_resolved, :on_resolved, p)
          new_state = put_in(state.pipelines[p.id], p)
          new_state = check_electorate_drift(new_state, p, true)
          maybe_persist(new_state)
          {:reply, {:ok, p}, new_state}

        {:error, _} = err ->
          {:reply, err, state}
      end
    end
  end

  def handle_call({:op, id, op}, _from, state) do
    case Map.fetch(state.pipelines, id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, p} ->
        was_open? = p.status == :open

        case apply_op(p, op) do
          {:ok, p, events} ->
            emit_all(state, events)
            handle_override_events(state, events)
            if was_open? and p.status == :passed, do: run_hook(state.on_passed, :on_passed, p)
            if was_open? and p.status != :open, do: run_hook(state.on_resolved, :on_resolved, p)

            if op == :enact,
              do: Crane.Mandate.Registry.complete_cycle(%{type: :pipeline, ref: id})

            new_state = put_in(state.pipelines[id], p)
            new_state = check_electorate_drift(new_state, p, was_open?)
            maybe_persist(new_state)
            {:reply, {:ok, p}, new_state}

          {:error, _} = err ->
            {:reply, err, state}
        end
    end
  end

  def handle_call({:get, id}, _from, state), do: {:reply, state.pipelines[id], state}

  def handle_call({:contemplate_override, id, authority}, _from, state) do
    case state.pipelines[id] do
      nil ->
        {:reply, {:error, :not_found}, state}

      p ->
        record = Pipeline.prior_record(p)

        emit_all(state, [
          {"override_contemplated",
           %{id: id, authority: authority, class: to_string(record.class), seen: record.seen}}
        ])

        {:reply, {:ok, record}, state}
    end
  end

  def handle_call({:broadcast, id}, _from, state) do
    {:reply, state.pipelines[id] && Pipeline.broadcast(state.pipelines[id]), state}
  end

  def handle_call(:list, _from, state) do
    {:reply,
     state.pipelines
     |> Map.values()
     |> Enum.sort_by(&{&1.status != :open, &1.proposed_at}), state}
  end

  defp apply_op(p, :enact), do: Pipeline.enact(p)
  defp apply_op(p, {:acknowledge, actor}), do: Pipeline.acknowledge(p, actor)

  defp apply_op(p, {:position, actor, stance, opts}),
    do: Pipeline.position(p, actor, stance, opts)

  defp apply_op(p, {:override, authority, outcome, reason}),
    do: Pipeline.override(p, authority, outcome, reason)

  defp apply_op(p, {:override, authority, outcome, reason, attestation}),
    do: Pipeline.override(p, authority, outcome, reason, attestation)

  defp apply_op(p, {:restore_override, by, reason}), do: Pipeline.restore_override(p, by, reason)
  defp apply_op(p, {:withdraw, by, reason}), do: Pipeline.withdraw(p, by, reason)
  defp apply_op(p, {:lapse, by, reason}), do: Pipeline.lapse(p, by, reason)

  defp apply_op(p, {:open_second_round, members, by, opts}),
    do: Pipeline.open_second_round(p, members, by, opts)

  defp emit_all(state, events) do
    Enum.each(events, fn {type, payload} ->
      try do
        state.emitter.(@stream, type, payload)
      rescue
        e -> Logger.warning("[pipeline] emit failed (non-fatal): #{Exception.message(e)}")
      end
    end)
  end

  defp handle_override_events(%{on_override: nil}, _events), do: :ok

  defp handle_override_events(%{on_override: hook}, events) do
    for {type, payload} <- events,
        type == "pipeline_overridden" or
          (type == "pipeline_withdrawal_noted" and payload[:override_rereview] == true) do
      run_hook(hook, :on_override, payload)
    end

    :ok
  end

  defp run_hook(nil, _name, _payload), do: :ok

  defp run_hook(hook, name, payload) do
    try do
      hook.(payload)
    rescue
      e ->
        Logger.warning("[pipeline] #{name} hook failed: #{Exception.message(e)}")
        :ok
    catch
      kind, reason ->
        Logger.warning("[pipeline] #{name} hook failed: #{inspect({kind, reason})}")
        :ok
    end
  end

  defp apply_opened_ops(state, p, ops) do
    Enum.reduce(ops, p, fn
      {:position, _actor, _stance, _opts} = op, acc ->
        apply_opened_op(state, acc, op)

      {:acknowledge, _actor} = op, acc ->
        apply_opened_op(state, acc, op)

      other, acc ->
        Logger.warning(
          "[pipeline] on_opened hook returned an unsupported op #{inspect(other, limit: 10)}; ignored"
        )

        acc
    end)
  end

  defp apply_opened_op(state, p, op) do
    case apply_op(p, op) do
      {:ok, p, events} ->
        emit_all(state, events)
        p

      {:error, reason} ->
        Logger.warning(
          "[pipeline] on_opened op #{inspect(op, limit: 6)} refused on #{p.id}: #{inspect(reason)}"
        )

        p
    end
  end

  defp check_electorate_drift(state, _p, false), do: state

  defp check_electorate_drift(state, %Pipeline{} = p, true) do
    case Electorate.check(p, electorate_opts(state)) do
      {:drift, drift} ->
        surface_drift(state, p, drift)

      {:unresolvable, reason} ->
        log_unresolvable(p, reason)
        state

      :in_sync ->
        update_in(state.drift_seen, &Map.delete(&1, p.id))

      :not_applicable ->
        state
    end
  rescue
    e ->
      Logger.warning("[pipeline] electorate drift check failed: #{Exception.message(e)}")
      state
  catch
    kind, reason ->
      Logger.warning("[pipeline] electorate drift check failed: #{inspect({kind, reason})}")
      state
  end

  defp electorate_opts(%{electorate_resolvers: nil}), do: []
  defp electorate_opts(%{electorate_resolvers: registry}), do: [resolvers: registry]

  defp surface_drift(state, %Pipeline{} = p, drift) do
    signature = Electorate.signature(drift)

    if Map.get(state.drift_seen, p.id) == signature do
      state
    else
      payload = Electorate.event_payload(p.id, drift, status: to_string(p.status))

      Logger.warning(
        "[pipeline] electorate drift on #{p.id} (#{p.status}): frozen roster of " <>
          "#{length(drift.frozen)} vs #{length(drift.live)} live member(s) — " <>
          "joined (cannot vote): #{inspect(drift.joined)}, " <>
          "departed (can still vote): #{inspect(drift.departed)}"
      )

      emit_all(state, [{"electorate_drift_detected", payload}])
      run_hook(state.on_electorate_drift, :on_electorate_drift, payload)
      put_in(state.drift_seen[p.id], signature)
    end
  end

  defp log_unresolvable(%Pipeline{scope: %{descriptor: descriptor}} = p, reason)
       when is_map(descriptor) do
    if Electorate.misconfigured?(descriptor, reason) do
      Logger.warning(
        "[pipeline] cannot check electorate drift on #{p.id}: #{inspect(reason)} — " <>
          "the frozen roster still governs, but nothing is watching it for drift"
      )
    else
      Logger.debug("[pipeline] no electorate resolver for #{p.id} (#{inspect(reason)})")
    end
  end

  defp log_unresolvable(_p, _reason), do: :ok
  defp replay(nil), do: %{}

  defp replay(reader) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e ->
      {Map.get(e, :type), Map.get(e, :payload) || %{}, replay_at(Map.get(e, :at))}
    end)
    |> Pipeline.from_events()
  rescue
    e ->
      Logger.error(
        "[pipeline] replay from #{@stream} failed (starting without it): #{Exception.message(e)}"
      )

      %{}
  end

  defp replay_at(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp replay_at(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp replay_at(at), do: at

  defp maybe_persist(%{path: nil}), do: :ok
  defp maybe_persist(%{path: path, pipelines: pipelines}), do: persist(path, pipelines)

  defp load_from_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw) do
      (parsed["pipelines"] || [])
      |> Enum.map(&Pipeline.from_persisted/1)
      |> Map.new(&{&1.id, &1})
    else
      {:error, :enoent} ->
        Logger.warning("[pipeline] #{path} not found — starting empty")
        %{}

      {:error, reason} ->
        Logger.error("[pipeline] failed to parse #{path}: #{inspect(reason)}")
        %{}
    end
  end

  defp persist(path, pipelines) do
    persisted =
      pipelines
      |> Map.values()
      |> Enum.map(&Pipeline.to_persisted/1)
      |> Enum.reject(fn
        :unsupported -> true
        _ -> false
      end)

    skipped = map_size(pipelines) - length(persisted)

    if skipped > 0 do
      Logger.warning(
        "[pipeline] #{skipped} pipeline(s) with a {:fun, _} threshold skipped on persist (unsupported)"
      )
    end

    body = %{
      "version" => "1",
      "updated_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "pipelines" => persisted
    }

    case Jason.encode(body, pretty: true) do
      {:ok, json} ->
        tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"

        try do
          File.write!(tmp_path, json <> "\n")
          File.rename!(tmp_path, path)
        rescue
          e ->
            File.rm(tmp_path)
            Logger.error("[pipeline] atomic persist failed: #{Exception.message(e)}")
        end

      {:error, reason} ->
        Logger.error("[pipeline] JSON encode failed: #{inspect(reason)}")
    end
  end
end
