# Architecture

Tijara Tides combines a compiler-enforced layered architecture, a pure domain
model, OTP state ownership, PubSub delivery, a thin LiveView UI, and automated
checks.

Tijara Tides is a modular monolith with a pure domain, a transport-independent
application layer, PostgreSQL adapters, and Phoenix LiveView presentation. One
GenServer remains the authoritative writer for each running world. The world is
the current transaction boundary; the modules below are responsibility boundaries,
not independently deployed services. Account, Ship, CompanyFinance and
PortCargoMarket have explicit aggregate roots; their changes commit in the shared world transaction.

## Layers

```text
Browser / native webview
  → TijaraTidesWeb.GameLive and GameSessionController
  → UseCases.Game → UseCases.GameRuntime (application-owned runtime port)
Infrastructure.GameRuntime implements UseCases.GameRuntime
  → Infrastructure.GameServer (transport and world ownership)
  → UseCases.GameCommands / LifecycleCommands (command workflows)
  → Domain.Commands → Domain.Account / Domain.Trading / Domain.Fleet

UseCases.GameCommands / LifecycleCommands
  → UseCases.CommitExecutor → UseCases.CommandStore (persistence port)
Infrastructure.Persistence.CommandStore implements UseCases.CommandStore
  → Infrastructure.Persistence.GameStore (atomic PostgreSQL transaction)

TijaraTidesWeb.GameLive → UseCases.GameQueries (pure read calculations)
Infrastructure.GameServer → UseCases.WorldProjection (committed public cache)
```

The application depends on the persistence port; the infrastructure adapter
implements it. Application code has no dependency on the PostgreSQL adapter.
`Domain.Game` is a compatibility facade, not a home for new rules.

`boundary` enforces dependencies during compilation. The domain purity test
inspects BEAM imports for process and framework calls. Domain operations receive
explicit time, identifiers, and static catalogue data; they perform no I/O.
`Domain.ReadState` exposes reads across the boundary; `Domain.State` mutators
remain internal, with no generic mutation delegates on the public facade.
Infrastructure owns PostgreSQL, credential hashing, scheduling, and publication.
`WorldServer` tracks temporary browser presence for authenticated play views;
the home page subscribes to its public count without registering itself.
Play views attach by browser guest identity after an authenticated snapshot,
detach when authentication is lost, and are removed on process termination.
This roster remains separate from durable gameplay state.

## Ownership and synchronization

One `GameServer` owns the durable ocean world. Startup increments a database
ownership epoch, restores entities and the committed simulation clock, and leaves
progression paused until an authenticated client connects. Five-second ticks
continue while the server stays awake after disconnect. Restart adds no elapsed
wall time. Database failures stop progression and commands rather than producing
uncommitted results.

PostgreSQL stores typed relational tables for accounts, companies, ships,
markets, sessions, invitations, and notices. Ship cargo and perishable market
stock use permanent lot identities and separate ordered location rows; foreign keys enforce ownership and catalogue
references. `GameRows` maps these records to the pure domain model. Each
transaction locks the world row, verifies the owner epoch, writes changed
columns and batches, and records the account/request fingerprint and result.
Only variable command-result receipts retain JSONB. Pure domain operations emit
balanced journal events and new lot identities alongside state changes. The same
transaction persists these, verifies ledger reconciliation, and writes the
receipt. Pending events are cleared after commit; historical journals and lot
lineage stay in PostgreSQL rather than accumulating in world-process memory.
Startup reconciles every company's current assets and obligations against stored
ledger balances plus the accrual buffer before serving gameplay. The balances
are maintained atomically by journal posting, and request-less accruals are
summed in `game_journal_accruals` and posted once per world day instead of once
per tick; startup does not rescan historical entries. Full historical
comparison is explicit maintenance, as is journal compaction, which rolls older
per-tick accruals into daily rows with unchanged per-account totals. The
active identity cache omits expired sessions and completed invitation/email
history; lifecycle commands restore relevant durable records through the
command-store port for retries. A superseded process cannot commit. Same-request
retries replay the committed result; a changed payload under the same request ID
is rejected. Publication and acknowledgement follow commit. Keep one server
instance; fencing is overlap protection, not a multi-instance availability
mechanism.

Accounts outlive browser connections. Invitations are single-use and only their
hashes are stored. A signed, HTTP-only cookie carries an opaque random device
credential; server-side session lookup and expiry authorize every command. The
anonymous invitation form pre-issues that private credential before any
redemption mutation. Redemption retries match both the invitation's account and
the existing device session, without creating another account or extending its
expiry. A revoked session cannot be recreated by retrying the invitation.

Pre-issuing moves that credential into the browser before it authorizes
anything, so its exposure begins at the form rather than at the redemption
response. The window is longer, not the capability: the value is inert until an
invitation is redeemed with it, it travels in the same signed, HTTP-only,
SameSite=Lax cookie as the session it becomes, and reading it before redemption
grants what reading it afterwards would. Minting on POST would shorten that
window and restore the unrecoverable lost-response failure pre-issuing exists to
prevent.

