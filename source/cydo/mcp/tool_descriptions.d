module cydo.mcp.tool_descriptions;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireFeature, supportsFeature;

import cydo.foundation.json : JSONFragment, jsonParse, toJson;

import cydo.domain.task_types.definition : waitUntilAllowed;
import cydo.domain.task_types.definition : TaskTypeConfig, TaskTypeDef, UserEntryPointDef,
	ContinuationDef, CreatableTaskDef, WorktreeMode,
	formatCompactCreatableTaskTypeToolSummary, formatCompactCreatableEntryPointToolSummary,
	formatCompactHandoffToolSummary, formatCompactSwitchModeToolSummary,
	formatCompactSingletonToolSummary, isInteractive, singletonsOfferedTo;
import cydo.mcp.binding : SchemaObj, ToolDef, ToolsList, buildToolsListJson;
import cydo.mcp.tools : CydoTools, handoffToolDescription, taskToolDescription;

/// Approximates Claude Code 2.1.185's roughly 2048-character truncation
/// trigger: Claude Code retained 2047 characters and appended the
/// 14-character `...[truncated]` marker, so CyDo uses a deliberate about-48-
/// character safety margin against version drift.
enum size_t mcpToolDescriptionMaxChars = 2000;

struct RenderedCydoToolsOptions
{
	bool includeBash = true;
	bool includeAsk = true;
	bool includeAnswer = true;
	bool includeUnsandboxedCommand;
	bool includeCreateWorktree;
	bool includeWaitUntil;
}

struct ToolDescriptionViolation
{
	string taskType;
	string toolName;
	size_t actualChars;
	size_t maxChars;
}

struct CydoSessionTools
{
	string[string] placeholders;
	string[] includeTools;
}

CydoSessionTools buildCydoSessionTools(
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string typeName,
	string singletons,
	RenderedCydoToolsOptions options = RenderedCydoToolsOptions.init,
	Platform platform = currentPlatform,
)
{
	auto terminal = supportsFeature(Feature.terminal, platform);
	options.includeBash = options.includeBash && supportsFeature(Feature.bash, platform) && terminal;
	options.includeWaitUntil = options.includeWaitUntil && terminal;
	if (options.includeUnsandboxedCommand)
	{
		requireFeature(Feature.unsandboxedCommand, "UnsandboxedCommand", platform);
		requireFeature(Feature.terminal, "UnsandboxedCommand", platform);
	}
	return selectCydoTools(types, entryPoints, typeName, singletons, options);
}

private CydoSessionTools selectCydoTools(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	string typeName, string singletons, RenderedCydoToolsOptions options)
{
	auto creatableTaskTypes = formatCompactCreatableTaskTypeToolSummary(types, typeName);
	auto switchModes = formatCompactSwitchModeToolSummary(types, typeName);
	auto handoffs = formatCompactHandoffToolSummary(types, typeName);
	auto creatableEntryPoints = formatCompactCreatableEntryPointToolSummary(types, entryPoints, typeName);

	string[] includeTools;
	if (options.includeBash)
		includeTools ~= "Bash";
	if (options.includeUnsandboxedCommand)
		includeTools ~= "UnsandboxedCommand";
	if (creatableTaskTypes.length > 0)
		includeTools ~= "Task";
	if (switchModes.length > 0)
		includeTools ~= "SwitchMode";
	if (handoffs.length > 0)
		includeTools ~= "Handoff";
	if (isInteractive(types, entryPoints, typeName))
		includeTools ~= "AskUserQuestion";
	if (options.includeAsk)
		includeTools ~= "Ask";
	if (options.includeAnswer)
		includeTools ~= "Answer";
	if (singletons.length > 0)
		includeTools ~= "Request";
	if (creatableEntryPoints.length > 0)
		includeTools ~= "CreateTask";
	if (options.includeWaitUntil)
		includeTools ~= "WaitUntil";
	if (options.includeCreateWorktree)
		includeTools ~= "CreateWorktree";

	return CydoSessionTools([
		"creatable_task_types": creatableTaskTypes,
		"switchmodes": switchModes,
		"handoffs": handoffs,
		"singletons": singletons,
		"creatable_entry_points": creatableEntryPoints,
	], includeTools);
}

