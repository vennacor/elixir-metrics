defmodule Worker.MixProject do
  use Mix.Project

  def project do
    [
      app: :worker,
      version: "0.1.0",
      elixir: "~> 1.18",
      aliases: [test: "test --no-start"],
      deps: [
        {:vennacor_metrics, path: "../.."},
        {:bandit, "~> 1.12"},
        {:redix, "~> 1.10"}
      ]
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Worker.Application, []}]
  end
end
