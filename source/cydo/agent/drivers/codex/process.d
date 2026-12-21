module cydo.agent.drivers.codex.process;

import cydo.foundation.observed : Observed;

import cydo.runtime.launch.types : LaunchLease, MemoryKill, ProcessLaunch;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;
version (unittest) import cydo.runtime.launch.types : testLaunch;

import std.conv : to;
import std.exception : enforce;
import std.logger : errorf, tracef, warningf;
import std.typecons : Nullable;

import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation, TokenUsageSink;
import cydo.foundation.json : JSONFragment, OwnedJSONFragment, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcErrorCode, JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;

import ae.net.asockets : DisconnectType, socketManager;
version (unittest) import ae.net.asockets : IConnection, onNextTick;
version (unittest) import ae.utils.jsonrpc : JsonRpcError;

import cydo.foundation.version_info : cydoVersion;
import cydo.agent.session : EndingCause, StartupEndingHold;
import cydo.agent.drivers.codex.app_server;
import cydo.agent.drivers.codex.rpc;
import cydo.agent.drivers.codex.turn_sequencer : TurnFrameKind, TurnSequencer;
import cydo.agent.process : AgentProcess, AgentRpcCodec, ExecFailure, ProcessEnding, ReadinessQueue,
	SpawnInvocation, ProcessSpec, invocationArgv, scheduleOwnerExit, withArgv;
import cydo.protocol : TranslatedEvent, makeUnrecognizedEvent;
version (unittest) import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity, markdownLiteral;
import cydo.agent.session : NativeRunHost, NativeRunOutcome, NativeRunView, NativeRunWatch;

// ---------------------------------------------------------------------------
// AppServerProcess — manages a `codex app-server` process via JSON-RPC 2.0.
// Each app-server has one task owner and can host that task’s operation routes.
// ---------------------------------------------------------------------------

package struct ThreadRelease
{
	enum Cause { unloaded, shutdown, serverExit }
	Cause cause;
	int status;
}

/// Startup opens readiness. Retirement stops new RPCs and evicts the owner.
/// Only confirmed exit,
/// deferred behind codec continuations, closes readiness and notifies routes.
class AppServerProcess : NativeRunHost
{
	private SpawnInvocation launch;
	private LaunchLease launchLease;
	package immutable string poolKey;
	private Observed!AgentProcess process;
	private AgentRpcCodec codec;
	private CodexServerRouter router;
	private struct ThreadModel
	{
		string applied;
		string reroutedTurn;
		string reroutedModel;
	}
	private ThreadModel[string] threadModels_;
	package TokenUsageSink tokenUsageSink;
	private enum Retirement { transport, startupFailure, shutdown, terminate, kill }
	private Retirement retirement_;
	private bool exitQueued_;
	private void delegate() releaseStartupGate_;

	enum State { starting, initializing, authenticating, ready, retiring, dead }
	private Observed!State state_ = Observed!State(State.starting);

	// Thread routing: threadId → session (populated after thread/start response)
	private CodexSessionRouteTarget[string] sessions;
	private Promise!ThreadRelease[string] releases_;
	private struct TaskRoutes
	{
		private struct Key
		{
			int tid;
			void delegate(int) ownerExit;
		}

		private struct Entry
		{
			CodexSessionRouteTarget target;
			bool closing;
		}

		private Entry[Key] entries;

		auto active()
		{
			import std.algorithm : filter;
			return entries.byKeyValue.filter!(route => !route.value.closing);
		}

		CodexSessionRouteTarget[] activeTargets()
		{
			import std.algorithm : map;
			import std.array : array;
			return active().map!(route => route.value.target).array;
		}

		bool hasActive(int tid)
		{
			import std.algorithm : any;
			return active().any!(route => route.key.tid == tid);
		}

		bool hasActive()
		{
			return !active().empty;
		}

		void add(int tid, CodexSessionRouteTarget target)
		{
			auto key = Key(tid, target.onServerExit);
			assert(key !in entries, "Codex route is already registered");
			entries[key] = Entry(target);
		}

		bool removeActive(int tid, void delegate(int) ownerExit)
		{
			auto key = Key(tid, ownerExit);
			auto entry = key in entries;
			if (entry is null)
				return false;
			assert(!entry.closing, "Closing Codex route must finish its release");
			return entries.remove(key);
		}

		void beginClose(int tid, void delegate(int) ownerExit)
		{
			auto entry = Key(tid, ownerExit) in entries;
			assert(entry !is null && !entry.closing, "Expected an active Codex task route");
			entry.closing = true;
		}

		void finishClose(int tid, void delegate(int) ownerExit)
		{
			auto key = Key(tid, ownerExit);
			auto entry = key in entries;
			assert(entry !is null && entry.closing, "Expected a closing Codex task route");
			entries.remove(key);
		}

		auto takeActive()
		{
			import std.algorithm : map;
			import std.array : array;
			auto targets = active().map!(route => route.key).array;
			CodexSessionRouteTarget[int] result;
			foreach (key; targets)
			{
				result[key.tid] = entries[key].target;
				entries.remove(key);
			}
			return result;
		}

		void notifyPublishedStateChanged()
		{
			foreach (ref entry; entries)
				if (entry.target.onPublishedStateChanged)
					entry.target.onPublishedStateChanged();
		}
	}

	// Closing task routes only receive published-state notifications.
	private TaskRoutes taskRoutes_;
	// A stopped-source fork owns a real private CodexSession while it resumes
	// the source thread. Its route identity must never overlap a logical task.
	// A reservation keeps the process alive without a route.
	private bool[int] operationRouteReservations_;
	private enum firstNonOperationRouteTid = -1;
	private int nextOperationRouteTid_ = int.min;

	private ReadinessQueue readiness_;
	private Exception readinessError_;
	private State stateBeforeRetirement_;

	private struct ThreadRun
	{
		bool active;
		bool systemError;
		string turnId;
		string root;
		Promise!void requestedInterrupt;
		NativeRunOutcome outcome;

		NativeRunView view() const
		{
			return NativeRunView(active, active ? NativeRunOutcome.none : outcome);
		}
	}

	private ThreadRun[string] threads_;
	private string[string] turnThreads_;

	private struct StoppedTree
	{
		Promise!void pending;
		void delegate(string) diagnostic;
	}

	private StoppedTree[string] stoppedTrees_;
	private bool[ThreadWatch][string] watches_;

	private final class ThreadWatch : NativeRunWatch
	{
		string threadId;
		void delegate(NativeRunView) push;

		this(string threadId, void delegate(NativeRunView) push)
		{
			this.threadId = threadId;
			this.push = push;
		}

		void cancel()
		{
			if (auto watches = threadId in watches_)
			{
				(*watches).remove(this);
				if (!(*watches).length)
					watches_.remove(threadId);
			}
			push = null;
		}
	}

	NativeRunWatch watch(string threadId, void delegate(NativeRunView) push)
	{
		if (state_ == State.dead)
		{
			push(exitView(threadId));
			return null;
		}
		auto handle = new ThreadWatch(threadId, push);
		watches_[threadId][handle] = true;
		push(threads_.get(threadId, ThreadRun.init).view);
		return handle;
	}

	private NativeRunView exitView(string threadId) const
	{
		auto run = threads_.get(threadId, ThreadRun.init);
		return NativeRunView(false, run.active ? NativeRunOutcome.failed : run.outcome, true);
	}

	private void publishThreadRun(string threadId, NativeRunView previous)
	{
		auto view = threads_[threadId].view;
		if (view == previous)
			return;
		if (auto watches = threadId in watches_)
			foreach (handle; (*watches).keys)
				if (handle.push)
					handle.push(view);
	}

	private void noteTurnStarted(TurnStartedParams params)
	{
		if (state_ == State.dead)
			return;
		auto existing = params.threadId in threads_;
		auto root = existing is null ? null : existing.root;
		if (root is null)
		{
			if (params.turn.rootTurnId == params.turn.id)
				root = params.threadId;
			else
			{
				auto rootThread = params.turn.rootTurnId in turnThreads_;
				enforce(rootThread !is null && threads_[*rootThread].root.length,
					"Codex started a turn with an unknown root turn: " ~ params.turn.rootTurnId);
				root = threads_[*rootThread].root;
			}
		}

		auto run = &threads_.require(params.threadId);
		auto previous = run.view;
		// An interrupt sent on the initial active notification already covers
		// the first start. A different known turn needs its own interrupt.
		if (run.turnId.length && run.turnId != params.turn.id)
			run.requestedInterrupt = null;
		run.turnId = params.turn.id;
		run.root = root;
		turnThreads_[params.turn.id] = params.threadId;
		run.outcome = NativeRunOutcome.none;
		publishThreadRun(params.threadId, previous);
		if (run.active)
			interruptStoppedThread(params.threadId, run.root);
	}

