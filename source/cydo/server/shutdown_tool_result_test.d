module cydo.server.shutdown_tool_result_test;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

version (unittest):

import std.file : mkdirRecurse, readText, write;
import std.path : buildPath, dirName;
import std.typecons : Nullable;

import cydo.agent.contract : Agent, InterruptedToolCallRepair, TaskHistoryResolution;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.pi : PiAgent;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
import cydo.foundation.testing : drainNextTicks, repositoryTestPath, TestDir;
import cydo.protocol : TaskStatus;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.task_prompts : TaskPrompts, TaskPromptsHost;
import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline;
import cydo.workflow.sessions.task_runner : DeferredExitTestSession, MemoryExitFixture;

private final class ShutdownRepairTestAgent : ClaudeCodeAgent
{
	InterruptedToolCallRepair delegate(string[], string, string) repair;

	override InterruptedToolCallRepair repairShutdownToolResult(string[] lines,
		string toolUseId, lazy string resultText)
	{
		return repair(lines, toolUseId, resultText);
	}
}

private enum ExitCase { shutdown, malformedOverride, ordinary, unsupported }

private void checkShutdownRepair(ExitCase scenario)
{
	auto scratch = TestDir("shutdown-repair-exit");
	enum tid = 1;
	enum nativeId = "existing-session";
	enum toolId = "toolu_parked";
	enum secondToolId = "toolu_also_parked";
	enum relativePath = "prompts/shutdown_interrupted_call.md";
	enum overrideText = "Project-specific message for a parked call.";
	enum original = `{"type":"user","uuid":"original"}`;
	enum finalRow = `{"type":"user","uuid":"flushed-at-exit"}`;
	enum rewritten = `{"type":"user","uuid":"repaired"}`;
	enum secondRewritten = `{"type":"user","uuid":"also-repaired"}`;

	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active,
		nativeId, startSession: false);
	auto runner = fixture.runner;
	auto project = buildPath(scratch.path, "project");
	fixture.task.projectPath = project;
	auto projectPrompt = buildPath(project, ".cydo", "defs", relativePath);
	mkdirRecurse(dirName(projectPrompt));
	write(projectPrompt, scenario == ExitCase.malformedOverride
		? "{{unknown_shutdown_prompt_variable}}" : overrideText);
	auto defs = repositoryTestPath("defs");
	auto catalog = new TaskTypeCatalog(buildPath(scratch.path, "config"), defs,
		buildPath(defs, "task-types.yaml"), (string name) => [name]);
	auto prompts = new TaskPrompts(TaskPromptsHost(projectRepo: path => ProjectRepoResolution(path, false), promptSearchPath: &catalog.promptSearchPath));
	auto path = buildPath(scratch.path, "projects", "fixture", nativeId ~ ".jsonl");
	mkdirRecurse(dirName(path));
	write(path, original ~ "\n");

	auto capable = new ShutdownRepairTestAgent;
	Agent agent = scenario == ExitCase.unsupported ? cast(Agent) new PiAgent : capable;
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	agent.registerHistoryPath(nativeId, path, profile);
	auto session = new DeferredExitTestSession;

	string[] events;
	runner.host_.startClaudeFeed = (int, ClaudeLaunchBaseline) {};
	runner.host_.startJsonlWatch = (int) {};
	runner.host_.broadcastHistoryOperations = (int) {};
	runner.host_.hasLiveBatchOwner = (int) => false;
	runner.host_.forgetClaudePromptVerdict = (int) {};
	runner.host_.ensureHistoryLoadedForExit = (int taskId) {
		assert(taskId == tid);
		events ~= "load";
		return Nullable!TaskHistoryResolution.init;
	};
	runner.host_.finalReconcileJsonlIfPresent = (int taskId, Nullable!TaskHistoryResolution) {
		assert(taskId == tid && readText(path) == original ~ "\n");
		events ~= "reconcile";
		write(path, original ~ "\n" ~ finalRow ~ "\n");
	};
	runner.host_.stopJsonlWatch = (int taskId) {
		assert(taskId == tid && readText(path) == original ~ "\n" ~ finalRow ~ "\n");
		events ~= "stop";
	};
	bool shouldRepair = scenario == ExitCase.shutdown;
	bool shouldReadPrompt = shouldRepair || scenario == ExitCase.malformedOverride;
	int promptReads;
	runner.captureShutdownParkedCalls([tid: [toolId, secondToolId]]);
	runner.host_.readPromptFile = (string relative, string projectPath, string[string] vars) {
		assert(shouldReadPrompt && relative == relativePath && projectPath == project);
		++promptReads;
		return prompts.readPromptFile(relative, projectPath, vars);
	};
	capable.repair = (string[] lines, string id, string text) {
		assert(shouldRepair && runner.sessionForTask(tid) is session);
		assert(text == overrideText);
		if (id == toolId)
		{
			assert(lines == [original, finalRow]);
			events ~= "repair first";
			return new InterruptedToolCallRepair([rewritten, finalRow]);
		}
		assert(id == secondToolId && lines == [rewritten, finalRow]);
		events ~= "repair second";
		return new InterruptedToolCallRepair([rewritten, secondRewritten]);
	};
	runner.host_.usageSessionEnded = (int taskId) {
		assert(taskId == tid && runner.sessionForTask(tid) is null);
		assert(readText(path) == (shouldRepair ? rewritten ~ "\n" ~ secondRewritten ~ "\n"
			: original ~ "\n" ~ finalRow ~ "\n"));
		events ~= "remove";
	};

	fixture.task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	runner.installResourceTestOwner(tid, session, agent, profile);
	session.nativeSessionStarted(nativeId);
	fixture.shuttingDown = scenario != ExitCase.ordinary;
	session.exit(1);
	drainNextTicks();
	assert(promptReads == (shouldReadPrompt ? 1 : 0));
	assert(events == (shouldRepair
		? ["load", "reconcile", "stop", "repair first", "repair second", "remove"]
		: ["load", "reconcile", "stop", "remove"]));
}

@("Shutdown repairs the reconciled transcript after stopping the watcher and before removal")
unittest
{
	checkShutdownRepair(ExitCase.shutdown);
}

@("Shutdown completes cleanup and preserves the reconciled transcript when the project prompt is malformed")
unittest
{
	checkShutdownRepair(ExitCase.malformedOverride);
}

@("Ordinary exits skip shutdown repair even with parked tool IDs")
unittest
{
	checkShutdownRepair(ExitCase.ordinary);
}

@("Shutdown skips transcript repair for a file-backed driver without the capability")
unittest
{
	checkShutdownRepair(ExitCase.unsupported);
}
