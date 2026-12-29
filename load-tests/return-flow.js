// Flow (b): the full conversational return flow against assistant-service —
// browse orders -> check return eligibility -> submit a return request ->
// confirm. assistant-service's chat endpoints stream SSE (text/event-stream);
// k6's http client blocks until the stream finishes and returns the full
// concatenated body, which is fine for a load test measuring end-to-end
// latency of each turn.
//
// Each turn is a real LLM tool-calling decision (OpenAI or local Ollama, per
// assistant-service's own config) talking to order-service, returns-service
// and knowledge-service in turn, so latency here is dominated by the model,
// not by assistant-service itself. Checks only assert HTTP-level success,
// not exact assistant wording, since that's the model's call to make.
import http from 'k6/http';
import { check, sleep } from 'k6';
import { login, authHeaders, DEMO_USERS } from './lib/auth.js';

const ASSISTANT_SERVICE_URL = __ENV.ASSISTANT_SERVICE_URL || 'http://localhost:8085';

// LLM-backed turns are much slower than a plain REST call, so this flow uses
// a smaller ramp than the pure-REST scripts - still local/demo scope, not an
// SLA target.
export const options = {
  stages: __ENV.SMOKE
    ? [{ duration: '10s', target: 1 }]
    : [
        { duration: '30s', target: 2 },
        { duration: '1m', target: 5 },
        { duration: '2m', target: 5 },
        { duration: '30s', target: 0 },
      ],
};

function chat(id, headers, message) {
  return http.post(
    `${ASSISTANT_SERVICE_URL}/api/v1/conversations/${id}/messages`,
    JSON.stringify({ message }),
    { headers, tags: { name: 'conversation_message' }, timeout: '60s' },
  );
}

export default function () {
  const token = login(DEMO_USERS.customer1.username, DEMO_USERS.customer1.password);
  if (!token) return;
  const headers = authHeaders(token);

  // Start a conversation.
  const startRes = http.post(`${ASSISTANT_SERVICE_URL}/api/v1/conversations`, null, {
    headers,
    tags: { name: 'start_conversation' },
  });
  if (!check(startRes, { 'conversation started': (r) => r.status === 201 })) return;
  const conversationId = startRes.json('id');

  // Browse orders.
  const browseRes = chat(conversationId, headers, 'What orders do I have?');
  check(browseRes, { 'browse orders turn ok': (r) => r.status === 200 });

  // Check return eligibility on the demo order item.
  const eligibilityRes = chat(
    conversationId,
    headers,
    "Can I return the item from my most recent order? It's unopened.",
  );
  check(eligibilityRes, { 'eligibility turn ok': (r) => r.status === 200 });

  // Submit the return request (assistant-service pauses for confirmation here).
  const submitRes = chat(
    conversationId,
    headers,
    'Yes, please submit a return request for it. Reason: I changed my mind.',
  );
  check(submitRes, { 'submit return turn ok': (r) => r.status === 200 });

  // Confirm.
  const confirmRes = http.post(
    `${ASSISTANT_SERVICE_URL}/api/v1/conversations/${conversationId}/confirmations`,
    JSON.stringify({ confirm: true }),
    { headers, tags: { name: 'confirm_return' }, timeout: '60s' },
  );
  check(confirmRes, { 'confirmation turn ok': (r) => r.status === 200 });

  sleep(1);
}
