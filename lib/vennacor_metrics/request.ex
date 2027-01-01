if Code.ensure_loaded?(Plug.Conn) do
  defmodule VennacorMetrics.Request do
    @moduledoc "Measures an explicitly wrapped Plug response."

    alias VennacorMetrics.{Ecto, Http, Instance, Telemetry}

    @doc "Measures the responder using a fixed route template, or `unmatched`."
    def measure(conn, options, responder) do
      start = System.monotonic_time()
      instance = Keyword.get(options, :instance, VennacorMetrics)
      config = Instance.config(instance)
      if is_nil(config), do: VennacorMetrics.not_running()
      clear(instance)
      Process.delete({Http, instance})

      if config && config.ecto do
        Ecto.open_request(instance, config.owner)
        Ecto.take(instance, :request)
      end

      if config && config.http_requests && !config[:endpoint] && conn.state in [:unset, :set] do
        ref = make_ref()
        Process.put({__MODULE__, instance}, ref)
        route = Keyword.get(options, :route, "unmatched")

        finish = fn current, status ->
          finish(instance, ref, config, conn, current, route, start, status)
          current
        end

        try do
          responder.(Plug.Conn.register_before_send(conn, &finish.(&1, fn -> &1.status end)))
        catch
          kind, reason ->
            stack = __STACKTRACE__
            current = if match?(%Plug.Conn.WrapperError{}, reason), do: reason.conn, else: conn
            finish.(current, fn -> status(kind, reason, stack) end)
            :erlang.raise(kind, reason, stack)
        end
      else
        responder.(conn)
      end
    end

    @doc false
    def clear(instance), do: Process.delete({__MODULE__, instance})

    defp finish(instance, ref, config, original, conn, route, start, status) do
      if Process.get({__MODULE__, instance}) == ref do
        clear(instance)

        try do
          unless Instance.config(instance) != config || conn.private[:vennacor_metrics_scrape] ||
                   original.request_path in config.http_requests.except do
            labels = [method: Http.method(original.method), route: route, status: status.()]

            VennacorMetrics.record(
              instance,
              :observe,
              "http_request_duration_seconds",
              VennacorMetrics.seconds_since(start),
              labels,
              :report
            )
          end
        catch
          _, _ -> Telemetry.lost(instance, "an HTTP request was not recorded", "callback")
        end
      end
    end

    defp status(:error, %Plug.Conn.WrapperError{} = error, _stack),
      do: status(error.kind, error.reason, error.stack)

    defp status(kind, reason, stack) do
      kind
      |> Exception.normalize(reason, stack)
      |> Plug.Exception.status()
      |> Plug.Conn.Status.code()
    end
  end
end
