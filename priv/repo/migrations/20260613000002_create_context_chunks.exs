defmodule Crane.Repo.Migrations.CreateContextChunks do
  use Ecto.Migration

  def up do
    create table(:context_chunks, primary_key: false) do
      add(:id, :bigserial, primary_key: true)
      add(:chunk_id, :text, null: false)
      add(:job_id, :text, null: false)
      add(:step_range_min, :integer)
      add(:step_range_max, :integer)
      add(:tools, {:array, :text}, null: false, default: [])
      add(:failure_classes, {:array, :text}, null: false, default: [])
      add(:summary, :text, null: false, default: "")
      add(:cut_at, :utc_datetime_usec, null: false)
      add(:valid_from, :utc_datetime_usec, null: false)
      add(:valid_until, :utc_datetime_usec)
      add(:confidence, :float, null: false, default: 1.0)
      add(:consolidation_version, :text, null: false, default: "v1")
      add(:turn_count, :integer, null: false, default: 0)
      add(:summary_tsv, :tsvector)
    end

    create(unique_index(:context_chunks, [:chunk_id]))
    create(index(:context_chunks, [:job_id, :valid_from]))

    create(
      index(:context_chunks, [:job_id],
        where: "valid_until IS NULL",
        name: :context_chunks_current
      )
    )

    execute("CREATE INDEX context_chunks_tools_gin ON context_chunks USING GIN(tools)")
    execute("CREATE INDEX context_chunks_fc_gin ON context_chunks USING GIN(failure_classes)")
    execute("CREATE INDEX context_chunks_tsv_gin ON context_chunks USING GIN(summary_tsv)")

    execute("""
    CREATE OR REPLACE FUNCTION context_chunks_tsv_update() RETURNS trigger AS $$
    BEGIN
      NEW.summary_tsv := to_tsvector('english', COALESCE(NEW.summary, ''));
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER context_chunks_tsv_trigger
    BEFORE INSERT OR UPDATE ON context_chunks
    FOR EACH ROW EXECUTE FUNCTION context_chunks_tsv_update();
    """)

    create table(:chunk_edges, primary_key: false) do
      add(:id, :bigserial, primary_key: true)
      add(:from_chunk_id, :text, null: false)
      add(:to_chunk_id, :text, null: false)
      add(:edge_type, :text, null: false)
      add(:label, :text)
      add(:weight, :float, null: false, default: 1.0)
      add(:created_at, :utc_datetime_usec, null: false)
    end

    create(index(:chunk_edges, [:from_chunk_id, :edge_type]))
    create(index(:chunk_edges, [:to_chunk_id, :edge_type]))

    create(
      unique_index(:chunk_edges, [:from_chunk_id, :to_chunk_id, :edge_type, :label],
        name: :chunk_edges_unique
      )
    )
  end

  def down do
    execute("DROP TRIGGER IF EXISTS context_chunks_tsv_trigger ON context_chunks")
    execute("DROP FUNCTION IF EXISTS context_chunks_tsv_update()")
    drop(table(:chunk_edges))
    drop(table(:context_chunks))
  end
end
