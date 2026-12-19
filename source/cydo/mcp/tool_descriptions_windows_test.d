module cydo.mcp.tool_descriptions_windows_test;

version (unittest):

import cydo.domain.task_types.definition : TaskTypeConfig, TaskTypeDef;
import cydo.foundation.platform.features : Platform;
import cydo.mcp.tool_descriptions : RenderedCydoToolsOptions, buildCydoSessionTools, checkConfiguredToolDescriptions;
import std.algorithm : any, canFind;
import std.exception : collectException;

@("Windows session tools omit WaitUntil even when requested")
unittest
{
	auto types = [TaskTypeDef(name: "review")];
	auto options = RenderedCydoToolsOptions(includeWaitUntil: true);
	assert(buildCydoSessionTools(types, [], "review", null, options, Platform.linux)
		.includeTools.canFind("WaitUntil"));
	assert(!buildCydoSessionTools(types, [], "review", null, options, Platform.windows)
		.includeTools.canFind("WaitUntil"));
}

@("Description audits retain UnsandboxedCommand while Windows session construction rejects it")
unittest
{
	TaskTypeConfig config;
	config.types = [TaskTypeDef(name: "review")];
	auto violations = checkConfiguredToolDescriptions(config, 1);
	assert(violations.any!(violation => violation.taskType == "review"
		&& violation.toolName == "UnsandboxedCommand"));
	auto options = RenderedCydoToolsOptions(includeUnsandboxedCommand: true);
	auto error = collectException(buildCydoSessionTools(config.types, [], "review", null, options, Platform.windows));
	assert(error !is null);
	assert(error.msg == "UnsandboxedCommand: unsandboxed command execution is unsupported on Windows", error.msg);
}
