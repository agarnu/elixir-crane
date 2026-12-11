# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vision do
  @moduledoc """
  Handles vision requests for images referenced by file path. It classifies artifacts by
  extension and existence, then selects a backend from the configured vision profiles: a local
  server reachable over TCP, or a vendor model chain filtered to approved vision models. The
  image is sent as a base64 data URI alongside a prompt. A privilege gate runs before the
  call, image reads are size-limited, and failed models fall through to the next in the chain.
  Truncated, empty, or non-vision replies are rejected.
  - see/3 reads an image and returns the model's text with the serving profile and model
  - resolve/1 returns the first available backend or a no-backend error
  - available/1 lists usable backends, with an optional preferred profile first
  - classify_artifact/1 reports whether a string names an existing image file
  - profiles/0 returns the configured vision profile order
  """

  alias Crane.{LlmAdapter, ModelProfile}
  alias Crane.Channels.Intake

  require Logger

  @image_exts ~w(.png .jpg .jpeg .webp .gif .bmp)
  @default_max_tokens 600
  @local_probe_timeout_ms 500
  @max_image_bytes 20_000_000

  @type backend ::
          %{profile: String.t(), kind: :local, host: String.t(), port: integer()}
          | %{
              profile: String.t(),
              kind: :vendor,
              vendor_profile: atom(),
              models: [String.t()],
              chain: [{atom(), String.t()}]
            }

  @spec image_extensions() :: [String.t()]
  def image_extensions, do: @image_exts

  @spec classify_artifact(term()) :: {:ok, String.t()} | {:missing, String.t()} | :not_an_image
  def classify_artifact(artifact) when is_binary(artifact) do
    path = String.trim(artifact)

    cond do
      path == "" -> :not_an_image
      String.contains?(path, "\n") -> :not_an_image
      String.downcase(Path.extname(path)) not in @image_exts -> :not_an_image
      File.regular?(path) -> {:ok, path}
      true -> {:missing, path}
    end
  end

  def classify_artifact(_), do: :not_an_image

  @spec profiles() :: [String.t()]
  def profiles do
    Application.get_env(:crane, :vision_profile_order) || ModelProfile.vision_profiles()
  end

  @spec available(keyword()) :: [backend()]
  def available(opts \\ []) do
    prefer = normalize_prefer(opts[:prefer])

    profiles()
    |> Enum.map(&backend_for(&1, opts))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn %{profile: p} -> if p == prefer, do: 0, else: 1 end)
  end

  @spec resolve(keyword()) ::
          {:ok, backend()} | {:error, {:no_vision_backend_available, [String.t()]}}
  def resolve(opts \\ []) do
    case available(opts) do
      [backend | _] -> {:ok, backend}
      [] -> {:error, {:no_vision_backend_available, profiles()}}
    end
  end

  @spec see(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def see(path, prompt, opts \\ []) do
    with {:ok, backend} <- resolve(opts),
         {:ok, bytes} <- read_image(path),
         :ok <- privilege(opts) do
      messages = build_messages(prompt, bytes, path, opts)
      call(backend, messages, opts)
    end
  end

  defp backend_for(profile, opts) do
    case ModelProfile.get(profile) do
      %{backend: :llamacpp} ->
        if Crane.Routing.explicit_mode() != :remote_only, do: local_backend(profile, opts)

      %{} -> vendor_backend(profile)
      nil -> nil
    end
  end

  defp local_backend(profile, opts) do
    case ModelProfile.connection(profile) do
      %{host: host, port: port} when is_binary(host) and is_integer(port) ->
        reachable? = seam(opts, :reachable_fn, :vision_reachable_fn, &reachable?/2)

        if reachable?.(host, port) do
          %{profile: profile, kind: :local, host: host, port: port}
        end

      _ ->
        nil
    end
  end

  defp vendor_backend(profile) do
    with {:ok, %{chain: [_ | _] = chain}} <- ModelProfile.vision_models(profile),
         {:ok, [_ | _] = approved} <-
           Intake.approved_vision_models(Enum.map(chain, &elem(&1, 1))) do
      chain = Enum.filter(chain, fn {_p, m} -> m in approved end)
      [{vendor_profile, _} | _] = chain

      %{
        profile: profile,
        kind: :vendor,
        vendor_profile: vendor_profile,
        models: Enum.map(chain, &elem(&1, 1)),
        chain: chain
      }
    else
      _ -> nil
    end
  end

  defp reachable?(host, port) do
    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false],
           @local_probe_timeout_ms
         ) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  defp normalize_prefer(nil), do: nil

  defp normalize_prefer(profile) when is_binary(profile) do
    case String.trim(profile) do
      "" -> nil
      "vision-auto" -> nil
      other -> other
    end
  end

  defp normalize_prefer(profile) when is_atom(profile), do: normalize_prefer(to_string(profile))
  defp normalize_prefer(_), do: nil

  defp read_image(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @max_image_bytes ->
        {:error, {:image_too_large, path, size}}

      {:ok, _} ->
        case File.read(path) do
          {:ok, bytes} -> {:ok, bytes}
          {:error, reason} -> {:error, {:image_unreadable, path, reason}}
        end

      {:error, reason} ->
        {:error, {:image_unreadable, path, reason}}
    end
  end

  defp privilege(opts) do
    fun = seam(opts, :privilege_fn, :vision_privilege_fn, &default_privilege/1)
    fun.(Keyword.get(opts, :site, "vision.see"))
  end

  defp seam(opts, key, env_key, default) do
    Keyword.get(opts, key) || Application.get_env(:crane, env_key) || default
  end

  defp default_privilege(site) do
    case Crane.Mandate.Gate.require("vision:verify", %{}, Intake.vision_principal(),
           context: %{site: site}
         ) do
      {:ok, _admission} -> :ok
      {:error, reason} -> {:error, {:vision_privilege_refused, reason}}
    end
  end

  defp build_messages(prompt, bytes, path, opts) do
    image = %{
      type: "image_url",
      image_url: %{url: "data:#{mime_for(path)};base64,#{Base.encode64(bytes)}"}
    }

    case Keyword.get(opts, :messages) do
      nil ->
        [%{role: "user", content: [%{type: "text", text: prompt}, image]}]

      messages when is_list(messages) ->
        attach_image(messages, image)
    end
  end

  defp attach_image(messages, image) do
    last_user =
      messages
      |> Enum.with_index()
      |> Enum.filter(fn {m, _} -> Map.get(m, :role, Map.get(m, "role")) == "user" end)
      |> List.last()

    case last_user do
      {msg, index} ->
        text = Map.get(msg, :content, Map.get(msg, "content", ""))

        content =
          if is_list(text), do: text ++ [image], else: [%{type: "text", text: text}, image]

        List.replace_at(messages, index, %{role: "user", content: content})

      nil ->
        messages ++ [%{role: "user", content: [image]}]
    end
  end

  defp mime_for(path) do
    case Path.extname(path) |> String.downcase() do
      ".png" -> "image/png"
      ".webp" -> "image/webp"
      ".gif" -> "image/gif"
      ".bmp" -> "image/bmp"
      _ -> "image/jpeg"
    end
  end

  defp call(%{kind: :local, profile: profile, host: host, port: port}, messages, opts) do
    llm_opts = %{
      host: host,
      port: port,
      max_tokens: Keyword.get(opts, :max_tokens, @default_max_tokens),
      temperature: Keyword.get(opts, :temperature, 0.3)
    }

    local_fn = seam(opts, :local_fn, :vision_local_fn, &LlmAdapter.chat_complete/3)

    case local_fn.(Keyword.get(opts, :job_id), messages, llm_opts) do
      {:ok, %{finish_reason: "length"} = res} ->
        {:error, {:truncated_vision_response, Map.take(res, [:tokens])}}

      {:ok, %{content: text}} when is_binary(text) and text != "" ->
        {:ok, %{text: text, profile: profile, model: profile}}

      {:ok, other} ->
        {:error, {:empty_vision_response, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(
         %{kind: :vendor, profile: profile, vendor_profile: vendor, models: models} = backend,
         messages,
         opts
       ) do
    chain = Map.get(backend, :chain) || Enum.map(models, &{vendor, &1})

    case try_chain(chain, messages, opts, []) do
      {:ok, %{text: text, model: model}} ->
        complete_cycle()
        {:ok, %{text: text, profile: profile, model: model}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp try_chain([], _messages, _opts, tried),
    do: {:error, {:vision_chain_exhausted, Enum.reverse(tried)}}

  defp try_chain([{vendor, model} | rest], messages, opts, tried) do
    job_id =
      Keyword.get(opts, :job_id) || "vision-#{System.unique_integer([:positive, :monotonic])}"

    call_opts = %{
      model: model,
      max_tokens: Keyword.get(opts, :max_tokens, @default_max_tokens),
      temperature: Keyword.get(opts, :temperature, 0.3)
    }

    vendor_fn = seam(opts, :vendor_fn, :vision_vendor_fn, &Crane.Tools.VendorModel.chat_metered/4)

    case vendor_fn.(job_id, vendor, messages, call_opts) do
      {:ok, res} ->
        case vendor_reply(vendor, res) do
          {:ok, _} = ok -> ok
          {:error, reason} -> advance(rest, messages, opts, tried, model, reason)
        end

      {:error, kind, message} ->
        advance(rest, messages, opts, tried, model, {kind, message})

      {:error, reason} ->
        advance(rest, messages, opts, tried, model, reason)
    end
  end

  @spec vendor_reply(atom(), map()) ::
          {:ok, %{text: String.t(), model: String.t()}} | {:error, term()}
  def vendor_reply(_vendor, %{finish_reason: "length"} = res),
    do: {:error, {:truncated_vision_response, Map.take(res, [:model, :tokens])}}

  def vendor_reply(vendor, %{content: text, model: served}) when is_binary(text) and text != "" do
    if ModelProfile.vision_capable_vendor_model?(vendor, served),
      do: {:ok, %{text: text, model: served}},
      else: {:error, {:non_vision_model_substituted, served}}
  end

  def vendor_reply(_vendor, res), do: {:error, {:empty_vision_response, res}}

  defp advance(rest, messages, opts, tried, model, reason) do
    Logger.warning("[vision] model #{model} failed: #{inspect(reason)}")
    try_chain(rest, messages, opts, [{model, reason} | tried])
  end

  defp complete_cycle do
    Crane.Mandate.Gate.complete("vision:verify", %{}, Intake.vision_principal())
  end
end
