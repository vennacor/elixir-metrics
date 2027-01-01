defmodule VennacorMetrics.Browser do
  @moduledoc false

  import VennacorMetrics.Definition

  @long [0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300, 900]

  def definitions do
    [
      histogram(:browser_ready_seconds, "Navigation to ready render",
        labels: [:page],
        buckets: @long
      ),
      histogram(:browser_recovery_seconds, "Disconnect to ready render",
        labels: [:page],
        buckets: @long
      ),
      counter(:browser_events_total, "Browser events", labels: [:page, :event]),
      counter(:browser_transport_attempts_total, "Completed browser transport attempts",
        labels: [:page, :kind, :outcome]
      )
    ]
  end
end

if Code.ensure_loaded?(Plug.Conn) do
  defmodule VennacorMetrics.BrowserPlug do
    @moduledoc """
    Mount as a POST route after session, authentication, consent and CSRF checks.
    Set `:browser` on VennacorMetrics to the allowed page names.
    """
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(options), do: Keyword.validate!(options, instance: VennacorMetrics)[:instance]

    @impl true
    def call(%{method: "POST"} = conn, instance) do
      case read_body(conn, length: 128, read_length: 128) do
        {:ok, body, conn} when byte_size(body) <= 128 ->
          reply(conn, report(instance, :binary.split(body, "\n", [:global])))

        {tag, _, conn} when tag in [:more, :ok] ->
          reply(conn, 413)

        {:error, _} ->
          reply(conn, 400)
      end
    end

    def call(conn, _), do: reply(conn, 405)

    defp reply(conn, status), do: conn |> send_resp(status, "") |> halt()

    defp report(instance, [page | fields]) do
      with %{browser: pages, metrics: metrics} = config when pages != [] <-
             VennacorMetrics.Instance.config(instance),
           true <- page in pages,
           {name, operation, value, labels} <- sample(fields) do
        VennacorMetrics.record_metric(
          config,
          Map.fetch!(metrics, name),
          operation,
          value,
          [page: page] ++ labels,
          :report
        )

        204
      else
        nil -> 503
        %{browser: []} -> 404
        _ -> 400
      end
    end

    defp sample([event]) when event in ["disconnect", "first_failure", "abandoned"],
      do: {"browser_events_total", :inc, 1, [event: event]}

    defp sample([kind, outcome])
         when kind in ["join", "reconnect"] and outcome in ["success", "failure"],
         do: {"browser_transport_attempts_total", :inc, 1, [kind: kind, outcome: outcome]}

    defp sample([timer, duration]) when timer in ["ready", "recovery"] do
      case Integer.parse(duration) do
        {ms, ""} when ms in 0..900_000 -> {"browser_#{timer}_seconds", :observe, ms / 1000, []}
        _ -> :invalid
      end
    end

    defp sample(_), do: :invalid
  end
end
