defmodule VennacorMetrics.JobsTest do
  use ExUnit.Case

  import VennacorMetrics.Definition
  import VennacorMetrics.Testing

  alias VennacorMetrics.Instances
  alias VennacorMetrics.QueueSizes
  alias VennacorMetrics.Settings

  @moduletag :capture_log

  defp start_fake(options) do
    instance = Instances.start(options)
    fake(instance: instance)
    instance
  end

  defp send_event(event, state, job \\ %{}, queue_time \\ 0) do
    job = Map.merge(%{queue: "mail", worker: "Mailer.Job", attempt: 1, meta: %{}}, job)
    second = System.convert_time_unit(1, :second, :native)
    measurements = %{duration: 2 * second, queue_time: queue_time * second}
    metadata = %{conf: %{name: Oban}, job: job, state: state}
    :telemetry.execute([:oban, :job, event], measurements, metadata)
  end

  test "defines the metrics of the standard" do
    instance = Instances.start(jobs: true, queue_sizes: [queues: [:mail]], namespace: "app")
    metrics = VennacorMetrics.Instance.config(instance).metrics

    assert metrics |> Map.values() |> Enum.map(&{&1.kind, &1.full_name, &1.labels, &1.buckets}) ==
             [
               {:histogram, "app_queue_job_duration_seconds",
                ["connection", "queue", "job_class", "status"],
                [0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300, 900]},
               {:histogram, "app_queue_job_wait_seconds", ["connection", "queue", "job_class"],
                [0, 1, 5, 10, 30, 60, 300, 900, 3600]},
               {:gauge, "app_queue_oldest_pending_job_age_seconds", ["connection", "queue"], nil},
               {:gauge, "app_queue_size", ["connection", "queue", "state"], nil}
             ]
  end

  test "measures jobs and queue sizes only where they are asked for" do
    names = fn options ->
      {:ok, config} = Settings.check(options, :jobs_test)
      Map.keys(config.metrics)
    end

    assert names.([]) == []
    assert names.(jobs: false) == []
    assert names.(jobs: true) == ["queue_job_duration_seconds", "queue_job_wait_seconds"]

    assert names.(queue_sizes: [queues: ["mail"]]) ==
             ["queue_oldest_pending_job_age_seconds", "queue_size"]

    instance = start_fake(metrics: [counter(:a, "")])
    send_event(:stop, :success)
    assert_nothing_recorded(instance: instance)
  end

  test "records the seconds and the state of a job" do
    for {event, state, status} <- [
          {:stop, :success, "processed"},
          {:stop, :snoozed, "released"},
          {:stop, :discard, "failed"},
          {:stop, :cancelled, "failed"},
          {:stop, :new, "processed"},
          {:exception, :failure, "released"},
          {:exception, :discard, "failed"},
          {:exception, :new, "failed"}
        ] do
      instance = Instances.start(jobs: true)
      send_event(event, state)

      labels = ~s(connection="oban",queue="mail",job_class="Mailer.Job",status="#{status}")
      text = VennacorMetrics.render(instance)
      assert text =~ ~s(queue_job_duration_seconds_sum{#{labels}} 2.0\n)
      assert text =~ ~s(queue_job_duration_seconds_count{#{labels}} 1\n)
    end
  end

  test "records the wait of a first attempt only" do
    for {job, waits} <- [
          {%{}, 1},
          {%{meta: %{"snoozed" => 0}}, 1},
          {%{meta: %{"snoozed" => 1}}, 0},
          {%{attempt: 2}, 0}
        ] do
      instance = start_fake(jobs: true)
      send_event(:stop, :success, job)
      assert_observed(:queue_job_wait_seconds, times: waits, instance: instance)
      assert_observed(:queue_job_duration_seconds, times: 1, instance: instance)
    end
  end

  test "counts a wait below zero as 0" do
    instance = Instances.start(jobs: true)
    send_event(:stop, :success, %{}, -5)
    send_event(:stop, :success, %{}, 7)
    text = VennacorMetrics.render(instance)
    labels = ~s(connection="oban",queue="mail",job_class="Mailer.Job")
    assert text =~ ~r/queue_job_wait_seconds_sum\{#{labels}\} 7(\.0)?\n/
    assert text =~ ~s(queue_job_wait_seconds_bucket{#{labels},le="0"} 1\n)
  end

  test "reports an event that it cannot read, without its content" do
    Instances.start(jobs: true, mistakes: :raise)

    assert ["a job was not recorded"] =
             Instances.logged(fn ->
               :telemetry.execute([:oban, :job, :stop], %{}, %{job: "secret"})
             end)
  end

  test "stops listening when the library stops" do
    instance = Instances.start(jobs: true)
    stop_supervised!(instance)
    assert Instances.logged(fn -> send_event(:stop, :success) end) == []
  end

  test "diagnostics require room for complete queue snapshots across all connections" do
    options = [
      diagnostics: true,
      queue_sizes: [[queues: [:mail, :mail]], [oban: MyApp.Oban, queues: [:mail]]]
    ]

    for {metric, cap} <- [
          queue_size: 5,
          queue_oldest_pending_job_age_seconds: 1,
          metrics_collect_failures_total: 1,
          metrics_collect_last_success_timestamp_seconds: 1,
          queue_backlog_sample_up: 1,
          metrics_dropped_writes_total: 1
        ] do
      assert {:error, _} =
               Settings.check([local_limits: [{metric, [max_series: cap]}]] ++ options, :bad_cap)
    end
  end

  test "a global fake keeps missing Oban out of live diagnostics" do
    instance =
      Instances.start(diagnostics: true, queue_sizes: [oban: Missing.Oban, queues: [:mail]])

    before = VennacorMetrics.render(instance)
    fake(instance: instance, global: true)
    [setting] = VennacorMetrics.Instance.config(instance).queue_sizes
    QueueSizes.measure(instance, setting)
    assert VennacorMetrics.render(instance) == before
  end

  test "measures queue sizes everywhere but in the app's tests" do
    settings = [queues: [:mail, "mail", :sms]]
    instance = Instances.start(queue_sizes: settings)
    assert [{VennacorMetrics.Instance, _, _, _}] = Supervisor.which_children(instance)

    on_exit(fn -> Mix.env(:test) end)
    Mix.env(:prod)
    assert {:ok, config} = Settings.check([queue_sizes: settings], :jobs_test)
    assert [%{oban: Oban, queues: ["mail", "sms"], run: true}] = config.queue_sizes
  end

  test "measures queue sizes after one second, and then every 15 seconds" do
    config = %{instance: :jobs_test, queue_sizes: [], shared: "secret"}
    assert {:ok, state, 1000} = QueueSizes.init(fn -> config end)
    refute inspect(state) =~ "secret"
    assert {:noreply, ^state, 15_000} = QueueSizes.handle_info(:timeout, state)
    assert QueueSizes.child_spec(fn -> config end).shutdown == :brutal_kill
  end
end

defmodule VennacorMetrics.JobsPostgresTest do
  use ExUnit.Case

  alias VennacorMetrics.Instances
  alias VennacorMetrics.ObanApp
  alias VennacorMetrics.QueueSizes

  @moduletag :postgres
  @moduletag :capture_log

  @prefix "metrics-test"
  @other_prefix "metrics_test_other"
  @old_prefix "metrics_test_old"
  @failed "the sizes of the queues were not measured"

  setup_all do
    repo = ObanApp.start_repo(:metrics_test_repo)
    ObanApp.migrate(repo, @prefix)
    ObanApp.migrate(repo, @other_prefix)
    %{repo: repo}
  end

  setup %{repo: repo} do
    for prefix <- [@prefix, @other_prefix],
        do: ObanApp.sql(repo, ~s(TRUNCATE "#{prefix}".oban_jobs))

    :ok
  end

  defp eventually(check, tries \\ 500) do
    cond do
      result = check.() -> result
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end

  defp lines(instance, name) do
    for line <- instance |> VennacorMetrics.render() |> String.split("\n"),
        String.starts_with?(line, name <> "{"),
        do: String.replace_prefix(line, name, "")
  end

  defp work(oban, action, options \\ []) do
    {:ok, job} = Oban.insert(oban, ObanApp.Worker.new(%{do: action}, [queue: :mail] ++ options))
    job
  end

  defp statuses(instance, connection) do
    start =
      ~s({connection="#{connection}",queue="mail",job_class="VennacorMetrics.ObanApp.Worker",status=)

    for line <- lines(instance, "queue_job_duration_seconds_count"),
        String.starts_with?(line, start),
        do: String.replace_prefix(line, start, "")
  end

  defp waits(instance, suffix \\ "count") do
    for line <- lines(instance, "queue_job_wait_seconds_#{suffix}"),
        do: line |> String.split(" ") |> List.last() |> Float.parse() |> elem(0)
  end

  defp start_sizes(settings) do
    settings =
      if Keyword.keyword?(settings),
        do: [run: true] ++ settings,
        else: Enum.map(settings, &([run: true] ++ &1))

    Instances.start(mistakes: :report, queue_sizes: settings)
  end

  defp sizes_process(instance) do
    {_, process, _, _} = List.keyfind(Supervisor.which_children(instance), QueueSizes, 0)
    process
  end

  defp measure(instance) do
    process = sizes_process(instance)
    send(process, :timeout)
    :sys.get_state(process)
  end

  defp sizes(instance) do
    for line <- lines(instance, "queue_size"), into: %{} do
      [_, connection, queue, state, size] =
        Regex.run(~r/^{connection="(.*)",queue="(.*)",state="(.*)"} (\d+)$/, line)

      {{connection, queue, state}, String.to_integer(size)}
    end
  end

  defp ages(instance) do
    for line <- lines(instance, "queue_oldest_pending_job_age_seconds"), into: %{} do
      [_, queue, age] = Regex.run(~r/queue="(.*)"} (.*)$/, line)
      {queue, age |> Float.parse() |> elem(0)}
    end
  end

  for {action, attempts, status} <- [
        {"succeed", 2, "processed"},
        {"return an error", 2, "released"},
        {"return an error", 1, "failed"},
        {"raise", 2, "released"},
        {"raise", 1, "failed"},
        {"exit", 2, "released"},
        {"exit", 1, "failed"},
        {"be killed", 2, "released"},
        {"be killed", 1, "failed"},
        {"time out", 2, "released"},
        {"time out", 1, "failed"},
        {"discard", 2, "failed"},
        {"cancel", 2, "failed"}
      ] do
    test "a job that can start #{attempts} times: #{action}", %{repo: repo} do
      instance = Instances.start(jobs: true)
      oban = ObanApp.start_oban(repo, prefix: @prefix, queues: [mail: 1])
      work(oban, unquote(action), max_attempts: unquote(attempts))

      eventually(fn ->
        {statuses(instance, inspect(oban)), waits(instance)} ==
          {[~s("#{unquote(status)}"} 1)], [1.0]}
      end)
    end
  end

  test "a snoozed job waits once", %{repo: repo} do
    instance = Instances.start(jobs: true)
    oban = ObanApp.start_oban(repo, prefix: @prefix, queues: [mail: 1])
    work(oban, "snooze")

    eventually(fn ->
      Enum.sort(statuses(instance, inspect(oban))) == [~s("processed"} 1), ~s("released"} 1)]
    end)

    assert waits(instance) == [1.0]
  end

  test "a job that is tried again waits once", %{repo: repo} do
    instance = Instances.start(jobs: true)
    oban = ObanApp.start_oban(repo, prefix: @prefix, queues: [mail: 1])
    work(oban, "fail once")

    eventually(fn ->
      Enum.sort(statuses(instance, inspect(oban))) == [~s("processed"} 1), ~s("released"} 1)]
    end)

    assert waits(instance) == [1.0]
  end

  test "a delayed job waits from the end of its delay", %{repo: repo} do
    instance = Instances.start(jobs: true)
    now = DateTime.utc_now()
    oban = ObanApp.start_oban(repo, prefix: @prefix, queues: [mail: 1])

    work(oban, "succeed",
      inserted_at: DateTime.add(now, -3600),
      scheduled_at: DateTime.add(now, -100)
    )

    eventually(fn -> waits(instance) == [1.0] end)
    assert_in_delta hd(waits(instance, "sum")), 100, 10
  end

  test "names the instance of Oban", %{repo: repo} do
    instance = Instances.start(jobs: true)
    queues = [queues: [mail: 1]]
    ObanApp.start_oban(repo, [name: Oban, prefix: @prefix] ++ queues)
    ObanApp.start_oban(repo, [name: MyApp.Oban, prefix: @other_prefix] ++ queues)
    work(Oban, "succeed")
    work(MyApp.Oban, "discard")

    eventually(fn ->
      statuses(instance, "oban") == [~s("processed"} 1)] and
        statuses(instance, "MyApp.Oban") == [~s("failed"} 1)]
    end)
  end

  test "measures the sizes and ages of the named queues", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])

    for {state, seconds_ago} <- [
          {"available", 100},
          {"available", 500},
          {"scheduled", -900},
          {"scheduled", 900},
          {"retryable", -900},
          {"suspended", 900},
          {"executing", 900},
          {"completed", 900},
          {"discarded", 900},
          {"cancelled", 900}
        ],
        do: ObanApp.insert(repo, @prefix, "mail", state, seconds_ago)

    ObanApp.insert(repo, @prefix, "early", "available", -50)
    ObanApp.insert(repo, @prefix, "unnamed", "available", 100)

    instance = start_sizes(queues: [:mail, "early", :empty])
    measure(instance)

    assert sizes(instance) == %{
             {"oban", "mail", "pending"} => 2,
             {"oban", "mail", "delayed"} => 4,
             {"oban", "mail", "reserved"} => 1,
             {"oban", "early", "pending"} => 1,
             {"oban", "early", "delayed"} => 0,
             {"oban", "early", "reserved"} => 0,
             {"oban", "empty", "pending"} => 0,
             {"oban", "empty", "delayed"} => 0,
             {"oban", "empty", "reserved"} => 0
           }

    assert %{"mail" => age, "early" => +0.0, "empty" => +0.0} = ages(instance)
    assert_in_delta age, 500, 10

    ObanApp.sql(repo, ~s(TRUNCATE "#{@prefix}".oban_jobs))
    measure(instance)
    assert Enum.uniq(Map.values(sizes(instance))) == [0]
    assert Enum.uniq(Map.values(ages(instance))) == [0.0]
  end

  test "a rejected queue label discards only its connection's snapshot", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    ObanApp.start_oban(repo, name: MyApp.Oban, prefix: @other_prefix, queues: [])

    instance =
      Instances.start(
        diagnostics: true,
        queue_sizes: [[queues: [:sms]], [oban: MyApp.Oban, queues: [:mail]]],
        local_limits: [
          queue_size: [max_series: 6],
          queue_oldest_pending_job_age_seconds: [max_series: 2, allowed_values: [queue: [:mail]]]
        ]
      )

    [first, second] = VennacorMetrics.Instance.config(instance).queue_sizes
    assert :error = QueueSizes.measure(instance, first, fn -> 105 end)
    assert :ok = QueueSizes.measure(instance, second, fn -> 120 end)
    assert map_size(sizes(instance)) == 3
    assert sizes(instance)[{"MyApp.Oban", "mail", "pending"}] == 0

    assert lines(instance, "metrics_collect_last_success_timestamp_seconds") == [
             ~s({gauge="queue_sizes:MyApp.Oban"} 120)
           ]

    assert ~s({connection="oban",queue="sms"} 0) in lines(instance, "queue_backlog_sample_up")
    assert ~s({reason="invalid"} 1) in lines(instance, "metrics_dropped_writes_total")
    assert ~s({reason="partial_write"} 3) in lines(instance, "metrics_dropped_writes_total")
  end

  test "publishes complete snapshots independently on two targets", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    ObanApp.start_oban(repo, name: MyApp.Oban, prefix: @other_prefix, queues: [])

    options = [
      diagnostics: true,
      queue_sizes: [
        [queues: [:mail]],
        [oban: MyApp.Oban, queues: [:mail]],
        [oban: Missing.Oban, queues: [:mail]]
      ]
    ]

    one = Instances.start(options)
    two = Instances.start(options)

    sample = fn instance, time ->
      for setting <- VennacorMetrics.Instance.config(instance).queue_sizes do
        QueueSizes.measure(instance, setting, fn -> time end)
      end
    end

    up = "queue_backlog_sample_up"
    last = "metrics_collect_last_success_timestamp_seconds"
    failures = "metrics_collect_failures_total"
    assert lines(one, up) == []
    assert lines(one, last) == []
    assert sizes(one) == %{}
    for _ <- 1..3, do: ObanApp.insert(repo, @prefix, "mail", "available", 1)
    assert sample.(one, 105) == [:ok, :ok, :error]
    assert sizes(one)[{"oban", "mail", "pending"}] == 3
    assert ~s({connection="Missing.Oban",queue="mail"} 0) in lines(one, up)
    assert ~s({gauge="queue_sizes:Missing.Oban"} 1) in lines(one, failures)
    before = ages(one)
    ObanApp.sql(repo, ~s(ALTER TABLE "#{@prefix}".oban_jobs RENAME TO gone))

    try do
      assert sample.(one, 115) == [:error, :ok, :error]
    after
      ObanApp.sql(repo, ~s(ALTER TABLE "#{@prefix}".gone RENAME TO oban_jobs))
    end

    assert sizes(one)[{"oban", "mail", "pending"}] == 3
    assert ages(one) == before
    assert ~s({connection="oban",queue="mail"} 0) in lines(one, up)
    assert ~s({gauge="queue_sizes:oban"} 1) in lines(one, failures)

    assert Enum.sort(lines(one, last)) == [
             ~s({gauge="queue_sizes:MyApp.Oban"} 115),
             ~s({gauge="queue_sizes:oban"} 105)
           ]

    ObanApp.sql(repo, ~s(TRUNCATE "#{@prefix}".oban_jobs))
    assert sample.(two, 120) == [:ok, :ok, :error]
    assert sizes(two)[{"oban", "mail", "pending"}] == 0
    assert ~s({gauge="queue_sizes:oban"} 120) in lines(two, last)
    assert ~s({connection="oban",queue="mail"} 1) in lines(two, up)
    assert sizes(one)[{"oban", "mail", "pending"}] == 3
    assert sample.(one, 135) == [:ok, :ok, :error]
    assert ~s({gauge="queue_sizes:oban"} 135) in lines(one, last)
    assert ~s({connection="oban",queue="mail"} 1) in lines(one, up)
    assert sizes(one)[{"oban", "mail", "pending"}] == 0
    assert Enum.all?(lines(one, "metrics_dropped_writes_total"), &String.ends_with?(&1, " 0"))
  end

  test "measures by itself after a second", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    instance = start_sizes(queues: [:mail])
    assert sizes(instance) == %{}
    eventually(fn -> sizes(instance) != %{} end)
  end

  test "measures several instances, and skips one that does not run", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    ObanApp.start_oban(repo, name: MyApp.Oban, prefix: @other_prefix, queues: [])
    ObanApp.insert(repo, @prefix, "mail", "available", 1)
    for _ <- 1..2, do: ObanApp.insert(repo, @other_prefix, "mail", "available", 1)

    instance =
      start_sizes([
        [oban: Missing.Oban, queues: [:mail]],
        [queues: [:mail]],
        [oban: MyApp.Oban, queues: [:mail]]
      ])

    assert Instances.logged(fn -> measure(instance) end) == []
    pending = for {{oban, _, "pending"}, size} <- sizes(instance), do: {oban, size}
    assert Enum.sort(pending) == [{"MyApp.Oban", 2}, {"oban", 1}]

    ObanApp.insert(repo, @prefix, "mail", "available", 1)
    stop_supervised!(Oban)
    assert Instances.logged(fn -> measure(instance) end) == []
    assert sizes(instance)[{"oban", "mail", "pending"}] == 1

    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    measure(instance)
    assert sizes(instance)[{"oban", "mail", "pending"}] == 2
  end

  test "measures a database without Oban's newest migration", %{repo: repo} do
    ObanApp.migrate(repo, @old_prefix, ObanApp.OldMigration)
    ObanApp.start_oban(repo, name: Oban, prefix: @old_prefix, queues: [])
    ObanApp.insert(repo, @old_prefix, "mail", "retryable", -10)
    instance = start_sizes(queues: [:mail])
    assert Instances.logged(fn -> measure(instance) end) == []
    assert sizes(instance)[{"oban", "mail", "delayed"}] == 1
  end

  test "leaves out a state that it does not know", %{repo: repo} do
    ObanApp.migrate(repo, @old_prefix)

    ObanApp.sql(
      repo,
      ~s(ALTER TYPE "#{@old_prefix}".oban_job_state ADD VALUE 'new' BEFORE 'completed')
    )

    ObanApp.start_oban(repo, name: Oban, prefix: @old_prefix, queues: [])
    for state <- ["new", "available"], do: ObanApp.insert(repo, @old_prefix, "mail", state, 1)
    instance = start_sizes(queues: [:mail])
    assert Instances.logged(fn -> measure(instance) end) == []

    assert sizes(instance) == %{
             {"oban", "mail", "pending"} => 1,
             {"oban", "mail", "delayed"} => 0,
             {"oban", "mail", "reserved"} => 0
           }
  end

  test "measures without a prefix", %{repo: repo} do
    own = ObanApp.start_repo(:metrics_test_own_repo, search_path: @other_prefix)
    ObanApp.start_oban(own, name: Oban, prefix: false, queues: [])
    ObanApp.insert(repo, @other_prefix, "mail", "available", 1)
    instance = start_sizes(queues: [:mail])
    measure(instance)
    assert sizes(instance)[{"oban", "mail", "pending"}] == 1
  end

  test "reports a failed query without its reason, and keeps the last sizes", %{repo: repo} do
    own = ObanApp.start_repo(:metrics_test_own_repo)
    ObanApp.start_oban(own, name: Oban, prefix: @prefix, queues: [])
    ObanApp.insert(repo, @prefix, "mail", "available", 1)
    instance = start_sizes(queues: [:mail])
    measure(instance)
    process = sizes_process(instance)
    before = {sizes(instance), ages(instance)}

    ObanApp.sql(repo, ~s(ALTER TABLE "#{@prefix}".oban_jobs RENAME TO gone))

    try do
      assert Instances.logged(fn -> measure(instance) end) == [@failed]
    after
      ObanApp.sql(repo, ~s(ALTER TABLE "#{@prefix}".gone RENAME TO oban_jobs))
    end

    stop_supervised!(own)
    assert Instances.logged(fn -> measure(instance) end) == [@failed]

    assert {sizes(instance), ages(instance)} == before
    assert sizes_process(instance) == process
  end

  test "a slow query does not hold up the stop", %{repo: repo} do
    ObanApp.start_oban(repo, name: Oban, prefix: @prefix, queues: [])
    instance = start_sizes(queues: [:mail])
    test = self()

    lock =
      spawn_link(fn ->
        ObanApp.Repo.put_dynamic_repo(repo)

        ObanApp.Repo.transaction(fn ->
          ObanApp.sql(repo, ~s(LOCK TABLE "#{@prefix}".oban_jobs))
          send(test, :locked)
          receive do: (:unlock -> :ok)
        end)

        send(test, :unlocked)
      end)

    assert_receive :locked
    send(sizes_process(instance), :timeout)

    eventually(fn ->
      ObanApp.sql(repo, "SELECT 1 FROM pg_locks WHERE NOT granted").num_rows > 0
    end)

    {microseconds, _} = :timer.tc(fn -> stop_supervised!(instance) end)
    assert microseconds < 1_000_000
    send(lock, :unlock)
    assert_receive :unlocked
  end

  test "many completed jobs are not read", %{repo: repo} do
    ObanApp.sql(repo, """
    INSERT INTO "#{@prefix}".oban_jobs (queue, state, worker, args)
    SELECT 'mail', 'completed', 'Worker', '{}' FROM generate_series(1, 50000)
    """)

    for _ <- 1..50, do: ObanApp.insert(repo, @prefix, "mail", "available", 1)
    ObanApp.sql(repo, ~s(ANALYZE "#{@prefix}".oban_jobs))

    explain = "EXPLAIN " <> QueueSizes.statement(@prefix)
    plan = Enum.join(ObanApp.sql(repo, explain, [["mail"]]).rows, "\n")
    refute plan =~ "Seq Scan"
    assert plan =~ "Index Cond: ((state < "
  end
end
