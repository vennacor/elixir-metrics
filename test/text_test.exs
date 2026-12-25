defmodule VennacorMetrics.TextTest do
  use ExUnit.Case, async: true

  alias VennacorMetrics.Text

  defmodule Raising do
    defstruct []
    defimpl(String.Chars, do: def(to_string(_), do: raise("secret")))
  end

  defmodule Exiting do
    defstruct []
    defimpl(String.Chars, do: def(to_string(_), do: exit(:secret)))
  end

  defmodule NotText do
    defstruct []
    defimpl(String.Chars, do: def(to_string(_), do: 1))
  end

  test "replaces invalid UTF-8 and cuts to 200 code points" do
    cases = [
      {"plain", "plain"},
      {"", ""},
      {"é😀\0", "é😀\0"},
      {"a\uFFFDb", "a\uFFFDb"},
      {"a\xE2\x82", "a?"},
      {"\xE2\x82b", "?b"},
      {"\xE2\x82\xE2\x82", "??"},
      {"\xF0\x9F\x98", "?"},
      {"\xC0\xAF", "??"},
      {"\xED\xA0\x80", "???"},
      {"\xF5\x80", "??"},
      {"\x80\x80a", "??a"},
      {String.duplicate("😀", 200), String.duplicate("😀", 200)},
      {String.duplicate("😀", 201), String.duplicate("😀", 200)},
      {String.duplicate("e\u0301", 101), String.duplicate("e\u0301", 100)},
      {String.duplicate("\xFF", 201), String.duplicate("?", 200)}
    ]

    for {given, expected} <- cases do
      assert Text.clean(given) == expected
    end
  end

  test "does not read a large text to its end" do
    large = String.duplicate("\xFF", 5_000_000)
    {:reductions, before} = Process.info(self(), :reductions)
    assert Text.clean(large) == String.duplicate("?", 200)
    {:reductions, later} = Process.info(self(), :reductions)
    assert later - before < 100_000
  end

  test "does not keep the text it was cut from" do
    large = String.duplicate("a", 100_000)

    assert large |> Text.clean() |> :binary.referenced_byte_size() == 200
    assert large |> binary_part(0, 100) |> Text.clean() |> :binary.referenced_byte_size() == 100
  end

  test "turns label values into text" do
    cases = [
      {"mail", "mail"},
      {:mail, "mail"},
      {nil, ""},
      {true, "true"},
      {false, "false"},
      {3, "3"},
      {0.5, "0.5"},
      {~c"mail", "mail"},
      {~D[2026-01-02], "2026-01-02"},
      {"a\xFF", "a?"}
    ]

    for {given, expected} <- cases do
      assert Text.from(given) == {:ok, expected}
    end
  end

  test "refuses label values that are not text" do
    for value <- [
          %Raising{},
          %Exiting{},
          %NotText{},
          %{},
          {1, 2},
          self(),
          [1 | 2],
          [0x110000],
          <<1::3>>
        ] do
      assert Text.from(value) == :error
    end
  end
end
