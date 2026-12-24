module cydo.agent.drivers.copilot;

version (unittest) import cydo.runtime.launch.types : testLaunch;
import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;

import cydo.foundation.observed : Observed;
import cydo.foundation.platform.process : EnvironmentEntry;
import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind, find;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.logger : tracef, warningf;
import std.path : buildPath, dirName, expandTilde;
import std.typecons : Nullable;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import ae.utils.vec : Vec;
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

import cydo.agent.process : ExecFailure, ProcessPurpose, SpawnInvocation, TaskSpawnOptions;
import cydo.agent.sdk : SdkHost, SdkProcess, SdkSessionHandler,
	SdkPermissionResult, HandlePermissionRequestParams,
	SdkEvent, EmptyResult;
version (unittest) import cydo.agent.sdk : makeTestSdkProcess;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, wrapKnownSystemMessage;
import cydo.agent.contract : ActionState, ActionSupport, ResourceDiscovery, HistoryAccess, HistoryTarget, ResourceLiveState, wholeSessionCapabilities;
import cydo.agent.contract : Agent, DriverHistory, DriverHistoryLaunch, DriverServedHistoryAgent, HistoryReplay, DiscoveredSession, InterruptedToolCallRepair,
	PersistedHistoryBoundary,
	RewindResult, SessionConfig, SessionMeta;
import cydo.protocol : stampTurnBoundary, translatedEventAs, translatedEventHead, ContentBlock, ItemStartedEvent, ProcessExitEvent,
	ProcessStderrEvent, SessionContextUsageEvent, SessionStatusEvent, SessionInitEvent, TranslatedEvent, TurnEndReason, TurnResultEvent, TaskResourceKind, TurnWorkingEvent, HistoryBoundary, HistoryBoundaryKind,
	McpServerState, McpServerStatus;
import cydo.agent.session : unsupportedImageInput, ImageInputCapability, ImageInputRefused, AbortedToolCallCorrection, ResourceSessionCallbacks, AgentSession, NativeHistoryMutationSession, NativeRunHost, EndingCause, SessionEnding, EndMode, AgentSubmissionReceipt, BackgroundWork,
	MessageSource, ModelChange, SubmissionHistoryCancelled, InputState, InputStateObserver, McpStatusSession, McpStatusReply,
	ToolAdmission, ToolAdmissionRequest, ToolAdmissionSession;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch, ResolvedSandbox;
import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath, effectiveEnvValue,
	executableMountPaths, resolveExecutablePath;
import cydo.foundation.text.title : truncateTitle;

import cydo.agent.drivers.copilot_translate;
import cydo.agent.drivers.copilot_subagents : CopilotSubagentProjection, CopilotSubagentRuns;
version (unittest) import cydo.protocol : AgentNoticeEvent, ItemCompletedEvent,
	ItemDeltaEvent, ItemResultEvent, TaskDiagnosticSeverity, TurnStopEvent;

@JSONPartial
private struct CpPersistedEventBase
{
	string type;
	@JSONOptional string agentId;
	string id;
	@JSONOptional Nullable!string timestamp;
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

// ---------------------------------------------------------------------------
// CopilotAgent — Agent descriptor for GitHub Copilot CLI via SDK protocol.
// ---------------------------------------------------------------------------

private struct PersistedEventsRequest
{
	string sessionId;
	@JSONOptional Nullable!string cursor;
}

private struct PersistedEventsPage(Event)
{
	Event[] events;
	@JSONOptional Nullable!string cursor;
	bool hasMore;
	string cursorStatus;
}

private struct CopilotPersistedRows
{
	private string[string] seen;

	bool accept(string id, const(char)[] raw)
	{
		if (!id.length)
			return true;
		if (auto previous = id in seen)
		{
			enforce(*previous == raw, "Conflicting Copilot history rows for event: " ~ id);
			return false;
		}
		seen[id] = raw.idup;
		return true;
	}
}

static assert(isOwnedJson!CopilotPersistedRows);

@("Copilot deduplication retains independent row bytes")
unittest
{
	import core.memory : GC;

	enum prefix = `{"events":[`;
	enum row = `{"id":"event","type":"session.start"}`;
	auto page = (prefix ~ row ~ "]}").idup;
	auto raw = page[prefix.length .. prefix.length + row.length];
	CopilotPersistedRows rows;
	assert(rows.accept("event", raw));
	assert(!rows.accept("event", raw));
	auto retained = rows.seen["event"];
	assert(retained == row && retained.ptr !is raw.ptr);
	assert(GC.addrOf(retained.ptr) is retained.ptr && retained.ptr !is GC.addrOf(page.ptr));
}

private Promise!(SdkEvent[]) readPersistedEvents(SdkProcess server, string sessionId)
{
	@JSONPartial static struct PageReply { PersistedEventsPage!JSONFragment result; }

	auto result = new Promise!(SdkEvent[]);
	CopilotPersistedRows rows;
	SdkEvent[] events;
	void readPage(Nullable!string cursor)
	{
		server.sendRequest("sessions.readPersistedEvents", toJson(PersistedEventsRequest(sessionId, cursor)))
			.then((JsonRpcResponse response) {
				if (!response.error.isNull)
					throw new JsonRpcException(response.error.get);
				auto page = jsonParse!PageReply(response.source).result;
				switch (page.cursorStatus)
				{
				case "expired":
					// The expired cursor restarts the snapshot from its first row.
					events = null;
					rows = CopilotPersistedRows.init;
					readPage(Nullable!string.init);
					break;
				case "ok":
					foreach (raw; page.events)
					{
						auto event = jsonParse!SdkEvent(raw.json);
						if (rows.accept(event.id, raw.json))
							events ~= event;
					}
					if (page.hasMore)
					{
						enforce(!page.cursor.isNull, "Copilot history page is missing its continuation cursor");
						readPage(page.cursor);
					}
					else
						result.fulfill(events);
					break;
				default:
					throw new Exception("Unknown Copilot history cursor status: " ~ page.cursorStatus);
				}
			}).except((Exception error) { result.reject(error); }).ignoreResult();
	}
	readPage(Nullable!string.init);
	return result;
}

private enum CopilotCut { forkPrefix, undoResponse }

private Promise!string resolveHistoryCut(SdkProcess server, string sessionId,
	HistoryBoundary boundary, CopilotCut operation)
{
	if (boundary.kind == HistoryBoundaryKind.user || boundary.anchor.length == 0)
		return resolve(boundary.anchor);
	import std.algorithm : startsWith;
	enforce(boundary.kind == HistoryBoundaryKind.agent_turn && boundary.anchor.startsWith("through:"),
		"Invalid Copilot history boundary: " ~ boundary.anchor);
	return readPersistedEvents(server, sessionId)
		.then((SdkEvent[] events) => historyCutFromEvents(events, boundary, operation));
}

private string historyCutFromEvents(SdkEvent[] events, HistoryBoundary boundary, CopilotCut operation)
{
	import std.algorithm : startsWith;
	enforce(boundary.kind == HistoryBoundaryKind.agent_turn && boundary.anchor.startsWith("through:"),
		"Invalid Copilot history boundary: " ~ boundary.anchor);
	Nullable!size_t rootUser;
	foreach (index, event; events)
	{
		if (event.type != "user.message" && event.type != "assistant.turn_end")
			continue;
		if (!isCopilotRootEvent(event))
			continue;
		if (event.type == "user.message"
			&& !isImportedCorrection(jsonParse!CpUserMsgData(event.data.toJson())))
			rootUser = index;
		if (event.type != "assistant.turn_end" || event.id != boundary.anchor["through:".length .. $])
			continue;
		if (operation == CopilotCut.forkPrefix)
			return index + 1 == events.length ? null : events[index + 1].id;
		enforce(!rootUser.isNull, "Copilot response has no originating user event: " ~ boundary.anchor);
		return events[rootUser.get + 1].id;
	}
	throw new Exception("Copilot history boundary not found: " ~ boundary.anchor);
}

private Promise!string forkHistoryOn(SdkProcess server, string sessionId, HistoryBoundary boundary,
	bool delegate() subagentBusy = null)
{
	struct ForkRequest
	{
		string sessionId;
		@JSONOptional string toEventId;
	}
	@JSONPartial static struct ForkResult { string sessionId; }
	return resolveHistoryCut(server, sessionId, boundary, CopilotCut.forkPrefix).then((string cut) {
		if (subagentBusy && subagentBusy())
			throw new CopilotSubagentHistoryRefused;
		return server.sendRequest("sessions.fork", toJson(ForkRequest(sessionId, cut)));
	}).then((JsonRpcResponse response) {
		if (response.isError)
			throw new JsonRpcException(response.error.get);
		auto child = jsonParse!ForkResult(response.result.toJson());
		enforce(child.sessionId.length > 0, "Copilot fork returned no session ID");
		return child.sessionId;
	});
}

class CopilotAgent : DriverServedHistoryAgent
{
	@property HistoryLocatorIndex historyLocatorIndex() { return null; }

	private ModelSpec[string] modelAliasOverrides;
	private string systemKeyword_ = "SYSTEM";
	// Shared SDK process for one-shot requests.
	package SdkProcess sharedSdkServer_;
	package string sharedWorkDir_;

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		import std.process : environment;

		foreach (path; executableMountPaths(resolveExecutablePath(executableName(env), env)))
			paths.requireReadVisible(path,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "copilot",
					"Copilot executable"));
		// Pass through Copilot-required env vars so they survive --clearenv
		void passthrough(string key)
		{
			version (Posix)
			{
				if (key in env)
					return;
				auto val = environment.get(key, "");
				if (val.length > 0)
					env[key] = val;
			}
		}

		passthrough("COPILOT_GITHUB_TOKEN");
		passthrough("GH_TOKEN");
		passthrough("GITHUB_TOKEN");
		passthrough("PATH");
		passthrough("COPILOT_MODEL");
		passthrough("HTTPS_PROXY");
		passthrough("NODE_TLS_REJECT_UNAUTHORIZED");
	}

	@property string lastMcpConfigPath() { return null; }
	@property string gitName() { return "GitHub Copilot"; }
	@property string gitEmail() { return "noreply@github.com"; }
	override @property AgentDriver driver() { return AgentDriver.copilot; }
	override string imageInputRefusal(TaskResourceKind kind) pure
	{
		return kind == TaskResourceKind.copilot_subagent ? unsupportedImageInput : null;
	}
	override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.copilot_subagent)
		{
			const owner = !state.ownerAlive || state.ownerInputClosed ? ActionState.ownerStopped
				: !state.routeAttached ? ActionState.routeDetached : ActionState.available;
			const input = owner != ActionState.available ? owner
				: state.resourceEndPending ? ActionState.endPending
				: state.routeInputOpen && state.resourceAcceptsInput ? ActionState.available : ActionState.routeInputClosed;
			return ActionSupport(manage: ActionState.available, send: input, draft: input,
				interrupt: owner != ActionState.available ? owner
					: state.resourceEndPending ? ActionState.endPending
					: state.resourceRunning ? ActionState.available : ActionState.notRunning,
				stop: owner != ActionState.available ? owner
					: state.resourceEndPending ? ActionState.endPending
					: state.resourceRunning ? ActionState.running
					: state.resourceAcceptsInput ? ActionState.available : ActionState.routeInputClosed);
		}
		assert(kind == TaskResourceKind.whole_session);
		auto caps = wholeSessionCapabilities;
		caps.mcp_status = state.ownerAlive ? ActionState.available : ActionState.ownerStopped;
		caps.mcp_reconnect = state.ownerAlive ? ActionState.available : ActionState.ownerStopped;
		caps.mcp_toggle = state.ownerAlive ? ActionState.available : ActionState.ownerStopped;
		return caps;
	}
	override @property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(AgentDriver.copilot, "COPILOT_HOME", ".copilot", null);
	}
	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return null;
	}

	string executableName(const string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_COPILOT_BIN", "copilot");
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		auto model = config.model;
		auto workDir = launch.workDir.length > 0
			? launch.workDir
			: (config.workDir.length > 0 ? config.workDir : ".");


		// Session ID is client-generated for new sessions; for resume use the resume ID.
		import std.uuid : randomUUID;
		auto sessionId = resumeSessionId.length > 0 ? resumeSessionId : randomUUID().toString();

		auto server = startSdk(launch);
		sharedSdkServer_ = server;
		sharedWorkDir_ = workDir;
		auto session = attachSession(server, tid, sessionId, resumeSessionId, model,
			workDir, config, systemKeyword_);
		if (!resumeSessionId.length)
		{
			session.firstPromptJournalPath_ = buildPath(launch.nativeHistoryProfile.root,
				"session-state", sessionId, "events.jsonl");
			session.readFirstPromptAfterExit_ = () => readHistoryAfterExit(launch, sessionId);
		}
		return session;
	}

	private SdkProcess startSdk(ProcessLaunch launch, ProcessPurpose purpose = ProcessPurpose.agent,
		SdkHost host = SdkHost.session)
	{
		auto copilotBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);
		string[] copilotArgs = [copilotBin, "--headless", "--no-auto-update", "--stdio"];

		return new SdkProcess(SpawnInvocation.forTask(launch, copilotArgs,
			TaskSpawnOptions(memoryScopeSlice: launch.sandbox.agentScope.isNull ? null : launch.sandbox.agentScope.get.host.slice)),
			"copilot", purpose: purpose, host: host);
	}

	/// Run one operation on a stateless host and settle only after it is reaped.
	private Promise!T withColdSdk(T)(ProcessLaunch launch, ProcessPurpose purpose,
		Promise!T delegate(SdkProcess) run)
	{
		SdkProcess server;
		try
			server = startSdk(launch, purpose, SdkHost.stateless);
		catch (Exception error)
			return reject!T(error);

		auto exited = new Promise!void;
		server.onProcessExit = (int) { exited.fulfill(); };
		auto use = new Promise!T;
		server.onReady({
			try
				run(server).then((T value) { use.fulfill(value); },
					(Exception error) { use.reject(error); }).ignoreResult();
			catch (Exception error)
				use.reject(error);
		}, (Exception error) { use.reject(error); });
		use.then((T) { server.shutdown(); }, (Exception) { server.shutdown(); }).ignoreResult();
		return exited.then(() => use);
	}

	private Promise!(SdkEvent[]) readHistoryAfterExit(ProcessLaunch launch, string sessionId)
	{
		return withColdSdk(launch, ProcessPurpose.copilotPersistenceReader,
			(SdkProcess sdk) => readPersistedEvents(sdk, sessionId));
	}

	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession || target.kind == TaskResourceKind.copilot_subagent);
		try
		{
			auto current = currentOwner();
			auto owner = cast(CopilotSession) current;
			enforce(current is null || owner !is null,
				"Copilot history requires a Copilot owner");
			Promise!(SdkEvent[]) read(SdkProcess server)
			{
				return readPersistedEvents(server, sessionId);
			}

			Promise!(SdkEvent[]) snapshot;
			if (owner !is null && !owner.inputClosed)
			{
				snapshot = new Promise!(SdkEvent[]);
				owner.server.onReady({
					read(owner.server).then(
						(SdkEvent[] events) { snapshot.fulfill(events); },
						(Exception error) { snapshot.reject(error); }).ignoreResult();
				}, (Exception error) { snapshot.reject(error); });
			}
			else
			{
				auto capturedProfile = profile;
				snapshot = obtainLaunch().then((historyLaunch) {
					auto launch = historyLaunch.processLaunch;
					enforce(launch.nativeHistoryProfile.sameHistory(capturedProfile),
						"Copilot history launch must use the captured source profile");
					return withColdSdk(launch, ProcessPurpose.agent, &read);
				});
			}
			return snapshot.then((SdkEvent[] events) {
				auto history = translatePersistedHistory(events, liveTurnIds(), target);
				// The SDK can emit a launch before its journal reaches that event.
				if (history.missingResource && owner !is null && owner.knowsSubagent(target.id))
					history.missingResource = false;
				return history;
			});
		}
		catch (Exception error)
			return reject!DriverHistory(error);
	}

	package(cydo) DriverHistory translatePersistedHistory(SdkEvent[] events,
		const(bool[string]) liveTurnIds, HistoryTarget target = HistoryTarget.init)
	{
		if (!target.isSession)
			return translateSubagentHistory(events, liveTurnIds, target.id);
		auto scopes = new CopilotAgentScopes;
		auto core = CopilotHistoryCore(scopes);
		core.systemKeyword = systemKeyword_;
		DriverHistory result;
		bool liveTurn;
		foreach (event; events)
		{
			assert(!event.ephemeral, "Copilot served an ephemeral history event");
			if (event.type == "user.message" && isCopilotRootEvent(event)
				&& !isImportedCorrection(jsonParse!CpUserMsgData(event.data.toJson())))
			{
				liveTurn = (event.id in liveTurnIds) !is null;
				if (!liveTurn)
					result.nativeTurnIds ~= event.id;
			}
			else if (event.type == "system.notification" && event.id in liveTurnIds
				&& isCopilotRootEvent(event))
			{
				result.events ~= core.finish();
				stampTurnBoundary(result.events);
				liveTurn = true;
			}
			if (liveTurn)
			{
				scopes.observe(event);
				continue;
			}
			auto rows = core.feed(event, true);
			// A correction or notice can be live even when its surrounding
			// run came from the snapshot. Filter just that native event's rows.
			if (event.id in liveTurnIds)
				continue;
			foreach (row; rows)
			{
				result.events ~= row;
				stampTurnBoundary(result.events);
			}
		}
		result.events ~= core.finish();
		stampTurnBoundary(result.events);
		result.resources = scopes.resources();
		return result;
	}

	private DriverHistory translateSubagentHistory(SdkEvent[] events,
		const(bool[string]) liveTurnIds, string agentId)
	{
		assert(agentId.length);
		auto scopes = new CopilotAgentScopes;
		auto core = CopilotHistoryCore(scopes, agentId);
		DriverHistory result;
		foreach (event; events)
		{
			const previous = core.runOpeningId;
			auto rows = core.feed(event, true);
			const opening = core.runOpeningId;
			if (opening.length && opening != previous)
			{
				if (opening !in liveTurnIds)
					result.nativeTurnIds ~= opening;
				// Only the new prompt row belongs to the opening run.
				if (previous.length && previous !in liveTurnIds)
					result.events ~= rows[0 .. $ - 1];
				if (opening !in liveTurnIds && event.type == "user.message")
					result.events ~= rows[$ - 1];
			}
			else if (previous !in liveTurnIds)
				result.events ~= rows;
		}
		if (core.runOpeningId !in liveTurnIds)
			result.events ~= core.finish();
		result.resources = scopes.resources();
		result.missingResource = scopes.invocation(agentId) is null;
		return result;
	}

	package(cydo) CopilotSession openHistoryOwner(int tid, string sessionId,
		ProcessLaunch launch, SessionConfig config)
	{
		config.mcpSocketPath = null;
		return attachSession(startSdk(launch), tid, sessionId, sessionId, config.model,
			launch.workDir, config, systemKeyword_);
	}

	package(cydo) Promise!string coldForkHistory(string sessionId, HistoryBoundary boundary,
		ProcessLaunch launch)
	{
		return withColdSdk!string(launch, ProcessPurpose.agent,
			(SdkProcess server) => forkHistoryOn(server, sessionId, boundary));
	}

	string extractResultText(string line)
	{
		@JSONPartial static struct ResultProbe { string type; string result; }
		auto probe = translatedEventAs!ResultProbe(line);
		return probe.type == "turn/result" ? probe.result : "";
	}

	string extractAssistantText(string line)
	{
		import std.algorithm : startsWith;
		@JSONPartial static struct TextProbe { string type; string item_type; string item_id; string text; }
		auto probe = translatedEventAs!TextProbe(line);
		if (probe.type == "item/completed" && probe.item_id.startsWith(copilotTextItemPrefix))
			return probe.text;
		return probe.type == "item/started" && probe.item_type == "text" ? probe.text : "";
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
				if (base.agentId.length)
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
						CpUserMsgData message;
						try
						{
							auto event = jsonParse!SdkEvent(lineStr);
							if (!isCopilotRootEvent(event))
								break;
							message = jsonParse!CpUserMsgData(event.data.toJson());
						}
						catch (Exception) {}
						if (meta.title.length == 0 && message.content.length > 0)
						{
							meta.title = truncateTitle(message.content, 80);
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

	@("Copilot discovery takes the title from the owner prompt")
	unittest
	{
		import std.file : write;
		auto scratch = TestDir("cp");
		DiscoveredSession session;
		session.exactHistoryPath = buildPath(scratch.path, "events.jsonl");
		write(session.exactHistoryPath,
			`{"type":"session.start","id":"child-start","agentId":"subagent","data":{"context":{"cwd":"/child"}}}` ~ "\n"
			~ `{"type":"session.start","id":"owner-start","data":{"context":{"cwd":"/owner"}}}` ~ "\n"
			~ `{"type":"user.message","id":"child","agentId":"subagent","data":{"content":"Child prompt"}}` ~ "\n"
			~ `{"type":"user.message","id":"owner","data":{"content":"Owner prompt"}}` ~ "\n");
		auto meta = (new CopilotAgent).readSessionMeta(session);
		assert(meta.title == "Owner prompt" && meta.projectPath == "/owner" && meta.hasMessages);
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

	@("Late Copilot root and nested completions target their original tools")
	unittest
	{
		auto replay = (new CopilotAgent).createHistoryReplay();
		replay.translateHistoryLine(toJson(historyTestEvent("user.message", "u", `{"content":"prompt"}`)), 1);
		replay.translateHistoryLine(toJson(historyTestEvent("assistant.turn_start", "begin")), 2);
		auto rootStart = historyTestEvent("tool.execution_start", "root-start", `{"toolCallId":"root"}`);
		auto nestedStart = historyTestAgentEvent("agent", "tool.execution_start", "nested-start",
			`{"toolCallId":"nested"}`);
		auto agentStart = historyTestAgentEvent("agent", "subagent.started", "agent-start",
			`{"toolCallId":"root"}`);
		replay.translateHistoryLine(toJson(rootStart), 3);
		replay.translateHistoryLine(toJson(agentStart), 4);
		auto nested = replay.translateHistoryLine(toJson(nestedStart), 5);
		assert(jsonParse!ItemStartedEvent(nested[0].translated).item_id == "nested");
		auto end = replay.translateHistoryLine(toJson(historyTestEvent("assistant.turn_end", "end")), 6);
		assert(end.length == 2);
		assert(jsonParse!TurnStopEvent(end[0].translated).parent_tool_use_id == "root");
		assert(jsonParse!TurnStopEvent(end[1].translated).uuid == "end");
		auto start = replay.translateHistoryLine(toJson(historyTestEvent("tool.execution_start", "next-start",
			`{"toolCallId":"next"}`)), 7);
		assert(start.length == 1 && jsonParse!ItemStartedEvent(start[0].translated).item_id == "next");
		// Both completions arrive after the turn boundary, with the nested
		// invocation still open when its tool completes.
		foreach (call; ["nested", "root"])
		{
			auto completion = historyTestAgentEvent(call == "nested" ? "agent" : null,
				"tool.execution_complete", call ~ "-late",
				`{"toolCallId":` ~ toJson(call) ~ `,"result":"actual output"}`);
			auto late = replay.translateHistoryLine(toJson(completion), 8);
			assert(late.length == 2);
			assert(jsonParse!ItemCompletedEvent(late[0].translated).item_id == call);
			auto result = jsonParse!ItemResultEvent(late[1].translated);
			assert(result.item_id == call && result.content.json == `"actual output"` && !result.is_error);
		}
		auto finish = replay.finishHistoryReplay();
		assert(finish.length == 4);
		auto completion = jsonParse!ItemCompletedEvent(finish[0].translated);
		assert(completion.type == "item/completed" && completion.item_id == "next" && completion.is_error);
		auto result = jsonParse!ItemResultEvent(finish[1].translated);
		assert(result.type == "item/result" && result.item_id == "next" && result.is_error && result.content.json == `""`);
		assert(translatedEventHead(finish[2].translated).type == "turn/stop");
		assert(translatedEventHead(finish[3].translated).type == "turn/result");
	}

	// ---- History / fork ----

	string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		return null;
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes, target.isSession ? null : target.id);
		core.systemKeyword = systemKeyword_;
		CopilotPersistedRows rows;
		return HistoryReplay((line, lineNum) {
			SdkEvent event;
			try event = jsonParse!SdkEvent(line);
			catch (Exception) return null;
			return event.type.length && rows.accept(event.id, line) ? core.feed(event, true) : null;
		}, () => core.finish());
	}

	bool isTurnResult(string translated)
	{
		return translatedEventHead(translated).type == "turn/result";
	}

	bool isHistoryPrompt(string rawLine)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	Nullable!AbsTime workRecordTime(string rawLine)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	string rewriteSessionId(string line, string oldId, string newId)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText, JSONFragment structuredContent)
	{
		assert(false, "Copilot corrects aborted tool calls in conversation");
	}

	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	bool forkIdMatchesLine(string line, int lineNum, string forkId)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	@property bool supportsJsonlMessageEditing() const { return false; }

	bool historyRecordIdMatchesLine(string line, int lineNum, string forkId)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	bool isForkableLine(string line)
	{
		assert(false, "Copilot history is served by the SDK");
	}

	@property bool needsBash() { return true; }
	@property bool supportsLiveModelChange() { return false; }
	@property bool supportsSteering() { return false; }

	@property const(string)[] effortLevels() { return null; }

	@property bool supportsDeveloperPrompt() { return true; }

	Promise!RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch)
	{
		assert(launch !is null);
		return resolve(RewindResult(false, "File revert is not supported for Copilot sessions"));
	}

	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		import std.file : copy, exists, mkdirRecurse, rmdirRecurse;
		import std.uuid : randomUUID;

		auto pendingLaunch = launch.hold();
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
				srv = new SdkProcess(SpawnInvocation.forTask(launch, copilotArgs, TaskSpawnOptions(reportBwrapChild: false)),
					"copilot", &removeConfigDir);
			}
			catch (Exception e)
			{
				pendingLaunch.release();
				removeConfigDir();
				return session.handleStartupFailure(e);
			}

			pendingLaunch.release();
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
			sharedSdkServer_.onReady(&startOwnProcess, (Exception error) {
				pendingLaunch.release();
				session.handleStartupFailure(error);
			});
		}
		else
		{
			startOwnProcess();
		}

		return p;
	}
}

@("Copilot replays a framed correction as meta and a bare legacy prompt as ordinary")
unittest
{
	auto agent = new CopilotAgent;
	agent.setSystemKeyword("CYDO");
	auto replay = agent.createHistoryReplay();
	auto correction = replay.translateHistoryLine(
		`{"type":"user.message","id":"imported","data":{"content":"[CYDO: Aborted tool call correction]\n\nThe Bash call was interrupted.\n\n[/CYDO]"}}`, 1);
	assert(correction.length == 1);
	auto meta = jsonParse!ItemStartedEvent(correction[0].translated);
	assert(meta.type == "item/started" && meta.item_type == "user_message" && meta.is_meta);
	assert(meta.uuid == "imported" && meta.content == [ContentBlock("text", "[CYDO: Aborted tool call correction]\n\nThe Bash call was interrupted.\n\n[/CYDO]")]);

	auto legacy = replay.translateHistoryLine(
		`{"type":"user.message","id":"legacy","data":{"content":"continue"}}`, 2);
	assert(legacy.length == 1);
	auto prompt = jsonParse!ItemStartedEvent(legacy[0].translated);
	assert(prompt.type == "item/started" && prompt.item_type == "user_message" && !prompt.is_meta);
	assert(prompt.uuid == "legacy" && prompt.content == [ContentBlock("text", "continue")]);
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
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		agent.configureSandbox(paths, env, driverEnv);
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
	EnvironmentEntry[] driverEnv;
	agent.configureSandbox(defaultPaths, defaultEnv, driverEnv);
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
	agent.configureSandbox(ancestorPaths, ancestorEnv, driverEnv);
	assert(ancestorPaths.exact(executableParent).get.effectiveMode == PathMode.rw);
	assert(ancestorPaths.exact(executableDir).isNull);
}

private enum copilotReservedMcpServer = "cydo";

@JSONPartial private struct CopilotMcpRow
{
	string name;
	string status;
	@JSONOptional string error;

	McpServerStatus normalize() const
	{
		McpServerState state;
		switch (status)
		{
			case "connected": state = McpServerState.connected; break;
			case "pending": state = McpServerState.pending; break;
			case "failed": state = McpServerState.failed; break;
			case "needs-auth": state = McpServerState.needs_auth; break;
			case "disabled": state = McpServerState.disabled; break;
			case "stopped": state = McpServerState.stopped; break;
			default: state = McpServerState.unknown; break;
		}
		return McpServerStatus(name, state, status, error, name == copilotReservedMcpServer);
	}
}

@JSONPartial private struct CopilotMcpServerFailure { string message; }
@JSONPartial private struct CopilotMcpHost
{
	bool mcp3pEnabled;
	string[] filteredServers;
	string[] disabledServers;
	CopilotMcpServerFailure[string] failedServers;
}
@JSONPartial private struct CopilotMcpList { CopilotMcpHost host; CopilotMcpRow[] servers; }

private struct CopilotMcpActionParams
{
	string sessionId;
	string serverName;
}

private CopilotSession attachSession(SdkProcess server, int tid,
	string sessionId, string resumeSessionId, string model, string workDir,
	SessionConfig config, string systemKeyword = "SYSTEM")
{
	auto session = new CopilotSession(server, sessionId, model, workDir,
		config.agentName, systemKeyword);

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

	auto mcpServers = buildCopilotMcpServers(tid, config);
	Promise!void finishMcpSetup(bool resumed)
	{
		if (session.inputClosed)
			return resolve();
		if (mcpServers.json.length == 0)
		{
			session.onSessionStarted(model, workDir, resumed);
			return resolve();
		}
		return server.sendRequest("session.mcp.list", toJson(SessionIdParams(sessionId)))
			.then((JsonRpcResponse response) {
				if (response.isError)
					throw new Exception("session.mcp.list error: " ~ response.error.get.message);
				auto list = response.result.deserializeTo!CopilotMcpList();
				enum diagnostic = "Copilot did not load CyDo's MCP server: ";
				enum reserved = copilotReservedMcpServer;
				if (list.host.filteredServers.canFind(reserved))
					throw new Exception(diagnostic ~ (list.host.mcp3pEnabled
						? "filtered by your organization's Copilot MCP registry policy"
						: "third-party MCP servers are disabled by your organization's Copilot policy"));
				if (auto failure = reserved in list.host.failedServers)
					throw new Exception(diagnostic ~ failure.message);
				if (list.host.disabledServers.canFind(reserved))
					throw new Exception(diagnostic ~ "disabled");
				auto cydo = list.servers.find!(entry => entry.name == reserved);
				enforce(cydo.length != 0, diagnostic ~ "missing from session.mcp.list");
				string status = cydo[0].status;
				switch (cydo[0].normalize().state)
				{
					case McpServerState.pending:
					case McpServerState.connected:
						break;
					case McpServerState.unknown:
						throw new Exception(diagnostic ~ (status == "not_configured" ? status : "unknown status " ~ status));
					default:
						throw new Exception(diagnostic ~ status);
				}
				if (!session.inputClosed)
					session.onSessionStarted(model, workDir, resumed);
			});
	}

	Promise!void loadModelCatalog(JsonRpcResponse response, bool resumed)
	{
		@JSONPartial static struct ModelState { string modelId; }
		@JSONPartial static struct SessionResult { ModelState modelState; }
		@JSONPartial static struct Supports { Nullable!bool vision; }
		@JSONPartial static struct Capabilities { Supports supports; }
		@JSONPartial static struct Model { string id; Capabilities capabilities; }
		@JSONPartial static struct Catalog { Model[] models; }
		if (session.inputClosed)
			return resolve();
		auto modelId = response.result.deserializeTo!SessionResult().modelState.modelId;
		return server.sendRequest("models.list", "{}").then((JsonRpcResponse catalog) {
			if (catalog.isError)
				throw new Exception("models.list error: " ~ catalog.error.get.message);
			bool[string] visionModels;
			foreach (entry; catalog.result.deserializeTo!Catalog().models)
				if (entry.capabilities.supports.vision.get(false))
					visionModels[entry.id] = true;
			session.currentModel_ = modelId;
			session.visionModels_ = Nullable!(bool[string])(visionModels);
			if (session.inputClosed)
				return resolve();
			session.notifyPublishedStateChanged();
			return (resumed ? session.seedResumedProjection() : resolve())
				.then(() => finishMcpSetup(resumed));
		});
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
					buildSessionResumeParams(sessionId, model, config, mcpServers))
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
					return loadModelCatalog(resp, true);
				});
			}
			return server.sendRequest("session.create",
				buildSessionCreateParams(sessionId, model, workDir, config, null, mcpServers))
			.then((JsonRpcResponse resp) {
				if (resp.isError)
					throw new Exception("session.create error: " ~ resp.error.get.message);
				return loadModelCatalog(resp, false);
			});
		}).except(&failSetup).ignoreResult();
	}, &failSetup);

	return session;
}

package(cydo) final class CopilotSubagentHistoryRefused : Exception
{
	enum reason = "Copilot history cannot be changed while a subagent may be running";

	this() { super(reason); }
}

package(cydo) enum copilotHistoryCompactionRefusal = "Copilot history cannot be changed during compaction";

// ---------------------------------------------------------------------------
// CopilotSession — one Copilot session, implementing AgentSession + SdkSessionHandler.
// ---------------------------------------------------------------------------

