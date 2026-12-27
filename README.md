# AI Customer Support Assistant — Platform

Shared local infrastructure for the microservices:

- [order-service](https://github.com/Satvikmittal190603/order-service) — customers, orders, order items (port 8081)
- [returns-service](https://github.com/Satvikmittal190603/returns-service) — return eligibility rules, return requests (port 8082)
- [refund-service](https://github.com/Satvikmittal190603/refund-service) — refund queue, agent approval, payment processing (port 8083)
- [knowledge-service](https://github.com/Satvikmittal190603/knowledge-service) — policy document upload/indexing and cited policy Q&A (port 8084)
- [assistant-service](https://github.com/Satvikmittal190603/assistant-service) — conversational order assistant: sessions, tools, customer confirmation (port 8085)
- [audit-service](https://github.com/Satvikmittal190603/audit-service) — append-only cross-service audit log, consumed from Kafka (port 8086)

Each service owns its own database, runs independently, and talks to the others over
REST (forwarding the customer's own bearer token, never a service account) and Kafka
(`return-events`, `refund-events`, `audit-events`), per their own READMEs.

## Running everything locally

1. Start the shared infra from this repo:

   ```bash
   docker compose up -d
   ```

   This brings up:
   - **Postgres** (`localhost:5432`, `pgvector/pgvector:pg16` — a drop-in image with the pgvector extension available for knowledge-service) — one database per service (`order_db`, `returns_db`, `refund_db`, `knowledge_db`, `assistant_db`, `audit_db`), created by `infra/postgres/init/01-create-databases.sh` on first start.
   - **Redis** (`localhost:6379`) — order-service's read cache.
   - **Kafka** (`localhost:9092`, KRaft mode, no Zookeeper) — `return-events`, `refund-events` and `audit-events` topics are auto-created on first publish.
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

3. In each service repo, run it with Java 21 (order-service first, since returns-service calls it; then returns-service; then refund-service; knowledge-service has no dependency on the others and can run any time; assistant-service last, since it calls all three of order-service/returns-service/knowledge-service; audit-service only consumes from Kafka and can run any time once the broker is up):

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

## Repos and branches

Each service repo follows the same branching strategy: `feature/<id>` → PR → `release/core-store` → PR → `qa-common` → (after QA sign-off) PR → `main`. This repo follows the same pattern for its own infra changes.
