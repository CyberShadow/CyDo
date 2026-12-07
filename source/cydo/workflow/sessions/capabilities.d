module cydo.workflow.sessions.capabilities;

import cydo.agent.contract : Agent, ResourceLiveState;
import cydo.domain.tasks.model : TaskData, TaskStatus;
import cydo.protocol : TaskCapabilities;

TaskCapabilities taskCapabilities(ref TaskData td, Agent agent, bool ownerAlive = false,
	bool routeAttached = false) pure
{
	if (td.status == TaskStatus.importable)
		return TaskCapabilities(promote: true);
	if (agent is null)
		return TaskCapabilities(manage: true, configure: !td.resource.isVirtual);
	return agent.capabilities(td.resource.kind,
		ResourceLiveState(ownerAlive, td.resourceDirectInput,
			td.isRunning(false), routeAttached));
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;

	TaskData task;
	task.status = TaskStatus.completed;

	const common = TaskCapabilities(
		send: true, interrupt: true, stop: true, resume: true, fork: true,
		undo: true, draft: true, configure: true, respond: true, manage: true,
		ask_target: true,
	);

	TaskCapabilities claude = common;
	claude.edit_message = true;
	claude.edit_raw_event = true;
	claude.unsend = true;
	claude.file_revert = true;
	claude.background_tool_call = true;
	assert(taskCapabilities(task, new ClaudeCodeAgent()) == claude, "Claude whole session");

	assert(taskCapabilities(task, new CodexAgent()) == common, "Codex whole session");

	TaskCapabilities copilot = common;
	copilot.edit_raw_event = true;
	assert(taskCapabilities(task, new CopilotAgent()) == copilot, "Copilot whole session");
}

@("Codex child capabilities use the native running projection")
unittest
{
	import std.conv : text;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.protocol : TaskResourceKind;

	auto codex = new CodexAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource.kind = TaskResourceKind.codex_thread;
	foreach (running; [false, true])
	{
		task.resourceNativeRun.running = running;
		foreach (directInput; [typeof(task.resourceDirectInput).init,
			typeof(task.resourceDirectInput)(false), typeof(task.resourceDirectInput)(true)])
		{
			task.resourceDirectInput = directInput;
			foreach (ownerAlive; [false, true])
				foreach (routeAttached; [false, true])
				{
					const expected = TaskCapabilities(manage: true,
						fork: ownerAlive && routeAttached && !running,
						interrupt: running);
					assert(taskCapabilities(task, codex, ownerAlive, routeAttached) == expected,
						text("Codex child capabilities: ownerAlive=", ownerAlive,
							", routeAttached=", routeAttached, ", running=", running,
							", directInput=", directInput));
				}
		}
	}
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	TaskData task;
	task.status = TaskStatus.importable;
	const expected = TaskCapabilities(promote: true);
	assert(taskCapabilities(task, new ClaudeCodeAgent()) == expected);
	assert(taskCapabilities(task, null) == expected);
}

unittest
{
	TaskData task;
	task.status = TaskStatus.completed;
	assert(taskCapabilities(task, null) == TaskCapabilities(manage: true, configure: true));
}
