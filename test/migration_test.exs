defmodule ExMailAccounts.MigrationTest do
  # Runs outside the SQL sandbox: the migrator needs its own connections.
  use ExUnit.Case, async: false

  alias ExMailAccounts.TestRepo

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual) end)
  end

  test "up twice raises nothing" do
    assert %{rows: []} = TestRepo.query!("select 1 from mail_deliveries limit 1")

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
end
