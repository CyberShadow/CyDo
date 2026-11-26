module cydo.web.transport;

import std.conv : ConvException, to;
import core.stdc.limits : NAME_MAX, PATH_MAX;
import std.algorithm : any, canFind, splitter;
import std.file : attrIsDir, attrIsFile, exists, remove;
import std.logger : infof, warningf;
import std.path : buildPath;
import std.string : startsWith;
import std.typecons : Nullable;

import ae.net.asockets : ConnectionAdapter, DisconnectType, IConnection, onNextTick, socketManager;
import ae.net.http.common : HttpRequest, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServer, HttpServerConnection, HttpsServer;
import ae.net.http.websocket : WebSocketAdapter, accept;
import ae.sys.data : Data;
import ae.sys.dataset : joinData;
import ae.utils.json : JSONFragment, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise;

import cydo.foundation.platform.path : existingPathAttributes;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.mcp.payloads : McpContentItem, McpContentResult;
import cydo.runtime.launch.sandbox : runtimeDir;
import cydo.web.auth_http : AuthGate;
import cydo.web.request_policy : OriginRule, checkRequestPolicy;

version (unittest) import cydo.auth.credential : PasswordCredential;
version (unittest) import cydo.domain.storage.persistence : Persistence;
version (unittest) import core.exception : AssertError;
version (unittest) import core.time : msecs, seconds;
version (unittest) import std.file : exists, remove, tempDir;
version (unittest) import std.format : format;
version (unittest) import std.process : thisProcessID;
version (unittest) import std.socket : AddressFamily, AddressInfo, ProtocolType,
	SocketType, UnixAddress;
version (unittest) import ae.net.asockets : SocketConnection;
version (unittest) import ae.net.http.client : HttpClient, UnixConnector;
version (unittest) import ae.net.http.common : HttpResponse;
version (unittest) import ae.sys.timing : setTimeout;
version (unittest) import ae.sys.dataset : DataVec;
version (unittest) import ae.utils.array : asBytes;

package(cydo):

private enum webSocketResource = "/ws";

enum RawSourceLookupStatus
{
	ok,
	taskNotFound,
	seqOutOfRange,
	historyNotLoaded,
}

struct RawSourceLookupResult
{
	RawSourceLookupStatus status = RawSourceLookupStatus.ok;
	string raw;
}

enum LiveFileLookupStatus
{
	ok,
	taskNotFound,
	unavailable,
}

struct LiveFileLookupResult
{
	LiveFileLookupStatus status;
	string mediaType;
	immutable(ubyte)[] bytes;
	string reason;
}

struct WebSocketCallbacks
{
	void delegate(WebSocketAdapter ws) onAccepted;
	void delegate(WebSocketAdapter ws, string text) onMessage;
	void delegate(WebSocketAdapter ws, string reason, DisconnectType type) onDisconnected;
}

struct McpCallbacks
{
	Promise!McpResult delegate(string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) dispatchTool;
	bool delegate(string tid) interruptForPendingContinuation;
	void delegate(string tid, McpResult result) onDeliveryFailed;
	void delegate(string tid, McpResult result) onDelivered;
}

alias RawSourceReady = void delegate(RawSourceLookupResult);
alias LiveFileReady = void delegate(LiveFileLookupResult);

private final class McpConnection : ConnectionAdapter
{
	void delegate() onPendingCallDisconnect;

	this(IConnection transport) { super(transport); }

	override void onDisconnect(string reason, DisconnectType type)
	{
		super.onDisconnect(reason, type);
		if (onPendingCallDisconnect)
			onPendingCallDisconnect();
	}
}

private final class McpHttpServer : HttpServer
{
	override IConnection adaptConnection(IConnection transport)
	{
		return new McpConnection(transport);
	}
}

class TransportAdapter
{
	private static immutable pwaPublicFiles = [
		"manifest.json",
		"icon-192.png",
		"icon-512.png",
		"apple-touch-icon.png",
		"favicon.svg",
		"logo-banner.svg",
		"login.css",
	];

	private HttpServer server_;
	private HttpServer mcpServer_;
	private string mcpSocketPath_;
	private string webDistDir_;
	private AuthGate auth_;
	private bool tls_;
	private WebSocketCallbacks websocketCallbacks_;
	private void delegate(int tid, size_t seq, RawSourceReady ready) rawSourceLookup_;
	private void delegate(int tid, string path, LiveFileReady ready) liveFileLookup_;
	private McpCallbacks mcpCallbacks_;

	this(
		string webDistDir,
		WebSocketCallbacks websocketCallbacks,
		void delegate(int tid, size_t seq, RawSourceReady ready) rawSourceLookup,
		void delegate(int tid, string path, LiveFileReady ready) liveFileLookup,
		McpCallbacks mcpCallbacks,
		AuthGate auth,
	)
	{
		webDistDir_ = webDistDir;
		websocketCallbacks_ = websocketCallbacks;
		rawSourceLookup_ = rawSourceLookup;
		liveFileLookup_ = liveFileLookup;
		mcpCallbacks_ = mcpCallbacks;
		auth_ = auth;
	}

	void startHttpServer(string sslCert, string sslKey)
	{
		tls_ = !!(sslCert || sslKey);
		if (tls_)
		{
			auto https = new HttpsServer();
			https.ctx.setCertificate(sslCert);
			https.ctx.setPrivateKey(sslKey);
			server_ = https;
		}
		else
			server_ = new HttpServer();

		server_.handleRequest = &handleRequest;
		auth_.startSweep();
	}

