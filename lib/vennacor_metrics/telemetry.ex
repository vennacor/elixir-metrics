defmodule VennacorMetrics.Telemetry do
  @moduledoc false

  @type recorder :: (:telemetry.event_name(), map(), map() -> term())

  @doc "Attaches a function that can fail: what it raises is reported as `failure`, without its reason."
  @spec attach(atom(), term(), [:telemetry.event_name()], String.t(), recorder()) :: :ok
  def attach(instance, key, events, failure, function) do
    config = {instance, failure, function}

    :ok =
      :telemetry.attach_many(
        {VennacorMetrics, instance, key},
        events,
        &__MODULE__.handle/4,
        config
      )
  end

  @spec detach(atom()) :: :ok
  def detach(instance) do
    for %{id: {VennacorMetrics, ^instance, _} = id} <- :telemetry.list_handlers([]),
        do: :telemetry.detach(id)

    :ok
  end

  @spec handle(:telemetry.event_name(), map(), map(), {atom(), String.t(), recorder()}) :: term()
  def handle(event, measurements, metadata, {instance, failure, function}) do
    function.(event, measurements, metadata)
  catch
    _, _ -> lost(instance, failure, "callback")
  end

  def lost(instance, message, reason) do
    VennacorMetrics.Diagnostics.drop(instance, reason)
    report(instance, message)
  end

  @spec report(atom(), String.t()) :: :ok
  def report(instance, message),
    do: VennacorMetrics.mistake(%{instance: instance}, message, :report)
end
