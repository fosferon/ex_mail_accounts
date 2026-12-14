defmodule ExMailAccounts.CredentialTest do
  use ExMailAccounts.DataCase, async: false

  alias ExMailAccounts.Account

  @owner {"site", 7}
  @attrs %{name: "main", email_address: "ida@example.com", display_name: "Ida"}
  @bad_keys [key_provider: {ExMailAccounts.TestKeys, current: "k1", key: "", unavailable: true}]

  defp create!(attrs \\ %{}) do
    {:ok, acc} = ExMailAccounts.create_account(@owner, Map.merge(@attrs, attrs))
    acc
  end

  defp revealed(account, opts \\ []) do
    with {:ok, pw} <- ExMailAccounts.fetch_password(account, opts), do: {:ok, pw}
  end

  test "set stores the password in secret_keeper owned by the account" do
    acc = create!()

    assert {:ok, %Account{credential_ref: ref} = up} =
             ExMailAccounts.set_password(acc.id, "s3cret")

    assert is_binary(ref)

    assert {:ok, meta} = SecretKeeper.describe(ref, repo: TestRepo)
    assert meta.owner_type == "mail_account"
    assert meta.owner_id == acc.id
    assert meta.name == "smtp_password"
    assert meta.secret_type == "smtp.password"

    assert {:ok, "s3cret"} = revealed(up)
    assert {:ok, reloaded} = ExMailAccounts.get_account(acc.id)
    assert reloaded.credential_ref == ref
  end

  test "set again updates the same secret" do
    acc = create!()
    {:ok, a1} = ExMailAccounts.set_password(acc.id, "one")
    assert {:ok, a2} = ExMailAccounts.set_password(acc.id, "two")
    assert a2.credential_ref == a1.credential_ref
    assert {:ok, "two"} = revealed(a2)
  end

  test "a lost credential_ref is recovered through lookup" do
    acc = create!()
    {:ok, a1} = ExMailAccounts.set_password(acc.id, "one")
    a1 |> Account.credential_changeset(nil) |> TestRepo.update!()

    assert {:ok, a2} = ExMailAccounts.set_password(acc.id, "two")
    assert a2.credential_ref == a1.credential_ref
    assert {:ok, "two"} = revealed(a2)
  end

  test "a ref pointing at someone else's secret is replaced, never overwritten" do
    acc = create!()

    {:ok, foreign} =
      SecretKeeper.put({"site", "1"}, "smtp_password", "smtp.password", "theirs", repo: TestRepo)

    acc = acc |> Account.credential_changeset(foreign) |> TestRepo.update!()

    assert {:error, :no_credential} = ExMailAccounts.fetch_password(acc)
    assert {:ok, up} = ExMailAccounts.set_password(acc.id, "mine")
    assert up.credential_ref != foreign
    assert {:ok, "mine"} = revealed(up)
    assert {:ok, v} = SecretKeeper.fetch(foreign, repo: TestRepo)
    assert SecretKeeper.Value.reveal(v) == "theirs"
  end

  test "clear removes the secret and the ref" do
    acc = create!()
    {:ok, a1} = ExMailAccounts.set_password(acc.id, "one")
    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.clear_password(acc.id)
    assert {:error, :not_found} = SecretKeeper.describe(a1.credential_ref, repo: TestRepo)
    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.clear_password(acc.id)
    assert {:error, :not_found} = ExMailAccounts.clear_password(Ecto.UUID.generate())
  end

  test "clear never deletes a secret owned by someone else" do
    acc = create!()

    {:ok, foreign} =
      SecretKeeper.put({"site", "1"}, "smtp_password", "smtp.password", "theirs", repo: TestRepo)

    acc |> Account.credential_changeset(foreign) |> TestRepo.update!()

    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.clear_password(acc.id)
    assert {:ok, _} = SecretKeeper.describe(foreign, repo: TestRepo)
  end

  test "delete_account removes the secret" do
    acc = create!()
    {:ok, a1} = ExMailAccounts.set_password(acc.id, "one")
    assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
    assert {:error, :not_found} = SecretKeeper.describe(a1.credential_ref, repo: TestRepo)
  end

  test "invalid passwords are :invalid and change nothing" do
    acc = create!()

    for bad <- ["", <<"a", 0, "b">>, <<255, 254>>, String.duplicate("x", 1025), nil, 5, :pw, %{}] do
      assert {:error, :invalid} = ExMailAccounts.set_password(acc.id, bad)
    end

    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.get_account(acc.id)
    assert {:ok, _} = ExMailAccounts.set_password(acc.id, String.duplicate("x", 1024))
  end

  test "unknown account and bad opts" do
    assert {:error, :not_found} = ExMailAccounts.set_password(Ecto.UUID.generate(), "x")
    assert {:error, :not_found} = ExMailAccounts.set_password("nope", "x")
    assert {:error, :invalid} = ExMailAccounts.set_password(create!().id, "x", :nope)
    assert {:error, :invalid} = ExMailAccounts.clear_password("x", :nope)
  end

  test "inspect of the account never shows the password" do
    acc = create!()
    {:ok, up} = ExMailAccounts.set_password(acc.id, "hunter2-unique")
    refute inspect(up) =~ "hunter2-unique"
    refute inspect(up.settings) =~ "hunter2-unique"
    {:ok, meta} = SecretKeeper.describe(up.credential_ref, repo: TestRepo)
    refute inspect(meta) =~ "hunter2-unique"
  end

  test "fetch_password without a credential" do
    assert {:error, :no_credential} = ExMailAccounts.fetch_password(create!())
  end

  test "unavailable key: fetch_password and set_password report :key_unavailable" do
    acc = create!()
    {:ok, up} = ExMailAccounts.set_password(acc.id, "one")

    assert {:error, :key_unavailable} = ExMailAccounts.fetch_password(up, @bad_keys)
    assert {:error, :key_unavailable} = ExMailAccounts.set_password(acc.id, "two", @bad_keys)
    assert {:ok, "one"} = revealed(up)
  end

  test "a failed secret write leaves no half-set state" do
    acc = create!()
    other = create!(%{name: "other"})
    key_off = @bad_keys
    assert {:error, _} = ExMailAccounts.set_password(other.id, "x", key_off)
    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.get_account(other.id)
    assert {:ok, %Account{credential_ref: nil}} = ExMailAccounts.get_account(acc.id)
  end

  test "works inside a caller's transaction without aborting it" do
    acc = create!()

    result =
      TestRepo.transaction(fn ->
        {:error, :invalid} = ExMailAccounts.set_password(acc.id, "")
        {:ok, up} = ExMailAccounts.set_password(acc.id, "in-tx")
        up
      end)

    assert {:ok, up} = result
    assert {:ok, "in-tx"} = revealed(up)
  end

  describe "ExMailAccounts acts as :system towards secret_keeper" do
    @user_actor [actor: {:user, 1}]

    defp denied_rows do
      TestRepo.query!("select count(*)::int from secret_keeper_audit where action = 'denied'").rows
    end

    test "a caller's :actor changes nothing and writes no denied audit row" do
      acc =
        create!(%{
          send_mode: "real",
          settings: %{"host" => "smtp.example.com", "port" => 587, "username" => "u"}
        })

      assert {:ok, set} = ExMailAccounts.set_password(acc.id, "s3cret", @user_actor)
      assert is_binary(set.credential_ref)
      assert {:ok, "s3cret"} = revealed(set, @user_actor)

      assert ExMailAccounts.capability(set, @user_actor) == ExMailAccounts.capability(set)
      assert {:real_capable, nil} = ExMailAccounts.capability(set.id, @user_actor)

      assert {:ok, _} = ExMailAccounts.delete_account(acc.id, @user_actor)
      assert {:error, :not_found} = SecretKeeper.describe(set.credential_ref, repo: TestRepo)
      assert denied_rows() == [[0]]
    end
  end
end
