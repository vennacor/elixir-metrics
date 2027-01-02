defmodule VennacorMetrics.ReadmeTest do
  use ExUnit.Case

  @readme File.read!(Path.expand("../README.md", __DIR__))

  defp blocks(text) do
    for [_, code] <- Regex.scan(~r/^```elixir\n(.*?)^```$/ms, text), do: code
  end

  defp section(name) do
    [_, section] = String.split(@readme, "\n## #{name}\n")
    section |> String.split("\n## ") |> hd()
  end

  defp samples do
    VennacorMetrics.render()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.sort()
  end

  test "the install example records a counter" do
    [dependency, example | _] = blocks(section("Install"))
    assert {{:vennacor_metrics, "~> 0.1.0"}, _} = Code.eval_string(dependency)
    {_, bindings} = Code.eval_string(example)
    assert samples() == ["jobs_total 1"]
    Supervisor.stop(bindings[:supervisor])
  end

  test "the first example gives the text it promises" do
    section = section("Local metrics")
    [metrics, children, recording | _] = blocks(section)

    Code.eval_string(metrics)
    {_, bindings} = Code.eval_string(children)
    [library | _] = bindings[:children]
    start_supervised!(library)
    Code.eval_string(recording)

    assert [promised] = Regex.run(~r/mailer_jobs_total\{.*?\} \d+/, section)
    assert promised in samples()

    assert samples() == [
             ~s(mailer_jobs_total{queue="mail",environment="production"} 3),
             ~s(mailer_open_connections{environment="production"} 3),
             ~s(mailer_send_seconds_bucket{provider="ses",environment="production",le="+Inf"} 1),
             ~s(mailer_send_seconds_bucket{provider="ses",environment="production",le="0.1"} 0),
             ~s(mailer_send_seconds_bucket{provider="ses",environment="production",le="0.5"} 1),
             ~s(mailer_send_seconds_bucket{provider="ses",environment="production",le="1"} 1),
             ~s(mailer_send_seconds_count{provider="ses",environment="production"} 1),
             ~s(mailer_send_seconds_sum{provider="ses",environment="production"} 0.2)
           ]
  end

  test "the local limits example accepts only configured queues" do
    [code] = blocks(section("Local limits"))
    {library, _} = Code.eval_string(code)
    start_supervised!(library)
    VennacorMetrics.inc(:jobs_total, queue: "mail", result: :ok)

    assert_raise ArgumentError, fn ->
      VennacorMetrics.inc(:jobs_total, queue: :unknown, result: :ok)
    end

    assert samples() == [~s(jobs_total{queue="mail",result="ok"} 1)]
  end

  test "the shared example starts, and its metrics are not served" do
    [library, recording] = blocks(section("Shared metrics"))
    {library, _} = Code.eval_string(library)
    start_supervised!(library)
    assert {:ok, _} = Code.eval_string(recording)
    assert samples() == []
  end

  test "the telemetry example counts by status, whatever the method" do
    [library | _] = blocks(section("Telemetry definitions"))
    {library, _} = Code.eval_string(library)
    start_supervised!(library)

    for method <- ["GET", "BREW"] do
      conn = %Plug.Conn{method: method, status: 200}
      :telemetry.execute([:phoenix, :endpoint, :stop], %{duration: 1}, %{conn: conn})
    end

    assert Enum.filter(samples(), &String.starts_with?(&1, "phoenix_")) ==
             [~s(phoenix_endpoint_stop_duration{status="200"} 2)]
  end

  test "the summary example records a histogram" do
    [_, example | _] = blocks(section("Telemetry definitions"))
    {definition, _} = Code.eval_string("import Telemetry.Metrics\n" <> example)
    start_supervised!({VennacorMetrics, telemetry: [definition]})

    :telemetry.execute(
      [:phoenix, :endpoint, :stop],
      %{duration: System.convert_time_unit(100, :millisecond, :native)},
      %{}
    )

    assert ~s(phoenix_endpoint_stop_duration_count 1) in samples()
  end

  test "the Erlang VM metric it names exists" do
    assert [name] = Regex.run(~r/erlang_vm_\w+/, @readme)
    start_supervised!({VennacorMetrics, metrics: [], vm_metrics: true})
    assert VennacorMetrics.render() =~ "\n#{name} "
  end

  test "plain Plug examples measure requests with the default instance" do
    start_supervised!({VennacorMetrics, http_requests: true})
    [handler, call] = blocks(section("Plain Plug requests"))

    {{router, plug}, _} =
      Code.eval_string("""
      defmodule Readme.Router do
        use Plug.Router
        plug :match
        plug :dispatch
        #{handler}
      end

      defmodule Readme.PlugExample do
        import Plug.Conn
        #{call}
      end

      {Readme.Router, Readme.PlugExample}
      """)

    assert router.call(Plug.Test.conn(:get, "/orders/1"), []).resp_body == "order"
    assert plug.call(Plug.Test.conn(:get, "/health"), []).resp_body == "ok"

    for route <- ["/orders/:id", "/health"] do
      assert ~s(http_request_duration_seconds_count{method="GET",route="#{route}",status="200"} 1) in samples()
    end
  end

  test "every example is valid Elixir" do
    for code <- blocks(@readme), do: assert(Code.string_to_quoted!(code))
  end
end
