# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Seats do
  @moduledoc """
  Builds the seat specifications for an auditor committee. It picks the vendor models that sit
  on the committee, assigns each seat an identifier and temperature, and wraps each seat as a
  function that sends chat messages through the metered vendor tool. Candidates come from the
  model registry, limited to greenlit text-capable models with a passing e3 benchmark, and are
  ordered by a configurable preference list. Committee size must be odd and at least three.
  When there are not enough distinct models, the strongest one is repeated and the committee
  is marked degraded.
  - assign/2 returns {:ok, specs} or an error such as :even_committee or :no_eligible_models
  - eligible_models/0 returns the sorted candidate pool
  - ask_fn/3 builds the per-seat call with max tokens and a budget check
  - seats_for/3 converts specs into committee seats
  - diversity/1 returns :distinct or :degraded
  """

  alias Crane.Vendor.ModelRegistry

  @type spec :: %{
          id: String.t(),
          kind: :vendor,
          profile: atom() | nil,
          model: String.t(),
          temperature: float(),
          diversity: :distinct | :repeated
        }

  @default_size 3
  @temperatures [0.2, 0.5, 0.7, 0.35, 0.6, 0.8, 0.45]
  @seat_ids ~w(A B C D E F G H I)

  def committee_size, do: Application.get_env(:crane, :auditor_committee_size, @default_size)

  @spec eligible_models() :: [map()]
  def eligible_models do
    preference = Application.get_env(:crane, :auditor_vendor_preference, default_preference())

    registry_pool()
    |> listed_only()
    |> Enum.sort_by(fn m ->
      case Enum.find_index(preference, &(&1 == m.model)) do
        nil -> length(preference)
        i -> i
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("seats.eligible_models", e)
      []
  end

  @spec default_preference() :: [String.t()]
  def default_preference do
    alias Crane.Vendor.ModelTiers

    vendor = Application.get_env(:crane, :routing_remote_profile, :default)

    (ModelTiers.drawn(vendor, "3a") ++
       ModelTiers.drawn(vendor, "2a") ++
       ModelTiers.retired(vendor, "3a") ++
       ModelTiers.retired(vendor, "2a"))
    |> Enum.uniq()
  end

  @spec withdrawn_eligible() :: [map()]
  def withdrawn_eligible do
    pool = registry_pool()
    pool -- listed_only(pool)
  rescue
    e ->
      Crane.FailSoft.record("seats.withdrawn_eligible", e)
      []
  end

  defp registry_pool do
    ModelRegistry.all()
    |> Enum.filter(&(&1.status == :greenlit))
    |> Enum.filter(&text_tier?/1)
    |> Enum.filter(&e3_pass?/1)
    |> Enum.map(&%{profile: &1.vendor, model: &1.model, family: family(&1.model)})
  end

  defp listed_only(pool) do
    withdrawn =
      pool
      |> Enum.map(& &1.profile)
      |> Enum.uniq()
      |> Map.new(&{&1, Crane.Tools.VendorModel.withdrawn_models(&1)})

    case Enum.reject(pool, &(&1.model in Map.get(withdrawn, &1.profile, []))) do
      [] -> pool
      listed -> listed
    end
  end

  @spec assign(pos_integer(), keyword()) :: {:ok, [spec()]} | {:error, term()}
  def assign, do: assign(committee_size(), [])
  def assign(n) when is_integer(n), do: assign(n, [])
  def assign(opts) when is_list(opts), do: assign(committee_size(), opts)

  def assign(n, opts) when is_integer(n) and is_list(opts) do
    cond do
      n < 3 -> {:error, :too_few_seats}
      rem(n, 2) == 0 -> {:error, :even_committee}
      true -> do_assign(n, opts)
    end
  end

  defp do_assign(n, opts) do
    case Keyword.get(opts, :seats) || Application.get_env(:crane, :auditor_seats) do
      specs when is_list(specs) and specs != [] ->
        {:ok,
         specs |> Enum.take(n) |> Enum.with_index() |> Enum.map(fn {s, i} -> normalize(s, i) end)}

      _ ->
        pool = Enum.map(eligible_models(), &Map.put(&1, :kind, :vendor))

        case pool do
          [] ->
            {:error, :no_eligible_models}

          pool ->
            distinct = Enum.take(pool, n)

            repeats =
              if length(distinct) < n do
                strongest = hd(pool)
                List.duplicate(strongest, n - length(distinct))
              else
                []
              end

            specs =
              (Enum.map(distinct, &Map.put(&1, :diversity, :distinct)) ++
                 Enum.map(repeats, &Map.put(&1, :diversity, :repeated)))
              |> Enum.with_index()
              |> Enum.map(fn {m, i} ->
                %{
                  id: Enum.at(@seat_ids, i),
                  kind: m.kind,
                  profile: Map.get(m, :profile),
                  model: m.model,
                  temperature: Enum.at(@temperatures, i, 0.5),
                  diversity: m.diversity
                }
              end)

            {:ok, specs}
        end
    end
  end

  @spec diversity([spec()]) :: :distinct | :degraded
  def diversity(specs) do
    if Enum.any?(specs, &(&1.diversity == :repeated)), do: :degraded, else: :distinct
  end

  @spec ask_fn(spec(), String.t(), keyword()) :: ([map()] -> {:ok, String.t()} | {:error, term()})
  def ask_fn(seat, session_id, ask_opts \\ [])

  def ask_fn(%{kind: :vendor} = seat, session_id, ask_opts) do
    fn messages ->
      opts =
        %{model: seat.model, temperature: seat.temperature, max_tokens: max_tokens()}
        |> Map.merge(budget_opts(session_id, ask_opts))

      case Crane.Tools.VendorModel.chat_metered(
             "#{label(ask_opts)}-#{session_id}-#{seat.id}",
             seat.profile,
             messages,
             opts
           ) do
        {:ok, %{content: content}} when is_binary(content) and content != "" -> {:ok, content}
        {:ok, other} -> {:error, {:empty_completion, other}}
        {:error, class, msg} -> {:error, {class, msg}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def ask_fn(%{kind: kind}, _session_id, _ask_opts) when kind != :vendor do
    fn _messages -> {:error, {:unknown_seat_kind, kind}} end
  end

  @spec seats_for([spec()], String.t(), keyword()) :: [Crane.Auditor.Committee.seat()]
  def seats_for(specs, session_id, ask_opts \\ []) do
    Enum.map(specs, fn s ->
      case Map.get(s, :ask) do
        ask when is_function(ask, 1) ->
          %{id: s.id, model: to_string(Map.get(s, :model, "scripted")), ask: ask}

        _ ->
          %{id: s.id, model: "#{s.kind}:#{s.model}", ask: ask_fn(s, session_id, ask_opts)}
      end
    end)
  end

  defp budget_opts(session_id, ask_opts) do
    class = Keyword.get(ask_opts, :call_class)
    base = if class, do: %{call_class: class}, else: %{}

    case Keyword.get(ask_opts, :budget_check, :auditor) do
      :auditor -> Map.put(base, :budget_check, fn -> Crane.Auditor.Budget.check(session_id) end)
      :system -> base
      fun when is_function(fun, 0) -> Map.put(base, :budget_check, fun)
    end
  end

  defp label(ask_opts), do: Keyword.get(ask_opts, :label, "auditor")

  defp normalize(spec, i) when is_map(spec) do
    kind = spec[:kind] || spec["kind"] || :vendor

    %{
      id: spec[:id] || spec["id"] || Enum.at(@seat_ids, i),
      kind: if(is_binary(kind), do: String.to_existing_atom(kind), else: kind),
      profile: spec[:profile] || spec["profile"],
      model: spec[:model] || spec["model"],
      temperature: spec[:temperature] || spec["temperature"] || Enum.at(@temperatures, i, 0.5),
      diversity: spec[:diversity] || spec["diversity"] || :distinct
    }
  end

  defp text_tier?(entry), do: Enum.any?(entry.tiers, &(&1 != :vision_analysis))

  defp e3_pass?(entry) do
    Enum.any?(entry.benchmarks || [], fn b ->
      Map.get(b, :probe) == :e3 and Map.get(b, :result) == :pass
    end)
  end

  defp family(model) do
    name = model |> String.split("/") |> List.last() |> String.downcase()

    case Regex.run(~r/^[a-z]+/, name) do
      [prefix] -> prefix
      _ -> name
    end
  end

  defp max_tokens, do: Application.get_env(:crane, :auditor_seat_max_tokens, 1_800)
end