class CopilotSession : NativeHistoryMutationSession, McpStatusSession, SdkSessionHandler, AbortedToolCallCorrection,
	ToolAdmissionSession
{
	private ToolAdmission toolAdmission_;
	@property void onToolAdmission(ToolAdmission callback) { toolAdmission_ = callback; }
	Promise!void admitTool(ToolAdmissionRequest request)
	{
		return toolAdmission_ is null ? resolve() : toolAdmission_(request);
	}
	Promise!ModelSpec setModel(ModelChange change) { assert(false, "Live model changes are unsupported"); }

	package(cydo) void delegate(string) onLiveHistoryEvent;
	private void delegate() nativeIdleChanged;
	private void delegate() nativeScopeChanged;
	private final class ManualCompaction
	{
		Promise!void acceptance;
		SessionOutput.Barrier barrier;
		string attemptId;
		bool started;
		bool ended;
		bool cancelled;
		bool abortDeferred;
		Exception failure;
	}

	private ManualCompaction manualCompaction;

	@property bool manualCompactionInProgress() const { return manualCompaction !is null; }

	private bool busy() const { return core.runOpen || manualCompactionInProgress; }

	@property bool nativeHistoryTreeIdle() { return nativeHistoryIdle; }
	@property bool preservesPreUndoHistory() { return false; }

	@property bool nativeHistoryIdle()
	{
		return nativeHistoryReady && !subagentHistoryBusy;
	}

	@property bool subagentHistoryBusy() const { return subagentRuns.mayBeRunning; }

	private bool nativeHistoryReady()
	{
		return nativeHistoryBoundaryIdle && !manualCompactionInProgress;
	}

	@property bool nativeHistoryBoundaryIdle()
	{
		return sessionReady_ && !inputClosed && nativeUndoScopeBound && !core.runOpen;
	}

	@property void onNativeHistoryIdleChanged(void delegate() callback) { nativeIdleChanged = callback; }
	@property void onNativeUndoScopeChanged(void delegate() callback) { nativeScopeChanged = callback; }

	private size_t nativeStateDepth;
	private bool scopeContentChanged;

	private void apply(scope void delegate() change)
	{
		auto beforeBound = nativeUndoScopeBound;
		auto beforeIdle = nativeHistoryIdle;
		++nativeStateDepth;
		scope (exit)
		{
			if (--nativeStateDepth == 0)
			{
				reconcile(beforeBound, beforeIdle);
				notifyInputState();
			}
		}
		change();
	}

	private bool mayDispatch()
	{
		return ledger.mayDispatch(alive_, sessionReady_, inputClosed, busy);
	}

	private void reconcile(bool beforeBound, bool beforeIdle)
	{
		notifyNativeState(beforeBound, beforeIdle);
		if (ledger.mayImport(alive_, sessionReady_, inputClosed, busy))
			apply(() { deliverCorrection(ledger.dispatchCorrection()); });
		else if (mayDispatch())
			output_.whenIdle(&drainReady);
	}

	version (unittest) package(cydo) bool hasDispatchedSubmission()
	{
		return ledger.hasDispatched;
	}

	private bool publishedHistoryBoundaryIdle;
	package(cydo) void delegate() onHistoryAdmissionChanged;

	private void publishHistoryBoundaryIdle()
	{
		const ready = nativeHistoryBoundaryIdle;
		if (ready != publishedHistoryBoundaryIdle)
		{
			publishedHistoryBoundaryIdle = ready;
			notifyHistoryAdmissionChanged();
		}
	}

	private void notifyHistoryAdmissionChanged()
	{
		if (onHistoryAdmissionChanged)
			onHistoryAdmissionChanged();
	}

	private void notifyNativeState(bool beforeBound, bool beforeIdle)
	{
		publishHistoryBoundaryIdle();
		const contentPublished = scopeContentChanged && !output_.hasHeldOutput;
		const notifyScope = contentPublished || beforeBound != nativeUndoScopeBound;
		const notifyIdle = beforeIdle != nativeHistoryIdle;
		if (contentPublished)
			scopeContentChanged = false;
		if (notifyScope && nativeScopeChanged)
			output_.afterHeld(nativeScopeChanged);
		if (notifyIdle && nativeIdleChanged)
			output_.afterHeld(nativeIdleChanged);
	}

	package(cydo) bool nativeUndoScopeBound() const
	{
		// Manual compaction holds output for acceptance and adds no Undo anchors.
		return undoScopeBound(output_.hasHeldOutput);
	}

	private bool undoScopeBound(bool heldOutput) const
	{
		return ledger.settled && (!heldOutput || manualCompactionInProgress);
	}

	package(cydo) Promise!string forkHistory(string sourceId, HistoryBoundary boundary)
	{
		if (manualCompactionInProgress)
			return reject!string(new Exception(copilotHistoryCompactionRefusal));
		if (subagentHistoryBusy)
			return reject!string(cast(Exception) new CopilotSubagentHistoryRefused);
		assert(sourceId == sessionId);
		return forkHistoryOn(server, sessionId, boundary, () => subagentHistoryBusy);
	}

	package(cydo) Promise!void truncateHistory(HistoryBoundary boundary, void delegate() dispatched = null)
	{
		if (manualCompactionInProgress)
			return reject!void(new Exception(copilotHistoryCompactionRefusal));
		if (subagentHistoryBusy)
			return reject!void(cast(Exception) new CopilotSubagentHistoryRefused);
		struct TruncateRequest
		{
			string sessionId;
			string eventId;
		}
		Promise!void truncate(string cut, bool[string] retained = null)
		{
			if (subagentHistoryBusy)
				throw new CopilotSubagentHistoryRefused;
			if (dispatched)
				dispatched();
			return server.sendRequest("session.history.truncate",
				toJson(TruncateRequest(sessionId, cut))).then((JsonRpcResponse response) {
				if (response.isError)
					throw new JsonRpcException(response.error.get);
				foreach (id; scopes.pruneInvocations(retained))
				{
					subagents[id].close();
					subagents.remove(id);
				}
			});
		}
		if (!subagents.length)
			return resolveHistoryCut(server, sessionId, boundary, CopilotCut.undoResponse)
				.then((string cut) => truncate(cut));

		return readPersistedEvents(server, sessionId).then((SdkEvent[] events) {
			const cut = boundary.kind == HistoryBoundaryKind.user || !boundary.anchor.length
				? boundary.anchor : historyCutFromEvents(events, boundary, CopilotCut.undoResponse);
			if (!cut.length)
				return truncate(cut);
			bool[string] retained;
			foreach (event; events)
			{
				if (event.id == cut)
					return truncate(cut, retained);
				if (event.type == "subagent.started" && event.agentId.length)
					retained[event.agentId] = true;
			}
			throw new Exception("Copilot history cut not found: " ~ cut);
		});
	}

	package(cydo) @property bool historyOwnerAcceptsClose() const { return !server.dead; }

	package(cydo) void onHistoryOwnerClosing(void delegate() callback)
	{
		server.onRetiring = callback;
	}

	package(cydo) void onHistoryOwnerExit(void delegate(int) callback)
	{
		server.onProcessExit = callback;
	}

	package(cydo) void closeHistoryOwner(EndMode mode)
	{
		if (mode == EndMode.terminate)
			server.terminate();
		else if (historyOwnerAcceptsClose)
			server.shutdown();
	}

	package(cydo) Promise!void whenHistoryReady()
	{
		if (!alive_)
			return reject!void(historyStartupError());
		if (sessionReady_)
			return resolve();
		if (historyReady_ is null)
			historyReady_ = new Promise!void;
		return historyReady_;
	}

	private void delegate() mcpStatusChanged_;
	@property void onMcpStatusChanged(void delegate() callback) { mcpStatusChanged_ = callback; }
	@property string reservedMcpServerName() { return copilotReservedMcpServer; }
	@property string mcpTogglePersistence() { return null; }

	Promise!McpStatusReply mcpStatus()
	{
		return whenHistoryReady().then(() =>
			server.sendRequest("session.mcp.list", toJson(SessionIdParams(sessionId))))
			.then((JsonRpcResponse response) {
				if (response.isError)
					throw new Exception(response.error.get.message);
				@JSONPartial static struct ListResponse { OwnedJSONFragment result; }
				auto source = jsonParse!ListResponse(response.source).result;
				auto list = jsonParse!CopilotMcpList(source.json);
				McpServerStatus[] rows;
				foreach (ref row; list.servers)
					rows ~= row.normalize();
				return McpStatusReply(rows, source);
			});
	}

	Promise!void mcpReconnect(string name)
	{
		return mcpAction("session.mcp.restartServer", name);
	}

	Promise!void mcpToggle(string name, bool enabled)
	{
		return mcpAction(enabled ? "session.mcp.enable" : "session.mcp.disable", name);
	}

	private Promise!void mcpAction(string method, string name)
	{
		assert(name != reservedMcpServerName);
		return whenHistoryReady().then(() =>
			server.sendRequest(method, toJson(CopilotMcpActionParams(sessionId, name))))
			.then((JsonRpcResponse response) {
				if (response.isError)
					throw new Exception(response.error.get.message);
			});
	}

	private Exception historyStartupError()
	{
		return startupError_ is null
			? new Exception("Copilot session exited during startup") : startupError_;
	}

	private Promise!void historyReady_;
	private Exception startupError_;

	private SdkProcess server;
	private string sessionId;
	private string model;
	private string workDir;
	private Observed!bool alive_;
	private string startupFailure_;
	private bool replayMode; // true during session.resume replay
	private string resumeMarker_;
	private bool closing_;
	private ulong contextUsageEpoch_;

	private CopilotAgentScopes scopes;
	private CopilotSubagentRuns subagentRuns;
	private CopilotSubagentProjection[string] subagents;
	private CopilotHistoryCore core;
	private CopilotSendLedger ledger;

	version (unittest) package(cydo) size_t pendingSubmissionCountForTest()
	{
		return ledger.queuedCount + ledger.awaitingEchoCount;
	}

	private bool sessionReady_; // true after session.create/resume response
	private bool pauseReady_;
	private string agentName_;
	private void delegate(string sessionId) nativeSessionStartedHandler_;
	private void delegate(string sessionId) nativeSessionPersistedHandler_;
	private bool nativeSessionPersisted_;
	private string firstPromptMessageId_;
	private string firstPromptJournalPath_;
	private void delegate() cancelFirstPromptWatch_;
	private Promise!void firstPromptRead_;
	private bool firstPromptWakePending_;
	private Promise!(SdkEvent[]) delegate() readFirstPromptAfterExit_;
	private bool orderlyStop_;
	private bool killed_;
	private bool nativeSessionStartedNotified_;

	private Vec!SdkEvent pendingSdkEvents;
	private bool[string] matchedUserEchoIds;
	private string systemKeyword_;


	// Callbacks
	private SessionOutput output_;
	package void delegate(string line) stderrHandler_;
	private void delegate(int status) exitHandler_;
	private Nullable!ExecFailure execFailure_;
	private Nullable!MemoryKill memoryKill_;
	private void delegate() toolCallsAbandonedHandler_;

	this(SdkProcess server, string sessionId, string model, string workDir,
		string agentName = null, string systemKeyword = "SYSTEM")
	{
		this.server = server;
		this.sessionId = sessionId;
		this.model = model;
		this.workDir = workDir;
		this.alive_ = true;
		alive_.bind(&notifyPublishedStateChanged);
		this.output_ = new SessionOutput;
		output_.onQueueSettled = &notifyInputState;
		this.agentName_ = agentName;
		this.systemKeyword_ = systemKeyword;
		scopes = new CopilotAgentScopes;
		subagentRuns = new CopilotSubagentRuns(sessionId, (string method, string params) => server.sendRequest(method, params));
		subagentRuns.onHistoryBusyChanged = () {
			notifyHistoryAdmissionChanged();
			if (nativeIdleChanged)
				output_.afterHeld(nativeIdleChanged);
		};
		core = CopilotHistoryCore(scopes);
		core.systemKeyword = systemKeyword;
		core.model = model;
		output_.onHoldChanged = () {
			if (nativeStateDepth == 0)
			{
				const beforeBound = undoScopeBound(!output_.hasHeldOutput);
				notifyNativeState(beforeBound, sessionReady_ && !inputClosed && beforeBound && !busy && !subagentHistoryBusy);
			}
		};
	}

	/// Called to suppress events during session.resume history replay.
	package void startReplay()
	{
		replayMode = true;
	}

	/// Called when session.create or session.resume response arrives.
	package(cydo) void onSessionStarted(string m, string wd, bool resumed = false)
	{
		this.model = m;
		this.workDir = wd;
		replayMode = false; // Done with replay (or was never in it)
		apply(() {
			sessionReady_ = true;
			core.model = m;

			// Emit synthetic session/init.
			notifyNativeSessionStarted();
			if (resumed)
				notifyNativeSessionPersisted(true);
			if (historyReady_ !is null)
				historyReady_.fulfill();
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
			if (resumed)
				output_.afterHeld(&enablePause);
		});
	}

	private void applyReceipt(Submission submission, ReceiptEffect effect, Exception error = null)
	{
		final switch (effect)
		{
			case ReceiptEffect.none:
				break;
			case ReceiptEffect.accept:
				submission.promise.fulfill(AgentSubmissionReceipt.appServerAccepted);
				output_.commit(submission.echoBarrier);
				break;
			case ReceiptEffect.reject:
				assert(error);
				submission.promise.reject(error);
				break;

		}
	}

	private void drainReady()
	{
		if (mayDispatch())
			apply(() { submitMessage(ledger.dispatchHead()); });
	}

	private void submitMessage(Submission submission)
	{
		void failed(Exception error)
		{
			apply(() {
				applyReceipt(submission, ledger.replyFailed(submission), error);
				drainSdkEvents();
			});
		}
		if (submission.attachments.length)
		{
			const capability = imageInputCapability;
			if (capability.kind == ImageInputCapability.Kind.refused)
				return failed(new ImageInputRefused(capability));
		}
		auto params = SessionSendParams(sessionId, submission.text, submission.attachments);
		try
		{
			server.sendRequest("session.send", toJson(params))
				.then((JsonRpcResponse response) {
					if (!alive_)
						return;
					if (response.isError)
					{
						failed(new Exception(response.error.get.message));
						return;
					}
					@JSONPartial static struct SendResult { string messageId; }
					auto messageId = jsonParse!SendResult(response.result.toJson()).messageId;
					apply(() {
						if (!nativeSessionPersisted_ && !firstPromptMessageId_.length)
						{
							firstPromptMessageId_ = messageId;
							startFirstPromptWatch();
						}
						ledger.reply(submission, messageId);
						drainSdkEvents();
					});
				}, (Exception error) {
					// Transport retirement settles written submissions at confirmed exit.
					if (!server.dead && alive_)
						failed(error);
				}).ignoreResult();
		}
		catch (Exception error)
		{
			failed(error);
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

		string text = "";
		CopilotAttachment[] attachments;
		foreach (ref b; content)
		{
			if (b.type == "text")
				text ~= b.text;
			else if (b.type == "image")
			{
				enforce(b.data.length && b.media_type.length, "Copilot images require data and a media type");
				attachments ~= CopilotAttachment("blob", b.data, b.media_type);
			}
			else throw new Exception("Unsupported content block type for Copilot: " ~ b.type);
		}

		auto submission = new Submission(text, correlationId, isContextBootstrap);
		submission.attachments = attachments;
		apply(() { ledger.enqueue(submission); });
		return submission.promise;
	}

	Promise!void correctAbortedToolCall(string text)
	{
		if (inputClosed)
			return reject!void(new Exception("Copilot session input is closed"));
		enforce(ledger.correction is null, "Copilot session already has a correction to deliver");
		auto correction = new Correction(wrapKnownSystemMessage(
			systemKeyword_, KnownSystemMessageKind.abortedToolCallCorrection, text));
		apply(() { ledger.beginCorrection(correction); });
		return correction.result;
	}

	private void deliverCorrection(Correction correction)
	{
		static struct ImportConversation
		{
			static struct UserMessage
			{
				static struct Data { string content; }
				string type = "user.message";
				Data data;
			}
			string sessionId;
			UserMessage[] events;
		}
		ImportConversation.UserMessage message;
		message.data.content = correction.content;
		server.sendRequest("session.history.importConversation",
			toJson(ImportConversation(sessionId, [message])))
		.then((JsonRpcResponse response) {
			if (response.isError)
				throw new JsonRpcException(response.error.get);
			enforce(response.result.toJson() == "null",
				"Copilot correction returned an unexpected result");
		})
		.then(() { settleCorrection(correction, null); },
			(Exception error) { settleCorrection(correction, error); }).ignoreResult();
	}

	private void settleCorrection(Correction correction, Exception error)
	{
		if (ledger.correction !is correction || (error && server.dead))
			return;
		apply(() {
			// The pinned import RPC returns void and supplies no ID to correlate
			// asynchronous notices. Only its own RPC error can reject delivery.
			if (ledger.correctionReply(correction, error is null))
				publishConfirmedCorrection(correction);
			else if (error && !correction.cancelled)
				correction.result.reject(error);
		});
	}

	private void publishConfirmedCorrection(Correction correction)
	{
		if (onLiveHistoryEvent)
			onLiveHistoryEvent(correction.echoNativeId);
		publish(correction.echoRows);
		correction.result.fulfill();
	}

	void invalidatePendingSubmittedMessages()
	{
		if (!alive_)
			return;
		auto error = new SubmissionHistoryCancelled("Copilot message submission was invalidated");
		apply(() {
			auto cancelled = ledger.invalidate();
			foreach (submission; cancelled.submissions[])
				submission.promise.reject(error);
			if (cancelled.correction)
				cancelled.correction.result.reject(error);
		});
	}

	private string currentModel_;
	private Nullable!(bool[string]) visionModels_;

	@property ImageInputCapability imageInputCapability()
	{
		if (visionModels_.isNull)
			return ImageInputCapability.init;
		if (auto reason = modelImageInputRefusal())
			return ImageInputCapability.refusedForModel(reason, currentModel_);
		return ImageInputCapability.accepts;
	}

	private string modelImageInputRefusal()
	{
		assert(!visionModels_.isNull, "Copilot image acceptance requires the model catalog");
		if (!currentModel_.length)
			return "Copilot has not selected a model for this session yet";
		if (currentModel_ in visionModels_.get)
			return null;
		return "The current Copilot model (" ~ currentModel_ ~ ") does not support image input";
	}

	Promise!void compact(string instructions)
	{
		if (subagentHistoryBusy)
			throw new CopilotSubagentHistoryRefused;
		enforce(nativeHistoryIdle, "Copilot compact requires a live, idle session");
		auto operation = manualCompaction = new ManualCompaction;
		operation.acceptance = new Promise!void;
		operation.barrier = new SessionOutput.Barrier;
		apply(() { output_.hold(operation.barrier); });
		if (nativeIdleChanged)
			nativeIdleChanged();

		static struct CompactParams
		{
			string sessionId;
			@JSONOptional string customInstructions;
			string trigger = "manual";
		}
		server.sendRequest("session.history.compact", toJson(CompactParams(sessionId, instructions.length ? instructions : null)))
			.then((JsonRpcResponse response) {
				if (!alive_)
					return;
				Exception failure;
				if (response.isError)
					failure = new Exception(response.error.get.message);
				else
				{
					@JSONPartial static struct CompactResult { bool success; }
					enforce(jsonParse!CompactResult(response.result.toJson()).success,
						"Copilot returned an unsuccessful compaction result");
				}
				if (operation.started)
					enforce(operation.ended, "Copilot replied before ending manual compaction");
				finishCompaction(failure, operation.cancelled);
			}, (Exception error) {
				// Transport retirement settles the operation at confirmed exit.
				if (!server.dead && alive_)
					finishCompaction(error);
			}).ignoreResult();
		return operation.acceptance;
	}

	private void finishCompaction(Exception failure, bool interrupted = false)
	{
		auto operation = manualCompaction;
		assert(operation !is null);
		if (!operation.started)
		{
			enforce(failure !is null, "Copilot replied to a compaction it did not start");
			if (operation.failure)
				return;
			operation.failure = failure;
			operation.acceptance.reject(failure);
			output_.commit(operation.barrier);
			// FIFO next ticks let commit flush and notify the hold change while
			// this operation still owns the barrier.
			onNextTick(socketManager, () => apply(() { manualCompaction = null; }));
			return;
		}

		apply(() {
			auto result = TurnResultEvent(subtype: "success",
				end_reason: interrupted ? TurnEndReason.interrupted : TurnEndReason.completed);
			if (failure && !interrupted)
				result = TurnResultEvent(subtype: "error", is_error: true, errors: [failure.msg]);
			manualCompaction = null;
			notifyHistoryAdmissionChanged();
			emitEvent(toJson(result));
		});
	}

	private void abortCompaction()
	{
		if (!manualCompaction.started)
		{
			manualCompaction.abortDeferred = true;
			return;
		}
		server.sendRequest("session.history.abortManualCompaction", toJson(SessionIdParams(sessionId)))
			.then((JsonRpcResponse response) {
				if (response.isError)
					warningf("session.history.abortManualCompaction failed: %s", response.error.get.message);
			}, (Exception error) {
				warningf("session.history.abortManualCompaction failed: %s", error.msg);
			}).ignoreResult();
	}

	void interrupt()
	{
		if (inputClosed)
			return;
		if (manualCompactionInProgress)
			abortCompaction();
		else
			abortTurn();
	}

	private void abortTurn()
	{
		if (server.state != SdkProcess.State.ready || server.inputClosed || sessionId.length == 0)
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
		killed_ = true;
		return true;
	}

	void end(EndMode mode)
	{
		server.thawForEnd();
		if (inputClosed && mode != EndMode.terminate)
			return;
		orderlyStop_ = true;
		apply(() {
			closing_ = true;
			auto rejected = ledger.closeQueue();
			foreach (submission; rejected[])
				submission.promise.reject(new Exception(
					"Copilot session closed before accepting message submission"));
		});
		scope (exit)
		{
			if (mode == EndMode.terminate)
				server.terminate();
			else
				server.shutdown();
		}
		if (mode != EndMode.terminate)
			abortTurn();
		beginEnding(EndingCause.requested, "ending Copilot session");
	}

	private SessionEnding ending_;
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }

	void beginEnding(EndingCause cause, string reason)
	{
		scope (exit) notifyInputState();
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
	@property bool backgroundWorkObservable() { return false; }
	@property bool toolCallWaitUnbounded() { return true; }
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
	@property NativeRunHost resourceRunHost() { return subagentRuns; }

	package bool knowsSubagent(string id) const
	{
		return scopes.invocation(id) !is null;
	}

	AgentSession attachResource(ResourceDiscovery identity)
	{
		if (identity.resource.kind != TaskResourceKind.copilot_subagent || inputClosed)
			return null;
		const id = identity.resource.id;
		auto child = id in subagents;
		return child ? (*child).attach(() => inputClosed, text => subagentRuns.sendMessage(id, text)) : null;
	}


	Promise!bool backgroundToolCall(string toolUseId)
	{
		const agent = scopes.agentForToolCall(toolUseId);
		return agent.length ? subagentRuns.promoteToBackground(agent) : null;
	}

	@property void onOutput(void delegate(TranslatedEvent) dg)
	{
		output_.sink = dg is null ? null : (TranslatedEvent row) {
			// A send barrier can read admission while held output is draining.
			publishHistoryBoundaryIdle();
			dg(row);
		};
	}
	@property bool startupSettled() { return sessionReady_; }
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return execFailure_; }
	@property void onNativeSessionPersisted(void delegate(string sessionId) callback)
	{
		nativeSessionPersistedHandler_ = callback;
		if (nativeSessionPersisted_ && callback)
			callback(sessionId);
	}

	private void enablePause()
	{
		pauseReady_ = true;
		if (publishedStateChanged_)
			server.whenLaunchSettled(&notifyPublishedStateChanged);
	}

	private void notifyNativeSessionPersisted(bool resumed = false)
	{
		if (nativeSessionPersisted_)
			return;
		nativeSessionPersisted_ = true;
		firstPromptMessageId_ = null;
		stopFirstPromptWatch();
		if (nativeSessionPersistedHandler_)
			nativeSessionPersistedHandler_(sessionId);
		// Offer Pause only after the native ID is persisted. Resumed sessions
		// already have an ID and become ready after their init is published.
		if (!resumed)
			output_.afterHeld(&enablePause);
	}

	private void startFirstPromptWatch()
	{
		import std.file : exists;

		if (!firstPromptJournalPath_.length)
			return;
		// CLI 1.0.123 flushed the first prompt of a stalled turn after the
		// last SDK event in all five stalled-turn probe runs, and a
		// completed-turn flush can follow idle. Keep watching until the ID
		// is confirmed or the session exits. Only the SDK read is evidence.
		if (cancelFirstPromptWatch_ is null)
			cancelFirstPromptWatch_ = watchCopilotJournal(firstPromptJournalPath_, &confirmFirstPromptPersisted);
		if (exists(firstPromptJournalPath_))
			confirmFirstPromptPersisted();
	}

	private void stopFirstPromptWatch()
	{
		if (auto stop = cancelFirstPromptWatch_)
		{
			cancelFirstPromptWatch_ = null;
			stop();
		}
	}

	private void acceptFirstPromptEvidence(SdkEvent[] events)
	{
		import std.algorithm : any;

		if (firstPromptMessageId_.length
			&& events.any!(event => !event.ephemeral && event.type == "user.message" && isCopilotRootEvent(event)
				&& jsonParse!CpUserMsgData(event.data.toJson()).messageId == firstPromptMessageId_))
			notifyNativeSessionPersisted();
	}

	private void confirmFirstPromptPersisted()
	{
		if (inputClosed || nativeSessionPersistedHandler_ is null || !firstPromptMessageId_.length)
			return;
		if (firstPromptRead_ !is null)
		{
			firstPromptWakePending_ = true;
			return;
		}
		// In the Copilot CLI 1.0.123 completion probe, the first prompt
		// reached disk at turn end, 27.9–51.4 ms after its live echo.
		firstPromptRead_ = readPersistedEvents(server, sessionId).then((SdkEvent[] events) {
			// A read already in flight can prove the session resumable
			// even after Kill is requested, while this session owns the task.
			if (alive_)
				acceptFirstPromptEvidence(events);
		}, (Exception error) {
			tracef("Could not verify the first persisted Copilot prompt: %s", error.msg);
		});
		firstPromptRead_.then(() {
			firstPromptRead_ = null;
			const woke = firstPromptWakePending_;
			firstPromptWakePending_ = false;
			if (woke)
				confirmFirstPromptPersisted();
		}).ignoreResult();
	}

	private Promise!void confirmFirstPromptAtExit()
	{
		auto pending = firstPromptRead_ is null ? resolve() : firstPromptRead_;
		return pending.then(() => readFirstPromptAfterExit_())
			.then(&acceptFirstPromptEvidence);
	}

	@property Nullable!MemoryKill memoryKill() { return memoryKill_; }
	@property void onStderr(void delegate(string line) dg) { stderrHandler_ = dg; }
	@property void onExit(void delegate(int status) dg) { exitHandler_ = dg; }
	@property void onToolCallsAbandoned(void delegate() dg) { toolCallsAbandonedHandler_ = dg; }
	@property bool toolCallsSurviveStdinClose() { return false; }
	private InputStateObserver inputStateObserver_;
	@property InputState inputState() { return inputStateObserver_.published; }

	private InputState sampleInputState()
	{
		if (!sessionReady_)
			return InputState.starting;
		return ledger.mayDispatchNew(alive_, sessionReady_, inputClosed, busy)
			&& !ending_.begun && output_.idle ? InputState.ready : InputState.busy;
	}

	@property InputState publishedInputState() { return inputState; }

	@property bool modelChangeReady() { assert(false, "Copilot does not support live model changes"); }
	@property void onModelChangeReady(void delegate() callback) {}

	@property void onPublishedStateChanged(void delegate() callback)
	{
		publishedStateChanged_ = callback;
		inputStateObserver_.bind(callback);
	}

	void notifyInputState()
	{
		if (nativeStateDepth == 0)
			inputStateObserver_.update(sampleInputState());
	}

	@property bool inputClosed()
	{
		return !alive_ || closing_ || (server !is null && server.inputClosed);
	}
	private void delegate() publishedStateChanged_;


	void notifyPublishedStateChanged()
	{
		if (publishedStateChanged_)
			publishedStateChanged_();
	}

	@property bool alive() { return alive_; }

	// ----- SdkSessionHandler interface -----

	package(cydo) Promise!void seedResumedProjection()
	{
		enforce(resumeMarker_.length, "Copilot resumed without a session.resume event");
		return readPersistedEvents(server, sessionId).then((SdkEvent[] journal) {
			size_t end;
			while (end < journal.length && journal[end].id != resumeMarker_)
				++end;
			core.adoptLaunches(copilotOpenLaunches(journal[0 .. end], systemKeyword_));
		});
	}

	void handleEvent(SdkEvent event)
	{
		if (!alive_)
			return;
		if (isCopilotMcpStatusEvent(event) && mcpStatusChanged_)
			mcpStatusChanged_();
		if (replayMode)
		{
			if (!event.ephemeral && event.type == "session.resume")
				resumeMarker_ = event.id;
			return;
		}

		if (event.type == "user.message" && isCopilotRootEvent(event))
			assert(event.id !in matchedUserEchoIds, "Copilot repeated a native user echo");
		pendingSdkEvents ~= event;
		drainSdkEvents();
	}

	private string submissionIdFor(SdkEvent event)
	{
		if (!isCopilotRootEvent(event))
			return null;
		switch (event.type)
		{
			case "user.message":
				return jsonParse!CpUserMsgData(event.data.toJson()).messageId;
			case "session.warning":
				const warning = jsonParse!CpWarning(event.data.toJson());
				return warning.warningType == "policy_blocked" ? warning.originatingMessageId : null;
			case "session.error":
				@JSONPartial static struct Failure { string originatingMessageId; }
				return jsonParse!Failure(event.data.toJson()).originatingMessageId;
			default:
				return null;
		}
	}

	private void drainSdkEvents()
	{
		while (pendingSdkEvents.length)
		{
			auto event = pendingSdkEvents[0];
			if (event.type == "user.message" && isCopilotRootEvent(event))
				assert(event.id !in matchedUserEchoIds, "Copilot repeated a native user echo");
			auto messageId = submissionIdFor(event);
			if (messageId.length && ledger.awaitingReply(messageId))
				return;
			pendingSdkEvents.popFront();
			handleReadyEvent(event, messageId);
		}
	}

	private void queryContextInfo()
	{
		if (server is null || inputClosed || ending_.begun || core.runOpen)
			return;

		static struct Params
		{
			string sessionId;
			int promptTokenLimit;
			int outputTokenLimit;
			bool resolveOutputTokenLimit;
		}
		@JSONPartial static struct ContextInfo
		{
			int totalTokens;
			int limit;
			@JSONOptional Nullable!int compactionThreshold;
		}
		@JSONPartial static struct Result { @JSONOptional Nullable!ContextInfo contextInfo; }

		const epoch = ++contextUsageEpoch_;
		server.sendRequest("session.metadata.contextInfo", toJson(Params(sessionId)))
			.then((JsonRpcResponse response) {
				if (inputClosed || ending_.begun)
					return;
				if (response.isError)
				{
					output_.publish(TranslatedEvent(toJson(ProcessStderrEvent(
						text: "Copilot refused session.metadata.contextInfo: " ~ response.error.get.message)),
						response.source));
					return;
				}
				if (contextUsageEpoch_ != epoch)
					return;
				const info = response.result.deserializeTo!Result().contextInfo;
				if (info.isNull)
					return;
				SessionContextUsageEvent measurement;
				if (info.get.totalTokens > 0)
					measurement.used_tokens = info.get.totalTokens;
				if (info.get.limit > 0)
					measurement.context_window = info.get.limit;
				if (info.get.compactionThreshold.get(0) > 0)
					measurement.auto_compact_tokens = info.get.compactionThreshold;
				output_.publish(TranslatedEvent(toJson(measurement), response.source));
			}).ignoreResult();
	}

	private TranslatedEvent[] feedLiveDurable(SdkEvent event)
	{
		auto rows = core.feed(event);
		if (event.type == "subagent.started" && event.agentId.length)
		{
			subagents[event.agentId] = new CopilotSubagentProjection(scopes, event.agentId);
			if (resourceDiscovered)
			{
				auto identity = scopes.resource(event.agentId);
				resourceDiscovered(identity);
			}
		}
		const discardsSubmissions = event.type == "subagent.failed"
			|| (event.type == "subagent.completed" && event.data.deserializeTo!CpSubagentCompletion().cancelled);
		foreach (id, child; subagents)
			child.feed(event, discardsSubmissions && id == event.agentId);
		return rows;
	}

	private void handleReadyEvent(SdkEvent event, string messageId)
	{
		import std.algorithm : startsWith;
		scope (success)
			if (event.type == "session.background_tasks_changed" || event.type.startsWith("subagent.")
				|| (event.agentId.length && (event.type == "user.message" || event.type == "assistant.turn_end")))
				subagentRuns.refresh();
		if (scopes.scopeOf(event).length)
		{
			apply(() {
				auto rows = event.ephemeral ? core.feedDescendantEphemeral(event) : feedLiveDurable(event);
				if (!event.ephemeral && rows.length && onLiveHistoryEvent
					&& (event.type == "subagent.completed" || event.type == "subagent.failed"))
					onLiveHistoryEvent(event.id);
				publish(rows);
			});
			return;
		}

		if (event.type == "session.idle" && !core.ownsIdle(event))
			return;

		apply(() {
			if (messageId.length && event.type != "user.message")
				if (auto submission = ledger.findReplied(messageId))
				{
					const effect = ledger.terminal(submission);
					// The receipt did not become a conversation prompt. The
					// next send can provide the first persistable receipt.
					if (firstPromptMessageId_ == messageId)
						firstPromptMessageId_ = null;
					@JSONPartial static struct Failure { string message; }
					auto error = effect == ReceiptEffect.reject
						? new Exception(jsonParse!Failure(event.data.toJson()).message) : null;
					applyReceipt(submission, effect, error);
				}
			if (event.ephemeral)
			{
				switch (event.type)
				{
					case "assistant.message_delta":
						publish(core.streamText(event));
						break;
					case "assistant.reasoning_delta":
						publish(core.streamReasoning(event));
						break;
					case "assistant.reasoning":
						publish(core.completeReasoning(event));
						break;
					case "session.idle":
						auto rows = core.endRun(event);
						confirmFirstPromptPersisted();
						if (auto callback = toolCallsAbandonedHandler_)
							output_.afterHeld(callback);
						publish(rows);
						queryContextInfo();
						break;
					case "session.usage_info":
						++contextUsageEpoch_;
						output_.publish(contextUsagePush(event));
						break;
					case "session.warning":
						publish([sessionWarning(event, translatedSource(event))]);
						break;
					case "session.error":
						publish([sessionError(event)]);
						break;
					case "user.message":
					case "assistant.turn_start":
					case "assistant.turn_end":
					case "assistant.message":
					case "tool.execution_start":
					case "tool.execution_complete":
					case "abort":
					case "subagent.started":
						assert(false, "Copilot streamed a durable event ephemerally: " ~ event.type);
					default:
						publish(ignored(event));
						break;
				}
				return;
			}
			const notificationOpensRun = event.type == "system.notification" && !core.runOpen;
			auto rows = feedLiveDurable(event);
			if (historicalParentToolCallId(event).length)
			{
				publish(rows);
				return;
			}
			switch (event.type)
			{
				case "user.message":
					handleSdkUserMessage(event, rows);
					break;
				case "system.notification":
					if (notificationOpensRun)
					{
						if (onLiveHistoryEvent)
							onLiveHistoryEvent(event.id);
						output_.publish(withEvent(translatedSource(event), TurnWorkingEvent()));
					}
					publish(rows);
					break;
				case "assistant.turn_start":
					if (!core.runOpen)
						goto default;
					output_.publish(withEvent(translatedSource(event), TurnWorkingEvent()));
					break;
				case "session.compaction_start":
					if (auto operation = manualCompaction)
					{
						const start = event.data.deserializeTo!CpCompactionStart();
						if (!operation.started && start.trigger == "manual")
						{
							enforce(start.compactionAttemptId.length, "Copilot manual compaction has no attempt ID");
							operation.attemptId = start.compactionAttemptId;
							operation.started = true;
							operation.acceptance.fulfill();
							output_.commit(operation.barrier);
							output_.publish(withEvent(translatedSource(event), TurnWorkingEvent()));
							if (operation.abortDeferred)
								abortCompaction();
						}
					}
					output_.publish(withEvent(translatedSource(event), SessionStatusEvent(status: "Compacting context...")));
					publish(rows);
					break;
				case "session.compaction_complete":
					if (auto operation = manualCompaction)
					{
						const complete = event.data.deserializeTo!CpCompactionComplete();
						if (operation.started && complete.compactionAttemptId == operation.attemptId)
						{
							operation.ended = true;
							operation.cancelled = complete.outcome == "cancelled";
						}
					}
					output_.publish(withEvent(translatedSource(event), SessionStatusEvent()));
					if (onLiveHistoryEvent)
						onLiveHistoryEvent(event.id);
					publish(rows);
					break;
				case "session.model_change":
					currentModel_ = event.data.deserializeTo!CpModelChange().newModel;
					inputStateObserver_.republish();
					publish(rows);
					queryContextInfo();
					break;
				case "session.start":
					// The live session publishes its init from the startup response.
					break;
				default:
					if (onLiveHistoryEvent && rows.length == 1)
					{
						const type = translatedEventHead(rows[0].translated).type;
						if (type == "agent/notice" || type == "agent/unrecognized")
							onLiveHistoryEvent(event.id);
					}
					publish(rows);
					break;
			}
		});
	}

	Nullable!SdkPermissionResult permissionEventDecision()
	{
		if (replayMode)
			return Nullable!SdkPermissionResult.init;
		return Nullable!SdkPermissionResult(ending_.begun || inputClosed
			? SdkPermissionResult.denied : SdkPermissionResult("approve-once"));
	}

	void handleStderr(string line)
	{
		if (stderrHandler_)
			stderrHandler_(line);
	}

	private void recordStartupFailure(Exception error)
	{
		startupFailure_ = error.msg;
		apply(() {
			closing_ = true;
			closeWrites(error, error);
		});
		if (startupError_ is null)
			startupError_ = error;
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
		stopFirstPromptWatch();
		apply(() {
			alive_ = false;
			subagentRuns.hostGone();
			if (manualCompactionInProgress)
				finishCompaction(new Exception("Copilot session exited during compaction"));
			pendingSdkEvents = null;
			publish(core.interruptRun());
			if (!sessionReady_ && historyReady_ !is null)
			{
				historyReady_.reject(historyStartupError());
				historyReady_ = null;
			}
			closeWrites(new Exception("Copilot session exited before accepting message submission"),
				new Exception("Copilot session exited before delivering correction"));
		});
		if (startupFailure_ is null)
			beginEnding(EndingCause.exited, "Copilot session exited");
		else
			beginEnding(EndingCause.startupFailed, startupFailure_);
		if (exitHandler_ is null)
			return;
		auto cb = exitHandler_;
		exitHandler_ = null;
		void finish() { output_.afterHeld(() { cb(status); }); }
		if (status == 0 && orderlyStop_ && !killed_ && firstPromptMessageId_.length
			&& readFirstPromptAfterExit_ !is null && nativeSessionPersistedHandler_ !is null)
			confirmFirstPromptAtExit().then(&finish, (Exception error) {
				warningf("Could not verify the first persisted Copilot prompt after exit: %s", error.msg);
				finish();
			}).ignoreResult();
		else
			finish();
	}

	private void closeWrites(Exception sendError, Exception correctionError)
	{
		auto closed = ledger.close();
		foreach (submission; closed.submissions[])
			submission.promise.reject(sendError);
		if (closed.correction)
			closed.correction.result.reject(correctionError);
	}

	// ----- Event handlers -----

	private void emitEvent(string translated)
	{
		output_.publish(TranslatedEvent(translated, null));
	}

	private void publish(TranslatedEvent[] rows)
	{
		foreach (row; rows)
		{
			if (translatedEventHead(row.translated).type == "item/started")
			{
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				row.toolStartRequiresAdmission = item.item_type == "tool_use"
					&& item.tool_server != "cydo" && item.name != "task";
			}
			if (row.turnBoundary.anchor.length)
				scopeContentChanged = true;
			output_.publish(row);
		}
	}

	private void handleSdkUserMessage(SdkEvent event, TranslatedEvent[] rows)
	{
		assert(event.id.length && event.id !in matchedUserEchoIds,
			"Copilot user echo must have a unique native ID");
		matchedUserEchoIds[event.id] = true;
		const message = jsonParse!CpUserMsgData(event.data.toJson());
		if (isImportedCorrection(message))
		{
			auto correction = ledger.correction;
			if (ledger.correctionEcho(message.content, event.id, rows))
				publishConfirmedCorrection(correction);
			return;
		}

		auto submission = ledger.findReplied(message.messageId);
		auto effect = ledger.echo(submission, event.id);
		publish(rows[0 .. $ - 1]);
		if (submission.cancelled)
			return;

		assert(rows.length);
		auto row = rows[$ - 1];
		auto user = jsonParse!ItemStartedEvent(row.translated);
		user.correlation_id = submission.correlationId;
		row.translated = toJson(user);
		row.isContextBootstrap = submission.isContextBootstrap;
		applyReceipt(submission, effect);
		if (onLiveHistoryEvent)
			onLiveHistoryEvent(event.id);
		output_.publishEcho(submission.echoBarrier, row);
		scopeContentChanged = true;
	}

}

