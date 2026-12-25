"""Tests for tools/code-quality/cfml-complexity.py.

Run: python3 tools/code-quality/test_cfml_complexity.py

Covers the parser artifacts fixed for #4799: a string literal containing
`function name(` must not invent a function, JavaScript `function name(` inside
a <script> block in a .cfm template must not count as a CFML function, and the
reported line number must be the true source line (not a comment-stripped one).
"""
import importlib.util
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("cfml_complexity", os.path.join(HERE, "cfml-complexity.py"))
cx = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cx)

# A .cfc with: a comment before the function (line numbers must stay true), a
# string literal containing a function declaration (the generated-migration-source
# shape), a string containing braces and decision words, and a real function.
CFC_FIXTURE = '''// comment line 1
/* block comment
   spanning lines 2-3 */
component {

\tpublic string function realOne(required string s) {
\t\tlocal.generated = "function up() {" & chr(10) & "}";
\t\tlocal.msg = "if (a and b) { not a decision }";
\t\tif (len(arguments.s)) {
\t\t\treturn local.msg;
\t\t}
\t\treturn local.generated;
\t}

}
'''

# A .cfm template: JS functions inside a <script> block (which can never be
# instrumented) must not be counted, nor their `if`/`&&` counted as decisions.
CFM_FIXTURE = '''<!--- a template comment
     spanning two lines --->
<cfscript>
\tlocal.x = 1;
\tif (local.x) {
\t\tlocal.x = 2;
\t}
</cfscript>
<script>
\tfunction wheelsCopyErrorPayload(e) {
\t\tif (e && e.message) { return "{}"; }
\t\treturn "";
\t}
\tfunction wheelsFilterTrace(t) { return t; }
</script>
'''


class ComplexityParserArtifacts(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.cfc = os.path.join(self.tmp.name, "Fixture.cfc")
        self.cfm = os.path.join(self.tmp.name, "fixture.cfm")
        with open(self.cfc, "w") as fh:
            fh.write(CFC_FIXTURE)
        with open(self.cfm, "w") as fh:
            fh.write(CFM_FIXTURE)

    def tearDown(self):
        self.tmp.cleanup()

    def test_string_literal_function_is_not_a_function(self):
        names = [r["function"] for r in cx.analyze_file(self.cfc)]
        self.assertEqual(["realOne"], names)

    def test_script_block_functions_are_not_counted(self):
        names = [r["function"] for r in cx.analyze_file(self.cfm)]
        self.assertNotIn("wheelsCopyErrorPayload", names)
        self.assertNotIn("wheelsFilterTrace", names)

    def test_line_numbers_are_true_source_lines(self):
        rows = {r["function"]: r for r in cx.analyze_file(self.cfc)}
        # `public string function realOne` is on line 6 of CFC_FIXTURE
        self.assertEqual(rows["realOne"]["line"], CFC_FIXTURE.split("\n").index("\tpublic string function realOne(required string s) {") + 1)

    def test_decisions_inside_strings_and_comments_are_not_counted(self):
        rows = {r["function"]: r for r in cx.analyze_file(self.cfc)}
        # realOne: 1 base + `if (len(arguments.s))` only (the string's `if`/`and` do not count)
        self.assertEqual(rows["realOne"]["complexity"], 2)

    def test_script_block_decisions_are_not_counted(self):
        rows = {r["function"]: r for r in cx.analyze_file(self.cfm)}
        # <template>: 1 base + the one CFML `if`; the JS `if`/`&&` in <script> do not count
        self.assertEqual(rows["<template>"]["complexity"], 2)

    def test_mask_preserves_length_and_line_count(self):
        for text in (CFC_FIXTURE, CFM_FIXTURE):
            masked = cx._mask(text)
            self.assertEqual(len(masked), len(text))
            self.assertEqual(masked.count("\n"), text.count("\n"))

    def test_tag_cffunction_is_still_found_with_masked_strings(self):
        tag = '<cfcomponent>\n<cffunction name="fromTag">\n<cfif x>\n<cfset y = 1>\n</cfif>\n</cffunction>\n</cfcomponent>\n'
        path = os.path.join(self.tmp.name, "Tag.cfc")
        with open(path, "w") as fh:
            fh.write(tag)
        rows = {r["function"]: r for r in cx.analyze_file(path)}
        self.assertIn("fromTag", rows)
        self.assertEqual(rows["fromTag"]["line"], 2)
        self.assertEqual(rows["fromTag"]["complexity"], 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
