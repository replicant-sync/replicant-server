defmodule ReplicantServer.Auth do
  @moduledoc """
  Authentication module for HMAC-based API authentication.

  Uses HMAC-SHA256 signatures with a 5-minute timestamp window.
  """

  import Ecto.Query
  alias ReplicantServer.Repo
  alias ReplicantServer.Accounts
  alias ReplicantServer.Auth.{ApiCredential, EnrollmentToken}

  @hmac_window_seconds 300
  @api_key_prefix "rpa_"
  @secret_prefix "rps_"
  @enrollment_ttl_seconds 900
  @enrollment_max_attempts 5

  @doc """
  Verifies an HMAC signature for API authentication.

  Returns `{:ok, credential}` if valid, `{:error, reason}` otherwise.
  """
  def verify_hmac(api_key, signature, timestamp, email, body \\ "") do
    with :ok <- verify_timestamp(timestamp),
         {:ok, credential} <- get_active_credential(api_key),
         :ok <- verify_signature(credential.secret, signature, timestamp, email, api_key, body) do
      touch_last_used(credential)
      {:ok, credential}
    end
  end

  @doc """
  Creates an HMAC-SHA256 signature for the given parameters.
  """
  def create_signature(secret, timestamp, email, api_key, body \\ "") do
    message = "#{timestamp}.#{email}.#{api_key}.#{body}"

    :crypto.mac(:hmac, :sha256, secret, message)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Generates a new API credential pair.
  """
  def generate_credentials do
    %{
      api_key: @api_key_prefix <> random_hex(32),
      secret: @secret_prefix <> random_hex(32)
    }
  end

  @doc """
  Creates and persists a new API credential.
  """
  def create_credential(name) do
    creds = generate_credentials()

    %ApiCredential{}
    |> ApiCredential.changeset(Map.put(creds, :name, name))
    |> Repo.insert()
  end

  @doc """
  Mints a one-time 6-digit enrollment code for `email`, creating the user if
  needed. Stores only the code's hash; returns the plaintext code for delivery.
  Always succeeds for a well-formed email (no account enumeration).
  """
  def request_enrollment(email) do
    with {:ok, user} <- Accounts.get_or_create_user(normalize_email(email)) do
      insert_enrollment_code(user, 3)
    end
  end

  @doc """
  Exchanges a valid enrollment code for `email`'s user for a freshly minted
  per-user API credential. Marks the code used atomically.
  Returns `{:error, :invalid_token}` on any failure (no distinguishing detail).
  """
  def claim_enrollment(email, code) do
    case find_enrollment(email, code) do
      {:ok, enrollment, user} -> claim_token(enrollment, user)
      {:error, _} -> {:error, :invalid_token}
    end
  end

  @doc """
  Consumes a valid enrollment code for `email`'s user without minting a
  credential (for host apps that sign the user in themselves).
  Returns `{:ok, user}`, `{:error, :expired}` for an unused code past its
  expiry, or `{:error, :invalid_token}`.
  """
  def consume_enrollment(email, code) do
    with {:ok, enrollment, user} <- find_enrollment(email, code) do
      if mark_used(enrollment) == 1, do: {:ok, user}, else: {:error, :invalid_token}
    end
  end

  @doc """
  Normalizes an email for storage and lookup: trim surrounding whitespace,
  then Unicode-downcase. Deliberately does NOT do provider-specific alias
  canonicalization (e.g. Gmail dots).
  """
  def normalize_email(email) when is_binary(email) do
    email |> String.trim() |> String.downcase()
  end

  # Private functions

  defp insert_enrollment_code(user, tries_left) do
    code = generate_enrollment_code()

    attrs = %{
      user_id: user.id,
      token_hash: hash_code(user.id, code),
      expires_at: DateTime.add(DateTime.utc_now(), @enrollment_ttl_seconds, :second)
    }

    case %EnrollmentToken{} |> EnrollmentToken.changeset(attrs) |> Repo.insert() do
      {:ok, _} ->
        {:ok, code}

      # The same user already holds this code: draw another.
      {:error, %{errors: [token_hash: _]}} when tries_left > 1 ->
        insert_enrollment_code(user, tries_left - 1)

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # Every attempt counts against all of the user's live codes, atomically, so
  # concurrent guesses can't overrun the cap; a code matches only within it.
  defp find_enrollment(email, code) when is_binary(email) and is_binary(code) do
    now = DateTime.utc_now()

    with %{} = user <- Accounts.get_user_by_email(normalize_email(email)) do
      {_, live} =
        Repo.update_all(
          from(t in EnrollmentToken,
            where: t.user_id == ^user.id and is_nil(t.used_at) and t.expires_at > ^now,
            select: t
          ),
          inc: [attempts: 1],
          set: [updated_at: now]
        )

      hash = hash_code(user.id, normalize_code(code))

      case Enum.find(live, &(&1.token_hash == hash and &1.attempts <= @enrollment_max_attempts)) do
        nil ->
          if expired_code?(user, hash, now),
            do: {:error, :expired},
            else: {:error, :invalid_token}

        enrollment ->
          {:ok, enrollment, user}
      end
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp find_enrollment(_email, _code), do: {:error, :invalid_token}

  defp expired_code?(user, hash, now) do
    Repo.exists?(
      from(t in EnrollmentToken,
        where:
          t.user_id == ^user.id and t.token_hash == ^hash and is_nil(t.used_at) and
            t.expires_at <= ^now
      )
    )
  end

  defp generate_enrollment_code do
    <<n::unsigned-32>> = :crypto.strong_rand_bytes(4)
    n |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
  end

  defp normalize_code(code), do: String.replace(code, ~r/[\s-]/u, "")

  # Keyed so a database copy alone can't recover live codes from their hashes.
  defp hash_code(user_id, code) do
    :crypto.mac(:hmac, :sha256, enrollment_code_secret(), user_id <> ":" <> code)
    |> Base.encode16(case: :lower)
  end

  defp enrollment_code_secret do
    Application.get_env(:replicant_server, :enrollment_code_secret) ||
      raise "config :replicant_server, :enrollment_code_secret is not set"
  end

  defp mark_used(enrollment) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(t in EnrollmentToken, where: t.id == ^enrollment.id and is_nil(t.used_at)),
        set: [used_at: now, updated_at: now]
      )

    count
  end

  defp claim_token(enrollment, user) do
    # Mark-used and mint must commit together: if the credential insert fails,
    # the token must NOT stay consumed, or the user is locked out of a code
    # they never successfully redeemed.
    Repo.transaction(fn ->
      count = mark_used(enrollment)

      with 1 <- count,
           {:ok, creds} <- mint_credential(user) do
        creds
      else
        0 -> Repo.rollback(:invalid_token)
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp mint_credential(user) do
    creds = generate_credentials()
    attrs = Map.merge(creds, %{name: "device:#{user.email}", user_id: user.id})

    case %ApiCredential{} |> ApiCredential.changeset(attrs) |> Repo.insert() do
      {:ok, _credential} -> {:ok, Map.put(creds, :user_id, user.id)}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp verify_timestamp(timestamp) when is_integer(timestamp) do
    now = System.system_time(:second)
    diff = abs(now - timestamp)

    if diff <= @hmac_window_seconds do
      :ok
    else
      {:error, :timestamp_expired}
    end
  end

  defp verify_timestamp(_), do: {:error, :invalid_timestamp}

  defp get_active_credential(api_key) do
    case Repo.one(from c in ApiCredential, where: c.api_key == ^api_key and c.is_active == true) do
      nil -> {:error, :invalid_api_key}
      credential -> {:ok, credential}
    end
  end

  defp verify_signature(secret, signature, timestamp, email, api_key, body) do
    expected = create_signature(secret, timestamp, email, api_key, body)

    if secure_compare(signature, expected) do
      :ok
    else
      {:error, :invalid_signature}
    end
  end

  defp secure_compare(a, b) when byte_size(a) == byte_size(b) do
    :crypto.hash_equals(a, b)
  end

  defp secure_compare(_, _), do: false

  defp touch_last_used(credential) do
    credential
    |> ApiCredential.touch_last_used_changeset()
    |> Repo.update()
  end

  defp random_hex(bytes) do
    :crypto.strong_rand_bytes(bytes)
    |> Base.encode16(case: :lower)
  end
end
