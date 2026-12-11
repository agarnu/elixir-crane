# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.CLI do
  @moduledoc """
  The command behind `bin/crane-rescue`.

      crane-rescue check                 triage only: findings and a status line
      crane-rescue dump [options]        the full redacted document
      crane-rescue ask  [options]        the document, then a model's reading of it
      crane-rescue help

  Options: `--out FILE` (also write the document there), `--payloads
  none|clipped|full`, `--events N`, `--window N`, `--question "..."`.

  The wrapper script runs this through `bin/crane rpc` when the node
  answers and through `bin/crane eval` when it does not; `main_b64/1`
  takes the arguments base64-encoded, one per line, because an `rpc`
  expression is a single string.

  This module never halts the VM it runs in. On a live node that VM is the
  service. The status travels as the last line of output
  (`RESCUE_STATUS=ok|warn|critical|error`), and the wrapper turns it into
  an exit code.
  """

  alias Crane.Rescue
  alias Crane.Rescue.Advisor

  @begin "RESCUE_BEGIN"

  def begin_marker, do: @begin

  def main_b64(encoded) do
    args =
      case encoded |> String.split() |> Enum.join() |> Base.decode64() do
        {:ok, text} -> String.split(text, "\n", trim: true)
        :error -> ["help"]
      end

    main(args)
  end

  @spec main([String.t()]) :: :ok | :warn | :critical | :error
  def main(args) do
    {status, text} =
      try do
        dispatch(args)
      rescue
        e ->
          {:error,
           "rescue: the command itself failed: #{Exception.message(e) |> String.slice(0, 500)}"}
      catch
        kind, reason ->
          {:error,
           "rescue: the command itself failed: #{kind} #{inspect(reason, limit: 8, printable_limit: 300)}"}
      end

    _ = :io.setopts(Process.group_leader(), encoding: :unicode)
    IO.write([@begin, "\n", text, "\nRESCUE_STATUS=#{status}\n"])
    status
  end

  defp dispatch([]), do: dispatch(["help"])
  defp dispatch(["help" | _]), do: help()
  defp dispatch(["--help" | _]), do: help()

  defp dispatch([command | rest]) when command in ["check", "dump", "ask"] do
    case parse(rest) do
      {:ok, opts} -> run(command, opts)
      {:error, message} -> {:error, "rescue: #{message}\n\n" <> @moduledoc}
    end
  end

  defp dispatch([other | _]),
    do: {:error, "rescue: unknown command #{inspect(other)}\n\n" <> @moduledoc}

  defp help, do: {:ok, @moduledoc}

  @doc false
  def parse(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          out: :string,
          payloads: :string,
          events: :integer,
          window: :integer,
          question: :string
        ]
      )

    cond do
      invalid != [] ->
        {:error, "unrecognised option #{inspect(invalid)}"}

      rest != [] ->
        {:error, "unexpected argument #{inspect(rest)}"}

      parsed[:payloads] not in [nil, "none", "clipped", "full"] ->
        {:error, "--payloads takes none, clipped or full"}

      true ->
        {:ok,
         %{
           out: parsed[:out],
           question: parsed[:question],
           payloads: String.to_atom(parsed[:payloads] || "clipped"),
           events: bound(parsed[:events], 60, 0, 500),
           window: bound(parsed[:window], 20_000, 100, 200_000)
         }}
    end
  end

  defp bound(nil, default, _min, _max), do: default
  defp bound(n, _default, lo, hi), do: n |> max(lo) |> min(hi)

  defp run("check", opts) do
    result = Rescue.run(Map.merge(opts, %{events: 1}))

    text =
      result
      |> Crane.Rescue.Render.blocks(nil)
      |> Enum.filter(fn {name, _} -> name in [:findings, :sections_read] end)
      |> Enum.map_join("\n", fn {_, text} -> scrub(text) end)

    Rescue.record(result, %{command: "check"})
    {result.status, text}
  end

  defp run("dump", opts) do
    result = Rescue.run(opts)
    Rescue.record(result, %{command: "dump"})
    {result.status, emit(result.text, opts)}
  end

  defp run("ask", opts) do
    result = Rescue.run(opts)

    {advice, backend} =
      case Advisor.consult(result, opts.question) do
        {:ok, %{text: text, backend: backend, attempts: attempts, dropped: dropped}} ->
          {"## Advisor\n\nBackend: #{backend}. Tried: #{attempts(attempts)}.#{dropped(dropped)}\nThis is a model's reading of the dump above, not a verified diagnosis.\n\n#{text}\n",
           backend}

        {:none, attempts} ->
          {"## Advisor\n\nNo model answered. Tried: #{attempts(attempts)}.\nThe document above is complete on its own: paste it into an assistant you trust, or read the Findings section.\n",
           "none"}
      end

    Rescue.record(result, %{command: "ask", advisor: backend})
    {result.status, emit(result.text <> "\n" <> advice, opts)}
  end

  defp attempts(list), do: Enum.map_join(list, "; ", fn a -> "#{a.backend}: #{a.result}" end)
  defp dropped([]), do: ""

  defp dropped(names),
    do: " The model saw a shortened copy (left out: #{Enum.map_join(names, ", ", &to_string/1)})."

  defp scrub(text) do
    {text, _} = Crane.Rescue.Redact.scrub(text)
    text
  end

  defp emit(text, opts) do
    case opts.out do
      nil ->
        text

      path ->
        case File.write(path, text) do
          :ok ->
            text <> "\nrescue: written to #{path} (#{byte_size(text)} bytes)"

          {:error, reason} ->
            text <>
              "\nrescue: could NOT write #{path}: #{inspect(reason)} (the document is above)"
        end
    end
  end
end
