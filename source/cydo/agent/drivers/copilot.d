module cydo.agent.drivers.copilot;

import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.logger : warningf;
import std.path : buildPath, dirName, expandTilde;
import std.typecons : Nullable;
import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.time.types : AbsTime;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;
import ae.net.asockets : onNextTick, socketManager;
import cydo.agent.session_output : SessionOutput;

version (unittest) import ae.net.asockets : ConnectionState, DisconnectType,
	IConnection;
version (unittest) import ae.sys.data : Data;
version (unittest) import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode,
	JsonRpcRequest;

import cydo.agent.process : ExecFailure, SandboxInitLaunch;
import cydo.agent.sdk : SdkProcess, SdkSessionHandler,
	SdkPermissionRequest, SdkPermissionResult, HandlePermissionRequestParams,
	SdkToolCallRequest, SdkToolCallResult, SdkToolResult,
	SdkEvent, EmptyResult;
version (unittest) import cydo.agent.sdk : makeTestSdkProcess;
import cydo.foundation.system.framing : isSystemFramed;
import cydo.agent.contract : ResourceDiscovery;
import cydo.agent.contract : HistoryAccess;
import cydo.agent.contract : Agent, HistoryTarget, HistoryReplay, DiscoveredSession, InterruptedToolCallRepair,
	PersistedHistoryBoundary, PersistedHistoryBoundaryKind,
	RewindResult, SessionConfig, SessionMeta, ResourceLiveState, wholeSessionCapabilities;
import cydo.protocol : translatedEventAs, translatedEventHead, ContentBlock, ItemCompletedEvent, ItemDeltaEvent,
	ItemResultEvent, ItemStartedEvent, makeUnrecognizedEvent, ProcessExitEvent,
	ProcessStderrEvent, SessionInitEvent, TaskCapabilities, TaskResourceKind, TranslatedEvent, TurnResultEvent, TurnWorkingEvent,
	TurnEndReason, TurnStopEvent, UsageInfo;
import cydo.agent.session : ResourceSessionCallbacks, AgentSession, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SubmissionHistoryCancelled;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch, ResolvedSandbox;
import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath, effectiveEnvValue,
	executableMountPaths, resolveExecutablePath;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.mcp.tools : answerToolDescription, askToolDescription, createTaskToolDescription,
	handoffToolDescription,
	createWorktreeToolDescription, requestToolDescription, taskToolDescription, unsandboxedCommandToolDescription;
import cydo.foundation.text.title : truncateTitle;

// Callback type for dispatching custom tool calls.
alias ToolDispatchFn = Promise!McpResult delegate(string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation);

@JSONPartial
private struct CpPersistedEventBase
{
	string type;
	string id;
	@JSONOptional Nullable!string timestamp;
}

unittest
{
	import std.datetime : SysTime;
	import std.exception : assertThrown;

	auto agent = new CopilotAgent;
	enum timestamp = "2026-03-30T14:29:14.993Z";
	auto expected = SysTime.fromISOExtString(timestamp).stdTime;
	foreach (type; [
		"user.message", "assistant.message", "tool.execution_start",
		"tool.execution_complete", "assistant.turn_end",
	])
		assert(agent.workRecordTime(
			`{"type":"` ~ type ~ `","id":"1","timestamp":"` ~ timestamp ~ `"}`
			).get.stdTime == expected, type);

	foreach (type; ["session.start", "session.resume", "session.info"])
		assert(agent.workRecordTime(
			`{"type":"` ~ type ~ `","id":"1","timestamp":"` ~ timestamp
			~ `","data":{"type":"user.message"}}`).isNull, type);

	assert(agent.workRecordTime(
		`{"type":"user.message","id":"1","data":{"content":"steer"}}`).isNull);
	assertThrown(agent.workRecordTime("{}"));
	assertThrown(agent.workRecordTime(`{"type":""}`));
	assertThrown(agent.workRecordTime(`{"type":"session.info","id":"1","timestamp":"bogus"}`));
}

@JSONPartial
private struct CpSessionStartContext
{
	string cwd;
}

@JSONPartial
private struct CpSessionStartData
{
	string sessionId;
	string selectedModel;
	CpSessionStartContext context;
}

@JSONPartial
private struct CpSessionStartEvent
{
	string type;
	string id;
	@JSONOptional string timestamp;
	CpSessionStartData data;
}

@JSONPartial
private struct CpUserMsgData
{
	string content;
}

@JSONPartial
private struct CpUserMsgEvent
{
	string type;
	string id;
	@JSONOptional string timestamp;
	CpUserMsgData data;
}

// ---------------------------------------------------------------------------
// CopilotAgent — Agent descriptor for GitHub Copilot CLI via SDK protocol.
// ---------------------------------------------------------------------------

class CopilotAgent : Agent
{
	private ModelSpec[string] modelAliasOverrides;
	private string systemKeyword_;
	// Shared SDK process for one-shot requests.
	package SdkProcess sharedSdkServer_;
	package string sharedWorkDir_;
	private string lastMcpConfigPath_;
	// Tool dispatch callback — set externally (e.g., by App) before creating sessions.
	package(cydo) ToolDispatchFn toolDispatch_;
	package(cydo) void delegate(string, McpResult) onToolResultDelivered_;
	package(cydo) void delegate(string, McpResult) onToolResultDeliveryFailed_;
	void configureSandbox(ref SandboxPaths paths, ref string[string] env)
	{
		import std.process : environment;

		foreach (path; executableMountPaths(resolveExecutablePath(executableName(env), env)))
			paths.requireReadVisible(path,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "copilot",
					"Copilot executable"));
		// Pass through Copilot-required env vars so they survive --clearenv
		void passthrough(string key)
		{
			if (key in env)
				return;
			auto val = environment.get(key, "");
			if (val.length > 0)
				env[key] = val;
		}

