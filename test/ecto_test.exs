defmodule VennacorMetrics.EctoTest do
  use ExUnit.Case

  alias VennacorMetrics.{Ecto, Http, Instances, Settings}

  @options [prefixes: [[:one], [:two], [:one]], callbacks: [:outer, :inner]]
  @ten_ms System.convert_time_unit(10, :millisecond, :native)

  defmodule QueryPlug do
    def init(options), do: options

    def call(conn, _options) do
      for _ <- 1..2, do: :telemetry.execute([:endpoint_repo, :query], %{}, %{})
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  defmodule EndpointRouter do
    use Phoenix.Router

    get("/selected/:id", QueryPlug, [])
  end

  for endpoint <- [SelectedA, SelectedB] do
    defmodule endpoint do
      use Phoenix.Endpoint, otp_app: :vennacor_metrics

      plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
      plug(EndpointRouter)
    end
  end

  test "two Phoenix endpoints sharing query events keep separate request totals" do
    ecto = [prefixes: [[:endpoint_repo]]]
    a = Instances.start(endpoint: SelectedA, ecto: ecto, http_requests: true)
    b = Instances.start(endpoint: SelectedB, ecto: ecto)
    start_supervised!({SelectedA, server: false})
    start_supervised!({SelectedB, server: false})

    assert SelectedA.call(Plug.Test.conn(:get, "/selected/1"), []).status == 200
    count = ~s(db_queries_count{scope="request",name="/selected/:id"})
    sum = ~s(db_queries_sum{scope="request",name="/selected/:id"})

    duration =
      ~s(http_request_duration_seconds_count{method="GET",route="/selected/:id",status="200"})

    assert VennacorMetrics.render(a) =~ "#{count} 1\n"
    assert VennacorMetrics.render(a) =~ "#{sum} 2\n"
    refute VennacorMetrics.render(b) =~ count

    assert SelectedB.call(Plug.Test.conn(:get, "/selected/2"), []).status == 200
    assert VennacorMetrics.render(a) =~ "#{count} 1\n"
    assert VennacorMetrics.render(a) =~ "#{sum} 2\n"
    assert VennacorMetrics.render(a) =~ "#{duration} 1\n"
    assert VennacorMetrics.render(b) =~ "#{count} 1\n"
    assert VennacorMetrics.render(b) =~ "#{sum} 2\n"
    refute VennacorMetrics.render(b) =~ "http_request_duration_seconds"
  end

  test "failed and abandoned requests leave no query counts for another endpoint" do
    a = Instances.start(endpoint: SelectedA, ecto: @options, http_requests: true)
    b = Instances.start(endpoint: SelectedB, ecto: @options, http_requests: true)
    conn_a = selected_conn(SelectedA)
    conn_b = selected_conn(SelectedB)

    selected_event(:start, conn_a)
    query(:one, %{})
    :telemetry.execute([:phoenix, :error_rendered], %{}, %{conn: conn_a, status: 500})

    selected_event(:start, conn_a)
    for _ <- 1..3, do: query(:one, %{})
    key = {Http, a}
    old_start = System.monotonic_time() - System.convert_time_unit(11, :second, :native)
    Process.put(key, %{Process.get(key) | start: old_start})
    selected_event(:start, conn_b)
    query(:one, %{})
    selected_event(:stop, conn_b)
    selected_event(:stop, conn_a)

    for instance <- [a, b] do
      text = VennacorMetrics.render(instance)
      assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1\n)
      assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} 1\n)
    end

    assert VennacorMetrics.render(a) =~
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="500"} 1\n)

    refute VennacorMetrics.render(a) =~
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="200"})

    assert VennacorMetrics.render(b) =~
             ~s(http_request_duration_seconds_count{method="GET",route="unmatched",status="200"} 1\n)

    assert VennacorMetrics.render(b) =~
             ~s(http_request_duration_seconds_bucket{method="GET",route="unmatched",status="200",le="10"} 1\n)

    refute VennacorMetrics.render(b) =~ ~s(status="500")
  end

  test "a foreign start drops unfinished request jobs and restores the enclosing callback" do
    instance = Instances.start(endpoint: SelectedA, ecto: @options)

    operation(instance, :outer, fn ->
      selected_event(:start, selected_conn(SelectedA))
      job_event(:start, "Abandoned")
      query(:one, %{})
      selected_event(:start, selected_conn(SelectedB))
      query(:one, %{})
      job_event(:stop, "Abandoned")
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 1\n)
    refute text =~ ~s(scope="request")
    refute text =~ "Abandoned"
  end

  test "late events after restart leave the peer's active query scope intact" do
    opts = [endpoint: SelectedA, ecto: @options, http_requests: true]
    a = Instances.start(opts)
    b = Instances.start(endpoint: SelectedB, ecto: @options)
    conn_a = selected_conn(SelectedA)
    conn_b = selected_conn(SelectedB)
    parent = self()

    peer =
      Task.async(fn ->
        selected_event(:start, conn_b)
        query(:one, %{})
        send(parent, :peer_open)
        assert_receive :finish_peer
        query(:one, %{})
        selected_event(:stop, conn_b)
      end)

    assert_receive :peer_open
    selected_event(:start, conn_a)
    for _ <- 1..3, do: query(:one, %{})
    stop_supervised!(a)
    start_supervised!(Instances.spec(opts, a))
    selected_event(:stop, conn_a)
    refute VennacorMetrics.render(a) =~ "db_queries_count"
    refute VennacorMetrics.render(a) =~ "http_request_duration_seconds_count"

    selected_event(:start, conn_a)
    query(:one, %{})
    selected_event(:stop, conn_a)
    send(peer.pid, :finish_peer)
    Task.await(peer)

    for {instance, sum} <- [{a, 1}, {b, 2}] do
      text = VennacorMetrics.render(instance)
      assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1\n)
      assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} #{sum}\n)
    end
  end

  defp selected_conn(endpoint) do
    %{method: "GET", status: 200, private: %{phoenix_endpoint: endpoint}, request_path: "/"}
  end

  defp selected_event(event, conn) do
    :telemetry.execute([:phoenix, :endpoint, event], %{}, %{conn: conn})
  end

  test "combines distinct repo events and records known fields only" do
    instance = Instances.start(ecto: @options)
    query(:one, %{total_time: @ten_ms})

    assert :result ==
             operation(instance, :outer, fn ->
               query(
                 :one,
                 %{total_time: @ten_ms, queue_time: 0, query_time: @ten_ms, decode_time: 0},
                 3
               )

               query(:two, %{total_time: @ten_ms, query_time: @ten_ms}, 0)
               query(:one, %{total_time: @ten_ms, decode_time: @ten_ms})
               query(:other, %{total_time: @ten_ms})
               :result
             end)

    text = VennacorMetrics.render(instance)
    labels = ~s(scope="callback",name="outer")
    assert text =~ ~s(db_queries_sum{#{labels}} 3)
    assert text =~ ~s(db_queries_count{#{labels}} 1)
    assert text =~ ~s(db_query_duration_seconds_sum{#{labels}} 0.03)
    assert text =~ ~s(db_query_duration_seconds_bucket{#{labels},le="0.75"} 1\n)
    assert text =~ ~s(db_query_phase_seconds_bucket{#{labels},phase="decode",le="0.75"} 1\n)
    assert text =~ ~s(db_query_phase_seconds_sum{#{labels},phase="decode"} 0.01)
    assert text =~ ~s(db_query_contributors_sum{#{labels},field="decode"} 2)
    assert text =~ ~s(db_query_contributors_sum{#{labels},field="queue"} 1)
    assert text =~ ~s(db_query_phase_seconds_sum{#{labels},phase="queue"} 0.0)
    assert text =~ ~s(db_rows_sum{#{labels}} 3)
    assert text =~ ~s(db_query_contributors_sum{#{labels},field="rows"} 2)
  end

  test "isolates nested scopes and processes and omits unknown totals" do
    instance = Instances.start(ecto: @options)

    operation(instance, :outer, fn ->
      query(:one, %{})
      operation(instance, "inner", fn -> query(:one, %{total_time: @ten_ms}) end)
      Task.async(fn -> query(:two, %{total_time: @ten_ms}) end) |> Task.await()
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 1)
    assert text =~ ~s(db_queries_sum{scope="callback",name="inner"} 1)
    refute text =~ ~s(db_query_duration_seconds_count{scope="callback",name="outer"})
    refute text =~ ~s(db_rows_count{scope="callback",name="inner"})
  end

  test "records failure and restores the scope for the next operation" do
    instance = Instances.start(ecto: @options)

    assert_raise RuntimeError, "original", fn ->
      operation(instance, :outer, fn ->
        query(:one, %{total_time: @ten_ms})
        raise "original"
      end)
    end

    assert catch_throw(operation(instance, :outer, fn -> throw({:original, 1}) end)) ==
             {:original, 1}

    assert catch_exit(operation(instance, :outer, fn -> exit({:original, 2}) end)) ==
             {:original, 2}

    assert :empty == operation(instance, :inner, fn -> :empty end)
    query(:one, %{total_time: @ten_ms})

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="callback",name="outer"} 3)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 1)
    assert text =~ ~s(db_query_duration_seconds_sum{scope="callback",name="inner"} 0.0)
    assert text =~ ~s(db_query_contributors_sum{scope="callback",name="inner",field="decode"} 0)
    refute text =~ ~s(db_query_phase_seconds_count{scope="callback",name="inner")
    refute Process.get({Ecto, instance})
  end

  test "rejects malformed configuration and leaves disabled or unlisted callbacks alone" do
    for options <- [
          [prefixes: [:one]],
          [prefixes: [[:one, :query]]],
          [prefixes: [[]]],
          [prefixes: [[:one]], callbacks: [""]]
        ] do
      assert {:error, "ecto:" <> _} = Settings.check([ecto: options], __MODULE__)
    end

    disabled = Instances.start(ecto: false)
    assert :result == operation(disabled, :outer, fn -> :result end)
    refute VennacorMetrics.render(disabled) =~ "db_queries"

    instance = Instances.start(ecto: @options)
    assert :result == operation(instance, :other, fn -> :result end)
    refute VennacorMetrics.render(instance) =~ "db_queries_count"
  end

  test "a new request drops an unfinished scope and duplicate terminals do not record" do
    instance = Instances.start(ecto: @options)
    conn = %{method: "GET", status: 200, private: %{}, request_path: "/private/123"}

    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
    query(:one, %{total_time: @ten_ms})
    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})

    operation(instance, :inner, fn ->
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
      query(:one, %{total_time: @ten_ms})
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1)
    assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} 0)
    assert text =~ ~s(db_queries_sum{scope="callback",name="inner"} 1)
    refute text =~ "/private/123"
    refute text =~ "http_request_duration_seconds"
  end

  test "overlapping requests in different processes keep independent totals" do
    instance = Instances.start(ecto: @options)
    parent = self()

    requests =
      for {route, count} <- [{"/first", 1}, {"/second", 3}] do
        Task.async(fn ->
          conn = %{method: "GET", status: 200, private: %{}, request_path: route}
          :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})

          :telemetry.execute([:phoenix, :router_dispatch, :start], %{}, %{
            conn: conn,
            route: route,
            plug: __MODULE__
          })

          for _ <- 1..count, do: query(:one, %{total_time: @ten_ms})
          send(parent, {:open, self()})

          assert_receive :complete, 5000
          :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
        end)
      end

    for %{pid: pid} <- requests, do: assert_receive({:open, ^pid}, 5000)
    for %{pid: pid} <- requests, do: send(pid, :complete)
    Task.await_many(requests)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="request",name="/first"} 1\n)
    assert text =~ ~s(db_queries_count{scope="request",name="/second"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="request",name="/first"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="request",name="/second"} 3\n)
  end

  test "a synchronous request preserves its enclosing callback" do
    instance = Instances.start(ecto: @options)
    conn = %{method: "GET", status: 200, private: %{}, request_path: "/nested"}

    operation(instance, :outer, fn ->
      query(:one, %{})
      :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
      query(:one, %{})
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
      query(:one, %{})
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} 1\n)
    assert text =~ ~s(db_queries_count{scope="callback",name="outer"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 2\n)
    refute Process.get({Ecto, instance})
  end

  test "a synchronous request preserves its enclosing job" do
    instance = Instances.start(ecto: @options)
    conn = %{method: "GET", status: 200, private: %{}, request_path: "/nested"}

    job_event(:start, "Outer")
    query(:one, %{})
    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
    query(:one, %{})
    :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
    query(:one, %{})
    job_event(:stop, "Outer")

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="job",name="Outer"} 2\n)
    refute Process.get({Ecto, instance})
  end

  test "request stop lets its nested job finish, and the next start clears abandoned jobs" do
    instance = Instances.start(ecto: @options)
    conn = %{method: "GET", status: 200, private: %{}, request_path: "/nested"}
    start = fn -> :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn}) end
    stop = fn -> :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn}) end

    start.()
    job_event(:start, "Live")
    query(:one, %{})
    stop.()
    query(:one, %{})
    job_event(:stop, "Live")

    for _ <- 1..3 do
      start.()
      job_event(:start, "Abandoned")
      query(:one, %{})
      stop.()
    end

    start.()
    stop.()

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="job",name="Live"} 2\n)
    assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 5\n)
    refute text =~ "Abandoned"
    refute Process.get({Ecto, instance})
  end

  test "replacing an unfinished request drops its unfinished jobs" do
    instance = Instances.start(ecto: @options)
    conn = %{method: "GET", status: 200, private: %{}, request_path: "/nested"}

    operation(instance, :outer, fn ->
      for _ <- 1..3 do
        :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
        job_event(:start, "Abandoned")
        query(:one, %{})
      end

      :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{conn: conn})
      :telemetry.execute([:phoenix, :endpoint, :stop], %{}, %{conn: conn})
      query(:one, %{})
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="request",name="unmatched"} 1\n)
    assert text =~ ~s(db_queries_sum{scope="request",name="unmatched"} 0\n)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 1\n)
    refute text =~ "Abandoned"
    refute Process.get({Ecto, instance})
  end

  test "nested jobs without insert spans preserve live parents" do
    instance = Instances.start(ecto: @options)
    job_event(:start, "Outer")
    query(:one, %{})
    job_event(:start, "Inner")
    query(:one, %{})
    job_event(:stop, "Inner")
    query(:one, %{})
    job_event(:stop, "Outer")

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="job",name="Outer"} 2\n)
    assert text =~ ~s(db_queries_sum{scope="job",name="Inner"} 1\n)
    refute Process.get({Ecto, instance})
  end

  test "a synchronous callback closes any unfinished job it started" do
    instance = Instances.start(ecto: @options)

    operation(instance, :outer, fn ->
      query(:one, %{})
      operation(instance, :inner, fn -> job_event(:start, "Unfinished") end)
      query(:one, %{})
    end)

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="callback",name="outer"} 2\n)
    refute text =~ "Unfinished"
    refute Process.get({Ecto, instance})
  end

  defp job_event(event, worker) do
    :telemetry.execute([:oban, :job, event], %{}, %{
      conf: %{name: Oban},
      job: %{worker: worker, attempt: 1}
    })
  end

  defp operation(instance, name, function),
    do: Ecto.with_operation(name, function, instance: instance)

  defp query(repo, times, rows \\ nil) do
    :telemetry.execute([repo, :query], times, %{result: {:ok, %{num_rows: rows}}})
  end
