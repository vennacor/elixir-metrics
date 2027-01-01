defmodule VennacorMetrics.LiveViewApp do
  defmodule View do
    use Phoenix.LiveView
    use VennacorMetrics.LiveView
    use VennacorMetrics.LiveView

    def mount(_params, _session, socket) do
      report(:mount, socket)
      {:ok, assign(socket, :count, 0)}
    end

    def handle_params(_params, _uri, socket) do
      report(:handle_params, socket)
      {:noreply, socket}
    end

    def handle_event("add", _params, socket) do
      report(:handle_event, socket)
      {:noreply, assign(socket, :count, socket.assigns.count + 1)}
    end

    def handle_event("outer", params, socket) do
      try do
        handle_event("fail", params, socket)
      rescue
        RuntimeError -> {:noreply, socket}
      end
    end

    def handle_event("fail", _params, _socket), do: raise("failure")
    def handle_event(_, _params, socket), do: {:noreply, socket}

    defp value(:fail), do: raise("deferred failure")
    defp value(value), do: value

    defp report(callback, socket) do
      :telemetry.execute([:test, :live_view, :callback], %{}, %{
        callback: callback,
        phase: if(socket.transport_pid, do: :connected, else: :disconnected)
      })
    end

    def render(assigns) do
      report(:render, assigns.socket)

      ~H"""
      <div id="count">{value(@count)}</div>
      """
    end
  end

  defmodule Router do
    use Phoenix.Router
    import Phoenix.LiveView.Router

    pipeline :browser do
      plug(:fetch_session)
      plug(:put_root_layout, false)
    end

    scope "/" do
      pipe_through(:browser)
      live("/", View)
    end
  end

  defmodule ErrorHTML do
    def render(_, assigns), do: inspect(assigns)
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :vennacor_metrics
    socket("/live", Phoenix.LiveView.Socket)
    plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
    plug(Plug.Session, store: :cookie, key: "_test", signing_salt: "saltsalt")
    plug(Router)
  end
end
