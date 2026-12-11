defmodule Crane.Repo.Migrations.AddChunkTypeToContextChunks do
  use Ecto.Migration

  def up do
    alter table(:context_chunks) do
      add(:chunk_type, :text, null: false, default: "observation")
      add(:status, :text)
      add(:gap_reason, :text)
    end

    execute(
      "CREATE INDEX context_chunks_open_gaps ON context_chunks(job_id) WHERE chunk_type = 'gap' AND status = 'open' AND valid_until IS NULL"
    )
  end

  def down do
    execute("DROP INDEX IF EXISTS context_chunks_open_gaps")

    alter table(:context_chunks) do
      remove(:gap_reason)
      remove(:status)
      remove(:chunk_type)
    end
  end
end
