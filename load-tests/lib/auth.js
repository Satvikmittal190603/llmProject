// Shared Keycloak password-grant login, same request shape as customer-chat-web's
// src/lib/authClient.ts (see llmProject/README.md's local-testing curl example).
import http from 'k6/http';
import { check } from 'k6';

const KEYCLOAK_URL = __ENV.KEYCLOAK_URL || 'http://localhost:8080';
const KEYCLOAK_REALM = __ENV.KEYCLOAK_REALM || 'support-assistant';
const KEYCLOAK_CLIENT_ID = __ENV.KEYCLOAK_CLIENT_ID || 'support-assistant-app';

// Demo users seeded by llmProject/infra/keycloak/support-assistant-realm.json —
// never real credentials.
export const DEMO_USERS = {
  customer1: { username: 'demo-customer-1', password: 'password' },
  customer2: { username: 'demo-customer-2', password: 'password' },
  admin: { username: 'demo-admin-1', password: 'password' },
};

export function login(username, password) {
  const res = http.post(
    `${KEYCLOAK_URL}/realms/${KEYCLOAK_REALM}/protocol/openid-connect/token`,
    {
      client_id: KEYCLOAK_CLIENT_ID,
      grant_type: 'password',
      username,
      password,
    },
    { tags: { name: 'keycloak_login' } },
  );

  check(res, { 'login succeeded': (r) => r.status === 200 });

  if (res.status !== 200) {
    return null;
  }
  return res.json('access_token');
}

export function authHeaders(token) {
  return { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
}
