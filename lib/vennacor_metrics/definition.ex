defmodule VennacorMetrics.Definition do
  @moduledoc """
  Defines the metrics given to `VennacorMetrics` as `:metrics`.

  Every definition takes `labels: [...]`. A histogram also takes `buckets: [...]`.
  What is wrong with a definition is found when `VennacorMetrics` starts.
  """

  @enforce_keys [:kind, :name, :help, :options]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          kind: :counter | :gauge | :histogram,
          name: VennacorMetrics.name(),
          help: String.t(),
          options: keyword()
        }

  @doc "Defines a counter, which only goes up."
  @spec counter(VennacorMetrics.name(), String.t(), keyword()) :: t()
  def counter(name, help, options \\ []), do: definition(:counter, name, help, options)

  @doc "Defines a gauge, which goes up and down."
  @spec gauge(VennacorMetrics.name(), String.t(), keyword()) :: t()
  def gauge(name, help, options \\ []), do: definition(:gauge, name, help, options)

  @doc """
  Defines a histogram, which counts values in buckets and adds them up.
  Without `buckets`, it uses the `default_buckets` of `VennacorMetrics`.
  """
  @spec histogram(VennacorMetrics.name(), String.t(), keyword()) :: t()
  def histogram(name, help, options \\ []), do: definition(:histogram, name, help, options)

  defp definition(kind, name, help, options),
    do: %__MODULE__{kind: kind, name: name, help: help, options: options}
end