private void delegate() watchCopilotJournal(string path, void delegate() wake)
{
	import cydo.foundation.platform.watcher : SharedWatcher, WatchEvents;
	import std.file : exists;
	import std.path : baseName, dirName;

	static SharedWatcher watches;
	Nullable!(SharedWatcher.Handle) handle;
	void remove()
	{
		watches.remove(handle.get);
		handle.nullify();
	}
	void watch()
	{
		auto target = path;
		auto parent = dirName(target);
		while (!exists(parent))
		{
			target = parent;
			parent = dirName(target);
		}
		const nameToWatch = baseName(target);
		handle = watches.add(parent,
			WatchEvents.create | WatchEvents.movedTo | WatchEvents.modify | WatchEvents.closeWrite,
			(in char[] name) {
				if (name != nameToWatch)
					return;
				if (target != path)
				{
					remove();
					watch();
				}
				if (exists(path))
					wake();
			});
		// The missing directory can appear between finding its parent and
		// registering the watch. Move the watch down before returning.
		if (target != path && exists(target))
		{
			remove();
			watch();
		}
	}
	watch();
	return &remove;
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
	void notifyPublishedStateChanged() {}

	void beginEnding(EndingCause cause, string reason) {}
	void notifyReaped() {}
	void notifyInputState() {}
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

	Nullable!SdkPermissionResult permissionEventDecision()
	{
		return Nullable!SdkPermissionResult(SdkPermissionResult.denied);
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
	private struct FixtureSend
	{
		string requestKey;
		string messageId;
		string prompt;
		bool echoed;
	}
	private FixtureSend[] fixtureSends;
	private string[string] fixtureEchoIds;
	string lastFixtureDurableId;

	// Keep telemetry requests available to meter tests without interleaving
	// them with the scripted submission, history and lifecycle requests.
	private JsonRpcRequest[] contextInfoRequests;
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
		auto line = cast(string) message;
		auto request = jsonParse!JsonRpcRequest(line);
		if (request.method == "session.metadata.contextInfo")
		{
			contextInfoRequests ~= request;
			return;
		}
		sentMessages ~= line;
		if (request.method == "session.send")
		{
			auto key = toJson(request.id);
			auto prompt = jsonParse!SessionSendParams(request.params.toJson()).prompt;
			fixtureSends ~= FixtureSend(key, "fixture-send-" ~ key, prompt);
		}
	}
	alias send = IConnection.send;

	JsonRpcRequest takeRequest(string expectedMethod)
	{
		if (expectedMethod == "session.metadata.contextInfo")
		{
			assert(contextInfoRequests.length > 0, "Copilot did not request context info");
			auto request = contextInfoRequests[0];
			contextInfoRequests = contextInfoRequests[1 .. $];
			assert(request.id, "Copilot context info request has no JSON-RPC id");
			return request;
		}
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
		if (request.method == "session.send")
		{
			@JSONPartial static struct FixtureResult { string messageId; }
			auto nativeId = response.isError ? null : jsonParse!FixtureResult(response.result.toJson()).messageId;
			auto key = toJson(request.id);
			foreach (ref send; fixtureSends)
				if (send.requestKey == key)
				{
					if (response.isError)
						send.echoed = true;
					else if (nativeId.length)
					{
						assert(!send.echoed || send.messageId == nativeId);
						send.messageId = nativeId;
					}
					else
						response.result = jsonParse!(typeof(response.result))(toJson(["messageId": send.messageId]));
					break;
				}
		}
		response.id = request.id;
		readDataHandler(Data(toJson(response).asBytes));
	}

	void respondPersistedEvents(JsonRpcRequest request, SdkEvent[] journal = null)
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(toJson(PersistedEventsPage!SdkEvent(
			events: journal, cursorStatus: "ok")));
		respond(request, response);
	}

	void receive(string message)
	{
		import ae.utils.array : asBytes;

		assert(readDataHandler !is null,
			"Copilot test connection has no response handler");
		// Supply SDK identities for older scripted echoes. Tests that exercise
		// identity matching supply their own IDs on both wire messages.
		import std.json : parseJSON, JSONType, JSONValue;
		auto envelope = parseJSON(message);
		if (auto params = "params" in envelope.object)
			if (params.type == JSONType.object)
				if (auto event = "event" in params.object)
				{
					auto ephemeral = "ephemeral" in event.object;
					if (!ephemeral || !ephemeral.boolean)
						lastFixtureDurableId = event.object["id"].str;
					if (event.object["type"].str == "user.message")
					{
						auto data = &event.object["data"];
						if ("messageId" !in data.object && !hasCorrectionSubject((*data)["content"].str))
						{
							auto id = event.object["id"].str;
							auto messageId = fixtureEchoIds.get(id, null);
							if (!messageId.length)
								foreach (ref send; fixtureSends)
									if (!send.echoed && send.prompt == (*data)["content"].str)
									{
										send.echoed = true;
										messageId = send.messageId;
										fixtureEchoIds[id] = messageId;
										break;
									}
							assert(messageId.length, "Unscripted Copilot test echo");
							data.object["messageId"] = JSONValue(messageId);
							message = envelope.toString();
						}
					}
				}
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
private struct SessionSendParams
{
	string sessionId;
	string prompt;
	@JSONOptional CopilotAttachment[] attachments;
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

	// A pre-ready send waits for the matching native echo before settling.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		SessionConfig config;
		config.model = "test-model";
		auto session = attachSession(server, 1, "create-success", null,
			"test-model", "/test/workdir", config);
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
		assert(session.ledger.queuedCount == 1);
		assert(connection.sentMessages.length == 0);

		connection.respond(createRequest, acceptedResponse());
		drainNextTicksAndDueTimers();
		connection.respond(connection.takeRequest("models.list"), acceptedResponse(`{"models":[]}`));
		drainNextTicksAndDueTimers();
		assertPending(submission);
		assert(session.sessionReady_ && session.ledger.queuedCount == 0
			&& session.ledger.awaitingEchoCount == 1);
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
		assertPending(submission);
		assert(session.ledger.unresolvedDispatch);
		assert(emitted.length == 0,
			"session.send acceptance fabricated a translated event");

		session.handleEvent(historyTestEvent("user.message", "pre-ready-echo",
			`{"content":"pre-ready","messageId":"accepted-pre-ready"}`));
		drainNextTicksAndDueTimers();
		assertAcceptedOnce(submission);
		assert(emitted.length == 1);
	}

	// A successful response and its native user echo can be read back-to-back.
	// Each matched echo publishes after its receipt reaches the caller.
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, "echo-order",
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

		session.sendMessage([ContentBlock("text", "first prompt")], "first-nonce").then((AgentSubmissionReceipt) {
			firstAccepted = true;
		}).ignoreResult();
		auto firstRequest = connection.takeRequest("session.send");
		connection.respond(firstRequest, acceptedResponse());
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"first-native","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"first prompt"}}}}`);
		assert(!firstAccepted && correlations.length == 0);
		drainNextTicksAndDueTimers();
		assert(firstAccepted && correlations == ["first-nonce"]);

		session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true, session.core.lastDurableId.length ? session.core.lastDurableId : "startup"));
		session.sendMessage([ContentBlock("text", "second prompt")], "second-nonce").then((AgentSubmissionReceipt) {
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
		auto session = new CopilotSession(server, "send-rejection",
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
		assert(session.ledger.queuedCount == 1);

		connection.respond(rejectedRequest,
			rejectedResponse("session.send rejected"));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(rejected, "session.send rejected");
		assertPending(successor);
		assert(session.ledger.queuedCount == 0
			&& session.ledger.awaitingEchoCount == 1
			&& session.ledger.unresolvedDispatch);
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
		assertPending(successor);
		assert(emitted.length == 0);
		session.handleEvent(historyTestEvent("user.message", "successor-echo",
			`{"content":"accept me","messageId":"accepted-successor"}`));
		drainNextTicksAndDueTimers();
		assertAcceptedOnce(successor);
	}

	void exerciseLifecycleLoss(string label,
		void delegate(CopilotSession) loseLifecycle, bool remainsAlive)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, "lifecycle-" ~ label,
			"test-model", "/test/workdir");
		session.onSessionStarted("test-model", "/test/workdir");
		server.registerSession("lifecycle-" ~ label, session);
		bool notifiedExit;
		session.onPublishedStateChanged = { notifiedExit |= !session.alive; };

		auto inFlight = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", label ~ " in flight")],
				label ~ "-flight"));
		auto captured = connection.takeRequest("session.send");
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", label ~ " queued")],
				label ~ "-queued"));
		assert(session.ledger.awaitingEchoCount == 1
			&& session.ledger.queuedCount == 1);

		loseLifecycle(session);
		loseLifecycle(session);
		drainNextTicksAndDueTimers();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.alive_ == remainsAlive);
		assert(notifiedExit == !remainsAlive);
		assert(session.ledger.awaitingEchoCount == (remainsAlive ? 1 : 0)
			&& session.ledger.queuedCount == 0);

		if (remainsAlive)
		{
			session.onOutput = (TranslatedEvent) { assert(false, "invalidated echo was published"); };
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"echo","timestamp":"2026-01-01T00:00:00Z","type":"user.message","data":{"content":"invalidation in flight","messageId":"late-invalidation"}}}}`);
		}
		connection.respond(captured,
			acceptedResponse(`{"messageId":"late-` ~ label ~ `"}`));
		drainNextTicksAndDueTimers();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.ledger.awaitingEchoCount == 0
			&& session.ledger.queuedCount == 0);
		assert(connection.sentMessages.length == 0,
			"late response drained or resurrected a submission");

		if (remainsAlive)
		{
			session.onOutput = null;
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"idle","timestamp":"2026-01-01T00:00:00Z","type":"session.idle","ephemeral":true,"parentId":"echo","data":{}}}}`);
			auto successor = new TestCopilotSubmissionOutcome(
				session.sendMessage([ContentBlock("text", "successor")]));
			auto request = connection.takeRequest("session.send");
			string[] echoes;
			session.onOutput = (TranslatedEvent event) {
				if (translatedEventHead(event.translated).type == "item/started")
					echoes ~= jsonParse!ItemStartedEvent(event.translated).content[0].text;
			};
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"lifecycle-invalidation","event":{"id":"successor","timestamp":"2026-01-01T00:00:00Z","type":"user.message","data":{"content":"successor","messageId":"successor"}}}}`);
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
		auto session = new CopilotSession(server, sessionId,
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
		}
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(ownerExits == [killOwner ? -9 : 0] && !session.alive && !session.canKill);
		assert(connection.sentMessages.length == 0);
	}

	foreach (killAfterClose; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, "close-then-stop",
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
		auto session = new CopilotSession(server, "kill-after-reap", "test-model", "/test/workdir");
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
		auto session = new CopilotSession(server, "ping-failure",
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
		string lateFailure;
		session.whenHistoryReady().except((Exception error) { lateFailure = error.msg; }).ignoreResult();
		drainNextTicksAndDueTimers();
		assert(lateFailure == "ping rejected");
	}

	void exerciseAuthenticationFailure(JsonRpcResponse response, string expectedError)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = attachSession(server, 6, "auth-failure", null,
			"test-model", "/test/workdir", SessionConfig.init);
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
			"test-model", "/test/workdir", config);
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
		assert(session.ledger.queuedCount == 0
			&& session.ledger.awaitingEchoCount == 0);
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

	void exerciseMcpSetup(bool resume, string result, string failure = null)
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		enum sessionId = "mcp-setup";
		SessionConfig config;
		config.mcpSocketPath = "/test/cydo.sock";
		config.toolPlaceholders = ["bashDescription": "Run a command"];
		config.includeTools = ["Bash", "Ask"];
		auto session = attachSession(server, 42, sessionId, resume ? sessionId : null,
			"test-model", "/test/workdir", config);
		string[] endings;
		session.onEnding = (EndingCause cause, string reason) {
			assert(cause == EndingCause.startupFailed);
			endings ~= reason;
		};
		auto queued = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "queued for MCP")], "mcp-queued"));

		finishAuthentication(connection, acceptedResponse(authenticated));
		auto setup = connection.takeRequest(resume ? "session.resume" : "session.create");
		auto params = jsonParse!(JSONFragment[string])(setup.params.toJson());
		assert("tools" !in params);
		auto servers = jsonParse!(JSONFragment[string])(params["mcpServers"].json);
		assert(servers.length == 1);
		auto cydo = jsonParse!(JSONFragment[string])(servers["cydo"].json);
		assert("tools" !in cydo);
		assert(jsonParse!(string[string])(cydo["env"].json) == [
			"CYDO_TID": "42", "CYDO_SOCKET": "/test/cydo.sock",
			"CYDO_TOOL_PLACEHOLDERS": `{"bashDescription":"Run a command"}`,
			"CYDO_INCLUDE_TOOLS": "Bash,Ask",
		]);

		connection.respond(setup, acceptedResponse());
		if (resume)
			session.handleEvent(historyTestEvent("session.resume", "mcp-resume"));
		drainNextTicksAndDueTimers();
		connection.respond(connection.takeRequest("models.list"), acceptedResponse(`{"models":[]}`));
		drainNextTicksAndDueTimers();
		if (resume)
		{
			connection.respondPersistedEvents(connection.takeRequest("sessions.readPersistedEvents"));
			drainNextTicksAndDueTimers();
		}
		auto list = connection.takeRequest("session.mcp.list");
		assert(jsonParse!SessionIdParams(list.params.toJson()).sessionId == sessionId);
		assert(!session.sessionReady_ && connection.sentMessages.length == 0);
		assertPending(queued);

		connection.respond(list, acceptedResponse(result));
		drainNextTicksAndDueTimers();
		if (failure is null)
		{
			assert(session.sessionReady_ && endings.length == 0);
			auto send = connection.takeRequest("session.send");
			assert(jsonParse!SessionSendParams(send.params.toJson()).prompt == "queued for MCP");
			connection.respond(send, acceptedResponse());
			drainNextTicksAndDueTimers();
			assertPending(queued);
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":`
				~ toJson(sessionId) ~ `,"event":` ~ toJson(historyTestEvent("user.message", "mcp-echo",
					`{"content":"queued for MCP"}`)) ~ "}}");
			drainNextTicksAndDueTimers();
			assertAcceptedOnce(queued);
		}
		else
		{
			auto diagnostic = "Copilot did not load CyDo's MCP server: " ~ failure;
			assert(endings == [diagnostic] && session.startupFailure == diagnostic);
			assert(!session.sessionReady_);
			assertRejectedOnce(queued, diagnostic);
		}
		assert(connection.sentMessages.length == 0);
	}

	exerciseMcpSetup(false, `{"host":{"mcp3pEnabled":false,"filteredServers":["cydo"]}}`,
		"third-party MCP servers are disabled by your organization's Copilot policy");
	exerciseMcpSetup(true, `{"host":{"mcp3pEnabled":true,"filteredServers":["cydo"]}}`,
		"filtered by your organization's Copilot MCP registry policy");
	exerciseMcpSetup(false, `{"host":{"mcp3pEnabled":true,"failedServers":{"cydo":{"message":"spawn refused","timestamp":1784851200000}}}}`,
		"spawn refused");
	exerciseMcpSetup(true, `{"servers":[{"name":"cydo","status":"pending"}],"host":{"mcp3pEnabled":true,"pendingConnections":["cydo"]}}`);
	exerciseMcpSetup(false, `{"servers":[{"name":"cydo","status":"connected"}],"host":{}}`);
	exerciseMcpSetup(false, `{"servers":[],"host":{"disabledServers":["cydo"]}}`, "disabled");
	foreach (status; ["disabled", "stopped", "failed", "needs-auth", "not_configured", "future"])
		exerciseMcpSetup(true,
			`{"servers":[{"name":"cydo","status":` ~ toJson(status) ~ `}],"host":{}}`,
			status == "future" ? "unknown status future" : status);
	exerciseMcpSetup(true, `{"servers":[{"name":"other","status":"connected"}],"host":{}}`,
		"missing from session.mcp.list");


	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection);
		auto session = new CopilotSession(server, "mcp-status", "test-model", "/test/workdir");
		auto other = new CopilotSession(server, "other", "test-model", "/test/workdir");
		server.registerSession("mcp-status", session);
		server.registerSession("other", other);
		session.onSessionStarted("test-model", "/test/workdir");
		drainNextTicksAndDueTimers();

		int changed, otherChanged;
		session.onMcpStatusChanged = () { ++changed; };
		other.onMcpStatusChanged = () { ++otherChanged; };
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"mcp-status","event":{"type":"session.mcp_server_status_changed","data":{"serverName":"healthy","status":"connected"},"ephemeral":true}}}`);
		assert(changed == 1 && otherChanged == 0);
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"other","event":{"type":"session.mcp_servers_loaded","ephemeral":true,"data":{"servers":[]}}}}`);
		assert(changed == 1 && otherChanged == 1);
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"mcp-status","event":{"type":"session.mcp_server_removed","data":{"serverName":"healthy"},"ephemeral":true}}}`);
		assert(changed == 2 && otherChanged == 1);

		McpServerStatus[] listRows(string resultText)
		{
			McpStatusReply reply;
			session.mcpStatus().then((McpStatusReply result) { reply = result; }).ignoreResult();
			drainNextTicksAndDueTimers();
			auto request = connection.takeRequest("session.mcp.list");
			assert(request.params.toJson() == `{"sessionId":"mcp-status"}`);
			connection.receive(`{"jsonrpc":"2.0","id":` ~ toJson(request.id)
				~ `,"result":` ~ resultText ~ "}");
			drainNextTicksAndDueTimers();
			assert(reply.source.json == resultText);
			return reply.servers;
		}

		// Native session.mcp.list result captured by the Copilot 1.0.123 probe.
		enum captured = `{"servers": [{"name": "healthy", "status": "disabled"}, {"name": "x", "status": "failed", "error": "failed to spawn MCP server process: /no-such-executable: No such file or directory (os error 2)"}], "host": {"clients": [], "disabledServers": ["healthy"], "filteredServers": [], "pendingConnections": [], "failedServers": {"x": {"message": "failed to spawn MCP server process: /no-such-executable: No such file or directory (os error 2)", "timestamp": 1797703808042}}, "needsAuthServers": {}, "mcp3pEnabled": true}}`;
		assert(listRows(captured) == [
			McpServerStatus("healthy", McpServerState.disabled, "disabled"),
			McpServerStatus("x", McpServerState.failed, "failed",
				"failed to spawn MCP server process: /no-such-executable: No such file or directory (os error 2)"),
		]);
		assert(listRows(`{
			"servers": [
				{"name": "cydo", "status": "connected"},
				{"name": "waiting", "status": "pending"},
				{"name": "auth", "status": "needs-auth"},
				{"name": "stopped", "status": "\u0073topped"},
				{"name": "unconfigured", "status": "not_configured"},
				{"name": "other", "status": "future"}
			]
		}`) == [
			McpServerStatus("cydo", McpServerState.connected, "connected", null, true),
			McpServerStatus("waiting", McpServerState.pending, "pending"),
			McpServerStatus("auth", McpServerState.needs_auth, "needs-auth"),
			McpServerStatus("stopped", McpServerState.stopped, "stopped"),
			McpServerStatus("unconfigured", McpServerState.unknown, "not_configured"),
			McpServerStatus("other", McpServerState.unknown, "future"),
		]);

		string reconnectError;
		session.mcpReconnect("healthy").then(() { assert(false); },
			(Exception error) { reconnectError = error.msg; }).ignoreResult();
		drainNextTicksAndDueTimers();
		auto restartRequest = connection.takeRequest("session.mcp.restartServer");
		enum actionParams = `{"sessionId":"mcp-status","serverName":"healthy"}`;
		assert(restartRequest.params.toJson() == actionParams);
		enum nativeError = "failed to spawn MCP server process: /no-such-executable: No such file or directory (os error 2)";
		connection.respond(restartRequest, rejectedResponse(nativeError));
		drainNextTicksAndDueTimers();
		assert(reconnectError == nativeError);

		foreach (enabled; [true, false])
		{
			bool toggled;
			session.mcpToggle("healthy", enabled).then(() { toggled = true; }).ignoreResult();
			drainNextTicksAndDueTimers();
			auto request = connection.takeRequest(enabled ? "session.mcp.enable" : "session.mcp.disable");
			assert(request.params.toJson() == actionParams);
			connection.respond(request, acceptedResponse());
			drainNextTicksAndDueTimers();
			assert(toggled);
		}
	}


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
	auto session = new CopilotSession(server, "pre-echo-order",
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
	assert(!systemAccepted && session.ledger.awaitingEchoCount == 1);

	// Copilot can declare the preceding turn idle before it emits that turn's
	// native user echo. The next submission stays queued until the run closes.
	session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true, session.core.lastDurableId.length ? session.core.lastDurableId : "startup"));
	session.sendMessage([ContentBlock("text", "ordinary prompt")], "user-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			userAccepted = true;
		}).ignoreResult();
	assert(connection.sentMessages.length == 0 && !userAccepted && userEchoes.length == 0);

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-system","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"[SYSTEM: internal reminder]"}}}}`);
	drainNextTicksAndDueTimers();
	assert(systemAccepted && userEchoes.length == 1);
	auto systemEcho = jsonParse!ItemStartedEvent(userEchoes[0].translated);
	assert(systemEcho.correlation_id.length == 0);
	assert(systemEcho.content.length == 1
		&& systemEcho.content[0].text == "[SYSTEM: internal reminder]");
	assert(connection.sentMessages.length == 0);
	session.handleEvent(historyTestEvent("session.idle", "matched-idle", "{}", true, "native-system"));
	auto userRequest = connection.takeRequest("session.send");
	connection.respond(userRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(!userAccepted);

	// The native user echo and tool start can arrive in one read.
	observedOrder = null;
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-user","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"ordinary prompt"}}}}`);
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"pre-echo-order","event":{"id":"native-answer","timestamp":"2026-07-24T00:00:01Z","type":"tool.execution_start","data":{"toolCallId":"answer","toolName":"cydo-Answer","arguments":{"qid":1,"message":"follow-up-answered"}}}}}`);
	drainNextTicksAndDueTimers();
	assert(observedOrder == ["user_message", "Answer"], join(observedOrder, ", "));
	assert(userAccepted && userEchoes.length == 2);
	auto userEcho = jsonParse!ItemStartedEvent(userEchoes[1].translated);
	assert(userEcho.correlation_id == "user-nonce");
	assert(userEcho.content.length == 1
		&& userEcho.content[0].text == "ordinary prompt");
	assert(session.ledger.awaitingEchoCount == 0);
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
	auto session = new CopilotSession(server, "two-nonce-pre-echo",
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
	assert(!firstAccepted && session.ledger.awaitingEchoCount == 1);

	// Copilot can become idle before its first user.message event reaches us.
	// Queue a second nonce-bearing prompt before the first native echo.
	session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true, session.core.lastDurableId.length ? session.core.lastDurableId : "startup"));
	session.sendMessage([ContentBlock("text", "second prompt")], "second-nonce")
		.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			secondAccepted = true;
		}).ignoreResult();
	assert(connection.sentMessages.length == 0 && !secondAccepted && userEchoes.length == 0);

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"two-nonce-pre-echo","event":{"id":"native-first","timestamp":"2026-07-24T00:00:00Z","type":"user.message","data":{"content":"first prompt"}}}}`);
	drainNextTicksAndDueTimers();
	assert(firstAccepted && userEchoes.length == 1);
	auto firstEcho = jsonParse!ItemStartedEvent(userEchoes[0].translated);
	assert(firstEcho.correlation_id == "first-nonce"
		&& firstEcho.content.length == 1
		&& firstEcho.content[0].text == "first prompt");
	assert(connection.sentMessages.length == 0);
	session.handleEvent(historyTestEvent("session.idle", "matched-idle", "{}", true, "native-first"));
	auto secondRequest = connection.takeRequest("session.send");
	auto secondParams = jsonParse!SessionSendParams(toJson(secondRequest.params));
	assert(secondParams.prompt == "second prompt");
	connection.respond(secondRequest, acceptedResponse());
	drainNextTicksAndDueTimers();
	assert(!secondAccepted);

	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"two-nonce-pre-echo","event":{"id":"native-second","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":"second prompt"}}}}`);
	drainNextTicksAndDueTimers();
	assert(secondAccepted && userEchoes.length == 2);
	auto secondEcho = jsonParse!ItemStartedEvent(userEchoes[1].translated);
	assert(secondEcho.correlation_id == "second-nonce"
		&& secondEcho.content.length == 1
		&& secondEcho.content[0].text == "second prompt"
		&& session.ledger.awaitingEchoCount == 0);
}

version (unittest) package(cydo) string copilotFirstPromptReplyForTest(CopilotSession session)
{
	return session.firstPromptMessageId_;
}

version (unittest) package(cydo) CopilotSession makeCopilotSubmissionSessionForTest(
	out void delegate() echo, out void delegate() reply, bool ready = true)
{
	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	auto session = new CopilotSession(server, "shrink", "model", "/work");
	server.registerSession("shrink", session);
	session.currentModel_ = "model";
	session.visionModels_ = ["model": true];
	if (ready)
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
	private string prompt_;

	this(bool registerOutput = true, string systemKeyword = "SYSTEM", bool resume = false,
		string prompt = "prompt", SdkEvent[] resumeJournal = null)
	{
		prompt_ = prompt;
		connection = new TestCopilotConnection;
		server = makeTestSdkProcess(connection, false, false);
		if (resume)
		{
			import cydo.foundation.testing : drainNextTicks;
			session = attachSession(server, 1, "echo-order", "echo-order", "model", "/work",
				SessionConfig.init, systemKeyword);
			assert(!session.startupSettled);
			drainNextTicks();
			connection.acceptAuthentication();
			connection.respond(connection.takeRequest("session.resume"), success());
			auto marker = resumeJournal.find!(event => event.type == "session.resume");
			session.handleEvent(marker.length ? marker[0] : historyTestEvent("session.resume", "echo-order-resume"));
			drainNextTicks();
			connection.respond(connection.takeRequest("models.list"), success());
			drainNextTicks();
			connection.respondPersistedEvents(connection.takeRequest("sessions.readPersistedEvents"), resumeJournal);
			drainNextTicks();
			assert(session.startupSettled);
		}
		else
		{
			session = new CopilotSession(server, "echo-order", "model", "/work", null, systemKeyword);
			server.registerSession("echo-order", session);
			session.currentModel_ = "model";
			session.visionModels_ = ["model": true];
			session.onSessionStarted("model", "/work");
		}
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
		auto content = [ContentBlock("text", prompt)];
		session.sendMessage(content, "nonce").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			order ~= "accepted";
		}, (Exception error) { rejections ~= error.msg; }).ignoreResult();
		request = connection.takeRequest("session.send");
	}

	void confirmedExit(int status)
	{
		server.confirmedExit(status);
	}

	void echo(string id = "native")
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":` ~ toJson(id) ~ `,"timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":{"content":` ~ toJson(prompt_) ~ "}}}}");
	}

	void tool()
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"native-answer","timestamp":"2026-07-24T00:00:01Z","type":"tool.execution_start","data":{"toolCallId":"answer","toolName":"cydo-Answer","arguments":{"qid":1,"message":"done"}}}}}`);
	}

	void event(string type, string id, string data = "{}", bool ephemeral = false)
	{
		auto event = historyTestEvent(type, id, data, ephemeral || type == "session.idle",
			type == "session.idle" ? (session.core.lastDurableId.length ? session.core.lastDurableId : "startup") : null);
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":`
			~ toJson(event) ~ "}}");
	}

	void idle(string parent = null)
	{
		auto last = connection.lastFixtureDurableId;
		session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true,
			parent.length ? parent : last.length ? last : "startup"));
	}

	static JsonRpcResponse success()
	{
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))("{}");
		return response;
	}

	void submit(string prompt, string nonce = null)
	{
		session.sendMessage([ContentBlock("text", prompt)], nonce.length ? nonce : prompt, false).then((AgentSubmissionReceipt) { order ~= "accepted " ~ prompt; }, (Exception error) { rejections ~= error.msg; }).ignoreResult();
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

version (unittest) private struct TestCopilotContextUsage
{
	import cydo.foundation.testing : drainNextTicks;

	TestCopilotEchoOrder turn;
	TranslatedEvent[] output;

	void start()
	{
		turn = new TestCopilotEchoOrder(false);
		turn.session.onOutput = (TranslatedEvent event) {
			auto type = translatedEventHead(event.translated).type;
			if (type == "session/context_usage" || type == "process/stderr")
				output ~= event;
		};
		turn.connection.respond(turn.request, turn.success());
		drainNextTicks();
		turn.echo();
		assert(turn.connection.contextInfoRequests.length == 0);
	}

	JsonRpcRequest idle()
	{
		turn.idle();
		drainNextTicks();
		auto request = turn.connection.takeRequest("session.metadata.contextInfo");
		assert(turn.connection.contextInfoRequests.length == 0);
		return request;
	}

	string reply(JsonRpcRequest request, string result)
	{
		auto raw = `{"jsonrpc":"2.0", "id":` ~ toJson(request.id) ~ ", " ~ result ~ "}";
		turn.connection.receive(raw);
		drainNextTicks();
		return raw;
	}

	static immutable measurement =
		`"result":{"contextInfo":{"totalTokens":10422,"limit":128000,"compactionThreshold":102400}}`;
}

@("Copilot idle requests context usage and publishes the sourced reply")
unittest
{
	TestCopilotContextUsage test;
	test.start();
	auto request = test.idle();
	import std.json : parseJSON;
	assert(parseJSON(request.params.toJson()) == parseJSON(`{"sessionId":"echo-order",
		"promptTokenLimit":0,"outputTokenLimit":0,"resolveOutputTokenLimit":false}`));
	assert(test.output.length == 0);
	auto raw = test.reply(request, test.measurement);

	assert(test.output.length == 1 && test.output[0].raw == raw);
	auto usage = translatedEventAs!SessionContextUsageEvent(test.output[0].translated);
	assert(usage.used_tokens.get == 10422);
	assert(usage.context_window.get == 128000);
	assert(usage.auto_compact_tokens.get == 102400);
	assert(test.turn.connection.contextInfoRequests.length == 0);
}

@("Copilot drops a context info reply overtaken by a native push")
unittest
{
	TestCopilotContextUsage test;
	test.start();
	auto request = test.idle();
	test.turn.event("session.usage_info", "usage", `{"currentTokens":12000,"tokenLimit":128000}`, true);
	test.reply(request, test.measurement);

	assert(test.output.length == 1);
	auto usage = translatedEventAs!SessionContextUsageEvent(test.output[0].translated);
	assert(usage.used_tokens.get == 12000 && usage.context_window.get == 128000);
	assert(usage.auto_compact_tokens.isNull);
	auto push = jsonParse!SdkEvent(test.output[0].raw);
	assert(push.type == "session.usage_info" && push.id == "usage");
}

@("Copilot drops a context info reply overtaken by a model change query")
unittest
{
	TestCopilotContextUsage test;
	test.start();
	auto older = test.idle();
	test.turn.event("session.model_change", "switch",
		`{"newModel":"next-model","previousModel":"model","source":"user"}`);
	auto newer = test.turn.connection.takeRequest("session.metadata.contextInfo");

	// The older reply is stale even while the newer query is still pending.
	test.reply(older, test.measurement);
	assert(test.output.length == 0);
	auto raw = test.reply(newer,
		`"result":{"contextInfo":{"totalTokens":12000,"limit":200000,"compactionThreshold":170000}}`);
	assert(test.output.length == 1 && test.output[0].raw == raw);
	assert(test.turn.connection.contextInfoRequests.length == 0);
}

@("Copilot publishes no context usage for a null context info reply")
unittest
{
	TestCopilotContextUsage test;
	test.start();
	test.reply(test.idle(), `"result":{"contextInfo":null}`);
	assert(test.output.length == 0);
}

@("Copilot does not query context usage after closing input")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	TestCopilotContextUsage test;
	test.start();
	// Keep the fixture transport ready so an unwanted write is observable.
	test.turn.session.closing_ = true;
	assert(test.turn.session.inputClosed);
	test.turn.idle();
	drainNextTicks();
	assert(test.turn.connection.contextInfoRequests.length == 0);
}

@("Copilot reports a native context info error with its raw reply")
unittest
{
	TestCopilotContextUsage test;
	test.start();
	auto raw = test.reply(test.idle(), `"error":{"code":-32602,"message":"invalid context limits"}`);
	assert(test.output.length == 1 && test.output[0].raw == raw);
	auto error = translatedEventAs!ProcessStderrEvent(test.output[0].translated);
	assert(error.text == "Copilot refused session.metadata.contextInfo: invalid context limits");
}

version (unittest) private struct TestCopilotImageSession
{
	import cydo.foundation.testing : drainNextTicks;

	enum catalog = `{"models":[
		{"id":"vision","capabilities":{"supports":{"vision":true}}},
		{"id":"text","capabilities":{"supports":{"vision":false}}},
		{"id":"unspecified","capabilities":{"supports":{}}}
	]}`;
	enum image = ContentBlock(type: "image", data: "aW1hZ2U=", media_type: "image/png");

	TestCopilotConnection connection;
	CopilotSession session;
	JsonRpcRequest models;
	bool resumed;

	this(string model, bool resume)
	{
		resumed = resume;
		connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		session = attachSession(server, 1, "image-session", resume ? "image-session" : null,
			"requested-model", "/work", SessionConfig.init);
		connection.acceptAuthentication();
		auto setup = connection.takeRequest(resume ? "session.resume" : "session.create");
		connection.respond(setup, response(model.length
			? `{"modelState":{"modelId":` ~ toJson(model) ~ "}}" : "{}"));
		if (resumed)
			session.handleEvent(historyTestEvent("session.resume", "image-session-resume"));
		drainNextTicks();
		models = connection.takeRequest("models.list");
		assert(models.params.toJson() == "{}");
		assert(session.inputState == InputState.starting
			&& session.imageInputCapability.kind == ImageInputCapability.Kind.unknown);
		assert(connection.sentMessages.length == 0);
	}

	static JsonRpcResponse response(string result = "{}")
	{
		JsonRpcResponse reply;
		reply.result = jsonParse!(typeof(reply.result))(result);
		return reply;
	}

	void finish()
	{
		connection.respond(models, response(catalog));
		drainNextTicks();
		if (resumed)
		{
			connection.respondPersistedEvents(connection.takeRequest("sessions.readPersistedEvents"));
			drainNextTicks();
		}
	}

	void event(string type, string id, string data, string parent, bool ephemeral = false)
	{
		auto event = historyTestEvent(type, id, data, ephemeral, parent);
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"image-session","event":`
			~ toJson(event) ~ "}}");
	}
}

@("Copilot takes image acceptance from the catalog and the bound model")
unittest
{
	foreach (resume; [false, true])
	foreach (model; ["vision", "text", "unspecified", "unmatched", ""])
	{
		auto test = TestCopilotImageSession(model, resume);
		test.finish();
		assert(test.session.inputState == InputState.ready);
		auto expected = model == "vision" ? null : model.length
			? "The current Copilot model (" ~ model ~ ") does not support image input"
			: "Copilot has not selected a model for this session yet";
		const capability = test.session.imageInputCapability;
		assert(capability.kind == (expected is null
			? ImageInputCapability.Kind.accepts : ImageInputCapability.Kind.refused));
		assert(capability.reason == expected);
	}
}

@("Copilot fails startup when the model catalog request fails")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = TestCopilotImageSession("vision", false);
	auto queued = new TestCopilotSubmissionOutcome(test.session.sendMessage(
		[TestCopilotImageSession.image], "startup-image"));
	JsonRpcResponse reply;
	reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "catalog unavailable");
	test.connection.respond(test.models, reply);
	drainNextTicksAndDueTimers();
	assert(!test.session.alive);
	assert(queued.acceptedCount == 0 && queued.rejectedCount == 1);
	assert(queued.rejectionMessage == "models.list error: catalog unavailable");
	assert(test.connection.sentMessages.length == 0);
}

@("Copilot sends an explicit empty prompt and blob for an image-only submission")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = TestCopilotImageSession("vision", false);
	test.finish();
	auto receipt = new TestCopilotSubmissionOutcome(test.session.sendMessage(
		[TestCopilotImageSession.image], "image-only"));
	auto request = test.connection.takeRequest("session.send");
	auto params = jsonParse!(JSONFragment[string])(request.params.toJson());
	assert(params["prompt"].json == `""`);
	assert(jsonParse!(string[string][])(params["attachments"].json) == [
		["type": "blob", "data": "aW1hZ2U=", "mimeType": "image/png"],
	]);
	test.connection.respond(request, test.response());
	drainNextTicks();
	assert(receipt.acceptedCount == 0 && receipt.rejectedCount == 0);
	test.event("user.message", "image-echo", `{"content":""}`, null);
	drainNextTicks();
	assert(receipt.acceptedCount == 1 && receipt.rejectedCount == 0);
}

@("Copilot refuses unsupported images at startup reconciliation and when ready")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (queuedDuringStartup; [false, true])
	{
		auto test = TestCopilotImageSession("text", false);
		if (!queuedDuringStartup)
			test.finish();
		Exception[] errors;
		auto receipt = test.session.sendMessage([TestCopilotImageSession.image],
			"unsupported-image");
		receipt.then((AgentSubmissionReceipt) { assert(false, "Image was accepted"); },
			(Exception error) { errors ~= error; }).ignoreResult();
		drainNextTicks();
		if (queuedDuringStartup)
		{
			assert(errors.length == 0 && test.connection.sentMessages.length == 0);
			test.finish();
		}
		assert(errors.length == 1 && cast(ImageInputRefused) errors[0]);
		assert(errors[0].msg == test.session.imageInputCapability.reason);
		assert(test.connection.sentMessages.length == 0);
	}
}

@("Copilot checks queued images against the model at dispatch")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = TestCopilotImageSession("vision", false);
	test.finish();
	test.session.sendMessage([ContentBlock("text", "first turn")], "first").ignoreResult();
	test.connection.respond(test.connection.takeRequest("session.send"), test.response());
	drainNextTicks();
	test.event("user.message", "first-echo", `{"content":"first turn"}`, null);
	assert(test.session.inputState == InputState.busy
		&& test.session.imageInputCapability.kind == ImageInputCapability.Kind.accepts);

	Exception refusal;
	test.session.sendMessage([TestCopilotImageSession.image], "queued-image").except((Exception error) { refusal = error; }).ignoreResult();
	auto next = new TestCopilotSubmissionOutcome(test.session.sendMessage(
		[ContentBlock("text", "following prompt")], "following"));
	test.event("session.model_change", "switch", `{"newModel":"text","previousModel":"vision","source":"user"}`,
		"first-echo");
	drainNextTicks();
	assert(refusal is null && test.connection.sentMessages.length == 0);
	test.event("session.idle", "idle", "{}", "switch", true);
	drainNextTicks();
	auto imageRefusal = cast(ImageInputRefused) refusal;
	assert(imageRefusal !is null);
	assert(imageRefusal.msg == test.session.imageInputCapability.reason);
	assert(imageRefusal.capability.refusingModel.get == "text");
	assert(test.session.imageInputCapability.refusingModel.get == "text");
	auto send = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(send.params.toJson()).prompt == "following prompt");
	assert(test.connection.sentMessages.length == 0);
	test.connection.respond(send, test.response());
	drainNextTicks();
	assert(next.acceptedCount == 0 && next.rejectedCount == 0);
	test.event("user.message", "following-echo", `{"content":"following prompt"}`, "switch");
	drainNextTicks();
	assert(next.acceptedCount == 1 && next.rejectedCount == 0);
}

@("Copilot history preserves image blobs and model changes")
unittest
{
	import cydo.protocol : SessionMetadataEvent;

	auto replay = (new CopilotAgent).createHistoryReplay();
	auto user = replay.translateHistoryLine(toJson(historyTestEvent("user.message", "image-echo", `{
		"content":"look",
		"attachments":[
			{"type":"blob","data":"aW1hZ2U=","mimeType":"image/png"},
			{"type":"blob","data":"dGV4dA==","mimeType":"text/plain"},
			{"type":"file","path":"/tmp/test.png","mimeType":"image/png"}
		]
	}`)), 1);
	assert(user.length == 1);
	assert(translatedEventAs!ItemStartedEvent(user[0].translated).content ==
		[ContentBlock("text", "look"), TestCopilotImageSession.image]);

	auto change = replay.translateHistoryLine(toJson(historyTestEvent("session.model_change",
		"switch", `{"newModel":"text","previousModel":"vision","source":"user"}`,
		false, "image-echo")), 2);
	assert(change.length == 1);
	assert(translatedEventAs!SessionMetadataEvent(change[0].translated).model == "text");
}

@("Copilot imports a correction before a queued prompt")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	enum sessionId = "correction";
	auto session = new CopilotSession(server, sessionId, "model", "/work", null, "CYDO");
	server.registerSession(sessionId, session);
	ItemStartedEvent[] rows;
	session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "item/started")
			rows ~= jsonParse!ItemStartedEvent(event.translated);
	};

	enum body = "The Bash call was interrupted.";
	enum framed = "[CYDO: Aborted tool call correction]\n\n" ~ body ~ "\n\n[/CYDO]";
	int fulfilled;
	session.correctAbortedToolCall(body).then(() { fulfilled++; },
		(Exception error) { assert(false, error.msg); }).ignoreResult();
	auto queued = new TestCopilotSubmissionOutcome(
		session.sendMessage([ContentBlock("text", "continue")], "continue-nonce"));

	assert(connection.sentMessages.length == 0);
	session.onSessionStarted("model", "/work");
	assert(connection.sentMessages.length == 1);
	auto request = connection.takeRequest("session.history.importConversation");
	auto params = jsonParse!(JSONFragment[string])(request.params.toJson());
	assert(jsonParse!string(params["sessionId"].json) == sessionId);
	auto events = jsonParse!(JSONFragment[])(params["events"].json);
	assert(events.length == 1);
	auto imported = jsonParse!(JSONFragment[string])(events[0].json);
	assert(jsonParse!string(imported["type"].json) == "user.message");
	auto data = jsonParse!(string[string])(imported["data"].json);
	assert(data == ["content": framed]);

	connection.receive((`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"correction","event":{"id":"imported","timestamp":"2026-07-24T00:00:01Z","type":"user.message","data":`
		~ imported["data"].json ~ `}}}`).idup);
	drainNextTicksAndDueTimers();
	assert(rows.length == 0);
	assert(fulfilled == 0 && queued.acceptedCount == 0 && queued.rejectedCount == 0);
	assert(connection.sentMessages.length == 0);

	JsonRpcResponse reply;
	reply.result = jsonParse!(typeof(reply.result))("null");
	connection.respond(request, reply);
	drainNextTicksAndDueTimers();
	assert(fulfilled == 1 && connection.sentMessages.length == 1);
	assert(rows.length == 1);
	assert(rows[0].item_type == "user_message" && rows[0].uuid == "imported" && rows[0].is_meta);
	assert(rows[0].content == [ContentBlock("text", framed)] && rows[0].correlation_id is null);
	auto send = connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(send.params.toJson()).prompt == "continue");
	auto accepted = TestCopilotEchoOrder.success();
	accepted.result = jsonParse!(typeof(accepted.result))(`{"messageId":"prompt-message"}`);
	connection.respond(send, accepted);
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"correction","event":{"id":"prompt","timestamp":"2026-07-24T00:00:02Z","type":"user.message","data":{"content":"continue","messageId":"prompt-message"}}}}`);
	drainNextTicksAndDueTimers();
	assert(queued.acceptedCount == 1 && queued.rejectedCount == 0);
	assert(rows.length == 2 && rows[1].uuid == "prompt" && !rows[1].is_meta);
	assert(rows[1].correlation_id == "continue-nonce" && connection.sentMessages.length == 0);
}

