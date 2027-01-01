"""One-off NFR-08 spot check: assistant-service restarted with
RATE_LIMIT_MESSAGES_PER_MINUTE=3 (default is 20; scaled down purely so this finishes
in seconds instead of needing 21 real requests within one real minute -- the
mechanism under test, Bucket4j consuming from a per-subject Redis bucket in
RateLimitFilter, doesn't care about the absolute number). Not part of the main 233
-- recorded separately since it needs its own service restart.
"""
import concurrent.futures
import json

import client

CUSTOMER_1 = "demo-customer-1"
CUSTOMER_2 = "demo-customer-2"


def fire(customer, msg):
    token = client.get_token(customer)
    conv = client.start_conversation(token)
    r = client.send_message(token, conv, msg, timeout=60)
    return r["status"], r.get("raw_error"), r.get("text", "")[:80]


def main():
    results = {}

    # 5 concurrent requests for customer-1 against a 3/minute bucket: expect exactly
    # 3 succeed (200), 2 rejected (429) -- consumed at request arrival (RateLimitFilter
    # runs before the controller), independent of how long each downstream call takes.
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
        futs = [ex.submit(fire, CUSTOMER_1, f"hi {i}") for i in range(5)]
        c1_results = [f.result() for f in futs]
    results["customer_1_burst_of_5"] = c1_results

    # Immediately after: customer-2 should be completely unaffected (separate bucket
    # key, "rate-limit:messages:<subject>") -- expect 200.
    results["customer_2_unaffected"] = fire(CUSTOMER_2, "hello")

    with open("rate_limit_results.json", "w") as f:
        json.dump(results, f, indent=2)
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
