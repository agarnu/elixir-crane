# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.StandingReview do
  @moduledoc """
  Reviews standing privilege grants on a schedule and when a grant's use rate spikes. For each
  reviewable active standing grant it weighs use-rate windows, repeated instance values,
  completed purpose, and dormancy into a verdict of fits, flag, or derogate. Derogation is
  applied only in enforce mode and only for pipeline-sourced grants; other derogate verdicts
  are reduced to flag. Results go to the derogation event stream, and flagged grants notify
  the responsible party.

  - run/1 and tick/1 perform a review; tick/1 honors the configured interval.
  - review/3 builds the verdict for one privilege.
  - note_use/2 and note_use_at/3 record uses and can trigger a reactive review.
  - status/1 reports mode, last run, verdict counts, and reactive trips.
  """

  use GenServer

  use Crane.Introspectable,
    name: "standing_review",
    summary:
      "standing-grant review: weekly and on bursts; last run, verdicts (fits/flag/derogate), reactive trips",
    via: :status

  require Logger

  alias Crane.EventLog
  alias Crane.Governance.ReviewCadence
  alias Crane.Mandate.{Privilege, PrivilegeRegistry, StandingDerogation}

  @interval_s 7 * 86_400
  @default_terms [%{window_s: 3_600, max: 10}, %{window_s: 86_400, max: 30}]
  @severe_factor 3
  @repeat_max 5
  @dormant_days 30
  @operator_prefixes ~w(probe- mentor- propose-)
  @default_repeat_keys %{"evaluate" => "image"}
  @read_rows 5_000
  @marker "standing_review_ran"

  def interval_s, do: Application.get_env(:crane, :standing_review_interval_s, @interval_s)
  def default_terms, do: @default_terms
  def mode, do: Application.get_env(:crane, :standing_review_mode, :observe)

  @spec reviewable?(Privilege.t()) :: boolean()
  def reviewable?(%Privilege{} = p) do
    Privilege.active?(p) and p.kind == :standing and
      not Crane.Governance.Protected.principal?(p.holder)
  rescue
    _ -> false
  end

  @spec terms(Privilege.t()) :: {[map()], String.t()}
  def terms(%Privilege{} = p) do
    case Privilege.expected_rate(p) do
      {terms, from} -> {terms, from}
      nil -> {@default_terms, "review_default"}
    end
  end

  @spec origin(String.t() | nil) :: :operator | :organic
  def origin(conversation) when is_binary(conversation),
    do:
      if(Enum.any?(@operator_prefixes, &String.starts_with?(conversation, &1)),
        do: :operator,
        else: :organic
      )

  def origin(_), do: :organic

  @spec review(Privilege.t(), [map()], keyword()) :: map()
  def review(%Privilege{} = p, uses, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {terms, rate_from} = terms(p)

    findings =
      []
      |> purpose_finding(p, Keyword.get(opts, :purpose_status, :unknown))
      |> burst_findings(uses, terms, rate_from)
      |> repeat_finding(p, uses)
      |> dormant_finding(p, Keyword.get(opts, :last_use), now)
      |> Enum.reverse()

    proposed = findings |> Enum.map(& &1.severity) |> Enum.max_by(&rank/1, fn -> :fits end)
    reachable = orchestrator_reachable?(p)
    verdict = if proposed == :derogate and not reachable, do: :flag, else: proposed

    trigger =
      case Enum.find(findings, &(&1.severity == :derogate)) do
        nil ->
          nil

        f ->
          %{
            kind: f.trigger,
            detail: f.detail,
            evidence: Map.drop(f, [:severity, :trigger, :detail])
          }
      end

    %{
      privilege: p.id,
      holder: p.holder,
      action: p.action,
      source: to_string(p.source.type),
      trigger: Keyword.get(opts, :trigger, :periodic),
      uses: length(uses),
      organic: Enum.count(uses, &(&1.origin == :organic)),
      unknown_origin: Enum.count(uses, &(&1.origin == :unknown)),
      verdict: verdict,
      would_be: proposed,
      orchestrator_reachable: reachable,
      findings: findings,
      derogation_trigger: if(verdict == :derogate, do: trigger),
      note:
        if(proposed == :derogate and not reachable,
          do:
            "a #{p.source.type} grant: the orchestrator does not revoke it; the remedy is a derogation vote or the operator"
        )
    }
  end

  def orchestrator_reachable?(%Privilege{source: %{type: :pipeline}}), do: true
  def orchestrator_reachable?(_), do: false

  defp rank(:fits), do: 0
  defp rank(:flag), do: 1
  defp rank(:derogate), do: 2

  defp purpose_finding(acc, %Privilege{purpose: %{kind: k, ref: ref}}, :complete)
       when k != "role" do
    [
      %{
        finding: :purpose_complete,
        severity: :derogate,
        trigger: "purpose_complete",
        detail: "the #{k} #{ref} this grant serves is finished"
      }
      | acc
    ]
  end

  defp purpose_finding(acc, _p, _status), do: acc

  defp burst_findings(acc, uses, terms, rate_from) do
    Enum.reduce(terms, acc, fn %{window_s: w, max: max}, acc ->
      {peak, start} = peak_window(uses, w)

      if length(peak) > max do
        organic = Enum.count(peak, &(&1.origin == :organic))
        unknown = Enum.count(peak, &(&1.origin == :unknown))
        ours = length(peak) - organic - unknown
        severity = if organic > @severe_factor * max, do: :derogate, else: :flag

        [
          %{
            finding: :burst,
            severity: severity,
            trigger: "abuse",
            window_s: w,
            expected_max: max,
            rate_from: rate_from,
            peak: length(peak),
            organic: organic,
            operator_side: ours,
            unknown_origin: unknown,
            from: start && DateTime.to_iso8601(start),
            detail:
              "#{length(peak)} uses in #{div(w, 60)} min against an expected #{max} (#{rate_from}); " <>
                "#{organic} organic, #{ours} from operator-initiated probe/mentor sessions" <>
                if(unknown > 0,
                  do: ", #{unknown} whose origin could not be read (not counted as organic)",
                  else: ""
                )
          }
          | acc
        ]
      else
        acc
      end
    end)
  end

  defp peak_window([], _w), do: {[], nil}

  defp peak_window(uses, w) do
    sorted = Enum.sort_by(uses, & &1.at, DateTime)

    sorted
    |> Enum.map(fn u ->
      upto = DateTime.add(u.at, w, :second)

      {Enum.filter(
         sorted,
         &(DateTime.compare(&1.at, u.at) != :lt and DateTime.compare(&1.at, upto) == :lt)
       ), u.at}
    end)
    |> Enum.max_by(fn {us, _} -> length(us) end)
  end

  defp repeat_finding(acc, %Privilege{} = p, uses) do
    key = (p.repeat && p.repeat.key) || Map.get(@default_repeat_keys, p.action)

    if key do
      worst =
        uses
        |> Enum.filter(&(&1.origin == :organic))
        |> Enum.group_by(&Map.get(&1.instance || %{}, key))
        |> Enum.reject(fn {v, _} -> is_nil(v) end)
        |> Enum.map(fn {v, us} -> {v, elem(peak_window(us, 86_400), 0) |> length()} end)
        |> Enum.max_by(fn {_, n} -> n end, fn -> nil end)

      case worst do
        {v, n} when n > @repeat_max ->
          [
            %{
              finding: :repeat_instance,
              severity: :flag,
              trigger: "abuse",
              key: key,
              value: String.slice(to_string(v), 0, 160),
              count_24h: n,
              detail:
                "#{key}=#{String.slice(to_string(v), 0, 80)} used #{n} times in 24 h (> #{@repeat_max})"
            }
            | acc
          ]

        _ ->
          acc
      end
    else
      acc
    end
  end

  defp dormant_finding(acc, %Privilege{source: %{type: :seed}}, _last_use, _now), do: acc

  defp dormant_finding(acc, %Privilege{} = p, last_use, now) do
    granted = parse(p.granted_at)
    old_enough = is_nil(granted) or DateTime.diff(now, granted) >= @dormant_days * 86_400
    idle = is_nil(last_use) or DateTime.diff(now, last_use) >= @dormant_days * 86_400

    if old_enough and idle do
      [
        %{
          finding: :dormant,
          severity: :flag,
          trigger: "dormant",
          detail: "no use in #{@dormant_days}+ days"
        }
        | acc
      ]
    else
      acc
    end
  end

  @spec purpose_status(Privilege.t()) :: :complete | :open | :unknown
  def purpose_status(%Privilege{purpose: %{kind: "board_item", ref: ref}}) do
    case Crane.AddressBoard.get(ref) do
      %{"status" => s} -> if Crane.AddressBoard.terminal_status?(s), do: :complete, else: :open
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  def purpose_status(%Privilege{purpose: %{kind: "initiative", ref: ref}}) do
    case Crane.Initiatives.get(ref) do
      %{status: s} when s in [:completed, :abandoned] -> :complete
      %{status: _} -> :open
      {:ok, %{status: s}} when s in [:completed, :abandoned] -> :complete
      {:ok, %{status: _}} -> :open
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  def purpose_status(_), do: :unknown

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def note_use(server \\ __MODULE__, payload) when is_map(payload) do
    if is_atom(server) and is_nil(Process.whereis(server)),
      do: :ok,
      else: GenServer.cast(server, {:use, payload, DateTime.utc_now()})
  end

  def note_use_at(server, payload, %DateTime{} = at) when is_map(payload),
    do: GenServer.cast(server, {:use, payload, at})

  def run(server \\ __MODULE__), do: GenServer.call(server, :run, 60_000)

  def marker, do: @marker

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)

    cond do
      is_atom(server) and is_nil(Process.whereis(server)) ->
        %{examined: 0, ran: false, error: "the standing review is not running"}

      true ->
        case ReviewCadence.due(
               StandingDerogation.stream(),
               @marker,
               interval_s(),
               Keyword.take(opts, [:now, :fetch])
             ) do
          {:due, _last} ->
            %{examined: length(run(server)), ran: true}

          {:not_due, last} ->
            %{examined: 0, ran: false, last: DateTime.to_iso8601(last)}

          {:unreadable, reason} ->
            %{
              examined: 0,
              ran: false,
              error: "the review stream could not be read: " <> inspect(reason, limit: 5)
            }
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("standing_review.tick", e)
      %{examined: 0, ran: false, error: Exception.message(e)}
  catch
    :exit, reason ->
      Crane.FailSoft.record("standing_review.tick", {:exit, reason})
      %{examined: 0, ran: false, error: "exit: " <> inspect(reason, limit: 5)}
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    state = %{
      mode: Keyword.get(opts, :mode, mode()),
      interval_ms: Keyword.get(opts, :interval_s, interval_s()) * 1_000,
      privileges_fn:
        Keyword.get(opts, :privileges_fn, fn -> PrivilegeRegistry.list(status: :active) end),
      rows_fn: Keyword.get(opts, :rows_fn, &default_rows/0),
      origin_fn: Keyword.get(opts, :origin_fn),
      purpose_fn: Keyword.get(opts, :purpose_fn, &purpose_status/1),
      derogate_fn: Keyword.get(opts, :derogate_fn, &StandingDerogation.orchestrator_derogate/3),
      emitter: Keyword.get(opts, :emitter, &EventLog.append/3),
      notify_fn: Keyword.get(opts, :notify_fn, &notify_responsible/1),
      recent: %{},
      fired: %{},
      acted: %{},
      last_run: nil,
      last: %{}
    }

    if Keyword.get(opts, :schedule, false),
      do: Process.send_after(self(), :tick, state.interval_ms)

    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    {_, state} = periodic(state)
    Process.send_after(self(), :tick, state.interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(:run, _from, state) do
    {reviews, state} = periodic(state)
    {:reply, reviews, state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       mode: state.mode,
       interval_s: div(state.interval_ms, 1_000),
       last_run: state.last_run,
       verdicts: state.last |> Map.values() |> Enum.frequencies_by(& &1.verdict),
       reactive_fired: map_size(state.fired)
     }, state}
  end

  @impl true
  def handle_cast({:use, payload, at}, state) do
    payload = Map.new(payload, fn {k, v} -> {to_string(k), v} end)
    id = payload["id"]

    state =
      with true <- is_binary(id),
           %Privilege{} = p <- Enum.find(safe_list(state), &(&1.id == id)),
           true <- reviewable?(p) do
        u = %{
          at: at,
          instance: payload["instance"] || %{},
          job: payload["job"],
          origin: origin_for(state, payload["job"], :reactive)
        }

        {terms, _} = terms(p)
        keep = terms |> Enum.map(& &1.window_s) |> Enum.max()

        recent =
          [u | Map.get(state.recent, id, [])] |> Enum.filter(&(DateTime.diff(at, &1.at) < keep))

        state = put_in(state.recent[id], recent)

        crossed =
          Enum.find(terms, fn %{window_s: w, max: max} ->
            n = Enum.count(recent, &(DateTime.diff(at, &1.at) < w))
            last = Map.get(state.fired, {id, w})
            n > max and (is_nil(last) or DateTime.diff(at, last) >= w)
          end)

        if crossed do
          state = put_in(state.fired[{id, crossed.window_s}], at)

          review =
            review(p, recent,
              now: at,
              trigger: :reactive,
              purpose_status: state.purpose_fn.(p),
              last_use: at
            )

          state =
            case episode(Map.get(state.acted, id), review) do
              :nothing_new ->
                state

              {:new, filed} ->
                act(review, state)
                put_in(state.acted[id], filed)
            end

          put_in(state.last[id], review)
        else
          over? =
            Enum.any?(terms, fn %{window_s: w, max: max} ->
              Enum.count(recent, &(DateTime.diff(at, &1.at) < w)) > max
            end)

          if over?, do: state, else: %{state | acted: Map.delete(state.acted, id)}
        end
      else
        _ -> state
      end

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("standing_review.note_use", e)
      {:noreply, state}
  end

  defp periodic(state) do
    now = DateTime.utc_now()
    since = DateTime.add(now, -div(state.interval_ms, 1_000), :second)
    rows = state.rows_fn.()
    by_id = Enum.group_by(rows, & &1.id)

    reviews =
      state
      |> safe_list()
      |> Enum.filter(&reviewable?/1)
      |> Enum.map(fn p ->
        all = Map.get(by_id, p.id, [])
        in_window = for r <- all, DateTime.compare(r.at, since) != :lt, do: r

        origins =
          in_window
          |> Enum.reject(&Map.has_key?(&1, :origin))
          |> Enum.map(& &1.job)
          |> Enum.uniq()
          |> Map.new(&{&1, origin_for(state, &1, :periodic)})

        window =
          for r <- in_window, do: Map.put_new(r, :origin, Map.get(origins, r.job, :unknown))

        last_use = all |> Enum.map(& &1.at) |> Enum.max(DateTime, fn -> nil end)

        r =
          review(p, window,
            now: now,
            trigger: :periodic,
            purpose_status: state.purpose_fn.(p),
            last_use: last_use
          )

        act(r, state)
        r
      end)

    emit(state, @marker, %{
      since: DateTime.to_iso8601(since),
      reviewed: length(reviews),
      verdicts: reviews |> Enum.frequencies_by(&to_string(&1.verdict)),
      mode: to_string(state.mode)
    })

    {reviews,
     %{state | last_run: DateTime.to_iso8601(now), last: Map.new(reviews, &{&1.privilege, &1})}}
  end

  @spec episode(nil | map(), map()) :: :nothing_new | {:new, map()}
  def episode(filed, review) do
    kinds = MapSet.new(review.findings, &{&1.finding, Map.get(&1, :window_s)})
    rank = rank(review.would_be)
    filed = filed || %{kinds: MapSet.new(), rank: -1}

    if MapSet.subset?(kinds, filed.kinds) and rank <= filed.rank do
      :nothing_new
    else
      {:new, %{kinds: MapSet.union(kinds, filed.kinds), rank: max(rank, filed.rank)}}
    end
  end

  defp act(%{verdict: :fits} = r, state), do: emit(state, "standing_review_confirmed", summary(r))

  defp act(%{verdict: :flag} = r, state) do
    emit(state, "standing_review_flagged", summary(r))
    state.notify_fn.(r)
  end

  defp act(%{verdict: :derogate} = r, %{mode: :enforce} = state) do
    case state.derogate_fn.(r.privilege, r.derogation_trigger, []) do
      {:ok, res} ->
        emit(state, "standing_review_derogated", Map.put(summary(r), :result, inspect(res)))

      other ->
        emit(
          state,
          "standing_review_derogation_refused",
          Map.put(summary(r), :result, inspect(other, limit: 8))
        )
    end
  end

  defp act(%{verdict: :derogate} = r, state) do
    emit(state, "standing_review_would_derogate", summary(r))
    state.notify_fn.(r)
  end

  defp summary(r) do
    r
    |> Map.take([
      :privilege,
      :holder,
      :action,
      :source,
      :trigger,
      :uses,
      :organic,
      :unknown_origin,
      :verdict,
      :would_be,
      :note
    ])
    |> Map.put(:findings, Enum.map(r.findings, &Map.take(&1, [:finding, :severity, :detail])))
  end

  defp emit(state, type, payload) do
    state.emitter.(StandingDerogation.stream(), type, payload)
  rescue
    _ -> :ok
  end

  defp notify_responsible(r) do
    Crane.Attention.blocked(%{
      question:
        "Standing-grant review (#{r.trigger}): #{r.privilege} (#{r.holder} → #{r.action}) is #{r.verdict}" <>
          if(r.would_be != r.verdict, do: " (the finding alone would be #{r.would_be})", else: "") <>
          ". " <>
          Enum.map_join(r.findings, " ", & &1.detail) <> if(r.note, do: " " <> r.note, else: ""),
      context: %{privilege: r.privilege, holder: r.holder, action: r.action, verdict: r.verdict}
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_list(state) do
    state.privileges_fn.()
  rescue
    e ->
      Crane.FailSoft.record("standing_review.privileges", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("standing_review.privileges", {:exit, reason})
      []
  end

  defp default_rows do
    events = EventLog.recent(PrivilegeRegistry.stream(), @read_rows)

    if length(events) >= @read_rows,
      do:
        Logger.warning(
          "[standing-review] privilege stream read hit its #{@read_rows}-row cap: older uses not seen (dormancy may over-flag)"
        )

    for %{type: "privilege_used", payload: p} = e <- events,
        at = parse(e[:inserted_at] || e[:at]),
        not is_nil(at) do
      p = Map.new(p, fn {k, v} -> {to_string(k), v} end)
      %{id: p["id"], at: at, instance: p["instance"] || %{}, job: p["job"]}
    end
  rescue
    e ->
      Crane.FailSoft.record("standing_review.default_rows", e)
      []
  end

  defp default_origin(job, opts \\ [])

  defp default_origin(job, opts) when is_binary(job) and job != "" do
    case Crane.Context.Provenance.conversation_known(job, opts) do
      {:ok, conversation} -> origin(conversation)
      :unknown -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  defp default_origin(_job, _opts), do: :organic
  defp origin_for(%{origin_fn: f}, job, _path) when is_function(f, 1), do: f.(job)
  defp origin_for(_state, job, :reactive), do: default_origin(job, asked_fn: fn _job -> nil end)
  defp origin_for(_state, job, :periodic), do: default_origin(job)

  @spec origin_of_job(String.t() | nil, keyword()) :: :operator | :organic | :unknown
  def origin_of_job(job, opts \\ []), do: default_origin(job, opts)

  defp parse(%DateTime{} = t), do: t
  defp parse(%NaiveDateTime{} = t), do: DateTime.from_naive!(t, "Etc/UTC")

  defp parse(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp parse(_), do: nil
end
