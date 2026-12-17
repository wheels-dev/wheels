/**
 * #4763 slice 3: a function with a parameter named `request` cannot touch the
 * built-in request scope through the bare `request` token on every engine.
 *
 * Adobe CF 2025 resolves the token inconsistently between expression positions,
 * and Adobe CF 2023 2023.0.27+331060 writes `request.x =` to the built-in scope
 * while IsDefined/StructKeyExists resolve to `arguments.request` (invariant 15).
 * The fix is helpers with no `request` parameter. This spec source-guards that
 * TenantResolver.handle and the request-parameter handler closures in the
 * middleware specs do not use the bare forms, and that the helpers exist.
 */
component extends="wheels.WheelsTest" {

	function run() {
		describe("request-parameter scope (##4763)", () => {

			it("TenantResolver.handle never touches the built-in scope through the bare token", () => {
				var source = $stripComments(FileRead(ExpandPath("/wheels/middleware/TenantResolver.cfc")));
				var handleStart = Find("function handle(", source);
				expect(handleStart).toBeGT(0);
				var handleEnd = Find("private void function $setRequestTenant(", source);
				expect(handleEnd).toBeGT(handleStart);
				var handleSource = Mid(source, handleStart, handleEnd - handleStart);
				expect(Find("request.wheels", handleSource)).toBe(0, "handle() accesses request.wheels directly");
				expect(Find('IsDefined("request', handleSource)).toBe(0, "handle() uses IsDefined on the bare request token");
				expect(Find("StructKeyExists(request", handleSource)).toBe(0, "handle() uses StructKeyExists on the bare request token");
				expect(Find("StructDelete(request", handleSource)).toBe(0, "handle() deletes from the bare request token");
				expect(Find("$setRequestTenant(local.tenant)", handleSource)).toBeGT(0);
				expect(Find("$clearRequestTenant()", handleSource)).toBeGT(0);

				// The helpers have no `request` parameter, so the bare token is safe there.
				var setStart = Find("function $setRequestTenant(", source);
				var setParams = $paramList(source, setStart);
				expect(FindNoCase("request", setParams)).toBe(0, "$setRequestTenant has a request parameter: " & setParams);
				var clearStart = Find("function $clearRequestTenant(", source);
				var clearParams = $paramList(source, clearStart);
				expect(FindNoCase("request", clearParams)).toBe(0, "$clearRequestTenant has a request parameter: " & clearParams);
				var helperSource = Mid(source, setStart, 1200);
				expect(Find("request.wheels.tenant", helperSource)).toBeGT(0);
			});

			it("handler closures with a request parameter use the no-parameter helpers", () => {
				var files = [
					{path = "/tests/specs/middleware/TenantResolverSpec.cfc", minHandlers = 10},
					{path = "/tests/specs/middleware/MultiTenantIntegrationSpec.cfc", minHandlers = 3},
					{path = "/tests/specs/hardener/MiddlewareHardenerShouldSpec.cfc", minHandlers = 4}
				];
				var totalHandlers = 0;
				for (var file in files) {
					var source = $stripComments(FileRead(ExpandPath("/wheels") & file.path));
					var bodies = $requestParamClosureBodies(source);
					expect(ArrayLen(bodies) >= file.minHandlers).toBeTrue(
						file.path & " found too few request-parameter handlers (" & ArrayLen(bodies) & ")"
					);
					totalHandlers += ArrayLen(bodies);
					for (var body in bodies) {
						expect(Find('IsDefined("request', body)).toBe(0, file.path & ": handler uses IsDefined on the bare request token: " & body);
						expect(Find("StructKeyExists(request", body)).toBe(0, file.path & ": handler uses StructKeyExists(request, ...): " & body);
						expect(Find("StructDelete(request", body)).toBe(0, file.path & ": handler deletes from the bare request token: " & body);
						expect(Find("request.wheels", body)).toBe(0, file.path & ": handler reads/writes request.wheels directly: " & body);
					}
					expect(Find('IsDefined("request.wheels.tenant")', source)).toBe(0, file.path & " still has IsDefined on the request scope");
					expect(
					Find("$hasBuiltInRequestTenant()", source) > 0 || Find("$builtInRequestTenant()", source) > 0
				).toBeTrue(file.path & " does not use the helpers");
				}
				expect(totalHandlers >= 17).toBeTrue("the handler scan must find the request-parameter closures (" & totalHandlers & ")");
			});

			it("WheelsTest exposes the no-request-parameter helpers", () => {
				var source = $stripComments(FileRead(ExpandPath("/wheels/WheelsTest.cfc")));
				for (var name in ["$builtInRequestTenant", "$hasBuiltInRequestTenant", "$clearBuiltInRequestTenant"]) {
					var start = Find("function " & name & "(", source);
					expect(start).toBeGT(0, name & " missing from WheelsTest");
					var params = $paramList(source, start);
					expect(FindNoCase("request", params)).toBe(0, name & " must have no request parameter: " & params);
				}
			});

		});
	}

	/**
	 * The parameter list of the `function ...(` at `functionStart` (between parens).
	 */
	private string function $paramList(required string source, required numeric functionStart) {
		var openParen = Find("(", arguments.source, arguments.functionStart);
		var closeParen = Find(")", arguments.source, openParen);
		return Mid(arguments.source, openParen + 1, closeParen - openParen - 1);
	}

	/**
	 * Bodies of every `function(...)` whose parameter list names a parameter
	 * `request` (closures handling the middleware request). Brace-matched with
	 * string literals skipped; callers strip comments first.
	 */
	private array function $requestParamClosureBodies(required string source) {
		var bodies = [];
		var pos = 1;
		var at = 0;
		while (true) {
			at = FindNoCase("function(", arguments.source, pos);
			if (!at) {
				break;
			}
			pos = at + 9;
			var openParams = at + 8;
			var closeParams = Find(")", arguments.source, openParams);
			if (!closeParams) {
				break;
			}
			var params = Mid(arguments.source, openParams, closeParams - openParams);
			if (!$hasRequestParamName(params)) {
				continue;
			}
			var bodyStart = Find("{", arguments.source, closeParams);
			if (!bodyStart) {
				break;
			}
			var bodyEnd = $matchingBrace(arguments.source, bodyStart);
			if (!bodyEnd) {
				break;
			}
			ArrayAppend(bodies, Mid(arguments.source, bodyStart, bodyEnd - bodyStart + 1));
		}
		return bodies;
	}

	private boolean function $hasRequestParamName(required string params) {
		for (var part in ListToArray(Trim(arguments.params), ",")) {
			var words = ListToArray(Trim(part), " ");
			if (ArrayLen(words) && CompareNoCase(words[ArrayLen(words)], "request") == 0) {
				return true;
			}
		}
		return false;
	}

	private numeric function $matchingBrace(required string source, required numeric start) {
		var depth = 0;
		var i = arguments.start;
		var n = Len(arguments.source);
		var quoteChar = "";
		while (i <= n) {
			var ch = Mid(arguments.source, i, 1);
			if (quoteChar != "") {
				if (ch == quoteChar) {
					quoteChar = "";
				}
				i++;
				continue;
			}
			if (ch == '"' || ch == "'") {
				quoteChar = ch;
				i++;
				continue;
			}
			if (ch == "{") {
				depth++;
			} else if (ch == "}") {
				depth--;
				if (depth == 0) {
					return i;
				}
			}
			i++;
		}
		return 0;
	}

	/**
	 * Strip comments before source scanning (anti-pattern 14), line-anchored so a
	 * regex never runs over the file and comments cannot satisfy the guards.
	 */
	private string function $stripComments(required string source) {
		var out = [];
		var inBlock = false;
		for (var line in ListToArray(arguments.source, Chr(10))) {
			var trimmed = Trim(line);
			if (inBlock) {
				if (Find("*/", line)) {
					inBlock = false;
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