	private bool noteTurnCompleted(TurnCompletedParams params)
	{
		if (state_ == State.dead)
			return false;
		auto run = params.threadId in threads_;
		if (run is null || run.turnId != params.turn.id)
		{
			auto route = sessionForThread(params.threadId);
			if (route.sequencer !is null)
				return true;
			tracef("Ignoring completion of non-current Codex turn %s on thread %s",
				params.turn.id, params.threadId);
			return false;
		}
		auto previous = run.view;
		run.outcome = run.systemError || params.turn.status == "failed"
			? NativeRunOutcome.failed : NativeRunOutcome.completed;
		publishThreadRun(params.threadId, previous);
		return true;
	}

	private void routeFrame(string threadId, string turnId, TurnFrameKind kind,
		Nullable!string echo, void delegate() deliver, string admissionSource = null)
	{
		auto route = sessionForThread(threadId);
		if (route.sequencer !is null)
		{
			if (route.sequencer.hasExited)
				return;
			if (!echo.isNull)
				route.sequencer.echo(turnId, echo.get, admissionSource);
			route.sequencer.push(kind, turnId, deliver, admissionSource);
			return;
		}
		if (auto run = threadId in threads_)
		{
			auto root = sessionForThread(run.root);
			if (root.sequencer !is null)
			{
				if (!root.sequencer.hasExited)
					root.sequencer.push(TurnFrameKind.other, null, deliver);
				return;
			}
		}
		deliver();
	}

	Promise!void interruptThread(string threadId)
	{
		return sendRequest("turn/interrupt", toJson(TurnInterruptParams(threadId, "")))
			.then((JsonRpcResponse response) {
				if (response.isError)
					throw new Exception(response.error.get.message);
			});
	}

	package Promise!void stopTree(string root, void delegate(string) diagnostic, out bool drained)
	{
		assert(root.length && stoppedTrees_.get(root, StoppedTree.init).pending is null);
		auto pending = new Promise!void;
		stoppedTrees_[root] = StoppedTree(pending, diagnostic);
		foreach (threadId, run; threads_)
			if (run.active && run.root == root)
				interruptStoppedThread(threadId, root);
		settleStoppedTrees();
		drained = stoppedTrees_[root].pending is null;
		return pending;
	}

	private void interruptStoppedThread(string threadId, string root)
	{
		if (root !in stoppedTrees_)
			return;
		auto run = &threads_[threadId];
		if (run.requestedInterrupt)
			return;
		auto interrupt = run.requestedInterrupt = interruptThread(threadId);
		interrupt.then(() {}, (Exception e) {
			auto current = &threads_[threadId];
			if (current.requestedInterrupt !is interrupt)
				return;
			current.requestedInterrupt = null;
			auto message = "Could not interrupt Codex "
				~ (threadId == root ? "root" : "child") ~ " thread " ~ threadId ~ ": " ~ e.msg;
			warningf("%s", message);
			if (auto stopped = root in stoppedTrees_)
				if (stopped.diagnostic)
					stopped.diagnostic(message);
		}).ignoreResult();
	}

	package void settleStoppedTrees()
	{
		foreach (root; stoppedTrees_.keys)
		{
			auto stopped = root in stoppedTrees_;
			if (stopped is null || stopped.pending is null)
				continue;
			bool waiting;
			foreach (threadId, run; threads_)
			{
				if (run.active && (run.root is null || run.root == root))
					waiting = true;
				if (run.root != root)
					continue;

				if (auto route = threadId in sessions)
					if (route.turnInFlight && route.turnInFlight())
						waiting = true;
			}
			if (waiting)
				continue;
			auto pending = stopped.pending;
			stopped.pending = null;
			stopped.diagnostic = null;
			pending.fulfill();
		}
	}

	private void noteThreadStatus(ThreadStatusChangedParams params)
	{
		if (state_ == State.dead)
			return;
		auto status = nativeThreadStatus(params.status.type);
		auto run = &threads_.require(params.threadId);
		auto previous = run.view;
		final switch (status)
		{
			case NativeThreadStatus.active:
				if (!run.active)
				{
					run.active = true;
					run.systemError = false;
					run.turnId = null;
					run.outcome = NativeRunOutcome.none;
				}
				break;
			case NativeThreadStatus.idle:
			case NativeThreadStatus.notLoaded:
				if (run.active && run.outcome != NativeRunOutcome.failed)
					run.outcome = NativeRunOutcome.completed;
				run.active = false;
				run.systemError = false;
				break;
			case NativeThreadStatus.systemError:
				run.active = false;
				run.systemError = true;
				run.outcome = NativeRunOutcome.failed;
				break;
		}
		if (!run.active)
			run.requestedInterrupt = null;
		publishThreadRun(params.threadId, previous);
		if (run.active)
			interruptStoppedThread(params.threadId, run.root);
		settleStoppedTrees();
	}

	this(SpawnInvocation launch, string poolKey, ProcessLaunch processLaunch)
	{
		this.launch = launch;
		this.poolKey = poolKey;
		launchLease = processLaunch.hold();
		state_.bind(&notifyPublishedStateChanged);
		process.bind(&notifyPublishedStateChanged);
	}

	private void notifyPublishedStateChanged()
	{
		taskRoutes_.notifyPublishedStateChanged();
	}

	version (unittest) this()
	{
		this(SpawnInvocation.directForTest(ProcessSpec.init));
	}

	version (unittest) this(SpawnInvocation launch)
	{
		this(launch, null, testLaunch().launch);
	}

	package SpawnInvocation modelCatalogLaunch()
	{
		return withArgv(launch, [invocationArgv(launch)[0], "debug", "models"]);
	}

	version (unittest) package static IConnection delegate(string[]) spawnForTest;

	package string startupWaitNotice;

	package void notifyStartupWait(string notice)
	{
		startupWaitNotice = notice;
		foreach (route; taskRoutes_.activeTargets())
			if (route.startupWait)
				route.startupWait(notice);
	}

	package @property int pid() { return process is null ? 0 : process.registeredPid; }

	void startProcess(void delegate() releaseStartupGate)
	{
		startupWaitNotice = null;
		releaseStartupGate_ = releaseStartupGate;
		try
			spawnAndInitialize();
		catch (Exception e)
			failStartup(e);
	}

	package @property Exception startupError() { return readinessError_; }

	private void spawnAndInitialize()
	{
		version (unittest)
			if (spawnForTest !is null)
			{
				auto argv = launch.wrapperArgvForTest();
				auto connection = spawnForTest(argv);
				makeTestAppServerProcess(connection, true, this);
				return;
			}

		process = new AgentProcess(launch, logName: "codex");
		process.onStateChanged = &notifyPublishedStateChanged;

		codec = process.attachJsonRpcCodec(&onTransportDisconnect);
		installDispatcher();

		process.onStderrLine = (string line) {
			foreach (session; taskRoutes_.activeTargets())
				if (session.emitStderr !is null)
					session.emitStderr(line);
		};

		process.onExit = &confirmedExit;
		process.onInputClosed = &notifyInputClosed;
		process.onHeldReaped = { if (heldReapedHandler_) heldReapedHandler_(); };
		process.onReaped = {
			foreach (route; routeSnapshot())
				if (route.onReaped)
					route.onReaped();
		};
		process.onEnding = (ProcessEnding cause, string reason) {
			final switch (cause)
			{
			case ProcessEnding.transportLost:
				observeTransportEnding(EndingCause.lost, "lost contact with the Codex app-server: " ~ reason);
				break;
			case ProcessEnding.reaped:
				observeTransportEnding(EndingCause.exited, "Codex app-server exited");
				break;
			}
		};
		sendInitialize();
	}

	package void notifyInputClosed()
	{
		foreach (route; routeSnapshot())
			if (route.onInputClosed)
				route.onInputClosed();
	}

	private void installDispatcher()
	{
		// Dispatcher for incoming notifications/requests from Codex.
		router = makeRouter();
		codec.handleRequest = &handleServerRequest;
	}

	package CodexServerRouter makeRouter()
	{
		return new CodexServerRouter(CodexServerOwner(&routeForPublication, &allSessions,
			&onLoginCompleted, &noteThreadStatus, &noteTurnStarted,
			&noteTurnCompleted, &settleStoppedTrees, &noteThreadClosed, &approve, &routeFrame, () => !inputClosed,
			&noteTokenUsage, &setThreadModel, &noteModelRerouted));
	}

	package void setThreadModel(string threadId, string model)
	{
		threadModels_.require(threadId).applied = model;
	}

	private void noteModelRerouted(ModelReroutedParams params)
	{
		auto model = &threadModels_.require(params.threadId);
		model.reroutedTurn = params.turnId;
		model.reroutedModel = params.toModel;
	}

