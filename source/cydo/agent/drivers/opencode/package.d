module cydo.agent.drivers.opencode;

version (unittest) import cydo.runtime.launch.types : testLaunch;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;

import cydo.foundation.platform.process : EnvironmentEntry;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.time.types : AbsTime;
import cydo.agent.contract;
import cydo.agent.session : AgentSession;
import cydo.agent.drivers.opencode.children : OpencodeChildRoute;
import cydo.agent.drivers.opencode.server : OpencodeHttpClosed;
import cydo.agent.drivers.opencode.session;
import cydo.foundation.json : OwnedJSONFragment, JSONFragment;
import cydo.protocol;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_paths;
import cydo.runtime.launch.sandbox_renderer : effectiveEnvValue, executableMountPaths, resolveExecutablePath;
import cydo.runtime.launch.types;
import std.exception : enforce;
import std.typecons : Nullable;

final class OpencodeAgent : DriverServedHistoryAgent, UncorrelatedMcpAgent
{
	@property HistoryLocatorIndex historyLocatorIndex() { return null; }

	private ModelSpec[string] aliases_;
	private Promise!string[string] versions_;

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		version (Posix) if ("PATH" !in env)
		{
			auto inheritedPath = effectiveEnvValue(env, "PATH");
			if (inheritedPath.length)
				env["PATH"] = inheritedPath;
		}

