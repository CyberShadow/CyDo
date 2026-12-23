module cydo.agent.drivers.pi;

version (unittest) import cydo.runtime.launch.types : testLaunch;
import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;

import cydo.foundation.platform.process : EnvironmentEntry;
import cydo.foundation.platform.fs : realPath, writeNewPrivateFile;
import cydo.foundation.json : JSONFragment, JSONPartial, toJson;
import ae.utils.promise : Promise, resolve;
import ae.utils.time.types : AbsTime;
import cydo.agent.contract;
import cydo.agent.drivers.pi.session : PiSession;
import tree = cydo.agent.drivers.pi.tree;
import translate = cydo.agent.drivers.pi.translate;
import cydo.agent.process : AgentProcess, FramingMode, ProcessSpec, SpawnInvocation, TaskSpawnOptions;
import cydo.agent.session : AgentSession;
import cydo.protocol : TaskResourceKind, translatedEventAs;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_renderer : effectiveEnvValue, executableMountPaths, resolveExecutablePath;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryPath;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportGrant, NativeProfileSupportRequirement, ProcessLaunch, ResolvedSandbox;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin, SandboxPathOriginKind, SandboxPaths;
import std.algorithm.searching : endsWith;
import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.file : dirEntries, exists, FileException, mkdirRecurse, remove, SpanMode;
import std.logger : warningf;
import std.path : baseName, buildPath, dirName, isAbsolute;
import std.stdio : File;
import std.string : strip;
import std.typecons : Nullable;
import std.uuid : randomUUID;

private enum backgroundIsolationFlags = ["--no-approve", "--no-extensions", "--no-mcp",
	"--no-skills", "--no-prompt-templates"];
private enum rpcSessionFlags = ["--no-prompt-templates"];

final class PiAgent : Agent
{
	private HistoryLocatorIndex locator;
	this() { locator = new HistoryLocatorIndex(&scanHistory); }
	@property HistoryLocatorIndex historyLocatorIndex() { return locator; }

	private ModelSpec[string] aliases;
	private Promise!string[string] versions;
	private string extensionPath;

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		auto pi = resolveExecutablePath(executableName(env), env);
		if (pi.length == 0)
			return;