ToolsList buildRenderedCydoToolsList(
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string typeName,
	string singletons,
	RenderedCydoToolsOptions options = RenderedCydoToolsOptions.init,
)
{
	return buildRenderedCydoToolsList(buildCydoSessionTools(types, entryPoints, typeName, singletons, options));
}

ToolsList buildRenderedCydoToolsList(CydoSessionTools tools)
{
	return jsonParse!ToolsList(buildToolsListJson!CydoTools(tools.placeholders, tools.includeTools));
}

ToolDescriptionViolation[] checkToolDescriptionViolations(
	string taskType,
	ToolsList toolsList,
	size_t maxChars = mcpToolDescriptionMaxChars,
)
{
	ToolDescriptionViolation[] violations;
	foreach (ref tool; toolsList.tools)
	{
		auto actualChars = countCodePoints(tool.description);
		if (actualChars > maxChars)
			violations ~= ToolDescriptionViolation(taskType, tool.name, actualChars,
				maxChars);
	}
	return violations;
}

ToolDescriptionViolation[] checkRenderedCydoToolDescriptionViolations(
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string typeName,
	string singletons,
	size_t maxChars = mcpToolDescriptionMaxChars,
	RenderedCydoToolsOptions options = RenderedCydoToolsOptions.init,
)
{
	return checkToolDescriptionViolations(typeName,
		buildRenderedCydoToolsList(types, entryPoints, typeName, singletons, options), maxChars);
}

ToolDescriptionViolation[] checkConfiguredToolDescriptions(
	TaskTypeConfig config, size_t maxChars)
{
	ToolDescriptionViolation[] violations;
	foreach (ref typeDef; config.types)
	{
		auto singletons = singletonsOfferedTo(config.types, config.entryPoints,
			config.singletons, typeDef.name);
		auto tools = selectCydoTools(config.types, config.entryPoints, typeDef.name,
			formatCompactSingletonToolSummary(singletons),
			RenderedCydoToolsOptions(includeUnsandboxedCommand: true, includeCreateWorktree: true,
				includeWaitUntil: waitUntilAllowed(config.types, config.entryPoints, config.singletons, typeDef.name)));
		violations ~= checkToolDescriptionViolations(typeDef.name, buildRenderedCydoToolsList(tools), maxChars);
	}
	return violations;
}

unittest
{
	import std.algorithm : filter;
	import std.array : array, replicate;
	import cydo.domain.task_types.definition : SingletonDef;

	TaskTypeConfig config;
	config.types = [TaskTypeDef(name: "conversation"), TaskTypeDef(name: "isolated"),
		TaskTypeDef(name: "integrator")];
	config.entryPoints = [UserEntryPointDef("chat", "conversation"),
		UserEntryPointDef("integrate", "integrator", system: true)];
	enum maxChars = mcpToolDescriptionMaxChars;
	config.singletons = [SingletonDef(name: "integrate", task_type: "integrator",
		description: "x".replicate(maxChars + 1))];

	auto requests = checkConfiguredToolDescriptions(config, maxChars)
		.filter!(violation => violation.toolName == "Request").array;
	assert(requests.length == 1);
	assert(requests[0].taskType == "conversation");
	assert(requests[0].actualChars > maxChars);
	assert(requests[0].maxChars == maxChars);
}

