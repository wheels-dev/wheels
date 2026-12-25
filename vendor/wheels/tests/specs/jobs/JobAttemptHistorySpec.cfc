/**
 * Opt-in per-attempt job history (#4497). With set(jobsAttemptHistory = true), one
 * wheels_job_attempts row is written when an attempt is claimed (startedAt, claimedBy) and
 * finished when it ends (finishedAt, outcome, error) on the worker path and processQueue()
 * (including the shared $processJob path). The outcome is completed, retried, failed, fenced,
 * deferred (busy lease) or reaped. With the setting off — the default — nothing is written, no
 * table is created and no extra query runs. Attempt rows are purged with the job's own rows.
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("per-attempt job history (##4497)", function() {

			beforeEach(function() {
				new wheels.Job().$ensureJobTable();
				new wheels.Job().$jobLeaseLock();
				$cleanup();
				$dropAttemptsTable();
			});

			afterEach(function() {
				application.wheels.jobsAttemptHistory = false;
				$cleanup();
				$dropAttemptsTable();
			});

			it("is off by default", function() {
				expect(application.wheels.jobsAttemptHistory).toBeFalse();
				expect(new wheels.Job().$jobAttemptHistoryEnabled()).toBeFalse();
			});

			it("with the setting off, the recording helpers run no query and create no table", function() {
				application.wheels.jobsAttemptHistory = false;
				$dropAttemptsTable();
				var counter = {sqlCount = 0};
				var probe = new wheels.Job();
				prepareMock(probe);
				var clocks = {};
				clocks[application.wheels.dataSourceName] = new wheels.tests._assets.jobs.CountingJobClock(
					datasource = application.wheels.dataSourceName,
					job = probe,
					counter = counter
				);
				probe.$property(propertyName = "$jobClocks", propertyScope = "variables", mock = clocks);

				probe.$startJobAttempt(jobId = CreateUUID(), attempt = 1);
				probe.$finishJobAttempt(jobId = CreateUUID(), attempt = 1, outcome = "completed");

				expect(counter.sqlCount).toBe(0, "the history helpers must run no query when jobsAttemptHistory is off");
				expect(new wheels.JobSchema().hasTable("wheels_job_attempts")).toBeFalse("no table is created while the setting is off");
			});

			it("with the setting off, both processing paths complete with no attempt table created", function() {
				application.wheels.jobsAttemptHistory = false;
				$dropAttemptsTable();
				var workerId = $enqueueJob(queue = "test_att_off_worker");
				var queueId = $enqueueJob(queue = "test_att_off_queue");

				var workerResult = new wheels.JobWorker().processNext(queues = "test_att_off_worker", timeout = 300);
				expect(workerResult.success).toBeTrue(workerResult.error);
				var queueResult = new wheels.Job().processQueue(queue = "test_att_off_queue", limit = 1);
				expect(queueResult.processed).toBe(1);

				expect($jobStatus(workerId)).toBe("completed");
				expect($jobStatus(queueId)).toBe("completed");
				expect(new wheels.JobSchema().hasTable("wheels_job_attempts")).toBeFalse("no attempt table may be created while jobsAttemptHistory is off");
			});

			it("records one completed row for a successful attempt on the worker path", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_worker_ok");
				var result = new wheels.JobWorker().processNext(queues = "test_att_worker_ok", timeout = 300);
				expect(result.success).toBeTrue(result.error);

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1, "exactly one row per attempt");
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("completed");
				expect(Len(rows[1].claimedBy)).toBeGT(0, "claimedBy records the host that ran the attempt");
				expect(rows[1].hasStarted).toBeTrue("startedAt is set when the attempt is claimed");
				expect(rows[1].hasFinished).toBeTrue("finishedAt is set when the attempt ends");
				expect(rows[1].error).toBe("");
			});

			it("records one completed row for a successful attempt on the processQueue() path", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_queue_ok");
				var result = new wheels.Job().processQueue(queue = "test_att_queue_ok", limit = 1);
				expect(result.processed).toBe(1);

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("completed");
				expect(rows[1].hasFinished).toBeTrue();
			});

			it("records the attempt on the shared $processJob path too", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_pj");
				var processor = new wheels.Job();
				prepareMock(processor);
				makePublic(processor, "$processJob");
				var jobRow = {
					id = id,
					jobClass = "wheels.tests._assets.jobs.ProcessOrdersJob",
					queue = "test_att_pj",
					data = "{}",
					attempts = 0,
					maxRetries = 3
				};
				var result = processor.$processJob(jobRow = jobRow);
				expect(result.success).toBeTrue(result.error);

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("completed");
				expect(rows[1].hasFinished).toBeTrue();
			});

			it("records a retried row for a failed attempt that is requeued", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_retry", jobClass = "wheels.tests._assets.jobs.FailingBackoffJob", maxRetries = 3);
				var result = new wheels.JobWorker().processNext(queues = "test_att_retry", timeout = 300);
				expect(result.success).toBeFalse();

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("retried");
				expect(rows[1].hasFinished).toBeTrue();
				expect(rows[1].error).toInclude("FailingBackoffJob always fails");
			});

			it("records a failed row for the final failed attempt, and one row per attempt across a retry", function() {
				$historyOn();
				// maxRetries = 1: attempt 1 is retried, attempt 2 is the final failure.
				var id = $enqueueJob(queue = "test_att_fail", jobClass = "wheels.tests._assets.jobs.FailingBackoffJob", maxRetries = 1);
				new wheels.JobWorker().processNext(queues = "test_att_fail", timeout = 300);
				$makeDue(id);
				new wheels.JobWorker().processNext(queues = "test_att_fail", timeout = 300);

				expect($jobStatus(id)).toBe("failed");
				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(2, "one row per attempt, not one per job");
				expect($attemptOutcomes(id)).toBe("failed,retried");
				for (var row in rows) {
					expect(row.hasFinished).toBeTrue();
					expect(row.error).toInclude("FailingBackoffJob always fails");
				}
			});

			it("records a failed row on the processQueue() path when retries are exhausted", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_queue_fail", jobClass = "wheels.tests._assets.jobs.FailingBackoffJob", maxRetries = 0);
				var result = new wheels.Job().processQueue(queue = "test_att_queue_fail", limit = 1);
				expect(result.failed).toBe(1);

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].outcome).toBe("failed");
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].error).toInclude("FailingBackoffJob always fails");
			});

			it("records a deferred row for a busy lease, then the reused attempt number completes", function() {
				$historyOn();
				$holdLease("job:wheels.tests._assets.jobs.ExclusiveProbeJob");
				var id = $enqueueJob(queue = "test_att_defer", jobClass = "wheels.tests._assets.jobs.ExclusiveProbeJob");
				var first = new wheels.JobWorker().processNext(queues = "test_att_defer", timeout = 300);
				expect(first.deferred).toBeTrue();

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("deferred");
				expect(rows[1].hasFinished).toBeTrue();

				// A busy lease hands the attempt back: the next claim reuses attempt 1 and completes.
				$releaseLease("job:wheels.tests._assets.jobs.ExclusiveProbeJob");
				$makeDue(id);
				var second = new wheels.JobWorker().processNext(queues = "test_att_defer", timeout = 300);
				expect(second.success).toBeTrue(second.error);
				expect($attemptOutcomes(id)).toBe("completed,deferred");
			});

			it("records a reaped row when the reaper recovers a stalled attempt", function() {
				$historyOn();
				new wheels.Job().$ensureAttemptsTable();
				var id = $enqueueJob(queue = "test_att_reap", jobClass = "wheels.tests._assets.jobs.ProcessOrdersJob", status = "processing", attempts = 1);
				$ageRow(id);
				// The open row the claim wrote; its worker never came back.
				jobsQuery(
					"INSERT INTO wheels_job_attempts (jobId, attempt, claimedBy, startedAt) VALUES (:jobId, 1, 'dead-worker', :startedAt)",
					{
						jobId = {value = id, cfsqltype = "cf_sql_varchar"},
						startedAt = {value = jobsNow() - 7200, cfsqltype = "wheels_epoch"}
					},
					{datasource = application.wheels.dataSourceName}
				);

				var recovered = new wheels.JobWorker().checkTimeouts(timeout = 300, queues = "test_att_reap");
				expect(recovered).toBe(1);

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1);
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("reaped");
				expect(rows[1].hasFinished).toBeTrue();
				expect(rows[1].error).toInclude("timed out");
			});

			it("a reaped attempt whose worker returns late records fenced", function() {
				$historyOn();
				var id = $insertReclaimJob(queue = "test_att_fenced", mode = "complete");
				var worker = new wheels.JobWorker();
				var result = worker.processNext(queues = "test_att_fenced", timeout = 300);
				expect(result.fenced).toBeTrue();

				var rows = $attemptRows(id);
				expect(ArrayLen(rows)).toBe(1, "the rival's direct claim is not a processing path; only attempt 1 has a row");
				expect(rows[1].attempt).toBe(1);
				expect(rows[1].outcome).toBe("fenced");
				expect(rows[1].hasFinished).toBeTrue();
			});

			it("purges attempt rows with the job's own rows (worker purge)", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_purge_w");
				new wheels.JobWorker().processNext(queues = "test_att_purge_w", timeout = 300);
				expect(ArrayLen($attemptRows(id))).toBe(1);
				$ageCompleted(id);

				var purged = new wheels.JobWorker().purge(status = "completed", days = 7, queue = "test_att_purge_w");
				expect(purged).toBeGTE(1);
				expect($jobCount(id)).toBe(0);
				expect(ArrayLen($attemptRows(id))).toBe(0, "attempt rows are purged with the job's own row");
			});

			it("purges attempt rows with the job's own rows (purgeCompleted)", function() {
				$historyOn();
				var id = $enqueueJob(queue = "test_att_purge_q");
				new wheels.JobWorker().processNext(queues = "test_att_purge_q", timeout = 300);
				expect(ArrayLen($attemptRows(id))).toBe(1);
				$ageCompleted(id);

				var purged = new wheels.Job().purgeCompleted(days = 7, queue = "test_att_purge_q");
				expect(purged).toBeGTE(1);
				expect($jobCount(id)).toBe(0);
				expect(ArrayLen($attemptRows(id))).toBe(0, "attempt rows are purged with the job's own row");
			});

			it("drops the table when jobsAutoCreateTables is false and does not fail the job", function() {
				$dropAttemptsTable();
				application.wheels.jobsAutoCreateTables = false;
				try {
					var id = $enqueueJob(queue = "test_att_noauto");
					var result = new wheels.JobWorker().processNext(queues = "test_att_noauto", timeout = 300);
					expect(result.success).toBeTrue(result.error);
					expect($jobStatus(id)).toBe("completed");
					expect(new wheels.JobSchema().hasTable("wheels_job_attempts")).toBeFalse("no table is created while jobsAutoCreateTables is false");
				} finally {
					application.wheels.jobsAutoCreateTables = true;
					StructDelete(application.wheels, "$jobsAuxMissingLogged_wheels_job_attempts");
				}
			});

		});

		describe("wheels_job_attempts schema and install (##4497)", function() {

			afterEach(function() {
				$dropAttemptsTable();
				application.wheels.jobsAttemptHistory = false;
				$cleanup();
			});

			it("is not in the default tables() or the default install migration", function() {
				var schema = new wheels.JobSchema();
				var names = "";
				for (var tableDef in schema.tables()) {
					names = ListAppend(names, tableDef.name);
				}
				expect(ListFindNoCase(names, "wheels_job_attempts")).toBe(0, "the default tables() stays the four core tables");
				expect(schema.migrationSource()).notToInclude("wheels_job_attempts");
			});

			it("is included by the --attempts install migration, and the migration builds the table", function() {
				var schema = new wheels.JobSchema();
				var source = schema.migrationSource(includeAttempts = true);
				expect(source).toInclude("createTable(name = ""wheels_job_attempts""");
				expect(source).toInclude("local.t.string(columnNames = ""jobId"", limit = 36, allowNull = false);");
				expect(source).toInclude("local.t.integer(columnNames = ""attempt"", allowNull = false);");
				expect(source).toInclude("addIndex(table = ""wheels_job_attempts""");

				$dropAttemptsTable();
				// Run the generated up() through a component: the same source `wheels jobs install --attempts` writes.
				var dir = ExpandPath("/wheels/tests/_assets/jobs_attempts_install");
				if (!DirectoryExists(dir)) {
					DirectoryCreate(dir);
				}
				FileWrite(dir & "/CreateWheelsJobAttemptsProbe.cfc", source);
				var migration = CreateObject("component", "wheels.tests._assets.jobs_attempts_install.CreateWheelsJobAttemptsProbe").init();
				try {
					migration.up();
					expect(schema.hasTable("wheels_job_attempts")).toBeTrue("the --attempts migration must create the history table");
					for (var column in schema.attemptsTable().columns) {
						expect(schema.hasColumn("wheels_job_attempts", column.name)).toBeTrue("wheels_job_attempts." & column.name);
					}
					expect(schema.hasIndex("wheels_job_attempts", "idx_wjobatt_job")).toBeTrue();
				} finally {
					// Not migration.down(): it drops every job table, which the rest of the suite
					// shares. Only the attempts table this spec created is removed.
					$dropAttemptsTable();
					DirectoryDelete(dir, true);
				}
			});

		});
	}

	// ── helpers ──────────────────────────────────────────────────────

	private void function $historyOn() {
		application.wheels.jobsAttemptHistory = true;
	}

	private void function $cleanup() {
		try {
			jobsQuery("DELETE FROM wheels_jobs WHERE queue LIKE 'test_att_%'", {}, {datasource = application.wheels.dataSourceName});
		} catch (any e) {
		}
		try {
			jobsQuery(
				"DELETE FROM wheels_job_attempts WHERE jobId IN (SELECT id FROM wheels_jobs WHERE queue LIKE 'test_att_%')",
				{},
				{datasource = application.wheels.dataSourceName}
			);
		} catch (any e) {
			// The table may not exist.
		}
		try {
			jobsQuery(
				"DELETE FROM wheels_job_attempts WHERE jobId NOT IN (SELECT id FROM wheels_jobs)",
				{},
				{datasource = application.wheels.dataSourceName}
			);
		} catch (any e) {
		}
		try {
			jobsQuery(
				"DELETE FROM wheels_job_locks WHERE lockname LIKE 'job:wheels.tests._assets.jobs.%'",
				{},
				{datasource = application.wheels.dataSourceName}
			);
		} catch (any e) {
		}
	}

	private void function $dropAttemptsTable() {
		try {
			queryExecute("DROP TABLE wheels_job_attempts", {}, {datasource = application.wheels.dataSourceName});
		} catch (any e) {
			// Not there.
		}
	}

	private string function $enqueueJob(required string queue, string jobClass = "wheels.tests._assets.jobs.ProcessOrdersJob", numeric maxRetries = 3, string status = "pending", numeric attempts = 0) {
		var stamp = jobsNow() - 5;
		var id = CreateUUID();
		jobsQuery(
			"INSERT INTO wheels_jobs (id, jobClass, queue, data, priority, status, attempts, maxRetries, runAt, createdAt, updatedAt)
			VALUES (:id, :jobClass, :queue, '{}', 0, :status, :attempts, :maxRetries, :runAt, :createdAt, :updatedAt)",
			{
				id = {value = id, cfsqltype = "cf_sql_varchar"},
				jobClass = {value = arguments.jobClass, cfsqltype = "cf_sql_varchar"},
				queue = {value = arguments.queue, cfsqltype = "cf_sql_varchar"},
				status = {value = arguments.status, cfsqltype = "cf_sql_varchar"},
				attempts = {value = arguments.attempts, cfsqltype = "cf_sql_integer"},
				maxRetries = {value = arguments.maxRetries, cfsqltype = "cf_sql_integer"},
				runAt = {value = stamp, cfsqltype = "wheels_epoch"},
				createdAt = {value = stamp, cfsqltype = "wheels_epoch"},
				updatedAt = {value = stamp, cfsqltype = "wheels_epoch"}
			},
			{datasource = application.wheels.dataSourceName}
		);
		return id;
	}

	private string function $insertReclaimJob(required string queue, required string mode) {
		var id = CreateUUID();
		var stamp = jobsNow() - 5;
		var data = SerializeJSON({jobId = id, queue = arguments.queue, mode = arguments.mode});
		jobsQuery(
			"INSERT INTO wheels_jobs (id, jobClass, queue, data, priority, status, attempts, maxRetries, runAt, createdAt, updatedAt)
			VALUES (:id, :jobClass, :queue, :data, 0, 'pending', 0, 3, :runAt, :createdAt, :updatedAt)",
			{
				id = {value = id, cfsqltype = "cf_sql_varchar"},
				jobClass = {value = "wheels.tests._assets.jobs.ReclaimDuringPerformJob", cfsqltype = "cf_sql_varchar"},
				queue = {value = arguments.queue, cfsqltype = "cf_sql_varchar"},
				data = {value = data, cfsqltype = "cf_sql_longvarchar"},
				runAt = {value = stamp, cfsqltype = "wheels_epoch"},
				createdAt = {value = stamp, cfsqltype = "wheels_epoch"},
				updatedAt = {value = stamp, cfsqltype = "wheels_epoch"}
			},
			{datasource = application.wheels.dataSourceName}
		);
		return id;
	}

	private void function $makeDue(required string id) {
		jobsQuery(
			"UPDATE wheels_jobs SET runAt = :runAt WHERE id = :id",
			{
				runAt = {value = jobsNow() - 5, cfsqltype = "wheels_epoch"},
				id = {value = arguments.id, cfsqltype = "cf_sql_varchar"}
			},
			{datasource = application.wheels.dataSourceName}
		);
	}

	private void function $ageRow(required string id) {
		var old = jobsNow() - 7200;
		jobsQuery(
			"UPDATE wheels_jobs SET updatedAt = :old WHERE id = :id",
			{
				old = {value = old, cfsqltype = "wheels_epoch"},
				id = {value = arguments.id, cfsqltype = "cf_sql_varchar"}
			},
			{datasource = application.wheels.dataSourceName}
		);
	}

	private void function $ageCompleted(required string id) {
		var old = jobsNow() - 30 * 86400;
		jobsQuery(
			"UPDATE wheels_jobs SET completedAt = :old WHERE id = :id",
			{
				old = {value = old, cfsqltype = "wheels_epoch"},
				id = {value = arguments.id, cfsqltype = "cf_sql_varchar"}
			},
			{datasource = application.wheels.dataSourceName}
		);
	}

	private string function $jobStatus(required string id) {
		var q = jobsQuery(
			"SELECT status FROM wheels_jobs WHERE id = :id",
			{id = {value = arguments.id, cfsqltype = "cf_sql_varchar"}},
			{datasource = application.wheels.dataSourceName}
		);
		return q.recordCount ? q.status : "";
	}

	private numeric function $jobCount(required string id) {
		var q = jobsQuery(
			"SELECT COUNT(*) AS cnt FROM wheels_jobs WHERE id = :id",
			{id = {value = arguments.id, cfsqltype = "cf_sql_varchar"}},
			{datasource = application.wheels.dataSourceName}
		);
		return Val(q.cnt);
	}

	private array function $attemptRows(required string jobId) {
		var rows = [];
		var q = jobsQuery(
			"SELECT attempt, claimedBy, outcome, error,
				CASE WHEN startedAt IS NULL THEN 0 ELSE 1 END AS hasStarted,
				CASE WHEN finishedAt IS NULL THEN 0 ELSE 1 END AS hasFinished
			FROM wheels_job_attempts WHERE jobId = :jobId ORDER BY attempt ASC, startedAt ASC",
			{jobId = {value = arguments.jobId, cfsqltype = "cf_sql_varchar"}},
			{datasource = application.wheels.dataSourceName}
		);
		for (var i = 1; i <= q.recordCount; i++) {
			ArrayAppend(rows, {
				attempt = Val(q.attempt[i]),
				claimedBy = IsNull(q.claimedBy[i]) ? "" : ToString(q.claimedBy[i]),
				outcome = IsNull(q.outcome[i]) ? "" : ToString(q.outcome[i]),
				error = IsNull(q.error[i]) ? "" : ToString(q.error[i]),
				hasStarted = Val(q.hasStarted[i]) == 1,
				hasFinished = Val(q.hasFinished[i]) == 1
			});
		}
		return rows;
	}

	private string function $attemptOutcomes(required string jobId) {
		var outcomes = [];
		for (var row in $attemptRows(arguments.jobId)) {
			ArrayAppend(outcomes, row.outcome);
		}
		ArraySort(outcomes, "text", "asc");
		return ArrayToList(outcomes, ",");
	}

	private void function $holdLease(required string name) {
		new wheels.Job().$jobLeaseLock().tryAcquire(name = arguments.name, owner = "spec-other-server", host = "other", now = 500, expiresAt = 9000000000000);
	}

	private void function $releaseLease(required string name) {
		new wheels.Job().$jobLeaseLock().release(name = arguments.name, owner = "spec-other-server");
	}

	/**
	 * Now on the jobs clock (wheels.JobClock): UTC epoch seconds from the database's clock, which
	 * job rows are stamped with.
	 */
	private numeric function jobsNow() {
		return new wheels.Job().$jobClock().nowEpoch();
	}

	/**
	 * queryExecute() with wheels_epoch timestamp parameters, as the jobs code binds them.
	 */
	private any function jobsQuery(required string sql, struct params = {}, struct options = {}) {
		return new wheels.Job().$jobClock().query(arguments.sql, arguments.params, arguments.options);
	}

}