		auto origin = SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "pi", "Pi executable");
		foreach (path; executableMountPaths(pi))
			paths.requireReadVisible(path, origin);

		// npm's bin link points into a package whose code and dependencies live
		// alongside the launcher, under the same node_modules tree.
		for (auto path = dirName(realPath(pi)); path != dirName(path); path = dirName(path))
		{
			if (baseName(path) == "node_modules")
			{
				paths.requireReadVisible(path, origin);
				break;
			}
		}

		auto node = resolveExecutablePath("node", env);
		if (node.length > 0)
		{
			origin = SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "pi", "Pi Node.js runtime");
			foreach (path; executableMountPaths(node))
				paths.requireReadVisible(path, origin);
			version (Posix) env["PATH"] = dirName(node) ~ ":" ~ effectiveEnvValue(env, "PATH", "/usr/bin:/bin");
		}
	}
	@property string gitName() { return "Pi"; }
	@property string gitEmail() { return "noreply@earendil.com"; }
	@property AgentDriver driver() { return AgentDriver.pi; }
	override string imageInputRefusal(TaskResourceKind kind) pure { return null; }
	@property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(AgentDriver.pi, "PI_CODING_AGENT_DIR", ".pi/agent", [
			NativeProfileSupportRequirement(".agents/skills", PathAccess.ro, "Pi user skills",
				grant: NativeProfileSupportGrant.readVisibleIfPresent),
		]);
	}
	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return null;
	}

	string executableName(const string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_PI_BIN", "pi");
	}
	@property string lastMcpConfigPath() { return extensionPath; }
	@property bool needsBash() { return false; }
	override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		assert(kind == TaskResourceKind.whole_session);
		return ActionSupport(
			send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available, resume: ActionState.available, draft: ActionState.available,
			configure: ActionState.available, respond: ActionState.available, manage: ActionState.available, ask_target: ActionState.available,
			background_tool_call: ActionState.available,
		);
	}
	@property bool supportsLiveModelChange() { return true; }
	@property bool supportsSteering() { return true; }
	@property bool supportsDeveloperPrompt() { return true; }
	@property bool supportsJsonlMessageEditing() const { return false; }
	@property const(string)[] effortLevels()
	{
		return ["off", "minimal", "low", "medium", "high", "xhigh", "max"];
	}

	void setModelAliases(ModelSpec[string] value) { aliases = value; }
	void setSystemKeyword(string keyword) {}
	ModelSpec resolveModelSpec(string modelClass)
	{
		if (auto aliasSpec = modelClass in aliases)
			return *aliasSpec;
		switch (modelClass)
		{
		case "small", "medium", "large":
			return ModelSpec.init;
		default:
			return ModelSpec(ModelSpecFields(model: modelClass));
		}
	}

	private struct RpcLaunch
	{
		string[] args;
		string sessionDir, resumePath, correction, extension, prompt;
	}

	private RpcLaunch prepareRpcLaunch(int tid, string resumeId, ProcessLaunch launch,
		SessionConfig config)
	{
		auto profile = launch.nativeHistoryProfile;
		auto workDir = launch.workDir;
		enforce(isAbsolute(workDir), "Pi requires an absolute working directory");
		string sessionDir, resumePath;
		if (resumeId.length)
		{
			resumePath = historyPath(resumeId, profile);
			enforce(isAbsolute(resumePath), "Pi history file not found for " ~ resumeId);
			auto file = File(resumePath, "r");
			auto header = tree.parseHeader(file.readln());
			enforce(header.id == resumeId, "Pi history header has an unexpected session ID");
			enforce(header.cwd == workDir, "Pi history cwd " ~ header.cwd ~ " differs from " ~ workDir);
			sessionDir = dirName(resumePath);
		}
		else
		{
			auto encoded = workDir[1 .. $].dup;
			foreach (ref c; encoded)
				if (c == '/' || c == '\\' || c == ':')
					c = '-';
			sessionDir = buildPath(profile.root, "sessions", "--" ~ encoded.idup ~ "--");
		}
		string[] args = [launch.executablePath.length ? launch.executablePath : launch.requestedExecutable,
			"--mode", "rpc", "--agent-dir", profile.root,
			"--session-dir", sessionDir];
		if (resumePath.length)
			args ~= ["--session", resumePath];

		auto overlay = buildPath(profile.root, "cydo");
		mkdirRecurse(overlay);
		auto nonce = randomUUID().toString();
		auto stem = buildPath(overlay, "pi-" ~ tid.to!string ~ "-" ~ nonce);
		auto extension = stem ~ ".mjs";
		auto prompt = stem ~ ".txt";
		auto correction = "cydo-correct-" ~ nonce;
		static struct ExtensionConfig
		{
			string cydo;
			string[string] env;
			string[] tools;
			string correction;
		}
		auto extensionConfig = ExtensionConfig(cydoBinaryPath, [
			"CYDO_TID": tid.to!string,
			"CYDO_SOCKET": config.mcpSocketPath.length ? config.mcpSocketPath : "",
			"CYDO_TOOL_PLACEHOLDERS": toJson(config.toolPlaceholders),
			"CYDO_INCLUDE_TOOLS": config.includeTools.length ? config.includeTools.join(",") : "",
		], config.includeTools, correction);
		writeNewPrivateFile(extension, "const config = " ~ toJson(extensionConfig) ~ ";\n"
			~ import("cydo-extension.mjs"), "Pi session artifact");
		scope (failure) remove(extension);
		writeNewPrivateFile(prompt, config.appendSystemPrompt, "Pi session artifact");
		scope (failure) remove(prompt);

		args ~= rpcSessionFlags ~ ["-e", extension, "--append-system-prompt", prompt];
		return RpcLaunch(args, sessionDir, resumePath, correction, extension, prompt);
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		auto rpc = prepareRpcLaunch(tid, resumeSessionId, launch, config);
		scope (failure)
		{
			remove(rpc.extension);
			remove(rpc.prompt);
		}
		auto process = new AgentProcess(SpawnInvocation.forTask(launch, rpc.args,
			TaskSpawnOptions(memoryScopeSlice: launch.sandbox.agentScope.isNull
				? null : launch.sandbox.agentScope.get.host.slice,
			useChildCwdForLauncher: true)), logName: "pi");
		auto profile = launch.nativeHistoryProfile;
		auto session = new PiSession(process, config, resumeSessionId, rpc.sessionDir, rpc.resumePath, rpc.correction,
			() => versionFor(launch), (id, path) => registerHistoryPath(id, path, profile),
			() {
				import core.stdc.errno : ENOENT;

				try
					remove(rpc.prompt);
				catch (FileException error)
					if (error.errno != ENOENT)
						warningf("Could not remove Pi session prompt: %s", error.msg);
			}, () => launchDefaultsProbe(launch));
		extensionPath = rpc.extension;
		return session;
	}

	private static AgentProcess launchDefaultsProbe(ProcessLaunch launch)
	{
		auto args = [launch.executablePath.length ? launch.executablePath : launch.requestedExecutable,
			"--mode", "rpc", "--agent-dir", launch.nativeHistoryProfile.root, "--no-session"] ~ backgroundIsolationFlags;
		return new AgentProcess(SpawnInvocation.forTask(launch, args, TaskSpawnOptions(useChildCwdForLauncher: true)),
			logName: "pi-defaults");
	}

	private Promise!string versionFor(ProcessLaunch launch)
	{
		auto binary = launch.executablePath;
		if (binary.length == 0)
			return resolve(cast(string) null);
		if (auto cached = binary in versions)
			return *cached;
		auto result = collectOutput(launch, [binary, "--version"]);
		versions[binary] = result;
		result.except((Exception error) { versions.remove(binary); }).ignoreResult();
		return result;
	}

	Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		auto args = printArguments(launch, resolveModelSpec(modelClass));
		// Large custom templates use stdin.
		// Pi trims the piped prompt at the input boundary.
		if (prompt.length > 128 * 1024 - 1)
			return collectOutput(launch, args, prompt);
		return collectOutput(launch, args ~ ["--", prompt.length ? prompt : ""]);
	}

	private static string[] printArguments(ProcessLaunch launch, ModelSpec spec)
	{
		auto args = [launch.executablePath.length ? launch.executablePath : launch.requestedExecutable,
			"--agent-dir", launch.nativeHistoryProfile.root,
			"--print", "--no-session", "--no-tools", "--no-context-files"] ~ backgroundIsolationFlags;
		if (spec.model.length)
			args ~= ["--model", spec.model];
		if (spec.effort.length)
			args ~= ["--thinking", spec.effort];
		return args;
	}

	private static Promise!string collectOutput(ProcessLaunch launch, string[] args, string input = null)
	{
		auto result = new Promise!string;
		try
		{
			auto child = new AgentProcess(SpawnInvocation.forTask(launch, args, TaskSpawnOptions(useChildCwdForLauncher: true)),
				noStdin: input is null,
				mode: FramingMode.raw, logName: "pi-one-shot");
			string stdout, stderr;
			child.onStdoutLine = (chunk) { stdout ~= chunk; };
			child.onStderrLine = (line) { stderr ~= line ~ "\n"; };
			child.onExit = (status) {
				if (status == 0)
					result.fulfill(stdout.strip);
				else
					result.reject(oneShotFailure("Pi exited with status " ~ status.to!string, stderr));
			};
			if (input !is null)
			{
				child.sendMessage(input);
				child.closeInput();
			}
		}
		catch (Exception error)
			result.reject(error);
		return result;
	}

	string historyPath(string id, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return locator.lookup(profile.root, id);
	}

	private static HistoryIndex scanHistory(string root)
	{
		HistoryIndex snapshot;
		auto sessions = buildPath(root, "sessions");
		if (!exists(sessions))
			return snapshot;
		foreach (folder; dirEntries(sessions, SpanMode.shallow))
		{
			try
			{
				if (!folder.isDir)
					continue;
				foreach (entry; dirEntries(folder.name, SpanMode.shallow))
					if (entry.isFile && entry.name.endsWith(".jsonl"))
					{
						auto basename = baseName(entry.name, ".jsonl");
						foreach (i, c; basename)
							if (c == '_')
							{
								auto id = basename[i + 1 .. $];
								if (id in snapshot.paths)
									snapshot.ambiguous[id] = true;
								else
									snapshot.paths[id] = entry.name;
							}
					}
			}
			catch (FileException e)
				warningf("Pi history scan skipped %s: %s", folder.name, e.msg);
		}
		return snapshot;
	}

	void registerHistoryPath(string id, string path, const ref NativeHistoryProfile profile)
	{
		locator.assign(profile.root, id, path);
	}

	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		return null;
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return translate.createHistoryReplay();
	}
	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		bool[int] result;
		foreach (line; tree.inactiveLines(content))
			result[line] = true;
		return result;
	}
	bool isHistoryPrompt(string line) { assert(false); }
	Nullable!AbsTime workRecordTime(string line) { return tree.workRecordTime(line); }
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
	{
		return [];
	}
	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile) { return []; }
	string[string] readSessionNames(const ref NativeHistoryProfile profile) { return null; }
	SessionMeta readSessionMeta(const ref DiscoveredSession session) { assert(false, "Pi import is unsupported"); }
	string createHistoryForkDestination(string id, string source, const ref NativeHistoryProfile profile)
	{
		assert(false, "Pi history fork is unsupported");
	}
	string rewriteSessionId(string line, string oldId, string newId) { assert(false, "Pi history fork is unsupported"); }
	bool forkIdMatchesLine(string line, int lineNum, string id) { assert(false, "Pi history fork is unsupported"); }
	bool historyRecordIdMatchesLine(string line, int lineNum, string id) { assert(false, "Pi history edit is unsupported"); }
	bool isForkableLine(string line) { assert(false, "Pi history undo is unsupported"); }
	bool[int] historyLinesDependentOn(string content, scope bool delegate(int) dropped, string path = null)
	{
		assert(false, "Pi history mutation is unsupported");
	}
	Promise!RewindResult rewindFiles(string id, string afterUuid, ProcessLaunch launch)
	{
		assert(false, "Pi file revert is unsupported");
	}
	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string tool, string result, JSONFragment structuredContent)
	{
		assert(false, "Pi history repair is unsupported");
	}

	bool isTurnResult(string line) { return translatedEventAs!EventType(line).type == "turn/result"; }
	string extractResultText(string line)
	{
		@JSONPartial static struct Result { string type; string result; }
		auto event = translatedEventAs!Result(line);
		return event.type == "turn/result" ? event.result : null;
	}
}

