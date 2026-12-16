# Testing: changing settings in specs

Part of the Wheels application guide; start with `../CLAUDE.md`.

## Changing a setting in a spec

Read and write `application.wheels.<setting>` and restore it afterwards. Never write `application.$wheels.<setting>`: `$wheels` only exists while `onApplicationStart` runs, and because the framework reads from `$wheels` whenever that key exists, the write creates a one-key struct that every later request reads (errors like `key [MIXINS] doesn't exist`) until the test application is restarted.

```cfm
var original = application.wheels.cachePartials;
application.wheels.cachePartials = true;
try { /* exercise it */ } finally { application.wheels.cachePartials = original; }
```

To test partial caching, turn `cachePartials` on this way and call `application.wo.$clearCache("partial")` before and after, so cached output doesn't leak between specs.

## Reading fresh rows past the per-request query cache

Finders cache their results for the rest of the request (the `cacheQueriesDuringRequest` setting, on by default), and a spec runs in a single request. A save **through a model** (`create`, `update`, `updateAll`, `delete`, `deleteAll`, `insertAll`) clears that model's cached queries, so re-reading the **same** model after its own save returns fresh rows — no extra step needed.

The cache stays stale only when data changes *without* the cached model's own save clearing it:

- **raw SQL** (`queryExecute`, or a migration's `execute`) — it bypasses the model, so nothing clears the cache;
- a write through a **different** model than the one you re-query — e.g. creating a `Comment` does not refresh a cached `model("Post").findAll(include = "comments")`;
- data changed in a **separate request** — an HTTP request through the test client runs in its own request, so the spec's own cached reads are unaffected.

Two ways to read fresh rows in those cases:

- Pass `reload=true` to the finder for a single call:

```cfm
// data changed outside this model's own save (raw SQL, another model, or a
// separate test-client request); reload=true re-runs the query
expect(model("Post").findAll(reload = true).recordCount).toBe(3);
```

- Clear the whole request cache when several later reads must not see anything cached earlier:

```cfm
model("Post").forgetCachedQueries();    // just that model's cached finder results
forgetCachedQueries("Post");            // same, by name, from anywhere
forgetCachedQueries(all = true);        // every model's cached results this request
```

`forgetCachedQueries()` drops the per-request finder cache (`cacheQueriesDuringRequest`). Called on a model it scopes to that model; from a controller/view/job pass a model name or `all = true` (a bare call outside a model throws rather than silently wiping everything). Prefer it over reaching into the reserved `request.wheels["$queryCache"]` key.

## Rolling back what each spec writes (4.2+)

Specs do not roll back by default: a row one spec creates is visible to the next. A spec file opts in from its component body:

```cfm
component extends="wheels.WheelsTest" {

    this.isolation = "transaction";

    function run() {
        describe("Post", () => {
            it("creates a post", () => {
                model("Post").create(title = "Temp", body = "B");
                expect(model("Post").count(where = "title='Temp'", reload = true)).toBe(1);
            });
        });
    }
}
```

Each spec then runs, with its `beforeEach` and `afterEach`, in one transaction that the runner rolls back when the spec ends, so the file needs no cleanup code. Model writes behave as in the application: one that fails undoes its own writes only (it runs behind a savepoint), and `afterCommit` / `afterRollback` fire when its own transaction would have ended.

Not covered, so leave the setting off for specs that depend on them: requests through `$testClient()` and threads (another connection), code that runs `transaction action="commit"` (it commits the spec's transaction on every engine but BoxLang), rows created in `beforeAll`, DDL on MySQL and Oracle, and `asyncAll` suites. Generated ids are not rolled back; do not assert on their values.

## Counting the queries a call sends (4.2+)

`assertQueries(count, callback)`, `assertNoQueries(callback)`, `assertQueriesMatch(pattern, callback, count = "")`, `assertNoQueriesMatch(pattern, callback)` and `recordQueries(callback)` (returns `[{sql, dataSource}]`) count the SQL statements the model layer sends while `callback` runs. They're in every `wheels.WheelsTest` spec. They return the callback's result, take an optional `dataSource` filter, nest, and list the statements on failure with each bound value as `?` (a value written into the SQL with `parameterize = false` appears as written).

```cfm
var post = assertQueries(1, () => model("Post").findByKey(1));
assertNoQueries(() => post.title);
assertNoQueriesMatch("comments", () => model("Post").findAll(include = "author"));
```

What isn't counted: a finder answered from the per-request query cache above (no SQL is sent; pass `reload = true`), raw `queryExecute` (including advisory locks, the migration lock, the job store and SQL Server's probes), transaction control, and test-client requests (a request of their own).

## Which environment app specs run in

`wheels test` runs your specs in the environment `.env` sets (`WHEELS_ENV=development` in a new app), not `testing`, so `config/testing/settings.cfm` doesn't apply to them. Put spec-wide defaults in `config/development/settings.cfm`. For example, to keep every spec from sending mail:

```cfm
// config/development/settings.cfm (this also stops your development server from sending mail)
set(functionName = "sendEmail", deliver = false);
```

To turn delivery off for a single spec instead, see `.ai/mailers.md`.

## POSTs through the test client and CSRF

Controllers extending the app's `Controller` call `protectsFromForgery()`, so a POST, PUT, PATCH or DELETE needs the session's authenticity token. `$testClient()` handles it like a browser: fetch a page that has the token (a form, or `csrfMetaTags()` in the layout) and the client sends it on the next unsafe requests, as the `X-CSRF-Token` header and the `authenticityToken` form field:

```cfm
var testClient = $testClient();
testClient.get("/posts/new");
testClient.post("/posts", {"post[title]": "T", "post[body]": "B"})
    .assertRedirect();  // redirectTo() answers a POST with 303
```

After a login, the session (and its token) changes: GET a page again before the next form post. Also `fetchCsrfToken(path)`, `csrfToken()`, `withCsrfToken(token)`, and `withoutCsrfToken()` to test the 403.

## Setting the client address

`fromAddress(ip)` makes a request appear to come from a given client address, so per-client behaviour (rate limiting, IP allow/deny rules) is testable:

```cfm
$testClient().fromAddress("203.0.113.9").get("/api/search");   // RateLimiter / IP rules see 203.0.113.9
```

The address reaches middleware through the request context; it never changes `cgi.remote_addr`, so app code reading that directly is unaffected, and it is ignored outside the isolated test application.

## Saving and restoring route state in specs

A spec that redefines the route table leaks stale routes into every spec that runs after it (wrong `linkTo`/`urlFor` output, phantom named routes). `wheels.WheelsTest` provides three helpers so a route-manipulating spec cleans up after itself: `$snapshotRoutes()` captures the full route state, `$restoreRoutes(snapshot)` puts it back, and `$clearRoutes()` empties it so you can define a fresh table. Snapshot in `beforeEach`, restore in `afterEach`:

```cfm
beforeEach(() => {
    var g = application.wo;
    variables._routes = $snapshotRoutes();
    $clearRoutes();
    g.mapper().resources("widgets").end();
    g.$setNamedRoutePositions();
});
afterEach(() => $restoreRoutes(variables._routes));
```

`$snapshotRoutes()` captures everything a redefinition touches — the route list, the static-route index, named-route positions, the `urlFor` caches, and the dynamic route index and route-table generation — so `$restoreRoutes()` leaves the table byte-for-byte as it was, with no leakage into later specs.

## Traveling the clock

`travelTo(moment, callback)` freezes the framework clock for the callback so time-dependent behaviour is testable without sleeping:

```cfm
travelTo("2026-10-04 12:00:00", function() {
    // code under test sees 12:00:00
});
```

Features that read the clock through the seam (`$now()` / `$tick()`) honour it: cache expiry and culling, the RateLimiter rate-limit windows, and model `createdAt`/`updatedAt` timestamps. The override is request-scoped and restored after the callback (even if it throws), so it never leaks into another spec. It does not reach a separate `$testClient()` request (that runs its own request); test in-process code with it.

## Rerunning only the specs that failed

`wheels test` records each bundle's result (one spec file: passed, failed or errored, with its duration) in `tests/.wheelstest/last-run.json`. A filtered run updates only the bundles it ran. Use the record to keep the fix loop short on a large suite:

```bash
wheels test --failed                  # rerun only the bundles that failed or errored last time
wheels test --failed --filter=models  # the same, limited to one directory
wheels test --failed-first            # the whole scope, last time's failures first
```

`--failed` never falls back to the full suite: with no recorded run it exits non-zero, and with no recorded failure it prints a notice and runs nothing. Run the whole suite once (`wheels test`) before relying on it, and again before you call the work done. `tests/.wheelstest/` is local state; don't commit it.

## Finding slow specs (4.2+)

`wheels test --slowest=20` lists the 20 slowest specs after the summary, each with the milliseconds spent in setup (all its `beforeEach` closures), body, and teardown (all its `afterEach` closures), then how the time splits across the whole run. The numbers come from the runner's JSON (`wheels test --reporter=json`, or `/wheels/app/tests?format=json`), where each spec of a `wheels.WheelsTest` bundle has `setupMs`, `bodyMs` and `teardownMs` next to `totalDuration`. A spec that never started (`xit`) has none of them.

Add `--sql-counts` (or `&sqlCounts=true` on the runner URL) to also get `sqlCount`, `setupSqlCount`, `bodySqlCount` and `teardownSqlCount` per spec. They count what `recordQueries()` counts, so the same statements are left out (see "Counting the queries a call sends" above), and there is a count but no SQL time.

```bash
wheels test --slowest=20 --sql-counts
```

A large `setupMs` across many specs points at a `beforeEach` that rebuilds data; build it once in `beforeAll` or `tests/populate.cfm` instead.
