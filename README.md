# AI Customer Support Assistant — Platform

**Start here.** This repo is the entry point for the whole system: shared local
infrastructure, the one place all the pieces are wired together, and the best single
place to understand the architecture before diving into any one service's own README.

The microservices (each its own repo, sibling to this one):

- [order-service](https://github.com/Satvikmittal190603/order-service) — customers, orders, order items (port 8081)
- [returns-service](https://github.com/Satvikmittal190603/returns-service) — return eligibility rules, return requests (port 8082)
- [refund-service](https://github.com/Satvikmittal190603/refund-service) — refund queue, agent approval, payment processing (port 8083)
- [knowledge-service](https://github.com/Satvikmittal190603/knowledge-service) — policy document upload/indexing and cited policy Q&A (port 8084)
- [assistant-service](https://github.com/Satvikmittal190603/assistant-service) — conversational order assistant: sessions, tools, customer confirmation (port 8085)
- [audit-service](https://github.com/Satvikmittal190603/audit-service) — cross-service audit log, consumed off Kafka (port 8086)
- [events-common](https://github.com/Satvikmittal190603/events-common) — shared Kafka event DTOs, installed locally by every service above that publishes/consumes events
- [customer-chat-web](https://github.com/Satvikmittal190603/customer-chat-web) — the React/TypeScript frontend: customer chat and the agent console, in one app

Each service owns its own database, runs independently, and talks to the others over
REST (forwarding the customer's own bearer token, never a service account) and Kafka
(`return-events`, `refund-events`, `audit-events`), per their own READMEs. The call
graph: `customer-chat-web` → `assistant-service` → (`order-service`, `returns-service`,
`knowledge-service`) and, directly for the agent console, `refund-service`;
`returns-service` → `order-service`; `refund-service` consumes `returns-service`'s
events and produces events `order-service` consumes; every service's outbox also
publishes to `audit-service` on the shared `audit-events` topic.

## Running everything locally

1. Start the shared infra from this repo:

   ```bash
   docker compose up -d
   ```

   This brings up:
   - **Postgres** (`localhost:5432`, `pgvector/pgvector:pg16` — a drop-in image with the pgvector extension available for knowledge-service) — one database per service, created by `infra/postgres/init/01-create-databases.sh` on first start. **Gap found writing this README**: that script only creates `order_db`, `returns_db`, `refund_db`, `knowledge_db` and `assistant_db` — there is no `audit_db` (or `audit_service` user) yet, even though audit-service's own `application.yml` expects exactly that. Add an `audit_db` block to the init script (same pattern as the other five) before running audit-service against this compose stack.
   - **Redis** (`localhost:6379`) — order-service's read cache.
   - **Kafka** (`localhost:9092`, KRaft mode, no Zookeeper) — `return-events` and `refund-events` topics are auto-created on first publish.
   - **Keycloak** (`localhost:8080`) — realm `support-assistant` seeded from `infra/keycloak/support-assistant-realm.json` with a public client (`support-assistant-app`, password grant enabled for local testing) and four demo users:

     | Username | Password | Role |
     |---|---|---|
     | `demo-customer-1` | `password` | customer |
     | `demo-customer-2` | `password` | customer |
     | `demo-agent-1` | `password` | agent |
     | `demo-admin-1` | `password` | administrator |

     These usernames match the `identity_subject` values seeded by order-service's own Flyway migration, and each user's Keycloak id is set to that same string, so the JWT `sub` claim lines up with the seeded data without any extra mapping.

2. Wait for everything to report healthy:

   ```bash
   docker compose ps
   ```

3. In each service repo, run it with Java 21 (order-service first, since returns-service calls it; then returns-service; then refund-service; knowledge-service has no dependency on the others and can run any time; assistant-service last, since it calls all three of order-service/returns-service/knowledge-service):

   ```bash
   JAVA_HOME=<path to a JDK 21> ./mvnw spring-boot:run
   ```

   knowledge-service and assistant-service also need an `OPENAI_API_KEY` environment
   variable set before they start (knowledge-service uses it for chat and embeddings;
   assistant-service for chat only) — never commit a real key anywhere in any repo.
   For local development without an API key, run either with `--spring.profiles.active=local`
   to use a local Ollama model instead (`ollama serve` must be running).

4. Get a token for a demo user (password grant, client has no secret):

   ```bash
   curl -s -X POST http://localhost:8080/realms/support-assistant/protocol/openid-connect/token \
     -d client_id=support-assistant-app \
     -d grant_type=password \
     -d username=demo-customer-1 \
     -d password=password | jq -r .access_token
   ```

## Monitoring (Prometheus + Grafana)

`docker compose up -d` also brings up:

- **Prometheus** (`localhost:9090`) — scrapes `/actuator/prometheus` on each of the 6
  Spring Boot services (order, returns, refund, knowledge, assistant, audit) every
  10s. Config: `infra/prometheus/prometheus.yml`. Since the services run on the host
  (`./mvnw spring-boot:run`) rather than in this compose stack, targets point at
  `host.docker.internal:<port>`, not `localhost`. Check scrape status at
  [localhost:9090/targets](http://localhost:9090/targets) — a target only goes "up"
  once that service is actually running.
- **Grafana** (`localhost:3000`, login `admin` / `admin`) — pre-provisioned with a
  Prometheus datasource and one starter dashboard, **"Support Assistant - Service
  Overview"**, showing per-service request rate, average latency, and 5xx error rate
  (`infra/grafana/provisioning/`). Nothing to click through on first login — both are
  wired up automatically.

What's monitored: each service's standard Spring Boot Actuator/Micrometer metrics
(`http_server_requests_seconds_*`, JVM, process) tagged by `application`, exposed by
`spring-boot-starter-actuator` + `micrometer-registry-prometheus` and
`management.endpoints.web.exposure.include: health,prometheus` in each service's
`application.yml`.

This is local/demo scope only, matching the rest of this compose stack — not a
cloud-managed deployment. Grafana's `admin`/`admin` default login is fine for that,
but needs a real secret (and TLS, and Prometheus/Grafana not exposed on `0.0.0.0`)
before any non-local use.

## Load tests (NFR-04)

k6 scripts under `load-tests/` exercise the whole stack together across service
boundaries — login, order listing, the full conversational return flow, and a policy
question — with results from real runs against this stack already written up. See
[`load-tests/README.md`](load-tests/README.md) for how to run them, the required
services per script, and the recorded p95/latency numbers. Quick version:

```bash
docker compose up -d --wait
# start the services each script needs (see load-tests/README.md), then:
k6 run load-tests/login-and-list-orders.js
```

## Backup and restore (NFR-07)

`scripts/backup.sh` and `scripts/restore.sh` dump/restore every service's Postgres
database (`pg_dump`/`pg_restore` against this compose stack's container) plus cluster
roles. `scripts/test-restore.sh` exercises the full cycle end-to-end. Full procedure,
scope and known limitations: [`docs/restore-runbook.md`](docs/restore-runbook.md).

## CI

`.github/workflows/ci.yml` validates `docker-compose.yml`, shellchecks the Postgres
init scripts, brings the whole stack up with `docker compose up -d --wait`, and tears
it down — on every push and pull request.

## Repos and branches

Each service repo follows the same branching strategy: `feature/<id>` → PR → `release/core-store` → PR → `qa-common` → (after QA sign-off) PR → `main`. This repo follows the same pattern for its own infra changes.
