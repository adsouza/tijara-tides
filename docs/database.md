# PostgreSQL storage and operations

The server persists gameplay through Ecto/Postgrex. The guest connection roster
remains in memory; accounts, companies, fleets, markets, finances and the
simulation clock are durable. This document covers storage, configuration and
operator commands; [implementation scope](IMPLEMENTATION.md) describes the
gameplay built on it. Use `python3 scripts/dev-game.py` for isolated local
playtests.

## Local use

The project-local `.env.local` holds the direct and pooled connection URLs. It is
ignored by Git and has owner-only permissions. It is not automatically loaded;
export it when you deliberately want a server process to use that database.
Apply the game migrations below before the first server start:

```sh
set -a
source .env.local
set +a
mix phx.server
```

For a fresh clone, copy `.env.example` to `.env.local`, fill in the connection
strings from Neon, and run `chmod 600 .env.local`. Do not put these values in
frontend code or Tauri configuration. Desktop clients only connect to the game
server, never directly to PostgreSQL.

Verify connectivity without starting the world or changing the database:

```sh
set -a
source .env.local
set +a
mix run --no-start scripts/check_database.exs
```

This starts a temporary repository pool of four connections, runs `SELECT 1`,
and closes it. The application uses `DATABASE_URL` (direct connection);
`DATABASE_URL_POOLED` is retained for future use but is not selected
automatically. Verification and migration use the same runtime repository
configuration and print only the target host, port, and database. Every
maintenance command in `TijaraTides.Release` (connectivity check, migration,
seeding, ledger audit, journal compaction, invitation grants and operator
promotion) rejects an environment containing both `DATABASE_URL` and
`TIJARA_LOCAL_DB_PORT`; unset the unintended target first.

On Render, set `DATABASE_URL` in the service's secret environment settings. The
local environment file does not get deployed. Normal tests ignore the variable
and do not connect to Neon, even when it is inherited from the shell. Without
`DATABASE_URL` or an explicit local database, only the guest lobby is available;
durable gameplay is not configured.

