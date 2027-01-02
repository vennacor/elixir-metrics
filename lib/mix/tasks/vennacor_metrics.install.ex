defmodule Mix.Tasks.VennacorMetrics.Install do
  use Mix.Task

  @shortdoc "Sets up local metrics in a standard Phoenix 1.8 app"
  @requirements ["loadconfig"]

  @impl Mix.Task
  def run(args) when args in [[], ["--preview"]] do
    config = Mix.Project.config()
    app = config[:app]
    deps = Enum.map(config[:deps] || [], &elem(&1, 0))
    project = Mix.Project.get()

    with true <- is_atom(app) and :phoenix in deps and :bandit in deps,
         false <- Mix.Project.umbrella?() or Mix.Project.parent_umbrella_project_file() != nil,
         true <- function_exported?(project, :application, 0),
         {module, _} when is_atom(module) <- project.application()[:mod],
         path = module_path(module),
         {:ok, original, mode} <- read_source(path),
         {:ok, source} <- parse(original),
         {:ok, assignment, children} <- supervision(source, module),
         :ok <- endpoint(children, app),
         :ok <- check_other_sources(path),
         {:ok, child} <- child(app, deps),
         {:ok, updated} <- insert(source, original, assignment, children, child) do
      apply_change(path, original, updated, mode, args)
      optional_instructions(deps)
    else
      {:error, reason} -> manual(reason)
      _ -> manual("Expected a single Phoenix app with Bandit and a standard application module.")
    end
  end

  def run(_), do: Mix.raise("Usage: mix vennacor_metrics.install [--preview]")

  defp module_path(module) when is_atom(module) do
    "lib/#{Macro.underscore(module)}.ex"
  end

  defp read_source(path) do
    with {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
         {:ok, source} <- File.read(path) do
      {:ok, source, mode}
    else
      _ -> {:error, "Expected a regular source file at #{path}."}
    end
  end

  defp parse(source) do
    case Code.string_to_quoted(source, columns: true, emit_warnings: false) do
      {:ok, ast} -> {:ok, ast}
      {:error, _} -> {:error, "Could not parse the source file."}
    end
  end

  defp expressions({:__block__, _, nodes}), do: nodes
  defp expressions(node), do: [node]

  defp supervision(source, module) do
    with {:defmodule, _, [name, [do: body]]} <- source,
         ^module <- alias_module(name),
         false <- contains?(body, &supervisor_alias?/1),
         [start] <- Enum.filter(expressions(body), &start_definition?/1),
         {:def, _, [{:start, _, [_, _]}, [do: implementation]]} <- start,
         nodes <- expressions(implementation),
         {last, preceding} <- List.pop_at(nodes, -1),
         {{:., _, [{:__aliases__, _, [:Supervisor]}, :start_link]}, _,
          [
            {:children, _, nil},
            _
          ]} <- last,
         [{:=, _, [{:children, meta, nil}, children]} = assignment | rest]
         when is_list(children) <- preceding,
         false <- contains?(rest, &match?({:children, _, _}, &1)) do
      {:ok, {assignment, meta}, children}
    else
      _ ->
        {:error,
         "Could not identify the literal children list passed to Supervisor.start_link/2."}
    end
  end

  defp start_definition?({kind, _, [{:start, _, _} | _]}) when kind in [:def, :defp], do: true
  defp start_definition?(_), do: false

  defp supervisor_alias?({:alias, _, [target | options]}) do
    contains?([target | options], fn
      {:__aliases__, _, parts} -> List.last(parts) == :Supervisor
      _ -> false
    end)
  end

  defp supervisor_alias?(_), do: false

  @doc false
  def alias_module({:__aliases__, _, parts}) do
    if Enum.all?(parts, &is_atom/1), do: Module.concat(parts)
  end

  def alias_module(_), do: nil

  defp contains?(ast, predicate) do
    {_, found} =
      Macro.prewalk(ast, false, fn node, found -> {node, found or predicate.(node)} end)

    found
  end

  @doc false
  def phoenix_source(app) do
    with {:ok, mix, _} <- read_source("mix.exs"),
         {:ok, {:defmodule, _, [_, [do: body]]}} <- parse(mix),
         [options] <-
           for(
             {:def, _, [{:application, _, args}, [do: options]]} <- expressions(body),
             args in [nil, []],
             do: options
           ),
         true <- Keyword.keyword?(options),
         {name, _} <- options[:mod],
         module when not is_nil(module) <- alias_module(name),
         {:ok, text, _} <- read_source(module_path(module)),
         {:ok, source} <- parse(text),
         {:ok, _, children} <- supervision(source, module),
         {:ok, endpoint, nodes} <- endpoint_source(children, app) do
      {:ok, children, endpoint, nodes}
    else
      _ -> :unsupported
    end
  end

  defp endpoint_source(children, app) do
    modules = Enum.map(children, &alias_module/1)

    with [endpoint] <- Enum.filter(modules, &String.ends_with?(Atom.to_string(&1), ".Endpoint")),
         {:ok, text, _} <- read_source(module_path(endpoint)),
         {:ok, {:defmodule, _, [name, [do: body]]}} <- parse(text),
         ^endpoint <- alias_module(name),
         nodes <- expressions(body),
         true <-
           Enum.any?(nodes, fn
             {:use, _, [{:__aliases__, _, [:Phoenix, :Endpoint]}, [otp_app: ^app]]} -> true
             _ -> false
           end) do
      {:ok, endpoint, nodes}
    else
      _ -> :unsupported
    end
  end

  defp endpoint(children, app) do
    with {:ok, _, nodes} <- endpoint_source(children, app),
         true <-
           Enum.count(nodes, fn
             {:plug, _,
              [
                {:__aliases__, _, [:Plug, :Telemetry]},
                [event_prefix: [:phoenix, :endpoint]]
              ]} ->
               true

             _ ->
               false
           end) == 1,
         false <- contains?(nodes, &metrics_alias?/1) do
      :ok
    else
      _ ->
        {:error,
         "Expected one supervised Phoenix endpoint with Plug.Telemetry using [:phoenix, :endpoint] and no existing VennacorMetrics wiring."}
    end
  end

  defp metrics_alias?({:__aliases__, _, parts}), do: :VennacorMetrics in parts
  defp metrics_alias?(VennacorMetrics), do: true
  defp metrics_alias?(_), do: false

  defp check_other_sources(application_path) do
    "lib/**/*.ex"
    |> Path.wildcard()
    |> Enum.reject(&(&1 == application_path))
    |> Enum.reduce_while(:ok, fn path, :ok ->
      with {:ok, text} <- File.read(path),
           {:ok, source} <- parse(text),
           false <- possible_metrics_start?(source) do
        {:cont, :ok}
      else
        true ->
          {:halt, {:error, "Possible VennacorMetrics startup in #{path} needs manual migration."}}

        _ ->
          {:halt, {:error, "Could not check #{path} for existing metrics startup."}}
      end
    end)
  end

  defp possible_metrics_start?(source) do
    {source, aliases} =
      Macro.prewalk(source, MapSet.new(), fn
        {:alias, _, [module, [as: {:__aliases__, _, [name]}]]} = node, aliases ->
          if metrics_module?(module),
            do: {nil, MapSet.put(aliases, name)},
            else: {node, aliases}

        {:alias, _, [module]} = node, aliases ->
          if metrics_module?(module), do: {nil, aliases}, else: {node, aliases}

        node, aliases ->
          {node, aliases}
      end)

    metrics? = fn node ->
      case node do
        {:__aliases__, _, [name]} -> name == :VennacorMetrics or MapSet.member?(aliases, name)
        _ -> metrics_module?(node)
      end
    end

    source
    |> Macro.prewalk(fn
      {{:., meta, [module, function]}, call_meta, args} = node
      when function not in [:start_link, :child_spec, :init] ->
        if metrics?.(module), do: {{:., meta, [nil, function]}, call_meta, args}, else: node

      node ->
        node
    end)
    |> contains?(metrics?)
  end

  defp metrics_module?(module),
    do: module == VennacorMetrics or alias_module(module) == VennacorMetrics

  defp child(app, deps) do
    options =
      if :ecto_sql in deps do
        for repo <- Application.get_env(app, :ecto_repos, []) do
          config = Application.get_env(app, repo, [])

          Keyword.get_lazy(config, :telemetry_prefix, fn ->
            repo |> Module.split() |> Enum.map(&(&1 |> Macro.underscore() |> String.to_atom()))
          end)
        end
      else
        []
      end

    if options != [], do: VennacorMetrics.Ecto.settings(prefixes: options)

    ecto = if options == [], do: "", else: ",\n ecto: [prefixes: #{inspect(options)}]"

    {:ok,
     """
     {VennacorMetrics,
      namespace: #{inspect(Atom.to_string(app))},
      vm_metrics: true,
      http_requests: true,
      listener:
        Elixir.System.get_env("VENNACOR_METRICS_LISTENER") == "1" &&
          [ip: {127, 0, 0, 1}, port: 9568]#{ecto}}
     """
     |> Code.format_string!()
     |> IO.iodata_to_binary()}
  catch
    {:invalid, reason} -> {:error, reason}
  end

  defp insert(source, original, {assignment, meta}, children, child) do
    {:ok, child_ast} = parse(child)

    cond do
      strip(List.first(children)) == strip(child_ast) and
          not contains?({tl(children), without(source, assignment)}, &metrics_alias?/1) ->
        {:ok, original}

      contains?(source, &metrics_alias?/1) ->
        {:error, "Existing VennacorMetrics wiring needs manual migration."}

      true ->
        lines = String.split(original, "\n")
        line = Enum.at(lines, meta[:line] - 1)

        with [_, indent] <- Regex.run(~r/^( *)children\s*=\s*\[\s*$/, line),
             added = Enum.map_join(String.split(child, "\n"), "\n", &(indent <> "  " <> &1)),
             updated = lines |> List.insert_at(meta[:line], added <> ",") |> Enum.join("\n"),
             {:ok, actual} <- parse(updated),
             {:=, assignment_meta, [variable, _]} = assignment,
             expected =
               replace(
                 source,
                 assignment,
                 {:=, assignment_meta, [variable, [child_ast | children]]}
               ),
             true <- strip(actual) == strip(expected) do
          {:ok, updated}
        else
          _ -> {:error, "Expected the children list to open on its own line."}
        end
    end
  end

  defp replace(ast, from, to), do: Macro.prewalk(ast, &if(&1 == from, do: to, else: &1))
  defp without(ast, node), do: replace(ast, node, nil)

  defp strip(ast) do
    Macro.prewalk(ast, fn
      {name, meta, args} when is_list(meta) -> {name, [], args}
      node -> node
    end)
  end

  defp apply_change(_path, original, original, _mode, _args) do
    Mix.shell().info("VennacorMetrics is already installed.")
  end

  defp apply_change(path, _original, updated, _mode, ["--preview"]) do
    Mix.shell().info("Proposed #{path}:\n#{updated}")
  end

  defp apply_change(path, original, updated, mode, []) do
    suffix = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    temporary = path <> "." <> suffix

    case File.open(temporary, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        try do
          with :ok <- IO.binwrite(file, updated),
               :ok <- File.close(file),
               :ok <- File.chmod(temporary, mode),
               {:ok, ^original, ^mode} <- read_source(path),
               :ok <- File.rename(temporary, path) do
            Mix.shell().info(
              "Updated #{path}. See the Phoenix installer section in the elixir-metrics README."
            )
          else
            _ -> manual("Could not replace #{path} safely.")
          end
        after
          File.close(file)
          File.rm(temporary)
        end

      {:error, _} ->
        manual("Could not stage changes beside #{path}.")
    end
  end

  defp optional_instructions(deps) do
    if :phoenix_live_view in deps do
      Mix.shell().info(
        "LiveView detected. See the README to enable live_view: true and add use VennacorMetrics.LiveView to selected views."
      )
    end
  end

  defp manual(reason) do
    Mix.raise("""
    #{reason}
    No installer changes were applied. To configure manually, set vm_metrics: true and http_requests: true
    on your existing VennacorMetrics child, or add that child before the endpoint. Set the endpoint's
    Plug.Telemetry prefix to [:phoenix, :endpoint] and follow the README's private listener instructions.
    """)
  end
end
