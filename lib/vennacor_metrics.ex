defmodule VennacorMetrics do
  @moduledoc """
  Records Prometheus metrics without breaking the app.

  Start it first in the supervision tree, with the metrics of the app:

      import VennacorMetrics.Definition

      children = [
        {VennacorMetrics,
         namespace: "mailer",
         default_labels: [environment: "production"],
         metrics: [
           counter(:jobs_total, "Jobs", labels: [:queue]),
           histogram(:send_seconds, "Time to send", buckets: [0.1, 0.5, 1])
         ]}
      ]

  Then record from anywhere:

      VennacorMetrics.inc(:jobs_total, queue: "mail")
      VennacorMetrics.time(:send_seconds, fn -> send_mail(mail) end)

  ## Settings

    * `:namespace` - goes in front of every name. Empty by default.
    * `:default_labels` - a keyword list of labels added to every metric.
    * `:metrics` - a list of definitions, see `VennacorMetrics.Definition`.
    * `:local_limits` - per-metric `:max_series` and `:allowed_values` for local metrics.
    * `:default_buckets` - the buckets of histograms that name none.
    * `:mistakes` - `:raise` or `:report`. By default mistakes raise under Mix in the
      `dev` and `test` environments, and are reported to `Logger` everywhere else.
    * `:vm_metrics` - `true` adds metrics of the Erlang VM.
    * `:registry` - the name of an existing `prometheus` registry to use.
    * `:shared` - the settings of shared metrics, which several apps add up in Redis:
      `:url`, `:namespace`, `:prefix`, `:default_labels`, `:max_series`, `:max_series_for` and
      `:send`. The README explains them.
    * `:telemetry` - a list of `Telemetry.Metrics` definitions to record. The README explains them.
    * `:http_requests` - `true` measures the requests of a Phoenix app, and
      `[except: ["/health"]]` leaves out some paths. The list also accepts `:buckets` for
      duration in seconds, `response_size: true` for body bytes and `outcomes: true` for counts.
    * `:browser` - a list of page names enables local browser metrics for the ingestion Plug.
    * `:jobs` - `true` measures the jobs of Oban.
    * `:ecto` - repo telemetry `:prefixes` and optional names in `:callbacks`. See `VennacorMetrics.Ecto`.
    * `:live_view` - opt-in callback metrics with an action allowlist.
    * `:diagnostics` - enable local collection health and lost write counts.
    * `:samplers` - named lists of gauges for `sample/2`.
    * `:queue_sizes` - `[queues: [:mail]]` measures how many jobs are in these queues of Oban,
      and `oban: MyApp.Oban` names another instance. A list of such lists measures several.
    * `:listener` - private HTTP scrape settings `:ip`, `:port`, and optional `:path`.
      Disabled by default. See the README for the allowed addresses and required dependencies.
  """

  alias VennacorMetrics.Diagnostics
  alias VennacorMetrics.Fake
  alias VennacorMetrics.Instance
  alias VennacorMetrics.Listener
  alias VennacorMetrics.Local
  alias VennacorMetrics.Metric
  alias VennacorMetrics.QueueSizes
  alias VennacorMetrics.Report
  alias VennacorMetrics.Settings
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Shared.Sender
  alias VennacorMetrics.Text

  @type name :: atom() | String.t()
  @type labels :: keyword() | map()
  @type listener_status ::
          :disabled | {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, atom()}

  @doc "Returns the child specification to start the library in a supervision tree."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options) do
    # A supervisor logs the arguments of its children. A function hides the settings.
    start = {__MODULE__, :start_link, [fn -> options end, __MODULE__]}
    %{id: __MODULE__, start: start, type: :supervisor}
  end

  @doc "Starts the library. Returns `{:error, message}` when a setting or definition cannot work."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(options), do: start_link(options, __MODULE__)

  @doc false
  @spec start_link(keyword() | (-> keyword()), atom()) :: Supervisor.on_start()
  def start_link(options, instance) when is_function(options, 0),
    do: start_link(options.(), instance)

  def start_link(options, instance) do
    with {:ok, config} <- Settings.check(options, instance) do
      supervisor = [
        name: instance,
        strategy: :rest_for_one,
        max_restarts: 1000,
        max_seconds: 1
      ]

      sending = if config.shared && config.shared.send, do: [Buffer, Sender], else: []
      sizes = if Enum.any?(config.queue_sizes || [], & &1.run), do: [QueueSizes], else: []
      listener = if config.listener == false, do: [], else: [Listener]

      children =
        for child <- listener ++ [Instance] ++ sending ++ sizes, do: {child, fn -> config end}

      case Supervisor.start_link(children, supervisor) do
        {:error, {:shutdown, {:failed_to_start_child, Instance, message}}} -> {:error, message}
        started -> started
      end
    end
  end

  @doc "Publishes a complete map of configured gauge values, keeping the last sample on failure."
  @spec sample(atom(), (-> map() | :error)) :: :ok | :error
  def sample(name, read), do: Diagnostics.sample(__MODULE__, name, read)

  @doc "Returns the private listener's bound address and port, failure reason, or `:disabled`."
  @spec listener_status(atom()) :: listener_status()
  def listener_status(instance \\ __MODULE__), do: Listener.call(instance, :status)

  @doc "Stops and starts the private listener for an instance, returning its new status."
  @spec restart_listener(atom()) :: listener_status()
  def restart_listener(instance \\ __MODULE__), do: Listener.call(instance, :restart)

  @doc "Adds 1 to a counter or gauge."
  @spec inc(name()) :: :ok
  def inc(name), do: inc(name, 1, [])

  @doc "Adds an amount to a counter or gauge without labels, or 1 to the series with these labels."
  @spec inc(name(), number() | labels()) :: :ok
  def inc(name, labels) when is_list(labels) or is_map(labels), do: inc(name, 1, labels)
  def inc(name, amount), do: inc(name, amount, [])

  @doc "Adds an amount to the series with these labels. A counter refuses a negative amount."
  @spec inc(name(), number(), labels()) :: :ok
  def inc(name, amount, labels), do: record(__MODULE__, :inc, name, amount, labels)

  @doc "Subtracts 1 from a gauge."
  @spec dec(name()) :: :ok
  def dec(name), do: dec(name, 1, [])

  @doc "Subtracts an amount from a gauge without labels, or 1 from the series with these labels."
  @spec dec(name(), number() | labels()) :: :ok
  def dec(name, labels) when is_list(labels) or is_map(labels), do: dec(name, 1, labels)
  def dec(name, amount), do: dec(name, amount, [])

  @doc "Subtracts an amount from the series with these labels."
  @spec dec(name(), number(), labels()) :: :ok
  def dec(name, amount, labels), do: record(__MODULE__, :dec, name, amount, labels)

  @doc "Replaces the value of a gauge."
  @spec set(name(), number(), labels()) :: :ok
  def set(name, value, labels \\ []), do: record(__MODULE__, :set, name, value, labels)

  @doc "Records one value in a histogram."
  @spec observe(name(), number(), labels()) :: :ok
  def observe(name, value, labels \\ []), do: record(__MODULE__, :observe, name, value, labels)

  @doc """
  Runs a function, records in a histogram how many seconds it took, and returns its result.
  A function that raises, throws or exits is recorded too, and its failure is passed on unchanged.
  """
  @spec time(name(), labels(), (-> result)) :: result when result: term()
  def time(name, labels \\ [], function) do
    start = System.monotonic_time()

    try do
      function.()
    catch
      kind, reason ->
        record(__MODULE__, :observe, name, seconds_since(start), labels, :report)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        record(__MODULE__, :observe, name, seconds_since(start), labels)
        result
    end
  end

  @doc """
  Sends the shared metrics that wait in memory. Returns when that is done, or after one second.
  Without it, and at a normal stop, they are sent by themselves.
  """
  @spec flush() :: :ok
  def flush, do: flush(__MODULE__)

  @doc false
  @spec flush(atom()) :: :ok
  def flush(instance), do: Sender.flush(instance)

  @doc "Returns the metrics in the Prometheus text format, or an empty string when not running."
  @spec render() :: String.t()
  def render, do: render(__MODULE__)

  @doc false
  @spec render(atom()) :: String.t()
  def render(instance) do
    case fetch_text(instance) do
      {:ok, text} -> text
      :error -> ""
    end
  end

  @doc false
  @spec fetch_text(atom()) :: {:ok, String.t()} | :error
  def fetch_text(instance) do
    case Instance.config(instance) do
      nil ->
        not_running()
        :error

      config ->
        {:ok, Local.render(config.registry)}
    end
  end

  @doc false
  @spec record(atom(), atom(), term(), term(), term(), :report | nil) :: :ok
  def record(instance, operation, name, value, labels, mistakes \\ nil) do
    case Instance.config(instance) do
      nil ->
        not_running()

      config ->
        case find(config, name) do
          {:ok, metric} -> record_metric(config, metric, operation, value, labels, mistakes)
          {:error, message} -> mistake(config, message, mistakes)
        end
    end
  end

  @doc false
  @spec record_metric(map(), Metric.t(), atom(), term(), term(), :report | nil) :: :ok
  def record_metric(config, metric, operation, value, labels, mistakes) do
    with {:ok, label_values} <- Metric.check(metric, operation, value, labels),
         :ok <- keep(config, metric, operation, value, label_values) do
      :ok
    else
      {:error, message} ->
        mistake(config, message, mistakes)

      {:series_limit, message} ->
        mistake(config, message, mistakes, "series_limit")

      :error ->
        Diagnostics.drop(config, "partial_write")
        not_running()
    end
  end

  @doc false
  @spec mistake(map(), String.t(), :report | nil) :: :ok
  def mistake(config, message, mistakes), do: mistake(config, message, mistakes, "invalid")

  defp mistake(config, message, mistakes, reason) do
    case {Fake.find(config.instance), mistakes} do
      {nil, _} ->
        Diagnostics.drop(config, reason)
        Report.mistake(%{mistakes: mistakes || config.mistakes}, message)

      {_fake, nil} ->
        Report.mistake(%{mistakes: :raise}, message)

      {fake, :report} ->
        Fake.add_mistake(fake, message)
    end
  end

  defp keep(config, metric, operation, value, label_values) do
    case Fake.find(config.instance) do
      fake when metric.max_series != nil ->
        Instance.record_limited(config.owner, fake, metric.name, operation, value, label_values)

      nil when metric.shared ->
        share(config, metric, value, label_values)

      nil ->
        keep_local(config, metric, operation, value, label_values)

      fake ->
        Fake.record(fake, operation, metric, value, label_values)
    end
  end

  # Turning the labels into text runs code of the app, and the library can start again meanwhile.
  defp keep_local(%{id: id} = config, metric, operation, value, label_values) do
    case Instance.config(config.instance) do
      %{id: ^id} -> Local.record(config.registry, metric, operation, value, label_values)
      _ -> :error
    end
  end

  defp share(%{shared: %{send: false}}, _metric, _value, _label_values), do: :ok

  defp share(config, metric, value, label_values),
    do: Buffer.add(config, metric, value, label_values)

  defp find(config, name) when is_atom(name) or is_binary(name) do
    name = to_string(name)

    case config.metrics do
      %{^name => metric} -> {:ok, metric}
      _ -> {:error, "unknown metric [#{Text.clean(name)}]"}
    end
  end

  defp find(_config, _name), do: {:error, "a metric name must be an atom or a string"}

  @doc false
  def not_running,
    do: Report.report("metrics were recorded while VennacorMetrics was not running")

  @doc false
  @spec seconds_since(integer()) :: float()
  def seconds_since(start),
    do: (System.monotonic_time() - start) / System.convert_time_unit(1, :second, :native)
end
