/**
 * Structural guard for issue #4732.
 *
 * Adobe CF resolves the cfzip tag class when the template containing it is
 * compiled. `wheels.Global` includes global/tags.cfm, so keeping the tag there
 * made every application start depend on Adobe's optional "zip" CF package: on
 * a cold image whose package install had not finished, the first request in
 * onApplicationStart threw
 *   coldfusion.server.ServiceFactory$ModuleNotAvailableException:
 *   The zip package is not installed.
 * and the application scope stayed poisoned until a restart. The same class of
 * failure applies to any Adobe deployment that disables the package.
 *
 * The tag now lives in global/zip.cfm (lazily included), instantiated only when $zip() is
 * actually called, so a plugin-free application never compiles a cfzip tag.
 * Unloading the package inside a spec is not possible, so this gate is a
 * structural scan; the runtime proof was done on a local Adobe 2023 container
 * with the package uninstalled (app boots 200, see PR evidence).
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("Cross-engine guard: application start does not compile cfzip (issue ##4732)", () => {

			it("global/tags.cfm contains no cfzip tag call", () => {
				// Built by concatenation so this spec's own source never matches.
				var token = "cf" & "zip";
				var source = fileRead(ExpandPath("/wheels/global/tags.cfm"));
				// Strip CFML comments before scanning (Anti-Pattern 14).
				source = reReplace(source, "<!---[\s\S]*?--->", "", "all");
				source = reReplace(source, "/\*[\s\S]*?\*/", "", "all");
				source = reReplace(source, "(?m)//.*$", "", "all");
				expect(reFindNoCase(token & "\s*\(", source)).toBe(0);
				expect(reFindNoCase("<" & token, source)).toBe(0);
			});

			it("global/zip.cfm is the one place the tag lives", () => {
				var token = "cf" & "zip";
				var source = fileRead(ExpandPath("/wheels/global/zip.cfm"));
				expect(reFindNoCase(token & "\s", source)).toBeGT(0);
			});

			it("Global.$zip still includes the lazy zip template", () => {
				var source = fileRead(ExpandPath("/wheels/global/tags.cfm"));
				expect(reFindNoCase("include\s+""/wheels/global/zip\.cfm""", source)).toBeGT(0);
			});

		});

	}

}
