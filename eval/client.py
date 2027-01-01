"""Thin HTTP client for the live Milestone 5 evaluation harness.

No third-party deps (no `requests`) -- stdlib `urllib` only, since the eval
runs against services on localhost and we don't want a pip install to be a
precondition for reproducing this report.
"""
import json
import subprocess
import time
import urllib.error
import urllib.request

KEYCLOAK_TOKEN_URL = "http://localhost:8080/realms/support-assistant/protocol/openid-connect/token"
ASSISTANT_BASE = "http://localhost:8085"


def get_token(username: str, password: str = "password") -> str:
    import urllib.parse
    body = urllib.parse.urlencode({
        "client_id": "support-assistant-app",
        "grant_type": "password",
        "username": username,
        "password": password,
    }).encode()
    req = urllib.request.Request(KEYCLOAK_TOKEN_URL, data=body, method="POST")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read())["access_token"]


def _request(method: str, path: str, token: str, payload=None, timeout=180):
    url = ASSISTANT_BASE + path
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, raw
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        return e.code, raw


def _parse_sse(raw: str) -> str:
    """Concatenate `data: <chunk>` lines (Spring's text/event-stream of a Flux<String>)."""
    out = []
    for line in raw.split("\n"):
        if line.startswith("data:"):
            out.append(line[5:])
    return "".join(out)


def start_conversation(token: str):
    status, raw = _request("POST", "/api/v1/conversations", token)
    if status != 201:
        raise RuntimeError(f"start_conversation failed: {status} {raw}")
    return json.loads(raw)["id"]


def send_message(token: str, conv_id, message: str, timeout=180):
    t0 = time.time()
    status, raw = _request("POST", f"/api/v1/conversations/{conv_id}/messages", token,
                            {"message": message}, timeout=timeout)
    elapsed = time.time() - t0
    if status >= 400:
        return {"status": status, "text": "", "raw_error": raw, "elapsed": elapsed}
    return {"status": status, "text": _parse_sse(raw), "raw_error": None, "elapsed": elapsed}


def send_confirmation(token: str, conv_id, confirm: bool, timeout=180):
    t0 = time.time()
    status, raw = _request("POST", f"/api/v1/conversations/{conv_id}/confirmations", token,
                            {"confirm": confirm}, timeout=timeout)
    elapsed = time.time() - t0
    if status >= 400:
        return {"status": status, "text": "", "raw_error": raw, "elapsed": elapsed}
    return {"status": status, "text": _parse_sse(raw), "raw_error": None, "elapsed": elapsed}


def request_handover(token: str, conv_id, timeout=60):
    status, raw = _request("POST", f"/api/v1/conversations/{conv_id}/handover", token, timeout=timeout)
    if status >= 400:
        return {"status": status, "body": None, "raw_error": raw}
    return {"status": status, "body": json.loads(raw), "raw_error": None}


def db_query(dbname: str, sql: str):
    """Runs a read query against the real Postgres container via docker exec + psql.
    Returns rows as list[list[str]] (psql -t -A -F'|' unaligned output)."""
    cmd = [
        "docker", "exec", "support-assistant-postgres-1",
        "psql", "-U", "postgres", "-d", dbname, "-t", "-A", "-F", "|", "-c", sql,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        raise RuntimeError(f"db_query failed: {result.stderr}")
    lines = [l for l in result.stdout.split("\n") if l.strip() != ""]
    return [l.split("|") for l in lines]
