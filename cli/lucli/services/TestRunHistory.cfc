/**
 * Last-run memory for `wheels test`.
 *
 * After every run that returned a report, the CLI records each bundle's
 * outcome in `tests/.wheelstest/last-run.json`:
 *
 *   {
 *     "version": 1,
 *     "updatedAt": "2026-12-15T17:05:00Z",
 *     "bundles": {
 *       "tests.specs.models.UserSpec": {"status": "failed", "duration": 1.234, "ranAt": "2026-12-15T17:05:00Z"}
 *     }
 *   }
 *
 * `status` is passed, failed or errored; `duration` is seconds; `ranAt` is the
 * time of the run that last executed the bundle. A run MERGES into the file:
 * it updates the bundles it ran and keeps what is known about the others, so a
 * filtered or sharded run never erases the rest of the suite.
 *
 * Bundles are keyed by their dotted component path (`bundleStats[].path`,
 * which equals `bundleStats[].name` unless the spec declares a displayName).
 * That is the name the runners discover, select (`onlyBundles` /
 * `firstBundles`, wheels.wheelstest.BundleSelection) and weight
 * (`tests/shard-weights.json`, wheels.wheelstest.ShardRequest) bundles by.
 *
 * The file drives `wheels test --failed`, `--failed-first` and
 * `--write-shard-weights`. No method here talks to the server.
 */
