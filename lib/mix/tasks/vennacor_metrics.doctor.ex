defmodule Mix.Tasks.VennacorMetrics.Doctor do
  use Mix.Task

  alias Mix.Tasks.VennacorMetrics.Install
  alias VennacorMetrics.Instance

  @shortdoc "Checks Phoenix HTTP metrics wiring without starting the application"

  @impl Mix.Task
  def run(args) when args in [[], ["--live"]] do
    with false <- Mix.Project.umbrella?() or Mix.Project.parent_umbrella_project_file() != nil,
         {:ok, children, endpoint, nodes} <- Install.phoenix_source(Mix.Project.config()[:app]) do
      check_plugs(nodes)
      check_children(children, endpoint)
      Mix.shell().info("Static: Phoenix endpoint and HTTP metrics wiring found.")

      if args == ["--live"] do
        live(endpoint)
      else
        Mix.shell().info(
          "Runtime handlers, listener and scrape unverified. Use --live in the running VM."
        )
      end
    else
      _ -> unsupported()
    end
  end

  def run(_), do: Mix.raise("Usage: mix vennacor_metrics.doctor [--live]")

  defp unsupported do
    Mix.raise(
      "Static: unsupported or dynamic setup. Check the application children and Phoenix endpoint manually."
    )
  end

  defp check_plugs(nodes) do
    {direct, rest} =
      Enum.split_with(nodes, fn
        {:plug, _, [name, _]} -> Install.alias_module(name) == Plug.Telemetry
        _ -> false
      end)

    if Enum.any?(Macro.prewalker(rest), fn
         {:alias, _, args} ->
           Enum.any?(Macro.prewalker(args), fn
             {:__aliases__, _, parts} -> List.last(parts) in [:Plug, :Telemetry]
             _ -> false
           end)

         node ->
           Install.alias_module(node) == Plug.Telemetry
       end),
       do: unsupported()

    prefixes =
      for {:plug, _, [_, options]} <- direct do
        unless Keyword.keyword?(options) and Macro.quoted_literal?(options[:event_prefix]),
          do: unsupported()

        options[:event_prefix]
      end

    case Enum.count(prefixes, &(&1 == [:phoenix, :endpoint])) do
      0 ->
        Mix.raise(
          "Static: missing endpoint events in direct plugs. Check custom wiring before adding plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]."
        )

      1 ->
        :ok

      _ ->
        Mix.raise("Static: duplicate endpoint events. Keep one Plug.Telemetry with this prefix.")
    end
  end

  defp check_children(children, endpoint) do
    options =
      Enum.flat_map(children, fn
        {:__aliases__, _, _} = name ->
          if Install.alias_module(name) == VennacorMetrics, do: [[]], else: []

        {name, opts} ->
          if Install.alias_module(name) == VennacorMetrics, do: [opts], else: []

        _ ->
          []
      end)

    case options do
      [] ->
        Mix.raise(
          "Static: missing VennacorMetrics child in direct declarations. Check aliases and nested supervisors before adding a child."
        )

      [opts] ->
        unless Keyword.keyword?(opts), do: unsupported()

        if Keyword.has_key?(opts, :endpoint) and Install.alias_module(opts[:endpoint]) != endpoint,
          do: unsupported()

        case Keyword.get(opts, :http_requests, false) do
          false ->
            Mix.raise("Static: missing HTTP collection. Set http_requests: true on the child.")

          true ->
            :ok

          [_ | _] = settings ->
            unless Keyword.keyword?(settings), do: unsupported()

          _ ->
            unsupported()
        end

      _ ->
        Mix.raise("Static: duplicate VennacorMetrics children. Merge options into one child.")
    end
  end

  defp live(endpoint) do
    config = Instance.config(VennacorMetrics)

    unless config && Process.alive?(config.owner) do
      Mix.raise("Live: metrics process absent. Run --live inside the started application VM.")
    end

    if config.endpoint not in [nil, endpoint] do
      Mix.raise("Live: missing HTTP handler for this endpoint. Check the endpoint option.")
    end

    handlers =
      for %{
            id: {VennacorMetrics, instance, :http_requests},
            event_name: [:phoenix, :endpoint, :stop]
          } <- :telemetry.list_handlers([:phoenix, :endpoint, :stop]),
          current = Instance.config(instance),
          Process.alive?(current.owner),
          current.http_requests,
          is_nil(config.endpoint) or current.endpoint in [nil, endpoint],
          do: instance

    cond do
      VennacorMetrics not in handlers ->
        Mix.raise(
          "Live: missing HTTP handler. Check http_requests and endpoint, then restart the child."
        )

      length(handlers) > 1 ->
        Mix.raise("Live: duplicate HTTP handlers. Scope instances to disjoint endpoints.")

      true ->
        Mix.shell().info("Live: HTTP handler attached.")
    end

    case VennacorMetrics.listener_status() do
      :disabled when config.listener == false ->
        Mix.shell().info("Live: listener disabled.")

      {:ok, _} ->
        Mix.shell().info("Live: listener bound. Scrape unverified.")

      {:error, :eaddrinuse} ->
        Mix.raise("Live: listener port occupied. Free it or choose another private port.")

      {:error, :missing_dependencies} ->
        Mix.raise("Live: add Bandit and Plug and recompile vennacor_metrics.")

      _ ->
        Mix.raise(
          "Live: listener unavailable. Check the private bind settings and listener process."
        )
    end
  end
end
