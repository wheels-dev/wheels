<!---
	Lazy home for the cfzip tag (issue #4732).

	This file is included by wheels.Global.$zip() only when a zip operation is
	actually performed. Adobe CF resolves the cfzip tag class when a template
	containing it is compiled; because global/tags.cfm is compiled into
	wheels.Global at application start, keeping the tag there made startup
	depend on Adobe's optional "zip" CF package. On a cold image the first
	request then threw
	  coldfusion.server.ServiceFactory$ModuleNotAvailableException:
	  The zip package is not installed.
	and the application stayed poisoned until a restart. Including this file
	lazily keeps plugin-free starts independent of the package; a real zip
	operation without it still fails loudly here.

	$zip() sets variables.$zipArgs (prepared cfzip attribute struct) or, for the
	JVM-free RustCFML list path, variables.$zipListFile. It removes them after.
--->
<cfif StructKeyExists(variables, "$zipListFile")>
	<cfzip action="list" file="#variables.$zipListFile#" name="variables.$zipListResult">
<cfelse>
	<cfzip attributeCollection="#variables.$zipArgs#">
</cfif>
