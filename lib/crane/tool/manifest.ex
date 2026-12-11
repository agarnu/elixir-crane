# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool.Manifest do
  @moduledoc """
  Declares the metadata a tool module publishes about itself: which resource classes it
  reaches, which locks guard it, how its effects and async handles are declared, and whether
  it is read-only. Manifests are built with new/1, which validates each declaration and raises
  ArgumentError on malformed input. The module also looks up a tool's manifest with of/1 and
  answers reach and read-only questions for concrete parameters. Lock matching, including
  parameter matchers and path checks, is delegated to Crane.Tool.Lock.
  - new/1 builds and validates a manifest from keyword options
  - of/1 loads the manifest from a tool module
  - total_reach/1 returns the sorted union of manifest and lock reach classes
  - read_only?/2 decides read-only status for a given parameter map
  - suppressions_justified?/1 checks that every suppression has a non-blank reason
  """

  alias Crane.Tool.Lock

  @type suppression :: %{class: atom(), reason: String.t()}

  @type repeat_decl :: nil | %{kind: :poll, handle: String.t()}

  @type effect_decl ::
          nil
          | %{
              required(:kind) => :external,
              required(:identity) => [String.t()],
              required(:confirm) => String.t() | nil,
              optional(:stamps) => String.t(),
              optional(:replay) => String.t(),
              optional(:disarm) => String.t()
            }

  @type receipt_key :: String.t() | {:any_of, [String.t()]}

  @type opens_decl ::
          nil
          | %{
              :kind => :async,
              :handle => String.t(),
              optional(:when) => [{String.t(), [String.t()]}]
            }

  @type settles_decl ::
          nil
          | %{
              :kind => :async,
              :handle => String.t(),
              :terminal => {String.t(), [String.t()]},
              :artefacts => [String.t()],
              optional(:each) => String.t(),
              optional(:each_handle) => String.t(),
              optional(:opened_as) => String.t(),
              optional(:lost) => [atom()]
            }

  @type t :: %__MODULE__{
          reach: [atom()],
          locks: [Lock.t()],
          key: [String.t()],
          suppress: [suppression()],
          repeat: repeat_decl(),
          effect: effect_decl(),
          receipt: [receipt_key()] | nil,
          opens: opens_decl(),
          settles: settles_decl(),
          readout: boolean(),
          read_when: [map()],
          record: :jobs | nil,
          refutes: [{[String.t()], term(), String.t()}],
          concurrency: :width | :sequenced | :unspecified,
          note: String.t() | nil
        }

  defstruct reach: [],
            locks: [],
            key: [],
            suppress: [],
            repeat: nil,
            effect: nil,
            receipt: nil,
            opens: nil,
            settles: nil,
            readout: false,
            read_when: [],
            record: nil,
            refutes: [],
            concurrency: :unspecified,
            note: nil

  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      reach: opts |> Keyword.get(:reach, []) |> Enum.uniq(),
      locks: opts |> Keyword.get(:locks, []) |> Enum.map(&Lock.new/1),
      key: Keyword.get(opts, :key, []),
      suppress: opts |> Keyword.get(:suppress, []) |> Enum.map(&normalize_suppression/1),
      repeat: opts |> Keyword.get(:repeat) |> normalize_repeat(),
      effect: opts |> Keyword.get(:effect) |> normalize_effect(),
      receipt: opts |> Keyword.get(:receipt) |> normalize_receipt(),
      opens: opts |> Keyword.get(:opens) |> normalize_opens(),
      settles: opts |> Keyword.get(:settles) |> normalize_settles(),
      readout: normalize_readout(Keyword.get(opts, :readout, false)),
      read_when: opts |> Keyword.get(:read_when, []) |> normalize_read_when(),
      record: normalize_record(Keyword.get(opts, :record)),
      refutes: opts |> Keyword.get(:refutes, []) |> normalize_refutes(),
      concurrency: opts |> Keyword.get(:concurrency) |> Crane.Tool.Concurrency.normalize(),
      note: Keyword.get(opts, :note)
    }
  end

  defp normalize_readout(v) when is_boolean(v), do: v

  defp normalize_read_when(patterns) when is_list(patterns) do
    Enum.map(patterns, fn
      %{} = pattern when map_size(pattern) > 0 ->
        Enum.each(pattern, fn {k, matcher} ->
          unless is_binary(k) and Lock.valid_matcher?(matcher) do
            raise ArgumentError,
                  "malformed read_when pattern for #{inspect(k)}: #{inspect(matcher)}"
          end
        end)

        pattern

      other ->
        raise ArgumentError,
              "malformed read_when entry: #{inspect(other)} — expected a non-empty param pattern"
    end)
  end

  defp normalize_record(nil), do: nil
  defp normalize_record(:jobs), do: :jobs

  defp normalize_record(other) do
    raise ArgumentError, "malformed record declaration: #{inspect(other)} — expected :jobs or nil"
  end

  defp normalize_refutes(entries) when is_list(entries) do
    Enum.map(entries, fn
      {[_ | _] = path, value, says} = entry when is_binary(says) and says != "" ->
        if Enum.all?(path, &(is_binary(&1) and &1 != "")) and not is_nil(value),
          do: entry,
          else: raise(ArgumentError, "malformed refutes entry: #{inspect(entry)}")

      other ->
        raise ArgumentError,
              "malformed refutes entry: #{inspect(other)} — expected {[\"result\", \"key\"], value, \"what it says\"}"
    end)
  end

  defp normalize_refutes(other) do
    raise ArgumentError, "malformed refutes declaration: #{inspect(other)} — expected a list"
  end

  defp normalize_readout(other) do
    raise ArgumentError,
          "malformed readout declaration: #{inspect(other)} — expected true or false"
  end

  defp normalize_opens(nil), do: nil

  defp normalize_opens({:async, opts}) when is_list(opts) or is_map(opts) do
    handle = if is_list(opts), do: Keyword.get(opts, :handle), else: Map.get(opts, :handle)

    unless is_binary(handle) and handle != "" do
      raise ArgumentError,
            "malformed opens declaration: {:async, ...} needs handle: \"<result key>\", got #{inspect(opts)}"
    end

    %{kind: :async, handle: handle} |> put_when(source_get(opts, :when))
  end

  defp normalize_opens(%{kind: :async, handle: handle} = decl)
       when is_binary(handle) and handle != "",
       do: %{kind: :async, handle: handle} |> put_when(Map.get(decl, :when))

  defp normalize_opens(other) do
    raise ArgumentError,
          "malformed opens declaration: #{inspect(other)} — expected nil or {:async, handle: \"<result key>\"}"
  end

  defp put_when(decl, nil), do: decl
  defp put_when(decl, []), do: decl

  defp put_when(decl, conds) when is_list(conds) do
    ok? =
      Enum.all?(conds, fn
        {k, vs} when is_binary(k) and k != "" and is_list(vs) and vs != [] ->
          Enum.all?(vs, &(is_binary(&1) and &1 != ""))

        _ ->
          false
      end)

    unless ok? do
      raise ArgumentError,
            "malformed opens declaration: when must be [{\"<result key>\", [\"value\", ...]}, ...], got #{inspect(conds)}"
    end

    Map.put(decl, :when, conds)
  end

  defp put_when(_decl, other) do
    raise ArgumentError,
          "malformed opens declaration: when must be a list of {key, values} pairs, got #{inspect(other)}"
  end

  defp normalize_settles(nil), do: nil

  defp normalize_settles({:async, opts}) when is_list(opts) or is_map(opts) do
    get = fn k -> if is_list(opts), do: Keyword.get(opts, k), else: Map.get(opts, k) end
    build_settles(get.(:handle), get.(:terminal), get.(:artefacts), opts)
  end

  defp normalize_settles(%{kind: :async, handle: handle, terminal: terminal} = decl),
    do: build_settles(handle, terminal, Map.get(decl, :artefacts), decl)

  defp normalize_settles(other) do
    raise ArgumentError,
          "malformed settles declaration: #{inspect(other)} — expected nil or " <>
            "{:async, handle: \"<param name>\", terminal: {\"<result key>\", [\"value\", ...]}}"
  end

  defp build_settles(handle, terminal, artefacts, source) do
    artefacts = artefacts || []

    unless is_list(artefacts) and Enum.all?(artefacts, &(is_binary(&1) and &1 != "")) do
      raise ArgumentError,
            "malformed settles declaration: artefacts must be a list of result-key strings, got #{inspect(artefacts)}"
    end

    unless is_binary(handle) and handle != "" do
      raise ArgumentError,
            "malformed settles declaration: handle must be a param-name string, got #{inspect(handle)} in #{inspect(source)}"
    end

    case terminal do
      {key, values} when is_binary(key) and key != "" and is_list(values) and values != [] ->
        unless Enum.all?(values, &(is_binary(&1) and &1 != "")) do
          raise ArgumentError,
                "malformed settles declaration: terminal values must be non-empty strings, got #{inspect(values)}"
        end

        %{kind: :async, handle: handle, terminal: {key, values}, artefacts: artefacts}
        |> put_each(source_get(source, :each), source_get(source, :each_handle))
        |> put_opened_as(source_get(source, :opened_as))
        |> put_lost(source_get(source, :lost))

      _ ->
        raise ArgumentError,
              "malformed settles declaration: terminal must be {\"<result key>\", [\"value\", ...]}, " <>
                "got #{inspect(terminal)} in #{inspect(source)}"
    end
  end

  defp put_lost(decl, nil), do: decl

  defp put_lost(decl, classes) when is_list(classes) do
    unless Enum.all?(classes, &is_atom/1) do
      raise ArgumentError,
            "malformed settles declaration: lost must be a list of failure-class atoms, got #{inspect(classes)}"
    end

    Map.put(decl, :lost, classes)
  end

  defp put_lost(_decl, other) do
    raise ArgumentError,
          "malformed settles declaration: lost must be a list of failure-class atoms, got #{inspect(other)}"
  end

  defp put_each(decl, nil, nil), do: decl

  defp put_each(decl, each, each_handle)
       when is_binary(each) and each != "" and is_binary(each_handle) and each_handle != "",
       do: Map.merge(decl, %{each: each, each_handle: each_handle})

  defp put_each(_decl, each, each_handle) do
    raise ArgumentError,
          "malformed settles declaration: each/each_handle must be given together as non-empty " <>
            "result-key strings, got each: #{inspect(each)}, each_handle: #{inspect(each_handle)}"
  end

  defp put_opened_as(decl, nil), do: decl
  defp put_opened_as(decl, h) when is_binary(h) and h != "", do: Map.put(decl, :opened_as, h)

  defp put_opened_as(_decl, other) do
    raise ArgumentError,
          "malformed settles declaration: opened_as must be the opener's handle key (non-empty string), got #{inspect(other)}"
  end

  @spec settles_handle_of(map() | nil) :: String.t() | nil
  def settles_handle_of(%{opened_as: h}) when is_binary(h), do: h
  def settles_handle_of(%{handle: h}), do: h
  def settles_handle_of(_), do: nil

  defp source_get(source, k) when is_list(source), do: Keyword.get(source, k)
  defp source_get(source, k) when is_map(source), do: Map.get(source, k)
  defp source_get(_, _), do: nil
  defp normalize_receipt(nil), do: nil

  defp normalize_receipt(keys) when is_list(keys) and keys != [] do
    if Enum.all?(keys, &valid_receipt_key?/1) do
      keys
    else
      raise ArgumentError,
            "malformed receipt declaration: expected a non-empty list of result-key strings " <>
              "(or {:any_of, [\"k1\", \"k2\"]} alternations), got #{inspect(keys)}"
    end
  end

  defp normalize_receipt(other) do
    raise ArgumentError,
          "malformed receipt declaration: expected nil or a non-empty list of result-key strings, " <>
            "got #{inspect(other)}"
  end

  defp valid_receipt_key?(key) when is_binary(key), do: key != ""

  defp valid_receipt_key?({:any_of, keys}) when is_list(keys) and keys != [],
    do: Enum.all?(keys, &(is_binary(&1) and &1 != ""))

  defp valid_receipt_key?(_), do: false
  defp normalize_repeat(nil), do: nil

  defp normalize_repeat({:poll, opts}) when is_list(opts) or is_map(opts) do
    handle = if is_list(opts), do: Keyword.get(opts, :handle), else: Map.get(opts, :handle)

    unless is_binary(handle) and handle != "" do
      raise ArgumentError,
            "malformed repeat declaration: {:poll, ...} needs handle: \"<param name>\", " <>
              "got #{inspect(opts)} (a nil here usually means the manifest reads a module " <>
              "attribute defined further down the file)"
    end

    %{kind: :poll, handle: handle}
  end

  defp normalize_repeat(%{kind: :poll, handle: handle} = decl)
       when is_binary(handle) and handle != "",
       do: decl

  defp normalize_repeat(other) do
    raise ArgumentError,
          "malformed repeat declaration: #{inspect(other)} — expected nil or " <>
            "{:poll, handle: \"<param name>\"}"
  end

  defp normalize_effect(nil), do: nil

  defp normalize_effect({:external, opts}) when is_list(opts) or is_map(opts) do
    get = fn k -> if is_list(opts), do: Keyword.get(opts, k), else: Map.get(opts, k) end
    opts |> then(&build_effect(get.(:identity), get.(:confirm), &1)) |> refine_effect(get, opts)
  end

  defp normalize_effect(%{kind: :external, identity: identity} = decl),
    do:
      identity
      |> build_effect(Map.get(decl, :confirm), decl)
      |> refine_effect(&Map.get(decl, &1), decl)

  defp normalize_effect(other) do
    raise ArgumentError,
          "malformed effect declaration: #{inspect(other)} — expected nil or " <>
            "{:external, identity: [\"<param name>\", ...], confirm: \"<result key>\" | nil}"
  end

  defp build_effect(identity, confirm, source) do
    unless is_list(identity) and Enum.all?(identity, &(is_binary(&1) and &1 != "")) do
      raise ArgumentError,
            "malformed effect declaration: identity must be a list of param-name strings " <>
              "(may be empty for a tool whose effect takes no distinguishing parameter), " <>
              "got #{inspect(identity)} in #{inspect(source)}"
    end

    unless is_nil(confirm) or (is_binary(confirm) and confirm != "") do
      raise ArgumentError,
            "malformed effect declaration: confirm must be nil or a result-map key name, " <>
              "got #{inspect(confirm)} in #{inspect(source)}"
    end

    %{kind: :external, identity: identity, confirm: confirm}
  end

  defp refine_effect(effect, get, source) do
    Enum.reduce([:stamps, :replay, :disarm], effect, fn k, acc ->
      case get.(k) do
        nil ->
          acc

        v when is_binary(v) and v != "" ->
          Map.put(acc, k, v)

        bad ->
          raise ArgumentError,
                "malformed effect declaration: #{k} must be nil or a key name, got #{inspect(bad)} in #{inspect(source)}"
      end
    end)
  end

  @spec total_reach(t()) :: [atom()]
  def total_reach(%__MODULE__{reach: reach, locks: locks}) do
    (reach ++ Enum.flat_map(locks, & &1.reach)) |> Enum.uniq() |> Enum.sort()
  end

  @spec matching_locks(t(), map()) :: [Lock.t()]
  def matching_locks(%__MODULE__{locks: locks}, params) when is_map(params) do
    Enum.filter(locks, &Lock.matches?(&1, params))
  end

  @spec suppressed(t()) :: [atom()]
  def suppressed(%__MODULE__{suppress: s}), do: Enum.map(s, & &1.class)

  @spec suppressions_justified?(t()) :: boolean()
  def suppressions_justified?(%__MODULE__{suppress: s}) do
    Enum.all?(s, fn %{class: c, reason: r} ->
      is_atom(c) and is_binary(r) and String.trim(r) != ""
    end)
  end

  defp normalize_suppression(%{class: c, reason: r}), do: %{class: c, reason: r}
  defp normalize_suppression({c, r}), do: %{class: c, reason: r}

  @spec of(module()) :: t() | nil
  def of(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :manifest, 0) do
      case module.manifest() do
        %__MODULE__{} = m -> m
        _ -> nil
      end
    else
      nil
    end
  end

  def of(_), do: nil

  @spec read_only?(t() | nil) :: boolean()
  def read_only?(
        %__MODULE__{effect: nil, receipt: nil, opens: nil, settles: nil, repeat: nil} = m
      ) do
    m.readout == true or
      (m.reach != [] and
         Enum.all?(m.reach, fn class ->
           class == :eventlog_append or String.ends_with?(Atom.to_string(class), "_read")
         end))
  end

  def read_only?(_), do: false

  @spec read_only?(t() | nil, map()) :: boolean()
  def read_only?(%__MODULE__{} = m, params) when is_map(params) do
    cond do
      read_only?(m) ->
        m
        |> matching_locks(params)
        |> Enum.flat_map(& &1.reach)
        |> Enum.all?(&read_class?/1)

      m.read_when != [] ->
        Enum.any?(m.read_when, &Lock.pattern_matches?(&1, params))

      true ->
        false
    end
  end

  def read_only?(m, _params), do: read_only?(m)

  defp read_class?(class) when is_atom(class),
    do: class == :eventlog_append or String.ends_with?(Atom.to_string(class), "_read")

  defp read_class?(_), do: false
