# Stop the normal server first. Use --no-start so arguments and the target are checked
# before connecting. Only the latest applied migration can be rolled back.
arguments =
  case System.argv() do
    ["--" | rest] -> rest
    rest -> rest
  end

version =
  case arguments do
    [argument] ->
      case Integer.parse(argument) do
        {version, ""} -> version
        _ -> nil
      end

    _ ->
      nil
  end

unless version do
  raise "Usage: mix run --no-start scripts/rollback-migration.exs -- <version>"
end

TijaraTides.Release.rollback(version)
