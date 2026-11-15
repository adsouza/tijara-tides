defmodule TijaraTides.JournalFixture do
  @moduledoc """
  Journal fixtures for tests that need real ticks and the events they post.

  `tick/2` and `persist/2` commit through the current path. `legacy_tick/2` and
  `legacy_persist/2` commit the way commit 6a120c0 did: one journal transaction
  per event. The legacy copies below are frozen text from that commit, not derived
  from current code, so history built with them stays what it was before the
  accrual buffer. The duplication is deliberate; do not refactor it away.
  """
  use Boundary,
    # The frozen copies below call Persistence internals (FinancialLedger, GameRows,
    # CommandStore) that the Infrastructure boundary does not export.
    check: [out: false]

  import ExUnit.Callbacks
  import ExUnit.Assertions

  alias TijaraTides.Infrastructure.Persistence.{Repo, GameStore, GameRows, FinancialLedger}
  alias TijaraTides.UseCases.{CommitPreparation, LifecycleCommands, WorldProjection}

  @covered_until "w.expires_ms+coalesce(w.next_days,0)*#{TijaraTides.Domain.Warehouse.day_ms()}+CASE WHEN w.award_grace THEN w.grace_ms ELSE 0 END"

  # Frozen from 6a120c0 FinancialLedger.verify/4 (its query, run for every company).
  @legacy_verify_sql """
  SELECT c.id FROM game_companies c
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(balance_cents) FILTER(WHERE account_code IN ('cash_available','cash_reserved')),0) AS cash,
     coalesce(sum(balance_cents) FILTER(WHERE account_code='cash_reserved'),0) AS reserved,
     -coalesce(sum(balance_cents) FILTER(WHERE account_code='payables'),0) AS unpaid,
     -coalesce(sum(balance_cents) FILTER(WHERE a.category IN ('revenue','expense') OR account_code='opening_profit'),0) AS profit,
     coalesce(sum(balance_cents) FILTER(WHERE account_code='inventory'),0) AS inventory,
     coalesce(sum(balance_cents) FILTER(WHERE account_code='fleet'),0) AS fleet,
     coalesce(sum(balance_cents) FILTER(WHERE account_code='prepaid_rent'),0) AS prepaid,
     coalesce(sum(balance_cents) FILTER(WHERE account_code='guarantee_escrow'),0) AS guarantees,
     -coalesce(sum(balance_cents) FILTER(WHERE account_code='loan_principal'),0) AS debt,
     -coalesce(sum(balance_cents) FILTER(WHERE account_code='loan_interest'),0) AS interest
    FROM game_ledger_balances b JOIN game_ledger_accounts a ON a.code=b.account_code WHERE b.world_id=c.world_id AND b.company_id=c.id
  ) b ON true
  WHERE c.world_id=$1 AND ($2::text[] IS NULL OR c.id=ANY($2::text[])) AND (c.cash_cents<>b.cash OR c.reserved_cents<>b.reserved OR c.unpaid_cents<>b.unpaid OR c.profit_cents<>b.profit
   OR b.guarantees<>(SELECT coalesce(sum(amount),0) FROM game_guarantees g WHERE g.world_id=c.world_id AND g.company_id=c.id AND g.status='pledged')
   OR c.unpaid_cents<>(SELECT coalesce(sum(remaining),0) FROM game_operating_bills o WHERE o.world_id=c.world_id AND o.company_id=c.id)
   OR EXISTS (SELECT 1 FROM game_loans l WHERE l.world_id=c.world_id AND l.company_id=c.id AND (l.principal_due<>(SELECT coalesce(sum(i.principal_due),0) FROM game_loan_installments i WHERE i.world_id=l.world_id AND i.loan_id=l.id) OR l.interest_due<>(SELECT coalesce(sum(i.interest_due),0) FROM game_loan_installments i WHERE i.world_id=l.world_id AND i.loan_id=l.id)))
   OR b.debt<>(SELECT coalesce(sum(remaining),0) FROM game_loans l WHERE l.world_id=c.world_id AND l.company_id=c.id)
   OR b.interest<>(SELECT coalesce(sum(interest_due + interest_accrued),0) FROM game_loans l WHERE l.world_id=c.world_id AND l.company_id=c.id)
   OR b.reserved<(SELECT coalesce(sum(o.quantity*o.price),0) FROM game_exchange_orders o WHERE o.world_id=c.world_id AND o.company_id=c.id AND o.side='buy') + (SELECT coalesce(sum(x.amount),0) FROM game_auction_bids x JOIN game_auctions a ON a.world_id=x.world_id AND a.id=x.auction_id WHERE x.world_id=c.world_id AND x.company_id=c.id AND a.status='scheduled') + (SELECT coalesce(sum(p.proceeds),0) FROM game_warehouse_liquidations p WHERE p.world_id=c.world_id AND p.company_id=c.id AND p.status<>'completed')
  + (SELECT coalesce(sum(s.fuel_total_cents-s.fuel_burned_cents),0) FROM game_ships s WHERE s.world_id=c.world_id AND s.company_id=c.id AND s.status='sailing')
  + (SELECT coalesce(sum(v.remaining),0) FROM game_visit_budgets v WHERE v.world_id=c.world_id AND v.company_id=c.id) + (SELECT coalesce(sum(d.accumulated),0) FROM game_departure_requests d WHERE d.world_id=c.world_id AND d.company_id=c.id)
   OR EXISTS(SELECT 1 FROM game_exchange_orders o JOIN game_warehouses w ON w.world_id=o.world_id AND w.id=o.warehouse_id WHERE o.world_id=c.world_id AND o.company_id=c.id AND (w.company_id<>o.company_id OR w.port<>o.port OR NOT EXISTS(SELECT 1 FROM game_warehouse_reservations r WHERE r.world_id=o.world_id AND r.order_id=o.id AND r.warehouse_id=o.warehouse_id AND r.company_id=o.company_id AND r.good=o.good AND r.quantity=o.quantity AND r.kind=CASE WHEN o.side='buy' THEN 'capacity' ELSE 'stock' END)))
   OR EXISTS(SELECT 1 FROM game_auctions a JOIN game_warehouses w ON w.world_id=a.world_id AND w.id=a.warehouse_id WHERE a.world_id=c.world_id AND a.company_id=c.id AND a.status='scheduled' AND (w.company_id<>a.company_id OR w.port<>a.port OR (a.liquidation_id IS NULL AND #{@covered_until}<a.closes_ms) OR (a.liquidation_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM game_warehouse_liquidations p WHERE p.world_id=a.world_id AND p.id=a.liquidation_id AND p.id=a.warehouse_id AND p.company_id=a.company_id AND p.status='liquidating')) OR NOT EXISTS(SELECT 1 FROM game_warehouse_reservations r WHERE r.world_id=a.world_id AND r.auction_id=a.id AND r.company_id=a.company_id AND r.warehouse_id=a.warehouse_id AND r.good=a.good AND r.kind='stock' AND r.quantity=a.quantity)))
   OR EXISTS(SELECT 1 FROM game_auction_bids x JOIN game_auctions a ON a.world_id=x.world_id AND a.id=x.auction_id JOIN game_warehouses w ON w.world_id=x.world_id AND w.id=x.warehouse_id WHERE x.world_id=c.world_id AND x.company_id=c.id AND a.status='scheduled' AND (w.company_id<>x.company_id OR w.port<>a.port OR #{@covered_until}<a.closes_ms OR x.company_id=a.company_id OR NOT EXISTS(SELECT 1 FROM game_warehouse_reservations r WHERE r.world_id=x.world_id AND r.bid_id=x.id AND r.company_id=x.company_id AND r.warehouse_id=x.warehouse_id AND r.good=a.good AND r.kind='capacity' AND r.quantity=a.quantity)))
   OR EXISTS(SELECT 1 FROM game_auctions a LEFT JOIN game_ships s ON s.world_id=a.world_id AND s.id=a.ship_id WHERE a.world_id=c.world_id AND a.company_id=c.id AND a.ship_id IS NOT NULL AND a.status='scheduled' AND (s.id IS NULL OR s.company_id<>a.company_id OR s.status<>'docked' OR EXISTS(SELECT 1 FROM game_cargo_holdings h WHERE h.world_id=s.world_id AND h.ship_id=s.id)))
   OR EXISTS(SELECT 1 FROM game_auction_bids x JOIN game_auctions a ON a.world_id=x.world_id AND a.id=x.auction_id LEFT JOIN game_companies seller ON seller.world_id=a.world_id AND seller.id=a.company_id WHERE x.world_id=c.world_id AND x.company_id=c.id AND a.status='scheduled' AND ((a.ship_id IS NULL AND x.warehouse_id IS NULL) OR (a.ship_id IS NOT NULL AND x.warehouse_id IS NOT NULL) OR (seller.bankruptcy_ms IS NOT NULL AND seller.account_id=c.account_id)))
   OR b.prepaid<>(SELECT coalesce(sum(prepaid+next_rent),0) FROM game_warehouses w WHERE w.world_id=c.world_id AND w.company_id=c.id)
   OR b.inventory<>(SELECT coalesce(sum(h.quantity_lots*h.unit_cost_cents),0) FROM game_cargo_holdings h LEFT JOIN game_ships s ON s.world_id=h.world_id AND s.id=h.ship_id LEFT JOIN game_warehouses w ON w.world_id=h.world_id AND w.id=h.warehouse_id WHERE h.world_id=c.world_id AND coalesce(s.company_id,w.company_id)=c.id)
   OR b.fleet<>(SELECT coalesce(sum(book_value_cents),0) FROM game_ships s WHERE s.world_id=c.world_id AND s.company_id=c.id))
  """

  # Frozen from 6a120c0 FinancialLedger.audit/3 (its history comparison).
  @legacy_history_sql """
  WITH actual AS (
    SELECT t.world_id,t.company_id,e.account_code,sum(e.amount_cents) AS amount
    FROM game_journal_transactions t JOIN game_journal_entries e ON e.transaction_id=t.id
    WHERE t.world_id=$1 AND t.sealed GROUP BY t.world_id,t.company_id,e.account_code
  )
  SELECT 1 FROM actual a FULL JOIN (SELECT * FROM game_ledger_balances WHERE world_id=$1) b
    USING(world_id,company_id,account_code)
  WHERE coalesce(a.amount,0)<>coalesce(b.balance_cents,0) LIMIT 1
  """

  @doc "A disposable database per test, for tests that rewrite the journal of every world."
  def own_database(prefix) do
    port = System.fetch_env!("TIJARA_TEST_DB_PORT") |> String.to_integer()
    database = prefix <> String.replace(Ecto.UUID.generate(), "-", "")
    config = [hostname: "127.0.0.1", port: port, username: "postgres"]
    {:ok, admin} = Postgrex.start_link(config ++ [database: "postgres"])
    Postgrex.query!(admin, "CREATE DATABASE #{database}", [])
    GenServer.stop(admin)
    start_supervised!({Repo, config ++ [database: database, pool_size: 4]})

    Ecto.Migrator.run(Repo, apply(TijaraTides.TestMigrations, :all, []), :up,
      all: true,
      log: false
    )

    on_exit(fn ->
      {:ok, admin} = Postgrex.start_link(config ++ [database: "postgres"])
      Postgrex.query!(admin, "DROP DATABASE #{database} WITH (FORCE)", [])
      GenServer.stop(admin)
    end)

    :ok
  end

  @doc "One real tick through the current commit path; returns the journal events it posted."
  def tick(c, ms), do: run_tick(c, ms, :current)

  @doc "Like `SqlReplay.persist/2`, but also returns the journal events it posted."
  def persist(c, next), do: run_persist(c, next, :current)

  @doc "One real tick committed the pre-change way; returns the journal events it posted."
  def legacy_tick(c, ms), do: run_tick(c, ms, :legacy)

  @doc "`persist/2` committed the pre-change way."
  def legacy_persist(c, next), do: run_persist(c, next, :legacy)

  @doc "The pre-change audit: history against balances, then verify without the buffer."
  def legacy_audit(repo, world) do
    rows = repo.query!(@legacy_history_sql, [world]).rows
    unless rows == [], do: raise(ArgumentError, "Ledger totals disagree with journal history")
    rows = repo.query!(@legacy_verify_sql, [world, nil]).rows
    unless rows == [], do: raise(ArgumentError, "Company balances do not reconcile with journal")
    :ok
  end

  @doc false
  def commit(:current, repo, world, before, after_state),
    do: GameStore.commit(repo, world, before.epoch, before, after_state)

  def commit(:legacy, repo, world, before, after_state),
    do: legacy_commit(repo, world, before.epoch, before, after_state)

  @doc false
  def posted(before, after_state) do
    Enum.map(
      FinancialLedger.pending(before, after_state, :journal),
      &Map.put(&1, :revision, after_state.revision)
    )
  end

  defp run_tick(c, ms, path) do
    state = :sys.get_state(c.server)

    context = %{
      id: Ecto.UUID.generate(),
      auction_seed: Ecto.UUID.generate(),
      wall_ms: c.opts[:wall_clock].(),
      catalogue: state.catalogue
    }

    store = {__MODULE__.Store, %{repo: Repo, world_id: c.world, path: path, parent: self()}}

    assert {:ok, %{game: game}} =
             LifecycleCommands.run(state.game, {:advance, ms}, context, store)

    install(c, game)
    collect_posted([])
  end

  defp run_persist(c, next, path) do
    before = :sys.get_state(c.server).game
    prepared = CommitPreparation.prepare(before, %{next | revision: before.revision + 1})
    events = posted(before, prepared)
    assert {:ok, :ok} = commit(path, Repo, c.world, before, prepared)
    install(c, CommitPreparation.accepted(prepared))
    events
  end

  defp install(c, game) do
    :sys.replace_state(c.server, fn state ->
      %{state | game: game, projection: WorldProjection.build(game, state.catalogue)}
    end)
  end

  # Replans can commit more than once, so concatenate every message the run sent.
  defp collect_posted(acc) do
    receive do
      {:posted, events} -> collect_posted(acc ++ events)
    after
      0 -> acc
    end
  end

  # Frozen from 6a120c0 GameStore.commit/7 with `receipt = nil`. The write_lots,
  # GameRows.write and verify steps stay the current ones.
  defp legacy_commit(repo, world_id, epoch, before, after_state) do
    repo.transaction(fn ->
      %{rows: rows} =
        repo.query!("SELECT epoch FROM game_worlds WHERE id=$1 FOR UPDATE", [world_id])

      if rows != [[epoch]], do: repo.rollback(:ownership_lost)

      FinancialLedger.write_lots(repo, world_id, before, after_state)
      GameRows.write(repo, world_id, before, after_state)
      legacy_post(repo, world_id, before, after_state, nil)

      FinancialLedger.verify(
        repo,
        world_id,
        TijaraTides.Domain.ChangeSet.affected_companies(before, after_state)
      )

      repo.query!("UPDATE game_worlds SET clock_ms=$2,revision=$3 WHERE id=$1", [
        world_id,
        after_state.clock_ms,
        after_state.revision
      ])

      :ok
    end)
  end

  # Frozen from 6a120c0 FinancialLedger.post/5, made private.
  defp legacy_post(repo, world, before, after_state, receipt) do
    for event <- FinancialLedger.pending(before, after_state, :journal) do
      {accounts, amounts} = Enum.unzip(event.entries)
      request = if receipt, do: elem(receipt, 1)

      repo.query!("SELECT post_game_journal($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)", [
        world,
        event.company,
        event.kind,
        event.clock_ms,
        after_state.revision,
        request,
        event.ship,
        event.good,
        accounts,
        amounts
      ])
    end
  end

  defmodule Store do
    @moduledoc "Command store that reports the journal events each commit posts to its parent."
    @behaviour TijaraTides.UseCases.CommandStore
    alias TijaraTides.Infrastructure.Persistence.CommandStore

    @impl true
    defdelegate reload(context, game), to: CommandStore

    @impl true
    defdelegate allocate_lot_ids(context, count), to: CommandStore

    @impl true
    defdelegate receipt(context, account, request, fingerprint), to: CommandStore

    @impl true
    defdelegate restore(context, game, operation), to: CommandStore

    @impl true
    def commit(
          %{parent: parent, path: path, repo: repo, world_id: world},
          before,
          after_state,
          nil
        ) do
      send(parent, {:posted, TijaraTides.JournalFixture.posted(before, after_state)})
      TijaraTides.JournalFixture.commit(path, repo, world, before, after_state)
    end
  end
end