end

defmodule VennacorMetrics.EctoIntegrationTest do
  use ExUnit.Case

  alias VennacorMetrics.{Ecto, Instances, ObanApp, PhoenixApp}
  alias ObanApp.Repo
  alias PhoenixApp.Endpoint

  @moduletag :postgres
  @moduletag :capture_log

  defmodule Worker do
    use Oban.Worker

    @impl true
    def perform(%{args: %{"nested" => true}, conf: conf}) do
      ObanApp.sql(:ecto_metrics_repo, "SELECT 1")
      {:ok, _} = Oban.Engine.insert_job(conf, new(%{}), [])
      ObanApp.sql(:ecto_metrics_repo, "SELECT 2")
      :ok
    end

    def perform(_job) do
      ObanApp.sql(:ecto_metrics_repo, "SELECT 1")
      :ok
    end
  end

  setup do
    for {repo, prefix} <- [ecto_metrics_repo: :first_ecto, ecto_metrics_second_repo: :second_ecto] do
      start_supervised!(
        Supervisor.child_spec(
          {Repo,
           name: repo,
           url: System.fetch_env!("DATABASE_URL"),
           telemetry_prefix: [prefix],
           log: false},
          id: repo
        )
      )
    end

    :ok
  end

  for adapter <- [Bandit.PhoenixAdapter, Phoenix.Endpoint.Cowboy2Adapter] do
    test "#{inspect(adapter)} accounts for the Phoenix request window" do
      http_options =
        if unquote(adapter) == Bandit.PhoenixAdapter,
          do: [response_size: true, outcomes: true],
          else: false

      instance = Instances.start(ecto: [prefixes: [[:first_ecto]]], http_requests: http_options)

      options =
        Keyword.put(
          PhoenixApp.options(unquote(adapter), instance),
          :database_repo,
          :ecto_metrics_repo
        )

      start_supervised!({Endpoint, options})
      observer = self()

      attach([[:first_ecto, :query]], fn _, _, %{options: options} ->
        send(observer, {:query, self(), options[:database_marker]})
      end)

      for {path, route, markers} <- [
            {"/database", "/database", [:before, :after]},
            {"/database-late", "/database-late", [:before, :after]},
            {"/error", "/error", [:error_page]},
            {"/forbidden", "unmatched", [:error_page]},
            {"/database-halt", "unmatched", [:before]}
          ] do
        {:ok, {address, port}} = Endpoint.server_info(:http)
        {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false])
        :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nhost: localhost\r\n\r\n")
        assert {:ok, "HTTP/1.1 " <> _} = :gen_tcp.recv(socket, 0, 5000)
        assert_receive {:over, pid}, 5000

        for marker <- markers, do: assert_receive({:query, ^pid, ^marker})
        refute_received {:query, ^pid, _}
        :gen_tcp.close(socket)

        count = if path == "/database-halt", do: 2, else: 1
        text = VennacorMetrics.render(instance)
        assert text =~ ~s(db_queries_count{scope="request",name="#{route}"} #{count}\n)
        assert text =~ ~s(db_queries_sum{scope="request",name="#{route}"} #{count}\n)

        assert_http_metrics(http_options, path, text)
      end
    end
  end

  defp assert_http_metrics([response_size: true, outcomes: true], "/database", text) do
    labels = ~s(method="GET",route="/database",status="200")
    assert text =~ ~s(http_request_duration_seconds_count{#{labels}} 1\n)
    assert text =~ ~s(http_response_size_bytes_sum{#{labels}} 2\n)

    assert text =~
             ~s(http_request_outcomes_total{method="GET",route="/database",status_class="2xx",outcome="response"} 1\n)
  end

  defp assert_http_metrics(_options, _path, _text), do: :ok

  test "counts transaction, failed query and both repos against independent events" do
    instance =
      Instances.start(ecto: [prefixes: [[:first_ecto], [:second_ecto]], callbacks: [:db]])

    observer = self()

    attach([[:first_ecto, :query], [:second_ecto, :query]], fn _, measurements, metadata ->
      send(observer, {:query, self(), measurements, metadata.result})
    end)

    Ecto.with_operation(
      :db,
      fn ->
        Repo.put_dynamic_repo(:ecto_metrics_repo)

        assert {:ok, :ok} =
                 Repo.transaction(fn ->
                   ObanApp.sql(:ecto_metrics_repo, "SELECT 1")
                   :ok
                 end)

        ObanApp.sql(:ecto_metrics_second_repo, "SELECT 1")
        assert {:error, _} = Elixir.Ecto.Adapters.SQL.query(:ecto_metrics_repo, "SELECT 1/0")
      end,
      instance: instance
    )

    pid = self()

    events =
      for _ <- 1..5 do
        assert_receive {:query, ^pid, measurements, result}
        {measurements, result}
      end

    refute_received {:query, ^pid, _, _}
    assert Enum.count(events, fn {_, result} -> match?({:error, _}, result) end) == 1
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_sum{scope="callback",name="db"} 5)
    assert text =~ ~s(db_rows_sum{scope="callback",name="db"} 2)
    assert text =~ ~s(db_query_contributors_sum{scope="callback",name="db",field="rows"} 2)

    labels = ~s(scope="callback",name="db")
    native = System.convert_time_unit(1, :second, :native)
    totals = for {measurements, _} <- events, do: measurements.total_time

    assert_in_delta sample(text, "db_query_duration_seconds", labels),
                    Enum.sum(totals) / native,
                    1.0e-9

    for {field, key} <- [queue: :queue_time, execution: :query_time, decode: :decode_time] do
      values = for {%{^key => value}, _} <- events, is_integer(value), value >= 0, do: value

      assert sample(text, "db_query_contributors", labels <> ~s(,field="#{field}")) ==
               length(values)

      phase_labels = labels <> ~s(,phase="#{field}")

      if values == [] do
        refute text =~ "db_query_phase_seconds_sum{" <> phase_labels <> "}"
      else
        assert_in_delta sample(text, "db_query_phase_seconds", phase_labels),
                        Enum.sum(values) / native,
                        1.0e-9
      end
    end
  end

  test "accounts for a real Oban attempt using the worker process events" do
    instance = Instances.start(ecto: [prefixes: [[:first_ecto]]])
    repo = :ecto_metrics_repo
    prefix = "ecto_metrics_jobs"
    ObanApp.migrate(repo, prefix)
    oban = ObanApp.start_oban(repo, prefix: prefix, queues: [default: 1])
    observer = self()
    worker = Oban.Worker.to_string(Worker)

    attach([[:oban, :job, :start], [:first_ecto, :query], [:oban, :job, :stop]], fn event,
                                                                                    _,
                                                                                    metadata ->
      case event do
        [:oban, :job, :start] when metadata.job.worker == worker ->
          Process.put({__MODULE__, observer}, 0)

        [:first_ecto, :query] ->
          if count = Process.get({__MODULE__, observer}) do
            Process.put({__MODULE__, observer}, count + 1)
          end

        [:oban, :job, :stop] when metadata.job.worker == worker ->
          send(observer, {:finished, Process.delete({__MODULE__, observer})})

        _ ->
          :ok
      end
    end)

    assert {:ok, _} = Oban.insert(oban, Worker.new(%{}))
    assert_receive {:finished, count}, 5000
    assert count > 0

    assert eventually(fn ->
             VennacorMetrics.render(instance) =~
               ~s(db_queries_sum{scope="job",name="#{worker}"} #{count}\n)
           end)
  end

  test "a nested inline Oban job preserves its parent's query counts" do
    instance = Instances.start(ecto: [prefixes: [[:first_ecto]]])
    oban = ObanApp.start_oban(:ecto_metrics_repo, engine: Oban.Engines.Inline, queues: [])
    assert {:ok, _} = Oban.insert(oban, Worker.new(%{nested: true}))

    worker = Oban.Worker.to_string(Worker)
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="job",name="#{worker}"} 2\n)
    assert text =~ ~s(db_queries_sum{scope="job",name="#{worker}"} 3\n)
    assert text =~ ~s(db_queries_bucket{scope="job",name="#{worker}",le="1"} 1\n)
  end

  test "an inline testing override cleans up an insertion without a job terminal event" do
    instance = Instances.start(ecto: [prefixes: [[:first_ecto]]])
    conf = Oban.Config.new(repo: Repo, testing: :manual, insert_trigger: false)

    Oban.Testing.with_testing_mode(:inline, fn ->
      assert_raise RuntimeError, fn ->
        unknown = Oban.Job.new(%{}, worker: "MissingDatabaseWorker")
        Oban.Engine.insert_job(conf, unknown, [])
      end

      refute Process.get({Ecto, instance})
      assert {:ok, _} = Oban.Engine.insert_job(conf, Worker.new(%{nested: true}), [])
    end)

    worker = Oban.Worker.to_string(Worker)
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(db_queries_count{scope="job",name="#{worker}"} 2\n)
    assert text =~ ~s(db_queries_sum{scope="job",name="#{worker}"} 3\n)
    refute text =~ "MissingDatabaseWorker"
    refute Process.get({Ecto, instance})
  end

  defp sample(text, metric, labels) do
    prefix = metric <> "_sum{" <> labels <> "} "
    line = text |> String.split("\n") |> Enum.find(&String.starts_with?(&1, prefix))
    assert line, "missing sample #{prefix}"
    {value, ""} = line |> String.replace_prefix(prefix, "") |> Float.parse()
    value
  end

  defp attach(events, fun) do
    id = make_ref()
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle/4, fun)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def handle(event, measurements, metadata, fun), do: fun.(event, measurements, metadata)

  defp eventually(fun, tries \\ 100)
  defp eventually(_fun, 0), do: false
  defp eventually(fun, tries), do: fun.() || (Process.sleep(10) && eventually(fun, tries - 1))
end
