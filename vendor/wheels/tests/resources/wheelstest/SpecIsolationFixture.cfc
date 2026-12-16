/**
 * Fixture for SpecIsolationSpec: a bundle that asks for per-spec transaction isolation.
 * It lives outside specs/, so the suite never discovers it; SpecIsolationSpec runs it and
 * then looks at what it left in the database. Two of its specs fail on purpose.
 *
 * The core runner uses transactionMode="none", so writes that should own a transaction
 * pass transaction="commit", as an application's writes do by default.
 */
component extends="wheels.WheelsTest" {

	this.isolation = "transaction";

	function run() {

		g = application.wo;

		describe("An isolated bundle", () => {

			beforeEach(() => {
				request.$acLog = [];
				g.model("tag").create(name = "iso-before-each", transaction = "commit");
			});

			afterEach(() => {
				g.model("tag").$clearCallbacks(type = "afterCommit");
				g.model("tag").$clearCallbacks(type = "afterRollback");
				g.model("tag").create(name = "iso-after-each", transaction = "commit");
			});

			it("sees the rows it writes", () => {
				g.model("tag").create(name = "iso-model", transaction = "commit");
				QueryExecute(
					"INSERT INTO c_o_r_e_tags (name) VALUES ('iso-raw')",
					[],
					{datasource = g.get("dataSourceName")}
				);
				expect(g.model("tag").count(where = "name = 'iso-model'", reload = true)).toBe(1);
				expect(g.model("tag").count(where = "name = 'iso-raw'", reload = true)).toBe(1);
				expect(g.model("tag").count(where = "name = 'iso-before-each'", reload = true)).toBe(1);
			});

			it("starts without the previous spec's rows", () => {
				expect(g.model("tag").count(where = "name = 'iso-model'", reload = true)).toBe(0);
				expect(g.model("tag").count(where = "name = 'iso-raw'", reload = true)).toBe(0);
				// Only this spec's own beforeEach row: the previous spec's was rolled back.
				expect(g.model("tag").count(where = "name = 'iso-before-each'", reload = true)).toBe(1);
				// afterEach runs inside the spec's transaction too.
				expect(g.model("tag").count(where = "name = 'iso-after-each'", reload = true)).toBe(0);
			});

			it("fails after writing", () => {
				g.model("tag").create(name = "iso-failed", transaction = "commit");
				expect(true).toBeFalse("this spec fails on purpose");
			});

			it("errors after writing", () => {
				g.model("tag").create(name = "iso-errored", transaction = "commit");
				Throw(type = "Wheels.TestSpecIsolationBoom", message = "this spec errors on purpose");
			});

			it("keeps its earlier rows when a later save fails", () => {
				g.model("tag").create(name = "iso-kept", transaction = "commit");
				// afterSave returns false: the save's own writes are undone, nothing else.
				g.model("tagFalseCallbacks").create(name = "iso-rejected", transaction = "commit");
				expect(g.model("tag").count(where = "name = 'iso-rejected'", reload = true)).toBe(0);
				expect(g.model("tag").count(where = "name = 'iso-kept'", reload = true)).toBe(1);
			});

			it("keeps its earlier rows when a later write throws", () => {
				var state = {type = ""};
				g.model("tag").create(name = "iso-kept", transaction = "commit");
				try {
					g.model("tag").invokeWithTransaction(method = "txnCreateThenThrow", transaction = "commit");
				} catch (any e) {
					state.type = e.type;
				}
				expect(state.type).toBe("Wheels.TestNestedBoom");
				expect(g.model("tag").count(where = "name = 'txncb-beforethrow'", reload = true)).toBe(0);
				expect(g.model("tag").count(where = "name = 'iso-kept'", reload = true)).toBe(1);
			});

			it("undoes only the write made with transaction = 'rollback'", () => {
				g.model("tag").create(name = "iso-kept", transaction = "commit");
				g.model("tag").create(name = "iso-rollback-mode", transaction = "rollback");
				expect(g.model("tag").count(where = "name = 'iso-rollback-mode'", reload = true)).toBe(0);
				expect(g.model("tag").count(where = "name = 'iso-kept'", reload = true)).toBe(1);
			});

			it("treats transaction = 'savepoint' as it is treated with no transaction open", () => {
				g.model("tag").$registerCallback(type = "afterCommit", methods = "recordAfterCommit");
				g.model("tag").$registerCallback(type = "afterRollback", methods = "recordAfterRollback");
				g.model("tag").create(name = "iso-kept", transaction = "commit");
				request.$acLog = [];
				var rv = g.model("tag").invokeWithTransaction(method = "txnUnitCreateThenFalse", transaction = "savepoint");
				expect(rv).toBeFalse();
				expect(g.model("tag").count(where = "name = 'sp-unit'", reload = true)).toBe(0);
				expect(g.model("tag").count(where = "name = 'iso-kept'", reload = true)).toBe(1);
				// The unit failed as a whole, so its record gets afterRollback and never afterCommit.
				var log = ArrayToList(request.$acLog);
				expect(ListFind(log, "rollback:sp-unit")).toBeGT(0, log);
				expect(ListFind(log, "commit:sp-unit")).toBe(0, log);
			});

			it("fires afterCommit when a write's own transaction would have committed", () => {
				g.model("tag").$registerCallback(type = "afterCommit", methods = "recordAfterCommit");
				g.model("tag").$registerCallback(type = "afterRollback", methods = "recordAfterRollback");
				g.model("tag").create(name = "iso-callback", transaction = "commit");
				var log = ArrayToList(request.$acLog);
				expect(ListFind(log, "commit:iso-callback")).toBeGT(0, log);
				expect(ListFind(log, "rollback:iso-callback")).toBe(0, log);
			});

			it("fires afterRollback when a write's own transaction would have rolled back", () => {
				g.model("tag").$registerCallback(type = "afterCommit", methods = "recordAfterCommit");
				g.model("tag").$registerCallback(type = "afterRollback", methods = "recordAfterRollback");
				g.model("tag").invokeWithTransaction(method = "txnUnitCreateThenFalse", transaction = "commit");
				var log = ArrayToList(request.$acLog);
				expect(ListFind(log, "rollback:sp-unit")).toBeGT(0, log);
				expect(ListFind(log, "commit:sp-unit")).toBe(0, log);
				expect(g.model("tag").count(where = "name = 'sp-unit'", reload = true)).toBe(0);
			});

		});

	}

}
