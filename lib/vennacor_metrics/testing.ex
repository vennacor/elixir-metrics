defmodule VennacorMetrics.Testing do
  @moduledoc """
  A fake that keeps what a test records, and assertions about it.

      setup do: VennacorMetrics.Testing.fake()

      test "a job is counted" do
        handle_job()
        VennacorMetrics.Testing.assert_incremented(:jobs_total, by: 1, labels: [queue: "mail"])
      end

  Assertions take names without the namespace. `labels` may be some of the metric's own labels.
  An assertion about a metric or label that does not exist fails.
  """

  @compile {:no_warn_undefined, [ExUnit.AssertionError, ExUnit.Callbacks]}

  alias VennacorMetrics.Fake
  alias VennacorMetrics.Instance
  alias VennacorMetrics.Text

  @doc """
  Keeps what the test and the processes it started record, until the test ends.
  Call it in `setup` or in the test itself, not in `setup_all`, which runs in another process.
  With `global: true` it catches every process, for tests that do not run at the same time.
  While it is active every mistake raises, or fails the test at its end where it cannot raise.
  """
  @spec fake(global: boolean()) :: :ok
  def fake(options \\ []) do
    options = Keyword.validate!(options, global: false, instance: VennacorMetrics)
    instance = options[:instance]
    running!(instance)

    fake = {instance, self()}
    ExUnit.Callbacks.on_exit({__MODULE__, instance}, fn -> finish(fake) end)

    case Fake.start(instance, options[:global]) do
      :ok -> :ok
      {:error, :global_active} -> raise "a global fake is already active"
    end
  end

  @doc """
  Passes if a counter or gauge was increased, or if its increases add up to `by`.
  Decreases are not subtracted.
  """
  @spec assert_incremented(VennacorMetrics.name(), by: number(), labels: VennacorMetrics.labels()) ::
          :ok
  def assert_incremented(name, options \\ []) do
    options = validate!(options, [:by])
    increases = for value <- values(:inc, name, options), value > 0, do: value

    cond do
      increases == [] ->
        fail("metric [#{name}] was not incremented")

      options[:by] && not close?(Enum.sum(increases), options[:by]) ->
        fail("metric [#{name}] was not incremented by the expected amount")

      true ->
        :ok
    end
  end

  @doc "Passes if the last `set` of a gauge was to this value. Other changes do not count."
  @spec assert_set(VennacorMetrics.name(), number(), labels: VennacorMetrics.labels()) :: :ok
  def assert_set(name, value, options \\ []) do
    case List.last(values(:set, name, validate!(options, []))) do
      nil ->
        fail("metric [#{name}] was never set")

      last ->
        if close?(last, value),
          do: :ok,
          else: fail("metric [#{name}] was not last set to the expected value")
    end
  end

  @doc "Passes if a histogram observed a value, or exactly this many `times`."
  @spec assert_observed(VennacorMetrics.name(),
          times: pos_integer(),
          labels: VennacorMetrics.labels()
        ) :: :ok
  def assert_observed(name, options \\ []) do
    options = validate!(options, [:times])
    count = length(values(:observe, name, options))

    case options[:times] do
      nil when count == 0 -> fail("metric [#{name}] was never observed")
      times when times in [nil, count] -> :ok
      times -> fail("metric [#{name}] was not observed #{times} time(s)")
    end
  end

  @doc "Passes if nothing was recorded."
  @spec assert_nothing_recorded() :: :ok
  def assert_nothing_recorded, do: assert_nothing_recorded([])

  @doc false
  @spec assert_nothing_recorded(instance: atom()) :: :ok
  def assert_nothing_recorded(options) do
    case calls(validate!(options, [])[:instance]) do
      [] -> :ok
      [first | _] -> fail("metric [#{first.name}] was recorded")
    end
  end

  defp validate!(options, known),
    do: Keyword.validate!(options, [labels: [], instance: VennacorMetrics] ++ known)

  defp values(operation, name, options) do
    instance = options[:instance]
    name = to_string(name)

    config = running!(instance)

    metric =
      config.metrics[name] || config.collected[name] ||
        fail("metric [#{Text.clean(name)}] is not defined")

    expected = Enum.map(options[:labels], &expected(metric, &1))

    for %{operation: ^operation} = call <- calls(instance),
        call.name == metric.name,
        Enum.all?(expected, fn {label, value} -> call.labels[label] == value end),
        do: call.value
  end

  defp expected(metric, {label, value}) do
    label = to_string(label)

    if label not in metric.labels,
      do: fail("metric [#{metric.name}] has no label [#{Text.clean(label)}]")

    case Text.from(value) do
      {:ok, text} -> {label, text}
      :error -> fail("metric [#{metric.name}]: label [#{label}] cannot be turned into text")
    end
  end

  defp calls(instance) do
    running!(instance)

    fake =
      Fake.find(instance) ||
        raise "no fake is active for this process, call VennacorMetrics.Testing.fake() first"

    Fake.calls(fake)
  end

  defp running!(instance) do
    Instance.config(instance) ||
      raise "VennacorMetrics is not running, start it before using VennacorMetrics.Testing"
  end

  defp finish(fake) do
    case Fake.stop(fake) do
      [] ->
        :ok

      mistakes ->
        fail(Enum.join(["mistakes were made while recording metrics:" | mistakes], "\n"))
    end
  end

  defp close?(found, expected), do: abs(found - expected) <= 1.0e-9

  @spec fail(String.t()) :: no_return()
  defp fail(message), do: raise(ExUnit.AssertionError, message: message)
end
