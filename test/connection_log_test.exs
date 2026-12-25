defmodule VennacorMetrics.ConnectionLogTest do
  use VennacorMetrics.ConnectionCase

  import ExUnit.CaptureLog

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