@JSONPartial private struct EventType { string type; }

@("Pi isolates RPC and print launches while resuming by registered path")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.testing : TestDir;
	import std.algorithm.searching : startsWith;
	import std.file : readText, write;
	import std.string : lineSplitter;

	auto scratch = TestDir("pi-launch");
	auto agent = new PiAgent;
	auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
	auto launch = testLaunch(profile: profile, spec: ProcessSpec(cwd: "/workspace/job:wt"),
		executable: "/bin/pi").launch;
	auto config = SessionConfig(appendSystemPrompt: "Read this developer prompt",
		mcpSocketPath: "/socket", toolPlaceholders: ["first": "replacement"],
		includeTools: ["Ask", "Answer"]);
	auto first = agent.prepareRpcLaunch(12, null, launch, config);
	assert(first.args == ["/bin/pi", "--mode", "rpc", "--agent-dir", profile.root,
		"--session-dir", buildPath(profile.root, "sessions", "--workspace-job-wt--"),
		"--no-prompt-templates", "-e", first.extension, "--append-system-prompt", first.prompt]);
	assert(readText(first.prompt) == config.appendSystemPrompt);
	auto source = readText(first.extension).lineSplitter.front;
	enum declaration = "const config = ";
	assert(source.startsWith(declaration));
	@JSONPartial static struct ExtensionConfig
	{
		string[string] env;
		string correction;
	}
	auto embedded = jsonParse!ExtensionConfig(source[declaration.length .. $ - 1]);
	assert(embedded.env == ["CYDO_TID": "12", "CYDO_SOCKET": "/socket",
		"CYDO_TOOL_PLACEHOLDERS": toJson(config.toolPlaceholders), "CYDO_INCLUDE_TOOLS": "Ask,Answer"]);
	assert(embedded.correction == first.correction);

	auto exactPath = buildPath(profile.root, "exact.jsonl");
	write(exactPath, "{\"type\":\"session\",\"version\":3,\"id\":\"resume\",\"cwd\":\"/workspace/job:wt\",\"timestamp\":\"2026-12-05T00:00:00Z\"}\n");
	agent.locator.install(profile.root, agent.locator.scan(profile.root));
	agent.registerHistoryPath("resume", exactPath, profile);
	auto resumed = agent.prepareRpcLaunch(12, "resume", launch, config);
	assert(resumed.args[7 .. 9] == ["--session", exactPath]);
	assert(PiAgent.printArguments(launch, ModelSpec.init)
		== ["/bin/pi", "--agent-dir", profile.root, "--print", "--no-session",
			"--no-tools", "--no-context-files", "--no-approve", "--no-extensions", "--no-mcp",
			"--no-skills", "--no-prompt-templates"]);
}