		passthrough("COPILOT_GITHUB_TOKEN");
		passthrough("GH_TOKEN");
		passthrough("GITHUB_TOKEN");
		passthrough("PATH");
		passthrough("COPILOT_MODEL");
		passthrough("HTTPS_PROXY");
		passthrough("NODE_TLS_REJECT_UNAUTHORIZED");
	}

	@property string gitName() { return "GitHub Copilot"; }
	@property string gitEmail() { return "noreply@github.com"; }
	override @property AgentDriver driver() { return AgentDriver.copilot; }
	override TaskCapabilities capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.copilot_subagent)
			return TaskCapabilities(manage: true);
		assert(kind == TaskResourceKind.whole_session);
		auto caps = wholeSessionCapabilities;
		caps.edit_raw_event = true; // Raw event editing is available for file-backed history.
		return caps;
	}
	override @property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(AgentDriver.copilot, "COPILOT_HOME", ".copilot", null);
	}
	@property string lastMcpConfigPath() { return lastMcpConfigPath_; }
	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return null;
	}

	string executableName(string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_COPILOT_BIN", "copilot");
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		auto model = config.model;
		auto workDir = launch.workDir.length > 0
			? launch.workDir
			: (config.workDir.length > 0 ? config.workDir : ".");

		// Generate MCP config file if a socket path was provided.
		string mcpConfigPath = null;
		if (config.mcpSocketPath.length > 0)
		{
			mcpConfigPath = generateCopilotMcpConfig(tid, launch.nativeHistoryProfile,
				config.toolPlaceholders, config.includeTools,
				config.mcpSocketPath);
			lastMcpConfigPath_ = mcpConfigPath;
		}

		// Build CLI args: copilot --headless --no-auto-update --stdio [--additional-mcp-config @<path>]
		auto copilotBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);
		string[] copilotArgs = [copilotBin, "--headless", "--no-auto-update", "--stdio"];
		if (mcpConfigPath !is null)
			copilotArgs ~= ["--additional-mcp-config", "@" ~ mcpConfigPath];

		// Session ID is client-generated for new sessions; for resume use the resume ID.
		import std.uuid : randomUUID;
		auto sessionId = resumeSessionId.length > 0 ? resumeSessionId : randomUUID().toString();

		auto server = new SdkProcess(SandboxInitLaunch(launch.wrapperPrefix, copilotArgs, launch.bwrapIndex,
			launch.sandbox.memoryScope.isNull ? null : launch.sandbox.memoryScope.get.host.slice), null, null, "copilot");
		sharedSdkServer_ = server;
		sharedWorkDir_ = workDir;
		return attachSession(server, tid, sessionId, resumeSessionId, model,
			workDir, launch.cmdPrefix, toolDispatch_, onToolResultDelivered_,
			onToolResultDeliveryFailed_, config);
	}

	string extractResultText(string line)
	{
		@JSONPartial static struct ResultProbe { string type; string result; }
		auto probe = translatedEventAs!ResultProbe(line);
		return probe.type == "turn/result" ? probe.result : "";
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		import std.algorithm : max;
		import std.file : DirEntry, dirEntries, exists, SpanMode, timeLastModified;
		import std.path : baseName, buildPath;

		enforce(profile.driver == driver,
			"Copilot history profile driver does not match Copilot");
		auto sessionStateDir = buildPath(profile.root, "session-state");
		if (!exists(sessionStateDir))
			return [];

		DiscoveredSession[] result;
		try
		{
			foreach (DirEntry dirEntry; dirEntries(sessionStateDir, SpanMode.shallow))
			{
				if (!dirEntry.isDir)
					continue;
				auto eventsFile = buildPath(dirEntry.name, "events.jsonl");
				if (!exists(eventsFile))
					continue;
				auto sessionId = baseName(dirEntry.name);
				DiscoveredSession ds;
				ds.sessionId = sessionId;
				ds.mtime = timeLastModified(eventsFile).stdTime;
				auto workspaceFile = buildPath(dirEntry.name, "workspace.yaml");
				if (exists(workspaceFile))
					ds.mtime = max(ds.mtime, timeLastModified(workspaceFile).stdTime);
				ds.exactHistoryPath = eventsFile;
				result ~= ds;
			}
		}
		catch (Exception e)
		{
			import std.logger : tracef;
			tracef("enumerateAllSessions(copilot): error scanning %s: %s", sessionStateDir, e.msg);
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
		import dyaml.node : NodeID;
		import std.file : exists, readText;
		import std.path : buildPath, dirName;
		import std.stdio : File;
		import cydo.runtime.config.yaml : loadYamlString;
		if (session.exactHistoryPath.length == 0)
			return SessionMeta.init;

		SessionMeta meta;
		try
		{
			int lineCount = 0;
			auto f = File(session.exactHistoryPath, "r");
			foreach (line; f.byLine)
			{
				if (lineCount++ > 50)
					break;
				string lineStr = cast(string) line.idup;
				CpPersistedEventBase base;
				try base = jsonParse!CpPersistedEventBase(lineStr);
				catch (Exception)
					continue;
				switch (base.type)
				{
					case "session.start":
					{
						CpSessionStartEvent event;
						try event = jsonParse!CpSessionStartEvent(lineStr);
						catch (Exception) {}
						if (meta.projectPath.length == 0 && event.data.context.cwd.length > 0)
							meta.projectPath = event.data.context.cwd;
						break;
					}
					case "user.message":
					{
						CpUserMsgEvent event;
						try event = jsonParse!CpUserMsgEvent(lineStr);
						catch (Exception) {}
						if (meta.title.length == 0 && event.data.content.length > 0)
						{
							meta.title = truncateTitle(event.data.content, 80);
							meta.hasMessages = true;
						}
						break;
					}
					default:
						break;
				}
				if (meta.title.length > 0 && meta.projectPath.length > 0)
					break;
			}
		}
		catch (Exception e)
		{
			import std.logger : tracef;
			tracef("readSessionMeta(copilot, %s): error: %s", session.sessionId, e.msg);
		}

		auto workspaceFile = buildPath(dirName(session.exactHistoryPath), "workspace.yaml");
		if (meta.hasMessages && exists(workspaceFile))
		{
			auto workspace = loadYamlString(readText(workspaceFile), workspaceFile);
			if (workspace.nodeID == NodeID.mapping)
			{
				foreach (key; ["name", "summary"])
				{
					auto value = key in workspace;
					if (value is null || value.tag != "tag:yaml.org,2002:str")
						continue;
					auto title = value.get!string;
					if (!title.length)
						continue;
					meta.title = truncateTitle(title, 80);
					break;
				}
			}
		}
		return meta;
	}

	void setSystemKeyword(string keyword)
	{
		systemKeyword_ = keyword;
	}

	void setModelAliases(ModelSpec[string] aliases)
	{
		modelAliasOverrides = aliases;
	}

	private static string defaultModelForClass(string modelClass)
	{
		switch (modelClass)
		{
			case "small":  return "claude-haiku-4.5";
			case "medium": return "claude-sonnet-4.6";
			case "large":  return "claude-opus-4.6";
			default:       return modelClass; // pass through unknown aliases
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
		auto agent = new CopilotAgent();

		// 14. with no overrides, hardcoded defaults and empty effort
		assert(agent.resolveModelSpec("small") == ModelSpec(ModelSpecFields("claude-haiku-4.5")));
		assert(agent.resolveModelSpec("medium") == ModelSpec(ModelSpecFields("claude-sonnet-4.6")));
		assert(agent.resolveModelSpec("large") == ModelSpec(ModelSpecFields("claude-opus-4.6")));

		// 15. an override replaces the default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("custom-model"))]);
		assert(agent.resolveModelSpec("large").model == "custom-model");

		// 16. an effort-only override keeps the driver's default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("", "high"))]);
		auto effortOnly = agent.resolveModelSpec("large");
		assert(effortOnly.model == "claude-opus-4.6");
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

	unittest
	{
		import std.exception : assertThrown;
		import std.file : remove, write;

		auto scratch = TestDir("cp");
		auto root = scratch.path;
		auto eventsPath = buildPath(root, "events.jsonl");
		auto agent = new CopilotAgent;
		DiscoveredSession session;
		session.sessionId = "persisted-session";
		session.exactHistoryPath = eventsPath;
		auto content = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

		write(eventsPath,
			`{"type":"session.start","id":"start-id","timestamp":"2026-09-09T22:10:03.180Z","data":{"sessionId":"persisted-session","selectedModel":"claude-opus-4.6","context":{"cwd":"/workspace"}}}` ~ "\n"
			~ `{"type":"user.message","id":"user-id","timestamp":"2026-09-09T22:10:03.238Z","data":{"content":"` ~ content ~ `"}}` ~ "\n");
		auto meta = agent.readSessionMeta(session);
		assert(meta.projectPath == "/workspace");
		assert(meta.title == truncateTitle(content, 80));
		assert(meta.hasMessages);

		auto workspacePath = buildPath(root, "workspace.yaml");
		foreach (yaml, expected; [
			"summary: Auto title\n": "Auto title",
			"name: Renamed\nsummary: Renamed\n": "Renamed",
			"name: Custom title\nsummary: Auto title\n": "Custom title",
			"name: ''\nsummary: Auto title\n": "Auto title",
			"name: 42\nsummary: Auto title\n": "Auto title",
		])
		{
			write(workspacePath, yaml);
			meta = agent.readSessionMeta(session);
			assert(meta.title == expected, yaml);
			assert(meta.hasMessages);
		}

		write(workspacePath, "summary: [unterminated\n");
		assertThrown(agent.readSessionMeta(session));
		remove(workspacePath);

		write(eventsPath,
			`{"type":"session.start","id":"start-id","data":{"sessionId":"persisted-session","selectedModel":"claude-opus-4.6","context":{}}}` ~ "\n");
		meta = agent.readSessionMeta(session);
		assert(meta.projectPath == "");
		assert(meta.title == "");
		assert(!meta.hasMessages);

		write(workspacePath, "summary: Ghost title\n");
		assert(!agent.readSessionMeta(session).hasMessages);
		remove(workspacePath);

		write(eventsPath,
			`{"type":"session.start","id":"start-id","cwd":"/flat-cwd","data":{"sessionId":"persisted-session","selectedModel":"claude-opus-4.6"}}` ~ "\n");
		meta = agent.readSessionMeta(session);
		assert(meta.projectPath == "");

		auto replay = agent.createHistoryReplay();
		auto initEvents = replay.translateHistoryLine(
			`{"type":"session.start","id":"start-id","timestamp":"2026-09-09T22:10:03.180Z","data":{"sessionId":"persisted-session","selectedModel":"claude-opus-4.6","context":{"cwd":"/workspace"}}}`,
			1);
		assert(initEvents.length == 1);
		auto init = jsonParse!SessionInitEvent(initEvents[0].translated);
		assert(init.model == "claude-opus-4.6");
		assert(init.cwd == "/workspace");

		auto userEvents = replay.translateHistoryLine(
			`{"type":"user.message","id":"user-id","data":{"content":"real user content"}}`, 2);
		assert(userEvents.length == 1);
		assert(userEvents[0].ts == AbsTime.init);
		auto user = jsonParse!ItemStartedEvent(userEvents[0].translated);
		assert(user.content.length == 1);
		assert(user.content[0].text == "real user content");
	}

	@("Copilot discovery includes workspace.yaml in the session mtime")
	unittest
	{
		import std.datetime.systime : SysTime;
		import std.file : mkdirRecurse, setTimes, write;

		auto scratch = TestDir("cp");
		enum sessionId = "persisted-session";
		auto sessionDir = buildPath(scratch.path, "session-state", sessionId);
		mkdirRecurse(sessionDir);
		auto eventsPath = buildPath(sessionDir, "events.jsonl");
		auto workspacePath = buildPath(sessionDir, "workspace.yaml");
		auto older = SysTime.fromUnixTime(1_000_000);
		auto newer = SysTime.fromUnixTime(2_000_000);
		write(eventsPath, "");
		setTimes(eventsPath, older, older);

		auto agent = new CopilotAgent;
		auto profile = NativeHistoryProfile(AgentDriver.copilot, scratch.path);
		auto sessions = agent.enumerateAllSessions(profile);
		assert(sessions.length == 1 && sessions[0].sessionId == sessionId);
		assert(sessions[0].mtime == older.stdTime);

		write(workspacePath, "name: Renamed\n");
		setTimes(workspacePath, newer, newer);
		sessions = agent.enumerateAllSessions(profile);
		assert(sessions.length == 1 && sessions[0].sessionId == sessionId);
		assert(sessions[0].mtime == newer.stdTime);

		setTimes(workspacePath, older, older);
		setTimes(eventsPath, newer, newer);
		sessions = agent.enumerateAllSessions(profile);
		assert(sessions.length == 1 && sessions[0].sessionId == sessionId);
		assert(sessions[0].mtime == newer.stdTime);
	}

	unittest
	{
		import std.datetime.systime : SysTime;

		auto events = (new CopilotAgent).createHistoryReplay().translateHistoryLine(
			`{"type":"user.message","id":"user-id","timestamp":"2026-03-30T14:29:14.993Z",`
			~ `"data":{"content":"hello"}}`, 1);
		assert(events.length == 1);
		assert(events[0].ts.stdTime == SysTime.fromISOExtString("2026-03-30T14:29:14.993Z").stdTime);
	}

	unittest
	{
		@JSONPartial static struct ResultProbe
		{
			string type;
			@JSONOptional JSONFragment total_cost_usd;
		}

		auto events = (new CopilotAgent).createHistoryReplay().translateHistoryLine(
			`{"type":"assistant.turn_end","id":"turn-end","data":{}}`, 1);
		assert(events.length == 1);
		auto result = jsonParse!ResultProbe(events[0].translated);
		assert(result.type == "turn/result");
		assert(result.total_cost_usd.json is null);
	}

	unittest
	{
		auto replay = (new CopilotAgent).createHistoryReplay();
		auto start = replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"start","data":{"toolCallId":"child","parentToolCallId":"parent"}}`, 1);
		assert(jsonParse!ItemStartedEvent(start[0].translated).parent_tool_use_id == "parent");

		auto events = replay.translateHistoryLine(
			`{"type":"tool.execution_complete","id":"done","data":{"toolCallId":"child","parentToolCallId":"wrong-parent"}}`, 2);
		assert(jsonParse!TurnStopEvent(events[$ - 1].translated).parent_tool_use_id == "parent");
		events = replay.translateHistoryLine(
			`{"type":"tool.execution_complete","id":"unmatched","data":{"toolCallId":"child","parentToolCallId":"wrong-parent"}}`, 3);
		assert(jsonParse!TurnStopEvent(events[$ - 1].translated).parent_tool_use_id.length == 0);
	}

	unittest
	{
		auto replay = (new CopilotAgent).createHistoryReplay();
		replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"start","data":{"toolCallId":"child","parentToolCallId":"parent"}}`, 1);
		replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"start2","data":{"toolCallId":"child2","parentToolCallId":"parent"}}`, 2);
		enum end = `{"type":"assistant.turn_end","id":"turn-end","data":{}}`;
		auto events = replay.translateHistoryLine(end, 3);
		assert(events.length == 4);
		assert(jsonParse!ItemCompletedEvent(events[0].translated).item_id == "child");
		assert(jsonParse!ItemCompletedEvent(events[1].translated).item_id == "child2");
		assert(jsonParse!TurnStopEvent(events[2].translated).parent_tool_use_id == "parent");
		assert(translatedEventHead(events[3].translated).type == "turn/result");
		assert(replay.translateHistoryLine(end, 4).length == 1);

		auto root = replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"root-start","data":{"toolCallId":"root"}}`, 5);
		assert(root.length == 1);
		assert(jsonParse!ItemStartedEvent(root[0].translated).parent_tool_use_id.length == 0);
		auto late = replay.translateHistoryLine(
			`{"type":"tool.execution_complete","id":"late","data":{"toolCallId":"child"}}`, 6);
		assert(late.length == 2);
		assert(jsonParse!ItemCompletedEvent(late[0].translated).item_id == "child");
		assert(jsonParse!ItemResultEvent(late[1].translated).item_id == "child");
	}

	@("a late Copilot root completion does not stop the next turn")
	unittest
	{
		auto replay = (new CopilotAgent).createHistoryReplay();
		auto start = replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"old-start","data":{"toolCallId":"old"}}`, 1);
		assert(jsonParse!ItemStartedEvent(start[0].translated).parent_tool_use_id.length == 0);
		auto end = replay.translateHistoryLine(
			`{"type":"assistant.turn_end","id":"turn-end","data":{}}`, 2);
		assert(translatedEventHead(end[$ - 1].translated).type == "turn/result");
		auto next = replay.translateHistoryLine(
			`{"type":"tool.execution_start","id":"next-start","data":{"toolCallId":"next"}}`, 3);
		assert(jsonParse!ItemStartedEvent(next[0].translated).item_id == "next");

		auto late = replay.translateHistoryLine(
			`{"type":"tool.execution_complete","id":"old-done","data":{"toolCallId":"old"}}`, 4);
		assert(late.length == 2);
		assert(jsonParse!ItemCompletedEvent(late[0].translated).item_id == "old");
		assert(jsonParse!ItemResultEvent(late[1].translated).item_id == "old");
	}

	// ---- History / fork ----

	string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		enforce(profile.driver == driver,
			"Copilot history profile driver does not match Copilot");
		enforce(sessionId.length > 0,
			"Copilot history path requires a session ID");
		return buildPath(profile.root, "session-state", sessionId, "events.jsonl");
	}

	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile)
	{
		// Copilot session paths are fully derivable, so a locator learned
		// elsewhere must agree with the derivation.
		enforce(path == historyPath(sessionId, profile),
			"Copilot history registration does not match its derived path");
	}

	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile)
	{
		return historyPath(sessionId, profile);
	}

	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		return null;
	}

	private struct HistoryToolScope
	{
		string parent;
		bool swept;
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		HistoryToolScope[string] toolScopes;
		return HistoryReplay((line, lineNum) => translateHistoryLine(line, lineNum, toolScopes));
	}

	private static TranslatedEvent[] translateHistoryLine(string line, int lineNum,
		ref HistoryToolScope[string] toolScopes)
	{
		import std.uuid : randomUUID;

		CpPersistedEventBase base;
		try base = jsonParse!CpPersistedEventBase(line);
		catch (Exception)
			return null;

		if (base.type is null)
			return null;

		import cydo.protocol : parseIso8601Timestamp;
		auto ts = base.timestamp.isNull ? AbsTime.init : parseIso8601Timestamp(base.timestamp.get);

		string[] evStrings;
		switch (base.type)
		{
			case "session.start":
			{
				CpSessionStartEvent ev;
				try ev = jsonParse!CpSessionStartEvent(line);
				catch (Exception) {}
				SessionInitEvent initEv;
				initEv.session_id      = ev.data.sessionId.length > 0 ? ev.data.sessionId : base.id;
				initEv.model           = ev.data.selectedModel;
				initEv.cwd             = ev.data.context.cwd;
				initEv.tools           = [];
				initEv.agent_version   = "";
				initEv.permission_mode = "dangerously-skip-permissions";
				initEv.agent           = "copilot";
				evStrings = [toJson(initEv)];
				break;
			}
			case "user.message":
			{
				CpUserMsgEvent ev;
				try ev = jsonParse!CpUserMsgEvent(line);
				catch (Exception) {}
				ContentBlock cb;
				cb.type = "text";
				cb.text = ev.data.content;
				ItemStartedEvent startEv;
				startEv.item_id   = "cp-user-" ~ (base.id.length > 0 ? base.id : randomUUID().toString());
				startEv.item_type = "user_message";
				startEv.content   = [cb];
				startEv.uuid      = base.id;
				evStrings = [toJson(startEv)];
				break;
			}
			case "assistant.message":
			{
				@JSONPartial static struct CpAsstData { string content; }
				@JSONPartial static struct CpAsstEvent { CpAsstData data; }
				CpAsstEvent ev;
				try ev = jsonParse!CpAsstEvent(line);
				catch (Exception) {}
				if (ev.data.content.length == 0)
					return null;
				auto itemId = "cp-text-" ~ randomUUID().toString();
				ItemStartedEvent startEv;
				startEv.item_id   = itemId;
				startEv.item_type = "text";
				startEv.text      = ev.data.content;

				ItemCompletedEvent compEv;
				compEv.item_id = itemId;
				compEv.text    = ev.data.content;

				TurnStopEvent tsEv;
				tsEv.uuid = base.id;
				evStrings = [toJson(startEv), toJson(compEv), toJson(tsEv)];
				break;
			}
			case "tool.execution_start":
			{
				@JSONPartial static struct CpToolStart
				{
					string toolCallId;
					string toolName;
					string mcpToolName;
					string parentToolCallId;
					JSONFragment arguments;
				}
				@JSONPartial static struct CpToolStartEvent { CpToolStart data; }
				CpToolStartEvent ev;
				try ev = jsonParse!CpToolStartEvent(line);
				catch (Exception) {}
				import std.algorithm : startsWith;
				auto toolId = ev.data.toolCallId.length > 0 ? ev.data.toolCallId : base.id;
				auto toolName = ev.data.mcpToolName.length > 0 ? ev.data.mcpToolName
					: ev.data.toolName.length > 0 ? ev.data.toolName : "unknown";
				auto inputFrag = ev.data.arguments;
				string inputJson = inputFrag.json !is null && inputFrag.json.length > 0
					? inputFrag.json : `{}`;

				ItemStartedEvent startEv;
				startEv.item_id   = toolId;
				startEv.item_type = "tool_use";
				if (toolName.startsWith("cydo-"))
				{
					startEv.name        = toolName[5 .. $];
					startEv.tool_server = "cydo";
					startEv.tool_source = "mcp";
				}
				else
					startEv.name = toolName;
				startEv.input     = JSONFragment(inputJson);
				startEv.parent_tool_use_id = ev.data.parentToolCallId;
				toolScopes[toolId] = HistoryToolScope(ev.data.parentToolCallId);

				evStrings = [toJson(startEv)];
				break;
			}
			case "tool.execution_complete":
			{
				@JSONPartial static struct CpToolComplete
				{
					string toolCallId;
					JSONFragment result;
				}
				@JSONPartial static struct CpToolCompleteEvent { CpToolComplete data; }
				CpToolCompleteEvent ev;
				try ev = jsonParse!CpToolCompleteEvent(line);
				catch (Exception) {}
				auto toolId = ev.data.toolCallId.length > 0 ? ev.data.toolCallId : base.id;
				string outputText = .extractResultText(ev.data.result);

				ItemCompletedEvent compEv;
				compEv.item_id = toolId;

				ItemResultEvent resEv;
				resEv.item_id = toolId;
				ContentBlock resCb;
				resCb.type = "text";
				resCb.text = outputText;
				resEv.content = JSONFragment(toJson([resCb]));
				const scopeInfo = toolScopes.get(toolId, HistoryToolScope.init);
				toolScopes.remove(toolId);
				evStrings = [toJson(compEv), toJson(resEv)];
				// Turn end already closed a swept scope. An unmatched
				// completion keeps its root stop.
				if (!scopeInfo.swept)
					evStrings ~= toJson(TurnStopEvent(parent_tool_use_id: scopeInfo.parent));
				break;
			}
			case "assistant.turn_end":
			{
				import std.algorithm : sort, uniq;

				string[] parents;
				foreach (toolId; toolScopes.keys.sort())
				{
					auto scopeInfo = toolId in toolScopes;
					if (scopeInfo.swept)
						continue;
					scopeInfo.swept = true;
					if (scopeInfo.parent.length == 0)
						continue; // The result below closes the root.
					evStrings ~= toJson(ItemCompletedEvent(item_id: toolId));
					parents ~= scopeInfo.parent;
				}
				foreach (parent; parents.sort().uniq())
					evStrings ~= toJson(TurnStopEvent(parent_tool_use_id: parent));

				TurnResultEvent histTrEv;
				histTrEv.subtype        = "success";
				histTrEv.is_error       = false;
				histTrEv.num_turns      = 1;
				histTrEv.duration_ms    = 0;
				histTrEv.usage          = UsageInfo(0, 0);
				evStrings ~= toJson(histTrEv);
				break;
			}
			case "subagent.started":
			case "permission.completed":
				return null;
			default:
				return null;
		}

		// Wrap each translated string with the original JSONL line as raw source.
		TranslatedEvent[] events;
		foreach (e; evStrings)
			events ~= TranslatedEvent(e, line, ts);
		return events;
	}

	bool isTurnResult(string translated)
	{
		return translatedEventHead(translated).type == "turn/result";
	}

	bool isHistoryPrompt(string rawLine)
	{
		@JSONPartial static struct TypeProbe { string type; }
		try { return jsonParse!TypeProbe(rawLine).type == "user.message"; }
		catch (Exception) { return false; }
	}

	Nullable!AbsTime workRecordTime(string rawLine)
	{
		import cydo.protocol : parseIso8601Timestamp;

		auto record = jsonParse!CpPersistedEventBase(rawLine);
		enforce(record.type.length != 0, "Copilot history record has no type");
		auto timestamp = record.timestamp.isNull ? Nullable!AbsTime.init
			: Nullable!AbsTime(parseIso8601Timestamp(record.timestamp.get));
		switch (record.type)
		{
			case "user.message":
			case "assistant.message":
			case "tool.execution_start":
			case "tool.execution_complete":
			case "assistant.turn_end":
				return timestamp;
			default:
				return Nullable!AbsTime.init;
		}
	}

	string rewriteSessionId(string line, string oldId, string newId)
	{
		// events.jsonl session ID is the directory name, not embedded per-line.
		return line;
	}

	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return null; // Copilot histories are linear
	}

	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
	{
		import cydo.foundation.text.jsonl : jsonlRows;

		@JSONPartial static struct TypeIdProbe { string type; string id;
			@JSONPartial static struct Data { string content; }
			Data data; }

		PersistedHistoryBoundary[] ids;
		foreach (line; content.jsonlRows)
		{
			if (line.length == 0)
				continue;
			try
			{
				auto probe = jsonParse!TypeIdProbe(line);
				if (probe.type != "user.message" && probe.type != "assistant.message")
					continue;
				if (probe.type == "user.message" && isSystemFramed(systemKeyword_, probe.data.content))
					continue;
				if (probe.id.length > 0)
					ids ~= PersistedHistoryBoundary(probe.id,
						probe.type == "user.message" ? PersistedHistoryBoundaryKind.user : PersistedHistoryBoundaryKind.agent_turn, null);
			}
			catch (Exception) {}
		}
		return ids;
	}

	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText)
	{
		// Native SDK tool dispatch (at handleToolCall/toolDispatch_) never reaches
		// transport.d's interrupted MCP path; continuation e2e coverage pins its
		// already-successful tool.execution_complete record instead.
		return null;
	}

	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
	{
		return null; // Copilot keeps pending sends in process without persisting queue records.
	}

	bool forkIdMatchesLine(string line, int lineNum, string forkId)
	{
		return historyRecordIdMatchesLine(line, lineNum, forkId);
	}

	@property bool supportsJsonlMessageEditing() const { return false; }

	bool historyRecordIdMatchesLine(string line, int lineNum, string forkId)
	{
		@JSONPartial
		static struct IdProbe
		{
			string id;
		}

		try
		{
			auto probe = jsonParse!IdProbe(line);
			return probe.id == forkId;
		}
		catch (Exception)
			return false;
	}

	bool isForkableLine(string line)
	{
		@JSONPartial static struct TypeProbe { string type; }
		try
		{
			auto type = jsonParse!TypeProbe(line).type;
			return type == "user.message" || type == "assistant.message";
		}
		catch (Exception)
			return false;
	}

	@property bool needsBash() { return true; }
	@property bool supportsLiveModelChange() { return false; }

	@property const(string)[] effortLevels() { return null; }

	@property bool supportsDeveloperPrompt() { return true; }

	RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch)
	{
		return RewindResult(false, "File revert is not supported for Copilot sessions");
	}

	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch, string workspace)
	{
		import std.file : copy, exists, mkdirRecurse, rmdirRecurse;
		import std.uuid : randomUUID;

		auto p = new Promise!string;
		auto session = new OneShotCopilotSession(p);

		auto model = resolveModelSpec(modelClass).model;
		auto cwd = launch.workDir.length > 0 ? launch.workDir
			: (sharedWorkDir_.length > 0 ? sharedWorkDir_ : ".");

		auto sessionId = randomUUID().toString();

		// Spawn and wire up our own one-shot SdkProcess.
		void startOwnProcess()
		{
			auto copilotBin = launch.executablePath.length > 0
				? launch.executablePath
				: executableName(launch.sandbox.env);
			string[] copilotArgs = [copilotBin, "--headless", "--no-auto-update", "--stdio"];
			assert(launch.nativeHistoryProfile.driver == driver
				&& launch.nativeHistoryProfile.root.length > 0);
			auto profile = launch.nativeHistoryProfile.root;
			auto configDir = buildPath(profile, "oneshot", sessionId);
			void removeConfigDir()
			{
				if (!exists(configDir))
					return;
				try
					rmdirRecurse(configDir);
				catch (Exception e)
					warningf("Failed to remove Copilot one-shot directory %s: %s", configDir, e.msg);
			}

			SdkProcess srv;
			try
			{
				mkdirRecurse(configDir);
				auto config = buildPath(profile, "config.json");
				if (exists(config))
					copy(config, buildPath(configDir, "config.json"));
				srv = new SdkProcess(SandboxInitLaunch(launch.wrapperPrefix, copilotArgs),
					null, null, "copilot", &removeConfigDir);
			}
			catch (Exception e)
			{
				removeConfigDir();
				return session.handleStartupFailure(e);
			}

			startOneShotSession(srv, session, sessionId, model, cwd, prompt, configDir);
		}

		// If the shared server exists and is still initializing, wait for it to
		// reach ready state (extraction complete) before spawning our own process.
		// This avoids the race condition where two copilot processes try to
		// self-extract to the same ~/.cache/copilot/pkg/ directory simultaneously.
		// If the shared server is already ready or doesn't exist, start immediately.
		if (sharedSdkServer_ !is null && !sharedSdkServer_.dead
			&& sharedSdkServer_.state == SdkProcess.State.initializing)
		{
			sharedSdkServer_.onReady(&startOwnProcess, &session.handleStartupFailure);
		}
		else
		{
			startOwnProcess();
		}

		return p;
	}
}

unittest
{
	auto agent = new CopilotAgent;
	assert(agent.repairInterruptedToolCall([`{"type":"tool.execution_complete"}`],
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

	auto scratch = TestDir("cp");
	auto root = scratch.path;

	auto home = buildPath(root, "home");
	auto copilotHome = buildPath(home, "configured-copilot-home");
	auto executableDir = buildPath(root, "bin");
	auto executable = buildPath(executableDir, "copilot");
	mkdirRecurse(copilotHome);
	mkdirRecurse(executableDir);
	write(executable, "#!/bin/sh\nexit 0\n");
	execute(["chmod", "+x", executable]);
	auto scopedEnvironment = ScopedEnv([
		"HOME": home,
		"COPILOT_HOME": copilotHome,
		"COPILOT_GITHUB_TOKEN": "test-copilot-token",
		"GH_TOKEN": "test-gh-token",
		"GITHUB_TOKEN": "test-github-token",
		"COPILOT_MODEL": "test-copilot-model",
		"HTTPS_PROXY": "http://copilot.test.invalid:8080",
		"NODE_TLS_REJECT_UNAUTHORIZED": "0",
		"PATH": executableDir,
	]);

	auto agent = new CopilotAgent;
	auto cydoDir = cydoBinaryDir();
	assert(cydoDir.length > 0);

	SandboxConfig global;
	global.paths = [
		executableDir: PathMode.rw,
		cydoDir: PathMode.always_rw,
	];
	global.env = [
		"CYDO_COPILOT_BIN": executable,
		"PATH": executableDir,
	];
	auto executableMounts = executableMountPaths(resolveExecutablePath(executable, global.env));
	assert(executableMounts.length == 1);
	assert(executableMounts[0] == executableDir);
	AgentSandboxConfig agentSandbox;
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env) {
		agent.configureSandbox(paths, env);
	};
	agentSandbox.agentName = "copilot";
	agentSandbox.workspaceName = "test";
	auto resolved = resolveSandbox(global, SandboxConfig.init, SandboxConfig.init,
		agentSandbox, "");

	auto executableView = resolved.paths.exact(executableDir).get;
	assert(executableView.declaration.get.mode == PathMode.rw);
	assert(executableView.effectiveMode == PathMode.rw);
	auto cydoView = resolved.paths.exact(cydoDir).get;
	assert(cydoView.declaration.get.mode == PathMode.always_rw);
	assert(cydoView.effectiveMode == PathMode.always_rw);

	// Native history is materialized by prepareProcessLaunch, not while the
	// driver configures executable visibility and credential passthrough.
	assert(resolved.paths.exact(copilotHome).isNull);
	auto nativeRule = agent.nativeHistoryRule;
	assert(nativeRule.driver == AgentDriver.copilot);
	assert(nativeRule.profileEnvName == "COPILOT_HOME");
	assert(nativeRule.homeRelativeDefault == ".copilot");
	assert(nativeRule.homeSupportRequirements.length == 0);
	assert(resolved.env["PATH"] == executableDir);
	assert(("COPILOT_HOME" in resolved.env) is null);
	assert(resolved.env["COPILOT_GITHUB_TOKEN"] == "test-copilot-token");
	assert(resolved.env["GH_TOKEN"] == "test-gh-token");
	assert(resolved.env["GITHUB_TOKEN"] == "test-github-token");
	assert(resolved.env["COPILOT_MODEL"] == "test-copilot-model");
	assert(resolved.env["HTTPS_PROXY"] == "http://copilot.test.invalid:8080");
	assert(resolved.env["NODE_TLS_REJECT_UNAUTHORIZED"] == "0");

	// A configured profile selector remains in the resolved child environment,
	// but configureSandbox must not turn it into a native-history mount.
	auto configuredCopilotHome = buildPath(home, "sandbox-copilot-home");
	SandboxConfig configuredGlobal;
	configuredGlobal.env = [
		"CYDO_COPILOT_BIN": executable,
		"PATH": executableDir,
		"COPILOT_HOME": configuredCopilotHome,
	];
	auto configuredResolved = resolveSandbox(configuredGlobal, SandboxConfig.init,
		SandboxConfig.init, agentSandbox, "");
	assert(configuredResolved.paths.exact(configuredCopilotHome).isNull);
	assert(configuredResolved.paths.exact(copilotHome).isNull);
	assert(configuredResolved.env["COPILOT_HOME"] == configuredCopilotHome);

	// Missing launch values do not inherit host COPILOT_HOME during driver setup.
	SandboxPaths defaultPaths;
	string[string] defaultEnv = ["CYDO_COPILOT_BIN": executable];
	agent.configureSandbox(defaultPaths, defaultEnv);
	assert(defaultEnv["PATH"] == executableDir);
	assert(("COPILOT_HOME" in defaultEnv) is null);
	assert(defaultPaths.exact(copilotHome).isNull);
	assert(defaultEnv["COPILOT_GITHUB_TOKEN"] == "test-copilot-token");
	assert(defaultEnv["GH_TOKEN"] == "test-gh-token");
	assert(defaultEnv["GITHUB_TOKEN"] == "test-github-token");
	assert(defaultEnv["COPILOT_MODEL"] == "test-copilot-model");
	assert(defaultEnv["HTTPS_PROXY"] == "http://copilot.test.invalid:8080");
	assert(defaultEnv["NODE_TLS_REJECT_UNAUTHORIZED"] == "0");
	foreach (path; executableMounts)
		assert(defaultPaths.exact(path).get.effectiveMode == PathMode.ro);

	// Writable ancestors satisfy read visibility without producing a child mount.
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"copilot test", "pre-existing host access");
	SandboxPaths ancestorPaths;
	auto executableParent = dirName(executableDir);
	ancestorPaths.require(executableParent, PathAccess.rw, origin);
	string[string] ancestorEnv = [
		"CYDO_COPILOT_BIN": executable,
		"PATH": executableDir,
	];
	agent.configureSandbox(ancestorPaths, ancestorEnv);
	assert(ancestorPaths.exact(executableParent).get.effectiveMode == PathMode.rw);
	assert(ancestorPaths.exact(executableDir).isNull);
}

private CopilotSession attachSession(SdkProcess server, int tid,
	string sessionId, string resumeSessionId, string model, string workDir,
	string[] cmdPrefix, ToolDispatchFn toolDispatch,
	void delegate(string, McpResult) onToolResultDelivered,
	void delegate(string, McpResult) onToolResultDeliveryFailed, SessionConfig config)
{
	auto session = new CopilotSession(server, tid, sessionId, model, workDir,
		cmdPrefix, toolDispatch, config.agentName);
	session.onToolResultDelivered_ = onToolResultDelivered;
	session.onToolResultDeliveryFailed_ = onToolResultDeliveryFailed;

	// Register before sending create/resume so events can be routed immediately.
	server.registerSession(sessionId, session);

	void failSetup(Exception e)
	{
		if (server.dead)
		{
			session.recordStartupFailure(e);
			return;
		}
		server.unregisterSession(sessionId);
		session.handleStartupFailure(e);
	}

	server.onReady(() {
		if (session.inputClosed)
			return;
		server.requireAuthentication().then(() {
			if (resumeSessionId.length > 0)
			{
				// session.resume replays history; set replayMode to suppress events.
				session.startReplay();
				return server.sendRequest("session.resume",
					buildSessionResumeParams(sessionId, model, config))
				.then((JsonRpcResponse resp) {
					if (resp.isError)
					{
						warningf("session.resume error: %s", resp.error.get.message);
						session.replayMode = false;
						ProcessStderrEvent resumeErrEv;
						resumeErrEv.text = "session.resume error: " ~ resp.error.get.message;
						session.emitEvent(toJson(resumeErrEv));
						throw new Exception(resumeErrEv.text);
					}
					// Confirmed exit will settle the registered session.
					if (!session.inputClosed)
						session.onSessionStarted(model, workDir, true);
				});
			}
			return server.sendRequest("session.create",
				buildSessionCreateParams(sessionId, model, workDir, config))
			.then((JsonRpcResponse resp) {
				if (resp.isError)
					throw new Exception("session.create error: " ~ resp.error.get.message);
				// Confirmed exit will settle the registered session.
				if (!session.inputClosed)
					session.onSessionStarted(model, workDir);
			});
		}).except(&failSetup).ignoreResult();
	}, &failSetup);

	return session;
}

// ---------------------------------------------------------------------------
// CopilotSession — one Copilot session, implementing AgentSession + SdkSessionHandler.
// ---------------------------------------------------------------------------

class CopilotSession : AgentSession, SdkSessionHandler
{
	Promise!void setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }

	private SdkProcess server;
	private int tid;
	private string sessionId;
	private string model;
	private string workDir;
	private string[] cmdPrefix_;
	private bool alive_;
	private string startupFailure_;
	private bool turnInProgress;
	private bool turnAborted;
	private bool replayMode; // true during session.resume replay
	private bool closing_;
	// Tool dispatch is unordered by contract, like the MCP side channel.
	private ToolDispatchFn toolDispatch_;
	private void delegate(string, McpResult) onToolResultDelivered_;
	private void delegate(string, McpResult) onToolResultDeliveryFailed_;

	// Streaming state: item tracking for item-based protocol.
	private int nextItemIndex;

	// Active streaming item for text/thinking (sequential — at most one at a time).
	private struct ActiveTextItem
	{
		string id;    // item_id
		string type;  // "text" or "thinking"
		string text;  // accumulated content
		string parentToolCallId; // parent tool_use id for sub-agent nesting
	}
	private ActiveTextItem activeTextItem;

	// In-flight tool calls (parallel — multiple may be active simultaneously).
	private struct ToolItem
	{
		string id;    // item_id (= toolCallId)
		string name;  // tool name
		string input; // tool input JSON
		string text;  // accumulated output (currently unused for streaming)
		string parentToolCallId; // parent tool_use id for sub-agent nesting
		bool externallyHandled;  // completed by handleExternalToolRequested
	}
	private ToolItem[string] activeTools; // keyed by toolCallId

	private string lastResultText;  // last completed text content, for turn/result
	private string[] nestedTurnScopes_;
	private string currentRawJson_; // raw event data.json from handleEvent, for _raw injection
	private AbsTime currentEventTs_; // timestamp of the current live event
	private string currentSubagentParent_;  // toolCallId of current sub-agent parent (task tool)
	private string currentAssistantMessageId_;
	private string activeTurnNamespace_;

	private bool sessionReady_; // true after session.create/resume response
	private bool pauseReady_;
	private void delegate() pauseAvailabilityChanged;
	@property void onPauseAvailabilityChanged(void delegate() callback)
	{
		pauseAvailabilityChanged = callback;
	}
	private string agentName_;
	private string copilotVersion_;
	private void delegate(string sessionId) nativeSessionStartedHandler_;
	private void delegate(string sessionId) nativeSessionPersistedHandler_;
	private bool nativeSessionPersisted_;
	private bool nativeSessionStartedNotified_;

	// Each message owns its settlement while it waits for readiness, a turn,
	// or the correlated session.send response.
	private static final class PendingMessage
	{
		ContentBlock[] content;
		string text;
		string correlationId;
		bool isContextBootstrap;
		Promise!AgentSubmissionReceipt promise;
		bool settled;
		bool nativeEchoSeen;
		SessionOutput.Barrier echoBarrier;
		bool cancelled;

		this(const(ContentBlock)[] content, string text, string correlationId,
			bool isContextBootstrap)
		{
			this.content = content.dup;
			this.text = text;
			this.correlationId = correlationId;
			this.isContextBootstrap = isContextBootstrap;
			this.promise = new Promise!AgentSubmissionReceipt;
			this.echoBarrier = new SessionOutput.Barrier;
		}
	}
	private PendingMessage[] pendingMessages;
	package(cydo) PendingMessage[] inFlightMessages;
	private PendingMessage[] expectedUserMessages;
	private bool[string] matchedUserEchoIds;

	// Callbacks
	private SessionOutput output_;
	package void delegate(string line) stderrHandler_;
	private void delegate(int status) exitHandler_;
	private Nullable!ExecFailure execFailure_;
	private Nullable!MemoryKill memoryKill_;
	private void delegate() toolCallsAbandonedHandler_;

	this(SdkProcess server, int tid, string sessionId, string model, string workDir,
		string[] cmdPrefix = null, ToolDispatchFn toolDispatch = null, string agentName = null)
	{
		this.server = server;
		this.tid = tid;
		this.sessionId = sessionId;
		this.model = model;
		this.workDir = workDir;
		this.cmdPrefix_ = cmdPrefix;
		this.toolDispatch_ = toolDispatch;
		this.alive_ = true;
		this.output_ = new SessionOutput;
		this.agentName_ = agentName;
	}

	/// Called to suppress events during session.resume history replay.
	package void startReplay()
	{
		replayMode = true;
	}

	/// Called when session.create or session.resume response arrives.
	package void onSessionStarted(string m, string wd, bool resumed = false)
	{
		this.model = m;
		this.workDir = wd;
		replayMode = false; // Done with replay (or was never in it)
		turnInProgress = false;
		sessionReady_ = true;
		nestedTurnScopes_ = null;

		// Emit synthetic session/init.
		notifyNativeSessionStarted();
		if (resumed)
			notifyNativeSessionPersisted();
		SessionInitEvent initEv;
		initEv.session_id      = sessionId;
		initEv.model           = model;
		initEv.cwd             = workDir;
		initEv.tools           = [];
		initEv.agent_version   = "";
		initEv.permission_mode = "dangerously-skip-permissions";
		initEv.agent           = "copilot";
		initEv.agent_name      = agentName_;

		emitEvent(toJson(initEv));
		// The init event lets the task runner persist the confirmed native ID.
		output_.afterHeld(() {
			pauseReady_ = true;
			if (pauseAvailabilityChanged !is null)
				server.whenLaunchSettled(pauseAvailabilityChanged);
		});

		// Drain queued messages now that the session is ready.
		drainPendingMessages();
	}

	private void rejectSubmission(PendingMessage submission, Exception error)
	{
		assert(!submission.nativeEchoSeen, "Copilot cannot reject an echoed submission");
		if (submission.settled)
			return;
		submission.settled = true;
		submission.promise.reject(error);
	}

	private void removeInFlightMessage(PendingMessage submission)
	{
		foreach (i, candidate; inFlightMessages)
			if (candidate is submission)
			{
				inFlightMessages = inFlightMessages[0 .. i] ~ inFlightMessages[i + 1 .. $];
				return;
			}
		assert(false, "Copilot submission response has no in-flight record");
	}

	private void removeExpectedUserMessage(PendingMessage submission)
	{
		foreach (i, expected; expectedUserMessages)
			if (expected is submission)
			{
				expectedUserMessages = expectedUserMessages[0 .. i]
					~ expectedUserMessages[i + 1 .. $];
				return;
			}
		assert(false, "Copilot submission response has no expected user echo");
	}

	private void fulfillSubmission(PendingMessage submission)
	{
		if (submission.settled)
			return;
		submission.settled = true;
		submission.promise.fulfill(AgentSubmissionReceipt.appServerAccepted);
		output_.commit(submission.echoBarrier);
	}

	private void rejectQueuedMessages(Exception error)
	{
		auto queued = pendingMessages;
		pendingMessages = null;
		foreach (submission; queued)
			rejectSubmission(submission, error);
	}

	private void rejectUnsettledMessages(Exception error)
	{
		rejectQueuedMessages(error);
		auto inFlight = inFlightMessages;
		inFlightMessages = null;
		expectedUserMessages = null;
		foreach (submission; inFlight)
			if (submission.nativeEchoSeen)
				fulfillSubmission(submission);
			else
				rejectSubmission(submission, error);
	}

	private void resetRejectedSubmission()
	{
		turnInProgress = false;
		nextItemIndex = 0;
		activeTextItem = ActiveTextItem.init;
		activeTools = null;
		nestedTurnScopes_ = null;
		lastResultText = null;
		currentAssistantMessageId_ = null;
		currentSubagentParent_ = null;
		activeTurnNamespace_ = null;
	}

	private void drainPendingMessages()
	{
		output_.whenIdle(&drainReady);
	}

	private void drainReady()
	{
		if (inputClosed || !sessionReady_ || turnInProgress
			|| pendingMessages.length == 0)
			return;
		auto submission = pendingMessages[0];
		pendingMessages = pendingMessages[1 .. $];
		submitMessage(submission);
	}

	private void submitMessage(PendingMessage submission)
	{
		assert(sessionReady_ && !turnInProgress,
			"Copilot submission requires a ready idle session");
		turnInProgress = true;
		nextItemIndex = 0;
		activeTextItem = ActiveTextItem.init;
		activeTools = null;
		nestedTurnScopes_ = null;
		inFlightMessages ~= submission;
		expectedUserMessages ~= submission;

		SessionSendParams params;
		params.sessionId = sessionId;
		params.prompt = submission.text;
		try
		{
			server.sendRequest("session.send", toJson(params))
				.then((JsonRpcResponse response) {
					if (response.isError && submission.nativeEchoSeen)
						assert(false, "Copilot rejected a submission it already echoed");
					if (!alive_)
						return;
					removeInFlightMessage(submission);
					if (response.isError)
					{
						removeExpectedUserMessage(submission);
						resetRejectedSubmission();
						rejectSubmission(submission,
							new Exception(response.error.get.message));
						drainPendingMessages();
						return;
					}
					fulfillSubmission(submission);
				}, (Exception e) {
					// Transport retirement leaves written submissions to confirmed exit.
					if (server.dead || !alive_)
						return;
					removeInFlightMessage(submission);
					removeExpectedUserMessage(submission);
					resetRejectedSubmission();
					rejectSubmission(submission, e);
					drainPendingMessages();
				}).ignoreResult();
		}
		catch (Exception e)
		{
			assert(!submission.nativeEchoSeen,
				"Copilot synchronous send failure followed a native echo");
			removeInFlightMessage(submission);
			removeExpectedUserMessage(submission);
			resetRejectedSubmission();
			rejectSubmission(submission, e);
			drainPendingMessages();
		}
	}

	// ----- AgentSession interface -----

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception(
				closing_ ? "Copilot session input is closed" : "Copilot session is no longer alive"));

		// Extract text (only text blocks supported; throw on others).
		string text;
		foreach (ref b; content)
		{
			if (b.type == "text") text ~= b.text;
			else throw new Exception("Unsupported content block type for Copilot: " ~ b.type);
		}

		auto submission = new PendingMessage(content, text, correlationId,
			isContextBootstrap);

		pendingMessages ~= submission;
		drainPendingMessages();
		return submission.promise;
	}

	void invalidatePendingSubmittedMessages()
	{
		if (!alive_)
			return;
		auto error = new SubmissionHistoryCancelled("Copilot message submission was invalidated");
		rejectQueuedMessages(error);
		foreach (submission; expectedUserMessages)
		{
			submission.cancelled = true;
			rejectSubmission(submission, error);
		}
		foreach (submission; inFlightMessages)
			if (submission.nativeEchoSeen && !submission.settled)
				fulfillSubmission(submission);
	}

	@property bool supportsImages() const { return false; }

	void interrupt()
	{
		if (!inputClosed)
			abortTurn();
	}

	private void abortTurn()
	{
		if (server.inputClosed || sessionId.length == 0)
			return;
		SessionIdParams abortP;
		abortP.sessionId = sessionId;
		server.sendRequest("session.abort", toJson(abortP))
		.then((JsonRpcResponse response) {
			if (response.isError)
				warningf("session.abort failed: %s", response.error.get.message);
		}, (Exception e) {
			warningf("session.abort failed: %s", e.msg);
		}).ignoreResult();
	}

	bool kill()
	{
		if (!server.kill())
			return false;
		return true;
	}

	void end(EndMode mode)
	{
		server.thawForEnd();
		if (inputClosed && mode != EndMode.terminate)
			return;
		closing_ = true;
		scope (exit)
		{
			if (mode == EndMode.terminate)
				server.terminate();
			else
				server.shutdown();
		}
		rejectQueuedMessages(new Exception(
			"Copilot session closed before accepting message submission"));
		if (mode != EndMode.terminate)
			abortTurn();
		beginEnding(EndingCause.requested, "ending Copilot session");
	}

	private SessionEnding ending_;
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }

	void beginEnding(EndingCause cause, string reason)
	{
		if (ending_.begin(cause))
			ending_.notify(reason);
	}
	@property string pauseUnavailable() const
	{
		return pauseReady_ ? server.pauseUnavailable : "Task is starting";
	}

	void signalScopeKill()
	{
		server.signalScopeKill();
	}
	void setFrozen(bool frozen) { server.setFrozen(frozen); }
	@property bool frozen() const { return server.frozen; }
	@property void onHeldReaped(void delegate() callback) { server.onHeldReaped = callback; }

	@property bool canKill() const { return alive_ && server.canKill; }
	private void delegate() reapedHandler_;
	@property void onReaped(void delegate() callback) { reapedHandler_ = callback; }
	void notifyReaped() { if (reapedHandler_) reapedHandler_(); }
	@property string killScope() const { return "SIGKILL the Copilot process"; }

	// Not tracked.
	@property const(BackgroundWork)[] backgroundWork()
	{
		return null;
	}

	@property void onNativeSessionStarted(void delegate(string sessionId) callback)
	{
		nativeSessionStartedHandler_ = callback;
		if (nativeSessionStartedHandler_ && sessionId.length > 0)
		{
			nativeSessionStartedNotified_ = true;
			nativeSessionStartedHandler_(sessionId);
		}
	}

	private void notifyNativeSessionStarted()
	{
		if (nativeSessionStartedNotified_)
			return;
		nativeSessionStartedNotified_ = true;
		if (nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(sessionId);
	}

	mixin ResourceSessionCallbacks;

	@property void onOutput(void delegate(TranslatedEvent) dg) { output_.sink = dg; }
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return execFailure_; }
	@property void onNativeSessionPersisted(void delegate(string sessionId) callback)
	{
		nativeSessionPersistedHandler_ = callback;
		if (nativeSessionPersisted_ && callback)
			callback(sessionId);
	}

	private void notifyNativeSessionPersisted()
	{
		if (nativeSessionPersisted_)
			return;
		nativeSessionPersisted_ = true;
		if (nativeSessionPersistedHandler_)
			nativeSessionPersistedHandler_(sessionId);
	}
	@property Nullable!MemoryKill memoryKill() { return memoryKill_; }
	@property void onStderr(void delegate(string line) dg) { stderrHandler_ = dg; }
	@property void onExit(void delegate(int status) dg) { exitHandler_ = dg; }
	@property void onToolCallsAbandoned(void delegate() dg) { toolCallsAbandonedHandler_ = dg; }
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool inputClosed()
	{
		return !alive_ || closing_ || (server !is null && server.inputClosed);
	}
	@property bool alive() { return alive_; }

	// ----- SdkSessionHandler interface -----

	void handleEvent(SdkEvent event)
	{
		if (!alive_)
			return;
		if (replayMode)
		{
			if (event.type == "session.start")
				handleSessionStart(JSONFragment(event.data.toJson()));
			return;
		}

		import cydo.protocol : parseIso8601Timestamp;
		currentEventTs_ = parseIso8601Timestamp(event.timestamp);
		auto data = JSONFragment(event.data.toJson());
		currentRawJson_ = data.json;
		switch (event.type)
		{
			case "assistant.turn_start":
				handleTurnStart(event.id);
				emitEvent(toJson(TurnWorkingEvent()), toJson(event));
				break;
			case "assistant.message_delta":
				handleMessageDelta(data);
				break;
			case "assistant.message":
				handleAssistantMessage(event.id, data);
				break;
			case "assistant.reasoning_delta":
				handleReasoningDelta(data);
				break;
			case "tool.execution_start":
				handleToolExecutionStart(data);
				break;
			case "tool.execution_complete":
				handleToolExecutionComplete(data);
				break;
			case "user.message":
				handleUserMessage(event.id, data);
				break;
			case "assistant.turn_end":
				handleAssistantTurnEnd();
				break;
			case "abort":
				turnAborted = turnInProgress;
				break;
			case "session.idle":
				handleSessionIdle();
				break;
			case "session.start":
				handleSessionStart(data);
				break;
			case "session.resume":
				handleSessionResume(data);
				break;
			case "session.error":
				handleSessionError(data);
				break;
			case "external_tool.requested":
				handleExternalToolRequested(data);
				break;
			case "subagent.started":
				handleSubagentStarted(data);
				break;
			case "plan":
			case "available_commands_update":
			case "config_option_update":
			case "current_mode_update":
			case "session_info_update":
			case "usage_update":
			case "pending_messages.modified":
			case "session.title_changed":
			case "session.tools_updated":
			case "session.usage_info":
			case "assistant.streaming_delta":
			case "assistant.usage":
			case "external_tool.completed":
			case "permission.completed":
				break;
			default:
				emitEvent(makeUnrecognizedEvent(
					"unknown copilot event: " ~ event.type), currentRawJson_);
				break;
		}
	}

	Promise!SdkPermissionResult handlePermissionRequest(SdkPermissionRequest params)
	{
		if (ending_.begun || inputClosed)
			return resolve(SdkPermissionResult.denied);
		// Auto-approve all permissions (same policy as prior ACP implementation).
		return resolve(SdkPermissionResult("approved"));
	}

	Nullable!SdkPermissionResult permissionEventDecision()
	{
		if (replayMode)
			return Nullable!SdkPermissionResult.init;
		return Nullable!SdkPermissionResult(ending_.begun || inputClosed
			? SdkPermissionResult.denied : permissionDecisionForCopilotVersion(copilotVersion_));
	}

	Promise!SdkToolCallResult handleToolCall(SdkToolCallRequest params)
	{
		if (ending_.begun || inputClosed)
			return resolve(SdkToolCallResult(SdkToolResult("agent input is closed", "failure")));
		if (toolDispatch_ is null)
			return resolve(SdkToolCallResult(SdkToolResult(
				"Tool dispatch not configured", "failure")));

		import std.algorithm : startsWith;

		// Strip cydo- prefix so the backend dispatcher sees canonical names
		// (e.g., "cydo-Task" → "Task", "cydo-Bash" → "Bash").
		auto toolName = params.toolName;
		if (toolName.startsWith("cydo-"))
			toolName = toolName[5 .. $];

		auto result = new Promise!SdkToolCallResult;
		void finish(McpResult reply)
		{
			result.fulfill(SdkToolCallResult(SdkToolResult(
				reply.text, reply.isError ? "failure" : "success")));
			onNextTick(socketManager, {
				// Snapshot delivery before later exit I/O can change liveness.
				const delivered = !inputClosed;
				if (!delivered && onToolResultDeliveryFailed_ is null && reply.settleDelivery !is null)
					output_.afterHeld(() { reply.settleDelivery(false); });
				else
					notifyDelivered(delivered, reply);
			});
		}
		enforce(params.toolCallId.length, "Copilot tool.call is missing toolCallId");
		toolDispatch_(toolName, to!string(tid), params.toolCallId, JSONFragment(params.arguments.toJson()), new ToolCallCancellation)
			.then(&finish)
			.except((Exception e) {
				onNextTick(socketManager, () { throw e; });
			}).ignoreResult();
		return result;
	}

	private void notifyDelivered(bool ok, McpResult reply)
	{
		auto callback = ok ? onToolResultDelivered_ : onToolResultDeliveryFailed_;
		if (callback)
		{
			auto callerTid = to!string(tid);
			output_.afterHeld(() { callback(callerTid, reply); });
		}
	}

	/// Handle external_tool.requested session event (protocol v3).
	/// The copilot binary dispatches custom tool calls as broadcast events
	/// instead of tool.call JSON-RPC requests.  We execute the tool via the
	/// same dispatch path as handleToolCall and send the result back via
	/// session.tools.handlePendingToolCall.
	///
	/// The native start arrives on the same stream before the request and
	/// carries the parent tool ID. Dispatch follows the request in the same
	/// output queue. Only completion and result are emitted here.
	private void handleExternalToolRequested(JSONFragment data)
	{
		import std.algorithm : startsWith;

		if (ending_.begun || inputClosed || toolDispatch_ is null)
			return;

		@JSONPartial static struct ExtToolReq
		{
			string requestId;
			@JSONOptional string toolCallId;
			string toolName;
			JSONFragment arguments;
		}

		ExtToolReq req;
		try req = jsonParse!ExtToolReq(data.json);
		catch (Exception) return;

		if (req.requestId.length == 0 || req.toolName.length == 0)
			return;

		enforce(req.toolCallId.length, "Copilot external_tool.requested is missing toolCallId");

		// Strip cydo- prefix for backend dispatch (same as handleToolCall).
		auto dispatchName = req.toolName;
		if (dispatchName.startsWith("cydo-"))
			dispatchName = dispatchName[5 .. $];
		auto itemId = req.toolCallId;
		auto tool = itemId in activeTools;
		enforce(tool !is null,
			"Copilot external_tool.requested has no preceding tool.execution_start for " ~ itemId);
		tool.externallyHandled = true;
		string inputJson = req.arguments.json.length > 0 ? req.arguments.json : "{}";

		auto rawJson = currentRawJson_; // capture before async dispatch

		output_.afterHeld(() {
			toolDispatch_(dispatchName, to!string(tid), itemId, req.arguments, new ToolCallCancellation)
			.then((McpResult mcpResult) {
				// Emit completion events for the UI.
				ItemCompletedEvent extCompEv;
				extCompEv.item_id = itemId;
				extCompEv.input   = JSONFragment(inputJson);
				emitEvent(toJson(extCompEv), rawJson);

				ItemResultEvent extResEv;
				extResEv.item_id = itemId;
				extResEv.content = JSONFragment(toJson(mcpResult.text));
				emitEvent(toJson(extResEv), rawJson);

				if (inputClosed)
				{
					notifyDelivered(false, mcpResult);
					return;
				}
				HandlePendingToolCallParams tcp;
				tcp.sessionId = sessionId;
				tcp.requestId = req.requestId;
				tcp.result    = ToolCallResultInner(mcpResult.text, mcpResult.isError ? "failure" : "success");
				server.sendRequest("session.tools.handlePendingToolCall", toJson(tcp))
					.then((JsonRpcResponse response) {
						notifyDelivered(!response.isError, mcpResult);
					}, (Exception) {
						notifyDelivered(false, mcpResult);
					}).except((Exception e) {
						onNextTick(socketManager, () { throw e; });
					}).ignoreResult();
			}).except((Exception e) {
				onNextTick(socketManager, () { throw e; });
			}).ignoreResult();
		});
	}

	/// Handle subagent.started — set the current sub-agent parent context
	/// so subsequent text/thinking/tool events are nested under the parent
	/// task tool call.
	private void handleSubagentStarted(JSONFragment data)
	{
		@JSONPartial static struct SubagentStarted
		{
			string toolCallId;
			string agentName;
		}
		SubagentStarted sa;
		try sa = jsonParse!SubagentStarted(data.json);
		catch (Exception) return;

		currentSubagentParent_ = sa.toolCallId;
	}

	void handleStderr(string line)
	{
		if (stderrHandler_)
			stderrHandler_(line);
	}

	private void recordStartupFailure(Exception error)
	{
		startupFailure_ = error.msg;
		// Queued submissions cannot reach the wire after setup fails.
		rejectQueuedMessages(error);
	}

	void handleStartupFailure(Exception error)
	{
		recordStartupFailure(error);
		handleExit(1);
		server.shutdown();
	}

	void handleServerExit(int status, Exception startupError)
	{
		if (exitHandler_ !is null)
		{
			execFailure_ = server.execFailure;
			memoryKill_ = server.memoryKill;
		}
		if (startupError !is null)
			recordStartupFailure(startupError);
		handleExit(status);
	}

	void handleExit(int status)
	{
		alive_ = false;
		rejectUnsettledMessages(new Exception(
			"Copilot session exited before accepting message submission"));
		if (startupFailure_ is null)
			beginEnding(EndingCause.exited, "Copilot session exited");
		else
			beginEnding(EndingCause.startupFailed, startupFailure_);
		if (exitHandler_ is null)
			return;
		auto cb = exitHandler_;
		exitHandler_ = null;
		output_.afterHeld(() { cb(status); });
	}

	// ----- Event handlers -----

	private void emitEvent(string translated, string rawJson = null)
	{
		output_.publish(TranslatedEvent(translated, rawJson.length > 0 ? rawJson : null, currentEventTs_));
	}

	private void handleTurnStart(string eventId)
	{
		assert(eventId.length > 0, "Copilot assistant.turn_start has no native ID");
		assert(currentAssistantMessageId_.length == 0,
			"Copilot assistant message ID leaked into the next sub-turn");
		turnAborted = false;
		turnInProgress = true;
		nextItemIndex = 0;
		activeTextItem = ActiveTextItem.init;
		activeTools = null;
		nestedTurnScopes_ = null;
		currentSubagentParent_ = null;
		activeTurnNamespace_ = sessionId ~ "-" ~ eventId;
	}

	private void handleMessageDelta(JSONFragment data)
	{
		@JSONPartial static struct MsgDelta { string deltaContent; }
		MsgDelta d;
		try d = jsonParse!MsgDelta(data.json);
		catch (Exception) return;

		auto text = d.deltaContent;

		// Start a new text item if we don't have an active one.
		if (activeTextItem.type != "text")
		{
			finalizeActiveTextItem();
			assert(activeTurnNamespace_.length > 0, "Copilot text delta has no active turn namespace");
			auto id = "cp-text-" ~ activeTurnNamespace_ ~ "-" ~ to!string(nextItemIndex++);
			activeTextItem = ActiveTextItem(id, "text", "", currentSubagentParent_);
			ItemStartedEvent textStartEv;
			textStartEv.item_id            = id;
			textStartEv.item_type          = "text";
			textStartEv.parent_tool_use_id = currentSubagentParent_;
			emitEvent(toJson(textStartEv), currentRawJson_);
			recordNestedTurnOutput(textStartEv.parent_tool_use_id);
		}

		activeTextItem.text ~= text;

		if (text.length > 0)
		{
			ItemDeltaEvent textDeltaEv;
			textDeltaEv.item_id    = activeTextItem.id;
			textDeltaEv.delta_type = "text_delta";
			textDeltaEv.content    = text;
			emitEvent(toJson(textDeltaEv), currentRawJson_);
		}
	}

	private void handleReasoningDelta(JSONFragment data)
	{
		@JSONPartial static struct ReasoningDelta { string deltaContent; }
		ReasoningDelta d;
		try d = jsonParse!ReasoningDelta(data.json);
		catch (Exception) return;

		auto text = d.deltaContent;

		// Start a new thinking item if we don't have an active one.
		if (activeTextItem.type != "thinking")
		{
			finalizeActiveTextItem();
			assert(activeTurnNamespace_.length > 0, "Copilot thinking delta has no active turn namespace");
			auto id = "cp-think-" ~ activeTurnNamespace_ ~ "-" ~ to!string(nextItemIndex++);
			activeTextItem = ActiveTextItem(id, "thinking", "", currentSubagentParent_);
			ItemStartedEvent thinkStartEv;
			thinkStartEv.item_id            = id;
			thinkStartEv.item_type          = "thinking";
			thinkStartEv.parent_tool_use_id = currentSubagentParent_;
			emitEvent(toJson(thinkStartEv), currentRawJson_);
			recordNestedTurnOutput(thinkStartEv.parent_tool_use_id);
		}

		activeTextItem.text ~= text;

		if (text.length > 0)
		{
			ItemDeltaEvent thinkDeltaEv;
			thinkDeltaEv.item_id    = activeTextItem.id;
			thinkDeltaEv.delta_type = "thinking_delta";
			thinkDeltaEv.content    = text;
			emitEvent(toJson(thinkDeltaEv), currentRawJson_);
		}
	}

	private void handleToolExecutionStart(JSONFragment data)
	{
		@JSONPartial static struct ToolStart
		{
			string toolCallId;
			string toolName;
			string parentToolCallId;
			JSONFragment arguments;
		}
		ToolStart ts;
		try ts = jsonParse!ToolStart(data.json);
		catch (Exception) return;

		// Finalize any active text/thinking item (tools don't interrupt each other).
		finalizeActiveTextItem();

		import std.algorithm : startsWith;

		auto id = ts.toolCallId;
		auto name = ts.toolName;
		string toolServer;
		string toolSource;
		if (name.startsWith("cydo-"))
		{
			toolServer = "cydo";
			toolSource = "mcp";
			name = name[5 .. $];
		}
		string inputJson = ts.arguments.json !is null && ts.arguments.json.length > 0
			? ts.arguments.json : "{}";

		activeTools[id] = ToolItem(id, name, inputJson, "", ts.parentToolCallId);

		ItemStartedEvent toolStartEv;
		toolStartEv.item_id            = id;
		toolStartEv.item_type          = "tool_use";
		toolStartEv.name               = name;
		if (toolServer.length > 0) { toolStartEv.tool_server = toolServer; toolStartEv.tool_source = toolSource; }
		toolStartEv.parent_tool_use_id = ts.parentToolCallId;
		toolStartEv.input              = JSONFragment(inputJson);
		emitEvent(toJson(toolStartEv), currentRawJson_);
		recordNestedTurnOutput(toolStartEv.parent_tool_use_id);

		// Emit the full input as a single input_json_delta so the UI can
		// display it during streaming.
		bool emptyObject;
		try
		{
			auto arguments = jsonParse!(Nullable!(JSONFragment[string]))(inputJson);
			emptyObject = !arguments.isNull && arguments.get.length == 0;
		}
		catch (Exception) {}

		if (!emptyObject)
		{
			ItemDeltaEvent inputDeltaEv;
			inputDeltaEv.item_id    = id;
			inputDeltaEv.delta_type = "input_json_delta";
			inputDeltaEv.content    = inputJson;
			emitEvent(toJson(inputDeltaEv), currentRawJson_);
		}
	}

	private void handleToolExecutionComplete(JSONFragment data)
	{
		@JSONPartial static struct ToolComplete { string toolCallId; bool success; JSONFragment result; }
		ToolComplete tc;
		try tc = jsonParse!ToolComplete(data.json);
		catch (Exception) return;

		auto p = tc.toolCallId in activeTools;
		if (p is null || p.externallyHandled)
			return;

		// Extract result text: may be a plain string or an object with a
		// "content" / "detailedContent" field (e.g. bash tool results).
		string resultText = extractResultText(tc.result);
		if (resultText.length > 0)
			p.text = resultText;

		// Emit item/completed with final input.
		ItemCompletedEvent tcCompEv;
		tcCompEv.item_id = p.id;
		tcCompEv.input   = JSONFragment(p.input.length > 0 ? p.input : `{}`);
		emitEvent(toJson(tcCompEv), currentRawJson_);
		// Emit item/result with tool output.
		ItemResultEvent tcResEv;
		tcResEv.item_id = p.id;
		tcResEv.content = JSONFragment(toJson(p.text));
		emitEvent(toJson(tcResEv), currentRawJson_);
		activeTools.remove(tc.toolCallId);
	}

	private void handleAssistantMessage(string eventId, JSONFragment data)
	{
		assert(eventId.length > 0, "Copilot assistant.message has no native ID");
		assert(currentAssistantMessageId_.length == 0,
			"Copilot sub-turn produced multiple assistant.message events");
		currentAssistantMessageId_ = eventId;
	}

	private void handleUserMessage(string eventId, JSONFragment data)
	{
		@JSONPartial static struct UserMessage { string content; }
		assert(eventId.length > 0, "Copilot user.message has no native ID");
		if (eventId in matchedUserEchoIds)
			assert(false, "Copilot repeated a native user echo: " ~ eventId);
		assert(expectedUserMessages.length > 0,
			"Copilot user.message has no queued originating send");
		auto message = jsonParse!UserMessage(data.json);
		auto submission = expectedUserMessages[0];
		assert(message.content == submission.text,
			"Copilot user.message content differs from its originating send");
		if (submission.cancelled)
		{
			expectedUserMessages = expectedUserMessages[1 .. $];
			matchedUserEchoIds[eventId] = true;
			return;
		}
		ContentBlock content;
		content.type = "text";
		content.text = message.content;
		ItemStartedEvent userEv;
		userEv.item_id = "cp-user-" ~ eventId;
		userEv.item_type = "user_message";
		userEv.content = [content];
		userEv.uuid = eventId;
		userEv.correlation_id = submission.correlationId;
		auto translated = TranslatedEvent(toJson(userEv), currentRawJson_,
			currentEventTs_, 0, submission.isContextBootstrap);
		matchedUserEchoIds[eventId] = true;
		submission.nativeEchoSeen = true;
		expectedUserMessages = expectedUserMessages[1 .. $];
		output_.publishEcho(submission.echoBarrier, translated);
	}

	private void handleSessionStart(JSONFragment data)
	{
		@JSONPartial
		static struct SessionStartData
		{
			@JSONOptional string copilotVersion;
		}

		try
		{
			auto start = jsonParse!SessionStartData(data.json);
			copilotVersion_ = start.copilotVersion;
		}
		catch (Exception) {}
	}

	private void handleSessionResume(JSONFragment data)
	{
		// Replay complete — re-enable live event processing.
		replayMode = false;
	}

	private void handleSessionError(JSONFragment data)
	{
		@JSONPartial static struct SessErr { string message; }
		SessErr se;
		try se = jsonParse!SessErr(data.json);
		catch (Exception) {}
		ProcessStderrEvent sessErrEv;
		sessErrEv.text = "Copilot error: " ~ se.message;
		emitEvent(toJson(sessErrEv), currentRawJson_);
	}

	// ----- Turn completion -----

	private void recordNestedTurnOutput(string parent)
	{
		if (parent.length > 0 && !nestedTurnScopes_.canFind(parent))
			nestedTurnScopes_ ~= parent;
	}

	private void finalizeTurnItemsAndEmitStop(string uuid)
	{
		// Finalize any still-active text/thinking item.
		finalizeActiveTextItem();
		// Finalize any remaining in-flight tools (shouldn't happen normally,
		// but cleans up if turn ends before tool.execution_complete arrives).
		finalizeAllTools();

		foreach (parent; nestedTurnScopes_)
		{
			TurnStopEvent nestedStop;
			nestedStop.model = model;
			nestedStop.parent_tool_use_id = parent;
			emitEvent(toJson(nestedStop), currentRawJson_);
		}

		if (uuid.length > 0)
		{
			TurnStopEvent tsEv;
			tsEv.model = model;
			tsEv.uuid = uuid;
			emitEvent(toJson(tsEv), currentRawJson_);
		}
		nestedTurnScopes_ = null;
	}

	private void handleAssistantTurnEnd()
	{
		assert(currentAssistantMessageId_.length > 0,
			"Copilot assistant.turn_end has no assistant.message identity");
		finalizeTurnItemsAndEmitStop(currentAssistantMessageId_);
		currentAssistantMessageId_ = null;
	}

	private void handleSessionIdle()
	{
		if (auto callback = toolCallsAbandonedHandler_)
			output_.afterHeld(callback);
		finalizeTurnItemsAndEmitStop(currentAssistantMessageId_);
		currentAssistantMessageId_ = null;
		turnInProgress = false;

		// Include the last text item as "result" so extractResultText can retrieve it.
		TurnResultEvent trEv;
		trEv.subtype        = "success";
		if (turnAborted)
			trEv.end_reason = TurnEndReason.interrupted;
		turnAborted = false;
		trEv.is_error       = false;
		trEv.num_turns      = 1;
		trEv.duration_ms    = 0;
		trEv.result         = lastResultText;
		trEv.usage          = UsageInfo(0, 0);
		emitEvent(toJson(trEv), currentRawJson_);
		lastResultText = null;

		// Drain one pending message after the preceding turn has completed.
		drainPendingMessages();
	}

	/// Finalize the active text/thinking item: emit item/completed.
	/// No-op if there is no active text item.
	private void finalizeActiveTextItem()
	{
		if (activeTextItem.type.length == 0)
			return;

		if (activeTextItem.type == "text")
			lastResultText = activeTextItem.text;
		ItemCompletedEvent finTextEv;
		finTextEv.item_id = activeTextItem.id;
		finTextEv.text    = activeTextItem.text;
		emitEvent(toJson(finTextEv), currentRawJson_);

		activeTextItem = ActiveTextItem.init;
	}

	/// Finalize all remaining in-flight tools (at turn end).
	private void finalizeAllTools()
	{
		foreach (ref tool; activeTools)
		{
			if (tool.externallyHandled)
				continue;
			ItemCompletedEvent finToolEv;
			finToolEv.item_id = tool.id;
			finToolEv.input   = JSONFragment(tool.input.length > 0 ? tool.input : `{}`);
			emitEvent(toJson(finToolEv), currentRawJson_);
			ItemResultEvent finResEv;
			finResEv.item_id = tool.id;
			finResEv.content = JSONFragment(toJson(tool.text));
			emitEvent(toJson(finResEv), currentRawJson_);
		}
		activeTools = null;
	}
}

private void startOneShotSession(SdkProcess server, OneShotCopilotSession session,
	string sessionId, string model, string cwd, string prompt, string configDir = null)
{
	session.release_ = (bool success) {
		server.unregisterSession(sessionId);
		if (!success)
		{
			server.shutdown();
			return;
		}
		server.sendRequest("session.destroy", toJson(SessionIdParams(sessionId)))
			.finish(&server.shutdown).ignoreResult();
	};
	server.registerSession(sessionId, session);
	void failRequest(Exception error)
	{
		if (server.dead)
			session.requestError_ = error;
		else
			session.handleStartupFailure(error);
	}

	server.onReady(() {
		server.requireAuthentication().then(() {
			return server.sendRequest("session.create",
				buildSessionCreateParams(sessionId, model, cwd, SessionConfig.init, configDir));
		}).then((JsonRpcResponse response) {
			if (response.isError)
				return failRequest(new Exception(response.error.get.message));
			// Confirmed exit will settle the registered one-shot.
			if (server.dead)
				return;
			session.sendStarted_ = true;
			server.sendRequest("session.send", toJson(SessionSendParams(sessionId, prompt)))
			.then((JsonRpcResponse sent) {
				if (sent.isError)
					failRequest(new Exception(sent.error.get.message));
				else
					session.acceptSend();
			}, &failRequest).ignoreResult();
		}).except(&failRequest).ignoreResult();
	}, &failRequest);
}

// ---------------------------------------------------------------------------
// OneShotCopilotSession — minimal SdkSessionHandler for completeOneShot.
// ---------------------------------------------------------------------------

private final class OneShotCopilotSession : SdkSessionHandler
{
	void beginEnding(EndingCause cause, string reason) {}
	void notifyReaped() {}
	private string text_;
	private bool settled_;
	private bool sendStarted_;
	private bool sendAccepted_;
	private bool idle_;
	private Exception requestError_;
	private Promise!string promise_;
	package void delegate(bool) release_;

	this(Promise!string p) { promise_ = p; }

	void handleEvent(SdkEvent event)
	{
		switch (event.type)
		{
			case "assistant.message_delta":
			{
				@JSONPartial static struct OneShotDelta { string deltaContent; }
				OneShotDelta d;
				try d = jsonParse!OneShotDelta(event.data.toJson());
				catch (Exception) return;
				text_ ~= d.deltaContent;
				break;
			}
			case "session.idle":
				if (!sendStarted_)
					break;
				idle_ = true;
				if (sendAccepted_)
					settle(null);
				break;
			default:
				break;
		}
	}

	@property bool inputClosed() { return settled_; }

	Promise!SdkPermissionResult handlePermissionRequest(SdkPermissionRequest params)
	{
		return resolve(inputClosed ? SdkPermissionResult.denied : SdkPermissionResult("approved"));
	}

	Nullable!SdkPermissionResult permissionEventDecision()
	{
		return Nullable!SdkPermissionResult(SdkPermissionResult.denied);
	}

	Promise!SdkToolCallResult handleToolCall(SdkToolCallRequest params)
	{
		return resolve(SdkToolCallResult(SdkToolResult(
			"Tool calls not supported in one-shot mode", "failure")));
	}

	void handleStderr(string line)
	{
		import std.stdio : stderr;
		stderr.writeln("[one-shot-sdk/stderr] " ~ line);
	}

	void acceptSend()
	{
		sendAccepted_ = true;
		if (idle_)
			settle(null);
	}

	void handleStartupFailure(Exception error) { settle(error); }

	void handleServerExit(int status, Exception startupError)
	{
		if (startupError !is null)
			return handleStartupFailure(startupError);
		settle(requestError_ is null
			? new Exception("completeOneShot: process exited with status " ~ to!string(status))
			: requestError_);
	}

	private void settle(Exception error)
	{
		if (settled_)
			return;
		settled_ = true;
		if (release_ !is null)
			release_(error is null);
		if (error is null)
			promise_.fulfill(text_);
		else
			promise_.reject(error);
	}
}

version (unittest) private final class TestCopilotConnection : IConnection
{
	string[] sentMessages;
	private ReadDataHandler readDataHandler;
	private DisconnectHandler disconnectHandler;

	@property ConnectionState state()
	{
		return ConnectionState.connected;
	}

	void send(scope Data[] data, int priority = DEFAULT_PRIORITY)
	{
		ubyte[] message;
		foreach (ref datum; data)
			datum.enter((contents) { message ~= cast(ubyte[]) contents; });
		sentMessages ~= cast(string) message;
	}
	alias send = IConnection.send;

	JsonRpcRequest takeRequest(string expectedMethod)
	{
		assert(sentMessages.length > 0,
			"Copilot test connection has no pending request");
		auto request = jsonParse!JsonRpcRequest(sentMessages[0]);
		sentMessages = sentMessages[1 .. $];
		assert(request.method == expectedMethod,
			"Unexpected Copilot request method: " ~ request.method);
		assert(request.id, "Copilot request has no JSON-RPC id");
		return request;
	}

	/// Answer the authentication check that precedes session setup.
	void acceptAuthentication()
	{
		import cydo.foundation.testing : drainNextTicksAndDueTimers;

		auto request = takeRequest("auth.getStatus");
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(`{"isAuthenticated":true,"login":"u"}`);
		respond(request, response);
		drainNextTicksAndDueTimers();
	}

	void respond(JsonRpcRequest request, JsonRpcResponse response)
	{
		import ae.utils.array : asBytes;

		assert(readDataHandler !is null,
			"Copilot test connection has no response handler");
		response.id = request.id;
		readDataHandler(Data(toJson(response).asBytes));
	}

	void receive(string message)
	{
		import ae.utils.array : asBytes;

		assert(readDataHandler !is null,
			"Copilot test connection has no response handler");
		readDataHandler(Data(message.asBytes));
	}

	void disconnect(string reason = defaultDisconnectReason,
		DisconnectType type = DisconnectType.requested)
	{
		disconnectHandler(reason, type);
	}
	@property void handleConnect(ConnectHandler value) {}
	@property void handleReadData(ReadDataHandler value) { readDataHandler = value; }
	@property void handleDisconnect(DisconnectHandler value) { disconnectHandler = value; }
	@property void handleBufferFlushed(BufferFlushedHandler value) {}
}

version (unittest) private final class TestCopilotSubmissionOutcome
{
	int acceptedCount;
	int rejectedCount;
	string rejectionMessage;

	this(Promise!AgentSubmissionReceipt promise)
	{
		promise.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			acceptedCount++;
		}, (Exception error) {
			rejectedCount++;
			rejectionMessage = error.msg;
		}).ignoreResult();
	}
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

private:

// ---- JSON-RPC param structs ----

private struct SessionIdParams { string sessionId; }
private struct SessionSendParams { string sessionId; string prompt; }

private struct ToolCallResultInner { string textResultForLlm; string resultType; }
private struct HandlePendingToolCallParams
{
	string sessionId;
	string requestId;
	ToolCallResultInner result;
}

private struct CopilotCliVersion
{
	uint[3] components;
	bool valid;
}

private CopilotCliVersion parseCopilotCliVersion(string versionText)
{
	CopilotCliVersion parsed;
	uint componentIndex;
	bool sawDigit;

	foreach (ch; versionText)
	{
		if (ch >= '0' && ch <= '9')
		{
			auto digit = cast(uint)(ch - '0');
			auto current = parsed.components[componentIndex];
			if (current > (uint.max - digit) / 10)
				return CopilotCliVersion.init;
			parsed.components[componentIndex] = current * 10 + digit;
			sawDigit = true;
			continue;
		}

		if (ch == '.')
		{
			if (!sawDigit || componentIndex >= parsed.components.length - 1)
				return CopilotCliVersion.init;
			componentIndex++;
			sawDigit = false;
			continue;
		}

		return CopilotCliVersion.init;
	}

	if (!sawDigit || componentIndex != parsed.components.length - 1)
		return CopilotCliVersion.init;

	parsed.valid = true;
	return parsed;
}

private bool copilotVersionUsesApproveOnce(string versionText)
{
	auto parsed = parseCopilotCliVersion(versionText);
	if (!parsed.valid)
		return false;

	immutable uint[3] threshold = [1u, 0u, 39u];
	foreach (i; 0 .. parsed.components.length)
	{
		if (parsed.components[i] > threshold[i])
			return true;
		if (parsed.components[i] < threshold[i])
			return false;
	}
	return true;
}

private SdkPermissionResult permissionDecisionForCopilotVersion(string versionText)
{
	return copilotVersionUsesApproveOnce(versionText)
		? SdkPermissionResult("approve-once")
		: SdkPermissionResult("approved");
}

version (unittest) private void assertRejectedToolDispatchIsFatal(string[] messages...)
{
	import cydo.foundation.testing : drainNextTicks;
	import std.exception : collectException;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection);
	auto dispatch = new Promise!McpResult;
	size_t dispatches;
	auto session = new CopilotSession(server, 7, "dispatch-failure",
		"test-model", "/test/workdir", null,
		(string tool, string tid, string itemId, JSONFragment args,
			ToolCallCancellation cancellation) {
			dispatches++;
			return dispatch;
		});
	server.registerSession("dispatch-failure", session);
	foreach (message; messages)
		connection.receive(message);
	drainNextTicks();
	assert(dispatches == 1);

	auto failure = new Exception("dispatch rejected");
	dispatch.reject(failure);
	auto escaped = collectException(drainNextTicks());
	drainNextTicks();
	assert(escaped is failure);
	assert(connection.sentMessages.length == 0);
}

unittest
{
	assertRejectedToolDispatchIsFatal(
		`{"jsonrpc":"2.0","id":1,"method":"tool.call","params":` ~
		`{"sessionId":"dispatch-failure","toolCallId":"call-1","toolName":"cydo-Ask","arguments":{}}}`);
}

unittest
{
	assertRejectedToolDispatchIsFatal(
		`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"dispatch-failure","event":` ~
		`{"id":"event-1","timestamp":"2026-07-24T00:00:00Z","type":"tool.execution_start",` ~
		`"data":{"toolCallId":"call-1","toolName":"cydo-Ask","arguments":{}}}}}`,
		`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"dispatch-failure","event":` ~
		`{"id":"event-2","timestamp":"2026-07-24T00:00:00Z","type":"external_tool.requested",` ~
		`"data":{"requestId":"request-1","toolCallId":"call-1","toolName":"cydo-Ask","arguments":{}}}}}`);
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.algorithm.searching : canFind;

	JsonRpcResponse acceptedResponse(string resultJson = `{}`)
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(resultJson);
		return response;
	}

	JsonRpcResponse rejectedResponse(string message)
	{
		JsonRpcResponse response;
		response.error = JsonRpcError.fromCode(
			JsonRpcErrorCode.invalidRequest, message);
		return response;
	}

	void assertPending(TestCopilotSubmissionOutcome outcome)
	{
		assert(outcome.acceptedCount == 0 && outcome.rejectedCount == 0);
	}

	void assertAcceptedOnce(TestCopilotSubmissionOutcome outcome)
	{
		assert(outcome.acceptedCount == 1 && outcome.rejectedCount == 0);
	}

	void assertRejectedOnce(TestCopilotSubmissionOutcome outcome,
		string expectedMessage = null)
	{
		assert(outcome.acceptedCount == 0 && outcome.rejectedCount == 1);
		assert(outcome.rejectionMessage.length > 0);
		if (expectedMessage.length > 0)
			assert(outcome.rejectionMessage == expectedMessage);
	}

	foreach (toolError; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto dispatch = new Promise!McpResult;
		auto session = new CopilotSession(server, 7, "legacy-exit",
			"test-model", "/test/workdir", null,
			(string tool, string tid, string itemId, JSONFragment args,
				ToolCallCancellation cancellation) {
				assert(itemId == "legacy-tool-call");
				return dispatch;
			});
		server.registerSession("legacy-exit", session);

		int delivered, failed, settlements;
		session.onToolResultDelivered_ = (string tid, McpResult reply) {
			assert(tid == "7" && reply.isError == toolError);
			assert(reply.text == (toolError ? "tool error" : "mailbox event"));
			if (reply.settleDelivery !is null)
				reply.settleDelivery(true);
			delivered++;
		};
		session.onToolResultDeliveryFailed_ = (string tid, McpResult reply) {
			assert(tid == "7" && reply.isError == toolError);
			if (reply.settleDelivery !is null)
				reply.settleDelivery(false);
			failed++;
		};
		SdkToolCallRequest request;
		request.toolName = "cydo-Ask";
		request.toolCallId = "legacy-tool-call";
		request.arguments = jsonParse!(typeof(request.arguments))("{}");
		session.handleToolCall(request).ignoreResult();
		drainNextTicksAndDueTimers();
		server.shutdown();
		if (toolError)
			dispatch.fulfill(McpResult("tool error", true));
		else
			dispatch.fulfill(McpResult("mailbox event", false, JSONFragment.init,
				(bool accepted) { assert(!accepted); settlements++; }));
		drainNextTicksAndDueTimers();
		assert(delivered == 0 && failed == 1);
		assert(settlements == (toolError ? 0 : 1));
	}

	// Withhold the auth response until the connection has no other requests.
	void finishAuthentication(TestCopilotConnection connection, JsonRpcResponse response)
	{
		auto request = connection.takeRequest("auth.getStatus");
		drainNextTicksAndDueTimers();
		assert(connection.sentMessages.length == 0);
		connection.respond(request, response);
		drainNextTicksAndDueTimers();
	}

	enum authenticated = `{"isAuthenticated":true,"login":"u"}`;
	enum unauthenticated = `{"isAuthenticated":false,"statusMessage":"Not authenticated"}`;
	enum unauthenticatedError = "Copilot CLI is not authenticated: Not authenticated";

	// The create owner leaves a production sendMessage promise pending until
	// session readiness, then the matching codec response accepts it once.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		SessionConfig config;
		config.model = "test-model";
		auto session = attachSession(server, 1, "create-success", null,
			"test-model", "/test/workdir", null, null, null, null, config);
		finishAuthentication(connection, acceptedResponse(authenticated));
		auto createRequest = connection.takeRequest("session.create");
		auto createParams = jsonParse!SessionCreateParams(
			toJson(createRequest.params));
		assert(createParams.sessionId == session.sessionId
			&& createParams.model == "test-model"
			&& createParams.workingDirectory == "/test/workdir");

		string[] emitted;
		session.onOutput = (TranslatedEvent event) {
			emitted ~= event.translated;
		};
		auto submission = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "pre-ready")],
				"pre-ready-nonce", true));
		assertPending(submission);
		assert(session.pendingMessages.length == 1);
		assert(connection.sentMessages.length == 0);

		connection.respond(createRequest, acceptedResponse());
		drainNextTicksAndDueTimers();
		assertPending(submission);
		assert(session.sessionReady_ && session.pendingMessages.length == 0
			&& session.expectedUserMessages.length == 1);
		assert(emitted.length == 1
			&& emitted[0].canFind(`"type":"session/init"`));
		emitted = null;

		auto sendRequest = connection.takeRequest("session.send");
		auto sendParams = jsonParse!SessionSendParams(toJson(sendRequest.params));
		assert(sendParams.sessionId == session.sessionId
			&& sendParams.prompt == "pre-ready");
		connection.respond(sendRequest,
			acceptedResponse(`{"messageId":"accepted-pre-ready"}`));
		drainNextTicksAndDueTimers();
		assertAcceptedOnce(submission);
		assert(session.turnInProgress);
		assert(emitted.length == 0,
			"session.send acceptance fabricated a translated event");

		session.invalidatePendingSubmittedMessages();
		drainNextTicksAndDueTimers();
		assertAcceptedOnce(submission);
	}

	// A successful response and its native user echo can be read back-to-back.
	// The App acceptance continuation must run before either echo is emitted.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, 7, "echo-order",
			"test-model", "/test/workdir");
		server.registerSession("echo-order", session);
		session.onSessionStarted("test-model", "/test/workdir");

		bool firstAccepted;
		bool secondAccepted;
		string[] correlations;
		session.onOutput = (TranslatedEvent event) {
			if (!event.translated.canFind(`"item_type":"user_message"`))
				return;
			auto user = jsonParse!ItemStartedEvent(event.translated);
			if (user.correlation_id == "first-nonce")
				assert(firstAccepted);
			else
			{
				assert(user.correlation_id == "second-nonce");
				assert(secondAccepted);
			}
			correlations ~= user.correlation_id;
		};

		session.sendMessage([ContentBlock("text", "first prompt")],
			"first-nonce").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			firstAccepted = true;
		}).ignoreResult();
		auto firstRequest = connection.takeRequest("session.send");
		connection.respond(firstRequest, acceptedResponse());
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"first-native","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"first prompt"}}}}`);
		assert(!firstAccepted && correlations.length == 0);
		drainNextTicksAndDueTimers();
		assert(firstAccepted && correlations == ["first-nonce"]);

		session.handleSessionIdle();
		session.sendMessage([ContentBlock("text", "second prompt")],
			"second-nonce").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			secondAccepted = true;
		}).ignoreResult();
		auto secondRequest = connection.takeRequest("session.send");
		connection.respond(secondRequest, acceptedResponse());
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"second-native","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"second prompt"}}}}`);
		assert(!secondAccepted && correlations == ["first-nonce"]);
		drainNextTicksAndDueTimers();
		assert(secondAccepted && correlations == ["first-nonce", "second-nonce"]);
	}

	// A rejected session.send restores the idle state, rejects only its own
	// record, and immediately submits the queued successor with a distinct ID.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, 2, "send-rejection",
			"test-model", "/test/workdir");
		string[] emitted;
		session.onOutput = (TranslatedEvent event) {
			emitted ~= event.translated;
		};
		session.onSessionStarted("test-model", "/test/workdir");
		emitted = null;

		auto rejected = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "reject me")], "reject"));
		auto rejectedRequest = connection.takeRequest("session.send");
		auto successor = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "accept me")], "successor"));
		assertPending(rejected);
		assertPending(successor);
		assert(session.pendingMessages.length == 1);

		connection.respond(rejectedRequest,
			rejectedResponse("session.send rejected"));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(rejected, "session.send rejected");
		assertPending(successor);
		assert(session.pendingMessages.length == 0
			&& session.expectedUserMessages.length == 1
			&& session.turnInProgress);
		assert(emitted.length == 0,
			"session.send rejection fabricated a turn result or acknowledgment");

		auto successorRequest = connection.takeRequest("session.send");
		auto successorParams = jsonParse!SessionSendParams(
			toJson(successorRequest.params));
		assert(successorParams.prompt == "accept me");
		assert(rejectedRequest.id.toJson() != successorRequest.id.toJson());
		connection.respond(successorRequest,
			acceptedResponse(`{"messageId":"accepted-successor"}`));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(rejected, "session.send rejected");
		assertAcceptedOnce(successor);
		assert(emitted.length == 0);
	}

	void exerciseLifecycleLoss(string label,
		void delegate(CopilotSession) loseLifecycle, bool remainsAlive)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, 3, "lifecycle-" ~ label,
			"test-model", "/test/workdir");
		session.onSessionStarted("test-model", "/test/workdir");
		server.registerSession("lifecycle-" ~ label, session);

		auto inFlight = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", label ~ " in flight")],
				label ~ "-flight"));
		auto captured = connection.takeRequest("session.send");
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", label ~ " queued")],
				label ~ "-queued"));
		assert(session.expectedUserMessages.length == 1
			&& session.pendingMessages.length == 1);

		loseLifecycle(session);
		loseLifecycle(session);
		drainNextTicksAndDueTimers();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.alive_ == remainsAlive);
		assert(session.expectedUserMessages.length == (remainsAlive ? 1 : 0)
			&& session.pendingMessages.length == 0);

		if (remainsAlive)
		{
			session.onOutput = (TranslatedEvent) { assert(false, "invalidated echo was published"); };
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"echo","timestamp":"2026-01-01T00:00:00Z","type":"user.message","data":{"content":"invalidation in flight"}}}}`);
		}
		connection.respond(captured,
			acceptedResponse(`{"messageId":"late-` ~ label ~ `"}`));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.expectedUserMessages.length == 0
			&& session.pendingMessages.length == 0);
		assert(connection.sentMessages.length == 0,
			"late response drained or resurrected a submission");

		if (remainsAlive)
		{
			session.onOutput = null;
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"idle","timestamp":"2026-01-01T00:00:00Z","type":"session.idle","data":{}}}}`);
			auto successor = new TestCopilotSubmissionOutcome(
				session.sendMessage([ContentBlock("text", "successor")]));
			auto request = connection.takeRequest("session.send");
			string[] echoes;
			session.onOutput = (TranslatedEvent event) {
				auto item = jsonParse!ItemStartedEvent(event.translated);
				echoes ~= item.content[0].text;
			};
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"successor","timestamp":"2026-01-01T00:00:00Z","type":"user.message","data":{"content":"successor"}}}}`);
			connection.respond(request, acceptedResponse(`{"messageId":"successor"}`));
			drainNextTicksAndDueTimers();
			assertAcceptedOnce(successor);
			assertRejectedOnce(inFlight);
			assert(echoes == ["successor"]);
		}
	}

	exerciseLifecycleLoss("invalidation",
		(CopilotSession session) {
			session.invalidatePendingSubmittedMessages();
		}, true);
	int[] exitStatuses;
	int abandonments;
	exerciseLifecycleLoss("exit",
		(CopilotSession session) {
			if (exitStatuses.length == 0)
			{
				session.onExit = (int status) { exitStatuses ~= status; };
				session.onToolCallsAbandoned = () { abandonments++; };
			}
			session.handleExit(17);
		}, false);
	assert(exitStatuses == [17]);
	assert(abandonments == 0);

	foreach (killOwner; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		enum sessionId = "close-owner";
		auto session = new CopilotSession(server, 4, sessionId,
			"test-model", "/test/workdir");
		server.registerSession(sessionId, session);
		session.onSessionStarted("test-model", "/test/workdir");

		int[] ownerExits;
		session.onExit = (int status) { ownerExits ~= status; };
		auto inFlight = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "in flight")], "in-flight"));
		auto captured = connection.takeRequest("session.send");
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "queued")], "queued"));

		foreach (attempt; 0 .. 2)
			if (killOwner)
				session.kill();
			else
				session.end(EndMode.finishTurn);
		assert(session.alive && session.canKill && ownerExits.length == 0);
		auto afterClose = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "too late")]));
		if (!killOwner)
		{
			auto abortRequest = connection.takeRequest("session.abort");
			auto abortParams = jsonParse!SessionIdParams(toJson(abortRequest.params));
			assert(abortParams.sessionId == sessionId);
		}
		assert(connection.sentMessages.length == 0);
		drainNextTicksAndDueTimers();
		assertPending(inFlight);
		if (killOwner)
			assertPending(queued);
		else
			assertRejectedOnce(queued);
		assertRejectedOnce(afterClose);
		assert(ownerExits.length == 0 && server.dead);

		if (!killOwner)
			connection.respond(captured, acceptedResponse(`{"messageId":"late-close"}`));
		server.confirmedExit(killOwner ? -9 : 0);
		drainNextTicksAndDueTimers();
		if (killOwner)
		{
			assertRejectedOnce(inFlight);
			connection.respond(captured, acceptedResponse(`{"messageId":"after-exit"}`));
			drainNextTicksAndDueTimers();
			assertRejectedOnce(inFlight);
		}
		else
			assertAcceptedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(ownerExits == [killOwner ? -9 : 0] && !session.alive && !session.canKill);
		assert(connection.sentMessages.length == 0);
	}

	foreach (killAfterClose; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, 7, "close-then-stop",
			"test-model", "/test/workdir");
		server.registerSession("close-then-stop", session);
		session.onSessionStarted("test-model", "/test/workdir");
		int[] statuses;
		session.onExit = (int status) { statuses ~= status; };

		session.end(EndMode.finishTurn);
		assert(session.alive && session.inputClosed && statuses.length == 0);
		if (killAfterClose)
		{
			auto effective = session.kill();
			assert(effective);
		}
		server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		assert(statuses == [42],
			"Copilot changed the observed exit status after End: " ~ to!string(statuses));
	}

	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, 7, "kill-after-reap", "test-model", "/test/workdir");
		server.registerSession("kill-after-reap", session);
		session.onSessionStarted("test-model", "/test/workdir");
		int[] statuses;
		session.onExit = (int status) { statuses ~= status; };
		server.confirmedExit(42);
		assert(!session.canKill);
		auto effective = session.kill();
		assert(!effective);
		drainNextTicksAndDueTimers();
		assert(statuses == [42]);
	}

	// Ping rejection exercises SdkProcess.failStartup and the registered
	// session callback, including a message queued before SDK readiness.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, true);
		auto pingRequest = connection.takeRequest("ping");
		auto session = new CopilotSession(server, 5, "ping-failure",
			"test-model", "/test/workdir");
		server.registerSession("ping-failure", session);
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "wait for ping")],
				"ping-queued"));
		assertPending(queued);

		connection.respond(pingRequest, rejectedResponse("ping rejected"));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(queued, "ping rejected");
		assert(server.state == SdkProcess.State.dead && server.dead);
		assert(!session.alive_);

		session.handleStartupFailure(new Exception("duplicate ping failure"));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(queued, "ping rejected");
	}

	void exerciseAuthenticationFailure(JsonRpcResponse response, string expectedError)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = attachSession(server, 6, "auth-failure", null,
			"test-model", "/test/workdir", null, null, null, null, SessionConfig.init);
		int[] exitStatuses;
		int endings;
		session.onEnding = (EndingCause cause, string reason) {
			assert(cause == EndingCause.startupFailed && reason == session.startupFailure);
			++endings;
		};
		session.onExit = (int status) {
			assert(endings == 1);
			exitStatuses ~= status;
		};
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "queued during auth")],
				"auth-queued"));
		assertPending(queued);

		finishAuthentication(connection, response);

		assertRejectedOnce(queued, expectedError);
		assert(session.startupFailure == queued.rejectionMessage);
		assert(exitStatuses == [1]);
		assert(!session.alive_ && server.dead);
		assert(connection.sentMessages.length == 0);
	}

	exerciseAuthenticationFailure(acceptedResponse(unauthenticated), unauthenticatedError);
	exerciseAuthenticationFailure(rejectedResponse("boom"), "boom");
	exerciseAuthenticationFailure(acceptedResponse(), null);

	void exerciseSessionSetupFailure(string resumeSessionId,
		string expectedMethod)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		SessionConfig config;
		config.model = "test-model";
		auto sessionId = resumeSessionId.length > 0
			? resumeSessionId : "create-failure";
		auto session = attachSession(server, 6, sessionId, resumeSessionId,
			"test-model", "/test/workdir", null, null, null, null, config);
		finishAuthentication(connection, acceptedResponse(authenticated));
		auto setupRequest = connection.takeRequest(expectedMethod);
		if (resumeSessionId.length > 0)
		{
			auto params = jsonParse!SessionResumeParams(
				toJson(setupRequest.params));
			assert(params.sessionId == sessionId
				&& params.model == "test-model");
			assert(session.replayMode);
		}
		else
		{
			auto params = jsonParse!SessionCreateParams(
				toJson(setupRequest.params));
			assert(params.sessionId == sessionId
				&& params.model == "test-model"
				&& params.workingDirectory == "/test/workdir");
		}

		string[] emitted;
		session.onOutput = (TranslatedEvent event) {
			emitted ~= event.translated;
		};
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "queued setup")],
				"setup-queued"));
		assertPending(queued);
		assert(connection.sentMessages.length == 0);

		connection.respond(setupRequest,
			rejectedResponse("setup rejected"));
		drainNextTicksAndDueTimers();
		auto expectedError = expectedMethod ~ " error: setup rejected";
		assertRejectedOnce(queued, expectedError);
		assert(session.startupFailure == expectedError && server.dead);
		assert(!session.alive_ && !session.sessionReady_);
		assert(session.pendingMessages.length == 0
			&& session.expectedUserMessages.length == 0);
		assert(connection.sentMessages.length == 0);
		if (resumeSessionId.length > 0)
		{
			assert(!session.replayMode);
			assert(emitted.length == 1
				&& emitted[0].canFind(expectedError));
		}
		else
			assert(emitted.length == 0);

		session.handleStartupFailure(new Exception("duplicate setup failure"));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(queued, expectedError);
	}

	exerciseSessionSetupFailure(null, "session.create");
	exerciseSessionSetupFailure("resume-failure", "session.resume");

	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto completion = new Promise!string;
		auto session = new OneShotCopilotSession(completion);
		string[] errors;
		completion.except((Exception e) { errors ~= e.msg; }).ignoreResult();

		startOneShotSession(server, session, "one-shot-auth-failure",
			"test-model", "/test/workdir", "test prompt");
		finishAuthentication(connection, acceptedResponse(unauthenticated));

		assert(errors == [unauthenticatedError]);
		assert(connection.sentMessages.length == 0);
		assert(server.dead);
	}

	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto completion = new Promise!string;
		auto session = new OneShotCopilotSession(completion);

		startOneShotSession(server, session, "one-shot-auth-success",
			"test-model", "/test/workdir", "test prompt");
		finishAuthentication(connection, acceptedResponse(authenticated));
		auto createRequest = connection.takeRequest("session.create");
		drainNextTicksAndDueTimers();
		assert(connection.sentMessages.length == 0);

		connection.respond(createRequest, acceptedResponse());
		drainNextTicksAndDueTimers();
		auto sendRequest = connection.takeRequest("session.send");
		auto params = jsonParse!SessionSendParams(toJson(sendRequest.params));
		assert(params.sessionId == "one-shot-auth-success" && params.prompt == "test prompt");
		connection.respond(sendRequest, acceptedResponse());
		drainNextTicksAndDueTimers();
		assert(connection.sentMessages.length == 0);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.algorithm.searching : canFind;

	JsonRpcResponse acceptedResponse()
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(`{}`);
		return response;
	}

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection);
	auto session = new CopilotSession(server, 7, "pre-echo-order",
		"test-model", "/test/workdir");
	server.registerSession("pre-echo-order", session);
	session.onSessionStarted("test-model", "/test/workdir");

	import std.array : join;

	TranslatedEvent[] userEchoes;
	string[] observedOrder;
	session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
		{
			userEchoes ~= event;
			observedOrder ~= "user_message";
		}
		if (event.translated.canFind(`"name":"Answer"`))
			observedOrder ~= "Answer";
	};
	bool systemAccepted;
	bool userAccepted;
	session.sendMessage([ContentBlock("text", "[SYSTEM: internal reminder]")])
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			systemAccepted = true;
		}).ignoreResult();
	auto systemRequest = connection.takeRequest("session.send");
	connection.respond(systemRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(systemAccepted && session.expectedUserMessages.length == 1);

	// Copilot can declare the preceding turn idle before it emits that turn's
	// native user echo. A following user submission must remain independently
	// accepted and retain its place behind the system message's echo.
	session.handleSessionIdle();
	session.sendMessage([ContentBlock("text", "ordinary prompt")], "user-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			userAccepted = true;
		}).ignoreResult();
	auto userRequest = connection.takeRequest("session.send");
	connection.respond(userRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(systemAccepted && userAccepted);
	assert(session.expectedUserMessages.length == 2);
	assert(userEchoes.length == 0);

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-system","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"[SYSTEM: internal reminder]"}}}}`);
	drainNextTicksAndDueTimers();
	assert(userEchoes.length == 1);
	auto systemEcho = jsonParse!ItemStartedEvent(userEchoes[0].translated);
	assert(systemEcho.correlation_id.length == 0);
	assert(systemEcho.content.length == 1
		&& systemEcho.content[0].text == "[SYSTEM: internal reminder]");

	// The native user echo and tool start can arrive in one read.
	observedOrder = null;
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-user","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"ordinary prompt"}}}}`);
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-answer","timestamp":"2026-07-24T00:00:01Z","type":"tool.execution_start","data":{"toolCallId":"answer","toolName":"cydo-Answer","arguments":{"qid":1,"message":"follow-up-answered"}}}}}`);
	drainNextTicksAndDueTimers();
	assert(observedOrder == ["user_message", "Answer"], join(observedOrder, ", "));
	assert(userEchoes.length == 2);
	auto userEcho = jsonParse!ItemStartedEvent(userEchoes[1].translated);
	assert(userEcho.correlation_id == "user-nonce");
	assert(userEcho.content.length == 1
		&& userEcho.content[0].text == "ordinary prompt");
	assert(session.expectedUserMessages.length == 0);
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.algorithm.searching : canFind;

	JsonRpcResponse acceptedResponse()
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(`{}`);
		return response;
	}

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection);
	auto session = new CopilotSession(server, 8, "two-nonce-pre-echo",
		"test-model", "/test/workdir");
	server.registerSession("two-nonce-pre-echo", session);
	session.onSessionStarted("test-model", "/test/workdir");

	TranslatedEvent[] userEchoes;
	session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
			userEchoes ~= event;
	};
	bool firstAccepted;
	bool secondAccepted;
	session.sendMessage([ContentBlock("text", "first prompt")], "first-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			firstAccepted = true;
		}).ignoreResult();
	auto firstRequest = connection.takeRequest("session.send");
	auto firstParams = jsonParse!SessionSendParams(toJson(firstRequest.params));
	assert(firstParams.prompt == "first prompt");
	connection.respond(firstRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(firstAccepted && session.expectedUserMessages.length == 1);

	// Copilot can become idle before its first user.message event reaches us.
	// Submit and accept a second nonce-bearing prompt before either native echo.
	session.handleSessionIdle();
	session.sendMessage([ContentBlock("text", "second prompt")], "second-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			secondAccepted = true;
		}).ignoreResult();
	auto secondRequest = connection.takeRequest("session.send");
	auto secondParams = jsonParse!SessionSendParams(toJson(secondRequest.params));
	assert(secondParams.prompt == "second prompt");
	connection.respond(secondRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(firstAccepted && secondAccepted
		&& session.expectedUserMessages.length == 2 && userEchoes.length == 0);

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"two-nonce-pre-echo","event":{"id":"native-first","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"first prompt"}}}}`);
	drainNextTicksAndDueTimers();
	assert(userEchoes.length == 1);
	auto firstEcho = jsonParse!ItemStartedEvent(userEchoes[0].translated);
	assert(firstEcho.correlation_id == "first-nonce"
		&& firstEcho.content.length == 1
		&& firstEcho.content[0].text == "first prompt");

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"two-nonce-pre-echo","event":{"id":"native-second","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"second prompt"}}}}`);
	drainNextTicksAndDueTimers();
	assert(userEchoes.length == 2);
	auto secondEcho = jsonParse!ItemStartedEvent(userEchoes[1].translated);
	assert(secondEcho.correlation_id == "second-nonce"
		&& secondEcho.content.length == 1
		&& secondEcho.content[0].text == "second prompt"
		&& session.expectedUserMessages.length == 0);
}

version (unittest) package(cydo) CopilotSession makeCopilotSubmissionSessionForTest(
	int tid, out void delegate() echo, out void delegate() reply)
{
	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	auto session = new CopilotSession(server, tid, "shrink", "model", "/work");
	server.registerSession("shrink", session);
	session.onSessionStarted("model", "/work");
	echo = {
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"shrink","event":{"id":"native","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"prompt"}}}}`);
	};
	reply = {
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))("{}");
		connection.respond(connection.takeRequest("session.send"), response);
	};
	return session;
}

version (unittest) package(cydo) final class TestCopilotEchoOrder
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import std.algorithm.searching : canFind;

	TestCopilotConnection connection;
	SdkProcess server;
	CopilotSession session;
	JsonRpcRequest request;
	string[] order;
	string[] rejections;

	this(bool registerOutput = true, ToolDispatchFn dispatch = null)
	{
		connection = new TestCopilotConnection;
		server = makeTestSdkProcess(connection, false, false);
		session = new CopilotSession(server, 1, "echo-order", "model", "/work", null, dispatch);
		server.registerSession("echo-order", session);
		session.onSessionStarted("model", "/work");
		if (registerOutput)
			session.onOutput = (TranslatedEvent event) {
				if (event.translated.canFind(`"item_type":"user_message"`))
				{
					assert(event.translated.canFind(`"correlation_id":"nonce"`));
					order ~= "user_message";
				}
				if (event.translated.canFind(`"name":"Answer"`))
					order ~= "Answer";
			};
		session.onExit = (int status) { order ~= "exit"; };
		session.sendMessage([ContentBlock("text", "prompt")], "nonce")
			.then((AgentSubmissionReceipt receipt) {
				assert(receipt == AgentSubmissionReceipt.appServerAccepted);
				order ~= "accepted";
			}, (Exception error) { rejections ~= error.msg; }).ignoreResult();
		request = connection.takeRequest("session.send");
	}

	void echo(string id = "native")
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":` ~ toJson(id) ~ `,"timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"prompt"}}}}`);
	}

	void tool()
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"native-answer","timestamp":"2026-07-24T00:00:01Z","type":"tool.execution_start","data":{"toolCallId":"answer","toolName":"cydo-Answer","arguments":{"qid":1,"message":"done"}}}}}`);
	}

	void event(string type, string id, string data = "{}")
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"timestamp":"2026-07-24T00:00:01Z","id":`
			~ toJson(id) ~ `,"type":` ~ toJson(type) ~ `,"data":` ~ data ~ `}}}`);
	}

	void idle()
	{
		event("session.idle", "idle");
	}

	static JsonRpcResponse success()
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))("{}");
		return response;
	}

	void submit(string prompt, string nonce = null)
	{
		session.sendMessage([ContentBlock("text", prompt)], nonce.length ? nonce : prompt)
			.then((AgentSubmissionReceipt) { order ~= "accepted " ~ prompt; },
				(Exception error) { rejections ~= error.msg; }).ignoreResult();
	}

	void observeTurn(void delegate() onResult = null)
	{
		session.onOutput = (TranslatedEvent event) {
			if (event.translated.canFind(`"item_type":"user_message"`))
				order ~= "user_message";
			if (event.translated.canFind(`"item_type":"tool_use"`))
				order ~= "tool_start";
			if (translatedEventHead(event.translated).type == "turn/stop")
				order ~= "turn_stop";
			if (event.translated.canFind(`"type":"turn/result"`))
			{
				order ~= "result";
				if (onResult)
					onResult();
			}
		};
	}

	void reject()
	{
		JsonRpcResponse response;
		response.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest,
			"submission rejected");
		connection.respond(request, response);
	}
}

// An echo and following tool start in one batch retain their native order
// whether the acceptance response is committed, queued, or still outstanding.
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum ResponseTiming { committed, received, pending }
	foreach (timing; [ResponseTiming.committed, ResponseTiming.received, ResponseTiming.pending])
	{
		auto test = new TestCopilotEchoOrder;
		if (timing != ResponseTiming.pending)
			test.connection.respond(test.request, test.success());
		if (timing == ResponseTiming.committed)
			drainNextTicks();

		test.echo();
		if (timing == ResponseTiming.committed)
			assert(test.order == ["accepted", "user_message"], toJson(test.order));
		test.tool();
		if (timing != ResponseTiming.committed)
		{
			assert(test.order.length == 0, toJson(test.order));
			if (timing == ResponseTiming.pending)
				test.connection.respond(test.request, test.success());
			drainNextTicks();
		}
		assert(test.order == ["accepted", "user_message", "Answer"], toJson(test.order));
		assert(test.rejections.length == 0);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import core.exception : AssertError;
	import std.exception : assertThrown;

	foreach (closeBeforeDrain; [false, true])
	{
		auto test = new TestCopilotEchoOrder;
		test.echo();
		test.reject();
		if (closeBeforeDrain)
			test.session.end(EndMode.cancelTurn);
		assertThrown!AssertError(drainNextTicks());
		drainNextTicks();
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.reject();
	drainNextTicks();
	assert(test.rejections == ["submission rejected"], toJson(test.rejections));
	test.tool();
	assert(test.order == ["Answer"], toJson(test.order));
}

unittest // Closing on the held result beats the session.idle drain.
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn(() { test.session.end(EndMode.finishTurn); });
	test.submit("B");
	assert(test.connection.sentMessages.length == 0);
	test.echo();
	test.idle();
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.server.confirmedExit(42);
	drainNextTicksAndDueTimers();

	assert(!test.connection.sentMessages.canFind!(message =>
		message.canFind(`"method":"session.send"`)),
		"Copilot sent a queued submission before close: " ~ toJson(test.connection.sentMessages));
	assert(test.rejections.length == 1 && test.rejections[0].length > 0,
		toJson(test.rejections));
	assert(test.order == ["accepted", "user_message", "result", "exit"], toJson(test.order));
}

unittest // With no held output, idle send and idle notification send synchronously.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder; // The fixture takes A's request inline.
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	test.submit("B");
	assert(test.connection.sentMessages.length == 0);
	test.idle();
	auto second = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(second.params.toJson()).prompt == "B");
}

unittest // Submissions after a held result follow the already queued submission.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn(() {
		assert(test.connection.sentMessages.length == 0, toJson(test.connection.sentMessages));
	});
	test.submit("B");
	test.echo();
	test.idle();
	test.submit("C");
	assert(test.connection.sentMessages.length == 0, toJson(test.connection.sentMessages));
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));
	auto second = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(second.params.toJson()).prompt == "B");
	test.event("session.idle", "idle-b");
	auto third = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(third.params.toJson()).prompt == "C");
}

unittest // Abandonment follows held tool start and precedes turn stop.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn();
	test.session.onToolCallsAbandoned = () { test.order ~= "abandoned"; };
	test.echo();
	test.tool();
	test.event("assistant.message", "assistant");
	test.idle();
	assert(test.order.length == 0, toJson(test.order));
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "tool_start", "abandoned",
		"turn_stop", "result"], toJson(test.order));
}

unittest // Native external requests dispatch after acceptance and preceding output.
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	enum ResponseTiming { committed, received, pending }
	foreach (timing; [ResponseTiming.committed, ResponseTiming.received, ResponseTiming.pending])
	{
		TestCopilotEchoOrder test;
		test = new TestCopilotEchoOrder(false, (string tool, string tid, string itemId,
			JSONFragment args, ToolCallCancellation cancellation) {
			assert(tool == "Answer" && itemId == "answer");
			test.order ~= "dispatch";
			return new Promise!McpResult;
		});
		test.session.onOutput = (TranslatedEvent event) {
			if (event.translated.canFind(`"item_type":"user_message"`))
				test.order ~= "user_message";
			if (event.translated.canFind(`"item_type":"tool_use"`))
				test.order ~= "tool_start";
			if (event.translated.canFind(`"delta_type":"input_json_delta"`))
				test.order ~= "input_json_delta";
		};
		if (timing != ResponseTiming.pending)
			test.connection.respond(test.request, test.success());
		if (timing == ResponseTiming.committed)
			drainNextTicks();

		test.echo();
		test.tool();
		test.event("external_tool.requested", "answer-requested",
			`{"requestId":"request-answer","toolCallId":"answer","toolName":"cydo-Answer","arguments":{}}`);
		if (timing != ResponseTiming.committed)
		{
			assert(test.order.length == 0, toJson(test.order));
			if (timing == ResponseTiming.pending)
				test.connection.respond(test.request, test.success());
			drainNextTicks();
		}
		assert(test.order == ["accepted", "user_message", "tool_start", "input_json_delta",
			"dispatch"], toJson(test.order));
		assert(test.rejections.length == 0);
	}
}

version (unittest) private void checkCopilotHeldToolDelivery(bool legacy, bool failed)
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	auto dispatch = new Promise!McpResult;
	auto test = new TestCopilotEchoOrder(false, (string tool, string tid, string itemId,
		JSONFragment args, ToolCallCancellation cancellation) {
		assert(tool == "Answer" && itemId == "answer");
		return dispatch;
	});
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
			test.order ~= "user_message";
		if (event.translated.canFind(`"item_type":"tool_use"`))
			test.order ~= "tool_start";
		if (event.translated.canFind(`"type":"item/completed"`))
			test.order ~= "tool_completed";
		if (event.translated.canFind(`"type":"item/result"`))
			test.order ~= "tool_result";
	};
	test.session.onToolResultDelivered_ = (string tid, McpResult result) {
		assert(result.text == "done");
		test.order ~= "delivered";
	};
	test.session.onToolResultDeliveryFailed_ = (string tid, McpResult result) {
		assert(result.text == "done");
		test.order ~= "delivery failed";
	};
	test.echo();
	test.tool();
	if (legacy)
	{
		test.connection.receive(`{"jsonrpc":"2.0","id":123,"method":"tool.call","params":{"sessionId":"echo-order","toolCallId":"answer","toolName":"cydo-Answer","arguments":{}}}`);
		test.event("tool.execution_complete", "answer-complete",
			`{"toolCallId":"answer","success":true,"result":"done"}`);
	}
	else
		test.event("external_tool.requested", "answer-requested",
			`{"requestId":"request-answer","toolCallId":"answer","toolName":"cydo-Answer","arguments":{}}`);
	dispatch.fulfill(McpResult("done"));
	drainNextTicks();
	if (legacy)
	{
		assert(test.connection.sentMessages.length == 1);
		assert(test.connection.sentMessages[0].canFind(`"textResultForLlm":"done"`));
	}
	assert(test.order.length == 0, toJson(test.order));

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	if (!legacy)
	{
		auto delivery = test.connection.takeRequest("session.tools.handlePendingToolCall");
		auto reply = failed
			? JsonRpcResponse.failure(delivery.id, JsonRpcErrorCode.invalidRequest, "delivery refused")
			: test.success();
		test.connection.respond(delivery, reply);
		drainNextTicks();
	}
	assert(test.order == ["accepted", "user_message", "tool_start", "tool_completed",
		"tool_result", failed ? "delivery failed" : "delivered"], toJson(test.order));
}

unittest // External tool delivery follows the held tool output.
{
	checkCopilotHeldToolDelivery(false, false);
}

unittest // External tool delivery failure follows the held tool output.
{
	checkCopilotHeldToolDelivery(false, true);
}

unittest // Legacy tool.call replies on the wire before notifying the App.
{
	checkCopilotHeldToolDelivery(true, false);
}

unittest // SDK exit cannot undo a legacy tool reply sent before the echo was released.
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.algorithm : canFind;

	auto dispatch = new Promise!McpResult;
	auto test = new TestCopilotEchoOrder(true, (string tool, string tid, string itemId,
		JSONFragment args, ToolCallCancellation cancellation) {
		assert(tool == "Answer" && itemId == "answer");
		return dispatch;
	});
	bool[] settlements;
	int failures, redeliveries;
	test.session.onToolResultDelivered_ = (string tid, McpResult reply) {
		if (reply.settleDelivery !is null)
			reply.settleDelivery(true);
	};
	test.session.onToolResultDeliveryFailed_ = (string tid, McpResult reply) {
		failures++;
		if (reply.settleDelivery !is null)
			reply.settleDelivery(false);
	};

	test.echo();
	test.tool();
	test.connection.receive(`{"jsonrpc":"2.0","id":123,"method":"tool.call","params":{"sessionId":"echo-order","toolCallId":"answer","toolName":"cydo-Answer","arguments":{}}}`);
	test.event("tool.execution_complete", "answer-complete",
		`{"toolCallId":"answer","success":true,"result":"done"}`);
	dispatch.fulfill(McpResult("done", false, JSONFragment.init, (bool delivered) {
		settlements ~= delivered;
		// A failed delivery puts a still-deliverable event back in the mailbox.
		if (!delivered)
			redeliveries++;
	}));
	drainNextTicks();

	assert(!test.server.dead && test.order.length == 0, toJson(test.order));
	assert(test.connection.sentMessages.length == 1, toJson(test.connection.sentMessages));
	auto reply = test.connection.sentMessages[0];
	assert(reply.canFind(`"id":123`) && reply.canFind(`"textResultForLlm":"done"`)
		&& reply.canFind(`"resultType":"success"`), reply);

	test.server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(test.order.canFind("exit") && test.rejections.length == 0, toJson(test.order));
	assert(settlements == [true] && failures == 0 && redeliveries == 0,
		"Legacy tool reply settlement: " ~ toJson(settlements)
		~ ", failures: " ~ toJson(failures) ~ ", redeliveries: " ~ toJson(redeliveries));
}

unittest // Two sends can overlap while their acceptance replies are pending.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCopilotEchoOrder;
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
			test.order ~= jsonParse!ItemStartedEvent(event.translated).correlation_id;
	};
	test.session.sendMessage([ContentBlock("text", "second prompt")], "second-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			test.order ~= "accepted second";
		}).ignoreResult();
	test.idle();
	auto second = test.connection.takeRequest("session.send");
	test.echo();
	test.connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"second","timestamp":"2026-07-24T00:00:02Z","type":"user.message","data":{"content":"second prompt"}}}}`);
	assert(test.order.length == 0);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "nonce"], toJson(test.order));

	test.connection.respond(second, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "nonce", "accepted second", "second-nonce"],
		toJson(test.order));
}


