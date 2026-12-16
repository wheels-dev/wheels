/**
 * In-memory stand-in for a `wheels.wheelstest.dbtemplate` strategy, used by
 * DatabaseTemplatePrepareSpec. It answers from the `fake` struct the spec owns
 * and appends what it was asked to do to `fake.log.calls`.
 */
component output="false" {

	public any function init(required struct fake) {
		variables.fake = arguments.fake;
		return this;
	}

	public string function strategyName() {
		return "fake";
	}

	public string function databaseName(required string dataSource) {
		return variables.fake.templateName;
	}

	public numeric function objectCount(required string dataSource) {
		return variables.fake.objects;
	}

	public void function reset(required string dataSource) {
		ArrayAppend(variables.fake.log.calls, "reset");
		variables.fake.objects = 0;
		variables.fake.tableExists = false;
		variables.fake.storedState = "";
		variables.fake.storedJson = "";
	}

	public struct function cloneDatabase(
		required string dataSource,
		required string templateName,
		required string target,
		string adminDataSource = ""
	) {
		ArrayAppend(variables.fake.log.calls, "clone:" & arguments.templateName & ">" & arguments.target);
		return {replaced = false};
	}

}
