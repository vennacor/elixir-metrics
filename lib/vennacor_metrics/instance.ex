defmodule VennacorMetrics.Instance do
  @moduledoc false
  use GenServer

  alias VennacorMetrics.Diagnostics
  alias VennacorMetrics.Http
  alias VennacorMetrics.Jobs
  alias VennacorMetrics.Local
  alias VennacorMetrics.Shared.Buffer
  alias VennacorMetrics.Shared.Sender
  alias VennacorMetrics.Telemetry

  @spec config(atom()) :: map() | nil
  def config(instance), do: :persistent_term.get({__MODULE__, instance}, nil)

  @spec start_link((-> map())) :: GenServer.on_start()
  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    %{instance: instance, registry: registry} = config = config.()
    Process.flag(:trap_exit, true)
    if previous = config(instance), do: stop(previous.owner)

    for name <- [Sender.name(instance), Buffer.name(instance), Module.concat(instance, Redis)],
        process = Process.whereis(name),
        do: stop(process)

    cleanup(instance)

    metrics = local_metrics(config)
    collectors = if config.vm_metrics, do: Local.missing_vm_collectors(registry), else: []

    with nil <- Local.taken_name(registry, collectors, metrics ++ Map.values(config.collected)),
         table when table != :taken <- Diagnostics.register(config) do
      collectors = if table, do: [Diagnostics | collectors], else: collectors
      config = Map.merge(config, %{collectors: collectors, owner: self(), table: table})
      :persistent_term.put({__MODULE__, instance}, config)
      Local.register(registry, metrics, collectors)
      Telemetry.Definitions.attach(instance, config.telemetry)
      if config.http_requests, do: Http.attach(instance, config.http_requests)
      if config.jobs, do: Jobs.attach(instance)
      {:ok, instance}
    else
      :taken ->
        {:stop, "diagnostics already enabled in this registry"}

      name ->
        {:stop, "metric [#{name}] is already in the registry"}
    end
  end

  @impl true
  def terminate(_reason, instance) do
    owner = self()
    if match?(%{owner: ^owner}, config(instance)), do: cleanup(instance)
  end

  # After its supervisor was killed, a process can still be busy ending.
  defp stop(process) do
    monitor = Process.monitor(process)
    Process.exit(process, :kill)

    receive do
      {:DOWN, ^monitor, _, _, _} -> :ok
    end
  end

  defp cleanup(instance) do
    Telemetry.detach(instance)

    if config = config(instance) do
      Local.deregister(config.registry, local_metrics(config), config.collectors)
      :persistent_term.erase({__MODULE__, instance})
    end

    :ok
  end

  defp local_metrics(config),
    do: for({_, %{shared: false} = metric} <- config.metrics, do: metric)
end
