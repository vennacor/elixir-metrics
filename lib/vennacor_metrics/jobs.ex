defmodule VennacorMetrics.Jobs do
  @moduledoc false

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Telemetry

  @duration "queue_job_duration_seconds"
  @wait "queue_job_wait_seconds"
  @statuses %{
    success: "processed",
    failure: "released",
    snoozed: "released",
    discard: "failed",
    cancelled: "failed"
  }

  @spec definitions() :: [Definition.t()]
  def definitions do
    [
      Definition.histogram(@duration, "Duration of one attempt of a job",
        labels: [:connection, :queue, :job_class, :status],
        buckets: [0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300, 900]
      ),
      Definition.histogram(@wait, "Time a job was due before its first attempt",
        labels: [:connection, :queue, :job_class],
        buckets: [0, 1, 5, 10, 30, 60, 300, 900, 3600]
      )
    ]
  end

  @spec attach(atom()) :: :ok
  def attach(instance) do
    Telemetry.attach(
      instance,
      :jobs,
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      "a job was not recorded",
      fn [:oban, :job, event], measurements, %{conf: conf, job: job, state: state} ->
        labels = [connection: connection(conf.name), queue: job.queue, job_class: job.worker]
        duration = seconds(measurements.duration)
        labels_with_status = [status: status(event, state)] ++ labels

        VennacorMetrics.record(
          instance,
          :observe,
          @duration,
          duration,
          labels_with_status,
          :report
        )

        if job.attempt == 1 and job.meta["snoozed"] in [nil, 0] do
          wait = max(seconds(measurements.queue_time), 0)
          VennacorMetrics.record(instance, :observe, @wait, wait, labels, :report)
        end
      end
    )
  end

  @spec connection(term()) :: String.t()
  def connection(Oban), do: "oban"
  def connection(name), do: inspect(name)

  defp status(_event, state) when is_map_key(@statuses, state), do: @statuses[state]
  defp status(:exception, _state), do: "failed"
  defp status(:stop, _state), do: "processed"

  defp seconds(native), do: native / System.convert_time_unit(1, :second, :native)
end