unittest
{
	import std.algorithm : canFind, filter;
	import std.array : array, replicate;
	import cydo.domain.task_types.definition : CreatableEntryPointDef;

	auto types = [TaskTypeDef(name: "caller"), TaskTypeDef(name: "target")];
	auto entries = [
		UserEntryPointDef("agentic", "target", "Orchestrated session"),
		UserEntryPointDef("isolated", "target", "i".replicate(100)),
		UserEntryPointDef("direct", "target", "d".replicate(100)),
		UserEntryPointDef("blank", "target", "b".replicate(100)),
	];
	auto before = buildRenderedCydoToolsList(types, entries, "caller", "");
	assert(!before.tools.canFind!(tool => tool.name == "CreateTask"));
	foreach (ref entry; entries)
		types[0].creatable_entry_points ~= CreatableEntryPointDef(entry.name);

	auto after = buildRenderedCydoToolsList(types, entries, "caller", "");
	auto offered = after.tools.filter!(tool => tool.name == "CreateTask").array;
	assert(offered.length == 1);
	auto tool = offered[0];
	foreach (text; [
		"Use this only when the user, or the project's instructions, tell you to create tasks.",
		"- Triaging a list of bugs and creating a task for each",
		"- Opening a task for an unrelated bug you noticed while working on another task",
		"- Fanning out standalone follow-up improvements once a base feature has landed",
		"Set `start` only when explicitly instructed",
		"You can start tasks only in your own workspace",
		"Available entry points:\n\n- agentic: Orchestrated session",
	])
		assert(tool.description.canFind(text), text);
	assert(tool.inputSchema.required == ["prompt"]);
	assert(tool.inputSchema.properties["start"].type == "boolean");
	assert(checkRenderedCydoToolDescriptionViolations(types, entries, "caller", "").length == 0);
}

unittest
{
	import cydo.mcp.tools : createWorktreeToolDescription;
	import std.algorithm : canFind, filter;
	import std.array : array;

	auto types = [TaskTypeDef(name: "caller")];
	auto defaults = buildRenderedCydoToolsList(types, [], "caller", "");
	assert(!defaults.tools.canFind!(tool => tool.name == "CreateWorktree"));

	auto enabled = buildRenderedCydoToolsList(types, [], "caller", "",
		RenderedCydoToolsOptions(includeCreateWorktree: true));
	auto offered = enabled.tools.filter!(tool => tool.name == "CreateWorktree").array;
	assert(offered.length == 1);
	assert(offered[0].inputSchema.type == "object");
	assert(offered[0].inputSchema.required.length == 0);
	assert(offered[0].inputSchema.properties.length == 0);
	assert(offered[0].description == createWorktreeToolDescription);
}

private size_t countCodePoints(string text)
{
	size_t count;
	foreach (dchar _; text)
		++count;
	return count;
}

unittest
{
	import std.algorithm : canFind, filter, map, sort;
	import std.array : array;
	import cydo.domain.task_types.definition : SingletonDef, SingletonAudience;

	TaskTypeDef task;
	task.name = "isolated";
	auto types = [task];
	auto defaultTools = buildRenderedCydoToolsList(types, [], task.name, "");
	assert(!defaultTools.tools.canFind!(tool => tool.name == "Request"));
	assert(jsonParse!ToolsList(buildToolsListJson!CydoTools(null, ["Land"])).tools.length == 0);

	auto singletons = [
		SingletonDef("integrate", "integrator", "", "", SingletonAudience.all,
			"Integrate changes.\nReport the resulting commit."),
		SingletonDef("review", "reviewer", "", "", SingletonAudience.all,
			"Review changes.\nReport actionable findings."),
	];
	auto summary = formatCompactSingletonToolSummary(singletons);
	foreach (includeBash; [false, true])
	{
		auto options = RenderedCydoToolsOptions(includeBash: includeBash);
		auto sessionTools = buildCydoSessionTools(types, [], task.name, summary, options);
		auto rendered = buildRenderedCydoToolsList(types, [], task.name, summary, options);
		auto renderedNames = rendered.tools.map!(tool => tool.name).array;
		assert(sessionTools.includeTools.canFind("Bash") == includeBash);
		assert(sessionTools.includeTools.sort == renderedNames.sort);
	}
	auto tools = buildRenderedCydoToolsList(types, [], task.name, summary).tools;
	auto requests = tools.filter!(tool => tool.name == "Request").array;
	assert(requests.length == 1);
	auto description = requests[0].description;
	assert(description.canFind("- integrate: Integrate changes."));
	assert(description.canFind("- review: Review changes."));
	assert(!description.canFind("Report the resulting commit."));
	assert(!description.canFind("Report actionable findings."));
	assert(countCodePoints(description) < mcpToolDescriptionMaxChars);

	// List audience includes listed autonomous type and excludes unlisted type.
	TaskTypeDef unlisted;
	unlisted.name = "unlisted";
	auto listTypes = [task, unlisted];
	auto listSingletons = [
		SingletonDef("desk", "desk_role", "", "",
			SingletonAudience(SingletonAudience.Kind.types, ["isolated"]),
			"Help listed types."),
	];
	auto listedSummary = formatCompactSingletonToolSummary(
		singletonsOfferedTo(listTypes, [], listSingletons, "isolated"));
	auto listedTools = buildRenderedCydoToolsList(listTypes, [], "isolated", listedSummary).tools;
	auto listedReq = listedTools.filter!(tool => tool.name == "Request").array;
	assert(listedReq.length == 1 && listedReq[0].description.canFind("- desk: Help listed types."));

	auto unlistedSummary = formatCompactSingletonToolSummary(
		singletonsOfferedTo(listTypes, [], listSingletons, "unlisted"));
	auto unlistedTools = buildRenderedCydoToolsList(listTypes, [], "unlisted", unlistedSummary).tools;
	assert(!unlistedTools.canFind!(tool => tool.name == "Request"));
}

