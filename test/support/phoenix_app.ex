defmodule VennacorMetrics.PhoenixApp do
  @moduledoc "A Phoenix app that ends requests in every way, and tells its test when one is over."

  defmodule Refused do
    defexception [:status, message: "secret"]

    defimpl Plug.Exception do
      def status(error), do: error.status
      def actions(_error), do: []
    end
  end

  defmodule DatabaseFixture do
    def query(conn, marker) do
      if repo = conn.private.phoenix_endpoint.config(:database_repo) do
        Ecto.Adapters.SQL.query!(repo, "SELECT 1", [],
          log: false,
          telemetry_options: [database_marker: marker]
        )
      end
    end
  end

  defmodule Controller do
    alias VennacorMetrics.PhoenixApp.DatabaseFixture
    use Phoenix.Controller, formats: [:json]

    def ok(conn, _params), do: text(conn, "ok")

    def database(conn, _params) do
      DatabaseFixture.query(conn, :before)
      conn = text(conn, "ok")
      DatabaseFixture.query(conn, :after)
      conn
    end

    def database_late(conn, params) do
      database(conn, params)
      raise "proof"
    end

    def error(_conn, _params), do: raise("secret")
    def bad_request(_conn, _params), do: raise(Plug.BadRequestError)
    def exit(_conn, _params), do: exit("secret")

    def throw(_conn, _params), do: throw("secret")

    def late(conn, _params) do
      text(conn, "ok")
      raise "secret"
    end

    def chunked(conn, _params) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "first")
      announce(conn)
      await()
      {:ok, conn} = chunk(conn, "last")
      conn
    end

    def slow(conn, _params) do
      announce(conn)
      await()
      text(conn, "ok")
    end

    defp announce(conn), do: send(conn.private.phoenix_endpoint.config(:test), {:running, self()})

    defp await do
      receive do
        :go_on -> :ok
      after
        5000 -> raise "the test did not let the request go on"
      end
    end
  end

  defmodule Innermost do
    use Phoenix.Router
    get("/:id", Controller, :ok)
  end

  defmodule Inner do
    use Phoenix.Router
    get("/", Controller, :ok)
    get("/deep/:id", Controller, :ok)
    forward("/deeper", Innermost)
  end

  defmodule Text do
    def init(options), do: options
    def call(conn, _options), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  defmodule Router do
    use Phoenix.Router

    pipeline :closed do
      plug(:refuse)
    end

    get("/users/:id", Controller, :ok)
    put("/users/:id", Controller, :ok)
    get("/database", Controller, :database)
    get("/database-late", Controller, :database_late)
    get("/error", Controller, :error)
    get("/broken-page", Controller, :error)
    get("/bad-request", Controller, :bad_request)
    get("/throw", Controller, :throw)
    put("/put-throw", Controller, :throw)
    get("/exit", Controller, :exit)
    get("/late", Controller, :late)
    get("/chunked", Controller, :chunked)
    get("/slow", Controller, :slow)
    get("/health", Controller, :ok)
    get("/health/:id", Controller, :ok)
    match(:*, "/any", Controller, :ok)
    forward("/in", Inner)
    forward("/text", Text)

    scope "/closed-in" do
      pipe_through(:closed)
      forward("/", Inner)
    end

    scope "/closed" do
      pipe_through(:closed)
      get("/:id", Controller, :ok)
    end

    defp refuse(conn, _options), do: conn |> Plug.Conn.send_resp(403, "") |> Plug.Conn.halt()
  end

  defmodule ErrorJSON do
    def render(_template, %{conn: %{request_path: "/broken-page"}}), do: raise("secret")

    def render(template, %{conn: conn}) do
      VennacorMetrics.PhoenixApp.DatabaseFixture.query(conn, :error_page)
      %{error: template}
    end
  end

  defmodule Over do
    defmacro __before_compile__(_env) do
      quote do
        defoverridable call: 2

        def call(conn, options) do
          super(conn, options)
        after
          send(config(:test), {:over, self()})
        end
      end
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :vennacor_metrics
    @before_compile Over

    plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
    plug(:scrape)
    plug(:halt_early)
    plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Jason)
    plug(Plug.MethodOverride)
    plug(Plug.Head)
    plug(Router)

    defp scrape(conn, _options) do
      options = VennacorMetrics.Plug.init(path: "/metrics", instance: config(:metrics))
      VennacorMetrics.Plug.call(conn, options)
    end

    defp halt_early(%{request_path: "/halted"} = conn, _options),
      do: conn |> send_resp(401, "") |> halt()

    defp halt_early(%{request_path: "/database-halt"} = conn, _options) do
      VennacorMetrics.PhoenixApp.DatabaseFixture.query(conn, :before)
      conn |> send_resp(401, "") |> halt()
    end

    defp halt_early(%{request_path: "/forbidden"}, _options),
      do: raise(Refused, status: :forbidden)

    defp halt_early(%{request_path: "/no-status"}, _options), do: raise(Refused, status: nil)
    defp halt_early(conn, _options), do: conn
  end

  @spec options(module(), atom()) :: keyword()
  def options(adapter, metrics) do
    [
      adapter: adapter,
      http: [ip: {127, 0, 0, 1}, port: 0],
      server: true,
      render_errors: [formats: [json: ErrorJSON], layout: false],
      metrics: metrics,
      test: self()
    ]
  end
end
