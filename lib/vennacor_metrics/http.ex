defmodule VennacorMetrics.Http do
  @moduledoc false

  @compile {:no_warn_undefined, Plug.Conn.Status}

  alias VennacorMetrics.Ecto
  alias VennacorMetrics.Definition
  alias VennacorMetrics.Telemetry

  @name "http_request_duration_seconds"
  @buckets [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2, 2.5, 5, 7.5, 10]
  @methods ~w[GET HEAD POST PUT PATCH DELETE OPTIONS]
  @record_events [[:phoenix, :endpoint, :stop], [:phoenix, :error_rendered]]
  @events [
            [:phoenix, :endpoint, :start],
            [:phoenix, :router_dispatch, :start]
          ] ++ @record_events

  def subscriptions, do: [{@name, @record_events}]

  @spec definition() :: Definition.t()
  def definition do
    Definition.histogram(@name, "HTTP request duration",
      labels: [:method, :route, :status],
      buckets: @buckets
    )
  end

  @spec attach(map()) :: :ok
  def attach(%{instance: instance} = config) do
    config = %{
      instance: instance,
      owner: config.owner,
      ecto: config.ecto != nil,
      http_requests: config.http_requests
    }

    Telemetry.attach(
      instance,
      :http_requests,
      @events,
      "an HTTP request was not recorded",
      fn event, _measurements, metadata -> handle(event, metadata, config) end
    )
  end

  defp handle([:phoenix, :endpoint, :start], %{conn: conn}, %{instance: instance} = config) do
    if config.ecto, do: Ecto.open(instance, config.owner, :request, true)

    request = %{
      start: System.monotonic_time(),
      method: if(conn.method == "HEAD", do: "HEAD"),
      route: "",
      plug: nil
    }

    Process.put({__MODULE__, instance}, request)
  end

  defp handle([:phoenix, :router_dispatch, :start], metadata, %{instance: instance}) do
    if request = Process.get({__MODULE__, instance}) do
      route = join(request.route, metadata.route)
      method = request.method || metadata.conn.method
      request = %{request | method: method, route: route, plug: metadata.plug}
      Process.put({__MODULE__, instance}, request)
    end
  end

  defp handle([:phoenix, :endpoint, :stop], %{conn: conn}, config),
    do: finish(config, conn, fn -> conn.status end)

  defp handle([:phoenix, :error_rendered], metadata, config) do
    finish(config, metadata.conn, fn ->
      metadata.status && Plug.Conn.Status.code(metadata.status)
    end)
  end

  defp finish(%{instance: instance} = config, conn, status) do
    request = Process.delete({__MODULE__, instance})
    scope = if config.ecto, do: Ecto.take(instance, :request)
    except = config.http_requests || []

    if request && !conn.private[:vennacor_metrics_scrape] && conn.request_path not in except do
      seconds = if config.http_requests, do: VennacorMetrics.seconds_since(request.start)
      route = route(request)
      Ecto.record(instance, scope, :request, route)

      if config.http_requests do
        labels = [method: method(request.method || conn.method), route: route, status: status.()]
        VennacorMetrics.record(instance, :observe, @name, seconds, labels, :report)
      end
    end
  end

  def method(method) when method in @methods, do: method
  def method(_method), do: "OTHER"

  defp route(%{plug: nil}), do: "unmatched"

  defp route(%{plug: plug, route: route}) do
    router? = Code.ensure_loaded?(plug) and function_exported?(plug, :__routes__, 0)
    if router?, do: "unmatched", else: route
  end

  defp join(outer, inner),
    do: "/" <> Enum.join(String.split(outer <> "/" <> inner, "/", trim: true), "/")
end
