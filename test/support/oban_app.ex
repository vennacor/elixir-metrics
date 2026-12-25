defmodule VennacorMetrics.ObanApp do
  import ExUnit.Callbacks

  alias VennacorMetrics.ObanApp.Repo

  defmodule Repo do
    use Ecto.Repo, otp_app: :vennacor_metrics, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: prefix())
  end

  defmodule OldMigration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: prefix(), version: 13)
  end

  defmodule Worker do
    use Oban.Worker

    @impl true
    def perform(%{args: %{"do" => "succeed"}}), do: :ok
    def perform(%{args: %{"do" => "return an error"}}), do: {:error, "secret"}
    def perform(%{args: %{"do" => "fail once"}, attempt: 1}), do: {:error, "secret"}
    def perform(%{args: %{"do" => "fail once"}}), do: :ok
    def perform(%{args: %{"do" => "raise"}}), do: raise("secret")
    def perform(%{args: %{"do" => "exit"}}), do: exit("secret")
    def perform(%{args: %{"do" => "be killed"}}), do: Process.exit(self(), :kill)
    def perform(%{args: %{"do" => "time out"}}), do: Process.sleep(:infinity)
    def perform(%{args: %{"do" => "discard"}}), do: {:discard, "secret"}
    def perform(%{args: %{"do" => "cancel"}}), do: {:cancel, "secret"}
    def perform(%{args: %{"do" => "snooze"}, meta: %{"snoozed" => _}}), do: :ok
    def perform(%{args: %{"do" => "snooze"}}), do: {:snooze, 1}

    @impl true
    def timeout(%{args: %{"do" => "time out"}}), do: 50
    def timeout(_job), do: :infinity

    @impl true
    def backoff(%{args: %{"do" => "fail once"}}), do: 0
    def backoff(_job), do: 600
  end

  # Only Oban's own settings lead to this repo, because it does not have the name of its module.
  def start_repo(name, parameters \\ []) do
    options = [
      name: name,
      url: System.fetch_env!("DATABASE_URL"),
      pool_size: 5,
      log: false,
      parameters: [timezone: "Asia/Tokyo"] ++ parameters
    ]

    start_supervised!(Supervisor.child_spec({Repo, options}, id: name))
    name
  end

  def migrate(repo, prefix, migration \\ Migration) do
    sql(repo, ~s(DROP SCHEMA IF EXISTS "#{prefix}" CASCADE))
    sql(repo, ~s(CREATE SCHEMA "#{prefix}"))

    if migration == OldMigration do
      sql(repo, """
      CREATE TYPE "#{prefix}".oban_job_state AS ENUM
      ('available', 'scheduled', 'executing', 'retryable', 'completed', 'discarded', 'cancelled')
      """)
    end

    options = [prefix: prefix, dynamic_repo: repo, log: false]
    :ok = Ecto.Migrator.up(Repo, 1, migration, options)
  end

  def start_oban(repo, options) do
    defaults = [
      name: :"oban_#{System.unique_integer([:positive])}",
      repo: Repo,
      get_dynamic_repo: fn -> repo end,
      notifier: Oban.Notifiers.Isolated,
      peer: Oban.Peers.Isolated,
      stage_interval: if(options[:queues] == [], do: :infinity, else: 50),
      shutdown_grace_period: 100
    ]

    options = Keyword.merge(defaults, options)
    start_supervised!(Supervisor.child_spec({Oban, options}, id: options[:name]))
    options[:name]
  end

  def insert(repo, prefix, queue, state, seconds_ago) do
    sql(
      repo,
      """
      INSERT INTO "#{prefix}".oban_jobs (queue, state, worker, args, inserted_at, scheduled_at)
      VALUES ($1, $2::text::"#{prefix}".oban_job_state, 'Worker', '{}',
        timezone('UTC', now()) - interval '1 day',
        timezone('UTC', now()) - make_interval(secs => $3))
      """,
      [queue, state, seconds_ago]
    )
  end

  def sql(repo, statement, parameters \\ []),
    do: Ecto.Adapters.SQL.query!(repo, statement, parameters, log: false)
end
