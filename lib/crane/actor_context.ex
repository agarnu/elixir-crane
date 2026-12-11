# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ActorContext do
  @moduledoc """
  Builds the identity text that frames an actor's model context. It assembles the starting
  context from the actor's soul document, a channel-specific variant for channel actors, the
  shared global soul, an optional plane overlay, and role blocks, and falls back to a generic
  identity when no soul exists. It also produces a compact context for use after history
  compaction and a short per-call identity tag. Soul bodies come from the expertise
  directory's stable branch, with a fallback to a soul file in the configured actors
  directory. If role or global-soul loading fails, the failure is recorded and the base
  context is returned.
  - init_context/4: starting context for an actor, including roles and plane overlay.
  - compacted_context/2: summary context carrying a job's goal and step progress.
  - per_call_identity/1: one-line bracketed identity tag for an actor.
  """

  alias Crane.ExpertiseDirectoryServer
  require Logger

  @spec init_context(String.t() | nil, String.t() | nil, [String.t()], keyword()) :: String.t()
  def init_context(actor_id, plane_id \\ nil, roles \\ [], opts \\ [])

  def init_context(nil, plane_id, roles, _opts),
    do: with_plane(generic_identity(), plane_id) |> with_roles(nil, roles)

  def init_context(actor_id, plane_id, roles, opts) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)
    job_id = Keyword.get(opts, :job_id)

    cond do
      soul == nil ->
        with_plane(generic_identity(), plane_id) |> with_roles(actor_id, roles, job_id)

      channel_soul?(soul) ->
        with_plane(build_channel_init(actor_id, soul), plane_id)
        |> with_roles(actor_id, roles, job_id)

      true ->
        with_plane(build_init(actor_id, soul), plane_id) |> with_roles(actor_id, roles, job_id)
    end
  end

  defp with_roles(base, actor_id, roles, job_id \\ nil) do
    root = ExpertiseDirectoryServer.actors_root()

    standing =
      case is_binary(actor_id) and Crane.Experiment.Treatment.role_override(job_id) do
        body when is_binary(body) -> variant_standing(body)
        _ -> if is_binary(actor_id), do: Crane.ActorRole.standing(root, actor_id), else: nil
      end

    names = if is_list(roles), do: roles, else: []
    names = if standing, do: Enum.reject(names, &(&1 == standing.name)), else: names

    bound =
      case names do
        [] -> []
        names -> Crane.ActorRole.bind(root, actor_id, names).bound
      end

    case Crane.ActorRole.prompt_block(List.wrap(standing) ++ bound) do
      "" -> base
      block -> base <> "\n\n" <> block
    end
  rescue
    e ->
      Crane.FailSoft.record("actor_context.with_roles", e)
      base
  end

  defp variant_standing(body) do
    %{
      name: Crane.ActorRole.standing_name(),
      source: :actor,
      path: nil,
      fields: %{"source" => "self", "written_at" => Date.to_iso8601(Date.utc_today())},
      body: body
    }
  end

  defp channel_soul?(soul), do: get_field(soul, :type, "agent") == "channel"
  defp with_plane(base, nil), do: base

  defp with_plane(base, plane_id) when is_binary(plane_id) do
    if Crane.PlaneOverlay.enforce?() do
      case Crane.PlaneOverlay.prompt_block(Crane.PlaneOverlay.effective(plane_id)) do
        "" -> base
        block -> splice_plane_block(base, block)
      end
    else
      base
    end
  end

  defp with_plane(base, _plane_id), do: base

  defp splice_plane_block(base, block) do
    global = load_global_soul()

    if global != "" and String.starts_with?(base, global) do
      rest = String.replace_prefix(base, global, "")
      global <> "\n\n" <> block <> rest
    else
      block <> "\n\n" <> base
    end
  end

  @spec compacted_context(String.t() | nil, map()) :: String.t()
  def compacted_context(actor_id, job_context \\ %{})

  def compacted_context(nil, job_context) do
    goal = Map.get(job_context, :goal, "unknown task")
    step = Map.get(job_context, :step, "?")
    max_steps = Map.get(job_context, :max_steps, "?")
    "You are a general-purpose agent. Current task: #{goal}. Progress: step #{step}/#{max_steps}."
  end

  def compacted_context(actor_id, job_context) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)

    if soul == nil do
      compacted_context(nil, job_context)
    else
      build_compacted(actor_id, soul, job_context)
    end
  end

  @spec per_call_identity(String.t() | nil) :: String.t()
  def per_call_identity(nil), do: ""

  def per_call_identity(actor_id) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)

    if soul == nil do
      ""
    else
      build_per_call(actor_id, soul)
    end
  end

  defp generic_identity do
    global = load_global_soul()
    if global != "", do: global, else: "You are an actor that solves tasks by calling tools."
  end

  defp load_global_soul do
    Crane.GlobalSoul.body()
  rescue
    e ->
      Crane.FailSoft.record("actor_context.load_global_soul", e)
      ""
  catch
    :exit, reason ->
      Crane.FailSoft.record("actor_context.load_global_soul", {:exit, reason})
      ""
  end

  defp build_init(actor_id, soul) do
    type = get_field(soul, :type, "agent")
    caps = get_field(soul, :capabilities, [])
    tags = get_field(soul, :tags, [])
    neighborhood = get_field(soul, :neighborhood, [])
    body = get_soul_body(actor_id)
    prefs = get_field(soul, :context_preferences, %{})
    custom_preamble = get_field(prefs, :custom_preamble, nil)
    global = load_global_soul()
    parts = if global != "", do: [global], else: []
    parts = if custom_preamble, do: [custom_preamble | parts], else: parts
    parts = ["You are #{actor_id}, a #{type}." | parts]

    parts =
      if caps != [] do
        ["Your capabilities: #{Enum.join(caps, ", ")}." | parts]
      else
        parts
      end

    parts =
      if tags != [] do
        ["Domain: #{Enum.join(tags, ", ")}." | parts]
      else
        parts
      end

    include_neighborhood = get_field(prefs, :include_neighborhood, true)

    parts =
      if include_neighborhood and neighborhood != [] do
        ["You work closely with: #{Enum.join(neighborhood, ", ")}." | parts]
      else
        parts
      end

    include_credibility = get_field(prefs, :include_credibility, true)

    cred =
      if include_credibility,
        do: ExpertiseDirectoryServer.get_all_credibility(actor_id),
        else: %{}

    parts =
      if map_size(cred) > 0 do
        cred_lines =
          cred
          |> Enum.map(fn {domain, score} -> "#{domain}: #{Float.round(score, 2)}" end)
          |> Enum.join(", ")

        ["Your credibility scores: #{cred_lines}." | parts]
      else
        parts
      end

    parts = if body != "", do: [body | parts], else: parts

    parts
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp build_channel_init(actor_id, soul) do
    platform = get_field(soul, :platform, nil)
    prefs = get_field(soul, :context_preferences, %{})
    custom_preamble = get_field(prefs, :custom_preamble, nil)
    body = get_soul_body(actor_id)

    surface =
      if is_binary(platform) and platform != "",
        do: "#{actor_id} (#{platform})",
        else: actor_id

    global = load_global_soul()
    parts = if global != "", do: [global], else: []
    parts = if custom_preamble, do: [custom_preamble | parts], else: parts
    parts = [channel_frame(surface) | parts]

    parts =
      if body != "" do
        ["--- END CHANNEL NOTES ---", body, "--- BEGIN CHANNEL NOTES (#{actor_id}) ---" | parts]
      else
        parts
      end

    parts
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp channel_frame(surface) do
    """
    The message you are answering arrived over the #{surface} channel. That \
    channel is the delivery surface your reply is sent back through — it is \
    not your identity, and the notes below describe it, not you.

    Apply the reply-formatting and tool-availability constraints those notes \
    state; they are binding. Disregard anything in them about the channel's \
    own agency level, "routing and normalizing only", or not reasoning — that \
    describes the plumbing, not your capacity to answer. Answer the message \
    on its merits.\
    """
  end

  defp build_compacted(actor_id, soul, job_context) do
    type = get_field(soul, :type, "agent")
    caps = get_field(soul, :capabilities, [])
    neighborhood = get_field(soul, :neighborhood, [])
    prefs = get_field(soul, :context_preferences, %{})

    goal = Map.get(job_context, :goal, "unknown task")
    step = Map.get(job_context, :step, "?")
    max_steps = Map.get(job_context, :max_steps, "?")
    job_id = Map.get(job_context, :job_id, "?")
    compaction_fields = get_field(prefs, :compaction_fields, nil)

    identity =
      if compaction_fields do
        fields =
          compaction_fields
          |> Enum.map(fn f -> "#{f}: #{inspect(get_field(soul, String.to_atom(f), "?"))}" end)
          |> Enum.join(", ")

        "You are #{actor_id} (#{type}). #{fields}."
      else
        top_caps = Enum.take(caps, 5) |> Enum.join(", ")
        "You are #{actor_id} (#{type}). Capabilities: #{top_caps}."
      end

    collaborators =
      if neighborhood != [] do
        "Collaborators: #{Enum.join(neighborhood, ", ")}."
      else
        ""
      end

    [
      identity,
      "Current task: #{goal}",
      "Progress: step #{step}/#{max_steps} (job #{job_id}).",
      collaborators,
      "Full context: soul.md for identity, context-history/#{job_id}.jsonl for prior turns."
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp build_per_call(actor_id, soul) do
    type = get_field(soul, :type, "agent")
    "[#{actor_id} — #{type}]"
  end

  defp get_soul_body(actor_id) do
    body =
      case ExpertiseDirectoryServer.read_branch(actor_id, "stable") do
        {:ok, body} -> body
        _ -> baked_soul_body(actor_id)
      end

    case Crane.SoulUpstream.notice(actor_id) do
      nil -> body
      notice when body == "" -> notice
      notice -> body <> "\n\n" <> notice
    end
  end

  defp baked_soul_body(actor_id) do
    base = Application.get_env(:crane, :actors_path, "/tmp/crane-actors")
    path = Path.join([base, actor_id, "soul.md"])

    case File.read(path) do
      {:ok, content} ->
        case Regex.run(~r/\A---\n.*?\n---\n(.*)\z/ms, content, capture: :all_but_first) do
          [body] -> String.trim(body)
          _ -> ""
        end

      {:error, _} ->
        ""
    end
  end

  defp get_field(soul, key, default) when is_map(soul) do
    Map.get(soul, key, Map.get(soul, to_string(key), default))
  end

  defp get_field(_, _, default), do: default
end
