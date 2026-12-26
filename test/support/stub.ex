defmodule VennacorMetrics.Stub do
  @moduledoc """
  A server for one test. The answer function gets the number of the connection, the number of
  the command in it, and the command. It returns bytes, `{:last, bytes}` or `:hang_up`. The test process is told
  when a connection has ended.
  """
  import ExUnit.Callbacks

  defstruct [:url, :address, :commands]

  def start(answer) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    commands = start_supervised!({Agent, fn -> [] end}, id: make_ref())
    serve = {answer, commands, test}

    server =
      start_supervised!({Task, fn -> accept(listener, 0, serve) end}, id: make_ref())

    :ok = :gen_tcp.controlling_process(listener, server)

    %__MODULE__{
      url: "redis://user:secret@127.0.0.1:#{port}",
      address: "127.0.0.1:#{port}",
      commands: commands
    }
  end

  @doc "An address that refuses connections. Its port stays taken, so no other server gets it."
  def closed do
    {:ok, socket} = :socket.open(:inet, :stream)
    :ok = :socket.bind(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
    {:ok, %{port: port}} = :socket.sockname(socket)
    on_exit(fn -> :socket.close(socket) end)
    %{url: "redis://user:secret@127.0.0.1:#{port}"}
  end

  @doc "The names of the commands of each connection."
  def commands(stub) do
    stub.commands
    |> Agent.get(&Enum.reverse/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map(fn {_, names} -> Enum.join(names, " ") end)
  end

  defp accept(listener, number, serve) do
    {:ok, socket} = :gen_tcp.accept(listener)

    handler =
      spawn_link(fn ->
        receive do: (:go -> serve(socket, number, 0, serve))
      end)

    :ok = :gen_tcp.controlling_process(socket, handler)
    send(handler, :go)
    accept(listener, number + 1, serve)
  end

  defp serve(socket, number, index, {answer, commands, test} = serve) do
    with {:ok, command} <- read(socket),
         :ok <- Agent.update(commands, &[{number, hd(command)} | &1]),
         reply when is_binary(reply) <- answer.(number, index, command),
         :ok <- :gen_tcp.send(socket, reply) do
      serve(socket, number, index + 1, serve)
    else
      ending ->
        with {:last, reply} <- ending, do: :gen_tcp.send(socket, reply)
        :gen_tcp.close(socket)
        send(test, {:connection_ended, number})
    end
  end

  defp read(socket) do
    with {:ok, "*" <> count} <- line(socket), do: read(socket, number(count), [])
  end

  defp read(_socket, 0, parts), do: {:ok, Enum.reverse(parts)}

  defp read(socket, count, parts) do
    with {:ok, "$" <> size} <- line(socket),
         size = number(size),
         :ok = :inet.setopts(socket, packet: :raw),
         {:ok, part} <- :gen_tcp.recv(socket, size + 2),
         do: read(socket, count - 1, [binary_part(part, 0, size) | parts])
  end

  defp line(socket) do
    with :ok <- :inet.setopts(socket, packet: :line), do: :gen_tcp.recv(socket, 0)
  end

  defp number(line), do: line |> String.trim() |> String.to_integer()
end
