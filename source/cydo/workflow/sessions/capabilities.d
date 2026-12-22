module cydo.workflow.sessions.capabilities;

import cydo.agent.contract : ActionState, ActionSupport, Agent, ResourceLiveState, TaskResource;
import cydo.agent.session : NativeRunView;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskStatus;

ActionSupport taskCapabilities(ref TaskData td, Agent agent, bool ownerAlive = false,
	bool routeAttached = false, bool routeInputOpen = false, bool ownerInputClosed = false, bool sendNowUnavailable = false) pure
{
	if (td.status == TaskStatus.importable)
		return ActionSupport(promote: ActionState.available);
	if (agent is null)
		return ActionSupport(manage: ActionState.available, configure: td.resource.isVirtual ? ActionState.unsupported : ActionState.available);
	return agent.capabilities(td.resource.kind,
		ResourceLiveState(ownerAlive, td.resourceDirectInput,
			td.isRunning(false), routeAttached, routeInputOpen, td.resourceNativeRun.acceptsInput, ownerInputClosed, sendNowUnavailable,
			td.resourceNativeRun.endPending));
}

@("Whole sessions expose the full action support for each driver")
unittest
{
	import cydo.agent.drivers.agy : AgyAgent;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.agent.drivers.pi : PiAgent;

	TaskData task;
	task.status = TaskStatus.completed;

	const basic = ActionSupport(
		send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available,
		resume: ActionState.available, draft: ActionState.available, configure: ActionState.available,
		respond: ActionState.available, manage: ActionState.available, ask_target: ActionState.available,
	);
	ActionSupport agy = basic;
	agy.fork = agy.undo = ActionState.available;
	assert(taskCapabilities(task, new AgyAgent) == agy, "Antigravity whole session");

	ActionSupport pi = basic;
	pi.background_tool_call = ActionState.available;
	assert(taskCapabilities(task, new PiAgent) == pi, "Pi whole session");

	ActionSupport common = pi;
	common.fork = ActionState.available;
	common.undo = ActionState.available;
	ActionSupport opencode = basic;
	opencode.fork = opencode.undo = opencode.file_revert = ActionState.available;
	opencode.mcp_status = ActionState.ownerStopped;
	assert(taskCapabilities(task, new OpencodeAgent) == opencode, "OpenCode whole session");

	common.mcp_status = ActionState.ownerStopped;
	assert(taskCapabilities(task, new CodexAgent) == common, "Codex whole session");
	ActionSupport copilot = common;
	copilot.mcp_reconnect = copilot.mcp_toggle = ActionState.ownerStopped;
	assert(taskCapabilities(task, new CopilotAgent) == copilot, "Copilot whole session");

	ActionSupport claude = copilot;
	claude.edit_message = ActionState.available;
	claude.edit_raw_event = ActionState.available;
	claude.unsend = ActionState.available;
	claude.send_now = ActionState.ownerStopped;
	claude.file_revert = ActionState.available;
	assert(taskCapabilities(task, new ClaudeCodeAgent) == claude, "Claude whole session");
}

@("OpenCode child input, response, and interrupt use independent route gates")
unittest
{
	import std.conv : text;
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.protocol : TaskResourceKind;

	auto opencode = new OpencodeAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = TaskResource(TaskResourceKind.opencode_session);
	foreach (running; [false, true])
	foreach (ownerAlive; [false, true])
	foreach (routeAttached; [false, true])
	foreach (routeInputOpen; [false, true])
	foreach (directInput; [typeof(task.resourceDirectInput).init,
		typeof(task.resourceDirectInput)(false), typeof(task.resourceDirectInput)(true)])
	{
		task.resourceNativeRun = NativeRunView(running: running);
		task.resourceDirectInput = directInput;
		const input = routeInputOpen ? ActionState.available : ActionState.routeInputClosed;
		const historyMutation = !ownerAlive ? ActionState.ownerStopped
			: !routeAttached ? ActionState.routeDetached
			: running ? ActionState.running : ActionState.available;
		const expected = ActionSupport(send: input, draft: input, manage: ActionState.available,
			respond: !ownerAlive ? ActionState.ownerStopped
				: routeAttached ? ActionState.available : ActionState.routeDetached,
			interrupt: !routeAttached ? ActionState.routeDetached
				: running ? ActionState.available : ActionState.notRunning,
			fork: historyMutation, undo: historyMutation, file_revert: historyMutation);
		assert(taskCapabilities(task, opencode, ownerAlive, routeAttached, routeInputOpen) == expected,
			text("OpenCode child capabilities: ownerAlive=", ownerAlive,
				", routeAttached=", routeAttached, ", running=", running,
				", routeInputOpen=", routeInputOpen, ", directInput=", directInput));
	}
}

