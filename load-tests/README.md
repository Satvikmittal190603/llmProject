# Load tests (NFR-04)

k6 scripts exercising the whole local stack together (Postgres/pgvector, Redis,
Kafka, Keycloak, and the 6 Spring Boot services), per Milestone 5. These live here
rather than in a single service repo because every flow below crosses service
boundaries.

This is local/demo load, not a production SLA: each script ramps to a modest VU
count over a few minutes. There was no SLA target given for this milestone, so
don't read a pass/fail gate into these numbers — they're a baseline to look at, the
same way knowledge-service's own eval baseline is.

## Running

1. Start the shared infra from this repo (one level up):
   ```bash
   docker compose up -d --wait
   ```
2. Start the services each script needs (see below), from each service repo:
   ```bash
   JAVA_HOME=<path to a JDK 21> ./mvnw spring-boot:run
   ```
   `knowledge-service` and `return-flow.js`'s `assistant-service` need a chat model:
   either `OPENAI_API_KEY` set, or `--spring.profiles.active=local` with `ollama
   serve` running and `llama3.2` / `nomic-embed-text` pulled (see each service's
   own README).
3. Install k6 if you don't have it (`brew install k6` on macOS).
4. Run a script:
   ```bash
   k6 run load-tests/login-and-list-orders.js
   ```
   Set `SMOKE=1` for a quick 2-VU/10s sanity check instead of the full ramp, e.g.
   `SMOKE=1 k6 run load-tests/login-and-list-orders.js`. Service URLs default to
   localhost; override with `ORDER_SERVICE_URL`, `RETURNS_SERVICE_URL` (unused
   directly, returns-service is only called through assistant-service here),
   `KNOWLEDGE_SERVICE_URL`, `ASSISTANT_SERVICE_URL`, `KEYCLOAK_URL`,
   `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID` if your stack uses different ports.

All three scripts log in as one of the demo Keycloak users already seeded by
`infra/keycloak/support-assistant-realm.json` (`demo-customer-1`, `demo-admin-1`) —
never real credentials.

## Scripts

### `login-and-list-orders.js`
Flow (a): Keycloak password-grant login -> order-service `GET /api/v1/orders`.
Needs: Keycloak, order-service. Ramps to 20 VUs over ~4 minutes.

### `return-flow.js`
Flow (b): the full conversational return flow against assistant-service's chat
endpoints — browse orders -> check return eligibility -> submit a return request ->
confirm. Each turn is a real LLM tool-calling decision that has assistant-service
call order-service, returns-service (and, if the model goes there,
knowledge-service) on the customer's behalf. Needs: Keycloak, order-service,
returns-service, assistant-service (+ a working chat model). Ramps only to 5 VUs
(LLM turns are much slower than a plain REST call, so a smaller ramp is more
realistic here) — still local/demo scope, not an SLA target.

### `policy-question.js`
Flow (c): a customer asks a policy question against knowledge-service. `setup()`
best-effort uploads the returns policy as `demo-admin-1` so the question has a real
indexed passage to cite; if that upload fails (e.g. no model provider reachable) the
script still runs, it'll just get the FR-09 decline response instead. Needs:
Keycloak, knowledge-service (+ a working chat/embedding model). Ramps to 20 VUs over
~4 minutes.

## What we found running these live

All three ran clean (0% HTTP error rate) against the real local stack:

- `login-and-list-orders.js` at 20 VUs: p95 ≈ 134ms, avg ≈ 43ms — order-service has
  plenty of headroom at this scale.
- `policy-question.js` at 20 VUs (local Ollama `llama3.2` + `nomic-embed-text`): 0%
  errors, but avg ≈ 2.2s / p95 ≈ 5.7s per question — latency here is the local model
  doing inference, not knowledge-service itself. Expect much lower latency against a
  real OpenAI-backed deployment; this is a model-serving characteristic to know
  about, not a service defect.
- `return-flow.js`: verified correct end-to-end (confirmed against returns-service's
  own `return_request` table, not just HTTP 200s — the LLM genuinely called browse
  -> eligibility -> submit -> confirm in order). 0% HTTP error rate at 5 VUs, but
  each conversation turn is its own sequential LLM call, and under concurrency those
  queue up behind each other on a single local Ollama instance: per-turn latency
  degraded from ~3.5s at 1 VU to avg 12s / p95 33s at 5 VUs, with some iterations
  not finishing inside the 4-minute window (reported as "interrupted", not errors).
  That's a real characteristic of serving several concurrent conversations off one
  local model instance, not a bug in assistant-service's own code — a production
  deployment would use a model provider that actually parallelizes (OpenAI, or a
  properly-sized Ollama/vLLM deployment), not a single local CPU instance.
