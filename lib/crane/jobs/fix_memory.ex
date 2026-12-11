# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.FixMemory do
  @moduledoc """
  Records and recalls parameter fixes for failing tool calls within jobs. When a call fails
  and a later call to the same tool succeeds after changing some parameters, the change is
  stored as a lesson in that tool's actor notebook. Later failures with a matching signature
  are shown the stored changes as a record, not as an instruction. The fix_memory_mode
  application key selects :off, :observe (the default) or :enact, where recall is also pushed
  to the job's context buffer. Each signature keeps at most five fixes and recalls at most
  two.
  - observe/6 is the entry point; it returns :none, a recorded or duplicate entry, :capped, or
    a recall.
  - signature/2 normalises an error into a tool, failure class and message key with ids and
    numbers masked.
  - diff/2 lists the changed parameter paths between a failed and a successful call.
  - presentable/2 drops stored fixes that the current observation makes self-evident or
    uninformative.
  """

  require Logger

  alias Crane.{ActorNotebook, ContextBuffer, EventLog}

  @bare_word_max 32
  @error_clip 160
  @signature_clip 400
  @max_shown_keys 4
  @max_per_signature 5
  @recall_limit 2
  @id_like ~r/^(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f-]{10,}|[0-9a-f]{12,}|(?:job|pipe|nb|task|topic|fork|cerr)-[\w-]+)$/i

  @type change :: %{path: String.t(), before: String.t(), after: String.t()}

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :fix_memory_mode, :observe) do
      m when m in [:off, :observe, :enact] -> m
      _ -> :observe
    end
  end

  @spec observe(String.t(), String.t(), map() | nil, map(), [map()] | nil, non_neg_integer()) ::
          :none
          | {:recorded, map()}
          | {:duplicate, map()}
          | :capped
          | {:recall, String.t(), [map()]}
  def observe(job_id, tool_name, params, observation, turns, step) do
    if mode() == :off or tool_name in [nil, "done", "__llm__"] do
      :none
    else
      do_observe(job_id, tool_name, params || %{}, observation, turns, step)
    end
  rescue
    e ->
      Logger.warning("[fix_memory] #{job_id} #{tool_name}: #{Exception.message(e)}")
      :none
  catch
    :exit, _ -> :none
  end

  defp do_observe(job_id, tool_name, params, %{ok: false} = observation, _turns, step) do
    sig = signature(tool_name, observation)

    with actor when is_binary(actor) <- tool_actor(tool_name),
         [_ | _] = fixes <- recorded_fixes(actor, sig),
         [_ | _] = fit <- presentable(fixes, observation) do
      shown = Enum.take(fit, @recall_limit)
      text = recall_text(tool_name, shown)

      EventLog.append("job:#{job_id}", "fix_recall", %{
        tool: tool_name,
        signature: sig,
        mode: mode(),
        step: step,
        fixes: Enum.map(shown, & &1["id"]),
        known: length(fixes),
        withheld: length(fixes) - length(fit),
        text: text,
        failed_params: shown_params(params)
      })

      if mode() == :enact do
        ContextBuffer.push(job_id, "plan", text, %{
          step: step,
          tool_name: "fix_memory",
          failure_class: nil,
          recovered: false
        })
      end

      {:recall, text, shown}
    else
      _ -> :none
    end
  end

  defp do_observe(job_id, tool_name, params, %{ok: true}, turns, step) do
    turns = turns || ContextBuffer.get(job_id)

    with {failed_params, failed_obs} <- last_open_failure(turns, tool_name, step),
         [_ | _] = changes <- diff(failed_params, params),
         false <- self_evident?(changes, failed_obs),
         actor when is_binary(actor) <- tool_actor(tool_name) do
      sig = signature(tool_name, failed_obs)
      record(actor, job_id, tool_name, sig, failed_obs, changes, step)
    else
      _ -> :none
    end
  end

  defp do_observe(_job_id, _tool_name, _params, _observation, _turns, _step), do: :none

  defp record(actor, job_id, tool_name, sig, failed_obs, changes, step) do
    if length(recorded_fixes(actor, sig)) >= @max_per_signature do
      :capped
    else
      text = entry_text(job_id, tool_name, failed_obs, changes)

      case ActorNotebook.add(actor, "lesson", text, %{
             job_id: job_id,
             by: "system",
             auto: true,
             key: entry_key(sig, changes),
             tags: ["fix", sig_tag(sig)]
           }) do
        {:ok, entry} ->
          EventLog.append("job:#{job_id}", "fix_recorded", %{
            tool: tool_name,
            actor: actor,
            signature: sig,
            step: step,
            id: entry["id"],
            changes: Enum.map(changes, &Map.take(&1, [:path, :before, :after]))
          })

          {:recorded, entry}

        {:duplicate, entry} ->
          {:duplicate, entry}

        _ ->
          :none
      end
    end
  end

  @spec signature(String.t(), map()) :: String.t()
  def signature(tool_name, observation) do
    error =
      case Map.get(observation, :error) do
        e when is_binary(e) -> e
        nil -> ""
        other -> inspect(other)
      end

    normalised =
      error
      |> String.downcase()
      |> String.replace(~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f-]{10,}/, "<id>")
      |> String.replace(~r/\b(job|pipe|nb|task|topic|fork)-[\w-]+/, "<id>")
      |> String.replace(~r/\b[0-9a-f]{12,}\b/, "<id>")
      |> String.replace(~r/= \S+/, "= V")
      |> String.replace(~r/\bgot \S+/, "got V")
      |> String.replace(~r/\d{4,}/, "N")
      |> String.replace(~r/[\s\\"]+/, " ")
      |> String.trim()
      |> String.slice(0, @signature_clip)

    "#{tool_name}|#{Map.get(observation, :failure_class) || "unknown"}|#{normalised}"
  end

  @spec diff(map(), map()) :: [change()]
  def diff(before, after_) when is_map(before) and is_map(after_) do
    b = flatten(before)
    a = flatten(after_)

    paths =
      (Map.keys(b) ++ Map.keys(a))
      |> Enum.uniq()
      |> Enum.reject(&String.starts_with?(&1, "__"))
      |> Enum.sort()

    {same, changed} =
      Enum.split_with(paths, &(Map.get(b, &1, :absent) == Map.get(a, &1, :absent)))

    changes =
      Enum.map(
        changed,
        &%{path: &1, before: show(Map.get(b, &1, :absent)), after: show(Map.get(a, &1, :absent))}
      )

    cond do
      same == [] or length(changed) > @max_shown_keys -> []
      Enum.all?(changes, &(uninformative?(&1.before) and uninformative?(&1.after))) -> []
      true -> changes
    end
  end

  def diff(_before, _after), do: []

  defp flatten(map, prefix \\ nil) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      path = if prefix, do: "#{prefix}.#{k}", else: to_string(k)

      if is_map(v) and not is_struct(v) and prefix == nil do
        Map.merge(acc, flatten(v, path))
      else
        Map.put(acc, path, v)
      end
    end)
  end

  defp show(:absent), do: "(absent)"
  defp show(nil), do: "null"
  defp show(v) when is_number(v) or is_boolean(v), do: to_string(v)

  defp show(v) when is_binary(v) do
    cond do
      Regex.match?(@id_like, v) -> "(id changed)"
      bare_word?(v) -> inspect(v)
      true -> "(text changed)"
    end
  end

  defp show(_), do: "(text changed)"

  defp uninformative?(shown), do: shown in ["(text changed)", "(id changed)", "(absent)"]
  @doc false
  def bare_word?(v) when is_binary(v) do
    String.length(v) <= @bare_word_max and Regex.match?(~r/\A[\p{L}\p{N}_.:+-]+\z/u, v) and
      not Regex.match?(~r/\d{3,}/, v)
  end

  def bare_word?(_), do: false

  @spec self_evident?([change()], map() | String.t()) :: boolean()
  def self_evident?([], _error), do: false

  def self_evident?(changes, %{} = observation),
    do: self_evident?(changes, error_text(observation))

  def self_evident?(changes, error) when is_binary(error) do
    error = String.downcase(error)

    Enum.all?(changes, fn c ->
      c.before == "(absent)" and not Regex.match?(~r/^(?:-?\d+(?:\.\d+)?|true|false)$/, c.after) and
        names?(error, c.path)
    end)
  end

  def self_evident?(_changes, _error), do: false

  defp names?(error, path) do
    leaf = path |> String.split(".") |> List.last() |> String.downcase()
    Regex.match?(~r/(?<![\p{L}\p{N}_])#{Regex.escape(leaf)}(?![\p{L}\p{N}_])/u, error)
  end

  defp error_text(observation) do
    case Map.get(observation, :error) do
      e when is_binary(e) -> e
      nil -> ""
      other -> inspect(other)
    end
  end

  @change_value ~S/\(absent\)|\(text changed\)|\(id changed\)|null|true|false|-?\d+(?:\.\d+)?(?:e[+-]?\d+)?|"(?:[^"\\]|\\.)*"/
  @stored_change_re Regex.compile!(
                      "([\\w.]+) (" <> @change_value <> ") \u2192 (" <> @change_value <> ")",
                      "u"
                    )
  @changing "succeeded after changing: "

  @spec presentable([map()], map()) :: [map()]
  def presentable(entries, observation) do
    Enum.flat_map(entries, fn entry ->
      case reread(entry["text"]) do
        [_ | _] = changes ->
          if Enum.all?(changes, &(uninformative?(&1.before) and uninformative?(&1.after))) or
               self_evident?(changes, observation) do
            []
          else
            [Map.put(entry, "shown", shown_line(entry, changes))]
          end

        _ ->
          []
      end
    end)
  end

  @doc false
  def reread(text) when is_binary(text) do
    case String.split(text, @changing, parts: 2) do
      [_, tail] ->
        @stored_change_re
        |> Regex.scan(tail)
        |> Enum.map(fn [_, path, before, after_] ->
          %{path: path, before: reshow(before), after: reshow(after_)}
        end)

      _ ->
        []
    end
  end

  def reread(_), do: []

  defp reshow("\"" <> _ = quoted) do
    inner = String.slice(quoted, 1..-2//1)
    if bare_word?(inner), do: quoted, else: "(text changed)"
  end

  defp reshow(other), do: other

  defp shown_line(entry, changes) do
    "in #{entry["job_id"] || "an earlier job"}, the next call succeeded after changing: #{changes_text(changes)}."
  end

  defp shown_params(params) when is_map(params) do
    params |> flatten() |> Map.new(fn {k, v} -> {k, show(v)} end)
  end

  defp shown_params(_), do: %{}

  defp last_open_failure(turns, tool_name, step) do
    turns
    |> Enum.filter(fn t ->
      meta = Map.get(t, :meta) || %{}

      Map.get(meta, :tool_name) == tool_name and Map.get(t, :role) in ["tool_call", "observation"] and
        (Map.get(meta, :step) || 0) < step
    end)
    |> Enum.reduce({nil, nil}, fn
      %{role: "tool_call"} = t, {_pending, open} ->
        {call_params(t), open}

      %{role: "observation", content: %{ok: false} = obs}, {pending, _open}
      when is_map(pending) ->
        {nil, {pending, obs}}

      %{role: "observation", content: %{ok: true}}, _ ->
        {nil, nil}

      _, acc ->
        acc
    end)
    |> elem(1)
  end

  defp call_params(%{content: content}) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"params" => p}} when is_map(p) -> p
      _ -> %{}
    end
  end

  defp call_params(%{content: %{"params" => p}}) when is_map(p), do: p
  defp call_params(%{content: %{params: p}}) when is_map(p), do: p
  defp call_params(_), do: %{}

  @spec recorded_fixes(String.t(), String.t()) :: [map()]
  def recorded_fixes(actor, sig) do
    prefix = "fix:" <> sig_tag(sig) <> ":"

    actor
    |> ActorNotebook.entries()
    |> Enum.filter(
      &(&1["kind"] == "lesson" and is_binary(&1["key"]) and String.starts_with?(&1["key"], prefix))
    )
    |> Enum.reverse()
  end

  defp entry_key(sig, changes) do
    what = changes |> Enum.map(&{&1.path, &1.after}) |> :erlang.term_to_binary()
    "fix:" <> sig_tag(sig) <> ":" <> short_hash(what)
  end

  defp sig_tag(sig), do: short_hash(sig)

  defp short_hash(bin),
    do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower) |> binary_part(0, 12)

  defp tool_actor(tool_name) do
    Enum.find([tool_name, String.replace(tool_name, "_", "-")], fn id ->
      is_map(Crane.ExpertiseDirectoryServer.get_soul(id))
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp entry_text(job_id, tool_name, failed_obs, changes) do
    "FIX RECORD (mechanical, #{job_id}): #{tool_name} failed with: #{error_clip(failed_obs)} — " <>
      "the next #{tool_name} call in that job succeeded after changing: #{changes_text(changes)}."
  end

  defp changes_text(changes),
    do: Enum.map_join(changes, "; ", &"#{&1.path} #{&1.before} → #{&1.after}")

  defp error_clip(obs) do
    case Map.get(obs, :error) do
      e when is_binary(e) -> e
      other -> inspect(other)
    end
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, @error_clip)
  end

  @doc false
  def recall_text(tool_name, entries) do
    lines = Enum.map_join(entries, "\n", &("- " <> (&1["shown"] || &1["text"])))

    "RECORD OF EARLIER FIXES — #{tool_name} has failed this same way before. Read mechanically from the " <>
      "tool's own notebook: what the failing call was changed to when the tool then succeeded. It is a " <>
      "record of other jobs, not an instruction. A value shown is a number or a name that call used; a path, " <>
      "an id or a text that belonged to that job is not shown, and yours will differ.\n" <> lines
  end
end
