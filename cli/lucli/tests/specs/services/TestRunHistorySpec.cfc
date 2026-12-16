/**
 * `wheels test` last-run memory (services/TestRunHistory.cfc).
 *
 * The CLI records each bundle's outcome in tests/.wheelstest/last-run.json
 * after a run, and `--failed`, `--failed-first` and `--write-shard-weights`
 * read it back. These specs pin the file's merge behaviour (a filtered or
 * sharded run must never erase the bundles it did not run), the best-effort
 * write, and the two files handed to the test runner: the bundle selection
 * (checked against wheels.wheelstest.BundleSelection) and the shard weights
 * (checked against wheels.wheelstest.ShardRequest). No server involved.
 */
component extends="wheels.wheelstest.system.BaseSpec" {

	variables.APP_PATTERN = "^tests(\.[a-zA-Z0-9_]+)*$";
	variables.FIRST_RUN = "2026-12-01T10:00:00Z";
	variables.SECOND_RUN = "2026-12-02T11:30:00Z";

	/** A throwaway project with three app specs and one framework spec on disk. */
	private string function makeProject() {
		var root = getTempDirectory() & "wheels-cli-test-history-" & createUUID();
		for (var dir in ["/tests/specs/models", "/tests/specs/controllers", "/vendor/wheels/tests/specs/internal"]) {
			directoryCreate(root & dir, true, true);
		}
		for (var spec in [
			"/tests/specs/models/ASpec.cfc",
			"/tests/specs/models/BSpec.cfc",
			"/tests/specs/controllers/CSpec.cfc",
			"/vendor/wheels/tests/specs/internal/CoreSpec.cfc"
		]) {
			fileWrite(root & spec, "component {}" & chr(10));
		}
		return root;
	}

	/** One `bundleStats` entry of a runner report. */
	private struct function bundleStat(
		required string path,
		numeric failures = 0,
		numeric errors = 0,
		numeric ms = 1000,
		string displayName = ""
	) {
		return {
			"name" = len(arguments.displayName) ? arguments.displayName : arguments.path,
			"path" = arguments.path,
			"totalPass" = 1,
			"totalFail" = arguments.failures,
			"totalError" = arguments.errors,
			"totalDuration" = arguments.ms,
			"globalException" = ""
		};
	}

	private struct function report(required array bundleStats) {
		return {"totalPass" = 1, "totalFail" = 0, "totalError" = 0, "bundleStats" = arguments.bundleStats};
	}

	function run() {

		describe("TestRunHistory", () => {

			beforeEach(() => {
				variables.projectRoot = makeProject();
				variables.history = new cli.lucli.services.TestRunHistory(projectRoot = variables.projectRoot);
			});

			afterEach(() => {
				if (len(variables.projectRoot) > 10 && directoryExists(variables.projectRoot)) {
					directoryDelete(variables.projectRoot, true);
				}
			});

			describe("bundlesFromResult()", () => {

				it("records status, duration in seconds and the run's timestamp per bundle", () => {
					var withException = bundleStat(path = "tests.specs.models.DSpec");
					withException["globalException"] = {"type" = "Application", "message" = "boom"};
					var bundles = history.bundlesFromResult(
						report([
							bundleStat(path = "tests.specs.models.ASpec", ms = 1500),
							bundleStat(path = "tests.specs.models.BSpec", failures = 2, ms = 250),
							bundleStat(path = "tests.specs.controllers.CSpec", failures = 1, errors = 1),
							withException
						]),
						variables.FIRST_RUN
					);
					expect(structCount(bundles)).toBe(4);
					expect(bundles["tests.specs.models.ASpec"].status).toBe("passed");
					expect(bundles["tests.specs.models.ASpec"].duration).toBe(1.5);
					expect(bundles["tests.specs.models.ASpec"].ranAt).toBe(variables.FIRST_RUN);
					expect(bundles["tests.specs.models.BSpec"].status).toBe("failed");
					expect(bundles["tests.specs.models.BSpec"].duration).toBe(0.25);
					expect(bundles["tests.specs.controllers.CSpec"].status).toBe("errored");
					expect(bundles["tests.specs.models.DSpec"].status).toBe("errored");
				});

				it("keys a bundle by its dotted path, not by a displayName", () => {
					var bundles = history.bundlesFromResult(
						report([bundleStat(path = "tests.specs.models.ASpec", displayName = "Users: the model")])
					);
					expect(structKeyExists(bundles, "tests.specs.models.ASpec")).toBeTrue();
					expect(structCount(bundles)).toBe(1);
				});

				it("falls back to the name when the report carries no path", () => {
					var stat = bundleStat(path = "tests.specs.models.ASpec");
					structDelete(stat, "path");
					var bundles = history.bundlesFromResult(report([stat]));
					expect(structKeyExists(bundles, "tests.specs.models.ASpec")).toBeTrue();
				});

				it("skips a bundle it cannot name and yields nothing for a non-report", () => {
					var unnamed = bundleStat(path = "not a component path", displayName = "Also not one");
					expect(structCount(history.bundlesFromResult(report([unnamed])))).toBe(0);
					expect(structCount(history.bundlesFromResult({"success" = false, "error" = "tests/populate.cfm failed"}))).toBe(0);
					expect(structCount(history.bundlesFromResult("not even a struct"))).toBe(0);
				});

			});

			describe("merge()", () => {

				it("updates the bundles that ran and keeps the ones that did not", () => {
					var existing = {
						"tests.specs.models.ASpec" = {"status" = "failed", "duration" = 1, "ranAt" = variables.FIRST_RUN},
						"tests.specs.models.BSpec" = {"status" = "passed", "duration" = 2, "ranAt" = variables.FIRST_RUN}
					};
					var ran = {
						"tests.specs.models.ASpec" = {"status" = "passed", "duration" = 3, "ranAt" = variables.SECOND_RUN}
					};
					var merged = history.merge(existing, ran);
					expect(structCount(merged.bundles)).toBe(2);
					expect(merged.bundles["tests.specs.models.ASpec"].status).toBe("passed");
					expect(merged.bundles["tests.specs.models.ASpec"].ranAt).toBe(variables.SECOND_RUN);
					expect(merged.bundles["tests.specs.models.BSpec"].status).toBe("passed");
					expect(merged.bundles["tests.specs.models.BSpec"].ranAt).toBe(variables.FIRST_RUN);
					expect(merged.forgotten).toBe(0);
				});

				it("drops the bundles the runner reported as not found", () => {
					var existing = {
						"tests.specs.models.ASpec" = {"status" = "failed", "duration" = 1, "ranAt" = variables.FIRST_RUN},
						"tests.specs.gone.OldSpec" = {"status" = "failed", "duration" = 1, "ranAt" = variables.FIRST_RUN}
					};
					var merged = history.merge(existing, {}, ["tests.specs.gone.OldSpec"]);
					expect(structCount(merged.bundles)).toBe(1);
					expect(structKeyExists(merged.bundles, "tests.specs.models.ASpec")).toBeTrue();
					expect(merged.forgotten).toBe(1);
				});

				it("prunes only bundles under the scope that did not run and whose spec file is gone", () => {
					var entry = {"status" = "passed", "duration" = 1, "ranAt" = variables.FIRST_RUN};
					var existing = {
						"tests.specs.models.ASpec" = entry,
						"tests.specs.models.DeletedSpec" = entry,
						"tests.specs.controllers.DeletedSpec" = entry,
						"wheels.tests.specs.internal.CoreSpec" = entry,
						"wheels.tests.specs.internal.DeletedSpec" = entry
					};
					var ran = {
						"tests.specs.models.BSpec" = {"status" = "passed", "duration" = 1, "ranAt" = variables.SECOND_RUN}
					};
					var merged = history.merge(existing, ran, [], "tests.specs.models");
					// ASpec did not run but still exists: kept. models.DeletedSpec is
					// in scope and gone: dropped. Everything outside the scope stays.
					expect(structKeyExists(merged.bundles, "tests.specs.models.ASpec")).toBeTrue();
					expect(structKeyExists(merged.bundles, "tests.specs.models.BSpec")).toBeTrue();
					expect(structKeyExists(merged.bundles, "tests.specs.models.DeletedSpec")).toBeFalse();
					expect(structKeyExists(merged.bundles, "tests.specs.controllers.DeletedSpec")).toBeTrue();
					expect(structKeyExists(merged.bundles, "wheels.tests.specs.internal.DeletedSpec")).toBeTrue();
					expect(merged.forgotten).toBe(1);

					var core = history.merge(existing, {}, [], "wheels.tests.specs");
					expect(structKeyExists(core.bundles, "wheels.tests.specs.internal.CoreSpec")).toBeTrue();
					expect(structKeyExists(core.bundles, "wheels.tests.specs.internal.DeletedSpec")).toBeFalse();
				});

			});

			describe("record() and read()", () => {

				it("reports a missing file as not existing", () => {
					var state = history.read();
					expect(state.exists).toBeFalse();
					expect(state.valid).toBeFalse();
					expect(structCount(state.bundles)).toBe(0);
				});

				it("writes the per-bundle results to tests/.wheelstest/last-run.json", () => {
					var outcome = history.record(
						report([
							bundleStat(path = "tests.specs.models.ASpec", failures = 1, ms = 1500),
							bundleStat(path = "tests.specs.models.BSpec", ms = 500)
						]),
						"tests.specs",
						variables.FIRST_RUN
					);
					expect(outcome.written).toBeTrue();
					expect(outcome.recorded).toBe(2);
					expect(outcome.warning).toBe("");
					expect(fileExists(variables.projectRoot & "/tests/.wheelstest/last-run.json")).toBeTrue();

					var raw = deserializeJSON(fileRead(variables.projectRoot & "/tests/.wheelstest/last-run.json"));
					expect(raw.version).toBe(1);
					expect(raw.bundles["tests.specs.models.ASpec"].status).toBe("failed");

					var state = history.read();
					expect(state.exists).toBeTrue();
					expect(state.valid).toBeTrue();
					expect(structCount(state.bundles)).toBe(2);
					expect(state.bundles["tests.specs.models.ASpec"].duration).toBe(1.5);
					expect(state.bundles["tests.specs.models.BSpec"].status).toBe("passed");
				});

				it("merges a filtered run into the file instead of replacing it", () => {
					history.record(
						report([
							bundleStat(path = "tests.specs.models.ASpec", failures = 1),
							bundleStat(path = "tests.specs.models.BSpec"),
							bundleStat(path = "tests.specs.controllers.CSpec", errors = 1)
						]),
						"tests.specs",
						variables.FIRST_RUN
					);
					// A later run of one directory: only its bundle is updated.
					history.record(
						report([bundleStat(path = "tests.specs.controllers.CSpec")]),
						"tests.specs.controllers",
						variables.SECOND_RUN
					);
					var bundles = history.read().bundles;
					expect(structCount(bundles)).toBe(3);
					expect(bundles["tests.specs.controllers.CSpec"].status).toBe("passed");
					expect(bundles["tests.specs.controllers.CSpec"].ranAt).toBe(variables.SECOND_RUN);
					expect(bundles["tests.specs.models.ASpec"].status).toBe("failed");
					expect(bundles["tests.specs.models.ASpec"].ranAt).toBe(variables.FIRST_RUN);
					expect(bundles["tests.specs.models.BSpec"].status).toBe("passed");
				});

				it("keeps the rest of the suite when a shard or a --failed rerun passes no prune scope", () => {
					history.record(
						report([
							bundleStat(path = "tests.specs.models.ASpec", failures = 1),
							bundleStat(path = "tests.specs.models.NeverOnDiskSpec", failures = 1)
						]),
						"",
						variables.FIRST_RUN
					);
					history.record(report([bundleStat(path = "tests.specs.models.ASpec")]), "", variables.SECOND_RUN);
					var bundles = history.read().bundles;
					expect(bundles["tests.specs.models.ASpec"].status).toBe("passed");
					expect(bundles["tests.specs.models.NeverOnDiskSpec"].status).toBe("failed");
				});

				it("keeps app and framework bundles side by side", () => {
					history.record(report([bundleStat(path = "tests.specs.models.ASpec")]), "tests.specs", variables.FIRST_RUN);
					history.record(
						report([bundleStat(path = "wheels.tests.specs.internal.CoreSpec", failures = 1)]),
						"wheels.tests.specs",
						variables.SECOND_RUN
					);
					var bundles = history.read().bundles;
					expect(structCount(bundles)).toBe(2);
					expect(bundles["tests.specs.models.ASpec"].status).toBe("passed");
					expect(bundles["wheels.tests.specs.internal.CoreSpec"].status).toBe("failed");
				});

				it("forgets a bundle the runner reported as not found, also from a refused selection", () => {
					history.record(
						report([
							bundleStat(path = "tests.specs.models.ASpec", failures = 1),
							bundleStat(path = "tests.specs.models.BSpec", failures = 1)
						]),
						"",
						variables.FIRST_RUN
					);
					// A report that carries bundlesNotFound next to its results.
					var partial = report([bundleStat(path = "tests.specs.models.ASpec")]);
					partial["bundlesNotFound"] = ["tests.specs.models.BSpec"];
					var outcome = history.record(partial, "", variables.SECOND_RUN);
					expect(outcome.forgotten).toBe(1);
					expect(structKeyExists(history.read().bundles, "tests.specs.models.BSpec")).toBeFalse();

					// The runner's 400 envelope when nothing requested exists.
					var refused = history.record(
						{
							"success" = false,
							"error" = "Invalid bundle selection",
							"detail" = "none of the 1 requested bundle(s) exist in this test scope",
							"bundlesNotFound" = ["tests.specs.models.ASpec"]
						}
					);
					expect(refused.written).toBeTrue();
					expect(refused.forgotten).toBe(1);
					expect(structCount(history.read().bundles)).toBe(0);
				});

				it("writes nothing for a response that is not a report", () => {
					var outcome = history.record({"success" = false, "error" = "tests/populate.cfm failed"});
					expect(outcome.written).toBeFalse();
					expect(outcome.warning).toBe("");
					expect(history.read().exists).toBeFalse();
				});

				it("gives the directory its own .gitignore", () => {
					history.record(report([bundleStat(path = "tests.specs.models.ASpec")]), "", variables.FIRST_RUN);
					var ignoreFile = variables.projectRoot & "/tests/.wheelstest/.gitignore";
					expect(fileExists(ignoreFile)).toBeTrue();
					expect(listFind(fileRead(ignoreFile), "*", chr(10))).toBeGT(0);
				});

				it("treats an unreadable file as no record, and replaces it on the next run", () => {
					directoryCreate(variables.projectRoot & "/tests/.wheelstest", true, true);
					fileWrite(variables.projectRoot & "/tests/.wheelstest/last-run.json", "{ this is not json");
					var broken = history.read();
					expect(broken.exists).toBeTrue();
					expect(broken.valid).toBeFalse();
					expect(arrayLen(history.failedBundles())).toBe(0);

					history.record(report([bundleStat(path = "tests.specs.models.ASpec", failures = 1)]), "", variables.FIRST_RUN);
					expect(history.read().valid).toBeTrue();
					expect(arrayLen(history.failedBundles())).toBe(1);
				});

				it("drops entries that are not usable bundle records", () => {
					directoryCreate(variables.projectRoot & "/tests/.wheelstest", true, true);
					fileWrite(
						variables.projectRoot & "/tests/.wheelstest/last-run.json",
						'{"version":1,"bundles":{"tests.specs.models.ASpec":{"status":"failed","duration":2},"tests.specs.models.BSpec":{"status":"exploded"},"../../etc/passwd":{"status":"failed"},"tests.specs.models.CSpec":"failed"}}'
					);
					var state = history.read();
					expect(state.valid).toBeTrue();
					expect(structCount(state.bundles)).toBe(1);
					expect(state.bundles["tests.specs.models.ASpec"].status).toBe("failed");
				});

				it("never throws when the file cannot be written: it returns a one-line warning", () => {
					// A project whose `tests` is a file, so the directory cannot be made.
					var blockedRoot = getTempDirectory() & "wheels-cli-test-history-blocked-" & createUUID();
					directoryCreate(blockedRoot, true, true);
					fileWrite(blockedRoot & "/tests", "not a directory");
					try {
						var blocked = new cli.lucli.services.TestRunHistory(projectRoot = blockedRoot);
						var outcome = blocked.record(report([bundleStat(path = "tests.specs.models.ASpec")]));
						expect(outcome.written).toBeFalse();
						expect(outcome.warning).toInclude("could not record this run");
						expect(find(chr(10), outcome.warning)).toBe(0);
					} finally {
						directoryDelete(blockedRoot, true);
					}
				});

			});

			describe("failedBundles()", () => {

				beforeEach(() => {
					history.record(
						report([
							bundleStat(path = "tests.specs.models.BSpec", failures = 1),
							bundleStat(path = "tests.specs.models.ASpec", errors = 1),
							bundleStat(path = "tests.specs.controllers.CSpec"),
							bundleStat(path = "tests.specs.model.SingularSpec", failures = 1),
							bundleStat(path = "wheels.tests.specs.internal.CoreSpec", failures = 1)
						]),
						"",
						variables.FIRST_RUN
					);
				});

				it("lists the failed and errored bundles, sorted", () => {
					expect(arrayToList(history.failedBundles())).toBe(
						"tests.specs.model.SingularSpec,tests.specs.models.ASpec,tests.specs.models.BSpec,wheels.tests.specs.internal.CoreSpec"
					);
				});

				it("limits the list to a directory scope without matching a longer sibling name", () => {
					expect(arrayToList(history.failedBundles("tests.specs.models"))).toBe("tests.specs.models.ASpec,tests.specs.models.BSpec");
					expect(arrayToList(history.failedBundles("tests.specs.model"))).toBe("tests.specs.model.SingularSpec");
					expect(arrayToList(history.failedBundles("tests.specs"))).toBe(
						"tests.specs.model.SingularSpec,tests.specs.models.ASpec,tests.specs.models.BSpec"
					);
					expect(arrayToList(history.failedBundles("wheels.tests.specs"))).toBe("wheels.tests.specs.internal.CoreSpec");
				});

				it("accepts a single spec file as the scope", () => {
					expect(arrayToList(history.failedBundles("tests.specs.models.ASpec"))).toBe("tests.specs.models.ASpec");
					expect(arrayLen(history.failedBundles("tests.specs.controllers.CSpec"))).toBe(0);
				});

			});

			describe("selectionTransport()", () => {

				it("adds nothing without a selection", () => {
					var transport = history.selectionTransport();
					expect(transport.query).toBe("");
					expect(transport.usedFile).toBeFalse();
				});

				it("sends a short list inline, in the form the runner's BundleSelection parses", () => {
					var names = ["tests.specs.models.ASpec", "tests.specs.models.BSpec"];
					var only = history.selectionTransport(only = names);
					expect(only.usedFile).toBeFalse();
					expect(left(only.query, 13)).toBe("&onlyBundles=");
					var selector = new wheels.wheelstest.BundleSelection();
					var parsed = selector.parse(
						requestUrl = {onlyBundles = urlDecode(listLast(only.query, "="))},
						allowlistPattern = variables.APP_PATTERN
					);
					expect(arrayToList(parsed.only)).toBe(arrayToList(names));

					var first = history.selectionTransport(first = names);
					expect(left(first.query, 14)).toBe("&firstBundles=");
					var parsedFirst = selector.parse(
						requestUrl = {firstBundles = urlDecode(listLast(first.query, "="))},
						allowlistPattern = variables.APP_PATTERN
					);
					expect(arrayToList(parsedFirst.first)).toBe(arrayToList(names));
					expect(fileExists(history.selectionFilePath())).toBeFalse();
				});

				it("writes a list too long for the request line to the selection file", () => {
					var names = [];
					for (var i = 1; i <= 300; i++) {
						arrayAppend(names, "tests.specs.models.Generated" & i & "Spec");
					}
					var transport = history.selectionTransport(only = names);
					expect(transport.usedFile).toBeTrue();
					expect(transport.query).toBe("&bundleSelectionFile=1");
					expect(fileExists(history.selectionFilePath())).toBeTrue();

					// The runner reads that file through BundleSelection.
					var selector = new wheels.wheelstest.BundleSelection();
					var parsed = selector.parse(
						requestUrl = {bundleSelectionFile = "1"},
						allowlistPattern = variables.APP_PATTERN,
						selectionPath = history.selectionFilePath()
					);
					expect(arrayLen(parsed.only)).toBe(300);
					expect(arrayLen(parsed.first)).toBe(0);
					expect(parsed.only[300]).toBe("tests.specs.models.Generated300Spec");
				});

			});

			describe("writeShardWeights()", () => {

				it("writes nothing and says why when no run is recorded", () => {
					var outcome = history.writeShardWeights();
					expect(outcome.written).toBeFalse();
					expect(outcome.message).toInclude("No recorded test run");
					expect(fileExists(variables.projectRoot & "/tests/shard-weights.json")).toBeFalse();
				});

				it("writes bundle name to seconds, sorted, in the format ShardRequest reads", () => {
					history.record(
						report([
							bundleStat(path = "tests.specs.models.BSpec", ms = 12345),
							bundleStat(path = "tests.specs.models.ASpec", ms = 1500),
							bundleStat(path = "tests.specs.controllers.CSpec", ms = 0)
						]),
						"",
						variables.FIRST_RUN
					);
					var outcome = history.writeShardWeights();
					expect(outcome.written).toBeTrue();
					expect(outcome.count).toBe(3);
					expect(outcome.recorded).toBe(3);

					var weightsPath = variables.projectRoot & "/tests/shard-weights.json";
					var text = fileRead(weightsPath);
					var weights = deserializeJSON(text);
					expect(isStruct(weights)).toBeTrue();
					expect(structCount(weights)).toBe(3);
					expect(weights["tests.specs.models.ASpec"]).toBe(1.5);
					expect(weights["tests.specs.models.BSpec"]).toBe(12.345);
					// A bundle too quick to measure still carries a small weight.
					expect(weights["tests.specs.controllers.CSpec"]).toBe(0.001);
					// One pair per line, sorted by name, so the committed file diffs cleanly.
					expect(find("tests.specs.controllers.CSpec", text)).toBeLT(find("tests.specs.models.ASpec", text));
					expect(find("tests.specs.models.ASpec", text)).toBeLT(find("tests.specs.models.BSpec", text));
					expect(listLen(trim(text), chr(10))).toBe(5);

					// The runner's own parser accepts the file.
					var shardRequest = new wheels.wheelstest.ShardRequest();
					var parsed = shardRequest.parse(url = {shards = "2", shardWeightsFile = "1"}, weightsPath = weightsPath);
					expect(parsed.weights["tests.specs.models.BSpec"]).toBe(12.345);
				});

				it("keeps previous weights for bundles with no recorded run, unless their spec file is gone", () => {
					fileWrite(
						variables.projectRoot & "/tests/shard-weights.json",
						'{"tests.specs.controllers.CSpec": 9, "tests.specs.gone.OldSpec": 4, "tests.specs.models.ASpec": 99, "wheels.tests.specs.internal.CoreSpec": 7}'
					);
					history.record(report([bundleStat(path = "tests.specs.models.ASpec", ms = 1500)]), "", variables.FIRST_RUN);
					var outcome = history.writeShardWeights();
					expect(outcome.written).toBeTrue();
					expect(outcome.recorded).toBe(1);
					expect(outcome.kept).toBe(2);
					expect(outcome.dropped).toBe(1);
					expect(outcome.count).toBe(3);

					var weights = deserializeJSON(fileRead(variables.projectRoot & "/tests/shard-weights.json"));
					expect(weights["tests.specs.models.ASpec"]).toBe(1.5);
					expect(weights["tests.specs.controllers.CSpec"]).toBe(9);
					expect(weights["wheels.tests.specs.internal.CoreSpec"]).toBe(7);
					expect(structKeyExists(weights, "tests.specs.gone.OldSpec")).toBeFalse();
				});

			});

		});

	}

}
