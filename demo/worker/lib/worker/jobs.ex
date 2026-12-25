defmodule Worker.Jobs do
  use GenServer

  require Logger

  def start_link(_options), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil) do
    # Without this, a stop cuts off the job under way.
    Process.flag(:trap_exit, true)
    send(self(), :next)
    {:ok, nil}
  end

  @impl true
  def handle_info(:next, state) do
    case Redix.command(Worker.Queue, ["BLPOP", "jobs", "0.2"]) do
      {:ok, nil} ->
        :ok

      {:ok, [_key, text]} ->
        handle_text(text)

      {:error, error} ->
        Logger.error("the queue failed, trying again: #{Exception.message(error)}")
        Process.sleep(500)
    end

    send(self(), :next)
    {:noreply, state}
  end

  def handle_job(%{"id" => id, "fail" => fail}) do
    VennacorMetrics.time(:job_seconds, [queue: "mail"], fn ->
      VennacorMetrics.set(:worker_busy, 1)
      VennacorMetrics.time(:worker_mail_seconds, [provider: "ses"], fn -> Process.sleep(5) end)
      if fail, do: Logger.error("could not send the mail of order #{id}")

      VennacorMetrics.inc(:jobs_total,
        queue: "mail",
        result: if(fail, do: "failed", else: "done")
      )

      VennacorMetrics.set(:worker_busy, 0)
    end)
  end

  defp handle_text(text) do
    case JSON.decode(text) do
      {:ok, %{"id" => _, "fail" => _} = job} -> handle_job(job)
      _ -> Logger.error("skipped a job that is not valid")
    end
  end
end
