module cydo.agent.acp;

import std.exception : enforce;
import std.logger : warningf;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType, IConnection;
import ae.net.jsonrpc.binding : JsonRpcDispatcher, jsonRpcDispatcher,
	RPCFlatten, RPCName, RPCNamedParams;
import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.serialization.store : SerializedObject;

import cydo.agent.process : AgentProcess, AgentRpcCodec, ExecFailure, FramingMode,
	ProcessEnding, ReadinessQueue, SandboxInitLaunch, scheduleOwnerExit;
import cydo.agent.session : EndingCause;

private alias SO = SerializedObject!(immutable char);

// ---------------------------------------------------------------------------
// ACP JSON-RPC parameter and result structs.
// ---------------------------------------------------------------------------

// ---- Initialize ----

struct AcpClientInfo
{
	string name;
	@JSONName("version") string version_;
}

struct AcpInitializeParams
{
	long protocolVersion = 1;
	JSONFragment clientCapabilities;
	AcpClientInfo clientInfo;
}

@JSONPartial
struct AcpAgentInfo
{
	@JSONOptional string name;
	@JSONOptional @JSONName("version") string version_;
}

@JSONPartial
struct AcpAuthMethod
{
	@JSONOptional string id;
	@JSONOptional string name;
	@JSONOptional string description;
}

@JSONPartial
struct AcpPromptCapabilities
{
	@JSONOptional bool image;
	@JSONOptional bool audio;
	@JSONOptional bool embeddedContext;
}

@JSONPartial
struct AcpSessionCapabilities
{
	@JSONOptional JSONFragment resume;
	@JSONOptional JSONFragment close;
	@JSONOptional JSONFragment load;
	@JSONOptional JSONFragment list;
	@JSONOptional JSONFragment fork;
	@JSONOptional JSONFragment additionalDirectories;
}

@JSONPartial
struct AcpAgentCapabilities
{
	@JSONOptional bool loadSession;
	@JSONOptional AcpPromptCapabilities promptCapabilities;
	@JSONOptional AcpSessionCapabilities sessionCapabilities;
	@JSONOptional JSONFragment _meta;
}

@JSONPartial
struct AcpInitializeResult
{
	@JSONOptional long protocolVersion;
	@JSONOptional AcpAgentCapabilities agentCapabilities;
	@JSONOptional AcpAgentInfo agentInfo;
	@JSONOptional AcpAuthMethod[] authMethods;
}

// ---- Authenticate ----

struct AcpAuthenticateParams
{
	string methodId;
}

@JSONPartial
struct AcpAuthenticateResult
{
	@JSONOptional JSONFragment _meta;
}

// ---- Models, modes, and config options ----

@JSONPartial
struct AcpModelInfo
{
	@JSONOptional string modelId;
	@JSONOptional string name;
	@JSONOptional string description;
}

@JSONPartial
struct AcpModelsState
{
	@JSONOptional AcpModelInfo[] availableModels;
	@JSONOptional string currentModelId;
}

@JSONPartial
struct AcpModeInfo
{
	@JSONOptional string id;
	@JSONOptional string name;
	@JSONOptional string description;
}

@JSONPartial
struct AcpModesState
{
	@JSONOptional string currentModeId;
	@JSONOptional AcpModeInfo[] availableModes;
}

@JSONPartial
struct AcpConfigOptionValue
{
	@JSONOptional string value;
	@JSONOptional string name;
	@JSONOptional string description;
}

@JSONPartial
struct AcpConfigOption
{
	@JSONOptional string id;
	@JSONOptional string name;
	@JSONOptional string category;
	@JSONOptional string type;
	@JSONOptional string currentValue;
	@JSONOptional AcpConfigOptionValue[] options;
}

// ---- Session lifecycle ----

struct AcpMcpEnvVar
{
	string name;
	string value;
}

struct AcpMcpServerStdio
{
	string name;
	string command;
	string[] args;
	AcpMcpEnvVar[] env;
}

struct AcpSessionNewParams
{
	string cwd;
	AcpMcpServerStdio[] mcpServers;
	@JSONOptional JSONFragment _meta;
}

struct AcpSessionLoadParams
{
	string sessionId;
	string cwd;
	AcpMcpServerStdio[] mcpServers;
	@JSONOptional JSONFragment _meta;
}

struct AcpSessionForkParams
{
	string sessionId;
	string cwd;
	AcpMcpServerStdio[] mcpServers;
	@JSONOptional JSONFragment _meta;
}

struct AcpSessionCloseParams
{
	string sessionId;
}

