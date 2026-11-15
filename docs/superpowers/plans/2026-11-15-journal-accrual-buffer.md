# Journal Accrual Buffer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use
> superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ticks add their accruals to a buffer table, and each group is posted to
the journal once per world day, so the journal grows with groups per day instead
of with ticks.

**Architecture:** A new `game_journal_accruals` table, written only by
`FinancialLedger` inside the fenced commit. One SQL function upserts a commit's
request-less accrual lines, grouped per key, then closes every earlier day into
sealed journal transactions through `post_game_journal`. `verify/4` reads
balances plus buffer. The domain, reporting and journal triggers do not change.

**Tech Stack:** Elixir/Phoenix, Ecto SQL 3.14 migrations, PostgreSQL 15+
(PL/pgSQL), ExUnit `:game_database` tests on the disposable cluster.

**Spec:** `docs/superpowers/specs/2026-11-15-journal-accrual-buffer-design.md`

## Global Constraints

- Buffered kinds: `ship_depreciation`, `operations`, `loan_interest`,
  `warehouse_rent`. An event is buffered only when its commit has no request ID.
- World day = `86_400_000` ms. Day of a line = `div(event.clock_ms, 86_400_000)`.
  The commit's day = `div(after_state.clock_ms, 86_400_000)`. The day length
  must divide `Reporting.duration("quarter")`, checked at compile time.
- `UNIQUE NULLS NOT DISTINCT` needs PostgreSQL 15 or later. Local tests and Neon
  run 18; CI runs 16.
- The journal triggers stay exactly as they are. Only journal posting writes
  `game_ledger_balances`.
- New raises are allowed only for corrupt data or bad adapter arguments. A tick
  must never raise on valid domain events.
- Database tests run only through `python3 scripts/test-game-db.py`, never
  against `DATABASE_URL`.
- Compile and test output must have zero warnings. Count them in saved logs, and
  keep the full logs in the scratchpad.
- Commit nothing unless the user asks. Work on `main`, create no branch, and
  never use `--no-verify`.
- Ask before running anything beyond the project's own gates that loads the
  machine heavily.
- Markdown is hard-wrapped near 80 columns. Edit whole paragraphs and rewrap.
- Frozen copies come from commit `6a120c0`, via `git show
  6a120c0:<path>`. Copy them verbatim; do not rederive them from the new code.

## Review Focus

1. **A catch-up tick spanning several days** (the server slept, then one tick
   advances days at once). Every elapsed day closes in that commit, and the
   buffer then holds only the commit's day. Test in Task 3.
2. **A tick that lands exactly on midnight.** Events at `k * 86_400_000` belong
   to day `k`, and the same commit closes day `k-1`. Test in Task 2.
3. **A group whose lines all net to zero, or a group with one zero account.** The
   first posts nothing and is deleted; the second posts without the zero line.
   Test in Task 2.
4. **Rolling back with stale days in several worlds.** A sleeping world can still
   hold an old day. `down` must close every day of every world. Test in Task 4.
5. **A restart while the buffer holds rows, with midnight passing before the
   next tick.** Claim passes `verify`, and the first tick closes the old day.
   Test in Task 3.

---

## File structure

| File | Responsibility |
|---|---|
| `lib/tijara_tides/infrastructure/persistence/accrual_buffer.ex` (create) | The single definition of buffered kinds and day length, plus the buffered write |
| `lib/tijara_tides/infrastructure/persistence/financial_ledger.ex` (modify) | Split pending events in `post/5`; the balances-plus-buffer union in `verify/4` |
| `lib/tijara_tides/infrastructure/persistence/journal_compaction.ex` (modify) | Read kinds and day length from `AccrualBuffer` |
| `priv/repo/migrations/20261115000000_add_journal_accrual_buffer.exs` (create) | Table, index, `post_game_accruals`, `close_game_accruals`; fenced `down` |
| `lib/tijara_tides/release.ex` (modify), `scripts/rollback-migration.exs` (create) | Roll back exactly the latest migration from a checkout |
| `test/support/journal_fixture.ex` (create) | Per-test database, real ticks with captured events, pre-change posting path, frozen audit |
| `test/tijara_tides/infrastructure/persistence/accrual_buffer_test.exs` (create) | Buffer behaviour tests |
| `test/tijara_tides/infrastructure/persistence/journal_compaction_test.exs` (modify) | History built through the pre-change path |
| `test/tijara_tides/infrastructure/persistence/commit_budget_test.exs` (modify) | Ticks no longer post per event |
| `docs/ledger.md`, `docs/database.md`, `docs/IMPLEMENTATION.md`, `docs/architecture.md` (modify) | Contracts and runbook |