@("Copilot confirms corrections only after the reply and the native echo")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (replyFirst; [false, true])
	foreach (outcome; ["confirmed", "exit", "invalidated"])
	{
		auto test = new TestCopilotEchoOrder(false);
		test.reject();
		drainNextTicksAndDueTimers();

		size_t fulfilled, echoed;
		Exception rejected;
		test.session.onOutput = (row) {
			auto head = translatedEventHead(row.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				++echoed;
		};
		test.session.correctAbortedToolCall("Interrupted").then(
			() { ++fulfilled; }, (Exception error) { rejected = error; }).ignoreResult();
		auto request = test.connection.takeRequest("session.history.importConversation");
		auto content = test.session.ledger.correction.content;
		void reply()
		{
			JsonRpcResponse response;
			response.result = jsonParse!(typeof(response.result))("null");
			test.connection.respond(request, response);
		}
		void echo()
		{
			test.event("user.message", "correction-echo", toJson(["content": content]));
		}

		if (replyFirst)
			reply();
		else
			echo();
		drainNextTicksAndDueTimers();
		assert(!fulfilled && !echoed && rejected is null && !test.session.nativeUndoScopeBound);

		if (outcome == "exit")
		{
			test.confirmedExit(0);
			drainNextTicksAndDueTimers();
			assert(!fulfilled && rejected && rejected.msg == "Copilot session exited before delivering correction");
		}
		else
		{
			if (outcome == "invalidated")
			{
				test.session.invalidatePendingSubmittedMessages();
				drainNextTicksAndDueTimers();
				assert(!fulfilled && cast(SubmissionHistoryCancelled) rejected);
			}
			if (replyFirst)
				echo();
			else
				reply();
			drainNextTicksAndDueTimers();
			assert(test.session.ledger.correction is null);
			if (outcome == "confirmed")
				assert(fulfilled == 1 && rejected is null && echoed == 1 && test.session.nativeUndoScopeBound);
			else
				assert(!fulfilled && !echoed && !test.session.nativeUndoScopeBound);
		}
	}
}

@("A stale Copilot idle neither abandons tools nor dispatches a queued send")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder(false);
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"messageId":"a-sdk"}`);
	test.connection.respond(test.request, response);
	drainNextTicks();

	test.submit("B");
	test.idle("startup");
	assert(test.connection.sentMessages.length == 0);
	test.event("user.message", "a-echo", `{"content":"prompt","messageId":"a-sdk"}`);
	drainNextTicks();
	test.idle("a-echo");
	auto second = test.connection.takeRequest("session.send");
	response.result = jsonParse!(typeof(response.result))(`{"messageId":"b-sdk"}`);
	test.connection.respond(second, response);
	drainNextTicks();

	size_t abandoned;
	test.session.onToolCallsAbandoned = () { ++abandoned; };
	test.submit("C");
	test.event("session.usage_checkpoint", "between-runs");
	test.idle("a-echo");
	assert(abandoned == 0 && test.connection.sentMessages.length == 0);
	test.event("user.message", "b-echo", `{"content":"B","messageId":"b-sdk"}`);
	drainNextTicks();
	test.tool();
	assert(test.connection.sentMessages.length == 0);
	test.idle("a-echo");
	assert(abandoned == 0 && test.connection.sentMessages.length == 0);
	test.idle("native-answer");
	assert(abandoned == 1);
	auto third = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(third.params.toJson()).prompt == "C");
}

@("Copilot rejects a correction on RPC error or closed input")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (closeInput; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, "correction-error", "model", "/work");
		server.registerSession("correction-error", session);
		session.onSessionStarted("model", "/work");
		if (closeInput)
		{
			session.end(EndMode.terminate);
			drainNextTicksAndDueTimers();
		}
		string[] errors;
		session.correctAbortedToolCall("The Bash call was interrupted.").then(
			() { assert(false, "correction unexpectedly fulfilled"); },
			(Exception error) { errors ~= error.msg; }).ignoreResult();
		if (!closeInput)
		{
			assert(connection.sentMessages.length == 1);
			auto request = connection.takeRequest("session.history.importConversation");
			JsonRpcResponse reply;
			reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "import refused");
			connection.respond(request, reply);
		}
		drainNextTicksAndDueTimers();
		assert(errors == [closeInput ? "Copilot session input is closed" : "import refused"],
			toJson(errors));
		assert(connection.sentMessages.length == 0);
	}
}

@("Copilot preserves third-party MCP tool identity live and in history")
unittest
{
	enum start = `{"type":"tool.execution_start","id":"start","timestamp":"2026-07-24T00:00:01Z","data":{"toolCallId":"note-call","toolName":"fixture-note","mcpToolName":"note","mcpServerName":"fixture","arguments":{}}}`;

	void assertIdentity(TranslatedEvent[] rows)
	{
		auto tool = jsonParse!ItemStartedEvent(rows[0].translated);
		assert(tool.item_id == "note-call" && tool.item_type == "tool_use");
		assert(tool.name == "note" && tool.tool_source == "mcp" && tool.tool_server == "fixture");
	}

	auto live = CopilotHistoryCore(new CopilotAgentScopes);
	live.systemKeyword = "SYSTEM";
	live.feed(historyTestEvent("user.message", "u", `{"content":"prompt"}`));
	assertIdentity(live.feed(jsonParse!SdkEvent(start)));

	auto replay = (new CopilotAgent).createHistoryReplay();
	replay.translateHistoryLine(toJson(historyTestEvent("user.message", "u", `{"content":"prompt"}`)), 1);
	assertIdentity(replay.translateHistoryLine(start, 2));
}

@("Copilot preserves structured MCP failures live and in history")
unittest
{
	enum start = `{"type":"tool.execution_start","id":"start","timestamp":"2026-07-24T00:00:01Z","data":{"toolCallId":"bash-call","toolName":"cydo-Bash","mcpToolName":"Bash","mcpServerName":"cydo","arguments":{}}}`;
	enum complete = `{"type":"tool.execution_complete","id":"end","timestamp":"2026-07-24T00:00:02Z","data":{"toolCallId":"bash-call","success":false,"result":{"content":"permission denied","structuredContent":{"exitCode":126}}}}`;

	void assertFailure(TranslatedEvent[] events)
	{
		ItemResultEvent[] results;
		foreach (event; events)
			if (translatedEventHead(event.translated).type == "item/result")
				results ~= jsonParse!ItemResultEvent(event.translated);
		assert(results.length == 1);
		assert(results[0].item_id == "bash-call" && results[0].is_error);
		assert(jsonParse!(int[string])(results[0].tool_result.json) == ["exitCode": 126]);
	}

	auto test = new TestCopilotEchoOrder(false);
	auto session = test.session;
	test.connection.respond(test.request, test.success());
	import cydo.foundation.testing : drainNextTicks;
	drainNextTicks();
	test.echo();
	drainNextTicks();
	TranslatedEvent[] live;
	session.onOutput = (TranslatedEvent event) { live ~= event; };
	session.handleEvent(jsonParse!SdkEvent(start));
	session.handleEvent(jsonParse!SdkEvent(complete));
	assertFailure(live);

	auto replay = (new CopilotAgent).createHistoryReplay();
	replay.translateHistoryLine(toJson(historyTestEvent("user.message", "u", `{"content":"prompt"}`)), 1);
	auto started = replay.translateHistoryLine(start, 2);
	assert(started.length == 1);
	auto tool = jsonParse!ItemStartedEvent(started[0].translated);
	assert(tool.item_type == "tool_use" && tool.item_id == "bash-call");
	assert(tool.name == "Bash" && tool.tool_source == "mcp" && tool.tool_server == "cydo");
	assertFailure(replay.translateHistoryLine(complete, 2));
}

// An echo and following tool start in one batch retain their native order
// whether the SDK reply has been processed, queued, or is still outstanding.
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum ResponseTiming { processed, received, pending }
	foreach (timing; [ResponseTiming.processed, ResponseTiming.received, ResponseTiming.pending])
	{
		auto test = new TestCopilotEchoOrder;
		if (timing != ResponseTiming.pending)
			test.connection.respond(test.request, test.success());
		if (timing == ResponseTiming.processed)
			drainNextTicks();

		test.echo();
		test.tool();
		assert(test.order.length == 0, toJson(test.order));
		if (timing == ResponseTiming.pending)
			test.connection.respond(test.request, test.success());
		drainNextTicks();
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
	test.submit("prompt", "nonce");
	test.connection.respond(test.connection.takeRequest("session.send"), test.success());
	test.echo();
	test.tool();
	drainNextTicks();
	assert(test.order == ["accepted prompt", "user_message", "Answer"], toJson(test.order));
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

@("Copilot transport loss preserves starting until exit")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (started; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, !started, false);
		auto session = new CopilotSession(server, "input-state", "model", "/work");
		server.registerSession("input-state", session);
		if (started)
			session.onSessionStarted("model", "/work");
		InputState[] changes;
		bool ending, exited;
		session.onEnding = (EndingCause, string) { ending = true; };
		session.onExit = (int) { exited = true; };
		InputStateObserver readiness;
		readiness.bind(session.inputState, { changes ~= readiness.published; });
		session.onPublishedStateChanged = { readiness.update(session.inputState); };

		assert(session.inputState == (started ? InputState.ready : InputState.starting));
		connection.disconnect("transport EOF", DisconnectType.graceful);
		assert(session.alive && !exited && ending == started);
		assert(session.inputState == (started ? InputState.busy : InputState.starting));
		assert(changes == (started ? [InputState.busy] : []));
		server.confirmedExit(1);
		drainNextTicksAndDueTimers();
		assert(exited && changes == (started ? [InputState.busy] : []));
		assert(session.inputState == (started ? InputState.busy : InputState.starting));
	}
}

@("Copilot publishes startup, turn and idle input readiness")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	auto session = new CopilotSession(server, "input-state", "model", "/work");
	server.registerSession("input-state", session);
	InputState[] changes;
	bool resultPublished;
	session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "turn/result")
			resultPublished = true;
	};
	session.onToolCallsAbandoned = () {};
	session.onPublishedStateChanged = () {
		if (session.inputState == InputState.ready && changes.length)
			assert(resultPublished, "Copilot published ready before its turn result");
		changes ~= session.inputState;
	};

	assert(session.inputState == InputState.starting);
	session.onSessionStarted("model", "/work");
	assert(session.inputState == InputState.ready);
	session.sendMessage([ContentBlock("text", "ready prompt")]).ignoreResult();
	drainNextTicks();
	auto request = connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(request.params.toJson()).prompt == "ready prompt");
	assert(session.inputState == InputState.busy);

	connection.respond(request, TestCopilotEchoOrder.success());
	drainNextTicks();
	assert(session.inputState == InputState.busy);
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"input-state","event":`
		~ toJson(historyTestEvent("user.message", "echo", `{"content":"ready prompt"}`)) ~ "}}");
	session.handleEvent(historyTestEvent("assistant.turn_start", "native-turn"));
	drainNextTicks();
	assert(session.core.runOpen && !session.ledger.unresolvedDispatch && !session.output_.hasHeldOutput);
	assert(session.inputState == InputState.busy);
	assert(changes == [InputState.ready, InputState.busy]);
	session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true, "native-turn"));
	drainNextTicks();
	assert(session.inputState == InputState.ready);
	assert(changes == [InputState.ready, InputState.busy, InputState.ready]);
}

@("Copilot reports ready again after a rejected send")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	assert(test.session.inputState == InputState.busy);
	InputState[] changes;
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { changes ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };
	test.reject();
	drainNextTicks();
	assert(test.rejections == ["submission rejected"]);
	assert(test.session.inputState == InputState.ready && changes == [InputState.ready]);
}

@("Copilot stays busy after idle while the user echo holds output")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	InputState[] changes;
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { changes ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };
	test.echo();
	test.idle();
	assert(test.session.inputState == InputState.busy && changes.length == 0);

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.session.inputState == InputState.ready && changes == [InputState.ready]);
}

unittest // With no held output, idle send and idle notification send synchronously.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder; // The fixture takes A's request inline.
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	drainNextTicks();
	test.submit("B");
	assert(test.session.inputState == InputState.busy);
	assert(test.connection.sentMessages.length == 0);
	test.idle();
	assert(test.session.inputState == InputState.busy);
	auto second = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(second.params.toJson()).prompt == "B");
}

unittest // Submissions after a held result follow the already queued submission.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn(() {
		assert(test.session.inputState == InputState.busy, "A queued submission still needs to drain");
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
	assert(test.connection.sentMessages.length == 0);
	test.connection.respond(second, test.success());
	drainNextTicks();
	test.event("user.message", "echo-b", `{"content":"B"}`);
	drainNextTicks();
	test.idle("echo-b");
	auto third = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(third.params.toJson()).prompt == "C");
}

unittest // Abandonment follows the held durable stop and precedes the result.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder;
	test.observeTurn();
	test.session.onToolCallsAbandoned = () { test.order ~= "abandoned"; };
	test.echo();
	test.tool();
	test.event("assistant.message", "assistant", `{"content":""}`);
	test.event("assistant.turn_end", "end");
	test.idle();
	assert(test.order.length == 0, toJson(test.order));
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "tool_start", "turn_stop",
		"abandoned", "result"], toJson(test.order));
}

unittest // A queued send waits through an idle before the first echo.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCopilotEchoOrder;
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
			test.order ~= jsonParse!ItemStartedEvent(event.translated).correlation_id;
	};
	test.session.sendMessage([ContentBlock("text", "second prompt")], "second-nonce").then((AgentSubmissionReceipt) {
		test.order ~= "accepted second";
	}).ignoreResult();
	test.idle();
	assert(test.connection.sentMessages.length == 0);
	test.echo();
	assert(test.order.length == 0);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "nonce"], toJson(test.order));
	assert(test.connection.sentMessages.length == 0);
	test.idle("native");
	auto second = test.connection.takeRequest("session.send");
	test.connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"echo-order","event":{"id":"second","timestamp":"2026-07-24T00:00:02Z","type":"user.message","data":{"content":"second prompt"}}}}`);
	assert(test.order == ["accepted", "nonce"]);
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
	test.session.sendMessage([ContentBlock("text", "prompt")], "identical-second").then((AgentSubmissionReceipt) {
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
		assert(!test.session.hasDispatchedSubmission);
		assert(test.order.length == 0 && test.session.ledger.awaitingEchoCount == 0);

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
		drainNextTicks();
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
		if (transport)
		{
			test.connection.disconnect("submission EOF", DisconnectType.graceful);
			drainNextTicks();
			assert(test.order.length == 0, toJson(test.order));
			assert(test.rejections.length == 0, toJson(test.rejections));
		}
		test.server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		assert(test.order == ["exit"], toJson(test.order));
		assert(test.rejections.length == 1 && test.rejections[0].length > 0,
			toJson(test.rejections));
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto session = new CopilotSession(null, "session-123", "", ".");
	TranslatedEvent[] output;
	session.onOutput = (event) { output ~= event; };
	auto internalSubmission = new Submission("[SYSTEM: internal]", null, false);
	auto ordinarySubmission = new Submission("ordinary", "nonce-1", false);
	internalSubmission.promise.ignoreResult();
	ordinarySubmission.promise.ignoreResult();
	session.ledger.enqueue(internalSubmission);
	session.ledger.dispatchHead();
	session.ledger.reply(internalSubmission, "internal-message");

	SdkEvent internal;
	internal.timestamp = "2026-03-30T14:29:14.993Z";
	internal.id = "native-system-1";
	internal.type = "user.message";
	internal.data = jsonParse!(typeof(internal.data))(`{"content":"[SYSTEM: internal]","messageId":"internal-message"}`);
	session.handleEvent(internal);
	drainNextTicks();
	assert(output.length == 1);
	const internalRow = jsonParse!ItemStartedEvent(output[0].translated);
	assert(internalRow.uuid == "native-system-1" && !internalRow.correlation_id.length);

	session.handleEvent(historyTestEvent("session.idle", "system-idle", "{}", true, internal.id));
	session.ledger.enqueue(ordinarySubmission);
	session.ledger.dispatchHead();
	session.ledger.reply(ordinarySubmission, "ordinary-message");

	SdkEvent user;
	user.timestamp = "2026-03-30T14:29:14.993Z";
	user.id = "native-user-1";
	user.type = "user.message";
	user.data = jsonParse!(typeof(user.data))(`{"content":"ordinary","messageId":"ordinary-message"}`);
	session.handleEvent(user);
	drainNextTicks();
	assert(output.length == 3 && translatedEventHead(output[1].translated).type == "turn/result");
	const userRow = jsonParse!ItemStartedEvent(output[2].translated);
	assert(userRow.uuid == "native-user-1" && userRow.correlation_id == "nonce-1");

	SdkEvent start;
	start.timestamp = "2026-03-30T14:29:14.993Z";
	start.id = "native-turn-start-1";
	start.type = "assistant.turn_start";
	start.data = jsonParse!(typeof(start.data))(`{}`);
	session.handleEvent(start);
	drainNextTicks();
	assert(output.length == 4);
	assert(translatedEventHead(output[3].translated).type == "turn/working");
	auto rawStart = jsonParse!SdkEvent(output[3].raw);
	assert(rawStart.type == "assistant.turn_start");
	assert(rawStart.id == start.id);
	assert(rawStart.timestamp == start.timestamp);
	SdkEvent message;
	message.timestamp = "2026-03-30T14:29:14.993Z";
	message.id = "native-assistant-1";
	message.type = "assistant.message";
	message.data = jsonParse!(typeof(message.data))(`{"messageId":"m","content":"durable reply"}`);
	session.handleEvent(message);
	SdkEvent end;
	end.timestamp = "2026-03-30T14:29:14.993Z";
	end.type = "assistant.turn_end";
	end.id = "native-turn-end-1";
	end.data = jsonParse!(typeof(end.data))(`{}`);
	session.handleEvent(end);
	assert(output.length == 7);
	auto stop = jsonParse!TurnStopEvent(output[$ - 1].translated);
	assert(stop.type == "turn/stop" && stop.uuid == "native-assistant-1");
	auto liveBoundary = jsonParse!ItemStartedEvent(output[2].translated).history_boundary;
	assert(liveBoundary == HistoryBoundary(user.id, HistoryBoundaryKind.user));
	assert(!stop.history_boundary.anchor.length);
	session.handleEvent(historyTestEvent("session.idle", "idle", "{}", true, end.id));
	assert(output[$ - 1].turnBoundary == HistoryBoundary("through:" ~ end.id, HistoryBoundaryKind.agent_turn));
}

@("Copilot completes a mode-switch interrupt when abort arrives late")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	// Copilot 1.0.123 can deliver the durable abort after assistant.idle,
	// even though the native parent chain places it before assistant.turn_end.
	foreach (lateAbort; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto owner = makeTestSdkProcess(connection);
		enum sessionId = "mode-switch";
		auto session = new CopilotSession(owner, sessionId, "model", "/work");
		owner.registerSession(sessionId, session);
		session.onSessionStarted("model", "/work");

		TurnEndReason[] reasons;
		string[] cleanup;
		size_t abandonments;
		bool publishedIdle = session.nativeHistoryBoundaryIdle;
		session.onHistoryAdmissionChanged = { publishedIdle = session.nativeHistoryBoundaryIdle; };
		session.onToolCallsAbandoned = () { ++abandonments; };
		session.onOutput = (row) {
			const head = translatedEventHead(row.translated);
			if (head.type == "turn/result")
			{
				assert(publishedIdle && session.nativeHistoryBoundaryIdle);
				reasons ~= jsonParse!TurnResultEvent(row.translated).end_reason;
			}
			if (head.type == "item/completed" || head.type == "item/result")
			{
				assert(reasons.length == 0, "Tool cleanup must precede the interrupted turn result");
				assert(head.item_id == "switch");
				if (head.type == "item/completed")
					assert(jsonParse!ItemCompletedEvent(row.translated).is_error);
				else
					assert(jsonParse!ItemResultEvent(row.translated).is_error);
				cleanup ~= head.type;
			}
		};
		void event(string type, string id, string data, bool ephemeral, string parent)
		{
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":`
				~ `{"sessionId":"mode-switch","event":`
				~ toJson(historyTestEvent(type, id, data, ephemeral, parent)) ~ `}}`);
			drainNextTicksAndDueTimers();
		}
		auto submitted = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "Switch to plan")]));
		connection.respond(connection.takeRequest("session.send"),
			TestCopilotImageSession.response(`{"messageId":"prompt-message"}`));
		drainNextTicksAndDueTimers();
		event("user.message", "prompt",
			`{"content":"Switch to plan","messageId":"prompt-message"}`, false, null);
		assert(submitted.acceptedCount == 1);
		event("assistant.turn_start", "start", `{"turnId":"0"}`, false, "prompt");
		event("tool.execution_start", "tool",
			`{"toolCallId":"switch","toolName":"cydo-SwitchMode","arguments":{"continuation":"plan"}}`,
			false, "start");
		session.interrupt();
		auto request = connection.takeRequest("session.abort");
		JsonRpcResponse reply;
		reply.result = jsonParse!(typeof(reply.result))(`{"success":true}`);

		void deliverAbort()
		{
			event("abort", "abort", `{"reason":"user_initiated"}`, false, "tool");
			event("session.info", "cancelled",
				`{"infoType":"cancellation","message":"Operation cancelled by user"}`, true, "abort");
			event("pending_messages.modified", "abort-pending", "{}", true, "abort");
		}

		if (!lateAbort)
			deliverAbort();
		event("agent.interrupted", "interrupted",
			`{"activity":"tool_call","turn":0,"toolCallIds":["switch"],"toolNames":["cydo-SwitchMode"]}`,
			true, "abort");
		event("assistant.turn_end", "end", `{"turnId":"0"}`, false, "abort");
		event("session.background_tasks_changed", "background", "{}", true, "end");
		connection.respond(connection.takeRequest("session.tasks.list"),
			TestCopilotImageSession.response(`{"tasks":[]}`));
		if (!lateAbort)
			connection.respond(request, reply);
		event("pending_messages.modified", "pending", "{}", true, "end");
		event("session.usage_checkpoint", "checkpoint", "{}", false, "end");
		event("assistant.idle", "assistant-idle", `{"aborted":true}`, true, "checkpoint");
		if (lateAbort)
		{
			deliverAbort();
			connection.respond(request, reply);
		}
		event("session.idle", "session-idle", `{"aborted":true,"mode":"interactive"}`,
			true, "checkpoint");

		assert(reasons == [TurnEndReason.interrupted],
			(lateAbort ? "Late abort" : "In-order abort")
			~ ": expected one interrupted turn result, got " ~ toJson(reasons));
		assert(cleanup == ["item/completed", "item/result"]);
		assert(abandonments == 1 && !session.core.runOpen);
		auto contextRequest = connection.takeRequest("session.metadata.contextInfo");
		connection.respond(contextRequest, TestCopilotImageSession.response(`{"contextInfo":null}`));
		drainNextTicksAndDueTimers();

		event("session.idle", "duplicate-while-closed", "{}", true, "checkpoint");
		assert(reasons == [TurnEndReason.interrupted]);
		assert(abandonments == 1 && !session.core.runOpen);
		assert(connection.contextInfoRequests.length == 0);

		auto following = new TestCopilotSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "Continue")]));
		connection.respond(connection.takeRequest("session.send"),
			TestCopilotImageSession.response(`{"messageId":"following-message"}`));
		drainNextTicksAndDueTimers();
		event("user.message", "following-prompt",
			`{"content":"Continue","messageId":"following-message"}`, false, "checkpoint");
		assert(following.acceptedCount == 1);
		event("assistant.turn_start", "following-start", `{"turnId":"1"}`, false, "following-prompt");

		foreach (parent; ["checkpoint", "abort"])
		{
			event("session.idle", "stale-idle-" ~ parent, "{}", true, parent);
			assert(reasons == [TurnEndReason.interrupted], "Unexpected turn result for idle naming " ~ parent);
			assert(abandonments == 1 && session.core.runOpen);
			assert(connection.contextInfoRequests.length == 0);
		}
		event("session.idle", "following-idle", "{}", true, "following-start");
		assert(reasons == [TurnEndReason.interrupted, TurnEndReason.unspecified]);
		assert(!session.core.runOpen);
	}
}

@("Copilot reports an interrupted idle result only for the aborted turn")
unittest
{
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = "SYSTEM";
	TurnEndReason[] reasons;
	void append(TranslatedEvent[] rows)
	{
		foreach (row; rows)
			if (translatedEventHead(row.translated).type == "turn/result")
				reasons ~= jsonParse!TurnResultEvent(row.translated).end_reason;
	}
	void durable(string type, string id, string data = "{}")
	{
		append(core.feed(historyTestEvent(type, id, data)));
	}
	void idle(string id, string parent)
	{
		append(core.endRun(historyTestEvent("session.idle", id, "{}", true, parent)));
	}
	durable("user.message", "aborted-prompt", `{"content":"First"}`);
	durable("assistant.turn_start", "aborted-turn");
	durable("abort", "abort");
	idle("aborted-idle", "abort");
	durable("user.message", "following-prompt", `{"content":"Second"}`);
	durable("assistant.turn_start", "following-turn");
	idle("following-idle", "following-turn");
	assert(reasons == [TurnEndReason.interrupted, TurnEndReason.unspecified]);
}

@("Copilot settles unfinished root and nested tools on run closure")
unittest
{
	auto events = [
		historyTestEvent("user.message", "user", `{"content":"prompt"}`),
		historyTestEvent("assistant.turn_start", "begin"),
		historyTestEvent("tool.execution_start", "root-start", `{"toolCallId":"root"}`),
		historyTestAgentEvent("agent", "subagent.started", "agent-start", `{"toolCallId":"root"}`),
		historyTestAgentEvent("agent", "tool.execution_start", "nested-start", `{"toolCallId":"nested"}`),
		historyTestEvent("abort", "abort"),
		historyTestEvent("assistant.turn_end", "end"),
	];
	auto idle = historyTestEvent("session.idle", "idle", "{}", true, "end");
	CopilotHistoryCore openRun()
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		foreach (event; events)
			core.feed(event);
		return core;
	}
	void checkTools(TranslatedEvent[] rows)
	{
		assert(rows.length == 4);
		size_t index;
		foreach (id; ["root", "nested"])
		{
			auto completion = jsonParse!ItemCompletedEvent(rows[index++].translated);
			assert(completion.type == "item/completed" && completion.item_id == id && completion.is_error);
			auto result = jsonParse!ItemResultEvent(rows[index++].translated);
			assert(result.type == "item/result" && result.item_id == id && result.is_error && result.content.json == `""`);
		}
	}
	auto live = openRun();
	auto replay = openRun();
	foreach (rows; [live.endRun(idle), replay.finish()])
	{
		assert(rows.length == 5);
		assert(translatedEventHead(rows[$ - 1].translated).type == "turn/result");
		checkTools(rows[0 .. $ - 1]);
	}
	auto interrupted = openRun();
	checkTools(interrupted.interruptRun());
}

@("Copilot replay emits only user boundaries matching the configured framing")
unittest
{
	import cydo.protocol : TurnResultEvent;
	foreach (keyword; ["SYSTEM", "CYDO"])
	{
		auto agent = new CopilotAgent;
		agent.setSystemKeyword(keyword);
		auto replay = agent.createHistoryReplay();
		auto hidden = replay.translateHistoryLine(
			`{"type":"user.message","id":"context","data":{"content":"[` ~ keyword ~ `: bootstrap"}}`, 1);
		assert(jsonParse!ItemStartedEvent(hidden[0].translated).history_boundary.anchor is null);
		auto visible = replay.translateHistoryLine(
			`{"type":"user.message","id":"prompt","data":{"content":"[`
				~ (keyword == "SYSTEM" ? "CYDO" : "SYSTEM") ~ `: bootstrap"}}`, 2);
		assert(visible.length == 2 && jsonParse!TurnResultEvent(visible[0].translated).type == "turn/result");
		assert(jsonParse!ItemStartedEvent(visible[1].translated).history_boundary
			== HistoryBoundary("prompt", HistoryBoundaryKind.user));

		auto notice = replay.translateHistoryLine(`{"type":"user.message","id":"notice","data":{"content":`
			~ toJson(wrapKnownSystemMessage(keyword, KnownSystemMessageKind.waitEnded, "body")) ~ `}}`, 3);
		assert(jsonParse!ItemStartedEvent(notice[$ - 1].translated).history_boundary == HistoryBoundary.init);
		auto byUser = replay.translateHistoryLine(`{"type":"user.message","id":"by-user","data":{"content":`
			~ toJson(wrapKnownSystemMessage(keyword, KnownSystemMessageKind.waitEndedByUser, "body")) ~ `}}`, 4);
		assert(jsonParse!ItemStartedEvent(byUser[$ - 1].translated).history_boundary
			== HistoryBoundary("by-user", HistoryBoundaryKind.user));
		auto byMessage = replay.translateHistoryLine(`{"type":"user.message","id":"by-message","data":{"content":`
			~ toJson(wrapKnownSystemMessage(keyword, KnownSystemMessageKind.waitEndedByMessage, "body")) ~ `}}`, 5);
		assert(jsonParse!ItemStartedEvent(byMessage[$ - 1].translated).history_boundary == HistoryBoundary.init);
	}
}

// ---- Session create/resume param structs ----

private enum nativeSubagentTools = ["task", "read_agent", "write_agent", "list_agents"];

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
	@JSONOptional string[] excludedTools;
	@JSONOptional JSONFragment mcpServers;
	@JSONOptional JSONFragment systemMessage;
}

private struct SessionResumeParams
{
	string sessionId;
	@JSONOptional string model;
	bool streaming;
	bool requestPermission;
	@JSONOptional string[] excludedTools;
	@JSONOptional JSONFragment mcpServers;
	@JSONOptional JSONFragment systemMessage;
}

/// Build JSON params string for session.create.
string buildSessionCreateParams(string sessionId, string model, string workDir,
	SessionConfig config, string configDir = null, JSONFragment mcpServers = JSONFragment.init)
{
	SessionCreateParams p;
	p.configDir         = configDir;
	p.sessionId         = sessionId;
	p.model             = model;
	p.clientName        = "cydo";
	p.workingDirectory  = workDir;
	p.streaming         = true;
	p.requestPermission = true;
	p.mcpServers        = mcpServers;
	if (!config.allowNativeSubagents)
		p.excludedTools = nativeSubagentTools;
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
string buildSessionResumeParams(string sessionId, string model, SessionConfig config, JSONFragment mcpServers)
{
	SessionResumeParams p;
	p.sessionId         = sessionId;
	p.model             = model;
	p.streaming         = true;
	p.requestPermission = true;
	p.mcpServers        = mcpServers;
	if (!config.allowNativeSubagents)
		p.excludedTools = nativeSubagentTools;
	if (config.appendSystemPrompt.length > 0)
	{
		SystemMessageParam sm;
		sm.mode    = "append";
		sm.content = config.appendSystemPrompt;
		p.systemMessage = JSONFragment(toJson(sm));
	}
	return toJson(p);
}

@("Copilot excludes native subagent tools on create and resume unless enabled")
unittest
{
	import std.algorithm.sorting : sort;
	import std.json : parseJSON;

	foreach (allow; [false, true])
	{
		auto config = SessionConfig(allowNativeSubagents: allow);
		auto create = buildSessionCreateParams("session", "model", "/work", config);
		auto resume_ = buildSessionResumeParams("session", "model", config, JSONFragment.init);
		foreach (payload; [create, resume_])
		{
			auto params = parseJSON(payload).object;
			auto exclusions = "excludedTools" in params;
			assert((exclusions is null) == allow, payload);
			if (!allow)
			{
				string[] names;
				foreach (tool; exclusions.array)
					names ~= tool.str;
				assert(names.sort().release == ["list_agents", "read_agent", "task", "write_agent"], payload);
			}
		}
	}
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

unittest
{
	auto session = new CopilotSession(null, "client-generated-id",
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

	auto lateSession = new CopilotSession(null, "late-id", "test-model",
		"/test/workdir");
	lateSession.onSessionStarted("test-model", "/test/workdir", true);
	string delivered;
	lateSession.onNativeSessionStarted = (string sessionId) { delivered = sessionId; };
	assert(delivered == "late-id");
	delivered = null;
	lateSession.onNativeSessionPersisted = (id) { delivered = id; };
	assert(delivered == "late-id");
}

private JSONFragment buildCopilotMcpServers(int tid, SessionConfig config)
{
	import std.array : join;

	if (config.mcpSocketPath.length == 0)
		return JSONFragment.init;
	enforce(cydoBinaryPath.length > 0, "CyDo MCP requires the CyDo binary path");
	return JSONFragment(toJson(CopilotMcpConfigServers(CopilotMcpConfigServer(
		cydoBinaryPath, ["mcp-server"], CopilotMcpConfigEnv(
			to!string(tid), config.mcpSocketPath, toJson(config.toolPlaceholders),
			config.includeTools.join(","))))));
}

/// Extract plain text from a tool result JSONFragment.
/// Handles both plain JSON strings and objects with a "content" or
/// "detailedContent" field (e.g. bash tool results from Copilot SDK).
// A disconnect during the SDK handshake fails startup and prevents further RPCs.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, true, false);
	connection.takeRequest("ping");
	auto session = new CopilotSession(server, "sdk-eof", "model", "/work");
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
		"ping error before EOF", "unsupported version before EOF",
		"malformed version", "malformed version before EOF"])
	{
		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.warning);
		stdThreadLocalLog = log;
		auto connection = new TestCopilotConnection;
		auto agent = new CopilotAgent;
		auto sdk = agent.sharedSdkServer_ = makeTestSdkProcess(connection, true, false);
		auto ping = connection.takeRequest("ping");
		auto session = new CopilotSession(sdk, "starting", "model", "/work");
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
		auto taskLease = testLaunch(executable: "/dev/null");
		auto launch = taskLease.launch;
		scope (exit) taskLease.release();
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
			diagnostic = "Copilot CLI speaks SDK protocol 3; CyDo requires protocol 4 (Copilot CLI 1.0.123 or newer)";
			JsonRpcResponse unsupported;
			unsupported.result = jsonParse!(typeof(unsupported.result))(
				`{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":3}`);
			connection.respond(ping, unsupported);
		}
		if (ending == "malformed version" || ending == "malformed version before EOF")
		{
			diagnostic = "Can't parse int from boolean";
			JsonRpcResponse malformed;
			malformed.result = jsonParse!(typeof(malformed.result))(
				`{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":true}`);
			connection.respond(ping, malformed);
		}
		if (ending != "ping error" && ending != "malformed version")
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
			"model", "/work", SessionConfig.init);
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
			"model", "/work", SessionConfig.init);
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
		auto session = new CopilotSession(server, "send-after-exit", "model", "/work");
		server.registerSession("send-after-exit", session);
		session.onSessionStarted("model", "/work");
		int[] exits;
		string[] order;
		session.onExit = (int status) {
			exits ~= status;
			order ~= "exit";
		};
		session.sendMessage([ContentBlock("text", "submitted")], "submitted")
			.then((AgentSubmissionReceipt) { assert(false, "An SDK reply alone accepted the send"); },
				(Exception e) {
					assert(invalidatesHistory == (cast(SubmissionHistoryCancelled) e !is null), e.msg);
					order ~= invalidatesHistory ? "cancelled" : "rejected";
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
		assert(order == (invalidatesHistory ? ["cancelled", "exit"] : ["exit", "rejected"]));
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
	auto taskLease = testLaunch(profile: NativeHistoryProfile(AgentDriver.copilot, root),
		executable: "/dev/null");
	auto launch = taskLease.launch;
	scope (exit) taskLease.release();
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
		`{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}`);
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
		assert("mcpServers" !in jsonParse!(JSONFragment[string])(create.params.toJson()));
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
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"one-shot","event":{"id":"idle","timestamp":"2026-03-30T14:29:14.993Z","type":"session.idle","ephemeral":true,"parentId":"startup","data":{}}}}`);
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
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"one-shot","event":{"id":"idle","timestamp":"2026-03-30T14:29:14.993Z","type":"session.idle","ephemeral":true,"parentId":"startup","data":{}}}}`);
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
		onNextTick(socketManager, () { test.idle(); });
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

