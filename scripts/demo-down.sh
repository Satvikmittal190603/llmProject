#!/usr/bin/env bash
# Tears down what scripts/demo-up.sh started.
#
# Default: stops only the 6 Spring Boot services + frontend it launched (by PID,
# from .demo/pids), and leaves the shared docker-compose infra running — other
# people/agents on this machine may be using the same Postgres/Kafka/Keycloak
# containers, so don't take them down unless asked to.
#
# Usage: scripts/demo-down.sh [--infra] [--volumes]
#   --infra     also `docker compose down` the shared infra containers.
#   --volumes   with --infra, also drop the postgres/grafana named volumes
#               (wipes all seeded data — only pass this if you actually want
#               a clean-slate restart).
set -euo pipefail

TAKE_DOWN_INFRA=0
DROP_VOLUMES=0
for arg in "$@"; do
	case "$arg" in
	--infra) TAKE_DOWN_INFRA=1 ;;
	--volumes) DROP_VOLUMES=1 ;;
	*)
		echo "error: unknown argument '$arg' (supported: --infra, --volumes)" >&2
		exit 1
		;;
	esac
done
if [[ "$DROP_VOLUMES" -eq 1 && "$TAKE_DOWN_INFRA" -eq 0 ]]; then
	echo "error: --volumes only makes sense together with --infra" >&2
	exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PID_FILE="$REPO_ROOT/.demo/pids"

say() { printf '>> %s\n' "$*"; }

if [[ -f "$PID_FILE" ]]; then
	while IFS=: read -r name pid; do
		[[ -z "$pid" ]] && continue
		if kill -0 "$pid" 2>/dev/null; then
			say "Stopping $name (pid $pid)..."
			kill "$pid" 2>/dev/null || true
			for _ in $(seq 1 10); do
				kill -0 "$pid" 2>/dev/null || break
				sleep 1
			done
			kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
		else
			say "$name (pid $pid) already gone."
		fi
	done <"$PID_FILE"
	: >"$PID_FILE"
else
	say "No $PID_FILE found — nothing started by demo-up.sh to stop."
fi

if [[ "$TAKE_DOWN_INFRA" -eq 1 ]]; then
	say "Taking down shared infra containers$( [[ "$DROP_VOLUMES" -eq 1 ]] && echo " AND deleting their volumes" )..."
	if [[ "$DROP_VOLUMES" -eq 1 ]]; then
		(cd "$REPO_ROOT" && docker compose down -v)
	else
		(cd "$REPO_ROOT" && docker compose down)
	fi
else
	say "Leaving shared infra running (postgres/redis/kafka/keycloak/prometheus/grafana). Pass --infra to stop it too."
fi

say "Done."
