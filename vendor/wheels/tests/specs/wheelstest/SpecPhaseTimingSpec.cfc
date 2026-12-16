/**
 * Per-spec phase timing: a bundle that extends wheels.WheelsTest reports, for each spec, the
 * milliseconds spent in its beforeEach closures (setupMs), its body (bodyMs) and its afterEach
 * closures (teardownMs), and, when the run asks for it with sqlCounts=true, the SQL statements the
 * model layer sent in each. The keys are added to the spec's stats; nothing else about a run changes.
 *
 * The specs run wheels.tests.resources.wheelstest.SpecTimingFixture through a TestBox of their own.
 */
component extends="wheels.WheelsTest" {

	/**
	 * Both fixture runs happen here, before this bundle's own suite starts, and the specs read
	 * the cached outcomes. The engine keeps the suite it is running in the `thread` scope, and
	 * on RustCFML a bundle run from inside a spec shares that scope: every spec that followed
	 * in the same suite was then recorded against the inner run and vanished from this one.
	 */
	function beforeAll() {
		timingFixtureRun(false);
		timingFixtureRun(true);
		timingFixtureFilteredRun();
		plainBddFixtureRun();
		unitStyleFixtureRun();
		isolationProblemFixtureRun();
	}

	function run() {

		g = application.wo;

		describe("Spec phase timing", () => {

			it("adds setupMs, bodyMs and teardownMs to a spec's stats", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "passes");
				expect(spec.status).toBe("Passed");
				// The fixture sleeps 30 ms in each phase.
				expect(spec.setupMs).toBeGTE(20);
				expect(spec.bodyMs).toBeGTE(20);
				expect(spec.teardownMs).toBeGTE(20);
				expect(spec.setupMs + spec.bodyMs + spec.teardownMs).toBeLTE(spec.totalDuration);
			});

			it("times a body that fails, and still runs and times its teardown", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "fails");
				expect(spec.status).toBe("Failed");
				expect(spec.failMessage).toBe("body boom");
				expect(spec.setupMs).toBeGTE(20);
				expect(spec.teardownMs).toBeGTE(20);
				// Once each for "passes", "fails" and "skips itself".
				expect(outcome.marks.timedTeardowns).toBe(3);
			});

			it("keeps a spec that calls skip() skipped, with its timing", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "skips itself");
				expect(spec.status).toBe("Skipped");
				expect(spec.failMessage).toBe("not today");
				expect(spec.setupMs).toBeGTE(20);
				expect(StructKeyExists(spec, "bodyMs")).toBeTrue();
				expect(spec.teardownMs).toBeGTE(20);
			});

			it("leaves a spec that never starts without timing keys", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "never starts");
				expect(spec.status).toBe("Skipped");
				expect(StructKeyExists(spec, "setupMs")).toBeFalse();
				expect(StructKeyExists(spec, "bodyMs")).toBeFalse();
				expect(StructKeyExists(spec, "teardownMs")).toBeFalse();
			});

			it("reports a beforeEach that throws as before, with no body or teardown time", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "does not reach its body");
				expect(spec.status).toBe("Error");
				expect(spec.failMessage).toBe("setup boom");
				expect(StructKeyExists(spec, "setupMs")).toBeTrue();
				expect(spec.bodyMs).toBe(0);
				expect(spec.teardownMs).toBe(0);
				expect(outcome.marks.bodyAfterFailedSetup).toBeFalse();
				expect(outcome.marks.teardownAfterFailedSetup).toBeFalse();
			});

			it("reports an afterEach that throws as before, with its body time", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "has a body that passes");
				expect(spec.status).toBe("Error");
				expect(spec.failMessage).toBe("teardown boom");
				expect(spec.bodyMs).toBeGTE(20);
				expect(StructKeyExists(spec, "teardownMs")).toBeTrue();
			});

			it("takes the stats reference off a spec definition once the spec is done", () => {
				// Passes, fails, skips itself, xit, a setup that throws, a teardown that throws, sql.
				// The xit spec is INCLUDED: a spec that never starts its lifecycle must not
				// keep the `$stats` reference startSpecStats() attached.
				var outcome = timingFixtureRun(false);
				expect(outcome.ended.started).toBe(7);
				expect(outcome.ended.statsLeftBehind).toBe(0);
			});

			it("takes the stats reference off a spec skipped by a testSpecs filter", () => {
				// Only "passes" runs; every other spec is skipped inside runSpec() by
				// canRunSpec() without entering the phase-timing lifecycle.
				var outcome = timingFixtureFilteredRun();
				expect(outcome.ended.started).toBe(7);
				expect(outcome.ended.statsLeftBehind).toBe(0);
			});

			it("takes the stats reference off a bundle that does not extend WheelsTest", () => {
				// PlainBddFixture extends BaseSpec only: no WheelsTest phase timing runs,
				// yet the reference must still be gone when the spec ends.
				var outcome = plainBddFixtureRun();
				expect(outcome.ended.started).toBe(2);
				expect(outcome.ended.statsLeftBehind).toBe(0);
			});

			it("takes the stats reference off an xUnit runTestMethod spec", () => {
				// UnitStyleFixture has no run(): UnitRunner -> runTestMethod(). It never
				// calls the BDD lifecycle hooks that used to be the only cleanup.
				var outcome = unitStyleFixtureRun();
				expect(outcome.ended.started).toBe(2);
				expect(outcome.ended.statsLeftBehind).toBe(0);
			});

			it("takes the stats reference off an isolation-problem error spec", () => {
				// SpecIsolationInvalidFixture has an unknown this.isolation: WheelsTest.runSpec()
				// reports the spec as an error through $reportSpecIsolationProblem() WITHOUT
				// calling super.runSpec(), so BaseSpec.runSpec()'s finally never runs.
				var outcome = isolationProblemFixtureRun();
				expect(outcome.ended.started).toBe(1);
				expect(outcome.ended.statsLeftBehind).toBe(0);
			});

			it("adds the three keys to the JSON report and changes no other key", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.report.bundleStats, "passes");
				var expected = "id,suiteID,name,displayName,status,focused,skip,labels,startTime,endTime,totalDuration,"
					& "error,failMessage,failDetail,failExtendedInfo,failStacktrace,failOrigin,debugBuffer,"
					& "setupMs,bodyMs,teardownMs";
				for (var key in spec) {
					expect(ListFindNoCase(expected, key)).toBeGT(0, "unexpected spec key #key#");
				}
				expect(StructCount(spec)).toBe(ListLen(expected));
				expect(spec.setupMs).toBeGTE(20);
				// The keys keep their case on every engine.
				expect(Find('"setupMs"', outcome.json)).toBeGT(0);
				expect(Find('"bodyMs"', outcome.json)).toBeGT(0);
				expect(Find('"teardownMs"', outcome.json)).toBeGT(0);
			});

			it("counts no SQL unless the run asks for it", () => {
				var outcome = timingFixtureRun(false);
				var spec = timingFixtureSpec(outcome.bundleStats, "sends two statements");
				expect(spec.status).toBe("Passed");
				expect(StructKeyExists(spec, "setupMs")).toBeTrue();
				expect(StructKeyExists(spec, "sqlCount")).toBeFalse();
				expect(StructKeyExists(spec, "bodySqlCount")).toBeFalse();
			});

			it("counts the model layer's statements in each phase when sqlCounts is on", () => {
				var outcome = timingFixtureRun(true);
				var spec = timingFixtureSpec(outcome.bundleStats, "sends two statements");
				expect(spec.status).toBe("Passed");
				expect(spec.setupSqlCount).toBe(1);
				expect(spec.bodySqlCount).toBe(2);
				expect(spec.teardownSqlCount).toBe(3);
				expect(spec.sqlCount).toBe(6);
				// recordQueries() inside the body still counts its own window.
				expect(outcome.marks.nestedCount).toBe(1);
				// Every phase took its recorder off the request's stack again.
				expect(outcome.recordersAfter).toBe(outcome.recordersBefore);
				expect(Find('"sqlCount"', outcome.json)).toBeGT(0);
				expect(Find('"bodySqlCount"', outcome.json)).toBeGT(0);
			});

			it("takes a spec-phase recorder that no running phase owns off the stack", () => {
				var state = {ownCount = -1};
				if (!StructKeyExists(request, "wheels")) {
					request.wheels = {};
				}
				if (!StructKeyExists(request.wheels, "$queryRecorders")) {
					request.wheels.$queryRecorders = [];
				}
				// What a spec leaves behind when it copies request.wheels in one phase and
				// puts the copy back in a later one.
				ArrayAppend(
					request.wheels.$queryRecorders,
					{id = "stale-spec-phase-recorder", dataSource = "", queries = [], specPhase = true}
				);
				var before = ArrayLen(request.wheels.$queryRecorders);
				var id = $startSpecPhaseRecorder();
				try {
					g.model("author").findOne(order = "id", reload = true);
				} finally {
					state.ownCount = ArrayLen($stopSpecPhaseRecorder(id));
					$stopQueryRecorder("stale-spec-phase-recorder");
				}
				expect(state.ownCount).toBe(1);
				expect(ArrayLen(request.wheels.$queryRecorders)).toBe(before - 1);
			});

		});

	}

	/**
	 * Runs the fixture bundle once per mode and keeps the outcome: the bundle stats, the parsed JSON
	 * report and its text, what the fixture noted in request.wheelsSpecTimingFixture, how many specs
	 * ended with the stats reference still on their definition, and the size of the request's
	 * recorder stack before and after. The counted run only runs the "sql" suite.
	 */
	private struct function timingFixtureRun(required boolean sqlCounts, array testSpecs = []) {
		var cacheKey = arguments.sqlCounts ? "counted" : (ArrayLen(arguments.testSpecs) ? "filtered" : "plain");
		if (!StructKeyExists(variables, "timingFixtureRuns")) {
			variables.timingFixtureRuns = {};
		}
		if (StructKeyExists(variables.timingFixtureRuns, cacheKey)) {
			return variables.timingFixtureRuns[cacheKey];
		}
		// The author model is loaded before anything is counted.
		application.wo.model("author").findOne(order = "id", reload = true);
		var outcome = {recordersBefore = recorderStackSize(), recordersAfter = -1};
		var hadParam = StructKeyExists(url, "sqlCounts");
		var previousParam = hadParam ? url.sqlCounts : "";
		request.wheelsSpecTimingFixture = {
			timedTeardowns = 0,
			teardownAfterFailedSetup = false,
			bodyAfterFailedSetup = false,
			nestedCount = -1
		};
		var testBox = new wheels.wheelstest.system.TestBox(
			bundles = ["wheels.tests.resources.wheelstest.SpecTimingFixture"]
		);
		var results = "";
		// The runner calls onSpecEnd with each spec definition once the spec is done.
		var ended = {started = 0, statsLeftBehind = 0};
		var onSpecEnd = function(target, testResults, suite, spec) {
			// Every spec the runner ends is checked, including skipped/filtered ones —
			// those are exactly the paths that used to keep `$stats`.
			ended.started = ended.started + 1;
			if (StructKeyExists(arguments.spec, "$stats")) {
				ended.statsLeftBehind = ended.statsLeftBehind + 1;
			}
		};
		var callbacks = {onSpecEnd = onSpecEnd};
		url.sqlCounts = arguments.sqlCounts;
		try {
			if (arguments.sqlCounts) {
				results = testBox.runRaw(testSuites = ["sql"], callbacks = callbacks);
			} else if (ArrayLen(arguments.testSpecs)) {
				results = testBox.runRaw(testSpecs = arguments.testSpecs, callbacks = callbacks);
			} else {
				results = testBox.runRaw(callbacks = callbacks);
			}
		} finally {
			if (hadParam) {
				url.sqlCounts = previousParam;
			} else {
				StructDelete(url, "sqlCounts");
			}
		}
		outcome.recordersAfter = recorderStackSize();
		outcome.marks = request.wheelsSpecTimingFixture;
		outcome.ended = ended;
		outcome.bundleStats = results.getBundleStats();
		var reporter = new wheels.wheelstest.system.reports.JSONReporter();
		outcome.json = reporter.runReport(results = results, testbox = testBox, justReturn = true);
		outcome.report = DeserializeJSON(outcome.json);
		variables.timingFixtureRuns[cacheKey] = outcome;
		return outcome;
	}

	private struct function timingFixtureFilteredRun() {
		return timingFixtureRun(sqlCounts = false, testSpecs = ["passes"]);
	}

	/**
	 * Runs a fixture bundle through a TestBox of its own and reports how many specs ended with
	 * the `$stats` reference still on their definition. Cached per bundle; called from beforeAll().
	 */
	private struct function fixtureBundleRun(required string bundlePath) {
		if (!StructKeyExists(variables, "fixtureBundleRuns")) {
			variables.fixtureBundleRuns = {};
		}
		if (StructKeyExists(variables.fixtureBundleRuns, arguments.bundlePath)) {
			return variables.fixtureBundleRuns[arguments.bundlePath];
		}
		var ended = {started = 0, statsLeftBehind = 0};
		var onSpecEnd = function(target, testResults, suite, spec) {
			ended.started = ended.started + 1;
			if (StructKeyExists(arguments.spec, "$stats")) {
				ended.statsLeftBehind = ended.statsLeftBehind + 1;
			}
		};
		var testBox = new wheels.wheelstest.system.TestBox(bundles = [arguments.bundlePath]);
		testBox.runRaw(callbacks = {onSpecEnd = onSpecEnd});
		variables.fixtureBundleRuns[arguments.bundlePath] = {ended = ended};
		return variables.fixtureBundleRuns[arguments.bundlePath];
	}

	private struct function plainBddFixtureRun() {
		return fixtureBundleRun("wheels.tests.resources.wheelstest.PlainBddFixture");
	}

	private struct function unitStyleFixtureRun() {
		return fixtureBundleRun("wheels.tests.resources.wheelstest.UnitStyleFixture");
	}

	private struct function isolationProblemFixtureRun() {
		return fixtureBundleRun("wheels.tests.resources.wheelstest.SpecIsolationInvalidFixture");
	}

	/**
	 * The stats of the fixture spec called `name`, from a run's bundle stats or its JSON report.
	 */
	private struct function timingFixtureSpec(required array bundleStats, required string name) {
		for (var bundle in arguments.bundleStats) {
			for (var suite in bundle.suiteStats) {
				for (var spec in suite.specStats) {
					if (Compare(spec.name, arguments.name) == 0) {
						return spec;
					}
				}
			}
		}
		Throw(type = "Wheels.SpecTimingFixture", message = "The fixture run has no spec named '#arguments.name#'.");
	}

	private numeric function recorderStackSize() {
		if (!StructKeyExists(request, "wheels") || !StructKeyExists(request.wheels, "$queryRecorders")) {
			return 0;
		}
		return ArrayLen(request.wheels.$queryRecorders);
	}

}
