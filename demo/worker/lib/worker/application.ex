defmodule Worker.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {VennacorMetrics, Worker.Metrics.settings(System.fetch_env!("REDIS_URL"))},
      {Redix, {System.fetch_env!("QUEUE_URL"), name: Worker.Queue}},
      {Bandit, plug: Worker.Web, port: 9100, thousand_island_options: [shutdown_timeout: 1000]},
      Worker.Jobs
    ]

    Supervisor.start_link(children, strategy: :one_for_one)
  end
end