unittest // An idle notification after the reply still precedes the follow-up.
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
	auto server = new SdkProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c",
		"trap 'exit 42' TERM; echo ready >&2; while IFS= read -r line; do :; done; exit 4"]),
		null, null, "copilot");
	auto session = new CopilotSession(server, sessionId, "model", "/work");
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
	auto server = new SdkProcess(SpawnInvocation.wrappedForTest([], [executable]), null, null, "copilot");
	auto session = new CopilotSession(server, sessionId, "model", "/work");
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
	auto server = new SdkProcess(SpawnInvocation.wrappedForTest([], ["/bin/cat"]), null, null, "copilot");
	auto failing = new CopilotSession(server, sessionId, "model", "/work");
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
	auto replay = (new CopilotAgent).createHistoryReplay();
	enum prompt = `{"type":"user.message","id":"prompt","data":{"content":"hello"}}`;
	foreach (line; ["", `"user.message"`, prompt ~ " garbage"])
		assert(replay.translateHistoryLine(line, 1).length == 0, toJson(line));
	auto translated = replay.translateHistoryLine(prompt, 1);
	assert(jsonParse!ItemStartedEvent(translated[0].translated).history_boundary
		== HistoryBoundary("prompt", HistoryBoundaryKind.user));
}

@("Copilot tool starts preserve arguments and emit a delta for nonempty objects and non-objects")
unittest
{
	foreach (arguments; [`{"path":"README.md"}`, `[]`, `"{broken"`, `null`])
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		core.feed(historyTestEvent("user.message", "u", `{"content":"prompt"}`));

		SdkEvent event;
		event.type = "tool.execution_start";
		event.timestamp = "2026-03-30T14:29:14.993Z";
		event.data = jsonParse!(typeof(event.data))(
			`{"toolCallId":"call","toolName":"read","arguments":` ~ arguments ~ "}");
		auto output = core.feed(event);

		assert(output.length == 2, arguments);
		auto started = jsonParse!ItemStartedEvent(output[0].translated);
		assert(started.type == "item/started" && started.item_type == "tool_use");
		assert(started.item_id == "call" && started.input.json == arguments);
		auto delta = jsonParse!ItemDeltaEvent(output[1].translated);
		assert(delta.type == "item/delta" && delta.delta_type == "input_json_delta");
		assert(delta.item_id == started.item_id && delta.content == arguments);
	}
}

@("Copilot rejects a root item before the root user message")
unittest
{
	foreach (agent; ["", "child"])
		foreach (event; [
			historyTestEvent("assistant.message", "message", `{"messageId":"m","content":"late"}`),
			historyTestEvent("assistant.reasoning", "reasoning", `{"reasoningId":"r","content":"late"}`),
			historyTestEvent("tool.execution_start", "tool",
				`{"toolCallId":"call","toolName":"read","arguments":{}}`),
			historyTestEvent("assistant.turn_start", "start"),
		])
		{
			if (agent.length && event.type == "assistant.turn_start")
				continue; // It opens a subagent's run.
			event.agentId = agent;
			auto core = CopilotHistoryCore(new CopilotAgentScopes, agent);
			auto rows = core.feed(event);
			assert(rows.length == 1 && rows[0].raw == toJson(event) && !core.runOpen);
			assert(translatedEventHead(rows[0].translated).type == "agent/unrecognized");
		}
}

@("Copilot served history loads an item outside a run")
unittest
{
	auto event = historyTestEvent("assistant.message", "message", `{"messageId":"m","content":"late"}`);
	auto rows = (new CopilotAgent).translatePersistedHistory([event], null).events;
	assert(rows.length == 1 && rows[0].raw == toJson(event));
	assert(translatedEventHead(rows[0].translated).type == "agent/unrecognized");
}

@("Copilot survives owner events delivered after the idle that ends their run")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false);
	string[] types;
	test.session.onOutput = (row) { types ~= translatedEventHead(row.translated).type; };
	test.connection.respond(test.request, test.success());
	drainNextTicksAndDueTimers();
	void feed(string type, string id, string parent, string data = "{}", bool ephemeral = false)
	{
		test.session.handleEvent(historyTestEvent(type, id, data, ephemeral, parent));
		drainNextTicksAndDueTimers();
	}
	test.echo("prompt");
	feed("assistant.turn_start", "start", "prompt");
	types = null;
	feed("session.idle", "idle", "end", "{}", true);
	assert(types == ["turn/result"] && !test.session.core.runOpen);
	types = null;
	feed("assistant.turn_start", "start2", "start");
	feed("assistant.message_delta", "delta", "start2", `{"messageId":"m","deltaContent":"late"}`, true);
	feed("assistant.message", "message", "start2", `{"messageId":"m","content":"late"}`);
	feed("tool.execution_start", "tool", "message", `{"toolCallId":"call","toolName":"read","arguments":{}}`);
	assert(types == ["agent/unrecognized", "agent/unrecognized", "agent/unrecognized", "agent/unrecognized"],
		types.to!string);
	types = null;
	feed("tool.execution_complete", "done", "tool", `{"toolCallId":"call","success":true}`);
	feed("abort", "abort", "done");
	feed("assistant.turn_end", "end", "abort");
	assert(types.length == 0 && !test.session.core.runOpen, types.to!string);
	test.submit("prompt", "nonce");
	test.connection.respond(test.connection.takeRequest("session.send"), test.success());
	test.echo("prompt2");
	drainNextTicksAndDueTimers();
	feed("assistant.turn_start", "start3", "prompt2");
	feed("assistant.message", "message2", "start3", `{"messageId":"m2","content":"reply"}`);
	feed("assistant.turn_end", "end3", "message2");
	assert(test.session.core.runOpen);
	types = null;
	feed("session.idle", "idle2", "end3", "{}", true);
	assert(types == ["turn/result"] && !test.session.core.runOpen, types.to!string);
}

@("Copilot rejects idles from every earlier run")
unittest
{
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = "SYSTEM";
	string last = "startup";
	string[] ends;
	foreach (run; 0 .. 4)
	{
		const n = run.to!string;
		core.feed(historyTestEvent("user.message", "prompt" ~ n, `{"content":"Prompt"}`, false, last));
		foreach (end; ends ~ last)
			assert(!core.ownsIdle(historyTestEvent("session.idle", "stale", "{}", true, end)), end);
		core.feed(historyTestEvent("assistant.turn_start", "start" ~ n, "{}", false, "prompt" ~ n));
		last = "end" ~ n;
		core.feed(historyTestEvent("assistant.turn_end", last, "{}", false, "start" ~ n));
		ends ~= last;
		assert(core.endRun(historyTestEvent("session.idle", "idle" ~ n, "{}", true, last)).length == 1);
	}
}

@("Copilot rejects an idle naming an undelivered event that the tip descends from")
unittest
{
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = "SYSTEM";
	core.feed(historyTestEvent("user.message", "prompt", `{"content":"Prompt"}`));
	core.feed(historyTestEvent("assistant.turn_start", "start", "{}", false, "prompt"));
	core.feed(historyTestEvent("assistant.turn_end", "end", "{}", false, "missing"));
	assert(!core.ownsIdle(historyTestEvent("session.idle", "stale", "{}", true, "missing")));
	assert(core.ownsIdle(historyTestEvent("session.idle", "idle", "{}", true, "end")));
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

@("Copilot served history uses the top-level event type regardless of spacing")
unittest
{
	auto replay = (new CopilotAgent).createHistoryReplay();
	auto user = replay.translateHistoryLine(`{"type" : "user.message","id":"prompt","data":{"content":"prompt"}}`, 1);
	assert(jsonParse!ItemStartedEvent(user[0].translated).history_boundary.anchor == "prompt");
	auto reply = replay.translateHistoryLine(`{"type" : "assistant.message","id":"reply","data":{"messageId":"m","content":"hello"}}`, 2);
	assert(jsonParse!ItemStartedEvent(reply[0].translated).item_type == "text");
	auto start = replay.translateHistoryLine(`{"data":{"type":"user.message"},"type":"session.start","id":"start"}`, 3);
	assert(translatedEventHead(start[0].translated).type == "session/init");
}

@("Copilot rejects file-backed history hooks")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto agent = new CopilotAgent;
	NativeHistoryProfile profile;
	assertThrown!AssertError(agent.historyPath("session", profile));
	assertThrown!AssertError(agent.registerHistoryPath("session", "file", profile));
	assertThrown!AssertError(agent.createHistoryForkDestination("session", "file", profile));
	assertThrown!AssertError(agent.rewriteSessionId("line", "old", "new"));
	assertThrown!AssertError(agent.inactiveHistoryLines("line"));
	assertThrown!AssertError(agent.extractPersistedHistoryBoundaries("line"));
	assertThrown!AssertError(agent.historyLinesDependentOn("line", (int) => false));
	assertThrown!AssertError(agent.forkIdMatchesLine("line", 1, "id"));
	assertThrown!AssertError(agent.historyRecordIdMatchesLine("line", 1, "id"));
	assertThrown!AssertError(agent.isForkableLine("line"));
	assertThrown!AssertError(agent.isHistoryPrompt("line"));
	assertThrown!AssertError(agent.workRecordTime("line"));
}

@("Copilot tool starts suppress input delta for empty objects")
unittest
{
	foreach (arguments; ["{}", "{ }", "{\n}"])
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		core.feed(historyTestEvent("user.message", "u", `{"content":"prompt"}`));
		auto output = core.feed(historyTestEvent("tool.execution_start", "start",
			`{"toolCallId":"call","toolName":"read","arguments":` ~ arguments ~ "}"));
		assert(output.length == 1);
		assert(jsonParse!ItemStartedEvent(output[0].translated).item_id == "call");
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
		auto session = new CopilotSession(server, sessionId, "model", "/work");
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
	server = new SdkProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SCRIPT
trap 'touch "$1"; exit 42' TERM
IFS= read -r ping || exit 1
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
while ! test -f "$4"; do :; done
exec 0<&-
echo "writer closed" >&2
while ! test -f "$3"; do sleep 0.05; done
printf x > "$2"
SCRIPT", "writer-loss", termMarker, handshake.ackPath, release, ready]), null, null, null);
	server.onReady({ write(ready, ""); }, (Exception e) { assert(handshake.fired(), e.msg); });
	auto session = new CopilotSession(server, "broken-pipe", "test-model", "/test");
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
		auto session = new CopilotSession(server, "late-echo", "model", "/work");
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
			auto event = historyTestEvent(eventType, to!string(++eventId), data,
				eventType == "session.idle", "startup");
			connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"late-echo","event":`
				~ toJson(event) ~ "}}");
		}
		JsonRpcResponse accepted;
		accepted.result = jsonParse!(typeof(accepted.result))("{}");

		auto a = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "A")]));
		connection.respond(connection.takeRequest("session.send"), accepted);
		drainNextTicksAndDueTimers();
		sdkEvent("user.message", `{"content":"A"}`);
		drainNextTicksAndDueTimers();
		session.handleEvent(historyTestEvent("session.idle", "idle-a", "{}", true, to!string(eventId)));
		auto b = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "B")]));
		auto request = connection.takeRequest("session.send");
		auto c = new TestCopilotSubmissionOutcome(session.sendMessage([ContentBlock("text", "C")]));

		session.end(EndMode.finishTurn);
		connection.takeRequest("session.abort");
		drainNextTicksAndDueTimers();
		assert(a.acceptedCount == 1 && b.acceptedCount == 0 && b.rejectedCount == 0);
		assert(c.rejectedCount == 1 && session.ledger.awaitingEchoCount == 1);
		if (outcome == Outcome.accepted)
		{
			connection.respond(request, accepted);
			drainNextTicksAndDueTimers();
			sdkEvent("user.message", `{"content":"B"}`);
			drainNextTicksAndDueTimers();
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
		assert(session.ledger.awaitingEchoCount == 0);
	}
}

@("Copilot translates session warnings identically live and in history")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	enum warning = `{"type":"session.warning","id":"warning-id","timestamp":"2026-07-24T00:00:00Z",`
		~ `"data":{"warningType":"context_limit","message":"Review *settings*\n[details]"}}`;

	auto connection = new TestCopilotConnection;
	auto owner = makeTestSdkProcess(connection);
	auto session = new CopilotSession(owner, "warning-test", "model", "/work");
	owner.registerSession("warning-test", session);
	session.onSessionStarted("model", "/work");
	string[] emitted;
	session.onOutput = (TranslatedEvent event) { emitted ~= event.translated; };
	connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":`
		~ `{"sessionId":"warning-test","event":` ~ warning ~ `}}`);
	drainNextTicksAndDueTimers();

	auto replayed = (new CopilotAgent).createHistoryReplay().translateHistoryLine(warning, 1);
	assert(emitted.length == 1, toJson(emitted));
	assert(replayed.length == 1);
	auto notice = jsonParse!AgentNoticeEvent(emitted[0]);
	assert(notice == jsonParse!AgentNoticeEvent(replayed[0].translated));
	assert(notice.type == "agent/notice");
	assert(notice.uuid == "warning-id");
	assert(notice.severity == TaskDiagnosticSeverity.warning);
	assert(notice.subject == "Copilot warning (context_limit)");
	assert(notice.body == "Review &#42;settings&#42;&#10;&#91;details&#93;");
}

@("Copilot ignores known informational SDK events and reports unknown events")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : AgentUnrecognizedEvent;

	auto connection = new TestCopilotConnection;
	auto owner = makeTestSdkProcess(connection);
	auto session = new CopilotSession(owner, "event-test", "model", "/work");
	owner.registerSession("event-test", session);
	session.onSessionStarted("model", "/work");
	string[] emitted;
	session.onOutput = (TranslatedEvent event) { emitted ~= event.translated; };

	void sendEvent(string type, bool ephemeral = false)
	{
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":`
			~ `{"sessionId":"event-test","event":{"id":` ~ toJson(type)
			~ `,"timestamp":"2026-07-24T00:00:00Z","type":` ~ toJson(type)
			~ `,"ephemeral":` ~ toJson(ephemeral) ~ `,"data":{}}}}`);
		drainNextTicksAndDueTimers();
	}

	foreach (type; [
		"commands.changed",
		"session.managed_settings_resolved",
		"session.skills_loaded",
		"session.mcp_servers_loaded",
		"session.mcp_server_status_changed",
		"session.custom_agents_updated",
		"instruction.update",
		"system.message",
		"model.call_start",
		"model.call_failure",
		"model.model_call_started",
		"model.call_finished",
		"model.call_final_result",
		"session.snapshot_rewind",
		"session.usage_checkpoint",
		"session.indexed_search",
		"prompt_cache_prefix_change",
	])
	{
		sendEvent(type);
		assert(emitted.length == 0, "Unexpected output for " ~ type ~ ": " ~ toJson(emitted));
	}
	foreach (type; ["assistant.message_start", "assistant.streaming_delta",
		"assistant.tool_call_delta", "assistant.usage", "assistant.idle"])
		sendEvent(type, true);
	assert(emitted.length == 0, toJson(emitted));

	sendEvent("test.unlisted_event");
	assert(emitted.length == 1, toJson(emitted));
	auto unknown = jsonParse!AgentUnrecognizedEvent(emitted[0]);
	assert(unknown.type == "agent/unrecognized");
	assert(unknown.reason == "unknown copilot event: test.unlisted_event");
}

@("Copilot event permissions get typed decisions for live, ending and detached routes")
unittest
{
	import cydo.agent.sdk : SdkSessionEventParams;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto owner = makeTestSdkProcess(connection, false, false);
	auto session = new CopilotSession(owner, "permission-test", "model", "/work");
	owner.registerSession("permission-test", session);
	session.onSessionStarted("model", "/work");

	void sendPermissionEvent(string data = `{"requestId":"permission-id","resolvedByHook":false}`)
	{
		SdkSessionEventParams params;
		params.sessionId = "permission-test";
		params.event.id = "event";
		params.event.type = "permission.requested";
		params.event.data = jsonParse!(typeof(params.event.data))(data);
		JsonRpcRequest event;
		event.method = "session.event";
		event.params = jsonParse!(typeof(event.params))(toJson(params));
		connection.receive(toJson(event));
		drainNextTicksAndDueTimers();
	}

	void expectPermissionReply(string expected)
	{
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
	sendPermissionEvent();
	expectPermissionReply("approve-once");
	Promise!void pending;
	session.onToolAdmission = (request) {
		assert(request.toolUseId == "native-id");
		return pending = new Promise!void;
	};
	enum nativePermission = `{"requestId":"permission-id","permissionRequest":{"kind":"write","toolCallId":"native-id"}}`;
	sendPermissionEvent(nativePermission);
	assert(pending !is null && connection.sentMessages.length == 0);
	pending.fulfill();
	drainNextTicksAndDueTimers();
	expectPermissionReply("approve-once");

	pending = null;
	sendPermissionEvent(`{"requestId":"permission-id","permissionRequest":{"kind":"mcp","serverName":"cydo","toolCallId":"ask-id"}}`);
	expectPermissionReply("approve-once");
	assert(pending is null);

	enum denied = "denied-no-approval-rule-and-could-not-request-from-user";
	sendPermissionEvent(nativePermission);
	assert(pending !is null && connection.sentMessages.length == 0);
	session.beginEnding(EndingCause.requested, "Ending for test");
	pending.fulfill();
	drainNextTicksAndDueTimers();
	expectPermissionReply(denied);
	sendPermissionEvent();
	expectPermissionReply(denied);
	owner.unregisterSession("permission-test");
	sendPermissionEvent();
	expectPermissionReply(denied);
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
	owner = new SdkProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c",
		q"SCRIPT
IFS= read -r header || exit 1
payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
while ! test -f "$3"; do :; done
exec 3< "$1" 4> "$2"
(IFS= read -r release <&3 && test "$release" = x && printf x >&4) &
exit 23
SCRIPT", "reap-first", releasePipe, handshake.ackPath, ready]), null, null, null);
	owner.onReady({ write(ready, ""); }, (Exception e) { assert(handshake.fired(), e.msg); });
	auto session = new CopilotSession(owner, "reap-first", "test-model", "/work");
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
@("Copilot publishes busy on held reap before exit")
unittest
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.file : mkdir, write;

	auto scratch = TestDir("copilot-held-reap");
	enum scopePath = "/run-sdk.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	auto server = new SdkProcess(SpawnInvocation.wrappedForTest([], ["bash", "-ec", q"SH
		read_frame() {
			IFS= read -r header && IFS= read -r separator || return
			length="${header#Content-Length: }"
			IFS= read -r -N "${length%$'\r'}" request
		}
		send_frame() {
			printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"
		}
		read_frame
		case "$request" in *'"method":"ping"'*) ;; *) exit 10 ;; esac
		send_frame '{"jsonrpc":"2.0","id":1,"result":{"message":"ready","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
		read_frame
		case "$request" in *'"method":"auth.getStatus"'*) ;; *) exit 11 ;; esac
		send_frame '{"jsonrpc":"2.0","id":2,"result":{"isAuthenticated":true,"login":"test"}}'
		read_frame
		case "$request" in *'"method":"session.resume"'*) ;; *) exit 12 ;; esac
		send_frame '{"jsonrpc":"2.0","id":3,"result":{}}'
		send_frame '{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":"persisted-session","event":{"type":"session.resume","id":"resume","data":{}}}}'
		read_frame
		case "$request" in *'"method":"models.list"'*) ;; *) exit 13 ;; esac
		send_frame '{"jsonrpc":"2.0","id":4,"result":{"models":[]}}'
		read_frame
		case "$request" in *'"method":"sessions.readPersistedEvents"'*) ;; *) exit 14 ;; esac
		send_frame '{"jsonrpc":"2.0","id":5,"result":{"cursorStatus":"ok","events":[]}}'
		while IFS= read -r line; do :; done
SH", "copilot-peer"]), null, null, "copilot");
	auto session = attachSession(server, 1, "persisted-session", "persisted-session",
		"model", scratch.path, SessionConfig.init);
	auto child = __traits(getMember, server, "process").value;
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("Copilot held reap", &fixture.kill);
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
	session.onNativeSessionPersisted = (string) {
		onNextTick(socketManager, {
			attachMemoryScopeFixture(child, scratch.path, scopePath, {
				assert(session.inputState == InputState.ready);
				session.setFrozen(true);
				fixture.kill();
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
	assert(heldReaped && exits == [-9]);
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

		auto server = new SdkProcess(SpawnInvocation.wrappedForTest([], ["bash", "-c", q"SH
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
				send_frame '{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":4}}'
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
			"model", "/work", SessionConfig.init);
		auto child = __traits(getMember, server, "process").value;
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
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = "SYSTEM";
	TurnEndReason[] reasons;
	void append(TranslatedEvent[] rows)
	{
		foreach (row; rows)
			if (translatedEventHead(row.translated).type == "turn/result")
				reasons ~= jsonParse!TurnResultEvent(row.translated).end_reason;
	}
	void durable(string type, string id, string data = "{}")
	{
		append(core.feed(historyTestEvent(type, id, data)));
	}
	void idle(string id, string parent)
	{
		append(core.endRun(historyTestEvent("session.idle", id, "{}", true, parent)));
	}
	durable("abort", "abort-while-idle");
	idle("idle-while-idle", "abort-while-idle");
	durable("user.message", "clean-prompt", `{"content":"Clean"}`);
	durable("assistant.turn_start", "clean-turn");
	idle("clean-idle", "clean-turn");
	durable("user.message", "aborted-prompt", `{"content":"Abort"}`);
	durable("assistant.turn_start", "first-turn");
	durable("abort", "abort-first");
	durable("abort", "abort-first-again");
	idle("first-idle", "abort-first-again");
	idle("first-idle-again", "abort-first-again");
	durable("user.message", "subturn-prompt", `{"content":"Sub-turn"}`);
	durable("assistant.turn_start", "second-turn");
	durable("abort", "abort-second");
	durable("assistant.turn_start", "third-turn");
	idle("third-idle", "third-turn");
	durable("user.message", "following-prompt", `{"content":"Following"}`);
	durable("assistant.turn_start", "following-turn");
	idle("following-idle", "following-turn");
	assert(reasons == [TurnEndReason.unspecified, TurnEndReason.interrupted,
		TurnEndReason.unspecified, TurnEndReason.unspecified]);
}

@("Copilot keeps the causal tip when a durable ancestor arrives late")
unittest
{
	auto checkpoint = historyTestEvent("session.usage_checkpoint", "checkpoint", "{}", false, "end");
	auto events = [
		historyTestEvent("user.message", "prompt", `{"content":"Switch to plan"}`),
		historyTestEvent("assistant.turn_start", "start", `{"turnId":"0"}`, false, "prompt"),
		historyTestEvent("tool.execution_start", "tool",
			`{"toolCallId":"switch","toolName":"cydo-SwitchMode","arguments":{"continuation":"plan"}}`,
			false, "start"),
		historyTestEvent("assistant.turn_end", "end", `{"turnId":"0"}`, false, "abort"),
		checkpoint,
		historyTestEvent("abort", "abort", "{}", false, "tool"),
	];
	foreach (finish; [false, true])
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		foreach (event; events)
			core.feed(event);

		assert(core.lastDurableId == "checkpoint");
		assert(core.ownsIdle(historyTestEvent("session.idle", "idle", "{}", true, "checkpoint")));
		foreach (parent; ["abort", "end"])
			assert(!core.ownsIdle(historyTestEvent("session.idle", "stale-idle-" ~ parent, "{}", true, parent)));

		auto rows = finish ? core.finish() : core.interruptRun();
		assert(rows.length == (finish ? 3 : 2));
		auto completion = jsonParse!ItemCompletedEvent(rows[0].translated);
		assert(completion.type == "item/completed" && completion.item_id == "switch" && completion.is_error);
		auto result = jsonParse!ItemResultEvent(rows[1].translated);
		assert(result.type == "item/result" && result.item_id == "switch" && result.is_error);
		foreach (row; rows)
			assert(row.raw == toJson(checkpoint));
	}
}

@("Copilot reports a late abort only if the latest sub-turn has not superseded it")
unittest
{
	foreach (newSubTurn; [false, true])
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		core.feed(historyTestEvent("user.message", "prompt", `{"content":"Prompt"}`));
		core.feed(historyTestEvent("assistant.turn_start", "start", `{"turnId":"0"}`, false, "prompt"));
		if (newSubTurn)
			core.feed(historyTestEvent("assistant.turn_start", "start2", `{"turnId":"1"}`, false, "abort"));
		else
			core.feed(historyTestEvent("assistant.turn_end", "end", `{"turnId":"0"}`, false, "abort"));
		core.feed(historyTestEvent("abort", "abort", "{}", false, "start"));
		auto rows = core.endRun(historyTestEvent("session.idle", "idle", "{}", true,
			newSubTurn ? "start2" : "end"));
		assert(rows.length == 1);
		auto result = jsonParse!TurnResultEvent(rows[0].translated);
		assert(result.type == "turn/result");
		assert(result.end_reason == (newSubTurn ? TurnEndReason.unspecified : TurnEndReason.interrupted));
	}
}

@("Copilot keeps a newer sub-turn interrupted when a superseded abort arrives late")
unittest
{
	auto prompt = historyTestEvent("user.message", "prompt", `{"content":"Prompt"}`);
	auto start1 = historyTestEvent("assistant.turn_start", "start1", `{"turnId":"0"}`, false, "prompt");
	auto abort1 = historyTestEvent("abort", "abort1", "{}", false, "start1");
	auto end1 = historyTestEvent("assistant.turn_end", "end1", `{"turnId":"0"}`, false, "abort1");
	auto checkpoint1 = historyTestEvent("session.usage_checkpoint", "checkpoint1", "{}", false, "end1");
	auto start2 = historyTestEvent("assistant.turn_start", "start2", `{"turnId":"1"}`, false, "checkpoint1");
	auto abort2 = historyTestEvent("abort", "abort2", "{}", false, "start2");
	auto end2 = historyTestEvent("assistant.turn_end", "end2", `{"turnId":"1"}`, false, "abort2");
	auto checkpoint2 = historyTestEvent("session.usage_checkpoint", "checkpoint2", "{}", false, "end2");
	foreach (events; [
		[prompt, start1, abort1, end1, checkpoint1, start2, abort2, end2, checkpoint2],
		[prompt, start1, end1, checkpoint1, start2, abort2, end2, checkpoint2, abort1],
	])
	{
		auto core = CopilotHistoryCore(new CopilotAgentScopes);
		core.systemKeyword = "SYSTEM";
		foreach (event; events)
			core.feed(event);

		auto rows = core.endRun(historyTestEvent("session.idle", "idle", "{}", true, "checkpoint2"));
		assert(rows.length == 1);
		auto result = jsonParse!TurnResultEvent(rows[0].translated);
		assert(result.type == "turn/result" && result.end_reason == TurnEndReason.interrupted);
	}
}

version (unittest) private CopilotHistoryCore copilotOwnerWithBackgroundChild()
{
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = "SYSTEM";
	core.feed(historyTestEvent("user.message", "prompt", `{"content":"Prompt"}`));
	core.feed(historyTestEvent("assistant.turn_start", "start", "{}", false, "prompt"));
	core.feed(historyTestAgentEvent("child", "subagent.started", "child-started", `{"toolCallId":"task"}`, "start"));
	return core;
}

@("Copilot owner idle resolves through child events that advanced the durable chain")
unittest
{
	foreach (parent; ["checkpoint", "child-start", "child-end"])
	{
		auto core = copilotOwnerWithBackgroundChild();
		core.feed(historyTestEvent("session.usage_checkpoint", "checkpoint", "{}", false, "child-started"));
		core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "checkpoint"));
		core.feed(historyTestAgentEvent("child", "assistant.turn_end", "child-end", "{}", "child-start"));
		assert(core.lastDurableId == "checkpoint");
		assert(core.endRun(historyTestEvent("session.idle", "idle", "{}", true, parent)).length == 1, parent);
	}
}

@("Copilot rejects an idle whose child parent resolves to a superseded owner position")
unittest
{
	auto core = copilotOwnerWithBackgroundChild();
	core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "child-started"));
	auto stale = historyTestEvent("session.idle", "stale", "{}", true, "child-start");
	core.feed(historyTestEvent("assistant.turn_end", "end", "{}", false, "child-start"));
	core.feed(historyTestAgentEvent("child", "assistant.turn_end", "child-end", "{}", "end"));
	assert(!core.ownsIdle(stale));
	assert(core.endRun(historyTestEvent("session.idle", "idle", "{}", true, "child-end")).length == 1);
	assert(!core.ownsIdle(stale));

	core.feed(historyTestEvent("user.message", "prompt2", `{"content":"Again"}`, false, "child-end"));
	assert(core.runOpen && !core.ownsIdle(stale));
	assert(!core.ownsIdle(historyTestEvent("session.idle", "duplicate", "{}", true, "child-end")));

	// This prompt closes the open run itself, without an idle in between.
	core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start2", "{}", "prompt2"));
	core.feed(historyTestEvent("user.message", "prompt3", `{"content":"More"}`, false, "child-start2"));
	assert(!core.ownsIdle(historyTestEvent("session.idle", "stale2", "{}", true, "child-start2")));
	core.feed(historyTestAgentEvent("child", "assistant.turn_end", "child-end2", "{}", "prompt3"));
	assert(core.ownsIdle(historyTestEvent("session.idle", "idle2", "{}", true, "child-end2")));
}

@("Copilot owner event delivered after a child that names it becomes the owner tip")
unittest
{
	auto core = copilotOwnerWithBackgroundChild();
	core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "end"));
	core.feed(historyTestEvent("assistant.turn_end", "end", "{}", false, "child-started"));
	assert(core.ownsIdle(historyTestEvent("session.idle", "idle", "{}", true, "child-start")));
	assert(core.ownsIdle(historyTestEvent("session.idle", "idle", "{}", true, "end")));
	assert(!core.ownsIdle(historyTestEvent("session.idle", "stale", "{}", true, "child-started")));
	assert(core.lastDurableId == "end");
}

@("Copilot late owner event does not supersede an owner descendant reached through a child")
unittest
{
	auto core = copilotOwnerWithBackgroundChild();
	core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "end"));
	core.feed(historyTestEvent("session.usage_checkpoint", "checkpoint", "{}", false, "child-start"));
	core.feed(historyTestEvent("assistant.turn_end", "end", "{}", false, "child-started"));
	assert(core.lastDurableId == "checkpoint");
	assert(core.ownsIdle(historyTestEvent("session.idle", "idle", "{}", true, "checkpoint")));
	foreach (parent; ["end", "child-start"])
		assert(!core.ownsIdle(historyTestEvent("session.idle", "stale", "{}", true, parent)), parent);
}

@("Copilot attributes an unfinished owner run to its last owner event")
unittest
{
	auto checkpoint = historyTestEvent("session.usage_checkpoint", "checkpoint", "{}", false, "child-started");
	foreach (finish; [false, true])
	{
		auto core = copilotOwnerWithBackgroundChild();
		core.feed(historyTestEvent("tool.execution_start", "tool",
			`{"toolCallId":"bash","toolName":"bash","arguments":{}}`, false, "child-started"));
		core.feed(checkpoint);
		core.feed(historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "checkpoint"));
		auto rows = finish ? core.finish() : core.interruptRun();
		assert(rows.length == (finish ? 4 : 3));
		foreach (row; rows)
			assert(row.raw == toJson(checkpoint));
	}
}

@("Copilot attributes an unfinished child run to its last child event")
unittest
{
	auto childStart = historyTestAgentEvent("child", "assistant.turn_start", "child-start", "{}", "child-started");
	auto core = CopilotHistoryCore(new CopilotAgentScopes, "child");
	core.feed(historyTestAgentEvent("child", "subagent.started", "child-started", `{"toolCallId":"task"}`));
	core.feed(childStart);
	core.feed(historyTestEvent("session.usage_checkpoint", "checkpoint", "{}", false, "child-start"));
	auto rows = core.finish();
	assert(rows.length == 1 && rows[0].raw == toJson(childStart));
}

version (unittest) private SdkEvent historyTestAgentEvent(string agentId, string type, string id, string data = "{}",
	string parent = null)
{
	auto event = historyTestEvent(type, id, data, false, parent);
	event.agentId = agentId;
	return event;
}

version (unittest) private SdkEvent historyTestEvent(string type, string id, string data = "{}",
	bool ephemeral = false, string parent = null)
{
	SdkEvent event;
	event.type = type;
	event.id = id;
	event.ephemeral = ephemeral;
	event.parentId = parent;
	event.timestamp = "2026-03-30T14:29:14.993Z";
	event.data = jsonParse!(typeof(event.data))(data);
	return event;
}

version (unittest) private SdkEvent[] copilotManualCompactionJournal()
{
	// Two finished exchanges, a manual compaction and the next prompt, trimmed
	// from the Copilot 1.0.123 spike's manual.closed.disk.jsonl.
	return [
		historyTestEvent("user.message", "6a9dacc1-a6f9-4566-a518-e6eea7121ad2",
			`{"content":"reply with \"first-fixture-answer\""}`),
		historyTestEvent("assistant.message", "7d3a1aa2-266b-451c-a1d1-463e6b4a09b3",
			`{"messageId":"f609a447-7b4d-4d04-902d-786f8267fbf0","content":"first-fixture-answer"}`),
		historyTestEvent("assistant.turn_end", "5254625d-265c-449e-83e8-885c83abae0e"),
		historyTestEvent("user.message", "c5869ae9-9b35-4d36-a25e-6eafbe830d1e",
			`{"content":"reply with \"second-fixture-answer\""}`),
		historyTestEvent("assistant.message", "06de6695-8d05-44ed-8bcd-391d4af775ce",
			`{"messageId":"37f803b0-e7c4-4fa1-9ee3-b286630539c9","content":"second-fixture-answer"}`),
		historyTestEvent("assistant.turn_end", "0bafb8a6-722d-4d38-85f8-7cbc6da92a4b"),
		historyTestEvent("session.compaction_start", "14f85987-a139-4d61-9434-98bb17cd79c4",
			`{"compactionAttemptId":"ae05c936-1d7d-49ad-88b3-f50ce9c1099a","trigger":"manual"}`),
		historyTestEvent("session.compaction_complete", "a3c1f41b-1333-446b-8e62-40935b5fbba6",
			`{"success":true,"outcome":"applied","compactionAttemptId":"ae05c936-1d7d-49ad-88b3-f50ce9c1099a","preCompactionTokens":10509,"trigger":"manual"}`),
		historyTestEvent("user.message", "03383a52-0924-48fd-b7c9-23c8b32524de",
			`{"content":"reply with \"follow-up-fixture-answer\""}`),
	];
}

@("Copilot persisted manual compaction follows the preceding turn result")
unittest
{
	import cydo.protocol : SessionCompactedEvent;

	auto journal = copilotManualCompactionJournal();
	auto history = (new CopilotAgent).translatePersistedHistory(journal, null);
	string[] order;
	foreach (row; history.events)
	{
		auto head = translatedEventHead(row.translated);
		switch (head.type)
		{
			case "item/started":
				if (head.item_type == "user_message")
					order ~= translatedEventAs!ItemStartedEvent(row.translated).uuid;
				break;
			case "turn/result":
				order ~= translatedEventAs!TurnResultEvent(row.translated).result;
				break;
			case "session/compacted":
				auto boundary = translatedEventAs!SessionCompactedEvent(row.translated);
				assert(boundary.uuid == journal[$ - 2].id);
				assert(boundary.compact_metadata.trigger == "manual");
				assert(boundary.compact_metadata.pre_tokens == 10509);
				order ~= head.type;
				break;
			case "session/status":
			case "agent/unrecognized":
				assert(false, row.translated);
			default:
				break;
		}
	}
	assert(order == [journal[0].id, "first-fixture-answer", journal[3].id,
		"second-fixture-answer", "session/compacted", journal[$ - 1].id, ""], toJson(order));
}

@("Copilot threshold compaction clears live status before the boundary and leaves the turn open")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionCompactedEvent;

	auto test = new TestCopilotEchoOrder(false);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	drainNextTicks();
	assert(test.session.core.runOpen && !test.session.output_.hasHeldOutput);

	string[] order;
	test.session.onOutput = (row) {
		auto head = translatedEventHead(row.translated);
		if (head.type == "session/status")
			order ~= translatedEventAs!SessionStatusEvent(row.translated).status;
		else
			order ~= head.type;
		if (head.type == "session/compacted")
		{
			auto boundary = translatedEventAs!SessionCompactedEvent(row.translated);
			assert(boundary.uuid == "complete");
			assert(boundary.compact_metadata.trigger == "threshold");
			assert(boundary.compact_metadata.pre_tokens == 10511);
		}
	};
	// Threshold compactions occur within a run. The payload is trimmed from
	// default.closed.disk.jsonl with the SDK's threshold trigger added.
	test.event("session.compaction_start", "start", `{"trigger":"threshold","compactionAttemptId":"attempt"}`);
	test.event("session.compaction_summarized", "summarized", "{}", true);
	test.event("session.compaction_complete", "complete",
		`{"success":true,"outcome":"applied","trigger":"threshold","preCompactionTokens":10511,"compactionAttemptId":"attempt"}`);
	assert(order == ["Compacting context...", "", "session/compacted"], toJson(order));
	test.idle("complete");
	assert(order == ["Compacting context...", "", "session/compacted", "turn/result"], toJson(order));
}

@("Copilot replay omits a live compaction boundary and keeps the preceding result during journal lag")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder(false);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	drainNextTicks();
	test.idle("native");
	assert(test.session.nativeHistoryIdle);

	string[] owned;
	bool[string] liveIds;
	test.session.onLiveHistoryEvent = (id) {
		owned ~= id;
		liveIds[id] = true;
	};
	auto journal = copilotManualCompactionJournal();
	foreach (event; journal[$ - 3 .. $ - 1])
		test.event(event.type, event.id, event.data.toJson());
	assert(owned == [journal[$ - 2].id]);

	foreach (snapshot; [journal[0 .. $ - 1], journal[0 .. $ - 2]])
	{
		string[] results;
		foreach (row; (new CopilotAgent).translatePersistedHistory(snapshot, liveIds).events)
		{
			auto head = translatedEventHead(row.translated);
			assert(head.type != "session/compacted" && head.type != "agent/unrecognized", row.translated);
			if (head.type == "turn/result")
				results ~= translatedEventAs!TurnResultEvent(row.translated).result;
		}
		assert(results == ["first-fixture-answer", "second-fixture-answer"], toJson(results));
	}
}

@("Copilot persisted failed compaction becomes a warning")
unittest
{
	// Trimmed from failure.closed.disk.jsonl.
	auto event = historyTestEvent("session.compaction_complete", "56a7ac2d-4a4f-4157-92ed-121153bcb5ed",
			`{"success":false,"error":"400 summary-spike-http-400","outcome":"failed","compactionAttemptId":"07a36ca8-9635-48df-baab-90e827fea99d"}`);
	auto rows = (new CopilotAgent).translatePersistedHistory([event], null).events;
	assert(rows.length == 1);
	auto notice = translatedEventAs!AgentNoticeEvent(rows[0].translated);
	assert(notice.type == "agent/notice");
	assert(notice.severity == TaskDiagnosticSeverity.warning);
	assert(notice.subject == "Copilot compaction failed");
	assert(notice.body == "400 summary&#45;spike&#45;http&#45;400");
}

