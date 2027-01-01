defmodule VennacorMetrics.QueueSizes do
  @moduledoc false
  use GenServer, shutdown: :brutal_kill

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Diagnostics
  alias VennacorMetrics.Jobs
  alias VennacorMetrics.Telemetry

  @compile {:no_warn_undefined, [Oban, Oban.Repo]}

  @size "queue_size"
  @age "queue_oldest_pending_job_age_seconds"
  @first 1000
  @interval 15_000
  @states %{
    "available" => "pending",
    "scheduled" => "delayed",
    "retryable" => "delayed",
    "suspended" => "delayed",
    "executing" => "reserved"
  }

  @spec definitions() :: [Definition.t()]
  def definitions do
    [
      Definition.gauge(@size, "Jobs in the queue", labels: [:connection, :queue, :state]),
      Definition.gauge(@age, "Time the oldest pending job has been due",
        labels: [:connection, :queue]
      )
    ]
  end

  @spec start_link((-> map())) :: GenServer.on_start()
  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    %{instance: instance, queue_sizes: settings} = config.()
    {:ok, {instance, settings}, @first}
  end

  @impl true
  def handle_info(_message, {instance, settings} = state) do
    for setting <- settings, do: measure(instance, setting)
    {:noreply, state, @interval}
  end

  def measure(instance, setting, clock \\ &Diagnostics.now/0)

  def measure(instance, %{connection: connection} = setting, clock) do
    config = VennacorMetrics.Instance.config(instance)
    conf = conf(setting.oban)
    read = fn -> if conf, do: values(setting, conf), else: :error end

    result =
      Diagnostics.collect(
        config,
        "queue_sizes:" <> connection,
        read,
        clock,
        4 * length(setting.queues)
      )

    if result == :error && conf && !VennacorMetrics.Fake.find(instance), do: report(instance)
    result
  end

  def measure(instance, setting, _clock) do
    if conf = conf(setting.oban) do
      for {name, value, labels} <- values(setting, conf) do
        VennacorMetrics.record(instance, :set, name, value, labels, :report)
      end
    end
  catch
    _, _ -> report(instance)
  end

  defp report(instance),
    do: Telemetry.report(instance, "the sizes of the queues were not measured")

  defp conf(name) do
    Oban.config(name)
  catch
    _, _ -> nil
  end

  defp values(%{oban: name, queues: queues}, conf) do
    {:ok, %{rows: rows}} = Oban.Repo.query(conf, statement(conf.prefix), [queues])
    connection = Jobs.connection(name)

    empty = for queue <- queues, state <- Map.values(@states), into: %{}, do: {{queue, state}, 0}

    sizes =
      for [queue, state, size, _age] <- rows, is_map_key(@states, state), reduce: empty do
        sizes -> Map.update!(sizes, {queue, @states[state]}, &(&1 + size))
      end

    ages = for [queue, "available", _size, age] <- rows, into: %{}, do: {queue, max(age, 0)}

    depths =
      for {{queue, state}, size} <- sizes do
        {@size, size, [connection: connection, queue: queue, state: state]}
      end

    depths ++
      for queue <- queues do
        {@age, Map.get(ages, queue, 0), [connection: connection, queue: queue]}
      end
  end

  # Unfinished states sort before `completed`, and older databases refuse the name of a newer one.
  @spec statement(String.t() | false | nil) :: String.t()
  def statement(prefix) do
    schema = if prefix, do: ~s("#{String.replace(prefix, ~s("), ~s(""))}".), else: ""

    """
    SELECT queue, state::text, count(*),
      extract(epoch FROM timezone('UTC', now()) - min(scheduled_at))::float
    FROM #{schema}oban_jobs
    WHERE state < 'completed' AND queue = ANY ($1)
    GROUP BY queue, state
    """
  end
end
