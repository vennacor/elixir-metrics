defmodule VennacorMetrics.Http do
  @moduledoc false

  @compile {:no_warn_undefined, [Plug.Conn, Plug.Conn.Status, VennacorMetrics.Request]}

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Ecto
  alias VennacorMetrics.Telemetry

  @name "http_request_duration_seconds"
  @size "http_response_size_bytes"
  @outcomes "http_request_outcomes_total"
  @buckets [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2, 2.5, 5, 7.5, 10]
  @methods ~w[GET HEAD POST PUT PATCH DELETE OPTIONS]
  @record_events [[:phoenix, :endpoint, :stop], [:phoenix, :error_rendered]]
  @events [
            [:phoenix, :endpoint, :start],
            [:phoenix, :router_dispatch, :start]
          ] ++ @record_events

  def subscriptions(definitions) do
    Enum.map(definitions, fn
      %{name: @size} -> {@size, [[:phoenix, :endpoint, :stop]]}
      %{name: name} -> {name, @record_events}
    end)
  end

  @spec definitions(map()) :: [Definition.t()]
  def definitions(options) do
    labels = [:method, :route, :status]

    duration =
      Definition.histogram(@name, "HTTP request duration",
        labels: labels,
        buckets: Map.get(options, :buckets, @buckets)
      )

    size =
      if options[:response_size] do
        Definition.histogram(@size, "HTTP response body size in bytes",
          labels: labels,
          buckets: [
            100,
            400,
            1600,
            6400,
            25600,
            102_400,
            409_600,
            1_638_400,
            6_553_600,
            26_214_400,
            104_857_600
          ]
        )
      end

    outcomes =
      if options[:outcomes] do
        Definition.counter(@outcomes, "HTTP request outcomes",
          labels: [:method, :route, :status_class, :outcome]
        )
      end

    Enum.reject([duration, size, outcomes], &is_nil/1)
  end

  @spec attach(map()) :: :ok
  def attach(%{instance: instance} = config) do
    config = %{
      instance: instance,
      owner: config.owner,
      endpoint: config.endpoint,
      ecto: config.ecto != nil,
      http_requests: config.http_requests
    }

    events =
      if config.http_requests[:outcomes],
        do: [[:phoenix, :router_dispatch, :exception] | @events],
        else: @events

    Telemetry.attach(
      instance,
      :http_requests,
      events,
      "an HTTP request was not recorded",
      fn event, _measurements, metadata ->
        if event == [:phoenix, :endpoint, :start] and Code.ensure_loaded?(VennacorMetrics.Request),
          do: VennacorMetrics.Request.clear(instance)

        select(event, metadata, config)
      end
    )
  end

  defp select(event, metadata, %{endpoint: nil} = config), do: handle(event, metadata, config)

  defp select(event, metadata, %{instance: instance, endpoint: endpoint, owner: owner} = config) do
    key = {__MODULE__, instance}
    start? = event == [:phoenix, :endpoint, :start]

    case Process.get(key) do
      %{owner: ^owner} -> :ok
      _ -> Process.delete(key)
    end

    cond do
      match?(%{conn: %{private: %{phoenix_endpoint: ^endpoint}}}, metadata) ->
        handle(event, metadata, config)

      start? or event in @record_events ->
        Process.delete(key)

        if config.ecto do
          if start?, do: Ecto.open_request(instance, owner)
          Ecto.take(instance, :request)
        end

      true ->
        :ok
    end
  end

  defp handle([:phoenix, :endpoint, :start], %{conn: conn}, %{instance: instance} = config) do
    if config.ecto, do: Ecto.open_request(instance, config.owner)

    request = %{
      owner: config.owner,
      start: System.monotonic_time(),
      method: if(conn.method == "HEAD", do: "HEAD"),
      route: "",
      plug: nil,
      failure: nil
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

  defp handle([:phoenix, :router_dispatch, :exception], metadata, %{instance: instance}) do
    key = {__MODULE__, instance}

    if request = Process.get(key) do
      Process.put(key, %{request | failure: request.failure || failure(metadata.reason, request)})
    end
  end

  defp handle([:phoenix, :endpoint, :stop], %{conn: conn}, config),
    do: finish(config, conn, fn -> conn.status end, :stop)

  defp handle([:phoenix, :error_rendered], metadata, config) do
    status = fn -> metadata.status && Plug.Conn.Status.code(metadata.status) end
    finish(config, metadata.conn, status, {:error, metadata[:reason]})
  end

  defp finish(%{instance: instance, http_requests: options} = config, conn, status, terminal) do
    request = Process.delete({__MODULE__, instance})
    scope = if config.ecto, do: Ecto.take(instance, :request)
    except = if options, do: options.except, else: []

    if request && !conn.private[:vennacor_metrics_scrape] && conn.request_path not in except do
      seconds = if options, do: VennacorMetrics.seconds_since(request.start)
      route = route(request)
      Ecto.record(instance, scope, :request, route)

      if options,
        do: observe(instance, options, conn, status.(), terminal, request, route, seconds)
    end
  end

  defp observe(instance, options, conn, status, terminal, request, route, seconds) do
    method = method(request.method || conn.method)
    labels = [method: method, route: route, status: status]
    VennacorMetrics.record(instance, :observe, @name, seconds, labels, :report)

    if options[:outcomes] do
      outcome = request.failure || outcome(terminal, conn, request)
      class = if status in 100..599, do: "#{div(status, 100)}xx"
      labels = [method: method, route: route, status_class: class, outcome: outcome]
      VennacorMetrics.record(instance, :inc, @outcomes, 1, labels, :report)
    end

    if options[:response_size] && terminal == :stop do
      if bytes = bytes(conn, method, status) do
        VennacorMetrics.record(instance, :observe, @size, bytes, labels, :report)
      end
    end
  end

  defp outcome({:error, reason}, _conn, request), do: failure(reason, request)

  # Phoenix can send a pipeline error page before error_rendered, without a dispatch exception.
  defp outcome(
         :stop,
         %{
           assigns: %{kind: _, reason: reason, stack: _, status: status},
           status: status,
           private: %{phoenix_template: _}
         },
         request
       ),
       do: failure(reason, request)

  defp outcome(:stop, _conn, _request), do: "response"

  defp failure(%{__struct__: Plug.Conn.WrapperError, reason: reason}, request),
    do: failure(reason, request)

  defp failure(%{__struct__: Plug.Parsers.ParseError, exception: reason}, request),
    do: failure(reason, request)

  defp failure(%{__struct__: Phoenix.Router.NoRouteError}, _request), do: "response"
  defp failure(%{__struct__: Plug.TimeoutError}, _request), do: "timeout"

  defp failure(%{__struct__: Bandit.HTTPError, plug_status: :request_timeout}, _request),
    do: "timeout"

  defp failure(:timeout, _request), do: "timeout"
  defp failure({:timeout, _}, _request), do: "timeout"
  defp failure(_, %{plug: nil}), do: "pre_route_error"
  defp failure(_, _request), do: "error"

  defp bytes(_, method, status)
       when method == "HEAD" or status in 100..199 or status in [204, 205, 304], do: 0

  defp bytes(%{resp_body: body}, _, _) when not is_nil(body), do: IO.iodata_length(body)

  defp bytes(conn, _, _) do
    with [length] <- Plug.Conn.get_resp_header(conn, "content-length"),
         true <- Regex.match?(~r/\A[0-9]+\z/, length) do
      String.to_integer(length)
    else
      _ -> nil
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
