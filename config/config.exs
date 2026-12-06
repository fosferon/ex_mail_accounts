import Config

# SMTP only: no HTTP API client needed.
config :swoosh, :api_client, false

if config_env() == :test, do: import_config("test.exs")