unittest
{
	ToolDef[] tools = [
		ToolDef("unicode", "\u00E9\U0001F642x", SchemaObj.init),
	];
	auto violations = checkToolDescriptionViolations("review", ToolsList(tools), 2);

	assert(violations.length == 1);
	assert(violations[0].taskType == "review");
	assert(violations[0].toolName == "unicode");
	assert(violations[0].actualChars == 3);
	assert(violations[0].maxChars == 2);
	assert(tools[0].description.length > violations[0].actualChars);
}

unittest
{
	ToolDef[] tools = [
		ToolDef("Task", "abcd", SchemaObj.init),
		ToolDef("SwitchMode", "abc", SchemaObj.init),
		ToolDef("Handoff", "a", SchemaObj.init),
	];
	auto violations = checkToolDescriptionViolations("review", ToolsList(tools), 2);

	assert(violations.length == 2);
	assert(violations[0] == ToolDescriptionViolation("review", "Task", 4, 2));
	assert(violations[1] == ToolDescriptionViolation("review", "SwitchMode", 3, 2));
}

unittest
{
	ToolDef[] tools = [
		ToolDef("Task", "ok", SchemaObj("object", null, JSONFragment.init, [
			"prompt": SchemaObj("string", "12345", JSONFragment.init, null, null),
		], null)),
	];
	auto violations = checkToolDescriptionViolations("review", ToolsList(tools), 2);

	assert(violations.length == 0);
}

