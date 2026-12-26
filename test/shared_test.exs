defmodule VennacorMetrics.SharedTest do
  use ExUnit.Case

  @moduletag :capture_log

  import VennacorMetrics.Definition
  import VennacorMetrics.Instances, only: [logged: 1]
  import VennacorMetrics.Proxy, only: [total: 2, total: 3]

  alias VennacorMetrics.Instances
  alias VennacorMetrics.Proxy
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Shared.Sender
  alias VennacorMetrics.Stub
  alias VennacorMetrics.Testing
  alias VennacorMetrics.TestRedis

  @late "Redis did not answer in time"
  @failed "the connection to Redis failed"
  @stopped "dropped shared metrics: they could not be sent before the stop"
  @no_buffer "dropped shared metrics: the buffer was not running"
  @unexpected "sending them failed unexpectedly"

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp options(server, shared \\ [], metrics \\ [jobs()]) do
    shared = Keyword.merge([url: server.url, namespace: "", send: true], shared)
    [mistakes: :report, shared: Keyword.merge(prefix(server), shared), metrics: metrics]
  end

  defp prefix(%TestRedis{prefix: prefix}), do: [prefix: prefix]
  defp prefix(_stub), do: []

  defp start(server, shared \\ [], metrics \\ [jobs()]),
    do: server |> options(shared, metrics) |> Instances.start()

  # The metrics go through a server for this test, and end up in Redis.
  defp start_proxy(redis, answer, shared \\ []) do
    proxy = Proxy.start(redis, answer)
    {start(proxy, [prefix: redis.prefix] ++ shared), proxy}
  end

  defp jobs, do: counter(:jobs_total, "Jobs", labels: [:queue], shared: true)

  defp inc(instance, queue, amount \\ 1),
    do: VennacorMetrics.record(instance, :inc, :jobs_total, amount, queue: queue)

  defp inc_each(instance, queues), do: Enum.each(queues, &inc(instance, "#{&1}"))
  defp flush(instance), do: VennacorMetrics.flush(instance)
  defp name(instance, part), do: Module.concat(instance, part)
  defp whereis(instance, part), do: Process.whereis(name(instance, part))
  defp yet(problem), do: "could not store shared metrics yet: #{problem}"
  defp dropped(problem), do: "dropped shared metrics: #{problem}"

  defp full(name, limit),
    do: "dropped a new series of metric [#{name}]: it has reached its limit of #{limit} series"

  defp assert_between(number, lowest, highest),
    do: assert(number >= lowest and number <= highest)

  defp within(milliseconds, run) do
    {time, result} = :timer.tc(run)
    assert time < milliseconds * 1000
    result
  end

  defp eventually(check, tries \\ 500) do
    unless check.() do
      assert tries > 0
      Process.sleep(10)
      eventually(check, tries - 1)
    end
  end

  # Stops the first round between taking the totals and writing them, until it gets `:go`.
  defp pausing do
    test = self()
    rounds = :atomics.new(1, [])

    fn ->
      if :atomics.add_get(rounds, 1, 1) == 1 do
        send(test, {:taken, self()})
        receive do: (:go -> :ok)
      end

      System.os_time(:second)
    end
  end

  defp kill(process) do
    monitor = Process.monitor(process)
    Process.exit(process, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}
  end

  # An empty answer leaves the client waiting.
  defp silent(test, message) do
    send(test, message)
    ""
  end

  defp closed_port do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    %{url: "redis://user:secret@127.0.0.1:#{port}"}
  end

  describe "with Redis" do
    @describetag :redis

    test "every case of writes.json leaves the database as it says" do
      redis = %{TestRedis.start(14) | prefix: "metrics:"}

      clean = fn redis ->
        for key <- TestRedis.keys(redis), do: TestRedis.run(redis, ["DEL", key])
      end

      on_exit(fn ->
        {:ok, connection} = Redix.start_link(redis.url)
        clean.(%{redis | connection: connection})
        Redix.stop(connection)
      end)

      examples =
        "fixtures/layout/writes.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()

      for example <- examples do
        clean.(redis)
        for command <- example["before"], do: TestRedis.run(redis, command)
        replay(redis, example)
        assert {example["name"], stored(redis)} == {example["name"], expected(example)}
        assert TestRedis.run(redis, ["DBSIZE"]) == map_size(example["store"])
      end
    end

    test "values of many processes and instances arrive exactly after a flush, and soon without" do
      for flush? <- [true, false] do
        redis = TestRedis.start()
        metrics = [jobs(), histogram(:seconds, "", buckets: [1], shared: true)]
        instances = for _ <- 1..2, do: start(redis, [], metrics)

        1..8
        |> Task.async_stream(fn i ->
          for j <- 1..1000, instance <- instances do
            inc(instance, "#{rem(i + j, 5)}", 0.5)
            VennacorMetrics.record(instance, :observe, :seconds, rem(j, 2) * 2, [])
          end
        end)
        |> Stream.run()

        if flush?, do: Enum.each(instances, &flush/1), else: Process.sleep(2500)
        assert total(redis, "jobs_total") == 8000
        assert total(redis, "seconds", "histogram") == 16_000
        hash = TestRedis.dump(redis)[TestRedis.key(redis, ":histogram:seconds")]
        assert hash[~S({"b":1,"labelValues":[]})] == "8000"
        assert hash[~S({"b":"+Inf","labelValues":[]})] == "8000"
      end
    end

    test "a stop sends the rest" do
      redis = TestRedis.start()
      instance = start(redis)

      assert logged(fn ->
               inc_each(instance, 1..500)
               stop_supervised!(instance)
             end) == []

      assert total(redis, "jobs_total") == 500
    end

    test "series above the limit are dropped and reported" do
      for {shared, written, stored} <- [
            {[max_series: 2], 4, 2},
            {[max_series: 2, max_series_for: [jobs_total: 3]], 4, 3},
            {[max_series: 2, max_series_for: [jobs_total: 0]], 4, 4},
            {[max_series: 0], 1001, 1001},
            {[], 1001, 1000}
          ] do
        redis = TestRedis.start()
        instance = start(redis, [namespace: "shop"] ++ shared)

        logged =
          logged(fn ->
            for i <- 1..written do
              inc(instance, "#{i}")
              if written == 4, do: flush(instance)
            end

            flush(instance)
          end)

        assert {shared, total(redis, "shop_jobs_total")} == {shared, stored}
        assert logged == if(stored < written, do: [full("shop_jobs_total", stored)], else: [])
      end
    end

    test "large numbers arrive, and a number that does not fit is a mistake" do
      redis = TestRedis.start()
      instance = start(redis)

      assert logged(fn ->
               inc(instance, "a", 1.0e300)
               inc(instance, "a", Integer.pow(10, 400))
               flush(instance)
             end) == ["metric [jobs_total] only takes finite numbers"]

      assert total(redis, "jobs_total") == 1.0e300
    end

    test "a value or key that Redis cannot add to makes only that series fail" do
      redis = TestRedis.start()
      metrics = [jobs(), counter(:broken_total, "", shared: true)]
      instance = start(redis, [], metrics)
      inc(instance, "a")
      flush(instance)
      key = TestRedis.key(redis, ":counter:jobs_total")
      TestRedis.run(redis, ["HSET", key, ~S(["a"]), "abc"])
      TestRedis.run(redis, ["SET", TestRedis.key(redis, ":counter:broken_total"), "text"])

      logged =
        logged(fn ->
          VennacorMetrics.record(instance, :inc, :broken_total, 1, [])
          inc(instance, "a")
          inc(instance, "b")
          flush(instance)
        end)

      assert [
               "dropped values of metric [broken_total]: Redis answered: " <> _,
               "dropped values of metric [jobs_total]: Redis answered: " <> _
             ] = Enum.sort(logged)

      assert %{~S(["a"]) => "abc", ~S(["b"]) => "1"} = TestRedis.dump(redis)[key]
    end

    test "2000 series use one connection" do
      redis = TestRedis.start()
      {instance, proxy} = start_proxy(redis, fn _, _, run -> run.() end, max_series: 0)

      assert logged(fn ->
               inc_each(instance, 1..2000)
               eventually(fn -> total(redis, "jobs_total") == 2000 end)
               stop_supervised!(instance)
             end) == []

      assert total(redis, "jobs_total") == 2000
      assert length(Stub.commands(proxy)) == 1
    end

    test "when the reply to a write is lost, the store has the value once" do
      redis = TestRedis.start()

      {instance, _} =
        start_proxy(redis, fn connection, index, run ->
          reply = run.()
          if {connection, index} == {0, 2}, do: "", else: reply
        end)

      logged =
        logged(fn ->
          inc(instance, "a")
          flush(instance)
          assert_receive {:connection_ended, 0}
          assert total(redis, "jobs_total") == 1
          inc(instance, "a")
          stop_supervised!(instance)
        end)

      assert total(redis, "jobs_total") == 2
      assert logged == [dropped(@late)]
    end

    test "a connection that breaks within a group never counts twice" do
      redis = TestRedis.start()

      {instance, _} =
        start_proxy(redis, fn connection, index, run ->
          if {connection, index} == {0, 102}, do: :hang_up, else: run.()
        end)

      logged =
        logged(fn ->
          long = String.duplicate("a", 190)
          flush(instance)
          :sys.suspend(name(instance, Sender))
          inc_each(instance, for(i <- 1..200, do: long <> "#{i}"))
          :sys.resume(name(instance, Sender))
          flush(instance)
        end)

      assert logged == [dropped(@failed)]
      assert total(redis, "jobs_total") == 100
      inc(instance, "a", 1000)
      stop_supervised!(instance)
      assert total(redis, "jobs_total") == 1100
    end

    test "what Redis certainly did not get is kept over an outage, and arrives exactly" do
      for {index, reply, problem} <- [
            {0, :hang_up, @failed},
            {1, :hang_up, @failed},
            {0, "-WRONGPASS invalid secret\r\n", "Redis answered: WRONGPASS"},
            {0, "-LOADING secret\r\n", "Redis answered: LOADING"},
            {1, "-LOADING secret\r\n", "Redis answered: LOADING"},
            {1, "-OOM secret\r\n", "Redis answered: OOM"}
          ] do
        redis = TestRedis.start()
        up = :atomics.new(1, [])

        {instance, _} =
          start_proxy(redis, fn _, i, run ->
            if i == index and :atomics.get(up, 1) == 0, do: reply, else: run.()
          end)

        logged =
          logged(fn ->
            for i <- 1..3 do
              inc_each(instance, 1..201)
              if i == 3, do: :atomics.put(up, 1, 1)
              flush(instance)
              if i < 3, do: assert(total(redis, "jobs_total") == 0)
            end
          end)

        assert {index, total(redis, "jobs_total")} == {index, 603}
        assert logged == [yet(problem)]
      end
    end

    test "a group that was not sent before the time was over is kept, and arrives exactly" do
      redis = TestRedis.start()
      rounds = :atomics.new(1, [])

      slow_once = fn ->
        if :atomics.add_get(rounds, 1, 1) == 1, do: Process.sleep(1100)
        System.os_time(:second)
      end

      seconds = histogram(:seconds, "", buckets: [1, 2], shared: true)
      instance = start(redis, [now: slow_once], [jobs(), seconds])

      logged =
        logged(fn ->
          :sys.suspend(name(instance, Sender))
          inc_each(instance, 1..199)

          for value <- [0.5, 1.5],
              do: VennacorMetrics.record(instance, :observe, :seconds, value, [])

          :sys.resume(name(instance, Sender))
          flush(instance)
          assert TestRedis.dump(redis) == %{}
          inc_each(instance, 1..199)
          VennacorMetrics.record(instance, :observe, :seconds, 1.5, [])
          flush(instance)
          stop_supervised!(instance)
        end)

      assert logged == [yet(@late)]
      assert total(redis, "jobs_total") == 398
      stored = TestRedis.dump(redis)[TestRedis.key(redis, ":histogram:seconds")]

      assert %{
               ~S({"b":1,"labelValues":[]}) => "1",
               ~S({"b":2,"labelValues":[]}) => "2",
               ~S({"b":"sum","labelValues":[]}) => "3.5"
             } = stored
    end

    test "values recorded during an outage of several seconds are all stored afterwards" do
      redis = TestRedis.start()
      up = :atomics.new(1, [])

      {instance, proxy} =
        start_proxy(redis, fn _, _, run ->
          if :atomics.get(up, 1) == 0, do: :hang_up, else: run.()
        end)

      logged =
        logged(fn ->
          for i <- 0..3 do
            inc(instance, "a")
            assert_receive {:connection_ended, ^i}
          end

          assert total(redis, "jobs_total") == 0
          :atomics.put(up, 1, 1)
          inc(instance, "a")
          eventually(fn -> total(redis, "jobs_total") == 5 end)
        end)

      assert logged == [yet(@failed)]
      assert length(Stub.commands(proxy)) == 5
    end

    test "new series during an outage do not use more memory, and known ones keep counting" do
      redis = TestRedis.start()
      down = :atomics.new(1, [])

      {instance, _} =
        start_proxy(
          redis,
          fn _, _, run -> if :atomics.get(down, 1) == 1, do: :hang_up, else: run.() end,
          max_series: 2
        )

      inc_each(instance, ["a", "b"])
      flush(instance)
      :atomics.put(down, 1, 1)
      kill(whereis(instance, Redis))

      logged =
        logged(fn ->
          for i <- 1..1000, do: inc_each(instance, ["new #{i}", "a", "b"])
          flush(instance)
          %{metrics: %{"jobs_total" => held}} = :sys.get_state(name(instance, Buffer))
          assert map_size(held.series) <= 4
        end)

      assert Enum.sort(logged) == [yet(@failed), full("jobs_total", 2)]
      :atomics.put(down, 1, 0)
      flush(instance)
      assert total(redis, "jobs_total") == 2002
    end

    test "a write that Redis refuses is dropped" do
      redis = TestRedis.start()

      {instance, _} =
        start_proxy(redis, fn _, index, run ->
          if index == 2, do: "-OOM command not allowed\r\n", else: run.()
        end)

      assert logged(fn ->
               inc(instance, "a")
               flush(instance)
               inc(instance, "a", 2)
               flush(instance)
             end) == ["dropped values of metric [jobs_total]: Redis answered: OOM"]

      assert total(redis, "jobs_total") == 2
    end

    test "slow answers store everything, or too little but never too much" do
      for {series, pause, logged} <- [{3, 50, []}, {200, 20, [dropped(@late)]}] do
        redis = TestRedis.start()
        slow = :atomics.new(1, [])

        {instance, _} =
          start_proxy(redis, fn _, _, run ->
            if :atomics.get(slow, 1) == 0, do: Process.sleep(pause)
            run.()
          end)

        assert logged(fn ->
                 inc_each(instance, 1..series)
                 flush(instance)
                 flush(instance)
               end) == logged

        key = TestRedis.key(redis, ":counter:jobs_total")
        counts = for {"[" <> _, value} <- TestRedis.dump(redis)[key] || %{}, do: value
        assert Enum.uniq(counts) in [[], ["1"]]
        first = total(redis, "jobs_total")
        if logged == [], do: assert(first == series), else: assert(first < series)
        :atomics.put(slow, 1, 1)
        inc(instance, "a", 1000)
        stop_supervised!(instance)
        assert_between(total(redis, "jobs_total"), first + 1000, series + 1000)
      end
    end

    test "groups after a failed one are kept" do
      redis = TestRedis.start()
      failed = :atomics.new(1, [])

      {instance, _} =
        start_proxy(redis, fn _, index, run ->
          if index == 2 and :atomics.add_get(failed, 1, 1) == 1, do: :hang_up, else: run.()
        end)

      :sys.suspend(name(instance, Sender))
      inc_each(instance, 1..500)

      logged =
        logged(fn ->
          :sys.resume(name(instance, Sender))
          flush(instance)
        end)

      assert logged == [dropped(@failed), yet(@failed)]
      flush(instance)
      eventually(fn -> total(redis, "jobs_total") == 300 end)
    end

    test "a value recorded while its group is being sent is counted once" do
      redis = TestRedis.start()
      instance = start(redis, now: pausing())
      inc(instance, "a")
      assert_receive {:taken, sender}
      inc(instance, "a", 2)
      flush = Task.async(fn -> flush(instance) end)
      eventually(fn -> Process.info(sender, :message_queue_len) == {:message_queue_len, 1} end)
      send(sender, :go)
      assert Task.await(flush) == :ok
      assert total(redis, "jobs_total") == 3
    end

    test "a failure of the library while sending loses only the group under way" do
      redis = TestRedis.start()
      rounds = :atomics.new(1, [])

      now = fn ->
        if :atomics.add_get(rounds, 1, 1) == 1, do: raise("secret"), else: 1_700_000_000
      end

      instance = start(redis, now: now)

      assert logged(fn ->
               inc(instance, "a")
               flush(instance)
               assert whereis(instance, Redis) == nil
               inc(instance, "a", 2)
               flush(instance)
             end) == [dropped(@unexpected)]

      assert total(redis, "jobs_total") == 2
    end

    test "a connection that is lost before the group is sent loses nothing" do
      redis = TestRedis.start()

      {instance, _} =
        start_proxy(
          redis,
          fn connection, index, run ->
            if {connection, index} == {0, 1}, do: {:last, run.()}, else: run.()
          end,
          now: pausing()
        )

      logged =
        logged(fn ->
          inc(instance, "a")
          assert_receive {:taken, sender}
          connection = whereis(instance, Redis)
          eventually(fn -> elem(:sys.get_state(connection), 0) == :disconnected end)
          inc(instance, "a", 2)
          send(sender, :go)
          flush(instance)
        end)

      assert logged == [yet(@failed)]
      assert total(redis, "jobs_total") == 3
    end

    test "killing the sender loses only the group under way, killing the connection nothing" do
      for {part, message, stored} <- [
            {Sender, dropped(@unexpected), 2},
            {Redis, yet(@failed), 3}
          ] do
        redis = TestRedis.start()
        instance = start(redis, now: pausing())
        supervisor = Process.whereis(instance)
        buffer = whereis(instance, Buffer)

        logged =
          logged(fn ->
            inc(instance, "a")
            assert_receive {:taken, sender}
            inc(instance, "a", 2)
            connection = whereis(instance, Redis)
            kill(whereis(instance, part))
            send(sender, :go)
            eventually(fn -> whereis(instance, Sender) not in [nil, part == Sender && sender] end)
            flush(instance)
            refute Process.alive?(connection)
          end)

        assert logged == [message]
        assert total(redis, "jobs_total") == stored
        assert Process.whereis(instance) == supervisor
        assert whereis(instance, Buffer) == buffer
      end
    end

    test "killing the sender after Redis got the group counts nothing twice" do
      redis = TestRedis.start()
      test = self()

      {instance, _} =
        start_proxy(redis, fn connection, index, run ->
          reply = run.()
          if {connection, index} == {0, 2}, do: silent(test, :stored), else: reply
        end)

      inc(instance, "a")
      assert_receive :stored
      sender = whereis(instance, Sender)
      kill(sender)
      inc(instance, "a", 2)
      eventually(fn -> whereis(instance, Sender) not in [nil, sender] end)
      flush(instance)
      assert total(redis, "jobs_total") == 3
    end

    test "ending the connection after Redis got the group counts nothing twice" do
      for reason <- [:kill, :noproc] do
        redis = TestRedis.start()
        test = self()

        {instance, _} =
          start_proxy(redis, fn connection, index, run ->
            reply = run.()
            if {connection, index} == {0, 2}, do: silent(test, :stored), else: reply
          end)

        logged =
          logged(fn ->
            inc(instance, "a")
            assert_receive :stored
            Process.exit(whereis(instance, Redis), reason)
            inc(instance, "a", 2)
            flush(instance)
          end)

        assert logged == [dropped(@failed)]
        assert total(redis, "jobs_total") == 3
      end
    end

    test "killing processes at any moment never counts twice, and the rest arrives" do
      redis = TestRedis.start()
      # Between taking and writing, so that some of the kills fall there.
      slow = fn -> Process.sleep(3) && System.os_time(:second) end
      instance = start(redis, now: slow)
      supervisor = Process.whereis(instance)

      for i <- 1..60 do
        inc(instance, "interrupted #{i}")
        flush = Task.async(fn -> flush(instance) end)
        Process.sleep(rem(i, 7))
        process = whereis(instance, Enum.at([Sender, Redis], rem(i, 2)))
        if process, do: kill(process)
        inc(instance, "after", 1000)
        Task.await(flush)
        eventually(fn -> flush(instance) && total(redis, "jobs_total") >= i * 1000 end)
      end

      key = TestRedis.key(redis, ":counter:jobs_total")
      assert {"60000", stored} = Map.pop(TestRedis.dump(redis)[key], ~S(["after"]))
      # Each was recorded once, so more than 1 would be a value that was counted twice.
      assert for({"[\"interrupted" <> _, value} <- stored, value != "1", do: value) == []
      assert Process.whereis(instance) == supervisor
    end

    test "callers of flush that gave up leave no rounds behind" do
      redis = TestRedis.start()
      up = :atomics.new(1, [])

      {instance, _} =
        start_proxy(redis, fn _, _, run -> if :atomics.get(up, 1) == 0, do: "", else: run.() end)

      sender = whereis(instance, Sender)
      inc(instance, "a")

      1..500
      |> Enum.map(fn _ -> Task.async(fn -> flush(instance) end) end)
      |> Task.await_many(10_000)

      eventually(fn -> Process.info(sender, :message_queue_len) == {:message_queue_len, 0} end)
      :atomics.put(up, 1, 1)
      :sys.get_state(sender)
      inc(instance, "a")
      stop_supervised!(instance)
      assert total(redis, "jobs_total") == 2
    end

    test "killing the buffer loses what waits, reports it, and the rest arrives" do
      redis = TestRedis.start()
      instance = start(redis, now: pausing())
      supervisor = Process.whereis(instance)

      logged =
        logged(fn ->
          inc(instance, "a")
          assert_receive {:taken, sender}
          inc(instance, "a", 10)
          buffer = whereis(instance, Buffer)
          kill(buffer)
          send(sender, :go)
          eventually(fn -> whereis(instance, Sender) not in [nil, sender] end)
          inc(instance, "a", 2)
          flush(instance)
        end)

      assert logged == [@no_buffer]
      assert total(redis, "jobs_total") == 3
      assert Process.whereis(instance) == supervisor
    end

    test "killing the instance process loses nothing" do
      redis = TestRedis.start()
      instance = start(redis)
      sender = whereis(instance, Sender)
      inc(instance, "a")
      kill(VennacorMetrics.Instance.config(instance).owner)
      eventually(fn -> whereis(instance, Sender) not in [nil, sender] end)
      eventually(fn -> VennacorMetrics.Instance.config(instance) != nil end)
      inc(instance, "a")
      flush(instance)
      assert total(redis, "jobs_total") == 2
    end

    test "starts again at once after its supervisor was killed while sending" do
      redis = TestRedis.start()
      instance = :"metrics_#{System.unique_integer([:positive])}"

      assert {:ok, supervisor} =
               VennacorMetrics.start_link(options(redis, now: pausing()), instance)

      inc(instance, "a")
      assert_receive {:taken, sender}
      kill(supervisor)
      assert {:ok, supervisor} = VennacorMetrics.start_link(options(redis), instance)
      refute Process.alive?(sender)
      inc(instance, "a", 2)
      flush(instance)
      assert total(redis, "jobs_total") == 2
      Supervisor.stop(supervisor)
    end

    test "a buffer that is held up slows the callers down and loses nothing" do
      redis = TestRedis.start()
      instance = start(redis)
      buffer = whereis(instance, Buffer)
      :sys.suspend(buffer)

      tasks =
        for i <- 1..8, do: Task.async(fn -> for _ <- 1..12_500, do: inc(instance, "#{i}") end)

      waiting = fn -> buffer |> Process.info(:message_queue_len) |> elem(1) end
      eventually(fn -> waiting.() > 10_000 and blocked?(tasks) end, 3000)
      assert waiting.() <= 10_020
      :sys.resume(buffer)
      Task.await_many(tasks, 60_000)
      eventually(fn -> flush(instance) && total(redis, "jobs_total") == 100_000 end)
    end
  end

  defp blocked?(tasks),
    do: Enum.all?(tasks, &(Process.info(&1.pid, :status) == {:status, :waiting}))

  defp replay(redis, example) do
    set = example["settings"]
    now = example["now"]

    shared = [
      namespace: set["namespace"],
      max_series: set["max_series"],
      default_labels: for({name, value} <- set["default_labels"], do: {:"#{name}", value}),
      now: fn -> now end
    ]

    {metrics, steps} = Enum.split_with(example["steps"], &(&1["op"] in ["counter", "histogram"]))

    instances =
      for {writer, metrics} <- Enum.group_by(metrics, & &1["writer"]), into: %{} do
        {refused, defined} = Enum.split_with(metrics, & &1["refused"])
        instance = start(redis, shared, Enum.map(defined, &definition/1))

        if refused != [] do
          assert VennacorMetrics.start_link(
                   options(redis, shared, Enum.map(metrics, &definition/1)),
                   :"#{instance}_refused"
                 ) == {:error, "metric [#{hd(refused)["name"]}] is already defined differently"}
        end

        {writer, instance}
      end

    for step <- steps do
      before = TestRedis.dump(redis)

      logged =
        logged(fn ->
          instance = instances[step["writer"]]
          operation = String.to_existing_atom(step["op"])

          VennacorMetrics.record(instance, operation, step["name"], step["value"], step["labels"])
          flush(instance)
        end)

      assert {example["name"], length(logged)} ==
               {example["name"], if(step["refused"], do: 1, else: 0)}

      if step["refused"], do: assert(TestRedis.dump(redis) == before)
      if example["name"] == "unknown_layout", do: assert(hd(logged) =~ "has layout version")
    end

    Enum.each(instances, fn {_, instance} -> stop_supervised!(instance) end)
  end

  defp definition(step) do
    buckets = if step["buckets"], do: [buckets: step["buckets"]], else: []

    %VennacorMetrics.Definition{
      kind: String.to_existing_atom(step["op"]),
      name: step["name"],
      help: step["help"],
      options: [labels: step["labels"], shared: true] ++ buckets
    }
  end

  defp expected(example) do
    Map.new(example["store"], fn
      {key, list} when is_list(list) -> {key, Enum.sort(list)}
      other -> other
    end)
  end

  defp stored(redis) do
    Map.new(TestRedis.dump(redis), fn
      {key, %{"__meta" => meta} = hash} ->
        {key, %{hash | "__meta" => Jason.decode!(meta)}}

      {key, %{} = series} ->
        {key, Map.new(series, fn {member, at} -> {member, String.to_integer(at)} end)}

      other ->
        other
    end)
  end

  describe "with a Redis that never answers" do
    test "recording, flush and stop do not wait, the failure is logged once, and nothing is left" do
      for {server, logged} <- [
            {closed_port(), [yet("connection refused"), @stopped]},
            {silent_from(0), [yet(@late), @stopped]},
            {silent_from(1), [yet(@late), @stopped]},
            {silent_from(2), [dropped(@late), yet(@late), @stopped]}
          ] do
        :timer.start()
        # The first child of a test also starts the supervisor of the test.
        start_supervised!({Agent, fn -> nil end}, id: make_ref())
        processes = Process.list()
        ports = Port.list()
        handlers = :telemetry.list_handlers([])
        instance = start(server)

        assert logged(fn ->
                 within(1000, fn -> for i <- 1..10_000, do: inc(instance, "#{rem(i, 700)}") end)
                 if match?(%Stub{}, server), do: assert_receive({:silent, _})
                 within(1500, fn -> assert flush(instance) == :ok end)
                 within(1500, fn -> stop_supervised!(instance) end)
               end) == logged

        for part <- [Buffer, Sender, Redis], do: assert(whereis(instance, part) == nil)
        eventually(fn -> Process.list() -- processes == [] and Port.list() -- ports == [] end)
        assert :telemetry.list_handlers([]) == handlers
      end
    end

    test "a stop while a group is being sent takes about one second" do
      for index <- [0, 1, 2] do
        instance = index |> silent_from() |> start()
        inc(instance, "a")
        assert_receive {:silent, ^index}
        connection = whereis(instance, Redis)
        assert is_pid(connection)
        within(1500, fn -> stop_supervised!(instance) end)
        refute Process.alive?(connection)
        for part <- [Buffer, Sender, Redis], do: assert(whereis(instance, part) == nil)
      end
    end
  end

  test "a failed last round names the cause once and does not say that values are kept" do
    hang_up = Stub.start(fn _, i, _ -> if i == 2, do: :hang_up, else: accept(i) end)

    for {server, message} <- [
          {closed_port(), "could not store shared metrics before the stop: connection refused"},
          {hang_up, dropped(@failed)}
        ] do
      instance = start(server)

      assert logged(fn ->
               inc_each(instance, 1..201)
               stop_supervised!(instance)
             end) == [message, @stopped]
    end
  end

  test "a sender that crashes says that values are kept" do
    instance = start(closed_port())

    logged =
      logged(fn ->
        inc(instance, "a")
        catch_exit(GenServer.call(name(instance, Sender), :unknown))
      end)

    assert yet("connection refused") in logged
    assert [_] = Buffer.waiting(instance)
    stop_supervised!(instance)
  end

  # Answers well up to the command at `index`, and then no more.
  defp silent_from(index) do
    test = self()
    Stub.start(fn _, i, _ -> if i == index, do: silent(test, {:silent, i}), else: accept(i) end)
  end

  defp accept(0), do: "+OK\r\n"
  defp accept(1), do: "$1\r\na\r\n"
  defp accept(_index), do: ":1\r\n"

  test "in the test environment nothing is sent unless it is asked for" do
    server = Stub.start(fn _, index, _ -> accept(index) end)
    [mistakes: _, shared: shared, metrics: metrics] = options(server)
    instance = Instances.start(shared: Keyword.delete(shared, :send), metrics: metrics)

    assert logged(fn ->
             assert inc(instance, "a") == :ok
             assert flush(instance) == :ok
           end) == []

    assert_raise ArgumentError, "counter [jobs_total] cannot go down", fn ->
      inc(instance, "a", -1)
    end

    assert [{VennacorMetrics.Instance, _, _, _}] = Supervisor.which_children(instance)
    assert Stub.commands(server) == []
  end

  test "a fake gets shared metrics, and nothing is sent" do
    server = Stub.start(fn _, index, _ -> accept(index) end)
    instance = start(server)
    assert Testing.fake(instance: instance) == :ok
    inc(instance, "a", 2)
    flush(instance)

    assert Testing.assert_incremented(:jobs_total,
             instance: instance,
             by: 2,
             labels: [queue: "a"]
           ) == :ok

    assert Buffer.waiting(instance) == []
    assert Stub.commands(server) == []
  end

  test "flush without a running library returns at once and reports nothing" do
    assert logged(fn -> within(500, fn -> assert VennacorMetrics.flush() == :ok end) end) == []
  end
end
