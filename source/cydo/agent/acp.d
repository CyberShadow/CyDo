module cydo.agent.acp;

import std.traits : FieldNameTuple;
import std.algorithm : startsWith;
import std.exception : enforce;
import std.logger : warningf;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType, IConnection, LineBufferedAdapter;
import ae.sys.data : Data;
import ae.utils.array : asBytes;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcError, JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;
import cydo.foundation.json : SerializedObject;

import cydo.agent.process : AgentProcess, ExecFailure, FramingMode,
	SpawnInvocation, ProcessEnding, ReadinessQueue, scheduleOwnerExit;
import cydo.agent.session : EndingCause;
import cydo.runtime.launch.types : MemoryKill;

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
	OwnedJSONFragment clientCapabilities;
	AcpClientInfo clientInfo;
}

@JSONPartial
struct AcpAgentInfo
{
	@JSONOptional string name;
	@JSONName("version") string version_;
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
	@JSONOptional OwnedJSONFragment resume;
	@JSONOptional OwnedJSONFragment close;
	@JSONOptional OwnedJSONFragment load;
	@JSONOptional OwnedJSONFragment list;
	@JSONOptional OwnedJSONFragment fork;
	@JSONOptional OwnedJSONFragment additionalDirectories;
}

static assert(isOwnedJson!AcpSessionCapabilities);

@JSONPartial
struct AcpAgentCapabilities
{
	@JSONOptional bool loadSession;
	@JSONOptional AcpPromptCapabilities promptCapabilities;
	@JSONOptional AcpSessionCapabilities sessionCapabilities;
	@JSONOptional OwnedJSONFragment _meta;
}

static assert(isOwnedJson!AcpAgentCapabilities);

@JSONPartial
struct AcpInitializeResult
{
	long protocolVersion;
	@JSONOptional AcpAgentCapabilities agentCapabilities;
	@JSONOptional AcpAgentInfo agentInfo;
	@JSONOptional AcpAuthMethod[] authMethods;
}

static assert(isOwnedJson!AcpInitializeResult);

// ---- Authenticate ----

struct AcpAuthenticateParams
{
	string methodId;
}

@JSONPartial
struct AcpAuthenticateResult
{
	@JSONOptional OwnedJSONFragment _meta;
}

static assert(isOwnedJson!AcpAuthenticateResult);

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
	string id;
	@JSONOptional string name;
	@JSONOptional string category;
	@JSONOptional string type;
	string currentValue;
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

struct AcpForkCut
{
	string messageId;
}

struct AcpForkAirMeta
{
	AcpForkCut fork;
}

struct AcpForkJetBrainsMeta
{
	AcpForkAirMeta air;
}

struct AcpSessionForkMeta
{
	AcpForkJetBrainsMeta jetbrains;
}

struct AcpSessionForkParams
{
	string sessionId;
	string cwd;
	AcpMcpServerStdio[] mcpServers;
	AcpSessionForkMeta _meta;
}

static assert(isOwnedJson!AcpSessionForkParams);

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
	AcpConfigOption[] configOptions;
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
	@JSONOptional OwnedJSONFragment _meta;
}

static assert(isOwnedJson!AcpSessionResult);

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
	@JSONOptional OwnedJSONFragment _meta;
}

static assert(isOwnedJson!AcpSessionSummary);

@JSONPartial
struct AcpSessionListResult
{
	@JSONOptional AcpSessionSummary[] sessions;
	@JSONOptional string nextCursor;
}

static assert(isOwnedJson!AcpSessionListResult);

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
	@JSONOptional long inputTokens;
	@JSONOptional long outputTokens;
	@JSONOptional long cachedReadTokens;
	@JSONOptional long cachedWriteTokens;
	@JSONOptional long thoughtTokens;
	@JSONOptional long totalTokens;
}

@JSONPartial
struct AcpPromptResult
{
	string stopReason;
	@JSONOptional Nullable!AcpUsage usage;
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
	/// Antigravity >=1.5.31 step id shared by a pass's thought/message chunks.
	@JSONOptional string messageId;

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

@JSONPartial
struct AcpSessionUpdateParams
{
	string sessionId;
	AcpSessionUpdate update;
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
		@JSONOptional OwnedJSONFragment rawInput;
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
	@JSONOptional OwnedJSONFragment input;
	@JSONOptional Option[] options;
}

static assert(isOwnedJson!AcpPermissionRequest);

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

@JSONPartial
struct AcpEmptyResult {}

package(cydo.agent) struct AcpPermissionResponse
{
	AcpPermissionResult result;
	Promise!string pending;
	AcpPermissionResult delegate(string decision) finalize;
	void delegate() onSent;
}

package(cydo.agent) interface AcpSessionSink
{
	void handleSessionUpdate(const ref AcpSessionUpdate update, string raw);
	AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest params, string rawRequest);
}

package(cydo.agent) interface AcpWorkerHandler : AcpSessionSink
{
	AcpPermissionResponse handleDetachedPermissionRequest(AcpPermissionRequest params, string raw);

	void protocolFailure(string message, string raw);
	void handleStderr(string line);
	void handleServerExit(int status, Exception startupError);
	void beginEnding(EndingCause cause, string reason);
	void notifyReaped();
	void notifyInputState();
}

struct AcpSentRequest
{
	long id;
	string raw;
}

struct AcpReply
{
	enum Kind { result, error, lost, protocolError }
	Kind kind;
	SO result;
	Nullable!JsonRpcError error;
	string raw;
	AcpProtocolFailure protocolError;

	/// ae uses field annotations when writing JSON. Its reader leaves absent
	/// fields at their initial values, so check the required reply fields.
	T decodeResult(T)()
	{
		auto decoded = result.deserializeTo!T();
		static if (is(T == AcpPromptResult))
			enforce(decoded.stopReason.length > 0, "ACP prompt result omitted stopReason");
		else static if (is(T == AcpSessionResult) || is(T == AcpSetConfigOptionResult))
		{
			static if (is(T == AcpSetConfigOptionResult))
				enforce(("configOptions" in result) && result["configOptions"].type == SO.Type.array,
					"ACP configuration result omitted configOptions");
			foreach (ref option; decoded.configOptions)
				enforce(option.id.length > 0 && option.currentValue !is null,
					"ACP config option omitted id or currentValue");
		}
		return decoded;
	}

	Exception failure()
	{
		final switch (kind)
		{
		case Kind.result: return null;
		case Kind.error: return new JsonRpcException(error.get);
		case Kind.lost: return new Exception("Antigravity ACP connection closed");
		case Kind.protocolError: return protocolError;
		}
	}
}

static foreach (field; FieldNameTuple!AcpReply)
	static if (field != "protocolError")
		static assert(isOwnedJson!(typeof(__traits(getMember, AcpReply.init, field))));

package(cydo.agent) final class AcpProtocolFailure : Exception
{
	this(string message, Exception cause = null)
	{
		super(message, cause);
	}
}

package(cydo.agent) final class AcpAuthenticateFailed : Exception
{
	this(Exception cause)
	{
		super(cause.msg, cause);
	}
}

/// Passive workers can await a reply once their receive-time state is settled.
Promise!AcpReply awaitReply(AcpProcess server, string method, string params,
	void delegate(ref AcpReply) atReceipt = null)
{
	auto promise = new Promise!AcpReply;
	server.request(method, params, (AcpReply reply) {
		if (atReceipt !is null)
		{
			try
				atReceipt(reply);
			catch (Exception error)
			{
				promise.reject(new AcpProtocolFailure(error.msg, error));
				throw error;
			}
		}
		if (auto failure = reply.failure())
			promise.reject(failure);
		else
			promise.fulfill(reply);
	});
	return promise;
}

// ---------------------------------------------------------------------------
// AcpProcess — manages an NDJSON JSON-RPC 2.0 ACP subprocess.
// Follows the same lifecycle/retirement contract as SdkProcess.
// ---------------------------------------------------------------------------

struct AcpStartOptions
{
	AcpInitializeParams initializeParams;
	/// Optional ACP auth method ID (e.g., "oauth-personal"). Empty skips `authenticate`.
	string authMethodId;
	/// Human-readable server label for diagnostics (e.g., "Antigravity ACP").
	string serverLabel = "ACP server";
}

