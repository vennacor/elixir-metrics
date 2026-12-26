defmodule WorkerTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import VennacorMetrics.Testing

  setup do
    start_supervised!({VennacorMetrics, Worker.Metrics.settings("redis://127.0.0.1:6379/0")})
    :ok
  end

  defp busy do
    [_, busy] = Regex.run(~r/^worker_busy (.+)$/m, VennacorMetrics.render())
    busy
  end

  for {fail, result} <- [{false, "done"}, {true, "failed"}] do
    test "a job that is #{result} is counted" do
      fake()

      capture_log(fn ->
        Worker.Jobs.handle_job(%{"id" => 1, "fail" => unquote(fail)})
      end)

      assert_incremented(:jobs_total, by: 1)
      assert_incremented(:jobs_total, by: 1, labels: [queue: "mail", result: unquote(result)])
      assert_observed(:job_seconds, times: 1, labels: [queue: "mail"])
      assert_observed(:worker_mail_seconds, times: 1, labels: [provider: "ses"])
    end
  end

  test "worker_busy is the number of jobs that run at once" do
    test = self()

    hold = fn
      %{meta: %{mfa: {Worker.Jobs, _, _}}}, _ ->
        send(test, {:running, self()})

        receive do
          :go_on -> :stop
        end

      _, _ ->
        :ignore
    end

    :ok = :logger.add_primary_filter(:hold, {hold, nil})
    on_exit(fn -> :logger.remove_primary_filter(:hold) end)

    jobs =
      for id <- 1..3 do
        Task.async(fn -> Worker.Jobs.handle_job(%{"id" => id, "fail" => true}) end)
      end

    running =
      for _ <- jobs do
        assert_receive {:running, job}, 5000
        job
      end

    assert busy() == "3"
    for job <- running, do: send(job, :go_on)
    Task.await_many(jobs)
    assert busy() == "0"
  end

  test "worker_busy goes down after a job that raises" do
    assert_raise Protocol.UndefinedError, fn ->
      Worker.Jobs.handle_job(%{"id" => %{}, "fail" => true})
    end

    assert busy() == "0"
  end
end