unittest // A replay cannot consume an identical second send.
{
	import core.exception : AssertError;
	import std.algorithm : canFind;
	import std.exception : assertThrown;
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
		{
			auto user = jsonParse!ItemStartedEvent(event.translated);
			test.order ~= user.uuid ~ ":" ~ user.correlation_id;
		}
	};
	test.session.sendMessage([ContentBlock("text", "prompt")], "identical-second")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			test.order ~= "accepted second";
		}).ignoreResult();
	test.echo();
	test.idle();
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	auto second = test.connection.takeRequest("session.send");
	assertThrown!AssertError(test.echo());
	test.echo("native-second");
	assert(test.order == ["accepted", "native:nonce"], toJson(test.order));
	test.connection.respond(second, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "native:nonce", "accepted second", "native-second:identical-second"],
		toJson(test.order));
}

unittest // A sink installed before release receives the entire held batch.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCopilotEchoOrder(false);
	test.echo();
	test.tool();
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
			test.order ~= "echo";
		if (event.translated.canFind(`"name":"Answer"`))
			test.order ~= "Answer";
	};
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "echo", "Answer"], toJson(test.order));
}

@("Copilot RPC errors release cancelled expectations")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (prompt; ["prompt", "successor"])
	{
		auto test = new TestCopilotEchoOrder;
		test.session.invalidatePendingSubmittedMessages();
		drainNextTicks();
		assert(test.rejections == ["Copilot message submission was invalidated"]);
		test.reject();
		drainNextTicks();
		assert(test.session.inFlightMessages.length == 0);
		assert(test.order.length == 0 && test.session.expectedUserMessages.length == 0);

		string[] echoes;
		test.session.onOutput = (TranslatedEvent event) {
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				echoes ~= translatedEventAs!ItemStartedEvent(event.translated).correlation_id;
		};
		test.submit(prompt, "successor");
		auto request = test.connection.takeRequest("session.send");
		test.connection.respond(request, test.success());
		drainNextTicks();
		test.event("user.message", "successor", `{"content":` ~ toJson(prompt) ~ `}`);
		assert(echoes == ["successor"] && test.order == ["accepted " ~ prompt]);
		assert(test.rejections == ["Copilot message submission was invalidated"]);
	}
}

