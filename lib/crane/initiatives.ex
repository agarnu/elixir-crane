# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Initiatives do
  @moduledoc """
  Holds the registry of initiatives in memory, with a named ETS table for reads and a
  GenServer that serializes all writes. Each change updates the table and then rewrites the
  backing JSON file atomically, using a temporary file and a rename. The module owns creating
  initiatives, updating their status and summary, and recording decisions, open questions,
  history entries, and related job ids. Reads such as get and list go straight to the table
  and return nil or an empty list if the table does not exist yet. Setting an initiative's
  status to anything other than drafting also closes its open standing_request trace.
  - create/1 adds an initiative and rejects duplicate ids
  - update_status/2 validates the status before updating it
  - add_open_question/2 and resolve_open_question/2 manage questions on an initiative
  - record_decision/2 and append_history/2 append entries to an initiative
  - add_related_job/2 links a job id to an initiative
  """

  use GenServer
  require Logger

  alias Crane.Initiative

  @table :crane_initiatives

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec create(map()) :: {:ok, Initiative.t()} | {:error, :duplicate_id}
  def create(attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:create, attrs})
  end

  @spec get(String.t()) :: Initiative.t() | nil
  def get(id) do
    if table_ready?() do
      case :ets.lookup(@table, id) do
        [{^id, initiative}] -> initiative
        [] -> nil
      end
    else
      Logger.warning(
        "[initiatives] table #{inspect(@table)} not created yet; answering nil"
      )

      nil
    end
  end

  @spec list() :: [Initiative.t()]
  def list do
    rows() |> Enum.map(fn {_id, initiative} -> initiative end)
  end

  @spec list_by_status(Initiative.status()) :: [Initiative.t()]
  def list_by_status(status) when is_atom(status) do
    rows()
    |> Enum.flat_map(fn {_id, initiative} ->
      if initiative.status == status, do: [initiative], else: []
    end)
  end

  @spec update_status(String.t(), Initiative.status()) ::
          :ok | {:error, :not_found} | {:error, :invalid_status}
  def update_status(id, status) do
    if Initiative.valid_status?(status) do
      case GenServer.call(__MODULE__, {:update_status, id, status}) do
        :ok ->
          if status != :drafting,
            do:
              Crane.Trace.close_by("standing_request", id, %{
                by: "initiatives",
                status: to_string(status)
              })

          :ok

        other ->
          other
      end
    else
      {:error, :invalid_status}
    end
  end

  @spec update_summary(String.t(), String.t()) :: :ok | {:error, :not_found}
  def update_summary(id, summary) when is_binary(summary) do
    GenServer.call(__MODULE__, {:update_summary, id, summary})
  end

  @spec record_decision(String.t(), map()) :: :ok | {:error, :not_found}
  def record_decision(id, attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:record_decision, id, attrs})
  end

  @spec add_open_question(String.t(), map()) ::
          {:ok, String.t()} | {:error, :not_found} | {:error, :invalid_priority}
  def add_open_question(id, attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:add_open_question, id, attrs})
  end

  @spec resolve_open_question(String.t(), String.t()) :: :ok | {:error, :not_found}
  def resolve_open_question(id, question_id) do
    GenServer.call(__MODULE__, {:resolve_open_question, id, question_id})
  end

  @spec append_history(String.t(), map()) :: :ok | {:error, :not_found}
  def append_history(id, entry) when is_map(entry) do
    GenServer.call(__MODULE__, {:append_history, id, entry})
  end

  @spec add_related_job(String.t(), String.t()) :: :ok | {:error, :not_found}
  def add_related_job(id, job_id) when is_binary(job_id) do
    GenServer.call(__MODULE__, {:add_related_job, id, job_id})
  end

  @doc false
  @spec table_ready?() :: boolean()
  def table_ready?, do: :ets.whereis(@table) != :undefined

  defp rows do
    if table_ready?() do
      :ets.tab2list(@table)
    else
      Logger.warning(
        "[initiatives] table #{inspect(@table)} not created yet; answering empty"
      )

      []
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    path = Application.get_env(:crane, :initiatives_path, "/data/initiatives.json")
    state = load_from_file(path)
    Logger.info("[initiatives] loaded #{map_size(state.items)} initiatives from #{path}")
    {:ok, state}
  end

  @impl true
  def handle_call({:create, attrs}, _from, state) do
    initiative = Initiative.new(attrs)

    if Map.has_key?(state.items, initiative.id) do
      {:reply, {:error, :duplicate_id}, state}
    else
      :ets.insert(@table, {initiative.id, initiative})
      new_state = %{state | items: Map.put(state.items, initiative.id, initiative)}
      persist(new_state)
      {:reply, {:ok, initiative}, new_state}
    end
  end

  def handle_call({:update_status, id, status}, _from, state) do
    update_and_persist(state, id, fn initiative -> %{initiative | status: status} end)
  end

  def handle_call({:update_summary, id, summary}, _from, state) do
    update_and_persist(state, id, fn initiative -> %{initiative | summary: summary} end)
  end

  def handle_call({:record_decision, id, attrs}, _from, state) do
    decision = %{
      "date" => Map.get(attrs, :date, Initiative.iso_now()),
      "text" => Map.fetch!(attrs, :text),
      "source" => to_string(Map.get(attrs, :source, "unknown"))
    }

    update_and_persist(state, id, fn initiative ->
      %{initiative | decisions: initiative.decisions ++ [decision]}
    end)
  end

  def handle_call({:add_open_question, id, attrs}, _from, state) do
    case normalize_priority(Map.get(attrs, :priority)) do
      {:error, :invalid_priority} = error ->
        {:reply, error, state}

      priority ->
        question_id = Map.get(attrs, :id) || "q-#{System.unique_integer([:positive, :monotonic])}"

        question = %{
          "id" => question_id,
          "text" => Map.fetch!(attrs, :text),
          "priority" => priority,
          "raised_by" => Map.get(attrs, :raised_by),
          "default_action" => Map.get(attrs, :default_action)
        }

        case Map.fetch(state.items, id) do
          {:ok, initiative} ->
            updated = %{
              initiative
              | open_questions: initiative.open_questions ++ [question],
                updated_at: Initiative.iso_now()
            }

            :ets.insert(@table, {id, updated})
            new_state = %{state | items: Map.put(state.items, id, updated)}
            persist(new_state)
            {:reply, {:ok, question_id}, new_state}

          :error ->
            {:reply, {:error, :not_found}, state}
        end
    end
  end

  def handle_call({:resolve_open_question, id, question_id}, _from, state) do
    update_and_persist(state, id, fn initiative ->
      remaining = Enum.reject(initiative.open_questions, &(&1["id"] == question_id))
      %{initiative | open_questions: remaining}
    end)
  end

  def handle_call({:append_history, id, entry}, _from, state) do
    normalized =
      entry
      |> Enum.map(fn {k, v} -> {to_string(k), normalize_history_value(v)} end)
      |> Enum.into(%{})
      |> Map.put_new("date", Initiative.iso_now())

    update_and_persist(state, id, fn initiative ->
      %{initiative | history: initiative.history ++ [normalized]}
    end)
  end

  def handle_call({:add_related_job, id, job_id}, _from, state) do
    update_and_persist(state, id, fn initiative ->
      %{initiative | related_jobs: Enum.uniq(initiative.related_jobs ++ [job_id])}
    end)
  end

  defp update_and_persist(state, id, updater) do
    case Map.fetch(state.items, id) do
      {:ok, initiative} ->
        updated = updater.(initiative) |> Map.put(:updated_at, Initiative.iso_now())
        :ets.insert(@table, {id, updated})
        new_state = %{state | items: Map.put(state.items, id, updated)}
        persist(new_state)
        {:reply, :ok, new_state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp normalize_priority(priority) when priority in [:blocking, "blocking"], do: "blocking"

  defp normalize_priority(priority) when priority in [:non_blocking, "non_blocking"],
    do: "non_blocking"

  defp normalize_priority(_other), do: {:error, :invalid_priority}

  defp normalize_history_value(v) when is_atom(v) and not is_boolean(v) and not is_nil(v),
    do: to_string(v)

  defp normalize_history_value(v), do: v

  defp load_from_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw) do
      items =
        (parsed["initiatives"] || [])
        |> Enum.map(fn item ->
          initiative = Initiative.from_json_map(item)
          {initiative.id, initiative}
        end)
        |> Enum.into(%{})

      Enum.each(items, fn {id, initiative} -> :ets.insert(@table, {id, initiative}) end)

      %{path: path, items: items, meta: parsed}
    else
      {:error, :enoent} ->
        Logger.warning("[initiatives] initiatives.json not found at #{path} — starting empty")
        %{path: path, items: %{}, meta: %{"version" => "1"}}

      {:error, reason} ->
        Logger.error("[initiatives] failed to parse initiatives.json: #{inspect(reason)}")
        %{path: path, items: %{}, meta: %{"version" => "1"}}
    end
  end

  defp persist(%{path: path, items: items, meta: meta}) do
    updated =
      Map.merge(meta, %{
        "updated_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "initiatives" => Map.values(items)
      })

    case Jason.encode(updated, pretty: true) do
      {:ok, json} ->
        tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"

        try do
          File.write!(tmp_path, json <> "\n")
          File.rename!(tmp_path, path)
        rescue
          e ->
            File.rm(tmp_path)
            Logger.error("[initiatives] atomic persist failed: #{Exception.message(e)}")
        end

      {:error, reason} ->
        Logger.error("[initiatives] JSON encode failed: #{inspect(reason)}")
    end
  end
end
