if Code.ensure_loaded?(Plug.Conn) do
  defmodule VennacorMetrics.Plug do
    @moduledoc """
    Serves the metrics of `VennacorMetrics` on one path.

        plug VennacorMetrics.Plug, path: "/metrics"
    """

    @behaviour Plug

    import Plug.Conn

    @doc "Takes `path`, which is `/metrics` by default."
    @spec init(keyword()) :: map()
    @impl true
    def init(options) do
      options = Keyword.validate!(options, path: "/metrics", instance: VennacorMetrics)
      %{path: String.split(options[:path], "/", trim: true), instance: options[:instance]}
    end

    @doc "Answers GET and HEAD on the path and passes on every other request."
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    @impl true
    def call(%{method: method, path_info: path} = conn, %{path: path, instance: instance})
        when method in ["GET", "HEAD"] do
      {status, text} =
        case VennacorMetrics.fetch_text(instance) do
          {:ok, text} -> {200, text}
          :error -> {503, ""}
        end

      conn
      |> put_private(:vennacor_metrics_scrape, true)
      |> put_resp_content_type("text/plain; version=0.0.4")
      |> send_resp(status, text)
      |> halt()
    end

    def call(conn, _options), do: conn
  end
end
