defmodule VennacorMetrics.Instance do
  @moduledoc false
  use GenServer

  alias VennacorMetrics.Local

  @spec config(atom()) :: map() | nil
  def config(instance), do: :persistent_term.get({__MODULE__, instance}, nil)

  @spec start_link((-> map())) :: GenServer.on_start()
  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    %{instance: instance, registry: registry} = config = config.()
    Process.flag(:trap_exit, true)
    stop_previous(config(instance))
    cleanup(instance)

    metrics = local_metrics(config)
    collectors = if config.vm_metrics, do: Local.missing_vm_collectors(registry), else: []

    case Local.taken_name(registry, collectors, Enum.map(metrics, & &1.full_name)) do
      nil ->
        config = Map.merge(config, %{collectors: collectors, owner: self()})
        :persistent_term.put({__MODULE__, instance}, config)
        Local.register(registry, metrics, collectors)
        {:ok, instance}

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
  defp stop_previous(nil), do: :ok

  defp stop_previous(%{owner: owner}) do
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)

    receive do
      {:DOWN, ^monitor, _, _, _} -> :ok
    end
  end

  defp cleanup(instance) do
    if config = config(instance) do
      Local.deregister(config.registry, local_metrics(config), config.collectors)
      :persistent_term.erase({__MODULE__, instance})
    end

    :ok
  end

  defp local_metrics(config),
    do: for({_, %{shared: false} = metric} <- config.metrics, do: metric)
end
