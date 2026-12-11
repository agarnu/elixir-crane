# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Sandbox do
  @moduledoc """
  The code sandbox's kernel fence: whether it is required, and whether this host provides it.

  The `code_act` tool runs model-written Python in a runner that restricts itself with
  Landlock (filesystem and TCP) and seccomp (no process start) before it reads any code.
  `CRANE_SANDBOX_REQUIRE_FENCE` (application env `:sandbox_require_fence`, default `true`)
  decides what happens when the kernel cannot provide that fence:

    * `true`  - `code_act` refuses to run, with an error that says the fence is missing;
    * `false` - `code_act` runs anyway and every result carries `fenced: false` and a warning.

  `status/1` reports the detected state for `GET /health` under the `sandbox` key:
  `fenced` (the fence arms on this host), `unfenced` (it does not, and code runs without it
  because the requirement is off) or `unavailable` (it does not, and code is refused, or the
  runner cannot start at all). The probe starts the runner once and the answer is cached
  for the life of the node.
  """

  alias Crane.CodeactRunner

  @cache_key {__MODULE__, :probe}

  @doc "True unless the operator explicitly allowed unfenced code execution."
  @spec require_fence?() :: boolean()
  def require_fence?, do: Application.get_env(:crane, :sandbox_require_fence, true) != false

  @doc "The detected sandbox state, as a JSON-ready map."
  @spec status(keyword()) :: map()
  def status(opts \\ []) do
    {armed?, detail} =
      case Keyword.fetch(opts, :probe) do
        {:ok, result} -> result
        :error -> cached_probe()
      end

    require? = Keyword.get(opts, :require_fence, require_fence?())

    %{
      state: state(armed?, require?),
      require_fence: require?,
      code_act_enabled: Application.get_env(:crane, :codeact_enabled, false) == true,
      detail: detail
    }
  end

  @doc "Maps a probe result and the requirement to `fenced`, `unfenced` or `unavailable`."
  @spec state(boolean() | :no_runner, boolean()) :: String.t()
  def state(true, _require?), do: "fenced"
  def state(:no_runner, _require?), do: "unavailable"
  def state(false, true), do: "unavailable"
  def state(false, false), do: "unfenced"

  @doc "Forgets the cached probe, so the next `status/1` probes again."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@cache_key)
    :ok
  end

  defp cached_probe do
    case :persistent_term.get(@cache_key, :miss) do
      :miss ->
        result = probe()
        :persistent_term.put(@cache_key, result)
        result

      result ->
        result
    end
  end

  @doc "Starts the code runner once with the default fence and reports whether it armed."
  @spec probe() :: {boolean() | :no_runner, String.t() | nil}
  def probe do
    case CodeactRunner.start(sandbox: :workspace, network: false, capabilities: []) do
      {:ok, runner} ->
        try do
          if CodeactRunner.sandboxed?(runner, network: false) do
            {true, nil}
          else
            {false, landlock_detail(runner.landlock)}
          end
        after
          CodeactRunner.stop(runner)
        end

      {:error, reason} ->
        {:no_runner, "runner did not start: " <> inspect(reason, limit: 5, printable_limit: 200)}
    end
  rescue
    e -> {:no_runner, "probe raised: " <> Exception.message(e)}
  end

  defp landlock_detail(%{} = ll) do
    case Map.get(ll, "error") do
      nil -> "fence incomplete: " <> inspect(ll, limit: 10, printable_limit: 200)
      error -> to_string(error)
    end
  end

  defp landlock_detail(other), do: "no fence report: " <> inspect(other, limit: 5)
end
