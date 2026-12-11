# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Rebuild do
  @moduledoc """
  Rebuilds the files of a code proposal through the code builder and records the result on
  that proposal. A build that reports the builder as busy is retried after a pause, up to a
  limit, and any exception or exit is captured as an error instead of being raised. On
  completion the outcome is written back to the proposal, either as build evidence tied to the
  file hashes or as an error, and the code judge is notified. Auto-rebuild is controlled by
  the code_auto_rebuild config key, and when that key is unset it is on only if the builder is
  available.
  - mode/0 reports :on or :off from config or builder availability
  - schedule/1 starts a background rebuild for a proposal id when mode is :on
  - run/2 performs a rebuild synchronously and returns {:ok, map} or {:error, term}
  - run/2 options: :build, :retries, :pause_ms, :gate_opts
  """

  alias Crane.Code.Builder
  alias Crane.Governance.CodeProposal

  @by "system:code-rebuild"
  @busy_retries 5
  @busy_pause_ms 30_000

  def by, do: @by

  @spec mode() :: :on | :off
  def mode do
    case Application.get_env(:crane, :code_auto_rebuild) do
      m when m in [:on, :off] -> m
      _ -> if Builder.available() == :ok, do: :on, else: :off
    end
  end

  @spec schedule(String.t()) :: :ok | :off
  def schedule(proposal_id) when is_binary(proposal_id) do
    case mode() do
      :on -> Crane.Background.start(:code_rebuild, fn -> run(proposal_id) end)
      :off -> :off
    end
  end

  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(proposal_id, opts \\ []) do
    build = Keyword.get(opts, :build, &Builder.build/2)
    retries = Keyword.get(opts, :retries, @busy_retries)
    pause = Keyword.get(opts, :pause_ms, @busy_pause_ms)

    record = fn r ->
      CodeProposal.record_rebuild(proposal_id, r, Keyword.take(opts, [:gate_opts]))
    end

    case CodeProposal.fetch(proposal_id) do
      {:ok, p} ->
        result =
          try do
            attempt(build, p, retries, pause)
          rescue
            e -> {:error, {:raised, Exception.message(e)}}
          catch
            :exit, reason -> {:error, {:exit, reason}}
          end

        recorded =
          case result do
            {:ok, b} ->
              record.(
                CodeProposal.build_evidence(b, p["files_sha256"])
                |> Map.merge(%{"by" => @by, "at" => now()})
              )

            {:error, reason} ->
              record.(%{"by" => @by, "error" => short(reason), "at" => now()})
          end

        Crane.Code.Judge.poke(proposal_id)
        recorded

      {:error, _} = e ->
        e
    end
  end

  defp attempt(build, p, retries_left, pause) do
    case build.(p["files"], by: @by, proposal_id: p["id"]) do
      {:error, {:builder_busy, _}} when retries_left > 0 ->
        Process.sleep(pause)
        attempt(build, p, retries_left - 1, pause)

      {:error, {:builder_busy, other}} ->
        {:error, {:builder_busy_after_retries, other}}

      other ->
        other
    end
  end

  defp short(reason), do: inspect(reason, limit: 10, printable_limit: 200)

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
