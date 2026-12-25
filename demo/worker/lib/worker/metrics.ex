defmodule Worker.Metrics do
  import VennacorMetrics.Definition

  def settings(redis_url) do
    [
      vm_metrics: true,
      shared: [
        url: redis_url,
        prefix: "metrics:",
        namespace: "shop",
        default_labels: [environment: "demo"]
      ],
      metrics: [
        counter(:jobs_total, "Jobs", labels: [:queue, :result], shared: true),
        histogram(:job_seconds, "Time to do a job",
          labels: [:queue],
          buckets: [0.01, 0.1, 1],
          shared: true
        ),
        gauge(:worker_busy, "Whether a job is running"),
        histogram(:worker_mail_seconds, "Time to send a mail", labels: [:provider])
      ]
    ]
  end
end
