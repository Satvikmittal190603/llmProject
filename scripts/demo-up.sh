#!/usr/bin/env bash
# Brings up the full local demo stack in one command: shared infra (this repo's
# docker-compose.yml — Postgres/pgvector, Redis, Kafka, Keycloak, Prometheus,
# Grafana), then the 6 Spring Boot services in their documented dependency
# order, then (best-effort) the React frontend. Each step is gated on a real
# readiness check (actuator health / TCP port), not a fixed sleep.
#
# Why a script instead of a Dockerfile-per-service + docker-compose.apps.yml:
# this is explicitly local/demo scope (see PRD), every service already runs
# fine via `./mvnw spring-boot:run`, and this repo's own Prometheus config
# already assumes that — it scrapes `host.docker.internal` for the 6 services
# rather than a container DNS name (see the comment in docker-compose.yml).
# Writing, debugging and maintaining 6 multi-stage Dockerfiles plus an apps
# compose override (and losing the fast edit/run loop mvnw gives for free)
# would cost more than it buys for a demo whose whole point is "one command
# brings it up" — mvnw already is that command per service; this script's only
# job is sequencing the 7 of them correctly and proving each one actually came
# up before starting the next.
#
# Usage: scripts/demo-up.sh [--skip-frontend]
#
# Safe to re-run: any service (or the frontend) already listening on its port
# is left alone rather than double-started. Infra containers are brought up
# with `docker compose up -d --wait`, which is a no-op for ones already
# healthy — reuses whatever's already running instead of restarting it.
set -euo pipefail

SKIP_FRONTEND=0
for arg in "$@"; do
	case "$arg" in
	--skip-frontend) SKIP_FRONTEND=1 ;;
	*)
		echo "error: unknown argument '$arg' (supported: --skip-frontend)" >&2
		exit 1
		;;
	esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICES_ROOT="$(cd "$REPO_ROOT/.." && pwd)"
STATE_DIR="$REPO_ROOT/.demo"
LOG_DIR="$STATE_DIR/logs"
PID_FILE="$STATE_DIR/pids"
mkdir -p "$LOG_DIR"
: >"$PID_FILE"

say() { printf '>> %s\n' "$*"; }

wait_for_http() {
	# wait_for_http <url> <timeout-seconds> <label> <port>
	#
	# Primary signal is a 2xx from the health URL. Real gap found running this
	# for real: order-service's /actuator/health itself 500s (its security
	# config permits the path, but something inside throws) even though the
	# service is genuinely fine — its actual business endpoints answer 200
	# with real data the whole time. So: if the health URL never goes 2xx but
	# the port itself is accepting connections, don't fail the whole stack
	# over one service's broken health indicator — warn and move on, since
	# what the next service in the sequence actually needs is a reachable
	# port, not a well-formed actuator response.
	local url="$1" timeout="$2" label="$3" port="$4" waited=0
	until curl -sf -o /dev/null "$url"; do
		if ((waited >= timeout)); then
			if port_listening "$port"; then
				echo "warning: $label is listening on :$port but $url never returned 2xx (see $LOG_DIR/${label}.log) — continuing anyway." >&2
				return
			fi
			echo "error: $label never became reachable at $url within ${timeout}s — check $LOG_DIR/${label}.log" >&2
			exit 1
		fi
		sleep 2
		waited=$((waited + 2))
	done
}

port_listening() {
	# macOS/BSD nc: -z scans, -G sets a connect timeout so this can't hang.
	nc -z -G 1 localhost "$1" >/dev/null 2>&1
}

# --- 1. Docker Desktop -------------------------------------------------------
if ! docker info >/dev/null 2>&1; then
	say "Docker not running — starting Docker Desktop..."
	open -a Docker
	waited=0
	until docker info >/dev/null 2>&1; do
		if ((waited >= 90)); then
			echo "error: Docker Desktop didn't come up within 90s — start it manually and re-run." >&2
			exit 1
		fi
		sleep 3
		waited=$((waited + 3))
	done
fi

# --- 2. Shared infra ----------------------------------------------------------
say "Starting shared infra (postgres, redis, kafka, keycloak, prometheus, grafana)..."
(cd "$REPO_ROOT" && docker compose up -d --wait --wait-timeout 180)

# --- 3. JDK 21 ------------------------------------------------------------------
# Known rough edge from this project's earlier manual runs: the shell's default
# JAVA_HOME often points at whatever JDK was installed most recently (24, in this
# case), not the JDK 21 every service actually targets. Don't trust an inherited
# JAVA_HOME unless it's really a 21; resolve one explicitly instead.
JDK21="${JAVA_HOME:-}"
if [[ -z "$JDK21" ]] || ! "$JDK21/bin/java" -version 2>&1 | head -1 | grep -q '"21\.'; then
	JDK21="$(/usr/libexec/java_home -v 21 2>/dev/null || true)"
fi
if [[ -z "$JDK21" ]]; then
	echo "error: no JDK 21 found (checked \$JAVA_HOME and /usr/libexec/java_home -v 21)." >&2
	echo "       install one (e.g. 'brew install openjdk@21') and re-run." >&2
	exit 1