@("Copilot persisted cancelled compaction produces no row")
unittest
{
	// Trimmed from abort-manual.closed.disk.jsonl.
	auto event = historyTestEvent("session.compaction_complete", "45d48366-c37d-481f-b21d-5337cd02dd1d",
			`{"success":false,"error":"Compaction Cancelled","outcome":"cancelled","outcomeReason":"manual_abort","compactionAttemptId":"9b2e6ca9-4a3e-44b5-a1d3-2b2f07d89217"}`);
	assert((new CopilotAgent).translatePersistedHistory([event], null).events.length == 0);
}

version (unittest) private final class TestCopilotCompaction
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.foundation.testing : drainNextTicks;

	enum sessionId = "compact-test";
	enum failure = "compaction refused";
	TestCopilotConnection connection;
	SdkProcess server;
	CopilotSession session;
	JsonRpcRequest request;
	string[] order;
	string rejection;
	TurnResultEvent[] results;
	bool[] idleSamples;
	size_t scopeChanges;

	this()
	{
		connection = new TestCopilotConnection;
		server = makeTestSdkProcess(connection);
		session = new CopilotSession(server, sessionId, "model", "/work");
		server.registerSession(sessionId, session);
		session.onSessionStarted("model", "/work");
		assert(session.nativeHistoryIdle && session.inputState == InputState.ready);
		session.onNativeHistoryIdleChanged = () { idleSamples ~= session.nativeHistoryIdle; };
		session.onNativeUndoScopeChanged = () { ++scopeChanges; };
		session.onOutput = (row) {
			auto type = translatedEventHead(row.translated).type;
			order ~= type;
			if (type == "turn/result")
				results ~= translatedEventAs!TurnResultEvent(row.translated);
		};
	}

	void compact(string instructions = "")
	{
		session.compact(instructions).then(() { order ~= "accepted"; },
			(Exception error) { rejection = error.msg; }).ignoreResult();
		request = connection.takeRequest("session.history.compact");
	}

	void event(string type, string id, string data)
	{
		auto event = historyTestEvent(type, id, data);
		connection.receive(`{"jsonrpc":"2.0","method":"session.event","params":{"sessionId":`
			~ toJson(sessionId) ~ `,"event":` ~ toJson(event) ~ "}}");
	}

	void start()
	{
		event("session.compaction_start", "start", `{"trigger":"manual","compactionAttemptId":"manual"}`);
		drainNextTicks();
	}

	void complete(string data = `{"success":true,"outcome":"applied","trigger":"manual","compactionAttemptId":"manual"}`)
	{
		event("session.compaction_complete", "complete", data);
		drainNextTicks();
	}

	void reply(string error = null)
	{
		JsonRpcResponse response;
		if (error.length)
			response.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, error);
		else
			response.result = jsonParse!(typeof(response.result))(`{"success":true}`);
		connection.respond(request, response);
		drainNextTicks();
	}
}

@("Copilot manual compaction sends focus and stays busy through the reply")
unittest
{
	import std.exception : assertThrown;
	import std.json : parseJSON;

	auto test = new TestCopilotCompaction;
	test.compact("keep X");
	auto params = parseJSON(test.request.params.toJson()).object;
	assert(params["sessionId"].str == test.sessionId && params["trigger"].str == "manual");
	assert(params["customInstructions"].str == "keep X");

	void assertBusy()
	{
		assert(!test.session.nativeHistoryIdle && test.session.inputState == InputState.busy);
		assert(test.idleSamples == [false] && test.scopeChanges == 0);
	}

	assertBusy();
	assertThrown!Exception(test.session.compact(""));
	assert(test.connection.sentMessages.length == 0);
	test.start();
	assertBusy();
	test.complete();
	assertBusy();
	assert(test.results.length == 0);
	test.reply();

	assert(test.session.nativeHistoryIdle && test.session.inputState == InputState.ready);
	assert(test.idleSamples == [false, true] && test.scopeChanges == 0);
	assert(test.order == ["accepted", "turn/working", "session/status", "session/status",
		"session/compacted", "turn/result"], toJson(test.order));
	assert(test.results.length == 1 && !test.results[0].is_error);
	assert(test.results[0].end_reason == TurnEndReason.completed);
}

@("Copilot releases compaction output held before the manual start after accepting")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotCompaction;
	test.compact();
	test.event("session.compaction_start", "background-start",
		`{"trigger":"threshold","compactionAttemptId":"background"}`);
	drainNextTicks();
	assert(test.order.length == 0);
	test.start();
	assert(test.order == ["accepted", "session/status", "turn/working", "session/status"],
		toJson(test.order));
	test.complete();
	test.reply();
}

@("Copilot compaction failure after start publishes one error result on reply")
unittest
{
	auto test = new TestCopilotCompaction;
	test.compact();
	test.start();
	test.complete(`{"success":false,"outcome":"failed","error":"compaction refused","compactionAttemptId":"manual"}`);
	assert(test.results.length == 0);
	test.reply(test.failure);
	assert(test.rejection is null);
	assert(test.results.length == 1 && test.results[0].is_error);
	assert(test.results[0].errors == [test.failure]);
}

@("Copilot Stop routes to manual compaction abort and defers until start when needed")
unittest
{
	foreach (early; [false, true])
	{
		auto test = new TestCopilotCompaction;
		test.compact();
		if (early)
		{
			test.session.interrupt();
			assert(test.connection.sentMessages.length == 0);
		}
		test.start();
		if (!early)
			test.session.interrupt();
		test.connection.respond(test.connection.takeRequest("session.history.abortManualCompaction"),
			TestCopilotImageSession.response(`{"aborted":true}`));
		assert(test.connection.sentMessages.length == 0);

		test.complete(`{"success":false,"outcome":"cancelled","compactionAttemptId":"manual"}`);
		assert(test.results.length == 0);
		test.reply("Compaction Cancelled");
		assert(test.results.length == 1 && !test.results[0].is_error);
		assert(test.results[0].end_reason == TurnEndReason.interrupted);
		assert(test.idleSamples == [false, true] && test.scopeChanges == 0);
	}
}

@("Copilot dispatches a queued prompt only after the compaction reply")
unittest
{
	auto test = new TestCopilotCompaction;
	test.compact();
	test.session.sendMessage([ContentBlock("text", "follow-up")], "queued").ignoreResult();
	test.start();
	assert(test.connection.sentMessages.length == 0);
	test.complete();
	assert(test.connection.sentMessages.length == 0);
	test.reply();

	auto send = test.connection.takeRequest("session.send");
	assert(jsonParse!SessionSendParams(send.params.toJson()).prompt == "follow-up");
	assert(test.connection.sentMessages.length == 0);
}

@("Copilot confirmed exit settles compaction before and after acceptance")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (started; [false, true])
	{
		auto test = new TestCopilotCompaction;
		test.compact();
		if (started)
			test.start();
		test.server.confirmedExit(1);
		drainNextTicksAndDueTimers();

		enum error = "Copilot session exited during compaction";
		if (started)
		{
			assert(test.rejection is null && test.results.length == 1);
			assert(test.results[0].is_error && test.results[0].errors == [error]);
		}
		else
			assert(test.rejection == error && test.order.length == 0);
	}
}

@("Copilot exit after cancelled compaction completion reports an error without a reply")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotCompaction;
	test.compact();
	test.start();
	test.complete(`{"success":false,"outcome":"cancelled","compactionAttemptId":"manual"}`);
	assert(test.results.length == 0);

	test.server.confirmedExit(1);
	drainNextTicksAndDueTimers();

	assert(test.rejection is null);
	assert(test.results.length == 1 && test.results[0].is_error);
	assert(test.results[0].errors == ["Copilot session exited during compaction"]);
}

@("Copilot rejects live history mutations while manual compaction is pending")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotCompaction;
	test.compact();
	test.start();
	auto boundary = HistoryBoundary("user", HistoryBoundaryKind.user);
	string truncateError, forkError;
	test.session.truncateHistory(boundary)
		.then(() { assert(false, "truncated during compaction"); },
			(Exception error) { truncateError = error.msg; }).ignoreResult();
	test.session.forkHistory(test.sessionId, boundary)
		.then((string child) { assert(false, "forked during compaction"); },
			(Exception error) { forkError = error.msg; }).ignoreResult();
	drainNextTicksAndDueTimers();

	enum refusal = "Copilot history cannot be changed during compaction";
	assert(truncateError == refusal && forkError == refusal);
	assert(test.connection.sentMessages.length == 0);
	assert(test.session.nativeUndoScopeBound && test.scopeChanges == 0);
	test.complete();
	test.reply();
}

@("Copilot ignores a foreign completion when determining the manual result")
unittest
{
	auto test = new TestCopilotCompaction;
	test.compact();
	test.start();
	test.complete();
	test.event("session.compaction_complete", "background-complete",
		`{"success":false,"outcome":"cancelled","compactionAttemptId":"background"}`);
	test.reply();

	assert(test.results.length == 1 && !test.results[0].is_error);
	assert(test.results[0].end_reason == TurnEndReason.completed);
}

version (unittest) private void historyTestPage(TestCopilotConnection connection, SdkEvent[] events,
	string expectedCursor = null, string nextCursor = null, string status = "ok", string sessionId = "source")
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	auto request = connection.takeRequest("sessions.readPersistedEvents");
	auto params = jsonParse!PersistedEventsRequest(request.params.toJson());
	assert(params.sessionId == sessionId);
	assert(params.cursor.isNull == (expectedCursor is null));
	if (expectedCursor !is null)
		assert(params.cursor.get == expectedCursor);
	PersistedEventsPage!SdkEvent page;
	page.events = events;
	page.cursorStatus = status;
	page.hasMore = nextCursor !is null;
	if (page.hasMore)
		page.cursor = nextCursor;
	JsonRpcResponse response;
	response.result = jsonParse!(typeof(response.result))(toJson(page));
	connection.respond(request, response);
	drainNextTicksAndDueTimers();
}

@("Repeated Copilot history rows across SDK pages preserve nested attribution")
unittest
{
	import std.algorithm : map;
	import std.array : array;
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	auto owner = new CopilotSession(server, "source", "", ".");
	auto agent = new CopilotAgent;
	auto journal = copilotCapture!"clean-history/owner"();
	enum alpha = 11;
	assert(journal[alpha].type == "subagent.started" && journal[alpha].data["toolCallId"].deserializeTo!string == "call_Alpha");

	bool loaded;
	DriverHistory history;
	agent.loadHistory("source", profile, () => cast(AgentSession) owner, delegate const(bool[string])() => null, null)
		.then((DriverHistory value) { history = value; loaded = true; }).ignoreResult();
	drainNextTicksAndDueTimers();
	historyTestPage(connection, journal[0 .. alpha + 1], null, "next");
	historyTestPage(connection, journal[alpha .. $], "next");
	assert(loaded);
	auto expected = agent.translatePersistedHistory(journal, null);
	assert(history.events.map!(row => row.translated).array == expected.events.map!(row => row.translated).array);
}

@("Reusing a Copilot history event ID with different content rejects the snapshot")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	string failure;
	readPersistedEvents(server, "source").then((SdkEvent[]) { assert(false, "Conflicting row was accepted"); },
		(Exception error) { failure = error.msg; }).ignoreResult();
	drainNextTicksAndDueTimers();
	auto first = historyTestEvent("system.message", "same", `{"content":"First"}`);
	auto changed = historyTestEvent("system.message", "same", `{"content":"Changed"}`);
	historyTestPage(connection, [first, changed]);
	assert(failure == "Conflicting Copilot history rows for event: same");
}

@("A duplicate Copilot subagent start rejects served history")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	auto owner = new CopilotSession(server, "source", "", ".");
	auto start = historyTestAgentEvent("agent", "subagent.started", "start", `{"toolCallId":"call"}`);
	auto duplicate = start;
	duplicate.id = "duplicate";

	string failure;
	(new CopilotAgent).loadHistory("source", profile, () => cast(AgentSession) owner,
		delegate const(bool[string])() => null, null)
		.then((DriverHistory) { assert(false, "Duplicate subagent start was accepted"); },
			(Exception error) { failure = error.msg; }).ignoreResult();
	drainNextTicksAndDueTimers();
	historyTestPage(connection, [start, duplicate]);
	assert(failure == "Copilot repeated subagent start: agent");
}