	void startMcpSocket()
	{
		mcpSocketPath_ = buildPath(runtimeDir(), "mcp.sock");

		if (exists(mcpSocketPath_))
			remove(mcpSocketPath_);

		mcpServer_ = new McpHttpServer();
		mcpServer_.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			if (request.resource == "/mcp/call" && request.method == "POST")
				handleMcpCall(request, conn);
			else
			{
				auto response = new HttpResponseEx();
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response);
			}
		};

		import std.socket : AddressFamily, AddressInfo, ProtocolType, SocketType, UnixAddress;

		auto addr = new UnixAddress(mcpSocketPath_);
		mcpServer_.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType) 0, addr, mcpSocketPath_)]);
		infof("MCP socket listening on %s", mcpSocketPath_);
	}

	@property bool tls() const
	{
		return tls_;
	}

	@property HttpServer server()
	{
		return server_;
	}

	@property HttpServer mcpServer()
	{
		return mcpServer_;
	}

	@property string mcpSocketPath() const
	{
		return mcpSocketPath_;
	}

	void sweepAuthSessions()
	{
		auth_.sweepSessions();
	}

	void stopAuthSweep()
	{
		auth_.stopSweep();
	}

	private void handleRequest(HttpRequest request, HttpServerConnection conn)
	{
		auto originRule = OriginRule.none;
		if (request.method == "GET" && request.path == webSocketResource)
			originRule = OriginRule.matchIfPresent;
		else if (request.method != "GET" && request.method != "HEAD")
			originRule = OriginRule.required;
		auto rejection = checkRequestPolicy(request.headers.getAll("Host"),
			request.headers.getAll("Origin"), originRule,
			auth_.enabled, request.resource, request.method);
		if (!rejection.isNull)
		{
			warningf("%s", rejection.get.logMessage);
			auto response = new HttpResponseEx();
			response.setStatus(rejection.get.status);
			conn.sendResponse(response.serveText(rejection.get.responseText));
			return;
		}

		auto resource = request.path.length > 1 ? request.path[1 .. $] : "";
		if (resource.canFind('\\') || resource.splitter('/').canFind(".."))
		{
			auto response = new HttpResponseEx();
			response.setStatus(HttpStatusCode.Forbidden);
			conn.sendResponse(response);
			return;
		}

		foreach (pub; pwaPublicFiles)
		{
			if ((request.method == "GET" || request.method == "HEAD") && resource == pub)
			{
				auto response = new HttpResponseEx();
				if (isStaticFile(pub))
				{
					response.serveFile(pub, webDistDir_);
					if (pub == "manifest.json")
						response.headers["Content-Type"] = "application/manifest+json";
				}
				else
					response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response);
				return;
			}
		}

		if (auth_.handleRequest(request, conn, tls_))
			return;

		const webSocket = request.path == webSocketResource;
		const rawSource = request.path == "/api/raw-source";
		const liveFile = request.path == "/api/live-file";
		const staticFile = !webSocket && !rawSource && !liveFile && isStaticFile(resource);
		auto response = webSocket ? null : new HttpResponseEx();
		Nullable!string session;
		if (auth_.enabled)
		{
			auto navigation = request.method == "GET" && !webSocket
				&& !request.path.startsWith("/assets/", "/api/", "/auth/")
				&& (resource == "index.html" || !staticFile);
			session = auth_.authenticate(request, response, navigation);
			if (session.isNull)
			{
				conn.sendResponse(auth_.reject(request, navigation));
				return;
			}
			if (response !is null)
				response.headers["Cache-Control"] = "no-store";
		}

		if (webSocket)
		{
			handleWebSocket(request, conn, session);
			return;
		}

		if (rawSource)
		{
			handleRawSourceRequest(request, conn, response);
			return;
		}

		if (liveFile)
		{
			handleLiveFileRequest(request, conn, response);
			return;
		}

		if (staticFile)
			response.serveFile(resource, webDistDir_);
		else if (resource != "index.html" && isStaticFile("index.html"))
			response.serveFile("index.html", webDistDir_);
		else
			response.setStatus(HttpStatusCode.NotFound);
		response.headers["Content-Security-Policy"] =
			"default-src 'self'; " ~
			"script-src 'self' 'wasm-unsafe-eval'; " ~
			"style-src 'self' 'unsafe-inline'; " ~
			"worker-src blob:; " ~
			"connect-src 'self' ws: wss:; " ~
			"img-src 'self' data:; " ~
			"object-src 'none'; " ~
			"base-uri 'self'; " ~
			"form-action 'self'; " ~
			"frame-ancestors 'none'";
		conn.sendResponse(response);
	}

	private bool isStaticFile(string path)
	{
		auto remaining = path.splitter('/');
		// Long route names can miss the filesystem and still resolve in the SPA.
		if (webDistDir_.length + path.length >= PATH_MAX
			|| remaining.any!(component => component.length == 0 || component.length > NAME_MAX))
			return false;

		// The deployment may link the dist root. Do not follow links inside it.
		auto prefix = webDistDir_;
		while (!remaining.empty)
		{
			prefix ~= remaining.front;
			remaining.popFront();
			auto attributes = existingPathAttributes(prefix, false);
			if (remaining.empty)
				return attrIsFile(attributes);
			if (!attrIsDir(attributes))
				return false;
			prefix ~= '/';
		}
		return false;
	}

	private void handleWebSocket(HttpRequest request, HttpServerConnection conn, Nullable!string session)
	{
		WebSocketAdapter ws;
		try
			ws = accept(request, conn);
		catch (Exception e)
		{
			auto response = new HttpResponseEx();
			response.setStatus(HttpStatusCode.BadRequest);
			if (!session.isNull)
				response.headers["Cache-Control"] = "no-store";
			conn.sendResponse(response.serveData("Bad WebSocket request: " ~ e.msg));
			return;
		}

		if (!session.isNull)
			auth_.register(ws, session.get);
		ws.sendBinary = true;
		websocketCallbacks_.onAccepted(ws);
		ws.handleReadData = (Data data) {
			if (!session.isNull)
				auth_.touch(ws);
			auto text = cast(string) data.toGC();
			websocketCallbacks_.onMessage(ws, text);
		};
		ws.handleDisconnect = (string reason, DisconnectType type) {
			if (!session.isNull)
				auth_.unregister(ws);
			websocketCallbacks_.onDisconnected(ws, reason, type);
		};
	}

	private void handleRawSourceRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		auto params = request.urlParameters;
		auto tidStr = params.get("tid", "");
		auto seqStr = params.get("seq", "");
		if (tidStr.length == 0 || seqStr.length == 0)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveData("Missing tid or seq"));
			return;
		}

		int tid;
		size_t seq;
		try
		{
			tid = tidStr.to!int;
			seq = seqStr.to!size_t;
		}
		catch (ConvException)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveData("Invalid tid or seq"));
			return;
		}

		// The reply may come later, and ae keeps reading requests off a
		// keep-alive connection while a bodyless one is unanswered. Hold the
		// next one back; sending the response resumes reading.
		conn.conn.handleReadData = null;
		rawSourceLookup_(tid, seq, (RawSourceLookupResult result) {
			if (!conn.connected)
				return;
			final switch (result.status)
			{
				case RawSourceLookupStatus.taskNotFound:
					response.setStatus(HttpStatusCode.NotFound);
					conn.sendResponse(response.serveData("Task not found"));
					return;
				case RawSourceLookupStatus.seqOutOfRange:
					response.setStatus(HttpStatusCode.NotFound);
					conn.sendResponse(response.serveData("Seq out of range"));
					return;
				case RawSourceLookupStatus.historyNotLoaded:
					response.setStatus(HttpStatusCode.Conflict);
					conn.sendResponse(response.serveData("History is not loaded. Preview the session first."));
					return;
				case RawSourceLookupStatus.ok:
					break;
			}

			response.headers["Content-Type"] = "application/json";
			conn.sendResponse(response.serveData(result.raw !is null ? result.raw : "null"));
		});
	}

	private void handleLiveFileRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		import std.algorithm.searching : canFind;
		import std.exception : enforce;
		import std.path : isAbsolute;
		int tid;
		string path;
		try
		{
			auto params = request.urlParameters;
			auto tidStr = params.get("tid", "");
			path = params.get("path", "");
			enforce!ConvException(tidStr.length && path.length, "Missing tid or path");
			tid = tidStr.to!int;
			enforce!ConvException(isAbsolute(path), "The file path must be absolute");
			enforce!ConvException(!path.canFind('\0'), "The file path contains a NUL character");
		}
		catch (ConvException e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		conn.conn.handleReadData = null;
		liveFileLookup_(tid, path, (LiveFileLookupResult result) {
			if (!conn.connected)
				return;
			final switch (result.status)
			{
			case LiveFileLookupStatus.ok:
				response.headers["X-Content-Type-Options"] = "nosniff";
				response.headers["Content-Security-Policy"] = "sandbox; default-src 'none'";
				response.headers["Cache-Control"] = "no-store";
				conn.sendResponse(response.serveData(Data(result.bytes), result.mediaType));
				return;
			case LiveFileLookupStatus.taskNotFound:
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response.serveText("Task not found"));
				return;
			case LiveFileLookupStatus.unavailable:
				response.setStatus(HttpStatusCode.UnprocessableContent);
				break;
			}
			conn.sendResponse(response.serveText(result.reason));
		});
	}

	private void handleMcpCall(HttpRequest request, HttpServerConnection conn)
	{
		auto response = new HttpResponseEx();
		response.headers["Content-Type"] = "application/json";
		bool deliveryFinalized;

		@JSONPartial
		static struct McpCallRequest
		{
			string tid;
			string tool;
			string item_id;
			JSONFragment args;
		}

		McpCallRequest call;
		try
		{
			auto bodyText = cast(string) request.data[].joinData().toGC();
			call = jsonParse!McpCallRequest(bodyText);
		}
		catch (Exception)
		{
			conn.sendResponse(response.serveData(
				`{"content":[{"type":"text","text":"Invalid request"}],"isError":true}`));
			return;
		}

		auto observed = cast(McpConnection) conn.timer.next;
		auto cancellation = new ToolCallCancellation;
		observed.onPendingCallDisconnect = () {
			observed.onPendingCallDisconnect = null;
			cancellation.cancel();
		};

		void finishDelivery(McpResult result, bool delivered)
		{
			assert(!deliveryFinalized);
			deliveryFinalized = true;
			onNextTick(socketManager, () {
				if (delivered)
					mcpCallbacks_.onDelivered(call.tid, result);
				else
					mcpCallbacks_.onDeliveryFailed(call.tid, result);
			});
		}

		void sendResult(McpResult result)
		{
			auto resultJson = toJson(McpContentResult(
				[McpContentItem("text", result.text)],
				result.isError,
				result.structuredContent,
			));
			observed.onPendingCallDisconnect = null;
			conn.sendResponse(response.serveData(resultJson));
		}

		void discardResult(McpResult result)
		{
			if (result.settleDelivery !is null)
				onNextTick(socketManager, () { result.settleDelivery(false); });
		}

		void sendTransportError(Exception e)
		{
			warningf("dispatchTool: unhandled error: %s", e.msg);
			auto reply = McpResult("Internal MCP transport error", true);
			bool connected = conn.connected;
			if (connected)
				sendResult(reply);
			finishDelivery(reply, connected);
		}

		mcpCallbacks_.dispatchTool(call.tool, call.tid, call.item_id, call.args, cancellation).then((McpResult result) {
			if (!conn.connected)
			{
				finishDelivery(result, false);
				return;
			}
			observed.onPendingCallDisconnect = null;
			try
			{
				if (mcpCallbacks_.interruptForPendingContinuation(call.tid))
				{
					discardResult(result);
					return;
				}
				sendResult(result);
			}
			catch (Exception e)
			{
				discardResult(result);
				sendTransportError(e);
				return;
			}
			finishDelivery(result, true);
		}, &sendTransportError).except((Exception e) {
			onNextTick(socketManager, () { throw e; });
		}).ignoreResult();
	}
}

