module cydo.workflow.sessions.task_sandbox_windows_test;

version (unittest):

import configy.attributes : SetInfo;
import cydo.agent.resolver : TaskAgentName, TaskAgentState;
import cydo.domain.policy.unsandboxed_command : effectiveUnsandboxedCommandExecution;
import cydo.domain.task_types.definition : TaskTypeDef;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.platform.features : Platform;
import cydo.protocol : TaskOverrides;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, UnsandboxedCommandExecution;
import cydo.workflow.sessions.task_runner : resolveCheckedTaskSandboxPolicy;
import std.exception : collectException;
import std.string : startsWith, endsWith;

private enum agent = TaskAgentName(TaskAgentState.configured, "codex", "codex");
private alias Verdict = UnsandboxedCommandExecution;

private CydoConfig codexConfig(string name = "codex")
{
	CydoConfig config;
	config.agents = [name: AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.codex))];
	return config;
}

@("Windows rejects draft sandbox overrides for a Codex alias named opencode")
unittest
{
	auto config = codexConfig("opencode");
	enum aliasAgent = TaskAgentName(TaskAgentState.configured, "opencode", "opencode");
	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	TaskData draft;
	auto inherited = TaskTypeDef(name: "worker", unsandboxed_command_execution: "no");

	static foreach (field; ["isolate_filesystem", "isolate_processes", "isolate_environment",
		"unsandboxed_command_execution"])
	{{
		TaskOverrides overrides;
		static if (field == "unsandboxed_command_execution")
			overrides.unsandboxed_command_execution = "ask";
		else
			__traits(getMember, overrides, field) = true;

		string errorField;
		auto error = collectException(resolveCheckedTaskSandboxPolicy(config, &draft, aliasAgent,
			inherited, overrides, true, false, &errorField, Platform.windows));
		assert(error !is null, "Expected Windows draft override rejection at " ~ field);
		assert(errorField == field, error.msg);
		assert(error.msg.startsWith("Task override." ~ field ~ ": "), error.msg);
		assert(error.msg.endsWith(" is unsupported on Windows"), error.msg);
	}}
}

@("The interactive default policy resolves to no command access with isolation off on Windows")
unittest
{
	auto config = codexConfig();
	TaskData draft;
	auto policy = resolveCheckedTaskSandboxPolicy(config, &draft, agent,
		TaskTypeDef(name: "worker"), TaskOverrides.init, true, false, null, Platform.windows);
	assert(policy.verdict == Verdict.ask);
	assert(effectiveUnsandboxedCommandExecution(policy.verdict, false, false,
		policy.verdictSource, Platform.windows) == Verdict.no);
}

@("Rendered unsandboxed command policy reports its configuration key on Windows")
unittest
{
	auto config = codexConfig();
	config.agents["codex"].sandbox.unsandboxed_command_execution =
		SetInfo!string(`{{ "ask" if task_type == "worker" else default }}`);
	TaskData draft;
	auto policy = resolveCheckedTaskSandboxPolicy(config, &draft, agent,
		TaskTypeDef(name: "worker", unsandboxed_command_execution: "no"), TaskOverrides.init,
		false, false, null, Platform.windows);
	assert(policy.verdict == Verdict.ask);
	auto error = collectException(effectiveUnsandboxedCommandExecution(policy.verdict, true, false,
		policy.verdictSource, Platform.windows));
	assert(error !is null, "Expected Windows rejection of rendered unsandboxed command access");
	assert(error.msg == "agents['codex'].sandbox.unsandboxed_command_execution: "
		~ "unsandboxed command execution is unsupported on Windows", error.msg);
}