	private void noteTokenUsage(TokenUsageUpdatedParams params)
	{
		if (!tokenUsageSink || params.tokenUsage.total.isNull)
			return;

		static TokenCounts normalized(TokenUsageBreakdown usage)
		{
			return TokenCounts(usage.inputTokens - usage.cachedInputTokens - usage.cacheWriteInputTokens,
				usage.cachedInputTokens, usage.cacheWriteInputTokens, usage.outputTokens, usage.reasoningOutputTokens);
		}

		const total = normalized(params.tokenUsage.total.get);
		const last = normalized(params.tokenUsage.last);
		if (total.input < 0 || last.input < 0)
		{
			errorf("Codex token usage for %s has negative uncached input", params.threadId);
			return;
		}

		// Codex Undo (thread/revert) rewinds the totals without a usage push.
		// The stale watermark can drop or undercount the first reply after Undo.
		//
		// Codex reports at most one model/rerouted notice per turn, and usage
		// pushes carry no model. After the notice, usage for that turn is credited
		// to the rerouted model even if a later response uses the original model.
		const model = threadModels_.get(params.threadId, ThreadModel.init);
		tokenUsageSink(TokenUsageObservation.cumulative("codex:" ~ params.threadId,
			model.reroutedTurn.length && model.reroutedTurn == params.turnId ? model.reroutedModel : model.applied,
			total, last));
	}

	private Promise!ApprovalDecision approve(CodexApprovalRequest request)
	{
		auto route = routeForPublication(request.threadId);
		if (request.key.length)
			foreach (target; state_ == State.dead ? exitRoutes_.values : routeSnapshot())
				if (target.rejectDuplicateApproval && target.rejectDuplicateApproval(request.key, request.raw))
					return new Promise!ApprovalDecision;
		if (!request.key.length)
		{
			auto event = codexApprovalDiagnostic("Invalid approval request ID", request.raw);
			if (route.valid)
				route.emitTranslatedEvent(event);
			else
				foreach (taskRoute; allSessions())
					if (taskRoute.valid)
						taskRoute.emitTranslatedEvent(event);
			return resolve(ApprovalDecision("decline"));
		}
		if (route.valid && route.requestApproval && (inputClosed || !route.ending()))
			return route.requestApproval(request);
		if (auto run = request.threadId in threads_)
		{
			auto root = routeForPublication(run.root);
			if (root.valid && root.ruleUnattachedApproval && (inputClosed || !root.ending()))
			{
				auto patch = request.kind == CodexApprovalRequest.Kind.fileChange && route.startedPatchInput
					? route.startedPatchInput(request.itemId) : OwnedJSONFragment.init;
				return resolve(root.ruleUnattachedApproval(request, patch));
			}
		}
		return resolve(ApprovalDecision("decline"));
	}

	private Promise!JsonRpcResponse handleServerRequest(JsonRpcRequest request)
	{
		if (isSilentlyIgnoredCodexNotificationMethod(request.method))
			return resolve(JsonRpcResponse.init);

		return dispatchServerRequest(request);
	}

