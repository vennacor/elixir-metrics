defmodule VennacorMetrics.PlugTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test
  import VennacorMetrics.Definition

  alias VennacorMetrics.Instances

  @moduletag :capture_log

  setup do
    instance = Instances.start(metrics: [counter(:hits_total, "Hits")])
    VennacorMetrics.record(instance, :inc, :hits_total, 2, [])
    %{instance: instance}
  end

  defp call(conn, instance, options \\ []) do
    options = VennacorMetrics.Plug.init([instance: instance] ++ options)
    VennacorMetrics.Plug.call(conn, options)
  end

  test "answers GET", %{instance: instance} do
    conn = call(conn(:get, "/metrics?a=b"), instance)

    assert conn.status == 200
    assert conn.halted
    assert conn.resp_body == VennacorMetrics.render(instance)
    assert conn.resp_body =~ "hits_total 2\n"
    assert get_resp_header(conn, "content-type") == ["text/plain; version=0.0.4; charset=utf-8"]
    assert conn.private.vennacor_metrics_scrape
  end

  test "answers HEAD without a body", %{instance: instance} do
    conn = call(conn(:head, "/metrics"), instance)

    assert conn.status == 200
    assert conn.halted
    assert conn.resp_body == ""
    assert conn.private.vennacor_metrics_scrape
  end

  test "passes everything else", %{instance: instance} do
    for conn <- [
          conn(:post, "/metrics"),
          conn(:get, "/"),
          conn(:get, "/metric"),
          conn(:get, "/metrics/more"),
          conn(:get, "/more/metrics")
        ] do
      assert call(conn, instance) == conn
    end
  end

  test "answers on the path it is given", %{instance: instance} do
    assert call(conn(:get, "/internal/metrics"), instance, path: "/internal/metrics").halted
    refute call(conn(:get, "/metrics"), instance, path: "/internal/metrics").halted
  end

  test "answers with a trailing slash too", %{instance: instance} do
    conn = call(conn(:get, "/metrics/"), instance)

    assert conn.status == 200
    assert conn.halted
  end

  test "takes the path after the script name", %{instance: instance} do
    forwarded = %{conn(:get, "/in/metrics") | script_name: ["in"], path_info: ["metrics"]}

    assert call(forwarded, instance).status == 200
    refute call(forwarded, instance, path: "/in/metrics").halted
  end

  test "answers 503 while the library is not running" do
    conn = call(conn(:get, "/metrics"), :plug_test_not_running)

    assert conn.status == 503
    assert conn.halted
    assert conn.resp_body == ""
  end

  test "uses the library's own instance and path by default" do
    assert VennacorMetrics.Plug.init([]) == VennacorMetrics.Plug.init(path: "/metrics")
  end
end
