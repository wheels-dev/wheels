/**
 * #4763 slice 2: autoLink over documents larger than Adobe u27's ~64KB regex cap.
 *
 * The behavioural cases feed >64KB text to autoLink (URLs at the start, middle and
 * end, an existing anchor, trailing punctuation). On Lucee/Adobe pinned these also
 * pass with the old unbounded ReFind, so the source guard is the mutation proof:
 * it fails if the loop goes back to running its regex over the whole text, or if
 * the helper loses its bounded windows or reintroduces the malformed `[^\s\b]`
 * pattern Adobe u26 rejects.
 */
component extends="wheels.WheelsTest" {

	function run() {

		g = application.wo;

		describe("autoLink on large documents (##4763)", () => {

			beforeEach(() => {
				_controller = g.controller(name="dummy");
				pad = RepeatString("Lorem ipsum dolor sit amet consectetur adipiscing elit. ", 1700);
			});

			it("links URLs and emails at the start, middle and end of a >64KB text", () => {
				expect(Len(pad)).toBeGT(64000);
				var text = "Start http://example.com/one " & pad
					& " mid www.example.com/two " & pad
					& " email dev@example.com " & pad
					& " end https://example.com/three";
				var args = {text = text, encode = false};
				var result = _controller.autoLink(argumentCollection = args);
				expect(result).toInclude('<a href="http://example.com/one">http://example.com/one</a>');
				expect(result).toInclude('<a href="http://www.example.com/two">www.example.com/two</a>');
				expect(result).toInclude('<a href="mailto:dev@example.com">dev@example.com</a>');
				expect(result).toInclude('<a href="https://example.com/three">https://example.com/three</a>');
				expect($count(result, "<a href=")).toBe(4);
			});

			it("does not relink inside an existing anchor in a >64KB text", () => {
				var keep = '<a href="http://example.com/keep">http://example.com/keep</a>';
				var text = keep & " " & pad & " http://example.com/new";
				var args = {text = text, encode = false};
				var result = _controller.autoLink(argumentCollection = args);
				expect(result).toInclude(keep);
				expect(result).toInclude('<a href="http://example.com/new">http://example.com/new</a>');
				expect($count(result, "<a href=")).toBe(2);
			});

			it("trims trailing punctuation from a URL in a >64KB text", () => {
				var text = pad & " See http://example.com/x, ok";
				var args = {text = text, encode = false};
				var result = _controller.autoLink(argumentCollection = args);
				expect(result).toInclude('<a href="http://example.com/x">http://example.com/x</a>, ok');
			});

			it("runs no regex over the whole text and keeps the window under the cap", () => {
				var source = $stripComments(FileRead(ExpandPath("/wheels/view/links.cfc")));

				// The loop must go through the bounded matcher, never ReFindNoCase over
				// arguments.text directly.
				expect(Find("ReFindNoCase(arguments.regex, arguments.text", source)).toBe(0);
				expect(
					Find("$findAutoLinkMatch(arguments.text, arguments.regex, local.startPosition)", source)
				).toBeGT(0);
				// Bounded windows, both below the 64KB cap.
				expect(Find("local.window = 32000", source)).toBeGT(0);
				expect(Find("local.maxWindow = 60000", source)).toBeGT(0);
				expect(Find("ReFindNoCase(arguments.regex, local.slice", source)).toBeGT(0);
				// No whole-document regex for anchors or punctuation left.
				expect(Find("ReMatchNoCase(", source)).toBe(0);
				expect(Find("ReReplaceNoCase(", source)).toBe(0);
				expect(Find("$findAnchorTags(", source)).toBeGT(0);
				expect(Find("$autoLinkPunctuation(", source)).toBeGT(0);
				// The malformed class Adobe u26 rejects is gone (backspace escape in a class).
				expect(Find("[^\s\b]", source)).toBe(0);
			});

		});
	}

	private numeric function $count(required string haystack, required string needle) {
		var count = 0;
		var pos = 1;
		while (true) {
			var at = Find(arguments.needle, arguments.haystack, pos);
			if (!at) {
				break;
			}
			count++;
			pos = at + Len(arguments.needle);
		}
		return count;
	}

	/**
	 * Strip comments before source scanning (anti-pattern 14), line-anchored so a
	 * regex never runs over the file and doc comments cannot satisfy the guards.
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
