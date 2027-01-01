defmodule VennacorMetrics.LiveViewTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import VennacorMetrics.Testing

  alias VennacorMetrics.Instances
  alias VennacorMetrics.LiveView
  alias VennacorMetrics.LiveViewApp.Endpoint
  alias VennacorMetrics.LiveViewApp.View

  @endpoint Endpoint

  setup do
    instance =
      Instances.start(
        live_view: [actions: ["add"]],
        http_requests: [outcomes: true, response_size: true]
      )

    fake(instance: instance)
    start_supervised!({Phoenix.PubSub, name: VennacorMetrics.LiveViewPubSub})

    start_supervised!(
      {Endpoint,
       [
         secret_key_base: String.duplicate("a", 64),
         live_view: [signing_salt: "saltsalt"],
         pubsub_server: VennacorMetrics.LiveViewPubSub,
         server: false,
         render_errors: [formats: [html: VennacorMetrics.LiveViewApp.ErrorHTML], layout: false]
       ]}
    )

    %{instance: instance}
  end

  test "measures both phases and an event", %{instance: instance} do
    id = {__MODULE__, self()}

    :telemetry.attach(
      id,
      [:test, :live_view, :callback],
      fn _, _, metadata, pid -> send(pid, {:callback, metadata}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
    {:ok, view, _html} = live(build_conn(), "/")

    for phase <- ["disconnected", "connected"],
        callback <- ["mount", "handle_params", "render"] do
      assert_receive {:callback, %{phase: observed_phase, callback: observed_callback}}
      assert Atom.to_string(observed_phase) == phase
      assert Atom.to_string(observed_callback) == callback

      assert_observed(:live_view_callback_duration_seconds,
        times: 1,
        labels: [
          view: inspect(View),
          phase: phase,
          callback: callback,
          action: "",
          outcome: "success"
        ],
        instance: instance
      )
    end

    assert_observed(:http_request_duration_seconds, times: 1, instance: instance)
    assert_observed(:http_response_size_bytes, times: 1, instance: instance)
    assert_incremented(:http_request_outcomes_total, by: 1, instance: instance)
    render_hook(view, "add", %{})
    assert_receive {:callback, %{phase: :connected, callback: :handle_event}}
    assert_receive {:callback, %{phase: :connected, callback: :render}}

    assert_observed(:live_view_callback_duration_seconds,
      times: 2,
      labels: [callback: "render", phase: "connected"],
      instance: instance
    )

    assert_observed(:http_request_duration_seconds, times: 1, instance: instance)
    assert_observed(:http_response_size_bytes, times: 1, instance: instance)
    assert_incremented(:http_request_outcomes_total, by: 1, instance: instance)

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "add"],
      instance: instance
    )

    render_hook(view, "unknown", %{})

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other"],
      instance: instance
    )

    LiveView.join_attempt(View, :join, :success)
    LiveView.join_attempt(View, :reconnect, :failure)

    assert_incremented(:live_view_join_attempts_total,
      labels: [kind: "join", outcome: "success"],
      instance: instance
    )

    assert_incremented(:live_view_join_attempts_total,
      labels: [kind: "reconnect", outcome: "failure"],
      instance: instance
    )
  end

  test "a failed event and a fresh visit are measured", %{instance: instance} do
    Process.flag(:trap_exit, true)
    {:ok, view, _} = live(build_conn(), "/")
    assert catch_exit(render_hook(view, "fail", %{}))

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other", outcome: "failure"],
      instance: instance
    )

    {:ok, replacement, _} = live(build_conn(), "/")
    render_hook(replacement, "add", %{})

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "add", outcome: "success"],
      instance: instance
    )

    assert_observed(:live_view_callback_duration_seconds,
      times: 2,
      labels: [callback: "mount", phase: "connected"],
      instance: instance
    )
  end

  test "failure is recorded once and subsequent callbacks remain measurable", %{
    instance: instance
  } do
    assert_raise RuntimeError, "failure", fn ->
      View.handle_event("fail", %{}, %{transport_pid: self()})
    end

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other", outcome: "failure"],
      instance: instance
    )

    assert {:noreply, _} = View.handle_event("unknown", %{}, %{transport_pid: self()})

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other", outcome: "success"],
      instance: instance
    )
  end

  test "nested callbacks each record their own outcome without publishing the action", %{
    instance: instance
  } do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:vennacor_metrics, :live_view, :callback, instance],
      fn _, _, metadata, pid -> send(pid, {:metric_event, metadata, Process.get()}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
    assert {:noreply, _} = View.handle_event("outer", %{}, %{transport_pid: self()})
    assert_receive {:metric_event, inner, inner_dictionary}
    assert_receive {:metric_event, outer, outer_dictionary}
    assert inner.action == "other"
    assert outer.action == "other"
    refute Enum.any?(inner_dictionary, fn {_, value} -> value in ["fail", "outer"] end)
    refute Enum.any?(outer_dictionary, fn {_, value} -> value in ["fail", "outer"] end)

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other", outcome: "failure"],
      instance: instance
    )

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other", outcome: "success"],
      instance: instance
    )
  end

  test "each instance applies its own action allowlist", %{instance: instance} do
    second = Instances.start(live_view: [actions: []])
    fake(instance: second)
    {:ok, view, _} = live(build_conn(), "/")
    render_hook(view, "add", %{})

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "add"],
      instance: instance
    )

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "handle_event", action: "other"],
      instance: second
    )
  end

  test "LiveView works alongside diagnostics, queue collectors and local limits" do
    instance =
      Instances.start(
        live_view: true,
        diagnostics: true,
        queue_sizes: [oban: Missing.Oban, queues: [:mail]],
        local_limits: [
          live_view_callback_duration_seconds: [
            max_series: 2,
            allowed_values: [action: ["", "other"]]
          ]
        ]
      )

    View.handle_event("unknown", %{}, %{transport_pid: self()})
    View.render(%{count: 0, socket: %{transport_pid: nil}})
    scrape = VennacorMetrics.render(instance)
    assert scrape =~ ~s(callback="handle_event",action="other",outcome="success")
    assert scrape =~ ~s(callback="render",action="",outcome="success")
    assert scrape =~ "metrics_dropped_writes_total"
    refute scrape =~ "unknown"
  end

  test "requires LiveView to be used first" do
    assert_raise RuntimeError, ~r/use VennacorMetrics.LiveView after/, fn ->
      Code.compile_string(
        "defmodule InvalidLiveViewOrder do\n  use VennacorMetrics.LiveView\n  use Phoenix.LiveView\nend"
      )
    end
  end

  test "disabled instances do not attach handlers" do
    instance = Instances.start(live_view: false)

    refute Enum.any?(
             :telemetry.list_handlers([]),
             &match?({VennacorMetrics, ^instance, :live_view}, &1.id)
           )

    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:vennacor_metrics, :live_view, :callback, instance],
      fn _, _, metadata, pid -> send(pid, {:unexpected, metadata}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
    View.handle_event("unlisted-secret", %{}, %{transport_pid: self()})
    refute_receive {:unexpected, _}, 10
  end

  test "restarting and disabling removes handlers" do
    instance = Instances.start(live_view: true)
    handler = {VennacorMetrics, instance, :live_view}
    assert Enum.count(:telemetry.list_handlers([]), &(&1.id == handler)) == 2
    stop_supervised!(instance)
    refute Enum.any?(:telemetry.list_handlers([]), &(&1.id == handler))
    start_supervised!(Instances.spec([live_view: true], instance))
    assert Enum.count(:telemetry.list_handlers([]), &(&1.id == handler)) == 2
    stop_supervised!(instance)
    start_supervised!(Instances.spec([live_view: false], instance))
    refute Enum.any?(:telemetry.list_handlers([]), &(&1.id == handler))
    fake(instance: instance)
    LiveView.join_attempt(View, :join, :success)
    View.handle_event("unknown", %{}, %{transport_pid: self()})
    assert_nothing_recorded(instance: instance)
  end

  test "render callback completes before deferred template expressions", %{instance: instance} do
    rendered = View.render(%{count: :fail, socket: %{transport_pid: nil}})

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "render", outcome: "success"],
      instance: instance
    )

    assert_raise RuntimeError, "deferred failure", fn -> rendered.dynamic.(false) end

    assert_observed(:live_view_callback_duration_seconds,
      times: 1,
      labels: [callback: "render"],
      instance: instance
    )
  end
end
