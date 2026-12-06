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
    |> check_constraint(:username, name: :users_username_lowercase)
  end

  @username_format ~r/^[a-z0-9_.]{2,32}$/

  @doc """
  Changeset for user-editable profile fields. Usernames are normalised
  (see `ReplicantServer.Accounts.normalize_username/1`) before validation.
  """
  def profile_changeset(user, attrs) do
    user
    |> cast(attrs, [:username, :display_name])
    |> update_change(:username, &normalize_username/1)
    |> validate_format(:username, @username_format)
    |> validate_change(:username, fn :username, name ->
      if String.contains?(name, ".."), do: [username: "cannot contain \"..\""], else: []
    end)
    |> unique_constraint(:username)
    |> check_constraint(:username, name: :users_username_lowercase)
    |> update_change(:display_name, &trim_display_name/1)
    |> validate_length(:display_name, max: 32)
  end

  # A cast of a blank value onto an existing one records a nil change.
  defp normalize_username(nil), do: nil
  defp normalize_username(name), do: ReplicantServer.Accounts.normalize_username(name)

  defp trim_display_name(nil), do: nil

  defp trim_display_name(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