	private Promise!JsonRpcResponse dispatchServerRequest(JsonRpcRequest request)
	{
		return router.dispatch(request).then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				auto error = resp.error.get;
				if (error.code == JsonRpcErrorCode.methodNotFound)
				{
					auto tev = TranslatedEvent(makeUnrecognizedEvent("unknown method: " ~ request.method),
						request.source);
					emitForRequest(request, tev);
				}
				else
				{
					auto tev = makeDispatchFailureEvent(request, error);
					warningf("%s: Codex %s failed with %s (%s): %s. Request: %s",
						agentMessageHandlingFailedSubject, request.method, (cast(JsonRpcErrorCode) error.code).to!string,
						error.code, error.message, tev.raw);
					emitForRequest(request, tev);
				}
			}
			return resp;
		});
	}

	private void emitForRequest(JsonRpcRequest request, TranslatedEvent tev)
	{
		static string stringField(SO object, string key)
		{
			if (object.type == SO.Type.object && key in object && object[key].type == SO.Type.string_)
				return object[key].deserializeTo!string;
			return null;
		}

		auto threadId = stringField(request.params, "threadId");
		if (!threadId.length)
			threadId = stringField(request.params, "conversationId");
		if (threadId.length)
		{
			auto turnId = stringField(request.params, "turnId");
			if (!turnId.length && "turn" in request.params)
				turnId = stringField(request.params["turn"], "id");
			if (state_ != State.dead)
				routeFrame(threadId, turnId, TurnFrameKind.other, Nullable!string.init, () {
					auto route = routeForPublication(threadId);
					if (route.valid)
						route.emitTranslatedEvent(tev);
				});
		}
		else
			foreach (session; allSessions())
				session.emitTranslatedEvent(tev);
	}


	package(cydo) void confirmedExit(int status)
	{
		observeTransportEnding(EndingCause.exited, "Codex app-server exited");
		if (exitQueued_)
			return;
		exitQueued_ = true;
		scheduleOwnerExit({ fanout(status); });
	}

	@property Nullable!MemoryKill memoryKill()
	{
		return process is null ? Nullable!MemoryKill.init : process.memoryKill;
	}

	@property Nullable!ExecFailure execFailure()
	{
		// A synchronous spawn failure or the test transport leaves process null.
		return process is null ? Nullable!ExecFailure.init : process.execFailure;
	}

	@property State state() { return state_; }

	void registerSession(string threadId, CodexSessionRouteTarget session,
		bool root = false, bool resumesTask = false)
	{
		enforce(state_ != State.dead, "Cannot register a route on an exited Codex app-server");
		enforce(threadId.length > 0, "Codex thread route requires a thread ID");
		enforce(session.onServerExit !is null, "Codex thread route requires an exit identity");
		enforce(threadId !in sessions,
			"Codex thread route is already registered");
		sessions[threadId] = session;
		if (root)
		{
			auto run = &threads_.require(threadId);
			assert(run.root is null || run.root == threadId);
			run.root = threadId;
			if (resumesTask)
				stoppedTrees_.remove(threadId);
			settleStoppedTrees();
		}
	}

	Promise!ThreadRelease unregisterSession(string threadId, void delegate(int) ownerExit)
	{
		auto route = threadId in sessions;
		if (route is null || route.onServerExit != ownerExit)
			return null;
		// Send before removing the last route, which can stop the server.
		auto release = releaseThread(threadId);
		sessions.remove(threadId);
		settleStoppedTrees();
		shutdownIfUnrouted();
		return release;
	}

	private bool acceptsTaskTid(int tid)
	{
		foreach (route; taskRoutes_.active())
			if (route.key.tid >= firstNonOperationRouteTid && route.key.tid != tid)
				return false;
		return true;
	}

	void registerSessionByTid(int tid, CodexSessionRouteTarget session)
	{
		enforce(state_ != State.dead, "Cannot register a route on an exited Codex app-server");
		enforce(tid >= firstNonOperationRouteTid,
			"Codex task route cannot use an operation route ID");
		if (!acceptsTaskTid(tid))
			assert(false, "A Codex app-server cannot hold task routes for different task IDs");
		enforce(!taskRoutes_.hasActive(tid),
			"Codex task route is already registered");
		taskRoutes_.add(tid, session);
	}

	package int reserveOperationRouteTid()
	{
		for (;;)
		{
			enforce(nextOperationRouteTid_ < firstNonOperationRouteTid,
				"Codex operation route ID space is exhausted");
			auto routeTid = nextOperationRouteTid_++;
			if (taskRoutes_.hasActive(routeTid) || routeTid in operationRouteReservations_)
				continue;
			operationRouteReservations_[routeTid] = true;
			return routeTid;
		}
	}

	package void registerOperationSessionByTid(int routeTid,
		CodexSessionRouteTarget session)
	{
		enforce(state_ != State.dead, "Cannot register a route on an exited Codex app-server");
		enforce(routeTid in operationRouteReservations_,
			"Codex operation route was not reserved");
		enforce(!taskRoutes_.hasActive(routeTid),
			"Codex operation route is already registered");
		taskRoutes_.add(routeTid, session);
	}

	package void cancelOperationRouteReservation(int routeTid)
	{
		enforce(routeTid in operationRouteReservations_,
			"Codex operation route was not reserved");
		enforce(!taskRoutes_.hasActive(routeTid),
			"Codex operation route must unregister before cancellation");
		operationRouteReservations_.remove(routeTid);
		shutdownIfUnrouted();
	}

	void unregisterSessionByTid(int tid, void delegate(int) ownerExit)
	{
		if (!taskRoutes_.removeActive(tid, ownerExit))
			return;
		operationRouteReservations_.remove(tid);
		shutdownIfUnrouted();
	}

	void beginTaskRouteClose(int tid, void delegate(int) ownerExit)
	{
		taskRoutes_.beginClose(tid, ownerExit);
		shutdownIfUnrouted();
	}

	void finishTaskRouteClose(int tid, void delegate(int) ownerExit)
	{
		taskRoutes_.finishClose(tid, ownerExit);
	}

	void onReady(void delegate() ready, void delegate(Exception) failed)
	{
		readiness_.wait(ready, failed);
	}

	package @property bool killed() const { return retirement_ == Retirement.kill; }

	@property bool dead() const { return state_ >= State.retiring; }
	@property bool inputClosed() { return dead || (process !is null && process.inputClosed); }

	/// Evict the retiring server and cancel its startup if it was queued.
	package void delegate() onShutdown_;

	void shutdown() { retire(Retirement.shutdown); }

	void terminate()
	{
		if (process !is null)
			process.terminate();
		// Upgrade shutdown so a terminate during release reports the real exit status.
		if (retirement_ == Retirement.shutdown)
			retirement_ = Retirement.terminate;
		retire(Retirement.terminate);
	}
	@property string pauseUnavailable() const
	{
		return process is null ? "Task is starting" : process.pauseUnavailable;
	}

	void signalScopeKill()
	{
		if (process !is null) process.signalScopeKill();
	}
	void setFrozen(bool frozen) { process.setFrozen(frozen); }
	@property bool frozen() const { return process !is null && process.frozen; }
	private void delegate() heldReapedHandler_;
	@property void onHeldReaped(void delegate() callback) { heldReapedHandler_ = callback; }

	package(cydo.agent) void whenLaunchSettled(void delegate() callback)
	{
		if (process !is null)
			process.whenLaunchSettled(callback);
		else if (callback !is null)
			callback();
	}

	package(cydo.agent) void thawForEnd()
	{
		if (process !is null)
			process.thawForEnd();
	}

	@property bool canKill() const
	{
		if (state_ == State.dead)
			return false;
		if (process !is null)
			return process.canKill;
		version (unittest)
			if (codec !is null)
				return !exitQueued_;
		return invocationArgv(launch).length != 0 && state_ == State.starting && codec is null;
	}

	bool kill()
	{
		const killable = canKill;
		if (process !is null && (killable || process.frozen))
		{
			auto effective = process.kill();
			assert(effective || !killable);
		}
		if (!killable)
			return false;
		auto queued = invocationArgv(launch).length != 0 && codec is null;
		const started = beginRetiring(Retirement.kill);
		if (!killed)
		{
			retirement_ = Retirement.kill;
			notifySharedKill();
		}
		if (startupEnding_.discard() || started)
			announceEnding(EndingCause.lost, "killing Codex app-server");
		if (queued)
			confirmedExit(143);
		return true;
	}

	string killScope(int tid) const
	{
		import std.conv : to;

		return "SIGKILL the Codex app-server for task #" ~ tid.to!string;
	}


	private void notifySharedKill()
	{
		foreach (route; taskRoutes_.activeTargets())
			if (route.sharedKill)
				route.sharedKill();
	}

	private bool beginRetiring(Retirement cause)
	{
		if (dead)
			return false;
		stateBeforeRetirement_ = state_;
		state_ = State.retiring;
		retirement_ = cause;
		foreach (route; routeSnapshot())
			if (route.onServerRetiring)
				route.onServerRetiring();
		if (cause == Retirement.kill)
			notifySharedKill();
		if (onShutdown_)
			onShutdown_();
		return true;
	}

	private StartupEndingHold startupEnding_;

	private bool observeTransportEnding(EndingCause cause, string reason)
	{
		const started = beginRetiring(Retirement.transport);
		if (started && startupEnding_.hold(cause, reason))
			announceEnding(cause, reason);
		return started;
	}

	private void announceEnding(EndingCause routeCause, string reason)
	{
		foreach (session; routeSnapshot())
			if (session.beginEnding !is null)
				session.beginEnding(routeCause, reason);
	}

	private void retire(Retirement cause, string detail = null)
	{
		thawForEnd();
		bool started;
		if (cause == Retirement.transport)
			started = observeTransportEnding(EndingCause.lost, "lost contact with the Codex app-server: " ~ detail);
		else
		{
			started = beginRetiring(cause);
			if (startupEnding_.discard() || started)
			{
				if (cause == Retirement.startupFailure)
					announceEnding(EndingCause.startupFailed, detail);
				else
					announceEnding(EndingCause.lost, "shutting down");
			}
		}
		if (process !is null)
			process.retire();
		else if (started)
		{
			if (codec is null)
				confirmedExit(1);
		}
	}
	/// Send a JSON-RPC request to the Codex server.
	package Promise!JsonRpcResponse sendRequest(string method, string params, void delegate() onDispatched = null)
	{
		if (dead)
			return reject!JsonRpcResponse(new Exception("Codex app-server is not running"));
		JsonRpcRequest req;
		req.method = method;
		req.params = params.jsonParse!SO;
		return codec.sendRequest(req, onDispatched);
	}

	package bool hasPendingRelease(string threadId) const
	{
		return (threadId in releases_) !is null;
	}

	package Promise!ThreadRelease releaseUnroutedThread(string threadId)
	{
		return threadId in sessions ? null : releaseThread(threadId);
	}

	private Promise!ThreadRelease releaseThread(string threadId)
	{
		auto release = releases_.get(threadId, null);
		if (release !is null)
			return release;
		assert(state_ != State.dead);
		release = releases_[threadId] = new Promise!ThreadRelease;
		if (!dead)
			sendRequest("thread/unsubscribe", toJson(ThreadUnsubscribeParams(threadId)))
				.then((JsonRpcResponse response) {
					if (response.getResult!ThreadUnsubscribeResult().status
						== ThreadUnsubscribeResult.Status.notLoaded && releases_.get(threadId, null) is release)
						noteThreadClosed(ThreadIdParams(threadId));
				}).except((Exception e) {
					if (!(dead && retirement_ == Retirement.shutdown))
						warningf("thread/unsubscribe failed: %s", e.msg);
				}).ignoreResult();
		return release;
	}

	private void noteThreadClosed(ThreadIdParams params)
	{
		if (dead)
			return;
		if (auto pending = params.threadId in releases_)
		{
			auto release = *pending;
			releases_.remove(params.threadId);
			release.fulfill(ThreadRelease.init);
		}
	}

	// ---- Initialization handshake ----

	private void sendInitialize()
	{
		state_ = State.initializing;
		sendRequest("initialize", toJson(makeInitializeParams())).then((JsonRpcResponse result) {
			if (result.isError)
				return recordStartupReplyFailure(new JsonRpcException(result.error.get));
			if (state_ != State.initializing)
				return;
			releaseStartupGateOnce();
			sendLogin();
		}, &failStartup).ignoreResult();
	}

	private void releaseStartupGateOnce()
	{
		if (releaseStartupGate_ is null)
			return;
		auto release = releaseStartupGate_;
		releaseStartupGate_ = null;
		release();
	}

	private void sendLogin()
	{
		import std.process : environment;
		auto apiKey = environment.get("CODEX_API_KEY",
			environment.get("OPENAI_API_KEY", ""));
		if (apiKey.length == 0)
		{
			onLoginCompleted();
			return;
		}

		state_ = State.authenticating;
		sendRequest("account/login/start",
			toJson(LoginStartParams("apiKey", apiKey))
		).then((JsonRpcResponse result) {
			if (result.isError)
				recordStartupReplyFailure(new JsonRpcException(result.error.get));
		}, &failStartup).ignoreResult();
	}

	private void onTransportDisconnect(string reason, DisconnectType)
	{
		if (!readiness_.isOpen && readinessError_ is null)
			readinessError_ = new Exception("JSON-RPC connection closed: " ~ reason);
		retire(Retirement.transport, reason);
	}

	private void failStartup(Exception error)
	{
		if (!dead)
			recordStartupReplyFailure(error);
	}

	private void recordStartupReplyFailure(Exception error)
	{
		if (readiness_.isOpen)
		{
			warningf("Codex startup reply failed after readiness: %s", error.msg);
			return;
		}
		readinessError_ = error;
		retire(Retirement.startupFailure, error.msg);
	}

	private void onLoginCompleted()
	{
		if (state_ != State.initializing && state_ != State.authenticating)
			return;
		state_ = State.ready;
		startupEnding_.settle();
		readiness_.open();
	}

	private void fanout(int status)
	{
		launchLease.release();
		auto held = startupEnding_.settle();
		if (!held.isNull)
			announceEnding(held.get.cause, held.get.reason);
		auto failure = readinessError_ is null ? new Exception("Codex app-server exited") : readinessError_;
		if (!readiness_.isOpen && (retirement_ == Retirement.transport || readinessError_ !is null))
			warningf("Codex app-server startup failed (pid %s, state %s): %s: %s",
				pid, stateBeforeRetirement_, typeid(failure).name, failure.msg);
		state_ = State.dead;
		auto hostWatches = watches_;
		watches_ = null;
		foreach (threadId, watches; hostWatches)
			foreach (handle; watches.keys)
			{
				auto push = handle.push;
				handle.push = null;
				if (push)
					push(exitView(threadId));
			}
		auto stoppedTrees = stoppedTrees_;
		stoppedTrees_ = null;
		foreach (stopped; stoppedTrees)
			if (stopped.pending)
				stopped.pending.reject(failure);
		releaseStartupGateOnce();
		void closeReadiness()
		{
			readiness_.close(failure);
		}
		if (!killed)
			closeReadiness();
		auto targets = routeSnapshot();
		auto taskRouteIds = taskRoutes_.takeActive().keys;
		TurnSequencer[void delegate(int)] childRoots;
		foreach (threadId, route; sessions)
			if (auto run = threadId in threads_)
				if (run.root != threadId)
					if (auto root = sessionForThread(run.root).sequencer)
						childRoots[route.onServerExit] = root;
		exitRoutes_ = sessions;
		sessions = null;
		foreach (tid; taskRouteIds)
			if (tid < firstNonOperationRouteTid)
				enforce(operationRouteReservations_.remove(tid),
					"Exiting Codex operation route lost its reservation");
		foreach (session; targets)
			if (session.onServerExit !is null && session.onServerExit !in childRoots)
				session.onServerExit(status);
		foreach (exitChild, root; childRoots)
			root.afterExit(() { scheduleOwnerExit(() { exitChild(status); }); });
		scheduleOwnerExit({ exitRoutes_ = null; });
		if (killed)
			closeReadiness();
		auto releases = releases_;
		releases_ = null;
		auto cause = retirement_ == Retirement.shutdown
			? ThreadRelease.Cause.shutdown : ThreadRelease.Cause.serverExit;
		foreach (release; releases)
			release.fulfill(ThreadRelease(cause, status));
	}

	private CodexSessionRouteTarget[string] exitRoutes_;

	private CodexSessionRouteTarget routeForPublication(string threadId)
	{
		return state_ == State.dead ? exitRoutes_.get(threadId, CodexSessionRouteTarget.init)
			: sessionForThread(threadId);
	}

	package CodexSessionRouteTarget sessionForThread(string threadId)
	{
		if (auto session = threadId in sessions)
			return *session;
		return CodexSessionRouteTarget.init;
	}

	private CodexSessionRouteTarget[] allSessions()
	{
		return taskRoutes_.activeTargets();
	}

	/// Task and operation routes can also be registered by thread ID.
	/// Child routes are registered only by thread ID.
	private CodexSessionRouteTarget[] routeSnapshot()
	{
		import std.algorithm : canFind;

		auto routes = taskRoutes_.activeTargets();
		foreach (route; sessions.byValue)
			if (!routes.canFind!(target => target.onServerExit == route.onServerExit))
				routes ~= route;
		return routes;
	}

	private void shutdownIfUnrouted()
	{
		if (!taskRoutes_.hasActive()
			&& operationRouteReservations_.length == 0)
			shutdown();
	}

	version (unittest) package(cydo) bool hasThreadRouteForTest(string threadId)
	{
		return (threadId in sessions) !is null;
	}
}

