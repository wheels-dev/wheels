/**
 * Fixture bundle for SpecPhaseTimingSpec: a BDD bundle that extends the vendored
 * BaseSpec directly, NOT wheels.WheelsTest, so the WheelsTest phase-timing
 * lifecycle never runs for its specs. startSpecStats() still attaches the
 * `$stats` reference to each spec definition; BaseSpec.runSpec() must remove it.
 */
component extends="wheels.wheelstest.system.BaseSpec" {

	function run() {
		describe("plain", function() {
			it("passes", function() {
				expect(1).toBe(1);
			});
			xit("skips", function() {
				expect(1).toBe(1);
			});
		});
	}

}
