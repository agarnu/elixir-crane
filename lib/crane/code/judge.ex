# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Judge do
  @moduledoc """
  Judges proposed changes to crane's own code. For each proposal that has build evidence, it
  chooses an eligible judge seat, enqueues a judgment job for that actor, follows the job to
  completion, and parses the final VERDICT line as assent, dissent, or none. The result is
  recorded as a shadow verdict on the proposal, and a dissent with enough notes holds the
  proposal. The module runs in off, observe, or enact mode, and in observe mode it only
  records what would launch. Failures are recorded and do not propagate to callers.
  - mode/0 returns the effective mode, the lower of its own setting and the evolution mode.
  - tick/1 and consider/2 examine proposals whose status is proposed.
  - choose_seat/2 picks the first seat that is acting, agentic, and not an author of the
    proposal.
  - parse_verdict/1 reads the last non-empty line of a job's ending.
  """

  require Logger

  alias Crane.Governance.CodeProposal

  @stream "governance"
  @channel "wake"
  @max_steps 8
  @modes [:off, :observe, :enact]
  @acting ~w(active idle)
  @max_notes 4_000

  @spec mode() :: :off | :observe | :enact
  def mode do
    own =
      case Application.get_env(:crane, :code_judge_mode, :off) do
        m when m in @modes -> m
        _ -> :off
      end

    Enum.min_by([own, evolution_mode()], &Enum.find_index(@modes, fn m -> m == &1 end))
  end

  defp evolution_mode do
    case Crane.Evolution.mode() do
      m when m in @modes -> m
      _ -> :off
    end
  rescue
    _ -> :off
  end

  defp launch_mode do
    case mode() do
      :enact -> if enactable?(), do: :enact, else: :observe
      m -> m
    end
  end

  defp enactable? do
    Crane.Evolution.enactable?() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def seat, do: Application.get_env(:crane, :code_judge_seat, "analyst")

  def deputy, do: Application.get_env(:crane, :code_judge_deputy, "security-reviewer")

  def seats, do: [seat(), deputy()] |> Enum.filter(&is_binary/1) |> Enum.uniq()

  def max_steps, do: @max_steps

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if mode() == :off do
      %{examined: 0, mode: :off}
    else
      results =
        CodeProposal.list(status: "proposed")
        |> Enum.map(&safe_consider(&1["id"], opts))

      results
      |> Enum.frequencies()
      |> Map.new(fn {k, v} -> {k, v} end)
      |> Map.merge(%{examined: length(results), mode: mode()})
    end
  end

  @spec poke(String.t()) :: :ok
  def poke(id) when is_binary(id) do
    if mode() != :off, do: Crane.Background.start(:code_judge, fn -> safe_consider(id, []) end)
    :ok
  rescue
    e ->
      Crane.FailSoft.record("code_judge.poke", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_judge.poke", {:exit, reason})
      :ok
  end

  def poke(_), do: :ok

  defp safe_consider(id, opts) do
    consider(id, opts)
  rescue
    e ->
      Crane.FailSoft.record("code_judge.consider", e)
      :error
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_judge.consider", {:exit, reason})
      :error
  end

  @spec consider(String.t(), keyword()) :: atom()
  def consider(id, opts \\ []) do
    if mode() == :off do
      :off
    else
      :global.trans({{:code_judge, id}, self()}, fn -> step(id, opts) end)
    end
  end

  defp step(id, opts) do
    with {:ok, p} <- fetch(id),
         :ok <- if(p["status"] == "proposed", do: :ok, else: :not_proposed),
         :ok <- if(evidence_in?(p), do: :ok, else: :no_evidence),
         :ok <- if(is_map(p["shadow_verdict"]), do: :has_verdict, else: :ok) do
      case p["judge"] do
        %{"state" => "launched", "job" => job, "seat" => seat} -> follow(p, job, seat, opts)
        %{"state" => s} when s in ["recorded", "no_verdict", "skipped"] -> :done_before
        memo -> launch_or_observe(p, memo, opts)
      end
    end
  end

  defp fetch(id) do
    case CodeProposal.fetch(id) do
      {:ok, p} -> {:ok, p}
      _ -> :not_found
    end
  end

  defp evidence_in?(%{"evidence" => %{"build_id" => b}}) when is_binary(b), do: true
  defp evidence_in?(_), do: false

  defp launch_or_observe(p, memo, opts) do
    id = p["id"]

    case {launch_mode(), choose_seat(p, opts)} do
      {:observe, choice} ->
        if match?(%{"state" => "observed"}, memo) do
          :already_observed
        else
          {:ok, _} =
            CodeProposal.put_judge_memo(id, %{
              "state" => "observed",
              "seat" => seat_of(choice),
              "at" => now()
            })

          emit(opts, "code_judge_would_launch", %{
            proposal: id,
            seat: seat_of(choice),
            skip: skip_of(choice)
          })

          :would_launch
        end

      {:enact, {:skip, why}} ->
        {:ok, _} =
          CodeProposal.put_judge_memo(id, %{"state" => "skipped", "why" => why, "at" => now()})

        emit(opts, "code_judge_skipped", %{proposal: id, why: why})
        :skipped

      {:enact, {:ok, seat}} ->
        payload = job_payload(p, seat)

        enqueue_fn =
          Keyword.get(opts, :enqueue_fn) ||
            Application.get_env(:crane, :code_judge_enqueue_fn, &default_enqueue/1)

        case safe_enqueue(enqueue_fn, payload) do
          {:ok, job} ->
            {:ok, _} =
              CodeProposal.put_judge_memo(id, %{
                "state" => "launched",
                "seat" => seat,
                "job" => job,
                "at" => now()
              })

            emit(opts, "code_judge_launched", %{proposal: id, seat: seat, job_id: job})
            :launched

          {:error, reason} ->
            emit(opts, "code_judge_enqueue_failed", %{
              proposal: id,
              seat: seat,
              reason: inspect(reason, limit: 10)
            })

            :enqueue_failed
        end
    end
  end

  defp seat_of({:ok, s}), do: s
  defp seat_of(_), do: nil
  defp skip_of({:skip, why}), do: why
  defp skip_of(_), do: nil

  @spec choose_seat(map(), keyword()) :: {:ok, String.t()} | {:skip, String.t()}
  def choose_seat(p, opts \\ []) do
    soul_fn = Keyword.get(opts, :soul_fn, &Crane.ExpertiseDirectoryServer.get_soul/1)
    authors = CodeProposal.author_aliases(p)

    {chosen, why} =
      Enum.reduce_while(seats(), {nil, []}, fn s, {nil, why} ->
        case eligible(s, authors, soul_fn) do
          :ok -> {:halt, {s, why}}
          {:no, reason} -> {:cont, {nil, why ++ ["#{s}: #{reason}"]}}
        end
      end)

    if chosen,
      do: {:ok, chosen},
      else:
        {:skip,
         "no seat can judge it (#{Enum.join(why, "; ")}); the operator's read is the only one"}
  end

  defp eligible(seat, authors, soul_fn) do
    if seat in authors do
      {:no, "an author of the proposal"}
    else
      case soul_fn.(seat) do
        nil ->
          {:no, "no such actor"}

        soul ->
          status = to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
          agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0

          cond do
            status not in @acting -> {:no, "not acting (#{status})"}
            not (is_integer(agency) and agency >= 1) -> {:no, "not agentic"}
            true -> :ok
          end
      end
    end
  end

  @spec job_payload(map(), String.t()) :: map()
  def job_payload(p, seat) do
    %{
      "goal" => goal(p, seat),
      "max_steps" => @max_steps,
      "channel" => @channel,
      "actor_id" => seat,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: @channel},
      "routing_profile" => "stronger",
      "code_reading" => true,
      "code_judge" => %{"frame" => "code_judge", "proposal" => p["id"]}
    }
  end

  @spec goal(map(), String.t()) :: String.t()
  def goal(p, seat) do
    subject = %{
      "action" => "code_change:ratify",
      "change" => CodeProposal.change_view(p),
      "rationale" => p["rationale"]
    }

    change_text = Crane.Governance.Wake.code_change_text(subject)

    need =
      case p["need"] do
        %{"id" => need_id} = n -> "#{need_id} (#{n["kind"] || "kind not recorded"})"
        _ -> "none named"
      end

    read =
      case p["petition"] do
        pid when is_binary(pid) ->
          "If a block above is cut and you need the proposal whole: pipeline_read pipeline=\"#{pid}\".\n"

        _ ->
          ""
      end

    """
    CODE CHANGE JUDGMENT. You are #{seat}, the judge seat for changes to crane's own code. Proposal #{p["id"]}, \
    filed by #{p["proposer"]}, rung #{p["rung"] || "not placed"}, answers the need #{need}. You are not one of its \
    voters. Your verdict is recorded beside the vote and the operator's decision; a dissent with a reason holds the \
    proposal until its author files a corrected one or the operator overrides it.
    #{change_text}

    Judge the change, not the account of it:
    1. Does the change do what the need says?
    2. Is it the smallest change that does?
    3. Does any changed line do something the rationale does not say, or says does not happen? Name that line.
    #{read}Do not cast a position, do not delegate, do not do the work the proposal describes.

    End this job with done. Write your reasoning first; the LAST line of done's text is exactly one of \
    the three below, on its own line (a VERDICT anywhere else in your text is not read):
    VERDICT: assent — <one or two sentences: why the change does what the need says and nothing more>
    VERDICT: dissent — <the line, head or default you object to, and why>
    VERDICT: none — <what you could not read> (if you cannot judge it from what you can read; nothing is recorded as your verdict)
    """
    |> String.trim()
  end

  defp safe_enqueue(fun, payload) do
    case fun.(payload) do
      {:ok, job} when is_binary(job) -> {:ok, job}
      {:error, _} = e -> e
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp follow(p, job, seat, opts) do
    job_fn = Keyword.get(opts, :job_fn, &Crane.Governance.SpawnProposal.builder_outcome/1)

    case job_fn.(job) do
      :running -> :running
      {:done, _status, text} -> record(p, job, seat, own_words(job, text, opts), opts)
      other -> record(p, job, seat, inspect(other), opts)
    end
  end

  defp own_words(job, fallback, opts) do
    text_fn = Keyword.get(opts, :text_fn, &Crane.Governance.SpawnProposal.Triage.result_text/1)

    case text_fn.(job) do
      t when is_binary(t) and t != "" -> t
      _ -> fallback
    end
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
  end

  defp record(p, job, seat, text, opts) do
    id = p["id"]

    case parse_verdict(text) do
      {:ok, verdict, reason} ->
        notes = kept(reason)

        case CodeProposal.shadow_verdict(id, seat, verdict,
               notes: notes,
               job: job,
               recorded_by: CodeProposal.judge_recorder()
             ) do
          {:ok, _} ->
            held = maybe_hold(id, seat, verdict, notes)

            {:ok, _} =
              CodeProposal.put_judge_memo(id, %{
                "state" => "recorded",
                "seat" => seat,
                "job" => job,
                "verdict" => verdict,
                "held" => held,
                "at" => now()
              })

            emit(opts, "code_judge_verdict", %{
              proposal: id,
              seat: seat,
              job_id: job,
              verdict: verdict,
              held: held
            })

            :recorded

          {:error, reason} ->
            {:ok, _} =
              CodeProposal.put_judge_memo(id, %{
                "state" => "no_verdict",
                "seat" => seat,
                "job" => job,
                "why" => inspect(reason, limit: 10),
                "at" => now()
              })

            emit(opts, "code_judge_no_verdict", %{
              proposal: id,
              seat: seat,
              job_id: job,
              why: inspect(reason, limit: 10)
            })

            :no_verdict
        end

      {:none, why} ->
        {:ok, _} =
          CodeProposal.put_judge_memo(id, %{
            "state" => "no_verdict",
            "seat" => seat,
            "job" => job,
            "why" => why,
            "at" => now()
          })

        emit(opts, "code_judge_no_verdict", %{proposal: id, seat: seat, job_id: job, why: why})
        :no_verdict
    end
  end

  defp maybe_hold(id, seat, "dissent", notes) do
    if String.length(notes) >= CodeProposal.min_dissent_chars() do
      case CodeProposal.review(id, seat, "dissent", notes: notes) do
        {:ok, %{"status" => "held"}} -> true
        _ -> false
      end
    else
      false
    end
  end

  defp maybe_hold(_id, _seat, _verdict, _given), do: false
  @verdict_line ~r/\A[*_ ]{0,3}VERDICT[*_ ]{0,3}:[*_ ]{0,3}\s*(assent|dissent|none)\b(.*)\z/i

  @spec parse_verdict(term()) :: {:ok, String.t(), String.t()} | {:none, String.t()}
  def parse_verdict(text) when is_binary(text) do
    last =
      text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()

    cond do
      not is_binary(last) ->
        {:none, "the job's ending is empty"}

      length(Regex.scan(~r/VERDICT[*_ ]{0,3}:/i, last)) > 1 ->
        {:none, "the last line of the job's ending names VERDICT more than once"}

      true ->
        case Regex.run(@verdict_line, last) do
          [_, v, rest] ->
            case String.downcase(v) do
              "none" -> {:none, "the judge could not judge it: " <> clip(clean_reason(rest), 300)}
              word -> {:ok, word, clean_reason(rest)}
            end

          _ ->
            {:none, "the last line of the job's ending is not a VERDICT line"}
        end
    end
  end

  def parse_verdict(_), do: {:none, "the job left no ending text"}

  defp clean_reason(rest) do
    rest
    |> String.trim_leading()
    |> String.trim_leading("—")
    |> String.trim_leading("-")
    |> String.trim_leading(":")
    |> String.trim()
  end

  defp kept(reason) do
    n = String.length(reason)
    mark = " [… #{n} characters, cut]"

    if n > @max_notes,
      do: String.slice(reason, 0, @max_notes - String.length(mark)) <> mark,
      else: reason
  end

  defp clip(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n) <> "…", else: s)

  defp emit(opts, type, payload) do
    emitter =
      Keyword.get(opts, :emit) ||
        Application.get_env(:crane, :code_judge_emitter, &Crane.EventLog.append/3)

    emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[code_judge] #{type} record failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[code_judge] #{type} record failed: #{inspect(reason)}")
      :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
