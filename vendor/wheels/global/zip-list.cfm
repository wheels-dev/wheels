<!---
	Lazy home for cfzip action="list" (issue #4732, JVM-free RustCFML path).

	JVM engines list entries through java.util.zip in
	wheels.Global.$zipEntryNames(); RustCFML has no java.util.zip and uses this
	tag. Split from zip.cfm so the requested operation is selected by include
	target, not by ambient shared state: there is no branch that can silently do
	nothing.

	Inputs come through the caller's local scope: local.zipFile. Output is
	appended to local.zipNames, which the caller returns.
--->
<cfscript>
	local.listResult = cfzip(action = "list", file = local.zipFile, name = "local.zipListResult");
	if (!IsQuery(local.listResult) && IsDefined("local.zipListResult") && IsQuery(local.zipListResult)) {
		local.listResult = local.zipListResult;
	}
	if (IsQuery(local.listResult)) {
		for (local.row in local.listResult) {
			ArrayAppend(local.zipNames, local.row.name);
		}
	}
</cfscript>
