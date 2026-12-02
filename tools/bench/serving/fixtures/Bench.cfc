component extends="Controller" {

	function seed() {
		local.ds = application.wheels.dataSourceName;
		queryExecute("DROP TABLE IF EXISTS bench_items", [], {datasource = local.ds});
		queryExecute("CREATE TABLE bench_items (id INTEGER PRIMARY KEY, name VARCHAR(50), body VARCHAR(200))", [], {datasource = local.ds});
		for (local.i = 1; local.i <= 200; local.i++) {
			queryExecute("INSERT INTO bench_items (id, name, body) VALUES (?, ?, ?)", [local.i, "item #local.i#", "body text body text body text body text body text body text"], {datasource = local.ds});
		}
		renderText("seeded");
	}
	function list() {
		// Same contract as bench-plain.cfm: 20 rows + one detail row, two queries.
		// No page= argument, so Wheels does not take the pagination branch (COUNT +
		// ids + rows); pagination is deliberately not part of this measurement.
		local.rows = model("BenchItem").findAll(order="id", maxRows=20);
		local.d = model("BenchItem").findByKey(1);
		local.detail = {id=local.d.id, name=local.d.name, body=local.d.body};
		renderText(SerializeJSON({items=local.rows, detail=local.detail}));
	}
	function detail() {
		local.row = model("BenchItem").findByKey(params.id ?: (params.key ?: 1));
		renderText(SerializeJSON(local.row));
	}
	function profile() {
		local.t0 = GetTickCount();
		local.rows = model("BenchItem").findAll(order="id", maxRows=20);
		local.t1 = GetTickCount();
		local.row = model("BenchItem").findByKey(1);
		local.t2 = GetTickCount();
		renderText(SerializeJSON({dbListMs=local.t1-local.t0, dbDetailMs=local.t2-local.t1, totalMs=local.t2-local.t0, count=local.rows.recordCount}));
	}
}
