module cydo.agent.sdk;

import cydo.foundation.observed : Observed;

import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : TestDir;

import std.exception : enforce;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType, socketManager;
version (unittest) import ae.net.asockets : IConnection, onNextTick;
import ae.net.jsonrpc.binding : JsonRpcDispatcher, jsonRpcDispatcher,
	RPCFlatten, RPCName, RPCNamedParams;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, isOwnedJson, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import cydo.foundation.json : SerializedObject;

private alias SO = SerializedObject!(immutable char);
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.session : EndingCause, StartupEndingHold, ToolAdmissionCancellation,
	ToolAdmissionRequest, ToolAdmissionSession;
import cydo.agent.process : AgentProcess, AgentRpcCodec, ExecFailure, FramingMode, ProcessEnding, ReadinessQueue,
	SpawnInvocation, ProcessPurpose, scheduleOwnerExit;

// ---------------------------------------------------------------------------
// Param/result structs for SDK server-initiated methods.
// ---------------------------------------------------------------------------

// ---- Permission ----

struct SdkPermissionResult
{
	string kind;
	@JSONOptional string feedback;

	enum denied = SdkPermissionResult("denied-no-approval-rule-and-could-not-request-from-user");
}

package(cydo.agent) struct HandlePermissionRequestParams
{
	string sessionId;
	string requestId;
	SdkPermissionResult result;
}

// ---- Session event ----

@JSONPartial
struct SdkEvent
{
	string id;
	string timestamp;
	@JSONOptional string parentId;
	string type;
	@JSONOptional bool ephemeral;
	@JSONOptional string agentId;
	@JSONOptional Nullable!bool checkpoint;
	@JSONOptional string occurredAt;
	SO data;
}

static assert(isOwnedJson!SdkEvent);

@RPCFlatten @JSONPartial
struct SdkSessionEventParams
{
	string sessionId;
	SdkEvent event;
}

// ---- Ping ----

struct PingParams
{
	string message;
}

@JSONPartial
struct PingResult
{
	string message;
	int protocolVersion;
}

@JSONPartial
struct AuthStatusResult
{
	bool isAuthenticated;
	@JSONOptional string statusMessage;
}

// ---- Session results ----

@JSONPartial
struct SessionResult
{
	@JSONOptional string workspacePath;
}

@JSONPartial
struct SessionSendResult
{
	@JSONOptional string messageId;
}

struct EmptyResult {}

// ---------------------------------------------------------------------------
// SdkSessionHandler — per-session event sink wired up by CopilotSession.
// ---------------------------------------------------------------------------

package(cydo.agent) interface SdkSessionHandler
{
	void handleEvent(SdkEvent event);
	@property bool inputClosed();
	Nullable!SdkPermissionResult permissionEventDecision();
	void handleStderr(string line);
	void handleServerExit(int status, Exception startupError);
	void beginEnding(EndingCause cause, string reason);
	void notifyReaped();
	void notifyInputState();
	void notifyPublishedStateChanged();
}

// ---------------------------------------------------------------------------
// ISdkServer — methods the SDK server calls on us.
// ---------------------------------------------------------------------------

@RPCNamedParams
private interface ISdkServer
{
	// Server → Client notification
	@RPCName("session.event")
	Promise!void sessionEvent(SdkSessionEventParams params);

}

// ---------------------------------------------------------------------------
// SdkServerRouter — routes incoming requests/notifications to sessions.
// ---------------------------------------------------------------------------

private class SdkServerRouter : ISdkServer
{
	private SdkProcess server;

	this(SdkProcess s) { server = s; }

	Promise!void sessionEvent(SdkSessionEventParams params)
	{
		auto session = params.sessionId in server.sessions;
		if (params.event.type == "permission.requested")
		{
			auto decision = session is null || (*session).inputClosed
				? Nullable!SdkPermissionResult(SdkPermissionResult.denied)
				: (*session).permissionEventDecision();
			if (!decision.isNull)
				server.respondToPermissionEvent(params.sessionId, params.event, decision.get);
		}
		else if (params.event.type == "permission.completed")
			server.withdrawPermissionEvent(params.sessionId, params.event.data);
		if (session !is null && (!params.event.ephemeral || params.event.type != "permission.requested"))
			(*session).handleEvent(params.event);
		return resolve();
	}

}

// ---------------------------------------------------------------------------
// SdkProcess — manages a JSON-RPC 2.0 SDK subprocess.
// One instance per CopilotAgent (shared across sessions).
// One instance per CopilotAgent (shared across sessions).
// ---------------------------------------------------------------------------