fi
say "Using JAVA_HOME=$JDK21"

# --- 4. Model provider for knowledge-service / assistant-service ---------------
# No OPENAI_API_KEY -> fall back to each service's "local" profile (Ollama),
# same switch documented in knowledge-service's and assistant-service's READMEs.
AI_PROFILE=""
if [[ -z "${OPENAI_API_KEY:-}" ]]; then
	say "No OPENAI_API_KEY set — using the 'local' Spring profile (Ollama) for knowledge-service and assistant-service."
	if ! curl -sf http://localhost:11434/api/tags >/dev/null 2>&1; then
		echo "error: Ollama isn't reachable on :11434 and no OPENAI_API_KEY is set." >&2
		echo "       either 'ollama serve' (models: llama3.2, nomic-embed-text) or export OPENAI_API_KEY." >&2
		exit 1
	fi
	AI_PROFILE="local"
else
	say "OPENAI_API_KEY is set — knowledge-service and assistant-service will use it (default profile)."
fi

# --- 5. The 6 Spring Boot services, in dependency order -------------------------
# order -> returns (calls order) -> refund -> audit (independent consumer) ->
# knowledge (independent) -> assistant last (calls order/returns/knowledge).
start_service() {
	# start_service <name> <repo-dir> <port> [spring-profile]
	local name="$1" dir="$2" port="$3" profile="${4:-}"
	if port_listening "$port"; then
		say "$name already listening on :$port — leaving it running."
		return
	fi
	say "Starting $name on :$port$( [[ -n "$profile" ]] && echo " (profile: $profile)" )..."
	local log_file="$LOG_DIR/$name.log"
	# macOS ships bash 3.2, where "${arr[@]}" on an empty array is a hard
	# "unbound variable" error under `set -u` — build the profile flag as a
	# plain string instead of an array to sidestep it.
	local profile_flag=""
	[[ -n "$profile" ]] && profile_flag="-Dspring-boot.run.profiles=$profile"
	(
		cd "$SERVICES_ROOT/$dir"
		JAVA_HOME="$JDK21" nohup ./mvnw -q $profile_flag spring-boot:run >"$log_file" 2>&1 &
		echo "$name:$!" >>"$PID_FILE"
	)
	wait_for_http "http://localhost:$port/actuator/health" 180 "$name" "$port"
	say "$name is up."
}

start_service order-service order-service 8081
start_service returns-service returns-service 8082
start_service refund-service refund-service 8083
start_service audit-service audit-service 8086
start_service knowledge-service knowledge-service 8084 "$AI_PROFILE"
start_service assistant-service assistant-service 8085 "$AI_PROFILE"

# --- 6. Frontend (best-effort) --------------------------------------------------
FRONTEND_STARTED=0
if [[ "$SKIP_FRONTEND" -eq 0 ]]; then
	if port_listening 5173; then
		say "customer-chat-web already listening on :5173 — leaving it running."
	else
		say "Starting customer-chat-web (npm run dev)..."
		(
			cd "$SERVICES_ROOT/customer-chat-web"
			[[ -f .env.local ]] || cp .env.example .env.local
			[[ -d node_modules ]] || npm install --silent
			nohup npm run dev >"$LOG_DIR/frontend.log" 2>&1 &
			echo "frontend:$!" >>"$PID_FILE"
		)
		wait_for_http "http://localhost:5173" 60 frontend 5173
		FRONTEND_STARTED=1
		say "customer-chat-web is up."
	fi
else
	say "Skipping frontend (--skip-frontend). Run it yourself: cd ../customer-chat-web && npm run dev"
fi

# --- 7. Summary -------------------------------------------------------------
cat <<EOF

============================================================
 Demo stack is up.
============================================================
 Frontend (chat / agent console)  http://localhost:5173
 assistant-service                http://localhost:8085
 order-service                    http://localhost:8081
 returns-service                  http://localhost:8082
 refund-service                   http://localhost:8083
 knowledge-service                http://localhost:8084
 audit-service                    http://localhost:8086
 Keycloak                         http://localhost:8080  (admin/admin console login; realm: support-assistant)
 Prometheus                       http://localhost:9090
 Grafana                          http://localhost:3000  (admin/admin)

 Demo users (Keycloak realm 'support-assistant', password grant):
   demo-customer-1 / password   (CUSTOMER -> chat screen)
   demo-customer-2 / password   (CUSTOMER)
   demo-agent-1    / password   (AGENT    -> agent console)
   demo-admin-1    / password   (ADMINISTRATOR)

 Logs:   $LOG_DIR/<service>.log
 PIDs:   $PID_FILE  (used by scripts/demo-down.sh)

 Get a token by hand:
   curl -s -X POST http://localhost:8080/realms/support-assistant/protocol/openid-connect/token \\
     -d client_id=support-assistant-app -d grant_type=password \\
     -d username=demo-customer-1 -d password=password | jq -r .access_token

 Tear down app services (infra left running): scripts/demo-down.sh
 Tear down everything including infra:        scripts/demo-down.sh --infra
============================================================
EOF
