#!/bin/bash
# Minimal self-check for backup.sh/restore.sh: proves a backup taken now can
# actually bring back data that gets destroyed after it, without touching any
# of the services' real tables. Not a substitute for the full drill in
# docs/restore-runbook.md — just a fast regression check for the scripts
# themselves (e.g. after editing them).
#
# Usage: scripts/test-restore.sh
set -euo pipefail

CONTAINER="${POSTGRES_CONTAINER:-support-assistant-postgres-1}"
PGUSER="${POSTGRES_USER:-postgres}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH_DIR="$(mktemp -d)"
trap 'rm -rf "$SCRATCH_DIR"; docker exec "$CONTAINER" psql -U "$PGUSER" -d order_db -c "DROP TABLE IF EXISTS restore_self_check" >/dev/null' EXIT

echo "[1/4] seeding a disposable marker row"
docker exec "$CONTAINER" psql -U "$PGUSER" -d order_db -c \
	"CREATE TABLE IF NOT EXISTS restore_self_check (marker text); TRUNCATE restore_self_check; INSERT INTO restore_self_check VALUES ('expected-$$')" > /dev/null

echo "[2/4] backing up"
"$REPO_ROOT/scripts/backup.sh" "$SCRATCH_DIR" > /dev/null

echo "[3/4] destroying the marker row"
docker exec "$CONTAINER" psql -U "$PGUSER" -d order_db -c "TRUNCATE restore_self_check" > /dev/null

echo "[4/4] restoring and checking"
"$REPO_ROOT/scripts/restore.sh" "$SCRATCH_DIR" > /dev/null

got=$(docker exec "$CONTAINER" psql -U "$PGUSER" -d order_db -tAc "select marker from restore_self_check")
if [ "$got" = "expected-$$" ]; then
	echo "PASS: restore brought back '$got'"
else
	echo "FAIL: expected 'expected-$$', got '$got'" >&2
	exit 1
fi
