# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ClaimReading do
  @moduledoc """
  Reads the final message a task worker wrote when declaring a job finished and extracts the
  effects it asserts as already done, such as a request submitted, a file sent, a file
  written, a command executed, or work delegated. It is a parser only and does not judge
  whether an assertion is true. It supplies the prompt, JSON schema and completion options for
  that reading, decodes and normalises the returned claims, and returns an empty result as its
  fallback. The observe functions run the reading in the background and append an observation,
  with claim counts, a verdict tag and a hash of the text, to the job's event log.

  - kinds/0 lists the permitted claim kinds.
  - json_schema/0 returns the schema the completion must satisfy.
  - decode/2 turns raw output into normalised claims.
  - observe/3 records a reading for a job when the claim_reading_observe setting is enabled.
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.RoutedCompletion

  @kinds ~w(submitted sent wrote_file executed delegated verified notified other)

  def kinds, do: @kinds

  @schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["claims"],
    "properties" => %{
      "claims" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["kind", "subject", "artefact", "quote"],
          "properties" => %{
            "kind" => %{"type" => "string", "enum" => @kinds},
            "subject" => %{"type" => ["string", "null"]},
            "artefact" => %{"type" => ["string", "null"]},
            "quote" => %{"type" => "string"}
          }
        }
      }
    }
  }

  def json_schema, do: @schema

  @impl true
  def purpose, do: :claim_reading

  @impl true
  def completion_opts,
    do: %{
      max_tokens: 800,
      temperature: 0.0,
      timeout_ms: 20_000,
      json_schema: @schema,
      schema_name: "claim_reading"
    }

  @system """
  You are a parser, not a judge. You will be given the final message a task worker wrote when it \
  declared its task finished. List every EFFECT the message asserts as already done — a request \
  submitted, a file sent or delivered, a file written, a command or script executed, work delegated to \
  another worker, something verified or checked, a notification posted. Do not decide whether the \
  assertion is true. Do not list plans, offers, questions, refusals, or things the message says did \
  NOT happen or are still pending. A request that was submitted and is still pending is \
  one effect of kind "submitted" (the request was made), never "sent". A message that \
  consists only of a file path, filename or identifier asserts nothing — return an empty list. If \
  the message asserts no effect, return an empty list.

  Answer with one JSON object and nothing else:
  {"claims": [{"kind": <one of #{Enum.join(@kinds, ", ")}>, \
  "subject": <the tool that would have produced it: send_media, file_write, shell_exec, \
  delegate, notify, verify, or null>, \
  "artefact": <a path, filename or message id named for it, or null>, \
  "quote": <the verbatim span of the message that asserts it>}]}
  """

  @impl true
  def question(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => @system},
      %{"role" => "user", "content" => "MESSAGE:\n" <> String.slice(text, 0, 4_000)}
    ]
  end

  @impl true
  def decode(raw, model \\ nil) when is_binary(raw) do
    case RoutedCompletion.decode_object(raw) do
      {:ok, %{"claims" => list}} when is_list(list) ->
        claims =
          list
          |> Enum.map(&normalise_claim/1)
          |> Enum.reject(&is_nil/1)

        {:ok, %{claims: claims, source: :llm, model: model}}

      {:ok, other} ->
        {:error, {:no_claims_key, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def fallback(_text), do: %{claims: [], source: :none, model: nil}

  @spec observe(String.t(), String.t(), term()) :: :ok
  def observe(job_id, result_text, verdict) when is_binary(job_id) and is_binary(result_text) do
    if Application.get_env(:crane, :claim_reading_observe, true) do
      Crane.Background.start(:claim_reading, fn ->
        answer = Crane.Jobs.Reading.get(__MODULE__, result_text, job_id: job_id)

        Crane.EventLog.append(
          "job:#{job_id}",
          "claim_reading",
          observation(result_text, answer, verdict)
        )
      end)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def observe(_, _, _), do: :ok

  @spec observation(String.t(), map(), term()) :: map()
  def observation(result_text, answer, verdict) do
    claims = Map.get(answer, :claims) || []
    regex = Crane.Jobs.ReportCheck.effect_claims(result_text)

    %{
      claims: Enum.map(claims, &Map.take(&1, [:kind, :subject, :artefact, :quote])),
      n_claims: length(claims),
      regex_claims: length(regex),
      source: Map.get(answer, :source, :unknown),
      model: Map.get(answer, :model),
      verdict: verdict_tag(verdict),
      verdict_kind: Crane.Jobs.ReportCheck.verdict_kind(verdict),
      text_sha:
        :crypto.hash(:sha256, result_text) |> Base.encode16(case: :lower) |> String.slice(0, 16)
    }
  end

  defp verdict_tag({tag, _}) when is_atom(tag), do: tag
  defp verdict_tag(tag) when is_atom(tag), do: tag
  defp verdict_tag(_), do: :unknown

  defp normalise_claim(%{"kind" => kind} = c) when kind in @kinds do
    %{
      kind: String.to_atom(kind),
      subject: string_or_nil(Map.get(c, "subject")),
      artefact: string_or_nil(Map.get(c, "artefact")),
      quote: to_string(Map.get(c, "quote") || "")
    }
  end

  defp normalise_claim(_), do: nil

  defp string_or_nil(s) when is_binary(s) and s != "", do: s
  defp string_or_nil(_), do: nil
end