static assert(isOwnedJson!AcpStartOptions);

class AcpProcess
{
	private AgentProcess process;
	private void delegate(string) writeLine_;
	private void delegate() reapedHandler_;

	enum State { starting, initializing, authenticating, ready, retiring, dead }
	private State state_ = State.starting;

	@JSONPartial static private struct SessionAddress { string sessionId; }

	private struct OpeningFrame
	{
		JsonRpcRequest request;
		string raw;
	}

	static assert(isOwnedJson!OpeningFrame);

	private struct Pending
	{
		string method;
		void delegate(AcpReply) onReply;
		bool provisionalLoad;
		bool rootOpening;
		string loadSessionId;
	}

	private Pending[long] pending_;
	private long nextId_ = 1;

	private AcpWorkerHandler handler_;
	private string boundId_;
	// A null sink keeps the native subscription reserved after local detach.
	// Entries are bounded by the sessions attached to this worker and cleared on exit.
	private AcpSessionSink[string] attached_;
	private string loadingId_;
	private bool rootOpening_;
	private Nullable!(OpeningFrame[]) openingFrames_;
	private AcpStartOptions options_;
	private AcpInitializeResult initializeResult_;
	private OwnedJSONFragment initializeSource_;
	static assert(isOwnedJson!(typeof(initializeSource_)));
	private AcpAuthenticateResult authenticateResult_;

	// An ordinary shutdown waits for the driver's cooperative close. A broken
	// protocol cannot supply reliable replies, so retirement owns the writes.
	private enum Retirement { transport, startupFailure, cooperative, protocolBroken }
	private Retirement retirement_;
	private bool shutdownCancelSent_;
	private bool sessionCloseSent_;
	private bool exitQueued_;
	private ReadinessQueue exitReady_;
	private ReadinessQueue readiness_;
	private Exception startupError_;
	private State stateBeforeRetirement_;

	version (unittest) private bool exitOnRetireForTest;

	version (unittest)
	this(SpawnInvocation launch, string[string] env, string workDir, string logName,
		AcpWorkerHandler handler,
		AcpStartOptions options = AcpStartOptions.init,
		void delegate() cleanup = null)
	{
		this(launch.withLauncherForTest(env, workDir), logName, handler, options, cleanup);
	}

	this(SpawnInvocation launch, string logName, AcpWorkerHandler handler,
		AcpStartOptions options = AcpStartOptions.init, void delegate() cleanup = null)
	{
		handler_ = handler;
		options_ = normalizeOptions(options);
		process = new AgentProcess(launch, logName: logName);

		process.onStdoutLine = &receiveLine;
		writeLine_ = &process.sendMessage;

		process.onInputClosed = &handler_.notifyInputState;
		process.onStderrLine = &handleStderrLine;
		process.onExit = (int status) { finishProcessExit(status, cleanup); };
		process.onReaped = {
			if (reapedHandler_ !is null)
				reapedHandler_();
		};

		process.onEnding = (ProcessEnding cause, string reason) {
			final switch (cause)
			{
			case ProcessEnding.transportLost:
				onTransportDisconnect(reason);
				break;
			case ProcessEnding.reaped:
				onProcessReaped();
				break;
			}
		};

		sendInitialize();
	}

	private void onProcessReaped()
	{
		beginRetiring(Retirement.transport, EndingCause.exited, options_.serverLabel ~ " exited");
	}

	version (unittest) package(cydo.agent) void reapBeforeExitForTest() { onProcessReaped(); }

