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

  @doc "Finds a name that would be in the registry twice, also as a series of a histogram."
  @spec taken_name(atom(), [module()], [VennacorMetrics.Metric.t()]) :: String.t() | nil
  def taken_name(registry, collectors, metrics) do
    own = Enum.flat_map(metrics, &names(&1.full_name, &1.kind))
    new = Enum.flat_map(collectors, &collected_names(registry, &1))

    existing =
      registry
      |> :prometheus_registry.collectors()
      |> Enum.flat_map(&collected_names(registry, &1))

    Enum.find(new, &(&1 in own)) || Enum.find(existing, &(&1 in own or &1 in new))
  end

  defp collected_names(registry, collector) do
    :prometheus_collector.collect_mf(registry, collector, fn family ->
      names = names(to_string(elem(family, 1)), elem(family, 3))
      Process.put(__MODULE__, Process.get(__MODULE__, []) ++ names)
    end)

    Process.delete(__MODULE__) || []
  catch
    _, _ -> Process.delete(__MODULE__) || []
  end

  defp names(name, kind) when kind in [:histogram, :HISTOGRAM],
    do: [name, name <> "_bucket", name <> "_count", name <> "_sum"]

  defp names(name, :SUMMARY), do: [name, name <> "_count", name <> "_sum"]
  defp names(name, _kind), do: [name]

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
      labels: metric.labels ++ Enum.map(metric.default_labels, &elem(&1, 0)),
      # Otherwise `prometheus` takes a unit from names like `wait_seconds` and divides the values.
      duration_unit: false
    ]

    if metric.kind == :histogram, do: spec ++ [buckets: metric.buckets], else: spec
  end
end
