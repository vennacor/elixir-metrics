defmodule VennacorMetrics.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    VennacorMetrics.Report.create_table()
    VennacorMetrics.Fake.create_table()
    Supervisor.start_link([], strategy: :one_for_one)
  end
end