		auto binary = resolveExecutablePath(executableName(env), env);
		if (binary.length)
			foreach (path; executableMountPaths(binary))
				paths.requireReadVisible(path, SandboxPathOrigin(
					SandboxPathOriginKind.agentRequirement, "opencode", "OpenCode executable"));
	}

	@property string gitName() { return "OpenCode"; }
	@property string gitEmail() { return "noreply@opencode.ai"; }
	@property AgentDriver driver() { return AgentDriver.opencode; }
	@property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(AgentDriver.opencode, "XDG_DATA_HOME", ".local/share", [
			NativeProfileSupportRequirement(".local/state/opencode", PathAccess.rw, "OpenCode PTY registrations"),
			NativeProfileSupportRequirement(".cache/opencode", PathAccess.rw, "OpenCode cache"),
			NativeProfileSupportRequirement(".config/opencode", PathAccess.ro, "OpenCode user configuration"),
		]);
	}

	string executableName(const string[string] env) { return effectiveEnvValue(env, "CYDO_OPENCODE_BIN", "opencode"); }
	string unavailableReason(const ref ResolvedSandbox sandbox) { return null; }

	string imageInputRefusal(TaskResourceKind kind) pure { return null; }

	ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.opencode_session)
		{
			const historyMutation = !state.ownerAlive ? ActionState.ownerStopped
				: !state.routeAttached ? ActionState.routeDetached
				: state.resourceRunning ? ActionState.running : ActionState.available;
			return ActionSupport(send: state.routeInputOpen ? ActionState.available : ActionState.routeInputClosed, draft: state.routeInputOpen ? ActionState.available : ActionState.routeInputClosed,
				respond: !state.ownerAlive ? ActionState.ownerStopped
					: state.routeAttached ? ActionState.available : ActionState.routeDetached,
				interrupt: state.ownerInputClosed ? ActionState.routeInputClosed
					: !state.routeAttached ? ActionState.routeDetached
					: state.resourceRunning ? ActionState.available : ActionState.notRunning, manage: ActionState.available,
				fork: historyMutation, undo: historyMutation, file_revert: historyMutation);
		}
		assert(kind == TaskResourceKind.whole_session);
		return ActionSupport(send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available, resume: ActionState.available, draft: ActionState.available,
			configure: ActionState.available, respond: ActionState.available, manage: ActionState.available, ask_target: ActionState.available,
			mcp_status: state.ownerAlive ? ActionState.available : ActionState.ownerStopped,
			fork: ActionState.available, undo: ActionState.available, file_revert: ActionState.available);
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		return new OpencodeSession(tid, resumeSessionId, launch, config, &versionFor);
	}

	OpencodeSession openHistoryOwner(int tid, string sessionId, ProcessLaunch launch, SessionConfig config)
	{
		assert(sessionId.length);
		// A history owner keeps the session's native model.
		config.model = null;
		config.effort = null;
		return new OpencodeSession(tid, sessionId, launch, config, &versionFor);
	}

	Promise!string coldForkHistory(string sessionId, HistoryBoundary boundary, ProcessLaunch launch)
	{
		return coldForkOpencodeHistory(launch, sessionId, boundary);
	}

	private Promise!string versionFor(ProcessLaunch launch)
	{
		auto executable = launch.executablePath;
		if (auto cached = executable in versions_)
			return *cached;
		auto probe = probeOpencodeVersion(launch);
		versions_[executable] = probe;
		probe.except((Exception) { versions_.remove(executable); }).ignoreResult();
		return probe;
	}

	string extractResultText(string line)
	{
		return isTurnResult(line) ? translatedEventAs!TurnResultEvent(line).result : null;
	}

	bool isTurnResult(string line) { return translatedEventHead(line).type == "turn/result"; }

	void setModelAliases(ModelSpec[string] aliases) { aliases_ = aliases; }
	void setSystemKeyword(string keyword) {}

	ModelSpec resolveModelSpec(string modelClass)
	{
		if (auto aliasSpec = modelClass in aliases_)
			return *aliasSpec;
		switch (modelClass)
		{
		case "", "small", "medium", "large":
			return ModelSpec.init;
		default:
			return ModelSpec(ModelSpecFields(model: modelClass));
		}
	}

	@property string lastMcpConfigPath() { return null; }
	@property bool needsBash() { return false; }
	@property bool supportsFileRevert() { return true; }
	@property bool supportsLiveModelChange() { return true; }
	@property bool supportsSteering() { return true; }
	@property bool supportsDeveloperPrompt() { return true; }
	@property const(string)[] effortLevels() { return null; }

	string historyPath(string, const ref NativeHistoryProfile, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession || target.kind == TaskResourceKind.opencode_session);
		return null;
	}

	void registerHistoryPath(string, string, const ref NativeHistoryProfile) {}
	string createHistoryForkDestination(string, string, const ref NativeHistoryProfile) { return null; }
	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content) { return null; }
	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init) { return HistoryReplay.init; }
	string rewriteSessionId(string line, string, string) { return line; }
	bool[int] inactiveHistoryLines(string, string = null, HistoryTarget target = HistoryTarget.init) { return null; }
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string, int = 0) { return null; }
	InterruptedToolCallRepair repairInterruptedToolCall(string[], string, string, JSONFragment) { return null; }
	bool forkIdMatchesLine(string, int, string) { return false; }
	bool[int] historyLinesDependentOn(string, scope bool delegate(int), string = null) { return null; }
	@property bool supportsJsonlMessageEditing() const { return false; }
	bool historyRecordIdMatchesLine(string, int, string) { return false; }
	bool isForkableLine(string) { return false; }
	bool isHistoryPrompt(string) { return false; }
	Nullable!AbsTime workRecordTime(string) { return Nullable!AbsTime.init; }
	Promise!RewindResult rewindFiles(string, string, ProcessLaunch) { assert(0, "OpenCode reverts files through native history operations"); }
	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile) { return null; }
	string[string] readSessionNames(const ref NativeHistoryProfile profile) { return null; }
	SessionMeta readSessionMeta(const ref DiscoveredSession session) { return SessionMeta.init; }

	Promise!(OwnedJSONFragment[]) readUndoRecords(string sessionId, HistoryTarget target, const ref NativeHistoryProfile profile,
		AgentSession owner, Promise!DriverHistoryLaunch delegate() obtainLaunch)
	{
		if (auto route = cast(OpencodeChildRoute) owner)
			return route.readNativeRecords(target.id);
		if (auto session = cast(OpencodeSession) owner)
			return session.readNativeRecords(sessionId);
		assert(target.isSession);
		auto capturedProfile = profile;
		return obtainLaunch().then((launch) {
			enforce(launch.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile),
				"OpenCode history launch must use the captured source profile");
			return coldReadOpencodeRecords(launch.processLaunch, sessionId);
		});
	}

	Promise!DriverHistory loadHistory(string sessionId, const ref NativeHistoryProfile profile,
		AgentSession delegate() currentOwner, const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession || target.kind == TaskResourceKind.opencode_session);
		auto capturedProfile = profile;
		Promise!DriverHistory dispatch(DriverHistoryLaunch resolvedLaunch = null)
		{
			Promise!DriverHistory live;
			Promise!void leaseExited;
			auto current = currentOwner();
			if (auto child = cast(OpencodeChildRoute) current)
			{
				live = child.readHistory(target.id, liveTurnIds);
				leaseExited = child.leaseExited;
			}
			else if (auto owner = cast(OpencodeSession) current)
			{
				live = owner.readHistory(sessionId, target, liveTurnIds);
				leaseExited = owner.leaseExited;
			}
			else if (resolvedLaunch !is null)
				return readPassiveOpencodeHistory(resolvedLaunch, sessionId, target);
			else
				return obtainLaunch().then((launch) {
					enforce(launch.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile),
						"OpenCode history launch must use the captured source profile");
					return dispatch(launch);
				});

			if (target.isSession)
				return live;
			return live.then(null, (Exception error) {
				if (cast(OpencodeHttpClosed) error)
					return leaseExited.then(() => dispatch());
				return reject!DriverHistory(error);
			});
		}

		return resolve().then(() => dispatch());
	}

	Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		return opencodeOneShot(launch, resolveModelSpec(modelClass), prompt);
	}
}

