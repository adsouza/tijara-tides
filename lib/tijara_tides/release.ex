defmodule TijaraTides.Release do
  @moduledoc "Explicit database maintenance and operator invitation commands."
  use Boundary,
    top_level?: true,
    deps: [TijaraTides.Infrastructure, Ecto, Ecto.Repo, Ecto.Adapters.SQL, Ecto.Migrator]

  alias TijaraTides.Infrastructure.Persistence.{Repo, SchemaMaintenance, GameStore}

  @doc "Container startup: migrate configured storage before starting the application."
  def migrate_if_configured do
    Application.load(:tijara_tides)
    if Application.get_env(:tijara_tides, :start_repo, false), do: migrate(), else: :ok
  end

  def migrate do
    with_repo("Migration", fn repo -> migrate_repo(repo) end)
  end

  @doc false
  def migrate_repo(repo, source \\ Application.app_dir(:tijara_tides, "priv/repo/migrations")) do
    :ok = TijaraTides.Release.DatabaseWait.await(repo)

    SchemaMaintenance.with_lock(repo, fn ->
      migrations = Ecto.Migrator.migrations(repo, source)

      if Enum.any?(migrations, fn {status, _, name} ->
           status == :up and name == "** FILE NOT FOUND **"
         end),
         do:
           raise(
             "Database contains migrations absent from this release; refusing a schema-incompatible rollback"
           )

      if Enum.any?(migrations, fn {status, _, _} -> status == :down end) do
        SchemaMaintenance.fence_writers(repo)
        Ecto.Migrator.run(repo, source, :up, all: true)
      else
        IO.puts("Database schema is current. No migration needed.")
        []
      end
    end)
  end

  @doc """
  Roll back the latest applied migration, with the normal server stopped.

  Only the latest applied migration may be rolled back, and the call raises unless
  Ecto reports rolling back exactly that version. The migration's `down` takes
  the claim lock and fences every running owner itself, inside its own transaction.
  This function must not hold `SchemaMaintenance.with_lock`: Ecto runs each migration
  on another connection, whose advisory lock on the same key would wait forever.
  """
  def rollback(version) when is_integer(version) do
    with_repo("Migration rollback", fn repo -> rollback_repo(repo, version) end)
  end

  @doc false
  def rollback_repo(
        repo,
        version,
        source \\ Application.app_dir(:tijara_tides, "priv/repo/migrations")
      ) do
    :ok = TijaraTides.Release.DatabaseWait.await(repo)
    latest = repo |> Ecto.Migrator.migrated_versions() |> Enum.max(fn -> nil end)

    if is_nil(latest), do: raise("No applied migrations to roll back")

    if version != latest,
      do: raise("Only the latest applied migration can be rolled back; latest is #{latest}")

    # Ecto skips an applied version whose file the source lacks and returns [].
    case Ecto.Migrator.run(repo, source, :down, to: version) do
      [^version] = rolled ->
        IO.puts("Rolled back migration #{version}.")
        rolled

      _ ->
        raise "Migration #{version} was not rolled back"
    end
  end

  def check_database do
    with_repo("Connectivity check", fn repo ->
      %{rows: [[1]]} = Ecto.Adapters.SQL.query!(repo, "SELECT 1", [], log: false)
      IO.puts("Database connection verified. No data changed.")
      :ok
    end)
  end

  @doc "Read-only full ledger audit; safe alongside a running world or after a restore."
  def audit_ledger do
    with_repo("Full ledger audit", &audit_ledger_repo/1)
  end

  @doc false
  def audit_ledger_repo(repo) do
    {:ok, worlds} = GameStore.audit(repo)
    IO.puts("Full ledger audit passed for #{worlds} world(s). No data changed.")
    :ok
  end

  @doc """
  Roll per-tick accrual postings into daily journal rows, keeping every other posting.

  A dry run unless `apply: true`. Stop the normal server first: compaction fences the
  current owner, which must then restart.
  """
  def compact_journal(opts \\ []) do
    with_repo("Journal compaction", &compact_journal_repo(&1, opts))
  end

  @doc false
  def compact_journal_repo(repo, opts) do
    {:ok, s} = GameStore.compact_journal(repo, opts)

    counts =
      "#{s.transactions_before} transactions (#{s.entries_before} entries) " <>
        "#{if s.applied, do: "became", else: "would become"} #{s.transactions_after} " <>
        "(#{s.entries_after}); #{s.compacted_transactions} accruals into #{s.rollups} daily rows, " <>
        "#{s.kept_transactions} other postings kept, #{s.worlds} world(s)."

    if s.applied,
      do: IO.puts("Journal compaction applied: #{counts} Ledger audit passed."),
      else: IO.puts("Journal compaction dry run: #{counts} Ledger audit passed. No data changed.")

    s
  end

  @doc "Create a launch invitation with the normal server stopped. Call via eval or mix run --no-start."
  def seed do
    prepare_target("Launch invitation")
    {:ok, _} = Application.ensure_all_started(:tijara_tides)

    case TijaraTides.Infrastructure.GameServer.seed() do
      {:ok, code} -> IO.puts("Launch-root invitation (single use): #{code}")
      {:error, reason} -> raise "Game is unavailable: #{reason}"
    end
  end

  @doc "Grant invitation allowance via RPC, or standalone with the normal server stopped."
  def grant_invitations(selector, count, request_id) do
    prepare_target("Invitation grant")

    case TijaraTides.Infrastructure.GameServer.validate_invitation_grant(
           selector,
           count,
           request_id
         ) do
      {:ok, selector} ->
        {:ok, _} = Application.ensure_all_started(:tijara_tides)

        case TijaraTides.Infrastructure.GameServer.grant_invitations(selector, count, request_id) do
          {:ok, result} ->
            IO.puts("Invitation grant receipt: #{Jason.encode!(result)}")
            result

          {:error, reason} ->
            raise "Invitation grant failed: #{reason}"
        end

      {:error, reason} ->
        raise "Invalid invitation grant: #{reason}"
    end
  end

  @doc "Promote an existing account via RPC, or standalone with the normal server stopped."
  def promote_operator(selector, request_id) do
    prepare_target("Operator promotion")

    case TijaraTides.Infrastructure.GameServer.validate_operator_promotion(selector, request_id) do
      {:ok, selector} ->
        {:ok, _} = Application.ensure_all_started(:tijara_tides)

        case TijaraTides.Infrastructure.GameServer.promote_operator(selector, request_id) do
          {:ok, result} ->
            IO.puts("Operator promotion receipt: #{Jason.encode!(result)}")
            result

          {:error, reason} ->
            raise "Operator promotion failed: #{reason}"
        end

      {:error, reason} ->
        raise "Invalid operator promotion: #{reason}"
    end
  end

  @doc false
  def prepare_target(operation) do
    Application.load(:tijara_tides)

    if System.get_env("DATABASE_URL") && System.get_env("TIJARA_LOCAL_DB_PORT") do
      raise "Both DATABASE_URL and TIJARA_LOCAL_DB_PORT are set; unset the unintended target"
    end

    unless Application.get_env(:tijara_tides, :start_repo, false),
      do: raise("Game storage is not configured")

    config = Repo.config()
    IO.puts("#{operation} target: #{target(config)}")
    :ok
  end

  defp with_repo(operation, fun) do
    prepare_target(operation)
    {:ok, result, _} = Ecto.Migrator.with_repo(Repo, fun, pool_size: 4)
    result
  end

  @doc false
  def target(config) do
    # Repo.config resolves URL fields. Never print the URL, username or password.
    host = Keyword.fetch!(config, :hostname)
    database = Keyword.fetch!(config, :database)
    "#{host}:#{Keyword.get(config, :port, 5432)}/#{database}"
  end
end
