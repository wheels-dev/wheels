/**
 * Structural guard for issue #4732 / #4734 review.
 *
 * Adobe CF resolves the cfzip tag class when the template containing it is
 * compiled. `wheels.Global` includes global/tags.cfm, so keeping the tag there
 * made every application start depend on Adobe's optional "zip" CF package: on
 * a cold image whose package install had not finished, the first request in
 * onApplicationStart threw
 *   coldfusion.server.ServiceFactory$ModuleNotAvailableException:
 *   The zip package is not installed.
 * and the application scope stayed poisoned until a restart.
 *
 * The tag now lives in lazily included global/zip.cfm and global/zip-list.cfm.
 * They are handed arguments ONLY through the caller's local scope: `Global`
 * is mixed onto application.wo, an application-scoped singleton, so any
 * `variables.` handoff state would be shared across requests. The operation is
 * selected by include target, not by "whichever variable exists", so a
 * concurrent request cannot make the include silently do nothing.
 *
 * This gate is deliberately a STRUCTURAL scan, not a runtime assertion: a spec
 * cannot unload a CF package. The runtime revert evidence is the local Adobe
 * 2023 container with `cfpm uninstall zip` — develop (tags.cfm holds the tag)
 * returns HTTP 500 on /, this branch boots and returns 200 (see PR #4734).
 * The scan fails against the pre-fix source at several assertions (cfzip in
 * tags.cfm, no lazy templates, no per-call handoff), which is why it is the
 * regression gate for the compile-order defect.
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("Cross-engine guard: application start does not compile cfzip (issue ##4732)", () => {

			it("global/tags.cfm contains no cfzip tag call", () => {
				// Built by concatenation so this spec's own source never matches.
				var token = "cf" & "zip";
				var source = $stripComments(fileRead(ExpandPath("/wheels/global/tags.cfm")));
				// Positive control: the scan must still see code after comment
				// stripping, or the "no tag" assertions below would be vacuous.
				expect(findNoCase("public any function $zip", source)).toBeGT(0);
				expect(reFindNoCase(token & "\s*\(", source)).toBe(0);
				expect(reFindNoCase("<" & token, source)).toBe(0);
			});

			it("the lazily included templates are the only place the tag lives", () => {
				var token = "cf" & "zip";
				// comment-stripped: the call itself must match, not prose about it.
				var writeTemplate = $stripComments(fileRead(ExpandPath("/wheels/global/zip.cfm")));
				var listTemplate = $stripComments(fileRead(ExpandPath("/wheels/global/zip-list.cfm")));
				expect(reFindNoCase(token & "\s*\(", writeTemplate)).toBeGT(0);
				expect(reFindNoCase(token & "\s*\(\s*action\s*=\s*""list""", listTemplate)).toBeGT(0);
			});

			it("Global.$zip selects the operation by include target", () => {
				var source = $stripComments(fileRead(ExpandPath("/wheels/global/tags.cfm")));
				expect(findNoCase('include "/wheels/global/zip.cfm"', source)).toBeGT(0);
				expect(findNoCase('include "/wheels/global/zip-list.cfm"', source)).toBeGT(0);
			});

			it("no handoff state is left on the application-scoped singleton", () => {
				var source = $stripComments(fileRead(ExpandPath("/wheels/global/tags.cfm")));
				// Any variables.$zip* state would be shared by every request using
				// application.wo; arguments must travel through local scope only.
				expect(reFindNoCase("variables\.\$zip", source)).toBe(0);
				expect(reFindNoCase("\$zipArgs", source)).toBe(0);
				expect(reFindNoCase("\$zipListFile", source)).toBe(0);
				expect(reFindNoCase("\$zipListResult", source)).toBe(0);
			});

			it("the per-call handoff is cleared in a finally", () => {
				var source = $stripComments(fileRead(ExpandPath("/wheels/global/tags.cfm")));
				// local. is per-call and dies with the call; the finally is belt and
				// suspenders for an include that throws mid-operation.
				expect(findNoCase('include "/wheels/global/zip.cfm"', source)).toBeGT(0);
				expect(findNoCase('} finally {', source)).toBeGT(0);
				expect(findNoCase('StructDelete(local, "args")', source)).toBeGT(0);
				expect(findNoCase('StructDelete(local, "zipFile")', source)).toBeGT(0);
			});

			it("the include cannot silently do nothing when state is missing", () => {
				var writeTemplate = $stripComments(fileRead(ExpandPath("/wheels/global/zip.cfm")));
				var listTemplate = $stripComments(fileRead(ExpandPath("/wheels/global/zip-list.cfm")));
				// Pre-fix the shared template branched on structKeyExists(variables, ...)
				// and ran nothing when both were absent; the split templates have no
				// such branch, and a missing local argument makes cfzip throw.
				expect(reFindNoCase("StructKeyExists\s*\(\s*variables", writeTemplate)).toBe(0);
				expect(reFindNoCase("StructKeyExists\s*\(\s*variables", listTemplate)).toBe(0);
				expect(reFindNoCase("StructKeyExists\s*\(\s*local", writeTemplate)).toBe(0);
			});

		});

	}

	/**
	 * Strip CFML comments before source-scanning (Anti-Pattern 14). Deliberately
	 * line-oriented rather than one giant lazy regex: the block regex is fine on
	 * these small templates, and this keeps the tag-comment/`//` cases separate.
	 */
	private string function $stripComments(required string source) {
		local.stripped = reReplace(arguments.source, "<!---[\s\S]*?--->", "", "all");
		local.stripped = reReplace(local.stripped, "/\*[\s\S]*?\*/", "", "all");
		// Whole-line // comments only. A multi-line-flag regex is not portable
		// across engines here ((?m) is not honoured by Lucee's regex flavour, and
		// the "rest of file after the first //" behaviour would make the scan
		// vacuously green). Positive control below proves the scan still sees code.
		local.lines = ListToArray(local.stripped, Chr(10));
		local.kept = [];
		for (local.line in local.lines) {
			if (Len(Trim(local.line)) && Left(Trim(local.line), 2) != "//") {
				ArrayAppend(local.kept, local.line);
			}
		}
		return ArrayToList(local.kept, Chr(10));
	}

}