// Test confirmed exit with a pending RPC independently of connection loss.
// EOF keeps written submissions and any held output pending until confirmed exit.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (transport; [true, false])
	foreach (echoed; [false, true])
	{
		auto test = new TestCopilotEchoOrder;
		if (echoed)
		{
			test.echo();
			test.tool();
			assert(test.order.length == 0, toJson(test.order));
		}
		enum accepted = ["accepted", "user_message", "Answer"];
		if (transport)
		{
			test.connection.disconnect("submission EOF", DisconnectType.graceful);
			drainNextTicks();
			assert(test.order.length == 0, toJson(test.order));
			assert(test.rejections.length == 0, toJson(test.rejections));
		}
		test.server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		if (echoed)
		{
			assert(test.order == accepted ~ "exit", toJson(test.order));
			assert(test.rejections.length == 0);
		}
		else
		{
			assert(test.order == ["exit"], toJson(test.order));
			assert(test.rejections.length == 1 && test.rejections[0].length > 0,
				toJson(test.rejections));
		}
	}
}

unittest
{
	assert(!copilotVersionUsesApproveOnce("1.0.9"));
	assert(!copilotVersionUsesApproveOnce("1.0.38"));
	assert(copilotVersionUsesApproveOnce("1.0.39"));
	assert(copilotVersionUsesApproveOnce("1.0.40"));
}

