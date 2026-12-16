/**
 * Tests the test command via Module.cfc.
 * Verifies argument parsing for filter, reporter, db, verbose, ci, core flags.
 */
component extends="wheels.wheelstest.system.BaseSpec" {

	function beforeAll() {
		variables.testHelper = new cli.lucli.tests.TestHelper();
		variables.tempRoot = testHelper.scaffoldTempProject(expandPath("/"));

		// Create vendor/wheels/tests stub so auto-detect finds core tests
		directoryCreate(tempRoot & "/vendor/wheels/tests", true, true);

		variables.mod = new cli.lucli.Module(cwd = variables.tempRoot);
	}

	function afterAll() {
		testHelper.cleanupTempProject(variables.tempRoot);
	}

	function run() {

		// SKIPPED pending the command-by-command CLI test audit: `wheels test`
		// shells out to a *running* Wheels server (detected via lucee.json/.env
		// ports), which the stateless TestBox harness doesn't provide — every
		// case errors with "No running Wheels server detected". (Passed against a
		// local dev server but fails in CI.) The $normalizeTestFilter and
		// $resolveAppTestDataSource describes below are pure unit tests and keep
		// running. See #2829 / PR #2831.
		xdescribe("wheels test", () => {

			it("runs without error with no args", () => {
				mod.__arguments = [];
				// Will attempt to run tests and fail gracefully (no server)
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts positional filter argument", () => {
				mod.__arguments = ["model"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --filter flag", () => {
				mod.__arguments = ["--filter=controller"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --filter with space syntax", () => {
				mod.__arguments = ["--filter", "model"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --reporter flag", () => {
				mod.__arguments = ["--reporter=simple"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --db flag", () => {
				mod.__arguments = ["--db=sqlite"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --verbose flag", () => {
				mod.__arguments = ["--verbose"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts -v shorthand", () => {
				mod.__arguments = ["-v"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --ci flag", () => {
				mod.__arguments = ["--ci"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --core flag", () => {
				mod.__arguments = ["--core"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts combined flags", () => {
				mod.__arguments = ["--filter=model", "--db=sqlite", "--verbose", "--ci"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --directory flag as filter alias", () => {
				mod.__arguments = ["--directory=tests.specs.models"];
				mod.test();
				expect(true).toBeTrue();
			});

			it("accepts --directory with space syntax", () => {
				mod.__arguments = ["--directory", "tests.specs.browser"];
				mod.test();
				expect(true).toBeTrue();
			});

		});

		// Issue #3352: the shared HTTP helper reads for 120 seconds, which is right for the
		// request/response bridge commands but is a hard ceiling on how big a suite `wheels
		// test` can run. Past roughly 140 seconds the run fails with `Read timed out` and NO
		// result document — not a failure report, a crashed runner — and the threshold moves
		// with machine speed, so a suite can pass locally and fail in CI.
		describe("$resolveTestTimeout", () => {

			it("defaults to 900 seconds when nothing is supplied", () => {
				// generous enough that a multi-minute suite completes, which is the ask
				expect(mod.$resolveTestTimeout()).toBe(900);
				expect(mod.$resolveTestTimeout("")).toBe(900);
				expect(mod.$resolveTestTimeout("   ")).toBe(900);
			});

			it("honours an explicit --timeout", () => {
				expect(mod.$resolveTestTimeout("1800")).toBe(1800);
				expect(mod.$resolveTestTimeout(" 45 ")).toBe(45);
			});

			it("falls back to the default rather than throwing on junk input — but says so", () => {
				// a mistyped timeout must not be the thing that stops a test run...
				expect(mod.$resolveTestTimeout("soon")).toBe(900);
				expect(mod.$resolveTestTimeout("0")).toBe(900);
				expect(mod.$resolveTestTimeout("-30")).toBe(900);
				// ...but the fallback must not be silent (maintainer decision on ##2963).
				expect(mod.$testTimeoutWarning("soon", 900)).toBeWithCase('Warning: ignoring invalid timeout "soon"; using 900s');
				expect(mod.$testTimeoutWarning("0", 900)).toInclude('"0"');
				expect(mod.$testTimeoutWarning("-30", 1200)).toInclude("using 1200s");
			});

			it("points the timed-out hint at --test-timeout, which works on every LuCLI runtime (##3678)", () => {
				var source = fileRead(expandPath("/cli/lucli/Module.cfc"));
				expect(source).toInclude("wheels test --test-timeout=");
				expect(source).notToInclude("On the terminal, --timeout is taken by LuCLI");
			});

			it("warns about nothing when the timeout is valid or absent", () => {
				expect(mod.$testTimeoutWarning("", 900)).toBe("");
				expect(mod.$testTimeoutWarning("   ", 900)).toBe("");
				expect(mod.$testTimeoutWarning("45", 45)).toBe("");
			});
		});

		describe("$normalizeTestFilter (app mode)", () => {

			it("returns empty string for empty input", () => {
				expect(mod.$normalizeTestFilter("")).toBe("");
			});

			it("returns empty for whitespace-only input", () => {
				expect(mod.$normalizeTestFilter("   ")).toBe("");
			});

			it("prefixes a bare directory name with tests.specs.", () => {
				expect(mod.$normalizeTestFilter("browser")).toBe("tests.specs.browser");
				expect(mod.$normalizeTestFilter("models")).toBe("tests.specs.models");
				expect(mod.$normalizeTestFilter("controllers")).toBe("tests.specs.controllers");
			});

			it("passes through fully-qualified app paths unchanged", () => {
				expect(mod.$normalizeTestFilter("tests.specs")).toBe("tests.specs");
				expect(mod.$normalizeTestFilter("tests.specs.browser")).toBe("tests.specs.browser");
				expect(mod.$normalizeTestFilter("tests.specs.models.UserSpec")).toBe("tests.specs.models.UserSpec");
			});

			it("trims surrounding whitespace before normalizing", () => {
				expect(mod.$normalizeTestFilter("  browser  ")).toBe("tests.specs.browser");
			});

		});

		describe("$normalizeTestFilter (core mode)", () => {

			it("prefixes bare names with wheels.tests.specs.", () => {
				expect(mod.$normalizeTestFilter("model", true)).toBe("wheels.tests.specs.model");
				expect(mod.$normalizeTestFilter("security", true)).toBe("wheels.tests.specs.security");
			});

			it("passes through fully-qualified core paths unchanged", () => {
				expect(mod.$normalizeTestFilter("wheels.tests.specs", true)).toBe("wheels.tests.specs");
				expect(mod.$normalizeTestFilter("wheels.tests.specs.model", true)).toBe("wheels.tests.specs.model");
			});

			it("passes through vendor package paths unchanged", () => {
				expect(mod.$normalizeTestFilter("vendor.wheels-sentry.tests", true)).toBe("vendor.wheels-sentry.tests");
				expect(mod.$normalizeTestFilter("vendor.wheels-basecoat.tests.specs", true)).toBe("vendor.wheels-basecoat.tests.specs");
			});

			it("does not prefix app-style paths in core mode", () => {
				// Bare `tests.specs.foo` is an app-style path; core mode
				// rejects it as bare and prefixes — runner.cfm regex won't
				// accept it either way, so prefixing is at least consistent.
				expect(mod.$normalizeTestFilter("tests.specs.foo", true)).toBe("wheels.tests.specs.tests.specs.foo");
			});

		});

		describe("$resolveAppTestDataSource (issue 2489)", () => {

			it("returns (unknown) when neither .env nor settings.cfm define a datasource", () => {
				var sandbox = $scaffold(settingsBody = "");
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("(unknown)");
				$tearDown(sandbox);
			});

			it("appends _test to dataSourceName from config/settings.cfm when useTestDB is true", () => {
				var sandbox = $scaffold(settingsBody = 'set(dataSourceName="myapp");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("myapp_test");
				$tearDown(sandbox);
			});

			it("returns base unchanged when useTestDB is false", () => {
				var sandbox = $scaffold(settingsBody = 'set(dataSourceName="myapp");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(false)).toBe("myapp");
				$tearDown(sandbox);
			});

			it("does NOT pick up coreTestDataSourceName as if it were dataSourceName", () => {
				// Reporter's exact configuration: only coreTestDataSourceName is
				// set. The previous regex matched the trailing dataSourceName
				// substring and produced `testappdb_test_test`. After the fix
				// we should fall through to (unknown) because no real
				// `dataSourceName` is configured.
				var sandbox = $scaffold(settingsBody = 'set(coreTestDataSourceName="testappdb_test");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("(unknown)");
				$tearDown(sandbox);
			});

			it("ignores commented-out dataSourceName lines", () => {
				var body =
					"// set(dataSourceName=" & chr(34) & "commented_out" & chr(34) & ");" & chr(10) &
					"set(dataSourceName=" & chr(34) & "actualapp" & chr(34) & ");";
				var sandbox = $scaffold(settingsBody = body);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("actualapp_test");
				$tearDown(sandbox);
			});

			it("ignores dataSourceName inside CFML block comments", () => {
				var body =
					"/* set(dataSourceName=" & chr(34) & "blocked" & chr(34) & "); */" & chr(10) &
					"set(dataSourceName=" & chr(34) & "active" & chr(34) & ");";
				var sandbox = $scaffold(settingsBody = body);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("active_test");
				$tearDown(sandbox);
			});

			it("ignores dataSourceName inside tag-style CFML comments", () => {
				var body =
					"<!--- set(dataSourceName=" & chr(34) & "blocked" & chr(34) & "); --->" & chr(10) &
					"set(dataSourceName=" & chr(34) & "tagactive" & chr(34) & ");";
				var sandbox = $scaffold(settingsBody = body);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("tagactive_test");
				$tearDown(sandbox);
			});

			it("does not double-append _test when dataSourceName already ends with _test", () => {
				// Defensive guard: even if the user's app datasource happens to
				// be named `myapp_test`, surfacing `myapp_test_test` in the
				// preamble is more confusing than helpful.
				var sandbox = $scaffold(settingsBody = 'set(dataSourceName="myapp_test");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("myapp_test");
				$tearDown(sandbox);
			});

			it("reads the env() default of the generated settings.cfm line (##3946)", () => {
				var sandbox = $scaffold(settingsBody = 'set(dataSourceName=env("WHEELS_DATASOURCE", "myapp"));');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("myapp_test");
				$tearDown(sandbox);
			});

			it("uses the .env value of the variable the settings.cfm env() call names (##3946)", () => {
				var sandbox = $scaffold(
					settingsBody = 'set(dataSourceName=env("WHEELS_DATASOURCE", "myapp"));',
					envBody      = "WHEELS_ENV=development" & chr(10) & "WHEELS_DATASOURCE=from_dotenv"
				);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(false)).toBe("from_dotenv");
				$tearDown(sandbox);
			});

			it("reads a quoted .env value, and the last line for the key, as the app does (##3946)", () => {
				var sandbox = $scaffold(
					settingsBody = 'set(dataSourceName=env("WHEELS_DATASOURCE", "myapp"));',
					envBody      = "## WHEELS_DATASOURCE=commented" & chr(10) & "WHEELS_DATASOURCE=first" & chr(10) & 'WHEELS_DATASOURCE="quoted"'
				);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(false)).toBe("quoted");
				$tearDown(sandbox);
			});

			it("ignores a .env WHEELS_DATASOURCE when settings.cfm hardcodes the name", () => {
				var sandbox = $scaffold(
					settingsBody = 'set(dataSourceName="literal");',
					envBody      = "WHEELS_DATASOURCE=unused"
				);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(false)).toBe("literal");
				$tearDown(sandbox);
			});

			it("prefers .env DATASOURCE_NAME over config/settings.cfm", () => {
				var sandbox = $scaffold(
					settingsBody = 'set(dataSourceName="from_settings");',
					envBody      = "DATASOURCE_NAME=from_env"
				);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("from_env_test");
				$tearDown(sandbox);
			});

			it("does NOT match a .env key whose name ends in DATASOURCE_NAME", () => {
				// Pre-fix, the .env matcher had no start-of-line anchor, so
				// `MY_DATASOURCE_NAME=wrongkey` false-matched on its trailing
				// DATASOURCE_NAME substring. With (?:^|\n) anchoring it doesn't.
				var sandbox = $scaffold(envBody = "MY_DATASOURCE_NAME=wrongkey");
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveAppTestDataSource(true)).toBe("(unknown)");
				$tearDown(sandbox);
			});

		});

		describe("$normalizeBasePath (issue 3026)", () => {

			it("returns empty string for empty or whitespace input", () => {
				expect(mod.$normalizeBasePath("")).toBe("");
				expect(mod.$normalizeBasePath("   ")).toBe("");
			});

			it("adds a leading slash when missing", () => {
				expect(mod.$normalizeBasePath("myapp")).toBe("/myapp");
			});

			it("leaves an already-leading-slash value intact", () => {
				expect(mod.$normalizeBasePath("/myapp")).toBe("/myapp");
			});

			it("strips a single trailing slash", () => {
				expect(mod.$normalizeBasePath("/myapp/")).toBe("/myapp");
				expect(mod.$normalizeBasePath("myapp/")).toBe("/myapp");
			});

			it("strips multiple trailing slashes", () => {
				expect(mod.$normalizeBasePath("/myapp///")).toBe("/myapp");
			});

			it("treats a bare root slash as no prefix", () => {
				expect(mod.$normalizeBasePath("/")).toBe("");
			});

		});

		describe("$buildTestRunnerPath (issue 3026)", () => {

			it("returns the root-mounted app path when no base path is given", () => {
				expect(mod.$buildTestRunnerPath(false, "")).toBe("/wheels/app/tests");
			});

			it("returns the root-mounted core path when coreTests is true", () => {
				expect(mod.$buildTestRunnerPath(true, "")).toBe("/wheels/core/tests");
			});

			it("prefixes the base path onto the app runner path", () => {
				expect(mod.$buildTestRunnerPath(false, "/myapp")).toBe("/myapp/wheels/app/tests");
			});

			it("prefixes the base path onto the core runner path", () => {
				expect(mod.$buildTestRunnerPath(true, "/myapp")).toBe("/myapp/wheels/core/tests");
			});

			it("normalizes an un-normalized base path before prefixing", () => {
				expect(mod.$buildTestRunnerPath(false, "myapp/")).toBe("/myapp/wheels/app/tests");
			});

		});

		describe("$reloadTestApplication (RETEST-2461 B)", () => {

			it("is invoked by runTests for app-mode runs, never core", () => {
				var moduleSource = fileRead(expandPath("/cli/lucli/Module.cfc"));
				// The call site is gated on !coreTests so core matrix runs keep
				// their own runner/reload semantics.
				expect(moduleSource).toInclude("if (!coreTests) {");
				expect(moduleSource).toInclude("$reloadTestApplication(serverPort, testPath);");
			});

			// The app runner now defaults an OMITTED useTestDB to true,
			// so `wheels test --no-test-db` must send useTestDB=false explicitly or
			// it would be reinterpreted as the test database.
			it("appends useTestDB explicitly for every app run (never omits it on --no-test-db)", () => {
				var moduleSource = fileRead(expandPath("/cli/lucli/Module.cfc"));
				expect(moduleSource).toInclude('testUrl &= "&useTestDB=" & (useTestDB ? "true" : "false");');
				// the old conditional-append (only when true) omitted useTestDB=false
				expect(Find('if (!coreTests && useTestDB) {', moduleSource)).toBe(
					0,
					"the only-when-true append must be gone (it omits useTestDB=false on --no-test-db)"
				);
			});

			it("returns true and treats the reload redirect (302) as a successful restart", () => {
				var sandbox = $scaffold(envBody = "WHEELS_RELOAD_PASSWORD=secret");
				var stubServer = new cli.lucli.tests.StubHttpServer(302);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				try {
					expect(localMod.$reloadTestApplication(stubServer.getPort(), "/wheels/app/tests")).toBeTrue();
				} finally {
					stubServer.stop();
					$tearDown(sandbox);
				}
			});

			it("returns false when the reload gate falls through (200 = wrong/missing password)", () => {
				var sandbox = $scaffold(envBody = "WHEELS_RELOAD_PASSWORD=secret");
				var stubServer = new cli.lucli.tests.StubHttpServer(200);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				try {
					expect(localMod.$reloadTestApplication(stubServer.getPort(), "/wheels/app/tests")).toBeFalse();
				} finally {
					stubServer.stop();
					$tearDown(sandbox);
				}
			});

			it("skips the reload and returns false when no reload password is configured", () => {
				var sandbox = $scaffold();
				var localMod = new cli.lucli.Module(cwd = sandbox);
				try {
					expect(localMod.$reloadTestApplication(1, "/wheels/app/tests")).toBeFalse();
				} finally {
					$tearDown(sandbox);
				}
			});

		});

		describe("$resolveTestBasePath (issue 3026)", () => {

			it("returns empty when no flag, env, or subpath setting is present", () => {
				var sandbox = $scaffold(settingsBody = "");
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("")).toBe("");
				$tearDown(sandbox);
			});

			it("normalizes and returns an explicit flag value", () => {
				var sandbox = $scaffold(settingsBody = "");
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("wheelsproject1/")).toBe("/wheelsproject1");
				$tearDown(sandbox);
			});

			it("derives the base path from set(subpath=...) in config/settings.cfm", () => {
				var sandbox = $scaffold(settingsBody = 'set(subpath="/myapp");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("")).toBe("/myapp");
				$tearDown(sandbox);
			});

			it("normalizes a derived subpath lacking a leading slash", () => {
				var sandbox = $scaffold(settingsBody = 'set(subpath="myapp");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("")).toBe("/myapp");
				$tearDown(sandbox);
			});

			it("lets an explicit flag win over a settings-derived subpath", () => {
				var sandbox = $scaffold(settingsBody = 'set(subpath="/fromsettings");');
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("/fromflag")).toBe("/fromflag");
				$tearDown(sandbox);
			});

			it("ignores a commented-out subpath setting", () => {
				var body =
					"// set(subpath=" & chr(34) & "/commented" & chr(34) & ");" & chr(10) &
					"set(subpath=" & chr(34) & "/active" & chr(34) & ");";
				var sandbox = $scaffold(settingsBody = body);
				var localMod = new cli.lucli.Module(cwd = sandbox);
				expect(localMod.$resolveTestBasePath("")).toBe("/active");
				$tearDown(sandbox);
			});

		});

		describe("test command base-path wiring (issue 3026)", () => {

			it("exposes --base-path on the test ArgSpec and MCP tool schema", () => {
				var schema = mod.mcpToolSpecs()["test"];
				expect(schema.properties).toHaveKey("base-path");
			});

		});

		describe("--ci annotation builder ($buildCiAnnotations, issue 3113)", () => {

			it("returns an empty array when nothing failed", () => {
				var anns = mod.$buildCiAnnotations($passingResult());
				expect(anns).toBeArray();
				expect(arrayLen(anns)).toBe(0);
			});

			it("emits one ::error annotation per failed and errored spec", () => {
				var anns = mod.$buildCiAnnotations($mixedResult());
				expect(arrayLen(anns)).toBe(2);
				var joined = arrayToList(anns, chr(10));
				expect(joined).toInclude("::error ");
				expect(joined).toInclude("fails a thing");
				expect(joined).toInclude("expected true to be false");
				expect(joined).toInclude("errors a thing");
				expect(joined).toInclude("boom NPE");
			});

			it("encodes newlines and percent signs in the annotation message", () => {
				var result = $failingResult("line1" & chr(10) & "50% off");
				var anns = mod.$buildCiAnnotations(result);
				expect(anns[1]).toInclude("line1%0A");
				expect(anns[1]).toInclude("50%25 off");
				// The raw newline must not survive — annotations are single-line.
				expect(anns[1]).notToInclude(chr(10));
			});

		});

		describe("--ci / --verbose observable output (issue 3113)", () => {

			it("a plain run prints neither a per-spec tree nor CI annotations", () => {
				var cap = new cli.lucli.tests._fixtures.commands.ModuleOutputCapture(cwd = variables.tempRoot);
				var printed = cap.renderResults($passingResult(), false, false);
				expect(printed).notToInclude("[PASS]");
				expect(printed).notToInclude("::error");
			});

			it("--verbose prints per-spec PASS lines", () => {
				var cap = new cli.lucli.tests._fixtures.commands.ModuleOutputCapture(cwd = variables.tempRoot);
				var printed = cap.renderResults($passingResult(), true, false);
				expect(printed).toInclude("[PASS]");
				expect(printed).toInclude("passes a thing");
			});

			it("--ci prints GitHub Actions error annotations for failures", () => {
				var cap = new cli.lucli.tests._fixtures.commands.ModuleOutputCapture(cwd = variables.tempRoot);
				var printed = cap.renderResults($mixedResult(), false, true);
				expect(printed).toInclude("::error");
				expect(printed).toInclude("fails a thing");
			});

		});

		// `wheels test --slowest=N` lists the slowest specs after the summary,
		// from the phase keys (setupMs / bodyMs / teardownMs) and, with
		// --sql-counts, the SQL counts the runner's JSON carries for each spec.
		describe("--slowest spec list ($collectSpecTimings / $slowestSpecLines)", () => {

			it("collects every spec that ran, slowest first, named by bundle and suites", () => {
				var timings = mod.$collectSpecTimings($timedResult());
				expect(arrayLen(timings.specs)).toBe(4);
				expect(timings.specs[1].name).toBe("tests.specs.models.UserSpec > User > validates");
				expect(timings.specs[2].name).toBe("tests.specs.LegacySpec > Legacy > has no phase keys");
				expect(timings.specs[3].name).toBe("tests.specs.models.UserSpec > User > callbacks > runs beforeSave");
				expect(timings.specs[4].name).toBe("tests.specs.models.UserSpec > User > saves");
				expect(timings.specs[1].total).toBe(400);
				expect(timings.specs[1].setup).toBe(300);
				expect(timings.specs[1].body).toBe(60);
				expect(timings.specs[1].teardown).toBe(40);
				expect(timings.specs[1].sql).toBe(21);
				expect(timings.specs[2].timed).toBeFalse();
				expect(timings.specs[2].counted).toBeFalse();
			});

			it("sums the phases and the SQL counts over the specs that have them", () => {
				var timings = mod.$collectSpecTimings($timedResult());
				expect(timings.timed).toBe(3);
				expect(timings.setup).toBe(480);
				expect(timings.body).toBe(190);
				expect(timings.teardown).toBe(100);
				expect(timings.counted).toBe(3);
				expect(timings.sql).toBe(35);
				expect(timings.setupSql).toBe(24);
				expect(timings.bodySql).toBe(7);
				expect(timings.teardownSql).toBe(4);
			});

			it("prints the N slowest specs with their setup, body, teardown and SQL columns", () => {
				var lines = mod.$slowestSpecLines(result = $timedResult(), limit = 2);
				expect(arrayLen(lines)).toBe(7);
				expect(lines[1]).toBe("");
				expect(lines[2]).toBe("Slowest 2 of 4 specs (ms):");
				expect(reFind("^\s*total\s+setup\s+body\s+teardown\s+sql\s+spec$", lines[3])).toBe(1);
				expect(reFind("^\s*400\s+300\s+60\s+40\s+21\s+tests\.specs\.models\.UserSpec > User > validates$", lines[4])).toBe(1);
				// A spec without the phase keys shows its total and a dash per column.
				expect(reFind("^\s*300\s+-\s+-\s+-\s+-\s+tests\.specs\.LegacySpec > Legacy > has no phase keys$", lines[5])).toBe(1);
			});

			it("ends with how the time and the SQL statements split across the phases", () => {
				var lines = mod.$slowestSpecLines(result = $timedResult(), limit = 2);
				expect(lines[6]).toInclude("across 3 timed specs");
				expect(lines[6]).toInclude("setup 480 ms (62%)");
				expect(lines[6]).toInclude("body 190 ms (25%)");
				expect(lines[6]).toInclude("teardown 100 ms (13%)");
				expect(lines[7]).toInclude("across 3 counted specs: 35 ");
				expect(lines[7]).toInclude("(setup 24, body 7, teardown 4)");
			});

			it("lists every spec when N is larger than the run", () => {
				var lines = mod.$slowestSpecLines(result = $timedResult(), limit = 50);
				expect(lines[2]).toBe("Slowest 4 of 4 specs (ms):");
				expect(arrayLen(lines)).toBe(9);
			});

			it("says so when the result has no phase keys, and drops the SQL column", () => {
				var lines = mod.$slowestSpecLines(result = $passingResult(), limit = 5);
				expect(lines[2]).toBe("Slowest 1 of 1 specs (ms):");
				expect(lines[3]).notToInclude("sql");
				expect(lines[4]).toInclude("tests.specs.FooSpec > Foo feature > passes a thing");
				expect(lines[5]).toInclude("No setup / body / teardown split");
				expect(arrayLen(lines)).toBe(5);
			});

			it("prints nothing for a result that is not a struct, has no specs, or for N below 1", () => {
				expect(arrayLen(mod.$slowestSpecLines(result = "not a result", limit = 5))).toBe(0);
				expect(arrayLen(mod.$slowestSpecLines(result = {totalPass: 0, bundleStats: []}, limit = 5))).toBe(0);
				expect(arrayLen(mod.$slowestSpecLines(result = $timedResult(), limit = 0))).toBe(0);
			});

			it("prints the list after the summary line, and only when asked", () => {
				var cap = new cli.lucli.tests._fixtures.commands.ModuleOutputCapture(cwd = variables.tempRoot);
				var printed = cap.renderResults($timedResult(), false, false, 2);
				expect(printed).toInclude("4 passed");
				expect(printed).toInclude("Slowest 2 of 4 specs (ms):");
				expect(Find("4 passed", printed)).toBeLT(Find("Slowest 2 of 4 specs", printed));
				expect(cap.renderResults($timedResult(), false, false)).notToInclude("Slowest");
			});

		});

		// The LuCLI picocli root defines -v/--verbose as GLOBAL options and
		// consumes them wherever they sit on the command line, so the token
		// never reaches parseTestArgs() ("wheels test --verbose" forwards only
		// "test" to the module — verified live in issue 3113). The runtime
		// conveys the flag through init(verboseEnabled=...) instead, and
		// test() must honor it for --verbose to have any observable effect.
		describe("$resolveTestVerbosity (--verbose / -v consumed by the LuCLI root, issue 3113)", () => {

			it("is false for a plain run", () => {
				expect(mod.$resolveTestVerbosity(false)).toBeFalse();
			});

			it("honors the runtime verboseEnabled flag set by a root-consumed --verbose / -v", () => {
				var vmod = new cli.lucli.Module(cwd = variables.tempRoot, verboseEnabled = true);
				expect(vmod.$resolveTestVerbosity(false)).toBeTrue();
			});

			it("honors a --verbose token that does reach the module's own parser", () => {
				expect(mod.$resolveTestVerbosity(true)).toBeTrue();
			});

		});

	}

	/**
	 * A TestBox result memento where every spec passed. Shaped like the
	 * JSONReporter getMemento() the CLI deserializes from /wheels/app|core/tests.
	 */
	private struct function $passingResult() {
		return {
			totalPass: 1, totalFail: 0, totalError: 0, totalDuration: 12,
			bundleStats: [{
				name: "tests.specs.FooSpec",
				suiteStats: [{
					name: "Foo feature",
					status: "Passed",
					specStats: [{ name: "passes a thing", status: "Passed" }],
					suiteStats: []
				}]
			}]
		};
	}

	/**
	 * A passing result whose specs carry the phase keys and SQL counts a
	 * wheels.WheelsTest bundle reports (one nested suite), plus a bundle without
	 * them and a spec that was skipped before it started.
	 */
	private struct function $timedResult() {
		return {
			totalPass: 4, totalFail: 0, totalError: 0, totalSkipped: 1, totalDuration: 1070,
			bundleStats: [{
				name: "tests.specs.models.UserSpec",
				suiteStats: [{
					name: "User",
					status: "Passed",
					specStats: [
						{
							name: "saves", status: "Passed", totalDuration: 120,
							setupMs: 80, bodyMs: 30, teardownMs: 10,
							sqlCount: 9, setupSqlCount: 6, bodySqlCount: 2, teardownSqlCount: 1
						},
						{
							name: "validates", status: "Passed", totalDuration: 400,
							setupMs: 300, bodyMs: 60, teardownMs: 40,
							sqlCount: 21, setupSqlCount: 15, bodySqlCount: 4, teardownSqlCount: 2
						},
						{ name: "is pending", status: "Skipped", totalDuration: 0 }
					],
					suiteStats: [{
						name: "callbacks",
						status: "Passed",
						specStats: [{
							name: "runs beforeSave", status: "Passed", totalDuration: 250,
							setupMs: 100, bodyMs: 100, teardownMs: 50,
							sqlCount: 5, setupSqlCount: 3, bodySqlCount: 1, teardownSqlCount: 1
						}],
						suiteStats: []
					}]
				}]
			}, {
				name: "tests.specs.LegacySpec",
				suiteStats: [{
					name: "Legacy",
					status: "Passed",
					specStats: [{ name: "has no phase keys", status: "Passed", totalDuration: 300 }],
					suiteStats: []
				}]
			}]
		};
	}

	/**
	 * A result with one pass, one failure, and one error spec.
	 */
	private struct function $mixedResult() {
		return {
			totalPass: 1, totalFail: 1, totalError: 1, totalDuration: 34,
			bundleStats: [{
				name: "tests.specs.FooSpec",
				suiteStats: [{
					name: "Foo feature",
					status: "Failed",
					specStats: [
						{ name: "passes a thing", status: "Passed" },
						{ name: "fails a thing", status: "Failed", failMessage: "expected true to be false" },
						{ name: "errors a thing", status: "Error", error: { message: "boom NPE" } }
					],
					suiteStats: []
				}]
			}]
		};
	}

	/**
	 * A result with a single failure carrying the given fail message — used
	 * to exercise annotation message encoding.
	 */
	private struct function $failingResult(required string failMessage) {
		return {
			totalPass: 0, totalFail: 1, totalError: 0, totalDuration: 5,
			bundleStats: [{
				name: "tests.specs.FooSpec",
				suiteStats: [{
					name: "Foo feature",
					status: "Failed",
					specStats: [{ name: "fails a thing", status: "Failed", failMessage: arguments.failMessage }],
					suiteStats: []
				}]
			}]
		};
	}

	/**
	 * Build an isolated temp project rooted under /tmp so each spec can
	 * lay down its own config/settings.cfm and .env without polluting the
	 * suite-level fixture. Returns the temp root path.
	 */
	private string function $scaffold(
		string settingsBody = "",
		string envBody = ""
	) {
		var tempBase = getTempDirectory() & "wheels-cli-resolver-" & createUUID();
		directoryCreate(tempBase & "/config", true, true);
		directoryCreate(tempBase & "/vendor/wheels", true, true);

		var nl = chr(10);
		var settingsContent = "<cfscript>" & nl & arguments.settingsBody & nl & "</cfscript>" & nl;
		fileWrite(tempBase & "/config/settings.cfm", settingsContent);

		if (Len(arguments.envBody)) {
			fileWrite(tempBase & "/.env", arguments.envBody & nl);
		}

		return tempBase;
	}

	private void function $tearDown(required string tempRoot) {
		if (Len(arguments.tempRoot) > 10 && directoryExists(arguments.tempRoot)) {
			directoryDelete(arguments.tempRoot, true);
		}
	}

}
