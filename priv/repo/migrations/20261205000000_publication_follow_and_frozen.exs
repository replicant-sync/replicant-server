defmodule ReplicantServer.Repo.Migrations.PublicationFollowAndFrozen do
  use Ecto.Migration

  def change do
    alter table(:documents) do
      add :follows_source, :boolean, null: false, default: false
      add :frozen_at, :utc_datetime_usec
    end

    create unique_index(:documents, [:source_doc_id],
             where: "follows_source AND deleted_at IS NULL",
             name: :documents_one_follower_per_source
           )
  end
end