	version (unittest) private this(IConnection connection, AcpWorkerHandler handler, AcpStartOptions options,
		bool runHandshake, bool exitOnRetire)
	{
		handler_ = handler;
		options_ = normalizeOptions(options);
		exitOnRetireForTest = exitOnRetire;
		auto lines = new LineBufferedAdapter(connection, "\n");
		lines.handleReadData = (Data data) { receiveLine(cast(string) data.toGC()); };
		lines.handleDisconnect = (string reason, DisconnectType) {
			onTransportDisconnect(reason);
			finishProcessExit(1, null);
		};
		writeLine_ = (string line) { lines.send(Data(line.asBytes)); };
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

	@property Nullable!MemoryKill memoryKill()
	{
		version (unittest)
			if (process is null)
				return Nullable!MemoryKill.init;
		return process.memoryKill;
	}

	@property State state() const { return state_; }
	@property bool dead() const { return state_ >= State.retiring; }
	@property bool inputClosed() { return dead || (process !is null && process.inputClosed); }
	@property ref const(AcpInitializeResult) initializeResult() const { return initializeResult_; }
	@property OwnedJSONFragment initializeSource() const { return initializeSource_; }
	@property ref const(AcpAuthenticateResult) authenticateResult() const { return authenticateResult_; }

	private bool sendResponse(JsonRpcResponse response)
	{
		if (inputClosed)
			return false;
		writeLine_(toJson(response));
		return true;
	}

	private void receiveLine(string line)
	{
		if (protocolBroken || state_ == State.dead)
			return;
		SO requestId;
		int errorCode = -32603;
		try
		{
			auto packet = jsonParse!SO(line);
			enforce(packet.type != SO.Type.array, "ACP batches are not supported");
			enforce(packet.type == SO.Type.object, "Expected an ACP JSON-RPC object");
			if ("method" in packet)
			{
				if ("id" in packet)
					requestId = packet["id"];
				auto request = packet.deserializeTo!JsonRpcRequest();
				enforce(("jsonrpc" in packet) && request.jsonrpc == "2.0", "Invalid ACP JSON-RPC version");
				dispatchRequest(request, line, errorCode);
			}
			else
				dispatchReply(packet, line);
		}
		catch (Exception error)
		{
			if (requestId.type != SO.Type.none)
				sendResponse(JsonRpcResponse.failure(requestId, JsonRpcError(errorCode, error.msg)));
			breakProtocol(error, line);
		}
	}

	private void breakProtocol(Exception cause, string raw)
	{
		auto writable = !inputClosed;
		auto failure = new AcpProtocolFailure(cause.msg, cause);
		auto drainingTransport = state_ == State.retiring && retirement_ == Retirement.transport && !exitQueued_;
		auto starting = (drainingTransport ? stateBeforeRetirement_ : state_) < State.ready;
		if (drainingTransport)
			retirement_ = Retirement.protocolBroken;
		else if (!beginRetiring(Retirement.protocolBroken,
			starting ? EndingCause.startupFailed : EndingCause.lost, failure.msg))
			return;
		scope (exit) retire(Retirement.protocolBroken);
		if (starting)
			startupError_ = failure;
		handler_.protocolFailure(failure.msg, raw);
		readiness_.close(failure);

		auto pending = pending_;
		pending_ = null;
		loadingId_ = null;
		rootOpening_ = false;
		openingFrames_.nullify();
		foreach (ref request; pending)
			request.onReply(AcpReply(AcpReply.Kind.protocolError, SO.init,
				Nullable!JsonRpcError.init, raw, failure));

		if (writable && boundId_.length > 0 && !sessionCloseSent_)
		{
			if (!shutdownCancelSent_)
				writeRequest("session/cancel", toJson(AcpSessionCancelParams(boundId_)));
			writeRequest("session/close", toJson(AcpSessionCloseParams(boundId_)), SO(nextId_++));
		}
	}

	private void dispatchRequest(JsonRpcRequest request, string line, ref int errorCode)
	{
		auto supported = request.method == "session/update" || request.method == "session/request_permission";
		AcpSessionSink sink;
		if (supported || request.method.startsWith("fs/", "terminal/"))
		{
			auto address = request.params.deserializeTo!SessionAddress();
			enforce(address.sessionId.length > 0, "Empty ACP sessionId");
			if (!openingFrames_.isNull)
			{
				openingFrames_.get ~= OpeningFrame(request, line);
				return;
			}
			if (address.sessionId == boundId_)
				sink = handler_;
			else if (auto attached = address.sessionId in attached_)
				sink = *attached;
			else
				throw new Exception(unroutedMessage(request.method, address.sessionId));
		}
		if (!supported)
		{
			errorCode = -32601;
			throw new Exception("Unsupported ACP method: " ~ request.method);
		}

		if (request.method == "session/update")
		{
			enforce(request.isNotification, "ACP session/update must be a notification");
			auto params = request.params.deserializeTo!AcpSessionUpdateParams();
			enforce(params.update.sessionUpdate.length > 0, "Missing ACP sessionUpdate");
			if (sink !is null)
				sink.handleSessionUpdate(params.update, line);
			return;
		}

		enforce(!request.isNotification, "ACP permission request omitted its id");
		auto params = request.params.deserializeTo!AcpPermissionRequest();
		auto permission = sink is null ? handler_.handleDetachedPermissionRequest(params, line)
			: sink.handlePermissionRequest(params, line);
		if (permission.pending is null)
			sendResponse(JsonRpcResponse.success(request.id, permission.result));
		else
		{
			void fail(Exception error)
			{
				sendResponse(JsonRpcResponse.failure(request.id, JsonRpcError(-32603, error.msg)));
				breakProtocol(error, line);
			}

			permission.pending.then(
				(string decision) {
					try
					{
						auto result = permission.finalize(decision);
						if (sendResponse(JsonRpcResponse.success(request.id, result))
							&& result.outcome.outcome == "selected")
							permission.onSent();
					}
					catch (Exception error)
						fail(error);
				},
				&fail).ignoreResult();
		}
	}

	private string unroutedMessage(string method, string id)
	{
		import std.algorithm.sorting : sort;
		import std.array : join;

		auto msg = "Antigravity sent " ~ method ~ " for session " ~ id ~ " while bound to "
			~ (boundId_.length > 0 ? boundId_ : "none");
		if (attached_.length > 0)
		{
			auto ids = attached_.keys;
			ids.sort();
			msg ~= " (attached: " ~ ids.join(", ") ~ ")";
		}
		return msg;
	}

	private void dispatchReply(ref SO packet, string line)
	{
		enforce(("id" in packet) && packet["id"].type == SO.Type.numeric, "Expected an integer ACP reply id");
		auto id = packet["id"].deserializeTo!long();
		auto entry = id in pending_;
		enforce(entry !is null, "Unexpected ACP reply id: " ~ toJson(packet["id"]));
		auto pending = *entry;

		auto hasError = "error" in packet;
		enforce(("result" in packet) != hasError, "ACP reply must have exactly one of result or error");
		auto response = packet.deserializeTo!JsonRpcResponse();
		enforce(("jsonrpc" in packet) && response.jsonrpc == "2.0", "Invalid ACP JSON-RPC version");
		enforce(response.isError == hasError, "Invalid ACP JSON-RPC error");

		AcpReply reply;
		reply.raw = line;
		if (response.isError)
		{
			auto error = packet["error"];
			enforce(("code" in error) && ("message" in error) && error["message"].type == SO.Type.string_,
				"ACP JSON-RPC error omitted code or message");
			reply.kind = AcpReply.Kind.error;
			reply.error = response.error;
		}
		else
		{
			reply.kind = AcpReply.Kind.result;
			reply.result = response.result;
			enforce(reply.result.type == SO.Type.object, "Expected an ACP result object for " ~ pending.method);
			if (pending.method == "session/load" && "sessionId" in reply.result)
			{
				auto sessionId = reply.result.deserializeTo!SessionAddress().sessionId;
				enforce(sessionId == pending.loadSessionId,
					"Antigravity replied to session/load for session " ~ pending.loadSessionId
						~ " with sessionId " ~ sessionId);
			}
		}

		if (pending.loadSessionId.length > 0)
			loadingId_ = null;
		if (pending.provisionalLoad && reply.kind == AcpReply.Kind.error)
			boundId_ = null;
		if (pending.method == "session/new" || pending.method == "session/fork")
		{
			completeSessionOpen(pending.method, reply);
			if (retirement_ == Retirement.protocolBroken)
				return; // Opening-frame dispatch already settled the request.
		}
		if (pending.rootOpening)
			rootOpening_ = false;
		pending_.remove(id);
		pending.onReply(reply);
	}

	private void completeSessionOpen(string method, ref AcpReply reply)
	{
		auto frames = openingFrames_.get;
		openingFrames_.nullify();
		if (reply.kind == AcpReply.Kind.result)
		{
			bindSession(reply.result.deserializeTo!SessionAddress().sessionId);
			foreach (ref frame; frames)
				receiveLine(frame.raw);
		}
		else
		{
			if (frames.length > 0)
				handler_.protocolFailure("Antigravity sent frames for a failed " ~ method ~ ": " ~ reply.error.get.message,
					frames[0].raw);
			foreach (ref frame; frames)
				if (!frame.request.isNotification)
					sendResponse(JsonRpcResponse.failure(frame.request.id, reply.error.get));
		}
	}

	private void bindSession(string sessionId)
	{
		enforce(boundId_.length == 0 && sessionId.length > 0 && !dead,
			"Cannot bind ACP worker to session " ~ sessionId);
		boundId_ = sessionId;
	}

	private string attachedMutationBlocker() const
	{
		if (dead)
			return " on a retiring or dead ACP worker";
		if (state_ != State.ready)
			return " before ACP handshake completes";
		if (rootOpening_)
			return " while ACP root session is opening";
		if (boundId_.length == 0)
			return " before ACP root session is bound";
		return null;
	}

	private void enforceAttachedMutationAllowed(string action)
	{
		auto blocker = attachedMutationBlocker();
		enforce(blocker is null, "Cannot " ~ action ~ " session" ~ blocker);
	}

	package(cydo.agent) @property bool canChangeAttachedSessions() const
	{
		return attachedMutationBlocker() is null;
	}

	private string sessionLoadBlocker() const
	{
		if (loadingId_.length > 0)
			return "ACP session/load already in flight for " ~ loadingId_;
		return rootOpening_ ? "ACP worker is already opening" : null;
	}

	package(cydo.agent) @property bool attachLoadIdle() const
	{
		return sessionLoadBlocker() is null;
	}

	package(cydo.agent) void attachSession(string sessionId, AcpSessionSink sink)
	{
		enforceAttachedMutationAllowed("attach");
		enforce(sessionId.length > 0 && sink !is null, "Invalid ACP attached session");
		enforce(sessionId != boundId_, "Cannot attach the ACP root session " ~ sessionId);
		enforce(!hasAttachedSession(sessionId), "ACP session is already attached: " ~ sessionId);
		attached_[sessionId] = sink;
	}

	package(cydo.agent) bool hasAttachedSession(string sessionId)
	{
		return attached_.get(sessionId, null) !is null;
	}

	package(cydo.agent) void detachSession(string sessionId)
	{
		enforceAttachedMutationAllowed("detach");
		enforce(hasAttachedSession(sessionId), "ACP session is not attached: " ~ sessionId);
		attached_[sessionId] = null;
	}

	@property string boundSessionId() const { return boundId_; }

	@property bool protocolBroken() const { return retirement_ == Retirement.protocolBroken; }

	void shutdown() { retire(Retirement.cooperative); }

	void terminate()
	{
		if (process !is null)
			process.terminate();
		shutdown();
	}

	@property string pauseUnavailable() const
	{
		version (unittest)
			if (process is null)
				return "Agent scope unavailable";
		return process.pauseUnavailable;
	}

	@property bool frozen() const { return process !is null && process.frozen; }
	void signalScopeKill()
	{
		if (process !is null) process.signalScopeKill();
	}
	void setFrozen(bool frozen) { process.setFrozen(frozen); }
	@property void onHeldReaped(void delegate() callback)
	{
		version (unittest)
			if (process is null)
				return;
		process.onHeldReaped = callback;
	}

	void whenLaunchSettled(void delegate() callback)
	{
		version (unittest)
			if (process is null)
			{
				callback();
				return;
			}
		process.whenLaunchSettled(callback);
	}

	@property void onReaped(void delegate() callback) { reapedHandler_ = callback; }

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
		beginRetiring(Retirement.cooperative, EndingCause.requested, "killing " ~ options_.serverLabel);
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

	AcpSentRequest request(string method, string params, void delegate(AcpReply) onReply)
	{
		enforce(!inputClosed, "Antigravity ACP input is closed");
		bool provisionalLoad;
		bool rootOpening;
		string loadSessionId;
		if (method == "session/new" || method == "session/fork")
		{
			enforce(boundId_.length == 0 && !rootOpening_, "ACP worker is already opening or bound");
			openingFrames_ = (OpeningFrame[]).init;
			rootOpening = true;
		}
		else if (method == "session/load")
		{
			auto blocker = sessionLoadBlocker();
			enforce(blocker is null, blocker);
			auto address = jsonParse!SessionAddress(params);
			enforce(address.sessionId.length > 0, "Empty ACP sessionId for session/load");
			if (boundId_.length == 0)
			{
				bindSession(address.sessionId);
				provisionalLoad = true;
				rootOpening = true;
			}
			else if (address.sessionId == boundId_)
				rootOpening = true;
			else
				enforce(hasAttachedSession(address.sessionId),
					"Cannot load unattached session " ~ address.sessionId ~ " in a bound ACP worker");
			loadingId_ = address.sessionId;
			loadSessionId = address.sessionId;
		}
		else if (method == "session/close")
		{
			auto address = jsonParse!SessionAddress(params);
			enforce(boundId_.length > 0 && address.sessionId == boundId_,
				"Cannot close non-root ACP session " ~ address.sessionId);
			sessionCloseSent_ = true;
		}
		if (rootOpening)
			rootOpening_ = true;
		auto id = nextId_++;
		pending_[id] = Pending(method, onReply, provisionalLoad, rootOpening, loadSessionId);
		return AcpSentRequest(id, writeRequest(method, params, SO(id)));
	}

	void sendNotification(string method, string params)
	{
		if (!inputClosed)
			writeRequest(method, params);
	}

	void cancelForShutdown()
	{
		if (shutdownCancelSent_)
			return;
		shutdownCancelSent_ = true;
		sendNotification("session/cancel", toJson(AcpSessionCancelParams(boundId_)));
	}

	private string writeRequest(string method, string params, SO id = SO.init)
	{
		JsonRpcRequest req;
		req.method = method;
		req.params = jsonParse!SO(params);
		req.id = id;
		auto line = toJson(req);
		writeLine_(line);
		return line;
	}

	package(cydo.agent) Promise!void whenExited()
	{
		auto exited = new Promise!void;
		exitReady_.wait(() => exited.fulfill(), (Exception e) => exited.reject(e));
		return exited;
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
		if (retirement_ == Retirement.transport && !readiness_.isOpen && startupError_ is null)
			startupError_ = new Exception(options_.serverLabel ~ " exited before its ACP handshake completed");
		auto pending = pending_;
		pending_ = null;
		loadingId_ = null;
		rootOpening_ = false;
		attached_ = null;
		openingFrames_.nullify();
		foreach (ref request; pending)
			request.onReply(AcpReply(AcpReply.Kind.lost));
		scheduleOwnerExit({ fanout(status, cleanupError); });
	}

	private bool beginRetiring(Retirement cause, EndingCause routeCause, string reason)
	{
		if (dead)
			return false;
		stateBeforeRetirement_ = state_;
		state_ = State.retiring;
		retirement_ = cause;
		handler_.beginEnding(routeCause, reason);
		return true;
	}

	private void retire(Retirement cause, string detail = null)
	{
		string reason;
		final switch (cause)
		{
		case Retirement.transport: reason = "lost contact with " ~ options_.serverLabel; break;
		case Retirement.startupFailure: reason = options_.serverLabel ~ " startup failed"; break;
		case Retirement.cooperative: reason = "shutting down"; break;
		case Retirement.protocolBroken: reason = "ACP protocol failed"; break;
		}
		if (detail.length)
			reason ~= ": " ~ detail;
		auto routeCause = cause == Retirement.startupFailure ? EndingCause.startupFailed : EndingCause.lost;
		auto started = beginRetiring(cause, routeCause, reason);
		if (process !is null)
			process.retire();
		else if (started || cause == Retirement.protocolBroken)
		{
			version (unittest)
				if (exitOnRetireForTest)
					confirmedExit(1);
		}
	}

	private void fanout(int status, Exception cleanupError)
	{
		scope (exit)
		{
			if (cleanupError is null)
				exitReady_.open();
			else
				exitReady_.close(cleanupError);
		}
		auto failure = startupError_ is null ? new Exception(options_.serverLabel ~ " exited") : startupError_;
		if (!readiness_.isOpen && (retirement_ == Retirement.transport || startupError_ !is null))
			warningf("%s startup failed (pid %s, state %s): %s: %s",
				options_.serverLabel, process is null ? 0 : process.registeredPid,
				stateBeforeRetirement_, typeid(failure).name, failure.msg);
		state_ = State.dead;
		if (!protocolBroken)
			readiness_.close(failure);
		// Release the worker lease after terminal output has drained.
		scope (exit) handler_.notifyReaped();
		handler_.handleServerExit(status, startupError_);
	}

	// ---- Initialization & authentication handshake ----

	private void sendInitialize()
	{
		state_ = State.initializing;
		request("initialize", toJson(options_.initializeParams), (AcpReply reply) {
			if (state_ != State.initializing)
				return;
			if (auto error = reply.failure())
			{
				recordStartupReplyFailure(error);
				return;
			}
			initializeResult_ = reply.result.deserializeTo!AcpInitializeResult();
			enforce(initializeResult_.protocolVersion == options_.initializeParams.protocolVersion,
				"Unexpected ACP protocolVersion: " ~ toJson(initializeResult_.protocolVersion));
			if ("agentInfo" in reply.result)
				enforce(initializeResult_.agentInfo.version_.length > 0, "ACP agentInfo omitted version");
			initializeSource_ = OwnedJSONFragment(reply.raw);
			if (options_.authMethodId.length > 0)
				sendAuthenticate();
			else
			{
				state_ = State.ready;
				readiness_.open();
			}
		});
	}

	private void sendAuthenticate()
	{
		state_ = State.authenticating;
		request("authenticate", toJson(AcpAuthenticateParams(options_.authMethodId)), (AcpReply reply) {
			if (state_ != State.authenticating)
				return;
			if (auto error = reply.failure())
			{
				recordStartupReplyFailure(new AcpAuthenticateFailed(error));
				return;
			}
			authenticateResult_ = reply.result.deserializeTo!AcpAuthenticateResult();
			state_ = State.ready;
			readiness_.open();
		});
	}

	private void onTransportDisconnect(string reason)
	{
		if ((!dead || retirement_ == Retirement.transport) && !readiness_.isOpen && startupError_ is null)
			startupError_ = new Exception("JSON-RPC connection closed: " ~ reason);
		retire(Retirement.transport, reason);
	}

	private void recordStartupReplyFailure(Exception error)
	{
		startupError_ = error;
		retire(Retirement.startupFailure, error.msg);
	}

	private void handleStderrLine(string line)
	{
		handler_.handleStderr(line);
	}

	private static AcpStartOptions normalizeOptions(AcpStartOptions options)
	{
		if (options.initializeParams.protocolVersion <= 0)
			options.initializeParams.protocolVersion = 1;
		if (options.initializeParams.clientCapabilities.json is null
			|| options.initializeParams.clientCapabilities.json.length == 0)
			options.initializeParams.clientCapabilities = OwnedJSONFragment("{}");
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
	IConnection connection, AcpWorkerHandler handler, AcpStartOptions options = AcpStartOptions.init,
	bool runHandshake = false, bool exitOnRetire = true)
{
	return new AcpProcess(connection, handler, options, runHandshake, exitOnRetire);
}

version (unittest)
{
	import ae.net.asockets : ConnectionState, socketManager;
	import ae.sys.data : Data;
	import ae.utils.array : asBytes;

	package(cydo.agent) final class FakeAcpConnection : IConnection
	{
		ConnectionState state_ = ConnectionState.connected;
		private string[] sent_;
		private string pendingWrite_;

		@property ConnectionState state() { return state_; }
		@property string[] sent() { return sent_; }
		void assertWriteComplete()
		{
			assert(pendingWrite_.length == 0, "ACP test ended with an unterminated outbound frame");
		}

		void send(scope Data[] data, int priority)
		{
			import std.string : indexOf;

			foreach (datum; data)
				pendingWrite_ ~= cast(string) datum.toGC();
			for (auto end = pendingWrite_.indexOf('\n'); end >= 0; end = pendingWrite_.indexOf('\n'))
			{
				sent_ ~= pendingWrite_[0 .. end];
				pendingWrite_ = pendingWrite_[end + 1 .. $];
			}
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
				handleReadData_(Data((line ~ "\n").asBytes));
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

	package(cydo.agent) final class TestAcpSessionSink : AcpSessionSink
	{
		const(AcpSessionUpdate)[] updates;
		AcpPermissionRequest[] permissionRequests;
		string permissionOptionId = "sink-allow";

		void handleSessionUpdate(const ref AcpSessionUpdate update, string)
		{
			updates ~= update;
		}

		AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest params, string)
		{
			permissionRequests ~= params;
			return AcpPermissionResponse(AcpPermissionResult(AcpPermissionOutcome("selected", permissionOptionId)));
		}
	}

	package(cydo.agent) final class TestAcpSessionHandler : AcpWorkerHandler
	{
		void notifyInputState() {}
		const(AcpSessionUpdate)[] updates;
		void delegate(const ref AcpSessionUpdate) onUpdate;
		string[] unrouted;
		string[] protocolFailureMessages;
		int reaps;
		AcpPermissionRequest[] permissionRequests;
		string[] stderrLines;
		int[] exits;
		string[] startupErrors;
		EndingCause[] endingCauses;

		void handleSessionUpdate(const ref AcpSessionUpdate update, string)
		{
			updates ~= update;
			if (onUpdate !is null)
				onUpdate(update);
		}
		void protocolFailure(string message, string raw)
		{
			protocolFailureMessages ~= message;
			unrouted ~= raw;
		}
		AcpPermissionResponse handleDetachedPermissionRequest(AcpPermissionRequest, string)
		{
			return AcpPermissionResponse(AcpPermissionResult.cancelled);
		}

		AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest params, string rawRequest)
		{
			permissionRequests ~= params;
			return AcpPermissionResponse(AcpPermissionResult(AcpPermissionOutcome("selected", "allow-once")));
		}
		void handleStderr(string line) { stderrLines ~= line; }
		void handleServerExit(int status, Exception startupError)
		{
			if (startupError is null)
				exits ~= status;
			else
				startupErrors ~= startupError.msg;
		}
		void beginEnding(EndingCause cause, string) { endingCauses ~= cause; }
		void notifyReaped()
		{
			assert(exits.length + startupErrors.length == 1);
			reaps++;
		}
	}
}

@("ACP publishes OS reap while terminal output is still open")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : write;
	import std.path : buildPath;

	auto dir = TestDir("acp-reap");
	auto release = buildPath(dir.path, "release");
	scope (exit) write(release, "");
	// The leader exits while its child keeps stdout open. The fake peer
	// needs no ACP replies because this covers cooperative retirement.
	auto handler = new TestAcpSessionHandler;
	auto server = new AcpProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c",
		`IFS= read -r line
(
  tries=0
  while [ ! -e "$1" ] && [ "$tries" -lt 500 ]; do
    tries=$((tries+1))
    sleep 0.01
  done
) </dev/null &
exit 0`, "acp-peer", release]), null, dir.path, "acp-peer", handler);
	int notifications;
	server.onReaped = {
		scope (exit) write(release, "");
		assert(!server.canKill && handler.exits.length == 0 && handler.reaps == 0);
		notifications++;
	};
	assert(server.canKill);
	server.shutdown();
	socketManager.loop();
	assert(notifications == 1 && handler.exits == [0] && handler.reaps == 1);
}

