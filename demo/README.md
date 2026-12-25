# Demo

A small shop in two languages that counts into the same metrics:

- `web/` is a Django app with [django-metrics](https://pypi.org/project/django-metrics/). Each
  order it takes goes on a Redis list as a mail job.
- `worker/` is an Elixir app with this library. It takes the jobs, pretends to send the mail and
  counts the result.

Django and the worker both write `shop_jobs_total` to Redis, so Django's one `/metrics` page has the
totals of both. There are two Redis servers: `redis` holds the metrics and `queue` holds the jobs, so
the worker keeps working while the metrics Redis is down.

## Run it

You need Docker with Compose. From the root of the repository:

```bash
docker compose -f demo/docker-compose.yml up -d --build --wait
curl -X POST "http://127.0.0.1:8000/orders"
curl -X POST "http://127.0.0.1:8000/orders?fail=1"
```

Stop it with `docker compose -f demo/docker-compose.yml down -v`. If port 8000 or 9100 is taken,
set `WEB_PORT` or `WORKER_PORT`.

## What to look at

The shared totals, served by Django:

```bash
curl -s http://127.0.0.1:8000/metrics | grep -E 'shop_(jobs_total|job_seconds)'
```

`result="queued"` is counted by Django, `done` and `failed` by the worker. The worker also records
how long each job took in `shop_job_seconds`, which Django never defines.

The worker's own metrics, which are not shared (busy or not, mail time and the Erlang VM):

```bash
curl -s http://127.0.0.1:9100/metrics
```

In `worker/lib/worker/`, `metrics.ex` has the settings and definitions, `jobs.ex` the job loop,
`web.ex` the `/metrics` port, and `application.ex` the supervision tree with the library first.
`worker/test/worker_test.exs` tests a job with the library's fake.

The namespace, the prefix and the default label are set in both `web/shop.py` and `metrics.ex`. They
must be the same, or the two apps do not add up.

## Check it

You also need Python 3. It needs a fresh stack:

```bash
docker compose -f demo/docker-compose.yml up -d --build --wait
python3 demo/check.py
docker compose -f demo/docker-compose.yml down -v
```

The check takes about half a minute and tests four things:

- Orders placed in Django show up as `queued`, and as `done` or `failed` from the worker.
- It stops `redis` for ten seconds and puts 50 jobs straight into `queue`. The worker finishes them
  all while `redis` is stopped. After `redis` is back, the totals are exactly the earlier ones plus
  those 50.
- Three times it ends the worker with SIGTERM right after some jobs. The worker sends what it has not
  sent yet before it exits with code 0, so no count is lost.
- It ends the worker once more while hundreds of jobs are waiting. The worker finishes the job it is
  doing, and every job it took from the queue is counted.

The check stops `redis` when the worker has nothing left to send. A connection that breaks during a
send can lose that group of counts, and the library's own tests cover that.
