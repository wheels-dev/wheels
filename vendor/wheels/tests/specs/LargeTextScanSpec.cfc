/**
 * #4763 slice 2: scans that must not run a regex over a whole large document.
 *
 * Adobe CF 2023 u27 (`2023.0.27+331060`) returns no match from ReFind/ReMatch/
 * ReMatchNoCase above ~64KB. The behavioural cases below feed >64KB inputs to
 * the scans (they would find nothing with the old regex on u27) and the source
 * guard fails if the LargeTextScan helper regains a regex call or either spec
 * goes back to scanning the whole document with ReMatch.
 */
component extends="wheels.WheelsTest" {

	function run() {
		describe("large-document source scans (##4763)", () => {

			beforeEach(() => {
				scanner = new wheels.tests._assets.LargeTextScan();
			});

			it("finds pinned() calls in a text well over 64KB", () => {
				var pad = RepeatString("// filler line with no calls at all`n", 2200);
				expect(Len(pad)).toBeGT(64000);
				var text = pad
					& 'pinned( "v4-2-0" , "upgrading/4x-1-to-4x-2" )' & Chr(10)
					& pad
					& 'pinned("v4-1-0", "upgrading/4x-0-to-4x-1")'
					& pad;
				expect(Len(text)).toBeGT(100000);
				var calls = scanner.pinnedCalls(text);
				expect(ArrayLen(calls)).toBe(2);
				expect(calls[1]).toBe('pinned( "v4-2-0" , "upgrading/4x-1-to-4x-2"');
				expect(calls[2]).toBe('pinned("v4-1-0", "upgrading/4x-0-to-4x-1"');
			});

			it("finds link() calls in a text well over 64KB", () => {
				var pad = RepeatString("filler without any calls here`n", 2400);
				var text = pad & 'link("upgrading/4x-1-to-4x-2")' & pad & 'link( "writing-tests" )' & pad;
				expect(Len(text)).toBeGT(100000);
				var calls = scanner.linkCalls(text);
				expect(ArrayLen(calls)).toBe(2);
				expect(calls[1]).toBe('link("upgrading/4x-1-to-4x-2"');
				expect(calls[2]).toBe('link( "writing-tests"');
			});

			it("finds the bad-message h1 in an error page well over 64KB", () => {
				var pad = RepeatString("<p>asset filler content</p>", 5000);
				var html = "<html><body>" & pad
					& ' <h1 id="msg">bad &lt;b&gt; value</h1> '
					& pad & "<h1>unrelated</h1>" & pad & "</body></html>";
				expect(Len(html)).toBeGT(100000);
				var headings = scanner.headingsContaining(html, "bad");
				expect(ArrayLen(headings)).toBe(1);
				expect(headings[1]).toInclude("bad");
				expect(headings[1]).toInclude("&lt;b&gt;");
				expect(headings[1]).notToInclude("unrelated");
			});

			it("does not use a regex inside the scan helper or at the old scan sites", () => {
				var root = ExpandPath("/wheels");
				var helperSource = $stripComments(FileRead(root & "/tests/_assets/LargeTextScan.cfc"));
				for (var token in ["ReFind", "ReMatch", "ReReplace"]) {
					expect(Find(token, helperSource)).toBe(0, "LargeTextScan must not use " & token);
				}
				expect(Find("Find(", helperSource)).toBeGT(0);
				expect(Find("FindNoCase(", helperSource)).toBeGT(0);

				var guidesSource = $stripComments(FileRead(root & "/tests/specs/GuidesLinkSpec.cfc"));
				expect(Find("ReMatch('pinned", guidesSource)).toBe(0, "GuidesLinkSpec still regex-scans pinned() over a file");
				expect(Find("ReMatch('link", guidesSource)).toBe(0, "GuidesLinkSpec still regex-scans link() over a file");
				expect(Find("scanner.pinnedCalls(FileRead(path))", guidesSource)).toBeGT(0);
				expect(Find("scanner.linkCalls(FileRead(root & file))", guidesSource)).toBeGT(0);

				var onerrorSource = $stripComments(FileRead(root & "/tests/specs/events/onerrorSpec.cfc"));
				expect(Find('ReMatchNoCase("<h1', onerrorSource)).toBe(0, "onerrorSpec still regex-scans the rendered page");
				expect(Find('headingsContaining(body, "bad")', onerrorSource)).toBeGT(0);
			});

		});
	}

	/**
	 * Strip comments before source scanning (anti-pattern 14), line-anchored like
	 * BareCfabortGuardSpec so a non-greedy regex never runs over large source.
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
