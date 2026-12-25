defmodule VennacorMetrics.FixturesTest do
  use ExUnit.Case, async: true

  alias VennacorMetrics.Text

  @fixtures Path.join(__DIR__, "fixtures")

  test "the fixtures are unchanged" do
    [source | sums] = @fixtures |> Path.join("SHA256SUMS") |> File.read!() |> String.split("\n")

    assert source == "# vennacor/metrics-spec 5685cbcaa6ccb5533450abeb1efdcc2f62f17ee8"

    assert sums ==
             for(name <- ["numbers.json", "layout/writes.json"], do: "#{sum(name)}  #{name}") ++
               [""]
  end

  test "numbers are written as the standard says" do
    numbers = @fixtures |> Path.join("numbers.json") |> File.read!() |> Jason.decode!()
    assert numbers != []

    for [value, text] <- numbers do
      assert Text.number(value) == text
    end
  end

  defp sum(name) do
    content = @fixtures |> Path.join(name) |> File.read!()
    Base.encode16(:crypto.hash(:sha256, content), case: :lower)
  end
end
