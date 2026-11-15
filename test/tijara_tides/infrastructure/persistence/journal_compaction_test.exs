defmodule TijaraTides.Infrastructure.Persistence.JournalCompactionTest do
  use ExUnit.Case, async: false
  @moduletag :game_database
  alias TijaraTides.SqlReplay, as: Sql
  alias TijaraTides.Infrastructure.GameServer
  alias TijaraTides.Infrastructure.Persistence.{Repo, GameStore, FinancialLedger}
  alias TijaraTides.Domain.CompanyFinanceWorld

  @day 86_400_000
  @hour 3_600_000
  @accruals ~w(ship_depreciation operations loan_interest warehouse_rent)
  @triggers ~w(immutable_entries journal_entry_insert require_posted_journal new_journal_unsealed seal_journal)

  setup do
    # Compaction rewrites the journal of every world, so each test owns a whole DB.
    port = System.fetch_env!("TIJARA_TEST_DB_PORT") |> String.to_integer()
    database = "compact_" <> String.replace(Ecto.UUID.generate(), "-", "")
    config = [hostname: "127.0.0.1", port: port, username: "postgres"]
    {:ok, admin} = Postgrex.start_link(config ++ [database: "postgres"])
    Postgrex.query!(admin, "CREATE DATABASE #{database}", [])
    GenServer.stop(admin)
    start_supervised!({Repo, config ++ [database: database, pool_size: 4]})
    Ecto.Migrator.run(Repo, TijaraTides.TestMigrations.all(), :up, all: true, log: false)

    on_exit(fn ->
      {:ok, admin} = Postgrex.start_link(config ++ [database: "postgres"])
      Postgrex.query!(admin, "DROP DATABASE #{database} WITH (FORCE)", [])
      GenServer.stop(admin)
    end)

    :ok
  end

  test "rolls request-less accruals into one row per company, kind, ship, good and world day" do
    Sql.with_world(fn c ->
      c = Sql.company(c) |> history()
      before = journal()
      balances = balances()
      epoch = epoch(c.world)
      expected = expected(before)

      # The history must exercise merging, several days, zero-net lines and kept rows,
      # or an identity "compaction" would pass.
      {txs, _} = before
      assert length(elem(expected, 0)) < length(txs)
      assert txs |> Enum.map(&div(Enum.at(&1, 4), @day)) |> Enum.uniq() |> length() >= 2
      assert Enum.any?(txs, &(Enum.at(&1, 3) == "operations" and Enum.at(&1, 6) != nil))
      assert Enum.any?(txs, &(Enum.at(&1, 3) not in @accruals))
      rollups = Enum.filter(elem(expected, 0), &compactable?/1)
      assert rollups |> Enum.map(&Enum.at(&1, 2)) |> Enum.uniq() |> length() == 2

      # Same kind, day and NULL ship in both companies: only company equality keeps
      # their lines apart.
      shipless = fn rows, kind ->
        Enum.filter(rows, &(Enum.at(&1, 3) == kind and Enum.at(&1, 7) == nil))
      end

      assert length(shipless.(txs, "loan_interest")) == 3

      assert shipless.(rollups, "loan_interest")
             |> Enum.map(&Enum.at(&1, 2))
             |> Enum.uniq()
             |> length() == 2

      assert length(shipless.(txs, "warehouse_rent")) == 2
      assert length(shipless.(rollups, "warehouse_rent")) == 1

      assert {:ok, summary} = GameStore.compact_journal(Repo, apply: true)

      assert journal() == expected
      assert balances() == balances
      assert {:ok, 1} = FinancialLedger.audit_all(Repo)
      assert epoch(c.world) == epoch + 1
      assert Enum.all?(triggers(), fn {_, enabled} -> enabled == "O" end)
      assert Map.keys(triggers()) |> Enum.sort() == Enum.sort(@triggers)

      assert summary == %{
               applied: true,
               worlds: 1,
               transactions_before: length(txs),
               entries_before: length(elem(before, 1)),
               transactions_after: length(elem(expected, 0)),
               entries_after: length(elem(expected, 1)),
               kept_transactions: Enum.count(txs, &(not compactable?(&1))),
               compacted_transactions: Enum.count(txs, &compactable?/1),
               rollups: Enum.count(elem(expected, 0), &compactable?/1)
             }

      # A second pass finds each day already rolled up and rewrites the same rows.
      assert {:ok, again} = GameStore.compact_journal(Repo, apply: true)
      assert journal() == expected
      assert again.transactions_before == again.transactions_after

      # The append-only guards are back, and the restarted owner keeps posting
      # with fresh identities that the audit still reconciles.
      assert_raise Postgrex.Error, ~r/immutable/, fn ->
        Repo.query!("DELETE FROM game_journal_entries")
      end

      c = Sql.restart(c)
      top = journal() |> elem(0) |> Enum.map(&hd/1) |> Enum.max()
      Sql.advance(c.server, 6 * @hour)
      {after_txs, _} = journal()
      assert Enum.any?(after_txs, fn [id | _] -> id > top end)
      assert {:ok, 1} = FinancialLedger.audit_all(Repo)
    end)
  end

  test "rollups never merge postings across worlds" do
    Sql.with_world(fn first ->
      Sql.with_world(fn second ->
        # Matching NULL-ship postings in each world: only world equality separates them.
        for c <- [first, second] do
          c = Sql.company(c)
          for _ <- 1..2, do: Sql.advance(c.server, 6 * @hour)

          next =
            CompanyFinanceWorld.post(:sys.get_state(c.server).game, c.company, "loan_interest", [
              {"interest_expense", 300},
              {"cash_available", -300}
            ])

          Sql.persist(c, next)
        end

        before = journal()
        {txs, _} = before
        assert txs |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq() |> length() == 2

        assert {:ok, %{worlds: 2}} = GameStore.compact_journal(Repo, apply: true)
        assert journal() == expected(before)
        assert {:ok, 2} = FinancialLedger.audit_all(Repo)
      end)
    end)
  end

  test "a dry run checks the whole rewrite and changes nothing" do
    Sql.with_world(fn c ->
      c = Sql.company(c) |> history()
      before = {journal(), balances(), epoch(c.world)}

      assert {:ok, dry} = GameStore.compact_journal(Repo, apply: false)
      assert {journal(), balances(), epoch(c.world)} == before
      assert dry.applied == false
      assert dry.transactions_after < dry.transactions_before

      assert {:ok, applied} = GameStore.compact_journal(Repo, apply: true)
      assert Map.delete(applied, :applied) == Map.delete(dry, :applied)
      assert applied.applied
    end)
  end

  test "an inconsistent history is refused before anything is rewritten" do
    Sql.with_world(fn c ->
      c = Sql.company(c) |> history()

      [[transaction]] =
        Repo.query!(
          "SELECT min(id) FROM game_journal_transactions WHERE kind='ship_depreciation'"
        ).rows

      # Simulate a faulty restore in this disposable DB only. The damaged posting
      # still balances, so only the audit against stored balances can refuse it.
      Repo.transaction(fn ->
        Repo.query!("ALTER TABLE game_journal_entries DISABLE TRIGGER immutable_entries")

        Repo.query!(
          "UPDATE game_journal_entries SET amount_cents=amount_cents+CASE position WHEN 0 THEN 1 ELSE -1 END WHERE transaction_id=$1",
          [transaction]
        )

        Repo.query!("ALTER TABLE game_journal_entries ENABLE TRIGGER immutable_entries")
      end)

      assert [[2, 0]] ==
               Repo.query!(
                 "SELECT count(*),sum(amount_cents)::bigint FROM game_journal_entries WHERE transaction_id=$1",
                 [transaction]
               ).rows

      before = {journal(), balances(), epoch(c.world)}

      for apply <- [false, true] do
        assert_raise ArgumentError, "Ledger totals disagree with journal history", fn ->
          GameStore.compact_journal(Repo, apply: apply)
        end

        assert {journal(), balances(), epoch(c.world)} == before
        assert Enum.all?(triggers(), fn {_, enabled} -> enabled == "O" end)
      end
    end)
  end

  test "the release entry reports a dry run, then applies only when asked" do
    Sql.with_world(fn c ->
      Sql.company(c) |> history()
      before = journal()

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert %{applied: false} = TijaraTides.Release.compact_journal_repo(Repo, [])
        end)

      assert output =~ "Journal compaction dry run"
      assert output =~ "No data changed."
      assert journal() == before

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert %{applied: true} = TijaraTides.Release.compact_journal_repo(Repo, apply: true)
        end)

      assert output =~ "Journal compaction applied"
      refute journal() == before
      assert {:ok, 1} = FinancialLedger.audit_all(Repo)
    end)
  end

  # Two companies ticking across two world days, plus postings the compaction must
  # treat specially. Each grouping key needs a case with a visible, nonzero result:
  # a group that correctly vanishes also vanishes when its join is broken.
  defp history(c) do
    {:ok, code} = GameServer.seed(c.server)
    {:ok, %{"session" => token}} = GameServer.redeem(code, c.server)

    {:ok, %{"company_id" => other}} =
      TijaraTides.CompanyFixture.command(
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

    for _ <- 1..7, do: Sql.advance(c.server, 6 * @hour)
    game = :sys.get_state(c.server).game

    next =
      game
      # Request-less operations without a ship that net to zero: every account
      # sums to zero, so the whole rollup vanishes.
      |> CompanyFinanceWorld.post(c.company, "operations", [
        {"crew_expense", 700},
        {"cash_available", -700}
      ])
      |> CompanyFinanceWorld.post(c.company, "operations", [
        {"crew_expense", -700},
        {"cash_available", 700}
      ])
      # Nonzero request-less accruals without a ship merge into one row per company.
      |> CompanyFinanceWorld.post(c.company, "loan_interest", [
        {"interest_expense", 300},
        {"cash_available", -300}
      ])
      |> CompanyFinanceWorld.post(c.company, "loan_interest", [
        {"interest_expense", 450},
        {"cash_available", -450}
      ])
      |> CompanyFinanceWorld.post(other, "loan_interest", [
        {"interest_expense", 600},
        {"cash_available", -600}
      ])
      |> CompanyFinanceWorld.post(other, "warehouse_rent", [
        {"rent_expense", 200},
        {"cash_available", -200}
      ])
      |> CompanyFinanceWorld.post(other, "warehouse_rent", [
        {"rent_expense", 250},
        {"cash_available", -250}
      ])

    Sql.persist(c, next)
    game = :sys.get_state(c.server).game

    # An accrual kind carrying a request is a deliberate posting, so it stays verbatim.
    Repo.transaction(fn ->
      Repo.query!(
        "SELECT post_game_journal($1,$2,'operations',$3,$4,'manual-adjustment',NULL,NULL,ARRAY['crew_expense','crew_expense'],ARRAY[5,-5]::bigint[])",
        [c.world, c.company, game.clock_ms, game.revision]
      )
    end)

    c
  end

  defp compactable?([_, _, _, kind, _, _, request | _]),
    do: kind in @accruals and request == nil

  # Independent oracle: the compaction rule restated over the snapshot in Elixir.
  defp expected({txs, entries}) do
    lines = Enum.group_by(entries, &hd/1)
    {source, kept} = Enum.split_with(txs, &compactable?/1)

    rollups =
      source
      |> Enum.group_by(fn [_, world, company, kind, clock, _, _, ship, good, _] ->
        {world, company, kind, ship, good, div(clock, @day)}
      end)
      |> Enum.flat_map(fn {{world, company, kind, ship, good, _}, members} ->
        id = members |> Enum.map(&hd/1) |> Enum.max()

        sums =
          members
          |> Enum.flat_map(&Map.get(lines, hd(&1), []))
          |> Enum.group_by(&Enum.at(&1, 2), &Enum.at(&1, 3))
          |> Enum.map(fn {account, amounts} -> {account, Enum.sum(amounts)} end)
          |> Enum.reject(fn {_, amount} -> amount == 0 end)
          |> Enum.sort()
          |> Enum.with_index()
          |> Enum.map(fn {{account, amount}, position} -> [id, position, account, amount] end)

        clock = members |> Enum.map(&Enum.at(&1, 4)) |> Enum.max()
        revision = members |> Enum.map(&Enum.at(&1, 5)) |> Enum.max()

        if sums == [],
          do: [],
          else: [{[id, world, company, kind, clock, revision, nil, ship, good, true], sums}]
      end)

    kept_ids = MapSet.new(kept, &hd/1)

    {Enum.sort(kept ++ Enum.map(rollups, &elem(&1, 0))),
     Enum.sort(
       Enum.filter(entries, &MapSet.member?(kept_ids, hd(&1))) ++
         Enum.flat_map(rollups, &elem(&1, 1))
     )}
  end

  defp journal do
    {Repo.query!(
       "SELECT id,world_id,company_id,kind,clock_ms,world_revision,request_id,ship_id,good_id,sealed FROM game_journal_transactions ORDER BY id"
     ).rows,
     Repo.query!(
       "SELECT transaction_id,position,account_code,amount_cents FROM game_journal_entries ORDER BY transaction_id,position"
     ).rows}
  end

  defp balances,
    do:
      Repo.query!(
        "SELECT world_id,company_id,account_code,balance_cents FROM game_ledger_balances ORDER BY 1,2,3"
      ).rows

  defp epoch(world),
    do: Repo.query!("SELECT epoch FROM game_worlds WHERE id=$1", [world]).rows |> hd() |> hd()

  defp triggers do
    Repo.query!(
      "SELECT tgname,tgenabled::text FROM pg_trigger WHERE tgrelid IN ('game_journal_transactions'::regclass,'game_journal_entries'::regclass) AND NOT tgisinternal"
    ).rows
    |> Map.new(fn [name, enabled] -> {name, enabled} end)
  end
end
