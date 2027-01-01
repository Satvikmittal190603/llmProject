# AI Customer Support Assistant — Platform

Shared local infrastructure for the microservices:

- [order-service](https://github.com/Satvikmittal190603/order-service) — customers, orders, order items (port 8081)
- [returns-service](https://github.com/Satvikmittal190603/returns-service) — return eligibility rules, return requests (port 8082)
- [refund-service](https://github.com/Satvikmittal190603/refund-service) — refund queue, agent approval, payment processing (port 8083)
- [knowledge-service](https://github.com/Satvikmittal190603/knowledge-service) — policy document upload/indexing and cited policy Q&A (port 8084)
- [assistant-service](https://github.com/Satvikmittal190603/assistant-service) — conversational order assistant: sessions, tools, customer confirmation (port 8085)

Each service owns its own database, runs independently, and talks to the others over
REST (forwarding the customer's own bearer token, never a service account) and Kafka
(`return-events`, `refund-events`), per their own READMEs.

## Quick start: bring up the whole demo in one command

```bash
./scripts/demo-up.sh
```

Starts the shared infra below, then the 6 Spring Boot services in their
required order, then `customer-chat-web` (`npm run dev`) — each step gated on
a real health check, not a fixed sleep. Safe to re-run: anything already
listening on its port (yours, or another session's) is left alone instead of
double-started. Prints a summary of every URL, port and demo login once
everything is actually up. `./scripts/demo-up.sh --skip-frontend` skips the
frontend step if you'd rather run `npm run dev` yourself.

Needs: Docker Desktop (started automatically if it isn't running), a JDK 21
on the machine (auto-detected via `JAVA_HOME` / `/usr/libexec/java_home -v
21`, independent of whatever JDK your shell's `JAVA_HOME` currently points
at), and either `OPENAI_API_KEY` exported or Ollama running locally
(`ollama serve`, with `llama3.2` and `nomic-embed-text` pulled) — knowledge-
service and assistant-service fall back to the `local` (Ollama) profile
automatically when no key is set.

Tear down with `./scripts/demo-down.sh` (stops the 6 services + frontend it
started, leaves the shared infra containers running — pass `--infra` to stop
those too, `--infra --volumes` to also wipe their data).

Logs land in `.demo/logs/<service>.log` (gitignored) if anything needs
debugging — the same thing you'd get from running each service by hand, just
captured to a file instead of your terminal.

**Why a script instead of Dockerizing all 6 services**: this is local/demo
scope (see the PRD and the "Monitoring" section below, whose Prometheus
config already scrapes `host.docker.internal` on the assumption these run on
the host, not in a container). Every service already runs fine via `./mvnw
spring-boot:run`; writing, wiring and maintaining 6 multi-stage Dockerfiles
plus a `docker-compose.apps.yml` would cost more than it buys for a demo
whose whole point is "one command brings it up" — `mvnw` already is that
command per service, so `demo-up.sh`'s only job is sequencing the 7 of them
correctly and proving each one actually came up before starting the next.

## Running everything locally (manual, step-by-step)

The above script automates exactly this sequence — read it if you want to
understand or debug one step in isolation, or don't want the whole stack at
once.

1. Start the shared infra from this repo:

   ```bash
   docker compose up -d
   ```

   This brings up:
   - **Postgres** (`localhost:5432`, `pgvector/pgvector:pg16` — a drop-in image with the pgvector extension available for knowledge-service) — one database per service (`order_db`, `returns_db`, `refund_db`, `knowledge_db`, `assistant_db`), created by `infra/postgres/init/01-create-databases.sh` on first start.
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

## Repos and branches

Each service repo follows the same branching strategy: `feature/<id>` → PR → `release/core-store` → PR → `qa-common` → (after QA sign-off) PR → `main`. This repo follows the same pattern for its own infra changes.
