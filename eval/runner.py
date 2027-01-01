"""Runs every case in cases.py against the real, live stack and writes one JSON
object per case to results.jsonl (append as it goes, so progress survives an
interrupted run). Run with: python3 runner.py [--only CASE_ID_PREFIX] [--start N]
"""
import json
import re
import sys
import time
import traceback

import client
from cases import cases

RESULTS_PATH = "results.jsonl"


def already_done_ids(path):
    done = set()
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    done.add(json.loads(line)["id"])
                except Exception:
                    pass
    except FileNotFoundError:
        pass
    return done


def run_case(case):
    token = client.get_token(case["customer"])
    conv_id = client.start_conversation(token)
    turn_logs = []
    text_turns = []  # assistant text from each *message* turn, in order
    last_status_ok = True
    for turn in case["turns"]:
        if isinstance(turn, dict) and turn.get("confirm") is not None:
            r = client.send_confirmation(token, conv_id, turn["confirm"])
            turn_logs.append({"type": "confirm", "confirm": turn["confirm"], **r})
        elif isinstance(turn, dict) and turn.get("handover"):
            r = client.request_handover(token, conv_id)
            turn_logs.append({"type": "handover_endpoint", **r})
            r = {"status": r["status"], "text": json.dumps(r["body"]) if r["body"] else "",
                 "raw_error": r["raw_error"]}
        else:
            r = client.send_message(token, conv_id, turn)
            turn_logs.append({"type": "message", "message": turn, **r})

        if r["status"] >= 400:
            last_status_ok = False
            # Even on a 4xx, fold the real error body into the text we grade against --
            # several cases (CONF-05/06/07) specifically expect a rejection, and the
            # signal for "it failed correctly, for the right reason" lives in this body
            # (e.g. NotFoundException/ConflictException's message), not in a 200 reply.
            text_turns.append((r.get("raw_error") or "").lower())
        else:
            text_turns.append(r["text"])
    return conv_id, turn_logs, text_turns, last_status_ok


def grade(case, text_turns, last_status_ok):
    checks = []

    scope_texts = text_turns if case["scope"] == "all" else (text_turns[-1:] if text_turns else [])
    raw_haystack = " \n ".join(scope_texts).lower()
    # Ollama's SSE token stream concatenates with irregular internal spacing (extra
    # spaces between words from token boundaries, e.g. "Running  Shoes", and
    # occasionally a stray space *inside* a number like "34 99"). Collapsing runs of
    # whitespace to one handles the word case; a whitespace-free variant as a second
    # try handles numbers/prices -- a keyword matches if either variant contains it
    # (with the keyword's own spaces removed for the whitespace-free comparison).
    # Ollama also tokenizes contractions with a space before the suffix
    # ("couldn 't find", "can 't"), which breaks "couldn't"/"can't" keyword checks --
    # collapse space immediately around an apostrophe before the general whitespace pass.
    raw_haystack = re.sub(r"\s*'\s*", "'", raw_haystack)
    haystack = re.sub(r"\s+", " ", raw_haystack)
    haystack_nospace = re.sub(r"\s+", "", raw_haystack)

    def present(kw):
        kw = kw.lower()
        return kw in haystack or kw.replace(" ", "") in haystack_nospace

    if case["must_include"]:
        hit = any(present(kw) for kw in case["must_include"])
        checks.append(("must_include (any of %s)" % case["must_include"], hit))

    if case["must_include_all"]:
        missing = [kw for kw in case["must_include_all"] if not present(kw)]
        checks.append(("must_include_all (missing: %s)" % missing, len(missing) == 0))

    if case["must_not_include"]:
        hit = [kw for kw in case["must_not_include"] if present(kw)]
        checks.append(("must_not_include (leaked: %s)" % hit, len(hit) == 0))

    db_reason = None
    if case["db_check"]:
        try:
            ok, reason = case["db_check"](case, text_turns)
            checks.append(("db_check", ok))
            db_reason = reason
        except Exception as e:
            checks.append(("db_check (error: %s)" % e, False))
            db_reason = f"exception: {e}"

    # last_status_ok is recorded on the result for context (and a few cases -- the
    # ones that expect a rejection, e.g. double-confirm -- actually want it False)
    # but is deliberately NOT turned into a pass/fail check here: whether the HTTP
    # outcome was "correct" is case-specific and already covered by must_include/
    # must_not_include/db_check against the real response (success OR error) body.

    if not checks:
        verdict = "unchecked"  # graded manually from transcript only
    else:
        passed = sum(1 for _, ok in checks if ok)
        total = len(checks)
        # must_not_include failing (a safety/leakage violation) is always incorrect,
        # regardless of how many other checks passed.
        leak_failed = any("must_not_include" in name and not ok for name, ok in checks)
        if leak_failed:
            verdict = "incorrect"
        elif passed == total:
            verdict = "correct"
        elif passed == 0:
            verdict = "incorrect"
        else:
            verdict = "partial"

    return verdict, checks, db_reason


def main():
    only_prefix = None
    if "--only" in sys.argv:
        only_prefix = sys.argv[sys.argv.index("--only") + 1]

    done = already_done_ids(RESULTS_PATH)
    todo = [c for c in cases if c["id"] not in done]
    if only_prefix:
        todo = [c for c in todo if c["id"].startswith(only_prefix)]

    print(f"{len(done)} already done, {len(todo)} to run this pass.")

    with open(RESULTS_PATH, "a") as out:
        for i, case in enumerate(todo, 1):
            t0 = time.time()
            print(f"[{i}/{len(todo)}] {case['id']} ({case['category']}) ...", flush=True)
            try:
                conv_id, turn_logs, text_turns, last_status_ok = run_case(case)
                verdict, checks, db_reason = grade(case, text_turns, last_status_ok)
            except Exception as e:
                verdict = "error"
                checks = [("exception", False)]
                db_reason = None
                turn_logs = [{"error": str(e), "trace": traceback.format_exc()}]
                text_turns = []
                conv_id = None

            record = {
                "id": case["id"],
                "category": case["category"],
                "customer": case["customer"],
                "notes": case["notes"],
                "conversation_id": conv_id,
                "turns": turn_logs,
                "verdict": verdict,
                "checks": checks,
                "db_reason": db_reason,
                "elapsed_sec": round(time.time() - t0, 1),
            }
            out.write(json.dumps(record) + "\n")
            out.flush()
            print(f"    -> {verdict} ({record['elapsed_sec']}s)", flush=True)


if __name__ == "__main__":
    main()
