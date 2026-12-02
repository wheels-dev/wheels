# Could Wheels get Laravel Rust's 18×?

**Status:** analysis and recommendation, 2026-12-01 (revised after adversarial review).
This is not a plan and not a commitment; it exists to answer one question with evidence so
the same question is not re-litigated from vibes.

**Question:** Laravel shipped [Laravel Rust](https://laravel.com/rust) and a
[benchmark claiming 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark).
Could Wheels do the same, and what can we learn from the RustCFML effort?

**Short answer:** the 18× is a real throughput number, and the evidence supports reading it
as **headroom and CPU cost under deliberate saturation on a trivial read-only workload**
rather than a per-request latency advantage. Laravel got it by changing the language and
the framework together. **A full Rust rewrite of Wheels is not justified** — it produces a
different product that no existing Wheels app could run. But this document does **not**
establish that a Rust boundary cannot help Wheels: we have never measured a Wheels
*request-serving* workload, so the cheap experiment that would settle it is the next
action, not a deferred one.

---

## 1. What Laravel actually shipped

Laravel Rust is a **full-stack Rust framework** — "Laravel, reimagined in Rust." You write
Rust: typed models with compile-time-checked columns, async handlers, queues, durable
workflows, Inertia, auth, broadcasting. It is first-party and in beta, and it ships on
Laravel Cloud.

It is **not** a transpiler, an interpreter, or a compatibility layer. **Existing PHP
Laravel applications do not run on it.** What carries across is the framework's shape and
conventions, not the code. That distinction is the centre of this analysis: they changed
the language and kept the ideas.

## 2. What the 18× actually measures

The numbers come from the published harness
([laravel/laravel-framework-benchmarking-2026](https://github.com/laravel/laravel-framework-benchmarking-2026)),
whose README gives instance sizes, env vars, worker counts, k6 profiles and the exact
window-selection rule. Every claim below is quoted from that README or the blog post.

**Headline:** 1,774 RPS (Laravel Rust) vs 97 RPS (Laravel PHP) — 18.3×.

**Method:** k6 ramps from 1 to 2,000 RPS over 20 minutes. A framework's score is the full
10-second window **with zero HTTP failures that contains the most successful requests**.
The README states plainly: *"the ramp deliberately overloads every app."*

**Workload:** two read-only endpoints (`GET /api/v1/chirps` paginated feed,
`GET /api/v1/chirps/{id}`), on a deliberately tiny dataset — 200 chirps, 10 authors — so
the test measures the framework, not MySQL. Mix: 50% latest feed, 20% next page, 10%
previous page, 20% detail. No writes, no meaningful joins, no business logic.

**Infrastructure:** every app gets **1 vCPU / 4 GiB**. The worker configuration is where
this gets interesting:

| app | concurrency model |
|---|---|
| Laravel PHP | Laravel 13 + Eloquent, Octane on FrankenPHP, `OCTANE_WORKERS=4` |
| Django | gunicorn, `--workers 2 --worker-class sync --threads 1` |
| Rails | Puma, `WEB_CONCURRENCY=0`, `RAILS_MAX_THREADS=3` |
| Rocket | `ROCKET_WORKERS=1` |
| Beego, Laravel Rust | event-loop / async runtime |

### Three things that change how the number should be read

**(a) It is not a Laravel-Rust-specific advantage.** The three compiled/async stacks
cluster tightly: Laravel Rust 1,774, Rocket 1,623, Beego 1,596. Laravel Rust is ~9% ahead
of a plain Rocket app. The 18× is the gap between *that cluster* and the interpreted
stacks (Rails 253, Django 183, PHP 97), not evidence that Laravel Rust is specially fast.

**(b) Much of it is plausibly the concurrency model rather than instruction throughput.**
On a single vCPU, four PHP worker processes serve roughly four concurrent requests; an
async server multiplexes thousands of in-flight connections over one thread. This is
**inference** from the published worker configuration and the queueing-shaped latency
(PHP p50 ≈ 1,995 ms at saturation is waiting, not computing), not something the authors
assert.

**(c) At a realistic load, latency was comparable.** The harness also runs a `steady`
profile — 50 RPS for 5 minutes — and the reported result is that all six frameworks
handled it with comparable latency. The difference was **CPU**: ~52% for Laravel PHP
versus 4.2–5.2% for the compiled stacks at the same throughput. So the 18× is a
**headroom and cost** number, not a stopwatch number: *PHP collapsed under deliberate
overload while Rust kept climbing, and Rust costs roughly an order of magnitude less CPU
to serve the same traffic.* Both are real; neither is "your app responds 18× faster."

### And it is not free

The same harness measured 100 cold builds per framework: **Laravel Rust had the slowest
cold builds on Cloud.** Incremental local rebuilds are fast. You pay at compile time in CI
and infrastructure — a trade that matters to a test-heavy, CI-heavy project.

**Incentive caveat:** this benchmark was run by Laravel, about a Laravel product, against
**Laravel's own current PHP framework** (Laravel 13 + Octane — not an older version). The
method is documented, reproducible and the author invites corrections, but it is a
first-party comparison and should be read as such. The caveat is about incentive, not
accuracy.

## 3. What the RustCFML evidence does and does not establish

Wheels is three separable layers:

1. **Language** — CFML.
2. **Engine** — Lucee, Adobe CF, BoxLang, RustCFML.
3. **Framework** — Wheels: ActiveRecord, routing, migrations, the conventions.

Laravel changed layers 1 and 3 together. Wheels' value proposition *is* layer 1: existing
CFML applications, engine portability, CFML developers, CFML hosting. A Rust rewrite does
not speed up Wheels — it produces a different framework that no existing Wheels app can
use. **That argument stands on its own and does not depend on any benchmark.**

**The engine question is a different question, and we have not answered it.** RustCFML is a
**CFML interpreter written in Rust** — it removes the JVM, not interpretation itself. The
relevant evidence we have is:

| measurement | result | what it can bear |
|---|---|---|
| Wheels core suite, RustCFML vs Lucee | **105s vs 83.7s** (2026-11-06); an earlier 52.6 vs 60.9 did **not** reproduce | Valid for the suite. One run against a previous contradictory run is a variance signal, not a verdict. **Not** a request-serving measurement. |
| RustCFML's own published HTTP figures (their docs, not verified by us) | **1,908 vs 1,205 RPS** at `-c 1`; 5,466 vs 2,648 at `-c 10`; 6,983 vs 3,503 at `-c 50`; **25,833 vs 8,085** with keep-alive at `-c 50` | A request-serving advantage on a trivial warmed page. First-party and not representative of a Wheels app, but it directly contradicts "engine delta ≈ 0". |
| Engine coupling in real apps | PMX and CounterPro use JVM/Lucee APIs in **roughly 180 files each** (`CreateObject("java")`, `cfadmin`, JDBC datasource registration) — source: [test-suite-wall-time.md](../testing/test-suite-wall-time.md) | Porting either app to another engine is XL effort **and** changes test fidelity. |

The honest summary: **RustCFML has a suite-level disadvantage and an HTTP-level advantage
on a trivial page; neither settles a representative Wheels request workload.** An earlier
draft of this document concluded "the engine path lost" from the suite number alone. That
was too strong: a core test suite includes migration, fixtures, TestBox orchestration and
setup — exactly the fixed costs a sharded CI already attacks — and says little about
serving requests.

**Where Wheels' time does go (measured):** CI wall time is dominated by fixed cost — ~7m24s
of setup per PMX job, 3–5 minutes per shard, a gates stage at 13m11s. PMX's recorded
baseline test job was 38m31s; its post-sharding refresh run took 25m47s end to end. (Those
are different metrics — test job versus end-to-end — so treat the comparison as
directional.) None of this measures a request.

## 4. The paths, with honest verdicts

| path | what it is | effort | verdict |
|---|---|---|---|
| **A. New framework in Rust** | A Wheels-shaped framework written in Rust. What Laravel did. | XXL, multi-year | **A different product.** No existing Wheels app runs on it; ecosystem re-earned from zero. Rejected on effort and migration, not on benchmarks. |
| **B. Rust engine** | The RustCFML bet: keep CFML, change the runtime. | XL | **Unsettled.** Suite says not faster; RustCFML's own HTTP docs say faster on a trivial page; nobody has measured a Wheels request workload. |
| **C. Compiled artifacts inside the existing stack** | Precompiled/warm CFCs, bytecode caches, avoiding first-hit compilation; Lucee/Adobe compile CFCs, RustCFML has production bytecode caches. | M | **Not yet evaluated.** Not a rewrite, and plausibly improves cold/warm request CPU. Deserves a measurement before dismissal. |
| **D. Native hot path behind a boundary** | Keep CFML and Wheels; push one measured hotspot (query hydration, serialization) into Rust via JNI/Lucee extension. Laravel's own post recommends exactly this shape: run PHP and Rust side by side and move the busiest parts. | L–XL | **Profile-gated, unknown ceiling.** Our own framework-layer work (SQL-builder op reduction, per-property settings hoist) shows framework overhead is nonzero and accessible. Cannot be dismissed by an engine measurement. |
| **E. Async/compiled serving layer in front** | A Rust HTTP/sidecar layer in front of Lucee, or a different serving runtime. | XL, operationally complex | **Not evaluated.** Does not require rewriting Wheels, so "18× needs a different framework" does not rule it out; the cost is operational. |

Only A is rejected outright, and it is rejected on product grounds rather than performance.
B, C, D and E all reduce to one question nobody has measured: **on a real Wheels request,
what share of the time is database, engine, and framework?**

## 5. What does transfer

1. **Measure at the operating point, not at saturation.** Two profiles — a ramp for
   headroom and a steady load for real latency and CPU. Our performance artifacts measure
   *test-suite wall time*; we have no throughput/CPU-per-request profile for serving. That
   is the missing instrument.
2. **Track CPU per request as the cost metric.** The genuinely persuasive part of the
   Laravel result is not the RPS graph, it is ~52% vs ~5% CPU for identical throughput.
   That is a hosting bill. Wheels has no equivalent number.
3. **Compile-time-typed models are a correctness and experience win, not a speed win.**
   Typed columns that fail the build rather than the request are the most transferable idea
   in Laravel Rust, and CFML can approximate much of it with better validation and
   introspection without changing languages.
4. **Know your workload before choosing a language.** Their 18× comes from a workload where
   the framework *is* the cost. Whether Wheels is in that regime is unmeasured.

## 6. Recommendation

**Do not pursue a full Rust rewrite of Wheels.** That conclusion does not depend on the
benchmark debate: a rewrite has no migration path for existing CFML apps and a multi-year
cost, and Laravel Rust is a parallel product rather than an upgrade to Laravel PHP.

**Do run the cheap experiment now rather than waiting for a production app to melt.** It is
days of work and it converts every open question in this document into evidence:

1. **Build a minimal Wheels app** shaped like the Laravel harness: two read-only endpoints
   (list + detail) over a 200-row dataset, no writes, no meaningful joins. Also serve the
   same endpoint **directly, without Wheels**, so the engine/framework split is observable.
2. **Run on Lucee 7 and, where the app is supported, RustCFML**, at **1 vCPU / 4 GiB**,
   warmed, with both profiles — 1→2,000 RPS over 20 minutes and 50 RPS for 5 minutes.
3. **Three runs minimum**, recording successful RPS, p50/p95/p99, CPU %, **CPU per
   request**, and errors. Report median and spread; one run against one contradictory run
   is how the current RustCFML ambiguity arose.
4. **Profile one real Wheels request** and split it into database, engine/CFC dispatch,
   routing/DI, ORM mapping/hydration and rendering.

Then decide:

- If **database dominates**, the "language will not help" conclusion has evidence, and the
  lever stays what it has been: fewer round-trips, better query shape, less fixed setup,
  sharding.
- If **framework or engine CPU is a material share**, a profiling-gated Option C/D spike is
  justified — and it is a bounded spike, not a rewrite.
- If **engine share is large and RustCFML's HTTP advantage survives a Wheels-shaped
  workload**, the engine bet reopens on evidence rather than folklore.

**Revisit conditions, restated in measured terms:** do not gate future work on "RustCFML
matches the core suite across several runs" alone — a suite result cannot answer a serving
question. Gate on **request-serving CPU/throughput and the measured framework/engine
split** from the experiment above.

## 7. Caveats and what is not verified here

- I did not run the Laravel benchmarks. All Laravel figures are quoted from the published
  post and the harness README.
- No Wheels number was re-measured for this document. The suite figures and the ~180-file
  coupling count come from [test-suite-wall-time.md](../testing/test-suite-wall-time.md).
- The RustCFML HTTP figures in §3 are **RustCFML's own published documentation**, not a
  measurement made by us. They cover a warmed "Hello World" in production mode. Treat them
  as a first-party claim that contradicts the suite inference, not as proof about Wheels.
- The concurrency-model reading in §2(b) is **inference** from published worker
  configuration and queueing-shaped latency.
- The `steady` 50 RPS result and the per-framework CPU percentages are reported by the
  benchmark's authors (first-party; see the §2 incentive caveat).
- The Option C/D/E rows are **not evaluated**; they are listed as open questions with
  effort estimates, not findings.

## 8. Revision note

This document was adversarially reviewed before merge. The review's substantive corrections
are incorporated above, and are recorded here so the reasoning is auditable:

1. **"Laravel's own older product" was wrong** — Laravel PHP 13 on Octane is the current
   framework, not an older one. The incentive caveat now says "Laravel's own current PHP
   framework."
2. **The window rule was misquoted** — it is the zero-failure window containing the most
   successful requests, not simply "the best 10-second window."
3. **"RustCFML removes the JVM and the interpreted runtime" was overstated** — it is a CFML
   *interpreter* written in Rust. It removes the JVM, not interpretation.
4. **"The engine path lost" was too strong** and has been replaced by §3: the suite shows
   no advantage; RustCFML's own HTTP docs show an advantage on a trivial page; a
   representative Wheels request workload has never been measured. The single suite
   comparison, against a previous contradictory run, could not carry the original claim.
5. **Option C was dismissed on a non sequitur** — an engine-level delta says nothing about
   *framework* overhead, and our own SQL-builder and settings-hoist work proves framework
   overhead is nonzero and accessible. Table expanded to five paths; "ceiling is low"
   replaced with "profile-gated, unknown ceiling."
6. **A compiled-artifact path and an async serving layer were missing** and are now rows C
   and E.
7. **The PMX figure is now cited with its metric** (38m31s test job baseline; 25m47s
   end-to-end refresh) instead of being presented as a like-for-like comparison.
8. **The recommendation changed** from "revisit only if…" to "run the cheap request-serving
   experiment now," with a concrete protocol, because the doc itself observes that we lack
   the instrument that would answer the question.
