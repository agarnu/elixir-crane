# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.RegistryGrounding do
  @moduledoc """
  Builds the capability and actor registry section that is added to a reply when a message
  asks which actor or tool holds a capability, whether an actor is routable, or what standing
  a named tool has. It reads the expertise directory at answer time, matches the capability,
  actor and tool names mentioned in the text, and renders one line per referenced name with
  its routing status and channel availability. Names that appear to be called but are not
  registered are reported as unknown rather than assumed absent, and a roster summary is added
  for list-style questions. If the lookup raises or exits, it logs a warning and returns no
  grounding.
  - query?/2 reports whether a message needs registry grounding
  - referents/2 finds capability, actor, tool and unknown names in a message
  - truth/2 renders the grounding lines as text
  - section/2 wraps that text with a fixed preamble
  """

  alias Crane.Discovery
  alias Crane.Discovery.Corpus
  alias Crane.ExpertiseDirectoryServer, as: EDS

  @default_max_rows 8
  @default_max_unknown 3
  @roster_max_names 40
  @desc_clip 100
  @caps_shown 5

  @preamble """
  CAPABILITY AND ACTOR REGISTRY — read directly from this crane instance's \
  expertise directory at answer time (no tools were needed; the system read \
  it for you). This is authoritative for WHO holds a capability, whether \
  they are routable, and what standing a named tool or actor has here. \
  Answer capability-holder, actor-status and tool-availability questions \
  from these lines verbatim. Each line is an independently-sourced record: \
  do NOT transfer a status stated for one entry onto another entry. These \
  lines cover ONLY the names mentioned in the message — do NOT report any \
  other capability, actor or tool as absent, unregistered or unavailable \
  because it is not listed here; if asked about something not covered \
  below, say it was not looked up in this exchange.
  """
  @registry_vocab_re ~r/
    \b(
      actors? | agents? | capabilit\w* | hold(?:s|er|ers|ing)? | registered | registry |
      director(?:y|ies) | delegat\w* | route[sd]? | routing | routable | staffed | unstaffed |
      shadow | status | standing | available | availability | tools? | specialis\w* | specializ\w* |
      who\s+(?:does|handles|is\s+responsible|owns|can) | which\s+(?:actor|agent|tool)
    )\b
  /ix
  @roster_re ~r/
    \b(
      (?:which|what|how\s+many|list(?:\s+the)?|show(?:\s+me)?(?:\s+the)?|name(?:\s+the)?|all(?:\s+the)?|any)\s+
        (?:registered\s+|active\s+|idle\s+|shadow\s+|agentic\s+|available\s+)?(?:actors|agents)\b |
      \bactors?\s+(?:are\s+|is\s+)?(?:currently\s+)?(?:registered|active|available|in\s+shadow|shadowed|idle) |
      \b(?:in|with)\s+shadow\s+status\b |
      \bshadow\s+actors?\b |
      \bactor\s+(?:roster|directory\s+listing|list)\b |
      \bagentic\s+actors?\b |
      \bactors?\s+registered\b
    )\b
  /ix
  @snake_re ~r/(?<![A-Za-z0-9_.\/])([a-z][a-z0-9]*(?:_[a-z0-9]+)+)(?![A-Za-z0-9_.\/])/
  @backtick_re ~r/`([A-Za-z][A-Za-z0-9_\-]{1,60})`/

  @type referents :: %{
          capabilities: [String.t()],
          actors: [String.t()],
          tools: [String.t()],
          unknown_names: [String.t()]
        }

  @spec preamble() :: String.t()
  def preamble, do: @preamble

  @spec query?(String.t(), keyword()) :: boolean()
  def query?(text, opts \\ []) when is_binary(text) do
    roster_query?(text) or referents(text, opts) != empty()
  rescue
    e -> degraded(:query, e)
  catch
    :exit, r -> degraded(:query, r)
  end

  @spec roster_query?(String.t()) :: boolean()
  def roster_query?(text) when is_binary(text), do: Regex.match?(@roster_re, text)

  @spec referents(String.t(), keyword()) :: referents()
  def referents(text, opts \\ []) when is_binary(text) do
    entries = Keyword.get(opts, :entries) || Corpus.entries()

    max_unknown =
      Keyword.get(
        opts,
        :max_unknown,
        config(:registry_grounding_max_unknown, @default_max_unknown)
      )

    capabilities = entries |> Enum.flat_map(& &1.capabilities) |> Enum.uniq()
    actors = entries |> Enum.filter(&(&1.kind == :actor)) |> Enum.map(& &1.id) |> Enum.uniq()
    tools = entries |> Enum.filter(&(&1.kind == :tool)) |> Enum.map(& &1.name) |> Enum.uniq()
    all_names = Enum.uniq(capabilities ++ actors ++ tools)
    table = patterns(all_names)

    name_shaped = name_shaped_tokens(text)
    strong_context? = name_shaped != [] or Regex.match?(@registry_vocab_re, text)

    matched_caps = match_names(capabilities, table, text, strong_context?)
    matched_actors = match_names(actors, table, text, strong_context?)
    matched_tools = match_names(tools, table, text, strong_context?)

    known = MapSet.new(Enum.map(all_names, &canonical/1))

    unknown =
      name_shaped
      |> Enum.reject(&MapSet.member?(known, canonical(&1)))
      |> Enum.filter(&claimed_as_callable?(&1, text))
      |> Enum.uniq()
      |> Enum.take(max_unknown)

    %{
      capabilities: matched_caps,
      actors: matched_actors,
      tools: matched_tools,
      unknown_names: unknown
    }
  end

  @spec truth(String.t(), keyword()) :: String.t() | nil
  def truth(text, opts \\ []) when is_binary(text) do
    entries = Keyword.get(opts, :entries) || Corpus.entries()
    channel = Keyword.get(opts, :channel)

    max_rows =
      Keyword.get(opts, :max_rows, config(:registry_grounding_max_rows, @default_max_rows))

    refs = referents(text, Keyword.put(opts, :entries, entries))

    rows =
      Enum.map(refs.capabilities, &capability_line(&1, entries, channel)) ++
        Enum.map(refs.actors, &actor_line(&1, entries)) ++
        Enum.map(refs.tools, &tool_line(&1, entries, channel))

    {shown, dropped} = Enum.split(rows, max_rows)

    unknown_lines = Enum.map(refs.unknown_names, &unknown_line/1)
    roster = if roster_query?(text), do: [roster_summary(entries)], else: []

    lines = Enum.map(shown ++ unknown_lines, &("  - " <> &1)) ++ roster

    more =
      case dropped do
        [] ->
          []

        _ ->
          [
            "  (#{length(dropped)} more named entries not shown — they were not looked up in this exchange)"
          ]
      end

    case lines ++ more do
      [] -> nil
      all -> Enum.join(all, "\n")
    end
  rescue
    e -> degraded(:truth, e)
  catch
    :exit, r -> degraded(:truth, r)
  end

  defp degraded(where, reason) do
    require Logger

    Logger.warning(
      "[registry_grounding] #{where} degraded to no-grounding: #{inspect(reason, limit: 5)} — " <>
        "capability/actor questions in this turn answered WITHOUT routing truth"
    )

    if where == :query, do: false, else: nil
  end

  @spec section(String.t(), keyword()) :: {:registry, String.t()} | nil
  def section(text, opts \\ []) when is_binary(text) do
    case truth(text, opts) do
      nil -> nil
      block -> {:registry, @preamble <> "\n" <> block}
    end
  end

  defp capability_line(cap, entries, channel) do
    providers = Enum.filter(entries, &(cap in &1.capabilities))
    actors = Enum.filter(providers, &(&1.kind == :actor))
    tools = Enum.filter(providers, &(&1.kind == :tool))

    routable = Enum.filter(actors, &acting?/1)
    parked = Enum.reject(actors, &acting?/1)

    routed =
      case safe_route(cap) do
        {_via, id} -> id
        _ -> nil
      end

    routable_sorted =
      Enum.sort_by(routable, fn a -> if(a.id == routed, do: 0, else: 1) end)

    parts =
      Enum.reject(
        [
          case routable_sorted do
            [] ->
              nil

            [one] ->
              "HELD by actor '#{one.id}' (status #{one.status} — ROUTABLE; delegate reaches it)"

            many ->
              "HELD by actors " <>
                Enum.map_join(many, ", ", &"'#{&1.id}' (status #{&1.status})") <>
                " — ROUTABLE; delegate reaches '#{hd(many).id}' first"
          end,
          case tools do
            [] ->
              nil

            _ ->
              "provided by TOOL " <>
                Enum.map_join(tools, ", ", &"'#{&1.name}' (#{tool_standing(&1, channel)})")
          end,
          case parked do
            [] ->
              nil

            _ ->
              prefix =
                if routable == [] and tools == [],
                  do: "no ACTIVE holder routes it today; declared by ",
                  else: "also declared by "

              prefix <>
                Enum.map_join(
                  parked,
                  ", ",
                  &"actor '#{&1.id}' (status #{&1.status} — unstaffed; delegate routing skips it)"
                )
          end
        ],
        &is_nil/1
      )

    case parts do
      [] -> "#{cap}: registered, but no current entry declares it"
      _ -> "#{cap}: " <> Enum.join(parts, ". ") <> "."
    end
  end

  defp actor_line(id, entries) do
    case Enum.find(entries, &(&1.kind == :actor and &1.id == id)) do
      nil ->
        "#{id}: ACTOR (no directory entry readable in this exchange)"

      a ->
        standing =
          if acting?(a),
            do: "status #{a.status} — ROUTABLE; delegate reaches it",
            else: "status #{a.status} — unstaffed; delegate routing skips it"

        caps =
          case a.capabilities do
            [] ->
              "declares no capabilities"

            cs ->
              shown = Enum.take(cs, @caps_shown)
              extra = length(cs) - length(shown)

              "declares #{Enum.join(shown, ", ")}" <>
                if(extra > 0, do: " (+#{extra} more)", else: "")
          end

        "#{id}: ACTOR, #{standing}; #{caps}."
    end
  end

  defp tool_line(name, entries, channel) do
    case Enum.find(entries, &(&1.kind == :tool and &1.name == name)) do
      nil -> "#{name}: TOOL (no catalog entry readable in this exchange)"
      t -> "#{name}: TOOL — #{tool_standing(t, channel)}. #{clip(t.description, @desc_clip)}"
    end
  end

  defp unknown_line(name),
    do:
      "#{name}: no tool or actor is registered under this exact name (names are unique; this is a fact about the registry, not about what the system can do)."

  defp roster_summary(entries) do
    actors = Enum.filter(entries, &(&1.kind == :actor))
    tools = Enum.count(entries, &(&1.kind == :tool))

    by_status =
      actors
      |> Enum.group_by(& &1.status)
      |> Enum.sort_by(fn {status, _} -> status_rank(status) end)

    groups =
      Enum.map_join(by_status, "; ", fn {status, as} ->
        ids = as |> Enum.map(& &1.id) |> Enum.sort()
        shown = Enum.take(ids, @roster_max_names)
        extra = length(ids) - length(shown)

        "#{status} (#{length(ids)}): #{Enum.join(shown, ", ")}" <>
          if(extra > 0, do: " (+#{extra} more)", else: "")
      end)

    "  Actor roster — #{length(actors)} actors registered (plus #{tools} tools): #{groups}. " <>
      "Only 'active' and 'idle' actors are routable; 'shadow' actors exist but are unstaffed."
  end

  defp tool_standing(entry, channel) do
    case Discovery.availability(entry, channel) do
      :available when is_nil(channel) ->
        "callable here"

      :available ->
        "callable on channel '#{channel}'"

      :mandate ->
        "not permitted on channel '#{channel}' without a mandate; request_mandate can open it"

      :denied ->
        "DENIED on channel '#{channel}'"

      other ->
        to_string(other)
    end
  rescue
    _ -> "standing not readable in this exchange"
  end

  defp acting?(%{status: s}), do: s in ["active", "idle"]

  defp safe_route(cap) do
    EDS.route(cap)
  rescue
    _ -> {:not_found}
  catch
    :exit, _ -> {:not_found}
  end

  defp status_rank("active"), do: 0
  defp status_rank("idle"), do: 1
  defp status_rank("spawning"), do: 2
  defp status_rank("shadow"), do: 3
  defp status_rank(_), do: 4

  defp clip(text, n) when is_binary(text) do
    t = String.trim(text)
    if String.length(t) > n, do: String.slice(t, 0, n - 1) <> "…", else: t
  end

  defp clip(_, _), do: ""

  defp match_names(names, table, text, strong_context?) do
    Enum.filter(names, fn name ->
      case Map.get(table, name) do
        nil -> false
        {:single_common, re} -> strong_context? and Regex.match?(re, text)
        {_kind, re} -> Regex.match?(re, text)
      end
    end)
  end

  defp patterns(names) do
    key = {__MODULE__, :patterns}

    case :persistent_term.get(key, nil) do
      {^names, table} ->
        table

      _ ->
        table = Map.new(names, &{&1, build_pattern(&1)})
        :persistent_term.put(key, {names, table})
        table
    end
  end

  defp build_pattern(name) do
    case name_tokens(name) do
      [] ->
        nil

      [single] ->
        re = Regex.compile!("(?<![a-z0-9])" <> Regex.escape(single) <> "(?![a-z0-9])", "i")
        kind = if common_word?(single, name), do: :single_common, else: :single
        {kind, re}

      tokens ->
        seps = if String.contains?(name, "."), do: "[\\s_\\-.]+", else: "[\\s_\\-]+"

        body =
          tokens
          |> Enum.map(&Regex.escape/1)
          |> Enum.join(seps)

        {:phrase, Regex.compile!("(?<![a-z0-9])" <> body <> "(?:s|es)?(?![a-z0-9])", "i")}
    end
  end

  defp common_word?(token, name) do
    name == token and Regex.match?(~r/^[a-z]+$/, token)
  end

  defp name_tokens(name) do
    name |> String.downcase() |> String.split(~r/[^a-z0-9]+/, trim: true)
  end

  defp canonical(name), do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")
  @call_frame_verbs ~w(call calls invoke invokes run runs execute executes use uses)
  @det "(?:the\\s+|a\\s+|an\\s+|that\\s+|this\\s+)?"

  defp claimed_as_callable?(name, text) do
    esc = Regex.escape(name)
    verbs = Enum.join(@call_frame_verbs, "|")

    Regex.match?(~r/`#{esc}`/i, text) or
      Regex.match?(~r/(?<![a-z0-9_])#{esc}\s*\(/i, text) or
      Regex.match?(~r/\b(?:#{verbs})\s+#{@det}#{esc}(?![a-z0-9_])/i, text) or
      Regex.match?(
        ~r/\b(?:does|do|is|are|was|were)\s+#{@det}#{esc}\s+(?:tool\s+|actor\s+)?(?:exist|exists|registered|available)/i,
        text
      ) or
      Regex.match?(~r/(?<![a-z0-9_])#{esc}\s+(?:tool|actor)\b/i, text)
  end

  defp name_shaped_tokens(text) do
    snake = Regex.scan(@snake_re, text) |> Enum.map(fn [_, t] -> t end)
    ticked = Regex.scan(@backtick_re, text) |> Enum.map(fn [_, t] -> t end)

    (snake ++ ticked)
    |> Enum.reject(&(String.length(&1) < 3))
    |> Enum.uniq()
  end

  defp empty, do: %{capabilities: [], actors: [], tools: [], unknown_names: []}

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
