/**
 * `wheels.wheelstest.DatabaseTemplate` with its database and migrator seams
 * replaced by the `fake` struct a spec owns, so DatabaseTemplatePrepareSpec can
 * drive `prepare()` and `cloneTo()` on every engine and database without a
 * template database. Everything else (the fingerprint, the manifest comparison,
 * the ownership and naming rules) is the real component.
 *
 * The manifest is kept as the JSON text the real component would store, so the
 * serialize/parse round trip is exercised too.
 */
component extends="wheels.wheelstest.DatabaseTemplate" output="false" {

	public any function useFake(required struct fake, required any strategy) {
		variables.fake = arguments.fake;
		variables.fakeStrategy = arguments.strategy;
		return this;
	}

	public any function $strategy() {
		return variables.fakeStrategy;
	}

	public string function $migrationsDirectory() {
		return variables.fake.migrationsDirectory;
	}

	public struct function $readRecorded() {
		local.rv = {exists = variables.fake.tableExists, state = "", manifest = {}};
		if (variables.fake.tableExists && Len(variables.fake.storedJson)) {
			local.rv.state = variables.fake.storedState;
			local.rv.manifest = $parseManifest(json = variables.fake.storedJson);
		}
		return local.rv;
	}

	public void function $storeManifest(required struct manifest, required string state) {
		if (!variables.fake.tableExists) {
			variables.fake.tableExists = true;
			variables.fake.objects = variables.fake.objects + 1;
		}
		variables.fake.storedState = arguments.state;
		variables.fake.storedJson = SerializeJSON(arguments.manifest);
		ArrayAppend(variables.fake.log.calls, "store:" & arguments.state);
	}

	public string function $migrate() {
		ArrayAppend(variables.fake.log.calls, "migrate");
		if (variables.fake.migrateFails) {
			throw(
				type = "Wheels.TestDatabaseTemplatePrepareFailed",
				message = "Migration failed while preparing the test database template (fake)."
			);
		}
		return "fake migrator output";
	}

	public void function $verifyClone(required string dataSource, required string combined, required string target) {
		ArrayAppend(variables.fake.log.calls, "verify:" & arguments.dataSource);
	}

}