@("Claude subagent interrupt prioritizes owner liveness over resource run state")
unittest
{
	import std.conv : text;
	import cydo.agent.contract : ResourceRunState;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : ResourceRunTail;
	import cydo.protocol : TaskResourceKind;

	auto claude = new ClaudeCodeAgent;
	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = TaskResource(TaskResourceKind.claude_subagent);
	foreach (running; [true, false])
	{
		task.mutateResourceTail((ref ResourceRunTail tail) {
			tail.observe("run", running ? ResourceRunState.running : ResourceRunState.finished);
		});
		foreach (ownerAlive; [false, true])
		foreach (routeAttached; [false, true])
		foreach (ownerInputClosed; [false, true])
		{
			const expected = ActionSupport(manage: ActionState.available,
				interrupt: !ownerAlive ? ActionState.ownerStopped
					: ownerInputClosed ? ActionState.routeInputClosed
					: running ? ActionState.available : ActionState.notRunning);
			assert(taskCapabilities(task, claude, ownerAlive, routeAttached, false, ownerInputClosed) == expected,
				text("Claude subagent capabilities: ownerAlive=", ownerAlive,
					", routeAttached=", routeAttached, ", running=", running));
		}
	}
}

@("Claude pre-undo resources support fork and manage")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.protocol : TaskResourceKind;

	TaskData task;
	task.status = TaskStatus.completed;
	task.resource = TaskResource(TaskResourceKind.claude_pre_undo);
	const expected = ActionSupport(fork: ActionState.available, manage: ActionState.available);
	assert(taskCapabilities(task, new ClaudeCodeAgent) == expected);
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
					const expected = ActionSupport(manage: ActionState.available,
						fork: !ownerAlive ? ActionState.ownerStopped
							: !routeAttached ? ActionState.routeDetached
							: running ? ActionState.running : ActionState.available,
						interrupt: running ? ActionState.available : ActionState.notRunning,
						respond: !ownerAlive ? ActionState.ownerStopped
							: routeAttached ? ActionState.available : ActionState.routeDetached);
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
	foreach (ownerInputClosed; [false, true])
	foreach (directInput; [typeof(task.resourceDirectInput).init,
		typeof(task.resourceDirectInput)(false), typeof(task.resourceDirectInput)(true)])
	{
		task.resourceNativeRun = NativeRunView(running: running);
		task.resourceDirectInput = directInput;
		const expected = ActionSupport(manage: ActionState.available,
			interrupt: ownerInputClosed ? ActionState.routeInputClosed
				: running ? ActionState.available : ActionState.notRunning, respond: !ownerAlive ? ActionState.ownerStopped
				: routeAttached ? ActionState.available : ActionState.routeDetached);
		assert(taskCapabilities(task, agy, ownerAlive, routeAttached, routeInputOpen, ownerInputClosed) == expected,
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
	const expected = ActionSupport(promote: ActionState.available);
	assert(taskCapabilities(task, new ClaudeCodeAgent()) == expected);
	assert(taskCapabilities(task, null) == expected);
}

unittest
{
	TaskData task;
	task.status = TaskStatus.completed;
	assert(taskCapabilities(task, null) == ActionSupport(manage: ActionState.available, configure: ActionState.available));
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
				const liveState = alive ? ActionState.available : ActionState.ownerStopped;
				const whole = kind == Kind.whole_session;
				assert(caps.send_now == (driver.supportsSendNow && whole ? liveState : ActionState.unsupported));
				assert(caps.mcp_status == (driver.supportsMcpStatus && whole ? liveState : ActionState.unsupported));
				const actions = driver.supportsMcpActions && whole ? liveState : ActionState.unsupported;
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
		const caps = taskCapabilities(task, copilot, ownerAlive, routeAttached, routeInputOpen);
		assert(caps.manage == ActionState.available);
		assert((caps.interrupt == ActionState.available) == (ownerAlive && routeAttached && running));
		assert((caps.stop == ActionState.available) == (ownerAlive && routeAttached && acceptsInput && !running));
		assert(caps.draft == caps.send);

		const ownerRefusal = !ownerAlive ? ActionState.ownerStopped : ActionState.routeDetached;
		if (!ownerAlive || !routeAttached)
			assert(caps.send == ownerRefusal && caps.interrupt == ownerRefusal && caps.stop == ownerRefusal);
		else
		{
			assert(caps.send == (routeInputOpen && acceptsInput ? ActionState.available : ActionState.routeInputClosed));
			assert(caps.interrupt == (running ? ActionState.available : ActionState.notRunning));
			assert(caps.stop == (running ? ActionState.running
				: acceptsInput ? ActionState.available : ActionState.routeInputClosed));
		}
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
		assert(taskCapabilities(task, agent, ownerAlive, routeAttached, routeInputOpen).stop == ActionState.unsupported);
	}
}
