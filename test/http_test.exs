defmodule VennacorMetrics.HttpTest do
  use ExUnit.Case

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import VennacorMetrics.Testing

  alias VennacorMetrics.Instances
  alias VennacorMetrics.PhoenixApp
  alias VennacorMetrics.PhoenixApp.Endpoint

  @endpoint Endpoint
  @servers [
    {"Bandit", Bandit.PhoenixAdapter},
    {"Cowboy", Phoenix.Endpoint.Cowboy2Adapter}
  ]

  @json "content-type: application/json\r\n"
  @form "content-type: application/x-www-form-urlencoded\r\n"

  @requests [
    {"an answer", {"GET", "/users/1?a=b"}, {"GET", "/users/:id", 200}},
    {"a missing page", {"GET", "/nope"}, {"GET", "unmatched", 404}},
    {"a raise", {"GET", "/error"}, {"GET", "/error", 500}},
    {"a Plug.BadRequestError", {"GET", "/bad-request"}, {"GET", "/bad-request", 400}},
    {"a raise before the router with a named status", {"GET", "/forbidden"},
     {"GET", "unmatched", 403}},
    {"a throw", {"GET", "/throw"}, {"GET", "/throw", 500}},
    {"an exit", {"GET", "/exit"}, {"GET", "/exit", 500}},
    {"unreadable JSON", {"PUT", "/users/1", @json, "{"}, {"PUT", "unmatched", 400}},
    {"a raise after the answer", {"GET", "/late"}, {"GET", "/late", 200}},
    {"a failing error page", {"GET", "/broken-page"}, {"GET", "/broken-page", 500}},
    {"HEAD", {"HEAD", "/users/1"}, {"HEAD", "/users/:id", 200}},
    {"an unknown method", {"BREW", "/any"}, {"OTHER", "/any", 200}},
    {"a forward to a plug", {"GET", "/text/1"}, {"GET", "/text", 200}},
    {"the root of a forward", {"GET", "/in"}, {"GET", "/in", 200}},
    {"a forward", {"GET", "/in/deep/1"}, {"GET", "/in/deep/:id", 200}},
    {"a forward in a forward", {"GET", "/in/deeper/1"}, {"GET", "/in/deeper/:id", 200}},
    {"a missing page in a forward", {"GET", "/in/nope"}, {"GET", "unmatched", 404}},
    {"a missing page in the second forward", {"GET", "/in/deeper/1/2"},
     {"GET", "unmatched", 404}},
    {"an overridden method", {"POST", "/users/1", @form, "_method=put"},
     {"PUT", "/users/:id", 200}},
    {"a throw after an overridden method", {"POST", "/put-throw", @form, "_method=put"},
     {"PUT", "/put-throw", 500}},
    {"an overridden method without a route", {"POST", "/nope", @form, "_method=put"},
     {"PUT", "unmatched", 404}},
    {"a halt before a forward", {"GET", "/closed-in/deep/1"}, {"GET", "unmatched", 403}},
    {"a halt before the router", {"GET", "/halted"}, {"GET", "unmatched", 401}},
    {"a halt in a pipeline", {"GET", "/closed/1"}, {"GET", "/closed/:id", 403}},
    {"a path below an excepted one", {"GET", "/health/1"}, {"GET", "/health/:id", 200}}
  ]

  # The servers log failed requests after the test has its answer, when nothing captures it.
  setup do
    level = Logger.level()
    Logger.configure(level: :none)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  for {server, adapter} <- @servers do
    describe "on #{server}," do
      @describetag server: server

      setup do
        start(unquote(adapter), http_requests: [except: ["/health"]])
      end

      for {what, request, {method, route, status}} <- @requests do
        test "#{what} is recorded once", %{instance: instance} do
          assert request(connect(), unquote(Macro.escape(request))) == unquote(status)
          assert_receive {:over, _}

          assert recorded(instance) == [
                   {unquote(method), unquote(route), unquote(to_string(status)), 1}
                 ]
        end
      end

      test "a raise without a status is recorded without one", %{instance: instance} do
        request(connect(), {"GET", "/no-status"})
        assert_receive {:over, _}
        assert recorded(instance) == [{"GET", "unmatched", "", 1}]
      end

      test "scrapes and excepted paths are not recorded", %{instance: instance} do
        socket = connect()

        for path <- ["/metrics", "/health", "/health?a=b"] do
          assert request(socket, {"GET", path}) == 200
          assert_receive {:over, _}
        end

        assert recorded(instance) == []
      end

      test "the time runs until the answer", %{instance: instance} do
        socket = connect()
        start = System.monotonic_time()
        send_request(socket, {"GET", "/slow"})
        assert_receive {:running, handler}
        running = System.monotonic_time()
        Process.sleep(20)
        held = seconds_since(running)
        send(handler, :go_on)
        assert_receive {:over, _}

        assert time(instance, "/slow") >= held
        assert time(instance, "/slow") <= seconds_since(start)
      end

      test "a chunked answer is recorded at its first byte", %{instance: instance} do
        socket = connect()
        send_request(socket, {"GET", "/chunked"})
        assert_receive {:running, handler}
        first = recorded(instance)
        send(handler, :go_on)
        assert_receive {:over, _}

        assert first == [{"GET", "/chunked", "200", 1}]
        assert recorded(instance) == first
      end

      test "requests on one connection are recorded one by one", %{instance: instance} do
        socket = connect()

        for path <- ["/users/1", "/in/deep/1", "/users/2", "/nope", "/throw"] do
          assert is_integer(request(socket, {"GET", path}))
          assert_receive {:over, _}
        end

        assert recorded(instance) == [
                 {"GET", "/in/deep/:id", "200", 1},
                 {"GET", "/throw", "500", 1},
                 {"GET", "/users/:id", "200", 2},
                 {"GET", "unmatched", "404", 1}
               ]
      end

      test "a request after a throw has its own route and time", %{instance: instance} do
        socket = connect()
        assert request(socket, {"GET", "/throw"}) == 500
        assert_receive {:over, _}
        Process.sleep(20)

        start = System.monotonic_time()
        assert request_again(socket, {"GET", "/users/1"}) == 200
        assert_receive {:over, _}

        assert time(instance, "/users/:id") <= seconds_since(start)

        assert recorded(instance) == [
                 {"GET", "/throw", "500", 1},
                 {"GET", "/users/:id", "200", 1}
               ]
      end

      test "a request after a client that closed early", %{instance: instance, server: server} do
        socket = connect()
        send_request(socket, {"GET", "/slow"})
        assert_receive {:running, handler}
        monitor = Process.monitor(handler)
        :gen_tcp.close(socket)
        abandoned = abandoned(server, handler, monitor)

        assert request(connect(), {"GET", "/users/1"}) == 200
        assert_receive {:over, _}
        assert recorded(instance) == abandoned ++ [{"GET", "/users/:id", "200", 1}]
      end
    end
  end

  describe "in a test with Phoenix.ConnTest," do
    test "a fake catches each request" do
      %{instance: instance} = start_app(http_requests: true)
      fake(instance: instance)

      assert get(build_conn(), "/users/1").status == 200
      assert get(build_conn(), "/in/deep/1").status == 200

      for route <- ["/users/:id", "/in/deep/:id"] do
        labels = [method: "GET", route: route, status: 200]

        assert_observed(:http_request_duration_seconds,
          times: 1,
          labels: labels,
          instance: instance
        )
      end

      assert_observed(:http_request_duration_seconds, times: 2, instance: instance)
    end

    test "a request that never ended leaves nothing to the next one" do
      %{instance: instance} = start_app(http_requests: true)

      conn = Plug.Test.conn(:get, "/throw")
      # Phoenix renders no error page when it finds that an answer was already sent.
      send(self(), {:plug_conn, :sent})
      assert catch_throw(Endpoint.call(conn, [])) == "secret"
      assert recorded(instance) == []
      Process.sleep(20)

      start = System.monotonic_time()
      get(build_conn(), "/users/1")

      assert recorded(instance) == [{"GET", "/users/:id", "200", 1}]
      assert time(instance, "/users/:id") <= seconds_since(start)
    end
  end

  test "exports the metric of the standard with the app's namespace and default labels" do
    %{instance: instance} =
      start_app(
        http_requests: true,
        namespace: "shop",
        default_labels: [app: "a"],
        default_buckets: [1]
      )

    get(build_conn(), "/health")
    text = VennacorMetrics.render(instance)

    assert text =~ "# TYPE shop_http_request_duration_seconds histogram\n"

    assert text =~
             ~s(shop_http_request_duration_seconds_count{method="GET",route="/health",status="200",app="a"} 1\n)

    assert ~r/le="(.*)"/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten() ==
             ~w[0.005 0.01 0.025 0.05 0.075 0.1 0.25 0.5 0.75 1 2 2.5 5 7.5 10 +Inf]
  end

  test "measures nothing unless asked" do
    for options <- [[], [http_requests: false]] do
      instance = Instances.start(options)
      refute VennacorMetrics.render(instance) =~ "http_request"
      refute Enum.any?(:telemetry.list_handlers([]), &match?({_, ^instance, _}, &1.id))
    end
  end

  test "an error page without a request that started is not recorded" do
    instance = Instances.start(http_requests: true)
    metadata = %{conn: build_conn(), status: 500}
    :telemetry.execute([:phoenix, :error_rendered], %{duration: 1}, metadata)

    :telemetry.execute([:phoenix, :router_dispatch, :start], %{}, %{
      route: "/a",
      plug: PhoenixApp.Text
    })

    :telemetry.execute([:phoenix, :error_rendered], %{duration: 1}, metadata)

    assert recorded(instance) == []
  end

  defp abandoned("Bandit", handler, _monitor) do
    send(handler, :go_on)
    assert_receive {:over, ^handler}
    [{"GET", "/slow", "200", 1}]
  end

  defp abandoned("Cowboy", _handler, monitor) do
    assert_receive {:DOWN, ^monitor, _, _, _}
    []
  end

  defp start_app(options), do: start(Bandit.PhoenixAdapter, options)

  defp start(adapter, options) do
    instance = Instances.start(options)
    start_supervised!({Endpoint, PhoenixApp.options(adapter, instance)})
    %{instance: instance}
  end

  defp connect do
    {:ok, {address, port}} = Endpoint.server_info(:http)
    {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false])
    socket
  end

  defp request(socket, request) do
    with :ok <- send_request(socket, request),
         {:ok, "HTTP/1.1 " <> <<status::binary-size(3), rest::binary>>} <- read_head(socket, "") do
      [_, length] = Regex.run(~r/content-length: (\d+)/i, rest)
      [_, body] = String.split(rest, "\r\n\r\n", parts: 2)
      missing = String.to_integer(length) - byte_size(body)
      if missing > 0 and elem(request, 0) != "HEAD", do: {:ok, _} = :gen_tcp.recv(socket, missing)
      String.to_integer(status)
    end
  end

  # Bandit closes the connection after a throw.
  defp request_again(socket, request) do
    with {:error, _} <- request(socket, request), do: request(connect(), request)
  end

  defp send_request(socket, {method, path}), do: send_request(socket, {method, path, "", ""})

  defp send_request(socket, {method, path, headers, body}) do
    length = "content-length: #{byte_size(body)}\r\n"
    request = "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\n#{headers}#{length}\r\n#{body}"
    :gen_tcp.send(socket, request)
  end

  defp read_head(socket, read) do
    if read =~ "\r\n\r\n" do
      {:ok, read}
    else
      with {:ok, more} <- :gen_tcp.recv(socket, 0, 5000), do: read_head(socket, read <> more)
    end
  end

  defp recorded(instance) do
    ~r/^http_request_duration_seconds_count{method="(.*)",route="(.*)",status="(.*)"} (\d+)$/m
    |> Regex.scan(VennacorMetrics.render(instance), capture: :all_but_first)
    |> Enum.map(fn [method, route, status, count] ->
      {method, route, status, String.to_integer(count)}
    end)
    |> Enum.sort()
  end

  defp time(instance, route) do
    [_, sum] = Regex.run(~r/_sum{.*route="#{route}".*} (.*)/, VennacorMetrics.render(instance))
    {seconds, ""} = Float.parse(sum)
    seconds
  end

  defp seconds_since(start),
    do: (System.monotonic_time() - start) / System.convert_time_unit(1, :second, :native)
end
