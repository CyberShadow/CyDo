module cydo.agent.sdk;

import cydo.runtime.launch.types : MemoryKill;

version (unittest) import cydo.foundation.testing : TestDir;

import std.exception : enforce;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType, socketManager;
version (unittest) import ae.net.asockets : IConnection, onNextTick;
import ae.net.jsonrpc.binding : JsonRpcDispatcher, jsonRpcDispatcher,
	RPCFlatten, RPCName, RPCNamedParams;
import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import ae.utils.serialization.store : SerializedObject;

private alias SO = SerializedObject!(immutable char);
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.session : EndingCause, StartupEndingHold;
import cydo.agent.process : AgentProcess, AgentRpcCodec, ExecFailure, FramingMode, ProcessEnding, ReadinessQueue,
	SandboxInitLaunch, scheduleOwnerExit;

// ---------------------------------------------------------------------------
// Param/result structs for SDK server-initiated methods.
// ---------------------------------------------------------------------------

// ---- Permission ----

@RPCFlatten @JSONPartial
struct SdkPermissionRequest
{
	string sessionId;
	string kind;       // "shell", "write", "read", "mcp", "custom-tool", "url"
	string toolCallId;
	@JSONOptional string fullCommandText;
}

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

// ---- Tool call ----

@RPCFlatten @JSONPartial
struct SdkToolCallRequest
{
	string sessionId;
	string toolCallId;
	string toolName;
	SO arguments;
	@JSONOptional string traceparent;
}

struct SdkToolResult
{
	string textResultForLlm;
	string resultType;  // "success" or "failure"
	@JSONOptional string error;
}

struct SdkToolCallResult
{
	SdkToolResult result;
}

// ---- Session event ----

@JSONPartial
struct SdkEvent
{
	string id;
	string timestamp;
	@JSONOptional string parentId;
	string type;
	SO data;
}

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
	long timestamp;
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
	Promise!SdkPermissionResult handlePermissionRequest(SdkPermissionRequest params);
	Nullable!SdkPermissionResult permissionEventDecision();
	Promise!SdkToolCallResult handleToolCall(SdkToolCallRequest params);
	void handleStderr(string line);
	void handleServerExit(int status, Exception startupError);
	void beginEnding(EndingCause cause, string reason);
	void notifyReaped();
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

	// Server → Client synchronous RPC requests
	@RPCName("permission.request")
	Promise!SdkPermissionResult permissionRequest(SdkPermissionRequest params);

	@RPCName("tool.call")
	Promise!SdkToolCallResult toolCall(SdkToolCallRequest params);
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
				server.respondToPermissionEvent(params.sessionId, params.event.data, decision.get);
		}
		else if (session !is null)
			(*session).handleEvent(params.event);
		return resolve();
	}

	Promise!SdkPermissionResult permissionRequest(SdkPermissionRequest params)
	{
		auto session = params.sessionId in server.sessions;
		if (server.inputClosed || session is null || (*session).inputClosed)
			return resolve(SdkPermissionResult.denied);
		return (*session).handlePermissionRequest(params);
	}

	Promise!SdkToolCallResult toolCall(SdkToolCallRequest params)
	{
		if (auto session = params.sessionId in server.sessions)
		{
			if (server.inputClosed || (*session).inputClosed)
				return reject!SdkToolCallResult(new Exception("agent input is closed"));
			return (*session).handleToolCall(params);
		}
		return resolve(SdkToolCallResult(SdkToolResult(
			"Unknown session: " ~ params.sessionId, "failure")));
	}
}

// ---------------------------------------------------------------------------
// SdkProcess — manages a JSON-RPC 2.0 SDK subprocess.
// One instance per CopilotAgent (shared across sessions).
// One instance per CopilotAgent (shared across sessions).
// ---------------------------------------------------------------------------

/// Startup opens readiness. Retirement stops new RPCs before reporting the exit
/// cause. Only confirmed exit, deferred behind codec continuations, closes
/// readiness and notifies the registered sessions.
class SdkProcess
{
	private AgentProcess process;
	private AgentRpcCodec codec;
	private JsonRpcDispatcher!ISdkServer serverDispatcher;

	enum State { starting, initializing, ready, retiring, dead }
	private State state_ = State.starting;

	// Session routing: sessionId → handler
	private SdkSessionHandler[string] sessions;

