defmodule VennacorMetrics.BufferTest do
  use ExUnit.Case

  @moduletag :capture_log

  import VennacorMetrics.Definition
  import VennacorMetrics.Instances, only: [logged: 1]

  alias VennacorMetrics.Settings
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Text

  @largest 1.7976931348623157e308
  @failed "dropped shared metrics: sending them failed unexpectedly"
  @stopped "dropped shared metrics: they could not be sent before the stop"

  defp start(shared, metrics) do
    instance = :"buffer_#{System.unique_integer([:positive])}"
    shared = [url: "redis://localhost", namespace: "app"] ++ shared
    {:ok, config} = Settings.check([shared: shared, metrics: metrics], instance)
    start_supervised!({Buffer, fn -> config end}, id: instance)
    config
  end

  defp start(shared), do: start(shared, [jobs()])
  defp jobs, do: counter(:jobs_total, "", labels: [:queue], shared: true)

  defp add(config, name, value, labels \\ []),
    do: Buffer.add(config, config.metrics[name], value, labels)

  defp inc(config, queue), do: add(config, "jobs_total", 1, [queue])

  defp take(config, deadline \\ 5000) do
    group = Buffer.waiting(config.instance)
    Buffer.take(config.instance, group, System.monotonic_time(:millisecond) + deadline)
  end

  defp send_round(config, outcome \\ :stored, between \\ fn -> :ok end) do
    {:ok, totals} = take(config)
    between.()
    Buffer.settle(config.instance, outcome && List.duplicate(outcome, length(totals)))
    totals
  end

  test "counts rejected observations across retries without counting retained values" do
    instance =
      VennacorMetrics.Instances.start(
        diagnostics: true,
        metrics: [jobs()],
        shared: [
          url: "redis://localhost",
          namespace: "app",
          max_series_for: [jobs_total: 1],
          send: false
        ]
      )

    config = VennacorMetrics.Instance.config(instance)
    start_supervised!({Buffer, fn -> config end})
    inc(config, "one")
    inc(config, "two")
    inc(config, "one")
    {:ok, totals} = take(config)
    inc(config, "one")
    Buffer.settle(instance, {:unsent, totals})
    assert VennacorMetrics.render(instance) =~ ~s(reason="series_limit"} 1)
    assert VennacorMetrics.render(instance) =~ ~s(reason="redis_unavailable"} 0)
    send_round(config, :differs, fn -> inc(config, "one") end)
    send_round(config, :limit)
    inc(config, "one")
    send_round(config, nil)
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(reason="schema_conflict"} 3)
    assert text =~ ~s(reason="series_limit"} 2)
    assert text =~ ~s(reason="redis_unavailable"} 1)
    inc(%{config | id: make_ref()}, "old")
    for _ <- 1..2, do: inc(config, "one")
    {:ok, [_]} = take(config)
    for _ <- 1..3, do: inc(config, "one")
    :sys.get_state(Buffer.name(instance))
    stop_supervised!(Buffer)
    assert VennacorMetrics.render(instance) =~ ~s(reason="redis_unavailable"} 7)
    inc(config, "gone")
    assert VennacorMetrics.render(instance) =~ ~s(reason="redis_unavailable"} 8)
  end

  defp held(config) do
    metric = :sys.get_state(Buffer.name(config.instance)).metrics["jobs_total"]
    {metric.series |> Map.keys() |> Enum.sort(), metric.accepted}
  end

  defp members(queues), do: Enum.map(queues, &Text.json([&1]))
  defp full(limit), do: "dropped a new series of metric [app_jobs_total]: #{limit(limit)}"
  defp limit(limit), do: "it has reached its limit of #{limit} series"

  test "adds up the values of each series until they are taken" do
    metrics = [jobs(), histogram(:seconds, "", buckets: [-1, 1, 2.5], shared: true)]
    config = start([], metrics)

    for {queue, value} <- [{"a", 1}, {"b", 2}, {"a", 0.5}],
        do: add(config, "jobs_total", value, [queue])

    for value <- [-1, 1, 1.0, 2.5, 3], do: add(config, "seconds", value)

    assert config |> send_round() |> Enum.sort() == [
             {"jobs_total", ~S(["a"]), 1.5, %{}},
             {"jobs_total", ~S(["b"]), 2.0, %{}},
             {"seconds", "[]", 6.5, %{0 => 1, 1 => 2, 2 => 1, 3 => 1}}
           ]

    assert send_round(config) == []
  end

  test "a value recorded between taking and settling waits for the next round" do
    for outcome <- [:stored, :limit, :differs, {:failed, ""}, {:layout, ""}, nil] do
      config = start([])
      inc(config, "a")
      add_two = fn -> add(config, "jobs_total", 2, ["a"]) end
      assert [{_, _, 1.0, _}] = send_round(config, outcome, add_two)
      assert [{_, _, 2.0, _}] = send_round(config)
      assert send_round(config) == []
    end
  end

  test "takes nothing when the time is over, also after a busy time" do
    config = start([])
    inc(config, "a")
    assert take(config, 0) == {:error, "Redis did not answer in time"}
    assert logged(fn -> assert [{_, _, 1.0, _}] = send_round(config) end) == []
  end

  test "totals of a round that never ended are forgotten and reported" do
    config = start(max_series: 2)
    inc(config, "a")
    send_round(config)
    inc(config, "a")
    inc(config, "b")
    assert {:ok, [_, _]} = take(config)
    inc(config, "a")

    assert logged(fn -> assert [{_, ~S(["a"]), 1.0, _}] = send_round(config) end) == [@failed]
    assert held(config) == {members(["a"]), 1}
    assert logged(fn -> assert send_round(config) == [] end) == []
  end

  test "a refused series is forgotten, and an unknown outcome changes nothing" do
    config = start(max_series: 7)

    for outcome <- [:limit, :differs, {:failed, ""}, {:layout, ""}] do
      for outcome <- [:stored, outcome, outcome] do
        inc(config, "a")
        inc(config, "b")
        send_round(config, outcome)
      end

      assert held(config) == {[], 0}
    end

    inc(config, "a")
    send_round(config)
    inc(config, "a")
    inc(config, "b")
    send_round(config, nil)
    assert held(config) == {members(["a"]), 1}
  end

  test "an outage keeps at most twice the limit" do
    config = start(max_series: 2)
    for queue <- ["a", "b"], do: inc(config, queue)
    send_round(config)

    logged =
      logged(fn ->
        for i <- 1..1000, queue <- ["new #{i}", "a", "b"], do: inc(config, queue)
        assert held(config) == {members(["a", "b", "new 1", "new 2"]), 2}
      end)

    assert logged == [full(2)]
    assert config |> send_round() |> Enum.map(&elem(&1, 2)) |> Enum.sum() == 2002.0
  end

  test "forgets the accepted series that were stored longest ago" do
    config = start(max_series: 2)

    for {queue, kept} <- [
          {"a", ["a"]},
          {"b", ["a", "b"]},
          {"c", ["b", "c"]},
          {"b", ["b", "c"]},
          {"c", ["b", "c"]},
          {"d", ["b", "c", "d"]},
          {"e", ["b", "e"]}
        ] do
      inc(config, queue)
      send_round(config, :stored, fn -> if queue == "d", do: inc(config, "b") end)
      assert {queue, held(config)} == {queue, {members(kept), 2 |> min(length(kept))}}
    end
  end

  test "without a limit nothing is remembered" do
    config = start(max_series: 0)
    assert logged(fn -> for i <- 1..5000, do: inc(config, "#{i}") end) == []
    assert length(send_round(config)) == 5000
    assert held(config) == {[], 0}
  end

  test "a value that would make a total infinite is refused and the total is kept" do
    metrics = [counter(:a_total, "", shared: true), histogram(:b, "", buckets: [1], shared: true)]
    config = start([], metrics)

    logged =
      logged(fn ->
        for _ <- 1..1000 do
          add(config, "a_total", @largest / 4)
          add(config, "b", -@largest / 4)
        end

        add(config, "a_total", trunc(@largest))

        assert config |> send_round() |> Enum.sort() == [
                 {"a_total", "[]", @largest, %{}},
                 {"b", "[]", -@largest, %{0 => 4}}
               ]
      end)

    assert Enum.sort(logged) ==
             for(
               name <- ["a_total", "b"],
               do: "metric [#{name}] cannot add a value this large"
             )
  end

  test "reports once what is lost by a stop" do
    for {prepare, logged} <- [
          {fn _config -> :ok end, []},
          {&send_round/1, []},
          {&inc(&1, "a"), [@stopped]},
          {fn config -> inc(config, "a") && take(config) end, [@stopped]},
          {fn config ->
             inc(config, "a")
             take(config)
             inc(config, "a")
           end, [@stopped]}
        ] do
      config = start([])
      assert logged(fn -> prepare.(config) && stop_supervised!(config.instance) end) == logged
    end
  end

  test "reports values that it had no time to read before a stop" do
    config = start([])
    :sys.suspend(Buffer.name(config.instance))
    inc(config, "a")
    assert logged(fn -> stop_supervised!(config.instance) end) == [@stopped]
  end

  test "an unexpected message is not reported as a stop" do
    for send <- [&catch_exit(GenServer.call(&1, :unknown)), &GenServer.cast(&1, :unknown)] do
      config = start([])
      buffer = Process.whereis(Buffer.name(config.instance))
      monitor = Process.monitor(buffer)

      logged =
        logged(fn ->
          inc(config, "a")
          send.(buffer)
          assert_receive {:DOWN, ^monitor, _, _, _}
        end)

      assert @failed in logged
      refute @stopped in logged
    end
  end

  test "ignores ordinary messages" do
    config = start([])
    buffer = Process.whereis(Buffer.name(config.instance))
    inc(config, "a")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for message <- [:unknown, {:EXIT, self(), :normal}, {:add, config.id, "private label"}],
            do: send(buffer, message)

        assert held(config) == {members(["a"]), 0}
      end)

    assert log == ""
    assert Process.whereis(Buffer.name(config.instance)) == buffer
  end

  test "a value that was recorded for an earlier start is reported" do
    config = start([])
    inc(config, "a")

    for {metric, labels} <- [
          {jobs(), ["secret"]},
          {counter(:old_total, "", labels: [:queue], shared: true), ["secret"]},
          {counter(:jobs_total, "", labels: [:queue, :user], shared: true), ["a", "secret"]}
        ] do
      shared = [url: "redis://localhost", namespace: "app"]
      {:ok, old} = Settings.check([shared: shared, metrics: [metric]], config.instance)
      name = to_string(metric.name)
      problem = "the library started again while they were recorded"

      assert logged(fn ->
               add(old, name, 1, labels)
               :sys.get_state(Buffer.name(config.instance))
             end) == ["dropped values of metric [#{name}]: #{problem}"]
    end

    assert [{"jobs_total", ~S(["a"]), 1.0, _}] = send_round(config)
  end

  test "totals that were not sent wait for the next round with what came since" do
    seconds = histogram(:seconds, "", buckets: [1, 2], shared: true)
    config = start([max_series: 1], [jobs(), seconds])
    inc(config, "a")
    send_round(config)

    for _ <- 1..2 do
      inc(config, "a")
      inc(config, "new")
      for value <- [0.5, 1.5], do: add(config, "seconds", value)
      before = held(config)
      {:ok, totals} = take(config)
      add(config, "jobs_total", 0.5, ["a"])
      add(config, "seconds", 1.5)
      add(config, "seconds", 9)
      Buffer.settle(config.instance, {:unsent, totals})
      assert held(config) == before
    end

    assert logged(fn ->
             assert config |> send_round() |> Enum.sort() == [
                      {"jobs_total", ~S(["a"]), 3.0, %{}},
                      {"jobs_total", ~S(["new"]), 2.0, %{}},
                      {"seconds", "[]", 25.0, %{0 => 2, 1 => 4, 2 => 2}}
                    ]

             assert send_round(config) == []
             stop_supervised!(config.instance)
           end) == []
  end

  test "keeps the newer total when it cannot be added to one that was not sent" do
    config = start([])
    add(config, "jobs_total", @largest, ["a"])
    inc(config, "b")
    {:ok, totals} = take(config)
    add(config, "jobs_total", @largest / 2, ["a"])

    assert logged(fn -> Buffer.settle(config.instance, {:unsent, totals}) end) ==
             ["metric [jobs_total] cannot add a value this large"]

    assert config |> send_round() |> Enum.map(&elem(&1, 2)) |> Enum.sort() == [1.0, @largest / 2]
  end

  test "compares a value with the buckets as the numbers that are stored" do
    for {bound, value} <- [
          {9_007_199_254_740_992, 9_007_199_254_740_993},
          {9_007_199_254_740_995, 9_007_199_254_740_995}
        ] do
      config = start([], [histogram(:bytes, "", buckets: [bound, bound * 4], shared: true)])
      add(config, "bytes", value)
      assert [{"bytes", "[]", sum, %{0 => 1}}] = send_round(config)
      assert sum == bound / 1
      stop_supervised!(config.instance)
    end
  end

  test "a value for a buffer that is gone is reported" do
    config = start([])
    stop_supervised!(config.instance)

    assert logged(fn -> assert inc(config, "a") == :ok end) ==
             ["dropped shared metrics: the buffer was not running"]
  end

  test "its status shows no labels or values" do
    config = start([])
    add(config, "jobs_total", 1234.5, ["secret label"])
    status = inspect(:sys.get_status(Buffer.name(config.instance)), limit: :infinity)
    refute status =~ "secret label"
    refute status =~ "1234.5"
    stop_supervised!(config.instance)
  end
end