@("Pi launches and resumes the exact journal outside the cwd-derived directory")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.json : jsonParse;
	import cydo.agent.session : EndMode;
	import cydo.agent.drivers.pi.session : unknownStatsReply;
	import cydo.foundation.testing : HangGuard, TestDir;
	import cydo.protocol : SessionInitEvent;
	import std.algorithm.searching : countUntil;
	import std.file : readText, write;
	import std.string : splitLines;

	foreach (mismatch; ["", "file", "id"])
	{
		auto scratch = TestDir("pi-resume-launch");
		auto argvFile = buildPath(scratch.path, "argv");
		auto restored = buildPath(scratch.path, "sessions", "restored");
		mkdirRecurse(restored);
		auto journal = buildPath(restored, "2026-12-05_resume.jsonl");
		write(journal, `{"type":"session","version":3,"id":"resume","cwd":` ~ toJson(scratch.path)
			~ `,"timestamp":"2026-12-05T00:00:00Z"}` ~ "\n");
		auto reportedPath = mismatch == "file" ? buildPath(restored, "wrong.jsonl") : journal;
		auto reportedId = mismatch == "id" ? "wrong" : "resume";
		auto state = `{"sessionFile":` ~ toJson(reportedPath) ~ `,"sessionId":` ~ toJson(reportedId)
			~ `,"model":{"provider":"anthropic","id":"fixture"},"thinkingLevel":"off",`
			~ `"steeringMode":"one-at-a-time","followUpMode":"one-at-a-time"}`;
		// Record argv beyond sandbox-init and answer the real startup writes.
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.pi, scratch.path),
			spec: ProcessSpec(cwd: scratch.path), executable: "/bin/pi", wrapper: ["bash", "-ec",
			q"SH
output="$1"
state="$2"
stats="$3"
shift 3
test "$2" = sandbox-init
test "$3" = --exec-status-fd
status_fd="$4"
test "$5" = --env-fd
test "$7" = --open-file-limit
test "$9" = --
shift 9
if test "${2-}" = "--version"; then printf '%s\n' '1.8.0'; exit; fi
if test "$6" = "--no-session"; then output="$output.probe"; fi
printf '%s\n' "$@" > "$output"
# Report successful exec before waiting on RPC, as sandbox-init would.
exec {status_fd}>&-
IFS= read -r request
test "$request" = '{"type":"get_state","id":"1"}'
printf '{"type":"response","id":"1","command":"get_state","success":true,"data":%s}\n' "$state"
if IFS= read -r request; then
  test "$request" = '{"type":"get_entries","id":"2"}'
  printf '%s\n' '{"type":"response","id":"2","command":"get_entries","success":true,"data":{"entries":[],"leafId":null}}'
  IFS= read -r request
  test "$request" = '{"type":"get_state","id":"3"}'
  printf '{"type":"response","id":"3","command":"get_state","success":true,"data":%s}\n' "$state"
  IFS= read -r request
  test "$request" = '{"type":"get_session_stats","id":"4"}'
  printf '{"type":"response","id":"4","command":"get_session_stats","success":true,"data":%s}\n' "$stats"
fi
cat >/dev/null
SH", "pi-launch", argvFile, state, unknownStatsReply]).launch;
		auto agent = new PiAgent;
		agent.locator.install(scratch.path, agent.locator.scan(scratch.path));
		auto session = agent.createSession(12, "resume", launch);
		auto extension = agent.lastMcpConfigPath;
		assert(extension.length > 0 && exists(extension));
		auto guard = HangGuard("Pi exact journal resume", () { session.kill(); });
		int exitStatus = -1;
		string initialized, registered, persisted;
		session.onNativeSessionPersisted = (id) { persisted = id; };
		session.onNativeSessionStarted = (id) { registered = id; };
		session.onOutput = (event) {
			if (jsonParse!EventType(event.translated).type == "session/init")
			{
				initialized = jsonParse!SessionInitEvent(event.translated).session_id;
				auto args = readText(argvFile).splitLines();
				remove(args[args.countUntil("--append-system-prompt") + 1]);
				session.end(EndMode.finishTurn);
			}
		};
		session.onExit = (status) { exitStatus = status; guard.cancel(); };
		socketManager.loop();
		guard.assertNotFired();

		auto args = readText(argvFile).splitLines();
		assert(args[5 .. 9] == ["--session-dir", restored, "--session", journal]);
		auto flag = args.countUntil("-e");
		assert(flag >= 0 && args[flag + 1] == extension);
		assert(exitStatus == 0 && persisted == registered);
		if (mismatch.length)
		{
			assert(!initialized.length && !registered.length);
			assert(session.startupFailure == (mismatch == "id" ? "Pi resumed an unexpected session ID"
				: "Pi resumed an unexpected session file: " ~ reportedPath));
		}
		else
		{
			import std.exception : assertThrown;

			auto probeArgs = readText(argvFile ~ ".probe").splitLines();
			assert(probeArgs == ["/bin/pi", "--mode", "rpc", "--agent-dir", scratch.path, "--no-session",
				"--no-approve", "--no-extensions", "--no-mcp", "--no-skills", "--no-prompt-templates"]);
			assert(initialized == "resume" && registered == "resume" && !session.startupFailure.length,
				session.startupFailure);
			remove(journal);
			// A registered journal that disappears must not turn into a fresh launch.
			assertThrown!Exception(agent.createSession(12, registered, launch));
		}
	}
}

