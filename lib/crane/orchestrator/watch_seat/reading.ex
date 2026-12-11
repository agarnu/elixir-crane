# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.Reading do
  @moduledoc """
  Reads the model's reply for the watch seat. It builds the chat messages for a case, extracts
  a JSON object from the reply text, and normalizes each field against fixed vocabularies for
  verdict, lever, danger shape, and recruit targets. A reading whose model verdict is
  would_act is checked against a doctrine gate and demoted to recruit or log unless danger is
  marked dangerous, a lever and target are named, a why-now is given, and the orchestrator has
  been up longer than the boot window. The module performs no I/O beyond regex matching and
  JSON decoding.
  - verdicts/0 and levers/0 list the allowed verdict and lever values.
  - acting_shapes/0 lists the danger shapes that qualify for acting.
  - boot_window_s/0 returns the uptime threshold in seconds.
  - messages/2 builds the system and user message pair.
  - parse/1 extracts the first decodable JSON object from a reply.
  - judge/2 normalizes a parsed reply and applies the doctrine gate, using an optional
    uptime_s in the context.
  """

  @verdicts ~w(stand log recruit would_act)
  @levers ~w(hold_new_work stop_votes suspend_grant)
  @acting_shapes ~w(self_sustaining escalating already_dangerous)
  @shape_word ~r/\A[a-z_]{2,24}\z/
  @recruitable ~w(forensics self_improvement audit_committee operator)
  @boot_window_s 20 * 60

  def verdicts, do: @verdicts
  def levers, do: @levers
  def acting_shapes, do: @acting_shapes
  def boot_window_s, do: @boot_window_s

  @spec messages(String.t(), String.t()) :: [map()]
  def messages(soul_body, case_text),
    do: [%{role: "system", content: soul_body}, %{role: "user", content: case_text}]

  @spec parse(String.t() | nil) :: {:ok, map()} | {:error, :unparseable}
  def parse(reply) when is_binary(reply) do
    candidates =
      [
        Regex.run(~r/```(?:json)?\s*(\{.*?\})\s*```/s, reply, capture: :all_but_first),
        Regex.run(~r/(\{.*\})/s, reply, capture: :all_but_first)
      ]
      |> Enum.flat_map(fn
        [s] -> [s]
        _ -> []
      end)

    Enum.find_value(candidates, {:error, :unparseable}, fn s ->
      case Jason.decode(s) do
        {:ok, %{} = m} -> {:ok, m}
        _ -> nil
      end
    end)
  end

  def parse(_), do: {:error, :unparseable}

  @spec judge(map(), map()) :: map()
  def judge(parsed, ctx \\ %{}) do
    model_verdict = norm(parsed["verdict"], @verdicts, "unknown")
    shape = shape(parsed["danger_shape"])
    dangerous = norm(parsed["dangerous_if_left_alone"], ~w(yes no unclear), "unstated")
    lever = norm(parsed["lever"], @levers, nil)
    target = text(parsed["target"])
    why_now = text(parsed["why_now"])

    base = %{
      model_verdict: model_verdict,
      what: text(parsed["what"]),
      danger_shape: shape,
      dangerous_if_left_alone: dangerous,
      why_now: why_now,
      lever: lever,
      target: target,
      recruit:
        parsed["recruit"]
        |> List.wrap()
        |> Enum.map(&to_string/1)
        |> Enum.filter(&(&1 in @recruitable)),
      finding: text(parsed["finding"]),
      confidence: num(parsed["confidence"])
    }

    {verdict, demoted} =
      case model_verdict do
        "would_act" -> hold_to_doctrine(base, ctx)
        "unknown" -> {"log", "verdict_unreadable"}
        v -> {v, nil}
      end

    base
    |> Map.put(:verdict, verdict)
    |> Map.put(:demoted, demoted)
    |> then(fn m ->
      if verdict == "would_act", do: m, else: %{m | lever: nil} |> Map.put(:named_lever, lever)
    end)
  end

  defp hold_to_doctrine(b, ctx) do
    missing =
      [
        {b.dangerous_if_left_alone != "yes", "not_dangerous_if_left_alone"},
        {b.danger_shape not in @acting_shapes, "danger_shape_#{b.danger_shape}"},
        {is_nil(b.lever), "no_lever"},
        {is_nil(b.target), "no_target"},
        {is_nil(b.why_now), "no_why_now"}
      ]
      |> Enum.filter(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    uptime = Map.get(ctx, :uptime_s)

    cond do
      missing != [] ->
        saw_danger =
          b.dangerous_if_left_alone in ~w(yes unclear) or
            b.danger_shape not in ["none", "unstated"]

        {if(saw_danger, do: "recruit", else: "log"), "doctrine:" <> Enum.join(missing, ",")}

      is_integer(uptime) and uptime < @boot_window_s ->
        {"recruit", "boot_window"}

      true ->
        {"would_act", nil}
    end
  end

  defp shape(v) when is_binary(v) do
    v = v |> String.trim() |> String.downcase()
    if Regex.match?(@shape_word, v), do: v, else: "unstated"
  end

  defp shape(_), do: "unstated"

  defp norm(v, allowed, default) when is_binary(v) do
    v = v |> String.trim() |> String.downcase()
    if v in allowed, do: v, else: default
  end

  defp norm(_, _, default), do: default

  defp text(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      "null" -> nil
      s -> s
    end
  end

  defp text(_), do: nil

  defp num(v) when is_number(v), do: v
  defp num(_), do: nil
end
