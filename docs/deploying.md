# Deploy the server to Render

The repository includes a multi-stage Dockerfile and a Render Blueprint for one
Free web service in Ohio, near the Neon database in AWS us-east-2. The runtime
image contains the production release and TLS certificates, runs as an
unprivileged user, and includes no desktop toolchain or local environment files.

## First deployment

1. Commit and push this repository, including `Dockerfile`, `.dockerignore`,
   `render.yaml`, and the CI workflows. Wait for CI to pass, including the
   container build and production HTTP smoke check.
2. In Render, choose **New → Blueprint**, connect the GitHub repository, and
   select the branch containing these files. Review the single Free web service
   in Ohio. No Render database or paid disk is defined.
3. Supply the two prompted secret environment variables:
   - `DATABASE_URL`: the direct Neon PostgreSQL connection string from your
     ignored `.env.local` (without shell quotes). See [database setup](database.md).
   - `SECRET_KEY_BASE`: output of `mix phx.gen.secret`. Keep the same value across
     deployments so browser and desktop sessions remain valid.
4. Before starting the first game deployment, apply the explicit migrations and
   create a launch invitation using [database operations](database.md), with the
   intended database and stable signing secret configured. Keep any existing
   game server stopped while running the seed command.
5. Create the Blueprint. Render builds the Dockerfile, applies pending database
   migrations, then starts its release.
   The initial creation deploys immediately; subsequent automatic deployments
   are configured to wait for passing CI checks.
6. Open the assigned HTTPS URL and `/statusz`, then open the lobby in two browser
   sessions. The live guest count should update in both. Enter the same HTTPS
   server URL in the native desktop client.

Render supplies `PORT` and `RENDER_EXTERNAL_HOSTNAME`. The server binds to all IPv4
interfaces and uses that hostname for its public HTTPS URL and LiveView origin
checks. For a custom domain, configure it in Render and set `PHX_HOST` to that
hostname (no scheme or path); it takes precedence over Render's hostname.
`PHX_SERVER=true` is already configured. TLS terminates at Render's proxy;
Phoenix honors `X-Forwarded-Proto` and uses secure session cookies.

The `/healthz` endpoint (also available at `/health`) returns plain `ok` without
creating a session or accessing the database. `/statusz` reads a cached startup
check: it returns 200 with `{"database":"ready"}` after a successful `SELECT 1`,
or 503 with `checking`, `failed`, `not_configured`, or `unavailable` otherwise.
Neither endpoint issues database queries. The Blueprint uses `/statusz` as its
health check. For an existing manually configured service, change **Settings →
Health Check Path** to `/statusz` yourself.

The check runs once each time its supervised process starts, including after a
Repo supervisor restart. It does not retry after failure: fix the database
configuration/connectivity and restart or redeploy. Logs report success/failure
without including query error details. A successful cached result is evidence of
startup connectivity, not a guarantee that Neon is still reachable. Connection
pool reconnections alone do not rerun the check. Future world restoration must
also finish before the game can be considered ready.

