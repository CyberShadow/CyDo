module cydo.agent.drivers.claude;

import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;

import cydo.foundation.platform.process : EnvironmentEntry;
import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;
import cydo.foundation.owned_string_set : OwnedStringSet;

import core.time : seconds;

import std.traits : FieldNameTuple;
import std.algorithm : startsWith;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : dirName, expandTilde;
import std.logger : errorf, tracef, warningf;
import std.math : isNaN;
import std.typecons : Nullable;

import cydo.foundation.platform.fs : realPath;
import cydo.foundation.json : JSONExtras, JSONFragment, JSONName, JSONOptional, JSONPartial, JSONRequired,
	OwnedJSONFragment, isOwnedJson, jsonParse, ownJson, toJson;
import ae.utils.promise : Promise, PromiseValue, reject, resolve;
import ae.utils.time.types : AbsTime;

import cydo.agent.drivers.claude_history_user : ClaudeHistoryError, ClaudeHistoryUser, claudeHistoryError;
import cydo.agent.drivers.claude_branches : ClaudeRewindMarker;
import cydo.agent.contract : ActionState, ActionSupport, ResourceDiscovery, ResourceRunState, TaskResource;
import cydo.agent.contract : HistoryAccess, ShutdownToolResultRepair;
import cydo.agent.contract : Agent, HistoryTarget, HistoryReplay, DiscoveredSession, InterruptedToolCallRepair, PersistedHistoryBoundary, PersistedHistoryBoundaryKind, FileRewind, RewindResult, SessionConfig, SessionMeta, ResourceLiveState, wholeSessionCapabilities;
import cydo.agent.elicitation : checkedElicitationUrl, ElicitationUnsupported, mcpElicitResult, parseMcpForm;
import cydo.protocol;
import cydo.domain.usage.claude_usage : ClaudePushWindows, parseClaudeUsageReport, toPlanUsageReport;
import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation, TokenUsageProducer, TokenUsageSink, tokenCountForDisplay;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageSource, PlanUsageSourceClosed;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	ToolCallDecision, ToolCallRuling;
import cydo.agent.process : AgentProcess, ExecFailure, FramingMode, ProcessEnding, SpawnInvocation, TaskSpawnOptions;
import cydo.agent.session : AgentDialog, AgentDialogOutcome, AgentDialogSession, ImageInputCapability, ResourceSessionCallbacks, AgentSession, McpStatusSession, McpStatusReply, EndingCause, SessionEnding, StartupEndingHold, EndMode, AgentSubmissionReceipt, BackgroundWork, MessageSource, ModelChange,
	PermissionPromptSession, SubmissionHistoryCancelled, ToolPermissionRequest, betweenTurnsRejection, InputState, LiveSwitchStateObserver, LiveSwitchSession, NativeModelRefusal, OpenedModelReport;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportRequirement, NativeProfileSupportScope, ProcessLaunch, ResolvedSandbox;
version (unittest) import cydo.runtime.launch.types : LaunchIsolation, testLaunch, testLaunchVariant;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath,
	effectiveEnvValue, executableMountPaths, resolveExecutablePath;
import cydo.foundation.text.ecmascript : trimEcmaScript;
import cydo.foundation.text.title : truncateTitle;

package(cydo) string normalizeClaudeEffort(string effort)
{
	import std.uni : toLower;

	auto spelling = effort.trimEcmaScript().toLower();
	// Claude 2.1.348 reports these levels in get_settings.applied.effort.
	switch (spelling)
	{
		case "med": return "medium";
		case "ultracode": return "xhigh";
		default: return spelling;
	}
}

version (unittest)
{
	private enum claudeTestCatalog = `{"models":[{"value":"default","resolvedModel":"claude-opus-5-5"}]}`;
	private enum claudeTestInitialize = `"subtype":"success","response":` ~ claudeTestCatalog;
}

/// Agent descriptor for Claude Code CLI.
@JSONPartial private struct ClaudeSubagentMetadata
{
	@JSONOptional string parentAgentId;
	@JSONOptional string description;
	string agentType;
	string toolUseId;
	@JSONOptional bool finished;

	void identify(ref ResourceDiscovery discovery) const
	{
		enforce(toolUseId.length > 0, "Claude subagent metadata requires a launch tool-use ID");
		discovery.parentId = parentAgentId;
		discovery.title = description.length ? description : agentType;
		discovery.toolUseId = toolUseId;
	}
}

class ClaudeCodeAgent : ShutdownToolResultRepair, TokenUsageProducer
{
	package(cydo) TokenUsageSink tokenUsageSink_;

	void onTokenUsage(TokenUsageSink sink)
	{
		tokenUsageSink_ = sink;
	}

	private HistoryLocatorIndex locator;
	this() { locator = new HistoryLocatorIndex(&scanHistory); }
	@property HistoryLocatorIndex historyLocatorIndex() { return locator; }

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		foreach (path; executableMountPaths(resolveExecutablePath(executableName(env), env)))
			paths.requireReadVisible(path,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "claude",
					"Claude executable"));

		version (Posix) if ("PATH" !in env)
		{
			auto hostPath = effectiveEnvValue(env, "PATH", "");
			if (hostPath.length > 0)
				env["PATH"] = hostPath;
		}

		driverEnv = [
			// Create file-history snapshots in SDK/headless mode.
			EnvironmentEntry("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING", "1"),
			// Report known startup failures as stream-json results.
			EnvironmentEntry("CLAUDE_CODE_STARTUP_FAILURE_RESULTS", "1"),
			// Task interop can intentionally block while a sub-task works.
			// The generated MCP config separately raises the wall-clock timeout.
			EnvironmentEntry("CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", "0"),
		];
	}
	@property string gitName() { return "Claude Code"; }
	@property string gitEmail() { return "noreply@anthropic.com"; }
	override @property AgentDriver driver() { return AgentDriver.claude; }
	override string imageInputRefusal(TaskResourceKind kind) pure { return null; }
	override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.claude_subagent)
			return ActionSupport(manage: ActionState.available, interrupt: !state.ownerAlive ? ActionState.ownerStopped
				: state.ownerInputClosed ? ActionState.routeInputClosed
				: state.resourceRunning ? ActionState.available : ActionState.notRunning);
		if (kind == TaskResourceKind.claude_pre_undo)
			return ActionSupport(manage: ActionState.available, fork: ActionState.available);
		assert(kind == TaskResourceKind.whole_session);
		auto caps = wholeSessionCapabilities;
		caps.edit_message = ActionState.available;
		caps.edit_raw_event = ActionState.available;
		caps.unsend = ActionState.available;
		caps.file_revert = ActionState.available;
		caps.mcp_status = caps.mcp_reconnect = caps.mcp_toggle =
			state.ownerAlive ? ActionState.available : ActionState.ownerStopped;
		caps.send_now = !state.ownerAlive ? ActionState.ownerStopped
			: state.sendNowUnavailable ? ActionState.unsupported : ActionState.available;
		return caps;
	}
	override @property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(
			AgentDriver.claude,
			"CLAUDE_CONFIG_DIR",
			".claude",
			[
				NativeProfileSupportRequirement(".claude.json", PathAccess.rw,
					"Claude state file", NativeProfileSupportScope.defaultProfileOnly),
				NativeProfileSupportRequirement(".local/share/claude", PathAccess.ro,
					"Claude data directory"),
			],
		);
	}
	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return null;
	}

	string executableName(const string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_CLAUDE_BIN", "claude");
	}

	private ModelSpec[string] modelAliasOverrides;
	private string lastMcpConfigPath_;
	@property string lastMcpConfigPath() { return lastMcpConfigPath_; }

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		import std.file : remove;

		auto mcpConfig = generateMcpConfig(tid, launch.nativeHistoryProfile,
			config.toolPlaceholders, config.includeTools,
			config.mcpSocketPath);
		scope (failure) remove(mcpConfig);
		auto claudeBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);
		auto profile = launch.nativeHistoryProfile;
		auto session = new ClaudeCodeSession(claudeBin, resumeSessionId, launch,
			mcpConfig, config,
			(string sessionId, string cwd) {
				registerLiveHistoryPath(sessionId, cwd, profile);
			}, launch.sandbox.agentScope.isNull
				? null : launch.sandbox.agentScope.get.host.slice, tokenUsageSink_);
		lastMcpConfigPath_ = mcpConfig;
		return session;
	}

	string extractResultText(string line)
	{
		import cydo.foundation.json : JSONPartial;

		@JSONPartial static struct ResultProbe { string type; string result; }
		auto probe = translatedEventAs!ResultProbe(line);
		return probe.type == "turn/result" || probe.type == "result" ? probe.result : "";
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == driver,
			"Claude history profile driver does not match Claude");
		return enumerateHistory(profile.root);
	}

	private static HistoryIndex scanHistory(string root)
	{
		HistoryIndex snapshot;
		foreach (ref session; enumerateHistory(root))
			snapshot.paths[session.sessionId] = session.exactHistoryPath;
		return snapshot;
	}

	private static DiscoveredSession[] enumerateHistory(string root)
	{
		import cydo.foundation.platform.fs : exists = pathExists, isDir = pathIsDirectory;
		import std.file : DirEntry, dirEntries, SpanMode;
		import std.path : baseName, buildPath;

		auto projects = buildPath(root, "projects");
		if (!exists(projects) || !isDir(projects))
			return [];

		DiscoveredSession[] result;
		size_t[string] sessionIndices;
		foreach (DirEntry projEntry; dirEntries(projects, SpanMode.shallow))
		{
			try
			{
				version (Windows)
				{
					import cydo.foundation.platform.fs : attributesAreDirectory;
					import cydo.foundation.platform.path : existingPathAttributes;

					if (!attributesAreDirectory(existingPathAttributes(projEntry.name)))
						continue;
				}
				else if (!projEntry.isDir)
					continue;
				foreach (DirEntry fileEntry; dirEntries(projEntry.name, "*.jsonl", SpanMode.shallow))
				{
					auto sessionId = baseName(fileEntry.name, ".jsonl");
					DiscoveredSession ds;
					ds.sessionId = sessionId;
					ds.mtime = fileEntry.timeLastModified.stdTime;
					ds.exactHistoryPath = fileEntry.name;
					if (auto index = sessionId in sessionIndices)
					{
						if (ds.mtime > result[*index].mtime)
							result[*index] = ds;
					}
					else
					{
						sessionIndices[sessionId] = result.length;
						result ~= ds;
					}
				}
			}
			catch (Exception e)
			{ tracef("enumerateAllSessions: error scanning %s: %s", projEntry.name, e.msg); }
		}
		return result;
	}

	string[string] readSessionNames(const ref NativeHistoryProfile profile)
	{
		// readSessionMeta resolves native titles.
		return null;
	}

	SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		import std.stdio : File, KeepTerminator;
		import cydo.foundation.platform.reverse_lines : foreachLineReverse;
		import cydo.foundation.text.jsonl : completeJsonlPrefix;
		if (session.exactHistoryPath.length == 0)
			return SessionMeta.init;

		@JSONPartial static struct UserRow
		{
			string type;
			@JSONOptional JSONFragment cwd;
			@JSONOptional string customTitle;
			@JSONOptional string aiTitle;
			@JSONPartial static struct Message { @JSONOptional JSONFragment content; }
			@JSONOptional Message message;
		}
		@JSONPartial static struct Block { string type, text; }

		SessionMeta meta;
		string headCustomTitle, headAiTitle;
		try
		{
			int lineCount = 0;
			auto f = File(session.exactHistoryPath, "r");
			foreach (record; f.byLine(KeepTerminator.yes))
			{
				auto line = completeJsonlPrefix(record);
				if (!line.length)
					break;
				if (lineCount++ > 50)
					break;
				UserRow probe;
				string text;
				try
				{
					probe = jsonParse!UserRow(line);
					if (probe.type == "custom-title")
						headCustomTitle = probe.customTitle;
					else if (probe.type == "ai-title")
						headAiTitle = probe.aiTitle;
					if (meta.hasMessages || (probe.type != "user" && probe.type != "message/user"))
						continue;
					auto content = probe.message.content.json;
					if (content is null)
						continue;
					if (content[0] == '[')
					{
						foreach (ref block; jsonParse!(Block[])(content))
							if (block.type == "text")
								text ~= block.text;
					}
					else
						text = jsonParse!string(content);
				}
				catch (Exception e)
				{
					tracef("readSessionMeta: row parse error: %s", e.msg);
					continue;
				}
				if (text.length == 0)
					continue;

				auto cwd = probe.cwd.json is null ? null : jsonParse!string(probe.cwd.json);
				enforce(cwd.length > 0, "Missing cwd in Claude session " ~ session.sessionId);
				meta.title = truncateTitle(text, 80);
				meta.projectPath = cwd;
				meta.hasMessages = true;
			}
			if (!meta.hasMessages)
				return meta;

			// Match Claude's LITE_READ_BUF_SIZE for the tail window.
			enum ClaudeTitleTailBytes = 64 << 10;
			string tailCustomTitle, tailAiTitle;
			foreachLineReverse(session.exactHistoryPath, delegate bool(string line) {
				UserRow probe;
				try
					probe = jsonParse!UserRow(line);
				catch (Exception e)
				{
					tracef("readSessionMeta: row parse error: %s", e.msg);
					return true;
				}
				if (probe.type == "custom-title" && probe.customTitle.length)
				{
					tailCustomTitle = probe.customTitle;
					return false;
				}
				if (probe.type == "ai-title" && !tailAiTitle.length)
					tailAiTitle = probe.aiTitle;
				return true;
			}, maxBytes: ClaudeTitleTailBytes);

			foreach (title; [tailCustomTitle, headCustomTitle, tailAiTitle, headAiTitle])
			{
				if (!title.length)
					continue;
				meta.title = truncateTitle(title, 80);
				break;
			}
		}
		catch (Exception e)
		{ tracef("readSessionMeta(%s): error: %s", session.sessionId, e.msg); }
		return meta;
	}

	// Claude does not classify CyDo framing.
	void setSystemKeyword(string keyword) {}

	void setModelAliases(ModelSpec[string] aliases)
	{
		modelAliasOverrides = aliases;
	}

	private static string defaultModelForClass(string modelClass)
	{
		switch (modelClass)
		{
			case "small":  return "haiku";
			case "medium": return "sonnet";
			case "large":  return "opus";
			default:       return modelClass; // open-ended labels pass through
		}
	}

	ModelSpec resolveModelSpec(string modelClass)
	{
		ModelSpec spec;
		if (auto p = modelClass in modelAliasOverrides)
			spec = *p;
		if (spec.model.length == 0)
			spec.model = defaultModelForClass(modelClass);
		return spec;
	}

	unittest
	{
		auto agent = new ClaudeCodeAgent();

		// 14. with no overrides, hardcoded defaults and empty effort
		assert(agent.resolveModelSpec("small") == ModelSpec(ModelSpecFields("haiku")));
		assert(agent.resolveModelSpec("medium") == ModelSpec(ModelSpecFields("sonnet")));
		assert(agent.resolveModelSpec("large") == ModelSpec(ModelSpecFields("opus")));

		// 15. an override replaces the default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("custom-model"))]);
		assert(agent.resolveModelSpec("large").model == "custom-model");

		// 16. an effort-only override keeps the driver's default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("", "high"))]);
		auto effortOnly = agent.resolveModelSpec("large");
		assert(effortOnly.model == "opus");
		assert(effortOnly.effort == "high");

		// 17. an unknown class passes through, and can still be overridden
		agent.setModelAliases(null);
		auto passthrough = agent.resolveModelSpec("best");
		assert(passthrough.model == "best");
		assert(passthrough.effort == "");
		agent.setModelAliases(["best": ModelSpec(ModelSpecFields("opus", "max"))]);
		auto customClass = agent.resolveModelSpec("best");
		assert(customClass.model == "opus");
		assert(customClass.effort == "max");

		// 18. the empty-class edge stays inert
		agent.setModelAliases(null);
		assert(agent.resolveModelSpec("").model == "");
	}

	string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init)
	{
		if (target.kind == TaskResourceKind.claude_subagent)
		{
			import std.algorithm : all;
			import std.path : buildPath, stripExtension;
			enforce(target.id.length > 0 && target.id.all!(c => c >= '0' && c <= '9' || c >= 'a' && c <= 'f'),
				"Invalid Claude subagent ID");
			auto ownerPath = historyPath(sessionId, profile);
			return ownerPath.length ? buildPath(ownerPath.stripExtension, "subagents", "agent-" ~ target.id ~ ".jsonl") : null;
		}
		assert(target.isSession || target.kind == TaskResourceKind.claude_pre_undo);
		enforce(profile.driver == driver,
			"Claude history profile driver does not match Claude");
		enforce(sessionId.length > 0,
			"Claude history path requires a session ID");
		return locator.lookup(profile.root, sessionId);
	}

	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile)
	{
		import std.algorithm.searching : startsWith;
		import std.path : buildPath, isAbsolute;
		enforce(profile.driver == driver,
			"Claude history profile driver does not match Claude");
		enforce(sessionId.length > 0,
			"Claude history registration requires a session ID");
		auto projectsDir = buildPath(profile.root, "projects");
		enforce(path.length > 0 && isAbsolute(path)
			&& path.startsWith(projectsDir ~ "/"),
			"Claude history path is not inside the supplied profile projects directory");
		locator.register(profile.root, sessionId, path);
	}

	/// Bind a live session to its history file. Claude appends to the copy
	/// in its CWD's project directory if present, or to the sole copy elsewhere.
	/// Claude never copies a transcript. Only a new session needs a location
	/// derived from its reported CWD; a second copy conflicts with a known path.
	package(cydo) void registerLiveHistoryPath(string sessionId, string cwd,
		const ref NativeHistoryProfile profile)
	{
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.logger : tracef;
		import std.path : buildPath;
		enforce(cwd.length > 0,
			"Claude session initialization did not provide a CWD");
		auto derived = buildPath(profile.root, "projects", mangleProjectPath(cwd),
			sessionId ~ ".jsonl");
		enforce(profile.driver == driver,
			"Claude history profile driver does not match Claude");
		enforce(sessionId.length > 0, "Claude history path requires a session ID");
		auto known = locator.lookupForRegistration(profile.root, sessionId);
		enforce(!known.length || known == derived || !exists(derived),
			"Claude session " ~ sessionId ~ " has a second transcript at " ~ derived
			~ ", which Claude appends to instead of " ~ known);
		if (known.length && known != derived)
			tracef("Claude session %s reported CWD %s; keeping its history at %s "
				~ "rather than the CWD-derived %s", sessionId, cwd, known, derived);
		locator.assign(profile.root, sessionId, known.length ? known : derived);
	}

	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile)
	{
		import std.path : buildPath, dirName, isAbsolute;
		enforce(sourceHistoryPath.length > 0 && isAbsolute(sourceHistoryPath),
			"Claude history forks require an absolute source history path");
		auto destination = buildPath(dirName(sourceHistoryPath),
			sessionId ~ ".jsonl");
		registerHistoryPath(sessionId, destination, profile);
		return destination;
	}

	// historyPath locates sessions by ID: the file may sit in a project
	// directory whose name CyDo cannot derive, because Claude mangles the
	// CLI's own observed CWD. The scan snapshot is taken once and misses
	// settle; paths learned afterwards arrive via registerHistoryPath.
	unittest
	{
		import std.algorithm : count, find;
		import std.datetime.systime : SysTime;
		import std.exception : assertThrown;
		import std.file : exists, mkdirRecurse, rmdirRecurse, setTimes, write;
		import std.path : buildPath;

		auto scratch = TestDir("cl");
		auto root = scratch.path;
		auto logicalDir = buildPath(root, "projects", "-home-user-proj");
		auto sandboxDir = buildPath(root, "projects", "-mnt-scratch-home-user-proj");
		mkdirRecurse(logicalDir);
		mkdirRecurse(sandboxDir);
		enum idA = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
		enum idB = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
		enum idC = "cccccccc-cccc-cccc-cccc-cccccccccccc";
		enum idD = "dddddddd-dddd-dddd-dddd-dddddddddddd";
		auto pathA = buildPath(sandboxDir, idA ~ ".jsonl");
		write(pathA, "");
		auto dupOld = buildPath(logicalDir, idD ~ ".jsonl");
		auto dupNew = buildPath(sandboxDir, idD ~ ".jsonl");
		write(dupOld, "");
		write(dupNew, "");
		auto older = SysTime.fromUnixTime(1_000_000);
		auto newer = SysTime.fromUnixTime(2_000_000);
		setTimes(dupOld, older, older);
		setTimes(dupNew, newer, newer);

		auto agent = new ClaudeCodeAgent();
		auto profile = NativeHistoryProfile(AgentDriver.claude, root);

		agent.locator.install(root, agent.locator.scan(root));
		auto sessions = agent.enumerateAllSessions(profile);
		assert(sessions.count!(session => session.sessionId == idD) == 1);
		auto duplicate = sessions.find!(session => session.sessionId == idD)[0];
		assert(duplicate.exactHistoryPath == dupNew);
		assert(duplicate.mtime == newer.stdTime);
		assert(sessions.count!(session => session.sessionId == idA
			&& session.exactHistoryPath == pathA) == 1);

		// 19. the session is found by ID in whichever project directory
		// holds it, and a duplicated ID resolves to the newest file
		assert(agent.historyPath(idA, profile) == pathA);
		assert(agent.historyPath(idD, profile) == dupNew);

		// 20. the snapshot is authoritative: a file written after the scan
		// stays unknown rather than triggering a rescan
		auto pathB = buildPath(logicalDir, idB ~ ".jsonl");
		write(pathB, "");
		assert(agent.historyPath(idB, profile) is null);

		// 21. registration resolves it without a rescan, and re-registering
		// must agree with the recorded location
		agent.registerHistoryPath(idB, pathB, profile);
		assert(agent.historyPath(idB, profile) == pathB);
		agent.registerHistoryPath(idB, pathB, profile);
		assertThrown(agent.registerHistoryPath(idB, pathA, profile));

		// 22. a fork destination lands beside its source and is registered
		auto destination = agent.createHistoryForkDestination(idC, pathA, profile);
		assert(destination == buildPath(sandboxDir, idC ~ ".jsonl"));
		assert(agent.historyPath(idC, profile) == destination);
	}

	// A live session's init CWD locates a new session's transcript, but not
	// an existing one's: Claude keeps appending to the file it already has
	// and leaves the CWD-derived project directory empty, whether the CWD
	// moved under the running process or the session resumed elsewhere.
	unittest
	{
		import std.datetime.systime : SysTime;
		import std.exception : assertThrown;
		import std.file : exists, mkdirRecurse, rmdirRecurse, setTimes, write;
		import std.path : buildPath;

		auto scratch = TestDir("cl");
		auto root = scratch.path;
		enum created = "/home/user/proj";
		enum resumed = "/home/user/proj-moved";
		auto createdDir = buildPath(root, "projects", "-home-user-proj");
		auto resumedDir = buildPath(root, "projects", "-home-user-proj-moved");
		mkdirRecurse(createdDir);
		mkdirRecurse(resumedDir);  // Claude materializes it, empty
		enum idA = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
		enum idB = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";

		auto agent = new ClaudeCodeAgent();
		auto profile = NativeHistoryProfile(AgentDriver.claude, root);
		agent.locator.install(root, agent.locator.scan(root));
		auto createdPath = buildPath(createdDir, idA ~ ".jsonl");

		// 23. a session Claude is creating has no transcript yet, so the
		// CWD-derived location is all there is to go on
		agent.registerLiveHistoryPath(idA, created, profile);
		assert(agent.historyPath(idA, profile) == createdPath);

		// 24. a later init naming a different CWD — the session moved, or it
		// resumed elsewhere — keeps the transcript Claude is actually
		// writing, rather than the empty directory that CWD names
		write(createdPath, "");
		agent.registerLiveHistoryPath(idA, resumed, profile);
		assert(agent.historyPath(idA, profile) == createdPath);

		// 25. repeating that init is stable, and never throws the way a plain
		// re-registration of a conflicting path does
		agent.registerLiveHistoryPath(idA, resumed, profile);
		assert(agent.historyPath(idA, profile) == createdPath);

		// 26. Claude would append to the CWD-local duplicate regardless
		// of mtime, so reject it and leave the known path registered.
		auto stale = buildPath(createdDir, idB ~ ".jsonl");
		auto fresh = buildPath(resumedDir, idB ~ ".jsonl");
		write(stale, "");
		write(fresh, "");
		auto older = SysTime.fromUnixTime(1_000_000);
		auto newer = SysTime.fromUnixTime(2_000_000);
		setTimes(stale, older, older);
		setTimes(fresh, newer, newer);
		agent.registerHistoryPath(idB, stale, profile);
		assertThrown(agent.registerLiveHistoryPath(idB, resumed, profile));
		assert(agent.historyPath(idB, profile) == stale);
		setTimes(fresh, older, older);
		setTimes(stale, newer, newer);
		assertThrown(agent.registerLiveHistoryPath(idB, resumed, profile));
		assert(agent.historyPath(idB, profile) == stale);

		// 27. after restart, the profile scan supplies the same known path.
		auto restarted = new ClaudeCodeAgent();
		restarted.locator.install(root, restarted.locator.scan(root));
		assert(restarted.historyPath(idA, profile) == createdPath);
		restarted.registerLiveHistoryPath(idA, resumed, profile);
		assert(restarted.historyPath(idA, profile) == createdPath);
	}

	@("Claude live init registers a transcript after a failed history scan")
	unittest
	{
		import std.path : buildPath;

		auto scratch = TestDir("claude-live-index-failure");
		auto agent = new ClaudeCodeAgent;
		auto root = scratch.path;
		auto profile = NativeHistoryProfile(AgentDriver.claude, root);
		agent.locator.install(root, HistoryIndex(failure: "history directory is unreadable"));
		agent.registerLiveHistoryPath("new-session", "/checkout", profile);
		assert(agent.historyPath("new-session", profile)
			== buildPath(root, "projects", "-checkout", "new-session.jsonl"));
	}

	@("Claude history metadata errors leave sibling projects searchable")
	unittest
	{
		import std.file : symlink, write;
		import std.path : buildPath;

		auto scratch = TestDir("claude-history-project-error");
		auto broken = scratch.sub("projects/broken");
		symlink(buildPath(broken, "missing"), buildPath(broken, "unreadable.jsonl"));
		auto readable = scratch.sub("projects/readable");
		auto path = buildPath(readable, "session.jsonl");
		write(path, "");
		auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
		auto agent = new ClaudeCodeAgent;
		agent.locator.install(profile.root, agent.locator.scan(profile.root));
		assert(agent.historyPath("session", profile) == path);
		assert(agent.historyPath("unreadable", profile) is null);
	}

	/// Rule E (task 42281, revised in task 67412 plan v2): prompts,
	/// terminal rows and a different root assistant ID end an open API
	/// message. Queue rows end indexed persisted messages and live messages.
	/// Legacy CLIs wrote unindexed blocks as they finished, so queue rows
	/// can occur between members of the same message.
	package(cydo) enum HistoryRowKind { inside, assistant, prompt, enqueue, queue, end, detachedSidechain, attachment }


	// Fragment fields borrow from the transcript row being classified.
	package(cydo) struct HistoryRow
	{
		// Keep wire fields as fragments so an invalid field cannot hide the row type.
		@JSONPartial static struct Wire
		{
			@JSONOptional JSONFragment type, uuid, timestamp, attachment, parentUuid, rendered;
			@JSONOptional JSONFragment subtype, operation, message, parent_tool_use_id, reason, commandUuid;
			@JSONOptional JSONFragment content, mergedSendUuids, origin, retractedMessageUuids;
			@JSONOptional @JSONName("version") JSONFragment version_;
			@JSONOptional JSONFragment isSidechain, isMeta, is_meta, isCompactSummary, isApiErrorMessage, is_api_error_message;
			@JSONOptional JSONFragment apiBlockIndex, joinedApiReply, rewound, requestId;
		}

		@JSONPartial static struct Message
		{
			@JSONOptional JSONFragment id;
			@JSONOptional JSONFragment content;
		}


		static struct QueueFields
		{
			Nullable!bool legacyVersion;
			string operation, reason, commandUuid, content;
			bool omittedContent;
			string[] mergeMembers;
		}
		QueueFields queue;
		HistoryRowKind kind;
		bool isForkable() const
		{
			return kind == HistoryRowKind.prompt || kind == HistoryRowKind.assistant;
		}

		string type;
		string subtype;
		string uuid;
		JSONFragment timestamp;
		JSONFragment attachment, rendered;
		JSONFragment parentUuid;
		string structuralError, structuralErrorField, structuralErrorKind;
		bool invalidJson;
		Message message;
		string messageId;
		string[] retractedMessageUuids;
		Nullable!string originKind;
		ClaudeHistoryUser user;
		ClaudeHistoryUser.Item[] items;
		ClaudeHistoryUser.BlockHeader[] userBlocks;
		size_t toolResultCount;
		bool promptContent;
		string displayDecodeError;
		bool boundaryDecoded;
		bool userDecoded;
		int apiBlockIndex = -1;
		bool joinedApiReply;
		string parent_tool_use_id;
		bool isSidechain;
		bool isMeta;
		Nullable!bool compactSummary;
		Wire wire;
		string classificationError, classificationErrorField;

		private static bool isStringOrAbsent(JSONFragment value)
		{
			auto json = value.json;
			return json.length == 0 || json[0] == 'n' || json[0] == '"';
		}

		Nullable!string timestampText() const
		{
			import std.exception : enforce;

			enforce(isStringOrAbsent(timestamp), "Claude history timestamp must be a string");
			return timestamp.json.length && timestamp.json[0] != 'n'
				? Nullable!string(jsonParse!string(timestamp.json)) : Nullable!string.init;
		}
	}

	private static bool endsHistoryMessage(HistoryRowKind kind)
	{
		return kind == HistoryRowKind.prompt || kind == HistoryRowKind.end;
	}

	package(cydo) static bool isHistoryQueueRow(HistoryRowKind kind)
	{
		return kind == HistoryRowKind.enqueue || kind == HistoryRowKind.queue;
	}

	package(cydo) static string transcriptUuid(JSONFragment field)
	{
		return field.json.length && field.json[0] == '"' ? jsonParse!string(field.json) : null;
	}

	/// Extract the raw ISO-8601 timestamp text from a user/assistant history row.
	/// Unlike the strict `workRecordTime` used by `recoverLastActive`, rows with
	/// absent or non-string timestamps return null (matching replay, which turns
	/// non-string timestamps into per-row diagnostics and allows untimestamped rows).
	package(cydo) static Nullable!string workTimestampText(const ref HistoryRow row)
	{
		if (row.structuralError.length || (row.type != "user" && row.type != "assistant"))
			return Nullable!string.init;
		return row.timestamp.json.length && row.timestamp.json[0] == '"'
			? Nullable!string(jsonParse!string(row.timestamp.json)) : Nullable!string.init;
	}

	/// Parse the work timestamp of a user/assistant history row using replay
	/// strictness: absent or non-string timestamps yield null, while malformed
	/// ISO-8601 strings throw.
	package(cydo) static Nullable!AbsTime workTimestamp(const ref HistoryRow row)
	{
		import cydo.protocol : parseIso8601Timestamp;

		auto text = workTimestampText(row);
		return text.isNull ? Nullable!AbsTime.init : Nullable!AbsTime(parseIso8601Timestamp(text.get));
	}

	/// Return `[first, last]` StdTime of timestamped user/assistant rows in a
	/// Claude transcript, or `[0, 0]` if absent (ENOENT) or containing no such rows.
	/// Propagates all other I/O errors. Ignores a trailing partial line without a
	/// newline terminator.
	package(cydo) static long[2] transcriptWorkSpan(string path)
	{
		import core.stdc.errno : ENOENT;
		import std.exception : ErrnoException;
		import std.stdio : File, KeepTerminator;
		import cydo.agent.drivers.claude_branches : ClaudeRewindRow;
		import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;
		import cydo.foundation.platform.reverse_lines : foreachLineReverse;

		File file;
		try
			file = File(path, "rb");
		catch (ErrnoException e)
		{
			if (e.errno == ENOENT)
				return [0, 0];
			throw e;
		}

		long first = 0;
		ClaudeRewindRow probe;
		ClaudeHistoryUser.Decoded user;
		foreach (raw; file.byLine(KeepTerminator.yes))
		{
			if (!raw.length || raw[$ - 1] != '\n')
				break;
			auto line = raw[0 .. $ - 1];
			if (line.length && line[$ - 1] == '\r')
				line = line[0 .. $ - 1];
			if (!line.length)
				continue;
			// The copied line backs probe and user beyond the mutable byLine buffer.
			auto row = parseHistoryStructure(line.idup, probe, user);
			auto ts = workTimestamp(row);
			if (!ts.isNull)
			{
				first = ts.get.stdTime;
				break;
			}
		}
		if (first == 0)
			return [0, 0];

		long last = first;
		foreachLineReverse(path, (string line) {
			if (!line.length)
				return true;
			auto row = parseHistoryStructure(line, probe, user);
			auto ts = workTimestamp(row);
			if (!ts.isNull)
			{
				last = ts.get.stdTime;
				return false;
			}
			return true;
		});
		return [first, last];
	}

	import cydo.foundation.text.jsonl : JsonlRowDigest, jsonlRowDigest;

	package(cydo) static Nullable!string persistedUserMessage(string row, const ref HistoryRow probe)
	{
		Nullable!string result;
		foreach (event; translateClaudeHistoryEvent(row, probe, 0))
		{
			auto head = translatedEventHead(event.translated);
			if (head.type != "item/started" || head.item_type != "user_message")
				continue;
			assert(result.isNull, "Claude transcript row translated to multiple user messages");
			result = Nullable!string(event.translated);
		}
		return result;
	}

	// The transcript buffer backing row outlives the classified batch.
	package(cydo) struct ClassifiedRow
	{
		string row;
		HistoryRow probe;
		int line;
		JsonlRowDigest digest;

		this(string row, HistoryRow probe, int line = 0)
		{
			this.row = row;
			this.probe = probe;
			this.line = line;
			this.digest = jsonlRowDigest(row);
		}
	}

	package(cydo) static struct HistoryPromptUuids
	{
		// The verdict stores digests in NO_SCAN memory, and its UUID map
		// stores the digest index and row state as full words.
		private enum RowState : size_t { user, prompt, ambiguous }

		private struct UserRow
		{
			size_t digestIndex;
			RowState state;
		}

		private UserRow[string] users;
		private JsonlRowDigest[] firstPromptDigests;

		bool observe(const ref ClassifiedRow input)
		{
			auto uuid = input.probe.uuid;
			if (input.probe.type != "user" || uuid.length == 0)
				return false;
			auto row = uuid in users;
			if (row is null)
				row = &users.require(uuid.idup);
			if (input.probe.kind != HistoryRowKind.prompt || row.state == RowState.ambiguous)
				return false;
			auto digest = input.digest;
			if (row.state == RowState.user)
			{
				row.digestIndex = firstPromptDigests.length;
				firstPromptDigests ~= digest;
				row.state = RowState.prompt;
			}
			else if (firstPromptDigests[row.digestIndex] != digest)
			{
				row.state = RowState.ambiguous;
				return true;
			}
			return false;
		}

		bool containsUser(string uuid) const { return (uuid in users) !is null; }

		bool contains(string uuid) const
		{
			auto row = uuid in users;
			return row !is null && row.state != RowState.user;
		}

		bool ambiguous(string uuid) const
		{
			auto row = uuid in users;
			return row !is null && row.state == RowState.ambiguous;
		}
	}

	package(cydo) static HistoryPromptUuids historyPromptUuids(string content, void delegate(string) onAmbiguous = null)
	{
		import cydo.foundation.text.jsonl : jsonlRows;

		HistoryPromptUuids verdict;
		foreach (row; content.jsonlRows)
			if (row.length)
			{
				auto input = ClassifiedRow(row, parseHistoryRow(row));
				if (verdict.observe(input) && onAmbiguous !is null)
					onAmbiguous(input.probe.uuid);
			}
		return verdict;
	}

	version (unittest) package(cydo) static size_t historyRowClassifications;

	import cydo.agent.drivers.claude_branches : ClaudeRewindFailure, ClaudeRewindRow;

	static T readHistoryField(T)(JSONFragment field, T fallback = T.init)
	{
		return field.json.length ? jsonParse!T(field.json) : fallback;
	}

	package(cydo) static HistoryRow parseHistoryStructure(string line, out ClaudeRewindRow rewind,
		out ClaudeHistoryUser.Decoded user, bool fromStdout = false)
	{
		import cydo.agent.drivers.claude_history_user : claudeHistoryValueKind;

		HistoryRow row;
		string field = "record";
		try
		{
			row.wire = jsonParse!(HistoryRow.Wire)(line);
			field = "type";
			row.type = readHistoryField!string(row.wire.type);
			field = "rewind";
			if (!fromStdout)
			{
				rewind = jsonParse!ClaudeRewindRow(line);
				row.isSidechain = rewind.isSidechain;
			}
		}
		catch (Exception e)
		{
			row.structuralError = e.msg;
			row.structuralErrorField = field == "rewind" ? "record" : field;
			try jsonParse!JSONFragment(line);
			catch (Exception) row.invalidJson = true;
			if (row.invalidJson)
				row.structuralErrorKind = "invalid JSON: " ~ e.msg;
			else if (field == "type")
				row.structuralErrorKind = "expected string, got " ~ claudeHistoryValueKind(row.wire.type);
			else if (field == "rewind")
			{
				ClaudeRewindFailure failure;
				JSONFragment(line).read(&failure);
				if (failure.field.length)
				{
					row.structuralErrorField = failure.field;
					row.structuralErrorKind = failure.kind;
				}
			}
			return row;
		}

		auto wire = &row.wire;
		field = "message.content";
		try
		{
			if (row.type == "user")
				user = ClaudeHistoryUser.parse(line, wire.message);
			row.uuid = transcriptUuid(wire.uuid);
			row.timestamp = wire.timestamp;
			row.attachment = wire.attachment;
			row.rendered = wire.rendered;
			row.parentUuid = wire.parentUuid;
			field = "subtype";
			row.subtype = readHistoryField!string(wire.subtype);
			field = "retractedMessageUuids";
			if (wire.retractedMessageUuids.json.length)
			{
				if (wire.retractedMessageUuids.json[0] != '[')
					throw new Exception("expected array, got " ~ claudeHistoryValueKind(wire.retractedMessageUuids));
				foreach (uuid; readHistoryField!(JSONFragment[])(wire.retractedMessageUuids))
				{
					if (uuid.json[0] != '"')
						throw new Exception("expected string member, got " ~ claudeHistoryValueKind(uuid));
					row.retractedMessageUuids ~= readHistoryField!string(uuid);
				}
			}
			row.userBlocks = user.blocks;
			row.toolResultCount = user.toolResultCount;
			row.promptContent = user.promptContent;
		}
		catch (Exception e)
		{
			row.structuralErrorField = field;
			row.structuralError = e.msg;
			row.structuralErrorKind = field == "subtype"
				? "expected string, got " ~ claudeHistoryValueKind(wire.subtype) : e.msg;
		}

		if (!fromStdout && !row.structuralError.length)
		{
			import cydo.agent.drivers.claude_history_user : ClaudeHistoryError, claudeMergeMembers,
				claudeQueueString, requireClaudeQueueUuid;
			import cydo.agent.drivers.claude_queue : versionBefore;
			import cydo.agent.queue_operation : isQueueOperationType;

			try
			{
				if (rewind.type == "last-prompt" && rewind.rewound
					&& rewind.leafUuid is ClaudeRewindRow.absent)
					throw new ClaudeHistoryError("missing required field", 0, "leafUuid");

				auto queue = &row.queue;
				auto version_ = claudeQueueString(wire.version_, 0, "version");
				if (version_.length)
					queue.legacyVersion = versionBefore(version_, 2, 1, 250);
				if (isQueueOperationType(row.type))
				{
					queue.operation = claudeQueueString(wire.operation, 0, "operation");
					queue.reason = claudeQueueString(wire.reason, 0, "reason");
					queue.content = claudeQueueString(wire.content, 0, "content");
					queue.omittedContent = !wire.content.json.length;
					queue.commandUuid = claudeQueueString(wire.commandUuid, 0, "commandUuid",
						queue.reason != "absorbed_mid_turn");
					if (queue.reason == "absorbed_mid_turn" && wire.commandUuid.json.length)
						requireClaudeQueueUuid(queue.commandUuid, 0, "commandUuid");
				}
				else if (row.type == "user")
				{
					row.originKind = ClaudeHistoryUser.decodeOriginKind(wire.origin);
					queue.mergeMembers = claudeMergeMembers(wire.mergedSendUuids, 0, row.uuid);
				}
			}
			catch (ClaudeHistoryError error)
			{
				row.structuralError = error.detail;
				row.structuralErrorField = error.field;
				row.structuralErrorKind = error.kind.length ? error.kind ~ ". " ~ error.detail : error.detail;
			}
		}

		return row;
	}

	package(cydo) static void requireHistoryStructure(const ref HistoryRow row, string path, string raw, int line)
	{
		import cydo.agent.drivers.claude_history_user : claudeHistoryError;
		if (row.structuralError.length)
			throw claudeHistoryError(path, raw, line, row.structuralErrorField,
				row.structuralErrorKind.length ? row.structuralErrorKind : row.structuralError);
	}

	package(cydo) static void requireHistoryClassification(const ref HistoryRow row, int line)
	{
		if (row.classificationError.length)
			throw new ClaudeHistoryError("Claude history row has an undecodable classification field",
				line, row.classificationErrorField);
	}

	package(cydo) static HistoryRow parseHistoryRow(string line, bool fromStdout = false,
		bool subagentRoot = false)
	{
		import cydo.agent.queue_operation : isQueueOperationType;

		version (unittest)
			++historyRowClassifications;

		ClaudeRewindRow rewind;
		ClaudeHistoryUser.Decoded user;
		auto row = parseHistoryStructure(line, rewind, user, fromStdout);
		if (row.structuralError.length)
			return row;

		auto wire = &row.wire;
		try row.compactSummary = ClaudeContextChains.strictBool(wire.isCompactSummary, "isCompactSummary");
		catch (Exception) {} // Invalid summary metadata only excludes the row from context ownership.

		string field;
		try
		{
			field = "message";
			row.message = readHistoryField!(HistoryRow.Message)(wire.message);
			field = "parent_tool_use_id";
			row.parent_tool_use_id = readHistoryField!string(wire.parent_tool_use_id);
			if (fromStdout)
			{
				field = "isSidechain";
				row.isSidechain = readHistoryField!bool(wire.isSidechain);
			}
			field = "isMeta";
			row.isMeta = readHistoryField!bool(wire.isMeta);
			if (fromStdout && row.type == "user")
			{
				field = "is_meta";
				auto isMetaSnakeCase = readHistoryField!bool(wire.is_meta);
				row.isMeta = row.isMeta || isMetaSnakeCase;
			}
		}
		catch (Exception e)
		{
			row.classificationError = e.msg;
			row.classificationErrorField = field;
			return row;
		}

		// Replay boundaries and user rendering validate different fields.
		if (row.type == "user")
		{
			row.user = user.user;
			row.items = user.items;
			row.userDecoded = user.userDecoded;
			row.displayDecodeError = user.displayDecodeError;
		}

		try
		{
			field = "operation";
			auto operation = !fromStdout && isQueueOperationType(row.type)
				? row.queue.operation : readHistoryField!string(wire.operation);
			field = "message.id";
			row.messageId = readHistoryField!string(row.message.id);
			field = "apiBlockIndex";
			row.apiBlockIndex = readHistoryField!int(wire.apiBlockIndex, -1);
			field = "joinedApiReply";
			row.joinedApiReply = readHistoryField!bool(wire.joinedApiReply);
			field = "isApiErrorMessage";
			auto isApiErrorMessage = readHistoryField!bool(wire.isApiErrorMessage);
			field = "is_api_error_message";
			auto isApiErrorMessageSnakeCase = readHistoryField!bool(wire.is_api_error_message);
			row.boundaryDecoded = true;
			if (isQueueOperationType(row.type))
				row.kind = operation == "enqueue" ? HistoryRowKind.enqueue : HistoryRowKind.queue;
			// A subagent's own transcript is a sidechain that replays as a root.
			else if (!subagentRoot && row.isSidechain && row.parent_tool_use_id.length == 0)
				row.kind = HistoryRowKind.detachedSidechain;
			else if (row.type == "attachment")
				row.kind = HistoryRowKind.attachment;
			else if (row.parent_tool_use_id.length == 0)
			{
				switch (row.type)
				{
					case "user":
						// The coordinator's prompts to a subagent are meta rows.
						if ((!row.isMeta || (subagentRoot && row.originKind == "coordinator"))
							&& row.promptContent)
							row.kind = HistoryRowKind.prompt;
						break;
					case "assistant":
						row.kind = isApiErrorMessage || isApiErrorMessageSnakeCase
							? HistoryRowKind.end : HistoryRowKind.assistant;
						break;
					case "system":
						if (row.subtype == "compact_boundary" || row.subtype == "model_refusal_fallback")
							row.kind = HistoryRowKind.end;
						break;
					case "result", "exit", "cost-state":
						row.kind = HistoryRowKind.end;
						break;
					default:
						break;
				}
			}
		}
		catch (Exception e)
		{
			row.classificationError = e.msg;
			row.classificationErrorField = field;
		}
		return row;
	}

	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		import cydo.agent.drivers.claude_branches : claudeRewindMarkers;

		return discoverResourcesFromMarkers(owner, claudeRewindMarkers(content));
	}

	package(cydo) ResourceDiscovery[] discoverResourcesFromMarkers(const ref HistoryAccess owner,
		const(ClaudeRewindMarker)[] markers)
	{
		import std.algorithm.sorting : multiSort;
		import std.file : dirEntries, SpanMode;
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.path : baseName, buildPath, stripExtension;

		ResourceDiscovery[] discoveries;
		foreach (marker; markers)
			if (marker.cutUuid.length)
				discoveries ~= ResourceDiscovery(
					TaskResource(TaskResourceKind.claude_pre_undo, marker.cutUuid),
					title: marker.title, runState: ResourceRunState.finished,
					discoverySource: marker.source, historyByteLimit: Nullable!ulong(marker.offset),
					createdAt: marker.firstWorkAt, lastActive: marker.lastWorkAt);

		auto subagents = buildPath(owner.path.stripExtension, "subagents");
		if (!exists(subagents))
			return discoveries;

		ResourceDiscovery[] subagentDiscoveries;
		foreach (entry; dirEntries(subagents, "agent-*.meta.json", SpanMode.shallow))
		{
			auto filename = baseName(entry.name);
			auto id = filename["agent-".length .. $ - ".meta.json".length];
			auto discovery = subagentSidecar(owner.path, id);
			if (!discovery.isNull)
				subagentDiscoveries ~= discovery.get;
		}
		multiSort!("a.createdAt < b.createdAt", "a.resource.id < b.resource.id")(subagentDiscoveries);
		discoveries ~= subagentDiscoveries;
		return discoveries;
	}

	package(cydo) static Nullable!ResourceDiscovery subagentSidecar(string ownerPath, string id)
	{
		import std.algorithm : canFind;
		import std.exception : enforce;
		import std.file : readText;
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.path : buildPath, stripExtension;

		enforce(!id.canFind('/') && !id.canFind('\\'), "Invalid Claude subagent ID");
		auto stem = buildPath(ownerPath.stripExtension, "subagents", "agent-" ~ id);
		auto path = stem ~ ".meta.json";
		if (!exists(path))
			return Nullable!ResourceDiscovery.init;
		auto source = readText(path);
		auto metadata = jsonParse!ClaudeSubagentMetadata(source);
		auto span = transcriptWorkSpan(stem ~ ".jsonl");
		auto discovery = ResourceDiscovery(TaskResource(TaskResourceKind.claude_subagent, id),
			runState: metadata.finished ? ResourceRunState.finished : ResourceRunState.unknown,
			discoverySource: source, createdAt: span[0], lastActive: span[1]);
		metadata.identify(discovery);
		return Nullable!ResourceDiscovery(discovery);
	}

	@("Claude subagent sidecar lookup distinguishes present, absent, and invalid metadata")
	unittest
	{
		import std.exception : assertThrown;
		import std.file : mkdirRecurse, write;
		import std.path : buildPath;

		auto scratch = TestDir("claude-sidecar");
		auto ownerPath = buildPath(scratch.path, "session.jsonl");
		auto directory = buildPath(scratch.path, "session", "subagents");
		mkdirRecurse(directory);
		enum metadata = `{"agentType":"Explore","parentAgentId":"a0","toolUseId":"launch","finished":true}`;
		write(buildPath(directory, "agent-a1.meta.json"), metadata);
		write(buildPath(directory, "agent-a2.meta.json"), `{"agentType":"Explore"}`);

		auto found = subagentSidecar(ownerPath, "a1");
		assert(!found.isNull);
		assert(found.get.resource == TaskResource(TaskResourceKind.claude_subagent, "a1"));
		assert(found.get.parentId == "a0");
		assert(found.get.title == "Explore");
		assert(found.get.toolUseId == "launch");
		assert(found.get.runState == ResourceRunState.finished);
		assert(found.get.discoverySource == metadata);

		assert(subagentSidecar(ownerPath, "a3").isNull);
		assertThrown(subagentSidecar(ownerPath, "a2"));
	}

	@("Claude subagent history discovery uses sidecar parent IDs")
	unittest
	{
		import std.algorithm.iteration : map;
		import std.array : array;
		import std.datetime : SysTime;
		import std.file : mkdirRecurse, write;
		import std.path : buildPath;

		auto scratch = TestDir("cl");
		auto root = scratch.path;
		auto directory = buildPath(root, "session", "subagents");
		mkdirRecurse(directory);
		write(buildPath(directory, "agent-a1.meta.json"),
			`{"description":"Parent","agentType":"general-purpose","toolUseId":"launch-parent"}`);
		write(buildPath(directory, "agent-a2.meta.json"),
			`{"parentAgentId":"a1","agentType":"Explore","finished":true,"toolUseId":"launch-child"}`);
		write(buildPath(directory, "agent-a0.meta.json"),
			`{"description":"Sibling","agentType":"general-purpose","toolUseId":"launch-sibling"}`);

		enum t0 = "2026-11-29T09:59:00.000Z";
		enum t1 = "2026-11-29T10:00:00.000Z";
		enum t2 = "2026-11-29T10:05:00.000Z";
		enum tPartial = "2026-11-29T10:10:00.000Z";
		write(buildPath(directory, "agent-a1.jsonl"),
			`{"type":"attachment","timestamp":"` ~ t0 ~ `"}` ~ "\n"
			~ `{"type":"user","timestamp":"` ~ t1 ~ `","message":{"role":"user","content":"go"}}` ~ "\n"
			~ `{"type":"assistant","timestamp":"` ~ t2 ~ `","message":{"role":"assistant","content":"done"}}` ~ "\n"
			~ `{"type":"user","message":{"role":"user","content":"no timestamp"}}` ~ "\n"
			~ `{"type":"assistant","timestamp":"` ~ tPartial ~ `","message":{"role":"assistant","content":"partial"}}`);
		write(buildPath(directory, "agent-a0.jsonl"),
			`{"type":"user","timestamp":"` ~ t1 ~ `","message":{"role":"user","content":"tie"}}` ~ "\n"
			~ `{"type":"assistant","timestamp":"` ~ t2 ~ `","message":{"role":"assistant","content":"tie"}}` ~ "\n");

		auto agent = new ClaudeCodeAgent;
		auto owner = HistoryAccess(agent, NativeHistoryProfile.init, "session", buildPath(root, "session.jsonl"));
		auto ordered = agent.discoverResources(owner, null);
		assert(ordered.map!(d => d.resource.id).array == ["a2", "a0", "a1"]);

		ResourceDiscovery[string] discoveries;
		foreach (discovery; ordered)
			discoveries[discovery.resource.id] = discovery;
		assert(discoveries.length == 3);
		const expectedT1 = SysTime.fromISOExtString(t1).stdTime;
		const expectedT2 = SysTime.fromISOExtString(t2).stdTime;
		assert(discoveries["a1"].parentId is null);
		assert(discoveries["a1"].title == "Parent");
		assert(discoveries["a1"].toolUseId == "launch-parent");
		assert(discoveries["a1"].runState == ResourceRunState.unknown);
		assert(discoveries["a1"].createdAt == expectedT1 && discoveries["a1"].lastActive == expectedT2);
		assert(discoveries["a0"].createdAt == expectedT1 && discoveries["a0"].lastActive == expectedT2);
		assert(discoveries["a2"].parentId == "a1");
		assert(discoveries["a2"].title == "Explore");
		assert(discoveries["a2"].toolUseId == "launch-child");
		assert(discoveries["a2"].runState == ResourceRunState.finished);
		assert(discoveries["a2"].createdAt == 0 && discoveries["a2"].lastActive == 0);

		// Non-ENOENT I/O errors must propagate rather than silently yielding 0/0.
		import std.exception : assertThrown;
		auto unreadable = buildPath(directory, "agent-unreadable.jsonl");
		mkdirRecurse(unreadable);
		assertThrown(ClaudeCodeAgent.transcriptWorkSpan(unreadable));
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		bool subagent = target.kind == TaskResourceKind.claude_subagent;
		assert(target.isSession || subagent || target.kind == TaskResourceKind.claude_pre_undo);
		auto replay = new ClaudeHistoryReplay(subagent);
		return HistoryReplay(&replay.translateHistoryLine, &replay.finishHistoryReplay,
			subagent ? &replay.finishHistoryReplay : null);
	}

	package(cydo) HistoryReplay createHistoryReplay(void delegate(int, int) onMessageSpan,
		void delegate(string) onReentry)
	{
		auto replay = new ClaudeHistoryReplay(false);
		replay.onMessageSpan = onMessageSpan;
		replay.onReentry = onReentry;
		return HistoryReplay(&replay.translateHistoryLine, &replay.finishHistoryReplay);
	}

	import cydo.agent.drivers.claude_context : ClaudeContextChains;

	package(cydo) static struct HistoryMessageSequence
	{
		private string openId;
		private OwnedStringSet seen;
		private bool openIndexed;

		bool continues(string id) const
		{
			return openId.length > 0 && id == openId;
		}

		bool observe(string id, int line, bool indexed)
		{
			if (continues(id))
				return true;
			if (id in seen)
				throw new ClaudeHistoryError("Claude API message records must be contiguous among boundaries",
					line, "message.id");
			openId = seen.insertNew(id);
			openIndexed = indexed;
			return false;
		}

		bool endsAt(HistoryRowKind kind) const
		{
			return endsHistoryMessage(kind) || (openIndexed && isHistoryQueueRow(kind));
		}

		void reopen(string id, bool indexed)
		{
			assert(id in seen);
			openId = id;
			openIndexed = indexed;
		}

		void close()
		{
			openId = null;
			openIndexed = false;
		}
	}

	/**
	 * API message members must be contiguous along their own parentUuid lineage.
	 * The legacy concurrent-replies plan (CyDo task 67613) admits reentry only
	 * for unindexed rows whose chain reaches the latest emitting member without
	 * crossing another message or a turn barrier. Legacy writers append parents
	 * first, so every observed step must go to a smaller ordinal. Continue past
	 * the target to catch cycles that close through its ancestry. The proof uses
	 * only rows seen through the returning row so replaying a prefix agrees with
	 * replaying the full file.
	 */
	package(cydo) static struct HistoryMessageLineage
	{
		private struct Node
		{
			string raw, parent, owner;
			size_t ordinal;
			bool barrier;
		}

		private Node[string] nodes;
		private string[string] lastMember;
		private size_t nextOrdinal;

		private bool provesReentry(const ref HistoryRow row, size_t ordinal)
		{
			auto last = row.messageId in lastMember;
			if (row.wire.apiBlockIndex.json.length || last is null || !last.length)
				return false;
			bool reachedMember;
			for (auto uuid = transcriptUuid(row.parentUuid); uuid.length; )
			{
				auto node = uuid in nodes;
				if (node is null)
					break;
				if (node.ordinal >= ordinal)
					return false;
				if (!reachedMember)
				{
					if (node.barrier || (node.owner.length && node.owner != row.messageId))
						return false;
					reachedMember = uuid == *last;
				}
				ordinal = node.ordinal;
				uuid = node.parent;
			}
			return reachedMember;
		}

		private size_t record(string raw, const ref HistoryRow row)
		{
			auto ordinal = nextOrdinal++;
			if (row.uuid.length)
			{
				if (auto previous = row.uuid in nodes)
				{
					if (previous.raw != raw)
						previous.barrier = true;
				}
				else
					nodes[row.uuid] = Node(raw, transcriptUuid(row.parentUuid),
						row.kind == HistoryRowKind.assistant ? row.messageId : null,
						ordinal, endsHistoryMessage(row.kind));
			}
			return ordinal;
		}

		private bool observe(ref HistoryMessageSequence messages, string raw,
			const ref HistoryRow row, int line, bool member)
		{
			requireHistoryClassification(row, line);
			auto ordinal = record(raw, row);
			bool reentered;
			if (member)
			{
				auto indexed = row.apiBlockIndex >= 0 || row.joinedApiReply;
				reentered = !messages.continues(row.messageId) && (row.messageId in messages.seen);
				if (reentered && provesReentry(row, ordinal))
					messages.reopen(row.messageId, indexed);
				else
					messages.observe(row.messageId, line, indexed);
				lastMember[row.messageId] = row.uuid;
			}
			else if (messages.endsAt(row.kind))
				messages.close();
			return reentered;
		}
	}

	private static bool emitsHistoryMessage(const ref HistoryRow row, const ref ClaudeHistoryProjection projection,
		int lineNum)
	{
		if (projection.kind != ClaudeHistoryProjectionKind.events || !projection.events.length)
			return false;
		if (!row.messageId.length)
			throw new ClaudeHistoryError("Claude assistant message ID is required", lineNum, "message.id");
		return true;
	}

	package(cydo) static bool observeHistoryMessageRow(ref HistoryMessageSequence messages,
		ref HistoryMessageLineage lineage, string line, const ref HistoryRow row, int lineNum)
	{
		bool member;
		if (row.kind == HistoryRowKind.assistant)
		{
			auto projection = projectClaudeHistoryEvent(line, row, 0);
			member = emitsHistoryMessage(row, projection, lineNum);
		}
		lineage.observe(messages, line, row, lineNum, member);
		return member;
	}

	private static final class ClaudeHistoryReplay
	{
		private struct HistoryMessage
		{
			int firstLine;
			TranslatedEvent stop;
			bool needsIdentity;
		}
		private HistoryMessage pendingHistoryMessage_;
		HistoryMessageSequence messages;
		private HistoryMessageLineage lineage;
		private size_t[string] blockCounts;
		private void delegate(string) onReentry;
		private void delegate(int, int) onMessageSpan;
		private ClaudeContextChains context_;
		private immutable bool subagentRoot_;

		this(bool subagentRoot)
		{
			subagentRoot_ = subagentRoot;
		}

		TranslatedEvent[] translateHistoryLine(string line, int lineNum)
		{
			auto row = parseHistoryRow(line, false, subagentRoot_);
			ClaudeContextChains.validateToolResultCardinality(row);
			auto kind = row.kind;
			if (kind == HistoryRowKind.detachedSidechain
				|| (row.type == "attachment" && row.structuralError.length))
			{
				lineage.record(line, row);
				return context_.translate(line, row, lineNum);
			}
			bool continuation = kind == HistoryRowKind.assistant
				&& messages.continues(row.messageId);
			auto base = kind == HistoryRowKind.assistant ? blockCounts.get(row.messageId, 0) : 0;
			auto projection = projectClaudeHistoryEvent(line, row, base,
				subagentRoot_ && row.parent_tool_use_id.length == 0);
			auto context = context_.translate(line, row, lineNum, &projection);
			auto events = projection.events;
			@JSONPartial static struct EventType { string type; }
			if (row.type == "attachment")
				foreach (ref event; events)
					event.sourceLine = lineNum;
			bool member = kind == HistoryRowKind.assistant && emitsHistoryMessage(row, projection, lineNum);
			auto endsMessage = messages.endsAt(kind);
			auto reentered = lineage.observe(messages, line, row, lineNum, member);
			if (reentered && onReentry !is null)
				onReentry(row.messageId);
			if (member)
			{
				assert(translatedEventAs!EventType(events[$ - 1].translated).type == "turn/stop");
				auto items = events[0 .. $ - 1];
				assert(items.length % 2 == 0);
				auto firstLine = continuation ? pendingHistoryMessage_.firstLine : lineNum;
				bool needsIdentity = reentered || (continuation && pendingHistoryMessage_.needsIdentity);
				if (needsIdentity && items.length)
				{
					auto opener = translatedEventAs!ItemStartedEvent(items[0].translated);
					opener.uuid = row.messageId;
					items[0].translated = toJson(opener);
					needsIdentity = false;
				}
				TranslatedEvent[] previous;
				if (!continuation)
					previous = finishPendingHistoryMessage();
				auto stop = events[$ - 1];
				stop.sourceLine = lineNum;
				blockCounts[row.messageId] = base + items.length / 2;
				pendingHistoryMessage_ = HistoryMessage(firstLine, stop, needsIdentity);
				return previous ~ items ~ context;
			}

			if (endsMessage)
				return finishPendingHistoryMessage() ~ events ~ context;
			return events ~ context;
		}

		private TranslatedEvent[] finishPendingHistoryMessage()
		{
			auto stop = pendingHistoryMessage_.stop;
			if (stop.translated !is null && onMessageSpan !is null)
				onMessageSpan(pendingHistoryMessage_.firstLine, stop.sourceLine);
			pendingHistoryMessage_ = HistoryMessage.init;
			return stop.translated !is null ? [stop] : null;
		}

		TranslatedEvent[] finishHistoryReplay()
		{
			messages.close();
			return finishPendingHistoryMessage();
		}
	}

	bool isTurnResult(string translated)
	{
		return translatedEventHead(translated).type == "turn/result";
	}

	bool isHistoryPrompt(string line)
	{
		return isCanonicalHistoryPrompt(line);
	}

	Nullable!AbsTime workRecordTime(string rawLine)
	{
		import cydo.protocol : parseIso8601Timestamp;

		auto row = parseHistoryRow(rawLine);
		enforce(!row.structuralError.length, row.structuralError);
		enforce(row.type.length != 0, "Claude history record has no type");
		auto rawTimestamp = row.timestampText();
		auto timestamp = rawTimestamp.isNull ? Nullable!AbsTime.init
			: Nullable!AbsTime(parseIso8601Timestamp(rawTimestamp.get));
		if (row.type != "user" && row.type != "assistant")
			return Nullable!AbsTime.init;
		enforce(!timestamp.isNull, "Claude work record has no timestamp");
		return timestamp;
	}

	package(cydo) static bool isCanonicalHistoryPrompt(string line)
	{
		return parseHistoryRow(line).kind == HistoryRowKind.prompt;
	}

	string rewriteSessionId(string line, string oldId, string newId)
	{
		import std.array : replace;
		return line
			.replace(`"sessionId":"` ~ oldId ~ `"`, `"sessionId":"` ~ newId ~ `"`)
			.replace(`"session_id":"` ~ oldId ~ `"`, `"session_id":"` ~ newId ~ `"`);
	}

	/// Recognize legacy resume copies in physical transcript order.
	private static struct LegacyResumeCopies
	{
		import cydo.foundation.json : JsonKind, jsonView;

		private struct Key
		{
			string timestamp, requestId, messageId;
		}

		private struct Original
		{
			string uuid;
			JSONFragment content;
		}

		// The content buffer in inactiveHistoryLines outlives originals.
		private Original[][Key] originals;

		bool observe(const ref HistoryRow.Wire wire)
		{
			import std.algorithm : all, canFind;

			auto type = readString(wire.type);
			if ((type != "user" && type != "assistant") || wire.apiBlockIndex.json.length
				|| wire.joinedApiReply.json.length || readHistoryField!bool(wire.isSidechain)
				|| readString(wire.parent_tool_use_id).length)
				return false;

			auto timestamp = readString(wire.timestamp);
			auto uuid = readString(wire.uuid);
			if (!timestamp.length || !uuid.length)
				return false;

			const bool assistant = type == "assistant";
			auto requestId = assistant ? readString(wire.requestId) : null;
			if ((assistant && !requestId.length) || !wire.message.json.length
				|| jsonView(wire.message.json).type != JsonKind.object)
				return false;
			auto message = readHistoryField!(HistoryRow.Message)(wire.message);
			auto messageId = assistant ? readString(message.id) : null;
			if (assistant && !messageId.length)
				return false;

			auto contentKind = message.content.json.length ? jsonView(message.content.json).type : JsonKind.missing;
			if (contentKind != JsonKind.array && (assistant || contentKind != JsonKind.string))
				return false;

			auto key = Key(timestamp, requestId, messageId);
			if (auto earlier = key in originals)
			{
				auto blocks = contentBlocks(message.content);
				foreach (ref original; *earlier)
				{
					if (uuid == original.uuid)
						continue;
					auto previous = contentBlocks(original.content);
					if (assistant ? blocks.length && blocks.all!(block => previous.canFind(block))
						: blocks == previous)
						return true;
				}
			}
			originals[key] ~= Original(uuid, message.content);
			return false;
		}

		private static string readString(JSONFragment field)
		{
			if (!field.json.length)
				return null;
			auto value = jsonView(field.json);
			return value.type == JsonKind.string ? value.get!string : null;
		}

		private static JSONValue[] contentBlocks(JSONFragment content)
		{
			auto value = parseJSON(content.json);
			if (value.type == JSONType.string)
				return [JSONValue(["type": JSONValue("text"), "text": value])];
			return value.array;
		}
	}

	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init)
	{
		if (target.kind == TaskResourceKind.claude_subagent)
			return null;
		assert(target.isSession || target.kind == TaskResourceKind.claude_pre_undo);
		import cydo.foundation.text.jsonl : jsonlRows;
		import cydo.agent.drivers.claude_branches : claudeRewoundLines;
		import cydo.agent.drivers.claude_queue : claudeQueueRecordsDependentOn;
		import cydo.agent.queue_operation : isQueueOperationType;

		auto rewound = claudeRewoundLines(content, path);

		// Queue records follow their outcome's rewind verdict, wherever the
		// individual records sit in the transcript.
		auto inactive = rewound is null ? null
			: claudeQueueRecordsDependentOn(content, l => (l in rewound) !is null, path);
		LegacyResumeCopies copies;
		int lineNum;
		foreach (line; content.jsonlRows)
		{
			lineNum++;
			if (!line.length)
				continue;
			auto wire = jsonParse!(HistoryRow.Wire)(line);
			bool isCopy;
			try isCopy = copies.observe(wire);
			catch (Exception error)
				throw claudeHistoryError(path, line, lineNum, "record", error.msg);
			if (isCopy || (lineNum in rewound && !isQueueOperationType(LegacyResumeCopies.readString(wire.type))))
				inactive[lineNum] = true;
		}
		return inactive;
	}

	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
	{
		PersistedHistoryBoundary[] boundaries;
		visitPersistedHistoryRows(content, lineOffset, (boundary, first, last, joined) { boundaries ~= boundary; });
		return boundaries;
	}

	package(cydo) void visitPersistedHistoryRows(string content, int lineOffset,
		scope void delegate(PersistedHistoryBoundary, int firstBlockIndex, int lastBlockIndex, bool joinedApiReply) visitBoundary)
	{
		import cydo.foundation.text.jsonl : jsonlRows;

		int lineNum = lineOffset;
		foreach (line; content.jsonlRows)
		{
			lineNum++;
			auto row = parseHistoryRow(line);
			visitPersistedHistoryRow(row, lineNum, visitBoundary);
		}
	}

	package(cydo) void visitPersistedHistoryRows(const(string)[] rows, int firstLine,
		scope void delegate(PersistedHistoryBoundary, int firstBlockIndex, int lastBlockIndex, bool joinedApiReply) visitBoundary,
		const(int)[] physicalLines = null)
	{
		foreach (i, row; rows)
		{
			auto line = physicalLines.length > 0 ? physicalLines[i]
				: firstLine == 0 ? 0 : firstLine + cast(int) i;
			auto probe = parseHistoryRow(row);
			visitPersistedHistoryRow(probe, line, visitBoundary);
		}
	}

	package(cydo) void visitPersistedHistoryRows(const(ClassifiedRow)[] rows,
		scope void delegate(PersistedHistoryBoundary, int firstBlockIndex, int lastBlockIndex, bool joinedApiReply) visitBoundary)
	{
		foreach (ref row; rows)
			visitPersistedHistoryRow(row.probe, row.line, visitBoundary);
	}

	package(cydo) static void visitPersistedHistoryRow(const ref HistoryRow row, int lineNum,
		scope void delegate(PersistedHistoryBoundary, int firstBlockIndex, int lastBlockIndex, bool joinedApiReply) visitBoundary)
	{
		requireHistoryClassification(row, lineNum);
		auto kind = row.kind;
		auto boundary = historyBoundary(row, kind, lineNum);
		if (!boundary.isNull)
		{
			int last = row.apiBlockIndex;
			if (row.apiBlockIndex >= 0)
			{
				auto content = row.message.content.json;
				if (content.length == 0 || content[0] != '[')
					throw new ClaudeHistoryError("Claude indexed assistant row requires array content", lineNum, "message.content");
				auto blocks = jsonParse!(JSONFragment[])(content);
				if (blocks.length == 0)
					throw new ClaudeHistoryError("Claude indexed assistant row requires content", lineNum, "message.content");
				last += cast(int) blocks.length - 1;
			}
			visitBoundary(boundary.get, row.apiBlockIndex, last, row.joinedApiReply);
		}
	}

	private static Nullable!PersistedHistoryBoundary historyBoundary(
		const ref HistoryRow row, HistoryRowKind kind, int lineNum)
	{
		import std.format : format;

		switch (kind)
		{
			case HistoryRowKind.assistant:
				if (row.messageId.length == 0)
					throw new ClaudeHistoryError("Claude assistant record without message.id", lineNum, "message.id");
				return Nullable!PersistedHistoryBoundary(PersistedHistoryBoundary(
					row.messageId.idup, PersistedHistoryBoundaryKind.agent_turn, null, lineNum));
			case HistoryRowKind.prompt:
				if (lineNum == 0 && row.uuid.length == 0)
					throw new ClaudeHistoryError("Claude mirrored prompt without uuid", lineNum, "uuid");
				auto anchor = row.uuid.length > 0 ? row.uuid.idup : format!"line:%d"(lineNum);
				return Nullable!PersistedHistoryBoundary(PersistedHistoryBoundary(
					anchor, PersistedHistoryBoundaryKind.user, null, lineNum));
			case HistoryRowKind.enqueue:
				if (lineNum == 0)
					return Nullable!PersistedHistoryBoundary.init;
				return Nullable!PersistedHistoryBoundary(PersistedHistoryBoundary(
					format!"enqueue-%d"(lineNum), PersistedHistoryBoundaryKind.provisional_user, null, lineNum));
			default:
				return Nullable!PersistedHistoryBoundary.init;
		}
	}

	InterruptedToolCallRepair repairShutdownToolResult(string[] lines, string toolUseId,
		lazy string resultText)
	{
		return repairShutdownToolResultImpl(lines, toolUseId, resultText);
	}

	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText, JSONFragment structuredContent)
	{
		return repairInterruptedToolCallImpl(lines, toolName, resultText, structuredContent);
	}

	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
	{
		import cydo.agent.drivers.claude_queue : claudeQueueRecordsDependentOn;
		return claudeQueueRecordsDependentOn(content, dropped, path);
	}

	bool forkIdMatchesLine(string line, int lineNum, string forkId)
	{
		auto row = parseHistoryRow(line);
		if (row.kind == HistoryRowKind.assistant && row.messageId != forkId)
			return false;
		auto boundary = historyBoundary(row, row.kind, lineNum);
		return !boundary.isNull && boundary.get.anchor == forkId;
	}

	@property bool supportsJsonlMessageEditing() const { return true; }

	bool historyRecordIdMatchesLine(string line, int lineNum, string recordId)
	{
		import std.format : format;

		auto row = parseHistoryRow(line);
		if (row.boundaryDecoded && row.type == "user" && row.uuid.length > 0)
			return row.uuid == recordId;
		auto kind = row.kind;
		if (kind == HistoryRowKind.enqueue)
			return recordId == format!"enqueue-%d"(lineNum);
		return kind == HistoryRowKind.prompt && recordId == format!"line:%d"(lineNum);
	}

	bool isForkableLine(string line)
	{
		return parseHistoryRow(line).isForkable();
	}

	@property bool needsBash() { return false; }
	@property bool supportsLiveModelChange() { return true; }
	@property bool supportsSteering() { return true; }

	// Effort levels verified against the Claude Code 2.1.330 parser.
	@property const(string)[] effortLevels() { return ["low", "medium", "high", "xhigh", "max", "med", "ultracode"]; }

	@property bool supportsDeveloperPrompt() { return true; }

	Promise!RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch)
	{
		assert(launch !is null);
		enforce(launch.nativeHistoryProfile.driver == driver,
			"Claude rewind launch does not carry a Claude history profile");
		enforce(launch.nativeHistoryProfile.root.length > 0,
			"Claude rewind launch does not carry a history profile root");

		auto claudeBin = launch.executablePath.length > 0
			? launch.executablePath
			: resolveExecutablePath(executableName(null), null);
		if (claudeBin.length == 0)
			claudeBin = executableName(null);

		// Pass claudeBin as positional $3 to avoid needing it in env.
		// Use /bin/sh (absolute) so the shell is found even inside bwrap with --clearenv.
		string[] shArgs = [
			"/bin/sh", "-c",
			`exec 2>&1; exec "$3" --resume "$1" --rewind-files "$2" ` ~
				`--settings '{"fileCheckpointingEnabled": true}'`,
			"--", sessionId, afterUuid, claudeBin,
		];

		AgentProcess proc;
		try
		{
			auto invocation = SpawnInvocation.forTask(launch, shArgs,
				TaskSpawnOptions(useChildCwdForLauncher: true, mergeStderr: true));
			proc = new AgentProcess(invocation,
				noStdin: true, mode: FramingMode.raw, logName: "claude-rewind");
		}
		catch (Exception error)
		{
			return reject!RewindResult(error);
		}

		auto result = new Promise!RewindResult;
		string output;
		proc.onStdoutLine = (string chunk) { output ~= chunk; };
		proc.onExit = (int status) {
			if (proc.terminatedBySignal)
			{
				result.reject(new Exception(format!"File rewind terminated (status %d): %s"(status, output)));
				return;
			}
			try
				result.fulfill(interpretRewindFilesOutput(status, output));
			catch (Exception error)
				result.reject(error);
		};
		return result;
	}

	private static RewindResult interpretRewindFilesOutput(int status, string output)
	{
		if (status != 0)
		{
			auto msg = output.length > 0 ? output : "Process exited with status " ~ format!"%d"(status);
			return RewindResult(false, msg);
		}

		import std.algorithm : canFind;
		import std.regex : ctRegex, matchFirst;
		import std.string : chomp, lineSplitter;
		import std.typecons : Yes;

		if (output.canFind("Error:"))
			return RewindResult(false, output);

		size_t offset;
		Nullable!FileRevertSkips skipped;
		string remaining = output;
		foreach (line; output.lineSplitter!(Yes.keepTerminator))
		{
			auto warning = line.chomp.matchFirst(ctRegex!(r"^Warning: ([0-9]+) (tracked path was skipped: |tracked paths were skipped: ).*$"));
			if (!warning.empty)
			{
				auto count = warning[1].to!uint;
				if (count > 0 && (count == 1) == (warning[2] == "tracked path was skipped: "))
				{
					enforce(skipped.isNull, "Claude reported multiple file rewind skip warnings");
					skipped = FileRevertSkips(count);
					remaining = output[0 .. offset] ~ output[offset + line.length .. $];
				}
			}
			offset += line.length;
		}
		return RewindResult(true, remaining, skipped);
	}

	private static string[] oneShotArgv(string claudeBin, string prompt,
		string model, string effort)
	{
		string[] args = [
			claudeBin,
			"-p", prompt,
			"--output-format", "text",
			"--max-turns", "1",
			"--tools", "",
			"--no-session-persistence",
			"--system-prompt", "Follow the instructions in the user message.",
			"--safe-mode",
		];
		// an empty alias means no explicit model; omit the flag so claude
		// uses its own configured default
		if (model.length > 0)
			args ~= ["--model", model];
		// an empty effort means no explicit effort; omit the flag so claude
		// uses its own configured default
		if (effort.length > 0)
			args ~= ["--effort", effort];
		return args;
	}

	version (unittest)
	private static string[] buildOneShotArgs(string claudeBin, string prompt,
		string model, string effort, ProcessLaunch launch)
	{
		return SpawnInvocation.forTask(launch,
			oneShotArgv(claudeBin, prompt, model, effort)).wrapperArgvForTest();
	}

	@("Claude one-shot preserves the complete wrapped argv")
	unittest
	{
		auto lease = testLaunch(wrapper: ["env", "-C", "/tmp/task with spaces"]);
		scope (exit) lease.release();
		auto launch = lease.launch;
		assert(buildOneShotArgs("/bin/claude", "two words", "opus", "xhigh", launch) == [
			"env", "-C", "/tmp/task with spaces",
			"/bin/claude", "-p", "two words", "--output-format", "text", "--max-turns", "1",
			"--tools", "", "--no-session-persistence",
			"--system-prompt", "Follow the instructions in the user message.", "--safe-mode",
			"--model", "opus", "--effort", "xhigh",
		]);
	}

	unittest
	{
		import std.algorithm : canFind, countUntil;

		auto args = oneShotArgv("claude", "hi", "", "");
		assert(args[0] == "claude");

		string valueFor(string flag)
		{
			auto index = args.countUntil(flag);
			assert(index >= 0, flag);
			return args[index + 1];
		}

		assert(valueFor("--system-prompt") == "Follow the instructions in the user message.");
		assert(valueFor("--tools") == "");
		assert(!args.canFind("--strict-mcp-config"));
		assert(!args.canFind("--setting-sources"));
		assert(!args.canFind("--settings"));

		// an empty alias omits --model entirely
		assert(!args.canFind("--model"));

		// a resolved model is passed through as `--model <x>`
		auto withModel = oneShotArgv("claude", "hi", "opus", "");
		auto i = withModel.countUntil("--model");
		assert(i >= 0 && withModel[i + 1] == "opus");

		// an empty effort omits --effort entirely
		assert(!oneShotArgv("claude", "hi", "opus", "").canFind("--effort"));

		// a resolved effort is passed through as `--effort <x>`
		auto withEffort = oneShotArgv("claude", "hi", "opus", "xhigh");
		auto j = withEffort.countUntil("--effort");
		assert(j >= 0 && withEffort[j + 1] == "xhigh");

		auto lease = testLaunch(wrapper: ["sandbox", "--"]);
		scope (exit) lease.release();
		auto sandboxArgs = buildOneShotArgs("claude", "hi", "", "", lease.launch);
		foreach (argv; [args, sandboxArgs])
		{
			assert(argv.canFind("--safe-mode"));
			assert(!argv.canFind("--disallowedTools"));
			assert(!argv.canFind("mcp__*"));
		}
		assert(sandboxArgs == ["sandbox", "--"] ~ args);
	}

	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		import std.string : strip;
		import ae.utils.promise : Promise;

		auto promise = new Promise!string;
		auto claudeBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);

		auto spec = resolveModelSpec(modelClass);

		AgentProcess proc;
		try
			proc = new AgentProcess(SpawnInvocation.forTask(launch,
				oneShotArgv(claudeBin, prompt, spec.model, spec.effort)), noStdin: true,
				mode: FramingMode.raw, logName: "claude-oneshot");
		catch (Exception e)
		{
			errorf("completeOneShot: failed to spawn claude: %s", e.msg);
			promise.reject(new Exception("failed to spawn claude: " ~ e.msg));
			return promise;
		}

		string responseText;
		string stderrText;

		proc.onStdoutLine = (string chunk) {
			responseText ~= chunk;
		};

		proc.onStderrLine = (string line) {
			stderrText ~= line ~ "\n";
		};

		proc.onExit = (int status) {
			tracef("claude oneshot exit: status=%d stdout=%d bytes stderr=%d bytes",
				status, responseText.length, stderrText.length);
			if (status != 0)
			{
				import cydo.agent.contract : oneShotFailure;
				promise.reject(oneShotFailure("claude exited with status " ~ status.to!string, stderrText));
			}
			else
			{
				if (stderrText.length > 0)
					warningf("claude oneshot stderr: %s", stderrText.strip());
				promise.fulfill(responseText.strip());
			}
		};

		return promise;
	}
}

private bool interruptedToolCallHasKey(ref JSONValue value, string key)
{
	return value.type == JSONType.object && key in value.object;
}

private string interruptedToolCallStringAt(ref JSONValue value, string key)
{
	if (!interruptedToolCallHasKey(value, key))
		return null;
	auto field = value.object[key];
	return field.type == JSONType.string ? field.str : null;
}

InterruptedToolCallRepair repairShutdownToolResultImpl(string[] lines, string toolUseId,
	lazy string resultText)
{
	string[] rewritten;
	JSONValue result;
	foreach (i, line; lines)
	{
		JSONValue record;
		try
			record = parseJSON(line);
		catch (Exception)
			continue;

		if (interruptedToolCallStringAt(record, "type") != "user"
			|| !interruptedToolCallHasKey(record, "message"))
			continue;
		auto message = record.object["message"];
		if (!interruptedToolCallHasKey(message, "content")
			|| message.object["content"].type != JSONType.array)
			continue;
		bool changed;
		foreach (ref block; message.object["content"].array)
		{
			if (interruptedToolCallStringAt(block, "type") != "tool_result"
				|| interruptedToolCallStringAt(block, "tool_use_id") != toolUseId
				|| interruptedToolCallStringAt(block, "content") != "Connection closed"
				|| !interruptedToolCallHasKey(block, "is_error")
				|| block.object["is_error"] != JSONValue(true))
				continue;

			if (rewritten is null)
			{
				result = JSONValue(resultText);
				rewritten = lines.dup;
			}
			block.object["content"] = result;
			block.object.remove("is_error");
			changed = true;
		}
		if (changed)
		{
			record.object["toolUseResult"] = result;
			rewritten[i] = record.toString();
		}
	}
	return rewritten is null ? null : new InterruptedToolCallRepair(rewritten);
}

/// Repair the Claude JSONL records emitted after CyDo interrupts a successful
/// continuation MCP call. Returns null when the expected call/result pair is
/// not present, leaving the caller's file untouched.
InterruptedToolCallRepair repairInterruptedToolCallImpl(string[] lines, string toolName,
	string resultText, JSONFragment structuredContent = JSONFragment.init)
{
	string toolUseId;
	foreach (line; lines)
	{
		JSONValue record;
		try
			record = parseJSON(line);
		catch (Exception)
			continue;
		if (interruptedToolCallStringAt(record, "type") != "assistant"
			|| !interruptedToolCallHasKey(record, "message"))
			continue;

		auto message = record.object["message"];
		if (!interruptedToolCallHasKey(message, "content")
			|| message.object["content"].type != JSONType.array)
			continue;
		foreach (block_; message.object["content"].array)
		{
			auto block = block_;
			if (interruptedToolCallStringAt(block, "type") == "tool_use"
				&& interruptedToolCallStringAt(block, "name") == toolName)
				toolUseId = interruptedToolCallStringAt(block, "id");
		}
	}
	if (toolUseId.length == 0)
		return null;

	string resultUuid;
	string resultPromptId;
	bool rewroteResult;
	string[] rewritten;
	foreach (line; lines)
	{
		JSONValue record;
		try
			record = parseJSON(line);
		catch (Exception)
		{
			rewritten ~= line;
			continue;
		}

		if (!rewroteResult && interruptedToolCallStringAt(record, "type") == "user"
			&& interruptedToolCallHasKey(record, "message"))
		{
			auto message = record.object["message"];
			if (interruptedToolCallHasKey(message, "content")
				&& message.object["content"].type == JSONType.array
				&& message.object["content"].array.length > 0)
			{
				auto content = message.object["content"];
				auto block = content.array[0];
				if (interruptedToolCallStringAt(block, "type") == "tool_result"
					&& interruptedToolCallStringAt(block, "tool_use_id") == toolUseId)
				{
					block.object["content"] = JSONValue(resultText);
					block.object.remove("is_error");
					content.array[0] = block;
					message.object["content"] = content;
					record.object["message"] = message;
					record.object["toolUseResult"] = structuredContent
						? parseJSON(structuredContent.json) : JSONValue(resultText);
					record.object.remove("toolDenialKind");
					resultUuid = interruptedToolCallStringAt(record, "uuid");
					resultPromptId = interruptedToolCallStringAt(record, "promptId");
					rewritten ~= record.toString();
					rewroteResult = true;
					continue;
				}
			}
		}
		rewritten ~= line;
	}
	if (!rewroteResult || resultUuid.length == 0)
		return null;

	string interruptionUuid;
	string interruptionParentUuid;
	string[] withoutInterruption;
	foreach (line; rewritten)
	{
		JSONValue record;
		try
			record = parseJSON(line);
		catch (Exception)
		{
			withoutInterruption ~= line;
			continue;
		}

		if (interruptionUuid.length == 0
			&& interruptedToolCallStringAt(record, "type") == "user"
			&& (interruptedToolCallStringAt(record, "parentUuid") == resultUuid
				|| (resultPromptId.length > 0
					&& interruptedToolCallStringAt(record, "promptId") == resultPromptId))
			&& interruptedToolCallHasKey(record, "message"))
		{
			auto markerUuid = interruptedToolCallStringAt(record, "uuid");
			auto markerParentUuid = interruptedToolCallStringAt(record, "parentUuid");
			if (markerUuid.length == 0 || markerParentUuid.length == 0)
			{
				withoutInterruption ~= line;
				continue;
			}
			auto message = record.object["message"];
			if (interruptedToolCallHasKey(message, "content")
				&& message.object["content"].type == JSONType.array
				&& message.object["content"].array.length == 1)
			{
				auto block = message.object["content"].array[0];
				auto text = interruptedToolCallStringAt(block, "text");
				if (interruptedToolCallStringAt(block, "type") == "text"
					&& (text == "[Request interrupted by user for tool use]"
						|| text == "[Request interrupted by user]"))
				{
					interruptionUuid = markerUuid;
					interruptionParentUuid = markerParentUuid;
					continue;
				}
			}
		}
		withoutInterruption ~= line;
	}
	if (interruptionUuid.length == 0)
		return new InterruptedToolCallRepair(withoutInterruption);
	assert(interruptionParentUuid.length > 0);

	string[] repaired;
	foreach (line; withoutInterruption)
	{
		JSONValue record;
		try
			record = parseJSON(line);
		catch (Exception)
		{
			repaired ~= line;
			continue;
		}

		bool changed;
		foreach (key; ["leafUuid", "parentUuid"])
			if (interruptedToolCallStringAt(record, key) == interruptionUuid)
			{
				record.object[key] = JSONValue(interruptionParentUuid);
				changed = true;
			}
		repaired ~= changed ? record.toString() : line;
	}
	return new InterruptedToolCallRepair(repaired, interruptionUuid);
}

unittest
{
	auto assistant = `{"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_switch","name":"mcp__cydo__SwitchMode","input":{"continuation":"plan"}}]}}`;
	auto rejected = `{"type":"user","uuid":"u1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","content":"The user doesn't want to proceed with this tool use.","is_error":true,"tool_use_id":"toolu_switch"}]},"toolUseResult":"User rejected tool use","toolDenialKind":"user-rejected"}`;
	auto interruption = `{"type":"user","uuid":"u2","parentUuid":"u1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto lastPrompt = `{"type":"last-prompt","leafUuid":"u2","sessionId":"session"}`;

	auto repaired = repairInterruptedToolCallImpl(
		[assistant, rejected, interruption, lastPrompt],
		"mcp__cydo__SwitchMode", "RESULT");
	assert(repaired !is null && repaired.lines.length == 3);
	assert(repaired.removedInterruptionUuid == "u2");
	auto result = parseJSON(repaired.lines[1]);
	auto resultBlock = result["message"]["content"][0];
	assert(resultBlock["content"].str == "RESULT");
	assert("is_error" !in resultBlock.object);
	assert(result["toolUseResult"].str == "RESULT");

	assert("toolDenialKind" !in result.object);
	assert(parseJSON(repaired.lines[2])["leafUuid"].str == "u1");

	import std.array : replace;
	auto wait = repairInterruptedToolCallImpl(
		[assistant.replace("mcp__cydo__SwitchMode", "mcp__cydo__WaitUntil"), rejected],
		"mcp__cydo__WaitUntil", "Waiting", JSONFragment(`{"status":"armed","message":"Waiting"}`));
	assert(wait !is null);
	auto waitResult = parseJSON(wait.lines[1]);
	assert(waitResult["toolUseResult"]["status"].str == "armed");
	assert(waitResult["message"]["content"][0]["content"].str == "Waiting");


	auto older = repairInterruptedToolCallImpl([
		assistant, rejected,
		`{"type":"user","uuid":"u2","parentUuid":"u1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}`,
		lastPrompt,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(older !is null && older.lines.length == 3);
	assert(older.removedInterruptionUuid == "u2");
	assert(parseJSON(older.lines[2])["leafUuid"].str == "u1");

	// Claude 2.1.272 may put an attachment between the rewritten result and
	// its native interruption marker. promptId links the two records; removing
	// the marker must retain that attachment as the parent of subsequent rows.
	auto attachment = `{"type":"attachment","uuid":"at1","parentUuid":"u1","promptId":"p1"}`;
	auto attachedInterruption = `{"type":"user","uuid":"u3","parentUuid":"at1","promptId":"p1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto attachedChild = `{"type":"assistant","uuid":"a2","parentUuid":"u3","promptId":"p1","message":{"content":[]}}`;
	auto attachedLastPrompt = `{"type":"last-prompt","leafUuid":"u3","sessionId":"session"}`;
	auto promptLinked = repairInterruptedToolCallImpl([
		assistant,
		`{"type":"user","uuid":"u1","parentUuid":"a1","promptId":"p1","message":{"role":"user","content":[{"type":"tool_result","content":"rejected","is_error":true,"tool_use_id":"toolu_switch"}]}}`,
		attachment, attachedInterruption, attachedChild, attachedLastPrompt,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(promptLinked !is null && promptLinked.lines.length == 5);
	assert(promptLinked.removedInterruptionUuid == "u3");
	assert(parseJSON(promptLinked.lines[2])["uuid"].str == "at1");
	assert(parseJSON(promptLinked.lines[3])["parentUuid"].str == "at1");
	assert(parseJSON(promptLinked.lines[4])["leafUuid"].str == "at1");

	// Exact native marker text alone is not enough: a different transaction's
	// interruption must survive when it is neither a result child nor prompt-linked.
	auto unrelatedInterruption = `{"type":"user","uuid":"other-u","parentUuid":"other-parent","promptId":"other-prompt","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto unrelatedMarker = repairInterruptedToolCallImpl([
		assistant,
		`{"type":"user","uuid":"u1","parentUuid":"a1","promptId":"p1","message":{"role":"user","content":[{"type":"tool_result","content":"rejected","is_error":true,"tool_use_id":"toolu_switch"}]}}`,
		unrelatedInterruption,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(unrelatedMarker !is null && unrelatedMarker.lines.length == 3);
	assert(unrelatedMarker.removedInterruptionUuid.length == 0);
	assert(unrelatedMarker.lines[2] == unrelatedInterruption);

	// Missing prompt IDs cannot link an indirect marker to the repaired result.
	auto missingPromptMarker = `{"type":"user","uuid":"u3","parentUuid":"at1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto missingPromptIds = repairInterruptedToolCallImpl([
		assistant, rejected,
		`{"type":"attachment","uuid":"at1","parentUuid":"u1"}`,
		missingPromptMarker,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(missingPromptIds !is null && missingPromptIds.lines.length == 4);
	assert(missingPromptIds.removedInterruptionUuid.length == 0);
	assert(missingPromptIds.lines[3] == missingPromptMarker);

	// A prompt-linked native marker without a usable linkage cannot be removed
	// because descendants have no valid parent to target.
	auto missingParentMarker = `{"type":"user","uuid":"u3","promptId":"p1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto missingParent = repairInterruptedToolCallImpl([
		assistant,
		`{"type":"user","uuid":"u1","parentUuid":"a1","promptId":"p1","message":{"role":"user","content":[{"type":"tool_result","content":"rejected","is_error":true,"tool_use_id":"toolu_switch"}]}}`,
		missingParentMarker,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(missingParent !is null && missingParent.lines.length == 3);
	assert(missingParent.removedInterruptionUuid.length == 0);
	assert(missingParent.lines[2] == missingParentMarker);

	// A marker UUID is likewise required before an indirect marker can be
	// selected and subsequently relinked.
	auto missingUuidMarker = `{"type":"user","parentUuid":"at1","promptId":"p1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}`;
	auto missingUuid = repairInterruptedToolCallImpl([
		assistant,
		`{"type":"user","uuid":"u1","parentUuid":"a1","promptId":"p1","message":{"role":"user","content":[{"type":"tool_result","content":"rejected","is_error":true,"tool_use_id":"toolu_switch"}]}}`,
		missingUuidMarker,
	], "mcp__cydo__SwitchMode", "RESULT");
	assert(missingUuid !is null && missingUuid.lines.length == 3);
	assert(missingUuid.removedInterruptionUuid.length == 0);
	assert(missingUuid.lines[2] == missingUuidMarker);

	auto noInterruption = repairInterruptedToolCallImpl([assistant, rejected],
		"mcp__cydo__SwitchMode", "RESULT");
	assert(noInterruption !is null && noInterruption.lines.length == 2);
	assert(noInterruption.removedInterruptionUuid.length == 0);
	assert(parseJSON(noInterruption.lines[1])["toolUseResult"].str == "RESULT");

	auto oldAssistant = `{"type":"assistant","uuid":"old-a","message":{"content":[{"type":"tool_use","id":"old-call","name":"mcp__cydo__SwitchMode","input":{}}]}}`;
	auto oldResult = `{"type":"user","uuid":"old-u","message":{"content":[{"type":"tool_result","content":"OLD","tool_use_id":"old-call"}]}}`;
	auto multiple = repairInterruptedToolCallImpl(
		[oldAssistant, oldResult, assistant, rejected, interruption, lastPrompt],
		"mcp__cydo__SwitchMode", "RESULT");
	assert(multiple !is null && multiple.lines[1] == oldResult);

	auto mixedAssistant = `{"type":"assistant","uuid":"mixed-a","message":{"content":[{"type":"tool_use","id":"bash-call","name":"Bash","input":{}},{"type":"tool_use","id":"toolu_switch","name":"mcp__cydo__SwitchMode","input":{}}]}}`;
	auto bashResult = `{"type":"user","uuid":"bash-u","message":{"content":[{"type":"tool_result","content":"BASH","tool_use_id":"bash-call"}]}}`;
	auto unrelated = repairInterruptedToolCallImpl(
		[mixedAssistant, bashResult, rejected, interruption, lastPrompt],
		"mcp__cydo__SwitchMode", "RESULT");
	assert(unrelated !is null && unrelated.lines[1] == bashResult);

	auto handoffAssistant = `{"type":"assistant","uuid":"h-a","message":{"content":[{"type":"tool_use","id":"handoff-call","name":"mcp__cydo__Handoff","input":{}}]}}`;
	auto handoffResult = `{"type":"user","uuid":"h-u","message":{"content":[{"type":"tool_result","content":"rejected","is_error":true,"tool_use_id":"handoff-call"}]},"toolDenialKind":"user-rejected"}`;
	auto handoff = repairInterruptedToolCallImpl([handoffAssistant, handoffResult],
		"mcp__cydo__Handoff", "HANDOFF RESULT");
	assert(handoff !is null
		&& parseJSON(handoff.lines[1])["toolUseResult"].str == "HANDOFF RESULT");
	assert(handoff.removedInterruptionUuid.length == 0);
	auto malformed = repairInterruptedToolCallImpl([assistant, rejected, "not json"],
		"mcp__cydo__SwitchMode", "RESULT");
	assert(malformed !is null && malformed.removedInterruptionUuid.length == 0);
	assert(repairInterruptedToolCallImpl([assistant, rejected],
		"mcp__cydo__Handoff", "RESULT") is null);
	assert(repairInterruptedToolCallImpl([`{"type":"user"}`],
		"mcp__cydo__SwitchMode", "RESULT") is null);
	assert(repairInterruptedToolCallImpl([assistant],
		"mcp__cydo__SwitchMode", "RESULT") is null);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : environment, execute;
	import cydo.runtime.config : PathMode, SandboxConfig;
	import cydo.runtime.launch.sandbox_resolver : resolveSandbox;
	import cydo.runtime.launch.types : AgentSandboxConfig;

	auto scratch = TestDir("cl");
	auto root = scratch.path;

	auto home = buildPath(root, "home");
	auto profileRoot = buildPath(root, "configured-claude-profile");
	auto executableDir = buildPath(root, "bin");
	auto executable = buildPath(executableDir, "claude");
	mkdirRecurse(home);
	mkdirRecurse(executableDir);
	write(executable, "#!/bin/sh\nexit 0\n");
	execute(["chmod", "+x", executable]);
	auto scopedEnvironment = ScopedEnv([
		"HOME": home,
		"PATH": executableDir,
	]);

	auto agent = new ClaudeCodeAgent;
	auto cydoDir = cydoBinaryDir();
	assert(cydoDir.length > 0);

	SandboxConfig global;
	global.paths = [
		executableDir: PathMode.rw,
		cydoDir: PathMode.always_rw,
	];
	global.env = [
		"CYDO_CLAUDE_BIN": executable,
		"PATH": executableDir,
		"CLAUDE_CONFIG_DIR": profileRoot,
	];
	auto executableMounts = executableMountPaths(resolveExecutablePath(executable, global.env));
	assert(executableMounts.length == 1);
	assert(executableMounts[0] == executableDir);
	AgentSandboxConfig agentSandbox;
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		agent.configureSandbox(paths, env, driverEnv);
	};
	agentSandbox.agentName = "claude";
	agentSandbox.workspaceName = "test";
	auto resolved = resolveSandbox(global, SandboxConfig.init, SandboxConfig.init,
		agentSandbox, "");

	auto executableView = resolved.paths.exact(executableDir).get;
	assert(executableView.declaration.get.mode == PathMode.rw);
	assert(executableView.effectiveMode == PathMode.rw);
	auto cydoView = resolved.paths.exact(cydoDir).get;
	assert(cydoView.declaration.get.mode == PathMode.always_rw);
	assert(cydoView.effectiveMode == PathMode.always_rw);

	// Native-history paths belong to the launch phase. configureSandbox only
	// keeps a configured profile selector in the child environment.
	assert(resolved.paths.exact(profileRoot).isNull);
	assert(resolved.paths.exact(buildPath(home, ".claude")).isNull);
	assert(resolved.paths.exact(buildPath(home, ".claude.json")).isNull);
	assert(resolved.paths.exact(buildPath(home, ".local", "share", "claude")).isNull);
	auto nativeRule = agent.nativeHistoryRule;
	assert(nativeRule.driver == AgentDriver.claude);
	assert(nativeRule.profileEnvName == "CLAUDE_CONFIG_DIR");
	assert(nativeRule.homeRelativeDefault == ".claude");
	assert(nativeRule.homeSupportRequirements.length == 2);
	assert(nativeRule.homeSupportRequirements[0].homeRelativePath == ".claude.json");
	assert(nativeRule.homeSupportRequirements[0].access == PathAccess.rw);
	assert(nativeRule.homeSupportRequirements[0].scope_
		== NativeProfileSupportScope.defaultProfileOnly);
	assert(nativeRule.homeSupportRequirements[1].homeRelativePath
		== ".local/share/claude");
	assert(nativeRule.homeSupportRequirements[1].access == PathAccess.ro);
	assert(nativeRule.homeSupportRequirements[1].scope_
		== NativeProfileSupportScope.always);
	assert(resolved.env["PATH"] == executableDir);
	assert(resolved.env["CLAUDE_CONFIG_DIR"] == profileRoot);
	assert(resolved.driverEnv == [
		EnvironmentEntry("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING", "1"),
		EnvironmentEntry("CLAUDE_CODE_STARTUP_FAILURE_RESULTS", "1"),
		EnvironmentEntry("CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", "0"),
	]);
	assert("ENABLE_CLAUDEAI_MCP_SERVERS" !in resolved.env);

	// With no configured PATH, Claude keeps its existing host-PATH defaulting.
	SandboxPaths defaultPaths;
	string[string] defaultEnv = ["CYDO_CLAUDE_BIN": executable];
	EnvironmentEntry[] driverEnv;
	agent.configureSandbox(defaultPaths, defaultEnv, driverEnv);
	assert(defaultEnv["PATH"] == executableDir);
	assert(("CLAUDE_CONFIG_DIR" in defaultEnv) is null);
	assert(defaultPaths.exact(buildPath(home, ".claude")).isNull);
	foreach (path; executableMounts)
		assert(defaultPaths.exact(path).get.effectiveMode == PathMode.ro);

	// Writable ancestors satisfy read visibility without producing a child mount.
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"claude test", "pre-existing host access");
	SandboxPaths ancestorPaths;
	auto executableParent = dirName(executableDir);
	ancestorPaths.require(executableParent, PathAccess.rw, origin);
	string[string] ancestorEnv = [
		"CYDO_CLAUDE_BIN": executable,
		"PATH": executableDir,
	];
	agent.configureSandbox(ancestorPaths, ancestorEnv, driverEnv);
	assert(ancestorPaths.exact(executableParent).get.effectiveMode == PathMode.rw);
	assert(ancestorPaths.exact(executableDir).isNull);
}

/// Claude may have changed its conversation, but CyDo could not follow the change.
class ClaudeRewindUnconfirmed : Exception
{
	this(string message, Exception cause = null)
	{
		super(message, __FILE__, __LINE__, cause);
	}
}

enum SendNowOutcome : string
{
	nothing_waiting = "nothing_waiting",
	delivering = "delivering",
	stopped = "stopped",
}

/// Claude Code session using stream-json protocol.
class ClaudeCodeSession : McpStatusSession, PlanUsageSource, PermissionPromptSession, AgentDialogSession, LiveSwitchSession
{
	mixin OpenedModelReport;

	private TokenUsageSink tokenUsageSink_;
	private string togglePersistence_;
	private void delegate() mcpStatusChanged_;
	private string lastRequestedEffort_;
	private AgentProcess process;
	private string nativeSessionId_;
	private string resumeSessionId_;
	private string preInitMirrorSessionId_;
	private string[] preInitMirrorRows_;
	private void delegate(string sessionId) nativeSessionStartedHandler_;
	private void delegate(string sessionId) nativeSessionPersistedHandler_;
	private bool nativeSessionPersisted_;
	private void delegate(string sessionId, string cwd) historyPathRegistrar_;
	private void delegate(TranslatedEvent) outputHandler;
	private void delegate(string line) stderrHandler;
	private void delegate(int status) exitHandler;
	private Promise!string delegate(PermissionPrompt, PermissionEscalation) permissionRequestHandler_;
	private ToolCallRuling delegate(ToolPermissionRequest) preToolUseHandler_;
	private void delegate(string toolUseId) permissionRequestWithdrawnHandler_;
	private static struct PendingPermissionRequest
	{
		string toolUseId;
		/// The CLI's request line, the source of the call's permission stages.
		string rawLine;
	}
	/// can_use_tool requests the CLI still awaits an answer to, by request_id.
	private PendingPermissionRequest[string] pendingPermissionRequests_;
	/// Permission requests (can_use_tool and policy hook_callback) we have
	/// answered and the CLI has yet to take the answer to:
	/// request_id → tool_use_id. The CLI echoes each answer it takes (we
	/// run it with --replay-user-messages).
	private string[string] answeredPermissionRequests_;
	private struct PendingElicitation
	{
		string server;
		/// Set for URL requests that name one.
		string elicitationId;
	}
	/// MCP elicitations shown as dialogs that the CLI awaits an answer to, by
	/// request_id.
	private PendingElicitation[string] pendingElicitations_;
	private enum AnsweredElicitation
	{
		neverShown,
		/// Its dialog is open until the CLI takes the answer.
		shown,
		/// Its dialog was settled when End answered it.
		settled,
	}
	/// Elicitations we have answered and the CLI has yet to echo, by request_id.
	private AnsweredElicitation[string] answeredElicitations_;
	/// Set once End asks to cancel dialogs: later requests are cancelled too.
	private bool elicitationsEnding_;
	private void delegate(AgentDialog) dialogRequested_;
	private void delegate(string id) dialogSettled_;
	/// User messages (by the UUID we sent them with) the CLI has started
	/// processing and not yet finished, per its `command_lifecycle` reports.
	/// A message replayed while another is in progress was absorbed into
	/// that turn as steering.
	private bool[string] startedCommands_;
	/// User messages written to the CLI and not yet started or withdrawn.
	private bool[string] queuedCommands_;
	/// UUIDs written to stdin whose queued report has not arrived.
	private bool[string] unacknowledgedWrites_;
	private bool turnRunning_;
	private Promise!ModelSpec modelSwitch_;
	private ModelSpec modelSwitchSelection_;
	private string modelSwitchPreviousEffort_;
	private bool modelFallbackDuringSwitch_;

	private struct UserLine
	{
		string line, uuid;
	}

	private struct HeldMessage
	{
		UserLine input;
		Promise!AgentSubmissionReceipt receipt;
	}

	private HeldMessage[] heldMessages_;
	/// Control requests we sent and await the CLI's answer to, by request_id.
	private static class ClaudeControlClosed : Exception
	{
		this()
		{
			super("Claude exited before answering");
		}
	}

	private alias ControlResponseHandler = void delegate(string rawLine, string subtype, JSONFragment response, string error);

	private alias ControlResponsePromise = Promise!OwnedJSONFragment;
	static assert(isOwnedJson!(PromiseValue!ControlResponsePromise));

	private struct PendingControlRequest
	{
		ControlResponsePromise promise;
		string refusal;
		ControlResponseHandler handle;
		void delegate(string) onReply;
	}

	static foreach (field; FieldNameTuple!PendingControlRequest)
		static if (field != "promise" && field != "handle" && field != "onReply")
			static assert(isOwnedJson!(typeof(__traits(getMember, PendingControlRequest.init, field))));

	private PendingControlRequest[string] pendingControlRequests_;
	private struct PendingRewind
	{
		string requestId;
		string target;
		void delegate(string) atMarker;
		ControlResponsePromise promise;
		bool answered;
	}

	private bool nativeUndoHeld_;
	static foreach (field; FieldNameTuple!PendingRewind)
		static if (field != "promise" && field != "atMarker")
			static assert(isOwnedJson!(typeof(__traits(getMember, PendingRewind.init, field))));

	private PendingRewind rewind_;
	private Promise!void initialized_;
	private string initializeRequestId_;
	private bool controlInitialized, nativeStartupComplete;
	private TranslatedEvent[] startupModelMetadata_;
	private @property bool pauseReady() const
	{
		return controlInitialized && (nativeStartupComplete || resumeSessionId_.length > 0);
	}

	/// Whether this CLI version supports in-process `rewind_conversation`.
	/// Unknown until the version is known and, for an unseen version, the
	/// capability probe answered.
	private Nullable!bool rewindSupported_;
	private Promise!bool rewindProbe_;
	private bool sendNowAdvertised_;
	@property bool supportsSendNow() const { return sendNowAdvertised_; }
	private void delegate() idleOperationsChangedHandler_;
	private void delegate(string uuid, string rawLine) submissionQueuedHandler_;
	private void delegate(string uuid, string rawLine) submissionCompletedHandler_;
	private void delegate(const(string)[]) transcriptRowsHandler_;
	private struct SubagentRuns
	{
		ResourceDiscovery current;
		bool[string] seenRunIds;
		string[] pendingRows;
	}
	private SubagentRuns[string] subagentRuns_;
	/// Probe outcomes by CLI version, shared by all sessions of this process.
	package(cydo) static bool[string] rewindSupportByVersion_;

	// Stateful translation: track active content blocks per index.
	private string[] activeItemIds_;   // index → item_id for current turn
	private string currentMessageId_;
	private string[] activeItemTypes_; // index → "text", "thinking", "tool_use"
	private string[] activeToolInputDeltas_;
	private OwnedJSONFragment[] activeInitialToolInputs_;
	static assert(isOwnedJson!(typeof(activeInitialToolInputs_[0])));
	/// What an assistant frame says about a streamed block, held until the
	/// block's content_block_stop (the frame arrives just before it).
	private static struct BlockCompletion
	{
		OwnedJSONFragment extras;
		bool isNarration;
	}
	static assert(isOwnedJson!BlockCompletion);

	private struct CompleteMessage
	{
		string id;
		int blockCount;
		bool synthetic;
	}
	private CompleteMessage completeMessage_;

	private void stopCompleteMessage()
	{
		import cydo.protocol : TurnStopEvent;
		TurnStopEvent stop;
		stop.uuid = completeMessage_.id;
		stop.api_block_count = completeMessage_.synthetic ? 0 : completeMessage_.blockCount;
		completeMessage_ = CompleteMessage.init;
		emitEvent(TranslatedEvent(toJson(stop), null));
	}

	private BlockCompletion[string] blockCompletions_; // item_id → from assistant event
	private AbsTime lineReceiptTs_;    // receipt time captured at start of each live line
	/// The background tasks (commands, monitors, agents) the CLI reports as
	/// live, per its latest `background_tasks_changed`.
	private BackgroundWork[] liveBackgroundTasks_;
	private bool turnProcessing_;
	private string executablePath_;
	private string agentName_;

	private static string[] buildSessionArgs(string executablePath, string resumeSessionId,
		string mcpConfigPath, SessionConfig config)
	{
		string[] claudeArgs = [
			executablePath.length > 0 ? executablePath : "claude",
			"-p",
			"--input-format", "stream-json",
			"--output-format", "stream-json",
			"--verbose",
			"--include-partial-messages",
			"--replay-user-messages",
			// Opt back into thinking content on Opus 4.7 (omitted by default since 4.7).
			"--thinking-display", "summarized",
			"--settings", `{"fileCheckpointingEnabled": true}`,
			// Hidden SDK flag providing live persisted rows, covered by the unittest canary.
			"--session-mirror",
		];

		// The permission policy rules on every tool call first, through a
		// PreToolUse hook (registerPreToolUseHook). Outside auto mode the hook
		// always answers, so the default mode runs what the policy allows;
		// auto mode has its classifier judge what the policy leaves to it.
		// `stdio` makes the CLI ask over the control channel (can_use_tool
		// control requests, answered by onToolPermissionRequest) about what
		// remains: the policy's "ask", the classifier's referrals, and calls
		// its own safety checks flag, which a hook "allow" does not override.
		// (Not bypass mode: there, a hook "ask" on a call a safety check also
		// flags, e.g. a write into .claude/, is dropped and the call runs.)
		if (config.permissions.autoMode)
			claudeArgs ~= ["--permission-mode", "auto"];
		claudeArgs ~= ["--permission-prompt-tool", "stdio"];

		// A task writes its notes and output to its task directory and reads
		// other tasks' directories (its children's plans and outputs), all
		// under the tasks directory. By default it is under CyDo's data directory
		// outside the project, and it may be reached through a symlink. The CLI has a person confirm any
		// write whose target, as spelled or fully resolved, lies outside its
		// working directories, and a hook "allow" does not override that. A
		// shell command counts as a write for all its paths, so `cp` from a
		// child's directory is one too. The CLI counts each working directory
		// both as given and resolved, but drops an --add-dir that, as spelled,
		// already lies inside one. So pass both spellings: the resolved one
		// covers the tasks directory when the cwd is the project, the given
		// one when the cwd is a worktree inside a task directory.
		if (config.tasksDir.length > 0)
			claudeArgs ~= ["--add-dir", config.tasksDir,
				"--add-dir", config.tasksDir.realPath];

		if (mcpConfigPath !is null)
			claudeArgs ~= ["--mcp-config", mcpConfigPath];

		if (resumeSessionId.length > 0)
			claudeArgs ~= ["--resume", resumeSessionId];

		if (config.model.length > 0)
			claudeArgs ~= ["--model", config.model];

		// Passed through verbatim; `claude` owns the accepted value set.
		if (config.effort.length > 0)
			claudeArgs ~= ["--effort", config.effort];

		if (config.appendSystemPrompt.length > 0)
			claudeArgs ~= [
				"--append-system-prompt", config.appendSystemPrompt,
				"--system-prompt-snapshot", "off",
			];

		import std.array : join;

		auto disallowed = disallowedTools(config.allowNativeSubagents,
			config.allowScheduledWakeups);
		claudeArgs ~= ["--disallowedTools", disallowed.join(",")];

		return claudeArgs;
	}

	unittest
	{
		import std.algorithm : canFind, countUntil;

		SessionConfig config; // .init: no model, no effort, no cmdPrefix
		auto args = buildSessionArgs("claude", null, null, config);
		assert(args.canFind("--session-mirror"));
		assert(!args.canFind("--model"));
		assert(!args.canFind("--effort"));

		auto withBoth = config;
		withBoth.model = "opus";
		withBoth.effort = "xhigh";
		auto bothArgs = buildSessionArgs("claude", null, null, withBoth);
		auto modelIdx = bothArgs.countUntil("--model");
		assert(modelIdx >= 0 && bothArgs[modelIdx + 1] == "opus");
		auto effortIdx = bothArgs.countUntil("--effort");
		assert(effortIdx >= 0 && bothArgs[effortIdx + 1] == "xhigh");

		assert(args[0] == "claude");
	}

	unittest
	{
		import std.algorithm : canFind;

		assert(!buildSessionArgs("claude", "", null, SessionConfig.init)
			.canFind("--resume"));
	}

	unittest
	{
		import std.algorithm : canFind;
		import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir;
		import std.path : buildPath;

		auto scratch = TestDir("cl");
		auto root = scratch.path;
		auto physical = buildPath(root, "volume", "tasks");
		mkdirRecurse(physical);
		mkdirRecurse(buildPath(root, "project", ".cydo"));
		symlink(physical, buildPath(root, "project", ".cydo", "tasks"));

		SessionConfig config;
		config.tasksDir = buildPath(root, "project", ".cydo", "tasks");
		auto args = buildSessionArgs("claude", null, null, config);
		assert(args.canFind(["--add-dir", config.tasksDir]));
		assert(args.canFind(["--add-dir", physical]));

		assert(!buildSessionArgs("claude", null, null, SessionConfig.init)
			.canFind("--add-dir"));
	}

	version (unittest)
	this(SessionConfig config, string resumeSessionId)
	{
		agentName_ = config.agentName;
		resumeSessionId_ = resumeSessionId;
	}

	version (unittest)
	this(string executablePath, string resumeSessionId = null, string[] wrapperPrefix = null,
		string mcpConfigPath = null, SessionConfig config = SessionConfig.init,
		void delegate(string sessionId, string cwd) historyPathRegistrar = null,
		string memoryScopeSlice = null)
	{
		this(executablePath, resumeSessionId, testLaunch(wrapper: wrapperPrefix).launch, mcpConfigPath, config,
			historyPathRegistrar, memoryScopeSlice);
	}

	this(string executablePath, string resumeSessionId, ProcessLaunch launch,
		string mcpConfigPath, SessionConfig config,
		void delegate(string sessionId, string cwd) historyPathRegistrar, string memoryScopeSlice,
		TokenUsageSink tokenUsageSink = null)
	{
		tokenUsageSink_ = tokenUsageSink;
		executablePath_ = executablePath;
		agentName_ = config.agentName;
		historyPathRegistrar_ = historyPathRegistrar;
		import std.path : buildPath;
		const profile = launch.nativeHistoryProfile;
		auto stateRoot = profile.rootFromEnv ? profile.root : dirName(profile.root);
		togglePersistence_ = "Enable/Disable is saved in " ~ buildPath(stateRoot, ".claude.json")
			~ " for " ~ launch.workDir ~ " (projects → disabledMcpServers) and applies to every "
			~ "Claude Code session started in this directory, including the Claude CLI.";
		lastRequestedEffort_ = normalizeClaudeEffort(config.effort);
		resumeSessionId_ = resumeSessionId;

		auto args = buildSessionArgs(executablePath, resumeSessionId, mcpConfigPath, config);
		process = new AgentProcess(SpawnInvocation.forTask(launch, args, TaskSpawnOptions(memoryScopeSlice: memoryScopeSlice)),
			logName: "claude");
		process.onStateChanged = &notifyPublishedStateChanged;

		process.onInputClosed = () { inputStateObserver_.announce(inputState, modelChangeAdmissible()); };
		process.onEnding = (ProcessEnding cause, string reason) {
			final switch (cause)
			{
			case ProcessEnding.transportLost: observeProcessEnding(EndingCause.lost, "lost contact with Claude"); break;
			case ProcessEnding.reaped: observeProcessEnding(EndingCause.exited, "Claude exited"); break;
			}
		};
		process.onStdoutLine = (string line) {
			translateLiveLine(line);
		};

		process.onStdoutClosed = () {
			if (initializeRequestId_ !is null)
			{
				auto error = new ClaudeControlClosed;
				if (auto pending = initializeRequestId_ in pendingControlRequests_)
				{
					auto promise = pending.promise;
					pendingControlRequests_.remove(initializeRequestId_);
					promise.reject(error);
				}
				initializeRequestId_ = null;
			}
			settleStartupEnding();
			if (rewind_.answered)
				finishRewind(new ClaudeRewindUnconfirmed("Claude exited before mirroring its rewind marker"));
			else if (rewind_.promise !is null)
				finishRewind(new Exception("Claude exited before answering"));
		};

		process.onStderrLine = (string line) {
			if (stderrHandler)
				stderrHandler(line);
		};

		process.onExit = (int status) {
			assert(ending_.begun);
			withdrawPendingPermissionRequests();
			withdrawElicitations();
			rejectHeldMessages(new Exception("Claude exited before the message was sent"));
			updateTurnState(() {
				startedCommands_ = null;
				queuedCommands_ = null;
				unacknowledgedWrites_ = null;
				turnRunning_ = false;
			});
			auto unanswered = pendingControlRequests_;
			pendingControlRequests_ = null;
			foreach (_, request; unanswered)
				if (request.promise !is null)
					request.promise.reject(new ClaudeControlClosed);
			resolvePendingSubagentRows();
			if (exitHandler)
				exitHandler(status);
		};

		process.onLineHandlerError = (string source, Exception e) {
			reportLineHandlerError(source, e);
		};

		import cydo.foundation.platform.process : processEnvironmentKey;
		auto childEnv = launch.childEnvironment;
		childModelEnv_ = launch.replacesEnvironment
			? childEnv.get(processEnvironmentKey(childEnv, "ANTHROPIC_MODEL"), null)
			: effectiveEnvValue(childEnv, "ANTHROPIC_MODEL");
		registerPreToolUseHook(config.model);
	}

	/// Have the CLI consult the permission policy (onPreToolUse) before each
	/// tool call, ahead of its own checks and its auto mode classifier. A
	/// hook is the only decision point that precedes them.
	private void registerPreToolUseHook(string launchModel)
	{
		import std.uuid : randomUUID;

		static struct Matcher
		{
			string[] hookCallbackIds;
			// A failed answer blocks the call rather than letting it run.
			string onFailure;
		}
		static struct Hooks { Matcher[] PreToolUse; }
		static struct Request { string subtype; Hooks hooks; }
		@JSONPartial static struct Model { string value, resolvedModel; }
		@JSONPartial static struct InitializeResponse { @JSONOptional Model[] models; }
		const selectDefault = resumeSessionId_.length && !launchModel.length;
		if (selectDefault)
			modelSwitch_ = new Promise!ModelSpec;

		void defaultResolutionFailed(Exception error)
		{
			rejectHeldMessages(error);
			recordInitializeRefusal(error, "Claude could not resolve the profile default: ");
			throw error;
		}

		void opened(string model, NativeModelRefusal refusal)
		{
			import std.exception : collectException;

			if (ending_.begun || inputClosed)
				return;
			const wasReady = pauseReady;
			reportOpenedModel(model, lastRequestedEffort_, refusal);
			auto held = heldMessages_;
			heldMessages_ = null;
			modelSwitch_ = null;
			foreach (message; held)
				if (auto failure = collectException(writeUserLine(message.input)))
					message.receipt.reject(failure);
				else
					message.receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
			controlInitialized = true;
			notifyInputState();
			if (!wasReady && pauseReady)
				process.whenLaunchSettled(&notifyPublishedStateChanged);
			if (betweenTurns() && !turnProcessing_)
				requestContextUsage();
		}

		initializeRequestId_ = randomUUID().toString();
		initialized_ = sendControlRequest(Request("initialize",
			Hooks([Matcher([preToolUseCallbackId], "block")])), requestId: initializeRequestId_)
			.then((OwnedJSONFragment response) {
				if (ending_.begun || inputClosed)
					return resolve();
				InitializeResponse catalog;
				try
				{
					catalog = jsonParse!InitializeResponse(response.json);
					foreach (model; catalog.models)
						profileModelIds_[model.value] = model.resolvedModel;
					enforce(profileModelIds_.get("default", null).length,
						"Claude initialize did not report a resolved default model");
				}
				catch (Exception error)
					defaultResolutionFailed(error);
				if (!selectDefault)
				{
					opened(launchModel, NativeModelRefusal.init);
					return resolve();
				}
				return selectProfileDefault(true).then((DefaultSelection selection) {
					opened(selection.restored, selection.refusal);
				}, &defaultResolutionFailed);
			});
		initialized_.then(() {}, (Exception) {}).ignoreResult();
	}

	private void recordInitializeRefusal(Exception error,
		string context = "Claude did not register the permission policy hook: ")
	{
		if (ending_.begun || !process.canKill)
			return;
		startupFailure_ = context ~ error.msg;
		beginEnding(EndingCause.startupFailed, startupFailure_);
		reportLineHandlerError("initialize response", new Exception(startupFailure_));
	}

	private void delegate(PlanUsageReport) planUsageHandler_;
	private void delegate(string) planUsageRejectedHandler_;

	@property void onPlanUsageRejected(void delegate(string) callback)
	{
		planUsageRejectedHandler_ = callback;
	}

	@property void onPlanUsage(void delegate(PlanUsageReport) callback)
	{
		planUsageHandler_ = callback;
	}

	@property string planUsageUnsupportedReason() { return null; }

	@property bool planUsageAvailable()
	{
		return alive && !inputClosed && !process.frozen;
	}

	Promise!PlanUsageReport requestPlanUsage()
	{
		static struct Request
		{
			string subtype;
			bool skip_behaviors;
			bool detached;
		}
		enum closedMessage = "Claude session closed before requesting plan usage";
		if (!planUsageAvailable)
			return reject!(PlanUsageReport, Exception)(new PlanUsageSourceClosed(closedMessage));

		return initialized_.then(() {
			if (!alive || inputClosed)
				return reject!(OwnedJSONFragment, Exception)(new PlanUsageSourceClosed(closedMessage));
			return sendControlRequest(Request("get_usage", true, true));
		})
			.then((OwnedJSONFragment fragment) => toPlanUsageReport(parseClaudeUsageReport(fragment.json)),
				delegate PlanUsageReport(Exception error) {
					if (cast(ClaudeControlClosed) error !is null)
						throw new PlanUsageSourceClosed(error.msg);
					throw error;
				});
	}

	@property string reservedMcpServerName() { return claudeReservedMcpServerName; }
	@property string mcpTogglePersistence() { return togglePersistence_; }
	@property void onMcpStatusChanged(void delegate() callback) { mcpStatusChanged_ = callback; }

	Promise!McpStatusReply mcpStatus()
	{
		static struct Request { string subtype; }
		return initialized_.then(() => sendControlRequest(Request("mcp_status"), null))
			.then((OwnedJSONFragment response) => parseClaudeMcpStatus(response));
	}

	Promise!void mcpReconnect(string name)
	{
		assert(name != reservedMcpServerName);
		static struct Request { string subtype, serverName; }
		return initialized_.then(() => sendControlRequest(Request("mcp_reconnect", name), null))
			.then((OwnedJSONFragment) {});
	}

	Promise!void mcpToggle(string name, bool enabled)
	{
		assert(name != reservedMcpServerName);
		static struct Request { string subtype, serverName; bool enabled; }
		return initialized_.then(() => sendControlRequest(Request("mcp_toggle", name, enabled), null))
			.then((OwnedJSONFragment) {});
	}

	private enum preToolUseCallbackId = "cydo-permission-policy";

	/// Surface a contained line-handler fault on the task it belongs to.
	/// The session keeps running: the agent process is unaffected by CyDo
	/// failing to translate one of its lines, and the rest of the turn is
	/// still worth showing.
	private void reportLineHandlerError(string source, Exception e)
	{
		import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;

		TaskDiagnosticEvent ev;
		ev.severity = TaskDiagnosticSeverity.error;
		ev.subject = "CyDo error";
		ev.body = "Failed to process agent " ~ source ~ ": " ~ e.msg;
		auto row = TranslatedEvent(toJson(ev), null);
		row.retainAcrossReload = true;
		emitEvent(row);
	}

	/// Send a user message formatted as Claude stream-json input.
	/// correlationId is accepted for interface compatibility but not used:
	/// The CLI acknowledges the write through command_lifecycle queued,
	/// which is reported separately through onSubmissionQueued.
	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		return submitUserMessage(content, nativeSubmissionUuid, source, true);
	}

	Promise!AgentSubmissionReceipt sendCompactCommand(const(ContentBlock)[] content,
		string nativeSubmissionUuid)
	{
		return submitUserMessage(content, nativeSubmissionUuid, MessageSource.user, false);
	}

	private Promise!AgentSubmissionReceipt submitUserMessage(const(ContentBlock)[] content,
		string nativeSubmissionUuid, MessageSource source, bool textNotTyped)
	{
		try
		{
			auto input = serializeClaudeInput(content, nativeSubmissionUuid, source, textNotTyped);
			if (modelSwitch_ !is null)
			{
				auto receipt = new Promise!AgentSubmissionReceipt;
				heldMessages_ ~= HeldMessage(input, receipt);
				return receipt;
			}
			writeUserLine(input);
		}
		catch (Exception e)
			return reject!AgentSubmissionReceipt(e);
		return resolve(AgentSubmissionReceipt.localEnqueued);
	}

	private static UserLine serializeClaudeInput(const(ContentBlock)[] content,
		string nativeSubmissionUuid, MessageSource source, bool textNotTyped = true)
	{
		import std.uuid : UUID, randomUUID;
		JSONFragment claudeContent;
		if (content.length == 1 && content[0].type == "text")
			claudeContent = JSONFragment(toJson(content[0].text));
		else
			claudeContent = buildClaudeContentBlocks(content);
		auto inputUuid = nativeSubmissionUuid.length > 0
			? nativeSubmissionUuid : randomUUID().toString();
		if (nativeSubmissionUuid.length > 0)
			enforce(!UUID(nativeSubmissionUuid).empty,
				"Claude submission UUID must not be nil");
		// The CLI treats a message without an origin as unattributed; one
		// stamped "human" counts as the person's (and is recorded so in the
		// session file).
		ClaudeInputOrigin origin;
		final switch (source)
		{
			case MessageSource.harness:
				break;
			case MessageSource.user:
				origin.kind = "human";
				break;
		}
		return UserLine(toJson(ClaudeInput("user", inputUuid,
			ClaudeInputMessage("user", claudeContent), "default", Nullable!string.init, origin, textNotTyped)), inputUuid);
	}

	private void writeUserLine(UserLine input)
	{
		process.sendMessage(input.line);
		unacknowledgedWrites_[input.uuid] = true;
		turnProcessing_ = true;
		updateTurnState(() { queuedCommands_[input.uuid] = true; });
	}

	unittest
	{
		import std.algorithm : canFind;

		enum uuid = "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b";
		auto typed = serializeClaudeInput([ContentBlock("text", "hi")], uuid, MessageSource.user).line;
		assert(typed.canFind(`"origin":{"kind":"human"}`), typed);
		assert(typed.canFind(`"text_not_typed":true`), typed);
		assert(typed.canFind(`"session_id":"default","parent_tool_use_id":null,"origin"`), typed);
		auto harness = serializeClaudeInput([ContentBlock("text", "hi")], uuid, MessageSource.harness).line;
		assert(!harness.canFind(`"origin"`), harness);
		assert(harness.canFind(`"text_not_typed":true`), harness);
		auto compact = serializeClaudeInput([ContentBlock("text", "/compact")], uuid,
			MessageSource.user, false).line;
		assert(!compact.canFind(`"text_not_typed"`), compact);
		assert(compact.canFind(`"origin":{"kind":"human"}`), compact);
	}

	void invalidatePendingSubmittedMessages()
	{
		rejectHeldMessages(new SubmissionHistoryCancelled(
			"Claude message submission was invalidated"));
	}

	private void rejectHeldMessages(Exception failure)
	{
		auto held = heldMessages_;
		heldMessages_ = null;
		foreach (message; held)
			message.receipt.reject(failure);
	}

	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.accepts; }

	/// Send a protocol-level interrupt via stdin (control_request with subtype "interrupt").
	/// This tells Claude Code to cancel the current turn gracefully without killing the process.
	void interrupt()
	{
		if (inputClosed)
			return;
		import std.uuid : randomUUID;
		ClaudeControlRequest req;
		req.request_id = randomUUID().toString();
		req.request.subtype = "interrupt";
		process.sendMessage(toJson(req));
	}

	bool kill()
	{
		if (!process.kill())
			return false;
		beginEnding(EndingCause.requested, "killing Claude session");
		return true;
	}

	void end(EndMode mode)
	{
		process.thawForEnd();
		import std.uuid : randomUUID;
		if (mode == EndMode.terminate)
			process.terminate();
		else if (!inputClosed && (!ending_.begun || ending_.cause == EndingCause.startupFailed))
		{
			// The CLI sends no cancel frame for these once its stdin closes.
			cancelElicitations();
			if (mode == EndMode.cancelTurn && turnProcessing_)
				interrupt();
			foreach (work; liveBackgroundTasks_)
			{
				if (inputClosed)
					break;
				ClaudeControlRequest request;
				request.request_id = randomUUID().toString();
				request.request.subtype = "stop_task";
				request.request.task_id = work.id;
				process.sendMessage(toJson(request));
			}
		}
		process.closeInput();
		beginEnding(EndingCause.requested, "ending Claude session");
	}

	private SessionEnding ending_;
	private StartupEndingHold startupEnding_;
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }

	private void observeProcessEnding(EndingCause cause, string reason)
	{
		if (startupEnding_.hold(cause, reason))
			beginEnding(cause, reason);
	}

	private void settleStartupEnding()
	{
		auto held = startupEnding_.settle();
		if (!held.isNull)
			beginEnding(held.get.cause, held.get.reason);
	}

	void beginEnding(EndingCause cause, string reason)
	{
		startupEnding_.discard();
		if (ending_.begin(cause))
		{
			scope (exit) notifyInputState();
			withdrawPendingPermissionRequests();
			ending_.notify(reason);
		}
	}

	@property string pauseUnavailable() const
	{
		return pauseReady ? process.pauseUnavailable : "Task is starting";
	}

	void signalScopeKill()
	{
		process.signalScopeKill();
	}
	void setFrozen(bool frozen) { process.setFrozen(frozen); }
	@property bool frozen() const { return process.frozen; }
	@property void onHeldReaped(void delegate() callback) { process.onHeldReaped = callback; }

	@property bool canKill() const { return process.canKill; }
	@property void onReaped(void delegate() callback) { process.onReaped = callback; }
	@property string killScope() const { return "SIGKILL the Claude process"; }

	@property void onNativeSessionStarted(void delegate(string sessionId) callback)
	{
		nativeSessionStartedHandler_ = callback;
		if (nativeSessionId_ !is null && nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(nativeSessionId_);
	}

	private void validateNativeSessionId(string sessionId)
	{
		enforce(sessionId.length > 0,
			"Claude session initialization did not provide a native session ID");
		enforce(resumeSessionId_.length == 0 || sessionId == resumeSessionId_,
			"Claude resumed under a different native session ID");
		enforce(preInitMirrorSessionId_ is null || sessionId == preInitMirrorSessionId_,
			"Claude session init disagrees with the pre-init transcript mirror session ID");
		enforce(nativeSessionId_ is null || nativeSessionId_ == sessionId,
			"Claude session reported conflicting native session IDs");
	}

	private void notifyNativeSessionStarted(string sessionId, string cwd)
	{
		// Registration makes the history path available to the callback.
		if (historyPathRegistrar_)
			historyPathRegistrar_(sessionId, cwd);
		if (nativeSessionId_ !is null)
			return;
		nativeSessionId_ = sessionId;
		preInitMirrorSessionId_ = null;
		if (nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(sessionId);
		auto rows = preInitMirrorRows_;
		preInitMirrorRows_ = null;
		if (rows.length)
		{
			enforce(transcriptRowsHandler_ !is null, "Claude main transcript mirror requires a row handler");
			transcriptRowsHandler_(rows);
		}
	}

	mixin ResourceSessionCallbacks;

	@property void onOutput(void delegate(TranslatedEvent) dg)
	{
		outputHandler = dg;
	}

	private string lastPluginErrors_, lastPluginWarnings_;
	private string startupFailure_;
	private TranslatedEvent startupFailureResult_;
	@property bool startupSettled() { return controlInitialized && nativeStartupComplete; }
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return startupFailureResult_; }
	@property Nullable!ExecFailure execFailure() { return process.execFailure; }
	@property void onNativeSessionPersisted(void delegate(string sessionId) callback)
	{
		nativeSessionPersistedHandler_ = callback;
		if (nativeSessionPersisted_ && callback)
			callback(nativeSessionId_);
	}

	private void notifyNativeSessionPersisted()
	{
		if (nativeSessionPersisted_)
			return;
		nativeSessionPersisted_ = true;
		if (nativeSessionPersistedHandler_)
			nativeSessionPersistedHandler_(nativeSessionId_);
	}
	@property Nullable!MemoryKill memoryKill() { return process.memoryKill; }

	@property void onStderr(void delegate(string line) dg)
	{
		stderrHandler = dg;
	}

	@property void onExit(void delegate(int status) dg)
	{
		exitHandler = dg;
	}

	/// Claude cancels individual MCP requests. Tool calls can outlive its turns.
	@property void onToolCallsAbandoned(void delegate() dg) {}

	/// Callback: the CLI asks whether a tool call may run, after the
	/// policy's ruling (onPreToolUse) left it open. Fulfil with the decision
	/// payload: `{"behavior":"allow","updatedInput":{…}}` or
	/// `{"behavior":"deny","message":"…"}`.
	@property void onToolPermissionRequest(
		Promise!string delegate(PermissionPrompt, PermissionEscalation) dg)
	{
		permissionRequestHandler_ = dg;
	}

	/// Callback: the CLI no longer awaits the decision for this tool call
	/// (e.g. the turn was interrupted while the prompt was pending).
	@property void onToolPermissionRequestWithdrawn(void delegate(string toolUseId) dg)
	{
		permissionRequestWithdrawnHandler_ = dg;
	}

	/// Callback: rule on a tool call before the CLI's own permission checks
	/// (and its auto mode classifier) run.
	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) dg)
	{
		preToolUseHandler_ = dg;
	}

	@property bool toolCallsSurviveStdinClose() { return true; }
	private LiveSwitchStateObserver inputStateObserver_;
	@property InputState inputState()
	{
		if (!controlInitialized)
			return InputState.starting;
		return ending_.begun || inputClosed || modelSwitch_ !is null ? InputState.busy : InputState.ready;
	}

	@property InputState publishedInputState() { return inputStateObserver_.published; }

	private bool modelChangeAdmissible() { return controlInitialized && idle && !nativeUndoHeld_ && rewind_.promise is null; }
	@property bool modelChangeReady() { return inputStateObserver_.checked(modelChangeAdmissible()); }
	@property void onModelChangeReady(void delegate() callback) { inputStateObserver_.onModelChangeReady = callback; }

	@property void onPublishedStateChanged(void delegate() callback)
	{
		publishedStateChanged_ = callback;
		inputStateObserver_.bind(inputState, modelChangeAdmissible(), callback);
	}

	private void notifyInputState()
	{
		inputStateObserver_.update(inputState, modelChangeAdmissible());
	}

	@property bool inputClosed() { return process.inputClosed; }

	private void delegate() publishedStateChanged_;


	private void notifyPublishedStateChanged()
	{
		if (publishedStateChanged_)
			publishedStateChanged_();
	}

	@property bool alive()
	{
		return !process.exited;
	}

	@property bool backgroundWorkObservable() { return true; }
	@property bool toolCallWaitUnbounded() { return true; }
	@property const(BackgroundWork)[] backgroundWork()
	{
		return liveBackgroundTasks_;
	}

	/// A `control_request` the CLI sent to us. CyDo handles permission prompts,
	/// the permission policy hook and MCP elicitations; any other subtype is
	/// refused.
	private void handleCliControlRequest(string rawLine)
	{
		if (inputClosed)
			return;
		@JSONPartial static struct Request
		{
			string subtype;
			@JSONOptional string tool_name;
			@JSONOptional string tool_use_id;
			@JSONOptional JSONFragment input;
			@JSONOptional string callback_id;
			@JSONOptional string decision_reason_type;
			@JSONOptional string decision_reason;
		}
		@JSONPartial static struct Envelope { string request_id; Request request; }
		auto envelope = jsonParse!Envelope(rawLine);
		enforce(envelope.request_id.length > 0,
			"Claude control request carries no request_id");

		if (ending_.begun)
		{
			enum reason = "Claude session is ending";
			if (envelope.request.subtype == "can_use_tool")
			{
				import cydo.domain.policy.permissions : makePermissionDenyJson;
				sendControlResponse(ClaudeControlResponse.success(envelope.request_id,
					JSONFragment(makePermissionDenyJson(reason))));
			}
			else if (envelope.request.subtype == "elicitation")
				answerElicitation(envelope.request_id,
					AgentDialogOutcome(AgentDialogResult.cancelled), AnsweredElicitation.neverShown);
			else
				sendControlResponse(ClaudeControlResponse.error(envelope.request_id, reason));
			return;
		}

		if (envelope.request.subtype == "elicitation")
		{
			handleElicitation(envelope.request_id, rawLine);
			return;
		}

		if (envelope.request.subtype == "hook_callback")
		{
			enforce(envelope.request.callback_id == preToolUseCallbackId,
				"Claude invoked an unknown hook callback: " ~ envelope.request.callback_id);
			auto input = parsePreToolUseHookInput(envelope.request.input);
			answerPermissionRequest(envelope.request_id, input.tool_use_id,
				answerPreToolUseHook(input));
			return;
		}

		if (envelope.request.subtype != "can_use_tool")
		{
			import cydo.protocol : makeUnrecognizedEvent;
			emitEvent(TranslatedEvent(makeUnrecognizedEvent(
				"control_request subtype: " ~ envelope.request.subtype), rawLine));
			sendControlResponse(ClaudeControlResponse.error(envelope.request_id,
				"Unsupported control request subtype: " ~ envelope.request.subtype));
			return;
		}

		enforce(envelope.request.tool_use_id.length > 0,
			"Claude can_use_tool request carries no tool_use_id");
		assert(permissionRequestHandler_ !is null,
			"Claude asked for a tool permission, but no permission handler is attached");
		auto requestId = envelope.request_id;
		assert(requestId !in pendingPermissionRequests_,
			"Claude repeated a pending can_use_tool request_id");
		pendingPermissionRequests_[requestId] = PendingPermissionRequest(
			envelope.request.tool_use_id, rawLine);
		emitPermissionStage(envelope.request.tool_use_id, ItemPermissionStage.asked,
			rawLine);
		// With the policy hook answering first, the CLI is left three reasons
		// to ask: the hook said "ask", the classifier defers to a person, or
		// one of its own safety checks (dangerous removals, sensitive files,
		// …) flags the call.
		PermissionEscalation escalation;
		switch (envelope.request.decision_reason_type)
		{
			case "hook":       escalation = PermissionEscalation.policyAsk; break;
			case "classifier": escalation = PermissionEscalation.classifier; break;
			default:           escalation = PermissionEscalation.safetyCheck; break;
		}
		auto prompt = PermissionPrompt(envelope.request.tool_use_id,
			envelope.request.tool_name, ownJson(envelope.request.input),
			envelope.request.decision_reason,
			allowForSession: false, denyReason: true);
		permissionRequestHandler_(prompt, escalation).then((string decision) {
			// Withdrawn or process exited while the decision was pending.
			auto pending = requestId in pendingPermissionRequests_;
			if (pending is null)
				return;
			auto answeredToolUseId = pending.toolUseId;
			pendingPermissionRequests_.remove(requestId);
			answerPermissionRequest(requestId, answeredToolUseId, decision);
		}).ignoreResult();
	}

	@property void onDialogRequested(void delegate(AgentDialog) handler) { dialogRequested_ = handler; }
	@property void onDialogSettled(void delegate(string id) handler) { dialogSettled_ = handler; }
	@property void onDialogRejected(void delegate(string id, string message) handler) {} // Claude takes every answer

	void respondDialog(string id, AgentDialogOutcome outcome)
	{
		// Another client's answer can already be on its way.
		if (id !in pendingElicitations_)
			return;
		// The answer cannot reach the CLI any more: its exit settles the dialog.
		if (inputClosed)
			return;
		pendingElicitations_.remove(id);
		answerElicitation(id, outcome, AnsweredElicitation.shown);
	}

	void expireDialog(string id)
	{
		respondDialog(id, AgentDialogOutcome(AgentDialogResult.cancelled));
	}

	void cancelDialogsForEnd()
	{
		elicitationsEnding_ = true;
		cancelElicitations();
	}

	private void handleElicitation(string requestId, string rawLine)
	{
		@JSONPartial static struct Request
		{
			string mcp_server_name;
			string message;
			string mode;
			@JSONOptional JSONFragment requested_schema;
			@JSONOptional string[] property_order;
			@JSONOptional string url;
			@JSONOptional string elicitation_id;
		}
		@JSONPartial static struct Envelope { Request request; }
		assert(requestId !in pendingElicitations_, "Claude repeated a pending elicitation request_id");
		if (elicitationsEnding_ || dialogRequested_ is null)
		{
			answerElicitation(requestId, AgentDialogOutcome(AgentDialogResult.cancelled),
				AnsweredElicitation.neverShown);
			return;
		}
		auto request = jsonParse!Envelope(rawLine).request;
		AgentDialog dialog;
		dialog.id = requestId;
		dialog.message = request.message;
		dialog.server = request.mcp_server_name;
		dialog.canDecline = true;
		auto pending = PendingElicitation(request.mcp_server_name);
		try
		{
			switch (request.mode)
			{
				case "form":
					dialog.kind = AgentDialogKind.form;
					dialog.fields = parseMcpForm(request.requested_schema, request.property_order);
					break;
				case "url":
					dialog.kind = AgentDialogKind.url;
					dialog.url = checkedElicitationUrl(request.url);
					pending.elicitationId = request.elicitation_id;
					break;
				default:
					throw new ElicitationUnsupported("Unknown elicitation mode: " ~ request.mode);
			}
		}
		catch (ElicitationUnsupported e)
		{
			reportUnsupportedElicitation(request.mcp_server_name, e.msg, rawLine);
			answerElicitation(requestId, AgentDialogOutcome(AgentDialogResult.cancelled),
				AnsweredElicitation.neverShown);
			return;
		}
		pendingElicitations_[requestId] = pending;
		emitDialogSource(requestId, true, rawLine);
		dialogRequested_(dialog);
	}

	private void reportUnsupportedElicitation(string server, string reason, string rawLine)
	{
		AgentNoticeEvent notice;
		notice.severity = TaskDiagnosticSeverity.warning;
		notice.subject = "Unsupported MCP request";
		notice.body = "CyDo cancelled a request from the MCP server " ~ markdownLiteral(server)
			~ ": " ~ markdownLiteral(reason);
		auto event = TranslatedEvent(toJson(notice), rawLine);
		event.retainAcrossReload = true;
		emitEvent(event);
	}

	/// The source of a pending dialog, or of the CLI's word that it is over.
	private void emitDialogSource(string requestId, bool open, string rawLine)
	{
		auto event = TranslatedEvent(toJson(AgentDialogSourceEvent(dialog_id: requestId, open: open)),
			rawLine);
		emitEvent(event);
	}

	/// Send our answer to an elicitation, and await the CLI's echo of it.
	private void answerElicitation(string requestId, AgentDialogOutcome outcome,
		AnsweredElicitation state)
	{
		if (sendControlResponse(ClaudeControlResponse.success(requestId,
			JSONFragment(mcpElicitResult(outcome)))))
			answeredElicitations_[requestId] = state;
	}

	/// Answer every open dialog with cancel and close it.
	private void cancelElicitations()
	{
		auto pending = pendingElicitations_;
		pendingElicitations_ = null;
		foreach (requestId; pending.byKey)
		{
			answerElicitation(requestId, AgentDialogOutcome(AgentDialogResult.cancelled),
				AnsweredElicitation.settled);
			dialogSettled_(requestId);
		}
	}

	/// Close every dialog the CLI can no longer take an answer to.
	private void withdrawElicitations()
	{
		auto pending = pendingElicitations_;
		auto answered = answeredElicitations_;
		pendingElicitations_ = null;
		answeredElicitations_ = null;
		foreach (requestId; pending.byKey)
			dialogSettled_(requestId);
		foreach (requestId, state; answered)
			if (state == AnsweredElicitation.shown)
				dialogSettled_(requestId);
	}

	/// The CLI is done with a dialog CyDo showed.
	private void closeElicitation(string requestId, AnsweredElicitation state, string rawLine)
	{
		emitDialogSource(requestId, false, rawLine);
		if (state == AnsweredElicitation.shown)
			dialogSettled_(requestId);
	}

	/// The MCP server says the user completed a link: continue for them.
	private void acceptCompletedElicitation(string rawLine)
	{
		@JSONPartial static struct Complete { string mcp_server_name; string elicitation_id; }
		auto complete = jsonParse!Complete(rawLine);
		foreach (requestId, pending; pendingElicitations_)
			if (pending.server == complete.mcp_server_name && pending.elicitationId.length
				&& pending.elicitationId == complete.elicitation_id)
			{
				respondDialog(requestId, AgentDialogOutcome(AgentDialogResult.confirmed));
				return;
			}
	}

	/// Send our answer to a permission request about `toolUseId`, and await
	/// the CLI's echo of it (settleControlResponse).
	private void answerPermissionRequest(string requestId, string toolUseId,
		string answer)
	{
		assert(requestId !in answeredPermissionRequests_,
			"Claude permission request answered twice");
		if (inputClosed)
			return;
		auto response = toJson(ClaudeControlResponse.success(requestId,
			JSONFragment(answer)));
		process.sendMessage(response);
		answeredPermissionRequests_[requestId] = toolUseId;
		emitPermissionStage(toolUseId, ItemPermissionStage.answered, response);
	}

	private void emitPermissionStage(string toolUseId, ItemPermissionStage stage,
		string rawLine)
	{
		emitEvent(TranslatedEvent(toJson(ItemPermissionEvent("item/permission",
			toolUseId, stage)), rawLine));
	}

	@JSONPartial private static struct PreToolUseHookInput
	{
		string hook_event_name;
		string tool_name;
		string tool_use_id;
		JSONFragment tool_input;
		@JSONOptional string agent_id;
	}

	private static PreToolUseHookInput parsePreToolUseHookInput(JSONFragment hookInput)
	{
		auto input = jsonParse!PreToolUseHookInput(hookInput.json);
		enforce(input.hook_event_name == "PreToolUse",
			"Claude invoked the permission policy hook for " ~ input.hook_event_name);
		return input;
	}

	/// The hook output for a PreToolUse `hook_callback`: the policy's ruling,
	/// or nothing to leave the call to the CLI (and its classifier).
	private string answerPreToolUseHook(PreToolUseHookInput input)
	{
		static struct Decision
		{
			string hookEventName;
			string permissionDecision;
			string permissionDecisionReason;
		}
		static struct Output { Decision hookSpecificOutput; }
		Output decide(string decision, string reason)
		{
			return Output(Decision("PreToolUse", decision, reason));
		}

		if (input.agent_id.length)
		{
			import std.algorithm : canFind;

			if ([
				"mcp__cydo__WaitUntil",
				"mcp__cydo__Handoff",
				"mcp__cydo__SwitchMode",
				"mcp__cydo__Request",
				"mcp__cydo__Task",
				"mcp__cydo__AskUserQuestion",
			].canFind(input.tool_name))
				return toJson(decide("deny",
					"Only the main agent can call this tool. Finish and report back to your parent agent instead."));

			if (input.tool_name == "mcp__cydo__Ask" || input.tool_name == "mcp__cydo__Answer")
			{
				// The hook parser has already validated and captured this JSON value.
				if (input.tool_name == "mcp__cydo__Ask" && input.tool_input.json.startsWith("{"))
				{
					@JSONPartial static struct AskInput { @JSONOptional JSONFragment tid; }
					auto tid = jsonParse!AskInput(input.tool_input.json).tid.json;
					if (!tid.length || tid[0] == 'n')
						return toJson(decide("deny",
							"You are a Claude Code sub-agent. CyDo Ask reaches CyDo tasks. "
							~ "Use SendMessage to contact the agent that spawned you, or return your result."));
				}
				return toJson(decide("deny",
					"CyDo Ask and Answer are available only in the main Claude Code session."));
			}
		}

		assert(preToolUseHandler_ !is null,
			"Claude consulted the permission policy hook, but no handler is attached");
		auto ruling = preToolUseHandler_(ToolPermissionRequest(input.tool_use_id,
			input.tool_name, input.tool_input));
		final switch (ruling.decision)
		{
			case ToolCallDecision.allow:
				return toJson(decide("allow", "Allowed by the CyDo permission policy"));
			case ToolCallDecision.deny:
				return toJson(decide("deny", ruling.denyReason));
			case ToolCallDecision.ask:
				// The prompt shows this reason. CyDo's policy has none to give, and
				// the CLI prefers the reason of a settings hook that asks as well.
				return toJson(decide("ask", ""));
			case ToolCallDecision.classifier:
				return "{}";
		}
	}

	/// The CLI withdrew a `control_request` it sent earlier.
	private void handleCliControlCancel(string rawLine)
	{
		@JSONPartial static struct Cancel { string request_id; }
		auto requestId = jsonParse!Cancel(rawLine).request_id;
		auto state = requestId in pendingElicitations_
			? AnsweredElicitation.shown : AnsweredElicitation.neverShown;
		if (auto answered = requestId in answeredElicitations_)
			state = *answered;
		pendingElicitations_.remove(requestId);
		answeredElicitations_.remove(requestId);
		if (state != AnsweredElicitation.neverShown)
		{
			closeElicitation(requestId, state, rawLine);
			return;
		}
		if (auto answered = requestId in answeredPermissionRequests_)
		{
			// The cancellation crossed our answer, which the CLI will not
			// take (or echo).
			auto toolUseId = *answered;
			answeredPermissionRequests_.remove(requestId);
			emitPermissionStage(toolUseId, ItemPermissionStage.withdrawn, rawLine);
			return;
		}
		auto pending = requestId in pendingPermissionRequests_;
		// Not a permission request: one we refused, the refusal crossing
		// the cancellation.
		if (pending is null)
			return;
		auto withdrawn = pending.toolUseId;
		pendingPermissionRequests_.remove(requestId);
		withdrawPermissionRequest(withdrawn, rawLine);
	}

	private void withdrawPendingPermissionRequests()
	{
		auto pending = pendingPermissionRequests_;
		pendingPermissionRequests_ = null;
		foreach (request; pending)
			withdrawPermissionRequest(request.toolUseId, request.rawLine);
	}

	private void withdrawPermissionRequest(string toolUseId, string rawLine)
	{
		emitPermissionStage(toolUseId, ItemPermissionStage.withdrawn, rawLine);
		permissionRequestWithdrawnHandler_(toolUseId);
	}

	/// Withdraw a user message the CLI has queued but not yet consumed
	/// (`cancel_async_message`). Resolves to whether it was withdrawn; false
	/// when the CLI had already consumed it.
	Promise!bool withdrawQueuedMessage(string uuid)
	{
		static struct Request { string subtype; string message_uuid; }
		@JSONPartial static struct Response { bool cancelled; }
		return sendControlRequest(Request("cancel_async_message", uuid))
			.then((OwnedJSONFragment response) => jsonParse!Response(response.json).cancelled);
	}

	Promise!SendNowOutcome sendQueuedNow(string uuid)
	{
		assert(uuid.length);
		if (!sendNowAdvertised_)
			return reject!SendNowOutcome(new Exception("This Claude CLI does not support Send now"));

		static struct Request { string subtype = "interrupt"; bool send_now = true; string message_uuid; }
		@JSONPartial static struct Response { @JSONRequired SendNowOutcome send_now; }
		// The reply only acknowledges the request. Turn end and consumption come from the stream.
		return sendControlRequest(Request(message_uuid: uuid))
			.then((OwnedJSONFragment response) => jsonParse!Response(response.json).send_now);
	}

	/// Move the foreground task the tool_use block `toolUseId` started (a Bash command or
	/// sub-agent) to the background (`background_tasks`). The call returns at once with a
	/// "running in the background" result and the turn continues. Resolves to whether a
	/// running foreground task matched; false once it settled or was already backgrounded.
	Promise!bool backgroundToolCall(string toolUseId)
	{
		static struct Request { string subtype; string tool_use_id; }
		@JSONPartial static struct Response { bool backgrounded; }
		return sendControlRequest(Request("background_tasks", toolUseId))
			.then((OwnedJSONFragment r) => jsonParse!Response(r.json).backgrounded);
	}

	Promise!void stopSubagent(string agentId)
	{
		static struct Request { string subtype; string task_id; }
		return sendControlRequest(Request("stop_task", agentId)).then((OwnedJSONFragment) {});
	}

	/// Callback: `idle` or `canRewindConversation` changed.
	@property void onIdleOperationsChanged(void delegate() dg)
	{
		idleOperationsChangedHandler_ = dg;
	}

	@property void onSubmissionQueued(void delegate(string uuid, string rawLine) dg)
	{
		submissionQueuedHandler_ = dg;
	}

	@property void onSubmissionCompleted(void delegate(string uuid, string rawLine) dg)
	{
		submissionCompletedHandler_ = dg;
	}

	version (unittest) private void delegate(const(char)[]) observeMirrorEntriesForTest;

	@property void onTranscriptRows(void delegate(const(string)[]) dg)
	{
		transcriptRowsHandler_ = dg;
	}

	@property bool idle()
	{
		return !ending_.begun && !inputClosed && betweenTurns;
	}

	static string compactCommand(string instructions)
	{
		return instructions.length == 0 ? "/compact" : "/compact " ~ instructions;
	}

	/// Whether an in-process `rewind_conversation` can be issued now: the
	/// CLI supports it and has no turn running or queued. The CLI re-checks
	/// the latter itself and refuses a rewind racing a submission.
	@property bool canRewindConversation()
	{
		return idle && !rewindSupported_.isNull && rewindSupported_.get;
	}

	private bool betweenTurns()
	{
		return modelSwitch_ is null && queuedCommands_.length == 0
			&& startedCommands_.length == 0 && !turnRunning_;
	}

	private void updateTurnState(scope void delegate() change)
	{
		scope (exit) notifyInputState();
		auto wasIdle = idle;
		auto couldRewind = canRewindConversation;
		change();
		if (idleOperationsChangedHandler_ && (idle != wasIdle || canRewindConversation != couldRewind))
			idleOperationsChangedHandler_();
	}

	/// Hold the model across both native rewind RPCs and their handoff.
	package(cydo) Promise!void withNativeUndo(Promise!void delegate() undo)
	{
		assert(!nativeUndoHeld_);
		nativeUndoHeld_ = true;
		notifyInputState();
		auto result = resolve().then(undo);
		result.finish({
			nativeUndoHeld_ = false;
			notifyInputState();
		}).ignoreResult();
		return result;
	}

	/// Restore the files changed since the user message `userMessageId` was
	/// sent, in-process (`rewind_files`). Resolves to a description of the
	/// outcome.
	Promise!FileRewind rewindFiles(string userMessageId)
	{
		static struct Request { string subtype; string user_message_id; }
		@JSONPartial static struct Response
		{
			bool canRewind;
			@JSONOptional string error;
			@JSONOptional uint skippedLinks;
			@JSONOptional uint skippedForFailedBackup;
		}
		return sendControlRequest(Request("rewind_files", userMessageId))
			.then((OwnedJSONFragment fragment) {
				auto response = jsonParse!Response(fragment.json);
				enforce(response.canRewind, response.error.length ? response.error : "Claude could not rewind files");
				enforce(response.skippedForFailedBackup <= response.skippedLinks,
					"Claude reported more failed-backup skips than skipped files");
				auto result = FileRewind("Files rewound to state at message " ~ userMessageId);
				if (response.skippedLinks > 0)
					result.skipped = FileRevertSkips(response.skippedLinks, Nullable!uint(response.skippedForFailedBackup));
				return result;
			});
	}

	/// Preview a file rewind. Claude answers this request even mid-turn.
	Promise!(Nullable!FileRevertPreview) previewFileRewind(string userMessageId)
	{
		static struct Request
		{
			string subtype;
			string user_message_id;
			bool dry_run;
		}
		@JSONPartial static struct Response
		{
			bool canRewind;
			@JSONOptional Nullable!(string[]) filesChanged;
			@JSONOptional uint insertions, deletions;
			@JSONOptional uint skippedForFailedBackup;
		}
		return sendControlRequest(Request("rewind_files", userMessageId, true))
			.then((OwnedJSONFragment fragment) {
				auto response = jsonParse!Response(fragment.json);
				return response.canRewind
					? Nullable!FileRevertPreview(FileRevertPreview(
						response.filesChanged, Nullable!uint(response.insertions), Nullable!uint(response.deletions),
						response.skippedForFailedBackup))
					: Nullable!FileRevertPreview.init;
			});
	}

	/// Resolve only after the accepted cut reaches the transcript mirror.
	/// Apply the lineage change synchronously before forwarding later rows.
	Promise!void rewindConversation(string targetUuid, string lastSeenUuid,
		void delegate(string markerRow) atMarker)
	{
		static struct Request
		{
			string subtype;
			string target_message_uuid;
			string last_seen_user_message_uuid;
		}
		assert(rewind_.promise is null);
		if (ending_.begun)
			return reject!void(new Exception("Claude session is ending"));
		return sendControlRequest(Request("rewind_conversation", targetUuid, lastSeenUuid),
			"Claude refused the control request", PendingRewind(target: targetUuid, atMarker: atMarker))
			.then((OwnedJSONFragment) {});
	}

	private void finishRewind(Exception error = null)
	{
		auto completed = rewind_;
		rewind_ = PendingRewind.init;
		notifyInputState();
		pendingControlRequests_.remove(completed.requestId);
		if (error !is null)
			completed.promise.reject(error);
		else
			completed.promise.fulfill(OwnedJSONFragment.init);
	}

	private void acceptRewindAnswer(JSONFragment body)
	{
		@JSONPartial static struct Response
		{
			Nullable!bool rewound;
			@JSONOptional string targetMessageUuid;
			@JSONOptional string reason;
		}
		auto response = jsonParse!Response(body.json);
		enforce(!response.rewound.isNull, "Claude rewind response has no rewound flag");
		if (!response.rewound.get)
			return finishRewind(new Exception("Claude refused to rewind: " ~ response.reason));
		if (response.targetMessageUuid != rewind_.target)
			return finishRewind(new ClaudeRewindUnconfirmed(
				"Claude rewound to " ~ response.targetMessageUuid ~ " instead of " ~ rewind_.target));
		rewind_.answered = true;
	}

	/// Learn whether this CLI version supports `rewind_conversation`. An
	/// unseen version is probed once per CyDo process with a target that
	/// matches no message: a supporting CLI answers with a refusal, an older
	/// one rejects the subtype.
	private void resolveRewindSupport(string version_)
	{
		import std.algorithm : canFind;
		import std.uuid : randomUUID;

		enforce(version_.length > 0, "Claude init event carries no claude_code_version");
		if (inputClosed || !rewindSupported_.isNull || rewindProbe_ !is null)
			return;
		if (auto known = version_ in rewindSupportByVersion_)
		{
			updateTurnState(() { rewindSupported_ = *known; });
			return;
		}
		static struct Request { string subtype; string target_message_uuid; }
		rewindProbe_ = sendControlRequest(Request("rewind_conversation", randomUUID().toString()))
			.then((OwnedJSONFragment) => true, (Exception e) {
				enum unsupported = "Unsupported control request subtype";
				if (!e.msg.canFind(unsupported))
					throw e;
				return false;
			});
		rewindProbe_.then((bool supported) {
				rewindSupportByVersion_[version_] = supported;
				updateTurnState(() { rewindSupported_ = supported; });
			}, (Exception e) {
				errorf("Claude rewind capability probe failed: %s", e.msg);
			}).ignoreResult();
	}

	private string[string] resolvedModelAliases_;
	private string resolvedDefaultModel_;
	private string[string] profileModelIds_;
	private string childModelEnv_;

	private struct DefaultSelection
	{
		string restored;
		NativeModelRefusal refusal;
	}

	private Promise!DefaultSelection selectProfileDefault(bool opening)
	{
		import cydo.protocol : SessionMetadataEvent;

		string identity(string target)
		{
			return profileModelIds_.get(target.length ? target : "default", target);
		}

		void publishSelection(string model, string raw, AbsTime received)
		{
			emitModelMetadata(TranslatedEvent(toJson(SessionMetadataEvent(model: model)), raw, received));
		}

		Promise!DefaultSelection select(string target, string applied, string settingsReply, AbsTime settingsReceived)
		{
			auto wanted = identity(target);
			if (wanted == applied && applied.length)
			{
				resolvedDefaultModel_ = wanted;
				if (opening)
					publishSelection(applied, settingsReply, settingsReceived);
				return resolve(DefaultSelection.init);
			}
			static struct Request { string subtype; @JSONOptional string model; }
			@JSONPartial static struct Response { string model; }
			string rawReply;
			AbsTime received;
			return sendControlRequest(Request("set_model", target), "Claude couldn't switch model",
				onReply: (raw) {
					rawReply = raw;
					received = lineReceiptTs_;
				}).then((OwnedJSONFragment response) {
					resolvedDefaultModel_ = jsonParse!Response(response.json).model;
					if (!modelFallbackDuringSwitch_)
						publishSelection(resolvedDefaultModel_, rawReply, received);
					return DefaultSelection.init;
				}, (Exception error) {
					if (!opening || !rawReply.length)
						throw error;
					publishSelection(applied, toJson([JSONFragment(settingsReply), JSONFragment(rawReply)]), received);
					return DefaultSelection(applied,
						NativeModelRefusal(ModelSpec(ModelSpecFields("", lastRequestedEffort_)), error.msg));
				});
		}

		static struct Request { string subtype; }
		@JSONPartial static struct Selection { @JSONOptional string model; }
		@JSONPartial static struct Effective
		{
			@JSONOptional string model;
			@JSONOptional string[string] env;
		}
		@JSONPartial static struct Settings { Effective effective; Selection applied; }
		string settingsReply;
		AbsTime settingsReceived;
		return sendControlRequest(Request("get_settings"), "Claude couldn't read settings", onReply: (raw) {
			settingsReply = raw;
			settingsReceived = lineReceiptTs_;
		})
			.then((OwnedJSONFragment response) {
				auto settings = jsonParse!Settings(response.json);
				// The pinned CLI takes the settings environment before the child
				// environment, then the settings model, then its built-in default.
				auto target = settings.effective.env.get("ANTHROPIC_MODEL", null);
				if (!target.length)
					target = childModelEnv_.length ? childModelEnv_ : settings.effective.model;
				return select(target, settings.applied.model, settingsReply, settingsReceived);
			});
	}

	ModelSpec canonicalDesired(ModelSpec desired)
	{
		// Claude has no alias catalog. A spelling the session has not learned
		// is a new selection, even if the native agent resolves it to the same ID.
		desired.model = desired.model.length
			? resolvedModelAliases_.get(desired.model, desired.model) : resolvedDefaultModel_;
		desired.effort = normalizeClaudeEffort(desired.effort);
		return desired;
	}

	Promise!ModelSpec setModel(ModelChange change)
	{
		import cydo.protocol : SessionMetadataEvent;

		assert(modelChangeReady, "Claude model changes require an open, idle session");

		if (!change.effort.isNull && change.effort.get.length == 0 && lastRequestedEffort_.length > 0)
			return reject!ModelSpec(new Exception("Effort can't be cleared on a running task. End the task to clear it."));

		auto switched = new Promise!ModelSpec;
		modelSwitchPreviousEffort_ = lastRequestedEffort_;
		modelSwitchSelection_ = ModelSpec(ModelSpecFields(
			change.model.get(runningModel().model),
			normalizeClaudeEffort(change.effort.get(lastRequestedEffort_))));
		modelFallbackDuringSwitch_ = false;
		nativeModelRefusal_ = NativeModelRefusal.init;
		updateTurnState(() { modelSwitch_ = switched; });

		Promise!void applyEffort()
		{
			import std.uni : toLower;

			if (change.effort.isNull)
				return resolve();
			// The native spelling also carries Claude's ultracode mode flag.
			auto effort = change.effort.get.trimEcmaScript().toLower();
			static struct Settings { JSONFragment effortLevel; }
			static struct Request { string subtype; Settings settings; }
			auto setting = JSONFragment(effort.length ? toJson(effort) : "null");
			return sendControlRequest(Request("apply_flag_settings", Settings(setting)), "Claude couldn't change effort")
				.then((OwnedJSONFragment _) {
					lastRequestedEffort_ = normalizeClaudeEffort(effort);
					change.effort = lastRequestedEffort_;
				});
		}

		Promise!void applyModel()
		{
			if (change.model.isNull)
				return applyEffort();
			auto model = change.model.get;
			if (!model.length)
				return selectProfileDefault(false).then((DefaultSelection) => applyEffort());
			static struct Request { string subtype; string model; }
			@JSONPartial static struct Response { string model; }
			string rawReply;
			AbsTime received;
			return sendControlRequest(Request("set_model", model),
				"Claude couldn't switch model", onReply: (raw) {
					rawReply = raw;
					received = lineReceiptTs_;
				}).then((OwnedJSONFragment response) {
					SessionMetadataEvent metadata;
					metadata.model = jsonParse!Response(response.json).model;
					if (metadata.model.length)
					{
						resolvedModelAliases_[model] = metadata.model;
						change.model = metadata.model;
					}
					if (!modelFallbackDuringSwitch_)
						emitModelMetadata(TranslatedEvent(toJson(metadata), rawReply, received));
					return applyEffort();
				});
		}

		void finish(Exception failure)
		{
			import std.exception : collectException;

			auto held = heldMessages_;
			heldMessages_ = null;
			Exception[] writeFailures;
			foreach (message; held)
				writeFailures ~= collectException(writeUserLine(message.input));
			updateTurnState(() { modelSwitch_ = null; });
			if (failure is null)
			{
				if (modelFallbackDuringSwitch_)
					change.model.nullify();
				switched.fulfill(modelApplied(change));
			}
			else
				switched.reject(failure);
			foreach (i, message; held)
				if (auto writeFailure = writeFailures[i])
					message.receipt.reject(writeFailure);
				else
					message.receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
		}

		applyModel().then(() {
			if (!change.model.isNull)
				requestContextUsage();
			finish(null);
		}, &finish).ignoreResult();
		return switched;
	}

	private void requestContextUsage()
	{
		if (inputClosed || ending_.begun)
			return;

		static struct Request { string subtype; string detail; }
		@JSONPartial static struct Response
		{
			int totalTokens;
			int maxTokens;
			@JSONOptional Nullable!int autoCompactThreshold;
			@JSONOptional bool isAutoCompactEnabled;
		}

		sendControlRequest(Request("get_context_usage", "summary"), handle:
			(string rawLine, string subtype, JSONFragment response, string error) {
				if (subtype != "success")
				{
					if (!ending_.begun)
						emitEvent(TranslatedEvent(toJson(ProcessStderrEvent(
							text: "Claude refused get_context_usage: " ~ error)), rawLine));
					return;
				}

				auto usage = jsonParse!Response(response.json);
				SessionContextUsageEvent event;
				if (usage.totalTokens > 0)
					event.used_tokens = usage.totalTokens;
				if (usage.maxTokens > 0)
					event.context_window = usage.maxTokens;
				if (usage.isAutoCompactEnabled && usage.autoCompactThreshold.get(0) > 0)
					event.auto_compact_tokens = usage.autoCompactThreshold;
				emitEvent(TranslatedEvent(toJson(event), rawLine));
			}).ignoreResult();
	}

	private ControlResponsePromise sendControlRequest(Request)(Request request,
		string refusal = "Claude refused the control request", PendingRewind rewind = PendingRewind.init,
		string requestId = null, ControlResponseHandler handle = null, void delegate(string) onReply = null)
	{
		if (inputClosed)
			return reject!OwnedJSONFragment(new Exception("agent input is closed"));
		import std.uuid : randomUUID;

		static struct Envelope { string type; string request_id; Request request; }
		if (requestId is null)
			requestId = randomUUID().toString();
		string line;
		try line = toJson(Envelope("control_request", requestId, request));
		catch (Exception e) return reject!OwnedJSONFragment(e);

		auto promise = new ControlResponsePromise;
		pendingControlRequests_[requestId] = PendingControlRequest(handle is null ? promise : null, refusal, handle, onReply);
		if (rewind.atMarker !is null)
		{
			rewind.requestId = requestId;
			rewind.promise = promise;
			rewind_ = rewind;
			notifyInputState();
		}
		try
		{
			process.sendMessage(line);
			if (handle !is null)
				promise.fulfill(OwnedJSONFragment.init);
		}
		catch (Exception e)
		{
			if (requestId == rewind_.requestId)
				finishRewind(new ClaudeRewindUnconfirmed("Could not send Claude rewind request: " ~ e.msg, e));
			else if (pendingControlRequests_.remove(requestId))
				promise.reject(e);
		}
		return promise;
	}

	/// Settle the request a `control_response` answers, if it is one of ours
	/// awaiting an answer, or take the CLI's echo of our answer to one of its
	/// permission requests. Returns false for responses nobody awaits (e.g.
	/// to fire-and-forget interrupts), which are translated as events.
	private bool settleControlResponse(string rawLine)
	{
		@JSONPartial static struct Body
		{
			string subtype;
			string request_id;
			@JSONOptional JSONFragment response;
			@JSONOptional string error;
		}
		@JSONPartial static struct Envelope { Body response; }
		if (rewind_.promise !is null)
		{
			@JSONPartial static struct RequestId { string request_id; }
			@JSONPartial static struct Routing { RequestId response; }
			if (jsonParse!Routing(rawLine).response.request_id == rewind_.requestId)
			{
				try
				{
					enforce(!rewind_.answered, "Claude answered the rewind twice");
					auto answer = jsonParse!Envelope(rawLine).response;
					switch (answer.subtype)
					{
					case "success":
						acceptRewindAnswer(answer.response);
						break;
					case "error":
						enforce(answer.error !is null, "Claude rewind refusal has no error");
						finishRewind(new Exception("Claude refused the control request: " ~ answer.error));
						break;
					default:
						throw new Exception("Unexpected Claude rewind response subtype: " ~ answer.subtype);
					}
				}
				catch (Exception e)
				{
					finishRewind(new ClaudeRewindUnconfirmed("Invalid Claude rewind response: " ~ e.msg, e));
				}
				return true;
			}
		}
		auto answer = jsonParse!Envelope(rawLine).response;
		if (auto answered = answer.request_id in answeredElicitations_)
		{
			enforce(answer.subtype == "success", "Claude echoed a failed answer to its elicitation");
			const state = *answered;
			answeredElicitations_.remove(answer.request_id);
			if (state != AnsweredElicitation.neverShown)
				closeElicitation(answer.request_id, state, rawLine);
			return true;
		}
		if (auto toolUseId = answer.request_id in answeredPermissionRequests_)
		{
			enforce(answer.subtype == "success",
				"Claude echoed a failed answer to its permission request");
			auto accepted = *toolUseId;
			answeredPermissionRequests_.remove(answer.request_id);
			emitPermissionStage(accepted, ItemPermissionStage.accepted, rawLine);
			return true;
		}
		auto promise = answer.request_id in pendingControlRequests_;
		if (promise is null)
			return false;
		auto awaiting = *promise;
		pendingControlRequests_.remove(answer.request_id);
		if (awaiting.handle !is null)
		{
			awaiting.handle(rawLine, answer.subtype, answer.response, answer.error);
			return true;
		}
		const initializes = answer.request_id == initializeRequestId_;
		if (initializes)
			initializeRequestId_ = null;
		if (awaiting.onReply !is null)
			awaiting.onReply(rawLine);
		if (answer.subtype == "success")
		{
			if (initializes && nativeStartupComplete)
				settleStartupEnding();
			awaiting.promise.fulfill(ownJson(answer.response));
		}
		else
		{
			auto error = new Exception(awaiting.refusal is null ? answer.error : awaiting.refusal ~ ": " ~ answer.error);
			if (initializes)
				recordInitializeRefusal(error);
			awaiting.promise.reject(error);
		}
		return true;
	}

	private void observeCommandLifecycle(string rawLine)
	{
		@JSONPartial static struct Lifecycle { string command_uuid; string state; }
		static assert(isOwnedJson!Lifecycle);
		auto lifecycle = jsonParse!Lifecycle(rawLine);
		updateTurnState(() {
			switch (lifecycle.state)
			{
				case "queued":
					queuedCommands_[lifecycle.command_uuid] = true;
					break;
				case "started":
					// The row stays acknowledged. Once dequeued, the CLI
					// reports cancelled:false for individual withdrawal, which
					// CyDo reports as already delivered.
					// A coalesced batch representative can drop the whole
					// batch even though the CLI reports cancelled:false.
					queuedCommands_.remove(lifecycle.command_uuid);
					startedCommands_[lifecycle.command_uuid] = true;
					break;
				case "completed":
				case "cancelled":
					unacknowledgedWrites_.remove(lifecycle.command_uuid);
					queuedCommands_.remove(lifecycle.command_uuid);
					startedCommands_.remove(lifecycle.command_uuid);
					break;
				default:
					import cydo.protocol : makeUnrecognizedEvent;
					emitEvent(TranslatedEvent(makeUnrecognizedEvent(
						"command_lifecycle state: " ~ lifecycle.state), rawLine));
			}
		});
		if (lifecycle.state == "queued" && unacknowledgedWrites_.remove(lifecycle.command_uuid)
			&& submissionQueuedHandler_)
			submissionQueuedHandler_(lifecycle.command_uuid, rawLine);
		if (lifecycle.state == "completed" && submissionCompletedHandler_)
			submissionCompletedHandler_(lifecycle.command_uuid, rawLine);
	}

	/// Whether the CLI replayed this user message into a turn already in
	/// progress (mid-turn absorption) rather than opening a turn with it.
	/// Claude Code no longer flags steering on the replay itself: an absorbed
	/// message is replayed before its own `started` report, while another
	/// message's turn is still running. A batch starts each member before
	/// replaying it, so another started member alone does not imply steering.
	private bool isAbsorbedReplay(bool isReplay, string uuid)
	{
		if (!isReplay || uuid in startedCommands_)
			return false;
		return startedCommands_.length > 0;
	}

	private bool sendControlResponse(ClaudeControlResponse response)
	{
		if (inputClosed)
			return false;
		process.sendMessage(toJson(response));
		return true;
	}

	// ── Stateful per-line translation ──────────────────────────────────────

	private void emitEvent(TranslatedEvent ev)
	{
		if (ev.ts == AbsTime.init)
			ev.ts = lineReceiptTs_;
		if (outputHandler && ev.translated.length > 0)
			outputHandler(ev);
	}

	private void emitModelMetadata(TranslatedEvent event)
	{
		if (nativeStartupComplete || resumeSessionId_.length)
			emitEvent(event);
		else
		{
			if (event.ts == AbsTime.init)
				event.ts = lineReceiptTs_;
			startupModelMetadata_ ~= event;
		}
	}

	version (unittest)
		package(cydo) bool requireValidLiveProbe;

	// Dropping a malformed live record is recoverable for ordinary streaming.
	// An armed rewind must surface the fault to stdout's settlement guard.
	private void reportLiveParseFailure(string context, Exception error)
	{
		version (unittest)
			if (requireValidLiveProbe)
				throw new Exception(context ~ ": " ~ error.msg, error);
		if (rewind_.promise !is null)
			throw error;
		tracef("%s: %s", context, error.msg);
	}

	@JSONPartial package(cydo) static struct LiveProbe
	{
		string type, subtype;
		JSONFragment event, operation, content, abandoned_blocks, origin;
	}

	version (unittest)
	void translateTestLine(string rawLine)
	{
		translateLiveLine(rawLine);
	}

	package(cydo) void translateLiveLine(string rawLine)
	{
		import std.datetime : Clock;

		scope(failure)
			if (rewind_.promise !is null)
				finishRewind(new ClaudeRewindUnconfirmed("Claude stdout failed while waiting for its rewind marker"));
		lineReceiptTs_ = AbsTime(Clock.currStdTime);
		LiveProbe probe;
		try
			probe = jsonParse!LiveProbe(rawLine);
		catch (Exception e)
		{
			if (rewind_.promise !is null)
				finishRewind(new ClaudeRewindUnconfirmed("Invalid Claude stdout during rewind: " ~ e.msg, e));
			if (startupFailure_.length > 0)
				return;
			import cydo.protocol : makeUnrecognizedEvent;
			import cydo.foundation.json : toJson;
			emitEvent(TranslatedEvent(makeUnrecognizedEvent("non-JSON output"), toJson(rawLine)));
			return;
		}
		if (startupFailure_.length > 0)
		{
			if (probe.type == "control_request")
				handleCliControlRequest(rawLine);
			return;
		}

		// Broadcast consumes these records by type. Serialize only queue fields.
		import cydo.agent.queue_operation : isQueueOperationType;
		if (isQueueOperationType(probe.type))
		{
			if (completeMessage_.id.length > 0)
				stopCompleteMessage();

			static struct QueueEvent
			{
				string type;
				@JSONOptional JSONFragment operation, content;
			}

			auto queue = QueueEvent(probe.type, probe.operation, probe.content);
			emitEvent(TranslatedEvent(toJson(queue), null));
			return;
		}
		if (probe.type == "stream_event")
		{
			translateStreamEventLive(rawLine, probe.event, probe.abandoned_blocks);
			return;
		}

		if (probe.type == "system" && probe.subtype == "init")
			updateTurnState(() { turnRunning_ = true; });
		else if (probe.type == "result")
			updateTurnState(() { turnRunning_ = false; });

		Nullable!string originKind;
		if (probe.type == "user")
		{
			try originKind = ClaudeHistoryUser.decodeOriginKind(probe.origin);
			catch (ClaudeHistoryError error)
			{ reportLiveParseFailure("Claude live user origin parse error", error); return; }
		}

		if (completeMessage_.id.length > 0)
		{
			auto row = ClaudeCodeAgent.parseHistoryRow(rawLine, true);
			auto kind = row.kind;
			if (ClaudeCodeAgent.endsHistoryMessage(kind) || ClaudeCodeAgent.isHistoryQueueRow(kind)
				|| (kind == ClaudeCodeAgent.HistoryRowKind.assistant && row.messageId != completeMessage_.id))
				stopCompleteMessage();
		}


		if (probe.type == "system" && probe.subtype == "init")
		{
			InitProbe init;
			try
				init = jsonParse!InitProbe(rawLine);
			catch (Exception e)
			{
				reportLiveParseFailure("Claude native session init parse error", e);
				return;
			}
			validateNativeSessionId(init.session_id);
			if (auto failure = claudeMcpStartupFailure(init))
			{
				startupFailure_ = failure;
				beginEnding(EndingCause.startupFailed, startupFailure_);
				return;
			}
			notifyNativeSessionStarted(init.session_id, init.cwd);
			if (resumeSessionId_.length > 0)
				notifyNativeSessionPersisted();
			if (initializeRequestId_ is null)
				settleStartupEnding();
			import std.algorithm : canFind;
			const wasSendNowAdvertised = sendNowAdvertised_;
			sendNowAdvertised_ = init.capabilities.canFind("interrupt_send_now_v1");
			resolveRewindSupport(init.claude_code_version);
			emitEvent(TranslatedEvent(translateSessionInit(rawLine, agentName_), rawLine));
			if (mcpStatusChanged_ !is null)
				mcpStatusChanged_();
			emitPluginDiagnostics(init.plugin_errors, lastPluginErrors_, "Plugin errors", rawLine);
			emitPluginDiagnostics(init.plugin_warnings, lastPluginWarnings_, "Plugin warnings", rawLine);
			const wasReady = pauseReady;
			if (!nativeStartupComplete && !runningModel_.isNull && init.model.length)
			{
				auto running = runningModel();
				if (!running.model.length)
				{
					if (!resumeSessionId_.length)
						resolvedDefaultModel_ = init.model;
				}
				else if (init.model != running.model)
				{
					resolvedModelAliases_[running.model] = init.model;
					reportNativeModel(init.model, running.effort);
				}
			}
			nativeStartupComplete = true;
			auto metadata = startupModelMetadata_;
			startupModelMetadata_ = null;
			foreach (event; metadata)
				emitEvent(event);
			if ((!wasReady && pauseReady) || wasSendNowAdvertised != sendNowAdvertised_)
				process.whenLaunchSettled(&notifyPublishedStateChanged);
			return;
		}

		if (probe.type == "system" && (probe.subtype == "model_fallback"
			|| probe.subtype == "model_consent_fallback" || probe.subtype == "model_refusal_fallback"))
		{
			import cydo.protocol : SessionMetadataEvent;

			@JSONPartial static struct ModelFallbackProbe
			{
				@JSONRequired string fallback_model;
				@JSONOptional @JSONName("scope") string scope_;
				@JSONOptional string trigger, content, original_model;
			}
			ModelFallbackProbe fallback;
			try
				fallback = jsonParse!ModelFallbackProbe(rawLine);
			catch (Exception e)
			{
				reportLiveParseFailure("Claude live model fallback parse error", e);
				return;
			}
			const overloaded = fallback.trigger == "overloaded";
			auto notice = TranslatedEvent(
				translateClaudeEventInner(rawLine, agentName_, probe.type, probe.subtype), rawLine);
			if (overloaded)
				notice.turnUsageModel = fallback.fallback_model;
			emitEvent(notice);
			if (fallback.scope_ == "session" && !overloaded)
			{
				modelFallbackDuringSwitch_ = modelSwitch_ !is null;
				auto refused = ModelSpec(ModelSpecFields(fallback.original_model, lastRequestedEffort_));
				if (modelFallbackDuringSwitch_)
				{
					refused.effort = canonicalDesired(refused).model == canonicalDesired(modelSwitchSelection_).model
						? modelSwitchSelection_.effort : modelSwitchPreviousEffort_;
				}
				reportNativeModel(fallback.fallback_model, lastRequestedEffort_, NativeModelRefusal(refused, fallback.content));
			}
			if (!overloaded && (probe.subtype != "model_refusal_fallback" || fallback.scope_ != "local"))
				emitModelMetadata(TranslatedEvent(toJson(SessionMetadataEvent(model: fallback.fallback_model)), rawLine));
			return;
		}

		if (probe.type == "system" && probe.subtype == "status")
		{
			foreach (translated; translateSystemStatus(rawLine))
				emitEvent(TranslatedEvent(translated, rawLine));
			return;
		}

		if (probe.type == "system" && probe.subtype == "elicitation_complete")
		{
			acceptCompletedElicitation(rawLine);
			return;
		}

		if (probe.type == "system" && probe.subtype == "background_tasks_changed")
		{
			liveBackgroundTasks_ = parseLiveBackgroundTasks(rawLine);
			if (publishedStateChanged_)
				publishedStateChanged_();
			return;
		}

		if (probe.type == "result")
		{
			import std.array : join;

			@JSONPartial static struct StartupResultProbe
			{
				@JSONOptional string startup_failure_reason;
				@JSONOptional string[] errors;
				@JSONOptional bool is_error;
				@JSONOptional bool isSidechain;
				@JSONOptional string parent_tool_use_id;
			}

			turnProcessing_ = false;
			string credentialExpiry;
			ClaudeNativeModelUsage[string] modelUsageDelta;
			auto translated = normalizeTurnResult(rawLine, credentialExpiry, modelUsageDelta);
			StartupResultProbe result;
			try
				result = jsonParse!StartupResultProbe(rawLine);
			catch (Exception e)
			{
				if (rewind_.promise !is null)
					throw e;
				// The full translator already reports malformed results.
				emitEvent(TranslatedEvent(translated, rawLine));
				return;
			}
			const refusedResume = resumeSessionId_ !is null && !controlInitialized
				&& result.is_error && result.errors.length > 0;
			if (result.startup_failure_reason.length > 0 || refusedResume)
			{
				auto reason = result.startup_failure_reason.length > 0
					? "Claude refused to start (" ~ result.startup_failure_reason ~ ")"
					: "Claude refused to resume";
				startupFailure_ = reason ~ ": " ~ result.errors.join("\n\n");
				startupFailureResult_ = TranslatedEvent(translated, rawLine, lineReceiptTs_);
				startupFailureResult_.retainAcrossReload = true;
				beginEnding(EndingCause.startupFailed, startupFailure_);
				return;
			}
			if (tokenUsageSink_ !is null)
				foreach (model, usage; modelUsageDelta)
					tokenUsageSink_(TokenUsageObservation.delta(model, TokenCounts(usage.inputTokens,
						usage.cacheReadInputTokens, usage.cacheCreationInputTokens, usage.outputTokens, usage.thinkingTokens)));
			if (planUsageHandler_ !is null && credentialExpiry.length != 0)
				planUsageHandler_(PlanUsageReport(null, false, credentialExpiry));
			emitEvent(TranslatedEvent(translated, rawLine));
			if (!result.isSidechain && !result.parent_tool_use_id.length)
				requestContextUsage();
			return;
		}
		else if (probe.type == "assistant")
			turnProcessing_ = true;

		if (probe.type == "system" && resourceDiscovered !is null)
			observeSubagentLifecycle(probe.subtype, rawLine);

		switch (probe.type)
		{
			case "assistant":
				translateAssistantLive(rawLine);
				return;
			case "user":
				normalizeUserLive(rawLine, originKind);
				return;
			case "control_request":
				handleCliControlRequest(rawLine);
				return;
			case "control_cancel_request":
				handleCliControlCancel(rawLine);
				return;
			case "command_lifecycle":
				observeCommandLifecycle(rawLine);
				return;
			case "transcript_mirror":
				handleTranscriptMirror(rawLine);
				return;
			case "rate_limit_event":
				emitEvent(TranslatedEvent(translateRateLimitEvent(rawLine, planUsageHandler_,
					planUsageRejectedHandler_), rawLine));
				return;
			case "control_response":
				if (settleControlResponse(rawLine))
					return;
				goto default;
			default:
				// Stateless translation for system, result, summary, control, etc.
				auto translated = translateClaudeEventInner(rawLine, agentName_, probe.type, probe.subtype);
				if (translated !is null)
					emitEvent(TranslatedEvent(translated, rawLine));
				return;
		}
	}

	private void emitPluginDiagnostics(PluginDiagnostic[] diagnostics, ref string last, string subject, string rawLine)
	{
		import cydo.protocol : AgentNoticeEvent, TaskDiagnosticSeverity, markdownLiteral;
		import std.algorithm.iteration : map;
		import std.array : join;

		if (!diagnostics.length)
			return;
		auto json = toJson(diagnostics);
		if (json == last)
			return;
		last = json;

		AgentNoticeEvent notice;
		notice.severity = TaskDiagnosticSeverity.warning;
		notice.subject = subject;
		notice.body = diagnostics.map!(diagnostic =>
			"- " ~ markdownLiteral(diagnostic.plugin) ~ " · " ~ markdownLiteral(diagnostic.type)
			~ " · " ~ markdownLiteral(diagnostic.message)
			~ (diagnostic.path.length
				? " · [Path](<file://" ~ encodeFileUrlPath(diagnostic.path) ~ ">)"
				: "")).join("\n");
		emitEvent(TranslatedEvent(toJson(notice), rawLine));
	}

	version (unittest)
	void finishTestResourceRows()
	{
		resolvePendingSubagentRows();
	}

	private void resolvePendingSubagentRows()
	{
		foreach (ref agent; subagentRuns_)
			if (!agent.current.toolUseId.length)
				resolveUnallocatedSubagent(agent, agent.current.discoverySource);
	}

	private void resolveUnallocatedSubagent(ref SubagentRuns agent, string source)
	{
		auto discovery = agent.current;
		discovery.discoverySource = agent.pendingRows.length ? agent.pendingRows[0] : source;
		publishPendingSubagentRows(agent, discovery);
	}

	private void publishPendingSubagentRows(ref SubagentRuns agent, ResourceDiscovery discovery)
	{
		auto rows = agent.pendingRows;
		agent.pendingRows = null;
		if (!resourceDiscovered(discovery))
			return;
		agent.current = discovery;
		if (rows.length && resourceRows !is null)
			resourceRows(discovery.resource, rows);
	}

	private void observeSubagentLifecycle(string subtype, string rawLine)
	{
		if (subtype == "task_started")
		{
			@JSONPartial static struct Started
			{
				string task_id;
				@JSONOptional string task_type;
				@JSONOptional string run_id;
			}
			auto started = jsonParse!Started(rawLine);
			if (started.task_type != "local_agent")
				return;
			enforce(started.run_id.length > 0, "Claude subagent start requires a run ID");
			auto agent = &subagentRuns_.require(started.task_id,
				SubagentRuns(ResourceDiscovery(TaskResource(TaskResourceKind.claude_subagent, started.task_id))));
			if (started.run_id in agent.seenRunIds)
				return;
			agent.seenRunIds[started.run_id] = true;
			auto run = &agent.current;
			run.runId = started.run_id;
			run.runState = ResourceRunState.running;
			if (run.toolUseId.length)
				resourceDiscovered(*run);
			else
				run.discoverySource = rawLine;
		}
		else if (subtype == "task_notification")
		{
			@JSONPartial static struct Notification
			{
				string task_id;
				string status;
				@JSONOptional string run_id;
			}
			auto notification = jsonParse!Notification(rawLine);
			auto agent = notification.task_id in subagentRuns_;
			if (agent !is null && agent.current.runId == notification.run_id
				&& agent.current.runState == ResourceRunState.running)
			{
				auto run = &agent.current;
				ResourceRunState state;
				switch (notification.status)
				{
					case "running": state = ResourceRunState.running; break;
					case "completed": state = ResourceRunState.finished; break;
					case "failed", "killed", "stopped": state = ResourceRunState.failed; break;
					default: assert(false, "Unknown Claude subagent outcome: " ~ notification.status);
				}
				if (state != ResourceRunState.running && !run.toolUseId.length)
					resolveUnallocatedSubagent(*agent, rawLine);
				run.runState = state;
				if (run.toolUseId.length)
					resourceDiscovered(*run);
			}
		}
	}

	private void handleTranscriptMirror(string rawLine)
	{
		import std.algorithm.searching : endsWith, startsWith;
		import std.path : baseName, extension, isAbsolute, stripExtension;
		import std.uuid : UUID;
		import cydo.foundation.json : isProtocolArray;

		@JSONPartial static struct Frame
		{
			JSONFragment type;
			JSONFragment filePath;
			JSONFragment entries;
		}
		@JSONPartial static struct RowProbe
		{
			string type;
			@JSONOptional JSONFragment uuid;
			@JSONOptional string sessionId;
		}

		static struct Entries
		{
			string[] rows;

			static struct RawRow
			{
				string[]* rows;
				void putRawJson(const(char)[] json) { *rows ~= json.idup; }
				void handle(V)(V) { assert(false, "Claude mirror entries require raw JSON"); }
			}

			void handle(V)(V value)
			{
				static if (isProtocolArray!V)
				{
					auto row = RawRow(&rows);
					import std.traits : Parameters;

					static assert(is(typeof(value.reader.parser.slice(0, 0)) == Parameters!(RawRow.putRawJson)[0]),
						"Claude mirror entries require raw JSON with a matching character qualifier");
					value.reader(&row);
				}
				else
					throw new Exception("Claude transcript mirror entries must be an array");
			}
		}

		auto sessionId = nativeSessionId_ !is null ? nativeSessionId_ : resumeSessionId_;
		const freshBeforeInit = sessionId.length == 0;
		auto frame = jsonParse!Frame(rawLine);
		enforce(frame.type.json.startsWith('"'), "Claude transcript mirror type must be a string");
		enforce(frame.filePath.json.startsWith('"'), "Claude transcript mirror filePath must be a string");
		enforce(frame.entries.json.startsWith('['), "Claude transcript mirror entries must be an array");
		auto filePath = jsonParse!string(frame.filePath.json);
		enforce(isAbsolute(filePath), "Claude transcript mirror path must be absolute");
		// The CLI mirrors the bytes it appends. Ordinary JSONFragment array
		// decoding serializes each element again and escapes HTML characters.
		// Capture raw elements so disk and mirror delivery share an identity.
		Entries entries;
		version (unittest)
			if (observeMirrorEntriesForTest !is null)
				observeMirrorEntriesForTest(frame.entries.json);
		frame.entries.read(&entries);
		auto rows = entries.rows;
		auto fileName = baseName(filePath);
		auto parent = dirName(filePath);
		if (freshBeforeInit)
		{
			enforce(extension(fileName) == ".jsonl" && baseName(parent) != "subagents",
				"Claude pre-init transcript mirror must use a main transcript path: " ~ filePath);
			sessionId = stripExtension(fileName);
			enforce(!UUID(sessionId).empty, "Claude transcript mirror requires a native session ID");
			enforce(preInitMirrorSessionId_ is null || preInitMirrorSessionId_ == sessionId,
				"Claude transcript mirror path belongs to another session: " ~ filePath);
		}
		else if (fileName != sessionId ~ ".jsonl")
		{
			enforce(baseName(parent) == "subagents" && baseName(dirName(parent)) == sessionId,
				"Claude transcript mirror path belongs to another session: " ~ filePath);
			foreach (row; rows)
				enforce(row.startsWith('{'), "Claude transcript mirror entry must be a JSON object");
			auto filename = baseName(filePath);
			if (!filename.endsWith(".jsonl"))
				return;
			enforce(filename.startsWith("agent-") && filename.length > "agent-.jsonl".length,
				"Invalid Claude subagent transcript filename: " ~ filename);
			auto id = filename["agent-".length .. $ - ".jsonl".length];
			auto resource = TaskResource(TaskResourceKind.claude_subagent, id);
			if (auto agent = id in subagentRuns_)
			{
				auto discovery = agent.current;
				foreach (entry; rows)
				{
					if (jsonParse!RowProbe(entry).type != "agent_metadata")
						continue;
					auto metadata = jsonParse!ClaudeSubagentMetadata(entry);
					if (discovery.toolUseId.length)
						enforce(discovery.toolUseId == metadata.toolUseId, "Claude subagent launch tool-use ID changed");
					else
					{
						metadata.identify(discovery);
						discovery.discoverySource = entry;
					}
				}
				if (!agent.current.toolUseId.length)
				{
					agent.pendingRows ~= rows;
					if (discovery.toolUseId.length)
						publishPendingSubagentRows(*agent, discovery);
					return;
				}
			}
			// The resource router reports unattributed rows without inventing a discovery.
			if (resourceRows !is null)
				resourceRows(resource, rows);
			return;
		}

		string validateRow(string raw)
		{
			enforce(raw.startsWith('{'), "Claude transcript mirror entry must be a JSON object");
			auto row = jsonParse!RowProbe(raw);
			auto uuid = ClaudeCodeAgent.transcriptUuid(row.uuid);
			// Claude can mirror bookkeeping before init. A UUID-bearing row
			// would precede the native session binding.
			enforce(nativeSessionId_ !is null || uuid.length == 0,
				"Claude transcript mirror carried a conversation row before session init");
			enforce(!freshBeforeInit || row.sessionId.length == 0 || row.sessionId == sessionId,
				"Claude pre-init transcript mirror row belongs to another session");
			switch (row.type)
			{
				case "user", "assistant", "attachment", "system":
					enforce(uuid.length > 0, "Claude transcript mirror " ~ row.type ~ " row has no UUID");
					break;
				default:
					break;
			}
			return row.type;
		}

		import cydo.agent.drivers.claude_branches : ClaudeRewindRow;

		// Once the barrier is settled, feed any remaining batch back through
		// ordinary frame validation before delivering it.
		void deliverMirrorRows(string[] batch)
		{
			bool hasUserRow;
			foreach (i, raw; batch)
			{
				ClaudeRewindRow marker;
				try
				{
					auto type = validateRow(raw);
					hasUserRow |= type == "user";
					if (rewind_.promise !is null && type == "last-prompt")
						marker = jsonParse!ClaudeRewindRow(raw);
				}
				catch (Exception e)
				{
					if (rewind_.promise !is null)
					{
						finishRewind(new ClaudeRewindUnconfirmed("Invalid Claude transcript mirror during rewind: " ~ e.msg, e));
						deliverMirrorRows(batch);
					}
					throw e;
				}
				if (!marker.rewound)
					continue;

				if (!rewind_.answered || marker.cutUuid != rewind_.target)
				{
					finishRewind(new ClaudeRewindUnconfirmed("Unexpected Claude rewind marker for " ~ marker.cutUuid));
					return deliverMirrorRows(batch);
				}

				try
				{
					enforce(transcriptRowsHandler_ !is null, "Claude main transcript mirror requires a row handler");
					if (hasUserRow)
						notifyNativeSessionPersisted();
					if (i > 0)
						transcriptRowsHandler_(batch[0 .. i]);
					rewind_.atMarker(raw);
				}
				catch (Exception e)
				{
					finishRewind(new ClaudeRewindUnconfirmed("Could not follow Claude rewind marker: " ~ e.msg, e));
					return deliverMirrorRows(batch[i .. $]);
				}
				finishRewind();
				if (i + 1 < batch.length)
					deliverMirrorRows(batch[i + 1 .. $]);
				return;
			}

			if (nativeSessionId_ is null)
			{
				// The init callback attaches the launch baseline before we deliver these rows.
				foreach (row; batch)
					preInitMirrorRows_ ~= row.idup;
				if (freshBeforeInit)
					preInitMirrorSessionId_ = sessionId;
				return;
			}
			enforce(transcriptRowsHandler_ !is null, "Claude main transcript mirror requires a row handler");
			if (hasUserRow)
				notifyNativeSessionPersisted();
			transcriptRowsHandler_(batch);
		}

		deliverMirrorRows(rows);
	}

	private void translateStreamEventLive(string rawLine, JSONFragment event, JSONFragment abandonedBlocks)
	{
		if (event.json is null)
			return;

		@JSONPartial static struct StreamEvent
		{
			string type;
			@JSONOptional JSONFragment index, content_block, delta, message;
		}

		static T decodeField(T)(JSONFragment field)
		{
			return field.json is null ? T.init : jsonParse!T(field.json);
		}

		StreamEvent inner;
		try
			inner = jsonParse!StreamEvent(event.json);
		catch (Exception e)
		{
			reportLiveParseFailure("translateStreamEventLive: inner probe error", e);
			return;
		}

		if (currentMessageId_.length == 0 && (inner.type == "content_block_start"
			|| inner.type == "content_block_delta" || inner.type == "content_block_stop"))
			throw new ClaudeHistoryError("Claude " ~ inner.type ~ " without message_start", 0, "event.type");

		switch (inner.type)
		{
			case "content_block_start":
			{
				@JSONPartial static struct Block
				{
					string type;
					@JSONOptional string id, name;
					@JSONOptional JSONFragment input;
				}
				int idx;
				Block block;
				try
				{
					idx = decodeField!int(inner.index);
					block = decodeField!Block(inner.content_block);
				}
				catch (Exception e)
				{
					reportLiveParseFailure("translateStreamEventLive: block_start error", e);
					return;
				}
				if (idx < 0 || idx > activeItemIds_.length)
					throw new ClaudeHistoryError("Claude content_block_start index is out of range", 0, "event.index");
				auto blockType = block.type;

				// Assign item_id: use block.id for tool_use, generate for text/thinking.
				string itemId = blockType == "tool_use" && block.id.length > 0
					? block.id
					: "cc-block-" ~ to!string(idx);

				// Grow tracking arrays.
				if (idx == activeItemIds_.length)
				{
					activeItemIds_ ~= null;
					activeItemTypes_ ~= null;
					activeToolInputDeltas_ ~= null;
					activeInitialToolInputs_ ~= OwnedJSONFragment.init;
				}
				activeItemIds_[idx] = itemId;
				activeItemTypes_[idx] = blockType;
				activeToolInputDeltas_[idx] = null;
				activeInitialToolInputs_[idx] = ownJson(block.input);

				import cydo.protocol : ItemStartedEvent, decomposeToolName;
				ItemStartedEvent ev;
				ev.item_id = itemId;
				ev.item_type = blockType;
				if (blockType == "tool_use")
					decomposeToolName(block.name, ev.name, ev.tool_server, ev.tool_source);
				emitEvent(TranslatedEvent(toJson(ev), rawLine));
				return;
			}

			case "content_block_delta":
			{
				@JSONPartial static struct Delta { string type; @JSONOptional string text, partial_json, thinking; }
				int idx;
				Delta delta;
				try
				{
					idx = decodeField!int(inner.index);
					delta = decodeField!Delta(inner.delta);
				}
				catch (Exception e)
				{
					reportLiveParseFailure("translateStreamEventLive: block_delta error", e);
					return;
				}
				if (idx < 0 || idx >= activeItemIds_.length)
					throw new ClaudeHistoryError("Claude content_block_delta index is out of range", 0, "event.index");
				if (delta.type == "signature_delta")
					return; // drop

				import cydo.protocol : ItemDeltaEvent;
				ItemDeltaEvent ev;
				ev.item_id = activeItemIds_[idx];
				if (delta.type == "thinking_delta")
				{
					ev.delta_type = "thinking_delta";
					ev.content = delta.thinking;
				}
				else if (delta.type == "input_json_delta")
				{
					ev.delta_type = "input_json_delta";
					ev.content = delta.partial_json;
					activeToolInputDeltas_[idx] ~= delta.partial_json;
				}
				else
				{
					ev.delta_type = "text_delta";
					ev.content = delta.text;
				}
				emitEvent(TranslatedEvent(toJson(ev), null));
				return;
			}

			case "content_block_stop":
			{
				int idx;
				try
				{
					idx = decodeField!int(inner.index);
				}
				catch (Exception e)
				{
					reportLiveParseFailure("translateStreamEventLive: block_stop error", e);
					return;
				}
				if (idx < 0 || idx >= activeItemIds_.length)
					throw new ClaudeHistoryError("Claude content_block_stop index is out of range", 0, "event.index");
				if (activeItemIds_[idx] !is null)
				{
					import cydo.protocol : ItemCompletedEvent;
					ItemCompletedEvent ev;
					ev.item_id = activeItemIds_[idx];
					if (activeItemTypes_[idx] == "tool_use")
					{
						auto input = activeToolInputDeltas_[idx];
						ev.input = input.length ? jsonParse!JSONFragment(input) : JSONFragment(activeInitialToolInputs_[idx].json);
						activeToolInputDeltas_[idx] = null;
						activeInitialToolInputs_[idx] = OwnedJSONFragment.init;
					}
					if (auto completion = activeItemIds_[idx] in blockCompletions_)
					{
						ev.extras = JSONFragment(completion.extras.json);
						ev.is_narration = completion.isNarration;
					}
					emitEvent(TranslatedEvent(toJson(ev), rawLine));
				}
				return;
			}

			case "message_stop":
			{
				import cydo.protocol : TurnStopEvent;
				import std.algorithm : min;

				@JSONPartial static struct Abandoned
				{
					string api_message_id;
					int from_block_index;
				}
				if (currentMessageId_.length == 0)
					throw new ClaudeHistoryError("Claude message_stop without message_start", 0, "event.type");
				Nullable!Abandoned abandoned;
				try abandoned = decodeField!(Nullable!Abandoned)(abandonedBlocks);
				catch (Exception error)
					throw new ClaudeHistoryError(error.msg, 0, "abandoned_blocks");
				TurnStopEvent tsev;
				tsev.uuid = currentMessageId_;
				tsev.api_block_count = cast(int) activeItemIds_.length;
				if (!abandoned.isNull)
				{
					auto blocks = abandoned.get;
					if (blocks.api_message_id != currentMessageId_)
						throw new ClaudeHistoryError("Claude abandoned_blocks names a different API message",
							0, "abandoned_blocks.api_message_id");
					if (blocks.from_block_index < 0)
						throw new ClaudeHistoryError("Claude abandoned block index is negative",
							0, "abandoned_blocks.from_block_index");
					import cydo.protocol : ItemAbandonedEvent;
					tsev.api_block_count = min(tsev.api_block_count, blocks.from_block_index);
					auto abandonedItems = activeItemIds_[tsev.api_block_count .. $];
					foreach (itemId; abandonedItems)
						if (itemId in blockCompletions_)
							throw new ClaudeHistoryError("Claude abandoned a block with an assistant frame",
								0, "abandoned_blocks.from_block_index");
					foreach (itemId; abandonedItems)
					{
						if (itemId is null)
							continue;
						ItemAbandonedEvent ev;
						ev.item_id = itemId;
						emitEvent(TranslatedEvent(toJson(ev), null));
					}
				}
				emitEvent(TranslatedEvent(toJson(tsev), rawLine));
				currentMessageId_ = null;
				activeItemIds_ = null;
				activeItemTypes_ = null;
				activeToolInputDeltas_ = null;
				activeInitialToolInputs_ = null;
				blockCompletions_ = null;
				return;
			}
			case "message_start":
			{
				@JSONPartial static struct Message { @JSONOptional string id; }
				if (currentMessageId_.length > 0 || activeItemIds_.length > 0)
					throw new ClaudeHistoryError("Claude message_start while another message is open", 0, "event.type");
				auto message = decodeField!Message(inner.message);
				if (message.id.length == 0)
					throw new ClaudeHistoryError("Claude message_start without message.id", 0, "event.message.id");
				if (completeMessage_.id.length > 0)
					stopCompleteMessage();
				turnProcessing_ = true;
				currentMessageId_ = message.id;
				return;
			}
			case "message_delta":
				return; // drop

			default:
				return; // unknown inner events — drop
		}
	}

	@JSONPartial private static struct ClaudeBlock
	{
		string type;
		@JSONOptional string id;
		@JSONOptional string name;
		@JSONOptional JSONFragment input;
		@JSONOptional string text;
		@JSONOptional string thinking;
		@JSONOptional string signature;
		JSONExtras _extras;
	}
	@JSONPartial private static struct ClaudeMessage
	{
		@JSONOptional string id;
		@JSONOptional string model;
		@JSONOptional JSONFragment usage;
		@JSONOptional ClaudeBlock[] content;
	}
	// Full struct with JSONExtras to capture unknown top-level fields.
	// All known Claude Code fields are listed so they are not captured as extras.
	package(cydo) static struct ClaudeAssistant
	{
		@JSONOptional string parent_tool_use_id;
		@JSONOptional bool isSidechain;
		@JSONOptional bool is_api_error_message;
		@JSONOptional JSONFragment uuid;
		@JSONOptional string local_command_source;
		// “In a cloud session, after a safety refusal that leaves the turn’s artifact saves for the host to undo”. CyDo runs the CLI locally.
		@JSONOptional JSONFragment artifact_undo;
		// “Display-only: this frame’s one content block named the session’s plan file when it was made.” Live frames carry it only to VS Code.
		@JSONOptional JSONFragment names_plan_file;
		// “[A] host (the self-hosted runner, claude-code-server) writes [it] in Claude Code’s place when the session process fails to start or exits abnormally.” CyDo runs the CLI locally.
		@JSONOptional JSONFragment runner_exit;
		// “Uuids of the messages in which a usage limit refused the turn before this one.”
		// Deferred follow-up: retract the superseded refused turns as with retracted_message_uuids.
		@JSONOptional JSONFragment supersedes_limit_refusals;
		// “Row text for this message’s tool_use blocks, keyed by block id”.
		// Deferred follow-up: use native running, done and failed labels where provided.
		@JSONOptional JSONFragment tool_use_labels;
		ClaudeMessage message;
		/// Indexes into message.content of the thinking blocks the server
		/// tagged as narration. Claude Code decodes the tag from the block
		/// signature and reports it on live frames only; it is not
		/// persisted to the session file.
		@JSONOptional size_t[] narration_block_indexes;
		@JSONOptional string type;
		@JSONOptional string session_id;
		@JSONOptional string sessionId;
		@JSONOptional string agentId;
		@JSONOptional string parentUuid;
		@JSONOptional string requestId;
		@JSONOptional string cwd;
		@JSONOptional string gitBranch;
		@JSONName("version") @JSONOptional string version_;
		@JSONOptional string userType;
		@JSONOptional string timestamp;
		@JSONOptional string slug;
		@JSONOptional string permissionMode;
		@JSONOptional string entrypoint;
		@JSONOptional JSONFragment diagnostics;
		mixin ClaudeAssistantUnhandledFields;
		mixin ClaudeStdoutWriteClock;
		JSONExtras _extras;
	}

	/// Attach metadata to streamed blocks or materialize complete assistant
	/// frames (subagent replies and non-streaming API retries).
	private void translateAssistantLive(string rawLine)
	{
		import cydo.protocol : TurnDeltaEvent, UsageInfo;

		ClaudeAssistant raw;
		try
			raw = jsonParse!ClaudeAssistant(rawLine);
		catch (Exception e)
		{
			reportLiveParseFailure("translateAssistantLive: parse error", e);
			return;
		}

		if (raw.local_command_source.length)
		{
			import std.algorithm : map;
			import std.array : join;
			auto text = raw.message.content.map!(block => block.text).join("\n");
			emitEvent(TranslatedEvent(commandOutput(text, ClaudeCodeAgent.transcriptUuid(raw.uuid)), rawLine));
			return;
		}

		// A listed block with no thinking text gets ordinary thinking
		// treatment (Claude Code documents this for narration_block_indexes).
		bool isNarration(size_t idx)
		{
			import std.algorithm.searching : canFind;
			import std.string : strip;
			auto b = &raw.message.content[idx];
			return raw.narration_block_indexes.canFind(idx)
				&& b.type == "thinking" && b.thinking.strip().length > 0;
		}

		if (raw.is_api_error_message && raw.parent_tool_use_id.length == 0)
		{
			string errorText;
			foreach (ref b; raw.message.content)
				if (b.text.length > 0) errorText ~= b.text;
			TaskDiagnosticEvent ev;
			ev.severity = TaskDiagnosticSeverity.error;
			ev.subject = "Agent error";
			ev.body = errorText;
			emitEvent(TranslatedEvent(toJson(ev), rawLine));
			return;
		}

		void emitCompleteItems(string prefix, int offset)
		{
			import cydo.protocol : ItemStartedEvent, ItemCompletedEvent, decomposeToolName;

			foreach (idx, ref b; raw.message.content)
			{
				auto itemId = b.type == "tool_use" && b.id.length > 0
					? b.id : prefix ~ to!string(offset + idx);

				ItemStartedEvent startEv;
				startEv.item_id              = itemId;
				startEv.item_type            = b.type;
				startEv.parent_tool_use_id   = raw.parent_tool_use_id;
				startEv.is_sidechain         = raw.isSidechain;
				if (b.type == "tool_use")
				{
					decomposeToolName(b.name, startEv.name, startEv.tool_server, startEv.tool_source);
					startEv.input = b.input;
				}
				else
				{
					auto text = b.type == "thinking" && b.thinking.length > 0 ? b.thinking : b.text;
					startEv.text = text;
				}
				emitEvent(TranslatedEvent(toJson(startEv), rawLine));

				ItemCompletedEvent compEv;
				compEv.item_id = itemId;
				if (b.type == "tool_use")
					compEv.input = b.input;
				else
				{
					auto text = b.type == "thinking" && b.thinking.length > 0 ? b.thinking : b.text;
					compEv.text = text;
				}
				compEv.is_narration = isNarration(idx);
				compEv.extras = extrasToFragment(b._extras);
				emitEvent(TranslatedEvent(toJson(compEv), rawLine));
			}
		}

		// Sub-agent messages arrive as complete messages with parent_tool_use_id
		// set even in the live stream.  Emitting a TurnDeltaEvent for them would
		// corrupt the main streaming turn (M_main) by setting its parentToolUseId.
		// Process them like history messages instead (ItemStarted+Completed+TurnStop).
		if (raw.parent_tool_use_id.length > 0)
		{
			import cydo.protocol : TurnStopEvent;

			emitCompleteItems("cc-subagent-", 0);

			UsageInfo subUsage;
			if (raw.message.usage.json !is null && raw.message.usage.json.length > 0)
			{
				@JSONPartial static struct UP2 { @JSONOptional int input_tokens; @JSONOptional int output_tokens; }
				try
				{
					auto u = jsonParse!UP2(raw.message.usage.json);
					subUsage.input_tokens  = u.input_tokens;
					subUsage.output_tokens = u.output_tokens;
				}
				catch (Exception) {}
			}

			TurnStopEvent tsev;
			tsev.model              = raw.message.model;
			tsev.usage              = subUsage;
			tsev.parent_tool_use_id = raw.parent_tool_use_id;
			tsev.is_sidechain       = raw.isSidechain;
			tsev.uuid               = raw.message.id;
			tsev.extras = extrasToFragment(collectAllExtras(raw));
			emitEvent(TranslatedEvent(toJson(tsev), rawLine));
			return;
		}

		UsageInfo usage;
		if (raw.message.usage.json !is null && raw.message.usage.json.length > 0)
		{
			@JSONPartial static struct UP { @JSONOptional int input_tokens; @JSONOptional int output_tokens; }
			try
			{
				auto u = jsonParse!UP(raw.message.usage.json);
				usage.input_tokens  = u.input_tokens;
				usage.output_tokens = u.output_tokens;
			}
			catch (Exception) {}
		}

		if (currentMessageId_.length > 0)
		{
			if (raw.message.id != currentMessageId_)
				throw new ClaudeHistoryError("Claude assistant frame names a different API message", 0, "message.id");
			// Frame indexes are relative to the most recently started blocks.
			// The CLI can also append plugin blocks that were never streamed.
			if (raw.message.content.length <= activeItemIds_.length)
			{
				auto firstStreamIdx = activeItemIds_.length - raw.message.content.length;
				foreach (idx, ref b; raw.message.content)
				{
					BlockCompletion completion;
					completion.extras = extrasToFragment!OwnedJSONFragment(b._extras);
					completion.isNarration = isNarration(idx);
					auto itemId = activeItemIds_[firstStreamIdx + idx];
					enforce(itemId !is null, "assistant frame block has no started stream block");
					blockCompletions_[itemId] = completion;
				}
			}
		}
		else
		{
			if (raw.message.id.length == 0)
				throw new ClaudeHistoryError("Claude complete-only message requires an ID", 0, "message.id");
			completeMessage_.id = raw.message.id;
			completeMessage_.synthetic = raw.message.model == "<synthetic>";
			emitCompleteItems("cc-block-", completeMessage_.blockCount);
			completeMessage_.blockCount += cast(int) raw.message.content.length;
		}

		TurnDeltaEvent ev;
		ev.model              = raw.message.model;
		ev.usage              = usage;
		ev.parent_tool_use_id = raw.parent_tool_use_id;
		ev.is_sidechain       = raw.isSidechain;
		ev.uuid               = ClaudeCodeAgent.transcriptUuid(raw.uuid);
		ev.extras             = extrasToFragment(raw._extras);
		emitEvent(TranslatedEvent(toJson(ev), rawLine));
	}

	@JSONPartial private static struct ClaudeUserMsg { JSONFragment content; }
	@JSONPartial package(cydo) static struct ClaudeUser
	{
		ClaudeUserMsg message;
		@JSONOptional bool isReplay;
		@JSONOptional bool isSynthetic;
		@JSONOptional bool isMeta;
		@JSONOptional bool is_meta;
		@JSONOptional bool is_compact_summary;
		@JSONOptional string[] retracted_message_uuids;
		mixin ClaudeUserUnhandledFields;
		@JSONOptional bool isSteering;
		@JSONOptional bool pending;
		@JSONOptional JSONFragment uuid;
		@JSONOptional string parent_tool_use_id;
		@JSONOptional bool isSidechain;
		@JSONOptional JSONFragment toolUseResult;
		@JSONOptional JSONFragment tool_use_result;
	}

	private void normalizeUserLive(string rawLine, Nullable!string originKind)
	{
		import cydo.agent.drivers.claude_history_user : classifyClaudeScalarUser, ClaudeScalarUserKind;
		import cydo.protocol : ContentBlock, ItemStartedEvent, ItemResultEvent,
			TaskDiagnosticEvent, TaskDiagnosticSeverity, TurnRetractedEvent;

		ClaudeUser raw;
		try
			raw = jsonParse!ClaudeUser(rawLine);
		catch (Exception e)
		{
			reportLiveParseFailure("normalizeUserLive: parse error", e);
			return;
		}

		if (raw.retracted_message_uuids.length)
		{
			auto notice = TaskDiagnosticEvent("cydo/task_diagnostic",
				TaskDiagnosticSeverity.warning, "Response withdrawn",
				"Claude retried after it could not parse a tool call.");
			emitEvent(TranslatedEvent(toJson(TurnRetractedEvent(
				"turn/retracted", raw.retracted_message_uuids, notice)), rawLine));
		}

		auto isMeta = raw.isMeta || raw.is_meta;
		auto uuid = ClaudeCodeAgent.transcriptUuid(raw.uuid);
		auto contentJson = raw.message.content.json;
		if (contentJson is null || contentJson.length == 0)
			return;

		// Claude 2.1.330 reports native background-task completion without a user
		// echo. Its injected user row carries origin in the transcript.

		if (contentJson[0] == '"')
		{
			// String content → user_message item.
			string text;
			try text = jsonParse!string(contentJson);
			catch (Exception) {}
			auto kind = classifyClaudeScalarUser(text, isMeta, !originKind.isNull);
			if (kind == ClaudeScalarUserKind.localCommandRecord)
				return;
			if (kind == ClaudeScalarUserKind.commandOutput)
			{
				if (auto output = synthesizeCommandOutput(text))
					emitEvent(TranslatedEvent(commandOutput(output, uuid), rawLine));
				return;
			}

			ContentBlock cb;
			cb.type = "text";
			cb.text = text;

			ItemStartedEvent ev;
			ev.item_id   = "cc-user-msg";
			ev.item_type = "user_message";
			ev.content   = [cb];
			ev.is_replay   = raw.isReplay;
			ev.is_synthetic = raw.isSynthetic;
			ev.is_meta     = isMeta;
			ev.isCompactSummary = raw.is_compact_summary;
			ev.is_steering        = raw.isSteering || isAbsorbedReplay(raw.isReplay, uuid);
			ev.pending            = raw.pending;
			ev.uuid               = uuid;
			ev.parent_tool_use_id = raw.parent_tool_use_id;
			ev.is_sidechain       = raw.isSidechain;
			ev.native_origin = ClaudeHistoryUser.nativeOrigin(originKind);
			ev.local_command_recovery = ClaudeHistoryUser.localCommandKind(ev.content, !originKind.isNull,
				ev.is_synthetic || ev.is_meta || ev.isCompactSummary);
			emitEvent(TranslatedEvent(toJson(ev), rawLine));
		}
		else if (contentJson[0] == '[')
		{
			// Array content — tool_results and/or text/image blocks.
			@JSONPartial
			static struct ImageSource
			{
				@JSONOptional string data;
				@JSONOptional string media_type;
			}
			@JSONPartial
			static struct ContentItem
			{
				string type;
				@JSONOptional string tool_use_id;
				@JSONOptional JSONFragment content;
				@JSONOptional bool is_error;
				@JSONOptional string text;
				@JSONOptional ImageSource source;
			}
			ContentItem[] items;
			try items = jsonParse!(ContentItem[])(contentJson);
			catch (Exception e)
			{
				reportLiveParseFailure("normalizeUserLive: content parse error", e);
				return;
			}

			// Collect user content blocks (text + image); emit tool_results separately.
			ContentBlock[] userBlocks;
			foreach (ref item; items)
			{
				if (item.type == "tool_result")
				{
					ItemResultEvent ev;
					ev.item_id  = item.tool_use_id;
					auto cj = item.content.json;
					if (cj is null || cj.length == 0)
						ev.content = JSONFragment(`[{"type":"text","text":""}]`);
					else if (cj[0] == '"')
						ev.content = JSONFragment(`[{"type":"text","text":` ~ cj ~ `}]`);
					else
						ev.content = item.content;
					ev.is_error = item.is_error;
					if (raw.toolUseResult.json !is null && raw.toolUseResult.json.length > 0)
						ev.tool_result = raw.toolUseResult;
					else if (raw.tool_use_result.json !is null && raw.tool_use_result.json.length > 0)
						ev.tool_result = raw.tool_use_result;
					emitEvent(TranslatedEvent(toJson(ev), rawLine));
				}
				else if (item.type == "text")
				{
					ContentBlock cb;
					cb.type = "text";
					cb.text = item.text;
					userBlocks ~= cb;
				}
				else if (item.type == "image")
				{
					ContentBlock cb;
					cb.type       = "image";
					cb.data       = item.source.data;
					cb.media_type = item.source.media_type;
					userBlocks ~= cb;
				}
			}

			if (userBlocks.length > 0)
			{
				ItemStartedEvent ev;
				ev.item_id   = "cc-user-msg";
				ev.item_type = "user_message";
				ev.content   = userBlocks;
				ev.is_replay   = raw.isReplay;
				ev.is_synthetic = raw.isSynthetic;
				ev.is_meta     = isMeta;
				ev.isCompactSummary = raw.is_compact_summary;
				ev.is_steering        = raw.isSteering || isAbsorbedReplay(raw.isReplay, uuid);
				ev.pending            = raw.pending;
				ev.uuid               = uuid;
				ev.parent_tool_use_id = raw.parent_tool_use_id;
				ev.is_sidechain       = raw.isSidechain;
				ev.native_origin = ClaudeHistoryUser.nativeOrigin(originKind);
				ev.local_command_recovery = ClaudeHistoryUser.localCommandKind(ev.content, !originKind.isNull,
					ev.is_synthetic || ev.is_meta || ev.isCompactSummary);
				emitEvent(TranslatedEvent(toJson(ev), rawLine));
			}
		}
	}
}

@("Claude live discovery tracks local-agent starts and outcomes")
unittest
{
	auto session = new ClaudeCodeSession("true", "owner");
	scope (exit) killAndAwaitExit(session);
	ResourceDiscovery[] discoveries;
	session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
		if (!discovery.toolUseId.length)
			return false;
		discoveries ~= discovery;
		return true;
	};
	session.translateLiveLine(`{"type":"system","subtype":"task_started","task_id":"a2",`
		~ `"task_type":"local_agent","parent_task_id":"a1","description":"Nested","run_id":"r1"}`);
	assert(discoveries.length == 0);
	enum metadata = `{"type":"agent_metadata","toolUseId":"launch-child","parentAgentId":"a1",`
		~ `"agentType":"general-purpose","description":"Nested"}`;
	session.translateLiveLine(`{"type":"transcript_mirror","filePath":"/p/owner/subagents/agent-a2.jsonl",`
		~ `"entries":[` ~ metadata ~ `]}`);
	assert(discoveries == [ResourceDiscovery(TaskResource(TaskResourceKind.claude_subagent, "a2"),
		"a1", "Nested", ResourceRunState.running, toolUseId: "launch-child", runId: "r1",
		discoverySource: metadata)]);
	session.translateLiveLine(`{"type":"system","subtype":"task_started","task_id":"b1",`
		~ `"task_type":"local_bash","parent_task_id":"a2","description":"Bash"}`);
	session.translateLiveLine(`{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed"}`);
	assert(discoveries.length == 1);
	session.translateLiveLine(`{"type":"transcript_mirror","filePath":"/p/owner/subagents/agent-a2.jsonl",`
		~ `"entries":[{"type":"agent_metadata","toolUseId":"launch-child","agentType":"general-purpose","finished":true}]}`);
	assert(discoveries.length == 1);

	TaskResource forwarded;
	session.onResourceRows = (TaskResource resource, string[]) { forwarded = resource; };
	session.translateLiveLine(`{"type":"transcript_mirror","filePath":"/p/owner/subagents/agent-a3.jsonl",`
		~ `"entries":[{"type":"assistant","uuid":"untracked"}]}`);
	assert(forwarded == TaskResource(TaskResourceKind.claude_subagent, "a3"));
	assert(discoveries.length == 1);

	session.translateLiveLine(`{"type":"system","subtype":"task_notification","task_id":"a2","status":"completed","run_id":"r1"}`);
	assert(discoveries.length == 2);
	auto expected = discoveries[0];
	expected.runState = ResourceRunState.finished;
	assert(discoveries[1] == expected);
}

@("Claude revival discovery preserves the original launch tool-use ID")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;

	enum capture = import("claude-virtual/revived-live-routing.jsonl");
	auto session = new ClaudeCodeSession("true", "bf744ec4-a162-47c2-9674-9af17b75f05e");
	scope (exit) killAndAwaitExit(session);
	ResourceDiscovery[] discoveries;
	session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
		if (!discovery.toolUseId.length)
			return false;
		discoveries ~= discovery;
		return true;
	};
	foreach (line; capture.jsonlRows)
		session.translateLiveLine(line);
	assert(discoveries.length == 4);
	foreach (discovery; discoveries)
	{
		assert(discovery.resource.id == "aed2b82bd39699839");
		assert(discovery.toolUseId == "toolu_mock_00001");
	}
}

@("Native nested revival preserves launch identity across both runs")
unittest
{
	import std.array : array;
	import cydo.foundation.text.jsonl : jsonlRows;

	enum capture = import("claude-virtual/nested-revival-lifecycle.jsonl");
	auto frames = capture.jsonlRows.array;
	foreach (first; [0, 3])
	{
		auto session = new ClaudeCodeSession(SessionConfig.init, "a2da1062-38b2-432a-8b54-f39ce9259971");
		ResourceDiscovery[] discoveries;
		TranslatedEvent[] output;
		session.onOutput = (TranslatedEvent event) { output ~= event; };
		session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
			if (!discovery.toolUseId.length)
				return false;
			discoveries ~= discovery;
			return true;
		};
		foreach (i, line; frames[first .. $])
		{
			if (first == 0 && i == 4)
			{
				auto previous = output.length;
				session.translateLiveLine(frames[0]);
				assert(output.length == previous + 1 && output[$ - 1].raw == frames[0]);
			}
			session.translateLiveLine(line);
		}
		assert(discoveries.length == (first == 0 ? 4 : 1));
		foreach (discovery; discoveries)
		{
			assert(discovery.resource.id == "a3663792fbd53334f");
			assert(discovery.parentId == "a1d9b13e52d65fce9");
			assert(discovery.title == "test subtask");
			assert(discovery.toolUseId == "toolu_mock_00002");
		}
		if (first == 0)
		{
			assert(discoveries[0].runId == "0mx31t9vs-4190e74d");
			assert(discoveries[1].runId == discoveries[0].runId);
			assert(discoveries[1].runState == ResourceRunState.finished);
			assert(discoveries[2].runId == "0mx31tbpt-d83e6e55");
			assert(discoveries[2].runState == ResourceRunState.running);
		}
		assert(discoveries[$ - 1].runId == "0mx31tbpt-d83e6e55");
		assert(discoveries[$ - 1].runState == ResourceRunState.finished);
	}
}

@("Claude stop_task propagates the native refusal")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("true");
	scope (exit) killAndAwaitExit(session);
	auto initId = session.pendingControlRequests_.keys[0];
	session.translateLiveLine(`{"type":"control_response","response":{"request_id":"`
		~ initId ~ `",` ~ claudeTestInitialize ~ `}}`);
	drainNextTicks();
	string error;
	session.stopSubagent("a2").then(() {
		assert(false, "Claude refused stop_task");
	}, (Exception e) {
		error = e.msg;
	}).ignoreResult();
	auto id = pendingTestControlRequestId(session);
	session.translateLiveLine(`{"type":"control_response","response":{"request_id":"`
		~ id ~ `","subtype":"error","error":"Task a2 cannot be stopped"}}`);
	drainNextTicks();
	assert(error == "Claude refused the control request: Task a2 cannot be stopped");
}

@("Claude control-response promises retain detached payloads")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession(SessionConfig.init, null);
	auto promise = new Promise!OwnedJSONFragment;
	session.pendingControlRequests_["usage"] = ClaudeCodeSession.PendingControlRequest(promise);

	enum payload = `{"used":42}`;
	immutable(void)* frameBlock;
	{
		string frame = `{"type":"control_response","response":{"request_id":"usage",`
			~ `"subtype":"success","response":` ~ payload ~ `},"padding":"`
			~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
		frameBlock = GC.addrOf(frame.ptr);
		assert(frameBlock !is null);
		session.translateLiveLine(frame);
	}

	string retained;
	promise.then((OwnedJSONFragment response) { retained = response.json; }).ignoreResult();
	drainNextTicks();
	assert(retained == payload);
	auto retainedBlock = GC.addrOf(retained.ptr);
	assert(retainedBlock is retained.ptr && retainedBlock !is frameBlock,
		"Control-response payload aliases the ingress frame");
}

@("Claude nested mirror frames route after their subagents are discovered")
unittest
{
	import std.algorithm : map;
	import std.array : array;
	import std.path : baseName;
	import cydo.foundation.text.jsonl : jsonlRows;

	@JSONPartial static struct Frame
	{
		string type;
		@JSONOptional string filePath;
		@JSONOptional JSONFragment[] entries;
	}

	enum captured = import("claude-virtual/nested-live-routing.jsonl");
	enum ownerId = "baa8b8e5-bc3f-4477-8518-7250fc10c10f";
	auto session = new ClaudeCodeSession("true", ownerId);
	scope (exit) killAndAwaitExit(session);
	bool[string] discovered;
	size_t routed;
	string expectedFile;
	import std.json : JSONValue, parseJSON;
	JSONValue[] expectedRows;
	session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
		if (!discovery.toolUseId.length)
			return false;
		discovered[discovery.resource.id] = true;
		return true;
	};
	session.onResourceRows = (TaskResource resource, string[] rows) {
		assert(resource.kind == TaskResourceKind.claude_subagent);
		assert(resource.id in discovered);
		assert("agent-" ~ resource.id ~ ".jsonl" == expectedFile);
		assert(rows.map!(row => parseJSON(row)).array == expectedRows);
		routed++;
	};
	foreach (line; captured.jsonlRows)
	{
		auto frame = jsonParse!Frame(line);
		auto previous = routed;
		if (frame.type == "transcript_mirror")
		{
			expectedFile = baseName(frame.filePath);
			expectedRows = frame.entries.map!(entry => parseJSON(entry.json)).array;
		}
		session.translateLiveLine(line);
		assert(routed == previous + (frame.type == "transcript_mirror" ? 1 : 0));
	}
	assert(discovered.length == 3 && routed == 15);
}

unittest
{
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] order;
	session.onNativeSessionStarted = (string sessionId) {
		order ~= "native:" ~ sessionId;
	};
	session.onOutput = (TranslatedEvent event) { order ~= "output"; };
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"claude-native-id","claude_code_version":"fixture"}`);
	assert(order.length >= 2
		&& order[0] == "native:claude-native-id"
		&& order[1] == "output",
		"Claude must deliver its native ID before translated session initialization");

	auto lateSession = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(lateSession);
	lateSession.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"claude-late-id","claude_code_version":"fixture"}`);
	string delivered;
	lateSession.onNativeSessionStarted = (string sessionId) { delivered = sessionId; };
	assert(delivered == "claude-late-id");
}

@("JSON ingress 2: Claude keeps the assistant message ID in its own allocation")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto session = new ClaudeCodeSession("true");
	scope (exit) killAndAwaitExit(session);
	auto line = `{"type":"assistant","message":{"id":"message-id","content":[{"type":"text","text":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}]}}`;
	auto lineBlock = GC.addrOf(line.ptr);
	assert(lineBlock !is null);
	session.translateLiveLine(line);
	assert(session.completeMessage_.id == "message-id");
	assert(GC.addrOf(session.completeMessage_.id.ptr) !is lineBlock, "assistant message ID aliases stdout");
}

@("JSON ingress 3: Claude transcript mirror retains exact bytes in a row-sized allocation")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto session = new ClaudeCodeSession("true");
	scope (exit) killAndAwaitExit(session);
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);

	const(char)[] entries;
	session.observeMirrorEntriesForTest = (json) { entries = json; };
	const(string)[] received;
	session.onTranscriptRows = (rows) { received = rows; };
	enum small = `{"type":"queue-operation","content":"<literal>\u003c" }`;
	auto large = `{"type":"user","uuid":"user-row","message":{"content":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}}`;
	auto frame = `{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[`
		~ large ~ "," ~ small ~ "]}";
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);
	session.translateLiveLine(frame);
	assert(received == [large, small]);
	auto entriesBlock = GC.addrOf(entries.ptr);
	assert(entriesBlock is frameBlock, "mirror entries do not borrow from stdout");
	foreach (row; received)
	{
		auto rowBlock = GC.addrOf(row.ptr);
		assert(rowBlock !is entriesBlock, "mirror row aliases the entries fragment");
		assert(rowBlock !is frameBlock, "mirror row aliases stdout");
	}
}

@("JSON ingress 4: Claude history replay owns the decoded row UUID")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto line = `{"type":"assistant","uuid":"record-id","message":{"id":"message-id",`
		~ `"content":[{"type":"text","text":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}]}}`;
	auto lineBlock = GC.addrOf(line.ptr);
	assert(lineBlock !is null);
	auto row = ClaudeCodeAgent.parseHistoryRow(line);
	assert(row.kind == ClaudeCodeAgent.HistoryRowKind.assistant && row.uuid == "record-id");
	assert(GC.addrOf(row.uuid.ptr) !is lineBlock, "decoded history UUID aliases the row");
	assert(GC.addrOf(row.uuid.ptr) !is GC.addrOf(row.wire.uuid.json.ptr), "decoded UUID aliases its JSON fragment");
}

@("JSON ingress 5: Claude history replay borrows message and content from the row")
unittest
{
	enum rowPrefix = `{"type":"assistant","uuid":"record-id","message":`;
	enum messagePrefix = `{"id":"message-id","content":`;
	enum content = `[{"type":"text","text":"Hello from history"}]`;
	enum message = messagePrefix ~ content ~ "}";
	auto line = (rowPrefix ~ message ~ "}").idup;

	auto row = ClaudeCodeAgent.parseHistoryRow(line);
	assert(row.kind == ClaudeCodeAgent.HistoryRowKind.assistant);
	assert(row.uuid == "record-id" && row.messageId == "message-id");
	assert(row.wire.message.json == message);
	assert(row.message.content.json == content);
	assert(row.wire.message.json.ptr is line.ptr + rowPrefix.length,
		"history message does not borrow from the row");
	assert(row.message.content.json.ptr is line.ptr + rowPrefix.length + messagePrefix.length,
		"history message content does not borrow from the row");
}

// Main transcript rows are delivered in the order they appeared in the frame.
unittest
{
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);

	string[] persisted;
	session.onNativeSessionPersisted = (id) { persisted ~= id; };
	assert(persisted.length == 0);

	enum first = `{"type":"user","uuid":"user-row"}`;
	enum second = `{"type":"queue-operation","content":"<literal>\u003c" }`;
	enum third = `{"type":"attachment","uuid":"attachment-row","rendered":"<system-reminder>"}`;
	enum bookkeeping = `{"type":"last-prompt"}`;
	const(string)[] received;
	session.onTranscriptRows = (const(string)[] rows) {
		assert(persisted.length == (rows[0] == first ? 1 : 0));
		received ~= rows;
	};
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[`
		~ second ~ "," ~ bookkeeping ~ "]}");
	assert(persisted.length == 0);
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[`
		~ first ~ "," ~ second ~ "," ~ third ~ "]}");
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[`
		~ first ~ "]}");
	assert(received == [second, bookkeeping, first, second, third, first]);
	assert(persisted == ["mirror-session"]);
}

// Subagent transcripts and metadata never reach the main transcript tracker.
unittest
{
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);
	session.onNativeSessionPersisted = (id) { assert(false, "Subagent rows cannot confirm persistence"); };
	size_t deliveries;
	session.onTranscriptRows = (const(string)[] rows) { ++deliveries; };

	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session/subagents/agent-x.jsonl",`
		~ `"entries":[{"type":"user","uuid":"subagent-row"},{"type":"agent_metadata"}]}`);
	assert(deliveries == 0);
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session/subagents/agent-x.meta.json",`
		~ `"entries":[{"type":"agent_metadata"}]}`);
	assert(deliveries == 0);
}

@("Claude resume accepts UUID-less main rows before init")
unittest
{
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true", "resumed-id");
	scope(exit) killAndAwaitExit(session);
	string[] order;
	string[][] received;
	session.onTranscriptRows = (const(string)[] rows) {
		import std.algorithm : map;
		import std.array : array;

		order ~= "rows";
		received ~= rows.map!(row => row.idup).array;
	};
	session.onNativeSessionStarted = (id) { order ~= "started:" ~ id; };

	string[] persisted;
	session.onNativeSessionPersisted = (id) { persisted ~= id; };
	enum frame = `{"type":"transcript_mirror","filePath":"/p/resumed-id.jsonl","entries":[`;
	enum mode = `{"type":"mode","mode":"normal","sessionId":"resumed-id"}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","sessionId":"resumed-id","content":"hello"}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue","sessionId":"resumed-id"}`;
	enum tools = `{"type":"tools-used","sessionId":"resumed-id","tools":[]}`;
	auto source = (frame ~ mode ~ "]}").dup;
	session.translateLiveLine(cast(string) source);
	source[] = 'x';
	session.translateLiveLine(frame ~ enqueue ~ "," ~ dequeue ~ "," ~ tools ~ "]}");
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/p/resumed-id/subagents/agent-x.jsonl",`
		~ `"entries":[{"type":"agent_metadata"}]}`);
	assert(received.length == 0 && order.length == 0 && persisted.length == 0);

	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"resumed-id","claude_code_version":"fixture"}`);
	assert(order == ["started:resumed-id", "rows"]);
	assert(received == [[mode, enqueue, dequeue, tools]] && persisted == ["resumed-id"]);
	enum user = `{"type":"user","uuid":"prompt"}`;
	session.translateLiveLine(frame ~ user ~ "]}");
	assert(received == [[mode, enqueue, dequeue, tools], [user]] && persisted == ["resumed-id"]);
}

@("Claude drops buffered mirrors if the process exits before init")
unittest
{
	auto session = new ClaudeCodeSession("true", "resumed-id");
	bool delivered;
	session.onTranscriptRows = (const(string)[]) { delivered = true; };
	session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/p/resumed-id.jsonl",`
		~ `"entries":[{"type":"queue-operation","operation":"dequeue","sessionId":"resumed-id"}]}`);
	killAndAwaitExit(session);
	assert(!delivered);
}

@("Claude resume rejects pre-init conversation rows, foreign paths and a mismatched init")
unittest
{
	import std.exception : collectException;

	bool registered;
	auto session = new ClaudeCodeSession("true", "resumed-id",
		historyPathRegistrar: (string id, string cwd) { registered = true; });
	scope(exit) killAndAwaitExit(session);
	session.onTranscriptRows = (const(string)[] rows) {
		assert(false, "Rejected resume mirror rows must not reach the handler");
	};

	auto conversation = collectException(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/p/resumed-id.jsonl",`
		~ `"entries":[{"type":"user","uuid":"prompt"}]}`));
	assert(conversation && conversation.msg ==
		"Claude transcript mirror carried a conversation row before session init");
	auto foreign = collectException(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/p/other-id.jsonl",`
		~ `"entries":[{"type":"mode","mode":"normal","sessionId":"other-id"}]}`));
	assert(foreign && foreign.msg ==
		"Claude transcript mirror path belongs to another session: /p/other-id.jsonl");
	auto mismatch = collectException(session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"other-id","cwd":"/p","claude_code_version":"fixture"}`));
	assert(mismatch && mismatch.msg == "Claude resumed under a different native session ID");
	assert(!registered);
}

@("Claude can rename a fresh session before init")
unittest
{
	import std.array : join;
	import std.exception : collectException;

	// Claude Code 2.1.330 emits the title and agent name mirrors around
	// session_title_changed when /rename test is the first input.
	enum id = "a0648377-3414-4e42-bdc6-e2c80002dd02";
	enum frame = `{"type":"transcript_mirror","filePath":"/project/` ~ id ~ `.jsonl","entries":[`;
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] order;
	string[][] received;
	session.onTranscriptRows = (const(string)[] rows) {
		import std.algorithm : map;
		import std.array : array;

		order ~= "rows";
		received ~= rows.map!(row => row.idup).array;
	};
	session.onNativeSessionStarted = (string sessionId) { order ~= "started:" ~ sessionId; };

	enum title = `{"type":"custom-title","customTitle":"test","sessionId":"` ~ id ~ `"}`;
	enum name = `{"type":"agent-name","agentName":"test","sessionId":"` ~ id ~ `"}`;
	string[] failures;
	foreach (line; [
		frame ~ title ~ "]}",
		`{"type":"system","subtype":"session_title_changed","title":"test",`
			~ `"uuid":"79fb6452-c4f6-4c73-a179-218c5585d385","session_id":"` ~ id ~ `"}`,
		frame ~ name ~ "]}",
		`{"type":"system","subtype":"init","session_id":"` ~ id ~ `","cwd":"/project",`
			~ `"model":"claude-sonnet-5-5","claude_code_version":"fixture",`
			~ `"mcp_servers":[{"name":"cydo","status":"connected"}]}`,
	])
	{
		if (auto failure = collectException(session.translateLiveLine(line)))
			failures ~= "Failed to process agent stdout: " ~ failure.msg;
	}
	assert(order == ["started:" ~ id, "rows"]);
	assert(failures.length == 0, failures.join("\n"));
	assert(received == [[title, name]]);
	enum user = `{"type":"user","uuid":"prompt"}`;
	session.translateLiveLine(frame ~ user ~ "]}");
	assert(received == [[title, name], [user]]);
}

@("Claude fresh pre-init mirrors reject foreign sessions and conversation rows")
unittest
{
	import std.exception : assertThrown, collectException;

	enum id = "a0648377-3414-4e42-bdc6-e2c80002dd02";
	enum other = "79fb6452-c4f6-4c73-a179-218c5585d385";
	bool registered;
	auto session = new ClaudeCodeSession("true",
		historyPathRegistrar: (string id, string cwd) { registered = true; });
	scope(exit) killAndAwaitExit(session);
	auto mirror(string path, string row)
	{
		return `{"type":"transcript_mirror","filePath":"/project/` ~ path ~
			`","entries":[` ~ row ~ "]}";
	}

	enum mode = `{"type":"mode","mode":"normal"}`;
	assertThrown(session.translateLiveLine(mirror(id ~ "/subagents/agent-x.jsonl", mode)));
	assertThrown(session.translateLiveLine(mirror(other ~ ".jsonl", `{"type":"user","uuid":"prompt"}`)));
	assertThrown(session.translateLiveLine(mirror(other ~ ".jsonl",
		`{"type":"mode","sessionId":"` ~ id ~ `"}`)));
	session.translateLiveLine(mirror(id ~ ".jsonl", mode));
	assertThrown(session.translateLiveLine(mirror(other ~ ".jsonl", mode)));
	auto mismatch = collectException(session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"` ~ other ~ `","cwd":"/project"}`));
	assert(mismatch && mismatch.msg ==
		"Claude session init disagrees with the pre-init transcript mirror session ID");
	assert(!registered);
}

@("Claude validates mirror path and frame shape before delivery")
unittest
{
	import std.exception : assertThrown, collectException;

	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);
	int deliveries;
	session.onTranscriptRows = (const(string)[] rows) { ++deliveries; };

	assertThrown(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/foreign-session.jsonl",`
		~ `"entries":[{"type":"user","uuid":"user-row"}]}`));
	assertThrown(session.translateLiveLine(
		`{"type":"transcript_mirror","entries":[{"type":"user","uuid":"user-row"}]}`));
	auto nullPath = collectException(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":null,"entries":[]}`));
	assert(nullPath && nullPath.msg == "Claude transcript mirror filePath must be a string");
	auto nonObject = collectException(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[42]}`));
	assert(nonObject && nonObject.msg == "Claude transcript mirror entry must be a JSON object");
	foreach (path; ["/project/mirror-session.jsonl", "/project/mirror-session/subagents/agent-x.jsonl"])
	{
		auto frame = `{"type":"transcript_mirror","filePath":"` ~ path ~ `"`;
		assertThrown(session.translateLiveLine(frame ~ `}`));
		foreach (entries; ["null", "{}"])
		{
			auto nonArray = collectException(session.translateLiveLine(
				frame ~ `,"entries":` ~ entries ~ "}"));
			assert(nonArray && nonArray.msg == "Claude transcript mirror entries must be an array");
		}
	}
	assert(deliveries == 0);
}

@("Claude main mirror delivery requires a handler")
unittest
{
	import std.exception : collectException;

	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);
	auto failure = collectException(session.translateLiveLine(
		`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[]}`));
	assert(failure && failure.msg == "Claude main transcript mirror requires a row handler");
}

// Each main conversation row must carry its own UUID.
unittest
{
	import std.exception : collectException;

	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"mirror-session","claude_code_version":"fixture"}`);

	session.onTranscriptRows = (const(string)[] rows) {
		assert(false, "Malformed mirror rows must not reach the handler");
	};
	foreach (rowType; ["user", "assistant", "attachment", "system"])
		foreach (uuidField; ["", `,"uuid":42`])
		{
			auto failure = collectException(session.translateLiveLine(
				`{"type":"transcript_mirror","filePath":"/project/mirror-session.jsonl","entries":[{"type":"`
				~ rowType ~ `"` ~ uuidField ~ `}]}`));
			assert(failure && failure.msg == "Claude transcript mirror " ~ rowType ~ " row has no UUID");
		}
}

@("Claude permission prompts retain detached tool input")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	PermissionPrompt retained;
	session.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation) {
		retained = prompt;
		return new Promise!string;
	};

	session.onToolPermissionRequestWithdrawn = (string toolUseId) { assert(toolUseId == "tool-id"); };

	enum input = `{"command":"pwd"}`;
	string frame = `{"type":"control_request","request_id":"permission","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"tool-id","input":`
		~ input ~ `},"padding":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);
	session.translateLiveLine(frame);

	assert(retained.input.json == input);
	auto retainedBlock = GC.addrOf(retained.input.json.ptr);
	assert(retainedBlock is retained.input.json.ptr && retainedBlock !is frameBlock,
		"Permission prompt input aliases the ingress frame");
}

// can_use_tool requests reach the permission handler; a cancel for a pending
// request withdraws it, and a cancel for an unknown request is ignored.
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	PermissionPrompt[] requests;
	PermissionEscalation[] escalations;
	string[] withdrawn;
	session.onToolPermissionRequest = (PermissionPrompt req, PermissionEscalation escalation) {
		requests ~= req;
		escalations ~= escalation;
		return new Promise!string;
	};
	session.onToolPermissionRequestWithdrawn = (string toolUseId) { withdrawn ~= toolUseId; };

	session.translateLiveLine(`{"type":"control_request","request_id":"req-1","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1",`
		~ `"input":{"command":"touch x"},"permission_suggestions":[]}}`);
	assert(requests.length == 1);
	assert(requests[0].toolUseId == "toolu_1");
	assert(requests[0].toolName == "Bash");
	assert(!requests[0].allowForSession && requests[0].denyReason);
	assert(requests[0].input.json == `{"command":"touch x"}`);
	assert(escalations == [PermissionEscalation.safetyCheck]);

	session.translateLiveLine(`{"type":"control_request","request_id":"req-2","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_2",`
		~ `"input":{"command":"cat x | rm -rf /"},"decision_reason_type":"subcommandResults",`
		~ `"decision_reason":"Dangerous rm operation on critical path: /"}}`);
	assert(requests[1].reason == "Dangerous rm operation on critical path: /");
	session.translateLiveLine(`{"type":"control_request","request_id":"req-3","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_3",`
		~ `"input":{},"decision_reason_type":"hook","decision_reason":""}}`);
	assert(escalations[2] == PermissionEscalation.policyAsk);
	assert(requests[2].reason.length == 0);
	session.translateLiveLine(`{"type":"control_request","request_id":"req-4","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_4",`
		~ `"input":{},"decision_reason_type":"hook","decision_reason":"Production systems need an explicit request",`
		~ `"decision_reason_hook_event":"PreToolUse","decision_reason_hook_source":"settings"}}`);
	assert(escalations[3] == PermissionEscalation.policyAsk);
	assert(requests[3].reason == "Production systems need an explicit request");

	session.translateLiveLine(`{"type":"control_cancel_request","request_id":"req-other"}`);
	assert(withdrawn.length == 0);
	session.translateLiveLine(`{"type":"control_cancel_request","request_id":"req-1"}`);
	assert(withdrawn == ["toolu_1"]);
	session.translateLiveLine(`{"type":"control_cancel_request","request_id":"req-1"}`);
	assert(withdrawn == ["toolu_1"]);
}

version (unittest) private string elicitationFrame(string requestId, string request)
{
	return `{"type":"control_request","request_id":"` ~ requestId
		~ `","request":{"subtype":"elicitation","mcp_server_name":"fx","message":"m",` ~ request ~ `}}`;
}

version (unittest) private enum emptyFormRequest =
	`"mode":"form","requested_schema":{"type":"object","properties":{}},"property_order":[]`;

version (unittest) private string elicitationAnswer(string requestId, string action)
{
	return toJson(ClaudeControlResponse.success(requestId,
		JSONFragment(`{"action":"` ~ action ~ `"}`)));
}

@("Claude End cancels open elicitations before closing stdin, and later ones too")
unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("claude", null, ["sh", "-c",
		"IFS= read -r initialize; exec cat >&2"]);
	string[] shown, settled, stdinLines;
	session.onDialogRequested = (AgentDialog dialog) { shown ~= dialog.id; };
	session.onDialogSettled = (string id) { settled ~= id; };
	session.onStderr = (string line) { stdinLines ~= line; };

	session.translateLiveLine(elicitationFrame("open", emptyFormRequest));
	session.cancelDialogsForEnd();
	assert(shown == ["open"] && settled == ["open"]);
	session.translateLiveLine(elicitationFrame("late", emptyFormRequest));
	session.respondDialog("open", AgentDialogOutcome(AgentDialogResult.declined));
	session.end(EndMode.finishTurn);
	assert(session.inputClosed);
	socketManager.loop();

	assert(shown == ["open"] && settled == ["open"]);
	assert(stdinLines == [elicitationAnswer("open", "cancel"), elicitationAnswer("late", "cancel")]);
}

@("Claude answers an elicitation before End closes its stdin")
unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("claude", null, ["sh", "-c",
		"IFS= read -r initialize; exec cat >&2"]);
	string[] settled, stdinLines;
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) { settled ~= id; };
	session.onStderr = (string line) { stdinLines ~= line; };

	session.translateLiveLine(elicitationFrame("open", emptyFormRequest));
	session.end(EndMode.finishTurn);
	assert(settled == ["open"]);
	socketManager.loop();
	assert(stdinLines == [elicitationAnswer("open", "cancel")]);
}

@("Claude exit withdraws open and unacknowledged elicitations")
unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("claude", null, ["sh", "-c",
		"IFS= read -r initialize; exec cat >&2"]);
	string[] settled;
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) { settled ~= id; };

	session.translateLiveLine(elicitationFrame("open", emptyFormRequest));
	session.translateLiveLine(elicitationFrame("answered", emptyFormRequest));
	session.respondDialog("answered", AgentDialogOutcome(AgentDialogResult.declined));
	assert(settled.length == 0);
	session.kill();
	socketManager.loop();

	import std.algorithm : sort;
	assert(settled.sort.release == ["answered", "open"]);
}

@("Claude settles once, at exit, a dialog it can no longer answer")
unittest
{
	import ae.net.asockets : socketManager;
	import std.algorithm : sort;

	auto session = new ClaudeCodeSession("claude", null, ["sh", "-c",
		"IFS= read -r initialize; exec cat >&2"]);
	string[] settled, stdinLines;
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) { settled ~= id; };
	session.onStderr = (string line) { stdinLines ~= line; };

	session.translateLiveLine(elicitationFrame("answered", emptyFormRequest));
	session.translateLiveLine(elicitationFrame("expired", emptyFormRequest));
	// As when the process is reaped with its output still draining.
	session.process.closeInput();
	session.respondDialog("answered", AgentDialogOutcome(AgentDialogResult.declined));
	session.expireDialog("expired");
	assert(settled.length == 0);
	socketManager.loop();

	assert(settled.sort.release == ["answered", "expired"]);
	assert(stdinLines.length == 0);
}

@("Claude does not settle again on the echo of an answer End sent")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] settled;
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) { settled ~= id; };

	session.translateLiveLine(elicitationFrame("open", emptyFormRequest));
	session.cancelDialogsForEnd();
	session.translateLiveLine(elicitationAnswer("open", "cancel"));
	assert(settled == ["open"]);
}

@("Claude settles an elicitation on the CLI's echo or cancel frame")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] settled;
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) { settled ~= id; };

	session.translateLiveLine(elicitationFrame("echoed", emptyFormRequest));
	session.respondDialog("echoed", AgentDialogOutcome(AgentDialogResult.declined));
	assert(settled.length == 0);
	session.translateLiveLine(elicitationAnswer("echoed", "decline"));
	assert(settled == ["echoed"]);

	// The withdrawal crossed our answer, which the CLI then does not echo.
	session.translateLiveLine(elicitationFrame("crossed", emptyFormRequest));
	session.respondDialog("crossed", AgentDialogOutcome(AgentDialogResult.declined));
	session.translateLiveLine(`{"type":"control_cancel_request","request_id":"crossed"}`);
	assert(settled == ["echoed", "crossed"]);
}

@("Claude continues only the URL elicitation a completion notice names")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onDialogRequested = (AgentDialog dialog) {};
	session.onDialogSettled = (string id) {};
	enum url = `"mode":"url","url":"https://example.com"`;
	void completed(string server, string id)
	{
		session.translateLiveLine(`{"type":"system","subtype":"elicitation_complete",`
			~ `"mcp_server_name":"` ~ server ~ `","elicitation_id":"` ~ id ~ `"}`);
	}

	// A notice can arrive before its request, and a request can have no ID.
	completed("fx", "one");
	session.translateLiveLine(elicitationFrame("one", url ~ `,"elicitation_id":"one"`));
	session.translateLiveLine(elicitationFrame("anonymous", url));
	completed("other", "one");
	completed("fx", "two");
	completed("fx", "");
	assert(session.pendingElicitations_.length == 2);
	completed("fx", "one");
	assert(session.pendingElicitations_.keys == ["anonymous"]);
}

@("Claude cancels an elicitation it cannot show and warns with the request")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	int shown;
	TranslatedEvent[] events;
	session.onDialogRequested = (AgentDialog dialog) { ++shown; };
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	auto frames = [
		elicitationFrame("bad-url", `"mode":"url","url":"javascript:alert(1)"`),
		elicitationFrame("bad-mode", `"mode":"voice"`),
		elicitationFrame("bad-schema", `"mode":"form","requested_schema":{"type":"array"},`
			~ `"property_order":[]`),
	];
	foreach (i, frame; frames)
	{
		session.translateLiveLine(frame);
		assert(events.length == i + 1 && events[i].raw == frame);
		assert(translatedEventHead(events[i].translated).type == "agent/notice");
	}
	assert(shown == 0 && session.pendingElicitations_.length == 0);
	assert(session.answeredElicitations_.length == frames.length);
}

// Each permission request reports its stages: asked (can_use_tool only),
// answered once we reply, then accepted when the CLI echoes our answer
// (the echo itself is not forwarded), or withdrawn when the CLI cancels.
unittest
{
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import core.sys.posix.unistd : close;
	import posix = core.sys.posix.unistd;
	import std.exception : errnoEnforce;
	import std.string : toStringz;
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : FixtureExitHandshake, HangGuard;
	import core.sys.posix.signal : SIGKILL;

	import std.path : buildPath;

	auto scratch = TestDir("claude-close-input");
	foreach (killAfterClose; [false, true])
	{
		auto releasePipe = buildPath(scratch.path, killAfterClose ? "kill" : "end");
		errnoEnforce(mkfifo(releasePipe.toStringz, S_IRUSR | S_IWUSR) == 0);
		auto releaseFd = open(releasePipe.toStringz, O_RDWR | O_CLOEXEC);
		errnoEnforce(releaseFd >= 0);
		scope (exit) close(releaseFd);
		ClaudeCodeSession session;
		auto handshake = killAfterClose ? null : new FixtureExitHandshake("Claude exit after closing stdin",
			{ session.process.kill(); });
		scope (exit) if (handshake !is null) handshake.dispose();
		session = new ClaudeCodeSession("claude", null, ["sh", "-c",
			`exec 3< "$1"; echo ready; cat >/dev/null; IFS= read -r release <&3 && printf x > "$2"`,
			"close-input", releasePipe, killAfterClose ? "" : handshake.ackPath]);
		int[] statuses;
		auto killGuard = killAfterClose
			? HangGuard("Claude exit after Kill", { session.process.kill(); })
			: HangGuard.init;
		scope (exit) if (killAfterClose) killGuard.cancel();
		session.process.onStdoutLine = (string line) {
			assert(line == "ready");
			session.end(EndMode.finishTurn);
			assert(session.alive && session.inputClosed);
			if (killAfterClose)
				session.kill();
			else
				errnoEnforce(posix.write(releaseFd, "x\n".ptr, 2) == 2);
		};
		session.onExit = (int status) {
			if (killAfterClose)
				killGuard.cancel();
			else
				handshake.observedExit();
			statuses ~= status;
		};
		socketManager.loop();
		if (killAfterClose)
			killGuard.assertNotFired();
		else
			handshake.assertComplete();
		assert(statuses == [killAfterClose ? -SIGKILL : 0]);
	}
}

unittest
{
	import ae.net.asockets : socketManager;

	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] events;
	session.onOutput = (TranslatedEvent ev) { events ~= ev.translated; };
	Promise!string[] decisions;
	session.onToolPermissionRequest = (PermissionPrompt req, PermissionEscalation escalation) {
		decisions ~= new Promise!string;
		return decisions[$ - 1];
	};
	session.onToolPermissionRequestWithdrawn = (string toolUseId) {};
	session.onPreToolUse = (ToolPermissionRequest req) => ToolCallRuling(ToolCallDecision.allow);
	string stage(string toolUseId, string stage_)
	{
		return `{"type":"item/permission","item_id":"` ~ toolUseId ~ `","stage":"` ~ stage_ ~ `"}`;
	}
	string echo(string requestId)
	{
		return `{"type":"control_response","response":{"subtype":"success","request_id":"`
			~ requestId ~ `","response":{}}}`;
	}

	session.translateLiveLine(`{"type":"control_request","request_id":"hook-1","request":`
		~ `{"subtype":"hook_callback","callback_id":"cydo-permission-policy","input":`
		~ `{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"toolu_1",`
		~ `"tool_input":{}}}}`);
	assert(events == [stage("toolu_1", "answered")]);
	session.translateLiveLine(echo("hook-1"));
	assert(events[1 .. $] == [stage("toolu_1", "accepted")]);

	session.translateLiveLine(`{"type":"control_request","request_id":"req-2","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_2","input":{}}}`);
	assert(events[2 .. $] == [stage("toolu_2", "asked")]);
	decisions[0].fulfill(`{"behavior":"allow"}`);
	drainNextTicks();
	assert(events[3 .. $] == [stage("toolu_2", "answered")]);
	session.translateLiveLine(echo("req-2"));
	assert(events[4 .. $] == [stage("toolu_2", "accepted")]);

	session.translateLiveLine(`{"type":"control_request","request_id":"req-3","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_3","input":{}}}`);
	decisions[1].fulfill(`{"behavior":"allow"}`);
	drainNextTicks();
	session.translateLiveLine(`{"type":"control_cancel_request","request_id":"req-3"}`);
	assert(events[5 .. $] == [stage("toolu_3", "asked"), stage("toolu_3", "answered"),
		stage("toolu_3", "withdrawn")]);
	assert(session.answeredPermissionRequests_.length == 0);
}

// Native subagents get hook denials for task-level tools. The main agent
// still gets its rulings from the permission policy.
unittest
{
	import std.algorithm : canFind;

	static struct Decision
	{
		string hookEventName;
		string permissionDecision;
		string permissionDecisionReason;
	}
	static struct Output { Decision hookSpecificOutput; }

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	ToolPermissionRequest[] policyRequests;
	session.onPreToolUse = (ToolPermissionRequest request) {
		policyRequests ~= request;
		return ToolCallRuling(ToolCallDecision.allow);
	};

	Decision decide(string tool, string input, string agentField)
	{
		auto hook = `{"hook_event_name":"PreToolUse","tool_use_id":"toolu_ask","tool_name":`
			~ toJson(tool) ~ `,"tool_input":` ~ input ~ agentField ~ "}";
		return jsonParse!Output(session.answerPreToolUseHook(
			ClaudeCodeSession.parsePreToolUseHookInput(JSONFragment(hook)))).hookSpecificOutput;
	}

	enum askParent = `{"message":"What should I do next?"}`;
	enum nativeAgent = `,"agent_id":"native-subagent"`;
	static struct Example
	{
		string tool;
		string input;
		bool suggestsSendMessage;
	}
	foreach (example; [
		Example("Ask", askParent, true),
		Example("Ask", `{"tid":42,"message":"What should I do next?"}`, false),
		Example("Ask", `{"tid":1.5}`, false),
		Example("Ask", `{"tid":2147483648}`, false),
		Example("Ask", `{"tid":{"id":42}}`, false),
		Example("Ask", `{"tid":null}`, true),
		Example("Ask", `[42]`, false),
		Example("Answer", `{"qid":7,"message":"Here is the answer."}`, false),
	])
	{
		auto tool = "mcp__cydo__" ~ example.tool;
		auto decision = decide(tool, example.input, nativeAgent);
		assert(decision.permissionDecision == "deny", tool ~ " " ~ example.input);
		assert(decision.permissionDecisionReason.length > 0, tool ~ " needs a denial reason");
		assert(decision.permissionDecisionReason.canFind("SendMessage") == example.suggestsSendMessage,
			decision.permissionDecisionReason);
		assert(policyRequests.length == 0, tool ~ " reached the main-session policy");
	}

	auto decision = decide("mcp__cydo__Ask", askParent, "");
	assert(decision.permissionDecision == "allow");
	assert(policyRequests.length == 1);
	assert(policyRequests[0].toolName == "mcp__cydo__Ask");
	assert(policyRequests[0].input.json == askParent);

	foreach (name; ["WaitUntil", "Handoff", "SwitchMode", "Request", "Task", "AskUserQuestion"])
	{
		auto tool = "mcp__cydo__" ~ name;
		auto count = policyRequests.length;
		decision = decide(tool, "{}", nativeAgent);
		assert(decision.permissionDecision == "deny", tool);
		assert(decision.permissionDecisionReason.canFind("Only the main agent"), tool);
		assert(policyRequests.length == count, tool ~ " reached the main-session policy");

		decision = decide(tool, "{}", "");
		assert(decision.permissionDecision == "allow", tool);
		assert(policyRequests.length == count + 1);
		assert(policyRequests[$ - 1].toolName == tool);
	}
}

// The rewind capability is probed once per CLI version: a supporting CLI
// answers the probe (with a refusal), an older one rejects the subtype.
unittest
{

	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : any;
	string answerProbe(ClaudeCodeSession session, string body)
	{
		auto requestId = pendingTestControlRequestId(session);
		session.translateLiveLine(`{"type":"control_response","response":{"request_id":"`
			~ requestId ~ `",` ~ body ~ `}}`);
		drainNextTicks();
		return requestId;
	}
	void init(ClaudeCodeSession session, string version_)
	{
		session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"s",`
			~ `"claude_code_version":"` ~ version_ ~ `"}`);
	}
	// Every session registers the permission policy hook as it starts.
	ClaudeCodeSession start()
	{
		auto session = new ClaudeCodeSession("true");
		answerProbe(session, claudeTestInitialize);
		return session;
	}

	enum result = `{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s"}`;
	auto supporting = start();
	scope(exit) killAndAwaitExit(supporting);
	size_t changes;
	supporting.onIdleOperationsChanged = () { changes++; };
	init(supporting, "probe-supported");
	init(supporting, "probe-supported");
	answerProbe(supporting, `"subtype":"success","response":{"rewound":false,`
		~ `"error":"target not found","reason":"target_not_found"}`);
	assert(changes == 1 && !supporting.idle && !supporting.canRewindConversation);
	assert(supporting.rewindSupported_.get);
	supporting.translateLiveLine(result);
	assert(changes == 2 && supporting.idle && supporting.canRewindConversation);
	init(supporting, "probe-supported");
	assert(!supporting.pendingControlRequests_.byValue.any!(request => request.promise !is null));

	auto cached = start();
	scope(exit) killAndAwaitExit(cached);
	init(cached, "probe-supported");
	assert(!cached.pendingControlRequests_.byValue.any!(request => request.promise !is null));
	assert(cached.rewindSupported_.get);

	auto older = start();
	scope(exit) killAndAwaitExit(older);
	init(older, "probe-unsupported");
	answerProbe(older, `"subtype":"error",`
		~ `"error":"Unsupported control request subtype: rewind_conversation"`);
	assert(!older.rewindSupported_.get);
	assert(!ClaudeCodeSession.rewindSupportByVersion_["probe-unsupported"]);
	bool[] idleChanges;
	older.onIdleOperationsChanged = () { idleChanges ~= older.idle; };
	assert(!older.idle && !older.canRewindConversation);
	older.translateLiveLine(result);
	assert(older.idle && !older.canRewindConversation);
	init(older, "probe-unsupported");
	assert(!older.idle && !older.canRewindConversation);
	older.translateLiveLine(result);
	assert(idleChanges == [true, false, true] && !older.canRewindConversation);
	assert(ClaudeCodeSession.compactCommand("") == "/compact");
	assert(ClaudeCodeSession.compactCommand("keep X") == "/compact keep X");
}

version (unittest)
struct ClaudeUndoTestSession
{
	ClaudeCodeSession session;

	this(string id, string[] wrapperPrefix = null)
	{
		import std.algorithm : any;

		session = new ClaudeCodeSession("true", wrapperPrefix: wrapperPrefix);
		scope(failure) close();
		answer(claudeTestCatalog);
		session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"`
			~ id ~ `","claude_code_version":"app-native-undo-test"}`);
		if (session.pendingControlRequests_.byValue.any!(request => request.promise !is null))
			answer(`{"rewound":false,"reason":"target_not_found"}`);
		line(`{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"`
			~ id ~ `"}`);
		assert(session.canRewindConversation);
	}

	void answer(string response, bool drain = true)
	{
		import cydo.foundation.testing : drainNextTicks;

		auto id = pendingTestControlRequestId(session);
		line(`{"type":"control_response","response":{"subtype":"success","request_id":"`
			~ id ~ `","response":` ~ response ~ "}}");
		if (drain)
			drainNextTicks();
	}

	void line(string raw)
	{
		session.translateLiveLine(raw);
	}

	void close()
	{
		killAndAwaitExit(session);
	}
}

version (unittest)
{
	private enum rewindTestTarget = "dead";
	private enum rewindTestAnswer = `{"rewound":true,"targetMessageUuid":"dead"}`;
	private enum rewindTestMarker = `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"dead","lastPrompt":"<root>" }`;
	private enum rewindTestPre = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn"}`;
	private enum rewindTestPost = `{"type":"cost-state"}`;

	private void mirrorRewindTestRows(ref ClaudeUndoTestSession driver, string[] rows)
	{
		import std.array : join;

		driver.line(`{"type":"transcript_mirror","filePath":"/test/rewind.jsonl","entries":[`
			~ rows.join(",") ~ "]}");
	}
}

@("Claude splits a mirror frame at the byte-exact rewind marker")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope(exit) driver.close();
	string[][] calls;
	driver.session.onTranscriptRows = (const(string)[] rows) { calls ~= rows.dup; };
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
		(string marker) { calls ~= ["atMarker", marker]; })
		.then(() { calls ~= ["fulfilled"]; }, (Exception e) { assert(false, e.msg); }).ignoreResult();

	driver.answer(rewindTestAnswer);
	assert(calls.length == 0);
	mirrorRewindTestRows(driver, [rewindTestPre, rewindTestMarker, rewindTestPost]);
	assert(calls == [[rewindTestPre], ["atMarker", rewindTestMarker], [rewindTestPost]]);
	drainNextTicks();
	assert(calls == [[rewindTestPre], ["atMarker", rewindTestMarker], [rewindTestPost], ["fulfilled"]]);
}

@("Claude forwards separate pre-marker mirror frames while rewind stays pending")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope(exit) driver.close();
	string[][] batches;
	driver.session.onTranscriptRows = (const(string)[] rows) { batches ~= rows.dup; };
	size_t markers, fulfilled;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget, (string) { markers++; })
		.then(() { fulfilled++; }, (Exception e) { assert(false, e.msg); }).ignoreResult();

	driver.answer(rewindTestAnswer);
	mirrorRewindTestRows(driver, [rewindTestPre]);
	mirrorRewindTestRows(driver, [rewindTestPost]);
	drainNextTicks();
	assert(batches == [[rewindTestPre], [rewindTestPost]]);
	assert(markers == 0 && fulfilled == 0);

	mirrorRewindTestRows(driver, [rewindTestMarker]);
	drainNextTicks();
	assert(markers == 1 && fulfilled == 1);
	assert(batches == [[rewindTestPre], [rewindTestPost]]);
}

@("Claude admits model changes again only after the native rewind settles")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope (exit) driver.close();
	driver.session.onTranscriptRows = (const(string)[]) {};
	size_t readyEdges;
	driver.session.onModelChangeReady = () { ++readyEdges; };
	assert(driver.session.modelChangeReady);

	bool settled;
	Exception failure;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget, (string) {})
		.then(() { settled = true; }, (Exception e) { failure = e; }).ignoreResult();
	assert(!driver.session.modelChangeReady && readyEdges == 0);

	driver.answer(rewindTestAnswer);
	assert(!settled && !driver.session.modelChangeReady && readyEdges == 0);

	mirrorRewindTestRows(driver, [rewindTestMarker]);
	drainNextTicks();
	assert(settled && failure is null && driver.session.modelChangeReady && readyEdges == 1);
}

@("Claude holds a queued model change through the native Undo handoff and releases it on settlement")
unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.foundation.testing : drainNextTicks;

	foreach (refused; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		scope (exit) driver.close();
		driver.session.onTranscriptRows = (const(string)[]) {};
		auto handoff = new Promise!void;
		bool filesRewound, queuedModel, applyingModel, modelApplied, undoSucceeded;
		Exception undoFailure, modelFailure;
		driver.session.onModelChangeReady = () {
			if (!queuedModel)
				return;
			queuedModel = false;
			onNextTick(socketManager, {
				applyingModel = true;
				driver.session.setModel(ModelChange(model: Nullable!string("replacement")))
					.then((ModelSpec) { modelApplied = true; }, (Exception e) { modelFailure = e; }).ignoreResult();
			});
		};
		driver.session.withNativeUndo({
			return driver.session.rewindFiles(rewindTestTarget).then((FileRewind) {
				filesRewound = true;
				return handoff;
			}).then(() => driver.session.rewindConversation(rewindTestTarget, rewindTestTarget, (string) {}));
		}).then(() { undoSucceeded = true; }, (Exception e) { undoFailure = e; }).ignoreResult();

		drainNextTicks();
		driver.answer(`{"canRewind":true}`);
		assert(filesRewound && !driver.session.modelChangeReady);
		queuedModel = true;
		drainNextTicks();
		assert(queuedModel && !applyingModel);

		handoff.fulfill();
		drainNextTicks();
		assert(!driver.session.modelChangeReady && queuedModel && !applyingModel);
		if (refused)
			driver.answer(`{"rewound":false,"reason":"target_not_found"}`);
		else
		{
			driver.answer(rewindTestAnswer);
			assert(queuedModel && !applyingModel);
			mirrorRewindTestRows(driver, [rewindTestMarker]);
			drainNextTicks();
		}
		assert(undoSucceeded == !refused && (undoFailure !is null) == refused);
		assert(!queuedModel && applyingModel && !modelApplied);
		driver.answer(`{"model":"replacement"}`);
		assert(modelApplied && modelFailure is null && driver.session.modelChangeReady);
	}
}

@("Claude rejects a mismatched rewind answer and forwards the later marker")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope(exit) driver.close();
	string[][] batches;
	driver.session.onTranscriptRows = (const(string)[] rows) { batches ~= rows.dup; };
	Exception failure;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
		(string) { assert(false, "Mismatched rewind reached the marker callback"); })
		.then(() { assert(false, "Mismatched rewind fulfilled"); },
			(Exception e) { failure = e; }).ignoreResult();

	driver.answer(`{"rewound":true,"targetMessageUuid":"other"}`);
	assert(cast(ClaudeRewindUnconfirmed) failure !is null);
	mirrorRewindTestRows(driver, [rewindTestMarker]);
	drainNextTicks();
	assert(batches == [[rewindTestMarker]]);
}

@("Claude settles malformed correlated rewind answers before exit")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (fields; [`"subtype":42`, `"subtype":"error","error":42`,
		`"subtype":"error"`, `"subtype":"unexpected"`,
		`"subtype":"success","response":{}`,
		`"subtype":"success","response":{"rewound":true}`,
		`"subtype":"success","response":{"rewound":"true"}`])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		scope(exit) driver.close();
		Exception failure;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string) { assert(false, "Malformed rewind answer reached the marker callback"); })
			.then(() { assert(false, "Malformed rewind answer fulfilled"); },
				(Exception e) { failure = e; }).ignoreResult();

		driver.line(`{"type":"control_response","response":{"request_id":"`
			~ driver.session.rewind_.requestId ~ `",` ~ fields ~ "}}");
		drainNextTicks();
		assert(cast(ClaudeRewindUnconfirmed) failure !is null);
		assert(driver.session.alive && driver.session.rewind_.promise is null);
	}
}

@("Claude forwards every row when a rewind marker is early or names another cut")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (answered; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		scope(exit) driver.close();
		string[] forwarded;
		driver.session.onTranscriptRows = (const(string)[] rows) { forwarded ~= rows; };
		Exception failure;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string) { assert(false, "Unexpected rewind marker reached the marker callback"); })
			.then(() { assert(false, "Unexpected rewind marker fulfilled"); },
				(Exception e) { failure = e; }).ignoreResult();

		enum wrongMarker = `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"other"}`;
		if (answered)
			driver.answer(rewindTestAnswer);
		auto rows = [rewindTestPre, answered ? wrongMarker : rewindTestMarker, rewindTestPost];
		mirrorRewindTestRows(driver, rows);
		drainNextTicks();
		assert(cast(ClaudeRewindUnconfirmed) failure !is null);
		assert(forwarded == rows);
	}
}

@("Claude forwards the marker and later rows when applying the rewind fails")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope(exit) driver.close();
	string[][] calls;
	driver.session.onTranscriptRows = (const(string)[] rows) { calls ~= rows.dup; };
	auto cause = new Exception("Could not read rewind prefix");
	Exception failure;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget, (string marker) {
		calls ~= [marker];
		throw cause;
	}).then(() { assert(false, "Failed rewind callback fulfilled"); },
		(Exception e) { failure = e; }).ignoreResult();

	driver.answer(rewindTestAnswer);
	mirrorRewindTestRows(driver, [rewindTestPre, rewindTestMarker, rewindTestPost]);
	drainNextTicks();
	assert(cast(ClaudeRewindUnconfirmed) failure !is null && failure.next is cause);
	assert(calls == [[rewindTestPre], [rewindTestMarker], [rewindTestMarker, rewindTestPost]]);
}

@("Claude validates a failed rewind's remaining rows as an ordinary mirror frame")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import std.exception : collectException;

	foreach (answered; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		scope(exit) driver.close();
		string[][] batches;
		driver.session.onTranscriptRows = (const(string)[] rows) { batches ~= rows.dup; };
		auto cause = new Exception("Could not apply rewind");
		Exception rejection;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget, (string) { throw cause; })
			.then(() { assert(false, "Invalid rewind fulfilled"); },
				(Exception e) { rejection = e; }).ignoreResult();

		if (answered)
			driver.answer(rewindTestAnswer);
		auto rows = [rewindTestPre, rewindTestMarker, `{"type":"user"}`, rewindTestPost];
		auto error = collectException(mirrorRewindTestRows(driver, rows));
		drainNextTicks();

		assert(error !is null && error.msg == "Claude transcript mirror user row has no UUID");
		assert(cast(ClaudeRewindUnconfirmed) rejection !is null);
		assert(rejection.next is (answered ? cause : null));
		assert(batches == (answered ? [[rewindTestPre]] : null));
	}
}

@("Claude forwards the marker and suffix when handling pre-marker rows fails")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	scope(exit) driver.close();
	auto cause = new Exception("Could not handle pre-marker rows");
	string[][] batches;
	driver.session.onTranscriptRows = (const(string)[] rows) {
		batches ~= rows.dup;
		if (rows == [rewindTestPre])
			throw cause;
	};
	Exception failure;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
		(string) { assert(false, "Failed pre-marker delivery reached the marker callback"); })
		.then(() { assert(false, "Failed pre-marker delivery fulfilled"); },
			(Exception e) { failure = e; }).ignoreResult();

	driver.answer(rewindTestAnswer);
	mirrorRewindTestRows(driver, [rewindTestPre, rewindTestMarker, rewindTestPost]);
	drainNextTicks();
	assert(cast(ClaudeRewindUnconfirmed) failure !is null && failure.next is cause);
	assert(batches == [[rewindTestPre], [rewindTestMarker, rewindTestPost]]);
}

@("Claude keeps a completed rewind confirmed when validating or delivering its suffix fails")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import std.exception : collectException;

	foreach (validSuffix; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		scope(exit) driver.close();
		bool switched, fulfilled, delivered;
		driver.session.onTranscriptRows = (const(string)[] rows) {
			assert(switched && rows == [rewindTestPost]);
			assert(driver.session.rewind_.promise is null);
			delivered = true;
			throw new Exception("Post-marker delivery failed");
		};
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string marker) { assert(marker == rewindTestMarker); switched = true; })
			.then(() { fulfilled = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();

		driver.answer(rewindTestAnswer);
		auto suffix = validSuffix ? rewindTestPost : `{"type":"user"}`;
		auto failure = collectException(mirrorRewindTestRows(driver, [rewindTestMarker, suffix]));
		drainNextTicks();
		assert(failure !is null && failure.msg == (validSuffix
			? "Post-marker delivery failed" : "Claude transcript mirror user row has no UUID"));
		assert(switched && fulfilled && delivered == validSuffix);
	}
}

@("Claude settles rewinds when stdout disconnects before the process exits")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (answered; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind", ["sh", "-c", "exec sleep 60", "hold-open"]);
		scope(exit) driver.close();
		Exception failure;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string) { assert(false, "Unexpected rewind marker"); })
			.then(() { assert(false, "Rewind fulfilled without a marker"); },
				(Exception e) { failure = e; }).ignoreResult();
		if (answered)
			driver.answer(rewindTestAnswer);

		driver.session.process.disconnectReadPipes("Test stdout transport loss");
		drainNextTicks();
		assert(!driver.session.process.exited && driver.session.process.canKill);
		assert(driver.session.rewind_.promise is null && failure !is null);
		assert((cast(ClaudeRewindUnconfirmed) failure !is null) == answered);

		Exception retryFailure;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string) { assert(false, "Unexpected rewind marker"); })
			.then(() { assert(false, "Rewind accepted after stdout disconnected"); },
				(Exception e) { retryFailure = e; }).ignoreResult();
		drainNextTicks();
		assert(retryFailure !is null && driver.session.rewind_.promise is null);
	}
}

@("Claude distinguishes exit before the rewind answer from exit before the marker")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (answered; [false, true])
	{
		auto driver = ClaudeUndoTestSession("rewind");
		Exception failure;
		driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
			(string) { assert(false, "Exit reached the marker callback"); })
			.then(() { assert(false, "Rewind without a marker fulfilled"); },
				(Exception e) { failure = e; }).ignoreResult();

		if (answered)
			driver.answer(rewindTestAnswer);
		driver.close();
		drainNextTicks();
		assert(failure !is null);
		if (answered)
			assert(cast(ClaudeRewindUnconfirmed) failure !is null);
		else
			assert(typeid(failure) == typeid(Exception) && failure.msg == "Claude exited before answering");
	}
}

@("Claude waits for the rewind marker across mirror and non-mirror frames until exit")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto driver = ClaudeUndoTestSession("rewind");
	bool closed;
	scope(exit) if (!closed) driver.close();
	string[][] batches;
	driver.session.onTranscriptRows = (const(string)[] rows) { batches ~= rows.dup; };
	Exception failure;
	driver.session.rewindConversation(rewindTestTarget, rewindTestTarget,
		(string) { assert(false, "Unmirrored marker reached the callback"); })
		.then(() { assert(false, "Rewind without a marker fulfilled"); },
			(Exception e) { failure = e; }).ignoreResult();

	driver.answer(rewindTestAnswer);
	driver.line(`{"type":"keep_alive"}`);
	drainNextTicks();
	assert(failure is null);
	mirrorRewindTestRows(driver, [rewindTestPre]);
	driver.line(`{"type":"keep_alive"}`);
	drainNextTicks();
	assert(batches == [[rewindTestPre]]);
	assert(failure is null);

	driver.close();
	closed = true;
	drainNextTicks();
	assert(cast(ClaudeRewindUnconfirmed) failure !is null);
}

/// Stop a test session's process and run the event loop until ae has
/// reaped it, so no SIGCHLD registration outlives the unittest block.
version (unittest)
package(cydo) void killAndAwaitExit(ClaudeCodeSession session)
{
	import ae.net.asockets : socketManager;

	session.kill();
	socketManager.loop();
}

version (unittest)
private void endAndAwaitExit(ClaudeCodeSession session)
{
	import ae.net.asockets : socketManager;

	session.end(EndMode.finishTurn);
	socketManager.loop();
}

version (unittest)
private class ClaudeLiveReplyTest
{
	import cydo.protocol : ItemStartedEvent, ItemCompletedEvent, TurnStopEvent;

	ClaudeCodeSession session;
	TranslatedEvent[] events;

	this()
	{
		session = new ClaudeCodeSession("true");
		session.onOutput = (TranslatedEvent event) { events ~= event; };
	}

	TranslatedEvent[] expect(string[] types...)
	{
		@JSONPartial static struct EventType { string type; }
		import std.algorithm : map;
		import std.array : array;
		auto actual = events.map!(event => jsonParse!EventType(event.translated).type).array;
		assert(actual == types, format("Expected %s, got %s", types, actual));
		auto batch = events;
		events = null;
		return batch;
	}

	static void expectText(TranslatedEvent[] batch, string id, string kind, string text)
	{
		auto start = jsonParse!ItemStartedEvent(batch[0].translated);
		auto completed = jsonParse!ItemCompletedEvent(batch[1].translated);
		assert(start.item_id == id && start.item_type == kind && start.text == text);
		assert(completed.item_id == id && completed.text == text);
	}

	static void expectStop(TranslatedEvent event, string id, int count)
	{
		auto stop = jsonParse!TurnStopEvent(event.translated);
		assert(stop.type == "turn/stop" && stop.uuid == id && stop.api_block_count == count);
		assert(event.raw is null);
	}

	void assistant(string id, string block, string model = "claude-opus-5-5")
	{
		session.translateLiveLine(`{"type":"assistant","message":{"id":` ~ toJson(id)
			~ `,"model":` ~ toJson(model) ~ `,"content":[` ~ block ~ "]}}");
	}

	void stream(string event)
	{
		session.translateLiveLine(`{"type":"stream_event","event":` ~ event ~ "}");
	}

	void startStream(string id)
	{
		stream(`{"type":"message_start","message":{"id":` ~ toJson(id) ~ "}}");
	}

	void result(string text)
	{
		session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,`
			~ `"num_turns":1,"duration_ms":754,"total_cost_usd":0.00076,"result":` ~ toJson(text) ~ "}");
	}

	void stopWithAbandonedBlocks(string id, int fromIndex)
	{
		session.translateLiveLine(format!`{"type":"stream_event","event":{"type":"message_stop"},"abandoned_blocks":{"api_message_id":%s,"from_block_index":%s}}`(
			toJson(id), fromIndex));
	}

	void cutTextStream(string id)
	{
		startStream(id);
		stream(textStart);
		stream(`{"type":"content_block_delta","index":0,"delta":`
			~ `{"type":"text_delta","text":"Abandoned text before disconnect."}}`);
		stream(blockStop);
		stopWithAbandonedBlocks(id, 0);
	}

	void cutAfterThinking()
	{
		startStream("msg_mock_00008");
		stream(`{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}`);
		stream(`{"type":"content_block_delta","index":0,"delta":`
			~ `{"type":"thinking_delta","thinking":"Completed thinking before disconnect."}}`);
		assistant("msg_mock_00008", interruptedThinking);
		stream(blockStop);
		stream(`{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`);
		stream(`{"type":"content_block_stop","index":1}`);
		stopWithAbandonedBlocks("msg_mock_00008", 1);
	}

	enum interruptedThinking = `{"type":"thinking","thinking":"Completed thinking before disconnect."}`;
	enum textStart = `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`;
	enum blockStop = `{"type":"content_block_stop","index":0}`;
}

@("Claude live tool completion carries input from the block start")
unittest
{
	import cydo.protocol : ItemCompletedEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.startStream("msg_tool");
	test.stream(`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_test","name":"Read","input":{"file_path":"/tmp/example"}}}`);
	test.expect("item/started");
	test.stream(ClaudeLiveReplyTest.blockStop);
	auto completed = jsonParse!ItemCompletedEvent(test.expect("item/completed")[0].translated);
	assert(completed.item_id == "toolu_test");
	assert(completed.input.json == `{"file_path":"/tmp/example"}`);
}

@("Claude live tool completion carries input assembled from JSON deltas")
unittest
{
	import cydo.protocol : ItemCompletedEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.startStream("msg_tool");
	test.stream(`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_test","name":"Read","input":{}}}`);
	test.stream(`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":\"/tmp/"}}`);
	test.stream(`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"example\"}"}}`);
	test.expect("item/started", "item/delta", "item/delta");
	test.stream(ClaudeLiveReplyTest.blockStop);
	auto completed = jsonParse!ItemCompletedEvent(test.expect("item/completed")[0].translated);
	assert(completed.item_id == "toolu_test");
	assert(completed.input.json == `{"file_path":"/tmp/example"}`);
}

@("Claude live tool completion rejects malformed accumulated JSON")
unittest
{
	import std.exception : assertThrown;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.startStream("msg_tool");
	test.stream(`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_test","name":"Read","input":{}}}`);
	test.stream(`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":"}}`);
	test.stream(`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"}"}}`);
	test.expect("item/started", "item/delta", "item/delta");
	assertThrown(test.stream(ClaudeLiveReplyTest.blockStop));
	test.expect();
}

// Captured stdout L8–L21: two cut streams precede a complete-only answer.
unittest
{
	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.cutTextStream("msg_mock_00001");
	test.session.translateLiveLine(`{"type":"system","subtype":"api_retry","attempt":1,`
		~ `"max_retries":10,"error_status":null,"error":"unknown"}`);
	test.cutTextStream("msg_mock_00003");
	// The assertions below cover the fallback, independently of retraction.
	test.events = null;

	test.assistant("msg_mock_00004", `{"type":"text","text":"fallback-text-answer"}`);
	auto answer = test.expect("item/started", "item/completed", "turn/delta");
	test.expectText(answer, "cc-block-0", "text", "fallback-text-answer");
	test.result("fallback-text-answer");
	test.expectStop(test.expect("turn/stop", "turn/result")[0], "msg_mock_00004", 1);
}

// Captured stdout L66–L68: separate thinking and text frames share one API ID.
unittest
{
	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.assistant("msg_mock_00011",
		`{"type":"thinking","thinking":"Completed thinking before disconnect."}`);
	auto thinking = test.expect("item/started", "item/completed", "turn/delta");
	test.expectText(thinking, "cc-block-0", "thinking", "Completed thinking before disconnect.");

	test.assistant("msg_mock_00011", `{"type":"text","text":"fallback-thinking-answer"}`);
	auto answer = test.expect("item/started", "item/completed", "turn/delta");
	test.expectText(answer, "cc-block-1", "text", "fallback-thinking-answer");
	test.result("fallback-thinking-answer");
	test.expectStop(test.expect("turn/stop", "turn/result")[0], "msg_mock_00011", 2);
}

// Captured stdout L103–L114: the result stays inside the tool message,
// which closes when the next API message starts streaming.
unittest
{
	import cydo.protocol : ItemStartedEvent, ItemCompletedEvent, ItemResultEvent, TurnStopEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	enum toolId = "toolu_mock_00003";
	enum input = `{"command":"echo fallback-tool-ran"}`;
	test.assistant("msg_mock_00017", `{"type":"tool_use","id":"` ~ toolId
		~ `","name":"Bash","input":` ~ input ~ "}");
	auto tool = test.expect("item/started", "item/completed", "turn/delta");
	auto start = jsonParse!ItemStartedEvent(tool[0].translated);
	auto completed = jsonParse!ItemCompletedEvent(tool[1].translated);
	assert(start.item_type == "tool_use" && start.item_id == toolId);
	assert(start.name == "Bash" && start.input.json == input);
	assert(completed.item_id == toolId && completed.input.json == input);

	test.session.translateLiveLine(`{"type":"user","message":{"content":[{"type":"tool_result",`
		~ `"tool_use_id":"` ~ toolId ~ `","content":"fallback-tool-ran","is_error":false}]}}`);
	auto result = jsonParse!ItemResultEvent(test.expect("item/result")[0].translated);
	assert(result.item_id == toolId && !result.is_error);
	assert(result.content.json == `[{"type":"text","text":"fallback-tool-ran"}]`);

	test.startStream("msg_mock_00018");
	test.expectStop(test.expect("turn/stop")[0], "msg_mock_00017", 1);
	test.stream(test.textStart);
	test.stream(`{"type":"content_block_delta","index":0,"delta":`
		~ `{"type":"text_delta","text":"streamed-after-tool"}}`);
	test.assistant("msg_mock_00018", `{"type":"text","text":"streamed-after-tool"}`);
	test.stream(test.blockStop);
	test.stream(`{"type":"message_stop"}`);
	auto streamed = test.expect("item/started", "item/delta", "turn/delta", "item/completed", "turn/stop");
	auto stop = jsonParse!TurnStopEvent(streamed[$ - 1].translated);
	assert(stop.uuid == "msg_mock_00018" && stop.api_block_count == 1);
}

// A different assistant ID and a replay-class prompt both close the
// pending complete-only message before translating the boundary line.
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.assistant("first", `{"type":"text","text":"first answer"}`);
	test.expect("item/started", "item/completed", "turn/delta");
	test.assistant("second", `{"type":"text","text":"second answer"}`);
	auto second = test.expect("turn/stop", "item/started", "item/completed", "turn/delta");
	test.expectStop(second[0], "first", 1);
	test.expectText(second[1 .. $], "cc-block-0", "text", "second answer");

	test.session.translateLiveLine(`{"type":"user","message":{"content":"next prompt"}}`);
	auto prompt = test.expect("turn/stop", "item/started");
	test.expectStop(prompt[0], "second", 1);
	auto user = jsonParse!ItemStartedEvent(prompt[1].translated);
	assert(user.item_type == "user_message" && user.content.length == 1);
	assert(user.content[0].text == "next prompt");
}

unittest
{
	import std.exception : assertThrown;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.startStream("streamed");
	assertThrown!ClaudeHistoryError(test.assistant("different", `{"type":"text","text":"wrong reply"}`));
	test.expect();
}

// Synthetic placeholders render live with zero persisted API blocks.
unittest
{
	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	test.assistant("synthetic", `{"type":"text","text":"No response requested."}`, "<synthetic>");
	auto answer = test.expect("item/started", "item/completed", "turn/delta");
	test.expectText(answer, "cc-block-0", "text", "No response requested.");
	test.result("No response requested.");
	test.expectStop(test.expect("turn/stop", "turn/result")[0], "synthetic", 0);
}

version (unittest)
{
	import cydo.foundation.testing : drainNextTicks;

	private string pendingTestControlRequestId(ClaudeCodeSession session)
	{
		string id;
		foreach (key, pending; session.pendingControlRequests_)
		{
			if (pending.promise is null)
				continue;
			assert(id is null);
			id = key;
		}
		assert(id !is null);
		return id;
	}

	private void answerUsageTestRequest(ClaudeCodeSession session, string body)
	{
		session.translateLiveLine(`{"type":"control_response","response":{"request_id":"`
			~ pendingTestControlRequestId(session) ~ `",` ~ body ~ `}}`);
		drainNextTicks();
	}

	private void assertUsageTestRejection(Promise!PlanUsageReport usage, string expected, bool closed = false)
	{
		string message;
		usage.then((PlanUsageReport) {
			assert(false, "Usage request should have rejected");
		}, (Exception error) {
			message = error.msg;
			assert((cast(PlanUsageSourceClosed) error !is null) == closed);
		}).ignoreResult();
		drainNextTicks();
		assert(message == expected, message);
	}
}

unittest
{
	import ae.net.asockets : socketManager;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	import core.time : days, hours;

	// Record stdin so the assertions can inspect the actual framed request.
	auto scratch = TestDir("cl");
	auto root = scratch.path;
	auto transcript = buildPath(root, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);
	auto initializeId = pendingTestControlRequestId(session);
	auto usage = session.requestPlanUsage();
	drainNextTicks();
	assert(pendingTestControlRequestId(session) == initializeId);

	answerUsageTestRequest(session, claudeTestInitialize);
	auto usageId = pendingTestControlRequestId(session);
	assert(usageId != initializeId);

	// Captured Claude CLI response from the research fixture scoped.jsonl, line 2.
	session.translateLiveLine(`{"type":"control_response","response":{"subtype":"success",` ~
		`"request_id":"` ~ usageId ~ `","response":{"session":{"total_cost_usd":0,"total_api_duration_ms":0,` ~
		`"total_duration_ms":994,"total_lines_added":0,"total_lines_removed":0,"model_usage":{}},` ~
		`"subscription_type":"max","rate_limits_available":true,` ~
		`"rate_limits":{"five_hour":{"utilization":12.5,"resets_at":"2026-11-27T00:00:00Z"},` ~
		`"seven_day":{"utilization":34.5,"resets_at":"2026-11-27T00:00:00Z"},` ~
		`"seven_day_sonnet":{"utilization":56.5,"resets_at":"2026-11-27T00:00:00Z"},` ~
		`"limits":[{"kind":"weekly_scoped","group":"weekly","percent":42.5,"resets_at":1795737600,` ~
		`"scope":{"model":{"display_name":"Fable"}}}],"model_scoped":[{"display_name":"Fable",` ~
		`"utilization":42.5,"resets_at":"2026-11-27T00:00:00.000Z"}]},"behaviors":null}}}`);
	Nullable!PlanUsageReport report;
	usage.then((PlanUsageReport value) { report = value; }).ignoreResult();
	drainNextTicks();
	assert(!report.isNull);
	auto rows = report.get.rows;
	assert(rows.length == 4);
	foreach (i, id; ["five_hour", "seven_day", "seven_day_sonnet", "model_scoped:Fable"])
	{
		assert(rows[i].id == id);
		assert(rows[i].resetsAt.get == 1_795_737_600);
	}
	assert(rows[0].label == "5h" && rows[0].period.get == 5.hours && rows[0].models.isNull);
	assert(rows[1].label == "Week" && rows[1].period.get == 7.days && rows[1].models.isNull);
	assert(rows[2].label == "Sonnet weekly" && rows[2].period.get == 7.days && rows[2].models.get == ["sonnet"]);
	assert(rows[3].label == "Fable weekly" && rows[3].period.get == 7.days && rows[3].models.get == ["fable"]);
	assert(rows[0].measure.utilization.get == 12.5);
	assert(rows[1].measure.utilization.get == 34.5);
	assert(rows[2].measure.utilization.get == 56.5);
	assert(rows[3].measure.utilization.get == 42.5);
	assert(report.get.complete);

	session.end(EndMode.finishTurn);
	socketManager.loop();
	auto sent = readText(transcript).splitLines();
	assert(sent.length == 3);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	assert(parseJSON(sent[2]) == parseJSON(`{"type":"control_request","request_id":"`
		~ usageId ~ `","request":{"subtype":"get_usage","skip_behaviors":true,"detached":true}}`));
}

unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	PlanUsageReport readReport(string body)
	{
		Nullable!PlanUsageReport report;
		session.requestPlanUsage().then((PlanUsageReport value) {
			report = value;
		}).ignoreResult();
		drainNextTicks();
		answerUsageTestRequest(session, `"subtype":"success","response":` ~ body);
		return report.get;
	}

	auto absent = readReport(`{"rate_limits_available":true,"rate_limits":{}}`);
	assert(!absent.complete && absent.rows.length == 0);

	auto empty = readReport(`{"rate_limits_available":true,"rate_limits":{"model_scoped":[]}}`);
	assert(empty.complete && empty.rows.length == 0);

	auto unavailable = readReport(`{"rate_limits_available":false,"rate_limits":null}`);
	assert(unavailable == PlanUsageReport.init);
}

unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	auto usage = session.requestPlanUsage();
	drainNextTicks();
	answerUsageTestRequest(session, `"subtype":"error","error":"usage unavailable"`);
	assertUsageTestRejection(usage, "Claude refused the control request: usage unavailable");
}

unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null"]);
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	auto usage = session.requestPlanUsage();
	drainNextTicks();
	assert(pendingTestControlRequestId(session));
	session.end(EndMode.finishTurn);
	socketManager.loop();
	assertUsageTestRejection(usage, "Claude exited before answering", true);
}

unittest
{
	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null"]);
	scope (exit) killAndAwaitExit(session);

	assert(session.planUsageAvailable);
	auto usage = session.requestPlanUsage();
	session.end(EndMode.finishTurn);
	assert(session.alive && !session.planUsageAvailable);

	answerUsageTestRequest(session, claudeTestInitialize);
	assert(session.pendingControlRequests_.length == 0);
	assertUsageTestRejection(usage, "Claude session closed before requesting plan usage", true);
}

unittest
{
	auto session = new ClaudeCodeSession("true");
	scope (exit) killAndAwaitExit(session);

	PlanUsageReport[] reports;
	TranslatedEvent[] events;
	session.onPlanUsage = (PlanUsageReport report) { reports ~= report; };
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	session.translateLiveLine(`{"type":"result","subtype":"success","is_error":"malformed",
		"credential_expires_at":"2099-01-01T00:00:00Z"}`);
	assert(reports.length == 0);
	assert(events.length == 1);
	assert(translatedEventHead(events[0].translated).type != "turn/result");

	session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,
		"credential_expires_at":"2099-02-01T00:00:00Z"}`);
	assert(reports.length == 1);
	assert(events.length == 2);
	auto result = translatedEventAs!TurnResultEvent(events[1].translated);
	assert(result.type == "turn/result");
	assert(reports[0].credentialExpiresAt == "2099-02-01T00:00:00Z");
	assert(reports[0].credentialExpiresAt == result.credential_expires_at);
}

@("Claude queries context usage at initialization and main results and publishes replies in stdout order")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : readText;
	import std.path : buildPath;
	import std.string : splitLines;

	auto scratch = TestDir("cl");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);

	TranslatedEvent[] outputs;
	session.onOutput = (TranslatedEvent event) { outputs ~= event; };

	string answerContext(string reply)
	{
		assert(session.pendingControlRequests_.length == 1);
		auto id = session.pendingControlRequests_.keys[0];
		auto raw = `{"type":"control_response","response":{"request_id":"`
			~ id ~ `",` ~ reply ~ `}}`;
		session.translateLiveLine(raw);
		assert(session.pendingControlRequests_.length == 0);
		assert(outputs[$ - 1].raw == raw);
		return id;
	}

	enum result = `{"type":"result","subtype":"success","is_error":false,"result":"before-compact"}`;
	enum success = `"subtype":"success","response":{`
		~ `"totalTokens":2290,"maxTokens":400000,"rawMaxTokens":1000000,"autoCompactThreshold":367000,`;
	answerUsageTestRequest(session, claudeTestInitialize);
	auto initializeUsageId = answerContext(success ~ `"isAutoCompactEnabled":true}`);
	auto usage = jsonParse!SessionContextUsageEvent(outputs[$ - 1].translated);
	assert(usage.type == "session/context_usage");
	assert(usage.used_tokens.get == 2290 && usage.context_window.get == 400000);
	assert(usage.auto_compact_tokens.get == 367000);

	session.translateLiveLine(result[0 .. $ - 1] ~ `,"isSidechain":true}`);
	session.translateLiveLine(result[0 .. $ - 1] ~ `,"parent_tool_use_id":"toolu_child"}`);
	assert(session.pendingControlRequests_.length == 0);
	session.translateLiveLine(result);
	assert(jsonParse!TurnResultEvent(outputs[$ - 1].translated).type == "turn/result");
	const before = outputs.length;
	auto resultUsageId = answerContext(success ~ `"isAutoCompactEnabled":false}`);
	session.translateLiveLine(result);
	assert(outputs.length == before + 2);
	usage = jsonParse!SessionContextUsageEvent(outputs[before].translated);
	assert(usage.type == "session/context_usage" && usage.auto_compact_tokens.isNull);
	assert(jsonParse!TurnResultEvent(outputs[before + 1].translated).type == "turn/result");
	auto errorUsageId = answerContext(`"subtype":"error","error":"unavailable"`);
	auto error = jsonParse!ProcessStderrEvent(outputs[$ - 1].translated);
	assert(error.type == "process/stderr" && error.text == "Claude refused get_context_usage: unavailable");

	session.end(EndMode.finishTurn);
	assert(session.inputClosed);
	session.translateLiveLine(result);
	assert(session.pendingControlRequests_.length == 0);
	socketManager.loop();
	auto sent = readText(transcript).splitLines();
	assert(sent.length == 4);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	foreach (i, requestId; [initializeUsageId, resultUsageId, errorUsageId])
		assert(parseJSON(sent[i + 1]) == parseJSON(`{"type":"control_request","request_id":"`
			~ requestId ~ `","request":{"subtype":"get_context_usage","detail":"summary"}}`));
}

@("Claude skips the startup context query when a prompt was already sent")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : readText;
	import std.path : buildPath;
	import std.string : splitLines;

	auto scratch = TestDir("cl");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);

	session.sendMessage([ContentBlock("text", "first prompt")]).ignoreResult();
	answerUsageTestRequest(session, claudeTestInitialize);
	assert(session.pendingControlRequests_.length == 0);

	session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,"result":"done"}`);
	assert(session.pendingControlRequests_.length == 1);
	auto usageId = session.pendingControlRequests_.keys[0];
	session.end(EndMode.finishTurn);
	socketManager.loop();

	auto sent = readText(transcript).splitLines();
	assert(sent.length == 3);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	assert(parseJSON(sent[1])["type"].str == "user");
	assert(parseJSON(sent[2]) == parseJSON(`{"type":"control_request","request_id":"`
		~ usageId ~ `","request":{"subtype":"get_context_usage","detail":"summary"}}`));
}

@("Claude backgrounds a foreground tool call by tool use ID")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : to;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cl");
	auto root = scratch.path;
	auto transcript = buildPath(root, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	string[] requestIds;
	auto requestBackgrounding()
	{
		auto result = session.backgroundToolCall("toolu_x");
		requestIds ~= pendingTestControlRequestId(session);
		return result;
	}

	foreach (expected; [true, false])
	{
		Nullable!bool result;
		requestBackgrounding().then((bool backgrounded) {
			result = backgrounded;
		}).ignoreResult();
		answerUsageTestRequest(session,
			`"subtype":"success","response":{"backgrounded":` ~ expected.to!string ~ `}`);
		assert(!result.isNull && result.get == expected);
	}

	string rejection;
	requestBackgrounding().then((bool) {
		assert(false, "Background request should have rejected");
	}, (Exception error) {
		rejection = error.msg;
	}).ignoreResult();
	answerUsageTestRequest(session,
		`"subtype":"error","error":"Background tasks are disabled in this session."`);
	assert(rejection == "Claude refused the control request: Background tasks are disabled in this session.",
		rejection);

	session.end(EndMode.cancelTurn);
	socketManager.loop();
	auto sent = readText(transcript).splitLines();
	assert(sent.length == 2 + requestIds.length);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	foreach (i, requestId; requestIds)
		assert(parseJSON(sent[i + 2]) == parseJSON(`{"type":"control_request","request_id":"`
			~ requestId ~ `","request":{"subtype":"background_tasks","tool_use_id":"toolu_x"}}`));
}

unittest
{
	import ae.net.asockets : socketManager;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cl");
	auto root = scratch.path;
	auto transcript = buildPath(root, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	string[] expectedRequests;
	auto requestPreview(string messageId)
	{
		auto preview = session.previewFileRewind(messageId);
		drainNextTicks();
		auto requestId = pendingTestControlRequestId(session);
		expectedRequests ~= `{"type":"control_request","request_id":"` ~ requestId
			~ `","request":{"subtype":"rewind_files","user_message_id":"` ~ messageId
			~ `","dry_run":true}}`;
		return preview;
	}

	Nullable!FileRevertPreview readPreview(string messageId, string body)
	{
		bool resolved;
		Nullable!FileRevertPreview result;
		requestPreview(messageId).then((Nullable!FileRevertPreview value) {
			resolved = true;
			result = value;
		}).ignoreResult();
		answerUsageTestRequest(session, `"subtype":"success","response":` ~ body);
		assert(resolved, body);
		return result;
	}

	auto changed = readPreview("changed", `{"canRewind":true,"filesChanged":["/work/F.txt"],"insertions":1,"deletions":1}`).get;
	assert(changed.files_changed.get == ["/work/F.txt"]);
	assert(changed.insertions == 1 && changed.deletions == 1);

	auto empty = readPreview("empty", `{"canRewind":true,"filesChanged":[],"insertions":0,"deletions":0}`).get;
	assert(empty.files_changed.get.length == 0);
	assert(empty.insertions == 0 && empty.deletions == 0);
	assert(!empty.changesFiles());

	assert(readPreview("unknown", `{"canRewind":false,"error":"No file checkpoint found for this message."}`).isNull);

	auto counts = readPreview("counts", `{"canRewind":true,"insertions":0,"deletions":1}`).get;
	assert(counts.files_changed.isNull);
	assert(counts.insertions == 0 && counts.deletions == 1);
	assert(counts.changesFiles());

	assert(changed.failed_backup_files == 0 && empty.failed_backup_files == 0 && counts.failed_backup_files == 0);

	auto mixed = readPreview("mixed",
		`{"canRewind":true,"filesChanged":["/work/A"],"insertions":1,"deletions":1,"skippedForFailedBackup":1}`).get;
	assert(mixed.files_changed.get == ["/work/A"] && mixed.failed_backup_files == 1 && mixed.changesFiles());

	auto allSkipped = readPreview("all-skipped",
		`{"canRewind":true,"filesChanged":[],"insertions":0,"deletions":0,"skippedForFailedBackup":1}`).get;
	assert(allSkipped.failed_backup_files == 1 && !allSkipped.changesFiles());

	string rejection;
	requestPreview("error").then((Nullable!FileRevertPreview) {
		assert(false, "File rewind preview should have rejected");
	}, (Exception error) {
		rejection = error.msg;
	}).ignoreResult();
	answerUsageTestRequest(session, `"subtype":"error","error":"rewind unavailable"`);
	assert(rejection == "Claude refused the control request: rewind unavailable", rejection);

	session.end(EndMode.finishTurn);
	socketManager.loop();
	auto sent = readText(transcript).splitLines();
	assert(sent.length == 2 + expectedRequests.length);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	foreach (i, expected; expectedRequests)
		assert(parseJSON(sent[i + 2]) == parseJSON(expected), sent[i + 2]);
}

@("Claude live file rewind reports distinct skips and propagates failures")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.contract : FileRewind;
	import std.file : readText;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.typecons : tuple;

	auto scratch = TestDir("cl");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	enum anchor = "checkpoint";
	string[] requestIds;
	auto rewind()
	{
		auto promise = session.rewindFiles(anchor);
		drainNextTicks();
		requestIds ~= pendingTestControlRequestId(session);
		return promise;
	}

	foreach (testCase; [
		tuple(`{"canRewind":true,"skippedLinks":0}`, 0u, 0u),
		tuple(`{"canRewind":true,"skippedLinks":1,"skippedForFailedBackup":1}`, 1u, 1u),
		tuple(`{"canRewind":true,"skippedLinks":3,"skippedForFailedBackup":1}`, 3u, 1u),
		tuple(`{"canRewind":true,"skippedLinks":2}`, 2u, 0u),
	])
	{
		Nullable!FileRewind result;
		rewind().then((FileRewind value) { result = value; }).ignoreResult();
		answerUsageTestRequest(session, `"subtype":"success","response":` ~ testCase[0]);
		assert(!result.isNull, testCase[0]);
		assert(result.get.output == "Files rewound to state at message " ~ anchor);
		assert(result.get.skipped.isNull == (testCase[1] == 0), testCase[0]);
		if (testCase[1] != 0)
		{
			auto skipped = result.get.skipped.get;
			assert(skipped.total == testCase[1] && skipped.failed_backup.get == testCase[2], testCase[0]);
		}
	}

	foreach (testCase; [
		tuple(`"subtype":"success","response":{"canRewind":false,"error":"No files were restored: backup missing"}`,
			"No files were restored: backup missing"),
		tuple(`"subtype":"success","response":{"canRewind":false}`, "Claude could not rewind files"),
		tuple(`"subtype":"success","response":{"canRewind":true,"skippedLinks":0,"skippedForFailedBackup":1}`, ""),
		tuple(`"subtype":"error","error":"No file checkpoint found for this message."`,
			"Claude refused the control request: No file checkpoint found for this message."),
	])
	{
		Exception rejection;
		rewind().then((FileRewind) {
			assert(false, "File rewind should have rejected");
		}, (Exception error) {
			rejection = error;
		}).ignoreResult();
		answerUsageTestRequest(session, testCase[0]);
		assert(rejection !is null, testCase[0]);
		if (testCase[1].length)
			assert(rejection.msg == testCase[1], rejection.msg);
	}

	session.end(EndMode.finishTurn);
	socketManager.loop();
	auto sent = readText(transcript).splitLines();
	assert(sent.length == 2 + requestIds.length);
	foreach (i, requestId; requestIds)
		assert(parseJSON(sent[i + 2]) == parseJSON(`{"type":"control_request","request_id":"`
			~ requestId ~ `","request":{"subtype":"rewind_files","user_message_id":"` ~ anchor ~ `"}}`), sent[i + 2]);
}

@("Claude Send now follows the latest init capability and settles native replies")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : readText;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.typecons : tuple;

	auto scratch = TestDir("cl");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", `exec cat > "$1"`, "record-stdin", transcript]);
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	enum uuid = "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b";
	enum init = `{"type":"system","subtype":"init","session_id":"s","model":"sonnet",`
		~ `"cwd":"/work","claude_code_version":"send-now-unittest"`;

	Exception observeRejection(Promise!SendNowOutcome request, string context)
	{
		Exception rejection;
		request.then((SendNowOutcome) { assert(false, context); },
			(Exception error) { rejection = error; }).ignoreResult();
		drainNextTicks();
		return rejection;
	}

	void expectUnsupported(string context)
	{
		auto rejection = observeRejection(session.sendQueuedNow(uuid), context);
		assert(rejection !is null, context);
		assert(rejection.msg == "This Claude CLI does not support Send now", rejection.msg);
	}

	expectUnsupported("Send now before system/init");
	session.translateLiveLine(init ~ `,"capabilities":["interrupt_send_now_v1"]}`);
	answerUsageTestRequest(session, `"subtype":"success","response":{}`); // Rewind probe.

	string[] requestIds;
	auto requestSendNow()
	{
		auto request = session.sendQueuedNow(uuid);
		requestIds ~= pendingTestControlRequestId(session);
		return request;
	}

	foreach (testCase; [
		tuple("nothing_waiting", SendNowOutcome.nothing_waiting),
		tuple("delivering", SendNowOutcome.delivering),
		tuple("stopped", SendNowOutcome.stopped),
	])
	{
		Nullable!SendNowOutcome received;
		requestSendNow().then((SendNowOutcome value) { received = value; }).ignoreResult();
		drainNextTicks();
		assert(received.isNull, "Send now resolved before the native reply");
		answerUsageTestRequest(session, `"subtype":"success","response":{"still_queued":[],"send_now":`
			~ toJson(testCase[0]) ~ `}`);
		assert(!received.isNull && received.get == testCase[1], testCase[0]);
	}

	foreach (body; [
		`"subtype":"success","response":{"send_now":"later"}`,
		`"subtype":"success","response":{}`,
		`"subtype":"error","error":"Send now refused"`,
	])
	{
		auto request = requestSendNow();
		answerUsageTestRequest(session, body);
		assert(observeRejection(request, body) !is null, body);
	}

	session.translateLiveLine(init ~ `}`);
	expectUnsupported("Send now after system/init omits the capability");

	session.end(EndMode.finishTurn);
	socketManager.loop();
	auto input = readText(transcript);
	auto sent = input.splitLines();
	assert(sent.length == 3 + requestIds.length, input);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	assert(parseJSON(sent[1])["request"]["subtype"].str == "get_context_usage");
	assert(parseJSON(sent[2])["request"]["subtype"].str == "rewind_conversation");
	foreach (i, requestId; requestIds)
		assert(parseJSON(sent[i + 3]) == parseJSON(`{"type":"control_request","request_id":`
			~ toJson(requestId) ~ `,"request":{"subtype":"interrupt","send_now":true,"message_uuid":`
			~ toJson(uuid) ~ `}}`), sent[i + 3]);
}

@("Claude stopped file rewind interprets only anchored aggregate skip warnings")
unittest
{
	import std.exception : assertThrown;
	import std.typecons : tuple;

	// Merged output captured from the pinned CLI in the stopped rewind probe.
	enum clean = "Files rewound to state at message d7ec93cc-7ffe-417d-9ac4-acee6a8e31c8\n";
	enum singular = "Warning: 1 tracked path was skipped: the tracked path is (or became) a link or "
		~ "other non-regular file, its directory changed since the checkpoint, it is on another computer and "
		~ "the session was resumed, it is behind a link in a folder that sandboxed commands "
		~ "can write, its backup could not be safely read, or a file could not be "
		~ "backed up (files created since may be kept too). Run with --debug for the paths.\n"
		~ "Files rewound to state at message b25d5882-dce1-4ca0-8285-60d451e0518b\n";
	enum afterSingular = "Files rewound to state at message b25d5882-dce1-4ca0-8285-60d451e0518b\n";
	enum plural = "Warning: 2 tracked paths were skipped: the tracked path is (or became) a link or "
		~ "other non-regular file, its directory changed since the checkpoint, it is on another computer and "
		~ "the session was resumed, it is behind a link in a folder that sandboxed commands "
		~ "can write, its backup could not be safely read, or a file could not be "
		~ "backed up (files created since may be kept too). Run with --debug for the paths.\n"
		~ "Files rewound to state at message 9a092741-474e-4c0d-957f-f370c4e119f5\n";
	enum afterPlural = "Files rewound to state at message 9a092741-474e-4c0d-957f-f370c4e119f5\n";
	enum allSkipped = "Error: Failed to rewind: No files were restored: 1 file left unchanged because a backup failed. Run with --debug for the paths.\n";
	enum unknown = "Warning: something else\n" ~ clean;
	enum zero = "Warning: 0 tracked paths were skipped: reason\n" ~ clean;
	enum wrongPlural = "Warning: 1 tracked paths were skipped: reason\n" ~ clean;
	enum wrongSingular = "Warning: 2 tracked path was skipped: reason\n" ~ clean;
	enum unanchored = "note: Warning: 1 tracked path was skipped: reason\n" ~ clean;
	enum surrounding = "notice before\n" ~ singular ~ "notice after";

	foreach (testCase; [
		tuple(0, clean, true, 0u, clean),
		tuple(0, singular, true, 1u, afterSingular),
		tuple(0, plural, true, 2u, afterPlural),
		tuple(1, allSkipped, false, 0u, allSkipped),
		tuple(1, "", false, 0u, "Process exited with status 1"),
		tuple(0, unknown, true, 0u, unknown),
		tuple(0, zero, true, 0u, zero),
		tuple(0, wrongPlural, true, 0u, wrongPlural),
		tuple(0, wrongSingular, true, 0u, wrongSingular),
		tuple(0, unanchored, true, 0u, unanchored),
		tuple(0, surrounding, true, 1u, "notice before\n" ~ afterSingular ~ "notice after"),
	])
	{
		auto result = ClaudeCodeAgent.interpretRewindFilesOutput(testCase[0], testCase[1]);
		assert(result.success == testCase[2] && result.output == testCase[4], testCase[1]);
		assert(result.skipped.isNull == (testCase[3] == 0), testCase[1]);
		if (testCase[3] != 0)
			assert(result.skipped.get.total == testCase[3] && result.skipped.get.failed_backup.isNull, testCase[1]);
	}

	assertThrown(ClaudeCodeAgent.interpretRewindFilesOutput(0, singular ~ plural));
}

// A message replayed while another message's turn is running was absorbed
// as steering; a turn opener is replayed after its own `started` report.
unittest
{
	@JSONPartial static struct Probe { string type; @JSONOptional bool is_steering; }
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	bool[] steering;
	session.onOutput = (TranslatedEvent event) {
		auto probe = jsonParse!Probe(event.translated);
		if (probe.type == "item/started")
			steering ~= probe.is_steering;
	};
	void lifecycle(string uuid, string state)
	{
		session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":"` ~ uuid
			~ `","state":"` ~ state ~ `"}`);
	}
	void replay(string uuid)
	{
		session.translateLiveLine(`{"type":"user","uuid":"` ~ uuid
			~ `","isReplay":true,"message":{"role":"user","content":"m"}}`);
	}

	lifecycle("u1", "queued");
	lifecycle("u1", "started");
	replay("u1");
	lifecycle("u2", "queued");
	replay("u2");
	lifecycle("u2", "started");
	lifecycle("u2", "completed");
	lifecycle("u1", "completed");
	// Interrupted turn: the running message is cancelled, and a message
	// queued behind it opens the next turn.
	lifecycle("u3", "started");
	replay("u3");
	lifecycle("u4", "queued");
	lifecycle("u3", "cancelled");
	lifecycle("u4", "started");
	replay("u4");
	lifecycle("u4", "completed");
	// An interrupted turn may give way to a batch with several started
	// commands. Each replay belongs to that batch's turn start.
	foreach (uuid; ["u5", "u6", "u7"])
		lifecycle(uuid, "started");
	foreach (uuid; ["u5", "u6", "u7"])
		replay(uuid);
	assert(steering == [false, true, false, false, false, false, false]);
}

@("Claude acknowledges idle, queued and steered writes at their queued report")
unittest
{
	@JSONPartial static struct Probe
	{
		string type;
		@JSONOptional string uuid;
		@JSONOptional bool is_steering;
	}

	foreach (path; ["idle", "next turn", "steering"])
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);
		string[] acknowledged;
		string rawAcknowledgement;
		bool steered;
		session.onSubmissionQueued = (string uuid, string raw) {
			acknowledged ~= uuid;
			rawAcknowledgement = raw;
		};
		enum opener = "00000000-0000-4000-8000-000000000051";
		enum prompt = "00000000-0000-4000-8000-000000000052";
		session.onOutput = (TranslatedEvent event) {
			auto item = jsonParse!Probe(event.translated);
			if (item.type == "item/started" && item.uuid == prompt)
				steered = item.is_steering;
		};
		string lifecycle(string uuid, string state)
		{
			auto raw = `{"type":"command_lifecycle","command_uuid":` ~ toJson(uuid)
				~ `,"state":` ~ toJson(state) ~ "}";
			session.translateLiveLine(raw);
			return raw;
		}
		void replay(string uuid)
		{
			session.translateLiveLine(`{"type":"user","uuid":` ~ toJson(uuid)
				~ `,"isReplay":true,"message":{"role":"user","content":"prompt"}}`);
		}

		if (path != "idle")
		{
			session.sendMessage([ContentBlock("text", "opener")], nativeSubmissionUuid: opener).ignoreResult();
			lifecycle(opener, "queued");
			lifecycle(opener, "started");
			replay(opener);
			assert(acknowledged == [opener], path);
		}
		acknowledged = null;

		session.sendMessage([ContentBlock("text", "prompt")], nativeSubmissionUuid: prompt).ignoreResult();
		assert(acknowledged.length == 0, path);
		auto queued = lifecycle(prompt, "queued");
		assert(acknowledged == [prompt] && rawAcknowledgement == queued, path);
		if (path == "steering")
			replay(prompt);
		else if (path == "next turn")
			lifecycle(opener, "completed");
		lifecycle(prompt, "started");
		if (path != "steering")
			replay(prompt);
		lifecycle(prompt, "completed");
		assert(acknowledged == [prompt], path);
		assert(steered == (path == "steering"), path);
	}
}

@("Claude ignores unwritten and repeated queue reports")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	enum uuid = "00000000-0000-4000-8000-000000000053";
	enum queued = `{"type":"command_lifecycle","command_uuid":"` ~ uuid ~ `","state":"queued"}`;
	string[] acknowledged;
	session.onSubmissionQueued = (string id, string raw) { acknowledged ~= id; };

	session.translateLiveLine(queued);
	assert(acknowledged.length == 0);
	session.sendMessage([ContentBlock("text", "prompt")], nativeSubmissionUuid: uuid).ignoreResult();
	session.translateLiveLine(queued);
	session.translateLiveLine(queued);
	assert(acknowledged == [uuid]);
}

@("Claude does not acknowledge writes that finish before a queue report")
unittest
{
	foreach (state; ["completed", "cancelled"])
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);
		enum uuid = "00000000-0000-4000-8000-000000000054";
		string[] acknowledged;
		session.onSubmissionQueued = (string id, string raw) { acknowledged ~= id; };

		session.sendMessage([ContentBlock("text", "prompt")], nativeSubmissionUuid: uuid).ignoreResult();
		session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":"`
			~ uuid ~ `","state":` ~ toJson(state) ~ "}");
		session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":"`
			~ uuid ~ `","state":"queued"}`);
		assert(acknowledged.length == 0, state);
	}
}

@("Malformed Claude history rows are neither prompts nor fork points")
unittest
{
	auto agent = new ClaudeCodeAgent;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}}`;
	assert(agent.isHistoryPrompt(prompt));
	assert(agent.isForkableLine(prompt));
	foreach (line; ["", `"user"`, prompt ~ " garbage"])
	{
		assert(!agent.isHistoryPrompt(line), toJson(line));
		assert(!agent.isForkableLine(line), toJson(line));
	}
}

@("Malformed Claude stdout emits a non-JSON diagnostic")
unittest
{
	import cydo.protocol : AgentUnrecognizedEvent;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	foreach (line; ["", `"queue-operation"`,
		`{"type":"queue-operation","operation":"enqueue","content":"hello"} garbage`])
	{
		events = null;
		session.translateLiveLine(line);
		assert(events.length == 1, toJson(line));
		auto diagnostic = jsonParse!AgentUnrecognizedEvent(events[0].translated);
		assert(diagnostic.type == "agent/unrecognized" && diagnostic.reason == "non-JSON output");
		assert(events[0].raw == toJson(line));
	}
}

version (linux)
@("Claude file rewind starts its command in a new session")
unittest
{
	import core.sys.posix.unistd : getsid;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;
	import std.string : split;
	import ae.net.asockets : socketManager;

	auto scratch = TestDir("claude-rewind-session");
	auto executable = buildPath(scratch.path, "claude");
	// Stand in for the CLI only to report the session observed after exec.
	write(executable, "#!/bin/sh\n" ~ q"SH
[ "$1" = --resume ] && [ "$2" = test-session ] &&
	[ "$3" = --rewind-files ] && [ "$4" = test-message ] || exit 1
IFS=' ' read -r pid comm state ppid pgid sid rest < /proc/self/stat || exit 1
printf '%s %s\n' "$pid" "$sid"
SH");
	setAttributes(executable, octal!700);

	auto agent = new ClaudeCodeAgent;
	auto lease = testLaunch(profile: NativeHistoryProfile(agent.driver, scratch.path),
		executable: executable, isolation: LaunchIsolation.disabledByConfig);
	scope (exit) lease.release();
	auto launch = lease.launch;
	RewindResult result;
	agent.rewindFiles("test-session", "test-message", launch).then((RewindResult rewound) {
		result = rewound;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	assert(result.success, result.output);

	auto ids = result.output.split;
	assert(ids.length == 2, result.output);
	auto childPid = ids[0].to!int;
	auto childSession = ids[1].to!int;
	auto parentSession = getsid(0);
	assert(parentSession > 0);
	assert(childSession == childPid && childSession != parentSession,
		format("Claude rewind PID %d has session %d (backend session %d)",
			childPid, childSession, parentSession));
}

version (linux)
@("Direct Claude one-shot preserves cwd and isolated environment")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("claude-direct-oneshot");
	auto env = ScopedEnv(["AMBIENT": "inherited"]);
	auto executable = buildPath(scratch.path, "claude");
	write(executable, "#!/bin/sh\n" ~
		`printf '%s|%s|%s\n' "$PWD" "$CLAUDE_CONFIG_DIR" "${AMBIENT-unset}"` ~ "\n");
	setAttributes(executable, octal!700);

	auto config = scratch.sub("claude config");
	auto lease = testLaunch(spec: ProcessSpec(env: ["CLAUDE_CONFIG_DIR": config, "PATH": "/bin"],
		cwd: scratch.sub("workspace"), replaceEnvironment: true), executable: executable);
	scope (exit) lease.release();
	auto launch = lease.launch;

	auto agent = new ClaudeCodeAgent;
	string output;
	Exception failure;
	agent.completeOneShot("test prompt", "", launch, launch.coreForTest.cwd).then(
		(string result) { output = result; },
		(Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();

	if (failure !is null)
		throw failure;
	auto expected = launch.coreForTest.cwd ~ "|" ~ config ~ "|unset";
	assert(output == expected, format("Expected one-shot output %s, observed %s", expected, output));
}

version (linux)
@("Claude title restores the inherited wrapper limit and retains its bind source until exit")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : killAllAgentProcesses, withAgentProcessRegistryForTest;
	import cydo.foundation.process : withRaisedTestOpenFileLimit;
	import cydo.foundation.testing : FixtureReleaseGate, HangGuard;
	import std.conv : octal;
	import std.file : exists, readText, setAttributes, write;
	import std.path : buildPath;
	import std.string : strip;

	auto scratch = TestDir("claude-title-launch");
	auto executable = buildPath(scratch.path, "claude");
	auto source = executable ~ ".bind-source";
	auto limit = executable ~ ".wrapper-limit";
	auto gate = new FixtureReleaseGate(executable ~ ".release");
	scope (exit) gate.dispose();
	write(executable, "#!/bin/sh\n" ~ q"SCRIPT
IFS= read -r release < "$0.release" || exit 1
test -f "$0.bind-source" || exit 2
printf 'Generated title\n'
SCRIPT");
	setAttributes(executable, octal!700);
	write(source, "");

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		withAgentProcessRegistryForTest({
			auto taskLease = testLaunch(executable: executable, wrapper: ["/bin/sh", "-c", q"SCRIPT
test "$1" = --ro-bind && test -f "$2" || exit 3
ulimit -n > "$3" || exit 4
shift 3
exec "$@"
SCRIPT", "wrapper", "--ro-bind", source, limit], files: [source]);
			auto launch = taskLease.launch;
			auto guard = HangGuard("Claude title exit", {
				gate.release();
				killAllAgentProcesses();
			});
			scope (exit) guard.cancel();
			string title;
			Exception failure;
			bool removedAtCompletion;
			auto agent = new ClaudeCodeAgent;
			agent.completeOneShot("Generate a title", "", launch, scratch.path).then(
				(string result) {
					title = result;
					removedAtCompletion = !exists(source);
					guard.cancel();
				},
				(Exception error) { failure = error; guard.cancel(); }).ignoreResult();
			taskLease.release();
			auto retainedDuringTitle = exists(source);
			gate.release();
			socketManager.loop();

			guard.assertNotFired();
			assert(retainedDuringTitle, "Dropping the task lease removed the title's bind source");
			if (failure !is null)
				throw failure;
			assert(title == "Generated title" && removedAtCompletion);
			assert(readText(limit).strip == inherited.to!string);
		});
	});
}

version (linux)
@("Direct Claude rewind preserves cwd and isolated checkpoint environment")
unittest
{
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;
	import ae.net.asockets : socketManager;

	auto scratch = TestDir("claude-direct-rewind");
	auto env = ScopedEnv(["AMBIENT": "inherited"]);
	auto executable = buildPath(scratch.path, "claude");
	write(executable, "#!/bin/sh\n" ~ q"SH
[ "$1" = --resume ] && [ "$2" = test-session ] &&
	[ "$3" = --rewind-files ] && [ "$4" = test-message ] || exit 1
printf '%s|%s|%s|%s\n' "$PWD" "$CLAUDE_CONFIG_DIR" "$CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING" "${AMBIENT-unset}"
SH");
	setAttributes(executable, octal!700);

	auto agent = new ClaudeCodeAgent;
	auto config = scratch.sub("claude config");
	auto lease = testLaunch(profile: NativeHistoryProfile(agent.driver, config),
		spec: ProcessSpec(env: ["CLAUDE_CONFIG_DIR": config,
			"CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING": "1"],
			cwd: scratch.sub("workspace"), replaceEnvironment: true), executable: executable);
	scope (exit) lease.release();
	auto launch = lease.launch;

	RewindResult result;
	agent.rewindFiles("test-session", "test-message", launch).then((RewindResult rewound) {
		result = rewound;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	assert(result.success, result.output);
	auto expected = launch.coreForTest.cwd ~ "|" ~ config ~ "|1|unset\n";
	assert(result.output == expected,
		format("Expected rewind output %sObserved: %s", expected, result.output));
}

version (linux)
@("Direct Claude rewind preserves a normal exit of 255 and its checkpoint diagnostic")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;

	auto dir = TestDir("claude-rewind-255");
	auto executable = buildPath(dir.path, "claude");
	enum output = "No file checkpoint found";
	write(executable, "#!/bin/sh\nprintf '%s' '" ~ output ~ "' >&2\nexit 255\n");
	setAttributes(executable, octal!700);

	auto agent = new ClaudeCodeAgent;
	auto launch = testLaunch(executable: executable,
		profile: NativeHistoryProfile(agent.driver, dir.path)).launch;
	bool fulfilled;
	agent.rewindFiles("test-session", "test-message", launch).then((RewindResult result) {
		assert(!result.success && result.output == output, result.output);
		fulfilled = true;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	assert(fulfilled);
}

version (linux)
@("Claude file rewind preserves failure output and removes its owned recipe")
unittest
{
	checkClaudeRewindRecipe(7, false);
}

version (linux)
@("Claude file rewind removes its owned recipe on success")
unittest
{
	checkClaudeRewindRecipe(0, false);
}

version (linux)
@("Claude file rewind rejects a failed spawn and removes its owned recipe")
unittest
{
	checkClaudeRewindRecipe(0, true);
}

version (linux)
@("Claude file rewind rejects a killed process that reports no checkpoint")
unittest
{
	checkClaudeRewindRecipe(0, false, true);
}

version (linux) version (unittest)
private void checkClaudeRewindRecipe(int exitStatus, bool failSpawn, bool killed = false)
{
	import ae.net.asockets : socketManager;
	import cydo.runtime.launch.types : RuntimeDirBase;
	import std.conv : octal;
	import std.file : SpanMode, dirEntries, exists, setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("claude-rewind-recipe");
	auto wrapper = buildPath(scratch.path, "bwrap");
	auto executable = buildPath(scratch.path, "claude");
	auto borrowed = buildPath(scratch.path, "caller-owned");
	write(borrowed, "");
	// Exercise recipe rendering without requiring a namespace. The inner
	// sandbox-init sets the environment, and the rewind command verifies the
	// overlay it names before doing anything else.
	write(wrapper, "#!/bin/sh\n" ~ q"SH
while [ "$1" != -- ]; do shift; done
shift
printf 'wrapper stdout\n'
printf 'wrapper stderr' >&2
printf ' wrapper stdout\n'
exec "$@"
SH");
	write(executable, "#!/bin/sh\n" ~ q"SH
case $GIT_CONFIG_GLOBAL in */cydo-gitconfig-*) ;; *) exit 98 ;; esac
[ -f "$GIT_CONFIG_GLOBAL" ] || exit 99
SH" ~ (killed
		? "printf 'No file checkpoint found' >&2\nkill -KILL $$\n"
		: "printf 'stdout\\n'\nprintf 'stderr' >&2\nexit " ~ exitStatus.to!string ~ "\n"));
	setAttributes(wrapper, octal!700);
	setAttributes(executable, octal!700);

	auto agent = new ClaudeCodeAgent;
	ResolvedSandbox sandbox;
	sandbox.env["HOME"] = scratch.path;
	sandbox.env["CLAUDE_CONFIG_DIR"] = scratch.path;
	sandbox.isolate_filesystem = true;
	sandbox.bwrapCandidates = [wrapper];
	sandbox.runtimeBase = RuntimeDirBase(scratch.path, "runtime");
	sandbox.accountDir = scratch.sub("accounts");
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;

	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto lease = prepareCommandLaunch(sandbox,
		failSpawn ? buildPath(scratch.path, "missing-workspace") : "");
	auto launch = testLaunchVariant(lease.launch, null, executable, null, &profile);
	launch.artifacts.adopt(borrowed);

	bool fulfilled;
	RewindResult result;
	Exception failure;
	agent.rewindFiles("test-session", "test-message", launch).then((RewindResult rewound) {
		fulfilled = true;
		result = rewound;
	}, (Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();

	enum wrapperOutput = "wrapper stdout\nwrapper stderr wrapper stdout\n";
	if (failSpawn)
		assert(!fulfilled && failure !is null);
	else if (killed)
	{
		import std.algorithm : endsWith, startsWith;

		assert(!fulfilled && failure !is null);
		assert(failure.msg.startsWith("File rewind terminated (status ")
			&& failure.msg.endsWith(wrapperOutput ~ "No file checkpoint found"), failure.msg);
	}
	else
	{
		assert(fulfilled && failure is null);
		assert(result.success == (exitStatus == 0)
			&& result.output == wrapperOutput ~ "stdout\nstderr", result.output);
	}
	auto overlay = launch.recipeForTest.gitOverlay;
	assert(exists(borrowed) && exists(overlay));
	lease.release();
	assert(!exists(borrowed));
	foreach (entry; dirEntries(buildPath(scratch.path, "runtime"), "cydo-gitconfig-*", SpanMode.shallow))
		assert(false, "Leaked rewind Git overlay: " ~ entry.name);
}

@("Claude native rewind rejects non-string queue bookkeeping fields")
unittest
{
	import std.array : join;
	import std.exception : assertThrown;
	import cydo.agent.drivers.claude_queue : ClaudeHistoryError;

	auto agent = new ClaudeCodeAgent();
	bool[int] inactiveWithQueueRow(string queueRow)
	{
		return agent.inactiveHistoryLines([
			`{"type":"assistant","uuid":"root"}`,
			queueRow,
			`{"type":"assistant","uuid":"child","parentUuid":"root"}`,
			`{"type":"last-prompt","leafUuid":"root","rewound":true}`,
		].join("\n"));
	}

	auto inactive = inactiveWithQueueRow(
		`{"type":"queue-operation","operation":"dequeue","content":""}`);
	assert(inactive == [3: true, 4: true]);
	assertThrown!ClaudeHistoryError(inactiveWithQueueRow(
		`{"type":"queue-operation","operation":"dequeue","content":[]}`));
	assertThrown!ClaudeHistoryError(inactiveWithQueueRow(
		`{"type":"queue-operation","operation":[],"content":""}`));
}

@("Claude stdout serializes a canonical queue operation")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	enum enqueue = `{"item_id":[],"status":[],"operation":"enqueue","content":"queued","type":"queue\/operation"}`;
	session.translateLiveLine(enqueue);
	assert(events.length == 1 && events[0].raw is null);
	assert(events[0].translated == `{"type":"queue/operation","operation":"enqueue","content":"queued"}`);
	assert(!(new ClaudeCodeAgent).isTurnResult(events[0].translated));

	enum malformed = `{"type":"queue-operation","operation":"enqueue","content":[]}`;
	foreach (row; [
		`{"type":"queue-operation"}`,
		malformed,
	])
	{
		events = null;
		session.translateLiveLine(row);
		assert(events.length == 1 && events[0].translated == row && events[0].raw is null);
		auto history = translateClaudeHistoryEvent(row);
		if (row == malformed)
			assert(history.length == 1 && translatedEventHead(history[0].translated).type == "agent/unrecognized");
		else
			assert(history.length == 0);
	}

	events = null;
	session.translateLiveLine(
		`{"type":"queue-operation","ignored":18446744073709551616,"operation":18446744073709551616,"content":1e400}`);
	assert(events.length == 1 && events[0].raw is null);
	assert(events[0].translated ==
		`{"type":"queue-operation","operation":18446744073709551616,"content":1e400}`);
	assert(translatedEventHead(events[0].translated).type == "queue-operation");
}

@("Claude translates Grep input containing queue-operation as a tool call")
unittest
{
	import cydo.agent.queue_operation : parseQueueOperation, QueueOperationProbe;
	import cydo.protocol : ItemStartedEvent;

	foreach (input; [`{"pattern":"queue-operation"}`, `{"type":"queue-operation"}`])
	{
		auto test = new ClaudeLiveReplyTest;
		scope(exit) endAndAwaitExit(test.session);

		test.assistant("grep-message", `{"type":"tool_use","id":"grep-tool","name":"Grep","input":`
			~ input ~ "}");
		auto tool = test.expect("item/started", "item/completed", "turn/delta");
		auto start = jsonParse!ItemStartedEvent(tool[0].translated);
		assert(start.item_type == "tool_use" && start.name == "Grep");
		QueueOperationProbe op;
		assert(!parseQueueOperation(tool[0].translated, op));
	}
}

// The history path registrar receives the init event's session ID and cwd
// before the native-ID callback fires, so the live binding created in that
// callback can already resolve the session's history path.
unittest
{
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	string[] order;
	auto session = new ClaudeCodeSession("true", null, null, null, SessionConfig.init,
		(string sessionId, string cwd) { order ~= "register:" ~ sessionId ~ ":" ~ cwd; });
	scope(exit) killAndAwaitExit(session);
	session.onNativeSessionStarted = (string sessionId) {
		order ~= "native:" ~ sessionId;
	};
	session.translateLiveLine(
		`{"type":"system","subtype":"init","session_id":"reg-id","cwd":"/mnt/scratch/proj","claude_code_version":"fixture"}`);
	assert(order.length >= 2
		&& order[0] == "register:reg-id:/mnt/scratch/proj"
		&& order[1] == "native:reg-id",
		"Claude must register the history path before delivering its native ID");
}

@("Claude contains a history registrar error before announcing the native session")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.protocol : TaskDiagnosticEvent;

	enum init = `{"type":"system","subtype":"init","session_id":"reg-id","cwd":"/project","claude_code_version":"fixture"}`;
	ClaudeCodeSession.rewindSupportByVersion_["fixture"] = false;
	auto session = new ClaudeCodeSession("true",
		historyPathRegistrar: (string id, string cwd) { throw new Exception("second transcript"); },
		wrapperPrefix: ["sh", "-c", `printf '%s\n' "$1"`, "claude-registrar-test", init]);
	bool started;
	string[] diagnostics;
	session.onNativeSessionStarted = (string) { started = true; };
	session.onOutput = (TranslatedEvent event) {
		if (parseJSON(event.translated)["type"].str == TaskDiagnosticEvent.init.type)
		{
			assert(event.retainAcrossReload);
			diagnostics ~= jsonParse!TaskDiagnosticEvent(event.translated).body;
		}
	};
	socketManager.loop();
	assert(!started);
	assert(diagnostics == ["Failed to process agent stdout: second transcript"]);
}

// Live assistant frames carry the block they announce at frame index 0, just
// before that block's content_block_stop (as Claude Code 2.1.319 streams a
// reasoning block, a narration block, then text). What the frame says about
// the block (narration, extras) must land on that stream block's item.
unittest
{
	@JSONPartial static struct CompletedProbe
	{
		string type;
		@JSONOptional string item_id;
		@JSONOptional bool is_narration;
		@JSONOptional JSONFragment extras;
	}

	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	string streamEvent(string event) { return `{"type":"stream_event","event":` ~ event ~ `}`; }
	void block(int index, string type, string frameBlock, string frameFields)
	{
		auto i = to!string(index);
		session.translateLiveLine(streamEvent(`{"type":"content_block_start","index":` ~ i
			~ `,"content_block":{"type":"` ~ type ~ `"}}`));
		session.translateLiveLine(`{"type":"assistant","message":{"id":"narration-message","content":[` ~ frameBlock ~ `]}`
			~ frameFields ~ `}`);
		session.translateLiveLine(streamEvent(`{"type":"content_block_stop","index":` ~ i ~ `}`));
	}

	session.translateLiveLine(streamEvent(`{"type":"message_start","message":{"id":"narration-message"}}`));
	block(0, "thinking", `{"type":"thinking","thinking":"private reasoning","signature":"s"}`, ``);
	block(1, "thinking", `{"type":"thinking","thinking":"Checking the fixture.","signature":"s","fixture_extra":1}`,
		`,"narration_block_indexes":[0]`);
	block(2, "thinking", `{"type":"thinking","thinking":"","signature":"s"}`,
		`,"narration_block_indexes":[0]`);
	block(3, "text", `{"type":"text","text":"done","caller":{"type":"stage3-unknown-caller"}}`, ``);

	CompletedProbe[string] completed;
	foreach (ev; events)
	{
		auto probe = jsonParse!CompletedProbe(ev.translated);
		if (probe.type == "item/completed")
			completed[probe.item_id] = probe;
	}
	assert(completed.length == 4);
	assert(!completed["cc-block-0"].is_narration);
	assert(completed["cc-block-0"].extras.json is null);
	assert(completed["cc-block-1"].is_narration);
	assert(completed["cc-block-1"].extras.json == `{"fixture_extra":1}`);
	assert(!completed["cc-block-2"].is_narration,
		"a listed block without thinking text is ordinary thinking");
	assert(!completed["cc-block-3"].is_narration);
	assert(completed["cc-block-3"].extras.json == `{"caller":{"type":"stage3-unknown-caller"}}`);
}

unittest
{
	@JSONPartial static struct DiagnosticProbe
	{
		string type;
		string severity;
		string subject;
		string body;
	}

	auto liveRaw =
		`{"type":"assistant","is_api_error_message":true,"message":{"id":"f3a3dd28-77e8-4082-a6b0-44509f6687ad","model":"<synthetic>","content":[{"type":"text","text":"API Error: 400 forced test error"}]},"parent_tool_use_id":null}`;
	TranslatedEvent[] liveEvents;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { liveEvents ~= event; };
	session.translateAssistantLive(liveRaw);
	assert(liveEvents.length == 1);
	auto live = jsonParse!DiagnosticProbe(liveEvents[0].translated);
	assert(live.type == "cydo/task_diagnostic");
	assert(live.severity == "error");
	assert(live.subject == "Agent error");
	assert(live.body == "API Error: 400 forced test error");
	assert(liveEvents[0].raw == liveRaw);
	assert(!liveEvents[0].retainAcrossReload);

	auto historyRaw =
		`{"type":"assistant","isApiErrorMessage":true,"message":{"id":"history-error","content":[{"type":"thinking","thinking":"history reasoning"},{"type":"text","text":"history error"}]}}`;
	assert((new ClaudeCodeAgent()).extractPersistedHistoryBoundaries(historyRaw).length == 0);
	auto historyEvents = translateAssistantHistory(historyRaw);
	assert(historyEvents.length == 1);
	auto history = jsonParse!DiagnosticProbe(historyEvents[0].translated);
	assert(history.type == "cydo/task_diagnostic");
	assert(history.severity == "error");
	assert(history.subject == "Agent error");
	assert(history.body == "history reasoninghistory error");
	assert(historyEvents[0].raw == historyRaw);
}

@("Claude Kill withdraws an open permission prompt without answering it")
unittest
{
	import core.sys.posix.signal : SIGKILL;

	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("claude", null, ["sh", "-c",
		"IFS= read -r initialize; exec cat >&2"]);
	auto decision = new Promise!string;
	string[] stages, sources, withdrawn, stdinLines;
	int[] statuses;
	session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "item/permission")
		{
			stages ~= event.translated;
			sources ~= event.raw;
		}
	};
	session.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
		return decision;
	};
	session.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
	session.onStderr = (string line) { stdinLines ~= line; };
	session.onExit = (int status) { statuses ~= status; };
	enum request = `{"type":"control_request","request_id":"pending","request":`
		~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1","input":{}}}`;
	session.translateLiveLine(request);
	assert(stages == [toJson(ItemPermissionEvent("item/permission", "toolu_1", ItemPermissionStage.asked))]);
	assert(sources == [request]);

	session.kill();
	assert(session.alive && session.canKill);
	assert(withdrawn == ["toolu_1"]);
	decision.fulfill(`{"behavior":"deny","message":"late decision"}`);
	drainNextTicks();
	socketManager.loop();

	assert(statuses == [-SIGKILL] && !session.canKill);
	assert(withdrawn == ["toolu_1"] && stages == [
		toJson(ItemPermissionEvent("item/permission", "toolu_1", ItemPermissionStage.asked)),
		toJson(ItemPermissionEvent("item/permission", "toolu_1", ItemPermissionStage.withdrawn)),
	]);
	assert(sources == [request, request]);
	assert(stdinLines.length == 0 && session.answeredPermissionRequests_.length == 0);
}

unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : drainNextTicks;

	void assertRejected(Promise!AgentSubmissionReceipt submission,
		string expectedMessage)
	{
		bool fulfilled;
		string rejectionMessage;
		submission.then((AgentSubmissionReceipt receipt) {
			fulfilled = true;
		}, (Exception error) {
			rejectionMessage = error.msg;
		}).ignoreResult();
		drainNextTicks();
		assert(!fulfilled && rejectionMessage == expectedMessage);
	}

	// A live local stdin enqueue is Claude's only submission receipt; it must
	// not wait for an app-server response that Claude does not provide.
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);

		bool fulfilled;
		session.sendMessage([ContentBlock("text", "local enqueue")],
			"ignored-nonce").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.localEnqueued);
			fulfilled = true;
		}).ignoreResult();
		drainNextTicks();
		assert(fulfilled);
	}

	{
		enum nonce = "a32a27af-7cc1-429d-888d-637c6cfcf9dd";
		auto input = jsonParse!ClaudeInput(ClaudeCodeSession.serializeClaudeInput(
			[ContentBlock("text", "browser prompt")], nonce, MessageSource.user).line);
		assert(input.uuid == nonce);
		assert(input.text_not_typed);
	}

	{
		enum supplied = "A32A27AF-7CC1-429D-888D-637C6CFCF9DD";
		auto input = jsonParse!ClaudeInput(ClaudeCodeSession.serializeClaudeInput(
			[ContentBlock("text", "uuid transport")], supplied, MessageSource.harness).line);
		assert(input.uuid == supplied);
		assert(input.text_not_typed);
	}

	{
		auto input = jsonParse!ClaudeInput(ClaudeCodeSession.serializeClaudeInput(
			[ContentBlock("text", "uuid transport")], null, MessageSource.harness).line);
		import std.uuid : UUID;
		assert(!UUID(input.uuid).empty);
	}

	foreach (invalid; ["not-a-uuid", "00000000-0000-0000-0000-000000000000"])
	{
		bool rejected;
		try ClaudeCodeSession.serializeClaudeInput([ContentBlock("text", "invalid uuid")], invalid,
			MessageSource.harness);
		catch (Exception) rejected = true;
		assert(rejected);
	}

	// Closing input rejects new messages while the existing child can still exit.
	{
		auto session = new ClaudeCodeSession("claude", null, ["sh", "-c", "exec cat >&2"]);
		int[] statuses;
		bool notifiedExit;
		session.onPublishedStateChanged = { notifiedExit |= !session.alive; };
		session.onExit = (int status) {
			assert(!session.alive && notifiedExit);
			statuses ~= status;
		};
		auto decision = new Promise!string;
		int prompts;
		string[] withdrawn;
		string[] permissionEvents;
		session.onOutput = (TranslatedEvent event) { permissionEvents ~= event.translated; };
		session.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
		session.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
			++prompts;
			return decision;
		};
		enum request = `{"type":"control_request","request_id":"pending","request":`
			~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1","input":{}}}`;
		session.translateLiveLine(request);
		assert(prompts == 1);
		session.end(EndMode.finishTurn);
		assert(session.alive && session.inputClosed);
		session.interrupt();
		session.translateLiveLine(`{"type":"control_request","request_id":"late","request":`
			~ `{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_2","input":{}}}`);
		session.translateLiveLine(`{"type":"control_request","request_id":"hook","request":`
			~ `{"subtype":"hook_callback"}}`);
		decision.fulfill("{}");
		drainNextTicks();
		assert(prompts == 1 && session.answeredPermissionRequests_.length == 0);
		assert(withdrawn == ["toolu_1"] && permissionEvents == [
			toJson(ItemPermissionEvent("item/permission", "toolu_1", ItemPermissionStage.asked)),
			toJson(ItemPermissionEvent("item/permission", "toolu_1", ItemPermissionStage.withdrawn)),
		]);
		assertRejected(session.sendMessage([ContentBlock("text", "too late")]),
			"agent input is closed");

		socketManager.loop();
		assert(statuses == [0]);
	}

	// Content conversion failures likewise belong to the promise contract,
	// rather than escaping synchronously before a caller can attach rejection
	// handling.
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);

		Promise!AgentSubmissionReceipt submission;
		try
			submission = session.sendMessage([
				ContentBlock("unsupported", "cannot serialize"),
			]);
		catch (Exception error)
			assert(false, "sendMessage threw instead of returning a rejection: "
				~ error.msg);
		assertRejected(submission,
			"Unsupported content block type for Claude: unsupported");
	}
}

private:

struct ClaudeControlRequest
{
	string type = "control_request";
	string request_id;
	struct Req { string subtype; @JSONOptional string task_id; }
	Req request;
}

/// Our answer to a `control_request` the CLI sent.
struct ClaudeControlResponse
{
	string type = "control_response";
	static struct Body
	{
		string subtype;
		string request_id;
		@JSONOptional JSONFragment response;
		@JSONOptional string error;
	}
	Body response;

	static ClaudeControlResponse success(string requestId, JSONFragment payload)
	{
		ClaudeControlResponse r;
		r.response = Body("success", requestId, payload, null);
		return r;
	}

	static ClaudeControlResponse error(string requestId, string message)
	{
		ClaudeControlResponse r;
		r.response = Body("error", requestId, JSONFragment.init, message);
		return r;
	}
}

struct ClaudeTextBlock { string type = "text"; string text; }
struct ClaudeImageSource { string type = "base64"; string data; string media_type; }
struct ClaudeImageBlock { string type = "image"; ClaudeImageSource source; }

struct ClaudeInput
{
	string type;
	string uuid;
	ClaudeInputMessage message;
	string session_id;
	Nullable!string parent_tool_use_id;  // always null for a prompt to the main agent
	@JSONOptional ClaudeInputOrigin origin;
	@JSONOptional bool text_not_typed;
}

/// Provenance of a user-role message (`origin`); absent = unattributed.
struct ClaudeInputOrigin
{
	string kind;
}

struct ClaudeInputMessage
{
	string role;
	JSONFragment content;  // string or content block array (JSONFragment serializes as-is)
}

/// Mangle a project path the same way Claude CLI does: replace every
/// non-alphanumeric character with '-'.
private string mangleProjectPath(string path)
{
	auto buf = path.dup;
	foreach (ref c; buf)
		if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')))
			c = '-';
	return buf.idup;
}

private struct McpConfigEnv
{
	string CYDO_TID;
	string CYDO_SOCKET;
	string CYDO_TOOL_PLACEHOLDERS;
	string CYDO_INCLUDE_TOOLS;
}

private struct McpConfigServer
{
	string type = "stdio";
	string command;
	string[] args;
	McpConfigEnv env;
	// Claude Code ≥2.1.2xx defers MCP tools behind ToolSearch by default.
	// cydo's tools are the session's core workflow verbs (Task, SwitchMode,
	// Ask, …); they must stay in the model's tool list unconditionally.
	bool alwaysLoad = true;
	int timeout = 2_147_483_647;
}

private struct McpConfigServers { McpConfigServer cydo; }
private struct McpConfig { McpConfigServers mcpServers; }

/// Generate a temporary MCP config file pointing to the cydo binary.
/// mcpSocketPath is the absolute path to the backend's UNIX socket for MCP calls.
string generateMcpConfig(int tid, const ref NativeHistoryProfile profile,
	string[string] placeholders = null,
	string[] includeTools = null,
	string mcpSocketPath = "")
{
	import std.array : join;
	import std.exception : enforce;
	import std.file : mkdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_materialization : writeTempFile;

	enforce(profile.driver == AgentDriver.claude,
		"Claude MCP config requires a Claude native history profile");
	auto configDir = buildPath(profile.root, "mcp-configs");
	mkdirRecurse(configDir);

	auto cydoBin = cydoBinaryPath;

	import ae.utils.array : nonNull;

	// MCP config pointing to our binary in MCP server mode.
	// CYDO_SOCKET tells the proxy to connect via UNIX socket (no auth needed).
	auto cfg = McpConfig(McpConfigServers(McpConfigServer(
		"stdio",
		cydoBin,
		["mcp-server"],
		McpConfigEnv(
			to!string(tid),
			mcpSocketPath.nonNull,
			toJson(placeholders),
			includeTools is null ? "" : includeTools.join(","),
		),
	)));
	return writeTempFile(configDir, "cydo-" ~ tid.to!string ~ "-", toJson(cfg), ".json");
}

unittest
{
	import std.algorithm : endsWith, startsWith;
	import std.exception : assertThrown;
	import std.file : exists, readText, rmdirRecurse;
	import std.path : baseName, buildPath, dirName;

	auto scratch = TestDir("cl");
	auto root = scratch.path;
	auto profile = NativeHistoryProfile(AgentDriver.claude,
		buildPath(root, "supplied-profile"));
	auto placeholders = [
		"singletons": "- integrate: Integrate changes.",
		"creatable_entry_points": "- agentic: Orchestrated session",
	];
	auto configPath = generateMcpConfig(42, profile, placeholders);
	assert(dirName(configPath) == buildPath(profile.root, "mcp-configs"));
	assert(baseName(configPath).startsWith("cydo-42-") && configPath.endsWith(".json"));
	assert(exists(configPath));
	@JSONPartial struct ConfigServer { string[string] env; }
	@JSONPartial struct Config { ConfigServer[string] mcpServers; }
	auto configEnv = jsonParse!Config(readText(configPath)).mcpServers["cydo"].env;
	assert(jsonParse!(string[string])(configEnv["CYDO_TOOL_PLACEHOLDERS"]) == placeholders);
	foreach (key; ["CYDO_CREATABLE_TYPES", "CYDO_SWITCHMODES", "CYDO_HANDOFFS", "CYDO_SINGLETONS"])
		assert(key !in configEnv);
	auto wrongDriverProfile = NativeHistoryProfile(AgentDriver.codex,
		buildPath(root, "wrong-driver"));
	assertThrown!Exception(generateMcpConfig(42, wrongDriverProfile));
}

/// Build a Claude-wire-format content array from agnostic ContentBlock[].
/// Returns a JSONFragment suitable for embedding in ClaudeInputMessage.content.
private JSONFragment buildClaudeContentBlocks(const(ContentBlock)[] blocks)
{
	import cydo.protocol : ContentBlock;

	string json = "[";
	foreach (i, ref b; blocks)
	{
		if (i > 0) json ~= ",";
		if (b.type == "text")
		{
			ClaudeTextBlock tb;
			tb.text = b.text;
			json ~= toJson(tb);
		}
		else if (b.type == "image")
		{
			ClaudeImageBlock ib;
			ib.source.data = b.data;
			ib.source.media_type = b.media_type;
			json ~= toJson(ib);
		}
		else
		{
			throw new Exception("Unsupported content block type for Claude: " ~ b.type);
		}
	}
	json ~= "]";
	return JSONFragment(json);
}

// ─── Protocol translation (moved from protocol.d) ────────────────────────

// ─── History translation (stateless — complete JSONL messages) ────────────


unittest
{
	import std.datetime : SysTime;
	import std.exception : assertThrown;

	auto agent = new ClaudeCodeAgent;
	enum timestamp = "2026-03-30T14:29:14.993Z";
	auto expected = SysTime.fromISOExtString(timestamp).stdTime;
	assert(agent.workRecordTime(
		`{"type":"user","timestamp":"` ~ timestamp ~ `"}`).get.stdTime == expected);
	assert(agent.workRecordTime(
		`{"type":"assistant","timestamp":"` ~ timestamp ~ `","message":{"content":[`
		~ `{"type":"tool_use","input":{"timestamp":"2026-03-30T15:00:00Z"}}]}}`
		).get.stdTime == expected);

	foreach (record; [
		`{"type":"last-prompt"}`,
		`{"type":"queue-operation","timestamp":"2026-03-30T15:00:00Z"}`,
		`{"type":"attachment","timestamp":"2026-03-30T15:00:00Z","attachment":{"type":"user"}}`,
		`{"type":"system","subtype":"away_summary","timestamp":"2026-03-30T15:00:00Z"}`,
		`{"type":"file-history-snapshot"}`,
	])
		assert(agent.workRecordTime(record).isNull, record);

	assertThrown(agent.workRecordTime(`{"type":"user"}`));
	assertThrown(agent.workRecordTime("invalid JSON"));
	assertThrown(agent.workRecordTime("{}"));
	assertThrown(agent.workRecordTime(`{"type":""}`));
	assertThrown(agent.workRecordTime(`{"type":"attachment","timestamp":"bogus"}`));
}

/// Route a raw Claude JSONL history line to the appropriate translator.
/// Returns zero or more agnostic event pairs.
package(cydo) TranslatedEvent[] translateClaudeHistoryEvent(string rawLine)
{
	auto row = ClaudeCodeAgent.parseHistoryRow(rawLine);
	return translateClaudeHistoryEvent(rawLine, row, 0);
}

private TranslatedEvent[] translateClaudeHistoryEvent(string rawLine,
	const ref ClaudeCodeAgent.HistoryRow row, size_t blockIndexBase, string* displayError = null,
	bool subagentRoot = false)
{
	if (row.structuralError.length)
		return [TranslatedEvent(makeUnrecognizedEvent("history parse error: " ~ row.structuralError), rawLine)];

	Nullable!string timestamp;
	try
	{
		timestamp = row.timestampText();
	}
	catch (Exception e)
		return [TranslatedEvent(makeUnrecognizedEvent("history parse error: " ~ e.msg), rawLine)];
	AbsTime ts;
	if (!timestamp.isNull)
	{
		try
			ts = parseIso8601Timestamp(timestamp.get);
		catch (Exception e)
		{
			if (row.type != "attachment" || displayError is null)
				throw e;
			*displayError = e.msg;
			return [];
		}
	}

	TranslatedEvent[] result;
	switch (row.type)
	{
		case "assistant":
			result = translateAssistantHistory(rawLine, blockIndexBase, displayError, subagentRoot);
			break;
		case "user":
			result = normalizeUserHistory(rawLine, row, subagentRoot);
			break;
		case "stream_event":
			return []; // not stored in JSONL history
		default:
			auto t = translateClaudeEvent(rawLine, "");
			result = t.translated !is null ? [t] : [];
			break;
	}
	foreach (ref ev; result)
		if (ev.ts == AbsTime.init)
			ev.ts = ts;
	return result;
}

package(cydo) enum ClaudeHistoryProjectionKind { events, diagnostic }

package(cydo) struct ClaudeHistoryProjection
{
	ClaudeHistoryProjectionKind kind;
	TranslatedEvent[] events;
	string error;
}

private ClaudeHistoryProjection projectClaudeHistoryEvent(string raw, const ref ClaudeCodeAgent.HistoryRow row,
	size_t blockIndexBase, bool subagentRoot = false)
{
	ClaudeHistoryProjection projection;
	projection.events = translateClaudeHistoryEvent(raw, row, blockIndexBase, &projection.error,
		subagentRoot);
	@JSONPartial static struct EventType { string type; }
	if (projection.events.length == 1 &&
		translatedEventAs!EventType(projection.events[0].translated).type == "agent/unrecognized")
		projection.kind = ClaudeHistoryProjectionKind.diagnostic;
	return projection;
}

/// Derive ownership from the same projection that displays the row on replay.
package(cydo) ContextOwner historyContextOwner(string raw, const ref ClaudeCodeAgent.HistoryRow row,
	const(ClaudeHistoryProjection)* projection, string toolId)
{
	import cydo.protocol : ContextOwnerKind;
	if (row.type != "user" && row.type != "assistant" &&
		!(row.type == "system" && (row.subtype == "compact_boundary" ||
			row.subtype == "informational" || row.subtype == "local_command")))
		return ContextOwner.init;
	ClaudeHistoryProjection local;
	if (projection is null)
	{
		local = projectClaudeHistoryEvent(raw, row, 0);
		projection = &local;
	}
	enforce(!projection.error.length, projection.error);
	if (row.type == "assistant" && row.kind != ClaudeCodeAgent.HistoryRowKind.assistant)
		return ContextOwner.init;
	auto projected = projection.events;
	@JSONPartial static struct Identity
	{
		JSONFragment type;
		@JSONOptional JSONFragment item_type, item_id, uuid;
		@JSONOptional string reason;
	}

	ContextOwner message, tool;
	foreach (ref event; projected)
	{
		auto identity = translatedEventAs!Identity(event.translated);
		auto type = ClaudeCodeAgent.transcriptUuid(identity.type);
		enforce(type.length, "Translated Claude event requires a string type");
		switch (type)
		{
			case "agent/unrecognized":
				throw new Exception(identity.reason);
			case "item/result":
			{
				auto id = ClaudeCodeAgent.transcriptUuid(identity.item_id);
				enforce(id.length, "Claude tool result row requires a string tool_use_id");
				tool = ContextOwner(ContextOwnerKind.tool, id);
				break;
			}
			case "item/started":
				if (ClaudeCodeAgent.transcriptUuid(identity.item_type) == "user_message")
					message = ContextOwner(ContextOwnerKind.message, ClaudeCodeAgent.transcriptUuid(identity.uuid));
				break;
			case "turn/stop":
				if (projected.length > 1)
					message = ContextOwner(ContextOwnerKind.message, ClaudeCodeAgent.transcriptUuid(identity.uuid));
				break;
			case "session/compacted", "agent/notice", "agent/command_output":
				message = ContextOwner(ContextOwnerKind.message, ClaudeCodeAgent.transcriptUuid(identity.uuid));
				break;
			default:
				break;
		}
	}
	if (!tool.id.length)
		return message;
	enforce(tool.id == toolId, "Claude tool result row does not match projected tool_use_id");
	return tool;
}

unittest
{
	import std.exception : assertThrown;
	import std.algorithm : canFind;

	auto agent = new ClaudeCodeAgent();
	auto replay = agent.createHistoryReplay();
	auto malformed = replay.translateHistoryLine("null", 1);
	assert(malformed.length == 1);
	assert(parseJSON(malformed[0].translated)["type"].str == "agent/unrecognized"
		&& malformed[0].raw == "null");
	assert(replay.finishHistoryReplay().length == 0);
	string assistant(string id, string uuid, string content, string extra = "")
	{
		return `{"type":"assistant","uuid":"` ~ uuid ~ `","timestamp":"2026-06-11T06:00:0` ~ uuid ~ `Z","message":{"id":"` ~ id ~ `","content":[` ~ content ~ `]}` ~ extra ~ `}`;
	}
	auto a1 = assistant("X", "1", `{"type":"text","text":"a"}`);
	auto a2 = assistant("X", "2", `{"type":"text","text":"b"}`);
	auto a3 = assistant("Y", "3", `{"type":"text","text":"c"}`);
	auto result = `{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}}`;
	auto prompt = `{"type":"user","message":{"content":"next"}}`;
	replay = agent.createHistoryReplay();
	auto first = replay.translateHistoryLine(a1, 1);
	assert(first.length == 2 && first[0].translated.canFind(`"text":"a"`));
	foreach (event; first)
		assert(!event.translated.canFind(`"type":"turn/stop"`)
			&& event.translated.canFind(`"item_id":"cc-hist-0"`));
	assert(replay.translateHistoryLine(result, 2).length > 0);
	auto second = replay.translateHistoryLine(a2, 3);
	assert(second.length == 2 && second[0].translated.canFind(`"text":"b"`));
	foreach (event; second)
		assert(!event.translated.canFind(`"type":"turn/stop"`)
			&& event.translated.canFind(`"item_id":"cc-hist-1"`));
	auto next = replay.translateHistoryLine(a3, 4);
	assert(next.length == 3 && next[0].translated.canFind(`"type":"turn/stop"`));
	assert(next[0].raw == a2 && next[0].sourceLine == 3);
	assert(next[0].ts == translateClaudeHistoryEvent(a2)[$ - 1].ts);
	assert(next[1].translated.canFind(`"text":"c"`));
	assert(next[1].translated.canFind(`"item_id":"cc-hist-0"`)
		&& next[2].translated.canFind(`"item_id":"cc-hist-0"`));
	assert(!next[1].translated.canFind(`"type":"turn/stop"`)
		&& !next[2].translated.canFind(`"type":"turn/stop"`));
	auto last = replay.finishHistoryReplay();
	assert(last.length == 1 && last[0].raw == a3
		&& last[0].translated.canFind(`"type":"turn/stop"`));

	replay = agent.createHistoryReplay();
	replay.translateHistoryLine(a1, 1);
	replay.translateHistoryLine(prompt, 2);
	assertThrown!ClaudeHistoryError(replay.translateHistoryLine(a2, 3));
	replay = agent.createHistoryReplay();
	replay.translateHistoryLine(a1, 1);
	replay.translateHistoryLine(a3, 2);
	assertThrown!ClaudeHistoryError(replay.translateHistoryLine(a2, 3));

	replay = agent.createHistoryReplay();
	replay.translateHistoryLine(a1, 1);
	auto child = assistant("C", "5", `{"type":"text","text":"child"}`, `,"parent_tool_use_id":"tool"`);
	auto apiError = assistant("E", "6", `{"type":"text","text":"error"}`, `,"isApiErrorMessage":true`);
	replay.translateHistoryLine(child, 3);
	auto denial = `{"type":"system","subtype":"permission_denied","tool_use_id":"tool","decision_reason_type":"rule"}`;
	assert(replay.translateHistoryLine(denial, 4)[0].translated.canFind(`"type":"item/denied"`));
	foreach (inside; [
		`{"type":"summary","summary":"summary"}`,
		`{"type":"system","subtype":"informational","level":"info","content":"Fixture notice"}`,
		`{"type":"system","subtype":"scheduled_task_fire"}`,
		`{"type":"api-request-blob"}`,
		`{"type":"user","isMeta":true,"turnCompanion":true,"message":{"content":"[Image: original 2x2]"}}`,
		`{"type":"user","parent_tool_use_id":"tool","message":{"content":"nested prompt"}}`,
	])
		foreach (event; replay.translateHistoryLine(inside, 5))
			assert(!event.translated.canFind(`"type":"turn/stop"`));
	auto afterOtherLines = replay.translateHistoryLine(a2, 6);
	assert(afterOtherLines.length == 2);
	foreach (event; afterOtherLines)
		assert(event.translated.canFind(`"item_id":"cc-hist-1"`));
	assert(replay.finishHistoryReplay()[0].raw == a2);

	enum companion = `{"type":"user","isMeta":true,"turnCompanion":true,"message":{"content":"[Image: original 2x2]"}}`;
	foreach (ending; [prompt, apiError,
		`{"type":"system","subtype":"compact_boundary"}`,
		`{"type":"system","subtype":"model_refusal_fallback","content":"Refused; using fallback","retractedMessageUuids":["other"]}`])
	{
		replay = agent.createHistoryReplay();
		replay.translateHistoryLine(a1, 1);
		auto metadata = replay.translateHistoryLine(companion, 2);
		assert(metadata.length == 1 && metadata[0].translated.canFind(`"is_meta":true`));
		auto ended = replay.translateHistoryLine(ending, 3);
		assert(ended.length >= 2 && ended[0].raw == a1 && ended[0].sourceLine == 1);
		assert(ended[0].translated.canFind(`"type":"turn/stop"`));
		assert(ended[1].raw == ending);
		assert(replay.finishHistoryReplay().length == 0);
	}

}

unittest
{
	import std.algorithm : canFind;

	auto line = `{"type":"assistant","uuid":"record","message":{"id":"message","content":[{"type":"text","text":"one"},{"type":"text","text":"two"},{"type":"tool_use","id":"tool-id","name":"Bash","input":{"command":"true"}}]}}`;
	auto events = translateAssistantHistory(line, 2);
	assert(events.length == 7);
	assert(events[0].translated.canFind(`"item_id":"cc-hist-2"`));
	assert(events[2].translated.canFind(`"item_id":"cc-hist-3"`));
	assert(events[4].translated.canFind(`"item_id":"tool-id"`));
}

unittest
{
	@JSONPartial static struct CompletedProbe
	{
		string type;
		@JSONOptional JSONFragment extras;
	}

	auto events = translateAssistantHistory(
		`{"type":"assistant","message":{"id":"message","content":[{"type":"text","text":"done","caller":{"type":"stage3-unknown-caller"}}]}}`);
	assert(events.length == 3);
	auto completed = jsonParse!CompletedProbe(events[1].translated);
	assert(completed.type == "item/completed");
	assert(completed.extras.json == `{"caller":{"type":"stage3-unknown-caller"}}`);
}

@("Malformed Claude history input emits a parse diagnostic")
unittest
{
	import std.algorithm : startsWith;
	import cydo.protocol : AgentUnrecognizedEvent;

	foreach (line; ["", `"user"`, "null",
		`{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}} garbage`])
	{
		auto translated = translateClaudeHistoryEvent(line);
		assert(translated.length == 1, toJson(line));
		assert(translated[0].raw == line);
		auto diagnostic = jsonParse!AgentUnrecognizedEvent(translated[0].translated);
		assert(diagnostic.type == "agent/unrecognized" && diagnostic.reason.startsWith("history parse error: "));
	}
}

private mixin template ClaudeStdoutWriteClock()
{
	// When the CLI wrote the line to stdout. Only present without a timestamp.
	// Never use this clock to order messages.
	@JSONOptional string written_at;
}

/// Claude Code assistant-message fields that CyDo does not use yet.
/// Listed so they are not reported as unknown agent data.
// TODO: evaluate and either consume or deliberately drop each of these.
private mixin template ClaudeAssistantUnhandledFields()
{
	// Live stream only
	@JSONOptional JSONFragment tool_use_meta;
	@JSONOptional JSONFragment thinking_duration_ms; // on single-thinking-block frames
	@JSONOptional string thinking_display;           // the display mode the request asked for
	@JSONOptional string user_message_uuid;
	@JSONOptional string[] user_message_uuids;
	@JSONOptional string agent_id;
	@JSONOptional string subagent_type;
	@JSONOptional string task_description;
	@JSONOptional string request_id;
	@JSONOptional JSONFragment wire_tool_inputs;
	@JSONOptional JSONFragment wire_ingest_context;
	@JSONOptional JSONFragment historical;
	@JSONOptional JSONFragment refused_message_id;
	@JSONOptional JSONFragment resume_reason;
	@JSONOptional JSONFragment resumed_from_incomplete_thinking;
	@JSONOptional JSONFragment aborted;
	@JSONOptional JSONFragment narration_hint;
	@JSONOptional JSONFragment is_meta;
	@JSONOptional JSONFragment context_usage;
	@JSONOptional JSONFragment usage_report;
	@JSONOptional JSONFragment local_command_run;
	@JSONOptional JSONFragment local_command_outcome;
	@JSONOptional JSONFragment is_virtual;
	@JSONOptional JSONFragment batch_tool_uses;
	@JSONOptional JSONFragment api_error_status;
	@JSONOptional JSONFragment api_error;
	@JSONOptional JSONFragment api_error_params;
	@JSONOptional JSONFragment api_error_code;
	@JSONOptional JSONFragment api_error_origin;
	@JSONOptional JSONFragment api_error_type;
	@JSONOptional JSONFragment error_details;
	@JSONOptional JSONFragment advisor_model;
	@JSONOptional JSONFragment attribution_agent;
	@JSONOptional JSONFragment attribution_skill;
	@JSONOptional JSONFragment attribution_plugin;
	@JSONOptional JSONFragment attribution_mcp_server;
	@JSONOptional JSONFragment attribution_mcp_tool;
	// Session file only
	// Native subagent tool scope metadata inferred from captures. No describe string found.
	@JSONOptional JSONFragment toolLimits;
	// Apparent retention marker for a row in a cut or interrupted reply. No describe string found.
	@JSONOptional bool staysIfReplyIsCut;
	// Apparent connector scope marker. No describe string found.
	@JSONOptional bool heldToConnectors;
	@JSONOptional string requestedModel;
	@JSONOptional string madeBy;
	@JSONOptional string requestRef;
	@JSONOptional string promptCacheRequested;
	@JSONOptional JSONFragment apiBlockIndex;
	@JSONOptional string effort;
	@JSONOptional string perTurnEffort;
	@JSONOptional string advisorModel;
	@JSONOptional JSONFragment toolInputStreamMs;
	@JSONOptional string attributionAgent;
	@JSONOptional string attributionMcpServer;
	@JSONOptional string attributionMcpTool;
	@JSONOptional JSONFragment thinkingDisplay;
	@JSONOptional JSONFragment thinkingDurationMs;
	@JSONOptional JSONFragment wireToolInputs;
	@JSONOptional JSONFragment wireIngestContext;
	@JSONOptional bool dataFlowOn;
	@JSONOptional JSONFragment serverClassifierRequest;
	@JSONOptional string sessionKind;
	@JSONOptional JSONFragment apiErrorCode;
	@JSONOptional JSONFragment apiErrorStatus;
	@JSONOptional JSONFragment error;

	// Deliberately dropped: on a fallback model's response, the messages of
	// the refused one it replaces. The model_refusal_fallback notice, which
	// precedes it, lists the same messages (turn/retracted).
	@JSONOptional string[] supersedes;       // live stream
	@JSONOptional string[] supersedesUuids;  // session file
}

/// Known stdout user-message metadata that CyDo does not use.
private mixin template ClaudeUserUnhandledFields()
{
	@JSONOptional JSONFragment type;
	@JSONOptional JSONFragment priority;
	@JSONOptional JSONFragment requeue_if_interrupted_within_ms;
	@JSONOptional JSONFragment client_platform;
	@JSONOptional JSONFragment client_content_width;
	@JSONOptional JSONFragment keeps_request_id;
	@JSONOptional JSONFragment inbound_origin;
	@JSONOptional JSONFragment server_received_wall_ms;
	@JSONOptional JSONFragment historical;
	@JSONOptional JSONFragment shouldQuery;
	@JSONOptional JSONFragment timestamp;
	@JSONOptional JSONFragment seeded_summon;
	@JSONOptional JSONFragment client_composed;
	@JSONOptional JSONFragment text_not_typed;
	@JSONOptional JSONFragment initiator;
	// CyDo shows a transcript, so this content remains visible. The CLI flag
	// mostly accompanies compact summaries, which CyDo shows with a badge.
	@JSONOptional JSONFragment is_visible_in_transcript_only;
	@JSONOptional JSONFragment is_virtual;
	@JSONOptional JSONFragment summarize_metadata;
	@JSONOptional JSONFragment mcp_meta;
	@JSONOptional JSONFragment tool_result_meta;
	@JSONOptional JSONFragment source_tool_use_id;
	@JSONOptional JSONFragment source_tool_assistant_uuid;
	@JSONOptional JSONFragment image_paste_ids;
	@JSONOptional JSONFragment plan_content;
	@JSONOptional JSONFragment permission_mode;
	@JSONOptional JSONFragment interrupted_message_id;
	@JSONOptional JSONFragment refused_message_id;
	@JSONOptional JSONFragment plugin_prompt;
	@JSONOptional JSONFragment pasted_content;
	@JSONOptional JSONFragment inline_pastes;
	@JSONOptional JSONFragment ultrathink_typed;
	@JSONOptional JSONFragment session_id;
	@JSONOptional JSONFragment agent_id;
	@JSONOptional JSONFragment subagent_type;
	@JSONOptional JSONFragment task_description;
	// “In a cloud session, after a safety refusal that leaves the turn’s artifact saves for the host to undo”. CyDo runs the CLI locally.
	@JSONOptional JSONFragment artifact_undo;
	// “If a usage limit or a lack of usage credits refuses its turn before any reply, later turns read a short note in place of the prompt’s last content block.” The CLI owns this prompt handling.
	@JSONOptional JSONFragment drop_if_usage_limited;
	// “On a user-role message that holds what a local command printed, the command that printed it”. CyDo already projects the output.
	@JSONOptional JSONFragment local_command_run;
	// “On the echo that starts the turn of a / command that the session’s own scheduler ran”. The CLI owns the scheduler.
	@JSONOptional JSONFragment names_own_command;
	// “True on a message with shouldQuery false: a claude-code-server worker sends the text in its untrusted-document fences to Claude as a tool result.” CyDo runs the CLI locally.
	@JSONOptional JSONFragment as_tool_result;
	// Files a remote client attaches to an inbound prompt. CyDo never sends these.
	@JSONOptional JSONFragment file_attachments;
	// Remote MCP App widget state. The CLI uses it only on headless cloud workers.
	@JSONOptional JSONFragment tool_states;
}

/// Translate a Claude history assistant message to item/started+completed per block + turn/stop.
private TranslatedEvent[] translateAssistantHistory(string rawLine, size_t blockIndexBase = 0,
	string* displayError = null, bool subagentRoot = false)
{
	import cydo.protocol : ItemStartedEvent, ItemCompletedEvent, TurnStopEvent,
		UsageInfo, decomposeToolName;

	static struct ClaudeThinkingBlock
	{
		string type;
		@JSONOptional string thinking;
		@JSONOptional string text;
		@JSONOptional string id;
		@JSONOptional string name;
		@JSONOptional JSONFragment input;
		@JSONOptional string signature;
		JSONExtras _extras;
	}
	static struct ClaudeMessage
	{
		string id;
		ClaudeThinkingBlock[] content;
		@JSONOptional string model;
		@JSONOptional JSONFragment usage;
		@JSONOptional string stop_reason;
		@JSONOptional string stop_sequence;
		@JSONOptional JSONFragment stop_details;
		@JSONOptional string type;   // always "message", not forwarded
		@JSONOptional string role;   // always "assistant", not forwarded
		@JSONOptional JSONFragment context_management;
		// TODO: not used yet
		@JSONOptional JSONFragment diagnostics;
		@JSONOptional JSONFragment container;
		@JSONOptional JSONFragment input_transformations;
		JSONExtras _extras;
	}
	static struct ClaudeAssistant
	{
		@JSONOptional string parent_tool_use_id;
		@JSONOptional bool isSidechain;
		// “[T]his frame’s one content block named the session’s plan file when it was made.” Display-only, persisted in the session.
		@JSONOptional JSONFragment names_plan_file;
		// “It is the runner_exit of the error result posted with it”. CyDo runs the CLI locally.
		@JSONOptional JSONFragment runner_exit;
		// “True when this assistant message was truncated by an interrupt/abort or a broken stream”.
		@JSONOptional JSONFragment isAbortedMidStream;
		@JSONOptional bool isApiErrorMessage;
		@JSONOptional JSONFragment uuid;
		ClaudeMessage message;
		@JSONOptional string type;
		@JSONOptional string session_id;
		@JSONOptional string sessionId;
		@JSONOptional string agentId;
		@JSONOptional string parentUuid;
		@JSONOptional string requestId;
		@JSONOptional string cwd;
		@JSONOptional string gitBranch;
		@JSONName("version") @JSONOptional string version_;
		@JSONOptional string userType;
		@JSONOptional string timestamp;
		@JSONOptional string slug;
		@JSONOptional string permissionMode;
		@JSONOptional string entrypoint;
		@JSONOptional JSONFragment diagnostics;
		mixin ClaudeAssistantUnhandledFields;
		JSONExtras _extras;
	}

	ClaudeAssistant raw;
	try
		raw = jsonParse!ClaudeAssistant(rawLine);
	catch (Exception e)
	{
		if (displayError !is null)
			*displayError = e.msg;
		tracef("translateAssistantHistory: parse error: %s", e.msg);
		return [];
	}

	if (raw.isApiErrorMessage)
	{
		string errorText;
		foreach (ref b; raw.message.content)
		{
			auto text = b.type == "thinking" && b.thinking.length > 0 ? b.thinking : b.text;
			if (text.length > 0) errorText ~= text;
		}
		TaskDiagnosticEvent ev;
		ev.severity = TaskDiagnosticSeverity.error;
		ev.subject = "Agent error";
		ev.body = errorText;
		return [TranslatedEvent(toJson(ev), rawLine)];
	}

	TranslatedEvent[] events;

	foreach (idx, ref b; raw.message.content)
	{
		auto itemId = b.type == "tool_use" && b.id.length > 0
			? b.id : "cc-hist-" ~ to!string(blockIndexBase + idx);

		ItemStartedEvent startEv;
		startEv.item_id              = itemId;
		startEv.item_type            = b.type;
		startEv.parent_tool_use_id   = raw.parent_tool_use_id;
		startEv.is_sidechain         = raw.isSidechain && !subagentRoot;
		if (b.type == "tool_use")
		{
			decomposeToolName(b.name, startEv.name, startEv.tool_server, startEv.tool_source);
			startEv.input = b.input;
		}
		else
		{
			auto text = b.type == "thinking" && b.thinking.length > 0 ? b.thinking : b.text;
			startEv.text = text;
		}
		events ~= TranslatedEvent(toJson(startEv), rawLine);

		ItemCompletedEvent compEv;
		compEv.item_id = itemId;
		if (b.type == "tool_use")
			compEv.input = b.input;
		else
		{
			auto text = b.type == "thinking" && b.thinking.length > 0 ? b.thinking : b.text;
			compEv.text = text;
		}
		compEv.extras = extrasToFragment(b._extras);
		events ~= TranslatedEvent(toJson(compEv), rawLine);
	}

	// Extract usage.
	UsageInfo usage;
	if (raw.message.usage.json !is null && raw.message.usage.json.length > 0)
	{
		@JSONPartial static struct UP { @JSONOptional int input_tokens; @JSONOptional int output_tokens; }
		try
		{
			auto u = jsonParse!UP(raw.message.usage.json);
			usage.input_tokens  = u.input_tokens;
			usage.output_tokens = u.output_tokens;
		}
		catch (Exception) {}
	}

	TurnStopEvent tsev;
	tsev.model             = raw.message.model;
	tsev.usage             = usage;
	tsev.parent_tool_use_id = raw.parent_tool_use_id;
	tsev.is_sidechain      = raw.isSidechain && !subagentRoot;
	tsev.uuid              = raw.message.id;
	tsev.extras = extrasToFragment(collectAllExtras(raw));
	events ~= TranslatedEvent(toJson(tsev), rawLine);

	return events;
}

@("Claude replay rejects undecodable classification fields")
unittest
{
	import std.exception : collectException;

	enum x = `{"type":"assistant","uuid":"X1","parentUuid":"root","message":{"id":"X","content":[{"type":"text","text":"first"}]}}`;
	enum y = `{"type":"assistant","uuid":"Y1","parentUuid":"root","message":{"id":"Y","content":[{"type":"text","text":"sibling"}]}}`;
	enum returning = `{"type":"assistant","uuid":"X2","parentUuid":"X1","message":{"id":"X","content":[{"type":"text","text":"return"}]}}`;
	enum next = `{"type":"assistant","uuid":"X2","parentUuid":"A","message":{"id":"X","content":[{"type":"text","text":"return"}]}}`;

	void check(string[] rows, string field, int line)
	{
		auto replay = new ClaudeCodeAgent.ClaudeHistoryReplay(false);
		foreach (i, row; rows)
		{
			auto error = collectException!ClaudeHistoryError(replay.translateHistoryLine(row, cast(int) i + 1));
			if (error !is null)
			{
				assert(error.physicalLine == line && error.field == field, error.msg);
				return;
			}
		}
		assert(false, field ~ ": expected classification error");
	}

	foreach (index; ["null", "{}", `"0"`, "true", "2147483648"])
		check([x, y, returning[0 .. $ - 1] ~ `,"apiBlockIndex":` ~ index ~ "}"], "apiBlockIndex", 3);
	check([x, y,
		`{"type":"user","uuid":"A","parentUuid":"X1","apiBlockIndex":null,"message":{"content":"prompt"}}`,
		next], "apiBlockIndex", 3);
	check([x, y,
		`{"type":"assistant","uuid":"A","parentUuid":"X1","joinedApiReply":{},"message":{"id":"F","content":[{"type":"text","text":"foreign"}]}}`,
		next], "joinedApiReply", 3);
	foreach (test; [
		["isMeta", `{"type":"assistant","isMeta":"x","message":{"id":"F","content":[{"type":"text","text":"foreign"}]}}`],
		["parent_tool_use_id", `{"type":"assistant","parent_tool_use_id":5,"message":{"id":"F","content":[{"type":"text","text":"foreign"}]}}`],
		["message", `{"type":"assistant","message":"s"}`],
	])
		check([x, test[1]], test[0], 2);
}

@("Claude replay produces diagnostics for wrong-typed branch fields")
unittest
{
	import std.algorithm : canFind;

	auto agent = new ClaudeCodeAgent();
	foreach (row; [
		`{"type":"assistant","uuid":"malformed","parentUuid":[]}`,
		`{"type":"last-prompt","leafUuid":123,"rewound":false}`,
		`{"type":"last-prompt","leafUuid":"root","rewound":"true"}`,
		`{"type":"assistant","uuid":"malformed","parentUuid":"root","isSidechain":"true"}`,
	])
	{
		auto parsed = ClaudeCodeAgent.parseHistoryRow(row);
		assert(parsed.structuralError.length > 0, row);

		auto replay = agent.createHistoryReplay();
		auto events = replay.translateHistoryLine(row, 2);
		assert(events.length == 1, row);
		auto event = parseJSON(events[0].translated);
		assert(event["type"].str == "agent/unrecognized", row);
		assert(event["reason"].str.canFind(parsed.structuralError), row);
	}
}

@("Claude replay diagnoses a non-string timestamp")
unittest
{
	import std.algorithm : canFind;

	auto events = translateClaudeHistoryEvent(
		`{"type":"user","timestamp":42,"message":{"content":"prompt"}}`);
	assert(events.length == 1);
	auto event = parseJSON(events[0].translated);
	assert(event["type"].str == "agent/unrecognized");
	assert(event["reason"].str.canFind("timestamp must be a string"));
}

// stream-348.jsonl.gz, with the credential replaced by a sentinel.
version (unittest) private enum capturedClaudeRouteSession = "f0976789-22ea-458c-8bfb-b99321fd796c";
version (unittest) private enum capturedClaudeRoute = `{"type":"api-request-route","provider":"customEndpoint",`
	~ `"credential":"routing-credential-sentinel","sessionId":"` ~ capturedClaudeRouteSession ~ `"}`;

@("Claude API request routing metadata produces no history events")
unittest
{
	auto replay = (new ClaudeCodeAgent()).createHistoryReplay();
	assert(replay.translateHistoryLine(capturedClaudeRoute, 1).length == 0);
	assert(replay.finishHistoryReplay().length == 0);
}

@("Claude replay ignores unsupported user structures")
unittest
{
	import std.exception : collectException;

	foreach (fields; [
		`"message":{"content":[42]}`,
		`"message":{"content":[{"type":"image","source":[]}]}`,
		`"message":{"content":[{"type":"tool_result","tool_use_id":{}}]}`,
		`"message":{"content":"prompt"},"pending":[]`,
	])
	{
		auto row = `{"type":"user","uuid":"unsupported",` ~ fields ~ "}";
		auto replay = (new ClaudeCodeAgent).createHistoryReplay();
		auto events = replay.translateHistoryLine(row, 1);
		assert(events.length == 0, row);
	}
	auto replay = (new ClaudeCodeAgent).createHistoryReplay();
	auto error = collectException!ClaudeHistoryError(replay.translateHistoryLine(
		`{"type":"user","uuid":"unsupported","message":42}`, 1));
	assert(error !is null && error.field == "message" && error.physicalLine == 1);
}

@("Claude recognizes prompt boundaries when user rendering fails")
unittest
{
	auto agent = new ClaudeCodeAgent();
	enum assistant = `{"type":"assistant","message":{"id":"reply","content":[{"type":"text","text":"answer"}]}}`;
	foreach (fields; [
		`"message":{"content":[{"type":"image","source":[]}]}`,
		`"message":{"content":"prompt"},"pending":[]`,
	])
	{
		auto row = `{"type":"user","uuid":"prompt",` ~ fields ~ "}";
		auto replay = agent.createHistoryReplay();
		assert(replay.translateHistoryLine(assistant, 1).length == 2);
		auto events = replay.translateHistoryLine(row, 2);
		assert(events.length == 1 && events[0].raw == assistant);
		assert(parseJSON(events[0].translated)["type"].str == "turn/stop");
		assert(replay.finishHistoryReplay().length == 0);
		auto boundaries = agent.extractPersistedHistoryBoundaries(row ~ "\n");
		assert(boundaries.length == 1 && boundaries[0].anchor == "prompt");
		assert(boundaries[0].kind == PersistedHistoryBoundaryKind.user);
		assert(agent.isHistoryPrompt(row) && agent.isForkableLine(row));
		assert(agent.forkIdMatchesLine(row, 1, "prompt"));
		assert(agent.historyRecordIdMatchesLine(row, 1, "prompt"));
	}
}

@("Claude replay ignores non-string UUIDs on assistant and init rows")
unittest
{
	auto agent = new ClaudeCodeAgent();
	foreach (fixture; [
		[`"type":"assistant","message":{"id":"reply","content":[{"type":"text","text":"answer"}]}`,
			"item/started", "item/completed", "turn/stop"],
		[`"type":"system","subtype":"init","session_id":"session","model":"claude","cwd":"/project"`,
			"session/init"],
	])
	{
		auto baseline = agent.createHistoryReplay();
		auto expected = baseline.translateHistoryLine("{" ~ fixture[0] ~ "}", 1)
			~ baseline.finishHistoryReplay();
		assert(expected.length == fixture.length - 1);
		foreach (i, type; fixture[1 .. $])
			assert(parseJSON(expected[i].translated)["type"].str == type);
		foreach (uuid; ["{}", "42", "null"])
		{
			auto replay = agent.createHistoryReplay();
			auto row = "{" ~ fixture[0] ~ `,"uuid":` ~ uuid ~ "}";
			auto events = replay.translateHistoryLine(row, 1) ~ replay.finishHistoryReplay();
			assert(events.length == expected.length, row);
			foreach (i, event; events)
				assert(event.translated == expected[i].translated, row);
		}
	}
}

@("Claude numeric prompt UUIDs have no native identity")
unittest
{
	auto agent = new ClaudeCodeAgent();
	foreach (content; [`"hello"`, `[{"type":"text","text":"hello"}]`])
	{
		auto row = `{"type":"user","uuid":42,"message":{"content":` ~ content ~ "}}";
		auto boundaries = agent.extractPersistedHistoryBoundaries(row, 6);
		assert(boundaries.length == 1 && boundaries[0].kind == PersistedHistoryBoundaryKind.user);
		assert(boundaries[0].anchor == "line:7");
		assert(ClaudeCodeAgent.parseHistoryRow(row).uuid.length == 0);
		assert(agent.forkIdMatchesLine(row, 7, "line:7"));
		assert(agent.historyRecordIdMatchesLine(row, 7, "line:7"));
		assert(!agent.historyRecordIdMatchesLine(row, 7, "42"));

		auto replay = agent.createHistoryReplay();
		auto events = replay.translateHistoryLine(row, 7);
		assert(events.length == 1);
		auto event = jsonParse!ItemStartedEvent(events[0].translated);
		assert(event.item_type == "user_message" && event.uuid.length == 0);
		assert(event.content.length == 1 && event.content[0].text == "hello");
	}
}

/// Translate a Claude history user message to item/result + item/started events.
private TranslatedEvent[] normalizeUserHistory(string rawLine, const ref ClaudeCodeAgent.HistoryRow row,
	bool subagentRoot = false)
{
	import cydo.agent.drivers.claude_history_user : classifyClaudeScalarUser, ClaudeScalarUserKind;
	import cydo.protocol : ContentBlock, ItemStartedEvent, ItemResultEvent;

	if (!row.userDecoded)
	{ tracef("normalizeUserHistory: parse error: %s", row.displayDecodeError); return []; }

	// Claude hides string caveats but renders caveat blocks in an array.
	auto content = row.user.message.content.json;
	if (content.length && content[0] == '"')
	{
		auto text = row.items[0].text;
		auto kind = classifyClaudeScalarUser(text, row.user.isMeta, !row.originKind.isNull);
		if (kind == ClaudeScalarUserKind.localCommandRecord)
			return [];
		if (kind == ClaudeScalarUserKind.commandOutput)
		{
			if (auto output = synthesizeCommandOutput(text))
				return [TranslatedEvent(commandOutput(output, row.uuid), rawLine)];
			return [];
		}
	}

	TranslatedEvent[] events;

	// Collect user content blocks (text + image); emit tool_results separately.
	ContentBlock[] userBlocks;
	foreach (ref item; row.items)
	{
		if (item.type == "tool_result")
		{
			ItemResultEvent ev;
			ev.item_id  = item.tool_use_id;
			auto cj2 = item.content.json;
			if (cj2 is null || cj2.length == 0)
				ev.content = JSONFragment(`[{"type":"text","text":""}]`);
			else if (cj2[0] == '"')
				ev.content = JSONFragment(`[{"type":"text","text":` ~ cj2 ~ `}]`);
			else
				ev.content = item.content;
			ev.is_error = item.is_error;
			if (row.user.toolUseResult.json !is null && row.user.toolUseResult.json.length > 0)
				ev.tool_result = row.user.toolUseResult;
			else if (row.user.tool_use_result.json !is null && row.user.tool_use_result.json.length > 0)
				ev.tool_result = row.user.tool_use_result;
			events ~= TranslatedEvent(toJson(ev), rawLine);
		}
		else if (item.isUserBlock)
		{
			ContentBlock cb;
			cb.type = item.type;
			if (item.type == "text")
				cb.text = item.text;
			else
			{
				cb.data = item.source.data;
				cb.media_type = item.source.media_type;
			}
			userBlocks ~= cb;
		}
	}

	if (userBlocks.length > 0)
	{
		ItemStartedEvent ev;
		ev.item_id     = "cc-user-msg";
		ev.item_type   = "user_message";
		ev.content     = userBlocks;
		ev.is_replay   = row.user.isReplay;
		ev.is_synthetic = row.user.isSynthetic;
		ev.is_meta     = row.user.isMeta;
		ev.isCompactSummary = row.compactSummary.get(false);
		ev.is_steering        = row.user.isSteering;
		ev.pending            = row.user.pending;
		ev.uuid               = row.uuid;
		ev.parent_tool_use_id = row.user.parent_tool_use_id;
		ev.is_sidechain       = row.user.isSidechain && !subagentRoot;
		ev.native_origin = ClaudeHistoryUser.nativeOrigin(row.originKind);
		ev.local_command_recovery = ClaudeHistoryUser.localCommandKind(ev.content, !row.originKind.isNull,
			ev.is_synthetic || ev.is_meta || ev.isCompactSummary);
		events ~= TranslatedEvent(toJson(ev), rawLine);
	}

	return events;
}

@("Claude 2.1.348 stdout metadata leaves translated events unchanged")
unittest
{
	void check(string prefix, string metadata, string eventType)
	{
		auto baseline = translateClaudeEventInner(prefix ~ "}", "claude");
		auto translated = translateClaudeEventInner(prefix ~ metadata ~ "}", "claude");
		auto event = parseJSON(translated);
		assert(event["type"].str == eventType, translated);
		assert("extras" !in event.object, translated);
		assert(translated == baseline, translated);
	}

	// Minimized init and result frames from permission-348.jsonl.gz.
	check(`{"type":"system","subtype":"init","session_id":"757f3e66-dae4-4d08-ad7f-ec8abb3fe965",`
		~ `"cwd":"/tmp/cydo-task-67259/tmprejtrgz3","model":"claude-sonnet-5-5","claude_code_version":"2.1.348"`,
		`,"sandbox_enabled":false,"written_at":"2026-12-16T07:19:16.056Z"`, "session/init");
	check(`{"type":"result","subtype":"success","is_error":false,"duration_ms":75,`
		~ `"usage":{"input_tokens":20,"output_tokens":25}`,
		`,"tool_calls":{"refused":{"read_only":0,"sent":0,"may_change":1},`
		~ `"not_refused":{"read_only":0,"sent":0,"may_change":0}},"written_at":"2026-12-16T07:19:16.119Z"`,
		"turn/result");

	// Minimized frames from mock-timestamp-frames.jsonl.gz.
	check(`{"type":"system","subtype":"status","status":"compacting"`,
		`,"written_at":"2026-12-16T07:15:52.375Z"`, "session/status");
	check(`{"type":"system","subtype":"task_started","task_id":"bdytpszov","run_id":"0mxpt0pgl-1e6006a6",`
		~ `"is_backgrounded":true,"task_type":"local_bash"`,
		`,"shell_pid":343,"written_at":"2026-12-16T07:23:43.461Z"`, "task/started");
	check(`{"type":"system","subtype":"task_updated","task_id":"ad8224ebf9afc3b9d",`
		~ `"run_id":"0mxpssb25-94130edf","patch":{"status":"completed","end_time":1797405431619}`,
		`,"written_at":"2026-12-16T07:17:11.620Z"`, "task/updated");
	check(`{"type":"system","subtype":"task_notification","task_id":"ad8224ebf9afc3b9d","status":"completed",`
		~ `"usage":{"total_tokens":15,"tool_uses":1,"duration_ms":72}`,
		`,"report_message_uuids":["6313980d-a9ae-47d2-b500-f3d6b21ce5d9"],"written_at":"2026-12-16T07:17:11.620Z"`,
		"task/notification");
	check(`{"type":"system","subtype":"task_notification","task_id":"bp6ny2gt6","status":"stopped"`,
		`,"duration_ms":2040,"written_at":"2026-12-16T07:22:59.853Z"`, "task/notification");
}

/// Translate a Claude stream-json event to the agent-agnostic protocol.
/// Returns TranslatedEvent.init for events that should be consumed (not forwarded).
private TranslatedEvent translateClaudeEvent(string rawLine, string agentName)
{
	auto translated = translateClaudeEventInner(rawLine, agentName);
	if (translated is null)
		return TranslatedEvent.init;
	return TranslatedEvent(translated, rawLine);
}

private string translateClaudeEventInner(string rawLine, string agentName)
{
	@JSONPartial
	static struct TypeProbe
	{
		string type;
		string subtype;
	}

	TypeProbe probe;
	try
		probe = jsonParse!TypeProbe(rawLine);
	catch (Exception e)
	{
		tracef("translateEvent: type probe parse error: %s", e.msg);
		import cydo.protocol : makeUnrecognizedEvent;
		return makeUnrecognizedEvent("JSON parse error: " ~ e.msg);
	}

	return translateClaudeEventInner(rawLine, agentName, probe.type, probe.subtype);
}

// Entire live kinds dropped without dedicated handling on any path.
package(cydo) enum claudeDroppedLiveTypes = [
	"active_goal",
	"auth_status",
	"autocompact_state",
	"conversation_reset",
	"keep_alive",
	"prompt_suggestion",
	"tool_progress",
	"tool_use_summary",
];

// System subtypes dropped without dedicated live or history handling.
package(cydo) enum claudeDroppedSystemSubtypes = [
	"agents_killed",
	"api_error",
	"away_summary",
	"bridge_state",
	"bridge_status",
	"cloud_session_delta",
	"cloud_session_status",
	"code_change_published",
	"commands_changed",
	"control_request_progress",
	"dev_intent",
	"feedback_draft_queued",
	"file_attachments_missing",
	"file_snapshot",
	"files_persisted",
	"hook_progress",
	"hook_started",
	"inherited_asks_settled",
	"instruction_size_warning",
	"late_allow_not_run",
	"memory_recall",
	"memory_saved",
	"mirror_error",
	"notification",
	"peer_message_hold",
	"per_turn_effort_changed",
	"permission_check_status",
	"permission_retry",
	"plugin_install",
	"post_turn_summary",
	"rewind_stand_in",
	"scheduled_task_fire",
	"session_metadata",
	"session_state_changed",
	"session_title_changed",
	"session_writes_lost",
	"shell_cwd",
	"task_list_statuses",
	"task_progress",
	"task_summary",
	"thinking",
	"thinking_tokens",
	"tool_host_result",
	"turn_duration",
	"turn_handoff_available",
	"turn_preempted",
	"ui_focus",
	"ui_invalidate",
	"ui_log",
	"ui_notify",
	"ui_notify_cancel",
	"ui_panes",
	"ui_placed",
	"ui_scroll",
	"ui_status",
	"ui_toast",
	"upgrade_relay_marker",
	"vcs_state_changed",
	"voice_call_talk",
	"worker_shutting_down",
	"alive_before_init",
	"checkpoint_done",
	"init_milestone",
	"placed",
	"start_folder",
	"turn_began_before_init",
	"turn_starting",
];

// Journal kinds dropped by projection with no dedicated consumer; generic retention still applies.
package(cydo) enum claudeDroppedHistoryTypes = [
	"agent-color",
	"agent-name",
	"agent-setting",
	"api-request",
	"api-request-blob",
	"api-request-resumed",
	"api-request-route",
	"api-request-shape",
	"artifact-autoreact-ledger",
	"artifact-comment-monitor",
	"atis-latch",
	"attribution-snapshot",
	"bridge-session",
	"content-replacement",
	"continued-in",
	"curious-sprout",
	"data-flow-incomplete",
	"data-flow-records",
	"derived-from",
	"dev-mods",
	"ended-by-model",
	"file-history-delta",
	"file-history-snapshot",
	"fork-context-ref",
	"frame-link",
	"history-suppression",
	"host-row",
	"hybrid-organization",
	"isolation-latch",
	"memory-mode",
	"mode",
	"observer-ref",
	"permission-mode",
	"pr-link",
	"progress",
	"relocated",
	"repl-mode",
	"resume-head-vouch",
	"session-owner",
	"tag",
	"tools-used",
	"worktree-state",
];

private string translateClaudeEventInner(string rawLine, string agentName, string type, string subtype)
{
	import std.algorithm.searching : canFind;
	import cydo.agent.queue_operation : isQueueOperationType;

	if (claudeDroppedLiveTypes.canFind(type) || claudeDroppedHistoryTypes.canFind(type))
		return null;
	if (isQueueOperationType(type))
		return null; // Queue reconstruction owns these events.

	switch (type)
	{
		case "system":
			return translateSystemEvent(rawLine, subtype, agentName);
		case "attachment":
			return translateHookAttachment(rawLine);
		case "result":
			return normalizeTurnResult(rawLine);
		case "summary":
			return translateSummary(rawLine);
		case "cost-state": // session file only: no result rows there
			return translateCostState(rawLine);
		case "rate_limit_event":
			return translateRateLimitEvent(rawLine);
		case "control_response":
			return translateControlResponse(rawLine);
		case "stderr":
			return translateStderr(rawLine);
		case "exit":
			return translateExit(rawLine);
		// These have dedicated consumers outside this display projection.
		case "transcript_mirror":
		case "agent_metadata":
		case "last-prompt":
		case "ai-title":
		case "custom-title":
			return null;
		default:
			import cydo.protocol : makeUnrecognizedEvent;
			return makeUnrecognizedEvent("unknown event type: " ~ type);
	}
}

unittest
{
	enum heartbeat = `{"type":"tool_progress","tool_use_id":"toolu_mock_00002-heartbeat-0",`
		~ `"tool_name":"mcp__cydo__Ask","parent_tool_use_id":"toolu_mock_00002",`
		~ `"elapsed_time_seconds":30,"heartbeat":true,"session_id":"s","uuid":"u"}`;
	assert(translateClaudeEvent(heartbeat, "claude") == TranslatedEvent.init);
}

private string translateStopHookSummary(string rawLine)
{
	try
	{
		auto summary = jsonParse!StopHookSummary(rawLine);
		// The frontend iterates hookInfos and interpolates each entry's fields.
		auto infos = summary.hookInfos.json;
		enforce(infos.length > 0);
		if (infos[0] == '"')
			return toJson(summary);
		enforce(infos[0] == '[', "Expected iterable stop hook info");

		HookInfo[] hooks;
		foreach (hook; jsonParse!(JSONFragment[])(infos))
		{
			enforce(hook.json[0] != 'n', "Null stop hook info");
			hooks ~= hook.json[0] == '{' ? jsonParse!HookInfo(hook.json) : HookInfo.init;
		}
		summary.hookInfos = JSONFragment(toJson(hooks));
		return toJson(summary);
	}
	catch (Exception e)
		return makeUnrecognizedEvent("stop_hook_summary parse error: " ~ e.msg);
}

/// Translate system events by mapping subtype to the agnostic type string.
private string translateSystemEvent(string rawLine, string subtype, string agentName)
{
	import std.algorithm.searching : canFind;

	if (claudeDroppedSystemSubtypes.canFind(subtype))
		return null;
	switch (subtype)
	{
		case "init":
			return translateSessionInit(rawLine, agentName);
		case "status":
			return translateSystemStatus(rawLine)[0];
		case "compact_boundary":
			return translateCompactBoundary(rawLine);
		case "task_started":
			return normalizeTaskStarted(rawLine);
		case "task_notification":
			return normalizeTaskNotification(rawLine);
		case "api_retry":
			return translateApiRetry(rawLine);
		case "model_fallback":
			return translateModelSwitch(rawLine, "Model switched");
		case "model_refusal_fallback":
			return translateRefusalFallback(rawLine);
		case "model_refusal_no_fallback":
			return translateModelSwitch(rawLine, "Model refused");
		case "model_consent_fallback":
			return translateModelSwitch(rawLine, "Model switched");
		case "permission_denied":
			return translatePermissionDenied(rawLine);
		case "task_updated":
			return normalizeTaskUpdated(rawLine);
		// Consumed by the live session (ClaudeCodeSession.backgroundWork).
		case "background_tasks_changed":
			return null;
		case "stop_hook_summary":
			return translateStopHookSummary(rawLine);
		case "informational":
			// Some notices are also written to the session transcript.
			return translateInformational(rawLine);
		case "local_command_output":
			return commandOutput(parseJSON(rawLine)["content"].str);
		case "local_command":
			return translateLocalCommand(rawLine);
		case "hook_response":
			return translateHookResponse(rawLine);

		default:
			import cydo.protocol : makeUnrecognizedEvent;
			return makeUnrecognizedEvent("unknown system subtype: " ~ subtype);
	}
}

private string translateInformational(string rawLine)
{
	import cydo.protocol : AgentNoticeEvent, TaskDiagnosticSeverity;

	auto raw = parseJSON(rawLine);
	auto level = raw["level"].str;
	auto content = raw["content"].str;
	AgentNoticeEvent event;
	auto uuid = "uuid" in raw.object;
	if (uuid !is null && uuid.type == JSONType.string)
		event.uuid = uuid.str;
	switch (level)
	{
		case "warning":
		case "suggestion":
			event.severity = TaskDiagnosticSeverity.warning;
			break;
		case "notice":
		case "info":
			event.severity = TaskDiagnosticSeverity.info;
			break;
		default:
			throw new Exception("Unknown Claude informational level: " ~ level);
	}
	event.subject = level == "suggestion" ? "Agent suggestion" : "Agent notice";
	event.body = content;
	return toJson(event);
}

package(cydo) string translateLocalCommand(string rawLine)
{
	auto raw = parseJSON(rawLine);
	auto text = synthesizeCommandOutput(raw["content"].str);
	if (!text.length)
		return null;
	auto uuid = "uuid" in raw.object;
	return commandOutput(text, uuid !is null && uuid.type == JSONType.string ? uuid.str : null);
}

private string synthesizeCommandOutput(string text)
{
	import std.regex : ctRegex, matchAll, replaceAll;
	import std.string : indexOf;
	import std.array : appender;

	enum opening = ctRegex!`<local-command-(stdout|stderr)>`;
	if (text.matchAll(opening).empty)
		return null;

	// The CLI strips terminal controls before unwrapping the first stdout and
	// stderr frames. Decode only the three entities its wire format escapes.
	enum ansi = ctRegex!(
		r"(?:\x1b\[|\u009b)[^@-~\x1b\x18\x1a\u009c]*(?:[@-~\x18\x1a\u009c]|$)?"
		~ r"|(?:\x1b\]|\u009d)[^\x07\x1b\x18\x1a\u009c]*(?:\x1b\\|[\x07\x18\x1a\u009c])?"
		~ r"|(?:\x1b[PX^_]|[\u0090\u0098\u009e\u009f])[^\x1b\x18\x1a\u009c]*(?:\x1b\\|[\x18\x1a\u009c])?"
		~ r"|\x1b[ -/][^\x1b]?|\x1b[0-~\x18\x1a\u009c]?");
	enum entities = ctRegex!`&(amp|lt|gt);`;
	text = text.replaceAll(ansi, "");

	auto output = appender!string;
	auto remaining = text;
	auto unprinted = text;
	bool[2] seen;
	bool[2] unclosed;
	size_t frames;
	while (frames < seen.length)
	{
		auto open = remaining.matchAll(opening).front;
		if (open.empty)
			break;
		remaining = open.post;
		auto stream = open[1];
		auto index = stream == "stdout" ? 0 : 1;
		if (unclosed[index])
			continue;
		auto close = "</local-command-" ~ stream ~ ">";
		auto end = remaining.indexOf(close);
		if (end < 0)
		{
			unclosed[index] = true;
			continue;
		}
		auto beforeOpen = unprinted.length - remaining.length - open.hit.length;
		output.put(unprinted[0 .. beforeOpen]);
		if (!seen[index])
		{
			frames++;
			auto body = remaining[0 .. end].replaceAll!(
				m => m[1] == "amp" ? "&" : m[1] == "lt" ? "<" : ">")(entities);
			output.put(body);
		}
		seen[index] = true;
		remaining = remaining[end + close.length .. $];
		unprinted = remaining;
	}
	output.put(unprinted);

	return trimEcmaScript(output.data);
}

private string commandOutput(string text, string uuid = null)
{
	CommandOutputEvent event;
	event.uuid = uuid;
	event.text = text;
	return toJson(event);
}

private string makeHookNotice(string name, string hookEvent, bool cancelled, Nullable!int exitCode,
	string stdout, string stderr, string output)
{
	import cydo.protocol : AgentNoticeEvent, TaskDiagnosticSeverity;

	AgentNoticeEvent event;
	event.severity = cancelled ? TaskDiagnosticSeverity.warning : TaskDiagnosticSeverity.error;
	event.subject = (name.length ? name : hookEvent) ~ (cancelled ? " cancelled" : " failed");
	if (!exitCode.isNull)
		event.subject ~= format(" (exit code %d)", exitCode.get);
	event.stdout = stdout;
	event.stderr = stderr;
	event.output = output;
	event.collapsible = true;
	return toJson(event);
}

private string translateHookResponse(string rawLine)
{
	auto raw = parseJSON(rawLine);
	auto outcome = raw["outcome"].str;
	auto name = raw["hook_name"].str;
	auto hookEvent = raw["hook_event"].str;
	auto stdout = raw["stdout"].str;
	auto stderr = raw["stderr"].str;
	auto output = raw["output"].str;
	Nullable!int exitCode;
	if (auto code = "exit_code" in raw.object)
		exitCode = code.integer.to!int;

	switch (outcome)
	{
		case "success":
			return null;
		case "error":
		case "cancelled":
			return makeHookNotice(name, hookEvent, outcome == "cancelled", exitCode, stdout, stderr, output);
		default:
			throw new Exception("Unknown Claude hook outcome: " ~ outcome);
	}
}

// Claude adds status text to persisted stderr and omits the live combined
// output. Cancelled attachments carry neither streams nor an exit code.
private string translateHookAttachment(string rawLine)
{
	auto raw = parseJSON(rawLine)["attachment"];
	auto kind = raw["type"].str;
	switch (kind)
	{
		case "hook_non_blocking_error":
		case "hook_blocking_error":
		case "hook_error_during_execution":
		case "hook_cancelled":
			break;
		default:
			return null;
	}

	auto name = raw["hookName"].str;
	auto hookEvent = raw["hookEvent"].str;
	switch (kind)
	{
		case "hook_non_blocking_error":
			return makeHookNotice(name, hookEvent, false,
				Nullable!int(raw["exitCode"].integer.to!int), raw["stdout"].str, raw["stderr"].str, null);
		case "hook_blocking_error":
			return makeHookNotice(name, hookEvent, false,
				Nullable!int.init, null, null, raw["blockingError"]["blockingError"].str);
		case "hook_error_during_execution":
			return makeHookNotice(name, hookEvent, false,
				Nullable!int.init, null, null, raw["content"].str);
		case "hook_cancelled":
			return makeHookNotice(name, hookEvent, true, Nullable!int.init, null, null, null);
		default:
			assert(0);
	}
}

// Claude Code 2.1.330 capture from task 57743, mcp.stdout.
version (unittest) private enum invalidMcpConfigInit = `{"type":"system","subtype":"init","cwd":"/tmp/cydo-task-57743/claude-spike-iiewqmqb","se`
	~ `ssion_id":"ebe4dd83-14e2-45fa-90f5-ec117881c7cd","tools":["Task","AskUserQuestion","Bash`
	~ `","CronCreate","CronDelete","CronList","Edit","EnterPlanMode","EnterWorktree","ExitPlanM`
	~ `ode","ExitWorktree","ListAgents","Monitor","NotebookEdit","Read","ReportFindings","Sched`
	~ `uleWakeup","SendMessage","Skill","TaskStop","ToolSearch","WebFetch","WebSearch","Workflo`
	~ `w","Write"],"mcp_servers":[{"name":"valid","status":"connected","source":"dynamic"}],"mo`
	~ `del":"claude-opus-5-5","permissionMode":"default","slash_commands":["deep-research","dat`
	~ `aviz","update-config","verify","debug","code-review","simplify","batch","fewer-permissio`
	~ `n-prompts","doctor","loop","claude-api","workflow-authoring","run","run-skill-generator"`
	~ `,"plugin-authoring","agents","auto-mode-setup","autocompact","clear","color","compact","`
	~ `config","output-style","context","effort","fast","focus","heapdump","init","mcp","model"`
	~ `,"__remote-workflow","workflow-launch-exec","reload-plugins","reload-skills","rename","s`
	~ `ecurity-review","usage","insights","recap","goal","list-agents","team-onboarding"],"term`
	~ `inal_slash_commands":["doctor","color","focus","reload-plugins"],"apiKeySource":"ANTHROP`
	~ `IC_API_KEY","claude_code_version":"2.1.330","output_style":"default","agents":["claude",`
	~ `"Explore","general-purpose","Plan","statusline-setup"],"skills":["deep-research","datavi`
	~ `z","update-config","verify","debug","code-review","simplify","batch","fewer-permission-p`
	~ `rompts","doctor","loop","claude-api","workflow-authoring","run","run-skill-generator","p`
	~ `lugin-authoring"],"plugins":[{"name":"cc-plugin-agents-md","path":"builtin","source":"cc`
	~ `-plugin-agents-md@builtin"},{"name":"cc-plugin-privacy","path":"builtin","source":"cc-pl`
	~ `ugin-privacy@builtin"},{"name":"cc-plugin-plugin-authoring","path":"builtin","source":"c`
	~ `c-plugin-plugin-authoring@builtin"}],"capabilities":["interrupt_receipt_v1","interrupt_c`
	~ `ancel_queued_v1","interrupt_send_now_v1","interrupt_requeue_taken_v1","msg_lifecycle_v1"`
	~ `,"request_marker_lists_v1","ask_user_question_unanswered_v1","lifecycle_wakeup_source_v1`
	~ `","sdk_mcp_tools_list_changed","sdk_mcp_manifests","mcp_read_resource_v1","mcp_tool_ui_m`
	~ `eta_v1","ui_surface_v1","mcp_call_result_not_for_model_v1","mcp_call_check_permissions_v`
	~ `1","voice_call_talk_line_v1","withdrawn_files_note_v2","withdrawn_tools_v1","ui_pane_wid`
	~ `get_v1","reload_plugins_refuse_if_busy_v1","get_usage_detached_v1","silent_resend_files_`
	~ `v1"],"mcp_server_errors":[{"name":"invalid","type":"url_missing_type","message":"Skipped`
	~ ` — MCP server \"invalid\" has a \"url\" but no \"type\"; add \"type\": \"http\" (or \"ss`
	~ `e\" / \"ws\") to this entry"}],"analytics_disabled":true,"product_feedback_disabled":tru`
	~ `e,"served_by_anthropic":false,"uuid":"17fe450b-faea-4b2a-92e1-b4ba41a4652d","memory_path`
	~ `s":{"auto":"/tmp/cydo-task-57743/claude-spike-iiewqmqb/.claude/projects/-tmp-cydo-task-5`
	~ `7743-claude-spike-iiewqmqb/memory/"},"original_cwd":"/tmp/cydo-task-57743/claude-spike-i`
	~ `iewqmqb","additional_directories":[],"messaging_socket_path":"/tmp/cc-socks/219.sock","f`
	~ `ast_mode_state":"off","fast_mode_disabled_reason":"sdk_opt_in_required","per_turn_effort`
	~ `_active":true,"ultrathink_available":false,"ultrathink_typed_raises":false,"view_mode":"`
	~ `default"}`;

@("Claude reports invalid MCP config entries from captured system/init")
unittest
{
	import std.algorithm.searching : canFind;

	auto failure = claudeMcpStartupFailure(jsonParse!InitProbe(invalidMcpConfigInit));
	assert(failure.canFind("invalid (url_missing_type)"));
}

@("Claude detects a failed CyDo MCP connection in system/init")
unittest
{
	auto servers = jsonParse!(ClaudeMcpServer[])(`[
		{"name":"cydo","status":"pending","source":"dynamic"},
		{"name":"cydo","status":"connected","source":"dynamic"},
		{"name":"other","status":"failed","source":"dynamic"},
		{"name":"cydo","status":"failed","source":"dynamic"}
	]`);
	assert(!claudeMcpStartupFailure(InitProbe(mcp_servers: servers[0 .. 1])));
	assert(!claudeMcpStartupFailure(InitProbe(mcp_servers: servers[1 .. 2])));
	assert(!claudeMcpStartupFailure(InitProbe(mcp_servers: servers[2 .. 3])));
	assert(claudeMcpStartupFailure(InitProbe(mcp_servers: servers[2 .. $])));
}

@("Claude ends a processing turn with ordered background-task controls before EOF")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;

	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cl");
	auto root = scratch.path;

	foreach (mode; [EndMode.finishTurn, EndMode.cancelTurn])
	{
		auto transcript = buildPath(root, "stdin.jsonl");
		auto session = new ClaudeCodeSession("claude",
			wrapperPrefix: ["sh", "-c", `cat > "$1"; exit 42`, "record-stdin", transcript]);
		auto guard = HangGuard("Claude exit after ordered background-task controls and EOF", { session.process.kill(); });
		scope (exit) guard.cancel();
		int[] exits;
		string[] endings;
		session.onExit = (int status) {
			guard.cancel();
			exits ~= status;
		};
		session.onEnding = (EndingCause cause, string reason) {
			assert(cause == EndingCause.requested && session.inputClosed && exits.length == 0);
			endings ~= reason;
			session.onEnding = (EndingCause lateCause, string lateReason) { endings ~= lateReason; };
		};
		session.sendMessage([ContentBlock("text", "start turn")]).ignoreResult();
		session.translateLiveLine(`{"type":"system","subtype":"background_tasks_changed","tasks":[`
			~ `{"task_id":"a","description":"first"},{"task_id":"b","description":"second"}]}`);

		session.end(mode);
		session.end(EndMode.cancelTurn);
		assert(endings.length == 1);
		socketManager.loop();
		guard.assertNotFired();
		assert(exits == [42] && endings.length == 1);

		auto sent = readText(transcript).splitLines();
		ClaudeControlRequest.Req[] expected;
		if (mode == EndMode.cancelTurn)
			expected ~= ClaudeControlRequest.Req("interrupt", null);
		expected ~= [ClaudeControlRequest.Req("stop_task", "a"),
			ClaudeControlRequest.Req("stop_task", "b")];
		assert(sent.length == 2 + expected.length);
		foreach (i, line; sent[2 .. $])
		{
			auto request = jsonParse!ClaudeControlRequest(line);
			assert(request.type == "control_request" && request.request_id.length > 0);
			assert(request.request == expected[i]);
		}
	}
}

@("Claude terminates without cancellation controls even after End")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.process : execute;
	import std.path : buildPath;
	import cydo.agent.process : SignalLogger;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	auto scratch = TestDir("claude-terminate");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto executable = buildPath(scratch.path, "claude-terminate");
	write(executable, format(q"SH
#!/bin/sh
trap 'exit 42' TERM
IFS= read -r line && printf '%%s\n' "$line" > %1$s
echo ready >&2
while IFS= read -r line; do printf '%%s\n' "$line" >> %1$s; done
while :; do :; done
SH", "'" ~ transcript ~ "'"));
	assert(execute(["chmod", "+x", executable]).status == 0);

	foreach (alreadyEnding; [false, true])
	{
		auto session = new ClaudeCodeSession(executable, wrapperPrefix: []);
		auto guard = HangGuard("Claude exit after termination", { session.process.kill(); });
		scope (exit) guard.cancel();
		int[] exits;
		session.onExit = (int status) {
			guard.cancel();
			exits ~= status;
		};
		session.onStderr = (string line) {
			assert(line == "ready");
			if (alreadyEnding)
				session.end(EndMode.finishTurn);
			else
				session.translateLiveLine(`{"type":"system","subtype":"background_tasks_changed","tasks":[`
					~ `{"task_id":"a","description":"task"}]}`);
			session.end(EndMode.terminate);
			session.end(EndMode.terminate);
			session.end(EndMode.cancelTurn);
		};
		session.sendMessage([ContentBlock("text", "start turn")]).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();
		assert(exits == [42] && signalLog.signals.length == 1);
		signalLog.signals = null;
		assert(signalLog.outbound.length > 0);
		foreach (message; signalLog.outbound)
		{
			auto wire = parseJSON(message);
			if (wire["type"].str == "control_request")
			{
				auto subtype = wire["request"]["subtype"].str;
				assert(subtype != "interrupt" && subtype != "stop_task",
					"Claude termination sent " ~ subtype);
			}
		}
		signalLog.outbound = null;
	}
}

@("Claude reports MCP startup failure and cancels by control request and EOF")
unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.foundation.testing : HangGuard;

	import std.file : exists, mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cl");
	auto root = scratch.path;
	void checkStartupFailure(string init, string failure, bool afterEOF)
	{
		auto transcript = buildPath(root, afterEOF ? "after-eof.jsonl" : "writable.jsonl");
		auto termMarker = transcript ~ ".term";
		auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c", q"SH
trap 'touch "$2"; exit 42' TERM
IFS= read -r initialize || exit 1
IFS= read -r user || exit 2
printf '%s\n' "$4"
if test "$3" = after-eof; then cat > "$1"; fi
printf '%s\n' \
  '{"type":"control_request","request_id":"late-permission","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"late-tool","input":{}}}' \
  '{"type":"control_request","request_id":"late-hook","request":{"subtype":"hook_callback","callback_id":"cydo-permission-policy"}}' \
  '{"type":"control_request","request_id":"late-question","request":{"subtype":"elicitation","mcp_server_name":"fx","message":"m","mode":"form"}}'
if test "$3" = writable; then
	IFS= read -r denial || exit 3
	IFS= read -r hook || exit 4
	IFS= read -r question || exit 5
	printf '%s\n' "$denial" "$hook" "$question" > "$1"
fi
echo requests-handled
if test "$3" = writable; then cat >> "$1"; fi
SH", "startup-failure", transcript, termMarker, afterEOF ? "after-eof" : "writable", init]);

		auto readLine = session.process.onStdoutLine;
		bool handledRequests;
		session.process.onStdoutLine = (string line) {
			if (line != "requests-handled")
			{
				readLine(line);
				return;
			}
			handledRequests = true;
			assert(session.inputClosed == afterEOF);
			if (!afterEOF)
				session.end(EndMode.cancelTurn);
		};

		auto guard = HangGuard("Claude exit after MCP startup failure and cancellation", { session.process.kill(); });
		scope (exit) guard.cancel();
		int[] exits;
		string[] endings;
		string[] nativeSessions;
		int startupFailures;
		int prompts;
		string[] withdrawn;
		session.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) {
			++prompts;
			return resolve("{}");
		};
		session.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
		session.onOutput = (TranslatedEvent event) {
			@JSONPartial struct EventType { string type; }
			if (jsonParse!EventType(event.translated).type == "item/permission")
				assert(false, "the late permission request created an interactive item");
		};
		session.onDialogRequested = (AgentDialog dialog) {
			assert(false, "the late elicitation created a dialog");
		};
		session.onExit = (int status) {
				guard.cancel();
			exits ~= status;
		};
		session.onNativeSessionStarted = (string id) { nativeSessions ~= id; };
		session.onEnding = (EndingCause cause, string reason) {
			if (guard.fired())
				return;
			assert(cause == EndingCause.startupFailed && !session.inputClosed);
			endings ~= reason;
			++startupFailures;
			assert(session.startupFailure == failure);
			if (afterEOF)
				onNextTick(socketManager, { session.end(EndMode.cancelTurn); });
		};
		session.sendMessage([ContentBlock("text", "start turn")]).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();

		assert(startupFailures == 1 && nativeSessions.length == 0);
		assert(endings == [failure] && session.inputClosed);
		assert(exits == [0] && !exists(termMarker));
		auto sent = readText(transcript).splitLines();
		assert(prompts == 0 && withdrawn.length == 0);
		assert(handledRequests);
		assert(sent.length == (afterEOF ? 1 : 4));
		if (!afterEOF)
		{
			auto denial = jsonParse!ClaudeControlResponse(sent[0]);
			assert(denial.response.request_id == "late-permission" && denial.response.subtype == "success");
			import cydo.protocol : PermissionDeny;
			assert(jsonParse!PermissionDeny(denial.response.response.json)
				== PermissionDeny("deny", "Claude session is ending"));
			auto hook = jsonParse!ClaudeControlResponse(sent[1]);
			assert(hook.response.request_id == "late-hook" && hook.response.subtype == "error");
			assert(hook.response.error == "Claude session is ending");
			assert(sent[2] == elicitationAnswer("late-question", "cancel"));
		}
		auto request = jsonParse!ClaudeControlRequest(sent[$ - 1]);
		assert(request.type == "control_request" && request.request_id.length > 0);
		assert(request.request == ClaudeControlRequest.Req("interrupt", null));
	}

	enum failedConnectionInit = `{"type":"system","subtype":"init","session_id":"claude-native-id",`
		~ `"mcp_servers":[{"name":"cydo","status":"failed","source":"dynamic"}]}`;
	enum invalidConfigFailure = "Claude skipped invalid CyDo MCP config entries: invalid (url_missing_type): "
		~ `Skipped — MCP server "invalid" has a "url" but no "type"; add "type": "http" (or "sse" / "ws") to this entry`;
	foreach (afterEOF; [false, true])
	{
		checkStartupFailure(failedConnectionInit, "Claude reported that the CyDo MCP server failed to connect.", afterEOF);
		checkStartupFailure(invalidMcpConfigInit, invalidConfigFailure, afterEOF);
	}
}

// Claude Code 2.1.330 capture from task 57743, global-config-on.stdout.
version (unittest) private enum invalidConfigStartupResult = `{"type":"result","subtype":"error_during_execution","duration_ms":0,"duration_api_ms":0,`
	~ `"is_error":true,"num_turns":0,"stop_reason":null,"session_id":"48004e41-75b9-4793-982d-a`
	~ `d41d49ed3e2","total_cost_usd":0,"usage":{"output_tokens_details":{"thinking_tokens":0},"`
	~ `input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_toke`
	~ `ns":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":`
	~ `"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0`
	~ `},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":null},"modelUs`
	~ `age":{},"permission_denials":[],"uuid":"8ea3d080-f925-48cf-838f-cdf15b7f9ad9","errors":[`
	~ `"Configuration error in /tmp/cydo-task-57743/claude-spike-s50byfjd/.claude/.claude.json:`
	~ ` JSON Parse error: Expected '}'\nNo backup of this file was found.\nFix the JSON in /tmp`
	~ `/cydo-task-57743/claude-spike-s50byfjd/.claude/.claude.json, or move the file aside to s`
	~ `tart with default settings."],"startup_failure_reason":"config_file_invalid","invalid_co`
	~ `nfig_file":{"path":"/tmp/cydo-task-57743/claude-spike-s50byfjd/.claude/.claude.json","is`
	~ `_global":true,"backup_searched":true},"result_index":0}`;

// Claude Code 2.1.330 capture from task 57743, proxy-on.stdout.
version (unittest) private enum invalidProxyStartupResult = `{"type":"result","subtype":"error_during_execution","duration_ms":0,"duration_api_ms":0,`
	~ `"is_error":true,"num_turns":0,"stop_reason":null,"session_id":"b23675a7-db56-4bab-adb0-1`
	~ `1f1e3aaf0d6","total_cost_usd":0,"usage":{"output_tokens_details":{"thinking_tokens":0},"`
	~ `input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_toke`
	~ `ns":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":`
	~ `"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0`
	~ `},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":null},"modelUs`
	~ `age":{},"permission_denials":[],"uuid":"364193ec-5364-4d79-8e6b-a715c221401e","errors":[`
	~ `"Invalid proxy URL in HTTPS_PROXY: \"bogus\" cannot be parsed as a URL.\nProxy settings `
	~ `must be a complete URL including the scheme, e.g. \"http://proxy.example.com:8080\".\nFi`
	~ `x or unset HTTPS_PROXY and restart Claude Code."],"startup_failure_reason":"proxy_invali`
	~ `d","result_index":0}`;

@("Claude normalizes startup refusals from captured results")
unittest
{
	import std.algorithm.searching : canFind;

	auto config = normalizeTurnResult(invalidConfigStartupResult);
	auto proxy = normalizeTurnResult(invalidProxyStartupResult);
	auto configResult = parseJSON(config);
	auto proxyResult = parseJSON(proxy);
	assert(configResult["type"].str == "turn/result" && configResult["is_error"].boolean);
	assert(configResult["startup_failure_reason"].str == "config_file_invalid");
	auto file = configResult["invalid_config_file"];
	assert(file["path"].str == "/tmp/cydo-task-57743/claude-spike-s50byfjd/.claude/.claude.json");
	assert(file["is_global"].boolean && file["backup_searched"].boolean);
	assert(("backup_path" in file) is null);
	assert(proxyResult["type"].str == "turn/result" && proxyResult["is_error"].boolean);
	assert(proxyResult["startup_failure_reason"].str == "proxy_invalid");
	assert(("invalid_config_file" in proxyResult) is null);
	assert(!config.canFind(`"extras"`) && !proxy.canFind(`"extras"`));
}

@("Claude retains a pre-init refusal without emitting a live turn result")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.algorithm.searching : canFind;

	auto session = new ClaudeCodeSession("claude", wrapperPrefix:
		["sh", "-c", `printf '%s\n' "$1"; exit 1`, "startup-refusal", invalidConfigStartupResult]);
	auto guard = HangGuard("Claude startup refusal and natural exit", { session.process.kill(); });
	scope (exit) guard.cancel();
	int[] exits;
	EndingCause[] endings;
	string[] reasons;
	string failureAtEnding, rawAtEnding;
	size_t endingsAtExit;
	string[] nativeSessions;
	string[] output;
	session.onEnding = (EndingCause cause, string reason) {
		endings ~= cause;
		reasons ~= reason;
		failureAtEnding = session.startupFailure;
		rawAtEnding = session.startupFailureReport.raw;
	};
	session.onExit = (int status) {
		guard.cancel();
		endingsAtExit = endings.length;
		exits ~= status;
	};
	session.onNativeSessionStarted = (string id) { nativeSessions ~= id; };
	session.onOutput = (TranslatedEvent event) {
		output ~= translatedEventHead(event.translated).type;
	};
	socketManager.loop();
	guard.assertNotFired();

	assert(exits == [1]);
	assert(endingsAtExit == 1 && endings == [EndingCause.startupFailed]);
	assert(reasons == [failureAtEnding]);
	assert(rawAtEnding == invalidConfigStartupResult);
	assert(nativeSessions.length == 0);
	assert(!output.canFind("turn/result"));
	assert(session.startupFailure.canFind("config_file_invalid"));
	assert(session.startupFailure.canFind("JSON Parse error: Expected '}'"));
	assert(session.startupFailure.canFind("No backup of this file was found."));
	auto report = session.startupFailureReport;
	assert(report.translated == normalizeTurnResult(invalidConfigStartupResult));
	assert(parseJSON(report.translated)["startup_failure_reason"].str == "config_file_invalid");
	assert(report.ts.stdTime > 0);
}

@("Claude retains a resume refusal without a startup failure code")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.algorithm.searching : canFind;

	enum id = "48004e41-75b9-4793-982d-ad41d49ed3e2";
	enum failure = "No conversation found with session ID: " ~ id;
	enum result = `{"type":"result","subtype":"error_during_execution","is_error":true,`
		~ `"session_id":"` ~ id ~ `","errors":["` ~ failure ~ `"]}`;
	auto session = new ClaudeCodeSession("claude", resumeSessionId: id, wrapperPrefix:
		["sh", "-c", `printf '%s\n' "$1"; exit 1`, "resume-refusal", result]);
	auto guard = HangGuard("Claude resume refusal and natural exit", { session.process.kill(); });
	scope (exit) guard.cancel();
	EndingCause[] endings;
	session.onEnding = (EndingCause cause, string reason) {
		endings ~= cause;
		assert(reason.canFind(failure));
	};
	session.onExit = (int status) { guard.cancel(); };
	socketManager.loop();
	guard.assertNotFired();

	assert(endings == [EndingCause.startupFailed]);
	assert(session.startupFailure == "Claude refused to resume: " ~ failure);
	assert(session.startupFailureReport.raw == result);
	assert(session.startupFailureReport.translated.canFind(failure));
}

version (unittest) package(cydo) ClaudeCodeSession claudeStartupRefusalAfterReapForTest(string release)
{
	// Hold stdout open and release the refusal only after the direct child reaps.
	auto script = `(while ! test -f "$2"; do sleep 0.01; done; printf '%s\n' "$1") & exit 1`;
	return new ClaudeCodeSession("claude", wrapperPrefix:
		["sh", "-c", script, "startup-refusal", invalidConfigStartupResult, release]);
}

@("Claude classifies a pre-init refusal delivered after reap")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.format : format;
	import std.path : buildPath;
	import std.algorithm.searching : canFind;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	auto session = claudeStartupRefusalAfterReapForTest(release);
	auto guard = HangGuard("Claude startup refusal after reap", { write(release, ""); });
	session.onReaped = () { write(release, ""); };
	scope (exit) guard.cancel();
	int[] exits;
	EndingCause[] endings;
	string[] reasons;
	string failureAtEnding, rawAtEnding;
	size_t endingsAtExit;
	string[] nativeSessions;
	string[] output;
	session.onEnding = (EndingCause cause, string reason) {
		endings ~= cause;
		reasons ~= reason;
		failureAtEnding = session.startupFailure;
		rawAtEnding = session.startupFailureReport.raw;
	};
	session.onExit = (int status) {
		guard.cancel();
		endingsAtExit = endings.length;
		exits ~= status;
	};
	session.onNativeSessionStarted = (string id) { nativeSessions ~= id; };
	session.onOutput = (TranslatedEvent event) {
		output ~= translatedEventHead(event.translated).type;
	};
	socketManager.loop();
	guard.assertNotFired();

	assert(exits == [1]);
	assert(endingsAtExit == 1 && endings == [EndingCause.startupFailed],
		format("Expected one startupFailed ending by exit, got %s at exit, causes %s, reasons %s",
			endingsAtExit, endings, reasons));
	assert(reasons == [failureAtEnding]);
	assert(rawAtEnding == invalidConfigStartupResult);
	assert(nativeSessions.length == 0);
	assert(!output.canFind("turn/result"));
	assert(session.startupFailure.canFind("config_file_invalid"));
	assert(session.startupFailure.canFind("JSON Parse error: Expected '}'"));
	assert(session.startupFailure.canFind("No backup of this file was found."));
	auto report = session.startupFailureReport;
	assert(report.translated == normalizeTurnResult(invalidConfigStartupResult));
	assert(parseJSON(report.translated)["startup_failure_reason"].str == "config_file_invalid");
	assert(report.ts.stdTime > 0);
}

@("Claude reports starting until initialize succeeds, then ready")
unittest
{
	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null"]);
	scope (exit) killAndAwaitExit(session);
	InputState[] changes;
	session.onPublishedStateChanged = { changes ~= session.inputState; };

	assert(session.inputState == InputState.starting);
	answerUsageTestRequest(session, claudeTestInitialize);
	assert(session.inputState == InputState.ready);
	assert(changes == [InputState.ready]);
}

@("an initialize failure ends the session as startupFailed and never reports ready")
unittest
{
	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null"]);
	scope (exit) killAndAwaitExit(session);
	InputState[] changes;
	EndingCause[] endings;
	string[] reasons;
	session.onPublishedStateChanged = { changes ~= session.inputState; };
	session.onEnding = (EndingCause cause, string reason) {
		endings ~= cause;
		reasons ~= reason;
	};

	assert(session.inputState == InputState.starting);
	answerUsageTestRequest(session, `"subtype":"error","error":"hook refused"`);
	enum failure = "Claude did not register the permission policy hook: "
		~ "Claude refused the control request: hook refused";
	assert(endings == [EndingCause.startupFailed]);
	assert(reasons == [failure] && session.startupFailure == failure);
	assert(session.inputState == InputState.starting && changes.length == 0);
}

@("Claude suppresses native session init after a live initialize refusal")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("claude-initialize-refusal");
	auto release = buildPath(scratch.path, "release");
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c", q"SH
		IFS= read -r initialize || exit 1
		id=${initialize#*'"request_id":"'}
		id=${id%%'"'*}
		printf '%s\n%s\n' \
			'{"type":"control_response","response":{"request_id":"'"$id"'","subtype":"error","error":"hook refused"}}' \
			'{"type":"system","subtype":"init","session_id":"fixture","claude_code_version":"fixture"}'
		while ! test -f "$1"; do sleep 0.01; done
		exit 23
SH", "initialize-refusal", release]);
	auto guard = HangGuard("Claude exit after initialize refusal", { session.process.kill(); });
	scope (exit) guard.cancel();

	EndingCause[] endings;
	int[] exits;
	size_t nativeSessions;
	session.onEnding = (EndingCause cause, string reason) {
		endings ~= cause;
		write(release, "");
	};
	session.onNativeSessionStarted = (string) { ++nativeSessions; };
	session.onExit = (int status) { exits ~= status; guard.cancel(); };

	socketManager.loop();
	guard.assertNotFired();
	assert(endings == [EndingCause.startupFailed] && exits == [23]);
	assert(session.startupFailure == "Claude did not register the permission policy hook: "
		~ "Claude refused the control request: hook refused");
	assert(nativeSessions == 0);
}

@("Claude preserves stderr when the worker exits without acknowledging initialize")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;

	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		"IFS= read -r initialize || exit 1; echo 'worker startup stderr' >&2; exit 23"]);
	auto guard = HangGuard("Claude exit during initialize", { session.process.kill(); });
	scope (exit) guard.cancel();
	EndingCause[] endings;
	string[] stderr;
	int[] exits;
	session.onStderr = (string line) { stderr ~= line; };
	session.onEnding = (EndingCause cause, string) { endings ~= cause; };
	session.onExit = (int status) { exits ~= status; guard.cancel(); };

	socketManager.loop();
	guard.assertNotFired();
	assert(session.startupFailure.length == 0);
	assert(stderr == ["worker startup stderr"]);
	assert(endings == [EndingCause.exited] || endings == [EndingCause.lost]);
	assert(exits == [23]);
	assert(session.inputState == InputState.starting);
}

@("Claude publishes a refusal before the child exits")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.algorithm.searching : canFind;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		`printf '%s\n' "$1"; while ! test -f "$2"; do :; done; exit 1`,
		"refusal-first", invalidConfigStartupResult, release]);
	auto guard = HangGuard("Claude refusal before reap", { write(release, ""); });
	scope (exit) guard.cancel();
	EndingCause[] endings;
	string[] reasons, nativeSessions, output;
	int[] exits;
	bool reaped;
	InputState[] inputChanges;
	auto lastInputState = session.inputState;
	session.onPublishedStateChanged = {
		const state = session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		inputChanges ~= state;
		assert(!reaped && !session.inputClosed);
	};
	session.onReaped = { reaped = true; };
	session.onEnding = (EndingCause cause, string reason) {
		assert(!reaped || guard.fired());
		assert(!session.inputClosed && session.inputState == InputState.starting);
		endings ~= cause;
		reasons ~= reason;
		write(release, "");
	};
	session.onNativeSessionStarted = (string id) { nativeSessions ~= id; };
	session.onOutput = (TranslatedEvent event) { output ~= translatedEventHead(event.translated).type; };
	session.onExit = (int status) { exits ~= status; guard.cancel(); };
	socketManager.loop();

	guard.assertNotFired();
	assert(endings == [EndingCause.startupFailed] && reasons == [session.startupFailure]);
	assert(inputChanges.length == 0);
	assert(exits == [1] && nativeSessions.length == 0 && !output.canFind("turn/result"));
}

@("Claude publishes input closure before the child exits after End")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		`cat >/dev/null; while ! test -f "$1"; do sleep 0.01; done`, "end-input", release]);
	auto guard = HangGuard("Claude exit after input readiness changed", { session.process.kill(); });
	scope (exit) guard.cancel();
	InputState[] changes;
	bool exited;
	auto lastInputState = session.inputState;
	session.onPublishedStateChanged = {
		const state = session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		changes ~= state;
		assert(session.alive && !exited);
	};
	session.onExit = (int status) { exited = true; guard.cancel(); };
	assert(session.inputState == InputState.starting);
	answerUsageTestRequest(session, claudeTestInitialize);
	assert(session.inputState == InputState.ready);
	session.end(EndMode.finishTurn);
	assert(changes == [InputState.ready, InputState.busy] && session.alive && !exited);
	write(release, "");
	socketManager.loop();
	guard.assertNotFired();
	assert(exited && changes == [InputState.ready, InputState.busy]);
}

@("Claude holds stdin loss until a pending refusal is parsed")
unittest
{
	import core.time : Duration;
	import ae.sys.timing : setTimeout;
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		`exec 0<&-; echo 'stdin closed' >&2; while ! test -f "$2"; do :; done; printf '%s\n' "$1"; exit 1`,
		"stdin-loss", invalidConfigStartupResult, release]);
	auto guard = HangGuard("Claude stdin loss and refusal", { write(release, ""); });
	scope (exit) guard.cancel();
	EndingCause[] endings;
	string[] reasons;
	int[] exits;
	bool closedBeforeRefusal, rejected;
	session.onEnding = (EndingCause cause, string reason) { endings ~= cause; reasons ~= reason; };
	session.onExit = (int status) { exits ~= status; guard.cancel(); };
	void releaseAfterInputCloses()
	{
		if (guard.fired())
			return;
		if (!session.inputClosed)
		{
			setTimeout(&releaseAfterInputCloses, Duration.zero);
			return;
		}
		closedBeforeRefusal = endings.length == 0;
		session.sendMessage([ContentBlock("text", "too late")]).then(
			(AgentSubmissionReceipt) {}, (Exception) { rejected = true; }).ignoreResult();
		write(release, "");
	}
	session.onStderr = (string line) {
		assert(line == "stdin closed");
		session.sendMessage([ContentBlock("text", "trigger writer failure")]).ignoreResult();
		setTimeout(&releaseAfterInputCloses, Duration.zero);
	};
	socketManager.loop();

	guard.assertNotFired();
	assert(closedBeforeRefusal && rejected);
	assert(endings == [EndingCause.startupFailed] && reasons == [session.startupFailure]);
	assert(exits == [1]);
}

@("Claude publishes reap immediately after successful init")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	enum id = "e826ed20-9b1e-4b7c-87c9-6931fe24f1eb";
	enum init = `{"type":"system","subtype":"init","session_id":"` ~ id
		~ `","model":"fixture","cwd":"/","claude_code_version":"fixture"}`;
	auto handshake = new FixtureExitHandshake("established Claude reap and stdout drain", { write(release, ""); });
	scope (exit) handshake.dispose();
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		`printf '%s\n' "$1"; IFS= read -r init; IFS= read -r user; (while ! test -f "$2"; do :; done; echo drained >&2; printf x > "$3") & exit 23`,
		"established", init, release, handshake.ackPath]);
	EndingCause[] endings;
	int[] exits;
	InputState[] inputChanges;
	auto lastInputState = session.inputState;
	session.onPublishedStateChanged = {
		const state = session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		inputChanges ~= state;
		assert(session.alive && exits.length == 0);
	};
	session.onNativeSessionStarted = (string nativeId) {
		assert(nativeId == id);
		answerUsageTestRequest(session, claudeTestInitialize);
		assert(session.inputState == InputState.ready);
		session.sendMessage([ContentBlock("text", "allow fixture to exit")]).ignoreResult();
	};
	string[] stderr;
	session.onStderr = (string line) { stderr ~= line; };
	session.onEnding = (EndingCause cause, string reason) {
		assert(stderr.length == 0);
		endings ~= cause;
		write(release, "");
	};
	session.onExit = (int status) { exits ~= status; handshake.observedExit(); };
	socketManager.loop();

	handshake.assertComplete();
	assert(endings == [EndingCause.exited] && exits == [23]);
	assert(inputChanges == [InputState.ready, InputState.busy]);
	assert(stderr == ["drained"]);
}

@("Claude explicit end supersedes a pending reap fallback")
unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto release = buildPath(scratch.path, "release");
	auto session = new ClaudeCodeSession("claude", wrapperPrefix: ["sh", "-c",
		`(while ! test -f "$2"; do :; done; printf '%s\n' "$1") & exit 1`,
		"explicit-end", invalidConfigStartupResult, release]);
	auto guard = HangGuard("Claude explicit end and pending refusal", { write(release, ""); });
	scope (exit) guard.cancel();
	EndingCause[] endings;
	int[] exits;
	bool heldAtEnd;
	session.onReaped = {
		onNextTick(socketManager, {
			heldAtEnd = endings.length == 0;
			session.end(EndMode.cancelTurn);
			write(release, "");
		});
	};
	session.onEnding = (EndingCause cause, string reason) { endings ~= cause; };
	session.onExit = (int status) { exits ~= status; guard.cancel(); };
	socketManager.loop();

	guard.assertNotFired();
	assert(heldAtEnd && endings == [EndingCause.requested] && exits == [1]);
	assert(session.startupFailureReport.raw == invalidConfigStartupResult);
}

@("Claude keeps the first EOF or reap cause through exit")
unittest
{
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import core.sys.posix.unistd : close;
	import posix = core.sys.posix.unistd;
	import std.exception : errnoEnforce;
	import std.string : toStringz;
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cl");
	foreach (reapFirst; [false, true])
	{
		auto root = scratch.sub(reapFirst ? "reap-first" : "eof-first");
		auto transcript = buildPath(root, "input");
		auto releaseMarker = buildPath(root, "release");
		auto releasePipe = buildPath(root, "release-fifo");
		errnoEnforce(mkfifo(releasePipe.toStringz, S_IRUSR | S_IWUSR) == 0);
		auto releaseFd = open(releasePipe.toStringz, O_RDWR | O_CLOEXEC);
		errnoEnforce(releaseFd >= 0);
		scope (exit) if (releaseFd >= 0) close(releaseFd);
		auto script = reapFirst
			? `IFS= read -r init; IFS= read -r context; IFS= read -r user; printf '%s\n' "$init" "$context" "$user" > "$1"; exec 3< "$2" 4> "$3"; (IFS= read -r release <&3 && test "$release" = x && printf x >&4) & exit 23`
			: `IFS= read -r init; IFS= read -r context; IFS= read -r user; exec 1>&-; while ! test -f "$4"; do sleep 0.05; done; printf x > "$3" && exit 23`;
		ClaudeCodeSession session;
		auto handshake = new FixtureExitHandshake("Claude exit after the first EOF or reap notification", {
			close(releaseFd);
			releaseFd = -1;
			session.process.kill();
		});
		scope (exit) handshake.dispose();
		session = new ClaudeCodeSession("claude",
			wrapperPrefix: ["sh", "-c", script, "ending-order", transcript, releasePipe,
				handshake.ackPath, releaseMarker]);
		EndingCause[] endings;
		int[] exits;
		size_t endingsAtExit;
		if (reapFirst)
			session.onReaped = {
				if (handshake.fired())
					return;
				assert(endings.length == 0);
				errnoEnforce(posix.write(releaseFd, "x\n".ptr, 2) == 2);
			};
		session.onEnding = (EndingCause cause, string reason) {
			if (handshake.fired())
				return;
			assert(session.alive && session.inputClosed);
			assert(cause == (reapFirst ? EndingCause.exited : EndingCause.lost));
			assert(reason == (reapFirst ? "Claude exited" : "lost contact with Claude"));
			endings ~= cause;
			session.onEnding = (EndingCause, string) { assert(false, "duplicate ending"); };
			session.end(EndMode.cancelTurn);
			if (reapFirst)
			{
				assert(!session.canKill);
				auto effective = session.kill();
				assert(!effective);
			}
			if (!reapFirst)
			{
				import std.file : write;
				write(releaseMarker, "");
			}
		};
		session.onExit = (int status) {
			endingsAtExit = endings.length;
			exits ~= status;
			handshake.observedExit();
		};
		answerUsageTestRequest(session, claudeTestInitialize);
		session.sendMessage([ContentBlock("text", "start")]).ignoreResult();
		socketManager.loop();
		handshake.assertComplete();
		assert(endingsAtExit == 1 && exits == [23]);
		if (reapFirst)
			assert(readText(transcript).splitLines().length == 3);
	}
}

private struct McpServerError
{
	string name;
	string type;
	string message;
}

private string encodeFileUrlPath(string path)
{
	import std.array : appender;
	import std.ascii : isAlphaNum;
	import std.format : formattedWrite;

	auto result = appender!string;
	foreach (char c; path)
	{
		if (c.isAlphaNum || c == '-' || c == '.' || c == '_' || c == '~' || c == '/')
			result.put(c);
		else
			result.formattedWrite("%%%02X", cast(uint) c);
	}
	return result.data;
}

private struct PluginDiagnostic
{
	string plugin;
	string type;
	string message;
	@JSONOptional string path;
}

private enum claudeReservedMcpServerName = "cydo";

@JSONPartial private struct ClaudeMcpServer
{
	string name;
	string status;
	@JSONOptional string source;
	@JSONOptional @JSONName("scope") string scope_;
	@JSONOptional string error;
}

private McpServerStatus normalizeClaudeMcpServer(ClaudeMcpServer server)
{
	McpServerState state;
	switch (server.status)
	{
		case "connected": state = McpServerState.connected; break;
		case "pending": state = McpServerState.pending; break;
		case "failed": state = McpServerState.failed; break;
		case "needs-auth": state = McpServerState.needs_auth; break;
		case "disabled": state = McpServerState.disabled; break;
		default: state = McpServerState.unknown; break;
	}
	return McpServerStatus(name: server.name, state: state, native_status: server.status,
		error: server.error, reserved: server.name == claudeReservedMcpServerName,
		scope_: server.source.length ? server.source : server.scope_);
}

private McpStatusReply parseClaudeMcpStatus(OwnedJSONFragment response)
{
	import std.algorithm.iteration : map;
	import std.array : array;
	@JSONPartial static struct Reply { ClaudeMcpServer[] mcpServers; }
	auto rows = jsonParse!Reply(response.json).mcpServers;
	return McpStatusReply(rows.map!normalizeClaudeMcpServer.array, response);
}

@JSONPartial private struct InitProbe
{
	@JSONOptional string model;
	@JSONOptional string session_id;
	@JSONOptional string cwd;
	@JSONOptional string claude_code_version;
	@JSONOptional string[] capabilities;
	@JSONOptional ClaudeMcpServer[] mcp_servers;
	@JSONOptional McpServerError[] mcp_server_errors;
	@JSONOptional PluginDiagnostic[] plugin_errors, plugin_warnings;
}

private string claudeMcpStartupFailure(InitProbe init)
{
	import std.algorithm.iteration : map;
	import std.array : join;

	if (init.mcp_server_errors.length)
		return "Claude skipped invalid CyDo MCP config entries: "
			~ init.mcp_server_errors.map!(error => error.name ~ " (" ~ error.type ~ "): " ~ error.message).join("; ");

	foreach (server; init.mcp_servers)
		if (server.name == claudeReservedMcpServerName && server.status == "failed")
			return "Claude reported that the CyDo MCP server failed to connect.";
	return null;
}

package(cydo) struct ClaudeInit
{
	string session_id;
	string model;
	string cwd;
	@JSONOptional string[] tools;
	@JSONOptional string claude_code_version;
	@JSONOptional string permissionMode;
	@JSONOptional string apiKeySource;
	@JSONOptional string fast_mode_state;
	@JSONOptional string[] skills;
	@JSONOptional ClaudeMcpServer[] mcp_servers;
	@JSONOptional JSONFragment[] agents;
	@JSONOptional JSONFragment[] plugins;
	@JSONOptional string agent;
	// Shown as agent/notice rows by the live session.
	@JSONOptional JSONFragment plugin_errors, plugin_warnings;
	// Consumed by the live init probe as a startup failure.
	@JSONOptional JSONFragment mcp_server_errors;
	// Known CLI init metadata that CyDo does not use.
	@JSONOptional string[] slash_commands;
	@JSONOptional string[] terminal_slash_commands;
	@JSONOptional string[] additional_directories;
	@JSONOptional string[] capabilities;
	@JSONOptional string[] user_message_uuids;
	@JSONOptional string fast_mode_disabled_reason;
	@JSONOptional string output_style;
	@JSONOptional string messaging_socket_path;
	@JSONOptional string original_cwd;
	@JSONOptional string view_mode;
	static struct MemoryPaths
	{
		@JSONName("auto") @JSONOptional string autoPath;
		JSONExtras _extras;
	}
	@JSONOptional MemoryPaths memory_paths;
	@JSONOptional bool analytics_disabled;
	@JSONOptional bool product_feedback_disabled;
	@JSONOptional bool served_by_anthropic;
	@JSONOptional bool per_turn_effort_active;
	@JSONOptional bool ultrathink_available;
	@JSONOptional bool ultrathink_typed_raises;
	// Known CLI metadata that CyDo does not use.
	@JSONOptional JSONFragment startup_timing;
	@JSONOptional JSONFragment betas;
	@JSONOptional JSONFragment scratchpad_path;
	@JSONOptional JSONFragment synced_skills_path;
	@JSONOptional JSONFragment worker_epoch;
	@JSONOptional JSONFragment powershell_path;
	@JSONOptional JSONFragment flag_restate_noop;
	// Configured terminal footer pill, which CyDo does not render.
	@JSONOptional JSONFragment footer_indicator;
	// Remote Control bridge init only; absent from plain stream-json (verified on 2.1.330).
	@JSONOptional JSONFragment effort;
	// Only sent for sessions started by Claude Desktop.
	@JSONOptional JSONFragment host_dropped_env;
	// Only sent by Cowork cloud workers.
	@JSONOptional JSONFragment client_thinking;
	// Only sent for cloud-hosted sessions.
	@JSONOptional JSONFragment cloud_session;
	// TODO: Claude Code JSONL metadata fields — not forwarded to the agnostic protocol
	@JSONOptional string type;
	@JSONOptional string subtype;
	@JSONOptional JSONFragment uuid;
	@JSONOptional string sessionId;
	@JSONOptional string agentId;
	@JSONOptional string parentUuid;
	@JSONOptional string requestId;
	@JSONOptional string gitBranch;
	@JSONName("version") @JSONOptional string version_;
	@JSONOptional string userType;
	@JSONOptional string timestamp;
	@JSONOptional string slug;
	@JSONOptional string entrypoint;
	@JSONOptional JSONFragment diagnostics;
	// Whether Claude uses its command sandbox, or "unknown" if it could not tell.
	@JSONOptional JSONFragment sandbox_enabled;
	// Why the CLI would not start in auto mode.
	@JSONOptional JSONFragment auto_mode_off_by;
	// The Desktop Code tab opted into Code Mode for this turn.
	@JSONOptional JSONFragment code_mode;
	// Effort level locked by managed settings, before model limits.
	@JSONOptional JSONFragment locked_effort_level;
	// Commands from loaded mods, inferred from the name. No describe string found.
	@JSONOptional JSONFragment mod_commands;
	// Commands that Claude may start through the Skill tool.
	@JSONOptional JSONFragment model_invocable_skills;
	// The worker's session model, which may differ from the turn's model.
	@JSONOptional JSONFragment session_model;
	// Identifies the roster of surfaces a Remote Control client joins.
	@JSONOptional JSONFragment ui_roster_id;
	// "Only in a session that Claude Desktop's Code tab itself started:
	// the MCP servers in user, project or local config that the app's own
	// `deniedMcpServers` refuses by name". CyDo starts the CLI directly
	// and passes its server through --mcp-config. Attribution is based on
	// wording and table adjacency.
	@JSONOptional JSONFragment mcp_servers_denied_by_name;
	// "Only in a session that Claude Desktop's Code tab itself started:
	// the MCP servers in user, project or local config that would load but
	// for managed settings' `strictPluginOnlyCustomization` on MCP. Such a session
	// starts each `.mcp.json` server that is not rejected, so a `project` name is
	// a repository's text; neither a name's length nor the list's is bounded.
	// Of a name in two scopes, only the entry that would win counts. None that
	// is switched off, that policy refuses, or that has the name of a
	// `managedMcpServers` entry. A server that the host itself handed in can run
	// under a listed name. Read and omitted as `mcp_servers_denied_by_name` is."
	// CyDo starts the CLI directly and passes its server through --mcp-config.
	// Attribution is based on wording and table adjacency.
	@JSONOptional JSONFragment mcp_servers_left_out_by_lock;
	// "Only in a new session in the cloud or of `claude remote-control`:
	// how the SessionStart hooks of the repository's own settings failed".
	// CyDo starts local CLI sessions. Attribution is based on wording and
	// table adjacency.
	@JSONOptional JSONFragment start_hook_failures;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Normalize a Claude session/init event to the agnostic SessionInitEvent format.
/// Renames fields and drops Claude-specific fields.
private string translateSessionInit(string rawLine, string agentName)
{
	ClaudeInit raw;
	try
		raw = jsonParse!ClaudeInit(rawLine);
	catch (Exception e)
	{ tracef("translateSystemInit: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("session/init parse error: " ~ e.msg); }

	SessionInitEvent ev;
	ev.session_id    = raw.session_id;
	ev.model         = raw.model;
	ev.cwd           = raw.cwd;
	ev.tools         = raw.tools;
	ev.agent_version = raw.claude_code_version;
	ev.permission_mode = raw.permissionMode;
	ev.agent         = raw.agent.length > 0 ? raw.agent : "claude";
	ev.agent_name    = agentName;
	ev.api_key_source  = raw.apiKeySource;
	ev.fast_mode_state = raw.fast_mode_state;
	ev.skills        = raw.skills;
	import std.algorithm.iteration : map;
	import std.array : array;
	ev.mcp_servers   = raw.mcp_servers.map!normalizeClaudeMcpServer.array;
	ev.agents        = raw.agents;
	ev.plugins       = raw.plugins;
	ev.extras = extrasToFragment(collectAllExtras(raw));
	return toJson(ev);
}

@("Claude emits plugin diagnostics when their arrays change")
unittest
{
	import std.algorithm.searching : canFind;
	import std.array : replace;

	// Claude Code 2.1.330, task 57743 plugins.stdout lines 1, 19, and 25.
	// The init lines differ only in their event UUID.
	enum initPrefix = `{"type":"system","subtype":"init","cwd":"/tmp/cydo-task-57743/claude-spike-n97a792z","se`
		~ `ssion_id":"28bfab1e-7cc5-4529-8ac8-b4d4a3f910a2","tools":["Task","AskUserQuestion","Bash`
		~ `","CronCreate","CronDelete","CronList","Edit","EnterPlanMode","EnterWorktree","ExitPlanM`
		~ `ode","ExitWorktree","ListAgents","Monitor","NotebookEdit","Read","ReportFindings","Sched`
		~ `uleWakeup","SendMessage","Skill","TaskStop","ToolSearch","WebFetch","WebSearch","Workflo`
		~ `w","Write"],"mcp_servers":[],"model":"claude-opus-5-5","permissionMode":"default","slash`
		~ `_commands":["deep-research","spike-warning:hello","dataviz","update-config","verify","de`
		~ `bug","code-review","simplify","batch","fewer-permission-prompts","doctor","loop","claude`
		~ `-api","workflow-authoring","run","run-skill-generator","plugin-authoring","agents","auto`
		~ `-mode-setup","autocompact","clear","color","compact","config","output-style","context","`
		~ `effort","fast","focus","heapdump","init","mcp","model","__remote-workflow","workflow-lau`
		~ `nch-exec","reload-plugins","reload-skills","rename","security-review","usage","insights"`
		~ `,"recap","goal","list-agents","team-onboarding"],"terminal_slash_commands":["doctor","co`
		~ `lor","focus","reload-plugins"],"apiKeySource":"ANTHROPIC_API_KEY","claude_code_version":`
		~ `"2.1.330","output_style":"default","agents":["claude","Explore","general-purpose","Plan"`
		~ `,"statusline-setup"],"skills":["deep-research","dataviz","update-config","verify","debug`
		~ `","code-review","simplify","batch","fewer-permission-prompts","doctor","loop","claude-ap`
		~ `i","workflow-authoring","run","run-skill-generator","plugin-authoring"],"plugins":[{"nam`
		~ `e":"spike-warning","path":"/tmp/cydo-task-57743/claude-spike-n97a792z/warning","source":`
		~ `"spike-warning@inline"},{"name":"cc-plugin-agents-md","path":"builtin","source":"cc-plug`
		~ `in-agents-md@builtin"},{"name":"cc-plugin-privacy","path":"builtin","source":"cc-plugin-`
		~ `privacy@builtin"},{"name":"cc-plugin-plugin-authoring","path":"builtin","source":"cc-plu`
		~ `gin-plugin-authoring@builtin"}],"plugin_errors":[{"plugin":"inline[0]","type":"path-not-`
		~ `found","message":"Path not found: /tmp/cydo-task-57743/claude-spike-n97a792z/missing","p`
		~ `ath":"/tmp/cydo-task-57743/claude-spike-n97a792z/missing"},{"plugin":"inline[1]","type":`
		~ `"generic-error","message":"Failed to load plugin: Plugin broken has a corrupt manifest f`
		~ `ile at /tmp/cydo-task-57743/claude-spike-n97a792z/broken/.claude-plugin/plugin.json. JSO`
		~ `N parse error: JSON Parse error: Expected '}'","path":"/tmp/cydo-task-57743/claude-spike`
		~ `-n97a792z/broken"}],"plugin_warnings":[{"plugin":"warning@inline","type":"folder-shadowe`
		~ `d-by-manifest","message":"Default commands/ folder is ignored because the manifest sets `
		~ `\"commands\""}],"capabilities":["interrupt_receipt_v1","interrupt_cancel_queued_v1","int`
		~ `errupt_send_now_v1","interrupt_requeue_taken_v1","msg_lifecycle_v1","request_marker_list`
		~ `s_v1","ask_user_question_unanswered_v1","lifecycle_wakeup_source_v1","sdk_mcp_tools_list`
		~ `_changed","sdk_mcp_manifests","mcp_read_resource_v1","mcp_tool_ui_meta_v1","ui_surface_v`
		~ `1","mcp_call_result_not_for_model_v1","mcp_call_check_permissions_v1","voice_call_talk_l`
		~ `ine_v1","withdrawn_files_note_v2","withdrawn_tools_v1","ui_pane_widget_v1","reload_plugi`
		~ `ns_refuse_if_busy_v1","get_usage_detached_v1","silent_resend_files_v1"],"analytics_disab`
		~ `led":true,"product_feedback_disabled":true,"served_by_anthropic":false,"uuid":"`;
	enum initSuffix = `","memory_paths":{"auto":"/tmp/cydo-task-57743/claude-spike-n97a792z/.claude/projects/-t`
		~ `mp-cydo-task-57743-claude-spike-n97a792z/memory/"},"original_cwd":"/tmp/cydo-task-57743/`
		~ `claude-spike-n97a792z","additional_directories":[],"messaging_socket_path":"/tmp/cc-sock`
		~ `s/224.sock","fast_mode_state":"off","fast_mode_disabled_reason":"sdk_opt_in_required","p`
		~ `er_turn_effort_active":true,"ultrathink_available":false,"ultrathink_typed_raises":false`
		~ `,"view_mode":"default"}`;
	enum firstInit = initPrefix ~ "e826ed20-9b1e-4b7c-87c9-6931fe24f1eb" ~ initSuffix;
	enum secondInit = initPrefix ~ "40317f6f-36c0-4fbe-858c-803988d74481" ~ initSuffix;
	enum thirdInit = initPrefix ~ "e788f5ae-aaf6-4b1c-b27d-1baaab87e523" ~ initSuffix;

	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	session.translateLiveLine(firstInit);
	assert(events.length == 3);
	assert(parseJSON(events[0].translated)["type"].str == "session/init");

	auto errors = parseJSON(events[1].translated);
	assert(errors["type"].str == "agent/notice");
	assert(errors["severity"].str == "warning");
	assert(errors["subject"].str == "Plugin errors");
	assert(errors["body"].str.canFind("inline&#91;0&#93; · path&#45;not&#45;found · Path not found&#58;"));
	assert(errors["body"].str.canFind("file:///tmp/cydo-task-57743/claude-spike-n97a792z/missing"));
	assert(events[1].raw == firstInit);

	auto warnings = parseJSON(events[2].translated);
	assert(warnings["type"].str == "agent/notice");
	assert(warnings["severity"].str == "warning");
	assert(warnings["subject"].str == "Plugin warnings");
	assert(warnings["body"].str.canFind("warning&#64;inline · folder&#45;shadowed&#45;by&#45;manifest"
		~ " · Default commands&#47; folder is ignored"));
	assert(events[2].raw == firstInit);

	foreach (line; [secondInit, thirdInit])
	{
		events = [];
		session.translateLiveLine(line);
		assert(events.length == 1);
		assert(parseJSON(events[0].translated)["type"].str == "session/init");
	}

	enum changedMessage = "Default commands/ folder is shadowed";
	auto changedInit = thirdInit.replace("Default commands/ folder is ignored", changedMessage);
	events = [];
	session.translateLiveLine(changedInit);
	assert(events.length == 2);
	assert(parseJSON(events[0].translated)["type"].str == "session/init");
	auto changed = parseJSON(events[1].translated);
	assert(changed["type"].str == "agent/notice");
	assert(changed["severity"].str == "warning");
	assert(changed["subject"].str == "Plugin warnings");
	assert(changed["body"].str.canFind("Default commands&#47; folder is shadowed"));
	assert(events[1].raw == changedInit);

	enum specialPath = "/tmp/a&copy;%<>\\#?\n        [x]";
	auto specialPathInit = changedInit.replace("/tmp/cydo-task-57743/claude-spike-n97a792z/missing",
		`/tmp/a&copy;%<>\\#?\n        [x]`);
	events = [];
	session.translateLiveLine(specialPathInit);
	assert(events.length == 2);
	auto specialPathBody = parseJSON(events[1].translated)["body"].str;
	import std.string : splitLines;
	import std.uri : decodeComponent;
	enum encodedPath = "/tmp/a%26copy%3B%25%3C%3E%5C%23%3F%0A%20%20%20%20%20%20%20%20%5Bx%5D";
	auto firstBullet = specialPathBody.splitLines()[0];
	enum linkPrefix = " · [Path](<file://";
	assert(firstBullet ==
		"- inline&#91;0&#93; · path&#45;not&#45;found · Path not found&#58; "
		~ "&#47;tmp&#47;a&#38;copy&#59;&#37;&#60;&#62;&#92;&#35;&#63;&#10;        &#91;x&#93;"
		~ linkPrefix ~ encodedPath ~ ">)");
	import std.string : indexOf;
	assert(firstBullet[firstBullet.indexOf(linkPrefix) + linkPrefix.length .. $ - 2].decodeComponent == specialPath);
}

unittest
{
	auto translated = translateSessionInit(
		`{"session_id":"session","model":"model","cwd":"/project","memory_paths":{"auto":"/project/memory","vendor_memory_path":"/project/vendor"}}`,
		"claude");
	auto event = jsonParse!SessionInitEvent(translated);
	assert(event.type == "session/init");
	assert(event.extras.json == `{"vendor_memory_path":"/project/vendor"}`);
}

private struct ClaudeUsage
{
	@JSONOptional long input_tokens;
	@JSONOptional long output_tokens;
	// Known Claude usage fields — listed so they are not captured as extras.
	@JSONOptional long cache_creation_input_tokens;
	@JSONOptional long cache_read_input_tokens;
	@JSONOptional JSONFragment server_tool_use;
	@JSONOptional string service_tier;
	@JSONOptional JSONFragment cache_creation;
	@JSONOptional string inference_geo;
	@JSONOptional JSONFragment iterations;
	@JSONOptional string speed;
	@JSONOptional JSONFragment output_tokens_details;
	@JSONOptional JSONFragment fallback_credit;
	JSONExtras _extras;
}

private struct ClaudeDeferredToolUse
{
	string id;
	string name;
	JSONFragment input;
	JSONExtras _extras;
}

private struct ClaudeNativeModelUsage
{
	@JSONOptional long inputTokens;
	@JSONOptional long outputTokens;
	@JSONOptional long cacheReadInputTokens;
	@JSONOptional long cacheCreationInputTokens;
	@JSONOptional long thinkingTokens;
	@JSONOptional JSONFragment webSearchRequests;
	@JSONOptional JSONFragment costUSD;
	@JSONOptional JSONFragment contextWindow;
	@JSONOptional JSONFragment maxOutputTokens;
	@JSONOptional JSONFragment cacheCreationEphemeral5mInputTokens;
	@JSONOptional JSONFragment cacheCreationEphemeral1hInputTokens;
	JSONExtras extras;
}

private struct ClaudeResultModelUsage
{
	@JSONOptional long input_tokens;
	@JSONOptional long output_tokens;
	JSONExtras extras;
}

package(cydo) struct ClaudeResult
{
	string subtype;
	bool is_error;
	@JSONOptional string result;
	@JSONOptional Nullable!int num_turns;
	@JSONOptional Nullable!int duration_ms;
	@JSONOptional Nullable!int duration_api_ms;
	@JSONOptional double total_cost_usd;
	@JSONOptional ClaudeUsage usage;
	@JSONOptional ClaudeResultModelUsage[string] modelUsage;
	@JSONOptional ClaudeResultModelUsage[string] model_usage;
	@JSONOptional JSONFragment[] permission_denials;
	@JSONOptional string stop_reason;
	@JSONOptional string[] errors;
	@JSONOptional string terminal_reason;
	@JSONOptional string api_error;
	@JSONOptional string api_error_type;
	@JSONOptional string api_error_code;
	@JSONOptional ClaudeDeferredToolUse deferred_tool_use;
	@JSONOptional string startup_failure_reason;
	@JSONOptional Nullable!InvalidConfigFile invalid_config_file;
	@JSONOptional bool stopped_by_permission_check;
	@JSONOptional string credential_expires_at;
	// Sanitized name of the local slash command. CyDo already shows the command and its output.
	@JSONOptional string local_command;
	// TODO: Claude Code result fields not used yet
	@JSONOptional JSONFragment origin;
	@JSONOptional JSONFragment subagent_stats;
	@JSONOptional string user_message_uuid;
	@JSONOptional string[] user_message_uuids;
	@JSONOptional JSONFragment result_index;
	@JSONOptional JSONFragment queued_turn_count;
	@JSONOptional string fast_mode_state;
	@JSONOptional string fast_mode_disabled_reason;
	@JSONOptional ClaudeNativeModelUsage[string] model_usage_since_last_result;
	@JSONOptional JSONFragment safety_stops;
	@JSONOptional JSONFragment api_error_status;
	@JSONOptional JSONFragment ttft_ms;
	@JSONOptional JSONFragment ttft_stream_ms;
	@JSONOptional JSONFragment time_to_request_ms;
	@JSONOptional JSONFragment first_content_frame_ms;
	@JSONOptional JSONFragment first_request_input_tokens;
	@JSONOptional int first_request_cache_read_input_tokens;
	@JSONOptional string[] begun_message_ids;
	@JSONOptional JSONFragment request_sent_wall_ms;
	@JSONOptional JSONFragment fallback_credit;
	// Known CLI metadata that CyDo does not use.
	// CyDo does not restart Claude workers.
	@JSONOptional JSONFragment resume_reason;
	// Identifies Anthropic as the source, which does not change result handling.
	@JSONOptional JSONFragment api_error_origin;
	// CyDo does not request schema-constrained output.
	@JSONOptional JSONFragment structured_output;
	// CyDo tracks shutdown through its own process lifecycle.
	@JSONOptional JSONFragment interrupted_by_shutdown;
	// CyDo does not request automatic rewind restoration.
	@JSONOptional JSONFragment restored_rewind;
	// Replay marker on the result variant, inferred from its layout. The
	// stored description for historical on assistant messages identifies
	// it as Remote Control bridge metadata. CyDo does not use that bridge.
	@JSONOptional JSONFragment historical;
	// Only synthesized by the self-hosted runner, which CyDo does not use.
	@JSONOptional JSONFragment runner_exit;
	// Only emitted by the cloud client, which CyDo does not use.
	@JSONOptional JSONFragment message_undelivered;
	// The refusal is already surfaced in the result errors.
	@JSONOptional JSONFragment policy_answer;
	// The refusal explanation is already surfaced in the result errors.
	@JSONOptional JSONFragment policy_answer_reason;
	@JSONOptional JSONFragment time_to_request_phases_ms;
	@JSONOptional JSONFragment turn_start_resume_kind;
	@JSONOptional JSONFragment handoff_intake_phases_ms;
	@JSONOptional JSONFragment process_turn_index;
	@JSONOptional JSONFragment time_to_request_cpu_ms;
	@JSONOptional JSONFragment time_to_request_loop_lag_ms;
	@JSONOptional JSONFragment time_to_request_major_faults;
	@JSONOptional JSONFragment process_rss_mib_turn_start;
	@JSONOptional JSONFragment process_anon_mib_turn_start;
	@JSONOptional JSONFragment process_rss_mib_result;
	@JSONOptional JSONFragment process_anon_mib_result;
	@JSONOptional JSONFragment process_peak_rss_mib;
	@JSONOptional JSONFragment process_cpu_ms_between_turns;
	@JSONOptional JSONFragment process_wall_ms_between_turns;
	@JSONOptional JSONFragment process_cpu_ms_turn;
	@JSONOptional JSONFragment process_wall_ms_turn;
	@JSONOptional JSONFragment shell_cpu_ms_turn;
	@JSONOptional JSONFragment shell_cpu_ms_since_last_result;
	@JSONOptional JSONFragment shell_wall_ms_since_last_result;
	@JSONOptional JSONFragment process_cpu_ms_streaming;
	@JSONOptional JSONFragment process_wall_ms_streaming;
	@JSONOptional JSONFragment main_stream_count;
	@JSONOptional JSONFragment main_stream_event_count;
	@JSONOptional JSONFragment main_stream_chunk_count;
	@JSONOptional JSONFragment tool_pool_build_count;
	@JSONOptional JSONFragment tool_pool_build_lapsed_count;
	@JSONOptional JSONFragment tool_pool_moved_at_lapse_count;
	@JSONOptional JSONFragment tool_pool_limit_ms;
	@JSONOptional JSONFragment process_turn_states;
	@JSONOptional JSONFragment process_turn_threads;
	@JSONOptional JSONFragment input_attachments_detail;
	@JSONOptional JSONFragment memory_check_detail;
	@JSONOptional JSONFragment resume_store_confirm_detail;
	@JSONOptional JSONFragment tool_schema_build_detail;
	@JSONOptional JSONFragment message_normalization_detail;
	@JSONOptional JSONFragment request_build_detail;
	@JSONOptional JSONFragment user_message_server_received_wall_ms;
	@JSONOptional JSONFragment first_stream_post_ms;
	@JSONOptional JSONFragment first_stream_post_ack_ms;
	@JSONOptional JSONFragment first_stream_post_queue_wait_ms;
	@JSONOptional JSONFragment first_stream_post_queued_behind;
	@JSONOptional JSONFragment first_stream_post_wall_ms;
	@JSONOptional JSONFragment frame_received_wall_ms;
	@JSONOptional JSONFragment frame_enqueued_wall_ms;
	@JSONOptional JSONFragment turn_started_wall_ms;
	@JSONOptional JSONFragment frame_intake_phases_ms;
	@JSONOptional JSONFragment turn_start_phases_ms;
	@JSONOptional JSONFragment turn_start_control_requests_ms;
	@JSONOptional JSONFragment first_text_post_ms;
	@JSONOptional JSONFragment first_text_post_queue_wait_ms;
	@JSONOptional JSONFragment first_text_post_queued_behind;
	@JSONOptional JSONFragment first_text_post_wall_ms;
	@JSONOptional JSONFragment text_post_count;
	@JSONOptional JSONFragment text_post_gap_over_500ms_count;
	@JSONOptional JSONFragment text_post_flush_timer_max_late_ms;
	@JSONOptional JSONFragment time_to_request_from_spawn_ms;
	@JSONOptional JSONFragment warm_spare_claimed;
	@JSONOptional JSONFragment flag_fetch_kick;
	@JSONOptional JSONFragment time_origin_ms;
	@JSONOptional JSONFragment process_start_tuning;
	@JSONOptional JSONFragment process_start_purge_delay_ms;
	@JSONOptional JSONFragment process_garbage_collections;
	// TODO: Claude Code JSONL metadata fields — not forwarded to the agnostic protocol
	@JSONOptional string type;
	@JSONOptional JSONFragment uuid;
	@JSONOptional string session_id;
	@JSONOptional string sessionId;
	@JSONOptional string agentId;
	@JSONOptional string parentUuid;
	@JSONOptional string requestId;
	@JSONOptional string cwd;
	@JSONOptional string gitBranch;
	@JSONName("version") @JSONOptional string version_;
	@JSONOptional string userType;
	@JSONOptional string timestamp;
	@JSONOptional string slug;
	@JSONOptional string permissionMode;
	@JSONOptional string entrypoint;
	@JSONOptional JSONFragment diagnostics;
	// Counts refused and non-refused tool calls.
	@JSONOptional JSONFragment tool_calls;
	// Explains the error result when auto mode could not check some actions.
	@JSONOptional JSONFragment auto_mode_check_block;
	// Why Code Mode refused a resume.
	@JSONOptional JSONFragment code_mode_refusal;
	// A remote worker keeps its turn open for a queued command.
	@JSONOptional JSONFragment next_turn_queued;
	// How a submitted prompt ended before the model call.
	@JSONOptional JSONFragment prompt_ending;
	// Why the host refused a resume for a cause outside Code Mode.
	@JSONOptional JSONFragment resume_refusal;
	// More specific cause accompanying startup_failure_reason.
	@JSONOptional JSONFragment startup_failure_detail;
	// File readiness and first-call timing for self-hosted runner tool holds.
	@JSONOptional JSONFragment tool_hold_detail;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Normalize a Claude result event to the agnostic TurnResultEvent format.
/// Renames modelUsage → model_usage, normalizes usage to input/output only,
/// drops uuid and session_id.
private string normalizeTurnResult(string rawLine)
{
	string credentialExpiry;
	ClaudeNativeModelUsage[string] modelUsageDelta;
	return normalizeTurnResult(rawLine, credentialExpiry, modelUsageDelta);
}

private string normalizeTurnResult(string rawLine, out string credentialExpiry,
	out ClaudeNativeModelUsage[string] modelUsageDelta)
{
	import std.math.traits : isFinite;

	ClaudeResult raw;
	try
		raw = jsonParse!ClaudeResult(rawLine);
	catch (Exception e)
	{ tracef("translateResult: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("turn/result parse error: " ~ e.msg); }

	TurnResultEvent ev;
	ev.subtype            = raw.subtype;
	ev.is_error           = raw.is_error;
	ev.result             = raw.result;
	if (!raw.num_turns.isNull)
		ev.num_turns = raw.num_turns.get;
	if (!raw.duration_ms.isNull)
		ev.duration_ms = raw.duration_ms.get;
	if (!raw.duration_api_ms.isNull)
		ev.duration_api_ms = raw.duration_api_ms.get;
	// Claude's execution-failure builders use zeroes when no turn ran.
	const placeholderCost = raw.total_cost_usd == 0 && raw.is_error
		&& raw.subtype == "error_during_execution"
		&& raw.num_turns == Nullable!int(0) && raw.duration_ms == Nullable!int(0)
		&& raw.duration_api_ms == Nullable!int(0);
	if (raw.total_cost_usd.isFinite && !placeholderCost)
		ev.total_cost_usd = raw.total_cost_usd;
	ev.usage              = UsageInfo(tokenCountForDisplay(raw.usage.input_tokens),
		tokenCountForDisplay(raw.usage.output_tokens));
	foreach (model, usage; raw.modelUsage.length > 0 ? raw.modelUsage : raw.model_usage)
		ev.model_usage[model] = ModelUsageInfo(tokenCountForDisplay(usage.input_tokens),
			tokenCountForDisplay(usage.output_tokens), usage.extras);
	ev.permission_denials = raw.permission_denials;
	ev.stop_reason        = raw.stop_reason;
	ev.errors             = raw.errors;
	if (raw.is_error && raw.terminal_reason == "api_error")
	{
		import std.algorithm.searching : canFind;
		if (raw.result.length && !ev.errors.canFind(raw.result))
			ev.errors ~= raw.result;
		ev.result = null;
	}
	ev.api_error          = raw.api_error;
	ev.api_error_type     = raw.api_error_type;
	ev.api_error_code     = raw.api_error_code;
	ev.startup_failure_reason = raw.startup_failure_reason;
	ev.invalid_config_file = raw.invalid_config_file;
	if (raw.deferred_tool_use.id.length > 0)
		ev.deferred_tool_use = DeferredToolUse(raw.deferred_tool_use.id,
			raw.deferred_tool_use.name, raw.deferred_tool_use.input);
	ev.end_reason         = raw.stopped_by_permission_check
		? TurnEndReason.auto_mode_stopped
		: claudeTurnEndReason(raw.terminal_reason);
	ev.credential_expires_at = raw.credential_expires_at;
	ev.extras = extrasToFragment(collectAllExtras(raw));
	auto translated = toJson(ev);
	credentialExpiry = ev.credential_expires_at;
	modelUsageDelta = raw.model_usage_since_last_result;
	return translated;
}

unittest
{
	// A whole Claude Code 2.1.319 result: every field is known. (Collapsed
	// successful results would not show unknown extras in the UI.)
	enum line = `{"duration_api_ms":18,"stop_reason":"end_turn","session_id":"s","total_cost_usd":0.00034,"`
		~ `usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"out`
		~ `put_tokens":15,"output_tokens_details":{"thinking_tokens":0},"server_tool_use":{"web_searc`
		~ `h_requests":0,"web_fetch_requests":0},"service_tier":"standard","cache_creation":{"ephemer`
		~ `al_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"inference_geo":"","iterations":[],"s`
		~ `peed":"standard","fallback_credit":null},"modelUsage":{"claude-opus-5-5":{"inputTokens":10`
		~ `,"outputTokens":15,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"webSearchRequest`
		~ `s":0,"costUSD":0.00034,"contextWindow":1000000,"maxOutputTokens":128000,"thinkingTokens":0`
		~ `,"cacheCreationEphemeral5mInputTokens":0,"cacheCreationEphemeral1hInputTokens":0,"canonica`
		~ `lModel":"claude-opus-5-5","provider":"firstParty","costBasis":"list"}},"permission_denials`
		~ `":[],"terminal_reason":"completed","fast_mode_state":"off","fast_mode_disabled_reason":"sd`
		~ `k_opt_in_required","origin":{"kind":"human"},"subagent_stats":{"spawned":0,"requested":{"b`
		~ `ackground":0,"foreground":0,"unset":0},"started_in_background":0,"max_depth":0,"spawned_by`
		~ `_subagents":0,"completed":0,"failed":0,"killed":{"parent":0,"user":0,"system":0},"refused"`
		~ `:{"depth_limit":0,"concurrency_limit":0,"budget":0},"by_type":{}},"safety_stops":0,"is_err`
		~ `or":false,"num_turns":1,"subtype":"success","api_error_status":null,"result":"first-undo-k`
		~ `ept","ttft_ms":59,"type":"result","duration_ms":65,"uuid":"u","ttft_stream_ms":58,"time_to`
		~ `_request_ms":49,"first_content_frame_ms":58,"user_message_uuid":"m","user_message_uuids":[`
		~ `"m"],"request_sent_wall_ms":1795004930470,"first_request_input_tokens":10,"queued_turn_cou`
		~ `nt":0,"result_index":0,"model_usage_since_last_result":{"claude-opus-5-5":{"inputTokens":1`
		~ `0,"outputTokens":15,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"webSearchReques`
		~ `ts":0,"costUSD":0.00034,"contextWindow":1000000,"maxOutputTokens":128000,"thinkingTokens":`
		~ `0,"cacheCreationEphemeral5mInputTokens":0,"cacheCreationEphemeral1hInputTokens":0,"canonic`
		~ `alModel":"claude-opus-5-5","provider":"firstParty","costBasis":"list"}}}`;
	// Claude Code 2.1.330 harness results also include these two fields.
	enum extendedLine = line[0 .. $ - 1]
		~ `,"first_request_cache_read_input_tokens":0,"begun_message_ids":["msg_1"]}`;
	import std.algorithm.searching : canFind;
	foreach (resultLine; [line, extendedLine])
	{
		auto translated = normalizeTurnResult(resultLine);
		assert(translated.canFind(`"result":"first-undo-kept"`), translated);
		assert(!translated.canFind(`"extras"`), translated);
	}
}

unittest
{
	import std.algorithm.searching : canFind;

	auto translated = normalizeTurnResult(`{"type":"result","subtype":"success",`
		~ `"is_error":false,"local_command":"effort"}`);
	assert(translated.canFind(`"type":"turn/result"`), translated);
	assert(!translated.canFind(`"extras"`), translated);
}

unittest
{
	// Verbatim Claude Code 2.1.330 result lines captured in task 57743.
	// spike-400.stdout
	enum capture1 = `{"duration_api_ms":0,"stop_reason":"stop_sequence","session_id":"086e8fc2-a06c-40f1-afe5`
		~ `-759619e570cc","total_cost_usd":0,"usage":{"output_tokens_details":{"thinking_tokens":0}`
		~ `,"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_to`
		~ `kens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier`
		~ `":"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens"`
		~ `:0},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":null},"model`
		~ `Usage":{},"permission_denials":[],"terminal_reason":"api_error","fast_mode_state":"off",`
		~ `"fast_mode_disabled_reason":"sdk_opt_in_required","subagent_stats":{"spawned":0,"request`
		~ `ed":{"background":0,"foreground":0,"unset":0},"started_in_background":0,"max_depth":0,"s`
		~ `pawned_by_subagents":0,"completed":0,"failed":0,"killed":{"parent":0,"user":0,"system":0`
		~ `},"refused":{"depth_limit":0,"concurrency_limit":0,"budget":0},"by_type":{}},"safety_sto`
		~ `ps":0,"is_error":true,"num_turns":1,"subtype":"success","api_error_status":400,"api_erro`
		~ `r_code":"fixture_rejected","api_error_type":"invalid_request_error","result":"API Error:`
		~ ` 400 Fixture rejected","type":"result","duration_ms":149,"uuid":"4e1cba26-f0ef-4239-8469`
		~ `-50fc3a5808a0","begun_message_ids":[],"queued_turn_count":0,"result_index":0,"model_usag`
		~ `e_since_last_result":{}}`;
	// spike-version.stdout
	enum capture2 = `{"duration_api_ms":0,"stop_reason":"stop_sequence","session_id":"b7cbd783-653e-4cca-9116`
		~ `-2d68e623e3e1","total_cost_usd":0,"usage":{"output_tokens_details":{"thinking_tokens":0}`
		~ `,"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_to`
		~ `kens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier`
		~ `":"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens"`
		~ `:0},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":null},"model`
		~ `Usage":{},"permission_denials":[],"terminal_reason":"api_error","fast_mode_state":"off",`
		~ `"fast_mode_disabled_reason":"sdk_opt_in_required","subagent_stats":{"spawned":0,"request`
		~ `ed":{"background":0,"foreground":0,"unset":0},"started_in_background":0,"max_depth":0,"s`
		~ `pawned_by_subagents":0,"completed":0,"failed":0,"killed":{"parent":0,"user":0,"system":0`
		~ `},"refused":{"depth_limit":0,"concurrency_limit":0,"budget":0},"by_type":{}},"safety_sto`
		~ `ps":0,"is_error":true,"num_turns":1,"subtype":"success","api_error_status":400,"api_erro`
		~ `r_code":"claude_code_version_too_old","api_error_type":"invalid_request_error","api_erro`
		~ `r":"claude_code_version_too_old","result":"API Error: 400 Claude Code 2.1.330 does not s`
		~ `upport this model; version 2.1.999 or newer is required","type":"result","duration_ms":1`
		~ `48,"uuid":"ac8547d8-7a1c-42f3-b202-077bb84bf343","begun_message_ids":[],"queued_turn_cou`
		~ `nt":0,"result_index":0,"model_usage_since_last_result":{}}`;
	// spike-max-output-repeat.stdout
	enum capture3 = `{"duration_api_ms":50,"stop_reason":"stop_sequence","session_id":"7aad0823-bfb9-4872-b8d`
		~ `f-64af1f060a6d","total_cost_usd":0.00096,"usage":{"input_tokens":40,"cache_creation_inpu`
		~ `t_tokens":0,"cache_read_input_tokens":0,"output_tokens":40,"output_tokens_details":{"thi`
		~ `nking_tokens":0},"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"ser`
		~ `vice_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_inpu`
		~ `t_tokens":0},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":nul`
		~ `l},"modelUsage":{"claude-opus-5-5":{"inputTokens":40,"outputTokens":40,"cacheReadInputTo`
		~ `kens":0,"cacheCreationInputTokens":0,"webSearchRequests":0,"costUSD":0.00096,"contextWin`
		~ `dow":1000000,"maxOutputTokens":128000,"thinkingTokens":0,"cacheCreationEphemeral5mInputT`
		~ `okens":0,"cacheCreationEphemeral1hInputTokens":0,"canonicalModel":"claude-opus-5-5","pro`
		~ `vider":"firstParty","costBasis":"list"}},"permission_denials":[],"terminal_reason":"api_`
		~ `error","fast_mode_state":"off","fast_mode_disabled_reason":"sdk_opt_in_required","subage`
		~ `nt_stats":{"spawned":0,"requested":{"background":0,"foreground":0,"unset":0},"started_in`
		~ `_background":0,"max_depth":0,"spawned_by_subagents":0,"completed":0,"failed":0,"killed":`
		~ `{"parent":0,"user":0,"system":0},"refused":{"depth_limit":0,"concurrency_limit":0,"budge`
		~ `t":0},"by_type":{}},"safety_stops":0,"is_error":true,"num_turns":4,"subtype":"success","`
		~ `api_error_status":null,"api_error":"max_output_tokens","result":"API Error: Claude's res`
		~ `ponse exceeded the 128000 output token maximum. To configure this behavior, set the CLAU`
		~ `DE_CODE_MAX_OUTPUT_TOKENS environment variable.","type":"result","duration_ms":130,"uuid`
		~ `":"e106e33c-8f3e-4840-b4b4-304620767a06","begun_message_ids":["msg_mock_00001","msg_mock`
		~ `_00006","msg_mock_00007","msg_mock_00008"],"queued_turn_count":0,"result_index":0,"model`
		~ `_usage_since_last_result":{"claude-opus-5-5":{"inputTokens":40,"outputTokens":40,"cacheR`
		~ `eadInputTokens":0,"cacheCreationInputTokens":0,"webSearchRequests":0,"costUSD":0.00096,"`
		~ `contextWindow":1000000,"maxOutputTokens":128000,"thinkingTokens":0,"cacheCreationEphemer`
		~ `al5mInputTokens":0,"cacheCreationEphemeral1hInputTokens":0,"canonicalModel":"claude-opus`
		~ `-5-5","provider":"firstParty","costBasis":"list"}}}`;

	static void check(string line, string kind, string errorType, string code)
	{
		auto translated = normalizeTurnResult(line);
		auto event = parseJSON(translated);
		assert(event["type"].str == "turn/result", translated);
		auto result = translatedEventAs!TurnResultEvent(translated);
		assert(result.is_error && result.result == "");
		assert(result.errors == [jsonParse!ClaudeResult(line).result], translated);
		assert("extras" !in event.object, translated);
		foreach (field, expected; ["api_error": kind, "api_error_type": errorType, "api_error_code": code])
		{
			auto actual = field in event.object;
			assert(expected is null ? actual is null : actual !is null && actual.str == expected, translated);
		}
	}

	check(capture1, null, "invalid_request_error", "fixture_rejected");
	check(capture2, "claude_code_version_too_old", "invalid_request_error", "claude_code_version_too_old");
	check(capture3, "max_output_tokens", null, null);
}

/// Map Claude's `terminal_reason` (why its query loop ended).
private TurnEndReason claudeTurnEndReason(string terminalReason)
{
	switch (terminalReason)
	{
		case "completed":
			return TurnEndReason.completed;
		case "aborted_streaming":
		case "aborted_tools":
			return TurnEndReason.interrupted;
		case "hook_stopped":
		case "stop_hook_prevented":
			return TurnEndReason.hook_stopped;
		case "prompt_too_long":
		case "blocking_limit":
			return TurnEndReason.context_limit;
		case "max_turns":
			return TurnEndReason.max_turns;
		default: // older CLIs send none; the rest have no dedicated presentation
			return TurnEndReason.unspecified;
	}
}

unittest
{
	import std.algorithm.searching : canFind;

	auto translated = normalizeTurnResult(`{"type":"result","subtype":"error_during_execution",`
		~ `"is_error":true,"num_turns":1,"duration_ms":5,"total_cost_usd":0,`
		~ `"terminal_reason":"aborted_tools"}`);
	assert(translated.canFind(`"end_reason":"interrupted"`), translated);
}

unittest
{
	enum deferredTool = `{"id":"toolu_deferred","name":"Bash","input":{"command":"pwd"}}`;
	enum resultPrefix = `{"type":"result","subtype":"error_during_execution",`
		~ `"is_error":true,"num_turns":1,"duration_ms":5,"total_cost_usd":0,`
		~ `"terminal_reason":"tool_deferred","stopped_by_permission_check":true,`
		~ `"deferred_tool_use":`;
	auto translated = normalizeTurnResult(resultPrefix ~ deferredTool ~ "}");
	auto event = parseJSON(translated);
	assert(event["type"].str == "turn/result", translated);
	assert(event["end_reason"].str == "auto_mode_stopped", translated);
	assert(event["deferred_tool_use"] == parseJSON(deferredTool), translated);

	translated = normalizeTurnResult(resultPrefix
		~ `{"id":"","name":"Bash","input":{"command":"pwd"}}}`);
	assert("deferred_tool_use" !in parseJSON(translated).object, translated);
}

unittest
{
	import std.algorithm.searching : canFind;

	@JSONPartial static struct CostProbe { string type; double total_cost_usd; }

	enum success = `{"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_ms":5`;
	foreach (suffix; ["}", `,"total_cost_usd":"inf"}`, `,"total_cost_usd":"nan"}`])
	{
		auto translated = normalizeTurnResult(success ~ suffix);
		assert(translated.canFind(`"type":"turn/result"`), translated);
		assert(!translated.canFind(`"total_cost_usd"`), translated);
	}

	auto translated = normalizeTurnResult(success ~ `,"total_cost_usd":0}`);
	auto result = jsonParse!CostProbe(translated);
	assert(result.type == "turn/result" && result.total_cost_usd == 0, translated);

	enum errorType = `{"type":"result","subtype":"error_during_execution","is_error":true`;
	foreach (timing; [`,"num_turns":0`, `,"duration_ms":0`])
	{
		translated = normalizeTurnResult(errorType ~ timing ~ `,"duration_api_ms":0,"total_cost_usd":0}`);
		result = jsonParse!CostProbe(translated);
		assert(result.type == "turn/result" && result.total_cost_usd == 0, translated);
	}

	enum error = errorType ~ `,"num_turns":0,"duration_ms":0`;
	translated = normalizeTurnResult(error ~ `,"total_cost_usd":0}`);
	result = jsonParse!CostProbe(translated);
	assert(result.type == "turn/result" && result.total_cost_usd == 0, translated);
	assert(!translated.canFind(`"duration_api_ms"`), translated);

	translated = normalizeTurnResult(error ~ `,"duration_api_ms":0,"total_cost_usd":0}`);
	assert(translated.canFind(`"type":"turn/result"`), translated);
	assert(!translated.canFind(`"total_cost_usd"`), translated);

	translated = normalizeTurnResult(error ~ `,"duration_api_ms":0,"total_cost_usd":1.5}`);
	result = jsonParse!CostProbe(translated);
	assert(result.type == "turn/result" && result.total_cost_usd == 1.5, translated);

	enum retries = `{"type":"result","subtype":"error_max_structured_output_retries",`
		~ `"is_error":true,"num_turns":1,"duration_ms":5,"total_cost_usd":0}`;
	translated = normalizeTurnResult(retries);
	result = jsonParse!CostProbe(translated);
	assert(result.type == "turn/result" && result.total_cost_usd == 0, translated);
}

/// Translate "summary" event to session/summary.
private string translateSummary(string rawLine)
{
	@JSONPartial static struct RawSummary { string summary; }
	try
	{
		auto raw = jsonParse!RawSummary(rawLine);
		SessionSummaryEvent ev;
		ev.summary = raw.summary;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateSummary: parse error: %s", e.msg); return makeUnrecognizedEvent("summary parse error: " ~ e.msg); }
}

/// Translate a session file's "cost-state" row to session/cost.
private string translateCostState(string rawLine)
{
	import std.math.traits : isFinite;

	@JSONPartial static struct RawCostState { double totalCostUSD; }
	try
	{
		SessionCostEvent ev;
		auto cost = jsonParse!RawCostState(rawLine).totalCostUSD;
		if (cost.isFinite)
			ev.total_cost_usd = cost;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateCostState: parse error: %s", e.msg); return makeUnrecognizedEvent("cost-state parse error: " ~ e.msg); }
}

unittest
{
	assert(translateCostState(`{"type":"cost-state","sessionId":"s","totalCostUSD":1.5,"modelUsage":{}}`)
		== `{"type":"session/cost","total_cost_usd":1.5}`);
}

unittest
{
	enum row = `{"type":"cost-state","sessionId":"s"`;
	foreach (suffix; ["}", `,"totalCostUSD":"inf"}`, `,"totalCostUSD":"nan"}`])
	{
		auto translated = translateCostState(row ~ suffix);
		assert(translated == `{"type":"session/cost"}`, translated);
	}
}

/// Translate "rate_limit_event" event to session/rate_limit.
private string translateRateLimitEvent(string rawLine, void delegate(PlanUsageReport) onUsage = null,
	void delegate(string) onRejected = null)
{
	static struct ClaudeRawRateLimitInfo
	{
		@JSONOptional string status;
		@JSONOptional string rateLimitType;
		@JSONOptional JSONFragment resetsAt;
		@JSONOptional double utilization;
		@JSONOptional string overageStatus;
		@JSONOptional double overageResetsAt;
		@JSONOptional string overageDisabledReason;
		@JSONOptional bool isUsingOverage;
		@JSONOptional double surpassedThreshold;
		// “Usage-limit grace signal.” The field can stay set at hard exhaustion. CyDo uses the limit status and reset time.
		@JSONOptional JSONFragment rateLimitGraceActive;
		// “True while usage is paused for the organization, absent otherwise.” CyDo uses the limit status.
		@JSONOptional JSONFragment dailyCapPaused;
		// “The API reports the member’s own spend limit as reached”. CyDo uses the limit status.
		@JSONOptional JSONFragment memberSpendLimit;
		// “The weekly window, present only on status allowed while the server says it is used fast early on.”
		@JSONOptional JSONFragment fastWeeklyPace;
		// “The usage of each limit that some models have to themselves”. CyDo projects its existing rate-limit windows.
		@JSONOptional JSONFragment usageScopes;
		@JSONOptional Nullable!ClaudePushWindows unifiedWindows;
		JSONExtras _extras;
	}
	@JSONPartial static struct RawRateLimit { ClaudeRawRateLimitInfo rate_limit_info; }
	SessionRateLimitEvent ev;
	bool resetPresent;
	Nullable!ClaudePushWindows windows;
	string translated;
	try
	{
		auto raw = jsonParse!RawRateLimit(rawLine);
		RateLimitInfo info;
		info.status = raw.rate_limit_info.status;
		info.rateLimitType = raw.rate_limit_info.rateLimitType;
		resetPresent = raw.rate_limit_info.resetsAt.json !is null;
		if (resetPresent)
			info.resetsAt = jsonParse!double(raw.rate_limit_info.resetsAt.json);
		info.utilization = raw.rate_limit_info.utilization;
		info.overageStatus = raw.rate_limit_info.overageStatus;
		info.overageResetsAt = raw.rate_limit_info.overageResetsAt;
		info.overageDisabledReason = raw.rate_limit_info.overageDisabledReason;
		info.isUsingOverage = raw.rate_limit_info.isUsingOverage;
		info.surpassedThreshold = raw.rate_limit_info.surpassedThreshold;
		info.extras = raw.rate_limit_info._extras;
		windows = raw.rate_limit_info.unifiedWindows;
		if (!windows.isNull)
			info.extras["unifiedWindows"] = JSONFragment(toJson(windows.get));
		ev.rate_limit_info = info;
		translated = toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateRateLimitEvent: parse error: %s", e.msg); return makeUnrecognizedEvent("rate_limit_event parse error: " ~ e.msg); }

	if (onUsage !is null || onRejected !is null)
	{
		PlanUsageReport report;
		try
			report = toPlanUsageReport(ev.rate_limit_info, resetPresent, windows.get(ClaudePushWindows.init));
		catch (Exception e)
		{
			errorf("Claude usage push rejected: %s", e.msg);
			if (onRejected !is null)
				onRejected(e.msg);
			return translated;
		}
		if (onUsage !is null)
			onUsage(report);
	}
	return translated;
}

unittest
{
	@JSONPartial static struct RateLimitProbe
	{
		string type;
		RateLimitInfo rate_limit_info;
	}

	auto translated = translateRateLimitEvent(
		`{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","rateLimitType":"five_hour","resetsAt":1715702400,"utilization":0.42,"overageStatus":"allowed","overageResetsAt":1715800000,"overageDisabledReason":"unknown","isUsingOverage":false,"surpassedThreshold":0.25},"uuid":"123e4567-e89b-42d3-a456-426614174000","session_id":"123e4567-e89b-42d3-a456-426614174001"}`);
	auto ev = jsonParse!RateLimitProbe(translated);
	assert(ev.type == "session/rate_limit");
	assert(ev.rate_limit_info.status == "allowed_warning");
	assert(ev.rate_limit_info.rateLimitType == "five_hour");
	assert(ev.rate_limit_info.resetsAt == 1715702400);
	assert(ev.rate_limit_info.utilization == 0.42);
	assert(ev.rate_limit_info.overageStatus == "allowed");
	assert(ev.rate_limit_info.overageResetsAt == 1715800000);
	assert(ev.rate_limit_info.overageDisabledReason == "unknown");
	assert(ev.rate_limit_info.isUsingOverage == false);
	assert(ev.rate_limit_info.surpassedThreshold == 0.25);
	import core.time : hours;
	import cydo.domain.usage.plan_usage : PlanUsageStatus;

	auto report = toPlanUsageReport(ev.rate_limit_info);
	assert(report.rows.length == 1 && !report.complete);
	auto row = report.rows[0];
	assert(row.id == "five_hour" && row.label == "5h");
	assert(row.period.get == 5.hours && row.models.isNull);
	assert(row.measure.utilization.get == 42);
	assert(row.status.get == PlanUsageStatus.warning);
	assert(row.resetsAt.get == 1715702400);

	Nullable!PlanUsageReport overageReport;
	auto overage = translateRateLimitEvent(`{"type":"rate_limit_event","rate_limit_info":{
		"rateLimitType":"overage","status":"rejected","resetsAt":1715702400}}`,
		(PlanUsageReport push) { overageReport = push; });
	assert(!overageReport.isNull);
	assert(overageReport.get == PlanUsageReport.init);
	assert(translatedEventAs!SessionRateLimitEvent(overage).rate_limit_info.rateLimitType == "overage");
}

unittest
{
	import cydo.domain.usage.plan_usage : PlanUsageStatus;
	import std.algorithm : find;
	import std.range.primitives : front;

	foreach (i, frame; [
		`{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.1,"resetsAt":1797063482,"status":"allowed"},"seven_day":{"utilization":0.2,"resetsAt":1797063482,"status":"allowed"}}},"uuid":"06006ada-481d-4f1c-a942-d1a0e7bf6bba","session_id":"dd366578-4974-4466-a294-73a0463f9b9c"}`,
		`{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.1,"resetsAt":1797063560},"seven_day":{"utilization":0.2,"resetsAt":1797063560}}},"uuid":"b36da2c2-82e2-4753-9976-781e6414dce9","session_id":"9de8730f-8e56-4091-958f-4dc2bde9fe7c"}`,
	])
	{
		PlanUsageReport[] reports;
		translateRateLimitEvent(frame, (PlanUsageReport report) { reports ~= report; });
		assert(reports.length == 1);
		assert(!reports[0].complete && reports[0].rows.length == 2);

		const expectedReset = [1797063482, 1797063560][i];
		auto fiveHour = reports[0].rows.find!(row => row.id == "five_hour").front;
		assert(fiveHour.measure.utilization.get == 10);
		assert(fiveHour.resetsAt.get == expectedReset);
		assert(fiveHour.status.get == PlanUsageStatus.allowed);
		auto sevenDay = reports[0].rows.find!(row => row.id == "seven_day").front;
		assert(sevenDay.measure.utilization.get == 20);
		assert(sevenDay.resetsAt.get == expectedReset);
		if (i == 0)
			assert(sevenDay.status.get == PlanUsageStatus.allowed);
		else
			assert(sevenDay.status.isNull);
	}
}

unittest
{
	import cydo.domain.usage.plan_usage : PlanUsageStatus;
	import std.algorithm : find;
	import std.range.primitives : front;

	// Captured CLI warning with overage and future windows added.
	PlanUsageReport[] reports;
	auto translated = translateRateLimitEvent(`{"type":"rate_limit_event","rate_limit_info":{
		"status":"allowed_warning","resetsAt":1797063482,"rateLimitType":"five_hour",
		"utilization":0.51,"isUsingOverage":false,"surpassedThreshold":0.25,
		"unifiedWindows":{
			"five_hour":{"utilization":0.51,"resetsAt":1797063482,"surpassedThreshold":0.25},
			"seven_day":{"utilization":0.2,"resetsAt":1797063482,"surpassedThreshold":0.15},
			"seven_day_overage_included":{"utilization":0.7,"resetsAt":1797063560},
			"future_window":{"utilization":0.33,"resetsAt":1797063560}
		}},"uuid":"13731ae4-1b5d-4b41-a56b-dc01a32bfe76","session_id":"c8b9a6ec-dfc3-427d-ae2a-cdbcc557efec"}`,
		(PlanUsageReport report) { reports ~= report; });
	assert(reports.length == 1);
	assert(!reports[0].complete && reports[0].rows.length == 2);

	auto fiveHour = reports[0].rows.find!(row => row.id == "five_hour").front;
	assert(fiveHour.measure.utilization.get == 51);
	assert(fiveHour.resetsAt.get == 1797063482);
	assert(fiveHour.status.get == PlanUsageStatus.warning);
	auto sevenDay = reports[0].rows.find!(row => row.id == "seven_day").front;
	assert(sevenDay.measure.utilization.get == 20);
	assert(sevenDay.resetsAt.get == 1797063482);
	assert(sevenDay.status.isNull);

	@JSONPartial static struct FutureWindow { double utilization; double resetsAt; }
	auto ev = translatedEventAs!SessionRateLimitEvent(translated);
	auto windows = jsonParse!ClaudePushWindows(ev.rate_limit_info.extras["unifiedWindows"].json);
	assert(windows.five_hour.get.surpassedThreshold == 0.25);
	assert(windows.seven_day.get.surpassedThreshold == 0.15);
	assert(windows.seven_day_overage_included.get.utilization == 0.7);
	assert(windows.seven_day_overage_included.get.resetsAt == 1797063560);
	auto unknown = jsonParse!FutureWindow(windows.extras["future_window"].json);
	assert(unknown.utilization == 0.33);
	assert(unknown.resetsAt == 1797063560);
}

unittest
{
	import cydo.agent.process : DiagnosticTestLogger;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.error);
	stdThreadLocalLog = log;
	PlanUsageReport[] reports;
	auto event = translateRateLimitEvent(`{"type":"rate_limit_event","rate_limit_info":{
		"rateLimitType":"five_hour","status":"unexpected","utilization":0.42}}`,
		(PlanUsageReport report) { reports ~= report; });
	auto info = translatedEventAs!SessionRateLimitEvent(event).rate_limit_info;
	assert(info.status == "unexpected" && info.utilization == 0.42);
	foreach (reset; [`"inf"`, `"-inf"`, `"nan"`, "1e100", "-1e100"])
	{
		auto raw = `{"type":"rate_limit_event","rate_limit_info":{
			"rateLimitType":"five_hour","utilization":0.42,"resetsAt":` ~ reset ~ `}}`;
		auto translated = translateRateLimitEvent(raw, (PlanUsageReport report) { reports ~= report; });
		assert(translated == translateRateLimitEvent(raw));
		auto translatedInfo = translatedEventAs!SessionRateLimitEvent(translated).rate_limit_info;
		auto expectedReset = jsonParse!double(reset);
		assert(isNaN(expectedReset) ? isNaN(translatedInfo.resetsAt) : translatedInfo.resetsAt == expectedReset);
		assert(translatedInfo.utilization == 0.42);
	}
	assert(reports.length == 0);
	assert(log.messages == [
		"Claude usage push rejected: Unknown Claude usage status unexpected",
		"Claude usage push rejected: Unrepresentable Claude usage reset",
		"Claude usage push rejected: Unrepresentable Claude usage reset",
		"Claude usage push rejected: Unrepresentable Claude usage reset",
		"Claude usage push rejected: Unrepresentable Claude usage reset",
		"Claude usage push rejected: Unrepresentable Claude usage reset",
	]);
}

/// Translate "control_response" event to control/response.
private string translateControlResponse(string rawLine)
{
	import cydo.protocol : ControlResponse;
	@JSONPartial static struct RawControlResponse { ControlResponse response; }
	try
	{
		auto raw = jsonParse!RawControlResponse(rawLine);
		ControlResponseEvent ev;
		ev.response = raw.response;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateControlResponse: parse error: %s", e.msg); return makeUnrecognizedEvent("control_response parse error: " ~ e.msg); }
}

/// Translate "stderr" event to process/stderr.
private string translateStderr(string rawLine)
{
	@JSONPartial static struct RawStderr { string text; }
	try
	{
		auto raw = jsonParse!RawStderr(rawLine);
		ProcessStderrEvent ev;
		ev.text = raw.text;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateStderr: parse error: %s", e.msg); return makeUnrecognizedEvent("stderr parse error: " ~ e.msg); }
}

/// Translate "exit" event to process/exit.
private string translateExit(string rawLine)
{
	@JSONPartial static struct RawExit { int code; @JSONOptional bool is_continuation; }
	try
	{
		auto raw = jsonParse!RawExit(rawLine);
		ProcessExitEvent ev;
		ev.code = raw.code;
		ev.is_continuation = raw.is_continuation;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateExit: parse error: %s", e.msg); return makeUnrecognizedEvent("exit parse error: " ~ e.msg); }
}

package(cydo) struct RawStatus
{
	@JSONOptional string status;
	@JSONOptional string permissionMode;
	@JSONOptional string type;
	@JSONOptional string subtype;
	@JSONOptional string uuid;
	@JSONOptional string session_id;
	@JSONOptional string[] user_message_uuids;
	@JSONOptional string compact_result, compact_error;
	@JSONOptional Nullable!int compact_output_chars;
	// Known CLI metadata that CyDo does not use.
	// CyDo does not request automatic reruns of interrupted worker turns.
	@JSONOptional JSONFragment resume_held_for_plan;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Translate a Claude status notification into transient events.
private string[] translateSystemStatus(string rawLine)
{
	import cydo.protocol : AgentNoticeEvent, TaskDiagnosticSeverity, markdownLiteral;

	try
	{
		auto raw = jsonParse!RawStatus(rawLine);
		if (raw.status == "requesting")
			return [toJson(TurnWorkingEvent())];
		SessionStatusEvent ev;
		ev.status = raw.status;
		ev.permission_mode = raw.permissionMode;
		ev.compact_output_chars = raw.compact_output_chars;
		ev.extras = extrasToFragment(raw._extras);
		auto events = [toJson(ev)];
		if (raw.compact_result == "failed")
		{
			AgentNoticeEvent notice;
			notice.severity = TaskDiagnosticSeverity.error;
			notice.subject = "Compaction failed";
			notice.body = markdownLiteral(raw.compact_error);
			events ~= toJson(notice);
		}
		return events;
	}
	catch (Exception e)
	{
		tracef("translateSystemStatus: parse error: %s", e.msg);
		return [makeUnrecognizedEvent("system/status parse error: " ~ e.msg)];
	}
}

unittest
{
	@JSONPartial static struct StatusProbe
	{
		string type;
		@JSONOptional string status;
		@JSONOptional Nullable!int compact_output_chars;
		@JSONOptional string permission_mode;
		@JSONOptional JSONFragment extras;
	}

	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":"compacting","permissionMode":"acceptEdits",`
				~ `"session_id":"s","uuid":"u","user_message_uuids":["m"],"foo":"bar"}`);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status == "compacting");
		assert(ev.permission_mode == "acceptEdits");
		assert(ev.extras.json !is null);
		assert(ev.extras.json == `{"foo":"bar"}`);
	}

	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":null,"permissionMode":"acceptEdits"}`);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status.length == 0);
		assert(ev.permission_mode == "acceptEdits");
	}

	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":"future-status"}`);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status == "future-status");
	}

	// Captured from spike-auto-fail-warm.stdout.
	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":null,"compact_result":"failed","compact_error":"API Error: 400 Summary fixture rejected","session_id":"6005f78d-1044-4d25-aa07-31dc92d4ea51","uuid":"3c5c1f1f-53c2-4d44-a646-93f04e854dfa"}`);
		assert(translated.length == 2);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status is null);
		auto notice = parseJSON(translated[1]);
		assert(notice["type"].str == "agent/notice");
		assert(notice["severity"].str == "error");
		assert(notice["subject"].str == "Compaction failed");
		assert(notice["body"].str == "API Error&#58; 400 Summary fixture rejected");
	}

	// Captured from spike-auto-ok-slow.stdout.
	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":"compacting","compact_output_chars":0,"session_id":"eb80516c-962c-49fc-a7e4-24ae507a6460","uuid":"aad816f6-04ca-4a18-97c6-99de80d63922"}`);
		assert(translated.length == 1);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status == "compacting");
		assert(ev.compact_output_chars == Nullable!int(0));
		assert(ev.extras.json is null);
	}

	{
		auto translated = translateSystemStatus(
			`{"type":"system","subtype":"status","status":null,"compact_result":"success","session_id":"eb80516c-962c-49fc-a7e4-24ae507a6460","uuid":"a2629e8f-4601-4c8e-b55d-1b2c66079be1"}`);
		assert(translated.length == 1);
		auto ev = jsonParse!StatusProbe(translated[0]);
		assert(ev.type == "session/status");
		assert(ev.status is null);
		assert(ev.compact_output_chars.isNull);
	}
}

unittest
{
	enum requesting = `{"type":"system","subtype":"status","status":"requesting"}`;
	auto event = translateClaudeEvent(requesting, "claude");
	assert(event.translated == `{"type":"turn/working"}`);
	assert(event.raw == requesting);
}

/// Translate "system/permission_denied": the CLI refused a tool call
/// without asking anyone. The tool_result that follows carries the denial
/// to the conversation either way; item/denied says who refused it, where
/// that is not CyDo itself (a policy hook "deny") or a mode CyDo never sets.
private string translatePermissionDenied(string rawLine)
{
	import cydo.protocol : ItemDenier;

	@JSONPartial static struct RawDenial
	{
		string tool_use_id;
		@JSONOptional string decision_reason_type;
		@JSONOptional string decision_reason;
	}
	auto raw = jsonParse!RawDenial(rawLine);
	ItemDenier by;
	switch (raw.decision_reason_type)
	{
		case "classifier": by = ItemDenier.classifier; break;
		case "rule":       by = ItemDenier.settingsRule; break;
		case "asyncAgent": by = ItemDenier.backgroundAgent; break;
		default:           return null;
	}
	return toJson(ItemDeniedEvent("item/denied", raw.tool_use_id, by, raw.decision_reason));
}

unittest
{
	assert(translatePermissionDenied(`{"type":"system","subtype":"permission_denied","tool_name":"Bash",`
		~ `"tool_use_id":"toolu_1","decision_reason_type":"classifier","decision_reason":"risky",`
		~ `"message":"Permission for this action was denied"}`)
		== `{"type":"item/denied","item_id":"toolu_1","by":"classifier","reason":"risky"}`);
	assert(translatePermissionDenied(`{"type":"system","subtype":"permission_denied","tool_use_id":"toolu_2",`
		~ `"decision_reason_type":"rule"}`)
		== `{"type":"item/denied","item_id":"toolu_2","by":"settingsRule"}`);
	assert(translatePermissionDenied(`{"type":"system","subtype":"permission_denied","tool_use_id":"toolu_3",`
		~ `"decision_reason_type":"asyncAgent","decision_reason":"no prompt"}`)
		== `{"type":"item/denied","item_id":"toolu_3","by":"backgroundAgent","reason":"no prompt"}`);
	assert(translatePermissionDenied(`{"type":"system","subtype":"permission_denied","tool_use_id":"toolu_4",`
		~ `"decision_reason_type":"hook","decision_reason":"Permission denied by policy"}`) is null);
}

/// Translate a notice that the CLI swapped, or could not swap, the model
/// (overload, refusal, consent) into a warning. The CLI words it itself.
private string translateModelSwitch(string rawLine, string subject)
{
	@JSONPartial static struct RawNotice { string content; }
	try
	{
		import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
		TaskDiagnosticEvent ev;
		ev.severity = TaskDiagnosticSeverity.warning;
		ev.subject = subject;
		ev.body = jsonParse!RawNotice(rawLine).content;
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateModelSwitch: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("model switch notice parse error: " ~ e.msg); }
}

unittest
{
	assert(translateClaudeEventInner(`{"type":"system","subtype":"model_fallback","trigger":"overloaded",`
		~ `"original_model":"a","fallback_model":"b","content":"Switched to b due to high demand for a",`
		~ `"uuid":"u","session_id":"s"}`, "claude")
		== `{"type":"cydo/task_diagnostic","severity":"warning","subject":"Model switched",`
		~ `"body":"Switched to b due to high demand for a"}`);
}

/// Translate a notice that the model refused and the turn went on with a
/// fallback model. The response it refused is withdrawn: turn/retracted
/// names it, where the CLI says which messages that was.
private string translateRefusalFallback(string rawLine)
{
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity, TurnRetractedEvent;

	@JSONPartial static struct RawNotice
	{
		string content;
		@JSONOptional string[] retracted_message_uuids; // stdout
		@JSONOptional string[] retractedMessageUuids;   // session file
	}
	auto raw = jsonParse!RawNotice(rawLine);
	auto notice = TaskDiagnosticEvent("cydo/task_diagnostic",
		TaskDiagnosticSeverity.warning, "Model refused; switched", raw.content);
	auto uuids = raw.retracted_message_uuids ~ raw.retractedMessageUuids;
	// Absent from older CLIs, and when nothing had been delivered yet.
	if (uuids.length == 0)
		return toJson(notice);
	return toJson(TurnRetractedEvent("turn/retracted", uuids, notice));
}

unittest
{
	enum line = `{"type":"system","subtype":"model_refusal_fallback","trigger":"refusal",`
		~ `"direction":"retry","original_model":"a","fallback_model":"b","content":"Refused; using b",`
		~ `"retracted_message_uuids":["u1","u2"],"uuid":"u","session_id":"s"}`;
	assert(translateClaudeEventInner(line, "claude")
		== `{"type":"turn/retracted","uuids":["u1","u2"],"notice":{"type":"cydo/task_diagnostic",`
		~ `"severity":"warning","subject":"Model refused; switched","body":"Refused; using b"}}`);
	assert(translateClaudeEventInner(`{"type":"system","subtype":"model_refusal_fallback",`
		~ `"content":"Refused; using b","retractedMessageUuids":["u1"]}`, "claude")
		== `{"type":"turn/retracted","uuids":["u1"],"notice":{"type":"cydo/task_diagnostic",`
		~ `"severity":"warning","subject":"Model refused; switched","body":"Refused; using b"}}`);
	assert(translateClaudeEventInner(`{"type":"system","subtype":"model_refusal_fallback",`
		~ `"content":"Refused; using b"}`, "claude")
		== `{"type":"cydo/task_diagnostic","severity":"warning","subject":"Model refused; switched",`
		~ `"body":"Refused; using b"}`);
}

@("Claude reports session-wide fallbacks as running selections and keeps local fallbacks turn-scoped")
unittest
{
	import cydo.protocol : SessionMetadataEvent, TaskDiagnosticEvent, TurnRetractedEvent, translatedEventAs;
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.rewindSupported_ = false;
	session.lastRequestedEffort_ = "high";
	session.reportOpenedModel("claude-opus-5-5", "high");
	string[] reported;
	NativeModelRefusal[] refusals;
	session.onOpenedModel = (ModelSpec pair, NativeModelRefusal refusal) {
		assert(pair.effort == "high");
		reported ~= pair.model;
		refusals ~= refusal;
	};
	assert(reported == ["claude-opus-5-5"]);
	session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"a335fa78-688c-497d-947b-8b5ff07ff863",`
		~ `"cwd":"/tmp","model":"claude-opus-5-5","claude_code_version":"fixture"}`);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	void assertMetadata(string model)
	{
		auto metadata = translatedEventAs!SessionMetadataEvent(events[1].translated);
		assert(metadata.type == "session/metadata" && metadata.model == model);
	}

	// Captured from the pinned CLI in spike 64276.
	enum overload = `{"type":"system","subtype":"model_fallback","uuid":"5ddac460-be8d-4eb2-a593-779ddd2f626a",`
		~ `"trigger":"overloaded","original_model":"claude-opus-5-5","fallback_model":"claude-sonnet-5-5",`
		~ `"content":"Switched to Sonnet 5.5 due to high demand for Opus 5.5",`
		~ `"session_id":"a335fa78-688c-497d-947b-8b5ff07ff863"}`;
	session.translateLiveLine(overload);
	drainNextTicks();
	assert(events.length == 1);
	auto diagnostic = translatedEventAs!TaskDiagnosticEvent(events[0].translated);
	assert(diagnostic.type == "cydo/task_diagnostic" && diagnostic.subject == "Model switched");
	assert(diagnostic.body == "Switched to Sonnet 5.5 due to high demand for Opus 5.5");
	assert(reported == ["claude-opus-5-5"] && refusals == [NativeModelRefusal.init]);
	assert(events[0].raw == overload && events[0].turnUsageModel == "claude-sonnet-5-5");
	assert(!events[0].retainAcrossReload);

	enum refusal = `{"type":"system","subtype":"model_refusal_fallback","trigger":"refusal",`
		~ `"direction":"retry","original_model":"claude-fable-5-2","fallback_model":"claude-opus-4-8",`
		~ `"content":"Refused; switched to Opus","retracted_message_uuids":["refused"]`;
	foreach (scopeField; [`,"scope":"local"`, `,"scope":"session"`, ""])
	{
		auto line = refusal ~ scopeField ~ "}";
		const previousReports = reported.length;
		events = [];
		session.translateLiveLine(line);
		drainNextTicks();
		const local = scopeField == `,"scope":"local"`;
		assert(events.length == (local ? 1 : 2), line);
		auto retraction = translatedEventAs!TurnRetractedEvent(events[0].translated);
		assert(retraction.type == "turn/retracted" && retraction.uuids == ["refused"]);
		assert(retraction.notice.subject == "Model refused; switched");
		assert(!events[0].retainAcrossReload);
		if (!local)
			assertMetadata("claude-opus-4-8");
		if (scopeField == `,"scope":"session"`)
		{
			assert(reported.length == previousReports + 1);
			assert(reported[$ - 1] == "claude-opus-4-8");
			assert(refusals[$ - 1] == NativeModelRefusal(
				ModelSpec(ModelSpecFields("claude-fable-5-2", "high")), retraction.notice.body));
		}
		else
			assert(reported.length == previousReports);
	}

	events = [];
	session.translateLiveLine(`{"type":"system","subtype":"model_consent_fallback",`
		~ `"fallback_model":"claude-sonnet-5-5","content":"Switched to Sonnet"}`);
	drainNextTicks();
	assert(events.length == 2);
	assert(translatedEventAs!TaskDiagnosticEvent(events[0].translated).subject == "Model switched");
	assert(!events[0].retainAcrossReload);
	assertMetadata("claude-sonnet-5-5");
	assert(reported == ["claude-opus-5-5", "claude-opus-4-8"]);

	events = [];
	session.translateLiveLine(`{"type":"system","subtype":"api_retry","attempt":1,`
		~ `"max_retries":10,"error_status":null,"error":"unknown"}`);
	assert(events.length == 1);
	assert(translatedEventAs!TaskDiagnosticEvent(events[0].translated).subject == "Agent error (retrying)");
	assert(!events[0].retainAcrossReload);
}

@("Claude preserves the latest native fallback across a held model switch reply")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum original = "claude-haiku-5-5";
	enum requested = "claude-opus-5-5";
	enum fallback = "claude-sonnet-5-5";
	enum reason = "Refused; switched to Sonnet";
	enum nativeFallback = `{"type":"system","subtype":"model_refusal_fallback","trigger":"refusal","scope":"session",`
		~ `"original_model":"claude-opus-5-5","fallback_model":"claude-sonnet-5-5",`
		~ `"content":"` ~ reason ~ `","session_id":"s"}`;
	foreach (fallbackBeforeReply; [false, true])
	{
		auto session = new ClaudeCodeSession("cat",
			wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"],
			config: SessionConfig(model: original, effort: "high"));
		scope (exit) killAndAwaitExit(session);
		answerUsageTestRequest(session, claudeTestInitialize);
		session.rewindSupported_ = false;
		session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","model":"`
			~ original ~ `","claude_code_version":"fixture"}`);
		session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s"}`);

		ModelSpec[] reports;
		NativeModelRefusal[] refusals;
		session.onOpenedModel = (ModelSpec pair, NativeModelRefusal refusal) {
			reports ~= pair;
			refusals ~= refusal;
		};
		assert(reports == [ModelSpec(ModelSpecFields(original, "high"))]);

		Nullable!ModelSpec applied;
		session.setModel(ModelChange(Nullable!string(requested), Nullable!string("low")))
			.then((ModelSpec pair) { applied = pair; }, (Exception error) { assert(false, error.msg); })
			.ignoreResult();
		assert(applied.isNull);
		if (fallbackBeforeReply)
		{
			session.translateLiveLine(nativeFallback);
			drainNextTicks();
			assert(applied.isNull && reports.length == 2);
			assert(reports[$ - 1] == ModelSpec(ModelSpecFields(fallback, "high")));
		}
		answerUsageTestRequest(session, `"subtype":"success","response":{"model":"` ~ requested ~ `"}`);
		assert(applied.isNull);
		answerUsageTestRequest(session, `"subtype":"success"`);
		assert(!applied.isNull);
		assert(applied.get == ModelSpec(ModelSpecFields(fallbackBeforeReply ? fallback : requested, "low")));
		if (!fallbackBeforeReply)
		{
			session.translateLiveLine(nativeFallback);
			drainNextTicks();
			assert(reports.length == 2);
			assert(reports[$ - 1] == ModelSpec(ModelSpecFields(fallback, "low")));
		}
		assert(refusals == [NativeModelRefusal.init, NativeModelRefusal(
			ModelSpec(ModelSpecFields(requested, "low")), reason)]);
	}
}

@("Claude attributes a Fable refusal to the default learned from native init")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum fable = "claude-fable-5-2";
	enum fallback = "claude-opus-4-8";
	enum reason = "Switched to Opus 4.8";
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"]);
	scope (exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);
	session.rewindSupported_ = false;
	session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","model":"`
		~ fable ~ `","claude_code_version":"fixture"}`);
	assert(session.runningModel() == ModelSpec.init);

	NativeModelRefusal refusal;
	ModelSpec running;
	session.onOpenedModel = (ModelSpec pair, NativeModelRefusal nativeRefusal) {
		running = pair;
		refusal = nativeRefusal;
	};
	session.translateLiveLine(`{"type":"system","subtype":"model_refusal_fallback","trigger":"refusal","scope":"session",`
		~ `"original_model":"` ~ fable ~ `","fallback_model":"` ~ fallback ~ `","content":"` ~ reason ~ `","session_id":"s"}`);
	drainNextTicks();
	assert(running == ModelSpec(ModelSpecFields(fallback)));
	assert(refusal.reason == reason);
	assert(session.canonicalDesired(ModelSpec.init) == refusal.selection);
}

unittest // A malformed live fallback is dropped and surfaces its parse error during rewind.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	enum missingModel = `{"type":"system","subtype":"model_fallback","content":"Switched"}`;

	session.translateLiveLine(missingModel);
	assert(events.length == 0);

	Exception rewindFailure;
	session.rewind_.promise = new Promise!OwnedJSONFragment;
	session.rewind_.promise.then(
		(OwnedJSONFragment) { assert(false, "Malformed fallback fulfilled the rewind"); },
		(Exception e) { rewindFailure = e; }).ignoreResult();

	auto error = collectException(session.translateLiveLine(missingModel));
	drainNextTicks();
	assert(error && error.msg.canFind("fallback_model"));
	assert(cast(ClaudeRewindUnconfirmed) rewindFailure !is null);
	assert(session.rewind_.promise is null);
	assert(events.length == 0);
}

/// Translate "system/api_retry" event to a retrying task diagnostic.
private string translateApiRetry(string rawLine)
{
	@JSONPartial static struct RawApiRetry
	{
		int attempt;
		int max_retries;
		@JSONOptional Nullable!int error_status;
		string error;
	}
	try
	{
		import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
		auto raw = jsonParse!RawApiRetry(rawLine);
		TaskDiagnosticEvent ev;
		ev.severity = TaskDiagnosticSeverity.warning;
		ev.subject = "Agent error (retrying)";
		if (raw.error_status.isNull)
			ev.body = format("API error: %s (attempt %d/%d)",
				raw.error, raw.attempt, raw.max_retries);
		else
			ev.body = format("API error: %d %s (attempt %d/%d)",
				raw.error_status.get, raw.error, raw.attempt, raw.max_retries);
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateApiRetry: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("api_retry parse error: " ~ e.msg); }
}

unittest
{
	import std.algorithm : canFind;

	@JSONPartial static struct ErrorProbe
	{
		string type;
		string severity;
		string subject;
		string body;
	}

	auto translated = translateClaudeEventInner(
		`{"type":"system","subtype":"api_retry","attempt":8,"max_retries":10,"retry_delay_ms":39354.3,"error_status":529,"error":"rate_limit","session_id":"abc","uuid":"def"}`,
		"claude");
	auto ev = jsonParse!ErrorProbe(translated);
	assert(ev.type == "cydo/task_diagnostic");
	assert(ev.severity == "warning");
	assert(ev.subject == "Agent error (retrying)");
	assert(ev.body == "API error: 529 rate_limit (attempt 8/10)");
	assert(!translated.canFind(`"willRetry"`));

	translated = translateClaudeEventInner(
		`{"type":"system","subtype":"api_retry","attempt":1,"max_retries":10,"retry_delay_ms":538.56,"error_status":null,"error":"unknown","session_id":"abc","uuid":"def"}`,
		"claude");
	ev = jsonParse!ErrorProbe(translated);
	assert(ev.type == "cydo/task_diagnostic");
	assert(ev.severity == "warning");
	assert(ev.subject == "Agent error (retrying)");
	assert(ev.body == "API error: unknown (attempt 1/10)");
	assert(!translated.canFind(`"willRetry"`));

	translated = translateClaudeEventInner(
		`{"type":"system","subtype":"api_retry","attempt":2,"max_retries":3,"retry_delay_ms":1000,"error":"timeout","session_id":"abc","uuid":"def"}`,
		"claude");
	ev = jsonParse!ErrorProbe(translated);
	assert(ev.type == "cydo/task_diagnostic");
	assert(ev.severity == "warning");
	assert(ev.subject == "Agent error (retrying)");
	assert(ev.body == "API error: timeout (attempt 2/3)");
	assert(!translated.canFind(`"willRetry"`));
}

/// Translate "system/compact_boundary" event to session/compacted.
private string translateCompactBoundary(string rawLine)
{
	@JSONPartial static struct StdoutCompactMetadata
	{
		@JSONOptional string trigger;
		@JSONOptional int pre_tokens;
		// “Deferred-tool names discovered before this compaction.” Claude Code uses them to restore its tool filter.
		@JSONOptional JSONFragment pre_compact_discovered_tools;
		// “The summary was generated in the background at the autocompact threshold and swapped in when prompt-too-long fired”.
		@JSONOptional JSONFragment precomputed;
		// “Ordered messagesToKeep UUIDs. Supersedes preserved_segment”. CyDo displays the compaction boundary.
		@JSONOptional JSONFragment preserved_messages;
		// “Relink info for messagesToKeep.” CyDo displays the compaction boundary.
		@JSONOptional JSONFragment preserved_segment;
	}

	@JSONPartial static struct RowCompactMetadata
	{
		@JSONOptional string trigger;
		@JSONOptional int preTokens;
		// “Deferred-tool names discovered before this compaction.” Claude Code uses them to restore its tool filter.
		@JSONOptional JSONFragment preCompactDiscoveredTools;
		// “The summary was generated in the background at the autocompact threshold and swapped in when prompt-too-long fired”.
		@JSONOptional JSONFragment precomputed;
		// “Ordered messagesToKeep UUIDs. Supersedes preserved_segment”. CyDo displays the compaction boundary.
		@JSONOptional JSONFragment preservedMessages;
		// “Relink info for messagesToKeep.” CyDo displays the compaction boundary.
		@JSONOptional JSONFragment preservedSegment;
	}

	@JSONPartial static struct RawCompact
	{
		@JSONOptional JSONFragment compact_metadata, uuid;
		@JSONOptional JSONFragment compactMetadata;
	}
	try
	{
		auto raw = jsonParse!RawCompact(rawLine);
		SessionCompactedEvent ev;
		ev.uuid = ClaudeCodeAgent.transcriptUuid(raw.uuid);
		enforce(raw.compact_metadata.json is null || raw.compactMetadata.json is null,
			"both compact_metadata and compactMetadata are present");
		if (raw.compact_metadata.json !is null)
		{
			auto metadata = jsonParse!StdoutCompactMetadata(raw.compact_metadata.json);
			ev.compact_metadata = CompactMetadata(metadata.trigger, metadata.pre_tokens);
		}
		else if (raw.compactMetadata.json !is null)
		{
			auto metadata = jsonParse!RowCompactMetadata(raw.compactMetadata.json);
			ev.compact_metadata = CompactMetadata(metadata.trigger, metadata.preTokens);
		}
		return toJson(ev);
	}
	catch (Exception e)
	{ tracef("translateCompactBoundary: parse error: %s", e.msg); return makeUnrecognizedEvent("system/compact_boundary parse error: " ~ e.msg); }
}

unittest
{
	enum stdoutFrame = `{"type":"system","subtype":"compact_boundary","session_id":"b44eb70a-9091-4945-8c3c-2c3e9ef27d28","uuid":"6bba4846-a14c-4df9-bc55-ccabfb88fabf","compact_metadata":{"trigger":"manual","pre_tokens":15,"post_tokens":1153,"cumulative_dropped_tokens":0,"duration_ms":25,"preserved_segment":{"head_uuid":"f935da5d-df2a-4839-a4aa-849768c0773a","anchor_uuid":"8741fd6c-a8cb-4126-b067-6d8231274d7c","tail_uuid":"f935da5d-df2a-4839-a4aa-849768c0773a"},"preserved_messages":{"anchor_uuid":"8741fd6c-a8cb-4126-b067-6d8231274d7c","uuids":["f935da5d-df2a-4839-a4aa-849768c0773a"],"all_uuids":["f935da5d-df2a-4839-a4aa-849768c0773a"]}},"logical_parent_uuid":"f935da5d-df2a-4839-a4aa-849768c0773a"}`;
	enum transcriptRow = `{"parentUuid":null,"logicalParentUuid":"f935da5d-df2a-4839-a4aa-849768c0773a","isSidechain":false,"type":"system","subtype":"compact_boundary","content":"Conversation compacted","isMeta":false,"timestamp":"2026-11-26T07:13:31.754Z","uuid":"6bba4846-a14c-4df9-bc55-ccabfb88fabf","level":"info","compactMetadata":{"trigger":"manual","preTokens":15,"preCompactOrganizationsCoverStart":false,"durationMs":25,"preservedSegment":{"headUuid":"f935da5d-df2a-4839-a4aa-849768c0773a","anchorUuid":"8741fd6c-a8cb-4126-b067-6d8231274d7c","tailUuid":"f935da5d-df2a-4839-a4aa-849768c0773a"},"preservedMessages":{"anchorUuid":"8741fd6c-a8cb-4126-b067-6d8231274d7c","uuids":["f935da5d-df2a-4839-a4aa-849768c0773a"],"allUuids":["f935da5d-df2a-4839-a4aa-849768c0773a"]},"postTokens":1153,"cumulativeDroppedTokens":0},"userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49885/compact-manual/project","sessionId":"b44eb70a-9091-4945-8c3c-2c3e9ef27d28","version":"2.1.330","gitBranch":"HEAD","slug":"humming-dazzling-sprout"}`;
	SessionCompactedEvent compacted;
	compacted.uuid = "6bba4846-a14c-4df9-bc55-ccabfb88fabf";
	compacted.compact_metadata = CompactMetadata("manual", 15);
	auto expected = toJson(compacted);
	assert(translateClaudeEvent(stdoutFrame, "claude").translated == expected);
	auto events = (new ClaudeCodeAgent()).createHistoryReplay().translateHistoryLine(transcriptRow, 1);
	assert(events.length == 1 && events[0].translated == expected);

	foreach (invalid; [
		`{"type":"system","subtype":"compact_boundary","compact_metadata":{"pre_tokens":"x"}}`,
		`{"type":"system","subtype":"compact_boundary","compact_metadata":{},"compactMetadata":{}}`,
	])
		assert(parseJSON(translateClaudeEvent(invalid, "claude").translated)["type"].str == "agent/unrecognized");
}

/// Recursively collect all JSONExtras from a struct and its nested struct fields.
/// Arrays are skipped (content blocks are handled per-element by the caller).
private JSONExtras collectAllExtras(S)(ref const S s)
{
	JSONExtras result;
	static foreach (i, field; S.tupleof)
	{{
		alias FT = typeof(field);
		static if (is(FT == JSONExtras))
		{
			if (s.tupleof[i]._data !is null)
				foreach (k, v; s.tupleof[i]._data)
					result[k] = v;
		}
		else static if (is(FT == struct) && !is(FT == JSONFragment))
		{
			auto nested = collectAllExtras(s.tupleof[i]);
			if (nested._data !is null)
				foreach (k, v; nested._data)
					result[k] = v;
		}
	}}
	return result;
}

package(cydo) struct ClaudeTaskStarted
{
	string task_id;
	@JSONOptional string run_id;
	@JSONOptional string tool_use_id;
	@JSONOptional bool is_backgrounded;
	@JSONOptional string description;
	@JSONOptional string task_type;
	@JSONOptional string prompt;
	@JSONOptional string subagent_type;
	@JSONOptional int spawn_depth;
	// TODO: Distinguish tasks that another task is waiting for.
	@JSONOptional JSONFragment awaited;
	// TODO: Show the parent-child task relationship.
	@JSONOptional JSONFragment parent_task_id;
	// TODO: Label local workflows by their declared name.
	@JSONOptional JSONFragment workflow_name;
	// TODO: Suppress inline rows for housekeeping tasks.
	@JSONOptional JSONFragment skip_transcript;
	// TODO: Distinguish ambient tasks from user work.
	@JSONOptional JSONFragment ambient;
	// TODO: Claude Code JSONL metadata fields — not forwarded to the agnostic protocol
	@JSONOptional string type;
	@JSONOptional string subtype;
	@JSONOptional JSONFragment uuid;
	@JSONOptional string session_id;
	@JSONOptional string sessionId;
	@JSONOptional string agentId;
	@JSONOptional string parentUuid;
	@JSONOptional string requestId;
	@JSONOptional string cwd;
	@JSONOptional string gitBranch;
	@JSONName("version") @JSONOptional string version_;
	@JSONOptional string userType;
	@JSONOptional string timestamp;
	@JSONOptional string slug;
	@JSONOptional string permissionMode;
	@JSONOptional string entrypoint;
	@JSONOptional JSONFragment diagnostics;
	// OS process ID of the background task's shell. No describe string found.
	@JSONOptional long shell_pid;
	// “True for a subagent that takes send_task_message from the person’s
	// Claude app while it runs.” CyDo does not send native task messages.
	@JSONOptional bool accepts_messages;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Normalize a Claude task_started system event to the agnostic TaskStartedEvent format.
/// Drops uuid and session_id fields.
private string normalizeTaskStarted(string rawLine)
{
	ClaudeTaskStarted raw;
	try
		raw = jsonParse!ClaudeTaskStarted(rawLine);
	catch (Exception e)
	{ tracef("translateTaskStarted: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("task/started parse error: " ~ e.msg); }

	TaskStartedEvent ev;
	ev.task_id         = raw.task_id;
	ev.run_id          = raw.run_id;
	ev.tool_use_id     = raw.tool_use_id;
	ev.is_backgrounded = raw.is_backgrounded;
	ev.description     = raw.description;
	ev.task_type       = raw.task_type;
	ev.extras = extrasToFragment(collectAllExtras(raw));
	return toJson(ev);
}

unittest
{
	assert(translateClaudeEventInner(`{"type":"system","subtype":"task_started","task_id":"a2",`
		~ `"run_id":"r","tool_use_id":"toolu_1","is_backgrounded":true,"uuid":"u","session_id":"s"}`, "claude")
		== `{"type":"task/started","task_id":"a2","run_id":"r","tool_use_id":"toolu_1","is_backgrounded":true}`);
}

/// The live background tasks a `background_tasks_changed` event reports.
/// The event carries the whole set, replacing the previous one. Ambient
/// tasks (housekeeping, live-update watchers) are not activity: the CLI
/// asks hosts to leave them out of activity indicators.
private BackgroundWork[] parseLiveBackgroundTasks(string rawLine)
{
	import std.algorithm : filter, map;
	import std.array : array;

	@JSONPartial static struct BackgroundTask
	{
		string task_id;
		string description;
		@JSONOptional bool ambient;
		// “True for a subagent that takes send_task_message from the person’s Claude app while it runs.” CyDo does not send native task messages.
		@JSONOptional JSONFragment accepts_messages;
		// “True for a run of a resumed subagent (local_agent) that the tool call which resumed it waits for”. CyDo consumes the snapshot as a level signal.
		@JSONOptional JSONFragment awaited;
		// “True for a task whose work goes on outside this process”.
		// Deferred follow-up: show it as running without making the local process stay up for it.
		@JSONOptional JSONFragment off_host;
		// “task_id of the subagent (local_agent) task whose agent launched this subagent, shell, monitor or workflow task.” CyDo uses task_id for the snapshot.
		@JSONOptional JSONFragment parent_task_id;
		// “Id of one run of the task”. CyDo uses task_id for the snapshot.
		@JSONOptional JSONFragment run_id;
		// “When this process began tracking the task, in epoch ms, for a client that never saw its task_started.”
		// Deferred follow-up: use it when the initial task event was missed.
		@JSONOptional JSONFragment start_time;
		// “Agent type of a local_agent task”. CyDo displays the task description.
		@JSONOptional JSONFragment subagent_type;
		// Native task type. CyDo displays the task description.
		@JSONOptional JSONFragment task_type;
		// “The same id as on the task’s task_notification. Set only beside
		// off_host, since such a task may have no task_started.” CyDo uses
		// task_id for the snapshot.
		@JSONOptional JSONFragment tool_use_id;
	}
	@JSONPartial static struct BackgroundTasksChanged
	{
		BackgroundTask[] tasks;
	}

	return jsonParse!BackgroundTasksChanged(rawLine).tasks
		.filter!(t => !t.ambient)
		.map!(t => BackgroundWork(t.task_id, t.description))
		.array;
}

unittest
{
	assert(parseLiveBackgroundTasks(`{"type":"system","subtype":"background_tasks_changed","tasks":[`
		~ `{"task_id":"b1","run_id":"r","task_type":"local_bash","description":"Running command"}],`
		~ `"uuid":"u","session_id":"s"}`) == [BackgroundWork("b1", "Running command")]);
	assert(parseLiveBackgroundTasks(`{"type":"system","subtype":"background_tasks_changed","tasks":[`
		~ `{"task_id":"b1","task_type":"local_bash","description":"d","ambient":true}]}`) == []);
	assert(parseLiveBackgroundTasks(
		`{"type":"system","subtype":"background_tasks_changed","tasks":[]}`) == []);
}

package(cydo) struct ClaudeTaskUpdated
{
	static struct Patch
	{
		@JSONOptional string status;
		@JSONOptional string error;
		@JSONOptional bool is_backgrounded;
		// TODO: not used yet
		@JSONOptional string description;
		@JSONOptional JSONFragment end_time;
		// “Auto mode’s warning on the finished work of a background subagent’s run (run_id).”
		// Deferred follow-up: retain the warning by run_id and render its text.
		@JSONOptional JSONFragment review_warning;
		@JSONOptional JSONFragment total_paused_ms;
		JSONExtras _extras;
	}

	string task_id;
	Patch patch;
	@JSONOptional string run_id;
	@JSONOptional string type;
	@JSONOptional string subtype;
	@JSONOptional JSONFragment uuid;
	@JSONOptional string session_id;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Normalize a Claude task_updated event (a patch to one task's state).
private string normalizeTaskUpdated(string rawLine)
{
	ClaudeTaskUpdated raw;
	try
		raw = jsonParse!ClaudeTaskUpdated(rawLine);
	catch (Exception e)
	{ tracef("normalizeTaskUpdated: parse error: %s", e.msg); return makeUnrecognizedEvent("task/updated parse error: " ~ e.msg); }

	TaskUpdatedEvent ev;
	ev.task_id = raw.task_id;
	ev.run_id  = raw.run_id;
	ev.status  = raw.patch.status;
	ev.error   = raw.patch.error;
	ev.is_backgrounded = raw.patch.is_backgrounded;
	ev.extras = extrasToFragment(collectAllExtras(raw));
	return toJson(ev);
}

unittest
{
	assert(translateClaudeEventInner(`{"type":"system","subtype":"task_updated","task_id":"a2",`
		~ `"run_id":"r","patch":{"status":"killed","end_time":1794341131907},"uuid":"u","session_id":"s"}`, "claude")
		== `{"type":"task/updated","task_id":"a2","run_id":"r","status":"killed"}`);
}

unittest
{
	assert(translateClaudeEventInner(`{"type":"system","subtype":"task_updated","task_id":"bk78f0ami",`
		~ `"run_id":"0mx0fwvjv-91590736","patch":{"is_backgrounded":true},"uuid":"u","session_id":"s"}`, "claude")
		== `{"type":"task/updated","task_id":"bk78f0ami","run_id":"0mx0fwvjv-91590736","is_backgrounded":true}`);
}

package(cydo) struct ClaudeTaskNotification
{
	string task_id;
	@JSONOptional string run_id;
	@JSONOptional string tool_use_id;
	// Repeats the description from task_started.
	@JSONOptional string description;
	string status;
	@JSONOptional string output_file;
	@JSONOptional string summary;
	static struct Usage
	{
		@JSONOptional long total_tokens;
		@JSONOptional long tool_uses;
		@JSONOptional long duration_ms;
		JSONExtras _extras;
	}
	@JSONOptional Usage usage;
	// TODO: Distinguish a final subagent report from interim text.
	@JSONOptional JSONFragment summary_is_report;
	// TODO: Expose files returned by background MCP tasks.
	@JSONOptional JSONFragment resource_links;
	// TODO: Interpret how a subagent delivered its report.
	@JSONOptional JSONFragment handback;
	// TODO: Show the delivered report and its warning.
	@JSONOptional JSONFragment handback_report;
	// TODO: Suppress inline rows for housekeeping tasks.
	@JSONOptional JSONFragment skip_transcript;
	// TODO: Distinguish ambient tasks from user work.
	@JSONOptional JSONFragment ambient;
	// TODO: Claude Code JSONL metadata fields — not forwarded to the agnostic protocol
	@JSONOptional string type;
	@JSONOptional string subtype;
	@JSONOptional JSONFragment uuid;
	@JSONOptional string session_id;
	@JSONOptional string sessionId;
	@JSONOptional string agentId;
	@JSONOptional string parentUuid;
	@JSONOptional string requestId;
	@JSONOptional string cwd;
	@JSONOptional string gitBranch;
	@JSONName("version") @JSONOptional string version_;
	@JSONOptional string userType;
	@JSONOptional string timestamp;
	@JSONOptional string slug;
	@JSONOptional string permissionMode;
	@JSONOptional string entrypoint;
	@JSONOptional JSONFragment diagnostics;
	// Known CLI metadata that CyDo does not use.
	// On resume, worker_restart closes an orphaned task as stopped.
	// unfinished_at_resume closes a task with no recorded end as stopped or failed.
	@JSONOptional JSONFragment reason;
	// "How long a shell task's command ran, in ms: from its launch,
	// including any time in the foreground before it moved to the background,
	// until it exited or Claude Code stopped it."
	@JSONOptional long duration_ms;
	// UUIDs of the stored assistant messages that contain the report.
	@JSONOptional string[] report_message_uuids;
	// "A subagent ended on an API error: the two parts that `summary` ends with."
	// CyDo uses the task status and summary.
	// Attribution is based on wording and table adjacency.
	@JSONOptional JSONFragment failure;
	// On a subagent notification, "its run stopped at its turn limit".
	// CyDo uses the task status and summary. Attribution is based on
	// wording and table adjacency.
	@JSONOptional JSONFragment turn_limit;
	// Display details for an ended background MCP task.
	@JSONOptional JSONFragment mcp_task;
	// End marker and timing for an MCP task that left the CLI task list.
	@JSONOptional JSONFragment mcp_task_end;
	// Claude's note when the subagent ended without the report it owed.
	@JSONOptional JSONFragment no_report_note;
	// The last summary line is Claude's note about pending background work.
	@JSONOptional JSONFragment summary_ends_in_waiting_note;
	// local_agent or local_workflow, only for unfinished_at_resume when
	// this process sent no task_started for the task.
	@JSONOptional JSONFragment task_type;
	// The subagent finished a turn and is waiting for its own agents.
	@JSONOptional JSONFragment waiting_on_agents;
	mixin ClaudeStdoutWriteClock;
	JSONExtras _extras;
}

/// Normalize a Claude task_notification system event to the agnostic TaskNotificationEvent format.
/// Drops uuid and session_id fields.
private string normalizeTaskNotification(string rawLine)
{
	ClaudeTaskNotification raw;
	try
		raw = jsonParse!ClaudeTaskNotification(rawLine);
	catch (Exception e)
	{ tracef("translateTaskNotification: parse error: %s", e.msg); import cydo.protocol : makeUnrecognizedEvent; return makeUnrecognizedEvent("task/notification parse error: " ~ e.msg); }

	TaskNotificationEvent ev;
	ev.task_id     = raw.task_id;
	ev.run_id      = raw.run_id;
	ev.tool_use_id = raw.tool_use_id;
	ev.status      = raw.status;
	ev.output_file = raw.output_file;
	ev.summary     = raw.summary;
	ev.extras = extrasToFragment(collectAllExtras(raw));
	return toJson(ev);
}

unittest
{
	assert(translateClaudeEventInner(`{"type":"system","subtype":"task_notification","task_id":"a2",`
		~ `"run_id":"r","tool_use_id":"toolu_1","status":"completed","uuid":"u","session_id":"s"}`, "claude")
		== `{"type":"task/notification","task_id":"a2","run_id":"r","tool_use_id":"toolu_1","status":"completed"}`);
}

unittest
{
	auto translated = normalizeTaskNotification(
		`{"type":"system","subtype":"task_notification","task_id":"afd84e8c58a6dd51e",`
		~ `"run_id":"0my1wi0xw-177c99c1","description":"Test background WaitUntil",`
		~ `"tool_use_id":"toolu_mock_00001","status":"completed"}`);
	auto event = jsonParse!TaskNotificationEvent(translated);
	assert(!event.extras.json.length, translated);
}

unittest
{
	auto translated = normalizeTaskNotification(
		`{"task_id":"task","status":"completed","usage":{"total_tokens":120,"tool_uses":3,"duration_ms":450,"vendor_usage":7}}`);
	auto event = jsonParse!TaskNotificationEvent(translated);
	assert(event.type == "task/notification");
	assert(event.extras.json == `{"vendor_usage":7}`);
}

/// The Claude Code tools a CyDo session does not get, because each one
/// bypasses or duplicates something CyDo provides.
private string[] disallowedTools(bool allowNativeSubagents, bool allowScheduledWakeups)
{
	string[] tools = [
		// The task list; not TaskOutput and TaskStop, which read and stop
		// background work.
		"TaskCreate", "TaskGet", "TaskList", "TaskUpdate",
		// CyDo has its own modes and its own way to ask the user.
		"EnterPlanMode", "ExitPlanMode", "AskUserQuestion",
		// CyDo places each task in its checkout or worktree; an agent that
		// needs another worktree uses git.
		"EnterWorktree", "ExitWorktree",
	];
	// Claude Code's own sub-agents, and the tools that address them. CyDo
	// neither shows nor manages them; its task system takes their place.
	if (!allowNativeSubagents)
		tools ~= ["Task", "Workflow", "SendMessage", "ListAgents"];
	// A scheduled prompt starts a turn at a later time. Only a session the
	// user converses with stays around for that; a sub-task's process ends
	// with the turn that delivers its result.
	if (!allowScheduledWakeups)
		tools ~= ["CronCreate", "CronDelete", "CronList", "ScheduleWakeup"];
	return tools;
}

unittest
{
	import std.algorithm : canFind;

	auto subTask = disallowedTools(false, false);
	assert(subTask.canFind("Task") && subTask.canFind("SendMessage"));
	assert(subTask.canFind("CronCreate") && subTask.canFind("ScheduleWakeup"));
	assert(subTask.canFind("EnterWorktree"));

	auto interactive = disallowedTools(false, true);
	assert(interactive.canFind("Workflow") && !interactive.canFind("CronCreate"));

	auto nativeSubagents = disallowedTools(true, true);
	assert(!nativeSubagents.canFind("Task") && !nativeSubagents.canFind("SendMessage"));
	assert(nativeSubagents.canFind("TaskCreate") && nativeSubagents.canFind("ExitWorktree"));
}

unittest
{
	@JSONPartial static struct Notice
	{
		string type;
		string severity;
		string subject;
		string body;
		@JSONOptional bool collapsible;
	}

	// Captured from a failed SDK permission hook callback.
	enum warningBody = `PreToolUse: Hook callback cydo-permission-policy failed: the SDK host replied with an error or an invalid answer. onFailure is "block", so this failure counts as a block.`;
	auto warningLine = `{"type":"system","subtype":"informational","level":"warning","tag":"hook_callback_failed","content":`
		~ toJson(warningBody) ~ `,"uuid":"a97d52fb-c64c-4ef0-aa19-49ebdf9f1245","session_id":"39fd6f3a-5760-4194-a440-579b122ec04f"}`;

	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	foreach (level; ["warning", "suggestion", "notice", "info"])
	{
		auto body = level == "warning" ? warningBody : "Claude informational message";
		auto line = level == "warning" ? warningLine
			: `{"type":"system","subtype":"informational","level":"` ~ level
				~ `","content":` ~ toJson(body)
				~ `,"tag":"fixture","uuid":"a97d52fb-c64c-4ef0-aa19-49ebdf9f1245","session_id":"fixture"}`;
		events = [];
		session.translateLiveLine(line);
		assert(events.length == 1, level);
		auto notice = jsonParse!Notice(events[0].translated);
		assert(notice.type == "agent/notice");
		assert(notice.severity == (level == "warning" || level == "suggestion"
			? "warning" : "info"), level);
		assert(notice.subject == (level == "suggestion" ? "Agent suggestion" : "Agent notice"));
		assert(notice.body == body && !notice.collapsible);
	}
}

unittest
{
	import std.exception : collectException;

	auto failure = collectException(translateClaudeEventInner(
		`{"type":"system","subtype":"informational","level":"fatal","content":"Unknown level"}`, "claude"));
	assert(failure && failure.msg == "Unknown Claude informational level: fatal");
}

unittest
{
	@JSONPartial static struct Notice
	{
		string type;
		string severity;
		string subject;
		@JSONOptional string stdout;
		@JSONOptional string stderr;
		@JSONOptional string output;
		@JSONOptional bool collapsible;
	}

	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	// Captured from a SessionStart shell hook that exits with status 1.
	enum failure = `{"type":"system","subtype":"hook_response","hook_id":"ffe5d329-3861-40fd-aeed-a459a8d929d9","hook_name":"SessionStart:startup","hook_event":"SessionStart",`
		~ `"output":"probe-stdout-only","stdout":"probe-stdout-only","stderr":"","exit_code":1,"outcome":"error",`
		~ `"uuid":"71d1e875-fece-49f8-a2e2-0c18135ab330","session_id":"8fe9b540-44dc-4b46-bd83-884a281e4457"}`;
	session.translateLiveLine(failure);
	assert(events.length == 1);
	auto notice = jsonParse!Notice(events[0].translated);
	assert(notice.type == "agent/notice" && notice.severity == "error");
	assert(notice.subject == "SessionStart:startup failed (exit code 1)");
	assert(notice.stdout == "probe-stdout-only" && notice.output == notice.stdout);
	assert(notice.stderr.length == 0 && notice.collapsible);

	enum completedHook = `{"type":"system","subtype":"hook_response","hook_id":"fixture",`
		~ `"hook_name":"SessionStart:startup","hook_event":"SessionStart","output":"hook output",`
		~ `"stdout":"hook output","stderr":"","uuid":"78746a29-b404-4487-97f0-5beefb83d837",`
		~ `"session_id":"fixture","outcome":"`;
	events = [];
	session.translateLiveLine(completedHook ~ `cancelled"}`);
	assert(events.length == 1);
	notice = jsonParse!Notice(events[0].translated);
	assert(notice.type == "agent/notice" && notice.severity == "warning");
	assert(notice.subject == "SessionStart:startup cancelled");
	assert(notice.stdout == "hook output" && notice.output == notice.stdout && notice.collapsible);

	events = [];
	session.translateLiveLine(completedHook ~ `success","exit_code":0}`);
	assert(events.length == 0);
}

unittest
{
	@JSONPartial static struct Notice
	{
		string type;
		string severity;
		string subject;
		@JSONOptional string stdout;
		@JSONOptional string stderr;
		@JSONOptional string output;
		@JSONOptional bool collapsible;
	}

	// The same stdout-only failure in the native session JSONL.
	enum line = `{"type":"attachment","attachment":{"type":"hook_non_blocking_error",`
		~ `"hookName":"SessionStart:startup","hookEvent":"SessionStart","exitCode":1,`
		~ `"stdout":"probe-stdout-only","stderr":"Failed with non-blocking status code: No stderr output",`
		~ `"toolUseID":"3f3f0437-fe88-48f4-a002-671f27d00d62"},"uuid":"2b9d0caf-919c-4c60-8ef4-59c03844e294",`
		~ `"timestamp":"2026-11-22T20:37:01.914Z","sessionId":"8fe9b540-44dc-4b46-bd83-884a281e4457"}`;
	auto events = translateClaudeHistoryEvent(line);
	assert(events.length == 1);
	auto notice = jsonParse!Notice(events[0].translated);
	assert(notice.type == "agent/notice" && notice.severity == "error");
	assert(notice.subject == "SessionStart:startup failed (exit code 1)");
	assert(notice.stdout == "probe-stdout-only" && notice.output.length == 0);
	assert(notice.stderr == "Failed with non-blocking status code: No stderr output" && notice.collapsible);
	// The other failure attachments store subtype-specific detail.
	foreach (fixture; [
		[`{"type":"hook_blocking_error","hookName":"PostToolUse:Bash","hookEvent":"PostToolUse","toolUseID":"toolu_1","blockingError":{"blockingError":"Blocked","command":"check"}}`,
			"error", "PostToolUse:Bash failed", "Blocked"],
		[`{"type":"hook_error_during_execution","hookName":"PreToolUse:Bash","hookEvent":"PreToolUse","toolUseID":"toolu_2","content":"Could not execute"}`,
			"error", "PreToolUse:Bash failed", "Could not execute"],
		[`{"type":"hook_cancelled","hookName":"SessionStart:startup","hookEvent":"SessionStart","toolUseID":"toolu_3","timedOut":true,"timeoutMs":1000}`,
			"warning", "SessionStart:startup cancelled", ""],
	])
	{
		events = translateClaudeHistoryEvent(`{"type":"attachment","attachment":` ~ fixture[0] ~ "}");
		assert(events.length == 1);
		notice = jsonParse!Notice(events[0].translated);
		assert(notice.type == "agent/notice" && notice.severity == fixture[1]);
		assert(notice.subject == fixture[2] && notice.output == fixture[3]);
		assert(notice.stdout.length == 0 && notice.stderr.length == 0 && notice.collapsible);
	}
}

unittest
{
	import cydo.protocol : CommandOutputEvent;

	// SDKLocalCommandOutputMessage has unwrapped content on stdout.
	import std.exception : assertThrown;
	assertThrown(translateClaudeEventInner(
		`{"type":"system","subtype":"local_command_output","uuid":"u","session_id":"s"}`, "claude"));

	enum live = `{"type":"system","subtype":"local_command_output","content":"Voice mode enabled.\nSpeak now.",`
		~ `"uuid":"1c07d4a2-84fc-450a-912e-fc144eba7269","session_id":"fixture"}`;
	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	session.translateLiveLine(live);
	assert(events.length == 1);
	auto output = jsonParse!CommandOutputEvent(events[0].translated);
	assert(output.type == "agent/command_output" && output.text == "Voice mode enabled.\nSpeak now.");
}

unittest
{
	// Captured /usage caveat, output, and SDK assistant echo.
	enum caveat = `{"type":"user","message":{"role":"user","content":"<local-command-caveat>The command below was run directly in Claude Code, not sent to you as a request, and its output goes straight to the user. It's recorded here as context for later messages.</local-command-caveat>"},"isMeta":true,"uuid":"40d4232e-1ff9-49cd-9fc3-3ed5bc1568c6"}`;
	enum body = "Estimated cost:        $0.0000\nTotal duration (API):  0s\nTotal duration (wall):  0s\n"
		~ "Total code changes:    0 lines added, 0 lines removed\n"
		~ "Usage:                 0 input, 0 output, 0 cache read, 0 cache write";
	enum wrapped = "<local-command-stdout>" ~ body ~ "</local-command-stdout>";
	auto output = `{"type":"system","subtype":"local_command","level":"info","content":`
		~ toJson(wrapped) ~ `,"uuid":"c15ff70a-e5cc-49a7-8435-3ae041f95643","commandRun":{"command":"usage","args":""}}`;

	assert(translateClaudeHistoryEvent(caveat).length == 0);
	auto replayed = translateClaudeHistoryEvent(output);
	assert(replayed.length == 1);
	auto command = jsonParse!CommandOutputEvent(replayed[0].translated);
	assert(command.type == "agent/command_output" && command.text == body);

	auto live = `{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":`
		~ toJson(body) ~ `}]}, "local_command_source":` ~ toJson(wrapped)
		~ `,"uuid":"c15ff70a-e5cc-49a7-8435-3ae041f95643"}`;
	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	session.translateLiveLine(caveat);
	assert(events.length == 0);
	session.translateLiveLine(live);
	assert(events.length == 1 && events[0].translated == replayed[0].translated);
}

@("Claude history preserves typed content blocks and hides scalar meta caveats")
unittest
{
	import cydo.protocol : AgentUnrecognizedEvent, ContentBlock, ItemStartedEvent;

	enum caveat = "<local-command-caveat>local output</local-command-caveat>";
	auto caveatBlock = `{"type":"text","text":` ~ toJson(caveat) ~ "}";
	enum image = `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}`;
	enum row = `{"type":"user","uuid":"prompt","isMeta":true,"message":{"role":"user","content":`;

	struct Case
	{
		string content;
		ContentBlock[] blocks;
	}

	foreach (testCase; [
		Case(toJson(caveat)),
		Case(`[` ~ caveatBlock ~ "]", [ContentBlock(type: "text", text: caveat)]),
		Case(`[` ~ caveatBlock ~ "," ~ image ~ `,{"type":"text","text":"queued"}]`, [
			ContentBlock(type: "text", text: caveat),
			ContentBlock(type: "image", data: "AA==", media_type: "image/png"),
			ContentBlock(type: "text", text: "queued"),
		]),
		Case(`"escaped\ntext"`, [ContentBlock(type: "text", text: "escaped\ntext")]),
		Case(`[{"type":"image","source":{"media_type":true,"data":"AA=="}}]`),
		Case(`{"type":"text","text":"wrong content shape"}`),
	])
	{
		auto events = translateClaudeHistoryEvent(row ~ testCase.content ~ "}}");
		assert(events.length == (testCase.blocks.length ? 1 : 0), testCase.content);
		foreach (event; events)
		{
			auto user = jsonParse!ItemStartedEvent(event.translated);
			assert(user.item_type == "user_message" && user.is_meta && user.uuid == "prompt");
			assert(user.content == testCase.blocks, testCase.content);
		}
	}

	foreach (content; [`"\uDC00"`, `[{"type":"text","text":"\uDC00"}]`])
	{
		auto events = translateClaudeHistoryEvent(row ~ content ~ "}}");
		assert(events.length == 1, content);
		auto diagnostic = jsonParse!AgentUnrecognizedEvent(events[0].translated);
		assert(diagnostic.type == "agent/unrecognized", content);
	}
}

unittest
{
	enum expected = "<command-name>example</command-name><command-args>literal prose</command-args>";
	@JSONPartial static struct TextBlock { string text; }
	@JSONPartial static struct UserItem { string item_type; TextBlock[] content; }
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	TranslatedEvent[] live;
	session.onOutput = (TranslatedEvent event) { live ~= event; };
	foreach (content; [
		`"<command-name>example</command-name><command-args>literal prose</command-args>"`,
		`[{"type":"text","text":"<command-name>example</command-name><command-args>literal prose</command-args>"}]`,
	])
	{
		auto line = `{"type":"user","message":{"role":"user","content":` ~ content ~ "}}";
		live = [];
		session.translateLiveLine(line);
		auto history = translateClaudeHistoryEvent(line);
		assert(live.length == 1 && history.length == 1);
		foreach (event; [live[0], history[0]])
		{
			auto user = jsonParse!UserItem(event.translated);
			assert(user.item_type == "user_message");
			assert(user.content.length == 1 && user.content[0].text == expected);
		}
	}
}

unittest
{
	// The SDK strips ANSI, unwraps stdout and stderr, decodes entities once,
	// trims the whole result, and skips a result that becomes empty.
	foreach (fixture; [
		[`{"type":"system","subtype":"local_command","content":"\ufeff <local-command-stdout>\t\u001b[31m&lt;tag&gt; &amp; &amp;lt; &quot;\u001b[0m </local-command-stdout> \r\n"}`,
			"<tag> & &lt; &quot;"],
		[`{"type":"system","subtype":"local_command","content":"<local-command-stderr>\n  Failed: &lt;reason&gt; &amp; retry\t</local-command-stderr>"}`,
			"Failed: <reason> & retry"],
		[`{"type":"system","subtype":"local_command","content":" <local-command-stderr>error &gt;</local-command-stderr> / <local-command-stdout>output &lt;</local-command-stdout> "}`,
			"error > / output <"],
	])
	{
		auto events = translateClaudeHistoryEvent(fixture[0]);
		assert(events.length == 1);
		auto command = jsonParse!CommandOutputEvent(events[0].translated);
		assert(command.type == "agent/command_output" && command.text == fixture[1]);
	}
	assert(translateClaudeHistoryEvent(
		`{"type":"system","subtype":"local_command","content":"<local-command-stderr>\n \t</local-command-stderr>"}`).length == 0);
}

@("Claude stop-hook summaries isolate agent fields from translated heads")
unittest
{
	import std.json : parseJSON;

	enum line = `{"subtype":"stop_hook_summary","item_id":[],"unknown":"native extra","hookCount":1,`
		~ `"hookInfos":[{"command":"hook","durationMs":15.5,"extra":true}],"hookErrors":[{"reason":"error"}],`
		~ `"preventedContinuation":true,"hasOutput":false,"type":"system"}`;
	void verify(TranslatedEvent event)
	{
		assert(event.raw == line);
		assert(translatedEventHead(event.translated).type == "system");
		auto canonical = parseJSON(event.translated);
		assert(canonical.objectNoRef.length == 7);
		assert(canonical["subtype"].str == "stop_hook_summary" && canonical["hookCount"].integer == 1);
		assert(canonical["hookInfos"][0].objectNoRef.length == 2);
		assert(canonical["hookInfos"][0]["command"].str == "hook");
		assert(canonical["hookInfos"][0]["durationMs"].floating == 15.5);
		assert(canonical["hookErrors"][0]["reason"].str == "error");
		assert(canonical["preventedContinuation"].boolean && !canonical["hasOutput"].boolean);
	}
	auto history = translateClaudeHistoryEvent(line);
	assert(history.length == 1 && history[0].ts == AbsTime.init);
	verify(history[0]);

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	session.translateLiveLine(line);
	assert(events.length == 1);
	verify(events[0]);

	foreach (row; [
		`{"type":"system","subtype":"stop_hook_summary","hookInfos":[{"command":"hook","durationMs":15}],"hookCount":1,"preventedContinuation":false}`,
		`{"type":"system","subtype":"stop_hook_summary","hookInfos":[{}]}`,
		`{"type":"system","subtype":"stop_hook_summary","hookInfos":"hook"}`,
	])
	{
		events = null;
		session.translateLiveLine(row);
		history = translateClaudeHistoryEvent(row);
		assert(events.length == 1 && history.length == 1);
		foreach (event; [events[0], history[0]])
		{
			assert(event.raw == row);
			assert(translatedEventHead(event.translated).type == "system");
			assert(parseJSON(event.translated) == parseJSON(row));
		}
	}

	enum large = `{"ignored":18446744073709551616,"hookCount":18446744073709551616,`
		~ `"hookInfos":[{"durationMs":1e400,"extra":18446744073709551616},18446744073709551616,false],"subtype":"stop_hook_summary","type":"system"}`;
	events = null;
	session.translateLiveLine(large);
	history = translateClaudeHistoryEvent(large);
	assert(events.length == 1 && history.length == 1);
	foreach (event; [events[0], history[0]])
	{
		assert(event.raw == large);
		assert(event.translated == `{"type":"system","subtype":"stop_hook_summary",`
			~ `"hookInfos":[{"durationMs":1e400},{},{}],"hookCount":18446744073709551616}`);
		assert(translatedEventHead(event.translated).type == "system");
	}

	enum malformed = `{"type":"system","subtype":"stop_hook_summary","hookCount":1,"hookInfos":{}}`;
	auto diagnostic = translateClaudeHistoryEvent(malformed);
	assert(diagnostic.length == 1 && diagnostic[0].raw == malformed);
	assert(translatedEventHead(diagnostic[0].translated).type == "agent/unrecognized");
}

unittest
{
	import std.datetime.systime : SysTime;

	enum line = `{"type":"assistant","uuid":"1","timestamp":"2026-03-30T14:29:14.993Z",`
		~ `"message":{"id":"X","content":[{"type":"text","text":"hello"}]}}`;
	auto events = translateClaudeHistoryEvent(line);
	assert(events.length > 0);
	auto expected = SysTime.fromISOExtString("2026-03-30T14:29:14.993Z").stdTime;
	foreach (event; events)
		assert(event.ts.stdTime == expected);
}

unittest
{
	import std.exception : assertThrown;

	assertThrown(translateClaudeHistoryEvent(`{"type":"assistant","uuid":"1","timestamp":"bogus",`
		~ `"message":{"id":"X","content":[{"type":"text","text":"hello"}]}}`));
}

unittest
{
	foreach (subtype; ["api_error", "turn_duration", "task_progress", "thinking_tokens"])
	{
		auto line = `{"type":"system","subtype":"` ~ subtype ~ `"}`;
		assert(translateClaudeHistoryEvent(line).length == 0);
	}
}

unittest
{
	import cydo.protocol : makeUnrecognizedEvent;

	auto translated = translateClaudeHistoryEvent(
		`{"type":"system","subtype":"cydo-test-unknown-system-subtype"}`);
	assert(translated.length == 1);
	assert(translated[0].translated
		== makeUnrecognizedEvent("unknown system subtype: cydo-test-unknown-system-subtype"));
}

version (unittest)
{
	private enum metaTestSessionId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	private enum metaTestUser = `{"type":"user","parentUuid":null,"isSidechain":false,"userType":"external",`
		~ `"sessionId":"` ~ metaTestSessionId ~ `","version":"2.1.292",`;
	private enum metaTestHello = metaTestUser
		~ `"cwd":"/some/project","message":{"role":"user","content":"hello"}}`;
	private enum metaTestAutoTitle = `{"type":"ai-title","aiTitle":"generated title","sessionId":"`
		~ metaTestSessionId ~ `"}`;
	private enum metaTestRename = `{"type":"custom-title","customTitle":"renamed","sessionId":"`
		~ metaTestSessionId ~ `"}`;

	private string[] metaTestPadding()
	{
		import std.array : array, replicate;
		import std.range : repeat;

		auto row = `{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"`
			~ "x".replicate(2048) ~ `"}]}}`;
		return row.repeat(60).array;
	}

	private SessionMeta readTestSessionMeta(string[] lines...)
	{
		import std.array : join;
		import std.file : remove, tempDir, write;
		import std.path : buildPath;

		auto scratch = TestDir("cl");
		auto path = buildPath(scratch.path, "meta.jsonl");
		write(path, lines.join("\n") ~ "\n");

		DiscoveredSession session;
		session.sessionId = metaTestSessionId;
		session.exactHistoryPath = path;
		return (new ClaudeCodeAgent()).readSessionMeta(session);
	}
}

// Skip the bookkeeping records Claude writes before the first message.
unittest
{
	auto meta = readTestSessionMeta(
		`{"type":"mode","mode":"normal"}`,
		`{"type":"permission-mode","permissionMode":"default"}`,
		`{"type":"file-history-snapshot","snapshot":{}}`,
		`{"type":"queue-operation","operation":"enqueue"}`,
		metaTestHello,
		`{"type":"assistant","cwd":"/some/project","message":{"role":"assistant","content":[]}}`);
	assert(meta.projectPath == "/some/project");
	assert(meta.title == "hello");
	assert(meta.hasMessages);
}

@("Claude session metadata ignores a nested user row")
unittest
{
	auto meta = readTestSessionMeta(
		`{"data":{"type":"user"},"type":"progress","cwd":"/decoy","message":{"content":"decoy"}}`,
		metaTestHello);
	assert(meta.title == "hello");
	assert(meta.projectPath == "/some/project");
}

@("Claude session metadata accepts a spaced user type")
unittest
{
	auto meta = readTestSessionMeta(
		`{"type" : "user","cwd":"/some/project","message":{"role":"user","content":"hello"}}`);
	assert(meta.title == "hello");
	assert(meta.projectPath == "/some/project");
}

// A later working directory does not change the session's starting directory.
unittest
{
	auto meta = readTestSessionMeta(
		metaTestHello,
		metaTestUser ~ `"cwd":"/some/project/sub","message":{"role":"user","content":"next"}}`,
		`{"type":"assistant","cwd":"/some/project/sub","message":{"role":"assistant","content":[]}}`);
	assert(meta.projectPath == "/some/project");
}

// Only the user record supplying the title supplies the project path.
unittest
{
	auto meta = readTestSessionMeta(
		`{"type":"system","subtype":"local_command","cwd":"/command"}`,
		metaTestUser ~ `"cwd":"/tool","message":{"role":"user","content":[{"type":"tool_result",`
			~ `"tool_use_id":"toolu_test","content":"result"}]}}`,
		metaTestHello);
	assert(meta.title == "hello");
	assert(meta.projectPath == "/some/project");
}

unittest
{
	auto meta = readTestSessionMeta(metaTestUser
		~ `"cwd":"/some/project","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}`);
	assert(meta.projectPath == "/some/project");
	assert(meta.title == "hello");
	assert(meta.hasMessages);
}

@("Claude auto title replaces the first message")
unittest
{
	auto meta = readTestSessionMeta(metaTestHello, metaTestAutoTitle);
	assert(meta.title == "generated title");
	assert(meta.hasMessages);
	assert(meta.projectPath == "/some/project");
}

@("Claude rename takes precedence over a later auto title")
unittest
{
	auto meta = readTestSessionMeta(metaTestHello, metaTestRename, metaTestAutoTitle);
	assert(meta.title == "renamed");
}

@("Latest Claude rename wins in short files and in either read window")
unittest
{
	enum previousRename = `{"type":"custom-title","customTitle":"previous","sessionId":"`
		~ metaTestSessionId ~ `"}`;
	auto padding = metaTestPadding();
	assert(readTestSessionMeta(metaTestHello, previousRename, metaTestRename).title == "renamed");
	assert(readTestSessionMeta([metaTestHello, previousRename, metaTestRename] ~ padding).title
		== "renamed");
	assert(readTestSessionMeta([metaTestHello] ~ padding ~ [previousRename, metaTestRename]).title
		== "renamed");
}

@("Empty Claude rename falls back to the auto title")
unittest
{
	auto meta = readTestSessionMeta(metaTestHello, metaTestAutoTitle,
		`{"type":"custom-title","customTitle":"","sessionId":"` ~ metaTestSessionId ~ `"}`);
	assert(meta.title == "generated title");
}

@("Claude reads titles within either metadata window")
unittest
{
	auto padding = metaTestPadding();
	assert(readTestSessionMeta([metaTestHello, metaTestAutoTitle] ~ padding).title
		== "generated title");
	assert(readTestSessionMeta([metaTestHello] ~ padding ~ metaTestAutoTitle).title
		== "generated title");
}

@("Claude ignores titles between the metadata windows")
unittest
{
	auto padding = metaTestPadding();
	assert(readTestSessionMeta([metaTestHello] ~ padding ~ metaTestAutoTitle ~ padding).title
		== "hello");
}

@("Claude head rename takes precedence over a tail auto title")
unittest
{
	auto meta = readTestSessionMeta([metaTestHello, metaTestRename] ~ metaTestPadding()
		~ metaTestAutoTitle);
	assert(meta.title == "renamed");
}

@("Claude tail lookup skips malformed rows")
unittest
{
	auto meta = readTestSessionMeta([metaTestHello] ~ metaTestPadding()
		~ [metaTestRename, `{"type":`]);
	assert(meta.title == "renamed");
}

@("A Claude title alone does not make a session importable")
unittest
{
	auto meta = readTestSessionMeta(metaTestAutoTitle,
		`{"type":"file-history-snapshot","snapshot":{}}`);
	// Discovery filters ghosts using the explicit message flag.
	assert(!meta.hasMessages);
	assert(meta.projectPath == "");
}

unittest
{
	auto meta = readTestSessionMeta(
		`{"type":"system","subtype":"init","cwd":"/x"}`,
		metaTestUser ~ `"message":{"role":"user","content":"hello"}}`);
	assert(!meta.hasMessages);
	assert(meta.projectPath == "");
}

unittest
{
	import std.array : array;
	import std.range : repeat;

	auto lines = `{"type":"ai-title","aiTitle":"generated title"}`.repeat(60).array;
	auto meta = readTestSessionMeta(lines ~ metaTestHello);
	assert(!meta.hasMessages);
}


@("Interleaved Claude history replays keep their own turn stops")
unittest
{
	import std.format : format;

	auto agent = new ClaudeCodeAgent();
	enum aFirst = `{"type":"assistant","uuid":"a-first","message":{"id":"A","content":[{"type":"text","text":"A first"}]}}`;
	enum aLast = `{"type":"assistant","uuid":"a-last","message":{"id":"A","content":[{"type":"text","text":"A last"}]}}`;
	enum bOnly = `{"type":"assistant","uuid":"b-only","message":{"id":"B","content":[{"type":"text","text":"B only"}]}}`;

	string[] stops(TranslatedEvent[] events)
	{
		string[] result;
		foreach (event; events)
		{
			@JSONPartial static struct Probe
			{
				string type;
				@JSONOptional string uuid;
			}
			auto probe = jsonParse!Probe(event.translated);
			if (probe.type == "turn/stop")
				result ~= format!"%s:%s"(probe.uuid, event.sourceLine);
		}
		return result;
	}

	auto replayA = agent.createHistoryReplay();
	auto a = replayA.translateHistoryLine(aFirst, 1);
	auto replayB = agent.createHistoryReplay();
	auto b = replayB.translateHistoryLine(bOnly, 1);
	a ~= replayA.translateHistoryLine(aLast, 2);
	b ~= replayB.finishHistoryReplay();
	a ~= replayA.finishHistoryReplay();

	auto aStops = stops(a);
	auto bStops = stops(b);
	assert(aStops == ["A:2"] && bStops == ["B:1"],
		format!"expected A replay [A:2] and B replay [B:1], got A=%s B=%s"(aStops, bStops));
}

@("Claude live stop counts stream blocks, including trailing empty text")
unittest
{
	import std.algorithm : canFind;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] stops;
	session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"type":"turn/stop"`))
			stops ~= event.translated;
	};
	foreach (id; ["M1", "M2"])
	{
		session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"` ~ id ~ `"}}}`);
		if (id == "M1")
		{
			session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}`);
			session.translateLiveLine(`{"type":"assistant","uuid":"record","message":{"id":"` ~ id ~ `","content":[{"type":"text","text":"hello"}]}}`);
			session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_stop","index":0}}`);
			session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}}`);
			session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_stop","index":1}}`);
		}
		session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_stop"}}`);
	}
	assert(stops.length == 2);
	assert(stops[0].canFind(`"uuid":"M1"`));
	assert(stops[1].canFind(`"uuid":"M2"`));
	assert(stops[0].canFind(`"api_block_count":2`) && stops[1].canFind(`"api_block_count":0`),
		"live stops must carry both a two-block count and a zero-block count");

	auto orphan = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(orphan);
	bool rejected;
	try orphan.translateLiveLine(`{"type":"stream_event","event":{"type":"message_stop"}}`);
	catch (ClaudeHistoryError) rejected = true;
	assert(rejected);
}

unittest
{
	auto agent = new ClaudeCodeAgent();
	auto content =
		`{"type":"assistant","uuid":"a1","message":{"id":"X"}}` ~ "\n" ~
		`{"type":"user","uuid":"result","message":{"content":[{"type":"tool_result","content":"ok"}]}}` ~ "\n" ~
		`{"type":"assistant","uuid":"a2","message":{"id":"X"}}`;
	auto boundaries = agent.extractPersistedHistoryBoundaries(content);
	assert(boundaries.length == 2);
	assert(boundaries[0].anchor == "X" && boundaries[0].sourceLine == 1);
	assert(boundaries[1].anchor == "X" && boundaries[1].sourceLine == 3);
	assert(agent.extractPersistedHistoryBoundaries(
		`{"type":"assistant","isSidechain":true,"message":{"id":"side"}}` ~ "\n" ~
		`{"type":"assistant","parent_tool_use_id":"tool","message":{"id":"child"}}` ~ "\n" ~
		`{"type":"assistant","isApiErrorMessage":true,"message":{"id":"error"}}`).length == 0);
	auto synthetic = agent.extractPersistedHistoryBoundaries(
		`{"type":"assistant","uuid":"placeholder","isApiErrorMessage":false,"message":{"id":"synthetic-id","model":"<synthetic>"}}`);
	assert(synthetic.length == 1 && synthetic[0].anchor == "synthetic-id");
	bool rejected;
	try agent.extractPersistedHistoryBoundaries(`{"type":"assistant","uuid":"missing","message":{}}`);
	catch (ClaudeHistoryError) rejected = true;
	assert(rejected);
}

unittest
{
	auto agent = new ClaudeCodeAgent();
	auto assistant = `{"type":"assistant","uuid":"record","message":{"id":"X"}}`;
	assert(agent.forkIdMatchesLine(assistant, 1, "X"));
	assert(!agent.forkIdMatchesLine(assistant, 1, "record"));
	assert(agent.forkIdMatchesLine(`{"type":"user","uuid":"user","message":{"content":"hello"}}`, 2, "user"));
	assert(!agent.forkIdMatchesLine(`{"type":"user","uuid":"result","message":{"content":"\\\"id\\\":\\\"X\\\""}}`, 3, "X"));
	assert(agent.forkIdMatchesLine(`{"type":"queue-operation","operation":"enqueue"}`, 4, "enqueue-4"));
	assert(!agent.forkIdMatchesLine(assistant, 5, "line:5"));
	assert(agent.forkIdMatchesLine(`{"type":"user","message":{"content":"hi"}}`, 5, "line:5"));
}

@("Claude progress rows ignore nested message identities")
unittest
{
	auto agent = new ClaudeCodeAgent();
	enum progress = `{"data":{"message":{"type":"assistant","id":"nested-id","uuid":"nested-uuid","message":{"id":"nested-id"}}},`
		~ `"type":"progress","uuid":"progress-uuid"}`;
	assert(agent.extractPersistedHistoryBoundaries(progress).length == 0);
	assert(!agent.isForkableLine(progress));
	assert(!agent.isHistoryPrompt(progress));
	assert(!agent.forkIdMatchesLine(progress, 1, "nested-uuid"));
	assert(!agent.forkIdMatchesLine(progress, 1, "nested-id"));

	enum userProgress = `{"data":{"message":{"type":"user","uuid":"nested-user",`
		~ `"message":{"role":"user","content":"hello"}}},"type":"progress","uuid":"progress-user"}`;
	assert(!agent.isHistoryPrompt(userProgress));
	assert(!agent.isForkableLine(userProgress));
	assert(!agent.forkIdMatchesLine(userProgress, 1, "nested-user"));
	assert(agent.extractPersistedHistoryBoundaries(userProgress).length == 0);
}

@("Claude persists an agent turn for a Grep pattern containing queue-operation")
unittest
{
	auto agent = new ClaudeCodeAgent();
	enum grep = `{"type":"assistant","uuid":"grep-record","message":{"id":"grep-message","content":[`
		~ `{"type":"tool_use","id":"grep-tool","name":"Grep","input":{"pattern":"queue-operation"}}]}}`;
	auto boundaries = agent.extractPersistedHistoryBoundaries(grep);
	assert(boundaries.length == 1);
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.agent_turn);
	assert(boundaries[0].anchor == "grep-message");
}

version (unittest)
package(cydo) string[] claudeHistoryAgreementFixture(string toolInputType)
{
	return [
		`{"type":"assistant","isSidechain":true,"message":{"id":"X","content":[{"type":"text","text":"detached"}]}}`,
		`{"type":"assistant","parent_tool_use_id":"t","message":{"id":"X","content":[{"type":"text","text":"nested"}]}}`,
		`{"type":"assistant","isApiErrorMessage":true,"message":{"id":"X","content":[{"type":"text","text":"error"}]}}`,
		`{"type":"assistant","uuid":"head","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"tool_use","id":"t","name":"Read","input":{}}]}}`,
		`{"type":"user","parent_tool_use_id":"t","uuid":"nested-prompt","message":{"content":"nested prompt"}}`,
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"image"}]}}`,
		`{"type":"user","isMeta":true,"turnCompanion":true,"uuid":"companion","message":{"content":"[Image: original 2x2]"}}`,
		`{"type":"system","subtype":"informational","level":"info","content":"Fixture notice"}`,
		`{"type":"system","subtype":"scheduled_task_fire"}`,
		`{"type":"api-request-blob"}`,
		`{"type":"assistant","uuid":"tail","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"tool_use","id":"u","name":"Write","input":{"type":"`
			~ toolInputType ~ `"}}]}}`,
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u","content":"image"}]}}`,
		`{"type":"user","isMeta":true,"turnCompanion":true,"message":{"content":"[Image: original 3x3]"}}`,
		`{"type":"assistant","isApiErrorMessage":true,"message":{"id":"X","content":[{"type":"text","text":"error"}]}}`,
		`{"type":"assistant","parent_tool_use_id":"t","message":{"id":"X","content":[{"type":"text","text":"nested"}]}}`,
		`{"type":"assistant","isSidechain":true,"message":{"id":"X","content":[{"type":"text","text":"detached"}]}}`,
	];
}

@("Claude history boundary scan preserves Unicode separators inside JSON strings")
unittest
{
	import std.conv : to;
	import std.format : format;
	import std.json : parseJSON;

	auto agent = new ClaudeCodeAgent();
	enum control = `{"type":"user","uuid":"next","message":{"content":"next"}}`;
	auto controlBoundaries = agent.extractPersistedHistoryBoundaries(control ~ "\n");
	assert(controlBoundaries.length == 1 && controlBoundaries[0].sourceLine == 1);

	string[] failures;
	foreach (separator; ['\u2028', '\u2029', '\u0085'])
	{
		auto prompt = "before" ~ separator.to!string ~ "after";
		auto row = `{"type":"user","uuid":"prompt","message":{"content":"`
			~ prompt ~ `"}}`;
		assert(parseJSON(row)["message"]["content"].str == prompt);

		auto boundaries = agent.extractPersistedHistoryBoundaries(row ~ "\n" ~ control ~ "\n");
		string[] actual;
		foreach (boundary; boundaries)
			actual ~= format!"%s@%d"(boundary.anchor, boundary.sourceLine);
		if (actual != ["prompt@1", "next@2"])
			failures ~= format!"U+%04X: got %s"(cast(uint) separator, actual);
	}
	assert(failures.length == 0,
		format!"Expected [prompt@1, next@2] for each separator; %s"(failures));
}

@("Claude replay, extracted boundaries and cuts agree on root message members")
unittest
{
	import std.array : join;

	auto agent = new ClaudeCodeAgent();
	foreach (toolInputType; ["ordinary", "user", "queue-operation"])
	{
		auto rows = claudeHistoryAgreementFixture(toolInputType);
		auto replaySession = agent.createHistoryReplay();
		auto boundaries = agent.extractPersistedHistoryBoundaries(rows.join("\n"));
		assert(boundaries.length == 2);
		int[] matchingLines;
		TranslatedEvent[] replay;
		foreach (i, row; rows)
		{
			auto line = cast(int) i + 1;
			if (agent.forkIdMatchesLine(row, line, "X"))
				matchingLines ~= line;
			replay ~= replaySession.translateHistoryLine(row, line);
		}
		replay ~= replaySession.finishHistoryReplay();
		assert(matchingLines == [4, 11]);
		foreach (i, boundary; boundaries)
		{
			assert(boundary.kind == PersistedHistoryBoundaryKind.agent_turn);
			assert(boundary.anchor == "X" && boundary.sourceLine == matchingLines[i]);
		}
		int[] stopLines;
		string[] replayedMembers;
		foreach (event; replay)
		{
			@JSONPartial static struct Probe
			{
				string type;
				@JSONOptional string uuid;
				@JSONOptional string item_type;
				@JSONOptional string parent_tool_use_id;
			}
			auto p = jsonParse!Probe(event.translated);
			assert(event.raw != rows[0] && event.raw != rows[$ - 1]);
			if (p.type == "item/started" && p.item_type == "tool_use"
				&& p.parent_tool_use_id.length == 0)
				replayedMembers ~= event.raw;
			if (p.type == "turn/stop" && p.parent_tool_use_id.length == 0)
			{
				assert(p.uuid == boundaries[$ - 1].anchor);
				assert(event.raw == rows[10]);
				stopLines ~= event.sourceLine;
			}
		}
		assert(stopLines == [boundaries[$ - 1].sourceLine]);
		assert(replayedMembers == [rows[3], rows[10]]);
		import std.exception : assertThrown;
		replaySession = agent.createHistoryReplay();
		replaySession.translateHistoryLine(rows[3], 1);
		replaySession.translateHistoryLine(rows[13], 2); // root API error ends the attempt
		assertThrown!ClaudeHistoryError(replaySession.translateHistoryLine(rows[10], 3));
	}
}

@("Claude history traversal projects physical API block indexes")
unittest
{
	import std.array : join;
	auto agent = new ClaudeCodeAgent();
	auto rows = claudeHistoryAgreementFixture("ordinary");
	int[] firstIndexes, lastIndexes;
	agent.visitPersistedHistoryRows([rows[3], rows[10],
		`{"type":"assistant","message":{"id":"older"}}`].join("\n"), 0,
		(boundary, first, last, joined) { firstIndexes ~= first; lastIndexes ~= last; });
	assert(firstIndexes == [0, 1, -1] && lastIndexes == firstIndexes);

	// Pinned CLI captures: cap-edge (signature-only thinking),
	// cap-int-between, and cap-int-mid.
	firstIndexes = lastIndexes = null;
	agent.visitPersistedHistoryRows([
		`{"type":"assistant","apiBlockIndex":3,"message":{"id":"signature","content":[{"type":"thinking","signature":"sig"}]}}`,
		`{"type":"assistant","apiBlockIndex":0,"message":{"id":"between","content":[{"type":"text","text":"done"}]}}`,
		`{"type":"assistant","apiBlockIndex":0,"message":{"id":"mid","content":[{"type":"text","text":"done"}]}}`,
		`{"type":"assistant","apiBlockIndex":1,"message":{"id":"mid","content":[{"type":"text","text":"interrupted"}]}}`,
		`{"type":"assistant","apiBlockIndex":0,"message":{"id":"packed","content":[{"type":"thinking"},{"type":"text","text":"done"}]}}`,
	].join("\n"), 0, (boundary, first, last, joined) { firstIndexes ~= first; lastIndexes ~= last; });
	assert(firstIndexes == [3, 0, 0, 1, 0]);
	assert(lastIndexes == [3, 0, 0, 1, 1]);
}

@("Claude mirrored persisted prompts require a UUID")
unittest
{
	import std.exception : assertThrown;

	auto agent = new ClaudeCodeAgent();
	assertThrown(agent.visitPersistedHistoryRows([
		`{"type":"user","message":{"content":"hello"}}`,
	], 0, (boundary, first, last, joined) { assert(0, "unexpected boundary"); }));
}

@("Claude mirrored persisted rows expose UUID boundaries without line numbers")
unittest
{
	auto agent = new ClaudeCodeAgent();
	PersistedHistoryBoundary[] boundaries;
	agent.visitPersistedHistoryRows([
		`{"type":"queue-operation","operation":"enqueue"}`,
		`{"type":"user","uuid":"prompt-uuid","message":{"content":"hello"}}`,
		`{"type":"queue-operation","operation":"enqueue"}`,
	], 0, (boundary, first, last, joined) { boundaries ~= boundary; });

	assert(boundaries.length == 1);
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.user);
	assert(boundaries[0].anchor == "prompt-uuid");
	assert(boundaries[0].sourceLine == 0);
}

@("Claude numbered persisted rows use physical lines for fallback anchors")
unittest
{
	auto agent = new ClaudeCodeAgent();
	PersistedHistoryBoundary[] boundaries;
	agent.visitPersistedHistoryRows([
		`{"type":"user","message":{"content":"hello"}}`,
		`{"type":"queue-operation","operation":"enqueue"}`,
	], 7, (boundary, first, last, joined) { boundaries ~= boundary; });

	assert(boundaries.length == 2);
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.user);
	assert(boundaries[0].anchor == "line:7" && boundaries[0].sourceLine == 7);
	assert(boundaries[1].kind == PersistedHistoryBoundaryKind.provisional_user);
	assert(boundaries[1].anchor == "enqueue-8" && boundaries[1].sourceLine == 8);
}

@("Claude replay closes the open message at every queue operation")
unittest
{
	import std.array : join;
	import std.format : format;

	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string uuid;
	}

	auto agent = new ClaudeCodeAgent();
	auto rows = claudeHistoryAgreementFixture("ordinary");
	string[] mismatches;
	foreach (operation; ["enqueue", "dequeue", "remove", "popAll"])
	{
		auto replay = agent.createHistoryReplay();
		replay.translateHistoryLine(rows[3], 1);
		replay.translateHistoryLine(rows[5], 2);
		auto closed = replay.translateHistoryLine(
			format!`{"type":"queue-operation","operation":"%s","content":"queued"}`(operation), 3);
		auto next = replay.translateHistoryLine(
			`{"type":"assistant","apiBlockIndex":0,"message":{"id":"Y","content":[{"type":"text","text":"next"}]}}`, 4);
		bool closedX;
		if (closed.length == 1)
		{
			auto event = jsonParse!Event(closed[0].translated);
			closedX = event.type == "turn/stop" && event.uuid == "X" && closed[0].sourceLine == 1;
		}
		bool lateStop;
		foreach (entry; next)
		{
			auto event = jsonParse!Event(entry.translated);
			lateStop |= event.type == "turn/stop" && event.uuid == "X";
		}
		if (!closedX || lateStop)
			mismatches ~= format!"%s: queue returned %s events, stopped X at line 1: %s, stopped X at Y: %s"(
				operation, closed.length, closedX, lateStop);
	}
	assert(mismatches.length == 0, mismatches.join("\n"));
}

@("Claude replay rejects a message that reappears after a queue operation")
unittest
{
	import std.exception : assertThrown;

	auto replay = (new ClaudeCodeAgent()).createHistoryReplay();
	auto rows = claudeHistoryAgreementFixture("ordinary");
	replay.translateHistoryLine(rows[3], 1);
	replay.translateHistoryLine(`{"type":"queue-operation","operation":"enqueue","content":"queued"}`, 2);
	assertThrown!ClaudeHistoryError(replay.translateHistoryLine(rows[10], 3));
}

@("Claude replay keeps an unindexed message open across queue rows")
unittest
{
	import std.algorithm : countUntil;

	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string uuid;
	}

	enum text = `{"type":"assistant","uuid":"head","message":{"id":"X","content":[{"type":"text","text":"first"}]}}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"queued"}`;
	enum remove = `{"type":"queue-operation","operation":"remove"}`;
	enum popAll = `{"type":"queue/operation","operation":"popAll","content":"queued"}`;
	enum progress = `{"type":"progress","uuid":"progress","parentUuid":"head","data":{"type":"bash_progress"}}`;
	enum tool = `{"type":"assistant","uuid":"tool","parentUuid":"head","message":{"id":"X","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{}}]}}`;
	enum toolAfterProgress = `{"type":"assistant","uuid":"tool","parentUuid":"progress","message":{"id":"X","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{}}]}}`;
	enum result = `{"type":"user","uuid":"result","parentUuid":"tool","message":{"content":[{"type":"tool_result","tool_use_id":"tool-1","content":"ok"}]}}`;
	enum next = `{"type":"assistant","uuid":"next","parentUuid":"result","message":{"id":"Y","content":[{"type":"text","text":"next"}]}}`;

	auto agent = new ClaudeCodeAgent();
	foreach (rows; [[text, enqueue, tool, remove, result, next],
		[text, enqueue, remove, tool, result, next],
		[text, progress, enqueue, toolAfterProgress, remove, result, next],
		[text, enqueue, tool, popAll, result, next]])
	{
		auto replay = agent.createHistoryReplay();
		foreach (i, row; rows)
		{
			auto line = cast(int) i + 1;
			int[] stops;
			foreach (entry; replay.translateHistoryLine(row, line))
			{
				auto event = jsonParse!Event(entry.translated);
				if (event.type == "turn/stop")
				{
					assert(event.uuid == "X");
					stops ~= entry.sourceLine;
				}
			}
			// The turn stops at `next`, attributed to the message's last block.
			assert(stops == (row == next ? [cast(int) rows.countUntil!(r => r.startsWith(`{"type":"assistant","uuid":"tool"`)) + 1] : null), row);
		}
	}
}

@("Claude replay rejects an unindexed message that reappears after a queue row and a prompt")
unittest
{
	import std.exception : collectException;

	auto replay = (new ClaudeCodeAgent()).createHistoryReplay();
	replay.translateHistoryLine(
		`{"type":"assistant","uuid":"head","message":{"id":"X","content":[{"type":"text","text":"first"}]}}`, 1);
	auto queued = replay.translateHistoryLine(
		`{"type":"queue-operation","operation":"enqueue","content":"queued"}`, 2);
	assert(queued.length == 0, "enqueue must leave the unindexed message open");
	replay.translateHistoryLine(
		`{"type":"user","uuid":"prompt","parentUuid":"head","message":{"content":"new prompt"}}`, 3);
	auto error = collectException!ClaudeHistoryError(replay.translateHistoryLine(
		`{"type":"assistant","uuid":"tail","parentUuid":"prompt","message":{"id":"X","content":[{"type":"text","text":"repeated"}]}}`, 4));
	assert(error !is null && error.field == "message.id" && error.physicalLine.get == 4);
}

@("Claude interrupted replies agree live and on replay")
unittest
{
	import std.algorithm : filter;
	import std.array : array;

	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string item_id;
		@JSONOptional string item_type;
		@JSONOptional string text;
		@JSONOptional string content;
		@JSONOptional string parent_tool_use_id;
		@JSONOptional string uuid;
		@JSONOptional int api_block_count = -1;
	}

	string[2][] project(TranslatedEvent[] events, bool live)
	{
		string[2][] ordered;
		size_t[string] active;
		foreach (entry; events)
		{
			@JSONPartial static struct EventType { string type; }
			auto type = jsonParse!EventType(entry.translated).type;
			switch (type)
			{
				case "item/started":
					auto item = jsonParse!Event(entry.translated);
					if (item.parent_tool_use_id.length || item.item_type == "user_message")
						break;
					active[item.item_id] = ordered.length;
					ordered ~= [item.item_type, item.item_type == "tool_use" ? item.item_id : item.text];
					break;
				case "item/delta":
					auto delta = jsonParse!Event(entry.translated);
					if (auto index = delta.item_id in active)
						ordered[*index][1] ~= delta.content;
					break;
				case "item/abandoned":
					auto abandoned = jsonParse!Event(entry.translated);
					ordered[active[abandoned.item_id]] = [null, null];
					break;
				case "turn/stop":
					auto stop = jsonParse!Event(entry.translated);
					if (stop.parent_tool_use_id.length)
						break;
					if (!live || stop.api_block_count > 0)
						ordered ~= ["turn/stop", stop.uuid];
					active = null;
					break;
				default:
					break;
			}
		}
		return ordered.filter!(entry => entry[0] !is null).array;
	}

	string row(string id, string blocks)
	{
		return `{"type":"assistant","uuid":` ~ toJson("row-" ~ id)
			~ `,"apiBlockIndex":0,"message":{"id":` ~ toJson(id) ~ `,"content":[` ~ blocks ~ "]}}";
	}

	void expectAgreement(ClaudeLiveReplyTest test, string[] rows, string[2][] expected)
	{
		auto replaySession = (new ClaudeCodeAgent()).createHistoryReplay();
		TranslatedEvent[] replay;
		foreach (i, entry; rows)
			replay ~= replaySession.translateHistoryLine(entry, cast(int) i + 1);
		replay ~= replaySession.translateHistoryLine(`{"type":"result"}`, cast(int) rows.length + 1);
		replay ~= replaySession.finishHistoryReplay();
		auto persisted = project(replay, false);
		assert(persisted == expected, format!"Replay expected %s, got %s"(expected, persisted));
		auto live = project(test.events, true);
		assert(live == persisted, format!"Live expected %s, got %s"(persisted, live));
		test.events = null;
	}

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);
	enum thinking = ClaudeLiveReplyTest.interruptedThinking;
	enum text = `{"type":"text","text":"fallback-text-answer"}`;
	enum answer = `{"type":"text","text":"fallback-thinking-answer"}`;
	enum tool = `{"type":"tool_use","id":"toolu_mock_00003","name":"Bash","input":{"command":"echo fallback-tool-ran"}}`;
	enum toolResult = `{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_mock_00003","content":"fallback-tool-ran"}]}}`;
	enum afterTool = `{"type":"text","text":"streamed-after-tool"}`;
	enum thinkingText = "Completed thinking before disconnect.";
	enum retry = `{"type":"system","subtype":"api_retry","attempt":1,"max_retries":10,"error_status":null,"error":"unknown"}`;

	// Stdout L8–L21 and the persisted text fallback.
	test.cutTextStream("msg_mock_00001");
	test.session.translateLiveLine(retry);
	test.cutTextStream("msg_mock_00003");
	test.assistant("msg_mock_00004", text);
	test.result("fallback-text-answer");
	expectAgreement(test, [row("msg_mock_00004", text)],
		[["text", "fallback-text-answer"], ["turn/stop", "msg_mock_00004"]]);

	// Stdout L45–L68. The fallback frames are packed into one persisted row.
	test.cutAfterThinking();
	foreach (id; ["msg_mock_00009", "msg_mock_00010"])
	{
		if (id == "msg_mock_00010")
			test.session.translateLiveLine(retry);
		test.startStream(id);
		test.stream(test.textStart);
		test.stream(test.blockStop);
		test.stopWithAbandonedBlocks(id, 0);
	}
	test.assistant("msg_mock_00011", thinking);
	test.assistant("msg_mock_00011", answer);
	test.result("fallback-thinking-answer");
	expectAgreement(test, [row("msg_mock_00008", thinking), row("msg_mock_00011", thinking ~ "," ~ answer)],
		[["thinking", thinkingText], ["turn/stop", "msg_mock_00008"],
		 ["thinking", thinkingText], ["text", "fallback-thinking-answer"], ["turn/stop", "msg_mock_00011"]]);

	// Stdout L92–L115. The fallback tool precedes a normally streamed reply.
	test.cutTextStream("msg_mock_00015");
	test.session.translateLiveLine(retry);
	test.cutTextStream("msg_mock_00016");
	test.assistant("msg_mock_00017", tool);
	test.session.translateLiveLine(toolResult);
	test.startStream("msg_mock_00018");
	test.stream(test.textStart);
	test.stream(`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"streamed-after-tool"}}`);
	test.assistant("msg_mock_00018", afterTool);
	test.stream(test.blockStop);
	test.stream(`{"type":"message_stop"}`);
	test.result("streamed-after-tool");
	expectAgreement(test, [row("msg_mock_00017", tool), toolResult, row("msg_mock_00018", afterTool)],
		[["tool_use", "toolu_mock_00003"], ["turn/stop", "msg_mock_00017"],
		 ["text", "streamed-after-tool"], ["turn/stop", "msg_mock_00018"]]);
}

@("Claude abandoned blocks cap the live block count")
unittest
{
	import cydo.protocol : ItemAbandonedEvent, TurnStopEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);

	// The cut at index 1 preserves the framed thinking block in capture 08.
	test.cutAfterThinking();
	auto partial = test.expect("item/started", "item/delta", "turn/delta", "item/completed",
		"item/started", "item/completed", "item/abandoned", "turn/stop");
	assert(jsonParse!ItemAbandonedEvent(partial[$ - 2].translated).item_id == "cc-block-1");
	auto partialStop = jsonParse!TurnStopEvent(partial[$ - 1].translated);
	assert(partialStop.uuid == "msg_mock_00008" && partialStop.api_block_count == 1);

	test.cutTextStream("msg_mock_00001");
	auto full = test.expect("item/started", "item/delta", "item/completed", "item/abandoned", "turn/stop");
	assert(jsonParse!ItemAbandonedEvent(full[$ - 2].translated).item_id == "cc-block-0");
	auto fullStop = jsonParse!TurnStopEvent(full[$ - 1].translated);
	assert(fullStop.uuid == "msg_mock_00001" && fullStop.api_block_count == 0);

	test.startStream("beyond-end");
	test.stream(test.textStart);
	test.stream(test.blockStop);
	test.stopWithAbandonedBlocks("beyond-end", 5);
	auto beyond = test.expect("item/started", "item/completed", "turn/stop");
	assert(jsonParse!TurnStopEvent(beyond[$ - 1].translated).api_block_count == 1);
}

@("Claude rejects discarding a block with an assistant frame")
unittest
{
	import std.exception : assertThrown;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) killAndAwaitExit(test.session);
	test.startStream("framed");
	test.stream(test.textStart);
	test.assistant("framed", `{"type":"text","text":"persisted"}`);
	test.stream(test.blockStop);
	assertThrown!ClaudeHistoryError(test.stopWithAbandonedBlocks("framed", 0));
}

@("Claude translates the top-level stream event after other fields")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto test = new ClaudeLiveReplyTest();
	scope(exit) endAndAwaitExit(test.session);
	test.startStream("M");
	test.session.translateLiveLine(
		`{"type":"stream_event","note":"decoy \"event\":{}","metadata":{"event":null},"event":`
		~ "\t " ~ `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}`);
	auto batch = test.expect("item/started");
	assert(jsonParse!ItemStartedEvent(batch[0].translated).item_type == "text");
}

@("Claude emits nothing for a missing or non-object stream event")
unittest
{
	auto test = new ClaudeLiveReplyTest();
	scope(exit) endAndAwaitExit(test.session);
	enum start = `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`;
	test.session.translateLiveLine(
		`{"type":"stream_event","metadata":{"event":` ~ start ~ `}}`);
	test.expect();
	test.session.translateLiveLine(
		`{"type":"stream_event","event":[` ~ start ~ `]}`);
	test.expect();
}

@("Claude rejects abandoned blocks naming a different open message")
unittest
{
	import std.exception : assertThrown;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"A"}}}`);
	assertThrown!ClaudeHistoryError(session.translateLiveLine(
		`{"type":"stream_event","event":{"type":"message_stop"},"abandoned_blocks":{"api_message_id":"B","from_block_index":0}}`));
}

@("Claude stdout reports typed errors for orphan blocks and invalid indexes")
unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("true", wrapperPrefix: ["sh", "-c", q"SCRIPT
printf '%s\n' \
	'{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_stop","index":0}}' \
	'{"type":"stream_event","event":{"type":"message_start","message":{"id":"M"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_start","index":-1,"content_block":{"type":"text"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_start","index":100,"content_block":{"type":"text"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_delta","index":-1,"delta":{"type":"text_delta"}}}' \
	'{"type":"stream_event","event":{"type":"content_block_stop","index":1}}'
SCRIPT", "claude-block-index-test"]);
	string[] diagnostics;
	auto report = session.process.onLineHandlerError;
	session.process.onLineHandlerError = (string source, Exception failure) {
		auto error = cast(ClaudeHistoryError) failure;
		assert(source == "stdout" && error !is null);
		assert(error.field == (diagnostics.length < 3 ? "event.type" : "event.index")
			&& error.physicalLine.isNull);
		diagnostics ~= error.msg;
		report(source, error);
	};
	socketManager.loop();

	enum prefix = "Claude ";
	enum suffix = " index is out of range [field event.index]";
	enum orphan = " without message_start [field event.type]";
	assert(diagnostics == [prefix ~ "content_block_start" ~ orphan,
		prefix ~ "content_block_delta" ~ orphan, prefix ~ "content_block_stop" ~ orphan,
		prefix ~ "content_block_start" ~ suffix,
		prefix ~ "content_block_start" ~ suffix, prefix ~ "content_block_delta" ~ suffix,
		prefix ~ "content_block_stop" ~ suffix]);
}

@("Claude rejects message_start while a message is open")
unittest
{
	import std.exception : assertThrown;

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"A"}}}`);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}`);
	assertThrown!ClaudeHistoryError(session.translateLiveLine(
		`{"type":"stream_event","event":{"type":"message_start","message":{"id":"B"}}}`));
}

@("Claude retry after an empty stream keeps both stop counts")
unittest
{
	@JSONPartial static struct Stop
	{
		string type;
		@JSONOptional int api_block_count = -1;
	}

	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	int[] counts;
	session.onOutput = (TranslatedEvent event) {
		auto parsed = jsonParse!Stop(event.translated);
		if (parsed.type == "turn/stop")
			counts ~= parsed.api_block_count;
	};
	// Stream events from cap-start-only-drop, reduced to the translated fields.
	foreach (event; [
		`{"type":"message_start","message":{"id":"msg_mock_00001"}}`,
		`{"type":"message_stop"}`,
		`{"type":"message_start","message":{"id":"msg_mock_00002"}}`,
		`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"retry-first"}}`,
		`{"type":"content_block_stop","index":0}`,
		`{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":20}}`,
		`{"type":"message_stop"}`,
	])
		session.translateLiveLine(`{"type":"stream_event","event":` ~ event ~ "}");
	assert(counts == [0, 1]);
}

version (unittest)
package(cydo) string claudeParentLinkedQueueFixture(string queueType,
	string operation = "enqueue", string content = "queued")
{
	import std.format : format;

	return format!`{"type":"%s","operation":"%s","parent_tool_use_id":"t","content":%s}`(
		queueType, operation, toJson(content));
}

@("Claude replay and extraction treat parent-linked queue rows as root bookkeeping")
unittest
{
	import std.array : join;
	import std.format : format;

	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string uuid;
	}

	auto agent = new ClaudeCodeAgent();
	auto rows = claudeHistoryAgreementFixture("ordinary");
	string[] mismatches;
	foreach (queueType; ["queue-operation", "queue/operation"])
	foreach (operation; ["enqueue", "dequeue", "remove", "popAll"])
	{
		auto replay = agent.createHistoryReplay();
		replay.translateHistoryLine(rows[3], 1);
		replay.translateHistoryLine(rows[5], 2);
		auto closed = replay.translateHistoryLine(
			claudeParentLinkedQueueFixture(queueType, operation), 3);
		auto next = replay.translateHistoryLine(
			`{"type":"assistant","apiBlockIndex":0,"message":{"id":"Y","content":[{"type":"text","text":"next"}]}}`, 4);
		bool closedX;
		if (closed.length == 1)
		{
			auto event = jsonParse!Event(closed[0].translated);
			closedX = event.type == "turn/stop" && event.uuid == "X" && closed[0].sourceLine == 1;
		}
		bool lateStop;
		foreach (entry; next)
		{
			auto event = jsonParse!Event(entry.translated);
			lateStop |= event.type == "turn/stop" && event.uuid == "X";
		}
		if (!closedX || lateStop)
			mismatches ~= format!"%s %s: queue returned %s events, stopped X at line 1: %s, stopped X at Y: %s"(
				queueType, operation, closed.length, closedX, lateStop);
	}
	foreach (queueType; ["queue-operation", "queue/operation"])
	{
		auto boundaries = agent.extractPersistedHistoryBoundaries(
			claudeParentLinkedQueueFixture(queueType), 2);
		if (boundaries.length != 1 || boundaries[0].kind != PersistedHistoryBoundaryKind.provisional_user
			|| boundaries[0].anchor != "enqueue-3" || boundaries[0].sourceLine != 3)
			mismatches ~= queueType ~ ": parent-linked enqueue must extract as enqueue-3";
	}
	assert(mismatches.length == 0, mismatches.join("\n"));
}

version (linux) unittest
{
	import core.stdc.errno : ENOENT;
	import ae.net.asockets : socketManager;

	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;

	// The exec-error report belongs to the wrapped launch, even with no
	// environment, cwd, or bubblewrap settings.
	ResolvedSandbox sandbox;
	auto lease = prepareCommandLaunch(sandbox, "");
	scope (exit) lease.release();
	auto launch = lease.launch;
	enum executable = "/nonexistent/claude";
	AgentSession session = new ClaudeCodeSession(executable, null, launch, null,
		SessionConfig.init, null, null);
	int[] exits;
	Nullable!ExecFailure failureAtExit;
	session.onExit = (int status) {
		exits ~= status;
		failureAtExit = session.execFailure;
	};
	socketManager.loop();

	assert(exits == [127]);
	assert(!failureAtExit.isNull && failureAtExit.get == ExecFailure(executable, ENOENT));
}

@("Claude stream frames leave a complete message open without a history probe")
unittest
{
	import std.algorithm : canFind;
	import std.exception : assertThrown;

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	string[] types;
	session.onOutput = (TranslatedEvent event) {
		@JSONPartial static struct Head { string type; }
		types ~= jsonParse!Head(event.translated).type;
	};
	session.translateLiveLine(`{"type":"assistant","message":{"id":"first","content":[{"type":"text","text":"First"}]}}`);
	auto before = ClaudeCodeAgent.historyRowClassifications;
	types = null;
	assertThrown!ClaudeHistoryError(session.translateLiveLine(
		`{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"decoy"}}}`));
	assert(ClaudeCodeAgent.historyRowClassifications == before && !types.canFind("turn/stop"));
	session.translateLiveLine(`{"type":"assistant","message":{"id":"second","content":[{"type":"text","text":"Second"}]}}`);
	assert(ClaudeCodeAgent.historyRowClassifications == before + 1 && types.canFind("turn/stop"));

	foreach (fields; ["", `,"parent_tool_use_id":"parent"`])
	{
		auto row = ClaudeCodeAgent.parseHistoryRow(`{"type":"stream_event"` ~ fields ~ "}");
		assert(!ClaudeCodeAgent.endsHistoryMessage(row.kind));
	}
}

@("Claude stream variants ignore fields belonging to other variants")
unittest
{
	import cydo.protocol : ItemCompletedEvent, ItemDeltaEvent;

	auto session = new ClaudeCodeSession("true");
	scope (exit) endAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent ev) { events ~= ev; };

	session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"extension"},"index":[]}}`);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}`);
	assert(events.length == 1);
	events = null;

	session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"x"},"index":0,"message":[]}}`);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"content_block_stop","index":0,"delta":[]}}`);

	assert(events.length == 2);
	auto delta = jsonParse!ItemDeltaEvent(events[0].translated);
	assert(delta.type == "item/delta" && delta.item_id == "cc-block-0" && delta.content == "x");
	auto completed = jsonParse!ItemCompletedEvent(events[1].translated);
	assert(completed.type == "item/completed" && completed.item_id == delta.item_id);
}

@("Claude stream variants use default values for omitted fields")
unittest
{
	import std.exception : collectException;

	auto session = new ClaudeCodeSession("true");
	scope (exit) endAndAwaitExit(session);
	string[] events;
	session.onOutput = (TranslatedEvent ev) { events ~= ev.translated; };

	void feed(string event)
	{
		session.translateLiveLine(`{"type":"stream_event","event":` ~ event ~ "}");
	}

	auto failure = collectException!ClaudeHistoryError(feed(`{"type":"message_start"}`));
	assert(failure && failure.msg == "Claude message_start without message.id [field event.message.id]");
	assert(events.length == 0);

	feed(`{"type":"message_start","message":{"id":"omitted"}}`);
	feed(`{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`);
	events = null;

	feed(`{"type":"content_block_start","content_block":{"type":"text"}}`);
	feed(`{"type":"content_block_start","index":1}`);
	feed(`{"type":"content_block_delta","delta":{"type":"text_delta","text":"no index"}}`);
	feed(`{"type":"content_block_delta","index":0}`);
	feed(`{"type":"content_block_stop"}`);
	assert(events == [
		`{"type":"item/started","item_id":"cc-block-0","item_type":"text"}`,
		`{"type":"item/started","item_id":"cc-block-1","item_type":""}`,
		`{"type":"item/delta","item_id":"cc-block-0","delta_type":"text_delta","content":"no index"}`,
		`{"type":"item/delta","item_id":"cc-block-0","delta_type":"text_delta","content":""}`,
		`{"type":"item/completed","item_id":"cc-block-0"}`,
	], toJson(events));
}

@("Claude streams decode ordered and reordered block fields the same way")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	string[] emitted;
	session.onOutput = (TranslatedEvent event) { emitted ~= event.translated; };
	void stream(string event)
	{
		session.translateLiveLine(`{"type":"stream_event","event":` ~ event ~ "}");
	}
	stream(`{"type":"message_start","message":{"id":"test"}}`);
	stream(`{"type":"content_block_start","content_block":{"type":"text","input":{"type":"tool_use"}},"index":"not-a-number"}`);
	stream(`{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null}}`);
	assert(emitted.length == 0);
	stream(`{"type":"content_block_start","content_block":{"type":"text","input":{"type":"tool_use"}},"index":"0"}`);
	assert(emitted.length == 0);
	stream(`{"type":"content_block_start","content_block":{"type":"text","input":{"type":"tool_use"}},"index":0}`);
	stream(`{"type":"content_block_delta","delta":{"type":"text_delta","text":"hello"},"index":0}`);
	stream(`{"type":"content_block_stop","index":0}`);
	assert(emitted.length == 3);
	@JSONPartial static struct Item { string type, item_type, item_id, content; }
	auto started = jsonParse!Item(emitted[0]);
	auto delta = jsonParse!Item(emitted[1]);
	auto completed = jsonParse!Item(emitted[2]);
	assert(started.type == "item/started" && started.item_type == "text");
	assert(delta.type == "item/delta" && delta.content == "hello" && delta.item_id == started.item_id);
	assert(completed.type == "item/completed" && completed.item_id == started.item_id);
	stream(`{"type":"message_stop"}`);
}

@("Claude session metadata skips malformed rows and validates content and cwd")
unittest
{
	auto meta = readTestSessionMeta(`{"type":"user",`,
		`{"type":"user","cwd":"/project","message":{"content":[{"type":"text","text":"first "},{"type":"image"},{"type":"text","text":"second"}]}}`);
	assert(meta.title == "first second" && meta.projectPath == "/project");
	meta = readTestSessionMeta(`{"type":"user","cwd":"/project","message":{"content":42}}`);
	assert(!meta.hasMessages);
	meta = readTestSessionMeta(`{"type":"user","cwd":[],"message":{"content":"bad path"}}`, metaTestHello);
	assert(!meta.hasMessages);
}

@("Claude queue frames close the complete message without a history probe")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	string[] types;
	session.onOutput = (TranslatedEvent event) {
		@JSONPartial static struct Head { string type; }
		types ~= jsonParse!Head(event.translated).type;
	};
	session.translateLiveLine(`{"type":"assistant","message":{"id":"first","content":[{"type":"text","text":"First"}]}}`);
	auto before = ClaudeCodeAgent.historyRowClassifications;
	types = null;
	session.translateLiveLine(`{"type":"queue-operation","operation":"enqueue","content":"queued"}`);
	assert(ClaudeCodeAgent.historyRowClassifications == before);
	assert(types == ["turn/stop", "queue-operation"]);

	foreach (type; ["queue-operation", "queue/operation"])
	{
		foreach (operation; ["enqueue", "dequeue"])
		{
			auto row = ClaudeCodeAgent.parseHistoryRow(
				`{"type":` ~ toJson(type) ~ `,"operation":` ~ toJson(operation) ~ "}");
			assert(row.kind == (operation == "enqueue"
				? ClaudeCodeAgent.HistoryRowKind.enqueue : ClaudeCodeAgent.HistoryRowKind.queue));
		}
	}
}

@("Claude stop hook classification uses the validated fragment kinds")
unittest
{
	enum prefix = `{"type":"system","subtype":"stop_hook_summary","hookInfos":`;
	foreach (input, expected; [
		`"hook"`: `"hook"`,
		`[{"command":"first"},1,[],"hook"]`: `[{"command":"first"},{},{},{}]`,
	])
	{
		@JSONPartial static struct Probe { JSONFragment hookInfos; }
		auto result = translateStopHookSummary(prefix ~ input ~ "}");
		assert(jsonParse!Probe(result).hookInfos.json == expected);
	}
	foreach (input; ["[null]", "{}"])
		assert(translatedEventHead(translateStopHookSummary(prefix ~ input ~ "}")).type == "agent/unrecognized");
}

@("Claude live assistant ignores wire ingest context")
unittest
{
	enum assistant = `{"type":"assistant","message":{"id":"reply","content":[{"type":"text","text":"answer"}]}`;
	string[] translate(string fields)
	{
		auto session = new ClaudeCodeSession("true");
		scope(exit) endAndAwaitExit(session);
		string[] events;
		session.onOutput = (TranslatedEvent event) { events ~= event.translated; };
		session.translateLiveLine(assistant ~ fields ~ "}");
		return events;
	}

	auto baseline = translate("");
	assert(baseline.length > 0 && translatedEventHead(baseline[$ - 1]).type == "turn/delta");
	assert(translate(`,"wire_ingest_context":{"source":"test"}`) == baseline);
}

@("Claude history assistant ignores wire ingest context and data flow metadata")
unittest
{
	enum assistant = `{"type":"assistant","message":{"id":"reply","content":[{"type":"text","text":"answer"}]}`;
	auto baseline = translateClaudeHistoryEvent(assistant ~ "}");
	assert(baseline.length == 3 && translatedEventHead(baseline[$ - 1].translated).type == "turn/stop");

	foreach (fields; [`,"wireIngestContext":{"source":"test"}`, `,"dataFlowOn":true`])
	{
		auto events = translateClaudeHistoryEvent(assistant ~ fields ~ "}");
		assert(events.length == baseline.length, fields);
		foreach (i, event; events)
			assert(event.translated == baseline[i].translated, fields);
	}
}
@("Claude assistant history metadata leaves translated events unchanged")
unittest
{
	void check(string prefix, string metadata)
	{
		auto baseline = translateClaudeHistoryEvent(prefix ~ "}");
		auto events = translateClaudeHistoryEvent(prefix ~ metadata ~ "}");
		assert(events.length > 0 && events.length == baseline.length, metadata);
		assert(translatedEventHead(events[$ - 1].translated).type == "turn/stop", metadata);
		foreach (i, event; events)
		{
			assert("extras" !in parseJSON(event.translated).object, event.translated);
			assert(event.translated == baseline[i].translated, event.translated);
		}
	}

	// Minimized assistant row from the 2.1.348 conversation-outline log.
	check(`{"type":"assistant","timestamp":"2026-12-16T07:19:52.825Z","message":{"id":"msg_mock_00003",`
		~ `"content":[{"type":"tool_use","id":"toolu_mock_00002","name":"Bash",`
		~ `"input":{"command":"echo outline-child","description":"Running command"}}]}`,
		`,"toolLimits":{"tools":["*"]}`);

	// Minimized thinking rows from the 2.1.348 transcript corpus, with
	// thinking text redacted and signatures omitted (12.jsonl:33, 54.jsonl:175).
	check(`{"type":"assistant","timestamp":"2026-12-15T20:36:51.870Z",`
		~ `"message":{"id":"msg_011Ci49rtgMjgZXqdcw7PvxV","content":[{"type":"thinking","thinking":"[redacted]"}]}`,
		`,"staysIfReplyIsCut":true`);
	check(`{"type":"assistant","timestamp":"2026-12-16T07:04:07.808Z",`
		~ `"message":{"id":"msg_011Ci4yhPdDAr6ox29ZtsWvx","content":[{"type":"thinking","thinking":"[redacted]"}]}`,
		`,"heldToConnectors":true`);
}

@("Claude live user recognizes both spellings of the meta flag")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	string[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event.translated; };

	foreach (content; [`"hello"`, `[{"type":"text","text":"hello"}]`])
	{
		events = null;
		enum user = `{"type":"user","uuid":"prompt","message":{"content":`;
		session.translateLiveLine(user ~ content ~ `},"isMeta":true}`);
		session.translateLiveLine(user ~ content ~ `},"is_meta":true}`);
		assert(events.length == 2, content);
		auto item = jsonParse!ItemStartedEvent(events[0]);
		assert(item.item_type == "user_message" && item.is_meta && item.uuid == "prompt");
		assert(item.content.length == 1 && item.content[0].text == "hello");
		assert(events[1] == events[0], content);
	}
}

@("Claude live user hides scalar caveats with either spelling of the meta flag")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	string[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event.translated; };

	enum caveat = `{"type":"user","message":{"content":"<local-command-caveat>local output</local-command-caveat>"}`;
	session.translateLiveLine(caveat ~ `,"isMeta":true}`);
	assert(events.length == 0);
	session.translateLiveLine(caveat ~ `,"is_meta":true}`);
	assert(events.length == 0);
	session.translateLiveLine(caveat ~ `,"is_meta":false}`);
	assert(events.length == 1 && translatedEventHead(events[0]).type == "item/started");
}

@("Claude history ignores stdout-only user meta metadata")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	enum prefix = `{"type":"user","uuid":"prompt","message":{"content":"hello"}`;
	foreach (meta; [`,"is_meta":true`, `,"is_meta":"invalid"`])
	{
		auto raw = prefix ~ meta ~ "}";
		auto row = ClaudeCodeAgent.parseHistoryRow(raw);
		assert(row.kind == ClaudeCodeAgent.HistoryRowKind.prompt && !row.isMeta, raw);
		assert(row.displayDecodeError.length == 0, raw);
		auto events = translateClaudeHistoryEvent(raw);
		assert(events.length == 1, raw);
		auto item = jsonParse!ItemStartedEvent(events[0].translated);
		assert(item.item_type == "user_message" && !item.is_meta && item.uuid == "prompt", raw);
	}
}

@("Claude stdout meta flag spellings preserve complete-only turn boundaries")
unittest
{
	foreach (flag; ["isMeta", "is_meta"])
	{
		auto test = new ClaudeLiveReplyTest;
		scope(exit) endAndAwaitExit(test.session);

		test.assistant("same-api-id", `{"type":"text","text":"first block"}`);
		test.expect("item/started", "item/completed", "turn/delta");
		auto caveat = `{"type":"user","message":{"content":"<local-command-caveat>local output</local-command-caveat>"},`
			~ toJson(flag) ~ ":true}";
		test.session.translateLiveLine(caveat);
		assert(test.events.length == 0,
			flag ~ " emitted " ~ toJson(test.events) ~ " while its caveat was hidden");
		test.assistant("same-api-id", `{"type":"text","text":"next block"}`);
		auto continuation = test.expect("item/started", "item/completed", "turn/delta");
		test.expectText(continuation, "cc-block-1", "text", "next block");
	}
}

@("Claude live malformed tool retry retracts every withdrawn message before rendering")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	@JSONPartial static struct Retraction
	{
		string type;
		string[] uuids;
		Notice notice;
		static struct Notice { string type, severity, subject, body; }
	}

	enum line = `{"type":"user","parent_tool_use_id":null,"session_id":"fixture",`
		~ `"uuid":"00000000-0000-4000-8000-000000000001","timestamp":"2026-11-30T00:00:00.000Z","isSynthetic":true,`
		~ `"retracted_message_uuids":["00000000-0000-4000-8000-000000000002","00000000-0000-4000-8000-000000000003"],`
		~ `"message":{"role":"user","content":"The previous response failed to produce a valid tool call. Please retry the tool call now."}}`;

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	session.translateLiveLine(line);

	assert(events.length == 2);
	auto retraction = jsonParse!Retraction(events[0].translated);
	assert(retraction.type == "turn/retracted");
	assert(retraction.uuids == ["00000000-0000-4000-8000-000000000002",
		"00000000-0000-4000-8000-000000000003"]);
	assert(retraction.notice.type == "cydo/task_diagnostic");
	assert(retraction.notice.severity == "warning");
	assert(retraction.notice.subject == "Response withdrawn");
	assert(retraction.notice.body == "Claude retried after it could not parse a tool call.");
	assert(events[0].raw == line);

	auto retry = jsonParse!ItemStartedEvent(events[1].translated);
	assert(retry.item_type == "user_message" && retry.is_synthetic);
	assert(retry.content.length == 1 && retry.content[0].text
		== "The previous response failed to produce a valid tool call. Please retry the tool call now.");
}

@("Claude preserves the compact-summary badge in live and historical user messages")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	foreach (content; [`"Summary"`, `[{"type":"text","text":"Summary"}]`])
	{
		enum user = `{"type":"user","message":{"role":"user","content":`;
		auto prefix = user ~ content ~ "}";
		events = null;
		session.translateLiveLine(prefix ~ `,"is_compact_summary":true}`);
		auto history = translateClaudeHistoryEvent(prefix ~ `,"isCompactSummary":true}`);
		foreach (translated; [events, history])
		{
			assert(translated.length == 1, content);
			auto item = jsonParse!ItemStartedEvent(translated[0].translated);
			assert(item.item_type == "user_message" && item.isCompactSummary, content);
			assert(item.content.length == 1 && item.content[0].text == "Summary", content);
		}
	}
}

@("Claude publishes a startup model switch after native init with the control reply as its source")
unittest
{
	import cydo.protocol : SessionInitEvent, SessionMetadataEvent;

	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"],
		config: SessionConfig(model: "claude-sonnet-4-6"));
	scope(exit) killAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);
	session.rewindSupported_ = false;

	TranslatedEvent[] outputs;
	session.onOutput = (TranslatedEvent event) { outputs ~= event; };
	bool switched;
	session.setModel(ModelChange(model: Nullable!string("claude-opus-4-8")))
		.then((ModelSpec) { switched = true; }).ignoreResult();
	auto reply = `{"type":"control_response","response":{"request_id":"`
		~ pendingTestControlRequestId(session)
		~ `","subtype":"success","response":{"model":"claude-opus-4-8"}}}`;
	session.translateLiveLine(reply);
	drainNextTicks();
	assert(switched, "The model switch must settle before the first turn");
	assert(outputs.length == 0, "The model control reply published metadata before session/init");

	enum nativeInit = `{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp",`
		~ `"model":"claude-opus-4-8","claude_code_version":"fixture"}`;
	session.translateLiveLine(nativeInit);
	assert(outputs.length == 2, "Native init must publish the deferred metadata");
	auto init = jsonParse!SessionInitEvent(outputs[0].translated);
	assert(init.type == "session/init" && init.model == "claude-opus-4-8");
	assert(outputs[0].raw == nativeInit);
	auto metadata = jsonParse!SessionMetadataEvent(outputs[1].translated);
	assert(metadata.type == "session/metadata" && metadata.model == "claude-opus-4-8");
	assert(outputs[1].raw == reply);
}

version (unittest)
private class ClaudeDefaultOpeningTest
{
	import std.file : readText, setAttributes, write;
	import std.path : buildPath;
	import std.string : splitLines;

	enum initialize = `"subtype":"success","response":{"models":[`
		~ `{"value":"default","resolvedModel":"claude-opus-5-5"},`
		~ `{"value":"sonnet","resolvedModel":"claude-sonnet-5-5"}]}`;
	enum settings = `"subtype":"success","response":{`
		~ `"effective":{"model":"claude-opus-4-8"},"applied":{"model":"claude-sonnet-5-5"}}`;
	enum switched = `"subtype":"success","response":{"model":"claude-opus-4-8"}`;

	TestDir scratch;
	ClaudeCodeSession session;
	Nullable!ModelSpec opened;
	NativeModelRefusal refusal;

	this(string resume, string model = "", string envModel = null, bool isolate = false)
	{
		import std.conv : octal;

		scratch = TestDir("claude-opening");
		auto executable = buildPath(scratch.path, "claude");
		write(executable, "#!/bin/sh\n" ~ q"SH
dir=${0%/*}
printf '%s\n' "$@" > "$dir/argv"
printf '%s' "${ANTHROPIC_MODEL-}" > "$dir/env-model"
while IFS= read -r line; do printf '%s\n' "$line"; done > "$dir/stdin"
SH");
		setAttributes(executable, octal!700);
		auto spec = ProcessSpec(replaceEnvironment: isolate);
		if (!isolate || envModel.length)
			spec.env = ["ANTHROPIC_MODEL": envModel];
		auto launch = testLaunch(spec: spec).launch;
		session = new ClaudeCodeSession(executable, resume, launch, null,
			SessionConfig(model: model, effort: "high"), null, null);
		session.onOpenedModel = (ModelSpec pair, NativeModelRefusal nativeRefusal) {
			assert(opened.isNull);
			opened = pair;
			refusal = nativeRefusal;
		};
	}

	void answer(string body) { answerUsageTestRequest(session, body); }

	string[] arguments() { return readText(buildPath(scratch.path, "argv")).splitLines(); }

	string childModel() { return readText(buildPath(scratch.path, "env-model")); }

	JSONValue[] frames()
	{
		import std.algorithm : map;
		import std.array : array;

		return readText(buildPath(scratch.path, "stdin")).splitLines()
			.map!(line => parseJSON(line)).array;
	}

	JSONValue[] requests()
	{
		JSONValue[] result;
		foreach (frame; frames())
			if (frame["type"].str == "control_request" &&
				frame["request"]["subtype"].str != "get_context_usage")
				result ~= frame["request"];
		return result;
	}

	void assertControls(string[] expected)
	{
		import std.algorithm : map;
		import std.array : array;

		auto actual = requests().map!(request => request["subtype"].str).array;
		assert(actual == expected, toJson(actual));
	}
}

@("Claude holds the first resumed prompt until the profile model is selected")
unittest
{
	import std.algorithm : countUntil;

	scope test = new ClaudeDefaultOpeningTest("resumed-session");
	scope(exit) endAndAwaitExit(test.session);
	test.answer(test.initialize);
	assert(test.session.inputState == InputState.starting && test.opened.isNull);
	test.answer(test.settings);
	assert(test.session.inputState == InputState.starting && test.opened.isNull);

	enum prompt = "held opening prompt";
	bool enqueued;
	test.session.sendMessage([ContentBlock("text", prompt)])
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.localEnqueued);
			assert(!test.opened.isNull);
			enqueued = true;
		}).ignoreResult();
	drainNextTicks();
	assert(!enqueued && test.session.inputState == InputState.starting);

	test.answer(test.switched);
	assert(enqueued);
	assert(test.opened.get == ModelSpec(ModelSpecFields("", "high")));
	assert(test.session.inputState == InputState.ready);
	assert(test.session.canonicalDesired(test.opened.get).model == "claude-opus-4-8");

	endAndAwaitExit(test.session);
	test.assertControls(["initialize", "get_settings", "set_model"]);
	assert(test.requests()[$ - 1]["model"].str == "claude-opus-4-8");
	const sent = test.frames();
	const switchFrame = sent.countUntil!(frame => frame["type"].str == "control_request"
		&& frame["request"]["subtype"].str == "set_model");
	const promptFrame = sent.countUntil!(frame => frame["type"].str == "user"
		&& frame["message"]["content"].str == prompt);
	assert(switchFrame >= 0 && promptFrame > switchFrame);
}

@("Claude resumes without a model switch when the native model matches the profile default")
unittest
{
	foreach (settings; [
		`"effective":{},"applied":{"model":"claude-opus-5-5"}`,
		`"effective":{"model":"sonnet"},"applied":{"model":"claude-sonnet-5-5"}`,
	])
	{
		scope test = new ClaudeDefaultOpeningTest("resumed-session");
		scope(exit) endAndAwaitExit(test.session);
		test.answer(test.initialize);
		test.answer(`"subtype":"success","response":{` ~ settings ~ "}");
		assert(test.opened.get == ModelSpec(ModelSpecFields("", "high")));
		endAndAwaitExit(test.session);
		test.assertControls(["initialize", "get_settings"]);
	}
}

@("Claude honors the environment model on resume and on a live model clear")
unittest
{
	enum envModel = "claude-opus-4-8";
	scope test = new ClaudeDefaultOpeningTest("resumed-session", "", envModel);
	scope(exit) endAndAwaitExit(test.session);
	test.answer(test.initialize);
	assert(test.opened.isNull, "Claude must read profile settings before resolving the environment model");
	test.answer(`"subtype":"success","response":{"effective":{"model":"sonnet"},`
		~ `"applied":{"model":"claude-opus-4-8"}}`);
	assert(test.opened.get == ModelSpec(ModelSpecFields("", "high")));
	assert(test.session.canonicalDesired(test.opened.get).model == envModel);
	endAndAwaitExit(test.session);
	test.assertControls(["initialize", "get_settings"]);

	scope live = new ClaudeDefaultOpeningTest(null, "claude-sonnet-5-5", envModel);
	scope(exit) endAndAwaitExit(live.session);
	live.answer(live.initialize);
	Nullable!ModelSpec applied;
	live.session.setModel(ModelChange(model: Nullable!string("")))
		.then((ModelSpec pair) { applied = pair; }).ignoreResult();
	drainNextTicks();
	live.answer(`"subtype":"success","response":{"effective":{"model":"sonnet"},`
		~ `"applied":{"model":"claude-sonnet-5-5"}}`);
	assert(applied.isNull);
	live.answer(live.switched);
	assert(applied.get == ModelSpec(ModelSpecFields("", "high")));
	endAndAwaitExit(live.session);
	live.assertControls(["initialize", "get_settings", "set_model"]);
	assert(live.requests()[$ - 1]["model"].str == envModel);
}

@("Claude restores the highest-priority default reported by the child and its profile")
unittest
{
	auto ambient = ScopedEnv(["ANTHROPIC_MODEL": "claude-fable-5-2"]);
	enum profile = `"env":{"ANTHROPIC_MODEL":"claude-haiku-4-5"},"model":"sonnet"`;
	struct Case
	{
		string effective;
		string childModel;
		string target;
		string resolved;
	}
	foreach (entry; [
		Case(profile, "claude-opus-4-8", "claude-haiku-4-5", "claude-haiku-4-5"),
		Case(`"model":"sonnet"`, "claude-opus-4-8", "claude-opus-4-8", "claude-opus-4-8"),
		Case(`"model":"sonnet"`, null, "sonnet", "claude-sonnet-5-5"),
		Case("", null, "", "claude-opus-5-5"),
	])
	{
		scope test = new ClaudeDefaultOpeningTest("resumed-session", "", entry.childModel, true);
		scope(exit) endAndAwaitExit(test.session);
		test.answer(test.initialize);
		assert(test.opened.isNull);
		test.answer(`"subtype":"success","response":{"effective":{` ~ entry.effective
			~ `},"applied":{"model":"claude-sonnet-4-6"}}`);
		assert(test.opened.isNull);
		test.answer(`"subtype":"success","response":{"model":` ~ toJson(entry.resolved) ~ "}");
		assert(test.opened.get == ModelSpec(ModelSpecFields("", "high")));
		assert(test.session.canonicalDesired(test.opened.get).model == entry.resolved);
		endAndAwaitExit(test.session);
		assert(test.childModel() == entry.childModel);
		test.assertControls(["initialize", "get_settings", "set_model"]);
		auto request = test.requests()[$ - 1];
		auto model = "model" in request.object;
		assert((model is null ? "" : model.str) == entry.target, request.toString());
	}
}

@("Claude requires a resolved default in the initialize model catalog")
unittest
{
	foreach (catalog; [
		`{}`,
		`{"models":[]}`,
		`{"models":[{"value":"sonnet","resolvedModel":"claude-sonnet-5-5"}]}`,
		`{"models":[{"value":"default","resolvedModel":""}]}`,
		`{"models":[{"value":"default","resolvedModel":7}]}`,
	])
	foreach (resume; [false, true])
	{
		scope test = new ClaudeDefaultOpeningTest(resume ? "resumed-session" : null,
			resume ? "" : "claude-sonnet-5-5");
		scope(exit) endAndAwaitExit(test.session);
		EndingCause[] endings;
		string reason;
		test.session.onEnding = (EndingCause event, string message) {
			endings ~= event;
			reason = message;
		};
		test.answer(`"subtype":"success","response":` ~ catalog);
		assert(endings == [EndingCause.startupFailed], catalog);
		assert(reason.length && test.session.startupFailure == reason, catalog);
		assert(test.opened.isNull && test.session.inputState == InputState.starting, catalog);
		endAndAwaitExit(test.session);
		test.assertControls(["initialize"]);
	}
}

@("Claude only probes settings when resuming with no model selection")
unittest
{
	import std.algorithm : canFind;

	foreach (model; ["", "claude-sonnet-5-5"])
	{
		scope test = new ClaudeDefaultOpeningTest(model.length ? "resumed-session" : null, model);
		scope(exit) endAndAwaitExit(test.session);
		test.answer(test.initialize);
		assert(test.opened.get == ModelSpec(ModelSpecFields(model, "high")));
		endAndAwaitExit(test.session);
		test.assertControls(["initialize"]);
		assert(test.arguments().canFind("--resume") == (model.length != 0));
		if (model.length)
			assert(test.arguments().canFind(["--model", model]));
		else
			assert(!test.arguments().canFind("--model"));
	}
}

@("Claude reports the restored model and refusal when the opening model switch is denied")
unittest
{
	import cydo.protocol : SessionMetadataEvent, translatedEventHead;
	import std.algorithm : canFind;

	scope test = new ClaudeDefaultOpeningTest("resumed-session");
	scope(exit) endAndAwaitExit(test.session);
	test.answer(test.initialize);
	string controlReply(string body)
	{
		return `{"type":"control_response","response":{"request_id":"`
			~ pendingTestControlRequestId(test.session) ~ `",` ~ body ~ `}}`;
	}
	auto settingsReply = controlReply(test.settings);
	test.session.translateLiveLine(settingsReply);
	drainNextTicks();
	auto refusalReply = controlReply(`"subtype":"error","error":"profile model denied"`);
	auto expectedSource = JSONValue([parseJSON(settingsReply), parseJSON(refusalReply)]);
	string restoredSource;
	test.session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "session/metadata"
			&& jsonParse!SessionMetadataEvent(event.translated).model == "claude-sonnet-5-5")
			restoredSource = event.raw;
	};
	bool enqueued;
	test.session.sendMessage([ContentBlock("text", "held opening prompt")])
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.localEnqueued);
			assert(restoredSource.length && parseJSON(restoredSource) == expectedSource, restoredSource);
			enqueued = true;
		}).ignoreResult();
	drainNextTicks();
	assert(!enqueued);
	test.session.translateLiveLine(refusalReply);
	drainNextTicks();
	assert(enqueued);
	assert(test.opened.get == ModelSpec(ModelSpecFields("claude-sonnet-5-5", "high")));
	assert(test.refusal.selection == ModelSpec(ModelSpecFields("", "high")));
	assert(test.refusal.reason.canFind("profile model denied"), test.refusal.reason);
	endAndAwaitExit(test.session);
	test.assertControls(["initialize", "get_settings", "set_model"]);
}

@("Claude fails startup if the settings probe is rejected")
unittest
{
	import std.algorithm : canFind;

	scope test = new ClaudeDefaultOpeningTest("resumed-session");
	scope(exit) endAndAwaitExit(test.session);
	Nullable!EndingCause cause;
	string reason;
	test.session.onEnding = (EndingCause event, string message) {
		cause = event;
		reason = message;
	};
	test.answer(test.initialize);
	test.answer(`"subtype":"error","error":"settings unavailable"`);
	assert(test.opened.isNull);
	assert(cause.get == EndingCause.startupFailed);
	assert(reason.canFind("settings unavailable"), reason);
	assert(test.session.startupFailure == reason);
}

@("Claude clears a live model to the profile selection and reports the default")
unittest
{
	scope test = new ClaudeDefaultOpeningTest(null, "claude-sonnet-5-5");
	scope(exit) endAndAwaitExit(test.session);
	test.answer(test.initialize);
	Nullable!ModelSpec applied;
	test.session.setModel(ModelChange(model: Nullable!string("")))
		.then((ModelSpec pair) { applied = pair; }).ignoreResult();
	drainNextTicks();
	test.answer(test.settings);
	assert(applied.isNull);
	test.answer(test.switched);
	assert(applied.get == ModelSpec(ModelSpecFields("", "high")));
	assert(test.session.canonicalDesired(applied.get).model == "claude-opus-4-8");
	endAndAwaitExit(test.session);
	test.assertControls(["initialize", "get_settings", "set_model"]);
	assert(test.requests()[$ - 1]["model"].str == "claude-opus-4-8");
}

@("Claude holds a send through both model controls and releases it after rejection")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : CommandOutputEvent, SessionMetadataEvent;
	import std.algorithm : canFind;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	enum original = "claude-haiku-5-5";
	enum requested = "claude-opus-4-8";
	enum acked = "claude-opus-4-8-acked";
	alias Value = Nullable!string;
	struct Case { ModelChange change; string label; }
	foreach (case_; [
		Case(ModelChange(model: Value(requested)), "model"),
		Case(ModelChange(effort: Value(" LOW ")), "effort"),
		Case(ModelChange(effort: Value("med")), "med"),
		Case(ModelChange(effort: Value("ultracode")), "ultracode"),
		Case(ModelChange(Value(requested), Value("low")), "both"),
		Case(ModelChange(Value(original), Value("high")), "same"),
		Case(ModelChange(model: Value(original)), "restore-launch-model"),
		Case(ModelChange(Value(requested), Value("")), "clear"),
		Case(ModelChange(effort: Value("")), "clear-unset"),
		Case(ModelChange(Value(requested), Value("low")), "error"),
	])
	{
		const label = case_.label;
		auto scratch = TestDir("cl");
		auto root = scratch.path;
		auto transcript = buildPath(root, "stdin.jsonl");
		auto session = new ClaudeCodeSession("cat",
			wrapperPrefix: ["sh", "-c", "exec cat > \"$1\"", "record-stdin", transcript],
			config: SessionConfig(model: original, effort: label == "clear-unset" ? "" : "high"));
		scope(exit) endAndAwaitExit(session);
		answerUsageTestRequest(session, claudeTestInitialize);

		// Exercise ordinary switches after the first native turn.
		session.rewindSupported_ = false;
		session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","model":"`
			~ original ~ `","claude_code_version":"fixture"}`);
		session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s"}`);
		enum startupControlCount = 3; // initialize and two context-usage requests

		TranslatedEvent[] outputs;
		session.onOutput = (TranslatedEvent event) { outputs ~= event; };
		if (label == "restore-launch-model")
		{
			// A native slash command reports output without going through setModel.
			session.translateLiveLine(`{"type":"user","uuid":"native-model-output","isReplay":true,`
				~ `"message":{"role":"user","content":"<local-command-stdout>Set model to `
				~ requested ~ `</local-command-stdout>"}}`);
			assert(outputs.length == 1);
			assert(jsonParse!CommandOutputEvent(outputs[0].translated).text == "Set model to " ~ requested);
			outputs = null;
		}
		assert(session.inputState == InputState.ready);
		InputState[] inputChanges;
		session.onPublishedStateChanged = () { inputChanges ~= session.inputState; };
		Nullable!ModelSpec applied;
		string error;
		session.setModel(case_.change)
			.then((ModelSpec pair) { applied = pair; }, (Exception e) { error = e.msg; })
			.ignoreResult();
		drainNextTicks();

		enum heldUuid = "00000000-0000-4000-8000-000000000040";
		string[] acknowledged;
		session.onSubmissionQueued = (string id, string raw) { acknowledged ~= id; };
		const bool holdPrompt = label == "both" || label == "error";
		bool received;
		if (holdPrompt)
		{
			session.sendMessage([ContentBlock("text", "held prompt")],
				nativeSubmissionUuid: heldUuid)
				.then((AgentSubmissionReceipt receipt) {
					assert(receipt == AgentSubmissionReceipt.localEnqueued);
					assert(!applied.isNull || error.length > 0, "The switch settles first");
					received = true;
				}).ignoreResult();
			drainNextTicks();
			assert(!received && session.heldMessages_.length == 1
				&& session.queuedCommands_.length == 0);
		}
		string[] expected;
		const refusedClear = label == "clear";
		auto sendsModel = !case_.change.model.isNull && !refusedClear;
		auto sendsEffort = !case_.change.effort.isNull && !refusedClear && label != "error";
		if (sendsModel)
		{
			assert(applied.isNull && outputs.length == 0, label);
			assert(session.inputState == InputState.busy, label);
			auto id = pendingTestControlRequestId(session);
			auto model = case_.change.model.get;
			expected ~= "{\"type\":\"control_request\",\"request_id\":" ~ toJson(id)
				~ ",\"request\":{\"subtype\":\"set_model\",\"model\":" ~ toJson(model) ~ "}}";
			answerUsageTestRequest(session, label == "error"
				? "\"subtype\":\"error\",\"error\":\"model denied\""
				: "\"subtype\":\"success\",\"response\":{\"model\":" ~ toJson(acked) ~ "}");
		}
		if (sendsEffort)
		{
			assert(applied.isNull && session.inputState == InputState.busy, label);
			if (holdPrompt)
				assert(!received && session.heldMessages_.length == 1
					&& session.queuedCommands_.length == 0);
			auto id = pendingTestControlRequestId(session);
			string effort;
			switch (label)
			{
				case "clear-unset": effort = "null"; break;
				case "same": effort = `"high"`; break;
				case "med": effort = `"med"`; break;
				case "ultracode": effort = `"ultracode"`; break;
				default: effort = `"low"`; break;
			}
			expected ~= "{\"type\":\"control_request\",\"request_id\":" ~ toJson(id)
				~ ",\"request\":{\"subtype\":\"apply_flag_settings\",\"settings\":{\"effortLevel\":" ~ effort ~ "}}}";
			answerUsageTestRequest(session, "\"subtype\":\"success\"");
		}
		assert(session.inputState == InputState.ready, label);
		assert(inputChanges == (refusedClear ? [] : [InputState.busy, InputState.ready]), label);
		assert(!applied.isNull == (!refusedClear && label != "error"), label);
		if (label == "clear")
		{
			assert(error.canFind("End the task to clear it."), error);
			assert(session.lastRequestedEffort_ == "high");
		}
		else if (label == "error")
			assert(error == "Claude couldn't switch model: model denied", error);
		else
			assert(error.length == 0, error);
		if (label == "model")
			assert(applied.get == ModelSpec(ModelSpecFields(acked, "high")));
		if (label == "effort")
			assert(applied.get == ModelSpec(ModelSpecFields(original, "low")));
		if (label == "med" || label == "ultracode")
		{
			auto canonical = ModelSpec(ModelSpecFields(original, label == "med" ? "medium" : "xhigh"));
			assert(applied.get == canonical);
			assert(session.satisfies(ModelSpec(ModelSpecFields(original, label)), canonical));
		}
		if (sendsModel && label != "error")
		{
			assert(outputs.length == 1, label);
			auto metadata = jsonParse!SessionMetadataEvent(outputs[0].translated);
			assert(metadata.type == "session/metadata" && metadata.model == acked);
		}
		else
			assert(outputs.length == 0, label);

		assert(received == holdPrompt && acknowledged.length == 0);
		if (holdPrompt)
		{
			assert(heldUuid in session.queuedCommands_);
			session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":"`
				~ heldUuid ~ `","state":"queued"}`);
			assert(acknowledged == [heldUuid], label);
		}
		session.end(EndMode.finishTurn);
		socketManager.loop();
		assert(session.inputState == InputState.busy, label);
		assert(inputChanges[$ - 1] == InputState.busy, label);
		auto sent = readText(transcript).splitLines();
		const refreshed = sendsModel && label != "error";
		assert(sent.length == expected.length + startupControlCount + refreshed + holdPrompt, label);
		foreach (i, line; expected)
			assert(parseJSON(sent[i + startupControlCount]) == parseJSON(line), sent[i + startupControlCount]);
		if (refreshed)
			assert(parseJSON(sent[expected.length + startupControlCount])["request"]["subtype"].str == "get_context_usage", label);
		if (holdPrompt)
		{
			auto prompt = ClaudeCodeSession.serializeClaudeInput(
				[ContentBlock("text", "held prompt")], heldUuid, MessageSource.harness).line;
			assert(parseJSON(sent[$ - 1]) == parseJSON(prompt), label);
		}
	}
}

@("Claude live model replay renders as command output")
unittest
{
	import cydo.protocol : CommandOutputEvent, ItemStartedEvent;

	// 57141, queue.stdout.ndjson.
	enum replay = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<local-command-stdout>Set model to `claude-opus-4-8`</local-command-stdout>\"},\"session_id\":\"6525fccf-9eb9-431a-ad8d-cd8905ce2ff9\",\"parent_tool_use_id\":null,\"uuid\":\"2bb2bd7f-e987-4400-80f7-bb4c7d2c32bd\",\"timestamp\":\"2026-11-30T05:48:02.493Z\",\"isReplay\":true}";
	enum plain = `{"type":"user","message":{"role":"user","content":"A replayed prompt"},"uuid":"a1bc503e-e26c-41f4-b3f1-882ed173d130","isReplay":true}`;
	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	session.translateLiveLine(replay);
	assert(events.length == 1);
	auto output = jsonParse!CommandOutputEvent(events[0].translated);
	assert(output.type == "agent/command_output" && output.text == "Set model to `claude-opus-4-8`");

	session.translateLiveLine(plain);
	assert(events.length == 2);
	auto user = jsonParse!ItemStartedEvent(events[1].translated);
	assert(user.item_type == "user_message" && user.is_replay);
	assert(user.content.length == 1 && user.content[0].text == "A replayed prompt");
}

@("Claude history loads the model command without user bubbles")
unittest
{
	import cydo.protocol : CommandOutputEvent;

	// 57141, before-resume.jsonl.
	enum rows = [
		`{"parentUuid":"39174bba-2df5-4c53-a54d-7a21205780ce","isSidechain":false,"promptId":"725d87ff-da4c-4a66-a68d-f4ed499f6110","type":"user","message":{"role":"user","content":"<local-command-caveat>The command below was run directly in Claude Code, not sent to you as a request, and its output goes straight to the user. It's recorded here as context for later messages.</local-command-caveat>"},"isMeta":true,"uuid":"0e4ecc69-e550-40c5-a8b0-3da96feb3173","timestamp":"2026-11-30T05:48:02.493Z","userType":"external","entrypoint":"sdk-cli","cwd":"/tmp/cydo-task-57141/cydo-control-probe-_wkfzs0y/queue","sessionId":"6525fccf-9eb9-431a-ad8d-cd8905ce2ff9","version":"2.1.330","gitBranch":"HEAD"}`,
		`{"parentUuid":"0e4ecc69-e550-40c5-a8b0-3da96feb3173","isSidechain":false,"promptId":"725d87ff-da4c-4a66-a68d-f4ed499f6110","type":"user","message":{"role":"user","content":"<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>claude-opus-4-8</command-args>"},"uuid":"4a803e88-47a6-4b82-981f-b2cbcc09be42","timestamp":"2026-11-30T05:48:02.493Z","userType":"external","entrypoint":"sdk-cli","cwd":"/tmp/cydo-task-57141/cydo-control-probe-_wkfzs0y/queue","sessionId":"6525fccf-9eb9-431a-ad8d-cd8905ce2ff9","version":"2.1.330","gitBranch":"HEAD"}`,
		"{\"parentUuid\":\"4a803e88-47a6-4b82-981f-b2cbcc09be42\",\"isSidechain\":false,\"promptId\":\"725d87ff-da4c-4a66-a68d-f4ed499f6110\",\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<local-command-stdout>Set model to `claude-opus-4-8`</local-command-stdout>\"},\"uuid\":\"2bb2bd7f-e987-4400-80f7-bb4c7d2c32bd\",\"timestamp\":\"2026-11-30T05:48:02.493Z\",\"userType\":\"external\",\"entrypoint\":\"sdk-cli\",\"cwd\":\"/tmp/cydo-task-57141/cydo-control-probe-_wkfzs0y/queue\",\"sessionId\":\"6525fccf-9eb9-431a-ad8d-cd8905ce2ff9\",\"version\":\"2.1.330\",\"gitBranch\":\"HEAD\"}",
	];
	assert(translateClaudeHistoryEvent(rows[0]).length == 0);
	assert(translateClaudeHistoryEvent(rows[1]).length == 0);
	auto events = translateClaudeHistoryEvent(rows[2]);
	assert(events.length == 1);
	auto output = jsonParse!CommandOutputEvent(events[0].translated);
	assert(output.type == "agent/command_output" && output.text == "Set model to `claude-opus-4-8`");
}

@("Claude preserves local stdout wrappers with present origin metadata in live and saved history")
unittest
{
	import cydo.protocol : CommandOutputEvent, ItemStartedEvent;

	enum literal = "<local-command-stdout>Literal user text sentinel</local-command-stdout>";
	enum record = `{"type":"user","uuid":"fa54ba00-d972-4ad4-a82c-f0830d2ce718","message":{"role":"user","content":"` ~ literal ~ `"},"origin":`;
	enum live = `,"isReplay":true}`;
	enum saved = `,"promptId":"e1930de5-31db-4ca0-b605-599e44364703","entrypoint":"sdk-cli"}`;

	void assertPrompt(TranslatedEvent[] events, string nativeKind)
	{
		assert(events.length == 1);
		auto prompt = jsonParse!ItemStartedEvent(events[0].translated);
		assert(prompt.item_type == "user_message" && prompt.content.length == 1
			&& prompt.content[0].text == literal);
		assert(prompt.native_origin == nativeKind);
	}

	TranslatedEvent[] events;
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	session.onOutput = (TranslatedEvent event) { events ~= event; };
	foreach (fixture; [
		[`{"kind":"human"}`, null],
		[`{"kind":"task-notification","producer":"session-task"}`, "task-notification"],
		[`{"kind":"peer","from":"other-session"}`, "peer"],
	])
	{
		events = null;
		session.translateLiveLine(record ~ fixture[0] ~ live);
		assertPrompt(events, fixture[1]);
		assertPrompt(translateClaudeHistoryEvent(record ~ fixture[0] ~ saved), fixture[1]);
	}

	events = null;
	session.translateLiveLine(record ~ "null" ~ live);
	assert(events.length == 1);
	assert(jsonParse!CommandOutputEvent(events[0].translated).text == "Literal user text sentinel");
	auto replay = translateClaudeHistoryEvent(record ~ "null" ~ saved);
	assert(replay.length == 1 && replay[0].translated == events[0].translated);

	events = null;
	session.translateLiveLine(`{"type":"user","message":{"content":[{"type":"text","text":"hello"}]},`
		~ `"origin":{"kind":"task-notification"}}`);
	assert(events.length == 1);
	assert(jsonParse!ItemStartedEvent(events[0].translated).native_origin == "task-notification");
}

@("Claude live user origin survives complete-assistant boundary classification")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto test = new ClaudeLiveReplyTest;
	scope(exit) endAndAwaitExit(test.session);
	test.assistant("reply", `{"type":"text","text":"First"}`);
	test.expect("item/started", "item/completed", "turn/delta");

	test.session.translateLiveLine(`{"type":"user","uuid":"prompt","message":{"content":"Next"},`
		~ `"origin":{"kind":"peer"}}`);
	auto events = test.expect("turn/stop", "item/started");
	assert(jsonParse!ItemStartedEvent(events[1].translated).native_origin == "peer");
}

@("Claude rejects invalid origins before processing users without visible items")
unittest
{
	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	auto emitted = false;
	session.onOutput = (TranslatedEvent event) { emitted = true; };

	foreach (fixture; [
		["[]", "origin"],
		[`{}`, "origin.kind"],
		[`{"kind":null}`, "origin.kind"],
		[`{"kind":7}`, "origin.kind"],
	])
	{
		auto line = `{"type":"user","uuid":"prompt","message":{"content":[]},`
			~ `"retracted_message_uuids":["original"],"origin":` ~ fixture[0] ~ "}";
		auto row = ClaudeCodeAgent.parseHistoryRow(line);
		assert(row.structuralErrorField == fixture[1], line);
		session.translateLiveLine(line);
		assert(!emitted, line);
	}
}

@("Claude blocks switching and rewinding through the gap between queued turns")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"],
		config: SessionConfig(model: "initial", effort: "high"));
	scope(exit) endAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);
	session.rewindSupported_ = true;
	bool[] availability;
	session.onIdleOperationsChanged = () { availability ~= session.canRewindConversation; };
	enum a = "00000000-0000-4000-8000-000000000041";
	enum b = "00000000-0000-4000-8000-000000000042";
	enum init = `{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","model":"initial","claude_code_version":"fixture"}`;
	enum result = `{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s"}`;
	auto next = ModelChange(effort: Nullable!string("low"));
	void observe(string uuid, string state)
	{
		session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":`
			~ toJson(uuid) ~ `,"state":` ~ toJson(state) ~ "}");
	}
	void expectBusy()
	{
		assert(!session.modelChangeReady && !session.canRewindConversation);
	}

	assert(session.canRewindConversation);
	session.sendMessage([ContentBlock("text", "A")], nativeSubmissionUuid: a).ignoreResult();
	expectBusy();
	observe(a, "queued");
	observe(a, "started");
	session.translateLiveLine(init);
	session.sendMessage([ContentBlock("text", "B")], nativeSubmissionUuid: b).ignoreResult();
	observe(b, "queued");
	session.translateLiveLine(result);
	observe(a, "completed");
	expectBusy();
	observe(b, "started");
	expectBusy();
	session.translateLiveLine(init);
	session.translateLiveLine(result);
	observe(b, "completed");
	assert(session.canRewindConversation && availability == [false, true]);

	session.translateLiveLine(init);
	expectBusy();
	session.translateLiveLine(result);
	assert(session.canRewindConversation && availability == [false, true, false, true]);
	bool switched;
	session.setModel(next).then((ModelSpec) { switched = true; }).ignoreResult();
	assert(!session.canRewindConversation);
	answerUsageTestRequest(session, "\"subtype\":\"success\"");
	assert(switched && session.canRewindConversation);
	assert(availability == [false, true, false, true, false, true]);
}

@("Claude exit and history invalidation reject held model-switch sends")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : drainNextTicks;
	import std.file : mkdir, readText, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import std.uuid : randomUUID;

	foreach (invalidate; [false, true])
	{
		auto scratch = TestDir("cl");
		auto root = scratch.path;
		auto transcript = buildPath(root, "stdin.jsonl");
		auto session = new ClaudeCodeSession("cat",
			wrapperPrefix: ["sh", "-c", "exec cat > \"$1\"", "record-stdin", transcript],
			config: SessionConfig(model: "initial"));
		scope(exit) endAndAwaitExit(session);
		answerUsageTestRequest(session, claudeTestInitialize);
		bool switched;
		Exception switchFailure, receiptFailure;
		session.setModel(ModelChange(effort: Nullable!string("low")))
			.then((ModelSpec) { switched = true; }, (Exception e) { switchFailure = e; }).ignoreResult();
		session.sendMessage([ContentBlock("text", "held")])
			.then((AgentSubmissionReceipt) { assert(false, "A cancelled send reached stdin"); },
				(Exception e) { receiptFailure = e; }).ignoreResult();
		assert(session.heldMessages_.length == 1);
		if (invalidate)
		{
			session.invalidatePendingSubmittedMessages();
			drainNextTicks();
			assert(cast(SubmissionHistoryCancelled) receiptFailure);
			answerUsageTestRequest(session, "\"subtype\":\"success\"");
			assert(switched && switchFailure is null);
		}
		session.end(EndMode.finishTurn);
		socketManager.loop();
		if (!invalidate)
		{
			assert(!switched && switchFailure !is null);
			assert(receiptFailure.msg == "Claude exited before the message was sent");
		}
		foreach (line; readText(transcript).splitLines())
			assert(parseJSON(line)["type"].str == "control_request", line);
		assert(session.heldMessages_.length == 0 && session.modelSwitch_ is null);
	}
}

@("Claude process death settles a send that is still pending")
unittest
{
	import ae.net.asockets : socketManager;

	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", "exec cat > /dev/null"],
		config: SessionConfig(model: "initial"));
	scope(exit) endAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);
	session.setModel(ModelChange(effort: Nullable!string("low")))
		.then((ModelSpec) { assert(false); }, (Exception) {}).ignoreResult();
	size_t rejected;
	session.sendMessage([ContentBlock("text", "held")])
		.then((AgentSubmissionReceipt) { assert(false, "A dead process accepted a send"); },
			(Exception) { ++rejected; }).ignoreResult();
	assert(session.heldMessages_.length == 1 && rejected == 0);
	assert(session.kill());
	socketManager.loop();
	assert(rejected == 1);
}

@("Claude rejects orphan message_stop and malformed abandonment metadata")
unittest
{
	import std.exception : assertThrown;

	auto session = new ClaudeCodeSession("true");
	scope(exit) endAndAwaitExit(session);
	enum stop = `{"type":"stream_event","event":{"type":"message_stop"}`;
	assertThrown!ClaudeHistoryError(session.translateLiveLine(stop ~ "}"));
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"A"}}}`);
	assertThrown!ClaudeHistoryError(session.translateLiveLine(
		stop ~ `,"abandoned_blocks":{"api_message_id":"A","from_block_index":-1}}`));
	assertThrown!ClaudeHistoryError(session.translateLiveLine(stop ~ `,"abandoned_blocks":{}}`));
}

@("Claude retains detached initial tool input after the stream line is dropped")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto session = new ClaudeCodeSession(SessionConfig.init, null);
	session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"A"}}}`);

	enum input = `{"command":"pwd"}`;
	immutable(void)* frameBlock;
	{
		string frame = `{"type":"stream_event","event":{"type":"content_block_start","index":0,`
			~ `"content_block":{"type":"tool_use","id":"tool-id","name":"Bash","input":`
			~ input ~ `}},"padding":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
		frameBlock = GC.addrOf(frame.ptr);
		assert(frameBlock !is null);
		session.translateLiveLine(frame);
	}

	assert(session.activeInitialToolInputs_.length == 1);
	auto retained = session.activeInitialToolInputs_[0].json;
	assert(retained == input);
	auto retainedBlock = GC.addrOf(retained.ptr);
	assert(retainedBlock is retained.ptr && retainedBlock !is frameBlock,
		"Initial tool input aliases the ingress frame");
}

unittest // A rejected rate-limit push reports its conversion error once.
{
	PlanUsageReport[] reports;
	string[] rejections;
	auto translated = translateRateLimitEvent(
		`{"type":"rate_limit_event","rate_limit_info":{
			"rateLimitType":"five_hour","status":"unexpected","utilization":0.42}}`,
		(PlanUsageReport report) { reports ~= report; },
		(string reason) { rejections ~= reason; });

	assert(reports.length == 0);
	assert(rejections == ["Unknown Claude usage status unexpected"]);
	assert(translatedEventAs!SessionRateLimitEvent(translated).rate_limit_info.utilization == 0.42);
}

@("Claude prompt verdict owns its keys and does not retain prompt row slices")
unittest
{
	import std.array : overlap;

	auto input = (
		`{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}}` ~ "\n" ~
		`{"type":"user","uuid":"tool-result","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"done"}]}}` ~ "\n").idup;
	auto verdict = ClaudeCodeAgent.historyPromptUuids(input);
	assert(verdict.users.length == 2);
	foreach (key, _; verdict.users)
		assert(!input.overlap(key).length);
	assert(verdict.firstPromptDigests.length == 1);
	assert(!(cast(const(ubyte)[]) input).overlap(verdict.firstPromptDigests[0].bytes[]).length);

	assert(verdict.contains("prompt") && !verdict.ambiguous("prompt"));
	assert(verdict.containsUser("tool-result") && !verdict.contains("tool-result"));
}

@("Claude stores byte-exact prompt digests in GC memory that is not scanned")
unittest
{
	import core.memory : GC;

	enum prompt = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}}`;
	enum spaced = `{"type": "user","uuid":"prompt","message":{"role":"user","content":"hello"}}`;
	enum repeated = prompt ~ "\n" ~ prompt ~ "\n";

	auto verdict = ClaudeCodeAgent.historyPromptUuids(repeated);
	assert(verdict.contains("prompt") && !verdict.ambiguous("prompt"));
	assert((GC.getAttr(GC.addrOf(verdict.firstPromptDigests.ptr)) & GC.BlkAttr.NO_SCAN) != 0);

	verdict = ClaudeCodeAgent.historyPromptUuids(repeated ~ spaced ~ "\n");
	assert(verdict.contains("prompt") && verdict.ambiguous("prompt"));
}

version (linux)
@("Claude refuses pause during startup and excludes frozen sessions from plan usage")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.conv : octal;
	import std.file : mkdir, readText, setAttributes, write;

	auto scratch = TestDir("claude-freezer");
	enum scopePath = "/run-claude.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	auto executable = scratch.path ~ "/claude";
	// Drain requests without closing the agent stdout pipe before Pause.
	write(executable, "#!/bin/sh\nwhile IFS= read -r line; do :; done\n");
	setAttributes(executable, octal!700);
	auto session = new ClaudeCodeSession(executable);
	auto fixture = new FixtureProcessCleanup(session.process);
	auto guard = HangGuard("Claude freeze and usage availability", &fixture.kill);
	scope (exit) guard.cancel();
	string startupReason, controlOnlyReason, readyReason;
	bool availableBefore, availableFrozen, availableAfter;
	bool readyPublished;
	string atClose;
	session.onPublishedStateChanged = {
		readyPublished |= session.pauseUnavailable is null;
	};
	session.process.beforeInputClose = { atClose = readText(dir ~ "/cgroup.freeze"); };
	session.onExit = (int status) { guard.cancel(); };
	attachMemoryScopeFixture(session.process, scratch.path, scopePath, {
		startupReason = session.pauseUnavailable;
		session.initialized_.then(() {
			controlOnlyReason = session.pauseUnavailable;
			session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"fixture-session","cwd":"/tmp","model":"fixture","claude_code_version":"fixture"}`);
			readyReason = session.pauseUnavailable;
			availableBefore = session.planUsageAvailable;
			if (readyReason is null)
			{
				session.setFrozen(true);
				availableFrozen = session.planUsageAvailable;
				session.setFrozen(false);
				availableAfter = session.planUsageAvailable;
				session.setFrozen(true);
				session.end(EndMode.finishTurn);
			}
			else
				fixture.kill();
		}).ignoreResult();
		session.translateLiveLine(`{"type":"control_response","response":{"request_id":"`
			~ pendingTestControlRequestId(session) ~ `",` ~ claudeTestInitialize ~ `}}`);
	});
	socketManager.loop();
	guard.assertNotFired();
	assert(startupReason == "Task is starting", startupReason);
	assert(controlOnlyReason == "Task is starting", controlOnlyReason);
	assert(readyReason is null, readyReason);
	assert(availableBefore && !availableFrozen && availableAfter);
	assert(readyPublished && atClose == "0");
}

version (linux)
@("Claude publishes busy on held reap before exit")
unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.conv : octal;
	import std.file : mkdir, setAttributes, write;

	auto scratch = TestDir("claude-held-reap");
	enum scopePath = "/run-claude.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	auto executable = scratch.path ~ "/claude";
	// Execute the peer through sandbox-init so the launch-status pipe closes.
	write(executable, "#!/bin/sh\nset -e\n" ~ q"SH
		IFS= read -r request
		id=${request#*'"request_id":"'}
		id=${id%%'"'*}
		test -n "$id"
		printf '{"type":"control_response","response":{"request_id":"%s","subtype":"success","response":{"models":[{"value":"default","resolvedModel":"fixture"}]}}}\n' "$id"
		printf '%s\n' '{"type":"system","subtype":"init","session_id":"fixture-session","cwd":"/tmp","model":"fixture","claude_code_version":"fixture"}'
		while ! test -f "$0.release"; do sleep 0.01; done
		exit 23
SH");
	setAttributes(executable, octal!700);
	auto session = new ClaudeCodeSession(executable);
	auto fixture = new FixtureProcessCleanup(session.process);
	auto guard = HangGuard("Claude held reap", &fixture.kill);
	scope (exit) guard.cancel();

	InputState[] changes;
	int[] exits;
	bool heldReaped;
	auto lastInputState = session.inputState;
	session.onPublishedStateChanged = {
		const state = session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		changes ~= state;
	};
	session.onNativeSessionStarted = (string) {
		onNextTick(socketManager, {
			attachMemoryScopeFixture(session.process, scratch.path, scopePath, {
				assert(session.pauseUnavailable is null);
				assert(session.inputState == InputState.ready && changes == [InputState.ready]);
				session.setFrozen(true);
				write(executable ~ ".release", "");
			});
		});
	};
	session.onHeldReaped = {
		assert(session.frozen && session.alive && session.inputClosed && exits.length == 0);
		assert(session.inputState == InputState.busy);
		assert(changes == [InputState.ready, InputState.busy], "Expected busy notification while reads are held");
		heldReaped = true;
		session.setFrozen(false);
	};
	session.onExit = (int status) { exits ~= status; guard.cancel(); };
	socketManager.loop();
	guard.assertNotFired();
	assert(heldReaped && exits == [23]);
}

version (linux)
@("Claude allows pause after control init on a resumed session and notifies once")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.conv : octal;
	import std.file : mkdir, setAttributes, write;

	auto scratch = TestDir("claude-resumed-freezer");
	enum scopePath = "/run-claude-resumed.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	auto executable = scratch.path ~ "/claude";
	write(executable, "#!/bin/sh\nwhile IFS= read -r line; do :; done\n");
	setAttributes(executable, octal!700);
	auto session = new ClaudeCodeSession(executable, "fixture-resumed-session");
	auto fixture = new FixtureProcessCleanup(session.process);
	auto guard = HangGuard("Claude resumed pause readiness", &fixture.kill);
	scope (exit) guard.cancel();
	InputState startupInputState, controlInputState;
	string startupReason, controlReadyReason, afterInitReason;
	size_t publishCount, publishCountAfterControl, publishCountAfterInit;
	bool readyPublished, settledAtStart, settledAfterControl, settledAfterInit, settledAfterExit;
	session.onPublishedStateChanged = {
		publishCount++;
		readyPublished |= session.pauseUnavailable is null;
	};
	session.onExit = (int status) {
		settledAfterExit = session.startupSettled;
		guard.cancel();
	};
	attachMemoryScopeFixture(session.process, scratch.path, scopePath, {
		startupInputState = session.inputState;
		settledAtStart = session.startupSettled;
		startupReason = session.pauseUnavailable;
		session.initialized_.then(() {
			controlInputState = session.inputState;
			settledAfterControl = session.startupSettled;
			controlReadyReason = session.pauseUnavailable;
			publishCountAfterControl = publishCount;
			if (controlReadyReason is null)
			{
				session.setFrozen(true);
				session.setFrozen(false);
				session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"fixture-resumed-session","cwd":"/tmp","model":"fixture","claude_code_version":"fixture"}`);
				afterInitReason = session.pauseUnavailable;
				settledAfterInit = session.startupSettled;
				publishCountAfterInit = publishCount;
				session.end(EndMode.finishTurn);
			}
			else
				fixture.kill();
		}).ignoreResult();
		answerUsageTestRequest(session, ClaudeDefaultOpeningTest.initialize);
		answerUsageTestRequest(session,
			`"subtype":"success","response":{"effective":{},"applied":{"model":"claude-opus-5-5"}}`);
	});
	socketManager.loop();
	guard.assertNotFired();
	assert(startupInputState == InputState.starting);
	assert(controlInputState == InputState.ready);
	assert(!settledAtStart && !settledAfterControl && settledAfterInit && settledAfterExit);
	assert(startupReason == "Task is starting", startupReason);
	assert(controlReadyReason is null, controlReadyReason);
	assert(afterInitReason is null, afterInitReason);
	// The control reply changes input and pause readiness. The native init
	// that follows must not publish the same pause-ready edge again.
	assert(readyPublished && publishCountAfterControl == 2 && publishCountAfterInit == 2);
}

@("Claude history message sequence owns observed message IDs")
unittest
{
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	auto buffer = "xxmessage-1yy".idup;
	auto id = buffer[2 .. $ - 2];
	ClaudeCodeAgent.HistoryMessageSequence messages;
	assert(!messages.observe(id, 1, false));
	assert(messages.continues(id));
	assertDetachedSlices(messages, cast(const(void)[]) buffer);
	messages.close();
	assertDetachedSlices(messages, cast(const(void)[]) buffer);
}

@("Claude parses transcript retraction markers on both retry and refusal rows")
unittest
{
	foreach (row; [
		`{"type":"user","uuid":"retry","parentUuid":"withdrawn","isMeta":true,"message":{"content":"Retry the tool call."},"retractedMessageUuids":["withdrawn"]}`,
		`{"type":"system","subtype":"model_refusal_fallback","content":"Refused; using fallback","retractedMessageUuids":["withdrawn","fallback"]}`,
	])
	{
		auto parsed = ClaudeCodeAgent.parseHistoryRow(row);
		assert(!parsed.structuralError.length, parsed.structuralError);
		assert(parsed.retractedMessageUuids ==
			(parsed.type == "user" ? ["withdrawn"] : ["withdrawn", "fallback"]));
	}
}

@("Claude rejects transcript retraction markers that are not arrays of strings")
unittest
{
	foreach (marker; [`"withdrawn"`, "null", "[null]", "[1]"])
	{
		auto parsed = ClaudeCodeAgent.parseHistoryRow(
			`{"type":"user","uuid":"retry","isMeta":true,"message":{"content":"Retry."},"retractedMessageUuids":`
			~ marker ~ "}");
		assert(parsed.structuralErrorField == "retractedMessageUuids");
	}
}

version (unittest)
private string legacyClaudeReplayMember(string uuid, string parent, string id, string index = "")
{
	import std.format : format;
	return format!(`{"type":"assistant","uuid":"%s","parentUuid":"%s",%s"message":{"id":"%s","content":[{"type":"text","text":"reply"}]}}`)(uuid, parent, index, id);
}

@("Claude replay reopens a legacy message whose lineage proves reentry")
unittest
{
	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string item_id, uuid;
	}

	void check(string[] rows, string[] expectedStops, string[] expectedItems, string[] expectedReentries)
	{
		auto replay = new ClaudeCodeAgent.ClaudeHistoryReplay(false);
		string[] reentries;
		replay.onReentry = (string id) { reentries ~= id; };
		TranslatedEvent[] events;
		foreach (i, row; rows)
			events ~= replay.translateHistoryLine(row, cast(int) i + 1);
		events ~= replay.finishHistoryReplay();

		string[] ids, stops;
		foreach (event; events)
		{
			auto view = jsonParse!Event(event.translated);
			if (view.type == "turn/stop")
				stops ~= view.uuid;
			if (view.type == "item/started")
				ids ~= view.item_id;
		}
		assert(stops == expectedStops);
		assert(ids == expectedItems);
		assert(reentries == expectedReentries);
	}

	auto x = legacyClaudeReplayMember("X1", "root", "X");
	auto y = legacyClaudeReplayMember("Y1", "root", "Y");
	auto returnX = legacyClaudeReplayMember("X2", "X1", "X");
	auto returnY = legacyClaudeReplayMember("Y2", "Y1", "Y");
	foreach (bridge; ["",
		`{"type":"progress","uuid":"P","parentUuid":"X2"}`,
		`{"type":"attachment","uuid":"P","parentUuid":"X2","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"hook_success"}}`])
	{
		auto middle = bridge.length ? [bridge] : [];
		check([x, y] ~ middle ~ [returnX, returnY], ["X", "Y", "X", "Y"],
			["cc-hist-0", "cc-hist-0", "cc-hist-1", "cc-hist-1"], ["X", "Y"]);
	}
	check([legacyClaudeReplayMember("X1", "ghost", "X"), y, returnX],
		["X", "Y", "X"], ["cc-hist-0", "cc-hist-0", "cc-hist-1"], ["X"]);
}

@("Claude replay accepts a tool result on a legacy message's lineage")
unittest
{
	auto replay = new ClaudeCodeAgent.ClaudeHistoryReplay(false);
	string[] reentries;
	replay.onReentry = (string id) { reentries ~= id; };
	auto rows = [
		`{"type":"assistant","uuid":"X1","parentUuid":"root","message":{"id":"X","content":[{"type":"tool_use","id":"tool","name":"Read","input":{"file_path":"file"}}]}}`,
		`{"type":"user","uuid":"R","parentUuid":"X1","message":{"content":[{"type":"tool_result","tool_use_id":"tool","content":"ok"}]}}`,
		legacyClaudeReplayMember("Y1", "root", "Y"),
		legacyClaudeReplayMember("X2", "R", "X"),
	];
	foreach (i, row; rows)
		replay.translateHistoryLine(row, cast(int) i + 1);
	replay.finishHistoryReplay();
	assert(reentries == ["X"]);
}

@("Claude replay rejects reentry without a lineage proof")
unittest
{
	import std.array : replace;

	string[] failures;
	auto x = legacyClaudeReplayMember("X1", "root", "X");
	auto y = legacyClaudeReplayMember("Y1", "root", "Y");

	void check(string name, string[] prefix, string parent, string index = "", string uuid = "X2")
	{
		auto replay = new ClaudeCodeAgent.ClaudeHistoryReplay(false);
		foreach (i, row; prefix)
			replay.translateHistoryLine(row, cast(int) i + 1);
		auto line = cast(int) prefix.length + 1;
		try
			replay.translateHistoryLine(legacyClaudeReplayMember(uuid, parent, "X", index), line);
		catch (ClaudeHistoryError error)
		{
			assert(error.field == "message.id" && error.physicalLine == line, name ~ ": " ~ error.msg);
			return;
		}
		failures ~= name;
	}

	check("another message on the lineage", [x, legacyClaudeReplayMember("Y1", "X1", "Y")], "Y1");
	check("prompt on the lineage", [x,
		`{"type":"user","uuid":"P","parentUuid":"X1","message":{"content":"prompt"}}`], "P");
	check("unknown parent", [x, y], "missing");
	check("indexed reentry", [x, y], "X1", `"apiBlockIndex":1,`);
	check("fork before latest member", [x, legacyClaudeReplayMember("X1b", "X1", "X"), y], "X1");
	check("cycle", [x, y,
		`{"type":"progress","uuid":"A","parentUuid":"B"}`,
		`{"type":"progress","uuid":"B","parentUuid":"A"}`], "A");
	check("conflicting duplicate UUID", [x, y,
		`{"type":"progress","uuid":"A","parentUuid":"X1"}`,
		`{"type":"progress","uuid":"A","parentUuid":"root"}`], "A");
	check("self-cycle through the incoming row", [x, y], "X1", "", "X1");
	check("two-node cycle through the incoming row", [x, y,
		`{"type":"progress","uuid":"A","parentUuid":"X1"}`,
		`{"type":"progress","uuid":"B","parentUuid":"A"}`], "B", "", "A");
	check("conflicting assistant content for one UUID", [x, x.replace("reply", "different"), y], "X1");
	enum toolUse = `{"type":"assistant","uuid":"X1","parentUuid":"root","message":{"id":"X","content":[{"type":"tool_use","id":"T","name":"Read","input":{"file_path":"file"}}]}}`;
	enum toolResult = `{"type":"user","uuid":"R","parentUuid":"X1","message":{"content":[{"type":"tool_result","tool_use_id":"T","content":"first result"}]}}`;
	check("conflicting tool result content for one UUID",
		[toolUse, y, toolResult, toolResult.replace("first result", "different result")], "R");
	check("explicit negative block index", [x, y], "X1", `"apiBlockIndex":-1,`);
	check("fresh return closes a cycle through the previous member",
		[legacyClaudeReplayMember("X1", "X2", "X"), y], "X1");
	check("cycle through the previous member and a bridge", [
		`{"type":"progress","uuid":"A","parentUuid":"X2"}`,
		legacyClaudeReplayMember("X1", "A", "X"), y], "X1");
	check("cycle beyond the previous member", [legacyClaudeReplayMember("X1", "A", "X"), y,
		`{"type":"progress","uuid":"A","parentUuid":"X1"}`], "X1");
	check("self-cycle at the previous member", [legacyClaudeReplayMember("X1", "X1", "X"), y], "X1");
	check("five-node cycle beyond the previous member", [legacyClaudeReplayMember("X1", "A1", "X"), y,
		`{"type":"progress","uuid":"A1","parentUuid":"A2"}`,
		`{"type":"progress","uuid":"A2","parentUuid":"A3"}`,
		`{"type":"progress","uuid":"A3","parentUuid":"A4"}`,
		`{"type":"progress","uuid":"A4","parentUuid":"X1"}`], "X1");
	check("foreign non-emitting assistant on the lineage", [x, y,
		legacyClaudeReplayMember("A", "X1", "F", `"timestamp":{},`)], "A");

	// A nested assistant can share the native message ID without sharing item numbering.
	auto replay = new ClaudeCodeAgent.ClaudeHistoryReplay(false);
	replay.translateHistoryLine(x, 1);
	auto events = replay.translateHistoryLine(
		`{"type":"assistant","uuid":"N1","parentUuid":"X1","parent_tool_use_id":"T","message":{"id":"X","content":[{"type":"text","text":"nested"}]}}`, 2);
	@JSONPartial static struct Item { string item_id; }
	if (jsonParse!Item(events[0].translated).item_id != "cc-hist-0")
		failures ~= "nested assistant block offset";

	import std.array : join;
	assert(!failures.length, failures.join("\n"));
}

@("Claude MCP status maps captured inventories and preserves the native response")
unittest
{
	@JSONPartial static struct Response { OwnedJSONFragment response; }
	@JSONPartial static struct Frame { Response response; }

	// The startup-0 control_response from each spike log, excluding the timing wrapper.
	enum defaultFrame = `{"type": "control_response", "response": {"subtype": "success", "request_id": "startup-0", "response": {"mcpServers": [{"name": "cydo", "status": "connected", "serverInfo": {"name": "mcpfixture", "version": "1"}, "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "dynamic", "source": "dynamic", "tools": [{"name": "structured_note", "annotations": {}}]}, {"name": "user-only", "status": "connected", "serverInfo": {"name": "mcpfixture", "version": "1"}, "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "user", "source": "user", "tools": [{"name": "structured_note", "annotations": {}}]}, {"name": "healthy", "status": "pending", "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "failure", "status": "failed", "error": "Connection closed", "config": {"type": "stdio", "command": "/bin/sh", "args": ["-c", "test -f \"$1\" || exit 1; sleep 0.3; exec \"$2\" \"$3\"", "fixture", "/tmp/cydo-task-68962/claude-mcp-izshshtm/default/recover", "/home/vladimir/.nix-profile/bin/node", "/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "death", "status": "pending", "config": {"type": "stdio", "command": "/bin/sh", "args": ["-c", "printf \"%s\" \"$$\" > \"$1\"; sleep 0.45; exec \"$2\" \"$3\"", "fixture", "/tmp/cydo-task-68962/claude-mcp-izshshtm/default/mcp.pid", "/home/vladimir/.nix-profile/bin/node", "/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "disabled", "status": "disabled", "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "auth", "status": "pending", "config": {"type": "http", "url": "http://127.0.0.1:35419/mcp", "headers": {"X-Fixture": "fake-header"}}, "transport": "http", "urlHost": "127.0.0.1:35419", "scope": "project", "source": "project"}]}}}`;
	enum extraFrame = `{"type": "control_response", "response": {"subtype": "success", "request_id": "startup-0", "response": {"mcpServers": [{"name": "cydo", "status": "connected", "serverInfo": {"name": "mcpfixture", "version": "1"}, "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "dynamic", "source": "dynamic", "tools": [{"name": "structured_note", "annotations": {}}]}, {"name": "user-only", "status": "connected", "serverInfo": {"name": "mcpfixture", "version": "1"}, "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "user", "source": "user", "tools": [{"name": "structured_note", "annotations": {}}]}, {"name": "healthy", "status": "connected", "serverInfo": {"name": "mcpfixture", "version": "1"}, "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project", "tools": [{"name": "structured_note", "annotations": {}}]}, {"name": "failure", "status": "failed", "error": "Connection closed", "config": {"type": "stdio", "command": "/bin/sh", "args": ["-c", "test -f \"$1\" || exit 1; sleep 0.3; exec \"$2\" \"$3\"", "fixture", "/tmp/cydo-task-68962/claude-mcp-up8zidql/extra/recover", "/home/vladimir/.nix-profile/bin/node", "/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "death", "status": "pending", "config": {"type": "stdio", "command": "/bin/sh", "args": ["-c", "printf \"%s\" \"$$\" > \"$1\"; sleep 0.45; exec \"$2\" \"$3\"", "fixture", "/tmp/cydo-task-68962/claude-mcp-up8zidql/extra/mcp.pid", "/home/vladimir/.nix-profile/bin/node", "/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "disabled", "status": "disabled", "config": {"type": "stdio", "command": "/home/vladimir/.nix-profile/bin/node", "args": ["/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/68962/worktree/tests/third-party-mcp-fixture.mjs"]}, "transport": "stdio", "scope": "project", "source": "project"}, {"name": "auth", "status": "needs-auth", "config": {"type": "http", "url": "http://127.0.0.1:46033/mcp", "headers": {"X-Fixture": "fake-header"}}, "transport": "http", "urlHost": "127.0.0.1:46033", "scope": "project", "source": "project"}]}}}`;

	alias S = McpServerState;
	foreach (i, raw; [defaultFrame, extraFrame])
	{
		auto response = jsonParse!Frame(raw).response.response;
		auto reply = parseClaudeMcpStatus(response);
		const expected = i == 0
			? [S.connected, S.connected, S.pending, S.failed, S.pending, S.disabled, S.pending]
			: [S.connected, S.connected, S.connected, S.failed, S.pending, S.disabled, S.needs_auth];
		const names = ["cydo", "user-only", "healthy", "failure", "death", "disabled", "auth"];
		assert(reply.source.json == response.json);
		assert(reply.servers.length == names.length);
		foreach (j, row; reply.servers)
		{
			assert(row.name == names[j] && row.state == expected[j]);
			assert(row.native_status == (row.state == S.needs_auth ? "needs-auth" : cast(string) row.state));
			assert(row.reserved == (j == 0));
			assert(row.error == (row.state == S.failed ? "Connection closed" : null));
			assert(row.scope_ == (j == 0 ? "dynamic" : j == 1 ? "user" : "project"));
		}
	}
}

@("Claude MCP status preserves an unrecognized native state")
unittest
{
	auto reply = parseClaudeMcpStatus(OwnedJSONFragment(
		`{"mcpServers":[{"name":"fixture","status":"unrecognized"}]}`));
	assert(reply.servers.length == 1);
	assert(reply.servers[0].state == McpServerState.unknown);
	assert(reply.servers[0].native_status == "unrecognized");
}

@("Only live Claude init invalidates MCP status")
unittest
{
	enum initFrame = `{"type":"system","subtype":"init","cwd":"/project","session_id":"00000000-0000-4000-8000-000000000042","claude_code_version":"2.1.348","model":"test-model","mcp_servers":[{"name":"cydo","status":"connected","source":"dynamic"}]}`;
	auto session = new ClaudeCodeSession("cat", wrapperPrefix: ["sh", "-c", "exec cat >/dev/null"]);
	scope (exit) endAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);

	SessionInitEvent[] liveInits;
	size_t invalidations;
	session.onOutput = (TranslatedEvent event) {
		@JSONPartial static struct Probe { string type; }
		if (jsonParse!Probe(event.translated).type == "session/init")
			liveInits ~= jsonParse!SessionInitEvent(event.translated);
	};
	session.onMcpStatusChanged = () {
		assert(liveInits.length == 1);
		++invalidations;
	};

	auto replay = translateClaudeHistoryEvent(initFrame);
	assert(replay.length == 1);
	auto replayInit = jsonParse!SessionInitEvent(replay[0].translated);
	assert(replayInit.mcp_servers.length == 1 && replayInit.mcp_servers[0].reserved);
	assert(invalidations == 0 && liveInits.length == 0);

	session.translateLiveLine(initFrame);
	assert(invalidations == 1 && liveInits.length == 1);
	assert(liveInits[0].mcp_servers == replayInit.mcp_servers);
}

@("Claude MCP actions send native requests and preserve native refusal text")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : readText;
	import std.path : buildPath;
	import std.string : splitLines;

	auto scratch = TestDir("cl");
	auto transcript = buildPath(scratch.path, "stdin.jsonl");
	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", "exec cat > \"$1\"", "record-stdin", transcript]);
	answerUsageTestRequest(session, claudeTestInitialize);

	bool reconnected;
	session.mcpReconnect("auth").then(() { reconnected = true; }).ignoreResult();
	drainNextTicks();
	auto reconnectId = pendingTestControlRequestId(session);
	assert(!reconnected);
	answerUsageTestRequest(session, `"subtype":"success"`);
	assert(reconnected);

	string refusal;
	session.mcpToggle("auth", true).then(() { assert(false, "Expected native refusal"); },
		(Exception error) { refusal = error.msg; }).ignoreResult();
	drainNextTicks();
	auto toggleId = pendingTestControlRequestId(session);
	answerUsageTestRequest(session, `"subtype":"error","error":"Server status: needs-auth"`);
	assert(refusal == "Server status: needs-auth");

	session.end(EndMode.finishTurn);
	socketManager.loop();
	auto input = readText(transcript);
	auto sent = input.splitLines();
	assert(sent.length == 4, input);
	assert(parseJSON(sent[0])["request"]["subtype"].str == "initialize");
	assert(parseJSON(sent[1])["request"]["subtype"].str == "get_context_usage");
	auto envelope = (string id, string request) => parseJSON(
		`{"type":"control_request","request_id":` ~ toJson(id) ~ `,"request":` ~ request ~ `}`);
	assert(parseJSON(sent[2]) == envelope(reconnectId, `{"subtype":"mcp_reconnect","serverName":"auth"}`));
	assert(parseJSON(sent[3]) == envelope(toggleId, `{"subtype":"mcp_toggle","serverName":"auth","enabled":true}`));
}

@("Claude subagent and pre-undo history resolve from the prepared owner path")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("cl");
	auto profile = NativeHistoryProfile(AgentDriver.claude, scratch.path);
	enum session = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	auto project = scratch.sub(buildPath("projects", "-home-user-original"));
	auto ownerPath = buildPath(project, session ~ ".jsonl");
	write(ownerPath, "");
	auto agent = new ClaudeCodeAgent;
	auto index = agent.historyLocatorIndex;
	index.install(profile.root, index.scan(profile.root));

	assert(agent.historyPath(session, profile, HistoryTarget(TaskResourceKind.claude_subagent, "abc"))
		== buildPath(project, session, "subagents", "agent-abc.jsonl"));
	assert(agent.historyPath(session, profile, HistoryTarget(TaskResourceKind.claude_pre_undo)) == ownerPath);
}

@("Claude signals model eligibility only after the native command completes")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto session = new ClaudeCodeSession("cat",
		wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"],
		config: SessionConfig(model: "initial"));
	scope (exit) endAndAwaitExit(session);
	answerUsageTestRequest(session, claudeTestInitialize);
	int ready;
	session.onModelChangeReady = () { ++ready; };
	enum uuid = "00000000-0000-4000-8000-000000000041";
	void lifecycle(string state)
	{
		session.translateLiveLine(`{"type":"command_lifecycle","command_uuid":"` ~ uuid
			~ `","state":"` ~ state ~ `"}`);
	}
	session.sendMessage([ContentBlock("text", "Run a turn")], nativeSubmissionUuid: uuid).ignoreResult();
	lifecycle("queued");
	lifecycle("started");
	session.translateLiveLine(`{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","model":"initial","claude_code_version":"fixture"}`);
	session.translateLiveLine(`{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s"}`);
	drainNextTicks();
	assert(ready == 0 && session.inputState == InputState.ready && !session.modelChangeReady);

	lifecycle("completed");
	drainNextTicks();
	assert(ready == 1 && session.inputState == InputState.ready && session.modelChangeReady);
	lifecycle("completed");
	drainNextTicks();
	assert(ready == 1);
	session.setModel(ModelChange(model: Nullable!string("replacement"))).ignoreResult();
	assert(!session.modelChangeReady && ready == 1);
	answerUsageTestRequest(session, `"subtype":"success","response":{"model":"replacement"}`);
	assert(session.modelChangeReady && ready == 2);
	session.end(EndMode.finishTurn);
	assert(!session.modelChangeReady && ready == 2);
}

@("Claude can apply a model on fresh and resumed startup before a prompt")
unittest
{
	foreach (resume; [null, "00000000-0000-4000-8000-000000000041"])
	{
		auto session = new ClaudeCodeSession("cat", resume,
			wrapperPrefix: ["sh", "-c", "exec cat >/dev/null", "discard-stdin"],
			config: SessionConfig(model: "initial"));
		scope (exit) endAndAwaitExit(session);
		int ready;
		session.onModelChangeReady = () { ++ready; };
		assert(!session.modelChangeReady && ready == 0);
		answerUsageTestRequest(session, claudeTestInitialize);
		assert(session.modelChangeReady && ready == 1);

		bool applied;
		session.setModel(ModelChange(model: Nullable!string("replacement")))
			.then((ModelSpec) { applied = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		answerUsageTestRequest(session, `"subtype":"success","response":{"model":"replacement"}`);
		assert(applied && session.modelChangeReady && ready == 2);
	}
}

@("Claude records the captured per-result model deltas only on live results")
unittest
{
	import std.string : lineSplitter;

	auto test = ClaudeUndoTestSession("token-usage");
	scope (exit) test.close();
	TokenUsageObservation[] observed;
	test.session.tokenUsageSink_ = (observation) { observed ~= observation; };
	enum model = "claude-opus-5-5";
	// Pinned Claude results from the fields, multi-turn and resume captures.
	enum expected = [
		TokenCounts(10, 11, 13, 23, 7), TokenCounts(10, 0, 0, 5519, 0),
		TokenCounts(10, 0, 0, 3, 0), TokenCounts(10, 0, 0, 13, 0), TokenCounts(10, 0, 0, 5, 0),
		TokenCounts(10, 0, 0, 7, 0), TokenCounts(10, 0, 0, 14, 0),
	];
	size_t index;
	foreach (line; lineSplitter(import("usage-history/claude-result-frames.jsonl")))
	{
		auto projected = translateClaudeEvent(line, "claude");
		assert(translatedEventHead(projected.translated).type == "turn/result");
		assert(observed.length == index);

		test.line(line);
		assert(observed.length == index + 1);
		assert(observed[index] == TokenUsageObservation.delta(model, expected[index]));
		index++;
	}
	assert(index == expected.length);
}

@("Claude records each model delta from a live error result")
unittest
{
	auto test = ClaudeUndoTestSession("token-usage-error");
	scope (exit) test.close();
	TokenCounts[string] observed;
	size_t count;
	test.session.tokenUsageSink_ = (observation) {
		assert(observation.kind == TokenUsageObservation.Kind.delta);
		observed[observation.model] = observation.counts;
		count++;
	};
	test.line(`{"type":"result","subtype":"error_during_execution","is_error":true,` ~
		`"session_id":"token-usage-error","errors":["execution failed"],` ~
		`"model_usage_since_last_result":{"primary":{"inputTokens":10,"outputTokens":12,"thinkingTokens":3},` ~
		`"helper":{"inputTokens":2,"outputTokens":4,"cacheReadInputTokens":9,"cacheCreationInputTokens":1}}}`);
	assert(count == 2);
	assert(observed == ["primary": TokenCounts(10, 0, 0, 12, 3), "helper": TokenCounts(2, 9, 1, 4, 0)]);
}
