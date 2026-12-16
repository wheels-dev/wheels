component output=false extends="wheels.Global"{

	public struct function $executeQuery(
		required struct queryAttributes,
		required array  sql,
		required boolean parameterize,
		required numeric limit,
		required numeric offset,
		required string comment,
		required string debugName,
		required string primaryKey
	) {
		// local variables
		local.wheels   = { rv: {} };
		local.newLine  = chr(13) & chr(10);
		local.args     = arguments;
		local.sqlArray = args.sql;
		local.sqlLen   = arrayLen(sqlArray);
		$assertBoundParameterCount(sql = args.sql, parameterize = args.parameterize);
		// A spec recording queries (recordQueries() / assertQueries()) sees this statement (F4).
		if (StructKeyExists(request, "wheels") && StructKeyExists(request.wheels, "$queryRecorders") && ArrayLen(request.wheels.$queryRecorders)) {
			$recordQuery(sql = args.sql, queryAttributes = args.queryAttributes);
		}

		// Build query
		cfquery(attributeCollection = args.queryAttributes) {
			local.pos = 1;

			for (; pos <= sqlLen; pos++) {
				local.part = sqlArray[pos];

				if (isStruct(part)) {
					local.qp = $queryParams(part);

					// A missing value (unquoted NULL keyword after IS / IS NOT,
					// cfqueryparam null=true, or a CFML/Java null) renders as the
					// inline SQL NULL literal — never as a bound parameter.
					// PostgreSQL, CockroachDB, and SQL Server all reject a bound
					// parameter in `IS $1` position ("syntax error at or near
					// "$1""), and `= $1` with a NULL parameter silently matches
					// nothing on most engines. The quoted literal 'null' is a
					// different thing: it has qp.null=false and stays a bound
					// string parameter in the normal branch below.
					if (structKeyExists(qp, "null") && qp.null) {
						writeOutput("NULL");
					} else if (structKeyExists(qp, "list")) {
						writeOutput("(");
						if (args.parameterize) {
							cfqueryParam(attributeCollection = qp);
						} else {
							// No inner parentheses here — the outer pair above / below
							// already wraps the list ("IN ((1,2,3))" is a row-constructor
							// syntax error on every supported database).
							// Adobe CF only accepts a simple variable as preserveSingleQuotes'
							// argument ("Complex constructs are not supported"), so hoist the
							// restored list into a local before passing it.
							local.restoredList = $restoreMaskedInStatement(part.value);
							writeOutput(preserveSingleQuotes(local.restoredList));
						}
						writeOutput(")");
					}
					// Normal parameter
					else {
						if (args.parameterize) {
							cfqueryParam(attributeCollection = qp);
						} else {
							// preserveSingleQuotes keeps BoxLang from escaping the quotes of a
							// literal that doesn't start with one (MySQL's _utf8mb4 X'..');
							// Adobe CF needs its argument to be a simple variable.
							local.inlinedValue = $inlineValue(str = part.value, sqlType = part.type);
							writeOutput(preserveSingleQuotes(local.inlinedValue));
						}
					}
				}
				else {
					// regular SQL string part
					part = replace(preserveSingleQuotes(part), "[[comma]]", ",", "all");
					writeOutput(preserveSingleQuotes(part));
				}

				writeOutput(newLine);
			}

			// LIMIT / OFFSET logic
			if (args.limit) {
				writeOutput($limitOffsetClause(limit = args.limit, offset = args.offset));
			}

			// Comment block
			if (len(args.comment)) {
				writeOutput(args.comment);
			}
		}

		// Retrieve debug query if needed
		if (structKeyExists(local, args.debugName)) {
			wheels.rv.query = local[args.debugName];
		}

		// No `result` attribute was requested ($performQuery's $captureResult=false,
		// the bulk paths): there is no result metadata to return and no generated
		// key to look up.
		if (!structKeyExists(wheels, "result")) {
			wheels.rv.result = {};
			return wheels.rv;
		}

		// Manual identity retrieval for Lucee / ACF
		// Pass the query result (if any) as returningIdentity — needed by adapters
		// that use RETURNING clauses (e.g. CockroachDB) to retrieve generated keys.
		wheels.id = $identitySelect(
			primaryKey         = args.primaryKey,
			queryAttributes    = args.queryAttributes,
			result             = wheels.result,
			returningIdentity  = structKeyExists(local, args.debugName) ? local[args.debugName] : ""
		);

		if (structKeyExists(wheels,"id") && isStruct(wheels.id) && !structIsEmpty(wheels.id)) {
			// BoxLang-safe: ensure modifiable
			wheels.result = duplicate(wheels.result);
			structAppend(wheels.result, wheels.id);
		}

		wheels.rv.result = wheels.result;
		return wheels.rv;
	}

	/**
	 * Internal function. Adds a statement to every active query recorder (F4): its SQL with a `?` for
	 * each bound value (an IN list shows one `?` per list), so a failure message doesn't put bound data
	 * in a log. A value written into the SQL itself (`parameterize=false`) appears as written. A recorder
	 * with a `dataSource` filter only takes that datasource's statements.
	 */
	public void function $recordQuery(required array sql, required struct queryAttributes) {
		local.text = "";
		for (local.part in arguments.sql) {
			if (IsStruct(local.part)) {
				local.text &= (StructKeyExists(local.part, "list") && local.part.list) ? "(?)" : "?";
			} else {
				local.text &= " " & Trim(local.part);
			}
		}
		local.entry = {
			sql = Trim(ReReplace(local.text, "\s+", " ", "all")),
			dataSource = StructKeyExists(arguments.queryAttributes, "datasource") ? arguments.queryAttributes.datasource : ""
		};
		local.iEnd = ArrayLen(request.wheels.$queryRecorders);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.filter = request.wheels.$queryRecorders[local.i].dataSource;
			if (!Len(local.filter) || CompareNoCase(local.filter, local.entry.dataSource) == 0) {
				ArrayAppend(request.wheels.$queryRecorders[local.i].queries, Duplicate(local.entry));
			}
		}
	}

	/**
	 * Initialize and return the adapter object.
	 */
	public any function $init(required string dataSource, required string username, required string password) {
		variables.dataSource = arguments.dataSource;
		variables.username = arguments.username;
		variables.password = arguments.password;
		variables.$sharedModel = false;
		return this;
	}

	/**
	 * Mark this adapter's model as shared (immune to tenant datasource overrides).
	 * Shared models always use the default application datasource.
	 *
	 * [section: Model Configuration]
	 * [category: Multi-Tenancy]
	 */
	public void function $setSharedModel(required boolean flag) {
		variables.$sharedModel = arguments.flag;
	}

	/**
	 * Internal function.
	 *
	 * The datasource a query with this `dataSource` argument actually runs against. Multi-tenant
	 * override: when a tenant is active and this model is not shared, a query on the model's
	 * default datasource is routed to the tenant's datasource. $performQuery() uses this, and the
	 * per-request query cache keys on it, so both always agree on the datasource (#3844).
	 */
	public string function $effectiveDataSource(string dataSource = variables.dataSource) {
		// Use IsDefined() for safe nested scope traversal — StructKeyExists on
		// the request scope can throw during app startup when request.wheels is absent.
		if (
			!variables.$sharedModel
			&& arguments.dataSource == variables.dataSource
			&& IsDefined("request.wheels.tenant.dataSource")
			&& Len(request.wheels.tenant.dataSource)
		) {
			return request.wheels.tenant.dataSource;
		}
		return arguments.dataSource;
	}

	/**
	 * Returns whether this adapter's model is shared.
	 */
	public boolean function $isSharedModel() {
		return variables.$sharedModel;
	}

	/**
	 * Set a default for the column name that holds the last inserted auto-incrementing primary key value.
	 * Individual database adapters will override when necessary.
	 */
	public string function $generatedKey() {
		return "generated_key";
	}

	/**
	 * Reports whether the current CFML engine is BoxLang. Centralized here so
	 * the adapters' engine-conditional branches (column-list parsing, identity
	 * retrieval) share one probe — and so test doubles can override it without
	 * application state ($engineAdapter() requires an initialized app).
	 */
	public boolean function $isBoxLangEngine() {
		return StructKeyExists(server, "boxlang");
	}

	/**
	 * Extract the column list from a rendered INSERT statement (the names
	 * between the first parenthesis pair), normalized to a plain comma list:
	 * whitespace and newlines removed, identifier quotes stripped.
	 * Returns an empty string when no complete parenthesis pair is found.
	 */
	public string function $parseInsertColumnList(required string sql) {
		local.startPar = Find("(", arguments.sql) + 1;
		local.endPar = Find(")", arguments.sql);
		local.columnList = "";
		if (local.startPar > 1 && local.endPar > local.startPar) {
			local.rawColumns = Mid(arguments.sql, local.startPar, (local.endPar - local.startPar));
			// One implementation for every engine. This used to fork on
			// $isBoxLangEngine(), with the ReplaceList form kept for Lucee/Adobe —
			// but BoxLang's ReplaceList drops the comma delimiters themselves, so
			// "id,name,age" came back as "idnameage" on any code path that reached
			// that branch on BoxLang. BaseProbe hard-codes $isBoxLangEngine() to
			// false, so the unit spec drove exactly that branch on the boxlang legs
			// and failed on all five databases (#3302) while the sibling spec — which
			// sets boxlangMode=true — passed. Collapsing the fork removes both the
			// engine-dependent behaviour and the test-double trap.
			//
			// The regex form is also the more correct of the two: ReplaceList
			// stripped every space, mangling quoted identifiers that legitimately
			// contain one (e.g. `[order date]`), whereas \s*,\s* only collapses
			// whitespace adjacent to the delimiters.
			local.columnList = REReplace(local.rawColumns, "\s*,\s*", ",", "all");
			local.columnList = REReplace(local.columnList, "[\r\n]", "", "all");
			local.columnList = Trim(local.columnList);
		}
		// Strip identifier quotes from the column list for comparison.
		return $stripIdentifierQuotes(local.columnList);
	}

	/**
	 * Called after a query has executed.
	 * If the query was an INSERT and the generated auto-incrementing primary key is not in the result we get it manually.
	 * If the primary key was part of the INSERT (i.e. it wasn't auto-incrementing) we don't need to check it though.
	 * This process is typically needed on non-supported databases (example: H2) and drivers (example: jTDS).
	 * We return void or a struct containing the key name / value.
	 *
	 * Template method: the shared INSERT / already-present-key / bulk-path /
	 * key-in-column-list guards live here; the engine-specific retrieval is
	 * delegated to the $lastIdLookup hook each adapter overrides.
	 */
	public any function $identitySelect(
		required struct queryAttributes,
		required struct result,
		required string primaryKey,
		any returningIdentity = ""
	) {
		local.sql = Trim(arguments.result.sql);
		if (Left(local.sql, 11) != "INSERT INTO" || StructKeyExists(arguments.result, $generatedKey())) {
			return;
		}

		// Bulk operations (insertAll / upsertAll) invoke the shared query path
		// without a primary-key hint, because the caller does not consume a
		// generated key. Skip the lookup entirely in that case — it would be a
		// wasted round-trip at best, and on PostgreSQL it would emit
		// `pg_get_serial_sequence(..., '')`, which Postgres rejects with
		// `column "" of relation "..." does not exist`.
		if (!Len(arguments.primaryKey)) {
			return;
		}

		// If the primary key was part of the INSERT it wasn't auto-generated.
		if (ListFindNoCase($parseInsertColumnList(local.sql), ListFirst(arguments.primaryKey))) {
			return;
		}

		// Hook contract: return a simple value (possibly empty) to publish it
		// under $generatedKey(); return nothing to publish nothing.
		local.id = $lastIdLookup(
			queryAttributes = arguments.queryAttributes,
			result = arguments.result,
			primaryKey = arguments.primaryKey,
			returningIdentity = arguments.returningIdentity,
			insertSql = local.sql
		);
		if (!StructKeyExists(local, "id")) {
			return;
		}
		local.rv = {};
		local.rv[$generatedKey()] = local.id;
		return local.rv;
	}

	/**
	 * Engine-specific hook used by the $identitySelect template to retrieve the
	 * generated key after an INSERT. Adapters override this with their own
	 * retrieval strategy (sequence CURRVAL, same-batch resultset, driver key…).
	 *
	 * Contract: return a simple value (possibly empty) to publish it under
	 * $generatedKey(); return nothing (void) to publish nothing.
	 *
	 * @queryAttributes Struct of cfquery attributes (datasource etc.) for follow-up queries.
	 * @result The cfquery result struct from the INSERT.
	 * @primaryKey Primary key column name(s).
	 * @returningIdentity Resultset produced by the INSERT's own batch, when one exists.
	 * @insertSql The trimmed SQL of the executed INSERT statement.
	 */
	public any function $lastIdLookup(
		required struct queryAttributes,
		required struct result,
		required string primaryKey,
		any returningIdentity = "",
		required string insertSql
	) {
		local.query = $query(sql = "SELECT LAST_INSERT_ID() AS lastId", argumentCollection = arguments.queryAttributes);
		return local.query.lastId;
	}

	/**
	 * Set a default for the string to use to order records randomly.
	 * Individual database adapters will override when necessary.
	 */
	public string function $randomOrder() {
		return "RAND()";
	}

	/**
	 * Set a default for the string to use when inserting a record with default values only.
	 * Individual database adapters will override when necessary.
	 */
	public string function $defaultValues() {
		return " DEFAULT VALUES";
	}

	/**
	 * Quote a database identifier (table or column name) using the adapter's quoting character.
	 * Base implementation is a no-op; individual adapters override with their specific quoting.
	 * This prevents reserved word conflicts across all supported databases.
	 */
	public string function $quoteIdentifier(required string name) {
		return arguments.name;
	}

	/**
	 * Internal function. Identifies the identifier-quoting mode for memo keys, so a
	 * memoised SQL fragment is never shared across datasources that would quote it
	 * differently (#4629). Adapters whose quoting depends on datasource settings
	 * override this; an empty string means quoting is datasource-independent.
	 */
	public string function $identifierCase() {
		return "";
	}

	/**
	 * Strip all identifier quote characters from a string.
	 * Used when parsing rendered SQL to compare column names without quoting artifacts.
	 */
	public string function $stripIdentifierQuotes(required string str) {
		return ReReplace(arguments.str, '`|\[|\]|"', "", "all");
	}

	/**
	 * Set a default for the table alias string (e.g. "users AS users2").
	 * Individual database adapters will override when necessary.
	 */
	public string function $tableAlias(required string table, required string alias) {
		return arguments.table & " AS " & arguments.alias;
	}

	/**
	 * Internal function.
	 */
	public string function $tableName(required string list, required string action) {
		local.rv = "";
		local.iEnd = ListLen(arguments.list);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.item = ListGetAt(arguments.list, local.i);

			// Remove table name if specified.
			if (arguments.action == "remove") {
				local.item = ListRest(local.item, ".");
			}

			local.rv = ListAppend(local.rv, local.item);
		}
		return local.rv;
	}

	/**
	 * Internal function.
	 */
	public string function $columnAlias(required string list, required string action) {
		local.rv = "";
		local.iEnd = ListLen(arguments.list);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.item = ListGetAt(arguments.list, local.i);
			if (Find(" AS ", local.item)) {
				local.sort = "";
				if (Right(local.item, 4) == " ASC" || Right(local.item, 5) == " DESC") {
					local.sort = " " & Reverse(SpanExcluding(Reverse(local.item), " "));
					local.item = Mid(local.item, 1, Len(local.item) - Len(local.sort));
				}
				local.alias = Reverse(SpanExcluding(Reverse(local.item), " "));

				// Keep or remove the alias.
				if (arguments.action == "keep") {
					local.item = local.alias;
				} else if (arguments.action == "remove") {
					local.item = Replace(local.item, " AS " & local.alias, "");
				}

				local.item &= local.sort;
			}
			local.rv = ListAppend(local.rv, local.item);
		}
		return local.rv;
	}

	/**
	 * Remove the column aliases from the order by clause (this is passed in so that we can handle sub queries with calculated properties).
	 * The args argument is the original arguments passed in by reference so we just modify it without passing it back.
	 */
	public void function $removeColumnAliasesInOrderClause(required struct args) {
		if (
			IsSimpleValue(arguments.args.sql[ArrayLen(arguments.args.sql)])
			&& Left(arguments.args.sql[ArrayLen(arguments.args.sql)], 9) == "ORDER BY "
		) {
			local.pos = ArrayLen(arguments.args.sql);
			local.list = ReplaceNoCase(arguments.args.sql[local.pos], "ORDER BY ", "");
			arguments.args.sql[local.pos] = "ORDER BY " & $columnAlias(list = local.list, action = "remove");
		}
	}

	/**
	 * Internal function.
	 */
	public boolean function $isAggregateFunction(required string sql) {
		// Find "(FUNCTION(..." pattern inside the sql. The pattern is anchored at the
		// start, so match a bounded prefix instead of the whole SQL: Adobe CF 2023 u27
		// returns no regex match above ~64KB (#4763). Match positions are the same as
		// in arguments.sql because the prefix starts at position 1.
		local.sqlPrefix = Mid(arguments.sql, 1, 200);
		local.match = ReFind("^\([A-Z]+\(", local.sqlPrefix, 0, true);

		// Guard against invalid match.
		if (ArrayLen(local.match.pos) == 0) {
			local.rv = false;
		} else if (local.match.len[1] <= 2) {
			local.rv = false;
		} else {
			// Extract and analyze the function name.
			local.name = Mid(arguments.sql, local.match.pos[1] + 1, local.match.len[1] - 2);
			local.rv = ListContains("AVG,COUNT,MAX,MIN,SUM", local.name) ? true : false;
		}
		return local.rv;
	}

	/**
	 * The args argument is the original arguments passed in by reference so we just modify it without passing it back.
	 */
	public void function $addColumnsToSelectAndGroupBy(required struct args) {
		if (
			IsSimpleValue(arguments.args.sql[ArrayLen(arguments.args.sql)])
			&& Left(arguments.args.sql[ArrayLen(arguments.args.sql)], 8) == "ORDER BY"
			&& IsSimpleValue(arguments.args.sql[ArrayLen(arguments.args.sql) - 1])
			&& Left(arguments.args.sql[ArrayLen(arguments.args.sql) - 1], 8) == "GROUP BY"
		) {
			local.iEnd = ListLen(arguments.args.sql[ArrayLen(arguments.args.sql)]);
			// cfformat-ignore-start
			for (local.i = 1; local.i <= local.iEnd; local.i++) {
				local.item = Trim(ReplaceNoCase(ReplaceNoCase(ReplaceNoCase(ListGetAt(arguments.args.sql[ArrayLen(arguments.args.sql)], local.i), "ORDER BY ", ""), " ASC",""), " DESC", ""));
				if (
					!ListFindNoCase(ReplaceNoCase(arguments.args.sql[ArrayLen(arguments.args.sql) - 1], "GROUP BY ", ""), local.item)
					&& !$isAggregateFunction(local.item)
				) {
					local.key = ArrayLen(arguments.args.sql) - 1;
					arguments.args.sql[local.key] = ListAppend(arguments.args.sql[local.key], local.item);
				}
			}
			// cfformat-ignore-end
		}
	}

	/**
	 * Retrieves all the column information from a table.
	 */
	public query function $getColumns(required string tableName) {
		local.args = {};
		local.args.dataSource = variables.dataSource;
		local.args.username = variables.username;
		local.args.password = variables.password;
		local.args.table = arguments.tableName;

		// Column metadata is a JDBC catalog round-trip (cfdbinfo type="columns")
		// fetched once per model class. On remote / wide-schema databases that
		// round-trip dominates first-request latency, and it is otherwise re-paid
		// on every reload and for every model sharing a table. When
		// cacheDatabaseSchema is on, memoize the result per datasource+table in
		// application.wheels.schemaColumnCache. A reload rebuilds the application
		// scope, so schema changes are still picked up on reload — the same
		// contract as the model and controller config caches. The cache lives
		// OUTSIDE application.wheels.cache.* on purpose: those categories hold
		// {value, expiresAt} envelopes walked by the time-based cull, which would
		// throw on a raw query. The read mirrors $getFromCache (try/catch +
		// Duplicate) so a concurrent struct read can't surface a partial value and
		// a caller can't mutate the cached query in place. (perf)
		local.cacheSchema = $get("cacheDatabaseSchema");
		if (local.cacheSchema) {
			local.cacheKey = Hash(variables.dataSource & Chr(31) & arguments.tableName);
			try {
				if (StructKeyExists(application.wheels.schemaColumnCache, local.cacheKey)) {
					return Duplicate(application.wheels.schemaColumnCache[local.cacheKey]);
				}
			} catch (any e) {
				// fall through to a fresh catalog lookup on any concurrent-read hiccup
			}
		}

		if ($get("showErrorInformation")) {
			try {
				local.rv = $getColumnInfo(argumentCollection = local.args);
			} catch (any e) {
				Throw(
					type = "Wheels.TableNotFound",
					message = "The `#arguments.tableName#` table could not be found in the database.<br>`#e.message#`<br>`#e.detail#.`",
					extendedInfo = "Add a table named `#arguments.tableName#` to your database or tell Wheels to use a different table for this model. For example you can tell a `user` model to use a table called `tbl_users` by creating a `User.cfc` file in the `app/models` folder, creating a `config` method inside it and then calling `table(""tbl_users"")` from within it. You can also issue a reload request, if you have made changes to your files, to make Wheels pick up on those changes."
				);
			}
		} else {
			local.rv = $getColumnInfo(argumentCollection = local.args);
		}

		if (local.cacheSchema) {
			// Store an isolated copy so the cached entry can never be mutated via a
			// reference handed to an earlier caller.
			lock name="wheels.schemaColumnCache" type="exclusive" timeout="10" {
				application.wheels.schemaColumnCache[local.cacheKey] = Duplicate(local.rv);
			}
		}
		return local.rv;
	}

	/**
	 * Internal function.
	 */
	public string function $getValidationType(required string type) {
		switch (arguments.type) {
			case "CF_SQL_DECIMAL":
			case "CF_SQL_DOUBLE":
			case "CF_SQL_FLOAT":
			case "CF_SQL_MONEY":
			case "CF_SQL_MONEY4":
			case "CF_SQL_NUMERIC":
			case "CF_SQL_REAL":
				return "float";
			case "CF_SQL_INTEGER":
			case "CF_SQL_BIGINT":
			case "CF_SQL_SMALLINT":
			case "CF_SQL_TINYINT":
				return "integer";
			case "CF_SQL_BINARY":
			case "CF_SQL_VARBINARY":
			case "CF_SQL_LONGVARBINARY":
			case "CF_SQL_BLOB":
			case "CF_SQL_CLOB":
				return "binary";
			case "CF_SQL_DATE":
			case "CF_SQL_TIME":
			case "CF_SQL_TIMESTAMP":
				return "datetime";
			case "CF_SQL_BIT":
				return "boolean";
			case "CF_SQL_ARRAY":
				return "array";
			case "CF_SQL_STRUCT":
				return "struct";
			case "CF_SQL_LONGVARCHAR":
			case "CF_SQL_LONGNVARCHAR":
				return "text";
			default:
				return "string";
		}
	}

	/**
	 * Decode a value that $maskWhereLiterals masked (GHSA-96rm). A masked
	 * literal's content is a sentinel prefix plus the hex of the original
	 * value; only a sentinel-prefixed value is decoded, so text that merely
	 * looks like hex is never treated as a masked value. The sentinel must
	 * match wheels.Model::$whereLiteralSentinel().
	 */
	public string function $unmaskParameterValue(required string value) {
		local.sentinel = Chr(2) & "wmask" & Chr(2);
		local.slen = Len(local.sentinel);
		if (Len(arguments.value) >= local.slen && Left(arguments.value, local.slen) == local.sentinel) {
			local.hex = Mid(arguments.value, local.slen + 1, Len(arguments.value) - local.slen);
			if (!Len(local.hex)) {
				return "";
			}
			// An ODBC date mask carries its kind ("ts:", "d:", "t:") before the hex;
			// a bound parameter takes the plain value.
			if (Find(":", local.hex) && ListFind("ts,d,t", ListFirst(local.hex, ":"))) {
				local.hex = ListRest(local.hex, ":");
			}
			return CharsetEncode(BinaryDecode(local.hex, "hex"), "utf-8");
		}
		return arguments.value;
	}

	/**
	 * Restore every masked literal in a piece of SQL to a SQL literal written
	 * by $inlineStringLiteral (GHSA-96rm), for the parameterize=false path where
	 * a masked IN list would otherwise be written to the SQL verbatim. Mirrors
	 * wheels.Model::$restoreMaskedLiterals; the sentinel must match
	 * $whereLiteralSentinel().
	 */
	public string function $restoreMaskedInStatement(required string statement) {
		local.marker = "'" & Chr(2) & "wmask" & Chr(2);
		if (Find(local.marker, arguments.statement) == 0) {
			return arguments.statement;
		}
		local.mlen = Len(local.marker);
		local.out = CreateObject("java", "java.lang.StringBuilder").init();
		local.n = Len(arguments.statement);
		local.pos = 1;
		while (local.pos <= local.n) {
			local.idx = Find(local.marker, arguments.statement, local.pos);
			if (local.idx == 0) {
				local.out.append(Mid(arguments.statement, local.pos, local.n - local.pos + 1));
				break;
			}
			local.out.append(Mid(arguments.statement, local.pos, local.idx - local.pos));
			local.hexStart = local.idx + local.mlen;
			local.closeIdx = Find("'", arguments.statement, local.hexStart);
			if (local.closeIdx == 0) {
				local.out.append(Mid(arguments.statement, local.idx, local.n - local.idx + 1));
				break;
			}
			local.hex = Mid(arguments.statement, local.hexStart, local.closeIdx - local.hexStart);
			// An ODBC date mask goes back as its escape, as in Model::$restoreMaskedLiterals.
			local.odbcKind = ListFirst(local.hex, ":");
			if (Find(":", local.hex) && ListFind("ts,d,t", local.odbcKind)) {
				local.out.append("{" & local.odbcKind & " '" & CharsetEncode(BinaryDecode(ListRest(local.hex, ":"), "hex"), "utf-8") & "'}");
				local.pos = local.closeIdx + 1;
				continue;
			}
			local.value = Len(local.hex) ? CharsetEncode(BinaryDecode(local.hex, "hex"), "utf-8") : "";
			local.out.append($inlineStringLiteral(local.value));
			local.pos = local.closeIdx + 1;
		}
		return local.out.toString();
	}

	/**
	 * The most values one IN list may hold on this database, or 0 for no limit. A
	 * longer list is split into OR-joined (IN) or AND-joined (NOT IN) groups by
	 * $splitLongInLists in the model (#3906).
	 */
	public numeric function $maxInListSize() {
		return 0;
	}

	/**
	 * The most parameters one statement may bind on this database, or 0 for no
	 * limit (#3906).
	 */
	public numeric function $maxBoundParameters() {
		return 0;
	}

	/**
	 * The integer values a key column of this cf_sql type can store, as {min, max}
	 * integer strings, or an empty struct when the type has no range here. The signed
	 * ranges; adapters override a type whose range differs (#4087). A key outside the
	 * range can't be an existing row. Inside it, binding can still fail: Adobe ColdFusion
	 * binds CF_SQL_TINYINT only from 0 to 255.
	 */
	public struct function $integerKeyRange(required string sqlType) {
		switch (arguments.sqlType) {
			case "cf_sql_tinyint":
				return {min = "-128", max = "127"};
			case "cf_sql_smallint":
				return {min = "-32768", max = "32767"};
			case "":
			case "cf_sql_integer":
				return {min = "-2147483648", max = "2147483647"};
			case "cf_sql_bigint":
				return {min = "-9223372036854775808", max = "9223372036854775807"};
		}
		return {};
	}

	/**
	 * Internal function. The parameters a parameterized statement binds: one per value of an
	 * IN list and one per other param; a NULL is written inline and not counted.
	 */
	public numeric function $boundParameterCount(required array sql) {
		local.count = 0;
		for (local.part in arguments.sql) {
			if (!IsStruct(local.part) || (StructKeyExists(local.part, "null") && local.part.null)) {
				continue;
			}
			local.isList = StructKeyExists(local.part, "list") && local.part.list && StructKeyExists(local.part, "value");
			local.count += local.isList ? ListLen(local.part.value, ",") : 1;
		}
		return local.count;
	}

	/**
	 * Throws Wheels.TooManyParameters before a parameterized statement runs when it
	 * would bind more parameters than the database accepts. Every value of an IN
	 * list binds as its own parameter; a NULL is written inline and not counted.
	 */
	public void function $assertBoundParameterCount(required array sql, required boolean parameterize) {
		local.limit = $maxBoundParameters();
		if (!arguments.parameterize || local.limit <= 0) {
			return;
		}
		local.count = $boundParameterCount(arguments.sql);
		if (local.count > local.limit) {
			Throw(
				type = "Wheels.TooManyParameters",
				message = "This query would bind #local.count# parameters, but the database accepts at most #local.limit# per statement.",
				extendedInfo = $tooManyParametersAdvice(limit = local.limit)
			);
		}
	}

	/**
	 * Internal function. What Wheels.TooManyParameters tells the developer to do. An adapter
	 * that runs some long lists another way says which ones.
	 */
	public string function $tooManyParametersAdvice(required numeric limit) {
		return "Each value of an IN list (whereIn(), whereNotIn() or a hand-written IN (...)) binds as its own parameter. Query the values in batches of fewer than #arguments.limit#, or select them with a join or a subquery instead of a long list.";
	}

	/**
	 * Write a string value as a SQL string literal for the paths that put a
	 * value in the SQL text instead of binding it: parameterize=false, and the
	 * literals the WHERE parser leaves in place (function arguments, ESCAPE
	 * clauses). Single quotes are doubled. An adapter whose database gives
	 * other characters a meaning inside a string literal overrides this.
	 */
	public string function $inlineStringLiteral(required string str) {
		return "'" & Replace(arguments.str, "'", "''", "all") & "'";
	}

	/**
	 * Write the escape character of a LIKE ... ESCAPE clause that the WHERE
	 * parser left in the SQL text. Adapters override this when their database
	 * spells some escape characters differently.
	 */
	public string function $inlineEscapeCharacter(required string str) {
		return $inlineStringLiteral(arguments.str);
	}

	/**
	 * Write a value for the SQL text with its column type: numeric and boolean
	 * values pass through as $quoteValue writes them, every other value goes
	 * through $inlineStringLiteral.
	 */
	public string function $inlineValue(required string str, string sqlType = "CF_SQL_VARCHAR") {
		local.rv = $quoteValue(str = arguments.str, sqlType = arguments.sqlType);
		if (Left(local.rv, 1) == "'") {
			return $inlineStringLiteral(arguments.str);
		}
		return local.rv;
	}

	/**
	 * Internal function.
	 */
	public string function $cleanInStatementValue(required string statement) {
		local.rv = arguments.statement;
		local.delim = ",";
		if (Find("'", local.rv)) {
			local.delim = "','";
			local.rv = RemoveChars(local.rv, 1, 1);
			local.rv = Reverse(RemoveChars(Reverse(local.rv), 1, 1));
			local.rv = Replace(local.rv, "''", "'", "all");
		}
		local.joined = ReplaceNoCase(local.rv, local.delim, Chr(7), "all");
		// Decode each masked element back to its original value (GHSA-96rm).
		local.parts = ListToArray(local.joined, Chr(7), true);
		local.iEnd = ArrayLen(local.parts);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.parts[local.i] = $unmaskParameterValue(local.parts[local.i]);
		}
		return ArrayToList(local.parts, Chr(7));
	}

	/**
	 * Internal function.
	 */
	public struct function $queryParams(required struct settings) {
		local.hasValue = StructKeyExists(arguments.settings, "value");
		// Adobe CF's IsNull() misreports dotted-path arguments that hold the
		// string "Null" as null (value-dependent quirk — the same string via a
		// plain variable, bracket access, ToString, or Duplicate reads NO).
		// Guard with IsSimpleValue() first: a real CFML/Java null is never a
		// simple value, and the string "Null" always is, so the short-circuit
		// keeps the check form- and engine-independent.
		local.valueIsNull = local.hasValue && !IsSimpleValue(arguments.settings.value) && IsNull(arguments.settings.value);
		if (!local.hasValue && !(StructKeyExists(arguments.settings, "null") && arguments.settings.null)) {
			Throw(
				type = "Wheels.QueryParamValue",
				message = "The value for `cfqueryparam` cannot be determined for property `#arguments.settings.property#`.<br>This usually happens due to a syntax error in the WHERE clause (e.g., using unquoted strings or invalid values).",
				extendedInfo = "This is usually caused by a syntax error in the `WHERE` statement, such as forgetting to quote strings for example."
			);
		}
		local.rv = {};
		local.rv.cfsqltype = arguments.settings.type;
		if (local.valueIsNull || (StructKeyExists(arguments.settings, "null") && arguments.settings.null)) {
			// CFML/Java null and an explicit SQL-NULL flag bind as SQL NULL.
			// Do not pass the strings "null" / "[NULL]" as the typed value —
			// integer cfqueryparam cannot cast them.
			local.rv.null = true;
			local.rv.value = "";
		} else {
			local.rv.value = arguments.settings.value;
			if (StructKeyExists(arguments.settings, "null")) {
				local.rv.null = arguments.settings.null;
			}
		}
		if (StructKeyExists(arguments.settings, "scale") && arguments.settings.scale > 0) {
			local.rv.scale = arguments.settings.scale;
		}
		if (StructKeyExists(arguments.settings, "list") && arguments.settings.list) {
			local.rv.list = arguments.settings.list;
			local.rv.separator = Chr(7);
			local.rv.value = $cleanInStatementValue(local.rv.value);
		}
		$applyWideDecimalBind(local.rv);
		return local.rv;
	}

	/**
	 * Internal function. Rebinds a decimal / numeric param whose value has more significant
	 * digits than a double holds exactly (more than 15) in the adapter's exact form (#4172).
	 * Lucee and BoxLang bind cf_sql_decimal / cf_sql_numeric through a double, so such a value
	 * was stored, or matched, as a different number. Values with up to 15 significant digits
	 * (money and quantity amounts) keep their bind. Adapters opt in via $wideDecimalBindType().
	 */
	public void function $applyWideDecimalBind(required struct param) {
		if (
			!ListFindNoCase("cf_sql_decimal,cf_sql_numeric", arguments.param.cfsqltype)
			|| (StructKeyExists(arguments.param, "null") && arguments.param.null)
		) {
			return;
		}
		local.wideType = $wideDecimalBindType();
		if (Len(local.wideType) && $hasWideDecimalValue(arguments.param)) {
			arguments.param.cfsqltype = local.wideType;
		}
	}

	/**
	 * Internal function. The cf_sql type an adapter binds a high-precision decimal in, exactly;
	 * "" keeps the decimal bind. Overridden per adapter (#4172).
	 */
	public string function $wideDecimalBindType() {
		return "";
	}

	/**
	 * Internal function. True when every value of a param (one value, or each element of an IN
	 * list) is a plain decimal literal (an optional "-", digits, an optional fraction; no
	 * exponent or grouping) and at least one has more than 15 significant digits.
	 */
	public boolean function $hasWideDecimalValue(required struct param) {
		local.values = StructKeyExists(arguments.param, "list") && arguments.param.list
			? ListToArray(arguments.param.value, arguments.param.separator)
			: [arguments.param.value];
		local.state = {wide = false};
		for (local.value in local.values) {
			if (!IsSimpleValue(local.value) || !ReFind("^-?[0-9]+(\.[0-9]+)?$", Trim(local.value))) {
				return false;
			}
			if ($significantDigitCount(Trim(local.value)) > 15) {
				local.state.wide = true;
			}
		}
		return local.state.wide;
	}

	/**
	 * Internal function. The number of significant digits in a plain decimal literal: leading
	 * zeros and a fraction's trailing zeros don't count.
	 */
	public numeric function $significantDigitCount(required string value) {
		local.digits = ReReplace(arguments.value, "^-", "");
		if (Find(".", local.digits)) {
			local.digits = ReReplace(local.digits, "0+$", "");
			local.digits = ReReplace(local.digits, "\.$", "");
		}
		local.digits = ReReplace(Replace(local.digits, ".", ""), "^0+", "");
		return Len(local.digits);
	}

	/**
	 * Internal function. Rewrites each high-precision decimal param that $applyWideDecimalBind()
	 * rebinds as text into `CAST(? AS DECIMAL(p, s))` (#4172), for databases that would otherwise
	 * compare that text inexactly: SQL Server rounds it to the column's scale, and MySQL compares
	 * a text IN list as doubles. `s` is the value's own fraction digits, never the column's: a
	 * cast to a smaller scale would round the value onto a stored value it doesn't equal.
	 *
	 * A value the database can't store in any DECIMAL equals no stored value, so it is left out
	 * of an IN list while another value remains (IN and NOT IN are unchanged). A single such
	 * value, or a list of only such values, keeps its text bind. Values written into the SQL text
	 * (parameterize=false) are decimal literals and already compare exactly. Adapters opt in via
	 * $wideDecimalCastLimits().
	 */
	public void function $castWideDecimalParams(required struct args) {
		local.limits = $wideDecimalCastLimits();
		if (!arguments.args.parameterize || StructIsEmpty(local.limits)) {
			return;
		}
		local.rv = [];
		for (local.part in arguments.args.sql) {
			// Adobe CF passes arrays by value, so the parts are returned and appended here.
			if ($isWideDecimalParam(local.part)) {
				local.parts = $castDecimalParts(part = local.part, limits = local.limits);
			} else {
				local.parts = [local.part];
			}
			for (local.item in local.parts) {
				ArrayAppend(local.rv, local.item);
			}
		}
		arguments.args.sql = local.rv;
	}

	/**
	 * Internal function. The largest DECIMAL precision and scale an adapter casts a high-precision
	 * decimal param to; an empty struct (the default) leaves the param uncast (#4172).
	 */
	public struct function $wideDecimalCastLimits() {
		return {};
	}

	/**
	 * Internal function. True for a decimal / numeric param, one value or an IN list, that
	 * $applyWideDecimalBind() rebinds as text.
	 */
	public boolean function $isWideDecimalParam(required any part) {
		if (
			!IsStruct(arguments.part)
			|| !StructKeyExists(arguments.part, "type")
			|| !StructKeyExists(arguments.part, "value")
			|| !ListFindNoCase("cf_sql_decimal,cf_sql_numeric", arguments.part.type)
		) {
			return false;
		}
		local.qp = $queryParams(arguments.part);
		return !(StructKeyExists(local.qp, "null") && local.qp.null) && local.qp.cfsqltype == $wideDecimalBindType();
	}

	/**
	 * Internal function. The SQL parts for a high-precision decimal param as `CAST(? AS DECIMAL(p, s))`,
	 * or for an IN list as `(CAST(...), CAST(...))` with one single-value param per value. A param
	 * with no value the database can store is returned unchanged.
	 */
	public array function $castDecimalParts(required struct part, required struct limits) {
		local.qp = $queryParams(arguments.part);
		local.isList = StructKeyExists(local.qp, "list") && local.qp.list;
		local.values = $storableDecimalValues(
			values = local.isList ? ListToArray(local.qp.value, Chr(7)) : [local.qp.value],
			limits = arguments.limits
		);
		if (!ArrayLen(local.values)) {
			return [arguments.part];
		}
		local.rv = [];
		local.iEnd = ArrayLen(local.values);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.param = StructCopy(arguments.part);
			StructDelete(local.param, "list");
			local.param.value = local.values[local.i];
			ArrayAppend(local.rv, (local.i == 1 ? (local.isList ? "(" : "") : ", ") & "CAST(");
			ArrayAppend(local.rv, local.param);
			ArrayAppend(
				local.rv,
				" AS DECIMAL(#arguments.limits.precision#, #$fractionDigitCount(local.values[local.i])#))"
				& (local.isList && local.i == local.iEnd ? ")" : "")
			);
		}
		return local.rv;
	}

	/**
	 * Internal function. The trimmed values a DECIMAL within the adapter's limits can hold: at
	 * most `limits.scale` fraction digits and `limits.precision` digits in all.
	 */
	public array function $storableDecimalValues(required array values, required struct limits) {
		local.rv = [];
		for (local.value in arguments.values) {
			local.value = Trim(local.value);
			local.fraction = $fractionDigitCount(local.value);
			if (local.fraction <= arguments.limits.scale && $integerDigitCount(local.value) + local.fraction <= arguments.limits.precision) {
				ArrayAppend(local.rv, local.value);
			}
		}
		return local.rv;
	}

	/**
	 * Internal function. The fraction digits of a plain decimal literal, trailing zeros dropped.
	 */
	public numeric function $fractionDigitCount(required string value) {
		if (!Find(".", arguments.value)) {
			return 0;
		}
		return Len(ReReplace(ListLast(arguments.value, "."), "0+$", ""));
	}

	/**
	 * Internal function. The integer digits of a plain decimal literal, leading zeros dropped.
	 */
	public numeric function $integerDigitCount(required string value) {
		return Len(ReReplace(ListFirst(ReReplace(arguments.value, "^-", ""), "."), "^0+", ""));
	}

	/**
	 * Get information about the table using cfdbinfo.
	 * Individual database adapters will override when necessary.
	 */
	public query function $getColumnInfo(
		required string table,
		required string datasource,
		required string username,
		required string password
	) {
		arguments.type = "columns";
		return $dbinfo(argumentCollection = arguments);
	}

	/**
	 * A CFML date passed where a string is expected (the query builder, a dynamic finder)
	 * arrives as its CFML literal: {ts 'yyyy-mm-dd HH:mm:ss'}, {d 'yyyy-mm-dd'} or
	 * {t 'HH:mm:ss'}. In SQL that literal is just text, which never matches a date stored
	 * as text (SQLite). Returns the same yyyy-mm-dd HH:mm:ss text that save() writes for a
	 * date. Only the exact shapes a date produces are unwrapped (regardless of column type,
	 * since SQLite date columns are often declared TEXT); any other value, such as text that
	 * merely looks like {d 'abc'}, is returned unchanged.
	 */
	public string function $unwrapDateLiteral(required string str) {
		local.match = ReFind(
			"^\{(?:ts '(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d{1,9})?)'|d '(\d{4}-\d{2}-\d{2})'|t '(\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?)')\}$",
			arguments.str,
			1,
			true
		);
		if (local.match.pos[1] == 0) {
			return arguments.str;
		}
		if (local.match.len[2] > 0) {
			return Mid(arguments.str, local.match.pos[2], local.match.len[2]);
		}
		if (local.match.len[3] > 0) {
			return Mid(arguments.str, local.match.pos[3], local.match.len[3]) & " 00:00:00";
		}
		return "1899-12-30 " & Mid(arguments.str, local.match.pos[4], local.match.len[4]);
	}

	/**
	 * Internal function.
	 *
	 * For integer/float/boolean columns this returns the value unquoted so the
	 * downstream WHERE-clause regex can re-extract bare numerics into
	 * cfqueryparam placeholders. That contract is unsafe by itself — a string
	 * like "0 OR 1=1" would land verbatim in the SQL — so we validate the value
	 * shape here before passing it through. This closes SQL injection across
	 * every caller (chainable QueryBuilder, $keyWhereString used by findByKey/
	 * updateByKey/deleteByKey, dynamic finders findByX/findOneByX/findAllByX,
	 * the uniqueness-check $buildWhereClausePart, and any future caller).
	 *
	 * String columns are unaffected — the adapter still wraps and escapes the
	 * value, so classic single-quote payloads land harmlessly inside a literal.
	 */
	public string function $quoteValue(required string str, string sqlType = "CF_SQL_VARCHAR", string type) {
		arguments.str = $unwrapDateLiteral(arguments.str);
		if (!StructKeyExists(arguments, "type")) {
			arguments.type = $getValidationType(arguments.sqlType);
		}
		if (
			!ListFindNoCase("integer,float,boolean", arguments.type)
			|| !Len(arguments.str)
			|| (arguments.type == "boolean" && (CompareNoCase(arguments.str, "yes") == 0 || CompareNoCase(arguments.str, "no") == 0))
		) {
			local.rv = "'#Replace(arguments.str, "'", "''", "all")#'";
		} else {
			$validateValueShape(arguments.str, arguments.type);
			local.rv = arguments.str;
			// The WHERE parser binds a bare number but not a bare true / false,
			// so write a boolean as 1 / 0 (#3896).
			if (arguments.type == "boolean") {
				local.rv = (CompareNoCase(arguments.str, "true") == 0 || Compare(arguments.str, "1") == 0) ? "1" : "0";
			}
		}
		return local.rv;
	}

	/**
	 * Validate that a value matches the shape this adapter expects for its
	 * declared column type. Throws Wheels.InvalidValue when the shape doesn't
	 * match — closing the SQL-injection vector through which strings like
	 * "0 OR 1=1" would otherwise land in the unquoted numeric/boolean path.
	 *
	 * Intentionally narrow: only fires for integer/float/boolean columns,
	 * which is exactly the set of types $quoteValue passes through unquoted.
	 * String columns are wrapped + escaped above and don't need this check.
	 */
	public void function $validateValueShape(required string str, required string type) {
		switch (arguments.type) {
			case "integer":
				if (!ReFind("^-?[0-9]+$", arguments.str) || ReFind("[^0-9-]", arguments.str)) {
					$throwInvalidValue(arguments.str, "integer");
				}
				break;
			case "float":
				if (!ReFind("^-?[0-9]+(\.[0-9]+)?$", arguments.str) || ReFind("[^0-9.-]", arguments.str)) {
					$throwInvalidValue(arguments.str, "float");
				}
				break;
			case "boolean":
				if (!ListFindNoCase("0,1,true,false,yes,no", arguments.str)) {
					$throwInvalidValue(arguments.str, "boolean");
				}
				break;
		}
	}

	public void function $throwUnknownColumnType(required string typeName) {
		Throw(
			type = "Wheels.UnknownColumnType",
			message = "The column type `#arguments.typeName#` is not mapped to a CFML SQL type.",
			extendedInfo = "Add a case for `#arguments.typeName#` to `$getType()` on this database adapter."
		);
	}

	public void function $throwIdentityNotFound() {
		Throw(
			type = "Wheels.IdentityNotFound",
			message = "Could not retrieve the generated identity for this INSERT.",
			extendedInfo = "The driver-supplied key and the sequence / SCOPE_IDENTITY path both missed. Last-resort MAX(ROWID) and @@IDENTITY have been removed."
		);
	}

	public void function $throwInvalidValue(required string str, required string expectedType) {
		Throw(
			type = "Wheels.InvalidValue",
			message = "The value `#EncodeForHTML(arguments.str)#` is not a valid #arguments.expectedType#.",
			extendedInfo = "Values bound to #arguments.expectedType# columns must be valid #arguments.expectedType# literals so they can be safely interpolated into the WHERE clause. This check protects every Wheels query path against SQL injection through typed-numeric/boolean payloads."
		);
	}

	/**
	 * Acquire a database advisory lock with the given name.
	 * Advisory locks are application-level locks that don't lock rows or tables.
	 * Individual database adapters override this with their specific implementation.
	 *
	 * @name A unique name identifying the lock.
	 * @timeout Maximum seconds to wait for the lock.
	 */
	public void function $acquireAdvisoryLock(required string name, numeric timeout = 10) {
		Throw(
			type = "Wheels.AdvisoryLockNotSupported",
			message = "Advisory locks are not supported for this database adapter.",
			extendedInfo = "The #GetMetaData(this).name# adapter does not implement advisory locking. Use a database that supports advisory locks (PostgreSQL, MySQL, or SQL Server) or implement application-level locking."
		);
	}

	/**
	 * Release a previously acquired advisory lock.
	 * Individual database adapters override this with their specific implementation.
	 *
	 * @name The name of the lock to release.
	 */
	public void function $releaseAdvisoryLock(required string name) {
		Throw(
			type = "Wheels.AdvisoryLockNotSupported",
			message = "Advisory locks are not supported for this database adapter.",
			extendedInfo = "The #GetMetaData(this).name# adapter does not implement advisory locking."
		);
	}

	/**
	 * Internal function. Acquires an advisory lock and returns the id of the database session that
	 * holds it, or "" when the adapter can't tell (#4197). Session-scoped adapters override this.
	 */
	public string function $acquireAdvisoryLockSession(required string name, numeric timeout = 10) {
		$acquireAdvisoryLock(name = arguments.name, timeout = arguments.timeout);
		return "";
	}

	/**
	 * Internal function. Releases an advisory lock and reports whether this release freed it.
	 * Adapters whose locks belong to a pooled database session override this (#4197).
	 */
	public boolean function $tryReleaseAdvisoryLock(required string name) {
		$releaseAdvisoryLock(name = arguments.name);
		return true;
	}

	/**
	 * Internal function. True while the named advisory lock is held: by the database session
	 * `holder` when given, by any session otherwise (#4197).
	 */
	public boolean function $isAdvisoryLockHeld(required string name, string holder = "") {
		return false;
	}

	/**
	 * Internal function. Releases an advisory lock and makes sure it is free (#4197). MySQL and
	 * PostgreSQL locks belong to the database session that took them, and the release is a separate
	 * pooled query, so it can run on another session and free nothing. The release is then retried
	 * for up to `retrySeconds`; a lock that stays held throws Wheels.AdvisoryLockReleaseFailed.
	 * `holder` is the session recorded at acquire: only that session still holding the lock counts,
	 * so another server that took the lock once ours was gone is not reported as a failure.
	 */
	public void function $releaseAdvisoryLockVerified(required string name, numeric retrySeconds = 5, string holder = "") {
		local.deadline = GetTickCount() + arguments.retrySeconds * 1000;
		while (true) {
			if (
				$tryReleaseAdvisoryLock(name = arguments.name)
				|| !$isAdvisoryLockHeld(name = arguments.name, holder = arguments.holder)
			) {
				return;
			}
			if (GetTickCount() >= local.deadline) {
				Throw(
					type = "Wheels.AdvisoryLockReleaseFailed",
					message = "Advisory lock '#arguments.name#' is still held after #arguments.retrySeconds# seconds of release attempts.",
					extendedInfo = "The lock belongs to the pooled database session that acquired it, and the release kept running on other sessions. It stays held until that connection closes or releases it."
				);
			}
			Sleep(100);
		}
	}

	/**
	 * Reports whether this adapter supports standalone advisory locks — i.e.,
	 * `$acquireAdvisoryLock` / `$releaseAdvisoryLock` can be invoked directly
	 * (no enclosing transaction or extension setup required) and will succeed.
	 *
	 * Adapters that throw `Wheels.AdvisoryLockNotSupported` from the lock
	 * methods, or that require additional context (transaction wrapper,
	 * DBMS package setup) should leave this default in place. Adapters that
	 * accept a direct call override to return `true`. Used by the test suite
	 * to skip lock specs on adapters where the primitive isn't standalone
	 * callable; callers in application code can also consult it before
	 * dispatching to `withAdvisoryLock`.
	 */
	public boolean function $supportsAdvisoryLocks() {
		return false;
	}

	/**
	 * Internal function. Reports whether this adapter supports transaction-scoped advisory locks —
	 * the opt-in `withAdvisoryLock(transaction = true)` path (#4198). The lock is acquired on the
	 * connection pinned by an enclosing transaction, so it covers the callback's own queries and
	 * (where the lock is transaction-scoped) auto-releases when that transaction ends.
	 *
	 * Distinct from `$supportsAdvisoryLocks()`, which reports standalone (session) support; an
	 * adapter may support one and not the other. SQL Server supports both with a session-owned
	 * `sp_getapplock @LockOwner = 'Session'` lock, on the transaction-pinned connection here.
	 */
	public boolean function $supportsTransactionalAdvisoryLock() {
		return false;
	}

	/**
	 * Internal function. Reports whether this adapter's transaction-scoped lock is actually
	 * session-scoped and so must be released explicitly before the transaction closes (#4198).
	 * MySQL's `GET_LOCK` and SQL Server's `sp_getapplock @LockOwner = 'Session'` are session- not
	 * transaction-scoped: pinning them to the transaction's connection still guards the callback, but
	 * they do not auto-release at transaction end, so the caller releases them with
	 * `$releaseAdvisoryLockTransactional()` first. PostgreSQL (`pg_advisory_xact_lock`) auto-releases
	 * at transaction end and leaves this false.
	 */
	public boolean function $transactionalAdvisoryLockIsSessionScoped() {
		return false;
	}

	/**
	 * Internal function. Acquires a transaction-scoped advisory lock on the current (pinned)
	 * connection (#4198). Called only inside an open transaction, and only after
	 * `$supportsTransactionalAdvisoryLock()` has reported true, so the default is never reached in
	 * practice; it throws for safety. Throws `Wheels.AdvisoryLockTimeout` when the lock cannot be
	 * taken in time.
	 */
	public void function $acquireAdvisoryLockTransactional(required string name, numeric timeout = 10) {
		Throw(
			type = "Wheels.AdvisoryLockNotSupported",
			message = "Transaction-scoped advisory locks are not supported for this database adapter.",
			extendedInfo = "The #GetMetaData(this).name# adapter does not implement transaction-scoped advisory locking. Call withAdvisoryLock() without transaction = true, or use a database that supports it (PostgreSQL, MySQL, or SQL Server)."
		);
	}

	/**
	 * Internal function. Releases a transaction-scoped advisory lock before the transaction closes
	 * (#4198). Only session-scoped locks (MySQL, SQL Server) need this; a transaction-scoped lock
	 * (PostgreSQL) auto-releases at transaction end, so the default is a no-op.
	 */
	public void function $releaseAdvisoryLockTransactional(required string name) {
	}

	/**
	 * Internal function. The connection attributes for an advisory-lock query, built the SAME way the
	 * model's own query path does (`$performQuery`): empty username/password are OMITTED (#4198). This
	 * matters for the transaction-scoped path: on Adobe CF a query with `{datasource}` and one with
	 * `{datasource, username:"", password:""}` resolve to DIFFERENT pooled connections, so a lock taken
	 * with the always-on form lands on a different connection than the model's writes — the writes then
	 * run outside the lock's transaction and are not rolled back with it. Matching the model's form
	 * pins the lock and the callback's queries to one connection on every engine. Lucee treats the two
	 * forms as the same connection, which is why this only surfaced on Adobe.
	 *
	 * The datasource is resolved through `$effectiveDataSource()`, exactly as `$performQuery` does, so a
	 * non-shared (tenant) model takes the lock on its tenant datasource — the same one its writes use —
	 * rather than on the default datasource.
	 */
	public struct function $advisoryLockConnection() {
		local.conn = {datasource = $effectiveDataSource()};
		if (Len(variables.username)) {
			local.conn.username = variables.username;
		}
		if (Len(variables.password)) {
			local.conn.password = variables.password;
		}
		return local.conn;
	}

	/**
	 * Reports whether auto-derived property names should be lowercased.
	 *
	 * When a model declares no property() mappings, Wheels derives its
	 * properties from the database column metadata. Most databases either
	 * preserve the declared identifier case (SQL Server, MySQL, SQLite) or
	 * fold unquoted identifiers to lowercase (PostgreSQL, CockroachDB); in
	 * both cases the reported column name is the correct property name as-is,
	 * so the default preserves it. Databases that fold unquoted identifiers to
	 * a non-meaningful UPPERCASE default (Oracle, H2) override this to return
	 * `true`, so Wheels lowercases the derived property name instead of
	 * exposing e.g. `FIRSTNAME`.
	 */
	public boolean function $lowerCaseColumnNames() {
		return false;
	}

	/**
	 * Returns the SQL clause for pessimistic row locking (e.g., "FOR UPDATE").
	 * Individual database adapters override this when the default is not appropriate.
	 */
	public string function $forUpdateClause() {
		return "FOR UPDATE";
	}

	/**
	 * Returns the SQL clause used to limit (and optionally offset) query results.
	 * Individual database adapters override this when their dialect differs (e.g. Oracle
	 * uses OFFSET/FETCH). The adapter type already identifies the database product, so
	 * no per-query metadata probe is needed to choose the syntax.
	 */
	public string function $limitOffsetClause(required numeric limit, required numeric offset) {
		local.rv = "LIMIT " & arguments.limit;
		if (arguments.offset) {
			local.rv &= Chr(13) & Chr(10) & "OFFSET " & arguments.offset;
		}
		return local.rv;
	}

	/**
	 * Whether this adapter's OFFSET emulation needs the limit clamped to the rows remaining after the
	 * offset (the query builder runs a COUNT first when it does). Native LIMIT/OFFSET dialects do not.
	 */
	public boolean function $offsetNeedsRowCount() {
		return false;
	}

	/**
	 * Remove the maxRows argument and add a limit argument instead.
	 * The args argument is the original arguments passed in by reference so we just modify it without passing it back.
	 */
	public void function $convertMaxRowsToLimit(required struct args) {
		if (StructKeyExists(arguments.args, "maxRows") && arguments.args.maxRows > 0) {
			arguments.args.limit = arguments.args.maxRows;
			StructDelete(arguments.args, "maxRows");
		}
	}

	/**
	 * Internal function.
	 */
	public string function $comment(required string text) {
		return "/* " & arguments.text & " */";
	}

	/**
	 * Check if SQL contains a GROUP BY clause and an aggregate function in the WHERE clause.
	 * If so, move the SQL to a new HAVING clause instead (after GROUP BY).
	 * The args argument is the original arguments passed in by reference so we just modify it without passing it back.
	 */
	public void function $moveAggregateToHaving(required struct args) {
		local.hasAggregate = false;
		local.hasGroupBy = false;
		local.havingPos = 0;
		local.iEnd = ArrayLen(arguments.args.sql);

		// Cheap GROUP BY scan first — the rewrite below is only needed when a GROUP BY
		// is present, so skip the per-fragment aggregate regex entirely otherwise.
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			if (IsSimpleValue(arguments.args.sql[local.i]) && Left(arguments.args.sql[local.i], 8) == "GROUP BY") {
				local.hasGroupBy = true;
				local.havingPos = local.i + 1;
			}
		}
		if (!local.hasGroupBy) {
			return;
		}

		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			if (IsSimpleValue(arguments.args.sql[local.i]) && $isAggregateFunction(arguments.args.sql[local.i])) {
				local.hasAggregate = true;
				break;
			}
		}
		if (local.hasGroupBy && local.hasAggregate) {
			ArrayAppend(arguments.args.sql, "");
			ArrayInsertAt(arguments.args.sql, local.havingPos, "HAVING");
			local.sql = [];
			local.iEnd = ArrayLen(arguments.args.sql);
			for (local.i = 1; local.i <= local.iEnd; local.i++) {
				if (IsSimpleValue(arguments.args.sql[local.i])) {
					if ($isAggregateFunction(arguments.args.sql[local.i])) {
						ArrayDeleteAt(local.sql, ArrayLen(local.sql));
						local.i++;
						local.havingPos = local.havingPos - 3;
					} else {
						ArrayAppend(local.sql, arguments.args.sql[local.i]);
					}
				} else {
					ArrayAppend(local.sql, arguments.args.sql[local.i]);
				}
			}
			local.pos = local.havingPos;
			local.iEnd = ArrayLen(arguments.args.sql);
			for (local.i = 1; local.i <= local.iEnd; local.i++) {
				if (IsSimpleValue(arguments.args.sql[local.i]) && $isAggregateFunction(arguments.args.sql[local.i])) {
					if (local.pos != local.havingPos) {
						local.pos++;
						ArrayInsertAt(local.sql, local.pos, arguments.args.sql[local.i - 1]);
					}
					local.pos++;
					ArrayInsertAt(local.sql, local.pos, arguments.args.sql[local.i]);
					local.pos++;
					ArrayInsertAt(local.sql, local.pos, arguments.args.sql[local.i + 1]);
				}
			}
			arguments.args.sql = local.sql;
		}
	}

	/**
	 * Internal function.
	 *
	 * @$captureResult Pass `false` when the caller reads neither the cfquery result
	 * struct nor a generated key (the bulk paths). The `result` attribute is then
	 * omitted, which is what stops Lucee asking the driver for generated keys.
	 */
	public struct function $performQuery(
		required array sql,
		required boolean parameterize,
		numeric limit = 0,
		numeric offset = 0,
		string dataSource = variables.dataSource,
		string $primaryKey = "",
		string $debugName = "query",
		boolean $captureResult = true
	) {
		arguments.dataSource = $effectiveDataSource(arguments.dataSource);

		local.queryAttributes = {};
		local.queryAttributes.dataSource = arguments.dataSource;
		local.queryAttributes.username = variables.username;
		local.queryAttributes.password = variables.password;
		// A `result` attribute is not free: Lucee requests generated keys
		// (Statement.RETURN_GENERATED_KEYS) for any cfquery that has one, and the
		// Oracle driver implements that by appending `RETURNING ROWID INTO ?` to every
		// INSERT. Oracle rejects that after `INSERT ... SELECT`, so insertAll() failed
		// with ORA-03048 on Lucee (#3653). Callers that read neither the result nor a
		// key opt out with $captureResult=false.
		if (arguments.$captureResult) {
			local.queryAttributes.result = "local.wheels.result";
		}
		local.queryAttributes.name = "local." & arguments.$debugName;
		if (StructKeyExists(local.queryAttributes, "username") && !Len(local.queryAttributes.username)) {
			StructDelete(local.queryAttributes, "username");
		}
		if (StructKeyExists(local.queryAttributes, "password") && !Len(local.queryAttributes.password)) {
			StructDelete(local.queryAttributes, "password");
		}

		// Set queries in Lucee to not preserve single quotes on the entire cfquery block (we'll handle this individually in the SQL statement instead).
		if ($get("serverName") == "Lucee") {
			local.queryAttributes.psq = false;
		}

		// Add a key as a comment for cached queries to ensure query is unique for the life of this application.
		local.comment = "";
		if (StructKeyExists(arguments, "cachedwithin")) {
			local.comment = $comment("cachekey:#$get("cacheKey")#");
		}

		// Overloaded arguments are settings for the query.
		// Copy only the non-excluded keys by reference — Duplicate(arguments) would
		// deep-clone the entire SQL fragment array (including param structs) per query.
		for (local.key in arguments) {
			if (!ListFindNoCase("sql,parameterize,$debugName,limit,offset,$primaryKey,$captureResult", local.key)) {
				local.queryAttributes[local.key] = arguments[local.key];
			}
		}
		return $executeQuery(
			queryAttributes = local.queryAttributes,
			sql = arguments.sql,
			parameterize = arguments.parameterize,
			limit = arguments.limit,
			offset = arguments.offset,
			comment = local.comment,
			debugName = arguments.$debugName,
			primaryKey = arguments.$primaryKey
		);
	}

	/**
	 * Generates a multi-row INSERT statement as an array compatible with `$querySetup()`.
	 * Default shape is `INSERT INTO ... VALUES (?,?), (?,?), ...` (SQL standard table value
	 * constructor) — used by every adapter except Oracle, which overrides this method to
	 * emit `INSERT INTO ... SELECT ... FROM dual UNION ALL ...` (see OracleModel).
	 */
	public array function $bulkInsertSQL(
		required string tableName,
		required array columns,
		required array validProperties,
		required array records,
		required numeric batchStart,
		required numeric batchEnd,
		required struct propertyInfo
	) {
		local.sql = [];

		local.colList = "";
		for (local.col in arguments.columns) {
			if (Len(local.colList)) {
				local.colList &= ", ";
			}
			local.colList &= $quoteIdentifier(local.col);
		}

		ArrayAppend(local.sql, "INSERT INTO #arguments.tableName# (#local.colList#) VALUES ");

		local.propCount = ArrayLen(arguments.validProperties);
		for (local.r = arguments.batchStart; local.r <= arguments.batchEnd; local.r++) {
			if (local.r > arguments.batchStart) {
				ArrayAppend(local.sql, ", ");
			}
			ArrayAppend(local.sql, "(");
			for (local.p = 1; local.p <= local.propCount; local.p++) {
				if (local.p > 1) {
					ArrayAppend(local.sql, ", ");
				}
				local.propName = arguments.validProperties[local.p];
				local.val = StructKeyExists(arguments.records[local.r], local.propName) ? arguments.records[local.r][local.propName] : "";
				ArrayAppend(local.sql, $buildBulkParam(
					value = local.val,
					propName = local.propName,
					propertyInfo = arguments.propertyInfo
				));
			}
			ArrayAppend(local.sql, ")");
		}

		return local.sql;
	}

	/**
	 * Generates database-specific UPSERT SQL as an array compatible with `$querySetup()`.
	 * Base implementation throws an error — each adapter must override with its own syntax.
	 *
	 * @tableName The quoted table name.
	 * @columns Array of column names to insert/update.
	 * @uniqueBy Array of column names forming the unique constraint.
	 * @updateColumns Array of column names to update on conflict.
	 * @validProperties Array of model property names corresponding to `columns`.
	 * @records Array of record structs.
	 * @batchStart Starting index in the records array.
	 * @batchEnd Ending index in the records array.
	 * @propertyInfo Struct of model property metadata.
	 */
	public array function $upsertSQL(
		required string tableName,
		required array columns,
		required array uniqueBy,
		required array updateColumns,
		required array validProperties,
		required array records,
		required numeric batchStart,
		required numeric batchEnd,
		required struct propertyInfo
	) {
		Throw(
			type = "Wheels.UpsertNotSupported",
			message = "Upsert is not supported by this database adapter.",
			extendedInfo = "Override `$upsertSQL()` in the specific database adapter to enable upsert support."
		);
	}

	/**
	 * Builds parameter struct for a single value in a bulk operation.
	 * Used by adapter bulk insert and upsert implementations.
	 */
	public struct function $buildBulkParam(
		required string value,
		required string propName,
		required struct propertyInfo
	) {
		local.propInfo = arguments.propertyInfo[arguments.propName];
		return {
			value: arguments.value,
			type: local.propInfo.type,
			dataType: local.propInfo.dataType,
			scale: local.propInfo.scale,
			null: (!Len(arguments.value) && local.propInfo.nullable)
		};
	}

}
