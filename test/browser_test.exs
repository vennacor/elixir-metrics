defmodule VennacorMetrics.BrowserTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Plug.CSRFProtection
  alias VennacorMetrics.{BrowserPlug, Instances}

  setup do
    instance = Instances.start(browser: ["home"])
    %{instance: instance}
  end

  defp post(instance, body) do
    BrowserPlug.call(conn(:post, "/timings", body), BrowserPlug.init(instance: instance))
  end

  defp route(%{method: "POST", request_path: "/timings"} = conn, instance) do
    conn = CSRFProtection.call(conn, CSRFProtection.init([]))

    if get_session(conn, :signed_in) && get_session(conn, :consent) do
      BrowserPlug.call(conn, BrowserPlug.init(instance: instance))
    else
      send_resp(conn, 403, "")
    end
  end

  test "the host sends one ready report through its protected route", %{instance: instance} do
    token = CSRFProtection.get_csrf_token()

    session = %{
      "_csrf_token" => CSRFProtection.dump_state(),
      "signed_in" => true,
      "consent" => true
    }

    script = """
    const { browserMetrics } = await import(process.env.BROWSER_MODULE)
    globalThis.document = Object.assign(new EventTarget(), { visibilityState: "visible" })
    let time = 20
    globalThis.performance = { now: () => time }
    globalThis.fetch = async (url, request) => console.log(JSON.stringify({url, ...request}))
    const reporter = browserMetrics({
      enabled: true, pages: ["home"], url: "/timings", csrfToken: process.env.CSRF
    })
    const visit = reporter.start("home")
    time = 270
    visit.ready()
    visit.ready()
    """

    path = System.get_env("BROWSER_MODULE", "./priv/static/browser.mjs")

    {json, 0} =
      System.cmd("node", ["--input-type=module", "-e", script],
        env: [{"BROWSER_MODULE", path}, {"CSRF", token}]
      )

    %{
      "method" => "POST",
      "url" => url,
      "headers" => headers,
      "body" => body,
      "mode" => "same-origin",
      "referrerPolicy" => "no-referrer"
    } = Jason.decode!(json)

    request =
      Enum.reduce(headers, conn(:post, url, body), fn {k, v}, conn ->
        put_req_header(conn, k, v)
      end)

    before = VennacorMetrics.render(instance)

    for key <- ["signed_in", "consent"] do
      assert route(init_test_session(request, Map.delete(session, key)), instance).status == 403
    end

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      request
      |> delete_req_header("x-csrf-token")
      |> init_test_session(session)
      |> route(instance)
    end

    assert VennacorMetrics.render(instance) == before
    assert route(init_test_session(request, session), instance).status == 204
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(browser_ready_seconds_count{page="home"} 1\n)
    assert text =~ ~s(browser_ready_seconds_sum{page="home"} 0.25\n)

    for line <- String.split(text, "\n"), String.starts_with?(line, "browser_") do
      assert String.starts_with?(line, "browser_ready_seconds_")
    end
  end

  test "only configured pages, events, attempts and bounded durations are admitted", %{
    instance: instance
  } do
    before = VennacorMetrics.render(instance)

    for body <- [
          "",
          "other\nready\n10",
          "home\nunknown",
          "home\njoin\nother",
          "home\nother\nfailure",
          "home\nready\n1\ntag",
          "home\nready\n-1",
          "home\nready\nNaN",
          "home\nready\nInfinity",
          "home\nready\n900001",
          "home\nrecovery\n901000",
          "home\nready\n1.2",
          "home\nready\n1\n",
          <<255>>
        ] do
      assert post(instance, body).status == 400
    end

    assert post(instance, String.duplicate("x", 129)).status == 413
    assert VennacorMetrics.render(instance) == before

    for body <- [
          "home\nready\n0",
          "home\nrecovery\n900000",
          "home\njoin\nfailure",
          "home\nreconnect\nsuccess",
          "home\nfirst_failure",
          "home\ndisconnect",
          "home\nabandoned"
        ] do
      assert post(instance, body).status == 204
    end

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(browser_ready_seconds_count{page="home"} 1\n)
    assert text =~ ~s(browser_recovery_seconds_sum{page="home"} 900)

    assert text =~
             ~s(browser_transport_attempts_total{page="home",kind="join",outcome="failure"} 1)

    assert text =~
             ~s(browser_transport_attempts_total{page="home",kind="reconnect",outcome="success"} 1)

    for event <- ~w(first_failure disconnect abandoned) do
      assert text =~ ~s(browser_events_total{page="home",event="#{event}"} 1)
    end

    for timer <- ~w(ready recovery) do
      assert VennacorMetrics.Instance.config(instance).metrics["browser_#{timer}_seconds"].buckets ==
               [0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300, 900]
    end
  end

  test "off by default and unavailable instances leave the host running" do
    instance = Instances.start([])
    assert post(instance, "home\nready\n1").status == 404
    refute VennacorMetrics.render(instance) =~ "browser_"
    assert post(:absent, "home\nready\n1").status == 503
    assert BrowserPlug.call(conn(:get, "/timings"), instance).status == 405

    for pages <- [true, [""], ["/path"], [String.duplicate("a", 65)]] do
      assert {:error, _} = VennacorMetrics.Settings.check([browser: pages], instance)
    end
  end
end