/// How retirement ends the child.
/// `session` hosts own a native session and close stdin for a cooperative exit.
/// `stateless` hosts hold no state and receive SIGKILL on retirement.
enum SdkHost { session, stateless }

/// Startup opens readiness. Retirement stops new RPCs before reporting the exit
/// cause and signals stateless hosts. Only confirmed exit, deferred behind codec
/// continuations, closes readiness and notifies the registered sessions.
class SdkProcess
{
	private Observed!AgentProcess process;
	private immutable SdkHost host_;
	private AgentRpcCodec codec;
	private JsonRpcDispatcher!ISdkServer serverDispatcher;

	enum State { starting, initializing, ready, retiring, dead }
	private Observed!State state_ = Observed!State(State.starting);

	// Session routing: sessionId → handler
	private SdkSessionHandler[string] sessions;

	private void bindPublishedState()
	{
		state_.bind(&notifyPublishedStateChanged);
		process.bind(&notifyPublishedStateChanged);
	}

	private void notifyPublishedStateChanged()
	{
		foreach (session; sessions)
			session.notifyPublishedStateChanged();
	}

	private enum Retirement { transport, startupFailure, shutdown }
	private Retirement retirement_;
	private bool statelessKillSettled_;
	private bool exitQueued_;
	private ReadinessQueue readiness_;
	private Exception startupError_;
	private State stateBeforeRetirement_;

	package(cydo.agent) void delegate(int status) onProcessExit;
	package(cydo.agent) void delegate() onRetiring;

	version (unittest) private bool exitOnRetireForTest;

	version (unittest)
	this(SpawnInvocation launch, string[string] env, string workDir, string logName,
		void delegate() cleanup = null, ProcessPurpose purpose = ProcessPurpose.agent,
		SdkHost host = SdkHost.session)
	{
		this(launch.withLauncherForTest(env, workDir), logName, cleanup, purpose, host);
	}

	this(SpawnInvocation launch, string logName,
		void delegate() cleanup = null, ProcessPurpose purpose = ProcessPurpose.agent,
		SdkHost host = SdkHost.session)
	{
		bindPublishedState();
		host_ = host;
		process = new AgentProcess(launch, mode: FramingMode.contentLength,
			logName: logName, purpose: purpose);
		process.onStateChanged = &notifyPublishedStateChanged;

		if (host_ == SdkHost.stateless)
			process.onForcedShutdown = {
				shutdown();
				return statelessKillSettled_;
			};
		codec = process.attachJsonRpcCodec(&onTransportDisconnect);
		auto router = new SdkServerRouter(this);
		serverDispatcher = jsonRpcDispatcher!ISdkServer(router);
		codec.handleRequest = &serverDispatcher.dispatch;

		process.onInputClosed = {
			foreach (session; sessions.values)
				session.notifyInputState();
		};
		process.onStderrLine = (string line) {
			bool routed = false;
			foreach (session; sessions)
			{
				session.handleStderr(line);
				routed = true;
			}
			if (!routed)
			{
				import std.stdio : stderr;
				stderr.writeln("[sdk/pre-session-stderr] " ~ line);
			}
		};

		process.onExit = (int status) {
			if (cleanup !is null)
				cleanup();
			if (onProcessExit !is null)
				onProcessExit(status);
			confirmedExit(status);
		};
		process.onHeldReaped = { if (heldReapedHandler_) heldReapedHandler_(); };
		process.onReaped = {
			foreach (session; sessions.values)
				session.notifyReaped();
		};
		process.onEnding = (ProcessEnding cause, string reason) {
			final switch (cause)
			{
			case ProcessEnding.transportLost:
				observeTransportEnding(EndingCause.lost, "lost contact with the Copilot SDK: " ~ reason);
				break;
			case ProcessEnding.reaped:
				observeTransportEnding(EndingCause.exited, "Copilot SDK exited");
				break;
			}
		};

		sendPing();
	}

	version (unittest) private this(IConnection connection,
		bool sendInitializationPing, bool exitOnRetire)
	{
		host_ = SdkHost.session;
		bindPublishedState();
		exitOnRetireForTest = exitOnRetire;
		codec = new AgentRpcCodec(connection, &onTransportDisconnect);
		auto router = new SdkServerRouter(this);
		serverDispatcher = jsonRpcDispatcher!ISdkServer(router);
		codec.handleRequest = &serverDispatcher.dispatch;
		if (sendInitializationPing)
			sendPing();
		else
		{
			state_ = State.ready;
			startupEnding_.settle();
			readiness_.open();
		}
	}

