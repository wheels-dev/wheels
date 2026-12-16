#!/usr/bin/env python3
"""Verdict for one adobe-patch-watch observation.

Reads the known-bad list, applies the recheck-date rule, and decides whether a
failure is suppressed (KNOWN-BAD), still red (unknown patch or expired entry),
or whether a green suite leaves a stale entry. Handles BOTH failure phases:
readiness (the engine never served `/`) and suite failure. The same
classification is used for both so a listed known-bad patch that fails at
readiness is not re-filed as an unknown failure on every run.

Prints the human log lines, appends the summary rows, writes
`known_bad_state` to GITHUB_OUTPUT (when given), and exits 0 (suppressed or
green) or 1 (red).
"""
import argparse
import datetime
import json
import sys


def one_line(value):
    """Collapse newlines/control whitespace so a value cannot split a GitHub
    workflow command (::warning::/::error::) or a summary row. WHERE comes from
    the runner's location.template, i.e. checked-out code on PR-triggered runs."""
    return " ".join(str(value).split())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--build", default="unknown")
    ap.add_argument("--failure-kind", default="", choices=["", "readiness", "suite"])
    ap.add_argument("--failure-detail", default="")
    ap.add_argument("--known-bad", default="tools/docker/adobe-patch-known-bad.json")
    ap.add_argument("--today", default="", help="ISO date override for tests")
    ap.add_argument("--summary", default="", help="file to append the verdict rows to")
    ap.add_argument("--github-output", default="", help="file to append known_bad_state to")
    args = ap.parse_args()

    try:
        data = json.load(open(args.known_bad))
    except Exception:
        data = {}
    entry = data.get(args.engine, {}).get(args.version) if isinstance(data, dict) else None
    reason = entry.get("reason", "") if entry else ""
    recheck = entry.get("recheck", "") if entry else ""

    state = "none"
    if entry:
        try:
            due = datetime.date.fromisoformat(recheck)
        except Exception:
            state = "invalid"
        else:
            today = datetime.date.fromisoformat(args.today) if args.today else datetime.date.today()
            state = "expired" if today > due else "ok"

    engine = one_line(args.engine)
    version = one_line(args.version)
    build = one_line(args.build)
    detail = one_line(args.failure_detail)
    reason = one_line(reason)
    recheck = one_line(recheck)

    if args.github_output:
        with open(args.github_output, "a") as fh:
            fh.write("known_bad_state=%s\n" % state)

    def summary(*lines):
        if args.summary:
            with open(args.summary, "a") as fh:
                for line in lines:
                    fh.write(line + "\n")

    phase_label = "engine never became ready" if args.failure_kind == "readiness" else "suite failed"
    failed = args.failure_kind != ""

    if failed:
        if entry:
            if state != "ok":
                print(
                    "::error::known-bad entry for %s %s is %s (recheck %s); "
                    "it no longer suppresses this failure"
                    % (engine, version, state, recheck or "missing")
                )
                summary(
                    "| Verdict | :x: KNOWN-BAD EXPIRED (%s, recheck %s) — suppression removed (%s) |"
                    % (state, recheck or "missing", phase_label),
                    "| Reason | %s |" % reason,
                )
                return 1
            print("KNOWN-BAD (recheck %s): %s" % (recheck, reason))
            print(
                "::warning::%s %s: %s but this patch is listed known-bad (recheck %s): %s"
                % (engine, build, detail, recheck, reason)
            )
            summary(
                "| Verdict | :warning: KNOWN-BAD (recheck %s; %s failure) |"
                % (recheck, args.failure_kind),
                "| Reason | %s |" % reason,
            )
            return 0
        print(
            "::error::%s %s: %s on the current patch — not listed known-bad"
            % (engine, build, detail)
        )
        summary(
            "| Verdict | :x: FAILED (%s) — not a known-bad patch; treat as "
            "Adobe-changed-or-Wheels-broke and investigate |" % args.failure_kind
        )
        return 1

    if entry:
        print(
            "::warning::%s %s is listed known-bad (recheck %s) but the suite is green; "
            "remove the stale entry" % (engine, version, recheck)
        )
        summary(
            "| Verdict | :white_check_mark: green, but the known-bad entry is stale — remove it |"
        )
    else:
        summary("| Verdict | :white_check_mark: green on the current patch |")
    return 0


if __name__ == "__main__":
    sys.exit(main())
