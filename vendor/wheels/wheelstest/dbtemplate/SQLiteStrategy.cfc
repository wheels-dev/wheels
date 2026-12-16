/**
 * SQLite strategy for the test database template
 * (`wheels.wheelstest.DatabaseTemplate`).
 *
 * A SQLite database is one file, so a clone is a copy of the template's file
 * under another name in the same directory: `db/test_template.sqlite` becomes
 * `db/test_2.sqlite`.
 *
 * The copy is taken with `VACUUM INTO`, run through the template's own
 * datasource. SQLite writes a transactionally consistent snapshot, whichever
 * journal mode the template uses and whatever its `-wal` file still holds, so
 * the template's sidecar files never have to be copied or reasoned about.
 *
 * The target is the delicate side. No CFML engine can list or close the
 * connections its pool holds on a file, so this strategy cannot prove that
 * nothing has the target open. It does what can be done from here:
 *
 *   - It refuses (`Wheels.TestDatabaseTemplateBusy`) when the target has a
 *     `-journal`, `-wal` or `-shm` file next to it. Those exist while a write
 *     transaction or a WAL connection is open, or after a crash. Replacing the
 *     database beside one would let SQLite replay it into the new file.
 *   - It overwrites the target in place instead of renaming a new file over it.
 *     A connection that already has the file open keeps reading the same file,
 *     and SQLite re-reads a database whose header changed since its last
 *     transaction. A rename would leave that connection on the old, deleted
 *     file with no error.
 *
 * `DatabaseTemplate.cloneTo(verifyDataSource = ...)` adds the check this
 * component cannot make: it reads the manifest back through the datasource the
 * tests will use.
 */
