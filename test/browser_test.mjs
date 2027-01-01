import { test, beforeEach } from "node:test"
import assert from "node:assert/strict"
import { browserMetrics } from "../priv/static/browser.mjs"

let time, sent
const options = { enabled: true, pages: ["home", "list"], url: "/timings", csrfToken: "test" }

beforeEach(() => {
  time = 0
  sent = []
  globalThis.document = Object.assign(new EventTarget(), { visibilityState: "visible" })
  globalThis.performance = { now: () => time }
  globalThis.fetch = async (_, request) => sent.push(request.body)
})

test("a failed join does not restart navigation and only a ready render completes it", () => {
  const visit = browserMetrics(options).start("home")
  time = 10
  const finish = visit.attempt("join")
  finish("failure")
  finish("failure")
  visit.attempt("join")("success")
  assert.deepEqual(sent, ["home\njoin\nfailure", "home\nfirst_failure", "home\njoin\nsuccess"])
  time = 80
  visit.ready()
  visit.ready()
  assert.deepEqual(sent.slice(3), ["home\nready\n80"])
})

test("attempts on the current page can finish or start after readiness", () => {
  const page = browserMetrics(options).start("home")
  const joined = page.attempt("join")
  page.ready()
  joined("success")
  joined("success")
  page.attempt("join")("failure")
  const stale = page.attempt("join")
  const outage = page.disconnect()
  stale("failure")
  outage.attempt("reconnect")("failure")
  assert.deepEqual(sent, [
    "home\nready\n0", "home\njoin\nsuccess", "home\njoin\nfailure",
    "home\ndisconnect", "home\nreconnect\nfailure", "home\nfirst_failure",
  ])
})

test("each outage keeps its original start and ignores older callbacks", () => {
  const page = browserMetrics(options).start("home")
  page.ready()
  time = 10
  const outage = page.disconnect()
  const late = outage.attempt("reconnect")
  time = 20
  outage.attempt("reconnect")("failure")
  outage.disconnect().attempt("reconnect")("failure")
  outage.ready()
  outage.attempt("reconnect")("success")
  assert.deepEqual(sent, [
    "home\nready\n0", "home\ndisconnect", "home\nreconnect\nfailure", "home\nfirst_failure",
    "home\nreconnect\nfailure", "home\nreconnect\nsuccess",
  ])
  time = 90
  outage.ready()
  outage.ready()
  const next = outage.disconnect()
  late("success")
  outage.ready()
  next.ready()
  assert.deepEqual(sent.slice(6), ["home\nrecovery\n80", "home\ndisconnect"])
  next.attempt("reconnect")("success")
  time = 100
  const again = next.disconnect()
  next.ready()
  again.ready()
  again.attempt("reconnect")("success")
  again.ready()
  assert.deepEqual(sent.slice(8), ["home\nreconnect\nsuccess", "home\nreconnect\nsuccess", "home\nrecovery\n10"])
})

test("replacement abandons once and late completions cannot finish another visit", () => {
  const reporter = browserMetrics(options)
  const a = reporter.start("home")
  const late = a.attempt("join")
  const b = reporter.start("list")
  late("success")
  a.ready()
  b.ready()
  assert.deepEqual(sent, ["home\nabandoned", "list\nready\n0"])
})

test("a visible outage after a tab switch still belongs to the ready page", () => {
  let page = browserMetrics(options).start("home")
  page.ready()
  const late = page.attempt("join")
  document.visibilityState = "hidden"
  document.dispatchEvent(new Event("visibilitychange"))
  page = page.disconnect()
  page.attempt("join")("failure")
  document.visibilityState = "visible"
  document.dispatchEvent(new Event("visibilitychange"))
  late("success")
  time = 1000
  const outage = page.disconnect()
  outage.attempt("reconnect")("failure")
  outage.attempt("reconnect")("success")
  time = 3000
  outage.ready()
  assert.deepEqual(sent, [
    "home\nready\n0", "home\ndisconnect", "home\nreconnect\nfailure",
    "home\nfirst_failure", "home\nreconnect\nsuccess", "home\nrecovery\n2000",
  ])
})

test("hide terminates both pending timers even before the visibility listener runs", () => {
  const reporter = browserMetrics(options)
  const page = reporter.start("home")
  document.visibilityState = "hidden"
  page.ready()
  document.dispatchEvent(new Event("visibilitychange"))
  const hidden = reporter.start("home")
  document.visibilityState = "visible"
  hidden.ready()
  page.ready()
  const visit = reporter.start("list")
  visit.ready()
  const outage = visit.disconnect()
  document.visibilityState = "hidden"
  document.dispatchEvent(new Event("visibilitychange"))
  document.visibilityState = "visible"
  outage.ready()
  assert.deepEqual(sent, ["home\nabandoned", "list\nready\n0", "list\ndisconnect", "list\nabandoned"])
})

for (const kind of ["join", "reconnect"]) {
  test(`hiding during ${kind} leaves later visible outages measurable`, () => {
    let page = browserMetrics(options).start("home")
    if (kind === "reconnect") {
      page.ready()
      page = page.disconnect()
    }
    const late = page.attempt(kind)
    sent = []
    document.visibilityState = "hidden"
    document.dispatchEvent(new Event("visibilitychange"))
    page = page.disconnect()
    page.ready()
    time = 5000
    document.visibilityState = "visible"
    document.dispatchEvent(new Event("visibilitychange"))
    late("success")
    page = page.disconnect()
    page.attempt(kind)("success")
    page.ready()
    const outage = page.disconnect()
    outage.attempt("reconnect")("success")
    time = 6000
    outage.ready()
    assert.deepEqual(sent, [
      "home\nabandoned", `home\n${kind}\nsuccess`, "home\ndisconnect",
      "home\nreconnect\nsuccess", "home\nrecovery\n1000",
    ])
  })
}

test("opt-out, synthetic traffic, unknown pages and unavailable clocks are silent", () => {
  for (const opts of [{}, { ...options, enabled: false }, { ...options, synthetic: true }]) {
    browserMetrics(opts).start("home").ready()
  }
  const reporter = browserMetrics(options)
  reporter.start("/private").ready()
  const page = reporter.start("home")
  globalThis.performance = undefined
  page.ready()
  reporter.start("home").ready()
  globalThis.performance = { now() { throw Error() } }
  reporter.start("home").ready()
  globalThis.performance = { now: () => time }
  const last = reporter.start("list")
  reporter.stop()
  last.ready()
  reporter.start("list").ready()
  assert.deepEqual(sent, [])
})

test("duration is checked before rounding and transport errors stay local", () => {
  const reporter = browserMetrics(options)
  for (const duration of [-1, NaN, Infinity, 900000.1, 900000]) {
    time = 0
    const page = reporter.start("home")
    time = duration
    page.ready()
  }
  assert.deepEqual(sent, ["home\nready\n900000"])
  globalThis.fetch = () => { throw Error() }
  reporter.start("home").ready()
  globalThis.fetch = async () => { throw Error() }
  reporter.start("home").ready()
})
