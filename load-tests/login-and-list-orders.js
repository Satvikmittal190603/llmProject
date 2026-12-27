// Flow (a): customer logs in via Keycloak, then lists their own orders.
// Exercises: Keycloak password grant -> order-service GET /api/v1/orders.
import http from 'k6/http';
import { check, sleep } from 'k6';
import { login, authHeaders, DEMO_USERS } from './lib/auth.js';

const ORDER_SERVICE_URL = __ENV.ORDER_SERVICE_URL || 'http://localhost:8081';

// Local/demo load shape, not an SLA target: ramp to a modest 20 VUs over a
// couple of minutes. Override with SMOKE=1 for a quick manual check.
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

export default function () {
  const token = login(DEMO_USERS.customer1.username, DEMO_USERS.customer1.password);
  if (!token) return;

  const res = http.get(`${ORDER_SERVICE_URL}/api/v1/orders`, {
    headers: authHeaders(token),
    tags: { name: 'list_orders' },
  });

  check(res, {
    'list orders succeeded': (r) => r.status === 200,
    'has at least one order': (r) => Array.isArray(r.json()) && r.json().length > 0,
  });

  sleep(1);
}