@("Pi sandbox makes a user-installed npm launcher and Node runtime visible")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : setAttributes, symlink, write;

	auto scratch = TestDir("pi-sandbox-spec");
	auto bin = buildPath(scratch.path, "npm", "bin");
	auto modules = buildPath(scratch.path, "npm", "lib", "node_modules");
	auto dist = buildPath(modules, "@earendil-works", "pi-coding-agent", "dist");
	auto runtime = buildPath(scratch.path, "node", "bin");
	foreach (path; [bin, dist, runtime])
		mkdirRecurse(path);
	auto cli = buildPath(dist, "cli.js");
	auto npmPi = buildPath(bin, "pi");
	auto node = buildPath(runtime, "node");
	write(cli, "#!/usr/bin/env node\n");
	write(node, "");
	setAttributes(cli, 0x1c0);
	setAttributes(node, 0x1c0);
	symlink(cli, npmPi);

	foreach (useOverride; [false, true])
	{
		string[string] env = ["PATH": bin ~ ":" ~ runtime];
		if (useOverride)
			env["CYDO_PI_BIN"] = npmPi;
		SandboxPaths paths;
		EnvironmentEntry[] driverEnv;
		(new PiAgent).configureSandbox(paths, env, driverEnv);
		foreach (required; [bin, dist, modules, runtime])
			assert(!paths.exact(required).isNull && !paths.exact(required).get.requirement.isNull);
		assert(env["PATH"] == runtime ~ ":" ~ bin ~ ":" ~ runtime);
	}
}

