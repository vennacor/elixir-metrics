Mix.install([
  {:vennacor_metrics, path: Path.expand("../..", __DIR__)},
  {:telemetry_metrics_prometheus_core, "1.2.1"}
])

defmodule Scrape do
  def combine(legacy, added, definitions) do
    {old, old_samples} = parse(legacy)
    {new, new_samples} = parse(added)

    reserved =
      for metric <- definitions do
        name =
          metric.name
          |> Enum.join("_")
          |> String.replace(~r/[^a-zA-Z0-9_]/, "")
          |> String.replace(~r/^[^a-zA-Z]+/, "")

        type =
          case metric do
            %Telemetry.Metrics.Distribution{} -> "histogram"
            %Telemetry.Metrics.Counter{} -> "counter"
            %Telemetry.Metrics.LastValue{} -> "gauge"
            _ -> throw(:conflict)
          end

        {name, type}
      end

    check(old -- reserved == [])
    all = names(reserved ++ new)
    check(Enum.uniq(all) == all)
    {:ok, legacy <> "\n" <> added, Map.merge(old_samples, new_samples)}
  catch
    :conflict -> :conflict
  end

  defp names(families) do
    Enum.flat_map(families, fn
      {n, "histogram"} -> [n, n <> "_bucket", n <> "_count", n <> "_sum"]
      {n, "summary"} -> [n, n <> "_count", n <> "_sum"]
      {n, _} -> [n]
    end)
  end

  def parse(text) do
    lines = String.split(text, "\n", trim: true)
    {headers, samples} = Enum.split_with(lines, &String.starts_with?(&1, "#"))

    types =
      for "# TYPE " <> rest <- headers do
        case String.split(rest) do
          [name, kind] -> {name, kind}
          _ -> throw(:conflict)
        end
      end

    help = for "# HELP " <> rest <- headers, do: hd(String.split(rest, " ", parts: 2))
    check(length(headers) == length(types) + length(help))
    check(Enum.sort(help) == Enum.sort(Enum.map(types, &elem(&1, 0))))
    allowed = names(types)
    check(allowed == Enum.uniq(allowed))

    series = Enum.map(samples, &sample(&1, allowed))
    values = Map.new(series)
    check(map_size(values) == length(series))
    {types, values}
  end

  defp sample(line, allowed) do
    case Regex.run(~r/^(\w+)(?:\{([^{}]+)\})? (\d+(?:\.\d+)?)$/, line) do
      [_, name, labels, value] ->
        check(name in allowed)
        tags = String.split(labels, ",", trim: true)
        check(Enum.all?(tags, &Regex.match?(~r/^\w+="[\w:.\/+]*"$/, &1)))
        {{name, Enum.sort(tags)}, value}

      _ ->
        throw(:conflict)
    end
  end

  defp check(false), do: throw(:conflict)
  defp check(true), do: :ok
end

defmodule Adoption do
  import ExUnit.Assertions
  import VennacorMetrics.Definition
  alias TelemetryMetricsPrometheus.Core

  def run do
    {{[duration, requests | _], [event | _]}, _} = Code.eval_file("pevren_metrics.exs", __DIR__)
    vm = Telemetry.Metrics.last_value("erlang.vm.processes")
    metrics = [duration, requests, vm]
    child = {Core, metrics: metrics, start_async: false}
    {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)

    {:ok, occupied} =
      VennacorMetrics.start_link(metrics: [counter(:pevren_http_request_count, "Taken")])

    assert :conflict = Scrape.combine(Core.scrape(), VennacorMetrics.render(), metrics)
    emit(event)
    emit(event)
    assert :conflict = Scrape.combine(Core.scrape(), VennacorMetrics.render(), metrics)
    :ok = Supervisor.stop(occupied)
    before = Core.scrape()
    {_, prior} = Scrape.parse(before)
    tags = [~s(route="/pages/:id"), ~s(status="200")]
    requests = {"pevren_http_request_count", tags}
    assert prior[requests] == "2"
    assert prior[{"pevren_http_request_duration_milliseconds_count", tags}] == "2"
    assert prior[{"erlang_vm_processes", []}]

    {:ok, instance} = VennacorMetrics.start_link(metrics: [counter(:jobs_total, "Jobs")])
    VennacorMetrics.inc(:jobs_total)
    scrape = fn -> Scrape.combine(Core.scrape(), VennacorMetrics.render(), metrics) end

    for _ <- 1..2 do
      assert {:ok, text, samples} = scrape.()
      assert {_, ^samples} = Scrape.parse(text)
      assert samples == Map.put(prior, {"jobs_total", []}, "1")
    end

    assert :conflict = Scrape.combine(before, before, metrics)

    for unsupported <- [
          Telemetry.Metrics.sum("jobs.bytes"),
          Telemetry.Metrics.summary("jobs.wait")
        ] do
      assert :conflict = Scrape.combine(before, VennacorMetrics.render(), [unsupported | metrics])
    end

    for bad <- ["# HELP jobs_total Again\n", "# TYPE jobs_total counter\n", "jobs_total 9\n"] do
      assert :conflict = Scrape.combine(before, VennacorMetrics.render() <> bad, metrics)
    end

    assert :conflict =
             Scrape.combine(
               before <> ~s(pevren_http_request_count{status="200",route="/pages/:id"} 9\n),
               "",
               metrics
             )

    for suffix <- ~w(bucket count sum) do
      name = "pevren_http_request_duration_milliseconds_#{suffix}"
      assert :conflict = Scrape.combine("", "# HELP #{name} X\n# TYPE #{name} gauge\n", metrics)
      occupied = Telemetry.Metrics.counter("jobs.#{suffix}")
      assert :conflict = Scrape.combine("", "# HELP jobs X\n# TYPE jobs histogram\n", [occupied])
    end

    assert {_, ^prior} = Scrape.parse(Core.scrape())

    pid = Process.whereis(:prometheus_metrics)
    :ok = Supervisor.terminate_child(sup, :prometheus_metrics)
    {:ok, next} = Supervisor.restart_child(sup, :prometheus_metrics)
    refute next == pid
    emit(event)
    assert {:ok, _, after_restart} = scrape.()

    assert after_restart[requests] == "1"
    assert after_restart[{"erlang_vm_processes", []}]
    assert after_restart[{"jobs_total", []}] == "1"
    :ok = Supervisor.stop(instance)
    assert {_, remaining} = Scrape.parse(Core.scrape())
    assert remaining == Map.delete(after_restart, {"jobs_total", []})

    IO.puts(
      "Core requests 2 -> 2 -> 2 -> 1 after restart -> 1 after rollback. Jobs 1 -> 1 -> 1 -> absent."
    )
  end

  defp emit({event, measurements, metadata}) do
    :telemetry.execute(event, measurements, metadata)
    :telemetry.execute([:erlang, :vm], %{processes: :erlang.system_info(:process_count)}, %{})
  end
end

Adoption.run()