struct AcpSessionCancelParams
{
	string sessionId;
}

struct AcpSetConfigOptionParams
{
	string sessionId;
	string configId;
	string value;
}

@JSONPartial
struct AcpSetConfigOptionResult
{
	@JSONOptional AcpConfigOption[] configOptions;
}

struct AcpSetModelParams
{
	string sessionId;
	string modelId;
}

struct AcpSetModeParams
{
	string sessionId;
	string modeId;
}

@JSONPartial
struct AcpSessionResult
{
	@JSONOptional string sessionId;
	@JSONOptional AcpModelsState models;
	@JSONOptional AcpModesState modes;
	@JSONOptional AcpConfigOption[] configOptions;
	@JSONOptional JSONFragment _meta;
}

// ---- Session list ----

struct AcpSessionListParams
{
	@JSONOptional string cwd;
	@JSONOptional string cursor;
}

@JSONPartial
struct AcpSessionSummary
{
	@JSONOptional string sessionId;
	@JSONOptional string cwd;
	@JSONOptional string title;
	@JSONOptional string updatedAt;
	@JSONOptional JSONFragment _meta;
}

@JSONPartial
struct AcpSessionListResult
{
	@JSONOptional AcpSessionSummary[] sessions;
	@JSONOptional string nextCursor;
}

// ---- Prompt & usage ----

struct AcpPromptContentBlock
{
	string type;
	@JSONOptional string text;
	@JSONOptional string data;
	@JSONOptional string mimeType;
}

struct AcpSessionPromptParams
{
	string sessionId;
	AcpPromptContentBlock[] prompt;
}

@JSONPartial
struct AcpUsage
{
	@JSONOptional int inputTokens;
	@JSONOptional int outputTokens;
	@JSONOptional int cachedReadTokens;
	@JSONOptional int cachedWriteTokens;
	@JSONOptional int thoughtTokens;
	@JSONOptional int totalTokens;
}

@JSONPartial
struct AcpPromptResult
{
	@JSONOptional string stopReason;
	@JSONOptional AcpUsage usage;
}

// ---- Session updates (server -> client notifications) ----

@JSONPartial
struct AcpContentItem
{
	@JSONOptional string type;
	@JSONOptional string text;
	@JSONOptional string data;
	@JSONOptional string mimeType;
}

@JSONPartial
struct AcpToolCallContentEntry
{
	@JSONOptional string type;
	@JSONOptional AcpContentItem content;
	@JSONOptional string path, oldText;
	@JSONOptional Nullable!string newText;
}

@JSONPartial
struct AcpToolLocation
{
	@JSONOptional string path;
	@JSONOptional int line;
}

@JSONPartial
struct AcpAvailableCommand
{
	@JSONOptional string name;
	@JSONOptional string description;
}

@JSONPartial
struct AcpSessionUpdate
{
	@JSONOptional string sessionUpdate;

	/// Polymorphic payload: object (`AcpContentItem`) on `*_message_chunk` /
	/// `agent_thought_chunk`, array (`AcpToolCallContentEntry[]`) on `tool_call_update`.
	@JSONOptional JSONFragment content;

	// tool_call / tool_call_update
	@JSONOptional string toolCallId;
	@JSONOptional string name;
	@JSONOptional JSONFragment args;
	@JSONOptional string status;
	@JSONOptional string kind;
	@JSONOptional string title;
	@JSONOptional AcpToolLocation[] locations;
	@JSONOptional JSONFragment rawInput;
	@JSONOptional JSONFragment rawOutput;

	// usage_update
	@JSONOptional int used;
	@JSONOptional int size;

	// config_option_update
	@JSONOptional AcpConfigOption[] configOptions;

	// current_mode_update
	@JSONOptional string currentModeId;

	// available_commands_update
	@JSONOptional AcpAvailableCommand[] availableCommands;

	AcpContentItem contentItem() const
	{
		if (content.json is null || content.json.length == 0)
			return AcpContentItem.init;
		return jsonParse!AcpContentItem(content.json);
	}

	AcpToolCallContentEntry[] toolCallContent() const
	{
		if (content.json is null || content.json.length == 0)
			return null;
		return jsonParse!(AcpToolCallContentEntry[])(content.json);
	}
}

@RPCFlatten @JSONPartial
struct AcpSessionUpdateParams
{
	string sessionId;
	JSONFragment update;
}

// ---- Permission (server -> client request) ----

@JSONPartial
struct AcpPermissionRequest
{
	@JSONPartial static struct ToolCall
	{
		@JSONOptional string toolCallId;
		@JSONOptional string name;
		@JSONOptional string title;
		@JSONOptional string kind;
		@JSONOptional JSONFragment rawInput;
	}

