defmodule Crane.Repo.Migrations.AddEmbeddingsToContextChunks do
  use Ecto.Migration

  def up do
    execute("CREATE EXTENSION IF NOT EXISTS vector")

    alter table(:context_chunks) do
      add(:embedding, :vector, size: 768)
    end

    execute(
      "CREATE INDEX context_chunks_embedding_hnsw ON context_chunks USING hnsw (embedding vector_cosine_ops)"
    )
  end

  def down do
    execute("DROP INDEX IF EXISTS context_chunks_embedding_hnsw")

    alter table(:context_chunks) do
      remove(:embedding)
    end
  end
end
