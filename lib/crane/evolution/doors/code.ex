# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Code do
  @moduledoc """
  Door for proposing changes to crane's own source code. It validates a need with its evidence
  ids and path hints, then opens the change by starting an author job under an activation
  allowance. Status and enactment are read from the code proposals that author files for the
  need, and a ratified proposal is applied as an export or an overlay.
  - validate/2: need of 40 to 4000 characters, up to 20 evidence ids and 20 relative paths.
  - open/2: requires a trace id, takes an allowance, and enqueues an llm_react job.
  - status/1: reports deciding, held, passed or rejected.
  - enact/1: uses the overlay module when the rung is self-applied and the code_overlay_apply
    switch is on, otherwise exports.
  - verify/2: checks the export file's hash against the proposal record.
  """

  @behaviour Crane.Evolution.Door

  alias Crane.Governance.CodeProposal

  @need_min 40
  @need_max 4_000
  @max_ids 20
  @max_id_chars 200
  @max_steps 30
  @channel "activation"

  @impl true
  def kind, do: "code"

  def author, do: Crane.Code.Ladder.bar(:r1).author

  def max_steps, do: @max_steps

  @impl true
  def validate(product, _ctx) when is_map(product) do
    p = Map.new(product, fn {k, v} -> {to_string(k), v} end)
    need = if is_binary(p["need"]), do: String.trim(p["need"]), else: nil

    with :ok <- check_need(need),
         {:ok, evidence} <- check_ids(p["evidence"]),
         {:ok, paths} <- check_paths(p["paths"]) do
      {:ok, %{"door" => "code", "need" => need, "evidence" => evidence, "paths" => paths}}
    end
  end

  def validate(_product, _ctx),
    do:
      {:error, :schema,
       "send a product object: {door: \"code\", need: \"<what is wrong and where the evidence is>\", evidence: [ids], paths: [hints]}"}

  defp check_need(nil),
    do:
      {:error, :need_missing,
       "send need: what is wrong and where the evidence is, in at least #{@need_min} characters"}

  defp check_need(need) do
    n = String.length(need)

    cond do
      n < @need_min ->
        {:error, :need_too_short,
         "need has #{n} characters; send what is wrong and where the evidence is, in at least #{@need_min} characters"}

      n > @need_max ->
        {:error, :need_too_long,
         "need has #{n} characters; send at most #{@need_max}: the evidence ids carry the rest"}

      true ->
        :ok
    end
  end

  defp check_ids(nil), do: {:ok, []}

  defp check_ids(ids) when is_list(ids) do
    if length(ids) <= @max_ids and
         Enum.all?(
           ids,
           &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= @max_id_chars)
         ),
       do: {:ok, ids |> Enum.map(&String.trim/1) |> Enum.uniq()},
       else: {:error, :bad_evidence, evidence_hint()}
  end

  defp check_ids(_), do: {:error, :bad_evidence, evidence_hint()}

  defp evidence_hint,
    do:
      "send evidence as a list of at most #{@max_ids} ids (job ids, event ids, a trace id), each a string of at most #{@max_id_chars} characters"

  defp check_paths(nil), do: {:ok, []}

  defp check_paths(paths) when is_list(paths) do
    if length(paths) <= @max_ids and
         Enum.all?(paths, &(is_binary(&1) and CodeProposal.allowed_path?(String.trim(&1)))),
       do: {:ok, paths |> Enum.map(&String.trim/1) |> Enum.uniq()},
       else: {:error, :bad_paths, paths_hint()}
  end

  defp check_paths(_), do: {:error, :bad_paths, paths_hint()}

  defp paths_hint,
    do:
      "send paths as a list of at most #{@max_ids} relative source paths (lib/…, test/…, priv/…, config/…, docs/…); they are hints for the author, not a constraint"

  @impl true
  def open(product, ctx) do
    change_id = ctx_get(ctx, :change_id) || ctx_get(ctx, :id)
    trace = ctx_get(ctx, :trace)
    need_id = if is_binary(trace) and trace != "", do: trace

    with {:need, need_id} when is_binary(need_id) <- {:need, need_id},
         {:ok, taken} <- take_allowance(ctx) do
      payload = job_payload(product, need_id, change_id)

      launch =
        ctx_get(ctx, :launch_fn) ||
          Application.get_env(:crane, :code_door_launch_fn, &default_launch/1)

      case safe_launch(launch, payload) do
        {:ok, job} ->
          {:ok,
           %{
             decision: %{kind: :proposal, id: nil},
             artefact: %{ref: ref(need_id, job), sha256: nil},
             note:
               "#{author()} is drafting the change in job #{job}; it files a code proposal naming need #{need_id}. " <>
                 "The proposal's gates, its judge, its vote and the ratification for its rung decide it; nothing is applied in this node."
           }}

        {:error, reason} ->
          if taken, do: give_back()

          {:error, :launch_failed,
           "the author's job could not be started (#{inspect(reason, limit: 8)}); propose it again later"}
      end
    else
      {:need, _} ->
        {:error, :untracked,
         "a code change must answer a tracked need: propose it with trace=<the trace id it answers>"}

      {:error, :allowance_exhausted} ->
        {:error, :allowance_exhausted,
         "today's activation allowance is used up, so no author job was started. Leave the trace open: " <>
           "the allowance renews at 00:00 UTC and grows with door-verified closes; propose again then"}
    end
  end

  defp take_allowance(ctx) do
    case ctx_get(ctx, :allowance_fn) || Application.get_env(:crane, :code_door_allowance_fn) do
      fun when is_function(fun, 0) ->
        if fun.() == :ok, do: {:ok, false}, else: {:error, :allowance_exhausted}

      _ ->
        cond do
          not Crane.Trace.Allowance.checked?() -> {:ok, false}
          Crane.Trace.Allowance.take(:activation) == :ok -> {:ok, true}
          Crane.Trace.Allowance.enforced?() -> {:error, :allowance_exhausted}
          true -> {:ok, false}
        end
    end
  rescue
    _ -> {:error, :allowance_exhausted}
  catch
    _, _ -> {:error, :allowance_exhausted}
  end

  defp give_back do
    Crane.Trace.Allowance.give_back(:activation)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp ctx_get(ctx, key) when is_map(ctx),
    do: Map.get(ctx, key) || Map.get(ctx, Atom.to_string(key))

  defp ctx_get(_, _), do: nil

  defp safe_launch(fun, payload) do
    case fun.(payload) do
      {:ok, job} when is_binary(job) -> {:ok, job}
      {:error, _} = e -> e
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp default_launch(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp ref(need_id, job), do: "need:#{need_id} job:#{job}"

  @doc false
  def parse_ref(ref) when is_binary(ref) do
    case Regex.run(~r/\Aneed:(\S+) job:(\S+)\z/, ref) do
      [_, need, job] -> {need, job}
      _ -> {nil, nil}
    end
  end

  def parse_ref(_), do: {nil, nil}

  @spec job_payload(map(), String.t(), String.t() | nil) :: map()
  def job_payload(product, need_id, change_id) do
    author = author()

    %{
      "goal" => goal(product, need_id, change_id),
      "max_steps" => @max_steps,
      "channel" => @channel,
      "actor_id" => author,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: @channel},
      "routing_profile" => "stronger",
      "correlation_root" => if(change_id, do: "change:#{change_id}", else: "need:#{need_id}"),
      "code_door" => %{"frame" => "code", "need" => need_id, "change" => change_id}
    }
  end

  @spec goal(map(), String.t(), String.t() | nil) :: String.t()
  def goal(product, need_id, change_id) do
    list = fn
      [] -> "none named"
      l -> Enum.join(l, ", ")
    end

    """
    A change to crane's own code is asked of you through the code door#{if change_id, do: " (change #{change_id})", else: ""}. \
    The need is tracked as #{need_id}.

    The need, as its proposer wrote it (what is wrong and where the evidence is):
    #{product["need"]}

    Evidence ids: #{list.(product["evidence"] || [])}.
    Paths named as hints, not as a limit: #{list.(product["paths"] || [])}.

    Steps, in order:
    1. Read narrow: source_read the files the need and the evidence point to, only what the change needs.
    2. Draft the smallest change that answers the need, with a test that fails without it and passes with it. \
    Change an existing file with edits (old → new, exact and unique), not the whole file.
    3. Build it: code_build with those files. If the build fails, fix the change and build again.
    4. File it: propose_code_change action=propose with the same files, build_id=<the passing build's id>, need="#{need_id}".

    If, after reading, the need is not a code change or you cannot find what it describes: call done with status \
    "blocked", saying what you read and why, and file nothing. If you filed: call done with the proposal id. \
    Filing ends your part: the gates, the judge, the vote and the ratification for its rung decide it.
    """
    |> String.trim()
  end

  @impl true
  def status(change) do
    {need_id, job} = parse_ref(get_in_any(change, ["artefact", "ref"]))

    case proposal_for(change, need_id) do
      nil ->
        if job_running?(job), do: :deciding, else: :rejected

      %{"status" => "proposed"} ->
        :deciding

      %{"status" => "held"} = p ->
        {:held, held_line(p)}

      %{"status" => s} when s in ["ratified", "applied"] ->
        :passed

      %{"status" => s} when s in ["rejected", "withdrawn"] ->
        :rejected

      _ ->
        :deciding
    end
  end

  @spec proposal_for(map(), String.t() | nil) :: map() | nil
  def proposal_for(change, need_id \\ nil) do
    ids =
      [need_id, get_in_any(change, ["id"]), get_in_any(change, ["trace"])]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    reader = Application.get_env(:crane, :code_door_proposals_fn, &CodeProposal.list/0)
    author = author()

    reader.()
    |> Enum.filter(
      &(is_map(&1) and &1["proposer"] == author and get_in(&1, ["need", "id"]) in ids)
    )
    |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
    |> List.first()
  end

  defp job_running?(nil), do: false

  defp job_running?(job) do
    job_fn =
      Application.get_env(
        :crane,
        :code_door_job_fn,
        &Crane.Governance.SpawnProposal.builder_outcome/1
      )

    job_fn.(job) == :running
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp held_line(p) do
    dissent =
      (p["reviews"] || [])
      |> Enum.filter(&(&1["verdict"] == "dissent"))
      |> List.first()

    case dissent do
      %{"reviewer" => r, "notes" => n} when is_binary(n) ->
        "proposal #{p["id"]} is held by #{r}: #{String.slice(n, 0, 500)}"

      _ ->
        "proposal #{p["id"]} is held by #{p["held_by"] || "a dissent"}"
    end
  end

  @impl true
  def enact(change) do
    {need_id, _job} = parse_ref(get_in_any(change, ["artefact", "ref"]))

    case proposal_for(change, need_id) do
      nil ->
        {:error, :no_proposal}

      %{"status" => s} = p when s in ["ratified", "applied"] ->
        if overlay?(p), do: overlay_apply(p), else: export_effect(p)

      %{"status" => s} ->
        {:error, {:not_ratified, s}}
    end
  end

  defp export_effect(p) do
    path = CodeProposal.export_path(p["id"])

    if File.exists?(path),
      do:
        {:ok,
         %{
           "applied_as" => "export",
           "path" => path,
           "proposal" => p["id"],
           "files_sha256" => p["files_sha256"]
         }},
      else: {:error, {:export_missing, path}}
  end

  defp overlay?(p) do
    mod = overlay_module()

    rung_authority(p["rung"]) == :self_applied and Code.ensure_loaded?(mod) and
      function_exported?(mod, :apply, 2) and
      Crane.Permissions.Switches.state(:code_overlay_apply) == :on
  rescue
    _ -> false
  end

  defp overlay_apply(p) do
    case overlay_module().apply(p, []) do
      {:ok, %{} = effect} ->
        {:ok, Map.merge(%{"applied_as" => "overlay", "proposal" => p["id"]}, effect)}

      other ->
        {:error, {:overlay, other}}
    end
  end

  defp overlay_module, do: Module.concat([Crane, Code, Overlay])

  defp rung_authority(rung) when rung in ~w(r1 r2 r3 r4),
    do: Crane.Code.Ladder.authority(String.to_existing_atom(rung))

  defp rung_authority(_), do: :mentored

  @impl true
  def verify(_change, %{
        "applied_as" => "export",
        "path" => path,
        "proposal" => id,
        "files_sha256" => sha
      }) do
    with {:ok, json} <- File.read(path),
         {:ok, %{} = exported} <- Jason.decode(json),
         {:ok, record} <- CodeProposal.fetch(id) do
      cond do
        exported["files_sha256"] != sha ->
          {:error, :export_sha_differs}

        record["files_sha256"] != sha ->
          {:error, :record_sha_differs}

        CodeProposal.files_sha256(exported["files"] || []) != sha ->
          {:error, :export_files_differ}

        exported["status"] not in ["ratified", "applied"] ->
          {:error, {:export_not_ratified, exported["status"]}}

        true ->
          :ok
      end
    else
      {:error, reason} -> {:error, {:export_unreadable, reason}}
      other -> {:error, {:export_unreadable, other}}
    end
  end

  def verify(change, %{"applied_as" => "overlay"} = effect) do
    mod = overlay_module()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :verify, 2),
      do: mod.verify(change, effect),
      else: {:error, :overlay_unverifiable}
  end

  def verify(_change, effect), do: {:error, {:unknown_effect, effect}}

  @impl true
  def readback(_change), do: nil

  defp get_in_any(m, [k | rest]) when is_map(m) do
    v = Map.get(m, k) || Map.get(m, String.to_atom(k))
    if rest == [], do: v, else: get_in_any(v, rest)
  end

  defp get_in_any(_, _), do: nil
end
