defmodule TijaraTides.Infrastructure.Persistence.JournalCompaction do
  @moduledoc """
  Maintenance rollup of the per-tick accrual postings that dominate journal storage.

  Request-less accruals become one sealed transaction per company, kind, ship, good
  and world day, carrying the group's largest ID, clock and revision and the nonzero
  per-account sums. Every other posting is kept verbatim, so per-account totals are
  unchanged. Stored balances are never touched, so the full audit after the rewrite,
  inside the same transaction, also refuses a history that already disagreed. Any
  mismatch rolls everything back, and a dry run always rolls back.
  """
  alias TijaraTides.Infrastructure.Persistence.{FinancialLedger, SchemaMaintenance}

  # Ticks post these without a request ID; a request marks a deliberate posting.
  @accruals ~w(ship_depreciation operations loan_interest warehouse_rent)
  @bucket_ms 86_400_000
  # Report periods start at multiples of a quarter, so a daily rollup never spans one.
  if rem(TijaraTides.Domain.Reporting.duration("quarter"), @bucket_ms) != 0,
    do: raise(CompileError, description: "Journal rollup days must divide report periods")

  # History is aggregated in full; give maintenance its own budget, as the audit does.
  @budget 600_000
  # Compile-time literals: CREATE TABLE AS takes no bind parameters.
  @compactable "kind IN (#{Enum.map_join(@accruals, ",", &"'#{&1}'")}) AND request_id IS NULL"
  @group "world_id,company_id,kind,ship_id,good_id,clock_ms/#{@bucket_ms}"
  @same_group "l.world_id=r.world_id AND l.company_id=r.company_id AND l.kind=r.kind AND l.ship_id IS NOT DISTINCT FROM r.ship_id AND l.good_id IS NOT DISTINCT FROM r.good_id AND l.day=r.day"

  def run(repo, opts \\ []) do
    apply? = Keyword.get(opts, :apply, false)

    result =
      repo.transaction(
        fn ->
          summary = repo |> compact() |> Map.put(:applied, apply?)
          if apply?, do: summary, else: repo.rollback({:dry_run, summary})
        end,
        timeout: @budget
      )

    case result do
      {:ok, summary} -> {:ok, summary}
      {:error, {:dry_run, summary}} -> {:ok, summary}
    end
  end

  defp compact(repo) do
    run = fn sql -> repo.query!(sql, [], timeout: @budget) end

    # Serialize with world claims and migrations, then supersede any running owner
    # so its next commit fails the epoch check instead of racing the rewrite.
    SchemaMaintenance.lock_claim(repo)
    SchemaMaintenance.fence_writers(repo)
    run.("LOCK TABLE game_journal_transactions,game_journal_entries IN ACCESS EXCLUSIVE MODE")
    worlds = run.("SELECT id FROM game_worlds ORDER BY id").rows |> List.flatten()

    [[transactions_before, entries_before, compacted]] =
      run.(
        "SELECT (SELECT count(*) FROM game_journal_transactions),(SELECT count(*) FROM game_journal_entries),(SELECT count(*) FROM game_journal_transactions WHERE #{@compactable})"
      ).rows

    run.(
      "CREATE TEMP TABLE journal_kept ON COMMIT DROP AS SELECT * FROM game_journal_transactions WHERE NOT (#{@compactable})"
    )

    run.(
      "CREATE TEMP TABLE journal_kept_entries ON COMMIT DROP AS SELECT e.* FROM game_journal_entries e JOIN journal_kept k ON k.id=e.transaction_id"
    )

    run.("""
    CREATE TEMP TABLE journal_rollups ON COMMIT DROP AS
    SELECT max(id) AS id,world_id,company_id,kind,ship_id,good_id,clock_ms/#{@bucket_ms} AS day,
     max(clock_ms) AS clock_ms,max(world_revision) AS world_revision
    FROM game_journal_transactions WHERE #{@compactable} GROUP BY #{@group}
    """)

    run.("""
    CREATE TEMP TABLE journal_rollup_lines ON COMMIT DROP AS
    SELECT world_id,company_id,kind,ship_id,good_id,clock_ms/#{@bucket_ms} AS day,account_code,
     sum(amount_cents)::bigint AS amount_cents
    FROM game_journal_transactions t JOIN game_journal_entries e ON e.transaction_id=t.id
    WHERE #{@compactable} GROUP BY #{@group},account_code HAVING sum(amount_cents)<>0
    """)

    # Lines that net to zero vanish; a rollup left with no lines vanishes with them.
    run.("""
    CREATE TEMP TABLE journal_rollup_entries ON COMMIT DROP AS
    SELECT r.id AS transaction_id,
     (row_number() OVER (PARTITION BY r.id ORDER BY l.account_code COLLATE "C")-1)::integer AS position,
     l.account_code,l.amount_cents
    FROM journal_rollups r JOIN journal_rollup_lines l ON #{@same_group}
    """)

    run.(
      "DELETE FROM journal_rollups r WHERE NOT EXISTS(SELECT 1 FROM journal_rollup_entries e WHERE e.transaction_id=r.id)"
    )

    # TRUNCATE frees the old files at commit without DELETE's per-row WAL, and fires
    # no row triggers. Identity is not restarted: new postings continue above every
    # retained ID. Only the insert-time guards are lifted, and only for this
    # transaction; rows go back already sealed and balanced.
    run.("TRUNCATE game_journal_entries,game_journal_transactions")
    run.("ALTER TABLE game_journal_transactions DISABLE TRIGGER new_journal_unsealed")
    run.("ALTER TABLE game_journal_entries DISABLE TRIGGER journal_entry_insert")

    run.(
      "INSERT INTO game_journal_transactions OVERRIDING SYSTEM VALUE SELECT * FROM journal_kept"
    )

    run.("""
    INSERT INTO game_journal_transactions(id,world_id,company_id,kind,clock_ms,world_revision,request_id,ship_id,good_id,sealed)
    OVERRIDING SYSTEM VALUE
    SELECT id,world_id,company_id,kind,clock_ms,world_revision,NULL,ship_id,good_id,true FROM journal_rollups
    """)

    run.("INSERT INTO game_journal_entries SELECT * FROM journal_kept_entries")

    run.(
      "INSERT INTO game_journal_entries(transaction_id,position,account_code,amount_cents) SELECT transaction_id,position,account_code,amount_cents FROM journal_rollup_entries"
    )

    # Deferred keys and the posted-journal check fire now, so a dry run tests them
    # too; PostgreSQL also refuses to re-enable triggers while their events pend.
    run.("SET CONSTRAINTS ALL IMMEDIATE")
    run.("ALTER TABLE game_journal_transactions ENABLE TRIGGER new_journal_unsealed")
    run.("ALTER TABLE game_journal_entries ENABLE TRIGGER journal_entry_insert")

    # The audit names history that disagrees with stored balances; the shape check
    # then catches rewrite defects that keep every sum, such as an empty rollup.
    audit(repo, worlds)

    unless run.("""
           SELECT 1 FROM game_journal_transactions t
           LEFT JOIN (SELECT transaction_id,count(*) AS n,sum(amount_cents) AS total FROM game_journal_entries GROUP BY 1) e
            ON e.transaction_id=t.id
           WHERE NOT t.sealed OR e.n IS NULL OR e.n<2 OR e.total<>0 LIMIT 1
           """).rows == [],
           do: raise(ArgumentError, "Compacted journal contains an unbalanced transaction")

    [[transactions_after, entries_after, kept, rollups]] =
      run.(
        "SELECT (SELECT count(*) FROM game_journal_transactions),(SELECT count(*) FROM game_journal_entries),(SELECT count(*) FROM journal_kept),(SELECT count(*) FROM journal_rollups)"
      ).rows

    %{
      worlds: length(worlds),
      transactions_before: transactions_before,
      entries_before: entries_before,
      transactions_after: transactions_after,
      entries_after: entries_after,
      kept_transactions: kept,
      compacted_transactions: compacted,
      rollups: rollups
    }
  end

  defp audit(repo, worlds),
    do: Enum.each(worlds, &FinancialLedger.audit(repo, &1, timeout: @budget))
end
