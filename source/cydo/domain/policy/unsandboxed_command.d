module cydo.domain.policy.unsandboxed_command;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireFeature;

import cydo.runtime.config : UnsandboxedCommandExecution, parseUnsandboxedCommandExecution;

UnsandboxedCommandExecution effectiveUnsandboxedCommandExecution(
	UnsandboxedCommandExecution verdict, bool isolateFilesystem, bool isolateProcesses,
	string source = "UnsandboxedCommand", Platform platform = currentPlatform) pure
{
	if (!isolateFilesystem && !isolateProcesses)
		return UnsandboxedCommandExecution.no;
	if (verdict != UnsandboxedCommandExecution.no)
		requireFeature(Feature.unsandboxedCommand, source, platform);
	return verdict;
}

int restrictivenessRank(UnsandboxedCommandExecution verdict) pure
{
	final switch (verdict)
	{
		case UnsandboxedCommandExecution.no: return 0;
		case UnsandboxedCommandExecution.ask: return 1;
		case UnsandboxedCommandExecution.yes: return 2;
	}
}

enum string defaultUnsandboxedCommandExecutionExpr = `{{ "ask" if interactive else "no" }}`;

UnsandboxedCommandExecution evaluateUnsandboxedCommandExecution(string expression,
	string source, string taskType, bool interactive, string taskDefault = null)
{
	import cydo.foundation.text.template_functions : createTemplateRenderer, loadTemplate, TemplateHelpers;
	import std.algorithm : canFind;
	import std.string : strip;
	import uninode.node : UniNode;

	if (expression.canFind("{{"))
	{
		UniNode[string] context = [
			"task_type": UniNode(taskType),
			"interactive": UniNode(interactive),
		];
		if (taskDefault !is null)
			context["default"] = UniNode(taskDefault);
		try
			expression = createTemplateRenderer(loadTemplate(expression), TemplateHelpers.common).render(UniNode(context)).strip();
		catch (Exception e)
			throw new Exception(source ~ ": unsandboxed commands: " ~ e.msg, e);
	}
	return parseUnsandboxedCommandExecution(expression, source);
}

unittest // Unsandboxed-command policy expressions expose numeric helpers.
{
	assert(evaluateUnsandboxedCommandExecution(
		`{{ "ask" if min(5, 2) == 2 else "no" }}`, "sandbox", "worker", true)
		== UnsandboxedCommandExecution.ask);
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	alias evaluate = evaluateUnsandboxedCommandExecution;
	alias Verdict = UnsandboxedCommandExecution;
	assert(evaluate("no", "task type 'chat'", "chat", true) == Verdict.no);
	assert(evaluate("ask", "task type 'worker'", "worker", false) == Verdict.ask);
	assert(evaluate("yes", "task type 'worker'", "worker", false) == Verdict.yes);
	assert(evaluate(`{{ "yes" if task_type == "build" else default }}`,
		"sandbox", "build", false, "no") == Verdict.yes);
	assert(evaluate(defaultUnsandboxedCommandExecutionExpr, "task type 'chat'",
		"chat", true) == Verdict.ask);
	assert(evaluate(defaultUnsandboxedCommandExecutionExpr, "task type 'worker'",
		"worker", false) == Verdict.no);
	assert(evaluate(`{{ default if task_type == "chat" and interactive else "no" }}`,
		"sandbox", "chat", true, "ask") == Verdict.ask);
	auto error = collectException(evaluate(`{{ "maybe" }}`, "workspace 'local'",
		"chat", true));
	assert(error && error.msg.canFind("workspace 'local'") && error.msg.canFind("maybe"));
}

unittest
{
	alias Verdict = UnsandboxedCommandExecution;
	assert(restrictivenessRank(Verdict.no) < restrictivenessRank(Verdict.ask));
	assert(restrictivenessRank(Verdict.ask) < restrictivenessRank(Verdict.yes));
}

@("Either filesystem or process isolation preserves the unsandboxed command verdict")
unittest
{
	alias Verdict = UnsandboxedCommandExecution;
	foreach (verdict; [Verdict.no, Verdict.ask, Verdict.yes])
	{
		assert(effectiveUnsandboxedCommandExecution(verdict, false, false) == Verdict.no);
		assert(effectiveUnsandboxedCommandExecution(verdict, true, false) == verdict);
		assert(effectiveUnsandboxedCommandExecution(verdict, false, true) == verdict);
		assert(effectiveUnsandboxedCommandExecution(verdict, true, true) == verdict);
	}
}
