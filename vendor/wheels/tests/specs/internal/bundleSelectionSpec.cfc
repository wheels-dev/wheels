/**
 * Shared bundle-selection contract: both test runners use
 * wheels.wheelstest.BundleSelection for ?onlyBundles= / ?firstBundles= /
 * ?bundleSelectionFile=1, so validation and selection cannot drift between
 * the core (/wheels/core/tests) and app (/wheels/app/tests) runners.
 * `wheels test --failed` and `--failed-first` are built on it.
 */
component extends="wheels.WheelsTest" {

	variables.APP_PATTERN = "^tests(\.[a-zA-Z0-9_]+)*$";
	variables.CORE_PATTERN = "^(wheels\.tests|vendor\.[a-z0-9][a-z0-9\-]*\.tests)(\.[a-zA-Z0-9_]+)*$";

	function run() {

		describe("BundleSelection", () => {

			beforeEach(() => {
				selector = new wheels.wheelstest.BundleSelection();
				discovered = [
					"tests.specs.controllers.CSpec",
					"tests.specs.models.ASpec",
					"tests.specs.models.BSpec"
				];
			});

			describe("parse", () => {

				it("leaves absent selection params unchanged", () => {
					var rv = selector.parse(requestUrl = {directory = "tests.specs"}, allowlistPattern = variables.APP_PATTERN);
					expect(rv.requested).toBeFalse();
					expect(ArrayLen(rv.only)).toBe(0);
					expect(ArrayLen(rv.first)).toBe(0);
				});

				it("parses onlyBundles, trimming and de-duplicating the names", () => {
					var rv = selector.parse(
						requestUrl = {onlyBundles = "tests.specs.models.ASpec, tests.specs.models.BSpec,tests.specs.models.ASpec"},
						allowlistPattern = variables.APP_PATTERN
					);
					expect(rv.requested).toBeTrue();
					expect(ArrayToList(rv.only)).toBe("tests.specs.models.ASpec,tests.specs.models.BSpec");
					expect(ArrayLen(rv.first)).toBe(0);
				});

				it("parses firstBundles on its own and next to onlyBundles", () => {
					var rv = selector.parse(
						requestUrl = {firstBundles = "tests.specs.models.BSpec"},
						allowlistPattern = variables.APP_PATTERN
					);
					expect(ArrayToList(rv.first)).toBe("tests.specs.models.BSpec");
					expect(ArrayLen(rv.only)).toBe(0);
					var both = selector.parse(
						requestUrl = {onlyBundles = "tests.specs.models.ASpec", firstBundles = "tests.specs.models.BSpec"},
						allowlistPattern = variables.APP_PATTERN
					);
					expect(ArrayToList(both.only)).toBe("tests.specs.models.ASpec");
					expect(ArrayToList(both.first)).toBe("tests.specs.models.BSpec");
				});

				it("rejects names outside the app tests root", () => {
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "vendor.wheels.lib.Thing"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "tests.specs.models.ASpec,app.models.User"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "tests/specs/models/ASpec"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "tests.specs..ASpec"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {firstBundles = "tests.specs.models.ASpec;x"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("validates against the allowlist the runner passes in", () => {
					var rv = selector.parse(
						requestUrl = {onlyBundles = "wheels.tests.specs.internal.shardPlannerSpec,vendor.my-pkg.tests.specs.ThingSpec"},
						allowlistPattern = variables.CORE_PATTERN
					);
					expect(ArrayLen(rv.only)).toBe(2);
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "tests.specs.models.ASpec"}, allowlistPattern = variables.CORE_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = "wheels.model.Thing"}, allowlistPattern = variables.CORE_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("rejects a list that is present but names no bundle", () => {
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = ""}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = " , "}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {firstBundles = ""}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("rejects duplicated query parameters (arrays) instead of 500ing", () => {
					expect(function() {
						selector.parse(
							requestUrl = {onlyBundles = ["tests.specs.models.ASpec", "tests.specs.models.BSpec"]},
							allowlistPattern = variables.APP_PATTERN
						);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("caps the inline lists together by their worst-case encoded length", () => {
					// 25 characters, 4 of them punctuation: 33 once encoded, so 100
					// entries measure 3300 and 200 measure 6600 (the cap is 6000).
					var hundred = RepeatString("tests.specs.models.ASpec,", 100);
					var alone = selector.parse(requestUrl = {onlyBundles = hundred}, allowlistPattern = variables.APP_PATTERN);
					expect(ArrayLen(alone.only)).toBe(1);
					expect(function() {
						selector.parse(requestUrl = {onlyBundles = RepeatString("tests.specs.models.ASpec,", 200)}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(
							requestUrl = {
								onlyBundles = RepeatString("tests.specs.models.ASpec,", 100),
								firstBundles = RepeatString("tests.specs.models.BSpec,", 100)
							},
							allowlistPattern = variables.APP_PATTERN
						);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("reads the fixed selection file, and validates its shape and size", () => {
					var path = GetTempDirectory() & "bundle-selection-#CreateUUID()#.json";
					try {
						FileWrite(path, '{"only":["tests.specs.models.ASpec"],"first":["tests.specs.models.BSpec"]}');
						var good = selector.parse(
							requestUrl = {bundleSelectionFile = "1"},
							allowlistPattern = variables.APP_PATTERN,
							selectionPath = path
						);
						expect(good.requested).toBeTrue();
						expect(ArrayToList(good.only)).toBe("tests.specs.models.ASpec");
						expect(ArrayToList(good.first)).toBe("tests.specs.models.BSpec");

						FileWrite(path, '{"first":["tests.specs.models.BSpec"]}');
						var firstOnly = selector.parse(
							requestUrl = {bundleSelectionFile = "true"},
							allowlistPattern = variables.APP_PATTERN,
							selectionPath = path
						);
						expect(ArrayLen(firstOnly.only)).toBe(0);
						expect(ArrayToList(firstOnly.first)).toBe("tests.specs.models.BSpec");

						expect(function() {
							selector.parse(
								requestUrl = {bundleSelectionFile = "1"},
								allowlistPattern = variables.APP_PATTERN,
								selectionPath = path & ".missing"
							);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, "not json");
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, '["tests.specs.models.ASpec"]');
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, '{"other":["tests.specs.models.ASpec"]}');
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, '{"only":"tests.specs.models.ASpec"}');
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, '{"only":[]}');
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, '{"only":["vendor.wheels.lib.Thing"]}');
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");

						FileWrite(path, RepeatString(" ", 131073));
						expect(function() {
							selector.parse(requestUrl = {bundleSelectionFile = "1"}, allowlistPattern = variables.APP_PATTERN, selectionPath = path);
						}).toThrow("Wheels.InvalidBundleSelection");
					} finally {
						if (FileExists(path)) {
							FileDelete(path);
						}
					}
				});

				it("accepts only the literal truthy bundleSelectionFile flag", () => {
					expect(function() {
						selector.parse(requestUrl = {bundleSelectionFile = "0"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {bundleSelectionFile = "false"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {bundleSelectionFile = "yes"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
					expect(function() {
						selector.parse(requestUrl = {bundleSelectionFile = "on"}, allowlistPattern = variables.APP_PATTERN);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

				it("rejects inline lists and the selection file together", () => {
					expect(function() {
						selector.parse(
							requestUrl = {onlyBundles = "tests.specs.models.ASpec", bundleSelectionFile = "1"},
							allowlistPattern = variables.APP_PATTERN
						);
					}).toThrow("Wheels.InvalidBundleSelection");
				});

			});

			describe("select", () => {

				it("returns the discovered bundles unchanged without an only list", () => {
					var rv = selector.select(bundles = discovered, selection = {requested = false, only = [], first = []});
					expect(ArrayToList(rv.bundles)).toBe(ArrayToList(discovered));
					expect(ArrayLen(rv.notFound)).toBe(0);
				});

				it("keeps only the requested bundles, in discovered order", () => {
					var rv = selector.select(
						bundles = discovered,
						selection = {requested = true, only = ["tests.specs.models.BSpec", "tests.specs.controllers.CSpec"], first = []}
					);
					expect(ArrayToList(rv.bundles)).toBe("tests.specs.controllers.CSpec,tests.specs.models.BSpec");
					expect(ArrayLen(rv.notFound)).toBe(0);
				});

				it("reports requested bundles that were not discovered, and never adds them", () => {
					var rv = selector.select(
						bundles = discovered,
						selection = {requested = true, only = ["tests.specs.models.ASpec", "tests.specs.gone.DeletedSpec"], first = []}
					);
					expect(ArrayToList(rv.bundles)).toBe("tests.specs.models.ASpec");
					expect(ArrayToList(rv.notFound)).toBe("tests.specs.gone.DeletedSpec");
				});

				it("matches bundle names without regard to case", () => {
					var rv = selector.select(
						bundles = discovered,
						selection = {requested = true, only = ["TESTS.specs.models.aspec"], first = []}
					);
					expect(ArrayToList(rv.bundles)).toBe("tests.specs.models.ASpec");
					expect(ArrayLen(rv.notFound)).toBe(0);
				});

				it("refuses a selection that matches nothing, naming what was requested", () => {
					var state = {type = "", detail = ""};
					try {
						selector.select(
							bundles = discovered,
							selection = {requested = true, only = ["tests.specs.gone.XSpec", "tests.specs.gone.YSpec"], first = []}
						);
					} catch (any e) {
						state.type = e.type;
						state.detail = e.detail;
					}
					expect(state.type).toBe("Wheels.InvalidBundleSelection");
					expect(state.detail).toBe("tests.specs.gone.XSpec,tests.specs.gone.YSpec");
				});

			});

			describe("prioritize", () => {

				it("returns the bundles unchanged without a first list", () => {
					var rv = selector.prioritize(bundles = discovered, selection = {requested = false, only = [], first = []});
					expect(ArrayToList(rv)).toBe(ArrayToList(discovered));
				});

				it("moves the first bundles to the front and keeps both groups in order", () => {
					var rv = selector.prioritize(
						bundles = discovered,
						selection = {requested = true, only = [], first = ["tests.specs.models.BSpec", "tests.specs.models.ASpec"]}
					);
					expect(ArrayToList(rv)).toBe("tests.specs.models.ASpec,tests.specs.models.BSpec,tests.specs.controllers.CSpec");
				});

				it("ignores a first bundle that is not among the bundles", () => {
					var rv = selector.prioritize(
						bundles = discovered,
						selection = {requested = true, only = [], first = ["tests.specs.gone.DeletedSpec", "tests.specs.models.BSpec"]}
					);
					expect(ArrayLen(rv)).toBe(3);
					expect(ArrayToList(rv)).toBe("tests.specs.models.BSpec,tests.specs.controllers.CSpec,tests.specs.models.ASpec");
				});

			});

			describe("notFoundWarning", () => {

				it("names the bundles that did not run", () => {
					var warning = selector.notFoundWarning(notFound = ["tests.specs.gone.XSpec", "tests.specs.gone.YSpec"]);
					expect(warning).toInclude("2 requested bundle(s)");
					expect(warning).toInclude("tests.specs.gone.XSpec, tests.specs.gone.YSpec");
				});

				it("lists at most ten names and counts the rest", () => {
					var names = [];
					for (var i = 1; i <= 13; i++) {
						ArrayAppend(names, "tests.specs.gone.Spec" & i);
					}
					var warning = selector.notFoundWarning(notFound = names);
					expect(warning).toInclude("13 requested bundle(s)");
					expect(warning).toInclude("tests.specs.gone.Spec10");
					expect(Find("tests.specs.gone.Spec11", warning)).toBe(0);
					expect(warning).toInclude("(and 3 more)");
				});

			});

		});

	}

}