	@property Nullable!MemoryKill memoryKill()
	{
		return process is null ? Nullable!MemoryKill.init : process.memoryKill;
	}

	@property Nullable!ExecFailure execFailure()
	{
		version (unittest)
			if (process is null)
				return Nullable!ExecFailure.init;
		return process.execFailure;
	}

	@property State state() { return state_; }
	@property bool dead() const { return state_ >= State.retiring; }
	@property bool inputClosed() { return dead || (process !is null && process.inputClosed); }

	void registerSession(string sessionId, SdkSessionHandler handler)
	{
		enforce(state_ != State.dead, "Cannot register a session on an exited Copilot SDK");
		sessions[sessionId] = handler;
	}

	void unregisterSession(string sessionId)
	{
		sessions.remove(sessionId);
	}

	void shutdown() { retire(Retirement.shutdown); }

	void terminate()
	{
		assert(host_ == SdkHost.session);
		if (process !is null)
			process.terminate();
		shutdown();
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
		version (unittest)
			if (process is null)
				return !exitQueued_;
		return process !is null && process.canKill;
	}

	bool kill()
	{
		assert(host_ == SdkHost.session);
		const killable = canKill;
		if (process !is null && (killable || process.frozen))
		{
			auto effective = process.kill();
			assert(effective || !killable);
		}
		if (!killable)
			return false;
		const started = beginRetiring(Retirement.shutdown);
		if (startupEnding_.discard() || started)
			announceEnding(EndingCause.requested, "killing Copilot SDK");
		return true;
	}

	private bool beginRetiring(Retirement cause)
	{
		if (dead)
			return false;
		stateBeforeRetirement_ = state_;
		state_ = State.retiring;
		retirement_ = cause;
		if (onRetiring !is null)
			onRetiring();
		if (host_ == SdkHost.stateless)
		{
			assert(process !is null);
			process.kill(); // No-op once reaped.
			statelessKillSettled_ = true;
		}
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
		foreach (session; sessions.values)
			session.beginEnding(routeCause, reason);
	}

	private void retire(Retirement cause, string detail = null)
	{
		thawForEnd();
		string reason;
		switch (cause)
		{
			case Retirement.transport: reason = "lost contact with the Copilot SDK"; break;
			case Retirement.startupFailure: reason = "Copilot SDK startup failed"; break;
			default: reason = "shutting down"; break;
		}
		if (detail.length)
			reason ~= ": " ~ detail;
		auto routeCause = cause == Retirement.startupFailure ? EndingCause.startupFailed : EndingCause.lost;
		bool started;
		if (cause == Retirement.transport)
			started = observeTransportEnding(routeCause, reason);
		else
		{
			started = beginRetiring(cause);
			if (startupEnding_.discard() || started)
				announceEnding(routeCause, reason);
		}
		final switch (host_)
		{
		case SdkHost.session:
			if (process !is null)
				process.retire();
			else if (started)
			{
				version (unittest)
					if (exitOnRetireForTest)
						confirmedExit(1);
			}
			break;
		case SdkHost.stateless:
			break;
		}
	}
	void onReady(void delegate() ready, void delegate(Exception) failed)
	{
		readiness_.wait(ready, failed);
	}

	package(cydo.agent) void confirmedExit(int status)
	{
		observeTransportEnding(EndingCause.exited, "Copilot SDK exited");
		if (exitQueued_)
			return;
		exitQueued_ = true;
		scheduleOwnerExit({ fanout(status); });
	}

	private void fanout(int status)
	{
		import std.logger : warningf;

		auto held = startupEnding_.settle();
		if (!held.isNull)
			announceEnding(held.get.cause, held.get.reason);
		auto failure = startupError_ is null ? new Exception("Copilot SDK exited") : startupError_;
		if (!readiness_.isOpen && (retirement_ == Retirement.transport || startupError_ !is null))
			warningf("Copilot SDK startup failed (pid %s, state %s): %s: %s",
				process is null ? 0 : process.registeredPid, stateBeforeRetirement_, typeid(failure).name, failure.msg);
		state_ = State.dead;
		readiness_.close(failure);
		foreach (session; sessions.values)
			session.handleServerExit(status, startupError_);
	}

	/// Respond to the event-based permission request while the SDK is writable.
	private ToolAdmissionCancellation[string] pendingPermissionAdmissions_;

	private void withdrawPermissionEvent(string sessionId, SO data)
	{
		@JSONPartial static struct Completed { string requestId; }
		auto id = sessionId ~ ":" ~ jsonParse!Completed(data.toJson()).requestId;
		if (auto pending = id in pendingPermissionAdmissions_)
		{
			auto cancellation = *pending;
			pendingPermissionAdmissions_.remove(id);
			cancellation.cancel();
		}
	}