private InitializeParams makeInitializeParams()
{
	static struct Capabilities
	{
		bool experimentalApi;
		// Notifications CyDo has no use for: Codex then does not send them.
		string[] optOutNotificationMethods;
	}
	auto capabilities = Capabilities(true, [
		"remoteControl/status/changed",
		// Codex sends this only when a request applies thread settings
		// (thread/settings/update, or turn/start overrides such as the
		// sandbox policy CyDo passes on every turn), to echo the
		// resulting model, effort, cwd, approval and sandbox settings.
		// CyDo chose those settings itself and is the app-server's only
		// client, so the echo carries nothing it doesn't already know.
		"thread/settings/updated",
		"thread/readState/changed",
		"turn/moderationMetadata",
		"thread/reverted",
	]);
	return InitializeParams(
		InitializeParams.ClientInfo("cydo", cydoVersion()),
		JSONFragment(toJson(capabilities))
	);
}

version (unittest) package(cydo) void observeCodexRequestSourceForTest(
	AppServerProcess server, void delegate(string) observe)
{
	server.codec.handleRequest = (JsonRpcRequest request) {
		observe(request.source);
		return server.handleServerRequest(request);
	};
}

version (unittest) package(cydo) AppServerProcess makeTestAppServerProcess(
	IConnection connection, bool startHandshake = false, AppServerProcess server = null,
	TokenUsageSink tokenUsageSink = null)
{
	if (server is null)
		server = new AppServerProcess;
	if (tokenUsageSink !is null)
		server.tokenUsageSink = tokenUsageSink;
	server.codec = new AgentRpcCodec(connection, &server.onTransportDisconnect);
	server.installDispatcher();
	if (startHandshake)
		server.sendInitialize();
	else
	{
		server.state_ = AppServerProcess.State.ready;
		server.startupEnding_.settle();
		server.readiness_.open();
	}
	return server;
}

unittest
{
	import std.algorithm : canFind;

	auto params = jsonParse!SO(toJson(makeInitializeParams()));
	auto methods = jsonParse!(string[])(
		params["capabilities"]["optOutNotificationMethods"].toJson());
	assert(!methods.canFind("mcpServer/startupStatus/updated"));
	foreach (method; [
		"remoteControl/status/changed",
		"thread/settings/updated",
		"thread/readState/changed",
		"turn/moderationMetadata",
		"thread/reverted",
	])
		assert(methods.canFind(method), "Missing initialize opt-out: " ~ method);
}

unittest
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : kill;
	import cydo.agent.process : FixtureProcessCleanup, rpcChildSurvivalProbe;
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, write;
	import std.path : buildPath;
	import std.format : format;
	import std.string : startsWith;

	auto scratch = TestDir("rpc");
	auto marker = buildPath(scratch.path, "marker");
	auto release = buildPath(scratch.path, "release");
	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c",
		`trap 'exit 42' TERM; read -r request; exec 1>&-; while IFS= read -r line; do :; done;` ~ rpcChildSurvivalProbe,
		"test", marker, release]));
	auto fixture = new FixtureProcessCleanup;
	auto guard = HangGuard("Codex startup eviction, child exit and gate release", &fixture.kill);
	scope (exit) guard.cancel();
	string[] order;
	string[] errors;
	auto pid = 0;
	bool aliveAtEviction;
	bool reapedAtGateRelease;
	CodexSessionRouteTarget route;
	route.onReaped = { order ~= "reaped"; };
	route.beginEnding = (EndingCause cause, string reason) {
		assert(cause == EndingCause.lost);
		order ~= "ending";
	};
	route.onServerExit = (int status) {
		assert(status == 0);
		order ~= "server exit";
	};
	server.registerSessionByTid(1, route);
	server.onShutdown_ = {
		if (guard.fired())
			return;
		pid = server.process.osPid;
		order ~= "evicted";
		aliveAtEviction = kill(pid, 0) == 0;
		onNextTick(socketManager, {
			if (!guard.fired())
				write(release, "");
		});
	};
	server.onReady({ order ~= "unexpected readiness"; }, (Exception e) {
		guard.cancel();
		order ~= "readiness failed";
		errors ~= e.msg;
	});
	server.startProcess({
		reapedAtGateRelease = kill(pid, 0) == -1 && errno == ESRCH;
		order ~= "gate released";
	});
	if (server.process !is null)
		fixture.capture(server.process, true);
	socketManager.loop();

	guard.assertNotFired();
	assert(aliveAtEviction && reapedAtGateRelease);
	assert(order == ["evicted", "reaped", "ending", "gate released", "readiness failed", "server exit"], format("%s", order));
	assert(errors.length == 1 && errors[0].startsWith("JSON-RPC connection closed: "));
	assert(exists(marker));
}

unittest
{
	import cydo.agent.process : FixtureProcessCleanup, rpcChildSurvivalProbe;
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, write;
	import std.path : buildPath;

	auto env = ScopedEnv(["CODEX_API_KEY": cast(string) null, "OPENAI_API_KEY": null]);

	auto scratch = TestDir("rpc");
	auto marker = buildPath(scratch.path, "marker");
	auto release = buildPath(scratch.path, "release");
	auto server = new AppServerProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c", q"SH
		trap 'exit 42' TERM
		read -r initialize
		printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
		read -r ready
		exec 1>&-
SH" ~ rpcChildSurvivalProbe, "test", marker, release]));
	auto fixture = new FixtureProcessCleanup;
	auto guard = HangGuard("Codex transport retirement and child exit after readiness", &fixture.kill);
	scope (exit) guard.cancel();
	server.onShutdown_ = {
		onNextTick(socketManager, {
			if (!guard.fired())
				write(release, "");
		});
	};
	int ready;
	Exception readinessError;
	int[] statuses;
	CodexSessionRouteTarget route;
	route.onServerExit = (int status) { guard.cancel(); statuses ~= status; };
	server.registerSessionByTid(1, route);
	server.onReady({
		++ready;
		server.sendRequest("test/ready", "{}").ignoreResult();
	}, (Exception e) { readinessError = e; });
	server.startProcess({});
	if (server.process !is null)
		fixture.capture(server.process, true);
	socketManager.loop();

	guard.assertNotFired();
	assert(readinessError is null, readinessError is null ? "" : readinessError.msg);
	assert(ready == 1 && statuses == [0]);
	assert(exists(marker));
}

unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;

	auto server = makeTestAppServerProcess(new TestCodexConnection);
	TranslatedEvent[] mineEvents;
	TranslatedEvent[] otherEvents;
	CodexSessionRouteTarget mine;
	CodexSessionRouteTarget other;
	mine.emitTranslatedEvent = (TranslatedEvent event) { mineEvents ~= event; };
	other.emitTranslatedEvent = (TranslatedEvent event) { otherEvents ~= event; };
	mine.onServerExit = (int) {};
	other.onServerExit = (int) {};
	server.registerSession("mine", mine);
	server.registerSession("other", other);
	server.registerSessionByTid(1, mine);
	server.registerOperationSessionByTid(server.reserveOperationRouteTid(), other);

	enum method = `unknown/"request`;
	foreach (params, otherCount; [
		`{"item":{"threadId":"other"},"threadId":"mine"}`: 0,
		`{"threadId":"mine","item":{"threadId":"other"}}`: 0,
		`{"item":{"threadId":"other"},"conversationId":"mine"}`: 0,
		`{"threadId":"mine","conversationId":"other"}`: 0,
		`{"threadId":"","conversationId":"mine"}`: 0,
		`{"threadId":{},"conversationId":"mine"}`: 0,
		`{"threadId":42,"conversationId":"mine"}`: 0,
		`{"threadId":true,"conversationId":"mine"}`: 0,
		`{"threadId":null,"conversationId":"mine"}`: 0,
		`{"threadId":[],"conversationId":"mine"}`: 0,
		`{"threadId":42,"conversationId":{}}`: 1,
		`{}`: 1,
		`{"item":{"threadId":"other","conversationId":"other"}}`: 1,
		`[{"threadId":"other"}]`: 1,
	])
	{
		mineEvents = null;
		otherEvents = null;
		auto line = `{"method":` ~ toJson(method) ~ `,"params":` ~ params ~ `,"emittedAtMs":1}`;
		auto request = codexWireRequest(line);
		bool handled;
		server.handleServerRequest(request).then((JsonRpcResponse response) {
			assert(response.isError && response.error.get.code == JsonRpcErrorCode.methodNotFound);
			handled = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();

		assert(handled, params);
		assert(mineEvents.length == 1 && otherEvents.length == otherCount, params);
		assert(jsonParse!SO(mineEvents[0].translated)["type"].deserializeTo!string == "agent/unrecognized");
		assert(mineEvents[0].raw == line);
		foreach (event; otherEvents)
			assert(jsonParse!SO(event.translated)["type"].deserializeTo!string == "agent/unrecognized");
	}
}

@("Codex dispatch errors preserve the RPC response and route task diagnostics")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;
	import std.algorithm : canFind;

	auto server = makeTestAppServerProcess(new TestCodexConnection);
	TranslatedEvent[] mineEvents;
	TranslatedEvent[] otherEvents;
	int completedItems;
	CodexSessionRouteTarget mine;
	mine.emitTranslatedEvent = (TranslatedEvent event) { mineEvents ~= event; };
	mine.handleItemCompleted = (ItemCompletedParams params, string raw) {
		if (++completedItems == 2)
			throw new Exception("boom");
	};
	CodexSessionRouteTarget other;
	other.emitTranslatedEvent = (TranslatedEvent event) { otherEvents ~= event; };
	mine.onServerExit = (int) {};
	mine.admitsDiagnostic = (string) => true;
	other.onServerExit = (int) {};
	other.admitsDiagnostic = (string) => true;
	server.registerSession("mine", mine);
	server.registerSession("other", other);
	server.registerSessionByTid(1, mine);
	server.registerOperationSessionByTid(server.reserveOperationRouteTid(), other);

	JsonRpcResponse dispatch(JsonRpcRequest request)
	{
		mineEvents = null;
		otherEvents = null;
		Nullable!JsonRpcResponse result;
		server.handleServerRequest(request).then((JsonRpcResponse response) {
			result = response;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
		drainNextTicks();
		assert(!result.isNull, request.method);
		return result.get;
	}

	TaskDiagnosticEvent diagnostic(TranslatedEvent[] events)
	{
		assert(events.length == 1);
		auto event = jsonParse!TaskDiagnosticEvent(events[0].translated);
		assert(event.type == "cydo/task_diagnostic");
		assert(event.severity == TaskDiagnosticSeverity.error);
		assert(event.subject == agentMessageHandlingFailedSubject);
		assert(events[0].retainAcrossReload);
		return event;
	}

	enum returnedToCodex = "returned this error to Codex";
	enum malformedLine = `{"method":"item/completed","params":{"threadId":"mine","item":"x"},"emittedAtMs":1}`;
	auto malformed = codexWireRequest(malformedLine);
	auto response = dispatch(malformed);
	assert(response.isError && response.error.get.code == JsonRpcErrorCode.invalidParams);
	auto body = diagnostic(mineEvents).body;
	assert(otherEvents.length == 0);
	assert(body.canFind(markdownLiteral(malformed.method)));
	assert(body.canFind("invalidParams") && body.canFind("-32602"));
	assert(body.canFind(markdownLiteral(response.error.get.message)));
	assert(!body.canFind(returnedToCodex));
	assert(mineEvents[0].raw == malformedLine);

	auto valid = codexWireRequest(
		`{"method":"item/completed","params":{"threadId":"mine","item":{"type":"agentMessage","id":"message","text":"Done"}}}`);
	assert(!dispatch(valid).isError);
	assert(completedItems == 1);
	assert(mineEvents.length == 0 && otherEvents.length == 0);

	response = dispatch(valid);
	assert(!response.isError);
	assert(diagnostic(mineEvents).body.canFind("boom"));
	assert(otherEvents.length == 0);

	// Use an item method so the request can carry a usable route and still
	// fail parameter deserialization.
	enum requestLine = `{"id":42,"method":"item/completed","params":{"threadId":"mine","item":"x"},"emittedAtMs":1}`;
	auto request = codexWireRequest(requestLine);
	response = dispatch(request);
	assert(response.isError && response.error.get.code == JsonRpcErrorCode.invalidParams);
	assert(response.id == request.id);
	assert(diagnostic(mineEvents).body.canFind(returnedToCodex));
	assert(otherEvents.length == 0);
	assert(mineEvents[0].raw == requestLine);

	malformed = codexWireRequest(`{"method":"item/completed","params":{"threadId":"","conversationId":42,"item":"x"},"emittedAtMs":1}`);
	response = dispatch(malformed);
	assert(response.isError && response.error.get.code == JsonRpcErrorCode.invalidParams);
	diagnostic(mineEvents);
	diagnostic(otherEvents);

	malformed = codexWireRequest(`{"method":"item/completed","params":{"threadId":"unregistered","item":"x"},"emittedAtMs":1}`);
	response = dispatch(malformed);
	assert(response.isError && response.error.get.code == JsonRpcErrorCode.invalidParams);
	assert(mineEvents.length == 0 && otherEvents.length == 0);

	auto ignored = codexWireRequest(
		`{"method":"codex/event/item.started","params":{"threadId":"mine"}}`);
	assert(!dispatch(ignored).isError);
	assert(mineEvents.length == 0 && otherEvents.length == 0);
}

version (linux)
@("Both Codex routes observe the memory attribution captured at app-server reap")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.agent.process : FixtureProcessCleanup, attachMemoryScopeFixture;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
	import std.file : mkdir, write;

	auto scratch = TestDir("codex-memory");
	enum scopePath = "/run-app-server.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	auto events = dir ~ "/memory.events.local";
	write(events, "oom 3\noom_kill 4\n");
	write(dir ~ "/cgroup.procs", "");

	auto server = makeTestAppServerProcess(new TestCodexConnection);
	server.process = new AgentProcess(["/bin/sh", "-c", "read -r go; exit 137"]);
	auto fixture = new FixtureProcessCleanup(server.process);
	auto guard = HangGuard("Codex task and operation exits after memory attribution", &fixture.kill);
	scope (exit) guard.cancel();
	attachMemoryScopeFixture(server.process, scratch.path, scopePath);
	server.process.onExit = &server.confirmedExit;

	Nullable!MemoryKill[] observations;
	int[] statuses;
	void onExit(int status)
	{
		statuses ~= status;
		observations ~= server.memoryKill;
		// Once the first route sees the result, replace the evidence. Both routes
		// must receive the snapshot taken when the common process was reaped.
		write(events, "oom 10\noom_kill 20\n");
		if (observations.length == 2)
			guard.cancel();
	}
	CodexSessionRouteTarget route;
	route.onServerExit = &onExit;
	server.registerSessionByTid(1, route);
	server.registerOperationSessionByTid(server.reserveOperationRouteTid(), route);

	write(events, "oom 4\noom_kill 5\n");
	server.process.sendMessage("go");
	socketManager.loop();
	guard.assertNotFired();
	auto expected = Nullable!MemoryKill(MemoryKill(MemoryKiller.kernelTaskLimit, 1));
	assert(statuses == [137, 137] && observations == [expected, expected]);
}

@("Server exit notifies task and thread-only routes once")
unittest
{
	auto server = new AppServerProcess;
	int[] taskExits;
	int[] childExits;
	CodexSessionRouteTarget task;
	task.onServerExit = (int status) { taskExits ~= status; };
	server.registerSessionByTid(1, task);
	server.registerSession("owner", task);
	CodexSessionRouteTarget child;
	child.onServerExit = (int status) { childExits ~= status; };
	server.registerSession("child", child);

	server.confirmedExit(1);
	socketManager.loop();

	assert(taskExits == [1] && childExits == [1]);
	assert(!server.taskRoutes_.hasActive() && server.sessions.length == 0);
}

@("R8-2b and R8-3: Codex status and outcome agree for every short notification ordering")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	enum Event { active, idle, unloaded, error, startA, startB, failA, failB, finishA }
	enum string[] notifications = [
		`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"active"}}}`,
		`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"idle"}}}`,
		`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"notLoaded"}}}`,
		`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"systemError"}}}`,
		`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"a","rootTurnId":"a"}}}`,
		`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"b","rootTurnId":"b"}}}`,
		`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"a","status":"failed"}}}`,
		`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"b","status":"failed"}}}`,
		`{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"a","status":"completed"}}}`,
	];

	foreach (length; 1 .. 5)
	{
		size_t count = 1;
		foreach (_; 0 .. length)
			count *= notifications.length;
		foreach (sequence; 0 .. count)
		{
			auto connection = new TestCodexConnection;
			auto server = makeTestAppServerProcess(connection);
			struct Observer { NativeRunView view; int exits; }
			auto observers = new Observer[length + 1];
			void attach(size_t index)
			{
				server.watch("child", (NativeRunView view) {
					observers[index].view = view;
					observers[index].exits += view.hostGone;
				});
			}

			bool running, systemError;
			string currentTurn;
			NativeRunOutcome outcome;
			size_t digits = sequence;
			foreach (position; 0 .. length)
			{
				attach(position);
				assert(observers[position].view == NativeRunView(running,
					running ? NativeRunOutcome.none : outcome));
				auto event = cast(Event)(digits % notifications.length);
				digits /= notifications.length;
				final switch (event)
				{
					case Event.active:
						if (!running)
						{
							currentTurn = null;
							outcome = NativeRunOutcome.none;
							systemError = false;
						}
						running = true;
						break;
					case Event.idle:
					case Event.unloaded:
						if (running && outcome == NativeRunOutcome.none)
							outcome = NativeRunOutcome.completed;
						running = false;
						systemError = false;
						break;
					case Event.error:
						running = false;
						systemError = true;
						outcome = NativeRunOutcome.failed;
						break;
					case Event.startA:
					case Event.startB:
						currentTurn = event == Event.startA ? "a" : "b";
						outcome = NativeRunOutcome.none;
						break;
					case Event.failA:
					case Event.failB:
					case Event.finishA:
						if (currentTurn == (event == Event.failB ? "b" : "a"))
							outcome = event == Event.finishA && !systemError
								? NativeRunOutcome.completed : NativeRunOutcome.failed;
						break;
				}

				connection.receiveNotification(notifications[event]);
				foreach (observer; observers[0 .. position + 1])
					assert(observer.view == NativeRunView(running,
						running ? NativeRunOutcome.none : outcome));
			}

			server.confirmedExit(0);
			drainNextTicksAndDueTimers();
			// A later event in the same stream cannot revive an exited host.
			server.makeRouter().threadStatusChanged(ThreadStatusChangedParams("child",
				CodexThreadStatus("active"))).ignoreResult();
			attach(length);
			foreach (observer; observers)
			{
				assert(observer.exits == 1);
				assert(observer.view == NativeRunView(false,
					running ? NativeRunOutcome.failed : outcome, true));
			}
		}
	}
}

