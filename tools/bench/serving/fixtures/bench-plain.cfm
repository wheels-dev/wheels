<cfscript>
	local.t0 = GetTickCount();
	local.q = queryExecute("SELECT id, name, body FROM bench_items ORDER BY id LIMIT 20", [], {datasource: application.wheels.dataSourceName});
	local.t1 = GetTickCount();
	local.row = queryExecute("SELECT id, name, body FROM bench_items WHERE id = 1", [], {datasource: application.wheels.dataSourceName});
	local.t2 = GetTickCount();
	cfcontent(type="application/json");
	writeOutput(SerializeJSON({items=local.q, detail=local.row, dbListMs=local.t1-local.t0, dbDetailMs=local.t2-local.t1, totalMs=local.t2-local.t0}));
</cfscript>
