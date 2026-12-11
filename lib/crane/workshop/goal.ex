# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Workshop.Goal do
  @moduledoc """
  Builds the prompts for a workshop, the bounded group deliberation that a need can be
  escalated to. For each round (proposing, reviewing, converging) it renders the need, what
  has already been tried, the other participants, and the doors that fit the need's kind, and
  it keeps the rendered text within a fixed size. It decides nothing itself: each proposal is
  one typed product for one door, and that door's own governance makes the decision.
  - max/0 and product_max/0 give the size limits for the rendered goal and for a product
  - doors_for/2 lists the registered doors that fit a need kind, plus close
  - proposing/2 and proposing/3 render the proposing-round prompt
  - reviewing/3 renders the reviewing-round prompt
  - converging/3 renders the converging-round prompt
  """

  alias Crane.Workshop

  @max 4000
  @product_max 700
  @note_max 240
  @examples %{
    "script" =>
      ~s({"door":"script","name":"pdf_tables","runtime":"python","source":"<the code>","description":"<what it does, one line>","capabilities":["<a short task phrase>"]}),
    "soul" =>
      ~s({"door":"soul","section":"<an existing section of your own soul>","content":"<the new text>","why":"<one line>","evidence":["<job or notebook id>"]}),
    "role" => ~s({"door":"role","body":"<your role document>","purpose":"<one line>"}),
    "form" => ~s({"door":"form","key":"<caller>:<8 hex routine key>","kind":"prefetch"}),
    "experiment" =>
      ~s({"door":"experiment","design":{"question":"<what is compared>", "...":"the design fields its refusal names"}}),
    "code" =>
      ~s({"door":"code","need":"<what is wrong and where the evidence is, 40+ chars>","evidence":["<job, event or trace id>"],"paths":["<optional hint>"]}),
    "close" =>
      ~s({"door":"close","resolution":"moot | duplicate | already_met | not_actionable","evidence":"<what shows it: an id, a path, a count; 20+ chars>"})
  }

  @what %{
    "script" => "a published script others call; peers petition-vote it",
    "soul" => "one section of your own soul; the soul arbiter decides",
    "role" => "your own role document; yours to write",
    "form" => "a prefetch form for a recurring routine; peers decide",
    "experiment" => "a pre-registered comparison on live work",
    "code" =>
      "a tracked need for a code change; code-author drafts, a vote and the ladder decide",
    "spawn" => "a skill document for a new agency-0 actor; the spawn arbiter decides",
    "close" =>
      "nothing should change: the need is moot, a duplicate, already met or not actionable; it closes when another member gives this exact close a reasoned sound review"
  }
  @fit %{
    "gap:tool" => ~w(script code),
    "gap:skill" => ~w(spawn soul),
    "gap:actor" => ~w(spawn soul),
    "gap:capability" => ~w(script spawn code),
    "systemic_failure" => ~w(code script role),
    "routine" => ~w(form script),
    "self_review" => ~w(role soul experiment)
  }
  @fit_default ~w(script role form code)

  def max, do: @max

  def product_max, do: @product_max

  def doors_for(kind, registered) do
    fit = Map.get(@fit, kind, @fit_default) ++ ["close"]
    Enum.filter(fit, &(&1 in registered))
  end

  def proposing(w, actor, ctx \\ %{}) do
    id = w["id"]
    registered = registered(ctx)
    doors = doors_for(w["trace_kind"], registered)

    doors_text =
      case doors do
        [] when registered == [] ->
          "No door is registered on this node, so a contribute call will be refused. Decline and say so."

        [] ->
          "None of the doors that usually fit a #{w["trace_kind"]} need is registered here. Registered: #{Enum.join(registered, ", ")} — the contribute refusal names each door's fields."

        _ ->
          "Doors that fit a #{w["trace_kind"]} need (one example product each):\n" <>
            Enum.map_join(doors, "\n", fn d ->
              "- #{d} — #{@what[d]}. #{Map.get(@examples, d, "(its refusal names its fields)")}"
            end) <>
            if(registered -- doors == [],
              do: "",
              else: "\nAlso registered: #{Enum.join(registered -- doors, ", ")}."
            )
      end

    you =
      if actor == w["convener"],
        do:
          "You convened this workshop. You may contribute too; in round 3 you choose what goes to the door.",
        else: "You were invited (#{via_of(w, actor)})."

    fixed_head = head(w, actor, "1 of 3: proposing", ctx) <> "\n" <> you <> "\n"

    ask = """

    A proposal is ONE typed product for ONE door. The door's own governance decides it; this workshop decides nothing.
    #{doors_text}

    Write your own proposal without waiting for the others; you will see theirs in the next round.
    """

    ending = """

    End this job with exactly one of:
    - if you have a change to propose: workshop action=contribute workshop=#{id} summary="<one line: what it changes and why>" product=<one product as above>. A malformed product is refused with what to fix: fix it and call again (a second contribute replaces your first until the round ends).
    - if you have nothing to propose: workshop action=decline workshop=#{id} why="<what you looked at and why there is nothing>". Found nothing is information.
    Then call done.
    """

    compose(fixed_head, ask, "", ending, id)
  end

  def reviewing(w, actor, ctx \\ %{}) do
    id = w["id"]
    shown = Enum.reject(w["proposals"] || [], &(&1["by"] == actor))

    you =
      if actor == Workshop.adversary_of(w),
        do:
          "You are the adversarial reviewer: your job is to find what is wrong. `sound` is still the right verdict when nothing is.",
        else: "You contributed a proposal in round 1; review the others."

    body =
      shown
      |> Enum.map(fn prop ->
        "[#{prop["id"]}] by #{prop["by"]}, door #{prop["door"]}: #{prop["summary"]}\nproduct: " <>
          Workshop.clip(Workshop.canonical(prop["product"]), @product_max)
      end)
      |> Enum.join("\n\n")

    ask = """

    #{you}
    Proposals (#{length(shown)}):
    """

    ending = """

    For each proposal above, call workshop action=critique workshop=#{id} proposal=<its id> verdict=sound|flawed note="<the field or line your verdict rests on, and why>".
    - Say sound only if you would put your name to it as written: a sound review of exactly these bytes, with a note of at least #{Workshop.flawed_note_min()} characters, counts as your sign-off at its door. A sound without such a note is recorded but is no sign-off.
    - Say flawed with the line that is wrong and why (a note of at least #{Workshop.flawed_note_min()} characters).
    You do not see the other reviewers' verdicts, and a critique is final: it cannot be revised. Read the product before you call. When you have reviewed each proposal once, call done.
    """

    compose(head(w, actor, "2 of 3: reviewing", ctx), ask, body, ending, id)
  end

  def converging(w, actor, ctx \\ %{}) do
    id = w["id"]
    tally = Workshop.tally(w)
    leader = Workshop.runtime_leader(w)

    table =
      "| proposal | author | door | sound | flawed | summary |\n|---|---|---|---|---|---|\n" <>
        Enum.map_join(tally, "\n", fn t ->
          "| #{t["proposal"]} | #{t["by"]} | #{t["door"]} | #{t["sound"]} | #{t["flawed"]} | #{Workshop.clip(t["summary"], 120)} |"
        end)

    if_none =
      if leader,
        do:
          "If this job ends without finalize, the runtime sends #{leader} as written (it leads with at least 2 sound and no flawed review).",
        else:
          "No proposal leads with at least 2 sound and no flawed review: if this job ends without finalize, the workshop closes unmet and the trace stays open for others."

    dissents =
      case Enum.filter(w["reviews"] || [], &(&1["verdict"] == "flawed")) do
        [] ->
          "Dissents (flawed reviews): none.\n"

        fl ->
          "Dissents (flawed reviews), quoted in full:\n" <>
            Enum.map_join(fl, "\n", &"- #{&1["by"]} on #{&1["proposal"]}: \"#{&1["note"]}\"") <>
            "\n"
      end

    sound =
      (w["reviews"] || [])
      |> Enum.filter(&(&1["verdict"] == "sound"))
      |> Enum.map(fn r ->
        "- #{r["by"]} on #{r["proposal"]}" <>
          if(r["unreasoned"] == true,
            do: " (no stated reason: not a sign-off)",
            else: note(r["note"])
          )
      end)
      |> Enum.join("\n")

    body =
      table <>
        "\n\nSound reviews:\n" <>
        if(sound == "", do: "(none)", else: sound) <>
        "\n\nProposals:\n" <>
        Enum.map_join(w["proposals"] || [], "\n\n", fn prop ->
          "[#{prop["id"]}] by #{prop["by"]}, door #{prop["door"]}: #{prop["summary"]}\nproduct: " <>
            Workshop.clip(Workshop.canonical(prop["product"]), @product_max)
        end)

    ask = """

    You convened this workshop. Choose what goes to its door, on the evidence of the reviews.
    #{dissents}
    The tally (proposal, then the reviews and the products):
    """

    ending = """

    #{if_none}
    End this job with exactly one of:
    - to send one proposal as written: workshop action=finalize workshop=#{id} proposal=<its id> summary="<why this one>". Its sound reviews count as sign-offs at the door.
    - to send a merge: workshop action=finalize workshop=#{id} product=<the merged product> summary="<what you merged and why>". A merged product carries no sign-off: the door's electorate decides it fresh.
    - if nothing should go forward: call done and say why.
    """

    compose(head(w, actor, "3 of 3: converging", ctx), ask, body, ending, id)
  end

  defp head(w, actor, round, ctx) do
    now = Map.get(ctx, :now, DateTime.utc_now())
    t = w["trace"] || %{}
    roles = Map.get(ctx, :roles, %{})

    tried =
      case t["attempted"] || [] do
        [] ->
          "nobody yet"

        marks ->
          Enum.map_join(marks, "; ", fn m ->
            "#{m["actor"]}: #{m["outcome"]}" <>
              if(m["found_nothing"], do: " (looked, found nothing)", else: "") <> note(m["note"])
          end)
      end

    why =
      case w["convened_by"] do
        "runtime" ->
          "nobody took it alone at the lower tiers, and its stimulus reached the closer tier, so the runtime convened a group"

        by ->
          "#{by} convened it" <>
            if(is_binary(w["note"]) and w["note"] != "", do: ": " <> w["note"], else: "")
      end

    others =
      ([%{"actor" => w["convener"], "via" => "convener"}] ++ (w["invited"] || []))
      |> Enum.reject(&(&1["actor"] == actor))
      |> Enum.map_join("; ", fn i -> "#{i["actor"]} (#{i["via"]}#{role(roles, i["actor"])})" end)

    """
    WORKSHOP #{w["id"]}, round #{round}. You are #{actor}#{role(roles, actor)}.
    The need (trace #{w["trace_id"]}, kind #{w["trace_kind"]}, key #{w["trace_key"]}):
    #{w["need"] || "(no text)"}
    - open for #{open_hours(t["opened_at"], now)} h; raised #{1 + (t["recurrences"] || 0)} time(s); #{t["waiting_on"] || 0} plan node(s) wait on it; detected by #{list(t["detected_by"])}
    - already tried alone: #{tried}
    - why a group: #{why}
    - the others: #{if others == "", do: "(none)", else: others}
    """
  end

  defp compose(head, ask, body, ending, id) do
    fixed = String.length(head) + String.length(ask) + String.length(ending)

    marker =
      "(This goal is held to #{@max} chars and was cut; workshop action=read workshop=#{id} shows everything.)\n"

    full = head <> ask <> body <> ending

    cond do
      String.length(full) <= @max ->
        full

      fixed + String.length(marker) + 20 <= @max ->
        room = @max - fixed - String.length(marker) - 20
        marker <> head <> ask <> String.slice(body, 0, room) <> " [… cut]\n" <> ending

      true ->
        room = max(@max - String.length(ending) - 20, 0)
        String.slice(marker <> head <> ask, 0, room) <> " [… cut]\n" <> ending
    end
  end

  defp registered(ctx) do
    Map.get_lazy(ctx, :doors, fn ->
      Crane.Evolution.Door.modules() |> Map.keys() |> Enum.sort()
    end)
  rescue
    e ->
      Crane.FailSoft.record("workshop_goal.registered", e)
      []
  end

  defp via_of(w, actor) do
    case Enum.find(w["invited"] || [], &(&1["actor"] == actor)) do
      %{"via" => "interest"} -> "you declare an interest in this kind"
      %{"via" => "learned"} -> "you closed needs of this kind before"
      %{"via" => "affected"} -> "your own jobs met this; you have the first-hand record"
      %{"via" => "foothold"} -> "you claim part of this need"
      %{"via" => "neighbour"} -> "you work closely with the convener or the detector"
      %{"via" => "tried"} -> "you tried it alone; you know what failed"
      %{"via" => "widened"} -> "drawn at random to give the group three judging seats"
      _ -> "by the runtime"
    end
  end

  defp role(roles, actor) do
    case Map.get(roles, actor) do
      r when is_binary(r) and r != "" -> ", " <> Workshop.clip(r, 90)
      _ -> ""
    end
  end

  defp note(n) when is_binary(n) and n != "", do: " — " <> Workshop.clip(n, @note_max)
  defp note(_), do: ""

  defp list([]), do: "(unknown)"
  defp list(l) when is_list(l), do: Enum.join(l, ", ")
  defp list(_), do: "(unknown)"

  defp open_hours(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> Float.round(max(0, DateTime.diff(now, dt, :second)) / 3600, 1)
      _ -> "?"
    end
  end

  defp open_hours(_, _), do: "?"
end
