# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.CapabilityRouting do
  @moduledoc """
  Decides which actor should carry out a sub-goal that names a capability. It resolves a
  requested capability to a routed agent, a salvaged near-match, or a classified fallback
  (generic agent, refusal, or unrouted), and returns a map recording the outcome, cause, and a
  readable note. Lookups can be replaced through opts, and lookup failures are recorded and
  treated as empty results rather than raised.

  - resolve/2 returns the routing decision for a capability string or other term
  - salvage/2 maps a near-miss name (format or scope variant, actor or tool name, parameter
    value) to a declared capability
  - render/1 turns a decision into a string-keyed map
  - generic_flagged?/1 reports whether a decision is a flagged generic fallback
  - kind_of/1 classifies a soul record as agent, tool, record, channel, or unknown
  - acting_agent_holders/1 lists active or idle agents that declare a capability
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Needs.SpawnPolicy

  @type outcome :: :unrouted | :routed | :salvaged | :generic | :refused
  @type t :: %{
          required(:outcome) => outcome(),
          required(:cause) => atom(),
          required(:requested) => term(),
          required(:flag) => boolean(),
          required(:note) => String.t(),
          optional(:actor_id) => String.t(),
          optional(:capability) => String.t() | nil,
          optional(:rule) => atom(),
          optional(:holders) => [map()],
          optional(:candidates) => [String.t()]
        }

  @acting ["active", "idle"]

  @spec resolve(term(), keyword()) :: t()
  def resolve(capability, opts \\ [])

  def resolve(nil, _opts), do: unrouted(nil)

  def resolve(capability, opts) when is_binary(capability) do
    case String.trim(capability) do
      "" -> unrouted(capability)
      c -> resolve_declared(c, capability, opts)
    end
  end

  def resolve(other, _opts) do
    generic(other, :malformed, "capability #{inspect(other, limit: 5)} is not a capability name")
  end

  defp resolve_declared(c, requested, opts) do
    by_holders(c, requested, opts) || salvage_or_classify(c, requested, opts)
  end

  defp by_holders(c, requested, opts) do
    holders = holders(c, opts)

    by = fn kind, statuses ->
      Enum.filter(holders, &(&1.kind == kind and &1.status in statuses))
    end

    parked = Enum.reject(holders, &(&1.status in @acting))

    cond do
      (agents = by.(:agent, @acting)) != [] ->
        a = hd(agents)

        %{
          outcome: :routed,
          cause: :declared,
          requested: requested,
          capability: c,
          actor_id: a.id,
          flag: false,
          note: "routed to '#{a.id}', which declares '#{c}'"
        }

      (tools = by.(:tool, @acting)) != [] ->
        ids = Enum.map(tools, & &1.id)

        generic(
          requested,
          :tool_level,
          "'#{c}' is provided by the tool #{list(ids)}, not by an agent: a generic agent calls the tool",
          holders: brief(tools),
          capability: c
        )

      parked != [] ->
        generic(
          requested,
          :unstaffed,
          "'#{c}' is declared by #{Enum.map_join(parked, ", ", &"#{&1.id} (#{&1.status})")}, none of them " <>
            "routable: the specialist exists but is not admitted, so this ran as a generic agent",
          holders: brief(parked),
          capability: c
        )

      (channels = by.(:channel, @acting)) != [] ->
        ids = Enum.map(channels, & &1.id)

        %{
          outcome: :refused,
          cause: :escalation_only,
          requested: requested,
          capability: c,
          flag: true,
          holders: brief(channels),
          note:
            "'#{c}' is declared only by the channel #{list(ids)}: it is an escalation to a person, " <>
              "not work a job can do, so the sub-goal was refused rather than run as a job " <>
              "impersonating the channel"
        }

      (records = by.(:record, @acting)) != [] ->
        ids = Enum.map(records, & &1.id)

        generic(
          requested,
          :record_only,
          "'#{c}' is declared only by #{list(ids)}, a record (agency 0, no module) that cannot act: " <>
            "this ran as a generic agent",
          holders: brief(records),
          capability: c
        )

      true ->
        nil
    end
  end

  defp salvage_or_classify(c, requested, opts) do
    case salvage(c, opts) do
      {:variant, rule, canonical} ->
        r = by_holders(canonical, requested, opts)
        variant = "'#{c}' is a #{rule} variant of '#{canonical}'"

        case r do
          %{outcome: :routed} ->
            %{r | outcome: :salvaged, cause: :format_error, flag: true}
            |> Map.merge(%{
              rule: rule,
              note:
                "#{variant}; rerouted to '#{r.actor_id}': check that this is what the sub-goal meant"
            })

          %{} ->
            Map.merge(r, %{rule: rule, note: "#{variant}. " <> r.note})
        end

      {:ok, rule, canonical, actor_id} ->
        %{
          outcome: :salvaged,
          cause: :format_error,
          requested: requested,
          rule: rule,
          capability: canonical,
          actor_id: actor_id,
          flag: true,
          note:
            "'#{c}' is declared by no one; rerouted to '#{actor_id}'" <>
              if(canonical, do: " via its capability '#{canonical}'", else: "") <>
              " (#{rule}): check that this is what the sub-goal meant"
        }

      {:tool, tool} ->
        generic(
          requested,
          :tool_level,
          "'#{c}' names the tool '#{tool}', not a capability: a generic agent calls the tool",
          rule: :tool_named,
          holders: [%{"id" => tool, "status" => "active", "kind" => "tool"}]
        )

      {:parameter, mentions} ->
        where = Enum.map_join(mentions, ", ", &"#{&1.tool}'s `#{&1.param}`")

        generic(
          requested,
          :parameter_value,
          "'#{c}' is a value that #{where} names, not a capability: a generic agent passes it " <>
            "to that tool",
          candidates: Enum.map(mentions, &"#{&1.tool}.#{&1.param}")
        )

      {:ambiguous, candidates} ->
        generic(
          requested,
          :ambiguous,
          "'#{c}' is declared by no one and matches several agents' capabilities " <>
            "(#{Enum.join(candidates, ", ")}); none was guessed, so this ran as a generic agent",
          candidates: candidates
        )

      :none ->
        cond do
          not SpawnPolicy.worker_shaped?(c) ->
            generic(
              requested,
              :malformed,
              "'#{String.slice(c, 0, 80)}' is not a capability name (a sentence or question in the " <>
                "capability slot), so this ran as a generic agent"
            )

          Keyword.get(opts, :vocabulary_offered) == false ->
            generic(
              requested,
              :unvetted_label,
              "'#{c}' is declared by no one, and the drafter that chose it was not shown the " <>
                "capability vocabulary, so it is a label, not evidence of a missing specialist; " <>
                "this ran as a generic agent"
            )

          true ->
            generic(
              requested,
              :specialist_gap,
              "no actor or tool declares '#{c}', and no declared capability is a format or scope " <>
                "variant of it: no specialist exists for this yet, so this ran as a generic agent " <>
                "and the gap was recorded"
            )
        end
    end
  end

  @doc false
  def salvage(c, opts \\ []) do
    n = norm(c)
    t = toks(c)
    declared = declared_capabilities(opts)

    equivalent =
      Enum.find_value(declared, fn k -> if k != c and norm(k) == n, do: {:normalized, k} end) ||
        Enum.find_value(declared, fn k -> if k != c and toks(k) == t, do: {:inflection, k} end)

    cond do
      equivalent ->
        {rule, k} = equivalent
        {:variant, rule, k}

      (actor = acting_agent(n, opts)) != nil ->
        {:ok, :actor_named, nil, actor}

      (tool = Enum.find(tool_ids(opts), &(norm(&1) == n))) != nil ->
        {:tool, tool}

      (mentions = mentioned_by(c, opts)) != [] ->
        {:parameter, mentions}

      true ->
        agent_caps = agent_capabilities(opts)

        narrower =
          Enum.filter(agent_caps, fn k ->
            kt = toks(k)
            length(kt) >= 2 and contained?(kt, t)
          end)

        broader =
          if length(t) >= 2,
            do: Enum.filter(agent_caps, &contained?(t, toks(&1))),
            else: []

        cond do
          narrower != [] -> pick(:narrower, narrower, opts)
          broader != [] -> pick(:broader, broader, opts)
          true -> :none
        end
    end
  end

  defp pick(rule, caps, opts) do
    landed =
      caps
      |> Enum.map(fn k ->
        case Enum.find(holders(k, opts), &(&1.kind == :agent and &1.status in @acting)) do
          nil -> nil
          a -> {k, a.id}
        end
      end)
      |> Enum.reject(&is_nil/1)

    case landed |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
      [actor] -> {:ok, rule, landed |> hd() |> elem(0), actor}
      [] -> :none
      _ -> {:ambiguous, Enum.map(landed, fn {k, a} -> "#{k} (#{a})" end)}
    end
  end

  defp acting_agent(id, opts) do
    soul_fn = Keyword.get(opts, :soul_fn, &default_soul/1)

    case soul_fn.(id) do
      soul when is_map(soul) ->
        if kind_of(soul) == :agent and to_string(field(soul, :status)) in @acting, do: id

      _ ->
        nil
    end
  end

  @spec render(t()) :: map()
  def render(r) do
    %{
      "outcome" => Atom.to_string(r.outcome),
      "cause" => Atom.to_string(r.cause),
      "requested" =>
        if(is_binary(r.requested), do: r.requested, else: inspect(r.requested, limit: 5)),
      "flag" => r.flag,
      "note" => r.note
    }
    |> put_if("actor_id", r[:actor_id])
    |> put_if("capability", r[:capability])
    |> put_if("rule", r[:rule] && Atom.to_string(r[:rule]))
    |> put_if("holders", r[:holders])
    |> put_if("candidates", r[:candidates])
  end

  @spec generic_flagged?(map() | nil) :: boolean()
  def generic_flagged?(%{"outcome" => "generic", "flag" => true}), do: true
  def generic_flagged?(%{outcome: :generic, flag: true}), do: true
  def generic_flagged?(_), do: false

  @spec kind_of(map() | nil) :: :agent | :tool | :record | :channel | :unknown
  def kind_of(nil), do: :unknown

  def kind_of(soul) when is_map(soul) do
    cond do
      to_string(field(soul, :type)) == "channel" -> :channel
      match?(n when is_integer(n) and n >= 1, field(soul, :agency_level)) -> :agent
      EDS.executable_module?(field(soul, :module)) -> :tool
      true -> :record
    end
  end

  defp unrouted(requested) do
    %{
      outcome: :unrouted,
      cause: :no_capability,
      requested: requested,
      flag: false,
      note: "no capability declared: generic agent"
    }
  end

  defp generic(requested, cause, note, extra \\ []) do
    Map.merge(
      %{outcome: :generic, cause: cause, requested: requested, flag: true, note: note},
      Map.new(extra)
    )
  end

  defp holders(c, opts) do
    Keyword.get(opts, :holders_fn, &default_holders/1).(c)
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.holders", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.holders", {:exit, reason})
      []
  end

  defp agent_capabilities(opts) do
    Keyword.get(opts, :agent_capabilities_fn, &EDS.routable_agent_capabilities/0).()
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.agent_capabilities", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.agent_capabilities", {:exit, reason})
      []
  end

  defp tool_ids(opts) do
    Keyword.get(opts, :tool_ids_fn, &default_tool_ids/0).()
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.tool_ids", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.tool_ids", {:exit, reason})
      []
  end

  defp default_tool_ids do
    for {id, soul} <- EDS.directory_entries(), kind_of(soul) == :tool, do: id
  end

  defp mentioned_by(c, opts) do
    case Keyword.get(opts, :mentioned_by_fn) do
      nil -> Crane.Tools.FindCapability.mentioned_by(c, EDS.list_tools())
      f -> f.(c)
    end
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.mentioned_by", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.mentioned_by", {:exit, reason})
      []
  end

  defp declared_capabilities(opts) do
    Keyword.get(opts, :declared_capabilities_fn, &default_declared/0).()
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.declared_capabilities", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.declared_capabilities", {:exit, reason})
      []
  end

  defp default_declared do
    EDS.directory_entries()
    |> Enum.flat_map(fn {_id, soul} -> List.wrap(field(soul, :capabilities)) end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @spec acting_agent_holders(String.t() | nil) :: [String.t()]
  def acting_agent_holders(capability) when is_binary(capability) and capability != "" do
    capability
    |> default_holders()
    |> Enum.filter(&(&1.kind == :agent and &1.status in @acting))
    |> Enum.map(& &1.id)
  rescue
    e ->
      Crane.FailSoft.record("capability_routing.acting_agent_holders", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("capability_routing.acting_agent_holders", {:exit, reason})
      []
  end

  def acting_agent_holders(_), do: []

  defp default_holders(c) do
    c
    |> EDS.who_knows()
    |> Enum.map(fn h -> %{id: h.id, status: h.status, kind: kind_of(EDS.get_soul(h.id))} end)
  end

  defp default_soul(id), do: EDS.get_soul(id)

  defp field(soul, key), do: Map.get(soul, key) || Map.get(soul, Atom.to_string(key))

  defp brief(holders),
    do:
      Enum.map(
        holders,
        &%{"id" => &1.id, "status" => &1.status, "kind" => Atom.to_string(&1.kind)}
      )

  defp list(ids), do: Enum.map_join(ids, ", ", &"'#{&1}'")

  defp put_if(map, _k, nil), do: map
  defp put_if(map, _k, []), do: map
  defp put_if(map, k, v), do: Map.put(map, k, v)

  @doc false
  def norm(s) do
    s
    |> String.downcase()
    |> String.replace(~r/[\s_.:\/]+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  defp contained?(inner, outer), do: Enum.all?(inner, &(&1 in outer))

  defp toks(s), do: s |> norm() |> String.split("-", trim: true) |> Enum.map(&stem/1)

  defp stem(t) do
    cond do
      String.length(t) > 4 and String.ends_with?(t, "ies") ->
        String.slice(t, 0..-4//1) <> "y"

      String.length(t) > 3 and String.ends_with?(t, "s") and not String.ends_with?(t, "ss") ->
        String.slice(t, 0..-2//1)

      true ->
        t
    end
  end
end
