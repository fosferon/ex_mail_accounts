defmodule ExMailAccounts.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/fosferon/ex_mail_accounts"

  def project do
    [
      app: :ex_mail_accounts,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Owner-scoped SMTP sending accounts with sandbox mode, delivery log and capability.",
      source_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        source_ref: "v#{@version}",
        extras: ["README.md", "CHANGELOG.md"]
      ]
    ]
  end

  def application do
    [mod: {ExMailAccounts.Application, []}, extra_applications: [:logger]]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:secret_keeper, "~> 0.2"},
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
