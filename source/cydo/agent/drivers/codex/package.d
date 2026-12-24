module cydo.agent.drivers.codex;

version (unittest) import cydo.runtime.launch.types : testLaunch, testLaunchVariant;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;

import cydo.foundation.platform.process : EnvironmentEntry;
import core.lifetime : move;

import cydo.foundation.observed : Observed;

import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : TestDir, ScopedEnv;

import core.exception : AssertError;
import core.time : seconds;

import std.traits : FieldNameTuple;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.logger : tracef, warningf;
import std.path : buildPath, dirName, isAbsolute;
import std.typecons : Nullable;

import ae.sys.data : Data;
import ae.sys.timing : setTimeout, TimerTask;
import ae.utils.time.types : AbsTime;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson,
	jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcResponse;
import cydo.foundation.json : SerializedObject;
import ae.utils.vec : Vec;

package(cydo) alias SO = SerializedObject!(immutable char);
import ae.utils.promise : Promise, reject, resolve;
import ae.net.asockets : onNextTick, socketManager;
import cydo.domain.usage.codex_usage : CodexAccountRead, CodexAccountRateLimits,
	toPlanUsageReport, usesPlanUsage;
import cydo.domain.usage.token_usage : TokenUsageProducer, TokenUsageSink, tokenCountForDisplay;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageSource, PlanUsageSourceClosed;
import cydo.agent.session_output : SessionOutput;

version (unittest) import ae.net.asockets : ConnectionState, DisconnectType,
	IConnection;
version (unittest) import ae.utils.jsonrpc : JsonRpcRequest;
version (unittest) import cydo.protocol : TaskDiagnosticEvent;

import cydo.foundation.system.known_messages : isHarnessFramed;
import cydo.protocol : RawHistorySource;
import cydo.agent.contract : ActionState, ActionSupport, ResourceDiscovery, TaskResource;
import cydo.agent.session : ImageInputCapability, unsupportedImageInput, LiveTurnSession, NativeRunHost, NativeRunView,
	PermissionPromptSession, ToolPermissionRequest;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, ToolCallDecision, ToolCallRuling;
import cydo.agent.contract : HistoryAccess;
import cydo.agent.contract : Agent, HistoryTarget, HistoryReplay, DiscoveredSession, DriverHistory, DriverHistoryLaunch, DriverHistoryLockPolicy,
	DriverServedHistoryAgent, InterruptedToolCallRepair,
	PersistedHistoryBoundary, RewindResult, SessionConfig,
	SessionMeta, oneShotFailure, ResourceLiveState, wholeSessionCapabilities;
import cydo.agent.process : ExecFailure, SpawnInvocation, TaskSpawnOptions, invocationIdentity;
import cydo.agent.drivers.codex.turn_sequencer : TurnFrameKind, TurnSequencer;
import cydo.agent.drivers.codex.base_instructions : CodexModelCatalog, runCodexModelCatalog;
import cydo.agent.drivers.codex.app_server : agentMessageHandlingFailedSubject, CodexSessionRouteTarget, codexApprovalDiagnostic;
import cydo.agent.drivers.codex.history : readThreadHistory;
public import cydo.agent.drivers.codex.process : AppServerProcess;
import cydo.agent.drivers.codex.process : ThreadRelease;
import cydo.agent.drivers.codex.user_message : isCodexContextualFragment, isCodexPermissionsInstructionsText;
public import cydo.agent.drivers.codex.rollout;
public import cydo.agent.drivers.codex.rpc;
public import cydo.agent.drivers.codex.thread_items;
import cydo.protocol : translatedEventAs, translatedEventHead, ContentBlock, HistoryBoundary, HistoryBoundaryKind,
	ItemPermissionEvent, ItemPermissionStage, McpServerState, McpServerStatus, ProcessStderrEvent,
	SessionContextUsageEvent,
	TaskResourceKind, TranslatedEvent, UsageInfo;
import cydo.agent.session : ResourceSessionCallbacks, McpStatusSession, McpStatusReply, AbortedToolCallCorrection, AgentSession, EndingCause, SessionEnding, EndMode,
	AgentSubmissionReceipt, BackgroundWork, MessageSource, ModelChange, SubmissionHistoryCancelled, NativeHistoryMutationSession, InputState, InputStateObserver, LiveSwitchStateObserver, LiveSwitchSession, OpenedModelReport;
import cydo.runtime.config : AgentDriver, CodexApprovalPolicy, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : RuntimeDirBase, NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch, ResolvedSandbox;
import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath, effectiveEnvValue,
	executableMountPaths, resolveExecutablePath;
import cydo.agent.drivers.codex.oneshot : runCodexOneShot;
import cydo.foundation.text.title : truncateTitle;

// ---------------------------------------------------------------------------
// CodexAgent — Agent descriptor for OpenAI Codex CLI.
// ---------------------------------------------------------------------------

/// The native turn named by a Codex history boundary.
package(cydo) string codexTurnId(HistoryBoundary boundary)
{
	import std.algorithm : startsWith;

	auto prefix = boundary.kind == HistoryBoundaryKind.user ? "before:" : "through:";
	assert(boundary.kind != HistoryBoundaryKind.provisional_user
		&& boundary.anchor.startsWith(prefix) && boundary.anchor.length > prefix.length,
		"Not a Codex history boundary: " ~ boundary.anchor);
	return boundary.anchor[prefix.length .. $];
}

struct ThreadForkOutcome
{
	bool ok;
	string threadId;
	string error;
}

/// A real, private source-thread owner used only to issue a native fork after
/// the normal task session has been stopped. It is route-ready only after the
/// app server has registered the exact resumed thread route.
final class CodexForkSourceOwner
{
private:
	CodexSession session_;
	string sourceThreadId_;
	Promise!CodexSession routeReady_;
	bool routeReadySettled_;
	bool closing_;
	bool closed_;
	void delegate() closedHandler_;
	void delegate() closingHandler_;

public:
	this(CodexSession session, string sourceThreadId)
	{
		enforce(session !is null,
			"Codex fork source owner requires a Codex session");
		enforce(sourceThreadId.length > 0,
			"Codex fork source owner requires a source thread ID");
		session_ = session;
		session_.onLiveTurn = (string id) {};
		sourceThreadId_ = sourceThreadId;
		routeReady_ = new Promise!CodexSession;
		session_.onRouteReady = {
			if (routeReadySettled_)
				return;
			try
			{
				enforce(session_.acceptsWork,
					"Codex fork source owner exited before its route was ready");
				enforce(session_.currentThreadId == sourceThreadId_,
					"Codex fork source owner resumed a different thread");
				routeReadySettled_ = true;
				routeReady_.fulfill(session_);
			}
			catch (Exception e)
			{
				routeReadySettled_ = true;
				routeReady_.reject(e);
				closeStdin();
			}
		};
		session_.onExit = (int) {
			if (!routeReadySettled_)
			{
				routeReadySettled_ = true;
				routeReady_.reject(session_.threadStartError_ is null
					? new Exception("Codex fork source owner exited before its route was ready")
					: session_.threadStartError_);
			}
			notifyClosed();
		};
	}

	@property Promise!CodexSession routeReady() { return routeReady_; }
	@property bool acceptsClose() const { return !(closed_ || closing_ || session_.server.dead); }

	void closeStdin(EndMode mode = EndMode.finishTurn)
	{
		if (mode != EndMode.terminate && !acceptsClose)
			return;
		const wasAcceptingClose = acceptsClose;
		closing_ = true;
		if (wasAcceptingClose && closingHandler_)
			closingHandler_();
		if (!routeReadySettled_)
		{
			routeReadySettled_ = true;
			routeReady_.reject(new Exception(
				"Codex fork source owner closed before its route was ready"));
		}
		session_.end(mode);
	}

	@property void onClosed(void delegate() handler)
	{
		closedHandler_ = handler;
		if (closed_ && closedHandler_)
			closedHandler_();
	}

	@property void onClosing(void delegate() handler)
	{
		closingHandler_ = handler;
		session_.onServerRetiringForFork_ = handler;
	}

private:
	void notifyClosed()
	{
		if (closed_)
			return;
		closed_ = true;
		if (closedHandler_)
			closedHandler_();
	}
}

package(cydo) enum RouteOwnerKind { task, forkOperation, child }

class CodexAgent : DriverServedHistoryAgent, TokenUsageProducer
{
	private TokenUsageSink tokenUsageSink_;

	void onTokenUsage(TokenUsageSink sink)
	{
		tokenUsageSink_ = sink;
	}

	@property HistoryLocatorIndex historyLocatorIndex() { return null; }

	private AppServerProcess[string] serverPool; // keyed by workspace+sandbox signature
	private AppServerStartupGate[string] appServerStartupGates;
	private Promise!CodexModelCatalog[string] catalogs;
	private ModelSpec[string] modelAliasOverrides;
	private string systemKeyword_;
	private string lastMcpConfigPath_;
	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		return null;
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		bool seenTaskStarted;
		return HistoryReplay((line, lineNum) {
			auto evidence = parseRolloutLineEvidence(line, lineNum);
			return translateLegacyRolloutLine(line, evidence, seenTaskStarted);
		});
	}

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		import std.process : environment;

		auto codexPath = resolveExecutablePath(executableName(env), env);
		foreach (path; executableMountPaths(codexPath))
			paths.requireReadVisible(path,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "codex",
					"Codex executable"));
		version (linux)
		{
			auto home = environment.get("HOME", "/tmp");
			if (dirName(codexPath) == home ~ "/.npm-packages/bin")
				paths.requireReadVisible(home ~ "/.npm-packages",
					SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "codex",
						"Codex npm package root"));
		}

		// Pass through Codex-required env vars so they survive --clearenv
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

		passthrough("PATH");
		passthrough("OPENAI_API_KEY");
		passthrough("OPENAI_BASE_URL");
		passthrough("CODEX_API_KEY");
	}

	@property string gitName() { return "Codex CLI"; }
	@property string gitEmail() { return "noreply@openai.com"; }
	override @property AgentDriver driver() { return AgentDriver.codex; }
	override string imageInputRefusal(TaskResourceKind kind) pure
	{
		return kind == TaskResourceKind.whole_session || kind == TaskResourceKind.codex_thread
			? unsupportedImageInput : null;
	}
	override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.codex_thread)
			return ActionSupport(manage: ActionState.available,
				fork: !state.ownerAlive ? ActionState.ownerStopped
					: !state.routeAttached ? ActionState.routeDetached
					: state.resourceRunning ? ActionState.running : ActionState.available,
				interrupt: state.ownerInputClosed ? ActionState.routeInputClosed
					: state.resourceRunning ? ActionState.available : ActionState.notRunning,
				respond: !state.ownerAlive ? ActionState.ownerStopped
					: state.routeAttached ? ActionState.available : ActionState.routeDetached);
		assert(kind == TaskResourceKind.whole_session);
		auto caps = wholeSessionCapabilities;
		caps.mcp_status = state.ownerAlive ? ActionState.available : ActionState.ownerStopped;
		return caps;
	}
	override @property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	}
	@property string lastMcpConfigPath() { return lastMcpConfigPath_; }
	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return null;
	}

	string executableName(const string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_CODEX_BIN", "codex");
	}

	private static string serverPoolKey(string workspace, ref SpawnInvocation invocation)
	{
		return workspace ~ "\n" ~ invocationIdentity(invocation);
	}

	version (unittest)
	private string serverPoolKey(string workspace, ProcessLaunch launch)
	{
		auto invocation = appServerInvocation(launch);
		return serverPoolKey(workspace, invocation);
	}

	version (unittest) package(cydo) string serverPoolKeyForTest(string workspace, ProcessLaunch launch)
	{
		return serverPoolKey(workspace, launch);
	}

	private static string buildDeveloperInstructions(bool allowNativeSubagents)
	{
		string devInstructions = "IMPORTANT: Do NOT use the following tools: "
			~ (allowNativeSubagents ? "" : "spawn_agent,")
			~ "update_plan,request_user_input"
			~ ". If you attempt to use them, they will fail.";
		return devInstructions;
	}

	private static string poolWorkspace(string workspace)
	{
		return workspace.length ? workspace : "default";
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		config.model = codexRequestModel(config.model);
		auto workspace = poolWorkspace(config.workspace);
		auto server = getOrCreateServer(workspace, launch);
		auto session = makeSession(server, tid, config, RouteOwnerKind.task);
		beginSession(server, session, tid, resumeSessionId, launch, config);
		return session;
	}

	/// Resume a stopped source thread into a private owner used exclusively by
	/// one native fork. The caller owns closeStdin after the fork continuation.
	package(cydo) CodexForkSourceOwner openForkSourceOwner(int sourceTid,
		string sourceThreadId, ProcessLaunch launch, SessionConfig config)
	{
		enforce(sourceTid >= 0,
			"Codex fork source owner requires a task ID");
		enforce(sourceThreadId.length > 0,
			"Codex fork source owner requires a source thread ID");
		enforce(launch.nativeHistoryProfile.driver == driver,
			"Codex fork source owner requires a Codex launch profile");
		config.model = codexRequestModel(config.model);
		auto workspace = poolWorkspace(config.workspace);
		auto server = getOrCreateServer(workspace, launch);
		auto routeTid = server.reserveOperationRouteTid();
		CodexSession session;
		CodexForkSourceOwner owner;
		try
		{
			session = makeSession(server, routeTid, config,
				RouteOwnerKind.forkOperation);
			owner = new CodexForkSourceOwner(session, sourceThreadId);
			beginSession(server, session, sourceTid, sourceThreadId, launch, config);
			return owner;
		}
		catch (Exception e)
		{
			if (owner !is null)
				owner.closeStdin();
			else if (session !is null)
				session.end(EndMode.finishTurn);
			else
				server.cancelOperationRouteReservation(routeTid);
			throw e;
		}
	}

	package(cydo) CodexSession makeSession(AppServerProcess server, int routeTid,
		SessionConfig config, RouteOwnerKind ownerKind)
	{
		auto session = new CodexSession(server, routeTid, config, systemKeyword_, ownerKind);
		final switch (ownerKind)
		{
		case RouteOwnerKind.task:
			server.registerSessionByTid(routeTid, session.asRouteTarget());
			break;
		case RouteOwnerKind.forkOperation:
			server.registerOperationSessionByTid(routeTid, session.asRouteTarget());
			break;
		case RouteOwnerKind.child:
			throw new AssertError("Child routes are attached to a native thread");
		}
		return session;
	}

	private void beginSession(AppServerProcess server, CodexSession session,
		int mcpTid, string resumeSessionId, ProcessLaunch launch, SessionConfig config)
	{
		auto workDir = launch.workDir.length > 0
			? launch.workDir
			: (config.workDir.length > 0 ? config.workDir : ".");
		auto devInstructions = buildDeveloperInstructions(config.allowNativeSubagents);

		// Build config override (reasoning summary + MCP tools).
		auto configOverride = buildConfigOverride(mcpTid, config);

		void start(string baseInstructions)
		{
			if (!session.acceptsWork)
				return;
			void startFreshThread()
			{
				ThreadStartParams tsp;
				tsp.cwd = workDir;
				tsp.model = config.model;
				tsp.approvalPolicy = codexApprovalPolicyWire(config.permissions.codexApprovalPolicy);
				tsp.approvalsReviewer = "user";
				tsp.sandbox = "danger-full-access";
				if (devInstructions.length > 0)
					tsp.developerInstructions = devInstructions;
				// A live model switch keeps this text until the next resume.
				tsp.baseInstructions = baseInstructions;
				tsp.config = JSONFragment(configOverride);

				session.startThread("thread/start", toJson(tsp), null, workDir);
			}

			if (resumeSessionId.length > 0)
			{
				ThreadResumeParams trp;
				trp.threadId = resumeSessionId;
				trp.excludeTurns = true;
				trp.model = config.model;
				trp.cwd = workDir;
				trp.approvalPolicy = codexApprovalPolicyWire(config.permissions.codexApprovalPolicy);
				trp.approvalsReviewer = "user";
				trp.sandbox = "danger-full-access";
				if (devInstructions.length > 0)
					trp.developerInstructions = devInstructions;
				trp.baseInstructions = baseInstructions;
				// The first turn/start carries the configured effort so a
				// resident thread cannot keep a stale one.
				trp.config = JSONFragment(configOverride);

				session.startThread("thread/resume", toJson(trp), resumeSessionId, workDir);
			}
			else
				startFreshThread();
		}

		void fail(Exception e)
		{
			if (session.acceptsWork)
				session.onThreadStartFailed(e);
		}

		server.onReady(() {
			if (!session.acceptsWork)
				return;
			if (config.agenticWaitGuidance is null)
				start(null);
			else
				agenticBaseInstructions(server, config, workDir)
					.then(&start, &fail).ignoreResult();
		}, &session.onThreadStartFailed);
	}

	/// Read a thread's history on the app-server of its live session, or on
	/// the task's own pooled app-server, which a reservation keeps running
	/// for as long as the read takes.
	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession || target.kind == TaskResourceKind.codex_thread,
			"Codex history requires a session or child thread");
		CodexSession liveOwner()
		{
			auto owner = currentOwner();
			auto codexOwner = cast(CodexSession) owner;
			enforce(owner is null || codexOwner !is null,
				"A Codex history belongs to a Codex session");
			return codexOwner;
		}

		auto threadId = target.isSession ? sessionId : target.id;
		Promise!void turnStartSettled()
		{
			auto owner = liveOwner();
			return owner !is null && owner.alive && (target.isSession || owner.currentThreadId == threadId)
				? owner.whenTurnStartSettled() : resolve();
		}
		try
		{
			if (auto owner = liveOwner())
				return readHistoryOn(owner.server, threadId, liveTurnIds, &turnStartSettled,
					target.isSession, !target.isSession && owner.currentThreadId == threadId);

			auto capturedProfile = profile;
			return obtainLaunch().then((launch) {
				enforce(launch.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile),
					"Codex history for session " ~ sessionId ~ " belongs to " ~ capturedProfile.root
					~ " but the launch resolves to " ~ launch.processLaunch.nativeHistoryProfile.root);
				auto workspace = poolWorkspace(launch.sessionConfig.workspace);
				auto server = getOrCreateServer(workspace, launch.processLaunch);
				return readHistoryOn(server, threadId, liveTurnIds, &turnStartSettled, target.isSession);
			});
		}
		catch (Exception e)
		{
			// A process that cannot be launched is a history that cannot be read.
			auto unavailable = new Promise!DriverHistory;
			unavailable.reject(e);
			return unavailable;
		}
	}

	private Promise!DriverHistory readHistoryOn(AppServerProcess server, string threadId,
		const(bool[string]) delegate() liveTurnIds, Promise!void delegate() turnStartSettled,
		bool listDescendants = true, bool hasChildRoute = false)
	{
		import std.file : readText;

		auto result = new Promise!DriverHistory;
		auto reservation = server.reserveOperationRouteTid();
		void fail(Exception e)
		{
			server.cancelOperationRouteReservation(reservation);
			result.reject(e);
		}
		server.onReady(() {
			readThreadHistory((string method, string params) => server.sendRequest(method, params),
				threadId, systemKeyword_, liveTurnIds, turnStartSettled, (string path) => readText(path),
				listDescendants, hasChildRoute)
			.then((DriverHistory history) {
				server.cancelOperationRouteReservation(reservation);
				result.fulfill(history);
			}, &fail).ignoreResult();
		}, &fail);
		return result;
	}

	package(cydo) void forkHistory(AgentSession owner, int childTid, string sessionId,
		HistoryBoundary boundary, ProcessLaunch launch, SessionConfig config,
		void delegate(string) completed, void delegate(string) failed)
	{
		auto session = cast(CodexSession) owner;
		assert(session !is null);
		auto turnId = boundary.anchor.length > 0 ? codexTurnId(boundary) : null;
		forkSession(session, childTid, sessionId, turnId, boundary.kind, launch, config)
			.then((ThreadForkOutcome outcome) {
				if (outcome.ok)
					completed(outcome.threadId);
				else
					failed(outcome.error);
			}, (Exception e) { failed(e.msg); }).ignoreResult();
	}

	Promise!ThreadForkOutcome forkSession(CodexSession forkOwner, int childTid,
		string sourceThreadId, string turnId, HistoryBoundaryKind boundaryKind,
		ProcessLaunch childLaunch, SessionConfig childConfig)
	{
		enforce(forkOwner !is null && forkOwner.acceptsWork,
			"Codex native fork requires a live parent session");
		enforce(forkOwner.currentThreadId == sourceThreadId,
			"Codex native fork source does not match its parent session");
		enforce(childLaunch.nativeHistoryProfile.driver == driver,
			"Codex native fork child launch does not carry a Codex profile");
		auto outcome = new Promise!ThreadForkOutcome;
		auto server = forkOwner.server;
		ThreadForkParams tfp;
		tfp.threadId = sourceThreadId;
		tfp.excludeTurns = true;
		tfp.config = JSONFragment(buildConfigOverride(childTid, childConfig));
		if (turnId.length > 0)
		{
			final switch (boundaryKind)
			{
			case HistoryBoundaryKind.user:
				tfp.beforeTurnId = turnId;
				break;
			case HistoryBoundaryKind.agent_turn:
				tfp.lastTurnId = turnId;
				break;
			case HistoryBoundaryKind.provisional_user:
				assert(false, "A provisional user message cannot anchor a Codex fork");
			}
			tfp.model = codexRequestModel(childConfig.model);
			tfp.cwd = childLaunch.workDir.length > 0
				? childLaunch.workDir
				: (childConfig.workDir.length > 0 ? childConfig.workDir : ".");
			// The destination thread applies its own policy on its first turn/start.
			tfp.approvalPolicy = "never";
			tfp.approvalsReviewer = "user";
			tfp.sandbox = "danger-full-access";
			tfp.developerInstructions = buildDeveloperInstructions(childConfig.allowNativeSubagents);
		}

		void fail(Exception e)
		{
			outcome.fulfill(ThreadForkOutcome(false, "", e.msg));
		}

		void sendFork(string baseInstructions)
		{
			if (!forkOwner.acceptsWork)
			{
				outcome.fulfill(ThreadForkOutcome(false, "", "Codex fork parent exited"));
				return;
			}
			tfp.baseInstructions = baseInstructions;
			server.sendRequest("thread/fork", toJson(tfp))
				.then((JsonRpcResponse resp) {
					ThreadStartResult result;
					try
						result = resp.getResult!ThreadStartResult();
					catch (Exception e)
					{
						outcome.fulfill(ThreadForkOutcome(false, "", e.msg));
						return;
					}
					if (result.thread.id.length == 0)
					{
						outcome.fulfill(ThreadForkOutcome(false, "",
							"thread/fork returned empty thread id"));
						return;
					}
					auto appliedModel = result.model.length ? result.model : result.thread.model;
					if (appliedModel.length)
						server.setThreadModel(result.thread.id, appliedModel);
					void failRelease(string detail)
					{
						outcome.fulfill(ThreadForkOutcome(false, "",
							"Could not release fork child subscription " ~ result.thread.id ~ detail));
					}
					if (server.dead)
						return failRelease(" because the Codex app-server exited");
					auto release = server.releaseUnroutedThread(result.thread.id);
					assert(release !is null, "Fork child already has a Codex route");
					if (!forkOwner.acceptsWork)
					{
						release.ignoreResult();
						outcome.fulfill(ThreadForkOutcome(false, "", "Codex fork parent exited"));
						return;
					}
					release.then((ThreadRelease released) {
						if (released.cause != ThreadRelease.Cause.unloaded)
							return failRelease(" because the Codex app-server exited");
						if (forkOwner.endingRequested)
						{
							outcome.fulfill(ThreadForkOutcome(false, "", "Codex fork parent exited"));
							return;
						}
						outcome.fulfill(ThreadForkOutcome(true, result.thread.id, ""));
					}).ignoreResult();
				}, &fail).ignoreResult();
		}

		server.onReady(() {
			if (turnId.length > 0 && childConfig.agenticWaitGuidance !is null && forkOwner.acceptsWork)
				agenticBaseInstructions(server, childConfig, tfp.cwd)
					.then(&sendFork, &fail).ignoreResult();
			else
				sendFork(null);
		}, &fail);

		return outcome;
	}

	private string codexBinary(ProcessLaunch launch)
	{
		return launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);
	}

	private Promise!CodexModelCatalog catalogFor(AppServerProcess server)
	{
		if (auto cached = server.poolKey in catalogs)
			return *cached;
		return catalogs[server.poolKey] = runCodexModelCatalog(server.modelCatalogLaunch());
	}

	private Promise!string agenticBaseInstructions(AppServerProcess server,
		SessionConfig config, string cwd)
	{
		if (config.agenticWaitGuidance is null)
			return resolve(cast(string) null);
		auto model = codexRequestModel(config.model);
		return catalogFor(server).then((CodexModelCatalog catalog) {
			auto slug = model is null
				? defaultModel((string method, string params) => server.sendRequest(method, params), cwd, {})
				: resolve(Sourced!string(model));
			return slug.then((Sourced!string selected) => catalog.agenticBaseInstructions(selected.value, config.agenticWaitGuidance));
		});
	}

	private string[] appServerArgv(ProcessLaunch launch)
	{
		// Disable Codex's "goals" feature. It gives the model goal tools, and
		// an active goal makes Codex start turns on its own while idle, which
		// breaks CyDo's ownership of turns (a waiting or blocked task must stay
		// idle); CyDo's tasks already cover what goals do. This has to be the
		// app-server's own configuration: a per-thread override leaves it
		// sending goal snapshots (thread/goal/cleared) on resume.
		return [codexBinary(launch), "-c", "features.goals=false",
			"app-server", "--listen", "stdio://"];
	}

	private SpawnInvocation appServerInvocation(ProcessLaunch launch)
	{
		return SpawnInvocation.forTask(launch, appServerArgv(launch),
			TaskSpawnOptions(memoryScopeSlice: launch.sandbox.agentScope.isNull ? null : launch.sandbox.agentScope.get.host.slice));
	}

	private AppServerProcess getOrCreateServer(string workspace, ProcessLaunch launch)
	{
		auto invocation = appServerInvocation(launch);
		auto poolKey = serverPoolKey(workspace, invocation);
		if (auto existing = poolKey in serverPool)
			if (!existing.dead)
				return *existing;

		auto codexHome = launch.nativeHistoryProfile.root;
		auto server = new AppServerProcess(invocation, poolKey, launch);
		server.tokenUsageSink = tokenUsageSink_;
		serverPool[poolKey] = server;
		AppServerStartupRequest startupRequest;
		server.onShutdown_ = {
			if (auto current = poolKey in serverPool)
				if (*current is server)
				{
					serverPool.remove(poolKey);
					catalogs.remove(poolKey);
				}
			cancelQueuedAppServerStartup(startupRequest);
			if (auto gate = codexHome in appServerStartupGates)
				if (auto active = (*gate).active)
					if (active.request.server is server)
						foreach (waiter; (*gate).queue[])
							notifyStartupWait(codexHome, server, waiter.server);
		};
		startupRequest = queueAppServerStartup(codexHome, server);
		// A synchronous failure has already settled and evicted the server.
		if (auto error = server.startupError)
			throw error;
		return server;
	}

	private AppServerStartupRequest queueAppServerStartup(string codexHome,
		AppServerProcess server)
	{
		auto gate = codexHome in appServerStartupGates;
		if (gate is null)
		{
			appServerStartupGates[codexHome] = new AppServerStartupGate;
			gate = codexHome in appServerStartupGates;
		}
		auto request = new AppServerStartupRequest(codexHome, server);
		if (auto active = (*gate).active)
			if (active.request.server.state == AppServerProcess.State.retiring)
				notifyStartupWait(codexHome, active.request.server, server);
		(*gate).queue ~= request;
		startNextAppServerStartup(codexHome);
		return request;
	}

	private void notifyStartupWait(string codexHome, AppServerProcess active, AppServerProcess waiter)
	{
		if (auto pid = active.pid)
			waiter.notifyStartupWait(format!"Waiting for the previous Codex app-server for %s (pid %s) to exit"(
				codexHome, pid));
	}

	private void startNextAppServerStartup(string codexHome)
	{
		auto gate = codexHome in appServerStartupGates;
		if (gate is null || (*gate).active)
			return;
		while ((*gate).queue.length > 0)
		{
			auto request = (*gate).queue.front;
			(*gate).queue.popFront();
			if (request.cancelled)
				continue;
			auto lease = new AppServerStartupLease(codexHome, request);
			request.lease = lease;
			(*gate).active = lease;
			lease.timeout = setTimeout({
				// The retiring owner releases its lease at confirmed-exit fanout.
				if (!request.server.dead)
					releaseAppServerStartup(lease);
			}, 30.seconds);
			request.server.startProcess({ releaseAppServerStartup(lease); });
			return;
		}
		appServerStartupGates.remove(codexHome);
	}

	private void releaseAppServerStartup(AppServerStartupLease lease)
	{
		if (lease.released)
			return;
		lease.released = true;
		if (lease.timeout !is null && lease.timeout.isWaiting)
			lease.timeout.cancel();
		auto gate = lease.codexHome in appServerStartupGates;
		if (gate is null)
			return;
		(*gate).active = null;
		startNextAppServerStartup(lease.codexHome);
	}

	private void cancelQueuedAppServerStartup(AppServerStartupRequest request)
	{
		if (request is null || request.lease !is null)
			return;
		request.cancelled = true;
		auto gate = request.codexHome in appServerStartupGates;
		if (gate is null)
			return;
		foreach (i, queued; (*gate).queue[])
			if (queued is request)
			{
				(*gate).queue.remove(i);
				break;
			}
	}

	/// Shut down all pooled server processes (safety net for app shutdown).
	void shutdownAllServers(EndMode mode = EndMode.finishTurn)
	{
		auto servers = serverPool.values;
		serverPool = null;
		catalogs = null;
		foreach (server; servers)
			if (mode == EndMode.terminate)
				server.terminate();
			else
				server.shutdown();
	}

	string extractResultText(string line)
	{
		@JSONPartial static struct ResultProbe { string type; string result; }
		auto probe = translatedEventAs!ResultProbe(line);
		return probe.type == "turn/result" ? probe.result : "";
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
			case "small":  return "gpt-5.6-luna";
			case "medium": return "gpt-5.6-terra";
			case "large":  return "gpt-5.6-sol";
			default:       return modelClass.length ? modelClass : null;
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
		auto agent = new CodexAgent();

		// 14. with no overrides, hardcoded defaults and empty effort
		assert(agent.resolveModelSpec("small") == ModelSpec(ModelSpecFields("gpt-5.6-luna")));
		assert(agent.resolveModelSpec("medium") == ModelSpec(ModelSpecFields("gpt-5.6-terra")));
		assert(agent.resolveModelSpec("large") == ModelSpec(ModelSpecFields("gpt-5.6-sol")));

		// 15. an override replaces the default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("custom-model"))]);
		assert(agent.resolveModelSpec("large").model == "custom-model");

		// 16. an effort-only override keeps the driver's default model
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("", "high"))]);
		auto effortOnly = agent.resolveModelSpec("large");
		assert(effortOnly.model == "gpt-5.6-sol");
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

		// 18. An empty model class lets Codex choose at launch.
		agent.setModelAliases(null);
		assert(agent.resolveModelSpec("").model is null);
	}

	string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init) { assert(false); }
	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile) { assert(false); }
	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile) { assert(false); }
	void resetHistoryReplay() { assert(false); }
	TranslatedEvent[] translateHistoryLine(string line, int lineNum) { assert(false); }

	private void validateProfile(const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == driver,
			"Codex history profile driver does not match Codex");
		enforce(profile.root.length > 0 && isAbsolute(profile.root),
			"Codex history profile requires an absolute root");
	}

	@("Codex reads no session names when the index is missing")
	unittest
	{
		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		auto agent = new CodexAgent();
		assert(agent.readSessionNames(profile).length == 0);
	}

	@("Codex reads the latest non-empty name for each indexed session")
	unittest
	{
		import std.array : join;
		import std.file : write;
		import std.path : buildPath;
		import std.range : repeat;

		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		enum renamed = "019fd6d2-f60f-7850-8924-e3566e56f9e6";
		enum other = "019fd6d2-f60f-7850-8924-e3566e56f9e7";
		auto prefix = "x".repeat(80).join;
		write(buildPath(scratch.path, "session_index.jsonl"),
			`{"id":"` ~ renamed ~ `","thread_name":"Original","updated_at":"2026-08-06T11:26:17Z"}` ~ "\n"
			~ "{malformed\n"
			~ `{"id":"` ~ renamed ~ `","thread_name":"  Renamed thread  ","updated_at":"2026-08-06T11:26:18Z"}` ~ "\n"
			~ `{"id":"` ~ renamed ~ `","thread_name":"","updated_at":"2026-08-06T11:26:19Z"}` ~ "\n"
			~ `{"id":"` ~ renamed ~ `","thread_name":"   ","updated_at":"2026-08-06T11:26:20Z"}` ~ "\n"
			~ `{"id":"` ~ other ~ `","thread_name":"` ~ prefix ~ ` more","updated_at":"2026-08-06T11:26:21Z"}` ~ "\n");

		auto agent = new CodexAgent();
		assert(agent.readSessionNames(profile) == [renamed: "Renamed thread", other: prefix ~ "…"]);
	}

	@("Codex ignores session-index rows without a string updated_at")
	unittest
	{
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		auto agent = new CodexAgent();
		enum id = "019fd6d2-f60f-7850-8924-e3566e56f9e6";
		enum original = `{"id":"` ~ id ~ `","thread_name":"Original","updated_at":"2026-08-06T11:26:17Z"}` ~ "\n";
		foreach (row; [
			`{"id":"` ~ id ~ `","thread_name":"Replacement","updated_at":true}`,
			`{"id":"` ~ id ~ `","thread_name":"Replacement","updated_at":null}`,
			`{"id":"` ~ id ~ `","thread_name":"Replacement"}`,
		])
		{
			write(buildPath(scratch.path, "session_index.jsonl"), original ~ row ~ "\n");
			assert(agent.readSessionNames(profile) == [id: "Original"], row);
		}

		write(buildPath(scratch.path, "session_index.jsonl"), original
			~ `{"id":"` ~ id ~ `","thread_name":"Replacement","updated_at":""}` ~ "\n");
		assert(agent.readSessionNames(profile) == [id: "Replacement"]);
	}

	@("Codex skips invalid UTF-8 session-index rows and continues reading")
	unittest
	{
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		auto agent = new CodexAgent();
		enum id = "019fd6d2-f60f-7850-8924-e3566e56f9e6";
		enum other = "019fd6d2-f60f-7850-8924-e3566e56f9e7";
		enum original = `{"id":"` ~ id ~ `","thread_name":"Original","updated_at":"2026-08-06T11:26:17Z"}` ~ "\n";
		enum following = `{"id":"` ~ other ~ `","thread_name":"Following","updated_at":"2026-08-06T11:26:19Z"}` ~ "\n";
		foreach (field, row; [
			"thread_name": `{"id":"` ~ id ~ `","thread_name":"Replace` ~ "\x80" ~ `ment","updated_at":"2026-08-06T11:26:18Z"}`,
			"updated_at": `{"id":"` ~ id ~ `","thread_name":"Replacement","updated_at":"2026-08-06T11:26:18` ~ "\x80" ~ `Z"}`,
		])
		{
			write(buildPath(scratch.path, "session_index.jsonl"), original ~ row ~ "\n" ~ following);
			assert(agent.readSessionNames(profile) == [id: "Original", other: "Following"], field);
		}
	}

	@("Codex ignores session-index rows with invalid or non-string IDs")
	unittest
	{
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		auto agent = new CodexAgent();
		foreach (id; [`"not-a-uuid"`, `123`])
		{
			write(buildPath(scratch.path, "session_index.jsonl"),
				`{"id":` ~ id ~ `,"thread_name":"Ignored","updated_at":"2026-08-06T11:26:17Z"}` ~ "\n");
			assert(agent.readSessionNames(profile).length == 0, id);
		}
	}

	@("Codex reads alternate UUID forms under the canonical session ID")
	unittest
	{
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("cx");
		auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
		auto agent = new CodexAgent();
		enum canonical = "019fd6d2-f60f-7850-8924-e3566e56f9e6";
		foreach (id; [
			"019fd6d2f60f78508924e3566e56f9e6",
			"019FD6D2-F60F-7850-8924-E3566E56F9E6",
			"{" ~ canonical ~ "}",
			"urn:uuid:" ~ canonical,
		])
		{
			write(buildPath(scratch.path, "session_index.jsonl"),
				`{"id":"` ~ id ~ `","thread_name":"Indexed","updated_at":"2026-08-06T11:26:17Z"}` ~ "\n");
			assert(agent.readSessionNames(profile) == [canonical: "Indexed"], id);
		}
	}

	private DiscoveredSession[] scanSessions(const ref NativeHistoryProfile profile)
	{
		import std.file : DirEntry, dirEntries, SpanMode;
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.path : baseName, buildPath;
		import std.regex : ctRegex, matchAll;

		validateProfile(profile);
		auto sessionsDir = buildPath(profile.root, "sessions");
		if (!exists(sessionsDir))
			return [];

		// rollout-<time>-<thread id>.jsonl; a thread Codex has reverted keeps
		// its superseded rollouts and names the later ones
		// rollout-<time>-<thread id>_<rollout id>.jsonl.
		enum rolloutRx = ctRegex!(`^rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-`
			~ `([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(_.+)?$`);
		DiscoveredSession[string] newest;
		foreach (DirEntry entry; dirEntries(sessionsDir, "*.jsonl", SpanMode.depth))
		{
			auto base = baseName(entry.name, ".jsonl");
			auto match = base.matchAll(rolloutRx).front;
			DiscoveredSession session;
			session.sessionId = match.empty ? base : match[1];
			session.mtime = entry.timeLastModified.stdTime;
			session.exactHistoryPath = entry.name;
			auto known = session.sessionId in newest;
			if (known is null || known.mtime < session.mtime)
				newest[session.sessionId] = session;
		}
		return newest.values;
	}

	package static TranslatedEvent[] translateLegacyRolloutLine(string line, const ref RolloutLineEvidence evidence,
		ref bool seenTaskStarted)
	{
		import std.conv : to;
		import cydo.protocol : parseIso8601Timestamp;

		// Codex JSONL lines: { timestamp, type, payload }
		// type is one of: session_meta, response_item, event_msg, turn_context, compacted
		@JSONPartial static struct TimestampProbe { @JSONOptional Nullable!string timestamp; }
		if (!evidence.parsed)
			return [];
		auto timestamp = jsonParse!TimestampProbe(line).timestamp;
		auto ts = timestamp.isNull ? AbsTime.init : parseIso8601Timestamp(timestamp.get);

		auto probe = evidence.probe;
		if (probe.isSessionMeta)
		{
			auto t = translateRolloutSessionMeta(line);
			return t !is null ? [TranslatedEvent(t, line, ts)] : [];
		}
		else if (probe.isTurnContext)
		{
			auto t = translateRolloutTurnContext(line);
			return t !is null ? [TranslatedEvent(t, line, ts)] : [];
		}
		else if (probe.isResponseItem)
		{
			// Pass line-number fork ID for user/assistant messages
			string forkId = null;
			if (probe.isForkableMessage)
				forkId = "line:" ~ to!string(evidence.lineNumber);
			// Lines before task_started are system context injected by Codex — mark as meta.
			bool forceMeta = !seenTaskStarted;
			auto results = probe.isUserMessage
				? translateRolloutUserItem(line, evidence.user, forkId, forceMeta)
				: translateNonUserRolloutResponseItem(line, evidence.lineNumber, forkId);
			TranslatedEvent[] evs;
			foreach (r; results)
				evs ~= TranslatedEvent(r, line, ts);
			return evs;
		}
		else if (probe.isEventMsg)
		{
			if (!seenTaskStarted && probe.isTaskStarted)
				seenTaskStarted = true;
			auto t = translateRolloutEventMsg(line);
			return t !is null ? [TranslatedEvent(t, line, ts)] : [];
		}
		// Skip compacted, unknown
		return [];
	}

	bool isTurnResult(string translated)
	{
		return translatedEventHead(translated).type == "turn/result";
	}

	bool isHistoryPrompt(string rawLine) { assert(false); }

	// Codex history is driver-served.
	Nullable!AbsTime workRecordTime(string rawLine) { assert(false); }

	string rewriteSessionId(string line, string oldId, string newId) { assert(false); }
	bool[int] inactiveHistoryLines(string content, string path = null, HistoryTarget target = HistoryTarget.init) { assert(false); }
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content,
		int lineOffset = 0) { assert(false); }
	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText, JSONFragment structuredContent) { assert(false); }
	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
	{
		assert(false);
	}

	bool forkIdMatchesLine(string line, int lineNum, string forkId) { assert(false); }
	@property bool supportsJsonlMessageEditing() const { return false; }

	bool historyRecordIdMatchesLine(string line, int lineNum, string recordId) { assert(false); }
	bool isForkableLine(string line) { assert(false); }

	@property bool needsBash() { return false; }
	@property bool supportsLiveModelChange() { return true; }
	@property bool supportsSteering() { return true; }

	@property const(string)[] effortLevels() { return null; }

	// https://github.com/openai/codex/issues/19045
	// Codex app-server developerInstructions are unreliable after
	// thread/resume and keep-context mode switches, so task system prompts
	// must be delivered via normal user input instead.
	@property bool supportsDeveloperPrompt() { return false; }

	Promise!RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch)
	{
		assert(launch !is null);
		return resolve(RewindResult(false, "File revert is not supported for Codex sessions"));
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		return scanSessions(profile);
	}

	string[string] readSessionNames(const ref NativeHistoryProfile profile)
	{
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.path : buildPath;
		import std.regex : ctRegex, matchAll;
		import std.stdio : File;
		import std.string : strip;
		import std.utf : validate;
		import std.uuid : parseUUID;

		validateProfile(profile);
		auto path = buildPath(profile.root, "session_index.jsonl");
		if (!exists(path))
			return null;

		@JSONPartial static struct SessionNameRow
		{
			string id;
			Nullable!string thread_name;
			Nullable!string updated_at;
		}

		// Codex ThreadId parses a UUID, then displays its canonical form.
		enum hyphenatedUUID = `[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}`;
		enum indexIdPattern = ctRegex!(`^(?:[0-9A-Fa-f]{32}|` ~ hyphenatedUUID
			~ `|\{` ~ hyphenatedUUID ~ `\}|urn:uuid:` ~ hyphenatedUUID ~ `)$`);

		string[string] names;
		auto file = File(path, "r");
		foreach (line; file.byLine)
		{
			try
			{
				validate(line);
				auto row = jsonParse!SessionNameRow(line);
				enforce(!row.thread_name.isNull && !row.updated_at.isNull,
					"Missing string thread_name or updated_at");
				auto match = row.id.matchAll(indexIdPattern).front;
				enforce(!match.empty && match.hit == row.id, "Invalid thread ID");
				auto uuid = row.id.length == 45 ? row.id[9 .. $] : row.id;
				auto id = parseUUID(uuid).toString();
				auto name = row.thread_name.get.strip;
				if (name.length)
					names[id] = truncateTitle(name, 80);
			}
			catch (Exception e)
			{
				tracef("readSessionNames: row parse error: %s", e.msg);
			}
		}
		return names;
	}

	SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		import std.stdio : File;

		import cydo.agent.drivers.codex.ledger : parseRolloutLineEvidence;

		if (session.exactHistoryPath.length == 0)
			return SessionMeta.init;

		@JSONPartial
		static struct SessionMetaProbe
		{
			@JSONPartial
			static struct Payload
			{
				string cwd;
				@JSONOptional JSONFragment source;
			}
			Payload payload;
		}

		@JSONPartial
		static struct ChildSourceProbe
		{
			@JSONPartial
			static struct Subagent
			{
				@JSONPartial
				static struct ThreadSpawn { @JSONOptional string parent_thread_id; }
				@JSONOptional ThreadSpawn thread_spawn;
			}
			@JSONOptional Subagent subagent;
		}

		SessionMeta meta;
		try
		{
			int lineCount = 0;
			auto f = File(session.exactHistoryPath, "r");
			foreach (line; f.byLine)
			{
				auto lineStr = line.idup;
				auto evidence = parseRolloutLineEvidence(lineStr, ++lineCount);
				if (meta.projectPath.length == 0 && evidence.probe.isSessionMeta)
				{
					try
						{
						auto payload = jsonParse!SessionMetaProbe(lineStr).payload;
						meta.projectPath = payload.cwd;
						if (payload.source && payload.source.json[0] == '{')
							meta.ownerSessionId = jsonParse!ChildSourceProbe(payload.source.json)
								.subagent.thread_spawn.parent_thread_id;
					}
					catch (Exception) {}
				}
				if (!meta.hasMessages && evidence.user.isTurnBoundary)
				{
					auto preview = evidence.user.preview();
					if (preview.length > 0)
					{
						meta.title = truncateTitle(preview, 80);
						meta.hasMessages = true;
					}
				}
				if (meta.hasMessages && meta.projectPath.length > 0)
					break;
			}
		}
		catch (Exception e)
		{ tracef("readSessionMeta(codex, %s): error: %s", session.sessionId, e.msg); }
		return meta;
	}

	unittest
	{
		import std.array : join;
		import std.file : exists, remove, tempDir, write;
		import std.path : buildPath;
		import std.range : repeat;
		import std.uuid : randomUUID;

		auto scratch = TestDir("cx");
		auto path = buildPath(scratch.path, "meta.jsonl");
		auto session = DiscoveredSession("019fd6d2-f60f-7850-8924-e3566e56f9e6", 0, path);
		auto agent = new CodexAgent();

		enum header = `{"timestamp":"2026-08-06T11:26:17.667Z","type":"session_meta","payload":{"id":"019fd6d2-f60f-7850-8924-e3566e56f9e6","cwd":"/workspace"}}
`;
		enum context = `{"timestamp":"2026-08-06T11:26:17.668Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /workspace\n\n<INSTRUCTIONS>\nUse Nix.\n</INSTRUCTIONS>"},{"type":"input_text","text":"<environment_context>\n  <cwd>/workspace</cwd>\n</environment_context>"}]}}
`;
		write(path, header ~ context);
		auto meta = agent.readSessionMeta(session);
		assert(meta.title == "");
		assert(!meta.hasMessages);
		assert(meta.projectPath == "/workspace");

		enum prompt = `{"timestamp":"2026-08-06T11:26:17.670Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Add a regression test."}]}}
`;
		foreach (contextCount; [1, 55])
		{
			write(path, header ~ context.repeat(contextCount).join ~ prompt);
			meta = agent.readSessionMeta(session);
			assert(meta.title == "Add a regression test.");
			assert(meta.hasMessages);
			assert(meta.projectPath == "/workspace");
		}

		enum imagePrompt = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=\"/workspace/diagram.png\">"},{"type":"input_image","image_url":"data:image/png;base64,AA=="},{"type":"input_text","text":"</image>"},{"type":"output_text","text":"ignored"},{"type":"input_text","text":"Explain this diagram."}]}}
`;
		write(path, header ~ imagePrompt);
		meta = agent.readSessionMeta(session);
		assert(meta.title == "Explain this diagram.");
		assert(meta.hasMessages);

		enum imageOnly = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,AA=="}]}}
`;
		write(path, header ~ imageOnly ~ prompt);
		meta = agent.readSessionMeta(session);
		assert(meta.title == "[Image]" && meta.hasMessages);

		enum systemPrompt = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"[SYSTEM: Task prompt: x]\n\nbody\n\n[/SYSTEM]"}]}}
`;
		write(path, header ~ systemPrompt ~ prompt);
		meta = agent.readSessionMeta(session);
		assert(meta.title == "[SYSTEM: Task prompt: x] body [/SYSTEM]" && meta.hasMessages);

		foreach (part; [
			`{"type":"input_image","file_id":"image","detail":42}`,
			`{"type":"input_audio","file_id":42}`,
			`{"type":"output_text","text":"output","annotations":{}}`,
			`{"type":"output_text","text":"output","logprobs":42}`,
		])
		{
			auto malformed = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Invalid prompt."},`
				~ part ~ "]}}\n";
			write(path, header ~ malformed ~ prompt);
			assert(agent.readSessionMeta(session).title == "Add a regression test.");
		}

		import cydo.agent.drivers.codex.history_fixtures : nativeUserSchemaCases, nativeUserSchemaLine;

		foreach (fixture; nativeUserSchemaCases)
		{
			auto response = nativeUserSchemaLine(fixture);
			write(path, header ~ response ~ "\n" ~ prompt);
			assert(agent.readSessionMeta(session).title
				== (fixture.title is null ? "Add a regression test." : fixture.title), response);
		}

		enum outputOnly = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"output_text","text":"ignored"}]}}
`;
		write(path, header ~ outputOnly ~ prompt);
		assert(agent.readSessionMeta(session).title == "Add a regression test.");
	}

	unittest
	{
		import std.file : remove, tempDir, write;
		import std.path : buildPath;
		import std.uuid : randomUUID;
		import cydo.agent.drivers.codex.history_fixtures : codexV1ChildHeader, codexV2ChildHeader;

		auto scratch = TestDir("a");
		auto path = buildPath(scratch.path, "cydo-codex-owner-meta.jsonl");
		enum rootHeader = `{"type":"session_meta","payload":{"cwd":"/workspace","source":"vscode"}}`;
		write(path, rootHeader ~ "\n");
		scope (exit) remove(path);

		auto agent = new CodexAgent();
		auto session = DiscoveredSession("01a226c8-d971-7153-a970-15754f74eb07", 0, path);
		auto rootMeta = agent.readSessionMeta(session);
		assert(rootMeta.projectPath == "/workspace");
		assert(rootMeta.ownerSessionId == "");

		session.sessionId = "01a226c8-db15-79d1-8435-e3edb1a1e409";
		write(path, codexV1ChildHeader);
		assert(agent.readSessionMeta(session).ownerSessionId == "01a226c8-d971-7153-a970-15754f74eb07");

		session.sessionId = "01a22d90-2ed2-7dc2-bc9b-79149dde99b8";
		write(path, codexV2ChildHeader);
		assert(agent.readSessionMeta(session).ownerSessionId == "01a22d90-2e6d-7ea2-9ee1-b3c5847cf777");
	}

	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		auto profile = launch.nativeHistoryProfile;
		if (profile.driver != driver || !isAbsolute(profile.root))
			return reject!string(oneShotFailure("one-shot completion requires the task's Codex launch", ""));

		auto spec = resolveModelSpec(modelClass);
		AppServerProcess server;
		try
			server = getOrCreateServer(poolWorkspace(workspace), launch);
		catch (Exception error)
			return reject!string(oneShotFailure("codex app-server is unavailable", error.msg));
		return runCodexOneShot(server, prompt, spec.model, spec.effort,
			launch.workDir.length ? launch.workDir : ".");
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : environment, execute;
	import cydo.runtime.config : PathMode, SandboxConfig;
	import cydo.runtime.launch.sandbox_resolver : resolveSandbox;
	import cydo.runtime.launch.types : AgentSandboxConfig;

	auto scratch = TestDir("cx");
	auto root = scratch.path;

	auto home = buildPath(root, "home");
	auto codexHome = buildPath(home, "configured-codex-home");
	auto npmRoot = buildPath(home, ".npm-packages");
	auto executableDir = buildPath(npmRoot, "bin");
	auto executable = buildPath(executableDir, "codex");
	mkdirRecurse(codexHome);
	mkdirRecurse(executableDir);
	write(executable, "#!/bin/sh\nexit 0\n");
	execute(["chmod", "+x", executable]);
	auto scopedEnvironment = ScopedEnv([
		"HOME": home,
		"CODEX_HOME": codexHome,
		"OPENAI_API_KEY": "test-openai-key",
		"OPENAI_BASE_URL": "https://codex.test.invalid/v1",
		"CODEX_API_KEY": "test-codex-key",
		"PATH": executableDir,
	]);

	auto agent = new CodexAgent;
	auto cydoDir = cydoBinaryDir();
	assert(cydoDir.length > 0);

	SandboxConfig global;
	global.paths = [
		executableDir: PathMode.rw,
		cydoDir: PathMode.always_rw,
	];
	global.env = [
		"CYDO_CODEX_BIN": executable,
		"PATH": executableDir,
	];
	auto executableMounts = executableMountPaths(resolveExecutablePath(executable, global.env));
	assert(executableMounts.length == 1);
	assert(executableMounts[0] == executableDir);
	AgentSandboxConfig agentSandbox;
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		agent.configureSandbox(paths, env, driverEnv);
	};
	agentSandbox.agentName = "codex";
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
	assert(resolved.paths.exact(codexHome).isNull);
	auto nativeRule = agent.nativeHistoryRule;
	assert(nativeRule.driver == AgentDriver.codex);
	assert(nativeRule.profileEnvName == "CODEX_HOME");
	assert(nativeRule.homeRelativeDefault == ".codex");
	assert(nativeRule.homeSupportRequirements.length == 0);
	assert(resolved.env["PATH"] == executableDir);
	assert(("CODEX_HOME" in resolved.env) is null);
	assert(resolved.env["OPENAI_API_KEY"] == "test-openai-key");
	assert(resolved.env["OPENAI_BASE_URL"] == "https://codex.test.invalid/v1");
	assert(resolved.env["CODEX_API_KEY"] == "test-codex-key");

	// A configured profile selector remains in the resolved child environment,
	// but configureSandbox must not turn it into a native-history mount.
	auto configuredCodexHome = buildPath(home, "sandbox-codex-home");
	SandboxConfig configuredGlobal;
	configuredGlobal.env = [
		"CYDO_CODEX_BIN": executable,
		"PATH": executableDir,
		"CODEX_HOME": configuredCodexHome,
	];
	auto configuredResolved = resolveSandbox(configuredGlobal, SandboxConfig.init,
		SandboxConfig.init, agentSandbox, "");
	assert(configuredResolved.paths.exact(configuredCodexHome).isNull);
	assert(configuredResolved.paths.exact(codexHome).isNull);
	assert(configuredResolved.env["CODEX_HOME"] == configuredCodexHome);

	// Missing launch values do not inherit host CODEX_HOME during driver setup.
	SandboxPaths defaultPaths;
	string[string] defaultEnv = ["CYDO_CODEX_BIN": executable];
	EnvironmentEntry[] driverEnv;
	agent.configureSandbox(defaultPaths, defaultEnv, driverEnv);
	assert(defaultEnv["PATH"] == executableDir);
	assert(("CODEX_HOME" in defaultEnv) is null);
	assert(defaultPaths.exact(codexHome).isNull);
	assert(defaultEnv["OPENAI_API_KEY"] == "test-openai-key");
	assert(defaultEnv["OPENAI_BASE_URL"] == "https://codex.test.invalid/v1");
	assert(defaultEnv["CODEX_API_KEY"] == "test-codex-key");
	foreach (path; executableMounts)
		assert(defaultPaths.exact(path).get.effectiveMode == PathMode.ro);
	auto npmView = defaultPaths.exact(npmRoot).get;
	assert(npmView.requirement.get.access == PathAccess.ro);
	assert(npmView.effectiveMode == PathMode.ro);

	// Writable ancestors satisfy read visibility without producing a child mount.
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
		"codex test", "pre-existing host access");
	SandboxPaths ancestorPaths;
	auto executableParent = dirName(executableDir);
	ancestorPaths.require(executableParent, PathAccess.rw, origin);
	string[string] ancestorEnv = [
		"CYDO_CODEX_BIN": executable,
		"PATH": executableDir,
	];
	agent.configureSandbox(ancestorPaths, ancestorEnv, driverEnv);
	assert(ancestorPaths.exact(executableParent).get.effectiveMode == PathMode.rw);
	assert(ancestorPaths.exact(executableDir).isNull);
}

unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = new CodexSession(server, 1, SessionConfig.init, "SYSTEM");
	string[] order;
	session.onRouteReady = {
		assert(server.hasThreadRouteForTest("codex-native-id"));
		order ~= "route";
	};
	session.onNativeSessionStarted = (string sessionId) {
		order ~= "native:" ~ sessionId;
	};
	session.onOutput = (TranslatedEvent event) { order ~= "output"; };
	SessionThreadStartResult started;
	started.thread.id = "codex-native-id";
	started.model = "test-model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, `{"thread":{"id":"codex-native-id"}}`), null, "/test/workdir");
	assert(order.length >= 3
		&& order[0] == "native:codex-native-id"
		&& order[1] == "route"
		&& order[2] == "output",
		"Codex must register its route before publishing route readiness");
	session.onNativeSessionPersisted = (id) { assert(false, "thread/start does not persist the thread"); };

	auto lateConnection = new TestCodexConnection;
	auto lateServer = makeTestAppServerProcess(lateConnection);
	auto lateSession = new CodexSession(lateServer, 2, SessionConfig.init, "SYSTEM");
	@JSONPartial static struct EventType { string type; }
	string[] resumeEvents;
	lateSession.onOutput = (TranslatedEvent event) {
		resumeEvents ~= jsonParse!EventType(event.translated).type;
	};
	SessionThreadStartResult lateStarted;
	lateStarted.thread.id = "codex-late-id";
	lateStarted.model = "test-model";
	lateSession.onThreadStarted(
		Sourced!SessionThreadStartResult(lateStarted, `{"thread":{"id":"codex-late-id"}}`),
		"codex-late-id", "/test/workdir");
	assert(resumeEvents == ["session/init", "session/metadata"]);
	string delivered;
	lateSession.onNativeSessionStarted = (string sessionId) { delivered = sessionId; };
	assert(delivered == "codex-late-id");
	delivered = null;
	lateSession.onNativeSessionPersisted = (id) { delivered = id; };
	assert(delivered == "codex-late-id");
}

unittest
{
	import std.json : parseJSON;
	import std.conv : to;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;

	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	JsonRpcResponse threadResponse(string threadId)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(`{"thread":{"id":` ~ toJson(threadId)
			~ `,"model":"gpt-6.2-sol","turns":[]},"model":"gpt-5.6-terra",`
			~ `"modelProvider":"openai","cwd":"/test/source-workdir","reasoningEffort":"high"}`);
		return response;
	}

	auto comparableConfig(JsonRpcRequest request, int tid)
	{
		auto config = parseJSON(toJson(request.params))["config"];
		auto env = config["mcp_servers.cydo"]["env"].object;
		assert(env["CYDO_TID"].str == to!string(tid));
		env.remove("CYDO_TID");
		assert(config["thread_unload_delay_secs"].integer == 0);
		assert(config["model_reasoning_effort"].str == "high");
		return config;
	}

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto agent = new CodexAgent;
	auto sourceLaunch = testLaunch(executable: "unused-test-codex",
		profile: NativeHistoryProfile(AgentDriver.codex,
		"/test/source-profile"),
		spec: ProcessSpec(cwd: "/test/source-workdir")).launch;
	SessionConfig sourceConfig;
	sourceConfig.workspace = "operation-owner";
	sourceConfig.model = "test-model";
	sourceConfig.effort = "high";
	sourceConfig.mcpSocketPath = "/test/cydo.sock";
	agent.serverPool[agent.serverPoolKey(sourceConfig.workspace, sourceLaunch)] = server;

	auto operation = agent.openForkSourceOwner(71, "source-thread", sourceLaunch,
		sourceConfig);
	CodexSession owner;
	bool ownerReady;
	operation.routeReady.then((CodexSession value) {
		owner = value;
		ownerReady = true;
	}, (Exception e) {
		assert(false, e.msg);
	}).ignoreResult();

	auto resumeRequest = connection.takeRequest("thread/resume");
	auto expectedConfig = comparableConfig(resumeRequest, 71);
	auto resumeParams = parseJSON(toJson(resumeRequest.params));
	assert(resumeParams["threadId"].str == "source-thread"
		&& resumeParams["excludeTurns"].boolean
		&& resumeParams["cwd"].str == "/test/source-workdir");
	connection.respond(resumeRequest, threadResponse("source-thread"));
	drainNextTicks();
	assert(ownerReady && owner !is null && owner.alive);
	assert(owner.currentModel == "gpt-5.6-terra");
	assert(server.hasThreadRouteForTest("source-thread"));

	auto childLaunch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex,
		"/test/child-profile"),
		spec: ProcessSpec(cwd: "/test/child-workdir")).launch;
	auto fresh = cast(CodexSession) agent.createSession(71, null, sourceLaunch, sourceConfig);
	auto freshRequest = connection.takeRequest("thread/start");
	assert(comparableConfig(freshRequest, 71) == expectedConfig);
	connection.respond(freshRequest, threadResponse("fresh-thread"));
	drainNextTicks();
	assert(fresh.currentModel == "gpt-5.6-terra");
	fresh.end(EndMode.finishTurn);
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	connection.respond(connection.takeRequest("thread/unsubscribe"), unsubscribed);
	connection.receiveThreadClosed("fresh-thread");
	drainNextTicks();
	auto childConfig = sourceConfig;
	auto fork = agent.forkSession(owner, 72, "source-thread",
		"source-turn", HistoryBoundaryKind.agent_turn, childLaunch, childConfig);
	auto forkRequest = connection.takeRequest("thread/fork");
	assert(comparableConfig(forkRequest, 72) == expectedConfig);
	auto forkParams = parseJSON(toJson(forkRequest.params));
	assert(forkParams["threadId"].str == "source-thread"
		&& forkParams["lastTurnId"].str == "source-turn"
		&& forkParams["excludeTurns"].boolean
		&& "path" !in forkParams.object);

	ThreadForkOutcome outcome;
	bool forkSettled;
	fork.then((ThreadForkOutcome value) {
		outcome = value;
		forkSettled = true;
	}, (Exception e) {
		assert(false, e.msg);
	}).ignoreResult();
	connection.respond(forkRequest, threadResponse("child-thread"));
	drainNextTicks();
	// The fork is not this app-server's to keep loaded.
	assert(!forkSettled);
	auto unsubscribe = connection.takeRequest("thread/unsubscribe");
	assert(parseJSON(toJson(unsubscribe.params))["threadId"].str == "child-thread");
	connection.respond(unsubscribe, unsubscribed);
	drainNextTicks();
	assert(!forkSettled);
	connection.receiveThreadClosed("child-thread");
	drainNextTicks();
	assert(forkSettled && outcome.ok && outcome.threadId == "child-thread");

	agent.forkSession(owner, 73, "source-thread", null,
		HistoryBoundaryKind.agent_turn, childLaunch, childConfig)
		.then((ThreadForkOutcome backupOutcome) {
			assert(backupOutcome.ok, backupOutcome.error);
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	auto backupRequest = connection.takeRequest("thread/fork");
	auto backup = parseJSON(toJson(backupRequest.params));
	assert(backup["threadId"].str == "source-thread" && backup["excludeTurns"].boolean);
	assert("lastTurnId" !in backup.object && "path" !in backup.object);
	assert(comparableConfig(backupRequest, 73) == expectedConfig);
	connection.respond(backupRequest, threadResponse("backup-thread"));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/unsubscribe"), unsubscribed);
	connection.receiveThreadClosed("backup-thread");
	drainNextTicks();

	bool userForkSettled;
	agent.forkSession(owner, 75, "source-thread", "source-turn",
		HistoryBoundaryKind.user, childLaunch, childConfig)
		.then((ThreadForkOutcome userForkOutcome) {
			assert(userForkOutcome.ok, userForkOutcome.error);
			assert(userForkOutcome.threadId == "user-fork-thread");
			userForkSettled = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	auto userForkRequest = connection.takeRequest("thread/fork");
	auto userForkParams = parseJSON(toJson(userForkRequest.params));
	assert(userForkParams["threadId"].str == "source-thread"
		&& userForkParams["beforeTurnId"].str == "source-turn"
		&& userForkParams["excludeTurns"].boolean
		&& "lastTurnId" !in userForkParams.object
		&& "path" !in userForkParams.object);
	connection.respond(userForkRequest, threadResponse("user-fork-thread"));
	drainNextTicks();
	assert(!userForkSettled);
	connection.respond(connection.takeRequest("thread/unsubscribe"), unsubscribed);
	connection.receiveThreadClosed("user-fork-thread");
	drainNextTicks();
	assert(userForkSettled);

	// Keep the app-server available after explicitly closing the fork owner.
	auto reservation = server.reserveOperationRouteTid();
	scope (exit) server.cancelOperationRouteReservation(reservation);
	auto lateFork = agent.forkSession(owner, 74, "source-thread", "source-turn",
		HistoryBoundaryKind.agent_turn, childLaunch, childConfig);
	lateFork.then((ThreadForkOutcome lateOutcome) {
	}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	auto lateForkRequest = connection.takeRequest("thread/fork");

	bool disconnectedForkSettled;
	agent.forkSession(owner, 76, "source-thread", "source-turn",
		HistoryBoundaryKind.agent_turn, childLaunch, childConfig)
		.then((ThreadForkOutcome failedFork) {
			assert(!failedFork.ok);
			assert(failedFork.error == "JSON-RPC connection closed: app-server disconnected");
			disconnectedForkSettled = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	connection.takeRequest("thread/fork");

	bool forkReplyBeforeDisconnectSettled;
	agent.forkSession(owner, 77, "source-thread", "source-turn",
		HistoryBoundaryKind.agent_turn, childLaunch, childConfig)
		.then((ThreadForkOutcome failedFork) {
			assert(!failedFork.ok && failedFork.error
				== "Could not release fork child subscription disconnected-child-thread"
				~ " because the Codex app-server exited");
			forkReplyBeforeDisconnectSettled = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	auto forkReplyBeforeDisconnect = connection.takeRequest("thread/fork");

	operation.closeStdin();
	assert(owner.alive && !server.dead);
	assert(!server.hasThreadRouteForTest("source-thread"));
	auto sourceUnsubscribe = connection.takeRequest("thread/unsubscribe");
	assert(parseJSON(toJson(sourceUnsubscribe.params))["threadId"].str == "source-thread");
	connection.respond(sourceUnsubscribe, unsubscribed);
	connection.receiveThreadClosed("source-thread");

	connection.respond(lateForkRequest, threadResponse("late-child-thread"));
	drainNextTicks();
	assert(!server.hasThreadRouteForTest("late-child-thread"),
		"A fork reply after parent close must not install a child route");
	assert(connection.sentMessages.length > 0,
		"A fork reply after parent close must unsubscribe the child thread");
	auto lateUnsubscribe = connection.takeRequest("thread/unsubscribe");
	assert(parseJSON(toJson(lateUnsubscribe.params))["threadId"].str == "late-child-thread");
	connection.respond(lateUnsubscribe, unsubscribed);
	connection.receiveThreadClosed("late-child-thread");
	drainNextTicks();
	assert(!server.hasThreadRouteForTest("late-child-thread"));
	assert(!disconnectedForkSettled);
	connection.respond(forkReplyBeforeDisconnect, threadResponse("disconnected-child-thread"));
	connection.peerDisconnected("app-server disconnected");
	server.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(disconnectedForkSettled && forkReplyBeforeDisconnectSettled);
}

private class AppServerStartupGate
{
	AppServerStartupLease active;
	Vec!AppServerStartupRequest queue;
}

private class AppServerStartupRequest
{
	this(string codexHome, AppServerProcess server)
	{
		this.codexHome = codexHome;
		this.server = server;
	}
	string codexHome;
	AppServerProcess server;
	bool cancelled;
	AppServerStartupLease lease;
}

private class AppServerStartupLease
{
	this(string codexHome, AppServerStartupRequest request)
	{
		this.codexHome = codexHome;
		this.request = request;
	}
	string codexHome;
	AppServerStartupRequest request;
	TimerTask timeout;
	bool released;
}

package Promise!(Sourced!string) defaultModel(Promise!JsonRpcResponse delegate(string, string) send, string cwd,
	void delegate() onConfigRead)
{
	static struct ConfigReadParams { string cwd; }
	return send("config/read", toJson(ConfigReadParams(cwd)))
		.then((JsonRpcResponse response) {
			onConfigRead();
			auto model = response.getResult!ConfigReadResult().config.model;
			if (!model.isNull)
			{
				enforce(model.get.length > 0, "Codex config returned an empty model");
				return resolve(Sourced!string(model.get, response.source));
			}

			return send("model/list", "{}").then((JsonRpcResponse catalog) {
				string selected;
				foreach (entry; catalog.getResult!ModelListResult().data)
				{
					if (!entry.isDefault)
						continue;
					enforce(selected is null, "Codex reported more than one default model");
					enforce(entry.model.length > 0, "Codex reported an empty default model");
					selected = entry.model;
				}
				enforce(selected !is null, "Codex did not report a default model");
				return Sourced!string(selected, catalog.source);
			});
		});
}


@JSONPartial
private struct CodexMcpStatusRow
{
	string name;
	string runtimeStatus;
	string toolsError;

	McpServerStatus normalize(string reservedName)
	{
		McpServerStatus row;
		row.name = name;
		row.native_status = runtimeStatus;
		row.reserved = name == reservedName;
		switch (runtimeStatus)
		{
		case "connected": row.state = McpServerState.connected; break;
		case "notStarted", "starting": row.state = McpServerState.pending; break;
		case "failed": row.state = McpServerState.failed; break;
		case "authenticationRequired": row.state = McpServerState.needs_auth; break;
		case "disabled": row.state = McpServerState.disabled; break;
		case "cancelled": row.state = McpServerState.stopped; break;
		default: row.state = McpServerState.unknown; break;
		}
		if (row.state == McpServerState.failed || row.state == McpServerState.needs_auth)
			row.error = toolsError;
		return row;
	}
}

@JSONPartial
private struct CodexMcpStatusPage
{
	CodexMcpStatusRow[] data;
	string nextCursor;
}


@("Codex MCP inventory maps captured runtime states and retains native status")
unittest
{
	enum captured = `{"id":3,"result":{"data":[{"name":"auth","environmentId":null,"runtimeStatus":"authenticationRequired","pluginId":null,"httpOrigin":"http://127.0.0.1:40841","serverInfo":null,"serverCapabilities":null,"toolListMeta":null,"tools":{},"toolsError":"MCP startup failed: handshaking with MCP server failed: Send message error Transport [codex_rmcp_client::tool_list_changes::ToolListChanges<codex_rmcp_client::event_notification_transport::EventNotificationTransport<rmcp::transport::worker::WorkerTransport<rmcp::transport::streamable_http_client::StreamableHttpClientWorker<codex_rmcp_client::http_client_adapter::StreamableHttpClientAdapter>>>>] error: Auth required, when send initialize request: Send message error Transport [codex_rmcp_client::tool_list_changes::ToolListChanges<codex_rmcp_client::event_notification_transport::EventNotificationTransport<rmcp::transport::worker::WorkerTransport<rmcp::transport::streamable_http_client::StreamableHttpClientWorker<codex_rmcp_client::http_client_adapter::StreamableHttpClientAdapter>>>>] error: Auth required, when send initialize request","resources":[],"resourceTemplates":[],"authStatus":"unsupported"},{"name":"dies","environmentId":null,"runtimeStatus":"connected","pluginId":null,"httpOrigin":null,"serverInfo":{"name":"dies","title":null,"version":"1","description":null,"icons":null,"websiteUrl":null},"serverCapabilities":{"tools":{}},"toolListMeta":null,"tools":{"note":{"name":"note","inputSchema":{"type":"object"}}},"toolsError":null,"resources":[],"resourceTemplates":[],"authStatus":"unsupported"},{"name":"disabled","environmentId":null,"runtimeStatus":"disabled","pluginId":null,"httpOrigin":null,"serverInfo":null,"serverCapabilities":null,"toolListMeta":null,"tools":{},"toolsError":null,"resources":[],"resourceTemplates":[],"authStatus":"unsupported"},{"name":"flaky","environmentId":null,"runtimeStatus":"failed","pluginId":null,"httpOrigin":null,"serverInfo":null,"serverCapabilities":null,"toolListMeta":null,"tools":{},"toolsError":"MCP startup failed: handshaking with MCP server failed: connection closed: initialize response: connection closed: initialize response","resources":[],"resourceTemplates":[],"authStatus":"unsupported"},{"name":"healthy","environmentId":null,"runtimeStatus":"connected","pluginId":null,"httpOrigin":null,"serverInfo":{"name":"healthy","title":null,"version":"1","description":null,"icons":null,"websiteUrl":null},"serverCapabilities":{"tools":{}},"toolListMeta":null,"tools":{"note":{"name":"note","inputSchema":{"type":"object"}}},"toolsError":null,"resources":[],"resourceTemplates":[],"authStatus":"unsupported"}],"nextCursor":null}}`;
	auto page = codexWireResponse(captured).rpcResult!CodexMcpStatusPage;
	assert(page.nextCursor is null && page.data.length == 5);
	assert(page.data[0].normalize("cydo").state == McpServerState.needs_auth);
	assert(page.data[0].normalize("cydo").error ==
		`MCP startup failed: handshaking with MCP server failed: Send message error Transport [codex_rmcp_client::tool_list_changes::ToolListChanges<codex_rmcp_client::event_notification_transport::EventNotificationTransport<rmcp::transport::worker::WorkerTransport<rmcp::transport::streamable_http_client::StreamableHttpClientWorker<codex_rmcp_client::http_client_adapter::StreamableHttpClientAdapter>>>>] error: Auth required, when send initialize request: Send message error Transport [codex_rmcp_client::tool_list_changes::ToolListChanges<codex_rmcp_client::event_notification_transport::EventNotificationTransport<rmcp::transport::worker::WorkerTransport<rmcp::transport::streamable_http_client::StreamableHttpClientWorker<codex_rmcp_client::http_client_adapter::StreamableHttpClientAdapter>>>>] error: Auth required, when send initialize request`);
	assert(page.data[1].normalize("cydo").state == McpServerState.connected);
	assert(page.data[2].normalize("cydo").state == McpServerState.disabled);
	assert(page.data[3].normalize("cydo").state == McpServerState.failed);
	assert(page.data[3].normalize("cydo").error ==
		`MCP startup failed: handshaking with MCP server failed: connection closed: initialize response: connection closed: initialize response`);
	assert(page.data[4].normalize("cydo").state == McpServerState.connected);

	auto reserved = jsonParse!CodexMcpStatusRow(
		`{"name":"cydo","runtimeStatus":null,"toolsError":null}`).normalize("cydo");
	assert(reserved.reserved && reserved.state == McpServerState.unknown);
	assert(reserved.native_status is null);
	assert(toJson(reserved) == `{"name":"cydo","state":"unknown","reserved":true}`);
	auto future = CodexMcpStatusRow("future", "futureStatus", "ignored").normalize("cydo");
	assert(!future.reserved && future.state == McpServerState.unknown);
	assert(future.native_status == "futureStatus" && future.error is null);
	foreach (state; ["notStarted", "starting"])
		assert(CodexMcpStatusRow("server", state).normalize("cydo").state == McpServerState.pending);
	assert(CodexMcpStatusRow("server", "cancelled").normalize("cydo").state == McpServerState.stopped);
}

@("Codex route attachment invalidates MCP status after early startup traffic")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	foreach (resumeId; [null, "thread"])
	{
		auto server = makeTestAppServerProcess(new TestCodexConnection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		session.onOutput = (TranslatedEvent event) {};
		uint invalidations;
		session.onMcpStatusChanged = () { ++invalidations; };
		auto router = server.makeRouter();
		void notify()
		{
			router.dispatch(codexWireRequest(
				`{"method":"mcpServer/startupStatus/updated","params":{"threadId":"thread"}}`))
				.then((JsonRpcResponse response) { assert(!response.isError); }).ignoreResult();
			drainNextTicks();
		}
		notify();
		assert(invalidations == 0);

		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), resumeId, "/work");
		assert(invalidations == 1);
		notify();
		assert(invalidations == 2);
	}
}

@("Codex MCP status requests every page and retains the native results")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum first = `{"data":[{"name":"one","runtimeStatus":"connected","toolsError":null}],"nextCursor":"page2"}`;
	enum second = `{"data":[{"name":"two","runtimeStatus":"disabled","toolsError":null}],"nextCursor":null}`;
	class PagedSession : CodexSession
	{
		string[] requests;

		this()
		{
			super(new AppServerProcess, 1, SessionConfig.init, "SYSTEM");
			threadId = "thread";
			notifyRouteReady();
		}

		override protected Promise!JsonRpcResponse sendCodexRequest(string method,
			string params, void delegate() onDispatched = null)
		{
			assert(method == "mcpServerStatus/list");
			requests ~= params;
			return resolve(codexWireResponse(`{"id":1,"result":` ~ [first, second][requests.length - 1] ~ "}"));
		}
	}

	auto session = new PagedSession;
	bool received;
	session.mcpStatus().then((McpStatusReply reply) {
		assert(reply.servers.length == 2);
		assert(reply.servers[0].name == "one" && reply.servers[1].name == "two");
		auto pages = jsonParse!(JSONFragment[])(reply.source.json);
		assert(pages.length == 2 && pages[0].json == first && pages[1].json == second);
		received = true;
	}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	assert(received);
	assert(session.requests == [
		`{"threadId":"thread","detail":"toolsAndAuthOnly"}`,
		`{"threadId":"thread","detail":"toolsAndAuthOnly","cursor":"page2"}`,
	]);
}

// ---------------------------------------------------------------------------
// CodexSession — one Codex thread, implementing AgentSession.
// ---------------------------------------------------------------------------


class CodexSession : NativeHistoryMutationSession, AbortedToolCallCorrection, PlanUsageSource, LiveTurnSession, PermissionPromptSession, McpStatusSession, LiveSwitchSession
{
	mixin OpenedModelReport;

	private AppServerProcess server;
	private ResourceDiscovery childIdentity_;
	private struct TurnOutput
	{
		bool hasUserOpener;
		string resultText;
	}

	/// The current turn and the output accumulated by this route.
	private struct ObservedTurn
	{
		string id;
		string startSource;
		string lastItemId;
		TurnOutput output;
	}
	private ObservedTurn observedTurn_;
	/// The native turn whose items fill the open root assistant row, null when
	/// the last published turn/stop or turn/result closed it. A row holds one
	/// turn's items: an item of another turn closes it first.
	private string openRowTurn_;
	/// The turn of the last row stop since the preceding result. History
	/// attaches a result's boundary to that stop.
	private string lastStoppedRowTurn_;
	private int tid;
	private string threadId;
	private string nativeSessionId_;
	private void delegate(string sessionId) nativeSessionStartedHandler_;
	private void delegate(string sessionId) nativeSessionPersistedHandler_;
	private bool nativeSessionPersisted_;
	private bool routeReady_;
	private Promise!void routeReadiness_;
	private void delegate() routeReadyHandler_;
	private Promise!void[] turnStartWaiters_;
	/// Report a turn whose events reach the history generation live.
	private void delegate(string id) liveTurn;
	@property void onLiveTurn(void delegate(string id) callback) { liveTurn = callback; }
	private bool[string] observedChildTurnIds_; // Admit late child events.
	/// The request in flight that needs the thread to itself, if any.
	private Promise!void threadRequest_;
	// Null without a reservation, empty before adoption, then the adopted turn ID.
	private Nullable!string compaction_;
	private static final class CompactRequest
	{
		Promise!void acceptance;
		bool accepted;
		SessionOutput.Barrier barrier;

		this()
		{
			acceptance = new Promise!void;
			barrier = new SessionOutput.Barrier;
		}
	}
	private CompactRequest compactRequest_;
	private Exception threadStartError_;
	private bool startupOutstanding_;
	private bool closing_;
	/// A correction accepted before the thread was attached, and its promise.
	private void delegate() pendingCorrection_;
	private Promise!void pendingCorrectionPromise_;
	private immutable bool launchedWithoutModel;
	private Sourced!string attachmentDefaultModel;
	private string freshDefaultModel;
	private string requestedModel;
	private string currentModel;
	private string currentEffort;
	private string workDir;
	private Observed!bool alive_;
	private bool turnInProgress;

	// Track an item from item/started to item/completed across turns for this route.
	private struct ActiveItem
	{
		string turnId;
		string type;
		string name;
		OwnedJSONFragment input;
	}
	static assert(isOwnedJson!ActiveItem);
	private ActiveItem[string] activeItems_;

	private CodexApprovalPolicy approvalPolicy_;
	private ToolCallRuling delegate(ToolPermissionRequest) preTool_;
	private Promise!string delegate(PermissionPrompt, PermissionEscalation) requestPermission_;
	private void delegate(string) withdraw_;
	private bool delegate(string) permissionPromptQueued_;

	private struct PendingApproval
	{
		string itemId;
		string toolUseId;
		string raw;
		// Null once a reply has been determined. Keep the item until Codex acknowledges it.
		Promise!ApprovalDecision reply;
	}
	static foreach (field; FieldNameTuple!PendingApproval)
		static if (field != "reply")
			static assert(isOwnedJson!(typeof(__traits(getMember, PendingApproval.init, field))));
	private PendingApproval[string] pending_;

	private string sessionId;
	private string agentName_;
	private string systemKeyword_;

	private enum EchoLifetime { awaiting, superseded, completed }

	/// One caller-owned submission through readiness, request response, and echo.
	private static final class PendingMessage
	{
		string text;
		string correlationId;
		string wireId;
		bool isContextBootstrap;
		Promise!AgentSubmissionReceipt promise;
		bool settled;
		bool nativeEchoSeen;
		string turnId;
		EchoLifetime echoLifetime;
		bool cancelled;

		this(string text, string correlationId, bool isContextBootstrap)
		{
			this.text = text;
			this.correlationId = correlationId;
			import std.uuid : randomUUID;
			if (!isContextBootstrap)
				wireId = correlationId.length ? correlationId : randomUUID().toString();
			this.isContextBootstrap = isContextBootstrap;
			this.promise = new Promise!AgentSubmissionReceipt;
		}
	}

	// Records pending thread readiness or a request response.
	private Vec!PendingMessage pendingMessages_;
	private PendingMessage[] inFlightMessages_;
	// Track sent submissions in the order their native echoes are expected.
	private Vec!PendingMessage expectedEchoMessages_;
	private bool[string] matchedUserEchoIds_;
	private bool startInFlight_;

	// Callbacks
	private SessionOutput output_;
	private TurnSequencer sequencer_;
	package void delegate(string line) stderrHandler_;
	private void delegate(int status) exitHandler_;
	private Nullable!ExecFailure execFailure_;
	private Nullable!MemoryKill memoryKill_;
	private immutable RouteOwnerKind ownerKind_;
	private void delegate() toolCallsAbandonedHandler_;
	private void delegate() threadIdleChangedHandler_;
	private bool lastReportedThreadIdle_;
	private void delegate() undoTurnChangedHandler_;
	private void delegate(PlanUsageReport) planUsageHandler_;
	private void delegate(string) planUsageRejectedHandler_;

	@property void onPlanUsage(void delegate(PlanUsageReport) callback)
	{
		planUsageHandler_ = callback;
	}

	@property void onPlanUsageRejected(void delegate(string) callback)
	{
		planUsageRejectedHandler_ = callback;
	}

	@property string planUsageUnsupportedReason() { return null; }

	@property bool planUsageAvailable()
	{
		return !inputClosed && !frozen;
	}

	Promise!PlanUsageReport requestPlanUsage()
	{
		enum closedMessage = "Codex session closed during plan usage refresh";
		void requireOpen(string message = closedMessage)
		{
			if (inputClosed)
				throw new PlanUsageSourceClosed(message);
		}

		if (!planUsageAvailable)
			return reject!(PlanUsageReport, Exception)(new PlanUsageSourceClosed(closedMessage));

		auto ready = new Promise!void;
		server.onReady(() => ready.fulfill(), (Exception e) => ready.reject(e));
		return ready.then(() {
				requireOpen();
				return sendCodexRequest("account/read", "{}");
			})
			.then((JsonRpcResponse response) {
				requireOpen();
				if (!usesPlanUsage(response.getResult!CodexAccountRead()))
					return resolve(PlanUsageReport.init);
				return sendCodexRequest("account/rateLimits/read", `{"excludeResetCreditDetails":true}`)
					.then((JsonRpcResponse limits) {
						requireOpen();
						return toPlanUsageReport(limits.getResult!CodexAccountRateLimits());
					});
			})
			.then((PlanUsageReport report) {
				requireOpen();
				return report;
			}, delegate PlanUsageReport(Exception e) {
				requireOpen(e.msg);
				throw e;
			});
	}

	this(AppServerProcess server, int tid, SessionConfig config, string systemKeyword,
		RouteOwnerKind ownerKind = RouteOwnerKind.task)
	{
		this.server = server;
		this.ownerKind_ = ownerKind;
		this.tid = tid;
		this.alive_ = true;
		alive_.bind(&notifyPublishedStateChanged);
		this.output_ = new SessionOutput;
		sequencer_ = new TurnSequencer;
		sequencer_.onPublishing = () => inputStateObserver_.sampleModelChange(modelChangeAdmissible());
		sequencer_.onSettled = () {
			notifyInputState();
			notifyThreadIdleChanged(() {
				if (alive_ && undoTurnChangedHandler_)
					undoTurnChangedHandler_();
			});
			drainPendingMessages();
			settleClosingTree();
		};
		output_.onQueueSettled = &notifyInputState;
		output_.onHoldChanged = () {
			inputStateObserver_.sampleModelChange(modelChangeAdmissible());
			if (undoTurnChangedHandler_)
				undoTurnChangedHandler_();
		};
		this.agentName_ = config.agentName;
		this.launchedWithoutModel = config.model is null;
		this.currentEffort = config.effort;
		this.approvalPolicy_ = config.permissions.codexApprovalPolicy;
		this.systemKeyword_ = systemKeyword;
	}

	AgentSession attachResource(ResourceDiscovery identity)
	{
		if (ownerKind_ != RouteOwnerKind.task)
			throw new AssertError("Only a task session can attach a Codex child route");
		if (identity.resource.kind != TaskResourceKind.codex_thread || inputClosed)
			return null;
		if (!acceptsWork)
			throw new AssertError("Cannot attach a Codex child route to a retiring owner");
		auto route = new CodexSession(server, 0, SessionConfig.init, systemKeyword_, RouteOwnerKind.child);
		route.approvalPolicy_ = approvalPolicy_;
		route.childIdentity_ = identity;
		route.attachChild(identity.resource.id);
		return route;
	}

	private void attachChild(string childThreadId)
	{
		if (ownerKind_ != RouteOwnerKind.child || childIdentity_.resource.id != childThreadId)
			throw new AssertError("Codex child route identity does not match the thread");
		threadId = childThreadId;
		server.registerSession(threadId, asRouteTarget());
	}

	package @property string currentThreadId() { return threadId; }

	package void notifyNativeSessionStarted(string id)
	{
		if (nativeSessionId_ !is null)
		{
			enforce(nativeSessionId_ == id,
				"Codex session reported conflicting native session IDs");
			return;
		}
		nativeSessionId_ = id;
		if (nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(id);
	}

	package(cydo) void notifyRouteReady()
	{
		enforce(threadId.length > 0,
			"Codex route readiness requires a thread ID");
		routeReady_ = true;
		if (publishedStateChanged_)
			server.whenLaunchSettled(&notifyPublishedStateChanged);
		if (auto ready = routeReadiness_)
		{
			routeReadiness_ = null;
			ready.fulfill();
		}
		if (routeReadyHandler_)
			routeReadyHandler_();
		// Codex can send its startup notifications before the route is attached.
		invalidateMcpStatus();
	}

	private void delegate() onServerRetiringForFork_;

	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) callback)
	{
		preTool_ = callback;
	}

	@property void onToolPermissionRequest(Promise!string delegate(PermissionPrompt, PermissionEscalation) callback)
	{
		requestPermission_ = callback;
	}

	@property void onToolPermissionRequestWithdrawn(void delegate(string) callback)
	{
		withdraw_ = callback;
	}

	@property void permissionPromptQueued(bool delegate(string) callback)
	{
		permissionPromptQueued_ = callback;
	}

	private OwnedJSONFragment startedPatchInput(string itemId)
	{
		auto item = itemId in activeItems_;
		return item && item.name == "fileChange" ? item.input : OwnedJSONFragment.init;
	}

	private ToolCallRuling ruleApproval(const CodexApprovalRequest request, OwnedJSONFragment patchInput,
		out PermissionPrompt prompt)
	{
		string error;
		prompt.toolUseId = request.approvalId.length
			? request.itemId ~ ":" ~ request.approvalId : request.itemId;
		if (permissionPromptQueued_(prompt.toolUseId))
			error = "Duplicate approval prompt ID: " ~ prompt.toolUseId;
		else final switch (request.kind)
		{
		case CodexApprovalRequest.Kind.commandExecution:
			prompt.toolName = "commandExecution";
			if (request.commandKind != "command")
				error = "Unsupported command approval kind: " ~ request.commandKind;
			else if (!request.command.length && !request.commandActions.json.length)
				error = "Command approval has no command";
			else
				prompt.input = OwnedJSONFragment(extractCommandExecutionInput(request.commandActions,
					JSONFragment.init, request.command));
			break;
		case CodexApprovalRequest.Kind.fileChange:
			prompt.toolName = "fileChange";
			prompt.input = patchInput;
			if (!patchInput.json.length)
				error = "File approval refers to an unknown item: " ~ request.itemId;
			break;
		}
		if (error.length)
		{
			output_.publish(codexApprovalDiagnostic(error, request.raw));
			return ToolCallRuling(ToolCallDecision.deny);
		}
		prompt.reason = request.reason;
		prompt.allowForSession = true;
		return preTool_(ToolPermissionRequest(prompt.toolUseId, prompt.toolName, JSONFragment(prompt.input.json),
			approvalPolicy_ == CodexApprovalPolicy.on_request));
	}

	private ApprovalDecision ruleUnattachedApproval(CodexApprovalRequest request, OwnedJSONFragment patchInput)
	{
		PermissionPrompt prompt;
		return ApprovalDecision(ruleApproval(request, patchInput, prompt).decision == ToolCallDecision.allow
			? "accept" : "decline");
	}

	private Promise!ApprovalDecision requestApproval(CodexApprovalRequest request)
	{
		PermissionPrompt prompt;
		final switch (ruleApproval(request, startedPatchInput(request.itemId), prompt).decision)
		{
		case ToolCallDecision.allow:
			return resolve(ApprovalDecision("accept"));
		case ToolCallDecision.deny:
			return resolve(ApprovalDecision("decline"));
		case ToolCallDecision.ask:
		case ToolCallDecision.classifier:
			break;
		}

		auto reply = new Promise!ApprovalDecision;
		auto key = request.key;
		auto itemId = request.itemId;
		auto raw = request.raw;
		pending_[key] = PendingApproval(itemId, prompt.toolUseId, raw, reply);
		emitApprovalStage(itemId, ItemPermissionStage.asked, raw);
		requestPermission_(prompt, PermissionEscalation.policyAsk).then((string decision) {
			auto pending = key in pending_;
			if (!pending || pending.reply !is reply)
				return;
			@JSONPartial static struct Response
			{
				string behavior;
				@JSONOptional bool forSession;
			}
			auto response = jsonParse!Response(decision);
			pending.reply = null;
			emitApprovalStage(itemId, ItemPermissionStage.answered, raw);
			reply.fulfill(ApprovalDecision(response.behavior == "allow"
				? (response.forSession ? "acceptForSession" : "accept") : "decline"));
		}).ignoreResult();
		return reply;
	}

	private void emitApprovalStage(string itemId, ItemPermissionStage stage, string raw)
	{
		output_.publish(TranslatedEvent(toJson(ItemPermissionEvent("item/permission", itemId, stage)), raw));
	}

	private bool rejectDuplicateApproval(string key, string raw)
	{
		if (key !in pending_)
			return false;
		output_.publish(codexApprovalDiagnostic("Duplicate approval request ID", raw));
		return true;
	}

	private void approvalResolved(string key, string raw)
	{
		if (auto entry = key in pending_)
		{
			auto pending = *entry;
			pending_.remove(key);
			if (pending.reply)
			{
				emitApprovalStage(pending.itemId, ItemPermissionStage.withdrawn, raw);
				withdraw_(pending.toolUseId);
			}
			else
				emitApprovalStage(pending.itemId, ItemPermissionStage.accepted, raw);
		}
	}

	private void settleApprovals(bool canReply)
	{
		auto pending = pending_;
		pending_ = null;
		foreach (entry; pending.byValue)
		{
			if (!entry.reply)
				continue;
			if (canReply)
				entry.reply.fulfill(ApprovalDecision("decline"));
			emitApprovalStage(entry.itemId, ItemPermissionStage.withdrawn, entry.raw);
			withdraw_(entry.toolUseId);
		}
	}

	private void onServerInputClosed()
	{
		settleApprovals(false);
		notifyInputState();
	}

	package CodexSessionRouteTarget asRouteTarget()
	{
		void delegate(TurnRef, string) started;
		void delegate(TurnCompletedParams, string) completed;
		final switch (ownerKind_)
		{
		case RouteOwnerKind.task, RouteOwnerKind.forkOperation:
			started = &handleTurnStarted;
			completed = &handleTurnCompleted;
			break;
		case RouteOwnerKind.child:
			started = (TurnRef turn, string raw) {
				observedChildTurnIds_[turn.id] = true;
				observeTurn(turn.id, raw);
			};
			completed = &handleTurnCompleted;
			break;
		}
		return CodexSessionRouteTarget(
			&handleItemStarted,
			&handleDelta,
			&handleTerminalInteraction,
			&handleItemCompleted,
			completed,
			started,
			&handleTokenUsageUpdated,
			&handleModelRerouted,
			&onServerExit,
			(string line) {
				if (stderrHandler_)
					stderrHandler_(line);
			},
			(TranslatedEvent ev) {
				output_.publish(ev);
			},
			&beginEnding,
			() => ending_.begun,
			&emitStartupWait,
			() { if (onSharedKill) onSharedKill(); },
			() { if (reapedHandler_) reapedHandler_(); },
			&onServerInputClosed,
			(PlanUsageReport report) {
				if (planUsageHandler_)
					planUsageHandler_(report);
			},
			(string reason) {
				if (planUsageRejectedHandler_)
					planUsageRejectedHandler_(reason);
			},
			(string turnId) => admitsTurnEvent(turnId, TurnScope.diagnostic),
			&routeTurnInFlight,
			() {
				notifyInputState();
				if (onServerRetiringForFork_)
					onServerRetiringForFork_();
			},
			&notifyPublishedStateChanged,
			&invalidateMcpStatus,
			ownerKind_ != RouteOwnerKind.forkOperation ? &requestApproval : null,
			ownerKind_ == RouteOwnerKind.task ? &ruleUnattachedApproval : null,
			&approvalResolved,
			&startedPatchInput,
			&rejectDuplicateApproval,
			ownerKind_ == RouteOwnerKind.child ? null : sequencer_,
			ownerKind_ == RouteOwnerKind.child,
			ownerKind_ == RouteOwnerKind.child ? null : &validateUserEcho,
		);
	}

	private bool routeTurnInFlight()
	{
		import std.algorithm : any;

		return sequencer_.busy || observedTurn_.id.length > 0 || turnInProgress || inFlightMessages_.length > 0
			|| expectedEchoMessages_[].any!(submission => submission.echoLifetime == EchoLifetime.awaiting);
	}

	protected Promise!JsonRpcResponse sendCodexRequest(string method, string params,
		void delegate() onDispatched = null)
	{
		return server.sendRequest(method, params, onDispatched);
	}

	private void delegate() mcpStatusChanged_;

	private void invalidateMcpStatus()
	{
		if (mcpStatusChanged_)
			mcpStatusChanged_();
	}

	@property string reservedMcpServerName() { return "cydo"; }
	@property string mcpTogglePersistence() { return null; }
	@property void onMcpStatusChanged(void delegate() callback) { mcpStatusChanged_ = callback; }

	Promise!McpStatusReply mcpStatus()
	{
		static struct Request
		{
			string threadId;
			string detail = "toolsAndAuthOnly";
			@JSONOptional string cursor;
		}

		McpServerStatus[] servers;
		OwnedJSONFragment[] pages;
		static assert(isOwnedJson!(typeof(pages)));
		Promise!McpStatusReply fetchPage(string cursor)
		{
			return sendCodexRequest("mcpServerStatus/list", toJson(Request(threadId, cursor: cursor)))
				.then((JsonRpcResponse response) {
					auto page = response.rpcResult!(Sourced!CodexMcpStatusPage);
					pages ~= OwnedJSONFragment(page.source);
					foreach (row; page.value.data)
						servers ~= row.normalize(reservedMcpServerName);
					if (page.value.nextCursor !is null)
						return fetchPage(page.value.nextCursor);
					return resolve(McpStatusReply(servers, OwnedJSONFragment(toJson(pages))));
				});
		}
		return whenRouteReady().then(() => fetchPage(null));
	}

	Promise!void mcpReconnect(string name) { assert(false); }
	Promise!void mcpToggle(string name, bool enabled) { assert(false); }

	package void startThread(string method, string params, string resumeId, string workDir)
	{
		assert(alive_ && !closing_ && !startupOutstanding_ && threadId.length == 0);
		assert(method != "thread/resume" || !server.hasPendingRelease(resumeId),
			"Cannot resume a Codex thread that is still releasing on this app-server");
		startupOutstanding_ = true;
		void failed(Exception e)
		{
			startupOutstanding_ = false;
			if (alive_)
				warningf("%s error: %s", method, e.msg);
			onThreadStartFailed(e);
		}

		Promise!JsonRpcResponse request;
		try
			request = sendCodexRequest(method, params);
		catch (Exception e)
			return failed(e);
		request.then((JsonRpcResponse response) {
			startupOutstanding_ = false;
			if (!alive_)
				return;
			try
			{
				auto opened = response.rpcResult!(Sourced!SessionThreadStartResult);
				auto result = opened.value;
				// A retiring owner will settle this tid route at confirmed exit.
				if (server.dead)
					return;
				enforce(result.thread.id.length > 0, method ~ " returned an empty thread id");
				scope (exit)
					if (threadId.length == 0)
						unroutedRelease_ = server.releaseUnroutedThread(result.thread.id);
				enforce(resumeId.length == 0 || result.thread.id == resumeId,
					"thread/resume returned a different thread id");
				if (!closing_)
					onThreadStarted(opened, resumeId, workDir);
			}
			catch (Exception e)
				return failed(e);
			if (closing_ && !server.dead && !drainingTree_)
				finishClose(0);
		}, &failed).ignoreResult();
	}

	/// Called when thread/start or thread/resume response arrives.
	package(cydo) void onThreadStarted(Sourced!SessionThreadStartResult opened, string resumeId, string workDir)
	{
		auto result = opened.value;
		enforce(result.model.length > 0, "Codex returned an empty thread model");
		if (launchedWithoutModel)
		{
			attachmentDefaultModel = Sourced!string(result.model, opened.source);
			// A resumed attachment reports the restored model, not the profile default.
			if (!resumeId.length)
				freshDefaultModel = result.model;
		}
		if (requestedModel is null)
			requestedModel = result.model;
		currentModel = requestedModel;
		this.workDir = workDir;

		auto loadedThreadId = result.thread.id.length > 0 ? result.thread.id : resumeId;
		if (loadedThreadId.length == 0)
		{
			ProcessStderrEvent ev;
			ev.text = "Failed to start Codex thread";
			output_.publish(TranslatedEvent(toJson(ev), null));
			onThreadStartFailed(new Exception("Failed to start Codex thread"));
			return;
		}

		server.setThreadModel(loadedThreadId, result.model);
		server.registerSession(loadedThreadId, asRouteTarget(), root: true,
			resumesTask: ownerKind_ == RouteOwnerKind.task);
		reportOpenedModel(launchedWithoutModel ? null : currentModel, currentEffort);
		updateThreadIdle(() {
			threadId = sessionId = loadedThreadId;
			notifyNativeSessionStarted(threadId);
			if (resumeId.length > 0)
				notifyNativeSessionPersisted();
			notifyRouteReady();
		});

		// Emit synthetic session/init with raw RPC response as _raw.
		import cydo.protocol : SessionInitEvent, SessionMetadataEvent;
		SessionInitEvent initEv;
		initEv.session_id      = threadId;
		initEv.model           = currentModel;
		initEv.cwd             = workDir;
		initEv.tools           = [];
		initEv.agent_version   = "";
		initEv.permission_mode = "dangerously-skip-permissions";
		initEv.agent           = "codex";
		initEv.agent_name      = agentName_;

		// The history generation keeps the first init (see the pipeline);
		// a resumed session bootstraps its own events if the history supplies none.
		output_.publish(TranslatedEvent(toJson(initEv), opened.source));

		output_.publish(TranslatedEvent(toJson(SessionMetadataEvent(model: currentModel)), opened.source));

		// Drain queued messages now that the thread is ready.
		deliverPendingCorrection();
		drainPendingMessages();
	}

	package void onThreadStartFailed(Exception error)
	{
		if (!alive_ || (server !is null && server.killed))
			return;
		threadStartError_ = error;
		// Queued submissions cannot reach the wire after setup fails.
		rejectQueuedMessages(error);
		beginEnding(EndingCause.startupFailed, error.msg);
		closeThread();
	}

	private void drainPendingMessages()
	{
		output_.whenIdle(&drainReady);
	}

	private bool canDrainMessages()
	{
		// A message sent during a revert starts its turn on what remains.
		return threadId.length != 0 && !startInFlight_ && !sequencer_.busy && threadRequest_ is null
			&& compaction_.isNull
			&& (!turnInProgress || observedTurn_.id.length != 0);
	}

	private void drainReady()
	{
		if (inputClosed)
			return;
		if (pendingMessages_.length > 0 && canDrainMessages)
			submitStart(pendingMessages_[0]);
	}

	private void removeInFlightMessage(PendingMessage submission)
	{
		foreach (i, candidate; inFlightMessages_)
			if (candidate is submission)
			{
				updateThreadIdle(() {
					inFlightMessages_ = inFlightMessages_[0 .. i]
						~ inFlightMessages_[i + 1 .. $];
				});
				return;
			}
		assert(false, "Codex submission response has no in-flight record");
	}

	private void removeExpectedEchoMessage(PendingMessage submission)
	{
		foreach (i, candidate; expectedEchoMessages_[])
			if (candidate is submission)
			{
				expectedEchoMessages_.remove(i);
				return;
			}
		assert(false, "Codex submission response has no expected user echo");
	}

	private void finishTurnEchoes(string turnId, EchoLifetime lifetime)
	{
		import std.algorithm : canFind;

		size_t kept;
		foreach (submission; expectedEchoMessages_[])
		{
			if (submission.turnId == turnId && submission.echoLifetime == EchoLifetime.awaiting)
			{
				submission.echoLifetime = lifetime;
				// A pending reply still owns its record and can reject the submission.
				if (lifetime == EchoLifetime.completed && !inFlightMessages_.canFind(submission))
					continue;
			}
			expectedEchoMessages_[kept++] = submission;
		}
		expectedEchoMessages_.length = kept;
	}

	private void rejectSubmission(PendingMessage submission, Exception error)
	{
		assert(!submission.nativeEchoSeen, "Codex cannot reject an echoed submission");
		if (submission.settled)
			return;
		submission.settled = true;
		submission.promise.reject(error);
	}

	private void fulfillSubmission(PendingMessage submission)
	{
		if (submission.settled)
			return;
		submission.settled = true;
		submission.promise.fulfill(AgentSubmissionReceipt.appServerAccepted);
	}

	private void rejectQueuedMessages(Exception error)
	{
		Vec!PendingMessage queued;
		updateThreadIdle(() { queued = move(pendingMessages_); });
		foreach (submission; queued[])
			rejectSubmission(submission, error);
	}

	private void resetRejectedStart()
	{
		if (!observedTurn_.id.length)
			turnInProgress = false;
	}

	package(cydo) void noteLiveTurn(string turnId)
	{
		assert(liveTurn !is null, "Codex live turn callback is not bound");
		liveTurn(turnId);
	}

	private void observeTurn(string turnId, string startSource = null)
	{
		assert(turnId.length);
		updateThreadIdle(() {
			if (observedTurn_.id != turnId)
			{
				if (observedTurn_.id.length)
				{
					import std.algorithm : any;
					import cydo.protocol : SessionStatusEvent;
					assert(startSource.length);
					if (activeItems_.byValue.any!(item =>
						item.turnId == observedTurn_.id && item.type == "contextCompaction"))
						output_.publish(TranslatedEvent(toJson(SessionStatusEvent()), startSource));
					if (openRowTurn_ == observedTurn_.id)
						publishRowStop(startSource, UsageInfo(0, 0));
					finishTurnEchoes(observedTurn_.id, EchoLifetime.superseded);
				}
				observedTurn_ = ObservedTurn(turnId);
			}
		});
		if (startSource.length)
			observedTurn_.startSource = startSource;
		noteLiveTurn(turnId);
		settleTurnStartWaiters();
	}

	package(cydo) Promise!void whenTurnStartSettled()
	{
		if (!startInFlight_ || observedTurn_.id.length > 0 || inFlightMessages_[$ - 1].cancelled)
			return resolve();
		auto waiter = new Promise!void;
		turnStartWaiters_ ~= waiter;
		return waiter;
	}

	private void settleTurnStartWaiters()
	{
		auto waiters = turnStartWaiters_;
		turnStartWaiters_ = null;
		foreach (waiter; waiters)
			waiter.fulfill();
	}

	/// Send a request that needs the thread idle and to itself: submissions
	/// wait for it. `accept` checks the response and throws to reject.
	private Promise!void sendThreadRequest(string method, string params,
		void delegate(JsonRpcResponse) accept, void delegate() onDispatched = null)
	{
		if (inputClosed)
			return reject!void(new Exception("Codex session is no longer alive"));
		// A startup correction must be injected ahead of the queued first
		// message. Revert, unlike injection, also requires an empty queue.
		enforce(threadRequestReady && noActiveOrInFlightTurn,
			"Codex " ~ method ~ " requires a live, idle session");
		auto request = new Promise!void;
		updateThreadIdle(() { threadRequest_ = request; });
		void settle(void delegate() how)
		{
			// The session has ended meanwhile, and settled it.
			if (threadRequest_ !is request)
				return;
			clearThreadRequest();
			how();
		}
		void rejectRequest(Exception error)
		{
			// Submissions queued behind this request have no wire outcome to preserve.
			rejectQueuedMessages(error);
			request.reject(error);
		}
		Promise!JsonRpcResponse responsePromise;
		try
			responsePromise = sendCodexRequest(method, params, onDispatched);
		catch (Exception e)
		{
			settle(() { rejectRequest(e); });
			return request;
		}
		responsePromise.then((JsonRpcResponse response) {
			settle(() {
				try
				{
					if (response.isError)
						throw new Exception(response.error.get.message);
					accept(response);
				}
				catch (Exception e)
				{
					rejectRequest(e);
					return;
				}
				request.fulfill();
				drainPendingMessages();
			});
		}, (Exception e) {
			settle(() { rejectRequest(e); });
		}).ignoreResult();
		return request;
	}

	/// Reserve the thread through the compact turn. The promise fulfils when
	/// Codex accepts the compaction: its RPC succeeds or its turn starts.
	Promise!void compactThread()
	{
		enforce(threadIdle, "Codex thread/compact/start requires a live, idle session");
		auto request = new CompactRequest;
		updateThreadIdle(() {
			compactRequest_ = request;
			compaction_ = "";
		});
		// The RPC response and turn/started can be read together. Publish work
		// only after the caller has accepted its aside turn claim.
		output_.hold(request.barrier);
		void rejectCompaction(Exception error)
		{
			if (compactRequest_ !is request)
				return;
			assert(compaction_.get.length == 0);
			updateThreadIdle(() {
				compactRequest_ = null;
				compaction_.nullify();
			});
			request.acceptance.reject(error);
			output_.commit(request.barrier);
			drainPendingMessages();
		}
		try
		{
			sendCodexRequest("thread/compact/start", toJson(ThreadCompactStartParams(threadId)))
				.then((JsonRpcResponse response) {
					if (compactRequest_ !is request)
					{
						if (response.isError && request.accepted)
							reportInvalidNativeReply(compaction_.get(null), response,
								"Codex rejected a compaction it already started: " ~ response.error.get.message);
						return;
					}
					if (response.isError)
						return rejectCompaction(new Exception(response.error.get.message));
					// confirmedExit defers onServerExit past the promise ticks.
					// Leave an ack-only request pending for close to reject.
					if (!inputClosed)
						acceptCompaction(request);
				}, &rejectCompaction).ignoreResult();
		}
		catch (Exception error)
			rejectCompaction(error);
		return request.acceptance;
	}

	private void acceptCompaction(CompactRequest request)
	{
		assert(compactRequest_ is request);
		compactRequest_ = null;
		request.accepted = true;
		request.acceptance.fulfill();
		output_.commit(request.barrier);
	}

	/// Cut the thread before `beforeTurnId`, the turn and everything after it.
	/// Codex would interrupt a running turn to do it, so the session must be
	/// idle. What remains of the thread is then all read from Codex again:
	/// the caller resets the task's history when this fulfills.
	Promise!void revertThread(string beforeTurnId, void delegate() onDispatched = null)
	{
		enforce(beforeTurnId.length > 0, "Codex revert requires a turn");
		enforce(threadIdle, "Codex thread/revert requires a live, idle session");
		return sendThreadRequest("thread/revert",
			toJson(ThreadRevertParams(threadId, beforeTurnId)), (JsonRpcResponse response) {
				enforce(response.getResult!ThreadStartResult().thread.id == threadId,
					"thread/revert returned a different thread");
			}, onDispatched);
	}

	/// Codex records a tool call cut short by the session's end as aborted
	/// and keeps no way to amend the record, so the model is told in a
	/// developer message appended to the thread.
	Promise!void correctAbortedToolCall(string correction)
	{
		if (inputClosed)
			return reject!void(new Exception("Codex session is no longer alive"));
		enforce(pendingCorrection_ is null, "Codex session already has a correction to deliver");
		auto delivered = new Promise!void;
		pendingCorrection_ = () {
			ThreadInjectItemsParams params;
			params.threadId = threadId;
			params.items = [ThreadInjectItemsParams.Message("message", "developer",
				[ThreadInjectItemsParams.Text("input_text", correction)])];
			sendThreadRequest("thread/inject_items", toJson(params), (JsonRpcResponse) {})
				.then(() { delivered.fulfill(); }, (Exception e) { delivered.reject(e); })
				.ignoreResult();
		};
		pendingCorrectionPromise_ = delivered;
		if (threadId.length > 0)
			deliverPendingCorrection();
		notifyInputState();
		return delivered;
	}

	/// The session ended before its thread was attached.
	private void abandonPendingCorrection()
	{
		auto abandoned = pendingCorrectionPromise_;
		if (abandoned is null)
			return;
		pendingCorrection_ = null;
		pendingCorrectionPromise_ = null;
		notifyInputState();
		abandoned.reject(new Exception("Codex session ended before its thread was attached"));
	}

	private void deliverPendingCorrection()
	{
		if (pendingCorrection_ is null)
			return;
		auto deliver = pendingCorrection_;
		pendingCorrection_ = null;
		pendingCorrectionPromise_ = null;
		deliver();
	}

	private void trackSubmission(PendingMessage submission)
	{
		foreach (expected; expectedEchoMessages_[])
			assert(expected.wireId != submission.wireId,
				"Codex duplicate expected user echo identity");
		updateThreadIdle(() {
			pendingMessages_.popFront();
			inFlightMessages_ ~= submission;
			expectedEchoMessages_ ~= submission;
			turnInProgress = true;
		});
	}

	ModelSpec canonicalDesired(ModelSpec desired)
	{
		if (!desired.model.length)
			desired.model = freshDefaultModel;
		return desired;
	}

	Promise!ModelSpec setModel(ModelChange change)
	{
		assert(modelChangeReady, "Codex model changes require an attached, idle thread");

		auto effort = change.effort.get(currentEffort);
		if (effort.length == 0 && currentEffort.length > 0)
			return reject!ModelSpec(new Exception("Effort can't be cleared on a running task. End the task to clear it."));

		void apply(string model, string source)
		{
			currentEffort = effort;
			if (model is null)
				return;
			requestedModel = model;
			reportModel(requestedModel, source);
		}

		auto model = change.model.get(null);
		if (change.model.isNull || model.length > 0)
		{
			apply(model, toJson(change));
			return resolve(modelApplied(change));
		}
		if (launchedWithoutModel)
		{
			apply(attachmentDefaultModel.value, attachmentDefaultModel.source);
			return resolve(modelApplied(change));
		}
		auto reset = new Promise!void;
		auto result = new Promise!ModelSpec;
		reset.except((Exception error) { result.reject(error); }).ignoreResult();
		updateThreadIdle(() { threadRequest_ = reset; });
		void finish(Sourced!string selectedModel, Exception error)
		{
			if (threadRequest_ !is reset)
				return;
			clearThreadRequest();
			if (error is null)
			{
				freshDefaultModel = selectedModel.value;
				apply(selectedModel.value, selectedModel.source);
				result.fulfill(modelApplied(change));
				reset.fulfill();
			}
			else
				reset.reject(error);
			drainPendingMessages();
		}
		try
			readDefaultModel(reset).then(
				(Sourced!string selected) { finish(selected, null); },
				(Exception error) { finish(Sourced!string.init, error); }).ignoreResult();
		catch (Exception error)
			finish(Sourced!string.init, error);
		return result;
	}

	private Promise!(Sourced!string) readDefaultModel(Promise!void reset)
	{
		return defaultModel((string method, string params) => sendCodexRequest(method, params), workDir, () {
			enforce(threadRequest_ is reset, "Codex session closed during model reset");
		});
	}

	private void reportModel(string model, string rawNotification)
	{
		import cydo.protocol : SessionMetadataEvent;

		if (model == currentModel)
			return;
		currentModel = model;
		output_.publish(TranslatedEvent(toJson(SessionMetadataEvent(model: model)), rawNotification));
	}

	private void handleModelRerouted(ModelReroutedParams params, string rawNotification)
	{
		reportModel(params.toModel, rawNotification);
	}

	private void reportInvalidNativeReply(string turnId, JsonRpcResponse response, string message)
	{
		import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;

		if (!alive_ || sequencer_.hasExited)
			return;
		TaskDiagnosticEvent diagnostic;
		diagnostic.severity = TaskDiagnosticSeverity.error;
		diagnostic.subject = agentMessageHandlingFailedSubject;
		diagnostic.body = message;
		auto event = TranslatedEvent(toJson(diagnostic), response.source.idup);
		event.retainAcrossReload = true;
		sequencer_.push(TurnFrameKind.other, turnId, () => output_.publish(event));
	}

	private void submitStart(PendingMessage submission)
	{
		startInFlight_ = true;
		trackSubmission(submission);
		auto selectedModel = requestedModel;
		auto selectedEffort = currentEffort;
		auto admission = sequencer_.begin(submission.wireId, submission.isContextBootstrap,
			(string turnId, string modelSource, Exception failure) {
				output_.afterHeld(() {
					bool freshTurn;
					if (failure !is null)
					{
						removeExpectedEchoMessage(submission);
						resetRejectedStart();
						rejectSubmission(submission, failure);
					}
					else
					{
						submission.turnId = turnId;
						freshTurn = observedTurn_.id != turnId;
						// Exit can release a successor receipt with the carrier still observed.
						if (!observedTurn_.id.length)
						{
							turnInProgress = true;
							observeTurn(turnId);
						}
						fulfillSubmission(submission);
					}
					onNextTick(socketManager, {
						sequencer_.receiptSettled(() {
							if (freshTurn)
								reportModel(selectedModel, modelSource);
							updateThreadIdle(() {
								removeInFlightMessage(submission);
								startInFlight_ = false;
								settleTurnStartWaiters();
							});
						});
					});
				});
			}, {
				if (selectedModel.length)
					server.setThreadModel(threadId, selectedModel);
			});
		try
		{
			TurnStartParams startParams;
			startParams.threadId = threadId;
			startParams.approvalPolicy = codexApprovalPolicyWire(approvalPolicy_);
			startParams.approvalsReviewer = "user";
			startParams.model = codexRequestModel(selectedModel);
			startParams.effort = selectedEffort;
			// Bootstrap input has no UI message to correlate.
			startParams.clientUserMessageId = submission.wireId;
			startParams.input = [TurnStartInput("text", submission.text)];
			startParams.sandboxPolicy = SandboxPolicy("externalSandbox", "enabled");
			sendCodexRequest("turn/start", toJson(startParams))
				.then((JsonRpcResponse response) {
					TurnStartResult result;
					try
					{
						result = response.getResult!TurnStartResult();
						enforce(result.turn.id.length, "turn/start returned an empty turn id");
						enforce(!admission.admittedTurn.length || admission.admittedTurn == result.turn.id,
							"turn/start returned a turn ID that contradicts native admission");
					}
					catch (Exception error)
					{
						if (!admission.admittedTurn.length)
							return sequencer_.refused(admission, error);
						reportInvalidNativeReply(admission.admittedTurn, response, error.msg);
						return;
					}
					submission.turnId = result.turn.id;
					sequencer_.admitted(admission, result.turn.id, response.source.idup);
				}, (Exception error) {
					// Confirmed exit settles input whose response was never read.
					if (!server.dead && alive_)
						sequencer_.refused(admission, error);
				}).ignoreResult();
		}
		catch (Exception error)
			sequencer_.refused(admission, error);
	}

	package void handleTurnStarted(TurnRef turn, string rawNotification)
	{
		import cydo.protocol : TurnWorkingEvent;

		if (turn.id.length == 0)
			return;
		updateThreadIdle(() { turnInProgress = true; });
		observeTurn(turn.id, rawNotification);
		if (!compaction_.isNull && compaction_.get.length == 0)
		{
			updateThreadIdle(() {
				compaction_ = turn.id;
				turnInProgress = true;
			});
			if (auto request = compactRequest_)
				acceptCompaction(request);
		}
		output_.publish(TranslatedEvent(toJson(TurnWorkingEvent()), rawNotification));
		drainPendingMessages();
	}

	private void clearThreadRequest()
	{
		updateThreadIdle(() { threadRequest_ = null; });
	}

	private void closeThreadWork(string reason)
	{
		rejectQueuedMessages(new Exception(reason ~ " before accepting message submission"));
		auto compact = compactRequest_;
		if (compact !is null)
			assert(compaction_.get.length == 0);
		updateThreadIdle(() {
			compactRequest_ = null;
			compaction_.nullify();
		});
		if (compact !is null)
		{
			compact.acceptance.reject(new Exception(reason ~ " during compaction"));
			// No compact turn started. The barrier only holds other output
			// and the exit callback.
			output_.commit(compact.barrier);
		}
		if (auto request = threadRequest_)
		{
			clearThreadRequest();
			request.reject(new Exception(reason ~ " during a thread request"));
		}
	}

	/// Called when the app-server process dies.
	package void onServerExit(int status)
	{
		auto ownerKilled = server !is null && server.killed;
		if (ownerKilled)
			threadStartError_ = null;
		rejectRouteReadiness();
		closeThreadWork("Codex app-server exited");
		abandonPendingCorrection();
		if (!alive_)
			return;
		execFailure_ = server.execFailure;
		if (ownerKind_ == RouteOwnerKind.task)
			memoryKill_ = server.memoryKill;
		if (!ownerKilled && threadId.length == 0 && !closing_ && threadStartError_ is null)
			threadStartError_ = new Exception("Codex app-server exited (status "
				~ status.to!string ~ ") before the thread started");
		beginEnding(EndingCause.exited, "Codex app-server exited");
		void report()
		{
			expectedEchoMessages_ = null;
			settleApprovals(false);
			reportClose(status);
		}
		if (ownerKind_ == RouteOwnerKind.child || sequencer_.hasExited)
			return report();
		sequencer_.exit(new Exception("Codex app-server exited before accepting message submission"), &report);
	}

	// ----- AgentSession interface -----

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception(
				"Codex session is no longer alive"));

		if (ownerKind_ == RouteOwnerKind.child)
			throw new AssertError("Cannot send a message through a Codex child route");
		// Extract text (only text blocks supported; throw on others).
		string text;
		foreach (ref b; content)
		{
			if (b.type == "text") text ~= b.text;
			else throw new Exception("Unsupported content block type for Codex: " ~ b.type);
		}

		auto submission = new PendingMessage(text, correlationId,
			isContextBootstrap);

		updateThreadIdle(() { pendingMessages_ ~= submission; });
		drainPendingMessages();
		return submission.promise;
	}

	void invalidatePendingSubmittedMessages()
	{
		if (!alive_)
			return;
		auto error = new SubmissionHistoryCancelled("Codex message submission was invalidated");
		rejectQueuedMessages(error);
		foreach (submission; expectedEchoMessages_[])
			if (!submission.nativeEchoSeen)
			{
				submission.cancelled = true;
				rejectSubmission(submission, error);
			}
		if (startInFlight_ && inFlightMessages_[$ - 1].cancelled)
			settleTurnStartWaiters();
	}

	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.refused(unsupportedImageInput); }

	private void updateThreadIdle(scope void delegate() change, scope void delegate() publish = null)
	{
		scope (exit) notifyInputState();
		const wasCompacting = manualCompactionInProgress;
		string previousTurn;
		auto wasBound = openNativeTurn(previousTurn);
		change();
		notifyThreadIdleChanged(() {
			if (publish)
				publish();
			if (undoTurnChangedHandler_)
			{
				string turn;
				auto bound = openNativeTurn(turn);
				if (wasBound != bound || previousTurn != turn)
					undoTurnChangedHandler_();
			}
		}, manualCompactionInProgress != wasCompacting);
	}

	private void notifyThreadIdleChanged(scope void delegate() publish, bool compactionChanged = false)
	{
		auto idle = threadIdle;
		const idleChanged = idle != lastReportedThreadIdle_;
		lastReportedThreadIdle_ = idle;
		if (idleChanged || compactionChanged)
			notifyPublishedStateChanged();
		publish();
		if (idleChanged)
			if (auto callback = threadIdleChangedHandler_)
				output_.afterHeld(callback);
	}

	/// Whether the live thread can accept an idle-only operation changed.
	@property void onThreadIdleChanged(void delegate() dg)
	{
		threadIdleChangedHandler_ = dg;
	}

	/// Published separately from ordinary turn status, including while output is held.
	@property void onUndoTurnChanged(void delegate() callback)
	{
		string publishedTurn;
		bool available = openNativeTurn(publishedTurn);
		undoTurnChangedHandler_ = callback is null ? null : () {
			string turn;
			bool bound = openNativeTurn(turn);
			if (bound == available && turn == publishedTurn)
				return;
			available = bound;
			publishedTurn = turn;
			callback();
		};
	}

	@property bool nativeHistoryTreeIdle() { return nativeHistoryIdle; }
	@property bool preservesPreUndoHistory() { return false; }

	@property bool nativeHistoryIdle()
	{
		return threadIdle;
	}

	@property void onNativeHistoryIdleChanged(void delegate() callback)
	{
		onThreadIdleChanged = callback;
	}

	@property void onNativeUndoScopeChanged(void delegate() callback)
	{
		onUndoTurnChanged = callback;
	}

	@property bool manualCompactionInProgress() const
	{
		return !compaction_.isNull;
	}

	@property bool threadIdle()
	{
		return threadRequestReady && betweenTurns;
	}

	/// The open native turn, if it can be named for an Undo preview.
	final bool openNativeTurn(out string turnId) const
	{
		// A compact reservation cannot be named before adoption or while
		// its completion is still being published.
		if (!compaction_.isNull && (!turnInProgress || observedTurn_.id != compaction_.get))
			return false;
		// A completion held behind an echo barrier has not reached history.
		if (startInFlight_ || sequencer_.busy || sequencer_.publishing || pendingMessages_.length || output_.hasHeldOutput
			|| (turnInProgress && observedTurn_.id.length == 0))
			return false;
		turnId = turnInProgress ? observedTurn_.id : null;
		return true;
	}

	private bool threadRequestReady()
	{
		return !inputClosed && threadId.length > 0 && threadRequest_ is null;
	}

	private bool betweenTurns() const
	{
		return noActiveOrInFlightTurn && pendingMessages_.length == 0;
	}

	private bool noActiveOrInFlightTurn() const
	{
		// inFlightMessages_ also covers startInFlight_.
		return compaction_.isNull && !sequencer_.busy && !turnInProgress && inFlightMessages_.length == 0;
	}

	private size_t interruptsInFlight_;

	void interrupt()
	{
		if (inputClosed || !threadId.length)
			return;
		++interruptsInFlight_;
		notifyInputState();
		void settled()
		{
			--interruptsInFlight_;
			notifyInputState();
		}
		server.interruptThread(threadId).then(&settled, (Exception e) {
			settled();
			warningf("turn/interrupt failed: %s", e.msg);
		}).ignoreResult();
	}

	bool kill()
	{
		assert(ownerKind_ != RouteOwnerKind.child,
			"Cannot kill the app-server through a Codex child route");
		return server.kill();
	}

	void end(EndMode mode)
	{
		server.thawForEnd();
		beginEnding(EndingCause.requested, "ending Codex session");
		if (mode == EndMode.terminate)
			server.terminate();
		else
			closeThread();
	}

	private bool drainingTree_;
	private bool finishingClose_;
	private Promise!ThreadRelease unroutedRelease_;

	private void settleClosingTree()
	{
		if (drainingTree_)
			server.settleStoppedTrees();
	}

	private void closeThread()
	{
		if (!alive_ || server.dead || drainingTree_ || finishingClose_)
			return;
		closing_ = true;
		rejectQueuedMessages(new Exception("Codex session closed before accepting message submission"));
		if (startupOutstanding_)
			return;
		if (ownerKind_ == RouteOwnerKind.task && threadId.length)
		{
			drainingTree_ = true;
			return drainTreeAndClose();
		}
		finishClose(threadStartError_ is null ? 0 : 1);
	}

	private void drainTreeAndClose()
	{
		bool drained;
		auto pending = server.stopTree(threadId, (string message) {
			import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;
			TaskDiagnosticEvent event;
			event.severity = TaskDiagnosticSeverity.warning;
			event.subject = "Codex interrupt failed";
			event.body = message;
			output_.publish(TranslatedEvent(toJson(event), null));
		}, drained);
		if (drained)
		{
			pending.ignoreResult();
			finishClose(threadStartError_ is null ? 0 : 1);
			return;
		}
		pending.then(() {
			// More notifications can arrive before this continuation runs.
			if (alive_ && !server.dead)
				drainTreeAndClose();
		}, (Exception) {
			// Confirmed server exit closes the session through onServerExit.
		}).ignoreResult();
	}

	private SessionEnding ending_;
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }

	void beginEnding(EndingCause cause, string reason)
	{
		updateThreadIdle(() {
			if (ending_.begin(cause))
			{
				settleApprovals(!server.inputClosed);
				ending_.notify(reason);
			}
		});
	}
	private void finishClose(int status)
	{
		if (finishingClose_ || !alive_)
			return;
		finishingClose_ = true;
		closeThreadWork("Codex session closed");
		if (ownerKind_ == RouteOwnerKind.child)
			return releaseClosedThread(status);
		sequencer_.exit(new Exception("Codex session closed before accepting message submission"),
			() => releaseClosedThread(status));
	}

	private void releaseClosedThread(int status)
	{
		abandonPendingCorrection();
		rejectRouteReadiness();
		auto release = threadId.length > 0
			? server.unregisterSession(threadId, &onServerExit) : unroutedRelease_;
		unroutedRelease_ = null;
		const closingTaskRoute = ownerKind_ == RouteOwnerKind.task && release !is null;
		if (closingTaskRoute)
			server.beginTaskRouteClose(tid, &onServerExit);
		else if (ownerKind_ != RouteOwnerKind.child)
			server.unregisterSessionByTid(tid, &onServerExit);
		observedTurn_ = ObservedTurn.init;
		if (release is null)
			reportClose(status);
		else
			release.then((ThreadRelease released) {
				if (closingTaskRoute)
					server.finishTaskRouteClose(tid, &onServerExit);
				if (released.cause == ThreadRelease.Cause.serverExit
					|| (released.cause == ThreadRelease.Cause.shutdown
						&& status == 0 && (released.status != 0 || !server.memoryKill.isNull)))
					onServerExit(released.status);
				else
					reportClose(status);
			}).ignoreResult();
	}

	private void reportClose(int status)
	{
		updateThreadIdle(() { alive_ = false; });
		assert(ending_.begun);
		auto cb = exitHandler_;
		exitHandler_ = null;
		if (cb)
			output_.afterHeld(() { cb(status); });
	}

	@property string pauseUnavailable() const
	{
		return routeReady_ ? server.pauseUnavailable : "Task is starting";
	}

	void signalScopeKill()
	{
		assert(ownerKind_ != RouteOwnerKind.child,
			"Cannot kill the app-server through a Codex child route");
		server.signalScopeKill();
	}
	void setFrozen(bool frozen) { server.setFrozen(frozen); }
	@property bool frozen() const { return server.frozen; }
	@property void onHeldReaped(void delegate() callback) { server.onHeldReaped = callback; }

	@property bool canKill() const { return alive_ && server.canKill; }
	private void delegate() reapedHandler_;
	@property void onReaped(void delegate() callback) { reapedHandler_ = callback; }
	@property string killScope() const { return server.killScope(tid); }

	// Not tracked: a command outliving its turn reports to the UI only.
	@property bool backgroundWorkObservable() { return false; }
	@property bool toolCallWaitUnbounded() { return true; }
	@property const(BackgroundWork)[] backgroundWork()
	{
		return null;
	}

	@property void onNativeSessionStarted(void delegate(string sessionId) callback)
	{
		nativeSessionStartedHandler_ = callback;
		if (nativeSessionId_ !is null && nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(nativeSessionId_);
	}
	package(cydo) Promise!void whenRouteReady()
	{
		if (inputClosed)
			return reject!void(new Exception("Codex fork source closed before route readiness"));
		if (routeReady_)
			return resolve();
		if (routeReadiness_ is null)
			routeReadiness_ = new Promise!void;
		return routeReadiness_;
	}

	private void rejectRouteReadiness()
	{
		if (auto ready = routeReadiness_)
		{
			routeReadiness_ = null;
			ready.reject(new Exception("Codex fork source closed before route readiness"));
		}
	}

	package @property void onRouteReady(void delegate() callback)
	{
		routeReadyHandler_ = callback;
		if (routeReady_ && routeReadyHandler_)
			routeReadyHandler_();
	}

	@property Nullable!ExecFailure execFailure() { return execFailure_; }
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
	@property Nullable!MemoryKill memoryKill() { return memoryKill_; }

	@property bool startupSettled() { return threadId.length > 0; }
	@property string startupFailure()
	{
		return threadStartError_ is null ? null : threadStartError_.msg;
	}
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }

	mixin ResourceSessionCallbacks;

	@property NativeRunHost resourceRunHost()
	{
		return ownerKind_ == RouteOwnerKind.task ? server : null;
	}

	private void delegate() resourceHistoryStale_;
	@property void onResourceHistoryStale(void delegate() callback) { resourceHistoryStale_ = callback; }

	@property void onOutput(void delegate(TranslatedEvent) dg) { output_.sink = dg; }
	package(cydo) void delegate() onSharedKill;
	private void delegate(string notice) startupWaitHandler_;
	private string lastStartupWait_;

	version (unittest) package(cydo) void emitStartupWaitForTest(string notice) { emitStartupWait(notice); }

	private void emitStartupWait(string notice)
	{
		if (startupWaitHandler_ && notice.length && lastStartupWait_ != notice)
		{
			lastStartupWait_ = notice;
			startupWaitHandler_(notice);
		}
	}

	package(cydo) @property void onStartupWait(void delegate(string notice) handler)
	{
		startupWaitHandler_ = handler;
		if (server !is null)
			emitStartupWait(server.startupWaitNotice);
	}

	@property void onStderr(void delegate(string line) dg) { stderrHandler_ = dg; }
	@property void onExit(void delegate(int status) dg) { exitHandler_ = dg; }
	@property void onToolCallsAbandoned(void delegate() dg) { toolCallsAbandonedHandler_ = dg; }
	@property bool toolCallsSurviveStdinClose() { return false; }
	private @property bool acceptsWork() const { return alive_ && !closing_ && (server is null || !server.dead); }
	private @property bool endingRequested() const { return ending_.begun && ending_.cause == EndingCause.requested; }
	private void delegate() publishedStateChanged_;


	private void notifyPublishedStateChanged()
	{
		if (publishedStateChanged_)
			publishedStateChanged_();
	}

	@property bool alive() { return alive_; }
	private LiveSwitchStateObserver inputStateObserver_;
	@property InputState inputState()
	{
		if (ownerKind_ == RouteOwnerKind.child)
			return InputState.busy;
		if (threadId.length == 0)
			return InputState.starting;
		if (inputClosed)
			return InputState.busy;
		return canDrainMessages && !pendingMessages_.length && output_.idle
			? InputState.ready : InputState.busy;
	}

	/// Snapshots can be emitted from the output sink while the queue flushes.
	@property InputState publishedInputState() { return inputStateObserver_.published; }

	private bool modelChangeAdmissible()
	{
		return ownerKind_ == RouteOwnerKind.task && acceptsWork && threadIdle
			&& !routeTurnInFlight() && !sequencer_.publishing && !startInFlight_
			&& pendingCorrection_ is null && !output_.hasHeldOutput && !interruptsInFlight_;
	}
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

	@property bool inputClosed()
	{
		return !alive_ || ending_.begun || (server !is null && server.inputClosed);
	}

	// ----- Notification handling (routed by CodexServerRouter) -----

	private enum TurnScope { item, usage, diagnostic }

	private bool admitsTurnEvent(string turnId, TurnScope scope_)
	{
		final switch (ownerKind_)
		{
		case RouteOwnerKind.task, RouteOwnerKind.forkOperation:
			return true;
		case RouteOwnerKind.child:
			if (!turnId.length)
			{
				if (scope_ == TurnScope.diagnostic)
					return true;
				throw new Exception("Codex turn-scoped notification has no turn ID");
			}
			final switch (scope_)
			{
			case TurnScope.item, TurnScope.diagnostic:
				return (turnId in observedChildTurnIds_) !is null;
			case TurnScope.usage:
				return turnOutputFor(turnId) !is null;
			}
		}
	}

	// Late items reach the output stream in their own row, without updating the running turn.
	private TurnOutput* turnOutputFor(string turnId)
	{
		return turnId.length && observedTurn_.id == turnId ? &observedTurn_.output : null;
	}

	private void discoverChildren(ChildSpawn[] spawns, string rawNotification)
	{
		foreach (spawn; spawns)
		{
			auto discovery = ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, spawn.threadId),
				ownerKind_ == RouteOwnerKind.child ? threadId : null, spawn.title,
				discoverySource: rawNotification);
			resourceDiscovered(discovery);
		}
	}

	private PendingMessage expectedUserEcho(string clientId)
	{
		foreach (expected; expectedEchoMessages_[])
			if (clientId.length == 0 ? expected.isContextBootstrap
				: !expected.isContextBootstrap && expected.wireId == clientId)
				return expected;
		return null;
	}

	private void validateUserEcho(ThreadItem item, string turnId)
	{
		enforce(item.id !in matchedUserEchoIds_, "Codex repeated a native user echo: " ~ item.id);
		auto submission = enforce(expectedUserEcho(item.clientId),
			"Codex native user echo has no expected submission");
		enforce(!submission.nativeEchoSeen, "Codex repeated a native user echo for the same submission");
		enforce(!submission.turnId.length || submission.turnId == turnId,
			"Codex native user echo has a different turn ID from its submission");
		enforce(userMessageText(item) == submission.text,
			"Codex native user echo text does not match expected submission");
		matchedUserEchoIds_[item.id] = true;
		submission.turnId = turnId;
		submission.nativeEchoSeen = true;
	}

	package void handleItemStarted(ItemStartedParams params, string rawNotification)
	{
		if (resourceDiscovered !is null)
			discoverChildren(childSpawn(params), rawNotification);
		if (!admitsTurnEvent(params.turnId, TurnScope.item))
			return;
		if (ownerKind_ != RouteOwnerKind.child && params.turnId.length > 0)
			noteLiveTurn(params.turnId);

		auto item = params.item;

		if (item.type == "userMessage")
		{
			// Echo of a submitted message: emitted once the submission is accepted.
			string[] unrecognized;
			auto ev = userMessageEvent(item, unrecognized);
			if (ownerKind_ == RouteOwnerKind.child)
			{
				if (auto turnOutput = turnOutputFor(params.turnId))
					attachUserBoundary(ev, params.turnId, false, turnOutput.hasUserOpener);
				closeForeignRow(params.turnId, rawNotification);
				output_.publish(TranslatedEvent(toJson(ev), rawNotification));
				foreach (event; unrecognized)
					output_.publish(TranslatedEvent(event, rawNotification));
				return;
			}
			auto submission = enforce(expectedUserEcho(item.clientId),
				"Codex native user echo no longer has a submission");
			scope (exit) settleClosingTree();
			removeExpectedEchoMessage(submission);
			notifyNativeSessionPersisted();
			submission.nativeEchoSeen = true;
			if (submission.cancelled)
				return;
			ev.correlation_id = submission.correlationId;
			if (auto turnOutput = turnOutputFor(params.turnId))
				// The context bootstrap occupies the opener position too.
				attachUserBoundary(ev, params.turnId, submission.isContextBootstrap
					|| isHarnessFramed(systemKeyword_, submission.text)
					|| isCodexContextualFragment(submission.text)
					|| isCodexPermissionsInstructionsText(submission.text), turnOutput.hasUserOpener);
			auto translated = TranslatedEvent(toJson(ev), rawNotification,
				AbsTime.init, 0, submission.isContextBootstrap);
			TranslatedEvent[] diagnostics;
			foreach (event; unrecognized)
				diagnostics ~= TranslatedEvent(event, rawNotification);
			closeForeignRow(params.turnId, rawNotification);
			output_.publishEcho(null, translated, diagnostics);
			return;
		}

		auto turnOutput = turnOutputFor(params.turnId);
		if (turnOutput)
			observedTurn_.lastItemId = item.id;

		if (item.type == "contextCompaction")
		{
			// The compaction itself is reported when the item completes;
			// until then, show that it is running.
			activeItems_[item.id] = ActiveItem(params.turnId, "contextCompaction");
			if (turnOutput)
			{
				import cydo.protocol : SessionStatusEvent;
				SessionStatusEvent statusEv;
				statusEv.status = "Compacting context...";
				output_.publish(TranslatedEvent(toJson(statusEv), rawNotification));
			}
			return;
		}

		OwnedJSONFragment patchInput;
		auto ev = itemStartedEvent(item, patchInput);
		auto translated = TranslatedEvent(toJson(ev), rawNotification);
		translated.turnActivity = itemStartActivity(item, turnOutput !is null);
		activeItems_[item.id] = ActiveItem(params.turnId, ev.item_type, ev.name, patchInput);
		// Result text can arrive here or in subsequent deltas.
		if (turnOutput && translated.turnActivity != TranslatedEvent.TurnActivity.notification
			&& item.type == "agentMessage")
			turnOutput.resultText = item.text;

		closeForeignRow(params.turnId, rawNotification);
		openRowTurn_ = params.turnId;
		output_.publish(translated);
	}

	/// Handle any delta notification (text, thinking, or command output).
	package void handleDelta(DeltaParams params, string deltaType, string rawNotification)
	{
		if (!admitsTurnEvent(params.turnId, TurnScope.item))
			return;
		auto itemId = params.itemId;
		if (!itemId.length && turnOutputFor(params.turnId))
			itemId = observedTurn_.lastItemId;
		if (itemId.length == 0)
			return;

		// Accumulate text deltas for result extraction.
		if (deltaType == "text_delta")
		{
			auto item = itemId in activeItems_;
			if (item !is null && item.type == "text")
				if (auto turnOutput = turnOutputFor(params.turnId.length ? params.turnId : item.turnId))
					turnOutput.resultText ~= params.delta;
		}

		import cydo.protocol : ItemDeltaEvent;
		ItemDeltaEvent ev;
		ev.item_id = itemId;
		ev.delta_type = deltaType;
		ev.content = params.delta;
		output_.publish(TranslatedEvent(toJson(ev), rawNotification));
	}

	/// Handle terminal interaction notification (stdin written to a running process).
	package void handleTerminalInteraction(TerminalInteractionParams params, string rawNotification)
	{
		if (!admitsTurnEvent(params.turnId, TurnScope.item))
			return;
		import cydo.protocol : ItemDeltaEvent;
		ItemDeltaEvent ev;
		ev.item_id = params.itemId;
		if (!ev.item_id.length && turnOutputFor(params.turnId))
			ev.item_id = observedTurn_.lastItemId;
		ev.delta_type = "stdin_delta";
		ev.content = params.stdin;
		output_.publish(TranslatedEvent(toJson(ev), rawNotification));
	}

	package void handleItemCompleted(ItemCompletedParams params, string rawNotification)
	{
		if (resourceDiscovered !is null)
			discoverChildren(childSpawn(params), rawNotification);
		if (!admitsTurnEvent(params.turnId, TurnScope.item))
			return;
		auto item = params.item;

		// Only items this session saw start are tracked; a user message is not.
		auto activeItem = item.id in activeItems_;
		if (activeItem is null || item.type == "userMessage")
			return;

		if (item.type == "contextCompaction")
		{
			// Clear the transient status before the durable compact boundary.
			import cydo.protocol : SessionStatusEvent;
			if (turnOutputFor(activeItem.turnId))
				output_.publish(TranslatedEvent(toJson(SessionStatusEvent()), rawNotification));
			foreach (event; compactionEvents(item))
				output_.publish(TranslatedEvent(event, rawNotification));
		}
		else
			foreach (event; itemCompletedEvents(item))
				output_.publish(TranslatedEvent(event, rawNotification));

		// Remove from tracking.
		if (observedTurn_.id == activeItem.turnId && observedTurn_.lastItemId == item.id)
			observedTurn_.lastItemId = null;
		activeItems_.remove(item.id);
	}

	package void handleTurnCompleted(TurnCompletedParams params, string rawNotification)
	{
		// Native completions have already been matched against the host cache.
		auto turn = params.turn;
		if (turn.id.length)
			finishTurnEchoes(turn.id, EchoLifetime.completed);
		bool observed = observedTurn_.id.length && observedTurn_.id == turn.id;
		auto finished = observed ? observedTurn_ : ObservedTurn.init;
		updateThreadIdle(() {
			observedTurn_ = ObservedTurn.init;
			turnInProgress = false;
		}, () {
			if (ownerKind_ == RouteOwnerKind.child)
			{
				if (observed)
					publishTurnEnd(turn, toJson(RawHistorySource(JSONFragment(rawNotification),
						[JSONFragment(finished.startSource)])), finished.output);
				else if (resourceHistoryStale_)
					resourceHistoryStale_();
				return;
			}

			if (auto callback = toolCallsAbandonedHandler_)
				output_.afterHeld(callback);
			publishTurnEnd(turn, rawNotification, finished.output);
		});
		drainPendingMessages();
	}

	private void closeForeignRow(string turnId, string source)
	{
		assert(turnId.length);
		if (openRowTurn_.length && openRowTurn_ != turnId)
			publishRowStop(source, UsageInfo(0, 0));
	}

	private void publishRowStop(string source, UsageInfo usage)
	{
		import cydo.protocol : TurnStopEvent;
		assert(openRowTurn_.length);
		TurnStopEvent stop;
		stop.model = currentModel;
		stop.usage = usage;
		output_.publish(TranslatedEvent(toJson(stop), source));
		lastStoppedRowTurn_ = openRowTurn_;
		openRowTurn_ = null;
	}

	private void publishTurnEnd(Turn turn, string resultSource, const ref TurnOutput turnOutput)
	{
		if (openRowTurn_.length && openRowTurn_ == turn.id)
			publishRowStop(resultSource, UsageInfo(0, 0));

		auto result = TranslatedEvent(
			toJson(turnResultEvent(turn, turnOutput.resultText)), resultSource);
		if (lastStoppedRowTurn_.length && lastStoppedRowTurn_ == turn.id)
			result.turnBoundary = HistoryBoundary("through:" ~ turn.id,
				HistoryBoundaryKind.agent_turn);
		if (!compaction_.isNull && compaction_.get == turn.id)
			output_.afterHeld(() {
				updateThreadIdle(() { compaction_.nullify(); },
					() { output_.publishInAction(result); });
			});
		else
			output_.publish(result);
		openRowTurn_ = null;
		lastStoppedRowTurn_ = null;
	}

	package void handleTokenUsageUpdated(TokenUsageUpdatedParams params, string rawNotification)
	{
		if (!admitsTurnEvent(params.turnId, TurnScope.usage))
			return;
		if (ownerKind_ == RouteOwnerKind.task)
		{
			SessionContextUsageEvent event;
			if (params.tokenUsage.last.totalTokens > 0)
				event.used_tokens = tokenCountForDisplay(params.tokenUsage.last.totalTokens);
			if (params.tokenUsage.modelContextWindow.get(0) > 0)
				event.context_window = tokenCountForDisplay(params.tokenUsage.modelContextWindow.get);
			output_.publish(TranslatedEvent(toJson(event), rawNotification));
		}
		if (!openRowTurn_.length || openRowTurn_ != params.turnId)
			return;

		auto usage = UsageInfo(0, 0);
		if (params.tokenUsage != TokenUsagePayload.init
			&& params.tokenUsage.last != TokenUsageBreakdown.init)
			usage = UsageInfo(tokenCountForDisplay(params.tokenUsage.last.inputTokens),
				tokenCountForDisplay(params.tokenUsage.last.outputTokens));
		publishRowStop(rawNotification, usage);
	}
}

version (unittest) package(cydo) CodexSession makeCodexSessionForTest(
	AppServerProcess server, int tid, SessionConfig config, string systemKeyword)
{
	auto session = new CodexSession(server, tid, config, systemKeyword);
	session.onLiveTurn = (string id) {};
	return session;
}

version (unittest) package(cydo) Session makeUnattachedCodexSessionForTest(Session = CodexSession)(
	int tid, SessionConfig config, out void delegate(int) confirmedExit)
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;

	auto server = makeTestAppServerProcess(new TestCodexConnection);
	auto session = new Session(server, tid, config, "SYSTEM");
	session.onLiveTurn = (string id) {};
	CodexSession route = session;
	server.registerSessionByTid(tid, route.asRouteTarget());
	confirmedExit = &server.confirmedExit;
	return session;
}

version (unittest) package(cydo) void readyCodexSessionForTest(CodexSession session, void delegate() onRouteReady = null)
{
	if (onRouteReady)
		session.onRouteReady = onRouteReady;
	SessionThreadStartResult started;
	started.thread.id = "test-thread";
	started.model = "model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
}

version (unittest) package(cydo) CodexSession makeCodexSubmissionSessionForTest(
	int tid, out void delegate(int) replyThenExit)
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = new CodexAgent().makeSession(server, tid, SessionConfig.init, RouteOwnerKind.task);
	session.onLiveTurn = (string id) {};
	SessionThreadStartResult started;
	started.thread.id = "submission-thread";
	started.model = "model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
	replyThenExit = (int status) {
		JsonRpcResponse response;
		response.result = jsonParse!SO(`{"turn":{"id":"started"}}`);
		connection.respond(connection.takeRequest("turn/start"), response);
		connection.disconnect("after turn/start reply", DisconnectType.graceful);
		server.confirmedExit(status);
	};
	return session;
}

// Compact turn emitted by the pinned app server with the summary refused.
version (unittest) package(cydo) enum failedCodexCompactTrace = [
	`{"method":"turn/started","params":{"threadId":"01a24615-ad38-7930-940f-e99d1383f8da","turn":{"id":"01a24615-af67-77f1-b163-e2cb153d192f","rootTurnId":"01a24615-af67-77f1-b163-e2cb153d192f","items":[],"itemsView":"notLoaded","status":"inProgress","error":null,"startedAt":1796472156,"completedAt":null,"durationMs":null}},"emittedAtMs":1796472156042}`,
	`{"method":"item/started","params":{"item":{"type":"contextCompaction","id":"01a24615-af92-7971-a657-dfadb6675ebe","startedAtMs":1796472156050,"completedAtMs":null},"threadId":"01a24615-ad38-7930-940f-e99d1383f8da","turnId":"01a24615-af67-77f1-b163-e2cb153d192f","startedAtMs":1796472156050},"emittedAtMs":1796472156050}`,
	`{"method":"error","params":{"error":{"message":"{\"error\":{\"message\":\"COMPACT_PROBE_REFUSED\",\"type\":\"invalid_request_error\"}}","codexErrorInfo":"other","additionalDetails":null,"misalignment":null},"willRetry":false,"threadId":"01a24615-ad38-7930-940f-e99d1383f8da","turnId":"01a24615-af67-77f1-b163-e2cb153d192f"},"emittedAtMs":1796472156165}`,
	`{"method":"turn/completed","params":{"threadId":"01a24615-ad38-7930-940f-e99d1383f8da","turn":{"id":"01a24615-af67-77f1-b163-e2cb153d192f","rootTurnId":"01a24615-af67-77f1-b163-e2cb153d192f","items":[],"itemsView":"notLoaded","status":"failed","error":{"message":"{\"error\":{\"message\":\"COMPACT_PROBE_REFUSED\",\"type\":\"invalid_request_error\"}}","codexErrorInfo":"other","additionalDetails":null,"misalignment":null},"startedAt":1796472156,"completedAt":1796472156,"durationMs":153}},"emittedAtMs":1796472156174}`,
];

version (unittest) package(cydo) CodexSession makeCodexCompactSessionForTest(int tid,
	out void delegate(string[] lines, bool acknowledge) receive, out void delegate() eof)
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = new CodexAgent().makeSession(server, tid, SessionConfig.init, RouteOwnerKind.task);
	session.onLiveTurn = (string) {};
	SessionThreadStartResult started;
	started.thread.id = "01a24615-ad38-7930-940f-e99d1383f8da";
	started.model = "model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
	receive = (string[] lines, bool acknowledge) {
		auto request = connection.takeRequest("thread/compact/start");
		if (acknowledge)
			connection.respond(request, jsonParse!JsonRpcResponse(`{"result":{}}`));
		foreach (line; lines)
			connection.receiveNotification(line);
	};
	eof = {
		connection.peerDisconnected("stdout EOF");
		server.confirmedExit(0);
	};
	return session;
}

version (unittest) package(cydo) final class TestCodexConnection : IConnection
{
	string[] sentMessages;
	package(cydo) ReadDataHandler readDataHandler;
	private DisconnectHandler disconnectHandler;
	private ConnectionState state_ = ConnectionState.connected;

	@property ConnectionState state()
	{
		return state_;
	}

	void send(scope Data[] data, int priority = DEFAULT_PRIORITY)
	{
		assert(state_ == ConnectionState.connected);
		ubyte[] message;
		foreach (ref datum; data)
			datum.enter((contents) { message ~= cast(ubyte[]) contents; });
		sentMessages ~= cast(string) message;
	}
	alias send = IConnection.send;

	void receiveThreadClosed(string threadId)
	{
		receiveNotification(`{"method":"thread/closed","params":` ~ toJson(ThreadIdParams(threadId)) ~ "}");
	}

	JsonRpcRequest takeRequest(string expectedMethod)
	{
		assert(sentMessages.length > 0,
			"Codex test connection has no pending request");
		auto request = jsonParse!JsonRpcRequest(sentMessages[0]);
		sentMessages = sentMessages[1 .. $];
		assert(request.method == expectedMethod,
			"Unexpected Codex request method: " ~ request.method);
		assert(request.id, "Codex request has no JSON-RPC id");
		return request;
	}

	JsonRpcRequest takeRequest(Params)(string expectedMethod, string expectedText)
	{
		auto request = takeRequest(expectedMethod);
		auto params = jsonParse!Params(toJson(request.params));
		assert(params.input.length == 1 && params.input[0].text == expectedText,
			"Unexpected Codex request input");
		return request;
	}

	void respond(JsonRpcRequest request, JsonRpcResponse response)
	{
		response.id = request.id;
		receive(toJson(response));
	}

	void receive(string message)
	{
		import ae.utils.array : asBytes;

		assert(readDataHandler !is null,
			"Codex test connection has no request handler");
		readDataHandler(Data(message.asBytes));
	}

	void receiveNotification(string notification)
	{
		import ae.utils.array : asBytes;

		readDataHandler(Data(notification.asBytes));
	}

	void disconnect(string reason = defaultDisconnectReason,
		DisconnectType type = DisconnectType.requested)
	{
		disconnectHandler(reason, type);
	}

	void peerDisconnected(string reason)
	{
		state_ = ConnectionState.disconnected;
		disconnectHandler(reason, DisconnectType.error);
	}
	@property void handleConnect(ConnectHandler value) {}
	@property void handleReadData(ReadDataHandler value) { readDataHandler = value; }
	@property void handleDisconnect(DisconnectHandler value) { disconnectHandler = value; }
	@property void handleBufferFlushed(BufferFlushedHandler value) {}
}

version (unittest) private final class TestSubmissionOutcome
{
	int acceptedCount;
	int rejectedCount;
	string rejectionMessage;
	Exception rejection;

	this(Promise!AgentSubmissionReceipt promise)
	{
		promise.then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			acceptedCount++;
		}, (Exception error) {
			rejectedCount++;
			rejectionMessage = error.msg;
			rejection = error;
		}).ignoreResult();
	}
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

private:

/// Build a JSON config override object passed as the "config" field in
/// thread/start params. Includes reasoning summary and, when available,
/// MCP server config for CyDo tools.
string buildConfigOverride(int tid, SessionConfig config)
{
	import std.array : join;
	import std.process : environment;

	JSONFragment[string] overrides;

	// Always request reasoning summaries from the model.
	overrides["model_reasoning_summary"] = JSONFragment(`"auto"`);

	// Verified against codex v0.147.0 (.cydo/tasks/34497/output.md): an unknown
	// config key here is silently ignored, so this key string is load-bearing.
	if (config.effort.length > 0)
		overrides["model_reasoning_effort"] = JSONFragment(toJson(config.effort));

	// Task types opt in to Codex's native collaboration tools and instructions.
	overrides["features.multi_agent"] = JSONFragment(toJson(config.allowNativeSubagents));

	// A loaded thread holds its writer lock, across processes, until Codex
	// unloads it: by default a minute after its last subscriber left. CyDo
	// unsubscribes when a thread's session ends, and the thread must then be
	// free for whichever app-server resumes it next.
	overrides["thread_unload_delay_secs"] = JSONFragment("0");

	// Force CyDo's MCP tools to be exposed as top-level DIRECT model tools rather
	// than nested inside Codex's code-mode `exec` sandbox. In code mode the exec
	// cell yields control back to the model after a 10s timer while an awaited
	// tools.mcp__cydo__Task(...) is still pending, which breaks the strict-blocking
	// invariant (parent must do no inference until the child completes). The
	// direct-call path awaits the full MCP result with no yield timer.
	// Note: features.code_mode=false is insufficient — model tool_mode metadata
	// ("code_mode_only") overrides the feature flag; this per-namespace knob wins.
	overrides["features.code_mode.direct_only_tool_namespaces"] = JSONFragment(`["mcp__cydo"]`);
	overrides["features.code_mode_only_strict_3p_tools"] = JSONFragment("false");

	// If CYDO_CODEX_COMPACT_LIMIT is set (test-only), override compaction threshold.
	auto compactLimit = environment.get("CYDO_CODEX_COMPACT_LIMIT", "");
	if (compactLimit.length > 0)
	{
		overrides["model_auto_compact_token_limit"] = JSONFragment(compactLimit);
		overrides["model_context_window"] = JSONFragment(compactLimit);
	}

	auto cydoBin = cydoBinaryPath;
	if (cydoBin.length > 0)
	{
		string[string] env;
		env["CYDO_TID"] = to!string(tid);
		env["CYDO_SOCKET"] = config.mcpSocketPath;
		env["CYDO_TOOL_PLACEHOLDERS"] = toJson(config.toolPlaceholders);
		env["CYDO_INCLUDE_TOOLS"] = config.includeTools is null ? "" : config.includeTools.join(",");

		auto toolTimeout = environment.get("CYDO_TEST_CODEX_MCP_TOOL_TIMEOUT_SEC", "");
		auto serverConfig = McpServerConfig(
			cydoBin,
			["mcp-server"],
			env,
			toolTimeout.length > 0 ? to!uint(toolTimeout) : 100000000,
			true,
			// The Codex 0.171.0 spike observed MCP elicitation without this override.
			"approve",
		);

		overrides["mcp_servers.cydo"] = JSONFragment(toJson(serverConfig));
	}

	return toJson(overrides);
}

unittest
{
	SessionConfig config;
	config.toolPlaceholders = [
		"singletons": "- integrate: Integrate changes.",
		"creatable_entry_points": "- agentic: Orchestrated session",
	];
	auto overrides = jsonParse!(JSONFragment[string])(buildConfigOverride(31, config));
	auto server = jsonParse!McpServerConfig(overrides["mcp_servers.cydo"].json);
	assert(server.required && server.default_tools_approval_mode == "approve");
	assert(overrides["features.code_mode_only_strict_3p_tools"].json == "false");
	assert(jsonParse!(JSONFragment[string])(overrides["mcp_servers.cydo"].json)
		["supports_parallel_tool_calls"].json == "false");
	assert(jsonParse!(string[string])(server.env["CYDO_TOOL_PLACEHOLDERS"])
		== config.toolPlaceholders);
	foreach (key; ["CYDO_CREATABLE_TYPES", "CYDO_SWITCHMODES", "CYDO_HANDOFFS", "CYDO_SINGLETONS"])
		assert(key !in server.env);
}

unittest
{
	@JSONPartial struct StartedNotification { ItemStartedParams params; }
	@JSONPartial struct CompletedNotification { ItemCompletedParams params; }
	import cydo.protocol : TurnStopEvent;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);
	session.handleTurnStarted(TurnRef("turn"), null);
	auto compactStarted = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn","item":{"id":"compact","type":"contextCompaction"}}}`);
	session.handleItemStarted(compactStarted.params, "compact-start");
	session.handleTokenUsageUpdated(TokenUsageUpdatedParams.init, "usage");
	auto compactCompleted = jsonParse!CompletedNotification(
		`{"params":{"item":{"id":"compact","type":"contextCompaction"}}}`);
	session.handleItemCompleted(compactCompleted.params, "compact-complete");
	import std.algorithm : canFind;
	assert(!emitted.canFind!(event => event.canFind(`"type":"turn/stop"`)));
	auto realStarted = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn","item":{"id":"message","type":"agentMessage"}}}`);
	session.handleItemStarted(realStarted.params, "message-start");
	session.handleTurnCompleted(TurnCompletedParams("thread", Turn("turn", "completed")), "turn-complete");
	int stops;
	foreach (event; emitted)
		if (event.canFind(`"type":"turn/stop"`)) stops++;
	assert(stops == 1);
}

unittest
{
	import std.string : indexOf;
	@JSONPartial struct EmittedTurnResult
	{
		string type;
		string subtype;
		@JSONOptional bool is_error;
		@JSONOptional string result;
		@JSONOptional string[] errors;
	}
	@JSONPartial struct CompletedNotification { TurnCompletedParams params; }
	@JSONPartial struct StartedNotification { ItemStartedParams params; }

	// A terminal turn failure (e.g. usage limit exceeded) must surface the
	// error in the turn/result event instead of reporting an empty success.
	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	session.onOutput((TranslatedEvent ev) { emitted ~= ev.translated; });
	auto failed = jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread-failed","turn":{"id":"turn-1","status":"failed",`
		~ `"error":{"message":"You've hit your usage limit.",`
		~ `"codexErrorInfo":"usageLimitExceeded","additionalDetails":null}}}}`);
	session.handleTurnCompleted(failed.params, "raw-failed");
	auto ev = jsonParse!EmittedTurnResult(emitted[$ - 1]);
	assert(ev.type == "turn/result");
	assert(emitted[$ - 1].indexOf(`"total_cost_usd"`) == -1);
	assert(ev.subtype == "error");
	assert(ev.is_error);
	assert(ev.result == "");
	assert(ev.errors == ["You've hit your usage limit."]);
	auto agent = new CodexAgent;
	assert(agent.isTurnResult(emitted[$ - 1]));
	assert(agent.extractResultText(emitted[$ - 1]) == "");

	// A failed turn keeps partial agent text separate from the error.
	auto partialStarted = jsonParse!StartedNotification(
		`{"params":{"threadId":"thread-failed","turnId":"turn-2",`
		~ `"item":{"id":"msg","type":"agentMessage","text":"Partial answer."}}}`);
	session.observeTurn("turn-2");
	session.handleItemStarted(partialStarted.params, "partial-start");
	failed.params.turn.id = "turn-2";
	session.handleTurnCompleted(failed.params, "raw-failed");
	ev = jsonParse!EmittedTurnResult(emitted[$ - 1]);
	assert(ev.is_error);
	assert(ev.result == "Partial answer.");
	assert(ev.errors == ["You've hit your usage limit."]);

	// A failed turn with no error payload still reports an error.
	auto failedNoDetail = jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread-failed","turn":{"id":"turn-3","status":"failed","error":null}}}`);
	session.handleTurnCompleted(failedNoDetail.params, "raw-failed-no-detail");
	ev = jsonParse!EmittedTurnResult(emitted[$ - 1]);
	assert(ev.is_error);
	assert(ev.result == "");
	assert(ev.errors == ["Unknown error"]);

	// A successful turn keeps the success subtype.
	int abandonments;
	session.onToolCallsAbandoned = () { abandonments++; };
	auto ok = jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread-failed","turn":{"id":"turn-4","status":"completed","error":null}}}`);
	session.handleTurnCompleted(ok.params, "raw-ok");
	assert(abandonments == 1);
	ev = jsonParse!EmittedTurnResult(emitted[$ - 1]);
	assert(ev.subtype == "success");
	assert(!ev.is_error);
	assert(indexOf(emitted[$ - 1], `"end_reason"`) < 0);

	// An interrupted turn says so.
	auto interrupted = jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread-failed","turn":{"id":"turn-5","status":"interrupted","error":null}}}`);
	session.handleTurnCompleted(interrupted.params, "raw-interrupted");
	assert(abandonments == 2);
	assert(indexOf(emitted[$ - 1], `"end_reason":"interrupted"`) >= 0, emitted[$ - 1]);
}

unittest
{
	import std.string : indexOf;

	SessionConfig noEffort;
	auto overrides = buildConfigOverride(1, noEffort);
	assert(overrides.indexOf(`"model_reasoning_summary":"auto"`) >= 0,
		"Codex config must request reasoning summaries; actual=" ~ overrides
		~ " (rollout.d isExactCapturedThreadSettings expects a \"reasoning_summary\":\"auto\" key "
		~ "from this knob; if it changes, that predicate's key list and exact value must change too)");
	assert(overrides.indexOf(`"features.code_mode.direct_only_tool_namespaces":["mcp__cydo"]`) >= 0,
		"Codex config must expose CyDo MCP tools as direct calls; actual=" ~ overrides);
	assert(overrides.indexOf(`"model_reasoning_effort"`) < 0,
		"empty effort must not add the key at all; actual=" ~ overrides);

	// 22. a non-empty effort adds the model_reasoning_effort key verbatim
	SessionConfig withEffort;
	withEffort.effort = "high";
	auto overridesWithEffort = buildConfigOverride(1, withEffort);
	assert(overridesWithEffort.indexOf(`"model_reasoning_effort":"high"`) >= 0,
		"Codex config must carry model_reasoning_effort; actual=" ~ overridesWithEffort);
}

unittest
{
	import std.json : parseJSON;
	import std.string : indexOf;

	// The feature switch controls tool availability. Catalogued models still
	// report their own multi_agent_version in turn_context.
	foreach (allowNativeSubagents; [false, true])
	{
		SessionConfig config;
		config.allowNativeSubagents = allowNativeSubagents;
		auto overrides = parseJSON(buildConfigOverride(1, config));
		assert(overrides["features.multi_agent"].boolean == allowNativeSubagents);
		auto instructions = CodexAgent.buildDeveloperInstructions(allowNativeSubagents);
		assert((instructions.indexOf("spawn_agent") < 0) == allowNativeSubagents);
	}
}

unittest
{
	@JSONPartial
	struct StartedNotification
	{
		ItemStartedParams params;
	}

	@JSONPartial
	struct EmittedStartedEvent
	{
		string type;
		string name;
		@JSONOptional JSONFragment input;
	}

	enum userCommand =
		`/run/current-system/sw/bin/zsh -lc "python - <<'PY'\nprint(\"wrapped\")\nPY"`;
	enum wrappedCommand =
		`/nix/store/00000000000000000000000000000000-bash-5.3p9/bin/bash -lc "/run/current-system/sw/bin/zsh -lc \"python - <<'PY'\nprint(\\\"wrapped\\\")\nPY\""`;
	auto startedPayload =
		`{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-command","turnId":"turn-command","item":{"id":"call_command","type":"commandExecution","command":`
		~ toJson(wrappedCommand)
		~ `,"commandActions":[{"type":"unknown","command":`
		~ toJson(userCommand)
		~ `}]}}}`;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);

	auto started = jsonParse!StartedNotification(startedPayload);
	session.handleItemStarted(started.params, startedPayload);

	auto startedEvent = jsonParse!EmittedStartedEvent(emitted[0]);
	assert(startedEvent.type == "item/started");
	assert(startedEvent.name == "commandExecution");
	auto input = startedEvent.input.json;
	assert(input == `{"command":` ~ toJson(userCommand) ~ "}", input);
}

unittest
{
	import cydo.foundation.system.known_messages : KnownSystemMessageKind, wrapKnownSystemMessage;
	import cydo.protocol : ItemStartedEvent;

	import cydo.foundation.testing : drainNextTicks;

	@JSONPartial struct StartedNotification { ItemStartedParams params; }
	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	TranslatedEvent[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev; }
	session.onOutput(&sink);
	session.notifyNativeSessionStarted("bootstrap-thread");
	string[] persisted;
	session.onNativeSessionPersisted = (id) { persisted ~= id; };
	assert(persisted.length == 0);
	bool[string] reportedTurns;
	session.onLiveTurn = (string id) { reportedTurns[id] = true; };
	auto bootstrapSubmission = new CodexSession.PendingMessage("ignored", null, true);
	auto ordinarySubmission = new CodexSession.PendingMessage("ordinary", "ordinary-nonce", false);
	bootstrapSubmission.promise.ignoreResult();
	session.fulfillSubmission(bootstrapSubmission);
	ordinarySubmission.promise.ignoreResult();
	session.fulfillSubmission(ordinarySubmission);
	session.expectedEchoMessages_ ~= bootstrapSubmission;
	session.expectedEchoMessages_ ~= ordinarySubmission;
	auto bootstrap = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn-1","item":{"id":"bootstrap","type":"userMessage","content":[{"type":"text","text":"ignored"}]}}}`);
	session.observeTurn("turn-1");
	session.handleItemStarted(bootstrap.params, "bootstrap");
	drainNextTicks();
	assert(emitted.length == 1 && emitted[0].isContextBootstrap && persisted == ["bootstrap-thread"]);
	auto ordinary = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn-1","item":{"id":"ordinary","type":"userMessage","clientId":"ordinary-nonce","content":[{"type":"text","text":"ordinary"}]}}}`);
	session.handleItemStarted(ordinary.params, "ordinary");
	drainNextTicks();
	auto ordinaryEvent = jsonParse!ItemStartedEvent(emitted[1].translated);
	assert(emitted.length == 2 && !emitted[1].isContextBootstrap
		&& ordinaryEvent.correlation_id == "ordinary-nonce"
		&& session.expectedEchoMessages_.length == 0 && persisted == ["bootstrap-thread"]);

	// Neither the context opener nor a message steered into its turn anchors undo.
	assert(jsonParse!ItemStartedEvent(emitted[0].translated).history_boundary
		== HistoryBoundary.init);
	assert(ordinaryEvent.history_boundary == HistoryBoundary.init);
	void echo(string turnId, string text)
	{
		auto submission = new CodexSession.PendingMessage(text, text ~ "-nonce", false);
		submission.promise.ignoreResult();
		session.fulfillSubmission(submission);
		session.expectedEchoMessages_ ~= submission;
		if (!session.observedTurn_.id.length)
			session.observeTurn(turnId);
		session.handleItemStarted(jsonParse!StartedNotification(`{"params":{"turnId":"`
			~ turnId ~ `","item":{"id":` ~ toJson(text) ~ `,"type":"userMessage","clientId":` ~ toJson(submission.wireId) ~ `,"content":`
			~ `[{"type":"text","text":` ~ toJson(text) ~ `}]}}}`).params, text);
		drainNextTicks();
	}
	echo("turn-1", "steer");
	assert(jsonParse!ItemStartedEvent(emitted[2].translated).history_boundary
		== HistoryBoundary.init);

	auto assistant = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn-1","item":{"id":"reply","type":"agentMessage","text":"Reply"}}}`);
	session.handleItemStarted(assistant.params, "reply");

	// The end of the turn is reported with its result, for the pipeline to
	// place on the turn's last turn/stop.
	@JSONPartial struct CompletedNotification { TurnCompletedParams params; }
	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-1","status":"completed"}}}`).params,
		"completed");
	assert(emitted[$ - 1].turnBoundary
		== HistoryBoundary("through:turn-1", HistoryBoundaryKind.agent_turn));
	echo("turn-2", "next");
	assert(jsonParse!ItemStartedEvent(emitted[$ - 1].translated).history_boundary
		== HistoryBoundary("before:turn-2", HistoryBoundaryKind.user));
	assert(reportedTurns.length == 2 && "turn-1" in reportedTurns && "turn-2" in reportedTurns);

	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-2","status":"completed"}}}`).params,
		"completed");
	enum contextPrefixedPrompt = "<environment_context>explain this marker";
	echo("turn-3", contextPrefixedPrompt);
	auto confirmed = jsonParse!ItemStartedEvent(emitted[$ - 1].translated);
	assert(confirmed.correlation_id == contextPrefixedPrompt ~ "-nonce");
	assert(!confirmed.is_meta, "A confirmed submission echo must remain non-meta");
	assert(confirmed.history_boundary == HistoryBoundary("before:turn-3", HistoryBoundaryKind.user));

	session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "CYDO");
	emitted = null;
	session.onOutput(&sink);
	echo("turn-1", "[CYDO: Mode switch: a -> b]\n\nx\n\n[/CYDO]");
	assert(emitted.length == 1);
	auto modeSwitch = jsonParse!ItemStartedEvent(emitted[0].translated);
	assert(!modeSwitch.is_meta);
	assert(modeSwitch.history_boundary == HistoryBoundary.init);

	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-1","status":"completed"}}}`).params,
		"completed");
	auto beforeEcho = emitted.length;
	echo("turn-2", "[SYSTEM: not ours]");
	assert(emitted.length == beforeEcho + 1);
	auto nextOpener = jsonParse!ItemStartedEvent(emitted[$ - 1].translated);
	assert(nextOpener.history_boundary == HistoryBoundary("before:turn-2", HistoryBoundaryKind.user));

	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-2","status":"completed"}}}`).params,
		"completed");
	echo("turn-3", wrapKnownSystemMessage("CYDO", KnownSystemMessageKind.waitEnded, "body"));
	assert(jsonParse!ItemStartedEvent(emitted[$ - 1].translated).history_boundary
		== HistoryBoundary.init);

	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-3","status":"completed"}}}`).params,
		"completed");
	echo("turn-4", wrapKnownSystemMessage("CYDO", KnownSystemMessageKind.waitEndedByUser, "body"));
	assert(jsonParse!ItemStartedEvent(emitted[$ - 1].translated).history_boundary
		== HistoryBoundary("before:turn-4", HistoryBoundaryKind.user));

	session.handleTurnCompleted(jsonParse!CompletedNotification(
		`{"params":{"threadId":"thread","turn":{"id":"turn-4","status":"completed"}}}`).params,
		"completed");
	echo("turn-5", wrapKnownSystemMessage("CYDO", KnownSystemMessageKind.waitEndedByMessage, "body"));
	assert(jsonParse!ItemStartedEvent(emitted[$ - 1].translated).history_boundary
		== HistoryBoundary.init);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	@JSONPartial struct StartedNotification { ItemStartedParams params; }

	void ignoreOutput(TranslatedEvent event) {}

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1,
		SessionConfig.init, "SYSTEM");
	session.onOutput(&ignoreOutput);
	auto first = new CodexSession.PendingMessage("first", "first-nonce", false);
	auto second = new CodexSession.PendingMessage("second", "second-nonce", false);
	session.expectedEchoMessages_ ~= [first, second];
	auto outOfOrder = jsonParse!StartedNotification(
		`{"params":{"turnId":"turn-1","item":{"id":"native-second","type":"userMessage","clientId":"second-nonce","content":[{"type":"text","text":"second"}]}}}`);
	session.handleItemStarted(outOfOrder.params, "second");
	assert(second.nativeEchoSeen && !first.nativeEchoSeen);
	assert(session.expectedEchoMessages_[] == [first]);

	foreach (unknown; ["unknown", null])
	{
		outOfOrder.params.item.id = "unknown";
		outOfOrder.params.item.clientId = unknown;
		assertThrown!Exception(session.handleItemStarted(outOfOrder.params, "unexpected"));
	}
	auto bootstrap = new CodexSession.PendingMessage("bootstrap", null, true);
	session.expectedEchoMessages_ ~= bootstrap;
	assertThrown!AssertError(session.trackSubmission(
		new CodexSession.PendingMessage("second bootstrap", null, true)));
}

unittest
{
	import std.algorithm.searching : canFind;

	@JSONPartial struct StartedNotification { ItemStartedParams params; }
	@JSONPartial struct EmittedStartedEvent { JSONFragment input; }
	@JSONPartial struct ParsedCommandInput { string command; }

	enum startedPayload =
		`{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"019f815e-a188-7ae1-8802-4bb069784c21","turnId":"019f8595-526f-7df3-9824-f7bda4b4c0f9","item":{"type":"commandExecution","id":"exec-24065314-fcdb-4934-8299-1cd7bd4095bc","command":"/run/current-system/sw/bin/zsh -lc \"wc -l /home/vladimir/work/cydo/.cydo/tasks/32026/output.md && sed -n '1,520p' /home/vladimir/work/cydo/.cydo/tasks/32026/output.md\"","cwd":"/home/vladimir/work/cydo/.cydo/tasks/31903/worktree","status":"inProgress","processId":"16474","commandActions":[{"type":"read","command":"sed -n '1,520p' /home/vladimir/work/cydo/.cydo/tasks/32026/output.md","name":"output.md","path":"/home/vladimir/work/cydo/.cydo/tasks/32026/output.md"}],"source":"unifiedExecStartup"}}}`;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);

	auto started = jsonParse!StartedNotification(startedPayload);
	session.handleItemStarted(started.params, startedPayload);
	auto startedEvent = jsonParse!EmittedStartedEvent(emitted[0]);
	auto input = jsonParse!ParsedCommandInput(startedEvent.input.json);
	assert(
		input.command.canFind("wc -l") && input.command.canFind("sed -n"),
		"expected compound commandExecution input to preserve both wc and sed; actual="
			~ input.command,
	);
}

unittest
{
	enum multiActions =
		`[{"type":"read","command":"sed -n '1,1p' file"},{"type":"read","command":"sed -n '2,2p' file"}]`;
	enum wrappedCommand =
		`/nix/store/bash/bin/bash -lc "sed -n '1,1p' file\nprintf '\n--- section ---\n'\nsed -n '2,2p' file"`;

	auto input = extractCommandExecutionInput(JSONFragment(multiActions), JSONFragment.init, wrappedCommand);
	assert(input == `{"command":` ~ toJson(wrappedCommand) ~ "}", input);
}

unittest
{
	class RecordingCodexSession : CodexSession
	{
		string[] methods;
		string[] sentParams;

		this()
		{
			super(new AppServerProcess, 1, SessionConfig.init, "SYSTEM");
			onLiveTurn = (string id) {};
		}

		override protected Promise!JsonRpcResponse sendCodexRequest(string method,
			string params, void delegate() onDispatched = null)
		{
			methods ~= method;
			sentParams ~= params;
			if (onDispatched !is null)
				onDispatched();
			return resolve(codexWireResponse(method == "turn/start"
				? `{"id":1,"result":{"turn":{"id":"started-turn"}}}`
				: `{"id":1,"result":{}}`));
		}
	}

	ThreadForkParams tfp;
	tfp.threadId = "thread-parent";
	tfp.lastTurnId = "turn-boundary";
	tfp.excludeTurns = true;
	tfp.model = "gpt-5.3-codex";
	tfp.cwd = "/tmp/worktree";
	tfp.approvalPolicy = "never";
	tfp.approvalsReviewer = "user";
	tfp.sandbox = "danger-full-access";
	tfp.developerInstructions = "dev-instructions";
	tfp.config = JSONFragment(`{"mcp_servers.cydo":{"command":"cydo"}}`);
	auto forkJson = toJson(tfp);
	assert(
		forkJson == `{"threadId":"thread-parent","lastTurnId":"turn-boundary","excludeTurns":true,"model":"gpt-5.3-codex","cwd":"/tmp/worktree","approvalPolicy":"never","approvalsReviewer":"user","sandbox":"danger-full-access","developerInstructions":"dev-instructions","config":{"mcp_servers.cydo":{"command":"cydo"}}}`,
		"thread/fork payload must include the source thread and turn boundary; actual=" ~ forkJson,
	);

	// A direct turn/start carries the browser correlation UUID to Codex.
	TurnStartParams startParams;
	startParams.threadId = "thread-start";
	startParams.approvalPolicy = "untrusted";
	startParams.approvalsReviewer = "user";
	startParams.clientUserMessageId = "caller-uuid-start";
	startParams.input = [TurnStartInput("text", "stage and nix flake check")];
	startParams.sandboxPolicy = SandboxPolicy("externalSandbox", "enabled");
	auto startJson = toJson(startParams);
	assert(
		startJson == `{"threadId":"thread-start","approvalPolicy":"untrusted","approvalsReviewer":"user","clientUserMessageId":"caller-uuid-start","input":[{"type":"text","text":"stage and nix flake check"}],"sandboxPolicy":{"type":"externalSandbox","networkAccess":"enabled"}}`,
		"turn/start payload must preserve the caller UUID; actual=" ~ startJson,
	);

	// A message queued before thread/start retains its own UUID until the
	// thread is ready and drainPendingMessages resubmits it.
	auto queuedStart = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	queuedStart.sendMessage([ContentBlock("text", "queued start")], "uuid-queued-start").ignoreResult();
	assert(queuedStart.pendingMessages_.length == 1
		&& queuedStart.pendingMessages_[0].correlationId == "uuid-queued-start"
		&& !queuedStart.pendingMessages_[0].isContextBootstrap);

	// The same association is retained while waiting for an active turn's
	// native ID, before the message is submitted as turn/start.
	auto queuedSteer = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	queuedSteer.threadId = "thread-queued-steer";
	queuedSteer.turnInProgress = true;
	queuedSteer.sendMessage([ContentBlock("text", "queued steer")], "uuid-queued-steer").ignoreResult();
	assert(queuedSteer.pendingMessages_.length == 1
		&& queuedSteer.pendingMessages_[0].correlationId == "uuid-queued-steer"
		&& !queuedSteer.pendingMessages_[0].isContextBootstrap);

	// Context bootstrap deliberately has no native user-message ID for either
	// turn/start.
	TurnStartParams bootstrapStart;
	bootstrapStart.threadId = "thread-bootstrap";
	bootstrapStart.approvalPolicy = "on-request";
	bootstrapStart.approvalsReviewer = "user";
	bootstrapStart.input = [TurnStartInput("text", "bootstrap context")];
	bootstrapStart.sandboxPolicy = SandboxPolicy("externalSandbox", "enabled");
	assert(toJson(bootstrapStart)
		== `{"threadId":"thread-bootstrap","approvalPolicy":"on-request","approvalsReviewer":"user","input":[{"type":"text","text":"bootstrap context"}],"sandboxPolicy":{"type":"externalSandbox","networkAccess":"enabled"}}`);
	// The real immediate start and active steer branches preserve the browser
	// UUID in the request handed to Codex.
	auto direct = new RecordingCodexSession;
	direct.threadId = "thread-direct";
	direct.sendMessage([ContentBlock("text", "direct message")], "uuid-direct").ignoreResult();
	assert(direct.methods == ["turn/start"]);
	assert(direct.sentParams[0]
		== "{\"threadId\":\"thread-direct\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"clientUserMessageId\":\"uuid-direct\",\"input\":[{\"type\":\"text\",\"text\":\"direct message\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");

	auto active = new RecordingCodexSession;
	active.threadId = "thread-active";
	active.turnInProgress = true;
	active.observedTurn_.id = "turn-active";
	active.sendMessage([ContentBlock("text", "steered message")], "uuid-steered").ignoreResult();
	assert(active.methods == ["turn/start"]);
	assert(active.sentParams[0]
		== "{\"threadId\":\"thread-active\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"clientUserMessageId\":\"uuid-steered\",\"input\":[{\"type\":\"text\",\"text\":\"steered message\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");

	// A pre-thread queued message drains to turn/start with its stored UUID.
	auto queuedStartDrain = new RecordingCodexSession;
	queuedStartDrain.sendMessage([ContentBlock("text", "queued start")],
		"uuid-queued-start-drain").ignoreResult();
	assert(queuedStartDrain.methods.length == 0);
	SessionThreadStartResult queuedStartResult;
	queuedStartResult.thread.id = "thread-queued-start";
	queuedStartResult.model = "model";
	queuedStartDrain.onThreadStarted(Sourced!SessionThreadStartResult(queuedStartResult, ""), null, "/workspace");
	assert(queuedStartDrain.methods == ["turn/start"]);
	assert(queuedStartDrain.sentParams[0]
		== "{\"threadId\":\"thread-queued-start\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"model\":\"model\",\"clientUserMessageId\":\"uuid-queued-start-drain\",\"input\":[{\"type\":\"text\",\"text\":\"queued start\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");

	// A message queued before Codex knows the active turn drains to turn/start
	// with the same stored UUID.
	auto queuedSteerDrain = new RecordingCodexSession;
	queuedSteerDrain.threadId = "thread-queued-steer";
	queuedSteerDrain.turnInProgress = true;
	queuedSteerDrain.sendMessage([ContentBlock("text", "queued steer")],
		"uuid-queued-steer-drain").ignoreResult();
	assert(queuedSteerDrain.methods.length == 0);
	queuedSteerDrain.handleTurnStarted(TurnRef("turn-queued-steer"), null);
	assert(queuedSteerDrain.methods == ["turn/start"]);
	assert(queuedSteerDrain.sentParams[0]
		== "{\"threadId\":\"thread-queued-steer\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"clientUserMessageId\":\"uuid-queued-steer-drain\",\"input\":[{\"type\":\"text\",\"text\":\"queued steer\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");

	// Bootstrap/context traffic alone omits a native client ID while retaining
	// the existing UI reconciliation correlation.
	auto bootstrapStartDrain = new RecordingCodexSession;
	bootstrapStartDrain.threadId = "thread-bootstrap-start";
	bootstrapStartDrain.sendMessage([ContentBlock("text", "bootstrap context")],
		"bootstrap-ui-start", true).ignoreResult();
	assert(bootstrapStartDrain.methods == ["turn/start"]);
	assert(bootstrapStartDrain.sentParams[0]
		== "{\"threadId\":\"thread-bootstrap-start\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"input\":[{\"type\":\"text\",\"text\":\"bootstrap context\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");
	assert(bootstrapStartDrain.expectedEchoMessages_.length == 1
		&& bootstrapStartDrain.expectedEchoMessages_[0].correlationId == "bootstrap-ui-start");

	auto bootstrapSteerDrain = new RecordingCodexSession;
	bootstrapSteerDrain.threadId = "thread-bootstrap-steer";
	bootstrapSteerDrain.turnInProgress = true;
	bootstrapSteerDrain.observedTurn_.id = "turn-bootstrap-steer";
	bootstrapSteerDrain.sendMessage([ContentBlock("text", "bootstrap context")],
		"bootstrap-ui-steer", true).ignoreResult();
	assert(bootstrapSteerDrain.methods == ["turn/start"]);
	assert(bootstrapSteerDrain.sentParams[0]
		== "{\"threadId\":\"thread-bootstrap-steer\",\"approvalPolicy\":\"never\",\"approvalsReviewer\":\"user\",\"input\":[{\"type\":\"text\",\"text\":\"bootstrap context\"}],\"sandboxPolicy\":{\"type\":\"externalSandbox\",\"networkAccess\":\"enabled\"}}");
	assert(bootstrapSteerDrain.expectedEchoMessages_.length == 1
		&& bootstrapSteerDrain.expectedEchoMessages_[0].correlationId == "bootstrap-ui-steer");

	@JSONPartial
	struct StartedNotification
	{
		ItemStartedParams params;
	}

	@JSONPartial
	struct CompletedNotification
	{
		ItemCompletedParams params;
	}

	@JSONPartial
	struct EmittedStartedEvent
	{
		string type;
		string tool_server;
		@JSONOptional JSONFragment input;
	}

	@JSONPartial
	struct AskQuestionOption
	{
		string label;
		string description;
	}

	@JSONPartial
	struct AskQuestion
	{
		string header;
		string question;
		AskQuestionOption[] options;
		@JSONOptional bool multiSelect;
	}

	@JSONPartial
	struct AskUserQuestionInput
	{
		AskQuestion[] questions;
	}

	@JSONPartial
	struct EmittedResultEvent
	{
		string type;
		JSONFragment content;
	}

	@JSONPartial
	struct DeltaNotification
	{
		DeltaParams params;
	}

	@JSONPartial
	struct EmittedDeltaEvent
	{
		string type;
		string item_id;
		string delta_type;
		string content;
	}

	@JSONPartial
	struct TextContentBlock
	{
		string type;
		@JSONOptional string text;
	}

	enum startedPayload =
		`{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-ask","turnId":"turn-ask","item":{"id":"mcp-call-ask","type":"mcpToolCall","server":"cydo","tool":"AskUserQuestion","arguments":{"questions":[{"header":"Test","question":"Do you agree?","options":[{"label":"Yes","description":"Confirm"},{"label":"No","description":"Deny"}],"multiSelect":false}]}}}}`;

	enum completedPayload =
		`{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-ask","item":{"id":"mcp-call-ask","type":"mcpToolCall","result":{"content":[{"type":"text","text":"User has answered your questions: \"Do you agree?\"=\"Yes\"."}]}}}}`;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);

	auto started = jsonParse!StartedNotification(startedPayload);
	session.handleItemStarted(started.params, startedPayload);

	auto completed = jsonParse!CompletedNotification(completedPayload);
	session.handleItemCompleted(completed.params, completedPayload);

	auto startedEvent = jsonParse!EmittedStartedEvent(emitted[0]);
	auto resultEvent = jsonParse!EmittedResultEvent(emitted[$ - 1]);

	// The task runner tells the announcement of a CyDo tool call from the
	// agent's other work by its server.
	assert(startedEvent.tool_server == "cydo");

	bool inputOk = false;
	const(char)[] actualInput = "<missing>";
	if (startedEvent.input.json !is null)
	{
		actualInput = startedEvent.input.json;
		const parsedInput = jsonParse!AskUserQuestionInput(startedEvent.input.json);
		inputOk =
			parsedInput.questions.length == 1
			&& parsedInput.questions[0].header == "Test"
			&& parsedInput.questions[0].question == "Do you agree?"
			&& parsedInput.questions[0].options.length == 2
			&& parsedInput.questions[0].options[0].label == "Yes";
	}

	auto blocks = jsonParse!(TextContentBlock[])(resultEvent.content.json);
	const actualResult =
		blocks.length > 0 && blocks[0].text.length > 0 ? blocks[0].text : "<empty>";
	const resultOk =
		blocks.length == 1
		&& blocks[0].type == "text"
		&& actualResult == `User has answered your questions: "Do you agree?"="Yes".`;

	assert(
		inputOk && resultOk,
		"expected Codex mcpToolCall AskUserQuestion payload to survive translation; "
			~ "actual input=" ~ actualInput ~ " actual result=" ~ actualResult,
	);

	enum lateDeltaPayload =
		`{"jsonrpc":"2.0","method":"item/commandExecution/outputDelta","params":{"threadId":"thread-ask","turnId":"turn-ask","itemId":"mcp-call-ask","delta":"late-output-marker\n"}}`;

	auto lateDelta = jsonParse!DeltaNotification(lateDeltaPayload);
	session.handleTurnCompleted(TurnCompletedParams("thread-ask"),
		`{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-ask"}}`);
	session.handleDelta(lateDelta.params, "output_delta", lateDeltaPayload);

	auto lateDeltaEvent = jsonParse!EmittedDeltaEvent(emitted[$ - 1]);
	assert(
		lateDeltaEvent.type == "item/delta"
			&& lateDeltaEvent.item_id == "mcp-call-ask"
			&& lateDeltaEvent.delta_type == "output_delta"
			&& lateDeltaEvent.content == "late-output-marker\n",
		"expected late Codex output_delta to keep its itemId after turn completion",
	);
}

unittest
{
	@JSONPartial
	struct StartedNotification
	{
		ItemStartedParams params;
	}

	@JSONPartial
	struct CompletedNotification
	{
		ItemCompletedParams params;
	}

	@JSONPartial
	struct EmittedResultEvent
	{
		string type;
		string item_id;
		@JSONOptional bool is_error;
		JSONFragment content;
	}

	@JSONPartial
	struct TextContentBlock
	{
		string type;
		@JSONOptional string text;
	}

	enum startedPayload =
		`{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-task-failed","turnId":"turn-task-failed","item":{"id":"call_qQ5hScvoPoBX2kntB3IYtUM9","type":"mcpToolCall","server":"cydo","tool":"Task","arguments":{"tasks":[{"description":"demo","prompt":"demo","task_type":"review"}]}}}}`;

	enum completedPayload =
		`{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-task-failed","item":{"id":"call_qQ5hScvoPoBX2kntB3IYtUM9","status":"failed","type":"mcpToolCall","result":null,"server":"cydo","tool":"Task","error":{"message":"tool call error: tool call failed for cydo/Task\n\nCaused by:\n    Transport closed"}}}}`;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);

	auto started = jsonParse!StartedNotification(startedPayload);
	session.handleItemStarted(started.params, startedPayload);

	auto completed = jsonParse!CompletedNotification(completedPayload);
	session.handleItemCompleted(completed.params, completedPayload);

	auto resultEvent = jsonParse!EmittedResultEvent(emitted[$ - 1]);
	auto blocks = jsonParse!(TextContentBlock[])(resultEvent.content.json);
	auto actualResult = blocks.length > 0 ? blocks[0].text : "<empty>";

	const marker = "Transport closed";
	const hasTransportClosed =
		actualResult.length >= marker.length
		&& actualResult[$ - marker.length .. $] == marker;

	assert(
		resultEvent.type == "item/result"
			&& resultEvent.item_id == "call_qQ5hScvoPoBX2kntB3IYtUM9"
			&& resultEvent.is_error
			&& blocks.length == 1
			&& blocks[0].type == "text"
			&& hasTransportClosed,
		"expected failed mcp tool result to surface error text; actual result=" ~ actualResult,
	);
}

unittest
{
	import std.algorithm : canFind;

	enum before = `{"timestamp":"2026-03-27T07:32:23.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"before"},{"type":"input_text","text":"start"}]}}`;
	enum taskStarted = `{"timestamp":"2026-03-27T07:32:24.000Z","type":"event_msg","payload":{"type":"task_started"}}`;
	enum later = `{"timestamp":"2026-03-27T07:32:25.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"before"},{"type":"input_text","text":"start"}]}}`;

	auto agent = new CodexAgent;
	auto replay = agent.createHistoryReplay();
	auto first = replay.translateHistoryLine(before, 1);
	assert(first.length == 1 && first[0].raw == before);
	assert(first[0].translated.canFind(`"uuid":"line:1"`));
	assert(first[0].translated.canFind(`"is_meta":true`));
	assert(first[0].translated.canFind(`"text":"before"`));
	assert(first[0].translated.canFind(`"text":"start"`));

	replay.translateHistoryLine(taskStarted, 2);
	auto after = replay.translateHistoryLine(later, 3);
	assert(after.length == 1 && after[0].raw == later);
	assert(after[0].translated.canFind(`"uuid":"line:3"`));
	assert(!after[0].translated.canFind(`"is_meta":true`));
	assert(after[0].translated.canFind(`"text":"before"`));
	assert(after[0].translated.canFind(`"text":"start"`));

	replay = agent.createHistoryReplay();
	auto restarted = replay.translateHistoryLine(before, 1);
	assert(restarted.length == 1 && restarted[0].translated.canFind(`"is_meta":true`));
}

unittest
{
	import std.datetime.systime : SysTime;

	enum line = `{"timestamp":"2026-03-30T14:29:14.993Z","type":"response_item",`
		~ `"payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}}`;
	auto evidence = parseRolloutLineEvidence(line, 1);
	bool seenTaskStarted = true;
	auto events = CodexAgent.translateLegacyRolloutLine(line, evidence, seenTaskStarted);
	assert(events.length == 1);
	assert(events[0].ts.stdTime == SysTime.fromISOExtString("2026-03-30T14:29:14.993Z").stdTime);
}

version (unittest) private final class TestCodexEchoOrder
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import std.algorithm.searching : canFind;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	TestCodexConnection connection;
	AppServerProcess server;
	CodexSession session;
	JsonRpcRequest request;
	string[] order;
	string[] rejections;

	this(string method = "turn/start", bool registerOutput = true, string model = "model",
		bool launchWithoutModel = false)
	{
		connection = new TestCodexConnection;
		server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
		session = agent.makeSession(server, 1,
			SessionConfig(model: launchWithoutModel ? null : model),
			RouteOwnerKind.task);
		assert(!session.startupSettled);
		session.onLiveTurn = (string id) {};
		SessionThreadStartResult started;
		started.thread.id = "echo-order";
		started.model = model;
		session.onThreadStarted(Sourced!SessionThreadStartResult(started,
			`{"id":1,"result":` ~ toJson(started) ~ "}"), null, "/work");
		assert(session.startupSettled);
		if (method != "turn/start")
		{
			session.onOutput = (TranslatedEvent) {};
			session.sendMessage([ContentBlock("text", "first prompt")], "first").ignoreResult();
			connection.respond(connection.takeRequest("turn/start"), success("turn"));
			drainNextTicks();
			receiveItem(`{"threadId":"echo-order","turnId":"turn","item":{"id":"first","type":"userMessage","clientId":"first","content":[{"type":"text","text":"first prompt"}]}}`);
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
		session.onExit = (int status) {
			assert(session.startupSettled);
			order ~= "exit";
		};
		session.sendMessage([ContentBlock("text", "prompt")], "nonce")
			.then((AgentSubmissionReceipt receipt) {
				assert(receipt == AgentSubmissionReceipt.appServerAccepted);
				order ~= "accepted";
			}, (Exception error) { rejections ~= error.msg; }).ignoreResult();
		request = connection.takeRequest("turn/start");
	}

	void receiveItem(string raw)
	{
		connection.receiveNotification(`{"method":"item/started","params":` ~ raw ~ "}");
	}

	void start()
	{
		connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"turn","rootTurnId":"turn"}}}`);
	}

	void echo(string id = "native", string clientId = "nonce", string prompt = "prompt")
	{
		receiveItem(`{"threadId":"echo-order","turnId":"turn","item":{"id":` ~ toJson(id) ~ `,"type":"userMessage","clientId":` ~ toJson(clientId)
			~ `,"content":[{"type":"text","text":` ~ toJson(prompt) ~ `}]}}`);
	}

	void tool()
	{
		receiveItem(`{"threadId":"echo-order","turnId":"turn","item":{"id":"answer","type":"mcpToolCall","server":"cydo","tool":"Answer","arguments":{"qid":1,"message":"done"}}}`);
	}

	void complete()
	{
		completeWithStatus("completed");
	}

	void completeWithStatus(string status)
	{
		auto raw = `{"threadId":"echo-order","turn":{"id":"turn","status":`
			~ toJson(status) ~ `}}`;
		connection.receiveNotification(`{"method":"turn/completed","params":` ~ raw ~ "}");
	}

	// The completion notification runs after the response continuation and
	// before the barrier commit tick scheduled by that continuation.
	void respondThenComplete()
	{
		connection.respond(request, success());
		onNextTick(socketManager, &complete);
	}

	static JsonRpcResponse success(string turnId = "turn")
	{
		JsonRpcResponse response;
		response.result = SO.from(TurnStartResult(TurnRef(turnId)));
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
			if (event.translated.canFind(`"type":"turn/stop"`))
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

@("Codex publishes an overlapping carrier before the fresh receipt, start, and echo")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ItemStartedEvent, TurnResultEvent;

	enum carrierStarted = `{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"turn","rootTurnId":"turn"}}}`;
	enum successorStarted = `{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`;
	enum successorEcho = `{"method":"item/started","params":{"threadId":"echo-order","turnId":"fresh","item":{"id":"fresh-echo","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"}]}}}`;
	enum carrierFailed = `{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"turn","status":"failed","error":{"message":"provider 429"}}}}`;
	enum carrierCompleted = `{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"turn","status":"completed"}}}`;
	enum Event { reply, completed, started }
	with (Event)
	foreach (ordering; [[reply, completed, started], [reply, started, completed],
		[completed, reply, started], [completed, started, reply],
		[started, reply, completed], [started, completed, reply]])
	foreach (failed; [false, true])
	{
		auto test = new TestCodexEchoOrder("active-start");
		test.connection.receiveNotification(carrierStarted);
		test.session.onOutput = (TranslatedEvent event) {
			auto head = translatedEventHead(event.translated);
			switch (head.type)
			{
			case "turn/result":
				auto result = translatedEventAs!TurnResultEvent(event.translated);
				assert(result.is_error == failed);
				if (failed)
					assert(result.errors == ["provider 429"]);
				test.order ~= "result";
				break;
			case "turn/working":
				assert(event.raw == successorStarted);
				test.order ~= "start";
				break;
			case "item/started":
				assert(translatedEventAs!ItemStartedEvent(event.translated).correlation_id == "nonce");
				test.order ~= "echo";
				break;
			default:
				break;
			}
		};
		bool carrierDone;
		foreach (event; ordering)
		{
			final switch (event)
			{
			case reply:
				test.connection.respond(test.request, test.success("fresh"));
				break;
			case completed:
				test.connection.receiveNotification(failed ? carrierFailed : carrierCompleted);
				carrierDone = true;
				break;
			case started:
				test.connection.receiveNotification(successorStarted);
				test.connection.receiveNotification(successorEcho);
				break;
			}
			drainNextTicks();
			if (!carrierDone)
				assert(test.order.length == 0 && test.session.observedTurn_.id == "turn");
		}
		assert(test.order == ["result", "accepted", "start", "echo"], toJson(test.order));
		assert(test.session.observedTurn_.id == "fresh" && !test.session.startInFlight_);
		assert(test.session.expectedEchoMessages_.length == 0);
	}
}

@("Codex accepts a same-turn reply before the carrier result in either order")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (completionFirst; [false, true])
	{
		auto test = new TestCodexEchoOrder("active-start");
		test.observeTurn();
		if (completionFirst)
			test.complete();
		test.connection.respond(test.request, test.success());
		drainNextTicks();
		if (!completionFirst)
			test.complete();
		drainNextTicks();
		assert(test.order == ["accepted", "result"], toJson(test.order));
		assert(!test.session.startInFlight_ && test.session.expectedEchoMessages_.length == 0);
	}
}

@("Codex interrupts immediately using the native current turn")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (phase; 0 .. 4)
	{
		auto test = new TestCodexEchoOrder("active-start");
		test.start();
		test.connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"echo-order","status":{"type":"active"}}}`);
		if (phase == 0)
			test.connection.respond(test.request, test.success());
		if (phase >= 2)
			test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`);
		if (phase == 3)
			test.connection.respond(test.request, test.success("fresh"));
		drainNextTicks();
		test.session.interrupt();
		auto interrupt = test.connection.takeRequest("turn/interrupt");
		assert(!jsonParse!TurnInterruptParams(interrupt.params.toJson()).turnId.length);
		assert(!test.connection.sentMessages.length);
	}
}

@("Codex interrupts an admitted turn before its native start notification")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted"] && !test.session.startInFlight_);
	test.session.interrupt();
	auto interrupt = test.connection.takeRequest("turn/interrupt");
	assert(!jsonParse!TurnInterruptParams(interrupt.params.toJson()).turnId.length);
	test.connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"echo-order","status":{"type":"active"}}}`);
	test.start();
	drainNextTicks();
	assert(!test.connection.sentMessages.length);
}

@("Codex drains a native successor and settles its admission before exit")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import cydo.protocol : SessionMetadataEvent;
	import std.json : parseJSON;

	enum echo = `{"method":"item/started","params":{"threadId":"echo-order","turnId":"fresh","item":{"id":"fresh-echo","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"}]}}}`;
	foreach (evidence; 0 .. 5)
	{
		auto test = new TestCodexEchoOrder("active-start");
		bool steer = evidence == 4;
		test.session.currentModel = "rerouted-model";
		string[] sources;
		test.session.onOutput = (TranslatedEvent event) {
			switch (translatedEventHead(event.translated).type)
			{
			case "session/metadata":
				assert(jsonParse!SessionMetadataEvent(event.translated).model == "model");
				sources ~= event.raw;
				test.order ~= "model";
				break;
			case "turn/working": test.order ~= "start"; break;
			case "item/started": test.order ~= "user_message"; break;
			case "turn/result": test.order ~= "result"; break;
			default: break;
			}
		};
		test.start();
		test.order = null;
		if (!steer)
		{
			test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`);
			if (evidence & 2)
				test.connection.receiveNotification(echo);
			if (evidence & 1)
				test.connection.respond(test.request, test.success("fresh"));
			test.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"fresh","status":"completed"}}}`);
			drainNextTicks();
			assert(test.order.length == 0 && test.session.observedTurn_.id == "turn");
		}
		else
			test.connection.respond(test.request, test.success("turn"));

		test.server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		string[] expected;
		if (evidence)
			expected ~= "accepted";
		if (evidence && !steer)
			expected ~= "model";
		if (!steer)
			expected ~= "start";
		if (evidence & 2)
			expected ~= "user_message";
		if (!steer)
			expected ~= "result";
		expected ~= "exit";
		assert(test.rejections.length == (evidence == 0 ? 1 : 0));
		assert(test.order == expected, toJson(test.order));
		assert(sources.length == (evidence && !steer ? 1 : 0));
		if (evidence & 2)
			assert(parseJSON(sources[0]) == parseJSON(echo), sources[0]);
		else if (evidence == 1)
			assert(parseJSON(sources[0])["result"]["turn"]["id"].str == "fresh", sources[0]);
	}
}

@("Codex exit keeps a buffered carrier result even without successor admission")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto test = new TestCodexEchoOrder("active-start");
	test.start();
	test.session.onOutput = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		if (head.type == "turn/result")
			test.order ~= "result";
		if (head.type == "turn/working")
			test.order ~= "successor";
	};
	test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`);
	test.complete();
	drainNextTicks();
	assert(test.order.length == 0);
	test.server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(test.rejections.length == 1 && test.order == ["result", "successor", "exit"], toJson(test.order));
}

@("Codex process death settles the unanswered and the queued submission")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto test = new TestCodexEchoOrder;
	test.submit("next");
	assert(test.order.length == 0 && test.rejections.length == 0);
	test.server.confirmedExit(137);
	drainNextTicksAndDueTimers();
	assert(test.order == ["exit"] && test.rejections.length == 2, toJson(test.order));
}

@("Codex does not acknowledge the next submission with the previous turn's late start")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.start();
	drainNextTicks();
	assert(test.order.length == 0 && test.session.startInFlight_);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted"]);
}

@("Codex accepts a notified fresh turn after its reply, even after the turn completes")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.observeTurn(() { assert(!test.session.modelChangeReady); });
	test.session.onModelChangeReady = () { test.order ~= "eligible"; };
	test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"turn","rootTurnId":"turn"}}}`);
	test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`);
	test.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"fresh","status":"completed"}}}`);
	test.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"turn","status":"completed"}}}`);
	drainNextTicks();
	assert(test.order.length == 0 && !test.session.modelChangeReady);

	test.connection.respond(test.request, test.success("fresh"));
	drainNextTicks();
	assert(test.order == ["result", "accepted", "result", "eligible"], toJson(test.order));
	assert(!test.session.turnInProgress && !test.session.startInFlight_);
	assert(test.session.expectedEchoMessages_.length == 0);
}

@("Codex holds an interrupted turn result until its unechoed steer settles")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (accepted; [true, false])
	{
		auto test = new TestCodexEchoOrder("active-start");
		test.observeTurn(() {
			if (!accepted)
				assert(test.rejections == ["submission rejected"]);
		});
		test.completeWithStatus("interrupted");
		drainNextTicks();
		assert(test.order.length == 0 && test.rejections.length == 0);

		if (accepted)
			test.connection.respond(test.request, test.success());
		else
			test.reject();
		assert(test.order.length == 0);
		drainNextTicks();
		assert(test.order == (accepted ? ["accepted", "result"] : ["result"]),
			toJson(test.order));
	}
}

@("Codex publishes the named Undo turn after either start acknowledgement")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (notificationFirst; [false, true])
	{
		auto test = new TestCodexEchoOrder;
		string[] published;
		test.session.onUndoTurnChanged = () {
			string openTurn;
			if (test.session.openNativeTurn(openTurn))
				published ~= openTurn;
		};
		string turnId;
		assert(!test.session.openNativeTurn(turnId));
		if (notificationFirst)
			test.start();
		else
			test.connection.respond(test.request, test.success());
		drainNextTicks();
		assert(published == ["turn"]);
		assert(test.session.openNativeTurn(turnId) && turnId == "turn");

		if (notificationFirst)
			test.connection.respond(test.request, test.success());
		else
			test.start();
		test.echo();
		test.complete();
		drainNextTicks();
		assert(published == ["turn", null]);
		assert(test.session.openNativeTurn(turnId) && turnId is null);
		test.submit("second");
		test.connection.takeRequest("turn/start");
		assert(!test.session.openNativeTurn(turnId));
		test.submit("queued behind second");
		assert(!test.session.openNativeTurn(turnId));
	}
}

@("Codex Undo waits for a completed turn held behind the user echo")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.observeTurn();
	string turnId;
	bool[] available;
	test.session.onUndoTurnChanged = () {
		string openTurn;
		available ~= test.session.openNativeTurn(openTurn);
	};
	test.echo();
	test.connection.respond(test.request, test.success());
	test.complete();
	assert(!test.session.openNativeTurn(turnId));
	assert(test.order.length == 0);
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "result"]);
	assert(available.length && available[$ - 1]);
	assert(test.session.openNativeTurn(turnId) && turnId is null);
}

// An echo and following tool start in one batch retain their native order
// whether the acceptance response is committed, queued, or still outstanding.
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum ResponseTiming { committed, received, pending }
	foreach (timing; [ResponseTiming.committed, ResponseTiming.received, ResponseTiming.pending])
	{
		auto test = new TestCodexEchoOrder;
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

	foreach (closeBeforeDrain; [false, true])
	{
		foreach (method; ["turn/start", "active-start"])
		{
			auto test = new TestCodexEchoOrder(method);
			test.echo();
			test.reject();
			if (closeBeforeDrain)
				test.session.end(EndMode.cancelTurn);
			drainNextTicks();
			assert(!test.rejections.length && test.order[0] == "accepted");
		}

		auto invalidStart = new TestCodexEchoOrder;
		invalidStart.echo();
		invalidStart.connection.respond(invalidStart.request, invalidStart.success(""));
		if (closeBeforeDrain)
			invalidStart.session.end(EndMode.cancelTurn);
		drainNextTicks();
		assert(!invalidStart.rejections.length && invalidStart.order[0] == "accepted");
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.reject();
	drainNextTicks();
	assert(test.rejections == ["submission rejected"], toJson(test.rejections));
	test.tool();
	assert(test.order == ["Answer"], toJson(test.order));
}

unittest // A turn that starts and completes before its start reply reports acceptance first.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.observeTurn();
	test.start();
	test.complete();
	drainNextTicks();
	assert(test.order == ["accepted", "result"], toJson(test.order));

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "result"], toJson(test.order));
	assert(test.rejections.length == 0, toJson(test.rejections));
}

unittest // A start reply must agree with the earlier turn/started notification.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	size_t diagnostics;
	test.session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
			++diagnostics;
	};
	test.start();
	drainNextTicks();
	assert(test.order == ["accepted"], toJson(test.order));

	test.connection.respond(test.request, test.success("different-turn"));
	drainNextTicks();
	assert(diagnostics == 1);
	assert(test.order == ["accepted"], toJson(test.order));
}

unittest // A correlated steer echo admits the input before its RPC reply.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.observeTurn();
	auto params = jsonParse!TurnStartParams(test.request.params.toJson());
	assert(params.clientUserMessageId == "nonce");
	test.echo(params.clientUserMessageId);
	test.complete();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));
	assert(test.rejections.length == 0, toJson(test.rejections));
}

version (unittest) private void checkCodexCloseOnHeldResult(bool responseFirst)
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto test = new TestCodexEchoOrder;
	test.observeTurn(() { test.session.end(EndMode.finishTurn); });
	int ready;
	test.session.onModelChangeReady = () { ++ready; };
	test.submit("B");
	assert(test.connection.sentMessages.length == 0);
	if (responseFirst)
	{
		test.connection.respond(test.request, test.success());
		onNextTick(socketManager, {
			test.echo();
			test.complete();
		});
	}
	else
	{
		test.echo();
		test.complete();
		test.connection.respond(test.request, test.success());
	}
	drainNextTicks();
	test.server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(!test.connection.sentMessages.canFind!(message =>
		message.canFind(`"method":"turn/start"`)),
		"Codex sent a queued submission before close: " ~ toJson(test.connection.sentMessages));
	assert(test.rejections.length == 1 && test.rejections[0].length > 0,
		toJson(test.rejections));
	assert(test.order == ["accepted", "user_message", "result", "exit"], toJson(test.order));
	assert(ready == 0 && !test.session.modelChangeReady);
}

unittest // Closing on the held result beats the turn/completed drain.
{
	checkCodexCloseOnHeldResult(true);
}

unittest // Closing on the held result beats the turn/start continuation drain.
{
	checkCodexCloseOnHeldResult(false);
}

@("Codex becomes ready at route attachment and can send or steer without agent input")
unittest
{
	import cydo.agent.session : InputStateObserver;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto session = makeCodexSessionForTest(makeTestAppServerProcess(connection), 1,
		SessionConfig.init, "SYSTEM");
	InputState[] changes;
	InputStateObserver readiness;
	readiness.bind(session.inputState, { changes ~= readiness.published; });
	session.onPublishedStateChanged = { readiness.update(session.inputState); };

	assert(session.inputState == InputState.starting);
	readyCodexSessionForTest(session);
	assert(session.inputState == InputState.ready);
	session.sendMessage([ContentBlock("text", "start")]).ignoreResult();
	drainNextTicks();
	auto request = connection.takeRequest!TurnStartParams("turn/start", "start");
	assert(session.inputState == InputState.busy);

	// Learning the turn ID independently does not settle the start request.
	session.observeTurn("turn");
	assert(session.observedTurn_.id == "turn" && session.inputState == InputState.busy);
	connection.respond(request, TestCodexEchoOrder.success());
	drainNextTicks();
	assert(session.inputState == InputState.ready);
	assert(changes == [InputState.ready, InputState.busy, InputState.ready]);
	session.sendMessage([ContentBlock("text", "steer")]).ignoreResult();
	drainNextTicks();
	connection.takeRequest!TurnStartParams("turn/start", "steer");
	assert(session.inputState == InputState.busy);
}

@("Codex stays busy while unaccepted output holds a steer echo")
unittest
{
	import cydo.agent.session : InputStateObserver;
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	assert(test.session.inputState == InputState.busy);
	InputState[] changes;
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { changes ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };
	test.echo();
	assert(test.session.inputState == InputState.busy);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.session.inputState == InputState.ready);
	assert(changes == [InputState.ready]);
}

@("Codex readiness catches up when an afterHeld action drains nested output")
unittest
{
	import cydo.agent.session : InputStateObserver;
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.session.inputState == InputState.ready);
	InputState[] changes;
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { changes ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };
	test.session.output_.afterHeld(() {
		test.session.output_.afterHeld(() {});
		test.session.observeTurn("turn");
		assert(changes == [InputState.busy]);
	});
	assert(changes == [InputState.busy, InputState.ready]);
}

unittest // An idle send with no held output reaches the wire synchronously.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder; // The fixture takes A's request inline.
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	test.complete();
	test.submit("C");
	auto third = test.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(third.params.toJson()).clientUserMessageId == "C");
}

unittest // An unheld completion leaves queued work ready for the start reply.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.submit("B");
	test.complete();
	assert(test.connection.sentMessages.length == 0); // A's start is still pending.
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	auto next = test.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(next.params.toJson()).clientUserMessageId == "B");
}

unittest // Submissions after a held result follow the already queued submission.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.observeTurn(() {
		assert(test.session.inputState == InputState.busy, "A queued submission still needs to drain");
		assert(test.connection.sentMessages.length == 0, toJson(test.connection.sentMessages));
	});
	test.submit("B");
	test.echo();
	test.complete();
	test.submit("C");
	assert(test.connection.sentMessages.length == 0, toJson(test.connection.sentMessages));
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));
	auto second = test.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(second.params.toJson()).clientUserMessageId == "B");
	test.connection.respond(second, test.success("turn-b"));
	drainNextTicks();
	auto third = test.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(third.params.toJson()).clientUserMessageId == "C");
}

unittest // Abandonment follows held tool start and precedes turn stop.
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.observeTurn();
	test.session.onToolCallsAbandoned = () { test.order ~= "abandoned"; };
	test.echo();
	test.tool();
	test.complete();
	assert(test.order.length == 0, toJson(test.order));
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message", "tool_start", "abandoned",
		"turn_stop", "result"], toJson(test.order));
}

unittest // Revert availability follows the held result and is inline without a hold.
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (held; [false, true])
	{
		auto test = new TestCodexEchoOrder;
		bool publishedIdle;
		test.session.onPublishedStateChanged = { publishedIdle = test.session.threadIdle; };
		test.observeTurn(() { assert(publishedIdle && test.session.threadIdle); });
		test.session.onThreadIdleChanged = () {
			assert(test.session.threadIdle);
			test.order ~= "revert available";
		};
		if (held)
		{
			test.echo();
			test.complete();
			test.connection.respond(test.request, test.success());
			drainNextTicks();
		}
		else
		{
			test.connection.respond(test.request, test.success());
			drainNextTicks();
			test.echo();
			test.complete();
		}
		assert(test.order == ["accepted", "user_message", "result", "revert available"],
			toJson(test.order));
	}
}

unittest // A replay cannot consume an identical second steer.
{
	import cydo.protocol : ItemStartedEvent;
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	size_t duplicateDiagnostics;
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind("Codex repeated a native user echo"))
			++duplicateDiagnostics;
		if (event.translated.canFind(`"item_type":"user_message"`))
		{
			auto user = jsonParse!ItemStartedEvent(event.translated);
			test.order ~= user.item_id ~ ":" ~ user.correlation_id;
		}
	};
	auto second = new TestSubmissionOutcome(test.session.sendMessage(
		[ContentBlock("text", "prompt")], "identical-second"));
	assert(test.connection.sentMessages.length == 0);
	test.echo();
	test.echo();
	drainNextTicks();
	assert(duplicateDiagnostics == 1);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "native:nonce"], toJson(test.order));
	auto secondRequest = test.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(secondRequest.params.toJson()).clientUserMessageId == "identical-second");
	test.echo("native-second", "identical-second");
	test.connection.respond(secondRequest, test.success());
	drainNextTicks();
	assert(second.acceptedCount == 1 && second.rejectedCount == 0);
	assert(test.order == ["accepted", "native:nonce", "native-second:identical-second"],
		toJson(test.order));
}

unittest // A sink installed before release receives the entire held batch.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder("turn/start", false);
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

unittest // The diagnostic callback can re-enter after the echo match.
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder("turn/start", false);
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind("unknown Codex user input type"))
		{
			test.order ~= "diagnostic";
			test.tool();
			test.session.end(EndMode.cancelTurn);
		}
		if (event.translated.canFind(`"item_type":"user_message"`))
			test.order ~= "echo";
		if (event.translated.canFind(`"name":"Answer"`))
			test.order ~= "Answer";
	};

	test.receiveItem(`{"threadId":"echo-order","turnId":"turn","item":{"id":"native","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"},{"type":"unknown"}]}}`);
	assert(test.order.length == 0, toJson(test.order));
	drainNextTicks();
	assert(test.session.alive && test.order == ["accepted", "diagnostic", "echo", "Answer"]);
	test.connection.respond(test.request, test.success());
	test.complete();
	drainNextTicks();
	test.server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(test.rejections.length == 0);
	assert(test.order == ["accepted", "diagnostic", "echo", "Answer", "exit"],
		toJson(test.order));
}

unittest // Native echo settlement does not require an output sink.
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto lostTransport = new TestCodexEchoOrder("turn/start", false);
	lostTransport.echo();
	lostTransport.connection.disconnect("submission EOF", DisconnectType.graceful);
	drainNextTicks();
	assert(lostTransport.order == ["accepted"], toJson(lostTransport.order));
	assert(lostTransport.rejections.length == 0);
	lostTransport.server.confirmedExit(42);
	drainNextTicksAndDueTimers();
	assert(lostTransport.order == ["accepted", "exit"], toJson(lostTransport.order));

	auto rejected = new TestCodexEchoOrder("turn/start", false);
	rejected.echo();
	rejected.reject();
	drainNextTicks();
	assert(rejected.order == ["accepted"] && !rejected.rejections.length);
}

@("Codex Undo accepts an echo held before its start reply and replays the reverted thread")
unittest
{
	import std.algorithm : any;
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.echo();
	assert(test.order.length == 0 && test.rejections.length == 0);

	test.session.invalidatePendingSubmittedMessages();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.complete();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	JsonRpcResponse result(string json)
	{
		return JsonRpcResponse(result: jsonParse!SO(json));
	}
	bool reverted;
	test.session.revertThread("turn").then(() { reverted = true; }).ignoreResult();
	auto revert = test.connection.takeRequest("thread/revert");
	assert(jsonParse!ThreadRevertParams(toJson(revert.params)) == ThreadRevertParams("echo-order", "turn"));
	test.connection.respond(revert, result(`{"thread":{"id":"echo-order"}}`));
	drainNextTicks();
	assert(reverted);

	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	bool replayed;
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	Promise!DriverHistoryLaunch noLaunch()
	{
		assert(false, "history should reuse the thread's app-server");
	}
	agent.loadHistory("echo-order", profile, () => test.session, delegate const(bool[string])() => null, &noLaunch)
		.then((DriverHistory history) {
			assert(history.events.length > 0);
			assert(!history.events.any!((event) {
				auto head = translatedEventHead(event.translated);
				return head.type == "item/started" && head.item_type == "user_message";
			}));
			replayed = true;
		}).ignoreResult();
	test.connection.respond(test.connection.takeRequest("thread/read"),
		result(`{"thread":{"id":"echo-order","historyMode":"paginated","cwd":"/work","cliVersion":"0.171.0","modelProvider":"openai","preview":""}}`));
	drainNextTicks();
	enum emptyPage = `{"data":[],"nextCursor":null}`;
	test.connection.respond(test.connection.takeRequest("thread/turns/list"), result(emptyPage));
	drainNextTicks();
	test.connection.respond(test.connection.takeRequest("thread/items/list"), result(emptyPage));
	drainNextTicks();
	test.connection.respond(test.connection.takeRequest("thread/list"), result(emptyPage));
	drainNextTicks();
	assert(replayed);
}

@("Codex suppresses the echo of a cancelled submission admitted by the agent")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.observeTurn();
	test.session.invalidatePendingSubmittedMessages();
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	test.echo();
	assert(test.order.length == 0 && test.session.expectedEchoMessages_.length == 0);
	assert(test.rejections == ["Codex message submission was invalidated"]);

	test.submit("successor");
	test.connection.respond(test.connection.takeRequest("turn/start"), test.success());
	drainNextTicks();
	test.echo("successor", "successor", "successor");
	assert(test.order == ["accepted successor", "user_message"]);
}

@("Codex turn/started releases output for a cancelled submission without accepting it")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.session.onOutput = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		if (head.type == "item/started" || head.type == "turn/stop"
			|| head.type == "turn/working" || head.type == "turn/result")
			test.order ~= head.type;
	};
	test.session.invalidatePendingSubmittedMessages();
	test.start();
	drainNextTicks();
	assert(test.order == ["turn/working"], toJson(test.order));
	test.echo();
	test.complete();
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["turn/working", "turn/result"], toJson(test.order));
	assert(test.rejections == ["Codex message submission was invalidated"]);
	assert(test.session.expectedEchoMessages_.length == 0);
}

@("Codex RPC errors release cancelled expectations")
unittest
{
	import cydo.protocol : ItemStartedEvent;
	import cydo.foundation.testing : drainNextTicks;

	foreach (method; ["turn/start", "active-start"])
	foreach (prompt; ["prompt", "successor"])
	{
		auto test = new TestCodexEchoOrder(method);
		test.session.invalidatePendingSubmittedMessages();
		drainNextTicks();
		assert(test.rejections == ["Codex message submission was invalidated"]);
		test.reject();
		drainNextTicks();
		assert(test.session.inFlightMessages_.length == 0);
		assert(test.order.length == 0 && test.session.expectedEchoMessages_.length == 0);

		string[] echoes;
		test.session.onOutput = (TranslatedEvent event) {
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				echoes ~= translatedEventAs!ItemStartedEvent(event.translated).correlation_id;
		};
		test.submit(prompt, "successor");
		auto request = test.connection.takeRequest("turn/start");
		test.connection.respond(request, test.success());
		drainNextTicks();
		test.echo("successor", "successor", prompt);
		assert(echoes == ["successor"] && test.order == ["accepted " ~ prompt]);
		assert(test.rejections == ["Codex message submission was invalidated"]);
	}
}

// Test confirmed exit with a pending RPC independently of connection loss.
// EOF keeps written submissions and any held output pending until confirmed exit.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (transport; [true, false])
	foreach (method; ["turn/start", "active-start"])
	foreach (echoed; [false, true])
	{
		auto test = new TestCodexEchoOrder(method);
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
			assert(test.order == (echoed ? accepted : null), toJson(test.order));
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
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import std.algorithm.searching : canFind;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.protocol : ItemStartedEvent;

	@JSONPartial
	struct StartedNotification
	{
		ItemStartedParams params;
	}

	import cydo.foundation.testing : drainNextTicks;

	JsonRpcResponse turnStartResponse(string turnId)
	{
		JsonRpcResponse response;
		response.result = SO.from(TurnStartResult(TurnRef(turnId)));
		return response;
	}

	JsonRpcResponse rejectedResponse(string message)
	{
		JsonRpcResponse response;
		response.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest,
			message);
		return response;
	}

	void assertAcceptedOnce(TestSubmissionOutcome outcome)
	{
		assert(outcome.acceptedCount == 1 && outcome.rejectedCount == 0);
	}

	void assertRejectedOnce(TestSubmissionOutcome outcome)
	{
		assert(outcome.acceptedCount == 0 && outcome.rejectedCount == 1);
		assert(outcome.rejectionMessage.length > 0);
	}

	void exerciseThreadSetupFailure(string resumeSessionId,
		string expectedMethod)
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		auto launch = testLaunch(executable: "unused-test-codex",
			spec: ProcessSpec(cwd: "/test/workdir")).launch;
		SessionConfig config;
		config.workspace = expectedMethod;
		config.model = "test-model";
		agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;

		auto session = cast(CodexSession) agent.createSession(
			31, resumeSessionId, launch, config);
		assert(session !is null);
		string[] startupFailures;
		int[] exitStatuses;
		EndingCause[] endings;
		session.onEnding = (EndingCause cause, string reason) { endings ~= cause; };
		session.onExit = (int status) {
			startupFailures ~= session.startupFailure;
			assert(endings == [EndingCause.startupFailed]);
			exitStatuses ~= status;
		};
		auto setupRequest = connection.takeRequest(expectedMethod);
		if (resumeSessionId.length > 0)
		{
			auto params = jsonParse!ThreadResumeParams(toJson(setupRequest.params));
			assert(params.threadId == resumeSessionId
				&& params.model == "test-model"
				&& params.cwd == "/test/workdir");
		}
		else
		{
			auto params = jsonParse!ThreadStartParams(toJson(setupRequest.params));
			assert(params.model == "test-model"
				&& params.cwd == "/test/workdir");
		}

		auto first = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "queued setup first")], "setup-first"));
		auto second = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "queued setup second")], "setup-second"));
		assert(connection.sentMessages.length == 0);
		assert(session.pendingMessages_.length == 2
			&& session.inFlightMessages_.length == 0);

		enum timeoutMessage = "error creating thread: Fatal error: Failed to initialize session: "
			~ "required MCP servers failed to initialize: cydo: timed out handshaking "
			~ "with MCP server after 29.9999994s: deadline has elapsed";
		JsonRpcResponse response;
		response.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError,
			timeoutMessage);
		connection.respond(setupRequest, response);
		drainNextTicks();
		assertRejectedOnce(first);
		assertRejectedOnce(second);
		assert(first.rejectionMessage == timeoutMessage
			&& second.rejectionMessage == timeoutMessage);
		assert(!session.alive_);
		assert(session.pendingMessages_.length == 0
			&& session.inFlightMessages_.length == 0);

		session.onThreadStartFailed(new Exception("duplicate setup failure"));
		drainNextTicks();
		assertRejectedOnce(first);
		assertRejectedOnce(second);
		assert(startupFailures == [timeoutMessage]);
		assert(exitStatuses == [1]);
		assert(connection.sentMessages.length == 0);
	}

	exerciseThreadSetupFailure(null, "thread/start");
	exerciseThreadSetupFailure("resume-thread", "thread/resume");

	// 23. SessionConfig.effort flows into the thread/start config override.
	{
		import std.algorithm : canFind;

		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		auto launch = testLaunch(executable: "unused-test-codex",
			spec: ProcessSpec(cwd: "/test/workdir")).launch;
		SessionConfig config;
		config.workspace = "effort-test";
		config.model = "test-model";
		config.effort = "high";
		agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;

		auto session = cast(CodexSession) agent.createSession(32, null, launch, config);
		assert(session !is null);
		auto setupRequest = connection.takeRequest("thread/start");
		auto params = jsonParse!ThreadStartParams(toJson(setupRequest.params));
		assert(params.model == "test-model");
		assert(params.config.json.canFind(`"model_reasoning_effort":"high"`));
	}

	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		auto first = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "first")], "first-nonce", true));
		assert(session.pendingMessages_.length == 1);
		assert(connection.sentMessages.length == 0);

		SessionThreadStartResult ready;
		ready.thread.id = "thread";
		ready.model = "test-model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(ready, `{"thread":{"id":"thread"}}`), null, "/test/workdir");
		auto firstRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "first");
		auto firstParams = jsonParse!TurnStartParams(toJson(firstRequest.params));
		assert(firstParams.threadId == "thread");
		connection.respond(firstRequest, turnStartResponse("turn-first"));
		drainNextTicks();
		assertAcceptedOnce(first);
		assert(session.turnInProgress && !session.startInFlight_
			&& session.observedTurn_.id == "turn-first");

		auto steerAccepted = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "accepted steer")], "steer-nonce"));
		auto steerRejected = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "rejected input")], "rejected-nonce"));
		auto acceptedSteerRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "accepted steer");
		assert(connection.sentMessages.length == 0);
		connection.respond(acceptedSteerRequest, turnStartResponse("turn-first"));
		drainNextTicks();
		assertAcceptedOnce(steerAccepted);

		auto rejectedSteerRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "rejected input");
		connection.respond(rejectedSteerRequest, rejectedResponse("input rejected"));
		drainNextTicks();
		assertRejectedOnce(steerRejected);
		assert(steerRejected.rejectionMessage == "input rejected");
		assert(session.turnInProgress && session.observedTurn_.id == "turn-first");
		assert(session.expectedEchoMessages_.length == 2);

		TranslatedEvent[] emitted;
		session.onOutput = (TranslatedEvent event) { emitted ~= event; };
		enum firstEcho = `{"params":{"threadId":"thread","turnId":"turn-first","item":{"id":"user-first","type":"userMessage","content":[{"type":"text","text":"first"}]}}}`;
		auto notification = jsonParse!StartedNotification(firstEcho);
		session.handleItemStarted(notification.params, firstEcho);
		drainNextTicks();
		auto emittedUser = jsonParse!ItemStartedEvent(emitted[0].translated);
		assert(emittedUser.correlation_id == "first-nonce"
			&& emitted[0].isContextBootstrap);

		enum steerEcho = `{"params":{"threadId":"thread","turnId":"turn-first","item":{"id":"user-steer","type":"userMessage","clientId":"steer-nonce","content":[{"type":"text","text":"accepted steer"}]}}}`;
		notification = jsonParse!StartedNotification(steerEcho);
		session.handleItemStarted(notification.params, steerEcho);
		drainNextTicks();
		emittedUser = jsonParse!ItemStartedEvent(emitted[1].translated);
		assert(emittedUser.correlation_id == "steer-nonce"
			&& !emitted[1].isContextBootstrap);
		assert(session.expectedEchoMessages_.length == 0);
	}

	// A successful request response and item/started notification can arrive
	// back-to-back. The App acceptance continuation must run before either echo.
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		SessionThreadStartResult ready;
		ready.thread.id = "echo-order";
		ready.model = "test-model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(ready, ""), null, "/work");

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
		auto firstRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "first prompt");
		connection.respond(firstRequest, turnStartResponse("first-turn"));
		enum firstEcho = `{"params":{"threadId":"echo-order","turnId":"first-turn","item":{"id":"first-native","type":"userMessage","clientId":"first-nonce","content":[{"type":"text","text":"first prompt"}]}}}`;
		connection.receiveNotification(`{"method":"item/started",` ~ firstEcho[1 .. $]);
		assert(!firstAccepted && correlations.length == 0);
		drainNextTicks();
		assert(firstAccepted && correlations == ["first-nonce"]);

		connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"first-turn","status":"completed"}}}`);
		session.sendMessage([ContentBlock("text", "second prompt")],
			"second-nonce").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			secondAccepted = true;
		}).ignoreResult();
		auto secondRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "second prompt");
		connection.respond(secondRequest, turnStartResponse("second-turn"));
		enum secondEcho = `{"params":{"threadId":"echo-order","turnId":"second-turn","item":{"id":"second-native","type":"userMessage","clientId":"second-nonce","content":[{"type":"text","text":"second prompt"}]}}}`;
		connection.receiveNotification(`{"method":"item/started",` ~ secondEcho[1 .. $]);
		assert(!secondAccepted && correlations == ["first-nonce"]);
		drainNextTicks();
		assert(secondAccepted && correlations == ["first-nonce", "second-nonce"]);
	}

	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		session.threadId = "thread";

		auto rejected = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "rejected start")], "rejected"));
		auto rejectedRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "rejected start");
		connection.respond(rejectedRequest,
			rejectedResponse("no successor failure"));
		drainNextTicks();
		assertRejectedOnce(rejected);
		assert(rejected.rejectionMessage == "no successor failure");
		assert(!session.turnInProgress && !session.startInFlight_
			&& session.observedTurn_.id.length == 0
			&& session.pendingMessages_.length == 0
			&& session.inFlightMessages_.length == 0);

		auto later = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "later valid start")], "later"));
		auto laterRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "later valid start");
		assert(rejectedRequest.id.toJson() != laterRequest.id.toJson());
		connection.respond(laterRequest, turnStartResponse("turn-later"));
		drainNextTicks();
		assertAcceptedOnce(later);
		assert(session.turnInProgress && !session.startInFlight_
			&& session.observedTurn_.id == "turn-later");
	}

	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		session.threadId = "thread";

		auto first = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "rejected start")], "first"));
		auto firstRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "rejected start");
		auto second = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "accepted successor")], "second"));
		assert(connection.sentMessages.length == 0);
		assert(session.pendingMessages_.length == 1);

		connection.respond(firstRequest,
			rejectedResponse("queued successor failure"));
		drainNextTicks();
		assertRejectedOnce(first);
		assert(first.rejectionMessage == "queued successor failure");
		assert(second.acceptedCount == 0 && second.rejectedCount == 0);
		assert(session.turnInProgress && session.startInFlight_
			&& session.observedTurn_.id.length == 0);
		auto secondRequest = connection.takeRequest!TurnStartParams(
			"turn/start", "accepted successor");
		assert(firstRequest.id.toJson() != secondRequest.id.toJson());

		connection.respond(secondRequest, turnStartResponse("turn-successor"));
		drainNextTicks();
		assertAcceptedOnce(second);
		assert(session.turnInProgress && !session.startInFlight_
			&& session.observedTurn_.id == "turn-successor"
			&& session.pendingMessages_.length == 0
			&& session.inFlightMessages_.length == 0);
	}

	void exerciseLifecycleLoss(string label,
		void delegate(CodexSession) loseLifecycle, bool remainsAlive)
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		session.threadId = "thread-" ~ label;

		auto inFlight = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", label ~ " in flight")], label ~ "-flight"));
		auto captured = connection.takeRequest!TurnStartParams(
			"turn/start", label ~ " in flight");
		auto queued = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", label ~ " queued")], label ~ "-queued"));
		assert(connection.sentMessages.length == 0);
		assert(session.inFlightMessages_.length == 1
			&& session.pendingMessages_.length == 1);

		loseLifecycle(session);
		loseLifecycle(session);
		drainNextTicks();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.alive_ == remainsAlive);
		assert(session.startInFlight_ == remainsAlive
			&& session.inFlightMessages_.length == (remainsAlive ? 1 : 0)
			&& session.pendingMessages_.length == 0);

		connection.respond(captured, turnStartResponse("late-" ~ label));
		drainNextTicks();
		assertRejectedOnce(inFlight);
		assertRejectedOnce(queued);
		assert(session.observedTurn_.id == (remainsAlive ? "late-" ~ label : ""));
		assert(session.expectedEchoMessages_.length == (remainsAlive ? 1 : 0));
		// Nothing is sent for the lost submissions; a session that closed
		// only let go of its thread.
		foreach (message; connection.sentMessages)
			assert(jsonParse!JsonRpcRequest(message).method == "thread/unsubscribe");
	}

	exerciseLifecycleLoss("thread-setup-owner",
		(CodexSession session) {
			session.onThreadStartFailed(new Exception("thread setup failed"));
		}, false);
	exerciseLifecycleLoss("invalidation",
		(CodexSession session) {
			session.invalidatePendingSubmittedMessages();
		}, true);
	int[] exitStatuses;
	int abandonments;
	exerciseLifecycleLoss("close-stdin",
		(CodexSession session) {
			if (exitStatuses.length == 0)
			{
				session.onExit = (int status) { exitStatuses ~= status; };
				session.onToolCallsAbandoned = () { abandonments++; };
			}
			session.end(EndMode.finishTurn);
		}, false);
	assert(exitStatuses == [0]);
	assert(abandonments == 0);
	exerciseLifecycleLoss("server-exit",
		(CodexSession session) {
			session.onServerExit(17);
		}, false);
}

unittest
{
	@JSONPartial
	struct StartedNotification
	{
		ItemStartedParams params;
	}

	@JSONPartial
	struct CompletedNotification
	{
		ItemCompletedParams params;
	}

	@JSONPartial
	struct EmittedResultEvent
	{
		string type;
		string item_id;
		@JSONOptional JSONFragment tool_result;
		JSONFragment content;
	}

	@JSONPartial
	struct TextContentBlock
	{
		string type;
		@JSONOptional string text;
	}

	@JSONPartial
	struct StructuredTaskResult
	{
		string status;
		int tid;
		string summary;
	}

	enum startedPayload =
		`{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-task-structured","turnId":"turn-task-structured","item":{"id":"call_structuredTask","type":"mcpToolCall","server":"cydo","tool":"Task","arguments":{"tasks":[{"description":"demo","prompt":"demo","task_type":"review"}]}}}}`;

	enum completedPayload =
		`{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-task-structured","item":{"id":"call_structuredTask","status":"completed","type":"mcpToolCall","server":"cydo","tool":"Task","result":{"content":[{"type":"text","text":"{\"status\":\"success\",\"tid\":2,\"summary\":\"structured-success\"}"}],"structuredContent":{"status":"success","tid":2,"summary":"structured-success"}}}}}`;

	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	string[] emitted;
	void sink(TranslatedEvent ev) { emitted ~= ev.translated; }
	session.onOutput(&sink);

	auto started = jsonParse!StartedNotification(startedPayload);
	session.handleItemStarted(started.params, startedPayload);

	auto completed = jsonParse!CompletedNotification(completedPayload);
	session.handleItemCompleted(completed.params, completedPayload);

	auto resultEvent = jsonParse!EmittedResultEvent(emitted[$ - 1]);
	auto blocks = jsonParse!(TextContentBlock[])(resultEvent.content.json);
	auto structured = jsonParse!StructuredTaskResult(resultEvent.tool_result.json);

	assert(
		resultEvent.type == "item/result"
			&& resultEvent.item_id == "call_structuredTask"
			&& blocks.length == 1
			&& blocks[0].type == "text"
			&& blocks[0].text == `{"status":"success","tid":2,"summary":"structured-success"}`
			&& structured.status == "success"
			&& structured.tid == 2
			&& structured.summary == "structured-success",
		"expected structuredContent to populate tool_result while preserving text content",
	);
}

/// The text each content item ends up displayed with, by item id, as the
/// frontend builds it (reduceItemStarted, reduceItemDelta and
/// reduceItemCompleted in web/src/sessionReducer.ts): the text the item
/// started with, then its text and thinking deltas, replaced by the text of
/// its item/completed if that has one.
version (unittest) private string[string] finalItemTexts(TranslatedEvent[] events)
{
	@JSONPartial static struct Probe
	{
		string type;
		@JSONOptional string item_id;
		@JSONOptional string item_type;
		@JSONOptional string text;
	}

	string[string] texts;
	foreach (ref event; events)
	{
		import cydo.protocol : ItemDeltaEvent;

		auto probe = jsonParse!Probe(event.translated);
		if (probe.type == "item/started" && probe.item_type != "user_message")
			texts[probe.item_id] = probe.text;
		else if (probe.type == "item/delta")
		{
			auto delta = jsonParse!ItemDeltaEvent(event.translated);
			if (delta.delta_type == "text_delta" || delta.delta_type == "thinking_delta")
				texts[delta.item_id] ~= delta.content;
		}
		else if (probe.type == "item/completed" && probe.text !is null)
			texts[probe.item_id] = probe.text;
	}
	return texts;
}

// Reasoning reads the same live and replayed, however its text arrives.
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.agent.drivers.codex.thread_items_fixtures : reasoningItemEntry,
		reasoningLiveNotifications;

	@JSONPartial struct Notification { string method; JSONFragment params; }

	// `deltas`: the summary deltas to deliver between the item's start and end.
	string liveText(string[] deltas)
	{
		auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
		TranslatedEvent[] live;
		session.onOutput((TranslatedEvent event) { live ~= event; });
		foreach (line; reasoningLiveNotifications.jsonlRows)
		{
			auto notification = jsonParse!Notification(line);
			if (notification.method == "item/started")
			{
				session.handleItemStarted(
					jsonParse!ItemStartedParams(notification.params.json), line);
				foreach (delta; deltas)
					session.handleDelta(DeltaParams("thread", "rs_stitch_fixture", "turn", delta),
						"thinking_delta", "delta");
			}
			else
			{
				assert(notification.method == "item/completed");
				session.handleItemCompleted(
					jsonParse!ItemCompletedParams(notification.params.json), line);
			}
		}
		return finalItemTexts(live)["rs_stitch_fixture"];
	}

	auto entry = jsonParse!ThreadItemEntry(reasoningItemEntry);
	TranslatedEvent[] replay;
	replay ~= TranslatedEvent(toJson(itemStartedEvent(entry.item)), null);
	foreach (event; itemCompletedEvents(entry.item))
		replay ~= TranslatedEvent(event, null);
	auto replayText = finalItemTexts(replay)["rs_stitch_fixture"];
	assert(replayText == "reason before shell");

	// As captured: Codex had the whole summary when the item started and
	// sent no deltas.
	assert(liveText(null) == replayText);
	// Not captured: the same summary also streamed as deltas. It is shown once.
	assert(liveText(["reason before", " shell"]) == replayText);
}

// A thread's history read from Codex translates to the events the session
// that ran the thread emitted for it.
unittest
{
	import std.json : JSONValue, parseJSON;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.agent.drivers.codex.thread_items_fixtures : nineTurnItemsPage,
		nineTurnLiveNotifications, nineTurnTurnsPage;
	import cydo.protocol : ItemStartedEvent;

	import cydo.foundation.testing : drainNextTicks;

	// What the two sides legitimately do not share is taken out of both:
	// - session/init: a session reports its own when it starts the thread;
	// - session/status, session/context_usage and turn/working: transient live state;
	// - how an item's text arrives: a session's item starts empty and
	//   grows by deltas, a history item is complete. Each item is given the
	//   text it ends up with (see `finalItemTexts`);
	// - every turn/stop but a turn's last: a session stops after each model
	//   response, which the history does not record. Token usage likewise.
	// A session reports the end of a turn with its turn/result, and the
	// pipeline puts that boundary on the turn's last turn/stop; so is it here.
	JSONValue[] comparable(TranslatedEvent[] events, bool isLive = false)
	{
		auto texts = finalItemTexts(events);
		JSONValue[] result;
		size_t turnStart;
		foreach (ref event; events)
		{
			auto json = parseJSON(event.translated);
			auto type = json["type"].str;
			if (type == "session/context_usage")
			{
				assert(isLive, "Replayed history contained context usage");
				continue;
			}
			if (type == "session/init" || type == "session/status" || type == "turn/working" || type == "item/delta")
				continue;
			if (type == "item/started" && json["item_type"].str != "user_message")
				json["text"] = texts[json["item_id"].str];
			if (type == "item/completed")
				json.object.remove("text");
			if (type == "turn/stop")
				json.object.remove("usage");
			if (type == "turn/result")
			{
				// Keep the turn's last turn/stop only.
				JSONValue[] turn;
				ptrdiff_t lastStop = -1;
				foreach (i, ref turnEvent; result[turnStart .. $])
					if (turnEvent["type"].str == "turn/stop")
						lastStop = i;
				if (lastStop >= 0 && event.turnBoundary.anchor.length > 0)
					result[turnStart + lastStop]["history_boundary"] =
						parseJSON(toJson(event.turnBoundary));
				foreach (i, ref turnEvent; result[turnStart .. $])
					if (turnEvent["type"].str != "turn/stop" || i == lastStop)
						turn ~= turnEvent;
				result = result[0 .. turnStart] ~ turn;
				turnStart = result.length + 1;
			}
			result ~= json;
		}
		return result;
	}

	@JSONPartial struct Notification { string method; JSONFragment params; }

	auto thread = fixtureThread();
	auto session = makeCodexSessionForTest(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	session.currentModel = thread.value.model;
	TranslatedEvent[] live;
	session.onOutput((TranslatedEvent event) { live ~= event; });
	auto turns = ascendingTurns(nineTurnTurnsPage);
	auto items = pageItems(nineTurnItemsPage);
	assert(items[0].value.turnId == turns[0].value.id && items[0].value.item.type == "userMessage");
	auto bootstrap = items[0];
	bootstrap.value.item.clientId = null;
	bootstrap.value.item.id = "bootstrap";
	enum bootstrapText = "[SYSTEM: Session start: test]\n\nfirst prompt\n\n[/SYSTEM]";
	bootstrap.value.item.content = jsonParse!SO(toJson([ContentBlock("text", bootstrapText)]));
	foreach (line; nineTurnLiveNotifications.jsonlRows)
	{
		auto notification = jsonParse!Notification(line);
		auto params = notification.params.json;
		switch (notification.method)
		{
			case "turn/started":
				// As accepting the turn's turn/start does.
				session.turnInProgress = true;
				session.handleTurnStarted(TurnRef(jsonParse!TurnStartedParams(params).turn.id), line);
				break;
			case "item/started":
				auto started = jsonParse!ItemStartedParams(params);
				if (started.item.type == "userMessage")
				{
					// The submission this message echoes, already accepted.
					if (started.item.id == items[0].value.item.id)
					{
						// The first captured prompt is now a steer into this bootstrap turn.
						auto bootstrapStarted = started;
						bootstrapStarted.item = bootstrap.value.item;
						auto context = new CodexSession.PendingMessage(bootstrapText, null, true);
						context.promise.ignoreResult();
						session.fulfillSubmission(context);
						drainNextTicks();
						session.expectedEchoMessages_ ~= context;
						session.handleItemStarted(bootstrapStarted, toJson(bootstrapStarted));
						drainNextTicks();
						auto bootstrapEvent = jsonParse!ItemStartedEvent(live[$ - 1].translated);
						assert(!bootstrapEvent.is_meta
							&& bootstrapEvent.history_boundary == HistoryBoundary.init);
					}
					auto text = userMessageText(started.item);
					auto submission = new CodexSession.PendingMessage(text, null, false);
					submission.promise.ignoreResult();
					session.fulfillSubmission(submission);
					drainNextTicks();
					session.expectedEchoMessages_ ~= submission;
					started.item.clientId = submission.wireId;
				}
				session.handleItemStarted(started, line);
				drainNextTicks();
				break;
			case "item/agentMessage/delta":
				session.handleDelta(jsonParse!DeltaParams(params), "text_delta", line);
				break;
			case "item/completed":
				session.handleItemCompleted(jsonParse!ItemCompletedParams(params), line);
				break;
			case "thread/tokenUsage/updated":
				session.handleTokenUsageUpdated(jsonParse!TokenUsageUpdatedParams(params), line);
				break;
			case "turn/completed":
				session.handleTurnCompleted(jsonParse!TurnCompletedParams(params), line);
				break;
			default:
				assert(false, notification.method);
		}
	}

	auto replay = translateThreadHistory(thread, turns, [bootstrap] ~ items, "SYSTEM");

	auto liveEvents = comparable(live, true);
	auto replayEvents = comparable(replay);
	// Ten user messages, a compaction, twelve content items (five with
	// tool results), six turn stops, and nine turn results.
	assert(replayEvents.length == 10 + 1 + 12 * 2 + 5 + 6 + 9);
	foreach (i; 0 .. replayEvents.length)
		assert(i < liveEvents.length && liveEvents[i] == replayEvents[i],
			"event " ~ to!string(i) ~ ":\nlive   "
			~ (i < liveEvents.length ? liveEvents[i].toString() : "(none)")
			~ "\nreplay " ~ replayEvents[i].toString());
	assert(liveEvents.length == replayEvents.length);
}

// Requests that need the thread to itself: thread/inject_items and
// thread/revert. Messages wait for them.
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	CodexSession attached(TestCodexConnection connection)
	{
		auto server = makeTestAppServerProcess(connection);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		session.onLiveTurn = (string id) {};
		session.onOutput = (TranslatedEvent event) {};
		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, `{"thread":{"id":"thread"}}`), "thread", "/work");
		return session;
	}
	JsonRpcResponse result(string json)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(json);
		return response;
	}
	string[] outcomes;
	void observe(Promise!void promise)
	{
		promise.then(() { outcomes ~= "done"; }, (Exception e) { outcomes ~= e.msg; })
			.ignoreResult();
	}

	// A correction accepted before the thread is attached is the first thing
	// the thread is sent, and the continuation's message follows it.
	auto connection = new TestCodexConnection;
	auto session = makeCodexSessionForTest(makeTestAppServerProcess(connection), 1,
		SessionConfig.init, "SYSTEM");
	session.onOutput = (TranslatedEvent event) {};
	observe(session.correctAbortedToolCall("the call was accepted"));
	session.sendMessage([ContentBlock("text", "continue")], "nonce").ignoreResult();
	assert(connection.sentMessages.length == 0);
	SessionThreadStartResult started;
	started.thread.id = "thread";
	started.model = "model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, `{"thread":{"id":"thread"}}`), "thread", "/work");
	auto inject = connection.takeRequest("thread/inject_items");
	auto injected = jsonParse!ThreadInjectItemsParams(toJson(inject.params));
	assert(injected.threadId == "thread" && injected.items.length == 1
		&& injected.items[0].type == "message" && injected.items[0].role == "developer"
		&& injected.items[0].content == [ThreadInjectItemsParams.Text("input_text",
			"the call was accepted")]);
	assert(connection.sentMessages.length == 0, "the message waits for the correction");
	connection.respond(inject, result(`{}`));
	drainNextTicks();
	assert(outcomes == ["done"]);
	connection.takeRequest!TurnStartParams("turn/start", "continue");

	// Attachment must not announce an eligible gap before injecting a correction.
	foreach (success; [true, false])
	{
		auto wire = new TestCodexConnection;
		auto opening = makeCodexSessionForTest(makeTestAppServerProcess(wire), 1,
			SessionConfig.init, "SYSTEM");
		size_t eligible;
		opening.onModelChangeReady = () { ++eligible; };
		opening.correctAbortedToolCall("a pending correction")
			.then(() { assert(success); }, (Exception) { assert(!success); }).ignoreResult();
		opening.onOutput = (TranslatedEvent) { assert(!opening.modelChangeReady && eligible == 0); };
		opening.onThreadStarted(Sourced!SessionThreadStartResult(started, `{"thread":{"id":"thread"}}`), "thread", "/work");
		auto held = wire.takeRequest("thread/inject_items");
		assert(!opening.modelChangeReady && eligible == 0);
		JsonRpcResponse response = success ? result(`{}`) : JsonRpcResponse.init;
		if (!success)
			response.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "thread not found");
		opening.onOutput = (TranslatedEvent) {};
		wire.respond(held, response);
		drainNextTicks();
		assert(opening.modelChangeReady && eligible == 1);
	}

	// A rejected correction fails; nothing is retried.
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	bool[] availability;
	session.onThreadIdleChanged = () { availability ~= session.threadIdle; };
	observe(session.correctAbortedToolCall("the call was accepted"));
	inject = connection.takeRequest("thread/inject_items");
	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "thread not found");
	auto queuedAfterCorrection = new TestSubmissionOutcome(session.sendMessage(
		[ContentBlock("text", "queued during correction")], "queued-correction"));
	assert(availability == [false] && !session.threadIdle);
	connection.respond(inject, refused);
	drainNextTicks();
	assert(queuedAfterCorrection.rejectedCount == 1
		&& queuedAfterCorrection.rejectionMessage == "thread not found");
	assert(availability == [false, true] && session.threadIdle);
	assert(outcomes == ["thread not found"] && connection.sentMessages.length == 0);

	// thread/revert names the thread and the turn to cut before.
	string[] reported;
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	reported = null;
	session.onLiveTurn = (string id) { reported ~= id; };
	session.noteLiveTurn("turn-1");
	observe(session.revertThread("turn-2"));
	assert(!session.threadIdle, "one thread request at a time");
	assert(session.inputState == InputState.busy);
	auto revert = connection.takeRequest("thread/revert");
	assert(jsonParse!ThreadRevertParams(toJson(revert.params))
		== ThreadRevertParams("thread", "turn-2"));
	session.sendMessage([ContentBlock("text", "next")], "nonce").ignoreResult();
	assert(connection.sentMessages.length == 0, "the message waits for the revert");
	assert(session.inputState == InputState.busy);
	connection.respond(revert, result(
		`{"thread":{"id":"thread","path":"/profile/sessions/new.jsonl"},"turns":[]}`));
	drainNextTicks();
	assert(outcomes == ["done"] && reported == ["turn-1"]);
	connection.takeRequest!TurnStartParams("turn/start", "next");

	// A response that names another thread is a failure, and so is Codex's.
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	reported = null;
	session.onLiveTurn = (string id) { reported ~= id; };
	session.noteLiveTurn("turn-1");
	observe(session.revertThread("turn-2"));
	connection.respond(connection.takeRequest("thread/revert"),
		result(`{"thread":{"id":"other"},"turns":[]}`));
	drainNextTicks();
	assert(outcomes == ["thread/revert returned a different thread"]);
	assert(reported == ["turn-1"] && session.threadIdle);
	observe(session.revertThread("turn-9"));
	auto rejectedRevert = connection.takeRequest("thread/revert");
	string submissionFailure;
	session.sendMessage([ContentBlock("text", "queued behind revert")], "queued")
		.then((AgentSubmissionReceipt) { assert(false, "queued submission was accepted"); },
			(Exception e) { submissionFailure = e.msg; }).ignoreResult();
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "turn not found");
	connection.respond(rejectedRevert, refused);
	drainNextTicks();
	assert(outcomes[1] == "turn not found");
	assert(submissionFailure == "turn not found", "queued submission must be rejected");
	assert(connection.sentMessages.length == 0);

	// The app-server ending mid-request settles it.
	observe(session.revertThread("turn-2"));
	int[] exitOrder;
	session.onEnding = (EndingCause cause, string reason) {
		assert(cause == EndingCause.exited && reason == "Codex app-server exited");
		exitOrder ~= 1;
	};
	session.onExit = (int status) { exitOrder ~= status + 1; };
	session.onServerExit(1);
	drainNextTicks();
	assert(exitOrder == [1, 2]);
	assert(outcomes[2] == "Codex app-server exited during a thread request");

	// A rejected transport promise reports the revert failure to its caller
	// and rejects any message queued behind the revert.
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	reported = null;
	session.onLiveTurn = (string id) { reported ~= id; };
	session.noteLiveTurn("turn-1");
	observe(session.revertThread("turn-2"));
	connection.takeRequest("thread/revert");
	auto waiting = new TestSubmissionOutcome(session.sendMessage(
		[ContentBlock("text", "queued during revert")], "revert-queued"));
	connection.disconnect("revert EOF", DisconnectType.graceful);
	drainNextTicks();
	enum disconnectError = "JSON-RPC connection closed: revert EOF";
	assert(outcomes == [disconnectError]);
	assert(waiting.rejectedCount == 1 && waiting.acceptedCount == 0
		&& waiting.rejectionMessage == disconnectError);
	assert(reported == ["turn-1"] && connection.sentMessages.length == 0);

	// Receipts already read win over the owner exit. RPCs still in flight
	// keep the codec's more specific failure.
	foreach (method; ["turn/start", "active-start", "thread/inject_items"])
		foreach (answered; [false, true])
		{
			connection = new TestCodexConnection;
			session = attached(connection);
			if (method == "active-start")
			{
				session.sendMessage([ContentBlock("text", "start")], "start").ignoreResult();
				connection.respond(connection.takeRequest("turn/start"),
					result(`{"turn":{"id":"active"}}`));
				drainNextTicks();
			}
			outcomes = null;
			TestSubmissionOutcome submission;
			if (method == "thread/inject_items")
				observe(session.correctAbortedToolCall("accepted correction"));
			else
				submission = new TestSubmissionOutcome(
					session.sendMessage([ContentBlock("text", "message")], "nonce"));
			auto request = connection.takeRequest(method == "active-start" ? "turn/start" : method);
			if (answered)
				connection.respond(request, result(method == "thread/inject_items" ? "{}"
					: method == "active-start" ? `{"turn":{"id":"active"}}` : `{"turn":{"id":"started"}}`));
			connection.disconnect("receipt EOF", DisconnectType.graceful);
			drainNextTicks();
			if (submission !is null && !answered)
				assert(submission.acceptedCount == 0 && submission.rejectedCount == 0);
			session.server.confirmedExit(1);
			drainNextTicksAndDueTimers();

			enum error = "JSON-RPC connection closed: receipt EOF";
			if (method == "thread/inject_items")
				assert(outcomes == [answered ? "done" : error]);
			else if (answered)
				assert(submission.acceptedCount == 1 && submission.rejectedCount == 0);
			else
				assert(submission.acceptedCount == 0 && submission.rejectedCount == 1
					&& submission.rejectionMessage == "Codex app-server exited before accepting message submission");
		}

	// The owner delivers a reply already read before notifying its routes of exit.
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	reported = null;
	session.onLiveTurn = (string id) { reported ~= id; };
	session.noteLiveTurn("turn-1");
	observe(session.revertThread("turn-2"));
	connection.respond(connection.takeRequest("thread/revert"),
		result(`{"thread":{"id":"thread"}}`));
	connection.disconnect("after successful revert reply", DisconnectType.graceful);
	session.server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(outcomes == ["done"] && reported == ["turn-1"],
		"successful revert reply discarded: " ~ toJson(outcomes));

	// Closing the last route must settle the revert even without a server exit.
	outcomes = null;
	connection = new TestCodexConnection;
	session = attached(connection);
	observe(session.revertThread("turn-2"));
	auto closedRevert = connection.takeRequest("thread/revert");
	auto queued = new TestSubmissionOutcome(session.sendMessage(
		[ContentBlock("text", "queued during close")], "close-queued"));
	session.end(EndMode.finishTurn);
	drainNextTicks();
	assert(outcomes == ["Codex session closed during a thread request"],
		"explicit close left a dispatched revert unsettled");
	assert(queued.rejectedCount == 1 && queued.acceptedCount == 0);
	assert(session.pendingMessages_.length == 0 && session.threadRequest_ is null);
	connection.respond(closedRevert, result(`{"thread":{"id":"thread"}}`));
	drainNextTicks();
	assert(outcomes.length == 1 && queued.rejectedCount == 1);

	// Codex would interrupt a running turn to revert: only an idle session may.
	connection = new TestCodexConnection;
	session = attached(connection);
	session.turnInProgress = true;
	import std.exception : assertThrown;
	assertThrown!Exception(session.revertThread("turn-1"));
	assert(connection.sentMessages.length == 0);
}

// Retirement leaves already-read submission replies and exit status with the owner.
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (actionIndex, retireAction; [
		(CodexSession session) { session.kill(); },
		(CodexSession session) { session.end(EndMode.finishTurn); },
		(CodexSession session) { session.invalidatePendingSubmittedMessages(); },
	])
	{
		bool invalidatesHistory = actionIndex == 2;
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = (new CodexAgent).makeSession(server, 1, SessionConfig.init,
			RouteOwnerKind.task);
		session.onLiveTurn = (string id) {};
		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
		int[] exits;
		session.onExit = (int status) { exits ~= status; };
		auto submitted = new TestSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "submitted")], "submitted"));
		JsonRpcResponse response;
		response.result = jsonParse!SO(`{"turn":{"id":"started"}}`);
		connection.respond(connection.takeRequest("turn/start"), response);

		connection.disconnect("after send reply", DisconnectType.graceful);
		retireAction(session);
		assert(exits.length == 0);
		server.confirmedExit(42);
		assert(exits.length == 0);
		drainNextTicksAndDueTimers();
		assert(exits == [42]);
		if (invalidatesHistory)
			assert(submitted.acceptedCount == 0 && submitted.rejectedCount == 1
				&& cast(SubmissionHistoryCancelled) submitted.rejection);
		else
			assert(submitted.acceptedCount == 1 && submitted.rejectedCount == 0);
		assert(connection.sentMessages.length == 0);
	}
}

// EOF settles pending forks without invalidating replies already received.
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto agent = new CodexAgent;
	auto owner = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	owner.onOutput = (TranslatedEvent event) {};
	SessionThreadStartResult started;
	started.thread.id = "source";
	started.model = "model";
	owner.onThreadStarted(Sourced!SessionThreadStartResult(started, `{"thread":{"id":"source"}}`), "source", "/work");

	auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/profile")).launch;
	ThreadForkOutcome[int] outcomes;
	void observe(int tid)
	{
		agent.forkSession(owner, tid, "source", null, HistoryBoundaryKind.agent_turn,
			launch, SessionConfig.init)
			.then((ThreadForkOutcome outcome) {
				assert(tid !in outcomes, "fork must report its outcome once");
				outcomes[tid] = outcome;
			},
				(Exception e) { assert(false, e.msg); }).ignoreResult();
	}

	observe(2);
	JsonRpcResponse forked;
	forked.result = jsonParse!SO(`{"thread":{"id":"child"}}`);
	connection.respond(connection.takeRequest("thread/fork"), forked);
	drainNextTicks();
	connection.takeRequest("thread/unsubscribe");

	observe(3);
	connection.takeRequest("thread/fork");

	observe(4);
	forked.result = jsonParse!SO(`{"thread":{"id":"released-child"}}`);
	connection.respond(connection.takeRequest("thread/fork"), forked);
	drainNextTicks();
	auto successfulRelease = connection.takeRequest("thread/unsubscribe");

	observe(5);
	forked.result = jsonParse!SO(`{"thread":{"id":"refused-child"}}`);
	connection.respond(connection.takeRequest("thread/fork"), forked);
	drainNextTicks();
	auto refusedRelease = connection.takeRequest("thread/unsubscribe");

	observe(6);
	forked.result = jsonParse!SO(`{"thread":{"id":"unreleased-child"}}`);
	connection.respond(connection.takeRequest("thread/fork"), forked);
	JsonRpcResponse released;
	released.result = SO.from(["status": "unsubscribed"]);
	connection.respond(successfulRelease, released);
	connection.receiveThreadClosed("released-child");
	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest,
		"unsubscribe refused by peer");
	connection.respond(refusedRelease, refused);
	// EOF can arrive before either reply continuation runs.
	connection.disconnect("test EOF", DisconnectType.graceful);
	// Check the retiring server before fanout clears its routes.
	onNextTick(socketManager, {
		assert(!server.hasThreadRouteForTest("unreleased-child"));
	});
	server.confirmedExit(1);
	drainNextTicksAndDueTimers();

	assert(outcomes.length == 5, "all forks must settle after EOF");
	foreach (tid, childId; [2: "child", 6: "unreleased-child"])
	{
		auto outcome = outcomes[tid];
		assert(!outcome.ok && outcome.threadId.length == 0);
		auto detail = " because the Codex app-server exited";
		assert(outcome.error == "Could not release fork child subscription " ~ childId
			~ detail, outcome.error);
	}
	assert(!outcomes[3].ok && outcomes[3].threadId.length == 0
		&& outcomes[3].error == "JSON-RPC connection closed: test EOF");
	assert(outcomes[4].ok && outcomes[4].threadId == "released-child");
	assert(!outcomes[5].ok && outcomes[5].threadId.length == 0);
	assert(outcomes[5].error ==
		"Could not release fork child subscription refused-child because the Codex app-server exited",
		outcomes[5].error);
	assert(connection.sentMessages.length == 0, "retiring fork must not send unsubscribe");
}

// A history is read on the app-server of the task's live session, else on
// the task's own pooled one. The read holds the process until it settles.
unittest
{
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	enum silentThread = `{"thread":{"id":"thread","historyMode":"paginated","cwd":"/work",`
		~ `"cliVersion":"0.171.0","modelProvider":"openai","preview":""}}`;
	enum emptyPage = `{"data":[],"nextCursor":null}`;
	JsonRpcResponse result(string json)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(json);
		return response;
	}
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	string[] outcomes;
	void observe(Promise!DriverHistory read)
	{
		read.then((DriverHistory history) {
			assert(history.mode == CodexHistoryMode.paginated);
			outcomes ~= "read";
		}, (Exception e) { outcomes ~= e.msg; }).ignoreResult();
	}
	Promise!DriverHistoryLaunch noLaunch()
	{
		assert(false, "a live session's history is read on its own app-server");
	}

	// The live session's app-server; the session leaving does not end it
	// while the read lasts.
	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto owner = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	observe(agent.loadHistory("thread", profile, () => owner, delegate const(bool[string])() => null, &noLaunch));
	auto read = connection.takeRequest("thread/read");
	owner.end(EndMode.finishTurn);
	assert(!server.dead, "the read keeps the app-server");
	connection.respond(read, result(silentThread));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/turns/list"), result(emptyPage));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/items/list"), result(emptyPage));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/list"), result(emptyPage));
	drainNextTicks();
	assert(outcomes == ["read"] && server.dead, "the settled read lets the app-server go");

	// Without a session: the app-server of the task's own pool key.
	outcomes = null;
	connection = new TestCodexConnection;
	server = makeTestAppServerProcess(connection);
	auto launch = testLaunch(profile: profile,
		executable: "/bin/codex").launch;
	agent.serverPool[agent.serverPoolKey("workspace", launch)] = server;
	SessionConfig config;
	config.workspace = "workspace";
	observe(agent.loadHistory("thread", profile, () => null, delegate const(bool[string])() => null,
		() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, config))));
	drainNextTicks();
	read = connection.takeRequest("thread/read");

	// The codec settles the read when the app-server exits.
	connection.disconnect("history server exit", DisconnectType.graceful);
	server.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(outcomes == ["JSON-RPC connection closed: history server exit"]);

	// EOF during pagination rejects the history read and releases its server.
	outcomes = null;
	connection = new TestCodexConnection;
	server = makeTestAppServerProcess(connection);
	owner = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	observe(agent.loadHistory("thread", profile, () => owner, delegate const(bool[string])() => null, &noLaunch));
	connection.respond(connection.takeRequest("thread/read"), result(silentThread));
	drainNextTicks();
	connection.takeRequest("thread/turns/list");
	owner.end(EndMode.finishTurn);
	assert(!server.dead && outcomes.length == 0);
	assert(__traits(getMember, server, "operationRouteReservations_").length == 1);
	connection.disconnect("history EOF", DisconnectType.graceful);
	server.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(outcomes == ["JSON-RPC connection closed: history EOF"] && server.dead);
	assert(__traits(getMember, server, "operationRouteReservations_").length == 0);

	// A final page received just before exit still completes the history read.
	outcomes = null;
	connection = new TestCodexConnection;
	server = makeTestAppServerProcess(connection);
	owner = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	owner.onExit = (int status) { outcomes ~= "exit"; };
	agent.loadHistory("thread", profile, () => owner, delegate const(bool[string])() => null, &noLaunch)
		.then((DriverHistory history) {
			assert(history.mode == CodexHistoryMode.paginated);
			outcomes ~= "read";
			onNextTick(socketManager, { outcomes ~= "publish"; });
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	connection.respond(connection.takeRequest("thread/read"), result(silentThread));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/turns/list"), result(emptyPage));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/items/list"), result(emptyPage));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/list"), result(emptyPage));
	connection.disconnect("after final history page", DisconnectType.graceful);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(outcomes == ["read", "publish", "exit"]);

	// A cold read cannot use a launch from a different profile.
	outcomes = null;
	auto otherProfile = NativeHistoryProfile(AgentDriver.codex, "/other-codex-profile");
	observe(agent.loadHistory("thread", otherProfile, () => null, delegate const(bool[string])() => null,
		() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, config))));
	drainNextTicks();
	assert(outcomes == ["Codex history for session thread belongs to " ~ otherProfile.root
		~ " but the launch resolves to " ~ profile.root]);

	// A launch that cannot be had is a history that cannot be read.
	outcomes = null;
	observe(agent.loadHistory("thread", profile, () => null, delegate const(bool[string])() => null,
		delegate Promise!DriverHistoryLaunch() { throw new Exception("no sandbox"); }));
	drainNextTicks();
	assert(outcomes == ["no sandbox"]);
}

version (unittest) private struct TestCodexStartup
{
	enum spawnError = "test app-server spawn failed";
	enum profile = NativeHistoryProfile(AgentDriver.codex, "/test-startup-profile");
	enum failingExecutable = "/test-startup/fail";
	enum workingExecutable = "/test-startup/succeed";
	CodexAgent agent;
	TestCodexConnection connection;
	int spawnAttempts;

	static TestCodexStartup create()
	{
		auto agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
		return TestCodexStartup(agent, new TestCodexConnection);
	}

	IConnection spawn(string[] args)
	{
		++spawnAttempts;
		if (args[0] == failingExecutable)
			throw new Exception(spawnError);
		assert(args[0] == workingExecutable);
		return connection;
	}

	Promise!DriverHistory read(string workspace, string executable)
	{
		auto launch = testLaunch(profile: profile,
			executable: executable).launch;
		SessionConfig config;
		config.workspace = workspace;
		return agent.loadHistory("thread", launch.nativeHistoryProfile, () => null, delegate const(bool[string])() => null,
			() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, config)));
	}
}

version (unittest) private class TestCodexHistoryFailure
{
	string[] errors;

	this(Promise!DriverHistory read)
	{
		read.then((DriverHistory) { assert(false, "expected history to fail"); },
			(Exception e) { errors ~= e.msg; }).ignoreResult();
	}
}

@("Codex logs a spawn failure before a PID is available")
unittest
{
	import std.algorithm : filter, startsWith;
	import std.array : array;
	import std.format : format;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;

	auto failure = new Exception("spawn probe");
	AppServerProcess.spawnForTest = (string[]) { throw failure; };
	scope (exit) AppServerProcess.spawnForTest = null;

	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["codex", "app-server"]));
	server.startProcess(null);

	assert(server.startupError is failure);
	assert(log.messages.length == 0);
	drainNextTicksAndDueTimers();
	auto warnings = log.messages.filter!(msg => msg.startsWith("Codex app-server startup failed")).array;
	assert(warnings == ["Codex app-server startup failed (pid 0, state starting): object.Exception: spawn probe"],
		format("%s", log.messages));
}

// A synchronous spawn failure must leave the same pool key available for retry.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;

	auto first = new TestCodexHistoryFailure(startup.read("retry", startup.failingExecutable));
	drainNextTicksAndDueTimers();
	assert(first.errors == [startup.spawnError]);
	assert(startup.agent.serverPool.length == 0 && startup.agent.appServerStartupGates.length == 0);
	auto second = new TestCodexHistoryFailure(startup.read("retry", startup.failingExecutable));
	drainNextTicksAndDueTimers();
	assert(second.errors == [startup.spawnError], "same-key retry did not receive the spawn error");

	// Keep the pool key unchanged and let the third attempt supply a connection.
	AppServerProcess.spawnForTest = (string[] args) {
		assert(args[0] == startup.failingExecutable);
		++startup.spawnAttempts;
		return startup.connection;
	};
	startup.read("retry", startup.failingExecutable).ignoreResult();
	drainNextTicks();
	auto initialize = startup.connection.takeRequest("initialize");
	assert(startup.spawnAttempts == 3);
	JsonRpcResponse initialized;
	initialized.result = jsonParse!SO("{}");
	startup.connection.respond(initialize, initialized);
	drainNextTicks();
	auto server = startup.agent.serverPool.values[0];
	startup.agent.shutdownAllServers();
	startup.connection.disconnect("cleanup", DisconnectType.graceful);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

// A failure after a reader has joined the startup queue must reject that reader.
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.exception : collectException;

	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;

	auto gate = new AppServerStartupGate;
	gate.active = new AppServerStartupLease(startup.profile.root,
		new AppServerStartupRequest(startup.profile.root, new AppServerProcess));
	startup.agent.appServerStartupGates[startup.profile.root] = gate;
	auto reader = new TestCodexHistoryFailure(startup.read("queued", startup.failingExecutable));
	drainNextTicks();
	assert(startup.spawnAttempts == 0 && reader.errors.length == 0);

	gate.active = null;
	auto escaped = collectException(startup.agent.startNextAppServerStartup(startup.profile.root));
	drainNextTicksAndDueTimers();
	assert(reader.errors == [startup.spawnError], "queued reader did not receive the spawn error");
	assert(escaped is null, "queued spawn failure escaped startup");
	assert(startup.agent.serverPool.length == 0 && startup.agent.appServerStartupGates.length == 0);
}

// A queued spawn failure released by initialize must leave the first server's login intact.
version (unittest) private void testQueuedFailureDuringLogin(string loginResult)
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.process : environment;

	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;
	auto env = ScopedEnv(["CODEX_API_KEY": "test-startup-key"]);

	startup.read("initializing", startup.workingExecutable).ignoreResult();
	drainNextTicks();
	auto initialize = startup.connection.takeRequest("initialize");
	startup.read("queued", startup.failingExecutable).ignoreResult();
	drainNextTicks();
	assert(startup.spawnAttempts == 1, "second startup must wait for initialize");

	JsonRpcResponse initialized;
	initialized.result = jsonParse!SO("{}");
	startup.connection.respond(initialize, initialized);
	drainNextTicks();
	assert(startup.spawnAttempts == 2, "initialize must release the queued startup");
	assert(startup.connection.sentMessages.length > 0,
		"queued spawn failure prevented the initialized server from logging in");
	auto login = startup.connection.takeRequest("account/login/start");
	JsonRpcResponse loggedIn;
	loggedIn.result = jsonParse!SO(loginResult);
	startup.connection.respond(login, loggedIn);
	drainNextTicks();
	assert(startup.connection.sentMessages.length == 0,
		"Login response released requests before login completion: " ~ loginResult);
	startup.connection.receiveNotification(
		`{"jsonrpc":"2.0","method":"account/login/completed","params":{"loginId":null,"success":true,"error":null}}`);
	drainNextTicks();
	startup.connection.takeRequest("thread/read");
	auto server = startup.agent.serverPool.values[0];
	startup.agent.shutdownAllServers();
	startup.connection.disconnect("cleanup", DisconnectType.graceful);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

unittest
{
	testQueuedFailureDuringLogin(`{"type":"apiKey"}`);
	testQueuedFailureDuringLogin(`{"success":true}`);
	testQueuedFailureDuringLogin(`{"loggedIn":true}`);
}

unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.process : environment;

	auto env = ScopedEnv(["CODEX_API_KEY": "test-startup-key"]);

	foreach (phase; ["initialize", "login notification", "confirmed exit"])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection, true);
		auto agent = new CodexAgent;
		auto pending = new TestCodexHistoryFailure(agent.readHistoryOn(server, "thread",
			delegate const(bool[string])() { return null; }, () => resolve()));
		int shutdowns;
		server.onShutdown_ = { ++shutdowns; };
		JsonRpcResponse initialized;
		initialized.result = jsonParse!SO("{}");
		connection.respond(connection.takeRequest("initialize"), initialized);
		if (phase == "login notification")
		{
			drainNextTicks();
			JsonRpcResponse acknowledged;
			acknowledged.result = jsonParse!SO("{}");
			connection.respond(connection.takeRequest("account/login/start"), acknowledged);
			drainNextTicks();
			assert(server.state == AppServerProcess.State.authenticating);
		}
		connection.disconnect(phase, DisconnectType.graceful);
		assert(server.dead && shutdowns == 1);
		if (phase != "confirmed exit")
		{
			drainNextTicks();
			assert(pending.errors.length == 0);
		}
		server.confirmedExit(1);
		drainNextTicksAndDueTimers();
		assert(server.state == AppServerProcess.State.dead && shutdowns == 1);
		assert(pending.errors == ["JSON-RPC connection closed: " ~ phase]);
		string[] lateErrors;
		server.onReady({ assert(false); }, (Exception e) { lateErrors ~= e.msg; });
		assert(lateErrors == pending.errors);
		assert(connection.sentMessages.length == 0, "disconnected server attempted another request");
	}
}

// A late initialize failure must preserve the replacement at the same pool key.
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;

	auto launch = testLaunch(profile: startup.profile,
		executable: startup.workingExecutable).launch;
	auto key = startup.agent.serverPoolKey("replacement", launch);
	auto original = startup.agent.getOrCreateServer("replacement", launch);
	auto initialize = startup.connection.takeRequest("initialize");

	auto replacement = makeTestAppServerProcess(new TestCodexConnection);
	startup.agent.serverPool[key] = replacement;
	scope (exit) replacement.shutdown();

	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest,
		"mock initialize rejected");
	startup.connection.respond(initialize, refused);
	drainNextTicks();
	assert(original.dead, "initialize rejection must shut down the original server");
	auto pooled = key in startup.agent.serverPool;
	assert(pooled !is null && *pooled is replacement,
		"failed startup evicted its same-key replacement");
	assert(startup.agent.getOrCreateServer("replacement", launch) is replacement);
	original.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(startup.agent.appServerStartupGates.length == 0);
}

@("a scoped Codex app-server rejects a second task through createSession")
unittest
{
	import core.exception : AssertError;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : AgentScope, AgentScopeHost;
	import std.exception : collectException;

	enum slice = "cydo_test.slice";
	auto wrapper = ["systemd-run", "--user", "--scope", "--slice=" ~ slice, "--"];
	ResolvedSandbox sandbox;
	sandbox.agentScope = AgentScope(host: AgentScopeHost(slice, "cydo.service"));
	auto launch = testLaunch(sandbox: sandbox, executable: "/unused/codex", wrapper: wrapper).launch;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection,
		server: new AppServerProcess(SpawnInvocation.wrappedForTest(wrapper, [launch.executablePath],
			Nullable!size_t.init, slice)));
	scope (exit)
	{
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	SessionConfig config;
	config.workspace = "scoped-task";
	agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;

	auto first = cast(CodexSession) agent.createSession(1, null, launch, config);
	assert(first.server is server);
	connection.takeRequest("thread/start");

	auto failure = collectException!AssertError(agent.createSession(2, null, launch, config));
	assert(failure !is null);
	assert(failure.msg == "A Codex app-server cannot hold task routes for different task IDs", failure.msg);
}

// An initialize error settles every startup waiter with the server diagnostic.
unittest
{
	import std.algorithm : filter, startsWith;
	import std.array : array;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcException;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection, true);
	auto initialize = connection.takeRequest("initialize");
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/profile"),
		executable: "/unused/codex").launch;
	SessionConfig config;
	config.workspace = "startup-error";
	agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;
	auto session = cast(CodexSession) agent.createSession(1, null, launch, config);
	auto queued = new TestSubmissionOutcome(session.sendMessage(
		[ContentBlock("text", "queued during initialize")], "startup-queued"));
	int[] exits;
	EndingCause[] endings;
	session.onEnding = (EndingCause cause, string reason) { endings ~= cause; };
	session.onExit = (int status) { exits ~= status; };
	auto operation = agent.openForkSourceOwner(1, "thread", launch, config);
	string routeFailure;
	operation.routeReady.then((CodexSession) { assert(false, "failed startup acquired a route"); },
		(Exception e) { routeFailure = e.msg; }).ignoreResult();
	string historyFailure;
	agent.loadHistory("thread", launch.nativeHistoryProfile, () => null, delegate const(bool[string])() => null,
		() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, config)))
		.then((DriverHistory) { assert(false, "failed startup loaded history"); },
			(Exception e) { historyFailure = e.msg; }).ignoreResult();

	enum diagnostic = "mock initialize rejected";
	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, diagnostic);
	connection.respond(initialize, refused);
	drainNextTicks();
	assert(server.dead && exits.length == 0 && historyFailure is null && routeFailure is null);
	assert(queued.rejectedCount == 0 && queued.acceptedCount == 0);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	auto warnings = log.messages.filter!(msg => msg.startsWith("Codex app-server startup failed")).array;
	assert(warnings == ["Codex app-server startup failed (pid 0, state initializing): "
		~ typeid(JsonRpcException).name ~ ": " ~ diagnostic]);
	assert(historyFailure == diagnostic, "history must receive the initialize error");
	assert(routeFailure == diagnostic);
	assert(queued.rejectedCount == 1 && queued.rejectionMessage == diagnostic);
	assert(server.dead && exits == [0]);
	assert(endings == [EndingCause.startupFailed]);
	assert(__traits(getMember, server, "operationRouteReservations_").length == 0);
	assert(connection.sentMessages.length == 0, "a rejected initialize must not start login or a thread");
}


// A closed startup still owns its task route until the reply or server exit.
unittest
{
	import std.algorithm : canFind;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	enum End { attachReply, startupFailure, serverExit, releaseExit }
	string[] prematureExits;
	void exercise(string resumeId, End end, string label)
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		auto launch = testLaunch(executable: "/unused/codex",
			profile: NativeHistoryProfile(AgentDriver.codex, "/profile")).launch;
		SessionConfig config;
		config.workspace = "close-startup";
		agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;
		auto reservation = server.reserveOperationRouteTid();

		auto session = cast(CodexSession) agent.createSession(1, resumeId, launch, config);
		auto method = resumeId.length == 0 ? "thread/start" : "thread/resume";
		auto request = connection.takeRequest(method);
		int[] exits;
		bool lostKillWhileAlive;
		session.onPublishedStateChanged = { lostKillWhileAlive |= session.alive && !session.canKill; };
		session.onExit = (int status) { exits ~= status; };
		session.end(EndMode.finishTurn);
		auto submitted = new TestSubmissionOutcome(session.sendMessage(
			[ContentBlock("text", "after close")], "after-close"));
		drainNextTicks();
		assert(submitted.rejectedCount == 1 && submitted.acceptedCount == 0);
		assert(!server.dead);
		if (!session.alive || exits.length != 0)
			prematureExits ~= label;

		auto threadId = resumeId.length == 0 ? "fresh-thread" : resumeId;
		JsonRpcResponse resp;
		if (end == End.attachReply || end == End.releaseExit)
		{
			SessionThreadStartResult result;
			result.thread.id = threadId;
			result.model = "test-model";
			resp.result = SO.from(result);
		}
		else
			resp.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "startup interrupted");

		if (end == End.serverExit)
		{
			server.kill();
			server.confirmedExit(0);
		}
		connection.respond(request, resp);
		drainNextTicksAndDueTimers();
		// On the baseline the orphan route is observable even after the early exit.
		if (server.hasThreadRouteForTest(threadId))
			prematureExits ~= label ~ ": orphan route";
		if (prematureExits.canFind(label))
			return;
		if (end == End.attachReply || end == End.releaseExit)
		{
			auto release = connection.takeRequest("thread/unsubscribe");
			assert(jsonParse!ThreadUnsubscribeParams(toJson(release.params)).threadId == threadId);
			assert(session.alive && exits.length == 0);
			if (end == End.releaseExit)
			{
				server.cancelOperationRouteReservation(reservation);
				assert(server.dead && session.canKill);
				server.confirmedExit(0);
				drainNextTicksAndDueTimers();
				assert(lostKillWhileAlive && !session.alive && exits == [0]);
				return;
			}
			JsonRpcResponse notLoaded;
			notLoaded.result = SO.from(["status": "notLoaded"]);
			connection.respond(release, notLoaded);
			drainNextTicks();
			if (resumeId.length != 0)
			{
				auto next = cast(CodexSession) agent.createSession(1, resumeId, launch, config);
				connection.respond(connection.takeRequest("thread/resume"), resp);
				drainNextTicks();
				assert(next.alive && server.hasThreadRouteForTest(threadId));
			}
		}
		assert(!session.alive && exits == [end == End.startupFailure ? 1 : 0]);
		assert(connection.sentMessages.length == 0);
		if (end != End.serverExit)
		{
			server.cancelOperationRouteReservation(reservation);
			assert(server.dead == (resumeId.length == 0));
		}
	}
	exercise("thread-a", End.attachReply, "late resume success");
	exercise(null, End.attachReply, "late start success");
	exercise(null, End.releaseExit, "server exit while releasing late startup");
	exercise("thread-a", End.serverExit, "server exit during close");
	exercise(null, End.startupFailure, "startup rejection during close");
	assert(prematureExits.length == 0, toJson(prematureExits));
}

// Session discovery names each thread once, by its newest rollout.
unittest
{
	import core.time : seconds;
	import std.datetime.systime : Clock;
	import std.file : mkdirRecurse, rmdirRecurse, setTimes, tempDir, write;
	import std.process : thisProcessID;

	auto scratch = TestDir("cx");
	auto root = scratch.path;
	auto day = buildPath(root, "sessions", "2026", "11", "22");
	mkdirRecurse(day);
	enum thread = "01a1feac-c4fb-7600-9ec5-7f31ac22c94a";
	enum other = "01a1feae-9e4c-7d83-a43c-dbd595e0221d";
	auto now = Clock.currTime;
	string rollout(string name, int age)
	{
		auto path = buildPath(day, name ~ ".jsonl");
		write(path, "");
		setTimes(path, now - age.seconds, now - age.seconds);
		return path;
	}
	rollout("rollout-2026-11-22T10-00-00-" ~ thread, 30);
	auto newest = rollout("rollout-2026-11-22T10-05-00-" ~ thread ~ "_r2", 10);
	rollout("rollout-2026-11-22T10-02-00-" ~ thread ~ "_r1", 20);
	auto single = rollout("rollout-2026-11-22T11-00-00-" ~ other, 5);

	auto profile = NativeHistoryProfile(AgentDriver.codex, root);
	string[string] found;
	foreach (session; (new CodexAgent).enumerateAllSessions(profile))
	{
		assert(session.sessionId !in found);
		found[session.sessionId] = session.exactHistoryPath;
	}
	assert(found == [thread: newest, other: single]);
}

// A start reply that still needs a live owner leaves settlement to confirmed exit.
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (exitInSameTick; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/profile"),
			executable: "/unused/codex").launch;
		SessionConfig config;
		config.workspace = "start-reply-eof";
		agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;
		auto session = cast(CodexSession) agent.createSession(1, null, launch, config);
		int[] exits;
		session.onExit = (int status) { exits ~= status; };
		auto submission = new TestSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "queued")], "queued"));

		JsonRpcResponse reply;
		reply.result = jsonParse!SO(`{"thread":{"id":"thread"},"model":"test-model"}`);
		connection.respond(connection.takeRequest("thread/start"), reply);
		connection.disconnect("after thread/start reply", DisconnectType.graceful);
		if (!exitInSameTick)
		{
			drainNextTicks();
			assert(server.dead && exits.length == 0);
			assert(submission.acceptedCount == 0 && submission.rejectedCount == 0);
			assert(connection.sentMessages.length == 0);
		}
		server.confirmedExit(7);
		drainNextTicksAndDueTimers();

		assert(exits == [7]);
		assert(submission.acceptedCount == 0 && submission.rejectedCount == 1);
		assert(connection.sentMessages.length == 0);
	}
}

unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto agent = new CodexAgent;
	auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/profile"),
		executable: "/unused/codex").launch;
	SessionConfig config;
	config.workspace = "resume-reply-eof";
	agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;
	auto owner = agent.openForkSourceOwner(2, "thread", launch, config);
	int closed;
	string[] errors;
	owner.onClosed = { ++closed; };
	owner.routeReady.then((CodexSession) { assert(false, "acquired a route after EOF"); },
		(Exception e) { errors ~= e.msg; }).ignoreResult();

	JsonRpcResponse reply;
	reply.result = jsonParse!SO(`{"thread":{"id":"thread"},"model":"test-model"}`);
	connection.respond(connection.takeRequest("thread/resume"), reply);
	connection.disconnect("after thread/resume reply", DisconnectType.graceful);
	drainNextTicks();
	assert(closed == 0 && errors.length == 0 && connection.sentMessages.length == 0);
	server.confirmedExit(7);
	drainNextTicksAndDueTimers();

	assert(closed == 1 && errors.length == 1 && connection.sentMessages.length == 0);
}

// Retirement stops new requests in the EOF tick and reports the observed status.
unittest
{
	import cydo.agent.drivers.codex.app_server : CodexSessionRouteTarget, codexApprovalDiagnostic;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.exception : assertThrown;

	enum Cause { readyEOF, kill, shutdown, initializeEOF }
	foreach (cause; [Cause.readyEOF, Cause.kill, Cause.shutdown, Cause.initializeEOF])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection, cause == Cause.initializeEOF);
		if (cause == Cause.initializeEOF)
			connection.takeRequest("initialize");
		int[] exits;
		string[] order;
		CodexSessionRouteTarget route;
		EndingCause[] endings;
		route.beginEnding = (EndingCause ending, string reason) {
			endings ~= ending;
			order ~= "ending";
		};
		route.onServerExit = (int status) {
			exits ~= status;
			order ~= "server exit";
		};
		server.registerSessionByTid(1, route);
		if (cause == Cause.initializeEOF)
			server.onReady({ assert(false, "disconnected server reached readiness"); },
				(Exception) { order ~= "readiness failed"; });
		auto reservation = server.reserveOperationRouteTid();
		int expected;
		final switch (cause)
		{
		case Cause.readyEOF: expected = 7; break;
		case Cause.kill: server.kill(); expected = 0; break;
		case Cause.shutdown: server.shutdown(); expected = 0; break;
		case Cause.initializeEOF: expected = 7; break;
		}
		connection.disconnect("test EOF", DisconnectType.graceful);
		string[] rejected;
		server.sendRequest("test/new", "{}")
			.then((JsonRpcResponse) { assert(false, "retired server answered a request"); },
				(Exception e) { rejected ~= e.msg; }).ignoreResult();
		assert(server.dead && connection.sentMessages.length == 0);
		if (cause != Cause.initializeEOF)
			server.shutdown();
		server.confirmedExit(cause == Cause.readyEOF || cause == Cause.initializeEOF ? 7 : 0);
		server.confirmedExit(99);
		assert(exits.length == 0);
		drainNextTicksAndDueTimers();

		assert(rejected == ["Codex app-server is not running"] && exits == [expected]);
		assert(endings == [EndingCause.lost]);
		if (cause == Cause.initializeEOF)
			assert(order == ["ending", "readiness failed", "server exit"], format("%s", order));
		assertThrown!Exception(server.registerSessionByTid(2, route));
		server.cancelOperationRouteReservation(reservation);
	}
}

unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto startup = TestCodexStartup.create();
	auto replacementConnection = new TestCodexConnection;
	AppServerProcess.spawnForTest = (string[] args) {
		return ++startup.spawnAttempts == 1 ? startup.connection : replacementConnection;
	};
	scope (exit) AppServerProcess.spawnForTest = null;
	auto launch = testLaunch(profile: startup.profile,
		executable: startup.workingExecutable).launch;
	auto key = startup.agent.serverPoolKey("same-key", launch);
	auto first = startup.agent.getOrCreateServer("same-key", launch);
	startup.connection.takeRequest("initialize");

	startup.connection.disconnect("gate holder EOF", DisconnectType.graceful);
	assert(key !in startup.agent.serverPool);
	auto replacement = startup.agent.getOrCreateServer("same-key", launch);
	drainNextTicks();
	assert(startup.spawnAttempts == 1 && startup.agent.appServerStartupGates[startup.profile.root].active !is null);
	assert(replacementConnection.sentMessages.length == 0);

	first.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(startup.spawnAttempts == 2 && startup.agent.serverPool[key] is replacement);
	replacementConnection.takeRequest("initialize");
	replacementConnection.disconnect("cleanup", DisconnectType.graceful);
	replacement.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(startup.agent.appServerStartupGates.length == 0);
}

@("Direct Codex launches share a live server only with matching environment and cwd")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);
	auto agent = new CodexAgent;
	auto scratch = TestDir("codex-pool");
	auto workspace = scratch.sub("workspace");
	auto otherCwd = scratch.sub("other cwd");
	auto home = scratch.sub("codex home");
	auto otherHome = scratch.sub("other codex home");
	TestCodexConnection[] connections;
	AppServerProcess.spawnForTest = (string[] args) {
		auto connection = new TestCodexConnection;
		connections ~= connection;
		return connection;
	};
	scope (exit)
	{
		AppServerProcess.spawnForTest = null;
		foreach (server; agent.serverPool.values)
			server.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}

	AppServerProcess lookup(string codexHome, string cwd)
	{
		auto launch = testLaunch(executable: TestCodexStartup.workingExecutable,
			profile: NativeHistoryProfile(AgentDriver.codex, codexHome),
			spec: ProcessSpec(env: ["CODEX_HOME": codexHome], cwd: cwd)).launch;
		return agent.getOrCreateServer(workspace, launch);
	}

	auto first = lookup(home, workspace);
	connections[0].respond(connections[0].takeRequest("initialize"), oneShotPoolResult("{}"));
	drainNextTicks();
	assert(first.state == AppServerProcess.State.ready);
	assert(lookup(home, workspace) is first, "matching direct launches must share a server");

	auto differentHome = lookup(otherHome, workspace);
	assert(differentHome !is first, "different CODEX_HOME must select a different server");
	connections[1].takeRequest("initialize");

	auto differentCwd = lookup(home, otherCwd);
	assert(differentCwd !is first, "different cwd must select a different server");
	connections[2].takeRequest("initialize");
	assert(connections.length == 3);
}

version (linux) version (unittest)
private string directCodexFixture(ref TestDir scratch)
{
	import std.conv : octal;
	import std.file : setAttributes, write;
	import std.path : buildPath;

	auto executable = buildPath(scratch.path, "codex");
	write(executable, "#!/bin/sh\n" ~ q"SH
if [ "$1" = debug ]; then
	printf '%s|%s|%s\n' "$PWD" "$CODEX_HOME" "${AMBIENT-unset}" >> "$CODEX_HOME/catalog"
	printf '%s\n' "$0" "$@" >> "$CODEX_HOME/catalog"
	printf '%s\n' '{"models":[{"slug":"fixture","base_instructions":"stock"}]}'
	exit
fi
printf '%s|%s|%s\n' "$PWD" "$CODEX_HOME" "${AMBIENT-unset}" >> "$CODEX_HOME/record"
IFS= read -r initialize || exit 1
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
while IFS= read -r line; do :; done
SH");
	setAttributes(executable, octal!700);
	return executable;
}

version (linux) version (unittest)
private ProcessLaunch directCodexLaunch(string executable, string home, string cwd)
{
	auto launch = testLaunch(executable: executable,
		profile: NativeHistoryProfile(AgentDriver.codex, home),
		spec: ProcessSpec(env: ["CODEX_HOME": home], cwd: cwd, replaceEnvironment: true)).launch;
	return launch;
}

version (linux)
@("Direct Codex app-server children preserve cwd and isolated environment across pool lookups")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, readText;
	import std.path : buildPath;

	auto agent = new CodexAgent;
	auto scratch = TestDir("codex-direct-pool");
	auto ambientHome = scratch.sub("ambient home");
	auto env = ScopedEnv(["AMBIENT": "inherited", "CODEX_HOME": ambientHome,
		"CODEX_API_KEY": null, "OPENAI_API_KEY": null]);
	auto executable = directCodexFixture(scratch);
	auto workspace = scratch.sub("workspace");
	auto firstLaunch = directCodexLaunch(executable, scratch.sub("first home"), workspace);
	auto secondLaunch = directCodexLaunch(executable, scratch.sub("second home"), scratch.sub("second cwd"));

	auto first = agent.getOrCreateServer(workspace, firstLaunch);
	auto second = agent.getOrCreateServer(workspace, secondLaunch);
	auto guard = HangGuard("direct Codex app-server readiness", {
		first.kill();
		second.kill();
	});
	scope (exit) guard.cancel();
	uint ready;
	AppServerProcess reused;
	Exception failure;
	void onFailure(Exception error)
	{
		failure = error;
		guard.cancel();
		agent.shutdownAllServers(EndMode.terminate);
	}
	void onReady()
	{
		if (++ready != 2)
			return;
		reused = agent.getOrCreateServer(workspace, firstLaunch);
		guard.cancel();
		agent.shutdownAllServers(EndMode.terminate);
	}
	first.onReady(&onReady, &onFailure);
	second.onReady(&onReady, &onFailure);
	socketManager.loop();

	guard.assertNotFired();
	if (failure !is null)
		throw failure;
	assert(ready == 2 && first !is second && reused is first);
	foreach (launch; [firstLaunch, secondLaunch])
	{
		auto home = launch.coreForTest.env["CODEX_HOME"];
		auto expected = launch.coreForTest.cwd ~ "|" ~ home ~ "|unset\n";
		auto record = buildPath(home, "record");
		auto ambientRecord = buildPath(ambientHome, "record");
		auto actual = exists(record) ? readText(record)
			: exists(ambientRecord) ? readText(ambientRecord) : "<missing>";
		assert(exists(record) && actual == expected,
			format("Expected one app-server record at %s: %sObserved: %s", record, expected, actual));
	}
}

version (linux)
@("Direct Codex model catalog preserves the app-server cwd and isolated environment")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, readText;
	import std.path : buildPath;

	auto agent = new CodexAgent;
	auto scratch = TestDir("codex-direct-catalog");
	auto ambientHome = scratch.sub("ambient home");
	auto env = ScopedEnv(["AMBIENT": "inherited", "CODEX_HOME": ambientHome,
		"CODEX_API_KEY": null, "OPENAI_API_KEY": null]);
	auto executable = directCodexFixture(scratch);
	auto workspace = scratch.sub("workspace");
	auto home = scratch.sub("codex home");
	auto launch = directCodexLaunch(executable, home, workspace);
	auto server = agent.getOrCreateServer(workspace, launch);
	auto guard = HangGuard("direct Codex app-server readiness", { server.kill(); });
	scope (exit) guard.cancel();
	CodexModelCatalog catalog;
	Exception failure;
	void finish()
	{
		guard.cancel();
		server.terminate();
	}
	void onFailure(Exception error)
	{
		failure = error;
		finish();
	}
	server.onReady({
		runCodexModelCatalog(server.modelCatalogLaunch()).then((CodexModelCatalog result) {
			catalog = result;
			finish();
		}, &onFailure).ignoreResult();
	}, &onFailure);
	socketManager.loop();

	guard.assertNotFired();
	if (failure !is null)
		throw failure;
	assert(catalog !is null);
	assert(catalog.agenticBaseInstructions("fixture", "guidance") == "stock\n\nguidance");
	auto record = buildPath(home, "catalog");
	auto ambientRecord = buildPath(ambientHome, "catalog");
	auto actual = exists(record) ? readText(record)
		: exists(ambientRecord) ? readText(ambientRecord) : "<missing>";
	auto expected = workspace ~ "|" ~ home ~ "|unset\n" ~ executable ~ "\ndebug\nmodels\n";
	assert(exists(record) && actual == expected,
		format("Expected catalog record at %s: %sObserved: %s", record, expected, actual));
}

// A startup deadline releases a live initializer's lease. After EOF, the
// lease must stay held until confirmed exit.
unittest
{
	import core.time : MonoTime;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (retiring; [false, true])
	{
		auto startup = TestCodexStartup.create();
		auto replacementConnection = new TestCodexConnection;
		AppServerProcess.spawnForTest = (string[] args) {
			return ++startup.spawnAttempts == 1 ? startup.connection : replacementConnection;
		};
		scope (exit) AppServerProcess.spawnForTest = null;
		auto first = new AppServerProcess(SpawnInvocation.wrappedForTest(null, [startup.workingExecutable]));
		auto replacement = new AppServerProcess(SpawnInvocation.wrappedForTest(null, [startup.workingExecutable]));
		auto request = startup.agent.queueAppServerStartup(startup.profile.root, first);
		startup.connection.takeRequest("initialize");
		if (retiring)
			startup.connection.disconnect("gate holder EOF", DisconnectType.graceful);
		startup.agent.queueAppServerStartup(startup.profile.root, replacement);
		assert(startup.spawnAttempts == 1);

		request.lease.timeout.restart(MonoTime.currTime());
		drainNextTicksAndDueTimers();
		if (retiring)
		{
			assert(startup.spawnAttempts == 1 && replacementConnection.sentMessages.length == 0,
				"startup deadline started a replacement before confirmed exit");
		}
		else
		{
			assert(first.state == AppServerProcess.State.initializing);
			assert(startup.spawnAttempts == 2, "live initializer held its lease past the deadline");
			startup.connection.disconnect("cleanup", DisconnectType.graceful);
		}

		first.confirmedExit(7);
		drainNextTicksAndDueTimers();
		assert(startup.spawnAttempts == 2);
		replacementConnection.takeRequest("initialize");
		replacementConnection.disconnect("cleanup", DisconnectType.graceful);
		replacement.confirmedExit(1);
		drainNextTicksAndDueTimers();
		assert(startup.agent.appServerStartupGates.length == 0);
	}
}

// Read the handshake failure before EOF, without running its continuation
// until the server has begun retiring.
unittest
{
	import std.algorithm : filter, startsWith;
	import std.array : array;
	import std.format : format;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcException;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.agent.drivers.codex.app_server : CodexSessionRouteTarget, codexApprovalDiagnostic;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.process : environment;

	auto env = ScopedEnv(["CODEX_API_KEY": "test-startup-key"]);

	foreach (method; ["initialize", "account/login/start"])
	{
		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.warning);
		stdThreadLocalLog = log;
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection, true);
		auto request = connection.takeRequest("initialize");
		if (method == "account/login/start")
		{
			JsonRpcResponse initialized;
			initialized.result = jsonParse!SO("{}");
			connection.respond(request, initialized);
			drainNextTicks();
			request = connection.takeRequest(method);
		}

		string[] errors;
		int[] exits;
		server.onReady({ assert(false, "failed startup reached readiness"); },
			(Exception e) { errors ~= e.msg; });
		CodexSessionRouteTarget route;
		route.onServerExit = (int status) { exits ~= status; };
		server.registerSessionByTid(1, route);

		auto diagnostic = method ~ " refused by peer";
		JsonRpcResponse refused;
		refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, diagnostic);
		connection.respond(request, refused);
		connection.disconnect("handshake EOF", DisconnectType.graceful);
		drainNextTicks();
		assert(server.state == AppServerProcess.State.retiring);
		assert(errors.length == 0 && exits.length == 0 && connection.sentMessages.length == 0);

		server.confirmedExit(42);
		drainNextTicksAndDueTimers();
		assert(server.state == AppServerProcess.State.dead && connection.sentMessages.length == 0);
		assert(errors == [diagnostic], toJson(errors));
		assert(exits == [42]);
		auto state = method == "initialize" ? "initializing" : "authenticating";
		auto warnings = log.messages.filter!(msg => msg.startsWith("Codex app-server startup failed")).array;
		assert(warnings == [format("Codex app-server startup failed (pid 0, state %s): %s: %s",
			state, typeid(JsonRpcException).name, diagnostic)], toJson(warnings));
	}
}

@("Codex session init retains the original thread/start result")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionInitEvent;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	TranslatedEvent[] events;
	session.onOutput = (event) { events ~= event; };
	session.startThread("thread/start", "{}", null, "/work");
	auto request = connection.takeRequest("thread/start");
	enum result = `{ "thread":{"id":"thread","historyMode":"paginated","turns":[]}, "model":"test-model" }`;
	connection.receive(`{"id":` ~ request.id.toJson() ~ `,"result":` ~ result ~ "}");
	drainNextTicks();
	assert(jsonParse!SessionInitEvent(events[0].translated).session_id == "thread");
	assert(events[0].raw == result);
}

unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	enum AfterClose { reply, kill, exitWithoutReply }
	foreach (action; [AfterClose.reply, AfterClose.kill, AfterClose.exitWithoutReply])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init,
			RouteOwnerKind.task);
		int[] exits;
		session.onExit = (int status) { exits ~= status; };
		session.startThread("thread/start", "{}", null, "/work");
		auto request = connection.takeRequest("thread/start");
		session.end(EndMode.finishTurn);
		assert(session.closing_ && session.alive && exits.length == 0);
		if (action == AfterClose.kill)
			session.kill();

		if (action == AfterClose.exitWithoutReply)
		{
			server.confirmedExit(42);
			drainNextTicksAndDueTimers();
			assert(exits == [42]);
			continue;
		}

		JsonRpcResponse response;
		response.result = jsonParse!SO(`{"thread":{"id":"thread"},"model":"test-model"}`);
		connection.respond(request, response);
		drainNextTicksAndDueTimers();
		assert(exits.length == 0 && session.alive && session.canKill);
		if (action == AfterClose.reply)
		{
			connection.takeRequest("thread/unsubscribe");
			connection.receiveThreadClosed("thread");
			drainNextTicksAndDueTimers();
			assert(exits.length == 0 && session.alive && session.canKill);
		}
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(exits == [0]);
	}
}

// Transport loss rejects queued setup work. Explicit Kill settles it at exit.
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	foreach (resumeId; [null, "thread"])
	foreach (killed; [false, true])
	foreach (queueSubmission; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/profile"),
			executable: "/unused/codex").launch;
		SessionConfig config;
		config.workspace = "pending-setup-eof";
		agent.serverPool[agent.serverPoolKey(config.workspace, launch)] = server;
		auto session = cast(CodexSession) agent.createSession(1, resumeId, launch, config);
		int sharedKills;
		session.onSharedKill = { ++sharedKills; };
		int[] exits;
		enum error = "JSON-RPC connection closed: while setup is pending";
		session.onExit = (int status) {
			assert(session.startupFailure == (killed ? null : error), session.startupFailure);
			assert(sharedKills == (killed ? 1 : 0));
			exits ~= status;
		};
		TestSubmissionOutcome submission;
		if (queueSubmission)
			submission = new TestSubmissionOutcome(
				session.sendMessage([ContentBlock("text", "queued")], "queued"));
		connection.takeRequest(resumeId is null ? "thread/start" : "thread/resume");

		if (killed)
			server.kill();
		connection.disconnect("while setup is pending", DisconnectType.graceful);
		drainNextTicks();
		assert(exits.length == 0);
		assert(session.startupFailure == (killed ? null : error), session.startupFailure);
		if (queueSubmission)
		{
			assert(submission.acceptedCount == 0 && submission.rejectedCount == (killed ? 0 : 1));
			if (!killed)
				assert(submission.rejectionMessage == error);
		}

		server.confirmedExit(143);
		drainNextTicksAndDueTimers();
		server.confirmedExit(74);
		drainNextTicksAndDueTimers();
		assert(exits == [143] && !session.alive);
		if (queueSubmission)
			assert(submission.acceptedCount == 0 && submission.rejectedCount == 1
				&& submission.rejectionMessage == (killed
					? "Codex app-server exited before accepting message submission" : error));
		assert(connection.sentMessages.length == 0);
	}
}

version (unittest) private void checkPooledCodexCloseOnHeldResult(string method, bool responseFirst)
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder(method);
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto operationTid = test.server.reserveOperationRouteTid();
	auto operation = agent.makeSession(test.server, operationTid, SessionConfig.init,
		RouteOwnerKind.forkOperation);
	SessionThreadStartResult started;
	started.thread.id = "echo-order-operation";
	started.model = "model";
	operation.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
	test.observeTurn(() { test.session.end(EndMode.finishTurn); });
	test.submit("B");
	assert(test.connection.sentMessages.length == 0);
	drainNextTicks(); // The browser request and completion can be in separate reads.
	assert(test.connection.sentMessages.length == 0);
	if (responseFirst)
	{
		test.connection.respond(test.request, test.success());
		onNextTick(socketManager, {
			test.echo();
			test.complete();
		});
	}
	else
	{
		test.echo();
		test.complete();
		test.connection.respond(test.request, test.success());
	}
	drainNextTicks();
	test.connection.receiveThreadClosed("echo-order");
	drainNextTicks();
	assert(!test.server.dead);
	assert(!test.connection.sentMessages.canFind!(msg => msg.canFind(`"method":"turn/start"`)),
		"Follow-up escaped before result sink closed the session: " ~ toJson(test.connection.sentMessages));
	assert(test.rejections.length == 1, toJson(test.rejections));
	assert(test.order == ["accepted", "user_message", "result", "exit"], toJson(test.order));
}

unittest // Closing on a held result rejects a follow-up in a pooled start.
{
	checkPooledCodexCloseOnHeldResult("turn/start", false);
}

unittest // A start reply before completion still leaves the held result ahead of the follow-up.
{
	checkPooledCodexCloseOnHeldResult("turn/start", true);
}

unittest // Closing on a held result rejects a follow-up submitted during a steer.
{
	checkPooledCodexCloseOnHeldResult("active-start", false);
}

unittest // A follow-up steers the running turn after the earlier echo is delivered.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder("active-start");
	test.session.onOutput = (TranslatedEvent event) {
		if (event.translated.canFind(`"item_type":"user_message"`))
		{
			assert(test.connection.sentMessages.length == 0, toJson(test.connection.sentMessages));
			test.order ~= "user_message";
		}
	};
	test.echo();
	test.submit("B");
	test.connection.respond(test.request, test.success());
	drainNextTicks();

	assert(test.order == ["accepted", "user_message"], toJson(test.order));
	assert(test.connection.sentMessages.length == 1, toJson(test.connection.sentMessages));
	auto followUp = test.connection.takeRequest!TurnStartParams("turn/start", "B");
	assert(jsonParse!TurnStartParams(followUp.params.toJson()).clientUserMessageId == "B");
}

unittest // A completed turn delivers its result before the follow-up starts a new turn.
{
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder("active-start");
	test.observeTurn(() {
		assert(!test.connection.sentMessages.canFind!(msg =>
			msg.canFind(`"method":"turn/start"`)),
			toJson(test.connection.sentMessages));
	});
	test.echo();
	test.submit("B");
	test.complete();
	test.connection.respond(test.request, test.success());
	drainNextTicks();

	assert(test.order == ["accepted", "user_message", "result"], toJson(test.order));
	assert(test.connection.sentMessages.length == 1, toJson(test.connection.sentMessages));
	test.connection.takeRequest!TurnStartParams("turn/start", "B");
}

@("Codex session termination signals the pooled server once")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import cydo.agent.process : SignalLogger;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c",
		"trap 'exit 42' TERM; echo ready >&2; while IFS= read -r line; do :; done; exit 4"]));
	auto agent = new CodexAgent;
	agent.serverPool["test"] = server;
	auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	server.registerSessionByTid(1, session.asRouteTarget());
	readyCodexSessionForTest(session);
	AgentSession route = session;
	auto guard = HangGuard("pooled Codex server exit after termination", { server.kill(); });
	scope (exit) guard.cancel();
	int[] exits;
	route.onExit = (int status) {
		guard.cancel();
		exits ~= status;
	};
	route.onStderr = (string line) {
		assert(line == "ready");
		route.end(EndMode.terminate);
		agent.shutdownAllServers(EndMode.terminate);
	};
	server.startProcess(null);
	socketManager.loop();
	guard.assertNotFired();
	assert(signalLog.outbound.length > 0);
	foreach (message; signalLog.outbound)
		assert(jsonParse!JsonRpcRequest(message).method != "thread/unsubscribe",
			"Codex termination sent thread/unsubscribe");
	assert(exits == [42] && signalLog.signals.length == 1);
}

@("Retiring Codex fork-source server still receives one shutdown SIGTERM")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import cydo.agent.process : SignalLogger;
	import cydo.foundation.testing : TestDir;
	import std.file : readText;
	import std.logger.core : stdThreadLocalLog;
	import std.path : buildPath;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	auto scratch = TestDir("codex-fork-terminate");
	auto marker = buildPath(scratch.path, "signal");
	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c",
		`trap 'echo TERM > "$1"; exit 42' TERM; echo ready >&2; while :; do :; done`,
		"fork-source", marker]));
	auto agent = new CodexAgent;
	agent.serverPool["test"] = server;
	server.onShutdown_ = { agent.serverPool.remove("test"); };
	auto tid = server.reserveOperationRouteTid();
	auto session = makeCodexSessionForTest(server, tid, SessionConfig.init, "SYSTEM");
	auto owner = new CodexForkSourceOwner(session, "test-thread");
	owner.routeReady.ignoreResult();
	server.registerOperationSessionByTid(tid, session.asRouteTarget());
	readyCodexSessionForTest(session);

	auto guard = HangGuard("retired Codex fork-source server exit after termination", { server.kill(); });
	scope (exit) guard.cancel();
	int closed;
	owner.onClosed = {
			guard.cancel();
		++closed;
	};
	session.onStderr = (string line) {
		assert(line == "ready");
		server.shutdown();
		assert(server.state == AppServerProcess.State.retiring && server.canKill);
		assert("test" !in agent.serverPool);
		owner.closeStdin(EndMode.terminate);
		owner.closeStdin(EndMode.terminate);
	};
	server.startProcess(null);
	socketManager.loop();
	guard.assertNotFired();
	assert(closed == 1);
	assert(signalLog.signals.length == 1 && readText(marker) == "TERM\n");
}

version (linux) unittest
{
	import core.stdc.errno : ENOENT;

	enum executable = "/nonexistent/codex";
	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], [executable]));
	auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	server.registerSessionByTid(1, session.asRouteTarget());
	AgentSession agentSession = session;
	int exits;
	Nullable!ExecFailure failureAtExit;
	agentSession.onExit = (int) {
		++exits;
		failureAtExit = agentSession.execFailure;
	};
	server.startProcess(null);
	socketManager.loop();

	assert(exits == 1);
	assert(!failureAtExit.isNull && failureAtExit.get == ExecFailure(executable, ENOENT));
}

@("an unattached Codex route reports an exit as startup failure unless it is closing")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import std.algorithm : canFind;

	foreach (closing; [false, true])
	{
		void delegate(int) confirmedExit;
		auto session = makeUnattachedCodexSessionForTest(1, SessionConfig.init, confirmedExit);
		string[] startupFailures;
		session.onExit = (int status) { startupFailures ~= session.startupFailure; };
		if (closing)
		{
			session.startThread("thread/start", "{}", null, "/work");
			session.end(EndMode.finishTurn);
			assert(startupFailures.length == 0, "Close must await the outstanding startup");
		}

		confirmedExit(143);
		drainNextTicksAndDueTimers();
		assert(startupFailures.length == 1);
		if (closing)
			assert(startupFailures[0].length == 0);
		else
			assert(startupFailures[0].canFind("143"));
	}
}

version (linux) unittest
{
	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["/bin/cat"]));
	auto closing = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	server.registerSessionByTid(1, closing.asRouteTarget());
	auto operationTid = server.reserveOperationRouteTid();
	auto remaining = makeCodexSessionForTest(server, operationTid, SessionConfig.init, "SYSTEM");
	server.registerOperationSessionByTid(operationTid, remaining.asRouteTarget());
	server.startProcess(null);

	AgentSession session = closing;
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
	session.end(EndMode.finishTurn);
	assert(exits == [0]);
}

unittest
{
	import cydo.protocol : ItemStartedEvent;
	@JSONPartial struct EventType { string type; }
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	foreach (reply; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto owner = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
		auto session = agent.makeSession(owner, 1, SessionConfig.init, RouteOwnerKind.task);
		session.onLiveTurn = (string id) {};
		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
		int echoes;
		session.onOutput = (TranslatedEvent event) {
			if (jsonParse!EventType(event.translated).type == "item/started")
			{
				auto item = jsonParse!ItemStartedEvent(event.translated);
				assert(item.item_type == "user_message" && item.correlation_id == "prompt");
				++echoes;
			}
		};
		auto submitted = new TestSubmissionOutcome(
			session.sendMessage([ContentBlock("text", "prompt")], "prompt"));
		auto request = connection.takeRequest("turn/start");
		session.kill();
		drainNextTicksAndDueTimers();
		assert(submitted.acceptedCount == 0 && submitted.rejectedCount == 0);
		connection.receiveNotification(`{"method":"item/started","params":{"threadId":"thread","turnId":"started","item":{"id":"echo","type":"userMessage","clientId":"prompt","content":[{"type":"text","text":"prompt"}]}}}`);
		if (reply)
		{
			JsonRpcResponse response;
			response.result = jsonParse!SO(`{"turn":{"id":"started"}}`);
			connection.respond(request, response);
			drainNextTicksAndDueTimers();
		}
		owner.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(submitted.acceptedCount == 1 && submitted.rejectedCount == 0);
		assert(echoes == 1);
	}
}

version (unittest) package(cydo) void deliverCodexUserEchoForTest(CodexSession session, string text, string turnId = "started")
{
	auto params = jsonParse!ItemStartedParams(
		`{"threadId":` ~ toJson(session.threadId) ~ `,"turnId":` ~ toJson(turnId)
		~ `,"item":{"id":"echo","type":"userMessage","content":[{"type":"text","text":`
		~ toJson(text) ~ `}]}}`);
	params.item.clientId = session.expectedEchoMessages_[0].wireId;
	session.server.makeRouter().dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ toJson(params) ~ "}")).ignoreResult();
}

@("Ready Codex transport retirement notifies every route before confirmed exit")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto agent = new CodexAgent;
	string[][2] endings;
	int[][2] exits;

	size_t sharedKills;
	void registerRoute(int tid, RouteOwnerKind kind, size_t index, string threadId)
	{
		auto session = agent.makeSession(server, tid, SessionConfig.init, kind);
		SessionThreadStartResult started;
		started.thread.id = threadId;
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
		session.onEnding = (EndingCause cause, string reason) { endings[index] ~= reason; };
		session.onExit = (int status) { exits[index] ~= status; };
		session.onSharedKill = { ++sharedKills; };
	}
	registerRoute(1, RouteOwnerKind.task, 0, "first");
	registerRoute(server.reserveOperationRouteTid(), RouteOwnerKind.forkOperation, 1, "operation");
	connection.peerDisconnected("stdout EOF");
	drainNextTicksAndDueTimers();

	enum reason = "lost contact with the Codex app-server: stdout EOF";
	assert(server.state == AppServerProcess.State.retiring);
	assert(endings[0] == [reason] && endings[1] == [reason]);
	assert(exits[0].length == 0 && exits[1].length == 0);

	server.confirmedExit(42);
	auto effective = server.kill();
	assert(!server.canKill && !effective && !server.killed && sharedKills == 0);
	drainNextTicksAndDueTimers();
	assert(exits[0] == [42] && exits[1] == [42]);
	assert(endings[0] == [reason] && endings[1] == [reason]);
}

@("Codex Kill is available throughout owner startup and retirement and exits the task and operation routes")
unittest
{
	import core.sys.posix.signal : SIGKILL;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (initializing; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto owner = makeTestAppServerProcess(connection, initializing);
		assert(owner.state == (initializing ? AppServerProcess.State.initializing
			: AppServerProcess.State.ready));
		auto agent = new CodexAgent;
		auto first = agent.makeSession(owner, 12, SessionConfig.init, RouteOwnerKind.task);
		assert(first.canKill && first.killScope == "SIGKILL the Codex app-server for task #12");
		auto operation = agent.makeSession(owner, owner.reserveOperationRouteTid(),
			SessionConfig.init, RouteOwnerKind.forkOperation);

		int[] firstExits, operationExits;
		first.onExit = (int status) { firstExits ~= status; };
		operation.onExit = (int status) { operationExits ~= status; };
		first.kill();
		assert(owner.state == AppServerProcess.State.retiring);
		assert(first.canKill && operation.canKill);
		assert(firstExits.length == 0 && operationExits.length == 0);
		owner.confirmedExit(-SIGKILL);
		drainNextTicksAndDueTimers();
		assert(firstExits == [-SIGKILL] && operationExits == [-SIGKILL]);
		assert(!first.canKill && !operation.canKill);
	}
}

@("Codex Kill settles a queued owner and kills every route on a running owner")
unittest
{
	import core.sys.posix.signal : SIGKILL;
	import std.file : exists, write;
	import cydo.foundation.testing : drainNextTicksAndDueTimers, HangGuard;

	auto agent = new CodexAgent;
	auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/unused/codex-home"),
		executable: "/unused/codex",
		wrapper: ["sh", "-c", "exec cat >/dev/null"]).launch;
	auto owner = agent.getOrCreateServer("running", launch);
	auto first = agent.makeSession(owner, 1, SessionConfig.init, RouteOwnerKind.task);
	auto operation = agent.makeSession(owner, owner.reserveOperationRouteTid(),
		SessionConfig.init, RouteOwnerKind.forkOperation);
	auto scratch = TestDir("codex-queued-launch");
	auto artifact = buildPath(scratch.path, "queued-artifact");
	write(artifact, "");
	auto queuedLease = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "/unused/codex-home"),
		executable: "/unused/codex",
		wrapper: ["sh", "-c", "exec cat >/dev/null"], files: [artifact]);
	auto queuedLaunch = queuedLease.launch;
	auto queuedOwner = agent.getOrCreateServer("queued", queuedLaunch);
	auto queued = agent.makeSession(queuedOwner, 3, SessionConfig.init, RouteOwnerKind.task);
	auto queuedOperation = agent.makeSession(queuedOwner, queuedOwner.reserveOperationRouteTid(),
		SessionConfig.init, RouteOwnerKind.forkOperation);
	agent.beginSession(owner, first, 1, null, launch, SessionConfig.init);
	agent.beginSession(queuedOwner, queued, 3, null, queuedLaunch, SessionConfig.init);
	int[] firstExits, operationExits, queuedExits, queuedOperationExits;
	size_t queuedOperationKills;
	queuedOperation.onSharedKill = { ++queuedOperationKills; };
	queuedOperation.onExit = (int status) { queuedOperationExits ~= status; };
	first.onExit = (int status) { firstExits ~= status; };
	operation.onExit = (int status) { operationExits ~= status; };
	queued.onExit = (int status) { queuedExits ~= status; };
	EndingCause[] operationEndings;
	operation.onEnding = (EndingCause cause, string) { operationEndings ~= cause; };
	operation.onSharedKill = { assert(operation.inputClosed); };

	assert(queued.canKill && queuedOwner.pid == 0 && owner.pid > 0);
	queuedLease.release();
	assert(exists(artifact), "Queued owner must hold the launch before spawning");
	auto effective = queued.kill();
	assert(effective);
	drainNextTicksAndDueTimers();
	assert(queuedExits == [143] && !queued.alive && queued.startupFailure.length == 0);
	assert(queuedOperationExits == [143] && queuedOperationKills == 1);
	assert(!exists(artifact), "Cancelling the queued owner must release its launch");
	assert(queuedOwner.state == AppServerProcess.State.dead && "queued" !in agent.serverPool);
	assert(first.alive && operation.alive && firstExits.length == 0 && operationExits.length == 0);

	auto guard = HangGuard("Codex owner reap and route exits after Kill", { owner.kill(); });
	scope (exit) guard.cancel();
	first.onExit = (int status) {
			guard.cancel();
		firstExits ~= status;
	};
	first.kill();
	assert(operationEndings == [EndingCause.lost]);
	socketManager.loop();
	guard.assertNotFired();
	assert(firstExits == [-SIGKILL] && operationExits == [-SIGKILL]);
	assert(first.startupFailure.length == 0 && operation.startupFailure.length == 0);
	assert(owner.state == AppServerProcess.State.dead);
	assert(queuedOwner.pid == 0 && agent.appServerStartupGates.length == 0);
}

@("Codex reports the retiring startup owner once and waits for confirmed exit")
unittest
{
	import core.time : msecs;
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.uuid : randomUUID;

	foreach (queueFirst; [false, true])
	{
		auto scratch = TestDir("cx");
		auto home = scratch.path;
		auto release = buildPath(home, "release");
		AppServerProcess first, second;
		auto handshake = new FixtureExitHandshake("retired Codex startup owner and replacement exit", {
			first.kill();
			second.kill();
		});
		scope (exit) handshake.dispose();
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, home),
			executable: "/unused/codex",
			wrapper: ["sh", "-c", q"SCRIPT
cat >/dev/null
while ! test -f "$1"; do sleep 0.05; done
printf x > "$2"
SCRIPT", "codex-test", release, handshake.ackPath]).launch;
		auto agent = new CodexAgent;
		first = agent.getOrCreateServer("first", launch);
		auto firstSession = agent.makeSession(first, 1, SessionConfig.init, RouteOwnerKind.task);
		bool firstExited;
		firstSession.onExit = (int status) { firstExited = true; };
		assert(first.pid > 0 && first.state == AppServerProcess.State.initializing);
		auto notice = format!"Waiting for the previous Codex app-server for %s (pid %s) to exit"(home, first.pid);
		if (!queueFirst)
			first.shutdown();

		launch = testLaunchVariant(launch, ["sh", "-c", "echo started >&2; cat >/dev/null"]);
		second = agent.getOrCreateServer("second", launch);
		auto secondSession = agent.makeSession(second, 2, SessionConfig.init, RouteOwnerKind.task);
		string[] notices, stderrLines;
		secondSession.onExit = (int status) { handshake.observedExit(); };
		secondSession.onStartupWait = (string line) { notices ~= line; };
		secondSession.onStderr = (string line) {
			stderrLines ~= line;
			if (line == "started")
			{
				assert(firstExited);
				second.shutdown();
			}
		};
		if (queueFirst)
		{
			assert(notices.length == 0);
			first.shutdown();
		}
		assert(notices == [notice] && stderrLines.length == 0);
		assert(second.pid == 0 && !firstExited);
		setTimeout({
			assert(second.pid == 0 && !firstExited);
			write(release, "");
		}, 100.msecs);
		socketManager.loop();
		handshake.assertComplete();

		assert(firstExited && second.state == AppServerProcess.State.dead);
		assert(notices == [notice] && stderrLines == ["started"]);
	}
}

@("Codex owner writer loss evicts the pool entry and reap preserves the exit status")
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
	import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
	import std.file : exists, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("cx");
	auto previous = signal(SIGPIPE, SIG_IGN);
	scope (exit) signal(SIGPIPE, previous);
	foreach (reapFirst; [false, true])
	{
		auto root = scratch.sub(reapFirst ? "reap-first" : "writer-first");
		auto agent = new CodexAgent;
		auto termMarker = buildPath(root, reapFirst ? "reaped-term" : "original-term");
		auto release = buildPath(root, "release");
		auto releasePipe = buildPath(root, reapFirst ? "reap" : "writer");
		errnoEnforce(mkfifo(releasePipe.toStringz, S_IRUSR | S_IWUSR) == 0);
		auto releaseFd = open(releasePipe.toStringz, O_RDWR | O_CLOEXEC);
		errnoEnforce(releaseFd >= 0);
		scope (exit) if (releaseFd >= 0) close(releaseFd);
		AppServerProcess owner;
		auto handshake = new FixtureExitHandshake("Codex owner exit after reap or writer loss", {
			close(releaseFd);
			releaseFd = -1;
			owner.kill();
		});
		scope (exit) handshake.dispose();
		auto wrapper = ["env", "-u", "CODEX_API_KEY", "sh", "-c", q"SCRIPT
trap 'touch "$1"; exit 42' TERM
IFS= read -r initialize || exit 1
echo '{"jsonrpc":"2.0","id":1,"result":{}}'
IFS= read -r ready || exit 2
if test "$3" = reap; then
	exec 3< "$4" 4> "$5"
	(IFS= read -r release <&3 && test "$release" = x && printf x >&4) &
	exit 23
fi
exec 0<&-
echo "stdin closed" >&2
while ! test -f "$2"; do sleep 0.05; done
printf x > "$5" && exit 23
SCRIPT", "codex-test", termMarker, release, reapFirst ? "reap" : "writer", releasePipe, handshake.ackPath];
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, root),
			executable: "/unused/codex",
			wrapper: wrapper).launch;
		owner = agent.getOrCreateServer("test", launch);
		auto session = new CodexSession(owner, 1, SessionConfig.init, "SYSTEM");
		owner.registerSessionByTid(1, session.asRouteTarget());
		bool notifiedExit, notifiedNoKill;
		session.onPublishedStateChanged = {
			notifiedExit |= !session.alive;
			notifiedNoKill |= !session.canKill;
		};
		EndingCause[] endings;
		int[] exits;
		bool endedBeforeExit;
		session.onStderr = (string line) {
			if (handshake.fired())
				return;
			assert(line == "stdin closed");
			owner.sendRequest("detect/writer", "{}").ignoreResult();
		};
		session.onEnding = (EndingCause cause, string reason) {
			if (handshake.fired())
				return;
			endings ~= cause;
			assert(cause == (reapFirst ? EndingCause.exited : EndingCause.lost));
			assert(owner.dead && session.alive && session.inputClosed && exits.length == 0);
			assert(session.canKill == !reapFirst && "test" !in agent.serverPool);
			if (!reapFirst)
			{
				auto replacementWrapper = wrapper.dup;
				replacementWrapper[$ - 5] = buildPath(root, "replacement-term");
				auto replacementLaunch = testLaunchVariant(launch, replacementWrapper);
				auto replacement = agent.getOrCreateServer("test", replacementLaunch);
				assert(replacement !is owner);
				replacement.shutdown();
				write(release, "");
			}
			else
				errnoEnforce(posix.write(releaseFd, "x\n".ptr, 2) == 2);
		};
		session.onExit = (int status) {
			endedBeforeExit = endings.length == 1 && !session.alive;
			assert(notifiedExit && notifiedNoKill);
			exits ~= status;
			handshake.observedExit();
		};
		owner.onReady(() { owner.sendRequest("ready", "{}").ignoreResult(); },
			(Exception error) {
				if (!handshake.fired())
					assert(false, error.msg);
			});
		socketManager.loop();
		handshake.assertComplete();
		assert(endedBeforeExit && exits == [23]);
		assert(!exists(termMarker));
	}
}

version (unittest) private final class CodexApprovalFixture
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	static import cydo.foundation.testing;
	alias drain = cydo.foundation.testing.drainNextTicksAndDueTimers;

	TestCodexConnection connection;
	AppServerProcess server;
	CodexAgent agent;
	Promise!string[string] queuedPrompts;

	this(AppServerProcess owner = null)
	{
		connection = new TestCodexConnection;
		server = makeTestAppServerProcess(connection, false, owner);
		agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
	}

	CodexSession task(int tid, string thread, CodexApprovalPolicy policy = CodexApprovalPolicy.untrusted)
	{
		SessionConfig config;
		config.permissions.codexApprovalPolicy = policy;
		auto session = agent.makeSession(server, tid, config, RouteOwnerKind.task);
		session.onLiveTurn = (string) {};
		session.permissionPromptQueued = (string id) => (id in queuedPrompts) !is null;
		session.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
			assert(prompt.toolUseId !in queuedPrompts, prompt.toolUseId);
			auto answer = new Promise!string;
			queuedPrompts[prompt.toolUseId] = answer;
			return answer;
		};
		session.onToolPermissionRequestWithdrawn = (string id) {
			assert(queuedPrompts.remove(id), id);
		};
		SessionThreadStartResult started;
		started.thread.id = thread;
		started.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
		return session;
	}

	void request(int id, string thread, string item = "command", string kind = "command")
	{
		JsonRpcRequest request;
		request.id = SO.from(id);
		request.method = "item/commandExecution/requestApproval";
		request.params = SO.from(["threadId": thread, "turnId": "turn", "itemId": item,
			"kind": kind, "command": "printf x"]);
		connection.receive(toJson(request));
		drain();
	}

	void patch(int id, string thread)
	{
		JsonRpcRequest request;
		request.id = SO.from(id);
		request.method = "item/fileChange/requestApproval";
		request.params = SO.from(["threadId": thread, "turnId": "turn", "itemId": "patch"]);
		connection.receive(toJson(request));
		drain();
	}

	enum changes = `[{"path":"/work/fixture","kind":{"type":"add"},"diff":"fixture\n"}]`;
	void startPatch(string thread)
	{
		connection.receiveNotification(`{"method":"item/started","params":{"threadId":`
			~ toJson(thread) ~ `,"turnId":"turn","item":{"id":"patch","type":"fileChange","changes":`
			~ changes ~ `}}}`);
		drain();
	}

	void resolved(int id, string thread)
	{
		connection.receiveNotification(`{"method":"serverRequest/resolved","params":{"threadId":`
			~ toJson(thread) ~ `,"requestId":` ~ toJson(id) ~ "}}");
		drain();
	}

	void expectReply(int id, string decision)
	{
		expectReply(SO.from(id), decision);
	}

	void expectReply(SO id, string decision)
	{
		drain();
		assert(connection.sentMessages.length == 1, to!string(connection.sentMessages));
		auto response = jsonParse!JsonRpcResponse(connection.sentMessages[0]);
		connection.sentMessages = null;
		assert(response.id == id && !response.isError);
		assert(toJson(response.result) == toJson(ApprovalDecision(decision)));
	}
}

@("Codex sends its approval policy and user reviewer when opening a thread and starting a turn")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (policy, expected; [CodexApprovalPolicy.never: "never",
		CodexApprovalPolicy.untrusted: "untrusted", CodexApprovalPolicy.on_request: "on-request"])
	foreach (resume; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
		SessionConfig config;
		config.permissions.codexApprovalPolicy = policy;
		auto task = agent.makeSession(server, 1, config, RouteOwnerKind.task);
		task.onLiveTurn = (string) {};
		agent.beginSession(server, task, 1, resume ? "thread" : null, testLaunch().launch, config);
		drainNextTicksAndDueTimers();
		auto open = connection.takeRequest(resume ? "thread/resume" : "thread/start");
		assert(open.params["approvalPolicy"] == SO.from(expected));
		assert(open.params["approvalsReviewer"] == SO.from("user"));

		JsonRpcResponse opened;
		opened.result = jsonParse!SO(`{"thread":{"id":"thread"},"model":"model"}`);
		connection.respond(open, opened);
		drainNextTicksAndDueTimers();
		task.sendMessage([ContentBlock("text", "context")], resume ? "nonce" : null,
			isContextBootstrap: !resume).ignoreResult();
		drainNextTicksAndDueTimers();
		auto turn = connection.takeRequest!TurnStartParams("turn/start", "context");
		assert(turn.params["approvalPolicy"] == SO.from(expected));
		assert(turn.params["approvalsReviewer"] == SO.from("user"));
	}
}

@("Closed Codex app-server input suppresses the policy reply")
unittest
{
	final class ClosedInputServer : AppServerProcess
	{
		this() { super(); }
		override @property bool inputClosed() { return true; }
	}
	auto f = new CodexApprovalFixture(new ClosedInputServer);
	auto task = f.task(1, "task");
	assert(f.server.inputClosed && task.alive && !task.asRouteTarget().ending());
	int policyCalls;
	task.onPreToolUse = (ToolPermissionRequest tool) {
		++policyCalls;
		return ToolCallRuling(ToolCallDecision.allow);
	};
	f.request(37, "task");
	assert(policyCalls == 1 && !f.connection.sentMessages.length);
}

@("Malformed and duplicate Codex approval requests preserve the original queued prompt")
unittest
{
	import std.typecons : tuple;

	foreach (testCase; [
		tuple("", "task", "other", SO.init, "Invalid approval request ID"),
		tuple(`"id":"",`, "task", "other", SO.from(""), "Invalid approval request ID"),
		tuple(`"id":37,`, "task", "other", SO.init, "Duplicate approval request ID"),
		tuple(`"id":37,`, "wrong-thread", "other", SO.init, "Duplicate approval request ID"),
		tuple(`"id":38,`, "task", "command", SO.from(38), "Duplicate approval prompt ID: command:approval"),
	])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task");
		string[] diagnostics;
		task.onOutput((TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
				diagnostics ~= jsonParse!TaskDiagnosticEvent(event.translated).body;
		});
		int policyCalls;
		task.onPreToolUse = (ToolPermissionRequest tool) {
			++policyCalls;
			return ToolCallRuling(ToolCallDecision.ask);
		};

		f.request(37, "task", "command:approval");
		assert(f.connection.sentMessages.length == 0 && f.queuedPrompts.length == 1);
		auto first = f.queuedPrompts["command:approval"];

		f.connection.receive("{" ~ testCase[0] ~ `"method":"item/commandExecution/requestApproval",`
			~ `"params":{"threadId":` ~ toJson(testCase[1])
			~ `,"turnId":"turn","itemId":` ~ toJson(testCase[2])
			~ `,"approvalId":"approval","command":"printf y"}}`);
		f.drain();
		if (testCase[3])
			f.expectReply(testCase[3], "decline");
		else
			assert(f.connection.sentMessages.length == 0, to!string(f.connection.sentMessages));
		assert(diagnostics == [testCase[4]], to!string(diagnostics));
		assert(policyCalls == 1 && f.queuedPrompts.length == 1);
		assert(f.queuedPrompts["command:approval"] is first);

		assert(f.queuedPrompts.remove("command:approval"));
		first.fulfill(`{"behavior":"allow"}`);
		f.expectReply(37, "accept");
		f.resolved(37, "task");
		assert(f.connection.sentMessages.length == 0);
	}
}

@("Codex queues successor approval requests and their withdrawals in one stream")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (retireBeforeTick; [false, true])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task");
		task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
		ItemPermissionStage[] stages;
		task.onOutput = (TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "item/permission")
				stages ~= translatedEventAs!ItemPermissionEvent(event.translated).stage;
		};
		f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"task","turn":{"id":"carrier","rootTurnId":"carrier"}}}`);
		task.sendMessage([ContentBlock("text", "successor")], "successor").ignoreResult();
		auto request = f.connection.takeRequest("turn/start");
		f.connection.respond(request, TestCodexEchoOrder.success("turn"));
		f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"task","turn":{"id":"turn","rootTurnId":"turn"}}}`);
		f.request(37, "task");
		f.resolved(37, "task");
		f.startPatch("task");
		f.patch(38, "task");
		f.resolved(38, "task");
		assert(!stages.length && !f.queuedPrompts.length);

		f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"task","turn":{"id":"carrier","status":"completed"}}}`);
		if (retireBeforeTick)
		{
			f.server.confirmedExit(42);
			assert(f.server.state == AppServerProcess.State.retiring && !stages.length);
			drainNextTicks();
			assert(f.server.state == AppServerProcess.State.retiring);
		}
		else
			f.drain();
		assert(stages == [ItemPermissionStage.asked, ItemPermissionStage.withdrawn,
			ItemPermissionStage.asked, ItemPermissionStage.withdrawn]);
		assert(!f.queuedPrompts.length && !f.connection.sentMessages.length);
	}
}

@("Malformed Codex approval resolutions leave the queued prompt answerable")
unittest
{
	foreach (requestId; ["", `,"requestId":""`, `,"requestId":true`])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task");
		string[] diagnostics;
		task.onOutput((TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
				diagnostics ~= jsonParse!TaskDiagnosticEvent(event.translated).body;
		});
		task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
		f.request(37, "task");
		assert(f.connection.sentMessages.length == 0 && f.queuedPrompts.length == 1);
		auto first = f.queuedPrompts["command"];

		f.connection.receiveNotification(`{"method":"serverRequest/resolved","params":{"threadId":"task"`
			~ requestId ~ "}}");
		f.drain();
		assert(diagnostics == ["Invalid resolved approval request ID"], to!string(diagnostics));
		assert(f.connection.sentMessages.length == 0 && f.queuedPrompts.length == 1);
		assert(f.queuedPrompts["command"] is first);

		assert(f.queuedPrompts.remove("command"));
		first.fulfill(`{"behavior":"allow"}`);
		f.expectReply(37, "accept");
		f.resolved(37, "task");
	}
}

@("Codex command approvals obey a task policy's immediate ruling")
unittest
{
	auto f = new CodexApprovalFixture;
	auto task = f.task(1, "task");
	foreach (ruling, expected; [ToolCallDecision.allow: "accept", ToolCallDecision.deny: "decline"])
	{
		task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ruling);
		f.request(37, "task");
		f.expectReply(37, expected);
	}
}

@("Codex prompts carry command input and respect the workflow decision")
unittest
{
	import cydo.protocol : ItemPermissionEvent, ItemPermissionStage;

	foreach (dangerous; [false, true])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task", dangerous ? CodexApprovalPolicy.on_request : CodexApprovalPolicy.untrusted);
		auto answer = new Promise!string;
		PermissionPrompt[] prompts;
		ItemPermissionStage[] stages;
		task.onOutput((TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "item/permission")
			{
				auto stage = jsonParse!ItemPermissionEvent(event.translated);
				assert(stage.item_id == "command");
				stages ~= stage.stage;
			}
		});
		task.onPreToolUse = (ToolPermissionRequest tool) {
			assert(tool.dangerous == dangerous);
			return ToolCallRuling(ToolCallDecision.ask);
		};
		task.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
			assert(escalation == PermissionEscalation.policyAsk);
			prompts ~= prompt;
			return answer;
		};
		f.request(37, "task");
		assert(f.connection.sentMessages.length == 0 && prompts.length == 1);
		assert(prompts[0].toolUseId == "command" && prompts[0].toolName == "commandExecution");
		assert(prompts[0].input.json == `{"command":"printf x"}`, prompts[0].input.json);
		assert(stages == [ItemPermissionStage.asked]);
		answer.fulfill(dangerous ? `{"behavior":"deny"}` : `{"behavior":"allow"}`);
		f.expectReply(37, dangerous ? "decline" : "accept");
		f.resolved(37, "task");
		assert(stages == [ItemPermissionStage.asked, ItemPermissionStage.answered, ItemPermissionStage.accepted]);
	}
}

@("Codex forwards workflow session approval to the app-server")
unittest
{
	auto f = new CodexApprovalFixture;
	auto task = f.task(1, "task");
	auto answer = new Promise!string;
	task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
	task.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
		assert(prompt.allowForSession && !prompt.denyReason);
		return answer;
	};
	f.request(37, "task");
	answer.fulfill(`{"behavior":"allow","updatedInput":{"command":"printf x"},"forSession":true}`);
	f.expectReply(37, "acceptForSession");
}

@("Codex patch prompts use the started item's changes and reject missing items")
unittest
{
	auto f = new CodexApprovalFixture;
	auto task = f.task(1, "task");
	TaskDiagnosticEvent[] diagnostics;
	task.onOutput((TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
			diagnostics ~= jsonParse!TaskDiagnosticEvent(event.translated);
	});
	f.patch(36, "task");
	f.expectReply(36, "decline");
	assert(diagnostics.length == 1 && diagnostics[0].body == "File approval refers to an unknown item: patch");

	f.request(37, "task", "command", "writeStdin");
	f.expectReply(37, "decline");
	assert(diagnostics.length == 2 && diagnostics[1].body == "Unsupported command approval kind: writeStdin");

	auto answer = new Promise!string;
	task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
	task.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
		assert(prompt.toolUseId == "patch" && prompt.toolName == "fileChange");
		assert(prompt.input.json is task.activeItems_["patch"].input.json);
		assert(jsonParse!SO(prompt.input.json)["changes"] == jsonParse!SO(f.changes));
		answer.fulfill(`{"behavior":"allow"}`);
		return answer;
	};
	f.startPatch("task");
	f.patch(38, "task");
	f.expectReply(38, "accept");
}

@("Codex withdraws a pending approval when Codex settles it or the route ends")
unittest
{
	import cydo.protocol : ItemPermissionEvent, ItemPermissionStage;

	foreach (cause; ["resolved", "ending", "input closed"])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task");
		string[] withdrawals;
		ItemPermissionStage[] stages;
		task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
		task.onToolPermissionRequestWithdrawn = (string id) {
			assert(f.queuedPrompts.remove(id), id);
			withdrawals ~= id;
		};
		task.onOutput((TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "item/permission")
				stages ~= jsonParse!ItemPermissionEvent(event.translated).stage;
		});
		f.request(37, "task");
		assert(f.connection.sentMessages.length == 0);
		auto answer = f.queuedPrompts["command"];
		switch (cause)
		{
		case "resolved":
			f.resolved(37, "task");
			break;
		case "ending":
			task.beginEnding(EndingCause.requested, "fixture ending");
			f.expectReply(37, "decline");
			break;
		case "input closed":
			task.asRouteTarget().onInputClosed();
			break;
		default:
			assert(false);
		}
		assert(withdrawals == ["command"]);
		assert(stages == [ItemPermissionStage.asked, ItemPermissionStage.withdrawn]);
		answer.fulfill(`{"behavior":"allow"}`);
		f.drain();
		assert(f.connection.sentMessages.length == 0);
	}
}

@("A Codex approval decision settles only its own request")
unittest
{
	// One task route per app-server makes cross-task isolation structural.
	foreach (withdrawFirst; [false, true])
	{
		auto f = new CodexApprovalFixture;
		auto task = f.task(1, "task");
		auto answerA = new Promise!string;
		auto answerB = new Promise!string;
		string[] withdrawals;
		task.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
		task.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
			assert(prompt.toolUseId == "a" || prompt.toolUseId == "b");
			return prompt.toolUseId == "a" ? answerA : answerB;
		};
		task.onToolPermissionRequestWithdrawn = (string id) { withdrawals ~= id; };
		f.request(37, "task", "a");
		f.request(38, "task", "b");
		assert(f.connection.sentMessages.length == 0);

		if (withdrawFirst)
		{
			f.resolved(37, "task");
			assert(withdrawals == ["a"]);
			answerA.fulfill(`{"behavior":"allow"}`);
			f.drain();
			assert(f.connection.sentMessages.length == 0);
		}
		else
		{
			answerA.fulfill(`{"behavior":"allow"}`);
			f.expectReply(37, "accept");
			f.resolved(37, "task");
			assert(withdrawals.length == 0);
		}
		answerB.fulfill(`{"behavior":"deny"}`);
		f.expectReply(38, "decline");
	}
}

version (unittest) private void checkChildApprovalOnServerEnding(bool inputClose)
{
	auto f = new CodexApprovalFixture;
	auto root = f.task(1, "root");
	auto child = cast(CodexSession) root.attachResource(
		ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	auto answer = new Promise!string;
	int prompts, withdrawals, exits;
	child.permissionPromptQueued = (string) => prompts > withdrawals;
	child.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.ask);
	child.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation escalation) {
		assert(prompt.toolUseId == "command");
		++prompts;
		return answer;
	};
	child.onToolPermissionRequestWithdrawn = (string id) {
		assert(id == "command");
		++withdrawals;
	};
	child.onExit = (int) { ++exits; };
	f.request(37, "child");
	assert(prompts == 1 && withdrawals == 0 && f.connection.sentMessages.length == 0);

	if (inputClose)
		f.server.notifyInputClosed();
	else
		f.server.shutdown();
	f.drain();
	assert(withdrawals == 1 && exits == 0 && child.alive);
	assert(f.connection.sentMessages.length == 0);

	answer.fulfill(`{"behavior":"allow"}`);
	f.server.confirmedExit(0);
	f.drain();
	assert(withdrawals == 1 && exits == 1 && f.connection.sentMessages.length == 0);
}

@("Codex withdraws a native child approval on server input close before exit")
unittest
{
	checkChildApprovalOnServerEnding(true);
}

@("Codex withdraws a native child approval on process-wide ending before exit")
unittest
{
	checkChildApprovalOnServerEnding(false);
}

@("Codex declines approvals from unknown and detached ordinary threads")
unittest
{
	auto f = new CodexApprovalFixture;
	auto detached = f.task(1, "detached");
	auto reservation = f.server.reserveOperationRouteTid();
	scope (exit) f.server.cancelOperationRouteReservation(reservation);
	detached.end(EndMode.finishTurn);
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	f.connection.respond(f.connection.takeRequest("thread/unsubscribe"), unsubscribed);
	f.drain();
	f.connection.receiveThreadClosed("detached");
	f.drain();
	assert(!detached.alive && !f.server.dead);
	auto live = f.task(1, "live");
	live.onPreToolUse = (ToolPermissionRequest tool) => ToolCallRuling(ToolCallDecision.allow);

	foreach (thread; ["detached", "unknown"])
	{
		f.request(37, thread);
		f.expectReply(37, "decline");
	}
	f.request(38, "live");
	f.expectReply(38, "accept");
}

@("The live Codex owner decides approvals for a native child without a route")
unittest
{
	auto f = new CodexApprovalFixture;
	auto root = f.task(1, "root");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"root","turn":{"id":"root-turn","rootTurnId":"root-turn"}}}`);
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"turn","rootTurnId":"root-turn"}}}`);
	int calls;
	foreach (ruling, expected; [ToolCallDecision.allow: "accept", ToolCallDecision.deny: "decline",
		ToolCallDecision.ask: "decline"])
	{
		root.onPreToolUse = (ToolPermissionRequest tool) {
			++calls;
			return ToolCallRuling(ruling);
		};
		f.request(37, "child");
		f.expectReply(37, expected);
	}
	assert(calls == 3);

	root.beginEnding(EndingCause.requested, "fixture ending");
	f.request(38, "child");
	f.expectReply(38, "decline");
	assert(calls == 3);
}

@("A detached native Codex child still uses its live owner's approval policy")
unittest
{
	auto f = new CodexApprovalFixture;
	auto root = f.task(1, "root");
	auto child = cast(CodexSession) root.attachResource(
		ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	assert(child !is null && f.server.hasThreadRouteForTest("child"));
	child.onLiveTurn = (string) {};
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"root","turn":{"id":"root-turn","rootTurnId":"root-turn"}}}`);
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"turn","rootTurnId":"root-turn"}}}`);

	child.end(EndMode.finishTurn);
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	f.connection.respond(f.connection.takeRequest("thread/unsubscribe"), unsubscribed);
	f.drain();
	f.connection.receiveThreadClosed("child");
	f.drain();
	assert(!child.alive && !f.server.hasThreadRouteForTest("child"));
	assert(root.alive && !root.inputClosed);

	int calls;
	root.onPreToolUse = (ToolPermissionRequest tool) {
		++calls;
		return ToolCallRuling(ToolCallDecision.allow);
	};
	f.request(37, "child");
	f.expectReply(37, "accept");
	assert(calls == 1 && f.queuedPrompts.length == 0);
}

@("Codex uses an attached child's patch input and declines a route-less patch")
unittest
{
	auto f = new CodexApprovalFixture;
	auto root = f.task(1, "root");
	auto child = cast(CodexSession) root.attachResource(
		ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "attached"), title: "Child"));
	assert(child !is null);
	child.onLiveTurn = (string) {};
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"root","turn":{"id":"root-turn","rootTurnId":"root-turn"}}}`);
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"attached","turn":{"id":"turn","rootTurnId":"root-turn"}}}`);
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"unattached","turn":{"id":"other-turn","rootTurnId":"root-turn"}}}`);
	f.startPatch("attached");

	int calls;
	TaskDiagnosticEvent[] diagnostics;
	root.onOutput((TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
			diagnostics ~= jsonParse!TaskDiagnosticEvent(event.translated);
	});
	child.onPreToolUse = (ToolPermissionRequest tool) {
		assert(tool.toolName == "fileChange" && tool.toolUseId == "patch");
		assert(jsonParse!SO(tool.input.json)["changes"] == jsonParse!SO(f.changes));
		++calls;
		return ToolCallRuling(ToolCallDecision.allow);
	};
	child.permissionPromptQueued = (string) => false;
	f.patch(37, "attached");
	f.expectReply(37, "accept");
	assert(calls == 1 && diagnostics.length == 0);

	f.patch(38, "unattached");
	f.expectReply(38, "decline");
	assert(calls == 1 && diagnostics.length == 1);
	assert(diagnostics[0].body == "File approval refers to an unknown item: patch");
}

@("A retired Codex owner outside the pool still delays shutdown until its child exits")
unittest
{
	import cydo.foundation.testing : FixtureExitHandshake;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.process : closeAgentProcesses, withAgentProcessRegistryForTest;

	auto scratch = TestDir("cx");
	auto root = scratch.path;
	auto release = buildPath(root, "release");
	withAgentProcessRegistryForTest({
		AppServerProcess owner;
		auto handshake = new FixtureExitHandshake("retired Codex child exit and process registry drain",
			{ owner.kill(); });
		scope (exit) handshake.dispose();
		auto agent = new CodexAgent;
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, root),
			executable: "/unused/codex",
			wrapper: ["env", "-u", "CODEX_API_KEY", "sh", "-c", q"SCRIPT
IFS= read -r initialize || exit 1
echo '{"jsonrpc":"2.0","id":1,"result":{}}'
while IFS= read -r request; do :; done
while ! test -f "$1"; do sleep 0.02; done
printf x > "$2"
SCRIPT", "shutdown-codex", release, handshake.ackPath]).launch;
		owner = agent.getOrCreateServer("test", launch);
		bool drained;
		owner.onReady({
			owner.shutdown();
			assert("test" !in agent.serverPool && owner.state == AppServerProcess.State.retiring);
			agent.shutdownAllServers();
			closeAgentProcesses().then({
				drained = true;
				handshake.observedExit();
			});
			onNextTick(socketManager, {
				assert(!drained);
				write(release, "");
			});
		}, (Exception error) {
				if (!handshake.fired())
					assert(false, error.msg);
			});
		socketManager.loop();
		handshake.assertComplete();
		assert(drained && owner.state == AppServerProcess.State.dead);
	});
}

@("Codex turn starts carry the selected model and omit unset effort")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionMetadataEvent;
	import std.algorithm : canFind;
	import std.json : parseJSON;

	auto test = new TestCodexEchoOrder;
	auto first = test.request.params.toJson();
	assert(jsonParse!TurnStartParams(first).model == "model", first);
	assert("effort" !in parseJSON(first).object, first);
	test.echo();
	test.respondThenComplete();
	drainNextTicks();

	@JSONPartial static struct EventProbe { string type; }
	string[] models, sources;
	test.session.onOutput = (TranslatedEvent event) {
		if (jsonParse!EventProbe(event.translated).type == "session/metadata")
		{
			models ~= jsonParse!SessionMetadataEvent(event.translated).model;
			sources ~= event.raw;
		}
	};
	bool fulfilled;
	test.session.setModel(ModelChange(Nullable!string("model"), Nullable!string("")))
		.then((ModelSpec) { fulfilled = true; }).ignoreResult();
	drainNextTicks();
	assert(fulfilled && models.length == 0 && test.session.currentEffort == "");

	fulfilled = false;
	test.session.setModel(ModelChange(effort: Nullable!string("high")))
		.then((ModelSpec) { fulfilled = true; }).ignoreResult();
	drainNextTicks();
	assert(fulfilled && models.length == 0);
	fulfilled = false;
	test.session.setModel(ModelChange(Nullable!string("live-model"), Nullable!string("low")))
		.then((ModelSpec) { fulfilled = true; }).ignoreResult();
	drainNextTicks();
	assert(fulfilled && models == ["live-model"]);
	assert(jsonParse!ModelChange(sources[0]) == ModelChange(Nullable!string("live-model"), Nullable!string("low")));

	string rejection;
	test.session.setModel(ModelChange(effort: Nullable!string("")))
		.then((ModelSpec) { assert(false, "Clearing effort should have rejected"); },
			(Exception e) { rejection = e.msg; }).ignoreResult();
	drainNextTicks();
	assert(rejection.canFind("End the task to clear it."), rejection);
	assert(models == ["live-model"] && test.session.currentEffort == "low");

	fulfilled = false;
	test.session.setModel(ModelChange(model: Nullable!string("model-only")))
		.then((ModelSpec) { fulfilled = true; }).ignoreResult();
	drainNextTicks();
	assert(fulfilled && models == ["live-model", "model-only"]);
	assert(jsonParse!ModelChange(sources[1]) == ModelChange(model: Nullable!string("model-only")));
	test.submit("next");
	auto request = test.connection.takeRequest!TurnStartParams("turn/start", "next");
	auto params = jsonParse!TurnStartParams(request.params.toJson());
	assert(params.model == "model-only" && params.effort == "low");
}

@("Codex effort-only switches retain the reported launch model")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("turn/start", true, "gpt-6.2-sol");
	auto baseline = jsonParse!TurnStartParams(test.request.params.toJson());
	assert(baseline.model == "gpt-6.2-sol");
	test.echo();
	test.respondThenComplete();
	drainNextTicks();

	auto next = ModelChange(effort: Nullable!string("low"));
	bool accepted;
	test.session.setModel(next).then((ModelSpec) { accepted = true; }).ignoreResult();
	drainNextTicks();
	assert(accepted);
	test.submit("next");
	auto request = test.connection.takeRequest!TurnStartParams("turn/start", "next");
	auto params = jsonParse!TurnStartParams(request.params.toJson());
	assert(params.model == baseline.model && params.effort == "low");
}

@("Codex equates an implicit profile model only on fresh opening")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	foreach (resume; [null, "thread"])
	{
		auto server = makeTestAppServerProcess(new TestCodexConnection);
		auto session = (new CodexAgent).makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		SessionThreadStartResult started;
		started.thread.id = "thread";
		started.model = "gpt-6.2-sol";
		session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), resume, "/work");
		drainNextTicks();

		auto profile = ModelSpec(ModelSpecFields(started.model, ""));
		assert(session.satisfies(profile, session.runningModel()) == (resume is null));
		assert(session.satisfies(ModelSpec.init, profile) == (resume is null));
		assert(!session.satisfies(ModelSpec(ModelSpecFields(started.model, "low")), session.runningModel()));
	}
}

@("Codex empty live model reset uses the attachment default, profile or catalog")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionMetadataEvent, translatedEventHead;
	import std.json : parseJSON;

	void exercise(bool launchWithoutModel, string config, string catalog,
		string expectedModel, string expectedError = null)
	{
		auto test = new TestCodexEchoOrder("turn/start", true, "gpt-6.2-sol", launchWithoutModel);
		test.echo();
		test.respondThenComplete();
		drainNextTicks();

		test.session.setModel(ModelChange(model: Nullable!string("gpt-5.6-luna"))).ignoreResult();
		string[] models, sources;
		test.session.onOutput = (TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "session/metadata")
			{
				models ~= jsonParse!SessionMetadataEvent(event.translated).model;
				sources ~= event.raw;
			}
		};

		bool accepted;
		string error;
		test.session.setModel(ModelChange(model: Nullable!string("")))
			.then((ModelSpec) { accepted = true; }, (Exception e) { error = e.msg; }).ignoreResult();
		drainNextTicks();
		if (launchWithoutModel)
			assert(test.connection.sentMessages.length == 0);
		else
		{
			assert(!accepted && error is null);
			auto read = test.connection.takeRequest("config/read");
			assert(read.params.toJson() == `{"cwd":"/work"}`);
			test.submit("live reset");
			assert(test.connection.sentMessages.length == 0);
			JsonRpcResponse reply;
			reply.result = jsonParse!SO(config);
			test.connection.respond(read, reply);
			drainNextTicks();
			if (catalog !is null)
			{
				assert(!accepted && error is null);
				auto list = test.connection.takeRequest("model/list");
				reply.result = jsonParse!SO(catalog);
				test.connection.respond(list, reply);
				drainNextTicks();
			}
		}

		assert(accepted == (expectedError is null) && error == expectedError, error);
		assert(models == (accepted ? [expectedModel] : []));
		if (accepted)
		{
			auto concrete = ModelSpec(ModelSpecFields(expectedModel, ""));
			assert(test.session.satisfies(concrete, test.session.runningModel()));
			if (launchWithoutModel)
				assert(parseJSON(sources[0])["result"]["model"].str == expectedModel);
			else
				assert(parseJSON(sources[0])["result"] == parseJSON(catalog is null ? config : catalog));
		}
		if (launchWithoutModel)
			test.submit("live reset");
		auto request = test.connection.takeRequest!TurnStartParams("turn/start", "live reset");
		assert(jsonParse!TurnStartParams(request.params.toJson()).model == expectedModel);
	}

	enum noConfig = `{"config":{"model":null}}`;
	exercise(true, null, null, "gpt-6.2-sol");
	exercise(false, `{"config":{"model":"gpt-5.6-terra"}}`, null, "gpt-5.6-terra");
	exercise(false, noConfig, `{"data":[{"model":"gpt-6.2-sol","isDefault":true}]}`,
		"gpt-6.2-sol");
	exercise(false, noConfig, `{"data":[{"model":"gpt-6.2-sol","isDefault":false}]}`,
		"gpt-5.6-luna", "Codex did not report a default model");
	exercise(false, noConfig, `{"data":[{"model":"gpt-6.2-sol","isDefault":true},`
		~ `{"model":"gpt-5.6-terra","isDefault":true}]}`,
		"gpt-5.6-luna", "Codex reported more than one default model");
}

@("Codex publishes thread init before a model change on startup readiness")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionInitEvent, SessionMetadataEvent, translatedEventHead;

	foreach (method; ["thread/start", "thread/resume"])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		string[] events;
		string[] models;
		session.onOutput = (event) {
			auto type = translatedEventHead(event.translated).type;
			events ~= type;
			if (type == "session/init")
				models ~= jsonParse!SessionInitEvent(event.translated).model;
			else if (type == "session/metadata")
				models ~= jsonParse!SessionMetadataEvent(event.translated).model;
		};
		int ready;
		session.onModelChangeReady = {
			++ready;
			onNextTick(socketManager, {
				assert(events == ["session/init", "session/metadata"]);
				assert(models == ["gpt-6.2-sol", "gpt-6.2-sol"]);
				session.setModel(ModelChange(model: Nullable!string("gpt-5.6-sol"))).ignoreResult();
			});
		};
		session.startThread(method, "{}", method == "thread/resume" ? "thread" : null, "/work");
		assert(!session.modelChangeReady && ready == 0);
		auto attachment = connection.takeRequest(method);
		JsonRpcResponse reply;
		reply.result = jsonParse!SO(`{"thread":{"id":"thread"},"model":"gpt-6.2-sol"}`);
		connection.respond(attachment, reply);
		drainNextTicks();
		assert(ready == 1 && session.modelChangeReady);
		assert(events == ["session/init", "session/metadata", "session/metadata"], events.to!string);
		assert(models == ["gpt-6.2-sol", "gpt-6.2-sol", "gpt-5.6-sol"]);
	}
}

@("Codex reroute updates only the routed session")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionMetadataEvent, TranslatedEventHead, TurnStopEvent;

	auto test = new TestCodexEchoOrder;
	string[] models;
	string stopModel;
	test.session.onOutput = (TranslatedEvent event) {
		switch (jsonParse!TranslatedEventHead(event.translated).type)
		{
			case "session/metadata":
				models ~= jsonParse!SessionMetadataEvent(event.translated).model;
				break;
			case "turn/stop":
				stopModel = jsonParse!TurnStopEvent(event.translated).model;
				break;
			default:
				break;
		}
	};
	test.start();
	test.echo();
	test.connection.respond(test.request, test.success());
	drainNextTicks();

	void reroute(string threadId)
	{
		auto params = ModelReroutedParams(threadId, "turn", "model",
			"gpt-5.6-terra", "highRiskCyberActivity");
		test.connection.receiveNotification(
			`{"method":"model/rerouted","params":` ~ toJson(params) ~ "}");
		drainNextTicks();
	}

	reroute("different-thread");
	assert(test.session.currentModel == "model" && models.length == 0);
	reroute("echo-order");
	assert(test.session.currentModel == "gpt-5.6-terra" && models == ["gpt-5.6-terra"]);
	test.tool();
	test.complete();
	drainNextTicks();
	assert(stopModel == "gpt-5.6-terra");

	test.submit("next");
	auto next = test.connection.takeRequest!TurnStartParams("turn/start", "next");
	assert(jsonParse!TurnStartParams(next.params.toJson()).model == "model");
	test.connection.respond(next, test.success("next-turn"));
	drainNextTicks();
	assert(test.session.currentModel == "model" && models == ["gpt-5.6-terra", "model"]);
}

@("Codex model changes wait for queued, unaccepted, or running turns")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto queued = new CodexSession(new AppServerProcess,
		1, SessionConfig.init, "SYSTEM");
	queued.sendMessage([ContentBlock("text", "queued")]).ignoreResult();
	assert(queued.pendingMessages_.length == 1);
	assert(!queued.modelChangeReady);
	queued.invalidatePendingSubmittedMessages();
	drainNextTicks();

	auto test = new TestCodexEchoOrder;
	assert(!test.session.modelChangeReady);
	test.start();
	test.echo();
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(!test.session.modelChangeReady);
	auto equal = ModelChange(model: Nullable!string(test.session.currentModel));
	test.complete();
	drainNextTicks();
	bool unchangedAccepted;
	test.session.setModel(equal).then((ModelSpec) { unchangedAccepted = true; }).ignoreResult();
	drainNextTicks();
	assert(unchangedAccepted && test.connection.sentMessages.length == 0);
	auto next = ModelChange(Nullable!string("changed"), Nullable!string("low"));
	bool accepted;
	test.session.setModel(next).then((ModelSpec) { accepted = true; }).ignoreResult();
	drainNextTicks();
	assert(accepted);
	test.submit("switched");
	auto request = test.connection.takeRequest!TurnStartParams("turn/start", "switched");
	auto params = jsonParse!TurnStartParams(request.params.toJson());
	assert(params.model == next.model.get && params.effort == next.effort.get);
}

version (unittest) private JsonRpcResponse oneShotPoolResult(string json)
{
	JsonRpcResponse response;
	response.result = jsonParse!SO(json);
	return response;
}

@("Codex one-shot uses the live task owner for named and default workspaces")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import std.file : exists, write;

	auto scratch = TestDir("codex-pooled-launch");

	auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);
	foreach (workspace, completionWorkspace; ["w": "w", "": "default", "default": ""])
	{
		auto startup = TestCodexStartup.create();
		AppServerProcess.spawnForTest = &startup.spawn;
		scope (exit) AppServerProcess.spawnForTest = null;
		auto root = scratch.sub(workspace == "" ? "unnamed" : workspace);
		auto taskArtifact = buildPath(root, "task-artifact");
		write(taskArtifact, "");
		auto taskLease = testLaunch(profile: startup.profile,
			executable: startup.workingExecutable, files: [taskArtifact]);
		auto launch = taskLease.launch;
		SessionConfig config;
		config.workspace = workspace;
		auto task = cast(CodexSession) startup.agent.createSession(1, null, launch, config);
		auto connection = startup.connection;
		connection.respond(connection.takeRequest("initialize"), oneShotPoolResult("{}"));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/start"),
			oneShotPoolResult(`{"thread":{"id":"task-thread"},"model":"test-model"}`));
		drainNextTicks();
		assert(task.server.hasThreadRouteForTest("task-thread"));

		// The same rendered inputs, so only ownership differs between the two launches.
		auto completionArtifact = buildPath(root, "completion-artifact");
		write(completionArtifact, "");
		auto completionLease = testLaunch(profile: startup.profile,
			executable: startup.workingExecutable, files: [completionArtifact]);
		auto completionLaunch = completionLease.launch;

		string[] replies, errors;
		startup.agent.completeOneShot("prompt", "small", completionLaunch, completionWorkspace)
			.then((string reply) { replies ~= reply; },
				(Exception error) { errors ~= error.msg; }).ignoreResult();
		drainNextTicks();
		assert(startup.spawnAttempts == 1);
		auto oneShot = connection.takeRequest("thread/start");
		assert(jsonParse!ThreadStartParams(toJson(oneShot.params)).ephemeral);
		assert(exists(completionArtifact));
		completionLease.release();
		assert(!exists(completionArtifact), "The pooled owner must not retain the joining launch");

		int[] taskExits;
		task.onExit = (int status) { taskExits ~= status; taskLease.release(); };
		task.end(EndMode.finishTurn);
		drainNextTicks();
		auto unsubscribe = connection.takeRequest("thread/unsubscribe");
		assert(jsonParse!ThreadUnsubscribeParams(toJson(unsubscribe.params)).threadId == "task-thread");
		connection.respond(unsubscribe, oneShotPoolResult(`{"status":"unsubscribed"}`));
		connection.receiveThreadClosed("task-thread");
		drainNextTicks();
		assert(taskExits == [0] && !task.alive);
		auto owner = task.server;
		assert(owner.state == AppServerProcess.State.ready && startup.agent.serverPool.length == 1);
		assert(exists(taskArtifact), "The one-shot still needs the originating launch");

		connection.respond(oneShot, oneShotPoolResult(`{"thread":{"id":"title"}}`));
		drainNextTicks();
		connection.respond(connection.takeRequest!TurnStartParams("turn/start", "prompt"),
			oneShotPoolResult(`{"turn":{"id":"title-turn"}}`));
		connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"title",`
			~ `"turn":{"id":"title-turn","rootTurnId":"title-turn"}}}`);
		connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"title",`
			~ `"turnId":"title-turn","item":{"id":"title-answer","type":"agentMessage","text":"Title"}}}`);
		connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"title",`
			~ `"turn":{"id":"title-turn","status":"completed"}}}`);
		drainNextTicks();
		assert(replies == ["Title"] && errors.length == 0);
		connection.respond(connection.takeRequest("thread/unsubscribe"),
			oneShotPoolResult(`{"status":"unsubscribed"}`));
		assert(owner.state == AppServerProcess.State.retiring && startup.agent.serverPool.length == 0);
		connection.peerDisconnected("fixture cleanup");
		drainNextTicksAndDueTimers();
		assert(exists(taskArtifact), "Retirement and transport loss must wait for confirmed exit");
		owner.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(!exists(taskArtifact) && startup.spawnAttempts == 1);
	}
}

@("Codex pooled one-shot rejects once without respawn if the owner exits before thread/start replies")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);
	foreach (workspace, completionWorkspace; ["w": "w", "": "default", "default": ""])
	{
		auto startup = TestCodexStartup.create();
		AppServerProcess.spawnForTest = &startup.spawn;
		scope (exit) AppServerProcess.spawnForTest = null;
		auto launch = testLaunch(profile: startup.profile,
			executable: startup.workingExecutable).launch;
		SessionConfig config;
		config.workspace = workspace;
		auto task = cast(CodexSession) startup.agent.createSession(1, null, launch, config);
		auto connection = startup.connection;
		connection.respond(connection.takeRequest("initialize"), oneShotPoolResult("{}"));
		drainNextTicks();
		connection.respond(connection.takeRequest("thread/start"),
			oneShotPoolResult(`{"thread":{"id":"task-thread"},"model":"test-model"}`));
		drainNextTicks();
		assert(task.server.hasThreadRouteForTest("task-thread"));

		string[] errors;
		startup.agent.completeOneShot("prompt", "small", launch, completionWorkspace)
			.then((string) { assert(false, "the owner exits before the one-shot starts"); },
				(Exception error) { errors ~= error.msg; }).ignoreResult();
		drainNextTicks();
		assert(startup.spawnAttempts == 1);
		auto oneShot = connection.takeRequest("thread/start");
		assert(jsonParse!ThreadStartParams(toJson(oneShot.params)).ephemeral);

		connection.peerDisconnected("fixture cleanup");
		task.server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(errors.length == 1 && startup.spawnAttempts == 1,
			"An unanswered pooled one-shot must reject exactly once without respawning");
	}
}

@("Codex one-shot starts and retires an owner when no task session exists")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);
	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;
	auto launch = testLaunch(profile: startup.profile,
		executable: startup.workingExecutable).launch;

	string[] replies, errors;
	startup.agent.completeOneShot("prompt", "small", launch, "")
		.then((string reply) { replies ~= reply; },
			(Exception error) { errors ~= error.msg; }).ignoreResult();
	assert(startup.spawnAttempts == 1 && startup.agent.serverPool.length == 1);
	auto owner = startup.agent.serverPool.values[0];
	auto connection = startup.connection;
	connection.respond(connection.takeRequest("initialize"), oneShotPoolResult("{}"));
	drainNextTicks();
	connection.respond(connection.takeRequest("thread/start"),
		oneShotPoolResult(`{"thread":{"id":"one-shot-thread"}}`));
	drainNextTicks();
	connection.respond(connection.takeRequest!TurnStartParams("turn/start", "prompt"),
		oneShotPoolResult(`{"turn":{"id":"turn"}}`));
	connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"one-shot-thread",`
		~ `"turn":{"id":"turn","rootTurnId":"turn"}}}`);
	connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"one-shot-thread",`
		~ `"turnId":"turn","item":{"id":"message","type":"agentMessage","text":"Reply"}}}`);
	connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"one-shot-thread",`
		~ `"turn":{"id":"turn","status":"completed"}}}`);
	drainNextTicks();
	assert(replies == ["Reply"] && errors.length == 0);
	connection.respond(connection.takeRequest("thread/unsubscribe"),
		oneShotPoolResult(`{"status":"unsubscribed"}`));
	assert(owner.state == AppServerProcess.State.retiring && startup.agent.serverPool.length == 0);
	connection.peerDisconnected("fixture cleanup");
	owner.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(startup.spawnAttempts == 1);
}

@("Codex one-shot rejects an unmaterialized launch before spawning")
unittest
{
	import core.exception : AssertError;
	import cydo.foundation.testing : drainNextTicks;
	import std.exception : assertThrown;

	auto startup = TestCodexStartup.create();
	AppServerProcess.spawnForTest = &startup.spawn;
	scope (exit) AppServerProcess.spawnForTest = null;

	auto otherDriver = testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, "/profile")).launch;
	auto relativeRoot = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, "relative")).launch;
	assertThrown!AssertError(startup.agent.completeOneShot("prompt", "small", null, ""));
	foreach (launch; [otherDriver, relativeRoot])
	{
		string[] errors;
		startup.agent.completeOneShot("prompt", "small", launch, "")
			.then((string) { assert(false, "an invalid launch cannot complete"); },
				(Exception error) { errors ~= error.msg; }).ignoreResult();
		drainNextTicks();
		assert(errors == ["one-shot completion requires the task's Codex launch"]);
	}
	assert(startup.spawnAttempts == 0);
}
version (linux)
@("Codex reports startup failure and memory attribution on exit during thread resume")
unittest
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
	import std.file : mkdir, write;

	auto env = ScopedEnv(["CODEX_API_KEY": "", "OPENAI_API_KEY": ""]);
	auto scratch = TestDir("codex-resume-memory");
	enum scopePath = "/run-app-server.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	auto events = dir ~ "/memory.events.local";
	write(events, "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	auto release = buildPath(scratch.path, "release");

	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SH
		read -r request || exit 10
		case "$request" in *'"method":"initialize"'*'"id":1'*) ;; *) exit 11 ;; esac
		printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
		read -r request || exit 12
		case "$request" in *'"method":"thread/resume"'*'"threadId":"persisted-thread"'*) ;; *) exit 13 ;; esac
		echo resume-pending >&2
		while ! test -f "$1"; do sleep 0.02; done
		exit 137
SH", "test-codex", release]));
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto session = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	agent.beginSession(server, session, 1, "persisted-thread", testLaunch().launch, SessionConfig.init);

	server.startProcess(null);
	auto child = __traits(getMember, server, "process").value;
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("Codex attributed process exit during resume", &fixture.kill);
	scope (exit) guard.cancel();
	bool resumePending;
	session.onStderr = (string line) {
		assert(line == "resume-pending");
		resumePending = true;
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
	assert(resumePending && exits == [137]);
}

version (linux)
@("Codex preserves memoryKill attribution when OOM kills the app-server during clean shutdown")
unittest
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
	import std.file : mkdir, write;

	auto env = ScopedEnv(["CODEX_API_KEY": "", "OPENAI_API_KEY": ""]);
	auto scratch = TestDir("codex-shutdown-oom");
	enum scopePath = "/run-app-server.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	auto events = dir ~ "/memory.events.local";
	write(events, "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");

	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SH
		read -r request || exit 10
		case "$request" in *'"method":"initialize"'*'"id":1'*) ;; *) exit 11 ;; esac
		printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
		read -r request || exit 12
		case "$request" in *'"method":"thread/start"'*) ;; *) exit 13 ;; esac
		printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"thread":{"id":"oom-thread"},"model":"test-model"}}'
		read -r request || exit 14
		case "$request" in *'"method":"thread/unsubscribe"'*) ;; *) exit 15 ;; esac
		exit 137
SH", "test-codex"]));
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto session = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	agent.beginSession(server, session, 1, null, testLaunch().launch, SessionConfig.init);

	server.startProcess(null);
	auto child = __traits(getMember, server, "process").value;
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("Codex clean shutdown with memoryKill", &fixture.kill);
	scope (exit) guard.cancel();
	bool ended;
	session.onRouteReady = {
		attachMemoryScopeFixture(child, scratch.path, scopePath, {
			write(events, "oom 1\noom_kill 1\n");
			ended = true;
			session.end(EndMode.finishTurn);
		});
	};
	int[] exits;
	Nullable!MemoryKill observedMemoryKill;
	session.onExit = (int status) {
		guard.cancel();
		exits ~= status;
		observedMemoryKill = session.memoryKill;
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(ended && exits == [137]);
	assert(!observedMemoryKill.isNull && observedMemoryKill.get == MemoryKill(MemoryKiller.kernelTaskLimit, 1));
}

version (linux) version (unittest)
private void testSharedCodexMemoryExit(bool oneShotFirst, bool holdOnReap = false)
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : AgentScope, MemoryKiller;
	import core.sys.posix.sys.stat : chmod;
	import std.algorithm : startsWith;
	import std.conv : octal;
	import std.string : toStringz;
	import std.file : mkdir, write;

	auto env = ScopedEnv(["CODEX_API_KEY": "", "OPENAI_API_KEY": ""]);
	auto scratch = TestDir("codex-shared-memory");
	enum scopePath = "/run-app-server.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	auto events = dir ~ "/memory.events.local";
	write(events, "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	// Prepare before adding the synthetic scope, which the fixture attaches
	// itself without systemd-run.
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;
	import cydo.runtime.launch.types : ResolvedSandbox;

	ResolvedSandbox sandbox;
	auto launchLease = prepareCommandLaunch(sandbox, "");
	scope (exit) launchLease.release();
	auto executable = buildPath(scratch.path, "app-server");
	write(executable, "#!/bin/sh\n" ~ q"SH
		reply() {
			id=${request#*'"id":'}
			id=${id%%[!0-9]*}
			test -n "$id" || exit 10
			printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$1"
		}
		read -r request || exit 11
		case "$request" in *'"method":"initialize"'*) reply '{}' ;; *) exit 12 ;; esac
		while read -r request; do
			case "$request" in
				release) exit 137 ;;
				*'"method":"thread/start"'*'"ephemeral":true'*)
					reply '{"thread":{"id":"one-shot-thread"}}' ;;
				*'"method":"thread/start"'*)
					reply '{"thread":{"id":"task-thread"},"model":"test-model"}' ;;
				*'"method":"turn/start"'*'"threadId":"one-shot-thread"'*)
					reply '{"turn":{"id":"one-shot-turn"}}'
					echo one-shot-in-flight >&2 ;;
				*) exit 13 ;;
			esac
		done
SH");
	assert(chmod(executable.toStringz, octal!755) == 0);
	AgentScope agentScope;
	agentScope.host.slice = "cydo_test.slice";
	ResolvedSandbox scopedSandbox;
	scopedSandbox.agentScope = agentScope;
	auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
	auto launch = testLaunchVariant(launchLease.launch, null, executable, &scopedSandbox, &profile);

	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	SessionConfig config;
	config.workspace = "shared";
	string[] errors;
	void openOneShot()
	{
		agent.completeOneShot("prompt", "small", launch, config.workspace)
			.then((string) { assert(false, "the running turn cannot complete after owner exit"); },
				(Exception error) { errors ~= error.msg; }).ignoreResult();
	}

	if (oneShotFirst)
		openOneShot();
	auto task = cast(CodexSession) agent.createSession(1, null, launch, config);
	auto owner = task.server;
	auto child = __traits(getMember, owner, "process").value;
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("shared Codex memory exit", &fixture.kill);
	scope (exit) guard.cancel();
	if (!oneShotFirst)
		openOneShot();
	assert(agent.serverPool.length == 1 && agent.serverPool.values[0] is owner);
	assert(__traits(getMember, child, "memoryScopeSlice") == agentScope.host.slice);

	InputState[] changes;
	int[] exits;
	bool heldReaped;
	if (holdOnReap)
	{
		auto lastInputState = task.inputState;
		task.onPublishedStateChanged = {
			const state = task.inputState;
			if (state == lastInputState)
				return;
			lastInputState = state;
			changes ~= state;
		};
		task.onHeldReaped = {
			assert(task.frozen && task.alive && task.inputClosed && exits.length == 0);
			assert(task.inputState == InputState.busy);
			assert(changes == [InputState.ready, InputState.busy], "Expected busy notification while reads are held");
			heldReaped = true;
			task.setFrozen(false);
		};
	}

	string nativeId;
	task.onNativeSessionStarted = (string id) { nativeId = id; };
	bool turnInFlight;
	task.onStderr = (string line) {
		assert(line == "one-shot-in-flight" && !turnInFlight);
		turnInFlight = true;
		task.whenRouteReady().then({
			assert(nativeId == "task-thread" && errors.length == 0);
			attachMemoryScopeFixture(child, scratch.path, scopePath, {
				assert(task.planUsageAvailable);
				task.setFrozen(true);
				assert(!task.inputClosed && !task.planUsageAvailable);
				task.setFrozen(false);
				assert(task.planUsageAvailable);
				if (holdOnReap)
				{
					assert(task.inputState == InputState.ready && changes == [InputState.ready]);
					task.setFrozen(true);
				}
				write(events, "oom 1\noom_kill 1\n");
				child.sendMessage("release");
			});
		}).ignoreResult();
	};
	task.onExit = (int status) { exits ~= status; guard.cancel(); };
	socketManager.loop();
	guard.assertNotFired();
	assert(turnInFlight && exits == [137]);
	assert(heldReaped == holdOnReap);
	assert(errors.length == 1 && errors[0].startsWith("codex app-server exited with status 137"));
	assert(task.startupFailure.length == 0 && task.execFailure.isNull);
	assert(task.memoryKill.get == MemoryKill(MemoryKiller.kernelTaskLimit, 1));
	assert(nativeId == "task-thread");
	task.onNativeSessionPersisted = (id) { assert(false, "The task never submitted a turn"); };
	assert(agent.serverPool.length == 0);
}

version (linux)
@("Codex task opens the shared scoped owner before a one-shot")
unittest
{
	testSharedCodexMemoryExit(false);
}

version (linux)
@("Codex one-shot opens the shared scoped owner before a task")
unittest
{
	testSharedCodexMemoryExit(true);
}

version (linux)
@("Both Codex shared-owner creation orders publish busy on held reap")
unittest
{
	foreach (oneShotFirst; [false, true])
		testSharedCodexMemoryExit(oneShotFirst, true);
}

@("Codex transport loss preserves starting until exit")
unittest
{
	import cydo.agent.session : InputStateObserver;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (started; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection, !started);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		if (started)
			readyCodexSessionForTest(session);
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

@("Codex classifies an initialize refusal around process loss")
unittest
{
	import core.time : Duration;
	import ae.sys.timing : setTimeout;
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.path : buildPath;

	foreach (mode; ["refusal", "reap", "stdin", "kill"])
	{
		auto scratch = TestDir("cx");
		auto release = buildPath(scratch.path, "release");
		auto script = q"SH
			IFS= read -r initialize || exit 2
			refuse() {
				printf '%s\n' '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"initialize refused"}}'
			}
			if test "$2" = refusal; then
				refuse
				while ! test -f "$1"; do :; done
				exit 23
			fi
			exec 0<&-
			(
				while ! test -f "$1"; do :; done
				refuse
			) &
			if test "$2" = reap; then exit 23; fi
			echo 'stdin closed' >&2
			while ! test -f "$1"; do :; done
			exit 23
SH";
		auto agent = new CodexAgent;
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex, scratch.path),
			executable: "/unused/codex",
			wrapper: ["sh", "-c", script, "startup-error", release, mode]).launch;
		auto owner = agent.getOrCreateServer("test", launch);
		auto guard = HangGuard("Codex initialize error after " ~ mode, { write(release, ""); });
		scope (exit) guard.cancel();

		EndingCause[] endings;
		string[] reasons, errors;
		int[] exits;
		bool ready, reaped, heldAtWriterLoss, rejected, killed;
		size_t endingsAtExit;
		void releaseAfterInputCloses()
		{
			if (guard.fired())
				return;
			if (!owner.inputClosed)
			{
				setTimeout(&releaseAfterInputCloses, Duration.zero);
				return;
			}
			heldAtWriterLoss = endings.length == 0;
			owner.sendRequest("test/after-writer-loss", "{}").then(
				(JsonRpcResponse) {}, (Exception) { rejected = true; }).ignoreResult();
			if (mode == "kill")
				killed = owner.kill();
			write(release, "");
		}
		CodexSessionRouteTarget route;
		route.onReaped = {
			reaped = true;
			if (mode == "reap")
				write(release, "");
		};
		route.emitStderr = (string line) {
			assert(line == "stdin closed");
			owner.sendRequest("test/writer-loss", "{}").ignoreResult();
			setTimeout(&releaseAfterInputCloses, Duration.zero);
		};
		route.beginEnding = (EndingCause cause, string reason) {
			endings ~= cause;
			reasons ~= reason;
			if (mode == "refusal")
			{
				assert(!reaped && exits.length == 0);
				assert(cause == EndingCause.startupFailed && reason == "initialize refused");
				write(release, "");
			}
		};
		route.onServerExit = (int status) {
			endingsAtExit = endings.length;
			exits ~= status;
			guard.cancel();
		};
		owner.registerSessionByTid(1, route);
		owner.onReady({ ready = true; }, (Exception e) { errors ~= e.msg; });
		socketManager.loop();

		guard.assertNotFired();
		assert(!ready && reaped && endingsAtExit == 1 && exits.length == 1, mode);
		assert(errors == ["initialize refused"], mode);
		if (mode == "stdin" || mode == "kill")
			assert(heldAtWriterLoss && rejected, mode);
		if (mode == "kill")
		{
			assert(killed && endings == [EndingCause.lost]);
			assert(reasons == ["killing Codex app-server"]);
		}
		else
		{
			assert(endings == [EndingCause.startupFailed], mode);
			assert(reasons == ["initialize refused"], mode);
			assert(exits == [23], mode);
		}
	}
}

// Replay the standalone compact turn captured by the pinned app server.
unittest
{
	import std.exception : assertThrown;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionStatusEvent, TurnResultEvent;

	enum started = `{"method":"turn/started","params":{"threadId":"01a24512-0568-7041-bcb5-dfae97e00f7d","turn":{"id":"01a24512-06b2-7453-a457-14cf5b60f71d","rootTurnId":"01a24512-06b2-7453-a457-14cf5b60f71d","items":[],"itemsView":"notLoaded","status":"inProgress","error":null,"startedAt":1796455138,"completedAt":null,"durationMs":null}},"emittedAtMs":1796455138999}`;
	enum itemStarted = `{"method":"item/started","params":{"item":{"type":"contextCompaction","id":"01a24512-06b9-7391-9af3-f4e3cbe00cad","startedAtMs":1796455139001,"completedAtMs":null},"threadId":"01a24512-0568-7041-bcb5-dfae97e00f7d","turnId":"01a24512-06b2-7453-a457-14cf5b60f71d","startedAtMs":1796455139001},"emittedAtMs":1796455139001}`;
	enum itemCompleted = `{"method":"item/completed","params":{"item":{"type":"contextCompaction","id":"01a24512-06b9-7391-9af3-f4e3cbe00cad","startedAtMs":1796455139001,"completedAtMs":1796455139054},"threadId":"01a24512-0568-7041-bcb5-dfae97e00f7d","turnId":"01a24512-06b2-7453-a457-14cf5b60f71d","contentTokenCount":null,"completedAtMs":1796455139054},"emittedAtMs":1796455139055}`;
	enum completed = `{"method":"turn/completed","params":{"threadId":"01a24512-0568-7041-bcb5-dfae97e00f7d","turn":{"id":"01a24512-06b2-7453-a457-14cf5b60f71d","rootTurnId":"01a24512-06b2-7453-a457-14cf5b60f71d","items":[],"itemsView":"notLoaded","status":"completed","error":null,"startedAt":1796455138,"completedAt":1796455139,"durationMs":63}},"emittedAtMs":1796455139061}`;
	enum thread = "01a24512-0568-7041-bcb5-dfae97e00f7d";
	enum turn = "01a24512-06b2-7453-a457-14cf5b60f71d";

	enum FollowUp { none, queued, reminder }
	foreach (followUp; [FollowUp.none, FollowUp.queued, FollowUp.reminder])
	{
		const queueDuring = followUp == FollowUp.queued;
		enum reminder = "post-compaction reminder";
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		session.onLiveTurn = (string id) {};
		string[] events;
		string[] order;
		int modelReady;
		bool reminderAccepted;
		@JSONPartial static struct EventType { string type; }
		session.onOutput = (TranslatedEvent event) {
			events ~= event.translated;
			auto type = jsonParse!EventType(event.translated).type;
			order ~= type;
			if (followUp == FollowUp.reminder && type == "session/compacted")
			{
				assert(!session.modelChangeReady);
				session.sendMessage([ContentBlock("text", reminder)], "reminder", source: MessageSource.harness)
					.then((AgentSubmissionReceipt) { reminderAccepted = true; }).ignoreResult();
				assert(!connection.sentMessages.length);
			}
		};
		SessionThreadStartResult threadStart;
		threadStart.thread.id = thread;
		threadStart.model = "codex-mini-latest";
		session.onThreadStarted(Sourced!SessionThreadStartResult(threadStart, ""), null, "/work");
		session.onModelChangeReady = () { ++modelReady; };
		bool[] availability;
		session.onThreadIdleChanged = () { availability ~= session.threadIdle; };

		events = null;
		order = null;
		string openTurn;
		assert(session.openNativeTurn(openTurn) && openTurn is null);
		assert(session.threadIdle && session.betweenTurns && session.inputState == InputState.ready);
		session.compactThread().then(() { order ~= "ack"; }).ignoreResult();
		assert(!session.threadIdle && !session.betweenTurns && availability == [false]);
		assert(!session.openNativeTurn(openTurn));
		assert(session.inputState == InputState.busy);
		assertThrown(session.compactThread());
		auto request = connection.takeRequest("thread/compact/start");
		assert(jsonParse!ThreadCompactStartParams(toJson(request.params)).threadId == thread);
		if (queueDuring)
			session.sendMessage([ContentBlock("text", "queued before acknowledgment")]).ignoreResult();
		assert(connection.sentMessages.length == 0);

		connection.respond(request, jsonParse!JsonRpcResponse(`{"result":{}}`));
		if (!queueDuring)
		{
			drainNextTicks();
			assert(order == ["ack"] && !session.threadIdle && availability == [false]);
		}
		connection.receiveNotification(started);
		connection.receiveNotification(itemStarted);
		if (queueDuring)
			assert(order.length == 0, "Compact events arrived before the acknowledgment tick");
		drainNextTicks();
		assert(order == ["ack", "turn/working", "session/status"]);
		assert(!session.threadIdle && session.turnInProgress && availability == [false]);
		assert(session.inputState == InputState.busy);
		assert(session.openNativeTurn(openTurn) == !queueDuring);
		if (!queueDuring)
			assert(openTurn == turn);
		assert(jsonParse!SessionStatusEvent(events[1]).status == "Compacting context...");
		if (queueDuring)
			session.sendMessage([ContentBlock("text", "queued during compaction")]).ignoreResult();
		assert(connection.sentMessages.length == 0);
		session.interrupt();
		auto interrupt = connection.takeRequest("turn/interrupt");
		assert(!jsonParse!TurnInterruptParams(toJson(interrupt.params)).turnId.length);
		connection.respond(interrupt, jsonParse!JsonRpcResponse(`{"result":{}}`));

		connection.receiveNotification(itemCompleted);
		assert(connection.sentMessages.length == 0);
		connection.receiveNotification(completed);
		drainNextTicks();
		assert(order == ["ack", "turn/working", "session/status",
			"session/status", "session/compacted", "turn/result"]);
		assert(jsonParse!SessionStatusEvent(events[2]).status.length == 0);
		assert(!jsonParse!TurnResultEvent(events[$ - 1]).is_error);
		if (queueDuring)
		{
			connection.takeRequest!TurnStartParams("turn/start", "queued before acknowledgment");
			assert(availability == [false]);
		}
		else if (followUp == FollowUp.reminder)
		{
			auto reminderRequest = connection.takeRequest!TurnStartParams("turn/start", reminder);
			assert(!reminderAccepted && !session.modelChangeReady && modelReady == 0);
			connection.respond(reminderRequest, TestCodexEchoOrder.success("reminder-turn"));
			drainNextTicks();
			assert(reminderAccepted && !session.modelChangeReady && modelReady == 0);
		}
		else
		{
			assert(session.inputState == InputState.ready);
			assert(session.threadIdle && availability == [false, true]);
			assert(session.openNativeTurn(openTurn) && openTurn is null);
			assert(session.modelChangeReady && modelReady == 1);
		}
	}

}

@("Codex credits manual compaction to the applied model until a turn accepts the override")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.domain.usage.token_usage : TokenUsageObservation;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto session = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	session.onLiveTurn = (string) {};
	enum thread = "thread";
	SessionThreadStartResult started;
	started.thread.id = thread;
	started.model = "model-a";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, "/work");
	TokenUsageObservation[] observed;
	server.tokenUsageSink = (observation) { observed ~= observation; };

	int total;
	void usage(string turn, int output)
	{
		total += output;
		connection.receiveNotification(`{"method":"thread/tokenUsage/updated","params":{"threadId":"thread"`
			~ `,"turnId":` ~ toJson(turn) ~ `,"tokenUsage":{"total":{"outputTokens":` ~ total.to!string
			~ `},"last":{"outputTokens":` ~ output.to!string ~ `}}}}`);
	}

	void begin(string turn)
	{
		connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"thread","turn":{"id":`
			~ toJson(turn) ~ `,"rootTurnId":` ~ toJson(turn) ~ `}}}`);
	}

	void complete(string turn)
	{
		connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"thread",`
			~ `"turn":{"id":` ~ toJson(turn) ~ `,"status":"completed"}}}`);
		drainNextTicks();
		assert(session.threadIdle);
	}

	void ordinaryTurn(string turn, string correlation, string model, int outputBeforeReply = 0)
	{
		session.sendMessage([ContentBlock("text", turn)], correlation).ignoreResult();
		auto request = connection.takeRequest!TurnStartParams("turn/start", turn);
		assert(jsonParse!TurnStartParams(toJson(request.params)).model == model);
		if (outputBeforeReply)
		{
			begin(turn);
			usage(turn, outputBeforeReply);
		}
		connection.respond(request, jsonParse!JsonRpcResponse(
			`{"result":{"turn":{"id":` ~ toJson(turn) ~ `}}}`));
		if (!outputBeforeReply)
			begin(turn);
		drainNextTicks();
		connection.receiveNotification(`{"method":"item/started","params":{"threadId":"thread","turnId":`
			~ toJson(turn) ~ `,"item":{"id":` ~ toJson(correlation) ~ `,"type":"userMessage","clientId":`
			~ toJson(correlation) ~ `,"content":[{"type":"text","text":` ~ toJson(turn) ~ `}]}}}`);
	}

	void compact(string turn)
	{
		session.compactThread().ignoreResult();
		auto request = connection.takeRequest("thread/compact/start");
		assert(toJson(request.params) == `{"threadId":"thread"}`);
		connection.respond(request, jsonParse!JsonRpcResponse(`{"result":{}}`));
		begin(turn);
		usage(turn, 49);
		complete(turn);
	}

	ordinaryTurn("first", "first-message", "model-a");
	connection.receiveNotification(`{"method":"model/rerouted","params":{"threadId":"thread",`
		~ `"turnId":"first","fromModel":"model-a","toModel":"rerouted","reason":"highRiskCyberActivity"}}`);
	usage("first", 26);
	complete("first");

	session.setModel(ModelChange(model: Nullable!string("model-b"))).ignoreResult();
	drainNextTicks();
	compact("first-compact");
	assert(observed.length == 2 && observed[0].model == "rerouted");
	assert(observed[1].model == "model-a" && observed[1].last.output == 49);

	ordinaryTurn("next", "next-message", "model-b", 17);
	complete("next");
	compact("next-compact");
	assert(observed.length == 4 && observed[2].model == "model-b");
	assert(observed[3].model == "model-b" && observed[3].last.output == 49);
}

@("Codex compaction settles before held output and exit across close windows")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import cydo.protocol : TurnResultEvent;

	enum Input { pending, replyDeferred, turnBeforeReply, replyAndTurn, acceptedTurn,
		acknowledged, closeOnAccept, running, completed, lateError, refused, refusedWithQueue }
	enum Stop { none, end, exit, eof }
	static struct Scenario { Input input; Stop stop; }
	enum scenarios = [
		Scenario(Input.pending, Stop.end),
		Scenario(Input.pending, Stop.exit),
		Scenario(Input.pending, Stop.eof),
		Scenario(Input.replyDeferred, Stop.eof),
		Scenario(Input.turnBeforeReply, Stop.end),
		Scenario(Input.turnBeforeReply, Stop.eof),
		Scenario(Input.replyAndTurn, Stop.eof),
		Scenario(Input.acceptedTurn, Stop.end),
		Scenario(Input.closeOnAccept, Stop.end),
		Scenario(Input.acknowledged, Stop.end),
		Scenario(Input.running, Stop.end),
		Scenario(Input.completed, Stop.end),
		Scenario(Input.lateError, Stop.none),
		Scenario(Input.refused, Stop.none),
		Scenario(Input.refusedWithQueue, Stop.none),
	];

	foreach (scenario; scenarios)
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = new CodexAgent().makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
		session.onLiveTurn = (string) {};
		SessionThreadStartResult threadStart;
		enum threadId = "01a24615-ad38-7930-940f-e99d1383f8da";
		threadStart.thread.id = threadId;
		void status(string type)
		{
			connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"`
				~ threadId ~ `","status":{"type":"` ~ type ~ `"}}}`);
		}
		threadStart.model = "model";
		session.onThreadStarted(Sourced!SessionThreadStartResult(threadStart, ""), null, "/work");

		string[] order, rejections;
		bool[] availability;
		int[] exits;
		TurnResultEvent[] results;
		TranslatedEvent[] diagnostics;
		@JSONPartial static struct EventType { string type; }
		session.onOutput = (TranslatedEvent event) {
			auto type = jsonParse!EventType(event.translated).type;
			order ~= type;
			if (type == "cydo/task_diagnostic")
				diagnostics ~= event;
			if (type == "turn/result")
				results ~= jsonParse!TurnResultEvent(event.translated);
		};
		session.onExit = (int status) { exits ~= status; order ~= "exit"; };
		session.onThreadIdleChanged = () { availability ~= session.threadIdle; };
		session.compactThread().then(() {
			order ~= "accept";
			if (scenario.input == Input.closeOnAccept)
				session.end(EndMode.finishTurn);
		}, (Exception error) {
			rejections ~= error.msg;
			order ~= "reject";
		}).ignoreResult();
		auto request = connection.takeRequest("thread/compact/start");
		assert(availability == [false]);

		void acknowledge()
		{
			connection.respond(request, jsonParse!JsonRpcResponse(`{"result":{}}`));
		}
		void refuse()
		{
			connection.respond(request, jsonParse!JsonRpcResponse(
				`{"error":{"code":-32603,"message":"compaction refused"}}`));
		}
		void replayFailure()
		{
			foreach (line; failedCodexCompactTrace)
				connection.receiveNotification(line);
		}

		final switch (scenario.input)
		{
		case Input.pending: break;
		case Input.replyDeferred: acknowledge(); break;
		case Input.turnBeforeReply:
		case Input.closeOnAccept:
			replayFailure();
			assert(order.length == 0);
			break;
		case Input.replyAndTurn:
			acknowledge();
			replayFailure();
			assert(order.length == 0);
			break;
		case Input.acceptedTurn:
			acknowledge();
			drainNextTicks();
			replayFailure();
			break;
		case Input.acknowledged:
			acknowledge();
			drainNextTicks();
			break;
		case Input.running:
			status("active");
			connection.receiveNotification(failedCodexCompactTrace[0]);
			drainNextTicks();
			break;
		case Input.completed:
			replayFailure();
			drainNextTicks();
			assert(session.threadIdle && availability == [false, true]);
			break;
		case Input.lateError:
			connection.receiveNotification(failedCodexCompactTrace[0]);
			drainNextTicks();
			refuse();
			drainNextTicks();
			assert(order == ["accept", "turn/working", "cydo/task_diagnostic"] && rejections.length == 0);
			assert(jsonParse!TaskDiagnosticEvent(diagnostics[0].translated).subject
				== agentMessageHandlingFailedSubject);
			assert(diagnostics[0].retainAcrossReload);
			continue;
		case Input.refusedWithQueue:
			session.sendMessage([ContentBlock("text", "queued during refusal")]).ignoreResult();
			goto case Input.refused;
		case Input.refused:
			refuse();
			drainNextTicks();
			assert(order == ["reject"] && rejections == ["compaction refused"]);
			assert(session.compaction_.isNull);
			if (scenario.input == Input.refusedWithQueue)
			{
				connection.takeRequest!TurnStartParams("turn/start", "queued during refusal");
				assert(!session.threadIdle && availability == [false]);
			}
			else
				assert(session.threadIdle && availability == [false, true]);
			continue;
		}

		const beforeEnding = availability.length;
		if (scenario.input != Input.closeOnAccept)
		{
			final switch (scenario.stop)
			{
			case Stop.end:
				session.end(EndMode.finishTurn);
				if (scenario.input == Input.running)
				{
					drainNextTicks();
					assert(exits.length == 0);
					auto interrupt = connection.takeRequest("turn/interrupt");
					connection.respond(interrupt, jsonParse!JsonRpcResponse(`{"result":{}}`));
					foreach (line; failedCodexCompactTrace[1 .. $])
						connection.receiveNotification(line);
					status("idle");
				}
				break;
			case Stop.eof:
				connection.peerDisconnected("stdout EOF");
				goto case Stop.exit;
			case Stop.exit: server.confirmedExit(0); break;
			case Stop.none: assert(false);
			}
		}
		drainNextTicksAndDueTimers();
		if (scenario.stop == Stop.end || scenario.input == Input.closeOnAccept)
		{
			server.confirmedExit(0);
			drainNextTicksAndDueTimers();
		}
		assert(exits == [0] && order[$ - 1] == "exit");
		assert(session.compaction_.isNull && !session.threadIdle);
		foreach (ready; availability[beforeEnding .. $])
			assert(!ready);
		auto expectedAvailability = scenario.input == Input.acceptedTurn || scenario.input == Input.completed
			? [false, true, false] : [false];
		assert(availability == expectedAvailability, toJson(availability));

		if (scenario.input == Input.pending || scenario.input == Input.replyDeferred)
		{
			assert(order == ["reject", "exit"] && rejections.length == 1);
			if (scenario.stop == Stop.end)
				assert(rejections[0] == "Codex session closed during compaction");
			else if (scenario.stop == Stop.eof && scenario.input == Input.pending)
				assert(rejections[0] == "JSON-RPC connection closed: stdout EOF");
			else
				assert(rejections[0] == "Codex app-server exited during compaction");
			assert(results.length == 0);
		}
		else
		{
			assert(rejections.length == 0 && order[0] == "accept");
			if (scenario.input == Input.acknowledged)
				assert(order == ["accept", "exit"]);
			else
			{
				assert(order == ["accept", "turn/working", "session/status",
					"cydo/task_diagnostic", "turn/result", "exit"], toJson(order));
				assert(results.length == 1 && results[0].is_error);
			}
			if (scenario.input == Input.turnBeforeReply && scenario.stop == Stop.end)
			{
				auto beforeReply = order.length;
				acknowledge();
				drainNextTicks();
				assert(order.length == beforeReply && rejections.length == 0);
			}
		}
	}
}

unittest // A usage read waits for readiness, checks auth, then reads all limit families.
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	auto env = ScopedEnv(["CODEX_API_KEY": "", "OPENAI_API_KEY": ""]);
	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection, true);
	auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	auto initialize = connection.takeRequest("initialize");

	PlanUsageReport[] reports;
	session.requestPlanUsage().then((PlanUsageReport report) { reports ~= report; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();
	assert(connection.sentMessages.length == 0 && reports.length == 0);

	connection.respond(initialize, oneShotPoolResult("{}"));
	drainNextTicks();
	assert(connection.sentMessages.length == 1);
	auto account = connection.takeRequest("account/read");
	connection.respond(account, oneShotPoolResult(`{"account":{"type":"chatgpt"}}`));
	drainNextTicks();
	assert(connection.sentMessages.length == 1 && reports.length == 0);

	auto limits = connection.takeRequest("account/rateLimits/read");
	assert(limits.params.toJson() == `{"excludeResetCreditDetails":true}`);
	connection.respond(limits, oneShotPoolResult(
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null}}}`));
	drainNextTicks();
	assert(reports.length == 1 && reports[0].complete && reports[0].rows.length == 0);
	assert(connection.sentMessages.length == 0);
}

@("A Codex usage refresh survives Pause between an RPC response and its continuation")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	class FreezableServer : AppServerProcess
	{
		private bool frozen_;
		this() { super(); }
		override @property bool frozen() const { return frozen_; }
		override void setFrozen(bool frozen) { frozen_ = frozen; }
	}

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection, false, new FreezableServer);
	auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	PlanUsageReport[] reports;
	session.requestPlanUsage().then((PlanUsageReport report) { reports ~= report; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	drainNextTicks();

	connection.respond(connection.takeRequest("account/read"),
		oneShotPoolResult(`{"account":{"type":"chatgpt"}}`));
	assert(connection.sentMessages.length == 0);
	session.setFrozen(true);
	assert(!session.planUsageAvailable && !session.inputClosed);
	drainNextTicks();
	auto limits = connection.takeRequest("account/rateLimits/read");
	assert(reports.length == 0);

	session.setFrozen(false);
	connection.respond(limits, oneShotPoolResult(
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null}}}`));
	drainNextTicks();
	assert(reports.length == 1 && reports[0].complete);
}

unittest // Absent and API-key accounts complete without a rate-limits RPC.
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
	PlanUsageReport[] reports;
	foreach (payload; [
		`{"account":null,"userId":null,"requiresOpenaiAuth":false,"workspaceRouting":null}`,
		`{"account":{"type":"apiKey"}}`,
	])
	{
		session.requestPlanUsage().then((PlanUsageReport report) { reports ~= report; },
			(Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		connection.respond(connection.takeRequest("account/read"), oneShotPoolResult(payload));
		drainNextTicks();
		assert(connection.sentMessages.length == 0);
	}
	assert(reports == [PlanUsageReport.init, PlanUsageReport.init]);
}

unittest // RPC errors and malformed snapshots reject the poll without delivering a report.
{
	import ae.utils.jsonrpc : JsonRpcErrorCode;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	foreach (malformed; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		Exception failure;
		session.requestPlanUsage().then((PlanUsageReport report) { assert(false); },
			(Exception e) { failure = e; }).ignoreResult();
		drainNextTicks();
		connection.respond(connection.takeRequest("account/read"),
			oneShotPoolResult(`{"account":{"type":"chatgpt"}}`));
		drainNextTicks();

		auto limits = connection.takeRequest("account/rateLimits/read");
		if (malformed)
			connection.respond(limits, oneShotPoolResult(
				`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null}}}`));
		else
			connection.respond(limits, JsonRpcResponse.failure(limits.id, JsonRpcErrorCode.internalError,
				"failed to fetch codex rate limits"));
		drainNextTicks();
		assert(failure && !cast(PlanUsageSourceClosed) failure);
		assert(failure.msg == (malformed ? "Missing required field secondary" : "failed to fetch codex rate limits"),
			failure.msg);
	}
}

unittest // Closing the session or losing the server rejects the usage read as closed.
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (serverDies; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection, serverDies);
		auto session = makeCodexSessionForTest(server, 1, SessionConfig.init, "SYSTEM");
		Exception failure;
		if (serverDies)
			connection.takeRequest("initialize");
		else
			session.end(EndMode.finishTurn);

		session.requestPlanUsage().then((PlanUsageReport report) { assert(false); },
			(Exception e) { failure = e; }).ignoreResult();
		if (serverDies)
		{
			connection.peerDisconnected("usage startup disconnected");
			server.confirmedExit(1);
		}
		drainNextTicksAndDueTimers();
		assert(cast(PlanUsageSourceClosed) failure);
		assert(connection.sentMessages.length == 0);
	}
}


unittest // An operation reservation keeps the server alive after the task closes.
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	foreach (limitsPending; [false, true])
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		const tid = 1;
		auto session = makeCodexSessionForTest(server, tid, SessionConfig.init, "SYSTEM");
		server.registerSessionByTid(tid, session.asRouteTarget());
		auto reservation = server.reserveOperationRouteTid();
		scope (exit) server.cancelOperationRouteReservation(reservation);

		Exception failure;
		session.requestPlanUsage().then((PlanUsageReport report) { assert(false); },
			(Exception e) { failure = e; }).ignoreResult();
		drainNextTicks();

		enum account = `{"account":{"type":"chatgpt"}}`;
		enum limits = `{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null}}}`;
		auto pending = connection.takeRequest("account/read");
		if (limitsPending)
		{
			connection.respond(pending, oneShotPoolResult(account));
			drainNextTicks();
			pending = connection.takeRequest("account/rateLimits/read");
		}
		session.end(EndMode.finishTurn);
		assert(session.inputClosed && !server.inputClosed);
		connection.respond(pending, oneShotPoolResult(limitsPending ? limits : account));
		drainNextTicks();
		assert(cast(PlanUsageSourceClosed) failure);
		assert(connection.sentMessages.length == 0);
	}
}

// Collaboration notifications expose typed tool input and retain their View source.
unittest
{
	import std.json : parseJSON;
	import cydo.agent.drivers.codex.thread_items_fixtures : collaborationV1, collaborationV2;
	import cydo.foundation.text.jsonl : jsonlRows;

	@JSONPartial static struct Notification { string method; JSONFragment params; }

	void checkPair(string startLine, string completionLine, string name,
		string startedInput, string completedInput, string result = null)
	{
		auto session = new CodexSession(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
		session.onLiveTurn = (string id) {};
		TranslatedEvent[] events;
		session.onOutput((TranslatedEvent event) { events ~= event; });

		auto started = jsonParse!Notification(startLine);
		assert(started.method == "item/started");
		auto start = jsonParse!ItemStartedParams(started.params.json);
		session.handleItemStarted(start, startLine);

		auto completed = jsonParse!Notification(completionLine);
		assert(completed.method == "item/completed");
		session.handleItemCompleted(jsonParse!ItemCompletedParams(completed.params.json), completionLine);

		assert(events.length == 3);
		auto begin = parseJSON(events[0].translated);
		auto end = parseJSON(events[1].translated);
		auto toolResult = parseJSON(events[2].translated);
		assert(begin["type"].str == "item/started" && begin["item_type"].str == "tool_use");
		assert(begin["name"].str == name && begin["item_id"].str == start.item.id);
		assert(begin["input"] == parseJSON(startedInput), begin["input"].toString());
		assert(end["type"].str == "item/completed" && end["item_id"].str == start.item.id);
		assert(end["input"] == parseJSON(completedInput), end["input"].toString());
		assert(toolResult["type"].str == "item/result" && toolResult["item_id"].str == start.item.id);
		if (result !is null)
			assert(toolResult["tool_result"] == parseJSON(result));
		assert(events[0].raw == startLine);
		assert(events[1].raw == completionLine && events[2].raw == completionLine);
	}

	string[] v1;
	foreach (line; collaborationV1.jsonlRows)
		v1 ~= line;
	assert(v1.length == 2);
	checkPair(v1[0], v1[1], "spawnAgent",
		`{"prompt":"SPIKE_CHILD","receiverThreadIds":[],"reasoningEffort":"medium"}`,
		`{"prompt":"SPIKE_CHILD","receiverThreadIds":["01a22d90-2ec9-7bf0-802f-a2e4aae6e4bd"],"model":"codex-mini-latest","reasoningEffort":"medium"}`,
		`{"agentsStates":{"01a22d90-2ec9-7bf0-802f-a2e4aae6e4bd":{"status":"pendingInit"}}}`);

	string[] v2;
	foreach (line; collaborationV2.jsonlRows)
		v2 ~= line;
	auto kinds = ["started", "completed", "interacted", "interacted", "interrupted"];
	assert(v2.length == kinds.length * 2);
	foreach (i, kind; kinds)
	{
		auto input = `{"kind":"` ~ kind
			~ `","agentThreadId":"01a22d90-2ed2-7dc2-bc9b-79149dde99b8","agentPath":"/root/spike_child"}`;
		checkPair(v2[i * 2], v2[i * 2 + 1], "subAgentActivity", input, input);
	}
}

// A V2 child can report completion after the owner turn already ended.
unittest
{
	import std.json : parseJSON;
	import cydo.agent.drivers.codex.thread_items_fixtures : collaborationOwnerTurnsV2;
	import cydo.foundation.text.jsonl : jsonlRows;

	@JSONPartial static struct Notification { string method; JSONFragment params; }

	auto session = new CodexSession(cast(AppServerProcess) null, 1, SessionConfig.init, "SYSTEM");
	session.onLiveTurn = (string id) {};
	string[] turnEvents;
	TranslatedEvent[] events;
	session.onOutput((TranslatedEvent event) {
		events ~= event;
		auto payload = parseJSON(event.translated);
		switch (payload["type"].str)
		{
			case "turn/stop":
				auto source = parseJSON(event.raw);
				turnEvents ~= "stop " ~ source["method"].str ~ " " ~ source["params"]["turnId"].str;
				break;
			case "turn/result":
				assert(!payload["is_error"].boolean);
				turnEvents ~= event.turnBoundary.anchor ~ " " ~ payload["result"].str;
				break;
			case "item/started":
			case "item/completed":
				auto item = parseJSON(event.raw)["params"]["item"];
				if (item["type"].str == "subAgentActivity")
				{
					if (payload["type"].str == "item/started")
						assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
					turnEvents ~= payload["type"].str ~ " " ~ item["kind"].str;
				}
				else if (payload["type"].str == "item/started")
					turnEvents ~= "reply " ~ item["id"].str;
				break;
			default:
				break;
		}
	});

	string endedTurn;
	foreach (line; collaborationOwnerTurnsV2.jsonlRows)
	{
		auto notification = jsonParse!Notification(line);
		auto params = notification.params.json;
		switch (notification.method)
		{
			case "turn/started":
				// As accepting the turn/start response does.
				session.turnInProgress = true;
				session.handleTurnStarted(TurnRef(jsonParse!TurnStartedParams(params).turn.id), line);
				break;
			case "item/started":
				auto started = jsonParse!ItemStartedParams(params);
				session.handleItemStarted(started, line);
				if (started.item.type == "subAgentActivity")
					assert(endedTurn.length > 0 && started.turnId == endedTurn);
				break;
			case "item/agentMessage/delta":
				session.handleDelta(jsonParse!DeltaParams(params), "text_delta", line);
				break;
			case "item/completed":
				auto completed = jsonParse!ItemCompletedParams(params);
				session.handleItemCompleted(completed, line);
				if (completed.item.type == "subAgentActivity")
					assert(endedTurn.length > 0 && parseJSON(params)["turnId"].str == endedTurn);
				break;
			case "thread/tokenUsage/updated":
				session.handleTokenUsageUpdated(jsonParse!TokenUsageUpdatedParams(params), line);
				break;
			case "turn/completed":
				auto turn = jsonParse!TurnCompletedParams(params);
				session.handleTurnCompleted(turn, line);
				endedTurn = turn.turn.id;
				break;
			default:
				assert(false, notification.method);
		}
	}
	enum firstTurn = "01a22d90-2e7f-7cf0-94ae-342972025f2a";
	enum nextTurn = "01a22d90-2f51-7070-87c7-62203a487821";
	assert(turnEvents == [
		"reply msg_mock_00001",
		"stop thread/tokenUsage/updated " ~ firstTurn, "through:" ~ firstTurn ~ " SPIKE_PARENT reply",
		"item/started completed", "item/completed completed",
		"stop item/started " ~ nextTurn, "reply msg_mock_00003",
		"stop thread/tokenUsage/updated " ~ nextTurn, "through:" ~ nextTurn ~ " SPIKE_FOLLOW released",
	], to!string(turnEvents));
	assert(assistantRows(events) == [
		["msg_mock_00001"], ["subagent-completed-01a22d90-2ed7-7bc1-8d32-59c677fd2858"], ["msg_mock_00003"],
	]);
}

version (unittest) package(cydo) final class CodexChildRouteFixture
{
	import cydo.agent.drivers.codex.app_server : CodexServerRouter, CodexServerOwner;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.agent.contract : TaskResource;

	enum ownerTid = 1;
	CodexAgent agent;
	TestCodexConnection connection;
	AppServerProcess server;
	CodexSession owner;
	CodexServerRouter router;
	TranslatedEvent[][string] output;
	ResourceDiscovery[] discoveries;
	int[string] staleHistory;

	this(string ownerId)
	{
		agent = new CodexAgent;
		agent.setSystemKeyword("SYSTEM");
		connection = new TestCodexConnection;
		server = makeTestAppServerProcess(connection);
		owner = agent.makeSession(server, ownerTid, SessionConfig.init, RouteOwnerKind.task);
		owner.onLiveTurn = (string) {};
		SessionThreadStartResult opened;
		opened.thread.id = ownerId;
		opened.model = "model";
		owner.onThreadStarted(Sourced!SessionThreadStartResult(opened, ""), ownerId, "/work");
		owner.onOutput = (TranslatedEvent event) { output[ownerId] ~= event; };
		owner.onResourceDiscovered = (ref ResourceDiscovery report) {
			assert(report.parentId is null);
			return accept(report);
		};
		router = server.makeRouter();
	}

	void delegate() reserveOperation()
	{
		auto reservation = server.reserveOperationRouteTid();
		return () => server.cancelOperationRouteReservation(reservation);
	}

	void exitAppServer()
	{
		server.confirmedExit(1);
	}

	bool hasThreadRoute(string threadId)
	{
		return server.hasThreadRouteForTest(threadId);
	}

	CodexSession attach(ResourceDiscovery identity)
	{
		auto id = identity.resource.id;
		auto route = cast(CodexSession) owner.attachResource(identity);
		assert(route !is null && server.hasThreadRouteForTest(id));
		route.onLiveTurn = (string) {};
		route.onOutput = (TranslatedEvent event) { output[id] ~= event; };
		route.onResourceHistoryStale = () { ++staleHistory[id]; };
		route.onResourceDiscovered = (ref ResourceDiscovery report) {
			assert(report.parentId == id);
			return accept(report);
		};
		return route;
	}

	private bool accept(ref ResourceDiscovery report)
	{
		assert(report.runId is null && report.toolUseId is null);
		assert(report.resource.kind == TaskResourceKind.codex_thread && report.title.length);
		discoveries ~= report;
		attach(report);
		return true;
	}

	void status(string threadId, string type)
	{
		connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"`
			~ threadId ~ `","status":{"type":"` ~ type ~ `"}}}`);
	}

	void play(string capture, string ownerId, string grandchildId = null)
	{
		import std.algorithm : startsWith;
		import cydo.foundation.testing : drainNextTicks;
		import cydo.foundation.text.jsonl : jsonlRows;

		@JSONPartial static struct Notification
		{
			@JSONOptional string method;
			@JSONOptional JSONFragment params;
		}

		foreach (line; capture.jsonlRows)
		{
			if (line.startsWith(">>> "))
				continue;
			if (line.startsWith("<<< "))
				line = line[4 .. $];
			auto rpc = jsonParse!Notification(line);
			auto params = rpc.params.json;
			switch (rpc.method)
			{
				case "turn/started":
					auto started = jsonParse!TurnStartedParams(params);
					if (started.threadId == ownerId)
					{
						// Accepted turn/start RPC response.
						owner.turnInProgress = true;
						owner.observedTurn_.id = started.turn.id;
					}
					else
						assert(server.hasThreadRouteForTest(started.threadId)
							|| started.threadId == grandchildId);
					router.dispatch(codexWireRequest(line)).ignoreResult();
					break;
				case "item/started":
					auto started = jsonParse!ItemStartedParams(params);
					if (started.threadId == ownerId && started.item.type == "userMessage")
					{
						auto prompt = userMessageText(started.item);
						auto submission = new CodexSession.PendingMessage(prompt, started.item.clientId,
							started.item.clientId is null);
						submission.promise.ignoreResult();
						owner.fulfillSubmission(submission);
						owner.expectedEchoMessages_ ~= submission;
					}
					router.dispatch(codexWireRequest(line)).ignoreResult();
					break;
				case "item/agentMessage/delta":
					router.dispatch(codexWireRequest(line)).ignoreResult();
					break;
				case "item/completed":
					router.dispatch(codexWireRequest(line)).ignoreResult();
					break;
				case "thread/tokenUsage/updated":
					router.dispatch(codexWireRequest(line)).ignoreResult();
					break;
				case "turn/completed":
					auto completed = jsonParse!TurnCompletedParams(params);
					router.dispatch(codexWireRequest(line)).ignoreResult();
					if (completed.threadId == grandchildId)
					{
						drainNextTicks();
						return;
					}
					break;
				default:
					break;
			}
			drainNextTicks();
		}
	}

	string[] results(string id)
	{
		@JSONPartial static struct Result
		{
			string type;
			@JSONOptional string result;
		}

		string[] result;
		foreach (event; output.get(id, null))
		{
			auto parsed = jsonParse!Result(event.translated);
			if (parsed.type == "turn/result")
				result ~= parsed.result;
		}
		return result;
	}
}

@("Codex owner publishes the original wire line for every derived event")
unittest
{
	import cydo.protocol : ItemDeltaEvent;

	auto f = new CodexChildRouteFixture("owner");
	f.status("owner", "active");

	void expect(string line, string[] types...)
	{
		auto before = f.output.get("owner", null).length;
		f.connection.receiveNotification(line);
		auto events = f.output["owner"][before .. $];
		assert(events.length == types.length, line);
		foreach (i, ref event; events)
		{
			assert(translatedEventHead(event.translated).type == types[i], event.translated);
			assert(event.raw == line, event.translated);
		}
	}

	expect(`{"method":"turn/started","params":{"threadId":"owner","turn":{"id":"a","rootTurnId":"a","itemsView":"notLoaded"}},"emittedAtMs":1}`,
		"turn/working");
	expect(`{"method":"item/started","params":{"threadId":"owner","turnId":"a","item":{ "type":"reasoning", "id":"th\u0069nking", "summary":[ ] }},"emittedAtMs":2}`,
		"item/started");
	expect(`{"method":"item/reasoning/summaryPartAdded","params":{"threadId":"owner","turnId":"a","itemId":"thinking","summaryIndex":1},"emittedAtMs":3}`,
		"item/delta");
	auto separator = jsonParse!ItemDeltaEvent(f.output["owner"][$ - 1].translated);
	assert(separator.item_id == "thinking" && separator.delta_type == "thinking_delta" && separator.content == "\n\n");
	expect(`{"method":"item/reasoning/textDelta","params":{"threadId":"owner","turnId":"a","itemId":"thinking","delta":"thought"},"emittedAtMs":4}`,
		"item/delta");
	expect(`{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"owner","turnId":"a","itemId":"thinking","delta":"summary"},"emittedAtMs":5}`,
		"item/delta");
	expect(`{"method":"item/commandExecution/outputDelta","params":{"threadId":"owner","turnId":"a","itemId":"command","delta":"output"},"emittedAtMs":6}`,
		"item/delta");
	expect(`{"method":"item/fileChange/outputDelta","params":{"threadId":"owner","turnId":"a","itemId":"change","delta":"output"},"emittedAtMs":7}`,
		"item/delta");
	expect(`{"method":"item/started","params":{"threadId":"owner","turnId":"a","item":{"type":"agentMessage","id":"reply","text":""}},"emittedAtMs":8}`,
		"item/started");
	expect(`{"method":"item/agentMessage/delta","params":{"threadId":"owner","turnId":"a","itemId":"reply","delta":"Done"},"emittedAtMs":9}`,
		"item/delta");
	expect(`{"method":"item/completed","params":{"threadId":"owner","turnId":"a","item":{"type":"agentMessage","id":"reply","text":"Done"},"contentTokenCount":1},"emittedAtMs":10}`,
		"item/completed");
	expect(`{"method":"thread/compacted","params":{"threadId":"owner","turnId":"a"},"emittedAtMs":11}`,
		"session/compacted");
	expect(`{"method":"error","params":{"threadId":"owner","turnId":"a","willRetry":true,"error":{"message":"retry"}},"emittedAtMs":12}`,
		"cydo/task_diagnostic");
	expect(`{"method":"warning","params":{"threadId":"owner","turnId":"a","message":"warning"},"emittedAtMs":13}`,
		"cydo/task_diagnostic");
	expect(`{"method":"configWarning","params":{"summary":"warning","details":null},"emittedAtMs":14}`,
		"cydo/task_diagnostic");
	expect(`{"method":"turn/completed","params":{"threadId":"owner","turn":{"id":"a","items":[],"itemsView":"summary","status":"completed"}},"emittedAtMs":15}`,
		"turn/stop", "turn/result");
}

@("Codex read-only child routes report busy and reject prompts")
unittest
{
	import core.exception : AssertError;
	import cydo.agent.contract : TaskResource;
	import std.exception : assertThrown;

	auto f = new CodexChildRouteFixture("owner");
	auto route = f.attach(ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	assert(route.inputState == InputState.busy);
	assertThrown!AssertError(route.sendMessage([ContentBlock("text", "unexpected")], "nonce"));
	assert(f.connection.sentMessages.length == 0);
}

@("The V2 child route receives its own turns, including interruption")
unittest
{
	import std.algorithm : canFind, startsWith;
	import cydo.foundation.text.jsonl : jsonlRows;

	enum owner = "01a22d90-2e6d-7ea2-9ee1-b3c5847cf777";
	enum child = "01a22d90-2ed2-7dc2-bc9b-79149dde99b8";
	auto f = new CodexChildRouteFixture(owner);
	enum capture = import("codex-child/v2.jsonl");
	f.play(capture, owner);

	assert(f.discoveries.length == 1 && f.discoveries[0].resource.id == child);
	assert(f.results(owner) == ["SPIKE_PARENT reply", "SPIKE_FOLLOW released",
		"SPIKE_SEND reply", "SPIKE_TOOL_INTERRUPT reply"]);
	assert(f.results(child).length == 2 && f.results(child)[0] == "SPIKE_CHILD reply");
	assert(finalItemTexts(f.output[child]).values.canFind("SPIKE_CHILD reply"));
	assert(!finalItemTexts(f.output[owner]).values.canFind("SPIKE_CHILD reply"));
	@JSONPartial static struct EventType { string type; }
	@JSONPartial static struct NativeTurn
	{
		string method;
		@JSONPartial static struct Params { string threadId; TurnRef turn; }
		Params params;
	}
	string[string][string] nativeTurns;
	foreach (line; capture.jsonlRows)
	{
		if (line.startsWith("<<< "))
			line = line[4 .. $];
		if (line.startsWith(`{"method":"turn/started"`) || line.startsWith(`{"method":"turn/completed"`))
		{
			auto turn = jsonParse!NativeTurn(line);
			if (turn.params.threadId == child)
				nativeTurns[turn.params.turn.id][turn.method] = line;
		}
	}
	size_t sourceCount;
	foreach (event; f.output[child])
		if (jsonParse!EventType(event.translated).type == "turn/result")
		{
			auto source = jsonParse!RawHistorySource(event.raw);
			assert(source.cydo_attached.length == 1);
			auto started = jsonParse!NativeTurn(source.cydo_attached[0].json);
			auto completed = jsonParse!NativeTurn(source.cydo_primary.json);
			assert(started.method == "turn/started" && completed.method == "turn/completed");
			assert(started.params.threadId == child && completed.params.threadId == child);
			assert(started.params.turn.id == completed.params.turn.id);
			assert(source.cydo_primary.json == nativeTurns[completed.params.turn.id][completed.method]);
			assert(source.cydo_attached[0].json == nativeTurns[started.params.turn.id][started.method]);
			++sourceCount;
		}
	assert(sourceCount == 2);
	assert(f.connection.sentMessages.length == 0);

	auto completionStops = new CodexChildRouteFixture(owner);
	string withoutUsage;
	foreach (line; capture.jsonlRows)
		if (!line.startsWith(`{"method":"thread/tokenUsage/updated"`))
			withoutUsage ~= line ~ "\n";
	completionStops.play(withoutUsage, owner);
	auto events = completionStops.output[child];
	bool sawCompletionStop;
	foreach (i, event; events[0 .. $ - 1])
		if (jsonParse!EventType(event.translated).type == "turn/stop"
			&& jsonParse!EventType(events[i + 1].translated).type == "turn/result")
		{
			assert(event.raw == events[i + 1].raw);
			auto source = jsonParse!RawHistorySource(event.raw);
			auto completed = jsonParse!NativeTurn(source.cydo_primary.json);
			assert(source.cydo_primary.json == nativeTurns[completed.params.turn.id]["turn/completed"]);
			assert(source.cydo_attached[0].json == nativeTurns[completed.params.turn.id]["turn/started"]);
			sawCompletionStop = true;
		}
	assert(sawCompletionStop);
}

@("A V1 delegated prompt is published on the child route without correlation")
unittest
{
	import cydo.protocol : ItemStartedEvent, extractContentText;
	@JSONPartial static struct EventType { string type; }

	enum owner = "01a22d90-2e4f-7621-a32f-6eb1365cec20";
	enum child = "01a22d90-2ec9-7bf0-802f-a2e4aae6e4bd";
	auto f = new CodexChildRouteFixture(owner);
	f.play(import("codex-child/v1.jsonl"), owner);

	assert(f.discoveries.length == 1 && f.discoveries[0].resource.id == child);
	assert(f.results(owner) == ["SPIKE_PARENT reply"]);
	assert(f.results(child).length == 3 && f.results(child)[0] == "SPIKE_CHILD reply");
	string[] prompts;
	foreach (event; f.output[child])
		if (jsonParse!EventType(event.translated).type == "item/started")
		{
			auto item = jsonParse!ItemStartedEvent(event.translated);
			if (item.item_type == "user_message")
			{
				assert(item.correlation_id is null);
				prompts ~= extractContentText(item.content);
			}
		}
	assert(prompts == ["SPIKE_CHILD", "SPIKE_DIRECT", "SPIKE_INTERRUPT"], toJson(prompts));
}

@("A nested V1 discovery attaches the grandchild after its native turn start")
unittest
{

	enum owner = "01a226c8-d971-7153-a970-15754f74eb07";
	enum child = "01a226c8-db15-79d1-8435-e3edb1a1e409";
	enum grandchild = "01a226c8-dc18-7e10-bfa0-9f2ea269b01a";
	auto f = new CodexChildRouteFixture(owner);
	f.play(import("codex-child/v1-depth-2.jsonl"), owner, grandchild);

	assert(f.discoveries.length == 2 && f.discoveries[0].resource.id == child);
	assert(f.discoveries[1].resource.id == grandchild && f.discoveries[1].parentId == child);
	assert(f.output.get(grandchild, null).length == 0);
	assert(f.staleHistory[grandchild] == 1);
}

@("An unseen Codex turn reports failure and still discovers a V2 grandchild")
unittest
{
	import cydo.agent.contract : TaskResource;

	auto f = new CodexChildRouteFixture("owner");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("missed"))) ~ "}")).ignoreResult();
	f.attach(ResourceDiscovery(resource: TaskResource(TaskResourceKind.codex_thread, "child"),
		title: "Child"));

	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"missed","item":{"type":"agentMessage","id":"reply","text":""}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("child", "reply", "missed", "partial")) ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ `{"threadId":"child","turnId":"missed","item":{"type":"agentMessage","id":"reply","text":"partial"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"missed","item":{"type":"subAgentActivity","id":"spawn",`
		~ `"kind":"started","agentThreadId":"grandchild","agentPath":"/root/grandchild"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"warning","params":` ~ toJson(WarningParams("child", "missed", "unseen warning")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"error","params":` ~ toJson(ErrorParams("child", "missed", false,
		jsonParse!SO(`{"message":"unseen error"}`))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("missed", "failed"))) ~ "}")).ignoreResult();

	assert(f.output.get("child", null).length == 0);
	assert(f.discoveries.length == 1 && f.discoveries[0].resource.id == "grandchild");
	assert(f.discoveries[0].parentId == "child");
	assert(f.staleHistory["child"] == 1);

	f.router.dispatch(codexWireRequest(
		`{"method":"warning","params":` ~ toJson(WarningParams("child", null, "thread warning")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"error","params":` ~ toJson(ErrorParams("child", null, false,
		jsonParse!SO(`{"message":"thread error"}`))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"warning","params":` ~ toJson(WarningParams("owner", "untracked", "owner warning")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"error","params":` ~ toJson(ErrorParams("owner", "untracked", false,
		jsonParse!SO(`{"message":"owner error"}`))) ~ "}")).ignoreResult();
	assert(f.output["child"].length == 2 && f.output["owner"].length == 2);
}

@("Child boundaries follow sequential turns and ignore non-current completions")
unittest
{
	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));

	auto firstEnd = TurnCompletedParams("child", Turn("first", "completed"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("first"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("unseen", "completed"))) ~ "}")).ignoreResult();
	assert(f.results("child").length == 0);
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(firstEnd) ~ "}")).ignoreResult();
	assert(f.results("child").length == 1);

	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("second"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(firstEnd) ~ "}")).ignoreResult();
	assert(f.results("child").length == 1);
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("second", "completed"))) ~ "}")).ignoreResult();
	assert(f.results("child").length == 2);
}

@("A child route attached before overlapping starts publishes only the current result and boundary")
unittest
{
	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.status("child", "active");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("old"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"old","item":{"type":"agentMessage","id":"old-answer","text":"Old reply"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("current"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("old", "failed"))) ~ "}")).ignoreResult();
	assert(f.results("child").length == 0);

	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"current","item":{"type":"agentMessage","id":"answer","text":"Current reply"}}` ~ "}"))
		.ignoreResult();
	f.status("child", "idle");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("current", "completed"))) ~ "}")).ignoreResult();
	assert(f.results("child") == ["Current reply"]);

	string[] anchors;
	foreach (event; f.output["child"])
		if (event.turnBoundary.anchor.length)
			anchors ~= event.turnBoundary.anchor;
	assert(anchors == ["through:current"]);
}

@("R8-2b: late completion leaves an attached route waiting for its current turn")
unittest
{
	import cydo.agent.session : NativeRunOutcome;

	auto f = new CodexChildRouteFixture("owner");
	NativeRunView view;
	f.server.watch("child", (NativeRunView next) { view = next; });
	f.status("child", "active");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("old"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("current"))) ~ "}")).ignoreResult();
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("old", "failed"))) ~ "}")).ignoreResult();
	assert(view == NativeRunView(true) && f.staleHistory.get("child", 0) == 0);

	f.status("child", "idle");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("current", "failed"))) ~ "}")).ignoreResult();
	assert(view == NativeRunView(false, NativeRunOutcome.failed));
	assert(f.staleHistory["child"] == 1);
}

@("Codex publishes routed context usage without an open assistant row")
unittest
{
	auto f = new CodexChildRouteFixture("owner");
	f.status("owner", "active");
	replayCodexStart(f, "owner", "t", "t");
	auto before = f.output.get("owner", null).length;

	string push(string thread, string window)
	{
		auto raw = `{"method":"thread/tokenUsage/updated","params":{"threadId":"` ~ thread
			~ `","turnId":"t","tokenUsage":{"total":{"totalTokens":7000},"last":{"totalTokens":4200},`
			~ `"modelContextWindow":` ~ window ~ `}}}`;
		f.connection.receiveNotification(raw);
		return raw;
	}

	auto raw = push("owner", "258400");
	auto events = f.output["owner"];
	assert(events.length == before + 1 && events[$ - 1].raw == raw);
	auto usage = translatedEventAs!SessionContextUsageEvent(events[$ - 1].translated);
	assert(usage.used_tokens.get == 4200 && usage.context_window.get == 258400);
	assert(usage.auto_compact_tokens.isNull);

	raw = push("owner", "null");
	events = f.output["owner"];
	assert(events.length == before + 2 && events[$ - 1].raw == raw);
	usage = translatedEventAs!SessionContextUsageEvent(events[$ - 1].translated);
	assert(usage.used_tokens.get == 4200 && usage.context_window.isNull);

	push("foreign", "258400");
	assert(f.output["owner"].length == before + 2 && "foreign" !in f.output);
}

@("Child item and usage notifications require a turn ID")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ItemCompletedEvent;

	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("t"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"t","item":{"type":"agentMessage","id":"reply","text":""}}` ~ "}"))
		.ignoreResult();
	auto completed = jsonParse!ItemCompletedParams(
		`{"threadId":"child","item":{"type":"agentMessage","id":"reply","text":"complete"}}`);
	string[] malformed = [
		`{"method":"item/completed","params":` ~ toJson(completed) ~ "}",
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("child", null, null, "wrong")) ~ "}",
		`{"method":"item/commandExecution/terminalInteraction","params":` ~ toJson(TerminalInteractionParams("child", "reply", "process", "wrong", "")) ~ "}",
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams("child")) ~ "}",
	];
	foreach (frame; malformed)
	{
		f.connection.receiveNotification(frame);
		drainNextTicks();
		auto diagnostic = f.output["child"][$ - 1];
		assert(translatedEventHead(diagnostic.translated).type == "cydo/task_diagnostic");
		assert(diagnostic.raw == frame);
	}
	assert(f.output["child"].length == 1 + malformed.length);
	completed.turnId = "t";
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ toJson(completed) ~ "}")).ignoreResult();
	assert(f.output["child"].length == 2 + malformed.length);
	auto published = jsonParse!ItemCompletedEvent(f.output["child"][$ - 1].translated);
	assert(published.type == "item/completed" && published.item_id == "reply");
}

@("Child admission distinguishes late items, unseen items and running usage")
unittest
{
	import cydo.protocol : ItemCompletedEvent;

	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("s"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("s", "completed"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("t"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"t","item":{"type":"agentMessage","id":"current","text":""}}` ~ "}"))
		.ignoreResult();
	auto length = f.output["child"].length;
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"unseen","item":{"type":"agentMessage","id":"unseen","text":""}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("child", "current", "unseen", "unseen")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ `{"threadId":"child","turnId":"unseen","item":{"type":"agentMessage","id":"current","text":"unseen"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/commandExecution/terminalInteraction","params":` ~ toJson(TerminalInteractionParams("child", "current", "process", "unseen", "unseen")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"warning","params":` ~ toJson(WarningParams("child", "unseen", "unseen warning")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"error","params":` ~ toJson(ErrorParams("child", "unseen", false,
		jsonParse!SO(`{"message":"unseen error"}`))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams("child", "s")) ~ "}")).ignoreResult();
	assert(f.output["child"].length == length);

	f.router.dispatch(codexWireRequest(
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams("child", "t")) ~ "}")).ignoreResult();
	assert(f.output["child"].length == length + 1);
	assert(jsonParse!SO(f.output["child"][$ - 1].translated)["type"].toJson() == `"turn/stop"`);
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"s","item":{"type":"agentMessage","id":"late","text":""}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ `{"threadId":"child","turnId":"s","item":{"type":"agentMessage","id":"late","text":"late"}}` ~ "}"))
		.ignoreResult();
	assert(f.output["child"].length == length + 3);
	auto published = jsonParse!ItemCompletedEvent(f.output["child"][$ - 1].translated);
	assert(published.type == "item/completed" && published.item_id == "late");
	f.router.dispatch(codexWireRequest(
		`{"method":"warning","params":` ~ toJson(WarningParams("child", null, "thread warning")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"error","params":` ~ toJson(ErrorParams("child", null, false,
		jsonParse!SO(`{"message":"thread error"}`))) ~ "}")).ignoreResult();
	assert(f.output["child"].length == length + 5);
}

@("Late V2 completion activity does not stop the next child turn")
unittest
{
	@JSONPartial static struct EventType { string type; }

	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("s"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("s", "completed"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("t"))) ~ "}")).ignoreResult();

	auto start = jsonParse!ItemStartedParams(
		`{"threadId":"child","turnId":"s","item":{"type":"subAgentActivity","id":"subagent-completed-grandchild-turn","kind":"completed","agentThreadId":"grandchild","agentPath":"/root/child/grandchild","startedAtMs":1,"completedAtMs":null}}`);
	auto end = jsonParse!ItemCompletedParams(
		`{"threadId":"child","turnId":"s","item":{"type":"subAgentActivity","id":"subagent-completed-grandchild-turn","kind":"completed","agentThreadId":"grandchild","agentPath":"/root/child/grandchild","startedAtMs":1,"completedAtMs":2}}`);
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ toJson(start) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ toJson(end) ~ "}")).ignoreResult();
	auto before = f.output["child"].length;
	f.router.dispatch(codexWireRequest(
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams("child", "s")) ~ "}")).ignoreResult();
	assert(f.output["child"].length == before, "historical usage must not stop the running turn");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("t", "interrupted"))) ~ "}")).ignoreResult();
	string[] emitted;
	foreach (event; f.output["child"][before .. $])
		emitted ~= jsonParse!EventType(event.translated).type;
	assert(emitted == ["turn/result"], "late subAgentActivity caused a stop for the empty next child turn");
	assert(f.results("child") == ["", ""]);
}

@("Late child items cannot consume the running turn opener or alter its result")
unittest
{
	import cydo.protocol : ItemStartedEvent;

	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));

	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("before", "completed"))) ~ "}")).ignoreResult();
	assert(f.results("child").length == 0);

	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("s"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("s", "completed"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("t"))) ~ "}")).ignoreResult();

	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"s","item":{"type":"userMessage","id":"late-user","content":[{"type":"text","text":"old prompt"}]}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"t","item":{"type":"userMessage","id":"current-user","content":[{"type":"text","text":"new prompt"}]}}` ~ "}"))
		.ignoreResult();
	auto user = jsonParse!ItemStartedEvent(f.output["child"][$ - 1].translated);
	assert(user.item_id == "current-user" && user.history_boundary.anchor == "before:t");

	auto before = f.output["child"].length;
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"t","item":{"type":"agentMessage","id":"current","text":"current turn"}}` ~ "}"))
		.ignoreResult();
	enum lateStart = `{"method":"item/started","params":{"threadId":"child","turnId":"s","item":{"type":"agentMessage","id":"late","text":"previous turn"}}}`;
	f.router.dispatch(codexWireRequest(lateStart)).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("child", "late", "s", " late delta")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("child", "current", "t", " current delta")) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ `{"threadId":"child","turnId":"s","item":{"type":"agentMessage","id":"late","text":"previous turn late delta"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/completed","params":` ~ `{"threadId":"child","turnId":"t","item":{"type":"agentMessage","id":"current","text":"current turn current delta"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("t", "completed"))) ~ "}")).ignoreResult();
	string[] emitted;
	auto events = f.output["child"][before .. $];
	foreach (event; events)
	{
		auto head = translatedEventHead(event.translated);
		emitted ~= head.item_id.length ? head.type ~ " " ~ head.item_id : head.type;
	}
	assert(emitted == ["item/started current", "turn/stop", "item/started late",
		"item/delta late", "item/delta current", "item/completed late", "item/completed current",
		"turn/result"], to!string(emitted));
	assert(events[1].raw == lateStart && events[2].raw == lateStart);
	assert(events[$ - 1].turnBoundary.anchor == "through:t");
	assert(assistantRows(events) == [["current"], ["late"]]);
	assert(f.results("child") == ["", "current turn current delta"]);
	assert(finalItemTexts(f.output["child"])["late"] == "previous turn late delta");
}

@("Starting a new child turn clears result and stop state from late output")
unittest
{
	auto f = new CodexChildRouteFixture("owner");
	f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("s"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("s", "completed"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"child","turnId":"s","item":{"type":"agentMessage","id":"late","text":"late"}}` ~ "}"))
		.ignoreResult();
	auto length = f.output["child"].length;
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("child", TurnRef("t"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("child", Turn("t", "completed"))) ~ "}")).ignoreResult();
	assert(f.output["child"].length == length + 1 && f.results("child") == ["", ""]);
}

@("Child-only routes cannot send or stop the shared app-server")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.agent.contract : TaskResource;

	auto f = new CodexChildRouteFixture("owner");
	auto route = f.attach(ResourceDiscovery(
		resource: TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	assertThrown!AssertError(route.sendMessage([ContentBlock("text", "unexpected")], "nonce"));
	assertThrown!AssertError(route.kill());
	auto caps = f.agent.capabilities(TaskResourceKind.codex_thread,
		ResourceLiveState(ownerAlive: true, resourceRunning: true, routeAttached: true));
	assert(caps.manage == ActionState.available && caps.send == ActionState.unsupported
		&& caps.stop == ActionState.unsupported);
	assert(f.connection.sentMessages.length == 0 && !f.server.dead);
}

version (unittest) package(cydo) void retireCodexResourceOwnerForTest(CodexSession session)
{
	session.server.confirmedExit(1);
}

version (unittest) package(cydo) CodexSession makeCodexResourceOwnerForTest(Session : CodexSession)(
	int tid, string threadId)
{
	void delegate(int) confirmedExit;
	auto session = makeUnattachedCodexSessionForTest!Session(tid, SessionConfig.init, confirmedExit);
	SessionThreadStartResult started;
	started.thread.id = threadId;
	started.model = "model";
	(cast(CodexSession) session).onThreadStarted(Sourced!SessionThreadStartResult(started, ""), threadId, "/work");
	return session;
}

version (unittest) package(cydo) void startCodexResourceTurnForTest(CodexSession session, string turnId)
{
	auto params = TurnStartedParams(session.currentThreadId, TurnRef(turnId));
	session.server.makeRouter().threadStatusChanged(ThreadStatusChangedParams(session.currentThreadId,
		CodexThreadStatus("active"))).ignoreResult();
	session.server.makeRouter().dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(params) ~ "}")).ignoreResult();
}

version (unittest) package(cydo) void completeCodexResourceTurnForTest(CodexSession session, string turnId)
{
	TurnCompletedParams complete;
	complete.threadId = session.currentThreadId;
	complete.turn.id = turnId;
	complete.turn.status = "completed";
	session.server.makeRouter().threadStatusChanged(ThreadStatusChangedParams(session.currentThreadId,
		CodexThreadStatus("idle"))).ignoreResult();
	session.server.makeRouter().dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(complete) ~ "}")).ignoreResult();
}

@("End unsubscribes a quiescent Codex tree synchronously and waits for closure")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	bool exited;
	f.owner.onExit = (int) { exited = true; };
	f.owner.end(EndMode.finishTurn);
	assert(!exited && f.owner.alive && !f.hasThreadRoute("owner"));
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(exited && !f.owner.alive);
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("A late V2 result item cannot delay End after the owner turn completed")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	f.owner.turnInProgress = true;
	f.status("owner", "active");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("owner", TurnRef("root"))) ~ "}")).ignoreResult();
	f.status("owner", "idle");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("owner", Turn("root", "completed"))) ~ "}")).ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"owner","turnId":"root","item":{"type":"subAgentActivity","id":"finished",`
		~ `"kind":"completed","agentThreadId":"child","agentPath":"/root/child"}}` ~ "}")).ignoreResult();
	assert(!f.owner.observedTurn_.id.length && !f.owner.turnInProgress);

	f.owner.end(EndMode.finishTurn);
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive);
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("End publishes the observed child's result before closing after idle")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	auto child = f.attach(ResourceDiscovery(
		TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
	startCodexResourceTurnForTest(f.owner, "root");
	f.status("child", "active");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"child-turn","rootTurnId":"root"}}}`);
	completeCodexResourceTurnForTest(f.owner, "root");
	f.connection.receiveNotification(`{"method":"item/started","params":{"threadId":"child","turnId":"child-turn",`
		~ `"item":{"type":"agentMessage","id":"answer","text":"Child reply"}}}`);
	f.status("child", "idle");

	bool exited;
	f.owner.onExit = (int) {
		assert(f.hasThreadRoute("child") && f.results("child") == ["Child reply"]);
		child.end(EndMode.finishTurn);
		exited = true;
	};
	f.owner.end(EndMode.finishTurn);
	drainNextTicks();
	assert(!exited && f.owner.alive && f.hasThreadRoute("child"));
	assert(f.results("child").length == 0 && f.connection.sentMessages.length == 0);

	f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"child",`
		~ `"turn":{"id":"child-turn","status":"completed"}}}`);
	drainNextTicks();
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(exited && !f.owner.alive && !f.hasThreadRoute("child"));
	f.connection.takeRequest("thread/unsubscribe");
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("End drains observed Codex members and the root before removing their routes")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TurnResultEvent;

	foreach (member; ["child", "owner"])
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		bool exited;
		f.owner.onExit = (int) { exited = true; };
		auto child = f.attach(ResourceDiscovery(
			TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));

		startCodexResourceTurnForTest(f.owner, "root");
		if (member == "child")
		{
			f.status("child", "active");
			f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"child-turn","rootTurnId":"root"}}}`);
			completeCodexResourceTurnForTest(f.owner, "root");
		}
		f.owner.end(EndMode.finishTurn);
		auto request = f.connection.takeRequest("turn/interrupt");
		auto params = jsonParse!TurnInterruptParams(toJson(request.params));
		assert(params.threadId == member && params.turnId == "");
		JsonRpcResponse reply;
		reply.result = jsonParse!SO("{}");
		f.connection.respond(request, reply);
		assert(f.owner.alive && f.owner.inputClosed && !exited);

		f.status(member, "idle");
		drainNextTicks();
		assert(f.owner.alive && !exited && f.hasThreadRoute(member));
		auto turn = member == "child" ? "child-turn" : "root";
		f.router.dispatch(codexWireRequest(
			`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams(member, Turn(turn, "interrupted"))) ~ "}")).ignoreResult();
		drainNextTicks();
		f.connection.receiveThreadClosed("owner");
		drainNextTicks();
		assert(exited && !f.owner.alive && !f.hasThreadRoute("owner"));
		assert(jsonParse!TurnResultEvent(f.output[member][$ - 1].translated).end_reason == "interrupted");
		assert(f.server.state == AppServerProcess.State.ready);
		child.end(EndMode.finishTurn);
	}
}

version (unittest) private void checkEndDuringCodexTurnStart(bool runningChild, bool lateMismatch = false)
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import cydo.protocol : ItemStartedEvent, TurnResultEvent;

	auto f = new CodexChildRouteFixture("owner");
	CodexSession child;
	string[] titles;
	if (runningChild)
	{
		child = f.attach(ResourceDiscovery(
			TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
		startCodexResourceTurnForTest(f.owner, "previous");
		f.status("child", "active");
		f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child",`
			~ `"turn":{"id":"child-turn","rootTurnId":"previous"}}}`);
		completeCodexResourceTurnForTest(f.owner, "previous");
	}
	else
	{
		runCodexOneShot(f.server, "Generate a title", "model", "low", "/work")
			.then((string title) { titles ~= title; },
				(Exception error) { assert(false, error.msg); }).ignoreResult();
		drainNextTicks();
		f.connection.respond(f.connection.takeRequest("thread/start"),
			oneShotPoolResult(`{"thread":{"id":"title"}}`));
		drainNextTicks();
		f.connection.respond(f.connection.takeRequest!TurnStartParams("turn/start", "Generate a title"),
			oneShotPoolResult(`{"turn":{"id":"title-turn"}}`));
		f.status("title", "active");
		f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"title",`
			~ `"turn":{"id":"title-turn","rootTurnId":"title-turn"}}}`);
		drainNextTicks();
	}

	bool exited;
	f.owner.onExit = (int) {
		auto result = f.output["owner"][$ - 1];
		assert(result.turnBoundary.anchor.length == 0);
		assert(jsonParse!TurnResultEvent(result.translated).end_reason == "interrupted");
		if (child !is null)
			child.end(EndMode.finishTurn);
		exited = true;
	};
	auto submission = new TestSubmissionOutcome(f.owner.sendMessage(
		[ContentBlock("text", "prompt")], "nonce"));
	auto start = f.connection.takeRequest!TurnStartParams("turn/start", "prompt");
	assert(jsonParse!TurnStartParams(toJson(start.params)).threadId == "owner");

	// The driver receives finishTurn when the repeated End starts closing.
	f.owner.end(EndMode.finishTurn);
	drainNextTicks();
	assert(!exited && f.owner.alive && f.owner.inputClosed && f.hasThreadRoute("owner"));
	assert(submission.acceptedCount == 0 && submission.rejectedCount == 0);
	if (runningChild)
	{
		auto interrupt = f.connection.takeRequest("turn/interrupt");
		assert(jsonParse!TurnInterruptParams(toJson(interrupt.params)) == TurnInterruptParams("child", ""));
		f.connection.respond(interrupt, oneShotPoolResult("{}"));
	}
	assert(f.connection.sentMessages.length == 0);

	f.status("owner", "active");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"owner",`
		~ `"turn":{"id":"root","rootTurnId":"root"}}}`);
	f.connection.receiveNotification(`{"method":"item/started","params":{"threadId":"owner","turnId":"root",`
		~ `"item":{"id":"echo","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"}]}}}`);
	if (runningChild)
		f.connection.respond(start, oneShotPoolResult(`{"turn":{"id":"root"}}`));
	drainNextTicks();
	assert(submission.acceptedCount == 1 && submission.rejectedCount == 0);
	size_t echoes;
	foreach (event; f.output["owner"])
		if (jsonParse!SO(event.translated)["type"].toJson() == `"item/started"`)
		{
			auto item = jsonParse!ItemStartedEvent(event.translated);
			if (item.correlation_id == "nonce")
				++echoes;
		}
	assert(echoes == 1);
	auto interrupt = f.connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(interrupt.params)) == TurnInterruptParams("owner", ""));
	f.connection.respond(interrupt, oneShotPoolResult("{}"));

	f.status("owner", "idle");
	drainNextTicks();
	assert(!exited && f.hasThreadRoute("owner") && f.connection.sentMessages.length == 0);
	f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"owner",`
		~ `"turn":{"id":"root","status":"interrupted"}}}`);
	drainNextTicks();
	if (runningChild)
	{
		assert(!exited && f.hasThreadRoute("owner") && f.hasThreadRoute("child"));
		f.status("child", "idle");
		f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"child",`
			~ `"turn":{"id":"child-turn","status":"interrupted"}}}`);
		drainNextTicks();
	}
	assert(!exited && f.owner.alive && !f.hasThreadRoute("owner"));
	if (runningChild)
	{
		assert(f.server.state == AppServerProcess.State.retiring);
		f.server.confirmedExit(0);
	}
	else
		f.connection.receiveThreadClosed("owner");
	drainNextTicksAndDueTimers();
	assert(exited && !f.owner.alive);
	auto unsubscribe = f.connection.takeRequest("thread/unsubscribe");
	assert(jsonParse!ThreadUnsubscribeParams(toJson(unsubscribe.params)).threadId == "owner");
	if (runningChild)
	{
		assert(!f.hasThreadRoute("child"));
	}
	else
	{
		assert(f.server.state == AppServerProcess.State.ready && f.hasThreadRoute("title"));
		assert(titles.length == 0 && f.connection.sentMessages.length == 0);
		const delivered = f.output["owner"].length;
		f.connection.respond(start, oneShotPoolResult(lateMismatch
			? `{"turn":{"id":"wrong"}}` : `{"turn":{"id":"root"}}`));
		drainNextTicks();
		assert(!f.owner.alive && !f.hasThreadRoute("owner"));
		assert(f.output["owner"].length == delivered && f.connection.sentMessages.length == 0);
		f.connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"title",`
			~ `"turnId":"title-turn","item":{"id":"title-answer","type":"agentMessage","text":"Title"}}}`);
		f.status("title", "idle");
		f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"title",`
			~ `"turn":{"id":"title-turn","status":"completed"}}}`);
		drainNextTicks();
		assert(titles == ["Title"]);
		unsubscribe = f.connection.takeRequest("thread/unsubscribe");
		assert(jsonParse!ThreadUnsubscribeParams(toJson(unsubscribe.params)).threadId == "title");
	}
	assert(f.connection.sentMessages.length == 0);
}

@("Repeated End drains a written Codex turn/start while a child is running")
unittest
{
	checkEndDuringCodexTurnStart(true);
}

@("Repeated End drains a written Codex turn/start while only a one-shot keeps the host alive")
unittest
{
	checkEndDuringCodexTurnStart(false);
	checkEndDuringCodexTurnStart(false, true);
}

@("End settles when the written Codex turn/start is rejected before native activity")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	auto submission = new TestSubmissionOutcome(f.owner.sendMessage(
		[ContentBlock("text", "prompt")], "nonce"));
	auto start = f.connection.takeRequest!TurnStartParams("turn/start", "prompt");

	f.owner.end(EndMode.finishTurn);
	drainNextTicks();
	assert(f.owner.alive && f.hasThreadRoute("owner"));
	assert(submission.rejectedCount == 0 && f.connection.sentMessages.length == 0);

	JsonRpcResponse reply;
	reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "start rejected");
	f.connection.respond(start, reply);
	drainNextTicks();
	assert(submission.acceptedCount == 0 && submission.rejectedCount == 1);
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive && !f.hasThreadRoute("owner") && f.results("owner").length == 0);
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("End waits for unclaimed activity and settles an unsubscribed Codex child on idle")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	startCodexResourceTurnForTest(f.owner, "root");
	completeCodexResourceTurnForTest(f.owner, "root");
	auto invalid = TurnStartedParams("unclaimed", TurnRef("child"));
	invalid.turn.rootTurnId = "unknown";
	bool rejected;
	f.router.dispatch(codexWireRequest(`{"method":"turn/started","params":`
		~ toJson(invalid) ~ "}")).then((JsonRpcResponse response) { rejected = response.isError; }).ignoreResult();
	drainNextTicks();
	assert(rejected);
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("one-shot", TurnRef("title"))) ~ "}")).ignoreResult();
	f.status("one-shot", "active");
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":` ~ toJson(TurnStartedParams("other", TurnRef("other-root"))) ~ "}")).ignoreResult();
	f.status("other", "active");
	f.status("child", "active");
	f.owner.end(EndMode.finishTurn);
	assert(f.owner.alive && f.connection.sentMessages.length == 0);

	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"child-turn","rootTurnId":"root"}}}`);
	auto request = f.connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(request.params)) == TurnInterruptParams("child", ""));
	JsonRpcResponse reply;
	reply.result = jsonParse!SO("{}");
	f.connection.respond(request, reply);

	f.status("child", "idle");
	f.status("child", "active");
	drainNextTicks();
	assert(f.owner.alive);
	request = f.connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(request.params)) == TurnInterruptParams("child", ""));
	f.connection.respond(request, reply);

	f.status("child", "idle");
	drainNextTicks();
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive && f.server.state == AppServerProcess.State.ready);
	f.connection.takeRequest("thread/unsubscribe");
	// The prior root association suffices before the new turn/start.
	f.status("child", "active");
	request = f.connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(request.params)) == TurnInterruptParams("child", ""));
	f.connection.respond(request, reply);
	f.status("child", "idle");
	f.server.registerSession("owner", f.owner.asRouteTarget(), root: true, resumesTask: true);
	f.status("child", "active");
	assert(f.connection.sentMessages.length == 0);
}

@("A failed Codex drain interrupt reports a warning and confirmed Kill settles End")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity;

	auto f = new CodexChildRouteFixture("owner");
	startCodexResourceTurnForTest(f.owner, "root");
	completeCodexResourceTurnForTest(f.owner, "root");
	f.status("child", "active");
	f.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"child-turn","rootTurnId":"root"}}}`);
	f.owner.end(EndMode.finishTurn);
	auto request = f.connection.takeRequest("turn/interrupt");
	JsonRpcResponse reply;
	reply.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "submission failed");
	f.connection.respond(request, reply);
	drainNextTicks();
	assert(f.owner.alive && f.owner.inputClosed);
	auto warning = jsonParse!TaskDiagnosticEvent(f.output["owner"][$ - 1].translated);
	assert(warning.severity == TaskDiagnosticSeverity.warning
		&& warning.body == "Could not interrupt Codex child thread child: submission failed");
	f.status("child", "active");
	f.connection.takeRequest("turn/interrupt");
	f.owner.kill();
	f.exitAppServer();
	drainNextTicksAndDueTimers();
	assert(!f.owner.alive);
}

// Round 10 Codex notification replays.

version (unittest) private string[][] transcriptRows(const TranslatedEvent[] events)
{
	import std.array : insertInPlace;

	string[][] rows;
	bool open;
	foreach (ref event; events)
	{
		auto head = translatedEventHead(event.translated);
		if (head.type == "turn/stop" || head.type == "turn/result")
			open = false;
		if (head.type != "item/started")
			continue;
		if (head.item_type == "user_message")
			rows.insertInPlace(rows.length - cast(size_t) open, ["user:" ~ head.item_id]);
		else
		{
			if (!open)
				rows ~= [head.item_id];
			else
				rows[$ - 1] ~= head.item_id;
			open = true;
		}
	}
	return rows;
}

version (unittest) private string[][] assistantRows(const TranslatedEvent[] events)
{
	import std.algorithm : filter, startsWith;
	import std.array : array;

	return transcriptRows(events).filter!(row => !row[0].startsWith("user:")).array;
}

version (unittest) private string replayCodexStart(CodexChildRouteFixture f,
	string thread, string turn, string rootTurn)
{
	auto line = `{"method":"turn/started","params":{"threadId":"`
		~ thread ~ `","turn":{"id":"` ~ turn ~ `","rootTurnId":"` ~ rootTurn ~ `"}}}`;
	f.connection.receiveNotification(line);
	return line;
}

version (unittest) private void replayCodexCompletion(CodexChildRouteFixture f,
	string thread, string turn, string status = "interrupted")
{
	f.connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"`
		~ thread ~ `","turn":{"id":"` ~ turn ~ `","status":"` ~ status ~ `"}}}`);
}

version (unittest) private void acceptReplayInterrupt(CodexChildRouteFixture f, string thread)
{
	auto request = f.connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(request.params)) == TurnInterruptParams(thread, ""));
	f.connection.respond(request, oneShotPoolResult("{}"));
}

version (unittest) private string replayCodexEcho(CodexChildRouteFixture f, string turn,
	string item, string nonce, string text)
{
	auto line = `{"method":"item/started","params":{"threadId":"owner",`
		~ `"turnId":"` ~ turn ~ `","item":{"id":"` ~ item ~ `","type":"userMessage","clientId":"`
		~ nonce ~ `","content":[{"type":"text","text":"` ~ text ~ `"}]}}}`;
	f.connection.receiveNotification(line);
	return line;
}

@("End drains an accepted Codex steer discarded by interruption")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (replyAfterCompletion; [false, true])
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		f.status("owner", "active");
		replayCodexStart(f, "owner", "A", "A");
		auto outcome = new TestSubmissionOutcome(f.owner.sendMessage(
			[ContentBlock("text", "queued steer")], "steer-nonce"));
		auto steer = f.connection.takeRequest!TurnStartParams("turn/start", "queued steer");
		assert(jsonParse!TurnStartParams(toJson(steer.params)).clientUserMessageId == "steer-nonce");
		auto reply = oneShotPoolResult(`{"turn":{"id":"A"}}`);
		if (!replyAfterCompletion)
			f.connection.respond(steer, reply);
		drainNextTicks();
		assert(outcome.acceptedCount == (replyAfterCompletion ? 0 : 1));

		f.owner.end(EndMode.finishTurn);
		acceptReplayInterrupt(f, "owner");
		f.status("owner", "idle");
		drainNextTicks();
		assert(f.owner.alive && f.hasThreadRoute("owner"));

		replayCodexCompletion(f, "owner", "A");
		drainNextTicks();
		if (replyAfterCompletion)
		{
			assert(f.owner.alive && f.hasThreadRoute("owner"));
			f.connection.respond(steer, reply);
			drainNextTicks();
		}
		assert(outcome.acceptedCount == 1 && outcome.rejectedCount == 0);
		f.connection.receiveThreadClosed("owner");
		drainNextTicks();
		assert(!f.owner.alive && !f.hasThreadRoute("owner"));
		assert(f.output["owner"][$ - 1].turnBoundary.anchor.length == 0);
		f.connection.takeRequest("thread/unsubscribe");
		assert(f.connection.sentMessages.length == 0);
	}
}

@("End interrupts a superseding Codex turn while the thread stays active")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	f.status("owner", "active");
	replayCodexStart(f, "owner", "A", "A");

	f.owner.end(EndMode.finishTurn);
	acceptReplayInterrupt(f, "owner");
	drainNextTicks();
	replayCodexStart(f, "owner", "B", "B");
	acceptReplayInterrupt(f, "owner");

	f.status("owner", "idle");
	auto outputCount = f.output["owner"].length;
	replayCodexCompletion(f, "owner", "A");
	drainNextTicks();
	assert(f.owner.alive && f.hasThreadRoute("owner"));
	auto released = f.output["owner"][outputCount .. $];
	assert(released.length == 2);
	assert(translatedEventHead(released[0].translated).type == "turn/result");
	assert(translatedEventHead(released[1].translated).type == "turn/working");
	assert(f.connection.sentMessages.length == 0);

	replayCodexCompletion(f, "owner", "B");
	drainNextTicks();
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive && !f.hasThreadRoute("owner"));
	assert(f.output["owner"][$ - 1].turnBoundary.anchor.length == 0);
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("A one-shot keeps the Codex stop policy active across overlapping descendant turns")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	string[] titles;
	runCodexOneShot(f.server, "Generate a title", "model", "low", "/work")
		.then((string title) { titles ~= title; },
			(Exception error) { assert(false, error.msg); }).ignoreResult();
	drainNextTicks();
	f.connection.respond(f.connection.takeRequest("thread/start"),
		oneShotPoolResult(`{"thread":{"id":"title"}}`));
	drainNextTicks();
	f.connection.respond(f.connection.takeRequest!TurnStartParams("turn/start", "Generate a title"),
		oneShotPoolResult(`{"turn":{"id":"title-turn"}}`));
	f.status("title", "active");
	replayCodexStart(f, "title", "title-turn", "title-turn");
	drainNextTicks();

	f.status("owner", "active");
	replayCodexStart(f, "owner", "root", "root");
	f.status("child", "active");
	replayCodexStart(f, "child", "previous", "root");
	f.status("child", "idle");
	replayCodexCompletion(f, "child", "previous", "completed");
	f.status("owner", "idle");
	replayCodexCompletion(f, "owner", "root", "completed");
	f.owner.end(EndMode.finishTurn);
	drainNextTicks();
	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive && !f.hasThreadRoute("owner") && f.hasThreadRoute("title"));
	f.connection.takeRequest("thread/unsubscribe");

	f.status("child", "active");
	acceptReplayInterrupt(f, "child");
	drainNextTicks();
	replayCodexStart(f, "child", "A", "root");
	assert(f.connection.sentMessages.length == 0);
	replayCodexStart(f, "child", "B", "root");
	acceptReplayInterrupt(f, "child");
	f.status("child", "active");
	f.status("child", "idle");
	replayCodexCompletion(f, "child", "B");
	replayCodexCompletion(f, "child", "A");
	drainNextTicks();
	assert(f.connection.sentMessages.length == 0 && titles.length == 0);

	f.connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"title",`
		~ `"turnId":"title-turn","item":{"id":"title-answer","type":"agentMessage","text":"Title"}}}`);
	f.status("title", "idle");
	replayCodexCompletion(f, "title", "title-turn", "completed");
	drainNextTicks();
	assert(titles == ["Title"]);
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.connection.sentMessages.length == 0);
}

@("A superseding Codex root turn has its own opener and result")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ItemStartedEvent;

	auto f = new CodexChildRouteFixture("owner");
	f.status("owner", "active");
	replayCodexStart(f, "owner", "A", "A");
	f.owner.sendMessage([ContentBlock("text", "first prompt")], "first-nonce").ignoreResult();
	f.connection.respond(f.connection.takeRequest("turn/start"), oneShotPoolResult(`{"turn":{"id":"A"}}`));
	replayCodexEcho(f, "A", "first-user", "first-nonce", "first prompt");
	drainNextTicks();
	assert(jsonParse!ItemStartedEvent(f.output["owner"][$ - 1].translated).history_boundary.anchor
		== "before:A");
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"owner","turnId":"A","item":{"id":"first-reply","type":"agentMessage","text":"First reply"}}` ~ "}"))
		.ignoreResult();

	auto beforeSuccessor = f.output["owner"].length;
	auto accepted = f.owner.sendMessage([ContentBlock("text", "next prompt")], "next-nonce");
	auto steer = f.connection.takeRequest("turn/start");
	assert(jsonParse!TurnStartParams(toJson(steer.params)).clientUserMessageId == "next-nonce");
	f.connection.respond(steer, oneShotPoolResult(`{"turn":{"id":"B"}}`));
	auto successorLine = replayCodexStart(f, "owner", "B", "B");
	replayCodexEcho(f, "B", "next-user", "next-nonce", "next prompt");
	bool receiptPublished;
	accepted.then((AgentSubmissionReceipt) {
		auto released = f.output["owner"][beforeSuccessor .. $];
		assert(released.length == 2);
		assert(translatedEventHead(released[0].translated).type == "turn/stop");
		assert(translatedEventHead(released[1].translated).type == "turn/result");
		receiptPublished = true;
	}).ignoreResult();
	drainNextTicks();
	assert(f.output["owner"].length == beforeSuccessor);
	replayCodexCompletion(f, "owner", "A", "completed");
	drainNextTicks();
	assert(receiptPublished && f.output["owner"][beforeSuccessor + 2].raw == successorLine);
	auto opener = jsonParse!ItemStartedEvent(f.output["owner"][$ - 1].translated);
	assert(opener.item_id == "next-user" && opener.history_boundary.anchor == "before:B");

	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":` ~ `{"threadId":"owner","turnId":"B","item":{"id":"next-reply","type":"agentMessage","text":"Next"}}` ~ "}"))
		.ignoreResult();
	f.router.dispatch(codexWireRequest(
		`{"method":"item/started","params":{"threadId":"owner","turnId":"A","item":{"id":"late-reply","type":"agentMessage","text":"Stale text"}}}`))
		.ignoreResult();
	auto beforeLateDelta = f.output["owner"].length;
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("owner", "late-reply", "A", " stale delta")) ~ "}"))
		.ignoreResult();
	assert(f.output["owner"].length == beforeLateDelta + 1);
	auto delta = translatedEventHead(f.output["owner"][$ - 1].translated);
	assert(delta.type == "item/delta" && delta.item_id == "late-reply");
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("owner", null, "A", " stale fallback")) ~ "}"))
		.ignoreResult();
	assert(f.output["owner"].length == beforeLateDelta + 1);
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams("owner", null, "B", " reply")) ~ "}")).ignoreResult();
	replayCodexCompletion(f, "owner", "A");
	f.status("owner", "idle");
	replayCodexCompletion(f, "owner", "B", "completed");
	drainNextTicks();
	assert(f.results("owner") == ["First reply", "Next reply"]);
	assert(f.output["owner"][$ - 1].turnBoundary.anchor == "through:B");
	assert(assistantRows(f.output["owner"]) == [["first-reply"], ["next-reply"], ["late-reply"]]);
}

version (unittest) private string replayCodexItem(CodexChildRouteFixture f,
	string thread, string turn, string kind, string item)
{
	auto line = `{"method":"item/` ~ kind ~ `","params":{"threadId":"`
		~ thread ~ `","turnId":"` ~ turn ~ `","item":` ~ item ~ `}}`;
	f.connection.receiveNotification(line);
	return line;
}

version (unittest) private JsonRpcRequest submitCodexSuccessor(CodexChildRouteFixture f)
{
	f.owner.sendMessage([ContentBlock("text", "next prompt")], "next-nonce").ignoreResult();
	return f.connection.takeRequest("turn/start");
}

version (unittest) private void checkCodexEchoAfterLateRow(string thread, bool echoFirst = false)
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto rootTurn = thread == "child" ? "root" : null;
	if (thread == "child")
	{
		f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
		f.status("owner", "active");
		replayCodexStart(f, "owner", rootTurn, rootTurn);
	}
	replayCodexStart(f, thread, "A", rootTurn is null ? "A" : rootTurn);
	replayCodexItem(f, thread, "A", "started", `{"id":"a1","type":"agentMessage","text":"First"}`);
	f.status(thread, "idle");
	replayCodexCompletion(f, thread, "A", "completed");
	enum late = `{"id":"late","type":"agentMessage","text":"Late"}`;
	replayCodexItem(f, thread, "A", "started", late);
	replayCodexItem(f, thread, "A", "completed", late);

	JsonRpcRequest request;
	if (thread == "owner")
		request = submitCodexSuccessor(f);

	string echo()
	{
		if (thread == "owner")
			return replayCodexEcho(f, "B", "b-user", "next-nonce", "next prompt");
		return replayCodexItem(f, thread, "B", "started",
			`{"id":"b-user","type":"userMessage","content":[{"type":"text","text":"next prompt"}]}`);
	}
	auto echoLine = echoFirst ? echo() : null;
	replayCodexStart(f, thread, "B", rootTurn is null ? "B" : rootTurn);
	if (!echoFirst)
		echoLine = echo();
	replayCodexItem(f, thread, "B", "started", `{"id":"b1","type":"agentMessage","text":"Next"}`);
	if (thread == "owner")
		f.connection.respond(request, TestCodexEchoOrder.success("B"));
	drainNextTicks();
	f.router.dispatch(codexWireRequest(
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams(thread, "B")) ~ "}")).ignoreResult();
	f.status(thread, "idle");
	replayCodexCompletion(f, thread, "B", "completed");
	drainNextTicks();

	auto events = f.output[thread];
	auto rows = transcriptRows(events);
	assert(rows == [["a1"], ["late"], ["user:b-user"], ["b1"]],
		"Codex successor echo moved ahead of the late row: " ~ to!string(rows));
	foreach (i, ref event; events)
		if (translatedEventHead(event.translated).item_id == "b-user")
		{
			assert(i > 0 && translatedEventHead(events[i - 1].translated).type == "turn/stop");
			assert(events[i - 1].raw == echoLine && event.raw == echoLine);
		}
	assert(translatedEventHead(events[$ - 2].translated).type == "turn/stop");
	assert(jsonParse!SO(events[$ - 2].raw)["method"].toJson() == `"thread/tokenUsage/updated"`);
	assert(events[$ - 1].turnBoundary.anchor == "through:B");
}

@("Codex root echo follows the earlier turn's late row")
unittest
{
	checkCodexEchoAfterLateRow("owner");
}

@("Codex root echo before turn start follows the earlier turn's late row")
unittest
{
	checkCodexEchoAfterLateRow("owner", true);
}

@("Codex child echo follows the earlier turn's late row")
unittest
{
	checkCodexEchoAfterLateRow("child");
}

@("Codex same-turn steer echo leaves its assistant row open")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	f.status("owner", "active");
	replayCodexStart(f, "owner", "B", "B");
	replayCodexItem(f, "owner", "B", "started", `{"id":"b1","type":"agentMessage","text":"First"}`);
	auto beforeEcho = f.output["owner"].length;
	f.owner.sendMessage([ContentBlock("text", "steer prompt")], "steer-nonce").ignoreResult();
	f.connection.respond(f.connection.takeRequest("turn/start"), oneShotPoolResult(`{"turn":{"id":"B"}}`));
	replayCodexEcho(f, "B", "steer-user", "steer-nonce", "steer prompt");
	drainNextTicks();
	assert(f.output["owner"].length == beforeEcho + 1);
	assert(translatedEventHead(f.output["owner"][$ - 1].translated).item_id == "steer-user");
	replayCodexItem(f, "owner", "B", "started", `{"id":"b2","type":"agentMessage","text":"Next"}`);
	assert(transcriptRows(f.output["owner"]) == [["user:steer-user"], ["b1", "b2"]]);
}

version (unittest) private TranslatedEvent[] replayCodexLateCompletion(string item, string completedItem)
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	replayCodexStart(f, "owner", "A", "A");
	replayCodexItem(f, "owner", "A", "started", item);
	f.status("owner", "idle");
	replayCodexCompletion(f, "owner", "A");
	auto request = submitCodexSuccessor(f);
	replayCodexStart(f, "owner", "B", "B");
	replayCodexEcho(f, "B", "b-user", "next-nonce", "next prompt");
	f.connection.respond(request, TestCodexEchoOrder.success("B"));
	drainNextTicks();
	f.status("owner", "idle");
	replayCodexCompletion(f, "owner", "B", "completed");
	drainNextTicks();
	auto beforeCompletion = f.output["owner"].length;
	replayCodexItem(f, "owner", "A", "completed", completedItem);
	return f.output["owner"][beforeCompletion .. $];
}

@("Codex late root command completion survives the next submission")
unittest
{
	auto events = replayCodexLateCompletion(
		`{"id":"cmd","type":"commandExecution","command":"printf late","status":"inProgress"}`,
		`{"id":"cmd","type":"commandExecution","command":"printf late","status":"completed","exitCode":0,"aggregatedOutput":"late"}`);
	assert(events.length == 2, "Expected late command completion and tool result");
	assert(translatedEventHead(events[0].translated).type == "item/completed");
	assert(translatedEventHead(events[1].translated).type == "item/result");
	foreach (ref event; events)
		assert(translatedEventHead(event.translated).item_id == "cmd");
}

@("Codex late root compaction survives the next submission")
unittest
{
	enum item = `{"id":"compact","type":"contextCompaction"}`;
	auto events = replayCodexLateCompletion(item, item);
	assert(events.length == 1, "Expected a late compaction marker without a status clear");
	assert(translatedEventHead(events[0].translated).type == "session/compacted");
}

version (unittest) private void checkLateCodexStartSplitsSuccessor(string thread)
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto rootTurn = thread == "child" ? "root" : null;
	if (thread == "child")
	{
		f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
		f.status("owner", "active");
		replayCodexStart(f, "owner", rootTurn, rootTurn);
	}
	string item(string turn, string id, string content)
	{
		return replayCodexItem(f, thread, turn, "started",
			`{"id":"` ~ id ~ `","type":"agentMessage","text":"` ~ content ~ `"}`);
	}

	f.status(thread, "active");
	replayCodexStart(f, thread, "A", rootTurn is null ? "A" : rootTurn);
	item("A", "a1", "First");
	if (thread == "owner")
		replayCodexCompletion(f, thread, "A", "completed");
	replayCodexStart(f, thread, "B", rootTurn is null ? "B" : rootTurn);
	item("B", "b1", "Successor");
	auto lateLine = item("A", "a2", "Late");
	f.router.dispatch(codexWireRequest(
		`{"method":"item/agentMessage/delta","params":` ~ toJson(DeltaParams(thread, "a2", "A", " update")) ~ "}")).ignoreResult();
	item("B", "b2", "B text");
	f.router.dispatch(codexWireRequest(
		`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams(thread, "B")) ~ "}")).ignoreResult();
	f.status(thread, "idle");
	replayCodexCompletion(f, thread, "B", "completed");
	drainNextTicks();

	auto events = f.output[thread];
	string[] order;
	foreach (event; events)
	{
		auto head = translatedEventHead(event.translated);
		order ~= head.item_id.length ? head.type ~ " " ~ head.item_id : head.type;
	}
	auto working = thread == "owner" ? ["turn/working"] : null;
	auto context = thread == "owner" ? ["session/context_usage"] : null;
	auto carrierResult = thread == "owner" ? ["turn/result"] : null;
	assert(order == working ~ ["item/started a1", "turn/stop"] ~ carrierResult ~ working ~ [
		"item/started b1", "turn/stop", "item/started a2", "item/delta a2",
		"turn/stop", "item/started b2",
	] ~ context ~ ["turn/stop", "turn/result"], to!string(order));
	auto late = events.length - context.length - 7;
	assert(events[late].raw == lateLine && events[late + 1].raw == lateLine);
	assert(jsonParse!SO(events[$ - 2].raw)["method"].toJson() == `"thread/tokenUsage/updated"`);
	// The history pipeline attaches the result's boundary to the preceding stop.
	assert(events[$ - 1].turnBoundary.anchor == "through:B");
	assert(assistantRows(events) == [["a1"], ["b1"], ["a2"], ["b2"]]);
	assert(f.results(thread) == (thread == "owner" ? ["First", "B text"] : ["B text"]));
}

@("A superseded Codex root turn's late start splits the successor's row")
unittest
{
	checkLateCodexStartSplitsSuccessor("owner");
}

@("A superseded Codex child turn's late start splits the successor's row")
unittest
{
	checkLateCodexStartSplitsSuccessor("child");
}

@("A Codex result does not anchor another turn's row stop")
unittest
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	foreach (lateStop; [false, true])
	{
		auto f = new CodexChildRouteFixture("owner");
		void item(string turn, string id)
		{
			f.router.dispatch(codexWireRequest(
				`{"method":"item/started","params":` ~ `{"threadId":"owner","turnId":"` ~ turn ~ `","item":{"id":"` ~ id
				~ `","type":"agentMessage","text":"Reply"}}` ~ "}")).ignoreResult();
		}
		f.status("owner", "active");
		replayCodexStart(f, "owner", "A", "A");
		item("A", "a1");
		replayCodexCompletion(f, "owner", "A", "completed");
		replayCodexStart(f, "owner", "B", "B");
		if (lateStop)
		{
			item("B", "b1");
			item("A", "a2");
			f.router.dispatch(codexWireRequest(
				`{"method":"thread/tokenUsage/updated","params":` ~ toJson(TokenUsageUpdatedParams("owner", "A")) ~ "}")).ignoreResult();
		}
		f.status("owner", "idle");
		replayCodexCompletion(f, "owner", "B", "completed");
		drainNextTicks();

		auto events = f.output["owner"];
		string[] order;
		foreach (event; events)
		{
			auto head = translatedEventHead(event.translated);
			order ~= head.item_id.length ? head.type ~ " " ~ head.item_id : head.type;
			if (event.raw.canFind(`"id":"B","status":"completed"`))
				assert(event.turnBoundary.anchor.length == 0);
		}
		auto duringSuccessor = lateStop
			? ["item/started b1", "turn/stop", "item/started a2", "session/context_usage", "turn/stop"] : null;
		assert(order == ["turn/working", "item/started a1", "turn/stop", "turn/result", "turn/working"]
			~ duringSuccessor ~ ["turn/result"], to!string(order));
		assert(assistantRows(events) == (lateStop ? [["a1"], ["b1"], ["a2"]] : [["a1"]]));
	}
}

@("Compaction status belongs to the observed Codex turn")
unittest
{
	import cydo.protocol : SessionStatusEvent;

	foreach (thread; ["owner", "child"])
	{
		auto f = new CodexChildRouteFixture("owner");
		if (thread == "child")
		{
			f.attach(ResourceDiscovery(TaskResource(TaskResourceKind.codex_thread, "child"), title: "Child"));
			f.status("owner", "active");
			replayCodexStart(f, "owner", "root", "root");
		}
		void compact(string method, string turn, string id)
		{
			f.connection.receiveNotification(`{"method":"item/` ~ method ~ `","params":{"threadId":"`
				~ thread ~ `","turnId":"` ~ turn ~ `","item":{"id":"` ~ id ~ `","type":"contextCompaction"}}}`);
		}

		f.status(thread, "active");
		replayCodexStart(f, thread, "A", thread == "owner" ? "A" : "root");
		compact("started", "A", "a");
		if (thread == "owner")
		{
			compact("completed", "A", "a");
			replayCodexCompletion(f, thread, "A", "completed");
		}
		replayCodexStart(f, thread, "B", thread == "owner" ? "B" : "root");
		compact("started", "B", "b");
		if (thread == "child")
			compact("completed", "A", "a");
		compact("started", "A", "late-a");
		compact("completed", "A", "late-a");
		compact("completed", "B", "b");

		auto events = f.output[thread];
		string[] order;
		foreach (event; events)
		{
			auto type = translatedEventHead(event.translated).type;
			order ~= type == "session/status"
				? type ~ " " ~ jsonParse!SessionStatusEvent(event.translated).status : type;
		}
		if (thread == "owner")
			assert(order == ["turn/working", "session/status Compacting context...",
				"session/status ", "session/compacted", "turn/result",
				"turn/working", "session/status Compacting context...", "session/compacted",
				"session/status ", "session/compacted"], to!string(order));
		else
			assert(order == ["session/status Compacting context...", "session/status ",
				"session/status Compacting context...", "session/compacted", "session/compacted",
				"session/status ", "session/compacted"], to!string(order));
		assert(assistantRows(events).length == 0);
	}
}

@("Codex registers a successor root before the carrier releases its child output")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	f.status("owner", "active");
	replayCodexStart(f, "owner", "carrier", "carrier");
	string[] order;
	f.owner.onOutput = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		if (head.type == "turn/result")
			order ~= "carrier result";
		if (head.type == "turn/working")
			order ~= "successor start";
	};
	auto accepted = f.owner.sendMessage([ContentBlock("text", "spawn child")], "spawn");
	accepted.then((AgentSubmissionReceipt) { order ~= "accepted"; }).ignoreResult();
	auto request = f.connection.takeRequest("turn/start");
	f.connection.respond(request, oneShotPoolResult(`{"turn":{"id":"successor"}}`));
	replayCodexStart(f, "owner", "successor", "successor");
	f.connection.receiveNotification(`{"method":"item/started","params":{"threadId":"owner","turnId":"successor","item":{"type":"subAgentActivity","id":"spawn","kind":"started","agentThreadId":"child","agentPath":"/root/child"}}}`);
	f.status("child", "active");
	replayCodexStart(f, "child", "child-turn", "successor");
	f.connection.receiveNotification(`{"method":"item/started","params":{"threadId":"child","turnId":"child-turn","item":{"type":"agentMessage","id":"message","text":"Child reply"}}}`);
	f.status("child", "idle");
	replayCodexCompletion(f, "child", "child-turn", "completed");
	drainNextTicks();
	assert(order.length == 0 && !f.hasThreadRoute("child"));

	replayCodexCompletion(f, "owner", "carrier", "completed");
	drainNextTicks();
	assert(order == ["carrier result", "accepted", "successor start"], toJson(order));
	assert(f.discoveries.length == 1 && f.hasThreadRoute("child"));
	assert(f.results("child") == ["Child reply"]);
}

@("Codex drains child output and handler diagnostics before root exit")
unittest
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto f = new CodexChildRouteFixture("owner");
	string[] order;
	f.owner.onExit = (int) { order ~= "root exit"; };
	CodexSessionRouteTarget child;
	child.handleTurnStarted = (TurnRef, string) { order ~= "child start"; };
	child.handleItemStarted = (ItemStartedParams, string) { order ~= "child item"; };
	child.handleItemCompleted = (ItemCompletedParams, string) { throw new Exception("child failure"); };
	child.emitTranslatedEvent = (TranslatedEvent event) {
		assert(event.raw.canFind(`"method":"item/completed"`));
		assert(event.translated.canFind("child failure"));
		order ~= "diagnostic";
	};
	child.onServerExit = (int) { order ~= "child exit"; };
	f.server.registerSession("child", child);
	replayCodexStart(f, "owner", "carrier", "carrier");
	replayCodexStart(f, "owner", "successor", "successor");
	replayCodexStart(f, "child", "child-turn", "successor");
	enum message = `{"id":"message","type":"agentMessage","text":"Child reply"}`;
	replayCodexItem(f, "child", "child-turn", "started", message);
	replayCodexItem(f, "child", "child-turn", "completed", message);
	assert(!order.length);
	f.server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(order == ["child start", "child item", "diagnostic", "root exit", "child exit"], toJson(order));
}

@("End drains a fresh Codex admission with or without an echo in the successor")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ItemStartedEvent;

	struct Scenario { bool echoInSuccessor; bool replyAfterCompletion; }
	foreach (scenario; [Scenario(true, false), Scenario(false, false), Scenario(false, true)])
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		f.status("owner", "active");
		replayCodexStart(f, "owner", "A", "A");
		auto outcome = new TestSubmissionOutcome(f.owner.sendMessage(
			[ContentBlock("text", "queued steer")], "steer-nonce"));
		auto steer = f.connection.takeRequest("turn/start");
		assert(jsonParse!TurnStartParams(toJson(steer.params)).clientUserMessageId == "steer-nonce");
		auto reply = oneShotPoolResult(`{"turn":{"id":"B"}}`);
		if (!scenario.replyAfterCompletion)
			f.connection.respond(steer, reply);
		drainNextTicks();
		assert(outcome.acceptedCount == 0);

		if (scenario.echoInSuccessor)
			f.router.dispatch(codexWireRequest(
				`{"method":"item/started","params":` ~ `{"threadId":"owner","turnId":"A","item":{"id":"first-reply","type":"agentMessage","text":"First reply"}}` ~ "}"))
				.ignoreResult();
		auto beforeSuccessor = f.output.get("owner", null).length;
		replayCodexStart(f, "owner", "B", "B");
		f.owner.end(EndMode.finishTurn);
		acceptReplayInterrupt(f, "owner");
		if (scenario.echoInSuccessor)
			replayCodexEcho(f, "B", "queued-user", "steer-nonce", "queued steer");

		f.status("owner", "idle");
		replayCodexCompletion(f, "owner", "A");
		drainNextTicks();
		assert(f.owner.alive && f.hasThreadRoute("owner"));
		if (scenario.echoInSuccessor)
		{
			auto successor = f.output["owner"][beforeSuccessor .. $];
			assert(successor.length == 4);
			assert(translatedEventHead(successor[0].translated).type == "turn/stop");
			assert(translatedEventHead(successor[1].translated).type == "turn/result");
			assert(translatedEventHead(successor[2].translated).type == "turn/working");
			auto echo = jsonParse!ItemStartedEvent(successor[3].translated);
			assert(echo.item_id == "queued-user" && echo.correlation_id == "steer-nonce");
			assert(echo.history_boundary.anchor == "before:B");
		}

		replayCodexCompletion(f, "owner", "B");
		drainNextTicks();
		if (scenario.replyAfterCompletion)
		{
			assert(f.owner.alive && f.hasThreadRoute("owner"));
			f.connection.respond(steer, reply);
			drainNextTicks();
		}
		assert(outcome.acceptedCount == 1 && outcome.rejectedCount == 0);
		f.connection.receiveThreadClosed("owner");
		drainNextTicks();
		assert(!f.owner.alive && !f.hasThreadRoute("owner"));
		f.connection.takeRequest("thread/unsubscribe");
		assert(f.connection.sentMessages.length == 0);
	}
}

@("Codex codec regression guard: the JSON-RPC turn ID owns its bytes")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;
	import cydo.agent.drivers.codex.process : observeCodexRequestSourceForTest;
	import cydo.foundation.testing : drainNextTicks;

	enum threadId = "ownership-thread";
	auto fixture = new CodexChildRouteFixture(threadId);
	auto frame = `{"method":"turn/started","params":{"threadId":"ownership-thread",`
		~ `"turn":{"id":"turn-id","rootTurnId":"turn-id","items":[{"type":"agentMessage","id":"item-id","text":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}]}}}`;
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);
	string dispatchedSource;
	observeCodexRequestSourceForTest(fixture.server, (source) { dispatchedSource = source; });
	fixture.connection.receiveNotification(frame);
	drainNextTicks();
	assert(dispatchedSource == frame);
	auto dispatchedBlock = GC.addrOf(dispatchedSource.ptr);
	assert(dispatchedBlock !is null);
	auto turnId = fixture.owner.observedTurn_.id;
	assert(turnId == "turn-id");
	assert(GC.addrOf(turnId.ptr) !is dispatchedBlock, "Codex turn ID aliases the codec parse buffer");
	assert(GC.addrOf(turnId.ptr) !is frameBlock, "Codex turn ID aliases the JSON-RPC frame");
}

@("Retiring Codex session stays killable, propagates non-zero shutdown status, and handles Kill/terminate")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	enum Stop { plainClean, plainCrash, plainStartError, kill, terminate }
	foreach (stop; [Stop.plainClean, Stop.plainCrash, Stop.plainStartError, Stop.kill, Stop.terminate])
	{
		auto f = new CodexChildRouteFixture("owner");
		int[] exits;
		bool lostKillWhileAlive;
		f.owner.onPublishedStateChanged = { lostKillWhileAlive |= f.owner.alive && !f.owner.canKill; };
		f.owner.onExit = (int status) { exits ~= status; };
		if (stop == Stop.plainStartError)
			f.owner.threadStartError_ = new Exception("synthetic start error");

		f.owner.end(EndMode.finishTurn);
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		JsonRpcResponse ack;
		ack.result = SO.from(["status": "unsubscribed"]);
		f.connection.respond(unsub, ack);
		assert(f.server.state == AppServerProcess.State.retiring);
		f.connection.receiveThreadClosed("owner");
		drainNextTicks();
		assert(f.owner.alive && f.owner.canKill && exits.length == 0);

		final switch (stop)
		{
		case Stop.plainClean:
			f.server.confirmedExit(0);
			f.server.confirmedExit(99);
			drainNextTicksAndDueTimers();
			assert(exits == [0]);
			break;
		case Stop.plainCrash:
			f.server.confirmedExit(137);
			f.server.confirmedExit(99);
			drainNextTicksAndDueTimers();
			assert(exits == [137]);
			break;
		case Stop.plainStartError:
			f.server.confirmedExit(0);
			f.server.confirmedExit(99);
			drainNextTicksAndDueTimers();
			assert(exits == [1]);
			break;
		case Stop.kill:
			assert(f.owner.kill());
			f.server.confirmedExit(137);
			f.server.confirmedExit(99);
			drainNextTicksAndDueTimers();
			assert(exits == [137]);
			break;
		case Stop.terminate:
			f.owner.end(EndMode.terminate);
			f.server.confirmedExit(143);
			f.server.confirmedExit(99);
			drainNextTicksAndDueTimers();
			assert(exits == [143]);
			break;
		}
		assert(lostKillWhileAlive && !f.owner.alive && !f.owner.canKill);
	}
}

@("Kept-alive Codex session waits for thread/closed, notLoaded, or mid-wait server retirement")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	// Case 1: thread/closed on kept-alive server.
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		int[] exits;
		f.owner.onExit = (int status) { exits ~= status; };
		f.owner.end(EndMode.finishTurn);
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		JsonRpcResponse ack;
		ack.result = SO.from(["status": "unsubscribed"]);
		f.connection.respond(unsub, ack);
		drainNextTicks();
		assert(f.owner.alive && exits.length == 0 && f.server.state == AppServerProcess.State.ready);
		f.connection.receiveThreadClosed("owner");
		drainNextTicks();
		assert(!f.owner.alive && exits == [0] && f.server.state == AppServerProcess.State.ready);
	}

	// Case 2: notLoaded reply on kept-alive server.
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		int[] exits;
		f.owner.onExit = (int status) { exits ~= status; };
		f.owner.end(EndMode.finishTurn);
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		JsonRpcResponse notLoaded;
		notLoaded.result = SO.from(["status": "notLoaded"]);
		f.connection.respond(unsub, notLoaded);
		drainNextTicks();
		assert(!f.owner.alive && exits == [0] && f.server.state == AppServerProcess.State.ready);
	}

	// Case 3: cancelling last operation reservation mid-wait retires the server.
	{
		auto f = new CodexChildRouteFixture("owner");
		auto keepAlive = f.reserveOperation();
		int[] exits;
		f.owner.onExit = (int status) { exits ~= status; };
		f.owner.end(EndMode.finishTurn);
		f.connection.takeRequest("thread/unsubscribe");
		drainNextTicks();
		assert(f.owner.alive && exits.length == 0 && f.server.state == AppServerProcess.State.ready);
		keepAlive();
		assert(f.server.state == AppServerProcess.State.retiring);
		f.server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(!f.owner.alive && exits == [0]);
	}
}

@("Closing Codex session rejects forkSession during drainingTree_ and release, and guards same-server re-resume")
unittest
{
	import std.exception : assertThrown, collectException;
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	auto keepAlive = f.reserveOperation();
	scope (exit) keepAlive();
	auto launch = testLaunch(profile: NativeHistoryProfile(f.agent.driver)).launch;
	SessionConfig config;
	config.workDir = "/tmp";

	// Start an active turn so End enters drainingTree_.
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/started","params":{"threadId":"owner","turn":{"id":"turn-1","rootTurnId":"turn-1","status":"inProgress"}}}`))
		.ignoreResult();
	drainNextTicks();
	f.owner.end(EndMode.finishTurn);
	assert(f.owner.drainingTree_ && f.owner.alive && !f.owner.acceptsWork);
	auto err = collectException(f.agent.forkSession(f.owner, 2, "owner", null,
		HistoryBoundaryKind.agent_turn, launch, config));
	assert(err !is null && err.msg == "Codex native fork requires a live parent session",
		err is null ? "expected exception" : err.msg);

	// Complete the turn so End enters the release phase.
	f.router.dispatch(codexWireRequest(
		`{"method":"turn/completed","params":` ~ toJson(TurnCompletedParams("owner", Turn("turn-1", "completed"))) ~ "}"))
		.ignoreResult();
	drainNextTicks();
	f.connection.takeRequest("thread/unsubscribe");
	assert(f.owner.finishingClose_ && f.owner.alive && !f.owner.acceptsWork);
	err = collectException(f.agent.forkSession(f.owner, 2, "owner", null,
		HistoryBoundaryKind.agent_turn, launch, config));
	assert(err !is null && err.msg == "Codex native fork requires a live parent session",
		err is null ? "expected exception" : err.msg);

	// Same-server re-resume while the thread has a pending release fails the assertion.
	auto replacement = f.agent.makeSession(f.server, 1, config, RouteOwnerKind.task);
	assertThrown!AssertError(replacement.startThread("thread/resume", `{"threadId":"owner"}`, "owner", "/tmp"));
	f.server.unregisterSessionByTid(1, &replacement.onServerExit);

	f.connection.receiveThreadClosed("owner");
	drainNextTicks();
	assert(!f.owner.alive);
}

@("CodexForkSourceOwner.onClosed fires only after thread release or confirmed exit")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	// Kept-alive server: waits for thread/closed.
	{
		auto f = new CodexChildRouteFixture("source-thread");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		auto sourceOwner = new CodexForkSourceOwner(f.owner, "source-thread");
		sourceOwner.routeReady.ignoreResult();
		bool closed;
		sourceOwner.onClosed = { closed = true; };
		sourceOwner.closeStdin();
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		JsonRpcResponse ack;
		ack.result = SO.from(["status": "unsubscribed"]);
		f.connection.respond(unsub, ack);
		drainNextTicks();
		assert(!closed && f.owner.alive);
		f.connection.receiveThreadClosed("source-thread");
		drainNextTicks();
		assert(closed && !f.owner.alive);
	}

	// Retiring server: waits for confirmedExit.
	{
		auto f = new CodexChildRouteFixture("source-thread");
		auto sourceOwner = new CodexForkSourceOwner(f.owner, "source-thread");
		sourceOwner.routeReady.ignoreResult();
		bool closed;
		sourceOwner.onClosed = { closed = true; };
		sourceOwner.closeStdin();
		f.connection.takeRequest("thread/unsubscribe");
		f.connection.receiveThreadClosed("source-thread");
		drainNextTicks();
		assert(!closed && f.owner.alive);
		f.server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(closed && !f.owner.alive);
	}
}

@("Ending a Codex session from a startup callback waits for thread/closed and exits once")
unittest
{
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto opTid = server.reserveOperationRouteTid();
	scope (exit) server.cancelOperationRouteReservation(opTid);

	auto agent = new CodexAgent;
	agent.setSystemKeyword("SYSTEM");
	auto session = agent.makeSession(server, 1, SessionConfig.init, RouteOwnerKind.task);
	session.onLiveTurn = (string) {};
	int[] exits;
	session.onExit = (int status) { exits ~= status; };
	bool callbackRan;
	session.onNativeSessionStarted = (string id) {
		assert(id == "cb-thread");
		callbackRan = true;
		session.end(EndMode.finishTurn);
	};

	agent.beginSession(server, session, 1, null, testLaunch().launch, SessionConfig.init);
	drainNextTicks();
	auto startReq = connection.takeRequest("thread/start");
	JsonRpcResponse startResp;
	startResp.result = jsonParse!SO(`{"thread":{"id":"cb-thread"},"model":"test-model"}`);
	connection.respond(startReq, startResp);
	drainNextTicks();

	assert(callbackRan);
	auto unsub = connection.takeRequest("thread/unsubscribe");
	assert(jsonParse!ThreadUnsubscribeParams(toJson(unsub.params)).threadId == "cb-thread");
	assert(session.alive && exits.length == 0,
		"session must stay alive waiting for thread/closed after ending in startup callback");

	connection.receiveThreadClosed("cb-thread");
	drainNextTicks();
	assert(!session.alive && exits == [0]);
}

@("Live Codex forkSession waits for child release and checks parent acceptsWork at reply and settlement")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	JsonRpcResponse threadResponse(string id)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(`{"thread":{"id":"` ~ id ~ `"},"model":"model"}`);
		return response;
	}

	auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.codex)).launch;
	SessionConfig config;
	config.workDir = "/work";

	// 1. notLoaded reply publishes the fork immediately.
	{
		auto f = new CodexChildRouteFixture("parent");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		ThreadForkOutcome[] outcomes;
		f.agent.forkSession(f.owner, 2, "parent", null,
			HistoryBoundaryKind.agent_turn, launch, config)
			.then((ThreadForkOutcome o) { outcomes ~= o; }).ignoreResult();
		f.connection.respond(f.connection.takeRequest("thread/fork"), threadResponse("child-not-loaded"));
		drainNextTicks();
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		assert(jsonParse!ThreadUnsubscribeParams(toJson(unsub.params)).threadId == "child-not-loaded");
		assert(outcomes.length == 0);
		JsonRpcResponse notLoaded;
		notLoaded.result = SO.from(["status": "notLoaded"]);
		f.connection.respond(unsub, notLoaded);
		drainNextTicks();
		assert(outcomes.length == 1 && outcomes[0].ok && outcomes[0].threadId == "child-not-loaded");
	}

	// 2. Parent closes mid-release on a kept-alive server: does not publish the fork.
	{
		auto f = new CodexChildRouteFixture("parent");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		ThreadForkOutcome[] outcomes;
		f.agent.forkSession(f.owner, 2, "parent", null,
			HistoryBoundaryKind.agent_turn, launch, config)
			.then((ThreadForkOutcome o) { outcomes ~= o; }).ignoreResult();
		f.connection.respond(f.connection.takeRequest("thread/fork"), threadResponse("child-mid-close"));
		drainNextTicks();
		auto unsub = f.connection.takeRequest("thread/unsubscribe");
		JsonRpcResponse ack;
		ack.result = SO.from(["status": "unsubscribed"]);
		f.connection.respond(unsub, ack);
		drainNextTicks();
		assert(outcomes.length == 0);

		// Close parent while child release is still pending.
		f.owner.end(EndMode.finishTurn);
		f.connection.takeRequest("thread/unsubscribe"); // parent unsubscribe
		assert(!f.owner.acceptsWork && f.server.state == AppServerProcess.State.ready);
		f.connection.receiveThreadClosed("child-mid-close");
		drainNextTicks();
		assert(outcomes.length == 1 && !outcomes[0].ok && outcomes[0].threadId.length == 0
			&& outcomes[0].error == "Codex fork parent exited", outcomes[0].error);
		f.connection.receiveThreadClosed("parent");
		drainNextTicks();
	}

	// 3. Parent already closed at reply time: still unsubscribes child and yields "Codex fork parent exited".
	{
		auto f = new CodexChildRouteFixture("parent");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		ThreadForkOutcome[] outcomes;
		f.agent.forkSession(f.owner, 2, "parent", null,
			HistoryBoundaryKind.agent_turn, launch, config)
			.then((ThreadForkOutcome o) { outcomes ~= o; }).ignoreResult();
		auto forkReq = f.connection.takeRequest("thread/fork");
		f.owner.end(EndMode.finishTurn);
		f.connection.takeRequest("thread/unsubscribe"); // parent unsubscribe
		f.connection.receiveThreadClosed("parent");
		drainNextTicks();
		assert(!f.owner.alive && !f.owner.acceptsWork);

		f.connection.respond(forkReq, threadResponse("child-after-close"));
		drainNextTicks();
		auto childUnsub = f.connection.takeRequest("thread/unsubscribe");
		assert(jsonParse!ThreadUnsubscribeParams(toJson(childUnsub.params)).threadId == "child-after-close");
		assert(outcomes.length == 1 && !outcomes[0].ok && outcomes[0].threadId.length == 0
			&& outcomes[0].error == "Codex fork parent exited", outcomes[0].error);
		f.connection.receiveThreadClosed("child-after-close");
		drainNextTicks();
	}

	// 4. Server exit during child release wait yields app-server exited error.
	{
		auto f = new CodexChildRouteFixture("parent");
		auto keepAlive = f.reserveOperation();
		ThreadForkOutcome[] outcomes;
		f.agent.forkSession(f.owner, 2, "parent", null,
			HistoryBoundaryKind.agent_turn, launch, config)
			.then((ThreadForkOutcome o) { outcomes ~= o; }).ignoreResult();
		f.connection.respond(f.connection.takeRequest("thread/fork"), threadResponse("child-exit"));
		drainNextTicks();
		f.connection.takeRequest("thread/unsubscribe");
		f.server.kill();
		f.server.confirmedExit(137);
		drainNextTicksAndDueTimers();
		assert(outcomes.length == 1 && !outcomes[0].ok && outcomes[0].threadId.length == 0
			&& outcomes[0].error == "Could not release fork child subscription child-exit because the Codex app-server exited",
			outcomes[0].error);
	}

	// 5. Child thread/closed arrives, then parent terminates before continuations drain: must not publish.
	{
		auto f = new CodexChildRouteFixture("parent");
		auto keepAlive = f.reserveOperation();
		scope (exit) keepAlive();
		ThreadForkOutcome[] outcomes;
		f.agent.forkSession(f.owner, 2, "parent", null,
			HistoryBoundaryKind.agent_turn, launch, config)
			.then((ThreadForkOutcome o) { outcomes ~= o; }).ignoreResult();
		f.connection.respond(f.connection.takeRequest("thread/fork"), threadResponse("child-term-race"));
		drainNextTicks();
		f.connection.takeRequest("thread/unsubscribe");

		// Child unloads, then parent terminates in the same tick before continuations drain.
		f.connection.receiveThreadClosed("child-term-race");
		f.owner.end(EndMode.terminate);
		f.server.confirmedExit(143);
		drainNextTicksAndDueTimers();
		assert(outcomes.length == 1 && !outcomes[0].ok && outcomes[0].threadId.length == 0
			&& outcomes[0].error == "Codex fork parent exited", outcomes[0].error);
	}
}

version (unittest) private final class AgenticInstructionsRpcFixture
{
	import cydo.agent.drivers.codex.base_instructions : CodexModelCatalog, interactiveWaitSentence;
	import std.json : parseJSON;

	enum guidance = "Wait once for the command to finish.";
	enum model = "test-model";
	enum stock = "Before\n- " ~ interactiveWaitSentence ~ "\nAfter";
	enum patched = "Before\n- " ~ guidance ~ "\nAfter";

	TestCodexConnection connection;
	CodexAgent agent;
	ProcessLaunch launch;
	SessionConfig config;
	Promise!CodexModelCatalog catalog;

	this()
	{
		agent = new CodexAgent;
		launch = testLaunch(executable: "unused-test-codex",
			spec: ProcessSpec(cwd: "/test/workdir"),
			profile: NativeHistoryProfile(AgentDriver.codex, "/test/codex-profile")).launch;
		config.workspace = "local";
		config.model = model;
		config.agenticWaitGuidance = guidance;
		seedServer();
	}

	AppServerProcess seedServer()
	{
		import cydo.foundation.testing : drainNextTicks;

		auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);
		connection = new TestCodexConnection;
		AppServerProcess.spawnForTest = (string[] args) {
			assert(args == [launch.executablePath, "-c", "features.goals=false",
				"app-server", "--listen", "stdio://"]);
			return connection;
		};
		scope (exit) AppServerProcess.spawnForTest = null;

		auto poolKey = agent.serverPoolKey(config.workspace, launch);
		assert(poolKey !in agent.serverPool && poolKey !in agent.catalogs);
		auto server = agent.getOrCreateServer(config.workspace, launch);
		respond("initialize", "{}");
		drainNextTicks();
		assert(server.state == AppServerProcess.State.ready);
		agent.catalogs[poolKey] = catalog = new Promise!CodexModelCatalog;
		return server;
	}

	void completeCatalog()
	{
		catalog.fulfill(new CodexModelCatalog(toJson(["models": [
			["slug": model, "base_instructions": stock],
		]])));
	}

	CodexSession start(string resume = null)
	{
		return cast(CodexSession) agent.createSession(31, resume, launch, config);
	}

	CodexSession openForkSource()
	{
		import cydo.foundation.testing : drainNextTicks;

		auto sourceConfig = config;
		sourceConfig.model = "source-model";
		sourceConfig.agenticWaitGuidance = null;
		auto owner = cast(CodexSession) agent.createSession(31, "source-thread", launch, sourceConfig);
		respond("thread/resume", `{"thread":{"id":"source-thread"},"model":"source-model"}`);
		drainNextTicks();
		return owner;
	}

	auto takeParams(string method)
	{
		return parseJSON(connection.takeRequest(method).params.toJson());
	}

	void respond(string method, string result)
	{
		JsonRpcResponse reply;
		reply.result = jsonParse!SO(result);
		connection.respond(connection.takeRequest(method), reply);
	}
}

@("Codex sends patched base instructions when starting an agentic thread")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	f.completeCatalog();
	f.start();
	drainNextTicks();
	assert(f.takeParams("thread/start")["baseInstructions"].str == f.patched);
}

@("Codex resends the same patched base instructions on every cold resume")
unittest
{
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	enum threadId = "resume-thread";
	auto f = new AgenticInstructionsRpcFixture;

	string resumeAndClose(AppServerProcess server)
	{
		f.completeCatalog();
		auto session = f.start(threadId);
		assert(session.server is server);
		drainNextTicks();

		import std.json : parseJSON;

		auto request = f.connection.takeRequest("thread/resume");
		auto params = parseJSON(request.params.toJson());
		assert(params["threadId"].str == threadId);
		f.connection.respond(request,
			oneShotPoolResult(`{"thread":{"id":"resume-thread"},"model":"test-model"}`));
		drainNextTicks();
		assert(session.currentThreadId == threadId);

		session.end(EndMode.finishTurn);
		f.respond("thread/unsubscribe", `{"status":"unsubscribed"}`);
		f.connection.receiveThreadClosed(threadId);
		drainNextTicks();
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(!session.alive && server.state == AppServerProcess.State.dead);
		return params["baseInstructions"].str;
	}

	auto poolKey = f.agent.serverPoolKey(f.config.workspace, f.launch);
	auto firstServer = f.agent.serverPool[poolKey];
	auto firstText = resumeAndClose(firstServer);
	assert(poolKey !in f.agent.serverPool && poolKey !in f.agent.catalogs,
		"retiring the owning server must evict its cached catalog");
	auto nextServer = f.seedServer();
	assert(nextServer !is firstServer);
	assert(firstText == f.patched);
	assert(resumeAndClose(nextServer) == firstText);
}

@("Codex start and resume omit base instructions without guidance")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (resume; [null, "resume-thread"])
	{
		auto f = new AgenticInstructionsRpcFixture;
		f.config.agenticWaitGuidance = null;
		f.start(resume);
		drainNextTicks();
		assert("baseInstructions" !in f.takeParams(resume is null ? "thread/start" : "thread/resume").object);
	}
}

@("Codex forks send patched base instructions for an agentic turn boundary")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	import std.typecons : tuple;

	foreach (testCase; [tuple(true, "source-turn"), tuple(false, "source-turn"),
		tuple(true, cast(string) null)])
	{
		auto f = new AgenticInstructionsRpcFixture;
		auto owner = f.openForkSource();
		const withGuidance = testCase[0];
		auto turnId = testCase[1];
		f.config.agenticWaitGuidance = withGuidance ? f.guidance : null;
		const expectsInstructions = withGuidance && turnId !is null;
		if (expectsInstructions)
			f.completeCatalog();
		f.agent.forkSession(owner, 32, "source-thread", turnId,
			HistoryBoundaryKind.agent_turn, f.launch, f.config).ignoreResult();
		drainNextTicks();
		auto params = f.takeParams("thread/fork");
		if (turnId)
			assert(params["approvalsReviewer"].str == "user");
		else
			assert("approvalsReviewer" !in params.object);
		if (expectsInstructions)
			assert(params["baseInstructions"].str == f.patched);
		else
			assert("baseInstructions" !in params.object);
	}
}

@("A fork from an attached Codex thread uses the owning server's catalog")
unittest
{
	import cydo.agent.contract : ResourceRunState;
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	f.completeCatalog();
	auto owner = f.openForkSource();
	auto child = cast(CodexSession) owner.attachResource(ResourceDiscovery(
		TaskResource(TaskResourceKind.codex_thread, "native-child"), owner.currentThreadId,
		runState: ResourceRunState.finished));

	auto destination = testLaunchVariant(f.launch, null, "different-test-codex");
	f.agent.forkSession(child, 32, "native-child", "child-turn",
		HistoryBoundaryKind.agent_turn, destination, f.config).ignoreResult();
	drainNextTicks();
	auto params = f.takeParams("thread/fork");
	assert(params["threadId"].str == "native-child");
	assert(params["baseInstructions"].str == f.patched);
}

@("Codex starts with stock instructions when its model is absent from the catalog")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	f.config.model = "unlisted-model";
	f.completeCatalog();
	f.start();
	drainNextTicks();
	assert("baseInstructions" !in f.takeParams("thread/start").object);
}

@("Codex patches its default model's instructions while leaving the start model implicit")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	f.config.model = null;
	f.completeCatalog();
	f.start();
	drainNextTicks();
	f.respond("config/read", `{"config":{"model":null}}`);
	drainNextTicks();
	f.respond("model/list", `{"data":[{"model":"test-model","isDefault":true}]}`);
	drainNextTicks();
	auto params = f.takeParams("thread/start");
	assert("model" !in params.object);
	assert(params["baseInstructions"].str == f.patched);
}

@("Codex fails session startup when the base instructions catalog is rejected")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	auto session = f.start();
	EndingCause[] endings;
	session.onEnding = (EndingCause cause, string reason) { endings ~= cause; };
	f.catalog.reject(new Exception("catalog failed"));
	drainNextTicks();
	assert(endings == [EndingCause.startupFailed]);
	assert(session.startupFailure == "catalog failed");
	assert(f.connection.sentMessages.length == 0);
}

@("Codex fails a fork when the base instructions catalog is rejected")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	auto owner = f.openForkSource();
	bool failed;
	f.agent.forkSession(owner, 32, "source-thread", "source-turn",
		HistoryBoundaryKind.agent_turn, f.launch, f.config)
		.then((ThreadForkOutcome outcome) {
			assert(!outcome.ok && outcome.error == "catalog failed");
			failed = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	f.catalog.reject(new Exception("catalog failed"));
	drainNextTicks();
	assert(failed && f.connection.sentMessages.length == 0);
}

@("Codex does not start a thread after the session ends while waiting for instructions")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new AgenticInstructionsRpcFixture;
	auto session = f.start();
	drainNextTicks();
	assert(f.connection.sentMessages.length == 0);
	session.end(EndMode.finishTurn);
	f.completeCatalog();
	drainNextTicks();
	assert(f.connection.sentMessages.length == 0);
}
@("Codex queues fallback diagnostics behind the carrier and successor receipt")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	test.start();
	enum freshStart = `{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`;
	enum carrierFailure = `{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"turn","status":"failed","error":{"message":"provider 429"}}}}`;
	// Captured from Codex 0.171.0 with the carrier completion still pending.
	enum unknown = `{"method":"hook/started","params":{"threadId":"echo-order","turnId":"fresh","run":{"id":"user-prompt-submit:0:/work/.codex/config.toml","eventName":"userPromptSubmit","handlerType":"command","executionMode":"sync","scope":"turn","sourcePath":"/work/.codex/config.toml","source":"user","displayOrder":0,"status":"running","statusMessage":null,"startedAt":1797903677,"completedAt":null,"durationMs":null,"entries":[]}},"emittedAtMs":1797903677867}`;
	enum invalid = `{"method":"item/agentMessage/delta","params":{"threadId":"echo-order","turnId":"fresh","itemId":"delta","delta":[]}}`;
	enum warning = `{"method":"warning","params":{"threadId":"echo-order","turnId":"fresh","message":"successor warning"}}`;
	test.session.onOutput = (TranslatedEvent event) {
		switch (event.raw)
		{
			case unknown: test.order ~= "native hook diagnostic"; break;
			case invalid: test.order ~= "decode error"; break;
			case warning: test.order ~= "known warning"; break;
			case carrierFailure: test.order ~= "carrier result"; break;
			case freshStart: test.order ~= "successor start"; break;
			default: break;
		}
	};
	test.connection.receiveNotification(freshStart);
	test.connection.receiveNotification(unknown);
	test.connection.receiveNotification(invalid);
	test.connection.receiveNotification(warning);
	test.connection.respond(test.request, test.success("fresh"));
	drainNextTicks();
	auto publishedBeforeCarrier = test.order.dup;
	test.connection.receiveNotification(carrierFailure);
	drainNextTicks();
	assert(!publishedBeforeCarrier.length, "Published before carrier completion: "
		~ toJson(publishedBeforeCarrier) ~ ". Final order: " ~ toJson(test.order));
	assert(test.order == ["carrier result", "accepted", "successor start", "known warning",
		"native hook diagnostic", "decode error"], toJson(test.order));
}

@("Malformed Codex frame identities do not admit or complete a pending submission")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	string[] diagnostics;
	test.session.onOutput = (TranslatedEvent event) {
		if (translatedEventHead(event.translated).type == "cydo/task_diagnostic")
			diagnostics ~= event.raw;
	};
	string[] malformed = [
		`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"","rootTurnId":"root"}}}`,
		`{"method":"turn/started","params":{"threadId":"","turn":{"id":"root","rootTurnId":"root"}}}`,
		`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"","status":"completed"}}}`,
		`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"bad","rootTurnId":""}}}`,
		`{"method":"turn/completed","params":{"threadId":"echo-order","turn":{"id":"bad","status":"inProgress"}}}`,
		`{"method":"thread/status/changed","params":{"threadId":"echo-order","status":{"type":"bad"}}}`,
		`{"method":"thread/status/changed","params":{"threadId":"","status":{"type":"idle"}}}`,
		`{"method":"thread/closed","params":{"threadId":""}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"","item":{"id":"bad-echo","type":"userMessage","clientId":"nonce"}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"","item":{"id":"bad-item","type":"agentMessage"}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","item":{"id":"bad-item","type":"agentMessage"}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"","type":"agentMessage"}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-item","type":""}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn"}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-echo","type":"userMessage","clientId":"nonce"}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-echo","type":"userMessage","clientId":"unexpected","content":[{"type":"text","text":"prompt"}]}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-echo","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"wrong"}]}}}`,
		`{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-child","type":"subAgentActivity","kind":"started","agentThreadId":""}}}`,
		`{"method":"item/completed","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad-child","type":"collabAgentToolCall","tool":"spawnAgent","receiverThreadIds":[""]}}}`,
		`{"method":"item/completed","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"","type":"agentMessage"}}}`,
		`{"method":"item/completed","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"bad","type":""}}}`,
		`{"method":"item/commandExecution/requestApproval","params":{"threadId":"echo-order","turnId":"","itemId":"command"}}`,
		`{"method":"item/fileChange/requestApproval","params":{"threadId":"echo-order","turnId":"turn","itemId":""}}`,
		`{"method":"model/rerouted","params":{"threadId":"echo-order","turnId":"","fromModel":"a","toModel":"b","reason":"test"}}`,
		`{"method":"item/reasoning/summaryPartAdded","params":{"threadId":"echo-order","turnId":"","itemId":"thinking","summaryIndex":1}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":"","turnId":"root","delta":"bad delta"}}`,
	];
	foreach (frame; malformed)
		test.connection.receiveNotification(frame);
	drainNextTicks();
	assert(diagnostics == malformed, toJson(diagnostics));
	assert(!test.order.length && !test.rejections.length);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted"] && !test.rejections.length);
	test.receiveItem(`{"threadId":"echo-order","turnId":"wrong","item":{"id":"bad-echo","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"}]}}`);
	drainNextTicks();
	assert(diagnostics.length == malformed.length + 1);
	test.echo();
	drainNextTicks();
	assert(test.session.expectedEchoMessages_.length == 0);
}

@("Codex restores the requested model after an idle or fresh receipt")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionMetadataEvent;
	import std.json : parseJSON;

	foreach (fresh; [false, true])
	{
		auto test = new TestCodexEchoOrder(fresh ? "active-start" : "turn/start",
			model: "requested-model");
		test.session.currentModel = "rerouted-model";
		test.session.onOutput = (TranslatedEvent event) {
			switch (translatedEventHead(event.translated).type)
			{
			case "session/metadata":
				assert(jsonParse!SessionMetadataEvent(event.translated).model == "requested-model");
				assert(parseJSON(event.raw)["result"]["turn"]["id"].str == "fresh");
				test.order ~= "requested model";
				break;
			case "turn/working": test.order ~= "successor start"; break;
			case "turn/result": test.order ~= "carrier result"; break;
			default: break;
			}
		};
		if (fresh)
		{
			test.start();
			test.order = null;
		}
		test.connection.respond(test.request, test.success("fresh"));
		drainNextTicks();
		test.connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"fresh","rootTurnId":"fresh"}}}`);
		if (fresh)
			test.complete();
		drainNextTicks();
		string[] expected;
		if (fresh)
			expected ~= "carrier result";
		expected ~= ["accepted", "requested model", "successor start"];
		assert(test.order == expected, toJson(test.order));
	}
}

@("Codex model restoration cites the native notification that admits the turn")
unittest
{
	import std.json : parseJSON;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : SessionMetadataEvent;

	enum start = `{"method":"turn/started","params":{"threadId":"echo-order","turn":{"id":"turn","rootTurnId":"turn"}}}`;
	enum echo = `{"method":"item/started","params":{"threadId":"echo-order","turnId":"turn","item":{"id":"native","type":"userMessage","clientId":"nonce","content":[{"type":"text","text":"prompt"}]}}}`;
	string[] sources;
	foreach (startFirst; [true, false])
	{
		auto test = new TestCodexEchoOrder(model: "requested-model");
		test.session.currentModel = "rerouted-model";
		auto evidence = startFirst ? start : echo;
		test.session.onOutput = (TranslatedEvent event) {
			switch (translatedEventHead(event.translated).type)
			{
			case "session/metadata":
				assert(jsonParse!SessionMetadataEvent(event.translated).model == "requested-model");
				sources ~= event.raw;
				test.order ~= "requested model";
				break;
			case "turn/working": test.order ~= "start"; break;
			case "item/started": test.order ~= "echo"; break;
			default: break;
			}
		};
		test.connection.receiveNotification(evidence);
		drainNextTicks();
		assert(test.order == ["accepted", "requested model", startFirst ? "start" : "echo"], toJson(test.order));
		test.connection.receiveNotification(startFirst ? echo : start);
		test.connection.respond(test.request, test.success());
		drainNextTicks();
		assert(test.order == ["accepted", "requested model", startFirst ? "start" : "echo",
			startFirst ? "echo" : "start"], toJson(test.order));
	}
	assert(sources.length == 2 && parseJSON(sources[0]) == parseJSON(start)
		&& parseJSON(sources[1]) == parseJSON(echo), toJson(sources));
}

@("Codex republishes each history idle change while draining queued native frames")
unittest
{
	auto f = new CodexChildRouteFixture("owner");
	auto owner = f.owner;
	assert(owner.threadIdle);
	bool publishedIdle = true;
	owner.onPublishedStateChanged = () { publishedIdle = owner.threadIdle; };
	bool[] reportedIdle, publishedAtReport;
	owner.onThreadIdleChanged = () {
		reportedIdle ~= owner.threadIdle;
		publishedAtReport ~= publishedIdle;
	};

	f.status("owner", "active");
	owner.sequencer_.push(TurnFrameKind.other, null, () {
		// Queue a native start with an item still behind it when it is delivered.
		f.router.dispatch(codexWireRequest(`{"method":"turn/started","params":{"threadId":"owner","turn":{"id":"turn","rootTurnId":"turn"}}}`)).ignoreResult();
		f.router.dispatch(codexWireRequest(`{"method":"item/started","params":{"threadId":"owner","turnId":"turn","item":{"type":"agentMessage","id":"reply","text":""}}}`)).ignoreResult();
		assert(owner.sequencer_.busy && !owner.turnInProgress && publishedIdle);
	});
	f.status("owner", "idle");
	replayCodexCompletion(f, "owner", "turn", "completed");
	assert(reportedIdle == [false, true], toJson(reportedIdle));
	assert(publishedAtReport == reportedIdle,
		"History idle changed without a matching published-state notification");
}

@("Codex notifies history idle when descendant output is last in a drain")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto f = new CodexChildRouteFixture("owner");
	string[] order;
	CodexSessionRouteTarget child;
	child.handleTurnStarted = (TurnRef, string) {};
	child.handleItemStarted = (ItemStartedParams, string) { order ~= "child item"; };
	child.emitTranslatedEvent = (TranslatedEvent event) {};
	child.onServerExit = (int) {};
	f.server.registerSession("child", child);
	replayCodexStart(f, "owner", "carrier", "carrier");
	f.owner.sendMessage([ContentBlock("text", "successor")], "nonce").ignoreResult();
	auto request = f.connection.takeRequest("turn/start");
	replayCodexStart(f, "owner", "successor", "successor");
	replayCodexStart(f, "child", "child-turn", "successor");
	replayCodexCompletion(f, "owner", "carrier", "completed");
	replayCodexCompletion(f, "owner", "successor", "completed");
	replayCodexItem(f, "child", "child-turn", "started",
		`{"id":"message","type":"agentMessage","text":"Child reply"}`);
	f.owner.onThreadIdleChanged = () {
		assert(f.owner.threadIdle);
		order ~= "history idle";
	};
	assert(!f.owner.threadIdle && !order.length);
	f.connection.respond(request, TestCodexEchoOrder.success("successor"));
	drainNextTicks();
	assert(order == ["child item", "history idle"], toJson(order));
}

@("Codex rejects notification admission after a queued completion")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : markdownLiteral;
	import std.algorithm : canFind;

	auto test = new TestCodexEchoOrder("active-start");
	test.observeTurn();
	test.start();
	test.session.onOutput = (TranslatedEvent event) {
		auto type = translatedEventHead(event.translated).type;
		if (type == "cydo/task_diagnostic")
		{
			assert(translatedEventAs!TaskDiagnosticEvent(event.translated).body
				.canFind(markdownLiteral("arrived after its turn/completed")), event.translated);
			test.order ~= event.raw.canFind("item/started") ? "rejected echo" : "rejected start";
		}
		if (type == "turn/result")
			test.order ~= "result";
	};
	test.complete();
	test.echo();
	test.start();
	drainNextTicks();
	assert(!test.order.length && !test.rejections.length);
	assert(!test.session.expectedEchoMessages_[$ - 1].nativeEchoSeen);

	// Only the authoritative reply may settle the submission.
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "result", "rejected echo", "rejected start"], toJson(test.order));
	assert(!test.rejections.length && !test.session.inFlightMessages_.length);

	test.submit("next prompt", "next");
	auto next = test.connection.takeRequest("turn/start");
	test.connection.respond(next, test.success("fresh"));
	test.receiveItem(`{"threadId":"echo-order","turnId":"fresh","item":{"id":"fresh-echo","type":"userMessage","clientId":"next","content":[{"type":"text","text":"next prompt"}]}}`);
	drainNextTicks();
	assert(test.order[$ - 1] == "accepted next prompt" && !test.rejections.length, toJson(test.order));
}

@("Codex accepts a matching late reply after completion prunes submission records")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.observeTurn();
	test.start();
	test.complete();
	drainNextTicks();
	assert(test.order == ["accepted", "result"], toJson(test.order));
	assert(!test.session.expectedEchoMessages_.length && !test.session.inFlightMessages_.length);

	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "result"] && !test.rejections.length, toJson(test.order));
}

@("Codex model eligibility follows publication of the native turn result")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder("active-start");
	assert(!test.session.modelChangeReady);
	test.observeTurn(() { assert(!test.session.modelChangeReady); });
	test.session.onModelChangeReady = () {
		assert(test.session.modelChangeReady);
		test.order ~= "eligible";
	};
	test.start();
	drainNextTicks();
	assert(!test.order.length && !test.session.modelChangeReady);

	test.complete();
	drainNextTicks();
	assert(!test.order.length && !test.session.modelChangeReady);

	test.connection.respond(test.request, TestCodexEchoOrder.success());
	drainNextTicks();
	assert(test.order == ["accepted", "result", "eligible"], toJson(test.order));
}

@("Codex model reset withholds eligibility until the default is resolved")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.echo();
	test.respondThenComplete();
	drainNextTicks();
	assert(test.session.modelChangeReady);

	int ready;
	test.session.onModelChangeReady = () { ++ready; };
	test.session.setModel(ModelChange(model: Nullable!string(""))).ignoreResult();
	assert(ready == 0 && !test.session.modelChangeReady);
	auto read = test.connection.takeRequest("config/read");
	JsonRpcResponse reply;
	reply.result = jsonParse!SO(`{"config":{"model":"configured-default"}}`);
	test.connection.respond(read, reply);
	drainNextTicks();
	assert(ready == 1 && test.session.modelChangeReady);
	test.session.end(EndMode.finishTurn);
	assert(ready == 1 && !test.session.modelChangeReady);
}

@("Codex model eligibility waits for the interrupt acknowledgement after a turn ends")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto test = new TestCodexEchoOrder;
	test.start();
	test.echo();
	test.connection.respond(test.request, test.success());
	drainNextTicks();

	int ready;
	test.session.onModelChangeReady = () { ++ready; };
	test.session.interrupt();
	auto interrupt = test.connection.takeRequest("turn/interrupt");
	test.completeWithStatus("interrupted");
	drainNextTicks();
	assert(ready == 0 && !test.session.modelChangeReady);

	test.connection.respond(interrupt, oneShotPoolResult("{}"));
	drainNextTicks();
	assert(ready == 1 && test.session.modelChangeReady);
}

@("Codex publishes the codec-owned notification source")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	import cydo.agent.drivers.codex.process : observeCodexRequestSourceForTest;
	import cydo.foundation.testing : drainNextTicks;

	enum threadId = "ownership-thread";
	auto fixture = new CodexChildRouteFixture(threadId);
	fixture.connection.receiveNotification(
		`{"method":"turn/started","params":{"threadId":"ownership-thread","turn":{"id":"a","rootTurnId":"a"}}}`);
	fixture.connection.receiveNotification(
		`{"method":"item/started","params":{"threadId":"ownership-thread","turnId":"a","item":{"type":"agentMessage","id":"reply","text":""}}}`);
	drainNextTicks();
	fixture.output[threadId] = null;

	string dispatchedSource;
	observeCodexRequestSourceForTest(fixture.server, (source) { dispatchedSource = source; });
	auto frame = `{"method":"item/agentMessage/delta","params":{"threadId":"ownership-thread","turnId":"a","itemId":"reply","delta":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}}`;
	auto frameBlock = GC.addrOf(frame.ptr);
	assert(frameBlock !is null);
	fixture.connection.receiveNotification(frame);
	drainNextTicks();

	auto events = fixture.output[threadId];
	assert(events.length == 1 && translatedEventHead(events[0].translated).type == "item/delta");
	assert(dispatchedSource == frame);
	assert(events[0].raw is dispatchedSource, "Codex copied the codec-owned notification");
	assert(GC.addrOf(events[0].raw.ptr) !is frameBlock, "codec reused the transport buffer");
}
