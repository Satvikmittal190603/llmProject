# Restore runbook (NFR-07: backup/restore)

Scope: the shared local/demo Postgres instance defined in this repo's
`docker-compose.yml` — one `pgvector/pgvector:pg16` container, one database
per service, created by `infra/postgres/init/01-create-databases.sh`. This is
**not** a managed-database setup (no RDS snapshots, no cloud backup service).
Backup/restore here means `pg_dump`/`pg_restore` against the dockerized
Postgres container, run by hand or from CI, for a local/demo deployment.

## What gets backed up

One `pg_dump -Fc` (custom format) per database, plus one `pg_dumpall
--globals-only` for the cluster's roles (passwords live outside any single
database, and the init script that creates them only runs on a brand-new
volume — see Limitations).

**Why per-database dumps instead of one combined `pg_dumpall` data dump:**
each database belongs to exactly one service (`order_db` → order-service,
`returns_db` → returns-service, etc. — see `infra/postgres/init/01-create-databases.sh`
for the exact, current list). A combined dump would force restoring every
service's data together even when only one service's database needs it. Per-database
dumps let you restore `order_db` alone without touching `knowledge_db`'s
vector store, which matches how the services are actually owned and operated.

The database list is **not hardcoded** in `scripts/backup.sh` — it's read live
from `pg_database` at backup time, so the script can't drift out of sync with
whatever the init script currently creates (see "A real gap found while
testing this" below for why that matters).

## Where backups live

`backups/<UTC timestamp>/` under the repo root (gitignored — see
`.gitignore`). This is local-disk-only, which is appropriate for local/demo
scope and is itself a documented limitation below.

## Scripts

- `scripts/backup.sh [output-dir]` — dumps every database plus globals into
  `output-dir` (default: a fresh timestamped directory under `backups/`).
- `scripts/restore.sh <backup-dir>` — restores globals, then each `*.dump` in
  `backup-dir`, into the running container. Creates a target database first if
  it doesn't already exist (see below), then `pg_restore --clean --if-exists`
  so the restore fully replaces that database's contents rather than merging
  into whatever's there.

Both default to the `support-assistant-postgres-1` container (override with
`POSTGRES_CONTAINER`) and the `postgres` superuser (override with
`POSTGRES_USER`).

## Restore procedure

### Scenario A — data was mutated/deleted, but the container and volume are fine

```bash
./scripts/restore.sh backups/<timestamp-to-restore>
```

That's it: the databases and roles already exist, so `restore.sh` just runs
`pg_restore --clean --if-exists` against each one, dropping and recreating
every table from the dump.

### Scenario B — the Postgres volume itself was lost (container recreated from scratch)

```bash
docker compose up -d --wait postgres   # recreates the volume; init script
                                        # creates roles + empty databases
./scripts/restore.sh backups/<timestamp-to-restore>
```

`restore.sh` restores the globals dump first (recreating any role the current
init script doesn't know about yet) and, for each `*.dump`, creates the
target database if `pg_database` doesn't already have it, before running
`pg_restore`. This matters — see the next section.

## The restore drill that was actually run

Both scenarios above were executed for real against this repo's own
`support-assistant-*` containers (confirmed via `docker ps` / `docker compose
ps` before touching anything — no other containers on the machine were
touched).

1. **Seed**: used the real Flyway-seeded data already in the running
   databases (2 customers, 2 orders, 3 return requests, 2 policy documents,
   etc.) plus one extra canary row inserted directly
   (`customer.identity_subject = 'restore-drill-canary'`) as an unambiguous
   marker.
2. **Backup**: `./scripts/backup.sh` → dumped 6 live databases (`order_db`,
   `returns_db`, `refund_db`, `knowledge_db`, `assistant_db`, and `audit_db`,
   which existed on the live container from an earlier init even though it
   isn't in this branch's checked-out init script — see the gap below) plus
   `globals.sql`.
3. **Destroy (scenario A)**: deleted the canary customer row and
   `TRUNCATE`d `order_item CASCADE` directly via `psql`.
4. **Restore (scenario A)**: `./scripts/restore.sh backups/<ts>` → verified
   the canary row and all 2 `order_item` rows were back, and that the
   untouched databases (`returns_db`, `knowledge_db`) still had their
   original row counts.
5. **Destroy (scenario B)**: `docker compose stop postgres && docker compose
   rm -f postgres && docker volume rm support-assistant_postgres-data`,
   scoped to only the `postgres` container/volume (left `redis`, `kafka`,
   `keycloak` and any other local containers running, untouched).
6. **Recreate**: `docker compose up -d --wait postgres` → confirmed via
   `psql` that only the 5 databases this branch's init script knows about
   existed, with empty (migration-less) schemas — i.e. real, total data loss
   for `audit_db` and everything else.
7. **Restore (scenario B)**: `./scripts/restore.sh backups/<ts>` → verified
   all 6 databases existed again (including `audit_db`, auto-created by the
   script), all role grants restored via `globals.sql`, and every row count
   matched step 2 exactly (customers including the canary, orders,
   `order_item`, `return_request`, `policy_document`, `flyway_schema_history`
   rows in every service database).

**Outcome: pass.** Both scenarios produced byte-for-byte-equivalent row
counts and, after a fix described next, correct table ownership.

### Two real gaps found while actually running this (not hypothetical)

- **`pg_restore --no-owner` was wrong.** The first version of `restore.sh`
  used `--no-owner`, which restored every table as owned by `postgres`
  instead of the service's own role (e.g. `order_service`). Confirmed with
  `\dt` after a restore. This would have broken any future Flyway migration
  run by the service, since the service's DB role wouldn't own its own
  tables. Fixed by dropping `--no-owner` — `$POSTGRES_USER` is the cluster
  superuser, so `pg_restore` can reassign ownership back to the original role
  without that flag. Re-ran the full drill after the fix and confirmed
  correct ownership (`\dt` showing `order_service`, `audit_service`, etc.).
- **A database that exists live can be missing from the init script.**
  `audit_db` was present on the already-running container (from an earlier,
  different init-script version) but is not yet in this branch's
  `infra/postgres/init/01-create-databases.sh` (that addition hasn't been
  merged to `qa-common` at the time of writing). A naive restore script would
  fail on `pg_restore: error: ... database "audit_db" does not exist` after a
  volume-loss recovery. `restore.sh` now checks `pg_database` and runs
  `CREATE DATABASE` first when needed, so restore doesn't depend on the init
  script being in lockstep with every database that has ever existed.

## Limitations (local/demo scope — read before relying on this for anything real)

- **No point-in-time recovery.** This is periodic full dumps only. You can
  only restore to the moment a backup was taken, not to an arbitrary point in
  time between backups (that needs WAL archiving / continuous archiving,
  which is out of scope for a single local Postgres container at demo
  scale).
- **No cross-database transactional consistency.** Each database is dumped
  with its own separate `pg_dump` call. If a write that spans two services'
  databases (e.g. an order update and a Kafka-driven outbox row in a
  different database) lands between those two `pg_dump` calls, the backup set
  is not a single atomic snapshot across services. For this project's
  eventual-consistency-via-Kafka-outbox design this is a minor risk, but it
  is real and undocumented elsewhere.
- **Backups are local-disk-only.** `backups/` lives on the same machine (and,
  for the volume-loss scenario, outside the Postgres volume itself — so it
  does survive that — but not a disk failure, a wiped repo checkout, or
  anything else that takes the whole host down). No off-host or cloud copy.
  Fine for demo/dev; not a real disaster-recovery story.
- **No retention or rotation.** `backups/<timestamp>/` directories accumulate
  forever; nothing prunes old ones.
- **No scheduling.** Backups are triggered manually (`./scripts/backup.sh`).
  There's no cron/systemd timer/CI schedule running this automatically.
- **Restore is destructive to the target database** (`--clean --if-exists`),
  by design — it's a true restore, not a merge. Don't point it at a database
  you don't intend to fully overwrite.
- **Roles restore only via the globals dump**, which must come from a backup
  taken *after* the role was created. A role created after the backup you're
  restoring from won't come back by itself.

## Milestone 5 context

This runbook was written and the drill above was run on
`feature/restore-runbook`, branched off `qa-common`, as part of Milestone 5
("production readiness") / NFR-07. It follows this repo's usual branch flow
(`feature/*` → PR → review → merge), targeting `qa-common`.
