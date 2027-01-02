defmodule VennacorMetrics.SettingsTest do
  use ExUnit.Case, async: true

  import VennacorMetrics.Definition

  alias VennacorMetrics.Settings

  test "validates endpoint selection before attaching subscriptions" do
    endpoint = VennacorMetrics.PhoenixApp.Endpoint
    event = [:phoenix, :endpoint, :start]

    for invalid <- [nil, "Endpoint", 1, __MODULE__, MissingEndpoint] do
      assert error(endpoint: invalid, http_requests: true) ==
               "endpoint must be a Phoenix endpoint module"

      refute Enum.any?(:telemetry.list_handlers(event), fn handler ->
               handler.id == {VennacorMetrics, :settings_test, :http_requests}
             end)
    end

    instance = VennacorMetrics.Instances.start(endpoint: endpoint)

    refute Enum.any?(:telemetry.list_handlers(event), fn handler ->
             handler.id == {VennacorMetrics, instance, :http_requests}
           end)
  end

  @default_buckets [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10]

  defp error(options) do
    assert {:error, message} = VennacorMetrics.start_link(options, :settings_test)
    message
  end

  test "refuses settings that cannot work" do
    ascending = "buckets must be finite and ascending, and at least one"
    queue_sizes = "queue_sizes must be [queues: [queue], oban: name] or a list of such lists"
    queues = "queue_sizes: queues must be a list of queue names, and at least one"

    cases = [
      {:nope, "the settings must be a keyword list"},
      {[nope: 1], "unknown setting [nope]"},
      {[namespace: "my app"], "invalid namespace [my app]"},
      {[namespace: "app\n"], "invalid namespace [app\n]"},
      {[namespace: "é"], "invalid namespace [é]"},
      {[namespace: nil], "invalid namespace [nil]"},
      {[mistakes: :ignore], "mistakes must be :raise or :report"},
      {[vm_metrics: 1], "vm_metrics must be true or false"},
      {[http_requests: nil], "http_requests must be true, false or a nonempty keyword list"},
      {[http_requests: [only: ["/"]]], "http_requests: unknown option [only]"},
      {[http_requests: [outcomes: nil]], "http_requests: outcomes must be true or false"},
      {[http_requests: [response_size: 1]], "http_requests: response_size must be true or false"},
      {[http_requests: [except: [], except: []]], "http_requests: duplicate option"},
      {[http_requests: [buckets: nil]],
       "histogram [http_request_duration_seconds]: #{ascending}"},
      {[http_requests: [buckets: [1, 1.0]]],
       "histogram [http_request_duration_seconds]: #{ascending}"},
      {[http_requests: [except: "/health"]],
       "http_requests: except must be a list of paths that start with a slash"},
      {[http_requests: [except: ["health"]]],
       "http_requests: except must be a list of paths that start with a slash"},
      {[http_requests: [except: ["/health" | "/up"]]],
       "http_requests: except must be a list of paths that start with a slash"},
      {[http_requests: true, metrics: [counter(:http_request_duration_seconds, "")]],
       "metric [http_request_duration_seconds] is already defined differently"},
      {[jobs: nil], "jobs must be true or false"},
      {[jobs: true, metrics: [counter(:queue_job_wait_seconds, "")]],
       "metric [queue_job_wait_seconds] is already defined differently"},
      {[queue_sizes: true], queue_sizes},
      {[queue_sizes: []], queue_sizes},
      {[queue_sizes: [:mail]], queue_sizes},
      {[queue_sizes: [[queues: [:mail]], :mail]], queue_sizes},
      {[queue_sizes: [[queues: [:mail]] | :mail]], queue_sizes},
      {[queue_sizes: [queue: :mail]], "queue_sizes: unknown option [queue]"},
      {[queue_sizes: [oban: MyOban]], queues},
      {[queue_sizes: [queues: []]], queues},
      {[queue_sizes: [queues: :mail]], queues},
      {[queue_sizes: [queues: [:mail | :sms]]], queues},
      {[queue_sizes: [queues: [nil]]], queues},
      {[queue_sizes: [queues: [mail: 10]]], queues},
      {[queue_sizes: [queues: ["\xFF"]]], queues},
      {[queue_sizes: [[queues: [:mail]], [queues: [1]]]], queues},
      {[queue_sizes: [queues: [:mail]], metrics: [counter(:queue_size, "")]],
       "metric [queue_size] is already defined differently"},
      {[registry: "default"], "registry must be the name of a registry"},
      {[registry: nil], "registry must be the name of a registry"},
      {[registry: :_], "registry must be the name of a registry"},
      {[registry: :"$1"], "registry must be the name of a registry"},
      {[registry: :"$0"], "registry must be the name of a registry"},
      {[default_labels: %{app: "a"}], "default labels must be a keyword list"},
      {[default_labels: ["my-app": "a"]], "invalid default label name [my-app]"},
      {[default_labels: [__app: "a"]], "invalid default label name [__app]"},
      {[default_labels: [app: "a", app: "b"]], "default label [app] is set twice"},
      {[default_labels: [app: {:secret}]], "default label [app] cannot be turned into text"},
      {[default_buckets: []], "the default #{ascending}"},
      {[default_buckets: [2, 1]], "the default #{ascending}"},
      {[metrics: :none], "metrics must be a list of definitions"},
      {[metrics: [1 | 2]], "metrics must be a list of definitions"},
      {[metrics: [:jobs_total]], "metrics can only hold definitions"},
      {[metrics: [counter("1st", "")]], "invalid metric name [1st]"},
      {[metrics: [counter("1st", "")], namespace: "app"], "invalid metric name [1st]"},
      {[metrics: [counter("a b", "")]], "invalid metric name [a b]"},
      {[metrics: [counter("a\n", "")]], "invalid metric name [a\n]"},
      {[metrics: [counter("", "")]], "invalid metric name []"},
      {[metrics: [counter(1, "")]], "invalid metric name [not text]"},
      {[metrics: [counter(:a, nil)]], "metric [a]: help must be text"},
      {[metrics: [counter(:a, "\xFF")]], "metric [a]: help must be text"},
      {[metrics: [counter(:a, "Costs in €")]],
       "metric [a]: help has a character that prometheus cannot export"},
      {[metrics: [counter(:a, "", :labels)]], "metric [a]: options must be a keyword list"},
      {[metrics: [counter(:a, "", label: [:b])]], "metric [a]: unknown option [label]"},
      {[metrics: [counter(:a, "", labels: :b)]], "metric [a]: labels must be a list"},
      {[metrics: [counter(:a, "", labels: [:b | :c])]], "metric [a]: labels must be a list"},
      {[metrics: [counter(:a, "", labels: ["b c"])]], "metric [a]: invalid label name [b c]"},
      {[metrics: [counter(:a, "", labels: ["b:c"])]], "metric [a]: invalid label name [b:c]"},
      {[metrics: [counter(:a, "", labels: [:__b])]], "metric [a]: invalid label name [__b]"},
      {[metrics: [counter(:a, "", labels: [b: "secret"])]],
       "metric [a]: invalid label name [not text]"},
      {[metrics: [[b: "secret"]]], "metrics can only hold definitions"},
      {[namespace: [b: "secret"]], "invalid namespace [not text]"},
      {[metrics: [counter(:a, "", labels: [:b, "b"])]], "metric [a]: label [b] is listed twice"},
      {[metrics: [counter(:a, "", labels: [:b])], default_labels: [b: 1]],
       "metric [a]: label [b] is also a default label"},
      {[metrics: [histogram(:a, "", labels: [:le])]], "histogram [a] cannot use the label [le]"},
      {[metrics: [histogram(:a, "")], default_labels: [le: 1]],
       "histogram [a] cannot use the label [le]"},
      {[metrics: [histogram(:a, "", buckets: [])]], "histogram [a]: #{ascending}"},
      {[metrics: [histogram(:a, "", buckets: nil)]], "histogram [a]: #{ascending}"},
      {[metrics: [histogram(:a, "", buckets: [1, 1.0])]], "histogram [a]: #{ascending}"},
      {[metrics: [histogram(:a, "", buckets: [2, 1])]], "histogram [a]: #{ascending}"},
      {[metrics: [histogram(:a, "", buckets: [1, :infinity])]], "histogram [a]: #{ascending}"},
      {[metrics: [histogram(:a, "", buckets: [1 | 2])]], "histogram [a]: #{ascending}"},
      {[metrics: [counter(:a, "", buckets: [1])]], "counter [a] cannot have buckets"},
      {[metrics: [gauge(:a, "", buckets: [1])]], "gauge [a] cannot have buckets"},
      {[metrics: [gauge(:a, "", shared: true)]], "gauge [a] cannot be shared"},
      {[metrics: [counter(:a, "", shared: 1)]], "metric [a]: shared must be true or false"},
      {[metrics: [counter(:a, "", shared: true)]],
       "metric [a] is shared, but there are no shared settings"}
    ]

    for {options, message} <- cases do
      assert error(options) == message
    end
  end

  test "refuses two different definitions of one name" do
    first = histogram(:a, "", labels: [:b, :c], buckets: [1, 2])

    for second <- [
          counter(:a, "", labels: [:b, :c]),
          histogram("a", "", labels: [:c, :b], buckets: [1, 2]),
          histogram(:a, "", labels: [:b, :c], buckets: [1, 3]),
          histogram(:a, "", labels: [:b, :c], buckets: [1, 2], shared: true)
        ] do
      assert error(metrics: [first, second]) == "metric [a] is already defined differently"
    end
  end

  test "refuses a metric with the name of a histogram's own series" do
    for suffix <- ["_bucket", "_count", "_sum"], other <- [&counter/2, &gauge/2, &histogram/2] do
      metrics = [histogram(:a, ""), other.("a#{suffix}", "")]
      message = "metric [a#{suffix}] has the name of a series of histogram [a]"

      assert error(metrics: metrics) == message
      assert error(metrics: Enum.reverse(metrics), namespace: "app") == message
    end

    assert {:ok, _} =
             Settings.check([metrics: [gauge(:a, ""), counter(:a_count, "")]], :settings_test)
  end

  test "takes the same definition twice as one metric" do
    metrics = [
      histogram(:a, "First", labels: [:b], buckets: [1, 2]),
      histogram("a", "Second", labels: ["b"], buckets: [1.0, 2.0])
    ]

    assert {:ok, %{metrics: checked}} = Settings.check([metrics: metrics], :settings_test)
    assert [{"a", %{help: "First"}}] = Map.to_list(checked)
  end

  test "checks a definition" do
    options = [
      namespace: "app",
      default_labels: [env: "a\xFF", node: nil],
      metrics: [histogram(:a_seconds, "", labels: [:b, "c"])]
    ]

    assert {:ok, %{metrics: %{"a_seconds" => metric}}} = Settings.check(options, :settings_test)

    assert Map.from_struct(metric) == %{
             kind: :histogram,
             name: "a_seconds",
             full_name: "app_a_seconds",
             help: "app_a_seconds",
             labels: ["b", "c"],
             default_labels: [{"env", "a?"}, {"node", ""}],
             buckets: @default_buckets,
             shared: false,
             max_series: nil,
             allowed_values: %{}
           }
  end

  test "rejects invalid local limits before registration" do
    options = [
      metrics: [counter(:jobs, "", labels: [:queue]), counter(:remote, "", shared: true)],
      default_labels: [env: :test],
      shared: [namespace: "", url: "redis://localhost"]
    ]

    for limits <- [
          nil,
          [unknown: [max_series: 1]],
          [remote: [max_series: 1]],
          [jobs: []],
          [jobs: [unknown: 1]],
          [jobs: [max_series: nil]],
          [jobs: [max_series: 0]],
          [jobs: [max_series: -1]],
          [jobs: [max_series: 1.5]],
          [jobs: [max_series: 1, max_series: 2]],
          [jobs: [max_series: 1], jobs: [max_series: 2]],
          [jobs: [allowed_values: []]],
          [jobs: [allowed_values: [env: [:test]]]],
          [jobs: [allowed_values: [unknown: [:a]]]],
          [jobs: [allowed_values: [queue: []]]],
          [jobs: [allowed_values: [queue: :secret]]],
          [jobs: [allowed_values: [queue: [{:secret}]]]],
          [jobs: [allowed_values: [queue: [:a], queue: [:b]]]]
        ] do
      refute error([local_limits: limits] ++ options) =~ "secret"
      assert VennacorMetrics.Instance.config(:settings_test) == nil
    end
  end

  test "accepts any registry name that is not a pattern" do
    for name <- [:default, :__, :"$", :"$a", :"$01", :"$1a"],
        do: assert({:ok, _} = Settings.check([registry: name], :settings_test))
  end

  test "refuses local buckets that prometheus writes as one" do
    message = "histogram [a]: two buckets are equal in the ten decimals that prometheus writes"

    for buckets <- [[0.3, 0.1 + 0.2], [1, 1.00000000001], [1.0e-12, 1.0e-11], [1.5e-10, 2.0e-10]] do
      assert error(metrics: [histogram(:a, "", buckets: buckets)]) == message
      assert error(metrics: [histogram(:a, "")], default_buckets: buckets) == message

      options = [
        shared: [url: "redis://localhost", namespace: ""],
        metrics: [histogram(:a, "", buckets: buckets, shared: true)]
      ]

      assert {:ok, _} = Settings.check(options, :settings_test)
    end

    for buckets <- [@default_buckets, [1, 1.0e300], [1, 1.0000000001], [1.0e-10, 1.5e-10]] do
      options = [metrics: [histogram(:a, "", buckets: buckets)]]
      assert {:ok, _} = Settings.check(options, :settings_test)
    end
  end

  test "uses the app's default buckets where a histogram names none" do
    options = [
      default_buckets: [1.0, 2.5],
      metrics: [histogram(:a, ""), histogram(:b, "", buckets: [3])]
    ]

    assert {:ok, %{metrics: metrics}} = Settings.check(options, :settings_test)
    assert metrics["a"].buckets === [1, 2.5]
    assert metrics["b"].buckets === [3]
  end
end