	private enum Retirement { transport, startupFailure, shutdown }
	private Retirement retirement_;
	private bool exitQueued_;
	private ReadinessQueue readiness_;
	private Exception startupError_;
	private State stateBeforeRetirement_;

	version (unittest) private bool exitOnRetireForTest;

	this(SandboxInitLaunch launch, string[string] env, string workDir, string logName,
		void delegate() cleanup = null)
	{
		process = new AgentProcess(launch, env, workDir, false, FramingMode.contentLength, logName: logName);

		codec = process.attachJsonRpcCodec(&onTransportDisconnect);
		auto router = new SdkServerRouter(this);
		serverDispatcher = jsonRpcDispatcher!ISdkServer(router);
		codec.handleRequest = &serverDispatcher.dispatch;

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
	@property bool dead() { return state_ >= State.retiring; }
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
		if (process !is null)
			process.retire();
		else if (started)
		{
			version (unittest)
				if (exitOnRetireForTest)
					confirmedExit(1);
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
	private void respondToPermissionEvent(string sessionId, SO data, SdkPermissionResult result)
	{
		if (inputClosed)
			return;
		@JSONPartial static struct Request
		{
			string requestId;
			bool resolvedByHook;
		}
		Request req;
		try req = jsonParse!Request(data.toJson());
		catch (Exception) return;
		if (req.requestId.length == 0 || req.resolvedByHook)
			return;

		sendRequest("session.permissions.handlePendingPermissionRequest",
			toJson(HandlePermissionRequestParams(sessionId, req.requestId, result)))
			.then((JsonRpcResponse) {}, (Exception e) {
				import std.logger : warningf;
				warningf("Copilot permission response failed: %s", e.msg);
			}).ignoreResult();
	}

	/// Send a JSON-RPC request, returning a promise for the response.
	Promise!JsonRpcResponse sendRequest(string method, string params)
	{
		if (dead)
			return reject!JsonRpcResponse(new Exception("Copilot SDK is not running"));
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
		if (inputClosed)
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
		sendRequest("ping", `{"message":"health check"}`)
		.then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				recordStartupReplyFailure(new Exception(resp.error.get.message));
				return;
			}
			int protocolVersion = 0;
			try
			{
				auto pr = resp.result.deserializeTo!PingResult();
				protocolVersion = pr.protocolVersion;
			}
			catch (Exception) {}

			if (protocolVersion < 2)
			{
				recordStartupReplyFailure(new Exception("Copilot SDK protocol version is unsupported"));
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
	string[] startupErrors;
	string[] order;
	int[] exits;
	void delegate() onEnding;
	void delegate() onReaped;
	EndingCause[] endings;
	bool unexpectedCallback;

	void handleEvent(SdkEvent) { unexpectedCallback = true; }
	@property bool inputClosed() { return false; }
	Promise!SdkPermissionResult handlePermissionRequest(SdkPermissionRequest) { unexpectedCallback = true; return resolve(SdkPermissionResult.denied); }
	Nullable!SdkPermissionResult permissionEventDecision() { unexpectedCallback = true; return typeof(return).init; }
	Promise!SdkToolCallResult handleToolCall(SdkToolCallRequest) { unexpectedCallback = true; return resolve(SdkToolCallResult.init); }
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
			payload='{"jsonrpc":"2.0","id":1,"result":{"message":"health check","timestamp":0,"protocolVersion":1}}'
			printf 'Content-Length: %d\r\n\r\n%s' "${#payload}" "$payload"
SH" : "exec 1>&-; while IFS= read -r line; do :; done; touch \"$1\"; exit 0\n";
		auto server = new SdkProcess(SandboxInitLaunch(null, ["sh", "-c", "trap 'exit 42' TERM\nread -r header\n"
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
			assert(errors[0] == "Copilot SDK protocol version is unsupported");
			assert(warnings[0] == format("Copilot SDK startup failed (pid %s, state initializing): object.Exception: %s",
				server.process.registeredPid, errors[0]), warnings[0]);
		}
		else
			assert(errors[0].startsWith("JSON-RPC connection closed: "));
		assert(exists(marker), "the SDK child did not survive retirement");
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
	auto server = new SdkProcess(SandboxInitLaunch(null, ["sh", "-c", q"SH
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
	auto launch = SandboxInitLaunch(null, ["sh", "-ec",
		`read request; while ! test -f "$1"; do sleep 0.02; done; exit 23`, "test", release]);
	auto worker = new SdkProcess(launch, null, null, "test-sdk");
	auto child = worker.process;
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