@("ACP exit fans out even when disposable profile cleanup fails")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : rmdirRecurse;
	import std.path : buildPath;
	import std.string : indexOf;

	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler, AcpStartOptions.init, runHandshake: false);
	server.bindSession("worker");
	auto profile = TestDir("acp-cleanup");
	string failure;
	server.whenExited().then({ assert(false, "cleanup should fail"); },
		(Exception e) { failure = e.msg; }).ignoreResult();
	server.finishProcessExit(0, () => rmdirRecurse(buildPath(profile.path, "missing")));
	socketManager.loop();
	assert(server.state == AcpProcess.State.dead);
	assert(handler.endingCauses == [EndingCause.exited]);
	assert(handler.exits == [0] && handler.reaps == 1);
	assert(failure.indexOf("cleanup failed:") >= 0);
}

@("AcpProcess initialize -> authenticate -> ready handshake and event routing")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	AcpStartOptions opts;
	opts.authMethodId = "oauth-personal";
	opts.serverLabel = "Antigravity ACP";

	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler, opts, runHandshake: true);
	server.bindSession("sid-1");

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
	auto upd = handler.updates[0];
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
	scope (exit) conn.assertWriteComplete();
	AcpStartOptions opts;
	opts.authMethodId = "oauth-personal";
	opts.serverLabel = "Antigravity ACP";

	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler, opts, runHandshake: true);
	server.bindSession("sid-1");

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
	assert(promptRes.usage.get.inputTokens == 18579 && promptRes.usage.get.thoughtTokens == 157);
}