@("A live Copilot subagent is present before its launch reaches the journal")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();
	test.session.handleEvent(historyTestAgentEvent("child", "subagent.started", "launch",
		`{"toolCallId":"call","agentName":"explore"}`));
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"tasks":[]}`);
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
	drainNextTicksAndDueTimers();

	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	bool completed;
	(new CopilotAgent).loadHistory("echo-order", profile, () => cast(AgentSession) test.session,
		delegate const(bool[string])() => null, null, HistoryTarget(TaskResourceKind.copilot_subagent, "child"))
		.then((DriverHistory history) {
			assert(!history.missingResource && !history.events.length);
			completed = true;
		}).ignoreResult();
	drainNextTicksAndDueTimers();
	historyTestPage(test.connection, [], null, null, "ok", "echo-order");
	assert(completed);
}

@("A duplicate live Copilot subagent start is rejected by SDK dispatch")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false);
	test.reject();
	drainNextTicksAndDueTimers();
	auto start = historyTestAgentEvent("agent", "subagent.started", "start", `{"toolCallId":"call"}`);
	test.session.handleEvent(start);
	auto listResponse = test.success();
	listResponse.result = jsonParse!(typeof(listResponse.result))(`{"tasks":[]}`);
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), listResponse);
	drainNextTicksAndDueTimers();
	start.id = "duplicate";
	// The dispatcher maps exceptions to an RPC error, which the codec drops for notifications.
	test.connection.receive(`{"jsonrpc":"2.0","id":97,"method":"session.event","params":{"sessionId":"echo-order","event":`
		~ toJson(start) ~ "}}");
	drainNextTicksAndDueTimers();
	assert(test.connection.sentMessages.length == 1);
	auto response = jsonParse!JsonRpcResponse(test.connection.sentMessages[0]);
	assert(response.isError && response.error.get.message == "Copilot repeated subagent start: agent");
	assert(test.session.alive);
}

@("Copilot history cuts use owner prompts and turn ends from the journal")
unittest
{
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto journal = copilotCapture!"final-history/owner"();
	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	void checkCut(size_t boundaryIndex, CopilotCut operation, string expected, bool rejectChild = false)
	{
		bool resolved;
		string actual, failure;
		resolveHistoryCut(server, "source",
			HistoryBoundary("through:" ~ journal[boundaryIndex].id, HistoryBoundaryKind.agent_turn), operation)
			.then((string cut) { resolved = true; actual = cut; },
				(Exception error) { failure = error.msg; }).ignoreResult();
		drainNextTicksAndDueTimers();
		historyTestPage(connection, journal);
		if (rejectChild)
			assert(!resolved && failure == "Copilot history boundary not found: through:" ~ journal[boundaryIndex].id);
		else
			assert(resolved && actual == expected, failure.length ? failure : actual);
	}

	assert(journal[2].type == "user.message" && !journal[2].agentId.length);
	assert(journal[55].type == "assistant.turn_end" && !journal[55].agentId.length);
	assert(journal[48].type == "assistant.turn_end" && journal[48].agentId.length);
	checkCut(55, CopilotCut.undoResponse, journal[3].id);
	checkCut(55, CopilotCut.forkPrefix, journal[56].id);
	checkCut(48, CopilotCut.undoResponse, null, true);
	checkCut(48, CopilotCut.forkPrefix, null, true);
}

@("Copilot notification-opened answers carry no Undo boundary")
unittest
{
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture, feedCopilotCapture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	HistoryBoundary[] liveBoundaries;
	test.session.onOutput = (row) {
		if (translatedEventHead(row.translated).type == "turn/result")
			liveBoundaries ~= row.turnBoundary;
	};
	foreach (event; copilotCapture!"control-idle-bg/live"())
		test.feedCopilotCapture(event);

	auto journal = copilotCapture!"control-idle-bg/owner"();
	// The first idle follows the first notification and its answer.
	assert(liveBoundaries.length == 2);
	assert(liveBoundaries[0].anchor == "through:" ~ journal[42].id);
	assert(!liveBoundaries[1].anchor.length);

	auto history = (new CopilotAgent).translatePersistedHistory(journal, null);
	HistoryBoundary[] replayBoundaries;
	foreach (row; history.events)
		if (translatedEventHead(row.translated).type == "turn/stop")
		{
			auto stop = jsonParse!TurnStopEvent(row.translated);
			if (stop.history_boundary.anchor.length)
				replayBoundaries ~= stop.history_boundary;
		}
	assert(replayBoundaries.length == 1 && replayBoundaries[0].anchor == "through:" ~ journal[55].id);

	auto connection = new TestCopilotConnection;
	auto server = makeTestSdkProcess(connection, false, false);
	foreach (boundary; [liveBoundaries[0], replayBoundaries[0]])
	{
		string cut, failure;
		resolveHistoryCut(server, "source", boundary, CopilotCut.undoResponse)
			.then((string id) { cut = id; }, (Exception error) { failure = error.msg; }).ignoreResult();
		drainNextTicksAndDueTimers();
		historyTestPage(connection, journal);
		assert(cut == journal[3].id, failure.length ? failure : cut);
	}
}

@("Live Copilot history waits for SDK negotiation and reports startup errors")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	foreach (succeeds; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, true, false);
		auto ping = connection.takeRequest("ping");
		auto owner = new CopilotSession(server, "source", "", ".");
		DriverHistory loaded;
		bool completed;
		string failure, refused;
		(new CopilotAgent).loadHistory("source", profile, () => owner,
			delegate const(bool[string])() => null,
			delegate Promise!DriverHistoryLaunch() { assert(false, "Live history spawned a cold SDK"); })
			.then((DriverHistory history) { loaded = history; completed = true; },
				(Exception error) { failure = error.msg; }).ignoreResult();
		server.sendRequest("session.abort", "{}")
			.then((JsonRpcResponse) { assert(false, "SDK accepted an RPC before ping"); },
				(Exception error) { refused = error.msg; }).ignoreResult();
		drainNextTicksAndDueTimers();
		assert(connection.sentMessages.length == 0 && !completed && failure is null);
		assert(refused == "Copilot SDK is not ready");

		if (succeeds)
		{
			respondToTestSdkPing(connection, ping);
			drainNextTicksAndDueTimers();
			historyTestPage(connection, [historyTestEvent("user.message", "u1", `{"content":"one"}`)], null);
			assert(completed && failure is null && loaded.nativeTurnIds == ["u1"]);
		}
		else
		{
			JsonRpcResponse reply;
			reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "ping refused");
			connection.respond(ping, reply);
			server.confirmedExit(42);
			drainNextTicksAndDueTimers();
			assert(!completed && failure == "ping refused" && connection.sentMessages.length == 0);
		}
	}
}

@("Copilot SDK history traverses pages, discards expired generations and excludes live turns")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");

	foreach (expire; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto owner = new CopilotSession(server, "source", "", ".");
		auto agent = new CopilotAgent;
		auto u1 = historyTestEvent("user.message", "u1", `{"content":"one"}`);
		auto u2 = historyTestEvent("user.message", "u2", `{"content":"two"}`);
		auto end = historyTestEvent("assistant.turn_end", "end");
		auto resume = historyTestEvent("session.resume", "resume");
		auto info = historyTestEvent("session.info", "info");
		foreach (overlap; [false, true])
		{
			DriverHistory loaded;
			bool finished;
			agent.loadHistory("source", profile, () => owner,
				delegate const(bool[string])() => overlap ? ["u2": true] : null,
				delegate Promise!DriverHistoryLaunch() { assert(false, "Live history spawned a cold SDK"); })
				.then((DriverHistory history) { loaded = history; finished = true; }).ignoreResult();
			drainNextTicksAndDueTimers();
			if (expire)
			{
				historyTestPage(connection, [u1], null, "stale");
				historyTestPage(connection, [], "stale", null, "expired");
			}
			historyTestPage(connection, [u1, end], null, "next");
			historyTestPage(connection, [resume, info, u2], "next");
			assert(finished);
			assert(loaded.nativeTurnIds == (overlap ? ["u1"] : ["u1", "u2"]));
			assert(loaded.events.length == (overlap ? 2 : 4));
			assert(jsonParse!ItemStartedEvent(loaded.events[0].translated).uuid == "u1");
			if (!overlap)
				assert(jsonParse!ItemStartedEvent(loaded.events[$ - 2].translated).uuid == "u2");
		}
	}
}

@("Copilot fork and truncate resolve exclusive cuts using SDK event IDs")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (fork; [true, false])
		foreach (through; [false, true])
			foreach (terminal; [false, true])
			{
				if (!through && terminal)
					continue;
				auto connection = new TestCopilotConnection;
				auto server = makeTestSdkProcess(connection, false, false);
				auto owner = new CopilotSession(server, "source", "", ".");
				auto boundary = through
					? HistoryBoundary("through:end", HistoryBoundaryKind.agent_turn)
					: HistoryBoundary("user", HistoryBoundaryKind.user);
				bool finished;
				if (fork)
					owner.forkHistory("source", boundary).then((string child) {
						assert(child == "child");
						finished = true;
					}).ignoreResult();
				else
					owner.truncateHistory(boundary).then(() { finished = true; }).ignoreResult();
				drainNextTicksAndDueTimers();
				if (through)
				{
					auto events = [
						historyTestEvent("user.message", "root", `{"content":"prompt"}`),
						historyTestEvent("assistant.turn_start", "start"),
						historyTestEvent("assistant.turn_end", "end"),
					];
					if (!terminal)
						events ~= historyTestEvent("session.usage_checkpoint", "next");
					historyTestPage(connection, events);
				}
				auto request = connection.takeRequest(fork ? "sessions.fork" : "session.history.truncate");
				auto expectedCut = through ? (fork ? "next" : "start") : "user";
				auto params = jsonParse!(string[string])(request.params.toJson());
				auto expected = ["sessionId": "source"];
				if (!fork || !terminal)
					expected[fork ? "toEventId" : "eventId"] = expectedCut;
				assert(params == expected, request.params.toJson());
				JsonRpcResponse response;
				response.result = jsonParse!(typeof(response.result))(
					fork ? `{"sessionId":"child"}` : `{"removedEvents":1}`);
				connection.respond(request, response);
				drainNextTicksAndDueTimers();
				assert(finished);
			}
}

@("Copilot native write readiness follows echo and durable idle order")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (echoBeforeIdle; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		auto session = test.session;
		size_t scopeChanges, idleChanges;
		session.onNativeUndoScopeChanged = () { ++scopeChanges; };
		session.onNativeHistoryIdleChanged = () { ++idleChanges; };
		void verify(bool bound, bool idle, size_t scopes, size_t idles)
		{
			assert(session.nativeUndoScopeBound == bound && session.nativeHistoryIdle == idle);
			assert(scopeChanges == scopes && idleChanges == idles);
		}

		test.event("session.usage_checkpoint", "old");
		verify(false, false, 0, 0);
		test.connection.respond(test.request, test.success());
		drainNextTicks();
		verify(false, false, 0, 0);
		if (!echoBeforeIdle)
		{
			test.idle("old");
			verify(false, false, 0, 0);
		}
		test.echo();
		drainNextTicks();
		verify(true, false, 1, 0);
		if (echoBeforeIdle)
		{
			test.idle("old");
			verify(true, false, 1, 0);
		}
		test.event("assistant.turn_start", "start");
		verify(true, false, 1, 0);
		test.event("assistant.message", "message", `{"messageId":"m","content":"reply"}`);
		verify(true, false, 1, 0);
		test.event("assistant.turn_end", "end");
		verify(true, false, 1, 0);
		test.idle("native");
		verify(true, false, 1, 0);
		test.idle("end");
		verify(true, true, 2, 1);
		test.submit("successor");
		assert(jsonParse!SessionSendParams(test.connection.takeRequest("session.send").params.toJson()).prompt
			== "successor");
	}
}

@("Copilot native write ledger covers queues, rejection, correction, exit and echo barriers")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (ordering; ["queued", "reject", "correction", "exit", "held", "two sends", "cancelled"])
	{
		auto test = new TestCopilotEchoOrder(ordering == "cancelled", "CYDO");
		auto session = test.session;
		size_t scopeChanges, idleChanges;
		session.onNativeUndoScopeChanged = () { ++scopeChanges; };
		session.onNativeHistoryIdleChanged = () { ++idleChanges; };
		void verify(bool bound, bool idle, size_t scopes, size_t idles)
		{
			assert(session.nativeUndoScopeBound == bound && session.nativeHistoryIdle == idle, ordering);
			assert(scopeChanges == scopes && idleChanges == idles, ordering ~ toJson([scopeChanges, idleChanges]));
		}
		verify(false, false, 0, 0);
		if (ordering == "held")
		{
			test.echo();
			verify(false, false, 0, 0);
			test.connection.respond(test.request, test.success());
			drainNextTicks();
			verify(true, false, 1, 0);
		}
		else if (ordering == "reject")
		{
			test.reject();
			drainNextTicks();
			verify(true, true, 1, 1);
		}
		else if (ordering == "exit")
		{
			test.confirmedExit(0);
			drainNextTicksAndDueTimers();
			verify(true, false, 1, 0);
		}
		else
		{
			test.connection.respond(test.request, test.success());
			drainNextTicks();
			verify(false, false, 0, 0);
			if (ordering == "two sends")
			{
				test.idle("old");
				verify(false, false, 0, 0);
				test.submit("second");
				assert(test.connection.sentMessages.length == 0);
				test.echo();
				drainNextTicks();
				verify(false, false, 1, 0);
				assert(test.connection.sentMessages.length == 0);
				test.idle("native");
				auto send = test.connection.takeRequest("session.send");
				test.connection.respond(send, test.success());
				drainNextTicks();
				verify(false, false, 1, 0);
				test.event("user.message", "second", `{"content":"second"}`);
				drainNextTicks();
				verify(true, false, 2, 0);
			}
			else if (ordering == "cancelled")
			{
				bool owned;
				session.onLiveHistoryEvent = (string) { owned = true; };
				session.invalidatePendingSubmittedMessages();
				verify(false, false, 0, 0);
				test.echo();
				assert(session.core.lastDurableId == "native" && !owned && test.order.length == 0);
				verify(false, false, 0, 0);
				test.confirmedExit(0);
				drainNextTicksAndDueTimers();
				verify(true, false, 1, 0);
			}
			else
			{
				test.echo();
				drainNextTicks();
				verify(true, false, 1, 0);
				if (ordering == "queued")
				{
					test.submit("queued");
					assert(test.connection.sentMessages.length == 0);
					verify(false, false, 2, 0);
				}
				else
				{
					test.event("abort", "abort");
					test.idle("abort");
					verify(true, true, 1, 1);
					auto correction = session.correctAbortedToolCall("Interrupted");
					correction.ignoreResult();
					verify(false, false, 2, 2);
					JsonRpcResponse imported;
					imported.result = jsonParse!(typeof(imported.result))("null");
					test.connection.respond(test.connection.takeRequest("session.history.importConversation"), imported);
					drainNextTicks();
					verify(false, false, 2, 2);
					const contents = session.ledger.correction.content;
					test.event("user.message", "correction", `{"content":` ~ toJson(contents) ~ "}");
					verify(true, true, 3, 3);
				}
			}
		}
	}
}

@("Copilot live and served history anchor runs at completion")
unittest
{
	import std.algorithm : filter;
	import std.array : array;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TurnResultEvent;

	static struct Block
	{
		string id, type, text;
		bool transient, completed;
		TaskDiagnosticSeverity severity;
	}

	static struct Row
	{
		string kind, uuid;
		HistoryBoundary boundary;
		Block[] blocks;
		Row[] children;
		bool completed;
	}

	Row[] projectRows(TranslatedEvent[] events)
	{
		Row[] rows;
		Row*[string] streaming;
		Block*[string] blocks;
		Row*[] root;
		Row*[][string] children;
		Block*[][Row*] rowBlocks;
		foreach (event; events)
		{
			const ephemeral = jsonParse!SdkEvent(event.raw).ephemeral;
			switch (translatedEventHead(event.translated).type)
			{
				case "item/started":
					const item = translatedEventAs!ItemStartedEvent(event.translated);
					// reduceItemStarted gives users their own row and joins
					// assistant items to the streaming row of their parent.
					if (item.item_type == "user_message")
					{
						root ~= new Row(item.is_meta ? "meta" : "user", item.uuid, item.history_boundary,
							[Block(item.item_id, "user_message", item.content[0].text, ephemeral, true)], null, true);
						break;
					}
					const parent = item.parent_tool_use_id;
					auto row = streaming.get(parent, null);
					if (!row)
					{
						row = new Row("assistant");
						streaming[parent] = row;
						if (parent.length)
							children[parent] ~= row;
						else
							root ~= row;
					}
					auto block = new Block(item.item_id, item.item_type, item.text, ephemeral);
					rowBlocks[row] ~= block;
					blocks[item.item_id] = block;
					break;
				case "item/delta":
					const item = translatedEventAs!ItemDeltaEvent(event.translated);
					auto block = blocks[item.item_id];
					block.transient &= ephemeral;
					if (item.delta_type == "text_delta" || item.delta_type == "thinking_delta")
						block.text ~= item.content;
					break;
				case "item/completed":
					const item = translatedEventAs!ItemCompletedEvent(event.translated);
					auto block = blocks[item.item_id];
					block.transient &= ephemeral;
					block.completed = true;
					if (item.text.length)
						block.text = item.text;
					break;
				case "item/result":
					const item = translatedEventAs!ItemResultEvent(event.translated);
					blocks[item.item_id].transient &= ephemeral;
					blocks[item.item_id].text = jsonParse!string(item.content.json);
					break;
				case "agent/notice":
					// reduceTaskDiagnostic attaches a notice to the open root
					// row or appends a standalone diagnostic.
					const notice = translatedEventAs!AgentNoticeEvent(event.translated);
					auto diagnostic = new Block(notice.uuid, "diagnostic", notice.body, ephemeral, true, notice.severity);
					if (auto row = streaming.get("", null))
						rowBlocks[row] ~= diagnostic;
					else
						root ~= new Row("diagnostic", notice.uuid, HistoryBoundary.init, [*diagnostic], null, true);
					break;
				case "turn/stop":
					// reduceTurnStop stamps the current row and releases its scope.
					const stop = translatedEventAs!TurnStopEvent(event.translated);
					auto row = streaming.get(stop.parent_tool_use_id, null);
					assert(row, "Copilot stop without an open projected row");
					row.uuid = stop.uuid;
					row.boundary = stop.history_boundary;
					row.completed = true;
					streaming.remove(stop.parent_tool_use_id);
					break;
				case "turn/result":
					// reduceResultMessage closes the root stream and appends a result.
					const result = translatedEventAs!TurnResultEvent(event.translated);
					if (auto row = streaming.get("", null))
						streaming.remove("");
					root ~= new Row("result", null, HistoryBoundary.init,
						[Block(null, "result", result.result, false, true)], null, true);
					break;
				default:
					break;
			}
		}
		Row materialize(Row* row)
		{
			foreach (block; rowBlocks.get(row, null))
			{
				row.blocks ~= *block;
				foreach (child; children.get(block.id, null))
					row.children ~= materialize(child);
			}
			return *row;
		}
		foreach (row; root)
			rows ~= materialize(row);
		return rows;
	}

	Row[] durableView(Row[] rows)
	{
		Row[] durable;
		foreach (row; rows)
		{
			row.blocks = row.blocks.filter!(block => !block.transient).array;
			row.children = durableView(row.children);
			if (row.kind != "assistant" || row.blocks.length)
				durable ~= row;
			else
				assert(row.completed && !row.uuid.length && !row.boundary.anchor.length);
		}
		return durable;
	}

	SdkEvent user(string id = "u")
	{
		return historyTestEvent("user.message", id, `{"content":"prompt","messageId":` ~ toJson("sdk-" ~ id) ~ "}");
	}
	SdkEvent start(string id = "start") { return historyTestEvent("assistant.turn_start", id); }
	SdkEvent end(string id = "end") { return historyTestEvent("assistant.turn_end", id); }
	SdkEvent checkpoint(string id = "checkpoint") { return historyTestEvent("session.usage_checkpoint", id); }
	SdkEvent idle(string parent = "end", string id = null)
	{
		return historyTestEvent("session.idle", id.length ? id : "idle-" ~ parent, "{}", true, parent);
	}
	SdkEvent abort() { return historyTestEvent("abort", "abort"); }
	SdkEvent delta(string id = "m", string text = "partial", bool reasoning = false)
	{
		return historyTestEvent(reasoning ? "assistant.reasoning_delta" : "assistant.message_delta",
			"delta-" ~ id, "{" ~ toJson(reasoning ? "reasoningId" : "messageId") ~ ":" ~ toJson(id)
			~ `,"deltaContent":` ~ toJson(text) ~ "}", true);
	}
	SdkEvent message(string id = "m", string text = "reply", string extra = null)
	{
		return historyTestEvent("assistant.message", "message-" ~ id,
			`{"messageId":` ~ toJson(id) ~ `,"content":` ~ toJson(text) ~ extra ~ "}");
	}
	SdkEvent tool(string id = "tool", string agent = null)
	{
		return historyTestAgentEvent(agent, "tool.execution_start", "tool-start-" ~ id,
			`{"toolCallId":` ~ toJson(id) ~ `,"toolName":"bash"}`);
	}
	SdkEvent completed(string id = "tool", string agent = null)
	{
		return historyTestAgentEvent(agent, "tool.execution_complete", "tool-end-" ~ id,
			`{"toolCallId":` ~ toJson(id) ~ `,"success":true,"result":"output"}`);
	}

	Block text(string id = "m", string contents = "reply", bool transient = false)
	{
		return Block("cp-text-" ~ id, "text", contents, transient, true);
	}
	Block thought(string contents, bool transient = false)
	{
		return Block("cp-think-r", "thinking", contents, transient, true);
	}
	Block toolBlock(string id = "tool", string contents = "output")
	{
		return Block(id, "tool_use", contents, false, true);
	}
	Row userRow(string id = "u")
	{
		return Row("user", id, HistoryBoundary(id, HistoryBoundaryKind.user),
			[Block("cp-user-" ~ id, "user_message", "prompt", false, true)], null, true);
	}
	Row assistant(string uuid, string id, Block[] blocks, Row[] children = null)
	{
		return Row("assistant", uuid, id.length
			? HistoryBoundary("through:" ~ id, HistoryBoundaryKind.agent_turn) : HistoryBoundary.init,
			blocks, children, true);
	}
	Row result(string contents = "reply")
	{
		return Row("result", null, HistoryBoundary.init, [Block(null, "result", contents, false, true)], null, true);
	}

	static struct RunAnchors { string user, agent; }

	RunAnchors[] runAnchors(Row[] rows)
	{
		RunAnchors[] runs;
		bool open;
		foreach (row; rows)
		{
			if (row.kind == "user")
			{
				assert(!open);
				runs ~= RunAnchors(row.boundary.anchor);
				open = true;
			}
			else if (row.boundary.kind == HistoryBoundaryKind.agent_turn)
			{
				assert(open && row.kind == "assistant" && !runs[$ - 1].agent.length);
				runs[$ - 1].agent = row.boundary.anchor;
			}
			else if (row.kind == "result")
			{
				assert(open);
				open = false;
			}
		}
		assert(!open);
		return runs;
	}

	void check(string name, SdkEvent[] events, Row[] expected, Row[] expectedLive = null,
		bool[string] overlap = null, bool prequeueSecond = false, bool transientTail = false, bool servedOnly = false)
	{
		string predecessor;
		foreach (ref event; events)
		{
			if (!event.parentId.length)
				event.parentId = predecessor;
			if (!event.ephemeral)
				predecessor = event.id;
		}
		auto served = projectRows((new CopilotAgent).translatePersistedHistory(
			events.filter!(event => !event.ephemeral).array, overlap).events);
		assert(durableView(served) == served, name);
		assert(served == expected, name ~ ": " ~ toJson(served));
		if (servedOnly)
		{
			assert(runAnchors(served) == runAnchors(expected.dup), name);
			return;
		}
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = new CopilotSession(server, "corpus", "", ".", null, "CYDO");
		session.onSessionStarted("", ".");
		TranslatedEvent[] live;
		session.onOutput = (row) { live ~= row; };
		size_t notifications;
		session.onNativeUndoScopeChanged = () { ++notifications; };
		size_t expectedNotifications;
		bool owned;
		foreach (event; events)
		{
			if (event.type == "user.message" && !isImportedCorrection(jsonParse!CpUserMsgData(event.data.toJson())))
			{
				owned = (event.id in overlap) !is null;
				if (owned)
					continue;
				if (!prequeueSecond || event.id != "u2")
				{
					session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
					++expectedNotifications;
				}
				auto reply = TestCopilotEchoOrder.success();
				reply.result = jsonParse!(typeof(reply.result))(toJson(["messageId": "sdk-" ~ event.id]));
				connection.respond(connection.takeRequest("session.send"), reply);
				drainNextTicks();
				assert(!session.nativeUndoScopeBound);
				if (prequeueSecond && event.id == "u")
				{
					session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
					session.handleEvent(idle("startup"));
					assert(connection.sentMessages.length == 0);
				}
				++expectedNotifications; // Published native echo.
			}
			else if (event.type == "user.message")
			{
				session.correctAbortedToolCall("Interrupted").ignoreResult();
				JsonRpcResponse reply;
				reply.result = jsonParse!(typeof(reply.result))("null");
				connection.respond(connection.takeRequest("session.history.importConversation"), reply);
				drainNextTicks();
				expectedNotifications += 2;
			}
			if (!owned)
			{
				auto oldLength = live.length;
				session.handleEvent(event);
				drainNextTicks();
				// Closing on the next echo coalesces the stamp and echo notification.
				if (event.type != "user.message")
					foreach (row; live[oldLength .. $])
						if (row.turnBoundary.anchor.length)
							++expectedNotifications;
				assert(notifications == expectedNotifications, name);
			}
		}
		size_t rootStop = size_t.max;
		foreach (ref row; live)
		{
			switch (translatedEventHead(row.translated).type)
			{
				case "turn/stop":
					auto stop = translatedEventAs!TurnStopEvent(row.translated);
					assert(!stop.history_boundary.anchor.length, name);
					if (!stop.parent_tool_use_id.length && !stop.is_sidechain)
						rootStop = &row - live.ptr;
					break;
				case "turn/result":
					if (row.turnBoundary.anchor.length)
					{
						assert(rootStop != size_t.max, name);
						auto stop = translatedEventAs!TurnStopEvent(live[rootStop].translated);
						assert(stop.uuid.length, name);
						stop.history_boundary = row.turnBoundary;
						live[rootStop].translated = toJson(stop);
					}
					rootStop = size_t.max;
					break;
				default:
					break;
			}
		}
		auto projected = projectRows(live);
		durableView(projected);
		auto liveAnchors = runAnchors(projected);
		auto servedAnchors = runAnchors(served);
		if (transientTail)
		{
			assert(liveAnchors.length == 1 && servedAnchors.length == 1);
			assert(!liveAnchors[0].agent.length && servedAnchors[0].agent.length);
			liveAnchors[0].agent = servedAnchors[0].agent;
		}
		assert(liveAnchors == servedAnchors, name);
		assert(projected == (expectedLive is null ? expected : expectedLive), name ~ ": " ~ toJson(projected));
	}

	check("stream and checkpoint", [user(), start(), delta(), message(), end(), checkpoint(), idle("checkpoint")],
		[userRow(), assistant("message-m", "end", [text()]), result()]);
	check("final only", [user(), start(), message(), end(), idle()],
		[userRow(), assistant("message-m", "end", [text()]), result()]);
	check("mixed text/tool and second sub-turn",
		[user(), start(), delta(), message(), tool(), completed(), end(), start("next"), message("next", "final"), end("last"), idle("last")],
		[userRow(), assistant("message-m", null, [text(), toolBlock()]),
			assistant("message-next", "last", [text("next", "final")]), result("final")]);
	check("tool-only", [user(), start(), message("m", ""), tool(), completed(), end(),
		start("next"), message("next"), end("last"), idle("last")],
		[userRow(), assistant("message-m", null, [toolBlock()]),
			assistant("message-next", "last", [text("next")]), result()]);
	check("interrupted tool with message", [user(), start(), message("m", ""), tool(), abort(),
		historyTestEvent("agent.interrupted", "interrupt", "{}", true), end(), idle()],
		[userRow(), assistant("message-m", "end", [toolBlock("tool", "")]), result("")]);
	check("interrupted tool without message", [user(), start(), tool(), abort(), end(), idle()],
		[userRow(), assistant("end", "end", [toolBlock("tool", "")]), result("")]);
	check("stalled", [user(), start(), abort(), end(), idle()], [userRow(), result("")]);
	check("transient text", [user(), start(), delta(), abort(), end(), idle()],
		[userRow(), result("")], [userRow(), assistant(null, null, [text("m", "partial", true)]), result("")]);
	check("transient reasoning", [user(), start(), delta("r", "partial", true), abort(), end(), idle()],
		[userRow(), result("")], [userRow(), assistant(null, null, [thought("partial", true)]), result("")]);
	check("empty final message", [user(), start(), message("m", ""), end(), idle()], [userRow(), result("")]);

	auto heavy = [user()];
	auto heavyRows = [userRow()];
	foreach (step; ["one", "two", "three"])
	{
		auto a = step ~ "-a", b = step ~ "-b";
		heavy ~= [start(step), tool(a), tool(b), completed(b), completed(a)];
		auto blocks = [toolBlock(a), toolBlock(b)];
		if (step == "three")
		{
			heavy ~= message();
			blocks ~= text();
		}
		heavy ~= end("end-" ~ step);
		heavyRows ~= assistant(step == "three" ? "message-m" : "end-" ~ step, step == "three" ? "end-three" : null, blocks);
	}
	check("parallel tools", heavy ~ idle("end-three"), heavyRows ~ result());
	check("checkpoints before and after idle", [user(), start(), message(), end(), checkpoint(), idle("checkpoint"), checkpoint("late")],
		[userRow(), assistant("message-m", "end", [text()]), result()]);
	auto first = [user(), start(), message(), end(), idle()];
	auto firstRows = [userRow(), assistant("message-m", "end", [text()]), result()];
	auto second = [user("u2"), start("s2"), message("m2"), end("end2"), idle("end2")];
	auto secondRows = [userRow("u2"), assistant("message-m2", "end2", [text("m2")]), result()];
	check("back-to-back with duplicate stale idle", first ~ second[0] ~ idle("end", "idle-stale") ~ second[1 .. $],
		firstRows ~ secondRows);
	check("first idle arrives only after the second echo", first[0 .. $ - 1] ~ second[0] ~ idle() ~ second[1 .. $],
		firstRows ~ secondRows, null, null, false, false, true);
	check("prequeued send waits for the matching idle", first ~ second,
		firstRows ~ secondRows, null, null, true);
	check("killed tool before a later run",
		[user(), start(), message("m", ""), tool(), historyTestEvent("session.resume", "resume"), completed()] ~ second,
		[userRow(), assistant(null, null, [toolBlock()]), result("")] ~ secondRows, null, null, false, false, true);
	check("late completion", [user(), start(), tool(), end(), completed(), idle("tool-end-tool")],
		[userRow(), assistant("end", "end", [toolBlock()]), result("")]);
	auto reasoning = historyTestEvent("assistant.reasoning", "reason",
		`{"reasoningId":"r","content":"thought"}`);
	check("durable reasoning", [user(), start(), delta("r", "partial", true), reasoning, message(), end(), idle()],
		[userRow(), assistant("message-m", "end", [thought("thought"), text()]), result()]);
	check("multiple message chunks", [user(), start(), message("m", "first", `,"chunkIndex":0,"chunkCount":2`),
		message("m2", "second", `,"chunkIndex":1,"chunkCount":2`), end(), idle()],
		[userRow(), assistant("message-m", "end", [text("m", "first"), text("m2", "second")]), result("second")]);
	enum correctionText = "[CYDO: Aborted tool call correction]\n\nInterrupted\n\n[/CYDO]";
	auto correction = historyTestEvent("user.message", "correction", `{"content":` ~ toJson(correctionText) ~ "}");
	check("import correction", [user(), start(), correction, message(), end(), idle()],
		[userRow(), Row("meta", "correction", HistoryBoundary.init,
			[Block("cp-user-correction", "user_message", correctionText, false, true)], null, true),
			assistant("message-m", "end", [text()]), result()], null, null, false, false, true);
	auto betweenRunsCorrection = Row("meta", "correction", HistoryBoundary.init,
		[Block("cp-user-correction", "user_message", correctionText, false, true)], null, true);
	check("import correction between runs", first ~ correction ~ second,
		firstRows[0 .. $ - 1] ~ betweenRunsCorrection ~ firstRows[$ - 1 .. $] ~ secondRows,
		firstRows ~ betweenRunsCorrection ~ secondRows);
	auto warning = historyTestEvent("session.warning", "warn", `{"warningType":"test","message":"Warning"}`);
	auto warningRow = Row("diagnostic", "warn", HistoryBoundary.init,
		[Block("warn", "diagnostic", "Warning", false, true, TaskDiagnosticSeverity.warning)], null, true);
	auto speculative = assistant(null, null, [text("m", "partial", true)]);
	auto replyRow = assistant("message-m", "end", [text()]);
	check("warning separates speculative text from the durable reply",
		[user(), start(), delta(), warning, message(), end(), idle()],
		[userRow(), warningRow, replyRow, result()],
		[userRow(), assistant("message-m", "end", [text(), warningRow.blocks[0]]), result()]);
	auto correctionRow = Row("meta", "correction", HistoryBoundary.init,
		[Block("cp-user-correction", "user_message", correctionText, false, true)], null, true);
	check("correction separates speculative text from the durable reply",
		[user(), start(), delta(), correction, message(), end(), idle()],
		[userRow(), correctionRow, replyRow, result()], null, null, false, false, true);
	check("warning joins the durable root after text has completed",
		[user(), start(), delta(), message(), warning, end(), idle()],
		[userRow(), assistant("message-m", "end", [text(), warningRow.blocks[0]]), result()]);

	auto firstError = historyTestEvent("session.error", "error1", `{"message":"First error"}`);
	auto secondError = historyTestEvent("session.error", "error2", `{"message":"Second error"}`);
	auto firstErrorRow = Row("diagnostic", "error1", HistoryBoundary.init,
		[Block("error1", "diagnostic", "First error", false, true, TaskDiagnosticSeverity.error)], null, true);
	auto secondErrorRow = Row("diagnostic", "error2", HistoryBoundary.init,
		[Block("error2", "diagnostic", "Second error", false, true, TaskDiagnosticSeverity.error)], null, true);
	check("durable errors remain separate across a speculative delta",
		[user(), start(), firstError, delta(), secondError, message(), end(), idle()],
		[userRow(), firstErrorRow, secondErrorRow, replyRow, result()],
		[userRow(), firstErrorRow, assistant("message-m", "end", [text(), secondErrorRow.blocks[0]]), result()]);

	auto agentStart = historyTestAgentEvent("agent", "subagent.started", "agent-start", `{"toolCallId":"tool"}`);
	auto nestedEnd = historyTestAgentEvent("agent", "assistant.turn_end", "nested-end");
	check("subagent", [user(), start(), tool(), agentStart,
		historyTestAgentEvent("agent", "assistant.turn_start", "nested"),
		tool("child", "agent"), nestedEnd, completed("child", "agent"), completed(), end(), idle()],
		[userRow(), assistant("end", "end", [toolBlock()],
			[assistant(null, null, [toolBlock("child")])]), result("")]);
	check("served excludes live-owned root", first ~ second, firstRows, null, ["u2": true]);
	check("transient reasoning with text", [user(), start(), delta("r", "partial", true), delta(), message(), end(), idle()],
		firstRows, [userRow(), assistant("message-m", "end", [thought("partial", true), text()]), result()]);
	check("transient text with durable tool", [user(), start(), delta(), tool(), abort(), end(), idle()],
		[userRow(), assistant("end", "end", [toolBlock("tool", "")]), result("")],
		[userRow(), assistant("end", "end", [text("m", "partial", true), toolBlock("tool", "")]), result("")]);
	check("empty trailing sub-turn",
		first[0 .. $ - 1] ~ [start("tail"), abort(), end("tail-end"), idle("tail-end")],
		[userRow(), assistant("message-m", "tail-end", [text()]), result()]);
	check("transient tail withholds the live anchor",
		[user(), start(), tool(), completed(), end(), start("tail"), delta(), abort(), end("tail-end"), idle("tail-end")],
		[userRow(), assistant("end", "tail-end", [toolBlock()]), result("")],
		[userRow(), assistant("end", null, [toolBlock()]), speculative, result("")], null, false, true);
	check("crashed tail withholds the run anchor",
		first[0 .. $ - 1] ~ [start("tail"), tool()] ~ second,
		[userRow(), assistant("message-m", null, [text()]), assistant(null, null, [toolBlock("tool", "")]), result()]
			~ secondRows, null, null, false, false, true);
	check("nested last stop leaves the stamp on the root",
		[user(), start(), tool(), agentStart, end(),
			historyTestAgentEvent("agent", "assistant.turn_start", "nested"),
			tool("child", "agent"), nestedEnd, completed(), idle("tool-end-tool")],
		[userRow(), assistant("end", "end", [toolBlock()], [assistant(null, null, [toolBlock("child", "")])]), result("")]);
	check("abort without turn start", [user(), abort(), idle("abort")], [userRow(), result("")]);

	auto interrupted = CopilotHistoryCore(new CopilotAgentScopes);
	interrupted.systemKeyword = "SYSTEM";
	foreach (event; first[0 .. $ - 1])
		interrupted.feed(event);
	assert(interrupted.interruptRun().length == 0 && !interrupted.runOpen);
}

@("Copilot enforces ephemeral routing and recognizes native lifecycle records")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	auto delta = historyTestEvent("assistant.message_delta", "delta", `{"messageId":"m","deltaContent":"hello"}`, true);
	assertThrown!AssertError(core.feed(delta));
	assertThrown!AssertError((new CopilotAgent).translatePersistedHistory([delta], null));
	foreach (type; ["session.tool_baseline", "session.usage_record",
		"session.request_body_compression_disabled", "session.shutdown",
		"permission.requested", "permission.completed"])
		assert(core.feed(historyTestEvent(type, "record")).length == 0);
	assert(core.feed(historyTestEvent("unexpected.native.event", "unknown")).length == 1);
}

version (unittest)
package(cydo) final class TestCopilotHistorySdk
{
	ProcessLaunch launch;
	string pidPath;
	string eofPath;
	string releasePath;
	string truncatePath;

	this(string directory, string mode, string fault = "success")
	{
		import core.sys.posix.sys.stat : chmod;
		import std.exception : errnoEnforce;
		import std.file : write;
		import std.string : toStringz;

		launch = testLaunch(executable: buildPath(directory, "copilot")).launch;
		pidPath = launch.executablePath ~ ".pid";
		eofPath = launch.executablePath ~ ".eof";
		releasePath = launch.executablePath ~ ".release";
		truncatePath = launch.executablePath ~ ".truncate";
		write(launch.executablePath, "#!" ~ resolveExecutablePath("node", null) ~ "\n"
			~ "const mode = " ~ toJson(mode) ~ ";\n"
			~ "const fault = " ~ toJson(fault) ~ ";\n" ~ q"JS
const assert = require("node:assert/strict");
const fs = require("node:fs");
assert.deepEqual(process.argv.slice(2), ["--headless", "--no-auto-update", "--stdio"]);
fs.writeFileSync(process.argv[1] + ".pid", String(process.pid));
const methods = mode === "fork"
  ? ["ping", "sessions.fork"]
  : mode === "read"
  ? ["ping", "sessions.readPersistedEvents"]
  : ["ping", "auth.getStatus", "session.resume", "models.list", "sessions.readPersistedEvents", "session.history.truncate"];
const results = {
  ping: { message: "ready", protocolVersion: 4 },
  "sessions.readPersistedEvents": {
    cursorStatus: "ok",
    events: [{ type: "user.message", id: "prompt", timestamp: "2026-07-24T00:00:01Z", data: { content: "history prompt" } }],
  },
  "sessions.fork": { sessionId: "fork-child" },
  "auth.getStatus": { isAuthenticated: true, login: "test" },
  "session.resume": { sessionId: "source" },
  "models.list": { models: [] },
  "session.history.truncate": { removedEvents: 1 },
};
function waitForRelease() {
  const gate = setInterval(() => {
    if (fs.existsSync(process.argv[1] + ".release")) {
      clearInterval(gate);
      process.stdin.destroy();
    }
  }, 10);
}
if (mode !== "resume") waitForRelease();
let buffer = Buffer.alloc(0);
let sequence = 0;
process.stdin.on("data", chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  while (buffer.length) {
    const headerEnd = buffer.indexOf("\r\n\r\n");
    if (headerEnd < 0) return;
    const length = Number(buffer.subarray(0, headerEnd).toString().split(":")[1]);
    const start = headerEnd + 4;
    if (buffer.length < start + length) return;
    const request = JSON.parse(buffer.subarray(start, start + length));
    buffer = buffer.subarray(start + length);
    const method = methods[sequence++];
    assert.equal(request.method, method);
    assert.equal(request.id, sequence);
    if (method === "sessions.fork") {
      assert.deepEqual(request.params, { sessionId: "source", toEventId: "prompt" });
    }
    if (method === "session.resume") {
      assert.equal(request.params.sessionId, "source");
      assert.ok(!Object.hasOwn(request.params, "mcpServers"));
    }
    if (method === "session.history.truncate")
      assert.deepEqual(request.params, { sessionId: "source", eventId: "user" });
    const response = { jsonrpc: "2.0", id: request.id, result: results[method] };
    if (method === "ping") {
      if (fault === "stdoutLoss") {
        fs.closeSync(1);
        return;
      }
      if (fault === "pingError") {
        delete response.result;
        response.error = { code: -32603, message: "ping refused" };
      }
      if (fault === "protocolMismatch")
        response.result = { protocolVersion: 3 };
      if (fault === "malformedPing")
        response.result = "not an object";
    } else if (fault === "rpcError" ||
               (method === "session.history.truncate" && fault === "rejectTruncate")) {
      delete response.result;
      response.error = { code: -32603, message: "operation refused" };
    }
    const reply = JSON.stringify(response);
    const send = () => fs.writeSync(1, `Content-Length: ${Buffer.byteLength(reply)}\r\n\r\n${reply}`);
    if (method === "session.history.truncate" && fault === "holdTruncateReply") {
      fs.writeFileSync(process.argv[1] + ".truncate", "");
      const gate = setInterval(() => {
        if (fs.existsSync(process.argv[1] + ".release")) {
          clearInterval(gate);
          send();
        }
      }, 10);
    } else {
      send();
    }
    if (method === "session.resume" && response.result) {
      const marker = JSON.stringify({
        jsonrpc: "2.0", method: "session.event", params: {
          sessionId: "source", event: { type: "session.resume", id: "resume", data: {} },
        },
      });
      fs.writeSync(1, `Content-Length: ${Buffer.byteLength(marker)}\r\n\r\n${marker}`);
    }
    if (fault === "replyRace" && method !== "ping")
      process.kill(process.pid, "SIGKILL");
  }
});
process.stdin.on("end", () => {
  fs.writeFileSync(process.argv[1] + ".eof", "");
  if (mode === "resume") {
    assert.equal(sequence, methods.length);
    if (fault !== "holdTruncateReply") waitForRelease();
  }
});
JS");
		errnoEnforce(chmod(launch.executablePath.toStringz, 448) == 0);
	}
}

version (unittest) private Promise!DriverHistory testColdCopilotRead(CopilotAgent agent, ProcessLaunch launch)
{
	import cydo.agent.contract : DriverHistoryLockPolicy;

	return agent.loadHistory("source", launch.nativeHistoryProfile, delegate AgentSession() => null, delegate const(bool[string])() => null,
		() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, SessionConfig.init)));
}

version (linux)
@("Copilot cold fork and read settle only after their SDK host is reaped")
unittest
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : kill;
	import cydo.agent.process : liveAgentProcesses, withAgentProcessRegistryForTest;
	import cydo.foundation.testing : HangGuard;
	import std.algorithm : startsWith;
	import std.file : exists, readText, write;

	foreach (mode; ["fork", "read"])
	foreach (fault; ["pingError", "protocolMismatch", "malformedPing", "stdoutLoss",
		"rpcError", "success", "replyRace"])
		withAgentProcessRegistryForTest({
			auto dir = TestDir("copilot-cold-history");
			auto fixture = new TestCopilotHistorySdk(dir.path, mode, fault);
			auto guard = HangGuard("Copilot cold " ~ mode ~ ": " ~ fault,
				{ write(fixture.releasePath, ""); });
			scope (exit) guard.cancel();

			auto agent = new CopilotAgent;
			auto operation = mode == "fork"
				? agent.coldForkHistory("source", HistoryBoundary("prompt", HistoryBoundaryKind.user), fixture.launch)
				: testColdCopilotRead(agent, fixture.launch).then((DriverHistory history) {
					assert(history.nativeTurnIds == ["prompt"] && history.events.length == 2);
					auto prompt = translatedEventAs!ItemStartedEvent(history.events[0].translated);
					assert(prompt.uuid == "prompt" && prompt.item_type == "user_message");
					assert(translatedEventAs!TurnResultEvent(history.events[1].translated).type == "turn/result");
					assert(prompt.content.length == 1);
					return prompt.content[0].text;
				});
			string value, failure;
			void checkReaped()
			{
				guard.cancel();
				auto pid = readText(fixture.pidPath).to!int;
				assert(kill(pid, 0) == -1 && errno == ESRCH && liveAgentProcesses().length == 0);
				assert(!exists(fixture.releasePath));
			}
			operation.then((string result) { checkReaped(); value = result; },
				(Exception error) { checkReaped(); failure = error.msg; }).ignoreResult();
			socketManager.loop();
			guard.assertNotFired();

			switch (fault)
			{
			case "success", "replyRace":
				assert(failure is null && value == (mode == "fork" ? "fork-child" : "history prompt"), failure);
				break;
			case "pingError": assert(failure == "ping refused", failure); break;
			case "protocolMismatch":
				assert(failure == "Copilot CLI speaks SDK protocol 3; CyDo requires protocol 4 (Copilot CLI 1.0.123 or newer)", failure);
				break;
			case "malformedPing":
				assert(failure == "Can't parse PingResult from string", failure);
				break;
			case "stdoutLoss": assert(failure.startsWith("JSON-RPC connection closed: "), failure); break;
			case "rpcError": assert(failure == "operation refused", failure); break;
			default: assert(0);
			}
		});
}

version (linux)
@("A cold Copilot startup failure completes the agent registry drain")
unittest
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : kill;
	import cydo.agent.process : closeAgentProcesses, liveAgentProcesses, withAgentProcessRegistryForTest;
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, readText, write;

	foreach (fault; ["pingError", "stdoutLoss"])
		withAgentProcessRegistryForTest({
			auto dir = TestDir("copilot-cold-drain");
			auto fixture = new TestCopilotHistorySdk(dir.path, "fork", fault);
			auto guard = HangGuard("Copilot cold drain: " ~ fault, { write(fixture.releasePath, ""); });
			scope (exit) guard.cancel();
			auto fork = (new CopilotAgent).coldForkHistory("source",
				HistoryBoundary("prompt", HistoryBoundaryKind.user), fixture.launch);
			bool rejected, drained;
			fork.then((string) { assert(0, "Unexpected fork success"); },
				(Exception) { rejected = true; }).ignoreResult();
			closeAgentProcesses().then({
				const pid = readText(fixture.pidPath).to!int;
				assert(kill(pid, 0) == -1 && errno == ESRCH && liveAgentProcesses().length == 0);
				drained = true;
				guard.cancel();
			}).ignoreResult();
			socketManager.loop();
			guard.assertNotFired();
			assert(rejected && drained && !exists(fixture.releasePath));
		});
}

version (linux)
@("Cold Copilot spawn failures reject fork and history promises")
unittest
{
	import cydo.agent.process : closeAgentProcesses, killAllAgentProcesses, liveAgentProcesses,
		withAgentProcessRegistryForTest;
	import cydo.foundation.testing : HangGuard;

	foreach (draining; [false, true])
		withAgentProcessRegistryForTest({
			auto dir = TestDir("copilot-cold-spawn-failure");
			auto launch = testLaunch(executable: buildPath(dir.path, "missing-copilot")).launch;
			if (draining)
				closeAgentProcesses().ignoreResult();

			auto guard = HangGuard("Copilot cold spawn failure", { killAllAgentProcesses(); });
			scope (exit) guard.cancel();
			auto agent = new CopilotAgent;
			size_t rejected;
			void checkFailure(Exception error)
			{
				if (draining)
					assert(error.msg == "agent spawn during shutdown", error.msg);
				++rejected;
				if (rejected == 2)
					guard.cancel();
			}
			agent.coldForkHistory("source", HistoryBoundary("prompt", HistoryBoundaryKind.user), launch)
				.then((string) { assert(0, "Unexpected fork success"); }, &checkFailure).ignoreResult();
			testColdCopilotRead(agent, launch)
				.then((DriverHistory) { assert(0, "Unexpected history success"); }, &checkFailure).ignoreResult();
			socketManager.loop();
			guard.assertNotFired();
			assert(rejected == 2 && liveAgentProcesses().length == 0);
		});
}

@("The SDK permission route advances live durable order without emitting a row")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder(false);
	TranslatedEvent[] rows;
	test.session.onOutput = (row) { rows ~= row; };
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	drainNextTicks();
	assert(rows.length == 1);
	test.event("permission.requested", "permission", `{"requestId":"permission-id"}`);
	auto reply = test.connection.takeRequest("session.permissions.handlePendingPermissionRequest");
	assert(test.session.core.lastDurableId == "permission" && rows.length == 1);
	test.connection.respond(reply, test.success());
	test.idle("native");
	assert(test.session.core.runOpen && rows.length == 1);
	test.idle("permission");
	assert(!test.session.core.runOpen && rows.length == 2);
}

@("Copilot extracts notification text from the authoritative live and served reply")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder(false);
	auto agent = new CopilotAgent;
	string[] live;
	test.session.onOutput = (row) {
		auto text = agent.extractAssistantText(row.translated);
		if (text.length)
			live ~= text;
	};
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	drainNextTicks();
	test.session.handleEvent(historyTestEvent("assistant.message_delta", "delta",
		`{"messageId":"m","deltaContent":"Last durable"}`, true));
	test.event("assistant.message", "message", `{"messageId":"m","content":"Last durable reply"}`);
	test.event("assistant.turn_end", "end");
	test.idle("end");
	test.submit("second");
	test.connection.respond(test.connection.takeRequest("session.send"), test.success());
	drainNextTicks();
	test.event("user.message", "second", `{"content":"second"}`);
	drainNextTicks();
	test.session.handleEvent(historyTestEvent("assistant.message_delta", "partial",
		`{"messageId":"partial","deltaContent":"interrupted"}`, true));
	test.event("assistant.turn_end", "end2");
	assert(live == ["Last durable reply"]);

	auto served = agent.translatePersistedHistory([
		historyTestEvent("user.message", "native", `{"content":"prompt"}`),
		historyTestEvent("assistant.message", "message", `{"messageId":"m","content":"Last durable reply"}`),
		historyTestEvent("assistant.turn_end", "end"),
	], null);
	string[] replayed;
	foreach (row; served.events)
	{
		auto text = agent.extractAssistantText(row.translated);
		if (text.length)
			replayed ~= text;
	}
	assert(replayed == live);
}

@("Copilot settles policy and pre-echo errors by SDK message ID")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (terminalFirst; [false, true])
	foreach (warning; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		string[] echoes, notices;
		test.session.onOutput = (row) {
			auto head = translatedEventHead(row.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				echoes ~= translatedEventAs!ItemStartedEvent(row.translated).correlation_id;
			if (head.type == "agent/notice")
				notices ~= translatedEventAs!AgentNoticeEvent(row.translated).body;
		};
		auto event = historyTestEvent(warning ? "session.warning" : "session.error", "failed",
			`{"warningType":"policy_blocked","originatingMessageId":"blocked-id","message":"Blocked"}`, warning);
		auto reply = test.success();
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"blocked-id"}`);
		if (terminalFirst)
			test.session.handleEvent(event); // The SDK can send the outcome before the reply.
		test.connection.respond(test.request, reply);
		drainNextTicks();
		if (!terminalFirst)
		{
			assert(test.order.length == 0 && test.rejections.length == 0 && notices.length == 0);
			test.session.handleEvent(event);
			drainNextTicks();
		}
		assert(test.order.length == 0 && test.rejections == ["Blocked"]);
		assert(notices == ["Blocked"] && echoes.length == 0);
		test.idle(warning ? "startup" : "failed");
		assert(test.session.nativeUndoScopeBound && test.session.nativeHistoryIdle);
		test.submit("distinct", "second");
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"distinct-id"}`);
		test.connection.respond(test.connection.takeRequest("session.send"), reply);
		drainNextTicks();
		test.event("user.message", "distinct-echo", `{"content":"distinct","messageId":"distinct-id"}`);
		drainNextTicks();
		assert(echoes == ["second"] && test.session.nativeUndoScopeBound);
	}
}

@("Identical Copilot sends are echoed by SDK identity")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCopilotEchoOrder(false);
	string[] echoes;
	test.session.onOutput = (row) {
		auto head = translatedEventHead(row.translated);
		if (head.type == "item/started" && head.item_type == "user_message")
			echoes ~= translatedEventAs!ItemStartedEvent(row.translated).correlation_id;
	};
	test.submit("prompt", "second");
	test.idle("startup");
	assert(test.connection.sentMessages.length == 0);
	auto reply = test.success();
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"first-id"}`);
	test.connection.respond(test.request, reply);
	drainNextTicks();
	test.event("user.message", "first-event", `{"content":"prompt","messageId":"first-id"}`);
	drainNextTicks();
	assert(!test.session.nativeUndoScopeBound && echoes == ["nonce"]);
	test.idle("first-event");
	auto second = test.connection.takeRequest("session.send");
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"second-id"}`);
	test.connection.respond(second, reply);
	drainNextTicks();
	test.event("user.message", "second-event", `{"content":"prompt","messageId":"second-id"}`);
	drainNextTicks();
	assert(echoes == ["nonce", "second"] && test.session.nativeUndoScopeBound);
}

@("A Copilot send without a correlated echo rejects on exit")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (replyFirst; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		if (replyFirst)
			test.connection.respond(test.request, test.success());
		else
			test.echo();
		test.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(test.order == ["exit"] && test.rejections.length == 1);
	}
}

@("Copilot process death settles the unanswered and the queued send")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false);
	test.submit("next", "next-nonce");
	assert(test.order.length == 0 && test.rejections.length == 0);
	test.confirmedExit(137);
	drainNextTicksAndDueTimers();
	assert(test.order == ["exit"] && test.rejections.length == 2);
}

version (unittest) private void queueCopilotSuccessorAfterTerminal(TestCopilotEchoOrder test, bool warning)
{
	import cydo.foundation.testing : drainNextTicks;

	auto reply = test.success();
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"blocked-id"}`);
	test.connection.respond(test.request, reply);
	drainNextTicks();
	test.submit("next", "next-nonce");
	test.session.handleEvent(historyTestEvent(warning ? "session.warning" : "session.error", "blocked",
		`{"warningType":"policy_blocked","originatingMessageId":"blocked-id","message":"Blocked"}`, warning));
}

