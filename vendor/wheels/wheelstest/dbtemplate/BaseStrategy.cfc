/**
 * Shared rules for the test database template clone strategies
 * (`wheels.wheelstest.DatabaseTemplate`).
 *
 * A strategy is the per-database part of the template: it names the database
 * behind a datasource, counts and drops what is in it, and copies it. Every
 * strategy implements:
 *
 *   strategyName()                                    "sqlite" | "postgresql"
 *   databaseName(dataSource)                          name of the database behind the datasource
 *   objectCount(dataSource)                           tables/views in it (0 = empty)
 *   reset(dataSource)                                 drop everything in it
 *   cloneDatabase(dataSource, templateName, target, adminDataSource)
 *                                                     create or replace `target` as a copy
 *
 * Database and file names end up in DDL and in file paths, where they cannot be
 * bound as parameters. `validateName()` is the one allowlist every such name
 * goes through, at the point of use.
 */
component output="false" {

	/**
	 * Longest accepted name. PostgreSQL truncates identifiers at 63 bytes, which
	 * would let two different names reach the same database.
	 */
	variables.MAX_NAME_LENGTH = 63;

	public any function init() {
		return this;
	}

	/**
	 * Returns `name` when it is 1-63 letters, digits and underscores; throws
	 * `Wheels.TestDatabaseTemplateInvalidName` otherwise. The rejected value is
	 * never echoed in the message.
	 *
	 * The check is a negated character class, not an anchored pattern: `$` also
	 * matches before a trailing line break, so `^[A-Za-z0-9_]+$` would accept a
	 * name that ends in one.
	 *
	 * @name   The database (or file base) name to check.
	 * @label  What the name is, for the error message.
	 */
	public string function validateName(required string name, string label = "database name") {
		if (
			!Len(arguments.name)
			|| Len(arguments.name) > variables.MAX_NAME_LENGTH
			|| ReFind("[^A-Za-z0-9_]", arguments.name)
		) {
			throw(
				type = "Wheels.TestDatabaseTemplateInvalidName",
				message = "The #arguments.label# must be 1 to #variables.MAX_NAME_LENGTH# characters long and contain only letters, digits and underscores."
			);
		}
		return arguments.name;
	}

	/**
	 * Double-quotes an identifier for SQL. Callers validate the name first; the
	 * quotes keep its case, they are not what makes it safe.
	 */
	public string function $quoteIdentifier(required string name) {
		return '"' & Replace(arguments.name, '"', '""', "all") & '"';
	}

}
