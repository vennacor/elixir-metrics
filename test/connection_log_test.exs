defmodule VennacorMetrics.ConnectionLogTest do
  use VennacorMetrics.ConnectionCase

  import ExUnit.CaptureLog

  alias VennacorMetrics.Instance
  alias VennacorMetrics.Report
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Shared.Sender

  # Crash reports of processes that fail while starting are only logged with this setting.
  setup_all do
    restart_logger(handle_sasl_reports: true, level: :warning)
    on_exit(fn -> restart_logger(handle_sasl_reports: false, level: :debug) end)
  end

  @login "Redis refused the login"
  @failed "the connection to Redis failed"

  test "a Redis that is down or refuses is named by its problem alone, and logs nothing" do
    closed = fn ->
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)
      "redis://user:secret@127.0.0.1:#{port}"
    end

    unknown = "redis://user:secret@#{String.duplicate("a", 64)}.invalid"

    cases = [
      {closed.(), "connection refused"},
      {unknown, "the Redis host was not found"},
      {refusing("AUTH", "-ERR login failed for user user with secret\r\n"), @login},
      {refusing("AUTH", "-ERR unknown command `AUTH`, with args: `user` `secret`\r\n"), @login},
      {refusing("AUTH", "-WRONGPASS user secret\r\n"), "Redis answered: WRONGPASS"},
      {refusing("SELECT", "-ERR DB index is out of range\r\n"),
       "Redis answered: ERR DB index is out of range"},
      {refusing("SCRIPT", "-ERR unknown command `SCRIPT`, with args: `user` `secret`\r\n"),
       "Redis answered: ERR unknown command `SCRIPT`"},
      {refusing("AUTH", :hang_up), @failed},
      {refusing("SELECT", :hang_up), @failed},
      {refusing("SCRIPT", :hang_up), @failed},
      {refusing("EVALSHA", :hang_up), @failed},
      {refusing("AUTH", ""), late()},
      {refusing("SCRIPT", ""), late()}
    ]

    for {url, message} <- cases do
      log =
        capture_log(fn ->
          assert write(nil, settings(url), some_entries(1), 500) == {:error, message}
        end)

      assert {message, log} == {message, ""}
    end
  end

  test "a corrupt answer fails the group and logs nothing" do
    for {step, index} <- Enum.with_index(["AUTH", "SELECT", "SCRIPT", "EVALSHA"]),
        reply <- ["?\r\n", "*x\r\n", "+OK\r\n+OK\r\n", "$-7\r\n"] do
      stub =
        Stub.start(fn
          0, ^index, _ -> reply
          0, _, _ -> "+OK\r\n"
          connection, index, command when index > 2 -> accept(connection, index, command)
          _, _, _ -> "+OK\r\n"
        end)

      settings = settings(stub.url <> "/1")

      log =
        capture_log(fn ->
          assert {step, reply, write(nil, settings, some_entries(1))} ==
                   {step, reply, {:error, @failed}}

          assert {connection, [:stored]} = write(nil, settings, some_entries(1))
          Connection.close(connection)
        end)

      assert {step, reply, log} == {step, reply, ""}
    end
  end

  test "a corrupt answer without a login logs nothing either" do
    stub = answering(0, "?\r\n")
    settings = settings("redis://" <> stub.address)

    assert capture_log(fn ->
             assert write(nil, settings, some_entries(1)) == {:error, @failed}
           end) == ""
  end

  test "an idle connection that is closed logs nothing" do
    stub =
      Stub.start(fn
        0, 2, _ -> {:last, ":1\r\n"}
        connection, index, command -> accept(connection, index, command)
      end)

    settings = settings(stub.url)

    log =
      capture_log(fn ->
        assert {connection, [:stored]} = write(nil, settings, some_entries(1))
        assert_receive {:connection_ended, 0}
        assert {connection, [:stored]} = write(connection, settings, some_entries(1))
        Connection.close(connection)
      end)

    assert log == ""
    assert Stub.commands(stub) == ["AUTH SCRIPT EVALSHA", "AUTH SCRIPT EVALSHA"]
  end

  test "no crash report of any process contains the address or the login" do
    stub = Stub.start(&accept/3)
    options = [shared: [url: stub.url, namespace: "", send: true], metrics: [jobs()]]
    instance = :"metrics_#{System.unique_integer([:positive])}"

    crash = fn process ->
      catch_exit(GenServer.call(process, :unknown))
    end

    kill = fn process ->
      monitor = Process.monitor(process)
      Process.exit(process, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
    end

    processes = [
      fn -> Process.whereis(Module.concat(instance, Redis)) end,
      fn -> Process.whereis(Sender.name(instance)) end,
      fn -> Process.whereis(Buffer.name(instance)) end,
      fn -> (Instance.config(instance) || %{owner: nil}).owner end
    ]

    for {find, index} <- Enum.with_index(processes), stop <- [kill, crash] do
      log =
        capture_log(fn ->
          assert {:ok, supervisor} = VennacorMetrics.start_link(options, instance)
          VennacorMetrics.record(instance, :inc, :jobs_total, 1, [])
          assert VennacorMetrics.flush(instance) == :ok
          VennacorMetrics.record(instance, :inc, :jobs_total, 1, [])
          process = find.()
          stop.(process)
          if index > 0, do: await(fn -> find.() not in [nil, process] end)
          kill.(supervisor)
        end)

      if index > 0, do: assert(log =~ "Supervisor")
      for part <- ["user", "secret", stub.address], do: refute(log =~ part)
    end
  end

  test "messages that the buffer had not read are in no log" do
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: :warning) end)

    for send <- [
          &GenServer.cast(&1, :unknown),
          &send(&1, {:"$gen_call", {self(), make_ref()}, :unknown})
        ] do
      options = [shared: [url: "redis://localhost:1", namespace: "", send: true]]
      jobs = counter(:jobs_total, "", labels: [:user], shared: true)
      instance = :"metrics_#{System.unique_integer([:positive])}"
      :ets.delete_all_objects(Report)

      log =
        capture_log(fn ->
          assert {:ok, supervisor} =
                   VennacorMetrics.start_link([metrics: [jobs]] ++ options, instance)

          buffer = Process.whereis(Buffer.name(instance))
          monitor = Process.monitor(buffer)
          :sys.suspend(buffer)
          send.(buffer)
          VennacorMetrics.record(instance, :inc, :jobs_total, 1234.5, user: "private label")
          :sys.resume(buffer)
          assert_receive {:DOWN, ^monitor, _, _, _}
          Supervisor.stop(supervisor)
        end)

      assert log =~ "dropped shared metrics: sending them failed unexpectedly"
      for part <- ["private label", "1234.5"], do: refute(log =~ part)
    end
  end

  @tag :redis
  test "stores after the server forgot its scripts" do
    redis = TestRedis.start()
    jobs = metric(redis, counter(:jobs_total, ""))
    settings = settings(redis.url)
    assert {connection, [:stored]} = write(nil, settings, [counted(jobs, 1.0)])
    TestRedis.run(redis, ["SCRIPT", "FLUSH"])
    assert {connection, [:stored]} = write(connection, settings, [counted(jobs, 1.0)])
    Connection.close(connection)
    assert TestRedis.dump(redis)[hd(jobs.keys)] == %{"__meta" => jobs.meta, "[]" => "2"}
  end

  defp jobs, do: counter(:jobs_total, "", shared: true)

  defp await(check) do
    unless check.() do
      Process.sleep(5)
      await(check)
    end
  end

  defp restart_logger(settings) do
    Application.put_all_env(logger: settings)

    capture_log(fn ->
      Application.stop(:logger)
      Application.start(:logger)
    end)

    :ok
  end

  defp refusing(refused, reply) do
    stub =
      Stub.start(fn
        _, _, [^refused | _] -> reply
        _, _, _ -> "+OK\r\n"
      end)

    stub.url <> "/1"
  end
end
