defmodule ExMailAccounts.DeliverDynamicRepoTest do
  # The delivery row is written from a separate task. With a dynamic repo (a second
  # named instance), that task must write through the caller's instance, not the default.
  use ExUnit.Case, async: false

  import Ecto.Query
  import Swoosh.Email, except: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias ExMailAccounts.{Account, Delivery, TestRepo}

  setup do
    Sandbox.mode(TestRepo, :auto)
    # A second database, so the default instance cannot see what the dynamic one holds.
    config =
      :ex_mail_accounts
      |> Application.fetch_env!(TestRepo)
      |> Keyword.put(:database, "ex_mail_accounts_test_dyn")

    _ = Ecto.Adapters.Postgres.storage_up(config)

    start_supervised!(
      {TestRepo,
       Keyword.merge(config, name: :mail_dynamic_repo, pool: DBConnection.ConnectionPool)}
    )

    TestRepo.put_dynamic_repo(:mail_dynamic_repo)

    Ecto.Migrator.run(TestRepo, [{0, ExMailAccounts.TestMigration}], :up,
      all: true,
      log: false,
      dynamic_repo: :mail_dynamic_repo
    )

    owner = {"site", "dyn-#{System.unique_integer([:positive])}"}

    # The dynamic database is dedicated to this test; its rows are left behind.
    on_exit(fn -> Sandbox.mode(TestRepo, :manual) end)
    %{owner: owner}
  end

  test "the delivery row is written through the caller's dynamic repo", %{owner: owner} do
    {:ok, _} =
      ExMailAccounts.create_account(owner, %{
        name: "main",
        email_address: "noreply@shop.example",
        is_default: true,
        settings: %{"host" => "smtp.example.com", "port" => 587, "username" => "u"}
      })

    msg = new() |> to("ann@example.org") |> subject("Hello") |> text_body("body")
    assert {:ok, :captured} = ExMailAccounts.deliver(msg, owner)

    assert {:ok, [%{status: "captured"}]} = ExMailAccounts.list_deliveries(owner)

    TestRepo.put_dynamic_repo(TestRepo)
    {type, id} = owner

    assert [] =
             TestRepo.all(from(d in Delivery, where: d.owner_type == ^type and d.owner_id == ^id))

    TestRepo.put_dynamic_repo(:mail_dynamic_repo)
  end
end
