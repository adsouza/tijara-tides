defmodule TijaraTides.Infrastructure.Persistence.FinancialLedger do
  @moduledoc """
  Atomic posting and reconciliation; journal history stays in PostgreSQL, not world
  memory. Request-less accruals go through `AccrualBuffer` and reach the journal once
  per world day, so the ledger position is stored balances plus that buffer.
  """
  alias TijaraTides.Infrastructure.Persistence.AccrualBuffer

  # The SQL form of Warehouse.covered_until/1: a prepaid next term backs an auction
  # before it starts. Keep the two in step.
  @covered_until "w.expires_ms+coalesce(w.next_days,0)*#{TijaraTides.Domain.Warehouse.day_ms()}+CASE WHEN w.award_grace THEN w.grace_ms ELSE 0 END"

  def pending(before, after_state, key) do
    previous = Map.get(before, key, [])
    current = Map.get(after_state, key, [])

    unless Enum.take(current, length(previous)) == previous,
      do: raise(ArgumentError, "Pending event history changed")

    Enum.drop(current, length(previous))
  end

  @lot_columns ~w(world_id id parent_lot_id good_id original_quantity_lots expires_ms created_ms)

  # Cargo splits on every partial sale, so a busy tick creates lots in bulk and a
  # statement each would cost a round trip each inside the one transaction the tick
  # commits in. A split child may sit in the same statement as its parent: PostgreSQL
  # checks the self-referencing key once the statement has finished, not row by row.
  def write_lots(repo, world, before, after_state) do
    # Bind parameters are capped per statement, so very large batches are chunked.
    pending(before, after_state, :new_lots)
    |> Enum.chunk_every(max(1, div(60_000, length(@lot_columns))))
    |> Enum.each(fn chunk ->
      values =
        Enum.flat_map(chunk, fn lot ->
          [
            world,
            lot["id"],
            lot["parent_lot_id"],
            lot["good"],
            lot["quantity"],
            lot["expires_ms"],
            lot["created_ms"]
          ]
        end)

      placeholders =
        chunk
        |> Enum.with_index()
        |> Enum.map_join(",", fn {_, row} ->
          "(" <>
            Enum.map_join(1..length(@lot_columns), ",", fn n ->
              "$#{row * length(@lot_columns) + n}"
            end) <> ")"
        end)

      repo.query!(
        "INSERT INTO game_cargo_lots(#{Enum.join(@lot_columns, ",")}) VALUES #{placeholders}",
        values
      )
    end)
  end

  def post(repo, world, before, after_state, receipt) do
    request = if receipt, do: elem(receipt, 1)

    {buffered, direct} =
      pending(before, after_state, :journal)
      |> Enum.split_with(&AccrualBuffer.buffered?(&1, request))

    AccrualBuffer.write(repo, world, buffered, after_state.clock_ms, after_state.revision)

    for event <- direct do
      {accounts, amounts} = Enum.unzip(event.entries)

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

  def verify(repo, world, companies \\ nil, opts \\ []) do
    # Bounded by company/account count, rather than the growing journal history. Buffered
    # accruals have not reached stored balances yet, so they are counted alongside them.
    rows =
      repo.query!(
        """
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
          FROM (SELECT account_code,balance_cents FROM game_ledger_balances WHERE world_id=c.world_id AND company_id=c.id UNION ALL SELECT account_code,amount_cents FROM game_journal_accruals WHERE world_id=c.world_id AND company_id=c.id) b JOIN game_ledger_accounts a ON a.code=b.account_code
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
        """,
        [world, companies],
        opts
      ).rows

    unless rows == [], do: raise(ArgumentError, "Company balances do not reconcile with journal")
    :ok
  end

  @doc "Full historical comparison, followed by current-state reconciliation."
  def audit(repo, world, opts \\ []) do
    rows =
      repo.query!(
        """
        WITH actual AS (
          SELECT t.world_id,t.company_id,e.account_code,sum(e.amount_cents) AS amount
          FROM game_journal_transactions t JOIN game_journal_entries e ON e.transaction_id=t.id
          WHERE t.world_id=$1 AND t.sealed GROUP BY t.world_id,t.company_id,e.account_code
        )
        SELECT 1 FROM actual a FULL JOIN (SELECT * FROM game_ledger_balances WHERE world_id=$1) b
          USING(world_id,company_id,account_code)
        WHERE coalesce(a.amount,0)<>coalesce(b.balance_cents,0) LIMIT 1
        """,
        [world],
        opts
      ).rows

    unless rows == [], do: raise(ArgumentError, "Ledger totals disagree with journal history")
    verify(repo, world, nil, opts)
  end

  @doc "Audit every world in one read-only snapshot without claiming ownership."
  def audit_all(repo) do
    # History grows for the life of the world. Give maintenance a separate budget,
    # and pin a snapshot so concurrent postings cannot create false mismatches.
    repo.transaction(
      fn ->
        repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])
        worlds = repo.query!("SELECT id FROM game_worlds ORDER BY id", []).rows
        Enum.each(worlds, fn [world] -> audit(repo, world, timeout: 120_000) end)
        length(worlds)
      end,
      timeout: 120_000
    )
  end
end