component {

	variables.FILE_VERSION = 1;
	// A dotted component path: at least two segments of letters, digits, _ or -.
	variables.NAME_PATTERN = "^[A-Za-z0-9_\-]+(\.[A-Za-z0-9_\-]+)+$";
	// Same caps as the runner side (BundleSelection / ShardRequest).
	variables.MAX_INLINE_SELECTION = 6000;
	variables.MAX_WEIGHTS_FILE_BYTES = 131072;

	public any function init(required string projectRoot) {
		variables.projectRoot = arguments.projectRoot;
		return this;
	}

	public string function directoryPath() {
		return variables.projectRoot & "/tests/.wheelstest";
	}

	public string function filePath() {
		return directoryPath() & "/last-run.json";
	}

	public string function selectionFilePath() {
		return directoryPath() & "/bundle-selection.json";
	}

	public string function weightsFilePath() {
		return variables.projectRoot & "/tests/shard-weights.json";
	}

	/**
	 * Read the last-run file.
	 *
	 * @return {exists, valid, updatedAt, bundles} - `valid` is false for a file
	 *         that is not the expected JSON; entries that are not a usable
	 *         bundle record are dropped.
	 */
	public struct function read() {
		var rv = {exists = false, valid = false, updatedAt = "", bundles = {}};
		var path = filePath();
		if (!fileExists(path)) {
			return rv;
		}
		rv.exists = true;
		try {
			var raw = fileRead(path, "utf-8");
			if (!isJSON(raw)) {
				return rv;
			}
			var data = deserializeJSON(raw);
			if (!isStruct(data) || !structKeyExists(data, "bundles") || !isStruct(data.bundles)) {
				return rv;
			}
			for (var name in data.bundles) {
				var entry = $cleanEntry(data.bundles[name]);
				if (reFind(variables.NAME_PATTERN, name) && structCount(entry)) {
					rv.bundles[name] = entry;
				}
			}
			if (structKeyExists(data, "updatedAt") && isSimpleValue(data.updatedAt)) {
				rv.updatedAt = data.updatedAt;
			}
			rv.valid = true;
		} catch (any e) {
			rv.valid = false;
		}
		return rv;
	}

	/**
	 * The per-bundle records of one runner result (the JSON report's
	 * `bundleStats`). Anything that is not a report yields an empty struct.
	 *
	 * @result The deserialized runner response.
	 * @ranAt  Timestamp to stamp the records with (defaults to now, UTC).
	 */
	public struct function bundlesFromResult(required any result, string ranAt = "") {
		var rv = {};
		if (
			!isStruct(arguments.result)
			|| !structKeyExists(arguments.result, "bundleStats")
			|| !isArray(arguments.result.bundleStats)
		) {
			return rv;
		}
		var stamp = len(arguments.ranAt) ? arguments.ranAt : $timestamp();
		for (var bundle in arguments.result.bundleStats) {
			if (!isStruct(bundle)) {
				continue;
			}
			var name = $bundleName(bundle);
			if (!len(name)) {
				continue;
			}
			rv[name] = {
				"status" = $bundleStatus(bundle),
				"duration" = $bundleSeconds(bundle),
				"ranAt" = stamp
			};
		}
		return rv;
	}

	/**
	 * Merge one run into what is already recorded. Pure apart from the
	 * spec-file check `pruneScope` asks for.
	 *
	 * @existing    The recorded bundles (read().bundles).
	 * @runBundles  This run's records (bundlesFromResult()).
	 * @forget      Bundle names the runner reported as not found; dropped.
	 * @pruneScope  Dotted scope a COMPLETE run covered (no shard, no --failed).
	 *              A recorded bundle under it that did not run and whose spec
	 *              file is gone is dropped. "" prunes nothing.
	 * @return      {bundles, forgotten}
	 */
	public struct function merge(
		required struct existing,
		required struct runBundles,
		array forget = [],
		string pruneScope = ""
	) {
		var rv = {bundles = {}, forgotten = 0};
		var dropped = {};
		for (var gone in arguments.forget) {
			if (isSimpleValue(gone) && len(gone)) {
				dropped[gone] = true;
			}
		}
		for (var name in arguments.existing) {
			if (structKeyExists(arguments.runBundles, name)) {
				continue;
			}
			if (structKeyExists(dropped, name)) {
				rv.forgotten++;
				continue;
			}
			if (
				len(arguments.pruneScope)
				&& $inScope(name, arguments.pruneScope)
				&& !$bundleFileExists(name)
			) {
				rv.forgotten++;
				continue;
			}
			rv.bundles[name] = arguments.existing[name];
		}
		for (var ran in arguments.runBundles) {
			if (!structKeyExists(dropped, ran)) {
				rv.bundles[ran] = arguments.runBundles[ran];
			}
		}
		return rv;
	}

	/**
	 * Record a runner response. Best effort: it never throws, and reports a
	 * problem as a one-line `warning` for the caller to print.
	 *
	 * @result     The deserialized runner response (a report, or the 400
	 *             envelope of a refused bundle selection).
	 * @pruneScope See merge(). Pass "" for a sharded or --failed run.
	 * @return     {written, recorded, forgotten, warning}
	 */
	public struct function record(required any result, string pruneScope = "", string ranAt = "") {
		var rv = {written = false, recorded = 0, forgotten = 0, warning = ""};
		try {
			var runBundles = bundlesFromResult(arguments.result, arguments.ranAt);
			var forget = $notFoundNames(arguments.result);
			if (!structCount(runBundles) && !arrayLen(forget)) {
				return rv;
			}
			var existing = read();
			var merged = merge(existing.bundles, runBundles, forget, structCount(runBundles) ? arguments.pruneScope : "");
			$write(merged.bundles);
			rv.written = true;
			rv.recorded = structCount(runBundles);
			rv.forgotten = merged.forgotten;
		} catch (any e) {
			rv.warning = "Warning: could not record this run in tests/.wheelstest/last-run.json ("
				& reReplace(e.message, "[\r\n]+", " ", "all")
				& "). --failed and --failed-first will not see it.";
		}
		return rv;
	}

	/**
	 * The recorded bundles that failed or errored, sorted, optionally limited
	 * to a dotted scope (a spec directory, or one spec file).
	 */
	public array function failedBundles(string scope = "") {
		var rv = [];
		var history = read();
		for (var name in history.bundles) {
			if (
				listFindNoCase("failed,errored", history.bundles[name].status)
				&& $inScope(name, arguments.scope)
			) {
				arrayAppend(rv, name);
			}
		}
		arraySort(rv, "textnocase");
		return rv;
	}

	/**
	 * The query-string fragment that asks a runner for a bundle selection.
	 * A list that fits the request line travels inline; a longer one is
	 * written to tests/.wheelstest/bundle-selection.json and sent as
	 * `bundleSelectionFile=1`.
	 *
	 * @only  Bundles to run exclusively (`--failed`).
	 * @first Bundles to run first (`--failed-first`).
	 * @return {query, usedFile}
	 */
	public struct function selectionTransport(array only = [], array first = []) {
		var rv = {query = "", usedFile = false};
		if (!arrayLen(arguments.only) && !arrayLen(arguments.first)) {
			return rv;
		}
		var inline = "";
		var measured = 0;
		var payload = {};
		if (arrayLen(arguments.only)) {
			var onlyList = arrayToList(arguments.only);
			inline &= "&onlyBundles=" & urlEncodedFormat(onlyList);
			measured += $encodedLength(onlyList);
			payload["only"] = arguments.only;
		}
		if (arrayLen(arguments.first)) {
			var firstList = arrayToList(arguments.first);
			inline &= "&firstBundles=" & urlEncodedFormat(firstList);
			measured += $encodedLength(firstList);
			payload["first"] = arguments.first;
		}
		if (measured <= variables.MAX_INLINE_SELECTION) {
			rv.query = inline;
			return rv;
		}
		$ensureDirectory();
		fileWrite(selectionFilePath(), serializeJSON(payload), "utf-8");
		rv.query = "&bundleSelectionFile=1";
		rv.usedFile = true;
		return rv;
	}

	/**
	 * Write tests/shard-weights.json from the recorded durations, in the
	 * format wheels.wheelstest.ShardRequest reads: a JSON object of bundle
	 * name to seconds. Weights already in the file are kept for bundles that
	 * have no recorded run and whose spec file still exists, so a partial
	 * record never discards the weights of the rest of the suite.
	 *
	 * @return {written, path, count, recorded, kept, dropped, message}
	 */
	public struct function writeShardWeights() {
		var rv = {written = false, path = weightsFilePath(), count = 0, recorded = 0, kept = 0, dropped = 0, message = ""};
		var history = read();
		if (!history.exists || !history.valid || !structCount(history.bundles)) {
			rv.message = "No recorded test run found (tests/.wheelstest/last-run.json). Run wheels test first.";
			return rv;
		}
		var weights = {};
		for (var name in history.bundles) {
			weights[name] = history.bundles[name].duration > 0 ? history.bundles[name].duration : 0.001;
		}
		rv.recorded = structCount(weights);
		var previous = $readWeights();
		for (var known in previous) {
			if (structKeyExists(weights, known)) {
				continue;
			}
			if ($bundleFileExists(known)) {
				weights[known] = previous[known];
				rv.kept++;
			} else {
				rv.dropped++;
			}
		}
		var content = $weightsJson(weights);
		if (len(content) > variables.MAX_WEIGHTS_FILE_BYTES) {
			rv.message = "tests/shard-weights.json would be #len(content)# bytes; the test runner reads at most #variables.MAX_WEIGHTS_FILE_BYTES#. Nothing was written.";
			return rv;
		}
		fileWrite(rv.path, content, "utf-8");
		rv.written = true;
		rv.count = structCount(weights);
		return rv;
	}

	// ── internals ────────────────────────────────────

	/** A usable {status, duration, ranAt} record, or {} for anything else. */
	private struct function $cleanEntry(required any entry) {
		if (
			!isStruct(arguments.entry)
			|| !structKeyExists(arguments.entry, "status")
			|| !isSimpleValue(arguments.entry.status)
			|| !listFindNoCase("passed,failed,errored", arguments.entry.status)
		) {
			return {};
		}
		var seconds = 0;
		if (
			structKeyExists(arguments.entry, "duration")
			&& isSimpleValue(arguments.entry.duration)
			&& isNumeric(arguments.entry.duration)
			&& arguments.entry.duration >= 0
		) {
			seconds = val(arguments.entry.duration);
		}
		return {
			"status" = lCase(arguments.entry.status),
			"duration" = seconds,
			"ranAt" = (structKeyExists(arguments.entry, "ranAt") && isSimpleValue(arguments.entry.ranAt)) ? arguments.entry.ranAt : ""
		};
	}

	/** The bundle's dotted component path: `path`, else `name`, else "". */
	private string function $bundleName(required struct bundle) {
		for (var key in ["path", "name"]) {
			if (
				structKeyExists(arguments.bundle, key)
				&& isSimpleValue(arguments.bundle[key])
				&& reFind(variables.NAME_PATTERN, trim(arguments.bundle[key]))
			) {
				return trim(arguments.bundle[key]);
			}
		}
		return "";
	}

	/** errored beats failed beats passed. A bundle-level exception is an error. */
	private string function $bundleStatus(required struct bundle) {
		var globalException = arguments.bundle.globalException ?: "";
		var hasException = isSimpleValue(globalException)
			? len(trim(globalException)) > 0
			: (isStruct(globalException) && !structIsEmpty(globalException));
		if (val(arguments.bundle.totalError ?: 0) > 0 || hasException) {
			return "errored";
		}
		if (val(arguments.bundle.totalFail ?: 0) > 0) {
			return "failed";
		}
		return "passed";
	}

	/** totalDuration is milliseconds; recorded as seconds to the millisecond. */
	private numeric function $bundleSeconds(required struct bundle) {
		var ms = arguments.bundle.totalDuration ?: 0;
		if (!isSimpleValue(ms) || !isNumeric(ms) || ms < 0) {
			return 0;
		}
		return round(ms) / 1000;
	}

	/** `bundlesNotFound` from a report or a refused-selection envelope. */
	private array function $notFoundNames(required any result) {
		var rv = [];
		if (
			isStruct(arguments.result)
			&& structKeyExists(arguments.result, "bundlesNotFound")
			&& isArray(arguments.result.bundlesNotFound)
		) {
			for (var name in arguments.result.bundlesNotFound) {
				if (isSimpleValue(name) && reFind(variables.NAME_PATTERN, name)) {
					arrayAppend(rv, name);
				}
			}
		}
		return rv;
	}

	/** True when `name` is the scope itself or lies under it. "" matches all. */
	private boolean function $inScope(required string name, string scope = "") {
		var prefix = trim(arguments.scope);
		if (!len(prefix)) {
			return true;
		}
		if (compareNoCase(arguments.name, prefix) == 0) {
			return true;
		}
		return len(arguments.name) > len(prefix) + 1
			&& compareNoCase(left(arguments.name, len(prefix) + 1), prefix & ".") == 0;
	}

	/**
	 * Whether the spec file a dotted bundle path names is on disk:
	 * `wheels.*` lives under vendor/wheels/, everything else (tests.*,
	 * vendor.<package>.*) maps straight onto the project root.
	 */
	private boolean function $bundleFileExists(required string name) {
		if (!reFind(variables.NAME_PATTERN, arguments.name)) {
			return false;
		}
		var relative = replace(arguments.name, ".", "/", "all");
		if (compareNoCase(listFirst(arguments.name, "."), "wheels") == 0) {
			relative = "vendor/" & relative;
		}
		var base = variables.projectRoot & "/" & relative;
		return fileExists(base & ".cfc") || fileExists(base & ".bx");
	}

	/** Worst-case URL-encoded length; the same measure BundleSelection caps. */
	private numeric function $encodedLength(required string value) {
		return len(arguments.value) + (2 * len(reReplace(arguments.value, "[A-Za-z0-9]", "", "all")));
	}

	private string function $timestamp() {
		return dateTimeFormat(now(), "yyyy-mm-dd'T'HH:nn:ss", "UTC") & "Z";
	}

	/**
	 * Create tests/.wheelstest/ with its own .gitignore, so the directory
	 * stays out of version control in apps whose root .gitignore predates it.
	 */
	private void function $ensureDirectory() {
		var dir = directoryPath();
		if (!directoryExists(dir)) {
			directoryCreate(dir, true, true);
		}
		var ignoreFile = dir & "/.gitignore";
		if (!fileExists(ignoreFile)) {
			fileWrite(ignoreFile, "## Local state written by wheels test. Do not commit." & chr(10) & "*" & chr(10), "utf-8");
		}
	}

	private void function $write(required struct bundles) {
		$ensureDirectory();
		var doc = {
			"version" = variables.FILE_VERSION,
			"updatedAt" = $timestamp(),
			"bundles" = arguments.bundles
		};
		fileWrite(filePath(), serializeJSON(doc), "utf-8");
	}

	/** The weights already in tests/shard-weights.json, or {} when unusable. */
	private struct function $readWeights() {
		var rv = {};
		var path = weightsFilePath();
		if (!fileExists(path)) {
			return rv;
		}
		try {
			var raw = fileRead(path, "utf-8");
			if (!isJSON(raw)) {
				return rv;
			}
			var data = deserializeJSON(raw);
			if (!isStruct(data)) {
				return rv;
			}
			for (var name in data) {
				if (
					reFind(variables.NAME_PATTERN, name)
					&& isSimpleValue(data[name])
					&& isNumeric(data[name])
					&& data[name] >= 0
				) {
					rv[name] = val(data[name]);
				}
			}
		} catch (any e) {
			return {};
		}
		return rv;
	}

	/** One `"name": seconds` pair per line, sorted, so the file diffs cleanly. */
	private string function $weightsJson(required struct weights) {
		var names = structKeyArray(arguments.weights);
		arraySort(names, "textnocase");
		var total = arrayLen(names);
		var json = "{" & chr(10);
		for (var i = 1; i <= total; i++) {
			json &= '  "' & names[i] & '": ' & numberFormat(arguments.weights[names[i]], "0.000")
				& (i < total ? "," : "") & chr(10);
		}
		return json & "}" & chr(10);
	}

}
