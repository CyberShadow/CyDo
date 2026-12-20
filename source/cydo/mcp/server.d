/// MCP proxy server.
///
/// Runs as `cydo --mcp-server`. Handles the MCP JSON-RPC protocol
/// over stdio and proxies tool calls to the CyDo backend via a private local endpoint.
module cydo.mcp.server;

version (unittest) import cydo.foundation.testing : HangGuard, TestDir, hangTimeout;

import std.conv : to;
import std.exception : enforce;
import std.process : environment;
import std.logger : infof, tracef, warningf;

import core.time : Duration, seconds;

import ae.net.asockets : ConnectionAdapter, DisconnectType, IConnection, socketManager;
import ae.net.http.client : Connector, HttpClient;
import ae.net.jsonrpc.binding : jsonRpcDispatcher, RPCFlatten, RPCName, RPCNotification;
import ae.net.jsonrpc.codec : JsonRpcCodec;
version (Posix) import ae.net.jsonrpc.stdio : stdioLDJsonRpcConnection;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.sys.timing : setInterval, TimerTask;
import ae.utils.array : asBytes;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, toJson, jsonParse, JSONPartial;
import ae.utils.jsonrpc : JsonRpcErrorCode, JsonRpcException, JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, resolve;
import cydo.foundation.json : SerializedObject;

private alias SO = SerializedObject!(immutable char);

import cydo.foundation.platform.local_endpoint : localEndpointConnector;
version (unittest) import cydo.foundation.platform.local_endpoint : listenLocalEndpoint;
import cydo.foundation.version_info : cydoVersion;
import cydo.mcp.tools : CydoTools;

/// Entry point for MCP server mode.
void runMcpServer()
{
	auto versionText = cydoVersion();
	auto tid = environment.get("CYDO_TID", "0");
	auto socketPath = environment.get("CYDO_SOCKET", "");

	infof("CyDo MCP proxy starting (tid=%s, socket=%s)", tid, socketPath);

	version (Windows)
		auto conn = new WindowsMcpStdin;
	else version (Posix)
		auto conn = stdioLDJsonRpcConnection();
	auto codec = new JsonRpcCodec(new McpStdioConnection(conn));

	auto allowEmptyCallId = environment.get("CYDO_MCP_ALLOW_EMPTY_CALL_ID", "") == "1";
	auto impl = new McpServerImpl(socketPath, tid, versionText, (JsonRpcRequest request) {
		codec.sendNotification(request);
	}, allowEmptyCallId);
	codec.handleRequest = &impl.handleRequest;

	version (Windows)
		conn.run();
	else
		socketManager.loop();
	infof("CyDo MCP proxy exiting");
}


private:

/// MCP protocol version
enum MCP_PROTOCOL_VERSION = "2024-11-05";

/// MCP 2024-11-05 predates batch support.
final class McpStdioConnection : ConnectionAdapter
{
	this(IConnection connection) { super(connection); }

	override void onReadData(Data data)
	{
		import ae.utils.array : as;
		import cydo.foundation.json : JsonParser;
		import cydo.foundation.json : isProtocolArray;

		static struct RootKind
		{
			bool isArray;
			void handle(V)(V value) { isArray = isProtocolArray!V; }
		}

		bool batch;
		data.enter((scope const(ubyte)[] bytes) {
			auto parser = JsonParser(bytes.as!(const(char)[]), 0);
			RootKind root;
			try
			{
				parser.read(&root);
				parser.skipWhitespace();
				batch = parser.eof && root.isArray;
			}
			catch (Exception)
			{
				// Let the codec handle malformed messages.
			}
		});
		if (batch)
		{
			auto error = JsonRpcResponse.failure(SO(null), JsonRpcErrorCode.invalidRequest,
				"JSON-RPC batches are not supported");
			send(Data(error.toJson().asBytes));
			return;
		}
		super.onReadData(data);
	}
}

