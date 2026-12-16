#!/usr/bin/env python3
"""Fixture tests for tools/ci/adobe_patch_watch_result.py (#4767).

The parser output feeds PASS/FAIL/ERROR/WHERE, failure_detail, GITHUB_OUTPUT and
the annotation lines. A newline in the response body must not reach any of
them: WHERE is location.template (checked-out code on PR-triggered runs), and
totals are validated as integers.
"""
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import adobe_patch_watch_result as parser  # noqa: E402


def parse_json(payload):
    tmp = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
    try:
        if isinstance(payload, str):
            tmp.write(payload)
        else:
            json.dump(payload, tmp)
        tmp.close()
        return parser.parse(tmp.name)
    finally:
        os.unlink(tmp.name)


def expect(name, cond, info=""):
    if not cond:
        raise AssertionError("%s: %s" % (name, info))
    print("PASS", name)


def main():
    expect(
        "plain result",
        parse_json({"totalPass": 7411, "totalFail": 6, "totalError": 4, "location": {"template": ""}})
        == "7411 6 4",
    )
    expect(
        "float totals become integers",
        parse_json({"totalPass": 7520.0, "totalFail": 6.0, "totalError": 4.0, "location": {}})
        == "7520 6 4",
    )
    expect(
        "template is the fourth field",
        parse_json(
            {"totalPass": 1, "totalFail": 0, "totalError": 0, "location": {"template": "/wheels/core/tests"}}
        )
        == "1 0 0 /wheels/core/tests",
    )
    bad = parse_json(
        {
            "totalPass": 1,
            "totalFail": 0,
            "totalError": 0,
            "location": {"template": "x\n::error::injected\r\nsecond line"},
        }
    )
    expect("newline template is flattened", "\n" not in bad and "\r" not in bad, repr(bad))
    expect("newline template keeps one field", bad == "1 0 0 x ::error::injected second line", repr(bad))
    expect(
        "newline in totals is UNPARSEABLE",
        parse_json({"totalPass": "1\n::error::injected", "totalFail": 0, "totalError": 0})
        == "UNPARSEABLE",
    )
    expect("non-numeric total is UNPARSEABLE", parse_json({"totalPass": "many"}) == "UNPARSEABLE")
    expect("missing totals default to zero", parse_json({"location": {}}) == "0 0 0")
    expect("malformed json is UNPARSEABLE", parse_json("{not json") == "UNPARSEABLE")
    expect("non-object json is UNPARSEABLE", parse_json("[1,2,3]") == "UNPARSEABLE")
    expect("non-object location is dropped", parse_json({"location": "nope"}) == "0 0 0")
    expect("missing file is UNPARSEABLE", parser.parse("/nonexistent-result.json") == "UNPARSEABLE")
    print("All adobe-patch-watch result fixtures passed.")


if __name__ == "__main__":
    main()