version (unittest) private string mcpTransportTestSocketPath(string scenario)
{
	return buildPath(tempDir(), format!"cydo-transport-%s-%s.sock"(
		thisProcessID, scenario));
}

version (unittest) private HttpRequest mcpTransportTestRequest()
{
	auto request = new HttpRequest();
	request.resource = "/mcp/call";
	request.method = "POST";
	request.headers["Host"] = "localhost";
	auto body = `{"tid":"17","tool":"Ask","item_id":"call_transport","args":{}}`;
	request.data = DataVec(Data(body.asBytes));
	return request;
}

version (unittest) private HttpServer startMcpTransportTestServer(
	TransportAdapter adapter, string socketPath,
	void delegate(HttpRequest, HttpServerConnection) afterRequest = null)
{
	auto server = new McpHttpServer();
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		assert(request.resource == "/mcp/call");
		adapter.handleMcpCall(request, conn);
		if (afterRequest)
			afterRequest(request, conn);
	};
	auto address = new UnixAddress(socketPath);
	server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, address, socketPath)]);
	return server;
}

version (unittest) private void assertMcpDispatchFailureIsTerminal(bool throwInFulfillment)
{
	auto scenario = throwInFulfillment ? "callback" : "rejection";
	auto socketPath = mcpTransportTestSocketPath(scenario);
	if (exists(socketPath))
		remove(socketPath);
	scope (exit)
		if (exists(socketPath))
			remove(socketPath);

	int deliveryFailedCalls;
	int deliveredCalls;
	bool[] settlements;
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(
			dispatchTool: (string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) {
				auto promise = new Promise!McpResult;
				if (throwInFulfillment)
					promise.fulfill(McpResult("unused", false, JSONFragment.init,
						(bool delivered) { settlements ~= delivered; }));
				else
					promise.reject(new Exception("simulated dispatch rejection"));
				return promise;
			},
			interruptForPendingContinuation: (string) {
				if (throwInFulfillment)
					throw new Exception("simulated fulfillment callback failure");
				return false;
			},
			onDeliveryFailed: (string, McpResult result) {
				if (result.settleDelivery !is null)
					result.settleDelivery(false);
				deliveryFailedCalls++;
			},
			onDelivered: (string, McpResult result) {
				if (result.settleDelivery !is null)
					result.settleDelivery(true);
				deliveredCalls++;
			},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);

	auto server = startMcpTransportTestServer(adapter, socketPath);
	HttpResponse observedResponse;
	string disconnectReason;
	auto client = new HttpClient(2.seconds, new UnixConnector(socketPath));
	client.handleResponse = (HttpResponse response, string reason) {
		observedResponse = response;
		disconnectReason = reason;
		server.close();
	};
	client.request(mcpTransportTestRequest());

	socketManager.loop();

	auto description = throwInFulfillment
		? "fulfillment callback exception"
		: "dispatch rejection";
	assert(observedResponse !is null,
		format!"%s produced no terminal HTTP response: %s"(description, disconnectReason));
	assert(observedResponse.status == HttpStatusCode.OK);
	auto responseText = cast(string) observedResponse.data[].joinData().toGC();
	auto result = responseText.jsonParse!McpContentResult;
	assert(result.isError);
	assert(result.content.length == 1);
	assert(result.content[0].type == "text");
	assert(result.content[0].text == "Internal MCP transport error");
	assert(deliveredCalls == 1);
	assert(deliveryFailedCalls == 0);
	if (throwInFulfillment)
		assert(settlements == [false], "The original result must settle once as undelivered");
}

version (unittest) private void assertMcpDisconnectedClientFailsDelivery(bool settleBeforeDisconnect)
{
	auto socketPath = mcpTransportTestSocketPath(
		settleBeforeDisconnect ? "settled-disconnect" : "pending-disconnect");
	if (exists(socketPath))
		remove(socketPath);
	scope (exit)
		if (exists(socketPath))
			remove(socketPath);

	int deliveryFailedCalls;
	int deliveredCalls;
	int responseCalls;
	bool cancelledBeforeSettlement;
	bool deliveryCalledBeforeSettlement;
	auto dispatchPromise = new Promise!McpResult;
	ToolCallCancellation dispatchCancellation;
	HttpServer server;
	auto client = new HttpClient(2.seconds, new UnixConnector(socketPath));
	client.handleResponse = (HttpResponse response, string reason) {
		if (response)
			responseCalls++;
	};
	auto deliveryTimeout = setTimeout({
		assert(false, "disconnected MCP call did not finish delivery");
	}, 2.seconds);
	scope (exit) if (deliveryTimeout.isWaiting()) deliveryTimeout.cancel();
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(
			dispatchTool: (string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) {
				dispatchCancellation = cancellation;
				assert(!cancellation.cancelled);
				return dispatchPromise;
			},
			interruptForPendingContinuation: (string) => false,
			onDeliveryFailed: (string, McpResult result) {
				deliveryFailedCalls++;
				deliveryTimeout.cancel();
				server.close();
			},
			onDelivered: (string, McpResult result) {
				deliveredCalls++;
			},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);
	server = startMcpTransportTestServer(adapter, socketPath,
		(HttpRequest request, HttpServerConnection conn) {
			if (settleBeforeDisconnect)
			{
				// Close the server connection before the queued fulfillment handler runs.
				assert(conn.connected);
				dispatchPromise.fulfill(McpResult("unused", false));
				conn.transport.disconnect("simulated server-side disconnect", DisconnectType.error);
				assert(!conn.connected);
				return;
			}

			auto disconnectTimeout = setTimeout({
				assert(false, "server did not observe client disconnect");
			}, 2.seconds);
			void fulfillAfterClientDisconnect()
			{
				if (conn.connected)
				{
					setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
					return;
				}
				disconnectTimeout.cancel();
				cancelledBeforeSettlement = dispatchCancellation.cancelled;
				deliveryCalledBeforeSettlement = deliveryFailedCalls != 0 || deliveredCalls != 0;
				dispatchPromise.fulfill(McpResult("unused", false));
			}
			client.disconnect("simulated client disconnect");
			setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
		});
	client.request(mcpTransportTestRequest());

	socketManager.loop();

	if (!settleBeforeDisconnect)
	{
		assert(cancelledBeforeSettlement, "disconnect did not cancel pending dispatch");
		assert(!deliveryCalledBeforeSettlement);
	}
	assert(deliveryFailedCalls == 1);
	assert(deliveredCalls == 0);
	assert(responseCalls == 0);
}