version (Windows)
final class WindowsMcpStdin : ConnectionAdapter
{
	import ae.net.sync : thisThread;
	import ae.net.asockets : ConnectionState;

	private bool closed;

	this()
	{
		import core.sys.windows.windows : FILE_TYPE_PIPE, GetFileType, GetStdHandle, STD_INPUT_HANDLE;

		enforce(GetFileType(GetStdHandle(STD_INPUT_HANDLE)) == FILE_TYPE_PIPE,
			"The Windows MCP relay requires piped stdin");
		super(thisThread);
	}

	override @property ConnectionState state()
	{
		return closed ? ConnectionState.disconnected : ConnectionState.connected;
	}

	override @property void handleReadData(ReadDataHandler value) { readDataHandler = value; }

	override void send(scope Data[] data, int priority)
	{
		import std.stdio : stdout;

		foreach (part; data)
			stdout.rawWrite(part.unsafeContents);
		stdout.writeln();
		stdout.flush();
	}

	override void disconnect(string reason, DisconnectType type)
	{
		closed = true;
		onDisconnect(reason, type);
	}

	void run()
	{
		import core.thread : Thread;
		import std.stdio : stdin;
		import std.string : chomp;

		auto anchor = thisThread;
		anchor.armPending();
		Exception readError;
		// Inherited pipe handles can be synchronous. Hand off one line at a time
		// through ae so dispatch stays on the loop while stdin can block.
		auto reader = new Thread({
			while (true)
			{
				string line;
				try
					line = stdin.readln();
				catch (Exception e)
					readError = e;

				bool finished;
				anchor.runWait({
					if (line is null)
						disconnect("stdin closed", DisconnectType.graceful);
					else
						onReadData(Data(line.chomp.asBytes));
					finished = closed;
					if (!finished)
						anchor.armPending();
				});
				if (finished)
					return;
			}
		}).start();
		socketManager.loop();
		reader.join();
		if (readError)
			throw readError;
	}
}

/// Build the final tools/list JSON by substituting placeholders.
string buildToolsListJson()
{
	import std.array : split;
	import cydo.mcp.binding : buildToolsListJson;

	auto includeStr = environment.get("CYDO_INCLUDE_TOOLS", "");
	string[] includeTools = includeStr.length > 0 ? includeStr.split(",") : null;

	auto placeholders = jsonParse!(string[string])(environment["CYDO_TOOL_PLACEHOLDERS"]);
	return buildToolsListJson!CydoTools(placeholders, includeTools);
}

interface McpProtocol
{
	@RPCName("initialize")
	Promise!InitializeResult initialize();

	@RPCNotification
	@RPCName("notifications/initialized")
	Promise!void notificationsInitialized();

	@RPCName("tools/list")
	Promise!SO toolsList();

	@RPCNotification
	@RPCName("notifications/cancelled")
	Promise!void notificationsCancelled(CancelledParams params);

	@RPCName("resources/list")
	Promise!SO resourcesList();

	@RPCName("resources/templates/list")
	Promise!SO resourcesTemplatesList();

	@RPCName("prompts/list")
	Promise!SO promptsList();
}

final class InFlightCall
{
	Connector connector;
	HttpClient client;
	ProgressKeepalive keepalive;
}

class McpServerImpl : McpProtocol
{
	private string socketPath;
	private string tid;
	private string versionText;
	private InFlightCall[string] inFlight;
	private void delegate(JsonRpcRequest request) sendNotification;
	private bool allowEmptyCallId;

	this(string socketPath, string tid, string versionText,
		void delegate(JsonRpcRequest request) sendNotification,
		bool allowEmptyCallId = false)
	{
		this.socketPath = socketPath;
		this.tid = tid;
		this.versionText = versionText;
		this.sendNotification = sendNotification;
		this.allowEmptyCallId = allowEmptyCallId;
	}

	Promise!InitializeResult initialize()
	{
		return resolve(InitializeResult(MCP_PROTOCOL_VERSION, ServerInfo("cydo", versionText)));
	}

