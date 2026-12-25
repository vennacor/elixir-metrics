defmodule VennacorMetrics.QueueSizes do
  @moduledoc false
  use GenServer, shutdown: :brutal_kill

  alias VennacorMetrics.Definition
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
    for setting <- settings, conf = conf(setting.oban), do: measure(instance, setting, conf)
    {:noreply, state, @interval}
  end

  defp conf(name) do
    Oban.config(name)
  rescue
    _not_running -> nil
  end

  defp measure(instance, %{oban: name, queues: queues}, conf) do
    {:ok, %{rows: rows}} = Oban.Repo.query(conf, statement(conf.prefix), [queues])
    connection = Jobs.connection(name)

    empty = for queue <- queues, state <- Map.values(@states), into: %{}, do: {{queue, state}, 0}

    sizes =
      Enum.reduce(rows, empty, fn [queue, state, size, _age], sizes ->
        Map.update!(sizes, {queue, @states[state]}, &(&1 + size))
      end)

    ages = for [queue, "available", _size, age] <- rows, into: %{}, do: {queue, max(age, 0)}

    for {{queue, state}, size} <- sizes do
      labels = [connection: connection, queue: queue, state: state]
      VennacorMetrics.record(instance, :set, @size, size, labels, :report)
    end

    for queue <- queues do
      labels = [connection: connection, queue: queue]
      VennacorMetrics.record(instance, :set, @age, Map.get(ages, queue, 0), labels, :report)
    end
  catch
    _, _ -> Telemetry.report(instance, "the sizes of the queues were not measured")
  end

  # Older databases do not know every state, and refuse a query that names an unknown one.
  @spec statement(String.t() | false | nil) :: String.t()
  def statement(prefix) do
    schema = if prefix, do: ~s("#{String.replace(prefix, ~s("), ~s(""))}".), else: ""
    states = Enum.map_join(Map.keys(@states), ", ", &"'#{&1}'")

    """
    SELECT queue, state::text, count(*),
      extract(epoch FROM timezone('UTC', now()) - min(scheduled_at))::float
    FROM #{schema}oban_jobs
    WHERE state = ANY (ARRAY(
        SELECT state FROM unnest(enum_range(NULL::#{schema}oban_job_state)) AS state
        WHERE state::text IN (#{states})
      ))
      AND queue = ANY ($1)
    GROUP BY queue, state
    """
  end
end
