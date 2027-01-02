defmodule VennacorMetrics.MixProject do
  use Mix.Project

  @version "0.1.1"
  @source_url "https://github.com/vennacor/elixir-metrics"

  def project do
    [
      app: :vennacor_metrics,
      version: @version,
      elixir: "~> 1.17",
      description: "Records Prometheus metrics without breaking the app.",
      consolidate_protocols: Mix.env() != :test,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      test_ignore_filters: [~r"^test/fixtures/"],
      deps: deps(),
      package: package(),
      docs: [main: "readme", extras: ~w(README.md CHANGELOG.md), source_ref: "v#{@version}"],
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {VennacorMetrics.Application, []}]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false},
      {:prometheus, "~> 6.1"},
      {:redix, "~> 1.10"},
      {:telemetry, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:plug, "~> 1.16", optional: true},
      {:req, "~> 0.7.0", optional: true},
      {:jason, "~> 1.4", optional: true},
      {:phoenix, "~> 1.8", only: :test},
      {:phoenix_live_view, "~> 1.0", only: :test},
      {:lazy_html, ">= 0.0.0", only: :test},
      {:bandit, "~> 1.12", optional: true},
      # mix.lock keeps cowboy, cowlib and ranch at their last versions for OTP 26.
      {:plug_cowboy, "~> 2.9", only: :test},
      {:oban, "~> 2.24", only: :test},
      {:ecto_sql, "~> 3.15", only: :test},
      {:postgrex, "~> 0.23", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv/static/browser.mjs mix.exs .formatter.exs README.md CHANGELOG.md LICENSE)
    ]
  end
end
