module cydo.agent.null_launch_test;

version (unittest):

import core.exception : AssertError;
import std.conv : octal;
import std.exception : assertThrown;
import std.file : exists, remove, setAttributes, write;
import std.path : buildPath;
import std.process : execute;

import cydo.agent.contract : Agent;
import cydo.agent.drivers.agy : AgyAgent;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.agent.drivers.copilot : CopilotAgent;
import cydo.agent.drivers.opencode : OpencodeAgent;
import cydo.agent.drivers.pi : PiAgent;
import cydo.agent.process : AgentProcess;
import cydo.foundation.host_process : executeDetached, pipeDetached, spawnDetached;
import cydo.foundation.platform.process : ProcessSpec, resolveSpawnExecutable;
import cydo.foundation.testing : ScopedEnv, TestDir;
import cydo.runtime.launch.invocation : lowerInvocation, SetupPhase,
	SpawnInvocation;
import cydo.runtime.launch.types : LaunchIsolation, NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch, ResolvedSandbox;

// Only the launch package constructs launches and invocations, and only it can
// turn a launch into a ProcessSpec.
static assert(!__traits(compiles, new ProcessLaunch(ResolvedSandbox.init, ResolvedSandbox.init,
	NativeHistoryRule.init, NativeHistoryProfile.init, ProcessSpec.init, LaunchIsolation.init,
	"", "", "")));
static assert(!__traits(compiles, new SpawnInvocation(ProcessSpec.init)));
static assert(!__traits(compiles, (ProcessLaunch launch) => launch.core));
static assert(__traits(compiles, (ProcessLaunch launch) => SpawnInvocation.forTask(launch, null)));

// The bare detached helpers accept neither a launch nor an invocation.
static assert(__traits(compiles, executeDetached(["true"])));
static assert(__traits(compiles, pipeDetached(["true"])));
static assert(__traits(compiles, (ProcessSpec spec) => spawnDetached(spec)));
static assert(!__traits(compiles, (ProcessLaunch launch) => executeDetached(launch)));
static assert(!__traits(compiles, (ProcessLaunch launch) => pipeDetached(launch)));
static assert(!__traits(compiles, (ProcessLaunch launch) => spawnDetached(launch)));
static assert(!__traits(compiles, (SpawnInvocation invocation) => executeDetached(invocation)));
static assert(!__traits(compiles, (SpawnInvocation invocation) => pipeDetached(invocation)));
static assert(!__traits(compiles, (SpawnInvocation invocation) => spawnDetached(invocation)));

@("A task invocation without a launch asserts")
unittest
{
	assertThrown!AssertError(SpawnInvocation.forTask(null, ["/bin/sh"]));
}

@("Every driver's one-shot completion asserts on a missing launch before spawning")
unittest
{
	import ae.net.asockets : socketManager;

	auto scratch = TestDir("one-shot-null-launch");
	auto marker = buildPath(scratch.path, "spawned");
	auto executable = buildPath(scratch.path, "agent");
	write(executable, "#!" ~ resolveSpawnExecutable("sh") ~ "\n: > '" ~ marker ~ "'\n");
	setAttributes(executable, octal!700);
	assert(execute([executable]).status == 0 && exists(marker));
	remove(marker);

	auto env = ScopedEnv([
		"CYDO_AGY_BIN": executable,
		"CYDO_CLAUDE_BIN": executable,
		"CYDO_CODEX_BIN": executable,
		"CYDO_COPILOT_BIN": executable,
		"CYDO_OPENCODE_BIN": executable,
		"CYDO_PI_BIN": executable,
	]);
	Agent[] agents = [cast(Agent) new AgyAgent, new ClaudeCodeAgent, new CodexAgent, new CopilotAgent,
		new OpencodeAgent, new PiAgent];
	foreach (agent; agents)
	{
		assertThrown!AssertError(agent.completeOneShot("prompt", "small", null, ""),
			typeid(agent).name);
		// Returns only after any child the driver started has closed its pipes,
		// which is after it wrote the marker.
		socketManager.loop();
		assert(!exists(marker), typeid(agent).name);
	}
}

version (linux)
@("A launch with isolation disabled by config runs both init stages with its cwd and environment")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;
	import std.algorithm : count;

	auto scratch = TestDir("disabled-isolation");
	ResolvedSandbox sandbox;
	sandbox.env["MARK"] = "live";
	auto lease = prepareCommandLaunch(sandbox, scratch.path);
	scope (exit) lease.release();
	auto argv = [resolveSpawnExecutable("sh"), "-c", `printf '%s %s\n' "$MARK" "$PWD"`];

	auto phase = SetupPhase.preparing;
	auto lowered = lowerInvocation(SpawnInvocation.forTask(lease.launch, argv),
		ProcessSpec.init.stdin, ProcessSpec.init.stdout, ProcessSpec.init.stderr, phase);
	lowered.closeReportPipes();
	assert(lowered.process.argv.count("sandbox-init") == 2);

	auto process = new AgentProcess(SpawnInvocation.forTask(lease.launch, argv));
	string[] lines;
	process.onStdoutLine = (string line) { lines ~= line; };
	int[] exits;
	process.onExit = (int status) { exits ~= status; };
	socketManager.loop();
	assert(exits == [0]);
	assert(lines == ["live " ~ scratch.path]);
}
