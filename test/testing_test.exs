defmodule VennacorMetrics.TestingTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import VennacorMetrics.Definition

  alias VennacorMetrics.Fake
  alias VennacorMetrics.Instances
  alias VennacorMetrics.Metric
  alias VennacorMetrics.Testing

  @metric %Metric{name: "sends_total", labels: []}

  defmodule Worker do
    use GenServer

    def start_link({instance, options}), do: GenServer.start_link(__MODULE__, instance, options)

    @impl true
    def init(instance), do: {:ok, instance}

    @impl true
    def handle_call(:record, _from, instance) do
      VennacorMetrics.record(instance, :inc, :jobs_total, 1, queue: "worker", result: "done")
      {:reply, :ok, instance}
    end

    def handle_call(:record_in_task, _from, instance) do
      task =
        Task.async(fn ->
          VennacorMetrics.record(instance, :inc, :jobs_total, 1, queue: "task", result: "done")
        end)

      {:reply, Task.await(task), instance}
    end
  end

  setup context do
    instance =
      Instances.start(
        namespace: "app",
        default_labels: [env: "test"],
        mistakes: :report,
        metrics: [
          counter(:jobs_total, "Jobs", labels: [:queue, :result]),
          counter(:sends_total, "Sends"),
          gauge(:open, "Open", labels: [:pool]),
          histogram(:seconds, "Seconds", labels: [:provider])
        ]
      )

    if context[:fake] != false, do: assert(Testing.fake(instance: instance) == :ok)
    %{instance: instance}
  end

  defp record(instance, operation, name, value, labels \\ []),
    do: VennacorMetrics.record(instance, operation, name, value, labels)

  defp record_some(instance) do
    record(instance, :inc, :jobs_total, 2, queue: "mail", result: "done")
    record(instance, :inc, :jobs_total, 1, queue: "mail", result: "failed")
    record(instance, :inc, :jobs_total, 1, queue: "sms", result: "done")
    record(instance, :set, :open, 3, pool: "a")
    record(instance, :set, :open, 7, pool: "a")
    record(instance, :set, :open, 1, pool: "b")
    record(instance, :inc, :open, 1, pool: "a")
    record(instance, :observe, :seconds, 0.2, provider: "ses")
    record(instance, :observe, :seconds, 0, provider: "ses")
    record(instance, :observe, :seconds, 1, provider: "smtp")
  end

  defp incremented(instance, name, options \\ []),
    do: Testing.assert_incremented(name, [instance: instance] ++ options)

  defp set(instance, name, value, options \\ []),
    do: Testing.assert_set(name, value, [instance: instance] ++ options)

  defp observed(instance, name, options \\ []),
    do: Testing.assert_observed(name, [instance: instance] ++ options)

  defp nothing_recorded(instance), do: Testing.assert_nothing_recorded(instance: instance)

  defp fails(message, assertion) do
    error = assert_raise(ExUnit.AssertionError, assertion)
    assert error.message == message
  end

  describe "assert_incremented" do
    test "passes when a counter or gauge was increased", %{instance: instance} do
      record_some(instance)

      assert incremented(instance, :jobs_total) == :ok
      assert incremented(instance, "jobs_total", labels: []) == :ok
      assert incremented(instance, :jobs_total, labels: [queue: "mail"]) == :ok
      assert incremented(instance, :jobs_total, labels: %{"queue" => :sms, result: "done"}) == :ok
      assert incremented(instance, :open, labels: [pool: "a"]) == :ok
    end

    test "fails when nothing matches", %{instance: instance} do
      record_some(instance)

      for {name, labels} <- [
            jobs_total: [queue: "push"],
            jobs_total: [queue: "sms", result: "failed"],
            sends_total: [],
            seconds: [],
            open: [pool: "b"]
          ] do
        fails("metric [#{name}] was not incremented", fn ->
          incremented(instance, name, labels: labels)
        end)
      end
    end

    test "compares the sum of the increases with by", %{instance: instance} do
      record_some(instance)
      record(instance, :inc, :sends_total, 0.1)
      record(instance, :inc, :sends_total, 0.2)

      assert incremented(instance, :jobs_total, by: 4) == :ok
      assert incremented(instance, :jobs_total, by: 3.0, labels: [queue: "mail"]) == :ok
      assert incremented(instance, :jobs_total, by: 3, labels: [result: "done"]) == :ok
      assert incremented(instance, :sends_total, by: 0.3) == :ok

      for by <- [2, 3.000_001, 0] do
        fails("metric [jobs_total] was not incremented by the expected amount", fn ->
          incremented(instance, :jobs_total, by: by, labels: [queue: "mail"])
        end)
      end

      fails("metric [jobs_total] was not incremented", fn ->
        incremented(instance, :jobs_total, by: 0, labels: [queue: "push"])
      end)
    end

    test "ignores decreases and zeros", %{instance: instance} do
      record(instance, :dec, :open, 1, pool: "a")
      record(instance, :dec, :open, 0, pool: "a")
      record(instance, :inc, :open, 0, pool: "a")
      record(instance, :inc, :open, -1, pool: "a")
      fails("metric [open] was not incremented", fn -> incremented(instance, :open) end)

      record(instance, :inc, :open, 2, pool: "a")
      record(instance, :dec, :open, 5, pool: "a")
      assert incremented(instance, :open, by: 2) == :ok

      record(instance, :dec, :open, -1, pool: "a")
      assert incremented(instance, :open, by: 3) == :ok
    end
  end

  test "assert_set compares the last value given to set", %{instance: instance} do
    record_some(instance)

    assert set(instance, :open, 7, labels: [pool: "a"]) == :ok
    assert set(instance, :open, 1.0, labels: [pool: "b"]) == :ok
    assert set(instance, :open, 1) == :ok

    fails("metric [open] was not last set to the expected value", fn ->
      set(instance, :open, 3, labels: [pool: "a"])
    end)

    fails("metric [open] was never set", fn -> set(instance, :open, 3, labels: [pool: "c"]) end)
    fails("metric [jobs_total] was never set", fn -> set(instance, :jobs_total, 1) end)
  end

  test "assert_observed counts the observations", %{instance: instance} do
    record_some(instance)

    assert observed(instance, :seconds) == :ok
    assert observed(instance, :seconds, labels: [provider: "smtp"]) == :ok
    assert observed(instance, :seconds, times: 3) == :ok
    assert observed(instance, :seconds, times: 2, labels: [provider: "ses"]) == :ok

    fails("metric [seconds] was never observed", fn ->
      observed(instance, :seconds, labels: [provider: "push"])
    end)

    fails("metric [seconds] was not observed 1 time(s)", fn ->
      observed(instance, :seconds, times: 1, labels: [provider: "ses"])
    end)

    fails("metric [seconds] was not observed 1 time(s)", fn ->
      observed(instance, :seconds, times: 1, labels: [provider: "push"])
    end)
  end

  test "assert_nothing_recorded fails after any recording", %{instance: instance} do
    assert nothing_recorded(instance) == :ok

    record(instance, :dec, :open, 1, pool: "a")
    record(instance, :inc, :sends_total, 1)
    fails("metric [open] was recorded", fn -> nothing_recorded(instance) end)
  end

  test "assertions about an unknown metric or label fail", %{instance: instance} do
    record_some(instance)

    for {name, labels, message} <- [
          {:nope, [], "metric [nope] is not defined"},
          {"app_jobs_total", [], "metric [app_jobs_total] is not defined"},
          {:jobs_total, [queue: "mail", size: "big"], "metric [jobs_total] has no label [size]"},
          {:jobs_total, [env: "test"], "metric [jobs_total] has no label [env]"},
          {:jobs_total, [queue: {:a}],
           "metric [jobs_total]: label [queue] cannot be turned into text"}
        ],
        assertion <- [
          fn -> incremented(instance, name, labels: labels) end,
          fn -> incremented(instance, name, by: 1, labels: labels) end,
          fn -> set(instance, name, 1, labels: labels) end,
          fn -> observed(instance, name, labels: labels) end,
          fn -> observed(instance, name, times: 1, labels: labels) end
        ] do
      fails(message, assertion)
    end
  end

  test "an unknown option raises", %{instance: instance} do
    assert_raise ArgumentError, fn -> incremented(instance, :jobs_total, label: [queue: "a"]) end
    assert_raise ArgumentError, fn -> Testing.fake(globally: true) end
  end

  test "expected label values are cleaned like recorded ones", %{instance: instance} do
    long = String.duplicate("é", 300)
    record(instance, :set, :open, 1, pool: long)
    record(instance, :set, :open, 2, pool: "a\xFF")
    record(instance, :set, :open, 3, pool: nil)

    assert set(instance, :open, 1, labels: [pool: long]) == :ok
    assert set(instance, :open, 1, labels: [pool: String.duplicate("é", 200)]) == :ok
    assert set(instance, :open, 2, labels: [pool: "a\xFF"]) == :ok
    assert set(instance, :open, 2, labels: [pool: "a?"]) == :ok
    assert set(instance, :open, 3, labels: [pool: ""]) == :ok
  end

  test "a faked recording changes no local metric", %{instance: instance} do
    before = VennacorMetrics.render(instance)
    record_some(instance)
    assert VennacorMetrics.render(instance) == before
  end

  test "a mistake raises and records nothing", %{instance: instance} do
    for {operation, name, value, labels, message} <- [
          {:inc, :nope, 1, [], "unknown metric [nope]"},
          {:inc, :sends_total, -1, [], "counter [sends_total] cannot go down"},
          {:inc, :sends_total, 1, [a: 1], "metric [sends_total] takes no labels (unknown: a)"}
        ] do
      assert_raise ArgumentError, message, fn ->
        record(instance, operation, name, value, labels)
      end
    end

    assert nothing_recorded(instance) == :ok
  end

  test "asking for a fake again keeps what was recorded", %{instance: instance} do
    record(instance, :inc, :sends_total, 1)
    assert Testing.fake(instance: instance) == :ok
    assert incremented(instance, :sends_total, by: 1) == :ok
  end

  describe "a recording in" do
    test "a task belongs to the test", %{instance: instance} do
      labels = [queue: "a", result: "done"]
      record = fn -> record(instance, :inc, :jobs_total, 1, labels) end

      Task.await(Task.async(record))
      Task.await(Task.async(fn -> Task.await(Task.async(record)) end))
      1..3 |> Task.async_stream(fn _ -> record.() end) |> Stream.run()

      supervisor = start_supervised!(Task.Supervisor)
      Task.await(Task.Supervisor.async(supervisor, record))

      assert incremented(instance, :jobs_total, by: 6) == :ok
      assert Task.await(Task.async(fn -> incremented(instance, :jobs_total, by: 6) end)) == :ok
    end

    test "a task of a supervisor outside the test belongs to the test", %{instance: instance} do
      parent = self()

      pid =
        spawn(fn ->
          {:ok, supervisor} = Task.Supervisor.start_link()
          send(parent, {:supervisor, supervisor})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:supervisor, supervisor}
      task = Task.Supervisor.async(supervisor, fn -> record(instance, :inc, :sends_total, 1) end)
      Task.await(task)
      send(pid, :stop)

      assert incremented(instance, :sends_total, by: 1) == :ok
    end

    test "a supervised process belongs to the test", %{instance: instance} do
      worker = start_supervised!({Worker, {instance, []}})
      assert GenServer.call(worker, :record) == :ok
      assert GenServer.call(worker, :record_in_task) == :ok

      assert incremented(instance, :jobs_total, by: 1, labels: [queue: "worker"]) == :ok
      assert incremented(instance, :jobs_total, by: 1, labels: [queue: "task"]) == :ok
    end

    test "a plain process does not belong to the test", %{instance: instance} do
      {pid, monitor} = spawn_monitor(fn -> record(instance, :inc, :sends_total, 1) end)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

      assert nothing_recorded(instance) == :ok
      assert VennacorMetrics.render(instance) =~ ~s(app_sends_total{env="test"} 1\n)
    end

    test "a process whose ancestor is known by name belongs to it", %{instance: instance} do
      name = :"test_#{System.unique_integer([:positive])}"
      Process.register(self(), name)

      {pid, monitor} =
        spawn_monitor(fn ->
          Process.put(:"$ancestors", [:nobody_has_this_name, name])
          record(instance, :inc, :sends_total, 1)
        end)

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      assert incremented(instance, :sends_total, by: 1) == :ok
    end
  end

  describe "a mistake that can only be reported" do
    test "is kept for the end of the test and not logged", %{instance: instance} do
      message = "counter [sends_total] cannot go down"

      log =
        capture_log(fn ->
          assert VennacorMetrics.record(instance, :inc, :sends_total, -1, [], :report) == :ok
          assert VennacorMetrics.record(instance, :inc, :nope, 1, [], :report) == :ok
          assert VennacorMetrics.record(instance, :inc, :nope, 1, [], :report) == :ok
        end)

      refute log =~ message
      assert Fake.stop({instance, self()}) == [message, "unknown metric [nope]"]
    end
  end

  describe "without a fake" do
    @describetag fake: false

    test "assertions say so", %{instance: instance} do
      message = ~r/^no fake is active for this process/

      for assertion <- [
            fn -> incremented(instance, :sends_total) end,
            fn -> set(instance, :open, 1) end,
            fn -> observed(instance, :seconds) end,
            fn -> nothing_recorded(instance) end
          ],
          do: assert_raise(RuntimeError, message, assertion)
    end

    test "the library must run" do
      message = ~r/^VennacorMetrics is not running/
      assert_raise RuntimeError, message, fn -> Testing.fake(instance: :not_started) end
      assert_raise RuntimeError, message, fn -> nothing_recorded(:not_started) end
    end
  end

  test "a recording that arrives after the end is not kept", %{instance: instance} do
    fake = {instance, self()}
    assert Fake.stop(fake) == []

    Fake.record(fake, :inc, @metric, 1, [])
    Fake.add_mistake(fake, "late")

    assert Fake.calls(fake) == []
    assert Fake.stop(fake) == []
  end
