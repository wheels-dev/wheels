/**
 * Base WheelsTest spec for Wheels tests.
 * Dynamically binds methods from `application.wo` into both
 * the `variables` and `this` scope for convenience.
 *
 * This is the primary base class for BDD-style tests in Wheels.
 * Extends: wheels.Testbox (deprecated) → wheels.WheelsTest (current)
 */
component extends="wheels.wheelstest.system.BaseSpec" {

    // Pseudo-constructor (runs automatically). Kept so specs that EXTEND
    // WheelsTest get their helpers bound during child compilation.
    $bindApplicationHelpers();
    $guardTestRunDataSource();

    /**
     * Refuses to build a spec bundle when this run was meant to use the test
     * datasource but the app's primary datasource is active, e.g. a project
     * tests/runner.cfm that sets the datasource itself. Only acts inside a run
     * started through Public.cfc's project-runner path (which records its
     * datasource decision for the request); a no-op everywhere else.
     */
    public void function $guardTestRunDataSource() {
        // A run that is still building bundles is alive: keep its deadline ahead, so
        // the stranded-run recovery never restores the primary datasource mid-run.
        if (StructKeyExists(application, "$$$appTestRunDeadline") && StructKeyExists(application, "wo")) {
            application.wo.$extendTestRunDeadline(from = Now());
        }
        if (!StructKeyExists(request, "wheels") || !StructKeyExists(request.wheels, "$testDataSourceDecision")) {
            return;
        }
        local.decision = request.wheels.$testDataSourceDecision;
        if (
            local.decision.action == "swap"
            && StructKeyExists(application, "wheels")
            && Compare(application.wheels.dataSourceName, local.decision.primary) == 0
        ) {
            Throw(
                type = "Wheels.TestDatabaseNotAvailable",
                message = "This test run uses the '#local.decision.target#' datasource, but the app's primary datasource '#local.decision.primary#' is active.",
                extendedInfo = "Something in the run set the datasource back to the primary one; a tests/runner.cfm copied from an older Wheels release can do this. Replace it with the runner `wheels new` creates (it includes wheels/tests/app-runner.cfm)."
            );
        }
    }

    /**
     * Bind application.wo's helpers into this instance (both variables and
     * this scope). Runs from the pseudo-constructor above AND from init():
     * RustCFML skips pseudo-constructor code when instantiating an
     * already-compiled component directly (new wheels.WheelsTest()), so
     * init() covers that path. The binding is idempotent, so engines that
     * run both paths are unaffected.
     */
    public any function $bindApplicationHelpers() {
        if (!structKeyExists(application, "wo")) {
            return this;
        }
        // Iterate struct keys on application.wo and bind every UDF. This
        // catches both methods declared on Global.cfc (visible to
        // getMetaData) AND helpers merged in via cfinclude (e.g.
        // app/global/functions.cfm), which getMetaData(application.wo).functions
        // does NOT enumerate — see #2790.
        local.metaIndex = {};
        for (local.fn in getMetaData(application.wo).functions) {
            local.metaIndex[local.fn.name] = local.fn.access;
        }

        for (local.key in application.wo) {
            if (!isCustomFunction(application.wo[local.key])) {
                continue;
            }
            // For methods present in CFC metadata, keep the existing
            // public-only filter; include-injected helpers have no
            // access modifier so they're treated as public.
            if (structKeyExists(local.metaIndex, local.key) && local.metaIndex[local.key] neq "public") {
                continue;
            }
            if (structKeyExists(variables, local.key) || structKeyExists(this, local.key)) {
                continue;
            }
            variables[local.key] = application.wo[local.key];
            this[local.key]      = application.wo[local.key];
        }
        return this;
    }

    /**
     * Constructor — re-runs the helper binding so a directly instantiated
     * WheelsTest works on engines that skip pseudo-constructor code for
     * already-compiled components (RustCFML). Matches BaseSpec's remote
     * access modifier, which Adobe requires of overrides.
     */
    remote WheelsTest function init() {
        $bindApplicationHelpers();
        $guardTestRunDataSource();
        return this;
    }

    /**
     * Create a TestClient and visit the given path (HTTP GET).
     * Returns the TestClient for fluent assertion chaining.
     *
     * Usage in tests:
     *   visit("/users").assertOk().assertSee("John")
     *
     * @path URL path to visit
     */
    public any function visit(required string path) {
        return $testClient().get(arguments.path);
    }

    /**
     * Runs one spec. Overrides the engine's runSpec() to give a bundle per-spec database
     * isolation when it asks for it in its pseudo-constructor:
     *
     *   component extends="wheels.WheelsTest" {
     *       this.isolation = "transaction";
     *
     * The spec then runs inside one database transaction, together with its beforeEach and
     * afterEach closures, and the transaction is rolled back when the spec ends, pass or fail.
     * Rows the spec creates need no cleanup and are never seen by another spec. Without the
     * setting (or with "none") nothing changes: the engine's runSpec() runs as it is.
     *
     * Model writes inside the spec behave as they do in the application. Each one that would
     * have opened a transaction runs behind a savepoint instead ($specTransactionUnit() in
     * model/transactions.cfm), so a failed save undoes its own writes and leaves the spec's
     * earlier rows alone.
     *
     * What the rollback cannot reach: writes made on another connection (a thread the spec
     * starts, a request made through $testClient()), writes the code under test commits itself
     * with `transaction action="commit"` (every engine but BoxLang commits the spec's
     * transaction there), rows created in beforeAll, and statements the database commits by
     * itself (DDL on MySQL and Oracle). Specs that need any of those keep the default.
     *
     * Same signature and access as BaseSpec.runSpec(), which Adobe CF requires of an override.
     */
    function runSpec(
        required spec,
        required suite,
        required testResults,
        required suiteStats,
        required runner
    ) {
        var isolationMode = $specIsolation();
        // No isolation asked for, or a spec's transaction is already open around this one (a
        // spec that itself runs a bundle): that transaction covers this spec too.
        if (isolationMode == "none" || $specTransactionOpen()) {
            return super.runSpec(argumentCollection = arguments);
        }
        var isolationProblem = $specIsolationProblem(mode = isolationMode, suite = arguments.suite);
        if (Len(isolationProblem)) {
            return $reportSpecIsolationProblem(
                spec = arguments.spec,
                suiteStats = arguments.suiteStats,
                testResults = arguments.testResults,
                message = isolationProblem
            );
        }
        if (!StructKeyExists(request, "wheels")) {
            request.wheels = {};
        }
        // The try has no catch clause on purpose: on BoxLang an abort skips a finally whose try
        // has one (cross-engine invariant 22), and the rollback below must always run.
        transaction {
            try {
                request.wheels.$specTransaction = true;
                super.runSpec(argumentCollection = arguments);
            } finally {
                request.wheels.$specTransaction = false;
                transaction action="rollback";
            }
        }
        // Reads the spec made may be cached for this request, and the whole run is one request:
        // drop them, or a later spec is served rows that were just rolled back.
        request.wheels["$queryCache"] = {};
        return this;
    }

    /**
     * Internal. The isolation this bundle asked for through `this.isolation`, lower-cased;
     * "none" when it is not set.
     */
    public string function $specIsolation() {
        if (!StructKeyExists(this, "isolation") || !IsSimpleValue(this.isolation)) {
            return "none";
        }
        local.mode = LCase(Trim(this.isolation));
        return Len(local.mode) ? local.mode : "none";
    }

    /**
     * Internal. True while a spec's own transaction is open in this request.
     */
    public boolean function $specTransactionOpen() {
        return StructKeyExists(request, "wheels")
            && StructKeyExists(request.wheels, "$specTransaction")
            && IsBoolean(request.wheels.$specTransaction)
            && request.wheels.$specTransaction;
    }

    /**
     * Internal. Why a spec cannot run with the isolation its bundle asked for, or an empty
     * string when it can. An `asyncAll` suite runs each spec in a thread of its own, while the
     * marker a spec's transaction sets is shared by the whole request, so the two cannot be
     * combined; a silent run without isolation would leave rows the bundle never cleans up.
     */
    public string function $specIsolationProblem(required string mode, required struct suite) {
        if (arguments.mode != "transaction") {
            return "this.isolation is set to '" & arguments.mode & "'. The supported values are 'transaction' and 'none'.";
        }
        if (
            StructKeyExists(arguments.suite, "asyncAll")
            && IsBoolean(arguments.suite.asyncAll)
            && arguments.suite.asyncAll
        ) {
            return "this.isolation = 'transaction' cannot be combined with an asyncAll suite: its specs run in threads of their own, outside the spec's transaction.";
        }
        return "";
    }

    /**
     * Internal. Records a spec as an error without running any of it (no beforeEach, no body),
     * for a bundle whose isolation setting cannot be honoured. Mirrors the error branch of
     * BaseSpec.runSpec(), which only runs once the spec is already under way.
     */
    public any function $reportSpecIsolationProblem(
        required struct spec,
        required struct suiteStats,
        required any testResults,
        required string message
    ) {
        var specStats = arguments.testResults.startSpecStats(arguments.spec, arguments.suiteStats);
        // A struct, read without the `local.` prefix: a write through `local.` inside a catch
        // does not persist on BoxLang (cross-engine invariant 11).
        var failure = {error = {}};
        try {
            Throw(
                type = "Wheels.SpecIsolationNotSupported",
                message = arguments.message,
                detail = "The spec was not run. Fix the bundle's this.isolation setting, or remove it to run without isolation."
            );
        } catch (any e) {
            failure.error = e;
        }
        try {
            specStats.status = "Error";
            specStats.error = failure.error;
            specStats.failMessage = failure.error.message;
            specStats.failDetail = failure.error.detail;
            specStats.failOrigin = failure.error.tagContext;
            arguments.testResults.incrementSpecStat(type = "error", stats = specStats);
        } finally {
            arguments.testResults.endStats(specStats);
            // Wheels: this path never reaches BaseSpec.runSpec(), so its finally does not run.
            // startSpecStats() still attached `$stats` to the spec definition here; remove it
            // when the spec ends, as every other path does.
            if (IsStruct(arguments.spec)) {
                StructDelete(arguments.spec, "$stats");
            }
        }
        return this;
    }

    /**
     * Join a suffix onto the engine's temp directory with the separator
     * normalized. RustCFML's GetTempDirectory() omits the trailing slash
     * (Lucee and Adobe include it), so a bare concatenation produces a path
     * at the filesystem root on Linux — `/tmpwheels-…` instead of
     * `/tmp/wheels-…` — and every file operation fails with a permission
     * error. Use this helper for BOTH construction and cleanup so the
     * RemoveChars/Replace sweeps in specs' finally blocks key on the same
     * normalized form.
     */
    public string function $tempPath(required string suffix) {
        local.tmp = GetTempDirectory();
        if (Right(local.tmp, 1) != "/" && Right(local.tmp, 1) != "\") {
            local.tmp &= "/";
        }
        return local.tmp & arguments.suffix;
    }

    /**
     * MockBox, with its stub directory in place. MockBox writes a generated stub for
     * each mocked method under its generation path (`/testbox/system/stubs` by
     * default, relative to the webroot) and fails when that directory is missing, as
     * it is in an app made with `wheels new`. Every mock helper (createMock,
     * createEmptyMock, createStub, prepareMock, querySim) goes through here.
     *
     * @generationPath Where MockBox writes its stubs; empty keeps the current path.
     */
    public any function getMockBox(string generationPath = "") {
        local.mockBox = super.getMockBox(argumentCollection = arguments);
        $ensureMockStubDirectory(local.mockBox);
        return local.mockBox;
    }

    /**
     * Creates `mockBox`'s stub directory, and any missing parents, when it does not
     * exist. One level at a time with DirectoryCreate(): its create-parents argument
     * is Lucee-only (issue #2567) and java.io.File is not available on every engine.
     *
     * @mockBox A wheels.wheelstest.system.MockBox.
     */
    public void function $ensureMockStubDirectory(required any mockBox) {
        local.dir = ReReplace(ExpandPath(arguments.mockBox.getGenerationPath()), "[/\\]+$", "");
        local.missing = [];
        while (Len(local.dir) && !DirectoryExists(local.dir)) {
            ArrayPrepend(local.missing, local.dir);
            local.parent = ReReplace(GetDirectoryFromPath(local.dir), "[/\\]+$", "");
            if (local.parent == local.dir) {
                break;
            }
            local.dir = local.parent;
        }
        for (local.path in local.missing) {
            try {
                DirectoryCreate(local.path);
            } catch (any e) {
                // Another request may have created it meanwhile.
                if (!DirectoryExists(local.path)) {
                    rethrow;
                }
            }
        }
    }

    /**
     * The Wheels repository root, with a trailing slash, derived from the `/wheels`
     * mapping (`vendor/wheels`).
     */
    public string function $frameworkRepoRoot() {
        return ExpandPath("/wheels/../..") & "/";
    }

    /**
     * Skips the calling spec when the run is not inside the Wheels framework
     * repository. The framework suite run from an app (`/wheels/core/tests`) has
     * no `cli/`, `tools/`, `.github/`, `web/` or demo app, so a spec that reads
     * them reports as skipped there, naming the path it needs, instead of
     * erroring. Call it first in the spec, before any try/catch. Returns the
     * absolute path.
     *
     * @relativePath The path the spec reads, relative to the repository root.
     */
    public string function $requireRepoPath(required string relativePath) {
        local.relative = ReReplace(arguments.relativePath, "^[/\\]+", "");
        local.root = $frameworkRepoRoot();
        if (!DirectoryExists(local.root & "cli/lucli/templates")) {
            skip("Needs '" & local.relative & "' from the Wheels framework repository, which an app does not have.");
        }
        return local.root & local.relative;
    }

    /**
     * The built-in request scope's tenant struct, or `{}` when none is set.
     *
     * A spec handler or middleware carries a parameter named `request`, so the bare
     * `request` token inside it is ambiguous: on Adobe CF 2023 2023.0.27+331060 a
     * bare write goes to the built-in scope while IsDefined/StructKeyExists resolve
     * to `arguments.request`, and on Adobe 2025 the token resolves inconsistently
     * within one function (cross-engine invariant 15, issue #4763). These helpers
     * have NO parameter named `request`, so the bare scope reference inside them is
     * unambiguously the built-in scope on every engine. Use them in spec handlers
     * instead of `IsDefined("request...")` / `request.wheels.*`.
     */
    public struct function $builtInRequestTenant() {
        if (IsDefined("request.wheels.tenant") && IsStruct(request.wheels.tenant)) {
            return request.wheels.tenant;
        }
        return {};
    }

    /** True when the built-in request scope has a tenant (see $builtInRequestTenant). */
    public boolean function $hasBuiltInRequestTenant() {
        return IsDefined("request.wheels.tenant");
    }

    /** Removes the tenant from the built-in request scope (see $builtInRequestTenant). */
    public void function $clearBuiltInRequestTenant() {
        if (IsDefined("request.wheels.tenant")) {
            StructDelete(request.wheels, "tenant");
        }
    }

    /**
     * Runs `callback` and returns the SQL statements the model layer sent while it ran, as an array of
     * `{sql, dataSource}`. Each `sql` has a `?` for every bound value, so bound values aren't recorded; a
     * value written into the SQL itself (`parameterize=false`) appears as written.
     * Statements a request query cache answered aren't sent, so they aren't recorded; neither are raw
     * `QueryExecute()` / `cfquery` calls, transaction control, or requests made through a TestClient.
     *
     * @callback A function to run.
     * @dataSource Only record statements sent to this datasource.
     */
    public array function recordQueries(required any callback, string dataSource = "") {
        return $runRecordingQueries(callback = arguments.callback, dataSource = arguments.dataSource).queries;
    }

    /**
     * Fails the spec unless `callback` sends exactly `count` SQL statements (see `recordQueries()`), and
     * returns what `callback` returned. The failure message lists the statements, with `?` for values.
     *
     * @count The number of statements expected.
     * @callback A function to run.
     * @dataSource Only count statements sent to this datasource.
     */
    public any function assertQueries(required numeric count, required any callback, string dataSource = "") {
        local.run = $runRecordingQueries(callback = arguments.callback, dataSource = arguments.dataSource);
        if (ArrayLen(local.run.queries) != arguments.count) {
            fail("Expected #arguments.count# #$queryNoun(arguments.count)#, ran #ArrayLen(local.run.queries)#." & $describeQueries(local.run.queries));
        }
        if (StructKeyExists(local.run, "result")) {
            return local.run.result;
        }
    }

    /**
     * Fails the spec if `callback` sends any SQL statement, and returns what `callback` returned.
     *
     * @callback A function to run.
     * @dataSource Only count statements sent to this datasource.
     */
    public any function assertNoQueries(required any callback, string dataSource = "") {
        return assertQueries(count = 0, callback = arguments.callback, dataSource = arguments.dataSource);
    }

    /**
     * Fails the spec unless at least one statement `callback` sends matches `pattern` (a regular
     * expression, case-insensitive), or exactly `count` statements do when `count` is given.
     * Returns what `callback` returned.
     *
     * @pattern A regular expression matched against each statement's SQL.
     * @callback A function to run.
     * @count The number of matching statements expected; any number above zero when empty.
     * @dataSource Only consider statements sent to this datasource.
     */
    public any function assertQueriesMatch(required string pattern, required any callback, string count = "", string dataSource = "") {
        local.run = $runRecordingQueries(callback = arguments.callback, dataSource = arguments.dataSource);
        local.matched = $matchingQueries(queries = local.run.queries, pattern = arguments.pattern);
        if (Len(arguments.count) ? ArrayLen(local.matched) != Val(arguments.count) : !ArrayLen(local.matched)) {
            fail(
                "Expected " & (Len(arguments.count) ? Val(arguments.count) : "at least one") & " "
                & $queryNoun(Len(arguments.count) ? Val(arguments.count) : 1) & " matching /#arguments.pattern#/, found #ArrayLen(local.matched)#."
                & $describeQueries(local.run.queries)
            );
        }
        if (StructKeyExists(local.run, "result")) {
            return local.run.result;
        }
    }

    /**
     * Fails the spec if any statement `callback` sends matches `pattern` (a regular expression,
     * case-insensitive), and returns what `callback` returned.
     *
     * @pattern A regular expression matched against each statement's SQL.
     * @callback A function to run.
     * @dataSource Only consider statements sent to this datasource.
     */
    public any function assertNoQueriesMatch(required string pattern, required any callback, string dataSource = "") {
        return assertQueriesMatch(pattern = arguments.pattern, callback = arguments.callback, count = "0", dataSource = arguments.dataSource);
    }

    /**
     * Internal. Runs `callback` with a query recorder of its own on the request's recorder stack and
     * returns `{queries, result}` (`result` only when `callback` returned a value). A recorder nested in
     * another sees only its own window; the outer one sees those statements too. The recorder is taken
     * off in a catch-free finally (BoxLang skips a finally next to a catch when a request aborts), so a
     * throwing callback can't leave it behind.
     */
    public struct function $runRecordingQueries(required any callback, string dataSource = "") {
        local.recorder = {id = CreateUUID(), dataSource = arguments.dataSource, queries = []};
        if (!StructKeyExists(request, "wheels")) {
            request.wheels = {};
        }
        if (!StructKeyExists(request.wheels, "$queryRecorders")) {
            request.wheels.$queryRecorders = [];
        }
        ArrayAppend(request.wheels.$queryRecorders, local.recorder);
        local.run = {};
        local.fn = arguments.callback;
        try {
            local.result = local.fn();
            if (StructKeyExists(local, "result")) {
                local.run.result = local.result;
            }
        } finally {
            local.run.queries = $stopQueryRecorder(local.recorder.id);
        }
        return local.run;
    }

    /**
     * Internal. Takes the recorder `id` off the request's stack and returns what it recorded. Read from
     * the stack, not from a copy: Adobe CF can copy a struct's array by value.
     */
    public array function $stopQueryRecorder(required string id) {
        local.rv = [];
        if (!StructKeyExists(request, "wheels") || !StructKeyExists(request.wheels, "$queryRecorders")) {
            return local.rv;
        }
        for (local.i = ArrayLen(request.wheels.$queryRecorders); local.i >= 1; local.i--) {
            if (request.wheels.$queryRecorders[local.i].id == arguments.id) {
                local.rv = request.wheels.$queryRecorders[local.i].queries;
                ArrayDeleteAt(request.wheels.$queryRecorders, local.i);
                break;
            }
        }
        return local.rv;
    }

    /**
     * Internal. The recorded statements whose SQL matches `pattern`, case-insensitive.
     */
    public array function $matchingQueries(required array queries, required string pattern) {
        local.rv = [];
        for (local.query in arguments.queries) {
            if (ReFindNoCase(arguments.pattern, local.query.sql)) {
                ArrayAppend(local.rv, local.query);
            }
        }
        return local.rv;
    }

    /**
     * Internal. The recorded statements for a failure message, one per line and numbered.
     */
    public string function $describeQueries(required array queries) {
        if (!ArrayLen(arguments.queries)) {
            return "";
        }
        local.rv = " Statements:";
        local.iEnd = ArrayLen(arguments.queries);
        for (local.i = 1; local.i <= local.iEnd; local.i++) {
            local.rv &= Chr(10) & "[#local.i#] " & arguments.queries[local.i].sql;
        }
        return local.rv;
    }

    /**
     * Internal. "query" or "queries".
     */
    public string function $queryNoun(required numeric count) {
        return arguments.count == 1 ? "query" : "queries";
    }

    /**
     * Spec phase timing. TestBox's runSpec() runs every spec in three steps: all beforeEach closures
     * ("setup"), the spec body with its aroundEach wrappers ("body"), and all afterEach closures
     * ("teardown"). The three overrides below time the unchanged parent step and add the milliseconds
     * to the spec's stats as `setupMs`, `bodyMs` and `teardownMs`. The JSON reporter copies every
     * key of a spec's stats, so they appear on each spec in the JSON report next to `totalDuration`.
     *
     * The keys are written when a spec's setup starts, so a spec that never starts (`xit`, a skipped
     * suite, a label or focus filter) has none of them, and a spec whose beforeEach throws has
     * `bodyMs` and `teardownMs` at 0. The three don't add up to `totalDuration`: the rest is the
     * runner's own work around them.
     *
     * A catch-free try/finally takes the time, so a step that throws (a failed expectation, an error,
     * skip()) is still timed and its exception continues unchanged.
     */
    public any function runBeforeEachClosures(required suite, required spec) {
        local.phase = $startSpecPhase(spec = arguments.spec, name = "setup", first = true);
        try {
            super.runBeforeEachClosures(arguments.suite, arguments.spec);
            local.phase.completed = true;
        } finally {
            $endSpecPhase(spec = arguments.spec, phase = local.phase);
        }
        return this;
    }

    /**
     * Times the spec body and its aroundEach wrappers as `bodyMs`. See runBeforeEachClosures().
     */
    public any function runAroundEachClosures(required suite, required spec) {
        local.phase = $startSpecPhase(spec = arguments.spec, name = "body");
        try {
            super.runAroundEachClosures(arguments.suite, arguments.spec);
            local.phase.completed = true;
        } finally {
            $endSpecPhase(spec = arguments.spec, phase = local.phase);
        }
        return this;
    }

    /**
     * Times all afterEach closures as `teardownMs`. See runBeforeEachClosures().
     */
    public any function runAfterEachClosures(required suite, required spec) {
        local.phase = $startSpecPhase(spec = arguments.spec, name = "teardown", last = true);
        try {
            super.runAfterEachClosures(arguments.suite, arguments.spec);
            local.phase.completed = true;
        } finally {
            $endSpecPhase(spec = arguments.spec, phase = local.phase);
        }
        return this;
    }

    /**
     * Internal. Starts timing one phase of a spec and returns the phase to hand to $endSpecPhase().
     * The first phase puts the timing keys on the spec's stats (TestResult.startSpecStats() leaves a
     * reference to them on the spec definition as `$stats`).
     *
     * When the run asked for SQL counts (see $specSqlCountsEnabled()), the phase also gets a query
     * recorder of its own on the request's recorder stack, the one recordQueries() uses. It counts
     * what that recorder sees: statements the model layer sends. Raw `QueryExecute()` / `cfquery`
     * calls, transaction control, statements a request query cache answered and requests made through
     * a TestClient are not counted. The model layer reports a statement before it runs it and takes
     * no time, so there is a count for each phase and no SQL time.
     *
     * @spec The spec definition runSpec() passes to the lifecycle steps.
     * @name "setup", "body" or "teardown": the prefix of the phase's keys.
     * @first True for the phase that starts a spec.
     * @last True for the phase that ends a spec.
     */
    public struct function $startSpecPhase(required any spec, required string name, boolean first = false, boolean last = false) {
        var phase = {
            name = arguments.name,
            first = arguments.first,
            last = arguments.last,
            completed = false,
            recorderId = "",
            startedAt = 0
        };
        // Nothing here may fail a spec: a phase that can't be set up is just not reported.
        try {
            var counting = $specSqlCountsEnabled();
            if (arguments.first && IsStruct(arguments.spec) && StructKeyExists(arguments.spec, "$stats")) {
                var stats = arguments.spec.$stats;
                // Bracket notation keeps the keys' case in the JSON report on every engine.
                stats["setupMs"] = 0;
                stats["bodyMs"] = 0;
                stats["teardownMs"] = 0;
                if (counting) {
                    stats["sqlCount"] = 0;
                    stats["setupSqlCount"] = 0;
                    stats["bodySqlCount"] = 0;
                    stats["teardownSqlCount"] = 0;
                }
            }
            if (counting) {
                phase.recorderId = $startSpecPhaseRecorder();
            }
        } catch (any e) {
        }
        phase.startedAt = GetTickCount();
        return phase;
    }

    /**
     * Internal. Ends a phase started with $startSpecPhase(): adds its milliseconds, and its SQL count
     * when it recorded one, to the spec's stats. Called from a finally, so it runs when the phase
     * threw as well. The phase that ends the spec (teardown, or a setup that threw) takes the `$stats`
     * reference off the spec definition again.
     */
    public void function $endSpecPhase(required any spec, required struct phase) {
        var elapsed = GetTickCount() - arguments.phase.startedAt;
        // As in $startSpecPhase(): timing must not replace the exception of a phase that threw.
        try {
            var sqlCount = -1;
            if (Len(arguments.phase.recorderId)) {
                sqlCount = ArrayLen($stopSpecPhaseRecorder(arguments.phase.recorderId));
            }
            if (!IsStruct(arguments.spec) || !StructKeyExists(arguments.spec, "$stats")) {
                return;
            }
            var stats = arguments.spec.$stats;
            stats[arguments.phase.name & "Ms"] = elapsed;
            if (sqlCount >= 0) {
                stats[arguments.phase.name & "SqlCount"] = sqlCount;
                stats["sqlCount"] = (StructKeyExists(stats, "sqlCount") ? stats.sqlCount : 0) + sqlCount;
            }
            if (arguments.phase.last || (arguments.phase.first && !arguments.phase.completed)) {
                StructDelete(arguments.spec, "$stats");
            }
        } catch (any e) {
        }
    }

    /**
     * Internal. Whether this run counts the SQL statements of each spec: the test runner URL carries
     * `sqlCounts=true` (`wheels test --sql-counts` sends it). Off by default, because counting puts a
     * recorder on the request's stack for the whole run, and the model layer then builds a text for
     * every statement it sends.
     */
    public boolean function $specSqlCountsEnabled() {
        if (!IsStruct(url) || !StructKeyExists(url, "sqlCounts") || !IsBoolean(url.sqlCounts)) {
            return false;
        }
        return url.sqlCounts ? true : false;
    }

    /**
     * Internal. Puts a query recorder for one spec phase on the request's recorder stack and returns
     * its id, or "" when the request has no `request.wheels` to hold the stack (a spec may be testing
     * that). The recorder is marked `specPhase`, and its id is kept in `request.$wheelsSpecPhaseRecorders`
     * until $stopSpecPhaseRecorder() takes it off.
     */
    public string function $startSpecPhaseRecorder() {
        if (!StructKeyExists(request, "wheels")) {
            return "";
        }
        if (!StructKeyExists(request.wheels, "$queryRecorders")) {
            request.wheels.$queryRecorders = [];
        }
        if (!StructKeyExists(request, "$wheelsSpecPhaseRecorders")) {
            request.$wheelsSpecPhaseRecorders = {};
        }
        $sweepSpecPhaseRecorders();
        local.id = CreateUUID();
        request.$wheelsSpecPhaseRecorders[local.id] = true;
        ArrayAppend(request.wheels.$queryRecorders, {id = local.id, dataSource = "", queries = [], specPhase = true});
        return local.id;
    }

    /**
     * Internal. Takes a spec phase's recorder off the request's stack and returns what it recorded.
     */
    public array function $stopSpecPhaseRecorder(required string id) {
        if (StructKeyExists(request, "$wheelsSpecPhaseRecorders")) {
            StructDelete(request.$wheelsSpecPhaseRecorders, arguments.id);
        }
        return $stopQueryRecorder(arguments.id);
    }

    /**
     * Internal. Takes spec-phase recorders that no running phase owns off the request's stack. A spec
     * that copies `request.wheels` in one phase and puts the copy back in a later one brings back a
     * copy of a recorder whose phase has ended; left on the stack, it would record every statement of
     * the rest of the run.
     */
    public void function $sweepSpecPhaseRecorders() {
        for (local.i = ArrayLen(request.wheels.$queryRecorders); local.i >= 1; local.i--) {
            local.recorder = request.wheels.$queryRecorders[local.i];
            if (
                IsStruct(local.recorder)
                && StructKeyExists(local.recorder, "specPhase")
                && !StructKeyExists(request.$wheelsSpecPhaseRecorders, local.recorder.id)
            ) {
                ArrayDeleteAt(request.wheels.$queryRecorders, local.i);
            }
        }
    }

    /**
     * Delete a directory and everything in it, symlink-safe.
     *
     * `DirectoryDelete(path, recurse=true)` leaves the directory behind on
     * Adobe CF 2023 when the tree contains a symlink — it throws "The specified
     * directory ... cannot be deleted. This directory is not empty." — which
     * errored the symlink-fixture specs (S4 and the mappings-escape spec in
     * `hardener/PluginsHardenerShouldSpec.cfc`) on every adobe2023 matrix leg
     * and cascaded into the specs that share the same fixture root.
     *
     * Walk the tree first and unlink symlinks with `java.nio.file.Files`, which
     * removes the link itself instead of following it, then hand the now
     * link-free tree to the plain recursive delete. On a JVM-free engine
     * (RustCFML, which never builds symlink fixtures) the walk is a no-op and
     * the recursive delete runs unchanged.
     *
     * @path Directory to remove. A path that does not exist is a no-op.
     */
    public void function $removeTree(required string path) {
        if (!DirectoryExists(arguments.path)) {
            return;
        }
        try {
            $unlinkSymlinks(arguments.path);
        } catch (any e) {
            // No JVM (RustCFML) — nothing to unlink.
        }
        DirectoryDelete(arguments.path, true);
    }

    /**
     * Internal function for `$removeTree()`. Recursively deletes every symlink
     * an entry points at, leaving real files and directories for the caller's
     * recursive delete.
     */
    private void function $unlinkSymlinks(required string path) {
        var jFiles = CreateObject("java", "java.nio.file.Files");
        var jPaths = CreateObject("java", "java.nio.file.Paths");
        // Copy into a fresh array: BoxLang returns a fixed-size array from
        // DirectoryList() and ArrayAppend on it throws with no message.
        var entries = [];
        for (var listed in DirectoryList(arguments.path, false, "path")) {
            ArrayAppend(entries, listed);
        }
        for (var entry in entries) {
            if (jFiles.isSymbolicLink(jPaths.get(entry, []))) {
                jFiles.delete(jPaths.get(entry, []));
            } else if (DirectoryExists(entry)) {
                $unlinkSymlinks(entry);
            }
        }
    }

    /**
     * Return a configured TestClient instance.
     * The base URL is auto-detected from the current server port.
     *
     * @testContext When true (default), send the isolation header + cookie so
     *   fixture HTTP binds the isolated test application (issue #3374). Pass
     *   false to address the live application (isolation specs).
     */
    public any function $testClient(boolean testContext = true) {
        // Do not name this local `client` — that is a reserved CFML scope
        // and Lucee throws "client scope is not enabled" (anti-pattern 11).
        var httpClient = new wheels.wheelstest.TestClient(baseUrl = $getTestBaseUrl(), testContext = arguments.testContext);
        if (arguments.testContext) {
            var ctx = new wheels.events.TestContext();
            // Send the per-process runner secret (not a fixed "1").
            // TestClient requests originate from loopback, so the framework gate
            // binds the isolated application only for this trusted runner.
            var testSecret = ctx.testSecret();
            httpClient.withHeader(ctx.headerName(), testSecret);
            httpClient.withCookie(ctx.cookieName(), testSecret);
        }
        return httpClient;
    }

    /**
     * Auto-detect the base URL of the running test server. Resolved through
     * a layered lookup mirroring BrowserTest.$resolveBaseUrl, so HTTPS,
     * non-localhost, and vhosted setups target the right origin instead of
     * a hardcoded http://localhost. Precedence, highest first:
     *
     *   1. this.testClientBaseUrl             — per-spec override
     *   2. get("testClientBaseUrl")           — Wheels setting
     *   3. -Dwheels.testClient.baseUrl=...    — JVM system property
     *   4. WHEELS_TEST_CLIENT_BASE_URL env    — CI / shell
     *   5. probed servlet local listen port   — when the request's local port
     *                                            differs from its Host port (a
     *                                            port mapping), probe the loopback
     *                                            candidate (http then https) and
     *                                            use the one that answers as HTTP;
     *                                            skip when none answers (AJP, TLS
     *                                            mismatch) so the cgi step runs
     *   6. $detectTestBaseUrlFromCgi(cgi)     — scheme/host/port of the
     *                                            in-flight test-runner request
     *   7. "http://localhost:8080" default    — bare LuCLI port
     */
    private string function $getTestBaseUrl() {
        if (len(this.testClientBaseUrl ?: "")) {
            return this.testClientBaseUrl;
        }

        var configured = $configuredTestClientBaseUrl();
        if (len(configured)) {
            return configured;
        }

        try {
            var mapped = $resolveServletLoopbackBaseUrl(cgi);
            if (len(mapped)) {
                return mapped;
            }
        } catch (any e) {
            // Servlet request unavailable or probe failed — fall through to
            // cgi detection (never block a test run on the probe).
        }

        try {
            var detected = $detectTestBaseUrlFromCgi(cgi);
            if (len(detected)) {
                return detected;
            }
        } catch (any e) {
            // cgi scope unavailable (rare; e.g. background thread) — fall
            // through to the hardcoded default.
        }

        return "http://localhost:8080";
    }

    /**
     * The configured (non-per-instance) TestClient base URL override: the
     * `testClientBaseUrl` setting, then `-Dwheels.testClient.baseUrl`, then the
     * `WHEELS_TEST_CLIENT_BASE_URL` env var, or "" when none is set. A public
     * seam so resolver-level specs can neutralise every ambient override at
     * once — the env var in particular cannot be unset from the JVM, so
     * save/restore is not an option — and drive the probe/cgi path
     * deterministically regardless of the CI environment.
     */
    public string function $configuredTestClientBaseUrl() {
        try {
            var setting = get(name = "testClientBaseUrl");
            if (len(setting ?: "")) {
                return setting;
            }
        } catch (any e) {
            // Setting not registered — fall through to the next layer.
        }

        try {
            var sys = createObject("java", "java.lang.System");
            var prop = sys.getProperty("wheels.testClient.baseUrl");
            if (!isNull(prop) && len(prop)) {
                return prop;
            }
            var envValue = sys.getenv("WHEELS_TEST_CLIENT_BASE_URL");
            if (!isNull(envValue) && len(envValue)) {
                return envValue;
            }
        } catch (any e) {
            // Best-effort: a SecurityManager could deny system access.
        }

        return "";
    }

    /**
     * Derive the test base URL from the in-flight test-runner request,
     * preserving scheme (https) and host instead of assuming
     * http://localhost. Mirrors BrowserTest.$detectBaseUrlFromCgi.
     */
    public string function $detectTestBaseUrlFromCgi(required any cgiScope) {
        if (!structKeyExists(arguments.cgiScope, "server_port") || !val(arguments.cgiScope.server_port ?: 0)) {
            return "";
        }
        var port = val(arguments.cgiScope.server_port);
        var host = len(arguments.cgiScope.server_name ?: "") ? arguments.cgiScope.server_name : "localhost";
        var scheme = (arguments.cgiScope.https ?: "off") == "on" ? "https" : "http";
        var isCanonicalPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443);
        return scheme & "://" & host & (isCanonicalPort ? "" : ":" & port);
    }

    /**
     * Resolve a loopback base URL from the server's actual local listen port,
     * but only when it is a usable HTTP(S) endpoint. A local/Host port mismatch
     * alone does NOT prove a direct loopback HTTP endpoint: behind an AJP front
     * end (IIS+BonCode, mod_jk) the local port is the AJP port, and getScheme()
     * is the logical request scheme (a TLS-terminating HTTP connector can report
     * https on a plain-HTTP socket). So we probe the candidate(s) — http first,
     * then https — and return the first that answers as HTTP. Returns "" when
     * there is no mapping, no servlet port, or nothing answers, so the caller
     * falls through to cgi detection (today's behaviour). Shared by WheelsTest
     * and BrowserTest. Public so the parallel resolver can call it.
     */
    public string function $resolveServletLoopbackBaseUrl(required any cgiScope) {
        var candidates = $servletLoopbackCandidates(arguments.cgiScope, $servletLocalPort());
        var probe = (candidate) => $probeHttpEndpointCached(candidate);
        return $selectAnsweringCandidate(candidates, probe);
    }

    /**
     * Candidate loopback base URLs to probe, http first then https, or [] when
     * there is no port mapping (local port == Host port, or no local port). Pure
     * and public for specs. The scheme is decided empirically by the probe, not
     * taken from getScheme().
     */
    public array function $servletLoopbackCandidates(required any cgiScope, required numeric localPort) {
        if (arguments.localPort <= 0 || !structKeyExists(arguments.cgiScope, "server_port")) {
            return [];
        }
        if (val(arguments.cgiScope.server_port) == arguments.localPort) {
            return [];
        }
        return ["http://127.0.0.1:" & arguments.localPort, "https://127.0.0.1:" & arguments.localPort];
    }

    /**
     * Return the first candidate URL for which probe(url) is true, or "" when
     * none answers. Pure logic with an injected probe so specs can exercise the
     * mapped-answers, only-https-answers, and nothing-answers (AJP/fallback)
     * cases without a live server. Public for specs.
     */
    public string function $selectAnsweringCandidate(required array candidates, required any probe) {
        var probeFn = arguments.probe;
        for (var candidate in arguments.candidates) {
            if (probeFn(candidate)) {
                return candidate;
            }
        }
        return "";
    }

    /**
     * The in-flight servlet request's local listen port, or 0 when unavailable
     * (e.g. a non-servlet engine such as RustCFML, which then skips the whole
     * step). Public so a test double can stub it; the pure candidate logic lives
     * in $servletLoopbackCandidates.
     */
    public numeric function $servletLocalPort() {
        try {
            if (getFunctionList().keyExists("getPageContext")) {
                var req = getPageContext().getRequest();
                if (!isNull(req)) {
                    var p = req.getLocalPort();
                    if (!isNull(p) && val(p) > 0) {
                        return val(p);
                    }
                }
            }
        } catch (any e) {
            // Non-servlet engine or restricted request.
        }
        return 0;
    }

    /**
     * $probeHttpEndpoint memoized per candidate URL (scheme+port) in the
     * application scope. A positive result is cached for the app lifetime; a
     * negative is cached only for a short TTL, so a transient failure (e.g. a
     * cold-start blip) self-heals rather than permanently pinning the candidate
     * as "no HTTP here", while a real AJP front end still avoids paying the
     * timeout on every single $testClient() call within the TTL window.
     * Lock-free: the read/write is a cheap struct op and the probe (which waits)
     * runs outside any lock; concurrent first-use probes are idempotent.
     */
    private boolean function $probeHttpEndpointCached(required string candidate) {
        var cacheKey = "$testClientLoopbackProbe";
        var negativeTtlMs = 60000;
        try {
            var appScope = application[$appKey()];
            if (!structKeyExists(appScope, cacheKey)) {
                appScope[cacheKey] = {};
            }
            var cache = appScope[cacheKey];
            if (structKeyExists(cache, arguments.candidate)) {
                var entry = cache[arguments.candidate];
                // A positive result is cached for the app lifetime; a negative
                // expires after a short TTL so a transient failure self-heals
                // (never permanently pins a cold-start timeout as "no HTTP here").
                if (entry.answer || (GetTickCount() - entry.at) < negativeTtlMs) {
                    return entry.answer;
                }
            }
            var answered = $probeHttpEndpoint(arguments.candidate);
            cache[arguments.candidate] = {answer = answered, at = GetTickCount()};
            return answered;
        } catch (any e) {
            // If the cache scope is unavailable, probe directly (uncached).
            return $probeHttpEndpoint(arguments.candidate);
        }
    }

    /**
     * True when a loopback candidate answers as HTTP. A bare GET (no test-context
     * header, so it never recurses into the isolated-app binding) to a cheap
     * framework endpoint, with redirects disabled and a short timeout. ANY HTTP
     * status (200/302/404/...) means the transport works; a transport failure
     * (connection refused, timeout, AJP speaking a non-HTTP protocol, TLS
     * mismatch) means it does not. Any error is swallowed as "no" so a probe
     * never blocks a test run. Public for specs.
     */
    public boolean function $probeHttpEndpoint(required string candidate) {
        try {
            cfhttp(
                method = "GET",
                url = arguments.candidate & "/WEB-INF/wheels-loopback-probe",
                redirect = false,
                timeout = 1,
                throwonerror = false,
                result = "local.probeResult"
            );
            // "Answers as HTTP" means the server actually sent a status line + headers.
            // The raw `header` field is populated on any real HTTP response (200/302/404/...),
            // and empty on a connect failure or a read timeout (AJP speaking a non-HTTP
            // protocol, TLS mismatch) — where cfhttp synthesizes a 408/502 status_code with
            // no header, so status_code alone cannot be trusted.
            return len(trim(local.probeResult.header ?: "")) > 0;
        } catch (any e) {
            return false;
        }
    }

    /**
     * Snapshot EVERY route-derived structure into an opaque struct that
     * $restoreRoutes() replays to reproduce byte-identical route state.
     *
     * Route specs that redefine the table must restore it in afterEach or
     * they leak stale state into later specs (routes, staticRoutes, and
     * namedRoutePositions are separate structures; $setNamedRoutePositions()
     * APPENDS and mapper().end() rebuilds staticRoutes, so a partial restore
     * is the #4192 bug class). These helpers centralise the full set:
     *
     *   beforeEach(() => { variables._routes = $snapshotRoutes(); $clearRoutes();
     *                      g.mapper()...end(); g.$setNamedRoutePositions(); });
     *   afterEach(() => $restoreRoutes(variables._routes));
     *
     * Managed keys (each guarded, so a key absent on an older base degrades
     * cleanly; includes #4183's dynamicRouteIndex / routeTableGeneration):
     *   application[appKey].{routes, staticRoutes, namedRoutePositions,
     *                        urlForCache, dynamicRouteIndex, routeTableGeneration}
     *   request.wheels.urlForCache  (the whole core suite runs in ONE request,
     *                                so this request-scoped memo persists across specs)
     */
    public struct function $snapshotRoutes() {
        return {
            route = $captureRouteStateKeys(
                application[$routeStateAppKey()],
                "routes,staticRoutes,namedRoutePositions,urlForCache,dynamicRouteIndex,routeTableGeneration"
            ),
            request = StructKeyExists(request, "wheels")
                ? $captureRouteStateKeys(request.wheels, "urlForCache")
                : {}
        };
    }

    /** Restore route state captured by $snapshotRoutes(), exactly — a managed key absent at snapshot time is deleted. */
    public void function $restoreRoutes(required struct snapshot) {
        $applyRouteStateKeys(application[$routeStateAppKey()], arguments.snapshot.route);
        if (StructKeyExists(request, "wheels") && StructKeyExists(arguments.snapshot, "request")) {
            $applyRouteStateKeys(request.wheels, arguments.snapshot.request);
        }
    }

    /** Empty the route table and invalidate every route cache (for the snapshot -> clear -> rebuild -> restore idiom). */
    public void function $clearRoutes() {
        var scope = application[$routeStateAppKey()];
        scope.routes = [];
        scope.staticRoutes = {};
        scope.namedRoutePositions = {};
        StructDelete(scope, "dynamicRouteIndex");
        if (StructKeyExists(scope, "urlForCache")) {
            StructClear(scope.urlForCache);
        }
        if (StructKeyExists(request, "wheels") && StructKeyExists(request.wheels, "urlForCache")) {
            StructClear(request.wheels.urlForCache);
        }
    }

    /** The application key the route table and caches live under ("wheels" unless the framework reports otherwise). */
    private string function $routeStateAppKey() {
        if (StructKeyExists(application, "wo") && StructKeyExists(application.wo, "$appKey")) {
            try {
                var resolved = application.wo.$appKey();
                if (Len(resolved) && StructKeyExists(application, resolved)) {
                    return resolved;
                }
            } catch (any e) {
            }
        }
        return "wheels";
    }

    /** Deep-copy each listed key from a scope, recording whether it was present (so restore can delete absent ones). */
    private struct function $captureRouteStateKeys(required struct scope, required string keyList) {
        var captured = {};
        for (var key in ListToArray(arguments.keyList)) {
            if (StructKeyExists(arguments.scope, key)) {
                captured[key] = {present = true, value = Duplicate(arguments.scope[key])};
            } else {
                captured[key] = {present = false};
            }
        }
        return captured;
    }

    /** Replay captured keys onto a scope: present -> deep-copy back; absent -> delete. */
    private void function $applyRouteStateKeys(required struct scope, required struct captured) {
        for (var key in arguments.captured) {
            if (arguments.captured[key].present) {
                arguments.scope[key] = Duplicate(arguments.captured[key].value);
            } else {
                StructDelete(arguments.scope, key);
            }
        }
    }

    /**
     * Freezes the framework clock ($now() / $tick()) to `moment` for the duration of `callback`, then
     * restores the previous clock. Use it to test time-dependent behaviour — cache expiry, rate-limit
     * windows — deterministically:
     *
     *   travelTo("2026-10-04 12:00:00", function() { ... code under test sees that instant ... });
     *
     * The override is request-scoped, so it never leaks into another request, and it is restored in a
     * catch-free finally, so a throwing or aborting callback still resets the clock. `moment` is a date
     * string or a date object. Returns whatever the callback returns.
     */
    public any function travelTo(required any moment, required any callback) {
        var instant = IsSimpleValue(arguments.moment) ? ParseDateTime(arguments.moment) : arguments.moment;
        var hadClock = StructKeyExists(request, "$wheelsClock");
        var previousClock = hadClock ? request.$wheelsClock : {};
        request.$wheelsClock = {at = instant, tick = instant.getTime()};
        try {
            return arguments.callback();
        } finally {
            if (hadClock) {
                request.$wheelsClock = previousClock;
            } else {
                StructDelete(request, "$wheelsClock");
            }
        }
    }

}
