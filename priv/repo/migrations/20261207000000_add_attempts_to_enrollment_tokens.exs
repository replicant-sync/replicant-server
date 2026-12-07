defmodule ReplicantServer.Repo.Migrations.AddAttemptsToEnrollmentTokens do
  use Ecto.Migration

  def change do
    alter table(:enrollment_tokens) do
      add :attempts, :integer, null: false, default: 0
    end
  end
end
