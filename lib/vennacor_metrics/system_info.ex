defmodule VennacorMetrics.SystemInfo do
  @moduledoc false

  # No `@behaviour`: `prometheus` can put every module that has it in the default registry.
  @allocators "erlang_vm_allocators"

  def collect_mf(registry, callback) do
    :prometheus_vm_system_info_collector.collect_mf(registry, fn family ->
      if to_string(elem(family, 1)) != @allocators, do: callback.(family)
    end)

    :ok
  end

  def deregister_cleanup(_registry), do: :ok
end
