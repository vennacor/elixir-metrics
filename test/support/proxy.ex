defmodule VennacorMetrics.Proxy do
  alias VennacorMetrics.Stub
  alias VennacorMetrics.TestRedis

  @doc "A `Stub` whose answer function can run the command in Redis with `run`."
  def start(redis, answer) do
    Stub.start(fn connection, index, command ->
      answer.(connection, index, fn -> run(redis, command) end)
    end)
  end

  defp run(_redis, ["AUTH" | _]), do: "+OK\r\n"
  defp run(redis, command), do: redis.connection |> Redix.command(command) |> elem(1) |> encode()

  defp encode(%Redix.Error{message: message}), do: "-#{message}\r\n"
  defp encode(number) when is_integer(number), do: ":#{number}\r\n"
  defp encode(text) when is_binary(text), do: "$#{byte_size(text)}\r\n#{text}\r\n"
  defp encode(list), do: "*#{length(list)}\r\n#{Enum.map_join(list, &encode/1)}"

  @doc "The sum of the counter or histogram `name` over all of its series."
  def total(%TestRedis{} = redis, name, kind \\ "counter") do
    hash = redis |> TestRedis.dump() |> Map.get(TestRedis.key(redis, ":#{kind}:#{name}"), %{})

    hash
    |> Enum.filter(fn {field, _} -> String.starts_with?(field, ["[", ~S({"b":"sum")]) end)
    |> Enum.map(fn {_, value} -> value |> Float.parse() |> elem(0) end)
    |> Enum.sum()
  end
end