@("Pi launch makes existing skills in the rendered child HOME read-visible")
unittest
{
	import cydo.foundation.testing : ScopedEnv, TestDir;
	import cydo.runtime.config : SandboxConfig;
	import cydo.runtime.launch.environment : resolveNativeHistoryProfile;
	import cydo.runtime.launch.sandbox_renderer : prepareProcessLaunch;
	import cydo.runtime.launch.sandbox_resolver : resolveSandbox;
	import cydo.runtime.launch.types : AgentSandboxConfig, RuntimeDirBase;
	import std.file : rmdir, setAttributes, write;

	auto scratch = TestDir("pi-sandbox-skills");
	auto home = ScopedEnv(["HOME": scratch.path, "PI_CODING_AGENT_DIR": null]);
	auto hostSkills = buildPath(scratch.path, ".agents", "skills");
	auto alternateHome = buildPath(scratch.path, "child-home");
	auto alternateSkills = buildPath(alternateHome, ".agents", "skills");
	auto pi = buildPath(scratch.path, "pi");
	auto fakeBwrap = buildPath(scratch.path, "bwrap");
	auto runtime = TestDir("pi-sandbox-runtime");
	mkdirRecurse(hostSkills);
	mkdirRecurse(alternateSkills);
	write(pi, "");
	write(fakeBwrap, "");
	setAttributes(pi, 0x1c0);

	auto agent = new PiAgent;
	auto sandboxAgent = AgentSandboxConfig(configureSandbox: &agent.configureSandbox, agentName: "pi");
	auto rule = agent.nativeHistoryRule;
	void check(string configuredHome, string expectedSkills, string absentSkills)
	{
		auto config = SandboxConfig(env: ["PATH": scratch.path]);
		if (configuredHome !is null)
			config.env["HOME"] = configuredHome;
		auto sandbox = resolveSandbox(SandboxConfig.init, config, SandboxConfig.init, sandboxAgent, "");
		assert(sandbox.paths.exact(alternateSkills).isNull && sandbox.paths.exact(hostSkills).isNull);
		sandbox.bwrapCandidates = [fakeBwrap];
		sandbox.isolate_filesystem = true;
		sandbox.runtimeBase = RuntimeDirBase(runtime.path, "cydo");
		auto profile = resolveNativeHistoryProfile(sandbox, rule);
		auto launchLease = prepareProcessLaunch(sandbox, rule, profile, "");
		scope (exit) launchLease.release();
		auto launch = launchLease.launch;

		if (configuredHome !is null)
			assert(launch.sandbox.env["HOME"] == alternateHome);
		if (expectedSkills !is null)
			assert(launch.sandbox.paths.exact(expectedSkills).get.requirement.get.access == PathAccess.ro);
		assert(launch.sandbox.paths.exact(absentSkills).isNull);
	}
	foreach (configuredHome; [alternateHome, "{{ env.HOME }}/child-home", "~/child-home"])
		check(configuredHome, alternateSkills, hostSkills);
	check(null, hostSkills, alternateSkills);
	rmdir(alternateSkills);
	check(alternateHome, null, alternateSkills);
}