`python3 scripts/dev-game.py` runs a persistent playtest against system
PostgreSQL instead, isolated from inherited Neon credentials. It creates a
`tijara_tides` database on port 5432 for your OS user if missing, applies
migrations, seeds a launch invitation on first use (or with `--seed`), and
starts the server on port 4000. It selects that database with
`TIJARA_LOCAL_DB_PORT` and `TIJARA_LOCAL_DB_USER`; in the development
environment the same two variables point any maintenance command at a local
`tijara_tides` database, as the [full ledger audit](#full-ledger-audit) example
shows.

## TLS and idle traffic

`DatabaseConfig` enables certificate and hostname verification using the
operating system trust store and supplies SNI. A Neon URL's query parameters are
libpq options, not Postgrex settings. Only `sslmode` (`require`, `verify-ca` or
`verify-full`) and `channel_binding` (`require` or `prefer`) are accepted, and
both are dropped so they cannot override the explicit TLS settings; any other
parameter makes the URL invalid.

**Driver distinction:** Postgrex 0.22.4 uses SCRAM-SHA-256 but does not implement
libpq's `channel_binding=require` option / SCRAM-SHA-256-PLUS. Keeping that text in
a URL would not enforce channel binding. This integration provides verified TLS;
it does not claim to enforce channel binding. If channel binding becomes a hard
requirement, the driver choice needs to change.

The running repository has two connections, with `idle_limit: 0` disabling
DBConnection's periodic idle pings. This avoids the default once-per-second ping
traffic. It does not guarantee Neon will stay asleep: the pool reconnects when
connections are closed. Further lifecycle work may decide when to stop/start
database connections if that is needed to preserve the compute budget.
Reads/writes must also tolerate a dropped connection or database wake-up; game
commands use durable idempotency IDs. Once a player has activated the world,
ticks commit about every three seconds (adaptive pacing stretches this to at
most fifteen under load), keeping the database busy while the host is awake.

## Game storage operations

With the intended database environment configured, apply migrations explicitly
before starting the game:

```sh
env -u TIJARA_LOCAL_DB_PORT mix run --no-start scripts/check_database.exs
env -u TIJARA_LOCAL_DB_PORT mix run --no-start scripts/migrate_game.exs
env -u TIJARA_LOCAL_DB_PORT mix run --no-start scripts/seed_game.exs
```

The seed command validates and announces its target before starting an
application owner and printing a single-use launch invitation. The `--no-start`
flag is required: without it, Mix would boot and claim the world before the
script can validate the environment. Run it while the normal server is stopped;
it claims ownership just like any other application startup. It creates no email
itself, but it starts the whole application, including the mail worker, which
delivers any mail already queued when that environment configures delivery.
Container startup applies pending migrations automatically but never creates
launch invitations. Direct `mix phx.server` still requires prior migration. Back
up PostgreSQL before schema changes.

The ledger audit, journal compaction, invitation grants and operator promotion
are described under [maintenance commands](#maintenance-commands).

## Release operations

The release includes `TijaraTides.Release` and the migration files; Mix and a
source checkout are unnecessary. With the intended `DATABASE_URL` and
`SECRET_KEY_BASE` supplied to the release:

```sh
bin/tijara_tides eval 'TijaraTides.Release.check_database()'
bin/tijara_tides eval 'TijaraTides.Release.migrate()'
```

These commands start only the repository and its dependencies. They neither
start the endpoint nor claim world ownership. The migrator runs pending
migrations only. For incompatible schema changes, stop gameplay before migrating.

A one-off container can run the same command from the built production image.
The private environment file below supplies the database URL and signing secret:

```sh
docker run --rm --env-file /private/path/neon.env tijara-tides:production \
  /app/bin/tijara_tides eval 'TijaraTides.Release.migrate()'
```

To seed through an existing owner, use RPC on that owner's running container:

```sh
bin/tijara_tides rpc 'IO.inspect(TijaraTides.Infrastructure.GameServer.seed())'
```

The returned single-use code is a credential; keep it private. This calls the
existing GenServer and does not increment its ownership epoch. The image
defaults to `RELEASE_DISTRIBUTION=none`, so RPC requires explicitly setting
`RELEASE_DISTRIBUTION=sname` before starting the node and using its release
cookie. An `eval` process is a different node and cannot substitute for RPC.

For the initial seed with no running server, the checkout seed script remains
available. A release-only equivalent is:

```sh
bin/tijara_tides eval 'TijaraTides.Release.seed()'
```

This last command starts a temporary world owner: keep the deployed server
stopped, unset `PHX_SERVER` in that process, and deploy or restart only after it
exits. Container startup migrates automatically but never seeds.

Release forms of the [maintenance commands](#maintenance-commands) appear in
their sections.

## Automatic container migrations

The Docker startup command runs `TijaraTides.Release.migrate_if_configured/0`
before starting the application. It skips storage only when no database is
configured. This works on Render's free Docker plan, where pre-deploy commands
are unavailable; no laptop or separate migration command is needed on normal
future deploys after this startup change ships.

Before taking the migration lock, startup waits up to 60 seconds for database
connectivity, giving Neon time to wake; see [deployment
limitations](deploying.md#current-limitations). Migrations run under a
PostgreSQL advisory lock also acquired by world claims. Only when migrations are
pending, the migrator increments world epochs before DDL, preventing existing
instances from committing stale state. New world claims wait for migration
completion. The migration process never boots the game or seeds invitations. A
current schema is a no-op and does not fence a running world. Existing
ledger/entity checks run when the new server claims it.

A failed migration stops startup. Once fencing has occurred, the old instance
cannot resume writes automatically; fix the migration and redeploy. This is a
brief maintenance transition, not a promise of zero downtime. The startup check
rejects a release missing any migration already applied to the database, so
rolling back code across a schema change requires an explicit recovery plan.
Arbitrary destructive or long-running migrations still need review.

Keep Render's Docker Command override empty so it uses the versioned Dockerfile
command. The first rollout from a release without the claim-lock protocol must
be coordinated if it also introduces schema changes; the current production
finance migrations were applied with the service suspended.

## Startup connectivity status

When storage is configured (`DATABASE_URL`, or `TIJARA_LOCAL_DB_PORT` in
development), a supervised startup check runs `SELECT 1` once and caches the
result. `/statusz` returns 200 only when that check succeeded and the game owner
is ready, and 503 otherwise. Its JSON body reports `database` (`ready`,
`checking`, `failed`, `not_configured` or `unavailable`) and, once the database
is ready, `game`. Status requests never query Neon. Missing migrations or failed
gameplay persistence leave the game unready. The cached connectivity check alone
does not continuously monitor the database. See [deployment setup](deploying.md)
for health check configuration and restart behavior.

## Gameplay runtime safeguards

Initial world creation has a 120-second transaction timeout to accommodate
creating the port markets over a remote database connection. Ordinary gameplay
retains the normal repository transaction timeout.

Gameplay calls share a 30-second timeout so reads can queue behind database
writes. Persistence and domain exceptions pause the world; operator logs include
the exception type and stack frames, with argument values omitted. Database
exceptions report storage unavailability, while other exceptions report an
internal error. Resolve the cause before restarting the owner.

Notices are pruned at initialization and when a new notice is created. The owner
keeps an account index for snapshots; neither this index nor historic journal
entries are serialized into the world row. Company removal requires transferring
or retiring its ships first, enforced by the domain and PostgreSQL foreign keys.

Cargo IDs are durable identifiers, separate from catalogue display names. For
example, ID `aluminium_scrap` displays as `Aluminium scrap`. Production
definitions are validated against these IDs at initialization.

New invitation codes use an HMAC subkey derived specifically for invitations.
Existing invitation receipts retain their original code on replay.

Invitation redemption issues the device credential in the form's signed cookie
before the POST. The transaction stores only its hash. If the response is lost,
the same device can repeat redemption and receive the same account credential;
a different device cannot replay it using the invite alone. No extra database
table is needed. Missing cookies, revoked sessions, and expired sessions cannot
use this retry path.

## Relational game schema

Game state uses typed columns and foreign keys, rather than JSONB entity
payloads. The domain still works with pure maps in memory; `GameRows` translates
between those maps and SQL rows.

| Table | Contents and relationships |
|---|---|
| `game_worlds` | World clock, revision, and owner fencing epoch. |
| `game_accounts` | Inviter, invitation quota, active company, verified email, locale, suspension, operator status, funding policy and queued-trade margins. |
| `game_sessions` | Hashed device credential ID, account, wall-clock expiry. |
| `game_invitations`, `game_invitation_progress` | Hashed code ID, inviter, invitee, seed flag, status and world-clock expiry; earned-invitation progress per account. |
| `game_email_requests` | Hashed email credentials with purpose, expiry, throttling and delivery state. |
| `game_receipts` | Account/request key, fingerprint, and variable JSONB command result for retry replay. |
| `game_notices` | Recipient account, localized message code and arguments, world-clock time; newest 100 per account. |
| `game_companies` | Owner account, name, cash, reserved funds, profit, unpaid costs, arrears and bankruptcy time. |
| `game_company_activity`, `game_company_dormancy` | Last qualifying action; absence warnings and dormant-closure deadlines. |
| `game_loans`, `game_loan_installments`, `game_operating_bills` | Loan terms, accrual and repayment state; due installments; unpaid operating costs. |
| `game_guarantees`, `game_bankruptcy_events` | Sponsor guarantees and their status; bankruptcy history and restart cooldowns. |
| `game_journal_transactions`, `game_journal_entries` | Append-only financial events and balanced debit/credit lines; see [journal compaction](#journal-compaction). |
| `game_journal_accruals` | Request-less accruals summed per company, world day, kind, ship, good and account. A day's rows stay until a later commit in that world writes accruals in a later world day, which posts them to the journal; see [journal accrual buffer](#journal-accrual-buffer). |
| `game_ledger_accounts`, `game_ledger_balances` | Chart of accounts and totals maintained by posted journal entries. |
| `game_reporting_accounts`, `game_financial_reports` | Capital tracking and quarter/year result summaries; see [financial reporting storage](#financial-reporting-storage). |
| `game_ships`, `game_ship_identities` | Company, class, port, status, voyage, fuel, berth, book value, pending trade, handling and piracy state; stable ship IDs that outlive the ship row for journal references. |
| `game_ship_voyage_points` | The current voyage's route points per ship. |
| `game_ship_instructions`, `game_visit_plans` | Next-port buy/sell orders and onward destinations, automatic departure and advance budgets per visit port. |
| `game_ship_routes`, `game_route_stops`, `game_route_rules` | Repeating routes, their ordered stops and per-stop cargo targets. |
| `game_departure_requests`, `game_visit_budgets`, `game_remote_links` | Departure funding windows, reserved visit budgets and links from route targets to remote exchange orders. |
| `game_cargo_lots` | Permanent lot ID, parent lot, cargo type, original quantity, expiry, creation time. |
| `game_cargo_holdings` | Current ship, market or warehouse location, lot ID, FIFO position, quantity, acquisition cost and freshness. |
| `game_markets` | Port and cargo type, trade roles, stock, demand, budget, production and feedstock state, optimistic version. |
| `game_exchange_orders`, `game_exchange_trades` | Standing exchange orders with priority and markdowns; executed exchange trades. |
| `game_auctions`, `game_auction_bids` | Luxury and receivership listings with reserve, window and result; sealed bids with priority. |
| `game_warehouses`, `game_warehouse_reservations` | Player storage leases with rent, renewal and grace terms; capacity and stock claims for orders, auctions and routes. |
| `game_warehouse_liquidations`, `game_merchant_warehouses` | Expired-lease liquidation pools; merchant re-export storage. |
| `game_markdown_presets` | Saved price-markdown schedules per account. |
| `game_weather`, `game_piracy_campaigns` | Storm windows and announced piracy campaigns. |
| `game_ports`, `game_cargo_types`, `game_ship_classes` | Stable reference IDs and display names for foreign keys. |
| `game_ship_cargo_batches`, `game_market_stock_batches`, `game_warehouse_cargo_batches` | Read-only views over lots and holdings. |

Dynamic primary keys are scoped by `world_id`. Ownership foreign keys include
that world, so records cannot reference another world's account or company.
Account/company references are deferred until transaction commit because a single
command establishes both sides. A company's active-account link must match its
owner. Checks reject negative quantities and invalid balances, statuses, and
voyage timing. Game rules still validate capacities, prices, and other gameplay
conditions; the schema is not a replacement for domain validation.

Money columns use integer cents, quantities use integer lots, and operational
clock columns use integer milliseconds. `expires_at_ms` on sessions is Unix
wall-clock time; voyage and cargo expiry columns use the paused world clock.
Each batch has a permanent, world-scoped lot ID, allocated from the world's
transactional counter. FIFO `position` is independent of that identity. Moving
an entire lot changes its holding without changing its ID. A split retires the
parent holding and creates two child IDs that reference the parent; database
checks conserve quantity and preserve cargo type and expiry. Consumed and expired
lots retain their immutable identity records without active holdings. A lot has
at most one current location. No cargo arrays are stored as JSON.

Static tuning and map geometry remain versioned source assets. The reference
rows give those stable identifiers relational integrity. Cargo types use
explicit machine IDs such as `aluminium_scrap`, with `Aluminium scrap` as the
display name. The `game_ports`, `game_cargo_types` and `game_ship_classes`
reference rows come from migrations, while game rules validate ids against the
catalogue. A new catalogue port, good or hull class therefore needs a migration
that seeds its row; otherwise its first use fails a foreign key at commit and
pauses the world. `reference_tables_test.exs` checks every catalogue id has its
row.

Commits write only the explicit puts and deletes recorded in the transition's
`ChangeSet`, changing only modified columns and rows. They retain the world-row
lock, ownership check, atomic receipt write, and publish-after-commit behavior.
Command receipts intentionally remain JSONB because different commands return
different result shapes; they are not mutable gameplay records. Bootstrap
redemption receipts can precede an account, so their account key has no account
foreign key.

### Small maintenance updates

Stop the game owner before direct SQL edits and restart it afterward. The running
simulation caches world state; a direct edit behind it is not a live admin API
and could otherwise be overwritten. With the owner stopped, a ship rename is an
ordinary targeted update, for example:

```sql
UPDATE game_ships
SET name = 'New ship name'
WHERE world_id = 'ocean' AND id = '<ship-id>';
```

Apply coordinated edits in a transaction and preserve accounting invariants.
Money, inventory value, and ship book value must reconcile with the journal;
editing those summaries alone makes startup reconciliation fail. Financial
adjustments require new balanced journal entries together with their game-state
changes, never rewriting history. Do not edit receipt fingerprints/results or
session hashes as a shortcut to changing gameplay state.

Names must stay within the [stored name caps](#player-name-storage-cap), and
ship names must remain unique within a world (migration
`20260928000000_unique_ship_names`).

## Maintenance commands

These commands share the migration command's target checks and print the
resolved host, port and database without credentials. Stop the normal server
unless a section says otherwise: a standalone command that starts a world owner
fences the running one.

### Operator invitation grants

Grant additional invitation allowance to an existing player, selected by their
stable account ID or verified email. This does not create a new player or a
launch-root invitation. Counts must be integers from one to three. Operator
accounts already have unlimited invitations and cannot receive finite grants.
Suspended or missing accounts are rejected. The entire grant is rejected if
available quota plus issued invitations plus the requested count exceeds three.
Pending invitations still occupy capacity until redeemed or expired by the
normal world lifecycle. An account without a verified email can receive quota by
ID; sending emailed invitations still requires the player to verify an email in
the account menu.

Stop the normal server before using the standalone command. Configure the
intended database as for other maintenance commands, then run:

```sh
mix run --no-start scripts/grant-invitations.exs -- \
  --email player@example.com --count 2 --request-id playtest-grant-20261005-1
```

Use `--account ACCOUNT_ID` instead of `--email` for an account without a verified
email. Supply exactly one selector. The command announces the resolved database
host, port and name without printing credentials. It prints a JSON receipt with
the account ID, granted count, quota before and after, outstanding invitation
count, active-world timestamp and request ID. Restart the normal server after
the command completes. The game owner publishes successful live grants so the
player's account panel updates through the ordinary revision subscription.

In a configured release with the normal server stopped:

```sh
bin/tijara_tides eval \
  'TijaraTides.Release.grant_invitations({:email, "player@example.com"}, 2, "playtest-grant-20261005-1")'
```

When Erlang distribution is explicitly enabled, call the running owner without
stopping the server by replacing `eval` with `rpc`. Distribution is disabled in
the container by default; hosting plans without shell or RPC access still need
a stopped-server maintenance process using the same release and database.
Standalone `eval` and `mix run --no-start` start an owner and fence the old owner,
so never run them alongside the normal server. Invalid arguments fail before
application startup, but account and capacity checks require loading the world.

Keep the request ID and exact selector and count when retrying an uncertain
outcome. Email case and surrounding whitespace are normalized. Operator IDs are
unique across all recipients in a world and separate from player command IDs.
Retries return the original receipt even if the player has spent the quota,
changed email or the server restarted. Changing the selector or count with an
existing request ID fails with `request_conflict`; switching from email to account
ID counts as changing the selector. Use a fresh ID only for an intentional new
grant. Successful receipts are stored in `game_receipts` under the reserved
`account_id` value `operator:grant_invitations`; rejected grants store no receipt.

Grants use the normal fenced, atomic world transaction. They do not advance time,
create financial activity or count as a player visit. Filling capacity discards
partial invitation earning progress immediately. No player command or web route
exposes this operation. Quota remains visible in the existing account menu.

### Operator account promotion

Operator accounts have unlimited invitation issuance. They retain the normal
invitation expiry, email delivery throttles and suspension rules; their invitees
remain ordinary accounts. This grants no account recovery, deletion or other
administrative controls in the player UI. Operator status is persisted on the
stable account ID, independently of email and invitation ancestry. All existing
and newly created accounts default to ordinary status, including launch roots.
Operator-owned companies are exempt from dormant closure and its warnings;
normal financial bankruptcy rules still apply.

Apply migrations and stop the normal server before using the standalone command:

```sh
mix run --no-start scripts/promote-operator.exs -- \
  --email player@example.com --request-id operator-promotion-20261010-1
```

Use `--account ACCOUNT_ID` instead of `--email` for an unlinked account. The
trusted release API is `TijaraTides.Release.promote_operator(selector, request_id)`.
Use release `eval` with the server stopped, or `rpc` only when distribution is
explicitly enabled. Restart the normal server after standalone maintenance.
Never start a standalone owner alongside the normal server.

Promotion preserves identity, company, quota and invitation ancestry, deletes
partial invitation earning progress, and does not count as player activity or
advance the world clock. The printed JSON receipt reports the account ID, prior
and resulting operator status, active-world timestamp and request ID. Successful
receipts are persisted under `operator:promote_operator`. Reuse the exact selector
and request ID after an uncertain outcome; changing selectors with the same ID
fails with `request_conflict`. No player command or HTTP route can promote an
account. The command only promotes; demotion is not exposed.

Promotion also cancels any pending dormant-closure deadline, in-app notice and
queued warning email in the same commit. It preserves closure history and does
not reopen companies already closed. Dormancy checks cancel warnings left on
operator accounts by older releases, including during startup.

### Full ledger audit

Journal posting maintains stored ledger balances in the same transaction as each
sealed posting. They already provide current totals, together with the accruals
still in the buffer; startup does not need to create another snapshot or advance
a journal checkpoint. A separate incremental historical audit would need a
trusted baseline and a committed transaction boundary that cannot skip an
earlier allocated journal ID committed later.

Run the explicit full-history audit after accounting migrations or database
restores, before accepting them for service, or when investigating a
discrepancy. It compares all journal history with stored totals, then reconciles
current state against stored totals plus the accrual buffer, for every world in
one read-only, repeatable-read snapshot. Its 120-second budget is separate from
ordinary gameplay calls. Failure exits with an error; no balances are repaired,
ownership epoch claimed or game data changed. It can run alongside the server
without fencing it. Ordinary startup and migrations do not invoke it. Run it
from a checkout of the deployed commit: from a checkout older than the [accrual
buffer](#journal-accrual-buffer), the audit ignores the buffer and falsely
reports "Company balances do not reconcile with journal" whenever ships exist,
and a newer checkout fails on a database without the buffer's table.

Use the same intended database configuration as other maintenance commands:

```sh
mix run --no-start scripts/audit_ledger.exs
```

For the default system PostgreSQL playtest, explicitly select the local target:

```sh
env -u DATABASE_URL -u DATABASE_URL_POOLED \
  TIJARA_LOCAL_DB_PORT=5432 TIJARA_LOCAL_DB_USER="$(id -un)" \
  mix run --no-start scripts/audit_ledger.exs
```

In a configured release:

```sh
bin/tijara_tides eval 'TijaraTides.Release.audit_ledger()'
```

### Journal compaction

Ticks used to post depreciation, operating costs, loan interest and warehouse
rent for every ship, loan and lease as a journal transaction roughly every three
seconds of active world time. These accruals carry no request ID and dominated
the journal: on 15 November 2026 they were 1,477,616 of 1,478,310 transactions,
91.5% of an 843 MB journal in an 866 MB Neon database, growing about 20 MB per
active hour with 15 ships. Nothing at runtime reads journal history; stored
balances provide current totals, and only the [full ledger
audit](#full-ledger-audit) sums the history. The [accrual
buffer](#journal-accrual-buffer) now posts them once per day.

Compaction replaces each company's request-less `ship_depreciation`,
`operations`, `loan_interest` and `warehouse_rent` postings with one sealed
transaction per kind, ship, good and active-world day. It keeps the group's
largest ID, clock and revision and the nonzero sum of each account. Lines that
net to zero are dropped, and a group left with none disappears. A day divides
the seven-day report quarter, so no rollup spans a report period. Every other
posting, including an accrual kind that carries a request ID, is kept verbatim
with its ID. Per-account totals are unchanged and stored balances are not
written. Running it again merges newer accruals into the same daily rows.

The command is one transaction. It takes the world-claim lock, fences the current
owner as other standalone maintenance does, and locks both journal tables. It
truncates them and reinserts the kept and rolled-up rows with only the two
insert-time guards lifted, then checks deferred keys and restores the guards.
The full audit and a shape check (every transaction sealed, with at least two
lines summing to zero) must pass before commit. Any failure rolls everything
back, so a history that already disagrees with stored balances is refused.
TRUNCATE frees the old files at commit; unlike DELETE it writes no per-row WAL
to Neon's restore history and needs no `VACUUM FULL`. The identity sequence is
not restarted, so new postings continue above every retained ID. TRUNCATE is not
MVCC-safe: an audit whose snapshot predates the commit would read the rewritten
tables as empty and report a mismatch, so never run the two at the same time.

Without `--apply` the whole rewrite, audit included, runs and is rolled back.
Like the audit, compaction must run from a checkout of the deployed commit,
because it runs the [full ledger audit](#full-ledger-audit), which fails from a
checkout on the other side of the accrual buffer. Render Free has no shell, so
run it from a checkout with the intended `DATABASE_URL`:

1. Suspend the Render service. A running owner would wait on the world row the
   fence locks, and its commits would time out; once fenced, it stays
   unavailable until it restarts.
2. Run `mix run --no-start scripts/audit_ledger.exs`. Compaction refuses a
   history that already disagrees with the same message as its own failure;
   auditing first tells the two apart.
3. Keep a way back. Creating a Neon branch just before applying gives an instant
   rollback point; delete it afterwards, because it retains the old pages and
   their storage. For a durable archive of the per-tick detail, `pg_dump -Fc
   --no-owner --no-acl -f journal-YYYY-MM-DD.dump "$DATABASE_URL"`; restore it
   whole into an empty scratch database to read it.
4. Run the dry run, then apply:

   ```sh
   mix run --no-start scripts/compact-journal.exs
   mix run --no-start scripts/compact-journal.exs -- --apply
   ```

5. Resume the service; startup claims a new epoch.

Each run prints the target and one line of transaction and entry counts before
and after. If the connection drops while applying, the outcome is unknown but
consistent either way: run the dry run again, and before and after counts that
nearly match mean the rewrite committed. On a local copy of the
1.48M-transaction database, the dry run and the apply each took about 12
seconds, most of it aggregating every accrual line; the transaction budget is
ten minutes. The release equivalent is `bin/tijara_tides eval
'TijaraTides.Release.compact_journal(apply: true)'`, with the normal server
stopped. Since the accrual buffer, new accruals arrive as one sealed transaction
per group per world day, the shape compaction produces, so compaction mainly
applies to history written before it. It leaves the buffer alone and changes
nothing on a day only the buffer posted. It merges only a day that holds more
than one posting per group: the deploy day, whose per-tick rows precede the
buffer's posting, or a day posted again after a rollback and re-migration.

## Email delivery and identity storage

Migration `20260909050000_add_email_identity.exs` adds a normalized, unique email
per account within a world and typed `game_email_requests` rows for verification,
expiry, throttling, and delivery state. It is applied by the existing release
migration step. Existing accounts retain their device sessions and start unlinked.

Addresses are trimmed and lowercased in Elixir and stored under a check that
they equal PostgreSQL `lower()`. Assigned letters agree under both libc and ICU,
but macOS libc lowers the unassigned U+038D, so normalization refuses unassigned
code points along with control and format characters.

Development captures messages without sending them: open `/dev/mailbox` on the
local server to follow verification and invitation links. This route is compiled
out of production. Link URLs use the development `PORT`, defaulting to 4000.

Production uses Resend's HTTPS API. In the Render service's environment, set:

- `RESEND_API_KEY`: a Resend sending API key, stored as a secret.
- `EMAIL_FROM`: a sender address on a domain verified in Resend.
- `EMAIL_BASE_URL`: `https://tijara-tides.onrender.com` (or the public HTTPS origin).

Deploy the configuration and code together. Email linking, sign-in, and email
invitations become available when delivery is configured. Without configuration,
the UI explains that email linking is unavailable and retains device access.
Resend takes precedence if both Resend and SMTP credentials are configured.
Render's free plan blocks standard SMTP ports, so use the HTTPS integration there.

Other hosts may use `SMTP_HOST`, `SMTP_USERNAME`, `SMTP_PASSWORD`, and `SMTP_PORT`
(default 587), together with the same sender and base URL settings. SMTP requires
TLS and certificate verification. Store credentials in the hosting service's
secret environment, not in source control. Keep the existing application secret
stable: queued email credentials are derived from it. Confirm delivery with an
operator-owned address before inviting players; local and automated tests never
send real mail. No production provider credentials are installed by this change.

### Email operation behind Render

In production with `RENDER=true`, the endpoint resolves `X-Forwarded-For` before
rate limiting. It walks backward from the actual socket peer, skipping internal
reserved addresses and the listed Cloudflare proxy ranges, and stops at the first
untrusted address. Direct connections and non-Render environments do not trust
arbitrary forwarding headers. Other IP headers are ignored. Internal network
callers are inside this trust boundary; restrict access to that network. The
Cloudflare ranges in `Plugs.ClientIp` were checked against the provider's official
IPv4/IPv6 lists on 2026-09-09; review them when the hosting proxy topology changes.
See [Render's client-IP guidance](https://render.com/articles/how-render-handles-ddos-attacks)
and [Cloudflare's ranges](https://www.cloudflare.com/ips/).

The durable requester limit uses the resolved client IP for anonymous sign-in
and the account ID for authenticated linking/invitations. The separate email
limit still applies. The mail worker runs after Endpoint in the supervision tree,
so its restart cannot disconnect players. It sends at most one message every five
seconds (12/minute), with delivery retries and backoff. Poll failures log a safe
exception class or call-exit category, never the raw exception/call payload, which
may contain credentials. Phoenix parameter filtering includes password, secret,
token, code, and email. Reopening a verification URL preserves an existing pending
device credential, so a committed redemption can recover after a lost response.

### Desktop email sign-in

Desktop and browser cookies are separate. On the desktop sign-in screen, request
an email link, expand "Use an emailed token on this device", and paste the
sign-in token from the email. Full links are also accepted. Confirm inside the
app to create its session. Do not redeem the link in a separate browser first;
request a fresh link if already consumed. Tokens are validated by the current
world. Only links for the current server or its configured email origin are
accepted. This flow uses the existing CSRF-protected confirmation and single-use
credentials; it does not navigate to pasted URLs or require OS custom protocol
registration.

## Financial reporting storage

`game_reporting_accounts` stores each company's tracking start, last accrual time
and capital balance. `game_financial_reports` stores quarter/year monetary totals,
observed time and a `numeric(40,0)` capital-time integral. Domain calculations use
arbitrary-precision integers; the SQL boundary converts the integral to/from
Decimal without rounding. Reporting writes share the fenced world transaction,
so a rejected command, replay or failed write cannot partially publish results.
Existing companies begin with a capital baseline at rollout and cannot rank an
unobserved historical period. No wall-clock catch-up is applied on restart.

Startup loads only current quarter/year accumulators. Closed summaries remain in
PostgreSQL and are never deleted by in-memory compaction. Report queries read one
period with bounded pages and owner predicates in SQL, using a read-only
repeatable-read transaction that verifies the owning world revision. Accounting
events and summary updates are prepared by the application commit workflow and
written atomically; the journal has no dependency on report projections.

Closing a company deletes no report rows. Owner history hides closed companies
with an owner-scoped SQL filter applied before both counting and paging, so
hidden companies cannot leave short pages or displace operating companies.

## Migration notes

Each note records what a migration did and how it was deployed when it shipped.
Behavior a note calls missing or provisional may have changed since; the
sections above and [implementation scope](IMPLEMENTATION.md) describe the
current system.

### Migrating an existing playtest

Stop every game owner before migration and take a PostgreSQL backup. Migration
`20260907010000_normalize_game_storage` creates the relational tables, copies all
legacy fields and batch order, validates references, and removes `game_entities`
in one transaction. Unknown legacy kinds or fields abort the migration instead
of being silently discarded. World clock, epoch, revision, and receipts are
preserved. A failed migration rolls back; returning to the legacy application
after a successful migration requires restoring the pre-migration backup.

Run the migration command above, then restart the game owner. The local launcher
and production container startup both run migrations before starting the server.
Migration tests cover legacy round trips, rollback, references, invalid values,
and isolated batch writes. Full tests use a disposable local PostgreSQL cluster,
never the shared Neon database.

### Permanent lots and accounting migration

Migration `20260907020000_add_lots_and_ledger` upgrades the relational schema.
It assigns IDs to existing batches without changing quantities, FIFO order,
costs, or expiry; their lineage starts at migration because earlier splits
cannot be reconstructed. Each company receives an explicit `opening_balance`
transaction covering its existing available and reserved cash, cargo cost,
ship book value, unpaid costs, and historical profit. The balancing equity
entry is an opening figure, not invented transaction history. Ship opening book
values use the current class prices because depreciation is not implemented.

Stop the owner and back up the database before applying this migration, then
restart. The migration is atomic; restoring the backup is the rollback path.
See [financial ledger](ledger.md) for posting and reconciliation rules.

### Initial instruction schema

The unpublished `20260908000000_add_ship_instructions.exs` creates both
`game_ship_instructions` and `game_visit_plans` in one transaction. The latter
stores an independent onward destination per ship and visit port, including
empty and sell-only visits. It also stores `auto_depart` (default false) and a
nullable departure waiting reason, so the setting and retry status survive
restarts. Production never needs the temporary instruction-only
schema or a visit-plan backfill. The discarded `20260908010000` migration must
not remain in a local database's migration history.

The separate `20260908020000` cargo-ID migration is still required because the
published schema already uses the original cargo IDs. Deploy by stopping the
old game, applying both pending migrations, and starting the updated code.
Existing production cargo and finances are preserved; new instruction and
visit-plan tables start empty.

### Cargo identifier migration

`20260908020000_use_cargo_machine_ids.exs` replaces the original cargo IDs with
explicit lowercase snake_case IDs. The generator maps display labels to fixed IDs;
renaming a label must preserve that mapping rather than deriving a new ID.
Ports and company names are outside this migration's scope.

Stop the game server before applying this migration, then restart with the new
code. It updates cargo references in markets, lots, tanker history, instructions,
and journal metadata, plus composite market keys and their holdings. Permanent
lot IDs, lineage, quantities, prices, ledger entries, balances, and command
receipts remain intact. The old and new application versions must not run against
the same database during this upgrade; refresh existing clients after restarting.

The migration takes exclusive table locks and temporarily disables only the lot
immutability and journal sealing triggers within its transaction to rename their
cargo references. Both triggers are restored before commit; a failure rolls back
the entire operation. Foreign keys remain enforced. A rollback reverses the ID
mapping and requires the matching old application code. Historical free-text
notices and receipt fingerprints are preserved, not rewritten.

### Company finance migration

`20260909000000_add_company_finance` adds normalized loans, accrued installments,
operating bills and bankruptcy events. Company rows gain persisted arrears and
closure timestamps. Existing unpaid bills are backfilled at the current world
clock. Principal and interest liabilities reconcile against ledger balances;
installment balances reconcile against their parent loans. Loan proceeds and
principal repayments do not enter operating profit. Bankruptcy write-offs use
receivership equity.

Apply this migration with the game server stopped, using the migration commands
above, then restart it. Do not start a second game process to migrate or seed a
live world. This migration does not rewrite earlier published migrations. Its
rollback is deliberately unsupported once durable finance records exist.

`20260909010000_remove_company_home_port` removes the unused company home-port
column. Starting-port selection only positions the initial fleet; each ship
continues to store its own current port. Historical home ports are discarded.

`20260909020000_accrue_loan_interest_continuously` persists each loan's accrual
clock, fractional-cent carry and interest accrued but not yet due. Existing
loans start accruing at the migration world clock, preserving posted interest.
The ledger reconciles both accrued and due interest; installment rows contain
only due interest. Stop the server before migration and restart afterward.

### Repeating route storage

Migration `20260911000000_add_repeating_routes.exs` adds relational route, stop and
target tables. The current cursor, visit counter and execution phase commit with
cargo instructions, trades, ledger and command receipts. Only the current visit's
instruction rows are retained, keeping route execution bounded across circuits.
Restart restores progress without rematerializing filled orders or replaying
purchases. Route definitions and execution details are owner-only.

Migration `20260911000004` permits null route purchase caps. Null means no
additional spending cap; positive caps retain their existing enforcement.

### Warehouse leases and holdings

`game_warehouses` stores finite-volume leases and their prepaid rent. Warehouse
cargo uses the same `game_cargo_holdings` location table as ship and market cargo;
a check constraint permits exactly one location, and the warehouse FK is deferred
so transfers commit atomically. `game_warehouse_cargo_batches` is a relational
read view joining immutable lot identity. Partial transfers create child lots;
whole transfers retain the lot ID. Inventory reconciliation includes both ship
and warehouse holdings, and `prepaid_rent` reconciles against lease balances.

The world transaction currently serializes capacity checks across all leases in
a port/storage pool. Removing that world lock will require a pool-level lock or
version before warehouse capacity can be safely allocated by multiple writers.

### Expired-lease liquidation

`game_warehouses` snapshots the grace duration, surcharge, expedited auction
window and clearance basis points. Expired allocations shrink with occupied
blocks and may reach zero while committed handling finishes. Occupancy never
exceeds the lease's blocks, even if a good's catalogue volume later grows,
because capacity was checked under the volumes in force when the cargo arrived.
Each lease ID has one `game_warehouse_liquidations` row, retaining original
rent/blocks/duration, exact rent remainder, per-good clearance remainders,
occupancy, unpaid charges, held proceeds and terminal payout or estate sink.
Completed rows remain durable history after the warehouse is deleted.

`game_auctions.liquidation_id` links receiver listings to that pool;
`expires_ms` supports projected freshness. Seller backing for these listings
comes from the active liquidation pool and exclusive stock claim, while buyer
backing still requires paid coverage through auction close. The ledger verifier
includes open pool proceeds in required reserved cash and verifies liquidation
seller backing. Pool completion, storage release, auction result, cargo lineage
and financial postings share the existing world transaction.

### Route funding and linked remote orders

`20261001000000_add_route_funding_and_links.exs` adds `funding_policy` to accounts,
optional `advance_budget` values to route stops and single visit plans,
`linked_warehouse_id` to fixed route buy targets, and `visit_finished` to route
headers. Existing accounts default to Wait; existing stops retain unreserved
purchases until explicitly configured.

`game_remote_links` retains target/stop/warehouse identity, order generation,
completed quantity and handover status after an exchange order fills or closes.
`game_visit_budgets` records the funded amount, remaining cash, strict/skip flags
and visit identity. `game_departure_requests` retains original waiting age,
policy and requirement, accumulated cash, fixed deadline and retry cooldown.
A partial unique index permits only one active accumulation window per company.
These rows are private projections and commit with their orders, claims, ledger
postings and voyage. Receipt replay cannot reserve the same cash twice. Claimed
stock keeps covering a linked target after it ages below the rule's freshness
minimum, so claims plus the open order never exceed the target, and a claim
stays within the reservation table's 10,000-lot limit.

The financial verifier requires cash backing for remaining sailing fuel,
standing orders, bids, liquidation proceeds, visit budgets and departure
accumulations together. Releasing cash while those commitments remain is rejected
inside the transaction, including otherwise balanced journal entries.

### Player name storage cap

`20261002000000_cap_player_name_storage.exs` caps stored names in code points.
It widens the `game_markdown_presets` name check from 80 to 140 and adds
`game_companies_name_length` (120) and `game_ships_name_length` (140). Company
names stop at 120 so a generated hull name, the company name followed by a space
and a number, always fits the ship cap. The domain allows 60 graphemes per
company name and 80 per hull or preset name, and `Domain.PlayerNames` rejects
names exceeding their matching SQL cap before commit.

The migration refuses to run while any existing company name exceeds 120 code
points or ship name exceeds 140. A `NOT VALID` check would not help: PostgreSQL
checks every updated row, so the next world commit rewriting an over-long
company would fail and pause the world. Before deploying, find and rename such
rows:

```sql
SELECT 'company' AS kind, world_id, id, name
FROM game_companies WHERE length(name) > 120
UNION ALL
SELECT 'ship', world_id, id, name FROM game_ships WHERE length(name) > 140;
```

### Ship handling metadata

Migration `20261005000000_add_ship_handling_metadata.exs` adds non-negative
`game_ships.handling_started_ms` and `handling_volume_l` columns, which retain
private operation metadata for the berth animation. Purchase, sale and warehouse
handling write the actual start and transferred volume with the existing ship
change; completion clears them atomically. Both columns are nullable for pre-
migration operations. They do not change cargo ownership, settlement or handling
deadlines.

### Voyage attack snapshots

Migration `20261011000000_add_voyage_piracy.exs` adds nullable JSONB
`game_ships.piracy` and piracy guard, premium and charge expense accounts.
Existing voyages retain null snapshots and remain exempt until diverted.
Crossings, current-path crossing identities, precomputed private rolls,
resolved outcomes and incidents commit atomically with operating bills, notices
and the ledger. Restart restores them without resolving or charging a crossing
twice. Arrival clears the snapshot. Only the server configuration contains the
attack salt; persisted rolls preserve existing voyages across secret rotation.
Production may set `PIRACY_SALT` (at least 32 bytes) or use the dedicated
derivation from `SECRET_KEY_BASE`.

### Automated voyage protection

Migration `20261011000001_add_automation_protection.exs` adds a non-null text
`protection` column to `game_ship_routes` and `game_departure_requests`. Both
default to `none` and accept only `none`, `guards`, `insurance` or `both`.
Existing routes and requests retain their identities, waiting age and reserved
funds. Editing the route changes the next request's choice; a waiting request
retains its saved choice while prices and funding are recalculated.

### Queued trade margins

Migration `20261013000000_add_queue_trade_margins.exs` adds nullable integer
`queue_margin_buy_bps` and `queue_margin_sell_bps` columns to `game_accounts`,
each checked to lie between 0 and 1,000. Null means the player is asked for a
margin when a manual trade must queue; existing accounts start that way. The
account codec writes both fields on every row and the row binder requires both
keys, so an incomplete row is refused before SQL rather than clearing a saved
default. A queued trade and a default saved with it commit in one transaction.

### Journal accrual buffer

Migration `20261115000000_add_journal_accrual_buffer.exs` adds
`game_journal_accruals` and two functions. It needs PostgreSQL 15 or later, for
the table's `UNIQUE NULLS NOT DISTINCT` key; production Neon and local tests run
18, and CI runs 16. That key covers nullable columns and the table has no
primary key, so its replica identity is `FULL`: a publication can then log its
updates and deletes instead of refusing them.

`post_game_accruals` upserts one commit's request-less accrual lines, summed per
company, world day, kind, ship, good and account, and closes every day before
the commit's. It computes each line's day from the line's clock, and the
commit's day from the commit clock, using the day length that `AccrualBuffer`
passes. `close_game_accruals` posts each buffered group of the world from an
earlier day as one sealed journal transaction through `post_game_journal`, then
deletes those rows. The charge itself still happens every tick; only its journal
posting is batched, which stops the journal growing by about 20 MB per active
hour. Company fields are reconciled against stored balances plus the buffer.

The migration needs no backfill. Its `down` fences every running owner, posts
every buffered day into the journal, so the older audit that does not read the
buffer still reconciles, and drops the functions and table. Only the latest
applied migration can be rolled back. The rollback script raises, changing
nothing, for any other version or when the checkout lacks the migration's file.
An older release refuses to migrate a database that contains this migration
("Database contains migrations absent from this release", from
`Release.migrate_repo`), so it cannot start until the rollback has run. To roll
back:

1. Suspend the Render service.
2. From a checkout of the new code with the intended `DATABASE_URL`, run
   `mix run --no-start scripts/rollback-migration.exs -- 20261115000000`.
3. Deploy the older release.
4. Resume the service.

Run maintenance from a checkout of the deployed commit: the new code for this
rollback, as step 2 says, and the older release's commit for any audit or
compaction afterwards, because the new code reads the dropped table.
