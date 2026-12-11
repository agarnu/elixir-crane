# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Advisor do
  @moduledoc """
  Builds an advice request from a diagnostic dump and obtains a model's answer to it. It fits
  the dump and the operator's question within a character budget, prepends a fixed system
  prompt, and scrubs redacted content from the reply. It tries a routed completion module
  first when the service node is reachable, then each configured local chat-completions
  backend in turn, and returns the first answer together with the attempts made and any
  dropped dump blocks.
  - consult/2: runs the fallback chain and returns {:ok, result} or {:none, attempts}
  - messages/4: builds the chat messages from the dump, levers, question, and budget
  - fit/2: keeps whole dump blocks within a budget and records the names of dropped ones
  - bounds/0: reports the remote and local character budgets and the token limit
  """

  alias Crane.Rescue.{Profile, Redact, Render}

  @remote_budget 60_000
  @local_budget 20_000
  @max_tokens 1_500
  @http_timeout 120_000

  @system """
  You are helping an operator diagnose a service from a diagnostic dump. You cannot
  run anything. Work only from the dump. Answer in this order:
  1. What is most likely wrong, with the line(s) of the dump that show it.
  2. What else the dump shows that the operator should know.
  3. What to check or run next: read-only checks first; a recovery command only if it
     appears under "Recovery levers" in the dump, quoted exactly.
  4. What the dump does not let you decide.
  Be brief and concrete. If the dump shows nothing wrong, say so.
  """

  def bounds,
    do: %{
      advisor_remote_chars: @remote_budget,
      advisor_local_chars: @local_budget,
      advisor_max_tokens: @max_tokens
    }

  @spec consult(map(), String.t() | nil) :: {:ok, map()} | {:none, [map()]}
  def consult(dump, question \\ nil) do
    profile = Profile.load()
    levers = Profile.levers()

    steps =
      [routed_step(dump, profile)] ++ local_steps(profile)

    Enum.reduce_while(steps, {:none, []}, fn step, {:none, attempts} ->
      case step do
        {:skip, name, why} ->
          {:cont, {:none, attempts ++ [%{backend: name, result: "skipped: " <> why}]}}

        {:try, name, budget, fun} ->
          {messages, dropped} = messages(dump, levers, question, budget)

          case safe(fun, messages) do
            {:ok, text, detail} ->
              {text, _} = Redact.scrub(text)

              {:halt,
               {:ok,
                %{
                  text: text,
                  backend: detail || name,
                  attempts: attempts ++ [%{backend: name, result: "answered"}],
                  dropped: dropped
                }}}

            {:error, reason} ->
              {:cont, {:none, attempts ++ [%{backend: name, result: "failed: " <> reason}]}}
          end
      end
    end)
  end

  @doc false
  def messages(dump, levers, question, budget) do
    {kept, dropped} = fit(Render.blocks(dump, levers), budget)
    {text, _} = kept |> Enum.map_join("\n", &elem(&1, 1)) |> Redact.scrub()
    text = Render.stamp(text, dump[:redactions] || 0)

    note =
      if dropped == [],
        do: "",
        else:
          "\n\n[This copy of the dump was shortened to fit: the blocks #{Enum.map_join(dropped, ", ", &to_string/1)} were left out whole. The operator has the full document.]"

    ask =
      if question in [nil, ""],
        do: "What is wrong, and what should I check or run next?",
        else: question

    {[
       %{role: "system", content: @system},
       %{role: "user", content: text <> note <> "\n\nOperator's question: " <> ask}
     ], dropped}
  end

  @doc false
  def fit(blocks, budget) do
    {kept, dropped, _} =
      Enum.reduce(blocks, {[], [], 0}, fn {name, text} = block, {kept, dropped, used} ->
        size = String.length(text)

        if used + size <= budget,
          do: {kept ++ [block], dropped, used + size},
          else: {kept, dropped ++ [name], used}
      end)

    {kept, dropped}
  end

  defp routed_step(dump, profile) do
    mod = Profile.module(profile, "completion")

    cond do
      dump.reach != :live ->
        {:skip, "routed",
         "the service node is not reachable, so its completion path cannot be called"}

      is_nil(mod) ->
        {:skip, "routed", "no completion module in this release"}

      not function_exported?(mod, :chat, 3) ->
        {:skip, "routed", "#{inspect(mod)} has no chat/3"}

      true ->
        {:try, "routed", @remote_budget, &routed(mod, &1)}
    end
  end

  defp routed(mod, messages) do
    case mod.chat(messages, %{max_tokens: @max_tokens, temperature: 0.2},
           purpose: :rescue_advisor
         ) do
      {:ok, %{content: content} = r} when is_binary(content) and content != "" ->
        {:ok, content,
         "routed (#{r[:route] || "?"}#{if r[:model], do: ", " <> to_string(r[:model]), else: ""})#{if r[:truncated], do: ", answer cut at the token limit", else: ""}"}

      {:ok, other} ->
        {:error, "empty answer: " <> short(other)}

      {:error, reason} ->
        {:error, short(reason)}
    end
  end

  defp local_steps(profile) do
    app = String.to_atom(Map.get(profile, "app", "crane"))
    key = Module.concat([Map.get(profile, "local_backends", "Crane.LocalBackends")])

    backends =
      for {id, %{host: host, port: port} = cfg} <- List.wrap(Application.get_env(app, key, [])),
          Map.get(cfg, :wire_shape, :openai) == :openai,
          do: {id, host, port}

    case backends do
      [] ->
        [{:skip, "local", "no local backend is configured"}]

      list ->
        Enum.map(list, fn {id, host, port} ->
          {:try, "local:#{id}", @local_budget, &local(host, port, &1)}
        end)
    end
  end

  defp local(host, port, messages) do
    _ = :inets.start()
    url = String.to_charlist("http://#{host}:#{port}/v1/chat/completions")

    body =
      Jason.encode!(%{
        messages: messages,
        max_tokens: @max_tokens,
        temperature: 0.2,
        stream: false
      })

    case :httpc.request(
           :post,
           {url, [], ~c"application/json", body},
           [timeout: @http_timeout, connect_timeout: 3_000],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _headers, resp}} ->
        case Jason.decode(resp) do
          {:ok, %{"choices" => [%{"message" => %{"content" => content}} | _]} = json}
          when is_binary(content) and content != "" ->
            {:ok, content,
             "local #{host}:#{port}#{if json["model"], do: " (" <> to_string(json["model"]) <> ")", else: ""}"}

          _ ->
            {:error, "unreadable answer"}
        end

      {:ok, {{_, code, _}, _headers, _}} ->
        {:error, "HTTP #{code}"}

      {:error, reason} ->
        {:error, short(reason)}
    end
  end

  defp safe(fun, messages) do
    fun.(messages)
  rescue
    e -> {:error, Exception.message(e) |> String.slice(0, 300)}
  catch
    kind, reason -> {:error, "#{kind}: #{short(reason)}"}
  end

  defp short(reason),
    do: reason |> inspect(limit: 8, printable_limit: 200) |> String.slice(0, 300)
end
