defmodule TijaraTides.Infrastructure.Persistence.Repo.Migrations.AddJournalAccrualBuffer do
  use Ecto.Migration

  # Request-less accruals are summed here per group and account, and each group is
  # posted to the journal once its world day has ended. AccrualBuffer issues the
  # write, called from FinancialLedger.post/5 inside the fenced commit.
  alias TijaraTides.Infrastructure.Persistence.SchemaMaintenance

  @all_days 9_223_372_036_854_775_807

  def up do
    # Updated columns stay out of every index, so per-tick updates can be heap-only.
    execute("""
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
    ) WITH (fillfactor=50)
    """)

    # The key has nullable columns, so without FULL a publication would fail every tick.
    execute("ALTER TABLE game_journal_accruals REPLICA IDENTITY FULL")
    execute("CREATE INDEX game_journal_accruals_day ON game_journal_accruals(world_id,day)")

    # Posts and deletes every buffered group of the world from a day before p_before,
    # through post_game_journal so the journal triggers check and apply each one.
    execute("""
    CREATE FUNCTION close_game_accruals(p_world text, p_before bigint) RETURNS integer LANGUAGE plpgsql AS $$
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
    END $$
    """)

    # One commit's buffered lines as parallel arrays, p_events naming each line's event.
    # Each line's day and the commit's day come from the clocks and p_day_ms, so no
    # caller-supplied day can disagree with a clock. Lines sharing a key are summed
    # before the upsert, which may touch a row only once.
    execute("""
    CREATE FUNCTION post_game_accruals(p_world text, p_day_ms bigint, p_clock bigint, p_revision bigint, p_events integer[], p_companies text[], p_kinds text[], p_clocks bigint[], p_ships text[], p_goods text[], p_accounts text[], p_amounts bigint[]) RETURNS integer LANGUAGE plpgsql AS $$
    BEGIN
     IF p_day_ms IS NULL OR p_day_ms<=0 THEN
      RAISE EXCEPTION 'Invalid accrual day length';
     END IF;
     IF EXISTS(SELECT 1 FROM unnest(ARRAY[cardinality(p_companies),cardinality(p_kinds),cardinality(p_clocks),cardinality(p_ships),cardinality(p_goods),cardinality(p_accounts),cardinality(p_amounts)]) n WHERE n IS DISTINCT FROM cardinality(p_events)) THEN
      RAISE EXCEPTION 'Mismatched accrual lines';
     END IF;
     IF EXISTS(SELECT 1 FROM unnest(p_events,p_amounts) AS l(event,amount) GROUP BY event HAVING sum(amount)<>0) THEN
      RAISE EXCEPTION 'Buffered accrual must balance';
     END IF;
     INSERT INTO game_journal_accruals AS a(world_id,company_id,day,kind,ship_id,good_id,account_code,amount_cents,clock_ms,world_revision)
     SELECT p_world,company,day,kind,ship,good,account,sum(amount),max(clock),p_revision
     FROM unnest(p_companies,p_kinds,p_clocks,p_ships,p_goods,p_accounts,p_amounts) AS l(company,kind,clock,ship,good,account,amount),
      LATERAL (SELECT clock/p_day_ms AS day) d
     WHERE amount<>0 GROUP BY company,day,kind,ship,good,account
     ON CONFLICT ON CONSTRAINT game_journal_accruals_key DO UPDATE SET amount_cents=a.amount_cents+EXCLUDED.amount_cents,
      clock_ms=greatest(a.clock_ms,EXCLUDED.clock_ms),
      world_revision=greatest(a.world_revision,EXCLUDED.world_revision);
     RETURN close_game_accruals(p_world, p_clock/p_day_ms);
    END $$
    """)
  end

  def down do
    # Fence every running owner, then post each buffered day into the journal so the
    # legacy audit, which does not read the buffer, still reconciles. The claim lock
    # is taken here, in the migration's own transaction and connection.
    execute(fn ->
      SchemaMaintenance.lock_claim(repo())
      SchemaMaintenance.fence_writers(repo())
      repo().query!("LOCK TABLE game_journal_accruals IN ACCESS EXCLUSIVE MODE", [])

      worlds =
        for [world] <-
              repo().query!("SELECT DISTINCT world_id FROM game_journal_accruals", []).rows,
            do: world

      for world <- worlds,
          do: repo().query!("SELECT close_game_accruals($1,$2)", [world, @all_days])
    end)

    execute(
      "DROP FUNCTION post_game_accruals(text,bigint,bigint,bigint,integer[],text[],text[],bigint[],text[],text[],text[],bigint[])"
    )

    execute("DROP FUNCTION close_game_accruals(text,bigint)")
    execute("DROP TABLE game_journal_accruals")
  end
end
