#!/usr/bin/env python3
"""Parse a TestBox JSON result for the Adobe current-patch watch.

Prints exactly one line to stdout: "<pass> <fail> <error> <where>" (with the
trailing where omitted when empty), or "UNPARSEABLE".

Every field is made safe for the shell/output files: totals must be integers
and WHERE (the result JSON's location.template, i.e. checked-out code on
PR-triggered runs) is flattened to one line, so a hostile or unusual response
body cannot inject a newline into GITHUB_OUTPUT, failure_detail or a summary row.
"""
import json
import sys


def one_line(value):
    return " ".join(str(value).split())


def parse(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except Exception:
        return "UNPARSEABLE"
    if not isinstance(data, dict):
        return "UNPARSEABLE"
    totals = []
    for key in ("totalPass", "totalFail", "totalError"):
        value = data.get(key, 0)
        if isinstance(value, bool):
            return "UNPARSEABLE"
        try:
            if isinstance(value, str):
                value = value.strip()
            totals.append(str(int(float(value))))
        except Exception:
            return "UNPARSEABLE"
    location = data.get("location") or {}
    where = one_line(location.get("template", "")) if isinstance(location, dict) else ""
    fields = totals + ([where] if where else [])
    return " ".join(fields)


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "/tmp/result.json"
    print(parse(path))


if __name__ == "__main__":
    main()
