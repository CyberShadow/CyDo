module cydo.workflow.sessions.capabilities;

import cydo.agent.contract : Agent, ResourceLiveState, TaskResource;
import cydo.agent.session : NativeRunView;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskCapabilities, TaskStatus;

TaskCapabilities taskCapabilities(ref TaskData td, Agent agent, bool ownerAlive = false,
	bool routeAttached = false, bool routeInputOpen = false) pure
{
	if (td.status == TaskStatus.importable)
		return TaskCapabilities(promote: true);
	if (agent is null)
		return TaskCapabilities(manage: true, configure: !td.resource.isVirtual);
	return agent.capabilities(td.resource.kind,
		ResourceLiveState(ownerAlive, td.resourceDirectInput,
			td.isRunning(false), routeAttached, routeInputOpen, td.resourceNativeRun.acceptsInput));
}

unittest
{
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.agent.drivers.pi : PiAgent;

	TaskData task;
	task.status = TaskStatus.completed;

	const common = TaskCapabilities(
		send: true, interrupt: true, stop: true, resume: true, fork: true,
		undo: true, draft: true, configure: true, respond: true, manage: true,
		ask_target: true, background_tool_call: true,
	);

	TaskCapabilities claude = common;
	claude.edit_message = true;
	claude.edit_raw_event = true;
	claude.unsend = true;
	claude.file_revert = true;
	assert(taskCapabilities(task, new ClaudeCodeAgent()) == claude, "Claude whole session");

	assert(taskCapabilities(task, new CodexAgent()) == common, "Codex whole session");

	TaskCapabilities copilot = common;
	assert(taskCapabilities(task, new CopilotAgent()) == copilot, "Copilot whole session");
	assert(taskCapabilities(task, new PiAgent()).background_tool_call, "Pi whole session");
	assert(!taskCapabilities(task, new AgyAgent()).background_tool_call, "Antigravity whole session");
}

@("Codex child capabilities follow the native running, owner and route state")
unittest
{
	import std.conv : text;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.protocol : TaskResourceKind;

	auto codex = new CodexAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = typeof(task.resource)(TaskResourceKind.codex_thread, task.resource.id);
	foreach (running; [false, true])
	{
		task.resourceNativeRun = typeof(task.resourceNativeRun)(running);
		foreach (directInput; [typeof(task.resourceDirectInput).init,
			typeof(task.resourceDirectInput)(false), typeof(task.resourceDirectInput)(true)])
		{
			task.resourceDirectInput = directInput;
			foreach (ownerAlive; [false, true])
				foreach (routeAttached; [false, true])
				{
					const expected = TaskCapabilities(manage: true,
						fork: ownerAlive && routeAttached && !running,
						interrupt: running, respond: ownerAlive && routeAttached);
					assert(taskCapabilities(task, codex, ownerAlive, routeAttached) == expected,
						text("Codex child capabilities: ownerAlive=", ownerAlive,
							", routeAttached=", routeAttached, ", running=", running,
							", directInput=", directInput));
				}
		}
	}
}

@("Antigravity subagent capabilities follow the owner and route state")
unittest
{
	import std.conv : text;
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.protocol : TaskResourceKind;

	auto agy = new AgyAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = TaskResource(TaskResourceKind.agy_subagent);
	foreach (running; [false, true])
	foreach (ownerAlive; [false, true])
	foreach (routeAttached; [false, true])
	foreach (routeInputOpen; [false, true])
	foreach (directInput; [typeof(task.resourceDirectInput).init,
		typeof(task.resourceDirectInput)(false), typeof(task.resourceDirectInput)(true)])
	{
		task.resourceNativeRun = NativeRunView(running: running);
		task.resourceDirectInput = directInput;
		const expected = TaskCapabilities(manage: true,
			interrupt: running, respond: ownerAlive && routeAttached);
		assert(taskCapabilities(task, agy, ownerAlive, routeAttached, routeInputOpen) == expected,
			text("Antigravity subagent capabilities: ownerAlive=", ownerAlive,
				", routeAttached=", routeAttached, ", running=", running,
				", routeInputOpen=", routeInputOpen, ", directInput=", directInput));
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

@("Live whole-session capabilities for Send now and MCP")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.protocol : TaskResourceKind;

	alias Kind = TaskResourceKind;
	static struct Driver
	{
		Agent agent;
		Kind[] children;
		bool supportsMcpStatus;
		bool supportsMcpActions;
		bool supportsSendNow;
	}
	TaskData task;
	task.status = TaskStatus.completed;
	foreach (driver; [
		Driver(new ClaudeCodeAgent, [Kind.claude_subagent, Kind.claude_pre_undo], true, true, true),
		Driver(new CodexAgent, [Kind.codex_thread], true),
		Driver(new CopilotAgent, [Kind.copilot_subagent], true, true),
		Driver(new OpencodeAgent, [Kind.opencode_session], true),
		Driver(new AgyAgent, [Kind.agy_subagent]),
		Driver(new PiAgent),
	])
		foreach (kind; [Kind.whole_session] ~ driver.children)
			foreach (alive; [false, true])
			{
				task.resource = typeof(task.resource)(kind, task.resource.id);
				const caps = taskCapabilities(task, driver.agent, alive);
				const liveWhole = kind == Kind.whole_session && alive;
				assert(caps.send_now == (driver.supportsSendNow && liveWhole));
				assert(caps.mcp_status == (driver.supportsMcpStatus && liveWhole));
				const actions = driver.supportsMcpActions && liveWhole;
				assert(caps.mcp_reconnect == actions && caps.mcp_toggle == actions);
			}
}

@("Copilot subagent controls follow the owner and its native run view")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.protocol : TaskResourceKind;

	auto copilot = new CopilotAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = TaskResource(TaskResourceKind.copilot_subagent);
	foreach (running; [false, true])
	foreach (acceptsInput; [false, true])
	foreach (ownerAlive; [false, true])
	foreach (routeAttached; [false, true])
	foreach (routeInputOpen; [false, true])
	{
		task.resourceNativeRun = NativeRunView(running: running, acceptsInput: acceptsInput);
		assert(taskCapabilities(task, copilot, ownerAlive, routeAttached, routeInputOpen)
			== TaskCapabilities(manage: true,
				interrupt: ownerAlive && routeAttached && running,
				stop: ownerAlive && routeAttached && acceptsInput && !running,
				send: routeInputOpen && acceptsInput,
				draft: routeInputOpen && acceptsInput));
	}
}

@("Only Copilot virtual tasks expose End")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.protocol : TaskResourceKind;

	auto claude = new ClaudeCodeAgent;
	Agent[TaskResourceKind] drivers = [
		TaskResourceKind.claude_subagent: cast(Agent) claude,
		TaskResourceKind.claude_pre_undo: claude,
		TaskResourceKind.agy_subagent: new AgyAgent,
		TaskResourceKind.codex_thread: new CodexAgent,
		TaskResourceKind.opencode_session: new OpencodeAgent,
	];
	TaskData task;
	task.status = TaskStatus.completed;
	foreach (kind, agent; drivers)
	foreach (running; [false, true])
	foreach (acceptsInput; [false, true])
	foreach (ownerAlive; [false, true])
	foreach (routeAttached; [false, true])
	foreach (routeInputOpen; [false, true])
	{
		task.resource = TaskResource(kind);
		task.resourceNativeRun = NativeRunView(running: running, acceptsInput: acceptsInput);
		assert(!taskCapabilities(task, agent, ownerAlive, routeAttached, routeInputOpen).stop);
	}
}
