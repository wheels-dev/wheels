/**
 * wheels.wheelstest.dbtemplate strategies, and the parts of DatabaseTemplate
 * that talk to a real database.
 *
 * The first two blocks need no database. The last one runs against the suite's
 * own datasource: which strategy it resolves to is asserted on every database,
 * the manifest round trip runs on SQLite and PostgreSQL, and each clone path
 * runs only on its own database and is skipped (not passed) everywhere else.
 *
 * The clone specs never touch the suite's database: SQLite copies it to a
 * uniquely named file beside it, PostgreSQL copies a scratch database made from
 * template0. Both remove what they created.
 */
component extends="wheels.WheelsTest" {

	function beforeAll() {
		variables.ds = application.wheels.dataSourceName;
		// The migrator's own adapter name for the suite's datasource, read without
		// going through the component under test.
		variables.dbType = CreateObject("component", "wheels.migrator.Base").$getDBType();
		// RustCFML runs the suite on SQLite too, but the statements these specs send
		// (VACUUM INTO, the manifest table) have not been run on it.
		variables.isRustCFML = application.wo.$engineAdapter().isRustCFML();
	}

	function uniqueSuffix() {
		return LCase(Left(Replace(CreateUUID(), "-", "", "all"), 12));
	}

	function inUseErrorType(required any strategy, required string targetPath) {
		var state = {type = ""};
		try {
			arguments.strategy.$assertTargetNotInUse(targetPath = arguments.targetPath);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function cloneErrorType(required any strategy, required string templateName, required string target) {
		var state = {type = ""};
		try {
			arguments.strategy.cloneDatabase(
				dataSource = variables.ds,
				templateName = arguments.templateName,
				target = arguments.target
			);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	// Zero-argument $-calls stay in plain functions, out of the spec closures
	// (cross-engine invariant 16b).
	function resolveSuiteStrategy() {
		var suiteTemplate = new wheels.wheelstest.DatabaseTemplate(dataSource = variables.ds);
		var state = {name = "", type = ""};
		try {
			var resolved = suiteTemplate.$strategy();
			state.name = resolved.strategyName();
		} catch (any e) {
			state.type = e.type;
		}
		return state;
	}

	function recordedIn(required any subject) {
		return arguments.subject.$readRecorded();
	}

	function dropManifestTable() {
		try {
			QueryExecute("DROP TABLE IF EXISTS wheels_test_template_manifest", [], {datasource = variables.ds});
		} catch (any e) {
			// Nothing to drop.
		}
	}

	function dropDatabase(required string name) {
		try {
			QueryExecute('DROP DATABASE IF EXISTS "' & arguments.name & '"', [], {datasource = variables.ds});
		} catch (any e) {
			// Best-effort cleanup of a scratch database.
		}
	}

	function removeCloneFiles(required string targetPath) {
		for (var suffix in ["", "-wal", "-shm", "-journal"]) {
			if (FileExists(arguments.targetPath & suffix)) {
				FileDelete(arguments.targetPath & suffix);
			}
		}
	}

	// The first 15 bytes of a file, Base64-encoded (15 bytes are exactly 20 characters).
	// A SQLite database starts with the text "SQLite format 3", which is
	// U1FMaXRlIGZvcm1hdCAz. ToBase64() rather than BinaryEncode(..., "hex"): on BoxLang
	// the hex form of this check failed with "String cannot be cast to [B".
	function fileHeaderBase64(required string path) {
		return Left(ToBase64(FileReadBinary(arguments.path)), 20);
	}

	function run() {

		describe("SQLiteStrategy file handling", function() {

			var ctx = {root = ""};

			beforeEach(function() {
				variables.sqlite = new wheels.wheelstest.dbtemplate.SQLiteStrategy();
				ctx.root = $tempPath("wheels-dbtemplate-sqlite-" & CreateUUID());
				DirectoryCreate(ctx.root);
			});

			afterEach(function() {
				$removeTree(ctx.root);
			});

			it("splits a database file path into directory, base name and extension", function() {
				var parts = variables.sqlite.$pathParts(filePath = "/var/data/test_template.sqlite");
				expect(parts.fileName).toBe("test_template.sqlite");
				expect(parts.baseName).toBe("test_template");
				expect(parts.extension).toBe("sqlite");
				expect(parts.directory & parts.fileName).toBe("/var/data/test_template.sqlite");
			});

			it("handles a file without an extension", function() {
				var parts = variables.sqlite.$pathParts(filePath = "/var/data/test_template");
				expect(parts.baseName).toBe("test_template");
				expect(parts.extension).toBe("");
			});

			it("puts a clone next to the template with the same extension", function() {
				var parts = variables.sqlite.$pathParts(filePath = "/var/data/test_template.sqlite");
				expect(variables.sqlite.$targetPath(parts = parts, target = "test_2")).toBe("/var/data/test_2.sqlite");
				var bare = variables.sqlite.$pathParts(filePath = "/var/data/test_template");
				expect(variables.sqlite.$targetPath(parts = bare, target = "test_2")).toBe("/var/data/test_2");
			});

			it("refuses a clone name that could leave the template's directory", function() {
				expect(function() {
					var parts = variables.sqlite.$pathParts(filePath = "/var/data/test_template.sqlite");
					variables.sqlite.$targetPath(parts = parts, target = "../outside");
				}).toThrow("Wheels.TestDatabaseTemplateInvalidName");
			});

			it("refuses a target that has a journal or WAL file next to it", function() {
				var targetPath = ctx.root & "/test_2.sqlite";
				expect(inUseErrorType(variables.sqlite, targetPath)).toBe("");
				FileWrite(targetPath & "-wal", CharsetDecode("x", "utf-8"));
				expect(inUseErrorType(variables.sqlite, targetPath)).toBe("Wheels.TestDatabaseTemplateBusy");
				FileDelete(targetPath & "-wal");
				FileWrite(targetPath & "-journal", CharsetDecode("x", "utf-8"));
				expect(inUseErrorType(variables.sqlite, targetPath)).toBe("Wheels.TestDatabaseTemplateBusy");
				FileDelete(targetPath & "-journal");
				FileWrite(targetPath & "-shm", CharsetDecode("x", "utf-8"));
				expect(inUseErrorType(variables.sqlite, targetPath)).toBe("Wheels.TestDatabaseTemplateBusy");
			});

		});

		describe("PostgreSQLStrategy error classification", function() {

			beforeEach(function() {
				variables.postgres = new wheels.wheelstest.dbtemplate.PostgreSQLStrategy();
			});

			it("recognizes PostgreSQL refusing to copy or drop a database that is in use", function() {
				var copyRefused = {
					message = 'ERROR: source database "myapp_test_template" is being accessed by other users',
					detail = "Detail: There is 1 other session using the database."
				};
				var dropRefused = {
					message = 'ERROR: database "myapp_test_2" is being accessed by other users',
					detail = ""
				};
				var byState = {message = "localized message", detail = "", sqlState = "55006"};
				expect(variables.postgres.isBusyError(copyRefused)).toBeTrue();
				expect(variables.postgres.isBusyError(dropRefused)).toBeTrue();
				expect(variables.postgres.isBusyError(byState)).toBeTrue();
			});

			it("leaves every other error alone", function() {
				var denied = {message = "ERROR: permission denied to create database", detail = "", sqlState = "42501"};
				var plain = {message = "ERROR: syntax error at or near TEMPLATE", detail = ""};
				expect(variables.postgres.isBusyError(denied)).toBeFalse();
				expect(variables.postgres.isBusyError(plain)).toBeFalse();
			});

			it("refuses names that are not plain identifiers before running anything", function() {
				expect(cloneErrorType(variables.postgres, "myapp_test_template", 'x"; DROP DATABASE postgres; --'))
					.toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(cloneErrorType(variables.postgres, "myapp test template", "myapp_test_2"))
					.toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(cloneErrorType(variables.postgres, "myapp_test_template", "MYAPP_TEST_TEMPLATE"))
					.toBe("Wheels.TestDatabaseTemplateInvalidName");
			});

		});

		describe("DatabaseTemplate against the suite's database", function() {

			it("resolves a clone strategy for SQLite and PostgreSQL and a typed error for everything else", function() {
				var state = resolveSuiteStrategy();
				if (Compare(variables.dbType, "SQLite") == 0) {
					expect(state.name).toBe("sqlite");
				} else if (Compare(variables.dbType, "PostgreSQL") == 0) {
					expect(state.name).toBe("postgresql");
				} else {
					expect(state.type).toBe("Wheels.TestDatabaseTemplateUnsupported", "database " & variables.dbType);
				}
			});

			it("stores the manifest in the database and reads it back unchanged", function() {
				if (!ListFindNoCase("SQLite,PostgreSQL", variables.dbType)) {
					skip("The manifest table is only used on SQLite and PostgreSQL.");
				}
				if (variables.isRustCFML) {
					skip("Not verified on RustCFML.");
				}
				var suiteTemplate = new wheels.wheelstest.DatabaseTemplate(dataSource = variables.ds);
				var first = {};
				first["name"] = "20240101000000_create_users.cfc";
				first["hash"] = LCase(Hash("users", "SHA-256"));
				var second = {};
				second["name"] = "20240102000000_add_posts.cfc";
				second["hash"] = LCase(Hash("posts", "SHA-256"));
				var manifest = suiteTemplate.$buildManifest(entries = [first, second]);
				dropManifestTable();
				try {
					var absent = recordedIn(suiteTemplate);
					expect(absent.exists).toBeFalse();
					expect(absent.state).toBe("");

					suiteTemplate.$storeManifest(manifest = manifest, state = "building");
					var building = recordedIn(suiteTemplate);
					expect(building.exists).toBeTrue();
					expect(building.state).toBe("building");

					suiteTemplate.$storeManifest(manifest = manifest, state = "ready");
					var ready = recordedIn(suiteTemplate);
					expect(ready.state).toBe("ready");
					expect(suiteTemplate.compareManifests(recorded = ready.manifest, current = manifest).status).toBe("unchanged");
					expect(suiteTemplate.$readCombined(dataSource = variables.ds)).toBe(manifest.combined);
				} finally {
					dropManifestTable();
				}
			});

			it("copies a SQLite database file, replaces an existing copy and refuses one that is in use", function() {
				if (Compare(variables.dbType, "SQLite") != 0) {
					skip("SQLite only: the suite runs against " & variables.dbType & ".");
				}
				if (variables.isRustCFML) {
					skip("Not verified on RustCFML.");
				}
				var strategy = new wheels.wheelstest.dbtemplate.SQLiteStrategy();
				var sourceFile = strategy.databaseFile(dataSource = variables.ds);
				expect(FileExists(sourceFile)).toBeTrue();
				var parts = strategy.$pathParts(filePath = sourceFile);
				expect(strategy.databaseName(dataSource = variables.ds)).toBe(parts.baseName);
				expect(strategy.objectCount(dataSource = variables.ds)).toBeGT(0);

				var target = "wheelstplspec" & uniqueSuffix();
				var targetPath = strategy.$targetPath(parts = parts, target = target);
				try {
					var created = strategy.cloneDatabase(dataSource = variables.ds, templateName = parts.baseName, target = target);
					expect(created.path).toBe(targetPath);
					expect(created.replaced).toBeFalse();
					expect(FileExists(targetPath)).toBeTrue();
					expect(Compare(fileHeaderBase64(targetPath), "U1FMaXRlIGZvcm1hdCAz")).toBe(0);

					var replaced = strategy.cloneDatabase(dataSource = variables.ds, templateName = parts.baseName, target = target);
					expect(replaced.replaced).toBeTrue();
					expect(Compare(fileHeaderBase64(targetPath), "U1FMaXRlIGZvcm1hdCAz")).toBe(0);

					FileWrite(targetPath & "-wal", CharsetDecode("x", "utf-8"));
					expect(cloneErrorType(strategy, parts.baseName, target)).toBe("Wheels.TestDatabaseTemplateBusy");
				} finally {
					removeCloneFiles(targetPath);
				}
			});

			it("copies a PostgreSQL database with CREATE DATABASE ... TEMPLATE and replaces an existing copy", function() {
				if (Compare(variables.dbType, "PostgreSQL") != 0) {
					skip("PostgreSQL only: the suite runs against " & variables.dbType & ".");
				}
				var privilege = QueryExecute(
					"SELECT CASE WHEN rolcreatedb OR rolsuper THEN 1 ELSE 0 END AS can_create FROM pg_roles WHERE rolname = current_user",
					[],
					{datasource = variables.ds}
				);
				if (!Val(privilege.can_create[1])) {
					skip("The suite's PostgreSQL role cannot create databases.");
				}
				var strategy = new wheels.wheelstest.dbtemplate.PostgreSQLStrategy();
				expect(Len(strategy.databaseName(dataSource = variables.ds))).toBeGT(0);
				expect(strategy.objectCount(dataSource = variables.ds)).toBeGT(0);

				var suffix = uniqueSuffix();
				var templateName = "wheelstpl_" & suffix & "_template";
				var target = "wheelstpl_" & suffix & "_1";
				try {
					// template0 never has connections, so making the scratch template cannot be refused.
					QueryExecute('CREATE DATABASE "' & templateName & '" TEMPLATE template0', [], {datasource = variables.ds});
					expect(strategy.$databaseExists(dataSource = variables.ds, databaseName = target)).toBeFalse();

					var created = strategy.cloneDatabase(dataSource = variables.ds, templateName = templateName, target = target);
					expect(created.replaced).toBeFalse();
					expect(strategy.$databaseExists(dataSource = variables.ds, databaseName = target)).toBeTrue();

					var replaced = strategy.cloneDatabase(dataSource = variables.ds, templateName = templateName, target = target);
					expect(replaced.replaced).toBeTrue();
					expect(strategy.$databaseExists(dataSource = variables.ds, databaseName = target)).toBeTrue();
				} finally {
					dropDatabase(target);
					dropDatabase(templateName);
				}
			});

		});

	}

}