@("ACP dispatches an opening reply and buffered updates in receive order")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler);
	int[] order;
	handler.onUpdate = (const ref AcpSessionUpdate update) { order ~= update.used; };
	server.request("session/new", `{"cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
		assert(reply.kind == AcpReply.Kind.result && server.boundSessionId == "new");
		order ~= 0;
	});
	conn.feed(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"new","update":{"sessionUpdate":"usage_update","used":1}}}` ~ "\n"
		~ `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"new"}}` ~ "\n"
		~ `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"new","update":{"sessionUpdate":"usage_update","used":2}}}`);
	assert(order == [1, 0, 2]);
	socketManager.loop();
	assert(order == [1, 0, 2]);
}

@("ACP binds a load before replay and settles its reply before later frames")
unittest
{
	foreach (fail; [false, true])
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler);
		int[] order;
		handler.onUpdate = (const ref AcpSessionUpdate update) { order ~= update.used; };
		server.request("session/load", `{"sessionId":"loaded","cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == (fail ? AcpReply.Kind.error : AcpReply.Kind.result));
			assert(server.boundSessionId == (fail ? "" : "loaded"));
			order ~= 0;
		});
		assert(server.boundSessionId == "loaded");
		enum first = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"loaded","update":{"sessionUpdate":"usage_update","used":1}}}`;
		enum second = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"loaded","update":{"sessionUpdate":"usage_update","used":2}}}`;
		auto reply = fail ? `{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"cannot load"}}`
			: `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"loaded"}}`;
		conn.feed(first ~ "\n" ~ reply ~ (fail ? "" : "\n" ~ second));
		auto expected = fail ? [1, 0] : [1, 0, 2];
		assert(order == expected);
		assert(handler.unrouted.length == 0);
		socketManager.loop();
		assert(order == expected);
	}
}

@("ACP retires on malformed and unsupported frames")
unittest
{
	struct Case
	{
		string frame;
		int responseId;
		int errorCode;
	}
	foreach (test; [
		Case(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"usage_update"}}}`, 0, 0),
		Case(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":5}}`, 0, 0),
		Case(`{"jsonrpc":"2.0","id":2,"method":"session/request_permission","params":{"sessionId":5}}`, 2, -32603),
		Case(`{"jsonrpc":"2.0","id":3,"method":"fs/read_text_file","params":{"sessionId":5}}`, 3, -32603),
		Case("not JSON", 0, 0),
		Case("[]", 0, 0),
		Case(`{"jsonrpc":"2.0","id":44,"result":{}}`, 0, 0),
		Case(`{"jsonrpc":"2.0","id":"1","result":{}}`, 0, 0),
		Case(`{"jsonrpc":"2.0","id":8,"method":"unknown","params":{}}`, 8, -32601),
		Case(`{"jsonrpc":"2.0","id":9,"method":"terminal/create","params":{"sessionId":"X"}}`, 9, -32601),
	])
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		server.bindSession("X");
		conn.feed(test.frame);
		assert(handler.unrouted == [test.frame]);
		assert(server.inputClosed && handler.endingCauses == [EndingCause.lost]);

		if (test.responseId)
		{
			assert(conn.sent.length == 3);
			auto reply = jsonParse!JsonRpcResponse(conn.sent[0]);
			assert(reply.isError && reply.id.deserializeTo!int() == test.responseId);
			assert(reply.error.get.code == test.errorCode);
		}
		else
			assert(conn.sent.length == 2);

		auto cancel = jsonParse!JsonRpcRequest(conn.sent[$ - 2]);
		auto close = jsonParse!JsonRpcRequest(conn.sent[$ - 1]);
		assert(cancel.isNotification && cancel.method == "session/cancel");
		assert(!close.isNotification && close.method == "session/close");
		assert(cancel.params["sessionId"].deserializeTo!string() == "X");
		assert(close.params["sessionId"].deserializeTo!string() == "X");

		conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"usage_update","used":1}}}`);
		assert(handler.updates.length == 0 && handler.unrouted == [test.frame]);
		socketManager.loop();
		assert(handler.exits.length == 0 && handler.reaps == 0);
		server.confirmedExit(1);
		socketManager.loop();
		assert(handler.exits == [1] && handler.reaps == 1);
	}
}

@("ACP settles every pending request with lost before exit fanout")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler);
	int lost;
	foreach (method; ["first", "second"])
		server.request(method, "{}", (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.lost && handler.exits.length == 0);
			lost++;
		});
	server.finishProcessExit(1, null);
	assert(lost == 2 && handler.exits.length == 0);
	socketManager.loop();
	assert(lost == 2 && handler.exits == [1] && handler.reaps == 1);
}

@("ACP settles pending requests synchronously when a sole reply is malformed")
unittest
{
	foreach (frame; [
		`{"id":1,"result":{}}`,
		`{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-32000,"message":"invalid"}}`,
		`{"jsonrpc":"2.0","id":1}`,
		`{"jsonrpc":"2.0","id":1,"result":null}`,
		`{"jsonrpc":"2.0","id":1,"error":null}`,
	])
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler);
		int failures;
		foreach (method; ["first", "second"])
			server.request(method, "{}", (AcpReply reply) {
				assert(reply.kind == AcpReply.Kind.protocolError && reply.raw == frame);
				assert(cast(AcpProtocolFailure) reply.failure());
				failures++;
			});
		conn.feed(frame);
		assert(failures == 2 && handler.unrouted == [frame]);
		assert(conn.sent.length == 2);
		socketManager.loop();
		assert(failures == 2 && handler.exits == [1] && handler.reaps == 1);
	}
}

@("ACP binds a fork before replaying its opening frames and delivering its reply")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler);
	string[] observed;
	handler.onUpdate = (const ref AcpSessionUpdate update) {
		assert(server.boundSessionId == "forked");
		observed ~= update.sessionUpdate;
	};
	server.request("session/fork", "{}", (AcpReply reply) {
		assert(reply.kind == AcpReply.Kind.result && server.boundSessionId == "forked");
		observed ~= "reply";
	});
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"forked","update":{"sessionUpdate":"usage_update","used":42}}}`);
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"forked","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"forked output"}}}}`);
	assert(!handler.updates.length && !observed.length && server.boundSessionId.length == 0);

	conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"forked"}}`);
	assert(observed == ["usage_update", "agent_message_chunk", "reply"]);
	assert(handler.protocolFailureMessages.length == 0);
	server.shutdown();
	socketManager.loop();
}

@("ACP refuses a fork while opening or bound")
unittest
{
	import std.exception : assertThrown;

	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler);
	server.request("session/new", "{}", (AcpReply reply) { assert(reply.kind == AcpReply.Kind.result); });
	auto fork = () => server.request("session/fork", "{}", (AcpReply) { assert(false); });
	assertThrown(fork());
	assert(conn.sent.length == 1);

	conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"existing"}}`);
	assert(server.boundSessionId == "existing");
	assertThrown(fork());
	assert(conn.sent.length == 1);
	server.shutdown();
	socketManager.loop();
}

