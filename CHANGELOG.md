# Changelog

## 0.1.1

- Read-only Phoenix setup checks with `mix vennacor_metrics.doctor`.
- Explicit duration measurements for plain Plug responders.
- Opt-in Phoenix endpoint selection for HTTP metrics and Ecto request counts.
- Make Hex the default installation path.
- Document how to use an existing Prometheus registry alongside the library.
- Isolate Phoenix telemetry tests so concurrent requests cannot affect their counts.

## 0.1.0

- Phoenix setup with `mix vennacor_metrics.install` and an optional private scrape listener.
- Opt-in Req call, retry and failure measurements.
- Grafana dashboard and Prometheus rules in the repository only.

- Add opt-in LiveView callback metrics and explicit join attempt recording.
- Opt-in browser readiness and recovery metrics with a packaged ES module and ingestion Plug.
- Optional per-operation Ecto query counts, rows and timing histograms.
- Optional series caps and label value allowlists for local metrics.
- Local counters, gauges and histograms.
- Default labels, default buckets, and `time` for timing a function.
- `VennacorMetrics.Plug` serves the metrics, and `render/0` returns the Prometheus text.
- Mistakes raise under Mix in `dev` and `test`, and are reported through `Logger` otherwise.
- Erlang VM metrics.
- Use of an existing `prometheus` registry.
- Shared counters and histograms, which are added up in Redis from the background, and `flush/0`.
- `telemetry` records the events of `Telemetry.Metrics` definitions.
- Selected telemetry summaries can be exported as histograms with explicit buckets.
- `http_requests` measures the HTTP requests of a Phoenix app, with optional duration buckets,
  response body sizes and outcomes.
- `jobs` measures the jobs of Oban, and `queue_sizes` how many wait in its queues.
- Optional collection health, application gauge snapshots and lost write counts.
- `VennacorMetrics.Testing` with a fake and assertions for tests.
