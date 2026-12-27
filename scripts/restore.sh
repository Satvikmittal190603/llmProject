#!/bin/bash
# Restores a backup made by scripts/backup.sh into the shared docker-compose
# Postgres container. See docs/restore-runbook.md for the full procedure,
# including the "volume destroyed" case where you must `docker compose up -d
# --wait` (which recreates roles/databases via the init script) before running
# this.
#
# Usage: scripts/restore.sh <backup-dir>
#   backup-dir is a directory produced by backup.sh (globals.sql + *.dump).
set -euo pipefail

if [ $# -ne 1 ]; then
	echo "usage: scripts/restore.sh <backup-dir>" >&2
	exit 1
fi

BACKUP_DIR="$1"
CONTAINER="${POSTGRES_CONTAINER:-support-assistant-postgres-1}"
PGUSER="${POSTGRES_USER:-postgres}"

if [ ! -d "$BACKUP_DIR" ]; then
	echo "error: no such backup dir: $BACKUP_DIR" >&2
	exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
	echo "error: container '$CONTAINER' is not running (docker compose up -d --wait first)" >&2
	exit 1
fi

echo "restoring from $BACKUP_DIR into $CONTAINER"

# Globals first (roles/passwords). psql, not pg_restore — pg_dumpall emits
# plain SQL. Roles usually already exist (either from a normal-running
# cluster or recreated by the init script on a fresh volume), so ignore
# "already exists" errors on CREATE ROLE and keep going.
if [ -f "$BACKUP_DIR/globals.sql" ]; then
	echo "  restoring globals (roles)"
	docker exec -i "$CONTAINER" psql -U "$PGUSER" -v ON_ERROR_STOP=0 \
		< "$BACKUP_DIR/globals.sql" > /dev/null 2>&1 || true
fi

for dump in "$BACKUP_DIR"/*.dump; do
	[ -e "$dump" ] || continue
	db="$(basename "$dump" .dump)"

	# A freshly recreated volume only gets the databases the *current*
	# infra/postgres/init/01-create-databases.sh knows how to create. If
	# this backup has a database that script doesn't (e.g. it was added
	# by a newer init script, or the volume was recreated against an
	# older checkout), create it now instead of failing pg_restore with
	# "database does not exist".
	exists=$(docker exec "$CONTAINER" psql -U "$PGUSER" -tAc \
		"select 1 from pg_database where datname = '$db'")
	if [ "$exists" != "1" ]; then
		echo "  $db does not exist yet, creating it"
		docker exec "$CONTAINER" psql -U "$PGUSER" -c "CREATE DATABASE $db"
	fi

	echo "  pg_restore $db"
	# --clean --if-exists drops existing objects first so this is a true
	# point-in-time restore of that database's contents, not a merge.
	# No --no-owner: each service's tables need to stay owned by that
	# service's own role (e.g. order_service), not by $PGUSER, or Flyway
	# migrations run by the service later can fail on ALTER/DROP.
	# $PGUSER is the cluster superuser so it can restore objects owned by
	# another role without that flag.
	docker exec -i "$CONTAINER" pg_restore -U "$PGUSER" -d "$db" \
		--clean --if-exists < "$dump"
done

echo "done"