@("ACP leaves a failed fork unbound and permits the next open")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler);
	bool rejected;
	server.request("session/fork", "{}", (AcpReply reply) {
		assert(reply.kind == AcpReply.Kind.error && server.boundSessionId.length == 0);
		rejected = true;
	});
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"discarded","update":{"sessionUpdate":"usage_update","used":42}}}`);
	assert(handler.protocolFailureMessages.length == 0);
	conn.feed(`{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"unknown cut"}}`);
	assert(rejected && !server.protocolBroken && handler.updates.length == 0);
	assert(handler.protocolFailureMessages == ["Antigravity sent frames for a failed session/fork: unknown cut"]);

	bool opened;
	server.request("session/new", "{}", (AcpReply reply) {
		assert(reply.kind == AcpReply.Kind.result && server.boundSessionId == "fresh");
		opened = true;
	});
	conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fresh"}}`);
	assert(opened);
	server.shutdown();
	socketManager.loop();
}

@("ACP preserves the provisional load ID when the matching reply is malformed")
unittest
{
	foreach (frame; [
		`{"jsonrpc":"2.0","id":1,"error":null}`,
		`{"jsonrpc":"2.0","id":1,"error":{"message":"cannot load"}}`,
		`{"jsonrpc":"2.0","id":1,"error":{"code":-32000}}`,
		`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"different"}}`,
	])
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler);
		int failures;
		server.request("session/load", `{"sessionId":"loaded","cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.protocolError && server.boundSessionId == "loaded");
			failures++;
		});
		conn.feed(frame);
		assert(failures == 1 && server.boundSessionId == "loaded");
		assert(conn.sent.length == 3);
		foreach (i, method; ["session/cancel", "session/close"])
		{
			auto request = jsonParse!JsonRpcRequest(conn.sent[i + 1]);
			assert(request.method == method);
			assert(request.params["sessionId"].deserializeTo!string() == "loaded");
		}
		socketManager.loop();
		assert(failures == 1);
	}
}

@("ACP rejects an initialize result without the negotiated protocol version")
unittest
{
	foreach (frame; [
		`{"jsonrpc":"2.0","id":1,"result":{}}`,
		`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2}}`,
		`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"agy"}}}`,
	])
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		AcpStartOptions opts;
		opts.authMethodId = "oauth-personal";
		auto server = makeTestAcpProcess(conn, handler, opts, runHandshake: true, exitOnRetire: false);
		Exception[] errors;
		server.onReady({ assert(false, "should not become ready"); }, (Exception e) { errors ~= e; });

		conn.feed(frame);
		socketManager.loop();
		assert(errors.length == 1 && cast(AcpProtocolFailure) errors[0]);
		assert(handler.unrouted == [frame] && handler.startupErrors.length == 0 && handler.reaps == 0);
		assert(handler.endingCauses == [EndingCause.startupFailed]);
		assert(conn.sent.length == 1);

		server.confirmedExit(1);
		socketManager.loop();
		assert(errors.length == 1 && handler.startupErrors == [errors[0].msg] && handler.reaps == 1);
	}
}

@("ACP settles a malformed final reply while the reaped worker drains output")
unittest
{
	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
	server.bindSession("X");
	int failures;
	server.request("session/prompt", "{}", (AcpReply reply) {
		assert(reply.kind == AcpReply.Kind.protocolError && handler.exits.length == 0);
		failures++;
	});
	server.beginRetiring(AcpProcess.Retirement.transport, EndingCause.exited, "reaped");
	conn.feed(`{"id":1,"result":{}}`);
	assert(failures == 1 && conn.sent.length == 1);
	assert(handler.endingCauses == [EndingCause.exited]);
	server.confirmedExit(1);
	socketManager.loop();
	assert(failures == 1 && handler.exits == [1] && handler.reaps == 1);
}

version (linux)
@("ACP Kill releases a frozen worker that has already reaped")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard, TestDir;
	import std.file : mkdir, write;

	auto scratch = TestDir("acp-kill-held-reap");
	enum scopePath = "/run-test.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/cgroup.freeze", "0");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	auto release = scratch.path ~ "/release";
	auto launch = SpawnInvocation.wrappedForTest(null, ["sh", "-ec",
		`read request; while ! test -f "$1"; do sleep 0.02; done; exit 23`, "test", release]);
	auto handler = new TestAcpSessionHandler;
	auto worker = new AcpProcess(launch, null, null, "test-acp", handler);
	auto child = worker.process;
	auto cleanup = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("ACP Kill after held reap", {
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

@("ACP routes updates and permissions to attached sinks and retires on unknown sessions")
unittest
{
	import std.string : indexOf;

	auto conn = new FakeAcpConnection;
	scope (exit) conn.assertWriteComplete();
	auto handler = new TestAcpSessionHandler;
	auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
	server.bindSession("R");

	auto childSink = new TestAcpSessionSink;
	server.attachSession("C", childSink);

	// Attached session C update and permission go to C's sink, not the handler.
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"C","update":{"sessionUpdate":"usage_update","used":11}}}`);
	assert(childSink.updates.length == 1 && childSink.updates[0].used == 11);
	assert(handler.updates.length == 0);

	conn.feed(`{"jsonrpc":"2.0","id":10,"method":"session/request_permission","params":{"sessionId":"C","toolCall":{"toolCallId":"c1","title":"Child cmd","kind":"execute"},"options":[{"optionId":"sink-allow","kind":"allow_once"}]}}`);
	assert(childSink.permissionRequests.length == 1 && childSink.permissionRequests[0].toolCall.toolCallId == "c1");
	assert(handler.permissionRequests.length == 0);
	assert(conn.sent.length == 1);
	auto childResp = jsonParse!JsonRpcResponse(conn.sent[0]);
	assert(childResp.result.deserializeTo!AcpPermissionResult().outcome.optionId == "sink-allow");

	// Root session R update and permission go to the handler, not C's sink.
	conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"usage_update","used":22}}}`);
	assert(handler.updates.length == 1 && handler.updates[0].used == 22);
	assert(childSink.updates.length == 1);

	conn.feed(`{"jsonrpc":"2.0","id":11,"method":"session/request_permission","params":{"sessionId":"R","toolCall":{"toolCallId":"r1","title":"Root cmd","kind":"execute"},"options":[{"optionId":"allow-once","kind":"allow_once"}]}}`);
	assert(handler.permissionRequests.length == 1 && handler.permissionRequests[0].toolCall.toolCallId == "r1");
	assert(childSink.permissionRequests.length == 1);
	assert(conn.sent.length == 2);
	auto rootResp = jsonParse!JsonRpcResponse(conn.sent[1]);
	assert(rootResp.result.deserializeTo!AcpPermissionResult().outcome.optionId == "allow-once");

	// Unknown session X retires the process with an unrouted diagnostic listing attached ids,
	// and sends cancel + close for root R only.
	enum unknownFrame = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"usage_update","used":33}}}`;
	conn.feed(unknownFrame);
	assert(server.state == AcpProcess.State.retiring);
	assert(handler.unrouted == [unknownFrame]);
	assert(handler.protocolFailureMessages.length == 1);
	assert(handler.protocolFailureMessages[0].indexOf("while bound to R (attached: C)") >= 0);

	assert(conn.sent.length == 4);
	auto cancel = jsonParse!JsonRpcRequest(conn.sent[2]);
	auto close = jsonParse!JsonRpcRequest(conn.sent[3]);
	assert(cancel.isNotification && cancel.method == "session/cancel");
	assert(!close.isNotification && close.method == "session/close");
	assert(cancel.params["sessionId"].deserializeTo!string() == "R");
	assert(close.params["sessionId"].deserializeTo!string() == "R");

	server.confirmedExit(1);
	assert(server.attached_.length == 0);
	socketManager.loop();
	assert(server.state == AcpProcess.State.dead);
}