component extends="wheels.wheelstest.dbtemplate.BaseStrategy" output="false" {

	public string function strategyName() {
		return "sqlite";
	}

	/**
	 * Absolute path of the database file behind a datasource, as SQLite reports
	 * it. Throws `Wheels.TestDatabaseTemplateUnsupported` for an in-memory or
	 * temporary database, which has no file to copy.
	 */
	public string function databaseFile(required string dataSource) {
		local.rows = QueryExecute("PRAGMA database_list", [], {datasource = arguments.dataSource});
		local.rv = "";
		for (local.i = 1; local.i <= local.rows.recordCount; local.i++) {
			if (CompareNoCase(local.rows["name"][local.i], "main") == 0) {
				local.value = local.rows["file"][local.i];
				if (!IsNull(local.value)) {
					local.rv = Trim(ToString(local.value));
				}
			}
		}
		if (!Len(local.rv)) {
			throw(
				type = "Wheels.TestDatabaseTemplateUnsupported",
				message = "The SQLite datasource '#arguments.dataSource#' is an in-memory or temporary database, which has no file to copy. Use a file database for the test database template, or fall back to migrating the test database directly."
			);
		}
		return local.rv;
	}

	/**
	 * The database name: the file's base name without its extension
	 * (`db/test_template.sqlite` is `test_template`).
	 */
	public string function databaseName(required string dataSource) {
		local.parts = $pathParts(databaseFile(dataSource = arguments.dataSource));
		return local.parts.baseName;
	}

	/**
	 * Number of tables and views in the database, SQLite's own bookkeeping
	 * tables aside.
	 */
	public numeric function objectCount(required string dataSource) {
		local.rows = QueryExecute(
			"SELECT COUNT(*) AS object_count FROM sqlite_master WHERE type IN ('table', 'view') AND substr(name, 1, 7) <> 'sqlite_'",
			[],
			{datasource = arguments.dataSource}
		);
		return Val(local.rows.object_count[1]);
	}

	/**
	 * Drops every view and table. Tables are dropped in passes: with foreign key
	 * enforcement on, a parent table cannot go before the rows that reference it,
	 * so a table that fails is retried after the others. Throws
	 * `Wheels.TestDatabaseTemplateResetFailed` when a whole pass drops nothing.
	 */
	public void function reset(required string dataSource) {
		for (local.viewName in $objectNames(dataSource = arguments.dataSource, objectType = "view")) {
			QueryExecute("DROP VIEW IF EXISTS " & $quoteIdentifier(local.viewName), [], {datasource = arguments.dataSource});
		}
		local.remaining = $objectNames(dataSource = arguments.dataSource, objectType = "table");
		while (ArrayLen(local.remaining)) {
			local.failed = [];
			for (local.tableName in local.remaining) {
				if (!$dropTable(dataSource = arguments.dataSource, tableName = local.tableName)) {
					ArrayAppend(local.failed, local.tableName);
				}
			}
			if (ArrayLen(local.failed) == ArrayLen(local.remaining)) {
				throw(
					type = "Wheels.TestDatabaseTemplateResetFailed",
					message = "Could not drop #ArrayLen(local.failed)# table(s) from the SQLite test database template. Delete the template's database file and prepare it again."
				);
			}
			local.remaining = local.failed;
		}
	}

	/**
	 * Creates or replaces `<directory>/<target>.<extension>` as a copy of the
	 * database behind `dataSource`.
	 *
	 * @dataSource       The template's datasource.
	 * @templateName     The template's database name (unused: the file is read from the datasource).
	 * @target           Base name of the copy; letters, digits and underscores.
	 * @adminDataSource  Unused by SQLite.
	 * @return           {path, replaced}
	 */
	public struct function cloneDatabase(
		required string dataSource,
		required string templateName,
		required string target,
		string adminDataSource = ""
	) {
		validateName(name = arguments.target, label = "clone target name");
		local.parts = $pathParts(databaseFile(dataSource = arguments.dataSource));
		validateName(name = local.parts.baseName, label = "template database file name");
		local.targetPath = $targetPath(parts = local.parts, target = arguments.target);
		if (CompareNoCase(arguments.target, local.parts.baseName) == 0) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidName",
				message = "A clone target cannot be the template database itself."
			);
		}
		$assertTargetNotInUse(targetPath = local.targetPath);
		local.replaced = FileExists(local.targetPath);
		local.snapshotPath = local.targetPath & ".clone-" & LCase(Replace(CreateUUID(), "-", "", "all"));
		try {
			// A single-quoted SQL string: the directory comes from SQLite itself, the
			// target name is allowlisted, and any quote in the directory is doubled.
			QueryExecute(
				"VACUUM INTO '" & Replace(local.snapshotPath, "'", "''", "all") & "'",
				[],
				{datasource = arguments.dataSource}
			);
			// In place, not a rename: see the component comment.
			FileWrite(local.targetPath, FileReadBinary(local.snapshotPath));
		} finally {
			$deleteIfExists(path = local.snapshotPath);
		}
		return {path = local.targetPath, replaced = local.replaced};
	}

	/**
	 * Splits a database file path into `{directory, fileName, baseName, extension}`.
	 * `directory` keeps its trailing separator. Plain string handling, so the
	 * result does not depend on how an engine resolves paths.
	 */
	public struct function $pathParts(required string filePath) {
		local.rv = {directory = "", fileName = "", baseName = "", extension = ""};
		local.rv.fileName = $fileNameOf(path = arguments.filePath);
		// Left(str, 0) throws on Lucee 7 (cross-engine invariant 8).
		local.directoryLength = Len(arguments.filePath) - Len(local.rv.fileName);
		if (local.directoryLength > 0) {
			local.rv.directory = Left(arguments.filePath, local.directoryLength);
		}
		local.rv.baseName = local.rv.fileName;
		if (ListLen(local.rv.fileName, ".") > 1) {
			local.rv.extension = ListLast(local.rv.fileName, ".");
			local.baseLength = Len(local.rv.fileName) - Len(local.rv.extension) - 1;
			local.rv.baseName = local.baseLength > 0 ? Left(local.rv.fileName, local.baseLength) : "";
		}
		return local.rv;
	}

	/**
	 * Path of a clone: the template's directory and extension, the target's name.
	 */
	public string function $targetPath(required struct parts, required string target) {
		validateName(name = arguments.target, label = "clone target name");
		local.rv = arguments.parts.directory & arguments.target;
		if (Len(arguments.parts.extension)) {
			validateName(name = arguments.parts.extension, label = "database file extension");
			local.rv &= "." & arguments.parts.extension;
		}
		return local.rv;
	}

	/**
	 * Throws `Wheels.TestDatabaseTemplateBusy` when a journal or WAL file sits
	 * next to the target.
	 */
	public void function $assertTargetNotInUse(required string targetPath) {
		for (local.suffix in ["-journal", "-wal", "-shm"]) {
			if (FileExists(arguments.targetPath & local.suffix)) {
				throw(
					type = "Wheels.TestDatabaseTemplateBusy",
					message = "The SQLite database '#$fileNameOf(path = arguments.targetPath)#' has a '#local.suffix#' file next to it, so a connection has it open or a process using it crashed. Stop whatever is using it (or delete the leftover file after a crash) and clone again."
				);
			}
		}
	}

	/**
	 * Names of the tables or views in the database, SQLite's own aside.
	 */
	public array function $objectNames(required string dataSource, required string objectType) {
		local.rows = QueryExecute(
			"SELECT name FROM sqlite_master WHERE type = :objectType AND substr(name, 1, 7) <> 'sqlite_' ORDER BY name",
			{objectType = {value = arguments.objectType, cfsqltype = "cf_sql_varchar"}},
			{datasource = arguments.dataSource}
		);
		local.rv = [];
		for (local.i = 1; local.i <= local.rows.recordCount; local.i++) {
			ArrayAppend(local.rv, ToString(local.rows["name"][local.i]));
		}
		return local.rv;
	}

	/**
	 * Drops one table; false when SQLite refuses (a foreign key still points at it).
	 */
	public boolean function $dropTable(required string dataSource, required string tableName) {
		try {
			QueryExecute("DROP TABLE IF EXISTS " & $quoteIdentifier(arguments.tableName), [], {datasource = arguments.dataSource});
			return true;
		} catch (any e) {
			return false;
		}
	}

	/**
	 * The last segment of a path, whichever separator it uses.
	 */
	public string function $fileNameOf(required string path) {
		return ListLast(Replace(arguments.path, "\", "/", "all"), "/");
	}

	public void function $deleteIfExists(required string path) {
		if (FileExists(arguments.path)) {
			FileDelete(arguments.path);
		}
	}

}