	Promise!void notificationsInitialized()
	{
		return resolve();
	}

	Promise!SO toolsList()
	{
		return resolve(buildToolsListJson().jsonParse!SO);
	}

	Promise!JsonRpcResponse handleRequest(JsonRpcRequest request)
	{
		if (request.method != "tools/call")
			return jsonRpcDispatcher!McpProtocol(this).dispatch(request);

		ToolsCallParams params;
		try
			params = request.params.deserializeTo!ToolsCallParams;
		catch (Exception e)
			return resolve(JsonRpcResponse.failure(request.id, JsonRpcErrorCode.invalidParams, e.msg));

		try
			return toolsCall(request.id, params)
				.then((SO result) => JsonRpcResponse.success(request.id, result))
				.except((Exception e) {
					if (auto rpcError = cast(JsonRpcException) e)
						return JsonRpcResponse.failure(request.id, rpcError.error);
					return JsonRpcResponse.failure(request.id, JsonRpcErrorCode.internalError, e.msg);
				});
		catch (Exception e)
			return resolve(JsonRpcResponse.failure(request.id, JsonRpcErrorCode.internalError, e.msg));
	}

	Promise!void notificationsCancelled(CancelledParams params)
	{
		// The Pi bridge relies on an honoured cancel sending no response.
		// A cancel that arrives after completion cannot retract the reply.
		auto id = params.requestId.toJson();
		if (auto entry = id in inFlight)
		{
			auto call = *entry;
			finishCall(id, call);
			// An ordinary disconnect makes HttpClient reconnect for a queued request.
			call.connector.getConnection().disconnect("MCP call cancelled", DisconnectType.error);
		}
		return resolve();
	}

	private void finishCall(string id, InFlightCall call)
	{
		if (!inFlight.remove(id))
			return;
		call.client.handleResponse = null;
		if (call.keepalive)
			call.keepalive.cancel();
	}

	Promise!SO toolsCall(SO requestId, ToolsCallParams params)
	{
		auto promise = new Promise!SO;

		string itemId;
		foreach (candidate; [params.meta.claudeToolUseId, params.meta.callId, params.meta.copilotToolCallId])
		{
			if (!candidate.length)
				continue;
			enforce(!itemId.length || itemId == candidate, "Conflicting tool-call IDs in MCP metadata");
			itemId = candidate;
		}
		if (!itemId.length && !allowEmptyCallId)
		{
			promise.reject(new JsonRpcException(JsonRpcErrorCode.invalidParams,
				"Missing tool-call ID in _meta: expected claudecode/toolUseId, callId, or com.github.copilot/toolCallId"));
			return promise;
		}

		auto backendRequest = BackendToolCall(tid, params.name, itemId, JSONFragment(params.arguments.toJson()));
		auto bodyJson = toJson(backendRequest);

		tracef("MCP proxy: tools/call %s → backend", params.name);

		import ae.net.http.common : HttpRequest, HttpResponse;
		auto httpReq = new HttpRequest;
		httpReq.resource = "/mcp/call";
		httpReq.method = "POST";
		httpReq.headers["Content-Type"] = "application/json";
		httpReq.headers["Host"] = "localhost";
		httpReq.headers["Accept-Encoding"] = "identity"; // prevent server from compressing; client doesn't decompress
		httpReq.data = DataVec(Data(bodyJson.asBytes));

		auto id = requestId.toJson();
		auto call = new InFlightCall;
		call.connector = localEndpointConnector(socketPath);
		call.client = new HttpClient(Duration.zero, call.connector);
		inFlight[id] = call;
		scope (failure) finishCall(id, call);
		if (params.meta.progressToken)
			call.keepalive = startProgressKeepalive(params.meta.progressToken);
		call.client.handleResponse = (HttpResponse response, string disconnectReason) {
			finishCall(id, call);

			if (response is null)
			{
				promise.reject(new Exception("Harness connection failed: " ~ disconnectReason));
				return;
			}
			try
			{
				import ae.sys.dataset : joinData;
				auto responseText = cast(string) response.data[].joinData().toGC();
				if (response.status / 100 != 2)
				{
					warningf("MCP proxy: backend returned HTTP %d", response.status);
					promise.reject(new Exception("Harness returned HTTP " ~ to!string(response.status)));
					return;
				}
				promise.fulfill(responseText.jsonParse!SO);
			}
			catch (Exception e)
				promise.reject(new Exception("Failed to parse harness response: " ~ e.msg));
		};
		call.client.request(httpReq);

		return promise;
	}

