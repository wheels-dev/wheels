/**
 * The debug bar's complexity panel (wheels.wheelstest.system.CodeComplexity) mirrors
 * the CI gate at tools/code-quality/cfml-complexity.py. These specs pin the parser
 * fixes from #4799: a `function name(` inside a string literal is not a function,
 * JavaScript functions inside a script block in a .cfm template are not CFML
 * functions, and decision words inside strings, comments or script blocks do not
 * count as decisions.
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("CodeComplexity mirrors the complexity gate's masking (##4799)", () => {

			var cc = new wheels.wheelstest.system.CodeComplexity();
			// Lucee parses a literal tag opener inside a string as a tag; build the
			// angle bracket separately (a raw angle bracket in a literal confuses engines).
			var angleOpen = chr(60);
			var angleClose = chr(62);

			var cfcFixture = ArrayToList([
				'// comment line 1',
				'/* block comment',
				'   spanning lines 2-3 */',
				'component {',
				'',
				'	public string function realOne(required string s) {',
				'		local.generated = "function up() {" & chr(10) & "}";',
				'		local.msg = "if (a and b) { not a decision }";',
				'		if (len(arguments.s)) {',
				'			return local.msg;',
				'		}',
				'		return local.generated;',
				'	}',
				'',
				'}'
			], chr(10));

			var cfmFixture = ArrayToList([
				angleOpen & '!--- a template comment',
				'     spanning two lines ---' & angleClose,
				angleOpen & 'cfscript>',
				'	local.x = 1;',
				'	if (local.x) {',
				'		local.x = 2;',
				'	}',
				angleOpen & '/cfscript>',
				angleOpen & 'script>',
				'	function wheelsCopyErrorPayload(e) {',
				'		if (e && e.message) { return "{}"; }',
				'		return "";',
				'	}',
				'	function wheelsFilterTrace(t) { return t; }',
				angleOpen & '/script>'
			], chr(10));

			it("does not count a function declared inside a string literal", () => {
				expect(cc.$countFunctions(cfcFixture)).toBe(1);
			});

			it("does not count JavaScript functions inside a script block", () => {
				expect(cc.$countFunctions(cfmFixture)).toBe(0);
			});

			it("does not count decisions inside strings or comments", () => {
				// 1 base + the one real `if`; the string's `if`/`and` do not count
				expect(cc.$cyclomatic(cfcFixture)).toBe(2);
			});

			it("does not count decisions inside a script block", () => {
				// 1 base + the one CFML `if`; the JS `if`/`&&` do not count
				expect(cc.$cyclomatic(cfmFixture)).toBe(2);
			});

			it("still counts tag-based cffunction and cfif", () => {
				var tag = ArrayToList([
					angleOpen & 'cfcomponent>',
					angleOpen & 'cffunction name="fromTag">',
					angleOpen & 'cfif x>',
					angleOpen & 'cfset y = 1>',
					angleOpen & '/cfif>',
					angleOpen & '/cffunction>',
					angleOpen & '/cfcomponent>'
				], chr(10));
				expect(cc.$countFunctions(tag)).toBe(1);
				expect(cc.$cyclomatic(tag)).toBe(2);
			});

		});

	}

}
