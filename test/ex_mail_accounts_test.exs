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

  describe "set_default/2" do
    test "moves the owner's default to this account and leaves other owners alone" do
      first = create!(%{is_default: true})
      second = create!(%{name: "second"})
      elsewhere = create!(%{is_default: true}, {"site", 99})

      assert {:ok, %Account{id: id, is_default: true}} = ExMailAccounts.set_default(second.id)
      assert id == second.id
      assert {:ok, %Account{is_default: false}} = ExMailAccounts.get_account(first.id)
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.get_account(elsewhere.id)

      # again, and with no current default
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.set_default(second.id)
      third = create!(%{name: "third"}, {"site", 100})
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.set_default(third.id)
    end

    test "an inactive account cannot become the default; the current default stays" do
      first = create!(%{is_default: true})
      off = create!(%{name: "off", is_active: false})

      assert {:error, :inactive} = ExMailAccounts.set_default(off.id)
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.get_account(first.id)
      assert {:ok, %Account{is_default: false}} = ExMailAccounts.get_account(off.id)
    end

    test "errors never raise and never abort a caller's transaction" do
      first = create!(%{is_default: true})
      second = create!(%{name: "second"})

      assert {:ok, :done} =
               TestRepo.transaction(fn ->
                 assert {:error, :not_found} = ExMailAccounts.set_default(Ecto.UUID.generate())
                 assert {:error, :not_found} = ExMailAccounts.set_default("junk")
                 assert {:error, :invalid} = ExMailAccounts.set_default(second.id, :bad)
                 assert {:error, :invalid} = ExMailAccounts.set_default(second.id, repo: Nope)
                 assert {:ok, _} = ExMailAccounts.set_default(second.id)
                 assert %{rows: [[1]]} = TestRepo.query!("select 1")
                 :done
               end)

      assert {:ok, %Account{is_default: false}} = ExMailAccounts.get_account(first.id)
      assert {:ok, %Account{is_default: true}} = ExMailAccounts.get_account(second.id)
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

    test "email rule: dot-atom local part, hyphen-safe domain labels, at least one dot" do
      bad = [
        "a..b@x.com",
        ".a@x.com",
        "a.@x.com",
        "a@-x.com",
        "a@x-.com",
        "a@x.-y.com",
        "a@x..com",
        "a@.x.com",
        "a@x.com.",
        "a@localhost",
        "a@x_y.com",
        String.duplicate("a", 245) <> "@example.com"
      ]

      for addr <- bad do
        refute Account.valid_email?(addr), addr

        assert {:error, :invalid} =
                 ExMailAccounts.create_account(@owner, %{@attrs | email_address: addr}),
               addr
      end

      good = ["a.b@x.com", "a+tag@sub.x-y.example", "o'neil@x.co", "A_1@X1.COM"]

      for {addr, i} <- Enum.with_index(good) do
        assert Account.valid_email?(addr), addr

        assert {:ok, _} =
                 ExMailAccounts.create_account(@owner, %{
                   @attrs
                   | email_address: addr,
                     name: "g#{i}"
                 })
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
        assert {:error, :invalid} = ExMailAccounts.list_deliveries(@owner)
        assert {:error, :invalid} = ExMailAccounts.set_default(Ecto.UUID.generate())
        assert {:ok, _} = ExMailAccounts.create_account(@owner, @attrs, repo: TestRepo)
        assert {:ok, []} = ExMailAccounts.list_deliveries(@owner, repo: TestRepo)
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

  describe "carry-overs" do
    test "blank display_name is stored as nil" do
      for d <- ["", "   ", " \t "] do
        n = "n#{:erlang.unique_integer([:positive])}"
        assert %Account{display_name: nil} = create!(%{name: n, display_name: d})
      end

      acc = create!(%{name: "keep"})

      assert {:ok, %Account{display_name: nil}} =
               ExMailAccounts.update_account(acc.id, %{display_name: " "})
    end

    test "improper or non-collection attrs are :invalid, never raise" do
      acc = create!()
      improper = [{:name, "x"} | :tail]

      for bad <- [improper, "text", 5, nil, [1, 2], :atom] do
        assert {:error, :invalid} = ExMailAccounts.create_account(@owner, bad)
        assert {:error, :invalid} = ExMailAccounts.update_account(acc.id, bad)
      end
    end
  end

  describe "delete_account and credentials" do
    defp set_ref!(acc, ref) do
      acc |> Account.credential_changeset(ref) |> TestRepo.update!()
    end

    defp put_cred!(owner) do
      {:ok, sid} = SecretKeeper.put(owner, "smtp_password", "smtp.password", "s3", repo: TestRepo)
      sid
    end

    test "removes the secret_keeper credential owned by the account" do
      acc = create!()
      sid = put_cred!({"mail_account", acc.id})
      set_ref!(acc, sid)
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
      assert {:error, :not_found} = SecretKeeper.describe(sid, repo: TestRepo)
    end

    test "a lost credential_ref is recovered through lookup and the secret deleted" do
      acc = create!()
      sid = put_cred!({"mail_account", acc.id})
      assert acc.credential_ref == nil
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
      assert {:error, :not_found} = SecretKeeper.describe(sid, repo: TestRepo)
    end

    test "a ref to someone else's secret still finds and deletes the account's own" do
      acc = create!()
      foreign = put_cred!({"site", "1"})
      own = put_cred!({"mail_account", acc.id})
      set_ref!(acc, foreign)
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
      assert {:ok, _} = SecretKeeper.describe(foreign, repo: TestRepo)
      assert {:error, :not_found} = SecretKeeper.describe(own, repo: TestRepo)
    end

    test "never deletes a secret owned by someone else" do
      acc = create!()
      sid = put_cred!({"site", "1"})
      set_ref!(acc, sid)
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
      assert {:ok, _} = SecretKeeper.describe(sid, repo: TestRepo)
    end

    test "credential_ref is not castable publicly" do
      ref = Ecto.UUID.generate()
      acc = create!(%{credential_ref: ref})
      assert acc.credential_ref == nil
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{credential_ref: ref})
      assert up.credential_ref == nil
    end

    test "a dangling credential_ref is ignored" do
      acc = set_ref!(create!(), Ecto.UUID.generate())
      assert {:ok, _} = ExMailAccounts.delete_account(acc.id)
    end

    test "delete inside a caller's transaction does not abort it" do
      result =
        TestRepo.transaction(fn ->
          assert {:error, :not_found} = ExMailAccounts.delete_account(Ecto.UUID.generate())
          assert {:error, :not_found} = ExMailAccounts.delete_account("junk")
          assert %{rows: [[1]]} = TestRepo.query!("select 1")
          :done
        end)

      assert {:ok, :done} = result
    end
  end

  describe "total input handling" do
    test "nil or blank for non-null fields is :invalid on create and update" do
      acc = create!()

      for k <- [:provider, :settings, :send_mode, :is_default, :is_active, :name],
          v <- [nil, ""] do
        assert {:error, :invalid} =
                 ExMailAccounts.create_account(@owner, Map.put(@attrs, k, v)),
               inspect({k, v})

        assert {:error, :invalid} = ExMailAccounts.update_account(acc.id, %{k => v}),
               inspect({:update, k, v})
      end
    end

    test "mixed atom and string keys are normalised; odd keys are :invalid" do
      assert {:ok, %Account{email_address: "m@x.co", name: "mix"}} =
               ExMailAccounts.create_account(@owner, %{
                 "email_address" => "m@x.co",
                 name: "mix"
               })

      assert {:error, :invalid} = ExMailAccounts.create_account(@owner, %{1 => 2})
      assert {:error, :invalid} = ExMailAccounts.create_account(@owner, %{{:a} => 2})
      assert {:error, :invalid} = ExMailAccounts.create_account(@owner, [{1, 2}])
      assert {:error, :invalid} = ExMailAccounts.update_account(Ecto.UUID.generate(), %{1 => 2})
    end

    test "email, display_name, name, host and username rules" do
      for e <- [
            "x,evil@y.co",
            "a\"b@y.co",
            "a\x01@y.co",
            "a@b",
            String.duplicate("a", 250) <> "@b.co"
          ] do
        assert {:error, :invalid} =
                 ExMailAccounts.create_account(@owner, Map.put(@attrs, :email_address, e)),
               inspect(e)
      end

      assert {:ok, _} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.merge(@attrs, %{name: "ok1", email_address: "a.b+c_d@sub.example.co"})
               )

      for d <- [
            "a\x01b",
            "a\x7fb",
            "a\u0085b",
            "a\u2028b",
            "a\u2029b",
            "a\tb",
            String.duplicate("é", 129)
          ] do
        assert {:error, :invalid} =
                 ExMailAccounts.create_account(@owner, Map.put(@attrs, :display_name, d)),
               inspect(d)
      end

      assert {:error, :invalid} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.put(@attrs, :name, String.duplicate("n", 129))
               )

      assert {:error, :invalid} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.put(@attrs, :settings, %{"host" => String.duplicate("h", 256)})
               )

      assert {:error, :invalid} =
               ExMailAccounts.create_account(
                 @owner,
                 Map.put(@attrs, :settings, %{"username" => String.duplicate("u", 255)})
               )
    end

    test "repo must be a loaded Ecto repo" do
      assert {:error, :invalid} = ExMailAccounts.get_account(Ecto.UUID.generate(), repo: String)

      assert {:error, :invalid} =
               ExMailAccounts.get_account(Ecto.UUID.generate(), repo: NoSuchMod)

      assert {:error, :invalid} = ExMailAccounts.get_account(Ecto.UUID.generate(), repo: "x")
    end

    test "owner id nil or odd atoms rejected" do
      assert {:error, :invalid} = ExMailAccounts.create_account({"site", nil}, @attrs)
      assert {:error, :invalid} = ExMailAccounts.create_account({"site", :foo}, @attrs)

      assert {:ok, %Account{owner_id: "true"}} =
               ExMailAccounts.create_account({"site", true}, @attrs)
    end

    test "check constraints exist at the database level" do
      assert_raise Postgrex.Error, ~r/mail_accounts_send_mode_check/, fn ->
        TestRepo.query!(
          "insert into mail_accounts (id, owner_type, owner_id, name, email_address, send_mode, inserted_at, updated_at) " <>
            "values (gen_random_uuid(), 'site', '1', 'n', 'a@b.co', 'x', now(), now())"
        )
      end
    end
  end
end