	private void respondToPermissionEvent(string sessionId, SdkEvent event, SdkPermissionResult result)
	{
		if (state_ != State.ready || inputClosed)
			return;
		@JSONPartial static struct Request
		{
			@JSONPartial static struct Permission
			{
				string kind, toolCallId, serverName;
			}
			string requestId;
			bool resolvedByHook;
			Permission permissionRequest;
		}
		Request req;
		try req = jsonParse!Request(event.data.toJson());
		catch (Exception) return;
		if (req.requestId.length == 0 || req.resolvedByHook)
			return;

		void reply(SdkPermissionResult decision)
		{
			if (state_ != State.ready || inputClosed)
				return;
			sendRequest("session.permissions.handlePendingPermissionRequest",
				toJson(HandlePermissionRequestParams(sessionId, req.requestId, decision)))
				.then((JsonRpcResponse) {}, (Exception e) {
					import std.logger : warningf;
					warningf("Copilot permission response failed: %s", e.msg);
				}).ignoreResult();
		}
		auto route = sessions.get(sessionId, null);
		auto gate = cast(ToolAdmissionSession) route;
		auto permission = req.permissionRequest;
		if (result.kind != "approve-once" || gate is null || !permission.toolCallId.length
			|| (permission.kind == "mcp" && permission.serverName == "cydo"))
		{
			reply(result);
			return;
		}
		auto id = sessionId ~ ":" ~ req.requestId;
		auto cancellation = new ToolAdmissionCancellation;
		pendingPermissionAdmissions_[id] = cancellation;
		gate.admitTool(ToolAdmissionRequest(permission.toolCallId, event.agentId, cancellation)).then({
			if (!pendingPermissionAdmissions_.remove(id))
				return;
			auto current = sessions.get(sessionId, null);
			auto currentDecision = current is route && !current.inputClosed && !inputClosed && state_ == State.ready
				&& cancellation.maySend()
				? current.permissionEventDecision().get : SdkPermissionResult.denied;
			if (currentDecision.kind != "approve-once")
				cancellation.cancel();
			reply(currentDecision);
		}, (Exception) {
			if (pendingPermissionAdmissions_.remove(id))
				reply(SdkPermissionResult.denied);
		}).ignoreResult();
	}

	/// Send a JSON-RPC request, returning a promise for the response.
	Promise!JsonRpcResponse sendRequest(string method, string params)
	{
		if (dead)
			return reject!JsonRpcResponse(new Exception("Copilot SDK is not running"));
		if (state_ != State.ready)
			return reject!JsonRpcResponse(new Exception("Copilot SDK is not ready"));
		return sendRpcRequest(method, params);
	}

	private Promise!JsonRpcResponse sendRpcRequest(string method, string params)
	{
		JsonRpcRequest req;
		req.method = method;
		req.params = jsonParse!SO(params);
		return codec.sendRequest(req);
	}

	Promise!void requireAuthentication()
	{
		return sendRequest("auth.getStatus", `{}`).then((JsonRpcResponse response) {
			if (response.isError)
				throw new JsonRpcException(response.error.get);
			auto status = response.result.deserializeTo!AuthStatusResult();
			if (!status.isAuthenticated)
				throw new Exception("Copilot CLI is not authenticated: " ~ status.statusMessage);
		});
	}

	/// Send a JSON-RPC notification (no id, no response expected).
	void sendNotification(string method, string params)
	{
		if (state_ != State.ready || inputClosed)
			return;
		JsonRpcRequest req;
		req.method = method;
		req.params = jsonParse!SO(params);
		codec.sendNotification(req);
	}

	// ---- Initialization handshake ----

	private void sendPing()
	{
		state_ = State.initializing;
		sendRpcRequest("ping", `{"message":"health check"}`)
		.then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				recordStartupReplyFailure(new Exception(resp.error.get.message));
				return;
			}
			int protocolVersion;
			try
				protocolVersion = resp.result.deserializeTo!PingResult().protocolVersion;
			catch (Exception error)
			{
				recordStartupReplyFailure(error);
				return;
			}
			if (protocolVersion != 4)
			{
				import std.format : format;
				recordStartupReplyFailure(new Exception(format(
					"Copilot CLI speaks SDK protocol %s; CyDo requires protocol 4 (Copilot CLI 1.0.123 or newer)",
					protocolVersion)));
				return;
			}
			if (state_ != State.initializing)
				return;
			state_ = State.ready;
			startupEnding_.settle();
			readiness_.open();
		})
		.except((Exception e) {
			failStartup(e);
		}).ignoreResult();
	}

	private void onTransportDisconnect(string reason, DisconnectType)
	{
		if ((!dead || retirement_ == Retirement.transport) && !readiness_.isOpen && startupError_ is null)
			startupError_ = new Exception("JSON-RPC connection closed: " ~ reason);
		retire(Retirement.transport, reason);
	}

	private void failStartup(Exception error)
	{
		if (!dead)
			recordStartupReplyFailure(error);
	}

	private void recordStartupReplyFailure(Exception error)
	{
		startupError_ = error;
		retire(Retirement.startupFailure, error.msg);
	}
}