end

defmodule VennacorMetrics.TestingInSuiteTest do
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import VennacorMetrics.Definition

  alias VennacorMetrics.Fake
  alias VennacorMetrics.Metric
  alias VennacorMetrics.Testing

  @metric %Metric{name: "jobs_total", labels: []}

  for {name, own, other} <- [{First, :first, :second}, {Second, :second, :first}] do
    defmodule Module.concat(__MODULE__, name) do
      use ExUnit.Case, async: true, register: false

      test "sees only its own" do
        Testing.fake()
        Process.register(self(), unquote(own))
        send(:suite, {:ready, self()})
        assert_receive :go

        VennacorMetrics.inc(:jobs_total, queue: unquote(own))
        send(unquote(other), :recorded)
        assert_receive :recorded

        Testing.assert_incremented(:jobs_total, by: 1)
        Testing.assert_incremented(:jobs_total, by: 1, labels: [queue: unquote(own)])
        send(unquote(other), :checked)
        assert_receive :checked
      end
    end
  end

  defmodule LateMistake do
    use ExUnit.Case, register: false

    test "fails" do
      Testing.fake()
      VennacorMetrics.record(VennacorMetrics, :inc, :late, 1, [], :report)

      assert_raise RuntimeError, "own", fn ->
        VennacorMetrics.time(:timed, fn -> raise "own" end)
      end
    end
  end

  defmodule Killed do
    use ExUnit.Case, register: false

    test "is killed" do
      Testing.fake(global: true)
      VennacorMetrics.inc(:jobs_total, queue: "a")
      Process.exit(self(), :kill)
      Process.sleep(:infinity)
    end
  end

  defmodule AfterKilled do
    use ExUnit.Case, register: false

    test "starts empty" do
      Testing.fake(global: true)
      Testing.assert_nothing_recorded()
    end
  end

  setup do
    metrics = [counter(:jobs_total, "Jobs", labels: [:queue])]
    start_supervised!({VennacorMetrics, metrics: metrics})
    :ok
  end

  defp run(modules) do
    outer = Keyword.take(ExUnit.configuration(), [:max_cases, :trace])
    on_exit(fn -> ExUnit.configure(outer) end)
    ExUnit.configure(max_cases: 2, trace: false)

    {result, output} = with_io(fn -> ExUnit.run(modules) end)
    {Map.take(result, [:total, :failures]), output}
  end

  test "two tests at the same time see only their own" do
    spawn_link(fn ->
      pids = for _ <- 1..2, do: receive(do: ({:ready, pid} -> pid))
      for pid <- pids, do: send(pid, :go)
    end)
    |> Process.register(:suite)

    assert {%{total: 2, failures: 0}, _} = run([__MODULE__.First, __MODULE__.Second])
    assert :ets.tab2list(Fake) == []
  end

  test "a late mistake fails the test" do
    {result, output} = run([LateMistake])

    assert result == %{total: 1, failures: 1}

    assert output =~ "mistakes were made while recording metrics"
    assert output =~ "unknown metric [late]"
    assert output =~ "unknown metric [timed]"
    assert :ets.tab2list(Fake) == []
  end

  test "a killed test leaves nothing behind" do
    assert {%{total: 1, failures: 1}, output} = run([Killed])
    assert output =~ ~r/\(EXIT from #PID<[\d.]+>\) killed/
    assert :ets.tab2list(Fake) == []
    assert {%{total: 1, failures: 0}, _} = run([AfterKilled])
  end

  describe "a global fake" do
    test "catches every process, except those with a fake of their own" do
      Testing.fake(global: true)
      {pid, monitor} = spawn_monitor(fn -> VennacorMetrics.inc(:jobs_total, queue: "a") end)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

      own = {VennacorMetrics, self()}
      parent = self()

      spawn(fn ->
        :ok = Fake.start(VennacorMetrics, false)
        VennacorMetrics.inc(:jobs_total, queue: "b")
        send(parent, {:calls, length(Fake.calls({VennacorMetrics, self()}))})
        Fake.stop({VennacorMetrics, self()})
      end)

      assert_receive {:calls, 1}
      assert length(Fake.calls(own)) == 1
      Testing.assert_incremented(:jobs_total, by: 1, labels: [queue: "a"])
      refute VennacorMetrics.render() =~ "queue="
    end

    test "is refused while one is active" do
      assert Testing.fake() == :ok
      assert Testing.fake(global: true) == :ok

      assert_raise RuntimeError, "a global fake is already active", fn ->
        Testing.fake(global: true)
      end

      VennacorMetrics.inc(:jobs_total, queue: "a")
      Testing.assert_incremented(:jobs_total, by: 1)
    end

    test "of another process stays when this one ends" do
      parent = self()

      other =
        spawn_link(fn ->
          :ok = Fake.start(VennacorMetrics, true)
          send(parent, :started)
          receive do: (:stop -> Fake.stop({VennacorMetrics, self()}))
          send(parent, :stopped)
        end)

      assert_receive :started
      assert_raise RuntimeError, fn -> Testing.fake(global: true) end
      assert Fake.stop({VennacorMetrics, self()}) == []
      assert Fake.find(VennacorMetrics) == {VennacorMetrics, other}

      send(other, :stop)
      assert_receive :stopped
      assert Fake.find(VennacorMetrics) == nil
    end
  end

  test "recording without the library's application still works" do
    Testing.fake()

    capture_log(fn ->
      Application.stop(:vennacor_metrics)

      try do
        VennacorMetrics.inc(:jobs_total, queue: "a")
        assert Fake.find(VennacorMetrics) == nil
        assert Fake.stop({VennacorMetrics, self()}) == []
        assert Fake.record({VennacorMetrics, self()}, :inc, @metric, 1, []) == :ok
      after
        Application.start(:vennacor_metrics)
      end
    end)

    assert VennacorMetrics.render() =~ ~s(jobs_total{queue="a"} 1\n)
  end
end