	private ProgressKeepalive startProgressKeepalive(SO progressToken)
	{
		auto keepalive = new ProgressKeepalive(progressToken, sendNotification);
		keepalive.start(60.seconds);
		return keepalive;
	}

	Promise!SO resourcesList()
	{
		return resolve(`{"resources":[]}`.jsonParse!SO);
	}

	Promise!SO resourcesTemplatesList()
	{
		return resolve(`{"resourceTemplates":[]}`.jsonParse!SO);
	}

	Promise!SO promptsList()
	{
		return resolve(`{"prompts":[]}`.jsonParse!SO);
	}
}

// ---- JSON structures ----

@RPCFlatten @JSONPartial
struct CancelledParams
{
	SO requestId;
}

@RPCFlatten @JSONPartial
struct ToolsCallParams
{
	string name;
	SO arguments;
	@JSONName("_meta") @JSONOptional ToolsCallMeta meta;
}

@JSONPartial
struct ToolsCallMeta
{
	@JSONOptional SO progressToken;
	@JSONName("claudecode/toolUseId") @JSONOptional string claudeToolUseId;
	@JSONName("com.github.copilot/toolCallId") @JSONOptional string copilotToolCallId;
	@JSONOptional string callId;
}

private JsonRpcRequest buildProgressNotification(SO progressToken, int progress)
{
	JsonRpcRequest request;
	request.method = "notifications/progress";
	request.params = toJson(ProgressNotificationParams(progressToken, progress)).jsonParse!SO;
	return request;
}

private struct ProgressNotificationParams
{
	SO progressToken;
	int progress;
}

private final class ProgressKeepalive
{
	private SO progressToken;
	private void delegate(JsonRpcRequest request) sendNotification;
	private int progress;
	TimerTask timer;

	this(SO progressToken, void delegate(JsonRpcRequest request) sendNotification)
	{
		this.progressToken = progressToken;
		this.sendNotification = sendNotification;
	}

	void start(Duration interval)
	{
		timer = setInterval({ tick(); }, interval);
	}

	void tick()
	{
		if (timer is null || !timer.isWaiting())
			return;
		sendNotification(buildProgressNotification(progressToken, ++progress));
	}

	void cancel()
	{
		if (timer !is null && timer.isWaiting())
			timer.cancel();
	}
}

