excluded =
  for {tag, variable} <- [redis: "REDIS_URL", postgres: "DATABASE_URL"],
      !System.get_env(variable),
      do: tag

# Phoenix's own handlers fail on the made-up events of some tests, and log that.
for %{id: {Phoenix.Logger, _} = id} <- :telemetry.list_handlers([]), do: :telemetry.detach(id)

ExUnit.start(assert_receive_timeout: 5000, exclude: excluded)

defmodule VennacorMetrics.Instances do
  import ExUnit.Callbacks
  import ExUnit.CaptureLog

  def start(options) do
    instance = :"metrics_#{System.unique_integer([:positive])}"
    start_supervised!(spec(options, instance))
    instance
  end

  def spec(options, instance) do
    %{id: instance, start: {VennacorMetrics, :start_link, [options, instance]}, type: :supervisor}
  end

  @doc "Returns the lines that are logged. Only for tests that run alone."
  def logged(run) do
    :ets.delete_all_objects(VennacorMetrics.Report)
    [format: "$message\n"] |> capture_log(run) |> String.split("\n", trim: true)
  end
end
