#!/bin/bash
# Backs up every database in the shared docker-compose Postgres container
# (pg_dump, one custom-format dump per database) plus the cluster's roles
# (pg_dumpall --globals-only, since role/password creation lives outside any
# one database). See docs/restore-runbook.md for the full procedure and the
# limitations of this approach (no PITR, no cross-db snapshot atomicity).
#
# Usage: scripts/backup.sh [output-dir]
#   output-dir defaults to backups/<UTC timestamp>/ under the repo root.
set -euo pipefail

CONTAINER="${POSTGRES_CONTAINER:-support-assistant-postgres-1}"
PGUSER="${POSTGRES_USER:-postgres}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$REPO_ROOT/backups/$(date -u +%Y%m%dT%H%M%SZ)}"

if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
	echo "error: container '$CONTAINER' is not running (docker compose up -d --wait first)" >&2
	exit 1
fi

mkdir -p "$OUT_DIR"
echo "backing up into $OUT_DIR"

# Roles (and their passwords) aren't part of any single database's pg_dump.
# infra/postgres/init/01-create-databases.sh only runs on a brand-new volume,
# so a fresh volume recreates roles anyway, but dumping them too means this
# backup is self-contained if that script ever changes.
docker exec "$CONTAINER" pg_dumpall -U "$PGUSER" --globals-only > "$OUT_DIR/globals.sql"

# Discover the per-service databases from the cluster itself rather than
# hardcoding the list here, so this script can't drift out of sync with
# infra/postgres/init/01-create-databases.sh.
DBS=$(docker exec "$CONTAINER" psql -U "$PGUSER" -tAc \
	"select datname from pg_database where not datistemplate and datname <> 'postgres' order by datname")

for db in $DBS; do
	echo "  pg_dump $db"
	docker exec "$CONTAINER" pg_dump -U "$PGUSER" -Fc "$db" > "$OUT_DIR/$db.dump"
done

echo "done: $OUT_DIR"
