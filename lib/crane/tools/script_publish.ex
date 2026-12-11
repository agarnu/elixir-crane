# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ScriptPublish do
  @moduledoc """
  Tool that publishes a draft script from the write workspace as a named, hash-pinned script
  that other actors can run. It takes the owner from the job's actor identity and refuses the
  publication when no attributable identity exists. The write into the governed store requires
  a script_publish mandate keyed on name and sha256, and refusals explain how to petition for
  one. Publications are never overwritten, so a name that is already published is rejected.
  The module checks the required name and path parameters and returns only a fixed set of
  entry fields on success.
  """
  @behaviour Crane.Tool

  alias Crane.{ContextBuffer, Scripts}

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:script_publish, :eventlog_append],
      key: ["name", "sha256"],
      receipt: ["sha256", "path"],
      note:
        "the write into the governed store happens only behind Gate.require(\"script_publish\", " <>
          "%{name, sha256}) at :workgroup; never overwrites; owner = the job's actor"
    )
  end

  @impl true
  def describe do
    %{
      name: "script_publish",
      capabilities: ["script-publishing", "tool-development"],
      description:
        "Publish a draft script from the write workspace (script-drafts/<you>/<name>.<ext>) as a named, " <>
          "hash-pinned script other actors can run with run_script. Needs a script_publish mandate " <>
          "(two peer sign-offs) keyed on name + sha256; the refusal tells you the sha256 to petition with.",
      params: [
        %{
          name: "name",
          type: "string",
          required: true,
          description: "script name, [a-z][a-z0-9_-]{1,62}",
          default: nil
        },
        %{
          name: "path",
          type: "string",
          required: true,
          description: "absolute path of the draft, inside the write workspace",
          default: nil
        },
        %{
          name: "runtime",
          type: "string",
          required: false,
          description: "python | sh | perl (default: from the extension)",
          default: nil
        },
        %{
          name: "description",
          type: "string",
          required: false,
          description: "one line: what it does and what it expects",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"name" => name, "path" => path} = params)
      when is_binary(name) and is_binary(path) do
    case job_identity(params) do
      {nil, _} ->
        {:error, :schema,
         "script_publish denied: this job carries no attributable actor identity, and a publication must belong to someone"}

      {owner, channel} ->
        case Scripts.publish(owner, name, path,
               channel: channel,
               runtime: Map.get(params, "runtime"),
               description: Map.get(params, "description")
             ) do
          {:ok, entry} ->
            {:ok,
             Map.take(entry, [
               :name,
               :owner,
               :runtime,
               :sha256,
               :path,
               :admitted_by,
               :published_at
             ])}

          {:error, {:not_admitted, reason, instance}} ->
            {:error, :schema,
             "script_publish needs a mandate: #{inspect(reason)}. Petition for action 'script_publish' with " <>
               "instance #{Jason.encode!(instance)} (two peer sign-offs), claim it, then call again."}

          {:error, {:authority_not_on_channel, ch}} ->
            {:error, :schema,
             "script_publish: an authority admission is not honoured over channel #{inspect(ch)}; petition for a mandate" <>
               run_route(owner, channel, path)}

          {:error, {:already_published, o, n}} ->
            {:error, :schema,
             "#{o}/#{n} is already published; publish a new name (publications are never overwritten)"}

          {:error, reason} ->
            {:error, :schema, "script_publish refused: #{inspect(reason)}"}
        end
    end
  end

  def execute(_), do: {:error, :schema, "'name' and 'path' are required"}

  defp run_route(owner, channel, path) do
    case Enum.find(Crane.Tool.ActorGate.routes(owner, channel), &(&1.tool == "code_act")) do
      %{enabled: [runner | _]} ->
        ". If you were publishing the draft in order to run it, that needs no publication: delegate with " <>
          "actor_id \"#{runner}\", give it the path #{path}, and ask it to read the file and run its content with code_act."

      _ ->
        ""
    end
  end

  defp job_identity(params) do
    case Map.get(params, "__job_id__") do
      job_id when is_binary(job_id) ->
        case ContextBuffer.get_job_meta(job_id) do
          %{actor_id: a} = meta when is_binary(a) -> {a, Map.get(meta, :channel)}
          %{} = meta -> {nil, Map.get(meta, :channel)}
          _ -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  catch
    :exit, _ -> {nil, nil}
  end
end
