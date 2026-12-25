component extends="wheels.databaseAdapters.Abstract" {

	variables.sqlTypes = {};
	variables.sqlTypes['biginteger'] = {name = 'BIGINT'};
	variables.sqlTypes['binary'] = {name = 'BLOB'};
	variables.sqlTypes['boolean'] = {name = 'BOOLEAN'};
	variables.sqlTypes['char'] = {name = 'CHAR', limit = 1};
	variables.sqlTypes['date'] = {name = 'DATE'};
	variables.sqlTypes['datetime'] = {name = 'TIMESTAMP'};
	variables.sqlTypes['decimal'] = {name = 'DECIMAL'};
	variables.sqlTypes['float'] = {name = 'DOUBLE'};
	variables.sqlTypes['integer'] = {name = 'INTEGER'};
	variables.sqlTypes['string'] = {name = 'VARCHAR', limit = 255};
	variables.sqlTypes['text'] = {name = 'CLOB'};
	variables.sqlTypes['time'] = {name = 'TIME'};
	variables.sqlTypes['timestamp'] = {name = 'TIMESTAMP'};
	variables.sqlTypes['uuid'] = {name = 'VARBINARY', limit = 16};
	variables.sqlTypes['uniqueidentifier'] = {name = 'UUID'};
	variables.uuidDefaultSQL = 'RANDOM_UUID()';

	/**
	 * name of database adapter
	 */
	public string function adapterName() {
		return "H2";
	}

	/**
	 * generates sql for primary key options on H2 Database
	 */
	public string function addPrimaryKeyOptions(required string sql, struct options = {}) {
		if (StructKeyExists(arguments.options, "allowNull") && arguments.options.allowNull) {
			arguments.sql = arguments.sql & " NULL";
		} else {
			arguments.sql = arguments.sql & " NOT NULL";
		}
		if (StructKeyExists(arguments.options, "autoIncrement") && arguments.options.autoIncrement) {
			arguments.sql = arguments.sql & " AUTO_INCREMENT";
		}
		return arguments.sql;
	}

	/**
	 * generates sql to create a table
	 */
	public string function createTable(
		required string name,
		required array columns,
		array primaryKeys = [],
		array foreignKeys = []
	) {
		local.sql = "CREATE TABLE #quoteTableName(arguments.name)# (#Chr(13)##Chr(10)#";
		local.iEnd = ArrayLen(arguments.primaryKeys);

		if (local.iEnd == 1) {
			// if we have a single primary key, define the column with the primaryKey adapter method
			local.sql = local.sql & " " & arguments.primaryKeys[1].toPrimaryKeySQL() & ",#Chr(13)##Chr(10)#";
		} else if (local.iEnd > 1) {
			// add the primary key columns like we would normal columns
			for (local.i = 1; local.i <= local.iEnd; local.i++) {
				local.sql = local.sql & " " & arguments.primaryKeys[local.i].toSQL();
				if (local.i != local.iEnd || ArrayLen(arguments.columns)) {
					local.sql = local.sql & ",#Chr(13)##Chr(10)#";
				}
			}
		}

		// define the columns in the sql
		local.iEnd = ArrayLen(arguments.columns);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.sql = local.sql & " " & arguments.columns[local.i].toSQL();
			if (local.i != local.iEnd) {
				local.sql = local.sql & ",#Chr(13)##Chr(10)#";
			}
		}

		// A table with no primary key gets no PRIMARY KEY clause: `PRIMARY KEY ()` is a syntax
		// error, and H2 allows a table without one (the job attempt-history table, #4497). With
		// a primary key (single or composite) the constraint clause is emitted as before.
		if (ArrayLen(arguments.primaryKeys)) {
			local.sql = local.sql & ",#Chr(13)##Chr(10)# " & primaryKeyConstraint(argumentCollection = arguments);
		}

		// define the foreign keys
		local.iEnd = ArrayLen(arguments.foreignKeys);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.sql = local.sql & ",#Chr(13)##Chr(10)# " & arguments.foreignKeys[local.i].toForeignKeySQL();
		}
		local.sql = local.sql & "#Chr(13)##Chr(10)#)";

		return local.sql;
	}

	/**
	 * Internal function. H2 quotes generated DDL in the datasource's own fold case, using
	 * the model probe (and its per-datasource cache) rather than a second classifier. A
	 * per-instance model object is cached per effective migrator datasource.
	 */
	public string function $ddlIdentifierCase() {
		local.dataSource = $migratorDataSource();
		if (!StructKeyExists(variables, "h2Quoters")) {
			variables.h2Quoters = {};
		}
		if (!StructKeyExists(variables.h2Quoters, local.dataSource)) {
			local.credentials = $migratorDataSourceCredentials();
			variables.h2Quoters[local.dataSource] = CreateObject(
				"component", "wheels.databaseAdapters.H2.H2Model"
			).$init(
				dataSource = local.dataSource,
				username = local.credentials.username,
				password = local.credentials.password
			);
		}
		return variables.h2Quoters[local.dataSource].$identifierCase();
	}

	/**
	 * Quotes table/index/view/constraint names in the datasource's fold case, splitting
	 * schema-qualified names on "." and quoting each part. With folding off this is the
	 * legacy objectCase/unquoted path.
	 */
	public any function quoteTableName(required string name) {
		local.parts = ListToArray(arguments.name, ".");
		local.rv = "";
		for (local.i = 1; local.i <= ArrayLen(local.parts); local.i++) {
			local.rv &= (local.i > 1 ? "." : "") & $quoteDdlIdentifier(local.parts[local.i]);
		}
		return local.rv;
	}

	/**
	 * Quotes a column name in the datasource's fold case. Do not pass "table.column" here.
	 */
	public any function quoteColumnName(required string name) {
		return $quoteDdlIdentifier(arguments.name);
	}

	/**
	 * generates sql to rename a table
	 */
	public string function renameTable(required string oldName, required string newName) {
		return "ALTER TABLE #quoteTableName(arguments.oldName)# RENAME TO #quoteTableName(arguments.newName)#";
	}

	/**
	 * generates sql to rename an existing column in a table
	 */
	public string function renameColumnInTable(
		required string name,
		required string columnName,
		required string newColumnName
	) {
		return "ALTER TABLE #quoteTableName(arguments.name)# ALTER COLUMN #quoteColumnName(arguments.columnName)# RENAME TO #quoteColumnName(arguments.newColumnName)#";
	}

	/**
	 * generates sql to change an existing column in a table
	 */
	public string function changeColumnInTable(required string name, required any column) {
		return "ALTER TABLE #quoteTableName(arguments.name)# ALTER COLUMN #arguments.column.toSQL()#";
	}

	/**
	 * generates sql to drop a foreign key constraint from a table
	 */
	public string function dropForeignKeyFromTable(required string name, required string keyName) {
		return "ALTER TABLE #quoteTableName(arguments.name)# DROP CONSTRAINT #quoteTableName(arguments.keyName)#";
	}

}
