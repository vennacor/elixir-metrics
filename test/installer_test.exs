defmodule VennacorMetrics.InstallerTest do
  use ExUnit.Case

  import ExUnit.CaptureIO

  @application "lib/fixture/application.ex"
  @endpoint "lib/fixture_web/endpoint.ex"

  @source """
  defmodule Fixture.Application do
    use Application

    def start(_type, _args) do
      children = [
        FixtureWeb.Telemetry,
        FixtureWeb.Endpoint
      ]

      Supervisor.start_link(children, strategy: :one_for_one)
    end
  end
  """

  @endpoint_source """
  defmodule FixtureWeb.Endpoint do
    use Phoenix.Endpoint, otp_app: :fixture

    plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  end
  """

  @tag :tmp_dir
  test "preview and repeat preserve files, and install preserves custom telemetry", %{
    tmp_dir: dir
  } do
    project(dir, @source, ":phoenix_live_view", fn ->
      File.write!("lib/fixture_web/telemetry.ex", """
      defmodule FixtureWeb.Telemetry do
        alias VennacorMetrics, as: Metrics
        def record, do: Metrics.inc(:custom_counter)
      end
      """)

      before = snapshot()
      assert capture_io(fn -> install(["--preview"]) end) =~ "LiveView detected"
      assert snapshot() == before

      assert capture_io(fn -> install([]) end) =~ "Updated"
      installed = File.read!(@application)
      assert installed =~ "vm_metrics: true"
      assert installed =~ "http_requests: true"
      assert installed =~ "System.get_env(\"VENNACOR_METRICS_LISTENER\") == \"1\""
      assert installed =~ "[ip: {127, 0, 0, 1}, port: 9568]"
      assert installed =~ "FixtureWeb.Telemetry,\n      FixtureWeb.Endpoint"
      assert Map.delete(snapshot(), @application) == Map.delete(before, @application)
      assert capture_io(fn -> install([]) end) =~ "already installed"
      assert File.read!(@application) == installed
    end)
  end

  @tag :tmp_dir
  test "installs without LiveView or Ecto", %{tmp_dir: dir} do
    project(dir, @source, "", fn ->
      refute capture_io(fn -> install([]) end) =~ "LiveView"
      refute File.read!(@application) =~ "ecto:"
    end)
  end

  @tag :tmp_dir
  test "includes an explicit Ecto prefix without a query suffix", %{tmp_dir: dir} do
    project(dir, @source, ":ecto_sql", fn ->
      Application.put_env(:fixture, :ecto_repos, [Fixture.Repo])
      Application.put_env(:fixture, Fixture.Repo, telemetry_prefix: [:explicit, :repo])

      try do
        capture_io(fn -> install([]) end)
        assert File.read!(@application) =~ "ecto: [prefixes: [[:explicit, :repo]]]"

        File.write!(@application, @source)
        Application.put_env(:fixture, Fixture.Repo, telemetry_prefix: [:invalid, :query])
        before = snapshot()

        for args <- [[], ["--preview"]] do
          assert_raise Mix.Error, ~r/without a final :query/, fn -> install(args) end
          assert snapshot() == before
        end
      after
        Application.delete_env(:fixture, Fixture.Repo)
        Application.delete_env(:fixture, :ecto_repos)
      end
    end)
  end

  @tag :tmp_dir
  test "rejects reassigned children, other endpoint prefixes and conflicting children", %{
    tmp_dir: dir
  } do
    project(dir, @source, "", fn ->
      for {source, endpoint, reason} <- [
            {String.replace(
               @source,
               "Supervisor.start_link",
               "children = []\n    Supervisor.start_link"
             ), @endpoint_source, "literal children list"},
            {@source, String.replace(@endpoint_source, ":phoenix, :endpoint", ":custom, :stop"),
             "Phoenix endpoint"},
            {String.replace(@source, "FixtureWeb.Endpoint", "__MODULE__.Endpoint"),
             @endpoint_source, "Phoenix endpoint"},
            {String.replace(
               @source,
               "FixtureWeb.Telemetry,",
               "{VennacorMetrics, vm_metrics: true},"
             ), @endpoint_source, "Existing VennacorMetrics"}
          ] do
        File.write!(@application, source)
        File.write!(@endpoint, endpoint)
        before = snapshot()
        assert_raise Mix.Error, ~r/#{reason}/, fn -> install([]) end
        assert snapshot() == before
      end

      File.write!(@application, @source)

      for startup <- [
            "children = [{VennacorMetrics, vm_metrics: true}]",
            "children = [Supervisor.child_spec(VennacorMetrics, id: :existing_metrics)]",
            "children = [%{id: :existing_metrics, start: {VennacorMetrics, :start_link, [[]]}}]",
            "@metrics VennacorMetrics
children = [{@metrics, []}]",
            "metrics = VennacorMetrics
children = [{metrics, []}]",
            "alias VennacorMetrics, as: Metrics
children = [{Metrics, []}]",
            "children = [VennacorMetrics | rest]",
            "children = [VennacorMetrics |> Supervisor.child_spec(id: :existing_metrics)]"
          ] do
        File.write!("lib/fixture_web/telemetry.ex", startup)
        before = snapshot()

        for args <- [[], ["--preview"]] do
          assert_raise Mix.Error, ~r(startup in lib/fixture_web/telemetry.ex), fn ->
            install(args)
          end

          assert snapshot() == before
        end
      end
    end)
  end

  @tag :tmp_dir
  test "rejects a symlink destination without modifying its target", %{tmp_dir: dir} do
    project(dir, @source, "", fn ->
      File.rename!(@application, "original.ex")
      File.ln_s!(Path.expand("original.ex"), @application)

      assert_raise Mix.Error, ~r/regular source file/, fn -> install([]) end
      assert File.read!("original.ex") == @source
      assert File.lstat!(@application).type == :symlink
    end)
  end

  defp project(dir, source, optional, fun) do
    on_exit(fn -> File.rm_rf!(dir) end)

    File.cd!(dir, fn ->
      File.mkdir_p!("lib/fixture")
      File.mkdir_p!("lib/fixture_web")
      File.write!(@application, source)
      File.write!(@endpoint, @endpoint_source)

      id = System.unique_integer([:positive])

      File.write!("mix.exs", """
      defmodule Fixture.MixProject#{id} do
        use Mix.Project
        def project, do: [app: :fixture, version: "0.0.0", deps: deps()]
        def application, do: [mod: {Fixture.Application, []}]

        defp deps do
          for app <- [:phoenix, :bandit, #{optional}], do: {app, "~> 1.0"}
        end
      end
      """)

      Mix.Project.in_project(:"fixture_#{id}", ".", [], fn _ -> fun.() end)
    end)
  end

  defp install(args), do: Mix.Tasks.VennacorMetrics.Install.run(args)

  defp snapshot do
    Path.wildcard("**/*")
    |> Enum.filter(&File.regular?/1)
    |> Map.new(&{&1, File.read!(&1)})
  end
end