unittest
{
	import std.algorithm : canFind;

	auto session = new CopilotSession(null, 1, "session-123", "", ".");
	session.startReplay();

	SdkEvent event;
	event.timestamp = "2026-03-30T14:29:14.993Z";
	event.type = "session.start";
	event.data = jsonParse!(typeof(event.data))(`{"copilotVersion":"1.0.39"}`);
	session.handleEvent(event);

	assert(session.copilotVersion_ == "1.0.39");
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto session = new CopilotSession(null, 1, "session-123", "", ".");
	TranslatedEvent[] output;
	session.onOutput = (event) { output ~= event; };
	auto internalSubmission = new CopilotSession.PendingMessage(
		[ContentBlock("text", "[SYSTEM: internal]")], "[SYSTEM: internal]", null, false);
	auto ordinarySubmission = new CopilotSession.PendingMessage(
		[ContentBlock("text", "ordinary")], "ordinary", "nonce-1", false);
	internalSubmission.promise.ignoreResult();
	session.fulfillSubmission(internalSubmission);
	ordinarySubmission.promise.ignoreResult();
	session.fulfillSubmission(ordinarySubmission);
	session.expectedUserMessages = [internalSubmission, ordinarySubmission];

	SdkEvent internal;
	internal.timestamp = "2026-03-30T14:29:14.993Z";
	internal.id = "native-system-1";
	internal.type = "user.message";
	internal.data = jsonParse!(typeof(internal.data))(`{"content":"[SYSTEM: internal]"}`);
	session.handleEvent(internal);
	drainNextTicks();
	assert(output.length == 1);
	assert(output[0].translated.canFind(`"uuid":"native-system-1"`));
	assert(!output[0].translated.canFind(`"correlation_id"`));

	SdkEvent user;
	user.timestamp = "2026-03-30T14:29:14.993Z";
	user.id = "native-user-1";
	user.type = "user.message";
	user.data = jsonParse!(typeof(user.data))(`{"content":"ordinary"}`);
	session.handleEvent(user);
	drainNextTicks();
	assert(output.length == 2);
	assert(output[1].translated.canFind(`"uuid":"native-user-1"`));
	assert(output[1].translated.canFind(`"correlation_id":"nonce-1"`));

	SdkEvent start;
	start.timestamp = "2026-03-30T14:29:14.993Z";
	start.id = "native-turn-start-1";
	start.type = "assistant.turn_start";
	start.data = jsonParse!(typeof(start.data))(`{}`);
	session.handleEvent(start);
	drainNextTicks();
	assert(output.length == 3);
	assert(output[2].translated == `{"type":"turn/working"}`);
	auto rawStart = jsonParse!SdkEvent(output[2].raw);
	assert(rawStart.type == "assistant.turn_start");
	assert(rawStart.id == start.id);
	assert(rawStart.timestamp == start.timestamp);
	SdkEvent message;
	message.timestamp = "2026-03-30T14:29:14.993Z";
	message.id = "native-assistant-1";
	message.type = "assistant.message";
	message.data = jsonParse!(typeof(message.data))(`{"content":""}`);
	session.handleEvent(message);
	SdkEvent end;
	end.timestamp = "2026-03-30T14:29:14.993Z";
	end.type = "assistant.turn_end";
	end.data = jsonParse!(typeof(end.data))(`{}`);
	session.handleEvent(end);
	assert(output.length == 4);
	auto stop = jsonParse!TurnStopEvent(output[3].translated);
	assert(stop.type == "turn/stop" && stop.uuid == "native-assistant-1");
}