Event maps throughout are the domain's journal events: `%{company, kind,
clock_ms, entries: [{account, amount}], ship, good}`. Fixtures add `:revision`,
the revision of the commit that carried the event.

---

### Task 1: Journal fixtures, with compaction tests on pre-change history

This lands before any production change, so the compaction tests keep their
meaning once ticks stop writing per-tick rows.

**Files:**
- Create: `test/support/journal_fixture.ex`
- Create: `test/tijara_tides/infrastructure/persistence/accrual_buffer_test.exs`
- Modify: `test/tijara_tides/infrastructure/persistence/journal_compaction_test.exs`

**Interfaces:**
- Consumes: `TijaraTides.SqlReplay` (`with_world/1`, `company/1`, `restart/1`,
  `advance/2`), `UseCases.LifecycleCommands.run/4`, `UseCases.CommandStore`
  behaviour, `Persistence.CommandStore`, `GameStore.commit/7`,
  `FinancialLedger.pending/3`, `FinancialLedger.write_lots/4`, `GameRows.write/4`,
  `FinancialLedger.verify/4`.
- Produces, in module `TijaraTides.JournalFixture`:
  - `own_database(prefix :: String.t()) :: :ok`. Call it from `setup`. It creates
    a database named `prefix <> uuid`, starts `Repo` supervised with
    `pool_size: 4`, runs `TestMigrations.all()` up, and drops the database
    `WITH (FORCE)` on exit. The body is the compaction test's current `setup`.
  - `tick(c, ms :: non_neg_integer()) :: [event]` — one real tick through the
    current commit path. Returns the journal events that commit posted.
  - `persist(c, next :: map()) :: [event]` — `SqlReplay.persist/2`, but also
    returns the posted events.
  - `legacy_tick(c, ms) :: [event]` and `legacy_persist(c, next) :: [event]` —
    the same, but committed the pre-change way.
  - `legacy_audit(repo, world :: String.t()) :: :ok` — the pre-change audit:
    history against balances, then verify without the buffer.

- [ ] **Step 1: Write `TijaraTides.JournalFixture` in `test/support/journal_fixture.ex`**

  Declare `use Boundary` with `SqlReplay`'s deps plus `TijaraTides.SqlReplay`.

  - **Ticks.** `tick/2` and `legacy_tick/2` call
    `LifecycleCommands.run(game, {:advance, ms}, context, store)` in the test
    process. Use `game = :sys.get_state(c.server).game` and `context = %{id:
    Ecto.UUID.generate(), auction_seed: Ecto.UUID.generate(), wall_ms:
    c.opts[:wall_clock].(), catalogue: :sys.get_state(c.server).catalogue}`. Set
    `store = {TijaraTides.JournalFixture.Store, %{repo: Repo, world_id: c.world,
    path: :current | :legacy, parent: self()}}`.
  - **Installing the outcome.** Put `outcome.game` into the server with
    `:sys.replace_state`, rebuilding `projection` with
    `WorldProjection.build/2`, as `SqlReplay.persist/2` does.
  - **The store.** `JournalFixture.Store` implements the `CommandStore`
    behaviour. It delegates `reload`, `allocate_lot_ids`, `receipt` and `restore`
    to `Persistence.CommandStore`. Its `commit/4` sends `{:posted,
    Enum.map(FinancialLedger.pending(before, after_state, :journal),
    &Map.put(&1, :revision, after_state.revision))}` to `parent`, then commits.
    The `:current` path uses `GameStore.commit/7`; `:legacy` uses
    `legacy_commit/5`. `tick` collects every `:posted` message the run sent.
    Replans can commit more than once, so concatenate them.
  - **Persisting.** `persist/2` and `legacy_persist/2` share the body of
    `SqlReplay.persist/2`. They capture the pending events of `prepared` before
    committing.
  - **`legacy_commit(repo, world, epoch, before, after_state)`** is
    `6a120c0:lib/tijara_tides/infrastructure/persistence/game_store.ex`'s
    `commit/7` for `receipt = nil`. Its posting step is a private verbatim copy
    of `6a120c0`'s `FinancialLedger.post/5`. Keep calling the current
    `write_lots`, `GameRows.write` and `verify`.
  - **`legacy_audit/2`** runs `6a120c0`'s `audit/3` history query and `verify/4`
    query, copied verbatim as private module attributes. It raises the same
    messages.

- [ ] **Step 2: Move the compaction test onto the fixture**

  In `journal_compaction_test.exs`:
  - Replace `setup` with `JournalFixture.own_database("compact_")`.
  - In `history/1` and in "rollups never merge postings across worlds", replace
    each `Sql.advance(c.server, 6 * @hour)` with
    `JournalFixture.legacy_tick(c, 6 * @hour)`, and each `Sql.persist` with
    `JournalFixture.legacy_persist`.
  - In the first test, change the post-restart `Sql.advance(c.server, 6 * @hour)`
    to `Sql.advance(c.server, 24 * @hour)`. Under buffering, only a tick that
    reaches a new day appends journal rows.
  - Keep the test's own literal `@accruals` oracle.

- [ ] **Step 3: Add the fixture test to the new `accrual_buffer_test.exs`**

  Use `@moduletag :game_database`, `async: false`, and setup
  `JournalFixture.own_database("accrual_")`. Shared private helpers used by later
  tasks:
  - `journal(world)` returns `{transactions, entries}` like the compaction test's
    `journal/0`, filtered to the world.
  - `accrual_transactions(world)` returns the rows with `kind IN (the four)` and
    `request_id IS NULL`.
  - `buffer(world)` runs `SELECT company_id,day,kind,ship_id,good_id,account_code,
    amount_cents,clock_ms,world_revision FROM game_journal_accruals WHERE
    world_id=$1 ORDER BY 1,2,3,4,5,6`. It returns `[]` while the table does not
    exist (`to_regclass` is null), so this file compiles and runs in Task 1.

  ```elixir
  test "legacy ticks post one journal transaction per accrual event" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      before = length(accrual_transactions(c.world))
      events = for _ <- 1..3, e <- JournalFixture.legacy_tick(c, 6 * @hour), do: e
      buffered = Enum.filter(events, &(&1.kind in @kinds))
      assert length(buffered) >= 6
      assert length(accrual_transactions(c.world)) - before == length(buffered)
      assert buffer(c.world) == []
      assert :ok = JournalFixture.legacy_audit(Repo, c.world)
    end)
  end
  ```

  `@kinds` is a literal list of the four kinds, and `@hour 3_600_000`.

- [ ] **Step 4: Run the two files and the whole DB suite**

  Run: `python3 scripts/test-game-db.py -- test/tijara_tides/infrastructure/persistence/journal_compaction_test.exs test/tijara_tides/infrastructure/persistence/accrual_buffer_test.exs`
  (arguments after `--` go to `mix test`), then `python3 scripts/test-game-db.py`.
  Expected: all pass, with zero warnings.

- [ ] **Step 5: Break it once**

  Make `legacy_tick` drop the events of the last commit it captured: the
  fixture test must fail. Revert. Swapping the frozen loop for
  `FinancialLedger.post/5` cannot fail anything until Task 2 exists; Task 2
  Step 6 runs that mutation.

- [ ] **Step 6: Checkpoint** — show `git status` and the diff summary. No commit
  unless the user asks.

---

### Task 2: Buffer table, buffered write, day close and verify

**Files:**
- Create: `lib/tijara_tides/infrastructure/persistence/accrual_buffer.ex`
- Create: `priv/repo/migrations/20261115000000_add_journal_accrual_buffer.exs`
  (`up` only in this task; `down` raises `"Implemented in Task 4"`)
- Modify: `lib/tijara_tides/infrastructure/persistence/financial_ledger.ex`
  (`post/5`, the `LATERAL` source in `verify/4`)
- Modify: `lib/tijara_tides/infrastructure/persistence/journal_compaction.ex`
  (`@accruals`, `@bucket_ms` and the compile check, lines 14–19)
- Test: `accrual_buffer_test.exs`, `commit_budget_test.exs`

**Interfaces:**
- Consumes: Task 1's `JournalFixture` functions.
- Produces:
  - `AccrualBuffer.kinds() :: [String.t()]` and `AccrualBuffer.day_ms() ::
    86_400_000`. The compile-time quarter check moves here from
    `JournalCompaction`.
  - `AccrualBuffer.buffered?(event :: map(), request :: String.t() | nil) ::
    boolean()`, which is `is_nil(request) and event.kind in kinds()`.
  - `AccrualBuffer.write(repo, world, events :: [map()], clock_ms, revision) ::
    :ok`. It issues no statement for `[]`. Otherwise it makes exactly one
    `SELECT post_game_accruals(...)` call.
  - SQL: table `game_journal_accruals`, constraint `game_journal_accruals_key`,
    index `game_journal_accruals_day`, `post_game_accruals(...) RETURNS integer`,
    `close_game_accruals(p_world text, p_before bigint) RETURNS integer` (returns
    the number of journal transactions posted).

- [ ] **Step 1: Write the failing tests in `accrual_buffer_test.exs`**

  Oracles (private, independent of the SQL):
  - `expected_buffer(events)` groups every line by `{company, div(clock,
    86_400_000), kind, ship, good, account}`. Each group becomes one row,
    `[company, day, kind, ship, good, account, sum, max clock, max revision]`,
    in `buffer/1`'s column order. It keeps zero sums and sorts as `buffer/1`
    does.
  - `expected_closed(events, days)` takes the events whose day is in `days`. It
    groups by `{company, day, kind, ship, good}`, sums per account, drops zero
    sums, and sorts by account (byte order). Groups left empty are dropped. Each
    group yields `{company, kind, max clock, max revision, ship, good,
    [{account, amount}]}`.
  - `posted(world, days)` reads `accrual_transactions` whose `clock_ms` falls in
    `days`, with their entries ordered by `position`, in the same shape. It
    asserts each has `request_id == nil` and `sealed == true`.

  Tests. Every tick goes through `JournalFixture.tick/2` unless noted. Collect
  the returned events, filtered to `@kinds`.

  1. **"ticks within a day buffer accruals and append no journal
     transactions"**: company, then 3 ticks of 6 h (clock 18 h). Expect
     `accrual_transactions` unchanged from before the first tick, `buffer ==
     expected_buffer(events)`, buffer non-empty, and `FinancialLedger.audit(Repo,
     c.world)` returns `:ok`.
  2. **"the tick that reaches midnight closes the day once"**: 4 ticks of 6 h,
     so the last lands exactly on 24 h. Right after the fourth tick, expect
     `posted(world, [0]) == expected_closed(events, [0])` and non-empty, every
     buffer row with `day == 1`, and `buffer == expected_buffer(day-1 events)`.
     Do 1 more tick and `posted(world, [0])` is unchanged. Also check that the
     fourth tick moved `game_ledger_balances` by exactly the closed lines plus
     the entries of that tick's non-buffered events, summed per company and
     account. Check that `audit` passes.
  3. **"every key column keeps groups apart"**: nest two `Sql.with_world` calls.
     - In world B, add a company and tick 6 h, so B has day-0 rows.
     - In world A, add the company plus a second company. Use
       `GameServer.seed/1`, `redeem/2` and `CompanyFixture.command/4`, as the
       compaction `history/1` does.
     - In A, make two separate `JournalFixture.persist` calls. Each posts
       request-less `loan_interest` `[{"interest_expense", 300},
       {"cash_available", -300}]` for company 1, so the null-ship key needs
       `NULLS NOT DISTINCT`. The second call also posts the same for company 2.
     - In A, make one more `persist` with `operations` `[{"crew_expense", 100},
       {"cash_available", -100}]` for company 1 with `%{ship: hd(c.ships), good:
       "lumber"}`, plus the same entries with `%{ship: hd(c.ships)}`.
     - Tick A to 30 h.
     - Expect A's buffer and posted day 0 to match the oracles, with at least 2
       operations rows for different ships of company 1 and a `good_id` row.
     - Expect B's buffer to be unchanged by A's ticks, and B to have no accrual
       transactions.
  4. **"groups that net to zero post nothing, and zero lines are dropped"**:
     - Persist null-ship `operations` events `[{"crew_expense", 700},
       {"cash_available", -700}]` and `[{"crew_expense", -700},
       {"cash_available", 700}]` in separate commits. The buffer holds zero rows
       for that key.
     - Persist null-ship `warehouse_rent` events `[{"rent_expense", 200},
       {"cash_available", -200}]` and `[{"rent_expense", -200}, {"crew_expense",
       200}]`.
     - Tick past midnight. There is no transaction for the null-ship
       `operations` key. The `warehouse_rent` transaction has exactly the lines
       `[{"cash_available", -200}, {"crew_expense", 200}]`. The day-0 rows are
       gone.
  5. **"request-bearing and non-buffered events post directly"**:
     - Commit a made-up `loan_interest` event through `GameStore.commit/7` with
       `receipt = {c.account, "req-accrual", "fp", "ok"}`. Mirror
       `SqlReplay.persist/2`, but pass the receipt.
     - Expect one new journal transaction with `request_id == "req-accrual"`,
       and the buffer unchanged.
     - Persist a request-less `warehouse_renewal` event `[{"crew_expense", 40},
       {"cash_available", -40}]`. Expect one new transaction with that kind and
       a null request, and the buffer unchanged.
  6. **"verify counts the buffer and refuses an altered row"**:
     - After 2 ticks, `FinancialLedger.verify(Repo, c.world)` returns `:ok`.
     - `UPDATE game_journal_accruals SET amount_cents=amount_cents+1` on one
       `cash_available` row. The ledger triggers do not guard the buffer, so a
       plain update works.
     - `verify` now raises `"Company balances do not reconcile with journal"`.
  7. **"the buffered write refuses an event that does not balance"**: inside
     `Repo.transaction`, call `AccrualBuffer.write(Repo, c.world, events,
     clock, revision)` with two events for the company. The first is
     `[{"crew_expense", 5}, {"cash_available", -4}]` and the second is
     `[{"crew_expense", 1}, {"cash_available", -2}]`. Together they balance,
     but each alone does not. It raises `Postgrex.Error` matching `~r/Buffered
     accrual must balance/`.

  In `commit_budget_test.exs`:
  - Delete `@unbatched` and its filter, and its comment.
  - Add `assert Map.get(counts, shape_of("SELECT post_game_accruals"), 0) == 1`
    to the tick test. Match by prefix, as `tally` keys by the first 60
    characters.
  - Add a test: one `buy/2` command's tally contains no `post_game_accruals`
    statement.
  - Add a test: a world with no company ticks with no `post_game_accruals`
    statement.

- [ ] **Step 2: Run them and see them fail**

  Expected: tests 1–7 fail because the table does not exist, or ticks still
  append journal rows. The budget tick test fails with `post_game_journal`
  repeating.

- [ ] **Step 3: Write the migration's `up`**

  ```sql
  CREATE TABLE game_journal_accruals(
   world_id text NOT NULL, company_id text NOT NULL, day bigint NOT NULL CHECK(day>=0),
   kind text NOT NULL, ship_id text, good_id text REFERENCES game_cargo_types(id),
   account_code text NOT NULL REFERENCES game_ledger_accounts(code),
   amount_cents bigint NOT NULL, clock_ms bigint NOT NULL CHECK(clock_ms>=0),
   world_revision bigint NOT NULL,
   CONSTRAINT game_journal_accruals_key UNIQUE NULLS NOT DISTINCT
    (world_id,company_id,day,kind,ship_id,good_id,account_code),
   FOREIGN KEY(world_id,company_id) REFERENCES game_companies(world_id,id) DEFERRABLE INITIALLY DEFERRED,
   FOREIGN KEY(world_id,ship_id) REFERENCES game_ship_identities(world_id,id) DEFERRABLE INITIALLY DEFERRED
  ) WITH (fillfactor=50);
  CREATE INDEX game_journal_accruals_day ON game_journal_accruals(world_id,day);
  ```

  `post_game_accruals(p_world text, p_today bigint, p_revision bigint, p_events
  integer[], p_companies text[], p_days bigint[], p_kinds text[], p_clocks
  bigint[], p_ships text[], p_goods text[], p_accounts text[], p_amounts
  bigint[])` does the following, in order:
  1. Raise `'Mismatched accrual lines'` unless all nine arrays have equal
     cardinality. A multi-array `unnest` pads short arrays with NULLs.
  2. Raise `'Buffered accrual must balance'` if any `p_events` group of
     `p_amounts` has a nonzero sum.
  3. `INSERT INTO game_journal_accruals AS a ... SELECT p_world, company, day,
     kind, ship, good, account, sum(amount), max(clock), p_revision FROM
     unnest(...) WHERE amount<>0 GROUP BY company, day, kind, ship, good,
     account ON CONFLICT ON CONSTRAINT game_journal_accruals_key DO UPDATE SET
     amount_cents=a.amount_cents+EXCLUDED.amount_cents,
     clock_ms=greatest(a.clock_ms,EXCLUDED.clock_ms),
     world_revision=greatest(a.world_revision,EXCLUDED.world_revision)`.
  4. `RETURN close_game_accruals(p_world, p_today)`.

  `close_game_accruals(p_world, p_before)`:

  ```sql
  DECLARE g record; posted integer := 0;
  BEGIN
   FOR g IN
    SELECT company_id,day,kind,ship_id,good_id,max(clock_ms) AS clock,max(world_revision) AS revision,
     array_agg(account_code ORDER BY account_code COLLATE "C") FILTER(WHERE amount_cents<>0) AS accounts,
     array_agg(amount_cents ORDER BY account_code COLLATE "C") FILTER(WHERE amount_cents<>0) AS amounts
    FROM game_journal_accruals WHERE world_id=p_world AND day<p_before
    GROUP BY company_id,day,kind,ship_id,good_id
    ORDER BY day,company_id COLLATE "C",kind COLLATE "C",ship_id COLLATE "C" NULLS FIRST,good_id COLLATE "C" NULLS FIRST
   LOOP
    IF g.accounts IS NOT NULL THEN
     PERFORM post_game_journal(p_world,g.company_id,g.kind,g.clock,g.revision,NULL,g.ship_id,g.good_id,g.accounts,g.amounts);
     posted := posted+1;
    END IF;
   END LOOP;
   DELETE FROM game_journal_accruals WHERE world_id=p_world AND day<p_before;
   RETURN posted;
  END
  ```

  Module: `TijaraTides.Infrastructure.Persistence.Repo.Migrations.AddJournalAccrualBuffer`,
  with `def up` using `execute/1` per statement.

- [ ] **Step 4: Write `AccrualBuffer` and rewire `FinancialLedger` and `JournalCompaction`**

  - `AccrualBuffer.write/5` flattens `for {event, i} <- Enum.with_index(events),
    {account, amount} <- event.entries` into the nine arrays. Each line's day is
    `div(event.clock_ms, @day_ms)`, and `p_today` is `div(clock_ms, @day_ms)`.
    Cast each array parameter in the call (`$4::integer[]` and so on).
  - `FinancialLedger.post/5` takes the request from the receipt, splits
    `pending(...)` with `AccrualBuffer.buffered?/2`, and calls
    `AccrualBuffer.write(repo, world, buffered, after_state.clock_ms,
    after_state.revision)`. It then posts the rest with today's
    `post_game_journal` loop, in event order.
  - In `verify/4`, replace `FROM game_ledger_balances b JOIN game_ledger_accounts
    a ON a.code=b.account_code WHERE b.world_id=c.world_id AND
    b.company_id=c.id` with `FROM (SELECT account_code,balance_cents FROM
    game_ledger_balances WHERE world_id=c.world_id AND company_id=c.id UNION ALL
    SELECT account_code,amount_cents FROM game_journal_accruals WHERE
    world_id=c.world_id AND company_id=c.id) b JOIN game_ledger_accounts a ON
    a.code=b.account_code`. Keep the query's first line unchanged:
    `LedgerStartupTest` matches it.
  - Leave `audit/3` unchanged; it already ends with `verify`.
  - In `JournalCompaction`, `@compactable` and `@group` read
    `AccrualBuffer.kinds()` and `AccrualBuffer.day_ms()`. Delete the local
    attributes and the compile check, which now lives in `AccrualBuffer`.
  - Update the moduledocs of `FinancialLedger` and `JournalCompaction` in one
    sentence each.

- [ ] **Step 5: Run the tests and see them pass**

  Run the accrual, compaction, budget and ledger startup files, then the full
  `python3 scripts/test-game-db.py`. Expected: all pass, with zero warnings. If
  the budget tick test shows another statement repeating, report it; do not
  add an exception back.

- [ ] **Step 6: Break it once** (edit, run the accrual file, revert after each)

  Each mutation must fail a named test:
  - Drop each of `company`, `day`, `kind`, `ship`, `good` and `account` from the
    upsert `GROUP BY`/select: test 3, or test 1 for `account`.
  - Make the unique constraint `NULLS DISTINCT`: test 3 (two `loan_interest`
    rows).
  - Drop `world_id=p_world` from the close: test 3 (world B).
  - Change `day<p_before` to `day<=p_before`: test 1.
  - Drop the `FILTER(WHERE amount_cents<>0)` clauses: test 4.
  - Drop the per-event balance check: test 7.
  - Make it check only the whole-batch sum: test 7.
  - Remove the `UNION ALL` branch in `verify`: test 1 (the tick raises).
  - Call `AccrualBuffer.write` even for `[]`: the budget command test.
  - Swap `JournalFixture`'s legacy loop for `FinancialLedger.post/5`: Task 1's
    fixture test.
  - Remove `"warehouse_rent"` from `AccrualBuffer.kinds()`: test 4 and the
    compaction tests.

  If a mutation survives, add the fixture row that makes it visible, then
  rerun.

- [ ] **Step 7: Checkpoint** — `git status`. No commit unless the user asks.

---

### Task 3: Restart, retirement, catch-up, compaction and growth

These tests should pass on Task 2's code. Each one still gets its
break-it-once step.

**Files:**
- Test: `test/tijara_tides/infrastructure/persistence/accrual_buffer_test.exs`

**Interfaces:**
- Consumes: Task 1's fixtures and oracles, Task 2's table and `buffer/1`,
  `SqlReplay.restart/1`, `SqlReplay.command/4`, `GameStore.compact_journal/2`.
- Produces: tests only.

- [ ] **Step 1: Write the tests**

  1. **"a restart keeps the buffer, and the first tick after midnight closes
     it"**: tick to 18 h and record the buffer. `Sql.restart(c)` returns ready,
     so claim passed `verify`, and the buffer is unchanged. Tick 12 h. Expect
     `posted(world, [0]) == expected_closed(all events, [0])`, with events from
     before and after the restart. Every buffer row has `day == 1`.
  2. **"a ship retired mid-day still closes its groups"**:
     - Tick 6 h.
     - Sell `ship = List.last(c.ships)` with `Sql.command(c, c.token,
       "sell-ship", %{"action" => "sell_ship", "ship" => ship, "minimum" =>
       0})`. Check its `game_ships` row is gone.
     - Tick to 24 h. Expect `ship_depreciation` and `operations` transactions
       for day 0 with `ship_id == ship`, and the posted day equal to the
       oracle.
  3. **"a catch-up tick across several days leaves only today's rows"**: tick
     6 h, then one tick of `3 * 86_400_000`. Every buffer row has day 3, and
     `posted(world, [0, 1, 2]) == expected_closed(events, [0, 1, 2])`.
  4. **"compaction leaves buffered history and the buffer unchanged"**: tick to
     54 h, so days 0 and 1 are closed and day 2 is buffered. Snapshot
     `journal/1` and `buffer/1`. After `GameStore.compact_journal(Repo, apply:
     true)` both are equal to the snapshots.
  5. **"journal growth follows days, not ticks"**:
     - Two worlds, each with one company.
     - World A takes 49 ticks of 1 h and world B 8 ticks of 6 h. Use
       `Sql.advance/2`, which goes through the real `GameServer` tick.
     - Both end in day 2.
     - Each world's accrual transaction count equals its number of distinct
       closed groups. The two counts are equal and non-zero.
     - Group shapes are equal across worlds once ship IDs are replaced by their
       sorted index: `{kind, ship_index, day}`.
     - If the counts differ, check first whether some kind rounds to zero at
       1 h ticks. That would be a gameplay finding to report, not something to
       paper over.

- [ ] **Step 2: Run them**

  Run the accrual file. Expected: pass, with zero warnings. If one fails, debug
  it with superpowers:systematic-debugging before changing any production code.

- [ ] **Step 3: Break it once**
  - In `GameStore.claim`, delete the world's buffer rows before `verify`: test
    1 (the claim refuses, so the restart is not ready).
  - Drop the ship identity FK and point `ship_id` at `game_ships`: test 2 (the
    commit fails).
  - Make `post_game_accruals` close only `day = p_today - 1`: test 3.
  - Make the close post with `clock_ms = min(...)`: compaction test 4 rewrites
    rows.

  Revert each.

- [ ] **Step 4: Checkpoint** — `git status`.

---

### Task 4: Fenced rollback

**Files:**
- Modify: `priv/repo/migrations/20261115000000_add_journal_accrual_buffer.exs` (`down`)
- Modify: `lib/tijara_tides/release.ex`
- Create: `scripts/rollback-migration.exs`
- Test: `accrual_buffer_test.exs`

**Interfaces:**
- Consumes: `SchemaMaintenance.lock_claim/1`, `SchemaMaintenance.fence_writers/1`,
  `close_game_accruals/2`, `JournalFixture.legacy_audit/2`.
- Produces:
  - `Release.rollback(version :: integer()) :: [integer()]`, through
    `with_repo("Migration rollback", ...)`.
  - `Release.rollback_repo(repo, version, source \\ app_dir migrations) ::
    [integer()]`. It raises `"Only the latest applied migration can be rolled
    back; latest is #{latest}"` unless `version == Enum.max(migrated_versions)`.
    Then it runs `Ecto.Migrator.run(repo, source, :down, to: version)`. It prints
    `"Rolled back migration #{version}."`.
  - It must not wrap the run in `SchemaMaintenance.with_lock`. Ecto runs each
    migration in a separate task and connection, so the `down`'s
    `pg_advisory_xact_lock` would wait forever on the session lock that
    `with_lock` holds.

