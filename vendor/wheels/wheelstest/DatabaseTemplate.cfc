/**
 * Test database template: one migrated database per migration set, copied to
 * make each test database.
 *
 * App test runs bring the `<datasource>_test` schema up by replaying every
 * migration (`tests/populate.cfm` calls `migrateToLatest()`). That is paid once
 * per empty database, so every extra parallel worker database costs a full
 * replay. This component builds the schema once, in a TEMPLATE database, and
 * makes each test database a copy of it:
 *
 *   var template = new wheels.wheelstest.DatabaseTemplate(dataSource = "myapp_test_template");
 *   var prepared = template.prepare();          // unchanged | appended | rebuilt
 *   template.cloneTo(target = "myapp_test_2");  // create or replace a copy
 *
 * Nobody refreshes the template by hand. `prepare()` fingerprints the migration
 * files (name and content hash each) and compares that with the manifest stored
 * in the template:
 *
 *   unchanged  same files, same content             nothing runs
 *   appended   the recorded files are an unchanged  the migrator applies the new
 *              prefix of the current ones           files only
 *   rebuild    a recorded file changed or is gone,  the template is emptied and
 *              a new file sorts before a recorded   every migration runs again
 *              one, or the last prepare did not
 *              finish
 *
 * The manifest lives in a table inside the template database itself
 * (`wheels_test_template_manifest`), so it cannot describe a different schema
 * than the one beside it: it is dropped with the schema, cached with the
 * database, and copied into every clone.
 *
 * Migrations are run by the existing migrator (through
 * `wheels.migrator.TenantMigrator`, which points it at the template's
 * datasource for one call). Which migrations still have to run is the
 * migrator's own decision, from its versions table; the manifest only decides
 * whether the template can be trusted or has to be rebuilt.
 *
 * The copy is made by a per-database strategy (`wheels.wheelstest.dbtemplate.*`):
 * SQLite copies the database file, PostgreSQL uses `CREATE DATABASE ... TEMPLATE`.
 * Every other adapter, YugabyteDB and CockroachDB included, throws
 * `Wheels.TestDatabaseTemplateUnsupported`; callers catch it and migrate the
 * test database directly, as before.
 *
 * Safety rails, because `prepare()` and `cloneTo()` drop things:
 *   - the template database's name must end in `_template`;
 *   - a clone target must be the template's name without that suffix, or start
 *     with it plus `_` (`myapp_test`, `myapp_test_2`), so nothing outside the
 *     test databases can be named;
 *   - a template is only emptied when it carries the manifest table, or holds
 *     nothing at all.
 *
 * This is the foundation for parallel test workers. It does not run anything
 * in parallel and no runner calls it yet.
 */
