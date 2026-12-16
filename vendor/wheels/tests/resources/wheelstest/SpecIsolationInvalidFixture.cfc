/**
 * Fixture for SpecIsolationSpec: a bundle whose isolation setting is misspelled. None of
 * it may run, beforeEach included, and each spec must be reported as an error.
 */
component extends="wheels.WheelsTest" {

	this.isolation = "transactional";

	function run() {

		g = application.wo;

		describe("A bundle with an unknown isolation setting", () => {

			beforeEach(() => {
				g.model("tag").create(name = "iso-invalid-before", transaction = "commit");
			});

			it("is not run", () => {
				g.model("tag").create(name = "iso-invalid", transaction = "commit");
				expect(true).toBeTrue();
			});

		});

	}

}
