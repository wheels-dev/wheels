/**
 * #4763 slice 1: masked-where placeholders without ReReplace replacement backrefs.
 *
 * On Adobe CF 2023 u26 and 2025 u14, `ReReplace(..., RESQLWhere, "\1?\8", "all")`
 * corrupts the backreferences and yields `username1?8` instead of `username=?`,
 * which then throws Wheels.UnbindableWhereValue. $replaceWhereValuesWithPlaceholders()
 * rebuilds the same output from ReFind's capture positions instead.
 *
 * On the pinned engines the old replacement works, so the behavioural table below
 * pins the byte-identical output (captured from the old expression on Lucee 7) and
 * the source guard fails if either call site goes back to ReReplace with backrefs.
 * The real proof for u26/u14 is an adobe-patch-watch run on those patches.
 */
component extends="wheels.WheelsTest" {

	function run() {
		describe("masked where placeholder replacement (##4763)", () => {

			beforeEach(() => {
				g = application.wo;
			});

			it("rebuilds the old ReReplace output byte-for-byte from ReFind captures", () => {
				var cases = [
					{in = "username = 'tonyp'", out = "username=?"},
					{in = "username='tonyp'", out = "username=?"},
					{in = "username = 'tonyp' AND status = 'active'", out = "username=? AND status=?"},
					{in = "username = 'tonyp' OR username = 'bob' AND x = 'c'", out = "username=? OR username=? AND x=?"},
					{in = "id IN (1,2,3)", out = "id IN?"},
					{in = "id IN (1, 2, 3) AND title LIKE '%a%'", out = "id IN (1, 2, 3) AND title LIKE?"},
					{in = "title LIKE '%test%' ESCAPE '!'", out = "title LIKE? ESCAPE '" & Chr(2) & "wmask" & Chr(2) & "21'"},
					{in = "id > 10 OR id < 5", out = "id>? OR id<?"},
					{in = "id = 3.5", out = "id=?"},
					{in = "deletedAt IS NULL", out = "deletedAt IS?"},
					{in = "active = true", out = "active=?"},
					{in = "status <> 'x'", out = "status<>?"},
					{in = "(username = 'tonyp')", out = "(username=?)"},
					{in = "name = 'it''s'", out = "name=?"},
					{in = "name = 'has ? and \1 and $8'", out = "name=?"},
					{in = "createdAt > {ts '2020-01-01 00:00:00'}", out = "createdAt>?"},
					{in = "x = 'a' AND y = 'b' AND z = 'c'", out = "x=? AND y=? AND z=?"},
					{in = "a = ''", out = "a=?"},
					{in = "no matches here", out = "no matches here"}
				];
				var failures = [];
				for (var i = 1; i <= ArrayLen(cases); i++) {
					var masked = g.model("user").$maskWhereLiterals(cases[i]["in"]);
					var actual = g.model("user").$replaceWhereValuesWithPlaceholders(masked);
					if (Compare(actual, cases[i]["out"]) != 0) {
						ArrayAppend(
							failures,
							"[" & cases[i]["in"] & "] expected [" & cases[i]["out"] & "] got [" & actual & "]"
						);
					}
				}
				expect(ArrayLen(failures)).toBe(0, ArrayToList(failures, " | "));
			});

			it("keeps binding literal values through findall (read.cfm and sql.cfm paths)", () => {
				// findAll builds the cache shell via read.cfm:237 and the where clause via
				// sql.cfm:$whereClause; both now call the helper.
				expect(g.model("user").findAll(where = "username = 'tonyp' AND id > 0").recordcount).toBe(1);
				expect(g.model("user").findAll(where = "username = 'nobody' OR username = 'tonyp'").recordcount).toBe(1);
				expect(g.model("user").findAll(where = "username = 'nobody'").recordcount).toBe(0);
				expect(g.model("post").findAll(where = "(title LIKE '%test%' )").recordcount).toBeGT(0);
			});

			it("uses the helper at both RESQLWhere replacement sites and no ReReplace backrefs", () => {
				var modelRoot = ExpandPath("/wheels/model");
				var sqlSource = $stripCommentsForScan(FileRead(modelRoot & "/sql.cfm"));
				var readSource = $stripCommentsForScan(FileRead(modelRoot & "/read.cfm"));
				var backref = "\1?" & "\8";

				// The two sites that used ReReplace(..., RESQLWhere, "\1?\8", "all").
				expect(Find(backref, sqlSource)).toBe(0, "sql.cfm still contains a ReReplace RESQLWhere backref replacement");
				expect(Find(backref, readSource)).toBe(0, "read.cfm still contains a ReReplace RESQLWhere backref replacement");
				expect(
					Find("$replaceWhereValuesWithPlaceholders(arguments.where", sqlSource)
				).toBeGT(0, "sql.cfm does not call the helper");
				expect(
					Find("$replaceWhereValuesWithPlaceholders($maskWhereLiterals(arguments.where))", readSource)
				).toBeGT(0, "read.cfm does not call the helper");

				// The helper itself: no ReReplace (replacement backrefs are what breaks on
				// u26/u14) and no Java (RustCFML has no JVM).
				var start = Find("function $replaceWhereValuesWithPlaceholders", sqlSource);
				expect(start).toBeGT(0, "helper missing from sql.cfm");
				var helperSource = Mid(sqlSource, start, 2200);
				for (var token in ["ReReplace(", "StringBuilder", "CreateObject("]) {
					expect(Find(token, helperSource)).toBe(0, "helper must not use " & token);
				}
				expect(Find("ReFind(", helperSource)).toBeGT(0, "helper should use ReFind captures");
				expect(Find("ArrayAppend(", helperSource)).toBeGT(0, "helper should accumulate with ArrayAppend");
				expect(Find("ArrayToList(", helperSource)).toBeGT(0, "helper should join with ArrayToList");
			});

		});
	}

	/**
	 * Strip CFML comments before source scanning (anti-pattern 14). Line-anchored
	 * scan in the same spirit as BareCfabortGuardSpec: remove //..., /*...*\/ and
	 * <!---...---> comments without a regex over the whole file.
	 */
	private string function $stripCommentsForScan(required string source) {
		var out = [];
		var inBlock = false;
		var inTag = false;
		var lines = ListToArray(arguments.source, Chr(10));
		for (var line in lines) {
			var trimmed = Trim(line);
			if (inTag) {
				if (Find("--->", line)) {
					inTag = false;
				}
				continue;
			}
			if (inBlock) {
				if (Find("*/", line)) {
					inBlock = false;
				}
				continue;
			}
			if (Left(trimmed, 3) == "<!-") {
				if (!Find("--->", line)) {
					inTag = true;
				}
				continue;
			}
			if (Left(trimmed, 2) == "/*") {
				if (!Find("*/", line)) {
					inBlock = true;
				}
				continue;
			}
			if (Left(trimmed, 2) == "//" || Left(trimmed, 1) == "*") {
				continue;
			}
			ArrayAppend(out, line);
		}
		return ArrayToList(out, Chr(10));
	}

}
