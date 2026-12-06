defmodule ExMailAccounts.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_mail_accounts,
      version: "0.1.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Owner-scoped SMTP sending accounts with sandbox mode, delivery log and capability.",
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]]
    ]
  end

  def application do
    [mod: {ExMailAccounts.Application, []}, extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ex_secrets, github: "fosferon/ex_secrets", tag: "v0.1.0"},
      {:swoosh, "~> 1.28"},
      {:gen_smtp, "~> 1.2"},
      {:ecto_sql, "~> 3.10"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.2"},
      {:telemetry, "~> 1.0"},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false}
    ]
  end
end
