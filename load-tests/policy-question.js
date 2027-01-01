// Flow (c): a customer asks a policy question against knowledge-service.
// Exercises: Keycloak login -> knowledge-service POST /api/v1/policy-questions
// (retrieval + a real chat-model call per request, so latency here is
// dominated by the configured model provider, not the service itself).
//
// setup() best-effort uploads the returns policy (as demo-admin-1) so the
// question has an actual indexed passage to cite instead of only exercising
// the decline path (FR-09) — if ingestion needs embeddings and no model
// provider is reachable, this is skipped and the script still runs.
import http from 'k6/http';
import { check, sleep } from 'k6';
import { login, authHeaders, DEMO_USERS } from './lib/auth.js';

const KNOWLEDGE_SERVICE_URL = __ENV.KNOWLEDGE_SERVICE_URL || 'http://localhost:8084';

const RETURNS_POLICY_MD = `# Returns Policy

Most items may be returned within 30 days of delivery, unworn and with the original
tags attached. Footwear must be returned in its original box.

Final-sale items, including underwear, swimwear, and anything marked "clearance," cannot
be returned or exchanged under any circumstances.

Once a return is received and inspected, the refund is issued to the original payment
method within 5 business days. Store credit is never issued automatically; customers
must request it explicitly if they prefer it to a refund.
`;

export const options = {
  stages: __ENV.SMOKE
    ? [{ duration: '10s', target: 2 }]
    : [
        { duration: '30s', target: 5 },
        { duration: '1m', target: 20 },
        { duration: '2m', target: 20 },
        { duration: '30s', target: 0 },
      ],
};

export function setup() {
  const adminToken = login(DEMO_USERS.admin.username, DEMO_USERS.admin.password);
  if (!adminToken) return;

  const res = http.post(
    `${KNOWLEDGE_SERVICE_URL}/api/v1/documents`,
    {
      file: http.file(RETURNS_POLICY_MD, 'returns-policy.md', 'text/markdown'),
      title: 'Returns Policy',
      version: '1',
      effectiveDate: '2024-01-01',
    },
    {
      headers: { Authorization: `Bearer ${adminToken}` },
      tags: { name: 'upload_policy_document' },
    },
  );
  if (res.status !== 200) {
    console.warn(`setup: policy document upload returned ${res.status} (model provider may be unavailable) - continuing, policy-questions will likely decline`);
  }
}

export default function () {
  const token = login(DEMO_USERS.customer1.username, DEMO_USERS.customer1.password);
  if (!token) return;

  const res = http.post(
    `${KNOWLEDGE_SERVICE_URL}/api/v1/policy-questions`,
    JSON.stringify({ question: 'How many days do I have to return an item?' }),
    { headers: authHeaders(token), tags: { name: 'policy_question' } },
  );

  check(res, { 'policy question answered': (r) => r.status === 200 });

  sleep(1);
}
