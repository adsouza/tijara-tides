# Journal accrual buffer: one journal transaction per accrual group per day

Stops per-tick cost accruals from appending journal rows every tick. Each tick's
accruals are added to a small buffer table, and each group is posted to the
journal once per world day as one sealed transaction. Gameplay, balances and
reports stay exactly as they are. Written 2026-11-15.

## Intent

Every tick (about 3 s of active world time) posts a separate journal transaction
for each ship's depreciation, each ship's operating costs, each open loan's
interest and each warehouse lease's rent. On 15 November 2026 these made up 91.5%
of a production journal that had grown to 843 MB of an 866 MB Neon database (1 GB
Free cap) after 112 active hours: about 33 transactions per tick, roughly 20 MB
per active hour with 15 ships. Reaching the cap blocks inserts, which fails the
world commit and pauses every player. The journal compaction command
(`scripts/compact-journal.exs`) reclaimed the space, but the journal grows back at
the same rate.

Success means that while a world runs, the journal grows with the number of
accrual groups per active world day (about 40 a day for the production world
today), not with the number of ticks, and that nobody playing can tell the
change happened.

Decisions taken during design:

| Question | Decision |
|---|---|
| Approach | Buffer accruals in a table; post each group to the journal once per world day |
| Gameplay cadence | Unchanged: costs are still charged every tick |
| Grouping | World, company, kind, ship, cargo type and world day: the same grouping as journal compaction |
| Per-ship detail | Kept: ship depreciation and operations stay per ship |
| Which events are buffered | Request-less `ship_depreciation`, `operations`, `loan_interest`, `warehouse_rent`, the kinds compaction rolls up |

## Goals, non-goals, anti-goals

Goals:

- Ticks append no journal transactions for buffered kinds within a world day.
- When a world day ends, each buffered group becomes one sealed, balanced journal
  transaction in the shape journal compaction produces, so running compaction on
  that history changes nothing.
- Company fields, ship book values, ledger checks, the full audit and financial
  reports behave exactly as now. The every-commit check and the audit still catch
  every mismatch they catch today.
- A tick writes all its buffered accruals in one database round trip instead of
  one `post_game_journal` call per event.

Non-goals:

- Changing how often costs are charged in the game, or any cost formula.
- Reducing journal rows for events that are not buffered (trades, departures,
  piracy, auctions and so on). They are rare next to accruals.
- Removing the journal compaction command. It remains for history written before
  this change and as a general maintenance tool.
- Reducing `game_ledger_balances` updates; they already happen in place.

Anti-goals (a failure even if it technically works):

- Any visible change to cash, fuel, book value, profit, unpaid bills or reports.
- Relaxing the append-only journal triggers or letting anything except journal
  posting write `game_ledger_balances`.
- Losing per-ship cost attribution in the journal.
- A new way for a normal tick to raise. A raise reachable from a tick pauses the
  world; the only new raises allowed are ones that mean stored data is already
  corrupt.

## How it works today

- `Fleet.advance/2` calls `CompanyFinanceWorld.ship_operations/4` for every ship
  each tick. It posts `ship_depreciation` (depreciation expense against `fleet`)
  and `operations` (fuel, crew, maintenance, spoilage against cash, reserved cash,
  payables and inventory), each tagged with the ship.
- `FinancialSettlement.settle/1` runs twice a tick and posts `loan_interest` per
  open loan. `WarehouseLeases.advance/2` posts `warehouse_rent` per lease.
- `Journal.post/5` appends each balanced event to `state.journal`.
  `CommitPreparation.prepare/2` feeds those events to `Reporting.post/3` at each
  event's clock, which keeps the capital-time integral exact.
- `GameStore.commit/7` calls `FinancialLedger.post/5`, which calls
  `post_game_journal(...)` once per event. The function inserts the header and
  entries and seals it. The `seal_journal` trigger checks the balance and adds
  the lines to `game_ledger_balances`.
- `FinancialLedger.verify/4` then checks the affected companies' cash, reserved
  cash, unpaid costs, profit, inventory, fleet, prepaid rent, guarantees, debt and
  interest against `game_ledger_balances`. Claim and reload run the same check.
- `FinancialLedger.audit/3` compares summed journal history with
  `game_ledger_balances`, then runs `verify`.
- Tick commits carry no receipt, so their events have no request ID. Command
  commits carry the command's request ID on every event.

Nothing at runtime reads journal history. Accounts are per company (`fleet` is
one account per company), and the cost formulas carry remainders (crew wages,
interest) so totals do not depend on posting frequency.

## Design

### The buffer table

A new table, `game_journal_accruals`, holds the lines of today's buffered
accruals, summed per group and account:

| Column | Meaning |
|---|---|
| `world_id`, `company_id` | Owner; foreign key to `game_companies`, deferred like the journal's |
| `day` | `clock_ms div 86_400_000` of the events summed into the row |
| `kind` | Journal kind, one of the buffered kinds |
| `ship_id` | Optional; foreign key to `game_ship_identities`, like the journal, so a retired ship's row stays valid |
| `good_id` | Optional; foreign key to `game_cargo_types` |
| `account_code` | Foreign key to `game_ledger_accounts` |
| `amount_cents` | Running sum for the day (may be zero) |
| `clock_ms`, `world_revision` | Latest event clock and commit revision summed into the row |

