defmodule VennacorMetrics.LiveView do
  @moduledoc """
  Opt-in measurement of LiveView callback execution.

  Add `use VennacorMetrics.LiveView` after `use Phoenix.LiveView` in each view.
  """

  alias VennacorMetrics.Definition
  alias VennacorMetrics.Telemetry

  @callback_event [:vennacor_metrics, :live_view, :callback]
  @join_event [:vennacor_metrics, :live_view, :join]

  defmacro __using__(_options) do
    quote do
      unless Phoenix.LiveView in (Module.get_attribute(__MODULE__, :behaviour) || []) do
        raise "use VennacorMetrics.LiveView after use Phoenix.LiveView"
      end

      unless Module.get_attribute(__MODULE__, :vennacor_metrics_live_view) do
        @vennacor_metrics_live_view true
        @before_compile VennacorMetrics.LiveView
      end
    end
  end

  defmacro __before_compile__(env) do
    callbacks = [mount: 3, handle_params: 3, handle_event: 3, render: 1]

    for {name, arity} <- callbacks, Module.defines?(env.module, {name, arity}) do
      args = Macro.generate_arguments(arity, env.module)

      socket =
        if name == :render,
          do: quote(do: Map.get(unquote(hd(args)), :socket)),
          else: List.last(args)

      action = if name == :handle_event, do: hd(args), else: ""

      quote do
        defoverridable [{unquote(name), unquote(arity)}]

        def unquote(name)(unquote_splicing(args)) do
          VennacorMetrics.LiveView.measure(
            __MODULE__,
            unquote(name),
            unquote(action),
            unquote(socket),
            fn ->
              super(unquote_splicing(args))
            end
          )
        end
      end
    end
  end

  @doc false
  def definitions do
    [
      Definition.histogram("live_view_callback_duration_seconds", "LiveView callback duration",
        labels: [:view, :phase, :callback, :action, :outcome]
      ),
      Definition.counter("live_view_join_attempts_total", "Confirmed LiveView join attempts",
        labels: [:view, :kind, :outcome]
      )
    ]
  end

  @doc false
  def attach(instance, _actions) do
    Telemetry.attach(
      instance,
      :live_view,
      [@callback_event ++ [instance], @join_event],
      "a LiveView measurement was not recorded",
      fn
        event, %{duration: duration}, metadata when event != @join_event ->
          action = metadata.action

          labels = [
            view: inspect(metadata.view),
            phase: metadata.phase,
            callback: metadata.callback,
            action: action,
            outcome: metadata.outcome
          ]

          VennacorMetrics.record(
            instance,
            :observe,
            "live_view_callback_duration_seconds",
            duration / System.convert_time_unit(1, :second, :native),
            labels,
            :report
          )

        @join_event, _, metadata ->
          labels = [view: inspect(metadata.view), kind: metadata.kind, outcome: metadata.outcome]

          VennacorMetrics.record(
            instance,
            :inc,
            "live_view_join_attempts_total",
            1,
            labels,
            :report
          )
      end
    )
  end

  @doc "Records an explicitly confirmed join or reconnect outcome."
  def join_attempt(view, kind, outcome)
      when is_atom(view) and kind in [:join, :reconnect] and outcome in [:success, :failure] do
    :telemetry.execute(@join_event, %{}, %{view: view, kind: kind, outcome: outcome})
  end

  @doc false
  def measure(view, callback, action, socket, function) do
    start = System.monotonic_time()

    phase =
      if is_map(socket) and Map.get(socket, :transport_pid), do: :connected, else: :disconnected

    try do
      result = function.()
      emit(start, view, callback, action, phase, :success)
      result
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        emit(start, view, callback, action, phase, :failure)
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp emit(start, view, callback, action, phase, outcome) do
    duration = System.monotonic_time() - start

    for %{id: {VennacorMetrics, instance, :live_view}, event_name: event} <-
          :telemetry.list_handlers(@callback_event),
        %{live_view: actions} when is_list(actions) <- [VennacorMetrics.Instance.config(instance)] do
      action =
        if callback == :handle_event,
          do: if(action in actions, do: action, else: "other"),
          else: ""

      :telemetry.execute(event, %{duration: duration}, %{
        view: view,
        callback: callback,
        action: action,
        phase: phase,
        outcome: outcome
      })
    end

    :ok
  end
end