unittest
{
	import std.algorithm.searching : startsWith;

	import ae.net.asockets : ConnectionState;
	import ae.sys.dataset : joinData;

	static class TestConnection : IConnection
	{
		ReadDataHandler receive;
		string[] sent;
		string[] disconnectReasons;

		@property ConnectionState state() { return ConnectionState.connected; }

		void send(scope Data[] data, int priority)
		{
			sent ~= cast(string) data.joinData().toGC();
		}
		alias send = IConnection.send;

		void disconnect(string reason = defaultDisconnectReason,
			DisconnectType type = DisconnectType.requested)
		{
			disconnectReasons ~= reason;
		}
		@property void handleConnect(ConnectHandler value) {}
		@property void handleReadData(ReadDataHandler value) { receive = value; }
		@property void handleDisconnect(DisconnectHandler value) {}
		@property void handleBufferFlushed(BufferFlushedHandler value) {}
	}

	auto connection = new TestConnection;
	auto codec = new JsonRpcCodec(new McpStdioConnection(connection));
	string[] dispatched;
	codec.handleRequest = (JsonRpcRequest request) {
		dispatched ~= request.method;
		return resolve(JsonRpcResponse.success(request.id, "pong"));
	};

	connection.receive(Data((" \t" ~
		`[{"jsonrpc":"2.0","method":"ping","id":1},{"jsonrpc":"2.0","method":"notify"}]`).asBytes));
	assert(dispatched.length == 0, "batch requests reached the dispatcher");
	assert(connection.sent.length == 1, "expected a single response to the batch");
	auto error = connection.sent[0].jsonParse!JsonRpcResponse;
	assert(error.isError && error.error.get.code == JsonRpcErrorCode.invalidRequest);
	assert(error.id.toJson() == "null");

	connection.receive(Data(`{"jsonrpc":"2.0","method":"ping","id":2}`.asBytes));
	socketManager.loop();
	assert(dispatched == ["ping"]);
	assert(connection.sent.length == 2);
	auto response = connection.sent[1].jsonParse!JsonRpcResponse;
	assert(!response.isError && response.id.toJson() == "2");
	assert(response.result.toJson() == `"pong"`);

	assert(connection.disconnectReasons.length == 0);

	foreach (line; [" \t[", `[] {}`])
	{
		auto malformedConnection = new TestConnection;
		auto malformedCodec = new JsonRpcCodec(new McpStdioConnection(malformedConnection));
		malformedCodec.handleRequest = codec.handleRequest;

		malformedConnection.receive(Data(line.asBytes));
		socketManager.loop();
		assert(malformedConnection.disconnectReasons.length == 1, line);
		assert(malformedConnection.disconnectReasons[0].startsWith("Malformed message: "), line);
		assert(malformedConnection.sent.length == 0, line);
		assert(dispatched == ["ping"], line);
	}
}

unittest
{
	auto claudeParams = `{"name":"Task","arguments":{},"_meta":{"claudecode/toolUseId":"toolu_x","progressToken":1}}`
		.jsonParse!ToolsCallParams;
	auto codexParams = `{"name":"Task","arguments":{},"_meta":{"callId":"call_y","itemId":"fc_unrelated","progressToken":42,"x-codex-turn-metadata":{}}}`
		.jsonParse!ToolsCallParams;
	auto copilotParams = `{"name":"Bash","arguments":{},"_meta":{"com.github.copilot/toolCallId":"call_z","progressToken":1}}`
		.jsonParse!ToolsCallParams;
	auto noTokenParams = `{"name":"Task","arguments":{}}`.jsonParse!ToolsCallParams;
	assert(claudeParams.meta.claudeToolUseId == "toolu_x");
	assert(toJson(claudeParams.meta.progressToken) == "1");
	assert(codexParams.meta.callId == "call_y");
	assert(toJson(codexParams.meta.progressToken) == "42");
	assert(copilotParams.meta.copilotToolCallId == "call_z");
	assert(!noTokenParams.meta.progressToken);

	auto stringToken = buildProgressNotification(`"token"`.jsonParse!SO, 1);
	auto integerToken = buildProgressNotification(`42`.jsonParse!SO, 2);

	assert(toJson(stringToken) ==
		`{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"token","progress":1}}`);
	assert(toJson(integerToken) ==
		`{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":42,"progress":2}}`);

	JsonRpcRequest[] notifications;
	auto first = new ProgressKeepalive(`"first"`.jsonParse!SO, (JsonRpcRequest request) {
		notifications ~= request;
	});
	auto second = new ProgressKeepalive(`2`.jsonParse!SO, (JsonRpcRequest request) {
		notifications ~= request;
	});
	first.start(60.seconds);
	second.start(60.seconds);
	assert(first.timer.isWaiting());
	assert(second.timer.isWaiting());
	first.tick();
	second.tick();
	first.tick();
	first.cancel();
	assert(!first.timer.isWaiting());
	assert(second.timer.isWaiting());
	first.tick();
	second.cancel();
	assert(!second.timer.isWaiting());
	second.tick();
	assert(toJson(notifications) ==
		`[{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"first","progress":1}},{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":2,"progress":1}},{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"first","progress":2}}]`);
}

