defmodule VennacorMetrics.ReqTest do
  use ExUnit.Case, async: true

  alias VennacorMetrics.Req, as: Client
  import Plug.Conn

  setup do
    instance = VennacorMetrics.Instances.start(metrics: Client.definitions())
    owner = self()
    count = :counters.new(1, [])

    plug = fn conn, _ ->
      send(owner, {conn.method, conn.request_path})
      :counters.add(count, 1, 1)

      case {conn.request_path, rem(:counters.get(count, 1), 2)} do
        {"/retry", 1} ->
          send_resp(conn, 503, "")

        {"/limit", 1} ->
          send_resp(conn, 429, "")

        {"/redirect", _} ->
          redirect(conn)

        {"/slow", _} ->
          Process.sleep(200)
          send_resp(conn, 200, "")

        {"/bad", _} ->
          put_resp_content_type(conn, "application/json") |> send_resp(200, "{")

        {"/denied", _} ->
          send_resp(conn, 403, "forbidden")

        {"/quota", _} ->
          send_resp(conn, 403, "quota")

        _ ->
          send_resp(conn, 200, "ok")
      end
    end

    pid = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    plain =
      Req.new(
        base_url: "http://127.0.0.1:#{port}",
        retry_delay: fn _ -> 60 end,
        retry_log_level: false,
        redirect_log_level: false
      )

    opts = [
      instance: instance,
      hosts: ["127.0.0.1", "LOCALHOST"],
      operations: ["list"],
      operation: fn _ -> "list" end
    ]

    client = plain |> Client.attach(opts) |> Client.attach(opts)
    %{plain: plain, client: client, opts: opts, instance: instance}
  end

  defp redirect(conn) do
    put_resp_header(conn, "location", "http://localhost:#{conn.port}/page") |> send_resp(302, "")
  end

  defp metrics(ctx), do: VennacorMetrics.render(ctx.instance)

  for {path, outcome} <- [{"/retry", "503"}, {"/limit", "rate_limited"}] do
    test "#{path} recovers once, including the wait", ctx do
      path = unquote(path)
      assert {:ok, %{status: 200, body: "ok"}} = Req.request(ctx.plain, url: path)
      assert {:ok, %{status: 200, body: "ok"}} = Client.request(ctx.client, url: path)
      for _ <- 1..4, do: assert_received({"GET", ^path})
      refute_received {"GET", ^path}
      text = metrics(ctx)

      assert text =~
               ~s(http_client_attempts_total{host="127.0.0.1",method="GET",operation="list",outcome="#{unquote(outcome)}"} 1)

      assert text =~ ~s(outcome="200"} 1)

      assert text =~
               ~s(http_client_retries_total{host="127.0.0.1",method="GET",operation="list"} 1)

      assert text =~
               ~s(http_client_request_duration_seconds_count{host="127.0.0.1",method="GET",status="200"} 1)

      [_, sum] = Regex.run(~r/http_client_request_duration_seconds_sum\{.*\} (\S+)/, text)
      assert {seconds, ""} = Float.parse(sum)
      assert seconds >= 0.05
      refute text =~ "connection_failures_total{"
    end
  end

  test "a redirect changes the attempt destination and method only", ctx do
    for {module, client} <- [{Req, ctx.plain}, {Client, ctx.client}] do
      assert {:ok, %{status: 200}} = module.request(client, method: :post, url: "/redirect")
      assert_received {"POST", "/redirect"}
      assert_received {"GET", "/page"}
      refute_received {_, _}
    end

    text = metrics(ctx)
    assert text =~ ~s(host="127.0.0.1",method="POST",operation="list",outcome="302"} 1)
    assert text =~ ~s(host="localhost",method="GET",operation="list",outcome="200"} 1)
    assert text =~ ~s(seconds_count{host="127.0.0.1",method="POST",status="200"} 1)
    refute text =~ "retries_total{"
  end

  test "a redirect after retry does not count the retry again", ctx do
    plug = fn conn ->
      case conn.request_path do
        "/start" ->
          if Process.put(:retried, true), do: redirect(conn), else: send_resp(conn, 503, "")

        "/page" ->
          send_resp(conn, 200, "")
      end
    end

    assert {:ok, %{status: 200}} = Client.request(ctx.client, url: "/start", plug: plug)
    assert metrics(ctx) =~ ~s(retries_total{host="127.0.0.1",method="GET",operation="list"} 1)
    assert metrics(ctx) =~ ~s(outcome="302"} 1)
  end

  test "timeout and refused POST are distinct and do not poison the next call", ctx do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    for {options, reason} <- [
          {[method: :post, url: "http://127.0.0.1:#{port}/"], :econnrefused},
          {[url: "/slow", receive_timeout: 20, retry: false], :timeout}
        ] do
      assert {:error, %Req.TransportError{reason: ^reason}} =
               expected = Req.request(ctx.plain, options)

      assert Client.request(ctx.client, options) == expected
    end

    text = metrics(ctx)

    for method <- ["POST", "GET"] do
      assert text =~ ~s(connection_failures_total{host="127.0.0.1",method="#{method}"} 1)
    end

    assert text =~ ~s(outcome="transport_error"} 1)
    assert text =~ ~s(outcome="timeout"} 1)
    refute text =~ "seconds_count{"
    refute text =~ "retries_total{"
    assert {:ok, %{status: 200}} = Client.request(ctx.client, url: "/page")
    assert metrics(ctx) =~ ~s(status="200"} 1)
  end

  test "only explicitly classified 403s are limited", ctx do
    client = Client.attach(ctx.client, ctx.opts ++ [rate_limited?: &(&1.body == "quota")])

    for path <- ["/denied", "/quota"] do
      assert {:ok, %{status: 403}} = Client.request(client, url: path)
    end

    text = metrics(ctx)
    assert text =~ ~s(outcome="403"} 1)
    assert text =~ ~s(outcome="rate_limited"} 1)
    assert text =~ ~s(status="403"} 2)
  end

  test "pagination and unknown labels stay bounded", ctx do
    client =
      Client.attach(ctx.client,
        instance: ctx.instance,
        operations: ["list"],
        operation: & &1.url.path
      )

    for page <- 1..2 do
      assert {:ok, %{status: 200}} =
               Client.request(client,
                 url: "http://secret#{page}.example/secret#{page}?secret",
                 plug: &send_resp(&1, 200, "secret")
               )
    end

    text = metrics(ctx)
    assert text =~ ~s(host="other",method="GET",operation="other",outcome="200"} 2)
    assert text =~ ~s(seconds_count{host="other",method="GET",status="200"} 2)
    refute text =~ "secret"
    refute text =~ "retries_total{"
  end

  test "classifier and decoder failures do not change results or add attempts", ctx do
    client =
      Client.attach(ctx.client, instance: ctx.instance, rate_limited?: fn _ -> raise "secret" end)

    assert {:ok, %{status: 403}} = Client.request(client, url: "/denied")
    assert {:error, _} = expected = Req.request(ctx.plain, url: "/bad")
    assert Client.request(client, url: "/bad") == expected
    text = metrics(ctx)
    assert text =~ ~s(operation="",outcome="403"} 1)
    assert text =~ ~s(outcome="200"} 1)
    refute text =~ "transport_error"
    refute text =~ "connection_failures_total{"
    refute text =~ "secret"
  end

  test "raised HTTP errors retain the response status", ctx do
    options = [url: "/denied", http_errors: :raise]
    expected = assert_raise RuntimeError, fn -> Req.request(ctx.plain, options) end
    assert_raise RuntimeError, expected.message, fn -> Client.request(ctx.client, options) end
    assert metrics(ctx) =~ ~s(seconds_count{host="127.0.0.1",method="GET",status="403"} 1)
    refute metrics(ctx) =~ "forbidden"
  end

  test "an error recovered by retry is only an attempt", ctx do
    plug = fn conn ->
      if Process.put(:retried, true),
        do: send_resp(conn, 200, ""),
        else: Req.Test.transport_error(conn, :econnrefused)
    end

    assert {:ok, %{status: 200}} = Client.request(ctx.client, plug: plug, url: "/")
    text = metrics(ctx)
    assert text =~ ~s(outcome="transport_error"} 1)
    assert text =~ ~s(outcome="200"} 1)
    assert text =~ ~s(retries_total{host="127.0.0.1",method="GET",operation="list"} 1)
    refute text =~ "connection_failures_total{"
  end

  test "the final transport error overrides the adapter response", ctx do
    timeout = %Req.TransportError{reason: :timeout}

    client =
      Req.Request.append_response_steps(ctx.client,
        timeout: fn {request, _} -> Req.Request.halt(request, timeout) end
      )

    assert Req.request(client, url: "/page") == {:error, timeout}
    assert Client.request(client, url: "/page") == {:error, timeout}
    text = metrics(ctx)
    assert text =~ ~s(outcome="200"} 1)
    assert text =~ ~s(connection_failures_total{host="127.0.0.1",method="GET"} 1)
    refute text =~ "seconds_count{"
    refute text =~ ~s(outcome="timeout")
  end

  test "an error step can return a successful response", ctx do
    client =
      Req.Request.append_error_steps(ctx.client,
        recover: fn {request, _} -> Req.Request.halt(request, Req.Response.new(status: 204)) end
      )

    options = [url: "/page", retry: false, plug: &Req.Test.transport_error(&1, :timeout)]
    assert {:ok, %{status: 204}} = Client.request(client, options)
    text = metrics(ctx)
    assert text =~ ~s(outcome="timeout"} 1)
    assert text =~ ~s(seconds_count{host="127.0.0.1",method="GET",status="204"} 1)
    refute text =~ "connection_failures_total{"
  end

  test "a failed retry setup leaves only the first attempt", ctx do
    client =
      Req.Request.append_request_steps(ctx.client,
        setup: fn request ->
          if request.private[:req_retry_count], do: raise("setup failed")
          request
        end
      )

    assert_raise RuntimeError, "setup failed", fn -> Client.request(client, url: "/retry") end
    text = metrics(ctx)
    assert text =~ ~s(outcome="503"} 1)
    refute text =~ "seconds_count{"
    refute text =~ "retries_total{"
  end

  test "an OS timeout is a timeout", ctx do
    assert {:error, %Req.TransportError{reason: :etimedout}} =
             Client.request(ctx.client,
               url: "/page",
               retry: false,
               plug: &Req.Test.transport_error(&1, :etimedout)
             )

    assert metrics(ctx) =~ ~s(outcome="timeout"} 1)
  end
end
