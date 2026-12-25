/**
 * Wheels CLI Module for LuCLI
 *
 * Provides code generation, migrations, testing, and server management
 * for Wheels applications. Each public function is a subcommand:
 *
 *   wheels new myapp
 *   wheels create app myapp --port=3000
 *   wheels generate model User name email
 *   wheels migrate latest
 *   wheels test --filter=models
 *   wheels start
 *
 * hint: Wheels framework CLI - create, generate, migrate, test, and manage your app
 */
component extends="modules.BaseModule" {

	function init(
		boolean verboseEnabled = false,
		boolean timingEnabled = false,
		string cwd = "",
		any timer = nullValue(),
		struct moduleConfig = {}
	) {
		super.init(argumentCollection = arguments);

		// Normalize cwd to forward slashes. Lucee 7 on Windows fails to
		// distinguish a drive-letter path (e.g. `C:\Users\cy/blog`, where
		// the backslash came from `user.dir` and the forward slash from
		// `cwd & "/" & appName`) from a URI like `http:/...`. The mixed-
		// slash form trips ResourceUtil's scheme-detection regex, which
		// extracts "c" as the scheme and throws "no Resource provider
		// available with the name [c]" before any module code runs. All-
		// forward-slash paths are accepted by both Lucee and the JDK on
		// every platform, so we normalize once here and again on every
		// canonical-path concatenation downstream.
		variables.cwd = $normalizePath(variables.cwd);

		// Resolve project root (where lucee.json / vendor/wheels lives)
		variables.projectRoot = resolveProjectRoot(variables.cwd);

		// Module root for template resolution
		variables.moduleRoot = $normalizePath(getDirectoryFromPath(getCurrentTemplatePath()));

		// Lazy-init service instances
		variables.services = {};

		return this;
	}

	/**
	 * Bootstrap-safe wrapper around `Helpers.normalizePath()` — the single
	 * source of truth for path normalisation (GH #2841). Collapses Windows
	 * backslashes to forward slashes so a mixed-slash path like
	 * `C:\Users\cy/blog` can't trip Lucee's Resource API into reading `c:`
	 * as a URI scheme (see init() comment).
	 *
	 * Helpers is instantiated directly rather than via `getService()`
	 * because `$normalizePath()` runs inside `init()` before
	 * `variables.services` exists. Helpers is a dependency-free leaf
	 * utility, so constructing it at bootstrap is cheap and safe.
	 */
	private string function $normalizePath(required string p) {
		return new services.Helpers().normalizePath(arguments.p);
	}

	/**
	 * Java-backed directoryExists() — bypasses Lucee's path resolver so
	 * paths starting with a Windows drive letter (`C:\…`) never reach
	 * ResourceUtil's scheme detection. The defensive `try/catch` honors
	 * Lucee's built-in first (in case mappings or symlinks matter) and
	 * only falls back to `java.io.File.isDirectory()` when Lucee throws.
	 *
	 * Use this in any path-existence check that runs early in `wheels
	 * new` (before the framework source is located) or in any code that
	 * constructs paths from `variables.cwd` / `File.getCanonicalPath()`.
	 */
	private boolean function $safeDirExists(required string p) {
		try {
			return directoryExists(arguments.p);
		} catch (any e) {
			return createObject("java", "java.io.File").init(arguments.p).isDirectory();
		}
	}

	/**
	 * Source the structured argument collection LuCLI handed this command.
	 *
	 * LuCLI parses the command line once and invokes the subcommand as
	 * `module.cmd(argumentCollection = argsMap)`, so the function's `arguments`
	 * scope already IS the structured map (positionals as `arg1..argN`, named
	 * options as `key=value`, and `--no-X` normalized to `key=false`). Commands
	 * migrated to ArgSpec consume that directly — no flatten to argv, no
	 * re-parse, no lossy `false` round trip (the #2855 root cause, see #2861).
	 *
	 * The fallback covers direct invocation where a caller stashed a raw argv
	 * array in the instance-level `__arguments` (internal delegation such as
	 * `create` → `new`, and unit tests). That array is reconstructed into the
	 * same structured shape LuCLI would have produced, so a command behaves
	 * identically whether LuCLI dispatched it or another command delegated to it.
	 *
	 * `__arguments` is consume-once: it is cleared on every call so a stale
	 * stash can never replay. One-shot CLI runs hid the leak, but the stdio
	 * MCP server (`wheels mcp wheels`) is a persistent process — after any
	 * delegating call (create/generate app → new) a later zero-arg tool call
	 * (e.g. wheels_test()) would otherwise re-parse the stale argv and turn
	 * into a completely different invocation.
	 */
	private struct function structuredArgs(struct callerArgs = {}) {
		// Command specs set `mod.__arguments = [...]` from OUTSIDE the
		// component, which Lucee stores on the `this` scope; internal
		// delegation assigns the unprefixed (variables) name. Consume either
		// shape so both callers reach the same dispatch.
		var raw = __arguments ?: [];
		if (!arrayLen(raw) && structKeyExists(this, "__arguments")) {
			raw = this.__arguments;
		}
		__arguments = [];
		structDelete(this, "__arguments");
		if (!structIsEmpty(arguments.callerArgs)) {
			// LuCLI (wheels-dev/LuCLI#17) adds a runtime-owned
			// __lucliMcpCall=true to every MCP tools/call and never to a
			// terminal call. Record it for this command and take it out, so no
			// command sees it as an argument of its own. Only LuCLI's own
			// hand-off reaches this branch; internal delegation (generate ->
			// new) arrives empty and keeps the outer call's answer (#3980).
			variables.$wheelsMcpCall = structKeyExists(arguments.callerArgs, "__lucliMcpCall");
			structDelete(arguments.callerArgs, "__lucliMcpCall");
			if (!structIsEmpty(arguments.callerArgs)) {
				return arguments.callerArgs;
			}
		}
		return argvToCollection(isArray(raw) ? raw : []);
	}

	/**
	 * Throws Wheels.InvalidArguments for an MCP tools/call that would create an
	 * application: that scaffolds into the MCP server's working directory, so it
	 * stays a terminal command.
	 */
	private void function $refuseAppCreationOverMcp(required string command) {
		if ($isMcpCall()) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "#arguments.command# isn't available over MCP: creating an application writes into the MCP server's working directory. Run `wheels new <name>` in a terminal instead."
			);
		}
	}

	/**
	 * True while running a command that LuCLI invoked for an MCP tools/call
	 * (see structuredArgs()). A terminal call is never one.
	 */
	public boolean function $isMcpCall() {
		return variables.$wheelsMcpCall ?: false;
	}

	/**
	 * Reconstruct LuCLI's structured argCollection from a raw argv array.
	 *
	 * Mirrors LuCLI's own `parseArguments()` normalization so the fallback path
	 * is indistinguishable from a live dispatch: `--no-X` → `X=false`, bare
	 * `--X` → `X=true`, `--key=value` → `key=value` (leading dashes stripped),
	 * and bare tokens → `arg<n>` keyed by their global position (a flag between
	 * two positionals leaves a numbering gap, exactly as LuCLI produces).
	 */
	private struct function argvToCollection(required array argv) {
		var coll = {};
		var count = 0;
		for (var raw in arguments.argv) {
			count++;
			if (left(raw, 5) == "--no-" && !find("=", raw) && len(raw) > 5) {
				coll[mid(raw, 6, len(raw))] = "false";
			} else if (left(raw, 2) == "--" && !find("=", raw) && len(raw) > 2) {
				coll[mid(raw, 3, len(raw))] = "true";
			} else {
				var eq = find("=", raw);
				if (eq > 1) {
					var key = trim(left(raw, eq - 1));
					if (left(key, 2) == "--") {
						key = mid(key, 3, len(key));
					} else if (left(key, 1) == "-") {
						key = mid(key, 2, len(key));
					}
					coll[key] = mid(raw, eq + 1, len(raw));
				} else {
					coll["arg" & count] = raw;
				}
			}
		}
		return coll;
	}

	// ─────────────────────────────────────────────────
	//  MCP framework convention — hide CLI-only commands
	// ─────────────────────────────────────────────────

	/**
	 * Declare public functions to hide from MCP tools/list.
	 *
	 * These remain reachable as CLI subcommands. Hidden because they are
	 * stateful (start/stop), destructive (new scaffolds a whole project),
	 * interactive (console), meta (mcp), alias (d), or don't translate to
	 * single-call MCP semantics (browser). Read by LuCLI >= 0.3.4 per the
	 * mcpHiddenTools() convention.
	 *
	 * Defense-in-depth (#2963 / wave-2 §5.2): every public function whose
	 * name starts with `$` is appended structurally via `getMetaData(this)`.
	 * These are the "public for specs" carve-out helpers documented in
	 * cli/CLAUDE.md — kept public only so TestBox can reach them — and must
	 * never appear in MCP `tools/list`. Without this structural sweep, a
	 * future `$publicHelperFour` added without a denylist update would leak
	 * as a callable tool. The literal `$normalizeTestFilter` /
	 * `$resolveAppTestDataSource` entries below are retained for clarity
	 * and the case where LuCLI consults the list before metadata is fully
	 * populated; the structural pass de-duplicates and catches additions.
	 */
	public array function mcpHiddenTools() {
		var hidden = [
			"main",     // bare `wheels` no-args dispatch target — not an MCP tool
			"mcp",      // meta command — prints MCP setup instructions
			// write .mcp.json / .opencode.json into the project. An assistant
			// provisioning its own MCP config is a side-effecting setup step, not
			// a query — the same reasoning as `docs` below.
			"setup",
			"map",      // deprecated forwarder for the same thing (snapshot 2499)
			"d",        // alias for destroy
			"g",        // alias for generate
			"dbmigrate", // alias for migrate — a duplicate tool with no inputSchema otherwise
			"new",      // scaffolds a whole new Wheels project
			"create",   // `create app` runs new() — same reason (#3910)
			"console",  // interactive CFML REPL — not usable over stdio
			"deploy",   // SSH/pushes/restarts on remote hosts — side effects off-machine (#2963)
			"start",    // dev server lifecycle (stateful)
			"stop",     // dev server lifecycle (stateful)
			"engines",  // dev server lifecycle (stateful — RustCFML backend)
			"browser",  // multi-step browser testing flow
			"jobs",     // `jobs work` is a long-lived poll loop — no single-call MCP semantics (like start/stop)
			"coverage", // instruments app/ on disk then runs the suite — stateful, not single-call MCP semantics
			"framework", // `framework install` writes the framework into vendor/wheels/ — a side-effecting install, not a query
			// downloads a ~30 MB bundle from GitHub and unpacks it into the CLI
			// home — a side-effecting install step, not a query
			"docs",
			"mcpToolSpecs", // per-tool inputSchema registry read by LuCLI — not itself a tool
			"onMissingMethod", // unknown-command handler (#3890) — a CFML hook, not a tool
			// $-prefixed internal helpers. Public ONLY so TestCommandSpec can
			// unit-test them directly (the cli/CLAUDE.md "public for specs"
			// carve-out) — they are not commands and must never surface as MCP
			// tools. LuCLI matches these case-insensitively (McpCommand lowercases
			// both the entry and the discovered function name).
			"$normalizeTestFilter",
			"$resolveAppTestDataSource"
		];

		// Structural sweep — discover every $-prefixed PUBLIC function on
		// this module via getMetaData(this).functions and add anything not
		// already listed. Defense-in-depth so a future $-helper added without
		// a denylist update can't accidentally leak as an MCP tool.
		try {
			var meta = getMetaData(this);
			if (structKeyExists(meta, "functions") && isArray(meta.functions)) {
				for (var fn in meta.functions) {
					if (
						structKeyExists(fn, "name")
						&& structKeyExists(fn, "access")
						&& fn.access == "public"
						&& left(fn.name, 1) == "$"
						&& !arrayContainsNoCase(hidden, fn.name)
					) {
						arrayAppend(hidden, fn.name);
					}
				}
			}
		} catch (any e) {
			// Reflection failure: fall through to the literal denylist.
			// The hard-coded $-entries above still cover the two known cases.
		}

		return hidden;
	}

	/**
	 * MCP tool input schemas, keyed by tool name. Read by LuCLI's MCP server
	 * per the same optional-convention mechanism as mcpHiddenTools(), so the
	 * stdio `tools/list` advertisement carries a populated inputSchema.
	 *
	 * Why this exists (#2963): Module command functions declare no formal
	 * parameters — they consume LuCLI's structured argCollection — so the
	 * runtime's signature-derived schema is `{properties: {}}` with
	 * `additionalProperties: false`, which tells MCP clients the tools take
	 * no arguments at all. Each entry below is built from the SAME ArgSpec
	 * builder the command's parse helper uses, so the CLI parse surface and
	 * the MCP advertisement cannot drift.
	 *
	 * Verified over stdio on the pinned LuCLI runtime (0.6.1): every entry
	 * below is advertised as its tool's inputSchema. LuCLI passes tools/call
	 * arguments as NAMED keys, positionals included, which ArgSpec.parse()
	 * binds by name when no positional token is present. `info` and
	 * `validate` read no arguments, so their empty schema is accurate;
	 * `deploy` is hidden from MCP (see mcpHiddenTools()).
	 */
	public struct function mcpToolSpecs() {
		return {
			"analyze" = analyzeArgSpec().toInputSchema(),
			"db"      = dbArgSpec().toInputSchema(),
			"destroy" = destroyArgSpec().toInputSchema(),
			"doctor"  = verboseFlagSpec().toInputSchema(),
			"generate" = generateArgSpec().toInputSchema(),
			"lookup"  = lookupArgSpec().toInputSchema(),
			"migrate" = migrateArgSpec().toInputSchema(),
			"notes"   = notesArgSpec().toInputSchema(),
			"packages" = packagesArgSpec().toInputSchema(),
			"reload"  = reloadPasswordSpec().toInputSchema(),
			"routes"  = routesArgSpec().toInputSchema(),
			"seed"    = seedArgSpec().toInputSchema(),
			"stats"   = verboseFlagSpec().toInputSchema(),
			"test"    = testArgSpec().toInputSchema(),
			"upgrade" = upgradeArgSpec().toInputSchema()
		};
	}

	/**
	 * ArgSpec for `wheels migrate`. Positional action covers the whole
	 * surface (latest/up/down/info/doctor/forget/pretend/
	 * rename-system-tables/diff); the option set describes the diff action
	 * so MCP clients can drive schema diffs declaratively.
	 */
	private any function migrateArgSpec() {
		return new services.ArgSpec()
			.positional(name = "action", default = "latest", choices = "latest,up,down,info,doctor,forget,pretend,unlock,rename-system-tables,diff", description = "Migration action: latest, up, down, info, doctor, forget, pretend, unlock, rename-system-tables, diff")
			.positional(name = "version", default = "", description = "Version for forget/pretend")
			.flag(name = "yes", default = false, description = "Confirm forget/pretend")
			.flag(name = "force", default = false, description = "unlock: remove the migration lock even when an instance holds it")
			.flag(name = "dry-run", default = false, description = "Preview rename-system-tables without writing")
			.positional(name = "model", default = "", description = "Model to diff (diff action; omit for all models)")
			.option(name = "rename", default = "", description = "Rename hint OLD:NEW (repeatable; Model.OLD:NEW for diffAll)")
			.option(name = "hints", default = "", description = 'Rename hints JSON ({"renames":{"old":"new"}})')
			.option(name = "threshold", default = "", description = "Heuristic rename threshold between 0 and 1")
			.option(name = "name", default = "", description = "Migration name when writing a single-model diff")
			.flag(name = "write", default = false, description = "Write migration file(s) instead of previewing")
			.flag(name = "offline", default = false, description = "Accepted for script portability; migrate only talks to the local server, so it has no effect");
	}

	/**
	 * Rebuild `wheels migrate`'s argv with the positionals first. The action
	 * and its second slot (<version> for forget/pretend, <model> for diff)
	 * come from a typed token when there is one, else from the named key an
	 * MCP tools/call sends (#2963); the remaining named keys follow as flags.
	 * ArgSpec.toArgv() alone emitted named keys in struct order, so
	 * {action: "info", "dry-run": false} could put --no-dry-run where the
	 * action belongs. argv[1] is always the lower-cased action (default
	 * latest). Public for specs; the $-prefix keeps it off the MCP surface.
	 */
	public array function $migrateArgv(required struct coll) {
		var parsed = migrateArgSpec().parse(arguments.coll);
		var action = lCase(trim(parsed.action));
		var argv = [len(action) ? action : "latest"];

		var tokens = $positionalTokens(arguments.coll);
		if (arrayLen(tokens) >= 2) {
			for (var i = 2; i <= arrayLen(tokens); i++) {
				arrayAppend(argv, tokens[i]);
			}
		} else {
			// migrateArgSpec() declares <version> and <model> as separate
			// positionals for the schema; on the CLI both occupy slot 2.
			var slot = argv[1] == "diff" ? trim(parsed.model) : (listFind("forget,pretend", argv[1]) ? trim(parsed.version) : "");
			if (len(slot)) {
				arrayAppend(argv, slot);
			}
		}

		var flags = {};
		for (var key in arguments.coll) {
			if (!reFindNoCase("^arg\d+$", key) && !listFindNoCase("action,version,model", key)) {
				flags[key] = arguments.coll[key];
			}
		}
		arrayAppend(argv, new services.ArgSpec().toArgv(flags), true);
		return argv;
	}

	/**
	 * Bind `wheels create`'s <type> and <name> the way ArgSpec.parse() does (a
	 * typed token, else the named key an MCP tools/call sends, #2963) and
	 * collect what to forward to new(): the name, any further tokens, then the
	 * remaining named keys as flags. The binding stays lenient so an unknown
	 * type still reports "Unknown create type" and `create app` with no name
	 * still reaches new()'s own handling. `create` is CLI-only (hidden from
	 * MCP, #3910), so it advertises no schema. Public for specs.
	 */
	public struct function $createArgs(required struct coll) {
		// Non-strict on purpose: create forwards every other key to new(), whose
		// own parse is strict, so an unknown key still fails there (#2963).
		var parsed = new services.ArgSpec()
			.positional(name = "type")
			.positional(name = "name")
			.parse(arguments.coll, false);

		var tokens = $positionalTokens(arguments.coll);
		var remaining = [];
		if (len(trim(parsed.name))) {
			arrayAppend(remaining, trim(parsed.name));
		}
		for (var i = 3; i <= arrayLen(tokens); i++) {
			arrayAppend(remaining, tokens[i]);
		}

		var flags = {};
		for (var key in arguments.coll) {
			if (!reFindNoCase("^arg\d+$", key) && !listFindNoCase("type,name", key)) {
				flags[key] = arguments.coll[key];
			}
		}
		arrayAppend(remaining, new services.ArgSpec().toArgv(flags), true);
		return {type = lCase(trim(parsed.type)), remaining = remaining};
	}

	/**
	 * Exit non-zero when a /wheels/cli bridge command answered success:false
	 * (or no JSON at all). Callers print the bridge's own explanation first;
	 * this only turns the refusal into a failing exit — `migrate diff` on a
	 * missing model and a refused `rename-system-tables` used to print red and
	 * exit 0 (#2963). Public for specs; hidden from MCP by the $-prefix sweep.
	 */
	public void function $throwIfBridgeRefused(required struct parsed, required string message) {
		if (!(arguments.parsed.success ?: false)) {
			throw(type = "MigrationError", message = arguments.message);
		}
	}

	/**
	 * Throw for any key present with a NULL value. The stdio MCP transport
	 * turns an empty JSON string into null, and copying a null into a CFML
	 * struct drops the key — so a helper that copies the collection before
	 * parse() would silently turn "no value" into "omitted" (#2963: upgrade
	 * {dry-run: ""} reached apply). Call it before any such copy.
	 */
	private void function $rejectNullKeys(required struct coll) {
		for (var key in arguments.coll) {
			if (isNull(arguments.coll[key])) {
				throw(type = "Wheels.InvalidArguments", message = "--#key# has no value.");
			}
		}
	}

	/**
	 * Take a `-h` token out of the collection. `-h` is not a LuCLI flag shape
	 * (single dash), so it arrives as a positional token, and a choice-checked
	 * positional would reject it. Returns the remaining collection and
	 * whether help was asked for.
	 */
	private struct function $takeShortHelp(required struct coll) {
		$rejectNullKeys(arguments.coll);
		var rest = {};
		var help = false;
		for (var key in arguments.coll) {
			if (reFindNoCase("^arg\d+$", key) && isSimpleValue(arguments.coll[key]) && arguments.coll[key] == "-h") {
				help = true;
			} else {
				rest[key] = arguments.coll[key];
			}
		}
		return {coll = rest, help = help};
	}

	/**
	 * The collection's positional token values (arg<N>) in numeric order.
	 * LuCLI numbers them by global token index, so gaps are normal.
	 */
	private array function $positionalTokens(required struct coll) {
		var indices = [];
		for (var key in arguments.coll) {
			// Empty tokens are skipped, matching ArgSpec's positional binding.
			if (reFindNoCase("^arg\d+$", key) && len(trim(toString(arguments.coll[key])))) {
				arrayAppend(indices, val(mid(key, 4, len(key))));
			}
		}
		arraySort(indices, "numeric");
		var tokens = [];
		for (var idx in indices) {
			arrayAppend(tokens, arguments.coll["arg" & idx]);
		}
		return tokens;
	}

	// ─────────────────────────────────────────────────
	//  ArgSpec builders — one per command, shared by the
	//  command's parse helper and mcpToolSpecs() so the
	//  CLI parse surface and the MCP tools/list schema
	//  cannot drift (#2963). Descriptions flow into the
	//  schema via ArgSpec.toInputSchema().
	// ─────────────────────────────────────────────────

	private any function seedArgSpec() {
		return new services.ArgSpec()
			.option(name = "environment", default = "", description = "Environment whose seed files run (defaults to the app's current environment)")
			.option(name = "mode", default = "auto", choices = "auto,convention,generate", description = "Seeding mode: auto (detect), convention (app/db/seeds.cfm), or generate (random test data)")
			.flag(name = "generate", default = false, description = "Shorthand for --mode=generate")
			.option(name = "models", default = "", description = "generate mode: comma-delimited model names to generate seed data for (default: every model under app/models)")
			.option(name = "count", default = "", description = "generate mode: records to create per model (default 10)");
	}

	private any function testArgSpec() {
		return new services.ArgSpec()
			.option(name = "filter",    default = "", description = "What to run: a spec directory or one spec file, as a path (tests/specs/models, tests/specs/models/UserSpec.cfc), a dotted path (tests.specs.models, tests.specs.models.UserSpec) or a bare name (models, UserSpec)")
			.option(name = "directory", default = "", description = "Documented alias for --filter")
			.option(name = "reporter",  default = "simple", choices = "simple,json,tap", description = "Output format")
			.option(name = "db",        default = "sqlite", choices = "sqlite,h2,mysql,postgres,sqlserver,sqlserver_cicd,oracle,cockroachdb", description = "--core only: the database the framework core suite runs against. The app suite ignores it and uses the app's test datasource")
			.option(name = "base-path", default = "", description = "URL prefix the app is mounted under (e.g. /myapp). Auto-derived from WHEELS_SUBPATH or set(subpath=...) when omitted.")
			.option(name = "timeout",   default = "", description = "Seconds to wait for the suite to finish (default 900). Also settable with WHEELS_TEST_TIMEOUT. On the terminal use --test-timeout=<seconds>: it works on every LuCLI runtime, while a plain --timeout only reaches this command on LuCLI builds that include the module-timeout fix")
			.option(name = "shards",    default = "", description = "Run one deterministic shard of the suite: total number of shards (1..64). Combine with --shard; each shard needs its own app instance/database")
			.option(name = "shard",     default = "", description = "1-based shard to run (1..--shards). Default 1")
			.flag(name = "shard-weights", default = false, description = "Weight shard selection by tests/shard-weights.json (bundle name -> seconds). Requires --shards > 1")
			.flag(name = "failed", default = false, description = "Rerun only the bundles that failed or errored in the last recorded run (tests/.wheelstest/last-run.json). Runs nothing when no failure is recorded")
			.flag(name = "failed-first", default = false, description = "Run the whole selected scope, with the bundles that failed or errored in the last recorded run first")
			.flag(name = "write-shard-weights", default = false, description = "Write tests/shard-weights.json from the recorded bundle durations and exit without running specs")
			.option(name = "slowest",   default = "", description = "After the summary, list the N slowest specs (1..1000) with their setup / body / teardown milliseconds. Simple reporter only")
			.flag(name = "sql-counts", default = false, description = "Count the SQL statements the model layer sends in each spec: adds sqlCount and per-phase counts to the JSON and a column to the --slowest list")
			.flag(name = "verbose", default = false, description = "Print per-spec detail instead of the summary rollup")
			.flag(name = "ci",      default = false, description = "CI mode output")
			.flag(name = "core",    default = false, description = "Run the framework core suite (vendor/wheels/tests) instead of the app suite")
			.flag(name = "test-db", default = true, description = "Swap to the dedicated test datasource for the run (disable with --no-test-db)")
			// Terminal spelling of `timeout` that works on every LuCLI runtime.
			// LuCLI's picocli root owns a global `--timeout=<seconds>` option and
			// swallows `wheels test --timeout` before dispatch (#3678) unless the
			// runtime includes the module-timeout fix (LuCLI #130). MCP passes
			// `timeout`.
			.accept("test-timeout");
	}

	private any function analyzeArgSpec() {
		return new services.ArgSpec()
			.positional(name = "target", default = "all", choices = "all,models,controllers,views", description = "What to analyze: all (default), models, controllers, or views");
	}

	private any function destroyArgSpec() {
		return new services.ArgSpec()
			.positional(name = "type", default = "", choices = "resource,model,controller,view", description = "What to remove: resource, model, controller, or view")
			.positional(name = "name", default = "", description = "Name of the artifact to remove")
			.flag(name = "force", default = false, description = "Delete the files; without it, destroy only lists what it would delete");
	}

	// Feeds only the MCP inputSchema (mcpToolSpecs). `app` is no longer
	// advertised as a type choice (#3910), since `new` and `create` are hidden
	// from MCP. This does not stop a client that ignores the schema; refusing
	// type=app server-side is #3980. `wheels generate app <name>` on the
	// command line is unchanged.
	private any function generateArgSpec() {
		return new services.ArgSpec()
			.positional(name = "type", required = true, choices = "model,controller,view,scaffold,migration,api-resource,route,test,property,helper,policy,snippets,admin,auth", description = "What to generate: model, controller, view, scaffold, migration, api-resource, route, test, property, helper, policy, snippets, admin, or auth")
			.positional(name = "name", description = "Artifact name (model, controller or resource name)")
			.positional(name = "attributes", description = "Column definitions for model/scaffold (space- or comma-delimited name:type pairs, e.g. 'title:string body:text'). Columns are required by default; 'name:type:optional' makes one nullable and 'name:type=value' gives it a default (both omit it from validatesPresenceOf)")
			.flag(name = "dry-run", default = false, description = "Print the would-be paths and write nothing");
	}

	private any function verboseFlagSpec() {
		return new services.ArgSpec()
			.flag(name = "verbose", default = false, description = "Print detailed output");
	}

	private any function notesArgSpec() {
		return new services.ArgSpec()
			.option(name = "annotations", default = "TODO,FIXME,OPTIMIZE", description = "Comma-delimited annotation markers to scan for")
			.option(name = "custom", default = "", description = "Additional custom annotation markers (comma-delimited)");
	}

	private any function upgradeArgSpec() {
		return new services.ArgSpec()
			.positional(name = "subcommand", default = "", choices = "check,apply,help", description = "Explicit verb required: `check` scans for breaking changes (read-only); `apply` swaps vendor/wheels/ with the CLI's bundled framework (backup first). Omitted/empty prints usage and never modifies files")
			.option(name = "to", default = "", description = "Target Wheels version. check: version to scan against (default: latest). apply: must match the CLI's bundled framework version")
			.option(name = "format", default = "", choices = "text,json", description = "check only: text (default) or json for machine-readable output")
			.flag(name = "strict", default = false, description = "check only: escalate advisory findings to a hard failure (non-zero exit) so CI can gate on them")
			.flag(name = "nobackup", default = false, description = "apply only: skip the .wheels/backups/wheels.bak-<timestamp> backup of the existing framework")
			.flag(name = "allow-downgrade", default = false, description = "apply only: proceed even when the CLI's bundled framework is older than the app's vendor/wheels/ (refused by default)")
			.flag(name = "offline", default = false, description = "check only: skip the latest-release lookup on GitHub (pass --to). Also set by WHEELS_OFFLINE=1")
			// CLI-only spellings read by parseUpgradeArgs, deliberately NOT
			// advertised: `--no-backup` (LuCLI normalizes it to backup=false),
			// `--help`/`-h`, and `--dry-run`, which neither verb supports and is
			// accepted only so it can be refused with a nudge toward `check`.
			.accept("backup")
			.accept("help")
			.accept("h")
			.accept("dry-run");
	}

	private any function frameworkArgSpec() {
		return new services.ArgSpec()
			.positional(name = "subcommand", default = "", choices = "install,help", description = "`install` installs the CLI's bundled framework into vendor/wheels/ for an app that has none (e.g. one moving off CommandBox). Omitted/empty prints usage and changes nothing")
			.option(name = "to", default = "", description = "install only: target Wheels version. Must match the CLI's bundled framework version — no downloads")
			.accept("help")
			.accept("h");
	}

	private any function jobsArgSpec() {
		return new services.ArgSpec()
			.positional(name = "action", default = "status", description = "work (long-lived worker loop), status (queue snapshot), enqueue (add a job), drain (stop this server starting new jobs), resume, tick (run one tick: reap, then run jobs up to the per-host cap), or install (write a migration that creates the job tables). Defaults to status")
			.positional(name = "job", default = "", description = "enqueue only: the job class under app/jobs/, e.g. SendWelcomeEmailJob or billing.InvoiceJob")
			.option(name = "queue", default = "", description = "work: comma-delimited queue names to process in order. status: single queue to filter by. enqueue: the queue to put the job on (default: the job's own). Empty = all queues")
			.option(name = "data", default = "", description = "enqueue only: the job's data, a JSON object passed to perform()")
			.option(name = "priority", default = "", description = "enqueue only: a whole number; higher runs first (default: the job's own)")
			.option(name = "in", default = "", description = "enqueue only: run it after this many seconds instead of now")
			.option(name = "at", default = "", description = "enqueue only: run it at this time, ISO 8601 (2026-10-05T14:30:00Z, or 2026-10-05 14:30 for local time). A one-off delayed run, not a recurring schedule")
			.option(name = "interval", default = 5, type = "numeric", description = "work only: seconds to wait between polls when no job is available")
			.option(name = "max-jobs", default = 0, type = "numeric", description = "work only: stop after this many jobs (successes + failures count). 0 = run until stopped")
			.flag(name = "stop-when-empty", default = false, description = "work only: exit when a poll finds no job ready to run, instead of waiting for more. For one-shot batches from cron or CI; combines with --max-jobs")
			.flag(name = "quiet", default = false, description = "work only: suppress per-job completion output, only print failures")
			.option(name = "job-timeout", default = 0, type = "numeric", description = "work only: cap, in seconds, on each job's run time. 0 = each job runs with its own timeout (this.timeout, default 300). Not --timeout: on some CLI runtimes that is the runtime's own option, which stops the whole worker")
			.option(name = "format", default = "table", description = "status, enqueue, drain and resume: output format, table or json")
			.option(name = "wait", default = "", type = "any", description = "drain only: after draining, wait until this server has no running jobs (--wait = up to 600 seconds, --wait=<seconds> for another limit). Exits with an error if jobs are still running at the limit")
			.option(name = "expires", default = 3600, type = "numeric", description = "drain only: seconds until the drain lifts itself if nothing resumes it. 0 = until wheels jobs resume")
			.flag(name = "force", default = false, description = "install only: overwrite the jobs migration this command wrote before")
			.flag(name = "attempts", default = false, description = "install only: also include the opt-in wheels_job_attempts history table (set jobsAttemptHistory = true to record it)");
	}

	private any function dbArgSpec() {
		return new services.ArgSpec()
			.positional(name = "subcommand", default = "", choices = "reset,status,version", description = "Database command: reset (run pending migrations, then reseed), status (applied vs pending migrations), or version (current schema version). Omitted prints usage")
			.flag(name = "force", default = false, description = "reset only: confirm the reset. Without it, reset prints a warning and changes nothing")
			.flag(name = "skip-seed", default = false, description = "reset only: run migrations but skip reseeding")
			.flag(name = "pending", default = false, description = "status only: list pending migrations only")
			.flag(name = "detailed", default = false, description = "version only: also show the last applied migration, totals, and the next pending migration")
			.flag(name = "offline", default = false, description = "Accepted for script portability; db only talks to the local server, so it has no effect");
	}

	private any function packagesArgSpec() {
		return new services.ArgSpec()
			.positional(name = "subcommand", default = "list", choices = "list,search,show,add,install,update,remove,registry,help", description = "Package verb: list (default), search, show, add (install a package; `install` is an alias), update, remove, registry, or help")
			.positional(name = "target", default = "", description = "search: the query. show/remove: the package name. add: name or name@version. update: the package name (omit with --all). registry: refresh or info")
			.option(name = "tag", default = "", description = "list only: show only packages carrying this tag (pass as --tag=<tag>)")
			.flag(name = "all", default = false, description = "update only: update every installed package")
			.flag(name = "yes", default = false, description = "update and remove: confirm the change (required)")
			.flag(name = "force", default = false, description = "add only: overwrite vendor/<name>/ if it already exists")
			.flag(name = "offline", default = false, description = "Refuse registry network access (cached registry data still works). Also set by WHEELS_OFFLINE=1")
			// `help` is honoured from in-process callers but never advertised:
			// LuCLI's MCP server intercepts any `help` key (see packages()).
			.accept("help");
	}

	/**
	 * `--password=<value>` for reload and console: overrides the reload
	 * password the CLI auto-detects from .env / config/settings.cfm.
	 */
	private any function reloadPasswordSpec() {
		return new services.ArgSpec()
			.option(name = "password", default = "", description = "Reload password. Overrides the one auto-detected from .env or config/settings.cfm");
	}

	// ─────────────────────────────────────────────────
	//  version / help — banner + command listing
	// ─────────────────────────────────────────────────

	// Emits the three-line `wheels --version` format the installation guide
	// documents (Wheels Module + LuCLI runtime + JVM). See
	// web/sites/guides/.../command-line-tools/installation.mdx for the
	// canonical output shape; issue #2431 tracked the prior banner output
	// drifting from the doc.
	/**
	 * hint: Show Wheels Module, LuCLI runtime, and JVM versions
	 */
	public string function version() {
		var nl = chr(10);
		var moduleVersion = $displayVersion();
		var channel = new services.ReleaseChannel().classify(moduleVersion);
		var channelTag = len(channel) ? " (" & channel & ")" : "";

		var lines = ["Wheels " & moduleVersion & channelTag];

		var lucliVersion = $detectLucliVersion();
		if (len(lucliVersion)) {
			arrayAppend(lines, "LuCLI " & lucliVersion);
		}

		var javaVersion = $detectJavaVersion();
		if (len(javaVersion)) {
			arrayAppend(lines, "Java " & javaVersion);
		}

		return arrayToList(lines, nl);
	}

	/**
	 * The CLI version to show a person. A source checkout's module.json carries
	 * the unstamped `@build.version@` token, which used to be printed as is
	 * (#3891). An unstamped module run from inside the monorepo reports the root
	 * wheels.json version with `-dev`, the derivation FrameworkInstaller uses for
	 * the framework; anywhere else it reports BuildInfo's `0.0.0-dev` sentinel.
	 * Public for specs ($-prefixed, so hidden from MCP).
	 */
	public string function $displayVersion(string rawVersion, string moduleDir) {
		var v = structKeyExists(arguments, "rawVersion") ? arguments.rawVersion : super.version();
		if (!(left(v, 7) == "@build." && right(v, 1) == "@")) return v;
		var dir = structKeyExists(arguments, "moduleDir") ? arguments.moduleDir : getDirectoryFromPath(getCurrentTemplatePath());
		try {
			var File = createObject("java", "java.io.File");
			var root = File.init(dir & "/../..").getCanonicalPath();
			for (var name in ["wheels.json", "box.json"]) {
				var manifestPath = root & "/" & name;
				if (!fileExists(manifestPath)) continue;
				var manifest = deserializeJSON(fileRead(manifestPath));
				var isMonorepo = isStruct(manifest) && (
					(structKeyExists(manifest, "name") && manifest.name == "Wheels.fw")
					|| (structKeyExists(manifest, "slug") && manifest.slug == "wheels")
				);
				if (isMonorepo && structKeyExists(manifest, "version") && len(manifest.version) && left(manifest.version, 7) != "@build.") {
					return manifest.version & "-dev";
				}
			}
		} catch (any e) {
			// Unreadable manifest: fall through to the sentinel.
		}
		return "0.0.0-dev";
	}

	private string function $detectLucliVersion() {
		try {
			var sys = createObject("java", "java.lang.System");
			var v = sys.getProperty("lucli.version");
			if (!isNull(v) && len(v)) {
				return v;
			}
			v = sys.getenv("LUCLI_VERSION");
			if (!isNull(v) && len(v)) {
				return v;
			}
		} catch (any e) {
			// fall through
		}
		// The runtime sets neither of those; its jar carries the version in
		// lucli/version.properties on the launcher's classpath. This is what
		// lets `wheels version` (and the distribution smoke) name the LuCLI
		// runtime a channel actually installed.
		return $readLucliVersionResource();
	}

	private string function $readLucliVersionResource() {
		try {
			var loader = createObject("java", "java.lang.ClassLoader").getSystemClassLoader();
			var stream = loader.getResourceAsStream("lucli/version.properties");
			if (isNull(stream)) {
				return "";
			}
			var props = createObject("java", "java.util.Properties").init();
			try {
				props.load(stream);
			} finally {
				stream.close();
			}
			var v = props.getProperty("lucli.version");
			return isNull(v) ? "" : trim(v);
		} catch (any e) {
			return "";
		}
	}

	private string function $detectJavaVersion() {
		try {
			var sys = createObject("java", "java.lang.System");
			var v = sys.getProperty("java.version");
			if (!isNull(v) && len(v)) {
				return v;
			}
		} catch (any e) {
			// fall through
		}
		return "";
	}

	// LuCLI dispatches a bare `wheels` invocation (no subcommand) to a
	// `main()` function on the module. Without it, picocli surfaces:
	//   Component [modules.wheels.Module] has no function with name [main]
	// Delegate to showHelp() so the no-args entry point lands on something useful.
	/**
	 * hint: No-args dispatch target — delegates to showHelp()
	 */
	public string function main() {
		return showHelp();
	}

	// Hand-written replacement for BaseModule's auto-discovered help. Grouped by
	// task instead of alphabetical, mirrors what `wheels --help` emits from the
	// wrapper. `wheels help` and `wheels --help` (rewritten by LuCLI's
	// preprocessModuleHelp) both reach this.
	/**
	 * hint: Show this help
	 */
	public string function showHelp() {
		var nl = chr(10);

		// Per-subcommand help. LuCLI (>= bpamiri/LuCLI#5) forwards
		// `wheels <cmd> --help` as `showHelp <cmd>`, which arrives as the raw
		// __arguments argv (`arg1`) — the same dispatch every other command uses.
		// Read `arg1` first; fall back to the CFML positional key "1" so a direct
		// function invocation (showHelp("migrate")) also resolves it. Unknown
		// commands fall through to the global listing below (also the bare
		// `wheels help` / `wheels --help` path, where there is no subcommand).
		var coll = structuredArgs(arguments);
		var sub = coll.arg1 ?: (coll["1"] ?: "");
		if (len(sub)) {
			var cmdHelp = $commandHelp(sub);
			if (len(cmdHelp)) {
				return cmdHelp;
			}
		}

		var v = $displayVersion();
		var help = "Wheels CLI " & v & nl;
		help &= "  CFML MVC framework — code generation, migrations, testing, server management" & nl & nl;
		help &= "Usage:" & nl;
		help &= "  wheels <command> [options]" & nl & nl;
		help &= "Getting Started:" & nl;
		help &= "  new <name>          Scaffold a new Wheels application" & nl;
		help &= "  create app <name>   Alias for new — scaffold a new Wheels application" & nl;
		help &= "  start               Start the dev server" & nl;
		help &= "  stop                Stop the dev server" & nl;
		help &= "  reload              Reload the running app" & nl & nl;
		help &= "Code Generation:" & nl;
		help &= "  generate            Generate model, controller, scaffold, migration, etc." & nl;
		help &= "  destroy (or d)      Remove generated files" & nl & nl;
		help &= "Database:" & nl;
		help &= "  migrate             Run database migrations (latest, up, down, info, doctor, forget, pretend, unlock, rename-system-tables, diff)" & nl;
		help &= "  seed                Run database seeds" & nl;
		help &= "  db                  Database management (reset, status, version)" & nl & nl;
		help &= "Background Jobs:" & nl;
		help &= "  jobs                Job queue worker, stats and enqueue (work, status, enqueue)" & nl & nl;
		help &= "Testing & Inspection:" & nl;
		help &= "  test                Run the test suite" & nl;
		help &= "  browser             Browser-based tests (Playwright)" & nl;
		help &= "  console             Open an interactive CFML REPL connected to your app" & nl;
		help &= "  routes              Print the route table" & nl;
		help &= "  info                Show framework version, environment, configuration" & nl;
		help &= "  doctor              Diagnose project setup issues" & nl;
		help &= "  validate            Validate project structure and configuration" & nl;
		help &= "  analyze             Static analysis of project code" & nl;
		help &= "  stats               Project statistics (lines of code, model counts, etc.)" & nl;
		help &= "  notes               Find TODO / FIXME / OPTIMIZE comments (--annotations to customize)" & nl & nl;
		help &= "Packages & Deployment:" & nl;
		help &= "  packages            Add (or install), update, search Wheels packages" & nl;
		help &= "  upgrade             Upgrade the Wheels framework in your app (vendor/wheels/); `check` scans, `apply` swaps" & nl;
		help &= "  framework           Install the framework (vendor/wheels/) into an app that has none (e.g. moving off CommandBox)" & nl;
		help &= "  deploy              Deploy your app (Kamal-compatible)" & nl & nl;
		help &= "Other:" & nl;
		help &= "  setup               Configure this app for external tools (setup agents: AI assistants)" & nl;
		help &= "  lookup              Look up the Wheels API and guides offline (a function name or a phrase)" & nl;
		help &= "  version             Show Wheels CLI version" & nl;
		help &= "  help                Show this help" & nl & nl;
		help &= "For command-specific help: wheels <command> --help" & nl & nl;
		help &= "More info: https://guides.wheels.dev";
		return help;
	}

	/**
	 * The raw docblock hint of the public command function `fnName`, or "".
	 * Kept as Lucee hands it over, including the literal "hint:" prefix:
	 * $commandHelpParts() keys on that prefix to tell command help from any
	 * other docblock. Walks up the component's `extends` chain, because
	 * getMetaData() lists only the functions a component declares itself: a
	 * subclass of Module (the spec fixtures) would otherwise find no hint for
	 * any command.
	 */
	private string function $commandHint(required string fnName) {
		var meta = getMetaData(this);
		while (isStruct(meta)) {
			for (var fn in (meta.functions ?: [])) {
				if (lCase(fn.name ?: "") == arguments.fnName && (fn.access ?: "public") == "public") {
					return trim(fn.hint ?: "");
				}
			}
			meta = structKeyExists(meta, "extends") ? meta.extends : "";
		}
		return "";
	}

	/**
	 * Render per-command help for `wheels <cmd> --help` from the command function's
	 * metadata hint. Returns "" for an unknown command so showHelp() falls back to
	 * the global listing. Private so it isn't exposed as an MCP tool.
	 */
	private string function $commandHelp(required string subcommand) {
		var nl = chr(10);
		// Resolve aliases to the implementing function.
		var fnName = lCase(trim(arguments.subcommand));
		if (fnName == "g") { fnName = "generate"; }
		if (fnName == "d") { fnName = "destroy"; }

		var parts = $commandHelpParts($commandHint(fnName));
		if (!len(parts.summary)) {
			return "";
		}

		var help = "wheels " & lCase(trim(arguments.subcommand)) & nl & nl;
		help &= "  " & parts.summary & nl & nl;
		for (var section in parts.sections) {
			help &= section.heading & nl;
			for (var line in section.lines) {
				help &= "  " & line & nl;
			}
			help &= nl;
		}
		// Options come from the command's own ArgSpec (`<command>ArgSpec()`),
		// the declaration the parser and the MCP schema already share (#3962).
		var optionLines = $commandOptionLines(fnName);
		if (arrayLen(optionLines)) {
			help &= "Options:" & nl & arrayToList(optionLines, nl) & nl & nl;
		}
		var examples = $commandExamples(fnName);
		if (arrayLen(examples)) {
			help &= "Examples:" & nl & arrayToList(examples, nl) & nl & nl;
		}
		help &= "Run 'wheels help' for the full command list." & nl;
		help &= "More info: https://guides.wheels.dev";
		return help;
	}


	/**
	 * Split a command function's metadata hint into what `--help` prints: the
	 * one-line `hint:` summary, then any `Usage:` / `Examples:` sections. Lucee
	 * hands the docblock over with blank lines and indentation removed, so a
	 * section runs from its heading to the next heading or the end. Lines
	 * between the summary and the first heading are returned as `stray` and
	 * never printed; maintainer notes belong in `//` comments instead. A
	 * docblock without a `hint:` key is not command help (summary is "").
	 * Public so specs can check every command's docblock shape.
	 */
	public struct function $commandHelpParts(required string hint) {
		var rv = {summary = "", sections = [], stray = []};
		var lines = listToArray(replace(arguments.hint, chr(13), "", "all"), chr(10), true);
		if (!arrayLen(lines) || !reFindNoCase("^\s*hint\s*:", lines[1])) {
			return rv;
		}
		rv.summary = trim(reReplaceNoCase(lines[1], "^\s*hint\s*:\s*", ""));
		for (var i = 2; i <= arrayLen(lines); i++) {
			var line = trim(lines[i]);
			if (!len(line)) {
				continue;
			}
			if (line == "Usage:" || line == "Examples:") {
				arrayAppend(rv.sections, {heading = line, lines = []});
			} else if (arrayLen(rv.sections)) {
				arrayAppend(rv.sections[arrayLen(rv.sections)].lines, line);
			} else {
				arrayAppend(rv.stray, line);
			}
		}
		return rv;
	}

	/**
	 * The Options lines for `wheels <command> --help`, rendered from the
	 * command's `<command>ArgSpec()` when it has one; empty otherwise. Help
	 * must always render, so a spec that fails to build yields no options.
	 */
	private array function $commandOptionLines(required string fnName) {
		var specFnName = arguments.fnName & "ArgSpec";
		if (!structKeyExists(variables, specFnName) || !isCustomFunction(variables[specFnName])) {
			return [];
		}
		try {
			var specFn = variables[specFnName];
			return specFn().toHelpLines();
		} catch (any e) {
			return [];
		}
	}

	/** Worked examples for `wheels <command> --help`, where a command has them. */
	private array function $commandExamples(required string fnName) {
		switch (arguments.fnName) {
			case "new":
				return [
					"  wheels new myapp                              SQLite, port 8080",
					"  wheels new myapp --port=3000 --setup-h2       H2 instead of SQLite",
					"  wheels new myapp --datasource=mydb --no-sqlite  Your own datasource",
					"  wheels new myapp --no-agents                  No .mcp.json / .opencode.json"
				];
			case "test":
				return [
					"  wheels test                                  Run every spec under tests/specs",
					"  wheels test tests.specs.models               Run one folder (a dotted path)",
					"  wheels test tests/specs/models               Run one folder (a path)",
					"  wheels test --filter=UserSpec                Run one spec file, by name",
					"  wheels test tests/specs/models/UserSpec.cfc  Run one spec file, by path",
					"  wheels test --failed                         Rerun only what failed last time",
					"  wheels test --reporter=json                  Print the raw JSON result",
					"  wheels test --slowest=10 --sql-counts        List the 10 slowest specs, by phase"
				];
			case "framework":
				return [
					"  wheels framework install             Install the CLI's bundled framework into vendor/wheels/",
					"  wheels framework install --to=4.2.0  Install, asserting the bundled version"
				];
			default:
				return [];
		}
	}

	/**
	 * Dry-run-aware write for generator paths inside Module.cfc (the
	 * migration builders and $writeGeneratedContent). Mirrors
	 * Scaffold.cfc::$write — `wheels generate --dry-run` records the
	 * would-be path and skips the write.
	 */
	private string function $generateWrite(required string path, required string content) {
		new services.GeneratorPaths().assertInside(variables.projectRoot, arguments.path);
		if (request.$wheelsGenerateDryRun ?: false) {
			arrayAppend(request.$wheelsDryRunPaths, arguments.path);
			return arguments.path;
		}
		var dir = getDirectoryFromPath(arguments.path);
		if (!directoryExists(dir)) {
			$ensureProjectDirectory(dir);
		}
		FileWrite(arguments.path, arguments.content);
		return arguments.path;
	}

	// ─────────────────────────────────────────────────
	//  generate — Code generation
	// ─────────────────────────────────────────────────

	/**
	 * hint: Generate Wheels components (model, controller, view, migration, scaffold, route, test, property, api-resource, helper, policy, snippets)
	 */
	public string function generate() {
		var args = new services.ArgSpec().toArgv(structuredArgs(arguments));

		if (!arrayLen(args)) {
			$printGenerateUsage();
			$refuse("wheels generate: a generator type is required. Usage: wheels generate <type> <name> [options], where <type> is one of: app, model, controller, view, migration, scaffold, api-resource, route, test, property, helper, policy, snippets, admin, auth.");
		}

		// Reset dry-run state first: the stdio MCP server reuses the request
		// across tool calls, and a dry run that threw before its cleanup below
		// would otherwise make every later generate write nothing (#2963).
		structDelete(request, "$wheelsGenerateDryRun");
		structDelete(request, "$wheelsDryRunPaths");

		// --dry-run: print would-be paths and write nothing. Recognized
		// anywhere in the argv (before or after the type/name). --no-dry-run
		// is what toArgv() emits for an MCP call sending dry-run=false.
		var dryRun = false;
		var offlineFound = false;
		var cleaned = [];
		for (var a in args) {
			if (a == "--dry-run") {
				dryRun = true;
			} else if (a == "--no-dry-run") {
				dryRun = false;
			} else if (a == "--offline" || a == "--no-offline") {
				// Documented global flag (`wheels generate model User --offline`).
				// Kept out of the generator's argv, where it failed as an unknown
				// flag; consumed once below and forwarded to `generate app`.
				offlineFound = a == "--offline";
			} else {
				arrayAppend(cleaned, a);
			}
		}
		// Assign the offline state for THIS call (resets a stale value left by an
		// earlier MCP call on the reused Module).
		$consumeOfflineFlag(offlineFound ? ["--offline"] : []);

		if (dryRun) {
			request.$wheelsGenerateDryRun = true;
			request.$wheelsDryRunPaths = [];
			out("Dry run — nothing will be written.", "cyan");
		}

		// MCP named keys can arrive in any order. Normalize all three advertised
		// parameters before choosing the dispatch type; an attributes option
		// must never fall through as an ignored generator flag. Matching the
		// literal prefix also avoids the old off-by-one length check.
		var named = {};
		var normalized = [];
		for (var r in cleaned) {
			if (reFindNoCase("^--type=", r)) {
				named.type = valueAfterEquals(r);
			} else if (reFindNoCase("^--name=", r)) {
				named.name = valueAfterEquals(r);
			} else if (reFindNoCase("^--attributes=", r)) {
				for (var token in $splitGeneratorAttributes(valueAfterEquals(r))) {
					arrayAppend(normalized, token);
				}
			} else {
				arrayAppend(normalized, r);
			}
		}
		var type = structKeyExists(named, "type") ? named.type : normalized[1];
		var remaining = structKeyExists(named, "type") ? normalized : (arrayLen(normalized) > 1 ? normalized.slice(2) : []);
		if (structKeyExists(named, "name")) arrayPrepend(remaining, named.name);

		var result = $generateDispatch(type, remaining);

		if (dryRun) {
			var paths = request.$wheelsDryRunPaths ?: [];
			if (arrayLen(paths)) {
				out("");
				// "write", not "create": the list legitimately contains paths that
				// would be MODIFIED (a --belongsTo scaffold rewrites the parent
				// model, controller and show view), and calling those "created"
				// is wrong. Paths are shown relative to the project so the root
				// isn't repeated on every line.
				out("Would write:", "bold");
				for (var p in paths) {
					out("  #replace(p, variables.projectRoot & "/", "")#");
				}
			} else {
				out("(no files would be written)", "yellow");
			}
			structDelete(request, "$wheelsGenerateDryRun");
			structDelete(request, "$wheelsDryRunPaths");
		}

		return result;
	}

	/**
	 * Split MCP's attribute string without splitting decimal{10,2} or enum
	 * value lists. An enum followed by another bare property needs whitespace;
	 * a comma followed by name:type starts a new property unambiguously.
	 */
	private array function $splitGeneratorAttributes(required string attributes) {
		var tokens = [];
		var token = "";
		var braceDepth = 0;
		for (var i = 1; i <= len(arguments.attributes); i++) {
			var ch = mid(arguments.attributes, i, 1);
			if (ch == "{") braceDepth++;
			if (ch == "}") braceDepth--;
			var separator = braceDepth == 0 && reFind("\s", ch) > 0;
			if (ch == "," && braceDepth == 0) {
				var enumValues = reFindNoCase("^[^:]+:enum:", token) > 0;
				var nextProperty = reFind("^[A-Za-z_][A-Za-z0-9_]*:", trim(mid(arguments.attributes, i + 1, len(arguments.attributes)))) > 0;
				separator = !enumValues || nextProperty;
			}
			if (separator) {
				if (len(token)) arrayAppend(tokens, token);
				token = "";
			} else {
				token &= ch;
			}
		}
		if (len(token)) arrayAppend(tokens, token);
		return tokens;
	}

	/**
	 * Print the `wheels generate` usage/help banner.
	 */
	private void function $printGenerateUsage() {
		out("Usage: wheels generate <type> <name> [attributes...]", "yellow");
		out("");
		out("Types:", "bold");
		out("  app           Create a new Wheels application (alias for 'wheels new')");
		out("  model         Generate a model CFC");
		out("  controller    Generate a controller CFC");
		out("  view          Generate a view template");
		out("  migration     Generate a database migration");
		out("  scaffold      Generate model + controller + views + migration + tests + routes");
		out("  api-resource  Generate API-only model + controller + migration + tests + routes (no views)");
		out("  route         Add a resource route to config/routes.cfm");
		out("  test          Generate a test spec file");
		out("  property      Generate an add-column migration for a model property");
		out("  helper        Generate a helper file in app/helpers/");
		out("  policy        Generate an authorization policy in app/policies/ (default-deny)");
		out("  snippets      Generate common code pattern snippets (auth, soft-delete, api, etc.)");
		out("  admin         Generate admin CRUD interface for an existing model");
		out("  auth          Generate a full authentication scaffold (session, token, or JWT)");
		out("");
		out("Examples:", "bold");
		out("  wheels generate app myapp");
		out("  wheels generate model User name email:string active:boolean");
		out("  wheels generate controller Users index show create");
		out("  wheels generate migration CreateUsers");
		out("  wheels generate scaffold Post title body:text publishedAt:datetime");
		out("  wheels generate api-resource Product name price:decimal sku:string");
		out("  wheels generate route posts");
		out("  wheels generate test model User");
		out("  wheels generate property User email:string");
		out("  wheels generate helper formatting");
		out("  wheels generate policy Post");
		out("  wheels generate snippets auth");
		out("  wheels generate admin User");
		out("  wheels generate auth");
		out("  wheels generate auth --strategy=jwt");
		out("");
		out("Property syntax:", "bold");
		out("  name:type            required column: NOT NULL + validatesPresenceOf (the default)");
		out("  name:type:optional   nullable column, excluded from validatesPresenceOf");
		out("  name:type=value      column DEFAULT (also excluded from presence; the default fills an absence)");
		out("  name:type{N}         string length / column size, e.g. title:string{120}");
		out("  name:enum:a,b,c      enum column with the given allowed values");
		out("  Example: wheels generate model Post title:string body:text:optional status:string=draft");
	}

	/**
	 * Dispatch a generator type to its handler. The lCase mapping keeps
	 * `wheels generate MODEL User` behaving identically to `model`.
	 */
	private any function $generateDispatch(required string type, required array remaining) {
		var canonical = $canonicalGeneratorType(lCase(arguments.type));

		// `generate app` creates a project, so it is the one generator that
		// runs outside one. Every other generator writes under app/, and
		// resolveProjectRoot() falls back to the cwd when no vendor/wheels is
		// found, so without this check any directory got app files (#3909).
		if (canonical != "app") $requireWheelsProject("wheels generate");

		// Creating an application is CLI-only (#3910). Hiding `new`/`create` and
		// dropping `app` from the advertised type enum only stops clients that
		// validate against the schema, so refuse it here too (#3980).
		if (canonical == "app") $refuseAppCreationOverMcp("wheels generate app");

		switch (canonical) {
			case "app":
				// Delegate to wheels new — pass remaining args as __arguments.
				// new() assigns the offline state from ITS arguments, so forward
				// --offline or it resets what generate consumed (#2963).
				var newArgs = duplicate(arguments.remaining);
				if ($isOffline() && !arrayFindNoCase(newArgs, "--offline")) {
					arrayAppend(newArgs, "--offline");
				}
				__arguments = newArgs;
				return new();
			case "model":
				return generateModel(arguments.remaining);
			case "controller":
				return generateController(arguments.remaining);
			case "view":
				return generateView(arguments.remaining);
			case "migration":
				return generateMigration(arguments.remaining);
			case "scaffold":
				return generateScaffold(arguments.remaining);
			case "api-resource":
				return generateApiResource(arguments.remaining);
			case "route":
				return generateRoute(arguments.remaining);
			case "test":
				return generateTest(arguments.remaining);
			case "property":
				return generateProperty(arguments.remaining);
			case "helper":
				return generateHelper(arguments.remaining);
			case "policy":
				return generatePolicy(arguments.remaining);
			case "snippets":
				return generateSnippets(arguments.remaining);
			case "admin":
				return generateAdmin(arguments.remaining);
			case "auth":
				return generateAuth(arguments.remaining);
			default:
				out("Unknown generator type: #arguments.type#", "red");
				out("Run 'wheels generate' for available types.");
				// throw maps to non-zero exit; return "" would silently succeed.
				throw(type = "Wheels.InvalidArguments", message = "Unknown generator type: #arguments.type#");
		}
	}

	/**
	 * LuCLI's out() wraps the text in ANSI colour codes. Those belong on a
	 * terminal only: under the stdio MCP server (`wheels mcp wheels`) the output
	 * is captured into the tool result, where escapes like \x1b[36m... are noise
	 * to the client, and the same goes for piped or redirected output. Colour is
	 * dropped there and whenever NO_COLOR is set (https://no-color.org).
	 */
	private void function out(any message, string colour = "", string style = "") {
		if (!$useColour()) {
			super.out(arguments.message);
			return;
		}
		super.out(argumentCollection = arguments);
	}

	/** True when output goes to an interactive terminal and NO_COLOR is unset. */
	private boolean function $useColour() {
		try {
			var env = createObject("java", "java.lang.System").getenv();
			if (!isNull(env.get("NO_COLOR")) && len(env.get("NO_COLOR"))) {
				return false;
			}
			// The stdio MCP server captures every out() into a tool result, and a
			// console can still look present there, so check for it explicitly.
			if ($isMcpServerProcess()) {
				return false;
			}
			var console = createObject("java", "java.lang.System").console();
			if (isNull(console)) {
				return false;
			}
			// JDK 22+ returns a Console even when the streams are redirected;
			// isTerminal() (22+) tells the two apart. Java 21 has no isTerminal().
			try {
				return console.isTerminal();
			} catch (any noIsTerminal) {
				return true;
			}
		} catch (any e) {
			return false;
		}
	}

	/**
	 * Whether this process is the stdio MCP server (`wheels mcp <module>`):
	 * LuCLI reserves the `mcp` token, so its presence among the process
	 * arguments means MCP mode. Process-constant, so cached.
	 */
	private boolean function $isMcpServerProcess() {
		if (!structKeyExists(variables, "$mcpServerProcess")) {
			var args = [];
			try {
				var info = createObject("java", "java.lang.ProcessHandle").current().info();
				if (info.arguments().isPresent()) {
					args = info.arguments().get();
				}
			} catch (any e) {}
			var found = false;
			for (var a in args) {
				if (a == "mcp") {
					found = true;
					break;
				}
			}
			if (!found) {
				var command = createObject("java", "java.lang.System").getProperty("sun.java.command");
				found = !isNull(command) && listFind(command, "mcp", " ") > 0;
			}
			variables.$mcpServerProcess = found;
		}
		return variables.$mcpServerProcess;
	}

	/**
	 * True when a server registration is exactly what a failed `wheels start`
	 * leaves behind: not running, no `.project-path`, and nothing in the folder
	 * but LuCLI's `.config-file`.
	 */
	private boolean function $isFailedStartLeftover(required string serverName, required struct reg) {
		if (arguments.reg.alive || len(arguments.reg.registeredPath)) return false;
		var dir = $resolveLucliHome() & "/servers/" & arguments.serverName;
		if (!directoryExists(dir)) return false;
		var entries = directoryList(dir, false, "name");
		return arrayLen(entries) == 1 && entries[1] == ".config-file";
	}

	/**
	 * Fail a command: print any guidance lines, then throw so the CLI exits
	 * non-zero and an MCP client gets isError. The message itself is printed
	 * once, by the thrown error, not as a separate red line as well.
	 */
	private void function $refuse(required string message, string type = "Wheels.InvalidArguments", array hints = []) {
		for (var hint in arguments.hints) {
			out(hint, "yellow");
		}
		throw(type = arguments.type, message = arguments.message);
	}

	/**
	 * Whether any item in a destroy preview exists: a listed file or folder
	 * under the project, or the listed resource route in config/routes.cfm.
	 * The drop-table migration line is not evidence on its own.
	 */
	private boolean function $destroyFindsSomething(required array preview) {
		for (var item in arguments.preview) {
			if (left(item, 7) == "Invalid" || left(item, 10) == "Migration:") {
				continue;
			}
			if (left(item, 6) == "Route:") {
				// The resource name between the quotes of `.resources("name")`, matched
				// exactly (positional or name=) rather than as a substring.
				var routeName = reReplace(item, '^Route: \.resources\("([^"]*)"\).*$', "\1");
				var routesPath = variables.projectRoot & "/config/routes.cfm";
				// Escape regex metacharacters: the name comes from user input.
				routeName = reReplace(routeName, "([.^$|()\[\]{}*+?\\])", "\\\1", "all");
				if (
					len(routeName) && routeName != item && fileExists(routesPath)
					&& reFindNoCase("\.resources\(\s*(name\s*=\s*)?[""']" & routeName & "[""']\s*[,)]", fileRead(routesPath))
				) {
					return true;
				}
				continue;
			}
			var path = variables.projectRoot & "/" & item;
			if (fileExists(path) || directoryExists(path)) {
				return true;
			}
		}
		return false;
	}

	/**
	 * Normalize a generator type (or its single-letter alias) to its canonical
	 * handler key so $generateDispatch can switch over the 15 real generators
	 * instead of 25 type+alias labels.
	 */
	private string function $canonicalGeneratorType(required string type) {
		switch (arguments.type) {
			case "a": return "app";
			case "m": return "model";
			case "c": return "controller";
			case "v": return "view";
			case "migrate": return "migration";
			case "s": return "scaffold";
			case "api": return "api-resource";
			case "r": return "route";
			case "prop": return "property";
			case "h": return "helper";
			default: return arguments.type;
		}
	}

	// ─────────────────────────────────────────────────
	//  migrate — Database migration management
	// ─────────────────────────────────────────────────

	/**
	 * hint: Run database migrations (latest, up, down, info, doctor, forget, pretend, unlock, rename-system-tables)
	 */
	public string function migrate() {
		var args = $migrateArgv(structuredArgs(arguments));
		// --offline is a documented no-op here: migrate never makes external
		// network calls (the bridge is localhost). Consuming the flag keeps
		// scripts portable and future-proofs any update check added later.
		$consumeOfflineFlag(args);
		var action = args[1];

		switch (action) {
			case "latest":
			case "up":
			case "down":
			case "info":
				try {
					return runMigration(action);
				} catch (MigrationError e) {
					out("Migration failed: #e.message#", "red");
					// rethrow maps to non-zero exit; return "" would silently succeed.
					rethrow;
				}
			case "doctor":
				try {
					return runMigration("doctor");
				} catch (MigrationError e) {
					out("Doctor failed: #e.message#", "red");
					rethrow;
				}
			case "forget":
				return runForgetOrPretend("forgetVersion", args);
			case "pretend":
				return runForgetOrPretend("pretendVersion", args);
			case "unlock":
				return runMigrationUnlock(args);
			case "rename-system-tables":
				// F15 Phase 2: opt-in one-shot rename of legacy c_o_r_e_*
				// system tables to wheels_*. Idempotent (no-op when nothing
				// to rename); refuses to run on a partial-rename state.
				var dryRun = false;
				for (var i = 2; i <= arrayLen(args); i++) {
					if (args[i] == "--dry-run") dryRun = true;
				}
				try {
					return runRenameSystemTables(dryRun);
				} catch (MigrationError e) {
					out("Rename failed: #e.message#", "red");
					rethrow;
				}
			case "diff":
				return runMigrationDiff(args);
			default:
				out("Unknown migration action: #action#", "red");
				out("Usage: wheels migrate [latest|up|down|info|doctor|forget|pretend|unlock|rename-system-tables|diff]");
				throw(type = "Wheels.InvalidArguments", message = "Unknown migration action: #action#");
		}
	}

	// ─────────────────────────────────────────────────
	//  seed — Database seeding
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels seed` arguments. All options are named (no positional), so
	 * before the ArgSpec migration the legacy getArgs() arg1-gate dropped them
	 * entirely — `wheels seed --environment=production` silently ran with
	 * defaults. ArgSpec consumes the named keys directly. `--generate` is a
	 * shorthand for `--mode=generate`.
	 */
	private struct function parseSeedArgs(required struct coll) {
		var parsed = seedArgSpec().parse(arguments.coll);
		if (len(trim(parsed.count)) && !reFind("^[0-9]+$", trim(parsed.count))) {
			throw(type = "Wheels.InvalidArguments", message = "wheels seed: count must be a whole number, got '#parsed.count#'.");
		}
		return {
			environment = parsed.environment,
			mode = parsed.generate ? "generate" : parsed.mode,
			models = trim(parsed.models),
			count = trim(parsed.count)
		};
	}

	/**
	 * Refuse a seed environment this project doesn't know (#3893): the server
	 * runs app/db/seeds.cfm plus seeds/<env>.cfm when that file exists, so a
	 * typo silently ran the main seeds only. Known: Wheels' four environments,
	 * or any name with a config/<env>/ directory or an app/db/seeds/<env>.cfm.
	 */
	private void function $assertKnownSeedEnvironment(required string environment) {
		var env = trim(arguments.environment);
		if (!len(env)) return;
		if (reFind("^[A-Za-z0-9_-]+$", env)) {
			if (listFindNoCase("development,testing,maintenance,production", env)) return;
			if (directoryExists(variables.projectRoot & "/config/" & env)) return;
			if (fileExists(variables.projectRoot & "/app/db/seeds/" & env & ".cfm")) return;
		}
		throw(
			type = "Wheels.InvalidArguments",
			message = "wheels seed: unknown environment '#env#'. Use development, testing, maintenance or production, or an environment with a config/#env#/ directory or app/db/seeds/#env#.cfm."
		);
	}

	/**
	 * hint: Run database seeds (convention-based or generated)
	 */
	public string function seed() {
		var opts = parseSeedArgs(structuredArgs(arguments));
		$assertKnownSeedEnvironment(opts.environment);
		return runSeed(opts.mode, opts.environment, opts.models, opts.count);
	}

	// ─────────────────────────────────────────────────
	//  test — Run test suite
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels test` arguments. `--filter` and its `--directory` alias set
	 * the spec filter; `--reporter` and `--db` are options (`--db` is also tracked
	 * as explicit so the runner can tell an implicit default from a chosen one);
	 * `--verbose`/`--ci`/`--core` are flags; `--no-test-db` (test-db=false) maps to
	 * useTestDB. `--slowest=N` (1..1000, validated here) sizes the slowest-spec
	 * list and `--sql-counts` asks the runner for per-spec SQL counts.
	 * A bare positional is the filter, and `-v` arrives as a positional
	 * (LuCLI only normalizes --x/--no-x) and toggles verbose. The space-separated
	 * option forms (`--filter x`) are dropped for `--filter=x` — LuCLI delivers the
	 * space form as a bare flag + a separate positional, not a named value (#2861).
	 */
	private struct function parseTestArgs(required struct coll) {
		var parsed = testArgSpec().parse(arguments.coll);

		// `--directory` is a documented alias for `--filter` (tutorial ch. 7).
		var filter = len(parsed.directory) ? parsed.directory : parsed.filter;

		// Walk positionals in LuCLI's global-index order: `-v` is the short
		// verbose flag (delivered as a positional, not normalized), and the
		// first remaining bare token is the filter when no --filter/--directory
		// option was supplied.
		var verbose = parsed.verbose;
		var indices = [];
		for (var key in arguments.coll) {
			if (reFindNoCase("^arg\d+$", key)) {
				arrayAppend(indices, val(mid(key, 4, len(key))));
			}
		}
		arraySort(indices, "numeric");
		for (var idx in indices) {
			var token = trim(arguments.coll["arg" & idx]);
			if (token == "-v") {
				verbose = true;
			} else if (len(token) && left(token, 2) != "--" && !len(filter)) {
				filter = token;
			}
		}

		// --test-timeout (terminal) wins over timeout (MCP / fixed runtimes);
		// then WHEELS_TEST_TIMEOUT, then 900 — see $resolveTestTimeout().
		var rawTimeout = parsed.timeout;
		if (structKeyExists(arguments.coll, "test-timeout")) {
			if (!isSimpleValue(arguments.coll["test-timeout"])) {
				// Not a value at all: warn and fall back like any junk timeout.
				rawTimeout = "(not a simple value)";
			} else if (len(trim(toString(arguments.coll["test-timeout"])))) {
				rawTimeout = toString(arguments.coll["test-timeout"]);
			}
		}
		var resolvedTimeout = $resolveTestTimeout(rawTimeout);

		// Deterministic sharding (core and app runners share the contract). Validate
		// here, before any HTTP request, so a bad combination fails fast instead of
		// running the full suite by accident.
		var shardCount = 1;
		var shardIndex = 1;
		var shardWeights = false;
		if (len(trim(parsed.shards))) {
			if (!isNumeric(trim(parsed.shards)) || val(trim(parsed.shards)) != int(val(trim(parsed.shards))) || val(trim(parsed.shards)) < 1 || val(trim(parsed.shards)) > 64) {
				throw(type = "Wheels.InvalidArguments", message = "wheels test: --shards must be an integer between 1 and 64.");
			}
			shardCount = int(val(trim(parsed.shards)));
		}
		if (len(trim(parsed.shard))) {
			if (!isNumeric(trim(parsed.shard)) || val(trim(parsed.shard)) != int(val(trim(parsed.shard))) || val(trim(parsed.shard)) < 1 || val(trim(parsed.shard)) > shardCount) {
				throw(type = "Wheels.InvalidArguments", message = "wheels test: --shard must be an integer between 1 and #shardCount#.");
			}
			shardIndex = int(val(trim(parsed.shard)));
		}
		if (parsed["shard-weights"]) {
			if (shardCount <= 1) {
				throw(type = "Wheels.InvalidArguments", message = "wheels test: --shard-weights requires --shards > 1.");
			}
			shardWeights = true;
		}
		var shardRequested = len(trim(parsed.shards)) || len(trim(parsed.shard)) || shardWeights;

		// Last-run selection (--failed, --failed-first, --write-shard-weights).
		var lastRunOptions = $parseTestLastRunOptions(parsed, filter, shardCount, shardRequested);

		return {
			filter = filter,
			failedMode = lastRunOptions.failedMode,
			writeShardWeights = lastRunOptions.writeShardWeights,
			slowest = parseTestSlowest(parsed.slowest),
			sqlCounts = parsed["sql-counts"],
			shardRequested = shardRequested,
			shardCount = shardCount,
			shardIndex = shardIndex,
			shardWeights = shardWeights,
			reporter = parsed.reporter,
			format = "json",
			verbose = verbose,
			ci = parsed.ci,
			core = parsed.core,
			// The core runner matches its dialect list case-sensitively
			// (runner.cfm), so `--db=MySQL` silently used the default datasource.
			db = lCase(trim(parsed.db)),
			dbExplicit = structKeyExists(arguments.coll, "db"),
			useTestDB = parsed["test-db"],
			basePath = parsed["base-path"],
			timeout = resolvedTimeout,
			timeoutWarning = $testTimeoutWarning(rawTimeout, resolvedTimeout)
		};
	}

	/**
	 * Validate the options that read tests/.wheelstest/last-run.json. Like the
	 * shard options, a bad combination fails here, before any HTTP request.
	 *
	 * @parsed The struct testArgSpec().parse() returned.
	 * @return {failedMode, writeShardWeights} - failedMode is "" (off), "only"
	 *         (--failed) or "first" (--failed-first).
	 */
	private struct function $parseTestLastRunOptions(
		required struct parsed,
		string filter = "",
		numeric shardCount = 1,
		boolean shardRequested = false
	) {
		var onlyFailed = arguments.parsed.failed;
		var failedFirst = arguments.parsed["failed-first"];
		var writeWeights = arguments.parsed["write-shard-weights"];
		if (onlyFailed && failedFirst) {
			throw(type = "Wheels.InvalidArguments", message = "wheels test: use either --failed or --failed-first, not both.");
		}
		if (onlyFailed && arguments.shardCount > 1) {
			throw(type = "Wheels.InvalidArguments", message = "wheels test: --failed cannot be combined with --shards > 1; it reruns the recorded failures as one run.");
		}
		if (writeWeights && (onlyFailed || failedFirst || arguments.shardRequested || len(trim(arguments.filter)))) {
			throw(type = "Wheels.InvalidArguments", message = "wheels test: --write-shard-weights only writes tests/shard-weights.json from the recorded durations. It runs no specs, so it takes no filter, --failed, --failed-first or shard option.");
		}
		return {
			failedMode = onlyFailed ? "only" : (failedFirst ? "first" : ""),
			writeShardWeights = writeWeights
		};
	}

	/**
	 * The one-line warning for a timeout (--test-timeout / timeout) that $resolveTestTimeout() had to
	 * ignore, or "" when it was valid or absent. A mistyped timeout still must
	 * not stop the run, but the fallback may not be silent (maintainer
	 * decision on #2963). Public for specs; hidden from MCP by the $-prefix.
	 */
	public string function $testTimeoutWarning(string parsedTimeout = "", required numeric resolvedSeconds) {
		var raw = trim(arguments.parsedTimeout);
		if (!len(raw) || (isNumeric(raw) && val(raw) > 0)) {
			return "";
		}
		return 'Warning: ignoring invalid timeout "#raw#"; using #arguments.resolvedSeconds#s';
	}

	/**
	 * Seconds to wait for the test-runner response. An explicit value wins
	 * (`--test-timeout` on the terminal, or `--timeout` on LuCLI builds with
	 * the module-timeout fix (LuCLI #130); `timeout` over MCP), then
	 * WHEELS_TEST_TIMEOUT, then 900.
	 *
	 * The shared HTTP helper reads for 120 seconds, which is right for the
	 * request/response bridge commands but is a hard ceiling on how big a suite
	 * `wheels test` can run: a suite that grows past roughly 140 seconds starts
	 * failing with `Read timed out` and NO result document at all — not a failure
	 * report, a crashed runner (issue #3352). The threshold moves with machine
	 * speed, so a suite can pass locally and fail in CI. A test run is the one
	 * command here whose duration is expected to scale with the project, so it
	 * gets its own budget rather than inheriting the bridge default.
	 *
	 * Non-numeric or non-positive input falls back to the default rather than
	 * throwing: a mistyped timeout should not be the thing that stops a test run.
	 */
	public numeric function $resolveTestTimeout(string parsedTimeout = "") {
		if (
			len(trim(arguments.parsedTimeout))
			&& isNumeric(trim(arguments.parsedTimeout))
			&& val(arguments.parsedTimeout) > 0
		) {
			return val(arguments.parsedTimeout);
		}
		// mirrors how $resolveTestBasePath() reads WHEELS_SUBPATH
		try {
			var envValue = createObject("java", "java.lang.System").getenv("WHEELS_TEST_TIMEOUT");
			if (!isNull(envValue) && len(trim(envValue)) && isNumeric(trim(envValue)) && val(envValue) > 0) {
				return val(envValue);
			}
		} catch (any e) {
		}
		return 900;
	}


	/**
	 * `--slowest=N` for `wheels test`: how many specs the slowest-spec list shows. An
	 * empty value is 0 (off); anything but an integer from 1 to 1000 is refused before
	 * any request is made. Kept out of parseTestArgs() to hold its complexity down.
	 */
	private numeric function parseTestSlowest(required string raw) {
		var value = trim(arguments.raw);
		if (!len(value)) {
			return 0;
		}
		if (!isNumeric(value) || val(value) != int(val(value)) || val(value) < 1 || val(value) > 1000) {
			throw(type = "Wheels.InvalidArguments", message = "wheels test: --slowest must be an integer between 1 and 1000.");
		}
		return int(val(value));
	}
	/**
	 * hint: Run test suite with optional filter and reporter
	 */
	public string function test() {
		var opts = parseTestArgs(structuredArgs(arguments));
		if (len(opts.timeoutWarning)) {
			out(opts.timeoutWarning, "yellow");
		}
		// --write-shard-weights converts the recorded durations; it runs nothing.
		if (opts.writeShardWeights) {
			return $writeTestShardWeights();
		}
		var filter = opts.filter;
		var reporter = opts.reporter;
		var format = opts.format;
		var verboseOutput = $resolveTestVerbosity(opts.verbose);
		var ciMode = opts.ci;
		var coreTests = opts.core;
		var db = opts.db;
		var dbExplicit = opts.dbExplicit;
		var useTestDB = opts.useTestDB;
		var basePath = opts.basePath;
		var timeoutSeconds = opts.timeout;

		// Default to APP mode unless --core is set explicitly. The previous
		// auto-detection ("if vendor/wheels/tests/ exists, default to core")
		// always picked core mode for user apps because every Wheels app has
		// the framework's tests vendored at vendor/wheels/tests/. That meant
		// `wheels test` from a user's app pointed at framework specs instead
		// of the user's own tests/specs/, producing "0 passed" silently with
		// no spec discovery.

		// Normalize short filter names to dotted paths the test runner
		// accepts. The app-runner regex (`^tests(\.[a-zA-Z0-9_]+)*$`) and
		// core-runner regex (`^(wheels\.tests|vendor\.<pkg>\.tests)...$`)
		// both reject bare names like "browser" or "models" and silently
		// fall back to the default scope, running the entire suite. The
		// CLI normalizes here so `--filter=browser` does what the user
		// expects. Onboarding finding #2. A bare spec name resolves to the one
		// spec file it names, so it runs as a single bundle (issue 3759).
		var requested = filter;
		filter = $resolveTestFilter(filter, coreTests);
		// Refuse a scope that would not run as asked, before anything runs
		// (issues 3963, 3893): no full-suite fallback, no "0 bundles" afterwards.
		var scopeProblem = $testScopeProblem(filter, coreTests, requested);
		if (len(scopeProblem)) {
			throw(type = "Wheels.TestScopeNotFound", message = scopeProblem);
		}

		// --failed / --failed-first: the bundles come from the last recorded run.
		// --failed with nothing to rerun stops here; it never runs the full suite.
		var lastRunSelection = $resolveTestBundleSelection(opts.failedMode, filter, coreTests);
		if (len(lastRunSelection.notice)) {
			out(lastRunSelection.notice, "yellow");
		}
		if (lastRunSelection.stop) {
			return "";
		}

		return runTests(
			filter, reporter, format, verboseOutput, coreTests,
			db, ciMode, useTestDB, dbExplicit, basePath, timeoutSeconds,
			opts.shardRequested, opts.shardCount, opts.shardIndex, opts.shardWeights,
			lastRunSelection.only, lastRunSelection.first,
			opts.slowest, opts.sqlCounts
		);
	}

	// Coverage: instrument app/ with function-level coverage counters, run the
	// app test suite against the running server, and report a CRAP ranking
	// (Change Risk Anti-Patterns: complexity^2 x (1 - coverage)^3 + complexity).
	// The instrumentation is reverted afterward (originals restored exactly).
	// Kept out of the docblock below: `wheels coverage --help` prints it.
	/**
	 * hint: Run the app test suite with function-level coverage and report a CRAP ranking (app/ is restored afterward)
	 */
	public string function coverage() {
		var opts = parseCoverageArgs(structuredArgs(arguments));
		var serverPort = $requireOwnRunningServer([
			"Coverage requires a running server bound to this project.",
			"Start it with: wheels start"
		]);
		var appRoot = variables.projectRoot;
		var svc = new services.coverage.CoverageService();
		var instrumented = 0;
		try {
			instrumented = svc.$instrument(appRoot & "/app");
			$purgeServerCfclasses();
			// Through the CLI's own peer-checked transport, to the verified
			// server's bound address (GHSA-x3cm-2j3q-jgg4).
			var suiteResult = makeHttpRequestWithStatus(
				requestUrl = $serverUrlBase(serverPort) & "/wheels/app/tests?format=json&coverage=true&useTestDB=" & (opts.useTestDb ? "true" : "false"),
				readTimeout = 1800000
			);
			var suite = {status = suiteResult.statusCode, body = suiteResult.body};
			var coverage = svc.$collect();
			var rows = svc.$analyze(appRoot & "/app", coverage);
			return svc.$report(rows, opts.top, instrumented, suite.status);
		} catch (any e) {
			throw(
				type = "Wheels.CoverageFailed",
				message = e.message,
				detail = e.detail ?: ""
			);
		} finally {
			svc.$revert(appRoot & "/app");
		}
	}

	/**
	 * `wheels coverage` options: --top N (report length) and --no-test-db
	 * (test-db=false). Named <command>ArgSpec so `--help` lists them.
	 */
	private any function coverageArgSpec() {
		return new services.ArgSpec()
			.option(name = "top", default = "15", description = "How many functions the CRAP ranking lists")
			.flag(name = "test-db", default = true, description = "Run the suite against the test database");
	}

	private struct function parseCoverageArgs(required struct coll) {
		var parsed = coverageArgSpec().parse(arguments.coll);
		return {
			top = Val(parsed.top),
			useTestDb = parsed["test-db"]
		};
	}

	/**
	 * Resolve the effective verbose flag for `wheels test`. The LuCLI picocli
	 * root defines `-v`/`--verbose` as GLOBAL options and consumes them
	 * wherever they appear on the command line — `wheels test --verbose`
	 * forwards only `test` to the module (verified live, issue #3113), so
	 * `parseTestArgs()` can never see the token on a normal install. The
	 * runtime conveys the flag through `init(verboseEnabled=...)` instead
	 * (LuCLI's executeModule.cfs passes `verboseEnabled=verbose`), which
	 * BaseModule stores as `variables.verboseEnabled`. Honor both sources:
	 * the parsed token still wins for direct/programmatic invocations that
	 * deliver it.
	 *
	 * Public `$`-prefixed so specs can exercise it (cli/CLAUDE.md carve-out);
	 * hidden from MCP by the `mcpHiddenTools()` structural sweep.
	 */
	public boolean function $resolveTestVerbosity(boolean parsedVerbose = false) {
		return arguments.parsedVerbose || (variables.verboseEnabled ?: false);
	}

	/**
	 * Why a resolved test scope cannot run, or "" when it can (issues 3963,
	 * 3893). The default scope (empty) always can. Otherwise the scope must
	 * be a form the runner accepts AND name a folder or spec file that exists
	 * in this project: the runner falls back to the full default suite for a
	 * scope it rejects, and reports "no test bundles ran" for one that matches
	 * nothing, so both are refused here, before anything runs. The message is
	 * self-contained because MCP clients see only the exception message.
	 */
	public string function $testScopeProblem(
		required string scope,
		boolean coreTests = false,
		string requested = ""
	) {
		var s = trim(arguments.scope);
		if (!len(s)) {
			return "";
		}
		var shown = len(trim(arguments.requested)) ? trim(arguments.requested) : s;
		var accepted = arguments.coreTests
			? "Pass a folder or spec file under vendor/wheels/tests/specs as a path (model, model/FooSpec.cfc) or dotted path (wheels.tests.specs.model), or a spec name (--filter=FooSpec)."
			: "Pass a folder or spec file under tests/specs as a path (tests/specs/models, tests/specs/models/BookSpec.cfc) or dotted path (tests.specs.models), or a spec name (--filter=BookSpec).";
		var pattern = arguments.coreTests
			? "^(wheels\.tests|vendor\.[a-z0-9][a-z0-9\-]*\.tests)(\.[a-zA-Z0-9_]+)*$"
			: "^tests(\.[a-zA-Z0-9_]+)*$";
		if (!reFindNoCase(pattern, s)) {
			return "'#shown#' is not a test scope wheels test can run (resolved to '#s#'). #accepted# Nothing was run.";
		}
		var rel = replace(s, ".", "/", "all");
		if (arguments.coreTests && reFindNoCase("^wheels/", rel)) {
			rel = "vendor/" & rel;
		}
		var target = variables.projectRoot & "/" & rel;
		if (directoryExists(target) || fileExists(target & ".cfc")) {
			return "";
		}
		return "No test folder or spec file matches '#shown#' (looked for #rel#/ and #rel#.cfc). #accepted# Nothing was run.";
	}

	/**
	 * Turn a filesystem-style test scope into the dotted form the runner takes
	 * (issue 3963). Input that is not path-like (no `/` or `\`, no `.cfc`
	 * suffix) is returned unchanged. A leading `./`, trailing slashes and a
	 * `.cfc` suffix are dropped; a path under the project root may be absolute.
	 *
	 * App mode: `tests/...` maps as written; anything else is taken relative
	 * to tests/specs (`models/BookSpec.cfc` → `tests.specs.models.BookSpec`).
	 * Core mode: `vendor/wheels/tests/...` → `wheels.tests...`,
	 * `vendor/<pkg>/tests/...` → `vendor.<pkg>.tests...`; anything else is
	 * taken relative to vendor/wheels/tests/specs.
	 */
	public string function $testPathToScope(required string filter, boolean coreTests = false) {
		var f = trim(arguments.filter);
		if (!len(f) || !reFind("[/\\]|\.[cC][fF][cC]$", f)) {
			return f;
		}
		f = replace(f, "\", "/", "all");
		var root = reReplace(replace(variables.projectRoot, "\", "/", "all"), "/+$", "");
		if (len(root) && len(f) > len(root) && compare(left(f, len(root) + 1), root & "/") == 0) {
			f = mid(f, len(root) + 2, len(f));
		}
		f = reReplace(f, "^(\./)+", "");
		f = reReplace(f, "/+$", "");
		f = reReplace(f, "\.[cC][fF][cC]$", "");
		f = reReplace(f, "/{2,}", "/", "all");
		if (!len(f)) {
			return "";
		}
		if (arguments.coreTests) {
			if (reFind("^vendor/wheels/tests(/|$)", f)) {
				f = mid(f, len("vendor/") + 1, len(f));
			} else if (!reFind("^(wheels/tests|vendor/[a-z0-9][a-z0-9\-]*/tests)(/|$)", f)) {
				f = "wheels/tests/specs/" & f;
			}
		} else if (!reFind("^tests(/|$)", f)) {
			f = "tests/specs/" & f;
		}
		return replace(f, "/", ".", "all");
	}

	/**
	 * Normalize a short filter name to a path the test runner's directory
	 * regex will accept. App mode prepends `tests.specs.`; core mode
	 * prepends `wheels.tests.specs.`. Already-qualified inputs pass through
	 * unchanged. Empty input stays empty (server applies its default).
	 *
	 * Examples:
	 *   "" → ""                                      (default scope)
	 *   "browser" → "tests.specs.browser"            (app mode)
	 *   "browser" → "wheels.tests.specs.browser"     (core mode)
	 *   "tests.specs.browser" → "tests.specs.browser"
	 *   "wheels.tests.specs.model" → "wheels.tests.specs.model"
	 *   "vendor.wheels-sentry.tests" → "vendor.wheels-sentry.tests"
	 *   "tests/specs/models/BookSpec.cfc" → "tests.specs.models.BookSpec" (a path, issue 3963)
	 */
	public string function $normalizeTestFilter(
		required string filter,
		boolean coreTests = false
	) {
		var f = $testPathToScope(trim(arguments.filter), arguments.coreTests);
		if (!len(f)) return "";

		if (arguments.coreTests) {
			// Core runner accepts wheels.tests.* or vendor.<pkg>.tests.*
			if (reFindNoCase("^(wheels\.tests|vendor\.[a-z0-9][a-z0-9\-]*\.tests)(\.[a-zA-Z0-9_]+)*$", f)) {
				return f;
			}
			return "wheels.tests.specs." & f;
		}

		// App runner accepts tests.* (and treats `tests` alone as a valid root)
		if (reFindNoCase("^tests(\.[a-zA-Z0-9_]+)*$", f)) {
			return f;
		}
		return "tests.specs." & f;
	}

	/**
	 * $normalizeTestFilter(), plus single-spec-file lookup (issue 3759). A
	 * bare name that is neither a folder nor a spec file directly under the
	 * spec root (tests/specs, or vendor/wheels/tests/specs with --core) is
	 * matched against spec file names anywhere below it: one match becomes
	 * its dotted path, which the runner runs as that one bundle. More than
	 * one match throws Wheels.AmbiguousTestFilter listing them, rather than
	 * guessing. No match is left as normalized, so the runner reports the
	 * 0-bundle scope as a failure. An explicit dotted path is taken as
	 * written.
	 *
	 * Examples (app mode):
	 *   "favorites"            → "tests.specs.favorites"            (a folder)
	 *   "PageFavoritesSpec"    → "tests.specs.favorites.PageFavoritesSpec"
	 *   "tests.specs.x.YSpec"  → "tests.specs.x.YSpec"              (unchanged)
	 */
	public string function $resolveTestFilter(
		required string filter,
		boolean coreTests = false
	) {
		var raw = trim(arguments.filter);
		// A bare spec file name ("BookSpec.cfc") is looked up like "BookSpec".
		if (reFind("^[^/\\]+\.[cC][fF][cC]$", raw)) {
			raw = left(raw, len(raw) - 4);
		}
		var normalized = $normalizeTestFilter(raw, arguments.coreTests);
		if (!len(raw) || reFind("[./\\]", raw)) {
			return normalized;
		}
		var specRoot = variables.projectRoot & (arguments.coreTests ? "/vendor/wheels/tests/specs" : "/tests/specs");
		if (
			!directoryExists(specRoot)
			|| directoryExists(specRoot & "/" & raw)
			|| fileExists(specRoot & "/" & raw & ".cfc")
		) {
			return normalized;
		}
		var prefix = arguments.coreTests ? "wheels.tests.specs" : "tests.specs";
		var rootPath = createObject("java", "java.io.File").init(specRoot).getCanonicalPath();
		// Containment goes through $pathWithinExact(), an exact comparison with
		// a separator boundary, so a sibling such as tests/specsOld reached
		// through a symlink is outside (issue 3800).
		var rootPrefix = rootPath & createObject("java", "java.io.File").separator;
		var matches = [];
		for (var path in directoryList(specRoot, true, "path", "*.cfc")) {
			var filePath = createObject("java", "java.io.File").init(path).getCanonicalPath();
			var fileName = listLast(replace(filePath, "\", "/", "all"), "/");
			if (compareNoCase(fileName, raw & ".cfc") != 0 || !$pathWithinExact(rootPath, filePath)) {
				continue;
			}
			var rel = replace(mid(filePath, len(rootPrefix) + 1, len(filePath)), "\", "/", "all");
			var dotted = prefix & "." & replace(left(rel, len(rel) - 4), "/", ".", "all");
			// A folder symlinked from elsewhere inside the root lists the same
			// file twice under one canonical path: count it once (issue 3800).
			if (!arrayFind(matches, dotted)) {
				arrayAppend(matches, dotted);
			}
		}
		if (arrayLen(matches) == 1) {
			return matches[1];
		}
		if (arrayLen(matches) > 1) {
			arraySort(matches, "textnocase");
			throw(
				type = "Wheels.AmbiguousTestFilter",
				message = "'#raw#' matches #arrayLen(matches)# spec files: #arrayToList(matches, ', ')#. "
					& "Re-run with the dotted path of the one you mean, e.g. --filter=#matches[1]#",
				detail = arrayToList(matches, chr(10))
			);
		}
		return normalized;
	}

	/**
	 * True when `candidate` is `root` itself or a descendant of it. Both must
	 * already be canonical. The comparison is exact (Compare) and qualified by
	 * a separator boundary, so `/srv/App-extra` is not inside `/srv/App`.
	 * Mirrors wheels.PathGuard.pathWithinExact(), which the CLI does not load.
	 * Keep the two in sync: a change to either belongs in both. The only
	 * intended differences are the optional `separator` argument here and
	 * $nativeSeparator() being public.
	 * Public for specs; $-prefixed, so hidden from MCP.
	 *
	 * @separator The platform separator; empty means $nativeSeparator(). Specs
	 *            pass it to cover Windows behaviour on any host.
	 */
	public boolean function $pathWithinExact(
		required string root,
		required string candidate,
		string separator = ""
	) {
		// Normalise ONLY the platform's native separator. A backslash is a legal filename
		// byte on POSIX, so converting it there would merge a distinct sibling ("App\x")
		// into the root ("App/x"); only Windows uses "\" as a path separator.
		var windows = (len(arguments.separator) ? arguments.separator : $nativeSeparator()) == "\";
		var cand = windows ? replace(arguments.candidate, "\", "/", "all") : arguments.candidate;
		var baseInput = windows ? replace(arguments.root, "\", "/", "all") : arguments.root;
		var base = reReplace(baseInput, "/+$", "");
		if (compare(cand, base) == 0) {
			return true;
		}
		return len(cand) > len(base)
			&& compare(left(cand, len(base) + 1), base & "/") == 0;
	}

	/**
	 * The platform's native path separator. Prefers java.io.File.separator; falls
	 * back to the OS name; defaults to the POSIX "/". It is never inferred from
	 * seeing a backslash in a path. Mirrors wheels.PathGuard.$nativeSeparator();
	 * keep the two in sync. Public for specs.
	 */
	public string function $nativeSeparator() {
		try {
			var sep = createObject("java", "java.io.File").separator;
			if (sep == "\" || sep == "/") {
				return sep;
			}
		} catch (any e) {
		}
		try {
			if (structKeyExists(server, "os") && structKeyExists(server.os, "name") && findNoCase("windows", server.os.name)) {
				return "\";
			}
		} catch (any e) {
		}
		return "/";
	}


	// ─────────────────────────────────────────────────
	//  lookup — Offline API and guides lookup
	// ─────────────────────────────────────────────────

	private any function lookupArgSpec() {
		return new services.ArgSpec()
			.positional(name = "query", required = true, description = "A function name (findAll, model.findAll), a phrase (nested resources), or an id from an earlier result (api:model.findAll)")
			.option(name = "kind", default = "all", choices = "all,api,guides", description = "Search the API reference, the guides, or both")
			.option(name = "limit", default = 5, type = "numeric", description = "Most results to return (1-20)")
			.option(name = "format", default = "text", choices = "text,json", description = "Output format");
	}

	/**
	 * hint: Look up the Wheels API and guides offline: a function name, a phrase, or an id from an earlier result
	 */
	public string function lookup() {
		var usage = "Usage: wheels lookup <query> [--kind=all|api|guides] [--limit=5] [--format=text|json]";
		var opts = {};
		try {
			opts = lookupArgSpec().parse(structuredArgs(arguments));
		} catch (Wheels.CLI.MissingArgument e) {
			$refuse("Missing a query: a function name (findAll), a phrase (nested resources), or an id from an earlier result. " & usage);
		}

		var index = new services.DocsIndex($docsIndexPath());
		if (!index.exists()) {
			// Self-contained: an MCP client sees only the message (it drops what was printed).
			throw(
				type = "Wheels.DocsIndexMissing",
				message = "This Wheels CLI has no docs index (#$docsIndexPath()#). Release and snapshot builds include it; "
					& "from a source checkout, build it with: node tools/build/scripts/build-docs-index.mjs"
			);
		}

		var result = index.lookup(opts.query, opts.kind, opts.limit);
		result["index"] = index.meta();
		var note = $docsIndexVersionNote(result.index.frameworkVersion);

		if (opts.format == "json") {
			if (len(note)) {
				result["note"] = note;
			}
			out(serializeJSON(result));
			return "";
		}

		if (result.mode != "search") {
			if (!arrayLen(result.entries)) {
				out("No entry with id ""#result.query#"".");
			}
			for (var entry in result.entries) {
				$printDocsEntry(entry);
			}
		} else if (!arrayLen(result.results)) {
			out("No matches for ""#result.query#"". Try fewer or different words, or search https://guides.wheels.dev/");
		} else {
			for (var i = 1; i <= arrayLen(result.results); i++) {
				var hit = result.results[i];
				out("#i#. [#hit.kind#] #hit.title#", "bold");
				if (len(hit.snippet)) {
					out("   " & hit.snippet);
				}
				out("   " & hit.url);
				out("   id: " & hit.id);
			}
			out("");
			out("For a whole entry: wheels lookup <id>");
		}
		if (len(note)) {
			out(note, "yellow");
		}
		return "";
	}

	/**
	 * The docs index the CLI module ships (built at release and snapshot time).
	 * Public for specs ($-prefixed, so hidden from MCP).
	 */
	public string function $docsIndexPath() {
		return getDirectoryFromPath(getCurrentTemplatePath()) & "data/docs-index.json";
	}

	/**
	 * A note when the index describes another framework version than this CLI
	 * (a stale index in a source checkout). Pre-release suffixes are ignored:
	 * a 4.2.0-snapshot.N CLI reads a 4.2.0 snapshot index.
	 */
	private string function $docsIndexVersionNote(required string indexVersion) {
		var cliBase = reMatch("^\d+\.\d+\.\d+", $displayVersion());
		var indexBase = reMatch("^\d+\.\d+\.\d+", arguments.indexVersion);
		if (!arrayLen(cliBase) || !arrayLen(indexBase) || cliBase[1] == indexBase[1]) {
			return "";
		}
		return "This docs index is for Wheels #arguments.indexVersion#; this CLI is #$displayVersion()#.";
	}

	private void function $printDocsEntry(required struct entry) {
		var e = arguments.entry;
		if (e.kind == "api") {
			var names = [];
			for (var p in e.params) {
				arrayAppend(names, p.name);
			}
			out("#e.name#(#arrayToList(names, ", ")#) returns #e.returns#", "bold");
			out("Available in: #arrayToList(e.scopes, ", ")#   Section: #e.section#");
			out("");
			out(e.hint);
			if (arrayLen(e.params)) {
				out("");
				out("Parameters:", "bold");
				for (var p in e.params) {
					var detail = p.type & (p.required ? ", required" : "") & (len(p["default"]) ? ", default " & p["default"] : "");
					out("  #p.name# (#detail#)" & (len(p.hint) ? ": " & p.hint : ""));
				}
			}
			if (len(e.example)) {
				out("");
				out("Example:", "bold");
				out(e.example);
			}
		} else {
			out(compare(e.page, e.heading) == 0 ? e.page : e.page & " › " & e.heading, "bold");
			out("");
			out(e.text);
		}
		out("");
		out(e.url);
		out("");
	}

	// ─────────────────────────────────────────────────
	//  docs — Local offline documentation bundle
	// ─────────────────────────────────────────────────

	/**
	 * hint: Fetch the local offline documentation bundle (so the guides and API reference work with no internet connection)
	 */
	public string function docs() {
		var args = new services.ArgSpec().toArgv(structuredArgs(arguments));
		// The first non-flag token, so a bare `wheels docs --offline` (or
		// `--force`) runs the default fetch instead of being read as an action.
		var action = "fetch";
		for (var token in args) {
			if (left(token, 2) != "--") {
				action = lCase(token);
				break;
			}
		}
		// Resolve --force HERE, in the command that actually receives the parsed
		// argv. docsFetch() takes no arguments, so a helper reading its
		// `arguments` scope always saw an empty struct and the flag was
		// silently ignored.
		var force = false;
		for (var a in args) {
			if (lCase(a) == "--force") {
				force = true;
			}
		}
		// --offline / WHEELS_OFFLINE=1: sets request.$wheelsOffline, which
		// docsFetch() and the HttpClient download gate both honour.
		$consumeOfflineFlag(args);
		switch (action) {
			case "fetch":
				return docsFetch(force = force);
			case "status":
				return docsStatus();
			default:
				$refuse("Unknown docs action: #action#. Try: fetch, status");
		}
	}

	/**
	 * Downloads wheels-docs-<version>.zip into <CLI home>/docs/<version>/,
	 * which is where Public::$docsBundleRoot() looks for it. Skips the download
	 * when that version is already unpacked, so this is safe to run repeatedly
	 * (the Homebrew formula's wrapper does essentially the same thing on
	 * install/upgrade).
	 *
	 * The zip is checked against the .sha512 file the release publishes next
	 * to it before anything is unpacked. Every failure throws
	 * Wheels.DocsFetchFailed, so the command exits non-zero, and leaves any
	 * previously installed docs for that version in place.
	 */
	private string function docsFetch(boolean force = false) {
		var version = $docsFrameworkVersion();
		if (!len(version)) {
			$docsFetchFail("Could not determine the framework version — is this a Wheels project?");
		}
		var home = $resolveLucliHome();
		if (!len(home)) {
			$docsFetchFail("Could not resolve the Wheels CLI home directory.");
		}
		var target = home & "/docs/" & version;

		if (directoryExists(target) && !arguments.force) {
			out("Documentation for #version# is already installed.", "green");
			out("  #target#");
			out("  Re-run with --force to replace it.");
			// The bundle cache is per CLI home and shared by every app, so a
			// second app finds it installed and still needs its own mirror.
			$docsMountIntoWebroot(target);
			return "";
		}
		if ($isOffline()) {
			$docsFetchFail(
				"Offline mode is enabled (--offline / WHEELS_OFFLINE=1): downloading the docs bundle for #version# requires network access.",
				["  Run again without --offline to download it."]
			);
		}

		// Not `url` — a variable named after a reserved CFML scope shadows it,
		// and the download then receives the URL scope struct instead of the
		// string ("Can't cast Complex Object Type [URL scope] to String").
		var bundleUrl = $docsBundleUrl(version);
		var checksumUrl = bundleUrl & ".sha512";
		var timeouts = $docsFetchTimeouts();
		out("Fetching docs for #version#...");
		out("  #bundleUrl#");

		// The published checksum first: without it there is nothing to verify
		// the bundle against, so there is no point downloading the bundle.
		// Downloaded to a file rather than via get(): GitHub serves release
		// assets as application/octet-stream, which cfhttp returns as binary.
		// A per-run temp name, so two concurrent fetches never share a file.
		var runId = createUUID();
		var checksumTmp = getTempDirectory() & "wheels-docs-#version#-#runId#.zip.sha512";
		var checksumText = "";
		try {
			new services.packages.HttpClient(timeoutSeconds = timeouts.checksum).download(checksumUrl, checksumTmp);
			checksumText = fileRead(checksumTmp, "utf-8");
		} catch (any e) {
			$docsFetchFail(
				"Could not download the bundle's published SHA-512 checksum: #e.message#",
				["  The bundle is only installed after it matches #checksumUrl#.",
				 "  A release without a docs asset will 404 here — the bundle and its .sha512 are",
				 "  built by tools/build/scripts/build-docs.sh and attached to the release."]
			);
		} finally {
			if (fileExists(checksumTmp)) {
				fileDelete(checksumTmp);
			}
		}
		var expected = $docsParseChecksum(checksumText);
		if (!len(expected)) {
			$docsFetchFail("The bundle's checksum file at #checksumUrl# does not contain a SHA-512 hash.");
		}

		var tmp = getTempDirectory() & "wheels-docs-#version#-#runId#.zip";
		// Unpack into a sibling staging directory and swap it in only once
		// unzip succeeds, so a failure never leaves a half-unpacked docs dir
		// (or deletes a working install on --force).
		var staging = home & "/docs/." & version & ".partial-" & runId;
		try {
			try {
				new services.packages.HttpClient(timeoutSeconds = timeouts.bundle).download(bundleUrl, tmp);
			} catch (any e) {
				$docsFetchFail("Download failed: #e.message#");
			}

			var actual = lCase(hash(fileReadBinary(tmp), "SHA-512"));
			if (actual != expected) {
				$docsFetchFail(
					"The downloaded bundle does not match its published SHA-512 checksum; nothing was installed.",
					["  expected: #expected#", "  actual:   #actual#"]
				);
			}

			directoryCreate(staging, true);
			// The bundle is zipped with its contents at the root (manifest.json,
			// guides/, api/), so unpack straight into the staging directory.
			try {
				$docsUnzip(tmp, staging);
			} catch (any e) {
				$docsFetchFail("Could not unpack the bundle: #e.message#");
			}

			try {
				if (directoryExists(target)) {
					directoryDelete(target, true);
				}
				directoryRename(staging, target);
			} catch (any e) {
				$docsFetchFail("Could not install the unpacked bundle at #target#: #e.message#");
			}
		} finally {
			if (fileExists(tmp)) {
				fileDelete(tmp);
			}
			if (directoryExists(staging)) {
				directoryDelete(staging, true);
			}
		}

		out("Installed documentation for #version# (SHA-512 verified).", "green");
		out("  #target#");
		$docsMountIntoWebroot(target);
		return "";
	}

	/**
	 * Unpacks a zip with java.util.zip rather than a shell `unzip`: an
	 * argument string broke on paths with spaces, and Windows has no `unzip`.
	 * Lucee's extract() is not an option either: `extract` is shadowed in
	 * this module's scope by a helper with a different arity. An entry that
	 * would land outside destDir (`../x`, an absolute path) throws instead of
	 * being skipped, so a hostile bundle installs nothing.
	 */
	private void function $docsUnzip(required string zipPath, required string destDir) {
		var root = createObject("java", "java.io.File").init(arguments.destDir).getCanonicalFile();
		var rootPath = root.toPath();
		var zip = createObject("java", "java.util.zip.ZipFile").init(arguments.zipPath);
		try {
			var entries = zip.entries();
			while (entries.hasMoreElements()) {
				var entry = entries.nextElement();
				var outFile = createObject("java", "java.io.File").init(root, entry.getName()).getCanonicalFile();
				// A `./` directory entry is the root itself: nothing to create.
				if (entry.isDirectory() && outFile.equals(root)) {
					continue;
				}
				if (!outFile.toPath().startsWith(rootPath) || outFile.equals(root)) {
					throw(type = "Wheels.DocsFetchFailed", message = "the archive entry '#entry.getName()#' points outside the docs directory");
				}
				if (entry.isDirectory()) {
					outFile.mkdirs();
					continue;
				}
				outFile.getParentFile().mkdirs();
				var input = zip.getInputStream(entry);
				try {
					createObject("java", "java.nio.file.Files").copy(
						input,
						outFile.toPath(),
						[createObject("java", "java.nio.file.StandardCopyOption").REPLACE_EXISTING]
					);
				} finally {
					input.close();
				}
			}
		} finally {
			zip.close();
		}
	}

	/**
	 * Prints the failure (plus any hint lines) and throws, so `wheels docs
	 * fetch` exits non-zero instead of reporting success after a failure.
	 */
	private void function $docsFetchFail(required string message, array hints = []) {
		// The thrown error prints the message; printing it here as well showed
		// every docs fetch failure twice.
		for (var hint in arguments.hints) {
			out(hint);
		}
		throw(type = "Wheels.DocsFetchFailed", message = arguments.message);
	}

	/**
	 * The hash from a published .sha512 file, lower-cased: the first token of
	 * `sha512sum`/`shasum -a 512` output ("<hex>  wheels-docs-<v>.zip").
	 * Returns "" when that token is not a 128-character hex string.
	 */
	private string function $docsParseChecksum(required string content) {
		var first = lCase(listFirst(trim(arguments.content), " #chr(9)##chr(10)##chr(13)#"));
		return reFind("^[0-9a-f]{128}$", first) ? first : "";
	}

	/**
	 * Mirrors the unpacked bundle into the project's webroot as wheels-docs/.
	 *
	 * Required, not a convenience: the dev server's Lucee urlRewrite only
	 * routes EXTENSION-LESS paths to the front controller, so the bundle's
	 * /wheels-docs/.../_astro/*.css and pagefind assets have to be real files
	 * under the webroot for the container to serve them. Pages still go through
	 * the framework route.
	 *
	 * Only a docs mirror is ever replaced: the bundle's manifest.json marks
	 * one (made by this command, an older CLI or the Linux package wrapper).
	 * A public/wheels-docs without it is the user's own and is left alone.
	 * The mirror is refreshed only when missing or when its manifest.json
	 * differs from the cache's (a version change). It is a real copy, never
	 * hardlinks, so edits in the app cannot change the shared cache. It is
	 * built beside the target and swapped in by rename. A failed copy or swap
	 * goes through $docsFetchFail, so `wheels docs fetch` exits non-zero; a
	 * user's own folder or a symlink left alone is not a failure. Same rules
	 * as the Linux package wrapper's docs-mirror block.
	 */
	private void function $docsMountIntoWebroot(required string source) {
		var webroot = variables.projectRoot & "/public";
		if (!directoryExists(webroot)) {
			out("  (no public/ webroot found — skipping the webroot mount)", "yellow");
			return;
		}
		var mount = webroot & "/wheels-docs";
		var sourceManifest = arguments.source & "/manifest.json";
		var mountManifest = mount & "/manifest.json";

		// Clear leftovers from runs that were killed mid-copy or mid-swap.
		for (var name in directoryList(webroot, false, "name")) {
			if (left(name, 17) == ".wheels-docs-new." || left(name, 17) == ".wheels-docs-old.") {
				try {
					directoryDelete(webroot & "/" & name, true);
				} catch (any e) {
					// Best effort; a stale temp dir does not block the mount.
				}
			}
		}

		if (!fileExists(sourceManifest)) {
			$docsFetchFail(
				"The docs at #arguments.source# have no manifest.json, so they were not mounted into the webroot.",
				["  Re-run `wheels docs fetch --force` to reinstall the bundle."]
			);
		}
		var mountPath = createObject("java", "java.io.File").init(mount).toPath();
		if (createObject("java", "java.nio.file.Files").isSymbolicLink(mountPath)) {
			// Never swap out a link: deleting it recursively could follow it
			// into whatever it points at.
			out("  Left #mount# alone: it is a symbolic link, not a docs mirror.", "yellow");
			out("  Remove the link and run `wheels docs fetch --force` to mount the docs there.");
			return;
		}
		if (directoryExists(mount) || fileExists(mount)) {
			if (!fileExists(mountManifest)) {
				out("  Left #mount# alone: it has no manifest.json, so it is not a docs mirror.", "yellow");
				out("  Move or rename it and run `wheels docs fetch --force` to mount the docs there.");
				return;
			}
			if (compare(fileRead(mountManifest), fileRead(sourceManifest)) == 0) {
				$docsMirrorGitignore(mount);
				out("  The webroot mirror at #mount# is current.", "green");
				out("  Read them at /wheels-docs/guides/ and /wheels-docs/api/ while the dev server runs.");
				return;
			}
		}

		var runId = createUUID();
		var tmp = webroot & "/.wheels-docs-new." & runId;
		var old = webroot & "/.wheels-docs-old." & runId;
		try {
			directoryCopy(arguments.source, tmp, true);
			$docsMirrorGitignore(tmp);
		} catch (any e) {
			if (directoryExists(tmp)) {
				try { directoryDelete(tmp, true); } catch (any ignored) {}
			}
			$docsFetchFail(
				"The docs were installed, but copying them into the webroot failed: #e.message#",
				["  #mount# was left as it was."]
			);
		}
		var hadOld = directoryExists(mount);
		if (hadOld) {
			try {
				directoryRename(mount, old);
			} catch (any e) {
				try { directoryDelete(tmp, true); } catch (any ignored) {}
				$docsFetchFail(
					"The docs were installed, but the old docs mirror at #mount# could not be moved aside: #e.message#",
					["  #mount# was left as it was."]
				);
			}
		}
		try {
			directoryRename(tmp, mount);
		} catch (any e) {
			if (hadOld && !directoryExists(mount)) {
				try { directoryRename(old, mount); } catch (any ignored) {}
			}
			try { directoryDelete(tmp, true); } catch (any ignored) {}
			$docsFetchFail(
				"The docs were installed, but the new docs mirror could not be put in place at #mount#: #e.message#",
				[hadOld && directoryExists(mount) ? "  The previous mirror was restored." : "  Re-run `wheels docs fetch --force`."]
			);
		}
		if (hadOld) {
			try {
				directoryDelete(old, true);
			} catch (any e) {
				// Cleared as a leftover on the next run.
			}
		}
		out("  Mounted at #mount#", "green");
		out("  Read them at /wheels-docs/guides/ and /wheels-docs/api/ while the dev server runs.");
	}

	/**
	 * Keeps the docs mirror out of git: a `.gitignore` of `*` inside it, so apps
	 * created before the template listed public/wheels-docs/ don't commit the
	 * ~300 MB mirror. Written only when missing.
	 */
	private void function $docsMirrorGitignore(required string dir) {
		var path = arguments.dir & "/.gitignore";
		if (!fileExists(path)) {
			fileWrite(path, "## The Wheels docs mirror (wheels docs fetch); not part of the app." & chr(10) & "*" & chr(10));
		}
	}

	/**
	 * Reports whether a docs bundle is installed for the current project.
	 */
	private string function docsStatus() {
		var version = $docsFrameworkVersion();
		var home = $resolveLucliHome();
		if (!len(version) || !len(home)) {
			$refuse("Could not determine the framework version or the CLI home: run wheels docs status from a Wheels project.", "Wheels.DocsStatusFailed");
		}
		var target = home & "/docs/" & version;
		if (!directoryExists(target)) {
			out("No documentation installed for #version#.", "yellow");
			out("  Run `wheels docs fetch` to download it.");
			return "";
		}
		var manifestPath = target & "/manifest.json";
		out("Documentation for #version# is installed.", "green");
		out("  #target#");
		if (fileExists(manifestPath)) {
			try {
				var manifest = deserializeJSON(fileRead(manifestPath));
				if (structKeyExists(manifest, "docsVersion")) {
					out("  docs version:  #manifest.docsVersion#");
				}
				if (structKeyExists(manifest, "builtAt")) {
					out("  built:         #manifest.builtAt#");
				}
			} catch (any e) {
				// A malformed manifest is not worth failing status over.
			}
		}
		return "";
	}

	/**
	 * The framework version the docs cache is keyed by — the same value
	 * Public::$docsBundleRoot() appends to the docs path, read from the
	 * project's vendor/wheels/wheels.json.
	 */
	private string function $docsFrameworkVersion() {
		var manifestPath = variables.projectRoot & "/vendor/wheels/wheels.json";
		if (!fileExists(manifestPath)) {
			return "";
		}
		try {
			var manifest = deserializeJSON(fileRead(manifestPath));
			var version = manifest.version ?: "";
			// An unstamped dev checkout reports a build token rather than a
			// version; treat that as unknown rather than creating a bogus cache.
			if (!len(version) || find("@", version)) {
				return "";
			}
			return version;
		} catch (any e) {
			return "";
		}
	}

	/**
	 * Seconds each `docs fetch` download may take (cfhttp's total timeout). The
	 * checksum is a few hundred bytes; the bundle is about 40 MB, so its limit
	 * allows roughly 1 Mbit/s. Keep both as short as a real transfer allows: on
	 * Lucee, a cfhttp call whose response completes before the tag starts
	 * waiting for it only returns when the whole timeout has passed (the
	 * executor's notify can come first; seen against a local stub, #4232).
	 */
	private struct function $docsFetchTimeouts() {
		return {checksum: 30, bundle: 300};
	}

	/**
	 * Snapshots publish to the snapshots repo and releases to the main repo,
	 * mirroring how the Homebrew formulae resolve their artifacts.
	 */
	private string function $docsBundleUrl(required string version) {
		var repo = find("-snapshot", arguments.version) ? "wheels-snapshots" : "wheels";
		return "https://github.com/wheels-dev/#repo#/releases/download/v#arguments.version#/wheels-docs-#arguments.version#.zip";
	}


	// ─────────────────────────────────────────────────
	//  reload — Reload application
	// ─────────────────────────────────────────────────

	// The reload password
	// gates the HTTP `?reload=true` endpoint against remote attackers;
	// the CLI reads it from `.env` or `config/settings.cfm` and forwards
	// it because it runs locally with filesystem access. This matches
	// how Rails, Laravel, Symfony, etc. treat CLI-vs-HTTP — the CLI is
	// already trusted at the same level as the project on disk. See
	// issue #2477 and `deployment/security-hardening.mdx`.
	// Kept out of the docblock below: `wheels reload --help` prints it.
	/**
	 * hint: Reload the running Wheels application (the CLI forwards the reload password from .env or config/settings.cfm).
	 */
	public string function reload() {
		// Validate arguments before touching the server (#2963): an unknown or
		// valueless key must fail on its own, not behind "no server running".
		var reloadOpts = parseConsoleArgs(structuredArgs(arguments));

		// Write-side guard: reload mutates the running app's state, so it must
		// target THIS project's own registered server — never a sibling app on a
		// common port or on this project's configured port. It also carries the
		// reload password, which must never reach an unverified server.
		var serverPort = $requireOwnRunningServer([
			"Reload requires this project's own server (started with: wheels start)."
		]);

		// Auto-detect the reload password from .env / config, but let an explicit
		// `--password=<value>` override it (parity with `wheels console`). The
		// auto-detect default is unchanged when no flag is given.
		var password = len(reloadOpts.password) ? reloadOpts.password : detectReloadPassword();

		// F5 fix: physically wipe the Lucee compiled-class cache before
		// triggering the framework reload. Lucee Express's default
		// `inspectTemplate=once` means Lucee compiles each CFC once, caches
		// the .class on disk, and never re-checks the source timestamp.
		// `?reload=true` resets Wheels application state via applicationStop()
		// but does not invalidate Lucee's template cache, so edits to models,
		// controllers, and config silently miss until cfclasses is wiped.
		// See onboarding finding F5.
		$purgeServerCfclasses();

		// Response honesty (#3059): a SUCCESSFUL reload is ALWAYS a 302 — the
		// framework's reload gate restarts the app and then location()-redirects
		// (public/Application.cfc :: $handleRestartAppRequest). Redirects stay
		// OFF so the raw status is the verdict: following the success-redirect
		// would collapse a real reload (302 -> 200 at `/`) into the same 200 a
		// wrong-password page render produces. Failures print-then-throw per
		// the #2941 exit-code convention so `wheels reload && ...` gates work.
		var reloadRequest = $buildReloadRequest($serverOrigin(serverPort) & "/", password);
		var reloadState = { statusCode = 0 };
		try {
			reloadState.statusCode = makeHttpRequestWithStatus(
				requestUrl = reloadRequest.requestUrl,
				followRedirects = false,
				headers = reloadRequest.headers
			).statusCode;
		} catch (any e) {
			out("Failed to reload: #e.message#", "red");
			if (!len(password)) {
				out("Hint: Set WHEELS_RELOAD_PASSWORD in .env or config/settings.cfm", "yellow");
			}
			throw(
				type = "Wheels.ReloadFailed",
				message = "Reload request to #$serverHostPort(serverPort)# failed: #e.message#"
			);
		}

		var verdict = $evaluateReloadResponse(reloadState.statusCode);
		if (!verdict.success) {
			out(verdict.message, "red");
			if (!len(password)) {
				out("Hint: Set WHEELS_RELOAD_PASSWORD in .env or config/settings.cfm", "yellow");
			}
			verbose("URL: #$serverOrigin(serverPort)#/?reload=true");
			throw(type = "Wheels.ReloadFailed", message = verdict.message);
		}

		out("Application reloaded successfully.", "green");
		// Surface the actual reload contract (verified live on Lucee 7,
		// see #3110): an authorized `?reload=true&password=...` calls
		// applicationStop(), so the next request re-fires onApplicationStart
		// in full — app/events/onapplicationstart.cfm, config/services.cfm,
		// and the PackageLoader all re-run. Caveat: the restart only
		// happens when the reload password resolves; a missing or wrong
		// password silently serves the request without restarting
		// (#3059 / #3062).
		out("Note: an authorized reload re-fires onApplicationStart (re-runs config/services.cfm and the package loader). A missing or wrong reload password silently skips the restart.", "cyan");
		verbose("URL: #$serverOrigin(serverPort)#/?reload=true");
		return "";
	}

	/**
	 * Verdict for a `?reload=true` response status (#3059).
	 *
	 * The framework's reload gate restarts the app and then redirects via
	 * location(), so a successful reload is always a 3xx (302 in practice).
	 * A 2xx means the warm-path gate fell through and the page was served
	 * normally — the reload password didn't match, nothing restarted (404
	 * is the same fall-through on an app without a root route). 4xx/5xx
	 * means the endpoint itself errored (e.g. the #3053 Adobe regression).
	 *
	 * Public ONLY so ReloadCommandSpec can unit-test it (the cli/CLAUDE.md
	 * "public for specs" carve-out) — hidden from MCP via the structural
	 * $-prefix sweep in mcpHiddenTools().
	 */
	public struct function $evaluateReloadResponse(required numeric statusCode) {
		if (arguments.statusCode >= 300 && arguments.statusCode < 400) {
			return { success = true, message = "" };
		}
		if (arguments.statusCode >= 400) {
			return {
				success = false,
				message = "Reload failed: the server returned HTTP #arguments.statusCode#. The application was NOT reloaded — check the server's error output."
			};
		}
		return {
			success = false,
			message = "Reload was not triggered: the server served the page normally (HTTP #arguments.statusCode#) instead of answering with the reload redirect (302). The application was NOT reloaded — check the reload password."
		};
	}

	// ─────────────────────────────────────────────────
	//  start / stop — Dev server management
	// ─────────────────────────────────────────────────

	/**
	 * hint: Start the Wheels development server via LuCLI
	 */
	public string function start() {
		// `--port 8931` (space form) arrives as port="true" plus a positional;
		// without re-binding it, toArgv() reordered it to "8931 --port" and
		// the port was silently dropped (#3895).
		// Both may arrive that way at once; they bind by value shape.
		var args = new services.ArgSpec().toArgv(
			new services.ArgSpec().bindSpaceFormValues(structuredArgs(arguments), {port = "^[0-9]+$", engine = "^[A-Za-z][A-Za-z0-9_-]*$"})
		);

		// Refuse to start from a non-Wheels-project directory. LuCLI's
		// `server start` derives the server name from the cwd basename and
		// silently registers a new context — running `wheels start` in the
		// wrong directory leaves orphan registrations like `ws` or
		// `Downloads`. Onboarding finding F6.
		if (!$isWheelsProjectDir(variables.projectRoot)) {
			out("This directory does not look like a Wheels project.", "yellow");
			out("  Expected: config/settings.cfm under the current directory.", "yellow");
			out("");
			out("Tip: cd into your project directory, or run `wheels new <appname>`", "cyan");
			out("     to scaffold one.", "cyan");
			// Non-zero exit: printing guidance and returning "" reported success.
			throw(type = "Wheels.NotAWheelsProject", message = "wheels start: this directory is not a Wheels project (no config/settings.cfm).");
		}

		// Detect a stale `<lucliHome>/servers/<basename>/` registration before
		// delegating to LuCLI. Without this intercept, LuCLI emits a numbered
		// recovery prompt referencing `lucli server start --force`, but `lucli`
		// isn't on PATH after `brew install wheels` — the user gets an
		// unactionable error from a fresh `wheels start`. Onboarding F1/F2.
		var opts = $parseStartArgs(args);
		var force = opts.force;
		var engine = opts.engine;
		var enginePort = opts.enginePort;
		var passThrough = opts.passThrough;

		// An unknown engine used to fall through to Lucee silently (#3895).
		if (!listFind("lucee,rustcfml", engine)) {
			throw(type = "Wheels.InvalidArguments", message = "Unknown engine '#engine#' for wheels start. Supported: lucee (the default), rustcfml.");
		}

		// One engine per project (#3913): a second engine on another port made
		// the CLI's server detection pick one of them silently.
		$refuseOtherEngine(engine);

		// Port resolution. Two projects whose defaults overlap clash on the
		// SHUTDOWN port, and LuCLI reports that as "port conflicts detected:"
		// followed by an empty list — an error that names nothing. So the
		// shutdown port is always moved to a free one rather than left to
		// collide, whether it came from --port or from lucee.json.
		//
		// The HTTP port is deliberately NOT moved on its own: users expect the
		// port they configured, and silently relocating it would be worse than
		// the warning emitted further down. `--port` used to be parsed and then
		// dropped for Lucee projects — only the RustCFML branch consumed it — so
		// `wheels start --port=8090` silently booted on the lucee.json port.
		if (opts.dryRun) {
			if (engine == "rustcfml") {
				throw(type = "Wheels.InvalidArguments", message = "wheels start --dry-run isn't supported with --engine=rustcfml.");
			}
			// LuCLI's own --dry-run prints the config it would start with and changes nothing, so the
			// port goes to it rather than into lucee.json.
			if (enginePort > 0) {
				arrayAppend(passThrough, "--port=" & enginePort);
			}
			executeCommand("server", $startCommandArgs(passThrough), variables.projectRoot);
			return "";
		}

		// RustCFML backend — separate lifecycle from LuCLI (no JDK/Lucee
		// Express), so it never touches the server registry below.
		if (engine == "rustcfml") {
			var rustSvc = $rustcfmlEngine();
			try {
				$announceRustcfmlDownload(rustSvc);
				var rustState = rustSvc.start(variables.projectRoot, enginePort > 0 ? enginePort : 8513);
			} catch (Wheels.RustCFML.UnsupportedPlatform e) {
				$reportUnsupportedRustPlatform(e);
				// rethrow maps to non-zero exit; return "" would silently succeed.
				rethrow;
			}
			out("RustCFML server started (pid " & rustState.pid & ") at http://127.0.0.1:" & rustState.port, "green");
			out("Log: " & rustState.log, "cyan");
			return "";
		}

		var registry = getService("serverRegistry");
		var serverName = registry.serverNameFor(variables.projectRoot);
		var reg = registry.inspect(serverName, variables.projectRoot);

		if (reg.alive) {
			out("Server '" & serverName & "' is already running.", "yellow");
			out("To restart: wheels stop && wheels start", "cyan");
			return "";
		}

		// Only now that a start will happen: resolving the ports can move the shutdown port and
		// write lucee.json, which a start of a running server must not do (#4411).
		$resolveStartPorts(enginePort);

		// A failed start leaves a registration holding only LuCLI's config file
		// and no project path. That exact shape is a leftover, not another
		// project's server: it falls through to the clean-up below instead of
		// being reported as "registered to a different project: <unknown>".
		// Anything else without a project path (e.g. a stopped server from a
		// plain-LuCLI or pre-4.0 project of the same name) still refuses.
		if (reg.exists && !reg.ours && !$isFailedStartLeftover(serverName, reg) && !force) {
			out("");
			out("Server name '" & serverName & "' is registered to a different project:", "yellow");
			out("  registered: " & (len(reg.registeredPath) ? reg.registeredPath : "<unknown>"), "yellow");
			out("  this dir:   " & variables.projectRoot, "yellow");
			out("");
			out("Options:", "bold");
			out("  - Pass --force to replace the registration:");
			out("      wheels start --force", "cyan");
			out("  - Or give this project a unique 'name' in lucee.json (or, without one,");
			out("    rename the project directory) so it gets a unique server name.");
			throw(type = "Wheels.ServerNameConflict", message = "wheels start: server name '#serverName#' is registered to another project (#reg.registeredPath#). Use --force or a unique name.");
		}

		// Stale-but-ours, or --force was passed: wipe the dead registration so
		// LuCLI's `server start` doesn't trip its "already exists" prompt.
		if (reg.exists) {
			registry.clean(serverName);
		}

		// Defense in depth for the IPv4-blind port check. LuCLI's own
		// LuceeServerConfig.isPortAvailable() probes with a wildcard ServerSocket
		// that binds IPv6 on a dual-stack JVM, so it never sees a port held by an
		// IPv4-only listener (python http.server, Django runserver on 8000,
		// 127.0.0.1-bound databases) and `wheels start` would boot on top of it.
		// That is fixed upstream, but older LuCLI binaries still ship the bug, so
		// when lucee.json pins a port we connect-probe it (both address families)
		// and refuse before delegating. We only reach here when our own server is
		// NOT already running (the reg.alive early-return above), so an in-use
		// pinned port is a genuine foreign collision.
		var pinnedPort = $readPinnedPort(variables.projectRoot);
		if (pinnedPort > 0 && getService("portProbe").portInUse(pinnedPort)) {
			$refuseTakenHttpPort(pinnedPort);
		}

		out("Starting Wheels server...", "cyan");

		// Stage required JDBC drivers into the Lucee Express lib/ext/ before
		// LuCLI provisions/boots Lucee. Without this, fresh `wheels new` apps
		// with the SQLite-by-default datasource hit a class-load failure on
		// the first request because the Lucee Express distribution doesn't
		// ship the SQLite driver and not every install path (chocolatey,
		// dev checkout, manual) drops the JAR via a wrapper script. See
		// GH #2326 (F8). Pre-stage (this call) covers the first-start case
		// where the express dir already exists; post-stage (after server
		// start, below) covers the case where express was extracted by this
		// very LuCLI invocation.
		$ensureWheelsBundles();

		// Drop a working rewrite.config at the project root if the project
		// doesn't already ship one. LuCLI's bundled default uses a narrow
		// allow-list and negated RewriteCond chains that 404 static assets
		// for 3.x-conventional dirs (/miscellaneous/, /javascripts/, etc.);
		// providing a project override sidesteps it. New apps get this file
		// via `wheels new`; this catches 3.x → 4.0 upgrade paths. See GH #2626.
		$ensureProjectRewriteConfig();

		// Delegate to LuCLI's server start command. Forward only args we
		// haven't consumed ourselves (--force is wheels-side, not LuCLI-side).
		var cmdArgs = $startCommandArgs(passThrough);

		try {
			executeCommand("server", cmdArgs, variables.projectRoot);
		} catch (any startErr) {
			// A failed LuCLI server start can leave a half-written
			// registration in ~/.wheels/servers/<name>; the next start then
			// refuses with "registered to a different project" and needs a
			// manual --force. Wipe the dead registration so a retry starts
			// clean.
			try {
				registry.clean(serverName);
			} catch (any cleanupErr) {}
			rethrow;
		}

		// Post-stage. If the express dir didn't exist at pre-stage time
		// (very first LuCLI run on a fresh VM), the start command above just
		// extracted it. Seed the JAR now so the *next* `wheels start` works
		// zero-config without the user knowing the difference.
		$ensureWheelsBundles();

		$issueStartToken(registry);

		return "";
	}

	/**
	 * Give the server just started a fresh per-start token (#3769), so later
	 * commands can prove each connection with the token challenge. Written
	 * after LuCLI's `server start` returns: LuCLI treats a registration
	 * directory it did not create as another project's. Best effort: without
	 * a token the CLI verifies the server through the OS, as before.
	 */
	private void function $issueStartToken(required any registry) {
		try {
			var name = arguments.registry.tokenRegistrationFor(variables.projectRoot);
			if (len(name)) {
				arguments.registry.writeStartToken(name);
			}
		} catch (any e) {}
	}

	/**
	 * Parse `wheels stop` arguments: `--name=<server>`, `--config=<lucee*.json>`
	 * and `--all`, which forward to LuCLI's `server stop` (#3680). stop() used
	 * to declare nothing and run a bare `server stop`, so a project with two
	 * registered servers could not be stopped through `wheels stop` at all.
	 *
	 * LuCLI delivers the space form `--name wsapp` as a bare flag (name=true)
	 * plus a positional (arg2=wsapp). stop() takes no positionals of its own,
	 * so when exactly one value option is bare and exactly one positional was
	 * given, bind them; anything more ambiguous errors and asks for `=`.
	 */
	private struct function $parseStopArgs(required struct coll) {
		var coll = duplicate(arguments.coll);
		var positionalKeys = [];
		for (var key in coll) {
			if (reFindNoCase("^arg\d+$", key)) {
				arrayAppend(positionalKeys, key);
			}
		}
		var bareOptions = [];
		for (var opt in ["name", "config"]) {
			if (
				structKeyExists(coll, opt)
				&& isSimpleValue(coll[opt])
				&& compareNoCase(trim(toString(coll[opt])), "true") == 0
			) {
				arrayAppend(bareOptions, opt);
			}
		}
		if (arrayLen(bareOptions) == 1 && arrayLen(positionalKeys) == 1) {
			coll[bareOptions[1]] = coll[positionalKeys[1]];
			structDelete(coll, positionalKeys[1]);
			positionalKeys = [];
		}
		if (arrayLen(positionalKeys)) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "wheels stop takes no positional arguments (got '#coll[positionalKeys[1]]#'). Use --name=<server-name>, --config=<file> or --all."
			);
		}
		var parsed = new services.ArgSpec()
			.option(name = "name", default = "", description = "Name of the server instance to stop")
			.option(name = "config", default = "", description = "lucee*.json file to resolve the server name from")
			.flag(name = "all", default = false, description = "Stop every running server on the machine")
			// LuCLI normally answers `--help` itself; if it ever reaches the
			// module, print usage rather than reject it (or stop anything).
			.accept("help")
			.parse(coll);
		return {
			name = trim(parsed.name),
			config = trim(parsed.config),
			all = parsed.all,
			help = structKeyExists(coll, "help") && isSimpleValue(coll.help) && compareNoCase(toString(coll.help), "true") == 0
		};
	}

	/**
	 * hint: Stop the running Wheels development server (--name=<server>, --config=<file>, --all)
	 */
	public string function stop() {
		var opts = $parseStopArgs(structuredArgs(arguments));
		if (opts.help) {
			out("Usage: wheels stop [--name=<server-name>] [--config=<lucee*.json>] [--all]");
			return "";
		}

		// An explicit target (#3680) goes straight to LuCLI's `server stop`:
		// the cwd-based discovery below cannot pick between several servers
		// registered to one directory, and a named/config/all stop never
		// creates the cwd-basename phantom registration it guards against.
		if (opts.all || len(opts.name) || len(opts.config)) {
			var stopArgs = ["stop"];
			if (len(opts.name)) {
				arrayAppend(stopArgs, "--name=" & opts.name);
			}
			if (len(opts.config)) {
				arrayAppend(stopArgs, "--config=" & opts.config);
			}
			if (opts.all) {
				arrayAppend(stopArgs, "--all");
			}
			out("Stopping Wheels server...", "cyan");
			executeCommand("server", stopArgs, variables.projectRoot);
			var registry = getService("serverRegistry");
			if (opts.all) {
				registry.deleteAllStartTokens();
			}
			if (len(opts.name)) {
				registry.deleteStartToken(opts.name);
			}
			if (len(opts.config)) {
				registry.deleteStartToken(registry.serverNameInConfig(opts.config, variables.projectRoot));
			}
			return "";
		}

		// RustCFML backend — if a recorded RustCFML server is alive, stop it,
		// then go on to the project's Lucee server: `wheels stop` stops
		// whatever runs for the project, whichever engine started it (#3913).
		var rustSvc = $rustcfmlEngine();
		var rustStatus = rustSvc.status(variables.projectRoot);
		var rustStopped = false;
		if (rustStatus.running) {
			rustSvc.stop(variables.projectRoot);
			out("RustCFML server stopped.", "cyan");
			rustStopped = true;
		} else if ((rustStatus.staleReason ?: "") == "pid-not-server") {
			out(rustStatus.message, "yellow");
		}

		if (!rustStopped) out("Stopping Wheels server...", "cyan");

		// If LuCLI's stop won't find a registered server for this directory
		// (cwd doesn't match any `.project-path`), enumerate the user's
		// running servers and offer specific stop commands. Without this,
		// `wheels stop` is silently a no-op when run from a parent dir, an
		// unrelated dir, or after the project was moved/deleted — leaving
		// orphan Java processes the user has to chase with `lsof`+`kill`.
		// See GH #2316.
		// Prefer the project's RUNNING registration: after a lucee.json `name`
		// change the server can still run under its old name, and the first
		// .project-path match may be a stale registration (#3994).
		var registry = getService("serverRegistry");
		var liveName = registry.aliveRegistrationFor(variables.projectRoot);
		var match = len(liveName) ? liveName : $findServerForProject(variables.projectRoot);
		// Only RustCFML was running: it is stopped, and there is nothing to report.
		if (!len(match) && rustStopped) return "";
		if (!len(match)) {
			var orphans = $listRunningWheelsServers();
			if (arrayLen(orphans)) {
				out("");
				out("No registered server matches this directory.", "yellow");
				out("Running Wheels servers:", "yellow");
				for (var s in orphans) {
					out("  - " & s.name & " (port " & s.port & ", project " & s.projectPath & ")");
				}
				out("");
				out("To stop a specific server: wheels stop --name=<name>", "cyan");
				out("To list all servers:      wheels server list", "cyan");
				return "";
			}

			// Final fallback: scan live JVMs for processes whose catalina.base
			// points into this user's LuCLI servers tree but whose registration
			// was wiped (`rm -rf ~/.wheels/servers/<name>` is the user's only
			// recovery from the F1/F2 stale-server prompt; it leaves the
			// process orphaned). Without this scan, `wheels stop` falsely
			// claims "no server is running" while the port is still held.
			// Onboarding F3.
			var stranded = $findStrandedLuceeProcesses();
			if (arrayLen(stranded)) {
				out("");
				out("Found Lucee processes from prior sessions (LuCLI registration is gone):", "yellow");
				var pids = [];
				for (var p in stranded) {
					out("  - PID " & p.pid & " (was server '" & p.serverName & "')");
					arrayAppend(pids, p.pid);
				}
				out("");
				out("To stop them: kill " & arrayToList(pids, " "), "cyan");
				return "";
			}

			// No registered server AND no others running. Don't fall through
			// to LuCLI's `server stop` — it would create a phantom server
			// registration named after the cwd basename. Onboarding finding F6.
			out("");
			out("No Wheels server is registered for this directory, and none are running elsewhere.", "yellow");
			if (!$isWheelsProjectDir(variables.projectRoot)) {
				out("Tip: run this from inside your Wheels project directory.", "cyan");
			}
			return "";
		}

		if (rustStopped) out("Stopping Wheels server...", "cyan");
		// A bare `server stop` resolves the name in the current lucee.json, so
		// a live server under another registration name is named explicitly.
		var stopArgs = ["stop"];
		if (len(liveName) && liveName != registry.serverNameFor(variables.projectRoot)) {
			arrayAppend(stopArgs, "--name=" & liveName);
		}
		executeCommand("server", stopArgs, variables.projectRoot);
		registry.deleteStartToken(match);
		return "";
	}

	// ─────────────────────────────────────────────────
	//  engines — manage the dev-server engine backend
	// ─────────────────────────────────────────────────

	// `wheels engines rustcfml install|start|stop|status` — the RustCFML
	// (JVM-free CFML) engine backend. Deliberately separate from
	// `start`/`stop` (Lucee via LuCLI) so the two lifecycles never share a
	// registry. Hidden from MCP like the other stateful server commands.
	// Kept out of the docblock below: `wheels engines --help` prints it.
	/**
	 * hint: `wheels engines rustcfml install|start|stop|status` — manage the RustCFML (JVM-free CFML) engine
	 */
	public string function engines() {
		var spec = new services.ArgSpec();
		// `--port 8931` (space form), as `wheels start` accepts (#3895).
		var coll = spec.bindSpaceFormValue(structuredArgs(arguments), "port");
		var opts = spec
			.positional(name = "engine", default = "", description = "Engine name: rustcfml")
			.positional(name = "action", default = "", description = "Action: install, start, stop, status")
			.option(name = "port", default = "8513", description = "Port for `start` (default 8513)")
			.parse(coll);

		var engine = lCase(trim(opts.engine));
		var action = lCase(trim(opts.action));

		if (!len(engine)) {
			out("Usage: wheels engines rustcfml install|start|stop|status [--port N]", "cyan");
			return "";
		}
		if (engine != "rustcfml") {
			out("Usage: wheels engines rustcfml install|start|stop|status [--port N]", "cyan");
			throw(type = "Wheels.InvalidArguments", message = "Unknown engine '#opts.engine#'. Supported: rustcfml");
		}

		var svc = $rustcfmlEngine();
		switch (action) {
			case "install":
				out("Installing RustCFML...", "cyan");
				try {
					$announceRustcfmlDownload(svc);
					out("Installed: " & svc.install(), "green");
				} catch (Wheels.RustCFML.UnsupportedPlatform e) {
					$reportUnsupportedRustPlatform(e);
					rethrow;
				}
				break;
			case "start":
				$refuseOtherEngine("rustcfml");
				try {
					$announceRustcfmlDownload(svc);
					var st = svc.start(variables.projectRoot, val(opts.port));
				} catch (Wheels.RustCFML.UnsupportedPlatform e) {
					$reportUnsupportedRustPlatform(e);
					rethrow;
				}
				out("RustCFML server started (pid " & st.pid & ") at http://127.0.0.1:" & st.port, "green");
				out("Log: " & st.log, "cyan");
				break;
			case "stop":
				var before = svc.status(variables.projectRoot);
				if ((before.staleReason ?: "") == "pid-not-server") {
					out(before.message, "yellow");
					break;
				}
				out(svc.stop(variables.projectRoot)
					? "RustCFML server stopped."
					: "No RustCFML server running for this project.", "cyan");
				break;
			case "status":
				var status = svc.status(variables.projectRoot);
				if (status.running) {
					out("RustCFML running (pid " & status.pid & ") at http://127.0.0.1:" & status.port, "green");
				} else if ((status.staleReason ?: "") == "pid-not-server") {
					out(status.message, "yellow");
				} else {
					out("No RustCFML server running for this project.", "yellow");
				}
				break;
			case "":
				out("Usage: wheels engines rustcfml install|start|stop|status [--port N]", "cyan");
				break;
			default:
				out("Usage: wheels engines rustcfml install|start|stop|status [--port N]", "cyan");
				throw(type = "Wheels.InvalidArguments", message = "Unknown action '#opts.action#' for wheels engines rustcfml. Try: install, start, stop, status");
		}
		return "";
	}

	/**
	 * The value after a bare `--<name>` in start()'s argv. Refuses a missing
	 * value or another flag, which the loop used to take as the value (so
	 * `--port --engine` booted Lucee on the default port).
	 */
	private string function $startFlagValue(required array args, required numeric i, required string name) {
		if (arguments.i >= arrayLen(arguments.args) || left(arguments.args[arguments.i + 1], 2) == "--") {
			throw(type = "Wheels.InvalidArguments", message = "--#arguments.name# needs a value, e.g. --#arguments.name#=<value>.");
		}
		return arguments.args[arguments.i + 1];
	}

	/**
	 * The pinned RustCFML binary is a ~57 MB download on first use. It used to
	 * happen silently inside `wheels start`; announce it and how long it took.
	 * The download itself runs in a child process whose output is not shown,
	 * so this prints before and after rather than a live progress bar.
	 */
	private void function $announceRustcfmlDownload(required any svc) {
		if (arguments.svc.isInstalled()) {
			return;
		}
		out("Downloading RustCFML #arguments.svc.getEngineVersion()# (about 57 MB, first run only)...", "cyan");
		var began = getTickCount();
		arguments.svc.install();
		out("  Downloaded and verified in #numberFormat((getTickCount() - began) / 1000, '0.0')#s.", "cyan");
	}

	// ─────────────────────────────────────────────────
	//  new — Scaffold a new Wheels project
	// ─────────────────────────────────────────────────

	/**
	 * The arguments `wheels new` accepts. Also what `wheels new --help` lists.
	 */
	private any function newArgSpec() {
		return new services.ArgSpec()
			.positional(name = "appName", description = "Name of the application and of the directory it's created in")
			.option(name = "port", default = 8080, type = "numeric", description = "Server port (default: 8080, or the first port above it that is free and no other project pins)")
			.option(name = "datasource", default = "", description = "Datasource name (default: the app name, lowercased)")
			.option(name = "reload-password", default = "", description = "Reload password (default: random)")
			.flag(name = "setup-h2", default = false, description = "Use the H2 embedded database instead of SQLite")
			.flag(name = "sqlite", default = true, description = "Set up the zero-config SQLite database")
			.flag(name = "open-browser", default = true, description = "Open the browser when the server starts")
			.flag(name = "agents", default = true, description = "Write .mcp.json and .opencode.json so AI assistants find the Wheels MCP server; skip with --no-agents");
	}

	/**
	 * Parse `wheels new` arguments from LuCLI's structured argCollection.
	 *
	 * `--no-sqlite` arrives as `sqlite=false`; the command's `noSQLite` flag is
	 * its inverse ("skip the default SQLite setup"). `--no-open-browser` arrives
	 * as `open-browser=false`. Returns the resolved options plus `isEmpty` so
	 * the command can distinguish "no args → show usage" from "args but no app
	 * name → error" (GH #2214).
	 */
	private struct function parseNewArgs(required struct coll) {
		var parsed = newArgSpec().parse(arguments.coll);

		return {
			appName = parsed.appName,
			port = parsed.port,
			datasource = parsed.datasource,
			reloadPassword = parsed["reload-password"],
			setupH2 = parsed["setup-h2"],
			noSQLite = !parsed.sqlite,
			openBrowser = parsed["open-browser"],
			agents = parsed.agents,
			isEmpty = structIsEmpty(arguments.coll)
		};
	}

	/**
	 * hint: Scaffold a new Wheels project directory
	 */
	public string function new() {
		var newColl = structuredArgs(arguments);
		var opts = parseNewArgs(newColl);
		// --offline is a documented global flag: new() skips its update check.
		// It was accepted but never consumed here, so only WHEELS_OFFLINE worked.
		$consumeOfflineFlag(
			structKeyExists(newColl, "offline") && compareNoCase(toString(newColl.offline), "true") == 0 ? ["--offline"] : []
		);

		if (opts.isEmpty) {
			// The same text as `wheels new --help`, so the two can't drift.
			out($commandHelp("new"));
			return "";
		}

		var appName = opts.appName;
		// The app name becomes a directory and is written into config/app.cfm
		// (this.name) and the datasource name: letters, digits, underscores and
		// hyphens only, starting with a letter.
		var appNames = new services.GeneratorPaths();
		if (!appNames.isToken(appName) || !reFind("[A-Za-z]", left(appName, 1))) {
			throw(
				type = "Wheels.Generate.InvalidName",
				message = "Invalid app name '#appName#': use letters, digits, underscores and hyphens, starting with a letter."
			);
		}
		var options = {
			// 0 = not given: scaffoldNewApp() picks a free, unpinned port.
			port: structKeyExists(newColl, "port") ? opts.port : 0,
			datasource: opts.datasource,
			reloadPassword: opts.reloadPassword,
			setupH2: opts.setupH2,
			noSQLite: opts.noSQLite,
			openBrowser: opts.openBrowser,
			agents: opts.agents
		};

		if (!len(appName)) {
			out("Error: app name is required.", "red");
			out("Usage: wheels new <appname>");
			// Args were supplied (the empty branch above already returned usage
			// help) but none parsed as an app name — e.g. `wheels new
			// --port=3000`. Throw so LuCLI surfaces a non-zero exit (GH #2214).
			throw(
				type="Wheels.InvalidArguments",
				message="wheels new: app name argument is required"
			);
		}

		// Default datasource to app name, generate random reload password
		if (!len(options.datasource)) options.datasource = lCase(appName);
		if (!len(options.reloadPassword)) options.reloadPassword = generateRandomPassword();

		return scaffoldNewApp(appName, options);
	}

	// ─────────────────────────────────────────────────
	//  create — Create application components
	// ─────────────────────────────────────────────────

	/**
	 * hint: Create application components (wheels create app <name> [options])
	 */
	public string function create() {
		var createArgs = $createArgs(structuredArgs(arguments));
		var type = createArgs.type;
		var remaining = createArgs.remaining;

		if (!len(type)) {
			out("Usage: wheels create <type> <name> [options]", "yellow");
			out("");
			out("Types:", "bold");
			out("  app    Create a new Wheels application");
			out("");
			out("Examples:", "bold");
			out("  wheels create app myapp");
			out("  wheels create app myapp --port=3000 --setup-h2");
			$refuse("wheels create: missing required arguments. Usage: wheels create <type> <name> [options]");
		}

		switch (type) {
			case "app":
				$refuseAppCreationOverMcp("wheels create app");
				__arguments = remaining;
				return new();
			default:
				out("Unknown create type: #type#", "red");
				out("Run 'wheels create' for available types.");
				throw(type = "Wheels.InvalidArguments", message = "Unknown create type: #type#");
		}
	}

	// ─────────────────────────────────────────────────
	//  routes — List application routes
	// ─────────────────────────────────────────────────

	private any function routesArgSpec() {
		return new services.ArgSpec()
			.option(name = "filter", default = "", description = "Show only routes whose name, pattern or controller##action contains this text (case-insensitive)")
			.option(name = "format", default = "text", choices = "text,json", description = "Output format: text (aligned table) or json");
	}

	/**
	 * hint: List all configured routes with method, path, and controller action
	 */
	public string function routes() {
		// Both flags were advertised in the wrapper's help for as long as the
		// command has existed, and neither was ever read — the command fetched
		// every route and printed the table unconditionally. Found while
		// rehearsing `wheels routes --filter=posts` as a before/after for the
		// scaffold beat: it returned all 57 routes, which on stage reads as a
		// bug in front of the audience.
		var opts = routesArgSpec().parse(structuredArgs(arguments));
		var serverPort = $requireRunningServer();

		try {
			// /wheels/cli?command=routes returns the actual application route
			// table as JSON. (The previous endpoint, /wheels/ai?context=routing,
			// returns AI-documentation about routing patterns — not what users
			// asking "what routes does my app have?" expect to see.)
			var routesUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=routes&format=json";
			var httpResult = makeHttpRequest(routesUrl);

			var result = "";
			try {
				result = deserializeJSON(httpResult);
			} catch (any jsonErr) {
				out("Failed to parse routes response", "red");
				verbose(httpResult);
				throw(type = "Wheels.RoutesFailed", message = "Failed to parse routes response");
			}

			if (!structKeyExists(result, "success") || !result.success) {
				out("Failed to fetch routes: #result.message ?: 'unknown error'#", "red");
				throw(type = "Wheels.RoutesFailed", message = "Failed to fetch routes: #result.message ?: 'unknown error'#");
			}

			var routes = structKeyExists(result, "routes") ? result.routes : [];
			if (len(opts.filter)) {
				routes = $filterRoutes(routes, opts.filter);
			}

			if (lCase(opts.format) == "json") {
				// Machine-readable: the filtered array and nothing else on stdout.
				// Rebuild each route with quoted lower-case keys — a CFML struct
				// serializes its keys UPPER-CASE, and `jq .pattern` on {"PATTERN":..}
				// silently yields null. Field set matches the text table.
				var shaped = [];
				for (var route in routes) {
					arrayAppend(shaped, {
						"methods":    route.methods ?: "",
						"pattern":    route.pattern ?: "",
						"controller": route.controller ?: "",
						"action":     route.action ?: "",
						"name":       route.name ?: ""
					});
				}
				out(serializeJSON(shaped), "");
				return "";
			}

			if (!arrayLen(routes)) {
				out(len(opts.filter) ? "No routes match '#opts.filter#'." : "No routes configured.", "yellow");
				return "";
			}

			$printRoutesTable(routes);
		} catch (any e) {
			// Inner Wheels.RoutesFailed paths already printed a diagnostic; only HTTP/unexpected errors need one here.
			if (e.type != "Wheels.RoutesFailed") {
				out("Failed to fetch routes: #e.message#", "red");
			}
			rethrow;
		}
		return "";
	}

	/**
	 * Keep routes whose name, pattern, or controller##action contains the
	 * filter text — the three fields the help text names. Case-insensitive
	 * substring, not a regex: a presenter typing `--filter=posts` should not
	 * have to think about escaping, and `[key]` in a pattern must be literal.
	 */
	private array function $filterRoutes(required array routes, required string filter) {
		var needle = lCase(arguments.filter);
		var kept = [];
		for (var route in arguments.routes) {
			var haystack = lCase(
				(route.name ?: "") & " "
				& (route.pattern ?: "") & " "
				& (route.controller ?: "") & "##" & (route.action ?: "")
			);
			if (find(needle, haystack)) {
				arrayAppend(kept, route);
			}
		}
		return kept;
	}

	/**
	 * Print the aligned route table. Patterns are normalised so the leading
	 * "/" is shown exactly once (the framework stores them with it already,
	 * but this defensively handles the case where it isn't).
	 */
	private void function $printRoutesTable(required array routes) {
		var formatPattern = function(p) {
			p = p ?: "";
			return left(p, 1) == "/" ? p : "/" & p;
		};

		// Compute column widths from the data so the table aligns cleanly.
		var maxMethod  = len("METHOD");
		var maxPattern = len("PATTERN");
		var maxAction  = len("CONTROLLER##ACTION");
		for (var route in arguments.routes) {
			var methodWidth  = len(uCase(route.methods ?: ""));
			var patternWidth = len(formatPattern(route.pattern));
			var actionWidth  = len((route.controller ?: "") & "##" & (route.action ?: ""));
			if (methodWidth  > maxMethod)  maxMethod  = methodWidth;
			if (patternWidth > maxPattern) maxPattern = patternWidth;
			if (actionWidth  > maxAction)  maxAction  = actionWidth;
		}

		out(lJustify("METHOD", maxMethod) & "  " & lJustify("PATTERN", maxPattern) & "  " & "CONTROLLER##ACTION", "bold");
		out(repeatString("-", maxMethod + maxPattern + maxAction + 4));

		for (var route in arguments.routes) {
			var line = lJustify(uCase(route.methods ?: ""), maxMethod)
				& "  " & lJustify(formatPattern(route.pattern), maxPattern)
				& "  " & (route.controller ?: "") & "##" & (route.action ?: "");
			if (structKeyExists(route, "name") && len(route.name)) {
				line &= "  (" & route.name & ")";
			}
			out(line);
		}

		out("");
		out("#arrayLen(arguments.routes)# route(s)", "cyan");
	}

	// ─────────────────────────────────────────────────
	//  info — Show environment info
	// ─────────────────────────────────────────────────

	/**
	 * hint: Show framework version, environment, and configuration
	 */
	public string function info() {
		// Takes no arguments; enforce the schema's additionalProperties:false (#2963).
		new services.ArgSpec().parse(structuredArgs(arguments));
		out("Wheels CLI v#$displayVersion()#", "bold");
		out("");

		if (len(variables.projectRoot) && directoryExists(variables.projectRoot & "/vendor/wheels")) {
			out("Project:  #variables.projectRoot#");

			// Detect the framework version from its authoritative manifest,
			// vendor/wheels/wheels.json. The historical
			// events/onapplicationstart/settings.cfm path stopped carrying the
			// version, so this line silently never rendered. We read the project's
			// manifest by absolute path (no `wheels` mapping needed) and apply the
			// same structural placeholder check as wheels.BuildInfo: an unstamped
			// dev checkout (`@build.version@`) reports as 0.0.0-dev rather than
			// leaking the raw build token.
			var versionFile = variables.projectRoot & "/vendor/wheels/wheels.json";
			if (fileExists(versionFile)) {
				try {
					var manifest = deserializeJSON(fileRead(versionFile));
					if (isStruct(manifest) && structKeyExists(manifest, "version") && len(manifest.version)) {
						var fwVersion = manifest.version;
						if (left(fwVersion, 7) == "@build." && right(fwVersion, 1) == "@") {
							fwVersion = "0.0.0-dev";
						}
						out("Wheels:   v#fwVersion#");
					}
				} catch (any e) { /* skip */ }
			}

			// CFML engine: the one serving this project. It was always reported
			// as Lucee, even while RustCFML served (#3895).
			var engineLine = "Lucee (LuCLI module)";
			try {
				var rustSvc = $rustcfmlEngine();
				var rustStatus = rustSvc.status(variables.projectRoot);
				if (rustStatus.running ?: false) {
					engineLine = "RustCFML #rustSvc.getEngineVersion()# (running at http://127.0.0.1:#rustStatus.port#)";
				}
			} catch (any e) {
				// No RustCFML state to read; Lucee is the default.
			}
			out("Engine:   #engineLine#");

			// Datasource. Strip CFML/cfscript comments first so commented-out
			// `set(...)` calls don't get parsed as live config, and use a
			// word-boundary on the property name so `coreTestDataSourceName`
			// is not picked up as if it were `dataSourceName`.
			var settingsFile = variables.projectRoot & "/config/settings.cfm";
			if (fileExists(settingsFile)) {
				try {
					var sContent = stripCfmlComments(fileRead(settingsFile));
					var dsName = $settingsDataSourceName(sContent);
					if (len(dsName)) {
						out("Database: #dsName#");
					}
				} catch (any e) { /* skip */ }
			}

			// Environment file
			var envFile = variables.projectRoot & "/.env";
			if (fileExists(envFile)) {
				out("Env file: .env found", "green");
			}

			// lucee.json
			var luceeJson = variables.projectRoot & "/lucee.json";
			if (fileExists(luceeJson)) {
				out("Config:   lucee.json found", "green");
			}

			// Count routes
			var routesFile = variables.projectRoot & "/config/routes.cfm";
			if (fileExists(routesFile)) {
				// Strip comments first so a commented-out .resources(...) isn't
				// counted (anti-pattern #14 — commented code must not satisfy
				// substring scans). Mirrors the datasource block above.
				var routeContent = stripCfmlComments(fileRead(routesFile));
				var resourceCount = 0;
				var pos = 1;
				while (pos > 0) {
					pos = findNoCase(".resources(", routeContent, pos);
					if (pos > 0) { resourceCount++; pos++; }
				}
				if (resourceCount > 0) {
					out("Routes:   #resourceCount# resource route(s)");
				}
			}

			// Count models. Exclude the framework's parent `Model.cfc` — it
			// extends `wheels.Model` and is not an application/domain model.
			var modelsDir = variables.projectRoot & "/app/models";
			if (directoryExists(modelsDir)) {
				var modelFiles = directoryList(modelsDir, false, "name", "*.cfc");
				var modelCount = 0;
				for (var modelFile in modelFiles) {
					if (modelFile == "Model.cfc") {
						continue;
					}
					modelCount++;
				}
				if (modelCount > 0) {
					out("Models:   #modelCount# model(s)");
				}
			}

			// Server status
			var serverPort = detectServerPort();
			if (serverPort) {
				out("Server:   running on port #serverPort#", "green");
			} else {
				out("Server:   not running", "yellow");
			}
		} else {
			out("Not in a Wheels project directory.", "yellow");
		}
		return "";
	}

	// ─────────────────────────────────────────────────
	//  mcp — MCP server instructions
	// ─────────────────────────────────────────────────

	// `map setup` shipped in snapshot 2499 before we learned that the literal
	// token `mcp` is intercepted by the runtime in any argv position. Kept as a
	// thin forwarder so that spelling keeps working.
	// Kept out of the docblock below: `wheels map --help` prints it.
	/**
	 * hint: Deprecated spelling — `wheels map setup` forwards to `setup agents`
	 */
	public string function map() {
		var args = new services.ArgSpec().toArgv(structuredArgs(arguments));
		if (!arrayLen(args) || lCase(args[1]) == "setup") {
			return $setupMcp(args);
		}
		return setup();
	}

	// `setup agents`, and the target is deliberately NOT spelled `mcp`: LuCLI
	// intercepts that literal token in ANY argument position — not just
	// argv[1] — so `wheels setup mcp` (and even `wheels info mcp`) is routed to
	// the runtime's module runner and answers "mcp: missing module name".
	// `ai` is reserved the same way. Verified live, both. `setup` and
	// `configure` are free top-level verbs (`init` is not — BaseModule has it).
	// Kept out of the docblock below: `wheels setup --help` prints its hint.
	/**
	 * hint: `wheels setup agents` — write .mcp.json and .opencode.json for AI assistants
	 */
	public string function setup() {
		var args = new services.ArgSpec().toArgv(structuredArgs(arguments));
		var subcommand = arrayLen(args) ? lCase(args[1]) : "";

		switch (subcommand) {
			// NOT "mcp": LuCLI intercepts that literal token in ANY argument
			// position, not just argv[1] — `wheels setup mcp` and even
			// `wheels info mcp` are routed to the runtime's module runner
			// ("mcp: missing module name"). `ai` is reserved the same way.
			// Verified live. See $setupMcp() for the full constraint.
			case "agents":
				return $setupMcp(args);
			case "":
				break;
			default:
				out("Unknown setup target: #args[1]#", "red");
				out("Usage: wheels setup [agents]");
				out("  wheels setup            Show what can be set up");
				out("  wheels setup agents     Write .mcp.json and .opencode.json here");
				return "";
		}

		out("MCP is built into the Wheels CLI. Run:", "bold");
		out("  wheels mcp wheels");
		out("");
		out("Set it up:", "bold");
		out("  wheels setup agents       Write .mcp.json and .opencode.json here");
		out('  (or add by hand: {"mcpServers":{"wheels":{"command":"wheels","args":["mcp","wheels"]}}})');
		out("");
		out("For OpenCode, Cursor, and other AI IDEs, see:");
		out("  " & new services.GuidesLink().link("command-line-tools/mcp-integration", $docsFrameworkVersion()));
		out("");
		out("All public commands in this module are auto-discovered as MCP tools.");
		out("Tool names match the command names: generate, migrate, etc. (unprefixed");
		out("in tools/list — the server entry in .mcp.json namespaces them per client).");
		out("Stateful/interactive commands (start, stop, new, console, ...) are hidden");
		out("from MCP tools/list via mcpHiddenTools() — they remain CLI-only.");
		return "";
	}

	/**
	 * `wheels setup agents` — write the AI-client configs in the project root.
	 *
	 * Merges rather than overwrites: a project's .mcp.json usually lists other
	 * servers too (a browser MCP, a database MCP), and clobbering those to add
	 * one entry would be a hostile default. The `wheels` entry is added or
	 * corrected, everything else is left byte-for-byte as the user wrote it.
	 *
	 * Fails closed on malformed JSON instead of rewriting it. A .mcp.json that
	 * doesn't parse is either hand-edited mid-flight or has a syntax error the
	 * user needs to see; silently replacing it would discard whatever they were
	 * writing and hide the mistake.
	 */
	private string function $setupMcp(required array args) {
		var force = false;
		for (var a in arguments.args) {
			if (a == "--force") force = true;
		}

		// Outside a Wheels project, `setup agents` has nothing to write .mcp.json beside. It used to
		// print a note and return "" — exit 0, so a scripted `wheels setup agents` in the wrong directory
		// looked like it succeeded (#4409). Guard with the shared project check (same throw/type/guidance
		// as `wheels generate` and `wheels destroy`) so it exits non-zero.
		$requireWheelsProject("wheels setup agents");

		var changed = $writeAgentConfigs(variables.projectRoot, force);

		var wrote = [];
		for (var c in changed) {
			if (len(c.verb)) arrayAppend(wrote, c);
		}

		if (!arrayLen(wrote) && !force) {
			out("Already configured — both client configs list the wheels server.", "green");
			for (var c in changed) {
				out("  #c.path#");
			}
			return "";
		}

		for (var c in changed) {
			if (len(c.verb)) {
				out("#c.verb# #c.file#", "green");
			} else {
				out("Already configured: #c.file#", "");
			}
			out("  #c.path#");
			if (c.others > 0) {
				out("  #c.others# other server(s) preserved.", "");
			}
		}
		out("");
		out("Next:", "bold");
		out("  Restart your AI assistant so it picks up the new server,");
		out("  then ask it to run `wheels routes` to confirm the connection.");
		return "";
	}

	/**
	 * Write the wheels entry into `.mcp.json` and `.opencode.json` under `root`,
	 * merging into whatever else those files list. Returns one {file, path, verb,
	 * others} per file; `verb` is "" when the file already had the right entry.
	 * Prints nothing, so `setup agents` and `wheels new` each report it their own
	 * way. Public for specs ($-prefixed, so hidden from MCP).
	 */
	public array function $writeAgentConfigs(required string root, boolean force = false) {
		// Two clients, two shapes. Claude Code reads `.mcp.json` (mcpServers +
		// separate command/args); OpenCode reads `.opencode.json` (an `mcp` key,
		// `type: "local"`, and command+args as ONE array). Both are written —
		// that is what the wrapper's own `wheels mcp` help has always promised.
		var targets = [
			{
				file: ".mcp.json",
				label: "Claude Code",
				rootKey: "mcpServers",
				entry: {command: "wheels", args: ["mcp", "wheels"]},
				schema: ""
			},
			{
				file: ".opencode.json",
				label: "OpenCode",
				rootKey: "mcp",
				entry: {type: "local", command: ["wheels", "mcp", "wheels"], enabled: true},
				schema: "https://opencode.ai/config.json"
			}
		];

		// Load and validate everything BEFORE writing anything: a bad
		// .opencode.json must not leave a half-applied setup with .mcp.json
		// already rewritten.
		var loaded = [];
		for (var t in targets) {
			arrayAppend(loaded, $loadMcpConfig(arguments.root & "/" & t.file, t));
		}

		var changed = [];
		for (var i = 1; i <= arrayLen(targets); i++) {
			var t = targets[i];
			var state = loaded[i];
			var config = state.config;
			if (!structKeyExists(config, t.rootKey) || !IsStruct(config[t.rootKey])) {
				config[t.rootKey] = {};
			}
			if (len(t.schema) && !structKeyExists(config, "$schema")) {
				config["$schema"] = t.schema;
			}
			var existing = config[t.rootKey].wheels ?: {};
			var correct = $mcpEntryMatches(existing, t.entry);
			if (!correct || arguments.force) {
				config[t.rootKey].wheels = t.entry;
				fileWrite(state.path, serializeJSON(config));
				arrayAppend(changed, {
					file: t.file,
					path: state.path,
					verb: !state.existed ? "Created" : (correct ? "Rewrote" : (structCount(existing) ? "Updated" : "Added")),
					others: structCount(config[t.rootKey]) - 1
				});
			} else {
				arrayAppend(changed, {file: t.file, path: state.path, verb: "", others: structCount(config[t.rootKey]) - 1});
			}
		}

		return changed;
	}

	/**
	 * `wheels new`'s AI-assistant configs: the files `setup agents` writes, in the
	 * new app's root. Never fails the scaffold, since the app works without them:
	 * returns a warning to print instead, or "" when they were written.
	 */
	private string function $writeNewAppAgentConfigs(required string targetDir, required string appName) {
		try {
			for (var written in $writeAgentConfigs(arguments.targetDir)) {
				if (len(written.verb)) {
					printCreated(arguments.appName & "/" & written.file);
				}
			}
			return "";
		} catch (any e) {
			return "Couldn't write the AI-assistant configs (#e.message#). Add them later with: cd #arguments.appName# && wheels setup agents";
		}
	}

	/**
	 * Read one client config for `setup agents`. Missing is fine (a fresh object is
	 * returned). Malformed JSON is NOT: it fails closed rather than being
	 * rewritten, because a file that doesn't parse is either mid-edit or has a
	 * syntax error the user needs to see, and silently replacing it would
	 * discard their work and hide the mistake.
	 */
	private struct function $loadMcpConfig(required string path, required struct target) {
		var state = {path: arguments.path, existed: fileExists(arguments.path), config: {}};
		if (!state.existed) return state;

		var raw = fileRead(arguments.path);
		if (!len(trim(raw))) return state;

		try {
			state.config = deserializeJSON(raw);
		} catch (any e) {
			out("#arguments.target.file# exists but is not valid JSON — leaving it untouched.", "red");
			out("  #arguments.path#");
			out("  Fix the syntax (or delete the file) and re-run `wheels setup agents`.");
			throw(
				type = "Wheels.McpSetup.InvalidJson",
				message = "#arguments.target.file# is not valid JSON: #e.message#"
			);
		}
		if (!IsStruct(state.config)) {
			out("#arguments.target.file# does not contain a JSON object — leaving it untouched.", "red");
			out("  #arguments.path#");
			throw(
				type = "Wheels.McpSetup.InvalidShape",
				message = "#arguments.target.file# must be a JSON object."
			);
		}
		return state;
	}

	/**
	 * True when an existing entry already matches what setup would write. Only
	 * the fields setup owns are compared, so a hand-added `env`, `disabled`, or
	 * any other client-specific key does not make setup consider it wrong and
	 * rewrite the file on every run.
	 */
	private boolean function $mcpEntryMatches(required any existing, required struct entry) {
		if (!IsStruct(arguments.existing)) return false;
		for (var key in arguments.entry) {
			if (!structKeyExists(arguments.existing, key)) return false;
			if (IsArray(arguments.entry[key])) {
				if (!IsArray(arguments.existing[key])) return false;
				if (arrayLen(arguments.existing[key]) != arrayLen(arguments.entry[key])) return false;
				for (var i = 1; i <= arrayLen(arguments.entry[key]); i++) {
					if (arguments.existing[key][i] != arguments.entry[key][i]) return false;
				}
			} else if (arguments.existing[key] != arguments.entry[key]) {
				return false;
			}
		}
		return true;
	}

	// ─────────────────────────────────────────────────
	//  console — Interactive REPL
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels console` arguments. Only `--password=<value>` is consumed; an
	 * empty result lets the command auto-detect the reload password. The legacy
	 * arg1-gated getArgs() dropped a bare `--password=x` (no positional), silently
	 * forcing auto-detection — ArgSpec reads the named value directly. The old
	 * space-separated `--password <value>` form is dropped for `--password=<value>`:
	 * LuCLI delivers the space form as a bare flag + a positional, never a named
	 * value (#2861).
	 */
	private struct function parseConsoleArgs(required struct coll) {
		var parsed = reloadPasswordSpec().parse(arguments.coll);
		return { password = parsed.password };
	}

	/**
	 * hint: Launch interactive CFML console with Wheels app context (model, service, get)
	 */
	public string function console() {
		var password = parseConsoleArgs(structuredArgs(arguments)).password;

		// Detect server
		var serverPort = $requireOwnRunningServer([
			"The console requires a running server.",
			"Start one with: wheels start"
		]);

		// Auto-detect reload password if not provided
		if (!len(password)) {
			password = detectReloadPassword();
		}

		// Verify connectivity with a ping. Fail closed (##2229 / ##2941): a
		// silent `return ""` here made `printf '...' | wheels console && ...`
		// look successful when the eval endpoint was down or still restarting.
		var evalUrl = "#$serverUrlBase(serverPort)#/wheels/console/eval";
		try {
			var pingResult = makeHttpPost(evalUrl, serializeJSON({expression: "__ping__", password: password}));
			if (isJSON(pingResult)) {
				var pingData = deserializeJSON(pingResult);
				if (!pingData.success) {
					$consoleFail("Console connection failed: #pingData.error#");
				}
				var wheelsVersion = pingData.version ?: "unknown";
				var wheelsEnv = pingData.environment ?: "unknown";
			} else {
				$consoleFail("Server returned unexpected response. Is this a Wheels 3.x application?");
			}
		} catch (any e) {
			if (e.type == "Wheels.ConsoleFailed") {
				rethrow;
			}
			out("Cannot connect to console endpoint at #evalUrl#", "red");
			out("Ensure your Wheels app is v3.1+ with console support.", "yellow");
			out("Error: #e.message#", "yellow");
			throw(
				type = "Wheels.ConsoleFailed",
				message = "Cannot connect to console endpoint at #evalUrl#: #e.message#"
			);
		}

		// Banner
		out("", "");
		out("Wheels Console v#$displayVersion()#", "bold");
		out("Connected to #$serverHostPort(serverPort)# (#wheelsEnv#) — Wheels #wheelsVersion#", "cyan");
		out("Type expressions to evaluate in your app context. /help for commands.", "");
		out("", "");

		// Interactive REPL loop. Piped sessions (EOF after one or more
		// expressions) throw at EOF if any eval failed so shell `&&` gates
		// and the tutorial e2e do not treat a printed `Error:` as success.
		// Interactive `/exit` still returns 0 so a typo does not fail the
		// whole session.
		var System = createObject("java", "java.lang.System");
		var reader = $consoleReader(System);

		var running = true;
		var hadError = false;
		while (running) {
			// Read input. The reader owns the prompt: JLine has to draw it
			// itself to redraw the line on left/right/history edits, and a
			// separately printed prompt would be duplicated on every redraw.
			var line = $consoleReadLine(reader, "wheels> ", System);

			// Handle EOF (Ctrl+D or end of a pipe)
			if (isNull(line)) {
				out("");
				out("Bye!", "cyan");
				if (hadError) {
					throw(
						type = "Wheels.ConsoleFailed",
						message = "One or more console expressions failed"
					);
				}
				break;
			}

			line = trim(line);

			// Skip empty lines
			if (!len(line)) continue;

			// Handle REPL commands; unhandled input falls through to evaluation.
			var verdict = $consoleHandleCommand(line, evalUrl, password, serverPort, System);
			if (verdict == "exit") {
				// A bare `exit`/`quit` usually ends a piped session, so it must
				// not hide an earlier failed expression: fail like EOF does.
				if ($consoleExitFailsSession(line, hadError)) {
					throw(
						type = "Wheels.ConsoleFailed",
						message = "One or more console expressions failed"
					);
				}
				running = false;
				continue;
			}
			if (verdict == "error") {
				hadError = true;
				continue;
			}
			if (verdict == "handled") {
				continue;
			}

			// Evaluate expression
			if (!consoleExec(evalUrl, line, password)) {
				hadError = true;
			}
		}

		return "";
	}

	/**
	 * Build the console's input reader.
	 *
	 * On a real terminal this is a JLine 3 LineReader — bundled in the LuCLI
	 * runtime already — which is what turns arrow keys into cursor movement
	 * and history recall. A plain BufferedReader over System.in receives the
	 * raw escape bytes instead, so ← printed `^[[D` and ↑ printed `^[[A`.
	 * History persists to ~/.wheels/console_history so ↑ also recalls
	 * previous sessions.
	 *
	 * When stdin is NOT a terminal — `printf '...' | wheels console`, the
	 * tutorial e2e, CI — System.console() is null and we keep the plain
	 * reader. That path is byte-for-byte what shipped before: no prompt
	 * redraw, no escape handling, and EOF still ends the session. JLine's
	 * "dumb" terminal would work too, but there is nothing to gain from
	 * running a line editor against a pipe and real risk in a different
	 * EOF/interrupt contract for scripts that already pass.
	 *
	 * Returns a struct {jline: boolean, reader: any} so the read helper can
	 * branch without re-detecting.
	 */
	private struct function $consoleReader(required any javaSystem) {
		// Plain reader, built once up front. NOT a closure: inside a closure
		// `arguments` is the closure's own empty scope, so `arguments.javaSystem`
		// there threw "key doesn't exist" — on the piped path, which is the
		// one CI and the tutorial e2e exercise. (Cross-Engine Invariant 3.)
		var plain = {
			jline: false,
			reader: createObject("java", "java.io.BufferedReader").init(
				createObject("java", "java.io.InputStreamReader").init(arguments.javaSystem.in)
			)
		};
		if (isNull(arguments.javaSystem.console())) {
			return plain;
		}
		try {
			var terminal = createObject("java", "org.jline.terminal.TerminalBuilder").builder()
				.system(true)
				.build();
			var historyDir = $userHome() & "/.wheels";
			if (!directoryExists(historyDir)) {
				directoryCreate(historyDir, true);
			}
			var lineReader = createObject("java", "org.jline.reader.LineReaderBuilder").builder()
				.terminal(terminal)
				.variable("history-file", historyDir & "/console_history")
				.variable("history-size", javaCast("int", 500))
				.build();
			$bindConsoleArrowKeys(lineReader);
			return {jline: true, reader: lineReader};
		} catch (any e) {
			// An exotic terminal JLine cannot drive must not kill the REPL —
			// degrade to the plain reader, which always works.
			return plain;
		}
	}

	/**
	 * Read one line from the console reader. Returns the line, or null at
	 * EOF — Ctrl+D interactively, end of input on a pipe — so the REPL loop's
	 * existing isNull() check works unchanged on both paths.
	 *
	 * Ctrl+C on the JLine path abandons the current line rather than
	 * exiting, matching every other shell; the loop just prompts again.
	 */
	private any function $consoleReadLine(required struct reader, required string prompt, required any javaSystem) {
		if (!arguments.reader.jline) {
			arguments.javaSystem.out.print(arguments.prompt);
			arguments.javaSystem.out.flush();
			return arguments.reader.reader.readLine();
		}
		try {
			return arguments.reader.reader.readLine(arguments.prompt);
		} catch (any e) {
			// Match on the Java class name rather than a typed catch clause:
			// a Java exception's CFML `type` is engine-dependent, and a miss
			// here would turn Ctrl+D into a stack trace. `e.type` carries the
			// FQN on Lucee; fall back to the message for the wrapped form.
			var javaType = e.type ?: "";
			if (findNoCase("EndOfFileException", javaType) || findNoCase("EndOfFileException", e.message ?: "")) {
				return javaCast("null", "");
			}
			if (findNoCase("UserInterruptException", javaType) || findNoCase("UserInterruptException", e.message ?: "")) {
				return "";
			}
			rethrow;
		}
	}

	private string function $userHome() {
		return createObject("java", "java.lang.System").getProperty("user.home");
	}

	/**
	 * Bind the arrow keys explicitly, in BOTH terminal cursor modes.
	 *
	 * Terminals send arrows as `ESC [ D` (normal cursor mode) or `ESC O D`
	 * (application mode, after the app sends terminfo's `smkx`). JLine binds
	 * whichever form terminfo advertises — on this runtime that was only the
	 * `ESC O` form, so the `ESC [ D` a real terminal actually sends arrived
	 * with ESC consumed and `[D` left in the buffer as text: `1+2[D[D[D9`.
	 * Introspected on the live reader: `emacs ESC[D -> UNBOUND` while
	 * terminfo key_left = `\EOD`.
	 *
	 * Binding both forms costs nothing and removes the dependency on the
	 * terminal honouring keypad-transmit mode. Applied to every keymap the
	 * reader may select so the choice of emacs/vi mode does not matter.
	 */
	private void function $bindConsoleArrowKeys(required any lineReader) {
		var esc = chr(27);
		var bindings = [
			{seqs: [esc & "[D", esc & "OD"], widget: "backward-char"},
			{seqs: [esc & "[C", esc & "OC"], widget: "forward-char"},
			{seqs: [esc & "[A", esc & "OA"], widget: "up-line-or-history"},
			{seqs: [esc & "[B", esc & "OB"], widget: "down-line-or-history"},
			{seqs: [esc & "[H", esc & "OH", esc & "[1~"], widget: "beginning-of-line"},
			{seqs: [esc & "[F", esc & "OF", esc & "[4~"], widget: "end-of-line"}
		];
		var keyMaps = arguments.lineReader.getKeyMaps();
		for (var name in ["main", "emacs", "viins"]) {
			if (!keyMaps.containsKey(name)) continue;
			var km = keyMaps.get(name);
			for (var b in bindings) {
				var ref = createObject("java", "org.jline.reader.Reference").init(b.widget);
				for (var seq in b.seqs) {
					km.bind(ref, seq);
				}
			}
		}
	}

	/**
	 * Does ending the console on `line` fail the session? A bare `exit`/`quit`
	 * after a failed expression does, like EOF, so `bad expr; exit` piped in
	 * exits non-zero (#3892). `/exit` keeps returning 0, as documented above.
	 */
	private boolean function $consoleExitFailsSession(required string line, required boolean hadError) {
		return arguments.hadError && listFindNoCase("exit,quit", trim(arguments.line)) > 0;
	}

	/**
	 * Handle one REPL command line. Returns "exit" to end the loop, "handled"
	 * when the line was a slash command, "error" when a slash command's eval
	 * failed, or "" when it should be evaluated as an expression by the caller.
	 */
	private string function $consoleHandleCommand(required string line, required string evalUrl, required string password, required string serverPort, required any javaSystem) {
		switch (lCase(arguments.line)) {
			case "/exit":
			case "/quit":
			case "/q":
			// Bare words too: they used to be evaluated as CFML and fail with
			// "variable [EXIT] doesn't exist", so a piped session ending in
			// `exit` exited 1 (#3892).
			case "exit":
			case "quit":
				out("Bye!", "cyan");
				return "exit";

			case "/help":
			case "/h":
				printConsoleHelp();
				return "handled";

			case "/env":
				if (!consoleExec(arguments.evalUrl, "__env__", arguments.password)) {
					return "error";
				}
				return "handled";

			case "/reload":
				out("Reloading application...", "cyan");
				try {
					// Same 302-vs-200 honesty contract as the reload
					// command (#3059) — but interactive, so failures
					// print red instead of throwing.
					var reloadRequest = $buildReloadRequest($serverOrigin(arguments.serverPort) & "/", arguments.password);
					var reloadVerdict = $evaluateReloadResponse(
						makeHttpRequestWithStatus(
							requestUrl = reloadRequest.requestUrl,
							followRedirects = false,
							headers = reloadRequest.headers
						).statusCode
					);
					if (reloadVerdict.success) {
						out("Application reloaded.", "green");
					} else {
						out(reloadVerdict.message, "red");
					}
				} catch (any e) {
					out("Reload failed: #e.message#", "red");
				}
				return "handled";

			case "/clear":
				// ANSI clear screen
				arguments.javaSystem.out.print(chr(27) & "[2J" & chr(27) & "[H");
				arguments.javaSystem.out.flush();
				return "handled";

			case "/models":
				if (!consoleExec(arguments.evalUrl, "structKeyArray(application.wheels.models).sort('textnocase')", arguments.password)) {
					return "error";
				}
				return "handled";

			case "/routes":
				// Not an eval expression: formatting each route needs a per-element loop, and the console's
				// eval endpoint runs expressions through evaluate() (consoleeval.cfm), which has no closure
				// or arrow grammar — `.map(function(r){...})` and `.map((r)=>...)` both fail to parse
				// ("Closing )] for function [MAP] not found", #4410). Fetch the route table from the same
				// CLI endpoint `wheels routes` uses and format it here instead.
				if (!$consoleRoutes(arguments.evalUrl)) {
					return "error";
				}
				return "handled";

			case "/version":
				if (!consoleExec(arguments.evalUrl, "application.wheels.version", arguments.password)) {
					return "error";
				}
				return "handled";

			case "/ds":
			case "/datasource":
				if (!consoleExec(arguments.evalUrl, "application.wheels.dataSourceName", arguments.password)) {
					return "error";
				}
				return "handled";
		}
		return "";
	}

	/**
	 * Print the application route table for the console's `/routes` command as
	 * `pattern -> controller#action` lines. The console's eval endpoint can't
	 * format routes itself — evaluate() has no closure/arrow grammar to map over
	 * them (#4410) — so this reads the route table from the same CLI endpoint
	 * `wheels routes` uses (derived from evalUrl, which shares the server base)
	 * and formats it here. Returns false, so the REPL records a failed command
	 * and exits non-zero on EOF, when the fetch fails or the server refuses.
	 */
	private boolean function $consoleRoutes(required string evalUrl) {
		try {
			var routesUrl = replace(arguments.evalUrl, "/wheels/console/eval", "/wheels/cli?command=routes&format=json");
			var httpResult = makeHttpRequest(routesUrl);
			if (!isJSON(httpResult)) {
				out("Failed to fetch routes: the server returned a non-JSON response.", "red");
				verbose(httpResult);
				return false;
			}
			var result = deserializeJSON(httpResult);
			if (!(structKeyExists(result, "success") && result.success)) {
				out("Failed to fetch routes: #result.message ?: 'unknown error'#", "red");
				return false;
			}
			var routes = structKeyExists(result, "routes") && isArray(result.routes) ? result.routes : [];
			if (!arrayLen(routes)) {
				out("(no routes)");
				return true;
			}
			// chr(35) is '#': built by concatenation so neither the value nor out() treats it as an
			// interpolation delimiter.
			for (var route in routes) {
				out((route.pattern ?: "") & " -> " & (route.controller ?: "") & chr(35) & (route.action ?: ""));
			}
			return true;
		} catch (any e) {
			out("Failed to fetch routes: #e.message#", "red");
			return false;
		}
	}

	/**
	 * Execute a single expression and display the result. Returns false when
	 * the HTTP call failed, the server reported success=false, or a model
	 * result carries validation errors — the REPL records that and exits
	 * non-zero on EOF so piped scripts cannot hide a failed create.
	 */
	private boolean function consoleExec(required string requestUrl, required string expression, string password = "") {
		try {
			var body = serializeJSON({expression: expression, password: password});
			var httpResult = makeHttpPost(requestUrl, body);

			if (!isJSON(httpResult)) {
				out("Server returned non-JSON response.", "red");
				verbose(httpResult);
				return false;
			}

			var result = deserializeJSON(httpResult);

			// Display captured output (from writeOutput calls)
			if (len(result.output ?: "")) {
				out(result.output);
			}

			if (!result.success) {
				out("Error: #result.error#", "red");
				return false;
			}

			// Display result based on type
			var resultType = result.type ?: "void";
			var resultValue = result.result ?: "";

			if (resultType == "void" && !len(resultValue)) {
				// No return value and no output — nothing to display
				return true;
			}

			switch (resultType) {
				case "query":
					displayQueryResult(resultValue);
					break;

				case "model":
					displayModelResult(resultValue);
					if ($consoleModelHasErrors(resultValue)) {
						return false;
					}
					break;

				case "struct":
				case "array":
					displayJsonResult(resultValue, resultType);
					break;

				case "number":
				case "boolean":
				case "string":
					out("=> #resultValue#", "green");
					break;

				case "object":
					out("=> [#resultValue#]", "cyan");
					break;

				default:
					if (len(resultValue)) {
						out("=> #resultValue#");
					}
			}

			return true;

		} catch (any e) {
			out("Request failed: #e.message#", "red");
			return false;
		}
	}

	/**
	 * Print-then-throw for console startup failures so LuCLI surfaces a
	 * non-zero exit (same contract as reload / routes, GH ##2229 / ##2941).
	 */
	private void function $consoleFail(required string message) {
		out(arguments.message, "red");
		throw(type = "Wheels.ConsoleFailed", message = arguments.message);
	}

	/**
	 * True when a serialized model result includes validation errors.
	 * `.create()` that fails validation still evaluates successfully and
	 * returns the unsaved object — without this, piped console sessions
	 * exited 0 after a no-op persist.
	 */
	public boolean function $consoleModelHasErrors(required string jsonResult) {
		if (!isJSON(arguments.jsonResult)) {
			return false;
		}
		var props = deserializeJSON(arguments.jsonResult);
		if (!isStruct(props) || !structKeyExists(props, "_hasErrors")) {
			return false;
		}
		return isBoolean(props._hasErrors) && props._hasErrors;
	}

	/**
	 * Display a query result as a formatted table
	 */
	private void function displayQueryResult(required string jsonResult) {
		try {
			var data = deserializeJSON(jsonResult);
			var columns = data.columns ?: [];
			var rows = data.data ?: [];
			var recordCount = data.recordCount ?: 0;

			if (!arrayLen(columns)) {
				out("(empty query)", "yellow");
				return;
			}

			// Calculate column widths
			var widths = {};
			for (var col in columns) {
				widths[col] = len(col);
			}
			for (var row in rows) {
				for (var col in columns) {
					var val = toString(row[col] ?: "");
					if (len(val) > 40) val = left(val, 37) & "...";
					widths[col] = max(widths[col], len(val));
				}
			}

			// Header
			var header = "";
			var separator = "";
			for (var col in columns) {
				var w = widths[col];
				header &= " " & lCase(col) & repeatString(" ", w - len(col)) & " |";
				separator &= repeatString("-", w + 2) & "+";
			}
			out(header, "bold");
			out(separator, "");

			// Rows
			for (var row in rows) {
				var line = "";
				for (var col in columns) {
					var w = widths[col];
					var val = toString(row[col] ?: "");
					if (len(val) > 40) val = left(val, 37) & "...";
					line &= " " & val & repeatString(" ", w - len(val)) & " |";
				}
				out(line);
			}

			// Footer
			if (recordCount > arrayLen(rows)) {
				out("(#recordCount# rows, showing first #arrayLen(rows)#)", "yellow");
			} else {
				out("(#recordCount# row#recordCount != 1 ? 's' : ''#)", "yellow");
			}

		} catch (any e) {
			// Fallback: show raw JSON
			out(jsonResult);
		}
	}

	/**
	 * Display a model result as key-value pairs
	 */
	private void function displayModelResult(required string jsonResult) {
		try {
			var props = deserializeJSON(jsonResult);
			out("=> {", "green");
			var keys = structKeyArray(props);
			arraySort(keys, "textnocase");
			for (var key in keys) {
				if (left(key, 1) == "_") continue; // Skip meta keys in main display
				var val = isNull(props[key]) ? "null" : toString(props[key]);
				if (len(val) > 80) val = left(val, 77) & "...";
				out("    #lCase(key)#: #val#");
			}
			// Show meta info
			if (structKeyExists(props, "_key")) {
				out("    _key: #props._key#", "cyan");
			}
			if (structKeyExists(props, "_isNew")) {
				out("    _isNew: #props._isNew#", "cyan");
			}
			if (structKeyExists(props, "_hasErrors") && isBoolean(props._hasErrors) && props._hasErrors) {
				out("    Validation failed:", "red");
				if (structKeyExists(props, "_errors") && isArray(props._errors)) {
					for (var errMsg in props._errors) {
						out("    #errMsg#", "red");
					}
				}
			}
			out("  }", "green");
		} catch (any e) {
			out("=> #jsonResult#");
		}
	}

	/**
	 * Display a struct or array result as indented JSON
	 */
	private void function displayJsonResult(required string jsonResult, required string type) {
		try {
			// Simple indentation for readability
			var formatted = jsonResult;
			// Basic pretty-print: add newlines after { [ , and before } ]
			formatted = replace(formatted, "{", "{#chr(10)#  ", "all");
			formatted = replace(formatted, "}", "#chr(10)#}", "all");
			formatted = replace(formatted, "[", "[#chr(10)#  ", "all");
			formatted = replace(formatted, "]", "#chr(10)#]", "all");
			formatted = replace(formatted, ",", ",#chr(10)#  ", "all");
			out("=> #formatted#", "green");
		} catch (any e) {
			out("=> #jsonResult#");
		}
	}

	/**
	 * Print console help text
	 */
	private void function printConsoleHelp() {
		out("");
		out("Wheels Console Commands:", "bold");
		out("  /help, /h       Show this help");
		out("  /env            Show environment info");
		out("  /models         List all registered models");
		out("  /routes         List all routes");
		out("  /version        Show Wheels version");
		out("  /ds, /datasource Show current datasource");
		out("  /reload         Reload the application");
		out("  /clear          Clear the screen");
		out("  /exit, /quit, /q Exit the console (bare exit and quit work too)");
		out("");
		out("Expression Examples:", "bold");
		out('  model("User").findAll()                      Query all users');
		out('  model("User").findByKey(1)                   Find user by ID');
		out('  model("User").findByKey(1).properties()      Get user properties');
		out('  model("User").count()                        Count records');
		out('  model("Post").findAll(where="status=''draft''")  Filtered query');
		out('  get("environment")                           Framework setting');
		out('  service("emailService")                      Resolve a service');
		out('  application.wheels.version                   Wheels version');
		out("");
	}

	// ─────────────────────────────────────────────────
	//  analyze — Code analysis
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels analyze` arguments. Single positional target (defaults to
	 * "all"); `hasTarget` distinguishes a bare `wheels analyze` from an explicit
	 * target so the "not in a project" guard only fires for the bare form.
	 */
	private struct function parseAnalyzeArgs(required struct coll) {
		var parsed = analyzeArgSpec().parse(arguments.coll);
		// analyzeArgSpec()'s choices reject an unknown target: Analysis.analyze()
		// treats anything unrecognized as `all`, so a typo analyzed everything.
		var target = lCase(trim(parsed.target));
		return {
			target = target,
			// arg1 from the CLI, or target=... by name from an MCP tool call
			hasTarget = structKeyExists(arguments.coll, "arg1") || structKeyExists(arguments.coll, "target")
		};
	}

	/**
	 * hint: Analyze Wheels application code for quality issues, anti-patterns, and complexity metrics
	 */
	public string function analyze() {
		var opts = parseAnalyzeArgs(structuredArgs(arguments));
		var target = opts.target;

		if (!opts.hasTarget && !directoryExists(variables.projectRoot & "/app")) {
			$refuse("No app/ directory found: run wheels analyze from a Wheels project root.");
		}

		out("Analyzing code...", "cyan");
		out("");

		try {
			var analysis = getService("analysis");
			var results = analysis.analyze(target);

			// Display metrics
			out("Code Analysis Results", "bold");
			out("────────────────────────────────────");
			out("Files:      #results.totalFiles#");
			out("Lines:      #results.totalLines#");
			out("Functions:  #results.totalFunctions#");
			out("Grade:      #results.metrics.grade# (#results.metrics.healthScore#/100)");
			out("");

			// Anti-patterns
			if (arrayLen(results.antiPatterns)) {
				out("Anti-Patterns (#arrayLen(results.antiPatterns)#)", "red");
				for (var issue in results.antiPatterns) {
					var fileName = listLast(issue.file, "/\");
					var severity = issue.severity == "error" ? "red" : "yellow";
					out("  [#uCase(issue.severity)#] #fileName#:#issue.line ?: 1# — #issue.message#", severity);
				}
				out("");
			}

			// Complex functions
			if (arrayLen(results.complexFunctions)) {
				out("Complex Functions (#arrayLen(results.complexFunctions)#)", "yellow");
				for (var f in results.complexFunctions) {
					var fName = listLast(f.file, "/\");
					out("  #fName#:#f.functionName# — complexity #f.complexity#", "yellow");
				}
				out("");
			}

			// Code smells
			if (arrayLen(results.codeSmells)) {
				out("Code Smells (#arrayLen(results.codeSmells)#)", "yellow");
				for (var smell in results.codeSmells) {
					var sName = listLast(smell.file, "/\");
					out("  #sName# — #smell.message#", "yellow");
				}
				out("");
			}

			if (!arrayLen(results.antiPatterns) && !arrayLen(results.complexFunctions) && !arrayLen(results.codeSmells)) {
				out("No issues found!", "green");
			}

			out("Completed in #numberFormat(results.executionTime, '0.00')#s");
		} catch (any e) {
			out("Analysis failed: #e.message#", "red");
		}

		return "";
	}

	// ─────────────────────────────────────────────────
	//  validate — Quick validation
	// ─────────────────────────────────────────────────

	/**
	 * hint: Validate Wheels application code for common errors and anti-patterns
	 */
	public string function validate() {
		// Takes no arguments; enforce the schema's additionalProperties:false (#2963).
		new services.ArgSpec().parse(structuredArgs(arguments));
		if (!directoryExists(variables.projectRoot & "/app")) {
			out("No app/ directory found. Are you in a Wheels project?", "red");
			// throw maps to non-zero exit; return "" would silently succeed.
			throw(type = "Wheels.InvalidArguments", message = "No app/ directory found — run wheels validate from a Wheels project root.");
		}

		out("Validating...", "cyan");
		out("");

		var validationFailed = false;
		var issueCount = 0;

		try {
			var analysis = getService("analysis");
			var results = analysis.validate();

			if (results.valid) {
				out("Validation passed — no errors found (#results.totalIssues# warnings)", "green");
			} else {
				out("Validation found #results.totalIssues# issue(s):", "red");
			}

			for (var issue in results.issues) {
				var fileName = listLast(issue.file, "/\");
				var severity = issue.severity == "error" ? "red" : "yellow";
				out("  [#uCase(issue.severity)#] #fileName# — #issue.message#", severity);
			}

			// Capture before try ends; throwing inside would be swallowed by the catch.
			validationFailed = !results.valid;
			issueCount = results.totalIssues;
		} catch (any e) {
			out("Validation failed: #e.message#", "red");
			// rethrow maps to non-zero exit; an analyzer crash must not exit 0.
			rethrow;
		}

		// Throw after the full report flushes — errors exit non-zero, warnings stay green.
		if (validationFailed) {
			throw(type = "Wheels.ValidationFailed", message = "Validation found #issueCount# issue(s) — see the report above.");
		}

		return "";
	}

	// ─────────────────────────────────────────────────
	//  destroy — Remove generated components
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels destroy` arguments. Supports both `<type> <name>` (preferred)
	 * and the legacy `<name> <type>` orderings (issue #2313 / F16) plus the
	 * `--force` flag. `positionalCount` lets the command show usage when nothing
	 * was supplied. The smart reorder is business logic that survives the ArgSpec
	 * migration unchanged — ArgSpec only replaced the hand-rolled token split.
	 */
	private struct function parseDestroyArgs(required struct coll) {
		// The builder also declares the <type>/<name> positionals (for the MCP
		// schema). The smart legacy-order reorder below reads typed tokens from
		// the raw collection; parsed.type / parsed.name cover the by-name path.
		// Parse the named keys only: typed tokens go through the legacy
		// reorder below (`destroy User` puts the NAME first), so binding them
		// to <type> here would reject valid CLI forms. Named values (the MCP
		// shape) are validated against the type choices by parse().
		$rejectNullKeys(arguments.coll);
		var namedOnly = {};
		for (var key in arguments.coll) {
			if (!reFindNoCase("^arg\d+$", key)) {
				namedOnly[key] = arguments.coll[key];
			}
		}
		var parsed = destroyArgSpec().parse(namedOnly);

		// Collect positionals from every arg<n> value in numeric order. LuCLI
		// numbers positionals by global token index, so a leading `--force`
		// leaves a gap (arg2, arg3 with no arg1); gathering by sorted index
		// keeps the <type>/<name> pair intact wherever `--force` sits.
		var indices = [];
		for (var key in arguments.coll) {
			if (reFindNoCase("^arg\d+$", key)) {
				arrayAppend(indices, val(mid(key, 4, len(key))));
			}
		}
		arraySort(indices, "numeric");
		var positional = [];
		for (var idx in indices) {
			var token = trim(arguments.coll["arg" & idx]);
			if (len(token)) arrayAppend(positional, token);
		}

		// MCP tool calls send <type>/<name> as named keys (#2963), which the
		// ArgSpec by-name fallback binds into parsed.type / parsed.name. They
		// apply only when no token was typed, and skip the legacy reorder
		// because named values are unambiguous. A type with no name is not a
		// target: it shows usage rather than destroying a resource named "model".
		if (!arrayLen(positional) && len(trim(parsed.name))) {
			var namedType = trim(parsed.type);
			return {
				name = trim(parsed.name),
				type = len(namedType) ? lCase(namedType) : "resource",
				force = parsed.force,
				positionalCount = len(namedType) ? 2 : 1
			};
		}

		var validTypes = "resource,model,controller,view";
		var name = "";
		var type = "resource";
		if (arrayLen(positional) == 1) {
			name = positional[1];
		} else if (arrayLen(positional) >= 2) {
			var firstArg = positional[1];
			var secondArg = positional[2];
			if (listFindNoCase(validTypes, firstArg)) {
				type = lCase(firstArg);
				name = secondArg;
			} else if (listFindNoCase(validTypes, secondArg)) {
				name = firstArg;
				type = lCase(secondArg);
			} else {
				name = firstArg;
				type = lCase(secondArg);
			}
		}

		return {
			name = name,
			type = type,
			force = parsed.force,
			positionalCount = arrayLen(positional)
		};
	}

	/**
	 * hint: Remove generated components (resource, model, controller, view)
	 */
	public string function destroy() {
		var opts = parseDestroyArgs(structuredArgs(arguments));

		if (!opts.positionalCount) {
			out("Usage: wheels destroy <type> <name>", "yellow");
			out("       wheels destroy <name>          (type defaults to 'resource')", "yellow");
			out("");
			out("Types:", "bold");
			out("  resource    Remove model + controller + views + tests + route + migration (default)");
			out("  model       Remove model + test + generate drop-table migration");
			out("  controller  Remove controller + test");
			out("  view        Remove view directory (or single file with controller/view syntax)");
			out("");
			out("Examples:", "bold");
			out("  wheels destroy User                   (remove the User resource)");
			out("  wheels destroy controller Products    (remove just the Products controller)");
			out("  wheels destroy model Product          (remove just the Product model)");
			out("  wheels destroy view products/index    (remove a single view)");
			$refuse("wheels destroy: missing required arguments. Usage: wheels destroy <type> <name>");
		}

		var name = opts.name;
		var type = opts.type;
		var force = opts.force;

		var validTypes = destroyArgSpec().choicesFor("type");
		if (!arrayFindNoCase(validTypes, type)) {
			out("Unknown type: #type#. Valid types: #arrayToList(validTypes, ', ')#", "red");
			// Non-zero exit: printing red and returning "" reported success (#2963).
			throw(type = "Wheels.InvalidArguments", message = "Unknown destroy type: #type#. Valid types: #arrayToList(validTypes, ', ')#.");
		}

		// Hardening: a stray app/models/X.cfc outside a project must not be
		// deleted just because the name matches (#3909).
		$requireWheelsProject("wheels destroy");

		var svc = getService("destroy");

		// Show preview and confirm
		var preview = svc.previewDestroy(name, type);
		// Nothing found is a failure, not a success: without this a destroy of
		// a name that never existed "succeeded" and still wrote a migration
		// dropping a table that was never created.
		if (!arrayLen(preview) || !$destroyFindsSomething(preview)) {
			$refuse(
				arrayLen(preview) && left(preview[1], 7) == "Invalid"
					? "wheels destroy: #preview[1]#"
					: "wheels destroy: nothing named '#name#' was found to destroy.",
				"Wheels.NothingToDestroy"
			);
		}

		out("The following will be deleted:", "yellow");
		for (var item in preview) {
			out("  #item#");
		}
		out("");

		if (!force) {
			out("Use --force to confirm deletion.", "yellow");
			return "";
		}

		var result = {};
		switch (type) {
			case "resource":
				result = svc.destroyResource(name);
				break;
			case "model":
				result = svc.destroyModel(name);
				break;
			case "controller":
				result = svc.destroyController(name);
				break;
			case "view":
				result = svc.destroyView(name);
				break;
		}

		// Output results
		for (var deleted in result.deleted) {
			out("  delete  #deleted#", "red");
		}
		for (var warning in result.warnings) {
			out("  skip    #warning#", "yellow");
		}
		if (structKeyExists(result, "migrationPath") && len(result.migrationPath)) {
			out("");
			out("Migration generated: #result.migrationPath#", "cyan");
			out("Run 'wheels migrate latest' to apply.", "cyan");
		}
		return "";
	}

	/**
	 * hint: Alias for destroy
	 */
	public string function d() {
		return destroy(argumentCollection = arguments);
	}

	/**
	 * hint: Alias for migrate (historical CommandBox-style name)
	 */
	public string function dbmigrate() {
		return migrate(argumentCollection = arguments);
	}

	/**
	 * hint: Alias for generate
	 */
	public string function g() {
		return generate(argumentCollection = arguments);
	}

	// ─────────────────────────────────────────────────
	//  doctor — Application health checks
	// ─────────────────────────────────────────────────

	/**
	 * Resolve the --verbose flag shared by `doctor` and `stats`. Named
	 * `--verbose` (no positional) was dropped by the legacy arg1-gate; ArgSpec
	 * reads it directly. `-v` is preserved — LuCLI only normalizes --x / --no-x,
	 * so a short flag arrives as a positional arg<n> value.
	 */
	private boolean function parseVerboseFlag(required struct coll) {
		var parsed = verboseFlagSpec().parse(arguments.coll);
		if (parsed.verbose) {
			return true;
		}
		for (var key in arguments.coll) {
			if (reFindNoCase("^arg\d+$", key) && arguments.coll[key] == "-v") {
				return true;
			}
		}
		return false;
	}

	/**
	 * hint: Run health checks on your Wheels application
	 */
	public string function doctor() {
		var verbose = parseVerboseFlag(structuredArgs(arguments));

		var svc = getService("doctor");
		var results = svc.runChecks();

		out("Wheels Health Check", "bold");
		out(repeatString("=", 40));
		out("");

		// Issues
		if (arrayLen(results.issues)) {
			out("Issues (#arrayLen(results.issues)#):", "red");
			for (var issue in results.issues) {
				out("  x #issue#", "red");
			}
			out("");
		}

		// Warnings
		if (arrayLen(results.warnings)) {
			out("Warnings (#arrayLen(results.warnings)#):", "yellow");
			for (var warning in results.warnings) {
				out("  ! #warning#", "yellow");
			}
			out("");
		}

		// Mixin collision detail (verbose only)
		if (verbose && structKeyExists(results, "mixinCollisions") && arrayLen(results.mixinCollisions)) {
			out("Mixin collisions (#arrayLen(results.mixinCollisions)#):", "yellow");
			for (var c in results.mixinCollisions) {
				out(
					"  ! method '#c.method#' on '#c.target#' provided by #c.firstSource# '#c.firstName#' is overwritten by #c.secondSource# '#c.secondName#'. Acknowledge via provides.overrides to silence.",
					"yellow"
				);
			}
			out("");
		}

		// Passed (verbose only, or when no issues)
		if (verbose || (results.status == "HEALTHY")) {
			out("Passed (#arrayLen(results.passed)#):", "green");
			for (var passed in results.passed) {
				out("  + #passed#", "green");
			}
			out("");
		}

		// Status
		switch (results.status) {
			case "CRITICAL":
				out("Status: CRITICAL", "red");
				break;
			case "WARNING":
				out("Status: WARNING", "yellow");
				break;
			case "HEALTHY":
				out("Status: HEALTHY", "green");
				break;
		}

		// Recommendations
		if (arrayLen(results.recommendations)) {
			out("");
			out("Recommendations:", "cyan");
			for (var rec in results.recommendations) {
				out("  * #rec#", "cyan");
			}
		}

		// CRITICAL means real issues: exit non-zero so CI and agents can gate on
		// the health check. WARNING still exits 0.
		if (results.status == "CRITICAL") {
			// Self-contained: an MCP client receives only this message, not the report printed above.
			$refuse("wheels doctor: status CRITICAL with #arrayLen(results.issues)# issue(s): " & arrayToList(results.issues, "; "), "Wheels.DoctorCritical");
		}

		return "";
	}

	// ─────────────────────────────────────────────────
	//  deploy — Kamal-style production deploys
	// ─────────────────────────────────────────────────

	/**
	 * hint: Deploy the app to production servers.
	 *
	 * Usage:
	 *   wheels deploy                          - full deploy
	 *   wheels deploy --dry-run                - print commands, skip execution
	 *   wheels deploy --destination production - load deploy.production.yml overlay
	 *   wheels deploy rollback v1              - roll back to version v1
	 *   wheels deploy config                   - print resolved config as YAML
	 *   wheels deploy init                     - create config stub
	 *   wheels deploy setup                    - one-time bootstrap (network + accessories) + deploy
	 *   wheels deploy bootstrap                - install Docker on every host
	 *   wheels deploy exec "uname -a"          - run a command on every host
	 *   wheels deploy version                  - show version pinning
	 */
	public string function deploy() {
		// Each command starts with an empty secret/warning registry, so a
		// long-lived process never carries one command's secrets into the next.
		new modules.wheels.services.deploy.lib.SecretRedaction().reset();
		var args = $deployArgv(structuredArgs(arguments));
		var opts = $deployArgsToOptions(args);
		if (!structKeyExists(opts, "configPath") || !len(opts.configPath)) {
			opts.configPath = expandPath("config/deploy.yml");
		}

		var positional = $deployStripFlags(args);
		var sub = arrayLen(positional) >= 1 ? positional[1] : "deploy";

		// DeployMainCli is constructed lazily — only the deploy/main verb
		// family needs the SSH pool, which eagerly loads config/deploy.yml.
		// Building it up front broke the secrets verbs (fetch/extract/print),
		// which are config-independent, whenever no deploy.yml existed.
		var dmc = "";

		// Dispatch by verb family. Each family mirrors the exact set of case
		// labels the previous single switch handled; case-sensitive listFind
		// preserves the same matching semantics (`wheels deploy DEPLOY` still
		// falls through to the throw below).
		if (listFind("deploy,redeploy,rollback,config,init,setup,version,audit,docs,details,remove", sub)) {
			dmc = new modules.wheels.services.deploy.cli.DeployMainCli(
				$deployBuildSshPool(opts.configPath)
			);
			return $deployMain(dmc, opts, positional, sub);
		}
		if (listFind("app,proxy,registry,build,accessory,prune,lock", sub)) {
			return $deploySshVerb(opts, positional, sub);
		}
		if (listFind("bootstrap,exec,server", sub)) {
			return $deployServerVerb(opts, positional, sub);
		}
		if (listFind("fetch-secrets,extract-secrets,print-secrets,secrets", sub)) {
			return $deploySecretsVerb(opts, positional, sub);
		}
		throw(message = "Unknown deploy subcommand: #sub#");
	}

	/**
	 * The deploy argv, with space-form values bound to their flags (#4417). LuCLI hands
	 * `--release v8` over as release="true" plus a positional after a gap, so without binding `v8`
	 * became the subcommand ("Unknown deploy subcommand: v8") and `--service myapp2` was dropped.
	 * `bindSpaceFormValues()` binds only what it can match one-to-one; a value flag still left bare
	 * (several space-form values it can't tell apart, or a flag given no value) is an error that
	 * asks for the `--flag=value` form, rather than a silent misread.
	 */
	private array function $deployArgv(required struct coll) {
		var valueFlags = "account,adapter,config,configPath,container,destination,from,host,image,keep,message,registry-username,release,role,service,tail,version";
		var matchers = {};
		for (var flag in listToArray(valueFlags)) {
			matchers[flag] = listFind("keep,tail", flag) ? "^[0-9]+$" : "";
		}
		var bound = new services.ArgSpec().bindSpaceFormValues(arguments.coll, matchers);
		for (var flag in listToArray(valueFlags)) {
			if (structKeyExists(bound, flag) && isSimpleValue(bound[flag]) && compareNoCase(trim(toString(bound[flag])), "true") == 0) {
				throw(
					type = "Wheels.InvalidArguments",
					message = "wheels deploy: --#flag# needs a value. Write it as --#flag#=<value>."
				);
			}
		}
		return new services.ArgSpec().toArgv(bound);
	}

	/**
	 * Dispatch the direct DeployMainCli verbs. Extracted from deploy() to keep
	 * its dispatcher under the complexity gate.
	 */
	private any function $deployMain(required any dmc, required struct opts, required array positional, required string sub) {
		switch (arguments.sub) {
			case "deploy":
				return arguments.dmc.deploy(arguments.opts);
			case "redeploy":
				return arguments.dmc.redeploy(arguments.opts);
			case "rollback":
				if (arrayLen(arguments.positional) < 2) {
					throw(type = "DeployMainCli.MissingVersion", message = "rollback requires a version argument: wheels deploy rollback <version>");
				}
				arguments.opts.version = arguments.positional[2];
				return arguments.dmc.rollback(arguments.opts);
			case "config":
				return arguments.dmc.config(arguments.opts);
			case "init":
				return arguments.dmc.init_stub(arguments.opts);
			case "setup":
				return arguments.dmc.setup(arguments.opts);
			case "version":
				return arguments.dmc.version();
			case "audit":
				return arguments.dmc.audit(arguments.opts);
			case "docs":
				// `docs [SECTION]` — section is the optional second positional.
				arguments.opts.section = arrayLen(arguments.positional) >= 2 ? arguments.positional[2] : "";
				return arguments.dmc.docs(arguments.opts);
			case "details":
				return arguments.dmc.details(arguments.opts);
			case "remove":
				return arguments.dmc.remove(arguments.opts);
		}
	}

	/**
	 * Dispatch the nested SSH-pool verbs (app/proxy/registry/build/accessory/
	 * prune/lock) to their per-verb helpers.
	 */
	private any function $deploySshVerb(required struct opts, required array positional, required string sub) {
		switch (arguments.sub) {
			case "app":
				return $deployApp(arguments.opts, arguments.positional);
			case "proxy":
				return $deployProxy(arguments.opts, arguments.positional);
			case "registry":
				return $deployRegistry(arguments.opts, arguments.positional);
			case "build":
				return $deployBuild(arguments.opts, arguments.positional);
			case "accessory":
				return $deployAccessory(arguments.opts, arguments.positional);
			case "prune":
				return $deployPrune(arguments.opts, arguments.positional);
			case "lock":
				return $deployLock(arguments.opts, arguments.positional);
		}
	}

	private any function $deployApp(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy app requires a verb");
		}
		var appVerb = arguments.positional[2];
		var appCli = new modules.wheels.services.deploy.cli.DeployAppCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		switch (appVerb) {
			case "boot":
			case "start":
			case "stop":
			case "details":
			case "containers":
			case "images":
			case "logs":
			case "live":
			case "maintenance":
			case "remove":
				return invoke(appCli, appVerb, [arguments.opts]);
			default:
				throw(message = "Unknown wheels deploy app verb: #appVerb#");
		}
	}

	private any function $deployProxy(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy proxy requires a verb");
		}
		var proxyVerb = arguments.positional[2];
		var proxyCli = new modules.wheels.services.deploy.cli.DeployProxyCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		switch (proxyVerb) {
			case "boot":
			case "reboot":
			case "start":
			case "stop":
			case "restart":
			case "details":
			case "logs":
			case "remove":
				return invoke(proxyCli, proxyVerb, [arguments.opts]);
			default:
				throw(message = "Unknown wheels deploy proxy verb: #proxyVerb#");
		}
	}

	private any function $deployRegistry(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy registry requires a verb");
		}
		var registryVerb = arguments.positional[2];
		var registryCli = new modules.wheels.services.deploy.cli.DeployRegistryCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		switch (registryVerb) {
			case "setup":
			case "login":
			case "logout":
			case "remove":
				return invoke(registryCli, registryVerb, [arguments.opts]);
			default:
				throw(message = "Unknown wheels deploy registry verb: #registryVerb#");
		}
	}

	private any function $deployBuild(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy build requires a verb");
		}
		var buildVerb = arguments.positional[2];
		var buildCli = new modules.wheels.services.deploy.cli.DeployBuildCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		switch (buildVerb) {
			case "deliver":
			case "push":
			case "pull":
			case "create":
			case "remove":
			case "details":
			case "dev":
				return invoke(buildCli, buildVerb, [arguments.opts]);
			default:
				throw(message = "Unknown wheels deploy build verb: #buildVerb#");
		}
	}

	private any function $deployAccessory(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy accessory requires a verb");
		}
		var accVerb = arguments.positional[2];
		arguments.opts.name = arrayLen(arguments.positional) >= 3 ? arguments.positional[3] : "";
		var accCli = new modules.wheels.services.deploy.cli.DeployAccessoryCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		switch (accVerb) {
			case "boot":
			case "reboot":
			case "start":
			case "stop":
			case "restart":
			case "details":
			case "logs":
			case "remove":
				return invoke(accCli, accVerb, [arguments.opts]);
			default:
				throw(message = "Unknown wheels deploy accessory verb: #accVerb#");
		}
	}

	private any function $deployPrune(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = "wheels deploy prune requires a verb (all/images/containers)");
		}
		var pruneVerb = arguments.positional[2];
		if (!listFindNoCase("all,images,containers", pruneVerb)) {
			throw(message = "Unknown wheels deploy prune verb: " & pruneVerb);
		}
		var pruneCli = new modules.wheels.services.deploy.cli.DeployPruneCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		return invoke(pruneCli, pruneVerb, [arguments.opts]);
	}

	private any function $deployLock(required struct opts, required array positional) {
		if (arrayLen(arguments.positional) < 2) throw(message = "wheels deploy lock requires a verb (acquire/release/status)");
		var lockVerb = arguments.positional[2];
		if (!listFindNoCase("acquire,release,status", lockVerb)) {
			throw(message = "Unknown wheels deploy lock verb: " & lockVerb);
		}
		var lockCli = new modules.wheels.services.deploy.cli.DeployLockCli(
			$deployBuildSshPool(arguments.opts.configPath)
		);
		return invoke(lockCli, lockVerb, [arguments.opts]);
	}

	/**
	 * Dispatch `bootstrap`/`exec` (flat aliases for `server bootstrap` /
	 * `server exec`) and the nested `server` verb. LuCLI's picocli root
	 * registers `server` as a top-level subcommand for Lucee instance
	 * management, so the nested `wheels deploy server <verb>` form gets
	 * shortcut into LuCLI's own server help before module dispatch — see
	 * #2677. These flat aliases sidestep the collision entirely. The nested
	 * `server` branch is retained for Kamal parity and direct callers
	 * (MCP, internal tests) that don't go through LuCLI's picocli root.
	 */
	private any function $deployServerVerb(required struct opts, required array positional, required string sub) {
		switch (arguments.sub) {
			case "bootstrap":
				// #2957 DEP-7: build the pool from deploy.yml's ssh: block like
				// every other verb — a bare `new SshPool()` here meant the only
				// CLI-reachable bootstrap form ignored ssh.user/port/keys.
				var bootstrapCli = new modules.wheels.services.deploy.cli.DeployServerCli(
					$deployBuildSshPool(arguments.opts.configPath)
				);
				return bootstrapCli.bootstrap(arguments.opts);
			case "exec":
				if (arrayLen(arguments.positional) < 2) {
					throw(type = "DeployServerCli.MissingCommand", message = "wheels deploy exec requires a command");
				}
				// Preserve multi-token commands: join all positional args after `exec`.
				var execCmdParts = [];
				for (var ei = 2; ei <= arrayLen(arguments.positional); ei++) {
					arrayAppend(execCmdParts, arguments.positional[ei]);
				}
				arguments.opts.cmd = arrayToList(execCmdParts, " ");
				// #2957 DEP-7: same ssh-config seeding as the nested `server` branch.
				var execCli = new modules.wheels.services.deploy.cli.DeployServerCli(
					$deployBuildSshPool(arguments.opts.configPath)
				);
				return execCli.exec(arguments.opts);
			case "server":
				if (arrayLen(arguments.positional) < 2) {
					throw(message = "wheels deploy server requires a verb (exec or bootstrap)");
				}
				var serverVerb = arguments.positional[2];
				if (serverVerb == "exec") {
					if (arrayLen(arguments.positional) < 3) {
						throw(type = "DeployServerCli.MissingCommand", message = "wheels deploy server exec requires a command");
					}
					// Preserve multi-token commands: join all positional args after the verb.
					var cmdParts = [];
					for (var ci = 3; ci <= arrayLen(arguments.positional); ci++) {
						arrayAppend(cmdParts, arguments.positional[ci]);
					}
					arguments.opts.cmd = arrayToList(cmdParts, " ");
				}
				var serverCli = new modules.wheels.services.deploy.cli.DeployServerCli(
					$deployBuildSshPool(arguments.opts.configPath)
				);
				switch (serverVerb) {
					case "exec":
						return serverCli.exec(arguments.opts);
					case "bootstrap":
						return serverCli.bootstrap(arguments.opts);
					default:
						throw(message = "Unknown wheels deploy server verb: #serverVerb#");
				}
		}
	}

	/**
	 * Dispatch the secrets verbs (`fetch-secrets`/`extract-secrets`/
	 * `print-secrets` flat aliases + the nested `secrets` verb). LuCLI's
	 * picocli root registers `secrets` as a top-level subcommand for the local
	 * secrets store (init/set/list/rm/get/provider), so the nested
	 * `wheels deploy secrets <verb>` form gets shortcut into LuCLI's own
	 * secrets help before module dispatch — see #2697. These flat aliases
	 * sidestep the collision entirely, mirroring the `bootstrap`/`exec`
	 * pattern from #2677. The nested `secrets` branch is retained for Kamal
	 * parity and direct callers (MCP, internal tests) that don't go through
	 * LuCLI's picocli root.
	 */
	private any function $deploySecretsVerb(required struct opts, required array positional, required string sub) {
		// Secrets resolution defaults to the module's cwd-derived project
		// root — an explicit --projectRoot flag still wins. (Before this,
		// the CLIs fell back to expandPath("./"), which resolves against the
		// harness webroot rather than the user's project directory.)
		arguments.opts.projectRoot = arguments.opts.projectRoot ?: variables.projectRoot;
		switch (arguments.sub) {
			case "fetch-secrets":
				arguments.opts.keys = [];
				for (var fsi = 2; fsi <= arrayLen(arguments.positional); fsi++) arrayAppend(arguments.opts.keys, arguments.positional[fsi]);
				var fetchSecretsCli = new modules.wheels.services.deploy.cli.DeploySecretsCli();
				return fetchSecretsCli.fetch(arguments.opts);
			case "extract-secrets":
				arguments.opts.key = arrayLen(arguments.positional) >= 2 ? arguments.positional[2] : "";
				var extractSecretsCli = new modules.wheels.services.deploy.cli.DeploySecretsCli();
				return extractSecretsCli.extract(arguments.opts);
			case "print-secrets":
				var printSecretsCli = new modules.wheels.services.deploy.cli.DeploySecretsCli();
				return printSecretsCli.print(arguments.opts);
			case "secrets":
				if (arrayLen(arguments.positional) < 2) {
					throw(message = "wheels deploy secrets requires a verb (fetch/extract/print)");
				}
				var secVerb = arguments.positional[2];
				if (!listFindNoCase("fetch,extract,print", secVerb)) {
					throw(message = "Unknown wheels deploy secrets verb: " & secVerb);
				}
				if (secVerb == "fetch") {
					arguments.opts.keys = [];
					for (var si = 3; si <= arrayLen(arguments.positional); si++) arrayAppend(arguments.opts.keys, arguments.positional[si]);
				}
				if (secVerb == "extract") {
					arguments.opts.key = arrayLen(arguments.positional) >= 3 ? arguments.positional[3] : "";
				}
				var secCli = new modules.wheels.services.deploy.cli.DeploySecretsCli();
				return invoke(secCli, secVerb, [arguments.opts]);
		}
	}

	/**
	 * Build an SshPool seeded from the deploy.yml at `configPath`.
	 * Delegates to `SshPoolFactory.fromConfigPath` — see that CFC for the
	 * load, fallback, and tilde-expansion semantics.
	 */
	private any function $deployBuildSshPool(string configPath = "") {
		return new modules.wheels.services.deploy.lib.SshPoolFactory()
			.fromConfigPath(arguments.configPath);
	}

	private struct function $deployArgsToOptions(required array args) {
		// Delegates to a standalone parser CFC so the logic can be unit-tested
		// without instantiating Module.cfc (which requires the modules.BaseModule
		// mapping that only exists inside the LuCLI runtime). See issue #2674
		// and cli/lucli/services/deploy/cli/DeployArgsParser.cfc.
		return new modules.wheels.services.deploy.cli.DeployArgsParser().parse(arguments.args);
	}

	// ─────────────────────────────────────────────────
	//  packages — registry-backed package manager
	// ─────────────────────────────────────────────────

	// `add` is the documented install verb and `install` is an alias for it
	// (see the dispatch below). Older LuCLI runtimes intercepted the literal
	// `install` verb before it reached this module (#2713); the runtime the
	// CLI ships on now passes it through (#4206).
	// Kept out of the docblock below: `wheels packages --help` prints it.
	/**
	 * hint: Add, update, and list Wheels packages (`install` is an alias of `add`)
	 *
	 * Usage:
	 *   wheels packages list [--tag=<tag>]
	 *   wheels packages search <query>
	 *   wheels packages show <name>
	 *   wheels packages add <name>[@<version>] [--force]    (alias: install)
	 *   wheels packages update <name> --yes
	 *   wheels packages update --all --yes
	 *   wheels packages remove <name>
	 *   wheels packages registry refresh
	 *   wheels packages registry info
	 */
	public string function packages() {
		var coll = structuredArgs(arguments);
		var shortHelp = $takeShortHelp(coll);
		var parsed = packagesArgSpec().parse(shortHelp.coll);
		// `--help` is deliberately NOT in packagesArgSpec(): LuCLI's MCP server
		// intercepts ANY `help` key (even help=false, which clients send as the
		// schema default) and prints the global CLI help instead of running the
		// tool (#2963). Honour it here for in-process callers that pass it.
		var helpFlag = structKeyExists(coll, "help") && isSimpleValue(coll.help) && compareNoCase(toString(coll.help), "true") == 0;
		$consumeOfflineFlag(parsed.offline ? ["--offline"] : []);
		var sub = len(trim(parsed.subcommand)) ? trim(parsed.subcommand) : "list";
		var target = trim(parsed.target);
		// LuCLI delivers `--tag foo` (space form) as tag=true plus a
		// positional, so a bare --tag reaches us as the string "true".
		// Filtering on it would silently list nothing — fail loudly instead.
		if (compare(parsed.tag, "true") == 0) {
			throw(type = "Wheels.InvalidArguments", message = "--tag needs a value: wheels packages list --tag=<tag>");
		}
		var opts = {tag = parsed.tag, all = parsed.all, yes = parsed.yes, force = parsed.force};
		var positional = [sub];
		if (len(target)) {
			arrayAppend(positional, target);
		}

		// `--help` / `-h` short-circuits to a deterministic help string the
		// module owns directly. LuCLI's auto-introspected help previously
		// drifted from the real CLI surface (#2713). Owning the text here
		// guarantees `wheels packages help`, `wheels packages --help`, and
		// `wheels packages -h` all reach $packagesHelp().
		//
		// `-h` (as the verb or after it) is taken out by $takeShortHelp().
		if (helpFlag || shortHelp.help || sub == "help") {
			return $packagesHelp();
		}

		// A package update killed mid-swap leaves the package only as a hidden
		// backup; any packages command puts it back first (#3902).
		try {
			for (var note in new modules.wheels.services.packages.Installer().recoverInterruptedSwaps()) {
				out(note, "yellow");
			}
		} catch (any e) {
			out("Could not check vendor/ for an interrupted package update: #e.message#", "yellow");
		}

		return $dispatchPackages(sub, positional, opts);
	}

	/**
	 * Dispatch a `wheels packages` subcommand to the matching Packages CLI.
	 * opts is mutated in place (by struct reference) so the caller's options
	 * carry the resolved query/name/target before the CLI sees them.
	 */
	private any function $dispatchPackages(required string sub, required array positional, required struct opts) {
		switch (arguments.sub) {
			case "list":
				return $packagesMainCli().list(arguments.opts);
			case "search":
				arguments.opts.query = $packagesRequireArg(arguments.positional, "search requires a query: wheels packages search <query>");
				return $packagesMainCli().search(arguments.opts);
			case "show":
				arguments.opts.name = $packagesRequireArg(arguments.positional, "show requires a name: wheels packages show <name>");
				return $packagesMainCli().show(arguments.opts);
			case "install":
				// `install` is an alias of `add` on every path: the CLI
				// (older LuCLI runtimes intercepted the literal verb
				// before dispatch; #2713, #4206), the stdio MCP server
				// (`wheels mcp wheels`), scripted in-process clients and
				// the spec suite. `PackagesMainCli.install()` is the same
				// alias (#2729). Fall through to the `add` branch (same
				// validation, same error shape, same install behavior).
			case "add":
				arguments.opts.target = $packagesRequireArg(arguments.positional, "add requires a name: wheels packages add <name>[@<version>]");
				return $packagesMainCli().add(arguments.opts);
			case "update":
				arguments.opts.target = arrayLen(arguments.positional) >= 2 ? arguments.positional[2] : "";
				return $packagesMainCli().update(arguments.opts);
			case "remove":
				arguments.opts.target = $packagesRequireArg(arguments.positional, "remove requires a name: wheels packages remove <name>");
				return $packagesMainCli().remove(arguments.opts);
			case "registry":
				return $dispatchPackagesRegistry(arguments.positional, arguments.opts);
			default:
				throw(message="Unknown packages subcommand: #arguments.sub#. To install a package: wheels packages add <name>");
		}
	}

	/**
	 * Return a fresh PackagesMainCli for a single subcommand dispatch.
	 */
	private any function $packagesMainCli() {
		return new modules.wheels.services.packages.PackagesMainCli(projectRoot = variables.projectRoot);
	}

	/**
	 * Return positional[2] or throw the verb's missing-argument message.
	 */
	private string function $packagesRequireArg(required array positional, required string message) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message = arguments.message);
		}
		return arguments.positional[2];
	}

	/**
	 * Dispatch the `registry` sub-verb (refresh|info) to PackagesRegistryCli.
	 */
	private any function $dispatchPackagesRegistry(required array positional, required struct opts) {
		if (arrayLen(arguments.positional) < 2) {
			throw(message="wheels packages registry requires a verb (refresh or info)");
		}
		var regVerb = arguments.positional[2];
		if (!listFindNoCase("refresh,info", regVerb)) {
			throw(message="Unknown wheels packages registry verb: #regVerb#");
		}
		var regCli = new modules.wheels.services.packages.PackagesRegistryCli();
		return invoke(regCli, regVerb, [arguments.opts]);
	}

	// Hand-written help for `wheels packages`. Owned by the module rather than
	// auto-derived from picocli introspection because the auto-help drifted
	// from the real CLI surface (#2713).
	private string function $packagesHelp() {
		var nl = chr(10);
		var help = "Usage: wheels packages <subcommand> [options]" & nl;
		help &= "  Install, update, search, and list Wheels packages from the wheels-packages registry." & nl & nl;
		help &= "Subcommands:" & nl;
		help &= "  list [--tag=<tag>]                      List packages (optionally filtered by tag)" & nl;
		help &= "  search <query>                          Search package names, descriptions, and tags" & nl;
		help &= "  show <name>                             Show package details and compatible versions" & nl;
		help &= "  add <name>[@<version>] [--force]        Install a package into vendor/<name>/ (canonical)" & nl;
		help &= "  update <name> --yes                     Update an installed package" & nl;
		help &= "  update --all --yes                      Update every installed package" & nl;
		help &= "  remove <name> --yes                     Delete an installed package from vendor/" & nl;
		help &= "  registry refresh                        Bust the 24-hour registry cache" & nl;
		help &= "  registry info                           Show the registry URL and cache state" & nl;
		help &= "  help, --help, -h                        Show this help" & nl & nl;
		help &= "Note: `install` is an alias of `add`, so `wheels packages install <name>`" & nl;
		help &= "  works the same way." & nl & nl;
		help &= "Examples:" & nl;
		help &= "  wheels packages list" & nl;
		help &= "  wheels packages search ui" & nl;
		help &= "  wheels packages add wheels-basecoat" & nl;
		help &= "  wheels packages add wheels-basecoat@1.0.1" & nl;
		help &= "  wheels packages update --all --yes" & nl;
		help &= "  wheels packages remove wheels-basecoat" & nl;
		return help;
	}

	private array function $deployStripFlags(required array args) {
		var out = [];
		var n = arrayLen(arguments.args);
		var i = 1;
		while (i <= n) {
			var a = arguments.args[i];
			if (left(a, 2) == "--") {
				// Space-style flag with a value? Consume the value too.
				// Boolean flags take no value.
				var booleans = "--dry-run,--force,--confirm";
				if (!find("=", a) && !listFindNoCase(booleans, a) && i < n && left(arguments.args[i+1], 2) != "--") {
					i++; // consume value
				}
				i++;
				continue;
			}
			arrayAppend(out, a);
			i++;
		}
		return out;
	}

	// ─────────────────────────────────────────────────
	//  stats — Code statistics
	// ─────────────────────────────────────────────────

	/**
	 * hint: Show code statistics for your Wheels application
	 */
	public string function stats() {
		var verbose = parseVerboseFlag(structuredArgs(arguments));

		var svc = getService("stats");
		var data = svc.getStats();

		out("Code Statistics", "bold");
		out(repeatString("=", 70));

		// Header
		var fmt = "%-14s %6s %7s %10s %8s %7s";
		out(sprintf(fmt, "Category", "Files", "LOC", "Comments", "Blanks", "Total"));
		out(repeatString("-", 70));

		// Rows
		for (var cat in data.categories) {
			out(sprintf(fmt,
				cat.name,
				cat.files,
				cat.loc,
				cat.comments,
				cat.blanks,
				cat.total
			));
		}

		out(repeatString("-", 70));
		out(sprintf(fmt,
			"Total",
			data.totals.files,
			data.totals.loc,
			data.totals.comments,
			data.totals.blanks,
			data.totals.total
		));
		out("");
		out("Code-to-test ratio: 1:#data.codeToTestRatio#");
		out("Average lines/file: #data.avgLinesPerFile#");

		if (verbose && arrayLen(data.topFiles)) {
			out("");
			out("Top 10 Largest Files:", "bold");
			for (var f in data.topFiles) {
				out("  #f.lines# lines  #f.path#");
			}
		}

		return "";
	}

	// ─────────────────────────────────────────────────
	//  notes — Code annotations
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels notes` arguments. Named-only (no positional), so the legacy
	 * getArgs() arg1-gate dropped --annotations / --custom entirely; ArgSpec
	 * consumes them directly.
	 */
	private struct function parseNotesArgs(required struct coll) {
		var parsed = notesArgSpec().parse(arguments.coll);
		// Markers are matched as words in a regex, so a marker that isn't a word
		// ("." matched every character) is refused rather than escaped (#3893).
		for (var marker in listToArray(parsed.annotations & "," & parsed.custom)) {
			if (!reFind("^[A-Za-z][A-Za-z0-9_-]*$", trim(marker))) {
				throw(
					type = "Wheels.InvalidArguments",
					message = "wheels notes: annotation marker '#trim(marker)#' is not a word. Markers are letters, digits, '_' and '-' (e.g. TODO,FIXME,HACK)."
				);
			}
		}
		return { annotations = parsed.annotations, custom = parsed.custom };
	}

	/**
	 * hint: Extract TODO, FIXME, and other annotations from your codebase
	 */
	public string function notes() {
		var opts = parseNotesArgs(structuredArgs(arguments));
		var annotations = opts.annotations;
		var custom = opts.custom;

		var svc = getService("stats");
		var data = svc.getNotes(annotations, custom);

		if (data.total == 0) {
			out("No annotations found.", "green");
			return "";
		}

		for (var aType in data.types) {
			var items = data.annotations[aType];
			if (!arrayLen(items)) continue;

			out("#aType# (#arrayLen(items)#):", "yellow");
			for (var item in items) {
				var desc = len(item.text) ? " -- #item.text#" : "";
				out("  #item.file#:#item.line##desc#");
			}
			out("");
		}

		// Summary line
		var parts = [];
		for (var aType in data.types) {
			var count = arrayLen(data.annotations[aType]);
			if (count) arrayAppend(parts, "#count# #aType#");
		}
		out("Summary: #data.total# annotations (#arrayToList(parts, ', ')#)", "cyan");

		return "";
	}

	// ─────────────────────────────────────────────────
	//  db — Database management
	// ─────────────────────────────────────────────────

	/**
	 * hint: Database management commands (reset, status, version)
	 */
	public string function db() {
		var opts = dbArgSpec().parse(structuredArgs(arguments));
		$consumeOfflineFlag(opts.offline ? ["--offline"] : []);

		if (!len(trim(opts.subcommand))) {
			out("Usage: wheels db <command>", "yellow");
			out("");
			out("Commands:", "bold");
			out("  reset    Run pending migrations and reseed the database");
			out("  status   Show migration status (applied vs pending)");
			out("  version  Show current database schema version");
			out("");
			out("Examples:", "bold");
			out("  wheels db reset");
			out("  wheels db reset --skip-seed");
			out("  wheels db status");
			out("  wheels db status --pending");
			out("  wheels db version --detailed");
			$refuse("wheels db: missing required arguments. Usage: wheels db <command>");
		}

		var subcommand = lCase(trim(opts.subcommand));

		switch (subcommand) {
			case "reset":
				return dbReset(opts);
			case "status":
				return dbStatus(opts);
			case "version":
				return dbVersion(opts);
		}
		// Unreachable: dbArgSpec()'s choices reject any other subcommand in parse().
		return "";
	}

	// ─────────────────────────────────────────────────
	//  jobs — Background job worker
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels jobs` arguments. Public ONLY so JobsCommandSpec can
	 * unit-test the parse/validation surface directly (the cli/CLAUDE.md
	 * "public for specs" carve-out) — the mcpHiddenTools() structural
	 * $-prefix sweep keeps it off the MCP surface. Validation happens here,
	 * before any server detection, so a bad flag yields a usage error
	 * instead of a misleading "no server" diagnostic.
	 */
	public struct function $parseJobsArgs(required struct coll) {
		var parsed = jobsArgSpec().parse(arguments.coll);
		var opts = {
			action = lCase(trim(parsed.action)),
			queue = trim(parsed.queue),
			interval = parsed.interval,
			maxJobs = parsed["max-jobs"],
			stopWhenEmpty = parsed["stop-when-empty"],
			quiet = parsed.quiet,
			jobTimeout = parsed["job-timeout"],
			format = lCase(trim(parsed.format)),
			job = trim(parsed.job),
			data = trim(parsed.data),
			priority = trim(parsed.priority),
			"in" = trim(parsed["in"]),
			at = trim(parsed.at),
			wait = $jobsWaitSeconds(trim(parsed.wait)),
			expires = parsed.expires,
			force = parsed.force,
			attempts = parsed.attempts
		};
		if (!len(opts.action)) {
			opts.action = "status";
		}
		if (opts.interval <= 0) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "--interval must be a positive number of seconds."
			);
		}
		if (opts.maxJobs < 0) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "--max-jobs must be zero (unlimited) or a positive number."
			);
		}
		// `--wait 30` (a space, not =) reaches here as a bare --wait plus a stray positional "30",
		// which would silently mean the 600-second default. Refuse it instead of guessing.
		if (listFindNoCase("drain,resume", opts.action) && len(opts.job)) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "wheels jobs #opts.action# takes no value '#opts.job#'. For a wait limit write --wait=<seconds>, with an equals sign."
			);
		}
		if (opts.jobTimeout < 0) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "--job-timeout must be zero (each job's own timeout) or a positive number of seconds."
			);
		}
		if (opts.expires < 0) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "--expires must be zero (until resumed) or a positive number of seconds."
			);
		}
		if (!listFindNoCase("table,json", opts.format)) {
			throw(
				type = "Wheels.InvalidArguments",
				message = "Unknown --format '#opts.format#'. Valid formats: table, json."
			);
		}
		return opts;
	}

	/**
	 * hint: Background job queue — `work` runs a long-lived worker loop, `status` prints per-queue counts and this server's running jobs, cap and drain (--format=json for machines), `enqueue <JobName>` adds a job now or after a delay, `drain [--wait]` stops this server starting new jobs (for deploys) and `resume` lifts it, `tick` runs one round (for cron/systemd timers), `install` writes a migration that creates the job tables. retry/purge/monitor are tracked follow-ups (issue 3090).
	 */
	public string function jobs() {
		var opts = $parseJobsArgs(structuredArgs(arguments));

		switch (opts.action) {
			case "work":
				return runJobsWork(opts);
			case "status":
				return runJobsStatus(opts);
			case "enqueue":
				return runJobsEnqueue(opts);
			case "drain":
				return runJobsDrain(opts);
			case "resume":
				return runJobsResume(opts);
			case "tick":
				return runJobsTick(opts);
			case "install":
				return runJobsInstall(opts);
			// The framework bridge (vendor/wheels/public/views/cli.cfm) already
			// implements jobsRetry/jobsPurge/jobsMonitor — the CLI verbs are
			// deliberate follow-ups tracked in ##3090. Fail loudly with the
			// programmatic equivalent instead of pretending the verb exists.
			case "retry":
			case "purge":
			case "monitor":
				out("'wheels jobs #opts.action#' is not implemented yet (tracked in issue ##3090).", "red");
				out("Until it ships, drive it programmatically on the running app:", "yellow");
				out("  retry:   (new wheels.Job()).retryFailed(queue=""..."")", "yellow");
				out("  purge:   (new wheels.Job()).purgeCompleted(days=7, queue=""..."")", "yellow");
				out("  monitor: poll `wheels jobs status --format=json` on an interval", "yellow");
				throw(
					type = "Wheels.InvalidArguments",
					message = "'wheels jobs #opts.action#' is not implemented yet — see https://github.com/wheels-dev/wheels/issues/3090"
				);
			default:
				out("Unknown jobs action: #opts.action#", "red");
				out("Usage: wheels jobs [work|status|enqueue <JobName>|drain|resume|tick|install [--force] [--attempts]] [--queue=<names>] [--interval=<seconds>] [--max-jobs=<n>] [--stop-when-empty] [--quiet] [--job-timeout=<seconds>] [--wait[=<seconds>]] [--expires=<seconds>] [--format=table|json]");
				throw(type = "Wheels.InvalidArguments", message = "Unknown jobs action: #opts.action#");
		}
	}

	/**
	 * Long-lived worker loop: poll the framework's jobsProcessNext bridge
	 * command, which claims and runs one pending job per call (optimistic
	 * locking — safe to run several workers in parallel). Processing jobs
	 * mutates application data, so this is write-side: strict server
	 * identity (##2878) and POST + reload password (SEC-4 mutation gate).
	 */
	private string function runJobsWork(required struct opts) {
		var serverPort = $requireOwnRunningServer([
			"The job worker requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		var workUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=jobsProcessNext&format=json";
		if (len(arguments.opts.queue)) {
			workUrl &= "&queues=" & urlEncodedFormat(arguments.opts.queue);
		}
		// Without --job-timeout the server runs each job with its own class's timeout.
		if (arguments.opts.jobTimeout > 0) {
			workUrl &= "&timeout=" & arguments.opts.jobTimeout;
		}

		out("Wheels Job Worker", "cyan");
		out("Queues: " & (len(arguments.opts.queue) ? arguments.opts.queue : "all"));
		out("Poll interval: #arguments.opts.interval#s");
		out("Job timeout: " & (arguments.opts.jobTimeout > 0 ? "each job's own, capped at #arguments.opts.jobTimeout#s" : "each job's own timeout"));
		if (arguments.opts.maxJobs > 0) {
			out("Max jobs: #arguments.opts.maxJobs#");
		}
		if (arguments.opts.stopWhenEmpty) {
			out("Stops when no job is ready to run");
		}
		out("Press Ctrl+C to stop");
		out("");

		var counters = {processed = 0, failed = 0};
		while (true) {
			var httpResult = "";
			try {
				httpResult = makeBridgePost(workUrl);
			} catch (any httpErr) {
				// Connection loss is fatal: the worker exits non-zero so a
				// process supervisor (systemd, Docker restart policy) brings
				// it back once the server is reachable again, instead of the
				// worker spinning silently against a dead port.
				throw(
					type    = "Wheels.Cli.CommandFailed",
					message = "Job worker lost its connection to the server: #httpErr.message#",
					detail  = httpErr.detail ?: ""
				);
			}

			// parseCliResponse throws Wheels.Cli.CommandFailed when the bridge
			// rejects the request (e.g. the mutation gate's reload-password or
			// loopback checks) — permanent conditions, so the worker exits
			// non-zero instead of retrying forever.
			var result = parseCliResponse(httpResult, "Jobs work");
			var jobResult = structKeyExists(result, "jobResult") && isStruct(result.jobResult)
				? result.jobResult
				: {skipped = true};
			var idle = jobResult.skipped ?: true;

			if (idle) {
				// Queue empty — wait for the next poll below.
			} else if (jobResult.success ?: false) {
				counters.processed++;
				if (!arguments.opts.quiet) {
					out("[#timeFormat(now(), "HH:mm:ss")#] Completed: #jobResult.jobClass# (#jobResult.jobId#)", "green");
				}
			} else {
				// The job itself failed — the framework already scheduled the
				// retry (with backoff) or marked it failed; the worker keeps
				// draining.
				counters.failed++;
				var errorMessage = len(jobResult.error ?: "") ? jobResult.error : "Unknown error";
				out("[#timeFormat(now(), "HH:mm:ss")#] Failed: #jobResult.jobClass# - #errorMessage#", "red");
			}

			if (arguments.opts.maxJobs > 0 && (counters.processed + counters.failed) >= arguments.opts.maxJobs) {
				return $jobsWorkStop("Reached max jobs limit (#arguments.opts.maxJobs#). Shutting down.", counters);
			}
			// --stop-when-empty: an idle poll means nothing is ready to run, so
			// a cron or CI batch is done. Without it the worker waits for more,
			// which is what a supervised long-lived worker wants.
			if (idle && arguments.opts.stopWhenEmpty) {
				return $jobsWorkStop("No job ready to run. Shutting down.", counters);
			}

			// Only sleep when the queue was empty — back-to-back pending jobs
			// drain immediately. Failed jobs are rescheduled with future runAt
			// timestamps, so an immediate re-poll cannot hot-loop on them.
			if (idle) {
				sleep(arguments.opts.interval * 1000);
			}
		}
	}

	/**
	 * `wheels jobs install`: write app/migrator/migrations/<timestamp>_CreateWheelsJobTables.cfc,
	 * the migration that creates the job tables (or tops up the ones Wheels already created), so a
	 * multi-server app applies the jobs schema once, under migration control. The source comes from
	 * the running app (wheels.JobSchema) so it matches what auto-create builds; nothing touches the
	 * database until `wheels migrate latest`.
	 */
	private string function runJobsInstall(required struct opts) {
		var serverPort = $requireRunningServer(
			hints = ["Start one with: wheels start (the migration is generated from the app's own framework version)"]
		);
		var httpResult = "";
		try {
			httpResult = makeHttpRequest("#$serverUrlBase(serverPort)#/wheels/cli?command=jobsInstallSource&format=json" & (arguments.opts.attempts ? "&attempts=true" : ""));
		} catch (any httpErr) {
			throw(
				type    = "Wheels.Cli.CommandFailed",
				message = "Jobs install failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}
		var result = parseCliResponse(httpResult, "Jobs install");
		if (!len(result.source ?: "")) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Jobs install: the server returned no migration source.");
		}

		var migrationDir = variables.projectRoot & "/app/migrator/migrations";
		$ensureProjectDirectory(migrationDir);
		var existing = directoryList(migrationDir, false, "name", "*_#result.migrationName#.cfc");
		var fileName = "";
		if (arrayLen(existing)) {
			if (!arguments.opts.force) {
				out("The jobs migration already exists: app/migrator/migrations/#existing[1]#", "yellow");
				out("Run it with: wheels migrate latest. To rewrite it from this framework version, pass --force.");
				return "";
			}
			// Same file name, so a migration that already ran keeps its version.
			fileName = existing[1];
		} else {
			fileName = getService("helpers").generateMigrationTimestamp() & "_" & result.migrationName & ".cfc";
		}
		fileWrite(migrationDir & "/" & fileName, result.source);

		out("Wrote app/migrator/migrations/#fileName#", "green");
		out("");
		out("Next:");
		out("  1. Review it, then apply it: wheels migrate latest");
		out("     It creates the job tables, or adds what existing ones are missing.");
		out("  2. In config/settings.cfm: set(jobsAutoCreateTables = false)");
		out("     so servers never change the job tables at startup.");
		if (arguments.opts.attempts) {
			out("  3. To record one row per job attempt, also set(jobsAttemptHistory = true)");
			out("     The migration includes the opt-in wheels_job_attempts table.");
		}
		return "";
	}

	/**
	 * Print why the worker loop is ending, plus its counts, and return "" for
	 * runJobsWork() to return.
	 */
	private string function $jobsWorkStop(required string reason, required struct counters) {
		out("");
		out(arguments.reason, "green");
		out("Processed: #arguments.counters.processed# | Failed: #arguments.counters.failed#");
		return "";
	}

	/**
	 * `wheels jobs enqueue <JobName>`: add a job to the queue, now or after a delay
	 * (--in seconds, or --at a time). Everything that can be checked here is
	 * checked before the server call; --at becomes a delay in seconds, so the
	 * server never parses a date. The framework's jobsEnqueue command allowlists
	 * the class. Enqueueing writes a row, so this is write-side: strict server
	 * identity and POST + reload password, like `jobs work`.
	 */
	private string function runJobsEnqueue(required struct opts) {
		var usage = "Usage: wheels jobs enqueue <JobName> [--data=<JSON object>] [--queue=<name>] [--priority=<n>] [--in=<seconds> | --at=<ISO 8601 time>]";
		if (!len(arguments.opts.job)) {
			$refuse("Missing the job to enqueue. " & usage);
		}
		if (len(arguments.opts.data)) {
			var parsedData = isJSON(arguments.opts.data) ? deserializeJSON(arguments.opts.data) : "";
			if (!isStruct(parsedData)) {
				$refuse("--data must be a JSON object, like {""userId"":42}.");
			}
		}
		if (len(arguments.opts.priority) && !reFind("^-?[0-9]+$", arguments.opts.priority)) {
			$refuse("--priority must be a whole number.");
		}
		if (len(arguments.opts["in"]) && len(arguments.opts.at)) {
			$refuse("Use either --in or --at, not both.");
		}
		var delay = 0;
		if (len(arguments.opts["in"])) {
			if (!reFind("^[0-9]+$", arguments.opts["in"])) {
				$refuse("--in must be zero or a positive whole number of seconds.");
			}
			delay = val(arguments.opts["in"]);
		} else if (len(arguments.opts.at)) {
			delay = $jobsDelayUntil(arguments.opts.at, getTickCount());
		}

		var serverPort = $requireOwnRunningServer([
			"Enqueueing a job requires a running server bound to this project.",
			"Start this project's own server with: wheels start"
		]);
		var enqueueUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=jobsEnqueue&format=json&job=#URLEncodedFormat(arguments.opts.job)#"
			& (len(arguments.opts.data) ? "&data=" & URLEncodedFormat(arguments.opts.data) : "")
			& (len(arguments.opts.queue) ? "&queue=" & URLEncodedFormat(arguments.opts.queue) : "")
			& (len(arguments.opts.priority) ? "&priority=" & arguments.opts.priority : "")
			& (delay > 0 ? "&delaySeconds=" & delay : "");

		var httpResult = "";
		try {
			httpResult = makeBridgePost(enqueueUrl);
		} catch (any httpErr) {
			throw(type = "Wheels.JobEnqueueFailed", message = "Enqueue failed (connection error): #httpErr.message#");
		}
		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {success: false, message: "Invalid response from the server."};
		if (!(parsed.success ?: false) || !isStruct(parsed.job ?: "")) {
			// Self-contained: the thrown message is all the caller may see.
			throw(type = "Wheels.JobEnqueueFailed", message = "Enqueue failed: " & (parsed.message ?: "no reason given."));
		}

		var job = parsed.job;
		if (arguments.opts.format == "json") {
			out(serializeJSON(job));
			return "";
		}
		var when = delay > 0
			? "runs in #delay# seconds (#dateTimeFormat(dateAdd("s", delay, now()), "yyyy-mm-dd HH:nn:ss")# local time)"
			: "runs now";
		out("Enqueued #job.jobClass# (#job.id#) on queue #job.queue#, #when#.", "green");
		out("A worker picks it up: wheels jobs work");
		return "";
	}

	/**
	 * Seconds from `nowMs` (epoch milliseconds) until an ISO 8601 time: with a Z or
	 * an offset it is read in that offset, without one in this machine's local time
	 * ("2026-10-05T14:30", "2026-10-05 14:30:00"). Refuses an unreadable or past
	 * time. Public for specs ($-prefixed, so hidden from MCP).
	 */
	public numeric function $jobsDelayUntil(required string at, required numeric nowMs) {
		var text = trim(arguments.at);
		var epochMs = $parseIsoInstantMs(text);
		if (epochMs < 0) {
			$refuse("Can't read --at '#text#': use an ISO 8601 time like 2026-10-05T14:30:00Z, 2026-10-05T16:30:00+02:00, or 2026-10-05 14:30 for local time.");
		}
		var delayMs = epochMs - arguments.nowMs;
		if (delayMs <= 0) {
			$refuse("--at #text# is in the past. Leave out --in and --at to run the job now.");
		}
		return ceiling(delayMs / 1000);
	}

	/**
	 * Epoch milliseconds for an ISO 8601 time (see $jobsDelayUntil), or -1.
	 */
	private numeric function $parseIsoInstantMs(required string text) {
		try {
			if (reFind("(Z|[+-][0-9]{2}:[0-9]{2})$", arguments.text)) {
				return createObject("java", "java.time.OffsetDateTime").parse(arguments.text).toInstant().toEpochMilli();
			}
			var local8601 = replace(arguments.text, " ", "T");
			if (reFind("T[0-9]{2}:[0-9]{2}$", local8601)) {
				local8601 &= ":00";
			}
			return createObject("java", "java.time.LocalDateTime").parse(local8601)
				.atZone(createObject("java", "java.time.ZoneId").systemDefault())
				.toInstant()
				.toEpochMilli();
		} catch (any e) {
			return -1;
		}
	}

	/**
	 * One-shot queue snapshot via the read-only jobsStatus bridge command.
	 */
	private string function runJobsStatus(required struct opts) {
		var serverPort = $requireRunningServer(
			hints = ["Start one with: wheels start"]
		);

		var statusUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=jobsStatus&format=json";
		if (len(arguments.opts.queue)) {
			statusUrl &= "&queue=" & urlEncodedFormat(arguments.opts.queue);
		}

		var httpResult = "";
		try {
			httpResult = makeHttpRequest(statusUrl);
		} catch (any httpErr) {
			throw(
				type    = "Wheels.Cli.CommandFailed",
				message = "Jobs status failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}

		var result = parseCliResponse(httpResult, "Jobs status");
		var stats = structKeyExists(result, "stats") && isStruct(result.stats) ? result.stats : {};

		var host = structKeyExists(result, "host") && isStruct(result.host) ? result.host : {};

		if (arguments.opts.format == "json") {
			var payload = duplicate(stats);
			if (!structIsEmpty(host)) {
				payload.host = host;
			}
			out(serializeJSON(payload));
			return "";
		}

		out("Job Queue Status", "cyan");
		out($formatJobsStatusTable(stats));
		if (!structIsEmpty(host)) {
			out($formatJobsHostLine(host));
		}
		return "";
	}

	/**
	 * `wheels jobs drain`: this server starts no new jobs (deploys). With --wait, keep polling
	 * until it has no running jobs, so the deploy can stop it safely; refuse (non-zero exit) if
	 * jobs are still running when the wait runs out.
	 */
	private string function runJobsDrain(required struct opts) {
		var serverPort = $requireOwnRunningServer([
			"Draining needs this project's running server.",
			"Start it with: wheels start"
		]);
		var base = $serverUrlBase(serverPort);
		var httpResult = "";
		try {
			httpResult = makeBridgePost("#base#/wheels/cli?command=jobsDrain&format=json&expiresInSeconds=#int(arguments.opts.expires)#");
		} catch (any httpErr) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Drain failed (connection error): #httpErr.message#");
		}
		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {success: false, message: "Invalid response from the server."};
		if (!(parsed.success ?: false) || !isStruct(parsed.host ?: "")) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Drain failed: " & (parsed.message ?: "no reason given."));
		}
		var host = parsed.host;
		if (arguments.opts.wait > 0) {
			host = $jobsWaitForDrain(base = base, host = host, waitSeconds = arguments.opts.wait);
		}
		if (arguments.opts.format == "json") {
			out(serializeJSON(host));
			return "";
		}
		out("Draining #host.host#: no new jobs will start there.", "green");
		out($formatJobsHostLine(host));
		if (arguments.opts.wait > 0) {
			out("No jobs are running on #host.host#; it is safe to stop.", "green");
		} else {
			out("Resume with: wheels jobs resume");
		}
		return "";
	}

	/**
	 * `wheels jobs tick`: one JobRunner.tick() on this project's running server, for a cron job
	 * or systemd timer that runs jobs without a long-lived worker. Mutating, so it goes through
	 * the bridge's POST + reload-password gate like `work`.
	 */
	private string function runJobsTick(required struct opts) {
		var serverPort = $requireOwnRunningServer([
			"A tick needs this project's running server.",
			"Start it with: wheels start"
		]);
		var httpResult = "";
		try {
			httpResult = makeBridgePost("#$serverUrlBase(serverPort)#/wheels/cli?command=jobsTick&format=json");
		} catch (any httpErr) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Tick failed (connection error): #httpErr.message#");
		}
		var result = parseCliResponse(httpResult, "Jobs tick");
		var tick = isStruct(result.tick ?: "") ? result.tick : {};
		if (arguments.opts.format == "json") {
			out(serializeJSON(tick));
			return "";
		}
		out("Tick on #tick.host ?: '?'#: processed #tick.processed ?: 0#, failed #tick.failed ?: 0#, reaped #tick.reaped ?: 0#" & ((tick.draining ?: false) ? " (draining)" : "") & ((tick.capped ?: false) ? " (at the per-host cap)" : ""));
		return "";
	}

	/**
	 * `wheels jobs resume`: this server starts jobs again.
	 */
	private string function runJobsResume(required struct opts) {
		var serverPort = $requireOwnRunningServer([
			"Resuming needs this project's running server.",
			"Start it with: wheels start"
		]);
		var httpResult = "";
		try {
			httpResult = makeBridgePost("#$serverUrlBase(serverPort)#/wheels/cli?command=jobsResume&format=json");
		} catch (any httpErr) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Resume failed (connection error): #httpErr.message#");
		}
		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {success: false, message: "Invalid response from the server."};
		if (!(parsed.success ?: false) || !isStruct(parsed.host ?: "")) {
			throw(type = "Wheels.Cli.CommandFailed", message = "Resume failed: " & (parsed.message ?: "no reason given."));
		}
		if (arguments.opts.format == "json") {
			out(serializeJSON(parsed.host));
			return "";
		}
		out("Resumed #parsed.host.host#: it starts jobs again.", "green");
		out($formatJobsHostLine(parsed.host));
		return "";
	}

	/**
	 * Poll this server's job state until nothing is running, checking every 2 seconds for up
	 * to waitSeconds. Returns the last state; throws Wheels.JobsDrainTimeout when jobs are
	 * still running at the limit. Public for specs ($-prefixed, so hidden from MCP).
	 */
	public struct function $jobsWaitForDrain(required string base, required struct host, required numeric waitSeconds) {
		var state = arguments.host;
		var pollSeconds = 2;
		var polls = ceiling(arguments.waitSeconds / pollSeconds);
		for (var poll = 0; poll <= polls; poll++) {
			if (val(state.running ?: 0) <= 0) {
				return state;
			}
			if (poll == polls) {
				break;
			}
			out("Waiting for #state.running# running job(s) on #state.host# to finish...");
			$jobsPause(pollSeconds);
			var httpResult = makeHttpRequest("#arguments.base#/wheels/cli?command=jobsHostStatus&format=json");
			var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {};
			if (isStruct(parsed.host ?: "")) {
				state = parsed.host;
			}
		}
		throw(
			type = "Wheels.JobsDrainTimeout",
			message = "#state.host# is draining, but #state.running# job(s) were still running after #arguments.waitSeconds# seconds.",
			detail = "Don't stop the server yet: wait longer (--wait=<seconds>), or check the jobs with: wheels jobs status"
		);
	}

	/**
	 * --wait's value in seconds: "" = don't wait, a bare --wait = 600, a number = that many.
	 * Public for specs ($-prefixed, so hidden from MCP).
	 */
	public numeric function $jobsWaitSeconds(required string wait) {
		if (!len(arguments.wait) || arguments.wait == "false") {
			return 0;
		}
		if (arguments.wait == "true") {
			return 600;
		}
		if (!reFind("^[0-9]+$", arguments.wait)) {
			throw(type = "Wheels.InvalidArguments", message = "--wait must be a whole number of seconds (or just --wait for up to 600).");
		}
		return val(arguments.wait);
	}

	/**
	 * Pause between drain polls. Its own method so specs can skip the wait.
	 */
	public void function $jobsPause(required numeric seconds) {
		sleep(arguments.seconds * 1000);
	}

	/**
	 * One line describing this server's job state, from JobRunner.status(). Public for specs.
	 */
	public string function $formatJobsHostLine(required struct host) {
		var hostName = arguments.host.host ?: "";
		var running = val(arguments.host.running ?: 0);
		var cap = val(arguments.host.maxConcurrent ?: 0) > 0 ? arguments.host.maxConcurrent : "no cap";
		var line = "Host #hostName#: #running# running, max #cap#";
		if (arguments.host.draining ?: false) {
			var expires = len(arguments.host.drainExpiresAt ?: "") ? " until #arguments.host.drainExpiresAt#" : " until resumed";
			line &= ", draining#expires#";
		}
		return line;
	}

	/**
	 * Render JobWorker.getStats() output ({queues: {name: counts}, totals:
	 * counts}) as a fixed-width table. Public ONLY so JobsCommandSpec can
	 * unit-test the rendering without a running server (the cli/CLAUDE.md
	 * "public for specs" carve-out) — the mcpHiddenTools() structural
	 * $-prefix sweep keeps it off the MCP surface. Defensive against partial
	 * payloads: the input is deserialized JSON from the bridge. Queue names
	 * are sorted — struct iteration order is not insertion order at scale.
	 */
	public string function $formatJobsStatusTable(required struct stats) {
		var nl = chr(10);
		var queues = structKeyExists(arguments.stats, "queues") && isStruct(arguments.stats.queues)
			? arguments.stats.queues
			: {};
		var totals = structKeyExists(arguments.stats, "totals") && isStruct(arguments.stats.totals)
			? arguments.stats.totals
			: {};

		if (structIsEmpty(queues)) {
			return "No jobs found.";
		}

		var header = "| " & $padJobsColumn("Queue", 20) & " | " & $padJobsColumn("Pending", 10) & " | "
			& $padJobsColumn("Processing", 12) & " | " & $padJobsColumn("Completed", 12) & " | "
			& $padJobsColumn("Failed", 10) & " | " & $padJobsColumn("Total", 10) & " |";
		var separator = repeatString("-", len(header));
		var lines = [separator, header, separator];

		var queueNames = structKeyArray(queues);
		arraySort(queueNames, "textnocase");
		for (var queueName in queueNames) {
			var rowCounts = isStruct(queues[queueName]) ? queues[queueName] : {};
			arrayAppend(lines, $jobsStatusRow(queueName, rowCounts));
		}
		arrayAppend(lines, separator);
		arrayAppend(lines, $jobsStatusRow("TOTAL", totals));
		arrayAppend(lines, separator);

		return arrayToList(lines, nl);
	}

	private string function $jobsStatusRow(required string label, required struct counts) {
		return "| " & $padJobsColumn(arguments.label, 20) & " | "
			& $padJobsColumn(arguments.counts.pending ?: 0, 10) & " | "
			& $padJobsColumn(arguments.counts.processing ?: 0, 12) & " | "
			& $padJobsColumn(arguments.counts.completed ?: 0, 12) & " | "
			& $padJobsColumn(arguments.counts.failed ?: 0, 10) & " | "
			& $padJobsColumn(arguments.counts.total ?: 0, 10) & " |";
	}

	private string function $padJobsColumn(required any value, required numeric width) {
		var str = toString(arguments.value);
		if (len(str) >= arguments.width) {
			return left(str, arguments.width);
		}
		return str & repeatString(" ", arguments.width - len(str));
	}

	// ─────────────────────────────────────────────────
	//  upgrade — Upgrade assistance
	// ─────────────────────────────────────────────────

	/**
	 * Parse `wheels upgrade` arguments. The `subcommand` positional selects
	 * the mode: `check` runs the read-only scan, `apply` performs the
	 * framework swap, `help` prints usage, and "" (bare) prints the usage
	 * steer — the destructive path always requires the explicit verb.
	 * `--to=<version>` selects the target. The `saw*` fields drive the
	 * apply-mode refusals and the "did you mean" nudges; they match both
	 * `--x` and `--x=value` (LuCLI maps a bare `--x` to x=true and `--x=v`
	 * to x=v — either way the key exists).
	 *
	 * The MCP surface (#2963) advertises `subcommand` as a named property,
	 * so accept it by name as well as positionally — a tool call sending
	 * {subcommand: "check"} must never fall through to another verb just
	 * because no arg1 key exists.
	 */
	private struct function parseUpgradeArgs(required struct coll) {
		var shortHelp = $takeShortHelp(arguments.coll);
		var parsed = upgradeArgSpec().parse(shortHelp.coll);

		// The verb comes ONLY from parse(), which validated it against the
		// choices. The old by-name fallback re-read coll.subcommand after
		// validation, so {arg1: "", subcommand: "bogus"} reached apply (#2963).
		// ArgSpec binds a named subcommand itself now; re-check the value that
		// is actually dispatched anyway, since apply swaps vendor/wheels/.
		var sub = lCase(trim(parsed.subcommand));
		if (len(sub) && !arrayFindNoCase(upgradeArgSpec().choicesFor("subcommand"), sub)) {
			throw(type = "Wheels.InvalidArguments", message = "Invalid value '#sub#' for subcommand. Valid values: check, apply, help.");
		}

		// --nobackup is the documented spelling, but LuCLI normalizes the
		// conventional negation `--no-backup` to backup=false — honor both.
		var doBackup = !parsed.nobackup;
		if (structKeyExists(arguments.coll, "backup") && isSimpleValue(arguments.coll.backup) && compareNoCase(toString(arguments.coll.backup), "false") == 0) {
			doBackup = false;
		}

		return {
			subcommand = sub,
			isCheck = sub == "check",
			isApply = sub == "apply",
			wantsHelp = sub == "help" || shortHelp.help
				|| (structKeyExists(arguments.coll, "help") && isSimpleValue(arguments.coll.help) && arguments.coll.help == "true")
				|| (structKeyExists(arguments.coll, "h") && isSimpleValue(arguments.coll.h) && arguments.coll.h == "true"),
			targetVersion = parsed.to,
			format = parsed.format,
			// #2963: --strict escalates advisory findings to a hard failure
			// (throws Wheels.UpgradeCheckFailed) so CI can gate on opt-in
			// recommendations, not just breaking changes. Mirrors Django
			// --fail-level WARNING / Mix --warnings-as-errors.
			strict = parsed.strict,
			offline = parsed.offline,
			doBackup = doBackup,
			allowDowngrade = parsed["allow-downgrade"],
			// "Passed" means a real value, not key presence: MCP clients send
			// schema defaults, so apply {strict: false} was refused as
			// "--strict is not supported by the apply verb" (#2963).
			sawTo = len(trim(parsed.to)) > 0,
			// --dry-run is not declared (neither verb supports it), so ANY value
			// except an explicit false counts as passed and is refused on apply:
			// `--dry-run=1` read as "not passed" reached the swap.
			sawDryRun = structKeyExists(arguments.coll, "dry-run")
				&& !(isSimpleValue(arguments.coll["dry-run"]) && compareNoCase(trim(toString(arguments.coll["dry-run"])), "false") == 0),
			sawStrict = parsed.strict,
			sawFormat = len(trim(parsed.format)) > 0
		};
	}

	// `wheels upgrade apply` performs the framework swap (#3035): it
	// replaces the app's vendor/wheels/ with the framework bundled inside
	// the installed CLI, parking the old copy at .wheels/backups/wheels.bak-<timestamp>/
	// (outside vendor/) unless --nobackup. Recovery is a single mv (announced, with the exact
	// backup path, before anything is touched). Only the CLI's bundled
	// framework is available as a source for now — pair it with your package
	// manager (`brew upgrade wheels`, `brew install wheels-be`, `scoop update
	// wheels`) to choose what gets bundled. Downloading arbitrary --to=
	// targets is the planned follow-up.
	//
	// Bare `wheels upgrade` deliberately does nothing: it prints concise
	// usage steering at the two verbs and exits 0. Destructive commands
	// deserve an explicit verb, and MCP clients calling wheels_upgrade with
	// {} must never mutate — requiring `apply` fixes that transport-
	// independently, and exit 0 matches the pre-apply-mode bare behavior so
	// existing CI invocations see usage text, not a new failure.
	//
	// `wheels upgrade check` keeps the read-only scan: it reports code paths
	// that will break against a target framework version without modifying
	// any files. Breaking findings throw Wheels.UpgradeCheckFailed after the
	// report is printed, so the command exits non-zero and can gate CI.
	// --strict escalates advisory findings the same way, and so does a failed
	// latest-release lookup when no --to= is given. (--dry-run is not
	// supported — `check` is the preview.)
	// Kept out of the docblock below: `wheels upgrade --help` prints it.
	/**
	 * hint: Upgrade the Wheels framework in your app (vendor/wheels/) — `check` scans for breaking changes (read-only), `apply` performs the swap
	 *
	 * Examples:
	 *   wheels upgrade apply                       - apply the swap, with backup
	 *   wheels upgrade apply --nobackup            - apply without the backup
	 *   wheels upgrade apply --allow-downgrade     - apply even if the bundled framework is older
	 *   wheels upgrade check                       - scan against the latest stable release
	 *   wheels upgrade check --to=4.0.0            - scan against a specific target version
	 *   wheels upgrade check --format=json         - machine-readable report (CI pipelines)
	 */
	public string function upgrade() {
		var coll = structuredArgs(arguments);
		var opts = {};
		try {
			opts = parseUpgradeArgs(coll);
		} catch (Wheels.InvalidArguments e) {
			// upgradeArgSpec()'s choices reject a typo'd verb before the
			// branch below that prints the usage and steers to apply/check —
			// keep that documented behaviour (guides: "prints the usage and
			// then hard-errors") and still exit non-zero.
			out(e.message, "red");
			$printUpgradeHelp();
			rethrow;
		}

		// Assign the offline state for THIS call (resets a stale value left by an
		// earlier MCP call on the reused Module); the release lookup honours it.
		$consumeOfflineFlag(opts.offline ? ["--offline"] : []);

		if (opts.wantsHelp) {
			return $printUpgradeHelp();
		}

		if (opts.isCheck) {
			return runUpgradeCheck(opts.targetVersion, opts.format, opts.strict);
		}

		// Bare `wheels upgrade` (no verb) is deliberately inert: print the
		// usage steer and change nothing. Destructive commands deserve an
		// explicit verb, and MCP clients calling wheels_upgrade with {} must
		// never mutate vendor/wheels/ — requiring `apply` fixes that transport-
		// independently (#3039 review). It exits non-zero (an MCP client gets
		// isError): a missing subcommand is a usage error, not a success.
		if (!len(opts.subcommand)) {
			$refuse($printUpgradeUsageSteer());
		}

		// ── Apply verb. Every refusal below fires before any file mutation.


		// Check-only flags on the apply verb almost always mean the user
		// wanted the scan — nudge toward it instead of mutating
		// vendor/wheels/. --dry-run is not supported on either verb;
		// `check` is the preview.
		if (opts.sawDryRun || opts.sawStrict || opts.sawFormat) {
			var offending = opts.sawDryRun ? "--dry-run" : (opts.sawStrict ? "--strict" : "--format");
			var nudge = "wheels upgrade check"
				& (opts.sawTo ? " --to=<version>" : "")
				& (opts.sawStrict ? " --strict" : "")
				& (opts.sawFormat ? " --format=json" : "");
			out("#offending# is only available on the read-only scan.", "yellow");
			out("Did you mean: #nudge# ?", "yellow");
			throw(
				type = "Wheels.InvalidArguments",
				message = "#offending# is not supported by the apply verb — did you mean `#nudge#`?"
			);
		}

		// Unknown named keys hard-stop too. ArgSpec ignores them by design
		// (fine for read-only commands, kept for `check` above), but a
		// destructive verb must not run alongside a flag the user typo'd.
		var knownKeys = "to,format,strict,offline,nobackup,allow-downgrade,backup,subcommand,help,h,dry-run";
		for (var key in coll) {
			if (reFindNoCase("^arg\d+$", key) || listFindNoCase(knownKeys, key)) {
				continue;
			}
			out("Unknown argument: --#key#", "red");
			throw(
				type = "Wheels.InvalidArguments",
				message = "Unknown argument '--#key#' — run `wheels upgrade help` for usage."
			);
		}

		// Explicit guard for the destructive path: only a validated `apply`
		// may reach the framework swap, whatever changes above (#2963).
		if (!opts.isApply) {
			throw(type = "Wheels.InvalidArguments", message = "Refusing to run upgrade apply for subcommand '#opts.subcommand#'.");
		}
		return runUpgradeApply(opts.targetVersion, opts.doBackup, opts.allowDowngrade);
	}

	/**
	 * Install the Wheels framework into an existing app that has no vendor/wheels/.
	 */
	public string function framework() {
		var coll = structuredArgs(arguments);
		var opts = frameworkArgSpec().parse(coll);
		var wantsHelp = !len(opts.subcommand)
			|| opts.subcommand == "help"
			|| (structKeyExists(opts, "help") && isBoolean(opts.help) && opts.help)
			|| (structKeyExists(opts, "h") && isBoolean(opts.h) && opts.h);
		if (wantsHelp) {
			return $printFrameworkHelp();
		}
		// frameworkArgSpec()'s choices="install,help" has already rejected any
		// other subcommand with a non-zero exit before we get here.
		return runFrameworkInstall(opts.to);
	}

	// Fresh-install path: drop the CLI's bundled framework into an app that has
	// no vendor/wheels/. Replacing an EXISTING framework is `wheels upgrade
	// apply`'s job (one path for that), so this refuses when vendor/wheels/ is
	// already present. Prints progress via out() and returns "" — out() is the
	// display, and returning the text too would double it in MCP results (the
	// U4 convention for runUpgradeApply). Refusals print-then-throw (#2941).
	private string function runFrameworkInstall(string targetVersion = "") {
		var nl = chr(10);
		var vendorDir = variables.projectRoot & "/vendor/wheels";
		var upgrader = new services.FrameworkUpgrader();

		// Refuse unless we're at a Wheels app root — otherwise this would create a
		// vendor/wheels/ in whatever directory the user happened to run it from.
		// config/settings.cfm is the canonical marker (every Wheels app has it);
		// config/app.cfm and public/Application.cfc are accepted too.
		if (
			!fileExists(variables.projectRoot & "/config/settings.cfm")
			&& !fileExists(variables.projectRoot & "/config/app.cfm")
			&& !fileExists(variables.projectRoot & "/public/Application.cfc")
		) {
			out("This does not look like a Wheels app root: #variables.projectRoot#", "red");
			out("Run 'wheels framework install' from an app that has config/settings.cfm (e.g. one made with 'wheels new').");
			throw(
				type = "Wheels.FrameworkInstallFailed",
				message = "Not a Wheels app root (#variables.projectRoot#) — run from an app with config/settings.cfm (or config/app.cfm / public/Application.cfc)."
			);
		}

		if ($safeDirExists(vendorDir)) {
			if (upgrader.looksLikeWheelsFramework(vendorDir)) {
				var present = upgrader.readFrameworkVersion(vendorDir);
				out("vendor/wheels/ already exists#len(present) ? ' (Wheels ' & present & ')' : ''#.", "red");
				out("Use 'wheels upgrade apply' to replace an existing framework.");
				throw(
					type = "Wheels.FrameworkInstallFailed",
					message = "vendor/wheels/ already present — use `wheels upgrade apply` to replace an existing framework."
				);
			}
			out("vendor/wheels/ exists but does not look like a Wheels framework.", "red");
			out("Remove it (or use 'wheels upgrade apply'), then re-run 'wheels framework install'.");
			throw(
				type = "Wheels.FrameworkInstallFailed",
				message = "vendor/wheels/ exists but is not a Wheels framework — remove it or use `wheels upgrade apply`."
			);
		}

		var sourceDir = $resolveBundledFrameworkSource();
		if (!len(sourceDir)) {
			out("Could not locate the CLI's bundled framework — the CLI install may be incomplete.", "red");
			throw(
				type = "Wheels.FrameworkInstallFailed",
				message = "Could not locate the CLI's bundled framework (tried WHEELS_FRAMEWORK_PATH, then the module's own install tree)."
			);
		}

		var bundledVersion = upgrader.readFrameworkVersion(sourceDir);
		if (len(arguments.targetVersion) && arguments.targetVersion != bundledVersion) {
			out("Requested --to=#arguments.targetVersion# but the CLI bundles #len(bundledVersion) ? bundledVersion : 'unknown'#.", "red");
			out("Only the bundled version can be installed (no downloads). Pass --to=#len(bundledVersion) ? bundledVersion : '<the bundled version>'# or omit --to. (A snapshot CLI bundles a version like 4.2.0-snapshot.NNNN, so --to=4.2.0 won't match.)");
			throw(
				type = "Wheels.FrameworkInstallFailed",
				message = "--to=#arguments.targetVersion# does not match the CLI's bundled framework version (#bundledVersion#); only the bundled version is installable."
			);
		}

		// Read the box.json pin BEFORE creating anything, so a pin-read failure
		// leaves no half-made vendor/ behind (rev1-r3). The pin is updated after
		// the install so a later `box install` doesn't copy an old framework over
		// vendor/wheels/; a missing box.json is the normal case for an app moving
		// onto the CLI.
		var boxPin = $upgradeApplyBoxPin(upgrader);

		// A fresh install may run in an app that has no vendor/ directory yet
		// (e.g. one that never ran `box install`); create the parent so the swap
		// has somewhere to land — validateSwap requires the parent to exist.
		var vendorParent = getDirectoryFromPath(vendorDir);
		if (!directoryExists(vendorParent)) {
			directoryCreate(vendorParent, true, true);
		}

		// The service's pre-mutation refusal checks (source looks like a
		// framework; target parent exists; no path overlap). An absent vendorDir
		// is allowed — that is the fresh-install case.
		var validationError = upgrader.validateSwap(sourceDir, vendorDir);
		if (len(validationError)) {
			out(validationError, "red");
			throw(type = "Wheels.FrameworkInstallFailed", message = validationError);
		}

		out("Source:  #sourceDir#");
		out("Target:  #vendorDir#");
		out("Installing Wheels #bundledVersion# into vendor/wheels/ ...");

		var result = {};
		try {
			// doBackup = false: a fresh install has nothing to back up.
			result = upgrader.applyUpgrade(sourceDir, vendorDir, false, "");
		} catch (Wheels.FrameworkUpgrader e) {
			// A fresh install has no backup to restore from, so a partial copy
			// should be removed and the command re-run (not the upgrade/re-vendor
			// recovery the service message describes for an in-place swap).
			out(e.message, "red");
			out("Remove the partial vendor/wheels/ and re-run 'wheels framework install'.");
			throw(
				type = "Wheels.FrameworkInstallFailed",
				message = e.message & " — remove the partial vendor/wheels/ and re-run `wheels framework install`."
			);
		}
		if (!result.success) {
			out(result.error, "red");
			throw(type = "Wheels.FrameworkInstallFailed", message = result.error);
		}

		var summary = "Framework installed: #result.newVersion#" & nl;
		summary &= $upgradeApplyUpdateBoxPin(upgrader, boxPin, result.newVersion);
		summary &= nl & "Next: run 'wheels start', then 'wheels migrate latest'." & nl;
		out(summary, "green");
		return "";
	}

	/**
	 * Help block for `wheels framework` / `wheels framework help` / `--help`.
	 */
	private string function $printFrameworkHelp() {
		var nl = chr(10);
		var help = "Usage:" & nl
			& "  wheels framework install [--to=<version>]" & nl
			& nl
			& "Install the Wheels framework (vendor/wheels/) into an existing app that has" & nl
			& "none — for example an app moving off CommandBox. To replace an existing" & nl
			& "framework, use 'wheels upgrade apply' instead." & nl
			& nl
			& "Subcommands:" & nl
			& "  install           Install the CLI's bundled framework into vendor/wheels/." & nl
			& "                    Refuses if vendor/wheels/ already exists (use upgrade apply)." & nl
			& nl
			& "Options:" & nl
			& "  --to=<version>    Must match the CLI's bundled framework version (no downloads)." & nl
			& nl
			& "Examples:" & nl
			& "  wheels framework install             - install the bundled framework" & nl
			& "  wheels framework install --to=4.2.0  - install, asserting the bundled version" & nl;
		// out() is the sole CLI display; returning the text too would print the
		// whole block twice (the double-print U4/#4265 fixed in upgrade apply).
		// Specs read capturedOutput() instead of the return value.
		out(help, "yellow");
		return "";
	}

	/**
	 * Help block for `wheels upgrade help` / `--help`. Extracted so the
	 * help short-circuit and the unknown-subcommand error path stay in sync.
	 */
	private string function $printUpgradeHelp() {
		var nl = chr(10);
		var help = "Usage:" & nl
			& "  wheels upgrade check [--to=<version>] [--strict] [--format=json] [--offline]" & nl
			& "  wheels upgrade apply [--to=<version>] [--nobackup] [--allow-downgrade]" & nl
			& nl
			& "Upgrade the Wheels framework in your app (vendor/wheels/)." & nl
			& nl
			& "Subcommands:" & nl
			& "  check             Scan the app for known breaking changes between" & nl
			& "                    your current framework version and the target." & nl
			& "                    Read-only — does not modify any files. Exits" & nl
			& "                    non-zero when breaking changes are found." & nl
			& "  apply             Apply the upgrade — replace vendor/wheels/ with" & nl
			& "                    the CLI's bundled framework. Backs up the existing" & nl
			& "                    vendor/wheels/ as .wheels/backups/wheels.bak-<timestamp>/" & nl
			& "                    (outside vendor/) unless --nobackup." & nl
			& "  (none)            Print usage. Bare `wheels upgrade` never modifies" & nl
			& "                    files — the swap requires the explicit `apply` verb." & nl
			& nl
			& "Options:" & nl
			& "  --to=<version>    Target Wheels version. For check, defaults to the" & nl
			& "                    latest stable release. For apply, must match the" & nl
			& "                    CLI's bundled framework version." & nl
			& "  --offline         Check only: never call GitHub. Without --to the" & nl
			& "                    check fails and asks for one. Also WHEELS_OFFLINE=1." & nl
			& "  --nobackup        Apply only: skip the .wheels/backups/wheels.bak-<timestamp>/" & nl
			& "                    backup. Useful when vendor/wheels/ is tracked in git." & nl
			& "  --allow-downgrade Apply only: proceed when the CLI's bundled framework" & nl
			& "                    is OLDER than vendor/wheels/. Refused by default." & nl
			& "  --strict          Check only: treat advisory findings as failures" & nl
			& "                    (non-zero exit) so CI can gate on them." & nl
			& "  --format=json     Check only: emit a machine-readable JSON report." & nl
			& nl
			& "Unsupported flags:" & nl
			& "  --dry-run is not supported — run `wheels upgrade check` for the" & nl
			& "                              read-only preview, then apply." & nl
			& nl
			& "Examples:" & nl
			& "  wheels upgrade check                 - scan against latest stable" & nl
			& "  wheels upgrade check --to=4.0.0      - scan against a specific version" & nl
			& "  wheels upgrade apply                 - apply the swap, with backup" & nl
			& "  wheels upgrade apply --nobackup      - apply, skipping the backup" & nl
			& nl
			& "The CLI binary itself is upgraded by your package manager:" & nl
			& "  brew upgrade wheels       (macOS / Homebrew)" & nl
			& "  scoop update wheels       (Windows / Scoop)" & nl;
		out(help, "yellow");
		return help;
	}

	/**
	 * Concise usage steer for bare `wheels upgrade` (no subcommand). The
	 * bare verb is deliberately inert — see upgrade()'s dispatch comment —
	 * so this prints just enough to route the user to `check` or `apply`
	 * and exits 0 (matching the pre-apply-mode bare behavior).
	 */
	private string function $printUpgradeUsageSteer() {
		var nl = chr(10);
		var usage = "wheels upgrade needs an explicit subcommand (nothing was changed):" & nl
			& nl
			& "  wheels upgrade check [--to=<version>] [--strict] [--format=json] [--offline]" & nl
			& "      Scan the app for breaking changes (read-only)." & nl
			& "  wheels upgrade apply [--to=<version>] [--nobackup]" & nl
			& "      Replace vendor/wheels/ with the CLI's bundled framework" & nl
			& "      (backs up to .wheels/backups/wheels.bak-<timestamp>/ first)." & nl
			& nl
			& "Run `wheels upgrade help` for full usage." & nl;
		// Returned for the caller to throw: the thrown error prints it once and
		// an MCP client gets it as the isError text.
		return usage;
	}

	// ─────────────────────────────────────────────────
	//  browser — Browser testing management
	// ─────────────────────────────────────────────────

	/**
	 * hint: Browser testing commands (setup, test)
	 */
	public string function browser() {
		var args = new services.ArgSpec().toArgv(structuredArgs(arguments));

		if (!arrayLen(args)) {
			out("Usage: wheels browser <command>", "yellow");
			out("");
			out("Commands:", "bold");
			out("  setup    Download Playwright JARs and browser binaries");
			out("  test     Run browser test suite");
			out("");
			out("Examples:", "bold");
			out("  wheels browser setup");
			out("  wheels browser setup --force");
			out("  wheels browser test");
			out("  wheels browser test --verbose");
			return "";
		}

		var subcommand = lCase(args[1]);

		switch (subcommand) {
			// `setup` is the documented verb; `install` is an alias of it, as
			// `wheels packages install` is of `add`. LuCLI intercepts `install`
			// only as the FIRST argument (`wheels install`), so
			// `wheels browser install` does reach this module (#4213; the
			// original interception was #2332).
			case "setup":
			case "install":
				return browserInstall(args);
			case "test":
				return browserTest(args);
			default:
				$refuse(
					"Unknown browser command: #subcommand#",
					"Wheels.InvalidArguments",
					["Valid commands: setup, test"]
				);
		}
	}

	// ═════════════════════════════════════════════════
	//  PRIVATE — Implementation details
	// ═════════════════════════════════════════════════

	// ── Code Generation ──────────────────────────────

	private string function generateModel(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate model <Name> [properties...]", "yellow");
			out("  Example: wheels generate model User name email:string active:boolean");
			$refuse("wheels generate model: missing required arguments. Usage: wheels generate model <Name> [properties...]");
		}

		var modelName = capitalize(args[1]);
		var properties = args.len() > 1 ? args.slice(2) : [];

		// Parse properties and associations from args
		var parsed = parseGeneratorArgs(properties);

		// Use CodeGen service with template files
		var codegen = getService("codegen");
		var validation = codegen.validateName(modelName, "model");
		if (!validation.valid) {
			$refuse("Invalid model name: #arrayToList(validation.errors, '; ')#", "Wheels.Generate.InvalidName");
		}

		// Add a foreign-key column per --belongsTo parent (unless the user
		// listed one), exactly as scaffold/api-resource do. Without it the
		// migration had no FK column, so the association's default key named a
		// column that didn't exist and `wheels seed` failed (#3723).
		var scaffold = getService("scaffold");
		var props = scaffold.$addForeignKeyColumns(parsed.properties, arrayToList(parsed.belongsTo));

		var result = codegen.generateModel(
			name = modelName,
			properties = props,
			belongsTo = arrayToList(parsed.belongsTo),
			hasMany = arrayToList(parsed.hasMany),
			hasOne = arrayToList(parsed.hasOne)
		);

		if (result.success) {
			printCreated("app/models/#modelName#.cfc");
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}

		// Also generate migration if properties (or belongsTo FK columns) exist
		if (arrayLen(props)) {
			var migrationPath = scaffold.createMigrationWithProperties(modelName, props);
			var migrationFileName = listLast(migrationPath, "/\");
			printCreated("app/migrator/migrations/#migrationFileName#");
		}

		return "";
	}

	private string function generateController(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate controller <Name> [actions...]", "yellow");
			out("  Example: wheels generate controller Users index show create");
			$refuse("wheels generate controller: missing required arguments. Usage: wheels generate controller <Name> [actions...]");
		}

		var controllerName = capitalize(args[1]);
		var actions = args.len() > 1 ? args.slice(2) : [];

		var codegen = getService("codegen");
		var result = codegen.generateController(name = controllerName, actions = actions);

		if (result.success) {
			printCreated("app/controllers/#controllerName#.cfc");
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}

		// Use the normalized action list from the generator (comma-joined tokens like
		// "index,show" are split into discrete actions) so view files match the
		// controller methods instead of being named "index,show.cfm" (#3112). When no
		// actions were passed result.actions is empty — documented behavior is an
		// empty controller with no view files, so the view loop below writes nothing.
		actions = result.actions;

		// Create view files for non-mutation actions
		var viewDir = variables.projectRoot & "/app/views/#lCase(controllerName)#";
		$ensureProjectDirectory(viewDir);

		for (var action in actions) {
			if (!listFindNoCase("create,update,delete,destroy", action)) {
				var viewResult = codegen.generateView(name = controllerName, action = action);
				if (viewResult.success) {
					printCreated("app/views/#lCase(controllerName)#/#lCase(action)#.cfm");
				} else {
					// Warn instead of silently skipping — a controller reporting
					// success with no views written is misleading. CLI audit M3.
					out("  skip    app/views/#lCase(controllerName)#/#lCase(action)#.cfm: " & (viewResult.error ?: "generation failed"), "yellow");
				}
			}
		}

		return "";
	}

	private string function generateView(required array args) {
		if (arrayLen(args) < 2) {
			out("Usage: wheels generate view <controller> <action>", "yellow");
			$refuse("wheels generate view: missing required arguments. Usage: wheels generate view <controller> <action>");
		}

		var controllerName = args[1];
		var actionName = lCase(args[2]);

		var codegen = getService("codegen");
		var result = codegen.generateView(name = controllerName, action = actionName);

		if (result.success) {
			printCreated("app/views/#lCase(controllerName)#/#actionName#.cfm");
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}
		return "";
	}

	private string function generateMigration(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate migration <Name>", "yellow");
			out("  Example: wheels generate migration BackfillUserSlugs");
			$refuse("wheels generate migration: missing required arguments. Usage: wheels generate migration <Name>");
		}

		var migrationName = new services.GeneratorPaths().identifier($underscoreHyphens(args[1], "migration"), "migration");
		var timestamp = getService("helpers").generateMigrationTimestamp();
		var fileName = "#timestamp#_#migrationName#.cfc";
		var migrationDir = variables.projectRoot & "/app/migrator/migrations";
		var filePath = migrationDir & "/#fileName#";

		$ensureProjectDirectory(migrationDir);

		// Always build the migration inline. The shipped codegen template
		// dbmigrate/blank.txt carries |DBMigrateExtends|/|DBMigrateDescription|
		// tokens that Templates.cfc never substitutes, so on packaged installs
		// (where that template resolves) `generate migration` produced an
		// uncompilable file (literal extends="|DBMigrateExtends|"). The inline
		// builder emits a correct extends="wheels.migrator.Migration" body and
		// was already the path every dev-checkout install used. See CLI audit H4.
		$generateWrite(filePath, buildEmptyMigration(migrationName));

		printCreated("app/migrator/migrations/#fileName#");
		var hint = $migrationNameHint(migrationName);
		if (len(hint)) {
			out("");
			out(hint, "yellow");
		}
		return "";
	}

	/**
	 * A next step for a migration whose name reads like a column change
	 * (`AddEmailToUsers`, `add_email_to_users`, `RemoveEmailFromUsers`).
	 * `generate migration` writes a blank up()/down() whatever the name says,
	 * so point an add at `wheels generate property`, which writes the
	 * addColumn() for you, and show the removeColumn() call for a remove.
	 * Returns "" for any other name. Public for specs; the `$` prefix keeps it
	 * off the MCP tool list.
	 */
	public string function $migrationNameHint(required string migrationName) {
		var name = arguments.migrationName;
		var nl = chr(10);
		var parts = reFind("^(?:Add([A-Z][A-Za-z0-9]*?)To([A-Z][A-Za-z0-9]*)|add_([a-z0-9_]+?)_to_([a-z0-9_]+))$", name, 1, true);
		if (parts.pos[1] > 0) {
			var column = parts.pos[2] > 0 ? mid(name, parts.pos[2], parts.len[2]) : mid(name, parts.pos[4], parts.len[4]);
			var table = parts.pos[3] > 0 ? mid(name, parts.pos[3], parts.len[3]) : mid(name, parts.pos[5], parts.len[5]);
			// Keep the words' case: lCase() first turned BlogPosts into "Blogpost".
			// A snake_case table (blog_posts) is PascalCased first; singularize()
			// then changes only the last word.
			var pascalTable = "";
			for (var word in listToArray(table, "_")) {
				pascalTable &= uCase(left(word, 1)) & mid(word, 2, len(word));
			}
			var modelName = getService("helpers").singularize(pascalTable);
			var columnName = lCase(left(column, 1)) & mid(column, 2, len(column));
			return "This migration is blank: `generate migration` doesn't read columns from its name." & nl
				& "To add #columnName# to #lCase(table)# with the migration written for you, use instead:" & nl
				& "  wheels generate property #modelName# #columnName#:string   (or :integer, :boolean, ...)";
		}
		parts = reFind("^(?:Remove([A-Z][A-Za-z0-9]*?)From([A-Z][A-Za-z0-9]*)|remove_([a-z0-9_]+?)_from_([a-z0-9_]+))$", name, 1, true);
		if (parts.pos[1] > 0) {
			var column = parts.pos[2] > 0 ? mid(name, parts.pos[2], parts.len[2]) : mid(name, parts.pos[4], parts.len[4]);
			var table = parts.pos[3] > 0 ? mid(name, parts.pos[3], parts.len[3]) : mid(name, parts.pos[5], parts.len[5]);
			var columnName = lCase(left(column, 1)) & mid(column, 2, len(column));
			return "This migration is blank: `generate migration` doesn't read columns from its name." & nl
				& "Fill in up() with:" & nl
				& '  removeColumn(table="#lCase(table)#", columnName="#columnName#");';
		}
		return "";
	}

	private string function generateScaffold(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate scaffold <Name> [properties...] [--force]", "yellow");
			out("  Example: wheels generate scaffold Post title body:text publishedAt:datetime");
			$refuse("wheels generate scaffold: missing required arguments. Usage: wheels generate scaffold <Name> [properties...] [--force]");
		}

		var modelName = capitalize(args[1]);
		var controllerName = getService("helpers").pluralize(modelName);
		var properties = args.len() > 1 ? args.slice(2) : [];

		// Extract --force from args before parseGeneratorArgs (which doesn't
		// handle flags). Issue #2327: previously --force was silently dropped,
		// so scaffolding over an existing model was impossible from the CLI.
		var force = false;
		var filteredProperties = [];
		for (var a in properties) {
			if (a == "--force") {
				force = true;
			} else {
				arrayAppend(filteredProperties, a);
			}
		}

		out("Scaffolding #modelName#...", "cyan");
		out("");

		var parsed = parseGeneratorArgs(filteredProperties);

		var scaffold = getService("scaffold");
		var results = scaffold.generateScaffold(
			name = modelName,
			properties = parsed.properties,
			belongsTo = arrayToList(parsed.belongsTo),
			hasMany = arrayToList(parsed.hasMany),
			hasOne = arrayToList(parsed.hasOne),
			force = force
		);

		if (results.success) {
			for (var item in results.generated) {
				var relPath = listLast(item.path, "/\");
				printCreated("#item.type#: #relPath#");
			}
			// A dry run writes nothing, so `modify` lines would be a lie. The
			// would-be-modified paths still reach the caller's list (Scaffold.cfc
			// records them through the same interception), so nothing is lost.
			for (var item in ($isDryRun() ? [] : (results.modified ?: []))) {
				var relPath = replace(item.path, variables.projectRoot & "/", "");
				out("  modify  #item.type#: #relPath#", "green");
			}
			// config/routes.cfm is rewritten outside `generated`, so without this
			// the real run silently edited it while --dry-run listed it — the dry
			// run was more honest than the run.
			for (var item in ($isDryRun() ? [] : (results.routes ?: []))) {
				out("  modify  #item.type#: #replace(item.path, variables.projectRoot & "/", "")#", "green");
			}
			// Issue #2327: scaffold can succeed with skipped artifacts. Surface
			// what was skipped so users know why their existing model wasn't
			// touched and how to force a rewrite if they wanted one.
			for (var note in results.skipped ?: []) {
				out("  skip    #note#", "yellow");
			}

			// "Run migrations / start server" is nonsense after a dry run —
			// nothing was written to migrate or serve.
			if (!$isDryRun()) {
				out("");
				out("Scaffold complete! Next steps:", "green");
				out("  1. Run migrations: wheels migrate latest");
				out("  2. " & $serverNextStep());
			}
		} else {
			$refuse("Scaffold failed: " & arrayToList(results.errors, "; "), "Wheels.Generate.Refused");
		}

		return "";
	}

	private string function generateRoute(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate route <name>", "yellow");
			out("  Example: wheels generate route posts");
			$refuse("wheels generate route: missing required arguments. Usage: wheels generate route <name>");
		}

		var routeName = lCase(new services.GeneratorPaths().token(args[1], "route"));
		var routesPath = variables.projectRoot & "/config/routes.cfm";

		if (!fileExists(routesPath)) {
			$refuse("config/routes.cfm not found.", "Wheels.Generate.Refused");
		}

		// Check for duplicate before delegating
		var content = fileRead(routesPath);
		var resourceRoute = '.resources("' & routeName & '")';
		if (findNoCase(resourceRoute, content)) {
			$refuse("Route already exists: #resourceRoute#", "Wheels.Generate.Refused");
		}
		// Also detect the named-arg form (e.g. .resources(name="posts", only="...")),
		// which updateRoutes() treats as a duplicate. Without this, an existing
		// named-arg route was misreported as "Could not find insertion point". M5.
		var namedArgPattern = "\.resources\s*\([^)]*name\s*=\s*[""']" & routeName & "[""']";
		if (reFindNoCase(namedArgPattern, content)) {
			$refuse("Route already exists: .resources(name=""#routeName#"", ...)", "Wheels.Generate.Refused");
		}

		// Delegate to Scaffold service for the actual route insertion
		var scaffold = getService("scaffold");
		var inserted = scaffold.updateRoutes(routeName);

		if (inserted) {
			out("  route   #resourceRoute# added to config/routes.cfm", "green");
		} else {
			$refuse("Could not find an insertion point in config/routes.cfm; add the route manually: #resourceRoute#", "Wheels.Generate.Refused");
		}

		return "";
	}

	private string function generateTest(required array args) {
		// Pull --force out of the positional args so it can appear anywhere.
		var force = false;
		var pos = [];
		for (var a in args) { if (a == "--force") { force = true; } else { arrayAppend(pos, a); } }

		if (arrayLen(pos) < 2) {
			out("Usage: wheels generate test <type> <Name> [--force]", "yellow");
			out("  Types: model, controller");
			out("  Example: wheels generate test model User");
			$refuse("wheels generate test: missing required arguments. Usage: wheels generate test <type> <Name> [--force]");
		}

		var testType = lCase(pos[1]);
		var testName = capitalize(pos[2]);

		if (!listFindNoCase("model,controller", testType)) {
			$refuse("Unknown test type: #testType#. Use 'model' or 'controller'.");
		}

		var codegen = getService("codegen");
		var result = codegen.generateTest(type = testType, name = testName, force = force);

		if (result.success) {
			var relPath = listLast(result.path, "/\");
			printCreated(relPath);
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}

		return "";
	}

	private string function generateProperty(required array args) {
		if (arrayLen(args) < 2) {
			out("Usage: wheels generate property <ModelName> <property:type>", "yellow");
			out("  Example: wheels generate property User email:string");
			$refuse("wheels generate property: missing required arguments. Usage: wheels generate property <ModelName> <property:type>");
		}

		var names = new services.GeneratorPaths();
		var modelName = capitalize(names.identifier(args[1], "model"));
		// Share the model generator's token parser so `:optional` and `=value`
		// are understood here too (it validates the name and type as identifiers).
		var prop = $parsePropertyArg(args[2]);
		var propName = prop.name;
		var propType = prop.type;

		var tableName = getService("helpers").pluralize(lCase(modelName));
		var timestamp = getService("helpers").generateMigrationTimestamp();
		var migrationName = "Add#capitalize(propName)#To#capitalize(tableName)#";
		var fileName = "#timestamp#_#migrationName#.cfc";
		var migrationDir = variables.projectRoot & "/app/migrator/migrations";

		$ensureProjectDirectory(migrationDir);

		var colType = mapPropertyType(propType);
		var nl = chr(10);
		var tab = chr(9);
		var content = 'component extends="wheels.migrator.Migration" {' & nl & nl;
		content &= tab & 'function up() {' & nl;
		content &= tab & tab & 'transaction {' & nl;
		content &= tab & tab & tab & 't = changeTable(name="#tableName#");' & nl;
		// Columns added to an EXISTING table stay nullable (no allowNull=false) so
		// the ALTER succeeds on a populated table; a `=value` default is emitted
		// when given (and is safe — it backfills existing rows).
		var colParams = 'columnNames="#propName#"';
		if (structKeyExists(prop, "default") && len(prop.default)) {
			// Literal string in generated CFML: double "##" (interpolation delimiter)
			// so a "#" in the default stays literal, and double the embedded quotes.
			var safeDefault = replace(replace(prop.default, "##", "####", "all"), '"', '""', "all");
			colParams &= ', default="' & safeDefault & '"';
		}
		content &= tab & tab & tab & 't.#colType#(#colParams#);' & nl;
		content &= tab & tab & tab & 't.change();' & nl;
		content &= tab & tab & '}' & nl;
		content &= tab & '}' & nl & nl;

		content &= tab & 'function down() {' & nl;
		content &= tab & tab & 'transaction {' & nl;
		content &= tab & tab & tab & 'removeColumn(table="#tableName#", columnName="#propName#");' & nl;
		content &= tab & tab & '}' & nl;
		content &= tab & '}' & nl & nl;

		content &= '}' & nl;

		$generateWrite(migrationDir & "/" & fileName, content);
		printCreated("app/migrator/migrations/#fileName#");
		out("");
		// Suggest a presence validation only for a required column with no default —
		// the same rule the model generator uses. The column is added nullable (so
		// existing rows are safe); presence then enforces it for new records. An
		// `:optional` or defaulted column gets no suggestion.
		var suggestPresence = (structKeyExists(prop, "required") ? prop.required : false)
			&& !(structKeyExists(prop, "default") && len(prop.default));
		if (suggestPresence) {
			out("Remember to add validation in app/models/#modelName#.cfc config():", "yellow");
			out('  validatesPresenceOf("#propName#");');
		}

		return "";
	}

	private string function generateApiResource(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate api-resource <Name> [properties...]", "yellow");
			out("  Example: wheels generate api-resource Product name price:decimal sku:string");
			out("");
			out("Generates:");
			out("  Model:      app/models/<Name>.cfc");
			out("  Controller: app/controllers/api/<Names>.cfc (JSON-only, no views)");
			out("  Migration:  app/migrator/migrations/<timestamp>_create_<names>_table.cfc");
			out("  Tests:      tests/specs/models/<Name>Spec.cfc");
			out("              tests/specs/controllers/Api<Names>ControllerSpec.cfc");
			out("  Routes:     .namespace(""api"").resources(name=""<names>"", except=""new,edit"")");
			$refuse("wheels generate api-resource: missing required arguments. Usage: wheels generate api-resource <Name> [properties...]");
		}

		var modelName = capitalize(args[1]);
		var controllerName = getService("helpers").pluralize(modelName);
		var properties = args.len() > 1 ? args.slice(2) : [];

		out("Generating API resource #modelName#...", "cyan");
		out("");

		// Parse properties and associations
		var parsed = parseGeneratorArgs(properties);

		var scaffold = getService("scaffold");
		var results = scaffold.generateApiResource(
			name = modelName,
			properties = parsed.properties,
			belongsTo = arrayToList(parsed.belongsTo),
			hasMany = arrayToList(parsed.hasMany),
			hasOne = arrayToList(parsed.hasOne)
		);

		if (results.success) {
			for (var item in results.generated) {
				var relPath = listLast(item.path, "/\");
				printCreated("#item.type#: #relPath#");
			}

			out("");
			out("API resource complete! Next steps:", "green");
			out("  1. Run migrations: wheels migrate latest");
			out("  2. " & $serverNextStep());
			// The project's pinned port (lucee.json), not a hardcoded 8080.
			var apiPort = $readPinnedPort(variables.projectRoot);
			out("  3. Test: curl http://localhost:#apiPort > 0 ? apiPort : 8080#/api/#lCase(controllerName)#.json");
		} else {
			$refuse("API resource generation failed: " & arrayToList(results.errors, "; "), "Wheels.Generate.Refused");
		}

		return "";
	}

	private string function generateHelper(required array args) {
		if (!arrayLen(args)) {
			out("Usage: wheels generate helper <name> [functions...]", "yellow");
			out("  Example: wheels generate helper formatting truncateText formatCurrency");
			$refuse("wheels generate helper: missing required arguments. Usage: wheels generate helper <name> [functions...]");
		}

		var helperName = capitalize(args[1]);
		var functions = args.len() > 1 ? args.slice(2) : [];

		// Parse --force flag from functions list
		var force = false;
		var cleanFunctions = [];
		for (var f in functions) {
			if (f == "--force") {
				force = true;
			} else {
				arrayAppend(cleanFunctions, f);
			}
		}

		var codegen = getService("codegen");
		var validation = codegen.validateName(helperName, "helper");
		if (!validation.valid) {
			$refuse("Invalid helper name: #arrayToList(validation.errors, '; ')#", "Wheels.Generate.InvalidName");
		}

		var result = codegen.generateHelper(
			name = helperName,
			functions = cleanFunctions,
			force = force
		);

		if (result.success) {
			// Derive the actual file name (CodeGen appends "Helper" suffix)
			var fileName = listLast(result.path, "/\");
			printCreated("app/helpers/#fileName#");
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}

		out("");
		out("Helper created! Next steps:", "green");
		out("  1. Edit app/helpers/#fileName# to add your logic");
		out("  2. Include in your controller: new app.helpers.#reReplace(fileName, '\.cfc$', '')#()");
		return "";
	}

	private string function generatePolicy(required array args) {
		// Parse --force flag from the args list
		var force = false;
		var positional = [];
		for (var a in args) {
			if (a == "--force") {
				force = true;
			} else {
				arrayAppend(positional, a);
			}
		}

		if (!arrayLen(positional)) {
			out("Usage: wheels generate policy <ModelName> [--force]", "yellow");
			out("  Example: wheels generate policy Post");
			out("");
			out("Writes app/policies/<ModelName>Policy.cfc — default-deny, one method per action.");
			out("Enforce with authorize()/can()/policyScope() in your controllers and views.");
			$refuse("wheels generate policy: missing required arguments. Usage: wheels generate policy <ModelName> [--force]");
		}

		var codegen = getService("codegen");
		var validation = codegen.validateName(positional[1], "policy");
		if (!validation.valid) {
			$refuse("Invalid policy name: #arrayToList(validation.errors, '; ')#", "Wheels.Generate.InvalidName");
		}

		var result = codegen.generatePolicy(name = positional[1], force = force);

		if (result.success) {
			if (structKeyExists(result, "baseCreated") && result.baseCreated) {
				printCreated("app/policies/Policy.cfc");
			}
			// Derive the actual file name (CodeGen appends the "Policy" suffix)
			var fileName = listLast(result.path, "/\");
			printCreated("app/policies/#fileName#");

			out("");
			out("Policy created! Next steps:", "green");
			out("  1. Edit app/policies/#fileName# — every action denies until you grant it");
			out("  2. Enforce in a controller action: authorize(post)");
			out("  3. Check in views without throwing: can('update', post)");
			out("  4. Narrow index collections: policyScope(model('#reReplace(fileName, 'Policy\.cfc$', '')#')).findAll()");
		} else {
			$refuse(result.error, "Wheels.Generate.Refused");
		}
		return "";
	}

	private string function generateSnippets(required array args) {
		var force = false;
		var positional = [];
		for (var arg in args) {
			if (arg == "--force") {
				force = true;
			} else if (left(arg, 2) != "--") {
				arrayAppend(positional, arg);
			}
		}

		// No args or --list: show available snippets
		if (!arrayLen(positional)) {
			return listSnippets();
		}

		var pattern = lCase(positional[1]);

		// "templates" subcommand: copy raw template files (old behavior)
		if (pattern == "templates") {
			return copySnippetTemplates(force);
		}

		// Look up the named snippet pattern
		var snippets = getSnippetRegistry();
		if (!structKeyExists(snippets, pattern)) {
			$refuse(
				"Unknown snippet pattern: #pattern#",
				"Wheels.Generate.Refused",
				["Run 'wheels generate snippets' for available patterns."]
			);
		}

		var snippet = snippets[pattern];
		var files = snippet.generate(variables.projectRoot, force);

		out("");
		if (arrayLen(files)) {
			out("#snippet.name# snippet generated (#arrayLen(files)# file(s)):", "green");
			for (var f in files) {
				printCreated(f);
			}
		} else {
			out("All files already exist (use --force to overwrite).", "yellow");
		}

		if (structKeyExists(snippet, "hint") && len(snippet.hint)) {
			out("");
			out(snippet.hint, "cyan");
		}
		return "";
	}

	/**
	 * Generate admin CRUD interface for an existing model
	 */
	private string function generateAdmin(array args = []) {
		if (!arrayLen(arguments.args)) {
			out("Usage: wheels generate admin <modelName> [--force] [--no-routes]", "yellow");
			out("");
			out("Generates an admin controller and views by introspecting an existing model.");
			out("Requires a running server.");
			$refuse("wheels generate admin: missing required arguments. Usage: wheels generate admin <modelName> [--force] [--no-routes]");
		}

		// Checked before introspection: the name goes into the introspection URL too.
		var modelName = capitalize(new services.GeneratorPaths().identifier(arguments.args[1], "model"));
		var force = false;
		var noRoutes = false;
		for (var i = 2; i <= arrayLen(arguments.args); i++) {
			if (arguments.args[i] == "--force") force = true;
			if (arguments.args[i] == "--no-routes") noRoutes = true;
		}

		// Write-side guard: admin generation introspects this project's schema
		// over the server, then writes the generated controller/views into cwd.
		// Attaching to a sibling app on a common port would scaffold admin
		// from the WRONG schema into the right project. Require this project's
		// own registered server.
		var serverPort = $requireOwnRunningServer([
			"Admin generation introspects this project's schema — it requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		// Introspect the model via the server
		out("Introspecting model: #modelName#...", "cyan");
		try {
			var introspectUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=introspect&model=#modelName#&format=json";
			var response = makeHttpRequest(introspectUrl);
			// parseCliResponse surfaces framework errors via thrown exceptions —
			// issue #2315.
			var modelData = parseCliResponse(response, "Model introspection");
		} catch (any e) {
			$refuse("Error introspecting model: #e.message#", "Wheels.Generate.Refused");
		}

		// Generate admin files
		var svc = getService("admin");
		var result = svc.generateAdmin(modelData=modelData, force=force, noRoutes=noRoutes);

		if (result.success) {
			for (var generated in result.generated) {
				printCreated(generated);
			}
			out("");
			out("Admin interface generated for #modelName#.", "green");
			var adminPath = lCase(getService("helpers").pluralize(modelName));
			out("Visit /admin/#adminPath# after reloading.", "cyan");
		} else {
			$refuse(arrayToList(result.errors, "; "), "Wheels.Generate.Refused");
		}

		return "";
	}

	/**
	 * Generate a complete authentication scaffold on the wheels.auth
	 * primitives (issue ##3155). Session strategy (default) emits browser
	 * login/registration/password-reset; token and jwt emit an API
	 * sessions controller instead.
	 */
	private string function generateAuth(array args = []) {
		var model = "User";
		var strategy = "session";
		var registration = true;
		var force = false;

		for (var arg in arguments.args) {
			if (arg == "--force") {
				force = true;
			} else if (arg == "--registration") {
				registration = true;
			} else if (arg == "--no-registration") {
				registration = false;
			} else if (left(arg, 8) == "--model=") {
				model = trim(mid(arg, 9, len(arg)));
			} else if (left(arg, 11) == "--strategy=") {
				strategy = trim(mid(arg, 12, len(arg)));
			} else if (left(arg, 2) == "--") {
				out("Unknown option: #arg#", "red");
				out("Usage: wheels generate auth [ModelName] [--model=User] [--strategy=session|token|jwt] [--registration|--no-registration] [--force]", "yellow");
				throw(type = "Wheels.InvalidArguments", message = "Unknown option for generate auth: #arg#");
			} else {
				// First bare positional is the model name (same as --model=).
				model = trim(arg);
			}
		}

		if (!len(model)) {
			model = "User";
		}
		if (!listFindNoCase("session,token,jwt", strategy)) {
			out("Unknown strategy: #strategy# (valid: session, token, jwt)", "red");
			throw(type = "Wheels.InvalidArguments", message = "Unknown auth strategy: #strategy#. Valid strategies: session, token, jwt.");
		}

		out("Generating #strategy# authentication for #capitalize(model)#...", "cyan");
		out("");

		var scaffold = getService("scaffold");
		var results = scaffold.generateAuth(
			model = model,
			strategy = strategy,
			registration = registration,
			force = force,
			// Written into the generated files' header comments: never the raw build token (#3891).
			cliVersion = $displayVersion()
		);

		if (results.success) {
			for (var item in results.generated) {
				var relPath = replace(item.path, variables.projectRoot & "/", "");
				printCreated("#item.type#: #relPath#");
			}
			for (var note in results.skipped ?: []) {
				out("  skip    #note#", "yellow");
			}
			out("");
			out("Authentication scaffold complete! Next steps:", "green");
			out("  1. Run the migration: wheels migrate latest");
			if (strategy == "session") {
				out("  2. Restart or reload, then visit /login (and /register).");
				out("  3. Protect actions with a filter that calls service(""authenticator"").authenticate(request).");
				out("  4. Wire reset-link email delivery in app/controllers/Passwords.cfc (see the TODO in create()) —");
				out("     until then no reset email is actually sent.");
				out("  5. Rate-limit POST /login in production (wheels.middleware.RateLimiter) — each attempt runs a bcrypt derivation.");
			} else if (strategy == "jwt") {
				out("  2. Set WHEELS_JWT_SECRET in .env (at least 32 random bytes) — startup fails loudly without it.");
				out("  3. Restart, then POST credentials to /api/session to receive a JWT.");
				out("  4. Rate-limit POST /api/session in production (wheels.middleware.RateLimiter) — each attempt runs a bcrypt derivation.");
			} else {
				out("  2. Create a first account (there is no sign-up endpoint): a seedOnce() in app/db/seeds.cfm, then wheels seed.");
				out("  3. Restart, then POST credentials to /api/session to receive a bearer token.");
				out("  4. Protect actions with a filter that authenticates the Authorization header (see .ai/auth.md).");
				out("  5. Rate-limit POST /api/session in production (wheels.middleware.RateLimiter) — each attempt runs a bcrypt derivation.");
			}
			out("  Generated code is yours to edit — re-run with --force and review `git diff` to upgrade.");
		} else {
			out("Auth generation failed:", "red");
			for (var err in results.errors) {
				out("  #err#", "red");
			}
		}

		return "";
	}

	/**
	 * List all available snippet patterns
	 */
	private string function listSnippets() {
		out("Usage: wheels generate snippets <pattern> [--force]", "yellow");
		out("");
		out("Available snippet patterns:", "bold");
		out("");
		var snippets = getSnippetRegistry();
		var keys = structKeyArray(snippets);
		arraySort(keys, "textnocase");
		for (var key in keys) {
			var s = snippets[key];
			out("  #key##repeatString(' ', 20 - len(key))##s.description#");
		}
		out("");
		out("Special commands:", "bold");
		out("  templates           Copy raw generator templates to app/snippets/ for customization");
		out("");
		out("Examples:", "bold");
		out("  wheels generate snippets auth");
		out("  wheels generate snippets soft-delete");
		out("  wheels generate snippets api-controller --force");
		out("  wheels generate snippets templates");
		return "";
	}

	/**
	 * Registry of named snippet patterns.
	 * Each entry has: name, description, hint, generate(projectRoot, force) -> array of relative paths
	 */
	private struct function getSnippetRegistry() {
		var snippetDir = getDirectoryFromPath(getCurrentTemplatePath()) & "templates/snippets/";

		return {
			"auth": {
				name: "Authentication",
				description: "Session controller, login view, and auth filter",
				hint: "Add filters(through=""authenticate"") to controllers that need protection.",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var sessionCtrl = fileRead(snippetDir & "auth-sessions-controller.txt");
					var p = writeSnippetFile(projectRoot, "app/controllers/Sessions.cfc", sessionCtrl, force);
					if (len(p)) arrayAppend(created, p);

					var loginView = fileRead(snippetDir & "auth-login-view.txt");
					p = writeSnippetFile(projectRoot, "app/views/sessions/new.cfm", loginView, force);
					if (len(p)) arrayAppend(created, p);

					var authFilter = fileRead(snippetDir & "auth-filter.txt");
					p = writeSnippetFile(projectRoot, "app/snippets/auth-filter.cfm", authFilter, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"soft-delete": {
				name: "Soft Delete",
				description: "Model callbacks for soft delete instead of hard delete",
				hint: "Add this to any model: include(template=""/app/snippets/soft-delete.cfm"").",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "soft-delete-mixin.txt");
					var p = writeSnippetFile(projectRoot, "app/snippets/soft-delete.cfm", content, force);
					if (len(p)) arrayAppend(created, p);

					var migration = fileRead(snippetDir & "soft-delete-migration.txt");
					p = writeSnippetFile(projectRoot, "app/snippets/soft-delete-migration.cfc", migration, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"api-controller": {
				name: "API Controller",
				description: "JSON API controller with error handling and content negotiation",
				hint: "Rename the component and model references, then add a route: .resources(name=""items"").",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "api-controller.txt");
					var p = writeSnippetFile(projectRoot, "app/snippets/api-controller.cfc", content, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"crud-controller": {
				name: "CRUD Controller",
				description: "Full CRUD controller with flash messages and error handling",
				hint: "Rename the component and model references. Add route: .resources(name=""items"").",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "crud-controller.txt");
					var p = writeSnippetFile(projectRoot, "app/snippets/crud-controller.cfc", content, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"flash-messages": {
				name: "Flash Messages",
				description: "Partial view for displaying flash messages with Bootstrap styling",
				hint: "Include in your layout: ##includePartial(partial=""/shared/flash"")##.",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "flash-messages.txt");
					var p = writeSnippetFile(projectRoot, "app/views/shared/_flash.cfm", content, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"pagination": {
				name: "Pagination",
				description: "Paginated list view with navigation controls",
				hint: "Use with: records = model(""Item"").findAll(page=params.page, perPage=25).",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "pagination-view.txt");
					var p = writeSnippetFile(projectRoot, "app/snippets/pagination-view.cfm", content, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"seed-data": {
				name: "Seed Data",
				description: "Database seeding template with seedOnce() examples",
				hint: "Seeds go in app/db/seeds.cfm and app/db/seeds/development.cfm, where wheels seed reads them; existing files are kept unless you pass --force. Run them with: wheels seed.",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "seeds.txt");
					var p = writeSnippetFile(projectRoot, "app/db/seeds.cfm", content, force);
					if (len(p)) arrayAppend(created, p);

					var devContent = fileRead(snippetDir & "seeds-development.txt");
					p = writeSnippetFile(projectRoot, "app/db/seeds/development.cfm", devContent, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			},
			"mailer": {
				name: "Mailer",
				description: "Email sending with Wheels mailer pattern",
				hint: "Call from controller: new app.mailers.UserMailer().sendWelcome(user).",
				generate: function(string projectRoot, boolean force) {
					var created = [];

					var content = fileRead(snippetDir & "user-mailer.txt");
					var p = writeSnippetFile(projectRoot, "app/snippets/user-mailer.cfc", content, force);
					if (len(p)) arrayAppend(created, p);

					return created;
				}
			}
		};
	}

	/**
	 * Write a snippet file, respecting the force flag.
	 * Returns the relative path if written, empty string if skipped.
	 */
	private string function writeSnippetFile(
		required string projectRoot,
		required string relativePath,
		required string content,
		boolean force = false
	) {
		var fullPath = arguments.projectRoot & "/" & arguments.relativePath;
		if (fileExists(fullPath) && !arguments.force) {
			return "";
		}
		// $generateWrite checks the path and creates its directory inside the project.
		$generateWrite(fullPath, arguments.content);
		return arguments.relativePath;
	}

	/**
	 * Copy raw generator template files to app/snippets/ for customization (original behavior)
	 */
	private string function copySnippetTemplates(boolean force = false) {
		var snippetsDir = variables.projectRoot & "/app/snippets";
		var templates = getService("templates");
		var templateDir = templates.getTemplateDir();

		if (!len(templateDir) || !directoryExists(templateDir)) {
			out("Template directory not found.", "red");
			return "";
		}

		$ensureProjectDirectory(snippetsDir);

		var copied = 0;
		var skipped = 0;
		var entries = directoryList(templateDir, false, "name");

		for (var entry in entries) {
			var sourcePath = templateDir & "/" & entry;
			var destPath = snippetsDir & "/" & entry;

			if (directoryExists(sourcePath)) {
				copySnippetDir(sourcePath, destPath, force);
				continue;
			}

			if (fileExists(destPath) && !force) {
				skipped++;
				continue;
			}

			fileCopy(sourcePath, new services.GeneratorPaths().assertInside(variables.projectRoot, destPath));
			printCreated("app/snippets/#entry#");
			copied++;
		}

		out("");
		if (copied > 0) {
			out("#copied# template(s) copied to app/snippets/", "green");
		}
		if (skipped > 0) {
			out("#skipped# existing file(s) skipped (use --force to overwrite)", "yellow");
		}
		if (copied == 0 && skipped == 0) {
			out("No templates found to copy.", "yellow");
		}

		out("");
		out("Customize templates in app/snippets/ to change generated code.");
		out("Templates in app/snippets/ override defaults for all generators.");
		return "";
	}

	/**
	 * Recursively copy a snippet template subdirectory
	 */
	private void function copySnippetDir(required string source, required string dest, boolean force = false) {
		$ensureProjectDirectory(arguments.dest);
		var entries = directoryList(arguments.source, false, "name");
		for (var entry in entries) {
			var sourcePath = arguments.source & "/" & entry;
			var destPath = arguments.dest & "/" & entry;
			if (directoryExists(sourcePath)) {
				copySnippetDir(sourcePath, destPath, arguments.force);
			} else {
				if (!fileExists(destPath) || arguments.force) {
					fileCopy(sourcePath, new services.GeneratorPaths().assertInside(variables.projectRoot, destPath));
					var relPath = replace(destPath, variables.projectRoot & "/", "");
					printCreated(relPath);
				}
			}
		}
	}

	// ── Migration Execution ──────────────────────────

	/**
	 * True when migrator output carries the failed-step signature that
	 * Migrator.$runMigrationStep() emits — "Error migrating to <version>."
	 * migrateTo() concatenates that line into its returned string instead of
	 * throwing, so the /wheels/cli bridge reports success:true and the CLI's
	 * parseCliResponse() success->exit-code mapping never trips. Detecting the
	 * signature lets a failed up()/down() reach the exit code — the
	 * migrate-side sibling of the #2973/#2987 seeder honesty fix (#3081).
	 *
	 * Anchored on the literal label plus a numeric version so normal progress
	 * lines ("Migrating from 0 up to N.") never match. Public ONLY so the CLI
	 * specs can reach it (cli/CLAUDE.md "public for specs" carve-out); the
	 * mcpHiddenTools() structural $-prefix sweep keeps it off the MCP surface.
	 */
	public boolean function $migrationOutputIndicatesFailure(required string output) {
		return reFindNoCase("Error migrating(\s+to)?\s+[0-9]+\.", arguments.output) > 0;
	}

	/**
	 * True when a /wheels/cli migration-style response should map to a non-zero
	 * CLI exit: either an explicit success:false (forget/pretend refusals such
	 * as "not found in the tracking table" or "matching local file exists", or
	 * a bridge-surfaced error) OR the subtler honesty gap where the bridge
	 * reports success:true while migrateTo() folded a failed step into the
	 * message. Public for specs; hidden from MCP via the structural sweep (#3081).
	 */
	public boolean function $cliMigrationResponseFailed(required struct response) {
		if (!(arguments.response.success ?: true)) {
			return true;
		}
		return $migrationOutputIndicatesFailure(arguments.response.message ?: "");
	}

	private string function runMigration(required string action) {
		// latest/up/down change the schema — they must only ever target the
		// server bound to this project's own lucee.json/.env port (#2878).
		// info/doctor are read-only and keep the legacy common-port fallback,
		// matching the other read-side commands (info, routes, console,
		// dbStatus, dbVersion) — the contract #2879 documented but the gate
		// here didn't honor (#3080).
		var mutatingAction = listFindNoCase("latest,up,down", arguments.action) > 0;

		var serverPort = $resolveMigrationServerPort(mutatingAction);

		out("Running migration: #action#...", "cyan");

		var command = $migrationCommand(action);

		var migrateUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=#command#&format=json";

		// latest/up/down change the schema — the framework's /wheels/cli
		// bridge requires POST + the reload password for state-changing
		// commands. info/doctor are read-only and stay on GET.
		// (`mutatingAction` is resolved at the top of this function — the
		// same read/write split also decides the server-identity gate.)
		var httpResult = "";
		try {
			httpResult = mutatingAction ? makeBridgePost(migrateUrl) : makeHttpRequest(migrateUrl);
		} catch (any httpErr) {
			throw(
				type    = "MigrationError",
				message = "Migration #action# failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}

		// parseCliResponse throws Wheels.Cli.CommandFailed on success:false —
		// the previous code silently treated it as success. See issue #2315.
		var result = parseCliResponse(httpResult, "Migration #action#");

		// Honesty gap (#3081): migrateTo() folds a failed up()/down() step into
		// its returned message ("Error migrating to <version>.") instead of
		// throwing, so the bridge reports success:true and parseCliResponse()
		// above doesn't trip. Detect that signature for the schema-mutating
		// actions so a failed migration reaches the exit code — the migrate-side
		// sibling of the #2973/#2987 seeder honesty fix.
		if (mutatingAction && $migrationOutputIndicatesFailure(result.message ?: "")) {
			out(result.message ?: "", "red");
			throw(
				type    = "MigrationError",
				message = "Migration #arguments.action# failed — a migration step reported an error (see output above)."
			);
		}

		// For `doctor`, switch the output color to yellow when the report
		// signals unhealthy state (orphans or pending migrations). Green
		// on an unhealthy result reads as "everything's fine" when it
		// isn't. Other actions stay green on success.
		var color = "green";
		if (arguments.action == "doctor" && structKeyExists(result, "healthy") && !result.healthy) {
			color = "yellow";
		}

		if (structKeyExists(result, "message") && len(result.message)) {
			out(result.message, color);
		} else {
			out("Migration #action# completed.", color);
		}

		return "";
	}

	/**
	 * Resolve the server to target for a migration run. Schema-mutating
	 * actions (latest/up/down) require a server bound to this project's own
	 * port; read-only actions (info/doctor) keep the common-port fallback.
	 */
	private numeric function $resolveMigrationServerPort(required boolean mutatingAction) {
		if (arguments.mutatingAction) {
			return $requireOwnRunningServer([
				"Migrations require this project's own server (started with: wheels start)."
			]);
		}

		var serverPort = $requireRunningServer(
			hints = ["Start one with: wheels start"],
			requireProjectConfig = false
		);
		// Transparency for the fallback attach: with no project-bound port
		// we cannot prove the server on a common port belongs to this
		// project — a sibling app's server would report the WRONG
		// project's migration state. detectServerPort() prints the
		// "not verified as this project's" notice when it falls back.
		return serverPort;
	}

	/**
	 * Map a migration action to its /wheels/cli bridge command.
	 */
	private string function $migrationCommand(required string action) {
		switch (arguments.action) {
			case "latest": return "migrateToLatest";
			case "up": return "migrateUp";
			case "down": return "migrateDown";
			case "info": return "info";
			case "doctor": return "doctor";
		}
		return "";
	}

	private string function runForgetOrPretend(required string command, required array args) {
		// `forget` and `pretend` require an explicit <version> arg plus
		// `--yes` to confirm. Default behavior is to print what would
		// happen and refuse without the flag. See issue #2780.
		var version = "";
		var yes = false;
		for (var i = 2; i <= arrayLen(arguments.args); i++) {
			var a = arguments.args[i];
			if (a == "--yes" || a == "-y") {
				yes = true;
			} else if (!a.startsWith("--")) {
				version = a;
			}
		}

		var verb = arguments.command == "forgetVersion" ? "forget" : "pretend";

		if (!Len(version)) {
			$refuse("Missing required argument: <version>", "Wheels.InvalidArguments", ["Usage:", "  wheels migrate #verb# <version> --yes"]);
		}

		if (!yes) {
			out("This will modify wheels_migrator_versions.", "yellow");
			out("Re-run with --yes to confirm:", "yellow");
			out("  wheels migrate #verb# #version# --yes");
			return "";
		}

		var serverPort = $requireOwnRunningServer([
			"Migration reconciliation requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		out("Running #verb# for version #version#...", "cyan");

		// URL-encode version: $sanitiseVersion() on the server side strips
		// non-digits before SQL use (no injection path), but raw URL-special
		// characters (&, =, %) in the CLI argument could still inject
		// spurious query parameters before reaching that point.
		var reconcileUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=#arguments.command#&version=#URLEncodedFormat(version)#&format=json";

		// forget/pretend mutate the tracking table — POST + reload password.
		var httpResult = "";
		try {
			httpResult = makeBridgePost(reconcileUrl);
		} catch (any httpErr) {
			throw(
				type    = "MigrationError",
				message = "#verb# failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}

		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {success: false, message: "Invalid response"};
		var msg = parsed.message ?: "";

		// Honesty gap (#3081): forget/pretend refusals ("not found in the
		// tracking table", "matching local file exists", "already applied",
		// "no matching file") come back as success:false but previously printed
		// red and returned "" — exit 0, indistinguishable from a real mutation
		// in a script. Throw so the refusal reaches the exit code. The
		// informational dry-run branches above (missing <version> / missing
		// --yes) still return "" (exit 0) because they precede the server call.
		if ($cliMigrationResponseFailed(parsed)) {
			out(Len(msg) ? msg : "#verb# refused.", "red");
			throw(
				type    = "MigrationError",
				message = Len(msg) ? msg : "#verb# refused — no change made."
			);
		}

		out(msg, "green");
		return "";
	}

	/**
	 * `wheels migrate unlock [--force]` (#4209). Without --force it only reports
	 * the migration lock: exit 0 when nothing live holds it, a refusal naming
	 * --force when an instance does, so nobody clears a running migration by
	 * habit. --force removes the lease row and says what it removed. --yes is
	 * not an alias: an MCP client confirming out of habit (it confirms
	 * forget/pretend) must not remove a live lock without naming force.
	 */
	private string function runMigrationUnlock(required array args) {
		var force = false;
		for (var i = 2; i <= arrayLen(arguments.args); i++) {
			if (arguments.args[i] == "--force") {
				force = true;
			}
		}
		if (force) {
			return runMigrationUnlockForce();
		}

		var serverPort = $resolveMigrationServerPort(false);
		var statusUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=migrationLockStatus&format=json";
		var lock = $migrationLockResponse(makeHttpRequest(statusUrl), "unlock").lock;
		if (!lock.held) {
			out("No migration lock is held.", "green");
			return "";
		}
		if (lock.expired) {
			out("The migration lock is held by #$migrationLockDescription(lock)#, but its lease expired #abs(lock.expiresInSeconds)# seconds ago.", "yellow");
			out("The next migration takes it over, so there is nothing to clear.");
			return "";
		}
		// One self-contained message: an MCP client sees only the thrown message.
		$refuse(
			"The migration lock is held by #$migrationLockDescription(lock)#; its lease expires in #lock.expiresInSeconds# seconds. "
				& "Nothing was removed. If that instance is gone, remove the lock with: wheels migrate unlock --force",
			"Wheels.MigrationLocked"
		);
		return "";
	}

	private string function runMigrationUnlockForce() {
		var serverPort = $requireOwnRunningServer([
			"Removing the migration lock requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);
		var unlockUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=migrationUnlock&force=true&format=json";
		var httpResult = "";
		try {
			// migrationUnlock deletes a row — POST + reload password.
			httpResult = makeBridgePost(unlockUrl);
		} catch (any httpErr) {
			throw(type = "MigrationError", message = "unlock failed (connection error): #httpErr.message#", detail = httpErr.detail ?: "");
		}
		var parsed = $migrationLockResponse(httpResult, "unlock");
		if (parsed.released ?: false) {
			out("Removed the migration lock held by #$migrationLockDescription(parsed.lock)#.", "green");
			return "";
		}
		if (!parsed.lock.held) {
			out("No migration lock was held, so there was nothing to remove.", "green");
			return "";
		}
		var heldBy = parsed.heldBy ?: "";
		if (len(heldBy) && heldBy != parsed.lock.owner) {
			throw(
				type = "MigrationError",
				message = "The migration lock changed hands while it was being removed: owner #heldBy# holds it now, and it was left in place. Run wheels migrate unlock to see who holds it."
			);
		}
		throw(type = "MigrationError", message = "The migration lock held by #$migrationLockDescription(parsed.lock)# was not removed.");
	}

	/**
	 * Parse a migrationLockStatus / migrationUnlock bridge response, throwing
	 * MigrationError when the server reports a failure. Public for specs.
	 */
	public struct function $migrationLockResponse(required string body, required string verb) {
		var parsed = isJSON(arguments.body) ? deserializeJSON(arguments.body) : {success: false, message: "Invalid response"};
		if (!(parsed.success ?: false) || !isStruct(parsed.lock ?: "")) {
			var msg = parsed.message ?: "";
			out(len(msg) ? msg : "#arguments.verb# failed.", "red");
			throw(type = "MigrationError", message = len(msg) ? msg : "#arguments.verb# failed: no lock status in the response.");
		}
		return parsed;
	}

	/**
	 * "host `web-1` (owner abc) for 120 seconds", from a migrationLockStatus().
	 */
	public string function $migrationLockDescription(required struct lock) {
		return "host `#arguments.lock.host#` (owner #arguments.lock.owner#) for #arguments.lock.heldForSeconds# seconds";
	}

	private string function runRenameSystemTables(boolean dryRun = false) {
		var serverPort = $requireOwnRunningServer([
			"Renaming system tables requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		out(arguments.dryRun ? "Previewing system-table rename..." : "Renaming legacy c_o_r_e_* system tables to wheels_*...", "cyan");

		var renameUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=renameSystemTables&format=json"
			& (arguments.dryRun ? "&dryRun=true" : "");

		// renameSystemTables alters tables — POST + reload password (the
		// dry-run preview rides the same gated command).
		var httpResult = "";
		try {
			httpResult = makeBridgePost(renameUrl);
		} catch (any httpErr) {
			throw(
				type    = "MigrationError",
				message = "Rename failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}

		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {};
		var success = parsed.success ?: false;
		var renameResult = parsed.renameResult ?: {renamed: [], errors: [], sql: [], skipped: ""};

		if (!success) {
			$printRenameFailures(renameResult);
		}
		$throwIfBridgeRefused(parsed, "Rename refused — see the errors above.");

		// No-op path: legacy tables not present.
		if (Len(renameResult.skipped ?: "")) {
			out(renameResult.skipped, "yellow");
			return "";
		}

		// Dry-run path: print SQL.
		if (arguments.dryRun) {
			$printRenameDryRunSql(renameResult);
			return "";
		}

		// Success path: print what was renamed.
		$printRenameSuccess(renameResult);

		return "";
	}

	/**
	 * Print the rename failure summary (plus any per-table errors).
	 */
	private void function $printRenameFailures(required struct renameResult) {
		out("Rename failed.", "red");
		for (var err in (arguments.renameResult.errors ?: [])) {
			out("  #err#", "red");
		}
	}

	/**
	 * Print the dry-run SQL preview.
	 */
	private void function $printRenameDryRunSql(required struct renameResult) {
		if (ArrayLen(arguments.renameResult.sql ?: [])) {
			out("Would execute:");
			for (var sql in arguments.renameResult.sql) {
				out("  " & sql, "cyan");
			}
		}
	}

	/**
	 * Print the success summary (tables renamed + the cosmetic FK-name note).
	 */
	private void function $printRenameSuccess(required struct renameResult) {
		out("Renamed:", "green");
		for (var rename in (arguments.renameResult.renamed ?: [])) {
			out("  " & rename, "green");
		}
		out("");
		out("Note: the foreign-key constraint name is still `fk_core_level`. Constraint names are scoped to their table and only rename via DROP/CREATE; this is cosmetic and will not affect functionality.", "yellow");
	}

	// ── migrate diff (AutoMigrator schema diff) ─────

	/**
	 * Detect and consume a global `--offline` flag (or WHEELS_OFFLINE=1
	 * environment variable): the CLI must not phone home. migrate/db accept
	 * the flag (a no-op for their localhost bridge); new() skips its update
	 * check; packages fails fast with a clear message.
	 */
	public boolean function $consumeOfflineFlag(required array args) {
		var found = false;
		for (var a in arguments.args) {
			if (a == "--offline") {
				found = true;
				break;
			}
		}
		// Assign both ways, never only set: the stdio MCP server reuses one
		// Module instance (and request) across tool calls, so a single
		// offline=true call must not stick for every call after it.
		variables.offline = found;
		request.$wheelsOffline = $isOffline();
		return found;
	}

	/**
	 * True when offline mode is active: --offline flag seen, or
	 * WHEELS_OFFLINE=1 / true in the environment.
	 */
	public boolean function $isOffline() {
		if (structKeyExists(variables, "offline") && variables.offline) {
			return true;
		}
		try {
			var env = server.system.environment.WHEELS_OFFLINE ?: "";
			return env == "1" || compareNoCase(env, "true") == 0;
		} catch (any e) {
			return false;
		}
	}

	/**
	 * `wheels migrate diff [Model] [--rename OLD:NEW] [--hints JSON]
	 * [--threshold 0-1] [--name migrationName] [--write]`
	 *
	 * Previews the schema diff between a model (or all models) and the
	 * database via the AutoMigrator bridge. Read-only unless --write.
	 */
	private string function runMigrationDiff(required array args) {
		var opts = $parseMigrateDiffArgs(args);

		var serverPort = $requireOwnRunningServer([
			"Diffing migrations requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		out(opts.write ? "Writing migration diff..." : "Previewing migration diff...", "cyan");

		var diffUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=diff&format=json" & $buildDiffBridgeUrl(opts);

		var httpResult = "";
		try {
			httpResult = opts.write ? makeBridgePost(diffUrl) : makeHttpRequest(diffUrl);
		} catch (any httpErr) {
			throw(
				type = "MigrationError",
				message = "Diff failed (connection error): #httpErr.message#",
				detail = httpErr.detail ?: ""
			);
		}

		var parsed = isJSON(httpResult) ? deserializeJSON(httpResult) : {};
		if (!(parsed.success ?: false)) {
			out(parsed.message ?: "Diff failed.", "red");
		}
		$throwIfBridgeRefused(parsed, "Diff failed — see the message above.");

		$renderDiffResult(parsed, opts.write);
		return "";
	}

	/**
	 * Parse the `migrate diff` argv into a normalized opts struct.
	 * Public for specs. Accepted forms:
	 *   wheels migrate diff                          → diffAll preview
	 *   wheels migrate diff User                     → single-model preview
	 *   --rename OLD:NEW (repeatable)                → renames hint
	 *   --rename User.OLD:NEW (diffAll form)         → per-model renames hint
	 *   --hints '{"renames":{...}}'                  → raw hints JSON, merged
	 *   --threshold 0.85 --name my_migration --write
	 */
	public struct function $parseMigrateDiffArgs(required array args) {
		var rv = {
			model = "",
			hints = {},
			threshold = "",
			name = "",
			write = false
		};

		// Positional: args[2] is the model when it isn't a flag.
		var hasModel = false;
		if (arrayLen(arguments.args) >= 2 && left(arguments.args[2], 2) != "--") {
			rv.model = arguments.args[2];
			hasModel = true;
		}

		// --rename is repeatable: --rename a b is one pair (space form) OR
		// --rename=a:b (equals form). Collect raw tokens first.
		var renames = [];
		var i = hasModel ? 3 : 2;
		while (i <= arrayLen(arguments.args)) {
			var token = arguments.args[i];
			if (token == "--rename" && i < arrayLen(arguments.args)) {
				arrayAppend(renames, arguments.args[i + 1]);
				i++;
			} else if (left(token, 9) == "--rename=" && len(token) > 9) {
				arrayAppend(renames, mid(token, 10, 9999));
			} else if (left(token, 8) == "--hints=" && len(token) > 8) {
				try {
					var decoded = deserializeJSON(mid(token, 9, 9999));
					if (isStruct(decoded)) {
						structAppend(rv.hints, decoded, true);
					}
				} catch (any e) {
					throw(
						type = "Wheels.InvalidArguments",
						message = "--hints must be valid JSON: #e.message#"
					);
				}
			} else if (left(token, 12) == "--threshold=" && len(token) > 12) {
				var threshold = mid(token, 13, 9999);
				if (!isNumeric(threshold) || threshold < 0 || threshold > 1) {
					throw(
						type = "Wheels.InvalidArguments",
						message = "--threshold must be a number between 0 and 1."
					);
				}
				rv.threshold = threshold;
			} else if (left(token, 7) == "--name=" && len(token) > 7) {
				rv.name = mid(token, 8, 9999);
			} else if (token == "--write") {
				rv.write = true;
			}
			i++;
		}

		// Normalize the collected rename pairs into hints.renames.
		if (arrayLen(renames)) {
			var renamesOut = {};
			for (var pair in renames) {
				if (find(":", pair) == 0) {
					throw(
						type = "Wheels.InvalidArguments",
						message = "Invalid --rename pair '#pair#' — expected OLD:NEW (or Model.OLD:NEW for diffAll)."
					);
				}
				var oldName = trim(listFirst(pair, ":"));
				var newName = trim(listLast(pair, ":"));
				if (!len(oldName) || !len(newName)) {
					throw(
						type = "Wheels.InvalidArguments",
						message = "Invalid --rename pair '#pair#' — expected OLD:NEW (or Model.OLD:NEW for diffAll)."
					);
				}
				if (len(rv.model)) {
					renamesOut[oldName] = newName;
				} else if (find(".", oldName) > 0) {
					// diffAll form: Model.OLD:NEW → hints.renames.Model.OLD = NEW
					var modelName = trim(listFirst(oldName, "."));
					var column = trim(listLast(oldName, "."));
					if (!structKeyExists(renamesOut, modelName)) {
						renamesOut[modelName] = {};
					}
					renamesOut[modelName][column] = newName;
				} else {
					renamesOut[oldName] = newName;
				}
			}
			rv.hints.renames = structKeyExists(rv.hints, "renames") ? rv.hints.renames : {};
			structAppend(rv.hints.renames, renamesOut, false);
		}

		return rv;
	}

	/**
	 * Build the /wheels/cli query-string suffix for the diff command.
	 * Pure string building — public for specs.
	 */
	public string function $buildDiffBridgeUrl(required struct opts) {
		var query = "";
		if (len(arguments.opts.model)) {
			query &= "&modelName=#urlEncodedFormat(arguments.opts.model)#";
		}
		if (structCount(arguments.opts.hints)) {
			query &= "&hints=#urlEncodedFormat(serializeJSON(arguments.opts.hints))#";
		}
		if (len(arguments.opts.threshold)) {
			query &= "&threshold=#urlEncodedFormat(arguments.opts.threshold)#";
		}
		if (arguments.opts.write) {
			query &= "&write=true";
			if (len(arguments.opts.name)) {
				query &= "&name=#urlEncodedFormat(arguments.opts.name)#";
			}
		}
		return query;
	}

	/**
	 * Coerce a diff-payload field to a printable string.
	 *
	 * AutoMigrator entries are structs (`{name, type, from, to, …}`).
	 * Interpolating one (`"#col#"` / `"#suggestion.from#"` when `from` is
	 * itself a struct) throws `Can't cast Complex Object Type [Struct] to
	 * String` — the generate-auth User table hits this via nested
	 * `changeColumns.from` / `.to`. Prefer scalar `name` / `from` / `to` /
	 * `type` when present. Public for specs.
	 */
	public string function $stringifyDiffValue(required any value, fallback = "") {
		if (isSimpleValue(arguments.value)) {
			return toString(arguments.value);
		}
		if (isStruct(arguments.value)) {
			var preferred = ["name", "from", "to", "type"];
			for (var key in preferred) {
				if (structKeyExists(arguments.value, key) && isSimpleValue(arguments.value[key])) {
					return toString(arguments.value[key]);
				}
			}
		}
		return arguments.fallback;
	}

	/**
	 * Read a changeColumn `from` / `to` node. AutoMigrator emits
	 * `{type, size, scale, nullable}`; rename/suggest emit a bare name
	 * string. Never interpolates the struct itself.
	 */
	public string function $diffTypeLabel(required any node, fallback = "?") {
		if (isStruct(arguments.node) && structKeyExists(arguments.node, "type") && isSimpleValue(arguments.node.type)) {
			return toString(arguments.node.type);
		}
		if (isSimpleValue(arguments.node) && len(toString(arguments.node))) {
			return toString(arguments.node);
		}
		return arguments.fallback;
	}

	/**
	 * Render a diff bridge response. Human-readable column listing per
	 * model, with a trailer when previewing.
	 *
	 * Public for specs. Per-array printers keep this orchestrator under
	 * the complexity gate; they still force every field through
	 * `$stringifyDiffValue` / `$diffTypeLabel` so a struct cannot hit
	 * the Struct-to-String cast.
	 */
	public void function $renderDiffResult(required struct parsed, required boolean write) {
		var diffs = $diffResultModels(arguments.parsed);
		var anyOutput = false;
		for (var modelKey in diffs) {
			var diff = diffs[modelKey];
			if (!isStruct(diff)) {
				continue;
			}
			$renderDiffModelHeading(diff, modelKey);
			if ($renderDiffAddColumns(diff)) {
				anyOutput = true;
			}
			if ($renderDiffRemoveColumns(diff)) {
				anyOutput = true;
			}
			if ($renderDiffChangeColumns(diff)) {
				anyOutput = true;
			}
			if ($renderDiffRenameColumns(diff)) {
				anyOutput = true;
			}
			if ($renderDiffSuggestedRenames(diff)) {
				anyOutput = true;
			}
		}
		$renderDiffFooter(anyOutput, arguments.write);
	}

	/**
	 * Single-model envelope is `parsed.model`; diffAll is `parsed.models`.
	 */
	public struct function $diffResultModels(required struct parsed) {
		if (structKeyExists(arguments.parsed, "model")) {
			return { "": arguments.parsed.model };
		}
		if (structKeyExists(arguments.parsed, "models") && isStruct(arguments.parsed.models)) {
			return arguments.parsed.models;
		}
		return {};
	}

	public void function $renderDiffModelHeading(required struct diff, required any modelKey) {
		var raw = arguments.modelKey;
		if (structKeyExists(arguments.diff, "modelName")) {
			raw = arguments.diff.modelName;
		}
		var fallback = "model";
		if (isSimpleValue(arguments.modelKey)) {
			fallback = toString(arguments.modelKey);
		}
		out("");
		out("--- " & $stringifyDiffValue(raw, fallback) & " ---", "bold");
	}

	public boolean function $renderDiffAddColumns(required struct diff) {
		var printed = false;
		for (var col in $diffColumnArray(arguments.diff, "addColumns")) {
			if (isStruct(col)) {
				out(
					"  + add    " & $diffStructField(col, "name")
						& " (" & $diffStructField(col, "type") & ")",
					"green"
				);
			} else {
				out("  + add    " & $stringifyDiffValue(col), "green");
			}
			printed = true;
		}
		return printed;
	}

	public boolean function $renderDiffRemoveColumns(required struct diff) {
		var printed = false;
		for (var col in $diffColumnArray(arguments.diff, "removeColumns")) {
			var removed = $diffStructField(col, "name");
			out("  - remove " & removed, "red");
			out("      (if this is a rename, use --rename " & removed & ":newName)", "yellow");
			printed = true;
		}
		return printed;
	}

	public boolean function $renderDiffChangeColumns(required struct diff) {
		var printed = false;
		for (var col in $diffColumnArray(arguments.diff, "changeColumns")) {
			// Nested from/to are structs — extract .type; never stringify from/to.
			out(
				"  ~ change " & $diffStructField(col, "name")
					& " (" & $diffStructType(col, "from")
					& " -> " & $diffStructType(col, "to") & ")",
				"yellow"
			);
			printed = true;
		}
		return printed;
	}

	public boolean function $renderDiffRenameColumns(required struct diff) {
		var printed = false;
		for (var col in $diffColumnArray(arguments.diff, "renameColumns")) {
			if (isStruct(col)) {
				out(
					"  ~ rename " & $diffStructField(col, "from", "?")
						& " -> " & $diffStructField(col, "to", "?"),
					"yellow"
				);
			} else {
				out("  ~ rename " & $stringifyDiffValue(col) & " -> ?", "yellow");
			}
			printed = true;
		}
		return printed;
	}

	public boolean function $renderDiffSuggestedRenames(required struct diff) {
		var printed = false;
		for (var suggestion in $diffColumnArray(arguments.diff, "suggestedRenames")) {
			// Elvis (`from ?: "?"`) returns a struct when `from` is nested.
			if (isStruct(suggestion)) {
				out(
					"  ? suggest " & $diffStructField(suggestion, "from", "?")
						& " -> " & $diffStructField(suggestion, "to", "?")
						& " (" & $diffStructField(suggestion, "confidence") & ")",
					"cyan"
				);
			} else {
				out("  ? suggest " & $stringifyDiffValue(suggestion, "?") & " -> ? ()", "cyan");
			}
			printed = true;
		}
		return printed;
	}

	public void function $renderDiffFooter(required boolean anyOutput, required boolean write) {
		if (!arguments.anyOutput) {
			out("No differences found — models and database are in sync.", "green");
		}
		out("");
		if (arguments.write) {
			out("Migration file(s) written.", "green");
		} else {
			out("Preview only — pass --write to commit the migration file(s).", "yellow");
		}
	}

	/**
	 * Read a named field from a column struct, or stringify a bare value.
	 * Avoids Elvis (`?:`) at the call site — `?` counts as a complexity
	 * decision and is what pushed `$renderDiffResult` over the gate.
	 */
	public string function $diffStructField(required any col, required string field, fallback = "") {
		if (!isStruct(arguments.col)) {
			return $stringifyDiffValue(arguments.col, arguments.fallback);
		}
		if (!structKeyExists(arguments.col, arguments.field)) {
			return arguments.fallback;
		}
		return $stringifyDiffValue(arguments.col[arguments.field], arguments.fallback);
	}

	public string function $diffStructType(required any col, required string field, fallback = "?") {
		if (!isStruct(arguments.col)) {
			return arguments.fallback;
		}
		if (!structKeyExists(arguments.col, arguments.field)) {
			return arguments.fallback;
		}
		return $diffTypeLabel(arguments.col[arguments.field], arguments.fallback);
	}

	/**
	 * Safe array read for a diff key. Missing / non-array keys become [].
	 */
	private array function $diffColumnArray(required struct diff, required string key) {
		if (!structKeyExists(arguments.diff, arguments.key) || !isArray(arguments.diff[arguments.key])) {
			return [];
		}
		return arguments.diff[arguments.key];
	}

	// ── Seed Execution ──────────────────────────────

	private string function runSeed(string mode = "auto", string environment = "", string models = "", string count = "") {
		var serverPort = $requireOwnRunningServer([
			"Seeding requires a running server bound to this project.",
			"Start this project's own server with: wheels start (it registers the server as this project's)"
		]);

		out("Running database seeds...", "cyan");

		var seedUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=dbSeed&format=json&mode=#mode#";
		if (len(environment)) {
			seedUrl &= "&environment=#environment#";
		}
		if (len(arguments.models)) {
			seedUrl &= "&models=#urlEncodedFormat(arguments.models)#";
		}
		if (len(arguments.count)) {
			seedUrl &= "&count=#arguments.count#";
		}

		// dbSeed writes data — POST + reload password.
		var httpResult = "";
		try {
			httpResult = makeBridgePost(seedUrl);
		} catch (any httpErr) {
			throw(
				type    = "SeedError",
				message = "Seeding failed (connection error): #httpErr.message#",
				detail  = httpErr.detail ?: ""
			);
		}

		// parseCliResponse throws Wheels.Cli.CommandFailed on success:false.
		// Previously the result.message check used `result.message` but the
		// framework's outer catch sets `messages` (plural) — see issue #2315.
		var result = parseCliResponse(httpResult, "Seeding");

		if (structKeyExists(result, "totalCreated")) {
			out("Seeded: #result.totalCreated# created, #result.totalSkipped# skipped", "green");
		} else {
			out("Seeding completed.", "green");
		}

		return "";
	}

	// ── DB Commands ─────────────────────────────────

	/**
	 * Reset database: run pending migrations and reseed
	 */
	private string function dbReset(required struct opts) {
		var force = arguments.opts.force;
		var skipSeed = arguments.opts["skip-seed"];

		if (!force) {
			out("This will run pending migrations and reseed the database.", "yellow");
			out("Use --force to confirm: wheels db reset --force", "yellow");
			return "";
		}

		// Step 1: Migrate
		try {
			out("Running migrations...", "cyan");
			runMigration("latest");
		} catch (any e) {
			out("Migration failed: #e.message#", "red");
			// #3081: a refusal (e.g. ServerNotRunning) or a failed migration
			// must reach the exit code — swallowing it (return "") made
			// `db reset --force` report success while the schema never moved.
			// `wheels migrate latest` and `wheels seed` already exit non-zero
			// on the same refusal; this aligns `db reset` with them.
			rethrow;
		}

		// Step 2: Seed (unless skipped)
		if (!skipSeed) {
			out("Running seeds...", "cyan");
			runSeed("auto", "");
		}

		out("");
		out("Database reset complete.", "green");
		return "";
	}

	/**
	 * Show migration status
	 */
	private string function dbStatus(required struct opts) {
		var pendingOnly = arguments.opts.pending;

		var serverPort = $requireRunningServer();

		try {
			var statusUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=dbStatus&format=json";
			var response = makeHttpRequest(statusUrl);
			// Use parseCliResponse so a framework success:false surfaces with
			// the canonical `messages` payload instead of leaving the user
			// guessing why the status command "failed". See issue #2315.
			var data = parseCliResponse(response, "Database status");

			out("Migration Status", "bold");
			out(repeatString("=", 70));

			var fmt = "%-16s %-30s %-10s %-19s";
			out(sprintf(fmt, "Version", "Description", "Status", "Applied"));
			out(repeatString("-", 70));

			for (var m in data.migrations) {
				if (pendingOnly && m.status != "pending") continue;

				var statusColor = m.status == "applied" ? "green" : "yellow";
				var appliedAt = structKeyExists(m, "appliedAt") && len(m.appliedAt) ? m.appliedAt : "-";
				out(sprintf(fmt, m.version, left(m.description, 30), m.status, appliedAt), statusColor);
			}

			out("");
			out("Total: #data.summary.total# | Applied: #data.summary.applied# | Pending: #data.summary.pending#", "cyan");

		} catch (any e) {
			out("Error fetching migration status: #e.message#", "red");
		}

		return "";
	}

	/**
	 * Show current database schema version
	 */
	private string function dbVersion(required struct opts) {
		var detailed = arguments.opts.detailed;

		var serverPort = $requireRunningServer();

		try {
			var versionUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=dbVersion&format=json";
			var response = makeHttpRequest(versionUrl);
			// Use parseCliResponse so framework errors surface — issue #2315.
			var data = parseCliResponse(response, "Database version");

			out("Database version: #data.version#", "bold");

			if (detailed) {
				// Also fetch status for extra detail
				var statusUrl = "#$serverUrlBase(serverPort)#/wheels/cli?command=dbStatus&format=json";
				var statusResponse = makeHttpRequest(statusUrl);
				var statusData = parseCliResponse(statusResponse, "Database status");

				if (arrayLen(statusData.migrations)) {
					// Find last applied migration
					var lastApplied = "";
					for (var m in statusData.migrations) {
						if (m.status == "applied") lastApplied = m;
					}
					if (isStruct(lastApplied)) {
						var appliedAt = structKeyExists(lastApplied, "appliedAt") && len(lastApplied.appliedAt) ? lastApplied.appliedAt : "unknown";
						out("Last migration:   #lastApplied.description# (applied #appliedAt#)");
					}

					out("Total migrations: #statusData.summary.total#");
					out("Pending:          #statusData.summary.pending#");

					// Show next pending
					if (statusData.summary.pending > 0) {
						for (var m in statusData.migrations) {
							if (m.status == "pending") {
								out("Next:             #m.version# -- #m.description#");
								break;
							}
						}
					}
				}
			}

		} catch (any e) {
			out("Error fetching database version: #e.message#", "red");
		}

		return "";
	}

	// ── Upgrade Check ────────────────────────────────

	/**
	 * Scan app for breaking changes between current and target version.
	 *
	 * Breaking findings throw Wheels.UpgradeCheckFailed after the report is
	 * flushed (same pattern as validate()'s Wheels.ValidationFailed), so the
	 * command exits non-zero and can gate CI. Advisory findings never affect
	 * the exit code. `format="json"` replaces the human report with a single
	 * JSON document for pipelines.
	 */
	private string function runUpgradeCheck(string targetVersion = "", string format = "", boolean strict = false) {
		var jsonMode = lCase(arguments.format) == "json";
		var currentVersion = $upgradeResolveCurrentVersion();

		// Determine target version. Throws Wheels.UpgradeCheckFailed when no
		// --to= was given and the latest release can't be looked up, so a CI
		// gate never passes without having scanned anything.
		var target = $upgradeResolveTargetVersion(arguments.targetVersion, jsonMode, arguments.strict);

		// The checks below come from this CLI: its bundled app template and the
		// rules it ships with. A CLI older than --to can't know what a newer
		// release changed, so say so instead of a clean report (#4154). A
		// warning only: it never changes the exit code.
		var cliVersion = $displayVersion();
		var cliBehind = $upgradeCliBehindTarget(cliVersion, target);
		var cliWarning = cliBehind
			? "This CLI is #cliVersion#; its checks and app template only know releases up to #cliVersion#, so this report can miss what #target# changed. Upgrade the CLI first (brew upgrade wheels, scoop update wheels, or your apt/yum package) and run the check again."
			: "";

		if (!jsonMode) {
			out("Current version: #currentVersion#", "bold");
			out("Target version:  #target#", "bold");
			out("");
			if (cliBehind) {
				out(cliWarning, "yellow");
				out("");
			}
		}

		// Compare major versions
		var currentMajor = val(listFirst(currentVersion, "."));
		var targetMajor = val(listFirst(target, "."));
		var sameMajor = (currentMajor == targetMajor);
		var crosses42 = $upgradeCrosses42(currentVersion, target);

		if (crosses42 && sameMajor && !jsonMode) {
			out("#currentVersion# -> #target#: no breaking framework changes, but 4.2 changes app-owned files and some behaviour.", "green");
			out("Checking the 4.1 -> 4.2 items, then code left over from 3.x...", "green");
			out("Also read the guide's database-specific changes (MySQL, Oracle, SQLite), which a source scan can't detect.", "green");
			out("");
		} else if (sameMajor && !jsonMode) {
			out("Same major version — no new breaking changes in this upgrade.", "green");
			out(currentMajor >= 4
				? "Scanning for code left over from 3.x and for opt-in recommendations..."
				: "Scanning for opt-in recommendations...", "green");
			out("");
		}

		var checks = $upgradeBuildChecks(currentMajor, targetMajor, target);
		if (crosses42) {
			checks = $upgradeAppendChecks4x2(checks, target);
		}
		checks = $upgradeAppendTemplateFixChecks(checks, target);

		// Run checks. Matched checks land in `issues` (severity=breaking) or
		// `advisories` (severity=advisory); unmatched land in `passed`.
		var checkResults = $upgradeRunChecks(checks);
		var issues = checkResults.issues;
		var advisories = checkResults.advisories;
		var passed = checkResults.passed;

		// The version-appropriate guide + the soft-landing adapter, surfaced
		// whenever breaking findings are reported (and always in JSON output).
		var guideUrl = crosses42 && sameMajor ? $upgradeGuide4x2Url() : new services.GuidesLink().link(
			"upgrading/" & (targetMajor >= 4 ? "3x-to-4x" : "2x-to-3x") & "/",
			target
		);

		// `success` must reflect every condition that produces a non-zero
		// exit, otherwise `jq .success` and `$?` disagree when --strict is
		// active with advisory-only findings (#2963 review round 1).
		var strictAdvisoryFail = arguments.strict && arrayLen(advisories) > 0;

		// JSON mode — one machine-readable document, no human report. The
		// breaking-findings throw below still fires so pipelines can gate on
		// the exit code without parsing stdout.
		if (jsonMode) {
			out(serializeJSON({
				"currentVersion": currentVersion,
				"targetVersion": target,
				"success": arrayLen(issues) == 0 && !strictAdvisoryFail,
				"strict": arguments.strict,
				"breaking": issues,
				"advisories": advisories,
				"passed": passed,
				"guide": guideUrl,
				"cliVersion": cliVersion,
				"cliBehindTarget": cliBehind,
				"warnings": cliBehind ? [cliWarning] : []
			}));
		} else {
			$upgradePrintReport(issues, advisories, passed, guideUrl, targetMajor);
		}

		// Throw after the full report flushes — breaking findings exit
		// non-zero (CI gate), advisories and all-clear exit 0. Mirrors
		// validate()'s Wheels.ValidationFailed convention.
		if (arrayLen(issues)) {
			throw(
				type = "Wheels.UpgradeCheckFailed",
				message = "Upgrade check found #arrayLen(issues)# breaking change(s) — see the report above."
			);
		}

		// #2963: --strict escalates advisory findings to the same hard-fail
		// path. Reuses Wheels.UpgradeCheckFailed so CI pipelines that already
		// filter on the breaking-case type pick the strict case up too. The
		// breaking branch above already returned, so this fires only when
		// strict mode is on AND at least one advisory matched but no
		// breaking finding did.
		if (arguments.strict && arrayLen(advisories)) {
			throw(
				type = "Wheels.UpgradeCheckFailed",
				message = "Upgrade check found #arrayLen(advisories)# advisory finding(s) and --strict is set — see the report above."
			);
		}

		return "";
	}

	/**
	 * Detect the app's current Wheels version. Prefer wheels.json (post-rename)
	 * and fall back to box.json so apps with pre-rename vendor/wheels/ committed
	 * in their repo still work. The fallback can be removed two releases after
	 * the wheels.json rename ships in stable.
	 */
	private string function $upgradeResolveCurrentVersion() {
		var manifestPath = variables.projectRoot & "/vendor/wheels/wheels.json";
		if (!fileExists(manifestPath)) {
			manifestPath = variables.projectRoot & "/vendor/wheels/box.json";
		}
		var currentVersion = "unknown";
		if (fileExists(manifestPath)) {
			try {
				var manifestData = deserializeJSON(fileRead(manifestPath));
				currentVersion = manifestData.version ?: "unknown";
			} catch (any e) {}
		}
		// 3.0 GA's vendor/wheels/box.json carries no version, and there is no
		// wheels.json: the version only lives in the framework's own
		// onapplicationstart (`application.$wheels.version = "3.0.0"`). 2.x
		// kept the framework at the webroot's wheels/ (#3939).
		if (!len(currentVersion) || currentVersion == "unknown" || find("@", currentVersion)) {
			for (var startFile in [
				"/vendor/wheels/events/onapplicationstart.cfc",
				"/vendor/wheels/events/onapplicationstart.cfm",
				"/wheels/events/onapplicationstart.cfm"
			]) {
				if (!fileExists(variables.projectRoot & startFile)) continue;
				try {
					var hit = reFind(
						'application\.\$wheels\.version\s*=\s*["'']([0-9][^"'']*)["'']',
						fileRead(variables.projectRoot & startFile),
						1,
						true
					);
					if (hit.pos[1] && arrayLen(hit.pos) > 1) {
						return mid(fileRead(variables.projectRoot & startFile), hit.pos[2], hit.len[2]);
					}
				} catch (any e) {}
			}
		}
		return currentVersion;
	}

	/**
	 * Determine the target version: the explicit --to= value when supplied,
	 * otherwise the latest GitHub release. When the lookup fails (offline,
	 * GitHub rate limit, unexpected response) the error is printed — as a
	 * JSON document in JSON mode — and Wheels.UpgradeCheckFailed is thrown,
	 * so `upgrade check` exits non-zero instead of reporting success without
	 * scanning anything.
	 */
	private string function $upgradeResolveTargetVersion(
		required string targetVersion,
		required boolean jsonMode,
		boolean strict = false
	) {
		var target = trim(arguments.targetVersion);
		if (len(target)) {
			return target;
		}
		var reason = "";
		try {
			var response = $latestReleaseResponse();
			// Only parse a JSON body: an offline proxy page or an HTML error
			// would otherwise surface as a JSON syntax error, not the status.
			var releaseData = isJSON(response.body) ? deserializeJSON(response.body) : {};
			if (response.status == 200 && isStruct(releaseData) && structKeyExists(releaseData, "tag_name") && isSimpleValue(releaseData.tag_name)) {
				target = trim(replace(releaseData.tag_name, "v", ""));
			}
			if (!len(target)) {
				reason = "HTTP #response.status#";
				// GitHub error bodies (rate limit, not found) carry a `message`.
				if (isStruct(releaseData) && structKeyExists(releaseData, "message") && isSimpleValue(releaseData.message)) {
					reason &= ": " & releaseData.message;
				}
			}
		} catch (any e) {
			reason = e.message;
		}
		if (len(target)) {
			return target;
		}

		var fetchMsg = "Could not determine the latest Wheels version from GitHub"
			& (len(reason) ? " (#reason#)" : "")
			& ". Use --to=<version> to specify the target version.";
		if (arguments.jsonMode) {
			out(serializeJSON({
				"success": false,
				"strict": arguments.strict,
				"error": fetchMsg
			}));
		} else {
			out(fetchMsg, "red");
		}
		// throw maps to non-zero exit; return "" would let a CI gate pass
		// without scanning anything (and bypass --strict).
		throw(type = "Wheels.UpgradeCheckFailed", message = fetchMsg);
	}

	/**
	 * GET the latest Wheels release from the GitHub API: `{status, body}`.
	 *
	 * An external HTTPS URL, so it goes through the cfhttp-based HttpClient
	 * (TLS, redirects), not makeHttpRequest(): that one rides $httpExchange,
	 * the raw-socket transport reserved for the local dev server, which
	 * speaks plain HTTP and cannot reach https://api.github.com.
	 */
	private struct function $latestReleaseResponse() {
		var response = new services.packages.HttpClient(timeoutSeconds = 15).get(
			"https://api.github.com/repos/wheels-dev/wheels/releases/latest",
			{"Accept": "application/vnd.github+json"}
		);
		if (isBinary(response.body)) {
			response.body = charsetEncode(response.body, "utf-8");
		}
		response.body = trim(response.body);
		return response;
	}

	/**
	 * True when this CLI's own version is older than the target (#4154), so its
	 * checks and bundled template can't know what the target release changed.
	 * Compares MAJOR.MINOR.PATCH only (a `-dev` or snapshot suffix doesn't
	 * matter). An unstamped development build (major 0) or an unparseable
	 * version is treated as unknown: no warning. Public for specs.
	 */
	public boolean function $upgradeCliBehindTarget(required string cliVersion, required string target) {
		var semver = new services.SemVer();
		try {
			var cliBase = semver.format(semver.parse(arguments.cliVersion));
			if (val(listFirst(cliBase, ".")) == 0) {
				return false;
			}
			return semver.compare(cliBase, semver.format(semver.parse(arguments.target))) < 0;
		} catch (any e) {
			return false;
		}
	}

	/**
	 * Build the upgrade-check definitions for the given current/target major
	 * version pair. Each entry may set `severity` to "breaking" (default,
	 * gated by major-version-bump scenarios) or "advisory" (runs regardless).
	 */
	private array function $upgradeBuildChecks(required numeric currentMajor, required numeric targetMajor, string target = "") {
		var checks = [];

		// 2.x -> 3.x
		if (arguments.currentMajor <= 2 && arguments.targetMajor >= 3) {
			// 2.x plugins lived at the webroot's /plugins (the previous
			// `app/plugins` path never existed in any Wheels layout, so the
			// check was dead). The 3.x -> 4.x block adds an identical root
			// /plugins check, so skip this one on a 2.x -> 4.x jump to avoid
			// reporting the same directory twice.
			if (arguments.targetMajor < 4) {
				arrayAppend(checks, {
					description: "Legacy plugin directory",
					pattern: "",
					checkType: "directory",
					path: "plugins",
					fix: "Migrate plugins to packages installed under vendor/ (wheels packages add <name>)"
				});
			}
		}

		// 3.x -> 4.x. Checks for code that 4.x removed or deprecated also run
		// on an app already on 4.x: they only match leftover code, and an app
		// that swapped the framework before checking would otherwise hear
		// "no known breaking changes" with 3.x code still in place (#3939).
		// Checks for defaults that changed in 4.0, and for things that are only
		// deprecated (plugins/, paginationLinks(): still working on 4.x, and
		// `wheels new` itself scaffolds plugins/), are jumpOnly: they apply to
		// an app actually coming from 3.x and are dropped below otherwise.
		var jump34 = arguments.currentMajor <= 3 && arguments.targetMajor >= 4;
		var on4 = arguments.currentMajor >= 4 && arguments.targetMajor >= 4;
		if (jump34 || on4) {
			// An empty or missing plugins/ doesn't mean the app has no plugins:
			// 3.x apps declare them in box.json (installed into plugins/ by the
			// next box install), and 3.0's deletePluginDirectories=true default
			// can leave the folder empty at runtime. So this also reports
			// box.json plugin dependencies and code that reads
			// application.wheels.plugins.
			arrayAppend(checks, {
				description: "Legacy plugins (deprecated as of 4.0, removed in 5.0)",
				jumpOnly: true,
				pattern: "",
				checkType: "plugins",
				path: "plugins",
				references: {
					pattern: "application\.wheels\.plugins\b",
					checkType: "grep",
					scanDir: "app",
					extensions: "cfc,cfm",
					scanTargets: [
						{path: "Application.cfc"},
						{path: "public/Application.cfc"},
						{path: "config", extensions: "cfm,cfc", recurse: true}
					],
					skipPackages: true
				},
				fix: "Migrate plugins to packages installed under vendor/ (wheels packages add <name>), or to the 4.x built-in that replaces them, and remove their box.json dependencies (box install puts them back in plugins/)"
			});
			// application.wirebox → application.wheelsdi (guide item 10). The
			// hardest real-world case is an Application.cfc bootstrap that
			// calls `new wirebox.system.ioc.Injector(...)` — the WireBox
			// package no longer ships in vendor/wheels/ — so scan the root and
			// public/ Application.cfc (where 3.x apps keep theirs) and config/
			// in addition to app/. Packages under app/ (e.g. app/lib/logbox) are
			// third-party code that uses WireBox itself, not the app, so they
			// are skipped.
			arrayAppend(checks, {
				description: "Direct WireBox references (application.wirebox / wirebox.system.ioc)",
				pattern: "application\.wirebox|wirebox\.system\.ioc",
				checkType: "grep",
				scanDir: "app",
				extensions: "cfc,cfm",
				scanTargets: [
					{path: "Application.cfc"},
					{path: "public/Application.cfc"},
					{path: "config", extensions: "cfm,cfc", recurse: true}
				],
				skipPackages: true,
				fix: "Use service() / application.wheelsdi instead of application.wirebox; replace `new wirebox.system.ioc.Injector(...)` bootstraps with `new wheels.Injector(""wheels.Bindings"")` (the constructor requires the bindings path). The legacy adapter does NOT shim this item."
			});
			// renderPage()/renderPageToString() were renamed in 2.0 (to renderView()
			// and renderView(returnAs="string")); old code that still calls them
			// throws at first render on 4.x unless the optional
			// wheels-legacy-adapter package shims them.
			arrayAppend(checks, {
				description: "renderPage()/renderPageToString(), renamed to renderView() in 2.0",
				pattern: "renderPage(ToString)?\s*\(",
				checkType: "grep",
				scanDir: "app",
				extensions: "cfc,cfm",
				fix: 'Replace renderPage() with renderView() and renderPageToString() with renderView(returnAs="string"), or install the soft-landing shim: wheels packages add wheels-legacy-adapter'
			});
			// HSTS defaults on in production (guide item 2, ##2081). Advisory:
			// fires on SecurityHeaders usage so proxied/LB setups know the
			// header now emits by default.
			arrayAppend(checks, {
				description: "SecurityHeaders middleware — HSTS defaults on in production in 4.0 (advisory)",
				jumpOnly: true,
				severity: "advisory",
				pattern: "new\s+wheels\.middleware\.SecurityHeaders",
				checkType: "grep",
				scanDir: "config",
				extensions: "cfm,cfc",
				fix: "4.0 emits Strict-Transport-Security (max-age=31536000; includeSubDomains) by default in production. Pass hsts=false to the middleware if your load balancer already sets it."
			});
			// CSRF cookie now sets SameSite (guide item 6, ##2035). Advisory:
			// fires on CSRF protection usage — same-site flows are unaffected,
			// but cross-site POSTs from third-party frames will break.
			arrayAppend(checks, {
				description: "CSRF cookie sets SameSite in 4.0 (advisory: review cross-site POST flows)",
				jumpOnly: true,
				severity: "advisory",
				pattern: "protectsFromForgery",
				checkType: "grep",
				scanDir: "app",
				extensions: "cfc",
				fix: "The CSRF cookie now sets the SameSite attribute. Cross-site POSTs from third-party frames that relied on the missing attribute will break; same-site app flows are unaffected."
			});
			// CORS default flip — wildcard "*" → deny-all (#2039). A bare
			// `new wheels.middleware.Cors()` accepts no requests in 4.0.
			arrayAppend(checks, {
				description: "CORS middleware without allowOrigins (deny-all default in 4.0)",
				jumpOnly: true,
				pattern: "new\s+wheels\.middleware\.Cors\s*\(\s*\)",
				checkType: "grep",
				scanDir: "config",
				extensions: "cfm,cfc",
				fix: 'Pass allowOrigins explicitly: new wheels.middleware.Cors(allowOrigins="https://myapp.com")'
			});
			// RateLimiter hardened defaults (#2024 trustProxy=false, #2088
			// proxyStrategy="last"). Advisory only: the scan flags every
			// RateLimiter invocation regardless of current config, because
			// multi-line argument parsing is out of scope. Users whose
			// config already sets both flags should treat the hit as a
			// reminder to re-verify, not a false positive.
			arrayAppend(checks, {
				description: "RateLimiter middleware — defaults changed in 4.0 (advisory: review config)",
				jumpOnly: true,
				severity: "advisory",
				pattern: "new\s+wheels\.middleware\.RateLimiter",
				checkType: "grep",
				scanDir: "config",
				extensions: "cfm,cfc",
				fix: 'Advisory check — fires on every RateLimiter usage regardless of current config. 4.0 defaults: trustProxy=false, proxyStrategy="last". If your app sits behind a proxy or load balancer, confirm both flags are set explicitly.'
			});
			// allowEnvironmentSwitchViaUrl defaults to false in production
			// (#2076). Explicit `true` is now a security concern.
			arrayAppend(checks, {
				description: "allowEnvironmentSwitchViaUrl=true (default flipped to false in production)",
				jumpOnly: true,
				pattern: "allowEnvironmentSwitchViaUrl\s*=\s*true",
				checkType: "grep",
				scanDir: "config",
				extensions: "cfm,cfc",
				fix: "Re-enable only for controlled staging environments. The 4.0 default rejects ?environment=... in production."
			});
			// CSRF cookie key auto-generates when empty (#2054) but cookies
			// rotate on every deploy when that happens. Warn if config/ never
			// sets csrfCookieEncryptionSecretKey — the setting the framework
			// actually reads (vendor/wheels/controller/csrf.cfc). Only matters
			// when csrfStore="cookie" (default store is "session"), and
			// production throws Wheels.Security.MissingCsrfKey rather than
			// auto-generating an ephemeral key.
			// Only for apps that use the cookie store: the default (and an
			// explicit csrfStore="session") never reads the key (#3939). Not
			// jumpOnly: a 4.x app on the cookie store with no key throws
			// Wheels.Security.MissingCsrfKey in production, so an app that
			// swapped the framework first still needs to hear it.
			if ($upgradeConfigMatches('csrfStore\s*=\s*["'']cookie["'']')) {
				arrayAppend(checks, {
					description: "Missing csrfCookieEncryptionSecretKey (CSRF cookies rotate on every deploy when csrfStore=""cookie"")",
					pattern: "csrfCookieEncryptionSecretKey",
					checkType: "grep",
					scanDir: "config",
					extensions: "cfm,cfc",
					absent: true,
					fix: 'Set a stable key: set(csrfCookieEncryptionSecretKey = env("WHEELS_CSRF_KEY")).'
				});
			}
			// `wheels snippets` → `wheels generate snippets` rename (#1852).
			// Scan build / CI scripts; the CLI command is invoked from
			// outside the app's own .cfm/.cfc files.
			arrayAppend(checks, {
				description: "Legacy 'wheels snippets' invocation (renamed to 'wheels generate snippets')",
				pattern: "\bwheels\s+snippets\b",
				checkType: "grep",
				scanTargets: [
					{path: "Makefile"},
					{path: "package.json"},
					{path: ".github/workflows", extensions: "yml,yaml", recurse: true},
					{path: ".", extensions: "sh", recurse: false}
				],
				fix: "Rename to 'wheels generate snippets' in scripts, CI jobs, and IDE integrations."
			});
			// tests/specs/functions/ → tests/specs/functional/ rename (#1872).
			// `pattern` is intentionally empty — `checkType: "directory"` signals on
			// path existence and never reaches the grep loop. Do NOT replace this
			// with a benign regex: `reFindNoCase("", anyString)` matches every line,
			// so a future refactor that unifies the directory and grep branches
			// would silently false-positive on every scanned file otherwise.
			arrayAppend(checks, {
				description: "Legacy tests/specs/functions/ directory (renamed to functional/)",
				jumpOnly: true,
				pattern: "",
				checkType: "directory",
				path: "tests/specs/functions",
				fix: "Rename to tests/specs/functional/. No code changes required."
			});
			// Vite manifest strictness — viteStrictManifest defaults to true
			// in 4.0 (#2133). Missing manifest entries now throw in
			// production; flag any view that references the helpers so the
			// user knows the default has flipped.
			arrayAppend(checks, {
				description: "Vite asset helpers (viteStrictManifest defaults to true in 4.0)",
				jumpOnly: true,
				pattern: "viteScriptTag|viteStyleTag|vitePreloadTag",
				checkType: "grep",
				scanDir: "app/views",
				extensions: "cfm,cfc",
				fix: "Missing manifest entries throw Wheels.ViteAssetNotFound in production. Rebuild assets during deploy (npm run build) or set(viteStrictManifest=false) to restore 3.x silent fallback."
			});
			// paginationLinks() deprecation grep (#2714, replacement: paginationNav() per #1930).
			arrayAppend(checks, {
				description: "Deprecated paginationLinks() helper (renamed to paginationNav() in 4.0)",
				jumpOnly: true,
				pattern: "paginationLinks\s*\(",
				checkType: "grep",
				scanDir: "app/views",
				extensions: "cfm,cfc",
				fix: "Replace paginationLinks() with paginationNav() (the all-in-one nav helper) or compose firstPageLink/previousPageLink/pageNumberLinks/nextPageLink/lastPageLink directly. See https://github.com/wheels-dev/wheels/issues/1930."
			});
		}

		if (!jump34) {
			var kept = [];
			for (var c in checks) {
				if (!(c.jumpOnly ?: false)) arrayAppend(kept, c);
			}
			checks = kept;
		}

		// Test base classes from before 4.0, for any upgrade into 3.x or later
		// and for 4.x apps that still have them. Added once: the 2.x and 3.x
		// blocks used to add the same check, so a 3.0 app whose version read
		// as unknown saw it twice. Both are advisory: wheels.Testbox is an
		// alias of wheels.WheelsTest, and RocketUnit (wheels.Test) still runs
		// on 4.x; switching a RocketUnit suite's base class without
		// converting its tests breaks every test in it.
		if (arguments.targetMajor >= 3) {
			arrayAppend(checks, {
				description: "Deprecated test base class wheels.Testbox (an alias of wheels.WheelsTest, removed in 5.0)",
				severity: "advisory",
				pattern: 'extends\s*=\s*["'']wheels\.Testbox["'']',
				checkType: "grep",
				scanDir: "tests",
				extensions: "cfc",
				fix: 'Change to extends="wheels.WheelsTest". wheels.Testbox is an alias of it, so nothing else changes.'
			});
			arrayAppend(checks, {
				description: "RocketUnit test base class wheels.Test (deprecated; still runs on 4.x)",
				severity: "advisory",
				pattern: 'extends\s*=\s*["'']wheels\.Test["'']',
				checkType: "grep",
				scanDir: "tests",
				extensions: "cfc",
				fix: 'Keep extends="wheels.Test" until these tests are converted. RocketUnit tests (test_ methods, assert()) do not run under wheels.WheelsTest, which is BDD (describe/it/expect): convert a file, then switch its base class. See ' & new services.GuidesLink().link("upgrading/3x-to-4x/")
			});
		}

		// ─── Advisory entries — run regardless of version-jump ──────────
		// These are opt-in convention recommendations, not breaking changes.
		// They appear in the "Recommended Improvements" section of the
		// scanner output and never fail CI (exit code 0).

		// Suggest opt-in to <name>_id reference columns when t.references()
		// is used and the underscore flag is not yet set. The flag flips
		// the suffix produced by t.references() from `<x>id` to `<x>_id`,
		// matching Wheels model `belongsTo` defaults. See #2781 + #2802.
		//
		// Pre-check the flag across all of config/ before appending — the
		// check-struct schema doesn't support multi-condition AND logic, so
		// emitting the advisory unconditionally would fire on every app that
		// has already opted in (where advisory #2 is the relevant one) and
		// contradict reality. Walk config/ recursively to match advisory #2's
		// `scanDir: "config"` scope — users may set the flag in an
		// environment override file (e.g. config/production/settings.cfm) and
		// reading only config/settings.cfm would miss it (#2808). Comment-
		// strip each file first so a commented-out
		// `// set(useUnderscoreReferenceColumns=true);` doesn't satisfy the
		// guard (Anti-Pattern #14).
		var underscoreFlagAlreadySet = false;
		var configDir = variables.projectRoot & "/config";
		if (directoryExists(configDir)) {
			var configFiles = [];
			for (var ext in ["cfm", "cfc"]) {
				var found = directoryList(configDir, true, "path", "*." & ext);
				for (var f in found) arrayAppend(configFiles, f);
			}
			for (var configFile in configFiles) {
				// `reFindNoCase()` returns the 1-based match position (0 = no
				// match). DO NOT wrap with `len()` — len() coerces the int to
				// a string and measures digit count, so len(0)=1 and len(25)=2
				// are both truthy. Use `> 0` for an unambiguous boolean.
				if (reFindNoCase(
					"useUnderscoreReferenceColumns\s*=\s*true",
					stripCfmlComments(fileRead(configFile))
				) > 0) {
					underscoreFlagAlreadySet = true;
					break;
				}
			}
		}
		if (!underscoreFlagAlreadySet) {
			arrayAppend(checks, {
				description: "t.references() produces legacy `<name>id` columns (opt in to `<name>_id` for `belongsTo` defaults)",
				severity: "advisory",
				pattern: "t\.references\s*\(",
				checkType: "grep",
				scanDir: "app/migrator/migrations",
				extensions: "cfc",
				fix: "Opt into <name>_id naming via `set(useUnderscoreReferenceColumns=true)` in config/settings.cfm. Existing applied migrations are unaffected — only NEW migrations get the new suffix. Apps generated by `wheels new` already opt in by default. See ##2781."
			});
		}

		// Mixed-convention warning: fires when the flag is set, alerting
		// users that legacy migrations (pre-flag) may have left `<x>id`
		// columns in the DB while new migrations will produce `<x>_id`.
		// Informational — the user reads it once and decides if a data
		// migration is needed.
		arrayAppend(checks, {
			description: "useUnderscoreReferenceColumns=true is set — confirm legacy migrations don't conflict",
			severity: "advisory",
			pattern: "useUnderscoreReferenceColumns\s*=\s*true",
			checkType: "grep",
			scanDir: "config",
			extensions: "cfm,cfc",
			fix: "If migrations under app/migrator/migrations/ were applied before this flag was set, the database still has `<name>id` columns. New migrations will create `<name>_id`. For full consistency, write a data migration to rename old reference columns."
		});

		// App template drift — compare public/Application.cfc and
		// public/index.cfm against the CLI's bundled app template. Always-on
		// (not major-gated): the current release's template changes must be
		// visible to patch/minor upgraders too, not just 3.x → 4.x jumpers.
		// What changed is release-specific, so the fix points at the upgrade
		// guides for the target version (#4154). Advisory because customized
		// apps legitimately drift — the point is to surface the diff, not to
		// demand a byte-for-byte match.
		arrayAppend(checks, {
			description: "App template drift — public/Application.cfc or public/index.cfm differs from the bundled template",
			checkType: "templateDiff",
			severity: "advisory",
			files: ["public/Application.cfc", "public/index.cfm"],
			fix: "Diff these files against the CLI's bundled template and reconcile: keep your local customizations (this.name, mappings, env loading) while adopting the framework changes. The upgrade guide for your target version lists what changed in these files: " & new services.GuidesLink().link("upgrading/", arguments.target)
		});

		return checks;
	}

	/**
	 * True when an upgrade from `currentVersion` to `target` crosses 4.2.0:
	 * the app is below it and the target is at or above it. False when either
	 * version can't be compared (a development checkout's placeholder).
	 */
	public boolean function $upgradeCrosses42(required string currentVersion, required string target) {
		var versionPattern = "^[vV]?\d+(\.\d+)*([-+][^\r\n]*)?$";
		if (!reFind(versionPattern, trim(arguments.currentVersion)) || !reFind(versionPattern, trim(arguments.target))) {
			return false;
		}
		var semver = new services.SemVer();
		return semver.compare(arguments.currentVersion, "4.2.0") < 0 && semver.compare(arguments.target, "4.2.0") >= 0;
	}

	/**
	 * The fixes that live in the app-owned public/Application.cfc. A framework
	 * swap never updates that file, so each fix the target release has is
	 * checked on its own: the file lacks the code the template carries for
	 * it. The generic template-drift check only says the file differs. Each
	 * entry: since (the first release whose template has it), a pattern the
	 * template matches, and the guide section that documents the edit. The
	 * teardown routing is an error because on Adobe ColdFusion a shutdown
	 * that reads the bare application scope can leave the whole site
	 * erroring until a restart; the rest are advisory.
	 */
	private array function $upgradeAppendTemplateFixChecks(required array checks, required string target) {
		var guide41 = new services.GuidesLink().pinned("v4-1-0", "upgrading/4x-0-to-4x-1/");
		var guide42 = $upgradeGuide4x2Url();
		var adopt = "Adopt it from the app template (public/Application.cfc in a fresh wheels new app), keeping your own changes.";
		var fixes = [
			{since: "4.0.4", severity: "advisory", pattern: "this\.sessionCookie",
				description: "public/Application.cfc doesn't set this.sessionCookie",
				fix: "The session cookie's flags (including Secure over HTTPS) come from this block. #adopt# Guide: ""Session cookie Secure flag"", #guide41#"},
			{since: "4.0.4", severity: "advisory", pattern: "StructKeyExists\(\s*application\s*,\s*""wheelsdi""\s*\)",
				description: "public/Application.cfc onError doesn't guard the DI container",
				fix: "Without the guard an error page can rebuild the container and wipe registered services. #adopt# Guide: ""DI container guard in onError"", #guide41#"},
			{since: "4.0.6", severity: "breaking", pattern: "applicationScope\.wo\.\$include", requireFileMatches: "function\s+onApplicationEnd\s*\(",
				description: "public/Application.cfc onApplicationEnd() doesn't go through arguments.applicationScope",
				fix: "On Adobe ColdFusion, an onApplicationEnd() that reads the bare application scope can fail during shutdown and leave the whole site erroring until a service restart. Route it through arguments.applicationScope.wo with the StructKeyExists guards. #adopt# Guide: ""Adobe teardown guards in onError / onSessionEnd"", #guide41#"},
			{since: "4.1.0", severity: "breaking", pattern: "applicationScope\.wo\.\$simpleLock", requireFileMatches: "function\s+onSessionEnd\s*\(",
				description: "public/Application.cfc onSessionEnd() doesn't go through arguments.applicationScope",
				fix: "On Adobe ColdFusion, session cleanup can call onSessionEnd() after the application scope is gone, and a bare application.wo then throws. Route it through arguments.applicationScope.wo, guarded with StructKeyExists. #adopt# Guide: ""Adobe teardown guards in onError / onSessionEnd"", #guide41#"},
			{since: "4.0.6", severity: "advisory", pattern: "testcontext\.cfm",
				description: "public/Application.cfc doesn't include the isolated test context",
				fix: "Without it the test suites run against your live application scope: a run that uses the test database switches the live application's datasource for the whole run, so other requests to the app read and write the test database meanwhile. #adopt# Guide: ""Isolated test-application include"", #guide41#"},
			{since: "4.1.0", severity: "advisory", pattern: "resources/java",
				description: "public/Application.cfc doesn't put the bundled jBCrypt jar on the Java load path",
				fix: "Without it bcryptHash()/bcryptVerify() use the slow pure-CFML fallback, and code that loads a BCrypt class can fail. #adopt# Guide: ""jBCrypt load path"", #guide41#"},
			{since: "4.1.0", severity: "advisory", pattern: "\$authorizeReload",
				description: "public/Application.cfc reload handling predates the template's helper functions",
				fix: "The template's onRequestStart moved its reload handling into helper functions. #adopt# Guide: ""Reload-password handoff"", #guide41#"},
			{since: "4.1.1", severity: "advisory", pattern: "Compare\(\s*lCase\(\s*local\.value\s*\)\s*,\s*""true""\s*\)",
				description: "public/Application.cfc .env parser predates the 4.1.1 boolean fix",
				fix: "The older parser turns a numeric 1 (such as 1.0) into the boolean true. #adopt# Guide: "".env boolean parser"", #guide41#"},
			{since: "4.2.0", severity: "advisory", pattern: "startupPhase",
				description: "public/Application.cfc onError doesn't tell a running-app error from a startup failure",
				fix: "The older fallback shows ""Wheels failed to initialize"" for any error and may not log it. #adopt# Guide: ""onError running-app message"", #guide42#"},
			{since: "4.2.0", severity: "advisory", pattern: "GetHttpRequestData\(\s*false\s*\)\.headers",
				description: "public/Application.cfc lacks the reload-password header fallback",
				fix: "Without it wheels reload against a RustCFML server fails every other run. #adopt# Guide: ""Reload-password header fallback"", #guide42#"},
			{since: "4.2.0", severity: "advisory", pattern: "\$normaliseRedirectPath",
				description: "public/Application.cfc reload redirect doesn't keep the subfolder",
				fix: "An app served under a subfolder is redirected to the site root after a reload. #adopt# Guide: ""Reload redirect keeps the subfolder"", #guide42#"}
		];
		var versionPattern = "^[vV]?\d+(\.\d+)*([-+][^\r\n]*)?$";
		var targetKnown = reFind(versionPattern, trim(arguments.target)) > 0;
		var semver = new services.SemVer();
		for (var fixSpec in fixes) {
			if (targetKnown && semver.compare(arguments.target, fixSpec.since) < 0) {
				continue;
			}
			var check = {
				description: fixSpec.description,
				severity: fixSpec.severity,
				checkType: "grep",
				absent: true,
				pattern: fixSpec.pattern,
				scanTargets: [{path: "public/Application.cfc"}],
				fix: fixSpec.fix
			};
			if (structKeyExists(fixSpec, "requireFileMatches")) {
				check.requireFileMatches = fixSpec.requireFileMatches;
			}
			arrayAppend(arguments.checks, check);
		}
		return arguments.checks;
	}

	/**
	 * The 4.1 → 4.2 upgrade guide. It exists only in the v4-2-0 guide tree, so
	 * the link is pinned there: GuidesLink.link() would clamp a 4.2 target to
	 * the latest released tree until the 4.2 guides are marked released, and
	 * the page isn't in older trees at all.
	 */
	private string function $upgradeGuide4x2Url() {
		return new services.GuidesLink().pinned("v4-2-0", "upgrading/4x-1-to-4x-2/");
	}

	/**
	 * The 4.1 → 4.2 checks: app-owned files the 4.2 template changed, and the
	 * behaviour changes the upgrade guide lists. Severity "breaking" marks an
	 * item that fails at runtime on 4.2 (an error, a refused request, a failed
	 * validation); the rest are advisory because the app keeps running but
	 * behaves differently. Each fix names the guide section to read.
	 */
	private array function $upgradeAppendChecks4x2(required array checks, required string target) {
		var guide = $upgradeGuide4x2Url();
		// Selecting the environment from anything but WHEELS_ENV: adopting the
		// 4.2 template drops that selection, and a server without WHEELS_ENV
		// then starts in development.
		arrayAppend(arguments.checks, {
			description: "config/environment.cfm selects the environment without WHEELS_ENV",
			severity: "breaking",
			checkType: "envSelection",
			expect: "logic",
			fix: "Keep your environment selection when you adopt the 4.2 config/environment.cfm: set WHEELS_ENV on every server before replacing the file, or carry your selection logic into the new file. Replacing it outright makes a server without WHEELS_ENV start in development. Guide: ""config/environment.cfm reads WHEELS_ENV"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "config/environment.cfm hardcodes the environment (4.2 reads WHEELS_ENV)",
			severity: "advisory",
			checkType: "envSelection",
			expect: "literal",
			fix: "A WHEELS_ENV=production set by the host has no effect while the file hardcodes the environment. Replace it with the 4.2 template's config/environment.cfm, or hardcode production on production servers. Guide: ""config/environment.cfm reads WHEELS_ENV"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "Event templates put blank lines before every response",
			severity: "advisory",
			checkType: "eventSilent",
			files: ["onabort.cfm", "onapplicationend.cfm", "onapplicationstart.cfm", "onrequestend.cfm", "onrequeststart.cfm", "onsessionend.cfm", "onsessionstart.cfm"],
			// chr(60) keeps a literal tag out of the source (Lucee's tag scanner).
			fix: "Wrap each listed app/events/ file in " & chr(60) & "cfsilent>..." & chr(60) & "/cfsilent> with no trailing newline, or delete the empty ones. Leave onerror*.cfm, onmaintenance.cfm and onmissingtemplate.cfm alone. Guide: ""Event templates without leading whitespace"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: ".gitignore ignores vendor/ (4.2 apps commit it)",
			severity: "advisory",
			checkType: "grep",
			pattern: "^\s*/?vendor/?\s*$",
			scanTargets: [{path: ".gitignore"}],
			fix: "Remove the vendor line and commit vendor/, so a clone, CI run or image build has the framework and your packages. Guide: ""Commit vendor/"", #guide#"
		});
		// `null` was the migration column option's name before 3.0 renamed it allowNull, with no
		// alias until 4.2. From 3.0 through 4.1 a null=false column was created nullable; 4.2 reads
		// null=false again, so a database rebuilt on 4.2 can be stricter than one built earlier.
		arrayAppend(arguments.checks, {
			description: "Migrations use null=false, the column option's name before Wheels 3.0",
			severity: "advisory",
			checkType: "grep",
			pattern: "[,(]\s*null\s*=\s*[""']?(false|no|0)[""']?\s*[,)]",
			scanTargets: [{path: "app/migrator/migrations", extensions: "cfc", recurse: true}],
			fix: "Wheels 3.0 through 4.1 ignored null=false, so a database built or rebuilt by them from these migrations has these columns NULLABLE, and they may now hold NULL rows. 4.2 reads null=false again: a database rebuilt on 4.2 gets NOT NULL columns, stricter than the one you run. Check each column for NULL rows before you tighten it with changeColumn(allowNull=false), and rename null to allowNull in the migrations. Guide: ""Migration column option null"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "Migrations use null=true, the column option's name before Wheels 3.0",
			severity: "advisory",
			checkType: "grep",
			pattern: "[,(]\s*null\s*=\s*[""']?(true|yes|1)[""']?\s*[,)]",
			scanTargets: [{path: "app/migrator/migrations", extensions: "cfc", recurse: true}],
			fix: "4.2 reads null as a deprecated alias of allowNull and logs a warning. Rename it to allowNull. Guide: ""Migration column option null"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "findAll(returnAs=""structs"") now returns an array",
			severity: "advisory",
			checkType: "grep",
			pattern: "returnAs\s*=\s*[""']structs?[""']",
			scanDir: "app",
			extensions: "cfc,cfm",
			scanTargets: [{path: "tests", extensions: "cfc,cfm", recurse: true}],
			fix: "Struct functions (StructCount, StructKeyList...) on the result now throw, and for-in loops hand you rows instead of keys. Guide: ""findAll(returnAs=""structs"") returns an array"", #guide#"
		});
		if (!$upgradeConfigMatches("trustProxyHeaders\s*=\s*true")) {
			arrayAppend(arguments.checks, {
				description: "The app reads X-Forwarded-Proto, but trustProxyHeaders is not set",
				severity: "advisory",
				checkType: "grep",
				pattern: "x[-_]forwarded[-_]proto",
				scanDir: "app",
				extensions: "cfc,cfm",
				scanTargets: [{path: "config", extensions: "cfm,cfc", recurse: true}],
				fix: "Behind a TLS-terminating proxy, 4.2 builds absolute URLs as http:// unless config/settings.cfm has set(trustProxyHeaders=true). Guide: ""X-Forwarded-Proto needs trustProxyHeaders"", #guide#"
			});
		}
		arrayAppend(arguments.checks, {
			description: "Validation condition/unless uses is, and, or with this., or this. on the right",
			severity: "breaking",
			checkType: "grep",
			pattern: "\b(condition|unless)\s*=\s*[""'][^""']*(\bthis\.[^""']*\s(is|and|or)\s|(==|!=|<>|\s(eq|neq|gt|lt|gte|lte)\s)\s*this\.)",
			scanDir: "app/models",
			extensions: "cfc",
			fix: "4.2 throws Wheels.InvalidValidationCondition for these shapes: replace is with eq (or ==), and with &&, or with ||, and put any this. reference on the left. Guide: ""Validation condition / unless: bare names are resolved"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "Validation condition/unless expressions are evaluated differently",
			severity: "advisory",
			checkType: "grep",
			pattern: "\b(condition|unless)\s*=",
			scanDir: "app/models",
			extensions: "cfc",
			fix: "A bare name now means this.<name>: a rule 4.1 skipped may now run, and one that always ran may now be skipped. Run your model specs. Guide: ""Validation condition / unless: bare names are resolved"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "Association joinType is not inner, outer, left or left outer",
			severity: "breaking",
			checkType: "grep",
			pattern: "joinType\s*=\s*[""'](?!\s*(inner|outer|left|left outer)\s*[""'])",
			scanDir: "app/models",
			extensions: "cfc",
			fix: "Any other value throws Wheels.InvalidJoinType at application start. Guide: ""Association joinType values are checked"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "A route targets an action named renderNotFound (now a reserved framework helper)",
			severity: "breaking",
			checkType: "grep",
			pattern: "renderNotFound",
			scanTargets: [{path: "config/routes.cfm"}],
			fix: "A request for that action gets Wheels.ActionNotAllowed. Rename the action and its route. Guide: ""renderNotFound is a framework helper"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "A route targets an action named isSafeRedirectUrl (now a reserved framework helper)",
			severity: "breaking",
			checkType: "grep",
			pattern: "isSafeRedirectUrl",
			scanTargets: [{path: "config/routes.cfm"}],
			fix: "A request for that action gets Wheels.ActionNotAllowed. Rename the action and its route; a controller's own isSafeRedirectUrl helper that no route targets keeps working. Guide: ""isSafeRedirectUrl is a framework helper"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "A MySQL datasource sets tinyInt1isBit=false",
			severity: "breaking",
			checkType: "grep",
			pattern: "tinyInt1isBit\s*=\s*false",
			raw: true,
			scanTargets: [{path: "config", extensions: "cfm,cfc", recurse: true}, {path: "lucee.json"}, {path: "server.json"}, {path: ".env"}],
			fix: "Existing TINYINT(1) booleans then read as plain integers and fail validation as ""is not a number"". Drop the option, or convert the columns with changeColumn(columnType=""boolean""). Guide: ""MySQL boolean columns are BIT(1)"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "withAdvisoryLock() can now throw Wheels.AdvisoryLockReleaseFailed",
			severity: "advisory",
			checkType: "grep",
			pattern: "withAdvisoryLock\s*\(",
			scanDir: "app",
			extensions: "cfc,cfm",
			fix: "On MySQL and PostgreSQL a lock that can't be released now throws after the callback finishes. A job that relies on the lock should catch it and alert. Guide: ""withAdvisoryLock() can throw Wheels.AdvisoryLockReleaseFailed"", #guide#"
		});
		arrayAppend(arguments.checks, {
			description: "LocalDisk storage keys are checked per segment",
			severity: "advisory",
			checkType: "grep",
			pattern: "LocalDisk",
			scanDir: "app",
			extensions: "cfc,cfm",
			scanTargets: [{path: "config", extensions: "cfm,cfc", recurse: true}],
			fix: "Keys with a dots-only segment or a drive-letter prefix are now rejected; leading, trailing and doubled slashes are normalised. Check keys built from user input or file names. Guide: ""LocalDisk storage keys are checked per segment"", #guide#"
		});
		// enqueue(), enqueueIn() and enqueueAt() throw Wheels.Job.EnqueueFailed in
		// 4.2 when the write fails, and a job deferred to a commit returns
		// persisted: false legitimately, so a persisted check no longer means
		// "failed". Point at status instead.
		arrayAppend(arguments.checks, {
			description: "Code reads persisted from a job result (4.2 throws Wheels.Job.EnqueueFailed on a failed write)",
			severity: "advisory",
			checkType: "grep",
			pattern: "\.persisted\b|\[\s*[""']persisted[""']\s*\]",
			scanDir: "app",
			extensions: "cfc,cfm",
			fix: "enqueue(), enqueueIn() and enqueueAt() throw Wheels.Job.EnqueueFailed when the job can't be written, so persisted: false no longer means a failure: a job enqueued inside a transaction on another datasource returns status ""deferred"" with persisted: false and is written at the commit. Check status (""pending"" or ""deferred"") instead of persisted, and where an enqueue is best-effort, catch Wheels.Job.EnqueueFailed. Guide: ""enqueue() throws Wheels.Job.EnqueueFailed"", #guide#"
		});
		// A tests/runner.cfm of the app's own (often a copy of an older core
		// runner) gets the <datasource>_test rule but not the built-in runner's
		// behaviour, such as running tests/populate.cfm against the test database.
		arrayAppend(arguments.checks, {
			description: "tests/runner.cfm doesn't use the built-in app runner",
			severity: "advisory",
			checkType: "grep",
			absent: true,
			pattern: "wheels/tests/app-runner\.cfm",
			scanTargets: [{path: "tests/runner.cfm"}],
			fix: "Replace it with the runner wheels new creates, a single include of wheels/tests/app-runner.cfm, so the app gets the built-in runner's behaviour, including running tests/populate.cfm against the test database. Guide: ""App tests use the test database and test application"", #guide#"
		});
		// An empty string in a where condition binds as '' instead of NULL, so
		// these conditions now match rows (and updateAll/deleteAll now change or
		// delete them). A grep: expect false positives, hence "review these".
		arrayAppend(arguments.checks, {
			description: "Review these: an empty string in a where condition now matches ''",
			severity: "advisory",
			checkType: "grep",
			pattern: "\b(where|updateAll|deleteAll)\b[^\r\n]*(<>|!=|=)\s*''|\bwhere\s*\(\s*[""'][^""']+[""']\s*,\s*(""""|'')\s*\)|\bfind(One|All)By\w+\s*\(\s*(""""|'')\s*\)",
			scanDir: "app",
			extensions: "cfc,cfm",
			fix: "4.2 binds an empty string as '' instead of NULL: col = '' now matches rows that store '', col <> '' matches every other non-NULL row, and updateAll()/deleteAll() with such a condition now change or delete those rows. Check each line, and reject empty input before a lookup. Guide: ""An empty string in where matches empty strings"", #guide#"
		});
		return arguments.checks;
	}

	/**
	 * True when `pattern` matches anywhere in config/ (.cfm/.cfc, recursive),
	 * with CFML comments stripped first so a commented-out setting doesn't count.
	 */
	private boolean function $upgradeConfigMatches(required string pattern) {
		var configDir = variables.projectRoot & "/config";
		if (!directoryExists(configDir)) return false;
		for (var ext in ["cfm", "cfc"]) {
			for (var f in directoryList(configDir, true, "path", "*." & ext)) {
				if (reFindNoCase(arguments.pattern, stripCfmlComments(fileRead(f))) > 0) return true;
			}
		}
		return false;
	}

	/**
	 * Build the file set to scan for a single grep check. Checks may use
	 * `scanDir` + `extensions` (recursive scan of one directory) and/or
	 * `scanTargets` (mixed list of file paths and directory roots — needed
	 * by the `wheels snippets` rename check).
	 */
	private array function $upgradeCollectScanFiles(required struct check) {
		var filesToScan = [];

		if (structKeyExists(arguments.check, "scanDir") && len(arguments.check.scanDir)) {
			var scanPath = variables.projectRoot & "/" & arguments.check.scanDir;
			if (directoryExists(scanPath)) {
				for (var ext in listToArray(arguments.check.extensions)) {
					var dirFiles = directoryList(scanPath, true, "path", "*." & ext);
					for (var f in dirFiles) arrayAppend(filesToScan, f);
				}
			}
		}

		if (structKeyExists(arguments.check, "scanTargets") && isArray(arguments.check.scanTargets)) {
			for (var scanTarget in arguments.check.scanTargets) {
				var targetPath = variables.projectRoot & "/" & scanTarget.path;
				if (fileExists(targetPath)) {
					arrayAppend(filesToScan, targetPath);
				} else if (directoryExists(targetPath)) {
					var recurse = structKeyExists(scanTarget, "recurse") ? scanTarget.recurse : true;
					// Avoid Elvis `?:` on `check.extensions` — Adobe CF
					// throws when the key is absent. The `wheels snippets`
					// check has no top-level `extensions`, so this branch
					// is reached on every Adobe CF run when a target is a
					// directory without its own `extensions` key.
					var exts = structKeyExists(scanTarget, "extensions") ? scanTarget.extensions
						: (structKeyExists(arguments.check, "extensions") ? arguments.check.extensions : "");
					for (var ext in listToArray(exts)) {
						var dirFiles2 = directoryList(targetPath, recurse, "path", "*." & ext);
						for (var f in dirFiles2) arrayAppend(filesToScan, f);
					}
				}
			}
		}

		// `skipPackages`: leave out third-party package code: files under a
		// directory box.json installs a package into, or under any directory
		// below the project root that has its own box.json (a package moved or
		// committed somewhere its installPaths entry doesn't say).
		if (structKeyExists(arguments.check, "skipPackages") && arguments.check.skipPackages) {
			var packageDirs = $upgradeInstallPathDirs();
			var root = replace(variables.projectRoot, "\", "/", "all");
			var hasBoxJson = {};
			var kept = [];
			for (var f in filesToScan) {
				var normalized = replace(f, "\", "/", "all");
				var inPackage = false;
				for (var packageDir in packageDirs) {
					if (findNoCase(packageDir, normalized) == 1) {
						inPackage = true;
						break;
					}
				}
				// Walk up from the file's directory, stopping below the root.
				var dir = getDirectoryFromPath(normalized);
				while (!inPackage && len(dir) > len(root) + 1 && findNoCase(root & "/", dir) == 1) {
					if (!structKeyExists(hasBoxJson, dir)) {
						hasBoxJson[dir] = fileExists(dir & "box.json");
					}
					inPackage = hasBoxJson[dir];
					dir = getDirectoryFromPath(reReplace(dir, "/+$", ""));
				}
				if (!inPackage) arrayAppend(kept, f);
			}
			filesToScan = kept;
		}

		return filesToScan;
	}

	/**
	 * The app's box.json, parsed; an empty struct when it is missing or isn't a
	 * JSON object.
	 */
	private struct function $upgradeReadBoxJson() {
		var path = variables.projectRoot & "/box.json";
		if (!fileExists(path)) return {};
		try {
			var parsed = deserializeJSON(fileRead(path));
			return isStruct(parsed) ? parsed : {};
		} catch (any e) {
			return {};
		}
	}

	/** A box.json installPaths value as a project-relative path: forward slashes, no leading `./` or trailing `/`. */
	private string function $upgradeNormalizeInstallPath(required string installPath) {
		return reReplace(replace(trim(arguments.installPath), "\", "/", "all"), "^(\./)+|/+$", "", "all");
	}

	/**
	 * The plugin packages box.json declares, as "box.json: <name> (<installPath>)".
	 * A dependency counts when its installPath is under plugins/ or, with no
	 * installPath, when its name starts with "cfwheels-" (CommandBox installs
	 * that package type into plugins/).
	 */
	private array function $upgradePluginDependencies() {
		var box = $upgradeReadBoxJson();
		var installPaths = structKeyExists(box, "installPaths") && isStruct(box.installPaths) ? box.installPaths : {};
		var found = [];
		for (var section in ["dependencies", "devDependencies"]) {
			if (!structKeyExists(box, section) || !isStruct(box[section])) continue;
			var names = structKeyArray(box[section]);
			arraySort(names, "textnocase");
			for (var name in names) {
				var target = structKeyExists(installPaths, name) && isSimpleValue(installPaths[name])
					? $upgradeNormalizeInstallPath(installPaths[name]) : "";
				var isPlugin = len(target) ? reFindNoCase("^plugins(/|$)", target) > 0 : reFindNoCase("^cfwheels-", name) > 0;
				if (isPlugin) {
					arrayAppend(found, "box.json: " & name & (len(target) ? " (" & target & "/)" : ""));
				}
			}
		}
		return found;
	}

	/**
	 * The directories box.json installs packages into (`installPaths`), as
	 * absolute paths with forward slashes and a trailing slash.
	 */
	private array function $upgradeInstallPathDirs() {
		var box = $upgradeReadBoxJson();
		var dirs = [];
		if (!structKeyExists(box, "installPaths") || !isStruct(box.installPaths)) return dirs;
		var root = replace(variables.projectRoot, "\", "/", "all");
		for (var name in box.installPaths) {
			if (!isSimpleValue(box.installPaths[name])) continue;
			var rel = $upgradeNormalizeInstallPath(box.installPaths[name]);
			if (!len(rel) || rel == ".") continue;
			arrayAppend(dirs, root & "/" & rel & "/");
		}
		return dirs;
	}

	/**
	 * Whether a grep check leaves a file out of its scan: `skipIfFileMatches`
	 * skips a file that matches anywhere (the environment.cfm checks skip one
	 * that already reads WHEELS_ENV), and `requireFileMatches` skips one that
	 * doesn't (the teardown checks need the function to be declared). A
	 * skipped file doesn't count as scanned, so an `absent` check over it
	 * passes.
	 */
	private boolean function $upgradeFileSkipped(required struct check, required string content) {
		if (structKeyExists(arguments.check, "skipIfFileMatches") && reFindNoCase(arguments.check.skipIfFileMatches, arguments.content) > 0) {
			return true;
		}
		return structKeyExists(arguments.check, "requireFileMatches") && reFindNoCase(arguments.check.requireFileMatches, arguments.content) == 0;
	}

	/**
	 * Run a "plugins" check: it matches a non-empty plugin directory, the
	 * plugin packages box.json declares, and the matches of its `references`
	 * grep. Returns {matched, matchEntry}, matchEntry empty when nothing matched.
	 */
	private struct function $upgradePluginResult(required struct check) {
		var found = [];
		var pluginDir = variables.projectRoot & "/" & arguments.check.path;
		if (directoryExists(pluginDir) && arrayLen(directoryList(pluginDir, false, "name"))) {
			arrayAppend(found, arguments.check.path & "/");
		}
		for (var dependency in $upgradePluginDependencies()) {
			arrayAppend(found, dependency);
		}
		// A copy, so the check definition isn't changed.
		var references = duplicate(arguments.check.references);
		references.description = arguments.check.description;
		references.fix = arguments.check.fix;
		var referenceResult = $upgradeExecuteCheck(references);
		if (referenceResult.matched) {
			for (var reference in referenceResult.matchEntry.matches) {
				arrayAppend(found, reference);
			}
		}
		if (!arrayLen(found)) {
			return {matched: false, matchEntry: {}};
		}
		return {matched: true, matchEntry: {description: arguments.check.description, fix: arguments.check.fix, matches: found}};
	}

	/**
	 * The location line for an `absent` check that found nothing: the paths it
	 * scanned (its scanDir and each scanTarget), so the report names the file
	 * that lacks the code, e.g. "public/Application.cfc (no occurrences found)".
	 */
	private string function $upgradeAbsentHint(required struct check) {
		var paths = [];
		if (structKeyExists(arguments.check, "scanDir") && len(arguments.check.scanDir)) {
			arrayAppend(paths, arguments.check.scanDir & "/");
		}
		if (structKeyExists(arguments.check, "scanTargets") && isArray(arguments.check.scanTargets)) {
			for (var target in arguments.check.scanTargets) {
				arrayAppend(paths, target.path);
			}
		}
		return arrayLen(paths) ? arrayToList(paths, ", ") & " (no occurrences found)" : "(no occurrences found)";
	}

	/**
	 * Execute a single upgrade check, returning its severity, matched flag,
	 * and matchEntry (populated only when matched).
	 */
	private struct function $upgradeExecuteCheck(required struct check) {
		var severity = structKeyExists(arguments.check, "severity") ? arguments.check.severity : "breaking";
		var matched = false;
		var matchEntry = {};

		if (arguments.check.checkType == "directory") {
			var dirPath = variables.projectRoot & "/" & arguments.check.path;
			if (directoryExists(dirPath)) {
				var contents = directoryList(dirPath, false, "name");
				if (arrayLen(contents)) {
					matched = true;
					matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: [arguments.check.path & "/"]};
				}
			}
		} else if (arguments.check.checkType == "grep") {
			var filesToScan = $upgradeCollectScanFiles(arguments.check);

			var matches = [];
			var scanned = 0;
			for (var filePath in filesToScan) {
				// Strip CFML comments before grepping (Anti-Pattern #14):
				// a commented-out `// t.references(...)` or
				// `/* set(...) */` must not satisfy the pattern. Multi-line
				// block comments collapse and may shift reported line
				// numbers — same tradeoff other `stripCfmlComments` callers
				// accept.
				// `raw: true` scans the file as written: a JDBC URL's `//` would
				// otherwise read as a line comment and hide the rest of the line.
				var content = structKeyExists(arguments.check, "raw") && arguments.check.raw ? fileRead(filePath) : stripCfmlComments(fileRead(filePath));
				if ($upgradeFileSkipped(arguments.check, content)) {
					continue;
				}
				scanned++;
				var lines = listToArray(content, chr(10), true);
				for (var lineNum = 1; lineNum <= arrayLen(lines); lineNum++) {
					if (reFindNoCase(arguments.check.pattern, lines[lineNum])) {
						var relPath = replace(filePath, variables.projectRoot & "/", "");
						arrayAppend(matches, "#relPath#:#lineNum#");
					}
				}
			}

			// `absent: true` inverts the check — warn when the pattern
			// is NOT found anywhere in the scanned set. Used for "you
			// should be setting csrfCookieEncryptionSecretKey somewhere" style
			// checks. If nothing was scannable (e.g. config/ missing),
			// treat as pass to avoid noisy false positives.
			var isAbsent = structKeyExists(arguments.check, "absent") && arguments.check.absent;
			if (isAbsent) {
				if (scanned && !arrayLen(matches)) {
					matched = true;
					matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: [$upgradeAbsentHint(arguments.check)]};
				}
			} else {
				if (arrayLen(matches)) {
					matched = true;
					matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: matches};
				}
			}
		} else if (arguments.check.checkType == "plugins") {
			var pluginResult = $upgradePluginResult(arguments.check);
			matched = pluginResult.matched;
			matchEntry = pluginResult.matchEntry;
		} else if (arguments.check.checkType == "envSelection") {
			if ($upgradeEnvSelection() == arguments.check.expect) {
				matched = true;
				matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: ["config/environment.cfm"]};
			}
		} else if (arguments.check.checkType == "eventSilent") {
			var loudFiles = $upgradeLoudEventTemplates(arguments.check.files);
			if (arrayLen(loudFiles)) {
				matched = true;
				matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: loudFiles};
			}
		} else if (arguments.check.checkType == "templateDiff") {
			// Compare app-owned template files against the CLI's bundled app
			// template (the same source `wheels new` scaffolds from). Drift
			// means the app may be missing framework-side changes that
			// shipped in the target release (the check's fix names the upgrade
			// guide that lists them). Advisory: customized apps legitimately
			// drift; reconcile, never overwrite.
			var driftFiles = [];
			for (var relFile in arguments.check.files) {
				var templatePath = variables.moduleRoot & "templates/app/" & relFile;
				if (!fileExists(templatePath)) {
					// Broken install — no reference to compare against.
					continue;
				}
				var userPath = variables.projectRoot & "/" & relFile;
				var differs = !fileExists(userPath);
				if (!differs) {
					differs = (compare(fileRead(userPath), fileRead(templatePath)) != 0);
				}
				if (differs) {
					arrayAppend(driftFiles, relFile);
				}
			}
			if (arrayLen(driftFiles)) {
				matched = true;
				matchEntry = {description: arguments.check.description, fix: arguments.check.fix, matches: driftFiles};
			}
		}

		return {severity: severity, matched: matched, matchEntry: matchEntry};
	}

	/**
	 * How config/environment.cfm chooses the environment, comments stripped:
	 * "none" when the file is missing, reads WHEELS_ENV, or never calls
	 * set(environment=); "literal" for exactly one set(environment="...") with
	 * a plain quoted value and no branching in the file; "logic" for anything
	 * else (more than one set(), if/switch/ternary, # interpolation, an
	 * unquoted value). Replacing a "logic" file with the 4.2 template drops
	 * that selection.
	 */
	public string function $upgradeEnvSelection() {
		var path = variables.projectRoot & "/config/environment.cfm";
		if (!fileExists(path)) {
			return "none";
		}
		var content = stripCfmlComments(fileRead(path));
		var setCall = "set\s*\(\s*environment\s*=";
		var sets = arrayLen(reMatchNoCase(setCall, content));
		if (!sets || reFindNoCase("WHEELS_ENV", content)) {
			return "none";
		}
		// chr(60) keeps literal CFML tags out of the source (Lucee's tag scanner).
		var branching = "\bif\s*\(|\bswitch\s*\(|" & chr(60) & "cf(if|elseif|switch)\b|\?";
		var plainLiteral = setCall & "\s*([""'])[^""'##]*\1\s*\)";
		if (sets == 1 && reFindNoCase(plainLiteral, content) && !reFindNoCase(branching, content)) {
			return "literal";
		}
		return "logic";
	}

	/**
	 * The app/events/ templates among `files` that can write output before a
	 * response: the file doesn't start with a cfsilent tag, or has anything
	 * after its closing cfsilent tag (a trailing newline included). Returns
	 * their app/events/ paths.
	 */
	private array function $upgradeLoudEventTemplates(required array files) {
		var loud = [];
		var open = chr(60) & "cfsilent";
		var close = chr(60) & "/cfsilent>";
		for (var name in arguments.files) {
			var path = variables.projectRoot & "/app/events/" & name;
			if (!fileExists(path)) {
				continue;
			}
			var content = fileRead(path);
			var wrapped = left(content, len(open)) == open && len(content) >= len(close) && right(content, len(close)) == close;
			if (!wrapped) {
				arrayAppend(loud, "app/events/" & name);
			}
		}
		return loud;
	}

	/**
	 * Run all checks, bucketing matched entries into issues (breaking) or
	 * advisories (advisory) and unmatched descriptions into passed.
	 */
	private struct function $upgradeRunChecks(required array checks) {
		var issues = [];
		var advisories = [];
		var passed = [];

		for (var check in arguments.checks) {
			var result = $upgradeExecuteCheck(check);
			// Bucket the result by severity. Advisories surface as opt-in
			// recommendations alongside (but distinct from) breaking changes.
			if (result.matched) {
				if (result.severity == "advisory") {
					arrayAppend(advisories, result.matchEntry);
				} else {
					arrayAppend(issues, result.matchEntry);
				}
			} else {
				arrayAppend(passed, check.description);
			}
		}

		return {issues: issues, advisories: advisories, passed: passed};
	}

	/**
	 * Print the human-readable upgrade report (three sections in priority
	 * order: Breaking → Recommended → All Clear), then the apply guidance.
	 */
	private void function $upgradePrintReport(required array issues, required array advisories, required array passed, required string guideUrl, required numeric targetMajor) {
		if (arrayLen(arguments.issues)) {
			out("Breaking Changes (#arrayLen(arguments.issues)# found):", "yellow");
			for (var issue in arguments.issues) {
				out("  ! #issue.description#", "yellow");
				for (var match in issue.matches) {
					out("    #match#");
				}
				out("    -> #issue.fix#", "cyan");
				out("");
			}
			out("Upgrade guide: #arguments.guideUrl#", "cyan");
			if (arguments.targetMajor >= 4) {
				out("Soft landing: wheels packages add wheels-legacy-adapter (shims renderPage()/renderPageToString() while you migrate)", "cyan");
			}
			out("");
		}

		if (arrayLen(arguments.advisories)) {
			out("Recommended Improvements (#arrayLen(arguments.advisories)# found):", "cyan");
			for (var advisory in arguments.advisories) {
				out("  ~ #advisory.description#", "cyan");
				for (var match in advisory.matches) {
					out("    #match#");
				}
				// Advisory fix lines are intentionally uncolored so the
				// section header and description carry the cyan accent and
				// opt-in items read lighter than breaking-change fixes
				// (which use cyan on the fix line for stronger emphasis).
				out("    -> #advisory.fix#");
				out("");
			}
		}

		if (arrayLen(arguments.passed)) {
			out("All Clear (#arrayLen(arguments.passed)# checks):", "green");
			for (var p in arguments.passed) {
				out("  + #p#", "green");
			}
		}

		out("");
		// The framework swap is `wheels upgrade apply` (#3035) —
		// `brew upgrade wheels` only updates the CLI binary, never the
		// app's vendored framework copy.
		out("Apply with: wheels upgrade apply");
	}

	// ── Upgrade Apply (bundled-source swap, #3035) ───

	/**
	 * Perform the framework swap: copy the CLI's bundled vendor/wheels/
	 * over the project's vendor/wheels/, backing up the existing copy
	 * first unless the user opted out.
	 *
	 * Scope (PR1, #3035): only the CLI's bundled framework is supported
	 * as a source, so `--to=<version>` is an assertion — a value that
	 * doesn't match the bundled version is a hard error. Downloading
	 * arbitrary --to= targets (via ReleaseChannel) is the PR2 follow-up.
	 *
	 * A bundled framework older than the installed vendor/wheels/ is
	 * refused unless --allow-downgrade is passed.
	 *
	 * Every refusal throws Wheels.UpgradeApplyFailed AFTER printing the
	 * guidance, mirroring validate()'s print-then-throw convention so the
	 * process exits non-zero (#2941) without losing the human-readable
	 * explanation.
	 */
	private string function runUpgradeApply(string targetVersion = "", boolean doBackup = true, boolean allowDowngrade = false) {
		var nl = chr(10);

		// resolveProjectRoot() falls back to cwd when no vendor/wheels/ is
		// found walking up, so "is this a Wheels app?" is decided by the
		// vendor/wheels/ probe below — not by projectRoot being empty.
		var vendorDir = variables.projectRoot & "/vendor/wheels";
		if (!$safeDirExists(vendorDir)) {
			out("No vendor/wheels/ found at #vendorDir#", "red");
			out("Run 'wheels upgrade apply' from an existing app's root, or scaffold a new app with 'wheels new <name>'.");
			throw(
				type = "Wheels.UpgradeApplyFailed",
				message = "No vendor/wheels/ found at #vendorDir# — run `wheels upgrade apply` from a Wheels app root."
			);
		}

		var sourceDir = $resolveBundledFrameworkSource();
		if (!len(sourceDir)) {
			out("Could not locate the CLI's bundled framework — the CLI install may be incomplete.", "red");
			out("Tried (in order): the WHEELS_FRAMEWORK_PATH env var, then walking up from the module's own location.");
			throw(
				type = "Wheels.UpgradeApplyFailed",
				message = "Could not locate the CLI's bundled framework (tried WHEELS_FRAMEWORK_PATH, then the module's own install tree)."
			);
		}

		var upgrader = new services.FrameworkUpgrader();
		var bundledVersion = upgrader.readFrameworkVersion(sourceDir);

		if (len(arguments.targetVersion) && arguments.targetVersion != bundledVersion) {
			out("Requested --to=#arguments.targetVersion# but the CLI's bundled framework is #len(bundledVersion) ? bundledVersion : 'unknown'#.", "yellow");
			out("Either:");
			out("  - Install a CLI that bundles your target (brew upgrade wheels / scoop update wheels), then re-run wheels upgrade apply.");
			out("  - Or omit --to= to apply the bundled framework directly.");
			throw(
				type = "Wheels.UpgradeApplyFailed",
				message = "--to=#arguments.targetVersion# does not match the CLI's bundled framework version (#bundledVersion#). Downloading arbitrary versions is not supported yet — see ##3035."
			);
		}

		// Run the service's pre-mutation refusal checks BEFORE announcing the
		// plan (#3039 review, blocking): the plan ends with the restore
		// one-liner (`rm -rf "<vendor/wheels>" && mv …`), and printing it on
		// a refusal path would hand the user a recovery command for a backup
		// that was never made — running it deletes the intact vendor/wheels/.
		// applyUpgrade() re-runs the same checks (idempotent reads, no drift
		// risk); refusals here print-then-throw per the #2941 convention.
		var validationError = upgrader.validateSwap(sourceDir, vendorDir);
		if (len(validationError)) {
			out(validationError, "red");
			throw(type = "Wheels.UpgradeApplyFailed", message = validationError);
		}

		// Refuse a silent downgrade: when the app's vendor/wheels/ is newer
		// than the CLI's bundled framework (app made with a newer CLI or a
		// wheels-be snapshot), applying would replace it with an older copy.
		var installedVersion = upgrader.readFrameworkVersion(vendorDir);
		var direction = $upgradeApplyDirection(installedVersion, bundledVersion);
		if (direction == "downgrade" && !arguments.allowDowngrade) {
			out("vendor/wheels/ is at #installedVersion#, but the CLI's bundled framework is older (#bundledVersion#). Nothing was changed.", "red");
			out("Either:");
			out("  - Install a CLI that bundles #installedVersion# or newer (brew upgrade wheels / scoop update wheels), then re-run wheels upgrade apply.");
			out("  - Or re-run with --allow-downgrade to replace vendor/wheels/ with #bundledVersion# anyway.");
			throw(
				type = "Wheels.UpgradeApplyFailed",
				message = "Refusing to downgrade the framework from #installedVersion# to #bundledVersion# (the CLI's bundled version). Install a newer CLI, or pass --allow-downgrade to proceed."
			);
		}

		// A box.json that pins wheels-core must be updatable before anything
		// changes: left at the old version, a later `box install` copies the
		// old framework back over vendor/wheels/.
		var boxPin = $upgradeApplyBoxPin(upgrader);

		out("Source:  #sourceDir#");
		out("Target:  #vendorDir#");
		out("");

		// Announce the full plan — the exact backup destination and the
		// recovery one-liner — BEFORE any mutation (#3039 review). If the
		// copy is interrupted or dies partway, the user is already holding
		// the restore command instead of fishing an unannounced backup out
		// of a stack trace. The reserved path is passed into applyUpgrade()
		// so the announcement and the actual backup always agree.
		var plan = "";
		if (direction == "upgrade") {
			plan &= "Upgrading framework: #installedVersion# -> #bundledVersion#" & nl;
		} else if (direction == "downgrade") {
			plan &= "Downgrading framework (--allow-downgrade): #installedVersion# -> #bundledVersion#" & nl;
		} else if (direction == "same") {
			plan &= "Reinstalling framework #bundledVersion# (vendor/wheels/ is already at this version)" & nl;
		}
		var backupPath = "";
		if (arguments.doBackup) {
			backupPath = upgrader.reserveBackupPath(vendorDir);
			plan &= "Backing up vendor/wheels -> .wheels/backups/#listLast(backupPath, "/")#/ (outside vendor/, ignored by git)" & nl
				& "If this is interrupted, restore with:" & nl
				& "  rm -rf ""#vendorDir#"" && mv ""#backupPath#"" ""#vendorDir#""" & nl;
		} else {
			plan &= "Replacing vendor/wheels WITHOUT a backup (--nobackup) — the current copy is not recoverable if the swap fails." & nl;
		}
		out(plan);

		var result = {};
		try {
			result = upgrader.applyUpgrade(sourceDir, vendorDir, arguments.doBackup, backupPath);
		} catch (Wheels.FrameworkUpgrader e) {
			// Hierarchical match: catches every service-thrown failure —
			// CopyFailed (partial state; message names the backup to restore
			// from, or the re-vendor instructions when --nobackup) and
			// RenameFailed (backup rename refused; vendor/wheels/ intact).
			// Print the message, then exit non-zero via the standard
			// apply-failure type (print-then-throw, #2941).
			out(e.message, "red");
			throw(type = "Wheels.UpgradeApplyFailed", message = e.message);
		}

		if (!result.success) {
			out(result.error, "red");
			throw(type = "Wheels.UpgradeApplyFailed", message = result.error);
		}

		var summary = "";
		if (len(result.oldVersion)) {
			var verb = {upgrade: "upgraded", downgrade: "downgraded", same: "reinstalled"};
			summary &= "Framework #structKeyExists(verb, direction) ? verb[direction] : "replaced"#: #result.oldVersion# -> #result.newVersion#" & nl;
		} else {
			summary &= "Framework installed: #result.newVersion#" & nl;
		}
		if (len(result.backupDir)) {
			summary &= "Backup:  #result.backupDir#" & nl;
			summary &= "Recover with:  rm -rf ""#vendorDir#"" && mv ""#result.backupDir#"" ""#vendorDir#""" & nl;
		}
		summary &= $upgradeApplyUpdateBoxPin(upgrader, boxPin, result.newVersion);
		summary &= $upgradeApplyLeftoverBackups();

		// Surface root-level manifest files the user may want to review
		// after the upgrade — version refs, dependencies, etc.
		var rootFiles = $collectRootManifestSuggestions();
		if (arrayLen(rootFiles)) {
			summary &= nl & "Files that may carry a framework version reference to review:" & nl;
			for (var f in rootFiles) {
				summary &= "  - " & f & nl;
			}
		}

		out(summary, "green");
		// out() already printed the plan and the summary, and under the stdio MCP
		// server out() is captured into the tool result too, so returning them as
		// well printed the whole report twice in a terminal.
		return "";
	}

	/**
	 * Direction of an apply swap from the installed vendor/wheels/ version
	 * to the bundled one: "upgrade", "downgrade", "same", or "unknown" when
	 * either side is missing or not a version (e.g. an unbuilt checkout's
	 * "@build.version@") — unknown never blocks the swap.
	 */
	private string function $upgradeApplyDirection(required string installedVersion, required string bundledVersion) {
		var versionPattern = "^[vV]?\d+(\.\d+)*([-+][^\r\n]*)?$";
		if (!reFind(versionPattern, trim(arguments.installedVersion)) || !reFind(versionPattern, trim(arguments.bundledVersion))) {
			return "unknown";
		}
		var cmp = new services.SemVer().compare(arguments.bundledVersion, arguments.installedVersion);
		return cmp > 0 ? "upgrade" : (cmp < 0 ? "downgrade" : "same");
	}

	/**
	 * Resolve the CLI's bundled framework source for apply mode. This
	 * deliberately bypasses the project-root candidate that
	 * resolveFrameworkSource() prefers — the project's vendor/wheels/ is
	 * what we're upgrading, so it can never be the source.
	 */
	private string function $resolveBundledFrameworkSource() {
		// 1. WHEELS_FRAMEWORK_PATH env var (same explicit-override semantics
		//    as resolveFrameworkSource — an invalid path hard-fails rather
		//    than silently falling through, see GH #2215).
		var override = "";
		try {
			var javaSystem = createObject("java", "java.lang.System");
			var envValue = javaSystem.getenv("WHEELS_FRAMEWORK_PATH");
			if (!isNull(envValue)) {
				override = envValue;
			}
		} catch (any e) {
			// Env var not accessible in this runtime — treat as unset.
		}
		if (len(trim(override))) {
			if ($safeDirExists(override)) {
				return $normalizePath(override);
			}
			throw(
				type = "Wheels.FrameworkPathInvalid",
				message = "WHEELS_FRAMEWORK_PATH is set to '#override#' but that directory does not exist. Unset the variable to fall back to the CLI's bundled framework."
			);
		}

		// 2. Walk up from moduleRoot looking for vendor/wheels/. On a brew
		//    install moduleRoot is ~/.wheels/modules/wheels/, so the very
		//    first candidate (./vendor/wheels) is the bundled framework; in
		//    a repo checkout (cli/lucli/) the walk lands on the checkout's
		//    own vendor/wheels/.
		if (len(variables.moduleRoot)) {
			var File = createObject("java", "java.io.File");
			var dir = variables.moduleRoot;
			for (var i = 0; i < 6; i++) {
				var canonical = $normalizePath(File.init(dir).getCanonicalPath());
				var candidate = canonical & "/vendor/wheels";
				if ($safeDirExists(candidate)) {
					return candidate;
				}
				var parent = File.init(canonical).getParent();
				if (isNull(parent) || parent == canonical) break;
				dir = parent;
			}
		}

		return "";
	}

	/**
	 * Read box.json's wheels-core pin before `wheels upgrade apply` changes
	 * anything. A box.json that can't be read is refused here: its old pin
	 * would stay, and a later `box install` copies that framework back over
	 * vendor/wheels/. Returns the pin (plus its path) for the post-swap update.
	 */
	private struct function $upgradeApplyBoxPin(required any upgrader) {
		var boxPath = variables.projectRoot & "/box.json";
		var pin = arguments.upgrader.readBoxJsonCorePin(boxPath);
		if (len(pin.error)) {
			out(pin.error, "red");
			out("Fix box.json (or remove its wheels-core dependency), then re-run wheels upgrade apply. Nothing was changed.");
			throw(type = "Wheels.UpgradeApplyFailed", message = pin.error & " Nothing was changed.");
		}
		pin.path = boxPath;
		return pin;
	}

	/**
	 * Old framework backups that an earlier `wheels upgrade apply` (before
	 * 4.2) or a manual swap left inside vendor/. The framework loads every
	 * vendor/ folder as a package, so each one logs a skipped-package error on
	 * every start. Returns a note naming them, or "" when there are none.
	 */
	private string function $upgradeApplyLeftoverBackups() {
		var vendorRoot = variables.projectRoot & "/vendor";
		var leftovers = [];
		for (var name in directoryList(vendorRoot, false, "name")) {
			if (name != "wheels" && reFindNoCase("^wheels.*\.bak", name) && directoryExists(vendorRoot & "/" & name)) {
				arrayAppend(leftovers, "vendor/" & name & "/");
			}
		}
		if (!arrayLen(leftovers)) {
			return "";
		}
		return "Old framework backups are still inside vendor/: " & arrayToList(leftovers, ", ")
			& ". The framework loads every vendor/ folder as a package and logs an error for these on every start: move them to .wheels/backups/ or delete them." & chr(10);
	}

	/**
	 * After the swap, point box.json's wheels-core pins at the framework now in
	 * vendor/wheels/, so a later `box install` keeps it instead of copying
	 * the old version back over it. Returns the summary lines, or "" when
	 * box.json doesn't declare wheels-core. A version that isn't a release
	 * number (a development checkout's placeholder) is never written.
	 * Public so specs can drive it with a real version.
	 */
	public string function $upgradeApplyUpdateBoxPin(required any upgrader, required struct pin, required string newVersion) {
		var nl = chr(10);
		if (!arguments.pin.declared) {
			return "";
		}
		if (!reFind("^\d+\.\d+", arguments.newVersion)) {
			return "box.json: wheels-core left at #arguments.pin.value# (the new framework reports version ""#arguments.newVersion#"", not a release number). Set it to the installed version yourself, or box install copies #arguments.pin.value# back over vendor/wheels/." & nl;
		}
		var lines = "";
		for (var entry in arguments.pin.pins) {
			lines &= $upgradeApplyRepinOne(arguments.upgrader, arguments.pin.path, entry, arguments.newVersion) & nl;
		}
		return lines;
	}

	/**
	 * Update one box.json wheels-core pin (one section) and return its summary
	 * line. A spec apply doesn't rewrite (4.x, >=4.0.0, a channel, a forgebox
	 * spec) gets a warning with the exact line to set; a change is reported
	 * only when a value was actually written.
	 */
	private string function $upgradeApplyRepinOne(required any upgrader, required string path, required struct entry, required string newVersion) {
		var label = arguments.entry.section == "dependencies" ? "box.json" : "box.json (#arguments.entry.section#)";
		var newValue = arguments.upgrader.boxJsonCorePinFor(arguments.entry.value, arguments.newVersion);
		if (!len(newValue)) {
			return "#label#: wheels-core is ""#arguments.entry.value#"", which apply doesn't rewrite. If box install should keep this framework, change it to ""wheels-core"": ""#arguments.newVersion#"".";
		}
		if (newValue == arguments.entry.value) {
			return "#label#: wheels-core already #newValue#";
		}
		var written = 0;
		try {
			written = arguments.upgrader.writeBoxJsonCorePin(arguments.path, newValue, arguments.entry.section);
		} catch (any e) {
			var failure = "vendor/wheels/ is now #arguments.newVersion#, but box.json could not be updated (#e.message#). Set its wheels-core dependency to ""#newValue#"" yourself, or box install copies #arguments.entry.value# back over vendor/wheels/.";
			out(failure, "red");
			throw(type = "Wheels.UpgradeApplyFailed", message = failure);
		}
		if (!written) {
			return "#label#: wheels-core could not be located to rewrite. Set it to ""#newValue#"" yourself, or box install copies #arguments.entry.value# back over vendor/wheels/.";
		}
		return "#label#: wheels-core #arguments.entry.value# -> #newValue# (so box install keeps this framework)";
	}

	/**
	 * List root-level manifest / config files that may carry a wheels
	 * version reference the user wants to review after an upgrade.
	 * Filters to files that actually exist so the printed notice is
	 * actionable.
	 */
	private array function $collectRootManifestSuggestions() {
		var candidates = ["box.json", "wheels.json", "config/settings.cfm"];
		var existing = [];
		for (var rel in candidates) {
			if (fileExists(variables.projectRoot & "/" & rel)) {
				arrayAppend(existing, rel);
			}
		}
		return existing;
	}

	// ── Test Execution ───────────────────────────────

	/**
	 * True when a `wheels test` JSON result should map to a non-zero CLI
	 * exit via Wheels.TestsFailed. Aligns with tools/test-local.sh and
	 * tools/ci/run-tests.sh: Fail/Error, a rejected directory= scope
	 * (#3083), a vacuous 0-bundle discovery (#3083), or unloadable
	 * *Spec.cfc files that displayTestResults already WARNs about.
	 *
	 * Public ONLY so the CLI specs can reach it (cli/CLAUDE.md "public
	 * for specs" carve-out); hidden from MCP via the structural $-prefix
	 * sweep. bundlesDiscovered is read with structKeyExists — Lucee's
	 * Elvis treats 0 as empty, which would hide the exact 0-bundle case.
	 */
	public boolean function $cliTestResultFailed(
		required struct result,
		numeric specsFailedToLoad = 0,
		boolean defaultScope = false,
		boolean coreTests = false
	) {
		// The runner's failure envelope (app-runner.cfm: a failed test-db
		// populate, a missing runner) is {success: false, error, message} with
		// no test counts at all. A result document never carries `success`.
		if (
			structKeyExists(arguments.result, "success")
			&& isBoolean(arguments.result.success)
			&& !arguments.result.success
		) {
			return true;
		}
		// Anything else without counts is not a TestBox result either (e.g.
		// an error document carrying only message/detail, which printed
		// "0 passed" and exited 0) — it can never be a pass (#2963).
		var hasCounts = false;
		for (var countKey in ["totalPass", "totalFail", "totalError", "bundleStats"]) {
			if (structKeyExists(arguments.result, countKey)) {
				hasCounts = true;
			}
		}
		if (!hasCounts) {
			return true;
		}
		if (structKeyExists(arguments.result, "directoryRejected") && arguments.result.directoryRejected) {
			return true;
		}
		// No bundles is a failure for a scope the user asked for, but not for the
		// default scope of an app that has no spec files yet (issue 3921). Spec
		// files on disk that the runner did not discover (a broken mapping, the
		// wrong webroot) stay a failure, with the runner's warning shown.
		if (
			structKeyExists(arguments.result, "bundlesDiscovered")
			&& arguments.result.bundlesDiscovered == 0
			&& !(arguments.defaultScope && !$specRootHasSpecFiles(arguments.coreTests))
		) {
			return true;
		}
		if (arguments.specsFailedToLoad > 0) {
			return true;
		}
		return ((arguments.result.totalFail ?: 0) + (arguments.result.totalError ?: 0)) > 0;
	}

	/**
	 * The error message a failed test-runner response carries, or "" when it carries none. A run that
	 * failed before producing counts returns {success:false, error, message} — e.g. the core runner's
	 * "Test database not available" guard, or a test-db populate failure. Some engine errors instead
	 * surface as a serialized exception document whose Message / RootCause.message holds the cause, so
	 * those are checked as a fallback. Used to surface the real cause instead of "no test bundles ran"
	 * (#4408). Public only so the CLI specs can reach it (cli/CLAUDE.md "public for specs" carve-out);
	 * hidden from MCP via the $-prefix sweep.
	 */
	public string function $runnerErrorMessage(required any result) {
		if (!isStruct(arguments.result)) {
			return "";
		}
		for (var key in ["error", "message"]) {
			if (structKeyExists(arguments.result, key) && isSimpleValue(arguments.result[key]) && len(trim(arguments.result[key]))) {
				return trim(arguments.result[key]);
			}
		}
		if (
			structKeyExists(arguments.result, "RootCause")
			&& isStruct(arguments.result.RootCause)
			&& structKeyExists(arguments.result.RootCause, "message")
			&& isSimpleValue(arguments.result.RootCause.message)
			&& len(trim(arguments.result.RootCause.message))
		) {
			return trim(arguments.result.RootCause.message);
		}
		return "";
	}

	/**
	 * True when a run of the DEFAULT scope (no --filter / --directory / path)
	 * discovered no spec bundles, the spec root has no .cfc files on disk, and
	 * nothing else went wrong: an app with no specs yet, such as a fresh
	 * `wheels new` app (issue 3921). Reported as a notice with exit 0. Public
	 * for specs; hidden from MCP via the $-prefix sweep.
	 */
	public boolean function $isEmptyDefaultRun(
		required any result,
		boolean defaultScope = false,
		boolean coreTests = false
	) {
		return arguments.defaultScope
			&& isStruct(arguments.result)
			&& structKeyExists(arguments.result, "bundlesDiscovered")
			&& isNumeric(arguments.result.bundlesDiscovered)
			&& arguments.result.bundlesDiscovered == 0
			&& !$specRootHasSpecFiles(arguments.coreTests)
			&& !$cliTestResultFailed(result = arguments.result, defaultScope = true, coreTests = arguments.coreTests);
	}

	/**
	 * True when the default spec root (tests/specs, or vendor/wheels/tests/specs
	 * with --core) holds any .cfc file, at any depth. Public for specs.
	 */
	public boolean function $specRootHasSpecFiles(boolean coreTests = false) {
		var specRoot = variables.projectRoot & (arguments.coreTests ? "/vendor/wheels/tests/specs" : "/tests/specs");
		return directoryExists(specRoot) && arrayLen(directoryList(specRoot, true, "path", "*.cfc")) > 0;
	}

	/**
	 * True when a `wheels browser test` JSON result should map to a
	 * non-zero CLI exit via Wheels.TestsFailed. Public for specs;
	 * hidden from MCP via the structural sweep.
	 */
	public boolean function $browserTestResultFailed(required struct data) {
		return ((arguments.data.totalFail ?: 0) + (arguments.data.totalError ?: 0)) > 0;
	}

	/**
	 * Process-exit seam for `wheels test`. The only Wheels.TestsFailed
	 * throw site on that path — runTests calls this after the report
	 * flushes. Composes $cliTestResultFailed. Public for specs; hidden
	 * from MCP via the structural $-prefix sweep.
	 */
	public void function $throwIfCliTestsFailed(
		required struct result,
		numeric specsFailedToLoad = 0,
		boolean defaultScope = false,
		boolean coreTests = false
	) {
		if (
			$cliTestResultFailed(
				result = arguments.result,
				specsFailedToLoad = arguments.specsFailedToLoad,
				defaultScope = arguments.defaultScope,
				coreTests = arguments.coreTests
			)
		) {
			throw(type = "Wheels.TestsFailed", message = "Tests failed — see the report above.");
		}
	}

	/**
	 * Process-exit seam for `wheels browser test`. The only
	 * Wheels.TestsFailed throw site on that path. Composes
	 * $browserTestResultFailed. Public for specs; hidden from MCP
	 * via the structural sweep.
	 */
	public void function $throwIfBrowserTestsFailed(required struct data) {
		if ($browserTestResultFailed(arguments.data)) {
			throw(type = "Wheels.TestsFailed", message = "Tests failed — see the report above.");
		}
	}

	/**
	 * Disk-vs-loaded delta used by displayTestResults' unloadable WARN
	 * and by runTests' exit decision, so a skipped *Spec.cfc cannot
	 * warn-and-exit-0. Best-effort: probe failures return 0.
	 */
	private numeric function $countSpecsFailedToLoad(required any result, string testDirectory = "") {
		if (!len(arguments.testDirectory) || !isStruct(arguments.result)) {
			return 0;
		}
		try {
			var runner = new services.TestRunner(projectRoot = variables.projectRoot);
			var diskCount = runner.countSpecsOnDisk(arguments.testDirectory);
			var loadedCount = (structKeyExists(arguments.result, "bundleStats") && isArray(arguments.result.bundleStats))
				? arrayLen(arguments.result.bundleStats)
				: 0;
			// A bundle-selected or sharded run (--failed, --shards) loads only its
			// slice. Bundles the runner discovered but did not select were never
			// asked to load, so they do not count as failed to load.
			loadedCount += $unselectedBundleCount(arguments.result);
			if (diskCount > loadedCount) {
				return diskCount - loadedCount;
			}
		} catch (any probeErr) {
			verbose("Failed-to-load probe failed: #probeErr.message#");
		}
		return 0;
	}

	/**
	 * How many discovered bundles the runner left out of this run on purpose
	 * (`bundlesDiscovered` minus `bundlesSelected`): the rest of the suite for a
	 * shard, or the bundles `--failed` did not ask for. 0 for a full run and
	 * for a payload without both counts. Public for specs; hidden from MCP via
	 * the $-prefix sweep.
	 */
	public numeric function $unselectedBundleCount(required any result) {
		if (!isStruct(arguments.result)) {
			return 0;
		}
		for (var countKey in ["bundlesDiscovered", "bundlesSelected"]) {
			if (!structKeyExists(arguments.result, countKey) || !isNumeric(arguments.result[countKey])) {
				return 0;
			}
		}
		return max(0, arguments.result.bundlesDiscovered - arguments.result.bundlesSelected);
	}

	/**
	 * What to tell someone whose `wheels test` found no running server for
	 * this project (issue 3972). tools/test-local.sh exists only in the Wheels
	 * framework repository, so it is suggested only there: an app vendors
	 * vendor/wheels/tests/specs but never has tools/test-local.sh. Public for
	 * specs; hidden from MCP via the $-prefix sweep.
	 */
	public array function $testServerHints() {
		var hints = ["wheels test runs the specs on this project's own running server. Start it with: wheels start"];
		if (
			fileExists(variables.projectRoot & "/tools/test-local.sh")
			&& directoryExists(variables.projectRoot & "/vendor/wheels/tests/specs")
		) {
			arrayAppend(hints, "Or, in the Wheels framework repository: bash tools/test-local.sh (starts and stops its own server)");
		}
		return hints;
	}

	/**
	 * Turn `--failed` / `--failed-first` into the bundle lists the runner is
	 * asked for, read from the last recorded run (services/TestRunHistory.cfc).
	 * `--failed` with no record throws (a missing record is not a pass); with
	 * a record that holds no failure in the scope it returns stop=true and the
	 * caller runs nothing. `--failed-first` with nothing to put first runs the
	 * scope in its normal order. Never falls back to a wider selection.
	 * Public for specs; hidden from MCP via the $-prefix sweep.
	 *
	 * @failedMode "" (off), "only" (--failed) or "first" (--failed-first).
	 * @filter     The resolved dotted scope ("" for the default scope).
	 * @return     {only, first, stop, notice}
	 */
	public struct function $resolveTestBundleSelection(
		string failedMode = "",
		string filter = "",
		boolean coreTests = false
	) {
		var rv = {only = [], first = [], stop = false, notice = ""};
		if (!len(arguments.failedMode)) {
			return rv;
		}
		var onlyFailed = arguments.failedMode == "only";
		// The server runs this project's vendored framework. One that predates
		// bundle selection would ignore the parameter and run everything.
		if (!fileExists(variables.projectRoot & "/vendor/wheels/wheelstest/BundleSelection.cfc")) {
			if (onlyFailed) {
				throw(
					type = "Wheels.TestSelectionUnsupported",
					message = "wheels test --failed needs a Wheels version whose test runner supports bundle selection (vendor/wheels/wheelstest/BundleSelection.cfc is missing from this project). Nothing was run."
				);
			}
			rv.notice = "This project's Wheels version cannot reorder bundles; --failed-first is running the scope in its normal order.";
			return rv;
		}
		var history = new services.TestRunHistory(projectRoot = variables.projectRoot);
		var recorded = history.read();
		if (!recorded.exists || !recorded.valid) {
			if (onlyFailed) {
				throw(
					type = "Wheels.NoTestHistory",
					message = "wheels test --failed: no recorded test run found (tests/.wheelstest/last-run.json is missing or unreadable). Run wheels test first. Nothing was run."
				);
			}
			rv.notice = "No recorded test run yet (tests/.wheelstest/last-run.json); --failed-first is running the scope in its normal order.";
			return rv;
		}
		var scope = len(arguments.filter) ? arguments.filter : (arguments.coreTests ? "wheels.tests.specs" : "tests.specs");
		var failed = history.failedBundles(scope);
		if (!arrayLen(failed)) {
			if (onlyFailed) {
				rv.stop = true;
				rv.notice = "No failed bundles are recorded for " & scope & " (last recorded run: " & recorded.updatedAt & "). Nothing to rerun; no specs were run.";
			} else {
				rv.notice = "No failed bundles are recorded for " & scope & "; --failed-first is running the scope in its normal order.";
			}
			return rv;
		}
		if (onlyFailed) {
			rv.only = failed;
		} else {
			rv.first = failed;
		}
		return rv;
	}

	/**
	 * True when a `--failed` run came back with more bundles than were asked
	 * for: the runner ignored the selection (a custom tests/runner.cfm that
	 * does not include the framework runner) and ran the wider scope. Public
	 * for specs; hidden from MCP via the $-prefix sweep.
	 */
	public boolean function $testSelectionIgnored(required any result, array onlyBundles = []) {
		if (
			!arrayLen(arguments.onlyBundles)
			|| !isStruct(arguments.result)
			|| !structKeyExists(arguments.result, "bundleStats")
			|| !isArray(arguments.result.bundleStats)
		) {
			return false;
		}
		return arrayLen(arguments.result.bundleStats) > arrayLen(arguments.onlyBundles);
	}

	/**
	 * Add the `--failed` / `--failed-first` bundle lists to a test-runner URL
	 * and say what was asked for. A list that fits the request line travels
	 * inline (`onlyBundles` / `firstBundles`); a longer one is written to
	 * tests/.wheelstest/bundle-selection.json and sent as
	 * `bundleSelectionFile=1`. Without a list the URL comes back unchanged.
	 */
	private string function $appendTestBundleSelection(
		required string requestUrl,
		array onlyBundles = [],
		array firstBundles = []
	) {
		var history = new services.TestRunHistory(projectRoot = variables.projectRoot);
		var transport = history.selectionTransport(only = arguments.onlyBundles, first = arguments.firstBundles);
		if (arrayLen(arguments.onlyBundles)) {
			out("Rerunning " & arrayLen(arguments.onlyBundles) & " failed bundle(s) from the last recorded run", "cyan");
		} else if (arrayLen(arguments.firstBundles)) {
			out("Failed first: " & arrayLen(arguments.firstBundles) & " bundle(s) from the last recorded run", "cyan");
		}
		return arguments.requestUrl & transport.query;
	}

	/**
	 * Record a runner response in tests/.wheelstest/last-run.json. Best
	 * effort: a failure to write is a one-line warning, never a failed run.
	 * Only a complete run of the scope may forget bundles whose spec file is
	 * gone; a shard or a `--failed` rerun updates what it ran and leaves the
	 * rest alone.
	 *
	 * @scope The dotted scope the run covered.
	 * @return True when the runner ignored `--failed` (see
	 *         $testSelectionIgnored), after saying so.
	 */
	private boolean function $recordTestRun(
		required any result,
		string scope = "",
		numeric shardCount = 1,
		array onlyBundles = []
	) {
		try {
			var partial = arguments.shardCount > 1 || arrayLen(arguments.onlyBundles) > 0;
			var history = new services.TestRunHistory(projectRoot = variables.projectRoot);
			var recorded = history.record(result = arguments.result, pruneScope = partial ? "" : arguments.scope);
			if (len(recorded.warning)) {
				out(recorded.warning, "yellow");
			} else if (recorded.forgotten > 0) {
				out("Forgot " & recorded.forgotten & " recorded bundle(s) that no longer exist.", "yellow");
			}
		} catch (any recordErr) {
			out("Warning: could not record this run in tests/.wheelstest/last-run.json (" & recordErr.message & ").", "yellow");
		}
		if (!$testSelectionIgnored(result = arguments.result, onlyBundles = arguments.onlyBundles)) {
			return false;
		}
		out("--failed was not applied: the test runner ran more bundles than the " & arrayLen(arguments.onlyBundles) & " requested.", "red");
		out("A custom tests/runner.cfm must end by including the framework runner (see the wheels new template).", "yellow");
		return true;
	}

	/**
	 * Process-exit seam for a `--failed` run whose runner ignored the
	 * selection and ran the wider scope: never a pass.
	 */
	private void function $throwIfTestSelectionIgnored(boolean ignored = false) {
		if (arguments.ignored) {
			throw(type = "Wheels.TestSelectionIgnored", message = "The test runner did not apply --failed — see the output above.");
		}
	}

	/**
	 * `wheels test --write-shard-weights`: write tests/shard-weights.json from
	 * the recorded bundle durations. Runs no specs and needs no server.
	 */
	private string function $writeTestShardWeights() {
		var history = new services.TestRunHistory(projectRoot = variables.projectRoot);
		var outcome = history.writeShardWeights();
		if (!outcome.written) {
			throw(type = "Wheels.NoTestHistory", message = "wheels test --write-shard-weights: " & outcome.message);
		}
		var parts = [outcome.recorded & " from recorded runs"];
		if (outcome.kept > 0) {
			arrayAppend(parts, outcome.kept & " kept from the previous file");
		}
		if (outcome.dropped > 0) {
			arrayAppend(parts, outcome.dropped & " dropped because the spec file is gone");
		}
		out("Wrote tests/shard-weights.json: " & outcome.count & " bundle weight(s) (" & arrayToList(parts, ", ") & ").", "green");
		out("No specs were run. Use the weights with: wheels test --shards <n> --shard <k> --shard-weights");
		return "";
	}

	private string function runTests(
		string filter = "",
		string reporter = "simple",
		string format = "json",
		boolean verboseOutput = false,
		boolean coreTests = false,
		string db = "sqlite",
		boolean ciMode = false,
		boolean useTestDB = true,
		boolean dbExplicit = false,
		string basePath = "",
		numeric timeoutSeconds = 900,
		boolean shardRequested = false,
		numeric shardCount = 1,
		numeric shardIndex = 1,
		boolean shardWeights = false,
		array onlyBundles = [],
		array firstBundles = [],
		numeric slowest = 0,
		boolean sqlCounts = false
	) {
		var serverPort = $requireOwnRunningServer($testServerHints());

		// Subfolder-mounted apps (`set(subpath="/myapp")`, #2985/#3026) serve the
		// test runner under a URL prefix the rewrite layer expects — without it
		// the request never routes to the app. Resolve the prefix from the
		// explicit --base-path flag, else WHEELS_SUBPATH, else the subpath
		// setting in config/settings.cfm; root-mounted apps resolve to "".
		var resolvedBasePath = $resolveTestBasePath(basePath);
		var testPath = $buildTestRunnerPath(coreTests, resolvedBasePath);

		// Print the suite type with a truthful datasource label. Issue #2489:
		// the previous output echoed `--db` even for app tests where the
		// framework's app-runner ignores `url.db` and uses the user's
		// configured datasource (or `<datasource>_test` when --useTestDB).
		// That misled users into thinking app tests had run against the
		// engine they passed.
		//
		// `--db` is honoured only for `--core` (the framework's matrix self-
		// test, where `wheelstestdb_<db>` is wired up across engines). For
		// app tests, surface the real source-of-truth instead and warn if
		// the user explicitly passed --db.
		if (coreTests) {
			out("Running core tests (#db#)...", "cyan");
		} else {
			var resolvedDataSource = $resolveAppTestDataSource(useTestDB);
			out("Running app tests (#resolvedDataSource#)...", "cyan");
			if (dbExplicit) {
				out("", "yellow");
				out("Warning: --db only applies to --core tests; ignoring for the app suite.", "yellow");
				out("App tests run against the configured app datasource (or", "yellow");
				out("<datasource>_test when --test-db is set). To test against a different", "yellow");
				out("engine, point your app's datasource env var at it (or use --core).", "yellow");
				out("See: command-line-tools/wheels-commands/testing##testing-against-different-engines", "yellow");
				out("", "yellow");
			}
		}

		if (len(filter)) {
			// Surface the resolved filter so users see what the auto-prefix
			// (`browser` → `tests.specs.browser`) actually scoped to. Also
			// makes silent server-side fallback visible if anything slips
			// through.
			out("Scope: #filter#", "cyan");
		}

		// Reload the isolated `_wheelsTest` application scope before an app
		// test run (RETEST-2461 B): specs execute in a separate CFML
		// application scope (suffix `_wheelsTest`, #3374) whose routes and
		// model config are cached from its first boot. Anything scaffolded
		// after that first run — e.g. `api-resource`'s `/api` routes and
		// model config — stays invisible to the runner because `wheels reload`
		// only restarts the live scope. Restart the test scope here so the
		// suite reflects the code on disk. Core tests keep their own runner
		// and reload semantics, so this is app-mode only.
		if (!coreTests) {
			$reloadTestApplication(serverPort, testPath);
		}

		// Struct (not a bare local) so the catch-block write persists on
		// BoxLang — local assignments inside catch are discarded there
		// (CLAUDE.md cross-engine invariant 11). result/specsFailedToLoad
		// live here too so $throwIfCliTestsFailed can run AFTER the try
		// (a throw inside would be swallowed as a crashed run).
		var runState = {crashed = false, hasResult = false, result = {}, specsFailedToLoad = 0, selectionIgnored = false};

		try {
			var testUrl = "#$serverUrlBase(serverPort)##testPath#?format=#format#&db=#db#";
			// App tests default to running against the <appname>_test
			// datasource so chapter-6-style manual signups in the dev DB
			// don't bleed into chapter-7 specs. Core tests already pick
			// datasources from url.db so leave them alone.
			// Send useTestDB EXPLICITLY for every app run. The app
			// runner now defaults an omitted flag to true (test DB), so omitting
			// the parameter on --no-test-db would be reinterpreted as true and
			// defeat the advertised opt-out. Core tests pick datasources from
			// url.db, so they never carry useTestDB.
			if (!coreTests) {
				testUrl &= "&useTestDB=" & (useTestDB ? "true" : "false");
			}
			if (len(filter)) {
				testUrl &= "&directory=#filter#";
			}
			testUrl = $appendTestShardParams(
				url = testUrl,
				shardRequested = arguments.shardRequested,
				shardCount = arguments.shardCount,
				shardIndex = arguments.shardIndex,
				shardWeights = arguments.shardWeights
			);
			if (arguments.shardRequested) {
				out("Shard " & arguments.shardIndex & "/" & arguments.shardCount & (arguments.shardWeights ? " (weighted)" : ""), "cyan");
			}
			// --failed / --failed-first: ask the runner for the recorded bundles.
			testUrl = $appendTestBundleSelection(
				requestUrl = testUrl,
				onlyBundles = arguments.onlyBundles,
				firstBundles = arguments.firstBundles
			);
			testUrl = $appendTestSqlCountsParam(testUrl = testUrl, sqlCounts = arguments.sqlCounts);

			var httpResult = makeHttpRequest(testUrl, arguments.timeoutSeconds * 1000);

			// Try to parse JSON result
			if (isJSON(httpResult)) {
				var result = deserializeJSON(httpResult);
				var resolvedDir = len(filter)
					? filter
					: (coreTests ? "wheels.tests.specs" : "tests.specs");

				// Reporter dispatch. `--reporter=json` and `--reporter=tap` are
				// the CI-friendly modes; `simple` (default) keeps the colorful
				// human-readable rollup. Without this branch the reporter flag
				// was parsed and passed in but never used (onboarding F12).
				var isFailureEnvelope = structKeyExists(result, "success") && isBoolean(result.success) && !result.success;
				if (isFailureEnvelope && lCase(arguments.reporter) != "json") {
					// The runner refused before running anything (e.g. the
					// test-db populate failed). There are no counts to render,
					// so print its own explanation; the exit seam below fails.
					out("Test run failed before any spec ran: #result.error ?: 'runner error'#", "red");
					if (len(result.message ?: "")) out(result.message, "yellow");
					if (len(result.detail ?: "")) out(result.detail);
				} else {
					switch (lCase(arguments.reporter)) {
						case "json":
							out(httpResult);
							break;
						case "tap":
							emitTapResults(result);
							break;
						case "simple":
						default:
							displayTestResults(result, verboseOutput, resolvedDir, ciMode, !len(filter), coreTests, arguments.slowest);
					}
				}

				// Remember each bundle's outcome for --failed, --failed-first and
				// --write-shard-weights (best effort), and notice a runner that
				// ignored --failed.
				runState.selectionIgnored = $recordTestRun(
					result = result,
					scope = resolvedDir,
					shardCount = arguments.shardCount,
					onlyBundles = arguments.onlyBundles
				);

				// Stash for the post-try throw seam. Throwing here would be
				// swallowed by the catch below as a crashed run.
				runState.hasResult = true;
				runState.result = result;
				runState.specsFailedToLoad = $countSpecsFailedToLoad(
					result = result,
					testDirectory = resolvedDir
				);
			} else {
				// Could be an HTML error page. Either way no result document was
				// produced — the run crashed, which must exit non-zero (#2963).
				runState.crashed = true;
				if (reFindNoCase("<html", httpResult)) {
					out("Server returned HTML instead of JSON — possible error page.", "red");
					out("Check server logs or visit the test URL directly.", "yellow");
					verbose(httpResult);
				} else {
					out(httpResult);
				}
			}
		} catch (any e) {
			runState.crashed = true;
			// A read timeout here is indistinguishable from a hung app to anyone who has not
			// seen it before, because the runner produced no document at all — the suite may
			// well have passed (issue #3352). Say which side gave up, and how to give it longer.
			if (reFindNoCase("(read timed out|SocketTimeout)", e.message)) {
				out("Test run timed out after #arguments.timeoutSeconds#s waiting for the suite to finish.", "red");
				out("The specs may have passed — the CLI stopped waiting, the runner did not stop running.", "yellow");
				// The abandoned run still holds the server's test-runner lock, so a
				// re-run queues behind it rather than starting at once (issue #3683).
				out("That run is still executing on the server; a re-run waits for it to finish first.", "yellow");
				// --test-timeout works on every LuCLI runtime; a plain --timeout
				// only reaches the module on builds with the LuCLI #130 fix.
				out("Give it longer:  wheels test --test-timeout=#arguments.timeoutSeconds * 2#", "yellow");
				out("Or set WHEELS_TEST_TIMEOUT=<seconds> for the whole environment (MCP clients: pass timeout).", "yellow");
				out("Or scope the run:  wheels test --filter=<subdirectory>", "yellow");
			} else {
				out("Test execution failed: #e.message#", "red");
			}
		}

		// Exit non-zero when specs failed/errored so CI and shells can detect it.
		// Previously runTests always returned "" → `wheels test` exited 0 even when
		// tests failed, silently green-lighting broken builds. CLI audit H6.
		// Sole Wheels.TestsFailed site for this path — do not throw beside it.
		if (runState.hasResult) {
			$throwIfCliTestsFailed(
				result = runState.result,
				specsFailedToLoad = runState.specsFailedToLoad,
				defaultScope = !len(arguments.filter),
				coreTests = arguments.coreTests
			);
		}
		// A crash during the HTTP/parse phase printed red but exited 0 — the
		// seam above only covers FAILING tests, not CRASHED runs (#2963).
		if (runState.crashed) {
			throw(type = "Wheels.TestRunFailed", message = "Test run crashed before producing results — see the output above.");
		}
		// A runner that ignored --failed ran the whole scope instead: never a pass.
		$throwIfTestSelectionIgnored(runState.selectionIgnored);

		return "";
	}

	/**
	 * Emit results in TAP (Test Anything Protocol) v13 format. Used by CI
	 * tooling that consumes a flat list of `ok`/`not ok` lines plus an
	 * optional YAML diagnostic block per failure.
	 *
	 * Spec: https://testanything.org/tap-version-13-specification.html
	 */
	private void function emitTapResults(required any result) {
		if (!isStruct(arguments.result)) {
			out("TAP version 13");
			out("1..0");
			out("##  Bail out! Test runner returned non-struct payload.");
			return;
		}

		// Flatten: walk every spec across every bundle/suite into a sequential
		// list. TAP requires monotonically-numbered tests starting at 1.
		// Mutable state lives on a parent struct so the recursive walker sees
		// it by reference on Adobe CF (closures capture struct refs reliably
		// but plain `var` captures can copy on Adobe — see CLAUDE.md).
		var ctx = {tests: []};
		for (var bundle in (arguments.result.bundleStats ?: [])) {
			for (var suite in (bundle.suiteStats ?: [])) {
				$tapWalkSuite(suite, ctx);
			}
		}

		out("TAP version 13");
		out("1..#arrayLen(ctx.tests)#");
		var i = 0;
		for (var t in ctx.tests) {
			i++;
			var ok = (t.status == "Passed") ? "ok" : "not ok";
			var directive = t.skipped ? " ## SKIP" : "";
			out("#ok# #i# - #t.name##directive#");
			if (t.status != "Passed" && !t.skipped && len(t.failMessage)) {
				// YAML diagnostic block, indented per TAP spec.
				out("  ---");
				out("  message: " & tapEscapeYaml(t.failMessage));
				if (len(t.failOrigin)) {
					out("  origin: " & tapEscapeYaml(t.failOrigin));
				}
				out("  ...");
			}
		}
	}

	/**
	 * Recursively flatten one suite (and its nested suites) into ctx.tests as
	 * sequential TAP entries, including a synthetic entry for suite-level
	 * errors. ctx is a struct so the shared list is visible by reference
	 * across recursive calls on Adobe CF.
	 */
	private void function $tapWalkSuite(required any suite, required struct ctx) {
		for (var sp in (arguments.suite.specStats ?: [])) {
			arrayAppend(arguments.ctx.tests, {
				name: sp.name ?: "(unnamed)",
				status: sp.status ?: "Failed",
				failMessage: sp.failMessage ?: "",
				// failOrigin can be an array of stack-frame structs, not a
				// string. Coerce to a string here so the YAML emitter below
				// (tapEscapeYaml) never receives an array and crashes the
				// whole TAP run on the first failing spec. See CLI audit H6.
				failOrigin: $tapOriginString(sp.failOrigin ?: ""),
				skipped: (sp.status ?: "") == "Skipped"
			});
		}
		// Suite-level errors (e.g. spec-file failed to compile, beforeAll
		// threw) are reported on the suite itself with empty specStats —
		// surface them as a synthetic test so they don't disappear.
		if (
			arrayIsEmpty(arguments.suite.specStats ?: [])
			&& listFindNoCase("Failed,Error", arguments.suite.status ?: "")
		) {
			arrayAppend(arguments.ctx.tests, {
				name: (arguments.suite.name ?: "(unnamed suite)") & " (suite-level)",
				status: arguments.suite.status,
				failMessage: arguments.suite.globalException ?: "",
				failOrigin: "",
				skipped: false
			});
		}
		for (var inner in (arguments.suite.suiteStats ?: [])) {
			$tapWalkSuite(inner, arguments.ctx);
		}
	}

	/**
	 * Quote a string for safe inclusion in a TAP YAML diagnostic block.
	 * Single-quoted YAML escapes `'` as `''` and forbids unescaped newlines,
	 * so we collapse them to spaces — TAP consumers don't render block scalars.
	 */
	private string function tapEscapeYaml(required string value) {
		var v = replace(arguments.value, chr(13) & chr(10), " ", "all");
		v = replace(v, chr(10), " ", "all");
		v = replace(v, chr(13), " ", "all");
		v = replace(v, "'", "''", "all");
		return "'" & v & "'";
	}

	/**
	 * Coerce a TestBox failOrigin into a single string for the TAP YAML block.
	 * TestBox reports failOrigin as an array of stack-frame structs (Raw_Trace /
	 * template+line), but the TAP emitter needs a scalar — passing the array to
	 * tapEscapeYaml() throws "Cannot cast Array to string" and aborts the run.
	 * See CLI audit H6.
	 */
	private string function $tapOriginString(required any origin) {
		if (isSimpleValue(arguments.origin)) {
			return arguments.origin;
		}
		if (isArray(arguments.origin) && arrayLen(arguments.origin)) {
			var first = arguments.origin[1];
			if (isSimpleValue(first)) {
				return first;
			}
			if (isStruct(first)) {
				if (structKeyExists(first, "Raw_Trace") && len(first.Raw_Trace)) {
					return first.Raw_Trace;
				}
				var tmpl = first.template ?: "";
				if (len(tmpl)) {
					return tmpl & (structKeyExists(first, "line") ? ":" & first.line : "");
				}
			}
		}
		return "";
	}

	private void function displayTestResults(
		required any result,
		boolean verboseOutput = false,
		string testDirectory = "",
		boolean ciMode = false,
		boolean defaultScope = false,
		boolean coreTests = false,
		numeric slowest = 0
	) {
		if (!isStruct(result)) {
			out(serializeJSON(result));
			return;
		}

		// Parse TestBox JSON format
		var totalPass = result.totalPass ?: (result.totalPassed ?: 0);
		var totalFail = result.totalFail ?: (result.totalFailed ?: 0);
		var totalError = result.totalError ?: (result.totalErrors ?: 0);
		var totalDuration = result.totalDuration ?: 0;
		var total = totalPass + totalFail + totalError;

		// Detect specs that failed to compile. TestBox silently skips bundles
		// it can't load, so its "totalPass: 0, totalFail: 0, totalError: 0"
		// reply is indistinguishable from "you have no specs" or "all specs
		// passed an empty run." We probe the disk and warn if the loaded
		// bundle count is lower than the on-disk *Spec.cfc count. See
		// finding #2 in the 2026-04-29 fresh-VM triage.
		var specsFailedToLoad = $countSpecsFailedToLoad(result, arguments.testDirectory);
		var unloadedSpecPaths = $collectUnloadedSpecs(result, arguments.testDirectory, specsFailedToLoad);

		if (specsFailedToLoad > 0) {
			$printFailedToLoadWarning(specsFailedToLoad, unloadedSpecPaths, result);
		} else if (!$isEmptyDefaultRun(result, arguments.defaultScope, arguments.coreTests)) {
			// An app with no specs yet gets the summary notice, not the runner warnings.
			$printTestResultDiagnostics(result);
		}

		// Display bundle/suite/spec tree if verbose and bundles exist
		if (arguments.verboseOutput && structKeyExists(result, "bundleStats") && isArray(result.bundleStats)) {
			$printVerboseTree(result);
		}

		// Summary line
		var duration = totalDuration > 0 ? " (#numberFormat(totalDuration / 1000, '0.00')#s)" : "";
		$printTestSummaryAndDetails(result, arguments.verboseOutput, totalPass, totalFail, totalError, duration, specsFailedToLoad, arguments.defaultScope, arguments.coreTests);

		// CI mode (--ci): emit GitHub Actions-style error annotations so each
		// failure/error surfaces inline in CI logs and PR-check annotations.
		// testing.mdx documents --ci as tightening output for GitHub Actions
		// and similar runners; before #3113 the flag was parsed and threaded
		// through to here but never consumed — byte-identical to a plain run.
		if (arguments.ciMode) {
			for (var annotation in $buildCiAnnotations(arguments.result)) {
				out(annotation);
			}
		}

		// --slowest=N: where the time went, after the normal summary.
		if (arguments.slowest > 0) {
			for (var slowestLine in $slowestSpecLines(result = arguments.result, limit = arguments.slowest)) {
				out(slowestLine);
			}
		}
	}

	/**
	 * Probe the disk for specs that failed to load (returning their paths)
	 * when the TestBox bundle count is lower than the on-disk *Spec.cfc count.
	 * Best-effort — never lets a probe failure crash the test report.
	 */
	private array function $collectUnloadedSpecs(required any result, required string testDirectory, required numeric specsFailedToLoad) {
		var unloadedSpecPaths = [];
		// A partial run (--failed, --shards) cannot name the unloaded specs: the
		// payload does not say which bundles were left out on purpose.
		if (arguments.specsFailedToLoad > 0 && len(arguments.testDirectory) && $unselectedBundleCount(arguments.result) == 0) {
			try {
				var runner = new services.TestRunner(projectRoot = variables.projectRoot);
				var diskCount = runner.countSpecsOnDisk(arguments.testDirectory);
				var loadedCount = (structKeyExists(arguments.result, "bundleStats") && isArray(arguments.result.bundleStats))
					? arrayLen(arguments.result.bundleStats)
					: 0;
				if (diskCount > loadedCount) {
					var diskSpecs = runner.listSpecsOnDisk(arguments.testDirectory);
					var loadedNames = {};
					if (loadedCount > 0) {
						for (var b in arguments.result.bundleStats) {
							loadedNames[b.name ?: ""] = true;
						}
					}
					for (var p in diskSpecs) {
						if (!structKeyExists(loadedNames, p)) {
							arrayAppend(unloadedSpecPaths, p);
						}
					}
				}
			} catch (any probeErr) {
				// Probe is best-effort — never let it crash the test report.
				verbose("Failed-to-load probe failed: #probeErr.message#");
			}
		}
		return unloadedSpecPaths;
	}

	/**
	 * Print the "specs failed to load" warning block plus any runner-payload
	 * diagnostics (populate / TestBox constructor / 0-bundle / parse error).
	 * Disk-vs-bundleStats is only a proxy — the same WARN used to fire for a
	 * non-TestBox JSON body (e.g. tests/populate.cfm failed) with no compile
	 * error at all.
	 */
	private void function $printFailedToLoadWarning(
		required numeric specsFailedToLoad,
		required array unloadedSpecPaths,
		required any result
	) {
		out("");
		out("WARN  #arguments.specsFailedToLoad# spec file(s) were on disk but not loaded (compile error, empty discovery, or runner error):", "yellow");
		for (var unloaded in arguments.unloadedSpecPaths) {
			out("        #unloaded#", "yellow");
		}
		out("        Visit /wheels/app/tests?format=json for runner diagnostics.", "yellow");
		$printTestResultDiagnostics(arguments.result);
		out("");
	}

	/**
	 * Human-readable lines from a runner JSON body that is missing bundleStats
	 * or carries an explicit error (populate.cfm, TestBox constructor, 0-bundle
	 * discovery). Public so CLI specs can lock the fields without a live server.
	 */
	public array function $testResultDiagnosticLines(required any result) {
		var lines = [];
		if (!isStruct(arguments.result)) {
			return lines;
		}
		var interesting = false;
		if (structKeyExists(arguments.result, "error") && isSimpleValue(arguments.result.error) && len(arguments.result.error)) {
			arrayAppend(lines, "Runner error: #arguments.result.error#");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "message") && isSimpleValue(arguments.result.message) && len(arguments.result.message)) {
			arrayAppend(lines, "Message: #arguments.result.message#");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "detail") && isSimpleValue(arguments.result.detail) && len(arguments.result.detail)) {
			arrayAppend(lines, "Detail: #arguments.result.detail#");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "directoryRejected") && arguments.result.directoryRejected) {
			arrayAppend(lines, "directoryRejected: true");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "bundlesDiscovered") && arguments.result.bundlesDiscovered == 0) {
			arrayAppend(lines, "bundlesDiscovered: 0");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "testDirectoryExists") && !arguments.result.testDirectoryExists) {
			arrayAppend(lines, "testDirectoryExists: false");
			interesting = true;
		}
		if (structKeyExists(arguments.result, "warnings") && isArray(arguments.result.warnings) && arrayLen(arguments.result.warnings)) {
			interesting = true;
			for (var warning in arguments.result.warnings) {
				if (isSimpleValue(warning) && len(warning)) {
					arrayAppend(lines, "Warning: #warning#");
				}
			}
		}
		// Path / resolved-directory only when something above was wrong —
		// a clean pass always carries bundlesDiscovered > 0 and must stay quiet.
		if (interesting) {
			if (structKeyExists(arguments.result, "directoryResolved") && isSimpleValue(arguments.result.directoryResolved) && len(arguments.result.directoryResolved)) {
				arrayAppend(lines, "directoryResolved: #arguments.result.directoryResolved#");
			}
			if (structKeyExists(arguments.result, "testDirectoryPath") && isSimpleValue(arguments.result.testDirectoryPath) && len(arguments.result.testDirectoryPath)) {
				arrayAppend(lines, "testDirectoryPath: #arguments.result.testDirectoryPath#");
			}
		}
		return lines;
	}

	private void function $printTestResultDiagnostics(required any result) {
		for (var line in $testResultDiagnosticLines(arguments.result)) {
			out("        #line#", "yellow");
		}
	}

	/**
	 * Print the bundle/suite/spec tree for a verbose run.
	 */
	private void function $printVerboseTree(required any result) {
		for (var bundle in arguments.result.bundleStats) {
			out("Bundle: #bundle.name ?: 'Unknown'#", "bold");
			if (structKeyExists(bundle, "suiteStats") && isArray(bundle.suiteStats)) {
				for (var suite in bundle.suiteStats) {
					displaySuite(suite, "  ");
				}
			}
		}
		out("");
	}

	/**
	 * Print the summary line, then (on failure and outside verbose mode) the
	 * per-suite failure details with the flat-failures fallback.
	 */
	private void function $printTestSummaryAndDetails(
		required any result,
		required boolean verboseOutput,
		required numeric totalPass,
		required numeric totalFail,
		required numeric totalError,
		required string duration,
		required numeric specsFailedToLoad,
		boolean defaultScope = false,
		boolean coreTests = false
	) {
		var summary = $testSummaryLine(
			result = arguments.result,
			totalPass = arguments.totalPass,
			totalFail = arguments.totalFail,
			totalError = arguments.totalError,
			duration = arguments.duration,
			specsFailedToLoad = arguments.specsFailedToLoad,
			defaultScope = arguments.defaultScope,
			coreTests = arguments.coreTests
		);
		out(summary.text, summary.color);
		for (var skipReason in $collectSkipReasons(arguments.result)) {
			out("  Skipped (#skipReason.count#): #skipReason.message#", "yellow");
		}
		if (arguments.totalFail > 0 || arguments.totalError > 0) {
			out("");

			// Show failure details (skip if verbose already displayed them via displaySuite)
			if (!arguments.verboseOutput) {
				if (structKeyExists(arguments.result, "bundleStats") && isArray(arguments.result.bundleStats)) {
					for (var bundle in arguments.result.bundleStats) {
						if (structKeyExists(bundle, "suiteStats") && isArray(bundle.suiteStats)) {
							displayFailures(bundle.suiteStats);
						}
					}
				}

				// Fallback: check for flat failures array
				if (structKeyExists(arguments.result, "failures") && isArray(arguments.result.failures)) {
					for (var failure in arguments.result.failures) {
						out("  FAIL: #failure.name ?: 'unknown'#", "red");
						if (structKeyExists(failure, "message")) {
							out("    #failure.message#", "yellow");
						}
					}
				}
			}
		}
	}

	/**
	 * The summary line and its colour. A run that discovered no bundles, or
	 * whose directory was rejected, is a failure even with 0 failed specs, so
	 * it is never green: "0 passed" in green used to print just above the
	 * failure (issue 3759). Pure, so specs can pin every case.
	 */
	public struct function $testSummaryLine(
		required any result,
		required numeric totalPass,
		required numeric totalFail,
		required numeric totalError,
		required string duration,
		required numeric specsFailedToLoad,
		boolean defaultScope = false,
		boolean coreTests = false
	) {
		// Skipped specs did not run: they are counted, and a run with skips is never green.
		var totalSkipped = isStruct(arguments.result) ? val(arguments.result.totalSkipped ?: 0) : 0;
		var skippedStr = totalSkipped > 0 ? ", #totalSkipped# skipped" : "";
		if (arguments.totalFail > 0 || arguments.totalError > 0) {
			var failedToLoadStr = arguments.specsFailedToLoad > 0 ? ", #arguments.specsFailedToLoad# failed to load" : "";
			return {
				text = "#arguments.totalPass# passed, #arguments.totalFail# failed, #arguments.totalError# error(s)#skippedStr##failedToLoadStr##arguments.duration#",
				color = "red"
			};
		}
		if (arguments.specsFailedToLoad > 0) {
			return {
				text = "#arguments.totalPass# passed, #arguments.specsFailedToLoad# failed to load#arguments.duration#",
				color = "yellow"
			};
		}
		if ($isEmptyDefaultRun(arguments.result, arguments.defaultScope, arguments.coreTests)) {
			return {
				text = "No specs yet: tests/specs has no spec files, so there was nothing to run. Add one with: wheels generate test model <Name>",
				color = "yellow"
			};
		}
		if (isStruct(arguments.result) && $cliTestResultFailed(result = arguments.result)) {
			// Surface the runner's own error when it carries one — a failed test-db populate, a missing
			// datasource ("Datasource [...] doesn't exist") — instead of masking it as "no test bundles
			// ran for this scope", which hid the real cause and read like an empty run (#4408).
			var runnerError = $runnerErrorMessage(arguments.result);
			if (len(runnerError)) {
				return {
					text = "Test run failed: #runnerError##arguments.duration#",
					color = "red"
				};
			}
			return {
				text = "#arguments.totalPass# passed, but no test bundles ran for this scope#arguments.duration#",
				color = "red"
			};
		}
		if (totalSkipped > 0) {
			return {text = "#arguments.totalPass# passed#skippedStr##arguments.duration#", color = "yellow"};
		}
		return {text = "#arguments.totalPass# passed#arguments.duration#", color = "green"};
	}

	/**
	 * Why specs were skipped, from a TestBox result: one entry per distinct reason
	 * (the skip message), with how many specs it covers, in the order first seen.
	 * Pure, so specs can pin it.
	 */
	public array function $collectSkipReasons(required any result) {
		var ctx = {reasons: [], index: {}};
		if (!isStruct(arguments.result)) {
			return ctx.reasons;
		}
		for (var bundle in (arguments.result.bundleStats ?: [])) {
			for (var suite in (bundle.suiteStats ?: [])) {
				$skipWalkSuite(suite, ctx);
			}
		}
		return ctx.reasons;
	}

	/**
	 * Recursively collect skipped specs' reasons from one suite into ctx.
	 */
	private void function $skipWalkSuite(required any suite, required struct ctx) {
		for (var spec in (arguments.suite.specStats ?: [])) {
			if ((spec.status ?: "") != "Skipped") {
				continue;
			}
			var reason = trim(spec.failMessage ?: "");
			if (!len(reason)) {
				reason = "(no reason given)";
			}
			if (structKeyExists(arguments.ctx.index, reason)) {
				arguments.ctx.reasons[arguments.ctx.index[reason]].count++;
			} else {
				arrayAppend(arguments.ctx.reasons, {message: reason, count: 1});
				arguments.ctx.index[reason] = arrayLen(arguments.ctx.reasons);
			}
		}
		for (var inner in (arguments.suite.suiteStats ?: [])) {
			$skipWalkSuite(inner, arguments.ctx);
		}
	}

	/**
	 * The lines `wheels test --slowest=N` prints after the summary: the N slowest
	 * specs with the milliseconds each spent in setup (beforeEach), body and
	 * teardown (afterEach), then how the time splits across every timed spec.
	 * A spec has the phase keys (`setupMs`, `bodyMs`, `teardownMs`) when its
	 * bundle extends wheels.WheelsTest on a Wheels version that reports them;
	 * one without them shows its total and a dash for each phase. The SQL
	 * column appears when the run counted statements (`--sql-counts`). Pure, so
	 * specs can pin it.
	 */
	public array function $slowestSpecLines(required any result, required numeric limit) {
		var lines = [];
		var timings = $collectSpecTimings(arguments.result);
		var specCount = arrayLen(timings.specs);
		if (arguments.limit < 1 || specCount == 0) {
			return lines;
		}
		var shown = min(int(arguments.limit), specCount);
		var showSql = timings.counted > 0;
		arrayAppend(lines, "");
		arrayAppend(lines, "Slowest #shown# of #specCount# specs (ms):");
		arrayAppend(
			lines,
			rJustify("total", 8) & rJustify("setup", 8) & rJustify("body", 8) & rJustify("teardown", 10)
				& (showSql ? rJustify("sql", 7) : "") & "  spec"
		);
		for (var i = 1; i <= shown; i++) {
			var row = timings.specs[i];
			arrayAppend(
				lines,
				rJustify(numberFormat(row.total, "0"), 8)
					& rJustify(row.timed ? numberFormat(row.setup, "0") : "-", 8)
					& rJustify(row.timed ? numberFormat(row.body, "0") : "-", 8)
					& rJustify(row.timed ? numberFormat(row.teardown, "0") : "-", 10)
					& (showSql ? rJustify(row.counted ? numberFormat(row.sql, "0") : "-", 7) : "")
					& "  " & row.name
			);
		}
		if (timings.timed == 0) {
			arrayAppend(lines, "No setup / body / teardown split: it comes from spec bundles that extend wheels.WheelsTest, on a Wheels version that reports setupMs, bodyMs and teardownMs.");
			return lines;
		}
		var phaseTotal = timings.setup + timings.body + timings.teardown;
		arrayAppend(
			lines,
			"Time by phase across #timings.timed# timed specs: "
				& "setup #numberFormat(timings.setup, '0')# ms (#$timingShare(timings.setup, phaseTotal)#%), "
				& "body #numberFormat(timings.body, '0')# ms (#$timingShare(timings.body, phaseTotal)#%), "
				& "teardown #numberFormat(timings.teardown, '0')# ms (#$timingShare(timings.teardown, phaseTotal)#%)"
		);
		if (showSql) {
			arrayAppend(
				lines,
				"SQL statements (model layer) across #timings.counted# counted specs: #numberFormat(timings.sql, '0')# "
					& "(setup #numberFormat(timings.setupSql, '0')#, body #numberFormat(timings.bodySql, '0')#, teardown #numberFormat(timings.teardownSql, '0')#)"
			);
		}
		return lines;
	}

	/**
	 * Every spec that ran in a TestBox result, slowest first, with its phase
	 * milliseconds and SQL count where the result has them, plus the sums over
	 * the timed and the counted specs. A spec that never started (skipped, with
	 * no phase keys) is left out. Pure, so specs can pin it.
	 */
	public struct function $collectSpecTimings(required any result) {
		var ctx = {
			specs: [], timed: 0, counted: 0,
			setup: 0, body: 0, teardown: 0,
			sql: 0, setupSql: 0, bodySql: 0, teardownSql: 0
		};
		if (!isStruct(arguments.result)) {
			return ctx;
		}
		for (var bundle in (arguments.result.bundleStats ?: [])) {
			for (var suite in (bundle.suiteStats ?: [])) {
				$timingWalkSuite(suite, bundle.name ?: "", ctx);
			}
		}
		// Slowest first; specs with the same duration keep the order they ran in.
		arraySort(ctx.specs, function(a, b) {
			if (a.total != b.total) {
				return a.total > b.total ? -1 : 1;
			}
			if (a.order != b.order) {
				return a.order < b.order ? -1 : 1;
			}
			return 0;
		});
		return ctx;
	}

	/**
	 * Recursively collect one suite's specs (and its nested suites') into ctx.
	 * `path` is the bundle name and the names of the suites above this one.
	 */
	private void function $timingWalkSuite(required any suite, required string path, required struct ctx) {
		var suitePath = arguments.path;
		var suiteName = trim(arguments.suite.name ?: "");
		if (len(suiteName)) {
			suitePath = len(suitePath) ? suitePath & " > " & suiteName : suiteName;
		}
		for (var spec in (arguments.suite.specStats ?: [])) {
			var timed = structKeyExists(spec, "setupMs") && structKeyExists(spec, "bodyMs") && structKeyExists(spec, "teardownMs");
			if ((spec.status ?: "") == "Skipped" && !timed) {
				continue;
			}
			var specName = spec.name ?: "(unnamed)";
			var row = {
				name: len(suitePath) ? suitePath & " > " & specName : specName,
				order: arrayLen(arguments.ctx.specs) + 1,
				total: $timingNumber(spec, "totalDuration"),
				timed: timed,
				setup: $timingNumber(spec, "setupMs"),
				body: $timingNumber(spec, "bodyMs"),
				teardown: $timingNumber(spec, "teardownMs"),
				counted: structKeyExists(spec, "sqlCount"),
				sql: $timingNumber(spec, "sqlCount")
			};
			arrayAppend(arguments.ctx.specs, row);
			if (row.timed) {
				arguments.ctx.timed++;
				arguments.ctx.setup += row.setup;
				arguments.ctx.body += row.body;
				arguments.ctx.teardown += row.teardown;
			}
			if (row.counted) {
				arguments.ctx.counted++;
				arguments.ctx.sql += row.sql;
				arguments.ctx.setupSql += $timingNumber(spec, "setupSqlCount");
				arguments.ctx.bodySql += $timingNumber(spec, "bodySqlCount");
				arguments.ctx.teardownSql += $timingNumber(spec, "teardownSqlCount");
			}
		}
		for (var inner in (arguments.suite.suiteStats ?: [])) {
			$timingWalkSuite(inner, suitePath, arguments.ctx);
		}
	}

	/**
	 * A numeric key of a spec's stats, or 0 when it is missing or not a number.
	 */
	private numeric function $timingNumber(required struct spec, required string key) {
		if (structKeyExists(arguments.spec, arguments.key) && isNumeric(arguments.spec[arguments.key])) {
			return val(arguments.spec[arguments.key]);
		}
		return 0;
	}

	/**
	 * `part` as a whole percentage of `whole`, 0 when there is nothing to divide.
	 */
	private numeric function $timingShare(required numeric part, required numeric whole) {
		return arguments.whole > 0 ? round(arguments.part / arguments.whole * 100) : 0;
	}

	/**
	 * Build GitHub Actions workflow-command annotations (one `::error` line per
	 * failed or errored spec) from a TestBox result memento. Returns an empty
	 * array when nothing failed. Pure (no I/O) so it is unit-testable without a
	 * live server — the `--ci` consumer added for issue #3113.
	 *
	 * Format: `::error title=<spec>::<message>`. Message/title are encoded per
	 * the workflow-command rules (newlines → %0A, % → %25, and `:`/`,` in the
	 * title) so a multi-line failMessage stays a single annotation line.
	 */
	public array function $buildCiAnnotations(required any result) {
		var annotations = [];
		if (!isStruct(arguments.result)) {
			return annotations;
		}

		// Walk bundle → suite (recursively) → spec, collecting failures into a
		// shared ctx struct (not a bare array) so the mutation is seen by
		// reference across recursive calls on the CLI's bundled Lucee.
		var ctx = {failures: []};
		for (var bundle in (arguments.result.bundleStats ?: [])) {
			for (var suite in (bundle.suiteStats ?: [])) {
				$ciWalkSuite(suite, ctx);
			}
		}

		for (var failure in ctx.failures) {
			arrayAppend(
				annotations,
				"::error title=" & $encodeAnnotationProperty(failure.name)
					& "::" & $encodeAnnotationData(failure.message)
			);
		}
		return annotations;
	}

	/**
	 * Recursively collect failed/errored specs (and suite-level failures) from
	 * one suite into ctx.failures. ctx is a struct so the shared list is
	 * visible by reference across recursive calls.
	 */
	private void function $ciWalkSuite(required any suite, required struct ctx) {
		for (var spec in (arguments.suite.specStats ?: [])) {
			var status = spec.status ?: "";
			if (status == "Failed" || status == "Error") {
				var message = "";
				if (status == "Failed") {
					message = spec.failMessage ?: "";
				} else if (structKeyExists(spec, "error") && isStruct(spec.error)) {
					message = spec.error.message ?: "";
				}
				arrayAppend(arguments.ctx.failures, {name: (spec.name ?: "(unnamed spec)"), message: message});
			}
		}
		// Suite-level failure with no specs (compile error, beforeAll threw).
		if (
			arrayIsEmpty(arguments.suite.specStats ?: [])
			&& listFindNoCase("Failed,Error", arguments.suite.status ?: "")
		) {
			arrayAppend(arguments.ctx.failures, {
				name: (arguments.suite.name ?: "(unnamed suite)") & " (suite-level)",
				message: arguments.suite.globalException ?: ""
			});
		}
		for (var inner in (arguments.suite.suiteStats ?: [])) {
			$ciWalkSuite(inner, arguments.ctx);
		}
	}

	/**
	 * Encode a GitHub Actions workflow-command data segment (the message after
	 * `::`). Percent must be escaped first, then carriage returns dropped and
	 * line feeds collapsed to %0A so the annotation stays one line.
	 */
	private string function $encodeAnnotationData(required string value) {
		var encoded = replace(arguments.value, "%", "%25", "all");
		encoded = replace(encoded, chr(13), "", "all");
		encoded = replace(encoded, chr(10), "%0A", "all");
		return encoded;
	}

	/**
	 * Encode a GitHub Actions workflow-command property value (e.g. `title=`).
	 * Properties additionally escape `:` and `,` so they don't terminate the
	 * property list.
	 */
	private string function $encodeAnnotationProperty(required string value) {
		var encoded = $encodeAnnotationData(arguments.value);
		encoded = replace(encoded, ":", "%3A", "all");
		encoded = replace(encoded, ",", "%2C", "all");
		return encoded;
	}

	private void function displaySuite(required struct suite, string indent = "") {
		out("#indent##suite.name ?: 'Suite'#", "bold");
		if (structKeyExists(suite, "specStats") && isArray(suite.specStats)) {
			for (var spec in suite.specStats) {
				var status = spec.status ?: "unknown";
				switch (status) {
					case "Passed":
						out("#indent#  [PASS] #spec.name#", "green");
						break;
					case "Failed":
						out("#indent#  [FAIL] #spec.name#", "red");
						if (structKeyExists(spec, "failMessage") && len(spec.failMessage)) {
							out("#indent#         #spec.failMessage#", "yellow");
						}
						break;
					case "Error":
						out("#indent#  [ERR]  #spec.name#", "red");
						if (structKeyExists(spec, "error") && isStruct(spec.error) && structKeyExists(spec.error, "message")) {
							out("#indent#         #spec.error.message#", "yellow");
						}
						break;
					default:
						out("#indent#  [#uCase(status)#] #spec.name#");
				}
			}
		}
		// Nested suites
		if (structKeyExists(suite, "suiteStats") && isArray(suite.suiteStats)) {
			for (var child in suite.suiteStats) {
				displaySuite(child, indent & "  ");
			}
		}
	}

	private void function displayFailures(required array suites) {
		for (var suite in arguments.suites) {
			if (structKeyExists(suite, "specStats") && isArray(suite.specStats)) {
				for (var spec in suite.specStats) {
					var status = spec.status ?: "";
					if (status == "Failed" || status == "Error") {
						out("  FAIL: #spec.name ?: 'unknown'#", "red");
						if (structKeyExists(spec, "failMessage") && len(spec.failMessage)) {
							out("    #spec.failMessage#", "yellow");
						}
						if (structKeyExists(spec, "failOrigin") && isStruct(spec.failOrigin) && structKeyExists(spec.failOrigin, "template")) {
							out("    at #spec.failOrigin.template#:#spec.failOrigin.line ?: '?'#", "yellow");
						}
					}
				}
			}
			// Recurse into nested suites
			if (structKeyExists(suite, "suiteStats") && isArray(suite.suiteStats)) {
				displayFailures(suite.suiteStats);
			}
		}
	}


	// ── New App Scaffolding ──────────────────────────

	private string function scaffoldNewApp(required string appName, struct options = {}) {
		// variables.cwd is already forward-slash-normalized by init(); the
		// concat below stays clean on Windows. $safeDirExists is a final
		// safety net against any cwd that bypasses normalization.
		var targetDir = variables.cwd & "/" & appName;

		if ($safeDirExists(targetDir)) {
			out("Directory already exists: #appName#", "red");
			// Throw so LuCLI exits non-zero instead of silently succeeding and
			// fooling automation (GH #2214). Done before any files are written.
			throw(
				type="Wheels.TargetDirectoryExists",
				message="wheels new #appName#: target directory already exists at #targetDir#"
			);
		}

		// `wheels generate app <name> --dry-run`: report the project folder that
		// would be created and write nothing (no files, no .env, no database).
		if (request.$wheelsGenerateDryRun ?: false) {
			arrayAppend(request.$wheelsDryRunPaths, targetDir & "/");
			out("Would create a new Wheels application in #appName#/", "cyan");
			return "";
		}

		// Merge defaults for any missing options
		var opts = {
			port: structKeyExists(options, "port") && options.port > 0 ? options.port : $defaultNewPort(targetDir),
			datasource: structKeyExists(options, "datasource") ? options.datasource : lCase(appName),
			reloadPassword: structKeyExists(options, "reloadPassword") ? options.reloadPassword : generateRandomPassword(),
			luceeAdminPassword: generateRandomPassword(),
			setupH2: structKeyExists(options, "setupH2") ? options.setupH2 : false,
			noSQLite: structKeyExists(options, "noSQLite") ? options.noSQLite : false,
			openBrowser: structKeyExists(options, "openBrowser") ? options.openBrowser : true,
			agents: structKeyExists(options, "agents") ? options.agents : true
		};

		// Resolve the Wheels framework source BEFORE creating any files. A
		// scaffolded app requires vendor/wheels/ to boot, and failing after
		// emitting "create" lines left automation confused (GH #2211). On
		// failure this prints a diagnostic and throws, so the caller sees a
		// non-zero exit code instead of a silent success.
		var wheelsSource = resolveFrameworkSourceOrFail(appName);

		// Open a printCreated() dedup session for the duration of this
		// scaffold. See issue #2311 — the duplicate
		// "create blog/Application.cfc" line was a side-effect of the
		// copyTemplateDir() recursion bug fixed in #2342, but the guard
		// stays here so any future code path that double-emits the same
		// path in one `wheels new` run surfaces as a verbose() diagnostic
		// instead of a confusing user-visible duplicate. Cleanup runs in
		// the finally below so generator commands later in the same
		// process (MCP server, REPL) emit unconditionally.
		variables.$createdPathTracker = {};

		try {

		out("Creating new Wheels application: #appName#...", "cyan");
		out("");

		// Locate the project template directory
		var templateDir = variables.moduleRoot & "templates/app";
		if (!directoryExists(templateDir)) {
			out("Project template not found at: #templateDir#", "red");
			// Indicates a broken install (distribution zip missing templates/app/).
			// Throw so LuCLI exits non-zero — otherwise the partial scaffold from
			// an earlier step would look successful to automation (GH #2214).
			throw(
				type="Wheels.TemplateNotFound",
				message="wheels new #appName#: project template directory not found at #templateDir#"
			);
		}

		var context = $newTemplateContext(appName, opts, targetDir);

		// Copy template directory tree to target, processing placeholders.
		// `rootTargetDir` is passed so recursive calls can compute paths
		// relative to the project root, not the current recursion level —
		// otherwise deeply-nested files print as e.g. `<app>/Model.cfc`
		// instead of `<app>/app/models/Model.cfc`. See issue #2328.
		copyTemplateDir(templateDir, targetDir, appName, context, targetDir);

		// Copy the framework into vendor/wheels/ (source was resolved above).
		copyFrameworkToVendor(wheelsSource, targetDir, appName);

		// Set up embedded database: H2 if explicitly requested, SQLite by default
		if (opts.setupH2) {
			configureH2Database(targetDir, appName, opts.datasource);
		} else if (!opts.noSQLite) {
			configureSQLiteDatabase(targetDir, appName, opts.datasource);
		}

		// Create the default Main controller and index view (not in template
		// because they are app-specific starter content, not framework structure)
		ensureDirectory(targetDir & "/app/views/main");
		var nl = chr(10);
		var tab = chr(9);
		fileWrite(
			targetDir & "/app/controllers/Main.cfc",
			'component extends="Controller" {' & nl & nl & tab & 'function index() {' & nl & tab & tab & '// Default action' & nl & tab & '}' & nl & nl & '}'& nl
		);
		printCreated(appName & "/app/controllers/Main.cfc");

		// app/views/main/index.cfm is NOT written here — it ships as a real
		// template file (cli/lucli/templates/app/app/views/main/index.cfm) and is
		// copied above with {{appName}} substituted. Keeping the starter page as
		// a reviewable file rather than an inline string means an edit to it
		// cannot live only in a working tree and vanish without a trace.

		// The AI-assistant configs `wheels setup agents` writes, so the new app's
		// assistant finds the Wheels MCP server without a second command.
		var agentsWarning = opts.agents ? $writeNewAppAgentConfigs(targetDir, appName) : "";

		out("");
		out("Application created!", "green");
		out("");
		out("Configuration:", "bold");
		out("  Port:            #opts.port# (shutdown #context.shutdownPort#)");
		out("  Datasource:      #opts.datasource#");
		out("  Reload password:      #opts.reloadPassword#");
		out("  Lucee admin password: (see .env — WHEELS_LUCEE_ADMIN_PASSWORD)");
		if (opts.setupH2) {
			out("  Database:        H2 embedded (db/h2/)", "green");
		} else if (!opts.noSQLite) {
			out("  Database:        SQLite (db/development.sqlite)", "green");
		}
		if (opts.agents && !len(agentsWarning)) {
			out("  AI assistants:   .mcp.json and .opencode.json (skip with --no-agents)");
		}
		if (len(agentsWarning)) {
			out("  " & agentsWarning, "yellow");
		}
		out("");
		out("Next steps:", "bold");
		out("  cd #appName#");
		out("  wheels start");

		// Non-blocking update check. Prints a small hint AFTER the success
		// block if a newer wheels release is available. All errors swallow
		// silently — the user should never be blocked or confused by a
		// failed/slow network check. See services/UpdateChecker.cfc for the
		// channel-aware logic + 24h cache. Wrapped in try/catch as a final
		// belt for any failure mode the service itself doesn't already
		// internalize (e.g., the createObject call throwing). Skipped
		// entirely in offline mode (--offline / WHEELS_OFFLINE=1).
		try {
			if (!$isOffline()) {
				var checker = new services.UpdateChecker();
				var updateResult = checker.check(currentVersion=super.version());
				if (updateResult.hasUpdate) {
					out("");
					out("A newer wheels (#updateResult.channel#) is available: #updateResult.latest# (you have #updateResult.current#)", "yellow");
					out("  Upgrade: #updateResult.upgradeCommand#", "yellow");
				}
			}
		} catch (any e) {
			// Silently swallow — never let an update check delay or break
			// `wheels new`. Log via verbose() so devs can see it with -v.
			try { verbose("Update check failed: " & e.message); } catch (any ignore) {}
		}

		return "";

		} finally {
			// Always close the dedup session so subsequent commands in the
			// same process (long-lived MCP / REPL contexts) emit normally.
			structDelete(variables, "$createdPathTracker");
		}
	}

	/**
	 * Configure H2 embedded database by creating the db directory
	 * and injecting datasource configuration into config/app.cfm.
	 */
	private void function configureH2Database(
		required string targetDir,
		required string appName,
		required string datasourceName
	) {
		var nl = chr(10);
		var tab = chr(9);

		// Create db/h2 directory for H2 data files
		var dbDir = targetDir & "/db/h2";
		ensureDirectory(dbDir);
		printCreated(appName & "/db/h2/");

		// Build H2 datasource configuration for config/app.cfm
		var h2Config = "";
		h2Config &= tab & "// H2 embedded database (configured by wheels new --setup-h2)" & nl;
		h2Config &= tab & 'this.datasources["#datasourceName#"] = {' & nl;
		h2Config &= tab & tab & 'class: "org.h2.Driver",' & nl;
		h2Config &= tab & tab & 'connectionString: "jdbc:h2:file:" & this.wheels.projectRoot & "db/h2/#datasourceName#;MODE=MySQL",' & nl;
		h2Config &= tab & tab & 'username: "sa"' & nl;
		h2Config &= tab & "};";

		// Also add a test database datasource
		h2Config &= nl & tab & 'this.datasources["wheelstestdb"] = {' & nl;
		h2Config &= tab & tab & 'class: "org.h2.Driver",' & nl;
		h2Config &= tab & tab & 'connectionString: "jdbc:h2:file:" & this.wheels.projectRoot & "db/h2/wheelstestdb;MODE=MySQL",' & nl;
		h2Config &= tab & tab & 'username: "sa"' & nl;
		h2Config &= tab & "};";

		// Inject into config/app.cfm at the CLI-Appends-Here marker
		var appCfmPath = targetDir & "/config/app.cfm";
		if (fileExists(appCfmPath)) {
			var content = fileRead(appCfmPath);
			var marker = tab & "// CLI-Appends-Here";
			if (find(marker, content)) {
				content = replace(content, marker, h2Config & nl & nl & marker, "one");
				fileWrite(appCfmPath, content);
				out("  config  #appName#/config/app.cfm (H2 datasource)", "green");
			}
		}
	}

	/**
	 * Configure SQLite as the zero-config default database by creating the db
	 * directory and injecting datasource configuration into config/app.cfm.
	 * The SQLite JDBC driver is loaded from the standard Lucee classpath
	 * (shipped with the Wheels distribution) rather than via OSGi bundle
	 * resolution, which is currently unreliable on Lucee 7's BundleProvider.
	 */
	private void function configureSQLiteDatabase(
		required string targetDir,
		required string appName,
		required string datasourceName
	) {
		var nl = chr(10);
		var tab = chr(9);

		// Create db directory and empty SQLite files. The template copy already
		// emitted "create <app>/db/" if the template ships an empty db/ dir,
		// so only log creation here when this function actually had to make
		// the directory — avoids the duplicate "create" line. See issue #2328.
		var dbDir = targetDir & "/db";
		var dbDirAlreadyExisted = directoryExists(dbDir);
		ensureDirectory(dbDir);
		fileWrite(dbDir & "/development.sqlite", "");
		fileWrite(dbDir & "/test.sqlite", "");
		if (!dbDirAlreadyExisted) {
			printCreated(appName & "/db/");
		}
		printCreated(appName & "/db/development.sqlite");
		printCreated(appName & "/db/test.sqlite");

		// Build SQLite datasource configuration for config/app.cfm
		var sqliteConfig = "";
		sqliteConfig &= tab & "// SQLite zero-config database (configured by wheels new)" & nl;
		sqliteConfig &= tab & 'this.datasources["#datasourceName#"] = {' & nl;
		sqliteConfig &= tab & tab & 'class: "org.sqlite.JDBC",' & nl;
		sqliteConfig &= tab & tab & 'connectionString: "jdbc:sqlite:" & this.wheels.projectRoot & "db/development.sqlite"' & nl;
		sqliteConfig &= tab & "};";

		// Also add a test database datasource
		sqliteConfig &= nl & tab & 'this.datasources["#datasourceName#_test"] = {' & nl;
		sqliteConfig &= tab & tab & 'class: "org.sqlite.JDBC",' & nl;
		sqliteConfig &= tab & tab & 'connectionString: "jdbc:sqlite:" & this.wheels.projectRoot & "db/test.sqlite"' & nl;
		sqliteConfig &= tab & "};";

		// Inject into config/app.cfm at the CLI-Appends-Here marker
		var appCfmPath = targetDir & "/config/app.cfm";
		if (fileExists(appCfmPath)) {
			var content = fileRead(appCfmPath);
			var marker = tab & "// CLI-Appends-Here";
			if (find(marker, content)) {
				content = replace(content, marker, sqliteConfig & nl & nl & marker, "one");
				fileWrite(appCfmPath, content);
				out("  config  #appName#/config/app.cfm (SQLite datasource)", "green");
			}
		}
	}

	private string function buildSQLiteDatasourcesBlock(required string datasourceName) {
		var nl = chr(10);
		var pad = "      ";
		var inner = "        ";
		var block = "{" & nl;
		block &= pad & '"#datasourceName#": {' & nl;
		block &= inner & '"class": "org.sqlite.JDBC",' & nl;
		block &= inner & '"database": "#datasourceName#",' & nl;
		block &= inner & '"dbdriver": "Other",' & nl;
		block &= inner & '"dsn": "jdbc:sqlite:##project:path##/db/development.sqlite",' & nl;
		block &= inner & '"host": "",' & nl;
		block &= inner & '"password": "",' & nl;
		block &= inner & '"username": ""' & nl;
		block &= pad & "}," & nl;
		block &= pad & '"#datasourceName#_test": {' & nl;
		block &= inner & '"class": "org.sqlite.JDBC",' & nl;
		block &= inner & '"database": "#datasourceName#_test",' & nl;
		block &= inner & '"dbdriver": "Other",' & nl;
		block &= inner & '"dsn": "jdbc:sqlite:##project:path##/db/test.sqlite",' & nl;
		block &= inner & '"host": "",' & nl;
		block &= inner & '"password": "",' & nl;
		block &= inner & '"username": ""' & nl;
		block &= pad & "}" & nl;
		block &= "    }";
		return block;
	}

	/**
	 * Resolve the Wheels framework source or fail fast. Prints a diagnostic
	 * listing every path tried plus a WHEELS_FRAMEWORK_PATH hint, then throws
	 * so LuCLI surfaces a non-zero exit code. Returns the resolved path on
	 * success. Called before any files are created so the caller sees a clean
	 * failure rather than a partial scaffold followed by cleanup (GH #2211).
	 */
	private string function resolveFrameworkSourceOrFail(required string appName) {
		var wheelsSource = resolveFrameworkSource();
		if (len(wheelsSource)) {
			return wheelsSource;
		}

		out("", "red");
		out("Error: Could not locate the Wheels framework source.", "red");
		out("");
		out("A scaffolded app requires vendor/wheels/ to boot. Tried:", "yellow");
		for (var candidate in variables.frameworkSearchPaths ?: []) {
			out("  - #candidate#");
		}
		out("");
		out("If you installed via Homebrew or Chocolatey, the framework source", "yellow");
		out("must be bundled alongside the CLI. If it isn't on disk, the package", "yellow");
		out("is incomplete — please report at https://github.com/wheels-dev/wheels/issues.", "yellow");
		out("");
		out("To fix, any one of these works:", "bold");
		out("  1. Set WHEELS_FRAMEWORK_PATH to point at a vendor/wheels/ directory:");
		out("       WHEELS_FRAMEWORK_PATH=/path/to/vendor/wheels wheels new #appName#");
		out("  2. Run `wheels new` from inside a directory that contains vendor/wheels/");
		out("     (e.g. an existing Wheels project, or a checkout of the wheels repo).");
		out("  3. Download the framework source manually and point at it:");
		out("       ## Pick the wheels-core-<version>.zip for the latest release at:");
		out("       ##   https://github.com/wheels-dev/wheels/releases");
		out("       unzip wheels-core-<version>.zip -d ~/.wheels/modules/wheels/vendor/");
		out("       wheels new #appName#");
		out("");
		out("See: " & new services.GuidesLink().link("start-here/installing/"));

		throw(
			type="Wheels.FrameworkNotFound",
			message="wheels new #appName#: Wheels framework source not found (see output above for search paths and WHEELS_FRAMEWORK_PATH hint)"
		);
	}

	/**
	 * Copy a resolved Wheels framework source into the new application's
	 * vendor/wheels/ directory. The source must already exist — callers should
	 * obtain it via resolveFrameworkSourceOrFail() before any file creation.
	 *
	 * After the raw directory copy, delegates to FrameworkInstaller to rewrite
	 * any unreplaced @build.version@ placeholder in the copied box.json when
	 * the source is a dev checkout of the wheels-dev/wheels monorepo (GH #2279).
	 */
	private void function copyFrameworkToVendor(
		required string wheelsSource,
		required string targetDir,
		required string appName
	) {
		out("Installing Wheels framework from #wheelsSource#...");
		var vendorDir = targetDir & "/vendor/wheels";
		ensureDirectory(vendorDir);
		directoryCopy(wheelsSource, vendorDir, true);
		new services.FrameworkInstaller().rewriteVersionPlaceholder(
			wheelsSource = wheelsSource,
			vendorDir = vendorDir,
			cliVersion = super.version()
		);
		printCreated(appName & "/vendor/wheels/");
	}

	// ─────────────────────────────────────────────────
	//  Datasource bundle staging — fresh-VM F8 fix
	// ─────────────────────────────────────────────────

	/**
	 * Stage the SQLite JDBC driver into the two locations Lucee 7 reads from,
	 * so a fresh `wheels new` SQLite-by-default app can boot, migrate, and
	 * query without manual JAR drops. Idempotent and best-effort.
	 *
	 *   - `<express-root>/lib/ext/` — Tomcat parent classpath. Satisfies
	 *     `Class.forName("org.sqlite.JDBC")` for any caller that uses raw
	 *     JDBC.
	 *
	 *   - `<server-root>/<server-name>/lucee-server/bundles/` — Lucee's OSGi
	 *     bundle store. Required for Lucee's datasource resolver (the path
	 *     that `cfquery` and the Wheels migrator go through). Without this,
	 *     `lib/ext/` alone is not enough — Lucee's bundle loader does not
	 *     fall back to the Tomcat parent classloader for datasource driver
	 *     resolution. See onboarding finding F2.
	 *
	 * The bundled JAR at `cli/lucli/resources/extensions/sqlite/` is the
	 * upstream xerial sqlite-jdbc with a relaxed `Require-Capability` header
	 * (Felix on Java 21 fails on upstream's strict `osgi.ee;version=1.8`
	 * exact-match). See `tools/lucee-extensions/sqlite/build.sh` for the
	 * patch logic.
	 */
	private void function $ensureWheelsBundles() {
		try {
			var stager = new services.BundleStager();
			if (!stager.projectUsesSqliteDatasource(variables.projectRoot)) return;

			var bundleSrc = variables.moduleRoot & "resources/extensions/sqlite/org.xerial.sqlite-jdbc-3.49.1.0.jar";
			if (!fileExists(bundleSrc)) {
				// Dev checkout without the bundle baked in. Skip silently —
				// release tarballs always include it.
				return;
			}

			var lucliHome = $resolveLucliHome();
			if (!len(lucliHome)) return;

			// Two staging targets, both required:
			//
			//   1. lib/ext/ on every Lucee Express install — Tomcat classpath,
			//      where Class.forName("org.sqlite.JDBC") resolves. Mirrors the
			//      brew/chocolatey wrapper's drop strategy.
			//
			//   2. bundles/ on every per-server Lucee context — Lucee 7's
			//      datasource resolver consults its OSGi bundle loader (NOT
			//      the parent Tomcat classloader) when instantiating drivers
			//      for `cfquery`. lib/ext/ alone is not enough: the very first
			//      query against a SQLite datasource fails because Lucee's
			//      bundle resolver can't find the driver, even though
			//      `Class.forName` would. See onboarding finding F2.
			//
			// Both paths are idempotent. Pre-stage runs before LuCLI extracts
			// Express on the very first VM run (so dirs may not exist yet);
			// post-stage runs after, when both dirs are guaranteed to exist.
			stager.stageIntoLibExt(
				bundleSrc = bundleSrc,
				expressRoot = lucliHome & "/express",
				jarFileName = "sqlite-jdbc-3.49.1.0.jar"
			);
			stager.stageIntoServerBundles(
				bundleSrc = bundleSrc,
				serversRoot = lucliHome & "/servers",
				jarFileName = "org.xerial.sqlite-jdbc-3.49.1.0.jar"
			);
		} catch (any e) {
			// Stay out of the way — let LuCLI's server start surface the real
			// error if the bundle was actually needed and we couldn't stage.
		}
	}

	/**
	 * Drop the working rewrite.config template into the project root if the
	 * project doesn't already ship one. Delegates to RewriteConfigInstaller
	 * so the behavior can be unit-tested in isolation.
	 *
	 * Background: LuCLI's bundled-default rewrite.config 404s static assets
	 * for 3.x-conventional directory names like `/miscellaneous/`,
	 * `/javascripts/`, `/stylesheets/`, `/files/`. `wheels new` already
	 * drops the working template; this closes the 3.x → 4.0 upgrade-path
	 * gap. See GH #2626.
	 *
	 * Idempotent and best-effort: a project rewrite.config already in place
	 * is left untouched, and any IO failure is swallowed silently so a
	 * permissions hiccup doesn't block `wheels start`.
	 */
	private void function $ensureProjectRewriteConfig() {
		try {
			var installer = new services.RewriteConfigInstaller();
			var template = variables.moduleRoot & "templates/app/rewrite.config";
			installer.install(
				projectRoot = variables.projectRoot,
				sourceTemplate = template
			);
		} catch (any e) {
			// Don't block `wheels start` on a rewrite.config provisioning
			// hiccup — the user can always drop their own override later.
		}
	}

	/**
	 * True when the given directory has the structural fingerprint of a
	 * Wheels project — currently presence of `config/settings.cfm`, the file
	 * `wheels new` always writes and that no other tool creates. Used by
	 * `start()` and `stop()` to refuse silent fallthrough to LuCLI's `server`
	 * subcommands, which would otherwise register a phantom server context
	 * named after the cwd basename. See onboarding finding F6.
	 *
	 * `box.json` alone is not enough — too many non-Wheels CommandBox
	 * projects ship one — and `Application.cfc` is not enough either since
	 * any CFML codebase has one.
	 */
	private boolean function $isWheelsProjectDir(required string path) {
		if (!len(arguments.path)) return false;
		return fileExists(arguments.path & "/config/settings.cfm");
	}

	/**
	 * Refuse a project-scoped command outside a Wheels project: print the same
	 * guidance `wheels start` gives, then throw so the command exits non-zero.
	 * The tip is repeated in the message because an MCP client sees only the
	 * error, not the out() lines (#3863).
	 */
	private void function $requireWheelsProject(required string command) {
		if ($isWheelsProjectDir(variables.projectRoot)) return;
		out("This directory does not look like a Wheels project.", "yellow");
		out("  Expected: config/settings.cfm under the current directory.", "yellow");
		out("");
		out("Tip: cd into your project directory, or run `wheels new <appname>`", "cyan");
		out("     to scaffold one.", "cyan");
		throw(type = "Wheels.NotAWheelsProject", message = "#arguments.command#: this directory is not a Wheels project (no config/settings.cfm). cd into your project directory, or run `wheels new <appname>` to scaffold one.");
	}

	/**
	 * Read the HTTP port pinned in the project's lucee.json, or 0 if there is no
	 * lucee.json, no "port" key, or the file can't be parsed. LuCLI writes this
	 * file on first start and honours its port on subsequent starts, so it is the
	 * deterministic port to pre-check for a collision before delegating.
	 */
	private numeric function $readPinnedPort(required string projectRoot) {
		return $readPinnedPorts(arguments.projectRoot).port;
	}

	/**
	 * Both ports pinned in the project's lucee.json. Each is 0 when absent, so
	 * callers can tell "not configured" from a real value.
	 */
	private struct function $readPinnedPorts(required string projectRoot) {
		var ports = {port: 0, shutdownPort: 0};
		var configFile = arguments.projectRoot & "/lucee.json";
		if (!fileExists(configFile)) return ports;
		try {
			var config = deserializeJSON(fileRead(configFile));
			if (isStruct(config)) {
				if (structKeyExists(config, "port") && isNumeric(config.port)) {
					ports.port = config.port;
				}
				if (structKeyExists(config, "shutdownPort") && isNumeric(config.shutdownPort)) {
					ports.shutdownPort = config.shutdownPort;
				}
			}
		} catch (any e) {
			// Malformed lucee.json — let LuCLI surface its own parse error.
		}
		return ports;
	}

	/**
	 * First free TCP port at or above `from`. Used to place a project's shutdown
	 * port next to its requested HTTP port without colliding with another
	 * project's server. Bounded so a pathological environment cannot spin
	 * forever; falls back to `from` and lets LuCLI report the conflict itself.
	 *
	 * `avoid` is a struct keyed by port number: ports to skip even when nothing
	 * listens on them right now, such as another project's lucee.json pins.
	 */
	private numeric function $nextFreePort(required numeric from, struct avoid = {}) {
		var probe = getService("portProbe");
		for (var candidate = arguments.from; candidate < arguments.from + 100; candidate++) {
			if (!structKeyExists(arguments.avoid, candidate) && !probe.portInUse(candidate)) {
				return candidate;
			}
		}
		return arguments.from;
	}

	/**
	 * Ports pinned in other projects' lucee.json files, keyed by port, each
	 * naming the project that pins it. A pin is a port that project will start
	 * on, so it collides even while that project is stopped, which a listener
	 * probe can't see. Projects come from the LuCLI server registry (every
	 * project started on this machine) and from the folders next to
	 * `targetDir` (siblings created but never started). `targetDir` itself is
	 * skipped.
	 */
	private struct function $otherProjectPins(required string targetDir) {
		var pins = {};
		for (var root in $otherProjectRoots(arguments.targetDir)) {
			var ported = $readPinnedPorts(root);
			for (var key in ["port", "shutdownPort"]) {
				if (ported[key] > 0 && !structKeyExists(pins, ported[key])) {
					pins[ported[key]] = root;
				}
			}
		}
		return pins;
	}

	/**
	 * Project roots for $otherProjectPins(): each registered server's
	 * `.project-path`, then each sibling folder of `targetDir` that has a
	 * lucee.json. Unique, without `targetDir`.
	 */
	private array function $otherProjectRoots(required string targetDir) {
		var self = $canonicalDir(arguments.targetDir);
		var seen = {};
		var roots = [];
		var candidates = [];
		var serversDir = $resolveLucliHome() & "/servers";
		if (directoryExists(serversDir)) {
			for (var reg in directoryList(serversDir, false, "path")) {
				if (fileExists(reg & "/.project-path")) {
					arrayAppend(candidates, trim(fileRead(reg & "/.project-path")));
				}
			}
		}
		var parent = getDirectoryFromPath(reReplace(arguments.targetDir, "[\\/]+$", ""));
		if (directoryExists(parent)) {
			for (var sibling in directoryList(parent, false, "path")) {
				arrayAppend(candidates, sibling);
			}
		}
		for (var candidate in candidates) {
			var dir = $canonicalDir(candidate);
			if (len(dir) && dir != self && !structKeyExists(seen, dir) && fileExists(dir & "/lucee.json")) {
				seen[dir] = true;
				arrayAppend(roots, dir);
			}
		}
		return roots;
	}

	/**
	 * Canonical form of a directory path (symlinks resolved, no trailing
	 * separator), or the path unchanged when it can't be resolved.
	 */
	private string function $canonicalDir(required string path) {
		try {
			return createObject("java", "java.io.File").init(arguments.path).getCanonicalPath();
		} catch (any e) {
			return arguments.path;
		}
	}

	/**
	 * HTTP port for a `wheels new` app created without --port: 8080, or the
	 * first port above it that nothing listens on and no other project pins
	 * in its lucee.json. Every app used to get 8080, so the second app on a
	 * machine always collided with the first.
	 */
	private numeric function $defaultNewPort(required string targetDir) {
		var pins = $otherProjectPins(arguments.targetDir);
		var port = $nextFreePort(8080, pins);
		if (port != 8080) {
			out("Port 8080 is #structKeyExists(pins, 8080) ? 'pinned by ' & pins[8080] : 'in use'#; this app gets port #port#.", "yellow");
		}
		return port;
	}

	/**
	 * Placeholder values for the `wheels new` project template.
	 *
	 * The shutdown port is the first free port above the HTTP port rather than
	 * a blind port + 1: sibling apps are usually created with adjacent --port
	 * values, so port + 1 is often another running app's port. `wheels start`
	 * still moves a pinned shutdown port that is taken later
	 * ($resolveStartPorts), but the pin `wheels new` writes should be free when
	 * it is written. Ports that other projects pin in their lucee.json are
	 * skipped too ($otherProjectPins), since those projects start on them
	 * even when nothing listens there yet.
	 */
	private struct function $newTemplateContext(required string appName, required struct opts, string targetDir = "") {
		var pins = len(arguments.targetDir) ? $otherProjectPins(arguments.targetDir) : {};
		if (structKeyExists(pins, arguments.opts.port)) {
			out("Port #arguments.opts.port# is also pinned by #pins[arguments.opts.port]# (its lucee.json); the two apps can't run at the same time. Pass a different --port to avoid that.", "yellow");
		}
		var shutdownPort = $nextFreePort(arguments.opts.port + 1, pins);
		if (shutdownPort != arguments.opts.port + 1) {
			var why = structKeyExists(pins, arguments.opts.port + 1) ? "pinned by " & pins[arguments.opts.port + 1] : "in use";
			out("Shutdown port #arguments.opts.port + 1# is #why#; using #shutdownPort#.", "yellow");
		}
		// datasourcesBlock: SQLite pair by default; "{}" when --no-sqlite (#2621) or --setup-h2.
		// With --setup-h2 the H2 datasources are written into config/app.cfm (configureH2Database), so
		// lucee.json must not also carry the SQLite pair — otherwise the app keeps stale SQLite
		// datasource entries alongside its H2 ones (#4413).
		var noLuceeDatasources = arguments.opts.noSQLite
			|| (structKeyExists(arguments.opts, "setupH2") && arguments.opts.setupH2);
		return {
			"appName": arguments.appName,
			"datasourceName": arguments.opts.datasource,
			"reloadPassword": arguments.opts.reloadPassword,
			"luceeAdminPassword": arguments.opts.luceeAdminPassword,
			"port": arguments.opts.port,
			"shutdownPort": shutdownPort,
			"openBrowser": arguments.opts.openBrowser ? "true" : "false",
			"datasourcesBlock": noLuceeDatasources ? "{}" : buildSQLiteDatasourcesBlock(arguments.opts.datasource)
		};
	}

	/**
	 * The flags `wheels start` handles itself, out of its argv: `--force`, `--engine`, `--port`
	 * (also `-p N` / `-p=N`, which LuCLI would otherwise take without moving the shutdown port off
	 * it, #4411) and `--dry-run` (noted, and still passed on). Everything else is passed on to
	 * LuCLI's `server start` in `passThrough`.
	 */
	private struct function $parseStartArgs(required array args) {
		var rv = {force = false, engine = "lucee", enginePort = 0, dryRun = false, passThrough = []};
		for (var i = 1; i <= arrayLen(arguments.args); i++) {
			var a = arguments.args[i];
			if (a == "--force") {
				rv.force = true;
			} else if (a == "--engine") {
				rv.engine = lCase($startFlagValue(arguments.args, i, "engine"));
				i++;
			} else if (left(a, 9) == "--engine=") {
				rv.engine = lCase(mid(a, 10, len(a) - 9));
			} else if (a == "--port" || a == "-p") {
				rv.enginePort = val($startFlagValue(arguments.args, i, "port"));
				i++;
			} else if (left(a, 7) == "--port=" || left(a, 4) == "--p=") {
				rv.enginePort = val(listRest(a, "="));
			} else {
				if (a == "--dry-run") {
					rv.dryRun = true;
				}
				arrayAppend(rv.passThrough, a);
			}
		}
		return rv;
	}

	/**
	 * The argv for LuCLI's `server start`: "start" and the flags `wheels start` passed on, plus the
	 * environment LuCLI took from its root `--env` / `-e` option, which never reaches the module's
	 * own arguments (#4412). An explicit `--env` / `--environment` that did reach them wins.
	 */
	private array function $startCommandArgs(required array passThrough) {
		var rv = ["start"];
		rv.append(arguments.passThrough, true);
		var env = $lucliRootEnvironment();
		if (len(env) && !$hasEnvironmentFlag(arguments.passThrough)) {
			arrayAppend(rv, "--environment=" & env);
		}
		return rv;
	}

	/**
	 * Whether the argv already names an environment for LuCLI's `server start`.
	 */
	private boolean function $hasEnvironmentFlag(required array argv) {
		for (var a in arguments.argv) {
			if (reFind("^--(env|environment)(=|$)", a)) {
				return true;
			}
		}
		return false;
	}

	/**
	 * The environment LuCLI took from its root `--env` / `-e` option (or LUCLI_ENV), or "" when
	 * there is none. LuCLI records LUCLI_ENV in LuCLI.getCurrentEnvironment(), but on the route
	 * that runs a module under its binary name it parses `--env` / `-e` without recording them, so
	 * those are read back from this process's own command line.
	 */
	private string function $lucliRootEnvironment() {
		try {
			var env = createObject("java", "org.lucee.lucli.LuCLI").getCurrentEnvironment();
			if (!isNull(env) && len(trim(env))) {
				return trim(env);
			}
		} catch (any e) {
			// An older LuCLI without getCurrentEnvironment(): fall back to the command line.
		}
		try {
			var processArgs = createObject("java", "java.lang.ProcessHandle").current().info().arguments();
			return processArgs.isPresent() ? $environmentFromArgv(processArgs.get()) : "";
		} catch (any e) {
			return "";
		}
	}

	/**
	 * The value of a root `--env` / `-e` option in an argv (`--env=prod`, `--env prod`, `-e prod`,
	 * `-e=prod`), or "". Public ONLY so StartSideEffectsSpec can unit-test it; hidden from MCP by the
	 * $-prefix sweep in mcpHiddenTools().
	 */
	public string function $environmentFromArgv(required any argv) {
		var n = arrayLen(arguments.argv);
		for (var i = 1; i <= n; i++) {
			var a = toString(arguments.argv[i]);
			if (reFind("^(--env|-e)=.+", a)) {
				return listRest(a, "=");
			}
			if ((a == "--env" || a == "-e") && i < n) {
				return toString(arguments.argv[i + 1]);
			}
		}
		return "";
	}

	/**
	 * Decide the HTTP and shutdown ports for a Lucee start, and persist the
	 * shutdown port when it has to move.
	 *
	 * Two projects whose defaults overlap clash on the SHUTDOWN port, and LuCLI
	 * reports that as "port conflicts detected:" followed by an empty list — an
	 * error that names nothing. So the shutdown port is always moved to a free
	 * one rather than left to collide, whether it came from --port or from
	 * lucee.json.
	 *
	 * The HTTP port is deliberately NOT moved on its own: users expect the port
	 * they configured, and silently relocating it would be worse than the
	 * warning `start()` emits when it is taken. `--port` used to be parsed and
	 * then dropped for Lucee projects — only the RustCFML branch consumed it —
	 * so `wheels start --port=8090` silently booted on the lucee.json port.
	 *
	 * Extracted from start() rather than inlined: the branching here pushed that
	 * function past the repository's complexity gate of 30.
	 */
	private void function $resolveStartPorts(required numeric enginePort) {
		var pinned = $readPinnedPorts(variables.projectRoot);
		var startupPort = arguments.enginePort > 0 ? arguments.enginePort : pinned.port;
		var shutdownPort = 0;
		var movedShutdown = false;

		if (arguments.enginePort > 0) {
			shutdownPort = $nextFreePort(arguments.enginePort + 1);
		} else if (pinned.shutdownPort > 0 && getService("portProbe").portInUse(pinned.shutdownPort)) {
			// Default path: keep the configured shutdown port only while it is
			// actually free.
			shutdownPort = $nextFreePort(pinned.shutdownPort + 1);
			movedShutdown = true;
		}

		if (shutdownPort > 0 && (arguments.enginePort > 0 || movedShutdown)) {
			if (movedShutdown) {
				out("Shutdown port " & pinned.shutdownPort & " is in use; using " & shutdownPort & ".", "yellow");
			}
			$writePinnedPorts(variables.projectRoot, startupPort, shutdownPort);
		}
		if (arguments.enginePort > 0) {
			out("Using port " & arguments.enginePort & " (shutdown " & shutdownPort & ").", "cyan");
		}
	}

	/**
	 * Stop `wheels start` when the HTTP port pinned in lucee.json is taken.
	 *
	 * Starting anyway either failed inside LuCLI, whose message names its
	 * standalone binary ("Use: lucli server stop <name>", not on a Wheels
	 * install's PATH), or, on a LuCLI with the IPv4-blind check, booted on top
	 * of the other listener. This names the Wheels server that holds the port
	 * when the registry knows it, says how to stop it, and suggests a free
	 * port. Throws Wheels.PortInUse.
	 */
	private void function $refuseTakenHttpPort(required numeric port) {
		var holder = getService("serverRegistry").registrationOnPort(arguments.port);
		var freePort = $nextFreePort(arguments.port + 1, $otherProjectPins(variables.projectRoot));
		var heldBy = len(holder.name) ? "the Wheels server '#holder.name#'" : "another process";
		out("");
		out("Port #arguments.port# (configured in lucee.json) is in use by #heldBy#.", "red");
		if (len(holder.projectPath)) {
			out("Stop it:   cd #holder.projectPath# && wheels stop", "yellow");
		} else if (!len(holder.name)) {
			out("Stop that process, or use another port.", "yellow");
		}
		out("Or start this app on a free port:   wheels start --port=#freePort#", "yellow");
		throw(
			type = "Wheels.PortInUse",
			message = "wheels start: port #arguments.port# is in use by #heldBy#. Stop it, or run: wheels start --port=#freePort#"
		);
	}

	/**
	 * Persist the HTTP and shutdown ports into the project's lucee.json, which
	 * is where LuCLI reads them from.
	 *
	 * Targeted substitution rather than a serializeJSON round-trip: rewriting
	 * the whole file would collapse `wheels new`'s 2-space formatting onto a
	 * single line and bury a two-number change in a wall of diff noise. The
	 * file is parsed first so a malformed config is left untouched for LuCLI to
	 * report. `"port"` cannot match inside `"shutdownPort"` because the pattern
	 * requires a quote before the `p`.
	 */
	private void function $writePinnedPorts(required string projectRoot, required numeric port, required numeric shutdownPort) {
		var configFile = arguments.projectRoot & "/lucee.json";
		if (!fileExists(configFile)) return;
		try {
			if (!isStruct(deserializeJSON(fileRead(configFile)))) return;
		} catch (any e) {
			return;
		}
		var raw = fileRead(configFile);
		raw = reReplace(raw, '"port"\s*:\s*\d+', '"port": ' & arguments.port, "one");
		raw = reReplace(raw, '"shutdownPort"\s*:\s*\d+', '"shutdownPort": ' & arguments.shutdownPort, "one");
		fileWrite(configFile, raw);
	}

	/**
	 * Wipe the per-server Lucee compiled-class cache so the next request
	 * recompiles every CFC from source. Called from `wheels reload` because
	 * Lucee's default `inspectTemplate=once` setting prevents source-edit
	 * detection — without a physical cache wipe, `?reload=true` only resets
	 * Wheels' application state and edits to models, controllers, and config
	 * keep returning the previously-compiled .class on subsequent requests.
	 * See onboarding finding F5.
	 *
	 * Best-effort: silently swallows per-file failures (a Lucee-locked .class
	 * mid-compile or a Windows file lock) rather than blocking the reload.
	 * The cfclasses directory itself is preserved — Lucee repopulates it on
	 * the next compile.
	 */
	private void function $purgeServerCfclasses() {
		try {
			var lucliHome = $resolveLucliHome();
			if (!len(lucliHome)) return;

			var serverName = $findServerForProject(variables.projectRoot);
			if (!len(serverName)) return;

			var cfclassesDir = lucliHome & "/servers/" & serverName & "/lucee-server/context/cfclasses";
			new services.CfclassesPurger().purge(cfclassesDir);
		} catch (any e) {
			// Don't block reload on cache-purge errors.
		}
	}

	/**
	 * Look up the registered LuCLI server entry whose `.project-path`
	 * matches the given project root. Returns the server name, or empty
	 * string if no match. Used by stop() to detect when `wheels stop`
	 * would be a no-op (not in a registered project dir) so we can offer
	 * the user a list of running servers to target instead.
	 */
	private string function $findServerForProject(required string projectRoot) {
		if (!len(arguments.projectRoot)) return "";
		var lucliHome = $resolveLucliHome();
		if (!len(lucliHome)) return "";
		var serversDir = lucliHome & "/servers";
		if (!directoryExists(serversDir)) return "";

		var canonicalCwd = arguments.projectRoot;
		try {
			canonicalCwd = createObject("java", "java.io.File")
				.init(arguments.projectRoot)
				.getCanonicalPath();
		} catch (any e) {}

		var entries = directoryList(serversDir, false, "name");
		for (var name in entries) {
			var pp = serversDir & "/" & name & "/.project-path";
			if (!fileExists(pp)) continue;
			var registered = trim(fileRead(pp));
			if (len(registered) && registered == canonicalCwd) {
				return name;
			}
		}
		return "";
	}

	/**
	 * Enumerate LuCLI server registry entries that are currently running
	 * (server.pid file present and pid is alive). Returns an array of
	 * {name, port, projectPath} structs. Used by stop()'s no-match
	 * recovery hint. Best-effort — entries we can't read cleanly are
	 * silently skipped.
	 */
	private array function $listRunningWheelsServers() {
		var result = [];
		var lucliHome = $resolveLucliHome();
		if (!len(lucliHome)) return result;
		var serversDir = lucliHome & "/servers";
		if (!directoryExists(serversDir)) return result;

		var entries = directoryList(serversDir, false, "name");
		for (var name in entries) {
			var pidFile = serversDir & "/" & name & "/server.pid";
			if (!fileExists(pidFile)) continue;
			try {
				// LuCLI writes "<pid>:<port>" into server.pid. Split off the
				// pid; ignore the rest (port may be empty / different from
				// the live socket).
				var raw = trim(fileRead(pidFile));
				var pid = listFirst(raw, ":");
				var portFromPid = listLen(raw, ":") > 1 ? listGetAt(raw, 2, ":") : "";
				if (!len(pid) || !isNumeric(pid)) continue;
				if (!$isProcessAlive(pid)) continue;
				var info = { name: name, port: portFromPid, projectPath: "?" };
				var pp = serversDir & "/" & name & "/.project-path";
				if (fileExists(pp)) info.projectPath = trim(fileRead(pp));
				if (!len(info.port)) {
					// Port wasn't in server.pid (older format) — try lucee.json.
					var luceeJson = info.projectPath & "/lucee.json";
					if (fileExists(luceeJson)) {
						try {
							var cfg = deserializeJSON(fileRead(luceeJson));
							if (isStruct(cfg) && structKeyExists(cfg, "port")) info.port = cfg.port;
						} catch (any e) {}
					}
				}
				if (!len(info.port)) info.port = "?";
				arrayAppend(result, info);
			} catch (any e) {}
		}
		return result;
	}

	/**
	 * True if the given POSIX pid is alive. Uses `kill -0` semantics via
	 * Java's ProcessHandle (Java 9+) so we don't shell out.
	 */
	private boolean function $isProcessAlive(required string pid) {
		try {
			var ProcessHandle = createObject("java", "java.lang.ProcessHandle");
			var optional = ProcessHandle.of(javaCast("long", arguments.pid));
			if (optional.isPresent()) {
				return optional.get().isAlive();
			}
		} catch (any e) {}
		return false;
	}

	/**
	 * Scan live JVMs for processes whose `-Dcatalina.base=<lucliHome>/servers/<name>/`
	 * points into this user's LuCLI tree. Used by stop() (onboarding F3) when
	 * neither $findServerForProject nor $listRunningWheelsServers turns up a
	 * match — the registration may have been wiped (`rm -rf ~/.wheels/servers/foo`)
	 * while the underlying java process is still listening on the port. Without
	 * this fallback, `wheels stop` would falsely claim "no server is running."
	 *
	 * Returns an array of `{pid, serverName, registeredPath}` structs. Best-effort
	 * — processes the JVM can't introspect (denied by the OS, missing command
	 * line) are silently skipped.
	 */
	private array function $findStrandedLuceeProcesses() {
		var result = [];
		try {
			var lucliHome = $resolveLucliHome();
			if (!len(lucliHome)) return result;

			// Normalize so the substring match works on Windows backslashes too.
			var serversPrefix = lucliHome & "/servers/";

			var ProcessHandle = createObject("java", "java.lang.ProcessHandle");
			var iter = ProcessHandle.allProcesses().iterator();
			while (iter.hasNext()) {
				try {
					var ph = iter.next();
					var info = ph.info();
					var optCmd = info.commandLine();
					if (!optCmd.isPresent()) continue;
					var cmd = optCmd.get();
					// Match against both "/" and "\" forms — same -D arg, two encodings.
					var marker = "-Dcatalina.base=" & serversPrefix;
					var winMarker = "-Dcatalina.base=" & replace(serversPrefix, "/", "\", "all");
					var hitPos = find(marker, cmd);
					var prefixLen = len(marker);
					if (!hitPos) {
						hitPos = find(winMarker, cmd);
						prefixLen = len(winMarker);
					}
					if (!hitPos) continue;

					var rest = mid(cmd, hitPos + prefixLen, len(cmd));
					// Take everything up to the next whitespace OR path separator that
					// closes the server-name segment.
					var stop = reFind("[\s/\\]", rest);
					var serverName = stop > 0 ? left(rest, stop - 1) : rest;
					if (!len(serverName)) continue;

					arrayAppend(result, {
						pid: ph.pid(),
						serverName: serverName,
						registeredPath: lucliHome & "/servers/" & serverName
					});
				} catch (any e2) {}
			}
		} catch (any e) {}
		return result;
	}

	/**
	 * Resolve the LuCLI home root. Order of resolution:
	 *   0. The -Dlucli.home JVM system property, set only when passed
	 *      explicitly. LuCLI ranks it above the env var, and it is the
	 *      documented way past the brew launcher's LUCLI_HOME export. Reading
	 *      the env var first sent `wheels test` to the wrong server registry
	 *      (#3733).
	 *   1. $LUCLI_HOME if set (e.g. brew wrapper exports $HOME/.wheels).
	 *   2. $HOME/.<lucli.binary.name> — LuCLI auto-roots to ~/.<binary> when
	 *      invoked under a symlinked binary name. `wheels` resolves to
	 *      ~/.wheels/, bare `lucli` resolves to ~/.lucli/.
	 *   3. $HOME/.lucli — final fallback.
	 */
	private string function $resolveLucliHome() {
		var javaSystem = createObject("java", "java.lang.System");
		// 0. JVM system property (outranks the env var, as in LuCLI itself).
		try {
			var homeProp = javaSystem.getProperty("lucli.home");
			if (!isNull(homeProp) && len(homeProp)) return homeProp;
		} catch (any e) {}
		// 1. Explicit override.
		try {
			var override = javaSystem.getenv("LUCLI_HOME");
			if (!isNull(override) && len(override)) return override;
		} catch (any e) {}
		// 2. Per-binary-name default. LuCLI's bootstrap exports
		//    -Dlucli.binary.name=<name> based on how it was invoked, and
		//    home defaults to ~/.<binary-name>/. So `wheels` invocations
		//    resolve to ~/.wheels/ and bare `lucli` invocations to ~/.lucli/.
		//    Match that resolution exactly so we stage into the same tree
		//    LuCLI itself uses (catalina.base / catalina.home).
		try {
			var userHome = javaSystem.getProperty("user.home");
			if (isNull(userHome) || !len(userHome)) return "";
			try {
				var binaryName = javaSystem.getProperty("lucli.binary.name");
				if (!isNull(binaryName) && len(binaryName)) {
					return userHome & "/." & binaryName;
				}
			} catch (any e) {}
			return userHome & "/.lucli";
		} catch (any e) {}
		return "";
	}

	/**
	 * Resolve the path to a vendor/wheels framework source directory, checking
	 * (in order): the WHEELS_FRAMEWORK_PATH env var, the resolved project
	 * root, and the installed module's own location (e.g. when the LuCLI
	 * module lives inside a wheels checkout at cli/lucli/). Records every
	 * path tried in variables.frameworkSearchPaths so the caller can report
	 * them if nothing is found.
	 */
	private string function resolveFrameworkSource() {
		variables.frameworkSearchPaths = [];

		// 1. Explicit override via environment variable — highest priority.
		//    When the user sets WHEELS_FRAMEWORK_PATH they are giving an
		//    imperative "use this" — if the path doesn't exist, hard-fail
		//    rather than silently falling through to auto-discovery (a stale
		//    or typo'd path could otherwise resolve to a surprising framework
		//    version). See GH #2215.
		var override = "";
		try {
			var javaSystem = createObject("java", "java.lang.System");
			var envValue = javaSystem.getenv("WHEELS_FRAMEWORK_PATH");
			if (!isNull(envValue)) {
				override = envValue;
			}
		} catch (any e) {
			// Env var not accessible in this runtime — treat as unset.
		}
		if (len(trim(override))) {
			arrayAppend(variables.frameworkSearchPaths, override & "  (from $WHEELS_FRAMEWORK_PATH)");
			if ($safeDirExists(override)) {
				return $normalizePath(override);
			}
			throw(
				type="Wheels.FrameworkPathInvalid",
				message="WHEELS_FRAMEWORK_PATH is set to '#override#' but that directory does not exist. Unset the variable to fall back to auto-discovery, or point it at a valid vendor/wheels/ source."
			);
		}

		// 2. Project root (e.g. user ran `wheels new` from inside an existing
		//    Wheels app or a wheels repo checkout).
		if (len(variables.projectRoot)) {
			var projectCandidate = variables.projectRoot & "/vendor/wheels";
			arrayAppend(variables.frameworkSearchPaths, projectCandidate);
			if ($safeDirExists(projectCandidate)) {
				return projectCandidate;
			}
		}

		// 3. Module root — if the LuCLI module itself lives inside a wheels
		//    repo checkout (cli/lucli/), walk up to find vendor/wheels/.
		//    Normalize each canonical path (Windows: backslashes) to
		//    forward slashes so concatenation with "/vendor/wheels" stays
		//    URI-safe — see init().
		if (len(variables.moduleRoot)) {
			var File = createObject("java", "java.io.File");
			var dir = variables.moduleRoot;
			for (var i = 0; i < 6; i++) {
				var candidate = $normalizePath(File.init(dir).getCanonicalPath());
				var frameworkCandidate = candidate & "/vendor/wheels";
				arrayAppend(variables.frameworkSearchPaths, frameworkCandidate);
				if ($safeDirExists(frameworkCandidate)) {
					return frameworkCandidate;
				}
				var parent = File.init(candidate).getParent();
				if (isNull(parent) || parent == candidate) break;
				dir = parent;
			}
		}

		return "";
	}

	/**
	 * Recursively copy a template directory to a target, processing {{variable}}
	 * placeholders in file contents and renaming underscore-prefixed dot files
	 * (e.g. _env -> .env, _gitignore -> .gitignore).
	 */
	private void function copyTemplateDir(
		required string sourceDir,
		required string targetDir,
		required string appName,
		required struct context,
		string rootTargetDir = ""
	) {
		ensureDirectory(arguments.targetDir);

		// `rootTargetDir` is the root of the new app on disk — it stays the
		// same across recursion so `relativePath` is always app-relative,
		// not relative to the current sub-directory. Without this, files
		// emerged from deep recursion (e.g. `<app>/app/models/Model.cfc`)
		// printed as just `<app>/Model.cfc` because the local `targetDir`
		// stripped too much. See issue #2328.
		var rootDir = len(arguments.rootTargetDir) ? arguments.rootTargetDir : arguments.targetDir;

		var entries = directoryList(arguments.sourceDir, false, "query");

		for (var entry in entries) {
			var sourcePath = arguments.sourceDir & "/" & entry.name;
			var targetName = entry.name;

			// Rename _env -> .env, _env.example -> .env.example, _gitignore -> .gitignore
			if (targetName == "_env") targetName = ".env";
			else if (targetName == "_env.example") targetName = ".env.example";
			else if (targetName == "_gitignore") targetName = ".gitignore";

			var targetPath = arguments.targetDir & "/" & targetName;
			var relativePath = arguments.appName & replace(targetPath, rootDir, "");

			if (entry.type == "Dir") {
				ensureDirectory(targetPath);
				printCreated(relativePath & "/");
				// Recurse into subdirectory, carrying rootDir down so
				// per-file relativePaths stay app-relative.
				copyTemplateDir(sourcePath, targetPath, arguments.appName, arguments.context, rootDir);
			} else {
				// .gitkeep files are deliberately preserved as-is — they
				// exist to keep otherwise-empty directories tracked once
				// the user runs `git init && git add -A`. Copy them
				// byte-for-byte (no placeholder processing — they are
				// intentionally empty and have no template syntax).
				// Earlier code skipped them entirely, which defeated their
				// purpose: empty directories vanished on first commit,
				// surprising users who followed the tutorial's chapter 1
				// file tree. See batch B fresh-VM sub-finding (2026-04-29).
				if (entry.name == ".gitkeep") {
					fileCopy(sourcePath, targetPath);
					printCreated(relativePath);
					continue;
				}
				// Binary assets are copied byte-for-byte. fileRead/fileWrite is a
				// text round-trip — reading a PNG as a string and writing it back
				// mangles the bytes, and processPlaceholders() would run replace()
				// over binary data. The Wheels wordmark shipped with the starter
				// page hits exactly this, so binary extensions skip the
				// placeholder pass entirely. SVG is deliberately NOT listed: it is
				// text, and templates may legitimately use placeholders in it.
				if ($isBinaryTemplateFile(entry.name)) {
					fileCopy(sourcePath, targetPath);
					printCreated(relativePath);
					continue;
				}
				// Read template, process placeholders, write to target
				var content = fileRead(sourcePath);
				content = processPlaceholders(content, arguments.context);
				fileWrite(targetPath, content);
				printCreated(relativePath);
			}
		}
	}

	/**
	 * Whether an app-template file must be copied byte-for-byte instead of being
	 * read as text, placeholder-substituted, and written back.
	 */
	private boolean function $isBinaryTemplateFile(required string fileName) {
		var ext = LCase(ListLast(arguments.fileName, "."));
		return ListFindNoCase(
			"png,jpg,jpeg,gif,webp,avif,ico,bmp,woff,woff2,ttf,otf,eot,pdf,zip,gz,jar,mp4,webm,mp3",
			ext
		) > 0;
	}

	/**
	 * Replace {{key}} placeholders in content with context values.
	 */
	private string function processPlaceholders(required string content, required struct context) {
		var result = arguments.content;
		for (var key in arguments.context) {
			result = replace(result, "{{#key#}}", arguments.context[key], "all");
		}
		return result;
	}

	// ── Inline Template Fallback ─────────────────────

	private string function buildEmptyMigration(required string migrationName) {
		var nl = chr(10);
		var tab = chr(9);
		var content = "component extends=""wheels.migrator.Migration"" {" & nl & nl;
		content &= tab & "function up() {" & nl;
		content &= tab & tab & "transaction {" & nl;
		content &= tab & tab & tab & "// TODO: Implement migration" & nl;
		content &= tab & tab & "}" & nl;
		content &= tab & "}" & nl & nl;

		content &= tab & "function down() {" & nl;
		content &= tab & tab & "transaction {" & nl;
		content &= tab & tab & tab & "// TODO: Implement rollback" & nl;
		content &= tab & tab & "}" & nl;
		content &= tab & "}" & nl & nl;

		content &= "}" & nl;
		return content;
	}

	// ── Utility Methods ──────────────────────────────

	/**
	 * Parse generator arguments into properties and associations
	 * E.g., ["name", "email:string", "--belongsTo=user", "active:boolean"]
	 *
	 * Unknown `--flags` are an ERROR, not a no-op. Every command-level flag
	 * (--force, --dry-run) is stripped by the caller before this runs, so the
	 * only `--` tokens that legitimately reach here are the three association
	 * flags. Anything else is a typo — and a silently dropped typo is the
	 * worst possible outcome for a generator: `--belogsTo=post` produced a
	 * clean-looking scaffold with no association and no parent wiring, and
	 * nothing in the output hinted why (live-demo rehearsal, 2026-09-13).
	 * This is the second flag this loop has swallowed — see #2327 for --force.
	 */
	private struct function parseGeneratorArgs(required array args) {
		var result = {
			properties: [],
			belongsTo: [],
			hasMany: [],
			hasOne: []
		};
		var known = ["--belongsTo", "--hasMany", "--hasOne"];

		for (var arg in args) {
			// Named association flags
			if (reFindNoCase("^--belongsTo=", arg)) {
				var rels = $validAssociationNames(listToArray(valueAfterEquals(arg)), "belongsTo");
				result.belongsTo.append(rels, true);
			} else if (reFindNoCase("^--hasMany=", arg)) {
				var rels = $validAssociationNames(listToArray(valueAfterEquals(arg)), "hasMany");
				result.hasMany.append(rels, true);
			} else if (reFindNoCase("^--hasOne=", arg)) {
				var rels = $validAssociationNames(listToArray(valueAfterEquals(arg)), "hasOne");
				result.hasOne.append(rels, true);
			} else if (arg.startsWith("--")) {
				var flagName = listFirst(arg, "=");
				var hint = $closestFlag(flagName, known);
				var message = "Unknown flag " & flagName & "."
					& (len(hint) ? " Did you mean " & hint & "?" : "")
					& " Association flags are --belongsTo=, --hasMany=, --hasOne=.";
				// Print red AND throw: the red line is what the presenter reads,
				// the throw is what makes `&&` chains and the exit code honest.
				// Same contract as $consoleFail (##2229 / ##2941).
				out(message, "red");
				throw(type = "Wheels.CLI.UnknownFlag", message = message);
			} else {
				// Property: name, name:type, name:type{N}, name:type{P,S},
				// or name:enum:value1,value2,...
				arrayAppend(result.properties, $parsePropertyArg(arg));
			}
		}

		return result;
	}

	/**
	 * `wheels <name>` dispatches to the Module function of that name, so an
	 * unknown command lands here instead of Lucee's raw "has no function with
	 * name" error (#3890). Print the friendly message (and a "did you mean"
	 * for a near miss), then throw so the exit stays non-zero. MCP never gets
	 * here: tools/call only reaches listed tools.
	 */
	public any function onMissingMethod(required string missingMethodName, struct missingMethodArguments = {}) {
		var name = arguments.missingMethodName;
		var message = "Unknown command: #name#. Run 'wheels --help' for the commands.";
		var hint = $closestFlag(name, $commandNames());
		if (len(hint)) message &= " Did you mean: wheels #hint#?";
		out(message, "red");
		throw(type = "Wheels.UnknownCommand", message = message);
	}

	/** Public command names a user can type: no $-helpers, hooks or MCP registries. */
	private array function $commandNames() {
		var names = [];
		var internal = "init,main,onMissingMethod,mcpHiddenTools,mcpToolSpecs";
		try {
			for (var fn in getMetaData(this).functions) {
				if (
					structKeyExists(fn, "access") && fn.access == "public"
					&& left(fn.name, 1) != "$"
					&& !listFindNoCase(internal, fn.name)
					&& len(fn.name) > 2
				) {
					arrayAppend(names, fn.name);
				}
			}
		} catch (any e) {
			// No metadata: no suggestion, the message still names the command.
		}
		return names;
	}

	/**
	 * Nearest known flag for a "did you mean" hint. A typo is almost always
	 * within two edits of what was intended (--belogsTo -> --belongsTo is
	 * one); anything further is not a useful suggestion, so return "".
	 */
	private string function $closestFlag(required string typed, required array known) {
		var best = "";
		var bestDistance = 3;
		for (var candidate in arguments.known) {
			var d = $editDistance(lCase(arguments.typed), lCase(candidate));
			if (d < bestDistance) {
				bestDistance = d;
				best = candidate;
			}
		}
		return best;
	}

	/** Levenshtein distance — small inputs only (flag names), so O(n*m) is fine. */
	private numeric function $editDistance(required string a, required string b) {
		var la = len(arguments.a);
		var lb = len(arguments.b);
		if (!la) return lb;
		if (!lb) return la;
		var prev = [];
		for (var j = 0; j <= lb; j++) arrayAppend(prev, j);
		for (var i = 1; i <= la; i++) {
			var cur = [i];
			for (var j = 1; j <= lb; j++) {
				var cost = mid(arguments.a, i, 1) == mid(arguments.b, j, 1) ? 0 : 1;
				arrayAppend(cur, min(min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost));
			}
			prev = cur;
		}
		return prev[lb + 1];
	}

	/**
	 * A hyphen can't appear in a CFC or property name, and people do type
	 * `create-users-table` or `display-name`, so hyphens in those names become
	 * underscores (with a note) before the name is validated.
	 */
	private string function $underscoreHyphens(required string name, required string kind) {
		if (!find("-", arguments.name)) {
			return arguments.name;
		}
		var normalized = replace(arguments.name, "-", "_", "all");
		out("  note    #arguments.kind# name '#arguments.name#' uses '#normalized#' (hyphens become underscores)", "yellow");
		return normalized;
	}

	/**
	 * Parse one generator property token into a name/type struct, plus
	 * optional Rails-style brace modifiers (`string{50}`, `decimal{10,2}`)
	 * and colon-delimited enum values (`status:enum:draft,published`).
	 *
	 * Brace modifiers attach to the type token only, so they never steal
	 * the value list from `name:enum:a,b`.
	 *
	 * Required-ness: a column is REQUIRED by default (`required=true` →
	 * migration `allowNull=false` + a `validatesPresenceOf`). Two markers opt
	 * out, so the generated migration and model always agree:
	 *   - `name:type:optional` → nullable (`required=false`, no presence).
	 *   - `name:type=value`    → a column DEFAULT (`prop.default`); a defaulted
	 *                            column is never added to `validatesPresenceOf`
	 *                            (an absent value is filled by the default).
	 * The two combine: `name:type=value:optional` is nullable with a default.
	 * `:optional` uses the word (not `?`) because zsh — the macOS default
	 * shell — treats a bare `?` as a glob.
	 */
	private struct function $parsePropertyArg(required string arg) {
		var names = new services.GeneratorPaths();
		var token = arguments.arg;

		// A trailing ":optional" marks the column nullable. Matched as a literal
		// SUFFIX (not a positional colon segment) so a ":" inside a "=value"
		// default — a URL or a timestamp — is never mistaken for the marker.
		var optional = false;
		if (len(token) GT 9 && compareNoCase(right(token, 9), ":optional") == 0) {
			optional = true;
			token = left(token, len(token) - 9);
		}

		// A "=value" suffix sets a column DEFAULT. Split on the FIRST "=" so the
		// value keeps every ":" it contains (e.g. https://host, 12:00:00).
		// Everything after the first "=" is the default; an empty value
		// ("name:string=") is treated as no default.
		var columnDefault = "";
		var hasDefault = false;
		var eqPos = find("=", token);
		if (eqPos > 0) {
			columnDefault = trim(mid(token, eqPos + 1, len(token) - eqPos));
			token = left(token, eqPos - 1);
			hasDefault = len(columnDefault) > 0;
		}

		// What remains is name[:type[:enumvalues]] (the type may carry {N}/{P,S}).
		var parts = listToArray(token, ":");
		// Property names and types are written into generated CFML (models,
		// migrations, forms), so only plain identifiers are accepted.
		var propName = names.identifier($underscoreHyphens(arrayLen(parts) ? parts[1] : "", "property"), "property");
		var typeToken = arrayLen(parts) > 1 ? parts[2] : "string";
		if (!len(typeToken)) {
			typeToken = "string";
		}

		var modifiers = $parseTypeModifiers(typeToken);
		names.identifier(modifiers.type, "property type");
		var prop = {
			name: propName,
			type: modifiers.type,
			// Required by default; ":optional" makes it nullable.
			required: !optional
		};
		if (hasDefault) {
			prop.default = columnDefault;
		}
		if (structKeyExists(modifiers, "limit")) {
			prop.limit = modifiers.limit;
		}
		if (structKeyExists(modifiers, "precision")) {
			prop.precision = modifiers.precision;
		}
		if (structKeyExists(modifiers, "scale")) {
			prop.scale = modifiers.scale;
		}
		if (lCase(prop.type) == "enum" && arrayLen(parts) > 2) {
			// Re-join everything after the second colon so values
			// like "draft,published,archived" land in a single
			// segment. Most cases are arrayLen==3 (no embedded
			// colons), so this is just parts[3] — defensive against
			// pathological inputs.
			var valueSegments = [];
			for (var i = 3; i <= arrayLen(parts); i++) {
				arrayAppend(valueSegments, parts[i]);
			}
			// Validate and emit the same (trimmed) values.
			var enumValues = [];
			for (var enumValue in listToArray(arrayToList(valueSegments, ":"))) {
				enumValue = trim(enumValue);
				if (!names.isToken(enumValue)) {
					throw(
						type = "Wheels.Generate.InvalidName",
						message = "Invalid enum value '#enumValue#' for property '#prop.name#': use letters, digits, underscores and hyphens."
					);
				}
				arrayAppend(enumValues, enumValue);
			}
			prop.values = arrayToList(enumValues);
		}
		return prop;
	}

	/** Association names from --belongsTo / --hasMany / --hasOne: plain identifiers only. */
	private array function $validAssociationNames(required array names, required string flag) {
		var paths = new services.GeneratorPaths();
		// Validate and return the same (trimmed) names.
		var valid = [];
		for (var assoc in arguments.names) {
			arrayAppend(valid, paths.identifier(trim(assoc), arguments.flag & " association"));
		}
		return valid;
	}

	/**
	 * Strip a trailing `{N}` or `{P,S}` modifier from a type token.
	 * Single number → limit. Two comma-separated numbers → precision, scale.
	 * Malformed or empty braces leave the type unchanged and add no fields.
	 */
	private struct function $parseTypeModifiers(required string typeToken) {
		var result = {type: arguments.typeToken};
		var openBrace = find("{", arguments.typeToken);
		if (openBrace < 2) {
			return result;
		}
		if (right(arguments.typeToken, 1) != "}") {
			return result;
		}
		var inner = mid(arguments.typeToken, openBrace + 1, len(arguments.typeToken) - openBrace - 1);
		if (!len(trim(inner))) {
			return result;
		}
		// openBrace is at least 2, so this Left() length is at least 1
		result.type = left(arguments.typeToken, openBrace - 1);
		var bits = listToArray(inner);
		if (arrayLen(bits) >= 2 && isNumeric(trim(bits[1])) && isNumeric(trim(bits[2]))) {
			result.precision = trim(bits[1]);
			result.scale = trim(bits[2]);
		} else if (arrayLen(bits) == 1 && isNumeric(trim(bits[1]))) {
			result.limit = trim(bits[1]);
		}
		return result;
	}

	/**
	 * Map user-friendly property types to migration column types
	 */
	private string function mapPropertyType(required string type) {
		switch (lCase(type)) {
			case "string": case "varchar": return "string";
			case "text": case "longtext": return "text";
			case "integer": case "int": return "integer";
			case "biginteger": case "bigint": return "bigInteger";
			case "boolean": case "bool": return "boolean";
			case "date": return "date";
			case "datetime": case "timestamp": return "datetime";
			case "time": return "time";
			case "decimal": case "float": case "numeric": return "decimal";
			case "binary": return "binary";
			default: return "string";
		}
	}

	/**
	 * Resolve the Wheels project root from the current working directory.
	 * Walks up from cwd looking for vendor/wheels/ as the marker.
	 */
	private string function resolveProjectRoot(required string cwd) {
		var dir = len(trim(cwd)) ? cwd : ".";
		var File = createObject("java", "java.io.File");

		// Walk up at most 5 levels. Normalize each canonical path to
		// forward slashes before concatenation — see init() for why mixed
		// slashes break Lucee 7 on Windows. $safeDirExists guards against
		// any path that still slips through with a drive-letter scheme.
		for (var i = 0; i < 5; i++) {
			var candidate = $normalizePath(File.init(dir).getCanonicalPath());
			if ($safeDirExists(candidate & "/vendor/wheels")) {
				return candidate;
			}
			// Go up one level
			var parent = File.init(candidate).getParent();
			if (isNull(parent) || parent == candidate) break;
			dir = parent;
		}

		// Fallback: use cwd as-is
		return $normalizePath(
			len(trim(cwd)) ? File.init(cwd).getCanonicalPath() : File.init(".").getCanonicalPath()
		);
	}

	/**
	 * True when WHEELS_SERVER_FALLBACK is set to false (false/0/no) in the
	 * process environment or in the project's `.env`.
	 */
	private boolean function $serverFallbackDisabled() {
		var raw = "";
		try {
			raw = server.system.environment.WHEELS_SERVER_FALLBACK ?: "";
		} catch (any e) {
		}
		if (!len(trim(raw))) {
			var envFile = variables.projectRoot & "/.env";
			if (fileExists(envFile)) {
				// Anchor on start-of-file or a newline (portable across regex engines).
				var hit = reFindNoCase("(^|[\r\n])[ \t]*WHEELS_SERVER_FALLBACK[ \t]*=[ \t]*[""']?([A-Za-z0-9]+)", fileRead(envFile), 1, true);
				if (arrayLen(hit.match) > 2) {
					raw = hit.match[3];
				}
			}
		}
		return listFindNoCase("false,0,no", trim(raw)) > 0;
	}

	/**
	 * Detect the port of a running Wheels dev server.
	 *
	 * Resolves in priority order: lucee.json `port` field, `.env` PORT
	 * variable, then a hardcoded common-port probe. When
	 * `requireProjectConfig` is true the common-port probe is skipped —
	 * write-side commands (migrate, seed, reconciliation) must only ever
	 * target the server bound to this project's own config, never a
	 * sibling app squatting 8080 (issue #2878).
	 *
	 * Setting WHEELS_SERVER_FALLBACK=false (process environment or the
	 * project's `.env`) also skips the common-port probe for read-side
	 * callers (#3693).
	 *
	 * `commonPorts` is a test seam — the spec injects a known port to
	 * simulate a sibling app deterministically. Production callers always
	 * get the historical fallback list.
	 *
	 * Kept `private`: LuCLI auto-exposes every public, non-hidden Module
	 * function on the MCP `tools/list` and as a CLI subcommand (see
	 * metadataGetFunctions.cfs + McpCommand BASE_MODULE_INTERNALS +
	 * mcpHiddenTools()), so this internal probe must not be public. The
	 * spec reaches it through TestBox `makePublic()` — see
	 * cli/lucli/tests/specs/services/ServerDetectionSpec.cfc (#2878 review).
	 */
	private any function detectServerPort(
		boolean requireProjectConfig = false,
		array commonPorts = [8080, 60000, 3000, 8500]
	) {
		// 0. Check the RustCFML backend's recorded state first — a live
		// RustCFML server serves its own port (default 8513), which never
		// appears in lucee.json/.env/common ports.
		var rustSvc = new services.rustcfml.RustCFMLEngine();
		var rustStatus = rustSvc.status(variables.projectRoot);
		if (rustStatus.running && structKeyExists(rustStatus, "port") && rustStatus.port > 0) {
			return rustStatus.port;
		}

		// 1. Check lucee.json
		var luceeJson = variables.projectRoot & "/lucee.json";
		if (fileExists(luceeJson)) {
			try {
				var config = deserializeJSON(fileRead(luceeJson));
				if (structKeyExists(config, "port") && isPortOpen(config.port)) {
					return config.port;
				}
			} catch (any e) {
				// ignore parse errors
			}
		}

		// 2. Check .env for PORT
		var envFile = variables.projectRoot & "/.env";
		if (fileExists(envFile)) {
			var envContent = fileRead(envFile);
			// Anchored to a line start: an unanchored match let DB_PORT=3306
			// (or any *PORT key above PORT=) be taken as the app's port.
			var portMatch = reFindNoCase("(^|[\r\n])[ \t]*PORT[ \t]*=[ \t]*[""']?(\d+)", envContent, 1, true);
			if (arrayLen(portMatch.match) > 2 && isNumeric(portMatch.match[3])) {
				var port = val(portMatch.match[3]);
				if (isPortOpen(port)) return port;
			}
		}

		// 3. Refuse the common-port fallback for write-side callers — see
		//    #2878. Without an explicit project-bound port we cannot prove
		//    the server on 8080 belongs to this project, and silently
		//    attaching can run a migration against the wrong database.
		if (arguments.requireProjectConfig) {
			return false;
		}

		// 3b. An explicit opt-out (#3693): WHEELS_SERVER_FALLBACK=false in the
		//     environment or the project's .env means "only this project's own
		//     port counts" — the real "no server" mode. A closed PORT=1 does
		//     not stop the scan below, so specs must not rely on it.
		if ($serverFallbackDisabled()) {
			return false;
		}

		// 4. Try common ports (read-side only). Whatever answers is NOT verified
		//    as this project's server, so say so every time (GHSA-x3cm-2j3q-jgg4).
		for (var fallbackPort in arguments.commonPorts) {
			if (isPortOpen(fallbackPort)) {
				out("Using the server on #$serverHostPort(fallbackPort)#, not verified as this project's (no server is running on this project's configured port).", "yellow");
				out("If that is another app, start this project's server with: wheels start, or set WHEELS_SERVER_FALLBACK=false to turn this fallback off.", "yellow");
				return fallbackPort;
			}
		}

		return false;
	}

	/**
	 * The origin prefix for an HTTP URL to the running server. On Lucee this is
	 * the bare host:port; on RustCFML the path-info router needs an
	 * `/index.cfm` entry point (RustCFML/RustCFML#194), so the base carries
	 * that suffix. Callers interpolate `#$serverUrlBase(serverPort)#` in place
	 * of the old `http://localhost:#serverPort#`.
	 */
	private string function $serverUrlBase(required numeric serverPort) {
		var svc = new services.rustcfml.RustCFMLEngine();
		if (svc.status(variables.projectRoot).running) {
			return $serverOrigin(arguments.serverPort) & "/index.cfm";
		}
		return $serverOrigin(arguments.serverPort);
	}

	/**
	 * `http://<host>:<port>` for the dev server on `serverPort`. The host is
	 * the address that server actually binds when it has been verified as
	 * this project's (see $recordVerifiedServer), otherwise 127.0.0.1. It is
	 * never "localhost": resolving that can land on a different address
	 * family than the server, where another process can listen on the same
	 * port (GHSA-x3cm-2j3q-jgg4).
	 */
	private string function $serverOrigin(required numeric serverPort) {
		return "http://" & $urlHost($serverHost(arguments.serverPort)) & ":" & arguments.serverPort;
	}

	/** host:port as shown to the user. */
	private string function $serverHostPort(required numeric serverPort) {
		return $urlHost($serverHost(arguments.serverPort)) & ":" & arguments.serverPort;
	}

	private string function $serverHost(required numeric serverPort) {
		if (
			structKeyExists(variables, "verifiedServers")
			&& structKeyExists(variables.verifiedServers, arguments.serverPort)
			&& arrayLen(variables.verifiedServers[arguments.serverPort].hosts)
		) {
			return variables.verifiedServers[arguments.serverPort].hosts[1];
		}
		return "127.0.0.1";
	}

	private string function $urlHost(required string host) {
		return find(":", arguments.host) ? "[" & arguments.host & "]" : arguments.host;
	}

	/**
	 * Remember that the server on `port` is this project's, served by `pid`
	 * on `hosts`. Every later request to that port goes through
	 * $httpExchange(), which checks on the very connection it is about to
	 * use that `pid` accepted it, before writing anything.
	 */
	private void function $recordVerifiedServer(required struct own) {
		if (!structKeyExists(variables, "verifiedServers")) variables.verifiedServers = {};
		variables.verifiedServers[arguments.own.port] = {
			pid: arguments.own.pid,
			hosts: arguments.own.hosts,
			token: arguments.own.token ?: "",
			challengeRequired: arguments.own.challengeRequired ?: false
		};
	}

	private void function $forgetVerifiedServer(required numeric port) {
		if (structKeyExists(variables, "verifiedServers")) structDelete(variables.verifiedServers, arguments.port);
	}

	/**
	 * Guard for commands that require a live Wheels dev server. Returns the
	 * detected port on success; prints a red diagnostic + any yellow hints
	 * and throws `Wheels.ServerNotRunning` on failure, so LuCLI's Picocli
	 * ExecutionExceptionHandler surfaces a non-zero exit instead of the
	 * previous silent `return ""` (GH #2229).
	 *
	 * `requireProjectConfig=true` switches to the strict server-identity
	 * mode introduced in #2878: write-side commands refuse the common-port
	 * fallback, so a freshly-scaffolded project without lucee.json/.env
	 * port config errors loudly instead of attaching to a sibling app.
	 */
	private numeric function $requireRunningServer(array hints = [], boolean requireProjectConfig = false) {
		// This project's own verified server, when there is one, wins: it is
		// reached on the address it binds, and every request is peer-checked.
		var own = $verifyOwnServer();
		if (own.port > 0) {
			$recordVerifiedServer(own);
			return own.port;
		}
		var serverPort = detectServerPort(requireProjectConfig = arguments.requireProjectConfig);
		if (serverPort) {
			$forgetVerifiedServer(serverPort);
			// Read-only callers may use a server they cannot verify, but must
			// say so (GHSA-x3cm-2j3q-jgg4). detectServerPort() already printed
			// the notice for a common-port fallback; this covers a server on
			// the project's configured port that is not registered as its own.
			if (serverPort == detectServerPort(requireProjectConfig = true)) {
				out("Using the server on #$serverHostPort(serverPort)#, not verified as this project's (it is on this project's configured port but was not started for this project with: wheels start).", "yellow");
			}
			return serverPort;
		}

		out("No running Wheels server detected.", "red");
		// Fallback hints used only when a caller passes none. Every current
		// write-side caller passes explicit `hints`, so the requireProjectConfig
		// arm below is defensive — it keeps the guidance correct for any future
		// caller that relies on the default.
		var defaultHints = arguments.requireProjectConfig
			? [
				"Write commands refuse to attach to a server not bound to this project.",
				"Set 'port' in lucee.json (or PORT in .env), then start with: wheels start"
			]
			: ["Start one with: wheels start"];
		var hintList = arrayLen(arguments.hints) ? arguments.hints : defaultHints;
		for (var hint in hintList) {
			out(hint, "yellow");
		}
		throw(
			type="Wheels.ServerNotRunning",
			message=arguments.requireProjectConfig
				? "No running Wheels server detected for this project (set 'port' in lucee.json or PORT in .env, then start with: wheels start)"
				: "No running Wheels server detected on any expected port (checked lucee.json, .env, 8080/60000/3000/8500)"
		);
	}

	/**
	 * The port of THIS project's own running server, or 0 when there is none
	 * whose ownership can be proven: the RustCFML backend (project-bound by
	 * construction) or a Lucee registration in the server registry whose
	 * `.project-path` matches this project (see ServerRegistry.ownServerPort).
	 */
	private numeric function $ownServerPort() {
		return $verifyOwnServer().port;
	}

	/**
	 * `{port, reason}` for THIS project's own server (see
	 * ServerRegistry.verifyOwnServer). A live pid is not proof on its own:
	 * the RustCFML state file is checked the same way, so its recorded pid
	 * must be the process listening on its recorded port.
	 */
	private struct function $verifyOwnServer() {
		var registry = getService("serverRegistry");
		var rustSvc = new services.rustcfml.RustCFMLEngine();
		var rustStatus = rustSvc.status(variables.projectRoot);
		var rustVerdict = {port: 0, reason: "not-registered", pid: "", hosts: []};
		// status() already refuses a recorded pid that is alive but not this
		// project's server; keep that reason so the caller can say so.
		if ((rustStatus.staleReason ?: "") == "pid-not-server") {
			rustVerdict.reason = "pid-not-server";
		}
		if (
			rustStatus.running
			&& structKeyExists(rustStatus, "port") && isNumeric(rustStatus.port) && rustStatus.port > 0
			&& structKeyExists(rustStatus, "pid")
		) {
			// The recorded pid must BE this project's RustCFML server (a
			// managed binary serving this project's public directory), not
			// just some live process that happens to own the port.
			if (!rustSvc.isProjectServerProcess(rustStatus.pid, variables.projectRoot)) {
				rustVerdict.reason = "pid-not-server";
			} else {
				var owner = registry.listenerOwnedBy(rustStatus.port, rustStatus.pid);
				if (owner == "yes") {
					return {
						port: rustStatus.port,
						reason: "",
						pid: rustStatus.pid,
						hosts: registry.boundHosts(rustStatus.pid, rustStatus.port)
					};
				}
				rustVerdict.reason = owner == "no" ? "listener-mismatch" : "unverifiable";
			}
		}
		var luceeVerdict = registry.verifyOwnServer(variables.projectRoot);
		if (luceeVerdict.port == 0 && luceeVerdict.reason == "not-registered") {
			return rustVerdict;
		}
		return luceeVerdict;
	}

	/**
	 * Guard for commands that must target THIS project's server, not a
	 * sibling app squatting a common port. `wheels test` is the canonical
	 * caller: attaching to the wrong server yields misleading spec-load
	 * failures (a foreign app reports a spec file that "failed to load" with
	 * its own models on the stack). Unlike `$requireRunningServer()`, this
	 * never falls back to a bare port probe — it only accepts a server whose
	 * ownership is provable: the RustCFML backend (project-bound by
	 * construction) or a Lucee registration in the server registry whose
	 * `.project-path` matches this project (see ServerRegistry.ownServerPort).
	 */
	private numeric function $requireOwnRunningServer(required array hints) {
		var own = $verifyOwnServer();
		if (own.port > 0) {
			$recordVerifiedServer(own);
			return own.port;
		}

		for (var hint in arguments.hints) {
			out(hint, "yellow");
		}
		if (own.reason == "unverifiable") {
			throw(
				type = "Wheels.ServerNotOwned",
				message = "Wheels could not verify which process is listening on this project's registered server port (no /proc, lsof or netstat available), so it will not send it this command or the reload password."
			);
		}
		if (own.reason == "listener-mismatch" || own.reason == "pid-not-server") {
			out("This project's server registration is stale: the recorded process is not the one serving its port.", "yellow");
		}
		// Something answering on this project's configured port is NOT proof it
		// is this project's server (GHSA-x3cm-2j3q-jgg4): another app can hold
		// the same port (every app defaults to 8080). Refuse, and name the port.
		var configuredPort = detectServerPort(requireProjectConfig = true);
		if (isNumeric(configuredPort) && configuredPort > 0) {
			throw(
				type = "Wheels.ServerNotOwned",
				message = "The server on port #configuredPort# (this project's configured port) is not registered as this project's server, so Wheels will not send it this command or the reload password. If it is this project's server, restart it with: wheels start. Otherwise stop whatever is using port #configuredPort#, or give this project a different port in lucee.json."
			);
		}
		throw(
			type="Wheels.ServerNotRunning",
			message="No running Wheels server detected for this project (start one with: wheels start)"
		);
	}

	/**
	 * Say plainly that RustCFML has no build for this platform (for example an
	 * Intel Mac), with what to use instead. Callers rethrow afterwards so the
	 * command still exits non-zero.
	 */
	private void function $reportUnsupportedRustPlatform(required any error) {
		out(arguments.error.message, "red");
		if (len(arguments.error.detail)) {
			out(arguments.error.detail, "yellow");
		}
	}

	/**
	 * Is a Lucee server running for this project, under any of its LuCLI
	 * registrations (not only the current lucee.json name)? A seam for specs.
	 */
	private boolean function $luceeServerAlive() {
		return len(getService("serverRegistry").aliveRegistrationFor(variables.projectRoot)) > 0;
	}

	/**
	 * Refuse to start `engine` while the project's other engine is running
	 * (#3913). Two servers for one project on different ports left the CLI's
	 * HTTP commands targeting whichever one port detection picked.
	 */
	private void function $refuseOtherEngine(required string engine) {
		var other = "";
		if (arguments.engine == "rustcfml") {
			if ($luceeServerAlive()) other = "Lucee";
		} else if ($rustcfmlEngine().status(variables.projectRoot).running) {
			other = "RustCFML";
		}
		if (!len(other)) return;
		out("A #other# server is already running for this project.", "yellow");
		out("Stop it first: wheels stop", "cyan");
		throw(
			type = "Wheels.EngineConflict",
			message = "A #other# server is already running for this project; run `wheels stop` before starting another engine."
		);
	}

	/**
	 * The "server" line of generate's Next steps. A server already running for
	 * the project only picks up new routes and models after a reload; telling
	 * people to start it sent them to a 404 on the new route (#3883).
	 */
	private string function $serverNextStep() {
		return $serverRunningForProject()
			? "Reload the running server so it picks up the new routes: wheels reload"
			: "Start server: wheels start";
	}

	/**
	 * Is a dev server (Lucee or RustCFML) running for this project? Local state
	 * only, no network: a project-owned live registration, or a running
	 * RustCFML server. A seam for specs.
	 */
	private boolean function $serverRunningForProject() {
		try {
			if (len(getService("serverRegistry").aliveRegistrationFor(variables.projectRoot))) return true;
			return $rustcfmlEngine().status(variables.projectRoot).running;
		} catch (any e) {
			return false;
		}
	}

	/** The RustCFML engine backend (a seam for specs). */
	private any function $rustcfmlEngine() {
		return new services.rustcfml.RustCFMLEngine();
	}

	/**
	 * Detect the reload password from .env or config/settings.cfm
	 */
	private string function detectReloadPassword() {
		// 1. Check .env for WHEELS_RELOAD_PASSWORD (canonical scaffold name) or
		//    the legacy unprefixed RELOAD_PASSWORD. The optional prefix keeps
		//    apps generated before the rename working.
		var envFile = variables.projectRoot & "/.env";
		if (fileExists(envFile)) {
			var envContent = fileRead(envFile);
			// Anchored to a line start, like the PORT match: an unanchored
			// match took MY_RELOAD_PASSWORD= (or a commented-out line) as the
			// app's secret.
			var pwMatch = reFindNoCase("(^|[\r\n])[ \t]*(?:WHEELS_)?RELOAD_PASSWORD[ \t]*=[ \t]*([^\r\n]+)", envContent, 1, true);
			if (arrayLen(pwMatch.match) > 2 && len(trim(pwMatch.match[3]))) {
				return trim(pwMatch.match[3]);
			}
		}

		// 2. Check config/settings.cfm
		var settingsFile = variables.projectRoot & "/config/settings.cfm";
		if (fileExists(settingsFile)) {
			var settingsContent = fileRead(settingsFile);
			var settingsMatch = reFindNoCase('reloadPassword\s*[=,]\s*"([^"]*)"', settingsContent, 1, true);
			if (arrayLen(settingsMatch.match) > 1) {
				return settingsMatch.match[2];
			}
		}

		return "";
	}

	/**
	 * Resolve the datasource label app tests will actually run against.
	 *
	 * Mirrors `vendor/wheels/tests/app-runner.cfm`'s logic: when `useTestDB`
	 * is true the runner swaps to `<base>_test` if that datasource is
	 * registered, otherwise it falls back to the configured base. We can't
	 * see Lucee's registered-datasources list from this side cheaply, so we
	 * report the optimistic label (`<base>_test`) when useTestDB is on and
	 * the bare base otherwise. Used by `runTests` (#2489) so the CLI's
	 * preamble shows the truth instead of echoing `--db`.
	 *
	 * Detection order matches `detectReloadPassword`: .env first, then
	 * `config/settings.cfm`. Returns "(unknown)" if neither yields a name —
	 * a label, not a fatal error, so the run still proceeds.
	 *
	 * Regex care (also #2489): use \b word-boundaries so `coreTestDataSourceName`
	 * is not picked up as if it were `dataSourceName` (the original reporter
	 * saw `testappdb_test_test` because the previous regex matched the
	 * trailing substring and then doubled the suffix). Strip CFML comments
	 * first so commented-out `set(...)` calls don't poison the lookup —
	 * matches the pattern already used by `info()`.
	 */
	public string function $resolveAppTestDataSource(boolean useTestDB = true) {
		var base = "";

		var envFile = variables.projectRoot & "/.env";
		if (fileExists(envFile)) {
			var envContent = fileRead(envFile);
			// Anchor to start-of-line so an unrelated key whose name happens
			// to end in DATASOURCE_NAME can't match by accident.
			var match = reFindNoCase("(?:^|\n)\s*DATASOURCE_NAME\s*=\s*([^\r\n]+)", envContent, 1, true);
			if (arrayLen(match.match) > 1 && len(trim(match.match[2]))) {
				base = trim(match.match[2]);
			}
		}

		if (!len(base)) {
			var settingsFile = variables.projectRoot & "/config/settings.cfm";
			if (fileExists(settingsFile)) {
				var settingsContent = stripCfmlComments(fileRead(settingsFile));
				base = $settingsDataSourceName(settingsContent);
			}
		}

		if (!len(base)) {
			return "(unknown)";
		}

		if (!arguments.useTestDB) {
			return base;
		}
		// Defensive: never double the suffix. If a user has named their
		// app datasource `myapp_test`, surfacing `myapp_test_test` in the
		// preamble is more confusing than helpful — the runner's own
		// fallback would print the same `myapp_test` we'd return here.
		return reFindNoCase("_test$", base) ? base : base & "_test";
	}

	/**
	 * The datasource name a (comment-stripped) config/settings.cfm sets, or "".
	 * Reads both `set(dataSourceName="name")` and the generated
	 * `set(dataSourceName=env("WHEELS_DATASOURCE", "name"))`, with single or double
	 * quotes as CFML allows (each value's quotes must match, #3952); for the env() form the
	 * variable's value in .env wins over the default, as it does at runtime. The
	 * process environment is not consulted: it can differ from the app server's.
	 */
	public string function $settingsDataSourceName(required string settingsContent) {
		// Two patterns rather than one with an optional env( group: every group in
		// each always takes part in the match, so the subexpression arrays line up.
		// Capture groups: \1 and \3 are the quotes (backreferenced so each pair
		// matches). In m.match (whole match first) the variable name is [3] and
		// the default is [5].
		var m = reFindNoCase("\bdataSourceName\b\s*=\s*env\s*\(\s*([""'])([A-Za-z_][A-Za-z0-9_]*)\1\s*,\s*([""'])([^""']*)\3", arguments.settingsContent, 1, true);
		if (m.pos[1] > 0) {
			var envKey = m.match[3];
			var name = trim(m.match[5]);
			var envFile = variables.projectRoot & "/.env";
			if (fileExists(envFile)) {
				// Read the value the way the app's Application.cfc loadEnvFile() does:
				// skip blank and # lines, split on the first "=", strip one pair of
				// matching quotes, and let the last line for the key win.
				for (var line in listToArray(fileRead(envFile), chr(10))) {
					line = trim(line);
					if (!len(line) || left(line, 1) == "##" || !find("=", line) || compareNoCase(trim(listFirst(line, "=")), envKey) != 0) {
						continue;
					}
					var value = trim(listRest(line, "="));
					if (len(value) >= 2 && ((left(value, 1) == '"' && right(value, 1) == '"') || (left(value, 1) == "'" && right(value, 1) == "'"))) {
						value = mid(value, 2, len(value) - 2);
					}
					if (len(value)) {
						name = value;
					}
				}
			}
			return name;
		}
		m = reFindNoCase("\bdataSourceName\b\s*=\s*([""'])([^""']*)\1", arguments.settingsContent, 1, true);
		return m.pos[1] > 0 ? trim(m.match[3]) : "";
	}

	/**
	 * Resolve the URL base path the app is mounted under, for the test-runner
	 * request. Precedence (issue #3026): an explicit value (the --base-path
	 * flag) wins; otherwise the WHEELS_SUBPATH environment variable; otherwise
	 * a `set(subpath="...")` call scanned out of config/settings.cfm (CFML
	 * comments stripped first — Anti-Pattern 14). Root-mounted apps resolve to
	 * "". The returned value is normalized (leading slash, no trailing slash)
	 * so callers can prefix it directly onto the runner path.
	 */
	public string function $resolveTestBasePath(string explicit = "") {
		// 1. Explicit flag wins over any derivation.
		if (len(trim(arguments.explicit))) {
			return $normalizeBasePath(arguments.explicit);
		}

		// 2. WHEELS_SUBPATH environment variable — mirrors how the framework
		//    reads it in $resolveFrameworkPaths()/$get("subpath").
		try {
			var envValue = createObject("java", "java.lang.System").getenv("WHEELS_SUBPATH");
			if (!isNull(envValue) && len(trim(envValue))) {
				return $normalizeBasePath(envValue);
			}
		} catch (any e) {}

		// 3. set(subpath="...") in config/settings.cfm. Strip comments first so a
		//    commented-out call can't false-match (Anti-Pattern 14). The word
		//    boundary keeps `coreTestSubpath`-style siblings from matching.
		var settingsFile = variables.projectRoot & "/config/settings.cfm";
		if (fileExists(settingsFile)) {
			var settingsContent = stripCfmlComments(fileRead(settingsFile));
			var settingsMatch = reFindNoCase('\bsubpath\b\s*=\s*"([^"]*)"', settingsContent, 1, true);
			if (arrayLen(settingsMatch.match) > 1 && len(trim(settingsMatch.match[2]))) {
				return $normalizeBasePath(settingsMatch.match[2]);
			}
		}

		return "";
	}

	/**
	 * Normalize a URL base path to a leading slash with no trailing slash,
	 * mirroring the framework's $resolveFrameworkPaths() in
	 * vendor/wheels/Global.cfc. Empty/whitespace input and a bare root slash
	 * both resolve to "" (root mount — no prefix to add).
	 */
	public string function $normalizeBasePath(required string raw) {
		var normalized = trim(arguments.raw);
		if (!len(normalized)) {
			return "";
		}
		if (left(normalized, 1) != "/") {
			normalized = "/" & normalized;
		}
		// Strip trailing slash(es). Guard the Len > 1 floor so we never call
		// Left(str, 0), which crashes Lucee 7 (CLAUDE.md cross-engine invariant 8).
		while (len(normalized) > 1 && right(normalized, 1) == "/") {
			normalized = left(normalized, len(normalized) - 1);
		}
		// A bare "/" means the app is at the server root — no prefix.
		return normalized == "/" ? "" : normalized;
	}

	/**
	 * Build the test-runner request path, prefixed by the (normalized) base
	 * path. Core tests hit /wheels/core/tests; app tests hit /wheels/app/tests.
	 * issue #3026.
	 */
	public string function $buildTestRunnerPath(boolean coreTests = false, string basePath = "") {
		var prefix = $normalizeBasePath(arguments.basePath);
		return prefix & (arguments.coreTests ? "/wheels/core/tests" : "/wheels/app/tests");
	}

	/**
	 * Append the shard query parameters to a test-runner URL (core and app share
	 * the contract). Public `$`-prefixed so specs can test the URL without a live
	 * server; hidden from MCP by the structural `$`-prefix sweep.
	 */
	public string function $appendTestShardParams(
		required string url,
		boolean shardRequested = false,
		numeric shardCount = 1,
		numeric shardIndex = 1,
		boolean shardWeights = false
	) {
		if (!arguments.shardRequested) {
			return arguments.url;
		}
		local.rv = arguments.url & "&shards=" & arguments.shardCount & "&shard=" & arguments.shardIndex;
		if (arguments.shardWeights) {
			local.rv &= "&shardWeightsFile=1";
		}
		return local.rv;
	}

	/**
	 * Append `sqlCounts=true` to a test-runner URL when `--sql-counts` was given:
	 * the run then counts the SQL statements the model layer sends in each spec.
	 * Public `$`-prefixed so specs can test the URL without a live server.
	 */
	public string function $appendTestSqlCountsParam(required string testUrl, boolean sqlCounts = false) {
		return arguments.sqlCounts ? arguments.testUrl & "&sqlCounts=true" : arguments.testUrl;
	}

	/**
	 * Build a `?reload=true` request for THIS project's own server. Every
	 * caller (reload, console /reload, wheels test) runs only after
	 * $requireOwnRunningServer(), so the password never goes to a server
	 * that has not been verified as this project's.
	 *
	 * The password travels in the X-Wheels-Reload-Password header, keeping it
	 * out of the URL and so out of access and proxy logs. An app whose
	 * public/Application.cfc predates header support only reads
	 * ?password=, so for those the password goes in the query string (still
	 * only to the verified server) with a notice on how to upgrade.
	 *
	 * Public ONLY so ReloadCommandSpec can unit-test the transport choice
	 * (same carve-out as $evaluateReloadResponse).
	 */
	public struct function $buildReloadRequest(required string baseUrl, required string password) {
		var reloadRequest = {
			requestUrl = arguments.baseUrl & (find("?", arguments.baseUrl) ? "&" : "?") & "reload=true",
			headers = {}
		};
		if (!len(arguments.password)) {
			return reloadRequest;
		}
		if (reFind("[^\x20-\x7E]", arguments.password)) {
			// An HTTP header carries only Latin-1 on the wire, so a password
			// with other characters would arrive mangled and be refused. The
			// server also accepts ?password=, so send it that way, still only to
			// the verified server.
			reloadRequest.requestUrl &= "&password=" & urlEncodedFormat(arguments.password);
			out("Note: the reload password contains characters an HTTP header cannot carry, so it was sent in the URL. Use a password of plain ASCII characters to keep it out of server logs.", "yellow");
		} else if ($appReadsReloadPasswordHeader()) {
			reloadRequest.headers["X-Wheels-Reload-Password"] = arguments.password;
		} else {
			reloadRequest.requestUrl &= "&password=" & urlEncodedFormat(arguments.password);
			out("Note: this app's public/Application.cfc does not accept the reload password in a header, so it was sent in the URL. Update public/Application.cfc from the current Wheels template to keep the password out of server logs.", "yellow");
		}
		return reloadRequest;
	}

	/**
	 * Does this project's public/Application.cfc map the
	 * X-Wheels-Reload-Password header onto url.password? Comments are
	 * stripped first so a commented-out mention does not count.
	 */
	private boolean function $appReadsReloadPasswordHeader() {
		var appCfc = variables.projectRoot & "/public/Application.cfc";
		if (!fileExists(appCfc)) {
			return false;
		}
		return findNoCase("cgi.http_x_wheels_reload_password", stripCfmlComments(fileRead(appCfc))) > 0;
	}

	/**
	 * Restart the isolated `_wheelsTest` application scope before an app test
	 * run. See runTests() for the why (RETEST-2461 B).
	 *
	 * Hitting the test-runner path with `?reload=true&password=...` routes the
	 * request to the `_wheelsTest` scope (the path matches testcontext.cfm's
	 * `/wheels/app/tests` haystack) and the framework's reload gate calls
	 * applicationStop() there, then `location()`-redirects — so a successful
	 * restart answers HTTP 302 and the next suite request boots the scope fresh.
	 *
	 * Best-effort: when no reload password is configured the gate fails closed
	 * and the warm (possibly stale) scope is reused. We surface a note but never
	 * block the run on a reload.
	 *
	 * Public ONLY so TestCommandSpec can unit-test the 302-vs-fallthrough
	 * contract against a stub server (same carve-out as $evaluateReloadResponse).
	 */
	public boolean function $reloadTestApplication(required numeric serverPort, required string testPath) {
		var password = detectReloadPassword();
		if (!len(password)) {
			return false;
		}
		var reloadRequest = $buildReloadRequest("#$serverUrlBase(serverPort)##testPath#", password);
		var reloadState = { statusCode = 0 };
		try {
			reloadState = makeHttpRequestWithStatus(
				requestUrl = reloadRequest.requestUrl,
				followRedirects = false,
				headers = reloadRequest.headers
			);
		} catch (any e) {
			out("Note: could not reload the isolated test application (#e.message#).", "yellow");
			return false;
		}
		if (reloadState.statusCode == 302) {
			return true;
		}
		out("Note: the isolated test application was not reloaded (HTTP #reloadState.statusCode#); the run may use cached routes.", "yellow");
		return false;
	}

	/**
	 * Check if a port is responding to HTTP requests
	 */
	private boolean function isPortOpen(required numeric port) {
		// The loopback address the unverified request path will use
		// ($serverOrigin), never "localhost" (GHSA-x3cm-2j3q-jgg4).
		try {
			var socket = createObject("java", "java.net.Socket");
			socket.init();
			var address = createObject("java", "java.net.InetSocketAddress").init($serverHost(arguments.port), javacast("int", arguments.port));
			socket.connect(address, javacast("int", 1000));
			socket.close();
			return true;
		} catch (any e) {
			return false;
		}
	}

	/**
	 * Parse a /wheels/cli? JSON response and surface framework errors.
	 *
	 * The framework's `vendor/wheels/public/views/cli.cfm` endpoint returns
	 * HTTP 200 even when a command fails internally — it sets `success: false`
	 * with the error in `messages` (or `message`). Without surfacing those,
	 * the CLI silently reports "completed" while the underlying op crashed
	 * (e.g. JDBC class not loaded). See issue #2315.
	 *
	 * Behaviour:
	 *   - Returns the parsed struct on `success: true` (or no `success` key).
	 *   - Throws `Wheels.Cli.CommandFailed` with the framework's message
	 *     payload when `success: false`.
	 *   - Throws `Wheels.Cli.UnparseableResponse` when the body isn't JSON
	 *     (typically an HTML error page from a server-side exception).
	 */
	private struct function parseCliResponse(required string httpResult, required string operationLabel) {
		var result = "";
		try {
			result = deserializeJSON(arguments.httpResult);
		} catch (any jsonErr) {
			var detail = reFindNoCase("<html", arguments.httpResult)
				? "Server returned an HTML error page (first 500 chars): " & left(arguments.httpResult, 500)
				: "Raw response (first 500 chars): " & left(arguments.httpResult, 500);
			throw(
				type    = "Wheels.Cli.UnparseableResponse",
				message = "#arguments.operationLabel# returned an unparseable response.",
				detail  = detail
			);
		}

		if (!isStruct(result)) {
			throw(
				type    = "Wheels.Cli.UnparseableResponse",
				message = "#arguments.operationLabel# returned a non-object response.",
				detail  = "Got: " & serializeJSON(result)
			);
		}

		if (structKeyExists(result, "success") && !result.success) {
			var errMsg = "";
			if (structKeyExists(result, "messages") && len(result.messages)) {
				errMsg = result.messages;
			} else if (structKeyExists(result, "message") && len(result.message)) {
				errMsg = result.message;
			} else {
				errMsg = "framework returned success:false with no message";
			}
			throw(
				type    = "Wheels.Cli.CommandFailed",
				message = "#arguments.operationLabel# failed: #errMsg#",
				detail  = serializeJSON(result)
			);
		}

		return result;
	}

	/**
	 * @readTimeout Milliseconds to wait for the response. Defaults to the
	 *              request/response bridge budget; long-running callers such as
	 *              `wheels test` pass their own (issue #3352).
	 */
	private string function makeHttpRequest(required string requestUrl, numeric readTimeout = 120000) {
		return makeHttpRequestWithStatus(requestUrl = arguments.requestUrl, readTimeout = arguments.readTimeout).body;
	}

	/**
	 * GET `requestUrl` and return BOTH the final status code and the body:
	 * `{statusCode: numeric, body: string}`. Callers that need to act on the
	 * HTTP status (reload's 302-vs-200 contract, #3059) use this directly;
	 * everything else keeps the body-only makeHttpRequest() wrapper above.
	 *
	 * `followRedirects=false` surfaces the raw 3xx instead of the post-
	 * redirect response — required by reload(), where following the
	 * success-redirect would make a real reload (302 -> 200 at `/`)
	 * indistinguishable from the wrong-password page render (200).
	 */
	private struct function makeHttpRequestWithStatus(
		required string requestUrl,
		boolean followRedirects = true,
		numeric readTimeout = 120000,
		struct headers = {}
	) {
		var result = $httpExchange(
			requestUrl = arguments.requestUrl,
			headers = arguments.headers,
			followRedirects = arguments.followRedirects,
			readTimeout = arguments.readTimeout
		);
		return {statusCode = result.statusCode, body = trim(result.body)};
	}

	/**
	 * POST to a /wheels/cli bridge URL. State-changing bridge commands
	 * (migrate, seed, forget/pretend, rename-system-tables, ...) require
	 * POST + the reload password — the framework rejects them over GET so
	 * they cannot be CSRF-fired from a browser. The password is
	 * auto-detected from .env / config/settings.cfm and sent as a form
	 * field to keep it out of the URL and access logs.
	 */
	private string function makeBridgePost(required string requestUrl) {
		var result = $httpExchange(
			requestUrl = arguments.requestUrl,
			method = "POST",
			headers = {"Content-Type": "application/x-www-form-urlencoded"},
			body = "password=" & urlEncodedFormat(detectReloadPassword())
		);
		return trim(result.body);
	}

	/**
	 * Make an HTTP POST request with a JSON body and return the response
	 */
	private string function makeHttpPost(required string requestUrl, required string body) {
		var result = $httpExchange(
			requestUrl = arguments.requestUrl,
			method = "POST",
			headers = {"Content-Type": "application/json"},
			body = arguments.body,
			readTimeout = 30000
		);
		return trim(result.body);
	}

	/**
	 * The one HTTP transport the CLI uses to talk to the dev server.
	 *
	 * A raw socket, so the connection the request travels on is one the CLI
	 * controls (GHSA-x3cm-2j3q-jgg4). When the port belongs to a server
	 * verified as this project's ($recordVerifiedServer), the CLI first
	 * checks, on THIS connection, that the server's own pid accepted it
	 * (ServerRegistry.peerHeldBy), and only then writes the request and any
	 * secret in it. A connection accepted by anything else, including a
	 * process owned by another OS user that lsof cannot see, never receives
	 * a byte, and the command fails closed with Wheels.ServerNotOwned.
	 *
	 * Returns {statusCode, body, headers}. HTTP/1.1 with Connection: close;
	 * handles Content-Length, chunked and read-to-EOF bodies, and follows
	 * same-origin redirects when followRedirects is true.
	 */
	public struct function $httpExchange(
		required string requestUrl,
		string method = "GET",
		struct headers = {},
		string body = "",
		boolean followRedirects = true,
		numeric readTimeout = 120000,
		numeric redirectsLeft = 5,
		boolean skipChallenge = false
	) {
		var uri = createObject("java", "java.net.URI").init(arguments.requestUrl);
		var host = replace(replace(uri.getHost(), "[", ""), "]", "");
		var port = uri.getPort() > 0 ? uri.getPort() : 80;
		var target = (len(uri.getRawPath()) ? uri.getRawPath() : "/") & (isNull(uri.getRawQuery()) ? "" : "?" & uri.getRawQuery());

		var verified = structKeyExists(variables, "verifiedServers") && structKeyExists(variables.verifiedServers, port)
			? variables.verifiedServers[port]
			: {};
		var candidates = [host];
		if (structCount(verified)) {
			for (var h in verified.hosts) {
				if (!arrayFindNoCase(candidates, h)) arrayAppend(candidates, h);
			}
		}

		var sock = "";
		var lastError = "";
		for (var candidate in candidates) {
			try {
				sock = createObject("java", "java.net.Socket").init();
				sock.connect(createObject("java", "java.net.InetSocketAddress").init(candidate, javaCast("int", port)), javaCast("int", 5000));
				host = candidate;
				break;
			} catch (any e) {
				lastError = e.message;
				sock = "";
			}
		}
		if (isSimpleValue(sock)) {
			throw(type = "Wheels.HttpConnectFailed", message = "Could not connect to #$urlHost(host)#:#port#: #lastError#");
		}

		try {
			sock.setSoTimeout(javaCast("int", arguments.readTimeout));
			if (structCount(verified)) {
				var proof = $proveConnection(sock, port, verified, host, arguments.skipChallenge);
				if (proof == "reconnect") {
					// The challenge answer closed the connection (an older
					// framework): prove a fresh one the way it always was.
					try { sock.close(); } catch (any e) {}
					var retryArgs = duplicate(arguments);
					retryArgs.skipChallenge = true;
					return $httpExchange(argumentCollection = retryArgs);
				}
			}

			var crlf = chr(13) & chr(10);
			var bodyBytes = charsetDecode(arguments.body, "utf-8");
			var head = uCase(arguments.method) & " " & target & " HTTP/1.1" & crlf
				& "Host: " & $urlHost(host) & ":" & port & crlf
				& "User-Agent: wheels-cli" & crlf
				& "Accept: */*" & crlf
				& "Connection: close" & crlf;
			for (var headerName in arguments.headers) {
				head &= headerName & ": " & arguments.headers[headerName] & crlf;
			}
			if (len(bodyBytes) || uCase(arguments.method) == "POST") {
				head &= "Content-Length: " & len(bodyBytes) & crlf;
			}
			head &= crlf;
			var outStream = sock.getOutputStream();
			outStream.write(charsetDecode(head, "iso-8859-1"));
			if (len(bodyBytes)) outStream.write(bodyBytes);
			outStream.flush();

			var response = $readHttpResponse(sock.getInputStream(), uCase(arguments.method) == "HEAD");
		} finally {
			try { sock.close(); } catch (any e) {}
		}

		if (
			arguments.followRedirects
			&& arguments.redirectsLeft > 0
			&& listFind("301,302,303,307,308", response.statusCode)
			&& structKeyExists(response.headers, "location")
		) {
			var next = uri.resolve(response.headers.location);
			var nextHost = replace(replace(isNull(next.getHost()) ? "" : next.getHost(), "[", ""), "]", "");
			var nextPort = next.getPort() > 0 ? next.getPort() : 80;
			// Same origin only: a redirect must not carry the CLI (or a
			// secret) to another server.
			if (nextPort == port && (nextHost == host || arrayFindNoCase(candidates, nextHost))) {
				var keepBody = listFind("307,308", response.statusCode) > 0;
				return $httpExchange(
					requestUrl = "http://" & $urlHost(host) & ":" & port & next.getRawPath() & (isNull(next.getRawQuery()) ? "" : "?" & next.getRawQuery()),
					method = keepBody ? arguments.method : "GET",
					headers = keepBody ? arguments.headers : {},
					body = keepBody ? arguments.body : "",
					followRedirects = true,
					readTimeout = arguments.readTimeout,
					redirectsLeft = arguments.redirectsLeft - 1
				);
			}
		}
		return response;
	}

	/**
	 * Fail closed unless process `pid` holds the server end of `sock`.
	 * The server may not have accept()ed yet, so poll briefly.
	 */
	private void function $assertPeerIsServer(required any sock, required numeric port, required string pid, required string host) {
		var registry = getService("serverRegistry");
		var clientPort = arguments.sock.getLocalPort();
		var verdict = "no";
		var deadline = getTickCount() + 3000;
		while (true) {
			verdict = registry.peerHeldBy(arguments.pid, arguments.port, clientPort);
			if (verdict != "no" || getTickCount() > deadline) break;
			sleep(50);
		}
		if (verdict == "yes") return;
		try { arguments.sock.close(); } catch (any e) {}
		throw(
			type = "Wheels.ServerNotOwned",
			message = verdict == "unknown"
				? "Wheels could not verify which process accepted its connection to #$urlHost(arguments.host)#:#arguments.port#, so it sent nothing."
				: "The connection to #$urlHost(arguments.host)#:#arguments.port# was accepted by a process other than this project's server (pid #arguments.pid#), so Wheels sent nothing. Another program is listening on that port; stop it, or restart this project's server with: wheels start."
		);
	}

	/**
	 * Prove that this project's server holds the connection `sock`, before
	 * anything is written on it. Returns "proven", or "reconnect" when the
	 * caller must retry on a fresh connection; throws Wheels.ServerNotOwned
	 * otherwise.
	 *
	 * With a per-start token (#3769), the server answers the connection
	 * challenge on this very connection. A right answer proves it with no OS
	 * introspection at all; a wrong one fails closed. When the server can't
	 * answer (a framework without the challenge, a bridge that is off), the
	 * CLI falls back to today's proof, the OS peer check, so a forced
	 * "can't answer" never gets an attacker more than that check allows. A
	 * server whose listener the OS could not see (challengeRequired) has no
	 * such fallback: $assertPeerIsServer() refuses it.
	 */
	private string function $proveConnection(
		required any sock,
		required numeric port,
		required struct verified,
		required string host,
		boolean skipChallenge = false
	) {
		if (!arguments.skipChallenge && len(arguments.verified.token ?: "")) {
			var outcome = $challengeConnection(arguments.sock, arguments.host, arguments.port, arguments.verified.token);
			if (outcome.state == "valid") return "proven";
			if (outcome.state == "invalid") {
				try { arguments.sock.close(); } catch (any e) {}
				throw(
					type = "Wheels.ServerNotOwned",
					message = "The server on #$urlHost(arguments.host)#:#arguments.port# answered the connection check with the wrong proof, so Wheels sent nothing. Another program may be answering on that port, or the server was restarted without wheels start. Restart this project's server with: wheels start."
				);
			}
			if (!outcome.reusable) return "reconnect";
		}
		$assertPeerIsServer(arguments.sock, arguments.port, arguments.verified.pid, arguments.host);
		return "proven";
	}

	/**
	 * Run the connection challenge on `sock` (keep-alive; the request carries
	 * no secret): `{state, reusable}`. state is "valid" (the MAC matches this
	 * connection), "invalid" (a MAC that does not), or "unavailable" (no MAC:
	 * any other answer); reusable says whether the next request can follow
	 * on the same connection.
	 */
	private struct function $challengeConnection(
		required any sock,
		required string host,
		required numeric port,
		required string token
	) {
		var challenge = new services.ServerChallenge();
		var nonce = challenge.newSecret();
		var crlf = chr(13) & chr(10);
		var head = "GET /wheels/cli?command=cliChallenge&v=1&nonce=" & nonce & " HTTP/1.1" & crlf
			& "Host: " & $urlHost(arguments.host) & ":" & arguments.port & crlf
			& "User-Agent: wheels-cli" & crlf
			& "Accept: application/json" & crlf
			& "Connection: keep-alive" & crlf & crlf;
		var previousTimeout = arguments.sock.getSoTimeout();
		var response = {};
		try {
			// A server that neither frames nor closes its answer must not
			// stall the command for the full request timeout.
			arguments.sock.setSoTimeout(javaCast("int", 10000));
			var outStream = arguments.sock.getOutputStream();
			outStream.write(charsetDecode(head, "iso-8859-1"));
			outStream.flush();
			response = $readHttpResponse(arguments.sock.getInputStream());
			arguments.sock.setSoTimeout(javaCast("int", previousTimeout));
		} catch (any e) {
			return {state: "unavailable", reusable: false};
		}
		var framed = structKeyExists(response.headers, "content-length")
			|| findNoCase("chunked", response.headers["transfer-encoding"] ?: "");
		var reusable = framed && !findNoCase("close", response.headers["connection"] ?: "");
		var answer = {};
		if (response.statusCode == 200 && isJSON(response.body)) {
			try {
				answer = deserializeJSON(response.body);
			} catch (any e) {}
		}
		if (!isStruct(answer) || !structKeyExists(answer, "mac") || !isSimpleValue(answer.mac)) {
			return {state: "unavailable", reusable: reusable};
		}
		var expected = challenge.expectedMac(arguments.token, nonce, arguments.sock);
		return {state: challenge.macsMatch(expected, answer.mac) ? "valid" : "invalid", reusable: reusable};
	}

	/**
	 * Parse an HTTP/1.x response from `input` into {statusCode, body, headers}.
	 * Interim 1xx responses (100 Continue, 102, 103) are skipped to the final
	 * one. A response cut short (EOF before the headers end, before
	 * Content-Length bytes, or before the last chunk) throws
	 * Wheels.HttpResponseTruncated instead of returning a partial body that
	 * could read as success.
	 */
	private struct function $readHttpResponse(required any input, boolean headOnly = false) {
		var stream = createObject("java", "java.io.BufferedInputStream").init(arguments.input);
		stream.mark(1);
		if (stream.read() == -1) {
			throw(type = "Wheels.HttpNoResponse", message = "The server closed the connection without sending any response.");
		}
		stream.reset();
		var statusCode = 0;
		var headers = {};
		while (true) {
			var statusLine = $readHttpLine(stream);
			if (!reFind("^HTTP/\d(\.\d)? \d{3}", statusLine)) {
				throw(type = "Wheels.HttpResponseInvalid", message = "The server sent an invalid HTTP status line: " & left(statusLine, 80));
			}
			statusCode = val(listGetAt(statusLine, 2, " "));
			headers = {};
			while (true) {
				var line = $readHttpLine(stream);
				if (!len(line)) break;
				var colon = find(":", line);
				if (colon > 1) headers[lCase(trim(left(line, colon - 1)))] = trim(mid(line, colon + 1, len(line)));
			}
			if (statusCode < 100 || statusCode >= 200 || statusCode == 101) break;
		}

		var bytes = createObject("java", "java.io.ByteArrayOutputStream").init();
		var noBody = arguments.headOnly || statusCode == 204 || statusCode == 304 || statusCode == 101;
		if (!noBody) {
			if (findNoCase("chunked", headers["transfer-encoding"] ?: "")) {
				while (true) {
					var sizeText = trim(listFirst($readHttpLine(stream) & ";", ";"));
					if (!reFind("^[0-9A-Fa-f]+$", sizeText)) {
						throw(type = "Wheels.HttpResponseInvalid", message = "The server sent an invalid chunk size: " & left(sizeText, 40));
					}
					var size = inputBaseN(sizeText, 16);
					if (size == 0) {
						// Trailer section, ended by an empty line.
						while (len($readHttpLine(stream))) {}
						break;
					}
					bytes.write($readExactly(stream, size));
					if (len($readHttpLine(stream))) {
						throw(type = "Wheels.HttpResponseInvalid", message = "The server sent a chunk without its terminating CRLF.");
					}
				}
			} else if (structKeyExists(headers, "content-length")) {
				if (!reFind("^\d+$", headers["content-length"])) {
					throw(type = "Wheels.HttpResponseInvalid", message = "The server sent an invalid Content-Length: " & headers["content-length"]);
				}
				bytes.write($readExactly(stream, val(headers["content-length"])));
			} else {
				bytes.write(stream.readAllBytes());
			}
		}
		return {statusCode = statusCode, body = bytes.toString("UTF-8"), headers = headers};
	}

	/** Exactly `count` bytes, or Wheels.HttpResponseTruncated. */
	private any function $readExactly(required any stream, required numeric count) {
		var data = arguments.stream.readNBytes(javaCast("int", arguments.count));
		if (arrayLen(data) < arguments.count) {
			throw(
				type = "Wheels.HttpResponseTruncated",
				message = "The server closed the connection after #arrayLen(data)# of #arguments.count# bytes; the response is incomplete."
			);
		}
		return data;
	}

	/**
	 * One CRLF- (or LF-) terminated line, without the terminator. EOF before
	 * the terminator means the response was cut short.
	 */
	private string function $readHttpLine(required any stream) {
		var sb = createObject("java", "java.lang.StringBuilder").init();
		while (true) {
			var b = arguments.stream.read();
			if (b == -1) {
				throw(type = "Wheels.HttpResponseTruncated", message = "The server closed the connection in the middle of the response headers or chunk framing.");
			}
			if (b == 10) break;
			if (b != 13) sb.append(chr(b));
		}
		return sb.toString();
	}

	/**
	 * Get or create a service instance (lazy-loaded with constructor wiring)
	 */
	private any function getService(required string name) {
		if (!structKeyExists(variables.services, name)) {
			switch (name) {
				case "helpers":
					variables.services.helpers = new services.Helpers();
					break;
				case "templates":
					variables.services.templates = new services.Templates(
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot,
						moduleRoot = variables.moduleRoot
					);
					break;
				case "codegen":
					variables.services.codegen = new services.CodeGen(
						templateService = getService("templates"),
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot
					);
					break;
				case "scaffold":
					variables.services.scaffold = new services.Scaffold(
						codeGenService = getService("codegen"),
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot,
						moduleRoot = variables.moduleRoot
					);
					break;
				case "analysis":
					variables.services.analysis = new services.Analysis(
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot
					);
					break;
				case "destroy":
					variables.services.destroy = new services.Destroy(
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot,
						moduleRoot = variables.moduleRoot
					);
					break;
				case "doctor":
					variables.services.doctor = new services.Doctor(
						projectRoot = variables.projectRoot,
						installedModuleRoot = variables.moduleRoot
					);
					break;
				case "stats":
					variables.services.stats = new services.Stats(
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot
					);
					break;
				case "admin":
					variables.services.admin = new services.Admin(
						helpers = getService("helpers"),
						projectRoot = variables.projectRoot,
						moduleRoot = variables.moduleRoot
					);
					break;
				case "serverRegistry":
					variables.services.serverRegistry = new services.ServerRegistry(
						lucliHome = $resolveLucliHome()
					);
					break;
				case "portProbe":
					variables.services.portProbe = new services.PortProbe();
					break;
				default:
					throw("Unknown service: #name#");
			}
		}
		return variables.services[name];
	}

	/** ensureDirectory() for generator output: refuses a directory that resolves outside the project. */
	private void function $ensureProjectDirectory(required string path) {
		new services.GeneratorPaths().ensureDirectoryInside(variables.projectRoot, arguments.path);
	}

	/**
	 * Ensure a directory exists, creating it if necessary
	 */
	private void function ensureDirectory(required string path) {
		if (!directoryExists(path)) {
			directoryCreate(path, true);
		}
	}

	/**
	 * Capitalize the first letter of a string
	 */
	private string function capitalize(required string str) {
		return uCase(left(str, 1)) & mid(str, 2, len(str) - 1);
	}

	/**
	 * Print a "create" action line with green formatting.
	 *
	 * When a tracking session is active (started by scaffoldNewApp via
	 * `variables.$createdPathTracker`), duplicate emissions of the same path
	 * are suppressed and surfaced as a verbose() diagnostic instead. This is
	 * defense-in-depth for issue #2311 — the original duplicate
	 * "create blog/Application.cfc" line was a side effect of the
	 * copyTemplateDir() recursion bug fixed in #2342, but if any future
	 * regression re-emits a path twice, users see one cosmetic line rather
	 * than a confusing duplicate. Generator commands (which don't open a
	 * tracking session) emit unconditionally.
	 */
	private void function printCreated(required string path) {
		// Dry run: the caller prints one authoritative "Would write" list after
		// dispatch, so the per-file `create` lines here would duplicate it — and
		// worse, they read as though the files were actually written. This is the
		// single choke point for every generator, so gating here covers all 30
		// call sites at once.
		if ($isDryRun()) {
			return;
		}
		if (structKeyExists(variables, "$createdPathTracker")) {
			if (structKeyExists(variables.$createdPathTracker, arguments.path)) {
				verbose("printCreated: duplicate emit suppressed for #arguments.path#");
				return;
			}
			variables.$createdPathTracker[arguments.path] = true;
		}
		out("  create  #path#", "green");
	}

	/**
	 * True while `wheels generate --dry-run` is suppressing writes. Writes are
	 * intercepted in Templates.cfc / Scaffold.cfc and their destinations
	 * collected on the request, so any output that implies a file already
	 * exists must check this.
	 */
	private boolean function $isDryRun() {
		return request.$wheelsGenerateDryRun ?: false;
	}

	/**
	 * Extract the value after the first '=' in a --key=value argument.
	 * Unlike listRest(arg, "="), this preserves '=' characters in the value.
	 */
	private string function valueAfterEquals(required string arg) {
		var pos = find("=", arg);
		if (pos == 0) return "";
		return mid(arg, pos + 1, len(arg));
	}

	// ── Browser Testing ─────────────────────────────

	private string function browserInstall(array args = []) {
		var force = false;
		var browserName = "chromium";

		for (var i = 2; i <= arrayLen(args); i++) {
			var arg = args[i];
			if (arg == "--force") {
				force = true;
			} else if (reFindNoCase("^--browser=", arg)) {
				browserName = valueAfterEquals(arg);
			}
		}

		var manifestPath = variables.projectRoot & "/vendor/wheels/browser-manifest.json";
		if (!fileExists(manifestPath)) {
			out("browser-manifest.json not found at: #manifestPath#", "red");
			return "";
		}
		var manifest = deserializeJSON(fileRead(manifestPath));

		var installDir = $resolveBrowserInstallDir();
		out("Install directory: #installDir#");
		out("Playwright version: #manifest.playwrightJavaVersion ?: 'unknown'#");
		out("");

		var downloaded = 0;
		var skipped = 0;
		for (var entry in manifest.classpath) {
			var jarPath = installDir & "/lib/" & entry.filename;
			var needsDownload = force;

			if (!fileExists(jarPath)) {
				needsDownload = true;
			} else if (!force) {
				var currentSha = $sha256(jarPath);
				if (currentSha != lCase(entry.sha256)) {
					out("  SHA mismatch: #entry.filename# - re-downloading", "yellow");
					needsDownload = true;
				}
			}

			if (needsDownload) {
				out("  Downloading #entry.filename#...");
				try {
					var parentDir = getDirectoryFromPath(jarPath);
					if (!directoryExists(parentDir)) {
						directoryCreate(parentDir, true);
					}
					cfhttp(
						url=entry.url,
						method="GET",
						getAsBinary="yes",
						timeout=300,
						result="local.httpResponse"
					);
					if (!findNoCase("200", local.httpResponse.statusCode)) {
						out("  FAILED: HTTP #local.httpResponse.statusCode#", "red");
						return "";
					}
					fileWrite(jarPath, local.httpResponse.fileContent);
					var sha = $sha256(jarPath);
					if (sha != lCase(entry.sha256)) {
						out("  FAILED (SHA mismatch)", "red");
						out("    Expected: #lCase(entry.sha256)#", "red");
						out("    Got:      #sha#", "red");
						return "";
					}
					out("  OK: #entry.filename#", "green");
					downloaded++;
				} catch (any e) {
					out("  FAILED: #e.message#", "red");
					return "";
				}
			} else {
				out("  #entry.filename#", "green");
				skipped++;
			}
		}

		out("");
		out("JARs: #downloaded# downloaded, #skipped# up-to-date");
		out("");
		out("Installing #browserName# browser binaries...");

		var classpath = $browserClasspath(installDir, manifest);

		var install = $browserRunProcess(["java", "-cp", classpath, "com.microsoft.playwright.CLI", "install", browserName], 300);
		if (install.timedOut || install.exitCode != 0) {
			out("Browser install FAILED", "red");
			out(install.timedOut ? "Playwright's install didn't finish within 300 seconds and was stopped." : trim(install.output), "red");
			throw(type = "Wheels.BrowserSetupFailed", message = "wheels browser setup: installing the #browserName# binaries failed. See the output above.");
		}
		out("Browser install OK", "green");

		return $browserFinishSetup(classpath, browserName);
	}

	/**
	 * The Java classpath for the Playwright jars in `installDir`, joined with
	 * the platform's separator (`:` on macOS and Linux, `;` on Windows).
	 * Public so specs can check it.
	 */
	public string function $browserClasspath(required string installDir, required struct manifest) {
		var jars = [];
		for (var entry in arguments.manifest.classpath) {
			arrayAppend(jars, arguments.installDir & "/lib/" & entry.filename);
		}
		return arrayToList(jars, createObject("java", "java.io.File").pathSeparator);
	}

	/**
	 * Launch the browser once and finish `wheels browser setup`: print "ready"
	 * only when the launch worked; otherwise print Playwright's output and the
	 * remedy, then throw so the command exits non-zero. Downloading the
	 * binaries doesn't prove they run: on a bare Linux host the browser can be
	 * missing OS libraries. Public so specs can drive it with a stubbed probe.
	 */
	public string function $browserFinishSetup(required string classpath, required string browserName) {
		out("Launching #arguments.browserName# to check it runs...");
		var probe = $browserLaunchProbe(arguments.classpath, arguments.browserName);
		if (!probe.ok) {
			out("Browser launch FAILED", "red");
			if (probe.timedOut) {
				out("The browser didn't finish starting within #probe.timeoutSeconds# seconds and was stopped.", "red");
			}
			if (len(trim(probe.output))) {
				out(trim(probe.output), "red");
			}
			out("");
			out($browserLaunchRemedy(probe.output, arguments.classpath, arguments.browserName), "yellow");
			throw(type = "Wheels.BrowserSetupFailed", message = "wheels browser setup: #arguments.browserName# is installed but didn't start. See the output above.");
		}
		out("Browser launch OK", "green");
		out("");
		out("Browser testing ready.", "green");
		out("Run: wheels test --filter=browser  (or: wheels browser test)", "green");
		return "";
	}

	private string function browserTest(array args = []) {
		var opts = $browserParseArgs(arguments.args);
		var format = opts.format;
		var verboseOutput = opts.verboseOutput;
		var basePath = opts.basePath;
		var directory = opts.directory;

		// Pre-flight: verify Playwright JARs (throws Wheels.Browser.NotInstalled, exit non-zero, if not set up)
		var manifestPath = variables.projectRoot & "/vendor/wheels/browser-manifest.json";
		$browserVerifyPlaywright(manifestPath);

		out("Running browser tests...", "cyan");
		out("Directory: #directory#");
		out("");

		// The app suite evaluates code and changes state, so it runs only on
		// this project's own verified server, like `wheels test`.
		var serverPort = $requireOwnRunningServer([
			"Browser tests require this project's own server (started with: wheels start)."
		]);
		// Hit the APP test runner (`/wheels/app/tests`), not the framework's
		// core test runner (`/wheels/core/tests`). The latter only knows
		// about specs under `vendor/wheels/tests/specs/`. Apps live under
		// `tests/specs/`, mounted by the app runner. F11.
		//
		// Prefix the subfolder base path (#3026) so browser tests reach the
		// runner on a subpath-mounted app the same way `wheels test` does.
		var resolvedBasePath = $resolveTestBasePath(basePath);
		var runnerPath = $buildTestRunnerPath(false, resolvedBasePath);
		var testUrl = "#$serverUrlBase(serverPort)##runnerPath#?db=sqlite&format=json&directory=#directory#";

		try {
			// same long-running suite over the same 120s-default helper (issue #3352)
			var httpResult = makeHttpRequest(testUrl, $resolveTestTimeout() * 1000);
		} catch (any e) {
			out("Failed to reach test runner at: #testUrl#", "red");
			out("Is the server running? Try: wheels start", "yellow");
			return "";
		}

		if (format == "json") {
			out(httpResult);
			if (isJSON(httpResult)) {
				$throwIfBrowserTestsFailed(deserializeJSON(httpResult));
			}
			return "";
		}

		var parsed = {hasData = false, data = {}};
		try {
			var data = deserializeJSON(httpResult);
			var totalPass = data.totalPass ?: 0;
			var totalFail = data.totalFail ?: 0;
			var totalError = data.totalError ?: 0;

			out("Pass: #totalPass#  Fail: #totalFail#  Error: #totalError#");
			out("");

			var failureCount = $browserPrintFailures(data, verboseOutput);

			$browserPrintSummary(totalFail, totalError, failureCount);

			// Stash after the report flushes. Throwing inside this try
			// would be swallowed by the parse-error catch as
			// "Failed to parse test results".
			parsed.hasData = true;
			parsed.data = data;
		} catch (any e) {
			out("Failed to parse test results: #e.message#", "red");
			if (verboseOutput) {
				out(left(httpResult ?: "", 500));
			}
		}

		// Sole Wheels.TestsFailed site for the text path.
		if (parsed.hasData) {
			$throwIfBrowserTestsFailed(parsed.data);
		}

		return "";
	}

	/**
	 * Parse `wheels browser test` arguments. Defaults to the APP's browser
	 * specs (tests/specs/browser/) — not the framework's internal browser
	 * specs (Onboarding finding F11). Override with `--directory=...`.
	 */
	private struct function $browserParseArgs(required array args) {
		var format = "text";
		var verboseOutput = false;
		var basePath = "";
		var directory = "tests.specs.browser";

		for (var i = 2; i <= arrayLen(arguments.args); i++) {
			var arg = arguments.args[i];
			if (arg == "--verbose" || arg == "-v") {
				verboseOutput = true;
			} else if (reFindNoCase("^--format=", arg)) {
				format = valueAfterEquals(arg);
			} else if (reFindNoCase("^--directory=", arg)) {
				directory = valueAfterEquals(arg);
			} else if (reFindNoCase("^--base-path=", arg)) {
				basePath = valueAfterEquals(arg);
			} else if (!arg.startsWith("--")) {
				directory = arg;
			}
		}

		return {format: format, verboseOutput: verboseOutput, basePath: basePath, directory: directory};
	}

	/**
	 * Pre-flight: verify the Playwright JARs in browser-manifest.json are
	 * present and SHA-matched. Throws Wheels.Browser.NotInstalled (which exits
	 * non-zero) when the manifest is missing or a JAR is absent / SHA-mismatched,
	 * so a scripted `wheels browser test` on an un-set-up host fails instead of
	 * silently exiting 0 (#4409). Returns normally when everything is in place.
	 */
	private void function $browserVerifyPlaywright(required string manifestPath) {
		if (!fileExists(arguments.manifestPath)) {
			$refuse(
				"browser-manifest.json not found at: #arguments.manifestPath#",
				"Wheels.Browser.NotInstalled",
				["Run: wheels browser setup"]
			);
		}
		var manifest = deserializeJSON(fileRead(arguments.manifestPath));
		var installDir = $resolveBrowserInstallDir();

		var allInstalled = true;
		var missingJars = [];
		var mismatchedJars = [];
		for (var entry in manifest.classpath) {
			var jarPath = installDir & "/lib/" & entry.filename;
			if (!fileExists(jarPath)) {
				allInstalled = false;
				arrayAppend(missingJars, entry.filename);
			} else if ($sha256(jarPath) != lCase(entry.sha256)) {
				allInstalled = false;
				arrayAppend(mismatchedJars, entry.filename);
			}
		}

		if (!allInstalled) {
			if (arrayLen(missingJars)) {
				out("Missing: #arrayToList(missingJars, ', ')#", "yellow");
			}
			if (arrayLen(mismatchedJars)) {
				out("SHA mismatch: #arrayToList(mismatchedJars, ', ')#", "yellow");
			}
			$refuse(
				"Playwright not installed.",
				"Wheels.Browser.NotInstalled",
				["Run: wheels browser setup"]
			);
		}
	}

	/**
	 * Print per-spec/suite/bundle failures for a text-format browser run,
	 * returning the total failure count. Recursive walk so nested suites and
	 * suite-level failures (empty specStats but status Failed/Error) surface —
	 * Onboarding F13.
	 */
	private numeric function $browserPrintFailures(required any data, required boolean verboseOutput) {
		var ctx = {failureCount: 0, verbose: arguments.verboseOutput};
		for (var bundle in (arguments.data.bundleStats ?: [])) {
			for (var suite in (bundle.suiteStats ?: [])) {
				$browserWalkSuite(suite, ctx);
			}
			// Bundle-level error (compile error in spec file).
			if (len(bundle.globalException ?: "")) {
				ctx.failureCount++;
				out("  Bundle error: #bundle.name ?: '(unnamed)'#", "red");
				var bg = bundle.globalException;
				var shown = ctx.verbose ? bg : left(bg, 400);
				out("    #shown#", "yellow");
				if (!ctx.verbose && len(bg) > 400) {
					out("    (truncated; pass --verbose for full output)", "yellow");
				}
			}
		}
		return ctx.failureCount;
	}

	/**
	 * Recursively print failures for one suite (and its nested suites),
	 * incrementing the shared ctx.failureCount. ctx is a struct so the shared
	 * counter is visible by reference across recursive calls on Adobe CF.
	 */
	private void function $browserWalkSuite(required any suite, required struct ctx) {
		var specs = arguments.suite.specStats ?: [];
		for (var sp in specs) {
			if (listFindNoCase("Failed,Error", sp.status ?: "")) {
				$browserPrintSpecFailure(sp, arguments.ctx);
			}
		}
		// Suite-level errors (no spec ever ran — e.g. compile error,
		// beforeAll threw, Playwright init blew up).
		if (
			arrayIsEmpty(specs)
			&& listFindNoCase("Failed,Error", arguments.suite.status ?: "")
		) {
			$browserPrintSuiteFailure(arguments.suite, arguments.ctx);
		}
		for (var inner in (arguments.suite.suiteStats ?: [])) {
			$browserWalkSuite(inner, arguments.ctx);
		}
	}

	/**
	 * Print one failed/error spec and bump the shared failure counter.
	 */
	private void function $browserPrintSpecFailure(required any sp, required struct ctx) {
		arguments.ctx.failureCount++;
		out("  #arguments.sp.status ?: ''#: #arguments.sp.name ?: 'unknown'#", "red");
		var msg = arguments.sp.failMessage ?: "";
		if (len(msg)) {
			$browserPrintFailureDetail(msg, arguments.ctx.verbose);
		}
		if (len(arguments.sp.failOrigin ?: "")) {
			out("    at: #arguments.sp.failOrigin#", "yellow");
		}
	}

	/**
	 * Print a suite-level error (no spec ever ran) and bump the shared counter.
	 */
	private void function $browserPrintSuiteFailure(required any suite, required struct ctx) {
		arguments.ctx.failureCount++;
		out("  #arguments.suite.status#: #arguments.suite.name ?: '(unnamed suite)'# (suite-level)", "red");
		var sg = arguments.suite.globalException ?: "";
		if (len(sg)) {
			$browserPrintFailureDetail(sg, arguments.ctx.verbose);
		}
	}

	/**
	 * Print a failure message, truncated to 400 chars unless verbose. Kept as a
	 * helper because the spec-failure and suite-failure paths share this exact
	 * truncate-and-annotate shape.
	 */
	private void function $browserPrintFailureDetail(required string message, required boolean verbose) {
		// Print failMessage by default. Without --verbose truncate to 400
		// chars (enough to see the assertion + selector context). With
		// --verbose dump the whole thing.
		var shown = arguments.verbose ? arguments.message : left(arguments.message, 400);
		out("    #shown#", "yellow");
		if (!arguments.verbose && len(arguments.message) > 400) {
			out("    (truncated; pass --verbose for full output)", "yellow");
		}
	}

	/**
	 * Launch the browser once through Playwright's CLI (a headless screenshot of
	 * about:blank). It counts as running only when the process finished in
	 * time, exited 0 and wrote the screenshot; a timed-out run never counts,
	 * even if a screenshot appeared first. The screenshot is always removed.
	 * Returns {ok, timedOut, timeoutSeconds, output}.
	 */
	public struct function $browserLaunchProbe(required string classpath, required string browserName, numeric timeoutSeconds = 120) {
		var shot = getTempDirectory() & "wheels-browser-probe-" & createUUID() & ".png";
		var rv = {ok: false, timedOut: false, timeoutSeconds: arguments.timeoutSeconds, output: ""};
		try {
			var run = $browserRunProcess(
				["java", "-cp", arguments.classpath, "com.microsoft.playwright.CLI", "screenshot", "--browser", arguments.browserName, "about:blank", shot],
				arguments.timeoutSeconds
			);
			rv.output = run.output;
			rv.timedOut = run.timedOut;
			rv.ok = !run.timedOut && run.exitCode == 0 && fileExists(shot) && getFileInfo(shot).size > 0;
		} finally {
			if (fileExists(shot)) {
				fileDelete(shot);
			}
		}
		return rv;
	}

	/**
	 * Run a command (an argv array, so paths with spaces stay one argument) and
	 * wait at most `timeoutSeconds`. On timeout the process and everything it
	 * started are killed. Output (stdout and stderr together) goes through a
	 * temp file, so a chatty process can't block on a full pipe. Returns
	 * {exitCode, timedOut, output}. Public so specs can check the timeout.
	 */
	public struct function $browserRunProcess(required array argv, required numeric timeoutSeconds) {
		var logFile = getTempDirectory() & "wheels-browser-run-" & createUUID() & ".log";
		var rv = {exitCode: -1, timedOut: false, output: ""};
		try {
			var builder = createObject("java", "java.lang.ProcessBuilder").init(arguments.argv);
			builder.redirectErrorStream(true);
			builder.redirectOutput(createObject("java", "java.io.File").init(logFile));
			var process = builder.start();
			var seconds = createObject("java", "java.util.concurrent.TimeUnit").SECONDS;
			if (process.waitFor(javaCast("long", arguments.timeoutSeconds), seconds)) {
				rv.exitCode = process.exitValue();
			} else {
				rv.timedOut = true;
				$browserKillProcessTree(process);
			}
			rv.output = fileExists(logFile) ? fileRead(logFile) : "";
		} finally {
			if (fileExists(logFile)) {
				fileDelete(logFile);
			}
		}
		return rv;
	}

	/**
	 * Kill a process and every process it started, then wait briefly for it to
	 * go. The parent goes first, so it can't react to a child's death (a shell
	 * would run its next command); the children are listed before that, while
	 * they are still its descendants.
	 */
	private void function $browserKillProcessTree(required any process) {
		var children = arguments.process.descendants().toArray();
		arguments.process.destroyForcibly();
		for (var child in children) {
			child.destroyForcibly();
		}
		arguments.process.waitFor(javaCast("long", 5), createObject("java", "java.util.concurrent.TimeUnit").SECONDS);
	}

	/**
	 * What to do after a failed launch probe. When Playwright reports missing
	 * host libraries (a bare Linux install), print its install-deps command for
	 * this install's classpath; otherwise point at the output above.
	 * Public so specs can check the text.
	 */
	public string function $browserLaunchRemedy(required string output, required string classpath, required string browserName) {
		if (findNoCase("missing dependencies", arguments.output) || findNoCase("install-deps", arguments.output)) {
			return "The browser is installed but the system is missing libraries it needs. On Debian/Ubuntu, install them with:" & chr(10)
				& "  sudo java -cp ""#arguments.classpath#"" com.microsoft.playwright.CLI install-deps #arguments.browserName#" & chr(10)
				& "then run wheels browser setup again.";
		}
		return "The browser was installed but didn't start; see the output above. Run wheels browser setup --force to reinstall, then try again.";
	}

	/**
	 * Print the closing browser-test summary line(s).
	 */
	private void function $browserPrintSummary(required numeric totalFail, required numeric totalError, required numeric failureCount) {
		if (arguments.totalFail == 0 && arguments.totalError == 0) {
			out("All browser tests passed.", "green");
		} else if (arguments.failureCount > 0 && (arguments.totalError + arguments.totalFail) > 0) {
			out("");
			out("If failure messages above don't show selector/Playwright detail,", "yellow");
			out("the BrowserTest spec may need explicit try/catch around .click() /", "yellow");
			out(".fill() to surface Playwright exceptions into failMessage.", "yellow");
		}
	}

	private string function $resolveBrowserInstallDir() {
		var envHome = "";
		try {
			envHome = createObject("java", "java.lang.System")
				.getenv("WHEELS_BROWSER_HOME") ?: "";
		} catch (any e) {}
		if (len(trim(envHome))) return envHome;
		var home = createObject("java", "java.lang.System").getProperty("user.home");
		return home & "/.wheels/browser";
	}

	private string function $sha256(required string filePath) {
		var md = createObject("java", "java.security.MessageDigest")
			.getInstance("SHA-256");
		var digest = md.digest(fileReadBinary(arguments.filePath));
		return lCase(
			createObject("java", "java.util.HexFormat").of().formatHex(digest)
		);
	}

	/**
	 * Simple sprintf-like formatting for fixed-width columns.
	 * Supports %-Ns (left-aligned string) and %Ns (right-aligned string).
	 */
	private string function sprintf(required string format) {
		var result = arguments.format;
		var argIndex = 2;
		// Replace each %... placeholder with the corresponding argument
		while (reFindNoCase("%-?\d+s", result) && argIndex <= structCount(arguments)) {
			var match = reFindNoCase("(%-?)(\d+)s", result, 1, true);
			if (match.pos[1] == 0) break;
			var leftAlign = len(mid(result, match.pos[2], match.len[2])) > 1;
			var width = val(mid(result, match.pos[3], match.len[3]));
			var value = toString(arguments[argIndex]);
			if (leftAlign) {
				value = value & repeatString(" ", max(0, width - len(value)));
			} else {
				value = repeatString(" ", max(0, width - len(value))) & value;
			}
			// Guard: Left(str, 0) throws on Lucee 7 ("parameter 2 cannot be 0")
			var prefix = match.pos[1] > 1 ? left(result, match.pos[1] - 1) : "";
			result = prefix & value & mid(result, match.pos[1] + match.len[1], len(result));
			argIndex++;
		}
		return result;
	}

	/**
	 * Generate a random alphanumeric password for reload protection.
	 */
	private string function generateRandomPassword(numeric length = 16) {
		var chars = "abcdefghijklmnopqrstuvwxyz0123456789";
		var result = "";
		for (var i = 1; i <= arguments.length; i++) {
			result &= mid(chars, randRange(1, len(chars)), 1);
		}
		return result;
	}

	/**
	 * Remove CFML and cfscript comments so static parsers don't pick up
	 * commented-out config calls. Strips:
	 *   - cfscript line comments  // ...
	 *   - cfscript/JS block comments  /* ... *​/
	 *   - CFML tag-style block comments  <!--- ... --->
	 */
	private string function stripCfmlComments(required string source) {
		var result = arguments.source;
		// Tag-style CFML comments. Non-greedy across lines.
		result = reReplace(result, "<!---[\s\S]*?--->", "", "all");
		// /* ... */ block comments. Non-greedy across lines.
		result = reReplace(result, "/\*[\s\S]*?\*/", "", "all");
		// // line comments to end of line.
		result = reReplace(result, "//[^\r\n]*", "", "all");
		return result;
	}

}
