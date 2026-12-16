/**
 * Parses, validates and applies the shared bundle-selection contract used by
 * both test runners (`vendor/wheels/tests/runner.cfm` and
 * `vendor/wheels/tests/app-runner.cfm`):
 *
 *   ?onlyBundles=<comma-separated dotted bundle paths>    run only these bundles
 *   ?firstBundles=<comma-separated dotted bundle paths>   run these first, then the rest
 *   ?bundleSelectionFile=1    read both lists from tests/.wheelstest/bundle-selection.json
 *
 * `wheels test --failed` sends `onlyBundles` and `wheels test --failed-first`
 * sends `firstBundles`; the file form carries a list too long for the request
 * line. The lists never widen what a runner may compile: every name must pass
 * the runner's own directory allowlist, and `select()` / `prioritize()` only
 * keep or reorder bundles the runner already discovered in its allowlisted
 * directory scope. A name that is not discovered is reported, never loaded.
 *
 * Throws `Wheels.InvalidBundleSelection` with a caller-facing message; the
 * runners turn that into HTTP 400 JSON. When no requested bundle exists, the
 * exception's `detail` is the comma-separated list of the requested names, and
 * the runners return it as `bundlesNotFound`. Keeping the rules here means the core
 * and app runners cannot drift (the reason `ShardRequest` exists).
 */