@("ACP enforces one outstanding session/load and validates attached load replies")
unittest
{
	import std.exception : assertThrown;

	// Serialization and allowed targets.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler);
		server.bindSession("R");
		server.attachSession("C1", new TestAcpSessionSink);
		server.attachSession("C2", new TestAcpSessionSink);
		assert(server.attachLoadIdle);

		// Unattached session load throws without writing.
		assertThrown(server.request("session/load", `{"sessionId":"U","cwd":"/work","mcpServers":[]}`, (AcpReply) {}));
		assert(conn.sent.length == 0);

		int c1Replies, c2Replies, rReplies;
		server.request("session/load", `{"sessionId":"C1","cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.result);
			c1Replies++;
			// Next load can be issued immediately from the reply callback.
			server.request("session/load", `{"sessionId":"C2","cwd":"/work","mcpServers":[]}`, (AcpReply reply2) {
				assert(reply2.kind == AcpReply.Kind.error);
				c2Replies++;
			});
		});
		assert(conn.sent.length == 1);

		// Second load while C1 is outstanding throws without writing.
		assert(!server.attachLoadIdle);
		assertThrown(server.request("session/load", `{"sessionId":"C2","cwd":"/work","mcpServers":[]}`, (AcpReply) {}));
		assertThrown(server.request("session/load", `{"sessionId":"R","cwd":"/work","mcpServers":[]}`, (AcpReply) {}));
		assert(conn.sent.length == 1);

		// Reply for C1 triggers C2 load.
		conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"C1"}}`);
		assert(c1Replies == 1 && conn.sent.length == 2);
		assert(!server.attachLoadIdle);
		auto c2Req = jsonParse!JsonRpcRequest(conn.sent[1]);
		assert(c2Req.method == "session/load" && c2Req.params["sessionId"].deserializeTo!string() == "C2");

		// Error reply for C2 clears the in-flight load so a root load can proceed.
		conn.feed(`{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"not found"}}`);
		assert(c2Replies == 1 && server.attachLoadIdle);
		server.request("session/load", `{"sessionId":"R","cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.result);
			rReplies++;
		});
		assert(conn.sent.length == 3);
		conn.feed(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"R"}}`);
		assert(rReplies == 1);
	}

	// Load reply whose sessionId differs from the requested attached id is a protocol failure.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		server.bindSession("R");
		server.attachSession("C", new TestAcpSessionSink);

		int failures;
		server.request("session/load", `{"sessionId":"C","cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.protocolError);
			assert(cast(AcpProtocolFailure) reply.failure());
			failures++;
		});
		assert(conn.sent.length == 1);

		// Replying with root R instead of requested attached id C must fail protocol
		// and name the requested id in the diagnostic.
		conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"R"}}`);
		assert(failures == 1 && server.state == AcpProcess.State.retiring);
		assert(handler.unrouted.length == 1);
		assert(handler.protocolFailureMessages.length == 1);
		import std.string : indexOf;
		assert(handler.protocolFailureMessages[0].indexOf("for session C with sessionId R") >= 0);
		assert(conn.sent.length == 3);
		auto cancel = jsonParse!JsonRpcRequest(conn.sent[1]);
		auto close = jsonParse!JsonRpcRequest(conn.sent[2]);
		assert(cancel.method == "session/cancel" && cancel.params["sessionId"].deserializeTo!string() == "R");
		assert(close.method == "session/close" && close.params["sessionId"].deserializeTo!string() == "R");
		server.confirmedExit(1);
		socketManager.loop();
	}
}

