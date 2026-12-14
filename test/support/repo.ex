defmodule ExMailAccounts.TestRepo do
  use Ecto.Repo, otp_app: :ex_mail_accounts, adapter: Ecto.Adapters.Postgres
end

defmodule ExMailAccounts.TestMigration do
  use Ecto.Migration

  def up do
    SecretKeeper.Migration.up()
    ExMailAccounts.Migration.up()
  end

  def down do
    ExMailAccounts.Migration.down()
    SecretKeeper.Migration.down()
  end
end

defmodule ExMailAccounts.TestMigrationAgain do
  use Ecto.Migration

  def up, do: ExMailAccounts.Migration.up()
  def down, do: :ok
end

defmodule ExMailAccounts.TestMigrationPrefixed do
  use Ecto.Migration

  def up, do: ExMailAccounts.Migration.up(prefix: "mail_prefix_test")
  def down, do: :ok
end