end

defmodule Crane.Tool.Lock do
  @moduledoc false

  @type matcher ::
          term()
          | :any
          | {:gt | :gte | :lt | :lte, number()}
          | {:in, [term()]}
          | {:not, matcher()}
          | {:contains, term()}
          | {:path_under, [String.t()]}

  @type admit :: nil | :standing | :operator

  @type t :: %__MODULE__{
          when: %{optional(String.t()) => matcher()},
          reach: [atom()],
          key: [String.t()],
          admit: admit(),
          note: String.t() | nil
        }

  defstruct when: %{}, reach: [], key: [], admit: nil, note: nil

  @spec new(t() | map() | keyword()) :: t()
  def new(%__MODULE__{} = lock), do: lock

  def new(attrs) when is_list(attrs) or is_map(attrs) do
    get = fn k -> if is_list(attrs), do: Keyword.get(attrs, k), else: Map.get(attrs, k) end
    pattern = get.(:when) || %{}

    Enum.each(pattern, fn {k, matcher} ->
      unless valid_matcher?(matcher) do
        raise ArgumentError,
              "malformed lock matcher for #{inspect(k)}: #{inspect(matcher)} — a numeric " <>
                "comparison needs a number (a `nil` here usually means the manifest reads a " <>
                "module attribute defined further down the file)"
      end
    end)

    %__MODULE__{
      when: pattern,
      reach: Enum.uniq(get.(:reach) || []),
      key: get.(:key) || pattern |> Map.keys() |> Enum.sort(),
      admit: normalize_admit(get.(:admit)),
      note: get.(:note)
    }
  end

  defp normalize_admit(nil), do: nil
  defp normalize_admit(:standing), do: :standing
  defp normalize_admit(:operator), do: :operator

  defp normalize_admit(other) do
    raise ArgumentError,
          "malformed lock admit: #{inspect(other)} — expected nil, :standing or :operator " <>
            "(see Crane.Mandate.Standing)"
  end

  @spec matches?(t(), map()) :: boolean()
  def matches?(%__MODULE__{when: pattern}, params), do: pattern_matches?(pattern, params)

  @spec pattern_matches?(map(), map()) :: boolean()
  def pattern_matches?(pattern, params) when is_map(pattern) and is_map(params) do
    Enum.all?(pattern, fn {k, matcher} ->
      case Map.fetch(params, k) do
        {:ok, v} -> match_value?(matcher, v)
        :error -> false
      end
    end)
  end

  def pattern_matches?(_, _), do: false

  @spec instance(t(), map()) :: map()
  def instance(%__MODULE__{key: key}, params) when is_map(params), do: Map.take(params, key)

  @doc false
  def valid_matcher?(:any), do: true
  def valid_matcher?({:not, m}), do: valid_matcher?(m)
  def valid_matcher?({:in, list}), do: is_list(list)
  def valid_matcher?({op, n}) when op in [:gt, :gte, :lt, :lte], do: is_number(n)
  def valid_matcher?({:contains, v}), do: not is_nil(v)

  def valid_matcher?({:path_under, roots}),
    do:
      is_list(roots) and roots != [] and
        Enum.all?(roots, &(is_binary(&1) and String.starts_with?(&1, "/")))

  def valid_matcher?({op, _})
      when op in [:gt, :gte, :lt, :lte, :in, :not, :contains, :path_under],
      do: false

  def valid_matcher?(_literal), do: true

  defp match_value?(:any, _v), do: true
  defp match_value?({:not, m}, v), do: not match_value?(m, v)
  defp match_value?({:in, list}, v) when is_list(list), do: v in list
  defp match_value?({:contains, x}, v) when is_list(v), do: x in v

  defp match_value?({:contains, x}, v) when is_binary(v) and is_binary(x),
    do: x in (v |> String.split(",", trim: true) |> Enum.map(&String.trim/1))

  defp match_value?({:contains, _}, _v), do: false

  defp match_value?({:path_under, roots}, v) when is_binary(v),
    do: Crane.Permissions.Workspace.within?(v, roots)

  defp match_value?({:path_under, _}, _v), do: false
  defp match_value?({:gt, n}, v) when is_number(v) and is_number(n), do: v > n
  defp match_value?({:gte, n}, v) when is_number(v) and is_number(n), do: v >= n
  defp match_value?({:lt, n}, v) when is_number(v) and is_number(n), do: v < n
  defp match_value?({:lte, n}, v) when is_number(v) and is_number(n), do: v <= n
  defp match_value?({op, _}, _v) when op in [:gt, :gte, :lt, :lte], do: false
  defp match_value?(literal, v), do: literal == v
end
