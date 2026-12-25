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

  test "writes numbers with the fewest digits" do
    for {number, text} <- [
          {0, "0"},
          {1, "1"},
          {-0.25, "-0.25"},
          {123.456, "123.456"},
          {1200, "1200"},
          {10_000_000_000_000_000_905_969_664, "1.0e+25"},
          {1.25e-5, "1.25e-5"}
        ] do
      assert Text.number(number) == text
    end
  end

  test "writes JSON as the standard says" do
    for {text, json} <- [
          {"", ~S("")},
          {"a/b\"\\", ~S("a\/b\"\\")},
          {"\b\t\n\f\r", ~S("\b\t\n\f\r")},
          {"\0\x1F\x7F", ~s("\\u0000\\u001f\x7F")},
          {"é日😀", ~S("\u00e9\u65e5\ud83d\ude00")},
          {"<>&'", ~S("<>&'")}
        ] do
      assert Text.json(text) == json
    end

    assert Text.json([]) == "[]"
    assert Text.json(["ab", "c"]) == ~S(["ab","c"])
  end
end
