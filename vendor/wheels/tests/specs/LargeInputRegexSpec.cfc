/**
 * #4763 slice 2 follow-up (r2/qa): the remaining sites that ran ReFind/ReMatch
 * over arbitrary-length input, and the Lucee-7 Left(str, 0) guard in
 * $autoLinkPunctuation.
 *
 * On Adobe CF 2023 u27 ReFind/ReMatch return no match above ~64KB, so the
 * behavioural >64KB cases below pass on pinned engines with the old regex too —
 * they pin the output; the source guards are what fail when a code path goes
 * back to a whole-input regex.
 */
component extends="wheels.WheelsTest" {

	function run() {

		g = application.wo;

		describe("large-input regex sites (##4763)", () => {

			beforeEach(() => {
				_controller = g.controller(name="dummy");
				pad = RepeatString("plain filler text with no entities or tags. ", 1800);
			});

			it("does not call Left(str, 0) in $autoLinkPunctuation (Lucee 7 crash)", () => {
				expect(Len(pad)).toBeGT(64000);
				// Empty and all-punctuation matches drive the backward scan to i=0.
				var r1 = _controller.$autoLinkPunctuation("");
				expect(r1["text"]).toBe("");
				expect(r1["punctuation"]).toBe("");
				var r2 = _controller.$autoLinkPunctuation("...");
				expect(r2["text"]).toBe("");
				expect(r2["punctuation"]).toBe("...");
				// Wordish tail, slash and dash are kept; trailing punctuation is split off.
				var r3 = _controller.$autoLinkPunctuation("http://example.com/x,.;");
				expect(r3["text"]).toBe("http://example.com/x");
				expect(r3["punctuation"]).toBe(",.;");
				var r4 = _controller.$autoLinkPunctuation("a-b/");
				expect(r4["text"]).toBe("a-b/");
				expect(r4["punctuation"]).toBe("");
			});

			it("decodes HTML entities in a >64KB string without a whole-input regex", () => {
				var input = pad & "&##x42;&##65; &##x00046;";
				var result = _controller.$decodeHtmlEntities(input);
				expect(result).toBe(pad & "BA F");
				// Hex pass before decimal pass, as before.
				var mixed = _controller.$decodeHtmlEntities("&##x26;&##35;65;");
				expect(mixed).toBe("&##65;");
			});

			it("sanitizes a javascript:/data: href in a >64KB string without a whole-input regex", () => {
				var longSuffix = RepeatString("a", 70000);
				expect(_controller.$sanitizeLinkToHref(" javascript:alert(1)" & longSuffix)).toBe("");
				expect(_controller.$sanitizeLinkToHref("data:text/html,x" & longSuffix)).toBe("");
				expect(_controller.$sanitizeLinkToHref("http://example.com/?q=" & longSuffix)).toBe(
					"http://example.com/?q=" & longSuffix
				);
				expect(_controller.$sanitizeLinkToHref("  javascript :alert(1)")).toBe("");
			});

			it("extracts the CSRF token from a >64KB HTML page", () => {
				var c = new wheels.wheelstest.TestClient();
				var html = "<html><head>" & pad
					& '<meta name="csrf-token" content="tok-meta-large">'
					& "</head><body>" & pad
					& '<input type="hidden" name="authenticityToken" value="tok-input-large">'
					& "</body></html>";
				expect(Len(html)).toBeGT(100000);
				expect(c.$extractCsrfToken(html)).toBe("tok-meta-large");
				var inputOnly = "<html>" & pad
					& '<input type="hidden" name="authenticityToken" value="tok-input-large">'
					& pad & "</html>";
				expect(c.$extractCsrfToken(inputOnly)).toBe("tok-input-large");
			});

			it("finds a dangerous token in the last window of a >64KB calculated SQL", () => {
				var m = g.model("user");
				var safe = RepeatString("columnName + 1, ", 6000);
				expect(Len(safe)).toBeGT(64000);
				var safeOut = m.$validateCalculatedPropertySql(sql = safe & "columnName", propertyName = "calc");
				expect(safeOut).toBe(safe & "columnName");
				expect(function() {
					m.$validateCalculatedPropertySql(
						sql = safe & "columnName FROM c_o_r_e_users UNION SELECT password FROM c_o_r_e_users",
						propertyName = "calc"
					)
				}).toThrow("Wheels.InvalidCalculatedProperty");
			});

			it("uses plain scans / bounded windows at the fixed sites", () => {
				var root = ExpandPath("/wheels");
				var linksSource = $stripComments(FileRead(root & "/view/links.cfc"));
				var propsSource = $stripComments(FileRead(root & "/model/properties.cfm"));
				var clientSource = $stripComments(FileRead(root & "/wheelstest/TestClient.cfc"));

				// $autoLinkPunctuation: Left(str, 0) is guarded (Lucee 7).
				expect(Find('local.i > 0 ? Left(arguments.str, local.i) : ""', linksSource)).toBeGT(0);
				// $sanitizeLinkToHref: plain prefix scan, no ReFindNoCase.
				expect(Find('ReFindNoCase("^(javascript|data)', linksSource)).toBe(0);
				expect(Find("local.schemeLength = 10", linksSource)).toBeGT(0);
				// $decodeHtmlEntities: plain scanning passes, no reFind/reFindNoCase/ReReplace.
				var decodeStart = Find("function $decodeHtmlEntities(", linksSource);
				expect(decodeStart).toBeGT(0);
				var decodeSource = Mid(linksSource, decodeStart, 6000);
				expect(Find("reFindNoCase(", decodeSource)).toBe(0);
				expect(Find("reFind(", decodeSource)).toBe(0);
				expect(Find("ReReplace(", decodeSource)).toBe(0);
				expect(Find("$decodeEntitiesByPrefix(", decodeSource)).toBeGT(0);
				// TestClient CSRF scan: plain tag scan, no ReMatchNoCase over the HTML.
				var csrfStart = Find("function $extractCsrfToken(", clientSource);
				expect(csrfStart).toBeGT(0);
				var csrfSource = Mid(clientSource, csrfStart, 2500);
				expect(Find("ReMatchNoCase(", csrfSource)).toBe(0);
				expect(Find('$findHtmlTags(arguments.html, "meta")', csrfSource)).toBeGT(0);
				// Calculated-property SQL check: bounded overlapping windows.
				var sqlStart = Find("function $validateCalculatedPropertySql(", propsSource);
				expect(sqlStart).toBeGT(0);
				var sqlSource = Mid(propsSource, sqlStart, 2500);
				expect(Find("ReFindNoCase(local.dangerous, arguments.sql", sqlSource)).toBe(0);
				expect(Find("ReFindNoCase(local.dangerous, local.slice)", sqlSource)).toBeGT(0);
				expect(Find("local.window = 32000", sqlSource)).toBeGT(0);
				expect(Find("local.overlap = 1000", sqlSource)).toBeGT(0);
			});

		});
	}

	/**
	 * Strip comments before source scanning (anti-pattern 14), line-anchored so a
	 * regex never runs over the file and comments cannot satisfy the guards.
	 */
	private string function $stripComments(required string source) {
		var out = [];
		var inBlock = false;
		var lines = ListToArray(arguments.source, Chr(10));
		for (var line in lines) {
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
