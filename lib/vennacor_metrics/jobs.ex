defmodule VennacorMetrics.Jobs do
  @moduledoc false

  alias VennacorMetrics.Ecto
  alias VennacorMetrics.Definition
  alias VennacorMetrics.Telemetry

  @duration "queue_job_duration_seconds"
  @wait "queue_job_wait_seconds"
  @events [[:oban, :job, :stop], [:oban, :job, :exception]]
  @statuses %{
    success: "processed",
    failure: "released",
    snoozed: "released",
    discard: "failed",
    cancelled: "failed"
  }

  def subscriptions, do: [{@duration, @events}, {@wait, @events}]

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

  @spec attach(map()) :: :ok
  def attach(%{instance: instance} = config) do
    config = %{
      instance: instance,
      owner: config.owner,
      ecto: config.ecto != nil,
      jobs: config.jobs
    }

    events = if config.ecto, do: [[:oban, :job, :start] | @events], else: @events

    Telemetry.attach(
      instance,
      :jobs,
      events,
      "a job was not recorded",
      fn [:oban, :job, event], measurements, metadata ->
        handle(event, measurements, metadata, config)
      end
    )
  end

  defp handle(:start, _, %{conf: conf} = metadata, config) do
    inline? = Map.get(conf, :testing) == :inline or Map.get(conf, :engine) == Oban.Engines.Inline
    Ecto.open_job(config.instance, config.owner, job_key(metadata), inline?)
  end

  defp handle(event, measurements, %{conf: conf, job: job} = metadata, config) do
    instance = config.instance

    if config.ecto do
      scope = Ecto.take(instance, job_key(metadata))
      Ecto.record(instance, scope, :job, job.worker)
    end

    if config.jobs do
      labels = [connection: connection(conf.name), queue: job.queue, job_class: job.worker]
      status = status(event, metadata.state)
      observe(instance, @duration, measurements.duration, [status: status] ++ labels)

      if job.attempt == 1 and job.meta["snoozed"] in [nil, 0],
        do: observe(instance, @wait, max(measurements.queue_time, 0), labels)
    end
  end

  defp job_key(%{conf: conf, job: job}) do
    {:job, {conf.name, Map.get(job, :id), job.attempt, job.worker, Map.get(job, :attempted_at)}}
  end

  @spec connection(term()) :: String.t()
  def connection(Oban), do: "oban"
  def connection(name), do: inspect(name)

  defp status(_event, state) when is_map_key(@statuses, state), do: @statuses[state]
  defp status(:exception, _state), do: "failed"
  defp status(:stop, _state), do: "processed"

  defp observe(instance, name, native, labels) do
    seconds = native / System.convert_time_unit(1, :second, :native)
    VennacorMetrics.record(instance, :observe, name, seconds, labels, :report)
  end
end