version (unittest) private void assertMcpSettledDispatchIsNotCancelled(bool withholdResponse)
{
	auto socketPath = mcpTransportTestSocketPath(withholdResponse ? "continuation" : "delivered");
	if (exists(socketPath))
		remove(socketPath);
	scope (exit)
		if (exists(socketPath))
			remove(socketPath);

	int failedSettlements;
	int deliveryFailedCalls;
	int deliveredCalls;
	string dispatchedItemId;
	ToolCallCancellation dispatchCancellation;
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(
			dispatchTool: (string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) {
				dispatchedItemId = itemId;
				dispatchCancellation = cancellation;
				auto promise = new Promise!McpResult;
				promise.fulfill(McpResult("tool output", false, JSONFragment.init, (bool delivered) {
					assert(!delivered);
					failedSettlements++;
				}));
				return promise;
			},
			interruptForPendingContinuation: (string) => withholdResponse,
			onDeliveryFailed: (string, McpResult result) {
				deliveryFailedCalls++;
				result.settleDelivery(false);
			},
			onDelivered: (string, McpResult result) {
				deliveredCalls++;
			},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);

	auto server = startMcpTransportTestServer(adapter, socketPath);
	HttpResponse observedResponse;
	string disconnectReason;
	auto client = new HttpClient(2.seconds, new UnixConnector(socketPath));
	client.handleResponse = (HttpResponse response, string reason) {
		observedResponse = response;
		disconnectReason = reason;
		server.close();
	};
	client.request(mcpTransportTestRequest());

	socketManager.loop();

	assert(dispatchedItemId == "call_transport", dispatchedItemId);
	assert(dispatchCancellation !is null && !dispatchCancellation.cancelled);
	if (withholdResponse)
	{
		assert(observedResponse is null);
		assert(disconnectReason == "Time-out");
	}
	else
	{
		assert(observedResponse !is null);
		assert(observedResponse.status == HttpStatusCode.OK);
		auto body = cast(string) observedResponse.data[].joinData().toGC();
		auto result = body.jsonParse!McpContentResult;
		assert(!result.isError);
		assert(result.content.length == 1 && result.content[0].text == "tool output");
	}
	assert(failedSettlements == (withholdResponse ? 1 : 0));
	assert(deliveryFailedCalls == 0);
	assert(deliveredCalls == (withholdResponse ? 0 : 1));
}

version (unittest) private void assertMcpCleanupFailureEscapes(
	bool delivered, bool assertionFailure)
{
	auto scenario = format!"cleanup-%s-%s"(
		delivered ? "delivered" : "failed",
		assertionFailure ? "assert" : "exception");
	auto socketPath = mcpTransportTestSocketPath(scenario);
	if (exists(socketPath))
		remove(socketPath);
	scope (exit)
		if (exists(socketPath))
			remove(socketPath);

	int deliveryFailedCalls;
	int deliveredCalls;
	int responseCalls;
	bool drainObserverRan;
	HttpServer server;
	HttpClient client;
	HttpResponse observedResponse;
	auto dispatchPromise = new Promise!McpResult;

	void throwFromCleanup()
	{
		onNextTick(socketManager, () { drainObserverRan = true; });
		if (assertionFailure)
			assert(false, "simulated MCP cleanup assertion failure");
		throw new Exception("simulated MCP cleanup exception");
	}

	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(
			dispatchTool: (string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) => dispatchPromise,
			interruptForPendingContinuation: (string) => false,
			onDeliveryFailed: (string, McpResult result) {
				deliveryFailedCalls++;
				throwFromCleanup();
			},
			onDelivered: (string, McpResult result) {
				deliveredCalls++;
				throwFromCleanup();
			},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);
	server = startMcpTransportTestServer(adapter, socketPath,
		(HttpRequest request, HttpServerConnection conn) {
			if (delivered)
				return;

			auto disconnectTimeout = setTimeout({
				assert(false, "server did not observe client disconnect");
			}, 2.seconds);
			void fulfillAfterClientDisconnect()
			{
				if (conn.connected)
				{
					setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
					return;
				}
				disconnectTimeout.cancel();
				dispatchPromise.fulfill(McpResult("unused", false));
			}
			client.disconnect("simulated client disconnect");
			setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
		});
	client = new HttpClient(2.seconds, new UnixConnector(socketPath));
	client.handleResponse = (HttpResponse response, string reason) {
		if (response)
		{
			responseCalls++;
			observedResponse = response;
		}
		if (delivered)
			server.close();
	};
	client.request(mcpTransportTestRequest());
	if (delivered)
		dispatchPromise.fulfill(McpResult("cleanup response", false));

	Exception cleanupError;
	AssertError cleanupAssertion;
	try
		socketManager.loop();
	catch (AssertError error)
		cleanupAssertion = error;
	catch (Exception e)
		cleanupError = e;

	if (assertionFailure)
	{
		assert(cleanupAssertion !is null);
		assert(cleanupError is null);
	}
	else
	{
		assert(cleanupError !is null);
		assert(cleanupError.msg == "simulated MCP cleanup exception");
		assert(cleanupAssertion is null);
	}
	assert(!drainObserverRan);
	assert(deliveredCalls == (delivered ? 1 : 0));
	assert(deliveryFailedCalls == (delivered ? 0 : 1));

	if (!delivered)
		server.close();

	socketManager.loop();

	assert(drainObserverRan);
	assert(responseCalls == (delivered ? 1 : 0));
	if (delivered)
	{
		assert(observedResponse !is null);
		assert(observedResponse.status == HttpStatusCode.OK);
	}
	assert(deliveredCalls == (delivered ? 1 : 0));
	assert(deliveryFailedCalls == (delivered ? 0 : 1));
}

/// A second request reaching a keep-alive connection while a raw-source
/// reply is pending must wait: ae would otherwise answer it first and send
/// the pending reply with the second request's method and headers.
version (unittest) private void assertDeferredRawSourceReplyOwnsItsRequest()
{
	import std.algorithm.searching : endsWith;
	import std.string : indexOf;

	auto socketPath = mcpTransportTestSocketPath("raw-source");
	if (exists(socketPath))
		remove(socketPath);
	scope (exit)
		if (exists(socketPath))
			remove(socketPath);

	int[] lookups;
	auto client = new SocketConnection();
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		(int tid, size_t seq, RawSourceReady ready) {
			lookups ~= tid;
			if (tid == 2)
			{
				ready(RawSourceLookupResult(RawSourceLookupStatus.taskNotFound, null));
				return;
			}
			client.send(Data(("HEAD /api/raw-source?tid=2&seq=0 HTTP/1.1\r\n"
				~ "Host: localhost\r\nConnection: close\r\n\r\n").asBytes));
			setTimeout({
				assert(lookups == [1], "second request handled while the first was unanswered");
				ready(RawSourceLookupResult(RawSourceLookupStatus.ok, `{"first":true}`));
			}, 100.msecs);
		},
		null,
		McpCallbacks.init,
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);

	auto server = new HttpServer();
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		adapter.handleRawSourceRequest(request, conn, new HttpResponseEx());
	};
	server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);

	string received;
	client.handleConnect = {
		client.send(Data(("GET /api/raw-source?tid=1&seq=0 HTTP/1.1\r\n"
			~ "Host: localhost\r\n\r\n").asBytes));
	};
	client.handleReadData = (Data data) { received ~= cast(string) data.toGC(); };
	client.handleDisconnect = (string reason, DisconnectType type) { server.close(); };
	client.connect([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);

	socketManager.loop();

	assert(lookups == [1, 2]);
	auto second = received.indexOf("HTTP/1.1 404");
	assert(received.indexOf("HTTP/1.1 200") == 0 && second > 0, received);
	assert(received[0 .. second].endsWith(`{"first":true}`), received);
	assert(received[second .. $].endsWith("\r\n\r\n"), received);
}

unittest
{
	assertMcpDispatchFailureIsTerminal(false);
	assertMcpDispatchFailureIsTerminal(true);
	assertMcpDisconnectedClientFailsDelivery(false);
	assertMcpDisconnectedClientFailsDelivery(true);
	assertMcpSettledDispatchIsNotCancelled(false);
	assertMcpSettledDispatchIsNotCancelled(true);
	assertMcpCleanupFailureEscapes(true, false);
	assertMcpCleanupFailureEscapes(true, true);
	assertMcpCleanupFailureEscapes(false, false);
	assertMcpCleanupFailureEscapes(false, true);
	assertDeferredRawSourceReplyOwnsItsRequest();
}

