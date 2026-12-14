import Config

config :ex_mail_accounts, ecto_repos: [ExMailAccounts.TestRepo]
config :ex_mail_accounts, repo: ExMailAccounts.TestRepo

config :ex_mail_accounts, ExMailAccounts.TestRepo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "ex_mail_accounts_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 5,
  log: false

config :secret_keeper,
  repo: ExMailAccounts.TestRepo,
  key_provider: {ExMailAccounts.TestKeys, current: "k1", key: :binary.copy("K", 32)}

config :logger, level: :warning

# Lets ExMailAccounts.test/2 honour :connect_to (tests dial a local server).
config :ex_mail_accounts, allow_connect_to: true

# The app ceiling is real in tests so real sends can be exercised; tests that need a
# sandbox ceiling pass `max_mode: :sandbox` (opts can only lower it).
config :ex_mail_accounts, max_mode: :real
