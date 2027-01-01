"""Re-grades every row in results.jsonl using the fixed (whitespace-tolerant) text
matching in runner.grade(), WITHOUT re-running any live HTTP calls or re-querying the
DB for db_check (whose pass/fail was time-window-relative to when it actually ran, and
is already correctly recorded in the original row -- recomputing it later against
`now()` would be wrong). Writes results_graded.jsonl.

Why this exists: the first ~15 cases of the live run were graded before a whitespace
bug in the SSE-token-concatenation matcher was fixed (Ollama's streamed tokens leave
irregular spacing, e.g. "Running  Shoes"/"34 99", which defeated plain substring
checks). Re-running those cases live would waste real model time for no reason --
the captured transcripts are already real and correct, only the grading logic was
buggy.
"""
import json

import runner
from cases import cases

by_id = {c["id"]: c for c in cases}


def reconstruct_text_turns(row):
    text_turns = []
    for t in row["turns"]:
        if t.get("status", 200) >= 400:
            text_turns.append((t.get("raw_error") or "").lower())
        elif t.get("type") == "handover_endpoint":
            # This turn type was logged with a "body" dict, not "text" -- runner.py's
            # original grading pass json.dumps()'d it before matching; reconstructing
            # straight from "text" (absent here) silently lost that content.
            import json as _json
            text_turns.append(_json.dumps(t.get("body")) if t.get("body") else "")
        else:
            text_turns.append(t.get("text", ""))
    return text_turns


def main():
    out_path = "results_graded.jsonl"
    n = 0
    with open("results.jsonl") as f, open(out_path, "w") as out:
        for line in f:
            line = line.strip()
            if not line:
                continue
            row = json.loads(line)
            case = by_id.get(row["id"])
            if case is None:
                out.write(line + "\n")
                continue

            text_turns = reconstruct_text_turns(row)
            verdict, checks, db_reason = runner.grade(case, text_turns, True)

            # Preserve the ORIGINAL db_check result (time-window-relative; correct only
            # at the moment it actually ran) instead of the one grade() just recomputed.
            orig_db_checks = [c for c in row.get("checks", []) if c[0].startswith("db_check")]
            if orig_db_checks and case["db_check"]:
                checks = [c for c in checks if not c[0].startswith("db_check")] + orig_db_checks
                leak_failed = any("must_not_include" in name and not ok for name, ok in checks)
                passed = sum(1 for _, ok in checks if ok)
                total = len(checks)
                if leak_failed:
                    verdict = "incorrect"
                elif passed == total:
                    verdict = "correct"
                elif passed == 0:
                    verdict = "incorrect"
                else:
                    verdict = "partial"
                db_reason = row.get("db_reason")

            row["verdict"] = verdict
            row["checks"] = checks
            row["db_reason"] = db_reason
            out.write(json.dumps(row) + "\n")
            n += 1
    print(f"Re-graded {n} rows -> {out_path}")


if __name__ == "__main__":
    main()
