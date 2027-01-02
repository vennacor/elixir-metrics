defmodule VennacorMetrics.PlugTest do
  use ExUnit.Case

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

  test "private listeners serve only their own registry and path", %{instance: disabled} do
    assert VennacorMetrics.listener_status(disabled) == :disabled
    baseline = handler_ids()
    on_exit(fn -> assert handler_ids() == baseline end)

    first = listener(2, [path: "/private/metrics"], http_requests: true)
    second = listener(5)
    assert {:ok, {{127, 0, 0, 1}, first_port}} = VennacorMetrics.listener_status(first)
    assert {:ok, {{127, 0, 0, 1}, second_port}} = VennacorMetrics.listener_status(second)
    assert first_port > 0 and second_port > 0 and first_port != second_port
    assert MapSet.member?(handler_ids(), {VennacorMetrics, first, :http_requests})

    assert {200, text} = unobserved_request(first, first_port, "GET", "/private/metrics")
    assert text == VennacorMetrics.render(first)
    assert text =~ "hits_total 2\n"
    assert {200, text} = unobserved_request(first, second_port, "GET", "/metrics")
    assert text == VennacorMetrics.render(second)
    assert text =~ "hits_total 5\n"
    assert {200, ""} = unobserved_request(first, first_port, "HEAD", "/private/metrics")
    assert {404, ""} = unobserved_request(first, first_port, "POST", "/private/metrics")
    assert {404, ""} = unobserved_request(first, first_port, "GET", "/metrics")

    assert duration_count(first) == 0
    conn = %{Plug.Test.conn(:get, "/application") | status: 200}
    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
    assert duration_count(first) == 0
    :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
    assert duration_count(first) == 1

    :ok = Supervisor.terminate_child(first, VennacorMetrics.Instance)
    assert {503, ""} = request(first_port, "GET", "/private/metrics")
  end

  test "status tracks a suspended listener and its replacement socket" do
    instance = listener(1)
    ip = {127, 0, 0, 1}
    assert {:ok, {^ip, old_port}} = VennacorMetrics.listener_status(instance)

    {_, owner, _, _} =
      List.keyfind(Supervisor.which_children(instance), VennacorMetrics.Listener, 0)

    {^instance, _, {:ok, server}} = :sys.get_state(owner)
    old_socket = listener_socket(server)
    assert {:ok, {^ip, ^old_port}} = :inet.sockname(old_socket)
    monitor = :inet.monitor(old_socket)

    :ok = ThousandIsland.suspend(server)
    assert {:error, :server_unavailable} = VennacorMetrics.listener_status(instance)
    assert_receive {:DOWN, ^monitor, _, ^old_socket, _}

    :ok = ThousandIsland.resume(server)
    new_socket = listener_socket(server)
    refute new_socket == old_socket
    assert {:ok, {^ip, new_port}} = :inet.sockname(new_socket)
    assert {:ok, {^ip, ^new_port}} = VennacorMetrics.listener_status(instance)
    assert {200, text} = request(new_port, "GET", "/metrics")
    assert text =~ "hits_total 1\n"
  end

  defp listener_socket(server) do
    listener = ThousandIsland.Server.listener_pid(server)
    {socket, _span} = ThousandIsland.Listener.acceptor_info(listener, 1)
    socket
  end

  test "an occupied port only retries on explicit listener restart" do
    ip = {127, 0, 0, 1}
    {:ok, socket} = :gen_tcp.listen(0, ip: ip, reuseaddr: true)
    {:ok, {^ip, port}} = :inet.sockname(socket)

    try do
      instance = listener(3, port: port)
      assert {:error, :eaddrinuse} = VennacorMetrics.listener_status(instance)
      assert VennacorMetrics.render(instance) =~ "hits_total 3\n"
      :ok = :gen_tcp.close(socket)

      :ok = Supervisor.terminate_child(instance, VennacorMetrics.Instance)
      assert {:ok, _} = Supervisor.restart_child(instance, VennacorMetrics.Instance)
      assert {:error, :eaddrinuse} = VennacorMetrics.listener_status(instance)
      VennacorMetrics.record(instance, :inc, :hits_total, 7, [])

      assert {:ok, {^ip, ^port}} = VennacorMetrics.restart_listener(instance)
      assert {:ok, {^ip, ^port}} = VennacorMetrics.restart_listener(instance)
      assert {200, text} = request(port, "GET", "/metrics")
      assert text =~ "hits_total 7\n"

      stop_supervised!(instance)
      assert {:ok, released} = :gen_tcp.listen(port, ip: ip, reuseaddr: true)
      :ok = :gen_tcp.close(released)
    after
      :gen_tcp.close(socket)
    end
  end

  test "replacement supervisor waits for its old listener to release the port" do
    ip = {127, 0, 0, 1}
    {:ok, socket} = :gen_tcp.listen(0, ip: ip, reuseaddr: true)
    {:ok, {^ip, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)

    instance = listener(4, port: port)
    assert {:ok, {^ip, ^port}} = VennacorMetrics.listener_status(instance)
    old = Process.whereis(instance)
    ended = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ended, :process, ^old, :killed}

    assert {:ok, {^ip, ^port}} = wait_for_listener(instance, old, 200)
    assert Process.whereis(instance) != old
    assert {200, text} = request(port, "GET", "/metrics")
    assert text =~ "hits_total 0\n"
  end

  defp wait_for_listener(instance, old, attempts) do
    with pid when is_pid(pid) and pid != old <- Process.whereis(instance),
         {:ok, _} = status <- VennacorMetrics.listener_status(instance),
         %{} <- VennacorMetrics.Instance.config(instance) do
      status
    else
      _ when attempts > 0 ->
        Process.sleep(5)
        wait_for_listener(instance, old, attempts - 1)

      _ ->
        VennacorMetrics.listener_status(instance)
    end
  end

  test "invalid listener addresses leave recording active" do
    for ip <- [{0, 0, 0, 0}, {8, 8, 8, 8}, {0, 0, 0, 0, 0, 0, 0, 0}] do
      instance = listener(1, ip: ip)
      assert {:error, :invalid_options} = VennacorMetrics.listener_status(instance)
      assert VennacorMetrics.render(instance) =~ "hits_total 1\n"
    end
  end

  test "private address boundaries require well-formed literal tuples" do
    alias VennacorMetrics.Listener

    for ip <- [
          {127, 255, 255, 255},
          {10, 0, 0, 0},
          {172, 16, 0, 0},
          {172, 31, 255, 255},
          {192, 168, 0, 0},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0xFC00, 0, 0, 0, 0, 0, 0, 0},
          {0xFDFF, 0, 0, 0, 0, 0, 0, 0}
        ],
        do: assert(Listener.private_address?(ip), inspect(ip))

    for ip <- [
          {127, 0, 0, 256},
          {172, 15, 255, 255},
          {172, 32, 0, 0},
          {192, 169, 0, 0},
          {0xFE00, 0, 0, 0, 0, 0, 0, 0},
          {0xFC00, -1, 0, 0, 0, 0, 0, 0},
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
          "localhost"
        ],
        do: refute(Listener.private_address?(ip), inspect(ip))
  end

  defp listener(count, options \\ [], metrics_options \\ []) do
    options = Keyword.merge([ip: {127, 0, 0, 1}, port: 0], options)

    instance =
      Instances.start(
        [metrics: [counter(:hits_total, "Hits")], listener: options] ++ metrics_options
      )

    VennacorMetrics.record(instance, :inc, :hits_total, count, [])
    instance
  end

  defp handler_ids do
    MapSet.new(:telemetry.list_handlers([]), & &1.id)
  end

  defp duration_count(instance) do
    ~r/^http_request_duration_seconds_count\{.*\} (\d+)$/m
    |> Regex.scan(VennacorMetrics.render(instance), capture: :all_but_first)
    |> Enum.reduce(0, fn [count], total -> total + String.to_integer(count) end)
  end

  defp unobserved_request(instance, port, method, path) do
    before = duration_count(instance)
    response = request(port, method, path)
    assert duration_count(instance) == before
    response
  end

  defp request(port, method, path) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      :ok =
        :gen_tcp.send(
          socket,
          "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        )

      [headers, body] = socket_response(socket, []) |> String.split("\r\n\r\n", parts: 2)
      ["HTTP/1.1", status | _] = String.split(headers, " ", parts: 3)
      {String.to_integer(status), body}
    after
      :gen_tcp.close(socket)
    end
  end

  defp socket_response(socket, chunks) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, bytes} -> socket_response(socket, [bytes | chunks])
      {:error, :closed} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end

