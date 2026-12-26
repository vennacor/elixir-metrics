defmodule VennacorMetrics.Shared.Sender do
  @moduledoc false
  use GenServer, shutdown: 1000

  alias VennacorMetrics.Report
  alias VennacorMetrics.Shared
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Shared.Connection

  @interval 1000
  @timeout 1000
  @group 200

  @spec name(atom()) :: atom()
  def name(instance), do: Module.concat(instance, __MODULE__)

  @spec start_link((-> map())) :: GenServer.on_start()
  def start_link(config),
    do: GenServer.start_link(__MODULE__, config, name: name(config.().instance))

  @spec flush(atom()) :: :ok
  def flush(instance) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    GenServer.call(name(instance), {:flush, deadline}, @timeout)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(config) do
    %{instance: instance, metrics: metrics, shared: settings} = config.()
    Process.flag(:trap_exit, true)

    metrics =
      for {name, %{shared: true} = metric} <- metrics,
          into: %{},
          do: {name, {metric.full_name, Shared.definition(metric, settings)}}

    state = %{
      instance: instance,
      settings: settings,
      metrics: metrics,
      connection: nil,
      problem: nil,
      last: false
    }

    {:ok, state, @interval}
  end

  @impl true
  def handle_call({:flush, deadline}, _from, state) do
    # A caller that gave up must not cost a round.
    late = System.monotonic_time(:millisecond) >= deadline
    {:reply, :ok, if(late, do: state, else: send_round(state)), @interval}
  end

  @impl true
  def handle_info(:timeout, state), do: {:noreply, send_round(state), @interval}
  def handle_info(_message, state), do: {:noreply, state, @interval}

  @impl true
  def terminate(reason, state) do
    send_round(%{state | last: Buffer.stop?(reason)})
    close(state.settings)
  end

  @impl true
  def format_status(status),
    do: Map.new(status, fn {key, _} -> {key, :hidden} end)

  defp send_round(state) do
    {state, messages} =
      try do
        state.instance |> Buffer.waiting() |> Enum.chunk_every(@group) |> send_groups(state, [])
      catch
        :exit, _ ->
          close(state.settings)
          {%{state | connection: nil}, ["dropped shared metrics: the buffer was not running"]}
      end

    messages |> Enum.reverse() |> Enum.uniq() |> Enum.each(&Report.report/1)
    state
  end

  defp send_groups([], state, messages), do: {state, messages}

  defp send_groups([group | rest], %{settings: settings} = state, messages) do
    deadline = System.monotonic_time(:millisecond) + @timeout

    with {:ok, connection} <-
           safely(fn -> Connection.ready(state.connection, settings, deadline) end),
         {:ok, totals} <- Buffer.take(state.instance, group, deadline) do
      entries = Enum.map(totals, &entry(&1, state.metrics))

      result =
        safely(fn -> Connection.write(connection, entries, settings.now.(), deadline) end)

      case result do
        {:ok, outcomes} ->
          Buffer.settle(state.instance, outcomes)
          refused = group |> Enum.zip(outcomes) |> Enum.flat_map(&refused(&1, state.metrics))
          state = %{state | connection: connection, problem: nil}
          send_groups(rest, state, Enum.reverse(refused, messages))

        {:unsent, problem} ->
          Buffer.settle(state.instance, {:unsent, totals})
          stop(state, problem, unsent(state, problem) ++ messages)

        {:error, problem} ->
          Buffer.settle(state.instance, nil)
          kept = if rest == [] or state.last, do: [], else: [not_yet(problem)]
          stop(state, problem, kept ++ ["dropped shared metrics: #{problem}" | messages])
      end
    else
      {:error, problem} -> stop(state, problem, unsent(state, problem) ++ messages)
    end
  end

  # The text of an exception can contain the address.
  defp safely(run) do
    run.()
  catch
    _, _ -> {:error, "sending them failed unexpectedly"}
  end

  defp stop(state, problem, messages) do
    close(state.settings)
    {%{state | connection: nil, problem: problem}, messages}
  end

  # The buffer reports that the values of the last round are lost, so only a new cause is named.
  defp unsent(%{last: true, problem: problem}, problem), do: []

  defp unsent(%{last: true}, problem),
    do: ["could not store shared metrics before the stop: #{problem}"]

  defp unsent(_state, problem), do: [not_yet(problem)]

  defp close(settings), do: Connection.close(Process.whereis(settings.name))
  defp not_yet(problem), do: "could not store shared metrics yet: #{problem}"

  defp entry({name, member, sum, buckets}, metrics) do
    {_, definition} = metrics[name]
    last = length(definition.buckets || []) - 1

    %{
      metric: definition,
      member: member,
      sum: sum,
      buckets: definition.buckets && for(i <- 0..last, do: Map.get(buckets, i, 0))
    }
  end

  defp refused({{name, _member}, outcome}, metrics) do
    {name, %{limit: limit}} = metrics[name]

    case outcome do
      :stored -> []
      :limit -> [Buffer.full(name, limit)]
      :differs -> ["dropped values of metric [#{name}]: it differs from the stored definition"]
      {:failed, reason} -> ["dropped values of metric [#{name}]: #{reason}"]
      {:layout, reason} -> ["dropped shared metrics: #{reason}"]
    end
  end
end