version (unittest) package(cydo.agent) SdkProcess makeTestSdkProcess(
	IConnection connection, bool sendInitializationPing = false, bool exitOnRetire = true)
{
	return new SdkProcess(connection, sendInitializationPing, exitOnRetire);
}

version (unittest) private final class TestSdkExitHandler : SdkSessionHandler
{
	void notifyInputState() {}
	void notifyPublishedStateChanged() {}

	string[] startupErrors;
	string[] order;
	int[] exits;
	void delegate() onEnding;
	void delegate() onReaped;
	EndingCause[] endings;
	bool unexpectedCallback;

	void handleEvent(SdkEvent) { unexpectedCallback = true; }
	@property bool inputClosed() { return false; }
	Nullable!SdkPermissionResult permissionEventDecision() { unexpectedCallback = true; return typeof(return).init; }
	void handleStderr(string line) { unexpectedCallback = true; }
	void handleServerExit(int status, Exception startupError)
	{
		order ~= "server exit";
		if (startupError is null)
			exits ~= status;
		else
			startupErrors ~= startupError.msg;
	}
	void beginEnding(EndingCause cause, string reason)
	{
		endings ~= cause;
		order ~= "ending";
		if (onEnding)
			onEnding();
	}
	void notifyReaped()
	{
		if (onReaped)
			onReaped();
	}
}

unittest
{
	import cydo.agent.process : DiagnosticTestLogger, FixtureProcessCleanup, rpcChildSurvivalProbe;
	import std.algorithm : filter;
	import std.array : array;
	import std.format : format;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.foundation.testing : HangGuard;
	import std.file : exists, write;
	import std.path : buildPath;
	import std.string : startsWith;

	foreach (unsupportedVersion; [false, true])
	{
		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.warning);
		stdThreadLocalLog = log;
		auto scratch = TestDir("sdk");
		auto marker = buildPath(scratch.path, "marker");
		auto release = buildPath(scratch.path, "release");
		auto action = unsupportedVersion ? q"SH
			payload='{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":"2026-07-24T00:00:00Z","protocolVersion":3}}'
			printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
SH" : "exec 1>&-; while IFS= read -r line; do :; done; touch \"$1\"; exit 0\n";
		auto server = new SdkProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c", "trap 'exit 42' TERM\nread -r header\n"
			~ action ~ rpcChildSurvivalProbe, "test", marker, release]), null, null, "test-sdk");
		auto fixture = new FixtureProcessCleanup(server.process, descendants: true);
		auto guard = HangGuard("SDK startup retirement and child exit", &fixture.kill);
		scope (exit) guard.cancel();
		auto route = new TestSdkExitHandler;
		route.onEnding = {
			onNextTick(socketManager, {
				if (!guard.fired())
					write(release, "");
			});
		};
		bool endingAtReap;
		route.onReaped = { endingAtReap = route.endings.length != 0; };
		server.registerSession("starting", route);
		string[] errors;
		bool ready;
		server.onReady({ ready = true; },
			(Exception e) { guard.cancel(); errors ~= e.msg; route.order ~= "readiness failed"; });
		socketManager.loop();

		guard.assertNotFired();
		assert(!ready && !route.unexpectedCallback);
		assert(route.order == ["ending", "readiness failed", "server exit"], format("%s", route.order));
		assert(route.exits.length == 0);
		assert(route.endings == [unsupportedVersion ? EndingCause.startupFailed : EndingCause.lost]);
		assert(endingAtReap == unsupportedVersion);
		assert(errors.length == 1 && route.startupErrors == errors);
		auto warnings = log.messages.filter!(msg => msg.startsWith("Copilot SDK startup failed")).array;
		assert(warnings.length == 1, format("%s", log.messages));
		if (unsupportedVersion)
		{
			assert(errors[0] == "Copilot CLI speaks SDK protocol 3; CyDo requires protocol 4 (Copilot CLI 1.0.123 or newer)");
			assert(warnings[0] == format("Copilot SDK startup failed (pid %s, state initializing): object.Exception: %s",
				server.process.registeredPid, errors[0]), warnings[0]);
		}
		else
			assert(errors[0].startsWith("JSON-RPC connection closed: "));
		assert(exists(marker), "the SDK child did not survive retirement");
	}
}

