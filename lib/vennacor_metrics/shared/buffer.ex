defmodule VennacorMetrics.Shared.Buffer do
  @moduledoc false
  use GenServer

  alias VennacorMetrics.Diagnostics
  alias VennacorMetrics.Metric
  alias VennacorMetrics.Report
  alias VennacorMetrics.Shared
  alias VennacorMetrics.Shared.Connection
  alias VennacorMetrics.Text

  @longest_queue 10_000
  @failed "dropped shared metrics: sending them failed unexpectedly"
  @stopped "dropped shared metrics: they could not be sent before the stop"
  @unexpected {:shutdown, :unexpected_message}

  @type series :: {name :: String.t(), member :: String.t()}
  @type total ::
          {name :: String.t(), member :: String.t(), sum :: float(),
           buckets :: %{non_neg_integer() => pos_integer()}}

  @spec name(atom()) :: atom()
  def name(instance), do: Module.concat(instance, __MODULE__)

  @spec start_link((-> map())) :: GenServer.on_start()
  def start_link(config),
    do: GenServer.start_link(__MODULE__, config, name: name(config.().instance))

  @doc "Adds a checked value. Waits only when the buffer is far behind."
  @spec add(map(), Metric.t(), number(), [String.t()]) :: :ok
  def add(%{instance: instance, id: id} = config, metric, value, label_values) do
    value = value / 1
    buckets = metric.buckets || []
    bucket = Enum.find_index(buckets, &(value <= &1 / 1)) || length(buckets)
    message = {:add, id, metric.name, Text.json(label_values), value, metric.buckets && bucket}

    with buffer when is_pid(buffer) <- Process.whereis(name(instance)),
         {:message_queue_len, waiting} <- Process.info(buffer, :message_queue_len) do
      if waiting > @longest_queue,
        do: GenServer.call(buffer, message, :infinity),
        else: GenServer.cast(buffer, message)
    else
      nil -> not_running(config)
    end
  catch
    :exit, _ -> not_running(config)
  end

  @doc "Starts a round, and returns the series that have a total to send."
  @spec waiting(atom()) :: [series()]
  def waiting(instance), do: GenServer.call(name(instance), :waiting, :infinity)

  @doc "Moves totals out of the buffer, unless the time is over."
  @spec take(atom(), [series()], integer()) :: {:ok, [total()]} | {:error, String.t()}
  def take(instance, group, deadline),
    do: GenServer.call(name(instance), {:take, group, deadline}, :infinity)

  @doc "Ends the group that was taken. `nil` means that nobody knows what was stored."
  @spec settle(atom(), [Connection.outcome()] | {:unsent, [total()]} | nil) :: :ok
  def settle(instance, outcomes),
    do: GenServer.call(name(instance), {:settle, outcomes}, :infinity)

  @spec stop?(term()) :: boolean()
  def stop?(reason), do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)

  @spec full(String.t(), pos_integer()) :: String.t()
  def full(name, limit),
    do: "dropped a new series of metric [#{name}]: it has reached its limit of #{limit} series"

  @impl true
  def init(config) do
    %{id: id, instance: instance, metrics: metrics, shared: settings} = config.()
    Process.flag(:trap_exit, true)

    metrics =
      for {name, %{shared: true} = metric} <- metrics, into: %{} do
        %{limit: limit} = Shared.definition(metric, settings)
        {name, %{full_name: metric.full_name, limit: limit, series: %{}, accepted: 0}}
      end

    {:ok, %{id: id, instance: instance, metrics: metrics, taken: [], round: 0}}
  end

  @impl true
  def handle_cast({:add, _, _, _, _, _} = message, state), do: {:noreply, add(state, message)}
  def handle_cast(_message, state), do: {:stop, @unexpected, state}

  @impl true
  def handle_call({:add, _, _, _, _, _} = message, _from, state),
    do: {:reply, :ok, add(state, message)}

  def handle_call(:waiting, _from, state) do
    # The sender died with these totals, and Redis may have them.
    if state.taken != [], do: Report.report(@failed)
    state = settle_taken(state, nil)
    {:reply, waiting_series(state), %{state | round: state.round + 1}}
  end

  def handle_call({:take, group, deadline}, _from, state) do
    if System.monotonic_time(:millisecond) < deadline do
      {totals, state} = Enum.map_reduce(group, state, &take_total/2)
      {:reply, {:ok, totals}, %{state | taken: group}}
    else
      {:reply, {:error, Connection.late()}, state}
    end
  end

  def handle_call({:settle, {:unsent, totals}}, _from, state),
    do: {:reply, :ok, %{Enum.reduce(totals, state, &put_back/2) | taken: []}}

  def handle_call({:settle, outcomes}, _from, state),
    do: {:reply, :ok, settle_taken(state, outcomes)}

  def handle_call(_message, _from, state), do: {:stop, @unexpected, state}

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    {:message_queue_len, unread} = Process.info(self(), :message_queue_len)

    waiting =
      for {_, metric} <- state.metrics, {_, series} <- metric.series, reduce: 0 do
        total -> total + series.count
      end

    lost =
      Enum.reduce(state.taken, waiting, fn {name, member}, total ->
        total + state.metrics[name].series[member].taken
      end)

    if lost > 0, do: Diagnostics.drop(state.instance, "redis_unavailable", lost)

    if unread > 0 or lost > 0,
      do: Report.report(if stop?(reason) and reason != @unexpected, do: @stopped, else: @failed)

    # A crash report shows the unread messages, which contain label values.
    Logger.put_process_level(self(), :none)
  end

  @impl true
  def format_status(status),
    do: Map.new(status, fn {key, _} -> {key, :hidden} end)

  defp not_running(config) do
    Diagnostics.drop(config, "redis_unavailable")
    Report.report("dropped shared metrics: the buffer was not running")
  end

  defp add(%{id: id} = state, {:add, id, name, member, value, bucket}) do
    metric = state.metrics[name]
    series = metric.series[member]

    if series == nil and metric.limit > 0 and
         map_size(metric.series) - metric.accepted >= metric.limit do
      Diagnostics.drop(state.instance, "series_limit")
      Report.report(full(metric.full_name, metric.limit))
      state
    else
      series = series || %{waiting: nil, round: 0, count: 0, taken: 0}
      {sum, buckets} = series.waiting || {0.0, %{}}

      case sum(sum, value) do
        :infinite ->
          Diagnostics.drop(state.instance, "invalid")
          too_large(name)
          state

        sum ->
          buckets = if bucket, do: Map.update(buckets, bucket, 1, &(&1 + 1)), else: buckets

          put_series(state, name, member, %{
            series
            | waiting: {sum, buckets},
              count: series.count + 1
          })
      end
    end
  end

  # The caller read the settings of a start that has ended since.
  defp add(state, {:add, _id, name, _member, _value, _bucket}) do
    Diagnostics.drop(state.instance, "redis_unavailable")
    problem = "the library started again while they were recorded"
    Report.report("dropped values of metric [#{name}]: #{problem}")
    state
  end

  defp put_back({name, member, sum, buckets}, state) do
    series = state.metrics[name].series[member]
    {newer, newer_buckets} = series.waiting || {0.0, %{}}

    case sum(newer, sum) do
      :infinite ->
        Diagnostics.drop(state.instance, "invalid", series.taken)
        too_large(name)
        state

      sum ->
        buckets = Map.merge(buckets, newer_buckets, fn _, one, other -> one + other end)

        put_series(state, name, member, %{
          series
          | waiting: {sum, buckets},
            count: series.count + series.taken
        })
    end
  end

  defp too_large(name), do: Report.report("metric [#{name}] cannot add a value this large")

  defp sum(sum, value) do
    sum + value
  rescue
    ArithmeticError -> :infinite
  end

  defp put_series(state, name, member, series),
    do: put_in(state.metrics[name].series[member], series)

  defp waiting_series(state) do
    for {name, metric} <- state.metrics,
        {member, %{waiting: {_, _}}} <- metric.series,
        do: {name, member}
  end

  defp take_total({name, member}, state) do
    %{waiting: {sum, buckets}} = series = state.metrics[name].series[member]

    {{name, member, sum, buckets},
     put_series(state, name, member, %{series | waiting: nil, taken: series.count, count: 0})}
  end

  defp settle_taken(state, outcomes) do
    outcomes = outcomes || Enum.map(state.taken, fn _ -> :unknown end)

    metrics =
      state.taken
      |> Enum.zip(outcomes)
      |> Enum.reduce(state.metrics, fn {{name, member}, outcome}, metrics ->
        Map.update!(metrics, name, fn metric ->
          if reason = dropped(outcome),
            do: Diagnostics.drop(state.instance, reason, metric.series[member].taken)

          accept(metric, member, accepted_in(outcome, metric, member, state.round))
        end)
      end)

    names = state.taken |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    metrics = Enum.reduce(names, metrics, &Map.update!(&2, &1, fn m -> forget_oldest(m) end))
    %{state | metrics: metrics, taken: []}
  end

  defp dropped(:stored), do: nil
  defp dropped(:limit), do: "series_limit"
  defp dropped(:differs), do: "schema_conflict"
  defp dropped({:layout, _}), do: "schema_conflict"
  defp dropped(_), do: "redis_unavailable"

  # The round that last stored a series, or 0 if the store has not accepted it.
  defp accepted_in(:unknown, metric, member, _round), do: metric.series[member].round
  defp accepted_in(:stored, %{limit: limit}, _member, round) when limit > 0, do: round
  defp accepted_in(_outcome, _metric, _member, _round), do: 0

  defp accept(metric, member, round) do
    series = metric.series[member]
    accepted = metric.accepted - min(series.round, 1) + min(round, 1)

    all =
      if round == 0 and series.waiting == nil,
        do: Map.delete(metric.series, member),
        else: Map.put(metric.series, member, %{series | round: round})

    %{metric | series: all, accepted: accepted}
  end

  defp forget_oldest(%{accepted: accepted, limit: limit} = metric) when accepted > limit do
    metric.series
    |> Enum.filter(fn {_, series} -> series.round > 0 end)
    |> Enum.sort_by(fn {_, series} -> series.round end)
    |> Enum.take(accepted - limit)
    |> Enum.reduce(metric, fn {member, _}, metric -> accept(metric, member, 0) end)
  end

  defp forget_oldest(metric), do: metric
end
