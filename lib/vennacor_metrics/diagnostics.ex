defmodule VennacorMetrics.Diagnostics do
  @moduledoc false

  alias VennacorMetrics.{Definition, Fake, Instance, Metric}

  @last "metrics_collect_last_success_timestamp_seconds"
  @failures "metrics_collect_failures_total"
  @drops "metrics_dropped_writes_total"
  @up "queue_backlog_sample_up"
  @reasons ~w(invalid callback partial_write series_limit schema_conflict redis_unavailable)

  def definitions(queues) do
    [
      Definition.gauge(@last, "Unix time of the last complete sample", labels: [:gauge]),
      Definition.counter(@failures, "Failed collections", labels: [:gauge]),
      Definition.counter(@drops, "Discarded observations", labels: [:reason])
    ] ++
      if(queues,
        do: [Definition.gauge(@up, "Last queue sample succeeded", labels: [:connection, :queue])],
        else: []
      )
  end

  def register(%{diagnostics: false}), do: nil

  def register(config) do
    key = {__MODULE__, config.registry}

    :global.trans(
      {key, self()},
      fn ->
        if :persistent_term.get(key, nil), do: :taken, else: create(config)
      end,
      [node()]
    )
  end

  defp create(config) do
    table = :ets.new(__MODULE__, [:public])
    for reason <- @reasons, do: :ets.insert(table, {reason, 0})
    for {name, _} <- config.samplers, do: :ets.insert(table, {name, 0, -1, nil, [], []})

    for setting <- config.queue_sizes || [] do
      queues = for queue <- setting.queues, do: [setting.connection, queue]
      :ets.insert(table, {"queue_sizes:" <> setting.connection, 0, -1, nil, [], queues})
    end

    :persistent_term.put({__MODULE__, config.registry}, {table, config.collected})
    table
  end

  def deregister_cleanup(registry) do
    :persistent_term.erase({__MODULE__, registry})
    :ok
  end

  def drop(target, reason, count \\ 1)

  def drop(instance, reason, count) when is_atom(instance) and not is_nil(instance),
    do: drop(Instance.config(instance), reason, count)

  def drop(%{diagnostics: true, table: table, instance: instance}, reason, count)
      when reason in @reasons do
    unless Fake.find(instance), do: :ets.update_counter(table, reason, count)
    :ok
  rescue
    ArgumentError -> :ok
  end

  def drop(_, _, _), do: :ok

  def sample(instance, name, read, clock \\ &now/0) do
    with %{samplers: samplers} = config <- Instance.config(instance),
         %{^name => gauges} <- samplers do
      collect(
        config,
        name,
        fn ->
          case read.() do
            values when is_map(values) ->
              for {key, value} <- values do
                {Map.get(gauges, key), value, []}
              end

            _ ->
              :error
          end
        end,
        clock,
        map_size(gauges)
      )
    else
      _ -> :error
    end
  end

  def now, do: System.system_time(:microsecond) / 1_000_000

  def collect(config, name, read, clock, expected) do
    fake = Fake.find(config.instance)
    time = clock.()

    values =
      try do
        read.()
      catch
        _, _ -> :error
      end

    case is_list(values) && validate(config, values) do
      {valid, 0} when length(valid) == expected ->
        if fake do
          for {metric, labels, value} <- valid do
            Fake.record(fake, :set, config.collected[metric], value, labels)
          end

          :ok
        else
          if :ets.update_element(config.table, name, [{3, 1}, {4, time}, {5, valid}]),
            do: :ok,
            else: :error
        end

      _ when fake != nil ->
        :error

      {valid, invalid} ->
        drop(config, "invalid", invalid)
        drop(config, "partial_write", length(valid))
        failed(config.table, name)

      false ->
        failed(config.table, name)
    end
  rescue
    ArgumentError -> :error
  end

  defp validate(config, values) do
    Enum.reduce(values, {[], 0}, fn {name, value, labels}, {valid, invalid} ->
      with %Metric{} = metric <- config.collected[name],
           {:ok, texts} <- Metric.check(metric, :set, value, labels) do
        {[{name, Enum.take(texts, length(metric.labels)), value} | valid], invalid}
      else
        _ -> {valid, invalid + 1}
      end
    end)
  end

  defp failed(table, name) do
    # Clamp both unattempted (-1) and successful (1) to down in the same operation.
    :ets.update_counter(table, name, [{2, 1}, {3, -2, 0, 0}])
    :error
  end

  def collect_mf(registry, callback) do
    {table, metrics} = :persistent_term.get({__MODULE__, registry}, {nil, %{}})
    rows = snapshot(table) |> Enum.flat_map(&samples/1) |> Enum.group_by(&elem(&1, 0))

    for {name, metric} <- metrics do
      labels = metric.labels ++ Enum.map(metric.default_labels, &elem(&1, 0))

      values =
        for {_, texts, value} <- Map.get(rows, name, []) do
          {Enum.zip(labels, texts ++ Enum.map(metric.default_labels, &elem(&1, 1))), value}
        end

      callback.(
        :prometheus_model_helpers.create_mf(metric.full_name, metric.help, metric.kind, values)
      )
    end

    :ok
  end

  defp snapshot(nil), do: []

  defp snapshot(table) do
    :ets.tab2list(table)
  rescue
    ArgumentError -> []
  end

  defp samples({reason, count}), do: [{@drops, [reason], count}]

  defp samples({name, failures, up, time, values, queues}) do
    [{@failures, [to_string(name)], failures}] ++
      if(time, do: [{@last, [to_string(name)], time}], else: []) ++
      for(labels <- queues, up >= 0, do: {@up, labels, up}) ++ values
  end
end