@("A stateless Copilot SDK host is killed at retirement, whatever the cause")
unittest
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : pidExists = kill, SIGKILL;
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import std.file : exists;
	import std.path : buildPath;
	import std.string : startsWith;
	import cydo.agent.process : FixtureProcessCleanup, rpcChildSurvivalProbe;
	import cydo.foundation.testing : HangGuard;

	foreach (cause; ["pingError", "protocolMismatch", "stdoutLoss", "stdinLoss", "shutdown"])
	{
		auto scratch = TestDir("stateless-sdk");
		auto marker = buildPath(scratch.path, "exited");
		auto release = buildPath(scratch.path, "release");
		auto server = new SdkProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c", q"SH
			set -e
			trap ':' TERM
			IFS= read -r header
			IFS= read -r blank
			length=${header#Content-Length: }
			length=${length%?}
			dd bs=1 count="$length" of=/dev/null 2>/dev/null
			case "$3" in
				pingError)
					payload='{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"ping refused"}}'
					;;
				protocolMismatch)
					payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","protocolVersion":3}}'
					;;
				stdoutLoss)
					exec 1>&-
					;;
				stdinLoss|shutdown)
					if test "$3" = stdinLoss; then exec 0<&-; fi
					payload='{"jsonrpc":"2.0","id":1,"result":{"message":"ready","protocolVersion":4}}'
					;;
				*) exit 42 ;;
			esac
			if test "$3" != stdoutLoss; then
				printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
			fi
SH" ~ rpcChildSurvivalProbe, "test", marker, release, cause]), null, null, "test-sdk",
			host: SdkHost.stateless);
		auto fixture = new FixtureProcessCleanup(server.process, descendants: true);
		auto guard = HangGuard("stateless SDK retirement after " ~ cause, &fixture.kill);
		scope (exit) guard.cancel();

		const pid = server.process.processId.processID;
		bool exited, ready, requestFulfilled;
		string startupError, requestError;
		server.onProcessExit = (int status) {
			assert(status == -SIGKILL, cause);
			assert(pidExists(pid, 0) == -1 && errno == ESRCH, cause);
			exited = true;
			guard.cancel();
		};
		assertThrown!AssertError(server.kill());
		assertThrown!AssertError(server.terminate());
		server.onReady({
			ready = true;
			if (cause == "shutdown")
				server.shutdown();
			else if (cause == "stdinLoss")
			{
				// The ping reply is sent only after the child closes fd 0.
				server.sendRequest("test", "{}").then((JsonRpcResponse) {
					requestFulfilled = true;
				}, (Exception error) { requestError = error.msg; }).ignoreResult();
			}
		}, (Exception error) { startupError = error.msg; });
		socketManager.loop();

		guard.assertNotFired();
		assert(exited && !server.canKill && !exists(marker) && !exists(release), cause);
		assert(ready == (cause == "stdinLoss" || cause == "shutdown"), cause);
		switch (cause)
		{
			case "pingError": assert(startupError == "ping refused", startupError); break;
			case "protocolMismatch":
				assert(startupError == "Copilot CLI speaks SDK protocol 3; CyDo requires protocol 4 (Copilot CLI 1.0.123 or newer)",
					startupError);
				break;
			case "stdoutLoss":
				assert(startupError.startsWith("JSON-RPC connection closed: "), startupError);
				break;
			case "stdinLoss":
				assert(!requestFulfilled && requestError.startsWith("JSON-RPC connection closed: "), requestError);
				goto case "shutdown";
			case "shutdown": assert(startupError is null, startupError); break;
			default: assert(0);
		}
	}
}