unittest
{
	import std.algorithm : canFind;

	TaskTypeDef review;
	review.name = "review";
	review.agent_description = "Review the implementation.";
	review.creatable_tasks = [CreatableTaskDef("implement", "implement",
		WorktreeMode.inherit, "", "", "Implement the requested change.")];
	review.continuations = [
		"finish": ContinuationDef("finish", true, WorktreeMode.inherit, "",
			"Wrap up in the same session."),
		"handoff": ContinuationDef("followup", false, WorktreeMode.inherit,
			"", "Hand off to a fresh task."),
	];

	TaskTypeDef implement;
	implement.name = "implement";
	implement.agent_description = "Write the code change.";

	TaskTypeDef finish;
	finish.name = "finish";
	finish.agent_description = "Finalize the result.";

	TaskTypeDef followup;
	followup.name = "followup";
	followup.agent_description = "Continue in a new task.";

	auto types = [review, implement, finish, followup];
	auto entryPoints = [UserEntryPointDef("review", "review", "Start a review task.",
		"", WorktreeMode.inherit)];

	auto expected = jsonParse!ToolsList(buildToolsListJson!CydoTools([
		"creatable_task_types": formatCompactCreatableTaskTypeToolSummary(types,
			"review"),
		"switchmodes": formatCompactSwitchModeToolSummary(types, "review"),
		"handoffs": formatCompactHandoffToolSummary(types, "review"),
	], ["Bash", "Task", "SwitchMode", "Handoff", "AskUserQuestion", "Ask",
		"Answer"]));
	auto toolsList = buildRenderedCydoToolsList(types, entryPoints, "review", "");
	auto directViolations = checkToolDescriptionViolations("review", toolsList);
	auto renderedViolations = checkRenderedCydoToolDescriptionViolations(types,
		entryPoints, "review", "");

	assert(toJson(toolsList) == toJson(expected));
	assert(toJson(directViolations) == toJson(renderedViolations));
	assert(renderedViolations.length == 0);
	assert(checkRenderedCydoToolDescriptionViolations(types, entryPoints, "review", "",
		mcpToolDescriptionMaxChars).length == 0);
	assert(toolsList.tools[$ - 2].name == "Ask");
	assert(toolsList.tools[$ - 1].name == "Answer");

	enum waitingSentence = "Ending your turn with your sub-tasks or questions outstanding "
		~ "does not end your task; it waits for them.";
	assert(toolsList.tools[$ - 2].description.canFind(waitingSentence));
	assert(toolsList.tools[$ - 1].description.canFind(waitingSentence));

	ToolDef taskTool;
	ToolDef handoffTool;
	bool foundTask;
	bool foundHandoff;
	foreach (ref tool; toolsList.tools)
	{
		if (tool.name == "Task")
		{
			taskTool = tool;
			foundTask = true;
		}
		else if (tool.name == "Handoff")
		{
			handoffTool = tool;
			foundHandoff = true;
		}
	}
	assert(foundTask);
	assert(taskTool.description.canFind(waitingSentence));
	assert(foundHandoff);

	auto creatableSuffix = "\n\nAvailable task types:\n\n"
		~ formatCompactCreatableTaskTypeToolSummary(types, "review");
	auto handoffSuffix = "\n\nAvailable handoffs:\n\n"
		~ formatCompactHandoffToolSummary(types, "review");
	assert(taskTool.description == taskToolDescription ~ creatableSuffix,
		taskTool.description);
	assert(handoffTool.description == handoffToolDescription ~ handoffSuffix,
		handoffTool.description);

	assert(taskTool.description.canFind(
		"Each created child appears in the CyDo task tree; the returned `tid` opens that "
		~ "child session."), taskTool.description);
	assert(taskTool.description.canFind(
		"After a restart, CyDo resumes in-flight children and keeps unfinished batches grouped. "
		~ "Unanswered questions and recovered results are queued again and delivered like any other event."),
		taskTool.description);
	assert(taskTool.description.canFind(
		"Accepted multi-task batches launch every child before waiting, so the children run "
		~ "concurrently."), taskTool.description);
	assert(taskTool.description.canFind(
		"Once every child settles, the batch result contains one item per requested "
		~ "task in request order, regardless of completion order."), taskTool.description);
	assert(!taskTool.description.canFind(
		"Every child starts a fresh session and does not inherit this conversation"),
		taskTool.description);
	assert(!taskTool.description.canFind("Make each Task prompt self-contained"),
		taskTool.description);

	auto askDescription = toolsList.tools[$ - 2].description;
	auto answerDescription = toolsList.tools[$ - 1].description;
	foreach (description; [taskTool.description, askDescription, answerDescription])
	{
		assert(description.canFind(
			"Any blocked Task, Ask, or Answer call returns the next event in arrival order."),
			description);
		assert(description.canFind(
			"A Task call returns only its own batch's result. Other batches arrive through a blocked Ask or Answer "
			~ "call or as a system message."), description);
		assert(description.canFind(
			"`interruption` explains an early return, such as when a task you wait on needs your reply."), description);
		assert(description.canFind(
			"A separate `result` shows what the call did, its `status` (`in_progress` or `complete`), and a delivery `note`."), description);
		assert(description.canFind(
			"the child `tid`s in the `tasks` list for batch results."), description);
		assert(!description.canFind("returns early with a `qid`"), description);
		assert(!description.canFind("pauses your task until the target responds"), description);
	}
	assert(askDescription.canFind(
		"The answer to your question may arrive through a later call."), askDescription);
	assert(answerDescription.canFind(
		"After a successful Answer, the call returns `status: \"delivered\"` immediately unless "
		~ "you are still waiting for a Task batch result "
		~ "or for a reply or failure to your own question. In that case, it waits for the next event. "
		~ "It returns `delivered` instead when another of your calls is already waiting, or when a task "
		~ "you are waiting on (such as one of your sub-tasks) needs your answer to another question "
		~ "you received."),
		answerDescription);

	assert(handoffTool.description.canFind(
		"After this session exits, a valid Handoff marks this task completed, then creates a "
		~ "child successor in a fresh session from the supplied prompt; the successor does not "
		~ "inherit this conversation."), handoffTool.description);

	auto tasksSchema = "tasks" in taskTool.inputSchema.properties;
	assert(tasksSchema !is null);
	assert(tasksSchema.type == "array");
	assert(tasksSchema.description == "Task specifications to create");
	auto taskSpecSchema = jsonParse!SchemaObj(tasksSchema.items.json);
	assert(taskSpecSchema.type == "object");
	auto promptSchema = "prompt" in taskSpecSchema.properties;
	assert(promptSchema !is null);
	assert(promptSchema.type == "string");
	assert(promptSchema.description ==
		"The child task prompt; see the session's Create Sub-Tasks guidance for context requirements");
}