version (unittest) private SdkEvent acceptCopilotSuccessor(TestCopilotEchoOrder test)
{
	import cydo.foundation.testing : drainNextTicks;

	auto reply = test.success();
	reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"next-id"}`);
	test.connection.respond(test.connection.takeRequest("session.send"), reply);
	drainNextTicks();
	return historyTestEvent("user.message", "next-journal-event", `{"content":"next","messageId":"next-id"}`);
}

@("A blocked Copilot send leaves the task turn open when the next send is queued")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (warning; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		size_t results;
		string[] confirmed;
		test.session.onNativeSessionPersisted = (string id) { confirmed ~= id; };
		test.session.onOutput = (row) {
			if (translatedEventHead(row.translated).type == "turn/result")
				++results;
		};
		queueCopilotSuccessorAfterTerminal(test, warning);
		drainNextTicksAndDueTimers();
		assert(test.rejections == ["Blocked"] && results == 0 && !test.session.nativeUndoScopeBound);
		auto persisted = acceptCopilotSuccessor(test);
		test.event("user.message", "next-echo", `{"content":"next","messageId":"next-id"}`);
		test.event("assistant.message", "reply", `{"messageId":"r","content":"reply"}`);
		test.event("assistant.turn_end", "end");
		test.idle("end");
		drainNextTicksAndDueTimers();
		assert(results == 1 && test.session.nativeHistoryIdle);
		assert(confirmed.length == 0);

		auto request = test.connection.takeRequest("sessions.readPersistedEvents");
		assert(jsonParse!PersistedEventsRequest(request.params.toJson()).sessionId == "echo-order");
		JsonRpcResponse response;
		response.result = jsonParse!(typeof(response.result))(toJson(PersistedEventsPage!SdkEvent(
			events: [persisted], cursorStatus: "ok")));
		test.connection.respond(request, response);
		drainNextTicksAndDueTimers();
		assert(confirmed == ["echo-order"]);
	}
}

@("Orderly Copilot exit confirms persistence from the successor to a blocked send")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (warning; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		string[] confirmed;
		test.session.onNativeSessionPersisted = (string id) { confirmed ~= id; };
		queueCopilotSuccessorAfterTerminal(test, warning);
		auto persisted = acceptCopilotSuccessor(test);

		auto reply = new Promise!(SdkEvent[]);
		size_t reads;
		test.session.readFirstPromptAfterExit_ = () {
			++reads;
			return reply;
		};
		test.session.end(EndMode.terminate);
		drainNextTicksAndDueTimers();
		assert(reads == 0 && confirmed.length == 0);
		assert(test.order.length == 0);

		test.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(reads == 1 && confirmed.length == 0);
		assert(test.order.length == 0);
		reply.fulfill([persisted]);
		drainNextTicksAndDueTimers();
		assert(reads == 1 && confirmed == ["echo-order"]);
		assert(test.order == ["exit"] && test.rejections.length == 2);
	}
}

@("A Copilot terminal outcome removes only its identified send")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (warning; [false, true])
	foreach (terminalFirst; [false, true])
	{
		auto test = new TestCopilotEchoOrder(false);
		string[] echoes;
		test.session.onOutput = (row) {
			const head = translatedEventHead(row.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				echoes ~= translatedEventAs!ItemStartedEvent(row.translated).correlation_id;
		};
		test.submit("prompt", "second");
		test.idle("startup");
		assert(test.connection.sentMessages.length == 0);
		auto reply = test.success();
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"first-id"}`);
		test.connection.respond(test.request, reply);
		drainNextTicks();
		test.event("user.message", "first-event", `{"content":"prompt","messageId":"first-id"}`);
		drainNextTicks();
		test.idle("first-event");
		auto second = test.connection.takeRequest("session.send");
		auto stale = historyTestEvent(warning ? "session.warning" : "session.error",
			"terminal-first", `{"warningType":"policy_blocked","originatingMessageId":"first-id","message":"Blocked"}`, warning);
		if (terminalFirst)
			test.session.handleEvent(stale);
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"second-id"}`);
		test.connection.respond(second, reply);
		drainNextTicks();
		if (!terminalFirst)
			test.session.handleEvent(stale);
		assert(!test.rejections.length && echoes == ["nonce"] && !test.session.nativeUndoScopeBound);
		auto terminal = historyTestEvent(warning ? "session.warning" : "session.error",
			"terminal-second", `{"warningType":"policy_blocked","originatingMessageId":"second-id","message":"Blocked"}`, warning);
		test.session.handleEvent(terminal);
		drainNextTicks();
		assert(test.rejections == ["Blocked"] && echoes == ["nonce"] && test.session.nativeUndoScopeBound);
	}
}

@("Copilot send lifecycle holds its invariants over every bounded interleaving")
unittest
{
	// Place each disturbance at every boundary of the canonical one- and
	// two-send scripts. Vary correction and late enqueue positions
	// independently. The two-send tier uses one representative of each
	// transition class: normal run, aborted run, correlated terminal and
	// RPC rejection. Warning and error use the same keyed terminal
	// transition, and both kinds and reply orders are exhaustive in the
	// one-send tier. Traverse all enabled orderings of sampled three-send
	// vectors, including their queued successor and correction cases.
	import ae.net.asockets : onNextTick, socketManager;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.algorithm : canFind;
	import std.array : join;
	import std.datetime.stopwatch : StopWatch;
	import std.stdio : stderr, writeln;

	enum Event
	{
		none, enqueue, reply, replyThenInvalidate, invalidateBeforeReply, reject, echo, blocked, failed, start, tool, end, abort, idle,
		staleIdle, noRunIdle, checkpoint, invalidate, transportEof, exit, correct, importOk, importError, importEcho,
		foreignBlock, foreignError,
	}
	enum State { absent, waiting, sent, replied, done }

	struct Step
	{
		Event event;
		size_t send;
		string name() const { return to!string(event) ~ "(" ~ to!string(send) ~ ")"; }
	}

	struct Script
	{
		const(Event)[] events;
	}

	struct Effects
	{
		int[3] accepted, rejected, echoes;
		int imported, importRejected, correctionRows, abandoned, results, exited;
		bool turn;
	}

	struct Model
	{
		Script[3] scripts;
		State[3] sends;
		bool[3] cancelled;
		size_t[3] cursor;
		Event early;
		string earlyId;
		string bufferedCheckpoint;
		string bufferedForeignError;
		State correction;
		bool importReplied, importEchoed, importCancelled;
		size_t importCursor;
		bool run, hiddenRoot, transportClosed, exited;
		size_t runOwner;
		string latest, previous;
		Effects effects;

		void durable(string id)
		{
			previous = latest;
			latest = id;
		}

		void accept(size_t i)
		{
			++effects.accepted[i];
			effects.turn = true;
		}

		void complete(size_t i, Event event, string id)
		{
			sends[i] = State.done;
			if (event == Event.failed)
				durable(id);
			if (event == Event.echo)
			{
				durable(id);
				run = true;
				runOwner = i;
				if (cancelled[i])
					hiddenRoot = true;
				else
				{
					accept(i);
					++effects.echoes[i];
				}
			}
			else if (!cancelled[i])
				++effects.rejected[i];
		}

		bool outstanding() const
		{
			foreach (status; sends)
				if (status == State.sent || status == State.replied)
					return true;
			return false;
		}

		bool correcting() const
		{
			return correction == State.waiting || correction == State.sent;
		}

		bool liveWork() const
		{
			if (correcting && !importCancelled)
				return true;
			foreach (i, status; sends)
				if (!cancelled[i] && status != State.absent && status != State.done)
					return true;
			return false;
		}

		bool undoBound() const
		{
			foreach (status; sends)
				if (status == State.waiting)
					return false;
			return !outstanding && !correcting && !hiddenRoot;
		}

		// The expected outbound request, if any, at this boundary.
		Step advance(const Step step, string id)
		{
			const i = step.send;
			final switch (step.event)
			{
				case Event.none:
					assert(false);
				case Event.enqueue:
					sends[i] = State.waiting;
					break;
				case Event.reply:
				case Event.replyThenInvalidate:
				case Event.invalidateBeforeReply:
					sends[i] = State.replied;
					if (step.event == Event.invalidateBeforeReply)
					{
						assert(!cancelled[i]);
						cancelled[i] = true;
						++effects.rejected[i];
					}
					if (bufferedForeignError.length)
					{
						durable(bufferedForeignError);
						bufferedForeignError = null;
					}
					if (early != Event.none)
					{
						complete(i, early, earlyId);
						early = Event.none;
						if (bufferedCheckpoint.length)
						{
							durable(bufferedCheckpoint);
							bufferedCheckpoint = null;
						}
					}
					if (step.event == Event.replyThenInvalidate)
						goto case Event.invalidate;
					break;
				case Event.reject:
					sends[i] = State.done;
					if (!cancelled[i])
						++effects.rejected[i];
					break;
				case Event.echo:
				case Event.blocked:
				case Event.failed:
					if (sends[i] == State.sent)
					{
						early = step.event;
						earlyId = id;
					}
					else
						complete(i, step.event, id);
					break;
				case Event.start:
				case Event.tool:
				case Event.end:
				case Event.abort:
					durable(id);
					break;
				case Event.checkpoint:
					if (early != Event.none)
						bufferedCheckpoint = id;
					else
						durable(id);
					break;
				case Event.idle:
					assert(run);
					run = effects.turn = false;
					++effects.results;
					++effects.abandoned;
					break;
				case Event.staleIdle:
				case Event.noRunIdle:
				case Event.foreignBlock:
					break;
				case Event.foreignError:
					if (sends[].canFind(State.sent))
						bufferedForeignError = id;
					else
						durable(id);
					break;
				case Event.transportEof:
					transportClosed = true;
					break;
				case Event.invalidate:
				case Event.exit:
					exited = step.event == Event.exit;
					foreach (n, ref status; sends)
					{
						if (status == State.absent || status == State.done)
							continue;
						if (!cancelled[n] && !effects.accepted[n] && !effects.rejected[n])
							++effects.rejected[n];
						cancelled[n] = true;
						if (exited || status == State.waiting)
							status = State.done;
					}
					if (correcting && !importCancelled)
					{
						++effects.importRejected;
						importCancelled = true;
						if (exited || correction == State.waiting || importEchoed)
							correction = State.done;
						hiddenRoot |= importEchoed;
					}
					if (exited)
					{
						run = hiddenRoot = effects.turn = false;
						++effects.exited;
					}
					break;
				case Event.correct:
					correction = State.waiting;
					break;
				case Event.importEcho:
					durable(id);
					importEchoed = true;
					if (importCancelled)
					{
						hiddenRoot = true;
						correction = State.done;
					}
					goto case Event.importOk;
				case Event.importOk:
					if (step.event == Event.importOk)
						importReplied = true;
					if (importEchoed && importReplied && !importCancelled)
					{
						++effects.imported;
						++effects.correctionRows;
						correction = State.done;
					}
					break;
				case Event.importError:
					correction = State.done;
					if (!importCancelled)
						++effects.importRejected;
					hiddenRoot |= importEchoed;
					break;
			}

			if (!exited && !transportClosed && !run && !outstanding)
			{
				if (correction == State.waiting)
				{
					correction = State.sent;
					return Step(Event.correct);
				}
				if (!correcting)
					foreach (n, ref status; sends)
						if (status == State.waiting)
						{
							status = State.sent;
							return Step(Event.enqueue, n);
						}
			}
			return Step.init;
		}
	}

	string eventId(size_t index) { return "event-" ~ to!string(index); }
	string prompt(size_t i) { return "prompt-" ~ to!string(i); }
	string nonce(size_t i) { return "nonce-" ~ to!string(i); }
	string sdkId(size_t i) { return "sdk-" ~ to!string(i); }

	StopWatch timer;
	timer.start();
	size_t paths;
	enum pathCap = 45_000;

	void replay(string seed, Model model, const(Step)[] path)
	{
		assert(++paths <= pathCap, "Copilot lifecycle path cap exceeded");

		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		enum sessionId = "send-model";
		auto session = new CopilotSession(server, sessionId, "model", "/work", null, "CYDO");
		server.registerSession(sessionId, session);
		session.onSessionStarted("model", "/work");

		InputState[] readinessChanges;
		assert(session.inputState == InputState.ready);
		InputStateObserver readiness;
		readiness.bind(session.inputState, { readinessChanges ~= readiness.published; });
		session.onPublishedStateChanged = { readiness.update(session.inputState); };
		auto lastExpectedReadiness = InputState.ready;

		Effects observed;
		enum correction = "Interrupted tool";
		enum framed = "[CYDO: Aborted tool call correction]\n\n" ~ correction ~ "\n\n[/CYDO]";
		size_t executed;
		string where()
		{
			import std.algorithm : map;
			return seed ~ " [" ~ path[0 .. executed].map!(step => step.name).join(", ") ~ "]";
		}
		scope (failure) stderr.writeln(where());
		session.onOutput = (row) {
			const head = translatedEventHead(row.translated);
			if (head.type == "turn/result")
			{
				++observed.results;
				observed.turn = false;
			}
			if (head.type != "item/started" || head.item_type != "user_message")
				return;
			auto user = translatedEventAs!ItemStartedEvent(row.translated);
			if (user.is_meta)
			{
				assert(user.content == [ContentBlock("text", framed)] && !user.correlation_id.length, where());
				++observed.correctionRows;
			}
			else
			{
				foreach (i; 0 .. model.scripts.length)
					if (user.correlation_id == nonce(i))
					{
						assert(user.content == [ContentBlock("text", prompt(i))], where());
						assert(observed.accepted[i] == 1, where() ~ ": echo preceded acceptance");
						++observed.echoes[i];
						return;
					}
				assert(false, where() ~ ": echo has unknown correlation " ~ user.correlation_id);
			}
		};
		session.onToolCallsAbandoned = () { ++observed.abandoned; };
		session.onExit = (int) {
			observed.turn = false;
			++observed.exited;
		};

		void submit(size_t i)
		{
			const content = [ContentBlock("text", prompt(i))];
			session.sendMessage(content, nonce(i)).then((AgentSubmissionReceipt accepted) {
				assert(accepted == AgentSubmissionReceipt.appServerAccepted, where());
				++observed.accepted[i];
				observed.turn = true;
			}, (Exception) { ++observed.rejected[i]; }).ignoreResult();
		}

		JsonRpcRequest[3] requests;
		JsonRpcRequest importRequest;
		string importData;
		foreach (index, step; path)
		{
			executed = index + 1;
			const id = eventId(index);
			const i = step.send;
			const matchingParent = model.latest.length ? model.latest : "startup";
			void event(string type, string data = "{}", bool ephemeral = false, string parent = null)
			{
				session.handleEvent(historyTestEvent(type, id, data, ephemeral, parent.length ? parent : matchingParent));
			}
			void respond(JsonRpcRequest request, string result)
			{
				JsonRpcResponse reply;
				if (result.length)
					reply.result = jsonParse!(typeof(reply.result))(result);
				else
					reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "Scripted rejection");
				connection.respond(request, reply);
			}
			void terminal(bool warning, string messageId)
			{
				event(warning ? "session.warning" : "session.error",
					toJson(["warningType": "policy_blocked", "originatingMessageId": messageId,
						"message": "Scripted terminal"]), warning);
			}

			const staleParent = model.previous.length ? model.previous : "startup";
			const expected = model.advance(step, id);
			final switch (step.event)
			{
				case Event.none: assert(false);
				case Event.enqueue: submit(i); break;
				case Event.reply: respond(requests[i], toJson(["messageId": sdkId(i)])); break;
				case Event.invalidateBeforeReply:
					respond(requests[i], toJson(["messageId": sdkId(i)]));
					session.invalidatePendingSubmittedMessages();
					break;
				case Event.replyThenInvalidate:
					respond(requests[i], toJson(["messageId": sdkId(i)]));
					onNextTick(socketManager, () { session.invalidatePendingSubmittedMessages(); });
					break;
				case Event.reject: respond(requests[i], null); break;
				case Event.echo: event("user.message", toJson(["messageId": sdkId(i), "content": prompt(i)])); break;
				case Event.blocked:
				case Event.foreignBlock: terminal(true, sdkId(i)); break;
				case Event.failed:
				case Event.foreignError: terminal(false, sdkId(i)); break;
				case Event.start: event("assistant.turn_start"); break;
				case Event.tool:
					event("tool.execution_start", toJson(["toolCallId": id, "toolName": "bash"]));
					break;
				case Event.end: event("assistant.turn_end"); break;
				case Event.abort: event("abort"); break;
				case Event.idle:
				case Event.noRunIdle: event("session.idle", "{}", true, matchingParent); break;
				case Event.staleIdle: event("session.idle", "{}", true, staleParent); break;
				case Event.checkpoint: event("session.usage_checkpoint"); break;
				case Event.invalidate: session.invalidatePendingSubmittedMessages(); break;
				case Event.transportEof: connection.disconnect("submission EOF", DisconnectType.graceful); break;
				case Event.exit: server.confirmedExit(0); break;
				case Event.correct:
					session.correctAbortedToolCall(correction).then(
						() { ++observed.imported; },
						(Exception error) { ++observed.importRejected; }).ignoreResult();
					break;
				case Event.importOk: respond(importRequest, "null"); break;
				case Event.importError: respond(importRequest, null); break;
				case Event.importEcho: event("user.message", importData); break;
			}
			if (step.event == Event.exit || step.event == Event.transportEof)
				drainNextTicksAndDueTimers();
			else
				drainNextTicks();

			assert(connection.sentMessages.length == (expected.event == Event.none ? 0 : 1),
				where() ~ ": expected request " ~ expected.name ~ ", got " ~ to!string(connection.sentMessages));
			if (expected.event == Event.enqueue)
			{
				auto request = requests[expected.send] = connection.takeRequest("session.send");
				assert(jsonParse!SessionSendParams(request.params.toJson()).prompt == prompt(expected.send), where());
			}
			if (expected.event == Event.correct)
			{
				importRequest = connection.takeRequest("session.history.importConversation");
				auto params = jsonParse!(JSONFragment[string])(importRequest.params.toJson());
				auto events = jsonParse!(JSONFragment[])(params["events"].json);
				assert(events.length == 1, where());
				auto imported = jsonParse!(JSONFragment[string])(events[0].json);
				assert(jsonParse!string(imported["type"].json) == "user.message", where());
				importData = imported["data"].json.idup;
				assert(jsonParse!(string[string])(importData) == ["content": framed], where());
			}
			auto expectedReadiness = model.exited || model.transportClosed || model.run
				|| model.outstanding || model.correcting || model.sends[].canFind(State.waiting)
				? InputState.busy : InputState.ready;
			assert(session.inputState == expectedReadiness,
				where() ~ ": readiness " ~ session.inputState.to!string
					~ ", expected " ~ expectedReadiness.to!string);
			auto expectedChanges = expectedReadiness == lastExpectedReadiness
				? null : [expectedReadiness];
			assert(readinessChanges == expectedChanges,
				where() ~ ": published readiness " ~ readinessChanges.to!string
					~ ", expected " ~ expectedChanges.to!string);
			lastExpectedReadiness = expectedReadiness;
			readinessChanges = null;

			assert(observed == model.effects,
				where() ~ ": expected " ~ to!string(model.effects) ~ ", got " ~ to!string(observed));
			assert(session.alive == !model.exited && session.core.runOpen == model.run, where());
			assert(session.hasDispatchedSubmission == model.sends[].canFind(State.sent), where());
			assert(model.exited || session.core.lastDurableId == model.latest, where());
			if (!model.exited)
				assert(session.nativeUndoScopeBound == model.undoBound &&
					session.nativeHistoryIdle == (model.undoBound && !model.run && !model.transportClosed), where());
		}
		assert(model.exited || (!model.liveWork && !model.outstanding && !model.correcting &&
			!model.run && !observed.turn), where() ~ ": path ended before quiescence");

		server.unregisterSession(sessionId);
	}

	alias E = Event;
	enum run = [E.reply, E.echo, E.start, E.tool, E.end, E.idle];
	enum abortRun = [E.reply, E.echo, E.abort, E.idle];
	enum blocked = [E.reply, E.blocked];
	enum rejected = [E.reject];

	Model submissionScripts(const(Event)[][] scripts)
	{
		Model model;
		foreach (i, script; scripts)
			model.scripts[i] = Script(script);
		return model;
	}

	replay("queued-terminal", submissionScripts([blocked, rejected]),
		[Step(E.enqueue), Step(E.enqueue, 1), Step(E.reply), Step(E.blocked), Step(E.reject, 1)]);

	replay("terminal-by-id", submissionScripts([blocked, [E.failed, E.reply], abortRun]),
		[Step(E.enqueue), Step(E.enqueue, 1), Step(E.enqueue, 2), Step(E.foreignBlock, 1),
		 Step(E.foreignError, 2), Step(E.reply), Step(E.foreignError, 2), Step(E.blocked), Step(E.foreignBlock),
		 Step(E.failed, 1), Step(E.reply, 1), Step(E.reply, 2), Step(E.foreignError, 1),
		 Step(E.echo, 2), Step(E.abort, 2), Step(E.idle, 2)]);

	replay("stale-idle-between-runs", submissionScripts([abortRun, run, rejected]),
		[Step(E.enqueue), Step(E.reply), Step(E.echo), Step(E.abort), Step(E.idle),
		 Step(E.correct), Step(E.importEcho), Step(E.importOk),
		 Step(E.enqueue, 1), Step(E.reply, 1), Step(E.enqueue, 2), Step(E.noRunIdle), Step(E.staleIdle),
		 Step(E.echo, 1), Step(E.start, 1), Step(E.tool, 1), Step(E.end, 1),
		 Step(E.checkpoint), Step(E.staleIdle), Step(E.idle, 1), Step(E.reject, 2)]);

	replay("repeat-settlement", submissionScripts([blocked]),
		[Step(E.enqueue), Step(E.reply), Step(E.blocked), Step(E.invalidate), Step(E.exit)]);

	replay("cancelled-receipt", submissionScripts([blocked, rejected]),
		[Step(E.enqueue), Step(E.reply), Step(E.enqueue, 1), Step(E.invalidate), Step(E.blocked)]);

	replay("transport-eof-before-confirmed-exit", submissionScripts([blocked, rejected]),
		[Step(E.enqueue), Step(E.enqueue, 1), Step(E.transportEof), Step(E.exit)]);

	replay("invalidation-before-reply-continuation", submissionScripts([blocked]),
		[Step(E.enqueue), Step(E.invalidateBeforeReply), Step(E.blocked)]);
	replay("receipt-invalidation-current", submissionScripts([[E.failed, E.reply]]),
		[Step(E.enqueue), Step(E.failed), Step(E.replyThenInvalidate)]);
	replay("exit-with-open-receipt", submissionScripts([blocked]),
		[Step(E.enqueue), Step(E.reply), Step(E.exit)]);

	replay("internal-receipt", Model([Script(abortRun), Script.init, Script.init]),
		[Step(E.enqueue), Step(E.reply), Step(E.echo), Step(E.abort), Step(E.idle)]);

	replay("correction-echo-before-error", submissionScripts([rejected]),
		[Step(E.correct), Step(E.enqueue), Step(E.importEcho), Step(E.importError), Step(E.reject)]);

	replay("correction-reply-before-echo", submissionScripts([rejected]),
		[Step(E.correct), Step(E.enqueue), Step(E.importOk), Step(E.importEcho), Step(E.reject)]);

	const(Event)[][] sendScripts =
	[
		run, [E.echo, E.reply, E.start, E.tool, E.end, E.idle],
		abortRun, [E.echo, E.reply, E.abort, E.idle],
		blocked, [E.blocked, E.reply], [E.reply, E.failed], [E.failed, E.reply], rejected,
	];
	const(Event)[][] correctionScripts =
	[
		null, [E.importOk, E.importEcho], [E.importEcho, E.importOk],
		[E.importEcho, E.importError], [E.importError],
	];

	enum Traversal { canonical, correctionPositions, enqueuePositions, sampled }

	void explore(Model initial, size_t count, const(Event)[] imports, bool correctionFirst,
		string label, Traversal traversal)
	{
		Step[40] stack;
		size_t depth;

		struct Choice
		{
			Step step;
			Model next;
		}

		void dfs(Model model, bool disturbed)
		{
			void branch(Step step, Model next, bool usedDisturbance)
			{
				stack[depth] = step;
				next.advance(step, eventId(depth));
				++depth;
				dfs(next, usedDisturbance);
				--depth;
			}

			if (model.exited)
			{
				replay(label, initial, stack[0 .. depth]);
				return;
			}

			Choice[6] choices;
			size_t choiceCount;
			void enable(Step step, Model next) { choices[choiceCount++] = Choice(step, next); }
			if (imports.length && model.correction == State.absent && model.sends[0] != State.absent)
				enable(Step(E.correct), model);
			foreach (i; 0 .. count)
				if (model.sends[i] == State.absent && (!i || (model.sends[i - 1] != State.absent
					&& (!imports.length || model.correction != State.absent))))
					enable(Step(E.enqueue, i), model);
			foreach (i; 0 .. count)
			{
				auto script = model.scripts[i].events;
				auto cursor = model.cursor[i];
				auto status = model.sends[i];
				if (cursor == script.length || status == State.absent || status == State.waiting
					|| (status == State.done && (!model.run || model.runOwner != i)))
					continue;
				auto next = model;
				++next.cursor[i];
				enable(Step(script[cursor], i), next);
			}
			if (model.correction == State.sent && model.importCursor < imports.length)
			{
				auto next = model;
				++next.importCursor;
				enable(Step(imports[model.importCursor]), next);
			}

			if (!choiceCount)
				replay(label, initial, stack[0 .. depth]);
			else
			{
				auto first = choices[0];
				branch(first.step, first.next, disturbed);
				const varyPosition = (traversal == Traversal.correctionPositions && first.step.event == E.correct)
					|| (traversal == Traversal.enqueuePositions && first.step.event == E.enqueue);
				if (traversal == Traversal.sampled || varyPosition)
					foreach (choice; choices[1 .. choiceCount])
						branch(choice.step, choice.next, disturbed);
			}

			if (!disturbed && (traversal == Traversal.canonical || traversal == Traversal.sampled))
			{
				branch(Step(E.exit), model, true);
				stack[depth] = Step(E.transportEof);
				stack[depth + 1] = Step(E.exit);
				replay(label, initial, stack[0 .. depth + 2]);
				branch(Step(E.invalidate), model, true);
				branch(Step(E.staleIdle), model, true);
				branch(Step(E.checkpoint), model, true);
			}
		}

		auto model = initial;
		if (correctionFirst)
		{
			stack[depth] = Step(E.correct);
			model.advance(stack[depth], eventId(depth));
			++depth;
		}
		dfs(model, false);
	}

	const sendVectorCount = sendScripts.length;
	Script scriptFor(size_t vector)
	{
		return Script(sendScripts[vector]);
	}

	const seedPaths = paths;
	size_t[3] tiers;
	foreach (first; 0 .. sendVectorCount)
	foreach (importVariant, imports; correctionScripts)
	{
		Model model;
		model.scripts[0] = scriptFor(first);
		explore(model, 1, imports, imports.length != 0,
			"dfs/1/" ~ to!string(first) ~ "/" ~ to!string(importVariant), Traversal.canonical);
	}
	tiers[0] = paths - seedPaths;

	// The first variant of each class suffices for cross-submission gating.
	const representatives = [0, 2, 4, 8];
	foreach (first; representatives)
	foreach (second; representatives)
	foreach (importVariant, imports; correctionScripts)
	{
		Model model;
		model.scripts[0] = scriptFor(first);
		model.scripts[1] = scriptFor(second);
		auto label = "dfs/2/" ~ to!string(first) ~ "/" ~ to!string(second) ~ "/" ~ to!string(importVariant);
		explore(model, 2, imports, false, label, Traversal.canonical);
		explore(model, 2, imports, imports.length != 0, label ~ "/enqueue-position", Traversal.enqueuePositions);
		if (imports.length)
			explore(model, 2, imports, false, label ~ "/correction-position", Traversal.correctionPositions);
	}
	tiers[1] = paths - seedPaths - tiers[0];

	// Sample three-send outcome vectors while still exploring
	// each vector's enabled schedules.
	foreach (first; [0, 2, 4, 6])
	{
		const importVariant = first % correctionScripts.length;
		auto imports = correctionScripts[importVariant];
		Model model;
		foreach (i; 0 .. 3)
			model.scripts[i] = scriptFor((first + 7 * i) % sendVectorCount);
		explore(model, 3, imports, imports.length && first % 3 != 0,
			"dfs/3/" ~ to!string(first) ~ "/" ~ to!string(importVariant), Traversal.sampled);
	}
	tiers[2] = paths - seedPaths - tiers[0] - tiers[1];
	writeln("Copilot send lifecycle paths: ", paths, " in ", timer.peek.total!"msecs", " ms",
		" (seeds: ", seedPaths, ", one/two/three sends: ", tiers, ")");
}

version (unittest) private void checkCopilotFirstPromptPersistence(string persistedId, bool requestError, bool ephemeral = false, string agentId = null)
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder;
	scope (exit)
	{
		test.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}
	assert(test.session.pauseUnavailable == "Task is starting");
	// The mock SDK has no process, so its availability message cannot
	// distinguish an open Copilot readiness gate from a closed one.
	assert(!test.session.pauseReady_);
	bool pauseReady;
	size_t pauseEdges;
	test.session.onPublishedStateChanged = {
		if (test.session.pauseReady_ != pauseReady)
		{
			pauseReady = test.session.pauseReady_;
			++pauseEdges;
		}
	};
	string[] confirmations;
	test.session.onNativeSessionPersisted = (string id) { confirmations ~= id; };
	auto receipt = test.success();
	receipt.result = jsonParse!(typeof(receipt.result))(`{"messageId":"submitted"}`);
	test.connection.respond(test.request, receipt);
	drainNextTicksAndDueTimers();
	test.event("session.usage_checkpoint", "previous-turn");
	test.echo("first-prompt");
	drainNextTicksAndDueTimers();
	assert(test.order == ["accepted", "user_message"]);
	assert(confirmations.length == 0 && test.connection.sentMessages.length == 0);

	test.idle("previous-turn");
	drainNextTicksAndDueTimers();
	assert(confirmations.length == 0 && test.connection.sentMessages.length == 0);

	test.idle();
	drainNextTicksAndDueTimers();
	auto request = test.connection.takeRequest("sessions.readPersistedEvents");
	assert(jsonParse!PersistedEventsRequest(request.params.toJson()).sessionId == "echo-order");
	assert(confirmations.length == 0);
	assert(!test.session.pauseReady_);

	JsonRpcResponse response;
	if (requestError)
		response.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "history unavailable");
	else
	{
		auto event = historyTestEvent("user.message", "distinct-journal-event",
			toJson(["content": "prompt", "messageId": persistedId]), ephemeral);
		event.agentId = agentId;
		auto page = PersistedEventsPage!SdkEvent(events: [event], cursorStatus: "ok");
		response.result = jsonParse!(typeof(response.result))(toJson(page));
	}
	test.connection.respond(request, response);
	drainNextTicksAndDueTimers();
	const confirmed = !requestError && persistedId == "submitted" && !ephemeral && !agentId.length;
	assert(confirmations == (confirmed ? ["echo-order"] : null));
	assert(test.session.pauseReady_ == confirmed && pauseReady == confirmed && pauseEdges == confirmed);

	test.idle();
	drainNextTicksAndDueTimers();
	assert(test.connection.sentMessages.length == 0);
	assert(confirmations == (confirmed ? ["echo-order"] : null));
}

@("Copilot resume waits for the launch seed and rejects a missing marker")
unittest
{
	import std.algorithm : filter;
	import std.array : array;
	import cydo.agent.contract : TaskResource;
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskNotificationEvent;

	auto journal = copilotCapture!"crash-promoted/owner"();
	auto marker = journal.find!(event => event.type == "session.resume");
	auto terminal = marker.find!(event => event.type == "subagent.completed")[0];

	foreach (withMarker; [false, true])
	{
		auto connection = new TestCopilotConnection;
		auto server = makeTestSdkProcess(connection, false, false);
		auto session = attachSession(server, 1, "source", "source", "model", "/work", SessionConfig.init);
		TranslatedEvent[] rows;
		string[] marked;
		session.onOutput = (row) { rows ~= row; };
		session.onLiveHistoryEvent = (id) { marked ~= id; };
		connection.acceptAuthentication();
		connection.respond(connection.takeRequest("session.resume"), TestCopilotEchoOrder.success());
		if (withMarker)
			session.handleEvent(marker[0]);
		drainNextTicksAndDueTimers();
		connection.respond(connection.takeRequest("models.list"), TestCopilotEchoOrder.success());
		drainNextTicksAndDueTimers();
		assert(!session.sessionReady_ && !rows.length && !marked.length);
		if (!withMarker)
		{
			assert(session.startupFailure == "Copilot resumed without a session.resume event");
			assert(!connection.sentMessages.length);
			continue;
		}

		auto read = connection.takeRequest("sessions.readPersistedEvents");
		assert(jsonParse!PersistedEventsRequest(read.params.toJson()).sessionId == "source");
		session.handleEvent(terminal);
		assert(!session.sessionReady_ && !rows.length && !marked.length);
		connection.respondPersistedEvents(read, journal[0 .. $ - marker.length]);
		drainNextTicksAndDueTimers();
		assert(session.sessionReady_);
		session.handleEvent(terminal);
		auto terminals = rows.filter!(row => translatedEventHead(row.translated).type == "task/notification").array;
		assert(terminals.length == 1 && marked == [terminal.id]);
		auto notice = jsonParse!TaskNotificationEvent(terminals[0].translated);
		assert(notice.status == "killed" && notice.tool_use_id == "call_mock_001");
		assert(!session.knowsSubagent(terminal.agentId));
		assert(session.attachResource(ResourceDiscovery(
			TaskResource(TaskResourceKind.copilot_subagent, terminal.agentId))) is null);
		assert(session.backgroundToolCall("call_mock_001") is null);
	}
}

@("A resumed Copilot session is ready to pause after init")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	scope (exit)
	{
		test.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(test.session.startupSettled);
	}
	assert(test.session.pauseReady_);
}

@("The first Copilot prompt confirms persistence once after idle and a matching persisted response")
unittest
{
	checkCopilotFirstPromptPersistence("submitted", false);
}

@("A persisted Copilot prompt with a different event ID does not confirm the first prompt")
unittest
{
	checkCopilotFirstPromptPersistence("another-prompt", false);
}

@("A failed Copilot persistence read does not confirm the first prompt")
unittest
{
	checkCopilotFirstPromptPersistence(null, true);
}

@("An ephemeral persisted Copilot prompt does not confirm the submitted message")
unittest
{
	checkCopilotFirstPromptPersistence("submitted", false, true);
}

@("A persisted child prompt cannot confirm the owner submission")
unittest
{
	checkCopilotFirstPromptPersistence("submitted", false, false, "child");
}

version (unittest) private SdkEvent firstPromptPersistenceEvidence()
{
	return historyTestEvent("user.message", "distinct-journal-event", `{"content":"prompt","messageId":"submitted"}`);
}

version (unittest) private TestCopilotEchoOrder startFirstPromptPersistenceTest(
	void delegate(string) confirm, string journal = null)
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder;
	test.session.onNativeSessionPersisted = confirm;
	test.session.firstPromptJournalPath_ = journal;
	auto receipt = test.success();
	receipt.result = jsonParse!(typeof(receipt.result))(`{"messageId":"submitted"}`);
	test.connection.respond(test.request, receipt);
	test.echo("first-prompt");
	drainNextTicksAndDueTimers();
	assert(test.order == ["accepted", "user_message"] && test.session.core.runOpen);
	assert(test.connection.sentMessages.length == 0);
	return test;
}

version (linux)
@("Journal changes can confirm the first Copilot prompt during a later turn")
unittest
{
	import cydo.foundation.platform.watcher : SharedWatcher, WatchEvents;
	import cydo.foundation.testing : HangGuard;
	import std.file : append, mkdirRecurse, rename, write;

	auto journalDir = TestDir("copilot-prompt-journal");
	auto barrierDir = TestDir("copilot-prompt-barrier");
	auto sessionDir = buildPath(journalDir.path, "session-state", "echo-order");
	auto journal = buildPath(sessionDir, "events.jsonl");
	string[] confirmations;
	auto test = startFirstPromptPersistenceTest((string id) { confirmations ~= id; }, journal);
	scope (exit) test.session.stopFirstPromptWatch();

	// The marker goes through the same inotify queue after the journal writes.
	// Run assertions on the next tick, outside the inotify dispatch callback.
	SharedWatcher barrierWatch;
	Nullable!(SharedWatcher.Handle) barrier;
	void afterWrites(void delegate() check)
	{
		barrier = barrierWatch.add(barrierDir.path, WatchEvents.closeWrite,
			(in char[] name) {
				assert(name == "marker");
				barrierWatch.remove(barrier.get);
				barrier.nullify();
				onNextTick(socketManager, check);
			});
		write(buildPath(barrierDir.path, "marker"), "");
	}

	auto guard = HangGuard("Copilot first-prompt journal wakes and watch teardown", {
		if (!barrier.isNull)
			barrierWatch.remove(barrier.get);
		test.session.stopFirstPromptWatch();
	}, daemon: true);
	scope (exit) guard.cancel();

	void verifyConfirmation()
	{
		assert(confirmations == ["echo-order"] && test.session.core.runOpen);
		assert(test.connection.sentMessages.length == 0);
	}

	void answerRetry(JsonRpcRequest retry)
	{
		assert(test.connection.sentMessages.length == 0, "Overlapping persistence reads");
		JsonRpcResponse reply;
		reply.result = jsonParse!(typeof(reply.result))(toJson(PersistedEventsPage!SdkEvent(
			events: [firstPromptPersistenceEvidence()], cursorStatus: "ok")));
		test.connection.respond(retry, reply);
		afterWrites({
			verifyConfirmation();
			append(journal, "after confirmation\n");
			afterWrites(&verifyConfirmation);
		});
	}

	void wakeAfterFailure()
	{
		assert(confirmations.length == 0 && test.session.core.runOpen);
		assert(test.connection.sentMessages.length == 0);
		// Idle provides no evidence yet. A later turn can still confirm
		// the original receipt through the same watch.
		test.idle();
		auto idleRead = test.connection.takeRequest("sessions.readPersistedEvents");
		JsonRpcResponse unavailable;
		unavailable.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "history unavailable");
		test.connection.respond(idleRead, unavailable);
		import cydo.foundation.testing : drainNextTicksAndDueTimers;
		drainNextTicksAndDueTimers();
		test.submit("later prompt", "nonce");
		auto later = test.connection.takeRequest("session.send");
		test.connection.respond(later, test.success());
		test.event("user.message", "later-event", `{"content":"later prompt"}`);
		drainNextTicksAndDueTimers();
		assert(test.session.core.runOpen && confirmations.length == 0);
		append(journal, "later\n");
		afterWrites({
			auto retry = test.connection.takeRequest("sessions.readPersistedEvents");
			append(journal, "one\n");
			append(journal, "two\n");
			afterWrites(() { answerRetry(retry); });
		});
	}

	// Rename the deliberately non-JSON file into place for a single wake.
	auto pending = buildPath(journalDir.path, "pending");
	write(pending, "not JSON\n");
	mkdirRecurse(sessionDir);
	rename(pending, journal);
	afterWrites({
		auto first = test.connection.takeRequest("sessions.readPersistedEvents");
		assert(jsonParse!PersistedEventsRequest(first.params.toJson()).sessionId == "echo-order");
		assert(confirmations.length == 0);
		JsonRpcResponse unavailable;
		unavailable.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "history unavailable");
		test.connection.respond(first, unavailable);
		afterWrites(&wakeAfterFailure);
	});
	socketManager.loop();
	guard.assertNotFired();
	verifyConfirmation();
}

version (linux)
@("Copilot exit releases the first-prompt journal watch before confirmation")
unittest
{
	import cydo.foundation.testing : HangGuard, drainNextTicksAndDueTimers;
	import std.file : write;

	auto dir = TestDir("copilot-unconfirmed-journal");
	auto journal = buildPath(dir.path, "events.jsonl");
	auto test = startFirstPromptPersistenceTest((string id) {
		assert(false, "Unexpected persistence confirmation: " ~ id);
	}, journal);
	scope (exit) test.session.stopFirstPromptWatch();
	test.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(test.order == ["accepted", "user_message", "exit"]);

	// A leaked inotify watch would keep the loop alive.
	auto guard = HangGuard("Copilot exit releases journal watch", &test.session.stopFirstPromptWatch,
		daemon: true);
	scope (exit) guard.cancel();
	write(journal, "late journal write\n");
	socketManager.loop();
	guard.assertNotFired();
	assert(test.connection.sentMessages.length == 0);
}

version (unittest) private void checkCopilotFirstPromptExitRead(bool hardKill, bool readFails)
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	string[] confirmed;
	auto test = startFirstPromptPersistenceTest((string id) { confirmed ~= id; });
	auto reply = new Promise!(SdkEvent[]);
	size_t reads;
	test.session.readFirstPromptAfterExit_ = () {
		++reads;
		return reply;
	};

	test.session.end(EndMode.terminate);
	if (hardKill)
		assert(test.session.kill());
	drainNextTicksAndDueTimers();
	assert(reads == 0 && confirmed.length == 0);
	assert(test.order == ["accepted", "user_message"]);

	// Use a clean exit status even in the forced-stop case to test kill
	// intent independently of the exit status reported by the process.
	test.confirmedExit(0);
	drainNextTicksAndDueTimers();
	if (hardKill)
	{
		assert(reads == 0 && confirmed.length == 0);
		assert(test.order == ["accepted", "user_message", "exit"]);
		return;
	}

	assert(reads == 1 && confirmed.length == 0);
	assert(test.order == ["accepted", "user_message"]);
	if (readFails)
		reply.reject(new Exception("history unavailable after exit"));
	else
		reply.fulfill([firstPromptPersistenceEvidence()]);
	drainNextTicksAndDueTimers();
	assert(reads == 1 && confirmed == (readFails ? null : ["echo-order"]));
	assert(test.order == ["accepted", "user_message", "exit"]);
}

@("Orderly Copilot stop waits for first-prompt persistence evidence after exit")
unittest
{
	checkCopilotFirstPromptExitRead(false, false);
}

@("Forced Copilot stop skips first-prompt persistence reads after exit")
unittest
{
	checkCopilotFirstPromptExitRead(true, false);
}

@("Copilot exit settles without confirming the first prompt if the reader fails")
unittest
{
	checkCopilotFirstPromptExitRead(false, true);
}

@("Copilot refusal before compaction starts rejects acceptance and restores idleness")
unittest
{
	auto test = new TestCopilotCompaction;
	test.compact();
	assert(!test.session.nativeHistoryIdle && test.session.inputState == InputState.busy);
	assert(test.idleSamples == [false] && test.scopeChanges == 0);
	test.reply(test.failure);
	assert(test.rejection == test.failure && test.order.length == 0);
	assert(test.session.nativeHistoryIdle && test.session.inputState == InputState.ready);
	assert(test.idleSamples == [false, true] && test.scopeChanges == 0,
		"idle samples " ~ toJson(test.idleSamples) ~ ", Undo scope changes " ~ toJson(test.scopeChanges));
}

@("Copilot omits custom instructions for an empty compaction request")
unittest
{
	import std.json : parseJSON;

	auto test = new TestCopilotCompaction;
	test.compact("");
	auto params = parseJSON(test.request.params.toJson()).object;
	assert(params["sessionId"].str == test.sessionId && params["trigger"].str == "manual");
	assert("customInstructions" !in params, test.request.params.toJson());
	test.reply(test.failure);
}

unittest // A listed running child blocks the idle owner's history mutation.
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();
	assert(test.session.nativeHistoryIdle);
	test.session.handleEvent(historyTestAgentEvent("child", "subagent.started", "start",
		`{"toolCallId":"call","agentName":"explore"}`));
	void list(string status)
	{
		auto response = test.success();
		response.result = jsonParse!(typeof(response.result))(
			`{"tasks":[{"type":"agent","id":"child","status":"` ~ status ~ `"}]}`);
		test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
		drainNextTicksAndDueTimers();
	}
	list("running");
	assert(!test.session.nativeHistoryIdle);
	auto boundary = HistoryBoundary("prompt", HistoryBoundaryKind.user);
	string refusal, forked;
	test.session.forkHistory("echo-order", boundary)
		.then((string child) { forked = child; }, (Exception error) { refusal = error.msg; })
		.ignoreResult();
	drainNextTicksAndDueTimers();
	assert(!forked.length && refusal == CopilotSubagentHistoryRefused.reason);
	assert(!test.connection.sentMessages.length);
	test.session.subagentRuns.refresh();
	list("idle");
	assert(test.session.nativeHistoryIdle);

	bool accepted;
	test.session.subagentRuns.sendMessage("child", "follow-up")
		.then(() { accepted = true; }).ignoreResult();
	auto send = test.connection.takeRequest("session.tasks.sendMessage");
	assert(test.session.subagentHistoryBusy && !test.session.nativeHistoryIdle);
	auto sent = test.success();
	sent.result = jsonParse!(typeof(sent.result))(`{"sent":true}`);
	test.connection.respond(send, sent);
	drainNextTicksAndDueTimers();
	assert(accepted && test.session.subagentHistoryBusy && !test.session.nativeHistoryIdle);
	bool typedRefusal;
	test.session.truncateHistory(boundary).except((Exception error) {
		typedRefusal = cast(CopilotSubagentHistoryRefused) error !is null;
	}).ignoreResult();
	drainNextTicksAndDueTimers();
	assert(typedRefusal);
	list("idle");
	assert(test.session.nativeHistoryIdle);

	test.session.forkHistory("echo-order", boundary)
		.then((string child) { forked = child; }).ignoreResult();
	drainNextTicksAndDueTimers();
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"sessionId":"fork-child"}`);
	test.connection.respond(test.connection.takeRequest("sessions.fork"), response);
	drainNextTicksAndDueTimers();
	assert(forked == "fork-child");
}

@("Live Copilot truncate removes subagent registrations beyond the retained prefix")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();
	auto kept = historyTestAgentEvent("kept", "subagent.started", "kept-start",
		`{"toolCallId":"kept-call"}`);
	auto cut = historyTestEvent("user.message", "cut", `{"content":"prompt"}`);
	auto removed = historyTestAgentEvent("removed", "subagent.started", "removed-start",
		`{"toolCallId":"removed-call"}`);
	test.session.handleEvent(kept);
	test.session.handleEvent(removed);
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"tasks":[]}`);
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
	drainNextTicksAndDueTimers();
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
	drainNextTicksAndDueTimers();

	bool truncated;
	test.session.truncateHistory(HistoryBoundary(cut.id, HistoryBoundaryKind.user))
		.then(() { truncated = true; }).ignoreResult();
	drainNextTicksAndDueTimers();
	historyTestPage(test.connection, [kept, cut, removed], null, null, "ok", "echo-order");
	auto request = test.connection.takeRequest("session.history.truncate");
	assert(request.params["eventId"].deserializeTo!string == cut.id);
	test.connection.respond(request, test.success());
	drainNextTicksAndDueTimers();
	assert(truncated && test.session.knowsSubagent("kept") && !test.session.knowsSubagent("removed"));

	bool missing;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	(new CopilotAgent).loadHistory("echo-order", profile, () => cast(AgentSession) test.session,
		delegate const(bool[string])() => null, null, HistoryTarget(TaskResourceKind.copilot_subagent, "removed"))
		.then((DriverHistory history) { missing = history.missingResource; }).ignoreResult();
	drainNextTicksAndDueTimers();
	historyTestPage(test.connection, [kept], null, null, "ok", "echo-order");
	assert(missing);
}

unittest // An invocation's tool ID selects its child and exposes a declined promotion.
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();
	test.session.handleEvent(historyTestAgentEvent("child", "subagent.started", "start",
		`{"toolCallId":"call","agentName":"explore"}`));
	auto response = test.success();
	response.result = jsonParse!(typeof(response.result))(`{"tasks":[]}`);
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
	drainNextTicksAndDueTimers();

	assert(test.session.backgroundToolCall("other-tool") is null);
	Nullable!bool promoted;
	test.session.backgroundToolCall("call").then((bool value) { promoted = value; }).ignoreResult();
	auto request = test.connection.takeRequest("session.tasks.promoteToBackground");
	assert(request.params["id"].deserializeTo!string == "child");
	response.result = jsonParse!(typeof(response.result))(`{"promoted":false}`);
	test.connection.respond(request, response);
	drainNextTicksAndDueTimers();
	assert(!promoted.isNull && !promoted.get);
	response.result = jsonParse!(typeof(response.result))(`{"tasks":[]}`);
	test.connection.respond(test.connection.takeRequest("session.tasks.list"), response);
	drainNextTicksAndDueTimers();
}
