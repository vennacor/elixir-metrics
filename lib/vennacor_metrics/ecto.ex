defmodule VennacorMetrics.Ecto do
  @moduledoc "Local database measurements for Ecto queries within operation scopes."

  alias VennacorMetrics.{Definition, Instance, Settings, Telemetry}

  @queries [0, 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000]
  @database [0, 0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10]
  @fields [queue: :queue_time, execution: :query_time, decode: :decode_time, rows: :num_rows]

  @doc """
  Runs a function in a same-process database scope for a configured callback name.

  Pass `root: true` for a standalone operation that should discard unfinished scopes.
  """
  def with_operation(name, function, options \\ []) when is_function(function, 0) do
    instance = Keyword.get(options, :instance, VennacorMetrics)
    config = Instance.config(instance)
    name = if is_atom(name), do: Atom.to_string(name), else: name

    if config && config.ecto && MapSet.member?(config.ecto.callbacks, name) do
      key = {:callback, make_ref()}
      open(instance, config.owner, key, Keyword.get(options, :root, false))

      try do
        function.()
      after
        finish_callback(instance, key, name)
      end
    else
      function.()
    end
  end

  defp finish_callback(instance, key, name) do
    record(instance, take(instance, key), :callback, name)
  catch
    _, _ -> :ok
  end

  @doc false
  def settings(nil), do: nil
  def settings(false), do: nil

  def settings(options) do
    Settings.ensure(Keyword.keyword?(options), "ecto must be a keyword list or false")
    Settings.check_known(options, [:prefixes, :callbacks], "ecto: unknown option")
    prefixes = Keyword.get(options, :prefixes)
    callbacks = Keyword.get(options, :callbacks, [])

    Settings.ensure(
      proper_list?(prefixes) and prefixes != [] and Enum.all?(prefixes, &prefix?/1),
      "ecto: prefixes must be a nonempty list of nonempty atom lists without a final :query"
    )

    Settings.ensure(
      proper_list?(callbacks) and Enum.all?(callbacks, &callback_name?/1),
      "ecto: callbacks must be a list of nonempty names"
    )

    %{prefixes: Enum.uniq(prefixes), callbacks: MapSet.new(callbacks, &to_string/1)}
  end

  defp proper_list?(list), do: is_list(list) and not List.improper?(list)

  defp prefix?(prefix) do
    proper_list?(prefix) and prefix != [] and Enum.all?(prefix, &is_atom/1) and
      List.last(prefix) != :query
  end

  defp callback_name?(name) when is_atom(name), do: name not in [nil, :""]
  defp callback_name?(name), do: is_binary(name) and name != "" and String.valid?(name)

  @doc false
  def definitions do
    for {name, help, labels, buckets} <- [
          {"db_queries", "Database query events per operation", [], @queries},
          {"db_query_duration_seconds", "Total database time per operation", [], @database},
          {"db_query_phase_seconds", "Database phase time per operation", [:phase], @database},
          {"db_rows", "Known database rows per operation", [], @queries},
          {"db_query_contributors", "Database events with a measured field", [:field], @queries}
        ] do
      Definition.histogram(name, help, labels: [:scope, :name] ++ labels, buckets: buckets)
    end
  end

  @doc false
  def attach(instance, prefixes, owner) do
    Telemetry.attach(
      instance,
      :ecto,
      Enum.map(prefixes, &(&1 ++ [:query])),
      "an Ecto query was not counted",
      fn _, measurements, metadata -> query(instance, owner, measurements, metadata) end
    )
  end

  @doc false
  def open(instance, owner, key, root?) do
    frames = if root?, do: [], else: frames(instance, owner)
    Process.put({__MODULE__, instance}, {owner, [{key, 0, %{}} | frames]})
  end

  @doc false
  def open_request(instance, owner) do
    frames = Enum.reject(frames(instance, owner), &match?({{:closed_request, _}, _, _}, &1))

    rest =
      case Enum.split_while(frames, &(elem(&1, 0) != :request)) do
        {nested, [_request | parents]} ->
          Enum.reject(nested, &match?({{:job, nil, _}, _, _}, &1)) ++ parents

        {_, []} ->
          frames
      end

    Process.put({__MODULE__, instance}, {owner, [{:request, 0, %{}} | rest]})
  end

  @doc false
  def discard_job(instance, owner, span) do
    remaining =
      Enum.reject(frames(instance, owner), fn {key, _, _} -> match?({:job, ^span, _}, key) end)

    if remaining == [],
      do: Process.delete({__MODULE__, instance}),
      else: Process.put({__MODULE__, instance}, {owner, remaining})
  end

  @doc false
  def take(instance, key) do
    process_key = {__MODULE__, instance}

    case Process.get(process_key) do
      {owner, frames} ->
        case Instance.config(instance) do
          %{owner: ^owner} ->
            case Enum.split_while(frames, fn {frame_key, _, _} ->
                   frame_key != key and frame_key != {:closed_request, key}
                 end) do
              {before, [frame | after_frame]} ->
                before = if key == :request, do: mark_request_jobs(before), else: []

                case before ++ after_frame do
                  [] -> Process.delete(process_key)
                  rest -> Process.put(process_key, {owner, rest})
                end

                frame

              {_, []} ->
                nil
            end

          _ ->
            Process.delete(process_key)
            nil
        end

      nil ->
        nil
    end
  end

  defp mark_request_jobs(frames) do
    Enum.map(frames, fn
      {{:job, nil, _} = key, count, totals} -> {{:closed_request, key}, count, totals}
      frame -> frame
    end)
  end

  defp frames(instance, owner) do
    case Process.get({__MODULE__, instance}) do
      {^owner, frames} -> frames
      _ -> []
    end
  end

  defp query(instance, owner, measurements, metadata) do
    case frames(instance, owner) do
      [{key, count, totals} | rest] ->
        rows =
          case metadata[:result] do
            {:ok, %{num_rows: rows}} -> rows
            _ -> nil
          end

        values = Map.put(measurements, :num_rows, rows)

        totals =
          Enum.reduce([total: :total_time] ++ @fields, totals, fn {field, measurement}, acc ->
            case values do
              %{^measurement => value} when is_integer(value) and value >= 0 ->
                Map.update(acc, field, {value, 1}, fn {sum, n} -> {sum + value, n + 1} end)

              _ ->
                acc
            end
          end)

        Process.put({__MODULE__, instance}, {owner, [{key, count + 1, totals} | rest]})

      [] ->
        :ok
    end
  end

  @doc false
  def record(_instance, nil, _scope, _name), do: :ok

  def record(instance, {_key, count, totals}, scope, name) do
    labels = [scope: scope, name: name]
    observe(instance, "db_queries", count, labels)

    case Map.get(totals, :total, {0, 0}) do
      {total, ^count} -> observe(instance, "db_query_duration_seconds", seconds(total), labels)
      _ -> :ok
    end

    for {field, _} <- @fields do
      {total, contributors} = Map.get(totals, field, {0, 0})
      observe(instance, "db_query_contributors", contributors, labels ++ [field: field])

      if contributors > 0 do
        case field do
          :rows ->
            observe(instance, "db_rows", total, labels)

          _ ->
            observe(instance, "db_query_phase_seconds", seconds(total), labels ++ [phase: field])
        end
      end
    end

    :ok
  end

  defp observe(instance, name, value, labels),
    do: VennacorMetrics.record(instance, :observe, name, value, labels, :report)

  defp seconds(native), do: native / System.convert_time_unit(1, :second, :native)
end