@("Pi MCP bridge distinguishes late cancelled replies from unknown responses")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.testing : externalTestsEnabled, hangTimeout, TestDir;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.process : execute;

	if (!externalTestsEnabled("Pi extension MCP bridge"))
		return;
	auto node = resolveExecutablePath("node", null);
	assert(node.length, "node is required by the Pi bridge test");
	auto scratch = TestDir("pi-bridge");
	auto probe = buildPath(scratch.path, "bridge-probe.mjs");
	auto peer = buildPath(scratch.path, "peer.mjs");
	auto extension = buildPath(scratch.path, "extension.mjs");
	auto log = buildPath(scratch.path, "peer.ndjson");
	enum script = import("pi/bridge-probe.mjs");
	write(probe, script);
	write(peer, "#!" ~ node ~ "\n" ~ script);
	setAttributes(peer, octal!700);

	static struct BridgeConfig
	{
		string cydo;
		string[string] env;
		string[] tools;
		string correction;
	}
	auto config = BridgeConfig(peer, ["PROBE_LOG": log],
		["late", "honoured", "ok", "bogus", "twice", "broken"], "cydo-correct-test");
	write(extension, "const config = " ~ toJson(config) ~ ";\n" ~ import("cydo-extension.mjs"));
	auto result = execute([node, probe, extension, log, hangTimeout.total!"msecs".to!string]);
	assert(result.status == 0, result.output);
	static struct Result { string[] cases; }
	assert(jsonParse!Result(result.output.strip).cases == ["B1", "B2", "B3", "B4", "B5", "B6", "B7"]);
}

