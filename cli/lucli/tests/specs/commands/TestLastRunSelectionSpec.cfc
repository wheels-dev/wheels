/**
 * `wheels test --failed`, `--failed-first` and `--write-shard-weights`.
 *
 * The three options read tests/.wheelstest/last-run.json, which every run
 * that returned a report writes (services/TestRunHistory.cfc, covered by
 * TestRunHistorySpec). These specs pin the command layer: option parsing and
 * validation, what `--failed` does with no record or no recorded failure (it
 * must never fall back to the full suite), and the accounting that keeps a
 * partial run from being reported as specs that failed to load. No server:
 * every path here returns or throws before the runner is contacted.
 */
component extends="wheels.wheelstest.system.BaseSpec" {

	variables.RAN_AT = "2026-12-01T10:00:00Z";

	function beforeAll() {
		variables.probe = new cli.lucli.tests._fixtures.commands.ModuleArgvProbe(
			cwd = expandPath("/")
		);
	}

	/** A throwaway project whose vendored framework supports bundle selection. */
	private string function makeProject(boolean bundleSelection = true) {
		var root = getTempDirectory() & "wheels-cli-last-run-" & createUUID();
		for (var dir in ["/config", "/tests/specs/models", "/tests/specs/controllers", "/vendor/wheels/wheelstest", "/vendor/wheels/tests/specs/internal"]) {
			directoryCreate(root & dir, true, true);
		}
		fileWrite(root & "/config/settings.cfm", "<cfscript>" & chr(10) & "</cfscript>" & chr(10));
		for (var spec in [
			"/tests/specs/models/ASpec.cfc",
			"/tests/specs/models/BSpec.cfc",
			"/tests/specs/controllers/CSpec.cfc",
			"/vendor/wheels/tests/specs/internal/CoreSpec.cfc"
		]) {
			fileWrite(root & spec, "component {}" & chr(10));
		}
		if (arguments.bundleSelection) {
			fileWrite(root & "/vendor/wheels/wheelstest/BundleSelection.cfc", "component {}" & chr(10));
		}
		return root;
	}

	/** Record one run: each entry is {path, failures}. */
	private void function recordRun(required string root, required array bundles) {
		var stats = [];
		for (var bundle in arguments.bundles) {
			arrayAppend(stats, {
				"name" = bundle.path,
				"path" = bundle.path,
				"totalPass" = 1,
				"totalFail" = bundle.failures,
				"totalError" = 0,
				"totalDuration" = 2000,
				"globalException" = ""
			});
		}
		var history = new cli.lucli.services.TestRunHistory(projectRoot = arguments.root);
		history.record({"totalPass" = 1, "bundleStats" = stats}, "", variables.RAN_AT);
	}

	function run() {

		describe("parseTestArgs — last-run options", () => {

			it("defaults the last-run options off", () => {
				var o = probe.$parseTestArgs({});
				expect(o.failedMode).toBe("");
				expect(o.writeShardWeights).toBeFalse();
			});

			it("parses --failed and --failed-first", () => {
				expect(probe.$parseTestArgs({failed: true}).failedMode).toBe("only");
				expect(probe.$parseTestArgs({"failed-first": true}).failedMode).toBe("first");
				expect(probe.$parseTestArgs({failed: "true"}).failedMode).toBe("only");
			});

			it("keeps a filter next to --failed and --failed-first", () => {
				var o = probe.$parseTestArgs({failed: true, filter: "models"});
				expect(o.failedMode).toBe("only");
				expect(o.filter).toBe("models");
				expect(probe.$parseTestArgs({"failed-first": true, arg1: "models"}).filter).toBe("models");
			});

			it("rejects --failed together with --failed-first", () => {
				expect(function() {
					probe.$parseTestArgs({failed: true, "failed-first": true});
				}).toThrow("Wheels.InvalidArguments");
			});

			it("rejects --failed with more than one shard, but allows --failed-first with shards", () => {
				expect(function() {
					probe.$parseTestArgs({failed: true, shards: "2", shard: "1"});
				}).toThrow("Wheels.InvalidArguments");
				expect(probe.$parseTestArgs({failed: true, shards: "1"}).failedMode).toBe("only");
				var o = probe.$parseTestArgs({"failed-first": true, shards: "2", shard: "2"});
				expect(o.failedMode).toBe("first");
				expect(o.shardCount).toBe(2);
			});

			it("parses --write-shard-weights on its own", () => {
				var o = probe.$parseTestArgs({"write-shard-weights": true});
				expect(o.writeShardWeights).toBeTrue();
				expect(o.failedMode).toBe("");
				// --core only says which suite a run would use; it shapes no run here.
				expect(probe.$parseTestArgs({"write-shard-weights": true, core: true}).writeShardWeights).toBeTrue();
			});

			it("rejects --write-shard-weights with any option that shapes a run", () => {
				expect(function() {
					probe.$parseTestArgs({"write-shard-weights": true, failed: true});
				}).toThrow("Wheels.InvalidArguments");
				expect(function() {
					probe.$parseTestArgs({"write-shard-weights": true, "failed-first": true});
				}).toThrow("Wheels.InvalidArguments");
				expect(function() {
					probe.$parseTestArgs({"write-shard-weights": true, shards: "2"});
				}).toThrow("Wheels.InvalidArguments");
				expect(function() {
					probe.$parseTestArgs({"write-shard-weights": true, filter: "models"});
				}).toThrow("Wheels.InvalidArguments");
				expect(function() {
					probe.$parseTestArgs({"write-shard-weights": true, arg1: "models"});
				}).toThrow("Wheels.InvalidArguments");
			});

			it("advertises the three options in the MCP test tool schema", () => {
				var properties = probe.mcpToolSpecs().test.properties;
				for (var optionName in ["failed", "failed-first", "write-shard-weights"]) {
					expect(properties).toHaveKey(optionName);
					expect(properties[optionName].type).toBe("boolean");
				}
			});

			it("lists the three options in wheels test --help", () => {
				var help = probe.showHelp("test");
				expect(help).toInclude("--failed");
				expect(help).toInclude("--failed-first");
				expect(help).toInclude("--write-shard-weights");
			});

		});

		describe("wheels test with a recorded run", () => {

			beforeEach(() => {
				variables.projectRoot = makeProject();
				variables.mod = new cli.lucli.tests._fixtures.commands.ModuleOutputCapture(cwd = variables.projectRoot);
			});

			afterEach(() => {
				if (len(variables.projectRoot) > 10 && directoryExists(variables.projectRoot)) {
					directoryDelete(variables.projectRoot, true);
				}
			});

			describe("$resolveTestBundleSelection", () => {

				it("selects nothing when neither option is used", () => {
					var selection = mod.$resolveTestBundleSelection();
					expect(arrayLen(selection.only)).toBe(0);
					expect(arrayLen(selection.first)).toBe(0);
					expect(selection.stop).toBeFalse();
					expect(selection.notice).toBe("");
				});

				it("--failed without a recorded run throws instead of running anything", () => {
					var state = {type = "", message = ""};
					try {
						mod.$resolveTestBundleSelection("only");
					} catch (any e) {
						state.type = e.type;
						state.message = e.message;
					}
					expect(state.type).toBe("Wheels.NoTestHistory");
					expect(state.message).toInclude("tests/.wheelstest/last-run.json");
					expect(state.message).toInclude("Nothing was run");
				});

				it("--failed with an unreadable record throws too", () => {
					directoryCreate(variables.projectRoot & "/tests/.wheelstest", true, true);
					fileWrite(variables.projectRoot & "/tests/.wheelstest/last-run.json", "{ this is not json");
					expect(function() {
						mod.$resolveTestBundleSelection("only");
					}).toThrow("Wheels.NoTestHistory");
				});

				it("--failed with no recorded failure stops, and says so", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.ASpec", failures = 0},
						{path = "tests.specs.models.BSpec", failures = 0}
					]);
					var selection = mod.$resolveTestBundleSelection("only");
					expect(selection.stop).toBeTrue();
					expect(arrayLen(selection.only)).toBe(0);
					expect(selection.notice).toInclude("No failed bundles are recorded for tests.specs");
					expect(selection.notice).toInclude("last recorded run: 20");
					expect(selection.notice).toInclude("no specs were run");
				});

				it("--failed returns the failed bundles of the app suite, sorted", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.BSpec", failures = 1},
						{path = "tests.specs.models.ASpec", failures = 2},
						{path = "tests.specs.controllers.CSpec", failures = 0},
						{path = "wheels.tests.specs.internal.CoreSpec", failures = 1}
					]);
					var selection = mod.$resolveTestBundleSelection("only");
					expect(selection.stop).toBeFalse();
					expect(arrayToList(selection.only)).toBe("tests.specs.models.ASpec,tests.specs.models.BSpec");
					expect(arrayLen(selection.first)).toBe(0);
				});

				it("--failed limits the failures to the filter, and stops when the scope has none", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.ASpec", failures = 1},
						{path = "tests.specs.controllers.CSpec", failures = 0}
					]);
					expect(arrayToList(mod.$resolveTestBundleSelection("only", "tests.specs.models").only)).toBe("tests.specs.models.ASpec");
					var none = mod.$resolveTestBundleSelection("only", "tests.specs.controllers");
					expect(none.stop).toBeTrue();
					expect(none.notice).toInclude("tests.specs.controllers");
				});

				it("--failed --core reads the framework suite's failures", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.ASpec", failures = 1},
						{path = "wheels.tests.specs.internal.CoreSpec", failures = 1}
					]);
					var selection = mod.$resolveTestBundleSelection("only", "", true);
					expect(arrayToList(selection.only)).toBe("wheels.tests.specs.internal.CoreSpec");
				});

				it("--failed-first puts the failures first and never stops the run", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.ASpec", failures = 1},
						{path = "tests.specs.models.BSpec", failures = 0}
					]);
					var selection = mod.$resolveTestBundleSelection("first");
					expect(selection.stop).toBeFalse();
					expect(arrayToList(selection.first)).toBe("tests.specs.models.ASpec");
					expect(arrayLen(selection.only)).toBe(0);
					expect(selection.notice).toBe("");
				});

				it("--failed-first runs in the normal order when there is no record or no failure", () => {
					var noRecord = mod.$resolveTestBundleSelection("first");
					expect(noRecord.stop).toBeFalse();
					expect(arrayLen(noRecord.first)).toBe(0);
					expect(noRecord.notice).toInclude("normal order");

					recordRun(variables.projectRoot, [{path = "tests.specs.models.ASpec", failures = 0}]);
					var noFailure = mod.$resolveTestBundleSelection("first");
					expect(noFailure.stop).toBeFalse();
					expect(arrayLen(noFailure.first)).toBe(0);
					expect(noFailure.notice).toInclude("normal order");
				});

				it("refuses --failed when the project's framework has no bundle selection", () => {
					var oldRoot = makeProject(bundleSelection = false);
					try {
						recordRun(oldRoot, [{path = "tests.specs.models.ASpec", failures = 1}]);
						var oldMod = new cli.lucli.Module(cwd = oldRoot);
						expect(function() {
							oldMod.$resolveTestBundleSelection("only");
						}).toThrow("Wheels.TestSelectionUnsupported");
						var ordered = oldMod.$resolveTestBundleSelection("first");
						expect(arrayLen(ordered.first)).toBe(0);
						expect(ordered.notice).toInclude("normal order");
					} finally {
						directoryDelete(oldRoot, true);
					}
				});

			});

			describe("test()", () => {

				it("--failed without a recorded run fails before a server is needed", () => {
					var state = {type = ""};
					try {
						mod.test(argumentCollection = {failed: true});
					} catch (any e) {
						state.type = e.type;
					}
					expect(state.type).toBe("Wheels.NoTestHistory");
				});

				it("--failed with no recorded failure prints the notice and returns", () => {
					recordRun(variables.projectRoot, [{path = "tests.specs.models.ASpec", failures = 0}]);
					expect(mod.test(argumentCollection = {failed: true})).toBe("");
					expect(mod.capturedOutput()).toInclude("No failed bundles are recorded for tests.specs");
				});

				it("--write-shard-weights without a recorded run throws", () => {
					var state = {type = "", message = ""};
					try {
						mod.test(argumentCollection = {"write-shard-weights": true});
					} catch (any e) {
						state.type = e.type;
						state.message = e.message;
					}
					expect(state.type).toBe("Wheels.NoTestHistory");
					expect(state.message).toInclude("Run wheels test first");
					expect(fileExists(variables.projectRoot & "/tests/shard-weights.json")).toBeFalse();
				});

				it("--write-shard-weights writes the weights file and runs nothing", () => {
					recordRun(variables.projectRoot, [
						{path = "tests.specs.models.ASpec", failures = 0},
						{path = "tests.specs.models.BSpec", failures = 1}
					]);
					expect(mod.test(argumentCollection = {"write-shard-weights": true})).toBe("");
					var weights = deserializeJSON(fileRead(variables.projectRoot & "/tests/shard-weights.json"));
					expect(structCount(weights)).toBe(2);
					expect(weights["tests.specs.models.ASpec"]).toBe(2);
					expect(weights["tests.specs.models.BSpec"]).toBe(2);
					expect(mod.capturedOutput()).toInclude("Wrote tests/shard-weights.json: 2 bundle weight(s)");
					expect(mod.capturedOutput()).toInclude("No specs were run");
				});

			});

		});

		describe("partial-run accounting", () => {

			it("counts the bundles a shard or a --failed run left out on purpose", () => {
				expect(probe.$unselectedBundleCount({bundlesDiscovered: 40, bundlesSelected: 3})).toBe(37);
				expect(probe.$unselectedBundleCount({bundlesDiscovered: 40, bundlesSelected: 40})).toBe(0);
			});

			it("counts nothing when the payload lacks either count", () => {
				expect(probe.$unselectedBundleCount({bundlesDiscovered: 40})).toBe(0);
				expect(probe.$unselectedBundleCount({bundlesSelected: 3})).toBe(0);
				expect(probe.$unselectedBundleCount({bundlesDiscovered: "many", bundlesSelected: 3})).toBe(0);
				expect(probe.$unselectedBundleCount({bundlesDiscovered: 3, bundlesSelected: 40})).toBe(0);
				expect(probe.$unselectedBundleCount("not a struct")).toBe(0);
			});

			it("notices a runner that ignored --failed and ran more bundles than requested", () => {
				var result = {bundleStats: [{name: "a.b.ASpec"}, {name: "a.b.BSpec"}, {name: "a.b.CSpec"}]};
				expect(probe.$testSelectionIgnored(result, ["a.b.ASpec"])).toBeTrue();
				expect(probe.$testSelectionIgnored(result, ["a.b.ASpec", "a.b.BSpec", "a.b.CSpec"])).toBeFalse();
				// Not a --failed run, or not a report: nothing to notice.
				expect(probe.$testSelectionIgnored(result, [])).toBeFalse();
				expect(probe.$testSelectionIgnored({success: false, error: "Invalid bundle selection"}, ["a.b.ASpec"])).toBeFalse();
			});

		});

	}

}
