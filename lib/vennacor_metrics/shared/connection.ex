defmodule VennacorMetrics.Shared.Connection do
  @moduledoc false

  alias VennacorMetrics.Shared
  alias VennacorMetrics.Text

  @path Path.join(__DIR__, "write.lua")
  @external_resource @path
  @script File.read!(@path)
  @sha :sha |> :crypto.hash(@script) |> Base.encode16(case: :lower)

  @late "Redis did not answer in time"
  @failed "the connection to Redis failed"
  @day :timer.hours(24)

  @type entry :: %{
          metric: Shared.definition(),
          member: String.t(),
          sum: float(),
          buckets: [non_neg_integer()] | nil
        }
  @type outcome ::
          :stored | :limit | :differs | {:layout, String.t()} | {:failed, String.t()}

  @spec ready(pid() | nil, Shared.t(), integer()) :: {:ok, pid()} | {:error, String.t()}
  def ready(connection, settings, deadline) do
    case load(connection, settings, deadline) do
      {:error, @failed} when connection != nil -> load(nil, settings, deadline)
      result -> result
    end
  end

  @doc "Stores totals. `:unsent` means that Redis got none of them, `:error` that it may have."
  @spec write(pid(), [entry()], integer(), integer()) ::
          {:ok, [outcome()]} | {:unsent, String.t()} | {:error, String.t()}
  def write(connection, entries, unix, deadline) do
    commands = Enum.map(entries, &command(&1, unix))

    with {:ok, replies} <- pipeline(connection, commands, deadline) do
      outcomes = Enum.map(replies, &outcome/1)
      if :unexpected in outcomes, do: fail(connection, @failed), else: {:ok, outcomes}
    end
  end

  @spec late() :: String.t()
  def late, do: @late

  @spec close(pid() | nil) :: :ok
  def close(nil), do: :ok

  def close(connection) do
    monitor = Process.monitor(connection)
    Process.exit(connection, :kill)

    receive do
      {:DOWN, ^monitor, _, _, _} -> :ok
    end

    Process.unlink(connection)

    receive do
      {:EXIT, ^connection, _} -> :ok
    after
      0 -> :ok
    end
  end

  @doc false
  def expire(name, owner) do
    connection = Process.whereis(name)
    if connection && Process.alive?(owner), do: Process.exit(connection, :kill)
  end

  @doc false
  def password(address) do
    # Redix asks for the password in the process whose crash report would show the address.
    Logger.put_process_level(self(), :none)
    address.().password
  end

  # Redix registers its name through these functions in its own process, before it connects.
  @doc false
  def register_name(name, connection) do
    Logger.put_process_level(connection, :none)
    if Process.register(connection, name), do: :yes
  end

  @doc false
  def unregister_name(name), do: Process.unregister(name)

  @doc false
  def whereis_name(name), do: Process.whereis(name) || :undefined

  defp load(nil, settings, deadline) do
    with {:ok, connection} <- connect(settings, deadline),
         do: load(connection, settings, deadline)
  end

  defp load(connection, _settings, deadline) do
    case pipeline(connection, [["SCRIPT", "LOAD", @script]], deadline) do
      {:ok, [%Redix.Error{message: message}]} -> fail(connection, answer(message))
      {:ok, _} -> {:ok, connection}
      {_, message} -> {:error, message}
    end
  end

  defp connect(settings, deadline) do
    left = left(deadline)
    if left > 0, do: connect(settings, deadline, left), else: {:error, @late}
  end

  defp connect(%{name: name} = settings, deadline, left) do
    address = settings.address.()
    # Redix's own timeout starts again with every step and does not cover the lookup of the host.
    {:ok, timer} = :timer.apply_after(left, __MODULE__, :expire, [name, self()])
    result = start(address, settings, left)
    :timer.cancel(timer)

    with {:error, reason} <- result do
      if address.password && login?(reason, address.database),
        do: {:error, "Redis refused the login"},
        else: {:error, problem(reason, deadline)}
    end
  end

  defp start(address, settings, left) do
    options = [
      host: address.host,
      port: address.port,
      password: {__MODULE__, :password, [settings.address]},
      name: {:via, __MODULE__, settings.name},
      timeout: left,
      sync_connect: true,
      exit_on_disconnection: false,
      backoff_initial: @day,
      backoff_max: @day,
      # Without `linger`, a closed socket stays until the server has read everything.
      socket_opts: [linger: {true, 0}] ++ if(address.host =~ ":", do: [:inet6], else: [])
    ]

    options = if address.username, do: [username: address.username] ++ options, else: options
    options = if address.database > 0, do: [database: address.database] ++ options, else: options

    with {:error, %Redix.ConnectionError{reason: reason}} <- Redix.start_link(options),
         do: {:error, reason}
  catch
    :exit, reason -> {:error, reason}
  end

  defp pipeline(connection, commands, deadline) do
    left = left(deadline)

    with {:time, true} <- {:time, left > 0},
         {:alive, true} <- {:alive, Process.alive?(connection)},
         {:ok, replies} <- Redix.pipeline(connection, commands, timeout: left) do
      {:ok, replies}
    else
      {:time, false} ->
        unsent(connection, @late)

      {:alive, false} ->
        unsent(connection, problem(:noproc, deadline))

      # Redix had lost the connection before it got the commands.
      {:error, %{reason: :closed}} ->
        unsent(connection, problem(:closed, deadline))

      {:error, %{reason: reason}} ->
        fail(connection, problem(reason, deadline))
    end
  catch
    :exit, reason ->
      fail(connection, problem(reason, deadline))
  end

  defp unsent(connection, message) do
    close(connection)
    {:unsent, message}
  end

  defp fail(connection, message) do
    close(connection)
    {:error, message}
  end

  defp left(deadline), do: deadline - System.monotonic_time(:millisecond)

  defp command(%{metric: metric, member: member} = entry, unix) do
    ["EVALSHA", @sha, 4] ++
      metric.keys ++
      [metric.limit, unix, member, metric.meta] ++ totals(entry)
  end

  defp totals(%{buckets: nil} = entry), do: [entry.member, Text.number(entry.sum)]

  defp totals(%{member: member} = entry) do
    counts =
      for {field, count} <- Enum.zip(entry.metric.buckets, entry.buckets),
          count > 0,
          part <- [field <> member <> "}", count],
          do: part

    [~S({"b":"sum","labelValues":) <> member <> "}", Text.number(entry.sum) | counts]
  end

  defp outcome(1), do: :stored
  defp outcome(0), do: :limit
  defp outcome(-1), do: :differs
  defp outcome(%Redix.Error{message: message}), do: {:failed, answer(message)}

  defp outcome([-2, version]) when is_binary(version) do
    {:layout,
     "the store has layout version [#{Text.clean(version)}], " <>
       "which this version of elixir-metrics does not support"}
  end

  defp outcome([-3, message]) when is_binary(message),
    do: {:layout, "could not read the layout version: " <> answer(message)}

  defp outcome(_reply), do: :unexpected

  # Redix does not tell a refused AUTH from a refused SELECT, which is only sent for a database.
  defp login?(%Redix.Error{message: "ERR " <> text}, database) do
    [text | _] = String.split(text, ", with args", parts: 2)
    database == 0 or not (text =~ ~r/DB index|SELECT/i)
  end

  defp login?(_reason, _database), do: false

  # Leaves out the text of an unknown reason, which can contain the address.
  defp problem(reason, deadline) do
    case {left(deadline) > 0, reason} do
      {false, _} -> @late
      {_, reason} when reason in [:timeout, :etimedout] -> @late
      {_, %Redix.Error{message: message}} -> answer(message)
      {_, :econnrefused} -> "connection refused"
      {_, :nxdomain} -> "the Redis host was not found"
      _ -> @failed
    end
  end

  # Hides the user name and the arguments that Redis repeats in some errors.
  defp answer(text) do
    [text | _] = String.split(text, ", with args", parts: 2)

    text =
      cond do
        text =~ "permission" or text =~ "The user executing" ->
          "the user has no permission for a command or key"

        String.starts_with?(text, "ERR ") ->
          text

        true ->
          text |> String.split(" ", parts: 2) |> hd()
      end

    "Redis answered: " <> String.trim_trailing(text, " ")
  end
end