@("Copilot SDK classifies a ping error delivered after reap")
unittest
{
	import cydo.foundation.testing : HangGuard;
	import std.file : write;
	import std.format : format;
	import std.path : buildPath;

	auto scratch = TestDir("sdk");
	auto release = buildPath(scratch.path, "release");
	auto server = new SdkProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c", q"SH
		read -r header
		(
			while ! test -f "$1"; do :; done
			payload='{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"ping refused"}}'
			printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
		) &
		exit 1
SH", "test", release]), null, null, "test-sdk");
	auto guard = HangGuard("Copilot ping error after reap", { write(release, ""); });
	scope (exit) guard.cancel();
	auto route = new TestSdkExitHandler;
	route.onReaped = { write(release, ""); };
	server.registerSession("starting", route);
	bool ready;
	string[] errors;
	server.onReady({ ready = true; }, (Exception e) { errors ~= e.msg; route.order ~= "readiness failed"; guard.cancel(); });
	socketManager.loop();

	guard.assertNotFired();
	assert(!ready && !route.unexpectedCallback);
	assert(route.order == ["ending", "readiness failed", "server exit"], format("%s", route.order));
	assert(route.endings == [EndingCause.startupFailed]);
	assert(route.exits.length == 0 && route.startupErrors == ["ping refused"]);
	assert(errors == route.startupErrors);
}

version (linux)
@("SDK Kill releases a frozen worker that has already reaped")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard, TestDir;
	import std.file : mkdir, write;

	auto scratch = TestDir("sdk-kill-held-reap");
	enum scopePath = "/run-test.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/cgroup.freeze", "0");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	auto release = scratch.path ~ "/release";
	auto launch = SpawnInvocation.wrappedForTest(null, ["sh", "-ec",
		`read request; while ! test -f "$1"; do sleep 0.02; done; exit 23`, "test", release]);
	auto worker = new SdkProcess(launch, null, null, "test-sdk");
	auto child = worker.process.value;
	auto cleanup = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("SDK Kill after held reap", {
		cleanup.kill();
		if (worker.frozen)
			worker.setFrozen(false);
	});
	scope (exit) guard.cancel();

	int[] exits;
	auto onExit = child.onExit;
	child.onExit = (status) {
		assert(!worker.frozen);
		exits ~= status;
		onExit(status);
		guard.cancel();
	};
	worker.onHeldReaped = {
		assert(worker.frozen && !worker.canKill && exits.length == 0);
		worker.kill();
	};
	attachMemoryScopeFixture(child, scratch.path, scopePath, {
		worker.setFrozen(true);
		write(release, "");
	});
	socketManager.loop();
	guard.assertNotFired();
	assert(exits == [23]);
}