@("ACP attachSession and detachSession fail fast across opening, handshake, and retirement")
unittest
{
	import std.exception : assertThrown, collectException;
	import std.string : indexOf;

	void assertMessageContains(lazy void expr, string needle)
	{
		auto err = collectException(expr);
		assert(err !is null, "Expected exception containing: " ~ needle);
		assert(err.msg.indexOf(needle) >= 0, "Unexpected message: " ~ err.msg);
	}

	auto sink = new TestAcpSessionSink;

	// Before ACP handshake completes (even if root were bound).
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler, AcpStartOptions.init, runHandshake: true);
		server.bindSession("R");
		assertMessageContains(server.attachSession("C", sink), "before ACP handshake completes");
		assertMessageContains(server.detachSession("C"), "before ACP handshake completes");
	}

	// No root bound.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler);
		assertMessageContains(server.attachSession("C", sink), "before ACP root session is bound");
		assertMessageContains(server.detachSession("C"), "before ACP root session is bound");
	}

	// During session/new opening, including buffered opening-frame replay before reply callback.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		auto childSink = new TestAcpSessionSink;
		bool replyCallbackRan, attachRejected, detachRejected;
		handler.onUpdate = (const ref AcpSessionUpdate) {
			assert(!replyCallbackRan);
			auto attachErr = collectException(server.attachSession("early-child", childSink));
			attachRejected = attachErr !is null && attachErr.msg.indexOf("while ACP root session is opening") >= 0;
			auto detachErr = collectException(server.detachSession("early-child"));
			detachRejected = detachErr !is null && detachErr.msg.indexOf("while ACP root session is opening") >= 0;
		};
		server.request("session/new", `{"cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			if (reply.kind == AcpReply.Kind.result)
				replyCallbackRan = true;
		});
		assertMessageContains(server.attachSession("early-child", childSink), "while ACP root session is opening");
		assertMessageContains(server.detachSession("early-child"), "while ACP root session is opening");

		enum childUpdate = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"early-child","update":{"sessionUpdate":"usage_update","used":24}}}`;
		conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"usage_update","used":23}}}`);
		conn.feed(childUpdate);
		assert(handler.updates.length == 0 && childSink.updates.length == 0);

		conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"R"}}`);
		assert(attachRejected && detachRejected);
		assert(childSink.updates.length == 0);
		assert(server.protocolBroken && handler.unrouted == [childUpdate]);
		server.confirmedExit(1);
		socketManager.loop();
	}

	// During provisional session/load opening.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler);
		server.request("session/load", `{"sessionId":"R","cwd":"/work","mcpServers":[]}`, (AcpReply) {});
		assertMessageContains(server.attachSession("C", sink), "while ACP root session is opening");
		assertMessageContains(server.detachSession("C"), "while ACP root session is opening");
	}

	// During bound root overlay session/load after session/new, and allowed once it settles
	// (while attached-session loads do not block attach/detach).
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler);
		bool overlaySettled;
		server.request("session/new", `{"cwd":"/work","mcpServers":[]}`, (AcpReply reply) {
			assert(reply.kind == AcpReply.Kind.result && server.boundSessionId == "R");
			server.request("session/load", `{"sessionId":"R","cwd":"/work","mcpServers":[]}`, (AcpReply overlayReply) {
				assert(overlayReply.kind == AcpReply.Kind.result);
				overlaySettled = true;
				// Allowed once the root overlay load settles.
				server.attachSession("C1", new TestAcpSessionSink);
			});
		});
		conn.feed(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"R"}}`);
		assert(!overlaySettled && conn.sent.length == 2);
		assertMessageContains(server.attachSession("C1", sink), "while ACP root session is opening");
		assertMessageContains(server.detachSession("C1"), "while ACP root session is opening");

		conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"R"}}`);
		assert(overlaySettled && ("C1" in server.attached_) !is null);

		// Attached-session load must NOT block attaching or detaching other sessions.
		server.request("session/load", `{"sessionId":"C1","cwd":"/work","mcpServers":[]}`, (AcpReply) {});
		server.attachSession("C2", new TestAcpSessionSink);
		server.detachSession("C2");
		conn.feed(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"C1"}}`);

		// Bound root load while C1 is attached blocks detaching that already-attached id.
		server.request("session/load", `{"sessionId":"R","cwd":"/work","mcpServers":[]}`, (AcpReply) {});
		assertMessageContains(server.detachSession("C1"), "while ACP root session is opening");
		assert(("C1" in server.attached_) !is null);
		conn.feed(`{"jsonrpc":"2.0","id":4,"result":{"sessionId":"R"}}`);
	}

	// Bound root: root id, duplicates, unknown detach, detached traffic,
	// and retiring/post-exit with an actually-attached id.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		server.bindSession("R");

		assertThrown(server.attachSession("R", sink));
		assertThrown(server.attachSession("", sink));
		assertThrown(server.attachSession("C", null));
		assertMessageContains(server.detachSession("unknown"), "not attached");
		assertMessageContains(server.detachSession("R"), "not attached");

		server.attachSession("C", sink);
		assertThrown(server.attachSession("C", new TestAcpSessionSink));
		server.attachSession("C-keep", new TestAcpSessionSink);

		server.detachSession("C");
		assertMessageContains(server.detachSession("C"), "not attached");

		enum detachedFrame = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"C","update":{"sessionUpdate":"usage_update","used":1}}}`;
		conn.feed(detachedFrame);
		assert(sink.updates.length == 0 && handler.updates.length == 0);
		assert(!server.protocolBroken && handler.unrouted.length == 0);

		enum frame = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown","update":{"sessionUpdate":"usage_update","used":1}}}`;
		conn.feed(frame);
		assert(handler.unrouted == [frame]);
		assert(server.state == AcpProcess.State.retiring);
		assert(("C-keep" in server.attached_) !is null);

		// While retiring (with C-keep still attached) and after exit, attach/detach fail on the dead guard.
		assertMessageContains(server.attachSession("C2", sink), "retiring or dead");
		assertMessageContains(server.detachSession("C-keep"), "retiring or dead");
		assert(("C-keep" in server.attached_) !is null);
		server.confirmedExit(1);
		assert(server.attached_.length == 0);
		socketManager.loop();
		assert(server.state == AcpProcess.State.dead);
		assertMessageContains(server.attachSession("C2", sink), "retiring or dead");
		assertMessageContains(server.detachSession("C-keep"), "retiring or dead");
	}
}

@("ACP rejects session/close for non-root sessions and preserves root retirement cleanup")
unittest
{
	import std.exception : assertThrown;

	// Unbound worker rejects session/close without writing.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto server = makeTestAcpProcess(conn, new TestAcpSessionHandler);
		assertThrown(server.request("session/close", `{"sessionId":"R"}`, (AcpReply) {}));
		assert(conn.sent.length == 0);
	}

	// With C attached, session/close for C or an unknown id throws without writing,
	// and a subsequent malformed root update still writes cancel+close for R.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		server.bindSession("R");
		server.attachSession("C", new TestAcpSessionSink);

		assertThrown(server.request("session/close", `{"sessionId":"C"}`, (AcpReply) {}));
		assertThrown(server.request("session/close", `{"sessionId":"unknown"}`, (AcpReply) {}));
		assert(conn.sent.length == 0);

		conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{}}}`);
		assert(server.protocolBroken && handler.unrouted.length == 1);
		assert(conn.sent.length == 2);
		auto cancel = jsonParse!JsonRpcRequest(conn.sent[0]);
		auto close = jsonParse!JsonRpcRequest(conn.sent[1]);
		assert(cancel.isNotification && cancel.method == "session/cancel");
		assert(!close.isNotification && close.method == "session/close");
		assert(cancel.params["sessionId"].deserializeTo!string() == "R");
		assert(close.params["sessionId"].deserializeTo!string() == "R");

		server.confirmedExit(1);
		socketManager.loop();
	}

	// Root session/close is accepted and suppresses a duplicate close during retirement.
	{
		auto conn = new FakeAcpConnection;
		scope (exit) conn.assertWriteComplete();
		auto handler = new TestAcpSessionHandler;
		auto server = makeTestAcpProcess(conn, handler, exitOnRetire: false);
		server.bindSession("R");
		server.attachSession("C", new TestAcpSessionSink);

		server.request("session/close", `{"sessionId":"R"}`, (AcpReply) {});
		assert(conn.sent.length == 1);
		conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{}}}`);
		assert(server.protocolBroken && conn.sent.length == 1);

		server.confirmedExit(1);
		socketManager.loop();
	}
}