version (Posix)
@("OpenCode rejects a mismatched cold history profile before spawning a reader")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : TestDir, drainNextTicks;
	import std.conv : octal;
	import std.file : exists, setAttributes, write;
	import std.path : buildPath;

	auto dir = TestDir("opencode-history-profile");
	auto agent = new OpencodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir.sub("source"));
	auto launch = testLaunch(profile: NativeHistoryProfile(agent.driver, dir.sub("different")),
		executable: buildPath(dir.path, "reader"),
		spec: ProcessSpec(cwd: dir.path)).launch;
	write(launch.executablePath, "#!/bin/sh\n: > reader-started\n");
	setAttributes(launch.executablePath, octal!700);

	auto pending = new Promise!DriverHistoryLaunch;
	size_t requests;
	string error;
	const(bool[string]) turnIds() { return null; }
	agent.loadHistory("session", profile, () => null, &turnIds, () {
		++requests;
		return pending;
	}).then((DriverHistory) { assert(false, "Mismatched history launch fulfilled"); },
		(Exception failure) { error = failure.msg; }).ignoreResult();

	drainNextTicks();
	assert(requests == 1 && error is null);
	pending.fulfill(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy, launch, SessionConfig.init));
	socketManager.loop();
	assert(!exists(buildPath(dir.path, "reader-started")));
	assert(error == "OpenCode history launch must use the captured source profile", error);
}

@("OpenCode model classes default to the profile and aliases keep the effort")
unittest
{
	auto agent = new OpencodeAgent;
	foreach (name; ["small", "medium", "large"])
		assert(agent.resolveModelSpec(name).model.length == 0);
	assert(agent.resolveModelSpec("anthropic/claude-sonnet-4-6").model == "anthropic/claude-sonnet-4-6");
	agent.setModelAliases(["small": ModelSpec(ModelSpecFields("anthropic/claude-haiku-4-5", "low"))]);
	assert(agent.resolveModelSpec("small").effort == "low");
}

@("OpenCode keeps the shell PATH in its isolated environment")
unittest
{
	import cydo.foundation.testing : ScopedEnv;

	auto host = ScopedEnv(["PATH": "/opencode-test-bin"]);
	auto agent = new OpencodeAgent;
	SandboxPaths paths;
	string[string] env;
	EnvironmentEntry[] driverEnv;
	agent.configureSandbox(paths, env, driverEnv);
	assert(env["PATH"] == "/opencode-test-bin");

	env["PATH"] = "/explicit-test-bin";
	agent.configureSandbox(paths, env, driverEnv);
	assert(env["PATH"] == "/explicit-test-bin");
}
