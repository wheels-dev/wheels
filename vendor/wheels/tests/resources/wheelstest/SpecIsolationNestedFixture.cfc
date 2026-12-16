/**
 * Fixture for SpecIsolationSpec: raw `transaction` blocks in the code under test, inside a
 * spec that runs with per-spec transaction isolation. SpecIsolationSpec runs this bundle
 * and then looks at which rows are left.
 */
component extends="wheels.WheelsTest" {

	this.isolation = "transaction";

	function run() {

		g = application.wo;

		describe("Raw transaction blocks inside an isolated spec", () => {

			it("runs a nested transaction block", () => {
				transaction {
					QueryExecute(
						"INSERT INTO c_o_r_e_tags (name) VALUES ('iso-nested')",
						[],
						{datasource = g.get("dataSourceName")}
					);
				}
				expect(g.model("tag").count(where = "name = 'iso-nested'", reload = true)).toBe(1);
			});

			it("runs a nested transaction block that commits explicitly", () => {
				transaction {
					QueryExecute(
						"INSERT INTO c_o_r_e_tags (name) VALUES ('iso-committed')",
						[],
						{datasource = g.get("dataSourceName")}
					);
					transaction action="commit";
					QueryExecute(
						"INSERT INTO c_o_r_e_tags (name) VALUES ('iso-after-commit')",
						[],
						{datasource = g.get("dataSourceName")}
					);
				}
				expect(g.model("tag").count(where = "name = 'iso-committed'", reload = true)).toBe(1);
				expect(g.model("tag").count(where = "name = 'iso-after-commit'", reload = true)).toBe(1);
			});

		});

	}

}