component output="false" {

	// Cap on the inline lists, measured as their worst-case URL-encoded length
	// (see $encodedLength), so the request line stays below Adobe's ~8 KB limit.
	variables.MAX_URL_SELECTION = 6000;
	variables.MAX_SELECTION_FILE_BYTES = 131072;
	variables.MAX_NOT_FOUND_LISTED = 10;

	/**
	 * @requestUrl        The request's `url` scope.
	 * @allowlistPattern  The runner's directory allowlist (the pattern it hands
	 *                    to TestDirectoryResolver.resolveScope()).
	 * @selectionPath     Optional override for the fixed selection-file location
	 *                    (tests use a temp file; production callers omit it).
	 * @return            {requested, only, first}
	 */
	public struct function parse(
		required struct requestUrl,
		required string allowlistPattern,
		string selectionPath = ""
	) {
		local.rv = {
			requested = false,
			only = [],
			first = []
		};
		local.params = $collectParams(requestUrl = arguments.requestUrl);
		if (!StructCount(local.params)) {
			return local.rv;
		}
		local.rv.requested = true;
		local.hasFile = $parseFileFlag(params = local.params);
		local.hasInline = StructKeyExists(local.params, "onlyBundles") || StructKeyExists(local.params, "firstBundles");
		if (local.hasFile && local.hasInline) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "use either onlyBundles/firstBundles or bundleSelectionFile, not both"
			);
		}
		local.lists = local.hasFile
			? $fileLists(selectionPath = arguments.selectionPath)
			: $inlineLists(params = local.params);
		if (StructKeyExists(local.lists, "only")) {
			local.rv.only = $validateList(
				names = local.lists.only,
				label = "onlyBundles",
				allowlistPattern = arguments.allowlistPattern
			);
		}
		if (StructKeyExists(local.lists, "first")) {
			local.rv.first = $validateList(
				names = local.lists.first,
				label = "firstBundles",
				allowlistPattern = arguments.allowlistPattern
			);
		}
		return local.rv;
	}

	/**
	 * Narrow the discovered bundles to the `only` list, keeping the discovered
	 * order. Without an `only` list the bundles come back unchanged.
	 *
	 * @bundles    The bundles the runner discovered in its directory scope.
	 * @selection  The struct parse() returned.
	 * @return     {bundles, notFound} - notFound holds the requested names that
	 *             were not discovered (they do not run).
	 */
	public struct function select(required array bundles, required struct selection) {
		local.rv = {
			bundles = arguments.bundles,
			notFound = []
		};
		if (!ArrayLen(arguments.selection.only)) {
			return local.rv;
		}
		local.wanted = $toSet(names = arguments.selection.only);
		local.kept = [];
		local.found = {};
		for (local.bundle in arguments.bundles) {
			if (StructKeyExists(local.wanted, local.bundle)) {
				ArrayAppend(local.kept, local.bundle);
				local.found[local.bundle] = true;
			}
		}
		local.missing = [];
		for (local.name in arguments.selection.only) {
			if (!StructKeyExists(local.found, local.name)) {
				ArrayAppend(local.missing, local.name);
			}
		}
		// Nothing matched: refuse instead of reporting a green run of zero
		// bundles (the trap issue 3083 closed for directory scopes).
		if (!ArrayLen(local.kept)) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "none of the #ArrayLen(arguments.selection.only)# requested bundle(s) exist in this test scope",
				detail = ArrayToList(arguments.selection.only)
			);
		}
		local.rv.bundles = local.kept;
		local.rv.notFound = local.missing;
		return local.rv;
	}

	/**
	 * Move the `first` bundles to the front, keeping the relative order of
	 * both groups. A name that is not among the bundles is ignored: this is an
	 * ordering hint, so it can never add or drop a bundle.
	 *
	 * @bundles    The bundles about to run (after any selection and sharding).
	 * @selection  The struct parse() returned.
	 */
	public array function prioritize(required array bundles, required struct selection) {
		if (!ArrayLen(arguments.selection.first)) {
			return arguments.bundles;
		}
		local.wanted = $toSet(names = arguments.selection.first);
		local.head = [];
		local.tail = [];
		for (local.bundle in arguments.bundles) {
			if (StructKeyExists(local.wanted, local.bundle)) {
				ArrayAppend(local.head, local.bundle);
			} else {
				ArrayAppend(local.tail, local.bundle);
			}
		}
		for (local.bundle in local.tail) {
			ArrayAppend(local.head, local.bundle);
		}
		return local.head;
	}

	/**
	 * The warning a runner adds to its payload when some requested bundles
	 * were not discovered. Lists at most a handful of names.
	 */
	public string function notFoundWarning(required array notFound) {
		local.total = ArrayLen(arguments.notFound);
		local.shown = [];
		for (local.i = 1; local.i <= local.total && local.i <= variables.MAX_NOT_FOUND_LISTED; local.i++) {
			ArrayAppend(local.shown, arguments.notFound[local.i]);
		}
		local.rv = "#local.total# requested bundle(s) were not found in this test scope and did not run: "
			& ArrayToList(local.shown, ", ");
		if (local.total > variables.MAX_NOT_FOUND_LISTED) {
			local.rv = local.rv & " (and #local.total - variables.MAX_NOT_FOUND_LISTED# more)";
		}
		return local.rv;
	}

	/** Collect only single, simple query parameters; duplicates are a 400. */
	private struct function $collectParams(required struct requestUrl) {
		local.params = {};
		for (local.key in ["onlyBundles", "firstBundles", "bundleSelectionFile"]) {
			if (StructKeyExists(arguments.requestUrl, local.key)) {
				if (!IsSimpleValue(arguments.requestUrl[local.key])) {
					throw(type = "Wheels.InvalidBundleSelection", message = "#local.key# must be a single value");
				}
				local.params[local.key] = arguments.requestUrl[local.key];
			}
		}
		return local.params;
	}

	/** Literal truthy flag only; 0/false/yes/on are a 400, never silently absent. */
	private boolean function $parseFileFlag(required struct params) {
		if (!StructKeyExists(arguments.params, "bundleSelectionFile")) {
			return false;
		}
		// String comparison, not ListFindNoCase: BoxLang coerces boolean-like
		// list items, so "yes" would match "true" there (CLAUDE.md invariant 20).
		local.flag = Trim(arguments.params.bundleSelectionFile);
		if (CompareNoCase(local.flag, "1") != 0 && CompareNoCase(local.flag, "true") != 0) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "bundleSelectionFile accepts only 1 or true"
			);
		}
		return true;
	}

	/** Inline lists: the cap applies to both lists together (request-line fit). */
	private struct function $inlineLists(required struct params) {
		local.rv = {};
		local.encodedLength = 0;
		if (StructKeyExists(arguments.params, "onlyBundles")) {
			local.encodedLength = local.encodedLength + $encodedLength(value = arguments.params.onlyBundles);
			local.rv.only = ListToArray(arguments.params.onlyBundles, ",");
		}
		if (StructKeyExists(arguments.params, "firstBundles")) {
			local.encodedLength = local.encodedLength + $encodedLength(value = arguments.params.firstBundles);
			local.rv.first = ListToArray(arguments.params.firstBundles, ",");
		}
		if (local.encodedLength > variables.MAX_URL_SELECTION) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "onlyBundles/firstBundles in the query string are limited to #variables.MAX_URL_SELECTION# characters once URL-encoded (got #local.encodedLength#); use bundleSelectionFile=1 for a longer list"
			);
		}
		return local.rv;
	}

	/**
	 * Worst-case URL-encoded length: every character that is not a letter or a
	 * digit counted as three. Engines disagree on which punctuation
	 * URLEncodedFormat() escapes, so the cap uses a measure that is the same on
	 * all of them (and that the CLI can reproduce exactly).
	 */
	private numeric function $encodedLength(required string value) {
		return Len(arguments.value) + (2 * Len(ReReplace(arguments.value, "[A-Za-z0-9]", "", "all")));
	}

	/** File lists: fixed app-root path, size-capped, never caller-chosen. */
	private struct function $fileLists(required string selectionPath) {
		local.path = Len(arguments.selectionPath)
			? arguments.selectionPath
			: ExpandPath("/tests/.wheelstest/bundle-selection.json");
		if (!FileExists(local.path)) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "tests/.wheelstest/bundle-selection.json was not found in the app root"
			);
		}
		local.content = FileRead(local.path);
		if (Len(local.content) > variables.MAX_SELECTION_FILE_BYTES) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "tests/.wheelstest/bundle-selection.json must be at most #variables.MAX_SELECTION_FILE_BYTES# bytes"
			);
		}
		try {
			local.parsed = DeserializeJSON(local.content);
		} catch (any e) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "the bundle selection file must be a JSON object with an 'only' and/or a 'first' array"
			);
		}
		if (!IsStruct(local.parsed)) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "the bundle selection file must be a JSON object with an 'only' and/or a 'first' array"
			);
		}
		local.rv = {};
		for (local.key in ["only", "first"]) {
			if (StructKeyExists(local.parsed, local.key)) {
				if (!IsArray(local.parsed[local.key])) {
					throw(
						type = "Wheels.InvalidBundleSelection",
						message = "'#local.key#' in the bundle selection file must be an array of dotted bundle paths"
					);
				}
				local.rv[local.key] = local.parsed[local.key];
			}
		}
		if (!StructCount(local.rv)) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "the bundle selection file must be a JSON object with an 'only' and/or a 'first' array"
			);
		}
		return local.rv;
	}

	/**
	 * Trim, validate and de-duplicate one list. A list that was sent must name
	 * at least one bundle, and every name must pass the runner's allowlist.
	 */
	private array function $validateList(
		required array names,
		required string label,
		required string allowlistPattern
	) {
		local.rv = [];
		local.seen = {};
		for (local.i = 1; local.i <= ArrayLen(arguments.names); local.i++) {
			if (!ArrayIsDefined(arguments.names, local.i) || !IsSimpleValue(arguments.names[local.i])) {
				throw(
					type = "Wheels.InvalidBundleSelection",
					message = "#arguments.label# accepts only dotted bundle paths under the tests root"
				);
			}
			local.name = Trim(arguments.names[local.i]);
			if (!Len(local.name)) {
				continue;
			}
			if (!ReFindNoCase(arguments.allowlistPattern, local.name)) {
				throw(
					type = "Wheels.InvalidBundleSelection",
					message = "#arguments.label# accepts only dotted bundle paths under the tests root; rejected '#Left(local.name, 120)#'"
				);
			}
			if (!StructKeyExists(local.seen, local.name)) {
				local.seen[local.name] = true;
				ArrayAppend(local.rv, local.name);
			}
		}
		if (!ArrayLen(local.rv)) {
			throw(
				type = "Wheels.InvalidBundleSelection",
				message = "#arguments.label# must name at least one bundle"
			);
		}
		return local.rv;
	}

	/** Bundle names as struct keys. Component paths are not case-sensitive. */
	private struct function $toSet(required array names) {
		local.rv = {};
		for (local.name in arguments.names) {
			local.rv[local.name] = true;
		}
		return local.rv;
	}

}
