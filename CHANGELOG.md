# Changelog

## Unreleased

- Opt-in browser readiness and recovery metrics with a packaged ES module and ingestion Plug.
- Local counters, gauges and histograms.
- Default labels, default buckets, and `time` for timing a function.
- `VennacorMetrics.Plug` serves the metrics, and `render/0` returns the Prometheus text.
- Mistakes raise under Mix in `dev` and `test`, and are reported through `Logger` otherwise.
- Erlang VM metrics.
- Use of an existing `prometheus` registry.
- Shared counters and histograms, which are added up in Redis from the background, and `flush/0`.
- `telemetry` records the events of `Telemetry.Metrics` definitions.
- `http_requests` measures the HTTP requests of a Phoenix app.
- `jobs` measures the jobs of Oban, and `queue_sizes` how many wait in its queues.
- `VennacorMetrics.Testing` with a fake and assertions for tests.
