# Can the app-suite test improvements (#4758–#4761) be applied to the Wheels core suite?

**Status:** measured feasibility analysis, 2026-12-16; no framework/runner/CLI code changes. **Base: `24b7b0c04`** (the #4759 merge; PR #4765's base), with current `origin/develop` `26044c098` (#4762 is the only change since the base and does not touch these codepaths). At this base **#4758, #4759, #4760 and #4761 are all merged.** The core suite is `vendor/wheels/tests/specs/`, run by `vendor/wheels/tests/runner.cfm` at `/wheels/core/tests`.

The empirical half is `wheels-258` (qa), measured on develop `0f15c223a` and PR #4759 head `8a14817da` on **Lucee 7.0.5.41 + SQLite, local macOS arm64** (not a CI runner, not a container). Where the note says "qa", the figures are that measurement; its limits are in the last section.

## Bottom line

| feature | verdict for the core suite | why |
|---|---|---|
| **#4759 timing / `--slowest`** | **timing transfers as-is; `--slowest` needs a CLI/CI adapter** | All **619** current core `*Spec.cfc` files inherit `WheelsTest` (614 direct + 5 `BrowserTest`, which extends `WheelsTest`). The measurement is already in: body is **93.4%** of spec phase time, setup+teardown **6.6%**. #4759 is merged; only the core CLI/CI slowest adapter remains. |
| **#4760 selection** | **runner-side transfers as-is; CLI/history needs adaptation for a core matrix** | Both runners already use `BundleSelection`. A failed-only flow **now exists** for core via the CLI (`wheels test --failed --core` / `--failed-first`), but `TestRunHistory` keys only the bundle — no database/engine — and raw CI curls the HTTP endpoint without a CLI history. This is the right next lever after timing. |
| **#4758 transaction isolation** | **narrow opt-in; low value after measurement** | QA's comment-stripped screen: 191/618 files touch a hazard; 427 have no broad reference, 448 remain after screening. Setup+teardown are only **6.6%** of phase time; the 1–2 day, 3-bundle pilot is optional at best. The three manual candidates are not runtime-certified. |
| **#4761 database template** | **does not transfer as-is; defer** | `DatabaseTemplate` fingerprints/replays migrations; the core fixture is DDL/seed. QA measured 38 CREATE/DROP DDL in 835 lines and **~0.78 s** fresh populate on SQLite, so a 1–2 week schema-snapshot build would save <1 s per core run. |

**The honest version of “one transfers, two need runner changes, one does not apply” is:** timing data transfers (and the measurement is done); selection already has a core runner contract but its CLI/history layer needs adaptation; isolation is a narrow, now-deprioritised opt-in; the migration-based database template does not apply.

## What QA measured

### Classification (static, not runtime certification)

QA extracted the **618** `*Spec.cfc` files at `0f15c223a` and **stripped CFML comments** before matching. Broad code-reference results:

| category | files | spot-check false positives |
|---|---:|---|
| transaction / savepoint / rollback | **84** | ~14/17% (e.g. `commit` prose, `transactionMode` setting, method lists) |
| DDL (`CREATE/DROP/ALTER TABLE`, `createTable`, indexes, columns) | **81** | ≥15/19% (SQL-injection strings, generated-SQL assertions, source-inspecting tests) |
| migrator/migration references | **100** | ~13/13% (method-name lists, output text, source gates) |
| `$testClient` | **13 refs / 12 calls** | 1 comment-only reference |
| thread | **8** | 2/25% (prose mentions) |

- **Union: 191** spec files reference at least one hazard; **427** have no broad reference.
- After removing the spot-check false positives, the **screened set is 170 files (27.5%) → 448 candidates (72.5%)**. QA's top screened groups include model 45, global 39, view 36, events 32, controller 31, cli 29, dispatch 29, security 26, wheelstest 31 (full names in `/tmp/wheels-258-inventory.txt`).
- **448 is a screening result, not a safe-opt-in list.** QA did not run any spec with `this.isolation = "transaction"`; `beforeAll`/`afterAll`, application caches, global state, and order dependencies are outside these patterns. Runtime certification is unmeasured.
- The three clear DB-writing candidates from the manual spot-check remain **`dispatch.routeModelBindingSpec`**, **`model.serializeDedupeSpec`**, and **`model.raisedErrorsSpec`**; they are candidates, not certified.

**Reconciling the earlier draft's scan:** the `wheels-257` draft quoted an un-stripped, different-pattern quick scan (85 transaction, 48 literal DDL, 49 create/dropTable, 107 migrator, 13 testClient, 16 async/thread, 118 beforeAll, union 249, 369 zero-reference, 11 model-write, 3 clear). Those counts over-match comments/prose and are **not** the evidence base. The draft's directory totals were also stale at `0f15c223a`: migrator **44** (including `migrator/migration`), model **115** (including `model/hardener` and `model/onmissingmethod`), with **53** model specs mentioning transaction (the old draft said 43/111/50). QA's comment-stripped aggregates above replace the old scan.

### Time distribution (#4759 branch, `8a14817da`)

Measured on Lucee 7.0.5.41 + SQLite with the #4759 phase keys; qa calls this the **non-browser clean run** because Playwright was not installed for the full run.

- **Clean non-browser run:** **60.15 s wall**, `totalDuration` **58,499 ms**, **609 bundles**, 7,400 pass / 0 fail / 0 error / 152 skipped (browser paths excluded).
- The clean non-browser run (609 bundles, 7,552 specs) had **7,544 timed specs**: setup **2,493 ms (4.5%)**, body **52,003 ms (93.4%)**, teardown **1,169 ms (2.1%)**; phase sum 55,665 ms; residual **2,834 ms** is `beforeAll`/suite/reporting, not timed by #4759.
- Bundle distribution: median **10 ms**, p90 **129 ms**, p99 **1,085 ms**, max **15,390 ms**. **Top 10 bundles are 60.8%**, top 20 68.5%, top 50 80.6% of bundle time. Slowest: `global.SimpleLockRestartSpec` 15,390 ms, `model.whereLiteralMaskerSpec` 5,486 ms, `model.finderValueBindingSpec` 3,922 ms, `migrator.MigrationLockSpec` 3,418 ms.
- **Full run including browser bundles:** **305.25 s wall**, `totalDuration` **302,732 ms**, 623 bundles, 7,454 pass / 1 fail / 32 error / 153 skipped (Playwright missing). The **top 3 browser bundles are 80%** of the full run and top 10 are 91%; the full-run phase sum was 177,562 ms with ~125 s unmeasured due to browser/timeout/global waits. **Do not treat 305 s as clean core compute**; a clean browser-inclusive timing was not measured.

### Fixture/DB populate cost

`vendor/wheels/tests/populate.cfm` is **835 lines** with **38 CREATE/DROP DDL statements** (37 CREATE statements: 36 `CREATE TABLE` + 1 `CREATE VIEW`, plus 1 `DROP TABLE`) and no migrations. QA measured SQLite one-bundle runs:

```text
populate=true:  0.839, 0.795, 0.816 s
populate=false: 0.037, 0.045, 0.035 s
```

**Fresh populate ≈ 0.78 s** including DDL + seeds. Compared with the app-suite wall-time memo (PMX ~7m24s/job fixed; CounterPro 3–5 min/shard; gates 13m11s), core populate is **<1 s** — a schema-template (#4761 analogue) would save at most ~0.8 s per core run. MySQL populate was not measured.

### Existing selection/re-run support

At the PR base, #4758/#4760/#4761 are merged and #4759 is merged too. `runner.cfm` accepts `?onlyBundles=`, `?firstBundles=`, `?bundleSelectionFile=1` (BundleSelection) and `?shards`, `?shardWeights`, `?shardWeightsFile=1` (ShardRequest). The CLI supports `--failed`, `--failed-first`, `--write-shard-weights` **with `--core`**; a failed-only flow now exists for core. `tests/shard-weights.json` and `tests/.wheelstest/last-run.json` are **absent** from the repository (no current core weights file); `tests/.wheelstest/last-run.json` is CLI-generated local state. Core CI still runs the full suite per job and does not shard.

## 1. #4759 — timing and `--slowest`

**Timing data transfers as-is.** All **619** current `*Spec.cfc` files inherit `WheelsTest` — **614** directly and **5** `BrowserTest` specs through `BrowserTest extends WheelsTest` (`BrowserTest.cfc:36`). `BrowserTest` overrides none of the lifecycle methods. #4759 merged at `24b7b0c04`; its overrides add `setupMs`/`bodyMs`/`teardownMs` for every one of them, and the JSON reporter copies every stats key. The counts in the previous draft (618/613+5) were the `0f15c223a` state; the #4759 merge added `SpecPhaseTimingSpec.cfc`, making **626 files / 619 `*Spec.cfc` / 614 direct + 5 BrowserTest** at the PR base.

**`--slowest` is CLI printing, not HTTP printing.** The runner returns JSON; `--slowest` is printed by `cli/lucli/Module.cfc`. The CLI has `--core` (registered at `Module.cfc:522` at the base), and `runTests` (`Module.cfc:11261`) records core results; the shared simple reporter accepts `--slowest`, so `wheels test --core --slowest=20` is the bridge. However the repo's CI and `tools/test-*.sh` call the raw endpoint; they need a small adapter to read `setupMs`/`bodyMs`/`teardownMs` and print, or a switch to the CLI. A runner-side print would be a new output contract and is not part of #4759.

**Measurement step is complete.** #4759 is merged; qa has the numbers above. Remaining #4759 work is only the core CLI/CI slowest adapter and a core CLI test: **0.5–1 day**. Do not describe #4759 as still open or as a prerequisite to measure.

## 2. #4760 — selection, `--failed`, `--failed-first`, `--write-shard-weights`

**Runner side transfers as-is.** `runner.cfm:216-245` (and `app-runner.cfm:254-273`) use `wheels.wheelstest.BundleSelection` for `?onlyBundles=`, `?firstBundles=`, `?bundleSelectionFile=1`; the core runner already validates the allowlisted discovery scope and returns 400 for invalid selections. No runner change is needed to run a selected subset.

**CLI/history is the adaptation.** `TestRunHistory` records `tests/.wheelstest/last-run.json` from the CLI (`Module.cfc:11193-11219` at the base; `TestRunHistory.cfc:20-24`, `:66-85`). `$resolveTestBundleSelection` supports core (`Module.cfc:11099`), and the CLI supports `--core`; **local `wheels test --core --failed` / `--failed-first` is now a real flow**, not merely a possible one. The remaining core-specific limits are:

1. **No database/engine dimension.** History keys only the dotted bundle name. A bundle can pass on SQLite and fail on MySQL; one file is unsafe across 7 databases × 5 engines + RustCFML. Scope history per database/engine (or per matrix leg) before using `--failed` to decide what CI reruns. The current CLI tests do not cover this core/DB case.
2. **Raw CI still has no history.** `compat-pr.yml:215-222`, `compat-matrix.yml:536-552`, `tools/test-local.sh:670`, and `tools/test-matrix.sh:285` call the HTTP endpoint directly. They need to invoke `wheels test --core`, persist an artifact/cache, or gain a runner-side history store (not #4760; the runner should not be the writer).
3. **Weights are shared and unpopulated.** `--write-shard-weights` uses `TestRunHistory.writeShardWeights` (`TestRunHistory.cfc:283-301`), which writes **all** recorded bundles (app + core) to the one `tests/shard-weights.json`; **no file is committed** at this base. Core CI does not shard. Weights can be generated from CLI-recorded core runs, but one map is approximate across databases and the file is shared with app runs.

**Cost:** **2–4 engineer-days** to make core history DB/engine-scoped, record it in CI (artifact/cache), and add tests; more if CI is restructured. This is the right next lever because the measured time is body-heavy and dominated by a few bundles: selection/failed-first and sharding target the actual distribution.

## 3. #4758 — per-spec transaction isolation

**Mechanism transfers, adoption does not.** `this.isolation = "transaction"` is per bundle; `WheelsTest.runSpec()` wraps each spec and rolls it back (`WheelsTest.cfc:137-177` at the base), with savepoint behavior for model writes and loud per-spec errors for invalid values/`asyncAll` (`:207-262`). The core runner sets `transactionMode = "none"` (`runner.cfm:124`), which is the intended context. But the core suite deliberately exercises the cases isolation cannot cover.

**QA screening (comment-stripped):** 84 transaction/savepoint/rollback, 81 DDL, 100 migrator, 13 `$testClient` refs / 12 calls, 8 thread; **union 191**, **427 zero-reference**, **448 after screening** (from 618 specs at `0f15c223a`). The three clear DB-writing candidates (`dispatch.routeModelBindingSpec`, `model.serializeDedupeSpec`, `model.raisedErrorsSpec`) are manual spot-checks. The suite's hazard-bearing bundles include the migrator directory (44 specs including subdirs), model (115 specs; 53 transaction mentions including subdirs), database (19), transaction tests, `$testClient` (13), `beforeAll` (118 in the older broad scan), async/thread, and DDL; these must stay off the opt-in list.

**Why the measurement deprioritises it:** setup+teardown are **6.6%** of spec phase time; body is **93.4%**. Isolation targets cleanup (the small share), not the slow bodies. The 1–2 day pilot+matrix work on three bundles is likely greater than the wall-time payoff; `448` candidates are only a static screen, and any opt-in failure can commit/leak silently for supported-option misuse (DDL on MySQL/Oracle, explicit commits, `$testClient`, `beforeAll`, async, generated IDs). **Keep it optional/deprioritised**, not a required next step; revisit only if timing identifies a bundle whose setup/teardown is materially larger than its body.

## 4. #4761 — database template

**Migration fingerprint does not apply.** `DatabaseTemplate` fingerprints migration files (`:103`) and `prepare()` calls `TenantMigrator`/`migrateToLatest` (`:293`, `:434-440`); only SQLite and PostgreSQL clone strategies exist (`:263-278`), and no runner calls it. The core fixture has **no migrations**: `populate.cfm` is 835 lines, **38 DDL statements** (37 CREATE: 36 tables + 1 view; 1 DROP), plus seeds. The old draft's "36 CREATE + 1 DROP = 37" missed the view; 38 is the correct DDL total.

**The core analogue is a schema/seed snapshot, not a migration template.** It would fingerprint `populate.cfm` (the DDL/seed source), build a template once by running that fixture, and clone it; `DatabaseTemplate`'s migration prepare path cannot be pointed at an empty migration directory to create the core schema. That is a new component/mode, not a configuration change.

**Measured value:** fresh SQLite populate is **~0.78 s** (populate=true 0.839/0.795/0.816 vs false 0.037/0.045/0.035), versus app-suite fixed costs of 3–5 min/shard and 13m11s gates in the wall-time memo. Core CI runs one full suite per job with no sharding, so a template built in a job and cloned once saves nothing; only repeated runs/chards would benefit. A SQLite-only proof is days, SQLite+PostgreSQL plus runner integration is roughly **1–2 engineer-weeks**, and full matrix support is larger. **Defer**; the measurement strengthens (not weakens) that call.

## Core-suite-specific hazards

- **Failure paths are the product.** Specs intentionally test failed saves, rollbacks, nested transactions, advisory locks, and migrator errors. Isolation can change the behavior under test or hide a leak.
- **DDL/migrator:** 81 DDL-referencing and 100 migrator-referencing files (qa); DDL commits implicitly on MySQL/Oracle; migrator tests cannot be rolled back by a spec transaction.
- **Multiple connections:** `$testClient` (13 refs/12 calls) and threads are outside the spec transaction; `beforeAll` (118 in the older scan) rows survive rollback. The framework documents these limits at `docs/consumer-ai/.ai/testing.md:69`.
- **Matrix:** 7 databases and 5 JVM/CFML engines plus RustCFML; a green Lucee/SQLite run does not prove Adobe/Oracle/MySQL/Cockroach behavior.
- **A core regression is a framework regression.** The core suite proves framework behavior; an opt-in that leaks rows or alters transaction callbacks can make a later framework spec pass for the wrong reason. Keep isolation opt-in and do not use a single SQLite run as certification.

## Recommendation and order

1. **Finish #4759's core CLI/CI adapter — 0.5–1 day.** The measurement is already done and #4759 is merged; make `wheels test --core --slowest` easy in the core workflow (and add a core CLI test). The raw runner already exposes the JSON keys; no framework change.
2. **Do #4760 next — 2–4 days.** Add DB/engine-scoped last-run history and a CI recording path for the core matrix; verify `--core --failed` / `--failed-first`. Selection/sharding targets the body-heavy, top-bundle-dominated distribution and is the real lever the measurements expose. Optional later: a core weights file if core CI actually shards.
3. **Keep #4758 as an optional 1–2-day pilot, not a committed next step.** Setup+teardown are 6.6%; the 448 screened candidates are not runtime-certified. If a timed bundle has cleanup much larger than its body, opt it in and run the full matrix; otherwise leave it out.
4. **Defer #4761.** The measured core populate cost is ~0.78 s; a schema-snapshot variant is not justified without parallel core workers/shards and broader clone support.

**What the measurement changes vs. the old draft:** the #4759 "first, measure" step is complete; the order now starts with finishing its adapter and moves #4760 to the next active lever. The body/setup split (93.4% body) deprioritises #4758, and the measured populate (~0.78 s) strengthens deferring #4761. The dominant cost is a few slow bundles (top 10 = 60.8% of clean bundle time) and browser bundles in the Playwright-missing full run (top 3 = 80%, top 10 = 91%); clean browser-inclusive timing and the internal work of `SimpleLockRestartSpec` (15.4 s) are the next measurement targets, not isolation.

## What is not verified / limits

- **Environment:** qa measured **Lucee 7.0.5.41 + SQLite on local macOS arm64**, not a CI runner/container. Other engines/databases (CI's 7 databases × 5 engines + RustCFML) were not measured.
- **Browser-inclusive timing is not clean:** the full 305.25 s run had Playwright missing (1 fail, 32 error, 153 skip); browser-bundle weights are from timeout-dominated runs. A clean browser-inclusive run is unmeasured.
- **Phase decomposition:** qa timed #4759 head `8a14817da` (before the current-develop state), not `26044c098`; the clean 60.15 s is the non-browser run. `beforeAll`/`afterAll` and suite-level residual (~2.8 s) are not decomposed by #4759.
- **Classification is static screening:** no spec was run with isolation; 448 candidates are not certified; 3 candidates are manual spot-checks.
- **Fixture:** MySQL populate was not measured; only SQLite. The 38 DDL count includes 36 tables + 1 view + 1 drop.
- **Selection:** `tests/shard-weights.json` and `tests/.wheelstest/last-run.json` are absent; no weighted-shard balance or current core weights freshness was measured.
- **No Adobe/patch/engine certification was attempted here**; this is a feasibility note for the core test infrastructure, not a support claim for current Adobe patches.
