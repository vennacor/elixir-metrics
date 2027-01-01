defmodule VennacorMetrics.Listener do
  @moduledoc false
  use GenServer
  require Logger

  alias VennacorMetrics.Plug, as: Scrape

  @compile {:no_warn_undefined, [Bandit, Plug.Conn, Scrape, ThousandIsland]}

  @type status :: :disabled | {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, atom()}

  def start_link(config) do
    %{instance: instance, listener: options} = config.()
    name = name(instance)

    if previous = Process.whereis(name) do
      monitor = Process.monitor(previous)

      receive do
        {:DOWN, ^monitor, :process, ^previous, _} -> :ok
      end
    end

    GenServer.start_link(__MODULE__, {instance, options}, name: name)
  end

  def call(instance, request) do
    GenServer.call(name(instance), request, :infinity)
  catch
    :exit, {reason, _} when reason in [:noproc, :shutdown, :normal, :killed] -> :disabled
  end

  @impl true
  def init({instance, options}) do
    Process.flag(:trap_exit, true)
    {:ok, {instance, options, open(instance, options)}}
  end

  @impl true
  def handle_call(:status, _from, {_, _, server} = state), do: {:reply, status(server), state}

  def handle_call(:restart, _from, {instance, options, server}) do
    stop(server)
    server = open(instance, options)
    {:reply, status(server), {instance, options, server}}
  end

  @impl true
  def handle_info({:EXIT, pid, _}, {instance, options, {:ok, pid}}),
    do: {:noreply, {instance, options, failed(instance, :server_stopped)}}

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(_, {_, _, server}), do: stop(server)

  defp status({:ok, pid}) do
    case ThousandIsland.listener_info(pid) do
      {:ok, _} = bound -> bound
      :error -> {:error, :server_unavailable}
    end
  catch
    :exit, _ -> {:error, :server_unavailable}
  end

  defp status({:error, _} = failure), do: failure

  defp name(instance), do: Module.concat(instance, MetricsListener)

  defp stop({:error, _}), do: :ok

  defp stop({:ok, pid}) do
    Supervisor.stop(pid)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown, :killed] -> :ok
  end

  defp open(instance, options) do
    with {:ok, {address, port, path}} <- check(options),
         :ok <- dependencies(),
         {:ok, _} = server <- start_server(instance, address, port, path) do
      case status(server) do
        {:ok, {^address, _}} ->
          server

        _ ->
          stop(server)
          failed(instance, :bind_failed)
      end
    else
      {:error, reason} -> failed(instance, reason)
    end
  end

  defp failed(instance, reason) do
    message =
      if reason == :missing_dependencies,
        do: "add the optional :bandit and :plug dependencies and recompile :vennacor_metrics",
        else: Atom.to_string(reason)

    Logger.warning("Metrics listener for #{inspect(instance)} could not serve: #{message}")
    {:error, reason}
  end

  defp dependencies do
    if Code.ensure_loaded?(Bandit) and Code.ensure_loaded?(Scrape),
      do: :ok,
      else: {:error, :missing_dependencies}
  end

  defp check(options) do
    with true <- Keyword.keyword?(options),
         {:ok, options} <- Keyword.validate(options, [:ip, :port, path: "/metrics"]),
         address = options[:ip],
         true <- private_address?(address),
         port when is_integer(port) and port in 0..65_535 <- options[:port],
         "/" <> _ = path <- options[:path] do
      {:ok, {address, port, path}}
    else
      _ -> {:error, :invalid_options}
    end
  end

  @doc false
  def private_address?(address) do
    case address do
      {127, _, _, _} -> :inet.is_ipv4_address(address)
      {10, _, _, _} -> :inet.is_ipv4_address(address)
      {172, b, _, _} when b in 16..31 -> :inet.is_ipv4_address(address)
      {192, 168, _, _} -> :inet.is_ipv4_address(address)
      {0, 0, 0, 0, 0, 0, 0, 1} -> true
      {a, _, _, _, _, _, _, _} when a in 0xFC00..0xFDFF -> :inet.is_ipv6_address(address)
      _ -> false
    end
  end

  defp start_server(instance, address, port, path) do
    options = Scrape.init(instance: instance, path: path)

    case Bandit.start_link(
           plug: {&serve/2, options},
           ip: address,
           port: port,
           startup_log: false,
           thousand_island_options: [shutdown_timeout: 1_000]
         ) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}} ->
        {:error, :eaddrinuse}

      {:error, _} ->
        {:error, :bind_failed}
    end
  end

  defp serve(conn, options) do
    case Scrape.call(conn, options) do
      %{halted: true} = conn -> conn
      conn -> Plug.Conn.send_resp(conn, 404, "")
    end
  end
end