@("Copilot reports an interrupted idle result only for the aborted turn")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto session = new CopilotSession(null, 1, "session-123", "", ".");
	TurnEndReason[] reasons;
	session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "turn/result")
			reasons ~= jsonParse!TurnResultEvent(event.translated).end_reason;
	};
	void send(string type, string id)
	{
		SdkEvent event;
		event.timestamp = "2026-03-30T14:29:14.993Z";
		event.id = id;
		event.type = type;
		event.data = jsonParse!(typeof(event.data))(`{}`);
		session.handleEvent(event);
	}
	send("assistant.turn_start", "aborted-turn");
	send("abort", "abort");
	send("session.idle", "aborted-idle");
	send("assistant.turn_start", "following-turn");
	send("session.idle", "following-idle");
	drainNextTicks();
	assert(reasons == [TurnEndReason.interrupted, TurnEndReason.unspecified]);
}

unittest
{
	foreach (terminal; ["assistant.turn_end", "session.idle", "interrupted"])
	{
		auto session = new CopilotSession(null, 1, "scoped-stops", "", ".", null, null);
		TurnStopEvent[] stops;
		session.onOutput = (TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "turn/stop")
				stops ~= jsonParse!TurnStopEvent(event.translated);
		};

		void sendEvent(string type, string id, string data)
		{
			SdkEvent event;
			event.type = type;
			event.id = id;
			event.timestamp = "2026-03-30T14:29:14.993Z";
			event.data = jsonParse!(typeof(event.data))(data);
			session.handleEvent(event);
		}

		sendEvent("assistant.turn_start", "start", `{}`);
		sendEvent("tool.execution_start", "root", `{"toolCallId":"root","toolName":"task"}`);
		sendEvent("tool.execution_start", "child", `{"toolCallId":"child","toolName":"bash","parentToolCallId":"parent"}`);
		sendEvent("subagent.started", "nested", `{"toolCallId":"parent"}`);
		sendEvent("assistant.message_delta", "delta", `{"deltaContent":"nested output"}`);
		sendEvent("tool.execution_start", "other", `{"toolCallId":"other","toolName":"bash","parentToolCallId":"another-parent"}`);
		const interrupted = terminal == "interrupted";
		if (!interrupted)
			sendEvent("assistant.message", "native-message", `{"content":""}`);
		if (terminal == "assistant.turn_end")
			sendEvent(terminal, "end", `{}`);
		sendEvent("session.idle", "idle", `{}`);
		assert(stops.length == (interrupted ? 2 : 3), toJson(stops));
		assert(stops[0].parent_tool_use_id == "parent" && stops[0].uuid.length == 0);
		assert(stops[1].parent_tool_use_id == "another-parent" && stops[1].uuid.length == 0);
		if (!interrupted)
			assert(stops[2].parent_tool_use_id.length == 0 && stops[2].uuid == "native-message");
	}
}

unittest
{
	foreach (requestOrder; [["call-a", "call-b"], ["call-b", "call-a"]])
	{
		string[] dispatchedIds;
		ToolDispatchFn dispatch = (string tool, string tid, string itemId,
			JSONFragment args, ToolCallCancellation cancellation) {
			assert(tool == "Ask");
			dispatchedIds ~= itemId;
			return new Promise!McpResult;
		};
		auto session = new CopilotSession(null, 1, "same-name-tools", "", ".", null, dispatch);
		ItemStartedEvent[] starts;
		session.onOutput = (TranslatedEvent event) {
			auto started = jsonParse!ItemStartedEvent(event.translated);
			if (started.type == "item/started")
				starts ~= started;
		};

		void sendEvent(string type, string data)
		{
			SdkEvent event;
			event.type = type;
			event.timestamp = "2026-03-30T14:29:14.993Z";
			event.data = jsonParse!(typeof(event.data))(data);
			session.handleEvent(event);
		}

		auto startOrder = ["call-a", "call-b"];
		foreach (id; startOrder)
			sendEvent("tool.execution_start", format!(
				`{"toolCallId":"%s","toolName":"cydo-Ask","parentToolCallId":"parent-%s","arguments":{}}`)(id, id));
		assert(starts.length == startOrder.length, toJson(starts));
		foreach (i, id; startOrder)
		{
			assert(starts[i].item_type == "tool_use");
			assert(starts[i].item_id == id);
			assert(starts[i].parent_tool_use_id == "parent-" ~ id);
		}

		foreach (id; requestOrder)
			sendEvent("external_tool.requested", format!(
				`{"requestId":"request-%s","toolCallId":"%s","toolName":"cydo-Ask","arguments":{}}`)(id, id));

		assert(starts.length == startOrder.length, toJson(starts));
		assert(dispatchedIds == requestOrder, toJson(dispatchedIds));
	}
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : assertThrown;

	string[] dispatchedIds;
	ToolDispatchFn dispatch = (string tool, string tid, string itemId,
		JSONFragment args, ToolCallCancellation cancellation) {
		dispatchedIds ~= itemId;
		return new Promise!McpResult;
	};
	auto session = new CopilotSession(null, 1, "request-before-start", "", ".", null, dispatch);
	string[] output;
	session.onOutput = (TranslatedEvent event) { output ~= event.translated; };

	SdkEvent request;
	request.type = "external_tool.requested";
	request.timestamp = "2026-03-30T14:29:14.993Z";
	request.data = jsonParse!(typeof(request.data))(
		`{"requestId":"request-early","toolCallId":"call-early","toolName":"cydo-Ask","arguments":{}}`);
	void handleRequest()
	{
		try session.handleEvent(request);
		catch (Exception error)
		{
			assert(error.msg.canFind("call-early"), error.msg);
			throw error;
		}
	}
	assertThrown!Exception(handleRequest());
	assert(output.length == 0, toJson(output));
	assert(dispatchedIds.length == 0, toJson(dispatchedIds));
}

unittest
{
	import std.algorithm.searching : canFind;

	auto session = new CopilotSession(null, 1, "session-idle", "", ".");
	int abandonments;
	session.onToolCallsAbandoned = () { abandonments++; };

	string[] results;
	session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"type":"turn/result"`))
			results ~= event.translated;
	};

	SdkEvent idle;
	idle.timestamp = "2026-03-30T14:29:14.993Z";
	idle.type = "session.idle";
	idle.data = jsonParse!(typeof(idle.data))(`{}`);
	session.handleEvent(idle);
	assert(abandonments == 1);
	assert(results.length == 1);
	assert(!results[0].canFind(`"total_cost_usd"`), results[0]);
}

unittest
{
	auto agent = new CopilotAgent;
	agent.setSystemKeyword("SYSTEM");
	auto content = `{"type":"user.message","id":"system-id","data":{"content":"[SYSTEM: bootstrap"}}`
		~ "\n"
		~ `{"type":"user.message","id":"native-user-id","data":{"content":"ordinary"}}`
		~ "\n";
	auto boundaries = agent.extractPersistedHistoryBoundaries(content);
	assert(boundaries.length == 1);
	assert(boundaries[0].anchor == "native-user-id");
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.user);
}

unittest
{
	auto agent = new CopilotAgent;
	agent.setSystemKeyword("CYDO");
	auto content = `{"type":"user.message","id":"cydo-id","data":{"content":"[CYDO: bootstrap"}}`
		~ "\n"
		~ `{"type":"user.message","id":"system-id","data":{"content":"[SYSTEM: bootstrap"}}`;
	auto boundaries = agent.extractPersistedHistoryBoundaries(content);
	assert(boundaries.length == 1);
	assert(boundaries[0].anchor == "system-id");
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.user);
}

unittest
{
	@JSONPartial
	struct SerializedPermissionRequest
	{
		string sessionId;
		string requestId;
		@JSONPartial struct ResultPayload { string kind; }
		ResultPayload result;
	}

	void assertPayloadKind(string versionText, string expectedKind)
	{
		HandlePermissionRequestParams params;
		params.sessionId = "session-123";
		params.requestId = "request-456";
		params.result    = permissionDecisionForCopilotVersion(versionText);

		auto json = toJson(params);
		auto expected = format(
			`{"sessionId":"session-123","requestId":"request-456","result":{"kind":"%s"}}`,
			expectedKind,
		);
		assert(
			json == expected,
			format(
				"session.permissions.handlePendingPermissionRequest payload mismatch for version '%s': %s",
				versionText,
				json,
			),
		);

		auto payload = jsonParse!SerializedPermissionRequest(json);
		assert(payload.sessionId == "session-123");
		assert(payload.requestId == "request-456");
		assert(payload.result.kind == expectedKind);
	}

	assertPayloadKind("1.0.9", "approved");
	assertPayloadKind("1.0.39", "approve-once");
	assertPayloadKind("1.0.40", "approve-once");
	assertPayloadKind("", "approved");
	assertPayloadKind("1.0.x", "approved");
}

// ---- Session create/resume param structs ----

private struct ToolDefinition
{
	string name;
	string description;
	JSONFragment parameters;
	bool skipPermission;
}

private struct SystemMessageParam
{
	string mode;
	string content;
}

private struct SessionCreateParams
{
	string sessionId;
	@JSONOptional string configDir;
	@JSONOptional string model;
	string clientName;
	string workingDirectory;
	bool streaming;
	bool requestPermission;
	JSONFragment tools;
	@JSONOptional JSONFragment systemMessage;
}

private struct SessionResumeParams
{
	string sessionId;
	@JSONOptional string model;
	bool streaming;
	bool requestPermission;
	JSONFragment tools;
	@JSONOptional JSONFragment systemMessage;
}

/// Build tool definitions JSON array for session.create params.
/// Only includes tools if an MCP socket is configured (tools backend is available).
/// Tool names use `cydo-` prefix to avoid collisions with built-in or third-party tools.
/// The prefix is stripped to canonical names for dispatch (handleToolCall), and structured
/// tool_server/tool_source fields are set for UI events.
string buildToolDefinitions(SessionConfig config)
{
	import std.algorithm : canFind;

	if (config.mcpSocketPath.length == 0)
		return "[]";

	// Names use cydo- prefix to match what the LLM sends in tool_calls.
	ToolDefinition[] tools;
	tools ~= ToolDefinition("cydo-Task",
		taskToolDescription,
		JSONFragment(`{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"object"}}},"required":["tasks"]}`),
		true);
	tools ~= ToolDefinition("cydo-Bash",
		"Execute a shell command and return its output",
		JSONFragment(`{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}`),
		true);
	tools ~= ToolDefinition("cydo-SwitchMode",
		"Switch this task to a different mode",
		JSONFragment(`{"type":"object","properties":{"continuation":{"type":"string"}},"required":["continuation"]}`),
		true);
	tools ~= ToolDefinition("cydo-Handoff",
		handoffToolDescription,
		JSONFragment(`{"type":"object","properties":{"continuation":{"type":"string"},"prompt":{"type":"string"}},"required":["continuation","prompt"]}`),
		true);
	tools ~= ToolDefinition("cydo-AskUserQuestion",
		"Ask the user one or more questions",
		JSONFragment(`{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object"}}},"required":["questions"]}`),
		true);
	tools ~= ToolDefinition("cydo-Ask",
		askToolDescription,
		JSONFragment(`{"type":"object","properties":{"message":{"type":"string"},"tid":{"type":"integer"}},"required":["message"]}`),
		true);
	tools ~= ToolDefinition("cydo-Answer",
		answerToolDescription,
		JSONFragment(`{"type":"object","properties":{"qid":{"type":"integer"},"message":{"type":"string"}},"required":["qid","message"]}`),
		true);
	if (config.includeTools.canFind("Request"))
		tools ~= ToolDefinition("cydo-Request",
			requestToolDescription ~ config.toolPlaceholders["singletons"],
			JSONFragment(`{"type":"object","properties":{"to":{"type":"string"},"message":{"type":"string"}},"required":["to","message"]}`),
			true);
	if (config.includeTools.canFind("UnsandboxedCommand"))
		tools ~= ToolDefinition("cydo-UnsandboxedCommand",
			unsandboxedCommandToolDescription,
			JSONFragment(`{"type":"object","properties":{"command":{"type":"string"},"description":{"type":"string"},"cwd":{"type":"string"},"timeout":{"type":"integer"}},"required":["command","description","cwd","timeout"]}`),
			true);
	if (config.includeTools.canFind("CreateWorktree"))
		tools ~= ToolDefinition("cydo-CreateWorktree", createWorktreeToolDescription,
			JSONFragment(`{"type":"object","properties":{}}`), true);
	if (config.includeTools.canFind("CreateTask"))
		tools ~= ToolDefinition("cydo-CreateTask",
			createTaskToolDescription ~ "\n\nAvailable entry points:\n\n"
				~ config.toolPlaceholders["creatable_entry_points"],
			JSONFragment(`{"type":"object","properties":{"prompt":{"type":"string"},"title":{"type":"string"},"entry_point":{"type":"string"},"project":{"type":"string"},"start":{"type":"boolean"}},"required":["prompt"]}`),
			true);
	return toJson(tools);
}

