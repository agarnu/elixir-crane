# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.FindCapability do
  @moduledoc """
  Tool that helps an agent find what it needs for a task. It resolves a capability name or a
  plain-language description to a registered tool, script, or actor. Name lookups go through
  the expertise directory first, then discovery ranks fuzzy matches. The result reports
  whether the capability was found, its candidates, and whether it is available on the
  caller's channel. Actor matches return the actor's soul.md guidance. Misses and discovery
  errors emit capability_gap telemetry.
  - execute/1 takes a capability string. The values '*', 'list', and 'list-all' list every
    registered tool and actor.
  - describe/0 defines the tool's name, capabilities, and params: capability, from_actor,
    branch, and have.
  - Results carry found, resolved_as, semantic, and searched fields, plus candidates and
    neighbors when nothing matches exactly.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:registry_read, :eventlog_append],
      note: "reads both registries and emits capability_gap/capability_denied telemetry"
    )
  end

  alias Crane.ContextBuffer
  alias Crane.Discovery
  alias Crane.EventLog
  alias Crane.ExpertiseDirectoryServer
  require Logger
  @capability_stream Crane.Needs.SpawnPolicy.capability_stream()

  @impl true
  def describe do
    %{
      name: "find_capability",
      capabilities: [
        "actor-discovery",
        "capability-lookup",
        "tool-discovery",
        "directory-search",
        "list-available-tools"
      ],
      description:
        "Find the tool or actor for a capability, from a name OR a plain-language description of " <>
          "what you need (e.g. 'send a file', 'read a file', 'jsonl-parsing'). Reports " <>
          "whether it exists, whether it is available on your channel, and its schema; for a " <>
          "vague query it returns the closest registered candidates. Returns an actor's soul.md " <>
          "guidance when the match is an actor. Pass capability='*' to list every registered " <>
          "tool and actor with its availability here. Use branch to read nightly/experimental " <>
          "versions of an actor's guidance.",
      params: [
        %{
          name: "capability",
          type: "string",
          required: true,
          description:
            "a tool name, actor id, capability keyword, or a short description of what you need to do; '*' lists everything",
          default: nil
        },
        %{
          name: "from_actor",
          type: "string",
          required: false,
          description: "your actor ID (checks your branch preferences and neighborhood)",
          default: nil
        },
        %{
          name: "branch",
          type: "string",
          required: false,
          description:
            "version branch: 'stable' (default), 'nightly', or a specific version name. Use 'list' to see available branches.",
          default: nil
        },
        %{
          name: "have",
          type: "string",
          required: false,
          description:
            "what you already hold, e.g. 'a URL' or 'a file and a query': entries needing more rank lower",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"capability" => listing} = params) when listing in ["*", "list", "list-all"] do
    {:ok, listing_result(params)}
  end

  def execute(%{"capability" => capability} = params) when is_binary(capability) do
    from = Map.get(params, "from_actor")
    branch = Map.get(params, "branch")
    opts = if from, do: [from: from], else: []

    case ExpertiseDirectoryServer.route(capability, opts) do
      {:connection, actor_id} ->
        return_soul(actor_id, :connection, from, branch, params)

      {:neighborhood, actor_id} ->
        return_soul(actor_id, :neighborhood, from, branch, params)

      {:directory, actor_id} ->
        return_soul(actor_id, :directory, from, branch, params)

      {:not_found} ->
        case ExpertiseDirectoryServer.record_holders(capability) do
          [%{id: record_id} | _] ->
            return_soul(record_id, :directory, from, branch, params)

          [] ->
            case ExpertiseDirectoryServer.get_soul(capability) do
              nil -> resolve_as_tool(capability, params)
              _soul -> return_soul(capability, :directory, from, branch, params)
            end
        end
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'capability'"}

  defp discover(query, params) do
    channel = channel_of(params)
    from = Map.get(params, "from_actor")
    branch = Map.get(params, "branch")
    observed = Crane.Discovery.Fit.observe(job_meta(params)[:goal])

    case Discovery.resolve(query,
           channel: channel,
           scripts: true,
           have: Map.get(params, "have"),
           observed: observed
         ) do
      {:confident, %{kind: :tool} = cand, how, meta} ->
        resolve_tool(cand.name, query, params, %{
          matched_via: how,
          similarity: cand.similarity,
          semantic: meta.semantic
        })

      {:confident, %{kind: :script} = cand, how, meta} ->
        resolve_script(cand, query, params, %{
          matched_via: how,
          similarity: cand.similarity,
          semantic: meta.semantic
        })

      {:confident, %{kind: :actor} = cand, how, meta} ->
        return_soul(cand.id, :discovery, from, branch, params)
        |> annotate_discovery(%{
          matched_via: how,
          similarity: cand.similarity,
          semantic: meta.semantic
        })

      {:candidates, cands, meta} ->
        cands = mark_actor_gates(cands, job_meta(params)[:actor_id])
        cands = mark_frame_grants(cands, channel, params)

        case promotable(cands) do
          nil ->
            emit_capability_telemetry(
              "capability_gap",
              query,
              params,
              %{
                resolution: :candidates,
                candidates: Enum.map(cands, & &1.name),
                semantic: meta.semantic
              }
            )

            {:ok,
             %{
               found: false,
               capability: query,
               resolved_as: :candidates,
               semantic: meta.semantic,
               searched: meta.searched,
               candidates: Enum.map(cands, &public_candidate/1),
               hint: candidates_hint(query, cands, meta, channel)
             }
             |> put_neighbors(list_neighbors(cands, channel))
             |> with_need(query, params)}

          cand ->
            resolve_tool(
              cand.name,
              query,
              params,
              %{
                matched_via: :similarity,
                similarity: cand.similarity,
                semantic: meta.semantic,
                also_matched:
                  cands
                  |> Enum.reject(&(&1.name == cand.name))
                  |> Enum.map(&public_candidate/1)
              }
            )
        end

      {:nothing, meta} ->
        emit_capability_telemetry(
          "capability_gap",
          query,
          params,
          %{resolution: :nothing, candidates: [], semantic: meta.semantic}
        )

        {:ok,
         %{
           found: false,
           capability: query,
           resolved_as: :nothing,
           semantic: meta.semantic,
           searched: meta.searched,
           hint: nothing_hint(query, meta)
         }
         |> with_need(query, params)}
    end
  rescue
    e ->
      Logger.warning(
        "[find_capability] discovery failed for #{inspect(query)}: #{Exception.message(e)}"
      )

      emit_capability_telemetry("capability_gap", query, params, %{resolution: :error})

      {:ok,
       %{
         found: false,
         capability: query,
         resolved_as: :nothing,
         hint:
           "No actor or tool is registered under the name '#{query}', and the discovery " <>
             "search could not run. Rephrase once with what the capability does, or call " <>
             "find_capability with '*' to list everything registered."
       }}
  end

  @default_promote 0.65

  @doc false
  @spec promotable([map()]) :: map() | nil
  def promotable(cands, floor \\ nil) do
    floor =
      floor ||
        Application.get_env(:crane, :discovery_available_promote_similarity, @default_promote)

    cands
    |> Enum.filter(fn c ->
      c.kind == :tool and c.availability == :available and is_number(c.similarity) and
        c.similarity >= floor and not match?(%{fit: {:short, _}}, c)
    end)
    |> Enum.max_by(& &1.similarity, fn -> nil end)
  end

  def promote_similarity,
    do: Application.get_env(:crane, :discovery_available_promote_similarity, @default_promote)

  defp public_candidate(c) do
    %{
      name: c.name,
      kind: c.kind,
      availability: c.availability,
      similarity: c.similarity,
      matched: c.matched ++ c.exact,
      description: truncate(c.description, 160),
      capabilities: Enum.take(c.capabilities, 6)
    }
    |> put_interface(c)
    |> then(fn m ->
      if is_map(c[:actor_gate]),
        do: Map.merge(m, %{actor_enabled: false, enabled_actors: c.actor_gate.enabled}),
        else: m
    end)
  end

  @spec mark_actor_gates([map()], String.t() | nil) :: [map()]
  def mark_actor_gates(cands, actor_id) when is_list(cands) do
    Enum.map(cands, fn
      %{kind: :tool, availability: :available, name: name} = c ->
        case Crane.Tool.ActorGate.refusal(name, actor_id) do
          %{enabled: enabled} -> Map.put(c, :actor_gate, %{enabled: enabled})
          _ -> c
        end

      c ->
        c
    end)
  rescue
    e ->
      Crane.FailSoft.record("find_capability.mark_actor_gates", e)
      cands
  end

  def mark_actor_gates(cands, _), do: cands

  defp actor_gated?(c), do: is_map(Map.get(c, :actor_gate))

  defp put_interface(map, c) do
    map
    |> then(fn m -> if is_nil(Map.get(c, :needs)), do: m, else: Map.put(m, :needs, c.needs) end)
    |> then(fn m -> if is_nil(Map.get(c, :gives)), do: m, else: Map.put(m, :gives, c.gives) end)
    |> then(fn m ->
      if Map.get(c, :fit, :unknown) == :unknown, do: m, else: Map.put(m, :fit, fit_word(c.fit))
    end)
  end

  defp fit_word(:fits), do: :fits
  defp fit_word({:short, short}), do: %{short: short}

  defp annotate_discovery({:ok, result}, extra), do: {:ok, Map.merge(result, extra)}
  defp annotate_discovery(other, _extra), do: other

  defp annotate_routability(result, actor_id, soul, params) do
    status = Map.get(soul || %{}, :status, "offline")

    cond do
      status in ["active", "idle"] and non_agent_record?(soul) ->
        type = to_string(Map.get(soul, :type) || Map.get(soul, "type") || "record")

        result
        |> Map.put(:routable, false)
        |> Map.put(:status, status)
        |> Map.put(:invocable, false)
        |> Map.put(
          :routing_note,
          "'#{actor_id}' is #{String.upcase(status)}, but it is a #{type} record, not an agent " <>
            "and not a tool (agency_level 0, no runnable module): it cannot be called as a tool, " <>
            "a delegation naming it is refused, and none of its capabilities is a service you " <>
            "can request from it — they describe what the system does internally. Use a " <>
            "registered tool or an agent that declares the capability, or do the work yourself."
        )

      status in ["active", "idle"] ->
        result
        |> Map.put(:routable, true)
        |> Map.put(:status, status)
        |> Map.put(
          :routing_note,
          "'#{actor_id}' is #{String.upcase(status)} and ROUTABLE: delegate and evaluate reach it " <>
            "now, and saying that this actor is inactive, unstaffed or unavailable would be wrong."
        )

      status == "shadow" ->
        meta = job_meta(params)

        ctx = [
          capability: Map.get(params, "capability") || actor_id,
          from_actor: meta[:actor_id] || Map.get(params, "from_actor"),
          channel: meta[:channel],
          job_id: meta[:job_id],
          parent_job: meta[:parent_job],
          seam: :find_capability,
          lookup_only: true
        ]

        staffing =
          Crane.Needs.reached_shadow(
            [%{id: actor_id, status: status, module: Map.get(soul || %{}, :module)}],
            ctx
          )

        result
        |> Map.put(:routable, false)
        |> Map.put(:status, status)
        |> Map.put(
          :routing_note,
          "'#{actor_id}' EXISTS and declares these capabilities, but its status is 'shadow' — " <>
            "the capability is UNSTAFFED: delegate/evaluate routing skips it, a delegate or " <>
            "evaluate call naming this capability will be refused, and saying that this actor " <>
            "performs the work would be wrong. " <>
            String.trim(staffing.line) <>
            if(staffing.line == "", do: "", else: " ") <>
            "Even once admitted it serves the NEXT request, not this one. For this job: " <>
            Crane.Needs.escalate_sentence(ctx)
        )

      true ->
        result
        |> Map.put(:routable, false)
        |> Map.put(:status, status)
        |> Map.put(
          :routing_note,
          "'#{actor_id}' EXISTS and declares these capabilities, but its status is " <>
            "'#{status}', which delegate/evaluate routing skips — a delegate or evaluate " <>
            "call naming this capability will be refused, and saying that this actor " <>
            "performs the work would be wrong. Treat the capability as UNSTAFFED: report " <>
            "it as unavailable, or use report_gap, rather than routing to this id."
        )
    end
  rescue
    _ ->
      result
      |> Map.put(:routable, false)
      |> Map.put(:status, Map.get(soul || %{}, :status, "offline"))
  end

  defp non_agent_record?(soul) when is_map(soul) do
    agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0
    agency == 0 and not ExpertiseDirectoryServer.executable_module?(soul_module(soul))
  end

  defp non_agent_record?(_), do: false

  defp soul_module(soul) do
    case Map.get(soul, :module) || Map.get(soul, "module") do
      m when is_atom(m) -> m
      m when is_binary(m) and m != "" -> Module.concat([m])
      _ -> nil
    end
  end

  defp annotate_tool_actor_standing(result, actor_id, soul, params) do
    if is_nil(Map.get(soul || %{}, :module)) or
         not ExpertiseDirectoryServer.tool_registered?(actor_id) do
      result
    else
      tool = String.replace(actor_id, "-", "_")
      channel = channel_of(params)

      if denied_here?(channel, tool, params) do
        emit_capability_telemetry(
          "capability_denied",
          Map.get(params, "capability") || actor_id,
          params,
          %{
            tool: tool,
            via: :tool_actor_soul
          }
        )

        result
        |> Map.merge(%{
          tool: tool,
          tool_available: false,
          channel: channel,
          description: tool_description(tool)
        })
        |> Map.put(
          :routing_note,
          "'#{actor_id}' is a registered TOOL ('#{tool}'), and it is NOT permitted on channel " <>
            "'#{channel}'. The guidance above is its documentation, not permission to use it; " <>
            "'description' says what it does, and a mandate would unlock that and nothing more. " <>
            permanence_hint(channel) <>
            permitted_tools_hint(channel) <>
            remedy_hint(channel, tool, job_meta(params)[:actor_id])
        )
      else
        gate = Crane.Tool.ActorGate.hint(tool, job_meta(params)[:actor_id])

        result
        |> Map.merge(%{
          tool: tool,
          tool_available: true,
          actor_enabled: gate == "",
          channel: channel,
          schema: tool_schema(tool)
        })
        |> Map.put(
          :routing_note,
          "'#{actor_id}' is a registered TOOL ('#{tool}') and you CAN call it here: invoke " <>
            "'#{tool}' directly with the params in 'schema'. Do not delegate to it and do not " <>
            "call find_capability for it again." <> gate
        )
      end
    end
  rescue
    _ -> result
  end

  defp listing_result(params) do
    channel = channel_of(params)
    %{tools: tools, actors: actors} = Discovery.list(channel: channel)

    groups = Enum.group_by(tools, & &1.availability)

    line = fn c -> "#{c.name} — #{truncate(c.description, 90)}" end

    section = fn title, cs ->
      if cs == [], do: nil, else: title <> "\n" <> Enum.map_join(cs, "\n", &("  - " <> line.(&1)))
    end

    channel_label =
      if channel, do: "channel '#{channel}'", else: "this (internal, ungated) context"

    text =
      [
        section.("TOOLS you can call on #{channel_label}:", Map.get(groups, :available, [])),
        section.(
          "TOOLS registered but NOT statically permitted here — a mandate could open one (request_mandate):",
          Map.get(groups, :mandate, [])
        ),
        section.(
          "TOOLS registered but DENIED here — permanent, do not retry or delegate around them:",
          Map.get(groups, :denied, [])
        ),
        section.(
          "ACTORS you can delegate to (a sub-job inherits this channel's gates):",
          Enum.filter(actors, &(&1.availability == :delegate))
        ),
        section.(
          "ACTORS registered but not currently active:",
          Enum.filter(actors, &(&1.availability == :inactive))
        )
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    %{
      found: false,
      capability: "*",
      resolved_as: :listing,
      channel: channel,
      counts: %{tools: length(tools), actors: length(actors)},
      tools: Enum.map(tools, &%{name: &1.name, availability: &1.availability}),
      actors:
        Enum.map(
          actors,
          &%{
            id: &1.id,
            availability: &1.availability,
            capabilities: Enum.take(&1.capabilities, 4)
          }
        ),
      hint:
        "This is the COMPLETE registry (#{length(tools)} tools, #{length(actors)} actors) with " <>
          "each entry's standing here. Call a permitted tool directly, or call find_capability " <>
          "with its exact name for the full schema. Do not call find_capability with '*' again " <>
          "in this job.\n\n" <> text
    }
  end

  @doc false
  def candidates_hint(query, cands, meta, channel) do
    lines =
      cands
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {c, i} ->
        "  #{i}. #{c.name} (#{standing(c, channel)}) — #{candidate_text(c)}" <>
          interface_text(c) <>
          if(c.similarity, do: " [similarity #{c.similarity}]", else: "")
      end)

    layer =
      if meta.semantic,
        do: "Searched by name, capability, tag and description, with semantic matching ON.",
        else:
          "Searched by name, capability, tag and description; semantic matching was OFF " <>
            "(embedding model not available), so a differently-worded capability could still " <>
            "exist — rephrasing is more likely to help than repeating."

    feedable = Enum.reject(cands, &match?(%{fit: {:short, _}}, &1))

    callable =
      Enum.filter(
        feedable,
        &(&1.kind == :tool and &1.availability == :available and not actor_gated?(&1))
      )

    delegable = Enum.filter(feedable, &(&1.kind == :actor and &1.availability == :delegate))
    reachable = callable ++ delegable
    unlisted = list_neighbors(cands, channel)

    neighbors =
      case unlisted do
        [] -> ""
        ns -> "\n" <> neighbor_hint(ns, channel, :fallback)
      end

    route_when_none =
      cond do
        unlisted != [] ->
          "the NEIGHBOUR named above"

        match?([%{kind: :tool, availability: :mandate} | _], cands) ->
          hd(cands).name

        cands != [] ->
          case mandate_neighbors([hd(cands).name], channel) do
            [] -> nil
            ns -> Enum.map_join(ns, " or ", & &1.name)
          end

        true ->
          nil
      end

    lead =
      case reachable do
        [] ->
          "Nothing is registered under the exact name '#{query}'. These registered entries are " <>
            "the closest match to what you asked for, best first:"

        _ ->
          "No entry is registered under the exact name '#{query}', but #{length(reachable)} of the " <>
            "entries below #{reachable_phrase(callable, delegable)} — `found: false` above only " <>
            "means no actor soul guidance is included, NOT that the capability is missing. " <>
            "Closest matches, best first:"
      end

    records =
      "Each entry above is an independently-sourced record: a status stated on one line " <>
        "(e.g. 'not currently active', 'shadow') belongs to THAT entry only — never transfer " <>
        "it to another entry, and never report an entry as inactive or unavailable unless its " <>
        "own line says so."

    gated =
      case Enum.filter(cands, &(actor_gated?(&1) and &1.actor_gate.enabled != [])) do
        [] ->
          ""

        gs ->
          Enum.map_join(gs, "", fn c ->
            "If #{c.name} is what does it, this job cannot call it itself: delegate with `actor_id` set to " <>
              Enum.join(c.actor_gate.enabled, " or ") <> ". "
          end)
      end

    closing =
      case reachable do
        [] ->
          "If one of these does what you need, call it directly — if it is a tool, its schema is " <>
            "returned by find_capability with its exact name; if it is an actor, delegate to it. If " <>
            "an entry is marked DENIED here, that is permanent on this channel: do not retry or " <>
            "delegate around it. If none of these fits: no registered capability matched '#{query}' — " <>
            "that is a fact about the registry, not about what this system can do. If the request was " <>
            "ambiguous, ask the sender ONE clarifying question (via done); otherwise tell the sender " <>
            "that nothing is registered under that name. Do not repeat this same query." <>
            if(gated == "", do: "", else: " " <> String.trim(gated))

        _ ->
          "If an entry is marked DENIED here, that is permanent on this channel: do not retry or " <>
            "delegate around it. Do not repeat this same query. " <>
            gated <>
            choose_line(cands, meta, route_when_none) <>
            "Use the one that does it: #{next_call(callable, delegable)}"
      end

    lead <> "\n#{lines}#{neighbors}\n#{layer} #{records} " <> closing
  end

  defp candidate_text(%{kind: :actor, description: d} = c) when d in [nil, ""] do
    case c.capabilities do
      [] -> "(no description)"
      caps -> "declares " <> Enum.join(Enum.take(caps, 4), ", ")
    end
  end

  defp candidate_text(c), do: truncate(c.description, 110)

  defp interface_text(c) do
    iface =
      case Crane.Discovery.Fit.render(Map.get(c, :needs), Map.get(c, :gives)) do
        nil -> ""
        "" -> ""
        text -> " [#{text}]"
      end

    short =
      case Map.get(c, :fit) do
        {:short, s} -> " [NOT with the inputs in view: #{Crane.Discovery.Fit.render_short(s)}]"
        _ -> ""
      end

    iface <> short
  end

  defp choose_line(cands, meta, route_when_none) do
    best = cands |> Enum.map(& &1.similarity) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

    guess =
      cond do
        meta.semantic and is_number(best) ->
          "None of these is a confident match (best similarity #{best}; a clear match scores " <>
            "#{Discovery.confident_similarity()} or more), so the order is a guess. "

        meta.semantic ->
          "None of these is a confident match, so the order is a guess. "

        true ->
          "The order is by shared words only. "
      end

    none =
      case route_when_none do
        nil ->
          "If none of them does what was asked, do not force one onto the request: say that no " <>
            "registered entry does it — a fact about the registry. "

        route ->
          "If none of them does what was asked, do not force one onto the request: #{route} " <>
            "(#{if String.starts_with?(route, "the NEIGHBOUR"), do: "", else: "above; "}it needs a mandate here, " <>
            "and request_mandate can open it) is the route for it. "
      end

    guess <>
      "Choose by what each line says the entry DOES and NEEDS, not by its position. " <> none
  end

  defp reachable_phrase(callable, []),
    do:
      "(#{names(callable)}) ARE registered and you CAN call #{plural(callable, "it", "them")} here"

  defp reachable_phrase([], delegable),
    do:
      "(#{names(delegable)}) ARE registered, ACTIVE actors and you CAN delegate to " <>
        "#{plural(delegable, "it", "them")} here"

  defp reachable_phrase(callable, delegable),
    do:
      "ARE registered and reachable here: you CAN call #{names(callable)}, and you CAN " <>
        "delegate to the ACTIVE actor#{plural(delegable, "", "s")} #{names(delegable)}"

  defp next_call(callable, []),
    do:
      "call #{names(callable)} directly (find_capability with the exact name returns the schema)."

  defp next_call([], delegable),
    do:
      "delegate to #{names(delegable)} — #{plural(delegable, "it is", "they are")} active and routable."

  defp next_call(callable, delegable),
    do:
      "call #{names(callable)} directly, or delegate to #{names(delegable)} — " <>
        "#{plural(delegable, "it is", "they are")} active and routable."

  defp names(cands), do: Enum.map_join(cands, ", ", & &1.name)
  defp plural([_], one, _many), do: one
  defp plural(_, _one, many), do: many

  defp nearest_names(query) do
    names = Crane.Naming.ToolNames.candidates() ++ Crane.Naming.Actors.candidates()

    case Crane.Naming.near(query, names, kind: :generic, k: 3) do
      [] -> ""
      near -> "Closest registered names: " <> Crane.Naming.summary(near) <> ". "
    end
  rescue
    e ->
      Crane.FailSoft.record("find_capability.nearest_names", e)
      ""
  end

  defp nothing_hint(query, meta) do
    layer =
      if meta.semantic,
        do: "with semantic matching ON",
        else:
          "by lexical match only — the embedding model was not available, so a differently-worded entry could still exist"

    "No registered tool or actor matched '#{query}' by name, capability, tag or description " <>
      "(searched #{meta.searched.tools} tools, #{meta.searched.actors} actors" <>
      ", #{layer}). " <>
      nearest_names(query) <>
      "This means the capability is probably not registered in crane — it is NOT proof that " <>
      "it cannot exist or be built. Do not repeat this query. Choose ONE next step: rephrase " <>
      "once using what the capability does (a verb and an object, e.g. 'convert text to " <>
      "speech'); or call find_capability with '*' to see everything registered; or, if the " <>
      "request was ambiguous, ask the sender one clarifying question via done; or call done " <>
      "and tell the sender that no registered capability matched '#{query}' — a fact about the " <>
      "registry, not about what this system can do."
  end

  defp standing(%{kind: :actor, availability: :delegate} = c, _),
    do: "actor — #{Map.get(c, :status, "active")}, ROUTABLE: delegate to it"

  defp standing(%{kind: :actor} = c, _),
    do:
      "actor — status #{Map.get(c, :status, "unknown")}, not currently active: delegate routing skips it"

  defp standing(%{kind: :script, availability: :available, name: "script:" <> on}, _),
    do: "PUBLISHED SCRIPT — run it with run_script name=#{on |> String.split("/") |> List.last()}"

  defp standing(%{kind: :script} = c, channel),
    do:
      "PUBLISHED SCRIPT — but run_script, which runs it, is " <>
        tool_standing_words(c.availability, channel)

  defp standing(%{availability: :available, actor_gate: %{enabled: enabled}}, channel) do
    here = if channel, do: "permitted on channel '#{channel}'", else: "permitted here"

    case enabled do
      [] ->
        "tool — #{here}, but NOT to this job: it keeps its own actor list and no actor is enabled for it on this node"

      list ->
        "tool — #{here}, but NOT to this job: it runs only under the actors on its own list (enabled: #{Enum.join(list, ", ")}); " <>
          "to have it done, delegate with `actor_id` set to one of them"
    end
  end

  defp standing(%{availability: :available}, nil), do: "tool — callable here"

  defp standing(%{availability: :available}, channel),
    do: "tool — AVAILABLE on channel '#{channel}'"

  defp standing(%{availability: :mandate}, channel),
    do: "tool — not permitted on '#{channel}' without a mandate; request_mandate can open it"

  defp standing(%{availability: :denied}, channel),
    do: "tool — DENIED on channel '#{channel}', permanently"

  defp standing(_, _), do: "tool"

  defp tool_standing_words(:mandate, channel),
    do: "not permitted on '#{channel}' without a mandate"

  defp tool_standing_words(:denied, channel), do: "DENIED on channel '#{channel}', permanently"
  defp tool_standing_words(_, _), do: "not available here"

  defp truncate(text, n) when is_binary(text) do
    if String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text
  end

  defp truncate(_, _), do: ""

  defp resolve_as_tool(query, params) do
    if ExpertiseDirectoryServer.tool_registered?(query) do
      resolve_tool(String.replace(query, "-", "_"), query, params, %{})
    else
      query |> discover(params) |> note_literal(query)
    end
  end

  defp note_literal({:ok, %{} = result}, query) do
    case Crane.Literal.texts(query) do
      [] ->
        {:ok, result}

      texts ->
        {:ok,
         Map.put(
           result,
           :literal_set_aside,
           "Ranked without the quoted text #{Enum.map_join(texts, ", ", &String.slice(&1, 0, 80))}: quoted " <>
             "words are the request's object, not the capability."
         )}
    end
  end

  defp note_literal(other, _query), do: other

  defp resolve_script(%{name: "script:" <> owner_name} = cand, query, params, extra) do
    [owner, name] = String.split(owner_name, "/", parts: 2)
    channel = channel_of(params)

    call =
      "run_script name=#{name}" <>
        if(owner != job_meta(params)[:actor_id], do: " owner=#{owner}", else: "")

    base = %{
      found: true,
      capability: query,
      resolved_as: :script,
      script: name,
      owner: owner,
      tool: "run_script",
      channel: channel,
      description: cand.description,
      capabilities: cand.capabilities
    }

    if ExpertiseDirectoryServer.channel_denied?(channel, "run_script") do
      {:ok, denied} = resolve_tool("run_script", query, params, %{})

      {:ok,
       denied
       |> Map.merge(base)
       |> Map.merge(extra)
       |> Map.put(
         :hint,
         "'#{name}' is a PUBLISHED SCRIPT by #{owner}, run with #{call}. " <>
           Map.get(denied, :hint, "")
       )}
    else
      {:ok,
       base
       |> Map.merge(extra)
       |> Map.put(
         :hint,
         "'#{name}' is a PUBLISHED SCRIPT by #{owner} (not a tool): #{Crane.Discovery.first_sentence(cand.description)} " <>
           "You CAN run it here: call #{call}, with args as the script expects."
       )}
    end
  end

  defp resolve_tool(tool, query, params, extra) do
    channel = channel_of(params)

    via =
      case extra do
        %{matched_via: :similarity, similarity: sim} ->
          "Nothing is registered under the exact name '#{query}', but the closest match is the " <>
            "registered tool '#{tool}' (similarity #{sim}). Check its schema and capabilities " <>
            "below before using it — it is a different name from the one you asked for. "

        %{matched_via: how, similarity: sim} when not is_nil(sim) ->
          "Your query '#{query}' matched the registered tool '#{tool}' (#{how} match, similarity #{sim}). "

        %{matched_via: how} ->
          "Your query '#{query}' matched the registered tool '#{tool}' (#{how} match). "

        _ ->
          ""
      end

    if denied_here?(channel, tool, params) do
      emit_capability_telemetry(
        "capability_denied",
        query,
        params,
        Map.merge(%{tool: tool}, extra)
      )

      open_actions = action_grants(channel, tool, params)

      {:ok,
       Map.merge(
         %{
           found: false,
           capability: query,
           resolved_as: :tool,
           tool: tool,
           tool_available: false,
           channel: channel,
           description: tool_description(tool),
           hint:
             via <>
               "'#{tool}' is a registered TOOL, not an actor. What it does is in 'description' — " <>
               "a mandate would unlock exactly that and nothing more, so check it covers your use " <>
               "before petitioning. It is NOT permitted on channel " <>
               "'#{channel}'. " <>
               open_actions_hint(open_actions, tool) <>
               permanence_hint(channel) <>
               permitted_tools_hint(channel) <>
               remedy_hint(channel, tool, job_meta(params)[:actor_id]) <>
               " Do not call find_capability for it again."
         }
         |> maybe_put_open_actions(open_actions),
         extra
       )}
    else
      companion = companion_consult(tool)
      neighbors = mandate_neighbors([tool], channel)
      beside = Crane.Discovery.works_beside(tool, channel)

      {:ok,
       Map.merge(
         %{
           found: false,
           capability: query,
           resolved_as: :tool,
           tool: tool,
           tool_available: true,
           schema: tool_schema(tool),
           actor_enabled: Crane.Tool.ActorGate.refusal(tool, job_meta(params)[:actor_id]) == nil,
           hint:
             via <>
               tool_not_actor(tool) <>
               "That, and nothing else, is what `found: false` " <>
               "means here. You CAN call it here: invoke '#{tool}' directly with the " <>
               "params in 'schema'." <>
               Crane.Tool.ActorGate.hint(tool, job_meta(params)[:actor_id]) <>
               " " <>
               standing_grant_hint(channel, tool, params) <>
               companion_hint(companion) <>
               works_beside_hint(beside) <>
               neighbor_hint(neighbors, channel, :plain) <>
               "Do not call find_capability for it again."
         }
         |> maybe_put_companion(companion)
         |> maybe_put_works_beside(beside)
         |> put_neighbors(neighbors),
         extra
       )}
    end
  end

  defp tool_not_actor(tool) do
    "'#{tool}' is a registered TOOL, not an actor, so find_capability returns its " <>
      "schema rather than an actor's soul. "
  end

  defp companion_consult(tool) do
    with mod when is_atom(mod) and not is_nil(mod) <-
           ExpertiseDirectoryServer.resolve_tool_module(tool),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :companion_consult, 0),
         text when is_binary(text) and text != "" <- mod.companion_consult() do
      text
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp companion_hint(nil), do: ""
  defp companion_hint(text), do: "Before you call it: " <> text <> " "

  defp maybe_put_companion(result, nil), do: result
  defp maybe_put_companion(result, text), do: Map.put(result, :companion_consult, text)
  defp works_beside_hint([]), do: ""

  defp works_beside_hint(beside),
    do: "In real jobs it has been used beside #{Enum.join(beside, ", ")} (callable here too). "

  defp maybe_put_works_beside(result, []), do: result
  defp maybe_put_works_beside(result, beside), do: Map.put(result, :works_beside, beside)

  defp mandate_neighbors(shown, channel) do
    Crane.Discovery.mandate_neighbors(shown, channel)
  rescue
    e ->
      Crane.FailSoft.record("find_capability.mandate_neighbors", e)
      []
  end

  defp list_neighbors([], _channel), do: []

  defp list_neighbors([top | _] = cands, channel) do
    listed = Enum.map(cands, & &1.name)
    [top.name] |> mandate_neighbors(channel) |> Enum.reject(&(&1.name in listed))
  end

  defp neighbor_hint([], _channel, _mode), do: ""

  defp neighbor_hint(neighbors, channel, mode) do
    lead =
      case mode do
        :fallback ->
          "If nothing above actually does what was asked, do not force it onto the request: "

        :plain ->
          ""
      end

    Enum.map_join(neighbors, " ", fn n ->
      lead <>
        "#{n.name}, a NEIGHBOUR of #{Enum.join(n.of, ", ")} — " <>
        "#{Crane.Discovery.first_sentence(n.description)} It is not permitted on '#{channel}' " <>
        "without a mandate; request_mandate can open it."
    end) <> " "
  end

  defp put_neighbors(result, []), do: result

  defp put_neighbors(result, neighbors),
    do:
      Map.put(
        result,
        :neighbors,
        Enum.map(neighbors, &%{name: &1.name, availability: :mandate, of: &1.of})
      )

  defp permanence_hint(channel) do
    if mandates?(channel) do
      "This channel does not admit it statically: calling it, retrying it with " <>
        "different parameters, or delegating it to a sub-job will all fail identically " <>
        "(sub-jobs inherit this channel) UNTIL you hold a mandate for this use. " <>
        "It is not permanently closed to you. "
    else
      "This is a permanent channel-level restriction: calling it, retrying it, or " <>
        "delegating it to a sub-job will all fail identically (sub-jobs inherit this " <>
        "channel), and no mandate can open it on this channel. "
    end
  end

  defp remedy_hint(channel, tool, principal) do
    if mandates?(channel) do
      " " <>
        Crane.Mandate.Remedy.delegate_sentence(tool, principal, channel) <>
        "If this exact use is genuinely needed, call request_mandate ONCE with " <>
        "action='open', for_action='#{tool}', and 'instance' set to the parameters you " <>
        "intend to call '#{tool}' with — NOT the parameters of some other tool, or the " <>
        "mandate will not fit your later call. " <>
        Crane.Mandate.Remedy.petition_sentence(tool, principal) <>
        " Otherwise re-plan with a permitted tool, or call done and say plainly " <>
        "that this is unavailable here."
    else
      " Re-plan with a permitted tool, or call done and say plainly that this is " <>
        "unavailable here."
    end
  end

  defp denied_here?(channel, tool, params) do
    ExpertiseDirectoryServer.channel_denied?(channel, tool) and
      is_nil(standing_grant(channel, tool, params)) and
      not frame_granted?(channel, tool, params)
  end

  defp frame_granted?(channel, tool, params) do
    case job_meta(params)[:actor_id] do
      actor when is_binary(actor) ->
        MapSet.member?(
          Crane.Trace.FrameGrants.tools_for(actor, channel, Map.get(params, "__job_id__")),
          tool
        )

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  def mark_frame_grants(cands, channel, params) when is_list(cands) do
    actor = job_meta(params)[:actor_id]

    granted =
      if is_binary(actor),
        do: Crane.Trace.FrameGrants.tools_for(actor, channel, Map.get(params, "__job_id__")),
        else: MapSet.new()

    if MapSet.size(granted) == 0 do
      cands
    else
      Enum.map(cands, fn
        %{kind: :tool, name: name} = c ->
          if MapSet.member?(granted, name), do: %{c | availability: :available}, else: c

        %{kind: :script} = c ->
          if MapSet.member?(granted, "run_script"), do: %{c | availability: :available}, else: c

        c ->
          c
      end)
    end
  rescue
    _ -> cands
  catch
    :exit, _ -> cands
  end

  defp standing_grant(channel, tool, params) do
    with actor when is_binary(actor) <- job_meta(params)[:actor_id],
         {:ok, p} <-
           Crane.Mandate.PrivilegeRegistry.check(tool, %{}, actor,
             channel: channel,
             job_id: Map.get(params, "__job_id__")
           ) do
      p
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp action_grants(channel, tool, params) do
    with actor when is_binary(actor) <- job_meta(params)[:actor_id] do
      Crane.Mandate.PrivilegeRegistry.list(action: tool)
      |> Enum.filter(fn p ->
        Crane.Mandate.Privilege.held_by?(p, actor) and Crane.Mandate.Privilege.active?(p) and
          Crane.Mandate.Privilege.applies_on?(p, channel) and is_map(p.instance) and
          map_size(p.instance) > 0 and
          Enum.all?(p.instance, fn {k, v} -> is_binary(k) and is_binary(v) end)
      end)
      |> Enum.map(fn p -> %{id: p.id, params: p.instance, note: p.note} end)
    else
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("find_capability.action_grants", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("find_capability.action_grants", {:exit, reason})
      []
  end

  defp open_actions_hint([], _tool), do: ""

  defp open_actions_hint(grants, tool) do
    "EXCEPT, with no mandate and no petition: " <>
      Enum.map_join(grants, " ", fn g ->
        "'#{tool}' called with " <>
          Enum.map_join(g.params, ", ", fn {k, v} -> "#{k}=#{v}" end) <>
          " is open to you by a standing grant (#{g.id})" <>
          case g.note do
            note when is_binary(note) and note != "" ->
              " — " <> String.trim_trailing(String.trim(note), ".") <> "."

            _ ->
              "."
          end
      end) <> " Every other use of it is as stated: "
  end

  defp maybe_put_open_actions(map, []), do: map

  defp maybe_put_open_actions(map, grants),
    do: Map.put(map, :open_actions, Enum.map(grants, &Map.take(&1, [:id, :params])))

  defp standing_grant_hint(channel, tool, params) do
    if ExpertiseDirectoryServer.channel_denied?(channel, tool) do
      case standing_grant(channel, tool, params) do
        %{id: id} = p ->
          "This channel does not admit '#{tool}' for everyone, but you hold a standing grant " <>
            "for it (#{id}), so no mandate or petition is needed. " <> wildcard_note(p)

        _ ->
          ""
      end
    else
      ""
    end
  end

  defp wildcard_note(%Crane.Mandate.Privilege{note: note} = p)
       when is_binary(note) and note != "" do
    if Crane.Mandate.Privilege.wildcard?(p), do: String.trim(note) <> " ", else: ""
  end

  defp wildcard_note(_), do: ""

  defp mandates?(channel) do
    match?(%{mandates: true}, Crane.Permissions.ChannelPolicy.profile(channel))
  rescue
    _ -> false
  end

  defp channel_of(params), do: job_meta(params)[:channel]

  defp job_meta(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      meta when is_map(meta) -> Map.put(meta, :job_id, job_id)
      _ -> %{job_id: job_id}
    end
  rescue
    e ->
      Crane.FailSoft.record("find_capability.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("find_capability.job_meta", {:exit, reason})
      %{}
  end

  defp job_meta(_), do: %{}

  defp with_need(result, query, params) do
    meta = job_meta(params)

    callable =
      result
      |> Map.get(:candidates, [])
      |> Enum.filter(
        &(Map.get(&1, :availability) == :available)
      )
      |> Enum.map(&Map.get(&1, :name))
      |> Enum.reject(&is_nil/1)

    need =
      Crane.Needs.resolve(query,
        job_id: meta[:job_id],
        from_actor: meta[:actor_id] || Map.get(params, "from_actor"),
        channel: meta[:channel],
        parent_job: meta[:parent_job],
        seam: :find_capability,
        candidates: callable,
        mentioned_by: mentioned_by(query, callable)
      )

    result
    |> on_file(query)
    |> Map.put(:unresolved_need, Crane.Needs.render(need))
  rescue
    _ -> result
  catch
    :exit, _ -> result
  end

  defp on_file(result, query) do
    case Crane.Needs.SpawnPolicy.on_file(query) do
      %{occurrences: n} = rec when n > 1 ->
        others = Enum.reject(rec.spellings, &(&1 == query)) |> Enum.take(4)

        Map.put(result, :on_file, %{
          need: rec.need,
          jobs: rec.jobs,
          occurrences: n,
          since: rec.first_seen,
          also_filed_as: others,
          note:
            "this need is already on file as '#{rec.need}' (#{rec.jobs} job(s) in #{rec.window_h} h); " <>
              "this lookup was added to that record, so it counts toward it — filing it again " <>
              "under another name adds nothing. To add context for whoever builds it, " <>
              "capability_request with action \"file\"."
        })

      _ ->
        result
    end
  rescue
    _ -> result
  catch
    :exit, _ -> result
  end

  @doc false
  @spec mentioned_by(String.t(), [String.t()]) :: [%{tool: String.t(), param: String.t()}]
  def mentioned_by(query, tool_names) when is_binary(query) and is_list(tool_names) do
    q = String.downcase(String.trim(query))

    if String.length(q) < 3 do
      []
    else
      tool_names
      |> Enum.flat_map(fn name ->
        case describe_tool(name) do
          %{params: params} when is_list(params) ->
            params
            |> Enum.filter(fn p ->
              String.contains?(String.downcase(to_string(p[:description] || "")), q)
            end)
            |> Enum.map(fn p -> %{tool: name, param: to_string(p[:name])} end)

          _ ->
            []
        end
      end)
      |> Enum.take(3)
    end
  end

  def mentioned_by(_, _), do: []

  defp describe_tool(name) do
    case ExpertiseDirectoryServer.resolve_tool_module(name) do
      {:ok, mod} -> mod.describe()
      mod when is_atom(mod) and not is_nil(mod) -> mod.describe()
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp emit_capability_telemetry(type, query, params, extra) do
    meta = job_meta(params)

    filing =
      if type == "capability_gap" do
        prior = Crane.Needs.SpawnPolicy.on_file(query)

        %{
          capability_key: Crane.Needs.GapName.key(query),
          relation: Crane.Needs.SpawnPolicy.relation(prior, meta[:job_id]),
          joins: prior && prior.need
        }
      else
        %{}
      end

    stamp = Crane.Context.Provenance.stamp(meta[:job_id])

    payload =
      Map.merge(
        %{
          capability: query,
          channel: meta[:channel],
          job_id: meta[:job_id],
          actor_id: meta[:actor_id],
          scope: stamp.scope,
          conversation_id: stamp.conversation_id,
          at: DateTime.to_iso8601(DateTime.utc_now())
        },
        Map.merge(filing, extra)
      )

    EventLog.append(@capability_stream, type, payload)

    if type == "capability_gap",
      do:
        Crane.Needs.SpawnPolicy.note_gap(query, meta[:job_id], DateTime.utc_now(),
          conversation: stamp.conversation_id
        )

    Logger.info(
      "[find_capability] #{type}: '#{query}' " <>
        "(channel: #{inspect(meta[:channel])}, actor: #{inspect(meta[:actor_id])})"
    )

    :ok
  rescue
    e ->
      Logger.warning("[find_capability] telemetry emit failed: #{inspect(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[find_capability] telemetry emit exited: #{inspect(reason)}")
      :ok
  end

  defp permitted_tools_hint(channel) do
    case ExpertiseDirectoryServer.allowed_tools(channel) do
      {:ok, tools} ->
        "This channel permits exactly #{length(tools)} tools: #{Enum.join(tools, ", ")}."

      _ ->
        ""
    end
  rescue
    e ->
      Crane.FailSoft.record("find_capability.permitted_tools_hint", e)
      ""
  end

  defp tool_description(tool) do
    case tool_schema(tool) do
      %{description: d} when is_binary(d) -> d
      _ -> nil
    end
  end

  defp tool_schema(query) do
    with mod when not is_nil(mod) <- ExpertiseDirectoryServer.resolve_tool_module(query),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :describe, 0) do
      mod.describe()
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp return_soul(actor_id, via, from, branch, params) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)
    version_info = ExpertiseDirectoryServer.list_versions(actor_id)

    if branch == "list" do
      {:ok,
       %{
         found: true,
         actor_id: actor_id,
         branches: version_info.branches,
         stable_version: version_info.stable_version,
         has_nightly: version_info.has_nightly
       }}
    else
      resolved_branch =
        cond do
          branch && branch != "" -> branch
          from -> ExpertiseDirectoryServer.preferred_branch(from, actor_id)
          true -> "stable"
        end

      caps = Map.get(soul || %{}, :capabilities, [])
      type = Map.get(soul || %{}, :type, "unknown")

      case ExpertiseDirectoryServer.read_branch(actor_id, resolved_branch) do
        {:ok, body} ->
          {:ok,
           %{
             found: true,
             actor_id: actor_id,
             type: type,
             via: via,
             branch: resolved_branch,
             capabilities: caps,
             guidance: body
           }
           |> annotate_routability(actor_id, soul, params)
           |> annotate_tool_actor_standing(actor_id, soul, params)}

        _ ->
          if Map.get(soul || %{}, :module) != nil do
            resolve_as_tool(actor_id, params)
          else
            routable = Map.get(soul || %{}, :status, "offline") in ["active", "idle"]

            {:ok,
             annotate_routability(
               %{
                 found: false,
                 actor_id: actor_id,
                 type: type,
                 via: via,
                 branch: resolved_branch,
                 capabilities: caps,
                 hint:
                   "Actor '#{actor_id}' is registered and matched your query, but has no " <>
                     "readable '#{resolved_branch}' soul body, so there is no guidance to " <>
                     "return. Its declared capabilities are listed above. Souls are loaded " <>
                     "from disk at boot, so this usually means the actor was registered at " <>
                     "runtime. Do not re-run find_capability for it — act on the " <>
                     if(routable,
                       do: "capabilities, or delegate to it directly.",
                       else: "capabilities yourself, and see the routing note below."
                     )
               },
               actor_id,
               soul,
               params
             )}
          end
      end
    end
  end
end
