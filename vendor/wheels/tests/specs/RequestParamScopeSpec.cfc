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

			it("the scanner detects spaced function and arrow closures with a request parameter", () => {
				// qa found the original scanner only matched `function(` with no space, so
				// `function (required struct request) { ... }` (and arrow closures) were
				// missed while the positive counts still passed. Each probe below carries a
				// bare request.wheels use so detection is observable.
				var probes = [
					'sample1 = function (required struct request) { request.wheels.tenant = "x"; return "ok"; };',
					'sample2 = function(required struct request) { request.wheels.tenant = "x"; return "ok"; };',
					"sample3 = function" & Chr(10) & Chr(9) & "(required struct request) {" & Chr(10) & "	request.wheels.tenant = ""x"";" & Chr(10) & "};",
					'sample4 = (required struct request) => { request.wheels.tenant = "x"; return "ok"; };',
					'sample5 = (required struct request) => request.wheels.tenant;',
					'sample6 = request => { request.wheels.tenant = "x"; };',
					// qa round 3: a semicolon inside an expression-body string literal must
					// not truncate the captured body before the request.wheels access.
					'sample7 = (required struct request) => "x;y" & request.wheels.tenant;',
					'sample8 = (required struct request) => "a""b;c" & request.wheels.tenant;',
					"sample9 = (required struct request) => 'a''b;c' & request.wheels.tenant;",
					'sample10 = (required struct request) => /* ; */ request.wheels.tenant;'
				];
				for (var src in probes) {
					var bodies = $requestParamClosureBodies($stripComments(src));
					expect(ArrayLen(bodies)).toBe(1, "scanner missed a request-parameter closure in: " & src);
					expect(Find("request.wheels", bodies[1])).toBeGT(0, "scanner did not capture the body of: " & src);
				}
				// Arrow-expression body with a string semicolon but no request use: the
				// body must not be truncated at that `;` (so the trailing part is seen).
				var noUse = $requestParamClosureBodies($stripComments('sample = (required struct request) => "x;y" & "safeTail";'));
				expect(ArrayLen(noUse)).toBe(1);
				expect(Find("safeTail", noUse[1])).toBeGT(0, "arrow-expression body truncated at a semicolon inside a string");
				expect(Find("request.wheels", noUse[1])).toBe(0);

				// Negative controls: no request parameter / no closure body.
				expect(ArrayLen($requestParamClosureBodies($stripComments('sample = function (required struct item) { return "ok"; };')))).toBe(0);
				expect(ArrayLen($requestParamClosureBodies($stripComments('sample = () => { return "ok"; };')))).toBe(0);
				expect(ArrayLen($requestParamClosureBodies($stripComments('sample = function (required struct request) { return "ok"; };')))).toBe(1);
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
	 * Bodies of every closure whose parameter list names a parameter `request`
	 * (closures handling the middleware request). Recognises the valid CFML forms:
	 *   function(required struct request) { ... }
	 *   function (required struct request) { ... }   (whitespace/newlines/tabs)
	 *   (required struct request) => { ... }          (arrow, block body)
	 *   (required struct request) => expression
	 *   request => { ... } / request => expression    (single arrow parameter)
	 * Arrow closures are used in this codebase (`() => { ... }` throughout the
	 * specs, `(candidate) => expr` in WheelsTest), so they are in scope. Bodies
	 * are brace-matched with string literals skipped; callers strip comments first.
	 */
	private array function $requestParamClosureBodies(required string source) {
		var bodies = [];
		var pos = 1;
		var at = 0;
		var n = Len(arguments.source);

		// 1. function(...) / function (...) closures.
		while (true) {
			at = FindNoCase("function", arguments.source, pos);
			if (!at) {
				break;
			}
			pos = at + 8;
			// Must be the keyword, not the tail of an identifier ($myfunction / myfunction).
			if (at > 1 && $isIdentChar(Mid(arguments.source, at - 1, 1))) {
				continue;
			}
			var openParams = $skipWhitespaceForward(arguments.source, at + 8);
			if ($charAt(arguments.source, openParams) != "(") {
				continue;
			}
			var closeParams = $matchingParen(arguments.source, openParams);
			if (!closeParams) {
				continue;
			}
			var params = Mid(arguments.source, openParams + 1, closeParams - openParams - 1);
			if (!$hasRequestParamName(params)) {
				continue;
			}
			var bodyStart = $skipWhitespaceForward(arguments.source, closeParams + 1);
			if ($charAt(arguments.source, bodyStart) != "{") {
				continue;
			}
			var bodyEnd = $matchingBrace(arguments.source, bodyStart);
			if (!bodyEnd) {
				continue;
			}
			ArrayAppend(bodies, Mid(arguments.source, bodyStart, bodyEnd - bodyStart + 1));
		}

		// 2. Arrow closures: (params) => body or param => body.
		pos = 1;
		while (true) {
			at = Find("=>", arguments.source, pos);
			if (!at) {
				break;
			}
			pos = at + 2;
			var before = $skipWhitespaceBack(arguments.source, at - 1);
			if (before < 1) {
				continue;
			}
			var params = "";
			if ($charAt(arguments.source, before) == ")") {
				var openParen = $matchingOpenParen(arguments.source, before);
				if (!openParen) {
					continue;
				}
				params = Mid(arguments.source, openParen + 1, before - openParen - 1);
			} else {
				// Single unparenthesised identifier: request => ...
				var identStart = before;
				while (identStart >= 1 && $isIdentChar(Mid(arguments.source, identStart, 1))) {
					identStart--;
				}
				params = Mid(arguments.source, identStart + 1, before - identStart);
			}
			if (!$hasRequestParamName(params)) {
				continue;
			}
			var after = $skipWhitespaceForward(arguments.source, at + 2);
			if ($charAt(arguments.source, after) == "{") {
				var arrowBodyEnd = $matchingBrace(arguments.source, after);
				if (arrowBodyEnd) {
					ArrayAppend(bodies, Mid(arguments.source, after, arrowBodyEnd - after + 1));
				}
			} else {
				// Expression body: up to the terminating `;`/newline, with quoted strings
				// (and their doubled-quote escapes) and comments skipped, so a `;` inside
				// a string literal cannot truncate the body (qa round 3).
				var exprEnd = $arrowExpressionEnd(arguments.source, after);
				ArrayAppend(bodies, Mid(arguments.source, after, exprEnd - after));
			}
		}

		return bodies;
	}

	private string function $charAt(required string source, required numeric position) {
		if (arguments.position < 1 || arguments.position > Len(arguments.source)) {
			return "";
		}
		return Mid(arguments.source, arguments.position, 1);
	}

	private boolean function $isIdentChar(required string ch) {
		return Find(arguments.ch, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$") > 0;
	}

	private numeric function $skipWhitespaceForward(required string source, required numeric position) {
		var i = arguments.position;
		var n = Len(arguments.source);
		while (i <= n) {
			var code = Asc(Mid(arguments.source, i, 1));
			if (code != 32 && code != 9 && code != 10 && code != 12 && code != 13) {
				break;
			}
			i++;
		}
		return i;
	}

	private numeric function $skipWhitespaceBack(required string source, required numeric position) {
		var i = arguments.position;
		while (i >= 1) {
			var code = Asc(Mid(arguments.source, i, 1));
			if (code != 32 && code != 9 && code != 10 && code != 12 && code != 13) {
				break;
			}
			i--;
		}
		return i;
	}

	/** Forward paren match with string literals skipped; returns the ")" position or 0. */
	private numeric function $matchingParen(required string source, required numeric openPosition) {
		var depth = 0;
		var i = arguments.openPosition;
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
			if (ch == "(") {
				depth++;
			} else if (ch == ")") {
				depth--;
				if (depth == 0) {
					return i;
				}
			}
			i++;
		}
		return 0;
	}

	/** Backward paren match from a ")" (parameter lists are simple; no nested parens expected). */
	private numeric function $matchingOpenParen(required string source, required numeric closePosition) {
		var depth = 0;
		var i = arguments.closePosition;
		while (i >= 1) {
			var ch = Mid(arguments.source, i, 1);
			if (ch == ")") {
				depth++;
			} else if (ch == "(") {
				depth--;
				if (depth == 0) {
					return i;
				}
			}
			i--;
		}
		return 0;
	}

	/**
	 * End position (exclusive) of an arrow-expression body starting at `start`: the
	 * first `;`, CR or LF outside a quoted string or comment, or Len(source)+1.
	 *
	 * String handling matches the CFML literals this codebase uses: double- and
	 * single-quoted strings with doubled-quote escapes (`""`, `''`). Backslash is an
	 * ordinary character (CFML does not backslash-escape quotes). Block comments
	 * (`/* ... *\/`) are skipped so their semicolons do not terminate the body; a
	 * `//` comment ends the expression at its newline (which is the line end
	 * anyway).
	 */
	private numeric function $arrowExpressionEnd(required string source, required numeric start) {
		var i = arguments.start;
		var n = Len(arguments.source);
		var quoteChar = "";
		while (i <= n) {
			var ch = Mid(arguments.source, i, 1);
			if (quoteChar != "") {
				if (ch == quoteChar) {
					if (Mid(arguments.source, i + 1, 1) == quoteChar) {
						// Doubled-quote escape: stay inside the literal.
						i += 2;
						continue;
					}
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
			if (ch == "/" && Mid(arguments.source, i + 1, 1) == "*") {
				var closeComment = Find("*/", arguments.source, i + 2);
				if (closeComment) {
					i = closeComment + 2;
					continue;
				}
				return n + 1;
			}
			if (ch == "/" && Mid(arguments.source, i + 1, 1) == "/") {
				var lineEnd = Find(Chr(10), arguments.source, i);
				return lineEnd ? lineEnd : n + 1;
			}
			if (ch == ";" || ch == Chr(10) || ch == Chr(13)) {
				return i;
			}
			i++;
		}
		return n + 1;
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
