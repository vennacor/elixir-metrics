defmodule VennacorMetrics.Shared.Buffer do
  @moduledoc false
  use GenServer

  alias VennacorMetrics.Metric
  alias VennacorMetrics.Report
  alias VennacorMetrics.Shared
  alias VennacorMetrics.Shared.Connection
  alias VennacorMetrics.Text

  @longest_queue 10_000
  @failed "dropped shared metrics: sending them failed unexpectedly"
  @stopped "dropped shared metrics: they could not be sent before the stop"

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
  @spec add(atom(), Metric.t(), number(), [String.t()]) :: :ok
  def add(instance, metric, value, label_values) do
    buckets = metric.buckets || []
    bucket = Enum.find_index(buckets, &(value <= &1)) || length(buckets)
    message = {:add, metric, Text.json(label_values), value / 1, metric.buckets && bucket}

    with buffer when is_pid(buffer) <- Process.whereis(name(instance)),
         {:message_queue_len, waiting} <- Process.info(buffer, :message_queue_len) do
      if waiting > @longest_queue,
        do: GenServer.call(buffer, message, :infinity),
        else: GenServer.cast(buffer, message)
    else
      nil -> not_running()
    end
  catch
    :exit, _ -> not_running()
  end

  @doc "Starts a round, and returns the series that have a total to send."
  @spec waiting(atom()) :: [series()]
  def waiting(instance), do: GenServer.call(name(instance), :waiting, :infinity)

  @doc "Moves totals out of the buffer, unless the time is over."
  @spec take(atom(), [series()], integer()) :: {:ok, [total()]} | {:error, String.t()}
  def take(instance, group, deadline),
    do: GenServer.call(name(instance), {:take, group, deadline}, :infinity)

  @doc "Ends the group that was taken. `nil` means that nobody knows what was stored."
  @spec settle(atom(), [Connection.outcome()] | nil) :: :ok
  def settle(instance, outcomes),
    do: GenServer.call(name(instance), {:settle, outcomes}, :infinity)

  @spec stop?(term()) :: boolean()
  def stop?(reason), do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)

  @spec full(String.t(), pos_integer()) :: String.t()
  def full(name, limit),
    do: "dropped a new series of metric [#{name}]: it has reached its limit of #{limit} series"

  @impl true
  def init(config) do
    %{metrics: metrics, shared: settings} = config.()
    Process.flag(:trap_exit, true)

    metrics =
      for {name, %{shared: true} = metric} <- metrics, into: %{} do
        %{limit: limit} = Shared.definition(metric, settings)
        {name, %{definition: metric, limit: limit, series: %{}, accepted: 0}}
      end

    {:ok, %{metrics: metrics, taken: [], round: 0}}
  end

  @impl true
  def handle_cast({:add, _, _, _, _} = message, state), do: {:noreply, add(state, message)}

  @impl true
  def handle_call({:add, _, _, _, _} = message, _from, state),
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

  def handle_call({:settle, outcomes}, _from, state),
    do: {:reply, :ok, settle_taken(state, outcomes)}

  @impl true
  def terminate(reason, state) do
    {:message_queue_len, unread} = Process.info(self(), :message_queue_len)

    if unread > 0 or state.taken != [] or waiting_series(state) != [],
      do: Report.report(if stop?(reason), do: @stopped, else: @failed)
  end

  @impl true
  def format_status(status),
    do: Map.new(status, fn {key, _} -> {key, :hidden} end)

  defp not_running, do: Report.report("dropped shared metrics: the buffer was not running")

  defp add(state, {:add, %{name: name} = definition, member, value, bucket}) do
    case state.metrics[name] do
      %{definition: ^definition} = metric ->
        add(state, metric, member, value, bucket)

      # The caller read the definitions of an instance that has ended since.
      _ ->
        problem = "the library started again with other metrics"
        Report.report("dropped values of metric [#{name}]: #{problem}")
        state
    end
  end

  defp add(state, %{definition: %{name: name}} = metric, member, value, bucket) do
    series = metric.series[member]

    if series == nil and metric.limit > 0 and
         map_size(metric.series) - metric.accepted >= metric.limit do
      Report.report(full(metric.definition.full_name, metric.limit))
      state
    else
      series = series || %{waiting: nil, round: 0}
      {sum, buckets} = series.waiting || {0.0, %{}}

      case sum(sum, value) do
        :infinite ->
          Report.report("metric [#{name}] cannot add a value this large")
          state

        sum ->
          buckets = if bucket, do: Map.update(buckets, bucket, 1, &(&1 + 1)), else: buckets
          put_series(state, name, member, %{series | waiting: {sum, buckets}})
      end
    end
  end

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
    {{name, member, sum, buckets}, put_series(state, name, member, %{series | waiting: nil})}
  end

  defp settle_taken(state, outcomes) do
    outcomes = outcomes || Enum.map(state.taken, fn _ -> :unknown end)

    metrics =
      state.taken
      |> Enum.zip(outcomes)
      |> Enum.reduce(state.metrics, fn {{name, member}, outcome}, metrics ->
        Map.update!(metrics, name, fn metric ->
          accept(metric, member, accepted_in(outcome, metric, member, state.round))
        end)
      end)

    names = state.taken |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    metrics = Enum.reduce(names, metrics, &Map.update!(&2, &1, fn m -> forget_oldest(m) end))
    %{state | metrics: metrics, taken: []}
  end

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
