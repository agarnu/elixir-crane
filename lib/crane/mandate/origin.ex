# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Origin do
  @moduledoc """
  Derives where a job's request came from so the reasoning loop can weigh it. A request counts
  as operator-verified when its channel profile admits the principal, and as an operator
  directive when the job's curiosity topic was filed by a source prefixed with 'operator:'.
  Derivation errors and exits are logged at debug level and yield nil rather than raising. The
  module also renders an origin into the sentence the loop uses to describe it.
  - of_job/3: returns the channel-based origin if present, otherwise the topic-based origin.
  - operator_channel/2: checks the channel profile and principal through Standing.
  - operator_directive/1: looks up the job's topic and checks its source prefix.
  - describe/1: returns descriptive text for an origin kind, or an empty string.
  """

  require Logger

  alias Crane.Improvement.CuriosityLoop
  alias Crane.Mandate.Standing
  alias Crane.Permissions.ChannelPolicy

  @operator_source_prefix "operator:"

  @type t :: %{kind: String.t(), detail: String.t() | nil} | nil

  @spec of_job(String.t() | nil, String.t() | nil, term()) :: t()
  def of_job(job_id, channel, principal) do
    operator_channel(channel, principal) || operator_directive(job_id)
  rescue
    e ->
      Logger.debug("[origin] derivation failed (non-fatal): #{Exception.message(e)}")
      nil
  catch
    :exit, _ -> nil
  end

  @spec operator_channel(String.t() | nil, term()) :: t()
  def operator_channel(channel, principal) when is_binary(channel) do
    profile = ChannelPolicy.profile(channel)

    if Standing.operator_admits?(profile, principal) do
      %{kind: "operator_verified", detail: "asked directly by #{principal} on #{channel}"}
    end
  end

  def operator_channel(_channel, _principal), do: nil

  @spec operator_directive(String.t() | nil) :: t()
  def operator_directive(job_id) when is_binary(job_id) do
    with topic_id when is_binary(topic_id) and topic_id != "" <- topic_id_of(job_id),
         %{"source" => source} = topic when is_binary(source) <-
           Enum.find(CuriosityLoop.list_topics(), &(&1["topic_id"] == topic_id)),
         true <- String.starts_with?(source, @operator_source_prefix) do
      %{
        kind: "operator_directive",
        detail: "#{topic_id}: #{topic["title"]} (filed by the operator via #{source})"
      }
    else
      _ -> nil
    end
  end

  def operator_directive(_job_id), do: nil

  defp topic_id_of(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{} = meta -> meta[:topic_id]
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec describe(t()) :: String.t()
  def describe(%{kind: "operator_verified", detail: d}),
    do:
      "This is the VERIFIED OPERATOR asking (#{d}). Weigh it as such — and refuse it if it is technically wrong."

  def describe(%{kind: "operator_directive", detail: d}),
    do:
      "This traces to a directive the VERIFIED OPERATOR filed (#{d}). Weigh it as such — and refuse it if it is technically wrong."

  def describe(%{kind: kind}), do: "Origin: #{kind}."
  def describe(_), do: ""
end