version (unittest) private HttpResponse requestOverUnixSocket(
	bool authEnabled, string resource, string host, string origin = null, string method = "GET",
	AuthGate gate = null, string cookie = null, string body = null, string logoutAllCookie = null,
	string extraCookieField = null, bool tls = false)
{
	import std.file : mkdir, rmdirRecurse, write;
	import std.uuid : randomUUID;

	auto webDistDir = buildPath(tempDir(), "cydo-http-" ~ randomUUID().toString());
	mkdir(webDistDir);
	scope (exit) rmdirRecurse(webDistDir);
	write(buildPath(webDistDir, "index.html"), "<html>CyDo</html>");
	mkdir(buildPath(webDistDir, "assets"));
	write(buildPath(webDistDir, "assets", "app.js"), "export {};");
	foreach (pub; TransportAdapter.pwaPublicFiles)
		write(buildPath(webDistDir, pub), pub == "manifest.json" ? `{"name":"CyDo"}` : "asset");

	auto persistence = Persistence(":memory:");
	if (gate is null)
		gate = new AuthGate(authEnabled, &persistence, Nullable!PasswordCredential.init);

	int accepted;
	string websocketDisconnectReason;
	WebSocketCallbacks callbacks;
	callbacks.onAccepted = (WebSocketAdapter ws) { accepted++; };
	callbacks.onDisconnected = (WebSocketAdapter ws, string reason, DisconnectType type) {
		websocketDisconnectReason = reason;
	};
	auto adapter = new TransportAdapter(webDistDir ~ "/", callbacks,
		(int tid, size_t seq, RawSourceReady ready) {
			assert(tid == 17 && seq == 0);
			ready(RawSourceLookupResult(RawSourceLookupStatus.ok, `{"event":true}`));
		},
		(int tid, string path, LiveFileReady ready) {
			assert(tid == 17 && path == "/missing");
			ready(LiveFileLookupResult(LiveFileLookupStatus.taskNotFound));
		}, McpCallbacks.init, gate);
	adapter.startHttpServer(null, null);
	adapter.tls_ = tls;

	auto socketPath = buildPath(webDistDir, "http.sock");
	auto server = adapter.server;
	server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);

	auto request = new HttpRequest();
	request.resource = resource;
	request.method = method;
	if (host !is null)
		request.headers["Host"] = host;
	if (origin !is null)
		request.headers["Origin"] = origin;

	if (cookie !is null)
		request.headers["Cookie"] = cookie;
	if (extraCookieField !is null)
		request.headers.add("Cookie", extraCookieField);
	if (body !is null)
	{
		request.headers["Content-Type"] = "application/x-www-form-urlencoded";
		request.data = DataVec(Data(body.asBytes));
	}

	import ae.net.http.websocket : WebSocketClient;

	HttpResponse observedResponse;
	string disconnectReason;
	auto finish = (HttpResponse response, string reason) {
		observedResponse = response;
		disconnectReason = reason;
		adapter.stopAuthSweep();
		server.close();
	};

	if (resource == webSocketResource)
	{
		auto client = new WebSocketClient(2.seconds, new UnixConnector(socketPath));
		client.handleResponse = finish;
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
			if (logoutAllCookie is null)
			{
				ws.disconnect();
				finish(response, null);
				return;
			}
			auto logout = new HttpRequest();
			logout.resource = "/auth/logout-all";
			logout.method = "POST";
			logout.headers["Host"] = host;
			logout.headers["Origin"] = origin;
			logout.headers["Cookie"] = logoutAllCookie;
			auto logoutClient = new HttpClient(2.seconds, new UnixConnector(socketPath));
			logoutClient.handleResponse = (HttpResponse result, string reason) {
				ws.disconnect();
				finish(response, reason);
				assert(result !is null && result.status == HttpStatusCode.SeeOther, reason);
			};
			logoutClient.request(logout);
		};
		client.upgradeRequest(request);
	}
	else
	{
		auto client = new HttpClient(2.seconds, new UnixConnector(socketPath));
		client.handleResponse = finish;
		client.request(request);
	}
	socketManager.loop();

	assert(observedResponse !is null,
		format!"%s %s produced no HTTP response: %s"(method, resource, disconnectReason));
	if (logoutAllCookie !is null)
	{
		assert(accepted == 1);
		assert(websocketDisconnectReason == "session ended", websocketDisconnectReason);
	}
	else
		assert(accepted == (observedResponse.status == HttpStatusCode.SwitchingProtocols ? 1 : 0));
	return observedResponse;
}

// A cross-origin WebSocket request is rejected before session authentication.
unittest
{
	import cydo.web.request_policy : originMismatchText;

	auto response = requestOverUnixSocket(true, webSocketResource, "cydo.example", "https://evil.example");
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(response.headers.get("Content-Type", null) == "text/plain; charset=utf-8");
	assert(cast(string) response.data[].joinData().toGC() == originMismatchText);
}

// An arbitrary Host can reach the authentication challenge on a regular route.
unittest
{
	auto response = requestOverUnixSocket(true, "/", "cydo.example");
	assert(response.status == HttpStatusCode.SeeOther, response.status.to!string);
	assert(response.headers.get("Location", "") == "/auth/login?next=%2F");
}

// A POST without Origin is rejected before session authentication.
unittest
{
	import cydo.web.request_policy : unsafeOriginText;

	auto response = requestOverUnixSocket(true, "/", "cydo.example", null, "POST");
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(cast(string) response.data[].joinData().toGC() == unsafeOriginText);
}

// A POST with a matching Origin reaches session authentication.
unittest
{
	auto response = requestOverUnixSocket(true, "/", "cydo.example", "https://cydo.example", "POST");
	assert(response.status == HttpStatusCode.Unauthorized, response.status.to!string);
}

// The application index limits form submissions to its own origin.
unittest
{
	import std.algorithm : canFind, map;
	import std.string : split, strip;

	auto response = requestOverUnixSocket(false, "/", "localhost:3940");
	assert(response.status == HttpStatusCode.OK, response.status.to!string);
	auto policy = response.headers.get("Content-Security-Policy", null);
	assert(policy.split(";").map!(directive => directive.strip()).canFind("form-action 'self'"), policy);
}

// The no-auth Host check runs before serving the public manifest.
unittest
{
	import cydo.web.request_policy : noAuthHostText;

	auto allowed = requestOverUnixSocket(false, "/manifest.json", "localhost:3940");
	assert(allowed.status == HttpStatusCode.OK, allowed.status.to!string);
	assert(allowed.headers.get("Content-Type", null) == "application/manifest+json");
	assert(cast(string) allowed.data[].joinData().toGC() == `{"name":"CyDo"}`);

	auto rejected = requestOverUnixSocket(false, "/manifest.json", "evil.example:3940");
	assert(rejected.status == HttpStatusCode.Forbidden, rejected.status.to!string);
	assert(cast(string) rejected.data[].joinData().toGC() == noAuthHostText);
}

// A request without a Host header is forbidden when auth is disabled.
unittest
{
	import cydo.web.request_policy : noAuthHostText;

	auto response = requestOverUnixSocket(false, "/", null);
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(cast(string) response.data[].joinData().toGC() == noAuthHostText);
}

// An allowed Host reaches the application index without credentials.
unittest
{
	auto response = requestOverUnixSocket(false, "/", "localhost:3940");
	assert(response.status == HttpStatusCode.OK, response.status.to!string);
	assert(cast(string) response.data[].joinData().toGC() == "<html>CyDo</html>");
}