unittest
{
	auto proxy = new McpServerImpl("/unused", "17", "0.0.42", (JsonRpcRequest) {
		assert(false, "unexpected notification during initialize");
	});
	InitializeResult result;
	proxy.initialize().then((InitializeResult value) { result = value; }).ignoreResult();
	socketManager.loop();

	assert(result.serverInfo.version_ == "0.0.42");
}

unittest
{
	import std.algorithm.searching : canFind;

	auto proxy = new McpServerImpl("/unused", "17", "0.0.42", (JsonRpcRequest) {
		assert(false, "unexpected progress notification");
	});
	auto request = `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Ask","arguments":{},"_meta":{"itemId":"fc_unrelated"}}}`
		.jsonParse!JsonRpcRequest;
	JsonRpcResponse response;
	proxy.handleRequest(request).then((JsonRpcResponse value) { response = value; }).ignoreResult();
	assert(proxy.inFlight.length == 0, "call with missing metadata reached backend forwarding");
	socketManager.loop();

	assert(response.id.toJson() == "7");
	assert(response.isError);
	auto error = response.error.get;
	assert(error.code == JsonRpcErrorCode.invalidParams);
	assert(error.message.canFind("_meta") && error.message.canFind("claudecode/toolUseId")
		&& error.message.canFind("callId")
		&& error.message.canFind("com.github.copilot/toolCallId"), error.message);
}

unittest
{
	import std.algorithm.searching : canFind;

	auto proxy = new McpServerImpl("/unused", "17", "0.0.42", (JsonRpcRequest) {
		assert(false, "unexpected progress notification");
	});
	auto request = `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Ask","arguments":{},"_meta":{"com.github.copilot/toolCallId":"copilot_call","callId":"codex_call"}}}`
		.jsonParse!JsonRpcRequest;
	JsonRpcResponse response;
	proxy.handleRequest(request).then((JsonRpcResponse value) { response = value; }).ignoreResult();
	assert(proxy.inFlight.length == 0, "call with conflicting metadata reached backend forwarding");
	socketManager.loop();

	assert(response.id.toJson() == "7");
	assert(response.isError);
	auto error = response.error.get;
	assert(error.message.canFind("Conflicting tool-call IDs"), error.message);
}

unittest
{
	import std.path : buildPath;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.responseex : HttpResponseEx;
	import ae.net.http.server : Acceptor, HttpServer, HttpServerConnection;
	import ae.sys.dataset : joinData;

	auto scratch = TestDir("m");
	auto endpoint = listenLocalEndpoint(scratch.path, "s",
		(Acceptor acceptor) => new HttpServer(acceptor, hangTimeout));
	assert(endpoint.address == buildPath(scratch.path, "s"));
	auto backend = endpoint.server;
	auto guard = HangGuard("Copilot tools/call response", { backend.close(); });
	scope (exit) guard.cancel();
	enum result = `{"content":[{"type":"text","text":"tool output"}]}`;
	BackendToolCall[] forwarded;
	backend.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		assert(request.resource == "/mcp/call");
		auto body = cast(string) request.data[].joinData().toGC();
		forwarded ~= body.jsonParse!BackendToolCall;
		conn.sendResponse((new HttpResponseEx).serveData(result));
	};

	auto proxy = new McpServerImpl(endpoint.address, "17", "0.0.42", (JsonRpcRequest) {
		assert(false, "unexpected progress notification");
	});
	auto request = `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Ask","arguments":{},"_meta":{"com.github.copilot/toolCallId":"copilot_call"}}}`
		.jsonParse!JsonRpcRequest;
	JsonRpcResponse response;
	proxy.handleRequest(request).then((JsonRpcResponse value) {
		response = value;
		guard.cancel();
		backend.close();
	}).ignoreResult();
	socketManager.loop();

	guard.assertNotFired();
	assert(response.id.toJson() == "7");
	assert(!response.isError);
	assert(response.result.toJson() == result);
	assert(forwarded.length == 1);
	assert(forwarded[0].item_id == "copilot_call", forwarded[0].item_id);
}

