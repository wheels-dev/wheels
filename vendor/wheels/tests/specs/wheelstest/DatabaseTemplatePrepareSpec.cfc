/**
 * wheels.wheelstest.DatabaseTemplate: what prepare() and cloneTo() do, step by
 * step, for each state the template can be in.
 *
 * The template database and the migrator are replaced by in-memory fakes
 * (DatabaseTemplateFake and DatabaseTemplateFakeStrategy in
 * tests/_assets/wheelstest), so this runs the same on every engine and
 * database. The migration files are real files in a temp directory and the
 * fingerprint, the manifest comparison and the safety rules are the real code.
 * `fake.log.calls` records what would have touched the database, in order:
 *
 *   reset            the template was emptied
 *   store:building   the manifest was written, marked as not finished
 *   migrate          the migrator ran migrateToLatest() on the template
 *   store:ready      the manifest was written, marked as finished
 *   clone:A>B        database A was copied to B
 *   verify:D         the copy was read back through datasource D
 */
component extends="wheels.WheelsTest" {

	function writeMigration(required string directory, required string fileName, string content = "abc") {
		// Binary, so the bytes on disk are the same on every engine (invariant 18).
		FileWrite(arguments.directory & "/" & arguments.fileName, CharsetDecode(arguments.content, "utf-8"));
	}

	// Plain data only: the fake components hold this struct, it never holds them.
	function newFake(required string migrationsDirectory) {
		return {
			log = {calls = []},
			migrationsDirectory = arguments.migrationsDirectory,
			templateName = "myapp_test_template",
			objects = 0,
			tableExists = false,
			storedState = "",
			storedJson = "",
			migrateFails = false
		};
	}

	function newTemplate(required struct fake) {
		var fakeStrategy = new wheels.tests._assets.wheelstest.DatabaseTemplateFakeStrategy(fake = arguments.fake);
		var fakeTemplate = new wheels.tests._assets.wheelstest.DatabaseTemplateFake(dataSource = "wheels_fake_template_ds");
		fakeTemplate.useFake(fake = arguments.fake, strategy = fakeStrategy);
		return fakeTemplate;
	}

	function prepareErrorType(required any subject) {
		var state = {type = ""};
		try {
			arguments.subject.prepare();
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function cloneErrorType(required any subject, required string target) {
		var state = {type = ""};
		try {
			arguments.subject.cloneTo(target = arguments.target);
		} catch (any e) {
			state.type = e.type;
		}
		return state.type;
	}

	function run() {

		describe("DatabaseTemplate prepare", function() {

			var ctx = {root = "", fake = {}, tpl = ""};

			beforeEach(function() {
				ctx.root = $tempPath("wheels-dbtemplate-prepare-" & CreateUUID());
				DirectoryCreate(ctx.root);
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users");
				writeMigration(ctx.root, "20240102000000_add_posts.cfc", "posts");
				ctx.fake = newFake(ctx.root);
				ctx.tpl = newTemplate(ctx.fake);
			});

			afterEach(function() {
				$removeTree(ctx.root);
			});

			it("builds an empty template without emptying it first", function() {
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("rebuilt");
				expect(result.applied).toBe(2);
				expect(result.templateName).toBe("myapp_test_template");
				expect(result.strategy).toBe("fake");
				expect(result.output).toBe("fake migrator output");
				expect(result.combined).toBe(ctx.tpl.fingerprint(migrationsPath = ctx.root).combined);
				expect(ctx.fake.log.calls).toBe(["store:building", "migrate", "store:ready"]);
				expect(ctx.fake.storedState).toBe("ready");
			});

			it("does nothing when the migration files are unchanged", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("unchanged");
				expect(result.applied).toBe(0);
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
				expect(ctx.fake.storedState).toBe("ready");
			});

			it("runs the migrator without emptying the template when migrations were only added", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				writeMigration(ctx.root, "20240103000000_add_comments.cfc", "comments");
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("appended");
				expect(result.applied).toBe(1);
				expect(result.newFiles).toBe(["20240103000000_add_comments.cfc"]);
				expect(ctx.fake.log.calls).toBe(["store:building", "migrate", "store:ready"]);
				expect(ctx.fake.storedState).toBe("ready");
				// The new manifest is the recorded one now.
				ctx.fake.log.calls = [];
				expect(ctx.tpl.prepare().action).toBe("unchanged");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

			it("rebuilds from empty when an applied migration changed", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users, edited");
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("rebuilt");
				expect(result.applied).toBe(2);
				expect(result.reason).toInclude("20240101000000_create_users.cfc");
				expect(ctx.fake.log.calls).toBe(["reset", "store:building", "migrate", "store:ready"]);
			});

			it("rebuilds from empty when an applied migration was removed", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				FileDelete(ctx.root & "/20240102000000_add_posts.cfc");
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("rebuilt");
				expect(result.applied).toBe(1);
				expect(ctx.fake.log.calls).toBe(["reset", "store:building", "migrate", "store:ready"]);
			});

			it("rebuilds from empty when a new migration sorts before an applied one", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				writeMigration(ctx.root, "20240101120000_add_roles.cfc", "roles");
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("rebuilt");
				expect(result.applied).toBe(3);
				expect(ctx.fake.log.calls).toBe(["reset", "store:building", "migrate", "store:ready"]);
			});

			it("rebuilds after a prepare that failed half way", function() {
				ctx.tpl.prepare();
				writeMigration(ctx.root, "20240103000000_add_comments.cfc", "comments");
				ctx.fake.migrateFails = true;
				expect(prepareErrorType(ctx.tpl)).toBe("Wheels.TestDatabaseTemplatePrepareFailed");
				expect(ctx.fake.storedState).toBe("building");

				// By the file lists alone this is still "appended"; the unfinished
				// marker is what forces the rebuild.
				ctx.fake.migrateFails = false;
				ctx.fake.log.calls = [];
				var result = ctx.tpl.prepare();
				expect(result.action).toBe("rebuilt");
				expect(result.applied).toBe(3);
				expect(result.reason).toInclude("did not finish");
				expect(ctx.fake.log.calls).toBe(["reset", "store:building", "migrate", "store:ready"]);
				expect(ctx.fake.storedState).toBe("ready");
			});

			it("refuses to empty a database it did not build", function() {
				ctx.fake.objects = 3;
				expect(prepareErrorType(ctx.tpl)).toBe("Wheels.TestDatabaseTemplateNotOwned");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

			it("refuses a template database that is not named *_template", function() {
				ctx.fake.templateName = "myapp_development";
				expect(prepareErrorType(ctx.tpl)).toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

		});

		describe("DatabaseTemplate cloneTo", function() {

			var ctx = {root = "", fake = {}, tpl = ""};

			beforeEach(function() {
				ctx.root = $tempPath("wheels-dbtemplate-clone-" & CreateUUID());
				DirectoryCreate(ctx.root);
				writeMigration(ctx.root, "20240101000000_create_users.cfc", "users");
				ctx.fake = newFake(ctx.root);
				ctx.tpl = newTemplate(ctx.fake);
			});

			afterEach(function() {
				$removeTree(ctx.root);
			});

			it("copies a prepared template to the target", function() {
				var prepared = ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				var result = ctx.tpl.cloneTo(target = "myapp_test_2");
				expect(ctx.fake.log.calls).toBe(["clone:myapp_test_template>myapp_test_2"]);
				expect(result.target).toBe("myapp_test_2");
				expect(result.templateName).toBe("myapp_test_template");
				expect(result.combined).toBe(prepared.combined);
				expect(result.replaced).toBeFalse();
				expect(result.verified).toBeFalse();
			});

			it("reads the copy back through the datasource it is given", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				var result = ctx.tpl.cloneTo(target = "myapp_test", verifyDataSource = "myapp_test");
				expect(ctx.fake.log.calls).toBe(["clone:myapp_test_template>myapp_test", "verify:myapp_test"]);
				expect(result.verified).toBeTrue();
			});

			it("refuses to copy a template that was never prepared", function() {
				expect(cloneErrorType(ctx.tpl, "myapp_test_2")).toBe("Wheels.TestDatabaseTemplateNotPrepared");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

			it("refuses to copy a template whose prepare did not finish", function() {
				ctx.fake.migrateFails = true;
				expect(prepareErrorType(ctx.tpl)).toBe("Wheels.TestDatabaseTemplatePrepareFailed");
				ctx.fake.log.calls = [];
				expect(cloneErrorType(ctx.tpl, "myapp_test_2")).toBe("Wheels.TestDatabaseTemplateNotPrepared");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

			it("refuses a target that is not one of the template's test databases", function() {
				ctx.tpl.prepare();
				ctx.fake.log.calls = [];
				expect(cloneErrorType(ctx.tpl, "myapp_development")).toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(cloneErrorType(ctx.tpl, "myapp_test_template")).toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(cloneErrorType(ctx.tpl, "myapp_test;DROP")).toBe("Wheels.TestDatabaseTemplateInvalidName");
				expect(ArrayLen(ctx.fake.log.calls)).toBe(0);
			});

		});

	}

}
