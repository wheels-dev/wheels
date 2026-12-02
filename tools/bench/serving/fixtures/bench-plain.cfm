<cfscript>
	local.q = queryExecute("SELECT id, name, body FROM bench_items ORDER BY id LIMIT 20", [], {datasource: application.wheels.dataSourceName});
	local.row = queryExecute("SELECT id, name, body FROM bench_items WHERE id = 1", [], {datasource: application.wheels.dataSourceName});
	cfcontent(type="application/json");
	// Identical contract to Bench.list: 20 rows + one detail row; no timing fields.
	local.detail = {id=local.row.id, name=local.row.name, body=local.row.body};
	writeOutput(SerializeJSON({items=local.q, detail=local.detail}));
</cfscript>
