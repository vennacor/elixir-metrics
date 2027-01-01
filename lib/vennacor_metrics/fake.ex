defmodule VennacorMetrics.Fake do
  @moduledoc false

  @table __MODULE__

  @type t :: {instance :: atom(), owner :: pid()}
  @type call :: %{
          operation: atom(),
          name: String.t(),
          value: number(),
          labels: %{String.t() => String.t()}
        }

  @spec create_table() :: atom()
  def create_table,
    do: :ets.new(@table, [:named_table, :public, :ordered_set, write_concurrency: true])

  @doc "Starts a fake for the calling process, or keeps the one it has."
  @spec start(atom(), boolean()) :: :ok | {:error, :global_active}
  def start(instance, global?) do
    :persistent_term.put({@table, instance}, true)

    if global? and not :ets.insert_new(@table, {{:global, instance}, self()}) do
      {:error, :global_active}
    else
      :ets.insert_new(@table, {{:fake, {instance, self()}}, %{}})
      :ok
    end
  end

  @doc "Removes everything about a fake and returns the mistakes that could not raise."
  @spec stop(t()) :: [String.t()]
  def stop({instance, owner} = fake) do
    :ets.delete(@table, {:fake, fake})
    :ets.delete_object(@table, {{:global, instance}, owner})
    mistakes = select(:mistake, fake)
    for kind <- [:call, :mistake], do: :ets.match_delete(@table, {{kind, fake, :_}, :_})
    Enum.uniq(mistakes)
  rescue
    ArgumentError -> []
  end

  @doc "Finds the fake that the calling process belongs to."
  @spec find(atom()) :: t() | nil
  def find(instance) do
    if :persistent_term.get({@table, instance}, false), do: search(instance)
  end

  @spec record(t(), atom(), VennacorMetrics.Metric.t(), number(), [String.t()]) :: :ok
  def record(fake, :dec, metric, value, label_values),
    do: record(fake, :inc, metric, -value, label_values)

  def record(fake, operation, metric, value, label_values) do
    labels = metric.labels |> Enum.zip(label_values) |> Map.new()
    keep(:call, fake, %{operation: operation, name: metric.name, value: value, labels: labels})
  end

  def series(fake), do: :ets.lookup_element(@table, {:fake, fake}, 2, %{})

  def put_series(fake, series), do: :ets.update_element(@table, {:fake, fake}, {2, series})

  @spec add_mistake(t(), String.t()) :: :ok
  def add_mistake(fake, message), do: keep(:mistake, fake, message)

  @spec calls(t()) :: [call()]
  def calls(fake), do: select(:call, fake)

  defp search(instance) do
    related = [Process.get(:"$callers"), Process.get(:"$ancestors")]

    Enum.find_value([self() | Enum.flat_map(related, &List.wrap/1)], fn process ->
      fake = {instance, if(is_atom(process), do: Process.whereis(process), else: process)}
      if :ets.member(@table, {:fake, fake}), do: fake
    end) || global(instance)
  rescue
    ArgumentError -> nil
  end

  defp global(instance) do
    case :ets.lookup(@table, {:global, instance}) do
      [{_, owner}] -> {instance, owner}
      [] -> nil
    end
  end

  # The test can end while another process is still recording.
  defp keep(kind, fake, content) do
    key = {kind, fake, System.unique_integer([:monotonic])}
    :ets.insert(@table, {key, content})
    if not :ets.member(@table, {:fake, fake}), do: :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp select(kind, fake),
    do: :ets.select(@table, [{{{kind, fake, :_}, :"$1"}, [], [:"$1"]}])
end
