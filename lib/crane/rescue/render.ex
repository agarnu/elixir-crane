# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Render do
  @moduledoc """
  Renders a collected rescue dump into the plain-text document an operator or assistant reads.
  It takes an already-built dump map and does not read the node, the event store, or any other
  source. Each section is rendered as its own block, so a section that fails is replaced by a
  short note while the others still appear. Output bounds are applied here: long strings and
  lists are cut and marked, health bodies are shown only to a fixed depth, and the redaction
  placeholder in the header is filled in afterward.
  - document/2 joins all rendered blocks into the final text.
  - blocks/2 returns the named sections as name and text pairs.
  - stamp/2 replaces the redaction placeholder with a count.
  - yamlish/2 formats arbitrary terms as indented key and list text.
  - span/1 formats a number of seconds as a short duration.
  """

  @max_string 400
  @max_list 40
  @types_shown 30
  @health_depth 2
  @subject_lines 30
  @stamp "{{redactions}}"

  @spec document(map(), String.t() | nil) :: String.t()
  def document(dump, levers \\ nil) do
    dump |> blocks(levers) |> Enum.map_join("\n", &elem(&1, 1))
  end

  def marker_mentions, do: 1

  def stamp(text, redactions), do: String.replace(text, @stamp, Integer.to_string(redactions))

  @spec blocks(map(), String.t() | nil) :: [{atom(), String.t()}]
  def blocks(dump, levers \\ nil) do
    s = dump.sections

    [
      {:header, fn -> header(dump) end},
      {:findings, fn -> findings(dump) end},
      {:sections_read, fn -> sections_read(dump) end},
      {:container, fn -> section("container", s[:container]) end},
      {:health, fn -> health(s[:health]) end},
      {:store_summary, fn -> store_summary(s[:store]) end},
      {:supervision, fn -> supervision(s[:supervision]) end},
      {:runtime, fn -> section("runtime", s[:runtime]) end},
      {:levers, fn -> levers(levers) end},
      {:processes, fn -> section("processes", s[:processes]) end},
      {:introspection, fn -> introspection(s[:introspection]) end},
      {:crash_dump, fn -> section("crash_dump", s[:crash_dump]) end},
      {:store_events, fn -> store_events(s[:store]) end},
      {:legend, fn -> legend(dump) end}
    ]
    |> Enum.map(fn {name, make} -> {name, guarded(name, make)} end)
    |> Enum.reject(fn {_, text} -> text in [nil, ""] end)
  end

  defp guarded(name, make) do
    make.()
  rescue
    e -> "## #{name}\n\ncould not be rendered: #{Exception.message(e) |> String.slice(0, 300)}\n"
  end

  defp header(dump) do
    """
    # Rescue dump

    This is a diagnostic snapshot of a running service (an Elixir/OTP node with a
    Postgres event store that runs agent jobs against language-model backends). It was
    produced by the service's own rescue command, which only reads. If you are an
    assistant reading this: the operator wants to know what is wrong and what to check
    or run next. Rest every claim on a line of this document, say when the document is
    not enough, and suggest only read-only checks or the commands listed under
    "Recovery levers". Never ask for a secret; redacted values are marked [redacted].

    - generated: #{dump.generated_at}
    - reach: #{dump.reach} #{reach_note(dump.reach)}
    - worst finding: #{worst(dump.findings)}
    - payloads: #{dump.options.payloads} (event payload text; `none` prints no payload at all)
    - redactions applied to this document: #{@stamp}
    - profile: #{dump.profile_source}
    """
  end

  defp reach_note(:live), do: "(run inside the service node: all sections available)"
  defp reach_note(_), do: "(run outside the service node: node sections are skipped, not empty)"

  defp worst(findings) do
    case Crane.Rescue.Findings.status(findings) do
      :ok -> "none above info"
      other -> to_string(other)
    end
  end

  defp findings(%{findings: []} = dump) do
    not_read = for {name, %{status: st}} <- dump.sections, st != :ok, do: "#{name} (#{st})"

    """
    ## Findings

    No rule fired on the sections that were read.#{if not_read != [], do: " Not read: " <> Enum.join(not_read, ", ") <> ".", else: ""}
    This means the fixed checks found nothing, not that nothing is wrong.
    """
  end

  defp findings(%{findings: list}) do
    body =
      list
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {f, i} ->
        "#{i}. [#{f.severity |> to_string() |> String.upcase()}] #{f.id}: #{f.summary}\n   evidence: #{f.evidence}\n   next: #{f.next}"
      end)

    "## Findings\n\n#{body}\n"
  end

  defp sections_read(dump) do
    rows =
      Enum.map_join(dump.section_order, "\n", fn name ->
        case dump.sections[name] do
          %{status: :ok} -> "- #{name}: read"
          %{status: st, reason: reason} -> "- #{name}: #{st} (#{reason})"
        end
      end)

    "## Sections\n\n#{rows}\n"
  end

  defp section(_title, nil), do: nil
  defp section(title, %{status: :ok, data: data}), do: "## #{title}\n\n#{yamlish(data)}\n"
  defp section(title, %{status: st, reason: reason}), do: "## #{title}\n\n#{st}: #{reason}\n"

  defp health(%{status: :ok, data: %{body: %{} = body} = d}) do
    "## health\n\n#{yamlish(Map.put(d, :body, shallow(body, @health_depth)))}\n\nNested values below #{@health_depth} levels of the body are shown as their size only; the endpoint has them in full.\n"
  end

  defp health(other), do: section("health", other)

  defp shallow(map, 0) when is_map(map) and map_size(map) > 0, do: "{#{map_size(map)} keys}"
  defp shallow(list, 0) when is_list(list) and list != [], do: "[#{length(list)} entries]"

  defp shallow(map, depth) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, shallow(v, depth - 1)} end)

  defp shallow(list, depth) when is_list(list), do: Enum.map(list, &shallow(&1, depth - 1))
  defp shallow(other, _), do: other

  defp supervision(%{status: :ok, data: %{supervisors: sups} = d}) do
    rows =
      Enum.map_join(sups, "\n", fn
        %{unavailable: reason, supervisor: path} ->
          "- #{path}: DID NOT ANSWER (#{reason})"

        %{supervisor: path} = sup ->
          extra =
            [{"RESTARTING", sup.restarting}, {"not running", sup.not_running}]
            |> Enum.reject(fn {_, ids} -> ids == [] end)
            |> Enum.map_join("", fn {label, ids} -> "; #{label}: #{Enum.join(ids, ", ")}" end)

          "- #{path}: #{sup.running} of #{sup.children} children running#{extra}"
      end)

    """
    ## supervision

    Root #{d.root}, alive. `not running` is routine (a child that declined to start, or finished); `RESTARTING` is a child failing right now.

    #{rows}
    """
  end

  defp supervision(other), do: section("supervision", other)

  defp introspection(%{status: :ok, data: subjects}) when is_list(subjects) do
    body =
      Enum.map_join(subjects, "\n", fn subject ->
        title =
          "### #{subject[:name]}#{if subject[:summary], do: " (" <> to_string(subject[:summary]) <> ")", else: ""}"

        state =
          case subject do
            %{unavailable: reason} -> "did not answer: #{reason}"
            %{state: state} -> cap_lines(yamlish(state), @subject_lines)
            other -> cap_lines(yamlish(Map.drop(other, [:name, :summary])), @subject_lines)
          end

        title <> "\n\n" <> state <> "\n"
      end)

    """
    ## introspection

    #{length(subjects)} runtime subjects, each shown up to its first #{@subject_lines} lines.

    #{body}
    """
  end

  defp introspection(other), do: section("introspection", other)

  defp cap_lines(text, max) do
    lines = String.split(text, "\n")

    case Enum.split(lines, max) do
      {_, []} -> text
      {head, rest} -> Enum.join(head, "\n") <> "\n...(+#{length(rest)} more lines not shown)"
    end
  end

  defp store_summary(nil), do: nil

  defp store_summary(%{status: :ok, data: %{reachable: true, tail: _} = d}) do
    top = d |> Map.drop([:tail, :window, :errors, :open_jobs]) |> yamlish()

    """
    ## store

    #{top}

    #{window(d[:window])}
    #{open_jobs(d[:open_jobs])}
    #{errors(d[:errors])}
    """
  end

  defp store_summary(other), do: section("store", other)

  defp window(%{by_type: types} = w) do
    shown = Enum.take(types, @types_shown)
    rest = length(types) - length(shown)

    rows =
      Enum.map_join(shown, "\n", fn t ->
        "- #{t.type}: #{t.count} (last hour #{t.last_hour}, last 24 h #{t.last_24h}, newest #{t.last_at})"
      end)

    """
    ### Event counts

    Over the newest #{w.events_covered} events (asked for #{w.requested}), which span #{w.from} to #{w.to}; #{w.types} event types.
    A count of zero below this window's start is unknown, not zero.

    #{rows}#{if rest > 0, do: "\n- (#{rest} rarer types not shown)", else: ""}
    """
  end

  defp window(other), do: "### Event counts\n\n#{yamlish(other)}\n"

  defp open_jobs(%{jobs: jobs} = oj) do
    rows =
      Enum.map_join(jobs, "\n", fn j ->
        "- #{j.stream}: opened #{j.opened_at}, last event `#{j.last_event}` at #{j.last_at} (silent #{span(j.silent_s)}, #{j.events} events)"
      end)

    """
    ### Jobs opened and never closed

    #{oj.open_unclosed} of #{oj.opened} opened jobs have no closing event, among the newest #{oj.streams_scanned} `#{oj.prefix}` streams (scan limit #{oj.scan_limit}); #{oj.shown} shown, most recently active first.
    A job here is either still running, waiting on someone, or ended without its closing record.

    #{if rows == "", do: "(none)", else: rows}
    """
  end

  defp open_jobs(other), do: "### Jobs opened and never closed\n\n#{yamlish(other)}\n"

  defp exclude_note(%{exclude: ex}) when ex not in [nil, "^$"], do: " and not /#{ex}/"
  defp exclude_note(_), do: ""

  defp errors(%{samples: samples, pattern: pattern} = e) do
    """
    ### Newest error-like events

    Event types matching /#{pattern}/#{exclude_note(e)} in the same window, newest first (at most #{length(samples)} shown here; counts are in the table above).

    #{if samples == [], do: "(none in the window)", else: events(samples)}
    """
  end

  defp errors(other), do: "### Newest error-like events\n\n#{yamlish(other)}\n"

  defp store_events(%{status: :ok, data: %{tail: %{events: events} = t}}) do
    """
    ## store: newest events

    The last #{t.returned} events of the store (asked for #{t.requested}), newest first. Newest is #{span(t.last_event_age_s)} old.

    #{events(events)}
    """
  end

  defp store_events(_), do: nil

  defp events(list) do
    Enum.map_join(list, "\n", fn e ->
      data = if e.data in [nil, ""], do: "", else: "  " <> String.replace(e.data, "\n", " ")
      "- #{e.at}  #{e.type}  [#{e.stream}]#{data}"
    end)
  end

  @doc false
  def span(nil), do: "unknown"
  def span(s) when s < 120, do: "#{s} s"
  def span(s) when s < 7_200, do: "#{div(s, 60)} min"
  def span(s) when s < 172_800, do: "#{div(s, 3_600)} h"
  def span(s), do: "#{div(s, 86_400)} days"

  defp levers(nil), do: nil

  defp levers(text) do
    """
    ## Recovery levers

    These are commands this install already has. The rescue command does not run them;
    the operator does, through the doors that already guard them.

    #{String.trim(text)}
    """
  end

  defp legend(dump) do
    """
    ## Legend

    Bounds applied while collecting (a list at its bound may be incomplete): #{inspect(dump.bounds)}.
    Strings longer than #{@max_string} characters and lists longer than #{@max_list} entries are cut and marked where they are cut.
    """
  end

  @doc false
  def yamlish(term, indent \\ 0)

  def yamlish(map, indent) when is_map(map) and not is_struct(map) do
    if map_size(map) == 0 do
      pad(indent) <> "{}"
    else
      map
      |> Enum.sort_by(fn {k, _} -> key(k) end)
      |> Enum.map_join("\n", fn {k, v} -> entry(key(k), v, indent) end)
    end
  end

  def yamlish(list, indent) when is_list(list) do
    cond do
      list == [] ->
        pad(indent) <> "[]"

      Keyword.keyword?(list) ->
        Enum.map_join(list, "\n", fn {k, v} -> entry(key(k), v, indent) end)

      true ->
        {shown, rest} = Enum.split(list, @max_list)
        rows = Enum.map_join(shown, "\n", fn v -> item(v, indent) end)

        if rest == [],
          do: rows,
          else: rows <> "\n" <> pad(indent) <> "- ...(+#{length(rest)} more entries not shown)"
    end
  end

  def yamlish(other, indent), do: pad(indent) <> scalar(other)
  defp key(k) when is_binary(k), do: k
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k, limit: 10, printable_limit: 120)

  defp entry(key, value, indent) do
    if nested?(value),
      do: pad(indent) <> key <> ":\n" <> yamlish(value, indent + 2),
      else: pad(indent) <> key <> ": " <> scalar(value)
  end

  defp item(value, indent) do
    if nested?(value) do
      [first | rest] = value |> yamlish(indent + 2) |> String.split("\n")
      Enum.join([pad(indent) <> "- " <> String.trim_leading(first) | rest], "\n")
    else
      pad(indent) <> "- " <> scalar(value)
    end
  end

  defp nested?(v) when is_map(v) and not is_struct(v), do: map_size(v) > 0
  defp nested?(v) when is_list(v), do: v != [] and not printable_charlist?(v)
  defp nested?(_), do: false

  defp printable_charlist?(v), do: List.ascii_printable?(v)

  defp scalar(v) when is_binary(v) do
    v = if String.printable?(v), do: v, else: "[binary #{byte_size(v)}B]"
    v = String.replace(v, "\n", "\\n")
    len = String.length(v)

    if len > @max_string,
      do: String.slice(v, 0, @max_string) <> " ...(+#{len - @max_string} chars)",
      else: v
  end

  defp scalar(nil), do: "null"
  defp scalar(v) when is_atom(v) or is_number(v), do: to_string(v)
  defp scalar(%{} = m) when map_size(m) == 0, do: "{}"
  defp scalar([]), do: "[]"

  defp scalar(v) do
    v |> inspect(limit: 20, printable_limit: @max_string) |> scalar()
  end

  defp pad(n), do: String.duplicate(" ", n)
end
