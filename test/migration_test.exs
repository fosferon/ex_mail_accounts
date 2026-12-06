defmodule ExMailAccounts.MigrationTest do
  # Runs outside the SQL sandbox: the migrator needs its own connections.
  use ExUnit.Case, async: false

  alias ExMailAccounts.TestRepo

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual) end)
  end

  test "up twice raises nothing" do
    # The table exists; other tests may have left rows, so look only at a fresh owner.
    owner_id = "migration-#{System.unique_integer([:positive])}"

    assert %{rows: [[0]]} =
             TestRepo.query!(
               "select count(*)::int from mail_deliveries where owner_type = 'site' and owner_id = $1",
               [owner_id]
             )

    Ecto.Migrator.run(TestRepo, [{2, ExMailAccounts.TestMigrationAgain}], :up,
      all: true,
      log: false
    )

    Ecto.Migrator.run(TestRepo, [{3, ExMailAccounts.TestMigrationAgain}], :up,
      all: true,
      log: false
    )
  end

  test "invalid prefix raises ArgumentError" do
    assert_raise ArgumentError, fn -> ExMailAccounts.Migration.up(prefix: "a;b") end
  end

  test "up twice in a prefixed schema" do
    TestRepo.query!("delete from schema_migrations where version in (10, 11)")
    TestRepo.query!("create schema if not exists mail_prefix_test")

    try do
      for v <- [10, 11] do
        Ecto.Migrator.run(TestRepo, [{v, ExMailAccounts.TestMigrationPrefixed}], :up,
          all: true,
          log: false
        )
      end

      assert %{rows: []} = TestRepo.query!("select 1 from mail_prefix_test.mail_accounts")

      assert %{rows: [[2]]} =
               TestRepo.query!(
                 "select count(*)::int from pg_constraint where conrelid = 'mail_prefix_test.mail_accounts'::regclass and contype = 'c'" <>
                   " and conname in ('mail_accounts_provider_check','mail_accounts_send_mode_check')"
               )
    after
      TestRepo.query!("drop schema mail_prefix_test cascade")
    end
  end
end