unittest
{
	import std.array : array, replicate;
	import ae.sys.timing : mainTimer;

	auto proxy = new McpServerImpl("/" ~ "x".replicate(256), "17", "0.0.42", (JsonRpcRequest) {
		assert(false, "unexpected progress notification");
	});
	auto request = `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Ask","arguments":{},"_meta":{"callId":"call_sync_failure","progressToken":42}}}`
		.jsonParse!JsonRpcRequest;

	auto pendingTimers = mainTimer.pendingTasks().array;
	auto result = proxy.handleRequest(request);
	assert(proxy.inFlight.length == 0, "synchronous failure left a call in flight");
	assert(mainTimer.pendingTasks().array == pendingTimers, "synchronous failure leaked a timer");

	JsonRpcResponse response;
	result.then((JsonRpcResponse value) { response = value; }).ignoreResult();
	socketManager.loop();

	assert(response.id.toJson() == "7");
	assert(response.isError && response.error.get.code == JsonRpcErrorCode.internalError);
}

unittest
{
	import core.time : msecs;
	import std.path : buildPath;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.responseex : HttpResponseEx;
	import ae.net.http.server : Acceptor, HttpServer, HttpServerConnection;
	import ae.sys.timing : setTimeout;

	auto scratch = TestDir("m");
	auto endpoint = listenLocalEndpoint(scratch.path, "s",
		(Acceptor acceptor) => new HttpServer(acceptor, hangTimeout));
	assert(endpoint.address == buildPath(scratch.path, "s"));
	auto backend = endpoint.server;
	JsonRpcRequest[] progressNotifications;
	auto proxy = new McpServerImpl(endpoint.address, "17", "0.0.42", (JsonRpcRequest notification) {
		progressNotifications ~= notification;
	});

	void cancel(int id)
	{
		JsonRpcRequest notification;
		notification.method = "notifications/cancelled";
		notification.params = toJson(CancelledParams(SO(id))).jsonParse!SO;
		proxy.handleRequest(notification).ignoreResult();
	}

	enum result = `{"content":[{"type":"text","text":"tool output"}]}`;
	JsonRpcRequest call(int id, string params)
	{
		JsonRpcRequest request;
		request.method = "tools/call";
		request.id = SO(id);
		request.params = params.jsonParse!SO;
		return request;
	}

	auto guard = HangGuard("call 7 disconnect observed and call 8 response", {
		cancel(7);
		cancel(8);
		backend.close();
	});
	scope (exit) guard.cancel();
	JsonRpcResponse[] responses;
	void recordResponse(JsonRpcResponse response)
	{
		if (guard.fired)
			return;
		responses ~= response;
		guard.cancel();
		backend.close();
	}

	bool backendSawDisconnect;
	int backendRequests;
	backend.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		import ae.sys.dataset : joinData;
		assert(request.resource == "/mcp/call");
		auto body = cast(string) request.data[].joinData().toGC();
		auto forwarded = body.jsonParse!BackendToolCall;
		assert(forwarded.tool == "Ask");
		backendRequests++;
		if (backendRequests == 2)
		{
			assert(forwarded.item_id == "call_y", forwarded.item_id);
			conn.sendResponse((new HttpResponseEx).serveData(result));
			return;
		}
		assert(backendRequests == 1);
		assert(forwarded.item_id == "toolu_x", forwarded.item_id);

		auto keepalive = proxy.inFlight["7"].keepalive;
		assert(keepalive.timer.isWaiting());
		cancel(999);
		assert(keepalive.timer.isWaiting());

		void awaitDisconnect()
		{
			if (guard.fired)
				return;
			if (conn.connected)
			{
				setTimeout(&awaitDisconnect, 1.msecs);
				return;
			}
			backendSawDisconnect = true;
			assert(!keepalive.timer.isWaiting());
			proxy.handleRequest(call(8,
				`{"name":"Ask","arguments":{},"_meta":{"callId":"call_y","itemId":"fc_unrelated","progressToken":42}}`))
				.then(&recordResponse).ignoreResult();
		}

		// Check that the backend stays connected after the unknown cancellation.
		setTimeout({
			if (guard.fired)
				return;
			assert(conn.connected);
			cancel(7);
			awaitDisconnect();
		}, 1.msecs);
	};

	proxy.handleRequest(call(6,
		`{"name":"Read","arguments":{},"_meta":{"callId":"call_unsent","progressToken":42}}`))
		.then((JsonRpcResponse) {
			assert(false, "call cancelled before sending produced a JSON-RPC response");
		}).ignoreResult();
	auto unsent = proxy.inFlight["6"];
	cancel(6);
	assert("6" !in proxy.inFlight);
	assert(!unsent.keepalive.timer.isWaiting());
	assert(unsent.client.handleResponse is null);

	proxy.handleRequest(call(7,
		`{"name":"Ask","arguments":{},"_meta":{"claudecode/toolUseId":"toolu_x","progressToken":1}}`))
		.then((JsonRpcResponse) {
			assert(false, "cancelled call produced a JSON-RPC response");
		}).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(backendSawDisconnect);
	assert(backendRequests == 2);
	assert(responses.length == 1);
	assert(responses[0].id.toJson() == "8");
	assert(!responses[0].isError);
	assert(responses[0].result.toJson() == result);
	foreach (notification; progressNotifications)
	{
		assert(notification.method == "notifications/progress");
		auto progress = notification.params.deserializeTo!ProgressNotificationParams;
		auto token = progress.progressToken.toJson();
		assert(token == "1" || token == "42");
		assert(progress.progress > 0);
	}
}

