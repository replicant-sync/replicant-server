defmodule ReplicantServer.Accounts.User do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "users" do
    field :email, :string
    field :username, :string
    field :display_name, :string
    field :last_seen_at, :utc_datetime_usec

    has_many :documents, ReplicantServer.Documents.Document

    timestamps(type: :utc_datetime_usec, updated_at: false, inserted_at: :created_at)
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:email, :username, :display_name, :last_seen_at])
    |> validate_required([:email])
    |> unique_constraint(:email)
    |> unique_constraint(:username)
  end

  @username_format ~r/^[a-z0-9_.]{2,32}$/

  @doc """
  Changeset for user-editable profile fields. Usernames are normalised
  (see `ReplicantServer.Accounts.normalize_username/1`) before validation.
  """
  def profile_changeset(user, attrs) do
    user
    |> cast(attrs, [:username, :display_name])
    |> update_change(:username, &ReplicantServer.Accounts.normalize_username/1)
    |> validate_format(:username, @username_format)
    |> validate_change(:username, fn :username, name ->
      if String.contains?(name, ".."), do: [username: "cannot contain \"..\""], else: []
    end)
    |> unique_constraint(:username)
    |> update_change(:display_name, &blank_to_nil(String.trim(&1)))
    |> validate_length(:display_name, max: 32)
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
