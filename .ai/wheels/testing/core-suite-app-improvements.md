# Can the app-suite test improvements (#4758–#4761) be applied to the Wheels core suite?

**Status:** feasibility analysis, read-only; no framework/runner/CLI code changes. Base `0f15c223a`. At this base **#4758, #4760 and #4761 are merged; #4759 is still open** (the timing `WheelsTest` overrides and `--slowest` are in the PR branch only). The core suite is `vendor/wheels/tests/specs/`, run by `vendor/wheels/tests/runner.cfm` at `/wheels/core/tests`.

## Bottom line

| feature | verdict for the core suite | why |
|---|---|---|
| **#4758 transaction isolation** | **needs adaptation, opt-in only — partial adoption is low-value** | The mechanism already works on `WheelsTest` bundles, but only a small DB-writing slice of the core suite is structurally eligible; the core suite deliberately tests the transaction/DDL paths that isolation cannot support. |
| **#4759 timing / `--slowest`** | **timing transfers as-is; `--slowest` needs a CLI/CI adapter** | All 618 core spec files inherit `WheelsTest`, so phase keys appear for all of them once #4759 merges. `--slowest` is printed by the CLI, not by the HTTP core runner; `wheels test --core --slowest` is the bridge, but CI calls the HTTP endpoint directly. |
| **#4760 selection** | **runner-side selection transfers as-is; the CLI flags need adaptation** | Both runners already use `BundleSelection` (`?onlyBundles=`, `?firstBundles=`, `?bundleSelectionFile=1`). The last-run file, `--failed`, `--failed-first` and `--write-shard-weights` are CLI-side; the CLI supports `--core`, but the history is not keyed by database/engine, and raw CI runs write no history. |
| **#4761 database template** | **does not transfer as-is; a schema-snapshot variant would be a new feature** | `DatabaseTemplate` fingerprints and replays **migrations**; the core fixture is 37 DDL statements in `populate.cfm`. Its clone strategies cover only SQLite and PostgreSQL, it has no caller yet, and core CI uses one database per job with no sharding. |

**The honest version of “one transfers, two need runner changes, one does not apply” is:** timing data transfers; selection already has a core runner contract but its CLI/history layer needs adaptation; isolation is only a narrow opt-in; the migration-based database template does not apply.

## Verified suite facts

- `vendor/wheels/tests/specs/` has **625 files**, **618 `*Spec.cfc`** files, and 7 non-spec helpers. **613** spec files directly declare `component extends="wheels.WheelsTest"`; **5** extend `wheels.wheelstest.BrowserTest`, which itself extends `WheelsTest` (`BrowserTest.cfc:36`). All **618** specs therefore inherit the `WheelsTest` lifecycle/timing base. The supplied count of 614 direct extensions was one higher than the base I checked; the exact component-declaration count here is 613 + 5 BrowserTest.
- The core runner does **not** use the app `tests/populate.cfm` migration contract. `runner.cfm:165-167` includes `/wheels/tests/populate.cfm`; **36 `CREATE TABLE` + 1 `DROP TABLE` = 37** DDL statements, followed by seeds, run before each suite request. No migrator runs for the core fixture.
- The core runner is an **HTTP endpoint**, but it is also reachable through the CLI: `wheels test --core` existed before these PRs (`cli/lucli/Module.cfc:1718-1779`, `runTests` at `:11237`). The repo's own CI bypasses the CLI and curls the endpoint directly (`.github/workflows/compat-pr.yml:215-233`, `:222`; `compat-matrix.yml:531-552`; `tools/test-local.sh:670`; `tools/test-matrix.sh:285`).
- The suite uses **7 databases** and the matrix runs **5 JVM/CFML engines** (`lucee6`, `lucee7`, `adobe2023`, `adobe2025`, `boxlang`) plus a separate RustCFML lane; that is the matrix the core-suite checks must cover.
- Core sharding exists (`runner.cfm:247-284`, `ShardRequest`/`ShardPlanner`) and the CLI supports `--core --shards`; **no `tests/shard-weights.json` is committed at this base**. The sharding note documents the file and `shardWeightsFile=1` (`.ai/wheels/testing/sharding.md:19-34`, `:78-91`), but it is not a checked-in core artifact. Core CI currently runs the full suite per job, not shards.