@("McpServerImpl rejects empty _meta call ID by default and allows when opted in")
unittest
{
	import ae.net.asockets : socketManager;

	auto strict = new McpServerImpl("/nonexistent.sock", "1", "test", (JsonRpcRequest) {}, false);
	bool strictRejected;
	strict.toolsCall(SO(1), jsonParse!ToolsCallParams(`{"name":"Task","arguments":{}}`))
		.then((SO) {}, (Exception e) {
			if (auto rpc = cast(JsonRpcException) e)
				strictRejected = rpc.error.code == JsonRpcErrorCode.invalidParams;
		}).ignoreResult();
	socketManager.loop();
	assert(strictRejected);

	auto lenient = new McpServerImpl("/nonexistent.sock", "1", "test", (JsonRpcRequest) {}, true);
	bool lenientRejected, lenientInvalidParams;
	lenient.toolsCall(SO(2), jsonParse!ToolsCallParams(`{"name":"Task","arguments":{}}`))
		.then((SO) {}, (Exception e) {
			lenientRejected = true;
			if (auto rpc = cast(JsonRpcException) e)
				lenientInvalidParams = rpc.error.code == JsonRpcErrorCode.invalidParams;
		}).ignoreResult();
	socketManager.loop();
	assert(lenientRejected && !lenientInvalidParams);
}

package(cydo) struct BackendToolCall
{
	string tid;
	string tool;
	string item_id;
	JSONFragment args;
}

struct ServerInfo
{
	import cydo.foundation.json : JSONName;
	string name;
	@JSONName("version") string version_;
}

struct InitializeResult
{
	string protocolVersion;
	ServerInfo serverInfo;
	ServerCapabilities capabilities;
}

struct ServerCapabilities
{
	ToolsCapability tools;
}

struct ToolsCapability {}
