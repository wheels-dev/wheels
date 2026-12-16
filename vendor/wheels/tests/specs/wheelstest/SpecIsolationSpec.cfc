/**
 * Per-spec transaction isolation: a bundle that sets `this.isolation = "transaction"` runs
 * each spec, with its beforeEach and afterEach, in a database transaction that is rolled
 * back when the spec ends (WheelsTest.runSpec()).
 *
 * This bundle does not use isolation itself. It runs fixture bundles from
 * tests/resources/wheelstest/ through the engine and then looks, from outside their
 * transactions, at what they left in the tags table. The afterEach below is a safety net:
 * when isolation works there is nothing for it to delete.
 *
 * Each spec that runs a fixture bundle sits in a describe of its own. The engine keeps the
 * suite it is running in the `thread` scope, and on RustCFML a bundle run from inside a spec
 * shares that scope: the specs that followed in the same suite were then recorded against the
 * inner run and vanished from this one. A suite re-reads its own state when it starts, so one
 * inner run per suite is safe on every engine.
 */
component extends="wheels.WheelsTest" {

	function run() {

		g = application.wo;

		describe("Per-spec transaction isolation", () => {

			afterEach(() => {
				g.model("tag").$clearCallbacks(type = "afterCommit");
				g.model("tag").$clearCallbacks(type = "afterRollback");
				g.model("tag").deleteAll(
					where = "name LIKE 'iso-%' OR name LIKE 'sp-unit%' OR name = 'txncb-beforethrow'",
					instantiate = false,
					callbacks = false,
					transaction = "commit"
				);
			});

			describe("A bundle that does not set this.isolation", () => {

				it("commits its writes as before", () => {
					expect($specIsolation()).toBe("none");
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationOffFixture"]
					);
					var results = testBox.runRaw();
					expect(results.getTotalPass()).toBe(1);
					expect(results.getTotalFail() + results.getTotalError()).toBe(0);
					expect(g.model("tag").count(where = "name = 'iso-off'", reload = true)).toBe(
						1,
						"a bundle that does not set this.isolation still commits its writes"
					);
				});

			});

			describe("A bundle with this.isolation = transaction", () => {

				it("has every row its specs write rolled back", () => {
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationFixture"]
					);
					var results = testBox.runRaw();

					// Every fixture spec passes except the two that fail on purpose. A wrong status is
					// reported with the fixture spec's own message, so a failure here names its cause.
					var expected = {};
					expected["fails after writing"] = "Failed";
					expected["errors after writing"] = "Error";
					var unexpected = [];
					var bundleStats = results.getBundleStats();
					for (var suiteStat in bundleStats[1].suiteStats) {
						for (var specStat in suiteStat.specStats) {
							var want = StructKeyExists(expected, specStat.name) ? expected[specStat.name] : "Passed";
							if (specStat.status != want) {
								ArrayAppend(unexpected, specStat.name & ": " & specStat.status & " (" & specStat.failMessage & ")");
							}
						}
					}
					expect(ArrayToList(unexpected, " | ")).toBe("");
					expect(results.getTotalSpecs()).toBe(10);
					expect(results.getTotalFail()).toBe(1);
					expect(results.getTotalError()).toBe(1);

					expect(
						g.model("tag").count(
							where = "name LIKE 'iso-%' OR name LIKE 'sp-unit%' OR name = 'txncb-beforethrow'",
							reload = true
						)
					).toBe(0, "rows written by passing, failing and erroring specs are all rolled back");
				});

			});

			describe("After an isolated bundle has run", () => {

				it("leaves no transaction open", () => {
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationFixture"]
					);
					testBox.runRaw();
					expect($specTransactionOpen()).toBeFalse();
					// A write made now is an ordinary committed write again.
					g.model("tag").create(name = "iso-after-run", transaction = "commit");
					expect(g.model("tag").count(where = "name = 'iso-after-run'", reload = true)).toBe(1);
				});

			});

			describe("A bundle with an unknown this.isolation", () => {

				it("is reported as an error on each spec, and none of it runs", () => {
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationInvalidFixture"]
					);
					var results = testBox.runRaw();
					expect(results.getTotalError()).toBe(1);
					expect(results.getTotalPass()).toBe(0);
					var bundleStats = results.getBundleStats();
					var specStat = bundleStats[1].suiteStats[1].specStats[1];
					expect(specStat.status).toBe("Error");
					expect(specStat.failMessage).toInclude("transactional");
					expect(specStat.failMessage).toInclude("supported values");
					expect(g.model("tag").count(where = "name LIKE 'iso-invalid%'", reload = true)).toBe(
						0,
						"neither beforeEach nor the spec body may run"
					);
				});

			});

			describe("An asyncAll suite", () => {

				it("cannot be combined with isolation", () => {
					expect($specIsolationProblem(mode = "transaction", suite = {asyncAll = true})).toInclude("asyncAll");
					expect($specIsolationProblem(mode = "transaction", suite = {asyncAll = false})).toBe("");
					expect($specIsolationProblem(mode = "savepoint", suite = {asyncAll = false})).toInclude("supported values");
				});

			});

			// What a raw transaction block in the code under test does to the spec's transaction is
			// decided by the engine, not by Wheels. The next two suites pin what each engine does, so
			// a change in an engine is noticed here and the guide can say which engines are affected.
			describe("A nested raw transaction block in the code under test", () => {

				it("is rolled back with the spec", () => {
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationNestedFixture"]
					);
					var results = testBox.runRaw();
					expect(results.getTotalFail() + results.getTotalError()).toBe(0);
					expect(g.model("tag").count(where = "name = 'iso-nested'", reload = true)).toBe(
						0,
						"a nested block that ends without an explicit commit joins the spec's transaction"
					);
				});

			});

			describe("An explicit commit in the code under test", () => {

				it("escapes the spec's rollback only where the engine commits the outer transaction", () => {
					var testBox = new wheels.wheelstest.system.TestBox(
						bundles = ["wheels.tests.resources.wheelstest.SpecIsolationNestedFixture"]
					);
					testBox.runRaw();
					// Lucee and RustCFML act on `transaction action="commit"` inside a nested block at
					// once: the spec's transaction is committed up to that point, and those rows are
					// out of the rollback's reach. That is the documented limit of the tier there.
					// BoxLang and Adobe ColdFusion keep a nested block's commit inside the outer
					// transaction, so the rows still roll back with the spec. BoxLang also has a
					// `lucee` key in its server scope, hence the second test.
					var commitsOuter = StructKeyExists(server, "lucee") && !StructKeyExists(server, "boxlang");
					expect(g.model("tag").count(where = "name = 'iso-committed'", reload = true)).toBe(
						commitsOuter ? 1 : 0,
						"rows written before an explicit commit: committed for real on Lucee and RustCFML, rolled back elsewhere"
					);
					expect(g.model("tag").count(where = "name = 'iso-after-commit'", reload = true)).toBe(
						0,
						"rows written after the explicit commit are rolled back with the spec on every engine"
					);
				});

			});

		});

	}

}