unittest // The live-file route serves status, headers and bytes over HTTP.
{
	import std.algorithm.searching : canFind, endsWith, startsWith;
	import std.string : indexOf;
	import std.uni : toLower;

	auto socketPath = mcpTransportTestSocketPath("live-file");
	if (exists(socketPath))
		remove(socketPath);

	immutable(ubyte)[] bytes = [0x89, 0x50, 0, 0xFF];
	enum reason = "The task is archived";
	string[] lookups;
	SocketConnection client;

	void request(string query, string method, bool close)
	{
		auto headers = "Host: localhost\r\n" ~ (close ? "Connection: close\r\n" : "");
		client.send(Data((method ~ " /api/live-file?" ~ query ~ " HTTP/1.1\r\n"
			~ headers ~ "\r\n").asBytes));
	}

	auto adapter = new TransportAdapter("", WebSocketCallbacks.init, null,
		(int tid, string path, LiveFileReady ready) {
			assert(tid == 17);
			lookups ~= path;
			switch (path)
			{
			case "/file":
				request("tid=17&path=/unknown", "HEAD", true);
				setTimeout({
					assert(lookups == ["/file"], "The pending reply must keep its request");
					ready(LiveFileLookupResult(LiveFileLookupStatus.ok, "image/png", bytes));
				}, 100.msecs);
				break;
			case "/unknown":
				ready(LiveFileLookupResult(LiveFileLookupStatus.taskNotFound));
				break;
			case "/archived":
				ready(LiveFileLookupResult(status: LiveFileLookupStatus.unavailable, reason: reason));
				break;
			default:
				assert(0, path);
			}
		}, McpCallbacks.init, new AuthGate(false, null, Nullable!PasswordCredential.init));

	string exchange(string query, bool close)
	{
		adapter.startHttpServer(null, null);
		auto server = adapter.server;
		auto address = AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
			cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath);
		server.listen([address]);
		scope (exit)
			if (exists(socketPath))
				remove(socketPath);

		string received;
		client = new SocketConnection();
		client.handleConnect = { request(query, "GET", close); };
		client.handleReadData = (Data data) { received ~= cast(string) data.toGC(); };
		client.handleDisconnect = (string reason, DisconnectType type) { server.close(); };
		client.connect([address]);
		socketManager.loop();
		return received;
	}

	foreach (query; ["tid=17", "tid=17&path=relative", "tid=17&path=/with%00nul",
		"path=/file", "tid=invalid&path=/file"])
	{
		auto badRequest = exchange(query, true);
		assert(badRequest.startsWith("HTTP/1.1 400 "), query ~ ": " ~ badRequest);
		assert(lookups.length == 0, query);
	}

	auto success = exchange("tid=17&path=/file", false);
	assert(lookups == ["/file", "/unknown"]);
	assert(success.startsWith("HTTP/1.1 200 "), success);
	auto headerEnd = success.indexOf("\r\n\r\n");
	assert(headerEnd >= 0, success);
	auto headers = success[0 .. headerEnd + 2].toLower;
	assert(headers.canFind("\r\ncontent-type: image/png\r\n"), headers);
	assert(headers.canFind("\r\nx-content-type-options: nosniff\r\n"), headers);
	assert(headers.canFind("\r\ncontent-security-policy: sandbox; default-src 'none'\r\n"), headers);
	assert(headers.canFind("\r\ncache-control: no-store\r\n"), headers);

	auto bodyStart = headerEnd + 4;
	auto nextResponse = bodyStart + bytes.length;
	assert(success.length >= nextResponse, success);
	assert(success[bodyStart .. nextResponse].asBytes == bytes);
	auto notFound = success[nextResponse .. $];
	assert(notFound.startsWith("HTTP/1.1 404 ") && notFound.endsWith("\r\n\r\n"), notFound);

	auto unavailable = exchange("tid=17&path=/archived", true);
	assert(lookups == ["/file", "/unknown", "/archived"]);
	assert(unavailable.startsWith("HTTP/1.1 422 ") && unavailable.endsWith("\r\n\r\n" ~ reason),
		unavailable);
}

unittest // Login redirects are restricted to safe local paths.
{
	import cydo.web.auth_http : sanitizeNext;

	foreach (next; ["", "//evil.com", "/\\evil", "https://evil", "/auth/logout",
		"/\t/evil.com", "/line\rbreak", "/line\nbreak", "/delete\x7f"])
		assert(sanitizeNext(next) == "/", next);
	assert(sanitizeNext("/ws/proj:sub?x=1") == "/ws/proj:sub?x=1");
}

version (unittest) private final class AuthHttpFixture
{
	enum host = "localhost:3940";
	enum origin = "http://" ~ host;
	Persistence persistence;
	AuthGate gate;

	this(Nullable!PasswordCredential credential, AuthGate.Verifier verifier)
	{
		persistence = Persistence(":memory:");
		gate = new AuthGate(true, &persistence, credential, verifier);
	}

	HttpResponse get(string resource, string cookie = null, string extraCookieField = null)
	{
		return requestOverUnixSocket(true, resource, host, null, "GET", gate, cookie, null, null, extraCookieField);
	}

	HttpResponse post(string resource, string body = null, string cookie = null,
		string extraCookieField = null)
	{
		return requestOverUnixSocket(true, resource, host, origin, "POST", gate, cookie, body, null, extraCookieField);
	}
}

version (unittest) private Nullable!PasswordCredential testPassword(string epoch = "first")
{
	return Nullable!PasswordCredential(PasswordCredential(epoch: epoch));
}

version (unittest) private string responseBody(HttpResponse response)
{
	return cast(string) response.data[].joinData().toGC();
}

version (unittest) private string sessionCookie(HttpResponse response, bool secure = false, bool persistent = false)
{
	import std.string : indexOf;
	import std.algorithm.searching : endsWith;

	assert(response.status == HttpStatusCode.SeeOther, responseBody(response));
	auto headers = response.headers.getAll("Set-Cookie");
	assert(headers.length == 1);
	auto separator = headers[0].indexOf(';');
	assert(separator > 0);
	assert(headers[0].startsWith(secure ? "__Host-cydo-session-" : "cydo-session-"), headers[0]);
	assert(headers[0][separator .. $] == "; Path=/; HttpOnly; SameSite=Strict"
		~ (persistent ? "; Max-Age=604800" : "")
		~ (secure ? "; Secure" : ""), headers[0]);
	auto cookie = headers[0][0 .. separator];
	assert(cookie.indexOf('=') > 0 && !cookie.endsWith("="), cookie);
	return cookie;
}

unittest // Traversal returns the same response regardless of files outside dist.
{
	import std.file : write;
	import std.uuid : randomUUID;

	auto basename = "cydo-http-outside-" ~ randomUUID().toString();
	auto outside = buildPath(tempDir(), basename);
	write(outside, "outside dist");
	scope (exit) remove(outside);
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	auto present = auth.get("/../" ~ basename);
	auto missing = auth.get("/../" ~ basename ~ "-missing");
	assert(present.status == HttpStatusCode.Forbidden);
	assert(present.status == missing.status);
	assert(present.headers.get("Location", "") == missing.headers.get("Location", ""));
	assert(responseBody(present) == responseBody(missing));
}

unittest // Even the WebSocket path requires a matching Origin on unsafe methods.
{
	import cydo.web.request_policy : unsafeOriginText;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	foreach (enabled; [true, false])
		foreach (path; ["/ws", "/ws?x"])
			foreach (origin; [null, "https://other.example"])
			{
				auto response = requestOverUnixSocket(enabled, path, auth.host, origin, "POST",
					enabled ? auth.gate : null);
				assert(response.status == HttpStatusCode.Forbidden, path);
				assert(responseBody(response) == unsafeOriginText, path);
			}
}

unittest // Protected routes reject unauthenticated subresource and upgrade requests.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	auto home = auth.get("/");
	assert(home.status == HttpStatusCode.SeeOther);
	assert(home.headers.get("Location", "") == "/auth/login?next=%2F");
	foreach (resource; ["/assets/x.js", "/api/raw-source?tid=1&seq=1", "/api/live-file?tid=1&path=/file", "/ws"])
		assert(auth.get(resource).status == HttpStatusCode.Unauthorized, resource);
}

unittest // Overlong project routes still navigate to login or the SPA.
{
	import ae.net.http.common : encodeUrlParameter;
	import std.array : replicate;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto path = "/" ~ "x".replicate(NAME_MAX + 1);
	auto redirect = auth.get(path);
	assert(redirect.status == HttpStatusCode.SeeOther);
	assert(redirect.headers.get("Location", "") == "/auth/login?next=" ~ encodeUrlParameter(path));

	auto cookie = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto index = auth.get(path, cookie);
	assert(index.status == HttpStatusCode.OK);
	assert(responseBody(index) == "<html>CyDo</html>");
}