- [ ] **Step 1: Write the failing tests**

  1. **"rolling back closes every buffered day in every world, then drops the
     buffer"**:
     - World B: tick 6 h, so day 0 stays stale.
     - World A: tick to 30 h, so day 0 is closed and day 1 is buffered.
     - Snapshot both buffers and the epochs.
     - Capture the output of `Release.rollback_repo(Repo, 20_261_115_000_000,
       TestMigrations.all())`. It returns `[20_261_115_000_000]`, and the output
       contains `"Rolled back migration 20261115000000."`.
     - `to_regclass('game_journal_accruals')`,
       `to_regprocedure('close_game_accruals(text,bigint)')` and the
       `post_game_accruals` signature are all null.
     - Each world's newly posted accrual transactions equal the closed-group
       oracle computed from its buffer snapshot. Write it in Elixir: per group,
       drop zero sums, sort accounts, take max clock and revision.
     - `JournalFixture.legacy_audit(Repo, world)` returns `:ok` for both worlds.
     - Every epoch is the snapshot plus 1.
     - Then run `Ecto.Migrator.run(Repo, TestMigrations.all(), :up, all: true,
       log: false)` and `c = Sql.restart(c)` for A. One tick of 6 h leaves A's
       buffer non-empty again, and `audit` passes.
  2. **"only the latest applied migration can be rolled back"**:
     `rollback_repo(Repo, 20_261_013_000_000, TestMigrations.all())` raises the
     message above. The table still exists, and the migrated versions are
     unchanged.