@("Codex native run watches survive retirement and stop pushing after cancel")
unittest
{
	import std.exception : assertThrown;
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	NativeRunView[] retained, cancelled;
	server.watch("child", (NativeRunView view) { retained ~= view; });
	auto handle = server.watch("child", (NativeRunView view) { cancelled ~= view; });
	assert(retained == [NativeRunView.init] && retained == cancelled);
	handle.cancel();

	CodexSessionRouteTarget route;
	route.onServerExit = (int) {};
	server.registerSessionByTid(1, route);
	connection.receiveNotification(`{"method":"thread/status/changed","params":{"threadId":"child","status":{"type":"active","activeFlags":[]}}}`);
	server.unregisterSessionByTid(1, route.onServerExit);
	assert(server.state == AppServerProcess.State.retiring);
	server.makeRouter().threadStatusChanged(ThreadStatusChangedParams("child",
		CodexThreadStatus("idle"))).ignoreResult();
	assert(retained == [NativeRunView.init, NativeRunView(true),
		NativeRunView(false, NativeRunOutcome.completed)]);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(retained[$ - 1] == NativeRunView(false, NativeRunOutcome.completed, true));
	assert(cancelled == [NativeRunView.init]);
	assertThrown!Exception(nativeThreadStatus("unknown"));
	bool handled;
	server.makeRouter().dispatch(codexWireRequest(
		`{"method":"turn/started","params":{"threadId":"child","turn":{"id":"turn"}}}`))
		.then((JsonRpcResponse response) {
			assert(response.isError && response.error.get.code == JsonRpcErrorCode.internalError);
			assert(response.error.get.message == "Codex turn/started has no rootTurnId");
			handled = true;
		}).ignoreResult();
	drainNextTicksAndDueTimers();
	assert(handled);
}

@("Interrupting a native thread uses an empty turn ID and propagates the RPC failure")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError;
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	bool finished;
	string error;
	server.interruptThread("child").then(() { finished = true; },
		(Exception e) { error = e.msg; }).ignoreResult();
	auto request = connection.takeRequest("turn/interrupt");
	assert(jsonParse!TurnInterruptParams(toJson(request.params)) == TurnInterruptParams("child", ""));
	drainNextTicks();
	assert(!finished && error is null);
	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.internalError, "submission failed");
	connection.respond(request, refused);
	drainNextTicks();
	assert(!finished && error == "submission failed");
}

