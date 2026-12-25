# elixir-metrics

Prometheus metrics that never break the app that records them. It builds on the
[`prometheus`](https://github.com/prometheus-erl/prometheus.erl) package, follows
[metrics-spec](https://github.com/vennacor/metrics-spec) and has a fake for tests.

## Install

It is not on Hex yet and has no version, so use the repository:

```elixir
{:vennacor_metrics, github: "vennacor/elixir-metrics"}
```

It needs Elixir 1.17 and OTP 26, or newer.

## Local metrics

Local metrics live in the running system that records them. Define them in one place:

```elixir
defmodule Mailer.Metrics do
  import VennacorMetrics.Definition

  def all do
    [
      counter(:jobs_total, "Jobs", labels: [:queue]),
      gauge(:open_connections, "Open connections"),
      histogram(:send_seconds, "Time to send", labels: [:provider], buckets: [0.1, 0.5, 1])
    ]
  end
end
```

Start the library first in your supervision tree, so that it stops last:

```elixir
children = [
  {VennacorMetrics,
   namespace: "mailer",
   default_labels: [environment: "production"],
   metrics: Mailer.Metrics.all()},
  MailerWeb.Endpoint
]
```

Then record from any process:

```elixir
VennacorMetrics.inc(:jobs_total, queue: "mail")
VennacorMetrics.inc(:jobs_total, 2, queue: "mail")

VennacorMetrics.inc(:open_connections)
VennacorMetrics.dec(:open_connections)
VennacorMetrics.set(:open_connections, 3)

VennacorMetrics.observe(:send_seconds, 0.2, provider: "ses")
```

This exports `mailer_jobs_total{queue="mail",environment="production"} 3`, among others. Without a
namespace, the name alone is exported.

To time a function, use `time`. It returns what the function returned. It also records when the
function raises, throws or exits, and passes that on unchanged:

```elixir
VennacorMetrics.time(:send_seconds, [provider: "ses"], fn -> Mailer.deliver(mail) end)
```

Labels are a keyword list or a map, in any order. A value is anything that `to_string/1` can turn
into text, and `nil` is an empty string. A histogram without `buckets` uses the default buckets,
which the setting `default_buckets` changes.

Keep label values few. A user id or a full URL makes a new series each time, and local metrics have
no series limit. Label values are cut to 200 characters, and bytes that are not valid UTF-8 become `?`.

A help text can only hold characters that `prometheus` accepts. A euro sign or a long dash, for
example, stops the start.

The start also fails for any other setting or definition that cannot work, such as an invalid name
or two definitions of one name that differ.

## Serving the metrics

`VennacorMetrics.Plug` serves the metrics on one path. In Phoenix, put it in the endpoint, above the
router:

```elixir
plug VennacorMetrics.Plug, path: "/metrics"
```

It needs the `plug` package, which every Phoenix app has. While the library is not running, it
answers with status 503.

`VennacorMetrics.render/0` returns the same text as a string, for example to serve it on another port.

## Mistakes

A mistake is, for example, an unknown metric, a missing label, a counter that goes down, or a value
that is not a number.

- Under Mix in the `dev` and `test` environments, a mistake raises `ArgumentError`.
- Everywhere else, also in a release, it is reported as a `Logger` error and the call does nothing.
  Each message is reported at most once an hour.
- With a [fake](#testing), it raises whatever the setting is.

The setting `mistakes: :raise` or `mistakes: :report` overrides what happens without a fake.

Recording while the library is not running does nothing. It is always reported and never raises.

## Erlang VM metrics

`vm_metrics: true` adds the memory, process and scheduler metrics of `prometheus`, such as
`erlang_vm_processes`. Their names do not get your namespace. The metrics of the memory
allocators are left out, because they are about 300 KB in each scrape.

```elixir
{VennacorMetrics, namespace: "mailer", vm_metrics: true, metrics: Mailer.Metrics.all()}
```

## An existing registry

If your app already has `prometheus` metrics, give the name of their registry, so one scrape has
both. This is the default one:

```elixir
{VennacorMetrics, namespace: "mailer", registry: :default, metrics: Mailer.Metrics.all()}
```

The start fails if the registry already has a metric with the name of one of yours. Those names must
also stay free later. If other code takes one while the library restarts after a crash, the restart
fails too, and the failure reaches your app's supervisor.

With `vm_metrics`, a registry that already has the Erlang VM metrics keeps its own.

## Testing

`VennacorMetrics.Testing.fake/0` keeps what a test records until that test ends. The library must be
running, as it is when your app starts for its tests. Call `fake` in `setup` or in the test itself,
not in `setup_all`, which runs in another process.

```elixir
defmodule Mailer.JobTest do
  use ExUnit.Case, async: true

  import VennacorMetrics.Testing

  setup do: fake()

  test "a job is counted" do
    Mailer.Job.run()
    assert_incremented(:jobs_total, by: 1, labels: [queue: "mail"])
  end
end
```

| Assertion | Passes when |
| --- | --- |
| `assert_incremented(name)` | A counter or gauge was increased |
| `assert_incremented(name, by: amount)` | The increases add up to `amount` |
| `assert_set(name, value)` | The last `set` was to `value` |
| `assert_observed(name)` | A histogram observed a value |
| `assert_observed(name, times: count)` | It observed exactly `count` values |
| `assert_nothing_recorded()` | Nothing was recorded |

Give names without the namespace. All but the last also take `labels`, with any of the metric's own
labels. Without them, every series counts. An assertion about a metric or label that does not exist
fails.

The fake catches the test process, its tasks, and processes such as a `GenServer` that it starts, also
with `start_supervised`. So tests with a fake can run at the same time. It does not catch a process
that your app started, or one made with a bare `spawn`. For those, use `fake(global: true)`, which
catches every process that has no fake of its own. Only one global fake can be active, so such a test
cannot be `async`.

What a fake catches changes no real metric, and `render/0` does not show it. A mistake that cannot
raise, such as one in `time` when the function itself fails, fails the test at its end.

## License

MIT. See the `LICENSE` file.
