/**
 * Fixture bundle for SpecPhaseTimingSpec, which runs it through a TestBox of its own and reads the
 * stats each spec leaves. Every suite does a known thing in its setup, body and teardown. It lives
 * outside tests/specs, so a suite run never picks it up. The spec that runs it sets
 * request.wheelsSpecTimingFixture first.
 */
component extends="wheels.WheelsTest" {

	function run() {

		g = application.wo;

		describe("timed", function() {

			beforeEach(function() {
				Sleep(30);
			});

			afterEach(function() {
				request.wheelsSpecTimingFixture.timedTeardowns = request.wheelsSpecTimingFixture.timedTeardowns + 1;
				Sleep(30);
			});

			it("passes", function() {
				Sleep(30);
				expect(true).toBeTrue();
			});

			it("fails", function() {
				fail("body boom");
			});

			it("skips itself", function() {
				skip("not today");
			});

			xit("never starts", function() {
				expect(true).toBeTrue();
			});

		});

		describe("setupThrows", function() {

			beforeEach(function() {
				Throw(type = "Wheels.SpecTimingFixture", message = "setup boom");
			});

			afterEach(function() {
				request.wheelsSpecTimingFixture.teardownAfterFailedSetup = true;
			});

			it("does not reach its body", function() {
				request.wheelsSpecTimingFixture.bodyAfterFailedSetup = true;
			});

		});

		describe("teardownThrows", function() {

			afterEach(function() {
				Throw(type = "Wheels.SpecTimingFixture", message = "teardown boom");
			});

			it("has a body that passes", function() {
				Sleep(30);
				expect(true).toBeTrue();
			});

		});

		// One statement in the setup, two in the body, three in the teardown.
		describe("sql", function() {

			beforeEach(function() {
				g.model("author").findOne(order = "id", reload = true);
			});

			afterEach(function() {
				g.model("author").findOne(order = "id", reload = true);
				g.model("author").findOne(order = "id", reload = true);
				g.model("author").findOne(order = "id", reload = true);
			});

			it("sends two statements", function() {
				g.model("author").findOne(order = "id", reload = true);
				request.wheelsSpecTimingFixture.nestedCount = ArrayLen(recordQueries(function() {
					g.model("author").findOne(order = "id", reload = true);
				}));
			});

		});

	}

}
