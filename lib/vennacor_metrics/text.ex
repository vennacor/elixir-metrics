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

  defp cut(<<character::utf8, rest::binary>>, left, size) when left > 0,
    do: cut(rest, left - 1, size + byte_size(<<character::utf8>>))

  defp cut(_text, _left, size), do: size
end