unittest // Public PWA and login assets are available without a session, even while locked.
{
	foreach (credential; [testPassword(), Nullable!PasswordCredential.init])
	{
		auto auth = new AuthHttpFixture(credential, (password, saved) => false);
		foreach (pub; TransportAdapter.pwaPublicFiles)
			assert(auth.get("/" ~ pub).status == HttpStatusCode.OK, pub);
		assert(auth.get("/login.css").status == HttpStatusCode.OK);
		assert(auth.get("/logo-banner.svg").status == HttpStatusCode.OK);
		assert(auth.get("/assets/app.js").status == HttpStatusCode.Unauthorized);
	}
}

unittest // Every icon in the shipped manifest is accessible before login.
{
	import std.algorithm : canFind;
	import std.file : readText;
	import std.json : parseJSON;
	import std.process : environment;

	auto path = environment.get("CYDO_TEST_PWA_MANIFEST", "web/public/manifest.json");
	foreach (icon; parseJSON(readText(path))["icons"].array)
	{
		auto src = icon["src"].str;
		assert(src.startsWith("/") && TransportAdapter.pwaPublicFiles.canFind(src[1 .. $]), src);
	}
}

unittest // Login requires Origin and gives an error without a cookie on bad credentials.
{
	import std.algorithm : canFind;
	import cydo.web.request_policy : unsafeOriginText;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	auto noOrigin = requestOverUnixSocket(true, "/auth/login", auth.host, null, "POST", auth.gate,
		null, "password=correct");
	assert(noOrigin.status == HttpStatusCode.Forbidden);
	assert(responseBody(noOrigin) == unsafeOriginText);

	auto form = auth.get("/auth/login");
	assert(form.headers.get("Referrer-Policy", "") == "same-origin");
	auto wrong = auth.post("/auth/login", "password=wrong");
	assert(wrong.status == HttpStatusCode.Unauthorized);
	assert(wrong.headers.getAll("Set-Cookie").length == 0);
	assert(responseBody(wrong).canFind("Incorrect password.") && responseBody(wrong).canFind("<form"));
}

unittest // Direct HTTP and HTTPS proxy origins issue distinct cookies, both accepted on replay.
{
	import std.string : indexOf;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	string httpLogin() { return sessionCookie(auth.post("/auth/login", "password=correct")); }
	auto plain = httpLogin();
	assert(auth.get("/", plain).status == HttpStatusCode.OK);

	auto secure = sessionCookie(requestOverUnixSocket(true, "/auth/login", "cydo.example",
		"https://cydo.example", "POST", auth.gate, null, "password=correct"), true);
	assert(requestOverUnixSocket(true, "/", "cydo.example", null, "GET", auth.gate, secure)
		.status == HttpStatusCode.OK);

	auto logout = auth.post("/auth/logout", null, plain);
	assert(logout.status == HttpStatusCode.SeeOther);
	assert(logout.headers.getAll("Set-Cookie") == [
		plain[0 .. plain.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"]);
	assert(auth.get("/auth/status", plain).status == HttpStatusCode.Unauthorized);
	assert(auth.get("/", plain ~ "; " ~ secure).status == HttpStatusCode.OK);

	plain = httpLogin();
	logout = auth.post("/auth/logout", null, plain ~ "; " ~ secure);
	assert(logout.status == HttpStatusCode.SeeOther);
	auto expired = logout.headers.getAll("Set-Cookie");
	assert(expired.length == 2);
	import std.algorithm : canFind;
	assert(expired.canFind(plain[0 .. plain.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"));
	assert(expired.canFind(secure[0 .. secure.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0; Secure"));
	foreach (cookie; [plain, secure])
		assert(auth.get("/auth/status", cookie).status == HttpStatusCode.Unauthorized);
}

unittest // Authentication checks both Cookie fields and duplicate names.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto plain = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto live = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto secure = sessionCookie(requestOverUnixSocket(true, "/auth/login", auth.host,
		"https://" ~ auth.host, "POST", auth.gate, null, "password=correct"), true);

	assert(auth.post("/auth/logout", null, plain).status == HttpStatusCode.SeeOther);
	assert(auth.get("/auth/status", plain, secure).status == HttpStatusCode.NoContent,
		"a valid session in a second Cookie field must authenticate");
	assert(auth.get("/auth/status", live ~ "; " ~ plain).status == HttpStatusCode.NoContent,
		"a stale duplicate must not hide a valid session");
	assert(auth.get("/auth/status", plain ~ "; " ~ live).status == HttpStatusCode.NoContent,
		"a stale first token must not hide a later valid session");
}

static foreach (logout; [true, false])
{
	unittest // Logout and login rotation revoke every carried token.
	{
		auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
		auto first = sessionCookie(auth.post("/auth/login", "password=correct"));
		auto second = sessionCookie(auth.post("/auth/login", "password=correct"));
		auto secure = sessionCookie(requestOverUnixSocket(true, "/auth/login", auth.host,
			"https://" ~ auth.host, "POST", auth.gate, null, "password=correct"), true);

		auto duplicates = first ~ "; " ~ second;
		static if (logout)
		{
			auto response = auth.post("/auth/logout", null, duplicates, secure);
			assert(response.status == HttpStatusCode.SeeOther);
			assert(response.headers.getAll("Set-Cookie").length == 2,
				"logout must expire each carried name once");
		}
		else
		{
			auto replacement = sessionCookie(auth.post("/auth/login", "password=correct", duplicates, secure));
			assert(auth.get("/auth/status", replacement).status == HttpStatusCode.NoContent);
		}
		foreach (token; [first, second, secure])
			assert(auth.get("/auth/status", token).status == HttpStatusCode.Unauthorized,
				logout ? "logout must revoke every token" : "rotation must revoke every token");
	}
}

unittest // Locked submissions neither invoke verification nor use the peer's login budget.
{
	import std.algorithm : canFind;

	int verifications;
	auto auth = new AuthHttpFixture(Nullable!PasswordCredential.init, (password, saved) {
		verifications++;
		return password == "correct";
	});
	auto locked = auth.get("/auth/login");
	assert(locked.status == HttpStatusCode.OK);
	auto body = responseBody(locked);
	assert(body.canFind(`<code class="inline-code">cydo passwd</code>`));
	assert(body.canFind(`<code class="inline-code">cydo open</code>`));
	assert(body.canFind(`href="/login.css"`) && body.canFind(`src="/logo-banner.svg"`));
	assert(locked.headers.get("Content-Security-Policy", "").canFind("style-src 'self';"));
	assert(!body.canFind("<form") && !body.canFind(`type="password"`));

	foreach (attempt; 0 .. 20)
	{
		auto result = auth.post("/auth/login", "password=correct");
		assert(result.status == HttpStatusCode.Forbidden);
		assert(responseBody(result) == body);
	}
	assert(verifications == 0);

	auth.gate.setCredential(testPassword());
	assert(responseBody(auth.get("/auth/login")).canFind("<form"));
	sessionCookie(auth.post("/auth/login", "password=correct"));
	assert(verifications == 1);
}

unittest // A verifier already running at a credential swap cannot create a session.
{
	import ae.net.sync : ThreadAnchor;
	import std.algorithm : canFind;

	auto eventLoop = new ThreadAnchor;
	scope (exit) eventLoop.close();
	AuthGate gate;
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) {
		eventLoop.runWait({ gate.setCredential(testPassword("second")); });
		return true;
	});
	gate = auth.gate;

	auto result = auth.post("/auth/login", "password=correct");
	assert(result.status == HttpStatusCode.Unauthorized);
	assert(result.headers.getAll("Set-Cookie").length == 0);
	assert(responseBody(result).canFind("password was changed"));
}

unittest // The eleventh attempt from the same peer is rejected before verification.
{
	int verifications;
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) {
		verifications++;
		return false;
	});
	foreach (attempt; 0 .. 10)
		assert(auth.post("/auth/login", "password=wrong").status == HttpStatusCode.Unauthorized);
	assert(verifications == 10);

	auto limited = auth.post("/auth/login", "password=wrong");
	assert(limited.status == HttpStatusCode.TooManyRequests);
	assert(limited.headers.get("Retry-After", "").to!int > 0);
	assert(verifications == 10);
}

unittest // Log out everywhere disconnects a WebSocket authenticated with a different session.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto logoutCookie = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto response = requestOverUnixSocket(true, "/ws", auth.host, auth.origin, "GET",
		auth.gate, cookie, null, logoutCookie);
	assert(response.status == HttpStatusCode.SwitchingProtocols);
}

