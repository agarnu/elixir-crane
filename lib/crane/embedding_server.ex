# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EmbeddingServer do
  @moduledoc """
  Provides text embeddings for the rest of the application as a named GenServer. It loads an
  embedding model at startup and answers requests for document text, query text, or generic
  text. Document and query inputs get different prefixes before inference, and each inference
  runs in a separate task with a fixed timeout. If the model fails to load, requests return an
  error instead of an embedding.
  - embed_document/1 and embed_query/1 add their prefix and send the text to the server.
  - embed/1 is an alias for embed_document/1.
  - Results are {:ok, floats} on success, or {:error, reason} such as :model_unavailable or
    :inference_timeout.
  """

  use GenServer
  require Logger

  @model_id {:hf, "nomic-ai/nomic-embed-text-v1.5"}
  @sequence_length 512
  @inference_timeout_ms 15_000

  @doc_prefix "search_document: "
  @query_prefix "search_query: "

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @spec embed_document(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed_document(text) when is_binary(text) do
    GenServer.call(__MODULE__, {:embed, @doc_prefix <> text}, @inference_timeout_ms + 1_000)
  end

  @spec embed_query(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed_query(text) when is_binary(text) do
    GenServer.call(__MODULE__, {:embed, @query_prefix <> text}, @inference_timeout_ms + 1_000)
  end

  @spec embed(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed(text), do: embed_document(text)

  @impl true
  def init(:ok) do
    Logger.info("[embedding_server] loading nomic-embed-text-v1.5 (EXLA :host)…")
    send(self(), :load_model)
    {:ok, %{serving: nil}}
  end

  @impl true
  def handle_info(:load_model, state) do
    case load() do
      {:ok, serving} ->
        Logger.info(
          "[embedding_server] nomic-embed-text-v1.5 ready (EXLA :host, seq=#{@sequence_length}, 768d)"
        )

        {:noreply, %{state | serving: serving}}

      {:error, reason} ->
        Logger.warning(
          "[embedding_server] embedding model unavailable; capability search and recall " <>
            "fall back to lexical matching only (image built without the model, or its " <>
            "cache is unreadable): #{inspect(reason)}"
        )

        {:noreply, state}
    end
  end

  @impl true
  def handle_call({:embed, _text}, _from, %{serving: nil} = state) do
    {:reply, {:error, :model_unavailable}, state}
  end

  def handle_call({:embed, text}, from, %{serving: serving} = state) do
    timeout = @inference_timeout_ms

    Task.start(fn ->
      result =
        try do
          task =
            Task.async(fn ->
              %{embedding: embedding} = Nx.Serving.run(serving, text)
              Nx.to_list(embedding)
            end)

          case Task.yield(task, timeout) || Task.shutdown(task) do
            {:ok, vec} -> {:ok, vec}
            nil -> {:error, :inference_timeout}
          end
        rescue
          e -> {:error, Exception.message(e)}
        end

      GenServer.reply(from, result)
    end)

    {:noreply, state}
  end

  defp load do
    with {:ok, model_info} <-
           Bumblebee.load_model(@model_id,
             backend: {EXLA.Backend, client: :host}
           ),
         {:ok, tokenizer} <- Bumblebee.load_tokenizer(@model_id) do
      serving =
        Bumblebee.Text.TextEmbedding.text_embedding(model_info, tokenizer,
          output_attribute: :hidden_state,
          output_pool: :mean_pooling,
          embedding_processor: :l2_norm,
          compile: [batch_size: 1, sequence_length: @sequence_length],
          defn_options: [compiler: EXLA, client: :host]
        )

      {:ok, serving}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
