module cydo.agent.drivers.claude_launch_artifact_test;

version (unittest):
version (linux):

import std.conv : octal;
import std.exception : collectException;
import std.file : dirEntries, exists, isDir, setAttributes, SpanMode, write;
import std.path : buildPath;
import std.process : ProcessException;

import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, killAndAwaitExit;
import cydo.foundation.testing : TestDir;
import cydo.runtime.config : AgentDriver;
import cydo.runtime.launch.types : NativeHistoryProfile, testLaunch;

@("A borrowed Claude launch keeps its own MCP config across a task restart")
unittest
{
	enum tid = 42;
	auto scratch = TestDir("claude-launch-artifacts");
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	auto executable = buildPath(scratch.path, "claude");
	write(executable, "#!/bin/sh\nwhile IFS= read -r line; do :; done\n");
	setAttributes(executable, octal!700);
	auto newerOwner = testLaunch(profile: profile, executable: executable);
	scope (exit) newerOwner.release();
	auto newer = newerOwner.launch;

	string olderPath, newerPath;
	{
		auto olderOwner = testLaunch(profile: profile, executable: executable);
		auto older = olderOwner.launch;
		auto borrowed = older.hold();
		scope (exit) borrowed.release();
		{
			scope (exit) olderOwner.release();
			auto session = cast(ClaudeCodeSession) agent.createSession(tid, null, older);
			scope (exit) killAndAwaitExit(session);
			olderPath = agent.lastMcpConfigPath;
			assert(exists(olderPath));
			older.artifacts.adopt(olderPath);
		}
		assert(exists(olderPath), "The borrowed lease must retain the first launch's config");

		auto session = cast(ClaudeCodeSession) agent.createSession(tid, null, newer);
		scope (exit) killAndAwaitExit(session);
		newerPath = agent.lastMcpConfigPath;
		assert(newerPath != olderPath, "A restart must use a separate config file");
		assert(exists(olderPath) && exists(newerPath));
		newer.artifacts.adopt(newerPath);
	}

	assert(!exists(olderPath), "Releasing the final lease must remove the old config");
	assert(exists(newerPath), "Releasing the old launch must leave the restart's config intact");
}

@("Claude createSession removes its MCP config when spawning fails")
unittest
{
	auto scratch = TestDir("claude-launch-spawn-failure");
	auto configDir = buildPath(scratch.path, "mcp-configs");
	enum missingWrapper = "cydo-missing-claude-launch-wrapper";
	auto owner = testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, scratch.path),
		executable: "/bin/sh", wrapper: [missingWrapper]);
	scope (exit) owner.release();
	auto launch = owner.launch;
	auto agent = new ClaudeCodeAgent;

	assert(!exists(configDir));
	auto error = collectException!ProcessException(agent.createSession(42, null, launch));
	assert(error !is null && error.msg == "Executable file not found: " ~ missingWrapper);
	assert(isDir(configDir), "The launch must reach MCP config generation before failing");
	assert(dirEntries(configDir, SpanMode.shallow).empty,
		"The failed launch must leave the config directory empty");
}