	@JSONPartial static struct Option
	{
		@JSONOptional string optionId;
		@JSONOptional string kind;
		@JSONOptional string name;
	}

	@JSONOptional string sessionId;
	@JSONOptional string toolUseId;
	@JSONOptional string toolName;
	@JSONOptional ToolCall toolCall;
	@JSONOptional JSONFragment input;
	@JSONOptional Option[] options;
}

struct AcpPermissionOutcome
{
	string outcome;
	@JSONOptional string optionId;
}

struct AcpPermissionResult
{
	AcpPermissionOutcome outcome;

	enum cancelled = AcpPermissionResult(AcpPermissionOutcome("cancelled"));
}

// ---- Filesystem & terminal (server -> client requests) ----

@RPCFlatten @JSONPartial
struct AcpFsReadTextFileParams
{
	string sessionId;
	string path;
	@JSONOptional long line;
	@JSONOptional long limit;
}

struct AcpFsReadTextFileResult { string content; }

@RPCFlatten @JSONPartial
struct AcpFsWriteTextFileParams
{
	string sessionId;
	string path;
	string content;
}

struct AcpEmptyResult {}

@RPCFlatten @JSONPartial
struct AcpTerminalCreateParams
{
	string sessionId;
	string command;
	@JSONOptional string[] args;
	@JSONOptional string cwd;
	@JSONPartial static struct EnvVar { string name; string value; }
	@JSONOptional EnvVar[] env;
	@JSONOptional long outputByteLimit;
}

struct AcpTerminalCreateResult { string terminalId; }

@RPCFlatten @JSONPartial
struct AcpTerminalIdParams
{
	string sessionId;
	string terminalId;
}

struct AcpTerminalOutputResult
{
	string output;
	bool truncated;
	@JSONOptional JSONFragment exitStatus;
}

struct AcpTerminalExitResult
{
	@JSONOptional int exitCode;
	@JSONOptional string signal;
}

// ---------------------------------------------------------------------------
// AcpSessionHandler — per-session event sink wired up by an ACP driver.
// ---------------------------------------------------------------------------

package(cydo.agent) interface AcpSessionHandler
{
	@property bool inputClosed();
	void handleSessionUpdate(JSONFragment rawUpdate);
	Promise!AcpPermissionResult handlePermissionRequest(AcpPermissionRequest params, string rawRequest);
	Promise!AcpFsReadTextFileResult handleFsReadTextFile(AcpFsReadTextFileParams params);
	Promise!AcpEmptyResult handleFsWriteTextFile(AcpFsWriteTextFileParams params);
	Promise!AcpTerminalCreateResult handleTerminalCreate(AcpTerminalCreateParams params);
	Promise!AcpTerminalOutputResult handleTerminalOutput(AcpTerminalIdParams params);
	Promise!AcpTerminalExitResult handleTerminalWaitForExit(AcpTerminalIdParams params);
	Promise!AcpEmptyResult handleTerminalKill(AcpTerminalIdParams params);
	Promise!AcpEmptyResult handleTerminalRelease(AcpTerminalIdParams params);
	void handleStderr(string line);
	void handleServerExit(int status, Exception startupError);
	void beginEnding(EndingCause cause, string reason);
	void notifyReaped();
}

// ---------------------------------------------------------------------------
// IAcpServer — server-initiated JSON-RPC methods dispatched to sessions.
// ---------------------------------------------------------------------------

@RPCNamedParams
private interface IAcpServer
{
	@RPCName("session/update")
	Promise!void sessionUpdate(AcpSessionUpdateParams params);

	@RPCName("session/request_permission")
	Promise!AcpPermissionResult requestPermission(JsonRpcRequest request);

	@RPCName("fs/read_text_file")
	Promise!AcpFsReadTextFileResult fsReadTextFile(AcpFsReadTextFileParams params);

	@RPCName("fs/write_text_file")
	Promise!AcpEmptyResult fsWriteTextFile(AcpFsWriteTextFileParams params);

	@RPCName("terminal/create")
	Promise!AcpTerminalCreateResult terminalCreate(AcpTerminalCreateParams params);

	@RPCName("terminal/output")
	Promise!AcpTerminalOutputResult terminalOutput(AcpTerminalIdParams params);

	@RPCName("terminal/wait_for_exit")
	Promise!AcpTerminalExitResult terminalWaitForExit(AcpTerminalIdParams params);

	@RPCName("terminal/kill")
	Promise!AcpEmptyResult terminalKill(AcpTerminalIdParams params);

