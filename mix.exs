defmodule VennacorMetrics.MixProject do
  use Mix.Project

  @source_url "https://github.com/vennacor/elixir-metrics"

  def project do
    [
      app: :vennacor_metrics,
      version: "0.1.0-dev",
      elixir: "~> 1.17",
      description: "Records Prometheus metrics without breaking the app.",
      consolidate_protocols: Mix.env() != :test,
      deps: deps(),
      package: package(),
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {VennacorMetrics.Application, []}]
  end

  defp deps do
    [
      {:prometheus, "~> 6.1"},
      {:plug, "~> 1.16", optional: true}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib mix.exs .formatter.exs README.md CHANGELOG.md LICENSE)
    ]
  end
end
