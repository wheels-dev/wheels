/**
 * Both test runners (/wheels/core/tests and /wheels/app/tests) must apply the
 * same bundle-selection contract. The parsing and selection rules are covered
 * by bundleSelectionSpec; this pins that runner.cfm and app-runner.cfm actually
 * wire wheels.wheelstest.BundleSelection, in the same order, and that the
 * pieces of TestDirectoryResolver they lean on behave.
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("runner bundle-selection contract", () => {

			it("is wired into both runners through BundleSelection", () => {
				for (var runnerPath in ["/wheels/tests/runner.cfm", "/wheels/tests/app-runner.cfm"]) {
					var source = FileRead(ExpandPath(runnerPath));
					expect(Find("new wheels.wheelstest.BundleSelection()", source)).toBeGT(0, runnerPath);
					expect(Find("local.bundleSelector.parse(", source)).toBeGT(0, runnerPath);
					expect(Find("local.bundleSelector.select(", source)).toBeGT(0, runnerPath);
					expect(Find("local.bundleSelector.prioritize(", source)).toBeGT(0, runnerPath);
					expect(Find("local.bundleSelector.notFoundWarning(", source)).toBeGT(0, runnerPath);
					expect(Find("catch (Wheels.InvalidBundleSelection e)", source)).toBeGT(0, runnerPath);
					expect(Find("Invalid bundle selection", source)).toBeGT(0, runnerPath);
					expect(Find("bundlesNotFound = local.bundlesNotFound", source)).toBeGT(0, runnerPath);
				}
			});

			it("counts discovered bundles first, selects before sharding and reorders last", () => {
				for (var runnerPath in ["/wheels/tests/runner.cfm", "/wheels/tests/app-runner.cfm"]) {
					var source = FileRead(ExpandPath(runnerPath));
					var discoveredAt = Find("local.bundlesDiscovered = ArrayLen(", source);
					var selectAt = Find("local.bundleSelector.select(", source);
					var shardAt = Find("local.shardPlanner.partition(", source);
					var prioritizeAt = Find("local.bundleSelector.prioritize(", source);
					var setAt = Find("testBox.setBundles(", source);
					expect(discoveredAt).toBeGT(0, runnerPath);
					expect(discoveredAt).toBeLT(selectAt, runnerPath);
					expect(selectAt).toBeLT(shardAt, runnerPath);
					expect(shardAt).toBeLT(prioritizeAt, runnerPath);
					expect(prioritizeAt).toBeLT(setAt, runnerPath);
				}
			});

			it("validates bundle names with the same allowlist as the directory scope", () => {
				var coreSource = FileRead(ExpandPath("/wheels/tests/runner.cfm"));
				expect(Find("allowlistPattern = local.scopeAllowlist", coreSource)).toBeGT(0);
				// Used twice: resolveScope() and BundleSelection.parse().
				expect(Find("allowlistPattern = local.scopeAllowlist", coreSource, Find("allowlistPattern = local.scopeAllowlist", coreSource) + 1)).toBeGT(0);
				var appSource = FileRead(ExpandPath("/wheels/tests/app-runner.cfm"));
				expect(Find("allowlistPattern = local.dirResolver.acceptedPathPattern()", appSource)).toBeGT(0);
			});

		});

		describe("TestDirectoryResolver support for bundle selection", () => {

			beforeEach(() => {
				resolver = new wheels.tests._assets.dispatch.TestDirectoryResolver();
			});

			it("exposes the pattern resolveScope() accepts by default", () => {
				var pattern = resolver.acceptedPathPattern();
				expect(ReFindNoCase(pattern, "tests.specs.models.UserSpec")).toBeGT(0);
				expect(ReFindNoCase(pattern, "vendor.wheels.lib.Thing")).toBe(0);
				var accepted = resolver.resolveScope(url = {directory = "tests.specs.models"});
				expect(accepted.rejected).toBeFalse();
				expect(ReFindNoCase(pattern, accepted.resolved)).toBeGT(0);
			});

			it("adds bundlesNotFound to the payload only when a requested bundle was missing", () => {
				var scope = {requested = "", resolved = "tests.specs", rejected = false, bundle = ""};
				var withMissing = DeserializeJSON(resolver.injectScopeMetadata(
					resultJson = '{"totalPass":1}',
					scope = scope,
					bundlesDiscovered = 3,
					warnings = [],
					shard = {
						bundlesSelected = 1,
						shardCount = 1,
						shardIndex = 1,
						bundlesNotFound = ["tests.specs.gone.DeletedSpec"]
					}
				));
				expect(StructKeyExists(withMissing, "bundlesNotFound")).toBeTrue();
				expect(ArrayLen(withMissing.bundlesNotFound)).toBe(1);
				expect(withMissing.bundlesNotFound[1]).toBe("tests.specs.gone.DeletedSpec");
				expect(withMissing.bundlesSelected).toBe(1);

				var noneMissing = DeserializeJSON(resolver.injectScopeMetadata(
					resultJson = '{"totalPass":1}',
					scope = scope,
					bundlesDiscovered = 3,
					warnings = [],
					shard = {
						bundlesSelected = 3,
						shardCount = 1,
						shardIndex = 1,
						bundlesNotFound = []
					}
				));
				expect(StructKeyExists(noneMissing, "bundlesNotFound")).toBeFalse();
				expect(noneMissing.bundlesSelected).toBe(3);
			});

		});

	}

}
