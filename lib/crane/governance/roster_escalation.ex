# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.RosterEscalation do
  @moduledoc """
  Widens a voting roster when its base membership fails a caller-supplied sufficiency check.
  It walks ordered levels, such as plane-scoped and global member sets, keeps only eligible
  candidates that are not excluded or protected, and draws sampled members until the check
  passes or the levels run out. Results report the base, recruited members, draws per level,
  and a status of sufficient, widened, or exhausted. The module also builds and reads
  descriptor blocks that store an escalation, classifies seats, and files vote-collapse notes
  to an audit docket.
  - widen/2: computes the escalated roster from base IDs and options such as :enough? and
    :levels.
  - levels_for/1: builds plane levels followed by a global level from a context map.
  - mode/1: reads the :roster_escalation option or app config; :off disables escalation.
  - judging_types/0: reads the :judging_actor_types app config.
  - member_ids/1: merges the live base with recruited IDs from a stored descriptor.
  """

  require Logger

  alias Crane.Auditor.Scope
  alias Crane.Governance.Stakeholders
  alias Crane.Planes

  @type level :: {String.t(), [String.t()] | (-> [String.t()])}
  @type result :: %{
          roster: [String.t()],
          base: [String.t()],
          recruited: [String.t()],
          drawn: [%{String.t() => term()}],
          status: :sufficient | :widened | :exhausted
        }

  @spec widen([String.t()], keyword()) :: result()
  def widen(base, opts) when is_list(base) do
    enough? = Keyword.fetch!(opts, :enough?)
    eligible? = Keyword.get(opts, :eligible?, &judging?/1)
    sampler = Keyword.get(opts, :sampler, &Enum.shuffle/1)

    exclude =
      MapSet.new(Keyword.get(opts, :exclude, []) ++ Crane.Governance.Protected.principals())

    base = Enum.uniq(base)

    if enough?.(base) do
      %{roster: base, base: base, recruited: [], drawn: [], status: :sufficient}
    else
      {roster, drawn, done?} =
        opts
        |> Keyword.get(:levels, [])
        |> Enum.reduce_while({base, [], false}, fn {name, members}, {roster, drawn, _} ->
          candidates =
            members
            |> read_level(name)
            |> Enum.reject(&(&1 in roster or MapSet.member?(exclude, &1)))
            |> Enum.filter(eligible?)
            |> sampler.()

          {roster, taken} = draw(candidates, roster, enough?, [])

          drawn =
            if taken == [], do: drawn, else: drawn ++ [%{"level" => name, "actors" => taken}]

          if enough?.(roster),
            do: {:halt, {roster, drawn, true}},
            else: {:cont, {roster, drawn, false}}
        end)

      %{
        roster: roster,
        base: base,
        recruited: roster -- base,
        drawn: drawn,
        status: if(done?, do: :widened, else: :exhausted)
      }
    end
  end

  defp draw([], roster, _enough?, taken), do: {roster, Enum.reverse(taken)}

  defp draw([id | rest], roster, enough?, taken) do
    roster = roster ++ [id]

    if enough?.(roster),
      do: {roster, Enum.reverse([id | taken])},
      else: draw(rest, roster, enough?, [id | taken])
  end

  defp read_level(members, _name) when is_list(members), do: Enum.filter(members, &is_binary/1)

  defp read_level(fun, name) when is_function(fun, 0) do
    fun.() |> List.wrap() |> Enum.filter(&is_binary/1)
  rescue
    e ->
      Crane.FailSoft.record("roster_escalation.level:#{name}", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("roster_escalation.level:#{name}", {:exit, reason})
      []
  end

  @spec levels_for(map()) :: [level()]
  def levels_for(context) when is_map(context) do
    planes =
      (List.wrap(Map.get(context, :planes)) ++ planes_of(List.wrap(Map.get(context, :actors))))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(planes, fn id -> {"plane:" <> id, fn -> Scope.members({:plane, id}) end} end) ++
      [{"global", fn -> Scope.members(:global) end}]
  end

  @spec planes_of([String.t()]) :: [String.t()]
  def planes_of([]), do: []

  def planes_of(actors) when is_list(actors) do
    Planes.list_by_status(:active)
    |> Enum.filter(fn plane ->
      Enum.any?(plane.bindings || [], fn
        %{"type" => "actor", "ref" => ref} -> ref in actors
        _ -> false
      end)
    end)
    |> Enum.map(& &1.id)
  rescue
    e ->
      Crane.FailSoft.record("roster_escalation.planes_of", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("roster_escalation.planes_of", {:exit, reason})
      []
  end

  @spec mode(keyword()) :: :enact | :off
  def mode(opts \\ []) do
    case Keyword.get(
           opts,
           :roster_escalation,
           Application.get_env(:crane, :roster_escalation_mode, :enact)
         ) do
      :off -> :off
      _ -> :enact
    end
  end

  @spec eligible?(term()) :: boolean()
  def eligible?(id), do: Stakeholders.voter?(id)
  @default_judging_types ~w(specialist worker-profile)
  @acting ~w(active idle)

  @spec judging_types() :: [String.t()]
  def judging_types, do: Application.get_env(:crane, :judging_actor_types, @default_judging_types)

  @spec seat_class(term(), keyword()) :: :judging | :functional | :uncastable | :unreadable
  def seat_class(id, opts \\ [])

  def seat_class(id, opts) when is_binary(id) do
    reader = Keyword.get(opts, :soul_reader, &Crane.ExpertiseDirectoryServer.get_soul/1)

    case reader.(id) do
      soul when is_map(soul) ->
        status = to_string(field(soul, :status) || "active")
        agency = field(soul, :agency_level) || 0
        type = to_string(field(soul, :type) || "")

        cond do
          status not in @acting or not is_integer(agency) or agency < 1 -> :uncastable
          type in judging_types() -> :judging
          true -> :functional
        end

      _ ->
        :uncastable
    end
  rescue
    _ -> :unreadable
  catch
    :exit, _ -> :unreadable
  end

  def seat_class(_id, _opts), do: :uncastable

  defp field(soul, key), do: Map.get(soul, key) || Map.get(soul, to_string(key))

  @spec judging?(term()) :: boolean()
  def judging?(id), do: seat_class(id) == :judging

  @spec eligible_count([String.t()], (String.t() -> boolean())) :: non_neg_integer()
  def eligible_count(roster, eligible? \\ &eligible?/1), do: Enum.count(roster, eligible?)

  @spec descriptor_block(result()) :: map() | nil
  def descriptor_block(%{status: :sufficient}), do: nil

  def descriptor_block(%{} = r) do
    %{
      "status" => to_string(r.status),
      "base_roster" => r.base,
      "recruited" => r.recruited,
      "drawn" => r.drawn
    }
  end

  @spec member_ids(map()) :: {:ok, [String.t()]} | {:error, term()}
  def member_ids(%{"escalation" => %{"recruited" => recruited} = block} = descriptor)
      when is_list(recruited) do
    base =
      case block["base_resolver"] do
        name when is_binary(name) ->
          case Crane.Governance.Electorate.resolvers() |> Map.get(name) do
            nil -> {:ok, block["base_roster"] || []}
            fun -> apply_resolver(fun, descriptor)
          end

        _ ->
          {:ok, block["base_roster"] || []}
      end

    case base do
      {:ok, live} when is_list(live) -> {:ok, Enum.uniq(live ++ recruited)}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_base_result, other}}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def member_ids(_descriptor), do: {:error, :no_escalation}

  defp apply_resolver(fun, descriptor) when is_function(fun, 1), do: fun.(descriptor)
  defp apply_resolver({mod, name}, descriptor), do: apply(mod, name, [descriptor])
  defp apply_resolver({mod, name, extra}, descriptor), do: apply(mod, name, [descriptor | extra])

  @spec put_descriptor(map(), result()) :: map()
  def put_descriptor(descriptor, %{status: :sufficient}), do: descriptor

  def put_descriptor(descriptor, %{} = r) when is_map(descriptor) do
    base_resolver =
      case Crane.Governance.Electorate.resolver_name(descriptor) do
        "plane_members" -> if is_binary(descriptor["plane"]), do: "plane_members"
        other -> other
      end

    block =
      r
      |> descriptor_block()
      |> then(fn b ->
        if base_resolver, do: Map.put(b, "base_resolver", base_resolver), else: b
      end)

    descriptor
    |> Map.put("roster", r.roster)
    |> Map.put("escalation", block)
    |> Map.put("resolver", "escalated")
  end

  @spec note_collapse(map(), keyword()) :: :ok
  def note_collapse(info, opts \\ []) when is_map(info) do
    payload =
      info
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("vote_collapse", true)
      |> Map.put_new("action", "vote:collapse")
      |> Map.update("principal", "unknown", &to_string/1)

    Logger.info(
      "[roster_escalation] vote collapse filed for audit: #{inspect(Map.take(payload, ["kind", "reason", "principal"]))}"
    )

    notifier = Keyword.get(opts, :docket, &Crane.Auditor.Docket.note/1)
    notifier.(payload)
    :ok
  rescue
    e ->
      Crane.FailSoft.record("roster_escalation.note_collapse", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("roster_escalation.note_collapse", {:exit, reason})
      :ok
  end
end
