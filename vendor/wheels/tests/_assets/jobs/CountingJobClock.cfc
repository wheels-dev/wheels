/**
 * A wheels.JobClock that counts the statements prepared through it, for the attempt-history
 * specs asserting that jobsAttemptHistory = false adds no queries (#4497). Every query the jobs
 * code runs goes through prepare(): query() calls it, and the guarded UPDATEs call it directly.
 */
component extends="wheels.JobClock" {

	public any function init(required string datasource, required any job, required struct counter) {
		super.init(datasource = arguments.datasource, job = arguments.job);
		variables.counter = arguments.counter;
		return this;
	}

	public struct function prepare(required string sql, struct params = {}) {
		variables.counter.sqlCount++;
		return super.prepare(argumentCollection = arguments);
	}

}