The row key is unique over `(world_id, company_id, day, kind, ship_id, good_id,
account_code)` with `NULLS NOT DISTINCT`, so a null ship or cargo type still
identifies one row. That needs PostgreSQL 15 or later; Neon and local tests run
18, and CI's Ubuntu image ships 16. A `(world_id, day)` index serves the day
close. Keep updated columns (`amount_cents`, `clock_ms`, `world_revision`) out
of every index so per-tick updates stay heap-only.

The buffer is not part of world memory, like the journal: it is written and read
only by `FinancialLedger`, inside the fenced commit transaction.

### Posting

`FinancialLedger.post/5` splits a commit's pending events:

- **Buffered:** the commit has no request ID and the event's kind is one of the
  buffered kinds. Ticks are the main source, but some other commits also have no
  request ID (startup, dormancy checks, owner visits, sign-out, invitation
  redemption). Their accrual events are buffered too, under the same rule
  compaction uses (`request_id IS NULL`).
- **Everything else:** posted with `post_game_journal` exactly as today, in event
  order.

The buffered events' lines go to the database in one statement, as arrays (no
bind-parameter limit). The SQL groups them by key before the upsert, because
PostgreSQL rejects an `INSERT … ON CONFLICT DO UPDATE` that touches the same row
twice, and one tick can post several events with the same key (interest on two
loans, settlement running twice). An existing row has its amount added to and
its clock and revision raised.

Each line's day comes from its event's `clock_ms`. Zero lines are dropped before
writing, as `post_game_journal` drops them today. The statement also rejects any
event whose lines do not sum to zero, as `seal_journal` does at posting today.
That way a fault surfaces in the commit that caused it, not at the next day
close. `Journal.post/5` already refuses unbalanced events in the domain, so this
check guards the adapter's own argument building.

### Closing a day

In the same statement, after the upsert, every buffer row of the world whose
`day` is before the commit's day (`after_state.clock_ms div 86_400_000`) is
posted and deleted:

- One journal transaction per `(company, day, kind, ship, good)` group, through
  `post_game_journal`, so the existing triggers check the balance and update
  `game_ledger_balances`.
- Lines ordered by `account_code COLLATE "C"`. Zero sums are dropped. A group
  whose lines all sum to zero posts nothing and is just deleted.
- `clock_ms` and `world_revision` are the group's maximums. The request ID is
  null.

This leaves an invariant: after any commit that writes buffered accruals, the
buffer holds rows for that commit's day only. A day that ends while the server
sleeps closes on the first tick after it wakes. Commits that write no buffered
events never close a day, so player commands and most lifecycle operations gain
no latency.

Because a group's lines are sums of balanced events, the group always balances.
If it does not, `seal_journal` raises "Journal must balance". That pauses the
world, but it only happens if the buffer was corrupted, and today the same
corruption would fail the same trigger.

### Checking balances

The world's ledger position is now the stored balances plus the buffer:

- `verify/4` sums `game_ledger_balances` and the company's buffer rows together
  wherever it reads balances today. Claim, reload and every commit get this.
- `audit/3` keeps its history comparison against `game_ledger_balances` alone,
  because posted history still maintains exactly those balances, and then runs
  the new `verify`. So the audit covers the journal and the buffer together.
- Nothing else writes `game_ledger_balances`; the `ledger_balance_write` trigger
  still allows only journal posting.

A buffer row that is lost, duplicated or altered makes company fields disagree
with balances plus buffer. The next commit for that company raises "Company
balances do not reconcile with journal", the same response as a bad posting
today.

### Reporting

`CommitPreparation` and `Reporting` are unchanged. They read in-memory events,
which still arrive every tick; posting from the buffer at day close goes through
SQL only and is never reported a second time.

### Journal compaction

`JournalCompaction` keeps working:

- It leaves the buffer alone. Its audit uses the new `verify`, so it still checks
  the whole position.
- Posted day groups match its grouping and bucket exactly, so on such history it
  rewrites identical rows.
- Today the buffered kinds and the day length live in `JournalCompaction`
  (`@accruals`, `@bucket_ms`). Move them to one place both modules read, so the
  two cannot drift apart. The compile-time check that a day divides the report
  quarter stays with them.

### Migration and rollback

The migration creates the table and its index; it is additive and starts empty.
An older release reading a database with buffer rows would fail its own `verify`
and refuse to claim the world. The migration's `down` therefore closes every
buffered row (all days, as above) into the journal, then drops the table.

The `down` first takes the claim lock and fences writers (epoch plus one, as
`SchemaMaintenance.lock_claim/1` and `fence_writers/1` do), and locks the buffer
table. So no tick can add rows between closing the buffer and dropping the table.

Releases have no rollback command and Render Free has no shell. Rollback
therefore follows the compaction runbook: suspend the service, run the
migration rollback for this one migration from a checkout of the new code with
`DATABASE_URL` set, then deploy the older release. Deploying forward needs
nothing extra.

