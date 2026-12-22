module cydo.agent.process_launch_lease_test;

version (unittest):
version (linux):

import std.exception : collectException;
import std.file : exists, write;
import std.path : buildPath;
import std.process : ProcessException;

import ae.net.asockets : socketManager;
import cydo.runtime.launch.invocation : setupFaultForTest;
import cydo.agent.process : AgentProcess, FixtureProcessCleanup, SpawnInvocation;
import cydo.foundation.testing : HangGuard, TestDir;
import cydo.runtime.launch.types : ProcessLaunch;

@("Wrapped AgentProcess retains bind sources until exit and removes them before onExit")
unittest
{
	auto scratch = TestDir("agent-launch-lease");
	auto passwd = buildPath(scratch.path, "cydo-passwd");
	auto group = buildPath(scratch.path, "cydo-group");
	ProcessLaunch launch;
	launch.testWrapper = ["/bin/sh", "-c", `exec "$@"`, "wrapper"];
	auto taskLease = launch.ownArtifacts();
	scope (failure) if (taskLease !is null) taskLease.release();
	foreach (path; [passwd, group])
	{
		write(path, "bind source");
		launch.artifacts.adopt(path);
	}

	auto child = new AgentProcess(SpawnInvocation.forTask(launch, ["/bin/sh", "-c",
		`if IFS= read -r line; then exit 2; fi; test -f "$1" && test -f "$2"`,
		"child", passwd, group]));
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("wrapped child exit after closing stdin", &fixture.kill);
	scope (exit) guard.cancel();
	int[] statuses;
	bool removedAtExit;
	child.onExit = (int status) {
		guard.cancel();
		statuses ~= status;
		removedAtExit = !exists(passwd) && !exists(group);
	};

	taskLease.release();
	taskLease = null;
	auto retainedWhileRunning = exists(passwd) && exists(group);
	child.closeInput();
	socketManager.loop();

	guard.assertNotFired();
	assert(retainedWhileRunning, "The child must retain the bind sources after the task releases its lease");
	assert(statuses == [0], "The child must find both bind sources after stdin closes");
	assert(removedAtExit, "The bind sources must be gone when onExit runs");
}

@("Wrapped AgentProcess releases its launch lease when spawn fails")
unittest
{
	auto scratch = TestDir("agent-launch-spawn-failure");
	auto source = buildPath(scratch.path, "cydo-passwd");
	enum missingWrapper = "cydo-missing-launch-lease-wrapper";
	ProcessLaunch launch;
	launch.testWrapper = [missingWrapper];
	auto taskLease = launch.ownArtifacts();
	scope (failure) if (taskLease !is null) taskLease.release();
	write(source, "bind source");
	launch.artifacts.adopt(source);

	setupFaultForTest = (phase) {
		if (phase == typeof(phase).preparing)
		{
			taskLease.release();
			taskLease = null;
			assert(exists(source), "Construction must hold the launch before spawning");
		}
	};
	scope (exit) setupFaultForTest = null;

	auto error = collectException!ProcessException(
		new AgentProcess(SpawnInvocation.forTask(launch, ["/bin/true"])));
	assert(error !is null && error.msg == "Executable file not found: " ~ missingWrapper);
	assert(!exists(source), "The failed spawn must leave no lease holding the bind source");
}
