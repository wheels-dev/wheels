/**
 * Fixture bundle for SpecPhaseTimingSpec: no run() method, so TestBox runs it
 * through the xUnit UnitRunner -> BaseSpec.runTestMethod(). Those specs never
 * enter the WheelsTest BDD lifecycle either, so runTestMethod() must remove the
 * `$stats` reference startSpecStats() attaches.
 */
component extends="wheels.wheelstest.system.BaseSpec" {

	function test_passes() {
		assert(2 + 2 == 4);
	}

	function test_alsoPasses() {
		assert(true);
	}

}
