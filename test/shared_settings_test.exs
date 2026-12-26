defmodule VennacorMetrics.SharedSettingsTest do
  use ExUnit.Case, async: true

  import VennacorMetrics.Definition

  alias VennacorMetrics.Instance
  alias VennacorMetrics.Instances
  alias VennacorMetrics.Settings
  alias VennacorMetrics.Shared

  @url "redis://us%40er:p%2Fa%3As%25s@redis.internal"

  defp error(options, metrics \\ []) do
    shared = if is_list(options), do: Keyword.merge([url: @url, namespace: ""], options)

    assert {:error, message} =
             VennacorMetrics.start_link(
               [shared: shared || options, metrics: metrics],
               :shared_settings_test
             )

    message
  end

  defp address(url) do
    with {:ok, settings} <- Shared.settings(url: url, namespace: ""), do: settings.address.()
  end

  test "reads addresses" do
    address = %{host: "localhost", port: 6379, username: nil, password: nil, database: 0}

    for {url, expected} <- [
          {"redis://localhost", %{}},
          {"redis://localhost:/", %{}},
          {"valkey://127.0.0.1:7000/3", %{host: "127.0.0.1", port: 7000, database: 3}},
          {"REDIS://[::1]:7000/0", %{host: "::1", port: 7000}},
          {"redis://us%40er:p%2Fa%3As%25s@localhost", %{username: "us@er", password: "p/a:s%s"}},
          {"redis://:secret@localhost", %{password: "secret"}},
          {"redis://user@localhost", %{username: "user", password: ""}},
          {"redis://user:a:b@localhost", %{username: "user", password: "a:b"}},
          {"redis://user:a+b@localhost/2147483647",
           %{username: "user", password: "a+b", database: 2_147_483_647}}
        ] do
      assert address(url) == Map.merge(address, expected)
    end
  end

  test "refuses other addresses without repeating them" do
    for url <- [
          nil,
          :secret,
          "",
          "127.0.0.1:6379",
          "secret",
          "http://user:secret@127.0.0.1",
          "redis:secret",
          "redis://user:secret@",
          "redis://user:secret@:6379",
          "redis://user:secret@127.0.0.1:port",
          "redis://user:secret@127.0.0.1:0",
          "redis://user:secret@127.0.0.1:65536",
          "redis://user:secret%zz@127.0.0.1",
          "redis://user:secret%4@127.0.0.1",
          "redis://user:secret\xFF@127.0.0.1",
          "redis://user:secret@127.0.0.1/name",
          "redis://user:secret@127.0.0.1/-1",
          "redis://user:secret@127.0.0.1/+1",
          "redis://user:secret@127.0.0.1/1/2",
          "redis://user:secret@127.0.0.1/2147483648",
          "redis://user:secret@127.0.0.1?db=secret",
          "redis://user:12#secret@127.0.0.1"
        ] do
      assert address(url) == {:error, "the Redis address is not valid"}
    end

    for url <- ["rediss://user:secret@127.0.0.1", "valkeys://127.0.0.1", "REDISS://127.0.0.1"] do
      assert address(url) ==
               {:error, "encrypted Redis connections (rediss://) are not supported"}
    end

    assert error(url: "redis://user:secret@127.0.0.1:port") == "the Redis address is not valid"
  end

  test "refuses settings that cannot work" do
    counts = "must be a whole number, where 0 means no limit"
    jobs = [counter(:jobs_total, "", shared: true), counter(:mails_total, "")]

    for {options, message} <- [
          {"redis://secret", "the shared settings must be a keyword list"},
          {[nope: 1], "unknown shared setting [nope]"},
          {[namespace: "a-b"], "invalid shared namespace [a-b]"},
          {[namespace: nil], "invalid shared namespace [nil]"},
          {[prefix: :secret], "the shared prefix must be text"},
          {[prefix: "\xFF"], "the shared prefix must be text"},
          {[default_labels: %{a: 1}], "shared default labels must be a keyword list"},
          {[default_labels: ["a-b": "secret"]], "invalid shared default label name [a-b]"},
          {[default_labels: [a: "b", a: "c"]], "shared default label [a] is set twice"},
          {[default_labels: [a: {:secret}]],
           "shared default label [a] cannot be turned into text"},
          {[max_series: -1], "max_series #{counts}"},
          {[max_series: 1.5], "max_series #{counts}"},
          {[max_series_for: %{}], "max_series_for must be a keyword list"},
          {[max_series_for: [jobs_total: nil]], "max_series_for [jobs_total] #{counts}"},
          {[max_series_for: [mails_total: 1]],
           "max_series_for [mails_total]: not a shared metric"},
          {[max_series_for: [other: 1]], "max_series_for [other]: not a shared metric"},
          {[send: :no], "send must be true or false"}
        ] do
      assert error(options, jobs) == message
    end

    assert Shared.settings(url: @url) ==
             {:error, "shared needs its own namespace, which may be empty"}
  end

  test "refuses shared metrics that cannot work" do
    for {metric, message} <- [
          {counter(:a, "", labels: [:env], shared: true),
           "metric [a]: label [env] is also a default label"},
          {histogram(:a, "", labels: [:le], shared: true),
           "histogram [a] cannot use the label [le]"},
          {histogram(:a, "", buckets: [1, Integer.pow(10, 400)], shared: true),
           "histogram [a]: buckets must be finite and ascending, and at least one"},
          {counter(:a, "\xFF", shared: true), "metric [a]: help must be text"}
        ] do
      assert error([default_labels: [env: "a"]], [metric]) == message
    end
  end

  test "has defaults" do
    assert {:ok, settings} = Shared.settings(url: @url, namespace: "")
    assert %{prefix: "metrics:", max_series: 1000, max_series_for: %{}} = settings
    assert {:ok, %{prefix: "metrics:"}} = Shared.settings(url: @url, namespace: "", prefix: "")
    assert {:ok, %{send: true}} = Shared.settings(url: @url, namespace: "", send: true)
    assert settings.send == false
  end

  defp shared(shared, metric) do
    options = [
      namespace: "app",
      default_labels: [node: "a"],
      default_buckets: [1.0, 2.5],
      shared: [url: @url] ++ shared,
      metrics: [metric]
    ]

    assert {:ok, %{metrics: metrics, shared: settings}} = Settings.check(options, :test)
    [metric] = Map.values(metrics)
    {metric, Shared.definition(metric, settings)}
  end

  test "uses the shared namespace and labels, and the app's default buckets" do
    metric = histogram(:seconds, "Costs in €\\\n", labels: [:queue], shared: true)
    settings = [namespace: "shop", default_labels: [env: String.duplicate("é", 201)]]
    {checked, definition} = shared(settings, metric)

    assert %{full_name: "shop_seconds", default_labels: [{"env", value}]} = checked
    assert value == String.duplicate("é", 200)

    assert definition == %{
             keys: [
               "{metrics:}:histogram:shop_seconds",
               "{metrics:}histogram_METRIC_KEYS",
               "{metrics:}series:shop_seconds",
               "{metrics:}layout"
             ],
             meta:
               ~S({"name":"shop_seconds","help":"Costs in \u20ac\\\\\\n","type":"histogram",) <>
                 ~S("labelNames":["queue","env"],"buckets":[1,2.5]}),
             limit: 1000,
             buckets: [
               ~S({"b":1,"labelValues":),
               ~S({"b":2.5,"labelValues":),
               ~S({"b":"+Inf","labelValues":)
             ]
           }
  end

  test "stores a counter without buckets" do
    {_, definition} =
      shared([namespace: ""], counter(:jobs_total, "Jobs", labels: [:a], shared: true))

    assert %{buckets: nil, keys: ["{metrics:}:counter:jobs_total" | _]} = definition

    assert definition.meta ==
             ~S({"name":"jobs_total","help":"Jobs","type":"counter","labelNames":["a"]})
  end

  test "writes large bounds with an exponent" do
    metric = histogram(:size, "", buckets: [1.0e-7, 1, 1.0e25], shared: true)
    {_, definition} = shared([namespace: ""], metric)
    assert definition.meta =~ ~S("buckets":[1.0e-7,1,1.0e+25])
  end

  test "puts the prefix in one pair of braces" do
    for {prefix, tag} <- [
          {"{}", "{metrics}"},
          {"{a}b", "{ab}"},
          {"metrics:", "{metrics:}"},
          {"metrics", "{metrics}"}
        ] do
      {_, definition} =
        shared([namespace: "", prefix: prefix], counter(:a, "", shared: true))

      assert List.last(definition.keys) == tag <> "layout"
    end
  end

  test "limits single metrics by their name without the namespace" do
    for {limits, limit} <- [
          {[], 7},
          {[max_series_for: [a: 5]], 5},
          {[max_series_for: [a: 0]], 0}
        ] do
      settings = [namespace: "shop", max_series: 7] ++ limits
      assert {_, %{limit: ^limit}} = shared(settings, counter(:a, "", shared: true))
    end
  end

  test "a shared metric may have the name of a local histogram's series" do
    options = [
      shared: [url: @url, namespace: ""],
      metrics: [histogram(:a, ""), counter(:a_count, "", shared: true)]
    ]

    assert {:ok, _} = Settings.check(options, :test)
  end

  test "checks shared metrics, keeps them out of the registry and hides the address" do
    instance =
      Instances.start(
        mistakes: :raise,
        shared: [url: @url, namespace: "shop"],
        metrics: [counter(:jobs_total, "Jobs", labels: [:queue], shared: true), counter(:a, "")]
      )

    assert VennacorMetrics.record(instance, :inc, :jobs_total, 1, queue: "a") == :ok

    assert_raise ArgumentError, "counter [jobs_total] cannot go down", fn ->
      VennacorMetrics.record(instance, :inc, :jobs_total, -1, queue: "a")
    end

    refute VennacorMetrics.render(instance) =~ "jobs_total"

    children = for {_, pid, _, _} <- Supervisor.which_children(instance), do: pid

    known =
      for pid <- [Process.whereis(instance) | children],
          do: {:sys.get_status(pid), Process.info(pid, [:dictionary, :links])}

    config = Instance.config(instance)
    shown = inspect({known, config}, limit: :infinity, printable_limit: :infinity)
    shown = shown <> to_string(:io_lib.format("~p", [{known, config}]))

    for secret <- ["us@er", "us%40er", "p/a:s%s", "p%2Fa", "redis.internal"],
        do: refute(shown =~ secret)
  end
end