unittest
{
	import std.conv : to;

	string verbose;
	foreach (i; 0 .. 180)
		verbose ~= "Verbose task metadata " ~ to!string(i)
			~ " that should never leak into compact rendered tool descriptions. ";

	TaskTypeDef review;
	review.name = "review";
	review.agent_description = verbose;
	review.creatable_tasks = [CreatableTaskDef("implement", "implement",
		WorktreeMode.inherit, "", "", verbose)];
	review.continuations = [
		"finish": ContinuationDef("finish", true, WorktreeMode.inherit, "",
			verbose),
		"handoff": ContinuationDef("followup", false, WorktreeMode.inherit,
			"", verbose),
	];

	TaskTypeDef implement;
	implement.name = "implement";
	implement.agent_description = verbose;
	implement.tool_guidance = verbose;

	TaskTypeDef finish;
	finish.name = "finish";
	finish.agent_description = verbose;
	finish.tool_guidance = verbose;

	TaskTypeDef followup;
	followup.name = "followup";
	followup.agent_description = verbose;
	followup.tool_guidance = verbose;

	auto types = [review, implement, finish, followup];
	auto entryPoints = [UserEntryPointDef("review", "review", "Start a review task.",
		"", WorktreeMode.inherit)];

	auto toolsList = buildRenderedCydoToolsList(types, entryPoints, "review", "");
	auto violations = checkRenderedCydoToolDescriptionViolations(types, entryPoints,
		"review", "");

	assert(violations.length == 0);
	foreach (ref tool; toolsList.tools)
		assert(countCodePoints(tool.description) <= mcpToolDescriptionMaxChars,
			tool.name ~ " description exceeded shared max");
}

@("WaitUntil is rendered only for allowed task types and fits the description limit")
unittest
{
	import std.algorithm : canFind;

	import std.algorithm : canFind;

	auto types = [TaskTypeDef(name: "interactive"), TaskTypeDef(name: "child")];
	auto entries = [UserEntryPointDef("interactive", "interactive")];
	foreach (ref type; types)
	{
		auto options = RenderedCydoToolsOptions(
			includeWaitUntil: waitUntilAllowed(types, entries, null, type.name));
		auto tools = buildCydoSessionTools(types, entries, type.name, null, options);
		assert(tools.includeTools.canFind("WaitUntil") == (type.name == "interactive"));
		assert(checkRenderedCydoToolDescriptionViolations(types, entries, type.name, null,
			mcpToolDescriptionMaxChars, options).length == 0);
	}
}
