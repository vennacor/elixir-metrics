defmodule VennacorMetrics.ReportTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias VennacorMetrics.Report

  alias VennacorMetrics.{Definition, Diagnostics, Instances}

  test "keeps a complete application sample through failed reads and partial batches" do
    gauges = [Definition.gauge(:busy, ""), Definition.gauge(:idle, "")]

    instance =
      Instances.start(
        diagnostics: true,
        samplers: [pool: gauges],
        default_labels: [env: "test"],
        namespace: "app"
      )

    read = fn values, time ->
      Diagnostics.sample(instance, :pool, fn -> values end, fn -> time end)
    end

    refute VennacorMetrics.render(instance) =~ "app_idle{"
    assert :error = Diagnostics.sample(instance, :pool, fn -> raise "unavailable" end)
    refute VennacorMetrics.render(instance) =~ "timestamp_seconds{"
    assert :ok = read.(%{idle: 3, busy: 1}, 105)
    assert :error = read.(%{idle: 2, busy: :bad}, 110)
    assert :error = read.(%{busy: 2}, 115)
    assert :error = read.(:error, 119)
    text = VennacorMetrics.render(instance)
    assert text =~ ~s(app_idle{env="test"} 3)
    assert text =~ ~s(app_busy{env="test"} 1)
    assert text =~ ~s(timestamp_seconds{gauge="pool",env="test"} 105)
    assert text =~ ~s(failures_total{gauge="pool",env="test"} 4)
    assert text =~ ~s(writes_total{reason="invalid",env="test"} 1)
    assert text =~ ~s(writes_total{reason="partial_write",env="test"} 2)
    assert :ok = read.(%{idle: 0, busy: 4}, 120)
    assert VennacorMetrics.render(instance) =~ ~s(app_idle{env="test"} 0)
    assert VennacorMetrics.render(instance) =~ ~s(timestamp_seconds{gauge="pool",env="test"} 120)
  end

  test "a fake captures only complete sampler values and leaves live health alone" do
    instance = Instances.start(diagnostics: true, samplers: [pool: [Definition.gauge(:idle, "")]])
    before = VennacorMetrics.render(instance)
    VennacorMetrics.Testing.fake(instance: instance)
    assert :error = Diagnostics.sample(instance, :pool, fn -> %{idle: 2, extra: 3} end)
    assert :error = Diagnostics.sample(instance, :pool, fn -> raise "unavailable" end)
    VennacorMetrics.Testing.assert_nothing_recorded(instance: instance)
    assert :ok = Diagnostics.sample(instance, :pool, fn -> %{idle: 3} end)
    VennacorMetrics.Testing.assert_set(:idle, 3, instance: instance)
    assert VennacorMetrics.render(instance) == before
  end

  test "a borrowed registry keeps its diagnostics until its owner stops" do
    Process.flag(:trap_exit, true)
    options = [registry: :borrowed_health, diagnostics: true]
    first = Instances.start([namespace: "first"] ++ options)
    before = VennacorMetrics.render(first)
    assert before =~ "first_metrics_dropped_writes_total"

    assert {:error, _} =
             VennacorMetrics.start_link([namespace: "second"] ++ options, :second_health)

    assert VennacorMetrics.render(first) == before
    stop_supervised!(first)
    assert :ok = Diagnostics.collect_mf(:borrowed_health, fn _ -> flunk() end)
    assert VennacorMetrics.render(Instances.start(options)) =~ "metrics_dropped_writes_total"
  end

  test "a scrape cannot mix generations of a sampler" do
    instance = Instances.start(diagnostics: true, samplers: [pool: [Definition.gauge(:idle, "")]])

    publish = fn time ->
      Diagnostics.sample(instance, :pool, fn -> %{idle: time} end, fn -> time end)
    end

    assert :ok = publish.(1)
    task = Task.async(fn -> for time <- 2..500, do: publish.(time) end)

    for _ <- 1..50 do
      text = VennacorMetrics.render(instance)
      [_, value] = Regex.run(~r/^idle (\d+)$/m, text)
      assert text =~ ~s(timestamp_seconds{gauge="pool"} #{value}\n)
    end

    Task.await(task)
  end

  test "local caps and invalid labels count separately and fakes keep their own allowance" do
    instance =
      Instances.start(
        diagnostics: true,
        metrics: [Definition.counter(:jobs, "", labels: [:queue])],
        samplers: [pool: [Definition.gauge(:idle, "")]],
        local_limits: [
          jobs: [max_series: 1, allowed_values: [queue: [:mail, :sms]]],
          idle: [max_series: 1]
        ]
      )

    record = fn queue -> VennacorMetrics.record(instance, :inc, :jobs, 1, queue: queue) end
    assert :ok = record.(:mail)
    assert_raise ArgumentError, ~r/series limit/, fn -> record.(:sms) end
    assert_raise ArgumentError, ~r/not allowed/, fn -> record.(:secret) end
    assert :ok = record.(:mail)

    for value <- [1, 0],
        do: assert(:ok = Diagnostics.sample(instance, :pool, fn -> %{idle: value} end))

    text = VennacorMetrics.render(instance)
    assert text =~ ~s(jobs{queue="mail"} 2)
    assert text =~ ~s(writes_total{reason="series_limit"} 1)
    assert text =~ ~s(writes_total{reason="invalid"} 1)
    assert text =~ "idle 0"
    refute text =~ "secret"
    VennacorMetrics.Testing.fake(instance: instance)
    assert :ok = record.(:sms)
    assert_raise ArgumentError, ~r/series limit/, fn -> record.(:mail) end
    assert VennacorMetrics.render(instance) == text
  end

  test "only configured collectors and fixed reasons appear" do
    instance = Instances.start(diagnostics: true)
    assert :error = Diagnostics.sample(instance, :unknown, fn -> %{} end)

    for name <- [:metrics_dropped_writes_total, :metrics_collect_failures_total, :unknown] do
      assert_raise ArgumentError, fn ->
        VennacorMetrics.record(instance, :inc, name, 1, reason: "secret")
      end
    end

    text = VennacorMetrics.render(instance)
    refute text =~ "secret"
    assert text =~ ~s(writes_total{reason="invalid"} 3)
    assert length(Regex.scan(~r/metrics_dropped_writes_total\{/, text)) == 6
  end

  test "rejects ambiguous names and duplicate connections before registration" do
    gauge = Definition.gauge(:depth, "")

    for settings <- [
          [samplers: [a: [gauge], b: [gauge]]],
          [samplers: ["queue_sizes:oban": [gauge]]],
          [samplers: [a: [gauge]], metrics: [gauge]],
          [queue_sizes: [[queues: [:mail]], [queues: [:sms]]]],
          [samplers: [a: [Definition.counter(:count, "")]]]
        ] do
      assert {:error, _} =
               VennacorMetrics.Settings.check([diagnostics: true] ++ settings, :invalid)
    end
  end

  setup do
    table = :"reports_#{System.unique_integer([:positive])}"
    Report.create_table(table)
    %{table: table}
  end

  defp logged?(message, now, table) do
    capture_log(fn -> assert Report.report(message, now, table) == :ok end) =~ message
  end

  test "logs each message at most once an hour", %{table: table} do
    assert logged?("hourly one", 0, table)
    refute logged?("hourly one", 3599, table)
    assert logged?("hourly two", 3599, table)
    assert logged?("hourly one", 3600, table)
    refute logged?("hourly one", 7199, table)
  end

  test "logs as an error", %{table: table} do
    assert capture_log(fn -> Report.report("error level", 0, table) end) =~ "[error]"
  end

  test "remembers 1000 messages and drops new ones until some are an hour old", %{table: table} do
    capture_log(fn ->
      for number <- 1..999, do: Report.report("message #{number}", 0, table)
      Report.report("message 1000", 10, table)
    end)

    refute logged?("one too many", 3599, table)
    assert :ets.info(table, :size) == 1000

    assert logged?("one too many", 3600, table)
    assert :ets.info(table, :size) == 2
    refute logged?("message 1000", 3600, table)
  end

  test "logs a message once when many processes report it", %{table: table} do
    for now <- [0, 3600] do
      log =
        capture_log(fn ->
          1..50
          |> Task.async_stream(fn _ -> Report.report("at once", now, table) end,
            max_concurrency: 50
          )
          |> Stream.run()
        end)

      assert length(String.split(log, "at once")) == 2
    end
  end

  test "logs everything when its table is missing" do
    assert logged?("no table", 0, :missing_reports)
    assert logged?("no table", 0, :missing_reports)
  end

  test "a mistake raises or is reported, by the setting" do
    assert_raise ArgumentError, "raised mistake", fn ->
      Report.mistake(%{mistakes: :raise}, "raised mistake")
    end

    log =
      capture_log(fn ->
        assert Report.mistake(%{mistakes: :report}, "reported mistake") == :ok
      end)

    assert log =~ "reported mistake"
  end
end
