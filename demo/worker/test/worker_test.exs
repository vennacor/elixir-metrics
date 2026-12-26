defmodule WorkerTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import VennacorMetrics.Testing

  setup do
    start_supervised!({VennacorMetrics, Worker.Metrics.settings("redis://127.0.0.1:6379/0")})
    fake()
  end

  for {fail, result} <- [{false, "done"}, {true, "failed"}] do
    test "a job that is #{result} is counted" do
      capture_log(fn ->
        Worker.Jobs.handle_job(%{"id" => 1, "fail" => unquote(fail)})
      end)

      assert_incremented(:jobs_total, by: 1)
      assert_incremented(:jobs_total, by: 1, labels: [queue: "mail", result: unquote(result)])
      assert_observed(:job_seconds, times: 1, labels: [queue: "mail"])
      assert_observed(:worker_mail_seconds, times: 1, labels: [provider: "ses"])
      assert_incremented(:worker_busy, by: 1)
    end
  end
end
