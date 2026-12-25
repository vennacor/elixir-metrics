defmodule VennacorMetrics.TestRedis do
  import ExUnit.Callbacks

  defstruct [:url, :prefix, :connection]

  def start(database \\ 0) do
    uri = "REDIS_URL" |> System.fetch_env!() |> URI.parse()
    url = URI.to_string(%{uri | path: "/#{database}"})
    connection = start_supervised!({Redix, {url, sync_connect: true}}, id: make_ref())
    prefix = "test-#{Base.encode16(:crypto.strong_rand_bytes(8))}:"
    redis = %__MODULE__{url: url, prefix: prefix, connection: connection}

    on_exit(fn ->
      {:ok, connection} = Redix.start_link(url)
      redis = %{redis | connection: connection}
      for key <- keys(redis), do: run(redis, ["DEL", key])
      Redix.stop(connection)
    end)

    redis
  end

  def run(redis, command), do: Redix.command!(redis.connection, command)
  def key(redis, rest), do: "{#{redis.prefix}}#{rest}"
  def keys(redis), do: run(redis, ["KEYS", key(redis, "*")])
  def dump(redis), do: Map.new(keys(redis), &{&1, content(redis, &1)})

  defp content(redis, key) do
    case run(redis, ["TYPE", key]) do
      "string" -> run(redis, ["GET", key])
      "list" -> run(redis, ["LRANGE", key, 0, -1])
      "set" -> redis |> run(["SMEMBERS", key]) |> Enum.sort()
      "zset" -> redis |> run(["ZRANGE", key, 0, -1, "WITHSCORES"]) |> pairs()
      "hash" -> redis |> run(["HGETALL", key]) |> pairs()
    end
  end

  defp pairs(list), do: list |> Enum.chunk_every(2) |> Map.new(&List.to_tuple/1)
end