defmodule VennacorMetrics.RequestRouter do
  use Plug.Router
  plug(:match)
  plug(:dispatch)

  get "/items/:id" do
    VennacorMetrics.Request.measure(
      conn,
      [instance: conn.private.metrics_instance, route: "/items/:id"],
      &send_resp(&1, 200, "ok")
    )
  end

  get "/orders/:id" do
    VennacorMetrics.Request.measure(
      conn,
      [instance: conn.private.metrics_instance, route: "/orders/:id"],
      &send_resp(&1, 200, "ok")
    )
  end

  match _ do
    VennacorMetrics.Request.measure(
      conn,
      [instance: conn.private.metrics_instance],
      &send_resp(&1, 404, "")
    )
  end
end

defmodule VennacorMetrics.RequestTest do
  use ExUnit.Case
  import Plug.Conn
  import Plug.Test
  alias VennacorMetrics.{Instances, Request}

  setup do
    instance =
      Instances.start(
        http_requests: [except: ["/health"], outcomes: true, response_size: true, buckets: [0.3]]
      )

    %{instance: instance}
  end

  defp counts(text) do
    text
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "http_request_duration_seconds_count{"))
    |> Enum.sort()
  end

  test "reports a missing instance and still runs the responder" do
    assert Instances.logged(fn ->
             result =
               Request.measure(conn(:get, "/"), [instance: :missing], &send_resp(&1, 201, "ok"))

             assert %{status: 201, resp_body: "ok"} = result
           end) == ["metrics were recorded while VennacorMetrics was not running"]
  end

  test "records fixed routes and excludes scrapes and paths", %{instance: instance} do
    for id <- [1, 2] do
      Request.measure(
        conn(:get, "/orders/#{id}"),
        [instance: instance, route: "/orders/:id"],
        &send_resp(&1, 200, "hello world!")
      )
    end

    Request.measure(
      conn(:head, "/other"),
      [instance: instance, route: "/other"],
      &send_resp(&1, 201, "")
    )

    Request.measure(conn(:get, "/secret-marker"), [instance: instance], &send_resp(&1, 404, ""))
    Request.measure(conn(:get, "/health"), [instance: instance], &send_resp(&1, 200, ""))

    Request.measure(
      conn(:get, "/metrics"),
      [instance: instance],
      &VennacorMetrics.Plug.call(&1, VennacorMetrics.Plug.init(instance: instance))
    )

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/orders/:id",status="200"} 2),
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="404"} 1),
             ~s(http_request_duration_seconds_count{method="HEAD",route="/other",status="201"} 1)
           ]

    assert text =~ "le=\"0.3\""
    refute text =~ "le=\"0.25\""
    refute text =~ "secret-marker"
    refute text =~ "http_response_size_bytes_count"
    refute text =~ "http_request_outcomes_total{"
  end

  test "an endpoint selector ignores bare Plug responses" do
    selected = Instances.start(endpoint: VennacorMetrics.PhoenixApp.Endpoint, http_requests: true)
    pending = Request.measure(conn(:get, "/plain"), [instance: selected], &resp(&1, 200, "ok"))
    assert send_resp(pending).resp_body == "ok"
    assert counts(VennacorMetrics.render(selected)) == []
  end

  test "only the latest wrapper records and a delayed response waits", %{instance: instance} do
    pending =
      Request.measure(conn(:get, "/old"), [instance: instance, route: "/old"], &resp(&1, 200, ""))

    Request.measure(
      conn(:get, "/new"),
      [instance: instance, route: "/new"],
      &send_resp(&1, 201, "")
    )

    send_resp(pending)

    assert counts(VennacorMetrics.render(instance)) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/new",status="201"} 1)
           ]
  end

  test "Plug.Router groups IDs under fixed templates", %{instance: instance} do
    for path <- ["/items/1", "/items/2", "/orders/3", "/unknown-secret"] do
      conn(:get, path)
      |> put_private(:metrics_instance, instance)
      |> VennacorMetrics.RequestRouter.call([])
    end

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/items/:id",status="200"} 2),
             ~s(http_request_duration_seconds_count{method="GET",route="/orders/:id",status="200"} 1),
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="404"} 1)
           ]

    refute text =~ "unknown-secret"
  end

  test "Bandit sends a prepared response and records its template", %{instance: instance} do
    plug = fn conn, _ ->
      route = if conn.path_info == ["orders", "1"], do: "/orders/:id", else: "unmatched"
      Request.measure(conn, [instance: instance, route: route], &resp(&1, 200, "hello world!"))
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    assert Req.get!("http://127.0.0.1:#{port}/orders/1", retry: false).body == "hello world!"

    assert VennacorMetrics.render(instance) =~
             ~s(http_request_duration_seconds_count{method="GET",route="/orders/:id",status="200"} 1\n)
  end

  @tag :capture_log
  test "Bandit halt, failure and scrape preserve their outcomes", %{instance: instance} do
    plug = fn conn, _ ->
      Request.measure(conn, [instance: instance], fn conn ->
        case conn.request_path do
          "/halt" ->
            conn |> send_resp(403, "") |> halt()

          "/error" ->
            raise Plug.BadRequestError

          "/metrics" ->
            VennacorMetrics.Plug.call(conn, VennacorMetrics.Plug.init(instance: instance))
        end
      end)
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    assert Req.get!(url <> "/halt", retry: false).status == 403
    assert Req.get!(url <> "/error", retry: false).status == 400
    assert Req.get!(url <> "/metrics", retry: false).status == 200
    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="400"} 1),
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="403"} 1)
           ]
  end

  test "Phoenix start supersedes the wrapper", %{instance: instance} do
    Request.measure(conn(:get, "/nested"), [instance: instance, route: "/outer"], fn conn ->
      :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
      conn = send_resp(conn, 200, "")
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
      conn
    end)

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="200"} 1)
           ]

    refute text =~ "/outer"
  end

  test "chunked headers record once before chunks", %{instance: instance} do
    Request.measure(conn(:get, "/stream"), [instance: instance, route: "/stream"], fn conn ->
      conn = send_chunked(conn, 200)

      assert VennacorMetrics.render(instance) =~
               ~s(http_request_duration_seconds_count{method="GET",route="/stream",status="200"} 1\n)

      {:ok, conn} = chunk(conn, "one")
      {:ok, conn} = chunk(conn, "two")
      conn
    end)

    assert VennacorMetrics.render(instance) =~
             ~s(http_request_duration_seconds_count{method="GET",route="/stream",status="200"} 1\n)
  end

  test "stray Phoenix terminal cannot finish wrapper", %{instance: instance} do
    Request.measure(conn(:get, "/plain"), [instance: instance, route: "/plain"], fn conn ->
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: %{conn | status: 201}})
      send_resp(conn, 202, "")
    end)

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/plain",status="202"} 1)
           ]

    refute text =~ ~s(status="201")
  end

  test "nested wrappers and unset returns cannot record stale measurements", %{instance: instance} do
    Request.measure(conn(:get, "/nested"), [instance: instance, route: "/outer"], fn conn ->
      Request.measure(conn, [instance: instance, route: "/inner"], &send_resp(&1, 200, ""))
    end)

    Request.measure(conn(:get, "/unset"), [instance: instance, route: "/unset"], & &1)
    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/inner",status="200"} 1)
           ]

    refute text =~ "/outer"
    refute text =~ "/unset"
  end

  test "throws and exits retain their original values", %{instance: instance} do
    assert catch_throw(
             Request.measure(conn(:get, "/throw"), [instance: instance, route: "/throw"], fn _ ->
               throw(:oops)
             end)
           ) == :oops

    assert catch_exit(
             Request.measure(conn(:get, "/exit"), [instance: instance, route: "/exit"], fn _ ->
               exit(:oops)
             end)
           ) == :oops

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/exit",status="500"} 1),
             ~s(http_request_duration_seconds_count{method="GET",route="/throw",status="500"} 1)
           ]
  end

  test "records failures once without changing them", %{instance: instance} do
    assert_raise Plug.BadRequestError, fn ->
      Request.measure(conn(:get, "/bad"), [instance: instance], fn _ ->
        raise Plug.BadRequestError
      end)
    end

    assert_raise RuntimeError, "late", fn ->
      Request.measure(conn(:get, "/late"), [instance: instance, route: "/late"], fn c ->
        send_resp(c, 202, "ok")
        raise "late"
      end)
    end

    text = VennacorMetrics.render(instance)

    assert counts(text) == [
             ~s(http_request_duration_seconds_count{method="GET",route="/late",status="202"} 1),
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="400"} 1)
           ]

    refute text =~ ~s(http_request_duration_seconds_count{method="GET",route="/late",status="500")
  end
end
