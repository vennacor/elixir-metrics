excluded = if System.get_env("REDIS_URL"), do: [], else: [:redis]
ExUnit.start(assert_receive_timeout: 5000, exclude: excluded)

defmodule VennacorMetrics.Instances do
  import ExUnit.Callbacks

  def start(options) do
    instance = :"metrics_#{System.unique_integer([:positive])}"
    start_supervised!(spec(options, instance))
    instance
  end

  def spec(options, instance) do
    %{id: instance, start: {VennacorMetrics, :start_link, [options, instance]}, type: :supervisor}
  end
end
