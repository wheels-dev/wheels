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
   `adobe-patch-known-bad.json` reports `KNOWN-BAD (recheck <date>)` and stays
   non-blocking. This includes a readiness failure (the engine never serves
   `/`): it is classified against the same list, so a listed patch stays
   KNOWN-BAD rather than re-opening an issue every run, while an unlisted
   readiness failure still fails loudly and the issue says the engine never
   became ready.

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

### Current known-bad (refreshed 2026-12-16; watcher runs 2026-12-17 UTC)

**Current patches, measured on develop `f607d79a5` (all three #4763 slices merged):**

- **adobe2023 `2023.0.27+331060` (u27) — green.** [Run 49961749210](https://github.com/wheels-dev/wheels/actions/runs/49961749210), job 153998502966: Engine build `2023.0.27+331060`; `Suite HTTP status: 200`; `pass=7551 fail=0 error=0`. The observer warned that the listed entry was stale-green, so `2023.0.27+331060` is **removed** from `tools/docker/adobe-patch-known-bad.json`.
- **adobe2025 `2025.0.15+332116` (u15) — still failing.** [Run 49961749210](https://github.com/wheels-dev/wheels/actions/runs/49961749210), job 153998502954: Engine build `2025.0.15+332116`; readiness passed (`/` → 200); `Suite HTTP status: 000` after the 900 s curl; `Result: UNPARSEABLE`; no `result.json` (artifact 2855 B = known-bad JSON only). The entry is **retained**; this is the Adobe-side compiler non-termination described below.

**Older patches (no longer current):**

- **adobe2023 `2023.0.26+331018` (u26)** and **adobe2025 `2025.0.14+332029` (u14)**: the 2026-12-16 rechecks and their retries — runs [49961846819](https://github.com/wheels-dev/wheels/actions/runs/49961846819) / [49965231545](https://github.com/wheels-dev/wheels/actions/runs/49965231545) for u26 and [49961849875](https://github.com/wheels-dev/wheels/actions/runs/49961849875) / [49965235534](https://github.com/wheels-dev/wheels/actions/runs/49965235534) for u14 — all failed at **readiness** (`engine never became ready (last HTTP 500)` across 120 attempts). They produced no `Engine build` / `Suite HTTP status` / `Result` line and no `result.json` (artifact 2855 B = known-bad JSON only). The masked-where corruption was fixed by #4769 and validated on the pinned engines, but these watcher runs **did not measure the suite**; the entries are **retained pending a green watcher suite run**, not because the fix is known to have failed.

| engine | patch | evidence | recheck |
|---|---|---|---|
| adobe2023 | `2023.0.26+331018` | **Retained pending a suite measurement.** 2026-12-16 rechecks (runs above) failed at readiness; no suite, no `result.json`, artifact 2855 B. The masked-where `ReReplace(..., "\1?\8", "all")` bug was fixed by #4769 and its pinned-engine tests pass, but these runs did not exercise the suite. Original local measurement (2026-11-30): `GET /wheels/core/tests?db=sqlite&format=json` → HTTP 500 at `vendor/wheels/model/sql.cfm` (`Wheels.UnbindableWhereValue`). Delete after a green watcher run. | 2027-01-15 |
| adobe2025 | `2025.0.14+332029` | **Retained pending a suite measurement.** Same 2026-12-16 readiness failure on both attempts; no suite, no `result.json`, artifact 2855 B. The masked-where bug was fixed by #4769 and its pinned-engine tests pass, but these runs did not exercise the suite. Original local measurement (2026-12-16): `/` → 200, suite → HTTP 500 at `sql.cfm:1548` (`$throwUnbindableWhereValue`). Delete after a green watcher run. | 2027-01-15 |
| adobe2025 | `2025.0.15+332116` | **Adobe-side compiler hang.** Watcher run 49961749210 (job 153998502954): Engine build `2025.0.15+332116`, readiness passed (`/` → 200), `Suite HTTP status: 000` after the 900 s curl, `Result: UNPARSEABLE`, no `result.json` (artifact 2855 B). Previous watcher run 49479528657 showed the same build/readiness/000/no-result. **Local reproduction (not observable in CI):** `/` → 200; suite still unanswered after >30 min at ~100% CPU; jstack shows `coldfusion.compiler.cfml40` frames (`jj_scan_token`/`generateParseException` via `FunctionParameters`/`lambdasDefinition`), with `vendor/wheels/tests/specs/model/crudSpec.cfc` open; single-bundle `parallelRunnerSpec` completed in 5 s after restart. Interpreted as an Adobe CFML compiler hang; the compiler mechanism is local evidence only. | 2027-01-15 |

A `recheck` date is a deadline, not a note: once it passes, the observer stops
treating the entry as known-bad (the job goes red and files/updates an issue)
instead of suppressing the failure forever. A green run that still has a
known-bad entry logs a warning to remove the stale entry.

This is **not one bug**:

- **u26/u14 (masked-where)** — the `ReReplace(..., "\1?\8", "all")` corruption in
  `vendor/wheels/model/sql.cfm` is fixed by #4769. Their entries remain above
  only because the 2026-12-16 rechecks failed at readiness before running the
  suite; they are deleted only after a genuine green watcher run.
- **u27 (current 2023 patch)** — the `ReFind`/`ReMatch` ~64 KB cap and the
  `request`-parameter ambiguity are fixed by #4771 and #4772. The current
  `2023.0.27+331060` patch is green in watcher run 49961749210
  (`Suite HTTP status: 200`, pass=7551 fail=0 error=0); its entry is removed.
- **u15 (current 2025 patch)** — the CFML compiler does not terminate on valid
  code in `crudSpec.cfc`; that is Adobe's compiler, not a Wheels runtime path.
  No Wheels workaround is known, so the entry remains. Apps writing the same
  construct can hang too; this should go to Adobe.

**Can Wheels support the current patches? Partly.** The current Adobe CF 2023
patch `2023.0.27+331060` (u27) is green on the watcher (run 49961749210:
`Suite HTTP status: 200`, pass=7551 fail=0 error=0), with all three #4763
slices merged. The current Adobe CF 2025 patch `2025.0.15+332116` (u15) still
fails with `Suite HTTP status: 000` after 900 s and no `result.json`: its
suite never returns because of the Adobe-side compiler hang. So Wheels supports
the current 2023 patch but **not** the current 2025 patch. The older u26/u14
patches are not current; #4769 fixed their masked-where bug, but their 2026-12-16
watcher rechecks failed at readiness, so their records stay pending a suite
measurement (they cannot be deleted on pinned evidence alone).

The gating matrix still pins older images deliberately
(`adobe@2023.0.11+330706` / `adobe@2025.0.06+331564`); it cannot see current-patch
behaviour, which is why the observer above is the evidence for this section.