unittest
{
	import std.algorithm : canFind;

	SessionConfig config;
	config.mcpSocketPath = "/tmp/cydo-mcp.sock";
	auto defaultTools = jsonParse!(ToolDefinition[])(buildToolDefinitions(config));
	assert(!defaultTools.canFind!(tool => tool.name == "cydo-Request"));
	assert(!defaultTools.canFind!(tool => tool.name == "cydo-UnsandboxedCommand"));
	assert(!defaultTools.canFind!(tool => tool.name == "cydo-CreateTask"));

	config.includeTools = ["UnsandboxedCommand", "Request"];
	config.toolPlaceholders = ["singletons": "- integrate: Integrate changes."];
	auto tools = jsonParse!(ToolDefinition[])(buildToolDefinitions(config));

	string[] expectedNames = [
		"cydo-Task",
		"cydo-Bash",
		"cydo-SwitchMode",
		"cydo-Handoff",
		"cydo-AskUserQuestion",
		"cydo-Ask",
		"cydo-Answer",
		"cydo-Request",
		"cydo-UnsandboxedCommand",
	];
	string[] expectedSchemas = [
		`{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"object"}}},"required":["tasks"]}`,
		`{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}`,
		`{"type":"object","properties":{"continuation":{"type":"string"}},"required":["continuation"]}`,
		`{"type":"object","properties":{"continuation":{"type":"string"},"prompt":{"type":"string"}},"required":["continuation","prompt"]}`,
		`{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object"}}},"required":["questions"]}`,
		`{"type":"object","properties":{"message":{"type":"string"},"tid":{"type":"integer"}},"required":["message"]}`,
		`{"type":"object","properties":{"qid":{"type":"integer"},"message":{"type":"string"}},"required":["qid","message"]}`,
		`{"type":"object","properties":{"to":{"type":"string"},"message":{"type":"string"}},"required":["to","message"]}`,
		`{"type":"object","properties":{"command":{"type":"string"},"description":{"type":"string"},"cwd":{"type":"string"},"timeout":{"type":"integer"}},"required":["command","description","cwd","timeout"]}`,
	];

	assert(tools.length == expectedNames.length);
	foreach (i, ref tool; tools)
	{
		assert(tool.name == expectedNames[i]);
		assert(tool.skipPermission);
		assert(tool.parameters.json == expectedSchemas[i]);
	}
	assert(tools[0].description == taskToolDescription);
	assert(tools[3].description == handoffToolDescription);
	assert(tools[5].description == askToolDescription);
	assert(tools[6].description == answerToolDescription);
	assert(tools[$ - 1].description == unsandboxedCommandToolDescription);

	config.includeTools ~= "CreateTask";
	config.toolPlaceholders["creatable_entry_points"] = "- agentic: Orchestrated session";
	auto withCreate = jsonParse!(ToolDefinition[])(buildToolDefinitions(config));
	assert(withCreate.length == tools.length + 1);
	auto create = withCreate[$ - 1];
	assert(create.name == "cydo-CreateTask");
	assert(create.skipPermission);
	assert(create.parameters.json == `{"type":"object","properties":{"prompt":{"type":"string"},"title":{"type":"string"},"entry_point":{"type":"string"},"project":{"type":"string"},"start":{"type":"boolean"}},"required":["prompt"]}`);
	assert(create.description == createTaskToolDescription
		~ "\n\nAvailable entry points:\n\n- agentic: Orchestrated session");
}

unittest
{
	import std.algorithm : canFind, filter;
	import std.array : array;

	SessionConfig config;
	config.mcpSocketPath = "/tmp/cydo-mcp.sock";
	auto defaults = jsonParse!(ToolDefinition[])(buildToolDefinitions(config));
	assert(!defaults.canFind!(tool => tool.name == "cydo-CreateWorktree"));

	config.includeTools = ["CreateWorktree"];
	auto tools = jsonParse!(ToolDefinition[])(buildToolDefinitions(config));
	auto offered = tools.filter!(tool => tool.name == "cydo-CreateWorktree").array;
	assert(offered.length == 1);
	assert(offered[0].parameters.json == `{"type":"object","properties":{}}`);
	assert(offered[0].description == createWorktreeToolDescription);
	assert(offered[0].skipPermission);
}

/// Build JSON params string for session.create.
string buildSessionCreateParams(string sessionId, string model, string workDir,
	SessionConfig config, string configDir = null)
{
	SessionCreateParams p;
	p.configDir         = configDir;
	p.sessionId         = sessionId;
	p.model             = model;
	p.clientName        = "cydo";
	p.workingDirectory  = workDir;
	p.streaming         = true;
	p.requestPermission = true;
	p.tools             = JSONFragment(buildToolDefinitions(config));
	if (config.appendSystemPrompt.length > 0)
	{
		SystemMessageParam sm;
		sm.mode    = "append";
		sm.content = config.appendSystemPrompt;
		p.systemMessage = JSONFragment(toJson(sm));
	}
	return toJson(p);
}

/// Build JSON params string for session.resume.
string buildSessionResumeParams(string sessionId, string model, SessionConfig config)
{
	SessionResumeParams p;
	p.sessionId         = sessionId;
	p.model             = model;
	p.streaming         = true;
	p.requestPermission = true;
	p.tools             = JSONFragment(buildToolDefinitions(config));
	if (config.appendSystemPrompt.length > 0)
	{
		SystemMessageParam sm;
		sm.mode    = "append";
		sm.content = config.appendSystemPrompt;
		p.systemMessage = JSONFragment(toJson(sm));
	}
	return toJson(p);
}

private struct CopilotMcpConfigEnv
{
	string CYDO_TID;
	string CYDO_SOCKET;
	string CYDO_TOOL_PLACEHOLDERS;
	string CYDO_INCLUDE_TOOLS;
}

private struct CopilotMcpConfigServer
{
	string command;
	string[] args;
	CopilotMcpConfigEnv env;
	int timeout = 2_147_483_647;
}

private struct CopilotMcpConfigServers { CopilotMcpConfigServer cydo; }
private struct CopilotMcpConfig { CopilotMcpConfigServers mcpServers; }

unittest
{
	auto session = new CopilotSession(null, 1, "client-generated-id",
		"test-model", "/test/workdir");
	string[] order;
	session.onOutput = (TranslatedEvent event) { order ~= "output"; };
	session.onNativeSessionStarted = (string sessionId) {
		order ~= "native:" ~ sessionId;
	};
	session.onNativeSessionPersisted = (id) { order ~= "persisted:" ~ id; };
	assert(order == ["native:client-generated-id"]);

	session.onSessionStarted("test-model", "/test/workdir");
	assert(order == ["native:client-generated-id", "output"],
		"Copilot must publish its native ID once before synthetic session/init");

	auto lateSession = new CopilotSession(null, 2, "late-id", "test-model",
		"/test/workdir");
	lateSession.onSessionStarted("test-model", "/test/workdir", true);
	string delivered;
	lateSession.onNativeSessionStarted = (string sessionId) { delivered = sessionId; };
	assert(delivered == "late-id");
	delivered = null;
	lateSession.onNativeSessionPersisted = (id) { delivered = id; };
	assert(delivered == "late-id");
}

/// Generate a temporary MCP config file for Copilot's --additional-mcp-config flag.
string generateCopilotMcpConfig(int tid, const ref NativeHistoryProfile profile,
	string[string] placeholders = null,
	string[] includeTools = null,
	string mcpSocketPath = "")
{
	import std.array : join;
	import std.exception : enforce;
	import std.file : exists, mkdirRecurse, write;

	auto cydoBin = cydoBinaryPath;
	if (cydoBin.length == 0)
		return null;

	enforce(profile.driver == AgentDriver.copilot,
		"Copilot MCP config requires a Copilot native history profile");
	auto configDir = buildPath(profile.root, "mcp-configs");
	if (!exists(configDir))
		mkdirRecurse(configDir);

	auto configPath = buildPath(configDir, "cydo-" ~ to!string(tid) ~ ".json");

	import ae.utils.array : nonNull;

	auto cfg = CopilotMcpConfig(CopilotMcpConfigServers(CopilotMcpConfigServer(
		cydoBin,
		["mcp-server"],
		CopilotMcpConfigEnv(
			to!string(tid),
			mcpSocketPath.nonNull,
			toJson(placeholders),
			includeTools is null ? "" : includeTools.join(","),
		),
	)));
	write(configPath, toJson(cfg));
	return configPath;
}

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, readText, rmdirRecurse;
	import std.path : buildPath;

	auto scratch = TestDir("cp");
	auto root = scratch.path;
	auto profile = NativeHistoryProfile(AgentDriver.copilot,
		buildPath(root, "supplied-profile"));
	auto placeholders = [
		"singletons": "- integrate: Integrate changes.",
		"creatable_entry_points": "- agentic: Orchestrated session",
	];
	auto configPath = generateCopilotMcpConfig(43, profile, placeholders);
	assert(configPath == buildPath(profile.root, "mcp-configs", "cydo-43.json"));
	assert(exists(configPath));
	@JSONPartial struct ConfigServer { string[string] env; }
	@JSONPartial struct Config { ConfigServer[string] mcpServers; }
	auto configEnv = jsonParse!Config(readText(configPath)).mcpServers["cydo"].env;
	assert(jsonParse!(string[string])(configEnv["CYDO_TOOL_PLACEHOLDERS"]) == placeholders);
	foreach (key; ["CYDO_CREATABLE_TYPES", "CYDO_SWITCHMODES", "CYDO_HANDOFFS", "CYDO_SINGLETONS"])
		assert(key !in configEnv);
	auto wrongDriverProfile = NativeHistoryProfile(AgentDriver.codex,
		buildPath(root, "wrong-driver"));
	assertThrown!Exception(generateCopilotMcpConfig(43, wrongDriverProfile));
}

/// Extract plain text from a tool result JSONFragment.
/// Handles both plain JSON strings and objects with a "content" or
/// "detailedContent" field (e.g. bash tool results from Copilot SDK).
string extractResultText(JSONFragment frag)
{
	if (frag.json.length == 0)
		return "";
	// Try as plain string first.
	try return jsonParse!string(frag.json);
	catch (Exception) {}
	// Try as object with content/detailedContent fields.
	@JSONPartial static struct ResultObj { string content; string detailedContent; }
	try
	{
		auto obj = jsonParse!ResultObj(frag.json);
		if (obj.content.length > 0)
			return obj.content;
		if (obj.detailedContent.length > 0)
			return obj.detailedContent;
	}
	catch (Exception) {}
	return "";
}

// A disconnect during the SDK handshake fails startup and prevents further RPCs.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, true, false);
	connection.takeRequest("ping");
	auto session = new CopilotSession(server, 1, "sdk-eof", "model", "/work");
	server.registerSession("sdk-eof", session);
	auto queued = new TestCopilotSubmissionOutcome(session.sendMessage(
		[ContentBlock("text", "waiting for SDK readiness")], "sdk-eof-queued"));

	connection.disconnect("SDK EOF", DisconnectType.graceful);
	assert(server.dead);

	string failure;
	server.sendRequest("ping", "{}")
		.then((JsonRpcResponse) { assert(false, "a failed SDK answered a request"); },
			(Exception e) { failure = e.msg; }).ignoreResult();
	drainNextTicks();
	assert(failure == "Copilot SDK is not running" && connection.sentMessages.length == 0);
	assert(queued.acceptedCount == 0 && queued.rejectedCount == 0);
	server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(queued.acceptedCount == 0 && queued.rejectedCount == 1
		&& queued.rejectionMessage == "JSON-RPC connection closed: SDK EOF");
}

unittest
{
	import std.algorithm : filter, startsWith;
	import std.array : array;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (ending; ["pending ping", "answered ping", "ping error",
		"ping error before EOF", "unsupported version before EOF"])
	{
		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.warning);
		stdThreadLocalLog = log;
		auto connection = new TestCopilotConnection;
		auto agent = new CopilotAgent;
		auto sdk = agent.sharedSdkServer_ = makeTestSdkProcess(connection, true, false);
		auto ping = connection.takeRequest("ping");
		auto session = new CopilotSession(sdk, 1, "starting", "model", "/work");
		sdk.registerSession("starting", session);
		int[] exits;
		string[] order;
		EndingCause[] endings;
		session.onEnding = (EndingCause cause, string reason) {
			endings ~= cause;
			order ~= "ending";
		};
		sdk.onReady({ assert(false, "disconnected SDK reached readiness"); },
			(Exception) { order ~= "readiness failed"; });
		session.onExit = (int status) {
			exits ~= status;
			order ~= "server exit";
		};
		ProcessLaunch launch;
		launch.executablePath = "/dev/null";
		auto oneShot = agent.completeOneShot("probe", "default", launch, "");
		string[] failures;
		oneShot.then((string) { assert(false, "disconnected SDK became ready"); },
			(Exception e) { failures ~= e.msg; }).ignoreResult();

		if (ending == "answered ping")
			respondToTestSdkPing(connection, ping);
		auto diagnostic = "JSON-RPC connection closed: shared SDK EOF";
		if (ending == "ping error" || ending == "ping error before EOF")
		{
			diagnostic = "ping refused";
			JsonRpcResponse refused;
			refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, diagnostic);
			connection.respond(ping, refused);
		}
		if (ending == "unsupported version before EOF")
		{
			diagnostic = "Copilot SDK protocol version is unsupported";
			JsonRpcResponse unsupported;
			unsupported.result = jsonParse!(typeof(unsupported.result))(
				`{"message":"health check","timestamp":0,"protocolVersion":1}`);
			connection.respond(ping, unsupported);
		}
		if (ending != "ping error")
			connection.disconnect("shared SDK EOF", DisconnectType.graceful);
		drainNextTicks();
		assert(sdk.state == SdkProcess.State.retiring && failures.length == 0);
		assert(exits.length == 0 && connection.sentMessages.length == 0);
		sdk.confirmedExit(42);
		drainNextTicksAndDueTimers();
		assert(sdk.state == SdkProcess.State.dead && connection.sentMessages.length == 0);
		assert(failures == [diagnostic], toJson(failures));
		assert(exits == [42] && session.startupFailure == diagnostic);
		assert(order == ["ending", "readiness failed", "server exit"], toJson(order));
		assert(endings == [ending == "pending ping" || ending == "answered ping"
			? EndingCause.lost : EndingCause.startupFailed]);
		auto warnings = log.messages.filter!(msg => msg.startsWith("Copilot SDK startup failed")).array;
		assert(warnings == ["Copilot SDK startup failed (pid 0, state initializing): object.Exception: "
			~ diagnostic], toJson(warnings));
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (resumeId; ["", "resume-after-exit"])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto sessionId = resumeId.length ? resumeId : "create-after-exit";
		auto session = attachSession(server, 1, sessionId, resumeId,
			"model", "/work", null, null, null, null, SessionConfig.init);
		int[] exits;
		session.onExit = (int status) { exits ~= status; };
		auto queued = new TestCopilotSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "queued during setup")], "queued"));
		int emitted;
		session.onOutput = (TranslatedEvent) { ++emitted; };
		connection.acceptAuthentication();
		auto request = connection.takeRequest(resumeId.length ? "session.resume" : "session.create");
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))("{}");
		connection.respond(request, response);
		connection.disconnect("after setup reply", DisconnectType.graceful);
		server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		assert(!session.alive && !session.sessionReady_ && emitted == 0);
		assert(exits == [42] && queued.acceptedCount == 0 && queued.rejectedCount == 1);
		assert(connection.sentMessages.length == 0);
	}
}

// EOF during unanswered setup leaves the route registered for confirmed exit.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (resumeId; ["", "resumed-session"])
	foreach (queueSubmission; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto sessionId = resumeId.length ? resumeId : "new-session";
		auto session = attachSession(server, 1, sessionId, resumeId,
			"model", "/work", null, null, null, null, SessionConfig.init);
		int[] exits;
		enum error = "JSON-RPC connection closed: while setup is pending";
		session.onExit = (int status) {
			assert(session.startupFailure == error, session.startupFailure);
			exits ~= status;
		};
		TestCopilotSubmissionOutcome queued;
		if (queueSubmission)
			queued = new TestCopilotSubmissionOutcome(session.sendMessage(
				[ContentBlock("text", "queued during setup")], "queued"));
		connection.acceptAuthentication();
		connection.takeRequest(resumeId.length ? "session.resume" : "session.create");

		connection.disconnect("while setup is pending", DisconnectType.graceful);
		drainNextTicks();
		assert(exits.length == 0);
		assert(session.startupFailure == error, session.startupFailure);
		if (queueSubmission)
			assert(queued.acceptedCount == 0 && queued.rejectedCount == 1
				&& queued.rejectionMessage == error);

		server.confirmedExit(73);
		drainNextTicksAndDueTimers();
		server.confirmedExit(74);
		drainNextTicksAndDueTimers();
		assert(exits == [73] && !session.alive);
		if (queueSubmission)
			assert(queued.acceptedCount == 0 && queued.rejectedCount == 1);
		assert(connection.sentMessages.length == 0);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (actionIndex, retireAction; [
		(CopilotSession session) { session.kill(); },
		(CopilotSession session) { session.end(EndMode.finishTurn); },
		(CopilotSession session) { session.invalidatePendingSubmittedMessages(); },
	])
	{
		bool invalidatesHistory = actionIndex == 2;
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, 1, "send-after-exit", "model", "/work");
		server.registerSession("send-after-exit", session);
		session.onSessionStarted("model", "/work");
		int[] exits;
		string[] order;
		session.onExit = (int status) {
			exits ~= status;
			order ~= "exit";
		};
		session.sendMessage([ContentBlock("text", "submitted")], "submitted")
			.then((AgentSubmissionReceipt receipt) {
				assert(receipt == AgentSubmissionReceipt.appServerAccepted);
				assert(exits.length == 0, "The send consumer must run before session exit");
				order ~= "accepted";
			}, (Exception e) {
				assert(invalidatesHistory && cast(SubmissionHistoryCancelled) e, e.msg);
				assert(exits.length == 0);
				order ~= "cancelled";
			}).ignoreResult();
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))("{}");
		connection.respond(connection.takeRequest("session.send"), response);
		connection.disconnect("after send reply", DisconnectType.graceful);
		retireAction(session);
		assert(exits.length == 0);
		server.confirmedExit(42);
		assert(exits.length == 0);
		drainNextTicksAndDueTimers();
		assert(exits == [42]);
		assert(order == [invalidatesHistory ? "cancelled" : "accepted", "exit"]);
		assert(connection.sentMessages.length == 0);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCopilotConnection;
	auto agent = new CopilotAgent;
	auto sdk = agent.sharedSdkServer_ = makeTestSdkProcess(connection, true);
	auto ping = connection.takeRequest("ping");
	import std.file : mkdir, rmdirRecurse, tempDir;
	import std.uuid : randomUUID;
	auto scratch = TestDir("cp");
	auto root = scratch.path;
	ProcessLaunch launch;
	launch.nativeHistoryProfile = NativeHistoryProfile(AgentDriver.copilot, root);
	launch.executablePath = "/dev/null";
	auto oneShot = agent.completeOneShot("probe", "default", launch, "");
	int rejected, ready, failed;
	string[] waiterErrors;
	oneShot.then((string) { assert(false); },
		(Exception) { ++rejected; }).ignoreResult();
	sdk.onReady({ throw new Exception("readiness action failed"); },
		(Exception e) { waiterErrors ~= e.msg; });
	sdk.onReady({ ++ready; }, (Exception) { ++failed; });
	respondToTestSdkPing(connection, ping);
	drainNextTicks();
	socketManager.loop();

	assert(rejected == 1 && ready == 1 && failed == 0 && sdk.state == SdkProcess.State.ready,
		"queued one-shot launch failure must settle without failing the shared SDK");
	assert(waiterErrors == ["readiness action failed"]);
}

version (unittest) private void respondToTestSdkPing(TestCopilotConnection connection, JsonRpcRequest ping)
{
	JsonRpcResponse response;
	response.result = jsonParse!(typeof(response.result))(
		`{"message":"health check","timestamp":0,"protocolVersion":2}`);
	connection.respond(ping, response);
}

// Each private SDK is released when its one-shot settles.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	enum Ending { createEOF, sendEOF, pendingCreateEOF, pendingSendEOF, createError, sendError, idle }
	foreach (ending; [Ending.createEOF, Ending.sendEOF, Ending.createError,
		Ending.sendError, Ending.idle, Ending.pendingCreateEOF, Ending.pendingSendEOF])
	{
		auto connection = new TestCopilotConnection;
		auto sdk = makeTestSdkProcess(connection, false, false);
		auto reply = new Promise!string;
		auto session = new OneShotCopilotSession(reply);
		string[] values, errors;
		reply.then((string value) { values ~= value; },
			(Exception e) { errors ~= e.msg; }).ignoreResult();
		startOneShotSession(sdk, session, "one-shot", "model", "/work", "hello");

		JsonRpcResponse success, refused;
		success.result = jsonParse!(typeof(success.result))("{}");
		refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "request refused");
		connection.acceptAuthentication();
		auto create = connection.takeRequest("session.create");
		if (ending != Ending.pendingCreateEOF)
			connection.respond(create, ending == Ending.createError ? refused : success);
		if (ending != Ending.createEOF && ending != Ending.pendingCreateEOF
			&& ending != Ending.createError)
		{
			drainNextTicks();
			auto send = connection.takeRequest("session.send");
			if (ending != Ending.pendingSendEOF)
				connection.respond(send, ending == Ending.sendError ? refused : success);
		}

		bool pendingEOF = ending == Ending.pendingCreateEOF || ending == Ending.pendingSendEOF;
		bool eof = pendingEOF || ending == Ending.createEOF || ending == Ending.sendEOF;
		if (eof)
		{
			connection.disconnect("one-shot EOF", DisconnectType.graceful);
			drainNextTicks();
			assert(sdk.dead && errors.length == 0 && values.length == 0);
			assert(connection.sentMessages.length == 0);
			assert("one-shot" in __traits(getMember, sdk, "sessions"));
			sdk.confirmedExit(42);
		}
		else if (ending == Ending.idle)
		{
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"one-shot","event":{"id":"idle","timestamp":"2026-03-30T14:29:14.993Z","type":"session.idle","data":{}}}}`);
			drainNextTicks();
			assert(values == [""] && errors.length == 0 && !sdk.dead);
			connection.respond(connection.takeRequest("session.destroy"), success);
		}
		drainNextTicksAndDueTimers();

		if (ending == Ending.createError || ending == Ending.sendError)
			assert(values.length == 0 && errors == ["request refused"]);
		if (eof)
			assert(values.length == 0 && errors == [pendingEOF
				? "JSON-RPC connection closed: one-shot EOF"
				: "completeOneShot: process exited with status 42"]);
		assert(sdk.dead && connection.sentMessages.length == 0);
		assert("one-shot" !in __traits(getMember, sdk, "sessions"));
	}
}

// An idle notification cannot replace the send receipt or hide its error.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (sendFails; [false, true])
	foreach (idleFirst; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto sdk = makeTestSdkProcess(connection, false, false);
		auto reply = new Promise!string;
		auto session = new OneShotCopilotSession(reply);
		string[] values, errors;
		reply.then((string value) { values ~= value; },
			(Exception e) { errors ~= e.msg; }).ignoreResult();
		startOneShotSession(sdk, session, "one-shot", "model", "/work", "hello");

		void idle()
		{
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"one-shot","event":{"id":"idle","timestamp":"2026-03-30T14:29:14.993Z","type":"session.idle","data":{}}}}`);
		}

		JsonRpcResponse success, refused;
		success.result = jsonParse!(typeof(success.result))("{}");
		refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "request refused");
		connection.acceptAuthentication();
		auto create = connection.takeRequest("session.create");
		if (!sendFails)
		{
			idle();
			drainNextTicks();
			assert(values.length == 0 && errors.length == 0 && connection.sentMessages.length == 0);
		}
		connection.respond(create, success);
		drainNextTicks();
		auto send = connection.takeRequest("session.send");

		if (idleFirst)
		{
			idle();
			if (!sendFails)
			{
				drainNextTicks();
				assert(values.length == 0 && errors.length == 0 && connection.sentMessages.length == 0);
			}
		}
		connection.respond(send, sendFails ? refused : success);
		if (!idleFirst)
		{
			if (!sendFails)
			{
				drainNextTicks();
				assert(values.length == 0 && errors.length == 0 && connection.sentMessages.length == 0);
			}
			idle();
		}
		drainNextTicksAndDueTimers();

		if (sendFails)
			assert(values.length == 0 && errors == ["request refused"]);
		else
		{
			assert(values == [""] && errors.length == 0 && !sdk.dead);
			connection.respond(connection.takeRequest("session.destroy"), success);
			drainNextTicksAndDueTimers();
		}
		assert(sdk.dead && connection.sentMessages.length == 0);
		assert("one-shot" !in __traits(getMember, sdk, "sessions"));
	}
}

version (unittest) private void checkCopilotCloseAfterEcho(bool responseFirst)
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.algorithm : canFind;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn(() { test.session.end(EndMode.finishTurn); });
	test.echo();
	test.submit("B");
	assert(test.connection.sentMessages.length == 0);
	if (responseFirst)
	{
		test.connection.respond(test.request, test.success());
		onNextTick(socketManager, &test.idle);
	}
	else
	{
		test.idle();
		test.connection.respond(test.request, test.success());
	}
	drainNextTicks();
	assert(!test.connection.sentMessages.canFind!(msg => msg.canFind(`"method":"session.send"`)),
		"Follow-up escaped before result sink closed the session: " ~ toJson(test.connection.sentMessages));
	assert(test.rejections.length == 1, toJson(test.rejections));
	test.server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(test.order == ["accepted", "user_message", "result", "exit"], toJson(test.order));
}

unittest // Closing on the held result rejects a follow-up queued after the echo.
{
	checkCopilotCloseAfterEcho(false);
}

unittest // An idle notification before the commit tick still precedes the follow-up.
{
	checkCopilotCloseAfterEcho(true);
}