## 1. #4758 — per-spec transaction isolation

### What transfers

`this.isolation = "transaction"` is opt-in per bundle; `WheelsTest.runSpec()` wraps the engine call in a transaction and rolls it back (`vendor/wheels/WheelsTest.cfc:114-176`). Model writes become savepoint units inside it (`model/transactions.cfm`), and invalid modes/`asyncAll` are reported as spec errors rather than silently running without isolation (`WheelsTest.cfc:207-255`). That mechanism is in the framework and does not need a core-runner change. The core runner even sets `application.wheels.transactionMode = "none"` (`runner.cfm:124`), which is the context the override was designed for.

### Structural screening

A conservative scan of the 618 `*Spec.cfc` files:

| pattern | files |
|---|---:|
| mentions `transaction` | **85** |
| literal `CREATE TABLE` / `DROP TABLE` | **48** |
| `createTable` / `dropTable` | **49** |
| `migrate` / `migrator` | **107** |
| `$testClient` | **13** |
| `asyncAll` / async/thread patterns | **16** |
| `beforeAll` | **118** |
| union of the above (including `beforeAll`) | **249** |

**369** files have none of those strings (365 direct `WheelsTest` bundles + 4 BrowserTest bundles that inherit it through `BrowserTest`). That is only a screening count, not 369 safe opt-ins: the files include read-only/unit specs where isolation saves nothing, and BrowserTest's browser HTTP requests are outside a spec transaction. Of the 365, **11** contain a model-write pattern, and manual spot-checking leaves only a few clear DB-writing candidates, e.g.:

- `wheels.tests.specs.dispatch.routeModelBindingSpec` — creates posts/authors against the core fixture;
- `wheels.tests.specs.model.serializeDedupeSpec` — creates and deletes `c_o_r_e_authors` rows;
- `wheels.tests.specs.model.raisedErrorsSpec` — exercises failed deletes/errors.

Other regex hits (`pluginsSpec`, `mapper.MatchingSpec`, `storage.StorageSpec`, `controller.SuperDelegationSpec`) are file- or read-only tests. **Partial adoption is therefore small unless the hazard set is widened or bundles are refactored.**

### Structurally incompatible bundles

Leave `this.isolation` off for:

- **`wheels.tests.specs.migrator.*`** (43 specs) and the migrator-related `database` specs — DDL, migrator replay, and migrator-transaction behavior. `this.isolation` explicitly does not cover DDL on MySQL/Oracle and cannot make migrator tests meaningful.
- **`wheels.tests.specs.database.*`** (19 specs; 6 mention transactions) — engine-adapter/transaction integration; several set up or probe transaction state.
- **`wheels.tests.specs.model.*`** (111 specs; 50 mention transaction) — transaction callbacks, nested transactions, savepoints, advisory locks, bulk transaction paths. A bundle that asserts commit/rollback behavior is the opposite of an isolation candidate.
- **`wheels.tests.specs.wheelstest.SpecIsolationSpec`** and the isolation fixtures — they test the feature itself and intentionally use raw transactions.
- Any bundle with **`$testClient`** (13), **`beforeAll`** (118), **`asyncAll`**/threads (16), explicit `transaction action="commit"`, or DDL. `beforeAll` rows survive the per-spec rollback; `$testClient` is another connection and cannot see uncommitted rows; DDL commits implicitly on MySQL/Oracle. The framework documents these limits at `docs/consumer-ai/.ai/testing.md:69`.
- The **5 BrowserTest** bundles: the setting is inherited through `BrowserTest extends WheelsTest`, but browser requests run outside the transaction connection; they are not isolation candidates. They are timing-eligible.

