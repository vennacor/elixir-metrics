defmodule VennacorMetrics.Text do
  @moduledoc false

  @length 200

  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    # A character has at most four bytes, so the rest cannot matter.
    text = binary_part(text, 0, min(byte_size(text), 4 * @length))
    text = if String.valid?(text), do: text, else: String.replace_invalid(text, "?")

    # Without the copy, a short piece of a large binary keeps all of it in memory.
    text |> binary_part(0, cut(text, @length, 0)) |> :binary.copy()
  end

  @spec from(term()) :: {:ok, String.t()} | :error
  def from(value) do
    {:ok, clean(to_string(value))}
  catch
    _, _ -> :error
  end

  @spec number(number()) :: String.t()
  def number(value) when value == 0, do: "0"
  def number(value) when value < 0, do: "-" <> number(-value)

  def number(value) do
    [mantissa | power] = (value / 1) |> :erlang.float_to_binary([:short]) |> String.split("e")
    [whole, fraction] = String.split(mantissa, ".")
    all = whole <> fraction
    digits = String.trim_leading(all, "0")
    power = power |> Enum.map(&String.to_integer/1) |> Enum.sum()
    exponent = power + byte_size(whole) - 1 - (byte_size(all) - byte_size(digits))
    spell(String.trim_trailing(digits, "0"), exponent)
  end

  @spec json(String.t() | [String.t()]) :: String.t()
  def json(texts) when is_list(texts), do: "[" <> Enum.map_join(texts, ",", &json/1) <> "]"
  def json(text), do: <<?", for(<<char::utf8 <- text>>, into: "", do: escape(char))::binary, ?">>

  defp spell(digits, exponent) when exponent in -4..-1//1,
    do: "0." <> String.duplicate("0", -exponent - 1) <> digits

  defp spell(digits, exponent) when exponent in 0..16 do
    case digits |> String.pad_trailing(exponent + 1, "0") |> String.split_at(exponent + 1) do
      {whole, ""} -> whole
      {whole, fraction} -> whole <> "." <> fraction
    end
  end

  defp spell(<<first, rest::binary>>, exponent) do
    rest = if rest == "", do: "0", else: rest
    sign = if exponent > 0, do: "+", else: ""
    <<first, ?., rest::binary, ?e, sign::binary, Integer.to_string(exponent)::binary>>
  end

  defp escape(char) when char in [?", ?\\, ?/], do: <<?\\, char>>
  defp escape(?\b), do: "\\b"
  defp escape(?\t), do: "\\t"
  defp escape(?\n), do: "\\n"
  defp escape(?\f), do: "\\f"
  defp escape(?\r), do: "\\r"
  defp escape(char) when char in ?\s..127, do: <<char>>

  defp escape(char) do
    for <<(unit::binary-2 <- <<char::utf16>>)>>,
      into: "",
      do: "\\u" <> Base.encode16(unit, case: :lower)
  end

  defp cut(<<character::utf8, rest::binary>>, left, size) when left > 0,
    do: cut(rest, left - 1, size + byte_size(<<character::utf8>>))

  defp cut(_text, _left, size), do: size
end
