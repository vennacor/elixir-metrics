defmodule VennacorMetrics.ConnectionTest do
  use VennacorMetrics.ConnectionCase, async: true

  @moduletag :capture_log
  @refused_user "Redis answered: the user has no permission for a command or key"
  @failed "the connection to Redis failed"

  describe "with Redis" do
    @describetag :redis

    test "stores a counter and a histogram" do
      redis = TestRedis.start()
      jobs = metric(redis, counter(:jobs_total, "Help", labels: [:queue]))
      seconds = metric(redis, histogram(:seconds, "Help", buckets: [0.5, 1, 1.0e25]))

      entries = [
        counted(jobs, 1.5, ["a/b"]),
        observed(seconds, 0.25, [2, 0, 3, 4]),
        counted(jobs, 2.0, ["a/b"])
      ]

      assert write!(settings(redis.url), entries) == [:stored, :stored, :stored]

      expected = %{
        "layout" => "1",
        "counter_METRIC_KEYS" => [TestRedis.key(redis, ":counter:app_jobs_total")],
        "histogram_METRIC_KEYS" => [TestRedis.key(redis, ":histogram:app_seconds")],
        "series:app_jobs_total" => %{~S(["a\/b"]) => "1700000000"},
        "series:app_seconds" => %{"[]" => "1700000000"},
        ":counter:app_jobs_total" => %{"__meta" => jobs.meta, ~S(["a\/b"]) => "3.5"},
        ":histogram:app_seconds" => %{
          "__meta" => seconds.meta,
          ~S({"b":0.5,"labelValues":[]}) => "2",
          ~S({"b":1.0e+25,"labelValues":[]}) => "3",
          ~S({"b":"+Inf","labelValues":[]}) => "4",
          ~S({"b":"sum","labelValues":[]}) => "0.25"
        }
      }

      assert TestRedis.dump(redis) ==
               Map.new(expected, fn {key, value} -> {TestRedis.key(redis, key), value} end)
    end

    test "stores the writes of the standard" do
      cases =
        "fixtures/layout/writes.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      assert length(cases) > 10
      Enum.each(cases, &replay/1)
    end

    test "stores 200 entries at once" do
      redis = TestRedis.start()
      jobs = metric(redis, counter(:jobs_total, "", labels: [:queue]))
      entries = for i <- 1..200, do: counted(jobs, 1.0, ["#{i}"])
      assert write!(settings(redis.url), entries) == List.duplicate(:stored, 200)
      assert TestRedis.run(redis, ["HLEN", hd(jobs.keys)]) == 201
    end

    test "keeps joined label values two series" do
      redis = TestRedis.start()
      jobs = metric(redis, counter(:jobs_total, "", labels: [:queue, :result]))
      entries = [counted(jobs, 1.0, ["ab", "c"]), counted(jobs, 2.0, ["a", "bc"])]
      assert write!(settings(redis.url), entries) == [:stored, :stored]

      assert TestRedis.dump(redis)[hd(jobs.keys)] ==
               %{"__meta" => jobs.meta, ~S(["ab","c"]) => "1", ~S(["a","bc"]) => "2"}
    end

    test "refuses a new series over the limit" do
      redis = TestRedis.start()
      jobs = counter(:jobs_total, "", labels: [:queue])
      two = metric(redis, jobs, max_series: 2)
      entries = for queue <- ["a", "b", "c", "a"], do: counted(two, 1.0, [queue])
      assert write!(settings(redis.url), entries) == [:stored, :stored, :limit, :stored]

      assert TestRedis.dump(redis)[hd(two.keys)] ==
               %{"__meta" => two.meta, ~S(["a"]) => "2", ~S(["b"]) => "1"}

      unlimited = metric(redis, jobs, max_series: 0)
      assert write!(settings(redis.url), [counted(unlimited, 1.0, ["c"])]) == [:stored]
    end

    test "stores thousands of buckets" do
      redis = TestRedis.start()
      seconds = metric(redis, histogram(:seconds, "", buckets: Enum.to_list(1..8192)))
      entry = observed(seconds, 1.0, List.duplicate(1, 8193))
      assert write!(settings(redis.url), [entry]) == [:stored]
      assert TestRedis.run(redis, ["HLEN", hd(seconds.keys)]) == 8195
    end

    test "a failed write changes nothing" do
      hash = ":histogram:app_broken"
      first = ~S({"b":1,"labelValues":["a"]})
      second = ~S({"b":2,"labelValues":["a"]})

      for {command, message} <- [
            {["HSET", hash, ~S({"b":"sum","labelValues":["a"]}), "abc"],
             "hash value is not a float"},
            {["HSET", hash, second, "abc"], "hash value is not an integer"},
            {["HSET", hash, first, "7", second, "9223372036854775807"],
             "increment or decrement would overflow"},
            {["RPUSH", hash, "a"], "a key that must be a hash is a list"},
            {["SET", "histogram_METRIC_KEYS", "a"], "a key that must be a set is a string"},
            {["SET", "series:app_broken", "a"], "a key that must be a zset is a string"}
          ],
          stored <- [false, true],
          limit <- [0, 1000] do
        check_failed_write(command, "Redis answered: ERR " <> message, stored, limit)
      end
    end

    test "stores no total that Redis cannot add" do
      redis = TestRedis.start()
      broken = metric(redis, histogram(:broken, "", buckets: [1]))
      entry = observed(broken, 1.0, [1, Integer.pow(2, 64) - 1])
      assert [{:failed, _}] = write!(settings(redis.url), [entry])
      assert TestRedis.dump(redis) == %{}
    end

    test "compares the stored definition" do
      redis = TestRedis.start()
      settings = settings(redis.url)
      plain = metric(redis, counter(:jobs_total, ""))
      labelled = metric(redis, counter(:jobs_total, "", labels: [:queue]))
      TestRedis.run(redis, ["HSET", hd(plain.keys), "__meta", ~S({"labelNames":null})])

      assert write!(settings, [counted(plain, 1.0), counted(labelled, 1.0, ["a"])]) ==
               [:stored, :differs]

      assert TestRedis.run(redis, ["HLEN", hd(plain.keys)]) == 2

      same = metric(redis, histogram(:seconds, "", buckets: [1, 2.5]))
      other = metric(redis, histogram(:seconds, "", buckets: [1, 2]))
      meta = ~S({"labelNames":[],"buckets":[1.0,2.5]})
      TestRedis.run(redis, ["HSET", hd(same.keys), "__meta", meta])
      entries = for metric <- [same, other], do: observed(metric, 1.0, [1, 0, 0])
      assert write!(settings, entries) == [:stored, :differs]
      assert TestRedis.run(redis, ["HLEN", hd(same.keys)]) == 3
    end

    test "refuses another layout" do
      redis = TestRedis.start()
      jobs = metric(redis, counter(:jobs_total, ""))
      layout = TestRedis.key(redis, "layout")

      for {command, message} <- [
            {["SET", layout, "2\xFF"],
             "the store has layout version [2?], which this version of elixir-metrics does not support"},
            {["HSET", layout, "a", "b"],
             "could not read the layout version: Redis answered: WRONGTYPE"}
          ] do
        TestRedis.run(redis, ["DEL", layout])
        TestRedis.run(redis, command)
        before = TestRedis.dump(redis)
        entries = [counted(jobs, 1.0), counted(jobs, 2.0)]

        assert write!(settings(redis.url), entries) ==
                 [{:layout, message}, {:layout, message}]

        assert TestRedis.dump(redis) == before
      end

      TestRedis.run(redis, ["DEL", layout])
      assert write!(settings(redis.url), [counted(jobs, 1.0)]) == [:stored]
    end

    test "does not name a restricted user" do
      failed = [{:failed, @refused_user}]

      for {rule, expected} <- [
            {"-hincrbyfloat", failed},
            {"-hincrby", failed},
            {"-type", failed},
            {"-zcard", failed},
            {"-evalsha", failed},
            {"-get", [{:layout, "could not read the layout version: " <> @refused_user}]},
            {"-script", {:error, @refused_user}},
            {"resetkeys", failed}
          ] do
        redis = TestRedis.start()
        user = Base.encode16(:crypto.strong_rand_bytes(8))
        rules = ["on", ">pass" <> user, "~*", "+@all", rule]
        TestRedis.run(redis, ["ACL", "SETUSER", user | rules])
        settings = redis.url |> with_login("#{user}:pass#{user}") |> settings()
        seconds = metric(redis, histogram(:seconds, "", buckets: [1]))

        result =
          case write(nil, settings, [observed(seconds, 1.0, [1, 0])]) do
            {:error, message} ->
              {:error, message}

            {connection, outcomes} ->
              Connection.close(connection)
              outcomes
          end

        TestRedis.run(redis, ["ACL", "DELUSER", user])
        assert {rule, result} == {rule, expected}
        assert TestRedis.dump(redis) == %{}
      end
    end

    test "does not repeat a wrong password" do
      settings = TestRedis.start().url |> with_login("user:secret") |> settings()
      assert write(nil, settings, some_entries(1)) == {:error, "Redis answered: WRONGPASS"}
    end

    test "uses the database of the address" do
      redis = TestRedis.start(15)
      jobs = metric(redis, counter(:jobs_total, ""))
      assert write!(settings(redis.url), [counted(jobs, 1.0)]) == [:stored]
      assert TestRedis.run(redis, ["HLEN", hd(jobs.keys)]) == 2
    end

    test "reports a database that does not exist" do
      url = String.replace_suffix(TestRedis.start().url, "/0", "/100000")

      assert write(nil, settings(url), some_entries(1)) ==
               {:error, "Redis answered: ERR DB index is out of range"}
    end
  end

  test "sends each entry once" do
    stub =
      Stub.start(fn
        _, 3, _ -> "-NOSCRIPT No matching script.\r\n"
        _, 5, _ -> "-ERR unknown command 'EVALSHA', with args beginning with: 'a' 'secret'\r\n"
        connection, index, command -> accept(connection, index, command)
      end)

    assert write!(settings(stub.url), some_entries(4)) == [
             :stored,
             {:failed, "Redis answered: NOSCRIPT"},
             :stored,
             {:failed, "Redis answered: ERR unknown command 'EVALSHA'"}
           ]

    assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA EVALSHA EVALSHA EVALSHA"]
  end

  test "a refused script sends nothing" do
    for {reply, message} <- [
          {"-OOM command not allowed\r\n", "Redis answered: OOM"},
          {"-LOADING Redis is loading the dataset in memory\r\n", "Redis answered: LOADING"}
        ] do
      stub = answering(1, reply)
      settings = settings(stub.url)
      for _ <- 1..2, do: assert(write(nil, settings, some_entries(1)) == {:error, message})
      assert Stub.commands(stub) == ["AUTH SCRIPT", "AUTH SCRIPT"]
    end
  end

  test "tells a refused database from a refused login" do
    login = "Redis refused the login"
    unknown = "ERR unknown command 'SELECT'"
    cluster = "ERR SELECT is not allowed in cluster mode"

    for {index, path, reply, message} <- [
          {1, "/1", cluster, "Redis answered: " <> cluster},
          {1, "/1", unknown <> ", with args beginning with: '1' ", "Redis answered: " <> unknown},
          {1, "/1", "ERR invalid DB index", "Redis answered: ERR invalid DB index"},
          {0, "/1", "ERR unknown command 'AUTH', with args beginning with: 'select' ", login},
          {0, "/1", "ERR invalid password", login},
          {0, "", "ERR no user may select this", login}
        ] do
      stub =
        Stub.start(fn _, at, _ -> if at == index, do: "-#{reply}\r\n", else: "+OK\r\n" end)

      assert write(nil, settings(stub.url <> path), some_entries(1)) == {:error, message}
    end
  end

  test "a connection that is refused later is not tried again" do
    stub = answering(3, "-LOADING Redis is loading the dataset in memory\r\n")
    settings = settings(stub.url)
    assert {connection, [:stored]} = write(nil, settings, some_entries(1))

    assert write(connection, settings, some_entries(1)) ==
             {:error, "Redis answered: LOADING"}

    assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA SCRIPT"]
  end

  test "one deadline covers a whole group" do
    good = fn
      ["EVALSHA" | _] -> ":1\r\n"
      _ -> "+OK\r\n"
    end

    silent_at = fn silent ->
      fn _, index, command -> if index == silent, do: "", else: good.(command) end
    end

    slow = fn pause ->
      fn _, _, command ->
        Process.sleep(pause)
        good.(command)
      end
    end

    for {answer, timeout} <- [
          {silent_at.(0), 300},
          {silent_at.(1), 300},
          {silent_at.(2), 300},
          {silent_at.(10), 300},
          {slow.(20), 300},
          {slow.(700), 1000}
        ] do
      stub = Stub.start(answer)
      settings = settings(stub.url <> "/1")
      start = System.monotonic_time(:millisecond)
      assert write(nil, settings, some_entries(200), timeout) == {:error, late()}
      assert System.monotonic_time(:millisecond) - start < timeout + 700
      assert_receive {:connection_ended, 0}
      assert [_] = Stub.commands(stub)
    end
  end

  test "a slow answer on an old connection is not tried again" do
    stub = answering(3, "")
    settings = settings(stub.url)
    assert {connection, [:stored]} = write(nil, settings, some_entries(1))
    assert write(connection, settings, some_entries(1), 300) == {:error, late()}
    assert_receive {:connection_ended, 0}
    assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA SCRIPT"]
  end

  test "does nothing when the time is over" do
    stub = Stub.start(&accept/3)
    settings = settings(stub.url)
    assert Connection.ready(nil, settings, deadline(0)) == {:error, late()}
    assert {:ok, connection} = Connection.ready(nil, settings, deadline())
    assert Connection.write(connection, some_entries(1), 1, deadline(0)) == {:error, late()}
    assert_receive {:connection_ended, 0}
    assert Stub.commands(stub) == ["AUTH SCRIPT"]
  end

  test "ends a connection attempt at the deadline" do
    settings = settings(full_server())
    start = System.monotonic_time(:millisecond)
    assert write(nil, settings, some_entries(1), 300) == {:error, late()}
    assert System.monotonic_time(:millisecond) - start < 1000
  end

  test "leaves no connection when its owner is killed while connecting" do
    for url <- [full_server(), Stub.start(fn _, _, _ -> "" end).url] do
      settings = settings(url)
      owner = spawn(fn -> Connection.ready(nil, settings, deadline()) end)
      connection = wait_for(fn -> Process.whereis(settings.name) end)
      socket_owner = wait_for(fn -> socket_owner(connection) end)
      monitors = for pid <- [connection, socket_owner], do: Process.monitor(pid)
      Process.exit(owner, :kill)
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, _, _, _})
    end

    assert_receive {:connection_ended, 0}
  end

  test "the end of a killed owner's deadline leaves the next connection alone" do
    stub =
      Stub.start(fn
        0, _, _ -> ""
        connection, index, command -> accept(connection, index, command)
      end)

    settings = settings(stub.url)
    end_of_first = deadline(500)
    owner = spawn(fn -> Connection.ready(nil, settings, end_of_first) end)
    wait_for(fn -> Stub.commands(stub) == ["AUTH"] end)
    Process.exit(owner, :kill)
    assert_receive {:connection_ended, 0}

    assert {:ok, connection} = Connection.ready(nil, settings, deadline())
    refute_receive {:EXIT, ^connection, _}, end_of_first + 200 - deadline(0)
    Connection.close(connection)
  end

  test "leaves no socket when the server reads nothing" do
    stub =
      Stub.start(fn
        _, 2, _ -> Process.sleep(:infinity)
        connection, index, command -> accept(connection, index, command)
      end)

    [entry] = some_entries(1)
    entry = %{entry | member: String.duplicate("a", 1_000_000)}
    settings = settings(stub.url)
    {:ok, connection} = Connection.ready(nil, settings, deadline())

    socket =
      connection |> socket_owner() |> Process.info(:links) |> elem(1) |> Enum.find(&is_port/1)

    assert Connection.write(connection, List.duplicate(entry, 50), 1, deadline(300)) ==
             {:error, late()}

    wait_for(fn -> Port.info(socket) == nil end)
  end

  test "connects again when an idle connection was closed" do
    stub =
      Stub.start(fn
        0, 3, _ -> :hang_up
        connection, index, command -> accept(connection, index, command)
      end)

    settings = settings(stub.url)
    assert {connection, [:stored]} = write(nil, settings, some_entries(1))
    assert {connection, [:stored, :stored]} = write(connection, settings, some_entries(2))
    assert {connection, [:stored]} = write(connection, settings, some_entries(1))
    Connection.close(connection)

    assert Stub.commands(stub) ==
             ["AUTH SCRIPT EVALSHA SCRIPT", "AUTH SCRIPT EVALSHA EVALSHA SCRIPT EVALSHA"]
  end

  test "connects again when the connection was killed" do
    stub = Stub.start(&accept/3)
    settings = settings(stub.url)
    assert {connection, [:stored]} = write(nil, settings, some_entries(1))
    Process.exit(connection, :kill)
    assert_receive {:EXIT, ^connection, :killed}
    assert {connection, [:stored]} = write(connection, settings, some_entries(1))
    Connection.close(connection)
  end

  test "connects again only once" do
    stub =
      Stub.start(fn
        0, index, command when index != 3 -> accept(0, index, command)
        _, _, _ -> :hang_up
      end)

    settings = settings(stub.url)
    assert {connection, [:stored]} = write(nil, settings, some_entries(1))
    assert write(connection, settings, some_entries(1)) == {:error, @failed}
    assert write(nil, settings, some_entries(1)) == {:error, @failed}
    assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA SCRIPT", "AUTH", "AUTH"]
  end

  test "a broken group is not sent again" do
    for count <- [2, 5000] do
      stub = answering(2, :hang_up)
      assert write(nil, settings(stub.url), some_entries(count)) == {:error, @failed}
      assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA"]
    end
  end

  test "an unexpected answer ends the group" do
    for reply <- [
          ":7\r\n",
          "$-1\r\n",
          "+OK\r\n",
          "*0\r\n",
          "*2\r\n:5\r\n$1\r\na\r\n",
          "*2\r\n:-2\r\n:1\r\n",
          "?\r\n"
        ] do
      stub = answering(2, reply)
      assert write(nil, settings(stub.url), some_entries(2)) == {:error, @failed}
      assert_receive {:connection_ended, 0}
    end
  end

  test "ends Redix's processes when it closes" do
    settings = settings(Stub.start(&accept/3).url)
    {:ok, connection} = Connection.ready(nil, settings, deadline())
    assert Connection.close(connection) == :ok
    assert_receive {:connection_ended, 0}
    refute_received {:EXIT, _, _}
    assert Connection.close(connection) == :ok
    assert Connection.close(nil) == :ok
  end

  test "connects to an IPv6 address" do
    {:ok, listener} = :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    assert write(nil, settings("redis://:secret@[::1]:#{port}"), some_entries(1), 300) ==
             {:error, late()}

    assert {:ok, _} = :gen_tcp.accept(listener, 0)
  end

  # Needs two definitions of one name in one instance, which the start refuses.
  defp replay(%{"name" => "conflict_in_process"}), do: :ok

  defp replay(example) do
    redis = TestRedis.start()
    set = example["settings"]
    swap = &String.replace(&1, "{#{set["prefix"]}}", TestRedis.key(redis, ""))
    for command <- example["before"], do: TestRedis.run(redis, Enum.map(command, swap))

    options = [
      namespace: set["namespace"],
      max_series: set["max_series"],
      default_labels: for({name, value} <- set["default_labels"], do: {:"#{name}", value})
    ]

    {metrics, steps} = Enum.split_with(example["steps"], &(&1["op"] in ["counter", "histogram"]))

    metrics =
      Map.new(metrics, fn step ->
        buckets = if step["buckets"], do: [buckets: step["buckets"]], else: []

        definition = %VennacorMetrics.Definition{
          kind: String.to_existing_atom(step["op"]),
          name: step["name"],
          help: step["help"],
          options: [labels: step["labels"]] ++ buckets
        }

        {{step["writer"], step["name"]}, {step, metric(redis, definition, options)}}
      end)

    entries =
      for step <- steps do
        {defined, metric} = metrics[{step["writer"], step["name"]}]

        labels =
          Enum.map(defined["labels"], &step["labels"][&1]) ++ Map.values(set["default_labels"])

        labels = Enum.map(labels, &VennacorMetrics.Text.clean/1)
        value = step["value"]

        case defined["buckets"] do
          nil ->
            counted(metric, value / 1, labels)

          bounds ->
            first = Enum.find_index(bounds, &(value <= &1)) || length(bounds)
            counts = for i <- 0..length(bounds), do: if(i == first, do: 1, else: 0)
            observed(metric, value / 1, counts, labels)
        end
      end

    outcomes = write!(settings(redis.url), entries)

    for {step, outcome} <- Enum.zip(steps, outcomes),
        do: assert({example["name"], outcome == :stored} == {example["name"], !step["refused"]})

    check_store(redis, example, swap)
  end

  defp check_store(redis, example, swap) do
    expected =
      Map.new(example["store"], fn
        {key, list} when is_list(list) -> {swap.(key), list |> Enum.map(swap) |> Enum.sort()}
        {key, value} -> {swap.(key), value}
      end)

    stored =
      Map.new(TestRedis.dump(redis), fn
        {key, %{"__meta" => meta} = hash} ->
          {key, %{hash | "__meta" => Jason.decode!(meta)}}

        {key, %{} = series} ->
          {key, Map.new(series, fn {member, at} -> {member, String.to_integer(at)} end)}

        other ->
          other
      end)

    assert {example["name"], stored} == {example["name"], expected}
  end

  defp check_failed_write([kind, key | arguments], message, stored, limit) do
    redis = TestRedis.start()
    settings = settings(redis.url)
    histogram = histogram(:broken, "", labels: [:queue], buckets: [1, 2, 3])
    broken = metric(redis, histogram, max_series: limit)
    key = TestRedis.key(redis, key)

    if stored do
      assert write!(settings, [observed(broken, 0.1, [5, 6, 0, 0], ["a"])]) == [:stored]
    end

    if kind != "HSET", do: TestRedis.run(redis, ["DEL", key])
    TestRedis.run(redis, [kind, key | arguments])
    before = TestRedis.dump(redis)

    bad = observed(broken, 4.5, [1, 1, 1, 0], ["a"])
    good = redis |> metric(counter(:good_total, "")) |> counted(1.0)
    assert write!(settings, [bad]) == [{:failed, message}]
    assert TestRedis.dump(redis) == before
    assert write!(settings, [bad, good]) == [{:failed, message}, :stored]
    assert Map.take(TestRedis.dump(redis), Map.keys(before)) == before

    if kind == "HSET" do
      other = observed(broken, 1.5, [0, 1, 0, 0], ["b"])
      assert write!(settings, [bad, other]) == [{:failed, message}, :stored]
      fields = for bound <- [~S("sum"), "2"], do: ~s({"b":#{bound},"labelValues":["b"]})
      assert TestRedis.run(redis, ["HMGET", key | fields]) == ["1.5", "1"]
    end
  end

  defp with_login(url, login), do: URI.to_string(%{URI.parse(url) | userinfo: login})

  # Linux leaves further attempts unanswered once the queue of a listening socket is full.
  defp full_server do
    {:ok, listener} = :gen_tcp.listen(0, backlog: 0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    fill(port)
    "redis://user:secret@127.0.0.1:#{port}"
  end

  defp fill(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [], 100) do
      {:ok, _} -> fill(port)
      {:error, :timeout} -> :ok
    end
  end

  defp socket_owner(connection) do
    {:links, links} = Process.info(connection, :links)
    Enum.find(links, &(is_pid(&1) and Process.info(&1, :parent) == {:parent, connection}))
  end

  defp wait_for(check, left \\ 500) do
    if result = check.() do
      result
    else
      assert left > 0
      Process.sleep(10)
      wait_for(check, left - 1)
    end
  end
end