## Testing

Database tests (`:game_database`), written before the code. Each one is checked by
breaking the behavior it guards once:

1. Ticks within one world day append no journal transactions for buffered kinds.
   The buffer rows equal an independent oracle: the sum of those ticks' in-memory
   events by key. Every commit passes `verify`.
2. The first tick after a day ends posts one sealed transaction per group with the
   oracle's lines, ordered accounts, maximum clock and revision, and null request.
   The old day's rows are gone, `game_ledger_balances` moved by exactly those
   lines, and `audit` passes.
3. Each key column changes a visible output. Use fixtures with non-empty results:
   two worlds, two companies, a null-ship kind (`loan_interest`) next to per-ship
   kinds, two ships of one company, and two days. No buffered kind carries a
   cargo type today, so one made-up buffered event with a cargo type is needed
   before the `good_id` part of the key can affect a result. Dropping any key
   column from the grouping or the day close makes a test fail.
4. A command's accrual events (request ID present) and every non-buffered kind
   post directly, as today.
5. `verify` fails when a buffer row is changed, and when verify ignores the
   buffer. The buffered write rejects an unbalanced event in the commit that
   carries it.
6. Restarting with a non-empty buffer: claim passes `verify`, and later ticks keep
   adding to the same rows.
7. A ship retired mid-day still closes its group at day end.
8. Journal compaction on buffered history is a no-op and leaves the buffer alone.
   Compaction's own tests still cover per-tick history written before this
   change, built as described below.
9. The migration's `down` closes all buffered rows into the journal, drops the
   table, and the pre-change checks pass. The new `verify` cannot run once the
   table is gone, so this test keeps a frozen copy of the pre-change verify query.
10. A world that runs for several days produces journal growth proportional to
    days times groups, independent of the tick count (for example, 2 days at 3 s
    and at 30 s ticks give the same number of accrual transactions).

**History from before this change.** The compaction tests (and test 9) need
per-tick journal rows like those already in production. After this change, real
ticks no longer write them, and `Sql.persist` commits without a request ID, so
its made-up events would be buffered too. The fixture therefore builds that
history with a test-support helper. The helper takes real domain events from
real ticks and commits them the pre-change way: it writes the rows, posts each
event with `post_game_journal`, then verifies. Its posting loop is a frozen copy
of today's `FinancialLedger.post/5`. That keeps the real producer of the events,
needs no hand-adjusted cash or profit, and adds no test-only switch to production
code.

Gates: `mix precommit` and `python3 scripts/test-game-db.py` with zero warnings.

## Documentation to update in the same change

- `docs/ledger.md`, "Posting and recovery" and "Inspection": the buffer, the day
  close and the "balances plus buffer" check. That section also still says
  startup audits history (it reconciles balances without scanning history) and
  that depreciation is future work; correct both while rewriting it.
- `docs/database.md`: the schema table row, the full ledger audit, and the journal
  compaction section (new accruals now arrive one per group per day, so
  compaction mainly matters for older history), plus a migration note with the
  rollback instruction.
- `docs/IMPLEMENTATION.md` (accounting foundations) and `docs/architecture.md`
  (persistence paragraph), where they mention per-tick posting or compaction.

## Approaches considered

- **A. Buffer, close daily (chosen).** Exact gameplay, journal growth bounded per
  day, triggers untouched, same shape as compaction. Costs a new table, changes
  to posting, verify and audit, and database tests.
- **B. Charge costs less often in the game** (every world minute or hour).
  Simpler storage, but cash, fuel, book value and profit would move in steps.
  Players could spend cash that wages need between charges, which turns into
  unpaid bills that block departures. Settling before every command would be a
  reconcile sweep in command dispatch, which the architecture rules forbid.
- **C. One transaction per company per tick.** Small change, about 3–4x fewer
  rows, but growth still tracks active time. Its per-tick merge is part of A's
  grouped write anyway.
- **Not considered further:** an open journal transaction updated in place
  (relaxes the append-only triggers), and automatic compaction (still writes per
  tick, and deleting sealed history needs the triggers relaxed).

## Calls made after the builder review

These are the author's calls, not decisions taken with the user:

- Pre-change history for tests comes from a test-support helper that posts real
  events the old way, not from a production switch or hand-written rows.
- Rollback runs the migration's `down` from a checkout after suspending the
  service. The `down` fences the owner and locks the buffer first.
- The buffered write checks each event's balance, so a fault fails the commit
  that caused it.
- Every commit without a request ID buffers its accrual events, and only commits
  that write buffered events close a day.
- `good_id` stays in the key for parity with compaction even though no buffered
  kind uses it yet; a made-up event covers it in tests.

## Left to the builder

- Table, index and SQL function names; whether the upsert and day close are one
  SQL function or two statements in one round trip.
- Whether `verify` reads balances plus buffer through a view or an inline union.
- Where the shared buffered-kind list and day length live, provided both
  `FinancialLedger` and `JournalCompaction` read the same definition.
- Fill factor or other storage tuning for the buffer table.
- Exact fixtures and helpers for the tests above.