- [ ] **Step 2: Run them and see them fail**

  Expected: the down test fails with `"Implemented in Task 4"`, and
  `rollback_repo` is undefined.

- [ ] **Step 3: Implement `down`, `Release.rollback/1`, `rollback_repo/3` and the script**

  `down` does the following, in order:
  1. Inside `execute(fn -> ... end)`, with `repo()`:
     `SchemaMaintenance.lock_claim(repo())`, then `fence_writers(repo())`, then
     `LOCK TABLE game_journal_accruals IN ACCESS EXCLUSIVE MODE`. Then call
     `close_game_accruals($1, @all_days)` for each `SELECT DISTINCT world_id FROM
     game_journal_accruals`, read into Elixir first. Set `@all_days
     9_223_372_036_854_775_807`.
  2. Drop both functions, giving full signatures.
  3. `DROP TABLE game_journal_accruals`.

  `scripts/rollback-migration.exs` parses exactly one positional integer after an
  optional `--`. On anything else it raises `"Usage: mix run --no-start
  scripts/rollback-migration.exs -- <version>"`. Otherwise it calls
  `TijaraTides.Release.rollback(version)`. Follow
  `scripts/compact-journal.exs`'s style.

- [ ] **Step 4: Run the tests and see them pass**

  Run the accrual file, then the full DB script. Expected: pass, with zero
  warnings.

