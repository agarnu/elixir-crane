# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Evidence do
  @moduledoc """
  Builds the evidence bundle the auditor reads when reviewing a docket or a policy spec. The
  bundle is a numbered list of text items (E1, E2, ...) drawn from pending docket entries,
  governance pipelines, privileges, mandates, guard and budget status, and orchestrator state.
  Each section is collected in isolation, so a failing source appears inline as unavailable
  instead of aborting the bundle, and both individual items and the total size are clipped.
  The module also renders docket entries and overridden pipelines, labels each principal's
  authority class, and notes record ages relative to the audit.
  - bundle/3 selects the section set for a docket review, a policy spec, or a general review.
  - render_overridden/3 lists settled overrides, in full for recent ones and compactly for
    older ones.
  - authority_note/2 classes a principal as external, in-system, or unstamped.
  - moduledoc/1 returns a module's documentation for quotation as its specification.
  """

  alias Crane.Auditor.{Docket, Freeze, Scope}

  @max_item_chars 3_000
  @probe_lookup_cap 30
  @overridden_full_days 30
  @overridden_compact_cap 15
  @override_text_full 400
  @override_text_compact 160
  @max_total_chars 30_000
  @default_spec_modules [
    Crane.Orchestrator.Engine,
    Crane.Mandate.Privilege,
    Crane.Mandate.Gate,
    Crane.AuditGate,
    Crane.Governance.CascadeGuard,
    Crane.Governance.OverrideGuard
  ]

  @spec bundle(atom(), Scope.t(), keyword()) :: [map()]
  def bundle(kind, scope, opts \\ []) do
    items =
      case kind do
        :docket_review ->
          docket_items(Keyword.get(opts, :items)) ++ governance() ++ guards() ++ budgets()

        :policy_spec ->
          specs(Keyword.get(opts, :spec_modules, @default_spec_modules)) ++
            guards() ++ orchestrator()

        _ ->
          functioning() ++
            governance() ++ guards() ++ budgets() ++ orchestrator() ++ docket_items(nil)
      end

    (items ++ [membership(scope)] ++ on_file(kind))
    |> Enum.reject(&is_nil/1)
    |> Enum.with_index(1)
    |> Enum.map(fn {%{kind: k, text: t}, i} ->
      %{id: "E#{i}", kind: k, text: clip(t, @max_item_chars)}
    end)
    |> fit_total()
  end

  defp docket_items(ids) do
    items =
      case ids do
        list when is_list(list) and list != [] ->
          list |> Enum.map(&Docket.get/1) |> Enum.reject(&is_nil/1)

        _ ->
          Docket.pending()
      end

    case items do
      [] ->
        [%{kind: :docket, text: "Docket: no pending audited acts."}]

      items ->
        now = DateTime.utc_now()

        items
        |> Enum.with_index()
        |> Enum.map(fn {it, i} ->
          %{kind: :docket, text: render_docket_item(it, now, probe_lookup: i < @probe_lookup_cap)}
        end)
    end
  end

  defp governance do
    [
      safe(:governance, "Open governance pipelines", fn ->
        render_open(Crane.Governance.PipelineServer.list(), DateTime.utc_now())
      end),
      safe(
        :governance,
        "Overridden pipelines (settled; each line carries the override's own recorded reason)",
        fn ->
          render_overridden(Crane.Governance.PipelineServer.list(), DateTime.utc_now())
        end
      ),
      safe(:governance, "Recent pipeline overrides", fn ->
        Crane.EventLog.recent("governance:pipeline", 200)
        |> Enum.filter(&(Map.get(&1, :type) == "pipeline_overridden"))
        |> Enum.take(20)
        |> Enum.map_join("\n", &render_override_event(&1, DateTime.utc_now()))
      end),
      safe(:privileges, "Active privileges (standing grants)", fn ->
        Crane.Mandate.PrivilegeRegistry.list(status: :active)
        |> Enum.map_join(
          "\n",
          &"#{&1.id} holder=#{&1.holder} action=#{&1.action} audit=#{&1.audit} uses=#{&1.uses} kind=#{&1.kind}#{expected_rate_note(&1)}"
        )
      end),
      safe(
        :mandates,
        "Live mandates (active and unexpired; closed ones counted, not listed)",
        fn ->
          now = DateTime.utc_now()

          {live, closed} =
            Enum.split_with(Crane.Mandate.Registry.list(), &Crane.Mandate.live?(&1, now))

          closed_counts =
            closed
            |> Enum.frequencies_by(&if(&1.status == :active, do: :expired, else: &1.status))
            |> Enum.sort()
            |> Enum.map_join(" ", fn {status, n} -> "#{status}=#{n}" end)

          more =
            if length(live) > 15,
              do: "\n…and #{length(live) - 15} more live, not listed",
              else: ""

          "count=#{length(live)}\n" <>
            Enum.map_join(
              Enum.take(live, 15),
              "\n",
              &"#{&1.id} holder=#{&1.holder} action=#{&1.action} source=#{&1.source.type} expires_at=#{&1.expires_at}"
            ) <>
            more <>
            if(closed == [], do: "", else: "\nclosed, not standing authority: #{closed_counts}")
        end
      )
    ]
  end

  defp on_file(:policy_spec), do: []

  defp on_file(_kind) do
    [
      safe(
        :recommendations,
        "Earlier audit recommendations still open, and where each went",
        fn -> Crane.Improvement.AuditFollowup.evidence_lines() end
      )
    ]
  end

  defp guards do
    [
      guard_item(:override_guard, fn -> Crane.Governance.OverrideGuard.status() end),
      guard_item(:kill_guard, fn -> Crane.KillGuard.status() end),
      guard_item(:grant_guard, fn -> Crane.Governance.GrantGuard.status() end),
      safe(:guard, "CascadeGuard", fn ->
        inspect(Crane.Governance.CascadeGuard.status(), limit: 40)
      end),
      guard_item(:audit_gate, fn -> Crane.AuditGate.status() end),
      safe(:guard, "Auditor freeze", fn -> inspect(Freeze.status(), limit: 40) end)
    ]
  end

  defp budgets do
    [
      safe(
        :budget,
        "VendorBudget (global vendor-call breaker; counts are the current window's only; meters every vendor call, vendor_profile:route-admitted ones included)",
        fn -> inspect(Crane.VendorBudget.status(), limit: 30) end
      ),
      safe(:budget, "Auditor call reserve", fn ->
        inspect(Crane.Auditor.Budget.status(), limit: 30)
      end),
      safe(:budget, "CostLedger (dollar envelope)", fn ->
        inspect(Crane.CostLedger.status() |> Map.take([:mode, :spend, :envelopes, :api]),
          limit: 30
        )
      end)
    ]
  end

  defp functioning do
    [
      safe(:jobs, "Running jobs", fn ->
        running = Crane.JobQueue.running()
        "count=#{length(running)}"
      end),
      safe(:persistence, "Persistence health", fn ->
        inspect(Crane.PersistencePaths.summary(), limit: 40)
      end),
      safe(:actors, "Actor directory", fn ->
        actors = Crane.ExpertiseDirectoryServer.list_actors()
        by_status = Enum.frequencies_by(actors, & &1.status)
        agentic = Enum.count(actors, &(&1.agency_level >= 1))
        "actors=#{length(actors)} agentic=#{agentic} by_status=#{inspect(by_status)}"
      end)
    ]
  end

  defp orchestrator do
    [
      safe(:orchestrator, "Orchestrator: active plans", fn ->
        inspect(Crane.Orchestrator.Engine.list_active(), limit: 20)
      end),
      safe(:orchestrator, "Orchestrator: recent engine events", fn ->
        Crane.EventLog.recent("orchestrator:engine", 40)
        |> Enum.map_join("\n", fn e ->
          "#{Map.get(e, :at)} #{Map.get(e, :type)} #{inspect(Map.get(e, :payload), limit: 12, printable_limit: 160)}"
        end)
      end)
    ]
  end

  defp specs(modules) do
    Enum.map(modules, fn mod ->
      safe(:spec, "Documented specification of #{inspect(mod)}", fn -> moduledoc(mod) end)
    end)
  end

  @spec moduledoc(module()) :: String.t()
  def moduledoc(mod) do
    case Code.fetch_docs(mod) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} when is_binary(doc) -> doc
      {:docs_v1, _, _, _, :none, _, _} -> "(no moduledoc)"
      {:docs_v1, _, _, _, :hidden, _, _} -> "(moduledoc hidden)"
      {:error, reason} -> "(docs unavailable: #{inspect(reason)})"
      _ -> "(docs unavailable)"
    end
  end

  defp membership(scope) do
    safe(:scope, "Scope #{Scope.describe(scope)}: voters", fn ->
      members = Scope.members(scope)

      "voters=#{length(members)} required_to_call=#{Scope.required_signatories(length(members))} sample=#{inspect(Enum.take(members, 20))}"
    end)
  end

  @spec render_docket_item(map(), DateTime.t(), keyword()) :: String.t()
  def render_docket_item(it, now, opts \\ []) do
    "Docket item #{it.id} (#{it.kind}#{if it.emergency, do: ", EMERGENCY", else: ""}) at #{it.at}#{age(it.at, now)}: " <>
      "principal=#{it.principal} (#{authority_note(it.principal, it.payload || %{})}) " <>
      "action=#{it.action} instance=#{inspect(it.instance)} " <>
      "payload=#{inspect(it.payload, limit: 30, printable_limit: 600)}" <>
      if(Keyword.get(opts, :probe_lookup, true), do: probe_note(it.payload, opts), else: "")
  end

  defp probe_note(payload, opts) when is_map(payload) do
    job =
      Enum.find_value([:job, "job", :job_id, "job_id"], fn k ->
        case Map.get(payload, k) do
          v when is_binary(v) and v != "" -> v
          _ -> nil
        end
      end)

    probe? = Keyword.get(opts, :probe_fn, &Crane.Context.Provenance.probe?/1)

    if job && probe?.(job) do
      conv = Keyword.get(opts, :conversation_fn, &probe_conversation/1).(job)

      " job_scope=probe (conversation #{conversation_prefix(conv)}: test traffic enqueued from outside the system's own loops)"
    else
      ""
    end
  rescue
    e ->
      Crane.FailSoft.record("auditor_evidence.probe_note", e)
      ""
  catch
    :exit, reason ->
      Crane.FailSoft.record("auditor_evidence.probe_note", {:exit, reason})
      ""
  end

  defp probe_note(_, _), do: ""

  defp probe_conversation(job) do
    Crane.Context.Provenance.conversation_id(job) ||
      case Crane.Context.Provenance.asked_event(job) do
        %{"conversation_id" => c} when is_binary(c) -> c
        _ -> nil
      end
  end

  defp conversation_prefix(c) when is_binary(c) and c != "" do
    if String.length(c) > 24, do: String.slice(c, 0, 24) <> "…", else: c
  end

  defp conversation_prefix(_), do: "unknown"

  @spec render_pipeline(Crane.Governance.Pipeline.t(), DateTime.t()) :: String.t()
  def render_pipeline(p, now) do
    t = Crane.Governance.Pipeline.tally(p)

    "#{p.id} kind=#{p.kind} status=#{p.status} proposed_by=#{p.proposed_by} proposed_at=#{p.proposed_at}#{age(p.proposed_at, now)}" <>
      overridden_note(p) <>
      " assent=#{t.assent} dissent=#{t.dissent} subject=#{inspect(p.subject, limit: 20, printable_limit: 200)}"
  end

  @spec render_override_event(map(), DateTime.t()) :: String.t()
  def render_override_event(e, now) do
    payload = Map.get(e, :payload) || %{}
    authority = payload[:authority] || payload["authority"]

    "#{Map.get(e, :at)}#{age(Map.get(e, :at), now)} authority=#{authority} (#{authority_note(authority, payload)}) " <>
      "#{inspect(payload, limit: 20, printable_limit: 300)}"
  end

  @spec render_open([Crane.Governance.Pipeline.t()], DateTime.t()) :: String.t()
  def render_open(pipelines, now) do
    pipelines
    |> Enum.filter(&(&1.status == :open))
    |> Enum.take(25)
    |> Enum.map_join("\n", &render_pipeline(&1, now))
  end

  @spec render_overridden([Crane.Governance.Pipeline.t()], DateTime.t(), keyword()) :: String.t()
  def render_overridden(pipelines, now, opts \\ []) do
    rows =
      for %{status: :overridden} = p <- pipelines do
        payload = override_payload(p)
        {p, payload, payload_get(payload, :overridden_at)}
      end

    times =
      if Enum.any?(rows, fn {_, _, at} -> is_nil(at) end),
        do: Keyword.get_lazy(opts, :override_times, &stream_override_times/0),
        else: %{}

    rows =
      rows
      |> Enum.map(fn {p, payload, at} -> {p, payload, parse_at(at || Map.get(times, p.id))} end)
      |> Enum.sort_by(fn {_, _, at} -> if at, do: -DateTime.to_unix(at), else: 0 end)

    {recent, older} =
      Enum.split_with(rows, fn {_, _, at} ->
        at != nil and DateTime.diff(now, at, :second) <= @overridden_full_days * 86_400
      end)

    full =
      Enum.map(recent, fn {p, payload, at} ->
        render_pipeline(p, now) <>
          " overridden_at=#{DateTime.to_iso8601(at)}#{age(at, now)}" <>
          " reason=#{clip_marked(payload_get(payload, :reason), @override_text_full)}" <>
          " forced_outcome=#{clip_marked(payload_get(payload, :forced_outcome) || p.outcome, @override_text_full)}"
      end)

    compact =
      older
      |> Enum.take(@overridden_compact_cap)
      |> Enum.map(fn {p, payload, at} ->
        when_ =
          if at,
            do: "overridden_at=#{DateTime.to_iso8601(at)}#{age(at, now)}",
            else: "overridden_at=unrecorded"

        "#{p.id} kind=#{p.kind} #{when_} overridden_by=#{p.resolved_by} (#{authority_note(p.resolved_by, payload)}) " <>
          "reason=#{clip_marked(payload_get(payload, :reason), @override_text_compact)}"
      end)

    cut =
      if length(older) > @overridden_compact_cap,
        do: [
          "…and #{length(older) - @overridden_compact_cap} older overridden pipelines not listed"
        ],
        else: []

    header =
      if older == [],
        do: [],
        else: [
          "(overridden more than #{@overridden_full_days} days before this audit, one line each:)"
        ]

    case full ++ header ++ compact ++ cut do
      [] -> "none"
      lines -> Enum.join(lines, "\n")
    end
  end

  defp override_payload(p) do
    (p.events || [])
    |> Enum.filter(fn {type, _} -> type == "pipeline_overridden" end)
    |> List.last()
    |> case do
      {_, payload} when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp payload_get(payload, key), do: Map.get(payload, key) || Map.get(payload, to_string(key))

  defp stream_override_times do
    Crane.EventLog.recent("governance:pipeline", 2_000)
    |> Enum.filter(&(Map.get(&1, :type) == "pipeline_overridden"))
    |> Map.new(fn e -> {payload_get(Map.get(e, :payload) || %{}, :id), Map.get(e, :at)} end)
  rescue
    e ->
      Crane.FailSoft.record("auditor_evidence.stream_override_times", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("auditor_evidence.stream_override_times", {:exit, reason})
      %{}
  end

  defp parse_at(%DateTime{} = at), do: at
  defp parse_at(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp parse_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_at(_), do: nil

  @doc false
  def clip_marked(nil, _max), do: "(none recorded)"

  def clip_marked(text, max) do
    text = if is_binary(text), do: text, else: inspect(text, limit: 30, printable_limit: max)
    len = String.length(text)
    if len > max, do: String.slice(text, 0, max) <> "…[+#{len - max} chars]", else: text
  end

  @doc false
  def guard_label(:audit_gate, :observe),
    do:
      "AuditGate (admission holds; in mode :observe it records would_hold and holds nothing — not a failed hold: " <>
        "there is no global hold, the gate is the audit record, and " <>
        "the correlation-scoped cascade hold is separate and still holds)"

  def guard_label(:audit_gate, :enforce),
    do:
      "AuditGate (admission holds; in mode :enforce a non-exempt admission is HELD while an audit is active, and released on clear or at the audit's TTL)"

  def guard_label(:audit_gate, mode), do: "AuditGate (admission holds; mode #{inspect(mode)})"

  def guard_label(guard, mode) do
    base =
      case guard do
        :override_guard ->
          "OverrideGuard (pipeline overrides and authority bypasses, plus audited privilege uses: a use with an " <>
            "expected rate is judged per holder and grant against that rate (privilege_rate_exceeded_<window>), " <>
            "one without feeds the override bursts (3 in 1 h, 5 in 24 h)"

        :kill_guard ->
          "KillGuard (job kills"

        :grant_guard ->
          "GrantGuard (the orchestrator's micro-USD grants only, not privilege uses"
      end

    base <> mode_clause(mode) <> ")"
  end

  defp mode_clause(:observe),
    do: "; in mode :observe it would propose an escalation, proposes none"

  defp mode_clause(:enforce), do: "; in mode :enforce a trip proposes a real escalation"
  defp mode_clause(other), do: "; mode #{inspect(other)}"

  defp guard_item(guard, status_fun) do
    case (try do
            {:ok, status_fun.()}
          rescue
            e -> {:error, Exception.message(e)}
          catch
            :exit, r -> {:error, "process exit #{inspect(r, limit: 5)}"}
          end) do
      {:ok, status} ->
        mode = if is_map(status), do: Map.get(status, :mode), else: nil
        %{kind: :guard, text: "#{guard_label(guard, mode)}:\n#{inspect(status, limit: 40)}"}

      {:error, msg} ->
        %{kind: :guard, text: "#{guard_label(guard, :unknown)}:\n(unavailable: #{msg})"}
    end
  end

  defp expected_rate_note(p) do
    case Crane.Mandate.Privilege.expected_rate(p) do
      {terms, from} ->
        " expected_rate=" <>
          Enum.map_join(terms, ",", &"#{&1.max}/#{&1.window_s}s") <> " (#{from})"

      nil ->
        ""
    end
  rescue
    e ->
      Crane.FailSoft.record("auditor_evidence.expected_rate_note", e)
      ""
  end

  @doc false
  def authority_note(principal, payload) when is_map(payload) do
    cond do
      Crane.Mandate.AuthorityClass.external_record?(payload) ->
        "EXTERNAL authority, attested #{Crane.Mandate.AuthorityClass.label(payload)}: outside this committee's jurisdiction"

      Map.has_key?(payload, :authority_class) or Map.has_key?(payload, "authority_class") ->
        Crane.Mandate.AuthorityClass.label(payload)

      Crane.Mandate.AuthorityClass.external_name?(to_string(principal)) and job_scoped?(payload) ->
        "crane's own #{principal}-channel persona, an in-system actor (not #{principal} the external authority)"

      Crane.Mandate.AuthorityClass.external_name?(to_string(principal)) ->
        "external authority's name on an UNSTAMPED record (written before attestation stamping, or by a path that does not stamp): who acted is not proven either way"

      to_string(principal) in Crane.Mandate.AuthorityClass.in_system_governance() ->
        "in-system governance actor"

      true ->
        "in-system"
    end
  end

  def authority_note(principal, _), do: authority_note(principal, %{})

  defp job_scoped?(payload) do
    Enum.any?([:job, "job", :job_id, "job_id"], &(Map.get(payload, &1) not in [nil, ""]))
  end

  defp overridden_note(%{status: :overridden} = p) do
    payload =
      (p.events || [])
      |> Enum.filter(fn {type, _} -> type == "pipeline_overridden" end)
      |> List.last()
      |> case do
        {_, payload} when is_map(payload) -> payload
        _ -> %{}
      end

    " overridden_by=#{p.resolved_by} (#{authority_note(p.resolved_by, payload)})"
  end

  defp overridden_note(_), do: ""

  @doc false
  def age(at, now \\ DateTime.utc_now())

  def age(%DateTime{} = at, now) do
    days = div(DateTime.diff(now, at, :second), 86_400)
    if days >= 1, do: " (#{days} days before this audit)", else: " (within the last day)"
  end

  def age(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> age(dt, now)
      _ -> ""
    end
  end

  def age(_, _), do: ""

  defp safe(kind, title, fun) do
    text =
      try do
        case fun.() do
          "" -> "(empty)"
          s when is_binary(s) -> s
          other -> inspect(other)
        end
      rescue
        e -> "(unavailable: #{Exception.message(e)})"
      catch
        :exit, r -> "(unavailable: process exit #{inspect(r, limit: 5)})"
      end

    %{kind: kind, text: "#{title}:\n#{text}"}
  end

  defp clip(text, max) when byte_size(text) > max,
    do: binary_part(text, 0, max) <> " …[truncated]"

  defp clip(text, _max), do: text

  defp fit_total(items) do
    {kept, _} =
      Enum.reduce(items, {[], 0}, fn item, {acc, used} ->
        size = byte_size(item.text)

        cond do
          used + size <= @max_total_chars ->
            {[item | acc], used + size}

          used < @max_total_chars ->
            {[%{item | text: clip(item.text, @max_total_chars - used)} | acc], @max_total_chars}

          true ->
            {acc, used}
        end
      end)

    Enum.reverse(kept)
  end
end
