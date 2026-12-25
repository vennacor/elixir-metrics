defmodule Worker.Web do
  use Plug.Builder

  plug(VennacorMetrics.Plug, path: "/metrics")
  plug(:not_found)

  defp not_found(conn, _options), do: send_resp(conn, 404, "")
end
