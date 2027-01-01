const idle = {
  ready() {},
  attempt: () => () => {},
  disconnect: () => idle,
}

function now() {
  try {
    return performance.now()
  } catch {
    return NaN
  }
}

export function browserMetrics({ enabled = false, synthetic = false, pages, url, csrfToken } = {}) {
  const off = { start: () => idle, stop() {} }
  if (enabled !== true || synthetic || !Array.isArray(pages) || !globalThis.document?.addEventListener) return off

  let current
  let visibilityEpoch = 0
  let stopped = false

  async function send(page, ...fields) {
    try {
      await fetch(url, {
        method: "POST", mode: "same-origin", redirect: "error", keepalive: true,
        referrerPolicy: "no-referrer", headers: { "x-csrf-token": csrfToken },
        body: [page, ...fields].join("\n"),
      })
    } catch {}
  }

  function abandon() {
    if (current?.phase !== "pending") return
    current.phase = "abandoned"
    send(current.page, "abandoned")
  }

  function visible() {
    if (document.visibilityState === "visible") return true
    visibilityEpoch++
    abandon()
    return false
  }

  function interval(page, timer, start, failed = false) {
    if (!Number.isFinite(start)) return idle
    const state = current = { page, phase: "pending" }
    let connected = timer === "ready"
    const active = () => current === state && visible()

    const handle = {
      ready() {
        if (!active() || state.phase === "ready") return
        if (state.phase === "abandoned") {
          state.phase = "ready"
          return
        }
        if (!connected) return
        state.phase = "ready"
        const elapsed = now() - start
        if (elapsed >= 0 && elapsed <= 900000) send(page, timer, Math.round(elapsed))
      },

      attempt(kind) {
        if (!active() || !["join", "reconnect"].includes(kind)) return () => {}
        const epoch = visibilityEpoch
        let done = false
        return outcome => {
          if (done || !active() || epoch !== visibilityEpoch) return
          if (!["success", "failure"].includes(outcome)) return
          done = true
          send(page, kind, outcome)
          if (state.phase === "pending" && outcome === "failure" && !failed) {
            failed = true
            send(page, "first_failure")
          }
          if (kind === "reconnect" && outcome === "success") connected = true
        }
      },

      disconnect() {
        if (current !== state) return idle
        if (!visible() || state.phase === "abandoned") return handle
        if (state.phase === "pending") {
          if (timer === "ready" || !connected) return handle
          return interval(page, timer, start, failed)
        }
        const time = now()
        if (!Number.isFinite(time)) return idle
        send(page, "disconnect")
        return interval(page, "recovery", time)
      },
    }
    return handle
  }

  document.addEventListener("visibilitychange", visible)
  return {
    start(page) {
      abandon()
      current = undefined
      if (stopped || !visible() || !pages.includes(page) || typeof page !== "string" ||
          !/^[a-zA-Z0-9_-]{1,64}$/.test(page)) return idle
      return interval(page, "ready", now())
    },
    stop() {
      stopped = true
      current = undefined
      document.removeEventListener("visibilitychange", visible)
    },
  }
}