unittest // Only a persistent cookie is refreshed when an ordinary HTTP request touches a session.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	foreach (persistent; [false, true])
	{
		auto cookie = sessionCookie(auth.post("/auth/login",
			persistent ? "password=correct&persistent=on" : "password=correct"), false, persistent);
		enum resource = "/assets/missing.js";
		assert(auth.get(resource, cookie).headers.getAll("Set-Cookie").length == 0);

		auth.persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 7200;");
		auto touched = auth.get(resource, cookie);
		auto refreshed = persistent
			? [cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"] : [];
		assert(touched.headers.getAll("Set-Cookie") == refreshed);
		assert(auth.get(resource, cookie).headers.getAll("Set-Cookie").length == 0);
	}
}

version (unittest) private void assertAuthenticatedCachePolicy(
	string resource, HttpStatusCode status, string body = null, bool refresh = false, string location = null)
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	foreach (persistent; [false, true])
	{
		auto cookie = sessionCookie(auth.post("/auth/login",
			persistent ? "password=correct&persistent=on" : "password=correct"), false, persistent);
		auto response = auth.get(resource, cookie);
		assert(response.status == status, resource);
		if (body !is null)
			assert(responseBody(response) == body, resource);
		if (location !is null)
			assert(response.headers.get("Location", "") == location, resource);
		assert(response.headers.get("Cache-Control", "") == "no-store", resource);
		auto refreshed = persistent && refresh
			? [cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"] : [];
		assert(response.headers.getAll("Set-Cookie") == refreshed, resource);
	}
}

unittest // SPA fallback must not be cached.
{
	assertAuthenticatedCachePolicy("/projects/example", HttpStatusCode.OK, "<html>CyDo</html>", true);
}

unittest // Protected static assets must not be cached.
{
	assertAuthenticatedCachePolicy("/assets/app.js", HttpStatusCode.OK, "export {};");
}

unittest // Raw source must not be cached.
{
	assertAuthenticatedCachePolicy("/api/raw-source?tid=17&seq=0", HttpStatusCode.OK, `{"event":true}`);
}

unittest // Live-file lookup failures must not be cached.
{
	assertAuthenticatedCachePolicy("/api/live-file?tid=17&path=/missing", HttpStatusCode.NotFound, "Task not found");
}

unittest // Authenticated status must not be cached.
{
	assertAuthenticatedCachePolicy("/auth/status", HttpStatusCode.NoContent, null, true);
}

unittest // The login page's authenticated redirect must not be cached.
{
	assertAuthenticatedCachePolicy("/auth/login?next=/projects/example", HttpStatusCode.SeeOther,
		null, true, "/projects/example");
}

unittest // Authenticated WebSocket handshake errors must not be cached.
{
	assertAuthenticatedCachePolicy("/ws?without-upgrade", HttpStatusCode.BadRequest);
}

unittest // A rejected WebSocket handshake leaves renewal to the next HTTP request.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/auth/login", "password=correct&persistent=on"), false, true);
	auth.persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 7200;");

	auto rejected = auth.get("/ws?without-upgrade", cookie);
	assert(rejected.status == HttpStatusCode.BadRequest);
	assert(rejected.headers.getAll("Set-Cookie").length == 0);

	auto response = auth.get("/assets/missing.js", cookie);
	assert(response.headers.getAll("Set-Cookie") ==
		[cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"]);
}

unittest // Navigation and status can refresh the persistent cookie after a WebSocket touch.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/auth/login", "password=correct&persistent=on"), false, true);
	foreach (resource; ["/auth/status", "/"])
	{
		auth.persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 7200;");
		auto upgrade = requestOverUnixSocket(true, "/ws", auth.host, auth.origin, "GET", auth.gate, cookie);
		assert(upgrade.status == HttpStatusCode.SwitchingProtocols);
		assert(auth.get("/assets/missing.js", cookie).headers.getAll("Set-Cookie").length == 0);
		auto response = auth.get(resource, cookie);
		assert(response.status == (resource == "/" ? HttpStatusCode.OK : HttpStatusCode.NoContent));
		assert(response.headers.getAll("Set-Cookie") ==
			[cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"]);
	}
}

unittest // Launcher links start sessions while locked, expire, and are consumed once.
{
	import core.time : MonoTime;

	auto persistence = Persistence(":memory:");
	auto now = MonoTime.currTime();
	auto gate = new AuthGate(true, &persistence, Nullable!PasswordCredential.init, null, () => now);

	auto expired = gate.issueLink("/");
	now += 60.seconds;
	auto rejected = requestOverUnixSocket(true, "/auth/link?token=" ~ expired, "localhost",
		null, "GET", gate);
	assert(rejected.status == HttpStatusCode.SeeOther);
	assert(rejected.headers.get("Location", "") == "/auth/login");

	string previousCookie;
	foreach (tls; [false, true])
	{
		enum next = "/local/project?from=launcher";
		auto token = gate.issueLink(next);
		auto resource = "/auth/link?token=" ~ token;
		auto redeemed = requestOverUnixSocket(true, resource, "localhost", null, "GET",
			gate, previousCookie, null, null, null, tls);
		assert(redeemed.headers.get("Location", "") == next);
		assert(redeemed.headers.get("Referrer-Policy", "") == "no-referrer");
		assert(redeemed.headers.get("Cache-Control", "") == "no-store");
		auto cookie = sessionCookie(redeemed, tls, true);
		assert(requestOverUnixSocket(true, "/auth/status", "localhost", null, "GET", gate, cookie)
			.status == HttpStatusCode.NoContent);
		if (previousCookie.length)
			assert(requestOverUnixSocket(true, "/auth/status", "localhost", null, "GET", gate, previousCookie)
				.status == HttpStatusCode.Unauthorized);
		previousCookie = cookie;
		auto replayed = requestOverUnixSocket(true, resource, "localhost", null, "GET", gate);
		assert(replayed.status == HttpStatusCode.SeeOther);
		assert(replayed.headers.get("Location", "") == "/auth/login");
		assert(replayed.headers.getAll("Set-Cookie").length == 0);
	}
}

unittest // The sessions endpoints require authentication and can revoke only another session.
{
	import std.algorithm : canFind;
	import std.json : parseJSON;
	import std.string : indexOf;
	import cydo.auth : tokenHash;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	assert(auth.get("/auth/sessions").status == HttpStatusCode.Unauthorized);
	assert(auth.post("/auth/sessions/revoke", "id=unknown").status == HttpStatusCode.Unauthorized);

	auto current = sessionCookie(auth.post("/auth/login", "password=correct"));
	auto other = sessionCookie(auth.post("/auth/login", "password=correct&persistent=on"), false, true);
	auto response = auth.get("/auth/sessions", current);
	assert(response.status == HttpStatusCode.OK);
	auto body = responseBody(response);
	foreach (cookie; [current, other])
	{
		auto token = cookie[cookie.indexOf('=') + 1 .. $];
		assert(!body.canFind(token) && !body.canFind(tokenHash(token)));
	}
	auto sessions = parseJSON(body).array;
	assert(sessions.length == 2);
	assert(sessions[0]["current"].integer == 1 && sessions[0]["persistent"].integer == 0);
	assert(sessions[1]["current"].integer == 0 && sessions[1]["persistent"].integer == 1);
	auto currentId = "id=" ~ sessions[0]["id"].str;
	auto otherId = "id=" ~ sessions[1]["id"].str;
	assert(auth.post("/auth/sessions/revoke", currentId, current).status == HttpStatusCode.NotFound);
	assert(auth.get("/auth/status", current).status == HttpStatusCode.NoContent);
	assert(auth.post("/auth/sessions/revoke", otherId, current).status == HttpStatusCode.NoContent);
	assert(auth.get("/auth/status", other).status == HttpStatusCode.Unauthorized);
	assert(auth.get("/auth/status", current).status == HttpStatusCode.NoContent);
	assert(parseJSON(responseBody(auth.get("/auth/sessions", current))).array == sessions[0 .. 1]);
}
