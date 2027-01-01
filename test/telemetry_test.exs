defmodule VennacorMetrics.TelemetryTest do
  use ExUnit.Case

  import Telemetry.Metrics
  import VennacorMetrics.Instances, only: [logged: 1]

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Fake
  alias VennacorMetrics.Instances
  alias VennacorMetrics.Testing

  @moduletag :capture_log

  @fixtures Path.join(__DIR__, "fixtures")

  defp start(definitions, options \\ []),
    do: Instances.start([telemetry: definitions] ++ Keyword.put_new(options, :mistakes, :raise))

  defp send_event(measurements, metadata \\ %{}),
    do: :telemetry.execute([:shop, :order], measurements, metadata)

  defp samples(instance), do: instance |> VennacorMetrics.render() |> samples_of()

  defp samples_of(text) do
    for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#"), do: line
  end

  defp handlers(instance) do
    for %{id: {VennacorMetrics, ^instance, _} = id} <- :telemetry.list_handlers([]), do: id
  end

  defp error(options) do
    assert {:error, message} = VennacorMetrics.start_link(options, :telemetry_settings_test)
    assert handlers(:telemetry_settings_test) == []
    message
  end

  test "counts each failed callback independently of logging and survives reporter failure" do
    definition =
      last_value("shop.order.value", measurement: fn values -> Map.fetch!(values, :value) end)

    instance = start([definition], diagnostics: true)

    assert [_] =
             logged(fn ->
               send_event(%{})
               send_event(%{})
             end)

    send_event(%{value: "bad"})
    send_event(%{value: 4})
    assert ~s(metrics_dropped_writes_total{reason="callback"} 2) in samples(instance)
    assert ~s(metrics_dropped_writes_total{reason="invalid"} 1) in samples(instance)
    assert "shop_order_value 4" in samples(instance)
    %{table: table, owner: owner} = VennacorMetrics.Instance.config(instance)

    :sys.replace_state(owner, fn state ->
      :ets.delete(table)
      state
    end)

    assert [_] =
             logged(fn ->
               send_event(%{})
               send_event(%{})
             end)

    assert [_] = handlers(instance)
  end

  describe "the kinds" do
    test "selected summaries observe converted durations with filters and tags" do
      definition =
        summary("shop.order.duration",
          unit: {:native, :second},
          tags: [:status],
          tag_values: fn metadata -> %{status: metadata.code} end,
          keep: fn metadata -> metadata.keep end,
          reporter_options: [prometheus_type: :histogram, buckets: [0.2, 0.5]]
        )

      instance = start([definition])

      for ms <- [100, 300],
          do:
            send_event(%{duration: System.convert_time_unit(ms, :millisecond, :native)}, %{
              code: 200,
              keep: true
            })

      send_event(%{}, %{code: 200, keep: true})
      send_event(%{duration: nil}, %{code: 200, keep: true})
      send_event(%{duration: 1}, %{code: 200, keep: false})
      result = samples(instance)
      assert ~s(shop_order_duration_bucket{status="200",le="0.2"} 1) in result
      assert ~s(shop_order_duration_bucket{status="200",le="0.5"} 2) in result
      assert ~s(shop_order_duration_bucket{status="200",le="+Inf"} 2) in result
      assert ~s(shop_order_duration_count{status="200"} 2) in result
      assert ~s(shop_order_duration_sum{status="200"} 0.4) in result
      Testing.fake(instance: instance)

      send_event(%{duration: System.convert_time_unit(300, :millisecond, :native)}, %{
        code: 200,
        keep: true
      })

      assert [%{operation: :observe, value: value}] = Fake.calls({instance, self()})
      assert_in_delta value, 0.3, 1.0e-9
    end

    test "selected summaries reject missing buckets and duplicate subscriptions" do
      selected =
        summary("shop.order.price", reporter_options: [prometheus_type: :histogram, buckets: [1]])

      missing = summary("shop.order.price", reporter_options: [prometheus_type: :histogram])

      assert error(telemetry: [counter("shop.order.count"), missing]) =~
               "requires explicit buckets"

      distribution = distribution("shop.order.price", reporter_options: [buckets: [1]])

      for definitions <- [
            [selected, distribution],
            [distribution, selected],
            [selected, selected]
          ] do
        assert error(telemetry: definitions) =~ "duplicate subscriptions"
      end

      invalid =
        summary("shop.order.price",
          reporter_options: [prometheus_type: :histogram, buckets: [2, 1]]
        )

      assert error(telemetry: [invalid]) =~ "buckets must be finite and ascending"

      instance = start([summary("shop.order.price"), distribution])
      send_event(%{price: 0.5})
      assert "shop_order_price_count 1" in samples(instance)

      other =
        summary("shop.order.price",
          event_name: [:shop, :other],
          reporter_options: [prometheus_type: :histogram, buckets: [1]]
        )

      start([selected, other])
    end

    test "selected summaries cannot duplicate enabled built-in subscriptions" do
      for {setting, name, events} <- [
            {{:http_requests, [response_size: true]}, "http_response_size_bytes",
             [[:phoenix, :endpoint, :stop]]},
            {{:http_requests, [outcomes: true]}, "http_request_outcomes_total",
             [[:phoenix, :endpoint, :stop], [:phoenix, :error_rendered]]},
            {{:http_requests, true}, "http_request_duration_seconds",
             [[:phoenix, :endpoint, :stop], [:phoenix, :error_rendered]]},
            {{:jobs, true}, "queue_job_duration_seconds",
             [[:oban, :job, :stop], [:oban, :job, :exception]]},
            {{:jobs, true}, "queue_job_wait_seconds",
             [[:oban, :job, :stop], [:oban, :job, :exception]]}
          ],
          event <- events,
          namespace <- ["", "app"] do
        exported = if namespace == "", do: name, else: namespace <> "_" <> name

        selected =
          summary(exported,
            event_name: event,
            reporter_options: [prometheus_type: :histogram, buckets: [1]]
          )

        assert error([
                 setting,
                 telemetry: [counter("shop.order.count"), selected],
                 namespace: namespace
               ]) =~ "duplicate subscriptions"
      end

      [http] = VennacorMetrics.Http.definitions(%{buckets: [0.123]})

      selected =
        summary("http_request_duration_seconds",
          event_name: [:other],
          tags: http.options[:labels],
          reporter_options: [prometheus_type: :histogram, buckets: http.options[:buckets]]
        )

      start([selected], http_requests: [buckets: [0.123]])
      assert error(telemetry: [selected], http_requests: true) =~ "already defined differently"
    end

    test "size subscriptions only overlap endpoint stop when enabled" do
      [_, size] = VennacorMetrics.Http.definitions(%{response_size: true})

      selected =
        summary(size.name,
          event_name: [:phoenix, :error_rendered],
          tags: size.options[:labels],
          reporter_options: [prometheus_type: :histogram, buckets: size.options[:buckets]]
        )

      start([selected], http_requests: [response_size: true])
      start([%{selected | event_name: [:phoenix, :endpoint, :stop]}], http_requests: true)
    end

    test "a counter adds 1 for each event, whatever it measures" do
      instance = start([counter("shop.order.count", description: "Orders")])
      for measurements <- [%{}, %{count: 5}, %{count: "x"}], do: send_event(measurements)

      assert VennacorMetrics.render(instance) == """
             # TYPE shop_order_count counter
             # HELP shop_order_count Orders
             shop_order_count 3

             """
    end

    test "a counter never calls its measurement" do
      instance = start([counter("shop.order.count", measurement: fn _ -> raise "secret" end)])
      assert logged(fn -> send_event(%{}) end) == []
      assert samples(instance) == ["shop_order_count 1"]
    end

    test "a sum adds up, also after a decimal" do
      instance = start([sum("shop.order.items")])
      for items <- [2, 0.5, 3], do: send_event(%{items: items})
      assert samples(instance) == ["shop_order_items 5.5"]
      assert VennacorMetrics.render(instance) =~ "# TYPE shop_order_items counter\n"
    end

    test "a sum refuses a negative value" do
      instance = start([sum("shop.order.items")])
      send_event(%{items: 2})

      assert logged(fn -> send_event(%{items: -1}) end) ==
               ["counter [shop_order_items] cannot go down"]

      send_event(%{items: 1})
      assert samples(instance) == ["shop_order_items 3"]
    end

    test "a sum with the type gauge can go down" do
      instance = start([sum("shop.order.open", reporter_options: [prometheus_type: :gauge])])
      assert logged(fn -> for open <- [2, -5], do: send_event(%{open: open}) end) == []
      assert samples(instance) == ["shop_order_open -3"]
      assert VennacorMetrics.render(instance) =~ "# TYPE shop_order_open gauge\n"
    end

    test "a last value replaces" do
      instance = start([last_value("shop.order.open")])
      for open <- [2, 7, -1.5], do: send_event(%{open: open})
      assert samples(instance) == ["shop_order_open -1.5"]
      assert VennacorMetrics.render(instance) =~ "# TYPE shop_order_open gauge\n"
    end

    test "a distribution uses its own buckets, or the default ones" do
      instance =
        start(
          [
            distribution("shop.order.price", reporter_options: [buckets: [1, 10]]),
            distribution("shop.order.items")
          ],
          default_buckets: [5]
        )

      send_event(%{price: 3, items: 5})

      assert Enum.sort(samples(instance)) == [
               ~s(shop_order_items_bucket{le="+Inf"} 1),
               ~s(shop_order_items_bucket{le="5"} 1),
               "shop_order_items_count 1",
               "shop_order_items_sum 5",
               ~s(shop_order_price_bucket{le="+Inf"} 1),
               ~s(shop_order_price_bucket{le="1"} 0),
               ~s(shop_order_price_bucket{le="10"} 1),
               "shop_order_price_count 1",
               "shop_order_price_sum 3"
             ]
    end

    test "summaries are skipped, with one report" do
      definitions = [
        summary("shop.order.price"),
        counter("shop.order.count"),
        summary([:shop, :order, :items])
      ]

      logged =
        logged(fn ->
          instance = start(definitions)
          send_event(%{price: 1})
          assert samples(instance) == ["shop_order_count 1"]
          assert [_] = handlers(instance)
        end)

      assert logged == [
               "telemetry summaries are not supported and were skipped: " <>
                 "shop_order_price, shop_order_items"
             ]
    end
  end

  test "characters of a description that prometheus refuses become question marks" do
    for {description, help} <- [
          {"Déjà vu, 5 µs", "Déjà vu, 5 µs"},
          {"Price in € — all 日本", "Price in ? ? all ??"},
          {"a\0b\u0085", "a?b?"}
        ] do
      instance = start([counter("shop.order.count", description: description)])
      assert VennacorMetrics.render(instance) =~ "# HELP shop_order_count #{help}\n"
      stop_supervised!(instance)
    end
  end

  describe "names and labels" do
    test "keep the name, and put default labels after the tags in their order" do
      instance =
        start([counter("shop.order.count", tags: [:status, :country, "app"])],
          namespace: "mailer",
          default_labels: [environment: "test"]
        )

      send_event(%{}, %{:country => :nl, :status => nil, "app" => 1, :other => "x"})

      assert samples(instance) ==
               [~s(shop_order_count{status="",country="nl",app="1",environment="test"} 1)]
    end

    test "tag values come from the function" do
      tag_values = fn %{conn: conn} -> %{status: conn.status, other: "x"} end
      instance = start([counter("shop.order.count", tags: [:status], tag_values: tag_values)])
      send_event(%{}, %{conn: %{status: 200}, status: "raw"})
      assert samples(instance) == [~s(shop_order_count{status="200"} 1)]
    end

    test "measurements come from a function with one or two arguments, or from any key" do
      instance =
        start([
          sum("shop.order.a", measurement: fn measurements -> measurements.items * 2 end),
          sum("shop.order.b",
            measurement: fn %{items: items}, %{price: price} -> items * price end
          ),
          sum("shop.order.c", measurement: "total")
        ])

      send_event(%{:items => 3, "total" => 4}, %{price: 5})

      assert Enum.sort(samples(instance)) ==
               ["shop_order_a 6", "shop_order_b 15", "shop_order_c 4"]
    end

    test "units are converted" do
      instance =
        start([
          last_value("shop.order.seconds", unit: {:millisecond, :second}),
          last_value("shop.order.kilobytes",
            unit: {:byte, :kilobyte},
            measurement: fn measurements -> measurements.size end
          )
        ])

      send_event(%{seconds: 1500, size: 2500})

      assert Enum.sort(samples(instance)) == [
               "shop_order_kilobytes 2.5",
               "shop_order_seconds 1.5"
             ]
    end

    test "keep and drop choose events by metadata, or by metadata and measurements" do
      instance =
        start([
          counter("shop.order.a", keep: &(&1.country == "nl")),
          counter("shop.order.b", keep: &(&1.country == "nl" and &2.items > 1)),
          counter("shop.order.c", drop: &(&1.country == "nl")),
          counter("shop.order.d", drop: &(&1.country == "nl" and &2.items > 1))
        ])

      for {country, items} <- [{"nl", 1}, {"nl", 2}, {"nl", 3}, {"be", 2}],
          do: send_event(%{items: items}, %{country: country})

      assert Enum.sort(samples(instance)) ==
               ["shop_order_a 3", "shop_order_b 2", "shop_order_c 1", "shop_order_d 2"]
    end

    test "an event that is not kept is not looked at further" do
      raising = fn _ -> raise "secret" end

      instance =
        start([
          sum("shop.order.items",
            keep: fn _ -> false end,
            measurement: raising,
            tag_values: raising
          )
        ])

      assert logged(fn -> send_event(%{}) end) == []
      assert samples(instance) == ["shop_order_items 0"]
    end
  end

  describe "a measurement that is missing" do
    test "is skipped without a report, except by a counter" do
      kinds = [
        sum: &sum/2,
        last: &last_value/2,
        distribution: &distribution/2,
        counter: &counter/2
      ]

      definitions =
        for {kind, define} <- kinds,
            {form, options} <- [
              plain: [],
              unit: [unit: {:millisecond, :second}],
              function: [measurement: fn measurements -> measurements[:idle] end]
            ] do
          define.("shop.order.#{kind}_#{form}", options ++ [measurement: :idle, tags: [:id]])
        end

      instance = start(definitions)

      logged =
        logged(fn ->
          send_event(%{}, %{id: 1})
          send_event(%{idle: nil}, %{id: 1})
        end)

      assert logged == []

      assert Enum.sort(samples(instance)) == [
               ~s(shop_order_counter_function{id="1"} 2),
               ~s(shop_order_counter_plain{id="1"} 2),
               ~s(shop_order_counter_unit{id="1"} 2)
             ]
    end
  end

  describe "a bad event" do
    @failed "telemetry metric [shop_order_items] lost a value: one of its functions failed"
    @no_number "telemetry metric [shop_order_items] lost a value: it was not a number"
    @no_tag "telemetry metric [shop_order_items] lost a value: the event had no tag [id]"

    test "loses only its own value and is reported" do
      failures = [
        fn -> raise "secret" end,
        fn -> throw("secret") end,
        fn -> exit("secret") end,
        fn -> :erlang.error({:secret, self()}) end
      ]

      functions =
        for fail <- failures,
            option <- [
              [keep: fn _ -> fail.() end],
              [keep: fn _, _ -> fail.() end],
              [tag_values: fn _ -> fail.() end],
              [measurement: fn _ -> fail.() end],
              [measurement: fn _, _ -> fail.() end]
            ],
            do: {option, %{items: 1}, %{id: 1}, @failed}

      others = [
        {[], %{items: :infinity}, %{id: 1}, @no_number},
        {[], %{items: "secret"}, %{id: 1}, @no_number},
        {[], %{items: false}, %{id: 1}, @no_number},
        {[unit: {:second, :millisecond}], %{items: "secret"}, %{id: 1}, @failed},
        {[unit: {:second, :millisecond}], %{items: 1.0e308}, %{id: 1}, @failed},
        {[], %{items: 1.0e300}, %{id: 1},
         "metric [shop_order_items] only takes numbers between -1e290 and 1e290"},
        {[], %{items: 1}, %{secret: 1}, @no_tag},
        {[tag_values: fn _ -> :secret end], %{items: 1}, %{id: 1}, @failed},
        {[], %{items: 1}, %{id: {:secret}},
         "metric [shop_order_items]: label [id] cannot be turned into text"}
      ]

      for {options, measurements, metadata, message} <- functions ++ others do
        instance =
          start([
            sum("shop.order.items", [tags: [:id]] ++ options),
            counter("shop.order.count")
          ])

        logged = logged(fn -> assert send_event(measurements, metadata) == :ok end)
        assert logged == [message]
        assert samples(instance) == ["shop_order_count 1"]
        assert length(handlers(instance)) == 2
        stop_supervised!(instance)
      end
    end

    test "never removes a handler" do
      measurement = fn
        %{items: :raise} -> raise "secret"
        %{items: :throw} -> throw("secret")
        %{items: :exit} -> exit("secret")
        %{items: items} -> items
      end

      definitions =
        for {kind, define} <- [sum: &sum/2, last: &last_value/2, distribution: &distribution/2] do
          define.("shop.order.#{kind}",
            measurement: measurement,
            tags: [:id],
            reporter_options: [buckets: [1]]
          )
        end

      instance = start(definitions ++ [counter("shop.order.count", tags: [:id])])
      attached = handlers(instance)
      assert length(attached) == 4

      logged(fn ->
        for _ <- 1..200, items <- [:raise, :throw, :exit, "secret", -1.0e300] do
          send_event(%{items: items}, %{id: self()})
        end
      end)

      assert handlers(instance) == attached
      send_event(%{items: 1}, %{id: 1})

      assert Enum.sort(samples(instance)) == [
               ~s(shop_order_count{id="1"} 1),
               ~s(shop_order_distribution_bucket{id="1",le="+Inf"} 1),
               ~s(shop_order_distribution_bucket{id="1",le="1"} 1),
               ~s(shop_order_distribution_count{id="1"} 1),
               ~s(shop_order_distribution_sum{id="1"} 1),
               ~s(shop_order_last{id="1"} 1),
               ~s(shop_order_sum{id="1"} 1)
             ]
    end
  end

  describe "definitions of one name" do
    test "direct calls and events share limits under either name" do
      definitions = [counter("shop.order.count", tags: [:id])]

      options = [
        namespace: "shop",
        metrics: [Definition.counter(:order_count, "", labels: [:id])]
      ]

      limits = [max_series: 1, allowed_values: [id: [1, 2]]]

      assert error(
               [
                 telemetry: definitions,
                 local_limits: [order_count: limits, shop_order_count: limits]
               ] ++ options
             ) == "duplicate local limit"

      instance = start(definitions, [local_limits: [shop_order_count: limits]] ++ options)

      messages = [
        "metric [order_count]: label value is not allowed",
        "metric [order_count]: local series limit reached"
      ]

      events = fn ->
        send_event(%{}, %{id: "secret"})
        VennacorMetrics.record(instance, :inc, :order_count, 1, id: "1")
        send_event(%{}, %{id: 2})
        send_event(%{}, %{id: 1})
      end

      assert logged(events) == messages
      assert samples(instance) == [~s(shop_order_count{id="1"} 2)]

      Testing.fake(instance: instance)
      assert logged(events) == []
      Testing.assert_incremented(:shop_order_count, instance: instance, by: 2)
      assert Fake.stop({instance, self()}) == messages
    end

    test "share a metric when they agree" do
      instance =
        start(
          [
            sum("shop.jobs.total", event_name: [:shop, :a], measurement: :jobs, tags: [:queue]),
            counter("shop.jobs.total", event_name: [:shop, :b], tags: [:queue])
          ],
          namespace: "shop",
          metrics: [Definition.counter(:jobs_total, "Jobs", labels: [:queue])]
        )

      :telemetry.execute([:shop, :a], %{jobs: 3}, %{queue: "mail"})
      :telemetry.execute([:shop, :b], %{}, %{queue: "mail"})
      VennacorMetrics.record(instance, :inc, :jobs_total, 1, queue: "mail")
      VennacorMetrics.record(instance, :inc, :shop_jobs_total, 1, queue: "mail")

      assert samples(instance) == [~s(shop_jobs_total{queue="mail"} 6)]

      Testing.fake(instance: instance)
      :telemetry.execute([:shop, :b], %{}, %{queue: "mail"})

      for name <- [:jobs_total, :shop_jobs_total],
          do: Testing.assert_incremented(name, by: 1, labels: [queue: "mail"], instance: instance)
    end

    test "stop the start when they differ" do
      count = counter("shop.jobs.total", tags: [:queue])
      differs = "metric [shop_jobs_total] is already defined differently"

      for other <- [
            last_value("shop.jobs.total", tags: [:queue]),
            counter("shop.jobs.total"),
            counter("shop.jobs.total", tags: [:queue, :result])
          ],
          definitions <- [[count, other], [other, count]],
          do: assert(error(telemetry: definitions) == differs)

      buckets = &distribution("shop.jobs.total", reporter_options: [buckets: &1])
      assert error(telemetry: [buckets.([1]), buckets.([2])]) == differs

      assert error(
               telemetry: [count],
               namespace: "shop",
               metrics: [Definition.counter(:jobs_total, "Jobs")]
             ) == differs
    end

    test "stop the start when a metric has the short name" do
      assert error(
               telemetry: [counter("jobs.total", event_name: [:shop])],
               namespace: "shop",
               metrics: [Definition.counter(:jobs_total, "Jobs")]
             ) == "metric [jobs_total] is already defined differently"

      assert error(
               telemetry: [counter("jobs.total", event_name: [:shop])],
               shared: [url: "redis://localhost", namespace: ""],
               metrics: [Definition.counter(:jobs_total, "Jobs", shared: true)]
             ) == "metric [jobs_total] is already defined differently"
    end

    test "stop the start when one is the series of a histogram" do
      assert error(
               telemetry: [counter("shop.wait.count")],
               namespace: "shop",
               metrics: [Definition.histogram(:wait, "Wait")]
             ) == "metric [shop_wait_count] has the name of a series of histogram [wait]"

      start([counter("wait.count")],
        namespace: "shop",
        metrics: [Definition.histogram(:wait, "Wait")]
      )
    end
  end

  test "refuses definitions that cannot work" do
    count = &counter("shop.order.count", &1)

    for {definitions, message} <- [
          {:none, "telemetry must be a list of definitions"},
          {[count.([]) | :none], "telemetry must be a list of definitions"},
          {[:none], "telemetry can only hold Telemetry.Metrics definitions"},
          {[Definition.counter(:a, "")], "telemetry can only hold Telemetry.Metrics definitions"},
          {[counter("shop.order-count")], "invalid metric name [shop_order-count]"},
          {[count.(tags: ["a b"])], "metric [shop_order_count]: invalid label name [a b]"},
          {[count.(tags: [:a, :a])], "metric [shop_order_count]: label [a] is listed twice"},
          {[count.(tags: [:app])],
           "metric [shop_order_count]: label [app] is also a default label"},
          {[count.(tags: & &1)],
           "metric [shop_order_count]: tags must be a list, because labels must be known at start"},
          {[distribution("shop.order.price", reporter_options: [buckets: [2, 1]])],
           "histogram [shop_order_price]: buckets must be finite and ascending, and at least one"},
          {[sum("shop.order.price", reporter_options: [prometheus_type: :histogram])],
           "telemetry metric [shop_order_price]: prometheus_type must be :counter or :gauge"}
        ],
        do: assert(error(telemetry: definitions, default_labels: [app: "a"]) == message)
  end

  describe "handlers" do
    @definitions [event_name: [:shop, :order]]

    test "a selected summary observes once after a restart" do
      definition =
        summary("shop.order.duration",
          reporter_options: [prometheus_type: :histogram, buckets: [1]]
        )

      instance = start([definition])
      owner = VennacorMetrics.Instance.config(instance).owner
      monitor = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
      wait_until(fn -> VennacorMetrics.Instance.config(instance)[:owner] not in [nil, owner] end)
      :sys.get_state(VennacorMetrics.Instance.config(instance).owner)
      send_event(%{duration: 0.5})
      assert "shop_order_duration_count 1" in samples(instance)
    end

    test "are gone after a stop" do
      instance = start([counter("shop.a", @definitions), counter("shop.b", @definitions)])
      other = start([counter("shop.a", @definitions)])

      assert Enum.sort(handlers(instance)) ==
               [{VennacorMetrics, instance, 0}, {VennacorMetrics, instance, 1}]

      stop_supervised!(instance)
      assert handlers(instance) == []
      assert logged(fn -> send_event(%{}) end) == []
      assert samples(other) == ["shop_a 1"]
    end

    test "of an earlier start are removed" do
      Process.flag(:trap_exit, true)
      instance = :"telemetry_#{System.unique_integer([:positive])}"
      definitions = [counter("shop.a", @definitions), counter("shop.b", @definitions)]
      {:ok, supervisor} = VennacorMetrics.start_link([telemetry: definitions], instance)
      Process.exit(supervisor, :kill)
      assert_receive {:EXIT, ^supervisor, :killed}

      start_supervised!(Instances.spec([telemetry: [hd(definitions)]], instance))
      assert handlers(instance) == [{VennacorMetrics, instance, 0}]
      send_event(%{})
      assert samples(instance) == ["shop_a 1"]
    end

    test "are attached once again after a crash" do
      instance = start([counter("shop.a", @definitions)])
      owner = VennacorMetrics.Instance.config(instance).owner
      monitor = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
      wait_until(fn -> VennacorMetrics.Instance.config(instance)[:owner] not in [nil, owner] end)
      :sys.get_state(VennacorMetrics.Instance.config(instance).owner)

      send_event(%{})
      assert samples(instance) == ["shop_a 1"]
    end
  end

  defp wait_until(done?) do
    if not done?.() do
      Process.sleep(5)
      wait_until(done?)
    end
  end

  describe "with a fake" do
    setup do
      instance = start([sum("shop.order.items", tags: [:id])], mistakes: :report)
      Testing.fake(instance: instance)
      %{instance: instance}
    end

    test "events are caught", %{instance: instance} do
      send_event(%{items: 2}, %{id: 1})
      Testing.assert_incremented(:shop_order_items, by: 2, labels: [id: 1], instance: instance)
      assert samples(instance) == []
    end

    test "a bad event is a mistake that fails the test at its end", %{instance: instance} do
      assert logged(fn ->
               send_event(%{items: "secret"}, %{id: 1})
               send_event(%{items: 1})
               send_event(%{items: -1}, %{id: 1})
             end) == []

      assert Fake.stop({instance, self()}) == [
               @no_number,
               @no_tag,
               "counter [shop_order_items] cannot go down"
             ]
    end
  end

  test "Pevren's definitions give the metrics they gave before" do
    {{definitions, events}, _} = @fixtures |> Path.join("pevren_metrics.exs") |> Code.eval_file()
    instance = start(definitions)

    assert logged(fn ->
             for {name, measurements, metadata} <- events,
                 do: :telemetry.execute(name, measurements, metadata)
           end) == []

    recorded = @fixtures |> Path.join("pevren_scrape.txt") |> File.read!()
    scrape = VennacorMetrics.render(instance)

    assert types(scrape) == types(recorded)
    assert length(types(scrape)) == length(definitions)
    assert series(scrape) == series(recorded)
  end

  defp types(text), do: ~r/^# TYPE .*$/m |> Regex.scan(text) |> List.flatten() |> Enum.sort()

  # The recorded scrape sorts the labels of a series by name.
  defp series(text) do
    for line <- samples_of(text) do
      [_, name, labels, value] = Regex.run(~r/\A(\w+)(?:\{(.*)\})? (\S+)\z/, line)
      {value, ""} = Float.parse(value)
      {name, ~r/\w+="[^"]*"/ |> Regex.scan(labels) |> Enum.sort(), value}
    end
    |> Enum.sort()
  end
end
