# Stop the normal server first. Use --no-start so arguments and the target are checked
# before connecting. Without --apply the whole rewrite runs and is rolled back.
arguments =
  case System.argv() do
    ["--" | rest] -> rest
    rest -> rest
  end

{options, positional, invalid} = OptionParser.parse(arguments, strict: [apply: [:boolean, :keep]])

unless invalid == [] and positional == [] and length(Keyword.get_values(options, :apply)) <= 1 do
  raise "Usage: mix run --no-start scripts/compact-journal.exs -- [--apply]"
end

TijaraTides.Release.compact_journal(apply: Keyword.get(options, :apply, false))