	@RPCName("terminal/release")
	Promise!AcpEmptyResult terminalRelease(AcpTerminalIdParams params);
}

private final class AcpServerRouter : IAcpServer
{
	private AcpProcess server;

	this(AcpProcess s) { server = s; }

	private AcpSessionHandler* lookupActive(string sessionId)
	{
		if (server.inputClosed)
			return null;
		auto session = sessionId in server.sessions;
		if (session is null || (*session).inputClosed)
			return null;
		return session;
	}

	Promise!void sessionUpdate(AcpSessionUpdateParams params)
	{
		if (auto session = params.sessionId in server.sessions)
			(*session).handleSessionUpdate(params.update);
		return resolve();
	}

	Promise!AcpPermissionResult requestPermission(JsonRpcRequest request)
	{
		auto params = request.params.deserializeTo!AcpPermissionRequest();
		if (auto session = lookupActive(params.sessionId))
			return (*session).handlePermissionRequest(params, toJson(request));
		return resolve(AcpPermissionResult.cancelled);
	}

	Promise!AcpFsReadTextFileResult fsReadTextFile(AcpFsReadTextFileParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleFsReadTextFile(params);
		return reject!AcpFsReadTextFileResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpEmptyResult fsWriteTextFile(AcpFsWriteTextFileParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleFsWriteTextFile(params);
		return reject!AcpEmptyResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpTerminalCreateResult terminalCreate(AcpTerminalCreateParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleTerminalCreate(params);
		return reject!AcpTerminalCreateResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpTerminalOutputResult terminalOutput(AcpTerminalIdParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleTerminalOutput(params);
		return reject!AcpTerminalOutputResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpTerminalExitResult terminalWaitForExit(AcpTerminalIdParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleTerminalWaitForExit(params);
		return reject!AcpTerminalExitResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpEmptyResult terminalKill(AcpTerminalIdParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleTerminalKill(params);
		return reject!AcpEmptyResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}

	Promise!AcpEmptyResult terminalRelease(AcpTerminalIdParams params)
	{
		if (auto session = lookupActive(params.sessionId))
			return (*session).handleTerminalRelease(params);
		return reject!AcpEmptyResult(new Exception("Unknown or closed ACP session: " ~ params.sessionId));
	}
}

// ---------------------------------------------------------------------------
// AcpProcess — manages an NDJSON JSON-RPC 2.0 ACP subprocess.
// Follows the same lifecycle/retirement contract as SdkProcess.
// ---------------------------------------------------------------------------

package(cydo.agent) final class AcpAuthenticateFailed : Exception
{
	this(Exception cause)
	{
		super(cause.msg, cause);
	}
}

struct AcpStartOptions
{
	AcpInitializeParams initializeParams;
	/// Optional ACP auth method ID (e.g., "oauth-personal"). Empty skips `authenticate`.
	string authMethodId;
	/// Human-readable server label for diagnostics (e.g., "Antigravity ACP").
	string serverLabel = "ACP server";
}

class AcpProcess
{
	private AgentProcess process;
	private AgentRpcCodec codec;
	private JsonRpcDispatcher!IAcpServer serverDispatcher;

	enum State { starting, initializing, authenticating, ready, retiring, dead }
	private State state_ = State.starting;

	private AcpSessionHandler[string] sessions;
	private AcpStartOptions options_;
	private AcpInitializeResult initializeResult_;
	private JSONFragment initializeSource_;
	private AcpAuthenticateResult authenticateResult_;

	private enum Retirement { transport, startupFailure, shutdown }
	private Retirement retirement_;
	private bool exitQueued_;
	private ReadinessQueue readiness_;
	private ReadinessQueue exitReady_;
	private Exception startupError_;
	private State stateBeforeRetirement_;

	version (unittest) private bool exitOnRetireForTest;

	this(SandboxInitLaunch launch, string[string] env, string workDir, string logName,
		AcpStartOptions options = AcpStartOptions.init,
		void delegate() cleanup = null)
	{
		options_ = normalizeOptions(options);
		process = new AgentProcess(launch, env, workDir, false, FramingMode.ndjson, logName: logName);

		codec = process.attachJsonRpcCodec(&onTransportDisconnect);
		auto router = new AcpServerRouter(this);
		serverDispatcher = jsonRpcDispatcher!IAcpServer(router);
		codec.handleRequest = &dispatchServerRequest;

		process.onStderrLine = &handleStderrLine;
		process.onExit = (int status) { finishProcessExit(status, cleanup); };
		process.onReaped = {
			foreach (session; sessions.values)
				session.notifyReaped();
		};
		process.onEnding = (ProcessEnding cause, string reason) {
			final switch (cause)
			{
			case ProcessEnding.transportLost:
				beginRetiring(Retirement.transport, EndingCause.lost,
					"lost contact with " ~ options_.serverLabel ~ ": " ~ reason);
				break;
			case ProcessEnding.reaped:
				beginRetiring(Retirement.transport, EndingCause.exited,
					options_.serverLabel ~ " exited");
				break;
			}
		};

		sendInitialize();
	}

	version (unittest) private this(IConnection connection, AcpStartOptions options,
		bool runHandshake, bool exitOnRetire)
	{
		options_ = normalizeOptions(options);
		exitOnRetireForTest = exitOnRetire;
		codec = new AgentRpcCodec(connection, &onTransportDisconnect, () => dead);
		auto router = new AcpServerRouter(this);
		serverDispatcher = jsonRpcDispatcher!IAcpServer(router);
		codec.handleRequest = &dispatchServerRequest;
		if (runHandshake)
			sendInitialize();
		else
		{
			state_ = State.ready;
			readiness_.open();
		}
	}

	@property Nullable!ExecFailure execFailure()
	{
		version (unittest)
			if (process is null)
				return Nullable!ExecFailure.init;
		return process.execFailure;
	}

	@property State state() const { return state_; }
	@property bool dead() const { return state_ >= State.retiring; }
	@property bool inputClosed() { return dead || (process !is null && process.inputClosed); }
	@property ref const(AcpInitializeResult) initializeResult() const { return initializeResult_; }
	@property JSONFragment initializeSource() const { return initializeSource_; }
	@property ref const(AcpAuthenticateResult) authenticateResult() const { return authenticateResult_; }

	private Promise!JsonRpcResponse dispatchServerRequest(JsonRpcRequest request)
	{
		if (request.method == "session/request_permission")
		{
			static struct PermissionArgs { JsonRpcRequest request; }
			request.params = SO.from(PermissionArgs(request));
		}
		return serverDispatcher.dispatch(request);
	}

	void registerSession(string sessionId, AcpSessionHandler handler)
	{
		enforce(state_ != State.dead, "Cannot register a session on an exited " ~ options_.serverLabel);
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
		if (!canKill)
			return false;
		if (process !is null)
		{
			auto effective = process.kill();
			assert(effective);
		}
		beginRetiring(Retirement.shutdown, EndingCause.requested, "killing " ~ options_.serverLabel);
		return true;
	}

	void onReady(void delegate() ready, void delegate(Exception) failed)
	{
		readiness_.wait(ready, failed);
	}

	Promise!void ready()
	{
		auto p = new Promise!void;
		readiness_.wait({ p.fulfill(); }, (Exception e) { p.reject(e); });
		return p;
	}

	package(cydo.agent) Promise!void whenExited()
	{
		auto exited = new Promise!void;
		exitReady_.wait(() => exited.fulfill(), (Exception e) => exited.reject(e));
		return exited;
	}

	Promise!JsonRpcResponse sendRequest(string method, string params)
	{
		if (dead)
			return reject!JsonRpcResponse(new Exception(options_.serverLabel ~ " is not running"));
		JsonRpcRequest req;
		req.method = method;
		req.params = jsonParse!SO(params);
		return codec.sendRequest(req);
	}

	/// Send a JSON-RPC request and unwrap its result, rejecting with
	/// `JsonRpcException` when the peer replies with an error object.
	Promise!SO call(string method, string params)
	{
		return sendRequest(method, params).then((JsonRpcResponse resp) {
			if (resp.isError)
				throw new JsonRpcException(resp.error.get);
			return resp.result;
		});
	}

	void sendNotification(string method, string params)
	{
		if (inputClosed)
			return;
		JsonRpcRequest req;
		req.method = method;
		req.params = jsonParse!SO(params);
		codec.sendNotification(req);
	}

	private void finishProcessExit(int status, void delegate() cleanup)
	{
		Exception cleanupError;
		scope (exit) confirmedExit(status, cleanupError);
		try
		{
			if (cleanup !is null)
				cleanup();
		}
		catch (Exception e)
			cleanupError = new Exception(options_.serverLabel ~ " cleanup failed: " ~ e.msg, e);
	}

	package(cydo.agent) void confirmedExit(int status, Exception cleanupError = null)
	{
		beginRetiring(Retirement.transport, EndingCause.exited, options_.serverLabel ~ " exited");
		if (exitQueued_)
			return;
		exitQueued_ = true;
		scheduleOwnerExit({ fanout(status, cleanupError); });
	}

	private bool beginRetiring(Retirement cause, EndingCause routeCause, string reason)
	{
		if (dead)
			return false;
		stateBeforeRetirement_ = state_;
		state_ = State.retiring;
		retirement_ = cause;
		foreach (session; sessions.values)
			session.beginEnding(routeCause, reason);
		return true;
	}

	private void retire(Retirement cause, string detail = null)
	{
		string reason;
		final switch (cause)
		{
		case Retirement.transport: reason = "lost contact with " ~ options_.serverLabel; break;
		case Retirement.startupFailure: reason = options_.serverLabel ~ " startup failed"; break;
		case Retirement.shutdown: reason = "shutting down"; break;
		}
		if (detail.length)
			reason ~= ": " ~ detail;
		auto routeCause = cause == Retirement.startupFailure ? EndingCause.startupFailed : EndingCause.lost;
		auto started = beginRetiring(cause, routeCause, reason);
		if (process !is null)
			process.retire();
		else if (started)
		{
			version (unittest)
				if (exitOnRetireForTest)
					confirmedExit(1);
		}
	}

	private void fanout(int status, Exception cleanupError)
	{
		auto failure = startupError_ is null ? new Exception(options_.serverLabel ~ " exited") : startupError_;
		if (!readiness_.isOpen && (retirement_ == Retirement.transport || startupError_ !is null))
			warningf("%s startup failed (pid %s, state %s): %s: %s",
				options_.serverLabel, process is null ? 0 : process.registeredPid,
				stateBeforeRetirement_, typeid(failure).name, failure.msg);
		scope (exit)
		{
			if (cleanupError is null)
				exitReady_.open();
			else
				exitReady_.close(cleanupError);
		}
		state_ = State.dead;
		readiness_.close(failure);
		foreach (session; sessions.values)
			session.handleServerExit(status, startupError_);
	}

	// ---- Initialization & authentication handshake ----

	private void sendInitialize()
	{
		state_ = State.initializing;
		sendRequest("initialize", toJson(options_.initializeParams))
		.then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				recordStartupReplyFailure(new JsonRpcException(resp.error.get));
				return;
			}
			if (state_ != State.initializing)
				return;
			try
			{
				initializeResult_ = resp.result.deserializeTo!AcpInitializeResult();
				initializeSource_ = JSONFragment(toJson(resp));
			}
			catch (Exception e)
			{
				recordStartupReplyFailure(new Exception("Invalid ACP initialize response: " ~ e.msg));
				return;
			}
			if (options_.authMethodId.length > 0)
				sendAuthenticate();
			else
			{
				state_ = State.ready;
				readiness_.open();
			}
		})
		.except((Exception e) {
			failStartup(e);
		}).ignoreResult();
	}

	private void sendAuthenticate()
	{
		state_ = State.authenticating;
		sendRequest("authenticate", toJson(AcpAuthenticateParams(options_.authMethodId)))
		.then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				recordStartupReplyFailure(new AcpAuthenticateFailed(new JsonRpcException(resp.error.get)));
				return;
			}
			if (state_ != State.authenticating)
				return;
			try
				authenticateResult_ = resp.result.deserializeTo!AcpAuthenticateResult();
			catch (Exception e)
			{
				recordStartupReplyFailure(new Exception("Invalid ACP authenticate response: " ~ e.msg));
				return;
			}
			state_ = State.ready;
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

	private void handleStderrLine(string line)
	{
		bool routed = false;
		foreach (session; sessions)
		{
			session.handleStderr(line);
			routed = true;
		}
		if (!routed)
		{
			import std.stdio : stderr;
			stderr.writeln("[acp/pre-session-stderr] " ~ line);
		}
	}

	private static AcpStartOptions normalizeOptions(AcpStartOptions options)
	{
		if (options.initializeParams.protocolVersion <= 0)
			options.initializeParams.protocolVersion = 1;
		if (options.initializeParams.clientCapabilities.json is null
			|| options.initializeParams.clientCapabilities.json.length == 0)
			options.initializeParams.clientCapabilities = JSONFragment("{}");
		if (options.initializeParams.clientInfo.name.length == 0)
			options.initializeParams.clientInfo.name = "cydo";
		if (options.initializeParams.clientInfo.version_.length == 0)
			options.initializeParams.clientInfo.version_ = "0.1.0";
		if (options.serverLabel.length == 0)
			options.serverLabel = "ACP server";
		return options;
	}
}

version (unittest) package(cydo.agent) AcpProcess makeTestAcpProcess(
	IConnection connection, AcpStartOptions options = AcpStartOptions.init,
	bool runHandshake = false, bool exitOnRetire = true)
{
	return new AcpProcess(connection, options, runHandshake, exitOnRetire);
}

version (unittest)
{
	import ae.net.asockets : ConnectionState, socketManager;
	import ae.sys.data : Data;
	import ae.utils.array : asBytes;

	private final class FakeAcpConnection : IConnection
	{
		ConnectionState state_ = ConnectionState.connected;
		string[] sent;

		@property ConnectionState state() { return state_; }
		void send(scope Data[] data, int priority)
		{
			string buf;
			foreach (d; data)
				buf ~= cast(string) d.toGC();
			sent ~= buf;
		}
		void disconnect(string reason = defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
		{
			if (state_ == ConnectionState.disconnected)
				return;
			state_ = ConnectionState.disconnected;
			if (handleDisconnect_)
				handleDisconnect_(reason, type);
		}
		void feed(string line)
		{
			if (handleReadData_)
				handleReadData_(Data(line.asBytes));
		}

		private ConnectHandler handleConnect_;
		private ReadDataHandler handleReadData_;
		private DisconnectHandler handleDisconnect_;
		private BufferFlushedHandler handleBufferFlushed_;

		@property void handleConnect(ConnectHandler value) { handleConnect_ = value; }
		@property void handleReadData(ReadDataHandler value) { handleReadData_ = value; }
		@property void handleDisconnect(DisconnectHandler value) { handleDisconnect_ = value; }
		@property void handleBufferFlushed(BufferFlushedHandler value) { handleBufferFlushed_ = value; }
	}

	private final class TestAcpSessionHandler : AcpSessionHandler
	{
		JSONFragment[] updates;
		AcpPermissionRequest[] permissionRequests;
		string[] stderrLines;
		int[] exits;
		string[] startupErrors;
		EndingCause[] endingCauses;
		bool closed;

		@property bool inputClosed() { return closed; }
		void handleSessionUpdate(JSONFragment rawUpdate) { updates ~= rawUpdate; }
		Promise!AcpPermissionResult handlePermissionRequest(AcpPermissionRequest params, string rawRequest)
		{
			permissionRequests ~= params;
			return resolve(AcpPermissionResult(AcpPermissionOutcome("selected", "allow-once")));
		}
		Promise!AcpFsReadTextFileResult handleFsReadTextFile(AcpFsReadTextFileParams) { assert(false); }
		Promise!AcpEmptyResult handleFsWriteTextFile(AcpFsWriteTextFileParams) { assert(false); }
		Promise!AcpTerminalCreateResult handleTerminalCreate(AcpTerminalCreateParams) { assert(false); }
		Promise!AcpTerminalOutputResult handleTerminalOutput(AcpTerminalIdParams) { assert(false); }
		Promise!AcpTerminalExitResult handleTerminalWaitForExit(AcpTerminalIdParams) { assert(false); }
		Promise!AcpEmptyResult handleTerminalKill(AcpTerminalIdParams) { assert(false); }
		Promise!AcpEmptyResult handleTerminalRelease(AcpTerminalIdParams) { assert(false); }
		void handleStderr(string line) { stderrLines ~= line; }
		void handleServerExit(int status, Exception startupError)
		{
			if (startupError is null)
				exits ~= status;
			else
				startupErrors ~= startupError.msg;
		}
		void beginEnding(EndingCause cause, string) { endingCauses ~= cause; }
		void notifyReaped() {}
	}
}

@("AcpProcess initialize -> authenticate -> ready handshake and event routing")
unittest
{
	auto conn = new FakeAcpConnection;
	AcpStartOptions opts;
	opts.authMethodId = "oauth-personal";
	opts.serverLabel = "Antigravity ACP";

	auto server = makeTestAcpProcess(conn, opts, runHandshake: true);
	auto handler = new TestAcpSessionHandler;
	server.registerSession("sid-1", handler);

	bool becameReady;
	server.onReady({ becameReady = true; }, (Exception e) { assert(false, e.msg); });

	assert(server.state == AcpProcess.State.initializing);
	assert(conn.sent.length == 1);
	auto initReq = jsonParse!JsonRpcRequest(conn.sent[0]);
	assert(initReq.method == "initialize");

	// Respond to initialize (real agy 1.5.23 shape).
	conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"embeddedContext":true},"sessionCapabilities":{"resume":{},"close":{},"load":{},"list":{},"fork":{}},"_meta":{"antigravity":{"tier":true,"systemPrompt":{"append":true}}}},"agentInfo":{"name":"Antigravity ACP Server","version":"1.5.23"}}}`);
	socketManager.loop();

	assert(server.state == AcpProcess.State.authenticating);
	assert(server.initializeResult.agentInfo.name == "Antigravity ACP Server");
	assert(server.initializeResult.agentCapabilities.loadSession);
	assert(server.initializeResult.agentCapabilities.promptCapabilities.image);
	assert(!becameReady);
	assert(conn.sent.length == 2);
	auto authReq = jsonParse!JsonRpcRequest(conn.sent[1]);
	assert(authReq.method == "authenticate");

	// Respond to authenticate.
	conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"_meta":{"antigravity":{"tier":{"name":"Google AI Ultra"}}}}}`);
	socketManager.loop();

	assert(server.state == AcpProcess.State.ready);
	assert(becameReady);

	// Route a session/update notification.
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sid-1","update":{"sessionUpdate":"usage_update","used":9474,"size":1048576}}}`);
	assert(handler.updates.length == 1);
	auto upd = jsonParse!AcpSessionUpdate(handler.updates[0].json);
	assert(upd.sessionUpdate == "usage_update");
	assert(upd.used == 9474 && upd.size == 1048576);

	// Route a server-initiated session/request_permission RPC.
	conn.feed(`{"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{"sessionId":"sid-1","toolCall":{"toolCallId":"c1","title":"Run ls","kind":"execute"},"options":[{"optionId":"allow-once","kind":"allow_once"}]}}`);
	socketManager.loop();

	assert(handler.permissionRequests.length == 1);
	assert(handler.permissionRequests[0].toolCall.toolCallId == "c1");
	assert(conn.sent.length == 3);
	auto permResp = jsonParse!JsonRpcResponse(conn.sent[2]);
	assert(!permResp.isError);
	auto permResult = permResp.result.deserializeTo!AcpPermissionResult();
	assert(permResult.outcome.outcome == "selected" && permResult.outcome.optionId == "allow-once");
}