- [ ] **Step 5: Break it once**
  - Drop the `fence_writers` call: test 1 (epoch).
  - Close only `p_before = today` instead of `@all_days`: test 1 (world A's
    day 1).
  - Close only the first world: test 1 (world B).
  - Drop the latest-version guard: test 2.

  Revert each.

- [ ] **Step 6: Checkpoint** — `git status`.

---

### Task 5: Documentation, gates and review

**Files:**
- Modify: `docs/ledger.md`, `docs/database.md`, `docs/IMPLEMENTATION.md`,
  `docs/architecture.md`
- Memory: `/Users/adsouza/.claude/projects/-Users-adsouza-Code-tijara-tides/memory/`

**Interfaces:**
- Consumes: all of the above.
- Produces: docs and verified gates.

- [ ] **Step 1: Update the docs**, whole paragraphs, rewrapped:
  - **`ledger.md`.**
    - "Posting and recovery": the buffer, the day close, and verify as balances
      plus buffer.
    - Correct "Startup separately audits those totals against journal history":
      claims and reloads verify current balances without reading history.
    - Correct "depreciation remains future work".
    - "Inspection": add a buffer query beside the journal query.
  - **`database.md`.**
    - Add a schema table row for `game_journal_accruals`.
    - "Full ledger audit": history against balances, then the buffer-inclusive
      verify.
    - "Journal compaction": new accruals arrive one per group per day, so
      compaction mainly applies to older history. Replace the closing sentence
      that says the journal grows back.
    - A new migration note, "Journal accrual buffer", with the rollback runbook:
      1. Suspend Render.
      2. Run `mix run --no-start scripts/rollback-migration.exs --
         20261115000000` from a checkout of the new code with `DATABASE_URL`.
      3. Deploy the older release.
      4. Resume.
    - The note must state that an older release refuses to migrate a database
      that contains this migration (`Release.migrate_repo`'s "absent from this
      release" check), so the rollback must run first.
  - **`IMPLEMENTATION.md`** (accounting foundations) and **`architecture.md`**
    (persistence paragraph): replace per-tick posting with daily posting
    wherever either mentions it.

- [ ] **Step 2: Run the gates and keep the logs**

  ```bash
  mix precommit 2>&1 | tee "$SCRATCH/precommit.log"
  python3 scripts/test-game-db.py 2>&1 | tee "$SCRATCH/db.log"
  grep -c "warning:" "$SCRATCH/precommit.log" "$SCRATCH/db.log"
  ```

  Set `$SCRATCH` to the session scratchpad. Expected: both green, and both
  warning counts are `0`. Also run `python3 scripts/check-generated.py`; it is
  expected to pass with no regeneration.

- [ ] **Step 3: Get independent reviews**

  Dispatch two fresh reviewers on the whole diff, each given the spec and this
  plan but not my conclusions:
  - A code reviewer for correctness and project rules: tick-path raises, table
    ownership, no reconcile sweep, and docs matching contracts.
  - A database reviewer for SQL semantics: `ON CONFLICT` with `NULLS NOT
    DISTINCT`, multi-array `unnest`, lock order in `down`, deferred FKs, HOT
    updates.

  Verify each finding by running it before acting
  (superpowers:receiving-code-review). Fix the confirmed ones, with a test for
  each.

- [ ] **Step 4: Save memory, then report**

  Write any transferable lesson to memory before describing it, following the
  global CLAUDE.md rule. Update `MEMORY.md`. The candidate entry: Ecto runs
  each migration in its own task and connection, so a migration that takes an
  advisory lock deadlocks under a caller that holds the same session lock.
  Write it only if Task 4 confirmed it.

- [ ] **Step 5: Checkpoint**

  Show `git status` and `git diff --stat --no-ext-diff`. Ask whether to commit.
  Code and docs belong in one commit.