version (linux)
{
	@("An already-retiring stateless SDK host receives one SIGKILL and delivers its buffered reply")
	unittest { checkStatelessSdkEscalation(StatelessSdkEscalation.bufferedReply); }

	@("A stateless SDK host with a silent ping holds the drain until escalation")
	unittest { checkStatelessSdkEscalation(StatelessSdkEscalation.silentPing); }

	@("A stateless SDK host with a pending RPC holds the drain until escalation")
	unittest { checkStatelessSdkEscalation(StatelessSdkEscalation.pendingRpc); }

	@("Forced shutdown drains a stateless SDK after a failed retirement scope kill")
	unittest { checkStatelessSdkEscalation(StatelessSdkEscalation.scopeFailure); }

	version (unittest)
	private enum StatelessSdkEscalation { bufferedReply, silentPing, pendingRpc, scopeFailure }

	version (unittest)
	private void checkStatelessSdkEscalation(StatelessSdkEscalation scenario)
	{
		import ae.sys.timing : TimerTask, setInterval;
		import core.stdc.errno : errno, ESRCH;
		import core.sys.posix.signal : pidExists = kill, SIGKILL;
		import core.thread : Thread;
		import core.time : MonoTime, msecs, seconds;
		import cydo.agent.process : attachMemoryScopeFixture, DiagnosticTestLogger, FixtureProcessCleanup,
			closeAgentProcesses, killAllAgentProcesses, liveAgentProcesses, withAgentProcessRegistryForTest;
		import cydo.foundation.testing : HangGuard;
		import std.algorithm : count;
		import std.exception : assertThrown, ErrnoException;
		import std.file : exists, mkdir, write;
		import std.format : format;
		import std.logger.core : LogLevel, stdThreadLocalLog;
		import std.path : buildPath;
		import std.string : startsWith;

		withAgentProcessRegistryForTest({
			const bufferedReply = scenario == StatelessSdkEscalation.bufferedReply;
			const silentPing = scenario == StatelessSdkEscalation.silentPing;
			const scopeFailure = scenario == StatelessSdkEscalation.scopeFailure;
			auto previousLog = stdThreadLocalLog;
			scope (exit) stdThreadLocalLog = previousLog;
			auto log = new DiagnosticTestLogger(LogLevel.info);
			stdThreadLocalLog = log;
			auto scratch = TestDir("stateless-sdk-escalation");
			auto requested = buildPath(scratch.path, "requested");
			auto release = buildPath(scratch.path, "release");
			auto written = buildPath(scratch.path, "written");
			auto server = new SdkProcess(SpawnInvocation.wrappedForTest(null, ["sh", "-c", q"SH
				set -e
				receive() {
					IFS= read -r header
					IFS= read -r blank
					length=${header#Content-Length: }
					length=${length%?}
					dd bs=1 count="$length" of=/dev/null 2>/dev/null
				}
				send() {
					printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"
				}
				receive
				if test "$4" != silent; then
					send '{"jsonrpc":"2.0","id":1,"result":{"message":"ready","protocolVersion":4}}'
					receive
				fi
				touch "$1"
				if test "$4" = buffered; then
					while ! test -f "$2"; do sleep 0.01; done
					send '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"buffered"}}'
					touch "$3"
				fi
				exec sleep 30
SH", "test", requested, release, written, silentPing ? "silent" : bufferedReply ? "buffered" : "pending"]),
				null, null, "test-stateless-sdk", host: SdkHost.stateless);
			auto fixture = new FixtureProcessCleanup(server.process, descendants: true);
			auto guard = HangGuard("stateless SDK escalation and drain", &fixture.kill);
			scope (exit) guard.cancel();

			const pid = server.process.processId.processID;
			auto signalMessage = format("signal SIGKILL to test-stateless-sdk pid %s", pid);
			bool ready, reaped, exited, drained;
			string startupError, requestError, replySession;
			auto route = new TestSdkExitHandler;
			route.onReaped = {
				reaped = true;
				auto live = liveAgentProcesses();
				assert(!server.canKill && live.length == 1 && live[0].reaped);
				const signals = count(log.messages, signalMessage);
				killAllAgentProcesses();
				assert(count(log.messages, signalMessage) == signals);
			};
			server.registerSession("test", route);
			server.onProcessExit = (int status) {
				assert(status == -SIGKILL);
				assert(pidExists(pid, 0) == -1 && errno == ESRCH);
				assert(!server.canKill && liveAgentProcesses().length == 0);
				exited = true;
			};
			server.onReady({
				ready = true;
				server.sendRequest("test", "{}").then((JsonRpcResponse reply) {
					struct Reply { string sessionId; }
					replySession = reply.result.deserializeTo!Reply().sessionId;
				}, (Exception error) { requestError = error.msg; }).ignoreResult();
			}, (Exception error) { startupError = error.msg; });

			TimerTask gate;
			gate = setInterval({
				if (!exists(requested))
					return;
				gate.cancel();
				closeAgentProcesses().then({
					assert(pidExists(pid, 0) == -1 && errno == ESRCH);
					assert(liveAgentProcesses().length == 0);
					drained = true;
					guard.cancel();
				}).ignoreResult();
				onNextTick(socketManager, {
					assert(!drained && !exited && pidExists(pid, 0) == 0);
					assert(count(log.messages, signalMessage) == 0);
					assert(ready != silentPing && replySession is null && requestError is null && startupError is null);
					if (bufferedReply)
					{
						// Keep the event loop here until the child has written the whole reply.
						write(release, "");
						const deadline = MonoTime.currTime + 3.seconds;
						while (!exists(written) && MonoTime.currTime < deadline)
							Thread.sleep(2.msecs);
						assert(exists(written));
						server.shutdown();
						assert(count(log.messages, signalMessage) == 1);
					}
					if (scopeFailure)
					{
						enum scopePath = "/run-test.scope";
						auto dir = scratch.path ~ scopePath;
						mkdir(dir);
						mkdir(dir ~ "/cgroup.kill");
						write(dir ~ "/cgroup.freeze", "0");
						write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
						write(dir ~ "/cgroup.procs", "");
						attachMemoryScopeFixture(server.process, scratch.path, scopePath);
						assertThrown!ErrnoException(server.shutdown());
						assert(server.state == SdkProcess.State.retiring && pidExists(pid, 0) == 0);
					}
					killAllAgentProcesses();
					assert(count(log.messages, signalMessage) == 1, format("%s", log.messages));
					assert(server.state == SdkProcess.State.retiring);
				});
			}, 10.msecs);
			gate.daemon = true;
			socketManager.loop();
			if (gate.isWaiting)
				gate.cancel();
			guard.assertNotFired();

			assert(reaped && exited && drained && server.state == SdkProcess.State.dead);
			assert(count(log.messages, signalMessage) == 1);
			if (bufferedReply)
				assert(replySession == "buffered" && requestError is null);
			else if (silentPing)
				assert(!ready && startupError.length != 0);
			else
				assert(replySession is null && requestError.startsWith("JSON-RPC connection closed: "), requestError);
		});
	}
}
