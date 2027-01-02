# elixir-metrics

Prometheus metrics that never break the app that records them. It builds on the
[`prometheus`](https://github.com/prometheus-erl/prometheus.erl) package, follows
[metrics-spec](https://github.com/vennacor/metrics-spec) and has a fake for tests.

## Install

Add the dependency to `mix.exs`:

```elixir
{:vennacor_metrics, "~> 0.1.0"}
```

Run `mix deps.get`. Elixir 1.17 and OTP 26 or newer are required. Local
metrics need no Redis server. The [0.1.0 documentation](https://hexdocs.pm/vennacor_metrics/0.1.0/)
was built before publication; use the Hex dependency above instead of its Git pin.
The README on GitHub main may describe unreleased changes; use the Hex docs for
your installed version.

In `iex -S mix`, start a local counter and render it:

```elixir
metric = VennacorMetrics.Definition.counter(:jobs_total, "Jobs")
{:ok, supervisor} = Supervisor.start_link([{VennacorMetrics, metrics: [metric]}], strategy: :one_for_one)
VennacorMetrics.inc(:jobs_total)
IO.puts(VennacorMetrics.render())
```

The output includes `jobs_total 1`. For an application, add the library to its
[supervision tree](#local-metrics); see the [Phoenix instructions](#install-in-a-phoenix-app)
for an existing child.

### Support

CI runs the standard write fixtures on Elixir 1.17 with OTP 26 and Elixir
1.20 with OTP 29. Both pairs run PostgreSQL 17 and separate Redis 6, 7, 8
and Valkey 8 suites. The integration versions below describe the CI lock.

| Feature | What the app needs |
| --- | --- |
| Local metrics | Elixir 1.17+ and OTP 26+. Redix is installed but no Redis server or web stack is needed. |
| Shared counters and histograms | Redis or Valkey |
| Scrape and browser Plugs | Plug. The private listener also needs Bandit. |
| HTTP and installer | Phoenix 1.8 with endpoint telemetry. The installer targets single-app Bandit projects. |
| LiveView 1.2 | Wrapped callbacks only. Report confirmed join outcomes separately. |
| Ecto SQL 3.15 and Oban 2.24 | Same-process query events. See [Ecto database work](#ecto-database-work) for synchronous job limits. Queue snapshots need PostgreSQL. |
| Outgoing HTTP | Req 0.7 |

### Upgrade from Hex 0.1.0 to 0.1.1

Save the working revision and lockfile. Record a counter increment and, for
Phoenix, a request to a known route. The dependency range above includes
0.1.1, but `mix deps.get` keeps an existing 0.1.0 lock. Once 0.1.1 is on Hex,
use `{:vennacor_metrics, "0.1.1"}` to select that exact patch, run
`mix deps.update vennacor_metrics` and review the lockfile diff. Rebuild and
restart with the same configuration. Repeat the checks and compare names,
labels, bucket boundaries and count increases. Local values reset on restart.
Shared Redis data needs no migration.

[Check Phoenix wiring](#check-phoenix-wiring) without rerunning the installer.
Phoenix still measures requests across the VM unless you
[select an endpoint](#http-requests). For plain Plug, use an instance without an
endpoint filter and [wrap responders](#plain-plug-requests) to measure
duration only. Use fixed route templates.

### Upgrade from a Git pin

1. Save the working application revision, including `mix.exs`, `mix.lock`,
   configuration and supervision tree. Scrape a known route and a custom counter.
2. Replace the Git entry with the Hex dependency above.
   Check existing optional dependencies for compatibility even if collection
   is off. The constraints are Plug `~> 1.16`, Bandit `~> 1.12`, Jason `~> 1.4`
   and Req `~> 0.7.0`. Resolve conflicts before upgrading. Run
   `mix deps.unlock vennacor_metrics`, `mix deps.get` and a clean build.
   Review and commit the resulting lock with the dependency change.
3. Keep your existing definitions and `http_requests: true`. Restart and
   compare names, labels and bucket boundaries. Local values reset at restart.
   Shared Redis data needs no migration. Skip the installer for an existing child.
4. Enable one option at a time. For example, change `http_requests: true` to
   `http_requests: [response_size: true, outcomes: true]` and repeat the request.
   The duration buckets stay the same. Recompile the library when adding Plug or Req.

### Roll back either upgrade

Redeploy the saved revision without any new `endpoint` settings,
`VennacorMetrics.Request.measure/3` wrappers or doctor invocations.
Restore the dependency, lock, configuration and application code together.
Rebuild from clean dependencies with `mix deps.get --check-locked` and
`mix compile`, restart, and repeat the checks with the same inputs.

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
which the setting `default_buckets` changes. The buckets of a local histogram must differ within ten
decimals, because `prometheus` writes no more.

Keep label values few. A user id or a full URL makes a new series each time, and local metrics have
no series limit by default. Label values are cut to 200 characters, and bytes that are not valid UTF-8 become `?`.

A help text can only hold characters that `prometheus` accepts. A euro sign or a long dash, for
example, stops the start.

The start also fails for any other setting or definition that cannot work, such as an invalid name
or two definitions of one name that differ.

## Local limits

Set either or both limits for a local metric, without Redis. For example, accept jobs only
from the mail and billing queues and keep the first 20 combinations of queue and result.

```elixir
import VennacorMetrics.Definition

{VennacorMetrics,
 metrics: [counter(:jobs_total, "Jobs", labels: [:queue, :result])],
 local_limits: [
   jobs_total: [max_series: 20, allowed_values: [queue: [:mail, :billing]]]
 ]}
```

Use the metric name without the namespace, or the name of a telemetry metric with dots
changed to underscores. If two names share a metric, configure just one. Give each
restricted label a nonempty list of values. Only the metric's own labels can be restricted.
Values are compared as stored, after conversion to text, UTF-8 repair and truncation.

A local `max_series` must be a positive integer. Each combination of labels, including
defaults, takes one slot per metric per registry on the node. All histogram buckets share
that slot. Writes to capped metrics run one at a time in the registry owner. Existing
combinations keep recording and are never evicted. Each fake has its own allowance.

Disallowed values and new combinations beyond the cap are dropped under the usual
mistake rules. Telemetry reports them even in raise mode. The limits cover only writes
through this library. Other collectors and shared metrics are unaffected.

To roll back, remove `local_limits` and restart the library. Restarting clears local
totals and frees all slots.

## Shared metrics

Shared counters and histograms add up in Redis or Valkey, together with those of other processes and
of apps that use another library of the standard. Mark them with `shared: true`, and give the shared
settings:

```elixir
import VennacorMetrics.Definition

{VennacorMetrics,
 namespace: "mailer",
 shared: [
   url: "redis://127.0.0.1:6379/0",
   prefix: "metrics:",
   namespace: "shop",
   default_labels: [environment: "production"],
   max_series: 1000
 ],
 metrics: [
   counter(:orders_total, "Orders", labels: [:status], shared: true),
   histogram(:order_seconds, "Time to order", labels: [:status], buckets: [0.1, 1], shared: true)
 ]}
```

Record them like local ones:

```elixir
VennacorMetrics.inc(:orders_total, status: "paid")
VennacorMetrics.observe(:order_seconds, 0.2, status: "paid")
```

`VennacorMetrics.Plug` and `render/0` do not contain shared metrics. The Django, PHP or Laravel app
that uses the same Redis serves them.

It needs Redis 6 or newer, or Valkey. In the address, write special characters in the user name or
password as in any URL, such as `%40` for `@`. A user name without a password logs in with an empty
one.

`shared` needs its own `namespace`, which may be empty, and its own `default_labels`. Those outside
it are only for local metrics. To add up with another app, these must be the same in both:

- the Redis server and database number
- the prefix and the namespace
- the metric's name, type and label names, with the labels in the same order
- the names of the default labels, in the same order
- the buckets of a histogram
- the series limit: `max_series`, or `max_series_for: [orders_total: 5000]` for one metric

If the label names or the buckets differ from the stored ones, that is reported and the values are
dropped. Other differences are not noticed: the apps then do not add up, or use different limits.

An empty or missing `prefix` means `metrics:`. In the other libraries an empty prefix can mean the
same as `metrics`, without the colon. Set `prefix: "metrics"` to add up with such an app.

A metric has at most 1000 series unless you set another limit, and 0 means no limit. Values for new
series over it are reported and dropped. The limit counts the series of all apps in the store, also
very old ones. Those go only when the app that serves the store prunes them.

A local and a shared metric cannot have the same name. That stops the start, and so does a shared
metric without the `shared` settings.

### When Redis is down

Recording never waits for Redis. It adds to totals in memory, and one process sends them every
second. While Redis cannot be reached, or refuses the login, the totals stay in memory and are sent
once it answers again. If a lookup of its host name hangs, that can be about half a minute later. The
start does not need Redis either.

Some values can still be lost:

- If the connection breaks while a group of up to 200 series is being sent, or the answer takes
  longer than a second, that group may have arrived. It is dropped and not sent again, so an outage
  can make the totals too low, never too high.
- Values that Redis refuses are dropped, for example when it is out of memory. So are all values if
  the store has a layout version that this library does not support.
- What is still in memory when the app ends is lost.
- If one of the library's own processes crashes, what it held is lost. It starts again by itself.

The series limit also limits what is kept in memory during an outage: new series over it are
dropped. With a limit of 0 nothing limits it.

Reports say whether values were kept or dropped. They are `Logger` errors, each message at most once
an hour. They never contain the address, user name or password. The one exception to this in the log
comes from Redix, the Redis client: if a server sends a corrupt reply, Redix may log its host and
port, but never the password.

Redix also emits telemetry events of its own. They contain the commands, label values included, for
any handler that your app attaches to them. Such a handler runs while the values are being sent. If
it is slow, `VennacorMetrics.flush/0` and a stop can end before the values are stored.

### Redis permissions

A Redis user with restricted commands needs these, on keys that start with the prefix in braces,
such as `{metrics:}*`:

- `AUTH`, `SELECT` for a database other than 0, `SCRIPT LOAD` and `EVALSHA`
- `GET`, `SETNX` and `TYPE`
- `HGET`, `HSET`, `HSETNX`, `HDEL`, `HINCRBY` and `HINCRBYFLOAT`
- `SADD`
- `ZADD`, `ZCARD` and `ZSCORE`

A user who lacks some of them can leave a series partly stored.

### Shutdown

When your app stops, the library sends what was recorded so far, waits for that at most about one
second, and ends the connection. If Redis is slow or silent, the rest is dropped and reported.

It stops after everything that comes later in the supervision tree. So start it first, and the
values that other processes record while they stop are sent too. `System.stop/0` and a `SIGTERM` stop
the app this way. `System.halt/1` and a killed VM do not, so what is in memory is lost.

`VennacorMetrics.flush/0` also sends what was recorded so far and waits at most one second. Use it at
the end of a script, for example. If Redis is slow, it can return before the values are sent.

### In tests nothing is sent

Under Mix in the `test` environment, shared metrics are checked as usual but never sent. A
[fake](#testing) catches them like local ones. `send: true` in the `shared` settings sends them in
tests too, and `send: false` turns sending off anywhere.

### Not supported

- shared gauges
- Redis Cluster and Sentinel
- encrypted connections (`rediss://`), which stop the start
- a host name that has only an IPv6 address; an IPv6 address itself, as in `redis://[::1]`, works
- reading, serving, pruning or wiping the shared totals

## HTTP requests

`http_requests: true` measures the requests of a Phoenix app:

```elixir
{VennacorMetrics, namespace: "mailer", http_requests: true}
```

This exports the histogram `mailer_http_request_duration_seconds` with these labels:

| Label | Value |
| --- | --- |
| `method` | `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE` or `OPTIONS`, and `OTHER` for any other |
| `route` | The route as in the router, such as `/users/:id`, or `unmatched` when there is none, or when a pipeline refuses the request before a forwarded router |
| `status` | The status of the answer |

It needs the line that Phoenix generates in the endpoint. Requests that a plug above it answers are
not measured:

```elixir
plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
```

Each answered request that reaches this line is recorded once, also when the app raises, throws or
exits. The time runs from this line until the answer starts, so a long download counts only until its
first byte. If your error page itself fails, `status` is the one that the page was for. If `send_file`
cannot read its file, `status` is the one that the answer was meant to have, even if the client gets
500.

If a request passes this line twice, as with a second endpoint or a forwarded pipeline that has the
line too, it is recorded once. Its time and `route` then start at the second line, so `route` lacks
the prefix of the forward.

By default each instance measures Phoenix requests from across the VM. To
measure just one endpoint, give the instance its module:

```elixir
{VennacorMetrics, endpoint: ShopWeb.Endpoint, http_requests: true}
```

Use separate registries for separate endpoints. The setting selects both HTTP
requests and Ecto request counts, including when only Ecto is enabled. It
enables neither group by itself. Phoenix must identify the endpoint on each
event. A start from another endpoint abandons any unfinished request in that
process, so if A calls B and B emits a start, A records no sample for that
request. Jobs, callbacks, LiveView and app-defined telemetry keep their own
scopes. Queries in an enclosing job or callback can still count in that scope.

Remove `endpoint` before downgrading to 0.1.0 or to resume VM-wide collection.
When rolling back a split across two registries, disable these groups on the
extra instance to avoid collecting the same requests twice.

With `debug_errors: true`, which Phoenix sets in `dev`, missing pages, throws, exits and
unreadable bodies are not recorded, because Phoenix then sends no event for them. With any setting,
a request is not recorded if the controller returns the `conn` without sending an answer: the server
then answers with status 500 itself, and Phoenix sends no event for that either.

Requests that [`VennacorMetrics.Plug`](#serving-the-metrics) answers are not recorded. To leave out
other paths, give them in full:

```elixir
{VennacorMetrics, namespace: "mailer", http_requests: [except: ["/health"]]}
```

You can choose the duration buckets in seconds and enable two more local metrics independently.
All three use the same path exclusions and route templates. None needs Redis.

```elixir
{VennacorMetrics,
 namespace: "mailer",
 http_requests: [
   except: ["/health"],
   buckets: [0.05, 0.1, 0.25, 0.5, 1, 3],
   response_size: true,
   outcomes: true
 ]}
```

- `buckets` replaces the entire duration list. Give finite, strictly increasing boundaries.
  The library adds `+Inf`. Keep the same boundaries across instances when combining histograms.
- `mailer_http_response_size_bytes` uses the duration labels and its own byte buckets. It counts
  the prepared body before adapter compression, without headers or framing. HEAD and bodyless
  responses such as 204 and 304 count as zero. For files and streams it uses a single valid
  Content-Length if present. It never reads a file or buffers chunks to find a length.
  Without a known size or a response-start event, it records no size.
- `mailer_http_request_outcomes_total` counts each request once with `method`, `route`,
  `status_class` (1xx through 5xx, empty if unknown) and `outcome`. An ordinary answer,
  including an unmatched 404 or a sent 500, counts as `response` even if the app later raises.
  Failures before dispatch count as `pre_route_error`, and failures after dispatch as `error`,
  even when Phoenix renders an error page. Only explicit timeout reasons count as `timeout`,
  including `Plug.TimeoutError`, Bandit request timeout errors and `:timeout` or
  `{:timeout, details}` exits.

Bandit and Cowboy can only report what reaches Plug and Phoenix. A disconnected client or
a stalled upload may leave no terminal event and therefore no outcome. Phoenix sometimes
reports only the error and its intended status, with no observable response body. For a
router pipeline that raises without a dispatch exception, classification relies on the
error assigns Phoenix puts on the rendered page.

To roll back, remove `buckets`, `response_size` and `outcomes`, keeping any `except` list,
or return to `http_requests: true` if there are no exclusions. Remove any `local_limits` entries for the
disabled metrics. Restart the app to restore
the original duration buckets and stop exporting the two extra metrics.


The first page load of a LiveView is an HTTP request and is measured. The `http_requests` group
does not measure websocket work or channels; see Phoenix LiveView below for callback metrics.

## Plain Plug requests

Start `{VennacorMetrics, http_requests: true}` under your supervisor.
Leave `endpoint` unset on this instance. An instance that selects a Phoenix
endpoint ignores plain Plug requests even when you wrap them.

In a `Plug.Router` handler, wrap the responder with its route template.

```elixir
get "/orders/:id" do
  VennacorMetrics.Request.measure(conn, [route: "/orders/:id"], fn conn ->
    send_resp(conn, 200, "order")
  end)
end
```

In a plain Plug, choose a fixed template from your own routing.

```elixir
def call(conn, _opts) do
  route = if conn.path_info == ["health"], do: "/health", else: "unmatched"
  VennacorMetrics.Request.measure(conn, [route: route], fn conn ->
    send_resp(conn, 200, "ok")
  end)
end
```

Supply a fixed route template from the handler, never a request path or an ID. Omit
`route` for `unmatched`. A wrapper inside a router only measures work after it
starts, so earlier plugs and their failures are outside its scope. Place it outside
any Phoenix endpoint; when Phoenix starts, its own instrumentation takes over.

The wrapper records duration only. It records when response headers are sent,
including for streams, or when an exception escapes before that point. It does not
measure later chunks, and an unset connection returned without a failure produces
no observation. The method is taken at wrapper entry, before any later method override.
Scrapes and configured excluded paths are skipped. Remove the
wrapper to roll back this instrumentation.

## Phoenix LiveView

Enable local callback metrics and name the events whose actions may be exported:

```elixir
{VennacorMetrics, live_view: [actions: ["save", "delete"]]}
```

Add `use VennacorMetrics.LiveView` after `use Phoenix.LiveView` in each view to
measure its defined `mount`, `handle_params`, `handle_event` and `render`
callbacks. The local metrics are:

| Metric | Labels |
| --- | --- |
| `live_view_callback_duration_seconds` | `view`, `phase`, `callback`, `action`, `outcome` |
| `live_view_join_attempts_total` | `view`, `kind`, `outcome` |

Unknown event names become `other`; parameters and socket IDs are not labels. If `local_limits` restricts the `action` label, include `""` for
callbacks other than events. Disable the setting or remove the `use` to stop recording. Restart
the instance to remove its handlers.

The histogram measures callback entry to return or exception, separately for
static and connected work. HEEx normally evaluates template expressions after
`render/1` returns, so their time and later failures are excluded. This is not
full rendering or navigation readiness. Component callbacks and views using
`render_with/2` are not measured by the view wrapper. A killed process cannot
report its unfinished callback. Wrapped callbacks can appear as overridable
functions in stack traces.

When the host can confirm the outcome of an attempt, it may call
`VennacorMetrics.LiveView.join_attempt(MyView, :join, :success)` or use
`:reconnect` and `:failure` as appropriate. Call once per confirmed outcome.
A connected mount does not establish a join or reconnect; unobserved browser
recovery and attempts produce no samples. Measure browser readiness separately.
These local metrics do not require Redis or a LiveView dependency in non-web apps.

## Browser readiness and recovery

Off by default. Add a short list of fixed page names to the supervised child.
Use 1–64 ASCII letters, digits, underscores or hyphens. Never use URLs,
record identifiers, user data, error messages or page text.

```elixir
{VennacorMetrics, browser: ["home", "orders"]}
```

Mount the optional Plug on a separate POST route. For example, in a Phoenix
router with your own sign-in and consent checks:

```elixir
scope "/" do
  pipe_through [:browser, :require_signed_in, :require_metrics_consent]
  post "/timings", VennacorMetrics.BrowserPlug, []
end
```

Require a session and CSRF protection in the browser pipeline. Let
`text/plain` pass through Plug.Parsers unread. Keep the host's request
limits and exclude synthetic sessions in the host too. The server cannot
verify a client's timings or visibility. Each request carries one report
of at most 128 bytes. Durations are integer milliseconds from 0 through
900000 inclusive. Invalid reports return 400 and oversized ones return 413.

Import the packaged module in your asset bundle, for example from
`assets/js/app.js`. Supply the consent decision, test mode and CSRF token
from the host. Keep one reporter across navigations.

```js
import { browserMetrics } from "../../deps/vennacor_metrics/priv/static/browser.mjs"

const timings = browserMetrics({
  enabled: hasConsent, synthetic: isTestRun, pages: ["home", "orders"],
  url: "/timings", csrfToken: document.querySelector('meta[name="csrf-token"]').content,
})

const visit = timings.start("orders")
const joined = visit.attempt("join")
joined("success") // when the attempt finishes
visit.ready() // when the app renders usable orders

const outage = visit.disconnect() // on loss of connection
const reconnected = outage.attempt("reconnect")
reconnected("success")
outage.ready() // when the recovered page is usable
```

Capture the handle for each render and a fresh completion function for each
attempt. Attempts still count after readiness on the current visible page.
Call each completion function with `"failure"` or `"success"`. Use the handle returned by
each disconnect for subsequent callbacks. Repeated disconnects before a
ready render keep the original start. A successful reconnect permits recovery
on the next explicit ready render. Transport success alone ends neither timer.

Local histograms `browser_ready_seconds` and `browser_recovery_seconds` use
the page label. `browser_transport_attempts_total` adds kind and outcome.
`browser_events_total` adds the event name, one of `disconnect`,
`first_failure` (once per pending interval) or `abandoned`. Hiding or replacing
a page abandons a pending interval. After a tab switch, fresh visible attempts
still count. Call `ready()` on the next usable visible render to measure future
outages without restarting the abandoned timer. Attempts spanning a hide are ignored.
Hidden and synthetic visits send nothing. Missing clocks and failed requests
can lose observations. Sending is asynchronous with no retries or Redis.

Call `timings.stop()` on consent withdrawal to discard the current visit and
remove the listener. To roll back, remove the client integration, POST route
and `:browser` setting. The scrape Plug is independent.

The browser tests use Node.js 22 with no npm dependencies. Run
`node --test test/browser_test.mjs` and `mix test test/browser_test.exs`.

## Outgoing HTTP with Req

For Req 0.7, add `{:req, "~> 0.7.0"}` to the app and include
`VennacorMetrics.Req.definitions()` in the local metrics list. No Redis is needed.

```elixir
alias VennacorMetrics.Req, as: Client

{VennacorMetrics, metrics: Mailer.Metrics.all() ++ Client.definitions()}

client =
  Req.new(base_url: "https://api.example.com")
  |> Client.attach(
    hosts: ["api.example.com", "download.example.com"],
    operations: ["list"],
    operation: fn request -> if request.url.path == "/messages", do: "list" end,
    rate_limited?: fn response -> Req.Response.get_header(response, "x-quota-left") == ["0"] end
  )

Client.request(client, url: "/messages", params: [page: 1])
```

Use `Client.request/2` wherever you want to measure a call. It returns the same
result as `Req.request/2`. Calling Req directly skips measurement. Attaching again
replaces the settings. To roll back, switch back to `Req.request/2`, then remove
the attachment and definitions.

- `http_client_request_duration_seconds` measures one call through the final response,
  including redirects and retry waits. Each page starts a new call. A final transport
  error increments `http_client_connection_failures_total` instead.
- `http_client_attempts_total` counts each completed adapter call on its actual host and
  method. The outcome is the numeric status, `timeout`, `transport_error` or `rate_limited`.
  A 429 always counts as limited. Only a 403 for which `rate_limited?` returns `true`
  counts as limited. The callback receives the raw adapter response before decompression
  and decoding. A callback failure leaves the status at 403.
- `http_client_retries_total` counts retries when they reach the adapter, using Req 0.7's
  private retry count. Like duration and failures, it uses the original host and method.

List host names without ports. Hosts are lowercased. The operation callback runs once
on the first resolved request. Unknown hosts and unlisted or failed operation results
become `other`. Without a callback the operation is empty. Keep both lists small and
static. Only attempts and retries carry the operation.

Measurement requires the adapter to run in the caller. Short circuits and attempts
that raise before returning have no attempt sample. For example, a Finch pool checkout
timeout that raises produces no sample. If response processing fails
after an HTTP response, its status still contributes to duration. With `into: :self`
the clock stops when Req returns, before the caller reads the stream.

## Oban jobs

`jobs: true` measures the jobs of [Oban](https://github.com/oban-bg/oban):

```elixir
{VennacorMetrics, namespace: "mailer", jobs: true}
```

This exports two histograms:

| Metric | Labels | Value |
| --- | --- | --- |
| `mailer_queue_job_duration_seconds` | `connection`, `queue`, `job_class`, `status` | How long each attempt took |
| `mailer_queue_job_wait_seconds` | `connection`, `queue`, `job_class` | How long the job was due before its first attempt |

`connection` is `oban`, or the name of the instance if you gave it another one, such as `MyApp.Oban`.
`job_class` is the worker. `status` is one of these:

| Status | The attempt |
| --- | --- |
| `processed` | succeeded |
| `released` | failed and will be tried again, or was snoozed |
| `failed` | failed for the last time, or the job was discarded or cancelled |

The wait of a delayed job starts when its delay ends. Later attempts, also those after a snooze, have
no wait.

Oban sends no event for a job whose node crashed or was stopped before the job ended. That attempt is
not recorded. If Oban runs the job again, the new attempt is.

If the process of a job is killed in the moment after the job ended, Oban sends a second event for the
same attempt, and it is recorded twice.

### Queue sizes

`queue_sizes` measures how many jobs are in the queues that you name. It works with and without `jobs`,
and needs PostgreSQL:

```elixir
{VennacorMetrics, namespace: "mailer", queue_sizes: [queues: [:mail, :reports]]}
```

| Metric | Labels | Value |
| --- | --- | --- |
| `mailer_queue_size` | `connection`, `queue`, `state` | The number of jobs |
| `mailer_queue_oldest_pending_job_age_seconds` | `connection`, `queue` | How long the oldest pending job has been due, or 0 without one |

| State | Oban's states |
| --- | --- |
| `pending` | `available` |
| `delayed` | `scheduled`, `retryable` and `suspended` |
| `reserved` | `executing` |

One query through Oban's own repo measures them, first after one second and then every 15 seconds. While
Oban does not run, there is no query. If a query fails, that is reported. In both cases the last values
stay. A misspelled `oban` name, or an app without Oban, looks the same as an Oban that does not run: no
gauges and no message, so check the name if the gauges are missing.

Every node sees the same queues. Summing counts a job more than once, and taking the largest
depth can keep jobs that have already finished. Enable collection health to select a recent sample.

`oban` names another instance of Oban, and a list measures several:

```elixir
{VennacorMetrics,
 namespace: "mailer",
 queue_sizes: [
   [queues: [:mail]],
   [oban: MyApp.Oban, queues: [:reports]]
 ]}
```

Under Mix in the `test` environment the sizes are not measured, because the query would fail in Ecto's
sandbox.

### Collection health and lost writes

Add `diagnostics: true` to the library settings. These local metrics need no Redis. With
`namespace: "mailer"` and `queue_sizes: [queues: [:mail]]`, each scrape includes:

| Metric | Meaning |
| --- | --- |
| `mailer_queue_backlog_sample_up{connection="oban",queue="mail"}` | Absent before the first attempt, 1 on success and 0 on failure |
| `mailer_metrics_collect_last_success_timestamp_seconds{gauge="queue_sizes:oban"}` | Unix time at the start of the last complete sample, absent until success |
| `mailer_metrics_collect_failures_total{gauge="queue_sizes:oban"}` | Failed runs, including missing Oban at startup |
| `mailer_metrics_dropped_writes_total{reason="invalid"}` | Lost observations by reason, independent of log throttling |

Enable diagnostics on only one instance per registry. List each Oban connection once.
Its queues change together. A failure keeps the last depths,
ages and timestamp. An empty queue reports zero and a successful sample. A stopped sampler
can leave availability at 1, so check the timestamp too.

For targets identified by `job` and `instance`, this instant query selects one freshest snapshot
per job and connection. Include any additional deployment labels in both grouping and matching.
Keep node clocks synchronized and choose a window long enough for polling and scraping.

```promql
mailer_queue_size
and on (job, instance, connection)
topk by (job, connection) (
  1,
  label_replace(
    mailer_metrics_collect_last_success_timestamp_seconds{gauge=~"queue_sizes:.+"} > time() - 30,
    "connection", "$1", "gauge", "queue_sizes:(.+)"
  )
)
```

A zero at 120 wins over three jobs at 105. At 160 both samples are stale and the query returns
no series, meaning unknown. Equal timestamps can select either target. Apply the same selection
to the age gauge.

For application gauges, configure a fixed name and call `sample/2` from your scheduled task:

```elixir
import VennacorMetrics.Definition

{VennacorMetrics, diagnostics: true,
 samplers: [pool: [gauge(:idle, "Idle workers"), gauge(:busy, "Busy workers")]]}

VennacorMetrics.sample(:pool, fn -> %{idle: Pool.idle(), busy: Pool.busy()} end)
```

Run one call at a time per sampler. Return exactly the configured keys and numeric values.
These gauges take only default labels. A complete map returns `:ok` and advances the timestamp
for `gauge="pool"`. A failed read (return `:error`, raise, throw or exit) or incomplete map
returns `:error`, increments failures once and keeps the prior snapshot. No timer is added.
Direct writes to collected metrics are mistakes. A test fake runs the read and captures
complete values for `assert_set` without changing live metrics.

A missed read loses no observations. Invalid submitted values count as `invalid`, and otherwise
valid values discarded with an incomplete batch count as `partial_write`. Failed recording
callbacks count once as `callback`. A full local or shared allowance counts as `series_limit`.
Incompatible shared definitions count as `schema_conflict`. Shared writes lost during a send or buffer restart count
as `redis_unavailable` even when delivery is uncertain. Values kept for retry do not count.
Counts reset on instance restart and cannot capture unread messages, a killed process or a broken reporter.

With diagnostics enabled, local caps must fit every configured queue across all connections.
Allow three `queue_size` series and one `queue_oldest_pending_job_age_seconds` series per queue.
Smaller caps prevent startup. A disallowed queue label fails that connection's whole sample.
The four health and loss metrics above have fixed labels and reject `local_limits` settings.

To roll back, stop calling `sample/2`, remove `samplers` and `diagnostics`, and restart.
Existing queue gauges keep their schedule. Remove queries that depend on the health metrics.

## Ecto database work

Set `ecto` on the metrics supervisor to count repo query events within Phoenix
requests, Oban attempts, and named callbacks. These histograms are local.
The library only listens to telemetry and works without Ecto installed.

```elixir
{VennacorMetrics,
 ecto: [prefixes: [[:my_app, :repo], [:my_app, :read_repo]], callbacks: [:refresh]]}
```

Use each repo's `telemetry_prefix`, without the trailing `:query` event name.
An event override that emits elsewhere is outside these measurements. Duplicate
prefixes are counted once. Remove the `ecto` setting or set it to `false` to
turn the feature off. The HTTP and Oban duration options are independent.

```elixir
VennacorMetrics.Ecto.with_operation(:refresh, fn ->
  MyApp.Repo.all(MyApp.Item)
end)
```

Use configured names for callbacks, including LiveView callbacks. An unlisted
name runs the function without opening a scope. Use `root: true` for a
standalone callback that should discard an unfinished scope. Each query is
attributed to the innermost scope in its own process. Tasks and parallel Ecto
preloads need their own scope, or use `in_parallel: false` for the preload.
Returns, raises, throws and exits pass through the callback wrapper unchanged.

Phoenix accounts from `[:phoenix, :endpoint, :start]` to the first
`[:phoenix, :endpoint, :stop]` or `[:phoenix, :error_rendered]` in the same process. Queries after stop, including between streamed chunks, are
outside the request. Requests without a closing event produce no observation.
Metrics scrapes and paths excluded by `http_requests` are omitted. The request
label uses the route template or `unmatched`. Oban counts same-process events
between job start and stop or exception, including its own repo events in that
window. Attempts which terminate in another process have no aggregate.
An exception from a synchronous drain or test helper before Oban emits a
terminal event can leave an unfinished scope. Later queries can go to
that scope and be missing from the enclosing operation's totals. If you
rescue such failures, wrap the helper itself in a configured callback
scope so callback exit clears the unfinished job. A new endpoint start
clears unspanned jobs nested within the previous request, including a
live synchronous helper that starts another endpoint. Jobs started
after a request closes need their own callback scope for cleanup.

Each completed scope observes `db_queries` and, when all event times are known,
`db_query_duration_seconds`. Transaction and failed query events count too.
`db_query_phase_seconds` and `db_rows` sum known observations, and
`db_query_contributors` counts observed queue, execution, decode, and row
fields. A measured zero contributes. A field with no contributors has no
subtotal. The labels contain scope, a route, worker or configured callback
name, and the relevant field or phase.

## Telemetry definitions

If your app has `Telemetry.Metrics` definitions, for example from `MyAppWeb.Telemetry` in Phoenix, give
them as `telemetry`. The library then records their events itself, and you need no other reporter:

```elixir
import Telemetry.Metrics

{VennacorMetrics,
 namespace: "mailer",
 telemetry: [
   counter("phoenix.endpoint.stop.duration", tags: [:status], tag_values: &%{status: &1.conn.status}),
   distribution("mailer.repo.query.queue_time",
     unit: {:native, :second},
     reporter_options: [buckets: [0.01, 0.1, 1]]
   )
 ]}
```

| Definition | Metric |
| --- | --- |
| `counter` | A counter that adds 1 for each event, whatever the event measures |
| `sum` | A counter, which refuses negative values. With `reporter_options: [prometheus_type: :gauge]`, a gauge that can go down |
| `last_value` | A gauge |
| `distribution` | A histogram with `reporter_options: [buckets: [...]]`, or the default buckets |
| `summary` | Skipped unless explicitly selected as a histogram with `prometheus_type: :histogram` and buckets |

For a Phoenix duration summary, opt in per definition:

```elixir
summary("phoenix.endpoint.stop.duration",
  unit: {:native, :second},
  reporter_options: [prometheus_type: :histogram, buckets: [0.2, 0.5]]
)
```

Buckets are required and use the output unit, so set `unit` explicitly for native durations.
This exports a histogram, not summary quantiles; names gain no unit suffix. Remove the marker
and restart to skip the summary again. A selected summary cannot share the same name and event
with another telemetry definition; combine filters into one definition instead.

The name is that of the definition with `_` between the parts, such as
`mailer_repo_query_queue_time`. It does not get your namespace. The tags become the labels, and the
default labels are added after them.
`keep`, `drop`, `tag_values` and `unit` work as in `Telemetry.Metrics`. The rules for names and labels
above also hold here. In a description, `?` replaces each character that `prometheus` does not
accept. `tags` must be a list: a function there stops the start.

Definitions with the same name share one metric if their type, labels and buckets agree, also with one
in `metrics`. Otherwise the start fails. Each definition records by itself, so the same `counter` twice
counts every event twice.

An event without the measurement is skipped without a report, because Ecto, for example, leaves out
`idle_time` when there is none. The same goes for a measurement function that returns `nil`. So a
misspelled measurement shows only as a metric without values. A `counter` counts such events too.

If one of the functions fails, a tag is missing or a value is not a number, only that value is lost.
This is reported and never raises, whatever `mistakes` is, and later events are still recorded. A
[fake](#testing) catches events too, and then such a mistake fails the test at its end.

## Install in a Phoenix app

Follow [Install](#install) first. In a standard single-app Phoenix 1.8 project using Bandit, run:

```sh
mix deps.get
mix vennacor_metrics.install --preview
mix vennacor_metrics.install
```

Preview prints the proposed application source without changing project files.
Mix can populate its build cache while loading the task. The installer adds
one child at the start of the supervision list. It keeps existing children,
the endpoint, and telemetry handlers intact. Run the task again to check the
generated wiring. If you customize the child or the layout is unsupported,
the task reports how to wire the child manually and leaves the files alone.

The generated child records VM and Phoenix HTTP metrics in every environment.
It uses Phoenix endpoint events even when Bandit also emits request events.
It uses local storage, so no Redis server is needed. With Ecto SQL, it reads
`:ecto_repos` and their telemetry prefixes from compile-time config, falling
back to each repo module's default prefix. Set the `ecto: [prefixes: [...]]`
option manually for repos or overrides installed in `runtime.exs` or
`Repo.init/2`. The task reports a direct LiveView dependency and leaves view
code intact. To collect callbacks, add `live_view: true` to the child and
`use VennacorMetrics.LiveView` after `use Phoenix.LiveView` in selected views.
Configure an action allowlist to export known action names separately from
`other`.

The separate scrape socket opens only when the app starts with
`VENNACOR_METRICS_LISTENER=1`. It binds to `127.0.0.1:9568` in any environment
with that setting. Without that variable, `VennacorMetrics.listener_status()` returns `:disabled`.
Start the app with `iex -S mix phx.server` and that variable unset. In IEx,
`VennacorMetrics.render()` shows the HTTP count even with the listener off.
Request a route once and compare its count before and after; a missing series counts as zero.
For a local listener check:

```sh
VENNACOR_METRICS_LISTENER=1 iex -S mix phx.server
```

In IEx, check that `VennacorMetrics.listener_status()` returns
`{:ok, {{127, 0, 0, 1}, 9568}}`. If the port is already occupied, recording
continues. Free it or choose another loopback port in the child options.
With a fresh app, scrape once, request one working route and scrape again.
For the standard home route:

```sh
curl -fsS http://127.0.0.1:9568/metrics | grep 'http_request_duration_seconds_count' || true
curl -fsS http://127.0.0.1:4000/ >/dev/null
curl -fsS http://127.0.0.1:9568/metrics | grep 'http_request_duration_seconds_count'
```

Treat a missing series in the first scrape as zero. The count for that route
should increase by one. Use a route that returns 200 in your app. Set up the app's database first if its endpoint requires it.

For an existing app, commit or back up its application source first. Preserve
custom reporters and handlers. If a reporter already exports HTTP metrics,
review its subscriptions before enabling collection for the same dashboard.
For an existing VennacorMetrics child, merge the options into that child
manually. Use the private listener rather than exposing a scrape through the
public endpoint.

To close the scrape socket, unset `VENNACOR_METRICS_LISTENER` and restart.
To roll back the installer, remove the added child or restore that hunk
from your backup, remove any optional instrumentation you added, and restart.
If nothing else uses the dependency, remove its declaration and unlock it
with `mix deps.unlock vennacor_metrics`.

### Check Phoenix wiring

From a trusted, already compiled Mix project, run `mix vennacor_metrics.doctor`.
Exit 0 means the source shows one supervised Phoenix endpoint, one
`plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]` on it and a
`{VennacorMetrics, http_requests: true}` child (HTTP options also work).
Missing or duplicate wiring and unsupported layouts exit 1. Check custom
supervisors, aliases, generated plugs and dynamic settings by hand. The task
expects a literal application callback in `mix.exs`, the installer’s literal
children list and conventional source paths in a single app. It checks direct
declarations only. It does not evaluate listener settings or verify a scrape.

For live checks, run this **inside the app's existing IEx session with Mix**
from the project root:

```elixir
Mix.Task.rerun("vennacor_metrics.doctor", ["--live"])
```

This repeats the source checks, then checks the default metrics process, its
Phoenix stop handler, other HTTP instances with overlapping endpoint scopes,
and the private listener. A disabled listener is fine. A missing process,
missing handler, occupied port or other listener failure raises `Mix.Error`.
Running `mix vennacor_metrics.doctor --live` in a new shell inspects a new VM
and exits 1 if metrics are absent. It cannot inspect another node or a release.
A bound listener does not prove a scrape works. Use the request check above.

Mix itself loads project code and configuration and can update its build cache.
The doctor never starts the app, sends a request, opens a socket or changes
handlers or files. To roll back, stop invoking it.

## Serving the metrics

`VennacorMetrics.Plug` serves the metrics on one path. In Phoenix, put it in the endpoint, above the
router:

```elixir
plug VennacorMetrics.Plug, path: "/metrics"
```

It needs the `plug` package, which every Phoenix app has. While the library is not running, it
answers with status 503.

`VennacorMetrics.render/0` returns the same text as a string, for example to serve it on another port.

### Private scrape listener

Add `{:bandit, "~> 1.12"}` and `{:plug, "~> 1.16"}` to your app's dependencies
and recompile the library. In your supervision tree, set:

```elixir
{VennacorMetrics, listener: [ip: {127, 0, 0, 1}, port: 9568, path: "/metrics"]}
```

The listener serves this instance over HTTP without involving the Phoenix router.
It accepts literal IP tuples for loopback, RFC 1918 and IPv6 unique-local
addresses. It has no TLS or authentication. Bind to loopback for local-only
access and restrict network access separately when binding to a private
interface. Specify the interface address in a container. Wildcard and public
addresses are rejected.

The default path is `/metrics`. GET serves Prometheus text and HEAD returns an
empty body. Neither counts as an application request. Port `0` asks the OS to
assign a port, which `VennacorMetrics.listener_status/0` returns as
`{:ok, {ip, port}}`. Both status and restart accept an instance name.

Bind and dependency failures leave recording active and return
`{:error, reason}` through status. After fixing a bind failure, call
`VennacorMetrics.restart_listener/0` to retry the same address and port.
Remove the `listener:` setting (or set it to `false`) and restart the metrics
supervisor to close the socket and restore the default `:disabled` status.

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
`erlang_vm_processes`. They do not get your namespace or your default labels. The metrics of the
memory allocators are left out, because they are about 300 KB in each scrape.

```elixir
{VennacorMetrics, namespace: "mailer", vm_metrics: true, metrics: Mailer.Metrics.all()}
```

## An existing registry

Keep one private scrape endpoint. Save a scrape after a known request before
changing it. Check the same counters twice afterwards, with no traffic in
between. Exclude the scrape route from request measurements.

### Sharing a `prometheus` registry

If the app already renders `:prometheus_text_format.format(:default)`, keep
that handler and add this child after the app registers its metrics. Substitute
the registry name if the app uses another one.

```elixir
{VennacorMetrics,
 registry: :default,
 vm_metrics: true,
 metrics: [VennacorMetrics.Definition.counter(:jobs_total, "Jobs")]}
```

After `VennacorMetrics.inc(:jobs_total)`, the original handler includes
`jobs_total 1`. `VennacorMetrics.render()` reads the same registry. Use either
render once. Existing VM collectors stay in place and the child adds missing
ones. Check for one sample named exactly `erlang_vm_processes`.

Compare exported names including namespaces. A histogram named `wait` also
owns `wait_bucket`, `wait_count` and `wait_sum`. A summary owns the last two.
An existing `wait_count` blocks a new histogram named `wait`, and vice versa,
even with different labels. Startup fails on a conflict with a visible family.
Keep those names free later too. If another collector takes one while the
child restarts, the failure reaches the supervisor. To roll back, stop adding
observations and remove the child. The original handler still serves the
app's counters and collectors.

### A separate TelemetryMetricsPrometheus.Core reporter

Core keeps its own tables. Keep the existing Core child and its definitions.
Add the child above **without** `registry:` or `vm_metrics:` when Core already
reports VM metrics. This gives the new metrics their own registry. The
`:default` registry can already contain VM collectors even with `vm_metrics`
off. If Core measures HTTP, leave `http_requests` off and avoid registering
the same Telemetry events again. Different names can still count one request
twice.

In the existing handler, take one snapshot from each reporter. The
[executable example](https://github.com/vennacor/elixir-metrics/blob/main/test/fixtures/core_coexistence.exs)
defines `Scrape` for its specific metrics. Run it from the checkout with
`elixir test/fixtures/core_coexistence.exs`. Only the example installs Core.

```elixir
legacy = TelemetryMetricsPrometheus.Core.scrape()
case Scrape.combine(legacy, VennacorMetrics.render(), core_definitions) do
  {:ok, body, _samples} -> body
  :conflict -> legacy
end
```

Reserve Core's exported names before enabling the combined response, including
definitions that have yet to receive an event. Check both snapshots on every
scrape. Reject overlapping families and their suffixes, repeated HELP or TYPE
lines and duplicate samples with the same labels in any order. On conflict,
report it and serve Core alone until you rename the new metric. The example
accepts only its simple labels and nonnegative decimal values, Core counters,
distributions and last values. Use a Prometheus text parser for other inputs.
Keep scrapes serial and skip a second listener or Plug.

Use separate children under a `:one_for_one` supervisor and `start_async: false`
on Core so handlers are ready before the next event. A graceful Core restart
resets its counters. One new request should count once and `jobs_total` should
keep its value. Restarting only VennacorMetrics resets `jobs_total` and leaves
Core counters intact. A forced kill can leave Core 1.2.1 handlers attached and
double-count events after restart. Restart the VM in that case. To roll back,
restore the Core-only handler before removing the new child. Core retains its
observations while it stays running. A VM restart resets both sets of local
counters.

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

Give names without the namespace. The names of telemetry definitions have none. All but the last also
take `labels`, with any of the metric's own labels. Without them, every series counts. An assertion
about a metric or label that does not exist fails.

The fake catches the test process, its tasks, and processes such as a `GenServer` that it starts, also
with `start_supervised`. So tests with a fake can run at the same time. It does not catch a process
that your app started, one made with a bare `spawn`, or one such as a GenServer that a task of
your app's own `Task.Supervisor` starts. For those, use `fake(global: true)`, which
catches every process that has no fake of its own. Only one global fake can be active, so such a test
cannot be `async`.

What a fake catches changes no real metric, and `render/0` does not show it. A mistake that cannot
raise, such as one in `time` when the function itself fails, fails the test at its end.

## Demo

[`demo/`](https://github.com/vennacor/elixir-metrics/blob/7e3421a0be46a13b1f196eb8b30ac6a7cbb6f0e2/demo/README.md) is a Django shop and an Elixir worker that add up one counter through Redis.

## License

MIT. See the `LICENSE` file.

## Grafana dashboard and Prometheus alerts

Use the [dashboard](https://github.com/vennacor/elixir-metrics/blob/7e3421a0be46a13b1f196eb8b30ac6a7cbb6f0e2/monitoring/dashboard.json) and [rules](https://github.com/vennacor/elixir-metrics/blob/7e3421a0be46a13b1f196eb8b30ac6a7cbb6f0e2/monitoring/rules.yml)
from this repository. These query local metrics and need no Redis. They are
separate from the Hex package. For example, start the library with the following settings.

```elixir
{VennacorMetrics, namespace: "shop", http_requests: true, vm_metrics: true,
 diagnostics: true, queue_sizes: [queues: [:mail]]}
```

Enable LiveView, Ecto and Req as described above for their panels. Scrape each
pod once. Give each target an **app** matching its nonempty metric namespace
and an **environment**, including targets exporting VM metrics. For example,
add these entries to Prometheus and copy the rules beside its configuration.

```yaml
rule_files: [rules.yml]
scrape_configs:
  - job_name: web
    scrape_interval: 15s
    static_configs:
      - targets: ["web-a:4000", "web-b:4000"]
        labels: {app: shop, environment: test}
```

Use one namespace per target, one deployment per app/environment pair and
one database per Oban connection name in that deployment. Use the same
queue list and histogram buckets across replicas. Rules match metric suffixes,
so reserve these suffixes on labeled targets. Keep Prometheus's default
`honor_labels: false` so conflicting exporter labels become `exported_app`
or `exported_environment`. Keep the default unique job and instance labels.

For absence alerts, add a rule like this to the group's rules for **each**
enabled scheduled collector or VM, independently of the targets being up.

```yaml
- record: elixir_collector_enabled
  expr: vector(1)
  labels: {app: shop, environment: test, gauge: "queue_sizes:oban"}
```

Use the exact diagnostic gauge name for a scheduled sampler. Reserve `vm`
for VM process metrics. Omit disabled integrations. Reload Prometheus, import
the JSON in Grafana and select a Prometheus source, namespace and environment.
Use the recording rules and dashboard together. Missing series leave gaps.
The mean divides total duration rate by total request rate. The p95 combines
buckets by upper bound. The database panel counts queries across instrumented
scopes, which can overlap.

Tune these examples in the rules file. Each condition must hold for two minutes.

- **ElixirHighErrorRatio** fires above 5% HTTP 5xx at one request/s or more
  over two minutes. Inspect route and status labels and recent releases.
  This measures response status, excluding failures without a recorded status.
- **ElixirQueueWait** fires above 300 seconds for the oldest pending job.
  Check paused queues and worker capacity. Depth and age use one newest
  complete snapshot per connection across jobs, including empty snapshots.
  Both update together at each 15-second rule evaluation.
  Either target can win a tie. Keep clocks synchronized. At 60 seconds old
  a snapshot expires, even if the last scrape still reports success.
- **ElixirCollectorMissing** fires when no replica has a success newer than
  60 seconds or an inventoried VM series disappears from Prometheus. Check
  target health, diagnostics and collection failures. Allow for scrape and
  evaluation delays and Prometheus lookback on vanished series. Adjust both
  freshness comparisons for slower schedules. One working replica masks a
  failed peer. Event-driven metrics may be absent until traffic arrives.

To roll back, remove the dashboard, rule file entry and inventory rules,
reload Prometheus and undo any scrape labels and library options added for it.

### Verify the bundle

Run these checks from the repository root with promtool 3.5.0, Python 3 and PyYAML.

```sh
cd monitoring
promtool check rules rules.yml
promtool test rules test.yml
python3 panels.py > panels.generated.yml
promtool test rules panels.generated.yml
rm panels.generated.yml
```

The second suite evaluates the JSON queries with the same fixture. At 105s
the two pods have one request taking 1s and nine taking 0.1s, giving a mean
of 0.19s. The newer empty queue wins. At 165s its depth and age are unknown.

Check the import from that directory with Docker, curl and jq.

```sh
(
  set -eu
  id=$(docker run -d --rm -p 127.0.0.1::3000 grafana/grafana:12.2.1)
  trap 'docker rm -fv "$id" >/dev/null' EXIT
  url=http://$(docker port "$id" 3000)/api
  curl -fsS --retry 20 --retry-all-errors --retry-delay 1 "$url/health"
  jq '{dashboard: .}' dashboard.json | curl -fsS -u admin:admin \
    -H 'Content-Type: application/json' -d @- "$url/dashboards/db"
  curl -fsS -u admin:admin "$url/dashboards/uid/elixir-metrics" |
    jq -e '.dashboard.panels | length == 12'
)
```

## Publishing 0.1.0

Version 0.1.0 is published on [Hex](https://hex.pm/packages/vennacor_metrics/0.1.0/)
with [versioned documentation](https://hexdocs.pm/vennacor_metrics/0.1.0/).
The following records the release procedure and verification for 0.1.0; later
releases need their own version and validation. The published archive SHA-256 is
`22db0456dd1f329db073d92ec1db9c5148fb0fd1596cdf1134b76137290e47db`.

1. From a clean checkout of the merged commit, confirm the version is unused
   on Hex and the tag is free. If taken, prepare the next unused patch and
   repeat validation. Check both CI pairs and all service jobs.
2. With Elixir 1.20.4, OTP 29.1.2 and Hex 2.8.0 in the default dev environment,
   run `mix deps.get --check-locked`, `mix docs --warnings-as-errors`,
   `mix hex.publish --dry-run --yes`, `mix hex.build` and
   `sha256sum vennacor_metrics-0.1.0.tar`. Compare with the reviewed digest.
   Stop on any difference. The dry run does not verify publish rights.
3. Obtain separate explicit owner approval to tag and publish publicly,
   naming the commit, version, SHA-256 and publishing account. Merging
   alone gives no permission. Only then run `git tag -a v0.1.0 -m '0.1.0'`,
   `git push origin refs/tags/v0.1.0` and `mix hex.publish` from that
   unchanged checkout. Check the owner, files and dependencies at the prompt.
4. Check `mix hex.info vennacor_metrics 0.1.0` and the
   [versioned docs](https://hexdocs.pm/vennacor_metrics/0.1.0/).
   In an empty directory run `mix hex.package fetch vennacor_metrics 0.1.0`
   and compare the tarball SHA-256 again. Install `{:vennacor_metrics, "0.1.0"}`
   in fresh minimal and Phoenix apps, check the Hex lock entry, record and
   scrape a counter and repeat the HTTP check before announcing availability.