Do not add an external keep-awake monitor: the free service may sleep while idle.
Render currently spins down a free web service after 15 minutes without inbound
HTTP requests or WebSocket messages; see [free service limits](https://render.com/docs/free).
Future gameplay continues while the server remains awake after the last player
disconnects, persisting progress until spin-down. The shortest direct voyages
take under 15 minutes in normal conditions to fit within this idle interval.
Restore durable state and resume when a player returns, with no
catch-up for the paused interval. Health checks alone must not resume the world.

## Local container check

With Docker installed:

```sh
docker build -t tijara-tides:local .
docker run --rm --name tijara-tides-local -p 127.0.0.1:10000:10000 \
  -e SECRET_KEY_BASE="$(mix phx.gen.secret)" \
  -e RENDER_EXTERNAL_HOSTNAME=smoke.onrender.com tijara-tides:local
```

In another terminal, run `python3 scripts/smoke_server.py 10000`. It verifies
the health response, HTTPS redirect, proxy-backed lobby, secure session cookie,
compiled JS/CSS, and that each asset is also served gzip-encoded with
`Vary: Accept-Encoding` and decompresses to the plain file. The check does not
need a database. Plain HTTP lobby browsing requires a local HTTPS reverse proxy
for the production secure cookie behavior. Never pass database credentials or
the production signing secret as build args.

## Background music files

The soundtrack's recordings and supplied licence notices are stored with Git
LFS (`priv/audio/*.ogg` and `priv/audio/notices/*.pdf`). Install Git LFS once
per machine (`brew install git-lfs`) and run `git lfs install --local
--skip-repo` in each clone; the tracked hooks in `.githooks/` already call LFS.
CI test jobs, the container smoke build and the desktop workflow check out
without LFS and see pointer files, which keep music unavailable but pass every
test. Production playback also requires `TIJARA_MUSIC_ENABLED=true` and
current listening approvals; see the background music design.

On 12 October 2026 the first deploy with the soundtrack served real Ogg files:
`/audio/shenyang.ogg` returned `206 audio/ogg` with
`content-range: bytes 0-99/1223641` and an `OggS` body, so Render's build
fetched the LFS objects. GitHub's LFS usage for that day cost less than a cent,
which is consistent with one full fetch of about 38 MB but cannot tell a full
fetch from a cached one. Assume the worst case: each deploy downloads the full
soundtrack, so about 230 deploys a month would use roughly 8.5 GiB of the 10 GiB
free monthly allowance. With a $0 budget, exceeding it blocks LFS, and with it
Render builds, for the rest of the month. Check usage mid-month; set a small LFS
budget if busy months approach the allowance.

## Current limitations

The container automatically runs pending migrations before starting the server;
leave Render's **Docker Command** override empty to use the versioned startup
command. A failed migration prevents application startup. No migration or seed
runs during image build, and startup never creates invitations.

Before taking the migration lock, startup waits up to 60 seconds for database
connectivity using `SELECT 1`. Connection failures are retried with queries capped
at five seconds and one-second pauses, within that overall deadline. This gives
Neon time to wake up without replaying schema changes. SQL errors and migration
failures are not retried; if connectivity never becomes ready, startup exits
without attempting migrations.

Render Free has no pre-deploy commands, so migrations run in the container start
phase. The migration lock serializes upgrades with world claims, and pending
migrations fence the previous writer before changing the schema. A current
schema is a no-op. There may be a brief maintenance interruption during schema
upgrades; failure after fencing requires fixing the migration and redeploying.
See [automatic migration safeguards](database.md#automatic-container-migrations)
and [Render deploy steps](https://render.com/docs/deploys).

The explicit maintenance command remains available:

```sh
/app/bin/tijara_tides eval 'TijaraTides.Release.migrate()'
```

Do not roll back to an image that predates an applied migration. Startup rejects
such a rollback because the old code may be incompatible with the schema. A
migration that supports rolling back documents its own runbook, which rolls the
schema back before the older image is deployed; the first is the [journal
accrual buffer](database.md#journal-accrual-buffer). Never put database
credentials into image build arguments.

The image also disables Erlang distribution by default. Live-node invitation
seeding via RPC requires enabling local node distribution before startup; see
[release operations](database.md#release-operations). Running the standalone seed
process while a deployed world is active still fences that world.
The same ownership rule applies to
[operator invitation grants](database.md#operator-invitation-grants): use RPC on
an enabled running node, or stop the server before standalone `eval` or `mix run`.

Keep a single service instance. Transactional ownership fencing rejects writes
from an older owner during deployment overlap. Companies and the simulation
clock persist; the temporary guest roster resets. Progress continues while the
host is awake, including after disconnect, and pauses during hosting suspension
without offline catch-up. `/statusz` requires both startup connectivity and a
ready game owner.

This is a playtest milestone with device-only accounts. Review
[the implementation limits](IMPLEMENTATION.md) before inviting players. External
identity linking and the complete economy remain follow-up work.

Configuration fields follow the [Render Blueprint reference](https://render.com/docs/blueprint-spec).
See also [Render health checks](https://render.com/docs/health-checks) and
[free services](https://render.com/docs/free).
