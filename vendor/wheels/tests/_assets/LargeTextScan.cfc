/**
 * Regex-free scans for large documents (issue #4763, slice 2).
 *
 * On Adobe CF 2023 2023.0.27+331060, ReFind/ReMatch/ReMatchNoCase return no match
 * for inputs above ~64 KB (64,000 works; 100,000 returns 0). The source scans in
 * GuidesLinkSpec (scans cli/lucli/Module.cfc, 634 KB) and onerrorSpec (scans the
 * ~1 MB rendered error page) therefore found nothing on u27.
 *
 * These helpers use plain Find/FindNoCase and character checks only: no regex
 * runs over the document, so input length cannot matter. They return the same
 * match substrings the old patterns did, so downstream parsing is unchanged.
 */
component {

	/**
	 * Calls matching `pinned\(\s*"v[0-9]+-[0-9]+-0"\s*,\s*"[a-z0-9/_-]+"` in `text`.
	 * Returns the matched substrings (through the closing quote of the path).
	 */
	public array function pinnedCalls(required string text) {
		local.rv = [];
		local.pos = 1;
		while (local.pos <= Len(arguments.text)) {
			local.at = Find("pinned(", arguments.text, local.pos);
			if (!local.at) {
				break;
			}
			local.cursor = $skipWhitespace(arguments.text, local.at + 7);
			if ($charAt(arguments.text, local.cursor) != '"') {
				local.pos = local.at + 7;
				continue;
			}
			local.afterTree = $scanTree(arguments.text, local.cursor + 1);
			if (!local.afterTree) {
				local.pos = local.at + 7;
				continue;
			}
			local.cursor = $skipWhitespace(arguments.text, local.afterTree);
			if ($charAt(arguments.text, local.cursor) != ",") {
				local.pos = local.at + 7;
				continue;
			}
			local.cursor = $skipWhitespace(arguments.text, local.cursor + 1);
			if ($charAt(arguments.text, local.cursor) != '"') {
				local.pos = local.at + 7;
				continue;
			}
			local.afterPath = $scanPath(arguments.text, local.cursor + 1);
			if (!local.afterPath) {
				local.pos = local.at + 7;
				continue;
			}
			ArrayAppend(local.rv, Mid(arguments.text, local.at, local.afterPath - local.at));
			local.pos = local.afterPath;
		}
		return local.rv;
	}

	/**
	 * Calls matching `link\(\s*"[a-z0-9/_-]+"` in `text`. Returns the matched
	 * substrings (through the closing quote of the path).
	 */
	public array function linkCalls(required string text) {
		local.rv = [];
		local.pos = 1;
		while (local.pos <= Len(arguments.text)) {
			local.at = Find("link(", arguments.text, local.pos);
			if (!local.at) {
				break;
			}
			local.cursor = $skipWhitespace(arguments.text, local.at + 5);
			if ($charAt(arguments.text, local.cursor) != '"') {
				local.pos = local.at + 5;
				continue;
			}
			local.afterPath = $scanPath(arguments.text, local.cursor + 1);
			if (!local.afterPath) {
				local.pos = local.at + 5;
				continue;
			}
			ArrayAppend(local.rv, Mid(arguments.text, local.at, local.afterPath - local.at));
			local.pos = local.afterPath;
		}
		return local.rv;
	}

	/**
	 * `<h1 ...>...</h1>` elements whose contents contain `needle` (case-insensitive),
	 * found with plain substring searches instead of `ReMatchNoCase` over the page.
	 * Matches the old `<h1[^>]*>[\s\S]*?needle[\s\S]*?</h1>` non-greedy scan for a
	 * needle without regex metacharacters.
	 */
	public array function headingsContaining(required string html, required string needle) {
		local.rv = [];
		local.pos = 1;
		while (local.pos <= Len(arguments.html)) {
			local.open = FindNoCase("<h1", arguments.html, local.pos);
			if (!local.open) {
				break;
			}
			local.gt = Find(">", arguments.html, local.open);
			if (!local.gt) {
				break;
			}
			local.close = FindNoCase("</h1>", arguments.html, local.gt + 1);
			if (!local.close) {
				break;
			}
			local.heading = Mid(arguments.html, local.open, local.close + 5 - local.open);
			if (FindNoCase(arguments.needle, local.heading)) {
				ArrayAppend(local.rv, local.heading);
			}
			local.pos = local.close + 5;
		}
		return local.rv;
	}

	private string function $charAt(required string text, required numeric position) {
		if (arguments.position < 1 || arguments.position > Len(arguments.text)) {
			return "";
		}
		return Mid(arguments.text, arguments.position, 1);
	}

	/** Position of the first non-whitespace character at or after `position`. */
	private numeric function $skipWhitespace(required string text, required numeric position) {
		local.i = arguments.position;
		local.iEnd = Len(arguments.text);
		while (local.i <= local.iEnd) {
			local.ch = Mid(arguments.text, local.i, 1);
			if (
				local.ch != " "
				&& local.ch != Chr(9)
				&& local.ch != Chr(10)
				&& local.ch != Chr(12)
				&& local.ch != Chr(13)
			) {
				break;
			}
			local.i++;
		}
		return local.i;
	}

	/**
	 * Scan `v[0-9]+-[0-9]+-0` starting at `position` (the first char after the opening
	 * quote) through its closing quote. Returns the position after the closing quote,
	 * or 0 when this is not a guide tree token.
	 */
	private numeric function $scanTree(required string text, required numeric position) {
		// v, digits+, -, digits+, -0
		local.i = arguments.position;
		if ($charAt(arguments.text, local.i) != "v") {
			return 0;
		}
		local.i++;
		local.iEnd = $consumeDigits(arguments.text, local.i);
		if (local.iEnd == local.i) {
			return 0;
		}
		local.i = local.iEnd;
		if ($charAt(arguments.text, local.i) != "-") {
			return 0;
		}
		local.i++;
		local.iEnd = $consumeDigits(arguments.text, local.i);
		if (local.iEnd == local.i) {
			return 0;
		}
		local.i = local.iEnd;
		if ($charAt(arguments.text, local.i) != "-" || $charAt(arguments.text, local.i + 1) != "0") {
			return 0;
		}
		local.i += 2;
		if ($charAt(arguments.text, local.i) != '"') {
			return 0;
		}
		return local.i + 1;
	}

	private numeric function $consumeDigits(required string text, required numeric position) {
		local.i = arguments.position;
		while (local.i <= Len(arguments.text)) {
			local.code = Asc(Mid(arguments.text, local.i, 1));
			if (local.code < 48 || local.code > 57) {
				break;
			}
			local.i++;
		}
		return local.i;
	}

	/**
	 * Scan `[a-z0-9/_-]+` starting at `position` through its closing quote. Returns
	 * the position after the closing quote, or 0 when the path is invalid/empty.
	 */
	private numeric function $scanPath(required string text, required numeric position) {
		local.i = arguments.position;
		local.seen = false;
		while (local.i <= Len(arguments.text)) {
			local.ch = Mid(arguments.text, local.i, 1);
			local.code = Asc(local.ch);
			local.allowed = (local.code >= 97 && local.code <= 122)
				|| (local.code >= 48 && local.code <= 57)
				|| local.ch == "/"
				|| local.ch == "_"
				|| local.ch == "-";
			if (!local.allowed) {
				break;
			}
			local.seen = true;
			local.i++;
		}
		if (!local.seen || $charAt(arguments.text, local.i) != '"') {
			return 0;
		}
		return local.i + 1;
	}

}