@("Codex releaseThread deduplicates requests and settles on thread/closed or notLoaded")
unittest
{
	import std.exception : assertThrown;
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;

	assertThrown!Exception(jsonParse!ThreadUnsubscribeResult(`{"status":"bogus"}`));

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto opTid = server.reserveOperationRouteTid();
	scope (exit) server.cancelOperationRouteReservation(opTid);

	TranslatedEvent[] emitted;
	CodexSessionRouteTarget route;
	route.onServerExit = (int) {};
	route.emitTranslatedEvent = (TranslatedEvent event) { emitted ~= event; };
	server.registerSessionByTid(1, route);

	// An unrequested thread/closed produces no unrecognized event on any route.
	connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"unrequested"}}`);
	drainNextTicks();
	assert(emitted.length == 0);

	// Deduplication: second call returns the same promise and sends no second request.
	auto p1 = server.releaseThread("t-unsub");
	auto p2 = server.releaseThread("t-unsub");
	assert(p1 is p2 && server.hasPendingRelease("t-unsub"));
	auto req1 = connection.takeRequest("thread/unsubscribe");
	assert(jsonParse!ThreadUnsubscribeParams(toJson(req1.params)).threadId == "t-unsub");
	assert(connection.sentMessages.length == 0);

	ThreadRelease[] settled1;
	p1.then((ThreadRelease r) { settled1 ~= r; }).ignoreResult();

	// Status "unsubscribed" leaves the release pending.
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	connection.respond(req1, unsubscribed);
	drainNextTicks();
	assert(settled1.length == 0 && server.hasPendingRelease("t-unsub"));

	// A thread/closed for a different thread does not settle it.
	connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"other"}}`);
	drainNextTicks();
	assert(settled1.length == 0 && server.hasPendingRelease("t-unsub") && emitted.length == 0);

	// A thread/closed for the matching thread settles it as unloaded.
	connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"t-unsub"}}`);
	drainNextTicks();
	assert(settled1 == [ThreadRelease(ThreadRelease.Cause.unloaded, 0)]);
	assert(!server.hasPendingRelease("t-unsub"));

	// Status "notSubscribed" leaves the release pending until thread/closed.
	ThreadRelease[] settledNotSub;
	server.releaseThread("t-notsub").then((ThreadRelease r) { settledNotSub ~= r; }).ignoreResult();
	auto reqNotSub = connection.takeRequest("thread/unsubscribe");
	JsonRpcResponse notSub;
	notSub.result = SO.from(["status": "notSubscribed"]);
	connection.respond(reqNotSub, notSub);
	drainNextTicks();
	assert(settledNotSub.length == 0 && server.hasPendingRelease("t-notsub"));
	connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"t-notsub"}}`);
	drainNextTicks();
	assert(settledNotSub == [ThreadRelease(ThreadRelease.Cause.unloaded, 0)]);

	// An error reply leaves the release pending until thread/closed.
	ThreadRelease[] settledErr;
	server.releaseThread("t-err").then((ThreadRelease r) { settledErr ~= r; }).ignoreResult();
	auto reqErr = connection.takeRequest("thread/unsubscribe");
	JsonRpcResponse refused;
	refused.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "refused");
	connection.respond(reqErr, refused);
	drainNextTicks();
	assert(settledErr.length == 0 && server.hasPendingRelease("t-err"));
	connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"t-err"}}`);
	drainNextTicks();
	assert(settledErr == [ThreadRelease(ThreadRelease.Cause.unloaded, 0)]);

	// Status "notLoaded" settles immediately as unloaded.
	ThreadRelease[] settledNotLoaded;
	server.releaseThread("t-notloaded").then((ThreadRelease r) { settledNotLoaded ~= r; }).ignoreResult();
	auto reqNotLoaded = connection.takeRequest("thread/unsubscribe");
	JsonRpcResponse notLoaded;
	notLoaded.result = SO.from(["status": "notLoaded"]);
	connection.respond(reqNotLoaded, notLoaded);
	drainNextTicks();
	assert(settledNotLoaded == [ThreadRelease(ThreadRelease.Cause.unloaded, 0)]);
	assert(!server.hasPendingRelease("t-notloaded"));

	server.unregisterSessionByTid(1, route.onServerExit);
	assert(emitted.length == 0);
}

@("Codex releaseThread ignores thread/closed while retiring and settles on confirmed exit")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	// shutdown() -> ignores thread/closed, settles as shutdown on confirmedExit(0).
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		ThreadRelease[] settled;
		server.releaseThread("t-shut").then((ThreadRelease r) { settled ~= r; }).ignoreResult();
		connection.takeRequest("thread/unsubscribe");
		server.shutdown();
		assert(server.state == AppServerProcess.State.retiring);
		connection.receiveNotification(`{"method":"thread/closed","params":{"threadId":"t-shut"}}`);
		drainNextTicks();
		assert(settled.length == 0 && server.hasPendingRelease("t-shut"));
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
		assert(settled == [ThreadRelease(ThreadRelease.Cause.shutdown, 0)]);
		assert(!server.hasPendingRelease("t-shut"));
	}

	// kill() -> settles as serverExit with injected status.
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		ThreadRelease[] settled;
		server.releaseThread("t-kill").then((ThreadRelease r) { settled ~= r; }).ignoreResult();
		connection.takeRequest("thread/unsubscribe");
		assert(server.kill());
		server.confirmedExit(137);
		drainNextTicksAndDueTimers();
		assert(settled == [ThreadRelease(ThreadRelease.Cause.serverExit, 137)]);
	}

	// terminate() -> settles as serverExit with injected status.
	{
		auto connection = new TestCodexConnection;
		auto server = makeTestAppServerProcess(connection);
		ThreadRelease[] settled;
		server.releaseThread("t-term").then((ThreadRelease r) { settled ~= r; }).ignoreResult();
		connection.takeRequest("thread/unsubscribe");
		server.terminate();
		server.confirmedExit(143);
		drainNextTicksAndDueTimers();
		assert(settled == [ThreadRelease(ThreadRelease.Cause.serverExit, 143)]);
	}
}

@("AppServerProcess retires when only child thread routes remain")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	CodexSessionRouteTarget ownerRoute;
	ownerRoute.onServerExit = (int) {};
	int[] childExits;
	CodexSessionRouteTarget childRoute;
	childRoute.onServerExit = (int status) { childExits ~= status; };

	server.registerSessionByTid(1, ownerRoute);
	server.registerSession("owner-thread", ownerRoute);
	server.registerSession("child-thread", childRoute);
	auto opTid = server.reserveOperationRouteTid();

	// Unregistering the owner task route leaves the operation reservation keeping it ready.
	auto release = server.unregisterSession("owner-thread", ownerRoute.onServerExit);
	assert(release !is null);
	release.ignoreResult();
	server.unregisterSessionByTid(1, ownerRoute.onServerExit);
	assert(server.state == AppServerProcess.State.ready);
	assert(server.hasThreadRouteForTest("child-thread"));

	// Cancelling the last operation reservation retires the server even though child-thread is still routed.
	server.cancelOperationRouteReservation(opTid);
	assert(server.state == AppServerProcess.State.retiring);
	server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(childExits == [0]);
}

@("Codex observes usage on an unrouted child and tracks its spawn and rerouted model")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	TokenUsageObservation[] observed;
	server.tokenUsageSink = (observation) { observed ~= observation; };

	enum usage = `{"method":"thread/tokenUsage/updated","params":{"threadId":"child","turnId":"turn","tokenUsage":{` ~
		`"total":{"totalTokens":81,"inputTokens":60,"cachedInputTokens":30,"cacheWriteInputTokens":10,"outputTokens":21,"reasoningOutputTokens":7},` ~
		`"last":{"totalTokens":27,"inputTokens":20,"cachedInputTokens":10,"cacheWriteInputTokens":3,"outputTokens":7,"reasoningOutputTokens":2}}}}`;
	connection.receiveNotification(usage);
	drainNextTicks();
	enum total = TokenCounts(20, 30, 10, 21, 7);
	enum last = TokenCounts(7, 10, 3, 7, 2);
	assert(observed == [TokenUsageObservation.cumulative("codex:child", "", total, last)]);

	connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"parent","turnId":"turn","item":{` ~
		`"type":"collabAgentToolCall","id":"spawn","status":"completed","tool":"spawnAgent","model":"small",` ~
		`"senderThreadId":"parent","receiverThreadIds":["child"]}}}`);
	connection.receiveNotification(usage);
	drainNextTicks();
	assert(observed.length == 2);
	assert(observed[$ - 1] == TokenUsageObservation.cumulative("codex:child", "small", total, last));

	connection.receiveNotification(`{"method":"model/rerouted","params":{"threadId":"child","turnId":"turn",` ~
		`"fromModel":"small","toModel":"large","reason":"highRiskCyberActivity"}}`);
	connection.receiveNotification(usage);
	drainNextTicks();
	assert(observed.length == 3);
	assert(observed[$ - 1] == TokenUsageObservation.cumulative("codex:child", "large", total, last));

	import std.array : replace;
	connection.receiveNotification(usage.replace(`"turnId":"turn"`, `"turnId":"next"`));
	drainNextTicks();
	assert(observed.length == 4);
	assert(observed[$ - 1] == TokenUsageObservation.cumulative("codex:child", "small", total, last));
}

@("Codex credits unrouted root and V2 child usage to models in native notifications")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;
	import std.range : enumerate;
	import std.string : lineSplitter;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	TokenUsageObservation[] observed;
	server.tokenUsageSink = (observation) { observed ~= observation; };
	enum capture = import("codex-child/v2.jsonl");
	foreach (index, line; capture.lineSplitter.enumerate)
		if (index == 0 || index == 5 || index == 10 || index == 22)
			connection.receiveNotification(line.idup);
	drainNextTicks();
	assert(observed.length == 2);
	assert(observed[0].stream == "codex:01a22d90-2e6d-7ea2-9ee1-b3c5847cf777");
	assert(observed[0].model == "gpt-5.6-sol" && observed[0].last.output == 20);
	assert(observed[1].stream == "codex:01a22d90-2ed2-7dc2-bc9b-79149dde99b8");
	assert(observed[1].model == "gpt-5.6-sol" && observed[1].last.output == 17);
}

@("Codex discards token usage with negative uncached input")
unittest
{
	import std.array : replace;
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.foundation.testing : drainNextTicks;

	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	size_t observed;
	server.tokenUsageSink = (_) { observed++; };
	enum total = `{"totalTokens":27,"inputTokens":20,"cachedInputTokens":10,"cacheWriteInputTokens":3,"outputTokens":7}`;
	enum last = `{"totalTokens":13,"inputTokens":9,"cachedInputTokens":5,"cacheWriteInputTokens":2,"outputTokens":4}`;
	void push(string totalCounts, string lastCounts)
	{
		connection.receiveNotification(`{"method":"thread/tokenUsage/updated","params":{"threadId":"thread",` ~
			`"turnId":"turn","tokenUsage":{"total":` ~ totalCounts ~ `,"last":` ~ lastCounts ~ "}}}");
		drainNextTicks();
	}

	push(total.replace(`"inputTokens":20`, `"inputTokens":12`), last);
	push(total, last.replace(`"inputTokens":9`, `"inputTokens":6`));
	assert(observed == 0);
	push(total, last);
	assert(observed == 1);
}
