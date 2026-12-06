defmodule ReplicantServer.Repo.Migrations.LowercaseUsernames do
  use Ecto.Migration

  def change do
    execute("UPDATE users SET username = lower(username) WHERE username IS NOT NULL", "")

    create constraint(:users, :users_username_lowercase, check: "username = lower(username)")
  end
end
