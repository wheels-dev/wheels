#!/usr/bin/env python3
"""Fixture tests for tools/ci/adobe_patch_watch_verdict.py (issue #4764).

The observer used to exit at the readiness check before consulting
adobe-patch-known-bad.json, so a listed known-bad patch that never served /
was filed again as an unknown failure. These cases pin the verdict for both
failure phases and the recheck-expiry rule, without Docker or the network.
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
VERDICT = os.path.join(HERE, "adobe_patch_watch_verdict.py")
TODAY = "2026-12-16"

KNOWN_BAD = {
    "adobe2023": {
        "2023.0.26+331018": {
            "status": "known-bad",
            "recheck": "2027-01-14",
            "reason": "masked-where ReReplace corruption",
        },
        "2023.0.27+331060": {
            "status": "known-bad",
            "recheck": "2026-12-01",
            "reason": "expired entry",
        },
        "2023.0.28+331099": {
            "status": "known-bad",
            "recheck": "not-a-date",
            "reason": "invalid recheck date",
        },
    }
}


def run_case(kind, detail, version):
    tmp = tempfile.mkdtemp(prefix="adobe-verdict-")
    kb = os.path.join(tmp, "known-bad.json")
    summary = os.path.join(tmp, "summary.md")
    out = os.path.join(tmp, "output.txt")
    with open(kb, "w") as fh:
        json.dump(KNOWN_BAD, fh)
    cmd = [
        sys.executable,
        VERDICT,
        "--engine", "adobe2023",
        "--version", version,
        "--build", version,
        "--failure-kind", kind,
        "--failure-detail", detail,
        "--known-bad", kb,
        "--today", TODAY,
        "--summary", summary,
        "--github-output", out,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    summary_text = open(summary).read() if os.path.exists(summary) else ""
    output_text = open(out).read() if os.path.exists(out) else ""
    return proc.returncode, proc.stdout + proc.stderr, summary_text, output_text


def expect(name, cond, info=""):
    if not cond:
        raise AssertionError("%s: %s" % (name, info))
    print("PASS", name)


def main():
    # 1. Known-bad patch that fails at READINESS is classified, not re-filed.
    code, text, summary, out = run_case(
        "readiness", "engine never became ready (last HTTP 000)", "2023.0.26+331018"
    )
    expect("readiness+known-bad exits 0", code == 0, text)
    expect("readiness+known-bad reports KNOWN-BAD", "KNOWN-BAD (recheck 2027-01-14)" in text, text)
    expect("readiness+known-bad has no error annotation", "::error::" not in text, text)
    expect("readiness+known-bad summary verdict", "KNOWN-BAD (recheck 2027-01-14; readiness failure)" in summary, summary)
    expect("readiness+known-bad state ok", "known_bad_state=ok" in out, out)

    # 2. Expired known-bad entry stops suppressing a readiness failure.
    code, text, summary, out = run_case(
        "readiness", "engine never became ready (last HTTP 000)", "2023.0.27+331060"
    )
    expect("readiness+expired exits 1", code == 1, text)
    expect("readiness+expired says expired", "is expired (recheck 2026-12-01); it no longer suppresses this failure" in text, text)
    expect("readiness+expired summary", "KNOWN-BAD EXPIRED (expired, recheck 2026-12-01) — suppression removed (engine never became ready)" in summary, summary)
    expect("readiness+expired state", "known_bad_state=expired" in out, out)

    # 3. Invalid recheck date is treated as expired (never silently honoured).
    code, text, summary, out = run_case(
        "readiness", "engine never became ready (last HTTP 000)", "2023.0.28+331099"
    )
    expect("readiness+invalid exits 1", code == 1, text)
    expect("readiness+invalid says invalid", "is invalid (recheck not-a-date)" in text, text)

    # 4. An UNLISTED patch failing at readiness still fails loudly, with the phase named.
    code, text, summary, out = run_case(
        "readiness", "engine never became ready (last HTTP 000)", "2023.0.99+999999"
    )
    expect("readiness+unknown exits 1", code == 1, text)
    expect("readiness+unknown error names readiness", "engine never became ready (last HTTP 000) on the current patch — not listed known-bad" in text, text)
    expect("readiness+unknown summary", "FAILED (readiness) — not a known-bad patch" in summary, summary)
    expect("readiness+unknown state none", "known_bad_state=none" in out, out)

    # 5. Suite failure + known-bad (existing behaviour preserved).
    code, text, summary, out = run_case(
        "suite", "suite failed (pass=7411 fail=6 error=4 where=; HTTP 417)", "2023.0.26+331018"
    )
    expect("suite+known-bad exits 0", code == 0, text)
    expect("suite+known-bad reports KNOWN-BAD", "KNOWN-BAD (recheck 2027-01-14)" in text, text)

    # 6. Suite failure + unlisted patch still exits 1.
    code, text, summary, out = run_case(
        "suite", "suite failed (pass=0 fail=1 error=0 where=; HTTP 200)", "2023.0.99+999999"
    )
    expect("suite+unknown exits 1", code == 1, text)
    expect("suite+unknown error names suite", "suite failed (pass=0 fail=1 error=0 where=; HTTP 200) on the current patch — not listed known-bad" in text, text)

    # 7. Green suite with a stale known-bad entry warns, stays green.
    code, text, summary, out = run_case("", "", "2023.0.26+331018")
    expect("green+known-bad exits 0", code == 0, text)
    expect("green+known-bad warns stale", "remove the stale entry" in text, text)

    # 8. Green suite without an entry stays green.
    code, text, summary, out = run_case("", "", "2023.0.99+999999")
    expect("green+unknown exits 0", code == 0, text)
    expect("green+unknown summary", "green on the current patch" in summary, summary)

    print("All adobe-patch-watch verdict fixtures passed.")


if __name__ == "__main__":
    main()
