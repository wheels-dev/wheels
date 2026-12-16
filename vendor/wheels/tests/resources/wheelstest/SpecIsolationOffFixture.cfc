/**
 * Fixture for SpecIsolationSpec: a bundle that does not ask for isolation. Its row must
 * still be there after the run, as it always has been.
 */
component extends="wheels.WheelsTest" {

	function run() {

		g = application.wo;

		describe("A bundle without isolation", () => {

			it("commits what it writes", () => {
				g.model("tag").create(name = "iso-off", transaction = "commit");
				expect(g.model("tag").count(where = "name = 'iso-off'", reload = true)).toBe(1);
			});

		});

	}

}
