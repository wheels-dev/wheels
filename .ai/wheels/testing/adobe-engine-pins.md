# Adobe engine pins and current-patch observation

The compatibility matrix does **not** track Adobe's latest patch by itself. Each
Adobe image is built from a pinned `cfengine` in two places:

| image | `ARG CFENGINE` default (Dockerfile) | `server.json` `app.cfengine` | last reviewed |
|---|---|---|---|
| `tools/docker/adobe2023` | `adobe@2023.0.11+330706` | same | 2026-11-30 (unchanged; coverage PR only) |
| `tools/docker/adobe2025` | `adobe@2025.0.06+331564` | same | 2026-11-30 (unchanged; coverage PR only) |

Both are wired to the same value; changing one without the other is a bug.
`tools/docker/adobe-patch-known-bad.json` records patches that the observational
watch has proven incompatible with Wheels, with evidence and a recheck date.

## Why "green" must name the build

An old pin means the matrix can be green while the patch users actually run is
broken — that is how the CF-4234761 replacement-escape change reached users
(#4649, #4715). Two mechanisms fix that:

1. **Every gating leg reports its build.** A `Record engine build` step runs
   `box server info --json` in the container and writes `engineVersion` to the
   job summary, the per-leg summary, and the matrix summary's
   **Engine builds observed** table. A green cell therefore means "green on this
   build", not "green on some pin".
2. **A non-blocking current-patch watch.** `.github/workflows/adobe-patch-watch.yml`
   (weekly, Mondays 09:00 UTC, also `workflow_dispatch`) resolves the newest
   `2023.x.y+<build>` and `2025.x.y+<build>` from ForgeBox, builds each image at
   that patch with `--build-arg CFENGINE=...`, runs the core SQLite suite, and
   reports the build it actually started. The observation jobs are `continue-on-error`; the resolve job is not.
   It is a separate workflow, so a red result cannot fail a PR or the
   release gate.
   Every matrix summary links to it. It runs on its schedule, on
   `workflow_dispatch`, and on a paths-limited `pull_request` when the observer
   or its known-bad list changes (so an edit validates itself; ordinary PRs
   never run it). Use
   `-f engine=adobe2023 -f version=2023.0.26+331018` to recheck one known-bad
   entry against the real registry version. A red *unknown* patch is labelled
   "not a known-bad patch; treat as Adobe-changed-or-Wheels-broke"; a patch in
   `adobe-patch-known-bad.json` whose suite runs reports `KNOWN-BAD (recheck
   <date>)` and stays non-blocking.
   **Known limitation (readiness failures):** the observer checks `/` readiness
   before it consults `adobe-patch-known-bad.json`. A listed known-bad patch
   that never returns 200 on `/` therefore exits at readiness and still
   opens/updates an issue (whose text says it is not known-bad), so such a
   patch is **not** non-blocking until this is fixed — tracked in #4764.
   (The 2026-12-15 u26/u14 rechecks failed this way.)

## Refresh policy (do not let a pin age again)

**Owner:** the release manager (currently `@bpamiri`) runs this on the **first
business day of each month**, and whenever Adobe ships a security update. If a
month is missed, the weekly observer's expired-known-bad path fails and
opens/updates an `adobe-patch-watch` issue — a missed rotation is visible, not
silent.

1. Resolve the newest patch for each major:
   ```bash
   curl -s "https://forgebox.io/api/v1/entry/adobe/versions?maxRows=200" \
     | jq -r '.data[].version' \
     | grep -E '^202[35]\.' | sort -V | tail -20
   ```
2. In `tools/docker/adobe2023` and `tools/docker/adobe2025`, update **both**
   `ARG CFENGINE=adobe@<version>` and `"cfengine":"adobe@<version>"`.
3. Rebuild and run the SQLite leg for each bumped engine:
   ```bash
   bash tools/test-matrix.sh --rebuild adobe2023 sqlite
   bash tools/test-matrix.sh --rebuild adobe2025 sqlite
   ```
   (Cold Adobe starts take several minutes; `tools/test-matrix.sh`'s local
   readiness budget can expire while the engine installs its CFPM packages —
   re-run once the container answers 200.)
4. Green: update the table above and remove any `adobe-patch-known-bad.json`
   entry for that engine. Red: do **not** re-pin away the failure — record it in
   `adobe-patch-known-bad.json` with the failing spec/line, the build, and a
   recheck date (max 30 days), and open an issue if it is a Wheels-side break.
5. Dispatch `adobe-patch-watch.yml` for the engine you bumped and confirm the
   summary names the new build.

### Current known-bad (2026-12-16)

| engine | patch | evidence | recheck |
|---|---|---|---|
| adobe2023 | `2023.0.26+331018` | `GET /wheels/core/tests?db=sqlite&format=json` → HTTP 500 at `vendor/wheels/model/sql.cfm` (`Wheels.UnbindableWhereValue` path). Instrumented stage-1 log on an image rebuilt at this patch: input `username='<masked literal>'` → `stage1=[username1?8]` instead of `username=?`; pinned u11 returns `username=?`. **Recheck 2026-12-15 (dispatch 49662031019, job 152963074083): the run failed in readiness and did NOT measure the suite** — `/` never returned 200 across 120 attempts (no `Suite HTTP status`/`Result` line; no `result.json`, artifact 974 B). **Local measurement 2026-12-16** (image rebuilt at this patch, CFPM packages installed): `/` → 200, suite → HTTP 500 at `sql.cfm:1548` (`$throwUnbindableWhereValue(element = local.element);`). | 2027-01-14 |
| adobe2023 | `2023.0.27+331060` | **Different from u26** — masked-where backreferences work on u27, and the suite runs instead of 500. Two u27 behavior changes break it: (1) `ReFind`/`ReMatch`/`ReMatchNoCase` return no match above ~64KB (64,000 chars matches; 100,000 returns 0); (2) in a function with a `request` parameter, bare `request.x =` writes the built-in scope while `IsDefined`/`StructKeyExists` see `arguments.request`, breaking `TenantResolver`. Watcher run 49479528657: `Suite HTTP status: 417`, 7411 pass/6 fail/4 error; reproduced locally on a rebuilt u27 image (HTTP 417, 7414/6/4, same specs). | 2027-01-14 |
| adobe2025 | `2025.0.14+332029` | Same masked-where suite failure at the same `sql.cfm` path on an image rebuilt at this patch. **Recheck 2026-12-15 (dispatch 49662053253, job 152963097253): failed in readiness** — `/` never returned 200 across 120 attempts; no suite totals and no `result.json` (artifact 974 B). **Local measurement 2026-12-16** (image rebuilt at this patch, packages installed): `/` → 200, suite → HTTP 500 at `sql.cfm:1548` (`$throwUnbindableWhereValue`). | 2027-01-14 |
| adobe2025 | `2025.0.15+332116` | **Different from u14** — CI facts (watcher run 49479528657): Engine build `2025.0.15+332116`, readiness passed (`/` → 200), `Suite HTTP status: 000` after the 900 s curl, no `result.json` (artifact 974 B). **Local reproduction (not observable in CI):** `/` → 200; suite still unanswered after >30 min at ~100% CPU; jstack shows `coldfusion.compiler.cfml40` frames (`jj_scan_token`/`generateParseException` via `FunctionParameters`/`lambdasDefinition`), with `vendor/wheels/tests/specs/model/crudSpec.cfc` open; single-bundle `parallelRunnerSpec` completed in 5 s after restart. Interpreted as an Adobe CFML compiler hang; the compiler mechanism is local evidence only. | 2027-01-14 |

A `recheck` date is a deadline, not a note: once it passes, the observer stops
treating the entry as known-bad (the job goes red and files/updates an issue)
instead of suppressing the failure forever. A green run that still has a
known-bad entry logs a warning to remove the stale entry.

This is a **Wheels/Adobe-patch incompatibility, not an Adobe outage**: the
masked-where `ReReplace(..., "\1?\8", "all")` path in
`vendor/wheels/model/sql.cfm` produces a corrupted element on u26/u14, so
the where parser rejects it. Users on those patches hit it; the gating matrix
cannot see it because its images predate the change.

**Can Wheels support the current patches?** Not yet, and the four entries above
are not one bug:

- **u26/u14 (masked-where)** — a Wheels-side workaround is feasible: replace the
  `ReReplace(..., "\1?\8", "all")` masking step in `sql.cfm` with an
  engine-neutral character walk (same shape as the #4646 `\u` fix). Tracked
  in #4763.
- **u27** — two separate Adobe changes need Wheels workarounds: avoid regex
  `ReFind`/`ReMatch` on inputs over ~64KB (use `FindNoCase` or slice first; the
  failing uses are in test code, `GuidesLinkSpec` and `onerrorSpec`), and stop
  relying on the ambiguous `request` token in `TenantResolver` (direct member
  access instead of `IsDefined`/`StructKeyExists` for this scope). Tracked in
  #4763; the request-scope change is the one that affects applications.
- **u15** — the CFML compiler does not terminate on valid code in
  `crudSpec.cfc`; that is Adobe's compiler, not a Wheels runtime path. A rewrite
  of the triggering construct may unblock the suite, but apps writing the same
  construct can hang too, so it should go to Adobe.
