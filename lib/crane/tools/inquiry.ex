# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Inquiry do
  @moduledoc """
  Tool adapter that lets an actor send a typed inquiry to another actor and receive typed
  answers. It resolves the caller's identity from its job, dispatches the actions ask, inbox,
  answer, decline and read to InquiryServer, and shapes each reply, including guidance on the
  next step. A job woken to answer or vote cannot use ask. Answers may mark a field as
  unknown, and the reply lists which fields remain open.
  - ask: opens an inquiry and waits up to wait_seconds (default 120, capped at 600) for an
    answer
  - inbox: lists open inquiries addressed to the caller
  - answer / decline: record the addressee's reply or refusal
  - read: returns an inquiry the caller sent or received
  """

  @behaviour Crane.Tool

  alias Crane.{Inquiry, InquiryServer, JobIdentity}

  @default_wait_s 120
  @max_wait_s 600

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append],
      key: ["action", "to"],
      locks: [
        [
          when: %{"action" => "ask"},
          reach: [:board_write],
          key: ["action", "to"],
          note:
            "addresses a typed form to another actor: a visible, declinable item, answered by that actor's own " <>
              "bounded job (or its tutor's, or a registered responder) — identity from the job, at most " <>
              "5 open per asker, never from a woken job"
        ]
      ],
      note:
        "answer/decline/inbox/read record and read the caller's own inquiries; ask is :board_write by lock"
    )
  end

  @impl true
  def describe do
    %{
      name: "inquiry",
      capabilities: [
        "inquiry",
        "structured-question",
        "questionnaire",
        "ask-an-actor",
        "form-exchange"
      ],
      description:
        "Ask another actor specific questions and get typed answers you can act on; answer the ones addressed " <>
          "to you. ask: to, topic, questions=[{name, question, type, options}]. answer: id, answers={name: value}. " <>
          "An answer may be {\"unknown\": true, \"note\": why}. It cannot make anyone do work: it asks.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "ask | inbox | answer | decline | read",
          default: nil
        },
        %{
          name: "to",
          type: "string",
          required: false,
          description: "ask: the actor asked",
          default: nil
        },
        %{
          name: "topic",
          type: "string",
          required: false,
          description: "ask: what the questions are about",
          default: nil
        },
        %{
          name: "questions",
          type: "array",
          required: false,
          description:
            "ask: [{name (snake_case), question, type: text|choice|list|boolean|number, required, options}]",
          default: nil
        },
        %{
          name: "context",
          type: "string",
          required: false,
          description: "ask: what the answerer needs to know first",
          default: nil
        },
        %{
          name: "ref",
          type: "object",
          required: false,
          description: "ask: what it concerns, e.g. {need: …} for the spawn sweep",
          default: nil
        },
        %{
          name: "wait_seconds",
          type: "integer",
          required: false,
          description: "ask: how long to wait (default 120, max 600)",
          default: @default_wait_s
        },
        %{
          name: "id",
          type: "string",
          required: false,
          description: "answer | decline | read: the inquiry",
          default: nil
        },
        %{
          name: "answers",
          type: "object",
          required: false,
          description:
            "answer: {field name: value | {value, basis, grounded} | {unknown: true, note}}",
          default: nil
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "decline: why",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => action} = params) when is_binary(action) do
    with {:ok, %JobIdentity{} = me} <- JobIdentity.resolve(params) do
      case action |> String.trim() |> String.downcase() |> meant(params) do
        "ask" ->
          ask(me, params)

        "inbox" ->
          inbox(me)

        "answer" ->
          answer(me, params)

        "decline" ->
          decline(me, params)

        "read" ->
          read(me, params)

        other ->
          {:error, :schema, "unknown action '#{other}'. Use: ask, inbox, answer, decline, read"}
      end
    end
  end

  def execute(%{} = params) do
    case meant("", params) do
      "" ->
        {:error, :schema,
         "missing required param 'action' (ask | inbox | answer | decline | read)"}

      action ->
        execute(Map.put(params, "action", action))
    end
  end

  def execute(_),
    do:
      {:error, :schema, "missing required param 'action' (ask | inbox | answer | decline | read)"}

  defp meant(action, params) when action in ["", "inquiry"] do
    has = fn k -> Map.get(params, k) not in [nil, "", [], %{}] end

    cond do
      has.("questions") -> "ask"
      has.("answers") -> "answer"
      has.("id") and has.("reason") -> "decline"
      has.("id") -> "read"
      action == "inquiry" -> "inbox"
      true -> action
    end
  end

  defp meant(action, _params), do: action

  defp ask(%JobIdentity{channel: channel}, _params) when channel == "wake" do
    {:error, :execution,
     "this job was woken to answer or to vote; it answers, it does not ask. Answer what you know, and answer " <>
       "{\"unknown\": true, \"note\": …} for what you do not"}
  end

  defp ask(me, params) do
    attrs = %{
      from: me.actor,
      to: Map.get(params, "to"),
      topic: Map.get(params, "topic"),
      fields: decode(Map.get(params, "questions")),
      context: Map.get(params, "context"),
      ref: decode(Map.get(params, "ref")),
      from_job: me.job_id
    }

    case InquiryServer.ask(attrs) do
      {:ok, %Inquiry{status: :open} = q} ->
        {:ok, result(InquiryServer.await(q.id, wait_ms(params)) || q)}

      {:ok, %Inquiry{} = q} ->
        {:ok, result(q)}

      {:error, {:form, problems}} ->
        {:error, :schema,
         "the questions cannot be asked as written (#{length(problems)} problem(s)): " <>
           Enum.join(problems, "; ") <>
           ". Each is {name, question, type?, required, options}; fix all of them and ask once more."}

      {:error, {:invalid, what}} ->
        {:error, :schema, "ask needs #{what}"}

      {:error, {:too_many_open, n}} ->
        {:error, :execution,
         "you already have #{n} inquiries open (the limit is #{InquiryServer.max_open()}); read them (action=read) before asking more"}

      {:error, :off} ->
        {:error, :execution, "inquiries are switched off (:inquiry_mode :off)"}

      {:error, reason} ->
        {:error, :execution, "the inquiry could not be opened: #{inspect(reason)}"}
    end
  end

  defp inbox(me) do
    open = InquiryServer.inbox(me.actor)

    {:ok,
     %{
       action: "inbox",
       count: length(open),
       inquiries:
         Enum.map(open, fn q ->
           %{
             id: q.id,
             from: q.from,
             to: q.to,
             topic: q.topic,
             asked_at: q.asked_at,
             context: q.context,
             questions:
               Enum.map(q.fields, &Map.take(&1, [:name, :question, :type, :required, :options]))
           }
         end),
       what_next:
         if(open == [],
           do: "nothing is waiting for your answer.",
           else: "answer each with action=answer, id, answers — or decline it with a reason."
         )
     }}
  end

  defp answer(me, params) do
    with {:ok, id} <- id(params) do
      case InquiryServer.answer(id, me.actor, decode(Map.get(params, "answers")),
             via: "job:#{me.actor}",
             job_id: me.job_id
           ) do
        {:ok, q} ->
          {:ok,
           %{
             action: "answer",
             answered: true,
             id: q.id,
             to: q.from,
             fields_answered: Map.keys(q.answers),
             fields_unknown: Enum.map(q.unknown, & &1.name),
             what_next: "recorded; #{q.from} has your answers. Nothing else is asked of you here."
           }}

        {:error, {:answers, problems}} ->
          {:error, :schema,
           "the answers were not accepted (#{length(problems)} problem(s)): " <>
             Enum.join(problems, "; ") <>
             ". The inquiry is still open: correct exactly these and answer once more."}

        {:error, reason} ->
          refusal(id, reason)
      end
    end
  end

  defp decline(me, params) do
    with {:ok, id} <- id(params) do
      case InquiryServer.decline(id, me.actor, Map.get(params, "reason") |> to_string()) do
        {:ok, q} ->
          {:ok, %{action: "decline", declined: true, id: q.id, to: q.from, reason: q.reason}}

        {:error, reason} ->
          refusal(id, reason)
      end
    end
  end

  defp read(me, params) do
    with {:ok, id} <- id(params) do
      case InquiryServer.get(id) do
        %Inquiry{from: from, to: to} = q when from == me.actor or to == me.actor ->
          {:ok, result(q)}

        %Inquiry{} = q ->
          if q in InquiryServer.inbox(me.actor),
            do: {:ok, result(q)},
            else:
              {:error, :execution,
               "inquiry #{id} is between #{q.from} and #{q.to}; it is not yours to read"}

        nil ->
          {:error, :execution,
           "no inquiry #{id} is held (closed ones are kept a day past their close)"}
      end
    end
  end

  defp result(%Inquiry{} = q) do
    q
    |> Inquiry.view()
    |> Map.put(:action, "ask")
    |> Map.put(:status, to_string(q.status))
    |> Map.put(:what_next, what_next(q))
  end

  defp what_next(%Inquiry{repeats: n, id: id, status: :answered} = q) when n > 0,
    do:
      "you ALREADY asked this (#{id}) and these are its answers — asking again returns the same ones and asks nobody. " <>
        "You hold everything #{q.to} had to say#{if q.unknown == [], do: "", else: "; " <> Enum.map_join(q.unknown, ", ", & &1.name) <> " it does not know, so decide those yourself"}. " <>
        "Take the next step of your task with them now."

  defp what_next(%Inquiry{repeats: n, id: id, status: :open}) when n > 0,
    do:
      "you already asked this (#{id}) and it is not answered yet — asking again asks nobody. Read it later: inquiry action=read id=#{id}."

  defp what_next(%Inquiry{status: :answered, unknown: []}),
    do:
      "every field was answered. `grounded: true` means the sentence it quoted as its basis was FOUND in its own " <>
        "guidance or in what you told it; every other answer is its inference, whatever it says — use it as one."

  defp what_next(%Inquiry{status: :answered, unknown: unknown}),
    do:
      "answered, with #{length(unknown)} field(s) the answerer does NOT know (#{Enum.map_join(unknown, ", ", & &1.name)}): " <>
        "treat those as open — decide them yourself and say that you did, or ask someone who would know. Do not fill them as if answered."

  defp what_next(%Inquiry{status: :open, id: id}),
    do:
      "not answered yet — nothing is settled. Continue with what does not depend on it and read it later: inquiry action=read id=#{id}."

  defp what_next(%Inquiry{status: :declined, reason: reason, to: to}),
    do: "#{to} declined: #{reason}"

  defp what_next(%Inquiry{status: :undeliverable, reason: reason}),
    do: "nobody could be asked: #{reason}"

  defp what_next(%Inquiry{status: :expired}), do: "it expired unanswered."

  defp refusal(id, {:not_the_addressee, to}),
    do:
      {:error, :execution,
       "inquiry #{id} is addressed to #{to}; only #{to} (or the tutor of a non-agentic #{to}) answers it"}

  defp refusal(id, {:closed, status}),
    do: {:error, :execution, "inquiry #{id} is already #{status}"}

  defp refusal(id, :not_found), do: {:error, :execution, "no inquiry #{id} is held"}
  defp refusal(id, reason), do: {:error, :execution, "inquiry #{id}: #{inspect(reason)}"}

  defp id(params) do
    case params |> Map.get("id") |> to_string() |> String.trim() do
      "" ->
        {:error, :schema,
         "id is required: the inquiry (inq-…) — action=inbox lists the ones waiting for you"}

      id ->
        {:ok, id}
    end
  end

  defp wait_ms(params) do
    seconds =
      case Map.get(params, "wait_seconds") do
        n when is_integer(n) ->
          n

        s when is_binary(s) ->
          case Integer.parse(String.trim(s)) do
            {n, _} -> n
            _ -> @default_wait_s
          end

        _ ->
          @default_wait_s
      end

    seconds |> max(0) |> min(@max_wait_s) |> Kernel.*(1000)
  end

  defp decode(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, v} when is_map(v) or is_list(v) -> v
      _ -> s
    end
  end

  defp decode(v), do: v
end
