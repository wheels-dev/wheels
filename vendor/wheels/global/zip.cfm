<!---
	Lazy home for the cfzip write/read tag (issue #4732).

	Included by wheels.Global.$zip() only when a zip operation is actually
	performed. Adobe CF resolves the cfzip tag class when the template
	containing it is compiled; because global/tags.cfm is compiled into
	wheels.Global at application start, keeping the tag there made startup
	depend on Adobe's optional "zip" CF package. On a cold image the first
	request then threw
	  coldfusion.server.ServiceFactory$ModuleNotAvailableException:
	  The zip package is not installed.
	and the application stayed poisoned until a restart. A lazily included file
	keeps plugin-free starts independent of the package; a real zip operation
	without it still fails loudly here.

	Arguments are handed over ONLY through the caller's local scope
	(local.args): application.wo is an application-scoped singleton, so any
	variables./application. state here would be shared across requests. The
	caller clears local.args in a finally; nothing survives the call.
	The operation is selected by which template is included (this one vs
	zip-list.cfm), never by "whichever variable happens to exist".
--->
<cfscript>
	cfzip(attributeCollection = "#local.args#");
</cfscript>
