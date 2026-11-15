defmodule TijaraTides.Infrastructure.Persistence.AccrualBuffer do
  @moduledoc """
  Request-less accruals summed per company, world day, kind, ship, good and account
  in `game_journal_accruals`, instead of one journal transaction per event per tick.

  A commit that writes buffered lines also posts every earlier day of its world, one
  sealed journal transaction per group, so the buffer then holds only the commit's
  day. This is the one definition of the buffered kinds and the day length; journal
  compaction rolls up the same kinds by the same day, so it finds closed days
  already in its shape.
  """

  # Ticks post these without a request ID; a request marks a deliberate posting.
  @kinds ~w(ship_depreciation operations loan_interest warehouse_rent)
  @day_ms 86_400_000
  # Report periods start at multiples of a quarter, so a closed day never spans one.
  if rem(TijaraTides.Domain.Reporting.duration("quarter"), @day_ms) != 0,
    do: raise(CompileError, description: "Accrual days must divide report periods")

  def kinds, do: @kinds
  def day_ms, do: @day_ms

  def buffered?(event, request), do: is_nil(request) and event.kind in @kinds

  @doc "Adds the events' lines to the buffer and closes the world's earlier days."
  def write(_repo, _world, [], _clock_ms, _revision), do: :ok

  def write(repo, world, events, clock_ms, revision) do
    # Arrays rather than bind parameters per line: no parameter cap, one round trip.
    # The SQL derives each line's day and the commit's day from the clocks and @day_ms.
    lines =
      for {event, index} <- Enum.with_index(events), {account, amount} <- event.entries do
        {index, event.company, event.kind, event.clock_ms, event.ship, event.good, account,
         amount}
      end

    columns = for column <- 0..7, do: Enum.map(lines, &elem(&1, column))

    repo.query!(
      "SELECT post_game_accruals($1,$2,$3,$4,$5::integer[],$6::text[],$7::text[],$8::bigint[],$9::text[],$10::text[],$11::text[],$12::bigint[])",
      [world, @day_ms, clock_ms, revision | columns]
    )

    :ok
  end
end
