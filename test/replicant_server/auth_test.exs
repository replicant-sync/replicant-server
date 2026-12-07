defmodule ReplicantServer.AuthTest do
  use ReplicantServer.DataCase

  alias ReplicantServer.Auth
  alias ReplicantServer.Auth.{ApiCredential, EnrollmentToken}
  alias ReplicantServer.Repo

  describe "request_enrollment/1" do
    test "mints a 6-digit code and stores only its user-bound hash" do
      {:ok, code} = Auth.request_enrollment("Alice@Example.com")

      assert code =~ ~r/^\d{6}$/

      stored = Repo.one(EnrollmentToken)
      refute stored.token_hash == code

      assert stored.token_hash ==
               hmac(stored.user_id <> ":" <> code)

      assert is_nil(stored.used_at)
      assert DateTime.compare(stored.expires_at, DateTime.utc_now()) == :gt

      user = ReplicantServer.Accounts.get_user(stored.user_id)
      assert user.email == "alice@example.com"
    end

    test "reuses the existing user for a known email" do
      {:ok, user} = ReplicantServer.Accounts.get_or_create_user("bob@example.com")
      {:ok, _token} = Auth.request_enrollment("bob@example.com")

      assert Repo.one(EnrollmentToken).user_id == user.id
    end
  end

  describe "claim_enrollment/2" do
    setup do
      {:ok, token} = Auth.request_enrollment("carol@example.com")
      %{token: token}
    end

    test "exchanges a valid token for a per-user credential", %{token: token} do
      {:ok, creds} = Auth.claim_enrollment("carol@example.com", token)

      assert creds.api_key =~ ~r/^rpa_[a-f0-9]{64}$/
      assert creds.secret =~ ~r/^rps_[a-f0-9]{64}$/

      credential = Repo.get_by(ApiCredential, api_key: creds.api_key)
      user = ReplicantServer.Accounts.get_user_by_email("carol@example.com")
      assert credential.user_id == user.id

      assert Repo.one(EnrollmentToken).used_at != nil
    end

    test "rejects a token that was already claimed", %{token: token} do
      {:ok, _} = Auth.claim_enrollment("carol@example.com", token)
      assert {:error, :invalid_token} = Auth.claim_enrollment("carol@example.com", token)
    end

    test "rejects a wrong/unknown token" do
      assert {:error, :invalid_token} =
               Auth.claim_enrollment("carol@example.com", "NOTAREALTOKEN")
    end

    test "rejects an unknown email" do
      assert {:error, :invalid_token} = Auth.claim_enrollment("nobody@example.com", "123456")
    end

    test "accepts a code typed with spaces or a dash", %{token: token} do
      spaced = String.slice(token, 0, 3) <> " - " <> String.slice(token, 3, 3)
      assert {:ok, _} = Auth.claim_enrollment(" Carol@Example.com ", " " <> spaced <> " ")
    end

    test "accepts the right code within the attempt cap", %{token: token} do
      for _ <- 1..4, do: Auth.claim_enrollment("carol@example.com", wrong(token))
      assert {:ok, _} = Auth.claim_enrollment("carol@example.com", token)
    end

    test "burns the user's live codes after 5 attempts", %{token: token} do
      {:ok, second} = Auth.request_enrollment("carol@example.com")
      for _ <- 1..5, do: Auth.claim_enrollment("carol@example.com", wrong(token, second))

      assert {:error, :invalid_token} = Auth.claim_enrollment("carol@example.com", token)
      assert {:error, :invalid_token} = Auth.claim_enrollment("carol@example.com", second)
    end

    test "a new code after the cap works", %{token: token} do
      for _ <- 1..5, do: Auth.claim_enrollment("carol@example.com", wrong(token))
      {:ok, fresh} = Auth.request_enrollment("carol@example.com")
      assert {:ok, _} = Auth.claim_enrollment("carol@example.com", fresh)
    end

    test "another user's guesses don't count against this user", %{token: token} do
      {:ok, _} = Auth.request_enrollment("dave@example.com")
      for _ <- 1..5, do: Auth.claim_enrollment("dave@example.com", token)
      assert {:ok, _} = Auth.claim_enrollment("carol@example.com", token)
    end

    test "two users can hold the same code" do
      {:ok, user_a} = ReplicantServer.Accounts.get_or_create_user("a@example.com")
      {:ok, user_b} = ReplicantServer.Accounts.get_or_create_user("b@example.com")

      for user <- [user_a, user_b] do
        Repo.insert!(%EnrollmentToken{
          user_id: user.id,
          token_hash: hmac(user.id <> ":111111"),
          expires_at: DateTime.add(DateTime.utc_now(), 900, :second)
        })
      end

      assert {:ok, %{user_id: id_a}} = Auth.claim_enrollment("a@example.com", "111111")
      assert {:ok, %{user_id: id_b}} = Auth.claim_enrollment("b@example.com", "111111")
      assert {id_a, id_b} == {user_a.id, user_b.id}
    end

    test "rejects when the email does not match the token's user", %{token: token} do
      assert {:error, :invalid_token} = Auth.claim_enrollment("mallory@example.com", token)
    end

    test "rejects an expired token", %{token: token} do
      Repo.update_all(EnrollmentToken,
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      assert {:error, :invalid_token} = Auth.claim_enrollment("carol@example.com", token)
    end

    test "claim_enrollment returns the canonical user id with the credentials" do
      {:ok, token} = Auth.request_enrollment("claimid@example.com")
      {:ok, user} = ReplicantServer.Accounts.get_or_create_user("claimid@example.com")
      assert {:ok, creds} = Auth.claim_enrollment("claimid@example.com", token)
      assert creds.user_id == user.id
    end
  end

  describe "consume_enrollment/2" do
    setup do
      {:ok, token} = Auth.request_enrollment("erin@example.com")
      %{token: token}
    end

    test "returns the user and mints no credential", %{token: token} do
      assert {:ok, user} = Auth.consume_enrollment("erin@example.com", token)
      assert user.email == "erin@example.com"
      assert Repo.aggregate(ApiCredential, :count) == 0
      assert Repo.one(EnrollmentToken).used_at != nil
    end

    test "is single-use", %{token: token} do
      {:ok, _} = Auth.consume_enrollment("erin@example.com", token)
      assert {:error, :invalid_token} = Auth.consume_enrollment("erin@example.com", token)
    end

    test "rejects an expired code", %{token: token} do
      Repo.update_all(EnrollmentToken,
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      assert {:error, :expired} = Auth.consume_enrollment("erin@example.com", token)
    end

    test "an expired code for another email is invalid, not expired", %{token: token} do
      {:ok, _} = Auth.request_enrollment("frank@example.com")

      Repo.update_all(EnrollmentToken,
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      assert {:error, :invalid_token} = Auth.consume_enrollment("frank@example.com", token)
    end

    test "shares the attempt cap with claim_enrollment", %{token: token} do
      for _ <- 1..5, do: Auth.claim_enrollment("erin@example.com", wrong(token))
      assert {:error, :invalid_token} = Auth.consume_enrollment("erin@example.com", token)
    end
  end

  defp hmac(data) do
    secret = Application.fetch_env!(:replicant_server, :enrollment_code_secret)
    :crypto.mac(:hmac, :sha256, secret, data) |> Base.encode16(case: :lower)
  end

  # A 6-digit code different from every code given.
  defp wrong(code, other \\ nil) do
    Stream.iterate(0, &(&1 + 1))
    |> Stream.map(&(&1 |> Integer.to_string() |> String.pad_leading(6, "0")))
    |> Enum.find(&(&1 not in [code, other]))
  end

  describe "HMAC signature" do
    test "create_signature generates consistent signatures" do
      secret = "rps_test_secret"
      timestamp = 1_704_067_200
      email = "test@example.com"
      api_key = "rpa_test_key"

      sig1 = Auth.create_signature(secret, timestamp, email, api_key)
      sig2 = Auth.create_signature(secret, timestamp, email, api_key)

      assert sig1 == sig2
      assert String.length(sig1) == 64
    end

    test "different inputs produce different signatures" do
      secret = "rps_test_secret"
      timestamp = 1_704_067_200
      email = "test@example.com"
      api_key = "rpa_test_key"

      sig1 = Auth.create_signature(secret, timestamp, email, api_key)
      sig2 = Auth.create_signature(secret, timestamp, "other@example.com", api_key)

      assert sig1 != sig2
    end
  end

  describe "generate_credentials" do
    test "generates valid credential format" do
      creds = Auth.generate_credentials()

      assert String.starts_with?(creds.api_key, "rpa_")
      assert String.starts_with?(creds.secret, "rps_")
      assert String.length(creds.api_key) == 68
      assert String.length(creds.secret) == 68
    end
  end

  describe "verify_hmac" do
    setup do
      {:ok, credential} = Auth.create_credential("Test App")
      %{credential: credential}
    end

    test "accepts valid signature", %{credential: cred} do
      timestamp = System.system_time(:second)
      email = "test@example.com"
      signature = Auth.create_signature(cred.secret, timestamp, email, cred.api_key)

      assert {:ok, _} = Auth.verify_hmac(cred.api_key, signature, timestamp, email)
    end

    test "rejects invalid signature", %{credential: cred} do
      timestamp = System.system_time(:second)
      email = "test@example.com"

      assert {:error, :invalid_signature} =
               Auth.verify_hmac(cred.api_key, "invalid_signature", timestamp, email)
    end

    test "rejects expired timestamp", %{credential: cred} do
      timestamp = System.system_time(:second) - 600
      email = "test@example.com"
      signature = Auth.create_signature(cred.secret, timestamp, email, cred.api_key)

      assert {:error, :timestamp_expired} =
               Auth.verify_hmac(cred.api_key, signature, timestamp, email)
    end

    test "rejects unknown api_key" do
      timestamp = System.system_time(:second)
      email = "test@example.com"

      assert {:error, :invalid_api_key} =
               Auth.verify_hmac("rpa_unknown", "signature", timestamp, email)
    end
  end

  describe "normalize_email" do
    test "trims surrounding whitespace and downcases" do
      assert Auth.normalize_email("  Foo@Bar.COM ") == "foo@bar.com"
    end

    test "is idempotent" do
      once = Auth.normalize_email("  Foo@Bar.COM ")
      assert Auth.normalize_email(once) == once
    end
  end
end
