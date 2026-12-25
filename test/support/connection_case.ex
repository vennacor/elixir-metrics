defmodule VennacorMetrics.ConnectionCase do
  use ExUnit.CaseTemplate

  import ExUnit.Assertions
  import VennacorMetrics.Definition

  alias VennacorMetrics.Settings
  alias VennacorMetrics.Shared
  alias VennacorMetrics.Shared.Connection
  alias VennacorMetrics.Stub
  alias VennacorMetrics.TestRedis
  alias VennacorMetrics.Text

  @timeout 5000
  @late "Redis did not answer in time"

  using do
    quote do
      import VennacorMetrics.ConnectionCase
      import VennacorMetrics.Definition

      alias VennacorMetrics.Shared.Connection
      alias VennacorMetrics.Stub
      alias VennacorMetrics.TestRedis
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  def settings(url), do: url |> settings([], []) |> elem(0)

  def settings(url, options, metrics) do
    shared = Keyword.merge([url: url, namespace: "app"], options)
    instance = :"connection_#{System.unique_integer([:positive])}"
    assert {:ok, config} = Settings.check([shared: shared, metrics: metrics], instance)

    definitions =
      for {_, metric} <- config.metrics, do: Shared.definition(metric, config.shared)

    {config.shared, definitions}
  end

  def metric(%TestRedis{} = redis, metric, options \\ []) do
    metric = %{metric | options: [shared: true] ++ metric.options}
    {_, [definition]} = settings(redis.url, [prefix: redis.prefix] ++ options, [metric])
    definition
  end

  def counted(definition, sum, labels \\ []),
    do: %{metric: definition, member: Text.json(labels), sum: sum, buckets: nil}

  def observed(definition, sum, buckets, labels \\ []),
    do: %{metric: definition, member: Text.json(labels), sum: sum, buckets: buckets}

  def some_entries(count) do
    {_, [definition]} = settings("redis://localhost", [], [counter(:a, "", shared: true)])
    List.duplicate(counted(definition, 1.0), count)
  end

  def deadline(timeout \\ @timeout), do: System.monotonic_time(:millisecond) + timeout

  @doc "Runs one group, and checks that nothing of a failed one is left in this process."
  def write(connection, settings, entries, timeout \\ @timeout) do
    deadline = deadline(timeout)

    with {:ok, connection} <- Connection.ready(connection, settings, deadline),
         {:ok, outcomes} <- Connection.write(connection, entries, 1_700_000_000, deadline) do
      {connection, outcomes}
    else
      {:error, message} ->
        assert Process.whereis(settings.name) == nil
        refute_received {:EXIT, _, _}
        {:error, message}
    end
  end

  def write!(settings, entries) do
    assert {connection, outcomes} = write(nil, settings, entries)
    assert Connection.close(connection) == :ok
    outcomes
  end

  def late, do: @late

  def accept(_connection, 0, _command), do: "+OK\r\n"
  def accept(_connection, 1, _command), do: "$1\r\na\r\n"
  def accept(_connection, _index, _command), do: ":1\r\n"

  @doc "Answers with `reply` to the command at `index`, and well to every other."
  def answering(index, reply) do
    Stub.start(fn
      _connection, ^index, _command -> reply
      connection, other, command -> accept(connection, other, command)
    end)
  end
end
