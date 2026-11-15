defmodule TijaraTides.Infrastructure.Persistence.AccrualBufferTest do
  use ExUnit.Case, async: false
  @moduletag :game_database
  alias TijaraTides.{CompanyFixture, JournalFixture}
  alias TijaraTides.SqlReplay, as: Sql
  alias TijaraTides.Domain.CompanyFinanceWorld
  alias TijaraTides.Infrastructure.GameServer
  alias TijaraTides.UseCases.{CommitPreparation, WorldProjection}

  alias TijaraTides.Infrastructure.Persistence.{
    AccrualBuffer,
    FinancialLedger,
    GameStore,
    Repo
  }

  @hour 3_600_000
  # Restated here rather than read from AccrualBuffer, so the oracles stay independent.
  @day 86_400_000
  @kinds ~w(ship_depreciation operations loan_interest warehouse_rent)

  setup do
    JournalFixture.own_database("accrual_")
  end

  test "legacy ticks post one journal transaction per accrual event" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      before = length(accrual_transactions(c.world))
      events = for _ <- 1..3, e <- JournalFixture.legacy_tick(c, 6 * @hour), do: e
      buffered = Enum.filter(events, &(&1.kind in @kinds))
      assert length(buffered) >= 6
      assert length(accrual_transactions(c.world)) - before == length(buffered)
      assert buffer(c.world) == []

      {_, entries} = journal(c.world)
      posted = MapSet.new(entries, &hd/1)
      assert Enum.all?(accrual_transactions(c.world), &MapSet.member?(posted, hd(&1)))
      assert :ok = JournalFixture.legacy_audit(Repo, c.world)
    end)
  end

  test "ticks within a day buffer accruals and append no journal transactions" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      before = accrual_transactions(c.world)
      events = accruals(for _ <- 1..3, e <- JournalFixture.tick(c, 6 * @hour), do: e)
      assert clock(c) == 18 * @hour

      assert accrual_transactions(c.world) == before
      assert buffer(c.world) != []
      assert buffer(c.world) == expected_buffer(events)
      assert :ok = FinancialLedger.audit(Repo, c.world)
    end)
  end

  test "the tick that reaches midnight closes the day once" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      early = for _ <- 1..3, e <- JournalFixture.tick(c, 6 * @hour), do: e
      stored = balances(c.world)
      fourth = JournalFixture.tick(c, 6 * @hour)
      assert clock(c) == 24 * @hour

      events = accruals(early ++ fourth)
      closed = expected_closed(events, [0])
      today = Enum.filter(events, &(day(&1) == 1))
      assert closed != []
      assert today != []
      assert posted(c.world, [0]) == closed
      assert Enum.all?(buffer(c.world), fn [_, day | _] -> day == 1 end)
      assert buffer(c.world) == expected_buffer(today)

      # Stored balances moved by the closed day plus the tick's direct postings, and
      # by nothing that is still buffered.
      direct =
        for e <- fourth,
            e.kind not in @kinds,
            {account, amount} <- e.entries,
            do: {{e.company, account}, amount}

      closed_lines =
        for {company, _, _, _, _, _, lines} <- closed,
            {account, amount} <- lines,
            do: {{company, account}, amount}

      assert moved(stored, balances(c.world)) == totals(closed_lines ++ direct)

      JournalFixture.tick(c, 6 * @hour)
      assert posted(c.world, [0]) == closed
      assert :ok = FinancialLedger.audit(Repo, c.world)
    end)
  end

  test "every key column keeps groups apart" do
    Sql.with_world(fn b ->
      b = Sql.company(b)
      JournalFixture.tick(b, 6 * @hour)
      b_buffer = buffer(b.world)
      assert b_buffer != []

      Sql.with_world(fn a ->
        a = Sql.company(a)
        other = second_company(a)
        [ship | _] = a.ships
        interest = [{"interest_expense", 300}, {"cash_available", -300}]
        crew = [{"crew_expense", 100}, {"cash_available", -100}]

        # The same NULL-ship key in two commits: only NULLS NOT DISTINCT makes the
        # second one add to the first row. The second commit also carries the same
        # key for another company, and another kind sharing its cash account.
        first = post(a, [{a.company, "loan_interest", interest, %{}}])

        second =
          post(a, [
            {a.company, "loan_interest", interest, %{}},
            {other, "loan_interest", interest, %{}},
            {a.company, "warehouse_rent", [{"rent_expense", 200}, {"cash_available", -200}], %{}}
          ])

        goods =
          post(a, [
            {a.company, "operations", crew, %{ship: ship, good: "lumber"}},
            {a.company, "operations", crew, %{ship: ship}}
          ])

        morning = for _ <- 1..3, e <- JournalFixture.tick(a, 6 * @hour), do: e

        # No real commit spans midnight, but each line's own day must decide its row:
        # the same key either side of midnight in one commit, which also closes day 0.
        midnight =
          JournalFixture.persist(
            a,
            :sys.get_state(a.server).game
            |> CompanyFinanceWorld.post(a.company, "loan_interest", interest)
            |> Map.put(:clock_ms, 24 * @hour)
            |> CompanyFinanceWorld.post(a.company, "loan_interest", interest)
          )

        assert Enum.map(midnight, &day/1) == [0, 1]
        evening = JournalFixture.tick(a, 6 * @hour)
        assert clock(a) == 30 * @hour

        events = accruals(first ++ second ++ goods ++ morning ++ midnight ++ evening)
        closed = expected_closed(events, [0])
        assert posted(a.world, [0]) == closed
        assert buffer(a.world) == expected_buffer(Enum.filter(events, &(day(&1) == 1)))

        operated =
          for {company, "operations", _, _, ship, _, _} <- closed,
              company == a.company,
              uniq: true,
              do: ship

        assert length(operated) >= 2
        assert Enum.any?(closed, &(elem(&1, 5) == "lumber"))

        assert closed
               |> Enum.filter(&(elem(&1, 1) == "loan_interest"))
               |> Enum.map(&elem(&1, 0))
               |> Enum.sort() == Enum.sort([a.company, other])

        # World A closing its day leaves world B's open day alone.
        assert buffer(b.world) == b_buffer
        assert accrual_transactions(b.world) == []
      end)
    end)
  end

  test "groups that net to zero post nothing, and zero lines are dropped" do
    Sql.with_world(fn c ->
      c = Sql.company(c)

      reversed =
        for entries <- [
              [{"crew_expense", 700}, {"cash_available", -700}],
              [{"crew_expense", -700}, {"cash_available", 700}]
            ],
            e <- post(c, [{c.company, "operations", entries, %{}}]),
            do: e

      assert [
               [_, 0, "operations", nil, nil, "cash_available", 0, _, _],
               [_, 0, "operations", nil, nil, "crew_expense", 0, _, _]
             ] = buffer(c.world)

      rent =
        for entries <- [
              [{"rent_expense", 200}, {"cash_available", -200}],
              [{"rent_expense", -200}, {"crew_expense", 200}]
            ],
            e <- post(c, [{c.company, "warehouse_rent", entries, %{}}]),
            do: e

      # Here the zero account sorts between the two nonzero ones, so leaving it in
      # would leave a gap in the posted positions.
      interest =
        for entries <- [
              [{"interest_expense", 300}, {"cash_available", -300}],
              [{"interest_expense", -300}, {"rent_expense", 300}]
            ],
            e <- post(c, [{c.company, "loan_interest", entries, %{}}]),
            do: e

      # Only the two groups with a nonzero line count as posted.
      assert {:error, 2} =
               Repo.transaction(fn ->
                 [[count]] =
                   Repo.query!("SELECT close_game_accruals($1,1)", [c.world]).rows

                 Repo.rollback(count)
               end)

      ticked = JournalFixture.tick(c, 24 * @hour)
      assert clock(c) == 24 * @hour

      txs = posted(c.world, [0])
      assert txs == expected_closed(accruals(reversed ++ rent ++ interest ++ ticked), [0])
      refute Enum.any?(txs, &match?({_, "operations", _, _, nil, nil, _}, &1))

      assert [{_, "warehouse_rent", _, _, nil, nil, lines}] =
               Enum.filter(txs, &(elem(&1, 1) == "warehouse_rent"))

      assert lines == [{"cash_available", -200}, {"crew_expense", 200}]

      assert [{_, "loan_interest", _, _, nil, nil, lines}] =
               Enum.filter(txs, &(elem(&1, 1) == "loan_interest"))

      assert lines == [{"cash_available", -300}, {"rent_expense", 300}]
      assert Enum.all?(buffer(c.world), fn [_, day | _] -> day == 1 end)
    end)
  end

  test "request-bearing and non-buffered events post directly" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      buffered = buffer(c.world)
      {txs, _} = journal(c.world)

      game = :sys.get_state(c.server).game

      next =
        CompanyFinanceWorld.post(game, c.company, "loan_interest", [
          {"interest_expense", 300},
          {"cash_available", -300}
        ])

      commit_with_receipt(c, next, {c.account, "req-accrual", "fp", "ok"})
      {after_receipt, entries} = journal(c.world)

      assert [[id, _, company, "loan_interest", _, _, "req-accrual", nil, nil, true]] =
               after_receipt -- txs

      assert company == c.company

      assert for([^id, _, account, amount] <- entries, do: {account, amount}) == [
               {"interest_expense", 300},
               {"cash_available", -300}
             ]

      assert buffer(c.world) == buffered

      game = :sys.get_state(c.server).game

      JournalFixture.persist(
        c,
        CompanyFinanceWorld.post(game, c.company, "warehouse_renewal", [
          {"crew_expense", 40},
          {"cash_available", -40}
        ])
      )

      {after_renewal, _} = journal(c.world)

      assert [[_, _, ^company, "warehouse_renewal", _, _, nil, nil, nil, true]] =
               after_renewal -- after_receipt

      assert buffer(c.world) == buffered
    end)
  end

  test "verify counts the buffer and refuses an altered row" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      for _ <- 1..2, do: JournalFixture.tick(c, 6 * @hour)
      assert :ok = FinancialLedger.verify(Repo, c.world)

      # The ledger triggers guard the journal and stored balances, not the buffer.
      assert %{num_rows: 1} =
               Repo.query!(
                 "UPDATE game_journal_accruals SET amount_cents=amount_cents+1 WHERE ctid=(SELECT ctid FROM game_journal_accruals WHERE world_id=$1 AND account_code='cash_available' LIMIT 1)",
                 [c.world]
               )

      assert_raise ArgumentError, "Company balances do not reconcile with journal", fn ->
        FinancialLedger.verify(Repo, c.world)
      end
    end)
  end

  test "the buffered write refuses an event that does not balance" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      game = :sys.get_state(c.server).game

      event = fn entries ->
        %{
          company: c.company,
          kind: "operations",
          clock_ms: game.clock_ms,
          entries: entries,
          ship: nil,
          good: nil
        }
      end

      # Together they balance; each alone does not.
      events = [
        event.([{"crew_expense", 5}, {"cash_available", -4}]),
        event.([{"crew_expense", 1}, {"cash_available", -2}])
      ]

      assert_raise Postgrex.Error, ~r/Buffered accrual must balance/, fn ->
        Repo.transaction(fn ->
          AccrualBuffer.write(Repo, c.world, events, game.clock_ms, game.revision + 1)
        end)
      end

      assert buffer(c.world) == []
    end)
  end

  test "the buffered write refuses line arrays of different lengths" do
    Sql.with_world(fn c ->
      c = Sql.company(c)

      # A multi-array unnest pads a short array with NULLs instead of failing.
      assert_raise Postgrex.Error, ~r/Mismatched accrual lines/, fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "SELECT post_game_accruals($1,$3,0,1,ARRAY[0,0],ARRAY[$2,$2],ARRAY['operations','operations'],ARRAY[0,0]::bigint[],ARRAY[NULL,NULL]::text[],ARRAY[NULL,NULL]::text[],ARRAY['crew_expense','cash_available'],ARRAY[5]::bigint[])",
            [c.world, c.company, @day]
          )
        end)
      end

      assert buffer(c.world) == []
    end)
  end

  test "the buffered write refuses a day length that is not positive" do
    Sql.with_world(fn c ->
      c = Sql.company(c)

      # Without the check, zero divides by zero and NULL leaves each line's day NULL.
      for day_ms <- [0, nil] do
        assert_raise Postgrex.Error, ~r/Invalid accrual day length/, fn ->
          Repo.transaction(fn ->
            Repo.query!(
              "SELECT post_game_accruals($1,$3,0,1,ARRAY[0,0],ARRAY[$2,$2],ARRAY['operations','operations'],ARRAY[0,0]::bigint[],ARRAY[NULL,NULL]::text[],ARRAY[NULL,NULL]::text[],ARRAY['crew_expense','cash_available'],ARRAY[5,-5]::bigint[])",
              [c.world, c.company, day_ms]
            )
          end)
        end
      end

      assert buffer(c.world) == []
    end)
  end

  test "the buffer has a full replica identity" do
    # Its key covers nullable columns, so it cannot identify rows to a publication,
    # which would then refuse every per-tick upsert and day close.
    assert Repo.query!("SELECT relreplident FROM pg_class WHERE relname='game_journal_accruals'").rows ==
             [["f"]]
  end

  test "a restart keeps the buffer, and the first tick after midnight closes it" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      before = for _ <- 1..3, e <- JournalFixture.tick(c, 6 * @hour), do: e
      assert clock(c) == 18 * @hour
      buffered = buffer(c.world)
      assert buffered != []

      # Ready means the claim passed verify, which counts the buffer.
      c = Sql.restart(c)
      assert buffer(c.world) == buffered
      assert clock(c) == 18 * @hour

      after_restart = for _ <- 1..2, e <- JournalFixture.tick(c, 6 * @hour), do: e
      assert clock(c) == 30 * @hour

      events = accruals(before ++ after_restart)
      closed = expected_closed(events, [0])
      assert closed != []
      assert posted(c.world, [0]) == closed
      assert buffer(c.world) != []
      assert Enum.all?(buffer(c.world), fn [_, day | _] -> day == 1 end)
      assert :ok = FinancialLedger.audit(Repo, c.world)
    end)
  end

  test "a ship retired mid-day still closes its groups" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      morning = JournalFixture.tick(c, 6 * @hour)
      ship = List.last(c.ships)

      Sql.command(c, c.token, "sell-ship", %{
        "action" => "sell_ship",
        "ship" => ship,
        "minimum" => 0
      })

      assert Repo.query!("SELECT 1 FROM game_ships WHERE world_id=$1 AND id=$2", [c.world, ship]).rows ==
               []

      rest = for _ <- 1..3, e <- JournalFixture.tick(c, 6 * @hour), do: e
      assert clock(c) == 24 * @hour

      events = accruals(morning ++ rest)
      closed = expected_closed(events, [0])
      assert posted(c.world, [0]) == closed

      for kind <- ~w(ship_depreciation operations) do
        assert Enum.any?(closed, &(elem(&1, 1) == kind and elem(&1, 4) == ship)), kind
      end
    end)
  end

  test "a catch-up tick across several days leaves only today's rows" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      first = JournalFixture.tick(c, 6 * @hour)
      jump = JournalFixture.tick(c, 3 * @day)
      assert clock(c) == 6 * @hour + 3 * @day

      events = accruals(first ++ jump)
      assert buffer(c.world) != []
      assert Enum.all?(buffer(c.world), fn [_, day | _] -> day == 3 end)
      closed = expected_closed(events, [0, 1, 2])
      assert closed != []
      assert posted(c.world, [0, 1, 2]) == closed
      assert :ok = FinancialLedger.audit(Repo, c.world)
    end)
  end

  test "compaction leaves buffered history and the buffer unchanged" do
    Sql.with_world(fn c ->
      c = Sql.company(c)
      for _ <- 1..9, do: JournalFixture.tick(c, 6 * @hour)
      assert clock(c) == 54 * @hour

      closed_days =
        for [_, _, _, _, clock | _] <- accrual_transactions(c.world), do: div(clock, @day)

      assert Enum.sort(Enum.uniq(closed_days)) == [0, 1]
      assert buffer(c.world) != []

      journal_before = journal(c.world)
      buffer_before = buffer(c.world)
      assert {:ok, _} = GameStore.compact_journal(Repo, apply: true)
      assert journal(c.world) == journal_before
      assert buffer(c.world) == buffer_before
      assert :ok = FinancialLedger.audit(Repo, c.world)
    end)
  end

  test "journal growth follows days, not ticks" do
    shapes = fn world, ships ->
      index = ships |> Enum.sort() |> Enum.with_index() |> Map.new()

      groups =
        for [_, _, _, kind, clock, _, _, ship, _, _] <- accrual_transactions(world),
            do: {kind, ship && Map.fetch!(index, ship), div(clock, @day)}

      %{
        count: length(groups),
        distinct: groups |> Enum.uniq() |> length(),
        shapes: Enum.sort(groups)
      }
    end

    Sql.with_world(fn a ->
      a = Sql.company(a)
      for _ <- 1..49, do: Sql.advance(a.server, @hour)
      # advance/2 measures real elapsed time too, so the clock lands a few ms late.
      assert div(clock(a), @day) == 2

      Sql.with_world(fn b ->
        b = Sql.company(b)
        for _ <- 1..8, do: Sql.advance(b.server, 6 * @hour)
        assert div(clock(b), @day) == 2

        hourly = shapes.(a.world, a.ships)
        coarse = shapes.(b.world, b.ships)
        assert hourly.count > 0
        assert hourly.count == hourly.distinct
        assert coarse.count == coarse.distinct
        assert hourly.count == coarse.count
        assert hourly.shapes == coarse.shapes
        assert :ok = FinancialLedger.audit(Repo, a.world)
        assert :ok = FinancialLedger.audit(Repo, b.world)
      end)
    end)
  end

  # Tests needing this as the latest retire once a newer one exists; only the latest rolls back.
  @buffer_version 20_261_115_000_000
  @post_signature "post_game_accruals(text,bigint,bigint,bigint,integer[],text[],text[],bigint[],text[],text[],text[],bigint[])"

  test "rolling back closes every buffered day in every world, then drops the buffer" do
    Sql.with_world(fn b ->
      b = Sql.company(b)
      JournalFixture.tick(b, 6 * @hour)

      Sql.with_world(fn a ->
        a = Sql.company(a)
        for _ <- 1..5, do: JournalFixture.tick(a, 6 * @hour)
        assert clock(a) == 30 * @hour

        b_buffer = buffer(b.world)
        a_buffer = buffer(a.world)
        assert b_buffer != []
        assert Enum.all?(b_buffer, fn [_, day | _] -> day == 0 end)
        assert a_buffer != []
        assert Enum.all?(a_buffer, fn [_, day | _] -> day == 1 end)

        before_posted = %{a.world => posted(a.world, [0, 1]), b.world => posted(b.world, [0, 1])}
        epochs = epochs()
        assert map_size(epochs) >= 2
        # Present before the rollback, so the absence asserted after it is not vacuous.
        refute Repo.query!("SELECT to_regprocedure($1)", [@post_signature]).rows == [[nil]]

        output =
          ExUnit.CaptureIO.capture_io(fn ->
            assert [@buffer_version] =
                     TijaraTides.Release.rollback_repo(Repo, @buffer_version, migrations())
          end)

        assert output =~ "Rolled back migration 20261115000000."

        assert Repo.query!("SELECT to_regclass('game_journal_accruals')").rows == [[nil]]

        assert Repo.query!("SELECT to_regprocedure('close_game_accruals(text,bigint)')").rows ==
                 [[nil]]

        assert Repo.query!("SELECT to_regprocedure($1)", [@post_signature]).rows == [[nil]]

        for {world, snapshot} <- [{a.world, a_buffer}, {b.world, b_buffer}] do
          newly = posted(world, [0, 1]) -- before_posted[world]
          assert newly != []
          assert Enum.sort(newly) == closed_from_buffer(snapshot)
          assert :ok = JournalFixture.legacy_audit(Repo, world)
        end

        assert epochs() == Map.new(epochs, fn {world, epoch} -> {world, epoch + 1} end)

        Ecto.Migrator.run(Repo, migrations(), :up, all: true, log: false)
        a = Sql.restart(a)
        JournalFixture.tick(a, 6 * @hour)
        assert buffer(a.world) != []
        assert :ok = FinancialLedger.audit(Repo, a.world)
      end)
    end)
  end

  test "only the latest applied migration can be rolled back" do
    versions = Ecto.Migrator.migrated_versions(Repo)

    assert_raise RuntimeError,
                 "Only the latest applied migration can be rolled back; latest is #{@buffer_version}",
                 fn ->
                   TijaraTides.Release.rollback_repo(Repo, 20_261_013_000_000, migrations())
                 end

    assert Repo.query!("SELECT to_regclass('game_journal_accruals')::text").rows ==
             [["game_journal_accruals"]]

    assert Ecto.Migrator.migrated_versions(Repo) == versions
  end

  test "a rollback whose migration file is missing raises and changes nothing" do
    versions = Ecto.Migrator.migrated_versions(Repo)
    sources = List.keydelete(migrations(), @buffer_version, 0)
    assert length(sources) == length(migrations()) - 1

    # Ecto skips an applied version that has no file, and returns no versions.
    assert_raise RuntimeError, "Migration #{@buffer_version} was not rolled back", fn ->
      TijaraTides.Release.rollback_repo(Repo, @buffer_version, sources)
    end

    assert Repo.query!("SELECT to_regclass('game_journal_accruals')::text").rows ==
             [["game_journal_accruals"]]

    assert Ecto.Migrator.migrated_versions(Repo) == versions
  end

  test "a rollback with no applied migrations raises" do
    # This test owns its database, which is dropped on exit.
    Repo.query!("DELETE FROM schema_migrations")

    assert_raise RuntimeError, "No applied migrations to roll back", fn ->
      TijaraTides.Release.rollback_repo(Repo, @buffer_version, migrations())
    end
  end

  defp migrations, do: apply(TijaraTides.TestMigrations, :all, [])

  defp epochs do
    Map.new(Repo.query!("SELECT id,epoch FROM game_worlds").rows, fn [id, epoch] ->
      {id, epoch}
    end)
  end

  # Independent oracle for a rollback: each buffered group as one posted transaction,
  # with zero sums dropped, accounts in byte order and the latest clock and revision.
  defp closed_from_buffer(rows) do
    rows
    |> Enum.group_by(fn [company, day, kind, ship, good | _] ->
      {company, day, kind, ship, good}
    end)
    |> Enum.flat_map(fn {{company, _, kind, ship, good}, members} ->
      lines =
        for([_, _, _, _, _, account, amount | _] <- members, amount != 0, do: {account, amount})
        |> Enum.sort()

      clock = members |> Enum.map(&Enum.at(&1, 7)) |> Enum.max()
      revision = members |> Enum.map(&Enum.at(&1, 8)) |> Enum.max()
      if lines == [], do: [], else: [{company, kind, clock, revision, ship, good, lines}]
    end)
    |> Enum.sort()
  end

  # Independent oracle for the buffer: every line summed per key, with zero sums
  # kept, the latest clock and revision, sorted as buffer/1 sorts.
  defp expected_buffer(events) do
    events
    |> Enum.flat_map(fn e -> Enum.map(e.entries, &{e, &1}) end)
    |> Enum.group_by(fn {e, {account, _}} ->
      [e.company, day(e), e.kind, e.ship, e.good, account]
    end)
    |> Enum.map(fn {key, lines} ->
      key ++
        [
          lines |> Enum.map(fn {_, {_, amount}} -> amount end) |> Enum.sum(),
          lines |> Enum.map(fn {e, _} -> e.clock_ms end) |> Enum.max(),
          lines |> Enum.map(fn {e, _} -> e.revision end) |> Enum.max()
        ]
    end)
    |> Enum.sort_by(&sql_order/1)
  end

  # PostgreSQL ascending order on the test cluster (no locale): bytewise text, as
  # Elixir compares binaries, but with NULLs last.
  defp sql_order(row),
    do: row |> Enum.take(6) |> Enum.map(&if(is_nil(&1), do: {1, nil}, else: {0, &1}))

  # Independent oracle for a closed day: one transaction per company, day, kind,
  # ship and good, with nonzero per-account sums in byte order. A group whose every
  # account nets to zero posts nothing.
  defp expected_closed(events, days) do
    events
    |> Enum.filter(&(day(&1) in days))
    |> Enum.group_by(&{&1.company, day(&1), &1.kind, &1.ship, &1.good})
    |> Enum.flat_map(fn {{company, _, kind, ship, good}, members} ->
      lines =
        members
        |> Enum.flat_map(& &1.entries)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(fn {account, amounts} -> {account, Enum.sum(amounts)} end)
        |> Enum.reject(fn {_, amount} -> amount == 0 end)
        |> Enum.sort()

      clock = members |> Enum.map(& &1.clock_ms) |> Enum.max()
      revision = members |> Enum.map(& &1.revision) |> Enum.max()
      if lines == [], do: [], else: [{company, kind, clock, revision, ship, good, lines}]
    end)
    |> Enum.sort()
  end

  # The posted accrual transactions of the given days, in expected_closed/2's shape.
  # Positions run from zero without gaps, as journal compaction writes them.
  defp posted(world, days) do
    {_, entries} = journal(world)

    lines =
      Enum.group_by(entries, &hd/1, fn [_, position, account, amount] ->
        {position, {account, amount}}
      end)

    world
    |> accrual_transactions()
    |> Enum.filter(fn [_, _, _, _, clock | _] -> div(clock, @day) in days end)
    |> Enum.map(fn [id, _, company, kind, clock, revision, request, ship, good, sealed] ->
      assert request == nil
      assert sealed == true
      {positions, lines} = lines |> Map.fetch!(id) |> Enum.unzip()
      assert positions == Enum.to_list(0..(length(positions) - 1))
      {company, kind, clock, revision, ship, good, lines}
    end)
    |> Enum.sort()
  end

  defp accruals(events), do: Enum.filter(events, &(&1.kind in @kinds))
  defp day(event), do: div(event.clock_ms, @day)
  defp clock(c), do: :sys.get_state(c.server).game.clock_ms

  defp totals(lines) do
    lines
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {key, amounts} -> {key, Enum.sum(amounts)} end)
    |> Map.reject(fn {_, amount} -> amount == 0 end)
  end

  defp moved(before, later) do
    Enum.map(before, fn {key, amount} -> {key, -amount} end)
    |> Kernel.++(Enum.to_list(later))
    |> totals()
  end

  defp balances(world) do
    Repo.query!(
      "SELECT company_id,account_code,balance_cents FROM game_ledger_balances WHERE world_id=$1",
      [world]
    ).rows
    |> Map.new(fn [company, account, balance] -> {{company, account}, balance} end)
  end

  # Request-less postings through the current commit path, in one commit.
  defp post(c, postings) do
    game = :sys.get_state(c.server).game

    next =
      Enum.reduce(postings, game, fn {company, kind, entries, context}, game ->
        CompanyFinanceWorld.post(game, company, kind, entries, context)
      end)

    JournalFixture.persist(c, next)
  end

  # SqlReplay.persist/2, but committed with a receipt as a command would be.
  defp commit_with_receipt(c, next, receipt) do
    before = :sys.get_state(c.server).game
    prepared = CommitPreparation.prepare(before, %{next | revision: before.revision + 1})
    assert {:ok, :ok} = GameStore.commit(Repo, c.world, before.epoch, before, prepared, receipt)
    accepted = CommitPreparation.accepted(prepared)

    :sys.replace_state(c.server, fn state ->
      %{state | game: accepted, projection: WorldProjection.build(accepted, state.catalogue)}
    end)
  end

  defp second_company(c) do
    {:ok, code} = GameServer.seed(c.server)
    {:ok, %{"session" => token}} = GameServer.redeem(code, c.server)

    {:ok, %{"company_id" => other}} =
      CompanyFixture.command(
        token,
        "fixture-company-2",
        %{
          "action" => "company",
          "name" => "Second replay company",
          "port" => "Jakarta",
          "package" => "general"
        },
        c.server
      )

    other
  end

  # Readers of the stored journal and buffer.

  defp journal(world) do
    {Repo.query!(
       "SELECT id,world_id,company_id,kind,clock_ms,world_revision,request_id,ship_id,good_id,sealed FROM game_journal_transactions WHERE world_id=$1 ORDER BY id",
       [world]
     ).rows,
     Repo.query!(
       "SELECT e.transaction_id,e.position,e.account_code,e.amount_cents FROM game_journal_entries e JOIN game_journal_transactions t ON t.id=e.transaction_id WHERE t.world_id=$1 ORDER BY e.transaction_id,e.position",
       [world]
     ).rows}
  end

  defp accrual_transactions(world) do
    Repo.query!(
      "SELECT id,world_id,company_id,kind,clock_ms,world_revision,request_id,ship_id,good_id,sealed FROM game_journal_transactions WHERE world_id=$1 AND kind = ANY($2) AND request_id IS NULL ORDER BY id",
      [world, @kinds]
    ).rows
  end

  # The table arrives with the buffering change, so it is absent before then.
  defp buffer(world) do
    if Repo.query!("SELECT to_regclass('game_journal_accruals')").rows == [[nil]] do
      []
    else
      Repo.query!(
        "SELECT company_id,day,kind,ship_id,good_id,account_code,amount_cents,clock_ms,world_revision FROM game_journal_accruals WHERE world_id=$1 ORDER BY 1,2,3,4,5,6",
        [world]
      ).rows
    end
  end
end
