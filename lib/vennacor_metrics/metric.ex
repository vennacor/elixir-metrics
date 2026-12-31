defmodule VennacorMetrics.Metric do
  @moduledoc false

  alias VennacorMetrics.Text

  defstruct [
    :kind,
    :name,
    :full_name,
    :help,
    :labels,
    :default_labels,
    :buckets,
    :shared,
    :max_series,
    allowed_values: %{}
  ]

  @type t :: %__MODULE__{
          kind: :counter | :gauge | :histogram,
          name: String.t(),
          full_name: String.t(),
          help: String.t(),
          labels: [String.t()],
          default_labels: [{String.t(), String.t()}],
          buckets: [number()] | nil,
          shared: boolean(),
          max_series: pos_integer() | nil,
          allowed_values: %{non_neg_integer() => MapSet.t(String.t())}
        }

  @largest 1.0e290
  @largest_shared 1.7976931348623157e308

  @doc "Checks one recording and returns its label values in the metric's order, default ones last."
  @spec check(t(), atom(), term(), term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def check(metric, operation, value, labels) do
    with :ok <- check_operation(metric, operation),
         :ok <- check_value(metric, value),
         {:ok, given} <- given(metric, labels),
         :ok <- check_labels(metric, given),
         {:ok, values} <- label_values(metric, given),
         :ok <- check_allowed(metric, values) do
      {:ok, values}
    end
  end

  defp check_operation(%{kind: kind}, :inc) when kind in [:counter, :gauge], do: :ok
  defp check_operation(%{kind: :gauge}, operation) when operation in [:dec, :set], do: :ok
  defp check_operation(%{kind: :histogram}, :observe), do: :ok

  defp check_operation(metric, operation) do
    needed =
      case operation do
        :inc -> "counter or a gauge"
        :observe -> "histogram"
        _ -> "gauge"
      end

    {:error, "metric [#{metric.name}] is a #{metric.kind}, and #{operation} needs a #{needed}"}
  end

  defp check_value(%{shared: shared} = metric, value) do
    {largest, needed} =
      if shared,
        do: {@largest_shared, "finite numbers"},
        else: {@largest, "numbers between -1e290 and 1e290"}

    cond do
      not is_number(value) or value < -largest or value > largest ->
        {:error, "metric [#{metric.name}] only takes #{needed}"}

      metric.kind == :counter and value < 0 ->
        {:error, "counter [#{metric.name}] cannot go down"}

      true ->
        :ok
    end
  end

  defp given(metric, labels) when is_map(labels),
    do: given(metric, Map.to_list(labels), true, %{})

  defp given(metric, labels), do: given(metric, labels, false, %{})

  defp given(_metric, [], _strings?, given), do: {:ok, given}

  defp given(metric, [{label, value} | rest], strings?, given)
       when is_atom(label) or (strings? and is_binary(label)) do
    label = to_string(label)

    if is_map_key(given, label),
      do: {:error, "metric [#{metric.name}]: label [#{Text.clean(label)}] is given twice"},
      else: given(metric, rest, strings?, Map.put(given, label, value))
  end

  defp given(metric, _labels, _strings?, _given),
    do: {:error, "metric [#{metric.name}]: labels must be a keyword list or a map"}

  defp check_labels(metric, given) do
    missing = Enum.reject(metric.labels, &is_map_key(given, &1))

    if missing == [] and map_size(given) == length(metric.labels) do
      :ok
    else
      needed =
        if metric.labels == [],
          do: "takes no labels",
          else: "needs the labels #{Enum.join(metric.labels, ", ")}"

      wrong =
        for {what, [_ | _] = labels} <- [
              missing: missing,
              unknown: Enum.sort(Map.keys(given) -- metric.labels)
            ],
            do: "#{what}: #{Enum.map_join(labels, ", ", &Text.clean/1)}"

      {:error, "metric [#{metric.name}] #{needed} (#{Enum.join(wrong, "; ")})"}
    end
  end

  defp check_allowed(%{allowed_values: allowed}, _) when map_size(allowed) == 0, do: :ok

  defp check_allowed(metric, values) do
    if Enum.all?(metric.allowed_values, fn {index, allowed} ->
         MapSet.member?(allowed, Enum.at(values, index))
       end),
       do: :ok,
       else: {:error, "metric [#{metric.name}]: label value is not allowed"}
  end

  defp label_values(metric, given) do
    values = for label <- metric.labels, do: {label, Text.from(given[label])}

    case List.keyfind(values, :error, 1) do
      nil ->
        {:ok,
         for({_, {:ok, text}} <- values, do: text) ++
           Enum.map(metric.default_labels, &elem(&1, 1))}

      {label, :error} ->
        {:error, "metric [#{metric.name}]: label [#{label}] cannot be turned into text"}
    end
  end
end