component output="false" {

	variables.MANIFEST_TABLE = "wheels_test_template_manifest";
	variables.MANIFEST_FORMAT = 1;
	variables.HASH_ALGORITHM = "SHA-256";
	variables.TEMPLATE_SUFFIX = "_template";
	// The migrator's own file pattern (Migrator.getAvailableMigrations()): the
	// fingerprint covers exactly the files the migrator would run.
	variables.MIGRATION_FILE_PATTERN = "^([\d]{3,14})_([^\.]*)\.cfc$";

	/**
	 * @dataSource       Datasource of the template database. Needed by
	 *                   `prepare()` and `cloneTo()`; `fingerprint()` and
	 *                   `compareManifests()` work without it.
	 * @migrationsPath   Mapping path of the migration files, as the migrator takes it.
	 * @sqlPath          Mapping path the migrator writes SQL files to, when the app enables that.
	 * @adminDataSource  PostgreSQL only: datasource that issues CREATE/DROP
	 *                   DATABASE. Defaults to the template's own.
	 */
	public any function init(
		string dataSource = "",
		string migrationsPath = "/app/migrator/migrations/",
		string sqlPath = "/app/migrator/sql/",
		string adminDataSource = ""
	) {
		variables.dataSource = arguments.dataSource;
		variables.migrationsPath = arguments.migrationsPath;
		variables.sqlPath = arguments.sqlPath;
		variables.adminDataSource = arguments.adminDataSource;
		return this;
	}

	/**
	 * Manifest of the migration files in a directory.
	 *
	 * A pure function of the directory's contents: the same files give the same
	 * manifest on every filesystem and engine. Files are ordered as the migrator
	 * orders them (version, then name), never as the directory lists them. Only
	 * files the migrator would run are included. A directory that does not exist
	 * has no migrations.
	 *
	 * Each file's hash is the SHA-256 of the Base64 text of its bytes, so the
	 * same call works on every engine. `combined` is the SHA-256 of the
	 * `name:hash` lines.
	 *
	 * @migrationsPath  Filesystem directory holding the migration files.
	 * @return          {format, algorithm, files: [{name, hash}], combined}
	 */
	public struct function fingerprint(required string migrationsPath) {
		local.entries = [];
		if (DirectoryExists(arguments.migrationsPath)) {
			// Read the listing, build a new array: BoxLang's DirectoryList() result
			// is fixed-size and cannot be appended to (cross-engine invariant 20).
			for (local.fileName in DirectoryList(arguments.migrationsPath, false, "name", "*.cfc")) {
				if (ReFind(variables.MIGRATION_FILE_PATTERN, local.fileName)) {
					local.entry = {};
					local.entry["name"] = local.fileName;
					local.entry["hash"] = $hashFile(path = $joinPath(arguments.migrationsPath, local.fileName));
					ArrayAppend(local.entries, local.entry);
				}
			}
		}
		return $buildManifest(entries = local.entries);
	}

	/**
	 * Decides what a template with the `recorded` manifest needs to reach the
	 * `current` one.
	 *
	 * Both file lists are put in migration order first, so the order they arrive
	 * in does not matter.
	 *
	 * @recorded  Manifest stored in the template; `{}` when it has none.
	 * @current   Manifest of the migration files now (from `fingerprint()`).
	 * @return    {status, reason, newFiles, changedFiles, removedFiles, insertedFiles}
	 *            `status` is `unchanged`, `appended` (`newFiles` lists what to
	 *            apply, in order) or `rebuild` (`reason` says why).
	 */
	public struct function compareManifests(required struct recorded, required struct current) {
		local.rv = {
			status = "rebuild",
			reason = "",
			newFiles = [],
			changedFiles = [],
			removedFiles = [],
			insertedFiles = []
		};
		if (!$isManifest(arguments.current)) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidManifest",
				message = "compareManifests() needs the current manifest from fingerprint()."
			);
		}
		if (!$isManifest(arguments.recorded)) {
			local.rv.reason = "The template has no recorded manifest.";
			return local.rv;
		}
		if (
			Val(arguments.recorded.format) != Val(arguments.current.format)
			|| CompareNoCase(ToString(arguments.recorded.algorithm), ToString(arguments.current.algorithm)) != 0
		) {
			local.rv.reason = "The recorded manifest was written in another format.";
			return local.rv;
		}
		local.recordedFiles = $sortedEntries(entries = arguments.recorded.files);
		local.currentFiles = $sortedEntries(entries = arguments.current.files);

		// A recorded file that is gone, or whose content changed, was applied in a
		// form that no longer exists.
		for (local.entry in local.recordedFiles) {
			local.position = $findEntry(entries = local.currentFiles, name = local.entry.name);
			if (!local.position) {
				ArrayAppend(local.rv.removedFiles, local.entry.name);
			} else if (Compare(local.currentFiles[local.position]["hash"], local.entry["hash"]) != 0) {
				ArrayAppend(local.rv.changedFiles, local.entry.name);
			}
		}
		if (ArrayLen(local.rv.changedFiles) || ArrayLen(local.rv.removedFiles)) {
			local.rv.reason = $describeChanges(changed = local.rv.changedFiles, removed = local.rv.removedFiles);
			return local.rv;
		}

		// Every recorded file is still there, unchanged. What is new either follows
		// all of them (appended) or sorts before one that was already applied.
		local.recordedSeen = 0;
		for (local.entry in local.currentFiles) {
			if ($findEntry(entries = local.recordedFiles, name = local.entry.name)) {
				local.recordedSeen++;
			} else if (local.recordedSeen < ArrayLen(local.recordedFiles)) {
				ArrayAppend(local.rv.insertedFiles, local.entry.name);
			} else {
				ArrayAppend(local.rv.newFiles, local.entry.name);
			}
		}
		if (ArrayLen(local.rv.insertedFiles)) {
			local.rv.reason = "New migration(s) sort before migrations that were already applied: "
				& ArrayToList(local.rv.insertedFiles, ", ") & ".";
			return local.rv;
		}
		local.rv.status = ArrayLen(local.rv.newFiles) ? "appended" : "unchanged";
		return local.rv;
	}

	/**
	 * Returns `name` when it is safe to put in DDL or a file path (1-63 letters,
	 * digits and underscores); throws `Wheels.TestDatabaseTemplateInvalidName`
	 * otherwise.
	 */
	public string function validateName(required string name, string label = "database name") {
		local.rules = $nameRules();
		return local.rules.validateName(name = arguments.name, label = arguments.label);
	}

	/**
	 * The name clone targets are built from: the template's name without its
	 * `_template` suffix. Throws `Wheels.TestDatabaseTemplateInvalidName` when
	 * the template is not named that way.
	 */
	public string function cloneBaseName(required string templateName) {
		validateName(name = arguments.templateName, label = "template database name");
		local.suffixLength = Len(variables.TEMPLATE_SUFFIX);
		local.baseLength = Len(arguments.templateName) - local.suffixLength;
		if (
			local.baseLength < 1
			|| CompareNoCase(Right(arguments.templateName, local.suffixLength), variables.TEMPLATE_SUFFIX) != 0
		) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidName",
				message = "The template database is named '#arguments.templateName#'. Its name must end in #variables.TEMPLATE_SUFFIX# (for example myapp_test_template), so that the test databases copied from it can be told apart from everything else."
			);
		}
		return Left(arguments.templateName, local.baseLength);
	}

	/**
	 * Returns `target` when the template may be copied to it: the template's base
	 * name (`myapp_test`) or that name plus `_` and more (`myapp_test_2`), and
	 * never the template itself. Throws `Wheels.TestDatabaseTemplateInvalidName`
	 * otherwise.
	 */
	public string function assertCloneTarget(required string templateName, required string target) {
		local.base = cloneBaseName(templateName = arguments.templateName);
		validateName(name = arguments.target, label = "clone target name");
		local.prefix = local.base & "_";
		local.allowed = CompareNoCase(arguments.target, local.base) == 0
			|| (
				Len(arguments.target) > Len(local.prefix)
				&& CompareNoCase(Left(arguments.target, Len(local.prefix)), local.prefix) == 0
			);
		if (!local.allowed || CompareNoCase(arguments.target, arguments.templateName) == 0) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidName",
				message = "The template '#arguments.templateName#' can only be copied to '#local.base#' or to a name that starts with '#local.prefix#', and never onto itself."
			);
		}
		return arguments.target;
	}

	/**
	 * Picks the clone strategy for a database adapter.
	 *
	 * @adapterName    The migrator's adapter name for the datasource (`SQLite`,
	 *                 `PostgreSQL`, `MySQL`, ...); a `Model`/`Migrator` suffix is ignored.
	 * @serverVersion  The server's `version()` text, used to turn away databases
	 *                 that only speak the PostgreSQL protocol.
	 * @return         `sqlite` or `postgresql`. Any other adapter throws
	 *                 `Wheels.TestDatabaseTemplateUnsupported`.
	 */
	public string function strategyName(required string adapterName, string serverVersion = "") {
		local.adapter = ReReplaceNoCase(Trim(arguments.adapterName), "(Model|Migrator)$", "");
		if (CompareNoCase(local.adapter, "SQLite") == 0) {
			return "sqlite";
		}
		if (CompareNoCase(local.adapter, "PostgreSQL") == 0) {
			if (FindNoCase("-YB-", arguments.serverVersion) || FindNoCase("Yugabyte", arguments.serverVersion)) {
				$throwUnsupported(adapterLabel = "PostgreSQL adapter connected to YugabyteDB");
			}
			if (FindNoCase("Cockroach", arguments.serverVersion)) {
				$throwUnsupported(adapterLabel = "PostgreSQL adapter connected to CockroachDB");
			}
			return "postgresql";
		}
		$throwUnsupported(adapterLabel = Len(local.adapter) ? local.adapter & " adapter" : "unidentified database adapter");
		return "";
	}

	/**
	 * Brings the template database to the current migration files and records
	 * their manifest in it.
	 *
	 * Runs under an exclusive lock per template datasource. Migrations can take
	 * minutes; the caller sets the request timeout.
	 *
	 * @return  {action, applied, newFiles, reason, message, output, combined,
	 *          templateName, strategy}. `action` is `unchanged`, `appended`
	 *          or `rebuilt`; `applied` is the number of migration files run;
	 *          `output` is the migrator's own text.
	 */
	public struct function prepare() {
		local.strategy = $strategy();
		lock name="wheels_test_database_template_#variables.dataSource#" type="exclusive" timeout="1800" {
			local.rv = $prepareUnderLock(strategy = local.strategy);
		}
		return local.rv;
	}

	/**
	 * Creates or replaces the database `target` as a copy of the template.
	 *
	 * The template must have been prepared. `target` is a database name, not a
	 * datasource: for SQLite the file next to the template's with that base
	 * name, for PostgreSQL a database on the template's server.
	 *
	 * @target            Name of the copy (see `assertCloneTarget()`).
	 * @verifyDataSource  Optional datasource that is supposed to reach the copy.
	 *                    When given, the manifest is read back through it and a
	 *                    mismatch throws `Wheels.TestDatabaseTemplateStaleClone`:
	 *                    the datasource points somewhere else, or one of its
	 *                    pooled connections still serves the previous database.
	 * @return            {target, templateName, strategy, combined, replaced, verified}
	 */
	public struct function cloneTo(required string target, string verifyDataSource = "") {
		local.strategy = $strategy();
		local.templateName = validateName(
			name = local.strategy.databaseName(dataSource = variables.dataSource),
			label = "template database name"
		);
		assertCloneTarget(templateName = local.templateName, target = arguments.target);
		local.recorded = $readRecorded();
		if (Compare(local.recorded.state, "ready") != 0 || !$isManifest(local.recorded.manifest)) {
			throw(
				type = "Wheels.TestDatabaseTemplateNotPrepared",
				message = "The test database template '#local.templateName#' is not prepared. Call prepare() before cloneTo()."
			);
		}
		local.cloned = local.strategy.cloneDatabase(
			dataSource = variables.dataSource,
			templateName = local.templateName,
			target = arguments.target,
			adminDataSource = variables.adminDataSource
		);
		local.verified = false;
		if (Len(Trim(arguments.verifyDataSource))) {
			$verifyClone(
				dataSource = arguments.verifyDataSource,
				combined = local.recorded.manifest.combined,
				target = arguments.target
			);
			local.verified = true;
		}
		return {
			target = arguments.target,
			templateName = local.templateName,
			strategy = local.strategy.strategyName(),
			combined = local.recorded.manifest.combined,
			replaced = local.cloned.replaced,
			verified = local.verified
		};
	}

	// ── prepare() internals ────────────────────────────────────────────────

	/**
	 * prepare(), run while holding the template's lock.
	 */
	public struct function $prepareUnderLock(required any strategy) {
		local.templateName = validateName(
			name = arguments.strategy.databaseName(dataSource = variables.dataSource),
			label = "template database name"
		);
		cloneBaseName(templateName = local.templateName);
		local.current = fingerprint(migrationsPath = $migrationsDirectory());
		local.recorded = $readRecorded();
		local.decision = compareManifests(recorded = local.recorded.manifest, current = local.current);
		// A manifest that is not marked ready belongs to a prepare that stopped
		// half way (a failed migration, a killed request). What the template holds
		// is then unknown, whatever the file lists say.
		if (Compare(local.decision.status, "rebuild") != 0 && Compare(local.recorded.state, "ready") != 0) {
			local.decision.status = "rebuild";
			local.decision.reason = "The previous prepare did not finish.";
		}
		local.rv = {
			action = "unchanged",
			applied = 0,
			newFiles = local.decision.newFiles,
			reason = local.decision.reason,
			message = "Test database template is up to date.",
			output = "",
			combined = local.current.combined,
			templateName = local.templateName,
			strategy = arguments.strategy.strategyName()
		};
		if (Compare(local.decision.status, "unchanged") == 0) {
			return local.rv;
		}
		if (Compare(local.decision.status, "appended") == 0) {
			$storeManifest(manifest = local.recorded.manifest, state = "building");
			local.rv.output = $migrate();
			$storeManifest(manifest = local.current, state = "ready");
			local.rv.action = "appended";
			local.rv.applied = ArrayLen(local.decision.newFiles);
			local.rv.message = "Test database template: applied #local.rv.applied# new migration(s).";
			return local.rv;
		}
		$emptyTemplate(strategy = arguments.strategy, manifestExists = local.recorded.exists, templateName = local.templateName);
		$storeManifest(manifest = local.current, state = "building");
		local.rv.output = $migrate();
		$storeManifest(manifest = local.current, state = "ready");
		local.rv.action = "rebuilt";
		local.rv.applied = ArrayLen(local.current.files);
		local.rv.newFiles = [];
		local.rv.message = "Test database template: rebuilt from empty (#local.rv.applied# migration(s)). #local.decision.reason#";
		return local.rv;
	}

	/**
	 * Empties the template before a rebuild. Refuses a database that holds
	 * tables but not the manifest table: it was not built by this component and
	 * may be somebody's data.
	 */
	public void function $emptyTemplate(
		required any strategy,
		required boolean manifestExists,
		required string templateName
	) {
		local.objects = arguments.strategy.objectCount(dataSource = variables.dataSource);
		if (local.objects < 1) {
			return;
		}
		if (!arguments.manifestExists) {
			throw(
				type = "Wheels.TestDatabaseTemplateNotOwned",
				message = "The database '#arguments.templateName#' holds #local.objects# table(s) or view(s) but no #variables.MANIFEST_TABLE# table, so it was not built as a test database template and will not be emptied. Point the template datasource at an empty database."
			);
		}
		arguments.strategy.reset(dataSource = variables.dataSource);
	}

	/**
	 * Runs the migrator's `migrateToLatest()` against the template datasource and
	 * returns its output. The migrator reports a failed step in that output
	 * instead of throwing; here it becomes `Wheels.TestDatabaseTemplatePrepareFailed`,
	 * and the manifest stays marked as building, so the next prepare rebuilds.
	 */
	public string function $migrate() {
		local.tenantMigrator = new wheels.migrator.TenantMigrator();
		local.run = local.tenantMigrator.$runTenantAction(
			action = "latest",
			dataSource = variables.dataSource,
			migratePath = variables.migrationsPath,
			sqlPath = variables.sqlPath
		);
		if (local.run.failure.failed) {
			throw(
				type = "Wheels.TestDatabaseTemplatePrepareFailed",
				message = "Migration #local.run.failure.version# failed while preparing the test database template: #local.run.failure.error#",
				detail = local.run.output
			);
		}
		return local.run.output;
	}

	/**
	 * Filesystem directory of the migration files.
	 */
	public string function $migrationsDirectory() {
		return ExpandPath(variables.migrationsPath);
	}

	// ── manifest storage ───────────────────────────────────────────────────

	/**
	 * Reads what the template records about itself.
	 *
	 * @return  {exists, state, manifest}: `exists` is whether the manifest table
	 *          is there; `state` is `ready`, `building` or `""`; `manifest` is
	 *          `{}` when none is stored or it cannot be read.
	 */
	public struct function $readRecorded() {
		$requireDataSource();
		local.rv = {exists = false, state = "", manifest = {}};
		if (!$manifestTableExists()) {
			return local.rv;
		}
		local.rv.exists = true;
		local.rows = QueryExecute(
			"SELECT template_state, manifest_json FROM #variables.MANIFEST_TABLE# WHERE id = 1",
			[],
			{datasource = variables.dataSource}
		);
		if (local.rows.recordCount) {
			local.rv.state = Trim(ToString(local.rows.template_state[1]));
			local.rv.manifest = $parseManifest(json = ToString(local.rows.manifest_json[1]));
		}
		return local.rv;
	}

	/**
	 * Stores a manifest and its state (`building` or `ready`) as the template's
	 * single manifest row, creating the table first when it is missing.
	 */
	public void function $storeManifest(required struct manifest, required string state) {
		$requireDataSource();
		if (!$manifestTableExists()) {
			QueryExecute(
				"CREATE TABLE #variables.MANIFEST_TABLE# (id INTEGER PRIMARY KEY, template_state VARCHAR(20) NOT NULL, combined_hash VARCHAR(64) NOT NULL, manifest_json TEXT NOT NULL)",
				[],
				{datasource = variables.dataSource}
			);
		}
		QueryExecute("DELETE FROM #variables.MANIFEST_TABLE# WHERE id = 1", [], {datasource = variables.dataSource});
		QueryExecute(
			"INSERT INTO #variables.MANIFEST_TABLE# (id, template_state, combined_hash, manifest_json) VALUES (1, :templateState, :combinedHash, :manifestJson)",
			{
				templateState = {value = arguments.state, cfsqltype = "cf_sql_varchar"},
				combinedHash = {value = $manifestCombined(arguments.manifest), cfsqltype = "cf_sql_varchar"},
				manifestJson = {value = SerializeJSON(arguments.manifest), cfsqltype = "cf_sql_longvarchar"}
			},
			{datasource = variables.dataSource}
		);
	}

	/**
	 * True when the manifest table exists. A zero-row probe, as the migrator
	 * probes its own tables.
	 */
	public boolean function $manifestTableExists() {
		try {
			QueryExecute(
				"SELECT 1 FROM #variables.MANIFEST_TABLE# WHERE 1=0",
				[],
				{datasource = variables.dataSource}
			);
			return true;
		} catch (any e) {
			return false;
		}
	}

	/**
	 * Reads the manifest back through the datasource that should reach a clone
	 * and compares its combined hash with the template's.
	 */
	public void function $verifyClone(required string dataSource, required string combined, required string target) {
		local.seen = $readCombined(dataSource = arguments.dataSource);
		if (Compare(local.seen, arguments.combined) != 0) {
			throw(
				type = "Wheels.TestDatabaseTemplateStaleClone",
				message = "The datasource '#arguments.dataSource#' does not serve the copy just made in '#arguments.target#'. Either it points at another database, or one of its pooled connections still has the previous database open: restart the server (or wait for the pool to let go) and clone again."
			);
		}
	}

	/**
	 * Combined hash stored in the manifest table behind a datasource; `""` when
	 * it cannot be read.
	 */
	public string function $readCombined(required string dataSource) {
		var seen = {combined = ""};
		try {
			local.rows = QueryExecute(
				"SELECT combined_hash FROM #variables.MANIFEST_TABLE# WHERE id = 1",
				[],
				{datasource = arguments.dataSource}
			);
			if (local.rows.recordCount) {
				seen.combined = Trim(ToString(local.rows.combined_hash[1]));
			}
		} catch (any e) {
			// No manifest table behind this datasource: reported as a mismatch.
		}
		return seen.combined;
	}

	// ── manifest helpers ───────────────────────────────────────────────────

	/**
	 * Builds a manifest from `{name, hash}` entries, in migration order.
	 */
	public struct function $buildManifest(required array entries) {
		local.files = $sortedEntries(entries = arguments.entries);
		local.lines = [];
		for (local.entry in local.files) {
			ArrayAppend(local.lines, local.entry.name & ":" & local.entry["hash"]);
		}
		local.rv = {};
		local.rv["format"] = variables.MANIFEST_FORMAT;
		local.rv["algorithm"] = variables.HASH_ALGORITHM;
		local.rv["files"] = local.files;
		local.rv["combined"] = LCase(Hash(ArrayToList(local.lines, Chr(10)), variables.HASH_ALGORITHM, "utf-8"));
		return local.rv;
	}

	/**
	 * Copies `{name, hash}` entries into a new array in migration order: by
	 * version as the migrator compares versions, then by file name. The
	 * comparator only reads its two arguments.
	 */
	public array function $sortedEntries(required array entries) {
		local.items = [];
		for (local.entry in arguments.entries) {
			local.item = {};
			local.item.name = ToString(local.entry.name);
			local.item.digest = LCase(ToString(local.entry["hash"]));
			local.item.version = "";
			if (ReFind(variables.MIGRATION_FILE_PATTERN, local.item.name)) {
				local.item.version = ReReplace(local.item.name, variables.MIGRATION_FILE_PATTERN, "\1");
			}
			ArrayAppend(local.items, local.item);
		}
		ArraySort(local.items, function(a, b) {
			if (Compare(a.version, b.version) != 0) {
				return Compare(a.version, b.version);
			}
			return Compare(a.name, b.name);
		});
		local.rv = [];
		for (local.item in local.items) {
			local.sorted = {};
			local.sorted["name"] = local.item.name;
			local.sorted["hash"] = local.item.digest;
			ArrayAppend(local.rv, local.sorted);
		}
		return local.rv;
	}

	/**
	 * True for a struct shaped like a manifest: format, algorithm, combined and
	 * an array of `{name, hash}` structs.
	 */
	public boolean function $isManifest(required any manifest) {
		if (
			!IsStruct(arguments.manifest)
			|| !StructKeyExists(arguments.manifest, "format")
			|| !StructKeyExists(arguments.manifest, "algorithm")
			|| !StructKeyExists(arguments.manifest, "combined")
			|| !StructKeyExists(arguments.manifest, "files")
			|| !IsArray(arguments.manifest.files)
		) {
			return false;
		}
		for (local.entry in arguments.manifest.files) {
			if (
				!IsStruct(local.entry)
				|| !StructKeyExists(local.entry, "name")
				|| !StructKeyExists(local.entry, "hash")
				|| !IsSimpleValue(local.entry.name)
				|| !IsSimpleValue(local.entry["hash"])
			) {
				return false;
			}
		}
		return true;
	}

	/**
	 * Position of the entry called `name` (exact, case-sensitive), or 0.
	 */
	public numeric function $findEntry(required array entries, required string name) {
		for (local.i = 1; local.i <= ArrayLen(arguments.entries); local.i++) {
			if (Compare(arguments.entries[local.i].name, arguments.name) == 0) {
				return local.i;
			}
		}
		return 0;
	}

	/**
	 * A stored manifest as a struct; `{}` when the text is not a JSON object.
	 */
	public struct function $parseManifest(required string json) {
		if (!IsJSON(arguments.json)) {
			return {};
		}
		local.parsed = DeserializeJSON(arguments.json);
		if (!IsStruct(local.parsed)) {
			return {};
		}
		return local.parsed;
	}

	public string function $manifestCombined(required struct manifest) {
		if (StructKeyExists(arguments.manifest, "combined") && IsSimpleValue(arguments.manifest.combined)) {
			return ToString(arguments.manifest.combined);
		}
		return "";
	}

	public string function $describeChanges(required array changed, required array removed) {
		local.parts = [];
		if (ArrayLen(arguments.changed)) {
			ArrayAppend(local.parts, "changed since they were applied: " & ArrayToList(arguments.changed, ", "));
		}
		if (ArrayLen(arguments.removed)) {
			ArrayAppend(local.parts, "removed since they were applied: " & ArrayToList(arguments.removed, ", "));
		}
		return "Migration(s) " & ArrayToList(local.parts, "; ") & ".";
	}

	// ── files and strategies ───────────────────────────────────────────────

	/**
	 * Content hash of one file. Base64 first: Hash() of a string behaves the
	 * same on every engine, Hash() of a binary value does not.
	 */
	public string function $hashFile(required string path) {
		return LCase(Hash(ToBase64(FileReadBinary(arguments.path)), variables.HASH_ALGORITHM));
	}

	public string function $joinPath(required string directory, required string fileName) {
		local.last = Right(arguments.directory, 1);
		if (local.last == "/" || local.last == "\") {
			return arguments.directory & arguments.fileName;
		}
		return arguments.directory & "/" & arguments.fileName;
	}

	/**
	 * The strategy for the template's datasource, resolved once per instance from
	 * the migrator's adapter name for it.
	 */
	public any function $strategy() {
		if (!StructKeyExists(variables, "strategyInstance")) {
			$requireDataSource();
			local.adapterName = $adapterName(dataSource = variables.dataSource);
			local.serverVersion = "";
			if (CompareNoCase(local.adapterName, "PostgreSQL") == 0) {
				local.serverVersion = $serverVersion(dataSource = variables.dataSource);
			}
			variables.strategyInstance = $newStrategy(
				name = strategyName(adapterName = local.adapterName, serverVersion = local.serverVersion)
			);
		}
		return variables.strategyInstance;
	}

	public any function $newStrategy(required string name) {
		if (Compare(arguments.name, "sqlite") == 0) {
			return new wheels.wheelstest.dbtemplate.SQLiteStrategy();
		}
		return new wheels.wheelstest.dbtemplate.PostgreSQLStrategy();
	}

	/**
	 * The migrator's adapter name for a datasource (the same probe a migration uses).
	 */
	public string function $adapterName(required string dataSource) {
		local.migratorBase = CreateObject("component", "wheels.migrator.Base");
		return local.migratorBase.$getDBType(dataSource = arguments.dataSource);
	}

	/**
	 * The server's `version()` text. YugabyteDB reports "PostgreSQL 11.2-YB-...",
	 * which is the only place it can be told from PostgreSQL.
	 */
	public string function $serverVersion(required string dataSource) {
		local.rows = QueryExecute("SELECT version() AS v", [], {datasource = arguments.dataSource});
		return ToString(local.rows.v[1]);
	}

	public any function $nameRules() {
		if (!StructKeyExists(variables, "nameRules")) {
			variables.nameRules = new wheels.wheelstest.dbtemplate.BaseStrategy();
		}
		return variables.nameRules;
	}

	public void function $requireDataSource() {
		if (!Len(Trim(variables.dataSource))) {
			throw(
				type = "Wheels.TestDatabaseTemplateNotConfigured",
				message = "No template datasource. Create the component with the datasource of the template database: new wheels.wheelstest.DatabaseTemplate(dataSource = 'myapp_test_template')."
			);
		}
	}

	public void function $throwUnsupported(required string adapterLabel) {
		throw(
			type = "Wheels.TestDatabaseTemplateUnsupported",
			message = "The test database template cannot copy a database through the #arguments.adapterLabel#: only SQLite and PostgreSQL are supported. Fall back to migrating the test database directly (migrateToLatest() from tests/populate.cfm), which works as before."
		);
	}

}
