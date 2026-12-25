import Telemetry.Metrics

buckets = [10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000]

request_tags = fn %{conn: conn} = metadata ->
  %{route: metadata[:route], status: conn.status}
end

joined_tags = fn %{result: result, socket: socket} ->
  %{channel: inspect(socket.channel), result: result}
end

request = [
  event_name: [:phoenix, :router_dispatch, :stop],
  tags: [:route, :status],
  tag_values: request_tags
]

search =
  for leg <- [:lexical, :vector, :total] do
    distribution("pevren.search.#{leg}.duration.milliseconds",
      event_name: [:pevren, :search, :retrieve],
      measurement: leg,
      reporter_options: [buckets: buckets]
    )
  end

ai =
  for kind <- [:chat, :embedding, :rerank] do
    [
      distribution("pevren.ai.#{kind}.duration.milliseconds",
        event_name: [:pevren, :ai, kind, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:provider_type],
        reporter_options: [buckets: buckets]
      ),
      counter("pevren.ai.#{kind}.error.count",
        event_name: [:pevren, :ai, kind, :exception],
        tags: [:provider_type, :error_reason]
      )
    ]
  end

definitions =
  [
    distribution(
      "pevren.http.request.duration.milliseconds",
      request ++
        [
          measurement: :duration,
          unit: {:native, :millisecond},
          reporter_options: [buckets: buckets]
        ]
    ),
    counter("pevren.http.request.count", request),
    counter("pevren.channel.join.count",
      event_name: [:phoenix, :channel_joined],
      tags: [:channel, :result],
      tag_values: joined_tags
    ),
    counter("pevren.channel.leave.count",
      event_name: [:pevren, :channel, :left],
      tags: [:channel]
    ),
    last_value("pevren.channel.open.count",
      event_name: [:pevren, :channels],
      measurement: :open
    ),
    last_value("pevren.collaboration.session.count",
      event_name: [:pevren, :collaboration],
      measurement: :sessions
    ),
    last_value("pevren.oban.queue.depth",
      event_name: [:pevren, :oban, :queue],
      measurement: :depth,
      tags: [:queue]
    ),
    last_value("pevren.oban.queue.oldest_age.seconds",
      event_name: [:pevren, :oban, :queue],
      measurement: :oldest_age,
      tags: [:queue]
    ),
    last_value("pevren.events.outbox.size.bytes",
      event_name: [:pevren, :events, :outbox],
      measurement: :bytes
    ),
    last_value("pevren.events.outbox.pending.count",
      event_name: [:pevren, :events, :outbox],
      measurement: :pending
    ),
    last_value("pevren.events.outbox.oldest_pending_age.seconds",
      event_name: [:pevren, :events, :outbox],
      measurement: :oldest_pending_age
    )
  ] ++
    search ++
    List.flatten(ai) ++
    [
      sum("pevren.ai.chat.prompt_tokens.total",
        event_name: [:pevren, :ai, :chat, :stop],
        measurement: :prompt_tokens,
        tags: [:provider_type]
      ),
      sum("pevren.ai.chat.completion_tokens.total",
        event_name: [:pevren, :ai, :chat, :stop],
        measurement: :completion_tokens,
        tags: [:provider_type]
      ),
      last_value("pevren.search.embedding_backlog.count",
        event_name: [:pevren, :search, :embedding_backlog],
        measurement: :chunks
      ),
      last_value("pevren.source.last_success_age.seconds",
        event_name: [:pevren, :source, :sync_health],
        measurement: :last_success_age,
        tags: [:source_id, :connector_type]
      ),
      last_value("pevren.source.consecutive_failures.count",
        event_name: [:pevren, :source, :sync_health],
        measurement: :consecutive_failures,
        tags: [:source_id, :connector_type]
      ),
      counter("pevren.agents.run.count",
        event_name: [:pevren, :agents, :run, :stop],
        tags: [:status]
      ),
      distribution("pevren.agents.run.duration.milliseconds",
        event_name: [:pevren, :agents, :run, :stop],
        measurement: :duration,
        tags: [:status],
        reporter_options: [buckets: buckets ++ [30_000, 60_000, 300_000, 600_000]]
      ),
      distribution("pevren.agents.run.tool_calls",
        event_name: [:pevren, :agents, :run, :stop],
        measurement: :tool_calls,
        reporter_options: [buckets: [0, 1, 2, 5, 10, 25, 50, 100]]
      )
    ]

native = &System.convert_time_unit(&1, :millisecond, :native)

events =
  [
    {[:phoenix, :router_dispatch, :stop], %{duration: native.(120)},
     %{route: "/pages/:id", conn: %{status: 200}}},
    {[:phoenix, :router_dispatch, :stop], %{duration: native.(7)},
     %{route: "/pages/:id", conn: %{status: 404}}},
    {[:phoenix, :channel_joined], %{duration: 1},
     %{result: :ok, socket: %{channel: Page.Channel}}},
    {[:pevren, :channel, :left], %{}, %{channel: "Page.Channel"}},
    {[:pevren, :channels], %{open: 3}, %{}},
    {[:pevren, :collaboration], %{sessions: 2}, %{}},
    {[:pevren, :oban, :queue], %{depth: 4, oldest_age: 60}, %{queue: :default}},
    {[:pevren, :events, :outbox], %{bytes: 8192, pending: 1, oldest_pending_age: 5}, %{}},
    {[:pevren, :search, :retrieve], %{lexical: 12, vector: 30, total: 45}, %{}},
    {[:pevren, :search, :retrieve], %{lexical: 8, total: 11}, %{}},
    {[:pevren, :search, :embedding_backlog], %{chunks: 17}, %{}},
    {[:pevren, :source, :sync_health], %{last_success_age: 90, consecutive_failures: 0},
     %{source_id: "source-1", connector_type: :git}},
    {[:pevren, :agents, :run, :stop], %{duration: 45_000, tool_calls: 6}, %{status: "done"}},
    {[:pevren, :ai, :chat, :stop],
     %{duration: native.(800), prompt_tokens: 100, completion_tokens: 20},
     %{provider_type: "local"}}
  ] ++
    for kind <- [:embedding, :rerank] do
      {[:pevren, :ai, kind, :stop], %{duration: native.(40)}, %{provider_type: "local"}}
    end ++
    for kind <- [:chat, :embedding, :rerank] do
      {[:pevren, :ai, kind, :exception], %{duration: native.(1)},
       %{provider_type: "local", error_reason: :timeout}}
    end

{definitions, events}
