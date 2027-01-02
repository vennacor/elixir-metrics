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
    {"a dozen bytes", {"GET", "/dozen/7"}, {"GET", "/dozen/:id", 200, "response"}},
    {"no content", {"GET", "/empty"}, {"GET", "/empty", 204, "response"}},
    {"a sent 500", {"GET", "/server-error"}, {"GET", "/server-error", 500, "response"}},
    {"a raised timeout", {"GET", "/timeout"}, {"GET", "/timeout", 408, "timeout"}},
    {"an exit timeout", {"GET", "/exit-timeout"}, {"GET", "/exit-timeout", 500, "timeout"}},
    {"a pipeline raise", {"GET", "/closed/error"}, {"GET", "/closed/:id", 500, "error"}},
    {"a HEAD error", {"HEAD", "/error"}, {"HEAD", "/error", 500, "error"}},
    {"an answer", {"GET", "/users/1?a=b"}, {"GET", "/users/:id", 200, "response"}},
    {"a missing page", {"GET", "/nope"}, {"GET", "unmatched", 404, "response"}},
    {"a raise", {"GET", "/error"}, {"GET", "/error", 500, "error"}},
    {"a Plug.BadRequestError", {"GET", "/bad-request"}, {"GET", "/bad-request", 400, "error"}},
    {"a raise before the router with a named status", {"GET", "/forbidden"},
     {"GET", "unmatched", 403, "pre_route_error"}},
    {"a throw", {"GET", "/throw"}, {"GET", "/throw", 500, "error"}},
    {"an exit", {"GET", "/exit"}, {"GET", "/exit", 500, "error"}},
    {"unreadable JSON", {"PUT", "/users/1", @json, "{"},
     {"PUT", "unmatched", 400, "pre_route_error"}},
    {"a raise after the answer", {"GET", "/late"}, {"GET", "/late", 200, "response"}},
    {"a failing error page", {"GET", "/broken-page"}, {"GET", "/broken-page", 500, "error"}},
    {"HEAD", {"HEAD", "/users/1"}, {"HEAD", "/users/:id", 200, "response"}},
    {"an unknown method", {"BREW", "/any"}, {"OTHER", "/any", 200, "response"}},
    {"a forward to a plug", {"GET", "/text/1"}, {"GET", "/text", 200, "response"}},
    {"the root of a forward", {"GET", "/in"}, {"GET", "/in", 200, "response"}},
    {"a forward", {"GET", "/in/deep/1"}, {"GET", "/in/deep/:id", 200, "response"}},
    {"a forward in a forward", {"GET", "/in/deeper/1"},
     {"GET", "/in/deeper/:id", 200, "response"}},
    {"a missing page in a forward", {"GET", "/in/nope"}, {"GET", "unmatched", 404, "response"}},
    {"a missing page in the second forward", {"GET", "/in/deeper/1/2"},
     {"GET", "unmatched", 404, "response"}},
    {"an overridden method", {"POST", "/users/1", @form, "_method=put"},
     {"PUT", "/users/:id", 200, "response"}},
    {"a throw after an overridden method", {"POST", "/put-throw", @form, "_method=put"},
     {"PUT", "/put-throw", 500, "error"}},
    {"an overridden method without a route", {"POST", "/nope", @form, "_method=put"},
     {"PUT", "unmatched", 404, "response"}},
    {"a halt before a forward", {"GET", "/closed-in/deep/1"},
     {"GET", "unmatched", 403, "response"}},
    {"a halt before the router", {"GET", "/halted"}, {"GET", "unmatched", 401, "response"}},
    {"a halt in a pipeline", {"GET", "/closed/1"}, {"GET", "/closed/:id", 403, "response"}},
    {"a path below an excepted one", {"GET", "/health/1"},
     {"GET", "/health/:id", 200, "response"}}
  ]

  # The servers log failed requests after the test has its answer, when nothing captures it.
  setup do
    level = Logger.level()
    Logger.configure(level: :none)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "rejected starts and terminals clear selected requests, while malformed events preserve defaults" do
    selected = Instances.start(endpoint: Endpoint, http_requests: [outcomes: true])
    unfiltered = Instances.start(http_requests: true)
    conn = Plug.Test.conn(:get, "/private/1") |> Plug.Conn.put_status(200)
    accepted = %{conn: Plug.Conn.put_private(conn, :phoenix_endpoint, Endpoint)}
    foreign = %{conn: Plug.Conn.put_private(conn, :phoenix_endpoint, OtherEndpoint)}

    for event <- [:start, :stop, :error], metadata <- [foreign, %{conn: conn}, %{}] do
      endpoint_event(:start, accepted)
      endpoint_event(event, metadata)
      endpoint_event(:stop, accepted)
      refute VennacorMetrics.render(selected) =~ "http_request_duration_seconds_count"
    end

    endpoint_event(:start, accepted)

    :telemetry.execute([:phoenix, :router_dispatch, :start], %{}, %{
      conn: accepted.conn,
      route: "/private/:id",
      plug: __MODULE__
    })

    :telemetry.execute([:phoenix, :router_dispatch, :start], %{}, %{
      conn: foreign.conn,
      route: "/foreign",
      plug: __MODULE__
    })

    :telemetry.execute([:phoenix, :router_dispatch, :exception], %{}, %{
      conn: foreign.conn,
      reason: :timeout
    })

    endpoint_event(:stop, accepted)

    assert VennacorMetrics.render(selected) =~
             ~s(http_request_duration_seconds_count{method="GET",route="/private/:id",status="200"} 1\n)

    assert VennacorMetrics.render(unfiltered) =~
             ~s(http_request_duration_seconds_count{method="GET",route="/private/:id/foreign",status="200"} 1\n)

    assert VennacorMetrics.render(selected) =~
             ~s(http_request_outcomes_total{method="GET",route="/private/:id",status_class="2xx",outcome="response"} 1\n)

    unmatched =
      ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="200"})

    [_, count] =
      Regex.run(~r/^#{Regex.escape(unmatched)} (\d+)$/m, VennacorMetrics.render(unfiltered))

    endpoint_event(:start, accepted)
    for event <- [:start, :stop, :error], do: endpoint_event(event, %{})
    endpoint_event(:stop, accepted)

    refute VennacorMetrics.render(selected) =~ ~s(route="unmatched")
    assert VennacorMetrics.render(unfiltered) =~ "#{unmatched} #{String.to_integer(count) + 1}\n"
  end

  test "a late terminal after restart only finishes an unfiltered request" do
    metadata = %{
      conn:
        Plug.Test.conn(:get, "/")
        |> Plug.Conn.put_status(200)
        |> Plug.Conn.put_private(:phoenix_endpoint, Endpoint)
    }

    for {before, after_restart} <- [
          {[endpoint: Endpoint], [endpoint: Endpoint]},
          {[], [endpoint: Endpoint]},
          {[], []}
        ] do
      instance = Instances.start([http_requests: true] ++ before)
      endpoint_event(:start, metadata)
      stop_supervised!(instance)
      start_supervised!(Instances.spec([http_requests: true] ++ after_restart, instance))
      endpoint_event(:stop, metadata)
      metric = "http_request_duration_seconds_count"
      assert String.contains?(VennacorMetrics.render(instance), metric) == (after_restart == [])
      endpoint_event(:start, metadata)
      endpoint_event(:stop, metadata)
      count = if after_restart == [], do: 2, else: 1

      assert VennacorMetrics.render(instance) =~
               ~s(#{metric}{method="GET",route="unmatched",status="200"} #{count}\n)

      stop_supervised!(instance)
    end
  end

  defp endpoint_event(:error, metadata) do
    :telemetry.execute([:phoenix, :error_rendered], %{}, Map.merge(metadata, %{status: 500}))
  end

  defp endpoint_event(event, metadata) do
    :telemetry.execute([:phoenix, :endpoint, event], %{}, metadata)
  end

  for {server, adapter} <- @servers do
    describe "on #{server}," do
      @describetag server: server

      setup do
        start(unquote(adapter),
          http_requests: [except: ["/health"], outcomes: true, response_size: true]
        )
      end

      for {what, request, {method, route, status, outcome}} <- @requests do
        test "#{what} is recorded once", %{instance: instance} do
          assert request(connect(), unquote(Macro.escape(request))) == unquote(status)
          assert_receive {:over, _}

          assert_outcome(
            instance,
            unquote(method),
            unquote(route),
            unquote("#{div(status, 100)}xx"),
            unquote(outcome)
          )

          text = VennacorMetrics.render(instance)

          case {unquote(method), unquote(route), unquote(status)} do
            {"HEAD", _, _} -> assert_size(text, 0)
            {_, _, 204} -> assert_size(text, 0)
            {_, "/dozen/:id", _} -> assert_size(text, 12)
            {_, "/late", _} -> assert_size(text, 2)
            _ -> :ok
          end

          assert recorded(instance) == [
                   {unquote(method), unquote(route), unquote(to_string(status)), 1}
                 ]
        end
      end

      test "a raise without a status is recorded without one", %{instance: instance} do
        request(connect(), {"GET", "/no-status"})
        assert_receive {:over, _}
        assert recorded(instance) == [{"GET", "unmatched", "", 1}]
        assert_outcome(instance, "GET", "unmatched", "", "pre_route_error")
        refute VennacorMetrics.render(instance) =~ "http_response_size_bytes_count"
      end

      test "scrapes and excepted paths are not recorded", %{instance: instance} do
        socket = connect()

        for path <- ["/metrics", "/health", "/health?a=b"] do
          assert request(socket, {"GET", path}) == 200
          assert_receive {:over, _}
        end

        assert recorded(instance) == []
        refute VennacorMetrics.render(instance) =~ ~r/^http_/m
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
        assert_outcome(instance, "GET", "/chunked", "2xx", "response")
        refute VennacorMetrics.render(instance) =~ "http_response_size_bytes_count"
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
        text = VennacorMetrics.render(instance)

        assert text =~
                 ~s(http_request_outcomes_total{method="GET",route="/users/:id",status_class="2xx",outcome="response"} 1\n)

        assert_size(text, 2)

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

    refute text =~ "http_request_outcomes_total"
    refute text =~ "http_response_size_bytes"
    assert text =~ "# TYPE shop_http_request_duration_seconds histogram\n"

    assert text =~
             ~s(shop_http_request_duration_seconds_count{method="GET",route="/health",status="200",app="a"} 1\n)

    assert ~r/le="(.*)"/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten() ==
             ~w[0.005 0.01 0.025 0.05 0.075 0.1 0.25 0.5 0.75 1 2 2.5 5 7.5 10 +Inf]
  end

  test "only latency uses the replacement buckets and IDs share a series" do
    %{instance: instance} =
      start_app(default_buckets: [1], http_requests: [buckets: [0.123, 3], response_size: true])

    get(build_conn(), "/dozen/1")
    get(build_conn(), "/dozen/2")
    text = VennacorMetrics.render(instance)
    refute text =~ "http_request_outcomes_total"

    assert text =~
             ~s(http_response_size_bytes_sum{method="GET",route="/dozen/:id",status="200"} 24\n)

    assert text =~
             ~s(http_response_size_bytes_count{method="GET",route="/dozen/:id",status="200"} 2\n)

    assert buckets(text, "http_request_duration_seconds") == ~w[0.123 3 +Inf]

    assert buckets(text, "http_response_size_bytes") ==
             ~w[100 400 1600 6400 25600 102400 409600 1638400 6553600 26214400 104857600 +Inf]
  end

  @tag :capture_log
  test "a rejected size leaves outcomes and later requests intact" do
    %{instance: instance} =
      start_app(
        http_requests: [response_size: true, outcomes: true],
        diagnostics: true,
        local_limits: [http_response_size_bytes: [allowed_values: [route: ["/dozen/:id"]]]]
      )

    get(build_conn(), "/users/1")
    assert_outcome(instance, "GET", "/users/:id", "2xx", "response")
    refute VennacorMetrics.render(instance) =~ "http_response_size_bytes_count"
    get(build_conn(), "/dozen/2")
    assert_size(VennacorMetrics.render(instance), 12)
    assert length(recorded(instance)) == 2

    assert VennacorMetrics.render(instance) =~
             ~s(metrics_dropped_writes_total{reason="invalid"} 1\n)
  end

  test "a multipart parser error preserves the explicit body read timeout" do
    instance = Instances.start(http_requests: [outcomes: true])
    conn = Plug.Test.conn(:post, "/upload")
    reason = %Plug.Parsers.ParseError{exception: %Bandit.HTTPError{plug_status: :request_timeout}}
    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})

    :telemetry.execute([:phoenix, :error_rendered], %{}, %{
      conn: conn,
      status: Plug.Exception.status(reason),
      reason: reason
    })

    assert_outcome(instance, "POST", "unmatched", "4xx", "timeout")
  end

  test "a pre-route timeout without a status consumes the request before a late stop" do
    instance = Instances.start(http_requests: [outcomes: true, response_size: true])
    conn = build_conn()
    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})

    :telemetry.execute([:phoenix, :error_rendered], %{}, %{
      conn: conn,
      status: nil,
      reason: :timeout
    })

    :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{
      conn: Plug.Conn.resp(conn, 200, "late")
    })

    assert_outcome(instance, "GET", "unmatched", "", "timeout")
    refute VennacorMetrics.render(instance) =~ "http_response_size_bytes_count"
  end

  test "a response without a body available needs one valid declared length" do
    instance = Instances.start(http_requests: [response_size: true])

    for values <- [["-1"], ["12x"], ["12", "12"], ["12"]] do
      conn = %{
        build_conn()
        | status: 200,
          resp_headers: Enum.map(values, &{"content-length", &1})
      }

      :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
    end

    assert_size(VennacorMetrics.render(instance), 12)
  end

  defp buckets(text, name) do
    Regex.scan(~r/^#{name}_bucket{.*le="([^"]+)"/m, text, capture: :all_but_first)
    |> List.flatten()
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

  test "a wrapper around a real Phoenix endpoint records each enabled family once" do
    instance =
      Instances.start(
        http_requests: [outcomes: true, response_size: true],
        ecto: [prefixes: [[:mixed]]]
      )

    selected = Instances.start(endpoint: Endpoint, http_requests: true)
    other = Instances.start(endpoint: VennacorMetrics.LiveViewApp.Endpoint, http_requests: true)
    options = PhoenixApp.options(Bandit.PhoenixAdapter, instance) |> Keyword.put(:server, false)
    start_supervised!({Endpoint, options})

    plug = fn conn, _ ->
      VennacorMetrics.Request.measure(
        conn,
        [instance: instance, route: "/outer"],
        fn conn ->
          VennacorMetrics.Request.measure(conn, [instance: other], &Endpoint.call(&1, []))
        end
      )
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    assert Req.get!(url <> "/dozen/7", retry: false).body == "hello world!"
    assert_receive {:over, _}
    assert Req.get!(url <> "/halted", retry: false).status == 401
    assert_receive {:over, _}
    assert Req.get!(url <> "/metrics", retry: false).status == 200
    assert_receive {:over, _}

    text = VennacorMetrics.render(instance)
    assert recorded(instance) == [{"GET", "/dozen/:id", "200", 1}, {"GET", "unmatched", "401", 1}]

    assert recorded(selected) == recorded(instance)
    assert recorded(other) == []

    for family <- [
          "http_response_size_bytes_count",
          "http_request_outcomes_total",
          "db_queries_count"
        ] do
      assert length(
               Enum.filter(String.split(text, "\n"), &String.starts_with?(&1, family <> "{"))
             ) == 2
    end

    assert text =~
             ~s(http_response_size_bytes_count{method="GET",route="/dozen/:id",status="200"} 1\n)

    assert text =~
             ~s(http_response_size_bytes_sum{method="GET",route="/dozen/:id",status="200"} 12\n)

    assert text =~
             ~s(http_response_size_bytes_count{method="GET",route="unmatched",status="401"} 1\n)

    assert text =~
             ~s(http_request_outcomes_total{method="GET",route="/dozen/:id",status_class="2xx",outcome="response"} 1\n)

    assert text =~
             ~s(http_request_outcomes_total{method="GET",route="unmatched",status_class="4xx",outcome="response"} 1\n)

    assert text =~ ~s(db_queries_count{scope="request",name="/dozen/:id"} 1\n)
    assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1\n)
    refute text =~ "/outer"
  end

  test "a Phoenix start without a terminal suppresses wrapper fallback" do
    instance = Instances.start(http_requests: true)
    conn = Plug.Test.conn(:get, "/unfinished")

    VennacorMetrics.Request.measure(conn, [instance: instance, route: "/outer"], fn conn ->
      :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
      Plug.Conn.send_resp(conn, 200, "ok")
    end)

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
      unless status == "204" or elem(request, 0) == "HEAD" do
        [_, length] = Regex.run(~r/content-length: (\d+)/i, rest)
        [_, body] = String.split(rest, "\r\n\r\n", parts: 2)
        missing = String.to_integer(length) - byte_size(body)
        if missing > 0, do: {:ok, _} = :gen_tcp.recv(socket, missing)
      end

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

  defp assert_outcome(instance, method, route, class, outcome) do
    lines = String.split(VennacorMetrics.render(instance), "\n")

    assert Enum.filter(lines, &String.starts_with?(&1, "http_request_outcomes_total{")) == [
             ~s(http_request_outcomes_total{method="#{method}",route="#{route}",status_class="#{class}",outcome="#{outcome}"} 1)
           ]
  end

  defp assert_size(text, bytes) do
    assert Regex.scan(~r/^http_response_size_bytes_count{.*} (.*)$/m, text,
             capture: :all_but_first
           ) == [["1"]]

    assert Regex.scan(~r/^http_response_size_bytes_sum{.*} (.*)$/m, text, capture: :all_but_first) ==
             [[to_string(bytes)]]
  end

  defp time(instance, route) do
    [_, sum] =
      Regex.run(
        ~r/http_request_duration_seconds_sum{.*route="#{route}".*} (.*)/,
        VennacorMetrics.render(instance)
      )

    {seconds, ""} = Float.parse(sum)
    seconds
  end

  defp seconds_since(start),
    do: (System.monotonic_time() - start) / System.convert_time_unit(1, :second, :native)
end
