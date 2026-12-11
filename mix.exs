defmodule Crane.MixProject do
  use Mix.Project

  def project do
    [
      app: :crane,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [
        crane: [
          steps: [:assemble],
          include_executables_for: [:unix],
          strip_beams: [keep: ["Docs", "LocT"]]
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets],
      mod: {Crane.Application, []}
    ]
  end

  defp deps do
    [
      {:bandit, "~> 1.5"},
      {:plug, "~> 1.16"},
      {:jason, "~> 1.4"},
      {:ecto_sql, "~> 3.11"},
      {:postgrex, ">= 0.0.0"},
      {:decimal, "~> 3.0"},
      {:eventstore, "~> 1.4"},
      {:bumblebee, "~> 0.5"},
      {:nx, "~> 0.7"},
      {:exla, "~> 0.7"},
      {:ex_gram, ">= 0.0.0"},
      {:tesla, "~> 1.16"},
      {:hackney, "~> 1.20"},
      {:ex_mcp, "~> 0.12"},
      {:stream_data, "~> 1.0", only: :test}
    ]
  end
end
