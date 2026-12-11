# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ClarificationRouter do
  @moduledoc """
  Routes a question that a job cannot answer by itself. It first asks a completion model
  whether the job's context (goal and conversation, registered tool names, recorded connector
  errors) settles the question. If not, and the job is not a lookup sub-job, it delegates the
  question to a registered actor for a bounded number of steps. Questions still unresolved are
  recorded in an ETS table and opened as trace entries, while resolved answers are logged to
  the event log and close the matching trace entry.
  - resolve/4 runs both stages and returns an outcome with resolved, answer, source,
    escalated, question and tried fields.
  - messages/3 builds the context-check prompt.
  - pending/1 returns a job's escalated question, and clear/1 removes it.
  - carry/2 appends an unsettled question to outgoing text unless the text already mentions
    it.
  - question_key/2 derives the trace key for a job's question.
  """

  require Logger

  alias Crane.EventLog

  @table :crane_clarifications
  @stream "clarifications"
  @max_context_chars 6000
  @lookup_prefix "[clarification lookup]"
  @lookup_max_steps 4

  @type outcome :: %{
          resolved: boolean(),
          answer: String.t() | nil,
          source: String.t() | nil,
          escalated: boolean(),
          question: String.t(),
          tried: [map()]
        }

  @system_prompt """
  A colleague doing a task has a question they cannot answer alone. Decide whether the CONTEXT below already answers it. The context is the conversation so far as the colleague saw it, plus facts about the system (available tools, errors received).

  Reply with a single JSON object and nothing else:
  {"resolved": true, "answer": "<the answer, in one or two sentences, taken from the context>", "source": "<which part of the context answers it: 'sender said', 'tool list', 'error record'>"}
  or
  {"resolved": false, "reason": "<one sentence on what the context lacks>"}

  Rules: answer only from the context; never invent a preference, a value or a fact the context does not state. If the sender's own words settle the question, quote them. If the context does not settle it, say so — an honest "not answered here" is the useful reply.
  """

  @spec messages(String.t(), String.t() | nil, String.t()) :: [map()]
  def messages(question, needed_for, context) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{
        "role" => "user",
        "content" =>
          "QUESTION: #{question}\n" <>
            if(is_binary(needed_for) and needed_for != "",
              do: "NEEDED FOR: #{needed_for}\n",
              else: ""
            ) <>
            "\nCONTEXT:\n" <> String.slice(context, 0, @max_context_chars)
      }
    ]
  end

  @spec resolve(String.t(), String.t(), String.t() | nil, keyword()) :: outcome()
  def resolve(job_id, question, needed_for, opts \\ [])
      when is_binary(job_id) and is_binary(question) do
    goal = Keyword.get(opts, :goal) || job_goal(job_id)
    lookup? = is_binary(goal) and String.starts_with?(goal, @lookup_prefix)

    case stage_known(job_id, question, needed_for, opts, goal) do
      {:resolved, answer, source, t1} ->
        resolved(job_id, question, needed_for, answer, source, t1)

      {:unresolved, t1} ->
        stage2 =
          if lookup?,
            do: {:unresolved, [%{stage: "specialist", result: "skipped in a lookup sub-job"}]},
            else: stage_specialist(job_id, question, needed_for, opts)

        case stage2 do
          {:resolved, answer, source, t2} ->
            resolved(job_id, question, needed_for, answer, source, t1 ++ t2)

          {:unresolved, t2} ->
            tried = t1 ++ t2

            if lookup?,
              do: %{
                resolved: false,
                answer: nil,
                source: nil,
                escalated: false,
                question: question,
                tried: tried
              },
              else: escalate(job_id, question, needed_for, tried)
        end
    end
  rescue
    e ->
      Logger.warning("[clarification_router] #{job_id} resolve crashed: #{Exception.message(e)}")

      %{
        resolved: false,
        answer: nil,
        source: nil,
        escalated: false,
        question: question,
        tried: [%{stage: "route", result: "error: #{Exception.message(e)}"}]
      }
  end

  defp resolved(job_id, question, needed_for, answer, source, tried) do
    safe_append("clarification_resolved", %{
      job_id: job_id,
      question: question,
      needed_for: needed_for,
      source: source,
      tried: tried
    })

    Crane.Trace.close_by("question", question_key(job_id, question), %{
      by: "clarification_router",
      source: to_string(source)
    })

    %{
      resolved: true,
      answer: answer,
      source: source,
      escalated: false,
      question: question,
      tried: tried
    }
  end

  defp stage_known(job_id, question, needed_for, opts, goal) do
    context = Keyword.get(opts, :context) || context_for(job_id, goal)

    complete =
      Keyword.get(opts, :complete_fn) || Application.get_env(:crane, :clarification_complete_fn) ||
        (&default_complete/1)

    case complete.(messages(question, needed_for, context)) do
      {:ok, raw} when is_binary(raw) ->
        case Crane.RoutedCompletion.decode_object(raw) do
          {:ok, %{"resolved" => true, "answer" => a} = obj} when is_binary(a) and a != "" ->
            {:resolved, a, "known: " <> to_string(Map.get(obj, "source") || "context"),
             [
               %{
                 stage: "known",
                 result: "answered from " <> to_string(Map.get(obj, "source") || "context")
               }
             ]}

          {:ok, %{"resolved" => false} = obj} ->
            {:unresolved,
             [
               %{
                 stage: "known",
                 result: "not in context: " <> to_string(Map.get(obj, "reason") || "")
               }
             ]}

          {:ok, other} ->
            {:unresolved,
             [
               %{
                 stage: "known",
                 result: "unusable answer shape: " <> String.slice(inspect(other), 0, 120)
               }
             ]}

          {:error, reason} ->
            {:unresolved,
             [%{stage: "known", result: "not json: " <> String.slice(inspect(reason), 0, 120)}]}
        end

      {:error, reason} ->
        {:unresolved,
         [%{stage: "known", result: "error: " <> String.slice(inspect(reason), 0, 160)}]}

      other ->
        {:unresolved,
         [%{stage: "known", result: "error: " <> String.slice(inspect(other), 0, 160)}]}
    end
  rescue
    e -> {:unresolved, [%{stage: "known", result: "error: " <> Exception.message(e)}]}
  catch
    :exit, r ->
      {:unresolved, [%{stage: "known", result: "exit: " <> String.slice(inspect(r), 0, 120)}]}
  end

  defp stage_specialist(job_id, question, needed_for, opts) do
    capability =
      if is_binary(needed_for) and String.trim(needed_for) != "", do: needed_for, else: question

    route = Keyword.get(opts, :route_fn) || (&safe_route/1)

    case route.(capability) do
      {kind, actor_id}
      when kind in [:connection, :neighborhood, :directory] and is_binary(actor_id) ->
        delegate = Keyword.get(opts, :delegate_fn) || (&default_delegate/2)

        params = %{
          "goal" =>
            @lookup_prefix <>
              " A colleague needs this answered to continue their task and could not find it in " <>
              "the conversation or the system's own records. Answer it from your expertise and the tools you have; " <>
              "if you cannot, say so plainly.\nQUESTION: #{question}" <>
              if(is_binary(needed_for) and needed_for != "",
                do: "\nNEEDED FOR: #{needed_for}",
                else: ""
              ),
          "actor_id" => actor_id,
          "max_steps" => @lookup_max_steps
        }

        case delegate.(job_id, params) do
          {:ok, %{} = result} ->
            text = result_text(result)
            status = result_status(result)

            if status == "complete" and is_binary(text) and text != "" do
              {:resolved, text, "specialist: #{actor_id}",
               [%{stage: "specialist", result: "answered by #{actor_id}"}]}
            else
              {:unresolved,
               [
                 %{
                   stage: "specialist",
                   result:
                     "#{actor_id} ended #{status || "?"}: " <> String.slice(text || "", 0, 160)
                 }
               ]}
            end

          {:error, kind, reason} ->
            {:unresolved,
             [
               %{
                 stage: "specialist",
                 result: "#{actor_id} #{kind}: " <> String.slice(to_string(reason), 0, 160)
               }
             ]}

          other ->
            {:unresolved,
             [
               %{
                 stage: "specialist",
                 result: "#{actor_id}: " <> String.slice(inspect(other), 0, 160)
               }
             ]}
        end

      _ ->
        {:unresolved,
         [
           %{
             stage: "specialist",
             result: "no actor registered for #{String.slice(capability, 0, 80)}"
           }
         ]}
    end
  rescue
    e -> {:unresolved, [%{stage: "specialist", result: "error: " <> Exception.message(e)}]}
  catch
    :exit, r ->
      {:unresolved,
       [%{stage: "specialist", result: "exit: " <> String.slice(inspect(r), 0, 120)}]}
  end

  defp escalate(job_id, question, needed_for, tried) do
    ensure_table()

    :ets.insert(
      @table,
      {job_id,
       %{
         question: question,
         needed_for: needed_for,
         tried: tried,
         at: DateTime.utc_now() |> DateTime.to_iso8601()
       }}
    )

    safe_append("clarification_escalated", %{
      job_id: job_id,
      question: question,
      needed_for: needed_for,
      tried: tried
    })

    Crane.Trace.open("question", %{
      key: question_key(job_id, question),
      text: question,
      job_id: job_id,
      written_by: job_id,
      source: %{stream: @stream, type: "clarification_escalated", needed_for: needed_for}
    })

    %{
      resolved: false,
      answer: nil,
      source: nil,
      escalated: true,
      question: question,
      tried: tried
    }
  end

  @spec pending(String.t()) :: map() | nil
  def pending(job_id) when is_binary(job_id) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, job_id),
          do: (
            [{_, q}] -> q
            _ -> nil
          )
    end
  rescue
    _ -> nil
  end

  def pending(_), do: nil

  @spec carry(String.t(), map() | nil) :: String.t()
  def carry(text, %{question: q}) when is_binary(text) and is_binary(q) and q != "" do
    if String.contains?(
         String.downcase(text),
         String.downcase(String.slice(q, 0, min(60, String.length(q))))
       ),
       do: text,
       else:
         text <> "\n\n[question for you — I could not settle this from what I have: " <> q <> "]"
  end

  def carry(text, _), do: text

  def clear(job_id) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ -> :ets.delete(@table, job_id) && :ok
    end
  end

  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @doc false
  def context_for(job_id, goal) do
    tools =
      try do
        case Crane.ExpertiseDirectoryServer.list_tools() do
          names when is_list(names) and names != [] ->
            "Tools registered: " <> Enum.join(Enum.take(names, 60), ", ")

          _ ->
            nil
        end
      rescue
        _ -> nil
      catch
        :exit, _ -> nil
      end

    errors =
      try do
        case Crane.Connectors.ErrorLog.for_job(job_id) do
          [] ->
            nil

          recs ->
            "Errors received in this job: " <>
              Enum.map_join(recs, " | ", fn r ->
                "#{r.connector}/#{r.kind}: " <> String.slice(r.raw, 0, 300)
              end)
        end
      rescue
        _ -> nil
      catch
        :exit, _ -> nil
      end

    conversation =
      if is_binary(goal) and goal != "",
        do: "Conversation and task as the colleague saw it:\n" <> goal,
        else: nil

    [conversation, tools, errors]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp job_goal(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{goal: goal} when is_binary(goal) -> goal
      %{"goal" => goal} when is_binary(goal) -> goal
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp default_complete(messages) do
    case Crane.RoutedCompletion.chat(
           messages,
           %{max_tokens: 300, temperature: 0.0, timeout_ms: 20_000},
           purpose: :clarification
         ) do
      {:ok, %{content: content}} when is_binary(content) and content != "" -> {:ok, content}
      {:ok, other} -> {:error, {:empty, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp safe_route(capability) do
    Crane.ExpertiseDirectoryServer.route(capability, [])
  rescue
    _ -> {:not_found}
  catch
    :exit, _ -> {:not_found}
  end

  defp default_delegate(job_id, params) do
    Crane.ToolRunner.call(job_id, "delegate", params)
  end

  defp result_text(%{} = r), do: Map.get(r, :result) || Map.get(r, "result")

  defp result_status(%{} = r),
    do: (Map.get(r, :status) || Map.get(r, "status")) |> normalise_status()

  defp normalise_status(nil), do: nil
  defp normalise_status(s), do: Crane.Jobs.DoneStatus.normalize_value(s)

  def question_key(job_id, question) when is_binary(question),
    do:
      "#{job_id}:q" <>
        Base.encode16(<<:erlang.phash2(String.trim(question), 4_294_967_296)::32>>, case: :lower)

  def question_key(job_id, question), do: question_key(job_id, to_string(question))

  defp safe_append(type, payload) do
    EventLog.append(@stream, type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
