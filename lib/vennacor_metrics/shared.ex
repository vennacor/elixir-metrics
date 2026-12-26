defmodule VennacorMetrics.Shared do
  @moduledoc false

  import VennacorMetrics.Settings, only: [check_known: 3, ensure: 2, invalid: 1]

  alias VennacorMetrics.Metric
  alias VennacorMetrics.Settings
  alias VennacorMetrics.Text

  @settings [
    :url,
    :prefix,
    :namespace,
    :default_labels,
    :max_series,
    :max_series_for,
    :send,
    :now
  ]
  @count "must be a whole number, where 0 means no limit"
  @no_namespace "shared needs its own namespace, which may be empty"

  # The address is a function, so that nothing that shows the settings shows it.
  defstruct [
    :address,
    :prefix,
    :namespace,
    :default_labels,
    :max_series,
    :max_series_for,
    :send,
    :name,
    :now
  ]

  @type t :: %__MODULE__{}
  @type definition :: %{
          keys: [String.t()],
          meta: String.t(),
          limit: non_neg_integer(),
          buckets: [String.t()] | nil
        }

  @spec settings(term()) :: {:ok, t()} | {:error, String.t()}
  def settings(options) do
    ensure(Keyword.keyword?(options), "the shared settings must be a keyword list")
    check_known(options, @settings, "unknown shared setting")
    ensure(Keyword.has_key?(options, :namespace), @no_namespace)

    prefix = Keyword.get(options, :prefix, "")
    ensure(is_binary(prefix) and String.valid?(prefix), "the shared prefix must be text")

    max_series = Keyword.get(options, :max_series, 1000)
    ensure(count?(max_series), "max_series #{@count}")

    send = Keyword.get_lazy(options, :send, fn -> Settings.mix_env() != :test end)
    ensure(is_boolean(send), "send must be true or false")

    settings = %__MODULE__{
      prefix: if(prefix == "", do: "metrics:", else: prefix),
      namespace: Settings.namespace(options[:namespace], "shared namespace"),
      default_labels:
        Settings.default_labels(
          Keyword.get(options, :default_labels, []),
          "shared default label"
        ),
      max_series: max_series,
      max_series_for: limits(Keyword.get(options, :max_series_for, [])),
      send: send,
      now: Keyword.get(options, :now, fn -> System.os_time(:second) end)
    }

    address = address(options[:url])
    {:ok, %{settings | address: fn -> address end}}
  catch
    {:invalid, message} -> {:error, message}
  end

  @spec definition(Metric.t(), t()) :: definition()
  def definition(%Metric{kind: kind, full_name: name} = metric, settings) do
    labels = metric.labels ++ Enum.map(metric.default_labels, &elem(&1, 0))
    help = metric.help |> String.replace("\\", "\\\\") |> String.replace("\n", "\\n")
    bounds = metric.buckets && Enum.map(metric.buckets, &Text.number/1)
    buckets = if bounds, do: ~s(,"buckets":[#{Enum.join(bounds, ",")}])
    tag = tag(settings.prefix)

    %{
      keys: [
        "#{tag}:#{kind}:#{name}",
        "#{tag}#{kind}_METRIC_KEYS",
        "#{tag}series:#{name}",
        "#{tag}layout"
      ],
      meta:
        ~s({"name":#{Text.json(name)},"help":#{Text.json(help)},"type":"#{kind}",) <>
          ~s("labelNames":#{Text.json(labels)}#{buckets}}),
      limit: Map.get(settings.max_series_for, metric.name, settings.max_series),
      buckets: bounds && for(b <- bounds ++ [~S("+Inf")], do: ~s({"b":#{b},"labelValues":))
    }
  end

  defp tag(prefix) do
    case String.replace(prefix, ["{", "}"], "") do
      "" -> "{metrics}"
      name -> "{#{name}}"
    end
  end

  defp limits(limits) do
    ensure(Keyword.keyword?(limits), "max_series_for must be a keyword list")

    for {name, limit} <- limits, into: %{} do
      ensure(count?(limit), "max_series_for [#{name}] #{@count}")
      {to_string(name), limit}
    end
  end

  defp count?(value), do: is_integer(value) and value >= 0

  defp address(url) do
    with true <- is_binary(url) and String.valid?(url),
         {:ok, %URI{query: nil, fragment: nil} = uri} <- URI.new(url),
         :ok <- scheme(String.downcase(uri.scheme || "")),
         true <- uri.host not in [nil, ""],
         port = uri.port || 6379,
         true <- port in 1..65_535,
         {:ok, database} <- database(uri.path),
         [username | password] = String.split(uri.userinfo || "", ":", parts: 2),
         {:ok, username} <- decode(username),
         {:ok, password} <- decode(Enum.join(password)) do
      %{
        host: uri.host,
        port: port,
        username: username,
        # Without a password, Redix would leave out the login and connect as the default user.
        password: password || (username && ""),
        database: database
      }
    else
      :encrypted -> invalid("encrypted Redis connections (rediss://) are not supported")
      _ -> invalid("the Redis address is not valid")
    end
  end

  defp scheme(scheme) when scheme in ["redis", "valkey"], do: :ok
  defp scheme(scheme) when scheme in ["rediss", "valkeys"], do: :encrypted
  defp scheme(_scheme), do: :error

  defp database(path) when path in [nil, "", "/"], do: {:ok, 0}

  defp database("/" <> digits) do
    with true <- digits =~ ~r/\A[0-9]+\z/,
         database when database < 2_147_483_648 <- String.to_integer(digits),
         do: {:ok, database}
  end

  defp decode(""), do: {:ok, nil}

  defp decode(text),
    do: if(text =~ ~r/%(?![0-9a-fA-F]{2})/, do: :error, else: {:ok, URI.decode(text)})
end