Public projections omit balances and cargo. PubSub announces revisions only;
subscribers fetch their own authorized projection. Static route and map data are
versioned assets. Email identity linking is implemented; Google linking remains
unimplemented. Financial report pages use the application report-query port, with
owner filtering and bounded pagination in PostgreSQL. Only current report
accumulators occupy world memory. Commit preparation and query consistency are
described under [command execution](#command-execution-and-atomicity) and [query
responsibilities](#query-responsibilities-and-consistency).

When enabled, Repo and Readiness start before Telemetry, PubSub, WorldServer,
GameServer, and Endpoint under `rest_for_one`. Owner crashes restart Endpoint so
clients reconnect. Storage failure leaves gameplay unavailable and `/statusz`
unhealthy; restart after repairing the failure. Configured storage is migrated before the supervision tree starts; migration
failure prevents startup.

See [implementation scope](IMPLEMENTATION.md) for playtest rules and
verification gates, and [database operations](database.md) for storage,
configuration and operator commands.

## Runtime and deployment choices

- One world runs, started under the application supervisor. A dynamic registry
  of worlds is unnecessary until multiple worlds become a requirement.
- Players cannot manually pause, reset, or stop the shared world. Future
  simulation continues while the server remains awake, including the idle
  interval after the last player disconnects. Hosting suspension or outages
  pause it globally; it resumes without catch-up when a player returns.
- Both the browser and the Tauri desktop client connect to the remote server;
  there is no local authoritative simulation. The desktop client bundles only a
  connection screen, uses native Rust menus for recovery, and grants remote pages
  no native APIs. See [desktop packaging](desktop.md) for macOS, .deb, and
  Flatpak details.
- Persistence commits individual entity changes with command receipts and a
  fenced shared-world clock; it never snapshots the whole world.

## Verification overview

Tests cover the original guest lobby, company and trade rules, privacy, voyage
bounds, concurrent invitation redemption, retry conflicts, transaction rollback,
ownership fencing, restart recovery, and a complete LiveView trade journey.
CI checks both supported Elixir/OTP pairs, disposable PostgreSQL integration,
generated catalogue consistency, assets, and a production release.

## Responsibilities

| Area | Owner | Invariants |
|---|---|---|
| Identity and company formation | `Domain.Account` | Valid durable sessions; one active company per account; invitation entitlement lifecycle; zero-asset formation and explicit borrowing. |
| Repeating routes | `Domain.Ship` with internal `Ship.RoutePlan` | Private bounded stop templates; durable visit cursor and phase; fresh load shortfalls per visit; pause without cancelling committed movement. |
| Ship operation | `Domain.Ship`; `Fleet` coordinates financial settlement | Ownership and handling status before departure; fuel funding and reservation; capacity measured in kg/litres; fuel and crew costs settled once. |
| Cargo | `Domain.CargoRules`, `CargoLots` | Hold compatibility, liquid mixing restrictions, freshness, stable lot identity and split lineage. |
| Trading | `Domain.Trading` | Atomic cash, cargo, liquidity and accounting changes; destination funding rechecked before purchase. |
| City markets | `Domain.PortCargoMarket` | Bounded stock, demand and budgets; finite manufactured stock; no synthetic merchant inventory; world-time replenishment. |
| Credit and insolvency | `Domain.CompanyFinance` | Fixed loan terms, oldest-due settlement, protected reservations, shared active-clock arrears, bankruptcy and replacement entitlement. |
| Accounting | `Domain.CompanyFinance`, `Domain.Journal`, persistence ledger adapter | Balanced integer-cent entries; durable ledger and entity balances committed together and reconciled. |
| Financial accumulation | `Domain.Reporting`, `UseCases.CommitPreparation` | Integer capital-time integration and accounting categories; apply pending journal events before commit, clear only after success. |
| Visibility | `Domain.Visibility` | Public ships never expose cargo, balances, credentials or private instructions; owner projections require authentication. |
| Clock orchestration | `Domain.Simulation` | Advance the supplied clock once, reconcile weather and pirate campaigns before movement and settle finance before and after fleet operations, then market recovery, ship instructions and invitation expiry in the established order; commit all phases together. |

`Domain.ReadState` exports only reads for application projections.
`Domain.State` is unexported internal state-access machinery, not a general
application write API. The compatibility facade exposes no generic put/delete
operations; sign-out goes through `Account.sign_out/2`. A change to an entity belongs in the domain operation that owns its
rules. A row or map is not automatically a DDD aggregate.

`Domain.Trade` is an explicit trade intention; execution still validates its
values against current state. `Domain.Capacity` is an occupied-capacity value.
Durable entities retain their existing string-keyed representation behind the
relational mapper to preserve stored data and wire compatibility. New types do
not authorize bypassing ownership, funding or lifecycle checks.

`Domain.Game` remains a compatibility facade. New rules belong to the focused
modules, not that facade. These responsibilities can guide future bounded-context
design, but trading and fleet are not independent contexts: they currently
participate in shared synchronous invariants.

`Domain.PlayerNames` validates every player-chosen name before commit. Company
names allow 60 graphemes and 120 code points, leaving room for generated hull
suffixes. Hull and preset names allow 80 graphemes and 140 code points. The
code-point caps match SQL constraints. Malformed UTF-8 and Unicode
control/format characters are rejected.

## Authentication and authorization

`UseCases.Authentication` is the shared session boundary for commands, query entry
points, presence and identity workflows. `required/3` returns an authenticated
account or `:invalid_session`; `optional/3` permits an anonymous caller. Both use
an explicitly supplied wall clock and the current world snapshot. Command and
email lifecycle retries resolve identity again after reloading. Email rate-limit
attribution uses that same resolved identity and clock.

Transports hash credentials but do not resolve domain accounts. Public reads and
email login remain available anonymously; domain rules enforce authenticated
email linking/invitations, resource ownership and business eligibility. Token
redemption and idempotent sign-out retain their dedicated domain semantics.

## Adapter failure handling

`Infrastructure.OperationBoundary` classifies raised exceptions and translates
command/lifecycle outcomes into replies: ordinary rejection preserves state,
conflict exhaustion installs the refreshed snapshot, and a fatal halt pauses the
world. It wraps `Operation`, which records the exception once before re-raising;
the boundary then applies the explicit recovery policy. Reporting returns
`:report_unavailable` without pausing gameplay. Initialization and progression
retain their startup/timer-specific response shapes. Exits and throws propagate.

Domain errors remain tagged results, and `UseCases.CommitExecutor` owns conflict
reload/replan. Neither logging nor exception translation retries writes or turns
unexpected exceptions into successful operations.

Player command planning has a narrower recovery boundary inside `GameCommands`:
an exception from the pure domain calculation discards the immutable candidate,
logs the redacted exception and stack through `Observation`, and returns
`:command_failed` while preserving readiness and progression. This has distinct
player copy and an operation-log reason from `:internal_error`, which still means
the owner paused after an exception outside pure planning. A rejected plan
does not commit game effects or a command receipt. After a market-conflict reload,
the rejection retains the refreshed world. `LotIdsExhausted` still propagates to
the existing allocation retry. Receipt reads, sequence allocation, commit
preparation, persistence, projection acceptance and lifecycle/progression failures
remain outside this rescue; uncertain durable outcomes still pause the owner.

Market quotes expose executable supply and demand, not all physical inventory.
In particular, a factory input market can hold stock with `seller=false`; those
inputs remain available for manufacturing but its quoted purchase stock is zero.
Trade settlement also checks seller/buyer eligibility independently of quotes.

## Monitoring and profiling

`GET /metrics` exposes process-local Prometheus text metrics through the existing
HTTP endpoint. It creates no browser session, queries no database and does not
activate the world. Configure an external collector to scrape it every 15–30
seconds; no collector or alerting service is provisioned by the application.
Counters reset when the process restarts. Scraping a hosted service may prevent
its hosting platform from suspending it, although game-time activity still follows
player connections.

Metrics use seconds for durations and fixed labels, excluding query text,
parameters, credentials and player/company IDs:

| Metric | Meaning |
| --- | --- |
| `tijara_database_query_time_seconds` | SQL execution time, from Ecto's repository query telemetry. |
| `tijara_database_queue_time_seconds` | Time waiting for a database connection. |
| `tijara_database_decode_time_seconds` | Result decoding time. |
| `tijara_database_total_time_seconds` | Ecto total query time, not whole transaction duration. |
| `tijara_owner_mailbox_depth` | Messages waiting for the owner, sampled every five seconds without calling it; zero when absent. |
| `tijara_tick_lag_seconds` | Lateness relative to the scheduled timer, measured when an active tick starts; excludes intentional interval and suspended time. |
| `tijara_conflicts_total{outcome}` | Actual retries, exhausted retry budgets, and failed conflict reloads (`retry`, `exhausted`, `reload_failed`). |

Operation durations/outcomes, snapshot build/reply-copy timings, Phoenix timings
and VM gauges are also exported. Histograms are periodically aggregated locally
even without an external scraper. `UseCases.Observation` is an application port
for retry observations; the composition root supplies `Infrastructure.Measurements`.
Domain operations contain no monitoring dependency. Detailed profiling remains
opt-in through the benchmark and profiling scripts.

## Command execution and atomicity

```mermaid
flowchart LR
  UI[LiveView or another transport] --> API[UseCases.Game]
  API --> Runtime[UseCases.GameRuntime port]
  Runtime --> Adapter[Infrastructure.GameRuntime and GameServer]
  Adapter --> Workflow[UseCases.GameCommands]
  Workflow --> Rules[Pure domain operation]
  Workflow --> Port[UseCases.CommandStore port]
  Port --> SQL[PostgreSQL adapter]
  SQL --> Commit[Atomic commit]
  Commit --> Projection[Committed read projection]
  Projection --> Notify[Revision publication and reply]
```

The adapter supplies credentials, time, identifiers and persistence context.
`CommandRequest` carries the original payload, request ID and fingerprint.
`GameCommands.run` authenticates the session, validates the payload, checks the
durable receipt, invokes
the domain operation, and commits changed state with its receipt and accounting.
The persistence adapter wraps the existing `GameStore` transaction rather than
introducing a second transaction around it.

The SQL transaction locks the world row and checks the ownership epoch. It writes
changed rows, lot records, journal entries, the command receipt and world metadata
together. No successful command acknowledgement or revision publication precedes
that commit.

Invalid or expired sessions return `:invalid_session`; non-map payloads return
`:invalid_command_payload`. `UseCases.CommandPayload` admits only explicit
string keys for the selected action and, for routes, the selected operation.
Unknown keys return `:unknown_command_fields`, including nil-valued keys, atom
keys and fields belonging to another action. Unsupported actions or route
operations return `:unsupported_command`. The envelope permits at least 12 keys
or all supported fields for that shape, whichever is larger; larger payloads
return `:too_many_command_fields`. Payloads over 4096 encoded bytes return
`:command_payload_too_large`. Authentication precedes admission; envelope bounds
precede field checks. Validation precedes invitation credentials, receipt lookup
and planning, including retries, and does not touch persistence. Domain rules
still validate required fields and values. Inventory tests require a schema for
every action and route operation.

The same schema is the browser's only field list. `GameLive.run/2` passes every
command through `CommandPayload.select/1`, which keeps the fields the submitted
action admits, so handlers hold no field lists of their own. A form with several
submit buttons may send its sibling actions' fields; they are dropped for the
action actually submitted. Handlers convert raw inputs such as minutes, dollar
amounts and freshness choices into domain terms. Those raw inputs and LiveView's
`_target` and `_unused_*` metadata are not admitted, so only converted values
enter the command or its receipt fingerprint.

A business rejection leaves the current state available and unchanged. An unrecoverable commit
failure stops normal world operation; an unexpected storage or domain exception
is classified by the adapter and also stops the world. A retry with the same
request and fingerprint returns the stored result; conflicting payload reuse
fails. Both the initial receipt check and a receipt discovered inside the
transaction use the same result-decoration path. Plaintext invitation credentials
remain outside durable receipts.

`CommandResult.committed?` distinguishes new commits from replay, so replay does
not increment the revision or publish a fictitious change. Seed, redemption, email identity, sign-out and simulation progression run through
`LifecycleCommands`. Both lifecycle and player workflows use `CommitExecutor`
for preparation, persistence, replay and acceptance. GameServer supplies clocks
and credentials, serializes execution, and publishes accepted outcomes. Lifecycle
domain exceptions use the same fail-closed classification as player commands.

Before splitting world transactions into smaller aggregates, explicitly resolve
cross-company trades, liquidity competition, cargo ownership and financial
conservation. A process-per-ship split alone would not solve those invariants.

## Query responsibilities and consistency

`UseCases.GameQueries` owns pure planning and display-data calculations:
destination comparisons, affordable trade limits, purchase estimates, cargo
market rows and ROI ordering, port cargo visibility, and consolidated/sorted
manifests. The infrastructure read adapter supplies the loaded catalogue.
LiveView owns selections, menus, formatting and layout, not these calculations.

`WorldProjection` is a typed public read model containing the map/public world
and market quotes for one committed revision. It is built on startup and replaced
after a successful state commit, before publication. Multiple snapshots reuse it.
A failed transaction never replaces it. The projection is disposable and is
rebuilt from authoritative state after restart; it is not a second source of truth.

Private projections are built only after validating the requesting session
against current state and wall-clock expiry. They are not stored in the shared
public projection. Query helpers consume the appropriate projection; filtering
in JavaScript or LiveView is not a privacy boundary.

Snapshots and voyage previews still execute through the owning GenServer. This
retains ordered, current reads without a second process, separate database or
eventual-consistency protocol. UI-side pure query transformations run outside
that mailbox. If load warrants independently served reads later, their access
control, revision consistency and failure behavior need explicit tests first.

This is lightweight CQRS with distinct command workflows and read projections.
It is not event sourcing: PostgreSQL entity state is authoritative, and the
financial ledger is accounting history rather than a replay log for all gameplay.

## Financial report reads and writes

`Journal` emits balanced accounting events without calling reporting code.
`CommitPreparation` applies their financial effects and accrues period totals
for commands, simulation, and lifecycle writes before the shared transaction.
Only a successful commit clears events and compacts closed report periods.

`ReportQueries` owns period selection, retention, eligibility and public-field
policy. Its `ReportStore` port is implemented by the PostgreSQL adapter. Queries
read one selected period in pages of at most 10 rows per list, apply owner scoping
in SQL, and verify world epoch/revision/clock in a read-only repeatable-read
transaction. Revision races re-plan and retry at most twice. SQL runs in the
requesting process after the world owner authenticates and prepares the query,
leaving the world mailbox free. Owner history has independent pagination and
excludes closed companies by default. An explicit owner-list selection includes
closed companies; the adapter applies it before both counting and paging.
Archived summaries stay in relational storage; only current quarter and year
accumulators are restored into world memory. Compaction never deletes archived
database rows.

The financial panel renders a prepared page. It requests data on opening, changing
selection, paging or explicit refresh; ordinary world ticks do not reload history.
A report read failure leaves gameplay available and offers a retry. The ledger
and summaries remain atomically committed; this is CQRS, not event sourcing.

## Change and verification rules

New code follows Clean Architecture, domain-driven design and command–query
separation as practised here. The rules below are requirements, not preferences.
Where a test enforces a rule it is named; a change that needs an exception updates
this section and the guard in the same commit, with the reason.

### Dependency direction (Clean Architecture)

- Domain code cannot depend on processes, storage, transport, logging or
  wall-clock access; operations receive time, identifiers and catalogue data. The
  strict `Boundary` configuration and the domain purity test enforce this.
- Application workflows depend on domain rules and persistence ports, not Ecto
  or Phoenix. Infrastructure implements those ports.
- Web code calls use cases only, never `Domain` modules. LiveView owns selection,
  formatting and layout, not game rules.

### Aggregates and invariants (DDD)

- Every table has one owning root. Only that module writes its rows, through
  named transitions; `test/docs/market_aggregate_boundary_test.exs` and the other
  boundary tests list the owners. A new table adds its owner there.
- Rules live in pure typed models (`Warehouse`, `VisitBudget`, `LiquidationPool`
  and similar). They never call `State`, `ReadState`, row codecs or world modules.
- `*World` roots never call `Services.*`. Coordinators in `Services` sequence
  roots; a root may call another root's reads and hooks without forming a cycle.
  `test/docs/automation_architecture_test.exs` enforces this and the
  coordinator dependency lists.
- A lower layer inside an aggregate receives loaded entities instead of calling
  back into its root, as `WarehouseWorld.Claims` does.
- A transition releases everything it invalidates (claims, orders, bids, budgets,
  requests) in the same candidate. Never add a reconcile sweep to command
  dispatch; tick passes check only clock-driven conditions. In test builds
  `TijaraTides.SettledCheck` verifies this after every command and tick; extend
  it when you add a transition-owned invariant.
- A root rereads the facts that decide a transition; it does not trust a value
  its caller computed. Mutations are explicit puts and deletes recorded in the
  `ChangeSet`; nothing infers a deletion from absence.
- Consequences that depend on what a transition touched read the declared
  `ChangeSet`, not a scan of the world (`DepartureFunding.settle_ships`,
  `OrderBookWorld.synchronize_changed`).

### Commands and queries

- Commands change state and return a minimal reply. Queries never write, and they
  read projections, not `State`.
- Queries format and select. A rule a query needs (a maximum quantity, a price,
  a fee, a duration, an eligibility check) is the pure domain function the
  command enforces, called from both sides. Add a contract test showing the
  offered value is accepted and one more is refused, as
  `test/tijara_tides/use_cases/warehouse_offers_test.exs` does.
- For deferred commands, accepting an instruction is only the first boundary.
  Test the unedited suggestion through its resulting fills, handling and
  departure under controlled conditions. Vary cash, retained cargo, freshness,
  funding commitments and source selection. Explicit player choices that wait
  remain separate from defaults intended to complete with the quoted resources.

### Cross-cutting concerns

- Logging, telemetry, authentication and failure policy live in
  `OperationBoundary`, `Observation` and `Authentication`, not in domain code.
- A raise or database constraint reachable from a tick or commit pauses the whole
  world. Validate player input in the domain with the same measure the
  constraint uses (for example code points, not graphemes), and keep invariant
  assertions that would halt a world in test-only seams.
- Column types are constraints too. PostgreSQL `text` and `jsonb` refuse U+0000
  and invalid UTF-8 even as a query parameter, so every client string that
  reaches SQL passes `ClientText.storable?/1` or a validator that implies it
  (player names, emails, command request ids). Command admission refuses any
  integer beyond 64 bits, and each player amount also has its own domain bound.

### Persistence

- Domain row codecs write complete rows. The adapter maps representation only; it
  never invents a domain value. Add a field with a domain default to the adapter's
  required list rather than giving it a fallback.
- Preserve command fingerprints and durable receipt results across refactors.

### Verification

- Prove atomicity, replay, failure behavior and privacy with tests, not only module
  naming. Existing PostgreSQL tests cover conservation, rollback, owner fencing,
  restart recovery and request replay. Workflow tests inject both replay paths and
  commit failures; browser tests cover the query-driven UI.
- When adding a guard or an oracle, delete one real behavior it protects and check
  that a test fails. A check that no test drives is not protection.

## Single-visit ship instructions

`Domain.Ship` and its internal `ShipWorld.VisitOrders` own private next-visit plans, partial-fill progress,
spending caps and cancellation. `Domain.Commands` dispatches creation and
cancellation through the existing receipt-protected command workflow. Successful
manual departure cancels waiting remainders and incompatible destination plans.
Simulation attempts instructions after fleet handling and market replenishment,
using the same `Trading.execute` operation as manual trades. A tick commits fills,
lot identities, ledger postings, instruction progress and notices together before
publication. Failed quantity probes are discarded pure state values.

`game_ship_instructions` stores typed relational rows with ship, company, cargo
and port references. Apply migration `20260908000000` before running this code.
Only authenticated owner projections include these rows. There are no separate
order timers or offline catch-up: retries use the existing suspended world clock.

`game_visit_plans` stores one private onward plan per ship/port visit independently
of cargo orders, enabling empty and sell-only legs. Both tables are created by
the initial instruction migration `20260908000000`; no intermediate instruction
schema is deployed. Conflicting instructions stay paused until explicitly
resolved. `instruction_onward` creates or updates the visit plan and its
outstanding buy instructions in one command transaction.
A successful departure consumes the current visit plan and removes plans for a
different next destination. Arrival suggests the saved onward leg in the UI;
manual departure remains the default. Visit plans persist `auto_depart` and a
waiting reason. After processing all cargo instructions, the same simulation tick
calls `Fleet.sail` for opted-in docked ships whose visit orders are filled or
cancelled. Handling, route availability, unpaid costs and fuel/canal funding still
apply. Departure, plan consumption, ledger entries and notices commit together;
failed persistence cannot publish or retain a departure. Failed departure checks
keep the plan for retry and emit a notice only when the reason changes. No cash
or cargo moves merely by saving a plan.

Container startup migrates configured storage before booting the supervision
tree. `Release` coordinates `Ecto.Migrator` through `SchemaMaintenance`: schema
changes serialize with world claims and fence earlier world epochs. Migration
failure prevents startup; migration-free restarts do not change world epochs
until the normal world claim.

## Repeating route orchestration

`Ship.RoutePlan`, behind the `Ship` root, validates private route templates and
materializes one visit at a time into `ShipWorld.VisitOrders`. Sale instructions finish
before loading targets
are evaluated against retained cargo. The existing trading and fleet operations
remain responsible for cash, cargo, handling and departure invariants.
`Ship.consume_departure` advances the route only after a successful departure;
failed commits cannot publish a new cursor. Paused routes emit no new fills or
automatic departures. Bankruptcy removes route configuration and pending visits.

`game_ship_routes`, `game_route_stops` and `game_route_rules` are typed relational
tables with foreign keys and bounded positions/quantities. They use the existing
fenced transaction and command receipt workflow. `GameQueries.route_editor`
prepares the owner-only editor model; the component formats it. No public world
projection contains route cargo targets, limits or budgets.

### Exception diagnostics

Caught server exceptions use Infrastructure.ExceptionLog to record their type,
message, and stack trace. Do not substitute a type-only or generic failure log.
The formatter redacts common credential formats, database row details, and
embedded values in pattern-matching exceptions; stack frames retain arity rather
than argument values. Never deliberately include credentials or request bodies
in exception messages. Process-exit payloads remain summarized because they can
contain complete GenServer requests. Expected validation failures remain normal
error results rather than exceptions.

## Ship aggregate migration

`Ship` is the root for hull, cargo, handling, voyage, route template and active
visit lifecycle. `record_purchase`, `record_sale`, `begin_voyage`, `advance` and
`retire` protect ship invariants. Trading and Fleet coordinate these transitions
with company/market changes and journals; they no longer write ship rows.
`advance` returns operating effects for settlement rather than mutating company
balances itself. `ShipClass` holds immutable hull definitions independently of
movement orchestration.

Handling transitions also own `handling_started_ms` and `handling_volume_l`.
`record_purchase` measures the purchased batches; `record_sale` measures the
removed batches, rather than the remaining manifest. Completion clears both in
the same ship write. The nullable columns preserve compatibility with older
active operations and catalogue-free legacy domain fixtures. Production commands
provide the catalogue and persist exact transferred volume. Owner-only berth
presentation reads these values and the shared capacity calculation; it never
reconstructs transfer size from the remaining manifest or changes gameplay time.

`Ship.RoutePlan` separates editable templates from `Ship.VisitOrder` snapshots.
`QuantityPolicy` represents fixed versus maximum intent; visit fills enforce
monotonic quantity and spending bounds. Route and instruction command entry
points go through `Ship`; the former top-level modules remain compatibility
facades. The architecture test forbids direct writes to ship-owned entity kinds
outside the Ship implementation. Bankruptcy invokes root lifecycle cleanup.

The relational mapper and read projections continue to use the established row
shape. `from_row`/`to_row` are adapters, and `from_world` assembles a ship and its
owned children. Route orchestration still accepts the world as its internal
coordination context: this is an incremental aggregate migration, not an
independently loadable repository for every operation. CompanyFinance and
PortCargoMarket ownership is described below. Persistence consumes explicit
row changes; the world lock, epoch fencing and atomic journals remain unchanged.
No schema migration or gameplay rebalance is required.

## Company finance aggregate

`CompanyFinance` owns company financial balances, loans, installments, operating
bills and sponsor pledges. Its `apply_entries` transition derives cash, reserved
cash, payables and trading profit from balanced integer accounting entries.
`post` saves those balances and records the same entries together; callers no
longer calculate a separate balance mutation. Reservations cannot be spent as
available cash, and settlement cannot overdraw reservations or payables.

Fleet and Trading coordinate financial settlement with Ship transitions inside
the existing atomic world transaction. `ship_operations` pays crew from free
cash, consumes fuel reservations and records unpaid operating bills. Loan and
company receivership rules reside in the root; guarantee coordination resides
in `CompanyFinanceWorld.Guarantees`. A guarantee belongs to its sponsoring company's
finances and references the beneficiary; it is not embedded in two aggregates.
`Finance` and `Guarantees` remain compatibility entry points.

The typed financial root can load its owned children with `from_world`.
Loan transitions and settlement operate on a loaded financial aggregate with its
owned children and explicit time/credit facts. The world adapter saves only those
owned rows. FinancialSettlement handles returned receivership effects; Credit
coordinates loan draws and repayments with guarantee obligations. Sponsorship
coordinates funded pledges with Account reinstatement. Aggregate implementations
cannot call coordinating services, enforced by an architecture test. This is not an independently
committed repository: the world writer, fencing and atomic ledger persistence
remain unchanged. No schema or financial-policy migration is required.

## Port cargo market aggregate

Each `PortCargoMarket` root is identified by a port/cargo pair and owns stock,
demand, buyer budget, supplier freshness batches and the production cursor.
`quote` derives the current bid and ask. `supply` releases available cargo and
creates or splits permanent lots; `receive_cargo` consumes buyer demand and
budget. Consumer purchases disappear into consumption; merchants retain stock.
Neither transition can oversell inventory or overdraw buyer demand or funds.

`replenish` removes expired supplier stock, replenishes raw production, and
recovers demand and budgets using the existing active-world cadence. Manufactured
supply remains finite and merchants never synthesize inventory. Trading
coordinates market transitions with Ship and CompanyFinance in the same world
transaction, so failed settlement cannot leave cargo or cash partially moved.
The world context supplies the clock; the application supplies lot identities; `Markets` remains
a compatibility facade. Persistence row shapes, pricing and replenishment policy
are unchanged, and no database migration is needed.

Architecture regression tests prohibit direct financial, market and ship entity
writes outside their owning implementations. Generic state adapters remain
internal. These guards supplement invariant and transaction tests; they do not
make aggregates separate processes or independently committed units.

## Account aggregate

`Account` owns account identity, company association, device sessions, invitation
quota and lifecycle, verified email credentials, bankruptcy history, suspension
and reinstatement. Its typed root exposes current state and owned children via
`from_world`. `AccountWorld.EmailIdentity` handles credential requests, redemption and
delivery state; transport, hashing and sending mail stay outside the domain.
`Accounts` and `EmailIdentity` remain compatibility facades.

The Bankruptcy service closes the insolvent company's finances, then calls
`Account.record_bankruptcy` to detach that company, append its history exactly
once and apply account suspension. Recent-history counting and restart cooldown
queries belong to Account; lending policy remains in CompanyFinance. Account
reinstatement requires a pledged guarantee from the original sponsor for that
beneficiary. Guarantee funds remain owned by the sponsoring company's finances,
so a failure records the escrow it consumed instead of spending it: the closure
names the guarantee and the debt it must cover, and the sponsor forfeits from
its own books when that company next settles. Each of these transitions writes a
single company, and all of them still commit in one atomic world transaction.

Company attachment validates ownership and exclusive active membership.
Invitation accrual stores one `game_invitation_progress` checkpoint per earning
account. `Account.InvitationProgress` computes an exact integer base-two
logarithm of the operating-company count for the earning duration;
`AccountWorld.InvitationAccrual` counts companies without a closure timestamp
once per observation and supplies economic activity, financial health, current
duration and remaining capacity facts. Forecasts call the same duration rule.
Commands observe only affected owners; world ticks observe all accounts after
settlement and invitation expiry. Quota and progress commit with the same
fenced world transaction. A qualifying economic action starts or extends
activity for the current earning period. Population changes preserve progress
and existing activity deadlines; subsequent observations use the new threshold.
Zero-day earning fills remaining capacity only with qualifying activity or an
existing valid activity window, never merely company formation. Partial
progress resets after inactivity, financial trouble or company replacement;
available plus outstanding invitations are capped at three. New checkpoints
begin with the first qualifying action, without translating wall-clock activity
history or backdating awards. The invitation-progress migration adds this
bounded state. The dynamic-period migration removes the fixed two-day SQL
progress cap while retaining the nonnegative constraint; the domain bounds
observed progress against the current period.

Invitation commands reload current account state so stale snapshots cannot
restore spent quota. Expiry restores unused quota only once. Verified email
binding prevents identity and session reassignment across accounts. Delivery
acknowledgements update current credential rows, preserving redemption that
happened after dispatch. Existing wall-clock credential expiry and active-world
invitation expiry are preserved.

Account commands still use the shared world context to enforce unique email
ownership, invitation redemption and company-name uniqueness across accounts.
Seed invitations and anonymous email requests exist before an account does;
they are handled by the same identity lifecycle implementation rather than
attached to a fictitious player. Account is not a separately committed service.
An architecture regression test guards account-owned writes, alongside the
existing Ship, CompanyFinance and PortCargoMarket guards. Relational tables,
world fencing and wire shapes are unchanged; persistence uses explicit changes. No migration
or authentication-policy change is required by this extraction.

## Mutation API hardening

Ship and PortCargoMarket row stores are private. Coordinators call named
transitions that reload current rows and validate the operation before saving.
Reporting restores its own baseline; application commit preparation no longer
merges entity maps. Architecture checks cover public row-store exposure and
application-layer generic mutations in addition to entity ownership checks.

## Cross-aggregate services

`Services.CompanyFormation`, `Services.TradeSettlement`, `Services.Bankruptcy`
and `Services.AutomatedVisits` coordinate the named roots in a single world
transaction. Automated visits submit trades and departures, then ask Ship to
record progress; they do not write child rows. Bankruptcy asks CompanyFinance to
close financial obligations, Ship to cancel automation and Account to record the
personal consequences. Compatibility facades retain existing callers. No service
commits independently or publishes intermediate results.

## Explicit persistence changes

`State.put/delete` record touched row identities and explicit deletions with a
monotonic mutation sequence. `GameRows` consumes that change set in dependency
order and still updates only changed SQL columns and cargo locations. It no
longer discovers writes by comparing every entity in the world. Journal events
and new lot identities remain append-only transaction payloads. Pending changes
are cleared only after successful acceptance; discarded probes do not mutate
the original state. Reporting compaction is cache eviction and emits no delete;
notice pruning emits actual deletions. Maintenance and tests must declare row
writes through the mutation API rather than editing entity maps directly.

## Scoped settlement and reconciliation

Command-time financial settlement targets the acting company. A derived ownership
index locates its loans, installment bills and guarantees without scanning all
companies' children; load rebuilds the index and declared writes maintain it.
The index is not persisted and cache eviction removes index entries without
issuing database deletions. World ticks still settle all companies deliberately.

Commit reconciliation covers companies affected by row changes (including former
and new owners) and pending journal entries. Startup and recovery reloads
reconcile the entire world's current state against stored ledger balances plus
the accrual buffer. Their cost follows current holdings and obligations rather
than lifetime journal size. Historical comparison is available through
`Release.audit_ledger/0`, in one repeatable-read, read-only transaction with a
120-second maintenance budget. It neither claims an epoch nor pauses or writes
the world. A concurrent posting cannot produce a false disagreement between
historical totals and current balances in that snapshot.

Out-of-band current-state corruption is detected by the next affected commit,
startup, recovery reload or explicit audit. Historical-only damage is detected by
the explicit audit, rather than every restart. Operators run it after accounting
migrations and database restores, and before accepting those changes for service.
Ordinary migrations do not implicitly run a historical scan. SQL writes, journals,
reconciliation and receipts remain one transaction under the world lock. No
database migration or separate checkpoint table is needed for this policy.

## Aggregate integrity checks

Ship sales accept cargo identity and quantity, not caller-supplied replacement
holds. The root creates lot splits and returns removed cargo for settlement.
Test persistence audits actual row differences against the declared change set
before acceptance and cache eviction. This deliberately expensive check is off
in production. Domain purity checks also prohibit ambient clocks, I/O,
configuration access, randomness and process-global state.

## Financial action projections

Loan summaries include repayment/recast eligibility and integer-cent bounds from
CompanyFinance.LoanActions, also used by loan commands. Sponsor candidates carry
pledge bounds and eligibility; credit summaries indicate whether a guarantee is
required. Presentation converts units and formats controls, without independently
reimplementing financial authorization. Action projections are derived from
current cash and obligations, never stored as loan terms.

## Active identity cache and retained history

Normal server startup loads live device sessions, issued invitations, recent
email rate-limit records, pending deliveries, and the ten most recent link/invite
records per account. Successful acceptance prunes the same identity cache at
most once per minute. Issued invitations remain until expiry processing restores
quota. Cache eviction never deletes durable history or declares SQL writes.

Lifecycle commands restore relevant historical credentials through the
CommandStore read-through port before executing domain rules. Every store
implements it; one with nothing to reconstitute returns the world unchanged, so a
missing implementation cannot masquerade as an empty lookup. This preserves
redemption retries, request-ID retries, and device reuse checks after eviction or
restart. Sign-out is excluded: a revoked session cannot be recreated, so reading
one back buys nothing. Reconstituted rows form the transaction's baseline, not
new writes. Direct maintenance claims omit the wall-clock filter by default.

Derived indexes cover owner, account, email and credential lookups; mutations,
reconstitution and eviction maintain them. They are not relational replacements
or separate sources of truth. `scripts/benchmark-state.exs` measures isolated
snapshots, email requests and commit preparation with 1,000 companies and 50,000
old email records, both before and after cache compaction. It is not a fleet or
concurrent-client load test. World ticks and public projection rebuilds remain
global; closed loan history remains loaded. Further pruning or partitioning must
preserve financial reconciliation and should follow measurements of those paths.

## Web-to-application boundary

TijaraTidesWeb depends on UseCases, never Infrastructure. `UseCases.Game` is its
application entry point; `GameRuntime` declares the runtime capabilities it needs.
The composition configuration binds that port to `Infrastructure.GameRuntime`,
which supplies OTP gameplay ownership, presence, credentials, readiness and
exception logging. The adapter preserves the existing caller process for presence
monitoring and subscriptions, and existing command authorization, receipts and
commit handling remain authoritative. Pure UI calculations call
`UseCases.GameQueries` directly with explicit catalogue data.

The compiler enforces the dependency direction; web tests can substitute the
runtime port without starting a game owner or connecting to PostgreSQL.

Financial child persistence consumes explicit transition mutations. Omitting a
child from a loaded root is never interpreted as deleting that row. Paid bills
and cancelled installments emit named deletions; writeback validates ownership.
The transaction's ledger reconciliation remains necessary: an incomplete load
can still make a financial calculation inconsistent, and must not be committed.

Ship holds contain `Ship.CargoBatch` values. CompanyFinance loads typed `Loan`
and `Installment` children and explicit company fields rather than a `details`
bag. Child transitions use named fields; row adapters encode their output for the
existing relational tables and wire projections. Loan/installment decoders reject
missing and unknown fields; cargo decoding rejects unknown fields and validates
its required quantity and good. Pure planning fixtures may omit lot metadata,
while durable cargo still receives permanent identities from CargoLots. Structs
improve field checking but are not a static proof of round-trip correctness;
strict decoding, mutation audits, and round-trip tests remain complementary.

## Game presentation components

GameLive owns shared selection, navigation, command submission and refreshes.
`GameUI.AccountPanel`, `PortsPanel`, `FleetPanel`, `MapPanel` and `CargoPanel`
render explicit assigns as stateless function components. FleetPanel composes
MapPanel to preserve the three-column layout. Existing DOM IDs, event names and
client hooks remain stable; splitting presentation does not introduce independent
component state or extra subscriptions. Shared formatting lives in
`GameUI.Presentation`; financial authorization remains in the application/domain.


## Operation logging and telemetry

Infrastructure operations use `Operation.run/2` around player commands, lifecycle
commands, active-world progression, and email delivery. The wrapper emits start,
stop, and exception events under `[:tijara_tides, :operation]`, with a generated
per-invocation correlation ID and monotonic duration. It preserves callback results
and re-raises failures with their original stack; existing adapters still decide
whether to pause the world or retry delivery.

`OperationLogger` attaches once at application startup and owns the shared logging
policy: successful operations at debug, returned errors at warning, and exceptions
or halted operations at error. Durations are also available as telemetry metrics,
tagged by operation and outcome (or exception kind), never by correlation ID.
Correlation IDs are scoped to Logger metadata and restored after each operation.
They identify individual executions, not retries of the same client request.

No arguments, request payloads, credentials, or returned values enter operation
events. Exception messages and argument-free stacks use `ExceptionLog` redaction;
exit and throw payloads are withheld. Existing startup, readiness, query, and poll
health diagnostics remain explicit. This is boundary instrumentation rather than
function weaving: domain rules and application use cases remain free of logging
and telemetry dependencies.


## Lot identity allocation

Permanent lot IDs retain the `lot:<number>` format. A PostgreSQL sequence allocates
numbers across worlds independently of the world row. The migration preserves
existing IDs and starts above existing numeric lot IDs and at or above every
stored next-ID counter. Rollbacks can leave gaps; numbers do not encode counts,
world time, or commit order.

`CommandStore.allocate_lot_ids/2` is the application port. `LotAllocation` runs
pure domain operations with a supplied ID list, fetching batches only when that
list is exhausted and rerunning from the unchanged input. Commands, progression,
and initialization use this path. No persistence, delivery, or publication may
occur inside the retried callback. Unused IDs stay in the accepted in-memory world and are reused by later operations.
They are not persisted; a restart safely abandons any unused sequence numbers.
Standalone domain simulations use deterministic `local-lot:` IDs instead.

This removes the lot counter from persisted world state. The world lock still
protects settlement, accounting, receipts, and revision publication.


## Market optimistic concurrency

Each port/cargo market has a persisted `version`. The persistence adapter compares
and increments the loaded version before updating an existing market or its
freshness holdings, including batch-only changes and deletion. A mismatch aborts
the entire transaction with `:market_conflict`. Stock, demand, budget, production,
and batches share this check. New markets start at version zero; primary-key
uniqueness protects competing creation.

Loaded versions are adapter concurrency metadata (`market_versions`), separate
from economic domain fields. Commit preparation computes the next versions for
actual changed markets; they enter the live cache only after successful commit.
The shared world lock and atomic financial settlement remain in place. Market conflicts trigger at most two reload-and-replan retries. Reload reads a
repeatable-read snapshot, checks the existing ownership epoch without claiming
it, and rebuilds the entity index and market versions. Identity rows use the same
wall-time retention filters as startup. The application restores the bounded
notice index without mutating durable rows, including when retries are exhausted
or the new plan is rejected. Player commands repeat
authentication, receipt checks, and all domain validation. Clock advancement
retains its original target, so a newer snapshot cannot cause double progression.

After retry exhaustion, the latest snapshot replaces the cache and player
commands return `market_busy`; progression stays active and retries on its next
tick, retaining elapsed time not yet applied. A replanned business rejection or
receipt replay also refreshes the cache without fabricating a new commit. Storage
failures and ownership loss still halt operation. Initialization uses the same
bounded retry policy but cannot expose a world whose initialization never commits.
Independent writers still require the existing cross-root settlement guarantees.

## Single-company guarantee settlement

A guarantee row belongs to the sponsoring company, so only that company's own
transaction writes it. A beneficiary's bankruptcy records the escrow it consumed
— the guarantee identifier and the debt it must cover — on its own closure row
and never touches the sponsor. Repayment likewise only clears the borrower's
loans. Each guaranteed loan records its guarantee ID on the borrower-owned row;
borrowing does not write the sponsor's guarantee. The sponsor's settlement reads
those linked loans and the bankruptcy closure and forfeits or
releases the escrow from its own books. The closure names the guarantee rather
than matching on time, so the prior bankruptcies that made a beneficiary need a
sponsor never resolve a live pledge.

Escrowed cash leaves spendable balance when pledged, so deferring settlement
cannot let a sponsor spend what it already owes, and the ledger reconciles
throughout the window: the escrow balance matches the still-pledged guarantee
until its sponsor closes it. Known refunds settle before the sponsor's bills and
foreclosure checks, so refundable escrow can clear arrears before bankruptcy.
Sponsor views report the settlement a pledge is
already owed, so a pending forfeit or release is visible before it is applied.
One transaction may now move a unique key between rows — releasing one escrow
while pledging the next — so persistence writes existing rows before inserts.

This removes the last domain operation that wrote two companies' books in one
transaction. Cargo ownership and financial conservation still span the Ship and
CompanyFinance roots, so a per-company writer boundary remains the open design
question rather than a mechanical change.


Existing active guarantees are migrated from the legacy `borrower_company_id`
marker to borrower-owned loan links. That legacy marker remains for migration
compatibility but no longer drives live settlement or receives draw updates.
An unused pledge has no linked loans and cannot be released as an empty loan set.

## Background music

Background music is client-side presentation. The server stores no music state
in the world: GameLive records the player's latest explicit ship or port focus
and renders the resulting musical context as data attributes, and
`TijaraTidesWeb.Music` decides whether the client may play at all. Playback
requires the `TIJARA_MUSIC_ENABLED` flag, real Ogg files rather than Git LFS
pointers, and listening approvals in `priv/music/approvals.json` that still
match the manifest's source and output hashes, entry offsets and playback
recipe. The result is computed once per boot. A disabled soundtrack logs one
info line; an enabled one that cannot play logs a warning naming every reason.
`scripts/prepare-music.py` writes the manifest and audio but never the approvals
file. The soundtrack is served from `priv/audio` by its own `Plug.Static` at
`/audio`, outside `phx.digest`; only a served recording is labelled `audio/ogg`,
so a missing one is an ordinary 404 page. The release image leaves out the test
soundtrack in `priv/audio/fixtures` and `priv/music/fixtures`.

`music_focus` holds `{:port, id}` or `{:ship, id}` and changes only on
successful explicit events: `port`, `auction-port`, `first-ship-port`, `ship`
and `inspect-ship`. Automatic `selected_port` changes never touch it, refreshes
retain it, and a focused ship that leaves the accessible view falls back once to
the selected port. The `#music` element's data attributes carry a port context,
or a voyage's ship, origin, destination and weather-aware progress from
`GameQueries.voyage_progress/2`.

## Localization boundary

[Localization](localization.md) keeps catalogs, formatting and per-process locale
selection outside Domain and UseCases. Account locale is persisted domain data;
notifications carry stable codes and arguments rather than translated text. Web
and email render those values using the shared presentation boundary.

## Berth transitions

Ship exposes named queue, grant, handling admission, release and pending-trade
operations. The coordinator cannot assign arbitrary berth fields. Handling
completion retains admission; arrival joins the queue. Releasing or cancelling
cannot interrupt committed handling. Persisted column names remain adapter data.

`PortBerths` owns a per-port admission model (capacity, holders and FIFO tickets).
It returns grant/release/retry decisions without writing ship rows. The service
supplies trade eligibility and applies named Ship transitions in the same world
transaction. Immediate trades use the same capacity model. No separate port
process or eventually consistent grant store is introduced.

Route execution reads typed `RouteHeader`, `RouteStop`, `RouteTarget` and
`VisitPlan` children, with explicit field decoding and validation of phases,
positions, quantity policies and departure flags. Row encoding remains at the
world-state boundary so PostgreSQL and transport formats do not change. New or
missing persisted fields fail explicitly rather than disappearing on a save.

CompanyFinance owns typed operating bills and guarantees alongside loans and
installments. Bill payments cannot exceed the amount owed; a guarantee can settle
only once and cannot forfeit more than its escrow. Their codecs preserve all
persisted fields and reject unmapped data before it can be overwritten.

## Architectural regression checks

Deterministically seeded workflow tests exercise mixed trading, waiting,
cancellation and sailing, checking capacity, reservations, balanced postings and
inventory value after every action. Generated route-edit sequences check cursor
validity and preservation of physical work. Port admission tests enumerate
eligibility combinations to verify capacity and FIFO ordering. Fixed seeds make
failures reproducible; these complement database receipt/reload and reconciliation
tests rather than replace them. Boundary tests prevent generic berth mutation
from becoming public again and keep admission decisions in the port model.

Warehouse leasing uses a typed `Domain.Warehouse` root with typed cargo batches.
Only WarehouseWorld mutates warehouse rows. Transfer orchestration calls Ship and
CompanyFinance operations, and records handling expense without changing cargo
cost basis. Leases and cargo locations share the existing atomic world commit;
read-side warehouse controls are projected through `UseCases.GameQueries`.

## Auction and order transition ownership

`Auction` validates new lots and owns revision, cancellation and sold/unsold
closure. `AuctionWorld` checks world-wide identity uniqueness before registration. Revision locks at opening; settlement requires the closing time, a price
at least equal to the reserve and a winning bid that covers it. Closed auctions
cannot transition again. Cancellation remains available during bidding when
backing is lost. There is no general auction save API.

`OrderBook` accepts only new orders and owns amendment, cancellation and fills.
Reductions and expiry-only amendments preserve priority; increases and repricing
reset it. Fills require the current remainder and cannot be zero, negative or
larger than that remainder. Services continue to validate authorization and
coordinate backing, escrow and cargo in the same atomic world transaction.
Root contract violations raise for programmer errors; ordinary command
rejections retain their existing tagged results.

## Focused runtime ports and query implementations

`GameRuntime` covers gameplay; `IdentityRuntime`, `PresenceRuntime` and
`OperationsRuntime` cover credentials, the ephemeral roster, and diagnostics
respectively. The composition root configures `game_runtime`, `identity_runtime`,
`presence_runtime` and `operations_runtime` independently. They currently share
one infrastructure adapter, while a consumer can substitute a narrow adapter
without implementing unrelated capabilities. `UseCases.Game` preserves the
transport-facing API.

`GameQueries` retains authenticated snapshot/preview construction and delegates
its existing query API to `MarketQueries`, `AuctionQueries`, `ExchangeQueries`,
`WarehouseQueries` and `ShipPlanningQueries`. Ship planning explicitly owns
route/visit editor preparation and draft defaults. Market estimates remain
shared pure calculations; neither estimates nor prepared editor options authorize
writes. These implementation modules stay internal to the application boundary.


## Typed auction bids

`Auction.Bid` contains typed terms and priority rules without world-state access
or row conversion. `Auction.BidRows` is the codec at the existing world-state
boundary; it preserves the seven persisted fields and rejects unmapped or missing
fields. Other roots still use their existing row representation: this is an
incremental separation, not a change to the world transaction or database schema.

`Auction.prepare_bid` validates the bidding window, reserve, seller exclusion
and bidder caps against typed children and supplied admission facts. `AuctionWorld`
supplies current world-wide identifier occupancy and the company bid count. It preserves priority when the amount is
unchanged and produces proposed terms without mutating state. After securing cash
and warehouse backing, the service calls `accept_bid` or `replace_bid`.
Replacement requires the previous accepted terms; withdrawal and invalidation
likewise reject stale bid snapshots. Reconciliation may invalidate a bid at close,
while voluntary withdrawal is locked at that point.

Simulated bids use a separate due-only recording operation on player consignments.
They cannot overwrite accepted bids or enter through ordinary player acceptance.
Their valuations still obey the service's finite market demand and budget checks.
The service coordinates escrow release, cargo movement and settlement in the same
atomic commit. Public and private projections retain their existing wire shapes,
including sealed amounts until closing and historical bid retention.


## Auction root migration

Auction is the first complete root migrated away from the world row representation.
Its state includes typed `Bid` children keyed by bid ID. Lifecycle and bid operations
accept that root plus explicit time/admission inputs and return a typed root or an
`Auction.Transition`. They neither read the world nor call a row codec.

`AuctionWorld` is the transitional in-memory integration adapter. It loads the
complete auction and its bids, obtains current cross-auction facts, invokes a
named root operation, and records the resulting changes in the existing world
`ChangeSet`. `Auction.Rows` and `Auction.BidRows` encode the unchanged relational
fields. The adapter remains pure and inside the domain boundary because existing
simulation and settlement services still operate on world state; it is not a new
SQL repository or transaction boundary.

A transition lists bid additions and removals explicitly. A missing bid in a
returned root is never interpreted as a deletion. Voluntary withdrawal,
reconciliation and closed-history pruning remain distinct operations; changing
an auction's status preserves its historical bid rows. Every write still joins
the same world transaction with warehouse reservations, escrow, cargo and ledger
postings. Persistence ownership fencing, receipts, retry/replan and publication
are unchanged. No schema migration or database reset is required.

Services and projections use `AuctionWorld` for world integration; `Auction` is
the standalone business model. Direct root tests require no world map, repository,
process or catalogue. Integration tests cover explicit mutations and bid retention;
existing PostgreSQL scenarios cover persisted bid/reservation reload and ledger
reconciliation. Dependency checks keep world access and codecs out of the root.
Other roots retain their existing representation until migrated individually.

## OrderBook root migration

OrderBook owns typed order admission, amendments, fill validation and price-time
ranking without world access or row conversion. Full fills return an explicit
removal decision; partial fills preserve priority. OrderBookWorld loads current
orders (including the complete snapshot used to reject stale fills), supplies
clock, revision and identity facts, and records changes through State. OrderBook.Rows
encodes the unchanged order schema. Public depth and trade-history projections
remain in the world adapter. Settlement still commits in the atomic world transaction.

## PortCargoMarket root migration

PortCargoMarket now owns typed freshness batches and operates without world
access or row conversion. Its Lots value contains only the clock, available
lot identities and newly allocated lineage records. It reuses the existing
allocator and exhaustion signal, preserving retry behavior and permanent split
identities. Catalogue maps remain reference data supplied to the rules.

PortCargoMarketWorld loads roots through PortCargoMarket.Rows, supplies scoped
allocation values, appends new lot records, and records named market transitions
through State. It converts typed outgoing cargo and quote batches back to their
existing consumer representations. Stock, demand, budgets, production cadence,
SQL schema and the atomic settlement transaction are unchanged.


## Ship root migration

Ship hull, cargo, voyage, berth and pending-trade transitions now operate on the
typed root without world access or row codecs. Ship.Rows and Ship.CargoRows
preserve the existing persisted representation, including omitted optional
berth/voyage fields. Ship.Lots supplies a scoped clock and allocation cursor;
splits keep original costs, expiry and permanent parent lineage.

ShipWorld loads current hulls, supplies clock/allocation inputs and records named
transitions through State. Ordinary hull writes leave route and visit rows alone.
Cancellation and retirement delete child rows explicitly; retirement checks the
fully loaded automation snapshot before removing the hull. Cargo, cash, journals,
receipts and retries still participate in the same atomic world transaction.

Route and visit workflow orchestration remains in ShipWorld.RoutePlans and
ShipWorld.VisitOrders. Ship.RoutePlan is now just the typed snapshot. This pass
does not redesign route editing or instruction scheduling; their existing child
codecs and world-oriented workflows remain a further migration opportunity.


## Warehouse root migration

Warehouse now contains typed cargo and reservation children. Rent accrual,
partial-release refunds, renewal rollover, spoilage, clearance valuation and
reservation allocation operate without world-state access or row codecs.
Warehouse.Transition returns the updated reservation snapshot together with
explicit upserts and deletions; missing children alone never authorize deletion.

WarehouseWorld loads the current lease and claims through Warehouse.Rows and
Warehouse.ReservationRows. It supplies clock, pool utilization and owner-validity
facts, records changes through State, and coordinates ship handling, finance and
notices. Warehouse.Lots carries the scoped allocation cursor and new lineage
records. Fresh cargo selection retains expired lots for normal spoilage accounting.

Command ownership checks, payment orchestration and cross-root transfer admission
remain in the world adapter. The existing lease/reservation schema, renewal prices,
FIFO reservation priority and atomic world settlement remain unchanged.


## Port berth world access

PortBerthsWorld loads port fleets and supplies the current clock and capacity.
PortBerths builds queue models from supplied fleet snapshots and makes FIFO and
immediate-admission decisions without world access. Snapshot rows remain the
input representation; this separation does not change berth rules or storage.
Loading all ports still groups the fleet in one pass, and immediate admission
still avoids sorting the queue. ShipWorld records the resulting ship transitions
inside the existing atomic world transaction.


## Account root migration

Account lifecycle rules now operate on typed accounts and bankruptcy events with
explicit time and admission facts. Quota changes, company attachment, suspension,
reinstatement, verified email changes and locale selection do not read world
state or encode rows. Account.Rows preserves the locale fallback and existing
account schema; Account.BankruptcyRows preserves closure and guarantee history.

AccountWorld supplies current company, session, email-collision and sponsor facts,
records named transitions, and coordinates notices. Invitation redemption,
authentication and identity-history cache management remain in that adapter;
email credential workflows live in AccountWorld.EmailIdentity, while address
normalization remains a pure Account.EmailIdentity rule. Session and email
workflow snapshots retain their current row representation in this pass.

Wall-clock session expiry remains distinct from world-clock invitation expiry.
Cache compaction still evicts rather than deletes durable history, read-through
restoration remains non-mutating, and all accepted identity and lifecycle writes
remain in the existing atomic world transaction.


## CompanyFinance root migration

CompanyFinance executes loans, interest accrual, ordered bill settlement and
receivership on typed balances and children. Its Transition context holds only
one financial root, clock and explicit effects; it does not construct a world,
build an EntityIndex, invoke State or round-trip children through row codecs.
Fractional interest carry, oldest-bill ordering, reservations and integer-balanced
journal entries retain their existing rules.

CompanyFinanceWorld loads current balances, open loans and explicitly addressed
settled loans. It encodes declared child writes, checks ownership and posts journal
events and notices within the shared world transaction. Omitted history never
implies deletion; a named repaid loan remains available for idempotent repayment.
Receivership explicitly loads all affected loan history before closing it.

Cross-account credit facts, projections and sponsor guarantee workflows remain
in CompanyFinanceWorld and CompanyFinanceWorld.Guarantees. CompanyFinance.Rows
encodes the unchanged company schema; existing child codecs stay at the adapter
boundary. No database or transaction-boundary migration is involved.

Expired leases use `WarehouseLiquidationWorld` for durable accounting transitions
and `Services.WarehouseLiquidation` for sales coordination.
`Services.WarehouseLeases` runs the warehouse tick phase: each lease's term in
`WarehouseWorld`, then liquidation preparation, spoilage or receivership
clearance, then sales. It also prepares the pool before pricing an award
replacement. Warehouse allocation and cargo remain owned by `WarehouseWorld`, and
claims by its lower layer `WarehouseWorld.Claims`, which receives loaded leases
and never calls back into the root; standing fills remain owned by
`Exchange`/`OrderBookWorld`, and auction terms/results by `AuctionWorld`.
Reservation freshness is reconstructed from the auction's immutable expiry. The
pure warehouse model computes virtual FEFO allocations before releasing actual
batches, so cancelled lower-grade lots cannot consume stock promised to another
auction. Proceeds use existing reserved cash until the pool completes; all stages
share the existing `CommitExecutor` transaction and ledger checks.

## Automation reservation ownership

`AutomationWorld` owns linked-order cycle records, visit budget reservations and
departure funding requests. `LinkedOrders` coordinates route targets with the
OrderBook and Warehouse roots: remote fills become exclusive ship stock claims,
berth handover closes the standing remainder, and target edits update both
backing and the uncommitted visit atomically. Warehouse cargo stays owned after
a claim is released. The service never writes another root's rows directly.

`RouteEditing` coordinates route edits, linked demand and visit funding; the Ship
world adapter applies only the route transition. Command dispatch calls
`DepartureFunding.manual_sail` to reserve configured visit budgets before the
lower-level `Fleet.sail` operation. Fleet never invokes the funding coordinator.
`LinkedOrders` invokes Exchange to manage demand; Exchange invokes only the
lower-level `RemoteOrderSettlement` eligibility and claim hooks. Similarly,
`LiquidationSettlement` owns occupancy and sale hooks used by Exchange, while the
liquidation coordinator owns cancellation, sale sequencing and completion.
These hooks apply synchronously to the same candidate, before its atomic commit.

`DepartureFunding` coordinates Finance, Fleet and Automation roots. It checks
current requirements, settles arrears, allocates affordable requests in waiting
order, and atomically converts one bounded accumulation into ordinary voyage
and purchase reservations. The Account root owns the global policy; the Ship
root owns configured stop budgets and completion of each route visit. Commands
and ticks use these same transitions. The ledger verifier and SQL transaction
validate the final combined candidate before publication.

### Transition-owned releases

A transition releases what it invalidates in the same candidate; commands do not
sweep the world afterwards. Receivership withdraws the company's standing orders,
open bids and non-auction warehouse claims. Ship disposal releases the ship's
manual claims, and route edits release the claims of removed stops.
`DepartureFunding` coordinates each ship transition with funding consequences:
route edits, budgets, sailing, rerouting, onward changes, instruction
cancellation and expiry, and wait timeouts. It revalidates budgets and departure
requests only for the ships whose rows that transition declared changed. A policy
change re-prices the company's waiting requests in place, keeping their waiting
age and returning accumulation above the new requirement. Readiness also depends
on handling, berths and pending orders, so allocation rechecks a request when it
uses it.

Sell-order portions are derived from the warehouse FEFO allocation. The order
book re-derives them from the warehouse and claim changes that a command or fill
declares, for any owner, in the same transaction. The remaining tick passes
check only clock-driven conditions: order expiry and freshness decay, auction
closes, lease expiry and spoilage. They no longer re-check ownership, stops,
orders, bids or receivership. An architecture test keeps reconcile sweeps out of
command dispatch. In test builds, `TijaraTides.SettledCheck` runs after every
command and tick through a compile-time seam and fails when a transition leaves
state that it should have released. Other builds compile the seam out, so the
check cannot halt a world.


### Weather and voyage pauses

`WeatherWorld` owns at most one durable current storm row per geographic sector.
The pure `Weather` model derives deterministic windows and partitions supplied
sea geometry. `Services.VoyageHazards` reconciles warnings and calls the named
`ShipWorld.apply_weather` transition before fleet cost settlement. Only the
Ship root changes accepted path, forecast and arrival terms. Its pause timeline
is the shared authority for navigation, fuel and crew settlement; read-side
helpers use that same motion function. Ship rows snapshot the weather model,
and legacy voyages activate it prospectively, preventing historical weather
from rewriting completed movement. Forecasts also store their announcement
cutoff; protection pricing uses departure time when reading older forecasts
without it. All weather and fleet changes commit with the world clock in the
existing atomic tick transaction.

### Pirate zones and campaigns

`PiracyWorld` owns `piracy_campaigns`, at most one announced or running
campaign row per zone. The pure `Piracy` model derives campaign windows from
the catalogue seed; every rule that depends on a campaign calls
`Piracy.campaign_active?/3` at the time in question, and the rows are a public
projection read by queries and by `VoyageHazards` for campaign notices.
`VoyageHazards` refreshes weather and the projection before movement on every
tick; `Simulation.initialize` refreshes both at startup. `GameCatalogue.all/0`
merges the `:piracy` runtime configuration and validates the model before the
server starts.

`GameCatalogue` prepares an immutable piracy crossing index when the generated
catalogue is compiled. `Piracy.crossings/2` reuses its exact path partitions only
when the path coordinates and zone polygons match. Changed runtime polygons,
historical voyage polygons and uncatalogued diversion paths use the same pure
geometry calculation. Tuning, private attack rolls and weather-dependent prices
remain live calculations. The derived index is excluded from public catalogue
data and durable voyage models. The destination planner retains caller-owned
piracy and weather geometry across ticks, keyed by exact paths and polygons.
Current tuning and time remain separate from those partitions. Uncatalogued
weather paths fall back to the pure geometry calculation; derived weather
partitions are excluded from the forecast's durable model. LiveView runs the
planner asynchronously. A lightweight comparison query provides the initial
port rows and cargo columns without geometry or voyage planning. Completed
estimates remain visible for the same owner, hull, departure port and catalogue
grid while a refresh runs; they are replaced together with the newly computed
ranking. Obsolete completions are rejected by generation and exact planning
inputs. Pending world updates coalesce without restarting the expensive initial
geometry preparation.

`ShipWorld` owns the nullable voyage `piracy` snapshot: model, protection,
pending crossings, current-path crossing identities, private rolls, resolved
records and absolute-time incidents. The salt remains in server configuration;
departure precomputes each roll and attack fraction, and neither the durable
model nor public definitions contain the salt. Owner projections omit the model
and pending roll/fraction data. Legacy voyages remain exempt until diverted.
Diversions retain resolved records and incidents, and identify the occupied
crossing by its path interval and index. A pending continuation keeps its roll
and remaps the remaining relative attack position onto the new interval,
retaining storm suppression already earned; a resolved continuation stays
resolved. New entries allocate new indices, including re-entry into a
previously resolved zone. A current incident forbids diversion. Frozen models
and snapshots tolerate older catalogue shapes: protection settings and per-zone
fees have defaults, and older snapshots reconstruct path identities from their
allocation sequence.

`Ship.timeline/7` builds one forecast for storms and recorded incidents;
`apply_weather` and attack resolution share it. `VoyageHazards` resolves the
next due crossing, records its outcome through `ShipWorld`, posts any charge
through `CompanyFinanceWorld`, then forecasts again before considering later
crossings. Small-boat attacks are suppressed by eligible storms between entry
and attack; militia ignores storms. Charges preserve fuel reservations and
create operating bills for unpaid balances. Incidents, notices, journal and
movement commit in the same world transaction. Public pause records expose
kind, zone and countdown, while charge and recovery remain private. The
test-only settled oracle checks incident postings in both directions,
protection payments and retained diversion coverage, unique crossing indices
and held-voyage command immutability. When arrival clears the snapshot in the
same tick, changed incident notices retain the amounts used by the test oracle,
including reused notice keys and immediate automated redeparture.

`Piracy.protection_quotes/6` prices public crossing midpoints against campaigns
and storms announced by the forecast cutoff. Salt and private attack positions
cannot affect a premium. `Fleet` exposes safe quote options to authenticated
preview queries and calls the same function for departure and diversion
admission. Commands validate protection choices and price ceilings before
posting guard and premium expenses through `CompanyFinanceWorld`. The purchased
choice and recovery parameters live in the voyage snapshot; diversions reuse
them, and skip already paid continued crossings. Each nonempty new insurance
purchase, including a diversion top-up, has its own minimum premium. No quote
returns attack fractions or private rolls.

Route headers and departure requests encode protection explicitly. Route edits
change only the next request's preference; `DepartureFunding` quotes an existing
request with its saved choice, reprices it in place before allocation, and
releases accumulation above the new requirement through `AutomationWorld`.
Automatic dispatch, purchase admission, collection and planning use
`Fleet.automated_quote/6`; safe legs omit insurance. Purchases account for route
protection through `Trading.voyage_requirement/7`, and read models call the same
rule. The test oracle detects a changed protection choice on a retained request.

Route editor warehouse options are prepared per stop and cargo by
`ShipPlanningQueries`, using `Warehouse.receiving_allowed?` with the committed
world clock. Command-side link validation uses that same predicate; award-only,
expired, foreign, wrong-port and incompatible storage never become receiving
options merely because a component renders their rows. Warehouse transfer and
reservation offers likewise come from `Warehouse.transfer_limits` and
`Warehouse.reservation_limit`, the limits the transfer and reserve commands
enforce, so an offered quantity never exceeds what those commands accept.
Exchange and auction receiving offers also use `Warehouse.reservation_limit`,
with leases loaded by `WarehouseWorld.hydrate/4`, the loader the commands use,
so every capacity claim and shared-space occupancy counts. Exchange orders
require space for one lot; bids require the whole lot and discount the bid being
replaced, matching the command's release before claiming replacement space.
Trade offers and voyage plans follow the same rule: `Trading.purchase_limits`,
`Trading.purchasing_terms` and `Trading.purchase_shortfall` (with the visit
budget found by `Trading.current_budget`), `Trading.voyage_requirement`,
`Trading.purchased_cargo`, `Ship.trade_admission`,
`PortCargoMarket.sale_capacity` and `sale_proceeds`, `CargoRules.loading_ms` and
`cleaning_cost`, and `Ship.crew_estimate` are called by both the commands and
the queries. Contract tests in `test/tijara_tides/use_cases/` check that an
offered or planned quantity is accepted and one more is refused, and that a
planned sale still succeeds on arrival.

`LiquidationPool`, `VisitBudget`, `DepartureRequest` and `RemoteLink` are pure
typed models. They own accrual, exact clearance remainders, reservation resizing
and consumption, accumulation deadlines, and named lifecycle transitions.
Their separate `Rows` codecs preserve the existing durable string-keyed format.
`WarehouseLiquidationWorld` and `AutomationWorld` hydrate models, supply clocks
and other-root facts, store transitions, and coordinate journal postings. The
models contain no world lookup, row codec, finance posting or workflow dependency;
no schema change or new transaction boundary is introduced.

Architecture guards cover exclusive writes to weather and markdown-preset rows,
as well as account, ship, market, warehouse, exchange, auction, liquidation and
automation ownership. Compiled dependency checks constrain Fleet, LinkedOrders,
Exchange and settlement hooks to their lower-level service dependencies, and
check the targeted orchestration graph for cycles. Pure reservation models cannot
call project adapters, codecs or workflows, and no `*World` root calls a
coordinator service: lease liquidation runs from `Services.WarehouseLeases`, and
dormant closure from `Services.Bankruptcy`. These are focused dependency rules
within the existing world transaction, not a claim that every domain module forms
an independent aggregate or that the entire domain graph is acyclic.

`Services.ShipLifecycle` coordinates linked-order handover and release of funding
before ship admission or disposal. `ShipWorld` owns only ship transitions and
its route/visit adapters; it never invokes funding or order workflows. Warehouse
transfers update physical holdings first, then the coordinating service closes
remote demand in that same candidate. Route departure coordinates VisitOrders
and RoutePlans in ShipWorld, so the visit adapter does not call back into routes.
Compiled cycle guards include ShipWorld, its route/visit adapters
and AutomationWorld as well as the coordinating services.

A separate transitive check follows all compiled domain dependencies reachable
from ShipWorld, including adapters outside the service inventory, and rejects
any path back into ShipWorld. WarehouseWorld's existing maintenance facade
still coordinates liquidation; this focused change does not assert acyclicity
of that separate warehouse orchestration graph.

Fleet releases the outgoing visit's funding only after departure validation and
before advancing the ship's route cursor. RoutePlans contains no Finance or
Automation adapter callback. VoyageNavigation owns progress calculations and
calls the pure weather timeline, so geometry helpers do not call back into Fleet.