### What an opt-in failure looks like

- **Invalid value** (`this.isolation = "transactional"`): each spec is reported as **Error** with `Wheels.SpecIsolationNotSupported`; no spec body runs. That failure is loud and safe (`WheelsTest.cfc:207-255`).
- **`asyncAll`**: every spec errors; no silent run without isolation.
- **A supported option on an incompatible spec** is the danger: DDL commits and leaves tables/rows for later specs; explicit `transaction action="commit"` commits the enclosing spec transaction; `beforeAll` rows persist; `$testClient` sees no uncommitted rows; generated IDs are not rolled back; nested/savepoint behavior differs by engine. The symptom can be a **later bundle failing** or a leaked row, not the opted-in spec. That is why the union of hazards must stay out of the opt-in set, and why a core-suite regression is worse than an app suite regression: it changes what the framework's own tests prove.

### Verdict and effort

**Needs adaptation / narrow opt-in.** The mechanism is already merged; core work is candidate selection and matrix validation, not a new runner. A pilot on the 3 clear bundles (plus any others found from #4759 timing) is **1–2 engineer-days** including the matrix runs; broad adoption is not worth it until timing shows cleanup cost in many more bundles. Do not make it a default; a default would silently change the behavior of 249 hazard-bearing bundles.

## 2. #4759 — per-spec timing and `--slowest`

### Timing data: transfers as-is

`WheelsTest` is the base class for all **618** core specs — 613 direct, plus 5 `BrowserTest` bundles that extend it. Once #4759 merges, each of their spec stats gets `setupMs`, `bodyMs`, `teardownMs`; `BrowserTest` overrides none of the lifecycle steps, and the JSON reporter already copies every stats key, so no reporter or runner change is needed. Top-level JSON remains additive. Bundles outside `WheelsTest` would show dashes, but there are none in the core spec set.

**Current state:** #4759 is **open**, not in `0f15c223a`; the current core runner emits only the existing `totalDuration` keys. This is conditional on the PR merging.

### `--slowest`: CLI printing, not HTTP printing

`--slowest` is parsed and printed by `cli/lucli/Module.cfc`; the runner only returns JSON. The CLI has a `--core` path (`test()` → `runTests` → `/wheels/core/tests`), and the PR's timing display is in that shared CLI path, so **`wheels test --core --slowest=20` should print the core timings without a core-runner change**. The CLI records core results too. However:

- The repo's CI and `tools/test-*.sh` call the raw HTTP endpoint; they will not print a slowest list. Use the JSON (`setupMs` etc.) with a small script, or switch those invocations to `wheels test --core`. A runner-side print would be a new output contract and is not in #4759.
- There is no core-specific test for `--slowest` in the current CLI suite; add one if this becomes the supported workflow.

**Verdict:** timing data **transfers as-is** (subject to #4759 merging); `--slowest` **needs a CLI/CI adapter** (roughly 0.5–1 day to verify and add a core test; no framework code). This is the cheapest of the four and the prerequisite for deciding where isolation is worthwhile.

## 3. #4760 — selection, `--failed`, `--failed-first`, `--write-shard-weights`

### Runner side: transfers as-is

`vendor/wheels/tests/runner.cfm:216-245` already parses `?onlyBundles=`, `?firstBundles=` and `?bundleSelectionFile=1` through `wheels.wheelstest.BundleSelection`; the app runner uses the same component. The core runner therefore can be asked to run any allowlisted subset of the full suite **without a runner change**. The runner validates names against the discovered scope and returns 400 for invalid selections.

### CLI and last-run: needs adaptation

The last-run file is written by the **CLI**, never by the HTTP runner. `TestRunHistory` records `tests/.wheelstest/last-run.json` after every run (`cli/lucli/services/TestRunHistory.cfc`; `Module.cfc:11393-11398`). The CLI's `--core` path is supported in `$resolveTestBundleSelection` (`Module.cfc:11075-11109`: `scope` is `wheels.tests.specs` for core), and `runTests` records core results, so **local `wheels test --core --failed` / `--failed-first` have a viable code path today**. But:

1. **No DB/engine dimension.** History keys only the dotted bundle name (`TestRunHistory` docblock and `read()`). A core bundle can pass on SQLite and fail on MySQL; one file would mark it passed/failed globally. For the 7-database × 5-engine suite, `--failed` is only safe if history is scoped per database (and ideally engine), e.g. one `last-run` per `--db`/engine or a record key suffix. The current `--failed` test in the CLI has no core/DB coverage. Without that scoping, a core `--failed` run can skip a bundle that only fails on another leg.
2. **Raw CI has no history.** The workflow's curl has no CLI and writes no `last-run.json`; `--failed` cannot work in the existing CI shape unless CI invokes `wheels test --core`, persists the history artifact/cache across runs, or the runner gains a history store (which is not #4760 and would make the runner a writer of project state).
3. **The HTTP runner can already consume a file**, but `bundleSelectionFile=1` is `tests/.wheelstest/bundle-selection.json`; something must produce it. The CLI does; raw curl does not.

### Sharding and weights

The core runner already has `?shards`, `?shardWeights=`, `?shardWeightsFile=1` (`runner.cfm:247-284`), and the CLI supports `wheels test --core --shards 8 --shard 3 --shard-weights` (`.ai/wheels/testing/sharding.md:78-91`). **No `tests/shard-weights.json` is committed at this base**, and core CI does not shard. `wheels test --write-shard-weights` writes `tests/shard-weights.json` from the CLI's last-run data (`TestRunHistory.writeShardWeights`), so it can write core weights, but:

- it works only after CLI-recorded runs, not raw CI;
- it writes one file for all recorded bundles (app + core) and does not accept a scope filter; the core and app runners will ignore names outside their scope, but the two suites share one weights file and a repo with both can mix them;
- it cannot represent per-database duration differences; one core weights map is only approximate across the matrix.

**Verdict:** runner-side selection **transfers as-is**; CLI flags and last-run require **adaptation** (DB/engine-scoped history, CI recording). For local `--core` use, verify it; for CI, budget **2–4 engineer-days** for history scoping/artifact and tests, more if CI is to be restructured. Do not treat the absence of a committed weights file as existing core-suite value.

## 4. #4761 — database template

### Migration fingerprint does not apply

`DatabaseTemplate` is migration-driven by construction: `fingerprint(migrationsPath)` hashes migration `.cfc` files (`DatabaseTemplate.cfc:103-118`), `prepare()` calls `TenantMigrator` `migrateToLatest()` (`:293-407`, `:439-455`), and the manifest is a migration manifest. The core fixture is not migrations: `populate.cfm` drops and recreates 36 tables (37 DDL statements) and seeds them before each run. There is no migration directory to fingerprint, and `prepare()` cannot create the core schema by being pointed at an empty directory: it would record an empty migration set and migrate nothing. It is also unused by any runner at this base (#4761's PR says “Nothing calls it yet”), and its clone strategies support only **SQLite and PostgreSQL** (`DatabaseTemplate.cfc:263-278`); MySQL, SQL Server, H2, Oracle and CockroachDB throw `Wheels.TestDatabaseTemplateUnsupported`.

### The core analogue: a schema snapshot, not a migration template

A core analogue would be a **schema/seed snapshot**:

1. Build a template database once by running the core fixture setup (`populate.cfm`, or a version of it that takes a target datasource).
2. Record a manifest based on the content of `populate.cfm` (and any schema/seed source it includes), not on `migrationsPath`.
3. Clone that pre-populated database for each core run/shard; skip `populate.cfm` when the manifest is current.
4. Keep the existing clone safety rails and add a new prepare/build path; `DatabaseTemplate`'s migration fingerprint cannot simply be reused.

This is a new `SchemaTemplate`-style component or a mode in `DatabaseTemplate`; it is not a configuration change.

### Would it save enough?

The measured fixed costs in `.ai/wheels/testing/test-suite-wall-time.md` are **app-suite** costs (PMX/CounterPro): CounterPro setup **3–5 min per shard**, PMX gates **13m11s** (`test-suite-wall-time.md:87-91`, `:119`). They are not measurements of the core fixture; do not transfer them. The core fixture cost is one `populate.cfm` per suite request (37 DDL + seed), and **core CI currently runs one full suite per engine/database job with no sharding** (`.github/workflows/compat-pr.yml:222`, `compat-matrix.yml:552`). A template built inside a job and cloned once saves nothing; it only pays off when a job clones it more than once (parallel shards/workers, repeated local runs, or retries). The core suite does not have that shape today, and only two of the seven databases have clone strategies.

**Verdict: does not transfer as-is; schema-snapshot adaptation only, deferred.** A SQLite-only proof would be a few days; SQLite + PostgreSQL plus runner integration is roughly **1–2 engineer-weeks**, and full matrix support is larger. No measured core populate cost justifies that now.

## Core-suite-specific hazards

The app suite has one database and its own migrations; the core suite does not:

- **Failure-path tests are the product.** Specs deliberately create duplicate keys, fail saves, test rollback/commit, nested transactions, advisory locks, and migrator errors. Isolation that changes commit semantics can turn a test of a failure path into a different test, or hide a leak.
- **DDL and migrator DDL** are common (48 literal DDL, 107 migrator references) and commit implicitly on MySQL and Oracle; a spec-level rollback cannot contain them.
- **Multiple connections**: `$testClient` (13 specs) and async/thread specs (16) are outside the spec transaction; `beforeAll` rows (118) are outside the rollback too.
- **The matrix**: 7 databases and 5 main engines plus RustCFML. Savepoint and transaction behavior varies; a bundle green on Lucee/SQLite is not evidence for Adobe/Oracle/MySQL/Oracle/Cockroach. DDL transaction behavior and SQL Server/H2 savepoints need per-engine runs.
- **A core regression is not one app's regression.** The core suite is the proof for framework behavior; an opt-in that leaves rows or changes callbacks can make a later framework spec fail or pass for the wrong reason. Keep isolation opt-in, run the full matrix for any adopted bundle, and do not use a single SQLite run as the adoption gate.
- **Shared history/weights**: the CLI's last-run and weights files are per project, not per database/engine; core uses them across a matrix. Scope them or keep core selection local/manual.

## Recommendation and order

1. **#4759 first — measure, no behavior change.** Once merged, use `wheels test --core --slowest` (or parse the JSON) to find cleanup-heavy bundles. Cost: timing data is free; **0.5–1 day** to verify/add a core CLI test and a CI reader. Do not block on a raw-runner print.
2. **#4760 second — local selection first, CI later.** Runner-side selection is already there; verify `--core --failed` and then add DB/engine-scoped history if it is to be used across the matrix. **2–4 engineer-days** for the scoping/CI artifact + tests; weights are optional until core CI actually shards.
3. **#4758 third — narrow pilot only.** Use timing to pick bundles; the 3 clear DB-writing candidates are the starting set. The mechanism is merged; **1–2 engineer-days** to pilot/matrix-run, with any engine bug fix extra. Do not convert the 249 hazard-bearing files or make isolation a default.
4. **#4761 last — do not port as-is.** If core gets parallel workers or shards, revisit a **schema snapshot** (fingerprint the DDL/seed source, build once, clone SQLite/PostgreSQL); 1–2 weeks for two databases, not a migration-template change. Until then, `populate.cfm` remains the source of truth.

**Net:** timing data is the one cheap transfer; selection is already a runner-side contract but its CLI/history layer needs a core-aware database/engine scope; isolation is a narrow opt-in with a small candidate pool; the migration-based database template does not apply and a schema-snapshot analogue is not justified by current core-suite measurements.
