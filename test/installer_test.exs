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

  @tag :tmp_dir
  test "doctor reads installed wiring twice without evaluating options or modifying files", %{
    tmp_dir: dir
  } do
    project(dir, @source, "", fn ->
      assert_raise Mix.Error, ~r/missing VennacorMetrics child/, fn -> doctor() end
      capture_io(fn -> install([]) end)
      before = snapshot()

      for _ <- 1..2 do
        assert capture_io(fn -> doctor() end) =~ "scrape unverified"
        assert snapshot() == before
      end

      installed = File.read!(@application)

      for {replacement, reason} <- [
            {"false", "missing HTTP collection"},
            {"raise(\"private-value\")", "unsupported"}
          ] do
        File.write!(
          @application,
          String.replace(installed, "http_requests: true", "http_requests: " <> replacement)
        )

        error = assert_raise Mix.Error, fn -> doctor() end
        assert error.message =~ reason
        refute error.message =~ "private-value"
      end

      File.write!(
        @application,
        String.replace(installed, "FixtureWeb.Endpoint", "VennacorMetrics, FixtureWeb.Endpoint")
      )

      assert_raise Mix.Error, ~r/duplicate VennacorMetrics/, fn -> doctor() end
      File.write!(@application, installed)

      prefix = "[:phoenix, :endpoint]"

      for {replacement, reason} <- [
            {"[:other]", ~r/missing endpoint events/},
            {"prefix()", ~r/unsupported/},
            {prefix <> "\n plug Plug.Telemetry, event_prefix: " <> prefix,
             ~r/duplicate endpoint events/}
          ] do
        File.write!(@endpoint, String.replace(@endpoint_source, prefix, replacement))
        assert_raise Mix.Error, reason, fn -> doctor() end
      end
    end)
  end

  @tag :tmp_dir
  test "doctor recognizes qualified plugs and flags uncertain wiring", %{tmp_dir: dir} do
    project(dir, @source, "", fn ->
      capture_io(fn -> install([]) end)
      installed = File.read!(@application)
      plug = "plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]"
      qualified = String.replace(plug, "Plug.Telemetry", "Elixir.Plug.Telemetry")
      aliased = "alias Plug.Telemetry\n plug Telemetry, event_prefix: [:phoenix, :endpoint]"

      File.write!(@endpoint, String.replace(@endpoint_source, plug, qualified))
      assert capture_io(fn -> doctor() end) =~ "wiring found"

      for {replacement, reason} <- [
            {plug <> "\n" <> qualified, ~r/duplicate endpoint events/},
            {aliased, ~r/unsupported/},
            {plug <> "\n" <> aliased, ~r/unsupported/},
            {plug <> "\n" <> String.replace(aliased, "Plug.Telemetry", "Plug.{Conn, Telemetry}"),
             ~r/unsupported/},
            {plug <> "\n if enabled?(), do: (#{plug})", ~r/unsupported/}
          ] do
        File.write!(@endpoint, String.replace(@endpoint_source, plug, replacement))
        assert_raise Mix.Error, reason, fn -> doctor() end
      end

      File.write!(@endpoint, @endpoint_source)

      File.write!("lib/fixture_web/telemetry.ex", """
      defmodule FixtureWeb.Telemetry do
        use Supervisor
        def init(_), do: Supervisor.init([{VennacorMetrics, http_requests: true}], strategy: :one_for_one)
      end
      """)

      File.write!(@application, @source)
      assert_raise Mix.Error, ~r/check aliases and nested supervisors/i, fn -> doctor() end

      File.write!(
        @application,
        installed
        |> String.replace("VennacorMetrics,", "Metrics,")
        |> String.replace(
          "use Application",
          "use Application\n alias VennacorMetrics, as: Metrics"
        )
      )

      assert_raise Mix.Error, ~r/check aliases and nested supervisors/i, fn -> doctor() end
    end)
  end

  @tag :tmp_dir
  test "live doctor distinguishes missing, disabled, disjoint and overlapping handlers", %{
    tmp_dir: dir
  } do
    project(dir, @source, "", fn ->
      capture_io(fn -> install([]) end)
      live_error(~r/process absent/)
      File.mkdir_p!("lib/vennacor_metrics/phoenix_app")

      File.write!(
        "lib/vennacor_metrics/phoenix_app/endpoint.ex",
        String.replace(
          @endpoint_source,
          "FixtureWeb.Endpoint",
          "VennacorMetrics.PhoenixApp.Endpoint"
        )
      )

      File.write!(
        @application,
        String.replace(
          File.read!(@application),
          "FixtureWeb.Endpoint",
          "VennacorMetrics.PhoenixApp.Endpoint"
        )
      )

      start_supervised!(
        {VennacorMetrics, http_requests: true, endpoint: VennacorMetrics.PhoenixApp.Endpoint}
      )

      VennacorMetrics.Instances.start(
        http_requests: true,
        endpoint: VennacorMetrics.LiveViewApp.Endpoint
      )

      VennacorMetrics.Instances.start(ecto: [prefixes: [[:other]]])
      before = :telemetry.list_handlers([])

      for _ <- 1..2 do
        assert capture_io(fn -> doctor(["--live"]) end) =~ "listener disabled"
        assert :telemetry.list_handlers([]) == before
      end

      VennacorMetrics.Instances.start(http_requests: true)
      live_error(~r/duplicate HTTP handlers/)
      :ok = :telemetry.detach({VennacorMetrics, VennacorMetrics, :http_requests})
      live_error(~r/missing HTTP handler/)
    end)
  end

  @tag :tmp_dir
  test "live doctor leaves occupied and bound sockets alone", %{tmp_dir: dir} do
    project(dir, @source, "", fn ->
      capture_io(fn -> install([]) end)
      ip = {127, 0, 0, 1}
      {:ok, socket} = :gen_tcp.listen(0, ip: ip)
      {:ok, port} = :inet.port(socket)
      start_supervised!({VennacorMetrics, http_requests: true, listener: [ip: ip, port: port]})

      for _ <- 1..2 do
        live_error(~r/port occupied/)
        assert {:ok, ^port} = :inet.port(socket)
      end

      :gen_tcp.close(socket)
      assert {:ok, {^ip, ^port}} = VennacorMetrics.restart_listener()

      for _ <- 1..2 do
        assert capture_io(fn -> doctor(["--live"]) end) =~ "listener bound"
        assert {:ok, {^ip, ^port}} = VennacorMetrics.listener_status()
      end

      :ok = Supervisor.terminate_child(VennacorMetrics, VennacorMetrics.Listener)
      live_error(~r/listener unavailable/)
    end)
  end

  defp doctor(args \\ []), do: Mix.Task.rerun("vennacor_metrics.doctor", args)

  defp live_error(reason) do
    capture_io(fn -> assert_raise Mix.Error, reason, fn -> doctor(["--live"]) end end)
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
