alias ExMailAccounts.TestRepo

_ = Ecto.Adapters.Postgres.storage_up(Application.fetch_env!(:ex_mail_accounts, TestRepo))
{:ok, _} = TestRepo.start_link()
Ecto.Migrator.run(TestRepo, [{0, ExMailAccounts.TestMigration}], :up, all: true, log: false)
Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)

ExUnit.start()