@("Pi history resolves every underscore-delimited ID suffix")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : write;

	auto scratch = TestDir("pi-history");
	auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
	auto project = scratch.sub(buildPath("sessions", "project"));
	auto journal = buildPath(project, "ts_a_b.jsonl");
	write(journal, "");
	auto agent = new PiAgent;
	auto index = agent.historyLocatorIndex;
	index.install(profile.root, index.scan(profile.root));

	assert(agent.historyPath("a_b", profile) == journal);
	assert(agent.historyPath("b", profile) == journal);
}

@("Pi history rejects duplicate IDs while still resolving unique IDs")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.exception : collectException;
	import std.file : write;

	auto scratch = TestDir("pi-history");
	auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
	auto first = scratch.sub(buildPath("sessions", "first"));
	auto second = scratch.sub(buildPath("sessions", "second"));
	write(buildPath(first, "one_duplicate.jsonl"), "");
	write(buildPath(second, "two_duplicate.jsonl"), "");
	auto unique = buildPath(second, "two_unique.jsonl");
	write(unique, "");
	auto agent = new PiAgent;
	auto index = agent.historyLocatorIndex;
	index.install(profile.root, index.scan(profile.root));

	auto error = collectException(agent.historyPath("duplicate", profile));
	assert(error !is null && error.msg == "Duplicate Pi history path for duplicate");
	assert(agent.historyPath("unique", profile) == unique);
}

@("Pi history finds journals created after preparation through registration")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : write;

	auto scratch = TestDir("pi-history");
	auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
	auto agent = new PiAgent;
	auto index = agent.historyLocatorIndex;
	index.install(profile.root, index.scan(profile.root));
	assert(agent.historyPath("late", profile) is null);

	auto project = scratch.sub(buildPath("sessions", "project"));
	auto journal = buildPath(project, "ts_late.jsonl");
	write(journal, "");
	assert(agent.historyPath("late", profile) is null);
	agent.registerHistoryPath("late", journal, profile);
	assert(agent.historyPath("late", profile) == journal);
}

@("Pi history scan skips an unreadable session directory")
unittest
{
	import core.sys.posix.unistd : geteuid;
	import cydo.foundation.testing : TestDir;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : getAttributes, setAttributes, write;

	auto scratch = TestDir("pi-index-unreadable");
	auto readable = scratch.sub("sessions/readable");
	auto blocked = scratch.sub("sessions/blocked");
	auto path = buildPath(readable, "time_readable.jsonl");
	write(path, "");
	write(buildPath(blocked, "time_blocked.jsonl"), "");
	auto permissions = getAttributes(blocked);
	setAttributes(blocked, octal!000);
	scope (exit) setAttributes(blocked, permissions);

	auto error = collectException!FileException(dirEntries(blocked, SpanMode.shallow));
	if (error is null)
	{
		assert(geteuid() == 0, "Expected the session directory to deny enumeration");
		import std.stdio : writeln;
		writeln("Pi unreadable-directory test skipped because root can enumerate mode-000 directories");
		return;
	}

	auto agent = new PiAgent;
	auto profile = NativeHistoryProfile(AgentDriver.pi, scratch.path);
	auto index = agent.historyLocatorIndex;
	index.install(profile.root, index.scan(profile.root));
	assert(agent.historyPath("readable", profile) == path);
	assert(agent.historyPath("blocked", profile) is null);
}
