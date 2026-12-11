# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.GovernanceBoard do
  @moduledoc """
  Builds a read-only governance board for the actor behind the current job. It gathers open
  pipelines, council topics with the actor's stance and tallies, work addressed to or claimed
  by the actor, compromise-bridge work, unclaimed open work ranked by specialization, and
  group membership. Each section is read on its own, so a failed read is reported as
  unavailable rather than empty. The overview is condensed to fit a size budget, and single
  sections or items can be fetched in full.
  - board_for/2 reads every section, with the pipeline server injectable through the
    :pipelines option
  - overview/2 renders the board within a budget, falling back to compact, digest, slim, or
    index views
  - The section and id parameters page through one section or fetch one item with its context
  """

  @behaviour Crane.Tool
  @sections ~w(pipelines topics addressed_to_me claimed_by_me compromise_work open_work groups)
  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance_read, :registry_read, :board_read])
  end

  alias Crane.ContextBuffer
  alias Crane.FailSoft
  alias Crane.Governance.CouncilServer
  alias Crane.Governance.OpinionServer
  alias Crane.Governance.Pipeline
  alias Crane.Governance.PipelineServer

  @impl true
  def describe do
    %{
      name: "governance_board",
      capabilities: ["governance-board", "governance-discovery"],
      description:
        "See your governance board: open decision pipelines awaiting your " <>
          "position, and standing council topics with their accepted stances, " <>
          "your current stance, and the tally in your scope. Each also shows how " <>
          "much discussion it carries. Also lists work items addressed to you " <>
          "and open compromise-bridge work relevant to you (claim these with " <>
          "claim_task), plus open_work: unassigned items you may pick up " <>
          "yourself, showing which match your specialization and who else is " <>
          "already working on each (pick these up with pick_up_task, which " <>
          "does not block others). Items addressed to you show who assigned " <>
          "or asked, and under what authority — you may always decline_task " <>
          "them. If groups are enabled, also lists the groups you belong to " <>
          "(with their current leader) and the open ones you could join. " <>
          "Read-only; use cast_position to vote or " <>
          "take a stance, or share_opinion to discuss one without voting. " <>
          "With no parameters it is an overview sized to be read whole; " <>
          "section or id shows items in full.",
      params: [
        %{
          name: "section",
          type: "string",
          required: false,
          default: nil,
          description: "one section's items in full: " <> Enum.join(@sections, ", ")
        },
        %{
          name: "offset",
          type: "integer",
          required: false,
          default: 0,
          description: "with section: continue from this item"
        },
        %{
          name: "id",
          type: "string",
          required: false,
          default: nil,
          description: "one pipeline, topic or work item in full, with its context"
        }
      ]
    }
  end

  @impl true
  def execute(params) do
    case acting_actor(params) do
      {:ok, actor} -> render(board_for(actor), params)
      {:error, _, _} = err -> err
    end
  end

  @doc false
  def render(board, params) do
    cond do
      present?(params["id"]) ->
        one_item(board, String.trim(params["id"]))

      present?(params["section"]) ->
        section_page(board, String.trim(params["section"]), params["offset"])

      true ->
        {:ok, overview(board)}
    end
  end

  @doc false
  def board_for(actor, opts \\ []) do
    server = Keyword.get(opts, :pipelines, PipelineServer)

    reads = [
      pipelines: fn -> open_pipelines_for(actor, server) end,
      topics: fn -> topics_for(actor) end,
      addressed_to_me: fn -> addressed_to(actor) end,
      claimed_by_me: fn -> claimed_by(actor) end,
      compromise_work: fn -> compromise_work_for(actor) end,
      open_work: fn -> open_work_for(actor) end,
      groups: fn -> groups_for(actor) end
    ]

    Enum.reduce(reads, %{actor: actor, unavailable: %{}}, fn {section, read}, board ->
      case section_read(section, read) do
        {:ok, value} ->
          Map.put(board, section, value)

        {:unavailable, mark} ->
          board |> Map.put(section, empty_for(section)) |> put_in([:unavailable, section], mark)
      end
    end)
  end

  defp empty_for(:groups), do: nil
  defp empty_for(_section), do: []

  defp section_read(section, read) do
    {:ok, read.()}
  rescue
    e -> {:unavailable, mark(section, e)}
  catch
    :exit, reason -> {:unavailable, mark(section, {:exit, reason})}
  end

  defp mark(section, reason) do
    FailSoft.record("governance_board.#{section}", reason)
    %{reason: FailSoft.describe(reason), kind: FailSoft.kind(reason)}
  end

  defp unavailable_of(board), do: Map.get(board, :unavailable) || %{}

  defp open_pipelines_for(actor, server) do
    PipelineServer.list(server)
    |> Enum.filter(&(&1.status == :open and in_scope?(&1, actor)))
    |> Enum.map(fn p ->
      mine = Pipeline.effective_position(p, actor)

      p
      |> Pipeline.broadcast()
      |> Map.take([:id, :kind, :subject, :status, :assent, :dissent, :abstain, :imminent])
      |> Map.update(:kind, nil, &to_string/1)
      |> Map.update(:status, nil, &to_string/1)
      |> Map.put(:my_position, mine && to_string(mine.stance))
      |> Map.put(:discussion, discussion_summary("pipeline:#{p.id}"))
      |> Map.put(:opened, day_of(p.proposed_at))
    end)
  end

  defp in_scope?(%Pipeline{scope: %{member?: nil}}, _actor), do: true

  defp in_scope?(%Pipeline{scope: %{member?: pred}}, actor) when is_function(pred, 1) do
    pred.(actor)
  rescue
    e ->
      FailSoft.record("governance_board.in_scope", e)
      false
  end

  defp in_scope?(_p, _actor), do: true

  defp topics_for(actor) do
    planes = plane_scopes_of(actor)

    CouncilServer.topics()
    |> Enum.map(fn topic ->
      scopes =
        case topic.scope_kind do
          :plane -> planes
          :group -> group_scopes_of(actor)
          _ -> ["global"]
        end

      %{
        id: topic.id,
        question: topic.question,
        stances: topic.stances,
        scope_kind: to_string(topic.scope_kind),
        discussion: discussion_summary("topic:#{topic.id}"),
        scopes:
          Enum.map(scopes, fn scope ->
            mine = CouncilServer.position_of(topic.id, actor, scope)

            %{
              scope: scope,
              my_stance: mine && mine.stance,
              tally: tally_summary(topic.id, scope)
            }
          end)
      }
    end)
  end

  defp tally_summary(topic_id, scope) do
    case CouncilServer.tally(topic_id, scope) do
      {:ok, t} -> Map.take(t, [:counts, :mode, :median, :participants, :live_members])
      _ -> nil
    end
  rescue
    e ->
      FailSoft.record("governance_board.tally_summary", e)
      nil
  catch
    :exit, reason ->
      FailSoft.record("governance_board.tally_summary", {:exit, reason})
      nil
  end

  defp claimed_by(actor) do
    Crane.AddressBoard.all_pending()
    |> Enum.filter(
      &(Map.get(&1, "claimed_by") == actor and
          not Crane.AddressBoard.terminal_status?(&1["status"]))
    )
    |> Enum.map(&board_item_summary/1)
  end

  defp addressed_to(actor) do
    actor
    |> Crane.AddressBoard.for_addressee()
    |> Enum.map(&board_item_summary/1)
  end

  @bridge_prefix "compromise-bridge:"

  defp compromise_work_for(actor) do
    planes = plane_scopes_of(actor)

    Crane.AddressBoard.all_pending()
    |> Enum.filter(fn item ->
      String.starts_with?(Map.get(item, "source_id") || "", @bridge_prefix) and
        bridge_relevant?(item, actor, planes)
    end)
    |> Enum.map(&board_item_summary/1)
  end

  defp bridge_relevant?(item, actor, planes) do
    ctx = map_context(item)
    scope = ctx["scope"]
    topic = ctx["topic"]

    scope == "global" or scope in planes or
      (is_binary(topic) and is_binary(scope) and holds_position?(topic, actor, scope))
  end

  defp holds_position?(topic, actor, scope) do
    CouncilServer.position_of(topic, actor, scope) != nil
  rescue
    e ->
      FailSoft.record("governance_board.holds_position", e)
      false
  catch
    :exit, reason ->
      FailSoft.record("governance_board.holds_position", {:exit, reason})
      false
  end

  defp open_work_for(actor) do
    domains = specialization_of(actor)

    Crane.AddressBoard.all_pending()
    |> Enum.filter(&open_actor_work?/1)
    |> Enum.map(fn item ->
      picks = pickups_of(item)
      overlap = tag_overlap(item, domains)

      item
      |> board_item_summary()
      |> Map.merge(%{
        picked_up_by: Enum.map(picks, &Map.take(&1, ["actor", "since", "note"])),
        pickup_count: length(picks),
        tags: Map.get(item, "tags") || [],
        matches_my_specialization: overlap
      })
    end)
    |> Enum.sort_by(&{-length(&1.matches_my_specialization), &1.pickup_count})
  end

  defp open_actor_work?(item) do
    Map.get(item, "role") == "actor" and
      Map.get(item, "status") == "pending" and
      is_nil(Map.get(item, "addressee"))
  end

  defp specialization_of(actor) do
    case Crane.ExpertiseDirectoryServer.get_soul(actor) do
      soul when is_map(soul) ->
        (Map.get(soul, :capabilities, []) ++ Map.get(soul, :tags, []))
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.downcase/1)
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  rescue
    e ->
      FailSoft.record("governance_board.specialization_of", e)
      MapSet.new()
  catch
    :exit, reason ->
      FailSoft.record("governance_board.specialization_of", {:exit, reason})
      MapSet.new()
  end

  defp tag_overlap(item, domains) do
    (Map.get(item, "tags") || [])
    |> Enum.filter(&is_binary/1)
    |> Enum.filter(&MapSet.member?(domains, String.downcase(&1)))
  end

  defp pickups_of(item) do
    case Map.get(item, "pickups") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp board_item_summary(item) do
    ctx = map_context(item)

    %{
      id: item["id"],
      title: item["title"],
      status: item["status"],
      source_id: item["source_id"],
      addressee: item["addressee"],
      claimed_by: item["claimed_by"],
      claim: Crane.AddressBoard.claim_liveness(item),
      assignment: Map.get(item, "assignment"),
      next_step: item["next_step"],
      opened: item["created"],
      topic: ctx["topic"],
      scope: ctx["scope"]
    }
  end

  defp map_context(item) do
    case Map.get(item, "context") do
      ctx when is_map(ctx) -> ctx
      _ -> %{}
    end
  end

  defp discussion_summary(subject) do
    OpinionServer.discussion_summary(OpinionServer, subject)
  rescue
    e ->
      FailSoft.record("governance_board.discussion_summary", e)
      nil
  catch
    :exit, reason ->
      FailSoft.record("governance_board.discussion_summary", {:exit, reason})
      nil
  end

  defp groups_for(actor) do
    if Crane.Groups.enabled?() do
      live = Crane.GroupsServer.list(Crane.GroupsServer)
      {mine, others} = Enum.split_with(live, &(actor in &1.members))

      %{
        mine: Enum.map(mine, &group_summary(&1, actor)),
        open: Enum.map(others, &group_summary(&1, actor))
      }
    end
  end

  defp group_summary(group, actor) do
    summary = Crane.Groups.summary(group)

    Map.merge(summary, %{
      i_am_member: actor in group.members,
      i_am_leader: summary.leader == actor
    })
  end

  defp group_scopes_of(actor) do
    Crane.GroupsServer.groups_of(Crane.GroupsServer, actor)
    |> Enum.map(&"group:#{&1.id}")
  rescue
    e ->
      FailSoft.record("governance_board.group_scopes_of", e)
      []
  catch
    :exit, reason ->
      FailSoft.record("governance_board.group_scopes_of", {:exit, reason})
      []
  end

  defp plane_scopes_of(actor) do
    Crane.Planes.list()
    |> Enum.filter(fn plane -> actor in Crane.Planes.member_ids_of(plane.id) end)
    |> Enum.map(&"plane:#{&1.id}")
  rescue
    e ->
      FailSoft.record("governance_board.plane_scopes_of", e)
      []
  catch
    :exit, reason ->
      FailSoft.record("governance_board.plane_scopes_of", {:exit, reason})
      []
  end

  defp overview_budget do
    case Application.get_env(:crane, :governance_board_overview_chars) do
      n when is_integer(n) and n > 0 -> n
      :infinity -> :infinity
      _ -> Crane.LlmPrompt.observation_clip()
    end
  end

  defp fits?(_term, :infinity), do: true
  defp fits?(term, budget), do: size_of(term) <= budget

  defp size_of(term) do
    case Jason.encode(term) do
      {:ok, json} -> String.length(json)
      _ -> term |> inspect(limit: :infinity) |> String.length()
    end
  end

  @reopen "section: <name> shows that section's items in full (offset: continues); " <>
            "id: <item id> shows one item in full, with its context."

  defp overview(board), do: overview(board, overview_budget())
  @doc false
  def overview(board, budget) do
    board
    |> Map.delete(:unavailable)
    |> overview_of(budget)
    |> mark_unavailable(unavailable_of(board))
  end

  defp mark_unavailable(rendered, u) when map_size(u) == 0, do: rendered

  defp mark_unavailable(rendered, u) do
    reasons = Map.new(u, fn {section, %{reason: r}} -> {section, r} end)

    note =
      "NOT READ (failed, not empty): " <>
        Enum.map_join(reasons, "; ", fn {section, r} -> "#{section} — #{r}" end) <>
        ". Those sections could not be loaded; do not conclude they are empty. Retry the board. "

    rendered
    |> Map.put(:unavailable, reasons)
    |> then(fn r ->
      if is_map(Map.get(r, :counts)),
        do:
          Map.update!(
            r,
            :counts,
            &Map.merge(&1, Map.new(u, fn {section, _} -> {to_string(section), "unavailable"} end))
          ),
        else: r
    end)
    |> Map.update(:note, note, &(note <> &1))
  end

  defp overview_of(board, budget) do
    full = Map.put(board, :view, "full")

    if fits?(full, budget) do
      full
    else
      counts = Map.new(@sections, &{&1, count(section_of(board, &1))})

      [:compact, :digest, :slim]
      |> Stream.map(&condensed(board, counts, &1))
      |> Enum.find(&fits?(&1, budget))
      |> Kernel.||(index(board, counts))
    end
  end

  @notes %{
    compact:
      "Overview: every item is listed, one row each; unset and zero fields are left out and long text " <>
        "is cut to its first sentence. ",
    digest:
      "Overview: items of the same shape are grouped (count, opened range, every id); one-off items are " <>
        "single rows with their essentials. Nothing is left out. ",
    slim:
      "Overview: items of the same shape are grouped (count, opened range, the first ids); one-off items " <>
        "show id, title and status only. Every item is counted. "
  }

  defp condensed(board, counts, level) do
    @sections
    |> Map.new(fn s -> {String.to_atom(s), rows(level, s, section_of(board, s))} end)
    |> Map.merge(%{
      actor: board.actor,
      view: to_string(level),
      counts: counts,
      note: @notes[level] <> @reopen
    })
  end

  defp index(board, counts) do
    %{
      actor: board.actor,
      view: "index",
      counts: counts,
      oldest: Map.new(@sections, fn s -> {s, oldest(section_of(board, s))} end),
      note: "The board is too large to list here even grouped. " <> @reopen
    }
  end

  defp section_of(board, s), do: Map.get(board, String.to_atom(s))

  defp count(nil), do: 0
  defp count(list) when is_list(list), do: length(list)
  defp count(%{} = groups), do: groups |> Map.values() |> Enum.map(&count/1) |> Enum.sum()
  defp count(_), do: 0

  defp oldest(list) when is_list(list) do
    list
    |> Enum.map(&Map.get(&1, :opened))
    |> Enum.filter(&is_binary/1)
    |> Enum.min(fn -> nil end)
  end

  defp oldest(_), do: nil

  defp rows(:compact, "groups", groups), do: groups

  defp rows(_level, "groups", groups) when is_map(groups),
    do:
      Map.new(groups, fn {k, list} ->
        {k, Enum.map(list || [], &(Map.get(&1, :id) || Map.get(&1, "id")))}
      end)

  defp rows(:compact, _section, items) when is_list(items),
    do: Enum.map(items, &row(:compact, &1))

  defp rows(level, _section, items) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.group_by(fn {item, _i} -> shape_of(item) end)
    |> Enum.sort_by(fn {_shape, [{_, first_i} | _]} -> first_i end)
    |> Enum.map(fn
      {_shape, [{one, _}]} -> row(level, one)
      {shape, members} -> group_row(level, shape, Enum.map(members, &elem(&1, 0)))
    end)
  end

  defp rows(_level, _section, other), do: other

  @digest_fields [
    :id,
    :kind,
    :title,
    :question,
    :status,
    :votes,
    :my_position,
    :opened,
    :next_step,
    :claimed_by,
    :matches_my_specialization,
    :pickup_count,
    :stances,
    :subject
  ]
  @slim_fields [:id, :kind, :title, :status, :votes]
  @settled ~w(done done_verified closed resolved cancelled)

  defp row(level, item) do
    compact =
      item
      |> votes()
      |> Enum.reject(fn {k, v} ->
        blank?(v) or (k == :imminent and v == false) or (k == :pickup_count and v == 0)
      end)
      |> Map.new(fn
        {k, v} when k in [:next_step, :question] and is_binary(v) -> {k, first_sentence(v)}
        {:discussion, %{opinions: o, voices: n}} -> {:discussion, "#{o} opinions, #{n} voices"}
        {:subject, %{} = subj} -> {:subject, compact_subject(subj)}
        kv -> kv
      end)

    case level do
      :compact -> compact
      :digest -> compact |> Map.take(@digest_fields) |> drop_settled_next_step()
      :slim -> Map.take(compact, @slim_fields)
    end
  end

  defp drop_settled_next_step(%{status: s} = row) when s in @settled,
    do: Map.delete(row, :next_step)

  defp drop_settled_next_step(row), do: row

  defp votes(%{assent: a, dissent: d, abstain: x} = item) do
    v = if a + d + x == 0, do: "none yet", else: "assent #{a}, dissent #{d}, abstain #{x}"
    item |> Map.drop([:assent, :dissent, :abstain]) |> Map.put(:votes, v)
  end

  defp votes(item), do: item

  defp compact_subject(subj) do
    readable =
      subj
      |> Map.take(["question", "scope", "title", "summary", "action", "target", "rationale"])
      |> Map.new(fn {k, v} -> {k, if(is_binary(v), do: first_sentence(v), else: v)} end)

    if map_size(readable) > 0,
      do: readable,
      else: "fields: " <> (subj |> Map.keys() |> Enum.map_join(", ", &to_string/1))
  end

  defp blank?(v), do: v in [nil, [], "", %{}] or v == %{opinions: 0, voices: 0}

  @sentence_max 160

  defp first_sentence(text) do
    s = text |> String.split(~r/(?<=[.!?])\s/, parts: 2) |> hd()
    if String.length(s) > @sentence_max, do: String.slice(s, 0, @sentence_max) <> "…", else: s
  end

  defp shape_of(%{kind: kind} = p),
    do:
      {:pipeline, kind, get_in_subject(p, "question"), Map.get(p, :my_position), votes(p)[:votes]}

  defp shape_of(%{question: q, stances: _} = t), do: {:topic, t.id, q}

  defp shape_of(item),
    do:
      {:item, Map.get(item, :status), title_stem(Map.get(item, :title)),
       Map.get(item, :addressee)}

  defp get_in_subject(%{subject: %{} = s}, k), do: s[k]
  defp get_in_subject(_, _), do: nil

  defp title_stem(t) when is_binary(t),
    do: t |> String.replace(~r/\s*\([^)]*\)\s*$/, "") |> String.replace(~r/[\s#:-]*\d+\s*$/, "")

  defp title_stem(t), do: t

  @slim_ids 3

  defp group_row(level, shape, members) do
    first = hd(members)
    dates = members |> Enum.map(&Map.get(&1, :opened)) |> Enum.filter(&is_binary/1) |> Enum.sort()
    ids = Enum.map(members, & &1.id)

    base =
      case shape do
        {:pipeline, kind, question, mine, votes} ->
          %{kind: kind, question: question, votes: votes, my_position: mine}

        {:item, status, stem, addressee} ->
          %{title: stem, status: status, addressee: addressee, tags: Map.get(first, :tags)}

        _ ->
          %{}
      end

    ids =
      if level == :slim and length(ids) > @slim_ids,
        do: Enum.take(ids, @slim_ids) ++ ["… #{length(ids) - @slim_ids} more"],
        else: ids

    base
    |> Map.merge(%{
      count: length(members),
      opened: if(dates == [], do: nil, else: "#{hd(dates)} … #{List.last(dates)}"),
      ids: ids
    })
    |> Enum.reject(fn {_k, v} -> blank?(v) end)
    |> Map.new()
  end

  defp section_page(board, section, offset) when section in @sections do
    case Map.get(unavailable_of(board), String.to_atom(section)) do
      %{reason: reason, kind: kind} ->
        {:error, failure_class(kind),
         "section #{inspect(section)} could not be read (#{reason}). " <>
           "This is a read failure, not an empty section: do not conclude it is empty; retry."}

      nil ->
        section_items(board, section, offset)
    end
  end

  defp section_page(_board, section, _offset),
    do:
      {:error, :schema,
       "unknown section #{inspect(section)}; one of: #{Enum.join(@sections, ", ")}"}

  defp failure_class(:timeout), do: :timeout
  defp failure_class(_), do: :execution

  defp section_items(board, section, offset) do
    items = Map.get(board, String.to_atom(section))
    offset = offset |> to_int() |> max(0)

    case items do
      list when is_list(list) ->
        budget = overview_budget()
        rest = Enum.drop(list, offset)
        shown = take_fitting(rest, budget)
        next = offset + length(shown)

        {:ok,
         %{
           actor: board.actor,
           section: section,
           total: length(list),
           offset: offset,
           items: shown,
           next:
             if(next < length(list),
               do: "#{length(list) - next} more: section: \"#{section}\", offset: #{next}",
               else: "end of section"
             )
         }}

      other ->
        {:ok, %{actor: board.actor, section: section, items: other}}
    end
  end

  defp take_fitting([], _budget), do: []

  defp take_fitting([first | rest], budget) do
    Enum.reduce_while(rest, [first], fn item, acc ->
      next = acc ++ [item]
      if fits?(%{items: next}, budget), do: {:cont, next}, else: {:halt, acc}
    end)
  end

  defp one_item(board, id) do
    found =
      @sections
      |> Enum.flat_map(fn s ->
        case Map.get(board, String.to_atom(s)) do
          list when is_list(list) -> Enum.map(list, &{s, &1})
          %{} = groups -> groups |> Map.values() |> List.flatten() |> Enum.map(&{s, &1})
          _ -> []
        end
      end)
      |> Enum.find(fn {_s, item} -> to_string(Map.get(item, :id) || Map.get(item, "id")) == id end)

    case found do
      {section, item} ->
        {:ok, %{actor: board.actor, section: section, item: with_source(item)}}

      nil ->
        case unavailable_of(board) do
          u when map_size(u) == 0 ->
            {:error, :not_found,
             "no item #{inspect(id)} on your board (it may be closed, or out of your scope)"}

          u ->
            names = u |> Map.keys() |> Enum.map_join(", ", &to_string/1)

            reasons =
              Enum.map_join(u, "; ", fn {section, %{reason: r}} -> "#{section} — #{r}" end)

            {:error, :execution,
             "item #{inspect(id)} is not on the sections that could be read, but #{names} could not be read " <>
               "(#{reasons}): the lookup is inconclusive, not a not-found. Retry."}
        end
    end
  end

  defp with_source(%{id: id} = item) when is_binary(id) do
    case safe_get(id) do
      %{} = raw ->
        Map.merge(
          item,
          Map.new(Map.take(raw, ["context", "tags", "priority", "updated", "created"]), fn {k, v} ->
            {String.to_atom(k), v}
          end)
        )

      _ ->
        item
    end
  end

  defp with_source(item), do: item

  defp safe_get(id) do
    Crane.AddressBoard.get(id)
  rescue
    e ->
      FailSoft.record("governance_board.safe_get", e)
      nil
  catch
    :exit, reason ->
      FailSoft.record("governance_board.safe_get", {:exit, reason})
      nil
  end

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  defp to_int(n) when is_integer(n), do: n

  defp to_int(s) when is_binary(s),
    do:
      (case Integer.parse(String.trim(s)) do
         {n, _} -> n
         :error -> 0
       end)

  defp to_int(_), do: 0

  defp day_of(nil), do: nil
  defp day_of(%DateTime{} = dt), do: dt |> DateTime.to_date() |> Date.to_iso8601()
  defp day_of(iso) when is_binary(iso), do: String.slice(iso, 0, 10)
  defp day_of(_), do: nil

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable, "cannot resolve the acting actor from this job's context"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    e ->
      FailSoft.record("governance_board.job_actor_id", e)
      nil
  catch
    :exit, reason ->
      FailSoft.record("governance_board.job_actor_id", {:exit, reason})
      nil
  end
end
