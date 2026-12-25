defmodule VennacorMetrics.Settings do
  @moduledoc false

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Metric
  alias VennacorMetrics.Text

  @settings [
    :namespace,
    :default_labels,
    :metrics,
    :default_buckets,
    :mistakes,
    :vm_metrics,
    :registry
  ]
  @buckets [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10]
  @ascending "buckets must be finite and ascending, and at least one"

  @spec check(term(), atom()) :: {:ok, map()} | {:error, String.t()}
  def check(options, instance) do
    {:ok, config(options, instance)}
  catch
    {:invalid, message} -> {:error, message}
  end

  defp config(options, instance) do
    ensure(Keyword.keyword?(options), "the settings must be a keyword list")
    check_known(options, @settings, "unknown setting")

    registry = Keyword.get(options, :registry, instance)
    ensure(is_atom(registry) and registry != nil, "registry must be the name of a registry")

    mistakes = Keyword.get_lazy(options, :mistakes, &default_mistakes/0)
    ensure(mistakes in [:raise, :report], "mistakes must be :raise or :report")

    vm_metrics = Keyword.get(options, :vm_metrics, false)
    ensure(is_boolean(vm_metrics), "vm_metrics must be true or false")

    %{
      instance: instance,
      registry: registry,
      mistakes: mistakes,
      vm_metrics: vm_metrics,
      metrics: metrics(options)
    }
  end

  defp metrics(options) do
    namespace = Keyword.get(options, :namespace, "")

    ensure(
      namespace == "" or (is_binary(namespace) and metric_name?(namespace)),
      "invalid namespace [#{show(namespace)}]"
    )

    defaults = %{
      namespace: namespace,
      labels: default_labels(Keyword.get(options, :default_labels, [])),
      buckets: buckets(Keyword.get(options, :default_buckets, @buckets), "the default")
    }

    definitions = Keyword.get(options, :metrics, [])
    ensure(proper_list?(definitions), "metrics must be a list of definitions")

    Enum.reduce(definitions, %{}, fn definition, metrics ->
      metric = metric(definition, defaults)
      first = Map.get(metrics, metric.name, metric)

      ensure(
        %{first | help: metric.help} == metric,
        "metric [#{metric.name}] is already defined differently"
      )

      Map.put(metrics, metric.name, first)
    end)
    |> check_series()
    |> check_shared()
  end

  defp check_series(metrics) do
    for {name, %{kind: :histogram}} <- metrics,
        series <- ["#{name}_bucket", "#{name}_count", "#{name}_sum"],
        is_map_key(metrics, series),
        do: invalid("metric [#{series}] has the name of a series of histogram [#{name}]")

    metrics
  end

  defp check_shared(metrics) do
    for {name, %{shared: true}} <- metrics,
        do: invalid("metric [#{name}] is shared, but there are no shared settings")

    metrics
  end

  defp metric(%Definition{kind: kind, options: options} = definition, defaults) do
    ensure(name?(definition.name), "invalid metric name [#{show(definition.name)}]")
    name = to_string(definition.name)
    ensure(metric_name?(name), "invalid metric name [#{show(name)}]")

    ensure(Keyword.keyword?(options), "metric [#{name}]: options must be a keyword list")
    check_known(options, [:labels, :buckets, :shared], "metric [#{name}]: unknown option")

    shared = Keyword.get(options, :shared, false)
    ensure(is_boolean(shared), "metric [#{name}]: shared must be true or false")
    ensure(not (shared and kind == :gauge), "gauge [#{name}] cannot be shared")

    full_name =
      if defaults.namespace == "", do: name, else: "#{defaults.namespace}_#{name}"

    %Metric{
      kind: kind,
      name: name,
      full_name: full_name,
      help: help(definition.help, name, full_name),
      labels: labels(Keyword.get(options, :labels, []), kind, name, defaults.labels),
      default_labels: defaults.labels,
      buckets: metric_buckets(kind, name, options, defaults.buckets),
      shared: shared
    }
  end

  defp metric(_other, _defaults), do: invalid("metrics can only hold definitions")

  defp help("", _name, full_name), do: full_name

  defp help(help, name, _full_name) do
    ensure(is_binary(help) and String.valid?(help), "metric [#{name}]: help must be text")

    # `prometheus` checks the bytes of a help text as if each were a character.
    ensure(
      help |> :binary.bin_to_list() |> :io_lib.printable_unicode_list(),
      "metric [#{name}]: help has a character that prometheus cannot export"
    )

    help
  end

  defp labels(labels, kind, name, default_labels) do
    ensure(proper_list?(labels), "metric [#{name}]: labels must be a list")

    labels =
      for label <- labels do
        ensure(
          name?(label) and label_name?(to_string(label)),
          "metric [#{name}]: invalid label name [#{show(label)}]"
        )

        to_string(label)
      end

    defaults = Enum.map(default_labels, &elem(&1, 0))

    ensure(
      kind != :histogram or "le" not in (labels ++ defaults),
      "histogram [#{name}] cannot use the label [le]"
    )

    for label <- labels -- Enum.uniq(labels),
        do: invalid("metric [#{name}]: label [#{label}] is listed twice")

    for label <- labels,
        label in defaults,
        do: invalid("metric [#{name}]: label [#{label}] is also a default label")

    labels
  end

  defp default_labels(labels) do
    ensure(Keyword.keyword?(labels), "default labels must be a keyword list")
    names = Keyword.keys(labels)

    for name <- names -- Enum.uniq(names), do: invalid("default label [#{name}] is set twice")

    for {name, value} <- labels do
      name = to_string(name)
      ensure(label_name?(name), "invalid default label name [#{show(name)}]")

      case Text.from(value) do
        {:ok, text} -> {name, text}
        :error -> invalid("default label [#{name}] cannot be turned into text")
      end
    end
  end

  defp metric_buckets(:histogram, name, options, default) do
    case Keyword.fetch(options, :buckets) do
      {:ok, buckets} -> buckets(buckets, "histogram [#{name}]:")
      :error -> default
    end
  end

  defp metric_buckets(kind, name, options, _default) do
    ensure(not Keyword.has_key?(options, :buckets), "#{kind} [#{name}] cannot have buckets")
    nil
  end

  defp buckets(buckets, whose) do
    ensure(
      proper_list?(buckets) and buckets != [] and Enum.all?(buckets, &is_number/1) and
        ascending?(buckets),
      "#{whose} #{@ascending}"
    )

    Enum.map(buckets, fn bucket ->
      if is_float(bucket) and trunc(bucket) == bucket, do: trunc(bucket), else: bucket
    end)
  end

  defp ascending?([first, second | rest]), do: first < second and ascending?([second | rest])
  defp ascending?(_), do: true

  defp default_mistakes do
    # A release has no Mix, so the compiler must not see the call.
    if apply(Mix, :env, []) in [:dev, :test], do: :raise, else: :report
  catch
    _, _ -> :report
  end

  defp proper_list?(value), do: is_list(value) and not List.improper?(value)
  defp name?(value), do: is_atom(value) or is_binary(value)
  defp metric_name?(name), do: name =~ ~r/\A[a-zA-Z_:][a-zA-Z0-9_:]*\z/
  defp label_name?(name), do: name =~ ~r/\A(?!__)[a-zA-Z_][a-zA-Z0-9_]*\z/

  defp show(value) when is_binary(value), do: Text.clean(value)
  defp show(value) when is_atom(value), do: Atom.to_string(value)
  defp show(_value), do: "not text"

  defp check_known(options, known, message) do
    for {option, _} <- options, option not in known, do: invalid("#{message} [#{option}]")
  end

  defp ensure(true, _message), do: :ok
  defp ensure(false, message), do: invalid(message)

  @spec invalid(String.t()) :: no_return()
  defp invalid(message), do: throw({:invalid, message})
end
