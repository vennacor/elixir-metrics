defmodule VennacorMetrics.Telemetry.Definitions do
  @moduledoc false

  import VennacorMetrics.Settings, only: [ensure: 2, exportable?: 1, invalid: 1]

  alias Telemetry.Metrics
  alias VennacorMetrics.Definition
  alias VennacorMetrics.Report
  alias VennacorMetrics.Telemetry
  alias VennacorMetrics.Text

  @kinds [Metrics.Counter, Metrics.Sum, Metrics.LastValue, Metrics.Distribution]

  def select(definitions, subscriptions, namespace) do
    selected = Enum.filter(definitions, &selected?/1)

    for summary <- selected do
      metric = name(summary)

      ensure(
        summary.reporter_options[:buckets] != nil,
        "telemetry summary [#{Text.clean(metric)}] requires explicit buckets"
      )

      duplicates =
        Enum.count(definitions, fn
          %module{} = other when module in @kinds or module == Metrics.Summary ->
            (module != Metrics.Summary or selected?(other)) and
              name(other) == metric and other.event_name == summary.event_name

          _ ->
            false
        end)

      builtin_duplicate? =
        Enum.any?(subscriptions, fn {builtin, events} ->
          exported = if namespace == "", do: builtin, else: namespace <> "_" <> builtin
          exported == metric and summary.event_name in events
        end)

      ensure(
        duplicates == 1 and not builtin_duplicate?,
        "telemetry summary [#{Text.clean(metric)}] has duplicate subscriptions"
      )
    end

    Enum.map(definitions, fn definition ->
      if selected?(definition),
        do: struct(Metrics.Distribution, Map.from_struct(definition)),
        else: definition
    end)
  end

  defp selected?(%Metrics.Summary{reporter_options: options}),
    do: options[:prometheus_type] == :histogram

  defp selected?(_), do: false

  @doc "Turns definitions into those of this library, without the summaries."
  @spec convert([term()]) :: [Definition.t()]
  def convert(definitions) do
    for definition <- definitions, not summary?(definition), do: convert_one(definition)
  end

  @spec attach(atom(), [struct()]) :: :ok
  def attach(instance, definitions) do
    {summaries, definitions} = Enum.split_with(definitions, &summary?/1)

    if summaries != [] do
      names = summaries |> Enum.map(&Text.clean(name(&1))) |> Enum.uniq() |> Enum.join(", ")
      Report.report("telemetry summaries are not supported and were skipped: #{names}")
    end

    for {definition, index} <- Enum.with_index(definitions) do
      name = name(definition)
      failure = "telemetry metric [#{name}] lost a value: one of its functions failed"

      record = fn _event, measurements, metadata ->
        if keep?(definition.keep, metadata, measurements),
          do: record(instance, name, definition, measurements, metadata)
      end

      Telemetry.attach(instance, index, [definition.event_name], failure, record)
    end

    :ok
  end

  defp convert_one(%module{} = definition) when module in @kinds do
    name = name(definition)

    ensure(
      is_list(definition.tags),
      "metric [#{Text.clean(name)}]: tags must be a list, because labels must be known at start"
    )

    buckets = definition.reporter_options[:buckets]
    kind = kind(definition, name)

    %Definition{
      kind: kind,
      name: name,
      help: help(definition.description),
      options:
        [labels: definition.tags] ++
          if(kind == :histogram and buckets != nil, do: [buckets: buckets], else: [])
    }
  end

  defp convert_one(_other), do: invalid("telemetry can only hold Telemetry.Metrics definitions")

  defp help(nil), do: ""

  defp help(description) do
    for character <- String.codepoints(description),
        into: "",
        do: if(exportable?(character), do: character, else: "?")
  end

  defp kind(%Metrics.Counter{}, _name), do: :counter
  defp kind(%Metrics.LastValue{}, _name), do: :gauge
  defp kind(%Metrics.Distribution{}, _name), do: :histogram

  defp kind(%Metrics.Sum{reporter_options: options}, name) do
    case options[:prometheus_type] do
      type when type in [nil, :counter] ->
        :counter

      :gauge ->
        :gauge

      _ ->
        invalid(
          "telemetry metric [#{Text.clean(name)}]: prometheus_type must be :counter or :gauge"
        )
    end
  end

  defp summary?(definition), do: is_struct(definition, Metrics.Summary)

  defp name(definition), do: Enum.join(definition.name, "_")

  defp keep?(nil, _metadata, _measurements), do: true
  defp keep?(keep, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)
  defp keep?(keep, metadata, measurements), do: keep.(metadata, measurements)

  defp record(instance, name, definition, measurements, metadata) do
    case value(definition, measurements, metadata) do
      nil ->
        :ok

      value when is_number(value) ->
        tags = definition.tag_values.(metadata)

        case Enum.reject(definition.tags, &is_map_key(tags, &1)) do
          [] ->
            labels = Map.take(tags, definition.tags)
            VennacorMetrics.record(instance, operation(definition), name, value, labels, :report)

          missing ->
            lost(instance, name, "the event had no tag [#{Enum.join(missing, ", ")}]")
        end

      _ ->
        lost(instance, name, "it was not a number")
    end
  end

  defp value(%Metrics.Counter{}, _measurements, _metadata), do: 1

  defp value(%{measurement: measurement}, measurements, metadata) do
    case measurement do
      function when is_function(function, 1) -> function.(measurements)
      function when is_function(function, 2) -> function.(measurements, metadata)
      key -> measurements[key]
    end
  end

  defp operation(%Metrics.LastValue{}), do: :set
  defp operation(%Metrics.Distribution{}), do: :observe
  defp operation(_counter_or_sum), do: :inc

  defp lost(instance, name, reason),
    do: Telemetry.lost(instance, "telemetry metric [#{name}] lost a value: #{reason}", "invalid")
end
