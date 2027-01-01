if Code.ensure_loaded?(Req.Request) do
  defmodule VennacorMetrics.Req do
    @moduledoc "Local metrics for calls made through request/2 on an attached Req client."

    alias VennacorMetrics.{Definition, Http}

    @duration "http_client_request_duration_seconds"
    @failures "http_client_connection_failures_total"
    @attempts "http_client_attempts_total"
    @retries "http_client_retries_total"

    def definitions do
      [
        Definition.histogram(@duration, "HTTP client request duration",
          labels: [:host, :method, :status]
        ),
        Definition.counter(@failures, "HTTP client connection failures",
          labels: [:host, :method]
        ),
        Definition.counter(@attempts, "HTTP client attempts",
          labels: [:host, :method, :operation, :outcome]
        ),
        Definition.counter(@retries, "HTTP client retries", labels: [:host, :method, :operation])
      ]
    end

    @doc "Configures this client. Attaching again replaces the previous settings."
    def attach(client, options) do
      config =
        Keyword.validate!(options,
          hosts: [],
          operations: [],
          operation: nil,
          rate_limited?: nil,
          instance: VennacorMetrics
        )
        |> Map.new()

      unless is_list(config.hosts) and Enum.all?(config.hosts, &is_binary/1) and
               is_list(config.operations) and Enum.all?(config.operations, &is_binary/1) and
               (is_nil(config.operation) or is_function(config.operation, 1)) and
               (is_nil(config.rate_limited?) or is_function(config.rate_limited?, 1)) and
               is_atom(config.instance) do
        raise ArgumentError, "invalid Req metrics settings"
      end

      Req.Request.put_private(client, __MODULE__, %{
        config
        | hosts: Enum.map(config.hosts, &String.downcase/1)
      })
    end

    @doc "Like Req.request/2, measuring the entire call and each transport attempt."
    def request(client, options \\ []) do
      start = System.monotonic_time()
      request = Req.new(client, options)
      config = Map.fetch!(client.private, __MODULE__)
      ref = make_ref()

      request =
        request
        |> Req.Request.prepend_request_steps(
          vennacor_metrics_reset: fn req ->
            if state = Process.get(ref), do: Process.put(ref, %{state | result: nil})
            req
          end
        )
        |> Req.Request.append_request_steps(
          vennacor_metrics: fn req ->
            req = Req.Request.put_private(req, __MODULE__, {ref, config, req.adapter})
            %{req | adapter: __MODULE__}
          end
        )

      try do
        {_, final} = result = Req.request(request)

        if outcome = logical(final) do
          finish(Process.delete(ref), config, start, outcome)
        end

        result
      after
        if state = Process.delete(ref), do: finish(state, config, start, state.result)
      end
    end

    @doc false
    def run(request) do
      {ref, config, adapter} = request.private[__MODULE__]
      request = Req.Request.put_private(%{request | adapter: adapter}, __MODULE__, config)
      labels = destination(request, config)
      retries = Req.Request.get_private(request, :req_retry_count, 0)

      state =
        Process.get(ref) ||
          %{
            original: labels,
            operation: operation(config, request),
            retries: retries,
            result: nil
          }

      if retries > state.retries do
        record(config, :inc, @retries, 1, state.original ++ [operation: state.operation])
      end

      {next, result} =
        if is_function(adapter, 1), do: adapter.(request), else: adapter.run(request)

      Process.put(ref, %{state | retries: retries, result: logical(result)})

      record(
        config,
        :inc,
        @attempts,
        1,
        labels ++ [operation: state.operation, outcome: outcome(result, config)]
      )

      {next, result}
    end

    defp logical(%Req.Response{status: status}), do: status
    defp logical(%Req.TransportError{}), do: :failure
    defp logical(%Req.HTTPError{}), do: :failure
    defp logical(_), do: nil

    defp finish(nil, _, _, _), do: :ok

    defp finish(state, config, start, status) when is_integer(status) do
      record(
        config,
        :observe,
        @duration,
        VennacorMetrics.seconds_since(start),
        state.original ++ [status: status]
      )
    end

    defp finish(state, config, _, :failure) do
      record(config, :inc, @failures, 1, state.original)
    end

    defp finish(_, _, _, _), do: :ok

    defp destination(request, config) do
      host = String.downcase(request.url.host || "")

      [
        host: allowed(host, config.hosts),
        method: Http.method(String.upcase(to_string(request.method)))
      ]
    end

    defp operation(%{operation: nil}, _), do: ""

    defp operation(config, request),
      do: allowed(classify(config.operation, request), config.operations)

    defp allowed(value, values), do: if(value in values, do: value, else: "other")

    defp outcome(%Req.Response{status: 429}, _), do: "rate_limited"

    defp outcome(%Req.Response{status: 403} = response, config) do
      if classify(config.rate_limited?, response) == true, do: "rate_limited", else: "403"
    end

    defp outcome(%Req.Response{status: status}, _), do: status

    defp outcome(%{reason: reason}, _) when reason in [:timeout, :request_timeout, :etimedout],
      do: "timeout"

    defp outcome(_, _), do: "transport_error"

    defp classify(nil, _), do: nil

    defp classify(fun, value) do
      fun.(value)
    catch
      _, _ -> nil
    end

    defp record(config, operation, name, value, labels) do
      VennacorMetrics.record(config.instance, operation, name, value, labels, :report)
    end
  end
end