@("AcpProcess surfaces authenticate RPC failure and retires cleanly")
unittest
{
	auto conn = new FakeAcpConnection;
	AcpStartOptions opts;
	opts.authMethodId = "oauth-personal";
	opts.serverLabel = "Antigravity ACP";

	auto server = makeTestAcpProcess(conn, opts, runHandshake: true);
	auto handler = new TestAcpSessionHandler;
	server.registerSession("sid-1", handler);

	string[] errors;
	server.onReady({ assert(false, "should not become ready"); }, (Exception e) {
		assert(cast(AcpAuthenticateFailed) e !is null);
		errors ~= e.msg;
	});

	conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}`);
	socketManager.loop();
	assert(server.state == AcpProcess.State.authenticating);

	conn.feed(`{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Authentication required"}}`);
	socketManager.loop();

	assert(server.state == AcpProcess.State.dead);
	assert(errors.length == 1 && errors[0] == "Authentication required");
	assert(handler.startupErrors == errors);
	assert(handler.endingCauses == [EndingCause.startupFailed]);
}

@("AcpSessionResult and AcpPromptResult parse real agy 1.5.23 payloads")
unittest
{
	auto newRes = jsonParse!AcpSessionResult(
		`{"sessionId":"9d0c7387-de7d-4bcc-aeed-57195692fa83","models":{"availableModels":[{"modelId":"gemini-4-neon-high","name":"Gemini 4 Neon (High)"}],"currentModelId":"gemini-4-neon-high"},"modes":{"currentModeId":"default","availableModes":[{"id":"default","name":"Default"}]},"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"}]},{"id":"thought_level","name":"Thinking Level","category":"thought_level","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}]}`);
	assert(newRes.sessionId == "9d0c7387-de7d-4bcc-aeed-57195692fa83");
	assert(newRes.models.currentModelId == "gemini-4-neon-high");
	assert(newRes.modes.currentModeId == "default");
	assert(newRes.configOptions.length == 2);
	assert(newRes.configOptions[1].id == "thought_level" && newRes.configOptions[1].currentValue == "high");

	auto promptRes = jsonParse!AcpPromptResult(
		`{"stopReason":"end_turn","usage":{"inputTokens":18579,"outputTokens":205,"cachedReadTokens":0,"cachedWriteTokens":0,"thoughtTokens":157,"totalTokens":18784}}`);
	assert(promptRes.stopReason == "end_turn");
	assert(promptRes.usage.inputTokens == 18579 && promptRes.usage.thoughtTokens == 157);
}
