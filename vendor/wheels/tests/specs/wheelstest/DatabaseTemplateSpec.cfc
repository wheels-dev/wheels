/**
 * wheels.wheelstest.DatabaseTemplate: the parts that need no database.
 *
 * The template is refreshed from a fingerprint of the migration files, so these
 * specs pin what the fingerprint is (deterministic, in migration order, never in
 * filesystem order) and what each difference between a recorded and a current
 * manifest means: unchanged, appended, or rebuild.
 *
 * Names go into DDL and file paths, so the allowlist and the clone-target rule
 * are pinned here too, as is which adapters get a clone strategy at all.
 */
component extends="wheels.WheelsTest" {

	function writeMigration(required string directory, required string fileName, string content = "abc") {
		// Binary, so the bytes on disk are the same on every engine (invariant 18).
		FileWrite(arguments.directory & "/" & arguments.fileName, CharsetDecode(arguments.content, "utf-8"));
	}

	function entryOf(required string name, string digest = "") {
		var rv = {};
		rv["name"] = arguments.name;
		rv["hash"] = Len(arguments.digest) ? arguments.digest : LCase(Hash(arguments.name, "SHA-256"));
		return rv;
	}

	function manifestOf(required array names) {
		var entries = [];
		for (var name in arguments.names) {
			ArrayAppend(entries, entryOf(name));
		}
		return variables.tpl.$buildManifest(entries = entries);
	}

	function fileNames(required struct manifest) {
		var rv = [];
		for (var item in arguments.manifest.files) {
			ArrayAppend(rv, item.name);
		}
		return rv;
	}

	function nameErrorType(required string name) {
		var state = {type = ""};
		try {
			variables.tpl.validateName(name = arguments.name);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function baseNameErrorType(required string templateName) {
		var state = {type = ""};
		try {
			variables.tpl.cloneBaseName(templateName = arguments.templateName);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function targetErrorType(required string templateName, required string target) {
		var state = {type = ""};
		try {
			variables.tpl.assertCloneTarget(templateName = arguments.templateName, target = arguments.target);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function strategyError(required string adapterName, string serverVersion = "") {
		var state = {type = "", message = ""};
		try {
			variables.tpl.strategyName(adapterName = arguments.adapterName, serverVersion = arguments.serverVersion);
		} catch (any e) {
			state.type = e.type;
			state.message = e.message;
		}
		return state;
	}

	function run() {

		describe("DatabaseTemplate fingerprint", function() {

			var ctx = {root = ""};

			beforeEach(function() {
				variables.tpl = new wheels.wheelstest.DatabaseTemplate();
				ctx.root = $tempPath("wheels-dbtemplate-" & CreateUUID());
				DirectoryCreate(ctx.root);
			});

			afterEach(function() {
				$removeTree(ctx.root);
			});

			it("lists the migration files with a content hash each", function() {
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users");
				writeMigration(ctx.root, "20240102000000_add_posts.cfc", "posts");
				var manifest = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(fileNames(manifest)).toBe(["20240101000000_create_users.cfc", "20240102000000_add_posts.cfc"]);
				expect(ReFind("^[0-9a-f]{64}$", manifest.files[1]["hash"])).toBe(1);
				expect(ReFind("^[0-9a-f]{64}$", manifest.files[2]["hash"])).toBe(1);
				expect(Compare(manifest.files[1]["hash"], manifest.files[2]["hash"]) != 0).toBeTrue();
				expect(ReFind("^[0-9a-f]{64}$", manifest.combined)).toBe(1);
			});

			it("hashes the file's bytes the same way on every engine", function() {
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "abc");
				var manifest = variables.tpl.fingerprint(migrationsPath = ctx.root);
				// SHA-256 of the Base64 text of the bytes "abc".
				expect(manifest.files[1]["hash"]).toBe("35d95694d3f160215db293c7899daa5907837838fb4b8119ed713e32446c1266");
				// SHA-256 of the single line "<name>:<hash>".
				expect(manifest.combined).toBe("bee6db8640d6e6e14f602fb8fcc647001caab207a58df9a883e3973d1240c00a");
			});

			it("ignores files the migrator would not run", function() {
				writeMigration(ctx.root, "20240101000000_create_users.cfc");
				writeMigration(ctx.root, "Helper.cfc");
				writeMigration(ctx.root, "12_too_few_digits.cfc");
				writeMigration(ctx.root, "20240101000000_notes.txt");
				var manifest = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(fileNames(manifest)).toBe(["20240101000000_create_users.cfc"]);
			});

			it("gives the same manifest every time", function() {
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users");
				writeMigration(ctx.root, "20240102000000_add_posts.cfc", "posts");
				var first = variables.tpl.fingerprint(migrationsPath = ctx.root);
				var second = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(second.combined).toBe(first.combined);
				expect(fileNames(second)).toBe(fileNames(first));
				expect(variables.tpl.compareManifests(recorded = first, current = second).status).toBe("unchanged");
			});

			it("does not depend on the directory or on the order files were written in", function() {
				var dirA = ctx.root & "/a";
				var dirB = ctx.root & "/b";
				DirectoryCreate(dirA);
				DirectoryCreate(dirB);
				writeMigration(dirA, "20240101000000_one.cfc", "one");
				writeMigration(dirA, "20240102000000_two.cfc", "two");
				writeMigration(dirA, "20240103000000_three.cfc", "three");
				writeMigration(dirB, "20240103000000_three.cfc", "three");
				writeMigration(dirB, "20240101000000_one.cfc", "one");
				writeMigration(dirB, "20240102000000_two.cfc", "two");
				var manifestA = variables.tpl.fingerprint(migrationsPath = dirA);
				var manifestB = variables.tpl.fingerprint(migrationsPath = dirB & "/");
				expect(manifestB.combined).toBe(manifestA.combined);
				expect(fileNames(manifestB)).toBe([
					"20240101000000_one.cfc",
					"20240102000000_two.cfc",
					"20240103000000_three.cfc"
				]);
			});

			it("orders files by version as the migrator does, then by name", function() {
				// By name alone "1000_a.cfc" sorts first; by version "100" comes before "1000".
				writeMigration(ctx.root, "1000_a.cfc");
				writeMigration(ctx.root, "100_b.cfc");
				writeMigration(ctx.root, "100_a.cfc");
				var manifest = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(fileNames(manifest)).toBe(["100_a.cfc", "100_b.cfc", "1000_a.cfc"]);
			});

			it("changes only the changed file's hash, and the combined hash", function() {
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users");
				writeMigration(ctx.root, "20240102000000_add_posts.cfc", "posts");
				var original = variables.tpl.fingerprint(migrationsPath = ctx.root);
				writeMigration(ctx.root, "20240102000000_add_posts.cfc", "posts, edited");
				var edited = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(edited.files[1]["hash"]).toBe(original.files[1]["hash"]);
				expect(Compare(edited.files[2]["hash"], original.files[2]["hash"]) != 0).toBeTrue();
				expect(Compare(edited.combined, original.combined) != 0).toBeTrue();
			});

			it("treats a missing or empty directory as no migrations", function() {
				var missingDir = variables.tpl.fingerprint(migrationsPath = ctx.root & "/does-not-exist");
				var emptyDir = variables.tpl.fingerprint(migrationsPath = ctx.root);
				expect(ArrayLen(missingDir.files)).toBe(0);
				expect(ArrayLen(emptyDir.files)).toBe(0);
				expect(missingDir.combined).toBe(emptyDir.combined);
				expect(ReFind("^[0-9a-f]{64}$", emptyDir.combined)).toBe(1);
			});

		});

		describe("DatabaseTemplate compareManifests", function() {

			beforeEach(function() {
				variables.tpl = new wheels.wheelstest.DatabaseTemplate();
			});

			it("is unchanged for the same files with the same content", function() {
				var recorded = manifestOf(["001_a.cfc", "002_b.cfc"]);
				var current = manifestOf(["001_a.cfc", "002_b.cfc"]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("unchanged");
				expect(ArrayLen(result.newFiles)).toBe(0);
			});

			it("is unchanged whatever order the file lists arrive in", function() {
				var recorded = manifestOf(["001_a.cfc", "002_b.cfc", "003_c.cfc"]);
				var current = manifestOf(["001_a.cfc", "002_b.cfc", "003_c.cfc"]);
				recorded.files = [recorded.files[3], recorded.files[1], recorded.files[2]];
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("unchanged");
			});

			it("is unchanged after the manifest has been stored as JSON and read back", function() {
				var current = manifestOf(["20240101000000_a.cfc", "20240102000000_b.cfc"]);
				var recorded = variables.tpl.$parseManifest(json = SerializeJSON(current));
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("unchanged");
			});

			it("is appended when only new files follow the recorded ones, and lists them in order", function() {
				var recorded = manifestOf(["001_a.cfc", "002_b.cfc"]);
				var current = manifestOf(["004_d.cfc", "001_a.cfc", "003_c.cfc", "002_b.cfc"]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("appended");
				expect(result.newFiles).toBe(["003_c.cfc", "004_d.cfc"]);
			});

			it("is appended when the template was built from no migrations", function() {
				var recorded = manifestOf([]);
				var current = manifestOf(["001_a.cfc"]);
				expect(variables.tpl.compareManifests(recorded = recorded, current = current).status).toBe("appended");
				expect(variables.tpl.compareManifests(recorded = recorded, current = manifestOf([])).status).toBe("unchanged");
			});

			it("is rebuild when an applied file changed", function() {
				var recorded = manifestOf(["001_a.cfc", "002_b.cfc"]);
				var current = variables.tpl.$buildManifest(entries = [
					entryOf("001_a.cfc", "0000000000000000000000000000000000000000000000000000000000000000"),
					entryOf("002_b.cfc"),
					entryOf("003_c.cfc")
				]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("rebuild");
				expect(result.changedFiles).toBe(["001_a.cfc"]);
				expect(ArrayLen(result.newFiles)).toBe(0);
				expect(result.reason).toInclude("001_a.cfc");
			});

			it("is rebuild when an applied file was removed", function() {
				var recorded = manifestOf(["001_a.cfc", "002_b.cfc"]);
				var current = manifestOf(["002_b.cfc"]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("rebuild");
				expect(result.removedFiles).toBe(["001_a.cfc"]);
				expect(result.reason).toInclude("001_a.cfc");
			});

			it("is rebuild when a new file sorts before an applied one", function() {
				var recorded = manifestOf(["001_a.cfc", "003_c.cfc"]);
				var current = manifestOf(["001_a.cfc", "002_b.cfc", "003_c.cfc"]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("rebuild");
				expect(result.insertedFiles).toBe(["002_b.cfc"]);
				expect(ArrayLen(result.newFiles)).toBe(0);
			});

			it("is rebuild when an applied file was renumbered", function() {
				var digest = "1111111111111111111111111111111111111111111111111111111111111111";
				var recorded = variables.tpl.$buildManifest(entries = [entryOf("001_a.cfc"), entryOf("002_b.cfc", digest)]);
				var current = variables.tpl.$buildManifest(entries = [entryOf("001_a.cfc"), entryOf("005_b.cfc", digest)]);
				var result = variables.tpl.compareManifests(recorded = recorded, current = current);
				expect(result.status).toBe("rebuild");
				expect(result.removedFiles).toBe(["002_b.cfc"]);
			});

			it("is rebuild when the template has no usable manifest", function() {
				var current = manifestOf(["001_a.cfc"]);
				expect(variables.tpl.compareManifests(recorded = {}, current = current).status).toBe("rebuild");
				expect(variables.tpl.compareManifests(recorded = {files = "nope"}, current = current).status).toBe("rebuild");
				var otherFormat = manifestOf(["001_a.cfc"]);
				otherFormat["format"] = 99;
				expect(variables.tpl.compareManifests(recorded = otherFormat, current = current).status).toBe("rebuild");
			});

			it("rejects a current manifest that did not come from fingerprint()", function() {
				expect(function() {
					variables.tpl.compareManifests(recorded = {}, current = {});
				}).toThrow("Wheels.TestDatabaseTemplateInvalidManifest");
			});

		});

		describe("DatabaseTemplate names", function() {

			beforeEach(function() {
				variables.tpl = new wheels.wheelstest.DatabaseTemplate();
			});

			it("accepts letters, digits and underscores", function() {
				expect(variables.tpl.validateName(name = "myapp_test_2")).toBe("myapp_test_2");
				expect(variables.tpl.validateName(name = "A1_b")).toBe("A1_b");
				expect(variables.tpl.validateName(name = RepeatString("a", 63))).toBe(RepeatString("a", 63));
			});

			it("rejects everything else", function() {
				var invalid = "Wheels.TestDatabaseTemplateInvalidName";
				expect(nameErrorType("")).toBe(invalid);
				expect(nameErrorType("my-app")).toBe(invalid);
				expect(nameErrorType("my app")).toBe(invalid);
				expect(nameErrorType("my.app")).toBe(invalid);
				expect(nameErrorType("../etc/passwd")).toBe(invalid);
				expect(nameErrorType("a/b")).toBe(invalid);
				expect(nameErrorType("a\b")).toBe(invalid);
				expect(nameErrorType("a;DROP DATABASE b")).toBe(invalid);
				expect(nameErrorType("a'b")).toBe(invalid);
				expect(nameErrorType('a"b')).toBe(invalid);
				expect(nameErrorType("myapp_test" & Chr(10))).toBe(invalid);
				expect(nameErrorType(RepeatString("a", 64))).toBe(invalid);
			});

			it("takes the clone base name from a template named *_template", function() {
				expect(variables.tpl.cloneBaseName(templateName = "myapp_test_template")).toBe("myapp_test");
				expect(variables.tpl.cloneBaseName(templateName = "test_template")).toBe("test");
			});

			it("rejects a template that is not named *_template", function() {
				var invalid = "Wheels.TestDatabaseTemplateInvalidName";
				expect(baseNameErrorType("myapp_test")).toBe(invalid);
				expect(baseNameErrorType("myapp_development")).toBe(invalid);
				expect(baseNameErrorType("_template")).toBe(invalid);
				expect(baseNameErrorType("my-app_template")).toBe(invalid);
			});

			it("allows clone targets that belong to the template", function() {
				expect(targetErrorType("myapp_test_template", "myapp_test")).toBe("");
				expect(targetErrorType("myapp_test_template", "myapp_test_2")).toBe("");
				expect(targetErrorType("myapp_test_template", "myapp_test_worker_12")).toBe("");
			});

			it("refuses clone targets outside the template's own names", function() {
				var invalid = "Wheels.TestDatabaseTemplateInvalidName";
				expect(targetErrorType("myapp_test_template", "myapp_test_template")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "MYAPP_TEST_TEMPLATE")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "myapp_development")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "myapp")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "myapp_testing")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "myapp_test_")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "postgres")).toBe(invalid);
				expect(targetErrorType("myapp_test_template", "myapp_test-2")).toBe(invalid);
				expect(targetErrorType("myapp_test", "myapp_test_2")).toBe(invalid);
			});

		});

		describe("DatabaseTemplate strategy selection", function() {

			beforeEach(function() {
				variables.tpl = new wheels.wheelstest.DatabaseTemplate();
			});

			it("copies SQLite and PostgreSQL databases", function() {
				expect(variables.tpl.strategyName(adapterName = "SQLite")).toBe("sqlite");
				expect(variables.tpl.strategyName(adapterName = "SQLiteModel")).toBe("sqlite");
				expect(variables.tpl.strategyName(
					adapterName = "PostgreSQL",
					serverVersion = "PostgreSQL 16.4 on x86_64-pc-linux-gnu, compiled by gcc, 64-bit"
				)).toBe("postgresql");
			});

			it("throws a typed error that names the adapter and the fallback for every other database", function() {
				for (var adapterName in ["MySQL", "MicrosoftSQLServer", "Oracle", "H2", "CockroachDB"]) {
					var failure = strategyError(adapterName);
					expect(failure.type).toBe("Wheels.TestDatabaseTemplateUnsupported", "adapter " & adapterName);
					expect(failure.message).toInclude(adapterName & " adapter");
					expect(failure.message).toInclude("migrating the test database directly");
				}
			});

			it("throws the same typed error when the adapter is not identified", function() {
				var failure = strategyError("");
				expect(failure.type).toBe("Wheels.TestDatabaseTemplateUnsupported");
				expect(failure.message).toInclude("unidentified");
			});

			it("does not treat YugabyteDB or CockroachDB as PostgreSQL", function() {
				var yugabyte = strategyError("PostgreSQL", "PostgreSQL 11.2-YB-2.20.1.0-b0 on x86_64-pc-linux-gnu, compiled by clang, 64-bit");
				expect(yugabyte.type).toBe("Wheels.TestDatabaseTemplateUnsupported");
				expect(yugabyte.message).toInclude("YugabyteDB");
				var cockroach = strategyError("PostgreSQL", "CockroachDB CCL v24.1.0 (x86_64-pc-linux-gnu, built 2024/05/15)");
				expect(cockroach.type).toBe("Wheels.TestDatabaseTemplateUnsupported");
				expect(cockroach.message).toInclude("CockroachDB");
			});

			it("needs a datasource before it touches a database", function() {
				expect(function() {
					variables.tpl.prepare();
				}).toThrow("Wheels.TestDatabaseTemplateNotConfigured");
				expect(function() {
					variables.tpl.cloneTo(target = "myapp_test_2");
				}).toThrow("Wheels.TestDatabaseTemplateNotConfigured");
			});

		});

	}

}
