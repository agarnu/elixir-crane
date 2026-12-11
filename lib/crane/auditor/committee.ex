# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Committee do
  @moduledoc """
  Runs a committee of audit seats over one brief and turns their answers into a single result.
  Round one is blind; later rounds show each seat the other seats' previous positions.
  Deliberation stops when the seats are unanimous, when a repeated disagreement among
  unmovable seats is detected, or when the round limit is reached, and the outcome is then a
  majority verdict or an escalation. Each seat must answer with one JSON object, which is
  requested again once if unreadable, and failed or unreadable answers count as abstentions.
  Corrections are reported only when a majority of seats endorse them.
  - deliberate/3 accepts options including max_rounds, parallel, seat_timeout_ms, record, and
    on_emergency.
  - check_committee/1 requires at least three seats and an odd count.
  """

  require Logger

  alias Crane.Governance.VoteTally

  @verdicts ~w(ratify correct escalate)
  @position_keys ~w(verdict confidence summary findings corrections recommendations crux crux_evidence movable emergency)
  @default_max_rounds 3

  @type seat :: %{
          id: String.t(),
          model: String.t(),
          ask: ([map()] -> {:ok, String.t()} | {:error, term()})
        }
  @type position :: %{
          seat: String.t(),
          verdict: :ratify | :correct | :escalate | :abstain,
          confidence: float() | nil,
          summary: String.t() | nil,
          findings: [map()],
          corrections: [map()],
          recommendations: [String.t()],
          crux: String.t() | nil,
          crux_evidence: [String.t()],
          movable: boolean(),
          emergency: map() | nil,
          raw: String.t() | nil,
          error: term() | nil
        }

  @spec deliberate(map(), [seat()], keyword()) :: {:ok, map()} | {:error, term()}
  def deliberate(brief, seats, opts \\ []) when is_map(brief) and is_list(seats) do
    with :ok <- check_committee(seats) do
      max_rounds = Keyword.get(opts, :max_rounds, @default_max_rounds)
      record = Keyword.get(opts, :record, fn _ -> :ok end)
      on_emergency = Keyword.get(opts, :on_emergency, fn _seat, _e -> :ok end)

      ask =
        asker(Keyword.get(opts, :parallel, false), Keyword.get(opts, :seat_timeout_ms, 300_000))

      run_rounds(brief, seats, 1, max_rounds, [], record, on_emergency, ask)
    end
  end

  defp asker(false, _timeout), do: fn seats, ask_one -> Enum.map(seats, ask_one) end

  defp asker(true, timeout) do
    fn seats, ask_one ->
      seats
      |> Task.async_stream(ask_one, timeout: timeout, on_timeout: :kill_task, ordered: true)
      |> Enum.zip(seats)
      |> Enum.map(fn
        {{:ok, position}, _seat} -> position
        {{:exit, reason}, seat} -> abstain(seat.id, nil, {:ask_failed, {:exit, reason}})
      end)
    end
  end

  @spec check_committee([term()]) :: :ok | {:error, :even_committee | :too_few_seats}
  def check_committee(seats) do
    n = length(seats)

    cond do
      n < 3 -> {:error, :too_few_seats}
      rem(n, 2) == 0 -> {:error, :even_committee}
      true -> :ok
    end
  end

  defp run_rounds(brief, seats, round, max_rounds, rounds, record, on_emergency, ask) do
    prev = List.last(rounds)
    positions = ask.(seats, &ask_seat(&1, brief, round, prev, record, on_emergency))
    rounds = rounds ++ [positions]
    calls = length(seats) * round

    cond do
      unanimous?(positions) ->
        {:ok,
         result(
           :unanimous,
           positions,
           rounds,
           %{kind: nil, mutually_exclusive_read: false},
           seats,
           calls
         )}

      round >= 2 and impasse?(prev, positions) ->
        {:ok, fallback(positions, rounds, :unmovable, seats, calls)}

      round >= max_rounds ->
        {:ok, fallback(positions, rounds, :exhausted, seats, calls)}

      true ->
        run_rounds(brief, seats, round + 1, max_rounds, rounds, record, on_emergency, ask)
    end
  end

  defp ask_seat(seat, brief, round, prev, record, on_emergency) do
    messages = messages(brief, seat, round, prev)
    vocab = vocabulary(brief)

    position =
      case safe_ask(seat, messages) do
        {:ok, text} ->
          case parse(text, vocab) do
            {:ok, pos} -> Map.merge(pos, %{seat: seat.id, raw: text, error: nil})
            {:error, reason} -> retry_once(seat, messages, text, reason, vocab)
          end

        {:error, reason} ->
          abstain(seat.id, nil, {:ask_failed, reason})
      end

    record.(%{
      kind: :position,
      round: round,
      seat: seat.id,
      model: seat.model,
      position: Map.drop(position, [:raw]),
      raw: position.raw
    })

    case position.emergency do
      %{"freeze" => true} = e -> safe_emergency(on_emergency, seat.id, e)
      %{freeze: true} = e -> safe_emergency(on_emergency, seat.id, e)
      _ -> :ok
    end

    position
  end

  defp retry_once(seat, messages, first_text, first_reason, vocab) do
    fix = %{
      role: "user",
      content:
        "Your previous answer could not be read as the required JSON object (#{inspect(first_reason)}). " <>
          "Answer again with ONLY the JSON object, no prose, no code fence."
    }

    case safe_ask(seat, messages ++ [%{role: "assistant", content: first_text}, fix]) do
      {:ok, text} ->
        case parse(text, vocab) do
          {:ok, pos} -> Map.merge(pos, %{seat: seat.id, raw: text, error: nil})
          {:error, reason} -> abstain(seat.id, text, {:unparseable, reason})
        end

      {:error, reason} ->
        abstain(seat.id, first_text, {:ask_failed, reason})
    end
  end

  defp safe_ask(%{ask: ask}, messages) when is_function(ask, 1) do
    case ask.(messages) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      {:ok, other} -> {:error, {:bad_reply, other}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_reply, other}}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_emergency(fun, seat_id, e) do
    fun.(seat_id, e)
  rescue
    err -> Logger.warning("[auditor] emergency callback failed: #{Exception.message(err)}")
  catch
    :exit, reason -> Logger.warning("[auditor] emergency callback exited: #{inspect(reason)}")
  end

  defp abstain(seat_id, raw, error) do
    %{
      seat: seat_id,
      verdict: :abstain,
      confidence: nil,
      summary: nil,
      findings: [],
      corrections: [],
      recommendations: [],
      crux: nil,
      crux_evidence: [],
      movable: true,
      emergency: nil,
      raw: raw,
      error: error
    }
  end

  @doc false
  def unanimous?(positions) do
    n = length(positions)
    voting = Enum.reject(positions, &(&1.verdict == :abstain))

    case voting |> Enum.map(& &1.verdict) |> Enum.uniq() do
      [_one] ->
        VoteTally.unanimous?(
          VoteTally.new(length(voting), 0, n - length(voting)),
          VoteTally.seats_floor(n)
        )

      _ ->
        false
    end
  end

  @doc false
  def impasse?(prev, positions) when is_list(prev) and is_list(positions) do
    voting = Enum.reject(positions, &(&1.verdict == :abstain))
    distinct = voting |> Enum.map(& &1.verdict) |> Enum.uniq()
    prev_by_seat = Map.new(prev, &{&1.seat, &1.verdict})

    disagreement? = length(distinct) > 1
    unchanged? = Enum.all?(positions, fn p -> Map.get(prev_by_seat, p.seat) == p.verdict end)
    all_unmovable? = voting != [] and Enum.all?(voting, &(&1.movable == false))

    disagreement? and unchanged? and all_unmovable?
  end

  def impasse?(_, _), do: false

  @doc false
  def mutually_exclusive_read?(positions) do
    voting = Enum.reject(positions, &(&1.verdict == :abstain))

    for a <- voting, b <- voting, a.seat < b.seat, a.verdict != b.verdict, reduce: false do
      acc ->
        acc or
          MapSet.intersection(MapSet.new(a.crux_evidence), MapSet.new(b.crux_evidence))
          |> MapSet.size() > 0
    end
  end

  defp fallback(positions, rounds, impasse_kind, seats, calls) do
    n = length(positions)
    voting = Enum.reject(positions, &(&1.verdict == :abstain))
    counted = length(voting)
    counts = Enum.frequencies_by(voting, & &1.verdict)

    winner =
      counts
      |> Enum.filter(fn {_v, c} ->
        VoteTally.met?(
          :majority,
          VoteTally.new(c, counted - c, n - counted),
          VoteTally.seats_floor(n)
        )
      end)
      |> Enum.map(&elem(&1, 0))
      |> List.first()

    impasse = %{kind: impasse_kind, mutually_exclusive_read: mutually_exclusive_read?(positions)}

    case winner do
      nil -> result(:escalated, positions, rounds, impasse, seats, calls)
      _verdict -> result(:majority, positions, rounds, impasse, seats, calls)
    end
  end

  defp result(basis, positions, rounds, impasse, seats, calls) do
    n = length(positions)
    voting = Enum.reject(positions, &(&1.verdict == :abstain))

    verdict =
      case basis do
        :unanimous ->
          hd(voting).verdict

        :majority ->
          voting |> Enum.frequencies_by(& &1.verdict) |> Enum.max_by(&elem(&1, 1)) |> elem(0)

        :escalated ->
          :escalate
      end

    majority_seats =
      case basis do
        :unanimous -> voting
        :majority -> Enum.filter(voting, &(&1.verdict == verdict))
        :escalated -> []
      end

    dissent = Enum.reject(positions, fn p -> p.verdict == verdict and p.verdict != :abstain end)

    %{
      basis: basis,
      verdict: verdict,
      rounds: rounds,
      rounds_run: length(rounds),
      final: positions,
      dissent: dissent,
      impasse: impasse,
      corrections: endorsed_corrections(positions, n),
      corrections_proposed: positions |> Enum.flat_map(& &1.corrections) |> Enum.uniq(),
      recommendations: positions |> Enum.flat_map(& &1.recommendations) |> Enum.uniq(),
      findings: positions |> Enum.flat_map(& &1.findings) |> Enum.uniq(),
      majority_seats: Enum.map(majority_seats, & &1.seat),
      seats: Enum.map(seats, &%{id: &1.id, model: &1.model}),
      calls: calls
    }
  end

  @doc false
  def endorsed_corrections(positions, n) do
    counted = Enum.count(positions, &(&1.verdict != :abstain))
    floor = VoteTally.seats_floor(n)

    positions
    |> Enum.flat_map(fn p -> p.corrections |> Enum.map(&{correction_key(&1), &1, p.seat}) end)
    |> Enum.group_by(fn {key, _c, _seat} -> key end)
    |> Enum.filter(fn {_key, entries} ->
      endorsers = entries |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> length()
      VoteTally.met?(:majority, VoteTally.new(endorsers, counted - endorsers, n - counted), floor)
    end)
    |> Enum.map(fn {_key, [{_k, c, _s} | _] = entries} ->
      Map.put(c, "endorsed_by", entries |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort())
    end)
  end

  defp correction_key(c) when is_map(c) do
    {to_string(c["lever"] || c[:lever] || ""), to_string(c["target"] || c[:target] || "")}
  end

  @doc false
  def messages(brief, seat, round, prev) do
    system = brief[:charter] || brief["charter"] || ""

    user =
      [
        "AUDIT #{brief[:kind] || "review"} — scope #{brief[:scope] || "global"} — you are Seat #{seat.id}, round #{round}.",
        "",
        "QUESTION:",
        to_string(brief[:question] || ""),
        "",
        "EVIDENCE (cite by id):",
        render_evidence(brief[:evidence] || []),
        "",
        peers_block(round, prev, seat.id),
        brief[:format] || format_block()
      ]
      |> Enum.join("\n")

    [%{role: "system", content: system}, %{role: "user", content: user}]
  end

  defp render_evidence(items) do
    Enum.map_join(items, "\n\n", fn e ->
      id = e[:id] || e["id"]
      text = e[:text] || e["text"]
      "[#{id}] #{text}"
    end)
  end

  defp peers_block(1, _prev, _me),
    do: "This is the BLIND round: you have not seen the other seats' positions."

  defp peers_block(round, prev, me) do
    peers =
      (prev || [])
      |> Enum.reject(&(&1.seat == me))
      |> Enum.map_join("\n", fn p ->
        "Seat #{p.seat}: verdict=#{p.verdict}#{if p.confidence, do: " (confidence #{p.confidence})", else: ""} — " <>
          "#{p.summary || "(no summary)"} | crux: #{p.crux || "(none stated)"} " <>
          "[#{Enum.join(p.crux_evidence, ", ")}] | movable: #{p.movable}" <>
          if(p.corrections != [], do: " | proposes: #{inspect(p.corrections)}", else: "")
      end)

    mine =
      (prev || [])
      |> Enum.find(&(&1.seat == me))
      |> case do
        nil -> ""
        p -> "Your own previous verdict: #{p.verdict} — #{p.summary || ""}"
      end

    "ROUND #{round}: the other seats' positions from the previous round were:\n#{peers}\n#{mine}\n" <>
      "Re-examine the evidence. Move if — and only if — a peer's reading is better supported. " <>
      "If you now hold your position as final, say movable: false and name the crux you cannot concede."
  end

  defp format_block do
    """
    ANSWER FORMAT — one JSON object, nothing else:
    {"verdict": "ratify" | "correct" | "escalate",
     "confidence": 0.0-1.0,
     "summary": "one or two sentences",
     "findings": [{"evidence": "E1", "finding": "..."}],
     "corrections": [{"lever": "<one of: freeze | unfreeze | release_freeze | kill_job | revoke_privilege | release_cascade_hold | hold_correlations | withdraw_petition | set_guard_mode | clear_audit_gate | extend_audit_gate | restore_pipeline | override_pipeline>", "target": "<id or selector>", "reason": "..."}],
     "recommendations": ["longer-term actions for the system's own specialists"],
     "crux": "the one reading of the evidence your verdict turns on",
     "crux_evidence": ["E1"],
     "movable": true | false,
     "emergency": {"freeze": false, "reason": null}}
    "ratify" = the audited acts stand; "correct" = at least one listed correction should be enacted now;
    "escalate" = the committee cannot settle this and the operator must. Corrections are ONLY for stopping an
    ongoing crisis or preventing its immediate return; anything longer-term goes in recommendations.
    """
  end

  defp vocabulary(brief) do
    case brief[:verdicts] do
      [_ | _] = vs -> Enum.map(vs, &to_string/1)
      _ -> nil
    end
  end

  @doc false
  def parse(text, vocab \\ nil)

  def parse(text, vocab) when is_binary(text) do
    allowed = vocab || @verdicts

    case Crane.RoutedCompletion.decode_object(text) do
      {:ok, %{"verdict" => v} = m} when is_binary(v) ->
        if v in allowed, do: {:ok, position_from(m, v, vocab)}, else: {:error, {:bad_verdict, v}}

      {:ok, %{"verdict" => v}} ->
        {:error, {:bad_verdict, v}}

      {:ok, _} ->
        {:error, :missing_verdict}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp position_from(m, v, vocab) do
    position = %{
      verdict: if(vocab, do: v, else: String.to_existing_atom(v)),
      confidence: num(m["confidence"]),
      summary: str(m["summary"]),
      findings: list_of_maps(m["findings"]),
      corrections: list_of_maps(m["corrections"]),
      recommendations: m["recommendations"] |> List.wrap() |> Enum.filter(&is_binary/1),
      crux: str(m["crux"]),
      crux_evidence: m["crux_evidence"] |> List.wrap() |> Enum.map(&to_string/1),
      movable: m["movable"] != false,
      emergency: if(is_map(m["emergency"]), do: m["emergency"], else: nil)
    }

    if vocab, do: Map.put(position, :extra, Map.drop(m, @position_keys)), else: position
  end

  defp num(n) when is_number(n), do: n / 1
  defp num(_), do: nil
  defp str(s) when is_binary(s), do: s
  defp str(_), do: nil
  defp list_of_maps(l) when is_list(l), do: Enum.filter(l, &is_map/1)
  defp list_of_maps(_), do: []
end
