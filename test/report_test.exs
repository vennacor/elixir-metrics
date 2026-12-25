defmodule VennacorMetrics.ReportTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias VennacorMetrics.Report

  setup do
    table = :"reports_#{System.unique_integer([:positive])}"
    Report.create_table(table)
    %{table: table}
  end

  defp logged?(message, now, table) do
    capture_log(fn -> assert Report.report(message, now, table) == :ok end) =~ message
  end

  test "logs each message at most once an hour", %{table: table} do
    assert logged?("hourly one", 0, table)
    refute logged?("hourly one", 3599, table)
    assert logged?("hourly two", 3599, table)
    assert logged?("hourly one", 3600, table)
    refute logged?("hourly one", 7199, table)
  end

  test "logs as an error", %{table: table} do
    assert capture_log(fn -> Report.report("error level", 0, table) end) =~ "[error]"
  end

  test "remembers 1000 messages and drops new ones until some are an hour old", %{table: table} do
    capture_log(fn ->
      for number <- 1..999, do: Report.report("message #{number}", 0, table)
      Report.report("message 1000", 10, table)
    end)

    refute logged?("one too many", 3599, table)
    assert :ets.info(table, :size) == 1000

    assert logged?("one too many", 3600, table)
    assert :ets.info(table, :size) == 2
    refute logged?("message 1000", 3600, table)
  end

  test "logs a message once when many processes report it", %{table: table} do
    for now <- [0, 3600] do
      log =
        capture_log(fn ->
          1..50
          |> Task.async_stream(fn _ -> Report.report("at once", now, table) end,
            max_concurrency: 50
          )
          |> Stream.run()
        end)

      assert length(String.split(log, "at once")) == 2
    end
  end

  test "logs everything when its table is missing" do
    assert logged?("no table", 0, :missing_reports)
    assert logged?("no table", 0, :missing_reports)
  end

  test "a mistake raises or is reported, by the setting" do
    assert_raise ArgumentError, "raised mistake", fn ->
      Report.mistake(%{mistakes: :raise}, "raised mistake")
    end

    log =
      capture_log(fn ->
        assert Report.mistake(%{mistakes: :report}, "reported mistake") == :ok
      end)

    assert log =~ "reported mistake"
  end
end
