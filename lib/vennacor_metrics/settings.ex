defmodule VennacorMetrics.Settings do
  @moduledoc false

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Diagnostics
  alias VennacorMetrics.Ecto
  alias VennacorMetrics.Http
  alias VennacorMetrics.Jobs
  alias VennacorMetrics.LiveView
  alias VennacorMetrics.Metric
  alias VennacorMetrics.QueueSizes
  alias VennacorMetrics.Shared
  alias VennacorMetrics.Telemetry.Definitions
  alias VennacorMetrics.Text

  @settings [
    :namespace,
    :default_labels,
    :metrics,
    :local_limits,
    :default_buckets,
    :mistakes,
    :vm_metrics,
    :registry,
    :shared,
    :telemetry,
    :endpoint,
    :http_requests,
    :browser,
    :jobs,
    :ecto,
    :live_view,
    :diagnostics,
    :samplers,
    :queue_sizes,
    :listener
  ]
  @buckets [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10]
  @largest 1.7976931348623157e308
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
    ensure(registry?(registry), "registry must be the name of a registry")

    mistakes = Keyword.get_lazy(options, :mistakes, &default_mistakes/0)
    ensure(mistakes in [:raise, :report], "mistakes must be :raise or :report")

    vm_metrics = Keyword.get(options, :vm_metrics, false)
    ensure(is_boolean(vm_metrics), "vm_metrics must be true or false")

    shared = shared(Keyword.get(options, :shared), instance)

    telemetry = Keyword.get(options, :telemetry, [])
    ensure(proper_list?(telemetry), "telemetry must be a list of definitions")

    endpoint = options[:endpoint]

    if Keyword.has_key?(options, :endpoint) do
      ensure(
        is_atom(endpoint) and Code.ensure_loaded?(endpoint) and
          function_exported?(endpoint, :server_info, 1),
        "endpoint must be a Phoenix endpoint module"
      )
    end

    http_requests = http_requests(Keyword.get(options, :http_requests, false))
    http_definitions = if http_requests, do: Http.definitions(http_requests), else: []

    browser = Keyword.get(options, :browser, [])

    ensure(
      proper_list?(browser) and
        Enum.all?(browser, &(is_binary(&1) and &1 =~ ~r/\A[a-zA-Z0-9_-]{1,64}\z/)),
      "browser must be a list of page names"
    )

    jobs = Keyword.get(options, :jobs, false)
    ensure(is_boolean(jobs), "jobs must be true or false")

    live_view = live_view(Keyword.get(options, :live_view, false))

    subscriptions =
      Http.subscriptions(http_definitions) ++
        if(jobs, do: Jobs.subscriptions(), else: [])

    telemetry =
      Definitions.select(
        telemetry,
        subscriptions,
        namespace(Keyword.get(options, :namespace, ""), "namespace")
      )

    queue_sizes = queue_sizes(Keyword.get(options, :queue_sizes))

    diagnostics = Keyword.get(options, :diagnostics, false)
    ensure(is_boolean(diagnostics), "diagnostics must be true or false")
    samplers = Keyword.get(options, :samplers, [])

    ensure(
      Keyword.keyword?(samplers) and (diagnostics or samplers == []),
      "samplers require diagnostics and a keyword list"
    )

    ensure(Enum.uniq_by(samplers, &elem(&1, 0)) == samplers, "duplicate sampler")

    samplers =
      Map.new(samplers, fn {key, definitions} ->
        name = to_string(key)

        ensure(
          name != "" and Text.clean(name) == name and
            not String.starts_with?(name, "queue_sizes:"),
          "invalid sampler name"
        )

        ensure(proper_list?(definitions) and definitions != [], "each sampler needs gauges")
        {key, definitions}
      end)

    queue_sizes = if diagnostics && queue_sizes, do: connections(queue_sizes), else: queue_sizes
    queues = if queue_sizes, do: QueueSizes.definitions(), else: []

    collected =
      if diagnostics do
        definitions =
          Diagnostics.definitions(queue_sizes) ++ queues ++ Enum.concat(Map.values(samplers))

        result = metrics(Keyword.put(options, :metrics, []), definitions, nil, [])
        ensure(map_size(result) == length(definitions), "duplicate collected metric")
        result
      else
        %{}
      end

    samplers =
      Map.new(samplers, fn {key, definitions} ->
        {key,
         Map.new(definitions, fn definition ->
           name = to_string(definition.name)

           ensure(
             match?(%{kind: :gauge, labels: []}, collected[name]),
             "samplers need gauges without labels"
           )

           {definition.name, name}
         end)}
      end)

    ecto = Ecto.settings(Keyword.get(options, :ecto))

    built_in =
      http_definitions ++
        if(browser != [], do: VennacorMetrics.Browser.definitions(), else: []) ++
        if(jobs, do: Jobs.definitions(), else: []) ++
        if(ecto, do: Ecto.definitions(), else: []) ++
        if(live_view, do: LiveView.definitions(), else: []) ++
        if(diagnostics, do: [], else: queues)

    metrics = metrics(options, built_in, shared, Definitions.convert(telemetry))

    for {name, metric} <- metrics, diagnostics do
      ensure(
        not Map.has_key?(collected, name) and
          not Enum.any?(Map.values(collected), &same_name?(&1, metric)),
        "metric [#{name}] belongs to a collector"
      )
    end

    all = Map.merge(metrics, collected)
    if diagnostics, do: check_series(all)
    limited = local_limits(all, Keyword.get_values(options, :local_limits))
    {collected, metrics} = Map.split(limited, Map.keys(collected))

    if diagnostics do
      for definition <- Diagnostics.definitions(queue_sizes) do
        ensure(
          collected[definition.name] == all[definition.name],
          "diagnostic metrics cannot be limited"
        )
      end

      if queue_sizes do
        count = Enum.sum(for setting <- queue_sizes, do: length(setting.queues))

        for {name, required} <- [
              {"queue_size", 3 * count},
              {"queue_oldest_pending_job_age_seconds", count}
            ] do
          cap = collected[name].max_series

          ensure(
            is_nil(cap) or cap >= required,
            "metric [#{name}] needs at least #{required} series for complete samples"
          )
        end
      end
    end

    %{
      id: make_ref(),
      instance: instance,
      registry: registry,
      mistakes: mistakes,
      vm_metrics: vm_metrics,
      shared: shared,
      telemetry: telemetry,
      endpoint: endpoint,
      http_requests: http_requests,
      browser: browser,
      jobs: jobs,
      ecto: ecto,
      live_view: live_view,
      queue_sizes: queue_sizes,
      listener: Keyword.get(options, :listener, false),
      metrics: metrics,
      diagnostics: diagnostics,
      collected: collected,
      samplers: samplers
    }
  end

  defp http_requests(false), do: nil
  defp http_requests(true), do: http_requests(except: [])

  defp http_requests(options) do
    ensure(
      Keyword.keyword?(options) and options != [],
      "http_requests must be true, false or a nonempty keyword list"
    )

    check_known(
      options,
      [:except, :outcomes, :response_size, :buckets],
      "http_requests: unknown option"
    )

    ensure(length(options) == map_size(Map.new(options)), "http_requests: duplicate option")

    for flag <- [:outcomes, :response_size] do
      ensure(
        is_boolean(Keyword.get(options, flag, false)),
        "http_requests: #{flag} must be true or false"
      )
    end

    paths = Keyword.get(options, :except, [])

    ensure(
      proper_list?(paths) and Enum.all?(paths, &match?("/" <> _, &1)),
      "http_requests: except must be a list of paths that start with a slash"
    )

    Map.new(options) |> Map.put(:except, paths)
  end

  defp live_view(false), do: nil
  defp live_view(true), do: []

  defp live_view(options) do
    ensure(Keyword.keyword?(options), "live_view must be true, false or [actions: [name]]")
    check_known(options, [:actions], "live_view: unknown option")
    actions = Keyword.get(options, :actions, [])

    ensure(
      proper_list?(actions) and
        Enum.all?(actions, &(is_binary(&1) and &1 != "" and String.valid?(&1))),
      "live_view: actions must be a list of nonempty strings"
    )

    Enum.uniq(actions)
  end

  defp connections(settings) do
    settings =
      Enum.map(settings, fn setting ->
        connection = Jobs.connection(setting.oban)
        name = "queue_sizes:" <> connection
        ensure(Text.clean(name) == name, "invalid queue collector name")
        ensure(Enum.all?(setting.queues, &(Text.clean(&1) == &1)), "invalid queue label")
        Map.put(setting, :connection, connection)
      end)

    ensure(Enum.uniq_by(settings, & &1.connection) == settings, "duplicate queue connection")
    settings
  end

  defp queue_sizes(nil), do: nil

  defp queue_sizes(settings) do
    settings = if Keyword.keyword?(settings) and settings != [], do: [settings], else: settings

    ensure(
      proper_list?(settings) and settings != [] and Enum.all?(settings, &Keyword.keyword?/1),
      "queue_sizes must be [queues: [queue], oban: name] or a list of such lists"
    )

    Enum.map(settings, &queue_size/1)
  end

  defp queue_size(options) do
    check_known(options, [:queues, :oban, :run], "queue_sizes: unknown option")
    queues = Keyword.get(options, :queues)

    ensure(
      proper_list?(queues) and queues != [] and Enum.all?(queues, &queue?/1),
      "queue_sizes: queues must be a list of queue names, and at least one"
    )

    %{
      oban: Keyword.get(options, :oban, Oban),
      queues: queues |> Enum.map(&to_string/1) |> Enum.uniq(),
      run: Keyword.get_lazy(options, :run, fn -> mix_env() != :test end)
    }
  end

  defp queue?(queue) when is_binary(queue), do: String.valid?(queue)
  defp queue?(queue), do: is_atom(queue) and queue != nil

  defp shared(nil, _instance), do: nil

  defp shared(options, instance) do
    case Shared.settings(options) do
      {:ok, settings} -> %{settings | name: Module.concat(instance, Redis)}
      {:error, message} -> invalid(message)
    end
  end

  defp metrics(options, built_in, shared, telemetry) do
    defaults = %{
      namespace: namespace(Keyword.get(options, :namespace, ""), "namespace"),
      labels: default_labels(Keyword.get(options, :default_labels, []), "default label"),
      buckets: buckets(Keyword.get(options, :default_buckets, @buckets), "the default")
    }

    definitions = Keyword.get(options, :metrics, [])
    ensure(proper_list?(definitions), "metrics must be a list of definitions")

    (Enum.map(built_in ++ definitions, &metric(&1, defaults, shared)) ++
       Enum.map(telemetry, &metric(&1, %{defaults | namespace: ""}, shared)))
    |> Enum.reduce(%{}, &add/2)
    |> check_series()
    |> check_shared(shared)
  end

  defp local_limits(metrics, []), do: metrics

  defp local_limits(metrics, [limits]) do
    ensure(Keyword.keyword?(limits), "local_limits must be a keyword list")

    Enum.reduce(limits, metrics, fn {key, options}, metrics ->
      metric = metrics[to_string(key)]
      ensure(match?(%Metric{shared: false}, metric), "local_limits needs a local metric")
      ensure(metric.max_series == nil and metric.allowed_values == %{}, "duplicate local limit")
      ensure(Keyword.keyword?(options) and options != [], "local_limits needs options")
      check_known(options, [:max_series, :allowed_values], "unknown local limit")
      ensure(Keyword.keys(options) == Enum.uniq(Keyword.keys(options)), "duplicate local option")

      cap = options[:max_series]

      ensure(
        not Keyword.has_key?(options, :max_series) or (is_integer(cap) and cap > 0),
        "local max_series must be a positive integer"
      )

      allowed =
        case Keyword.fetch(options, :allowed_values) do
          :error -> %{}
          {:ok, labels} -> allowed_values(metric, labels)
        end

      Map.new(metrics, fn {name, other} ->
        if same_name?(metric, other),
          do: {name, %{other | max_series: cap, allowed_values: allowed}},
          else: {name, other}
      end)
    end)
  end

  defp local_limits(_, _), do: invalid("duplicate local_limits")

  defp allowed_values(metric, labels) do
    ensure(Keyword.keyword?(labels) and labels != [], "allowed_values needs a keyword list")

    Enum.reduce(labels, %{}, fn {key, values}, allowed ->
      index = Enum.find_index(metric.labels, &(&1 == to_string(key)))
      ensure(index != nil, "allowed_values needs a declared label")
      ensure(not Map.has_key?(allowed, index), "duplicate allowed_values label")
      ensure(proper_list?(values) and values != [], "allowed_values needs a nonempty list")

      texts =
        MapSet.new(values, fn value ->
          case Text.from(value) do
            {:ok, text} -> text
            :error -> invalid("allowed_values entry cannot be turned into text")
          end
        end)

      Map.put(allowed, index, texts)
    end)
  end

  defp add(metric, metrics) do
    first =
      metrics[metric.name] || Enum.find(Map.values(metrics), metric, &same_name?(&1, metric))

    ensure(
      %{first | name: metric.name, help: metric.help} == metric,
      "metric [#{metric.name}] is already defined differently"
    )

    Map.put(metrics, metric.name, first)
  end

  defp same_name?(one, other),
    do: {one.shared, one.full_name} == {other.shared, other.full_name}

  defp check_series(metrics) do
    for {_, %{kind: :histogram} = histogram} <- metrics,
        suffix <- ["_bucket", "_count", "_sum"],
        series = %{histogram | full_name: histogram.full_name <> suffix},
        {name, metric} <- metrics,
        same_name?(series, metric),
        do: invalid("metric [#{name}] has the name of a series of histogram [#{histogram.name}]")

    metrics
  end

  defp check_shared(metrics, nil) do
    for {name, %{shared: true}} <- metrics,
        do: invalid("metric [#{name}] is shared, but there are no shared settings")

    metrics
  end

  defp check_shared(metrics, shared) do
    for {name, _} <- shared.max_series_for,
        not match?(%{^name => %{shared: true}}, metrics),
        do: invalid("max_series_for [#{name}]: not a shared metric")

    metrics
  end

  defp metric(%Definition{kind: kind, options: options} = definition, defaults, settings) do
    ensure(name?(definition.name), "invalid metric name [#{show(definition.name)}]")
    name = to_string(definition.name)
    ensure(metric_name?(name), "invalid metric name [#{show(name)}]")

    ensure(Keyword.keyword?(options), "metric [#{name}]: options must be a keyword list")
    check_known(options, [:labels, :buckets, :shared], "metric [#{name}]: unknown option")

    shared = Keyword.get(options, :shared, false)
    ensure(is_boolean(shared), "metric [#{name}]: shared must be true or false")
    ensure(not (shared and kind == :gauge), "gauge [#{name}] cannot be shared")

    defaults =
      if shared and settings != nil,
        do: %{defaults | namespace: settings.namespace, labels: settings.default_labels},
        else: defaults

    full_name =
      if defaults.namespace == "", do: name, else: "#{defaults.namespace}_#{name}"

    buckets = metric_buckets(kind, name, options, defaults.buckets)

    ensure(
      shared or buckets == nil or distinct_as_text?(buckets),
      "histogram [#{name}]: two buckets are equal in the ten decimals that prometheus writes"
    )

    %Metric{
      kind: kind,
      name: name,
      full_name: full_name,
      help: help(definition.help, name, full_name, shared),
      labels: labels(Keyword.get(options, :labels, []), kind, name, defaults.labels),
      default_labels: defaults.labels,
      buckets: buckets,
      shared: shared
    }
  end

  defp metric(_other, _defaults, _settings), do: invalid("metrics can only hold definitions")

  defp help("", _name, full_name, _shared), do: full_name

  defp help(help, name, _full_name, shared) do
    ensure(is_binary(help) and String.valid?(help), "metric [#{name}]: help must be text")

    ensure(
      shared or exportable?(help),
      "metric [#{name}]: help has a character that prometheus cannot export"
    )

    help
  end

  # `prometheus` checks the bytes of a help text as if each were a character.
  @spec exportable?(String.t()) :: boolean()
  def exportable?(help), do: help |> :binary.bin_to_list() |> :io_lib.printable_unicode_list()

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

  @spec namespace(term(), String.t()) :: String.t()
  def namespace(namespace, what) do
    ensure(
      namespace == "" or (is_binary(namespace) and metric_name?(namespace)),
      "invalid #{what} [#{show(namespace)}]"
    )

    namespace
  end

  @spec default_labels(term(), String.t()) :: [{String.t(), String.t()}]
  def default_labels(labels, what) do
    ensure(Keyword.keyword?(labels), "#{what}s must be a keyword list")
    names = Keyword.keys(labels)

    for name <- names -- Enum.uniq(names), do: invalid("#{what} [#{name}] is set twice")

    for {name, value} <- labels do
      name = to_string(name)
      ensure(label_name?(name), "invalid #{what} name [#{show(name)}]")

      case Text.from(value) do
        {:ok, text} -> {name, text}
        :error -> invalid("#{what} [#{name}] cannot be turned into text")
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
      proper_list?(buckets) and buckets != [] and Enum.all?(buckets, &finite?/1) and
        ascending?(buckets),
      "#{whose} #{@ascending}"
    )

    Enum.map(buckets, fn bucket ->
      if is_float(bucket) and trunc(bucket) == bucket, do: trunc(bucket), else: bucket
    end)
  end

  defp ascending?([first, second | rest]),
    do: first / 1 < second / 1 and ascending?([second | rest])

  defp ascending?(_), do: true

  defp distinct_as_text?(buckets) do
    buckets
    |> Enum.map(&as_text/1)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [first, second] -> first != second end)
  end

  defp as_text(bucket) when is_integer(bucket), do: bucket

  defp as_text(bucket),
    do: bucket |> :erlang.float_to_binary([{:decimals, 10}, :compact]) |> String.to_float()

  # `prometheus` puts the name in patterns for ETS, where some atoms match every registry.
  defp registry?(name) do
    is_atom(name) and name != nil and
      :ets.test_ms({make_ref()}, [{{name}, [], [true]}]) == {:ok, false}
  end

  defp default_mistakes, do: if(mix_env() in [:dev, :test], do: :raise, else: :report)

  @spec mix_env() :: atom()
  def mix_env do
    # A release has no Mix, so the compiler must not see the call.
    apply(Mix, :env, [])
  catch
    _, _ -> nil
  end

  defp finite?(value), do: is_number(value) and value >= -@largest and value <= @largest
  defp proper_list?(value), do: is_list(value) and not List.improper?(value)
  defp name?(value), do: is_atom(value) or is_binary(value)
  defp metric_name?(name), do: name =~ ~r/\A[a-zA-Z_:][a-zA-Z0-9_:]*\z/
  defp label_name?(name), do: name =~ ~r/\A(?!__)[a-zA-Z_][a-zA-Z0-9_]*\z/

  defp show(value) when is_binary(value), do: Text.clean(value)
  defp show(value) when is_atom(value), do: Atom.to_string(value)
  defp show(_value), do: "not text"

  @spec check_known(keyword(), [atom()], String.t()) :: term()
  def check_known(options, known, message) do
    for {option, _} <- options, option not in known, do: invalid("#{message} [#{option}]")
  end

  @spec ensure(boolean(), String.t()) :: :ok
  def ensure(true, _message), do: :ok
  def ensure(false, message), do: invalid(message)

  @spec invalid(String.t()) :: no_return()
  def invalid(message), do: throw({:invalid, message})
end