unittest // An open session sends the follow-up after delivering the held result.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn(() {
		assert(!test.connection.sentMessages.canFind!(msg => msg.canFind(`"method":"session.send"`)),
			"Follow-up reached the wire before the result: " ~ toJson(test.connection.sentMessages));
	});
	test.echo();
	test.submit("B");
	test.idle();
	test.connection.respond(test.request, test.success());
	drainNextTicks();

	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));
	assert(test.connection.sentMessages.length == 1, toJson(test.connection.sentMessages));
	auto followUp = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(followUp.params.toJson()).prompt == "B");
}

@("Copilot session termination signals the SDK without an abort")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import cydo.agent.process : SignalLogger;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	enum sessionId = "terminate";
	auto server = new SdkProcess(SandboxInitLaunch([], ["sh", "-c",
		"trap 'exit 42' TERM; echo ready >&2; while IFS= read -r line; do :; done; exit 4"]),
		null, null, "copilot");
	auto session = new CopilotSession(server, 1, sessionId, "model", "/work");
	server.registerSession(sessionId, session);
	AgentSession route = session;
	auto guard = HangGuard("Copilot SDK exit after termination", { server.kill(); });
	scope (exit) guard.cancel();
	int[] exits;
	route.onExit = (int status) {
		guard.cancel();
		exits ~= status;
	};
	route.onStderr = (string line) {
		assert(line == "ready");
		route.end(EndMode.terminate);
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(signalLog.outbound.length > 0);
	foreach (message; signalLog.outbound)
		assert(jsonParse!JsonRpcRequest(message).method != "session.abort",
			"Copilot termination sent session.abort");
	assert(exits == [42] && signalLog.signals.length == 1);
}

version (linux) unittest
{
	import core.stdc.errno : ENOENT;

	enum executable = "/nonexistent/copilot";
	enum sessionId = "missing-executable";
	auto server = new SdkProcess(SandboxInitLaunch([], [executable]), null, null, "copilot");
	auto session = new CopilotSession(server, 1, sessionId, "model", "/work");
	server.registerSession(sessionId, session);
	AgentSession agentSession = session;
	int exits;
	Nullable!ExecFailure failureAtExit;
	agentSession.onExit = (int) {
		++exits;
		failureAtExit = agentSession.execFailure;
	};
	socketManager.loop();

	assert(exits == 1);
	assert(!failureAtExit.isNull && failureAtExit.get == ExecFailure(executable, ENOENT));
}

version (linux) unittest
{
	enum sessionId = "local-startup-failure";
	auto server = new SdkProcess(SandboxInitLaunch([], ["/bin/cat"]), null, null, "copilot");
	auto failing = new CopilotSession(server, 1, sessionId, "model", "/work");
	server.registerSession(sessionId, failing);

	AgentSession session = failing;
	int[] exits;
	session.onExit = (int status) {
		exits ~= status;
		assert(!server.dead);
		assert(session.execFailure.isNull);
	};
	scope (exit)
	{
		server.shutdown();
		socketManager.loop();
	}
	server.unregisterSession(sessionId);
	failing.handleStartupFailure(new Exception("session setup failed"));
	assert(exits == [1]);
}

@("Copilot history skips malformed records")
unittest
{
	auto replay = (new CopilotAgent).createHistoryReplay();
	enum prompt = `{"type":"user.message","id":"prompt","data":{"content":"hello"}}`;
	foreach (line; ["", `"user.message"`, prompt ~ " garbage"])
		assert(replay.translateHistoryLine(line, 1).length == 0, toJson(line));
	assert(replay.translateHistoryLine(prompt, 1).length == 1);
}

@("Copilot replay validates timestamps before dispatching typed rows")
unittest
{
	import std.exception : assertThrown;

	auto replay = (new CopilotAgent).createHistoryReplay();
	assert(replay.translateHistoryLine(`{"timestamp":"invalid"}`, 1).length == 0);
	foreach (line; [
		`{"type":"unknown","timestamp":"invalid"}`,
		`{"type":"subagent.started","timestamp":"invalid"}`,
		`{"type":"assistant.message","timestamp":"invalid","data":{"content":""}}`,
	])
		assertThrown!Exception(replay.translateHistoryLine(line, 1));
}

@("Copilot session metadata skips malformed records and continues reading")
unittest
{
	import std.file : remove, tempDir, write;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cp");
	auto path = buildPath(scratch.path, "events.jsonl");
	auto agent = new CopilotAgent;
	DiscoveredSession session;
	session.exactHistoryPath = path;
	enum malformed = "\n" ~ `"user.message"` ~ "\n"
		~ `{"type":"session.start","data":{"context":{"cwd":"/discard"}}} garbage` ~ "\n"
		~ `{"type":"user.message","data":{"content":"discard"}} garbage` ~ "\n";
	write(path, malformed);
	auto meta = agent.readSessionMeta(session);
	assert(meta.title.length == 0 && meta.projectPath.length == 0 && !meta.hasMessages);

	write(path, malformed
		~ `{"type":"session.start","data":{"context":{"cwd":"/workspace"}}}` ~ "\n"
		~ `{"type":"user.message","data":{"content":"hello"}}` ~ "\n");
	meta = agent.readSessionMeta(session);
	assert(meta.title == "hello" && meta.projectPath == "/workspace" && meta.hasMessages);
}

@("Malformed Copilot history records cannot supply prompt identities")
unittest
{
	auto agent = new CopilotAgent;
	agent.setSystemKeyword("SYSTEM");
	enum prompt = `{"type":"user.message","id":"prompt","data":{"content":"hello"}}`;
	foreach (line; ["", `"user.message"`, prompt ~ " garbage"])
	{
		assert(!agent.isHistoryPrompt(line), toJson(line));
		assert(!agent.historyRecordIdMatchesLine(line, 1, "prompt"), toJson(line));
		assert(!agent.historyRecordIdMatchesLine(line, 1, ""), toJson(line));
		assert(agent.extractPersistedHistoryBoundaries(line ~ "\n").length == 0, toJson(line));
	}

	assert(agent.isHistoryPrompt(prompt));
	assert(agent.historyRecordIdMatchesLine(prompt, 1, "prompt"));
	auto boundaries = agent.extractPersistedHistoryBoundaries(prompt ~ "\n");
	assert(boundaries.length == 1 && boundaries[0].anchor == "prompt");
}

@("Copilot tool starts preserve arguments and emit a delta for nonempty objects and non-objects")
unittest
{
	foreach (arguments; [`{"path":"README.md"}`, `[]`, `"{broken"`, `null`])
	{
		auto session = new CopilotSession(null, 1, "tool-arguments", "", ".");
		string[] output;
		session.onOutput = (TranslatedEvent event) { output ~= event.translated; };

		SdkEvent event;
		event.type = "tool.execution_start";
		event.timestamp = "2026-03-30T14:29:14.993Z";
		event.data = jsonParse!(typeof(event.data))(
			`{"toolCallId":"call","toolName":"read","arguments":` ~ arguments ~ "}");
		session.handleEvent(event);

		assert(output.length == 2, arguments);
		auto started = jsonParse!ItemStartedEvent(output[0]);
		assert(started.type == "item/started" && started.item_type == "tool_use");
		assert(started.item_id == "call" && started.input.json == arguments);
		auto delta = jsonParse!ItemDeltaEvent(output[1]);
		assert(delta.type == "item/delta" && delta.delta_type == "input_json_delta");
		assert(delta.item_id == started.item_id && delta.content == arguments);
	}
}

@("Copilot rejects malformed tool start JSON before emitting events")
unittest
{
	auto session = new CopilotSession(null, 1, "malformed-tool-start", "", ".");
	session.onOutput = (TranslatedEvent event) { assert(false, event.translated); };
	session.handleToolExecutionStart(JSONFragment(
		`{"toolCallId":"call","toolName":"read","arguments":{broken}`));
}

@("Copilot history translates a prompt with whitespace around the type separator")
unittest
{
	auto replay = (new CopilotAgent).createHistoryReplay();
	auto events = replay.translateHistoryLine(
		`{"type" : "user.message","id":"prompt","data":{"content":"hello"}}`, 1);
	assert(events.length == 1);
	auto started = jsonParse!ItemStartedEvent(events[0].translated);
	assert(started.type == "item/started" && started.item_type == "user_message");
	assert(started.uuid == "prompt");
	assert(started.content.length == 1 && started.content[0].text == "hello");
}

@("Copilot fork classification rejects malformed history")
unittest
{
	auto agent = new CopilotAgent;
	foreach (line; ["", `"user.message"`, `{"type":"user.message","id":"prompt"} garbage`])
		assert(!agent.isForkableLine(line), toJson(line));
}

@("Copilot fork classification uses the top-level type regardless of spacing")
unittest
{
	auto agent = new CopilotAgent;
	assert(agent.isForkableLine(`{"type" : "user.message","id":"prompt"}`));
	assert(agent.isForkableLine(`{"type" : "assistant.message","id":"reply"}`));
	assert(!agent.isForkableLine(`{"data":{"type":"user.message"},"type":"session.start","id":"start"}`));
}

@("Copilot tool starts suppress the input delta for empty objects")
unittest
{
	foreach (arguments; ["{}", "{ }", "{\n}"])
	{
		auto session = new CopilotSession(null, 1, "empty-tool-arguments", "", ".");
		string[] output;
		session.onOutput = (TranslatedEvent event) { output ~= event.translated; };

		// SDK event data is reserialized before dispatch, which strips whitespace.
		// Call the handler with a fragment to exercise each spelling at the parse site.
		session.handleToolExecutionStart(JSONFragment(
			`{"toolCallId":"call","toolName":"read","arguments":` ~ arguments ~ "}"));

		assert(output.length == 1, toJson(arguments));
		auto started = jsonParse!ItemStartedEvent(output[0]);
		assert(started.type == "item/started" && started.item_type == "tool_use");
		assert(started.item_id == "call" && started.input.json == arguments);
	}
}

@("Ready Copilot transport retirement notifies every route before confirmed exit")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	string[][2] endings;
	int[][2] exits;

	void registerRoute(int tid, string sessionId)
	{
		auto session = new CopilotSession(server, tid, sessionId, "model", "/work");
		server.registerSession(sessionId, session);
		session.onSessionStarted("model", "/work");
		session.onEnding = (EndingCause cause, string reason) { endings[tid - 1] ~= reason; };
		session.onExit = (int status) { exits[tid - 1] ~= status; };
	}
	registerRoute(1, "first");
	registerRoute(2, "second");
	connection.disconnect("stdout EOF", DisconnectType.graceful);
	drainNextTicksAndDueTimers();

	enum reason = "lost contact with the Copilot SDK: stdout EOF";
	assert(server.state == SdkProcess.State.retiring);
	assert(endings[0] == [reason] && endings[1] == [reason]);
	assert(exits[0].length == 0 && exits[1].length == 0);

	server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(exits[0] == [42] && exits[1] == [42]);
	assert(endings[0] == [reason] && endings[1] == [reason]);
}

unittest
{
	import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
	import std.algorithm : startsWith;
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.file : exists, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto previous = signal(SIGPIPE, SIG_IGN);
	scope (exit) signal(SIGPIPE, previous);
	auto scratch = TestDir("cp");
	auto root = scratch.path;
	auto termMarker = buildPath(root, "term");
	auto release = buildPath(root, "release");
	auto ready = buildPath(root, "ready");
	SdkProcess server;
	auto handshake = new FixtureExitHandshake("Copilot SDK exit after writer loss", { server.kill(); });
	scope (exit) handshake.dispose();
	server = new SdkProcess(SandboxInitLaunch([], ["sh", "-c", q"SCRIPT
trap 'touch "$1"; exit 42' TERM
IFS= read -r ping || exit 1
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":0,"protocolVersion":2}}'
printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
while ! test -f "$4"; do :; done
exec 0<&-
echo "writer closed" >&2
while ! test -f "$3"; do sleep 0.05; done
printf x > "$2"
SCRIPT", "writer-loss", termMarker, handshake.ackPath, release, ready]), null, null, null);
	server.onReady({ write(ready, ""); }, (Exception e) { assert(handshake.fired(), e.msg); });
	auto session = new CopilotSession(server, 1, "broken-pipe", "test-model", "/test");
	server.registerSession("broken-pipe", session);

	string[] endings;
	string rejection;
	bool lostInputBeforeExit;
	int[] exits;
	session.onExit = (int status) {
		handshake.observedExit();
		exits ~= status;
	};
	session.onEnding = (EndingCause cause, string reason) {
		if (handshake.fired())
			return;
		endings ~= reason;
		assert(cause == EndingCause.lost);
		lostInputBeforeExit = server.dead && session.alive && session.canKill
			&& session.inputClosed && exits.length == 0;
		server.sendRequest("ping", "{}").then((JsonRpcResponse) {
			assert(false, "closed SDK stdin accepted a request");
		}, (Exception e) {
			rejection = e.msg;
		}).ignoreResult();
		write(release, "");
	};
	session.onStderr = (string line) {
		assert(line == "writer closed");
		server.sendRequest("ping", "{}").ignoreResult();
	};
	socketManager.loop();
	handshake.assertComplete();

	assert(lostInputBeforeExit && exits.length == 1 && !session.alive);
	assert(endings.length == 1 && endings[0].startsWith("lost contact with the Copilot SDK"));
	assert(rejection == "Copilot SDK is not running");
	assert(!exists(termMarker));
}

unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.protocol : ItemStartedEvent;
	@JSONPartial struct EventType { string type; }
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	enum Outcome { accepted, rejected, exited }
	foreach (outcome; [Outcome.accepted, Outcome.rejected, Outcome.exited])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, 1, "late-echo", "model", "/work");
		server.registerSession("late-echo", session);
		session.onSessionStarted("model", "/work");
		string[] echoed;
		session.onOutput = (TranslatedEvent event) {
			if (jsonParse!EventType(event.translated).type == "item/started")
			{
				auto item = jsonParse!ItemStartedEvent(event.translated);
				assert(item.item_type == "user_message");
				echoed ~= item.content[0].text;
			}
		};
		int eventId;
		void sdkEvent(string eventType, string data)
		{
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":`
				~ `{"sessionId":"late-echo","event":{"id":` ~ toJson(to!string(++eventId))
				~ `,"timestamp":"2026-01-01T00:00:00Z","type":`
				~ toJson(eventType) ~ `,"data":` ~ data ~ `}}}`);
		}
		JsonRpcResponse accepted;
		accepted.result = jsonParse!(typeof(accepted.result))("{}");

		auto a = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "A")]));
		connection.respond(connection.takeRequest("session.send"), accepted);
		drainNextTicksAndDueTimers();
		sdkEvent("session.idle", "{}");
		auto b = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "B")]));
		auto request = connection.takeRequest("session.send");
		auto c = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "C")]));

		session.end(EndMode.finishTurn);
		connection.takeRequest("session.abort");
		drainNextTicksAndDueTimers();
		assert(a.acceptedCount == 1 && b.acceptedCount == 0 && b.rejectedCount == 0);
		assert(c.rejectedCount == 1 && session.expectedUserMessages.length == 2);
		sdkEvent("user.message", `{"content":"A"}`);
		if (outcome == Outcome.accepted)
		{
			connection.respond(request, accepted);
			drainNextTicksAndDueTimers();
			sdkEvent("user.message", `{"content":"B"}`);
		}
		else if (outcome == Outcome.rejected)
		{
			JsonRpcResponse rejection;
			rejection.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "rejected");
			connection.respond(request, rejection);
		}
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(echoed.length == (outcome == Outcome.accepted ? 2 : 1));
		assert(echoed == (outcome == Outcome.accepted ? ["A", "B"] : ["A"]));
		assert(b.acceptedCount == (outcome == Outcome.accepted ? 1 : 0));
		assert(b.rejectedCount == (outcome == Outcome.accepted ? 0 : 1));
		assert(session.expectedUserMessages.length == 0);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (closure; ["retirement", "end", "route exit", "ending", "detached"])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, 1, "permission-test", "model", "/work");
		server.registerSession("permission-test", session);
		session.onSessionStarted("model", "/work");
		JsonRpcResponse permission()
		{
			connection.receive(`{"jsonrpc":"2.0","id":103,"method":"permission.request","params":{"sessionId":"permission-test","kind":"shell","toolCallId":"test"}}`);
			drainNextTicksAndDueTimers();
			assert(connection.sentMessages.length == 1);
			auto response = jsonParse!JsonRpcResponse(connection.sentMessages[0]);
			connection.sentMessages = null;
			return response;
		}
		auto response = permission();
		assert(!response.isError && jsonParse!SdkPermissionResult(toJson(response.result)).kind == "approved");
		if (closure == "retirement")
			server.shutdown();
		else if (closure == "route exit")
			session.handleExit(0);
		else if (closure == "ending")
			session.beginEnding(EndingCause.requested, "Ending for test");
		else if (closure == "detached")
			server.unregisterSession("permission-test");
		else
		{
			session.end(EndMode.finishTurn);
			connection.takeRequest("session.abort");
		}
		response = permission();
		assert(!response.isError);
		assert(jsonParse!SdkPermissionResult(toJson(response.result)).kind
			== "denied-no-approval-rule-and-could-not-request-from-user");
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}
}

@("Copilot event permissions get typed decisions for live, ending and detached routes")
unittest
{
	import cydo.agent.sdk : SdkSessionEventParams;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto owner = makeTestSdkProcess(connection, false, false);
	auto session = new CopilotSession(owner, 1, "permission-test", "model", "/work");
	owner.registerSession("permission-test", session);
	session.onSessionStarted("model", "/work");

	void sendPermissionEvent()
	{
		SdkSessionEventParams params;
		params.sessionId = "permission-test";
		params.event.id = "event";
		params.event.type = "permission.requested";
		params.event.data = jsonParse!(typeof(params.event.data))(`{"requestId":"permission-id","resolvedByHook":false}`);
		JsonRpcRequest event;
		event.method = "session.event";
		event.params = jsonParse!(typeof(event.params))(toJson(params));
		connection.receive(toJson(event));
		drainNextTicksAndDueTimers();
	}

	void expectPermission(string expected)
	{
		sendPermissionEvent();
		auto request = connection.takeRequest("session.permissions.handlePendingPermissionRequest");
		auto payload = jsonParse!HandlePermissionRequestParams(toJson(request.params));
		assert(payload.sessionId == "permission-test" && payload.requestId == "permission-id");
		assert(payload.result.kind == expected);
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(`{"success":true}`);
		connection.respond(request, response);
		drainNextTicksAndDueTimers();
		assert(connection.sentMessages.length == 0);
	}

	session.replayMode = true;
	sendPermissionEvent();
	assert(connection.sentMessages.length == 0);
	session.replayMode = false;
	expectPermission("approved");
	enum denied = "denied-no-approval-rule-and-could-not-request-from-user";
	session.beginEnding(EndingCause.requested, "Ending for test");
	expectPermission(denied);
	owner.unregisterSession("permission-test");
	expectPermission(denied);
}

@("Copilot reap precedes retained stdout EOF and notifies once")
unittest
{
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import core.sys.posix.unistd : close;
	import posix = core.sys.posix.unistd;
	import std.exception : errnoEnforce;
	import std.string : toStringz;
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : FixtureExitHandshake;

	auto scratch = TestDir("copilot-reap");
	auto releasePipe = buildPath(scratch.path, "release");
	auto ready = buildPath(scratch.path, "ready");
	errnoEnforce(mkfifo(releasePipe.toStringz, S_IRUSR | S_IWUSR) == 0);
	auto releaseFd = open(releasePipe.toStringz, O_RDWR | O_CLOEXEC);
	errnoEnforce(releaseFd >= 0);
	scope (exit) if (releaseFd >= 0) close(releaseFd);
	SdkProcess owner;
	auto handshake = new FixtureExitHandshake("Copilot SDK exit after reap and retained stdout EOF", {
		close(releaseFd);
		releaseFd = -1;
		owner.kill();
	});
	scope (exit) handshake.dispose();
	owner = new SdkProcess(SandboxInitLaunch([], ["sh", "-c",
		q"SCRIPT
IFS= read -r header || exit 1
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":0,"protocolVersion":2}}'
printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
while ! test -f "$3"; do :; done
exec 3< "$1" 4> "$2"
(IFS= read -r release <&3 && test "$release" = x && printf x >&4) &
exit 23
SCRIPT", "reap-first", releasePipe, handshake.ackPath, ready]), null, null, null);
	owner.onReady({ write(ready, ""); }, (Exception e) { assert(handshake.fired(), e.msg); });
	auto session = new CopilotSession(owner, 1, "reap-first", "test-model", "/work");
	owner.registerSession("reap-first", session);
	EndingCause[] endings, endingsAtExit;
	int[] exits;
	session.onEnding = (EndingCause cause, string reason) {
		if (handshake.fired())
			return;
		assert(owner.dead && session.alive && exits.length == 0);
		endings ~= cause;
		errnoEnforce(posix.write(releaseFd, "x\n".ptr, 2) == 2);
	};
	session.onExit = (int status) {
		endingsAtExit = endings;
		exits ~= status;
		handshake.observedExit();
	};
	socketManager.loop();
	handshake.assertComplete();
	assert(endingsAtExit == [EndingCause.exited]);
	assert(exits.length == 1 && !session.alive);
}

version (linux)
@("Copilot reports startup failure and memory attribution on exit during SDK resume")
unittest
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
	import std.file : mkdir, write;

	foreach (phase; ["ping", "session.resume"])
	{
		auto scratch = TestDir("copilot-resume-memory");
		enum scopePath = "/run-sdk.scope";
		auto dir = scratch.path ~ scopePath;
		mkdir(dir);
		auto events = dir ~ "/memory.events.local";
		write(events, "oom 0\noom_kill 0\n");
		write(dir ~ "/cgroup.procs", "");
		auto release = buildPath(scratch.path, "release");

		auto server = new SdkProcess(SandboxInitLaunch([], ["bash", "-c", q"SH
			read_frame() {
				IFS= read -r header && IFS= read -r separator || return
				length="${header#Content-Length: }"
				IFS= read -r -N "${length%$'\r'}" request
			}
			send_frame() {
				printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"
			}
			read_frame || exit 10
			case "$request" in *'"method":"ping"'*'"id":1'*) ;; *) exit 11 ;; esac
			if test "$2" = session.resume; then
				send_frame '{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":0,"protocolVersion":2}}'
				read_frame || exit 12
				case "$request" in *'"method":"auth.getStatus"'*'"id":2'*) ;; *) exit 13 ;; esac
				send_frame '{"jsonrpc":"2.0","id":2,"result":{"isAuthenticated":true,"login":"test"}}'
				read_frame || exit 14
				case "$request" in *'"method":"session.resume"'*'"sessionId":"persisted-session"'*) ;; *) exit 15 ;; esac
			fi
			echo "$2" >&2
			while ! test -f "$1"; do sleep 0.02; done
			exit 137
SH", "test-copilot", release, phase]), null, null, "copilot");
		auto session = attachSession(server, 1, "persisted-session", "persisted-session",
			"model", "/work", null, null, null, null, SessionConfig.init);
		auto child = __traits(getMember, server, "process");
		auto fixture = new FixtureProcessCleanup(child, descendants: true);
		auto guard = HangGuard("Copilot attributed process exit during " ~ phase, &fixture.kill);
		scope (exit) guard.cancel();

		bool requestPending;
		session.onStderr = (string line) {
			assert(line == phase);
			requestPending = true;
			attachMemoryScopeFixture(child, scratch.path, scopePath, {
				write(events, "oom 1\noom_kill 1\n");
				write(release, "");
			});
		};
		int[] exits;
		session.onExit = (int status) {
			guard.cancel();
			exits ~= status;
			assert(session.startupFailure.length > 0);
			assert(session.execFailure.isNull);
			assert(session.memoryKill.get == MemoryKill(MemoryKiller.kernelTaskLimit, 1));
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(requestPending && exits == [137]);
	}
}

@("Copilot consumes abort at idle and across a new native sub-turn")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto session = new CopilotSession(null, 1, "abort-probe", "", ".");
	TurnEndReason[] reasons;
	session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "turn/result")
			reasons ~= jsonParse!TurnResultEvent(event.translated).end_reason;
	};
	void send(string type, string id)
	{
		SdkEvent event;
		event.timestamp = "2026-03-30T14:29:14.993Z";
		event.id = id;
		event.type = type;
		event.data = jsonParse!(typeof(event.data))(`{}`);
		session.handleEvent(event);
	}
	send("abort", "abort-while-idle");
	send("session.idle", "idle-while-idle");
	send("assistant.turn_start", "first-turn");
	send("abort", "abort-first");
	send("abort", "abort-first-again");
	send("session.idle", "first-idle");
	send("session.idle", "first-idle-again");
	send("assistant.turn_start", "second-turn");
	send("abort", "abort-second");
	send("assistant.turn_start", "third-turn");
	send("session.idle", "third-idle");
	drainNextTicks();
	assert(reasons == [TurnEndReason.unspecified, TurnEndReason.interrupted,
		TurnEndReason.unspecified, TurnEndReason.unspecified]);
	import std.stdio : writeln;
	writeln("COPILOT_ABORT_SEQUENCE ", reasons);
}
