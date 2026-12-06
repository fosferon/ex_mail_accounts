defmodule ExMailAccountsTest do
  use ExMailAccounts.DataCase, async: false

  alias ExMailAccounts.Account

  @owner {"site", 7}
  @attrs %{name: "main", email_address: "ida@example.com", display_name: "Ida"}

  defp create!(attrs \\ %{}, owner \\ @owner) do
    {:ok, acc} = ExMailAccounts.create_account(owner, Map.merge(@attrs, attrs))
    acc
  end

  describe "CRUD" do
    test "create, get, list, update, delete" do
      acc = create!()

      assert %Account{owner_type: "site", owner_id: "7", provider: "smtp", send_mode: "sandbox"} =
               acc

      assert acc.is_active and not acc.is_default and acc.settings == %{}

      assert {:ok, %Account{id: id}} = ExMailAccounts.get_account(acc.id)
      assert id == acc.id
      assert {:error, :not_found} = ExMailAccounts.get_account(Ecto.UUID.generate())
      assert {:error, :not_found} = ExMailAccounts.get_account("nope")

      other = create!(%{name: "second"})
      create!(%{name: "x"}, {"site", 8})
      assert {:ok, list} = ExMailAccounts.list_accounts(@owner)
      assert Enum.sort(Enum.map(list, & &1.id)) == Enum.sort([acc.id, other.id])

      assert {:ok, up} =
               ExMailAccounts.update_account(acc.id, %{
                 display_name: "New",
                 settings: %{host: "smtp.example.com", port: 587, tls: "always", ssl: false}
               })

      assert up.display_name == "New"

      assert up.settings == %{
               "host" => "smtp.example.com",
               "port" => 587,
               "tls" => "always",
               "ssl" => false
             }

      assert {:error, :not_found} = ExMailAccounts.update_account(Ecto.UUID.generate(), %{})

      assert {:ok, %Account{}} = ExMailAccounts.delete_account(acc.id)
      assert {:error, :not_found} = ExMailAccounts.get_account(acc.id)
      assert {:error, :not_found} = ExMailAccounts.delete_account(acc.id)
    end

    test "owner_id stored via to_string; bad owner is :invalid" do
      assert %Account{owner_id: "42"} = create!(%{}, {"site", 42})
      assert {:error, :invalid} = ExMailAccounts.create_account({"Bad Type", 1}, @attrs)
      assert {:error, :invalid} = ExMailAccounts.create_account({"site", ""}, @attrs)
      assert {:error, :invalid} = ExMailAccounts.create_account({"site", {1, 2}}, @attrs)
      assert {:error, :invalid} = ExMailAccounts.create_account(:nope, @attrs)
      assert {:error, :invalid} = ExMailAccounts.list_accounts(:nope)
    end

    test "duplicate name for an owner is :conflict, even inside a transaction" do
      create!()
      assert {:error, :conflict} = ExMailAccounts.create_account(@owner, @attrs)

      result =
        TestRepo.transaction(fn ->
          assert {:error, :conflict} = ExMailAccounts.create_account(@owner, @attrs)
          assert {:ok, _} = ExMailAccounts.create_account(@owner, %{@attrs | name: "ok"})
        end)

      assert {:ok, _} = result
    end

    test "second default is :conflict and the first stays default" do
      first = create!(%{is_default: true})

      assert {:error, :conflict} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.merge(@attrs, %{name: "b", is_default: true})
               )

      other = create!(%{name: "c"})
      assert {:error, :conflict} = ExMailAccounts.update_account(other.id, %{is_default: true})
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.get_account(first.id)
      assert {:ok, %Account{is_default: false}} = ExMailAccounts.get_account(other.id)
      assert %Account{is_default: true} = create!(%{is_default: true}, {"site", 99})
    end
  end

  describe "validation" do
    test "settings secret key, unknown keys, bad port/tls/ssl" do
      for s <- [
            %{("pass" <> "word") => "x"},
            %{String.to_atom("pass" <> "word") => "x"},
            %{"bogus" => 1},
            %{"port" => 0},
            %{"port" => 70000},
            %{"port" => "25"},
            %{"tls" => "sometimes"},
            %{"ssl" => "yes"}
          ] do
        assert {:error, :invalid} =
                 ExMailAccounts.create_account(@owner, Map.put(@attrs, :settings, s)),
               inspect(s)
      end
    end

    test "CR/LF, bad email, NUL, invalid UTF-8 never raise" do
      for {k, v} <- [
            {:display_name, "Ida\r\nBcc: x@y.z"},
            {:name, "a\nb"},
            {:email_address, "a@b.co\r\n"},
            {:email_address, "not-an-email"},
            {:email_address, "<a@b.co>"},
            {:email_address, nil},
            {:display_name, <<"a", 0, "b">>},
            {:display_name, <<255, 254>>},
            {:name, <<0>>},
            {:send_mode, "wild"},
            {:provider, "carrier-pigeon"}
          ] do
        assert {:error, :invalid} = ExMailAccounts.create_account(@owner, Map.put(@attrs, k, v)),
               inspect({k, v})
      end

      assert {:error, :invalid} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.put(@attrs, :settings, %{"host" => <<255>>})
               )

      assert {:error, :invalid} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.put(@attrs, :settings, %{"username" => <<"a", 0>>})
               )

      assert {:error, :invalid} = ExMailAccounts.create_account({"site", <<"a", 0>>}, @attrs)
    end

    test "provider graph and real mode are allowed values" do
      assert %Account{provider: "graph", send_mode: "real"} =
               create!(%{provider: "graph", send_mode: "real"})
    end
  end

  describe "options" do
    test "missing repo or non-list opts is :invalid" do
      Application.delete_env(:ex_mail_accounts, :repo)

      try do
        assert {:error, :invalid} = ExMailAccounts.create_account(@owner, @attrs)
        assert {:error, :invalid} = ExMailAccounts.get_account(Ecto.UUID.generate())
        assert {:ok, _} = ExMailAccounts.create_account(@owner, @attrs, repo: TestRepo)
      after
        Application.put_env(:ex_mail_accounts, :repo, TestRepo)
      end

      assert {:error, :invalid} = ExMailAccounts.create_account(@owner, @attrs, :bad)
      assert {:error, :invalid} = ExMailAccounts.get_account("x", :bad)
      assert {:error, :invalid} = ExMailAccounts.list_accounts(@owner, :bad)
      assert {:error, :invalid} = ExMailAccounts.update_account("x", %{}, :bad)
      assert {:error, :invalid} = ExMailAccounts.delete_account("x", :bad)
    end

    test "bad prefix is :invalid" do
      assert {:error, :invalid} = ExMailAccounts.list_accounts(@owner, prefix: "bad; drop")
    end
  end

  describe "delete_account and credentials" do
    test "removes the ex_secrets credential when credential_ref is set" do
      acc = create!()

      {:ok, sid} =
        ExSecrets.put({"mail_account", acc.id}, "smtp_password", "smtp.password", "s3",
          repo: TestRepo
        )

      {:ok, acc} = ExMailAccounts.update_account(acc.id, %{credential_ref: sid})
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
      assert {:error, :not_found} = ExSecrets.describe(sid, repo: TestRepo)
    end

    test "a dangling credential_ref is ignored" do
      acc = create!(%{credential_ref: Ecto.UUID.generate()})
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
    end
  end
end
