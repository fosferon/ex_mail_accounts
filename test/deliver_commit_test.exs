defmodule ExMailAccounts.DeliverCommitTest do
  # The delivery row is written from its own process on its own connection, so these
  # tests run the SQL sandbox in :auto mode: every process checks out a real connection
  # and commits. That is the only mode in which "the row survives the caller's rollback"
  # can be observed. Everything created here is deleted in on_exit.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query
  import Swoosh.Email, except: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias ExMailAccounts.{Account, Delivery, TestRepo, TestSMTPServer}

  @user "mailer@example.com"
  @secret "Pw-1c9e-commit-test"

  setup do
    Sandbox.mode(TestRepo, :auto)
    owner = {"site", "commit-#{System.unique_integer([:positive])}"}
    server = TestSMTPServer.start(username: @user, password: @secret)

    # Runs even when a test fails; each step is independent, and the sandbox always goes
    # back to :manual.
    on_exit(fn ->
      try do
        TestSMTPServer.stop(server)
        cleanup(owner)
      after
        Sandbox.mode(TestRepo, :manual)
      end
    end)

    %{owner: owner, server: server}
  end

  defp cleanup({type, id}) do
    ids =
      TestRepo.all(
        from(a in Account, where: a.owner_type == ^type and a.owner_id == ^id, select: a.id)
      )

    # delete_account removes each account's secret; the direct deletes below catch anything
    # it left behind.
    for aid <- ids, do: _ = ExMailAccounts.delete_account(aid)

    TestRepo.delete_all(
      from(s in "secret_keeper", where: s.owner_type == "mail_account" and s.owner_id in ^ids)
    )

    TestRepo.delete_all(
      from(a in "secret_keeper_audit",
        where: a.owner_type == "mail_account" and a.owner_id in ^ids
      )
    )

    TestRepo.delete_all(from(a in Account, where: a.owner_type == ^type and a.owner_id == ^id))
    TestRepo.delete_all(from(d in Delivery, where: d.owner_type == ^type and d.owner_id == ^id))
  end

  defp account!(owner, server, attrs) do
    base = %{
      name: "main",
      email_address: "noreply@shop.example",
      is_default: true,
      settings: %{
        "host" => "127.0.0.1",
        "port" => server.port,
        "ssl" => false,
        "tls" => "never",
        "username" => @user
      }
    }

    {:ok, acc} = ExMailAccounts.create_account(owner, Map.merge(base, attrs))
    {:ok, acc} = ExMailAccounts.set_password(acc.id, @secret)
    acc
  end

  defp message do
    new()
    |> to("ann@example.org")
    |> subject("Hello")
    |> text_body("plain body")
  end

  test "the delivery row survives the caller's rollback", %{owner: owner, server: server} do
    account!(owner, server, %{send_mode: "real"})

    assert {:error, :x} =
             TestRepo.transaction(fn ->
               assert {:ok, :sent} = ExMailAccounts.deliver(message(), owner)
               TestRepo.rollback(:x)
             end)

    assert [_] = TestSMTPServer.messages(server)
    assert {:ok, [%{status: "sent"}]} = ExMailAccounts.list_deliveries(owner)
  end

  test "a failed row write inside a caller's transaction does not abort it",
       %{owner: owner, server: server} do
    account!(owner, server, %{})
    # Postgres text cannot hold NUL, so this capture row insert fails.
    bad = text_body(message(), "nul\0byte")

    assert {:ok, :ok} =
             TestRepo.transaction(fn ->
               capture_log(fn ->
                 assert {:ok, :captured} = ExMailAccounts.deliver(bad, owner)
               end)

               assert {:ok, :captured} = ExMailAccounts.deliver(message(), owner)
               assert %{rows: [[1]]} = TestRepo.query!("SELECT 1")
               :ok
             end)

    assert {:ok, [%{status: "captured", text_body: "plain body"}]} =
             ExMailAccounts.list_deliveries(owner)
  end
end
