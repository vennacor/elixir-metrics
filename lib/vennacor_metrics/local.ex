defmodule VennacorMetrics.Local do
  @moduledoc false

  @modules %{
    counter: :prometheus_counter,
    gauge: :prometheus_gauge,
    histogram: :prometheus_histogram
  }
  @vm_collectors [
    prometheus_vm_memory_collector: :prometheus_vm_memory_collector,
    prometheus_vm_statistics_collector: :prometheus_vm_statistics_collector,
    prometheus_vm_system_info_collector: VennacorMetrics.SystemInfo
  ]

  @spec record(atom(), VennacorMetrics.Metric.t(), atom(), number(), [String.t()]) :: :ok | :error
  def record(registry, metric, operation, value, label_values) do
    apply(@modules[metric.kind], operation, [registry, metric.full_name, label_values, value])
    :ok
  catch
    _, _ -> :error
  end

  @spec render(atom()) :: String.t()
  def render(registry), do: :prometheus_text_format.format(registry)

  @spec missing_vm_collectors(atom()) :: [module()]
  def missing_vm_collectors(registry) do
    registered = :prometheus_registry.collectors(registry)
    for {original, collector} <- @vm_collectors, original not in registered, do: collector
  end

  @doc "Finds a name that a collector of the registry already gives, whatever its kind."
  @spec taken_name(atom(), [module()], [String.t()]) :: String.t() | nil
  def taken_name(registry, collectors, names) do
    Enum.find_value(collectors ++ :prometheus_registry.collectors(registry), fn collector ->
      try do
        :prometheus_collector.collect_mf(registry, collector, fn family ->
          name = to_string(elem(family, 1))
          if name in names, do: throw({:taken, name})
        end)

        nil
      catch
        :throw, {:taken, name} -> name
        _, _ -> nil
      end
    end)
  end

  @spec register(atom(), [VennacorMetrics.Metric.t()], [module()]) :: :ok
  def register(registry, metrics, collectors) do
    Enum.each(metrics, &@modules[&1.kind].declare(spec(registry, &1)))
    Enum.each(collectors, &:prometheus_registry.register_collector(registry, &1))
  end

  @spec deregister(atom(), [VennacorMetrics.Metric.t()], [module()]) :: :ok
  def deregister(registry, metrics, collectors) do
    Enum.each(metrics, &@modules[&1.kind].deregister(registry, &1.full_name))
    Enum.each(collectors, &:prometheus_registry.deregister_collector(registry, &1))
  end

  defp spec(registry, metric) do
    spec = [
      registry: registry,
      name: metric.full_name,
      help: metric.help,
      labels: metric.labels ++ Enum.map(metric.default_labels, &elem(&1, 0))
    ]

    # Otherwise `prometheus` takes a unit from names like `wait_seconds` and divides the values.
    if metric.kind == :histogram,
      do: spec ++ [buckets: metric.buckets, duration_unit: false],
      else: spec
  end
end
