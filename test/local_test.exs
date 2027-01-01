defmodule VennacorMetrics.LocalTest.Raising do
  defstruct []
  defimpl(String.Chars, do: def(to_string(_), do: raise("secret")))
end

defmodule VennacorMetrics.LocalTest.Waiting do
  defstruct [:test]

  defimpl String.Chars do
    def to_string(%{test: test}) do
      send(test, {:waiting, self()})
      receive do: (:go -> "secret")
    end
  end
end

defmodule VennacorMetrics.LocalTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import VennacorMetrics.Definition

  alias VennacorMetrics.Instance
  alias VennacorMetrics.Instances
  alias VennacorMetrics.LocalTest.Raising
  alias VennacorMetrics.LocalTest.Waiting
  alias VennacorMetrics.Report

  @moduletag :capture_log

  @not_running "metrics were recorded while VennacorMetrics was not running"

  defmodule RecordingHandler do
    def log(_event, _config) do
      VennacorMetrics.inc(:logged_total)
      VennacorMetrics.inc("mistake_#{System.unique_integer([:positive])}")
    end
  end

  defmodule ForwardingHandler do
    def log(%{msg: {:report, report}}, %{config: pid}), do: send(pid, {:logged, report})
    def log(_event, _config), do: :ok
  end

  defmodule BrokenCollector do
    def collect_mf(_registry, _callback), do: exit(:broken)
    def deregister_cleanup(_registry), do: :ok
  end

  setup do
    :ets.delete_all_objects(Report)
    :ok
  end

  defp start(options), do: start_supervised!({VennacorMetrics, options})

  defp lines(text \\ VennacorMetrics.render()) do
    for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#"), do: line
  end

  defp all_kinds do
    [
      counter(:jobs_total, "Jobs", labels: [:queue, :result]),
      gauge(:open, "Open"),
      histogram(:wait_seconds, "Wait", labels: [:queue], buckets: [0.5, 1.0])
    ]
  end

  defp registry(collectors) do
    registry = :"registry_#{System.unique_integer([:positive])}"
    for collector <- collectors, do: :prometheus_registry.register_collector(registry, collector)
    on_exit(fn -> :prometheus_registry.clear(registry) end)
    registry
  end

  describe "the text" do
    test "gives values as recorded, whatever unit the name ends with" do
      units = ~w(microseconds milliseconds seconds minutes hours days)

      start(
        metrics:
          for unit <- units do
            [gauge("whole_#{unit}", ""), gauge("part_#{unit}", ""), counter("c_#{unit}", "")]
          end
          |> List.flatten()
      )

      for unit <- units do
        VennacorMetrics.set("whole_#{unit}", 5)
        VennacorMetrics.set("part_#{unit}", 7.5)
        VennacorMetrics.inc("c_#{unit}", 2.5)
      end

      expected = for unit <- units, do: ["whole_#{unit} 5", "part_#{unit} 7.5", "c_#{unit} 2.5"]
      assert Enum.sort(lines()) == expected |> List.flatten() |> Enum.sort()
    end

    test "of a counter" do
      start(
        namespace: "app",
        default_labels: [env: "test", node: :one],
        metrics: [counter(:jobs_total, "Jobs \\ done\nso far", labels: [:queue, "result"])]
      )

      VennacorMetrics.inc(:jobs_total, 2, queue: "a\"b\\c\n", result: :done)

      assert VennacorMetrics.render() == """
             # TYPE app_jobs_total counter
             # HELP app_jobs_total Jobs \\\\ done\\nso far
             app_jobs_total{queue="a\\"b\\\\c\\n",result="done",env="test",node="one"} 2

             """
    end

    test "of a gauge, with an empty namespace and help" do
      start(namespace: "", metrics: [gauge(:open, "")])

      assert VennacorMetrics.render() == """
             # TYPE open gauge
             # HELP open open
             open 0

             """

      VennacorMetrics.set(:open, 1.5)
      assert lines() == ["open 1.5"]
    end

    test "of a histogram" do
      start(
        namespace: "app",
        default_labels: [env: "test"],
        metrics: [histogram(:wait_seconds, "Wait", labels: [:queue], buckets: [0.5, 1.0, 2])]
      )

      for value <- [0.25, 1, 1.5, 3],
          do: VennacorMetrics.observe(:wait_seconds, value, queue: "a")

      assert VennacorMetrics.render() == """
             # TYPE app_wait_seconds histogram
             # HELP app_wait_seconds Wait
             app_wait_seconds_bucket{queue="a",env="test",le="0.5"} 1
             app_wait_seconds_bucket{queue="a",env="test",le="1"} 2
             app_wait_seconds_bucket{queue="a",env="test",le="2"} 3
             app_wait_seconds_bucket{queue="a",env="test",le="+Inf"} 4
             app_wait_seconds_count{queue="a",env="test"} 4
             app_wait_seconds_sum{queue="a",env="test"} 5.75

             """
    end

    test "keeps the sum of a histogram whose name ends in seconds" do
      start(metrics: [histogram(:third_seconds, "", buckets: [1, 2])])
      VennacorMetrics.observe(:third_seconds, 2)
      VennacorMetrics.observe(:third_seconds, 0.5)

      assert "third_seconds_sum 2.5" in lines()
      assert "third_seconds_bucket{le=\"1\"} 1" in lines()
      assert "third_seconds_bucket{le=\"2\"} 2" in lines()
    end
  end

  describe "recording" do
    test "takes every form of inc and dec" do
      start(
        metrics: [
          counter(:plain_total, ""),
          counter(:labelled_total, "", labels: [:a, :b]),
          gauge(:open, ""),
          gauge(:labelled, "", labels: [:a])
        ]
      )

      assert VennacorMetrics.inc(:plain_total) == :ok
      assert VennacorMetrics.inc("plain_total", 2) == :ok
      assert VennacorMetrics.inc(:plain_total, 0.5, []) == :ok
      assert VennacorMetrics.inc(:plain_total, []) == :ok
      assert VennacorMetrics.inc(:plain_total, %{}) == :ok

      assert VennacorMetrics.inc(:labelled_total, a: 1, b: 2) == :ok
      assert VennacorMetrics.inc(:labelled_total, b: 2, a: 1) == :ok
      assert VennacorMetrics.inc(:labelled_total, %{a: 1, b: 2}) == :ok
      assert VennacorMetrics.inc(:labelled_total, 3, %{"b" => 2, a: 1}) == :ok

      assert VennacorMetrics.inc(:open, 5) == :ok
      assert VennacorMetrics.dec(:open) == :ok
      assert VennacorMetrics.dec(:open, 2) == :ok
      assert VennacorMetrics.dec(:open, 0.5, []) == :ok

      assert VennacorMetrics.dec(:labelled, a: 1) == :ok
      assert VennacorMetrics.dec(:labelled, 2, %{a: 1}) == :ok
      assert VennacorMetrics.set(:labelled, 7, a: 2) == :ok

      assert Enum.sort(lines()) == [
               ~s(labelled_total{a="1",b="2"} 6),
               ~s(labelled{a="1"} -3),
               ~s(labelled{a="2"} 7),
               "open 1.5",
               "plain_total 5.5"
             ]
    end

    test "creates a series with zero" do
      start(metrics: [counter(:jobs_total, "", labels: [:queue])])
      assert lines() == []

      VennacorMetrics.inc(:jobs_total, 0, queue: "a")
      assert lines() == [~s(jobs_total{queue="a"} 0)]
    end

    test "cleans label values" do
      start(metrics: [gauge(:open, "", labels: [:a])])

      for {value, number} <-
            Enum.with_index(["a\xE2\x82", nil, ~c"list", String.duplicate("é", 201)]) do
        VennacorMetrics.set(:open, number, a: value)
      end

      assert Enum.sort(lines()) ==
               Enum.sort([
                 ~s(open{a="a?"} 0),
                 ~s(open{a=""} 1),
                 ~s(open{a="list"} 2),
                 ~s(open{a="#{String.duplicate("é", 200)}"} 3)
               ])
    end

    test "never makes a total that breaks the scrape" do
      start(
        metrics: [
          counter(:large_total, ""),
          gauge(:large, ""),
          histogram(:large_sizes, "", buckets: [1])
        ]
      )

      for _ <- 1..100 do
        VennacorMetrics.inc(:large_total, 1.0e290)
        VennacorMetrics.inc(:large_total, trunc(1.0e290))
        VennacorMetrics.dec(:large, 1.0e290)
        VennacorMetrics.observe(:large_sizes, 1.0e290)
      end

      VennacorMetrics.inc(:large_total, 0.5)
      VennacorMetrics.dec(:large, 0.5)
      VennacorMetrics.observe(:large_sizes, 0.5)

      assert "large_sizes_count 101" in lines()
      assert length(lines()) == 6
    end

    test "adds up what many processes record" do
      start(metrics: [counter(:jobs_total, "", labels: [:queue]), histogram(:sizes, "")])

      1..100
      |> Task.async_stream(fn _ ->
        for _ <- 1..50 do
          VennacorMetrics.inc(:jobs_total, 0.5, queue: "a")
          VennacorMetrics.observe(:sizes, 1)
        end
      end)
      |> Stream.run()

      assert ~s(jobs_total{queue="a"} 2.5e3) in lines() or
               ~s(jobs_total{queue="a"} 2500.0) in lines()

      assert "sizes_count 5000" in lines()
    end
  end

  describe "local limits" do
    @options [
      metrics: [counter(:jobs, "", labels: [:queue, :result])],
      default_labels: [env: :test],
      local_limits: [jobs: [max_series: 2, allowed_values: [result: [:ok, nil]]]]
    ]

    defp race(queues) do
      parent = self()

      tasks =
        for queue <- queues do
          Task.async(fn ->
            send(parent, :ready)
            receive do: (:go -> :ok)

            try do
              VennacorMetrics.inc(:jobs, queue: queue, result: :ok)
              {:accepted, queue}
            rescue
              e in ArgumentError ->
                assert e.message == "metric [jobs]: local series limit reached"
                {:rejected, queue}
            end
          end)
        end

      for _ <- tasks, do: assert_receive(:ready)
      for task <- tasks, do: send(task.pid, :go)
      Task.await_many(tasks)
    end

    test "admits exactly two concurrent tuples and keeps both at capacity" do
      start(@options)

      assert_raise ArgumentError, "metric [jobs]: label value is not allowed", fn ->
        VennacorMetrics.inc(:jobs, queue: :secret, result: :secret)
      end

      results = race(~w(a b c))
      assert [_, _] = accepted = Keyword.get_values(results, :accepted)
      assert [rejected] = Keyword.get_values(results, :rejected)

      for total <- [1, 2] do
        expected =
          for q <- accepted do
            ~s(jobs{queue="#{q}",result="ok",env="test"} #{total})
          end

        assert Enum.sort(lines()) == expected

        if total == 1 do
          for q <- accepted, do: VennacorMetrics.inc(:jobs, result: "ok", queue: q)
        end
      end

      other = Instances.start(@options)

      for q <- [rejected, "d"],
          do: VennacorMetrics.record(other, :inc, :jobs, 1, queue: q, result: nil)

      assert length(lines(VennacorMetrics.render(other))) == 2
      stop_supervised!(VennacorMetrics)
      start(@options)
      assert race([rejected, "d"]) == [accepted: rejected, accepted: "d"]
    end

    test "the last slot is atomic in a registry and in each fake" do
      start(@options)

      for queue <- ~w(real first second) do
        if queue != "real", do: VennacorMetrics.Testing.fake()
        assert race([queue, queue]) == [accepted: queue, accepted: queue]
        if queue != "real", do: VennacorMetrics.Testing.fake()
        assert Enum.sort(Keyword.keys(race(~w(a b)))) == [:accepted, :rejected]

        if queue != "real" do
          VennacorMetrics.Testing.assert_incremented(:jobs, by: 2, labels: [queue: queue])
          assert length(VennacorMetrics.Fake.calls({VennacorMetrics, self()})) == 3
          assert VennacorMetrics.Fake.stop({VennacorMetrics, self()}) == []
        end
      end

      assert length(lines()) == 2
      assert ~s(jobs{queue="real",result="ok",env="test"} 2) in lines()
    end

    test "reports bounded reasons and counts a whole histogram as one tuple" do
      text = String.duplicate("x", 200)

      start(
        metrics: all_kinds(),
        mistakes: :report,
        local_limits: [
          wait_seconds: [max_series: 1, allowed_values: [queue: [text, :other]]],
          open: [max_series: 1]
        ]
      )

      log =
        capture_log(fn ->
          for queue <- ["secret", text <> "1", text <> "2", :other] do
            VennacorMetrics.observe(:wait_seconds, 1, queue: queue)
          end
        end)

      assert log =~ "label value is not allowed"
      assert log =~ "local series limit reached"
      refute log =~ "secret"
      refute log =~ "other"
      VennacorMetrics.inc(:open)
      assert "open 1" in lines()
      assert ~s(wait_seconds_count{queue="#{text}"} 2) in lines()
      assert length(lines()) == 6
    end
  end

  describe "mistakes" do
    @range "only takes numbers between -1e290 and 1e290"
    @bad_calls [
      {:inc, [:nope], "unknown metric [nope]"},
      {:inc, ["no\xFFpe"], "unknown metric [no?pe]"},
      {:inc, [{:nope}], "a metric name must be an atom or a string"},
      {:set, [:jobs_total, 1, [queue: "secret", result: "secret"]],
       "metric [jobs_total] is a counter, and set needs a gauge"},
      {:dec, [:jobs_total, [queue: "secret", result: "secret"]],
       "metric [jobs_total] is a counter, and dec needs a gauge"},
      {:inc, [:wait_seconds, [queue: "secret"]],
       "metric [wait_seconds] is a histogram, and inc needs a counter or a gauge"},
      {:observe, [:open, 1], "metric [open] is a gauge, and observe needs a histogram"},
      {:inc, [:jobs_total, -1, [queue: "secret", result: "secret"]],
       "counter [jobs_total] cannot go down"},
      {:inc, [:jobs_total, -0.1, [queue: "secret", result: "secret"]],
       "counter [jobs_total] cannot go down"},
      {:inc, [:open, "secret"], "metric [open] #{@range}"},
      {:inc, [:open, nil], "metric [open] #{@range}"},
      {:dec, [:open, "secret"], "metric [open] #{@range}"},
      {:set, [:open, 1.1e290], "metric [open] #{@range}"},
      {:set, [:open, -1.1e290], "metric [open] #{@range}"},
      {:set, [:open, Integer.pow(10, 400)], "metric [open] #{@range}"},
      {:observe, [:wait_seconds, :secret, [queue: "secret"]], "metric [wait_seconds] #{@range}"},
      {:inc, [:jobs_total],
       "metric [jobs_total] needs the labels queue, result (missing: queue, result)"},
      {:inc, [:jobs_total, [queue: "secret"]],
       "metric [jobs_total] needs the labels queue, result (missing: result)"},
      {:inc, [:jobs_total, [queue: "secret", result: "secret", kind: "secret"]],
       "metric [jobs_total] needs the labels queue, result (unknown: kind)"},
      {:inc, [:jobs_total, %{:queue => "secret", "kin\xFF" => "secret"}],
       "metric [jobs_total] needs the labels queue, result (missing: result; unknown: kin?)"},
      {:set, [:open, 1, [kind: "secret"]], "metric [open] takes no labels (unknown: kind)"},
      {:inc, [:jobs_total, [queue: "secret", result: "secret", queue: "secret"]],
       "metric [jobs_total]: label [queue] is given twice"},
      {:inc, [:jobs_total, %{:queue => "secret", "queue" => "secret"}],
       "metric [jobs_total]: label [queue] is given twice"},
      {:inc, [:jobs_total, 1, "secret"],
       "metric [jobs_total]: labels must be a keyword list or a map"},
      {:inc, [:jobs_total, ["secret"]],
       "metric [jobs_total]: labels must be a keyword list or a map"},
      {:inc, [:jobs_total, [{"queue", "secret"}]],
       "metric [jobs_total]: labels must be a keyword list or a map"},
      {:inc, [:jobs_total, [{:queue, "secret"} | :secret]],
       "metric [jobs_total]: labels must be a keyword list or a map"},
      {:inc, [:jobs_total, %{1 => "secret"}],
       "metric [jobs_total]: labels must be a keyword list or a map"},
      {:observe, [:wait_seconds, 1, [queue: {:secret}]],
       "metric [wait_seconds]: label [queue] cannot be turned into text"},
      {:observe, [:wait_seconds, 1, [queue: [?a | :secret]]],
       "metric [wait_seconds]: label [queue] cannot be turned into text"},
      {:observe, [:wait_seconds, 1, [queue: %Raising{}]],
       "metric [wait_seconds]: label [queue] cannot be turned into text"}
    ]

    test "raise and record nothing" do
      start(metrics: all_kinds(), mistakes: :raise)

      for {function, arguments, message} <- @bad_calls do
        assert_raise ArgumentError, message, fn ->
          apply(VennacorMetrics, function, arguments)
        end
      end

      assert lines() == ["open 0"]
    end

    test "are reported and record nothing" do
      start(metrics: all_kinds(), mistakes: :report)

      for {function, arguments, message} <- @bad_calls do
        :ets.delete_all_objects(Report)
        log = capture_log(fn -> assert apply(VennacorMetrics, function, arguments) == :ok end)

        assert log =~ message
        refute log =~ "secret"
      end

      assert lines() == ["open 0"]
    end

    test "raise by default under mix in the test environment" do
      start([])
      assert_raise ArgumentError, fn -> VennacorMetrics.inc(:nope) end
    end

    test "are reported by default in another environment" do
      Mix.env(:prod)
      on_exit(fn -> Mix.env(:test) end)
      start([])

      assert VennacorMetrics.inc(:nope) == :ok
    end

    test "are reported by default without mix" do
      code = """
      {:ok, _} = Application.ensure_all_started(:vennacor_metrics)
      {:ok, _} = VennacorMetrics.start_link([])
      :ok = VennacorMetrics.inc(:nope)
      IO.puts("survived")
      """

      paths = Enum.flat_map(Path.wildcard("#{Mix.Project.build_path()}/lib/*/ebin"), &["-pa", &1])
      {output, 0} = System.cmd("elixir", paths ++ ["-e", code], stderr_to_stdout: true)

      assert output =~ "unknown metric [nope]"
      assert output =~ "survived"
    end

    test "made by a log handler for every event end" do
      start(metrics: [counter(:logged_total, "")], mistakes: :report)
      :ok = :logger.add_handler(:recording, RecordingHandler, %{})
      on_exit(fn -> :logger.remove_handler(:recording) end)

      task = Task.async(fn -> VennacorMetrics.inc(:first_mistake) end)
      assert Task.await(task, 1000) == :ok

      assert [{"unknown metric [first_mistake]", _}] = :ets.tab2list(Report)
      assert lines() == ["logged_total 1"]

      assert capture_log(fn -> VennacorMetrics.inc(:second_mistake) end) =~ "second_mistake"
      assert lines() == ["logged_total 2"]
    end

    test "made by a log handler end after the library's application stopped" do
      on_exit(fn -> {:ok, _} = Application.ensure_all_started(:vennacor_metrics) end)
      :ok = Application.stop(:vennacor_metrics)
      :ok = :logger.add_handler(:recording, RecordingHandler, %{})
      on_exit(fn -> :logger.remove_handler(:recording) end)

      log =
        capture_log(fn ->
          task = Task.async(fn -> for _ <- 1..2, do: VennacorMetrics.inc(:open) end)
          assert Task.await(task, 1000) == [:ok, :ok]
        end)

      assert length(String.split(log, @not_running)) == 3
    end
  end

  describe "time" do
    setup do
      start(metrics: all_kinds(), mistakes: :raise)
      :ok
    end

    defp count do
      Enum.find_value(lines(), 0, fn
        "wait_seconds_count" <> rest ->
          rest |> String.split(" ") |> List.last() |> String.to_integer()

        _ ->
          nil
      end)
    end

    test "records when the function returns, raises, throws and exits" do
      labels = [queue: "a"]

      assert VennacorMetrics.time(:wait_seconds, labels, fn -> :result end) == :result
      assert count() == 1

      assert_raise RuntimeError, "failed", fn ->
        VennacorMetrics.time(:wait_seconds, labels, fn -> raise "failed" end)
      end

      assert catch_throw(VennacorMetrics.time(:wait_seconds, labels, fn -> throw(:ball) end)) ==
               :ball

      assert catch_exit(VennacorMetrics.time(:wait_seconds, labels, fn -> exit(:gone) end)) ==
               :gone

      assert catch_error(
               VennacorMetrics.time(:wait_seconds, labels, fn -> :erlang.error(:raw) end)
             ) == :raw

      assert count() == 5
    end

    test "records seconds" do
      VennacorMetrics.time(:wait_seconds, [queue: "a"], fn -> Process.sleep(20) end)

      ~s(wait_seconds_sum{queue="a"} ) <> sum =
        Enum.find(lines(), &String.starts_with?(&1, "wait_seconds_sum"))

      assert String.to_float(sum) >= 0.02
      assert String.to_float(sum) < 10
    end

    test "raises a mistake after the function returned" do
      assert_raise ArgumentError, "unknown metric [nope]", fn ->
        VennacorMetrics.time(:nope, fn -> send(self(), :ran) end)
      end

      assert_received :ran
    end

    test "lets the function's own failure win over a mistake" do
      log =
        capture_log(fn ->
          assert catch_throw(VennacorMetrics.time(:nope, fn -> throw(:ball) end)) == :ball
        end)

      assert log =~ "unknown metric [nope]"
    end
  end

  describe "starting and stopping" do
    test "records only while running" do
      options = [metrics: [gauge(:open, "")], mistakes: :raise]

      for _ <- 1..2 do
        :ets.delete_all_objects(Report)

        log =
          capture_log(fn ->
            assert VennacorMetrics.inc(:open) == :ok
            assert VennacorMetrics.inc(:nope, "x", :y) == :ok
            assert VennacorMetrics.time(:open, fn -> :result end) == :result
            assert VennacorMetrics.render() == ""
          end)

        assert length(String.split(log, @not_running)) == 2

        {:ok, supervisor} = VennacorMetrics.start_link(options)
        assert lines() == ["open 0"]
        VennacorMetrics.inc(:open)
        assert lines() == ["open 1"]
        :ok = Supervisor.stop(supervisor)
      end

      :ets.delete_all_objects(Report)
      assert capture_log(fn -> VennacorMetrics.inc(:open) end) =~ @not_running
    end

    test "leaves a running library alone when it is started again" do
      supervisor = start(metrics: [gauge(:open, "")])
      VennacorMetrics.inc(:open)

      assert VennacorMetrics.start_link(metrics: []) == {:error, {:already_started, supervisor}}
      assert lines() == ["open 1"]
    end

    test "keeps the settings out of the supervisor's reports" do
      supervisor = start(metrics: [counter(:a, "")], default_labels: [env: "secret"])
      {:ok, child} = :supervisor.get_childspec(supervisor, VennacorMetrics.Instance)

      refute inspect(child, limit: :infinity, printable_limit: :infinity) =~ "secret"
    end

    test "keeps the settings out of the reports of the app's supervisor" do
      options = [metrics: [counter("1st", "")], default_labels: [env: "secret"]]
      child = VennacorMetrics.child_spec(options)
      refute inspect(child, limit: :infinity, printable_limit: :infinity) =~ "secret"

      Process.flag(:trap_exit, true)
      :ok = :logger.add_handler(:forwarding, ForwardingHandler, %{config: self()})
      on_exit(fn -> :logger.remove_handler(:forwarding) end)
      %{filters: filters} = :logger.get_primary_config()
      :ok = :logger.set_primary_config(:filters, [])
      on_exit(fn -> :logger.set_primary_config(:filters, filters) end)

      assert {:error, _} = Supervisor.start_link([child], strategy: :one_for_one)
      assert_receive {:logged, %{label: {:supervisor, :start_error}} = report}
      report = inspect(report, limit: :infinity, printable_limit: :infinity)
      assert report =~ "invalid metric name [1st]"
      refute report =~ "secret"
    end

    test "is not undone by a process of a killed supervisor that ends late" do
      children = [{VennacorMetrics, metrics: [gauge(:open, "")]}]

      app =
        start_supervised!(%{
          id: :app,
          start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
          type: :supervisor
        })

      [{_, supervisor, _, _}] = Supervisor.which_children(app)
      [{_, late, _, _}] = Supervisor.which_children(supervisor)
      ended = Process.monitor(late)
      :erlang.suspend_process(late)
      Process.exit(supervisor, :kill)
      restarted = wait_for_restart(supervisor)

      try do
        :erlang.resume_process(late)
      rescue
        ArgumentError -> :already_ended
      end

      assert_receive {:DOWN, ^ended, _, _, _}
      assert Process.whereis(VennacorMetrics) == restarted
      assert lines() == ["open 0"]
      VennacorMetrics.inc(:open)
      assert lines() == ["open 1"]
    end

    test "is not undone when a process that is not the owner terminates" do
      start(metrics: [gauge(:open, "")])
      VennacorMetrics.inc(:open)

      Instance.terminate(:shutdown, {VennacorMetrics, %{}})

      assert lines() == ["open 1"]
    end

    defp wait_for_restart(old, attempts \\ 200) do
      with pid when is_pid(pid) and pid != old <- Process.whereis(VennacorMetrics),
           [{_, child, _, _}] when is_pid(child) <- Supervisor.which_children(pid) do
        pid
      else
        _ when attempts > 0 ->
          Process.sleep(10)
          wait_for_restart(old, attempts - 1)
      end
    end

    test "runs several instances side by side" do
      one = Instances.start(metrics: [gauge(:open, "")])
      two = Instances.start(metrics: [gauge(:open, "")])
      VennacorMetrics.record(one, :set, :open, 1, [])

      assert lines(VennacorMetrics.render(one)) == ["open 1"]
      assert lines(VennacorMetrics.render(two)) == ["open 0"]
    end

    test "a value recorded over a stop and a new start does not count in the new one" do
      dropped = "metric [jobs_total]: the library started again while they were recorded"

      for {options, problem} <- [
            {[], @not_running},
            {[local_limits: [jobs_total: [max_series: 1]]], @not_running},
            {[shared: [url: "redis://localhost:1", namespace: "", send: true]], dropped}
          ] do
        jobs =
          counter(:jobs_total, "", labels: [:queue], shared: Keyword.has_key?(options, :shared))

        options = [metrics: [jobs], mistakes: :raise] ++ options
        start(options)
        waiting = %Waiting{test: self()}
        task = Task.async(fn -> VennacorMetrics.inc(:jobs_total, queue: waiting) end)
        assert_receive {:waiting, process}
        stop_supervised!(VennacorMetrics)
        start(options)

        :ets.delete_all_objects(Report)

        log =
          capture_log(fn ->
            send(process, :go)
            assert Task.await(task) == :ok
            VennacorMetrics.flush()
            assert lines() == []
            stop_supervised!(VennacorMetrics)
          end)

        assert log =~ problem
        refute log =~ "could not"
        refute log =~ "secret"
      end
    end

    test "records after its process was killed" do
      supervisor = start(metrics: [gauge(:open, "")])
      [{_, instance, _, _}] = Supervisor.which_children(supervisor)
      monitor = Process.monitor(instance)
      Process.exit(instance, :kill)
      assert_receive {:DOWN, ^monitor, _, _, :killed}
      assert [{_, restarted, _, _}] = Supervisor.which_children(supervisor)
      assert is_pid(restarted) and restarted != instance
      VennacorMetrics.inc(:open)
      assert lines() == ["open 1"]
    end

    test "treats a metric that is not registered as not running" do
      start(metrics: [counter(:jobs_total, "")], mistakes: :raise)
      :prometheus_counter.deregister(VennacorMetrics, "jobs_total")

      assert capture_log(fn -> assert VennacorMetrics.inc(:jobs_total) == :ok end) =~ @not_running
    end

    test "comes back after its process is killed many times" do
      supervisor = start(namespace: "app", metrics: all_kinds())

      for _ <- 1..20 do
        VennacorMetrics.inc(:open)
        [{_, instance, _, _}] = Supervisor.which_children(supervisor)
        monitor = Process.monitor(instance)
        Process.exit(instance, :kill)
        assert_receive {:DOWN, ^monitor, _, _, :killed}
        assert [{_, restarted, _, _}] = Supervisor.which_children(supervisor)
        assert is_pid(restarted) and restarted != instance
        assert lines() == ["app_open 0"]
      end
    end
  end

  describe "the app's registry" do
    setup do
      registry = registry([])
      :prometheus_counter.declare(name: :own_total, help: "Own", registry: registry)
      :prometheus_counter.inc(registry, :own_total, [], 3)
      %{registry: registry}
    end

    test "keeps the app's metrics through start, stop and start again", %{registry: registry} do
      :prometheus_registry.register_collector(registry, :prometheus_vm_system_info_collector)

      options = [
        registry: registry,
        metrics: [counter(:jobs_total, "")],
        local_limits: [jobs_total: [max_series: 1]],
        vm_metrics: true
      ]

      for _ <- 1..2 do
        {:ok, supervisor} = VennacorMetrics.start_link(options)
        VennacorMetrics.inc(:jobs_total)

        for _ <- 1..2 do
          text = VennacorMetrics.render()
          assert Regex.scan(~r/^own_total .+$/m, text) == [["own_total 3"]]
          assert Regex.scan(~r/^jobs_total .+$/m, text) == [["jobs_total 1"]]
          assert [_] = Regex.scan(~r/^erlang_vm_processes [0-9]+$/m, text)
          assert text =~ "erlang_vm_memory_bytes"
        end

        :ok = Supervisor.stop(supervisor)
        text = :prometheus_text_format.format(registry)
        assert "own_total 3" in lines(text)
        assert [_] = Regex.scan(~r/^erlang_vm_processes [0-9]+$/m, text)
        refute text =~ "jobs_total"
        refute text =~ "erlang_vm_memory_bytes"
      end
    end

    test "is cleaned when the process was killed and does not come back", %{registry: registry} do
      options = [registry: registry, metrics: [counter(:jobs_total, "")]]
      {:ok, supervisor} = VennacorMetrics.start_link(options)
      Process.unlink(supervisor)
      [{_, instance, _, _}] = Supervisor.which_children(supervisor)
      :sys.suspend(supervisor)
      monitor = Process.monitor(supervisor)
      Process.exit(instance, :kill)
      Process.exit(supervisor, :kill)
      assert_receive {:DOWN, ^monitor, _, _, :killed}

      start(registry: registry, metrics: [counter(:other_total, "")])
      assert Enum.sort(lines()) == ["other_total 0", "own_total 3"]
    end

    test "refuses a name that is already there in any kind", %{registry: registry} do
      Process.flag(:trap_exit, true)
      :prometheus_registry.register_collector(registry, BrokenCollector)
      :prometheus_boolean.declare(name: "own_flag", help: "Own", registry: registry)
      :prometheus_summary.declare(name: ~c"own_summary", help: "Own", registry: registry)

      for name <- [:own_total, :own_flag, :own_summary] do
        assert VennacorMetrics.start_link(registry: registry, metrics: [gauge(name, "")]) ==
                 {:error, "metric [#{name}] is already in the registry"}

        assert capture_log(fn -> VennacorMetrics.inc(name) end) =~ @not_running
        :ets.delete_all_objects(Report)
      end

      assert VennacorMetrics.start_link(
               registry: registry,
               namespace: "own",
               metrics: [counter(:total, "")]
             ) == {:error, "metric [own_total] is already in the registry"}

      :prometheus_registry.deregister_collector(registry, BrokenCollector)
      assert "own_total 3" in lines(:prometheus_text_format.format(registry))
    end
  end

  describe "names of series" do
    test "that the app's registry already gives are refused, on both sides" do
      Process.flag(:trap_exit, true)
      registry = registry([])
      own = [help: "Own", registry: registry]
      :prometheus_histogram.declare([name: :h, buckets: [1]] ++ own)
      :prometheus_summary.declare([name: :s] ++ own)

      for name <- [:a_count, :b_bucket, :c_sum],
          do: :prometheus_gauge.declare([name: name] ++ own)

      :prometheus_gauge.set(registry, :a_count, [], 7)

      for {metric, name} <- [
            {gauge(:h_bucket, ""), "h_bucket"},
            {gauge(:h_count, ""), "h_count"},
            {gauge(:h_sum, ""), "h_sum"},
            {gauge(:s_count, ""), "s_count"},
            {gauge(:s_sum, ""), "s_sum"},
            {histogram(:a, ""), "a_count"},
            {histogram(:b, ""), "b_bucket"},
            {histogram(:c, ""), "c_sum"}
          ] do
        assert VennacorMetrics.start_link(registry: registry, metrics: [metric]) ==
                 {:error, "metric [#{name}] is already in the registry"}
      end

      assert "a_count 7" in lines(:prometheus_text_format.format(registry))

      metrics = [gauge(:s_bucket, ""), gauge(:h_other, ""), gauge(:a, "")]
      assert {:ok, supervisor} = VennacorMetrics.start_link(registry: registry, metrics: metrics)
      Supervisor.stop(supervisor)
    end
  end

  describe "vm_metrics" do
    test "are refused when the app already has a metric with such a name" do
      Process.flag(:trap_exit, true)
      registry = registry([])
      name = "erlang_vm_processes"
      :prometheus_gauge.declare(name: name, help: "Own", registry: registry)
      :prometheus_gauge.set(registry, name, [], 3)

      assert VennacorMetrics.start_link(registry: registry, vm_metrics: true) ==
               {:error, "metric [#{name}] is already in the registry"}

      assert lines(:prometheus_text_format.format(registry)) == ["#{name} 3"]
    end

    test "adds the Erlang metrics without the allocators" do
      start(vm_metrics: true)
      text = VennacorMetrics.render()

      assert text =~ "erlang_vm_memory_bytes{"
      assert text =~ "erlang_vm_processes"
      assert text =~ "erlang_vm_statistics_"
      refute text =~ "allocators"
    end

    test "leaves collectors alone that are already there" do
      collector = :prometheus_vm_system_info_collector
      registry = registry([collector])
      {:ok, supervisor} = VennacorMetrics.start_link(registry: registry, vm_metrics: true)

      families = Regex.scan(~r/^# TYPE erlang_vm_processes /m, VennacorMetrics.render())
      assert length(families) == 1

      :ok = Supervisor.stop(supervisor)
      assert collector in :prometheus_registry.collectors(registry)
      refute :prometheus_vm_memory_collector in :prometheus_registry.collectors(registry)
    end
  end
end
