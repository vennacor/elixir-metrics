defmodule VennacorMetrics.Report do
  @moduledoc false
  require Logger

  @hour 3600
  @limit 1000
  @logging {__MODULE__, :logging}

  @spec create_table(atom()) :: atom()
  def create_table(table \\ __MODULE__), do: :ets.new(table, [:named_table, :public])

  @spec report(String.t(), integer(), atom()) :: :ok
  def report(message, now \\ System.monotonic_time(:second), table \\ __MODULE__) do
    if not Process.get(@logging, false) and remember(table, message, now), do: log(message)
    :ok
  end

  @spec mistake(%{mistakes: :raise | :report}, String.t()) :: :ok
  def mistake(%{mistakes: :raise}, message), do: raise(ArgumentError, message)
  def mistake(%{mistakes: :report}, message), do: report(message)

  # A log handler that reports would otherwise call itself without end.
  defp log(message) do
    Process.put(@logging, true)
    Logger.error(message)
  after
    Process.delete(@logging)
  end

  defp remember(table, message, now) do
    case :ets.lookup(table, message) do
      [{_message, at}] when now - at < @hour ->
        false

      earlier ->
        Enum.each(earlier, &:ets.delete_object(table, &1))
        room?(table, now) and :ets.insert_new(table, {message, now})
    end
  rescue
    ArgumentError -> true
  end

  defp room?(table, now) do
    if :ets.info(table, :size) >= @limit do
      :ets.select_delete(table, [{{:_, :"$1"}, [{:"=<", :"$1", now - @hour}], [true]}])
    end

    :ets.info(table, :size) < @limit
  end
end
