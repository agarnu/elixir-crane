# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.Switches do
  @moduledoc """
  Carve-in switches: named on/off gates for capabilities that widen the base reach of the
  reasoning loop. Each switch covers one or more permission classes. A switch's effective
  state is resolved in order from a per-job override, an operator override held in an ETS
  table, boot configuration, and then the built-in default. The module reports whether a set
  of required classes is blocked by an off switch, builds the refusal message, and returns a
  snapshot of every switch with its source. Operator and job changes are written to the event
  log, and operator changes are also written to the audit log.
  - state/2 returns the effective :on or :off state of a switch
  - blocking/3 and blocking_action/3 find the first off switch that covers a reach
  - set/3 and clear/1 change operator overrides through the GenServer
  - set_job_override/3 records a per-job override in job metadata
  - snapshot/1 lists every switch with its state, source, and default
  """

  use GenServer

  use Crane.Introspectable,
    name: "carve_in_switches",
    summary:
      "carve-in switches: each widened capability's on/off state and where that state came from",
    via: :status

  require Logger

  @table :crane_carve_in_switches

  @switches %{
    code_exec_sandboxed: %{
      classes: [:code_exec_sandboxed],
      default: :on,
      doc: "code_act inside the Landlock scope (the :trusted base reach)"
    },
    filesystem_write_scoped: %{
      classes: [:filesystem_write_scoped],
      default: :on,
      doc: "file_write inside the write workspace (the :trusted base reach)"
    },
    filesystem_write_bounded: %{
      classes: [:filesystem_write_bounded],
      default: :on,
      doc:
        "file_write under a registered write scope (Crane.Permissions.WriteScopes), bounded by the " <>
          "tool to the scope's permitted change; off = no file_write under a scope root at all"
    },
    script_run: %{
      classes: [:script_exec_sandboxed],
      default: :on,
      doc: "run_script: a published, hash-pinned script under the Landlock scope"
    },
    script_publish: %{
      classes: [:script_publish],
      default: :on,
      doc: "script_publish: promote a draft into the governed script store after a workgroup vote"
    },
    script_runtimes_other: %{
      classes: [:script_exec_foreign_runtime],
      default: :off,
      doc: "run_script with a runtime other than python (sh, perl) through the same launcher"
    },
    code_change_proposals: %{
      classes: [:code_change_proposal],
      default: :on,
      doc:
        "propose_code_change: file a governed proposal to change crane's own code, incl. security/governance modules"
    },
    code_build: %{
      classes: [:code_build, :code_review],
      default: :off,
      doc:
        "self-modification stage 1: code_build (compile + test a proposed change in a sandboxed " <>
          "workspace) and code_review (an independent verdict on a proposal). Observe-only; nothing applies"
    },
    code_exec_unsandboxed: %{
      classes: [:filesystem_write],
      tools: ["code_act"],
      default: :off,
      doc:
        "code_act sandbox: none (the lock reaching :filesystem_write): mandate-gated, and off by default"
    },
    codeact_network: %{
      classes: [:network_egress],
      tools: ["code_act"],
      default: :off,
      doc:
        "code_act 'network' capability: TCP unrestricted by Landlock (firewall still bounds it)"
    },
    process_exec: %{
      classes: [:process_exec, :shell],
      tools: ["shell_exec", "code_act", "verify"],
      default: :on,
      doc:
        "shell_exec and the code_act 'subprocess' capability (both :locked; verify needs shell_exec)"
    },
    actor_spawn: %{
      classes: [:actor_spawn],
      default: :on,
      doc: "spawn_actor (:locked, :strong, operator-signed)"
    },
    skill_mutation: %{
      classes: [:skill_mutation],
      default: :on,
      doc: "patch_skill (:locked, :strong)"
    },
    data_store: %{
      classes: [:data_store_read, :data_store_write, :data_store_access_request],
      default: :on,
      doc:
        "data_store reads and row writes (query / insert / update / delete) on crane-authored stores, " <>
          "and asking a store's owners for access (request_access)"
    },
    data_store_ddl: %{
      classes: [:data_store_ddl],
      default: :on,
      doc:
        "data_store structure changes: create_store / create_table / alter_table / drop_table / drop_store"
    }
  }
  @action_classes %{
    "code_change:ratify" => [:code_change_proposal],
    "script_publish" => [:script_publish]
  }

  @type state :: :on | :off

  @spec all() :: %{atom() => map()}
  def all, do: @switches

  @spec known?(atom() | String.t()) :: boolean()
  def known?(name) when is_atom(name), do: Map.has_key?(@switches, name)
  def known?(name) when is_binary(name), do: name |> to_name() |> known?()
  def known?(_), do: false

  @spec switches_for_class(atom()) :: [atom()]
  def switches_for_class(class) when is_atom(class) do
    @switches
    |> Enum.filter(fn {_n, %{classes: cs}} -> class in cs end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @spec action_classes(String.t()) :: [atom()]
  def action_classes(action) when is_binary(action), do: Map.get(@action_classes, action, [])

  @spec state(atom() | String.t(), String.t() | nil) :: state() | {:error, :unknown_switch}
  def state(name, job_id \\ nil)

  def state(name, job_id) when is_binary(name), do: state(to_name(name), job_id)

  def state(name, job_id) when is_atom(name) do
    case Map.fetch(@switches, name) do
      :error ->
        {:error, :unknown_switch}

      {:ok, %{default: default}} ->
        job_override(name, job_id) ||
          operator_override(name) ||
          boot_config(name) ||
          default
    end
  end

  @spec blocking([atom()], String.t() | nil, keyword()) :: {atom(), atom()} | nil
  def blocking(reach, job_id \\ nil, opts \\ []) when is_list(reach) do
    tool = Keyword.get(opts, :tool)

    Enum.find_value(reach, fn class ->
      class
      |> switches_for_class()
      |> Enum.filter(&applies_to?(&1, tool))
      |> Enum.find_value(fn switch -> if state(switch, job_id) == :off, do: {switch, class} end)
    end)
  end

  @spec blocking_action(String.t(), map(), String.t() | nil) :: {atom(), atom()} | nil
  def blocking_action(action, instance, job_id \\ nil)
      when is_binary(action) and is_map(instance) do
    reach =
      Crane.Mandate.Strength.reach_for(action, instance)
      |> Enum.reject(&(&1 == :unclassified))
      |> Kernel.++(action_classes(action))
      |> Enum.uniq()

    blocking(reach, job_id, tool: action)
  end

  defp applies_to?(switch, tool) do
    case Map.get(@switches[switch], :tools) do
      nil -> true
      tools when is_list(tools) -> is_binary(tool) and tool in tools
    end
  end

  @spec message({atom(), atom()}) :: String.t()
  def message({switch, class}) do
    "carve-in switch '#{switch}' is off (covers #{inspect(class)}); this capability is " <>
      "switched off by the operator for this deployment or job — no mandate, privilege or " <>
      "authority opens it. Report the need; do not retry with different parameters."
  end

  @spec status() :: map()
  def status, do: %{switches: snapshot(), off: for(%{name: n, state: :off} <- snapshot(), do: n)}

  @spec snapshot(String.t() | nil) :: [map()]
  def snapshot(job_id \\ nil) do
    @switches
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, %{classes: classes, default: default, doc: doc}} ->
      {source, value} =
        cond do
          s = job_override(name, job_id) -> {:job, s}
          s = operator_override(name) -> {:operator, s}
          s = boot_config(name) -> {:boot_config, s}
          true -> {:default, default}
        end

      %{name: name, state: value, source: source, default: default, classes: classes, doc: doc}
    end)
  end

  @spec set(atom() | String.t(), state() | String.t(), keyword()) ::
          {:ok, map()} | {:error, :unknown_switch | :bad_state | :switches_down}
  def set(name, state, opts \\ [])

  def set(name, state, opts) when is_binary(name), do: set(to_name(name), state, opts)
  def set(name, "on", opts), do: set(name, :on, opts)
  def set(name, "off", opts), do: set(name, :off, opts)

  def set(name, state, opts) when is_atom(name) and state in [:on, :off] do
    cond do
      not known?(name) ->
        {:error, :unknown_switch}

      is_nil(Process.whereis(__MODULE__)) ->
        {:error, :switches_down}

      true ->
        GenServer.call(
          __MODULE__,
          {:set, name, state, Keyword.get(opts, :by), Keyword.get(opts, :reason)}
        )
    end
  end

  def set(_name, _state, _opts), do: {:error, :bad_state}

  @spec clear(atom() | String.t()) :: :ok | {:error, :unknown_switch | :switches_down}
  def clear(name) when is_binary(name), do: clear(to_name(name))

  def clear(name) when is_atom(name) do
    cond do
      not known?(name) -> {:error, :unknown_switch}
      is_nil(Process.whereis(__MODULE__)) -> {:error, :switches_down}
      true -> GenServer.call(__MODULE__, {:clear, name})
    end
  end

  @spec set_job_override(String.t(), atom() | String.t(), state() | String.t()) ::
          :ok | {:error, :unknown_switch | :bad_state | :no_such_job}
  def set_job_override(job_id, name, state) when is_binary(name),
    do: set_job_override(job_id, to_name(name), state)

  def set_job_override(job_id, name, "on"), do: set_job_override(job_id, name, :on)
  def set_job_override(job_id, name, "off"), do: set_job_override(job_id, name, :off)

  def set_job_override(job_id, name, state)
      when is_binary(job_id) and is_atom(name) and state in [:on, :off] do
    cond do
      not known?(name) ->
        {:error, :unknown_switch}

      true ->
        case Crane.ContextBuffer.get_job_meta(job_id) do
          nil ->
            {:error, :no_such_job}

          meta ->
            current = Map.get(meta, :switch_overrides, %{})

            Crane.ContextBuffer.merge_job_meta(job_id, %{
              switch_overrides: Map.put(current, name, state)
            })

            Crane.EventLog.append("governance", "carve_in_switch_job_override", %{
              job_id: job_id,
              switch: name,
              state: state
            })

            :ok
        end
    end
  end

  def set_job_override(_job, _name, _state), do: {:error, :bad_state}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    _ = :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    validate_boot_config!()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:set, name, state, by, reason}, _from, s) do
    :ets.insert(@table, {name, state})

    payload = %{
      switch: name,
      state: state,
      by: by,
      reason: reason,
      classes: @switches[name].classes
    }

    Crane.EventLog.append("governance", "carve_in_switch_set", payload)
    Crane.Audit.log("governance", "carve_in_switch_set", payload)

    Logger.warning(
      "[switches] #{name} -> #{state} by #{inspect(by)}#{if reason, do: " (#{reason})", else: ""}"
    )

    {:reply, {:ok, %{name: name, state: state, source: :operator}}, s}
  end

  def handle_call({:clear, name}, _from, s) do
    :ets.delete(@table, name)
    Crane.EventLog.append("governance", "carve_in_switch_cleared", %{switch: name})
    {:reply, :ok, s}
  end

  defp job_override(_name, nil), do: nil

  defp job_override(name, job_id) when is_binary(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{switch_overrides: %{} = o} ->
        case Map.get(o, name) do
          s when s in [:on, :off] -> s
          _ -> nil
        end

      _ ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  defp operator_override(name) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, name) do
          [{^name, s}] -> s
          [] -> nil
        end
    end
  end

  defp boot_config(name) do
    case Application.get_env(:crane, :carve_in_switches, %{}) do
      %{} = m ->
        case Map.get(m, name) do
          s when s in [:on, :off] -> s
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp validate_boot_config! do
    case Application.get_env(:crane, :carve_in_switches, %{}) do
      %{} = m ->
        case Enum.reject(Map.keys(m), &known?/1) do
          [] ->
            :ok

          unknown ->
            raise ArgumentError, "CRANE_CARVE_INS names unknown switches: #{inspect(unknown)}"
        end

      other ->
        raise ArgumentError,
              "config :crane, :carve_in_switches must be a map, got #{inspect(other)}"
    end
  end

  defp to_name(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> :__unknown_switch__
  end
end
