/**
 * PostgreSQL strategy for the test database template
 * (`wheels.wheelstest.DatabaseTemplate`).
 *
 * A clone is `CREATE DATABASE <target> TEMPLATE <template>`, which copies the
 * template's files on the server instead of replaying its schema.
 *
 * PostgreSQL only copies a database that nobody else is connected to: the
 * statement fails when another session is on the template (the session that
 * issues it does not count). That, and a target that is still in use when it
 * has to be dropped first, are reported as `Wheels.TestDatabaseTemplateBusy`
 * with the server's own message kept in `detail`. This strategy never
 * terminates other sessions.
 *
 * Neither statement can run inside a transaction block, so do not call
 * `cloneDatabase()` from inside `transaction {}`.
 *
 * Only PostgreSQL itself is supported. YugabyteDB and CockroachDB are reached
 * through PostgreSQL-compatible drivers but are not assumed to copy a database
 * this way; `DatabaseTemplate.strategyName()` turns them away before this
 * component is created.
 */
component extends="wheels.wheelstest.dbtemplate.BaseStrategy" output="false" {

	public string function strategyName() {
		return "postgresql";
	}

	/**
	 * Name of the database the datasource is connected to.
	 */
	public string function databaseName(required string dataSource) {
		local.rows = QueryExecute(
			"SELECT current_database() AS database_name",
			[],
			{datasource = arguments.dataSource}
		);
		return ToString(local.rows.database_name[1]);
	}

	/**
	 * Number of tables, views, sequences and foreign tables outside the system
	 * schemas.
	 */
	public numeric function objectCount(required string dataSource) {
		local.rows = QueryExecute(
			"SELECT COUNT(*) AS object_count FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace"
				& " WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')"
				& " AND ns.nspname <> 'information_schema' AND substr(ns.nspname, 1, 3) <> 'pg_'",
			[],
			{datasource = arguments.dataSource}
		);
		return Val(local.rows.object_count[1]);
	}

	/**
	 * Drops every schema outside the system ones, with all it holds, and
	 * recreates an empty `public`. This is what a fresh `CREATE DATABASE` leaves,
	 * minus anything the server's own template database would add: an extension
	 * the migrations rely on has to be created by a migration.
	 */
	public void function reset(required string dataSource) {
		local.rows = QueryExecute(
			"SELECT nspname FROM pg_namespace WHERE nspname <> 'information_schema' AND substr(nspname, 1, 3) <> 'pg_' ORDER BY nspname",
			[],
			{datasource = arguments.dataSource}
		);
		local.schemas = [];
		for (local.i = 1; local.i <= local.rows.recordCount; local.i++) {
			ArrayAppend(local.schemas, ToString(local.rows["nspname"][local.i]));
		}
		for (local.schemaName in local.schemas) {
			QueryExecute(
				"DROP SCHEMA IF EXISTS " & $quoteIdentifier(local.schemaName) & " CASCADE",
				[],
				{datasource = arguments.dataSource}
			);
		}
		QueryExecute("CREATE SCHEMA IF NOT EXISTS public", [], {datasource = arguments.dataSource});
	}

	/**
	 * Creates or replaces the database `target` as a copy of `templateName`.
	 *
	 * @dataSource       The template's datasource.
	 * @templateName     Name of the template database.
	 * @target           Name of the copy; letters, digits and underscores.
	 * @adminDataSource  Datasource that issues the statements. Defaults to the
	 *                   template's own, whose session PostgreSQL does not count
	 *                   as "another user" of the template.
	 * @return           {replaced}
	 */
	public struct function cloneDatabase(
		required string dataSource,
		required string templateName,
		required string target,
		string adminDataSource = ""
	) {
		validateName(name = arguments.templateName, label = "template database name");
		validateName(name = arguments.target, label = "clone target name");
		if (CompareNoCase(arguments.target, arguments.templateName) == 0) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidName",
				message = "A clone target cannot be the template database itself."
			);
		}
		local.issuer = Len(arguments.adminDataSource) ? arguments.adminDataSource : arguments.dataSource;
		local.replaced = $databaseExists(dataSource = local.issuer, databaseName = arguments.target);
		if (local.replaced) {
			$runDatabaseStatement(
				sql = "DROP DATABASE " & $quoteIdentifier(arguments.target),
				dataSource = local.issuer,
				busyMessage = "The database '#arguments.target#' could not be replaced because other sessions are connected to it. Close them (a pooled connection of a test datasource counts) and clone again."
			);
		}
		$runDatabaseStatement(
			sql = "CREATE DATABASE " & $quoteIdentifier(arguments.target) & " TEMPLATE " & $quoteIdentifier(arguments.templateName),
			dataSource = local.issuer,
			busyMessage = "The template database '#arguments.templateName#' could not be copied because other sessions are connected to it. PostgreSQL only copies a database that nobody else is using: close the other connections to the template (a connection pool counts) and clone again."
		);
		return {replaced = local.replaced};
	}

	/**
	 * True when the error is PostgreSQL refusing to copy or drop a database that
	 * other sessions are connected to (SQLSTATE 55006, object_in_use).
	 */
	public boolean function isBusyError(required any error) {
		local.text = (arguments.error.message ?: "") & " " & (arguments.error.detail ?: "");
		if (FindNoCase("is being accessed by other users", local.text)) {
			return true;
		}
		return Compare(Trim(ToString(arguments.error.sqlState ?: "")), "55006") == 0;
	}

	public boolean function $databaseExists(required string dataSource, required string databaseName) {
		local.rows = QueryExecute(
			"SELECT datname FROM pg_database WHERE datname = :databaseName",
			{databaseName = {value = arguments.databaseName, cfsqltype = "cf_sql_varchar"}},
			{datasource = arguments.dataSource}
		);
		return local.rows.recordCount > 0;
	}

	/**
	 * Runs a CREATE/DROP DATABASE statement, turning the "in use" refusal into
	 * `Wheels.TestDatabaseTemplateBusy`. Nothing is written to `local` inside the
	 * catch (cross-engine invariant 11).
	 */
	public void function $runDatabaseStatement(
		required string sql,
		required string dataSource,
		required string busyMessage
	) {
		try {
			QueryExecute(arguments.sql, [], {datasource = arguments.dataSource});
		} catch (any e) {
			if (isBusyError(e)) {
				throw(
					type = "Wheels.TestDatabaseTemplateBusy",
					message = arguments.busyMessage,
					detail = e.message
				);
			}
			rethrow;
		}
	}

}
