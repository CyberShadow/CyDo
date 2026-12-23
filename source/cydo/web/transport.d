module cydo.web.transport;

import core.time : MonoTime, minutes, seconds;
version (unittest) import cydo.foundation.testing : HangGuard, TestDir, hangTimeout;

import cydo.runtime.launch.sandbox_materialization : runtimeDir;
import cydo.runtime.launch.types : RuntimeDirBase;
import std.conv : ConvException, to;
import core.stdc.limits : NAME_MAX, PATH_MAX;
import std.algorithm : any, canFind, splitter;
import std.file : attrIsDir, attrIsFile, exists, remove;
import std.logger : infof, warningf;
import std.path : buildPath;
import std.string : icmp, representation, startsWith;
import std.typecons : Nullable;

import ae.net.asockets : ConnectionAdapter, DisconnectType, IConnection, onNextTick, socketManager;
import ae.net.endpoint : SocketEndpoint;
import ae.net.http.common : HttpRequest, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : Acceptor, HttpServer, HttpServerConnection, HttpsServer;
import ae.net.http.websocket : PerMessageDeflate, WebSocketAdapter, accept;
import ae.sys.data : Data;
import ae.sys.dataset : bytes, joinData;
import ae.utils.compression.zlib;
import cydo.foundation.client : Client;
import cydo.web.client_hub : ClientHub;
import cydo.foundation.json : isOwnedJson, OwnedJSONFragment, JSONFragment, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise;

import cydo.foundation.platform.local_endpoint : listenLocalEndpoint, localEndpointConnector;
version (unittest) import cydo.foundation.platform.local_endpoint : LocalEndpoint;
import cydo.foundation.platform.path : existingPathAttributes;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.mcp.payloads : McpContentItem, McpContentResult, WaitTaskRequest;
import cydo.protocol : CatalogBase, CatalogConnect, TaskStatus, GitCommitSubjectsRequest;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.usage.capacity_evidence : UtcOffset, parseUtcOffsets;
import cydo.protocol : DraftImage, DraftImageUploadResponse, WebSocketAttemptStatus;
import cydo.workflow.usage.history : UsageHistoryQueries;
import cydo.workflow.git_view : GitCommitQuery, GitCommitFileQuery, validateGitReference, validateGitCommitFile,
	buildSubjectsCommand, maxGitSubjectsBodyBytes;
import cydo.workflow.show : showMaxBytes;
import cydo.web.auth_http : AuthGate;
import cydo.web.content;
import cydo.web.endpoints : EndpointKind, classifyEndpoint, pwaPublicFiles, webSocketResource;
import cydo.web.request_policy : Authority, OriginRule, checkRequestPolicy, parseHostHeader;
import cydo.web.tls : createHttpsServer, releaseHttpsContext;
import cydo.web.websocket_attempts : RecentWebSocketAttempts, isValidWebSocketAttempt;

version (unittest) import cydo.auth.credential : PasswordCredential;
version (unittest) import cydo.domain.storage.persistence : Durability;
version (unittest) import core.exception : AssertError;
version (unittest) import core.time : Duration, msecs;
version (unittest) import std.file : exists, remove, tempDir;
version (unittest) import std.format : format;
version (unittest) import std.process : thisProcessID;
version (unittest) import std.socket : AddressFamily, AddressInfo, ProtocolType,
	SocketType, UnixAddress;
version (unittest) import ae.net.asockets : SocketConnection, disconnectable;
version (unittest) import ae.net.http.client : Connector, HttpClient;
version (unittest) import ae.net.http.common : HttpResponse;
version (unittest) import ae.sys.timing : setTimeout;
version (unittest) import ae.sys.dataset : DataVec;
version (unittest) import ae.utils.array : asBytes;

package(cydo):

private enum webSocketCompressionLevel = 1;
private enum webSocketMaxMessageSize = 16 * 1024 * 1024;

// Keep idle connections open through intermediaries.
private enum webSocketPingInterval = 1.minutes;
// Match the project hang budget so event-loop stalls do not drop live clients.
private enum webSocketPongTimeout = 540.seconds;

// TODO: Remove once Phobos renders abstract UnixAddress names with a leading @
// (https://github.com/dlang/phobos/pull/11195).
private string renderUnixAddress(string name)
{
	return "unix:" ~ (name.length && name[0] == '\0' ? "@" ~ name[1 .. $] : name);
}

struct DraftImageUploadResult
{
	HttpStatusCode status;
	string reason;
	DraftImage image;
	long seq;
}

alias DraftImageUploadReady = void delegate(DraftImageUploadResult);

enum RawSourceLookupStatus
{
	ok,
	taskNotFound,
	seqOutOfRange,
	historyNotLoaded,
	historyLoadFailed,
	importOfferOwned,
}

struct RawSourceLookupResult
{
	RawSourceLookupStatus status = RawSourceLookupStatus.ok;
	string raw;
}

enum SandboxReadStatus
{
	ok,
	taskNotFound,
	fileNotFound,
	unavailable,
}

struct SandboxReadResult
{
	SandboxReadStatus status;
	string mediaType;
	immutable(ubyte)[] bytes;
	string reason;
	string etag;
}

enum SandboxWriteStatus { ok, taskNotFound, preconditionFailed, unavailable }

struct SandboxWriteResult
{
	SandboxWriteStatus status;
	string etag;
	string reason;
}

static assert(isOwnedJson!SandboxReadResult);
static assert(isOwnedJson!SandboxWriteResult);

alias SandboxWriteReady = void delegate(SandboxWriteResult);
alias LiveFileWrite = void delegate(int tid, string path, string ifMatch,
	immutable(ubyte)[] bytes, SandboxWriteReady ready);

enum WebSocketFeed { app, attention }

struct WebSocketCallbacks
{
	ClientHub hub;
	void delegate(Client ws, string frontendBuildId, WebSocketFeed feed, int focusTid, bool focusHistory, CatalogConnect catalog) onAccepted;
	void delegate(Client ws, string text) onMessage;
	void delegate(Client ws, string reason, DisconnectType type) onDisconnected;
}

struct McpCallbacks
{
	Promise!McpResult delegate(string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) dispatchTool;
	bool delegate(string tid) withholdToolResult;
	void delegate(string tid, McpResult result) onDeliveryFailed;
	void delegate(string tid, McpResult result) onDelivered;
	Promise!McpResult delegate(int target, ToolCallCancellation cancellation) waitTask;
}

alias RawSourceReady = void delegate(RawSourceLookupResult);
alias SandboxReadReady = void delegate(SandboxReadResult);
struct ContentFileResult
{
	bool ok;
	immutable(ubyte)[] bytes;
	string reason;
}

static assert(isOwnedJson!ContentFileResult);

alias ContentFileReady = void delegate(ContentFileResult);

struct GitRoutes
{
	void delegate(int tid, GitCommitQuery query, SandboxReadReady ready) commit;
	void delegate(int tid, GitCommitFileQuery query, SandboxReadReady ready) commitFile;
	void delegate(int tid, GitCommitSubjectsRequest request, SandboxReadReady ready) subjects;
}

struct ContentRoutes
{
	string host;
	string delegate(int tid) taskUnavailable;
	void delegate(int tid, string root, string relative, ContentFileReady ready) lookup;
	MonoTime delegate() clock;
}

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
	this(Acceptor acceptor)
	{
		super(acceptor);
	}

	override IConnection adaptConnection(IConnection transport)
	{
		return new McpConnection(transport);
	}
}

class TransportAdapter
{
	private HttpServer server_;
	private HttpServer mcpServer_;
	private string mcpSocketPath_;
	private string webDistDir_;
	private AuthGate auth_;
	private bool tls_;
	private WebSocketCallbacks websocketCallbacks_;
	private RecentWebSocketAttempts webSocketAttempts_;
	private void delegate(int tid, size_t seq, RawSourceReady ready) rawSourceLookup_;
	private void delegate(int tid, string path, SandboxReadReady ready) liveFileLookup_;
	private LiveFileWrite liveFileWrite_;
	private UsageHistoryQueries usageQueries_;
	private McpCallbacks mcpCallbacks_;
	private ContentRoutes content_;
	private GitRoutes git_;
	private Nullable!(Persistence.StoredDraftImage) delegate(int tid, string id) loadDraftImage_;
	private void delegate(int, string, string, string, immutable(ubyte)[], DraftImageUploadReady) uploadDraftImage_;
	private ContentGrants grants_;

	this(
		string webDistDir,
		WebSocketCallbacks websocketCallbacks,
		void delegate(int tid, size_t seq, RawSourceReady ready) rawSourceLookup,
		void delegate(int tid, string path, SandboxReadReady ready) liveFileLookup,
		McpCallbacks mcpCallbacks,
		AuthGate auth,
		ContentRoutes content = ContentRoutes.init,
		GitRoutes git = GitRoutes.init,
		Nullable!(Persistence.StoredDraftImage) delegate(int tid, string id) loadDraftImage = null,
		void delegate(int, string, string, string, immutable(ubyte)[], DraftImageUploadReady) uploadDraftImage = null,
		LiveFileWrite liveFileWrite = null,
		UsageHistoryQueries usageQueries = UsageHistoryQueries.init,
	)
	{
		webDistDir_ = webDistDir;
		websocketCallbacks_ = websocketCallbacks;
		rawSourceLookup_ = rawSourceLookup;
		liveFileLookup_ = liveFileLookup;
		liveFileWrite_ = liveFileWrite;
		usageQueries_ = usageQueries;
		mcpCallbacks_ = mcpCallbacks;
		auth_ = auth;
		content_ = content;
		git_ = git;
		loadDraftImage_ = loadDraftImage;
		uploadDraftImage_ = uploadDraftImage;
		if (content_.clock is null)
			content_.clock = () => MonoTime.currTime;
		auth_.onSessionsEnded = &grants_.revoke;
	}

	void startHttpServer(string identity, string keyOrPassword)
	{
		tls_ = !!(identity || keyOrPassword);
		if (tls_)
			server_ = createHttpsServer(identity, keyOrPassword);
		else
			server_ = new HttpServer();

		server_.handleRequest = &handleRequest;
		auth_.startSweep();
	}

	void stopHttpServer()
	{
		import std.array : array;
		import ae.net.asockets : disconnectable;

		if (server_ is null)
			return;
		stopAuthSweep();
		server_.close();
		// close() only disconnects idle connections. Cancel in-flight requests so the loop can drain.
		foreach (connection; server_.connections.iterator.array)
			if (connection.conn.state.disconnectable)
				connection.conn.disconnect("shutting down");
	}

	/// Release the TLS identity on process exit. Safe before startHttpServer completes.
	void releaseTlsContext()
	{
		if (auto https = cast(HttpsServer) server_)
			releaseHttpsContext(https);
	}

	/// Bind the HTTP server started by startHttpServer. A Unix socket path replaces
	/// a stale file, ignores the TCP port, and returns 0. Otherwise bind address:port
	/// ("*" means every address) and return the bound port.
	ushort listen(string unixSocket, string address, ushort port)
	{
		assert(server_ !is null);
		if (unixSocket !is null)
		{
			import std.path : absolutePath;
			import std.socket : AddressFamily, AddressInfo, ProtocolType, SocketType, UnixAddress;

			unixSocket = absolutePath(unixSocket);
			if (exists(unixSocket))
				remove(unixSocket);

			auto addr = new UnixAddress(unixSocket);
			server_.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType) 0, addr, unixSocket)]);
			foreach (endpoint; server_.localEndpoints)
			{
				auto bound = cast(SocketEndpoint) endpoint;
				assert(bound !is null);
				infof("CyDo server listening on %s", renderUnixAddress(bound.address.toString()));
			}
			return 0;
		}

		auto listenAddress = address == "*" ? null : address;
		auto boundPort = server_.listen(port, listenAddress);
		infof("CyDo server listening on %s://%s:%d", tls_ ? "https" : "http",
			listenAddress ? listenAddress : "*", boundPort);
		return boundPort;
	}

	void startMcpSocket(RuntimeDirBase runtimeBase)
	{
		auto endpoint = listenLocalEndpoint(runtimeDir(runtimeBase), "mcp.sock", (Acceptor acceptor) {
			auto server = new McpHttpServer(acceptor);
			server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
				if (request.resource == "/mcp/call" && request.method == "POST")
					handleMcpCall(request, conn);
				else if (request.resource == "/mcp/wait-task" && request.method == "POST")
					handleWaitTask(request, conn);
				else
				{
					auto response = new HttpResponseEx();
					response.setStatus(HttpStatusCode.NotFound);
					conn.sendResponse(response);
				}
			};
			return server;
		});
		mcpServer_ = endpoint.server;
		mcpSocketPath_ = endpoint.address;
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

	version (unittest) void setMcpServerForTest(HttpServer server)
	{
		mcpServer_ = server;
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

	private static bool isWebSocketUpgrade(HttpRequest request)
	{
		// Mirror the Upgrade header check in ae.net.http.websocket.accept.
		return request.headers.get("Upgrade", null).icmp("websocket") == 0;
	}

	private void handleRequest(HttpRequest request, HttpServerConnection conn)
	{
		auto hosts = request.headers.getAll("Host");
		auto host = hosts.length == 1 ? parseHostHeader(hosts[0]) : Nullable!Authority.init;
		if (!host.isNull && (host.get.host == loopbackContentHost || host.get.host == content_.host))
		{
			handleContentRequest(request, conn);
			return;
		}

		const endpoint = classifyEndpoint(request.path, request.method);
		if (endpoint.kind == EndpointKind.preview && (host.isNull || !validPreviewHost(host.get.host)))
		{
			auto response = new HttpResponseEx();
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText("Invalid preview Host"));
			return;
		}

		auto originRule = OriginRule.none;
		if (request.method == "GET" && endpoint.kind == EndpointKind.webSocket)
			originRule = OriginRule.matchIfPresent;
		else if (request.method != "GET" && request.method != "HEAD")
			originRule = OriginRule.required;
		auto rejection = checkRequestPolicy(hosts,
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
		auto resourceBytes = resource.representation;
		if (resourceBytes.canFind(cast(ubyte) '\\') || resourceBytes.canFind(cast(ubyte) 0)
			|| resourceBytes.splitter(cast(ubyte) '/').canFind("..".representation))
		{
			auto response = new HttpResponseEx();
			response.setStatus(HttpStatusCode.Forbidden);
			conn.sendResponse(response);
			return;
		}

		const upgrade = isWebSocketUpgrade(request);
		if (!upgrade)
		{
			with (EndpointKind)
				switch (endpoint.kind)
				{
					case publicFile:
						auto response = new HttpResponseEx();
						if (isStaticFile(resource))
						{
							response.serveFile(resource, webDistDir_);
							if (resource == "manifest.json")
								response.headers["Content-Type"] = "application/manifest+json";
						}
						else
							response.setStatus(HttpStatusCode.NotFound);
						conn.sendResponse(response);
						return;
					case loginPage, login, loginLink, authStatus, authSessions, revokeSession, logout, logoutAll:
						auth_.handleRequest(endpoint, request, conn, tls_);
						return;
					default:
						break;
				}
		}

		const servesFiles = endpoint.kind == EndpointKind.site || endpoint.kind == EndpointKind.asset;
		const staticFile = !upgrade && servesFiles && isStaticFile(resource);
		auto response = endpoint.kind == EndpointKind.webSocket ? null : new HttpResponseEx();
		Nullable!string session;
		if (auth_.enabled)
		{
			const navigation = !upgrade && endpoint.navigation && (resource == "index.html" || !staticFile);
			session = auth_.authenticate(request, response, navigation);
			if (session.isNull)
			{
				conn.sendResponse(auth_.reject(request, navigation));
				return;
			}
			if (response !is null)
				response.headers["Cache-Control"] = "no-store";
		}

		if (upgrade && endpoint.kind != EndpointKind.webSocket)
		{
			response.setStatus(HttpStatusCode.NotFound);
			conn.sendResponse(response);
			return;
		}

		with (EndpointKind)
			final switch (endpoint.kind)
			{
				case webSocket:
					handleWebSocket(request, conn, session);
					return;
				case webSocketAttempt:
					handleWebSocketAttemptRequest(request, conn, response);
					return;
				case rawSource:
					handleRawSourceRequest(request, conn, response);
					return;
				case liveFile:
					handleLiveFileRequest(request, conn, response);
					return;
				case usageHistory:
					handleUsageHistoryRequest(request, conn, response);
					return;
				case usageCapacity:
					handleUsageCapacityRequest(request, conn, response);
					return;
				case gitCommit, gitCommitFile:
					handleGitRequest(request, conn, response, endpoint.kind == gitCommit);
					return;
				case draftImage:
					handleDraftImageRequest(request, conn, response);
					return;
				case gitSubjects:
					handleGitSubjectsRequest(request, conn, response);
					return;
				case preview:
					handlePreviewRequest(request, conn, response, host.get, session);
					return;
				case site, asset, reserved:
					break;
				case publicFile, loginPage, login, loginLink, authStatus, authSessions, revokeSession, logout, logoutAll:
					assert(0, "Endpoint already handled");
			}

		if (staticFile)
			response.serveFile(resource, webDistDir_);
		else if (endpoint.kind == EndpointKind.site && resource != "index.html" && isStaticFile("index.html"))
			response.serveFile("index.html", webDistDir_);
		else
			response.setStatus(HttpStatusCode.NotFound);
		response.headers["Content-Security-Policy"] =
			"default-src 'self'; " ~
			"script-src 'self' 'wasm-unsafe-eval'; " ~
			"style-src 'self' 'unsafe-inline'; " ~
			"worker-src 'self'; " ~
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
		auto remaining = path.representation.splitter(cast(ubyte) '/');
		// Long route names can miss the filesystem and still resolve in the SPA.
		if (webDistDir_.length + path.length >= PATH_MAX
			|| remaining.any!(component => component.length == 0 || component.length > NAME_MAX))
			return false;

		// The deployment may link the dist root. Do not follow links inside it.
		auto prefix = webDistDir_;
		while (!remaining.empty)
		{
			prefix ~= cast(string) remaining.front;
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
		import std.algorithm : all;
		import std.ascii : isAlphaNum, isDigit;
		import std.conv : to;

		WebSocketFeed feed;
		int focusTid;
		bool focusHistory;
		CatalogConnect catalog;
		string frontendBuildId;
		WebSocketAdapter ws;
		try
		{
			auto parameters = request.urlParameters;
			foreach (value; parameters.valuesOf("feed"))
			{
				if (value != "attention" || feed == WebSocketFeed.attention)
					throw new Exception("Unknown WebSocket feed");
				feed = WebSocketFeed.attention;
			}
			foreach (value; parameters.valuesOf("focus"))
			{
				if (focusTid || !value.length || !value.all!isDigit)
					throw new Exception("Invalid WebSocket focus");
				focusTid = to!int(value);
				if (focusTid == 0)
					throw new Exception("Invalid WebSocket focus");
			}
			foreach (value; parameters.valuesOf("focus_history"))
			{
				if (focusHistory || !focusTid || value != "1")
					throw new Exception("Invalid WebSocket focus_history");
				focusHistory = true;
			}
			auto epochs = parameters.valuesOf("catalog_epoch");
			auto revisions = parameters.valuesOf("catalog_rev");
			if (epochs.length || revisions.length)
			{
				if (feed != WebSocketFeed.app || epochs.length != 1 || revisions.length != 1
					|| epochs[0].length != 32
					|| !epochs[0].all!(c => isDigit(c) || (c >= 'a' && c <= 'f'))
					|| !revisions[0].length || !revisions[0].all!isDigit)
					throw new Exception("Invalid WebSocket catalog base");
				catalog.base = Nullable!CatalogBase(CatalogBase(epochs[0], to!long(revisions[0])));
			}
			foreach (value; parameters.valuesOf("catalog_key"))
			{
				if (catalog.base.isNull || catalog.offeredKeyId.length || value.length != 16
					|| !value.all!(c => isDigit(c) || (c >= 'a' && c <= 'f')))
					throw new Exception("Invalid WebSocket catalog_key");
				catalog.offeredKeyId = value;
			}
			auto buildId = parameters.get("build_id", "");
			if (buildId.length <= 64 && buildId.representation.all!(c => isAlphaNum(c) || c == '_' || c == '-'))
				frontendBuildId = buildId;
			auto attempts = parameters.valuesOf("attempt");
			if (attempts.length)
			{
				if (attempts.length != 1 || !isValidWebSocketAttempt(attempts[0]))
					throw new Exception("Invalid WebSocket attempt");
				webSocketAttempts_.record(attempts[0]);
			}
			ws = accept(request, conn, PerMessageDeflate.negotiate, webSocketCompressionLevel,
				webSocketPingInterval, webSocketPongTimeout, webSocketMaxMessageSize);
		}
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
		auto client = websocketCallbacks_.hub.register(ws);
		catalog.key = auth_.catalogKey(session.isNull ? "" : session.get);
		websocketCallbacks_.onAccepted(client, frontendBuildId, feed, focusTid, focusHistory, catalog);
		if (feed == WebSocketFeed.attention)
			ws.handleReadData = (Data data) {
				ws.disconnect("Unexpected data on attention feed", DisconnectType.requested);
			};
		else
		{
			auto peer = conn.remoteAddressStr(null);
			ws.handleReadData = (Data data) {
				if (!session.isNull)
					auth_.touch(ws);
				auto text = cast(string) data.toGC();
				try
					websocketCallbacks_.onMessage(client, text);
				catch (Exception e)
				{
					import std.algorithm : min;

					warningf("Invalid WebSocket request from %s (first 512 bytes): %s\n%s",
						peer, text[0 .. min(text.length, 512)], e.toString());
					ws.disconnect("Invalid WebSocket request", DisconnectType.error);
				}
			};
		}
		ws.handleDisconnect = (string reason, DisconnectType type) {
			if (!session.isNull)
				auth_.unregister(ws);
			websocketCallbacks_.onDisconnected(client, reason, type);
			websocketCallbacks_.hub.unregister(client);
		};
	}

	private void handleWebSocketAttemptRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		response.headers["Cache-Control"] = "no-store";
		string[] attempts;
		try
			attempts = request.urlParameters.valuesOf("attempt");
		catch (Exception)
		{
			// Invalid percent encoding rejects the query just like an invalid attempt ID.
		}
		if (attempts.length != 1 || !isValidWebSocketAttempt(attempts[0]))
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText("Invalid WebSocket attempt"));
			return;
		}
		conn.sendResponse(response.serveData(
			toJson(WebSocketAttemptStatus(webSocketAttempts_.seen(attempts[0]))), "application/json"));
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
				case RawSourceLookupStatus.historyLoadFailed:
					response.setStatus(HttpStatusCode.InternalServerError);
					conn.sendResponse(response.serveData("Failed to load task history"));
					return;
				case RawSourceLookupStatus.importOfferOwned:
					response.setStatus(HttpStatusCode.Conflict);
					conn.sendResponse(response.serveData("This conversation is already open in another task."));
					return;
				case RawSourceLookupStatus.ok:
					break;
			}

			response.headers["X-Content-Type-Options"] = "nosniff";
			conn.sendResponse(response.serveData(result.raw !is null ? result.raw : "null", "application/json"));
		});
	}

	private static string singleHeader(HttpRequest request, string name)
	{
		auto values = request.headers.getAll(name);
		return values.length == 1 ? values[0] : null;
	}

	private void handleContentRequest(HttpRequest request, HttpServerConnection conn)
	{
		import std.array : join;

		auto response = new HttpResponseEx();
		void notFound()
		{
			foreach (name, value; contentHeaders(null))
				response.headers[name] = value;
			response.setStatus(HttpStatusCode.NotFound);
			conn.sendResponse(response);
		}

		auto path = request.method == "GET" ? parseContentPath(request.path) : Nullable!ContentPath.init;
		if (path.isNull)
		{
			notFound();
			return;
		}
		auto parsed = path.get;
		auto type = contentType(parsed.segments[$ - 1]);
		auto grant = grants_.lookup(parsed.token, content_.clock());
		if (!type.mediaType.length || grant.isNull)
		{
			notFound();
			return;
		}

		auto granted = grant.get;
		conn.conn.handleReadData = null;
		content_.lookup(granted.tid, granted.root, parsed.segments.join("/"),
			(ContentFileResult result) {
				if (!conn.connected)
					return;
				if (!result.ok)
				{
					infof("Content read for task %s failed: %s", granted.tid, result.reason);
					notFound();
					return;
				}
				if (grants_.use(parsed.token, content_.clock()).isNull)
				{
					notFound();
					return;
				}
				foreach (name, value; contentHeaders(granted.mainAuthority))
					response.headers[name] = value;
				auto disposition = contentDisposition(type, singleHeader(request, "Sec-Fetch-Dest"));
				if (disposition.length)
					response.headers["Content-Disposition"] = disposition;
				if (type.font)
					response.headers["Access-Control-Allow-Origin"] = "*";
				conn.sendResponse(response.serveData(Data(result.bytes), type.mediaType));
			});
	}

	private void handlePreviewRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response,
		Authority host, Nullable!string session)
	{
		import std.exception : enforce;
		import std.path : dirName;
		import std.utf : validate;

		void reply(string authority, string html)
		{
			foreach (name, value; wrapperHeaders(authority))
				response.headers[name] = value;
			conn.sendResponse(response.serveData(html));
		}

		auto site = singleHeader(request, "Sec-Fetch-Site");
		auto dest = singleHeader(request, "Sec-Fetch-Dest");
		if ((site != "same-origin" && site != "none")
			|| (dest != "iframe" && dest != "document"))
		{
			response.setStatus(HttpStatusCode.Forbidden);
			conn.sendResponse(response.serveText("Preview requires a same-origin browser navigation.\n"));
			return;
		}

		int tid;
		string path;
		try
		{
			auto params = request.urlParameters;
			tid = params.get("tid", "").to!int;
			path = params.get("path", "");
			validate(path);
			enforce!ConvException(validPreviewPath(path) && contentType(path).document,
				"Expected an absolute, normalized HTML or SVG path");
		}
		catch (Exception e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		auto authority = contentAuthority(host, content_.host);
		if (authority.isNull)
		{
			reply(null, renderWrapperDisabled(tid, path));
			return;
		}
		auto reason = content_.taskUnavailable(tid);
		if (reason.length)
		{
			reply(null, renderWrapperUnavailable(tid, path, reason));
			return;
		}

		auto token = grants_.mint(ContentScope(tid, path.dirName, formatAuthority(host), session.isNull ? null : session.get),
			content_.clock());
		auto contentHost = formatAuthority(authority.get);
		reply(contentHost, renderWrapper(contentHost, token, path));
	}

	private void handleUsageHistoryRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		import std.datetime : Clock;
		import std.exception : enforce;

		enum day = 86_400;
		string account;
		long from, toTime;
		response.headers["Cache-Control"] = "no-store";
		try
		{
			auto params = request.urlParameters;
			auto accounts = params.valuesOf("account");
			auto fromValues = params.valuesOf("from");
			auto toValues = params.valuesOf("to");
			enforce!ConvException(accounts.length == 1 && fromValues.length == 1 && toValues.length == 1,
				"Expected one account, from and to");
			account = accounts[0];
			from = fromValues[0].to!long;
			toTime = toValues[0].to!long;
			enforce!ConvException(from < toTime && cast(ulong) toTime - cast(ulong) from <= 400 * day
				&& toTime <= Clock.currTime.toUnixTime + day, "Invalid usage history range");
		}
		catch (ConvException e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		conn.sendResponse(response.serveData(toJson(usageQueries_.history(account, from, toTime)), "application/json"));
	}

	private void handleUsageCapacityRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		import std.exception : enforce;

		string account, row;
		UtcOffset[] utcOffsets;
		response.headers["Cache-Control"] = "no-store";
		try
		{
			auto params = request.urlParameters;
			auto accounts = params.valuesOf("account");
			auto rows = params.valuesOf("row");
			auto offsetValues = params.valuesOf("utcOffsets");
			enforce!ConvException(accounts.length == 1 && rows.length == 1 && offsetValues.length == 1,
				"Expected one account, row and utcOffsets");
			account = accounts[0];
			row = rows[0];
			utcOffsets = parseUtcOffsets(offsetValues[0]);
		}
		catch (ConvException e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		auto result = usageQueries_.capacity(account, row, utcOffsets);
		if (result.isNull)
		{
			response.setStatus(HttpStatusCode.NotFound);
			conn.sendResponse(response.serveText("Unknown usage row"));
			return;
		}
		conn.sendResponse(response.serveData(toJson(result.get), "application/json"));
	}

	private void handleLiveFileRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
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
			enforce!ConvException(!path.representation.canFind(cast(ubyte) 0), "The file path contains a NUL character");
		}
		catch (ConvException e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		if (request.method == "PUT")
			handleLiveFileWrite(request, conn, response, tid, path);
		else
			liveFileLookup_(tid, path, serveSandboxRead(conn, response, path));
	}

	private void handleLiveFileWrite(HttpRequest request, HttpServerConnection conn, HttpResponseEx response,
		int tid, string path)
	{
		import std.ascii : isHexDigit;
		import std.exception : enforce;
		import std.utf : validate;

		auto ifMatch = request.headers.getAll("If-Match");
		auto ifNoneMatch = request.headers.getAll("If-None-Match");
		if (!ifMatch.length && !ifNoneMatch.length)
		{
			response.setStatus(HttpStatusCode.PreconditionRequired);
			conn.sendResponse(response.serveText("A file write requires If-Match or If-None-Match"));
			return;
		}

		string tag;
		immutable(ubyte)[] body;
		try
		{
			enforce(ifMatch.length + ifNoneMatch.length == 1, "Expected exactly one file write precondition");
			if (ifMatch.length)
			{
				tag = ifMatch[0];
				enforce(tag.length == 73 && tag.startsWith(`"sha256-`) && tag[$ - 1] == '"'
					&& !tag[8 .. $ - 1].any!(c => !isHexDigit(c) || (c >= 'A' && c <= 'F')),
					"Expected a shown-file ETag in If-Match");
			}
			else
				enforce(ifNoneMatch[0] == "*", "Expected If-None-Match: *");

			enforce(request.data.bytes.length <= showMaxBytes, "The file exceeds the shown-file size limit");
			body = cast(immutable) request.data[].joinData().toGC();
			validate(cast(string) body);
		}
		catch (Exception e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		conn.conn.handleReadData = null;
		liveFileWrite_(tid, path, tag, body, (SandboxWriteResult result) {
			if (!conn.connected)
				return;
			final switch (result.status)
			{
			case SandboxWriteStatus.ok:
				response.setStatus(HttpStatusCode.NoContent);
				response.headers["ETag"] = result.etag;
				conn.sendResponse(response);
				return;
			case SandboxWriteStatus.taskNotFound:
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response.serveText("Task not found"));
				return;
			case SandboxWriteStatus.preconditionFailed:
				response.setStatus(HttpStatusCode.PreconditionFailed);
				conn.sendResponse(response.serveText("The file changed since you opened it"));
				return;
			case SandboxWriteStatus.unavailable:
				response.setStatus(HttpStatusCode.UnprocessableContent);
				conn.sendResponse(response.serveText(result.reason));
				return;
			}
		});
	}

	private void handleGitRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response,
		bool commitRoute)
	{
		int tid;
		GitCommitQuery commit;
		GitCommitFileQuery file;
		try
		{
			auto params = request.urlParameters;
			tid = params.get("tid", "").to!int;
			if (commitRoute)
			{
				commit = GitCommitQuery(params.get("hash", ""), params.valuesOf("repository"));
				validateGitReference(commit.hash, commit.repositories);
			}
			else
			{
				import std.exception : enforce;
				auto repositories = params.valuesOf("repository");
				enforce(repositories.length == 1, "expected one repository");
				auto oldPaths = params.valuesOf("old_path");
				enforce(oldPaths.length <= 1, "expected at most one old path");
				enforce(!oldPaths.length || oldPaths[0].length, "expected a non-empty relative git path without NUL");
				string required(string name)
				{
					auto values = params.valuesOf(name);
					enforce(values.length == 1, "expected one " ~ name);
					return values[0];
				}
				file = GitCommitFileQuery(repositories[0], params.get("commit", ""), params.get("path", ""),
					required("old_mode"), required("new_mode"), required("old_oid"), required("new_oid"),
					oldPaths.length ? oldPaths[0] : null);
				validateGitCommitFile(file);
			}
		}
		catch (Exception e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		auto ready = serveSandboxRead(conn, response);
		if (commitRoute)
			git_.commit(tid, commit, ready);
		else
			git_.commitFile(tid, file, ready);
	}

	private void handleGitSubjectsRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		import std.exception : enforce;
		int tid;
		GitCommitSubjectsRequest query;
		try
		{
			tid = request.urlParameters.get("tid", "").to!int;
			enforce(request.data.bytes.length <= maxGitSubjectsBodyBytes, "git subjects body exceeds 256 KiB");
			// Known limit: ae jsonParse gives absent fields their default values.
			query = jsonParse!GitCommitSubjectsRequest(cast(string) request.data[].joinData().toGC());
			buildSubjectsCommand(query);
		}
		catch (Exception e)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText(e.msg));
			return;
		}

		git_.subjects(tid, query, serveSandboxRead(conn, response));
	}

	private void handleDraftImageRequest(HttpRequest request, HttpServerConnection conn, HttpResponseEx response)
	{
		auto params = request.urlParameters;
		int tid;
		try
			tid = params.get("tid", "").to!int;
		catch (ConvException)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response.serveText("Expected a task id"));
			return;
		}

		auto id = params.get("id", "");
		if (request.method == "GET")
		{
			auto stored = loadDraftImage_(tid, id);
			if (stored.isNull)
			{
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response.serveText("Image not found"));
				return;
			}
			auto image = stored.get;
			serveSandboxRead(conn, response)(SandboxReadResult(SandboxReadStatus.ok,
				image.meta.media_type, cast(immutable) image.data));
			return;
		}

		conn.conn.handleReadData = null;
		uploadDraftImage_(tid, id, params.get("name", ""), request.headers.get("Content-Type", ""),
			cast(immutable) request.data[].joinData().toGC(), (DraftImageUploadResult result) {
				if (!conn.connected)
					return;
				if (result.status == HttpStatusCode.OK)
					conn.sendResponse(response.serveData(Data(toJson(DraftImageUploadResponse(result.image, result.seq)).representation), "application/json"));
				else
				{
					response.setStatus(result.status);
					conn.sendResponse(response.serveText(result.reason));
				}
			});
	}

	private SandboxReadReady serveSandboxRead(HttpServerConnection conn, HttpResponseEx response,
		string shownPath = null)
	{
		conn.conn.handleReadData = null;
		return (SandboxReadResult result) {
			if (!conn.connected)
				return;
			final switch (result.status)
			{
			case SandboxReadStatus.ok:
				response.headers["X-Content-Type-Options"] = "nosniff";
				response.headers["Content-Security-Policy"] = "sandbox; default-src 'none'";
				response.headers["Cache-Control"] = "no-store";
				if (result.etag.length)
					response.headers["ETag"] = result.etag;
				// Only a directory listing is JSON; no shown file has that type.
				if (shownPath !is null && result.mediaType != "application/json")
					foreach (name, value; shownFileHeaders(shownPath, result.mediaType))
						response.headers[name] = value;
				conn.sendResponse(response.serveData(Data(result.bytes), result.mediaType));
				return;
			case SandboxReadStatus.taskNotFound:
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response.serveText("Task not found"));
				return;
			case SandboxReadStatus.fileNotFound:
				response.setStatus(HttpStatusCode.NotFound);
				conn.sendResponse(response.serveText("File does not exist"));
				return;
			case SandboxReadStatus.unavailable:
				response.setStatus(HttpStatusCode.UnprocessableContent);
				break;
			}
			conn.sendResponse(response.serveText(result.reason));
		};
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
		catch (Exception e)
		{
			warningf("Rejected malformed MCP tool request: %s", e.msg);
			conn.sendResponse(response.serveData(
				`{"content":[{"type":"text","text":"Invalid request"}],"isError":true}`));
			return;
		}

		auto tid = call.tid;
		auto cancellation = new ToolCallCancellation;
		auto observed = cancelOnDisconnect(conn, cancellation);

		void finishDelivery(McpResult result, bool delivered)
		{
			assert(!deliveryFinalized);
			deliveryFinalized = true;
			onNextTick(socketManager, () {
				if (delivered)
					mcpCallbacks_.onDelivered(tid, result);
				else
					mcpCallbacks_.onDeliveryFailed(tid, result);
			});
		}

		void discardResult(McpResult result)
		{
			if (result.settleDelivery !is null)
				onNextTick(socketManager, () { result.settleDelivery(false); });
		}

		mcpCallbacks_.dispatchTool(call.tool, tid, call.item_id, call.args, cancellation).then((McpResult result) {
			if (!conn.connected)
			{
				finishDelivery(result, false);
				return;
			}
			observed.onPendingCallDisconnect = null;
			if (mcpCallbacks_.withholdToolResult(tid))
			{
				discardResult(result);
				return;
			}
			sendMcpResult(conn, response, result);
			finishDelivery(result, true);
		}).except((Exception e) {
			onNextTick(socketManager, () { throw e; });
		}).ignoreResult();
	}

	private void handleWaitTask(HttpRequest request, HttpServerConnection conn)
	{
		auto response = new HttpResponseEx();
		response.headers["Content-Type"] = "application/json";

		WaitTaskRequest wait;
		try
			wait = jsonParse!WaitTaskRequest(cast(string) request.data[].joinData().toGC());
		catch (Exception e)
		{
			warningf("Rejected malformed task wait request: %s", e.msg);
			sendMcpResult(conn, response, McpResult("Invalid request", true));
			return;
		}

		auto cancellation = new ToolCallCancellation;
		auto observed = cancelOnDisconnect(conn, cancellation);
		mcpCallbacks_.waitTask(wait.target, cancellation).then((McpResult result) {
			// The client may have left between the task ending and this callback.
			if (!conn.connected)
				return;
			observed.onPendingCallDisconnect = null;
			sendMcpResult(conn, response, result);
		}).except((Exception e) {
			onNextTick(socketManager, () { throw e; });
		}).ignoreResult();
	}

	private McpConnection cancelOnDisconnect(HttpServerConnection conn, ToolCallCancellation cancellation)
	{
		auto observed = cast(McpConnection) conn.timer.next;
		observed.onPendingCallDisconnect = () {
			observed.onPendingCallDisconnect = null;
			cancellation.cancel();
		};
		return observed;
	}

	private void sendMcpResult(HttpServerConnection conn, HttpResponseEx response, McpResult result)
	{
		auto resultJson = toJson(McpContentResult(
			[McpContentItem("text", result.text)],
			result.isError,
			JSONFragment(result.structuredContent.json),
		));
		conn.sendResponse(response.serveData(resultJson));
	}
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

version (unittest) private LocalEndpoint startMcpTransportTestServer(
	TransportAdapter adapter, string directory,
	void delegate(HttpRequest, HttpServerConnection) afterRequest = null)
{
	auto endpoint = listenLocalEndpoint(directory, "s", (Acceptor acceptor) {
		auto server = new McpHttpServer(acceptor);
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			assert(request.resource == "/mcp/call");
			adapter.handleMcpCall(request, conn);
			if (afterRequest)
				afterRequest(request, conn);
		};
		return server;
	});
	assert(endpoint.address == buildPath(directory, "s"));
	return endpoint;
}

version (unittest) private void assertMcpDispatchFailureIsTerminal(bool throwInFulfillment)
{
	import std.exception : collectException;

	auto scenario = throwInFulfillment ? "callback" : "rejection";
	auto scratch = TestDir("w");

	auto failure = new Exception("simulated MCP " ~ scenario ~ " failure");
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(
			dispatchTool: (string tool, string tid, string itemId, JSONFragment args, ToolCallCancellation cancellation) {
				auto promise = new Promise!McpResult;
				if (throwInFulfillment)
					promise.fulfill(McpResult("unused", false));
				else
					promise.reject(failure);
				return promise;
			},
			withholdToolResult: (string) {
				if (throwInFulfillment)
					throw failure;
				return false;
			},
			onDeliveryFailed: (string, McpResult) {},
			onDelivered: (string, McpResult) {},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);

	auto endpoint = startMcpTransportTestServer(adapter, scratch.path);
	auto server = endpoint.server;
	HttpResponse observedResponse;
	auto client = new HttpClient(2.seconds, localEndpointConnector(endpoint.address));
	client.handleResponse = (HttpResponse response, string reason) {
		if (response !is null)
			observedResponse = response;
		server.close();
	};
	client.request(mcpTransportTestRequest());

	auto escaped = collectException(socketManager.loop());
	// Let the client observe any response already queued, or time out.
	if (escaped !is null)
		socketManager.loop();
	assert(observedResponse is null, "An MCP dispatch failure must leave the client without a response");
	assert(escaped is failure);
}

version (unittest) private void abortTestConnection(IConnection connection)
{
	if (connection.state.disconnectable)
		connection.disconnect("test checkpoint timed out", DisconnectType.error);
}

version (unittest) private void assertHeldTaskWait(bool clientLeaves)
{
	auto scratch = TestDir("w");

	auto held = new Promise!McpResult;
	ToolCallCancellation heldCancellation;
	int heldTarget;
	HttpServer server;
	HttpClient client;
	HttpResponse observedResponse;
	HangGuard guard;
	auto adapter = new TransportAdapter(
		"",
		WebSocketCallbacks.init,
		null,
		null,
		McpCallbacks(waitTask: (int target, ToolCallCancellation cancellation) {
			heldTarget = target;
			heldCancellation = cancellation;
			cancellation.onCancel({
				guard.cancel();
				server.close();
			});
			// Answer, or lose the client, once the request is held.
			onNextTick(socketManager, {
				if (clientLeaves)
					client.disconnect("simulated client disconnect");
				else
					held.fulfill(McpResult("completed"));
			});
			return held;
		}),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);
	auto endpoint = listenLocalEndpoint(scratch.path, "s", (Acceptor acceptor) {
		auto mcp = new McpHttpServer(acceptor);
		mcp.handleRequest = &adapter.handleWaitTask;
		return mcp;
	});
	server = endpoint.server;
	auto connector = localEndpointConnector(endpoint.address);
	client = new HttpClient(Duration.zero, connector);
	guard = HangGuard("held task wait", {
		abortTestConnection(connector.getConnection());
		server.close();
	});
	scope (exit) guard.cancel();
	client.handleResponse = (HttpResponse response, string reason) {
		observedResponse = response;
		if (!clientLeaves)
		{
			guard.cancel();
			server.close();
		}
	};
	auto request = new HttpRequest();
	request.resource = "/mcp/wait-task";
	request.method = "POST";
	request.headers["Host"] = "localhost";
	request.data = DataVec(Data(`{"target":17}`.asBytes));
	client.request(request);

	socketManager.loop();
	guard.assertNotFired();

	assert(heldTarget == 17);
	if (clientLeaves)
		assert(heldCancellation.cancelled && observedResponse is null);
	else
	{
		assert(!heldCancellation.cancelled);
		auto result = (cast(string) observedResponse.getContent().toGC()).jsonParse!McpContentResult;
		assert(!result.isError && result.content[0].text == "completed");
	}
}

@("A held task wait request is answered later")
unittest
{
	assertHeldTaskWait(false);
}

@("A client disconnect cancels a held task wait request")
unittest
{
	assertHeldTaskWait(true);
}

version (unittest) private void assertMcpDisconnectedClientFailsDelivery(bool settleBeforeDisconnect)
{
	auto scratch = TestDir("w");

	int deliveryFailedCalls;
	int deliveredCalls;
	int responseCalls;
	bool cancelledBeforeSettlement;
	bool deliveryCalledBeforeSettlement;
	auto dispatchPromise = new Promise!McpResult;
	ToolCallCancellation dispatchCancellation;
	HttpServer server;
	HttpClient client;
	HangGuard guard;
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
			withholdToolResult: (string) => false,
			onDeliveryFailed: (string, McpResult result) {
				if (guard.fired)
					return;
				deliveryFailedCalls++;
				guard.cancel();
				server.close();
			},
			onDelivered: (string, McpResult result) {
				deliveredCalls++;
			},
		),
		new AuthGate(false, null, Nullable!PasswordCredential.init),
	);
	auto endpoint = startMcpTransportTestServer(adapter, scratch.path,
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

			void fulfillAfterClientDisconnect()
			{
				if (guard.fired)
					return;
				if (conn.connected)
				{
					setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
					return;
				}
				cancelledBeforeSettlement = dispatchCancellation.cancelled;
				deliveryCalledBeforeSettlement = deliveryFailedCalls != 0 || deliveredCalls != 0;
				dispatchPromise.fulfill(McpResult("unused", false));
			}
			client.disconnect("simulated client disconnect");
			setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
		});
	server = endpoint.server;
	auto connector = localEndpointConnector(endpoint.address);
	client = new HttpClient(Duration.zero, connector);
	client.handleResponse = (HttpResponse response, string reason) {
		if (response)
			responseCalls++;
	};
	guard = HangGuard("MCP disconnect and failed delivery", {
		abortTestConnection(connector.getConnection());
		server.close();
	});
	scope (exit) guard.cancel();
	client.request(mcpTransportTestRequest());

	socketManager.loop();
	guard.assertNotFired();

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
	import ae.net.asockets : TimeoutAdapter;

	static class WithheldResponseClient : HttpClient
	{
		TimeoutAdapter idle;

		this(Connector connector)
		{
			super(Duration.zero, connector);
		}

		override IConnection adaptConnection(IConnection conn)
		{
			idle = new TimeoutAdapter(conn);
			return idle;
		}
	}

	auto scratch = TestDir("w");

	int failedSettlements;
	int deliveryFailedCalls;
	int deliveredCalls;
	string dispatchedItemId;
	ToolCallCancellation dispatchCancellation;
	WithheldResponseClient withheldClient;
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
				promise.fulfill(McpResult("tool output", false, OwnedJSONFragment.init, (bool delivered) {
					assert(!delivered);
					failedSettlements++;
				}));
				return promise;
			},
			withholdToolResult: (string) {
				if (withholdResponse)
					withheldClient.idle.setIdleTimeout(2.seconds);
				return withholdResponse;
			},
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

	auto endpoint = startMcpTransportTestServer(adapter, scratch.path);
	auto server = endpoint.server;
	auto connector = localEndpointConnector(endpoint.address);
	withheldClient = withholdResponse ? new WithheldResponseClient(connector) : null;
	HttpClient client = withheldClient ? withheldClient : new HttpClient(Duration.zero, connector);
	HttpResponse observedResponse;
	string disconnectReason;
	auto guard = HangGuard("settled MCP dispatch response or client idle expiry", {
		abortTestConnection(connector.getConnection());
		server.close();
	});
	scope (exit) guard.cancel();
	client.handleResponse = (HttpResponse response, string reason) {
		if (guard.fired)
			return;
		guard.cancel();
		observedResponse = response;
		disconnectReason = reason;
		server.close();
	};
	client.request(mcpTransportTestRequest());

	socketManager.loop();
	guard.assertNotFired();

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
		auto body = cast(string) observedResponse.getContent().toGC();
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
	auto scratch = TestDir("w");

	int deliveryFailedCalls;
	int deliveredCalls;
	int responseCalls;
	bool drainObserverRan;
	HttpClient client;
	HangGuard guard;
	HttpResponse observedResponse;
	auto dispatchPromise = new Promise!McpResult;

	void throwFromCleanup()
	{
		if (guard.fired)
			return;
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
			withholdToolResult: (string) => false,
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
	auto endpoint = startMcpTransportTestServer(adapter, scratch.path,
		(HttpRequest request, HttpServerConnection conn) {
			if (delivered)
				return;

			void fulfillAfterClientDisconnect()
			{
				if (guard.fired)
					return;
				if (conn.connected)
				{
					setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
					return;
				}
				dispatchPromise.fulfill(McpResult("unused", false));
			}
			client.disconnect("simulated client disconnect");
			setTimeout(&fulfillAfterClientDisconnect, 1.msecs);
		});
	auto server = endpoint.server;
	auto connector = localEndpointConnector(endpoint.address);
	client = new HttpClient(Duration.zero, connector);
	guard = HangGuard("MCP delivery cleanup failure and client completion", {
		abortTestConnection(connector.getConnection());
		server.close();
	});
	scope (exit) guard.cancel();
	client.handleResponse = (HttpResponse response, string reason) {
		if (guard.fired)
			return;
		if (response)
		{
			responseCalls++;
			observedResponse = response;
		}
		if (delivered)
		{
			guard.cancel();
			server.close();
		}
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

	guard.assertNotFired();
	if (!delivered)
		guard.cancel();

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

	guard.assertNotFired();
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
	import std.string : indexOf, splitLines;
	import std.uni : toLower;

	auto scratch = TestDir("w");
	auto socketPath = buildPath(scratch.path, "s");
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
			client.send(Data(("HEAD /_/api/raw-source?tid=2&seq=0 HTTP/1.1\r\n"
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

	auto server = new HttpServer(hangTimeout);
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		adapter.handleRawSourceRequest(request, conn, new HttpResponseEx());
	};
	server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);

	string received;
	client.handleConnect = {
		client.send(Data(("GET /_/api/raw-source?tid=1&seq=0 HTTP/1.1\r\n"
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
	auto headerEnd = received.indexOf("\r\n\r\n");
	assert(headerEnd > 0 && headerEnd < second, received);
	auto headers = received[0 .. headerEnd].splitLines;
	assert(headers.any!(line => line.toLower.startsWith("content-type: ")
		&& line["content-type: ".length .. $] == "application/json"), received);
	assert(headers.any!(line => line.toLower == "x-content-type-options: nosniff"), received);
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

@("A malformed MCP tool request is rejected with one warning naming the parse error")
unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;

	enum invalidJson = "{";
	static struct Probe { string tid; }
	auto parseError = collectException(jsonParse!Probe(invalidJson));
	assert(parseError !is null);

	auto scratch = TestDir("w");
	auto adapter = new TransportAdapter("", WebSocketCallbacks.init, null, null,
		McpCallbacks.init, new AuthGate(false, null, Nullable!PasswordCredential.init));
	auto endpoint = startMcpTransportTestServer(adapter, scratch.path);
	auto server = endpoint.server;

	auto log = new DiagnosticTestLogger(LogLevel.warning);
	auto previousLog = stdThreadLocalLog;
	stdThreadLocalLog = log;
	scope (exit) stdThreadLocalLog = previousLog;

	HttpResponse observedResponse;
	auto client = new HttpClient(hangTimeout, localEndpointConnector(endpoint.address));
	client.handleResponse = (HttpResponse response, string reason) {
		observedResponse = response;
		server.close();
	};
	auto request = mcpTransportTestRequest();
	request.data = DataVec(Data(invalidJson.asBytes));
	client.request(request);

	socketManager.loop();

	assert(observedResponse !is null);
	auto result = (cast(string) observedResponse.getContent().toGC()).jsonParse!McpContentResult;
	assert(result.isError);
	assert(result.content.length == 1 && result.content[0].text == "Invalid request");
	assert(log.messages.length == 1, format!"%s"(log.messages));
	assert(log.messages[0].canFind(parseError.msg), log.messages[0]);
}

version (linux) unittest // An empty Unix socket path requests a connectable abstract address.
{
	import std.socket : Socket;

	auto gate = new AuthGate(false, null, Nullable!PasswordCredential.init);
	auto adapter = new TransportAdapter("", WebSocketCallbacks.init, null, null, McpCallbacks.init, gate);
	adapter.startHttpServer(null, null);
	scope (exit) adapter.server_.close();

	string path = "socket"[0 .. 0];
	assert(path !is null && path.length == 0);
	auto port = adapter.listen(path, "127.0.0.1", 0);
	assert(port == 0);
	auto endpoints = adapter.server_.localEndpoints;
	assert(endpoints.length == 1);
	auto endpoint = cast(SocketEndpoint) endpoints[0];
	assert(endpoint !is null);
	auto bound = endpoint.address;
	assert(bound.addressFamily == AddressFamily.UNIX);

	auto client = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	scope (exit) client.close();
	client.connect(bound);

	auto rendered = renderUnixAddress(bound.toString());
	assert(rendered.startsWith("unix:@"), rendered);
	assert(!rendered.canFind('\0'));
}

unittest // Pathname socket addresses retain their path when rendered.
{
	assert(renderUnixAddress("/run/cydo/http.sock") == "unix:/run/cydo/http.sock");
}

version (unittest) package(cydo) struct WebSocketTestObserver
{
	ClientHub hub;
	void delegate(Client ws, string frontendBuildId) onAccepted;
	void delegate(Client ws, string reason, DisconnectType type) onDisconnected;
	void delegate(Client ws, string text) onMessage;
}

version (unittest) package(cydo) HttpResponse requestOverUnixSocket(
	bool authEnabled, string resource, string host, string origin = null, string method = "GET",
	AuthGate gate = null, string cookie = null, string body = null, string logoutAllCookie = null,
	string extraCookieField = null, bool tls = false, string* acceptedBuildId = null, GitRoutes git = GitRoutes.init,
	string contentType = "application/x-www-form-urlencoded", string fixtureParent = null,
	bool webSocketUpgrade = false, string webSocketPayload = null,
	PerMessageDeflate deflateMode = PerMessageDeflate.negotiate,
	WebSocketTestObserver observer = WebSocketTestObserver.init, int* acceptedFocusTid = null,
	RawSourceLookupStatus rawSourceStatus = RawSourceLookupStatus.ok,
	LiveFileWrite liveFileWrite = null, string ifMatch = null, string ifNoneMatch = null, string clientMessage = null,
	bool* acceptedFocusHistory = null, Nullable!CatalogBase* acceptedCatalogBase = null,
	CatalogConnect* acceptedCatalog = null)
{
	import std.file : mkdir, mkdirRecurse, rmdirRecurse, write;
	import cydo.foundation.testing : TestDir;

	const upgrade = webSocketUpgrade || resource == webSocketResource || acceptedBuildId !is null || acceptedFocusTid !is null || acceptedFocusHistory !is null
		|| acceptedCatalogBase !is null || acceptedCatalog !is null;
	assert(upgrade || (observer.onAccepted is null && observer.onDisconnected is null
		&& observer.onMessage is null && clientMessage is null),
		"A WebSocket observer requires an upgrade request");
	assert(webSocketPayload is null || logoutAllCookie is null,
		"WebSocket payload and logout use different disconnect paths");

	TestDir fixture;
	if (fixtureParent is null)
	{
		fixture = TestDir("http");
		fixtureParent = fixture.path;
	}
	auto webDistDir = buildPath(fixtureParent, "dist");
	mkdir(webDistDir);
	scope (exit) rmdirRecurse(webDistDir);
	write(buildPath(webDistDir, "index.html"), "<html>CyDo</html>");
	mkdirRecurse(buildPath(webDistDir, "_", "assets"));
	write(buildPath(webDistDir, "_", "assets", "app.js"), "export {};");
	foreach (pub; pwaPublicFiles)
		write(buildPath(webDistDir, pub), pub == "manifest.json" ? `{"name":"CyDo"}` : "asset");

	auto persistence = Persistence(":memory:", Durability.fast);
	if (gate is null)
		gate = new AuthGate(authEnabled, &persistence, Nullable!PasswordCredential.init);

	int accepted;
	string websocketDisconnectReason;
	bool logoutCompleted;
	void delegate() finishLogout;
	void delegate() finishDisconnect;
	auto callbacks = WebSocketCallbacks(observer.hub is null ? new ClientHub : observer.hub);
	callbacks.onAccepted = (Client ws, string frontendBuildId, WebSocketFeed feed, int focusTid, bool focusHistory, CatalogConnect catalog) {
		accepted++;
		if (observer.onAccepted !is null)
			observer.onAccepted(ws, frontendBuildId);
		if (acceptedBuildId !is null)
			*acceptedBuildId = frontendBuildId;
		if (webSocketPayload !is null)
			callbacks.hub.reply(ws, Data(webSocketPayload.representation));
		if (acceptedFocusTid !is null)
			*acceptedFocusTid = focusTid;
		if (acceptedFocusHistory !is null)
			*acceptedFocusHistory = focusHistory;
		if (acceptedCatalogBase !is null)
			*acceptedCatalogBase = catalog.base;
		if (acceptedCatalog !is null)
			*acceptedCatalog = catalog;
	};
	callbacks.onMessage = (Client ws, string text) {
		assert(observer.onMessage !is null, "Unexpected client message in the WebSocket request fixture");
		observer.onMessage(ws, text);
	};
	callbacks.onDisconnected = (Client ws, string reason, DisconnectType type) {
		websocketDisconnectReason = reason;
		if (observer.onDisconnected !is null)
			observer.onDisconnected(ws, reason, type);
		if (finishDisconnect !is null)
			onNextTick(socketManager, finishDisconnect);
		if (logoutCompleted)
			finishLogout();
	};
	auto adapter = new TransportAdapter(webDistDir ~ "/", callbacks,
		(int tid, size_t seq, RawSourceReady ready) {
			assert(tid == 17 && seq == 0);
			ready(RawSourceLookupResult(rawSourceStatus, rawSourceStatus == RawSourceLookupStatus.ok ? `{"event":true}` : null));
		},
		(int tid, string path, SandboxReadReady ready) {
			assert(tid == 17 && path == "/missing");
			ready(SandboxReadResult(SandboxReadStatus.taskNotFound));
		}, McpCallbacks.init, gate, ContentRoutes.init, git, liveFileWrite: liveFileWrite);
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

	if (ifMatch !is null)
		request.headers["If-Match"] = ifMatch;
	if (ifNoneMatch !is null)
		request.headers["If-None-Match"] = ifNoneMatch;

	if (cookie !is null)
		request.headers["Cookie"] = cookie;
	if (extraCookieField !is null)
		request.headers.add("Cookie", extraCookieField);
	if (body !is null)
	{
		request.headers["Content-Type"] = contentType;
		request.data = DataVec(Data(body.asBytes));
	}

	import ae.net.http.websocket : WebSocketClient;

	HttpResponse observedResponse;
	string disconnectReason;
	auto connector = localEndpointConnector(socketPath);
	auto connection = connector.getConnection();
	IConnection logoutConnection;
	auto guard = HangGuard(method ~ " " ~ resource ~ (logoutAllCookie is null
		? " response or upgrade" : " upgrade, logout response and WebSocket disconnect"), {
		abortTestConnection(connection);
		if (logoutConnection !is null)
			abortTestConnection(logoutConnection);
		adapter.stopAuthSweep();
		server.close();
	});
	scope (exit) guard.cancel();
	auto finish = (HttpResponse response, string reason) {
		if (guard.fired)
			return;
		guard.cancel();
		observedResponse = response;
		disconnectReason = reason;
		adapter.stopAuthSweep();
		server.close();
	};

	HttpResponse logoutResponse;
	string logoutDisconnectReason;
	string receivedPayload;
	if (upgrade)
	{
		auto wsClient = new WebSocketClient(Duration.zero, connector);
		wsClient.handleResponse = finish;
		wsClient.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
			connection = ws;
			void disconnectClient()
			{
				if (observer.onDisconnected !is null)
					finishDisconnect = () { finish(response, null); };
				ws.disconnect();
				if (observer.onDisconnected is null)
					finish(response, null);
			}
			if (webSocketPayload !is null)
			{
				ws.handleReadData = (Data data) {
					receivedPayload = cast(string) data.toGC();
					disconnectClient();
				};
				return;
			}
			if (clientMessage !is null)
			{
				ws.handleReadData = (Data) {};
				ws.handleDisconnect = (string, DisconnectType) { finish(response, null); };
				ws.send(Data(clientMessage.representation));
				return;
			}
			if (logoutAllCookie is null)
				return disconnectClient();
			// Read the socket like a real client, so the server's close frame is received.
			ws.handleReadData = (Data) { assert(false, "Unexpected data frame"); };
			auto logout = new HttpRequest();
			logout.resource = "/_/auth/logout-all";
			logout.method = "POST";
			logout.headers["Host"] = host;
			logout.headers["Origin"] = origin;
			logout.headers["Cookie"] = logoutAllCookie;
			finishLogout = () { finish(response, null); };
			auto logoutConnector = localEndpointConnector(socketPath);
			logoutConnection = logoutConnector.getConnection();
			auto logoutClient = new HttpClient(Duration.zero, logoutConnector);
			logoutClient.handleResponse = (HttpResponse result, string reason) {
				if (guard.fired)
					return;
				logoutResponse = result;
				logoutDisconnectReason = reason;
				logoutCompleted = true;
				if (websocketDisconnectReason !is null)
					finishLogout();
			};
			logoutClient.request(logout);
		};
		wsClient.upgradeRequest(request, deflateMode, -1,
			webSocketPingInterval, webSocketPongTimeout);
	}
	else
	{
		auto client = new HttpClient(Duration.zero, connector);
		client.handleResponse = finish;
		client.request(request);
	}
	socketManager.loop();
	guard.assertNotFired();

	assert(observedResponse !is null,
		format!"%s %s produced no HTTP response: %s"(method, resource, disconnectReason));
	if (logoutAllCookie !is null)
	{
		assert(logoutResponse !is null && logoutResponse.status == HttpStatusCode.SeeOther,
			logoutDisconnectReason);
		assert(accepted == 1);
		assert(websocketDisconnectReason == "session ended", websocketDisconnectReason);
	}
	else
		assert(accepted == (observedResponse.status == HttpStatusCode.SwitchingProtocols ? 1 : 0));
	assert(receivedPayload == webSocketPayload, "WebSocket payload did not round-trip");
	return observedResponse;
}

version (unittest) private void assertTaskListOverWebSocket(PerMessageDeflate mode, string expectedExtension)
{
	import cydo.protocol : TaskCatalogRow, TaskStatus;
	import cydo.web.snapshots : buildTasksList;

	auto tasks = new TaskCatalogRow[1024];
	foreach (i, ref task; tasks)
	{
		task.tid = cast(int) i + 1;
		task.title = "Completed task";
		task.status = TaskStatus.completed;
	}
	auto payload = buildTasksList(tasks, true, 0);
	assert(payload.length > 64 * 1024);

	auto response = requestOverUnixSocket(false, webSocketResource, "localhost:3940",
		webSocketPayload: payload, deflateMode: mode);
	assert(response.status == HttpStatusCode.SwitchingProtocols);
	assert(response.headers.get("Sec-WebSocket-Extensions", null) == expectedExtension);
}

@("Round-trip a large task list with permessage-deflate")
unittest
{
	assertTaskListOverWebSocket(PerMessageDeflate.negotiate, "permessage-deflate");
}

@("Round-trip a large task list without offering WebSocket extensions")
unittest
{
	assertTaskListOverWebSocket(PerMessageDeflate.disable, null);
}

@("A WebSocket message callback exception closes the client connection")
unittest
{
	enum message = `{"type":"request_history","tid":1}`;
	bool dispatched;
	auto response = requestOverUnixSocket(false, webSocketResource, "localhost:3940",
		observer: WebSocketTestObserver(onMessage: (Client, string text) {
			assert(text == message);
			dispatched = true;
			throw new Exception("synthetic WebSocket callback failure");
		}), clientMessage: message);
	assert(dispatched && response.status == HttpStatusCode.SwitchingProtocols);
}

@("Accept WebSocket upgrades with malformed or Vite-format build IDs")
unittest
{
	foreach (query, expected; [
		"build_id=\xFF": null,
		"build_id=f2PFf_-j": "f2PFf_-j",
		"%62uild_id=f2PFf%5F-j": "f2PFf_-j",
	])
	{
		string acceptedBuildId = "callback not called";
		auto response = requestOverUnixSocket(false, webSocketResource ~ "?" ~ query,
			"localhost:3940", "http://localhost:3940", "GET", null, null, null, null, null, false,
			&acceptedBuildId);
		assert(response.status == HttpStatusCode.SwitchingProtocols);
		assert(acceptedBuildId == expected);
	}
}

@("Reject empty or unknown WebSocket feed values after query decoding")
unittest
{
	foreach (query; ["feed=", "feed", "feed=unknown", "%66eed=unknown", "feed=un%6Bnown",
		"feed=attention&%66eed=unknown", "%66eed=unknown&feed=attention",
		"feed=attention&%66eed=att%65ntion"])
	{
		string acceptedBuildId = "callback not called";
		auto response = requestOverUnixSocket(false, webSocketResource ~ "?" ~ query ~ "&build_id=frontend-test",
			"localhost:3940", "http://localhost:3940", "GET", null, null, null, null, null, false,
			&acceptedBuildId);
		assert(response.status == HttpStatusCode.BadRequest, query);
		assert(acceptedBuildId == "callback not called", query);
	}
}

@("WebSocket focus must be a single positive task ID")
unittest
{
	foreach (query; ["focus", "focus=", "focus=0", "focus=-1", "focus=%2B1",
		"focus=1.5", "focus=1x", "focus=2147483648", "focus=%", "focus=1&%66ocus=1",
		"focus_history=1", "focus=1&focus_history", "focus=1&focus_history=",
		"focus=1&focus_history=0", "focus=1&focus_history=1&%66ocus_history=1"])
	{
		int acceptedFocusTid = -1;
		auto response = requestOverUnixSocket(false, webSocketResource ~ "?" ~ query,
			"localhost:3940", "http://localhost:3940", acceptedFocusTid: &acceptedFocusTid);
		assert(response.status == HttpStatusCode.BadRequest, query);
		assert(acceptedFocusTid == -1, query);
	}

	int acceptedFocusTid = -1;
	bool acceptedFocusHistory;
	auto response = requestOverUnixSocket(false, webSocketResource ~ "?%66ocus=%39%39%39&focus_history=1",
		"localhost:3940", "http://localhost:3940", acceptedFocusTid: &acceptedFocusTid,
		acceptedFocusHistory: &acceptedFocusHistory);
	assert(response.status == HttpStatusCode.SwitchingProtocols);
	assert(acceptedFocusTid == 999 && acceptedFocusHistory);
}

@("WebSocket catalog offers validate the epoch and revision together")
unittest
{
	enum epoch = "0123456789abcdef0123456789abcdef";
	enum epochParam = "catalog_epoch=" ~ epoch;
	enum offer = epochParam ~ "&catalog_rev=0";
	foreach (query; [
		epochParam, "catalog_rev=0", "catalog_epoch&catalog_rev=0", "catalog_epoch=&catalog_rev=0",
		"catalog_epoch=0123456789abcdef0123456789abcde&catalog_rev=0",
		"catalog_epoch=0123456789abcdef0123456789abcdef0&catalog_rev=0",
		"catalog_epoch=0123456789abcdef0123456789abcdeF&catalog_rev=0",
		"catalog_epoch=0123456789abcdef0123456789abcdeg&catalog_rev=0",
		epochParam ~ "&catalog_rev", epochParam ~ "&catalog_rev=",
		epochParam ~ "&catalog_rev=-1", epochParam ~ "&catalog_rev=%2B1",
		epochParam ~ "&catalog_rev=1.5", epochParam ~ "&catalog_rev=1x",
		epochParam ~ "&catalog_rev=%201", epochParam ~ "&catalog_rev=9223372036854775808",
		offer ~ "&%63atalog_epoch=" ~ epoch, offer ~ "&%63atalog_rev=0",
		"feed=attention&" ~ offer,
		"catalog_key=0123456789abcdef", offer ~ "&catalog_key", offer ~ "&catalog_key=",
		offer ~ "&catalog_key=0123456789abcde", offer ~ "&catalog_key=0123456789abcdeF",
		offer ~ "&catalog_key=0123456789abcdef&catalog_key=0123456789abcdef",
	])
	{
		auto accepted = Nullable!CatalogBase(CatalogBase("untouched", -1));
		auto response = requestOverUnixSocket(false, webSocketResource ~ "?" ~ query,
			"localhost:3940", acceptedCatalogBase: &accepted);
		assert(response.status == HttpStatusCode.BadRequest, query);
		assert(accepted.get == CatalogBase("untouched", -1), query);
	}

	foreach (rev; [0L, long.max])
	{
		Nullable!CatalogBase accepted;
		auto response = requestOverUnixSocket(false,
			webSocketResource ~ "?%63atalog_epoch=" ~ epoch ~ "&%63atalog_rev=" ~ rev.to!string,
			"localhost:3940", acceptedCatalogBase: &accepted);
		assert(response.status == HttpStatusCode.SwitchingProtocols);
		assert(accepted.get == CatalogBase(epoch, rev));
	}
}

@("An upgrade carries the offered key ID and the catalog key of its own session")
unittest
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	auto first = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto second = sessionCookie(auth.post("/_/auth/login", "password=correct"));

	CatalogConnect connect(string cookie, string query = "")
	{
		CatalogConnect catalog;
		auto response = requestOverUnixSocket(true, webSocketResource ~ query, auth.host, auth.origin,
			"GET", auth.gate, cookie, webSocketUpgrade: true, acceptedCatalog: &catalog);
		assert(response.status == HttpStatusCode.SwitchingProtocols);
		return catalog;
	}

	auto offer = connect(first, "?catalog_epoch=0123456789abcdef0123456789abcdef&catalog_rev=3"
		~ "&catalog_key=fedcba9876543210");
	assert(offer.offeredKeyId == "fedcba9876543210" && offer.base.get.rev == 3);
	auto again = connect(first);
	assert(again.offeredKeyId is null);
	assert(again.key == offer.key);
	auto other = connect(second);
	assert(other.key.keyId != offer.key.keyId && other.key.key != offer.key.key);
}

@("A new server process derives different catalog keys for the same session")
unittest
{
	import std.algorithm : all;
	import std.ascii : isDigit;
	import std.base64 : Base64;

	auto gate = new AuthGate(false, null, Nullable!PasswordCredential.init);
	auto key = gate.catalogKey("session");
	assert(key == gate.catalogKey("session"));
	assert(key.keyId.length == 16 && key.keyId.all!(c => isDigit(c) || (c >= 'a' && c <= 'f')));
	assert(Base64.decode(key.key).length == 32);

	auto restarted = new AuthGate(false, null, Nullable!PasswordCredential.init)
		.catalogKey("session");
	assert(restarted.keyId != key.keyId && restarted.key != key.key);
}

version (unittest) private enum webSocketAttemptProbe = "/_/api/websocket-attempt";

@("Record an authenticated WebSocket attempt for the attempt probe")
unittest
{
	import ae.net.http.websocket : WebSocketClient;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto scratch = TestDir("http");
	auto socketPath = buildPath(scratch.path, "s");
	auto wsConnector = localEndpointConnector(socketPath);
	auto probeConnector = localEndpointConnector(socketPath);
	IConnection connection = wsConnector.getConnection();
	auto callbacks = WebSocketCallbacks(new ClientHub);
	callbacks.onAccepted = (Client ws, string buildId, WebSocketFeed feed, int focusTid, bool focusHistory, CatalogConnect catalog) {};
	callbacks.onDisconnected = (Client ws, string reason, DisconnectType type) {};
	auto adapter = new TransportAdapter("", callbacks, null, null, McpCallbacks.init, auth.gate);
	adapter.startHttpServer(null, null);
	auto server = adapter.server;
	server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
		cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);

	auto guard = HangGuard("WebSocket attempt upgrade and probes", {
		abortTestConnection(connection);
		abortTestConnection(probeConnector.getConnection());
		adapter.stopAuthSweep();
		server.close();
	});
	scope (exit) guard.cancel();

	size_t replies;
	auto probe = new HttpClient(Duration.zero, probeConnector);
	auto client = new WebSocketClient(Duration.zero, wsConnector);
	client.handleResponse = (HttpResponse response, string reason) {
		assert(guard.fired, reason);
	};
	client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
		assert(response.status == HttpStatusCode.SwitchingProtocols);
		connection = ws;
		ws.handleReadData = (Data data) { assert(0, "Unexpected WebSocket data"); };
		probe.handleResponse = (HttpResponse result, string reason) {
			if (guard.fired)
				return;
			assert(result !is null, reason);
			assert(result.status == HttpStatusCode.OK, result.status.to!string);
			assert(result.headers.get("Cache-Control", "") == "no-store");
			assert(result.responseBody().jsonParse!WebSocketAttemptStatus().seen == (replies == 0));
			if (++replies == 2)
			{
				guard.cancel();
				ws.disconnect();
				adapter.stopAuthSweep();
				server.close();
			}
		};
		foreach (attempt; ["A", "B"])
		{
			auto request = new HttpRequest();
			request.method = "GET";
			request.resource = webSocketAttemptProbe ~ "?attempt=" ~ attempt;
			request.headers["Host"] = auth.host;
			request.headers["Cookie"] = cookie;
			probe.request(request);
		}
	};
	auto upgrade = new HttpRequest();
	upgrade.method = "GET";
	upgrade.resource = webSocketResource ~ "?attempt=A&build_id=frontend-test";
	upgrade.headers["Host"] = auth.host;
	upgrade.headers["Origin"] = auth.origin;
	upgrade.headers["Cookie"] = cookie;
	client.upgradeRequest(upgrade);
	socketManager.loop();
	guard.assertNotFired();
	assert(replies == 2);
}

@("Reject malformed and duplicate WebSocket attempts on upgrades and probes")
unittest
{
	import std.array : replicate;

	foreach (query; ["attempt=", "attempt=a/b", "attempt=" ~ "a".replicate(65),
		"attempt=a&%61ttempt=a", "attempt=%"])
	{
		int accepted;
		auto observer = WebSocketTestObserver(onAccepted: (Client ws, string frontendBuildId) {
			accepted++;
		});
		auto upgrade = requestOverUnixSocket(false, webSocketResource ~ "?" ~ query,
			"localhost:3940", webSocketUpgrade: true, observer: observer);
		assert(upgrade.status == HttpStatusCode.BadRequest, query);
		assert(accepted == 0, query);
		auto probe = requestOverUnixSocket(false, webSocketAttemptProbe ~ "?" ~ query, "localhost:3940");
		assert(probe.status == HttpStatusCode.BadRequest, query);
		assert(probe.headers.get("Cache-Control", "") == "no-store", query);
	}

	auto missing = requestOverUnixSocket(false, webSocketAttemptProbe, "localhost:3940");
	assert(missing.status == HttpStatusCode.BadRequest);
	assert(missing.headers.get("Cache-Control", "") == "no-store");
}

@("Require a session for the WebSocket attempt probe when authentication is enabled")
unittest
{
	auto response = requestOverUnixSocket(true, webSocketAttemptProbe ~ "?attempt=A", "localhost:3940");
	assert(response.status == HttpStatusCode.Unauthorized);
	assert(response.headers.get("Cache-Control", "") == "no-store");
}

@("Reserve the WebSocket attempt probe for plain GET requests")
unittest
{
	enum host = "localhost:3940";
	enum resource = webSocketAttemptProbe ~ "?attempt=A";
	foreach (method; ["POST", "HEAD"])
	{
		auto response = requestOverUnixSocket(false, resource, host, "http://" ~ host, method);
		assert(response.status == HttpStatusCode.NotFound, method);
	}
	auto upgrade = requestOverUnixSocket(false, resource, host, webSocketUpgrade: true);
	assert(upgrade.status == HttpStatusCode.NotFound);
}

@("Disconnect an attention WebSocket after receiving application data")
unittest
{
	import ae.net.http.websocket : WebSocketClient;

	foreach (query; ["feed=attention", "%66eed=attention", "feed=att%65ntion"])
	{
		auto scratch = TestDir("http");
		auto socketPath = buildPath(scratch.path, "s");
		auto connector = localEndpointConnector(socketPath);
		IConnection connection = connector.getConnection();
		int accepted;
		int disconnected;
		auto callbacks = WebSocketCallbacks(new ClientHub);
		callbacks.onAccepted = (Client ws, string frontendBuildId, WebSocketFeed feed, int focusTid, bool focusHistory, CatalogConnect catalog) {
			assert(feed == WebSocketFeed.attention);
			assert(frontendBuildId == "frontend-test");
			accepted++;
		};
		callbacks.onMessage = (Client ws, string message) {
			assert(0, "Attention WebSocket data reached the application message handler");
		};
		callbacks.onDisconnected = (Client ws, string reason, DisconnectType type) {
			disconnected++;
		};

		auto adapter = new TransportAdapter("", callbacks, null, null, McpCallbacks.init,
			new AuthGate(false, null, Nullable!PasswordCredential.init));
		adapter.startHttpServer(null, null);
		auto server = adapter.server;
		server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
			cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);
		auto guard = HangGuard("attention WebSocket disconnect after inbound data", {
			abortTestConnection(connection);
			adapter.stopAuthSweep();
			server.close();
		});
		scope (exit) guard.cancel();

		auto request = new HttpRequest();
		request.method = "GET";
		request.resource = webSocketResource ~ "?" ~ query ~ "&build_id=frontend-test";
		request.headers["Host"] = "localhost:3940";
		request.headers["Origin"] = "http://localhost:3940";
		string clientDisconnectReason;
		DisconnectType clientDisconnectType;
		auto client = new WebSocketClient(Duration.zero, connector);
		client.handleResponse = (HttpResponse response, string reason) {
			assert(0, reason);
		};
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
			assert(response.status == HttpStatusCode.SwitchingProtocols);
			connection = ws;
			ws.handleReadData = (Data) { assert(0, "Unexpected WebSocket data"); };
			ws.handleDisconnect = (string reason, DisconnectType type) {
				if (guard.fired)
					return;
				clientDisconnectReason = reason;
				clientDisconnectType = type;
				guard.cancel();
				adapter.stopAuthSweep();
				server.close();
			};
			ws.send(Data(`{"type":"ping"}`.representation));
		};
		client.upgradeRequest(request);
		socketManager.loop();
		guard.assertNotFired();
		assert(accepted == 1 && disconnected == 1);
		assert(clientDisconnectType == DisconnectType.requested &&
			clientDisconnectReason == "Received close frame", clientDisconnectReason);
	}
}

// A cross-origin WebSocket request is rejected before session authentication.
unittest
{
	import cydo.web.request_policy : originMismatchText;

	auto response = requestOverUnixSocket(true, webSocketResource, "cydo.example", "https://evil.example");
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(response.headers.get("Content-Type", null) == "text/plain; charset=utf-8");
	assert(cast(string) response.getContent().toGC() == originMismatchText);
}

// An arbitrary Host can reach the authentication challenge on a regular route.
unittest
{
	auto response = requestOverUnixSocket(true, "/", "cydo.example");
	assert(response.status == HttpStatusCode.SeeOther, response.status.to!string);
	assert(response.headers.get("Location", "") == "/_/auth/login?next=%2F");
}

// A POST without Origin is rejected before session authentication.
unittest
{
	import cydo.web.request_policy : unsafeOriginText;

	auto response = requestOverUnixSocket(true, "/", "cydo.example", null, "POST");
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(cast(string) response.getContent().toGC() == unsafeOriginText);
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

// The application index allows same-origin workers.
unittest
{
	import std.algorithm : canFind, map;
	import std.string : split, strip;

	auto response = requestOverUnixSocket(false, "/", "localhost:3940");
	assert(response.status == HttpStatusCode.OK, response.status.to!string);
	auto policy = response.headers.get("Content-Security-Policy", null);
	assert(policy.split(";").map!(directive => directive.strip()).canFind("worker-src 'self'"), policy);
}

// The no-auth Host check runs before serving the public manifest.
unittest
{
	import cydo.web.request_policy : noAuthHostText;

	auto allowed = requestOverUnixSocket(false, "/manifest.json", "localhost:3940");
	assert(allowed.status == HttpStatusCode.OK, allowed.status.to!string);
	assert(allowed.headers.get("Content-Type", null) == "application/manifest+json");
	assert(cast(string) allowed.getContent().toGC() == `{"name":"CyDo"}`);

	auto rejected = requestOverUnixSocket(false, "/manifest.json", "evil.example:3940");
	assert(rejected.status == HttpStatusCode.Forbidden, rejected.status.to!string);
	assert(cast(string) rejected.getContent().toGC() == noAuthHostText);
}

// A request without a Host header is forbidden when auth is disabled.
unittest
{
	import cydo.web.request_policy : noAuthHostText;

	auto response = requestOverUnixSocket(false, "/", null);
	assert(response.status == HttpStatusCode.Forbidden, response.status.to!string);
	assert(cast(string) response.getContent().toGC() == noAuthHostText);
}

// An allowed Host reaches the application index without credentials.
unittest
{
	auto response = requestOverUnixSocket(false, "/", "localhost:3940");
	assert(response.status == HttpStatusCode.OK, response.status.to!string);
	assert(cast(string) response.getContent().toGC() == "<html>CyDo</html>");
}

unittest // The live-file route serves status, headers and bytes over HTTP.
{
	import std.algorithm.searching : canFind, endsWith, startsWith;
	import std.string : indexOf;
	import std.uni : toLower;

	auto scratch = TestDir("w");
	auto socketPath = buildPath(scratch.path, "s");
	if (exists(socketPath))
		remove(socketPath);

	immutable(ubyte)[] bytes = [0x89, 0x50, 0, 0xFF];
	enum tag = `"sha256-test-tag"`;
	enum playable = "sandbox allow-same-origin; default-src 'none'; media-src 'self'";
	enum listing = `{"entries":[],"total":0}`;
	enum reason = "The task is archived";
	string[] lookups;
	SocketConnection client;

	void request(string query, string method, bool close)
	{
		auto headers = "Host: localhost\r\n" ~ (close ? "Connection: close\r\n" : "");
		client.send(Data((method ~ " /_/api/live-file?" ~ query ~ " HTTP/1.1\r\n"
			~ headers ~ "\r\n").asBytes));
	}

	auto adapter = new TransportAdapter("", WebSocketCallbacks.init, null,
		(int tid, string path, SandboxReadReady ready) {
			assert(tid == 17);
			lookups ~= path;
			switch (path)
			{
			case "/file":
				request("tid=17&path=/unknown", "HEAD", true);
				setTimeout({
					assert(lookups == ["/file"], "The pending reply must keep its request");
					ready(SandboxReadResult(status: SandboxReadStatus.ok, mediaType: "image/png", bytes: bytes, etag: tag));
				}, 100.msecs);
				break;
			case "/unknown":
				ready(SandboxReadResult(SandboxReadStatus.taskNotFound));
				break;
			case "/missing":
				ready(SandboxReadResult(SandboxReadStatus.fileNotFound));
				break;
			case "/clip.mp4":
				ready(SandboxReadResult(status: SandboxReadStatus.ok, mediaType: "video/mp4", bytes: bytes, etag: tag));
				break;
			case "/data.bin":
				ready(SandboxReadResult(status: SandboxReadStatus.ok, mediaType: "application/octet-stream",
					bytes: bytes, etag: tag));
				break;
			case "/directory":
				ready(SandboxReadResult(SandboxReadStatus.ok, "application/json", listing.asBytes));
				break;
			case "/archived":
				ready(SandboxReadResult(status: SandboxReadStatus.unavailable, reason: reason));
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

	assert(headers.canFind("\r\netag: " ~ tag ~ "\r\n"), headers);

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

	auto missing = exchange("tid=17&path=/missing", true);
	assert(missing.startsWith("HTTP/1.1 404 ")
		&& missing.endsWith("\r\n\r\nFile does not exist"), missing);

	auto directory = exchange("tid=17&path=/directory", true);
	assert(directory.startsWith("HTTP/1.1 200 ") && directory.endsWith("\r\n\r\n" ~ listing), directory);
	auto directoryHeaders = directory[0 .. directory.indexOf("\r\n\r\n")].toLower;
	assert(!directoryHeaders.canFind("\r\netag:"), directoryHeaders);
	assert(!directoryHeaders.canFind("\r\ncontent-disposition:"), directoryHeaders);
	assert(directoryHeaders.canFind("\r\ncontent-security-policy: sandbox; default-src 'none'\r\n"),
		directoryHeaders);

	foreach (name, expected; [
		"clip.mp4": ["video/mp4", playable, "inline; filename*=utf-8''clip.mp4"],
		"data.bin": ["application/octet-stream", "sandbox; default-src 'none'",
			"attachment; filename*=utf-8''data.bin"],
	])
	{
		auto file = exchange("tid=17&path=/" ~ name, true);
		assert(file.startsWith("HTTP/1.1 200 "), file);
		auto fileHeaders = file[0 .. file.indexOf("\r\n\r\n") + 2].toLower;
		assert(fileHeaders.canFind("\r\ncontent-type: " ~ expected[0] ~ "\r\n"), fileHeaders);
		assert(fileHeaders.canFind("\r\ncontent-security-policy: " ~ expected[1].toLower ~ "\r\n"), fileHeaders);
		assert(fileHeaders.canFind("\r\ncontent-disposition: " ~ expected[2] ~ "\r\n"), fileHeaders);
		assert(fileHeaders.canFind("\r\netag: " ~ tag ~ "\r\n"), fileHeaders);
		assert(file[file.indexOf("\r\n\r\n") + 4 .. $].asBytes == bytes);
	}
}

unittest // Git routes validate query parameters before dispatching and preserve lookup results.
{
	enum commit = "/_/api/git-commit?";
	enum file = "/_/api/git-commit-file?";
	enum sha1 = "0123456789abcdef0123456789abcdef01234567";
	enum sha256 = sha1 ~ "0123456789abcdef01234567";
	enum repositories = "&repository=/second&repository=/first";
	enum reason = "The task is archived";
	enum payload = `{"kind":"text","hunks":[]}`;
	int calls;
	auto routes = GitRoutes(
		(int tid, GitCommitQuery query, SandboxReadReady ready) {
			++calls;
			assert(query.repositories == ["/second", "/first"]);
			switch (tid)
			{
			case 17:
				assert(query.hash == "abcd");
				ready(SandboxReadResult(SandboxReadStatus.ok, "application/json", `{"hash":"abcd"}`.asBytes));
				break;
			case 18:
				assert(query.hash == sha256);
				ready(SandboxReadResult(SandboxReadStatus.taskNotFound));
				break;
			case 19:
				assert(query.hash == sha1);
				ready(SandboxReadResult(status: SandboxReadStatus.unavailable, reason: reason));
				break;
			default: assert(0);
			}
		},
		(int tid, GitCommitFileQuery query, SandboxReadReady ready) {
			++calls;
			assert(tid == 17);
			if (query.oldPath is null)
				assert(query == GitCommitFileQuery("/repo", sha1, "new name", "000000", "100755",
					"0000000000000000000000000000000000000000", sha1));
			else
				assert(query == GitCommitFileQuery("/repo", sha1, "new name",
					"100644", "100755", sha1, sha1, "old name"));
			ready(SandboxReadResult(SandboxReadStatus.ok, "application/json", payload.asBytes));
		},
	);
	HttpResponse get(string resource)
	{
		return requestOverUnixSocket(false, resource, "localhost", null, git: routes);
	}

	foreach (query; ["hash=abcd&repository=/repo", "tid=17&hash=abcd", "tid=17&hash=abc&repository=/repo",
		"tid=17&hash=12xz&repository=/repo", "tid=17&hash=ABCD&repository=/repo",
		"tid=17&hash=abcd&repository=relative", "tid=17&hash=abcd&repository=/with%00nul",
		"tid=17&hash=" ~ sha1 ~ "a&repository=/repo",
		"tid=17&hash=abcd&repository=/1&repository=/2&repository=/3&repository=/4&repository=/5"
			~ "&repository=/6&repository=/7&repository=/8&repository=/9"])
		assert(get(commit ~ query).status == HttpStatusCode.BadRequest, query);

	import std.algorithm : countUntil;
	import std.array : replace;
	enum identity = "&old_mode=100644&new_mode=100755&old_oid=" ~ sha1 ~ "&new_oid=" ~ sha1;
	enum validFile = "tid=17&repository=/repo&commit=" ~ sha1 ~ "&path=new%20name&old_path=old%20name" ~ identity;
	foreach (query; [validFile.replace("commit=" ~ sha1, "commit=abcd"),
		validFile.replace("commit=" ~ sha1, "commit=" ~ sha256),
		validFile.replace("path=new%20name", "path=/absolute"),
		validFile.replace("old_path=old%20name", "old_path=with%00nul"),
		validFile ~ "&old_path=duplicate", validFile ~ "&repository=/duplicate"])
		assert(get(file ~ query).status == HttpStatusCode.BadRequest, query);
	foreach (field; ["&old_mode=100644", "&new_mode=100755", "&old_oid=" ~ sha1, "&new_oid=" ~ sha1])
	{
		auto key = field[0 .. field.countUntil('=') + 1];
		foreach (query; [validFile.replace(field, ""), validFile.replace(field, key ~ "invalid"), validFile ~ field])
			assert(get(file ~ query).status == HttpStatusCode.BadRequest, query);
	}
	assert(calls == 0);

	auto success = get(commit ~ "tid=17&hash=abcd" ~ repositories);
	assert(success.status == HttpStatusCode.OK && responseBody(success) == `{"hash":"abcd"}`);
	assert(success.headers.get("Content-Type", "") == "application/json");
	assert(success.headers.get("X-Content-Type-Options", "") == "nosniff");
	assert(success.headers.get("Content-Security-Policy", "") == "sandbox; default-src 'none'");
	assert(success.headers.get("Cache-Control", "") == "no-store");
	auto missing = get(commit ~ "tid=18&hash=" ~ sha256 ~ repositories);
	assert(missing.status == HttpStatusCode.NotFound && responseBody(missing) == "Task not found");
	auto unavailable = get(commit ~ "tid=19&hash=" ~ sha1 ~ repositories);
	assert(unavailable.status == HttpStatusCode.UnprocessableContent && responseBody(unavailable) == reason);
	auto diff = get(file ~ validFile);
	assert(diff.status == HttpStatusCode.OK && responseBody(diff) == payload);
	assert(diff.headers.get("Cache-Control", "") == "no-store");
	enum unpaired = "tid=17&repository=/repo&commit=" ~ sha1 ~ "&path=new%20name"
		~ "&old_mode=000000&new_mode=100755&old_oid=0000000000000000000000000000000000000000&new_oid=" ~ sha1;
	assert(get(file ~ unpaired).status == HttpStatusCode.OK);
	foreach (suffix; ["&old_path=", "&old_path"])
		assert(get(file ~ unpaired ~ suffix).status == HttpStatusCode.BadRequest);
	assert(calls == 5);
}

unittest // Subject POSTs enforce Origin and body validation before dispatch.
{
	import std.array : replicate;
	import cydo.protocol : GitCommitReference;
	import cydo.web.request_policy : unsafeOriginText;

	enum route = "/_/api/git-commit-subjects";
	enum resource = route ~ "?tid=17";
	enum origin = "http://localhost";
	enum payload = `{"results":[{"status":"not_found"},{"status":"not_found"}]}`;
	auto query = GitCommitSubjectsRequest([
		GitCommitReference("abcd", ["/second", "/first"]),
		GitCommitReference("1234", ["/first"]),
	]);
	auto body = toJson(query);
	int calls;
	auto routes = GitRoutes(subjects: (int tid, GitCommitSubjectsRequest request, SandboxReadReady ready) {
		++calls;
		assert(tid == 17 && request == query);
		ready(SandboxReadResult(SandboxReadStatus.ok, "application/json", payload.asBytes));
	});

	auto get = requestOverUnixSocket(false, resource, "localhost", git: routes);
	assert(get.status == HttpStatusCode.NotFound);
	foreach (unsafe; [null, "http://other.example"])
	{
		auto rejected = requestOverUnixSocket(false, resource, "localhost", unsafe,
			"POST", body: body, git: routes, contentType: "application/json");
		assert(rejected.status == HttpStatusCode.Forbidden && responseBody(rejected) == unsafeOriginText);
	}

	foreach (invalid; ["{", toJson(GitCommitSubjectsRequest([query.references[0]].replicate(65))),
		body ~ " ".replicate(256 * 1024)])
	{
		auto rejected = requestOverUnixSocket(false, resource, "localhost", origin,
			"POST", body: invalid, git: routes, contentType: "application/json");
		assert(rejected.status == HttpStatusCode.BadRequest, responseBody(rejected));
	}
	auto missingTid = requestOverUnixSocket(false, route, "localhost", origin,
		"POST", body: body, git: routes, contentType: "application/json");
	assert(missingTid.status == HttpStatusCode.BadRequest);
	assert(calls == 0);

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto login = auth.post("/_/auth/login", "password=correct");
	auto cookie = sessionCookie(login);
	auto unauthenticated = requestOverUnixSocket(true, resource, auth.host, auth.origin,
		"POST", auth.gate, body: body, git: routes, contentType: "application/json");
	assert(unauthenticated.status == HttpStatusCode.Unauthorized && calls == 0);
	auto success = requestOverUnixSocket(true, resource, auth.host, auth.origin,
		"POST", auth.gate, cookie, body: body, git: routes, contentType: "application/json");
	assert(success.status == HttpStatusCode.OK && responseBody(success) == payload);
	assert(success.headers.get("Content-Type", "") == "application/json");
	assert(success.headers.get("X-Content-Type-Options", "") == "nosniff");
	assert(success.headers.get("Content-Security-Policy", "") == "sandbox; default-src 'none'");
	assert(success.headers.get("Cache-Control", "") == "no-store");
	assert(calls == 1);
}

unittest // Live-file PUTs enforce Origin, preconditions and body validation before dispatch.
{
	import std.array : replicate;
	import cydo.web.request_policy : unsafeOriginText;

	enum resource = "/_/api/live-file?tid=17&path=/config.yaml";
	enum origin = "http://localhost";
	enum tag = `"sha256-` ~ "a".replicate(64) ~ '"';

	LiveFileWrite write = (int tid, string path, string tag, immutable(ubyte)[] bytes, SandboxWriteReady ready) {
		assert(false, "Rejected writes must not be dispatched");
	};
	auto unsafe = requestOverUnixSocket(false, resource, "localhost", null,
		"PUT", body: "content", liveFileWrite: write, ifMatch: tag);
	assert(unsafe.status == HttpStatusCode.Forbidden && responseBody(unsafe) == unsafeOriginText);
	auto unconditional = requestOverUnixSocket(false, resource, "localhost", origin,
		"PUT", body: "content", liveFileWrite: write);
	assert(unconditional.status == HttpStatusCode.PreconditionRequired);
	foreach (body; ["x".replicate(showMaxBytes + 1), "\xFF"])
	{
		auto invalid = requestOverUnixSocket(false, resource, "localhost", origin,
			"PUT", body: body, liveFileWrite: write, ifMatch: tag);
		assert(invalid.status == HttpStatusCode.BadRequest);
	}
	foreach (query; ["tid=17", "tid=17&path=relative", "tid=17&path=/with%00nul", "tid=invalid&path=/file"])
	{
		auto invalid = requestOverUnixSocket(false, "/_/api/live-file?" ~ query, "localhost", origin,
			"PUT", body: "content", liveFileWrite: write, ifMatch: tag);
		assert(invalid.status == HttpStatusCode.BadRequest);
	}
	auto ambiguous = requestOverUnixSocket(false, resource, "localhost", origin,
		"PUT", body: "content", liveFileWrite: write, ifMatch: tag, ifNoneMatch: "*");
	assert(ambiguous.status == HttpStatusCode.BadRequest);
}

unittest // Live-file PUTs pass the precondition and bytes through and return the write outcome.
{
	import std.array : replicate;

	enum resource = "/_/api/live-file?tid=17&path=/config.yaml";
	enum origin = "http://localhost";
	enum tag = `"sha256-` ~ "a".replicate(64) ~ '"';
	enum newTag = `"sha256-` ~ "b".replicate(64) ~ '"';
	enum body = "# café\n";
	enum reason = "The task is archived";
	int calls;

	foreach (status, expected; [
		SandboxWriteStatus.ok: HttpStatusCode.NoContent,
		SandboxWriteStatus.taskNotFound: HttpStatusCode.NotFound,
		SandboxWriteStatus.preconditionFailed: HttpStatusCode.PreconditionFailed,
		SandboxWriteStatus.unavailable: HttpStatusCode.UnprocessableContent,
	])
	{
		const creating = status == SandboxWriteStatus.taskNotFound;
		auto response = requestOverUnixSocket(false, resource, "localhost", origin,
			"PUT", body: body, liveFileWrite: (int tid, string path, string match, immutable(ubyte)[] bytes,
				SandboxWriteReady ready) {
				++calls;
				assert(tid == 17 && path == "/config.yaml");
				assert(match == (creating ? null : tag));
				assert(cast(string) bytes == body);
				ready(SandboxWriteResult(status, newTag, reason));
			}, ifMatch: creating ? null : tag, ifNoneMatch: creating ? "*" : null);
		assert(response.status == expected, responseBody(response));
		switch (status)
		{
		case SandboxWriteStatus.ok:
			assert(response.headers.get("ETag", "") == newTag);
			assert(responseBody(response) == "");
			break;
		case SandboxWriteStatus.preconditionFailed:
			assert(responseBody(response) == "The file changed since you opened it");
			break;
		case SandboxWriteStatus.unavailable:
			assert(responseBody(response) == reason);
			break;
		default:
			assert(responseBody(response) == "Task not found");
			break;
		}
	}
	assert(calls == 4);
}

unittest // Login redirects are restricted to safe local paths.
{
	import cydo.web.auth_http : sanitizeNext;

	foreach (next; ["", "//evil.com", "/\\evil", "https://evil", "/_/auth/logout",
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
		persistence = Persistence(":memory:", Durability.fast);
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
	return cast(string) response.getContent().toGC();
}

version (unittest) private void assertKeepSignedIn(HttpResponse response, bool checked)
{
	import std.regex : ctRegex, matchFirst;

	auto checkbox = responseBody(response).matchFirst(ctRegex!(`<input\b[^>]*\bname="persistent"[^>]*>`));
	assert(!checkbox.empty, "Expected the Keep me signed in checkbox");
	assert((!checkbox.hit.matchFirst(ctRegex!(`\schecked(?=[\s=>])`)).empty) == checked,
		checked ? "Expected Keep me signed in to be ticked" : "Expected Keep me signed in to be unticked");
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

	enum basename = "outside";
	auto scratch = TestDir("w");
	auto outside = buildPath(scratch.path, basename);
	write(outside, "outside dist");
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	auto present = requestOverUnixSocket(true, "/../" ~ basename, auth.host,
		gate: auth.gate, fixtureParent: scratch.path);
	auto missing = requestOverUnixSocket(true, "/../missing", auth.host,
		gate: auth.gate, fixtureParent: scratch.path);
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
		foreach (path; ["/_/ws", "/_/ws?x"])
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
	assert(home.headers.get("Location", "") == "/_/auth/login?next=%2F");
	foreach (resource; ["/_/assets/x.js", "/_/api/raw-source?tid=1&seq=1", "/_/api/live-file?tid=1&path=/file",
		"/_/api/git-commit", "/_/api/git-commit-file", "/_/api/git-commit-subjects",
		"/_/api/usage-history?account=shared-account&from=1&to=2", "/_/ws"])
		assert(auth.get(resource).status == HttpStatusCode.Unauthorized, resource);
}

unittest // WebSocket upgrades to other routes return 404 even with access to the site.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	foreach (enabled; [false, true])
	{
		foreach (resource; ["/ws", "/projects/example", "/index.html", "/_/assets/app.js",
			"/_/unknown", "/_/api/raw-source?tid=17&seq=0", "/manifest.json", "/_/auth/status"])
		{
			auto response = requestOverUnixSocket(enabled, resource, auth.host, auth.origin,
				gate: enabled ? auth.gate : null, cookie: enabled ? cookie : null, webSocketUpgrade: true);
			assert(response.status == HttpStatusCode.NotFound, resource);
			assert(!responseBody(response).canFind("<html>CyDo</html>"), resource);
			if (enabled)
				assert(response.headers.get("Cache-Control", null) == "no-store", resource);
		}
	}
}

unittest // A signed-out upgrade to the old WebSocket route does not redirect to login.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	auto response = requestOverUnixSocket(true, "/ws", auth.host, auth.origin,
		gate: auth.gate, webSocketUpgrade: true);
	assert(response.status == HttpStatusCode.Unauthorized);
	assert(response.headers.getAll("Location").length == 0);
}

unittest // A plain GET to the old WebSocket route still serves the SPA shell.
{
	auto response = requestOverUnixSocket(false, "/ws", AuthHttpFixture.host);
	assert(response.status == HttpStatusCode.OK);
	assert(responseBody(response) == "<html>CyDo</html>");
}

unittest // Reserved routes never serve the SPA shell.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	foreach (method, resources; [
		"GET": ["/_", "/_/", "/_/no-such-route", "/_/api/not-real", "/_/auth/not-real",
			"/_/preview/", "/_/ws/", "/_/auth/logout", "/_/assets/missing.js"],
		"HEAD": ["/_/auth/login", "/_/assets/missing.js"],
		"POST": ["/_/auth/status", "/_/assets/app.js"],
	])
		foreach (resource; resources)
		{
			assert(requestOverUnixSocket(true, resource, auth.host, auth.origin, method, auth.gate)
				.status == HttpStatusCode.Unauthorized, resource);
			assert(requestOverUnixSocket(true, resource, auth.host, auth.origin, method, auth.gate, cookie)
				.status == HttpStatusCode.NotFound, resource);
			assert(requestOverUnixSocket(false, resource, auth.host, auth.origin, method)
				.status == HttpStatusCode.NotFound, resource);
		}
}

unittest // Project routes using former server prefixes redirect to login when signed out.
{
	import ae.net.http.common : encodeUrlParameter;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => false);
	foreach (path; ["/auth/project", "/api/project", "/assets/project"])
	{
		auto redirect = auth.get(path);
		assert(redirect.status == HttpStatusCode.SeeOther, path);
		assert(redirect.headers.get("Location", "") == "/_/auth/login?next=" ~ encodeUrlParameter(path), path);
	}
}

unittest // Overlong project routes still navigate to login or the SPA.
{
	import ae.net.http.common : encodeUrlParameter;
	import std.array : replicate;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto path = "/" ~ "x".replicate(NAME_MAX + 1);
	auto redirect = auth.get(path);
	assert(redirect.status == HttpStatusCode.SeeOther);
	assert(redirect.headers.get("Location", "") == "/_/auth/login?next=" ~ encodeUrlParameter(path));

	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto index = auth.get(path, cookie);
	assert(index.status == HttpStatusCode.OK);
	assert(responseBody(index) == "<html>CyDo</html>");
}

unittest // Public PWA and login assets are available without a session, even while locked.
{
	foreach (credential; [testPassword(), Nullable!PasswordCredential.init])
	{
		auto auth = new AuthHttpFixture(credential, (password, saved) => false);
		foreach (pub; pwaPublicFiles)
			assert(auth.get("/" ~ pub).status == HttpStatusCode.OK, pub);
		assert(auth.get("/login.css").status == HttpStatusCode.OK);
		assert(auth.get("/login.js").status == HttpStatusCode.OK);
		assert(auth.get("/logo-banner.svg").status == HttpStatusCode.OK);
		assert(auth.get("/_/assets/app.js").status == HttpStatusCode.Unauthorized);
	}
}

unittest // Every icon in the shipped manifest is accessible before login.
{
	import std.algorithm : canFind;
	import std.file : readText;
	import std.json : parseJSON;
	import cydo.foundation.testing : repositoryTestPath;

	auto path = repositoryTestPath("web/public/manifest.json");
	foreach (icon; parseJSON(readText(path))["icons"].array)
	{
		auto src = icon["src"].str;
		assert(src.startsWith("/") && pwaPublicFiles.canFind(src[1 .. $]), src);
	}
}

unittest // Login requires Origin and gives an error without a cookie on bad credentials.
{
	import std.algorithm : canFind;
	import cydo.web.request_policy : unsafeOriginText;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	auto noOrigin = requestOverUnixSocket(true, "/_/auth/login", auth.host, null, "POST", auth.gate,
		null, "password=correct");
	assert(noOrigin.status == HttpStatusCode.Forbidden);
	assert(responseBody(noOrigin) == unsafeOriginText);

	auto form = auth.get("/_/auth/login");
	assert(form.headers.get("Referrer-Policy", "") == "same-origin");
	assertKeepSignedIn(form, false);
	foreach (checked; [false, true])
	{
		auto wrong = auth.post("/_/auth/login", checked ? "password=wrong&persistent=on" : "password=wrong");
		assert(wrong.status == HttpStatusCode.Unauthorized);
		assert(wrong.headers.getAll("Set-Cookie").length == 0);
		assert(responseBody(wrong).canFind("Incorrect password.") && responseBody(wrong).canFind("<form"));
		assertKeepSignedIn(wrong, checked);
	}
}

unittest // Direct HTTP and HTTPS proxy origins issue distinct cookies, both accepted on replay.
{
	import std.string : indexOf;

	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => password == "correct");
	string httpLogin() { return sessionCookie(auth.post("/_/auth/login", "password=correct")); }
	auto plain = httpLogin();
	assert(auth.get("/", plain).status == HttpStatusCode.OK);

	auto secure = sessionCookie(requestOverUnixSocket(true, "/_/auth/login", "cydo.example",
		"https://cydo.example", "POST", auth.gate, null, "password=correct"), true);
	assert(requestOverUnixSocket(true, "/", "cydo.example", null, "GET", auth.gate, secure)
		.status == HttpStatusCode.OK);

	auto logout = auth.post("/_/auth/logout", null, plain);
	assert(logout.status == HttpStatusCode.SeeOther);
	assert(logout.headers.getAll("Set-Cookie") == [
		plain[0 .. plain.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"]);
	assert(auth.get("/_/auth/status", plain).status == HttpStatusCode.Unauthorized);
	assert(auth.get("/", plain ~ "; " ~ secure).status == HttpStatusCode.OK);

	plain = httpLogin();
	logout = auth.post("/_/auth/logout", null, plain ~ "; " ~ secure);
	assert(logout.status == HttpStatusCode.SeeOther);
	auto expired = logout.headers.getAll("Set-Cookie");
	assert(expired.length == 2);
	import std.algorithm : canFind;
	assert(expired.canFind(plain[0 .. plain.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"));
	assert(expired.canFind(secure[0 .. secure.indexOf('=')] ~ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0; Secure"));
	foreach (cookie; [plain, secure])
		assert(auth.get("/_/auth/status", cookie).status == HttpStatusCode.Unauthorized);
}

unittest // Authentication checks both Cookie fields and duplicate names.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto plain = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto live = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto secure = sessionCookie(requestOverUnixSocket(true, "/_/auth/login", auth.host,
		"https://" ~ auth.host, "POST", auth.gate, null, "password=correct"), true);

	assert(auth.post("/_/auth/logout", null, plain).status == HttpStatusCode.SeeOther);
	assert(auth.get("/_/auth/status", plain, secure).status == HttpStatusCode.NoContent,
		"a valid session in a second Cookie field must authenticate");
	assert(auth.get("/_/auth/status", live ~ "; " ~ plain).status == HttpStatusCode.NoContent,
		"a stale duplicate must not hide a valid session");
	assert(auth.get("/_/auth/status", plain ~ "; " ~ live).status == HttpStatusCode.NoContent,
		"a stale first token must not hide a later valid session");
}

static foreach (logout; [true, false])
{
	unittest // Logout and login rotation revoke every carried token.
	{
		auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
		auto first = sessionCookie(auth.post("/_/auth/login", "password=correct"));
		auto second = sessionCookie(auth.post("/_/auth/login", "password=correct"));
		auto secure = sessionCookie(requestOverUnixSocket(true, "/_/auth/login", auth.host,
			"https://" ~ auth.host, "POST", auth.gate, null, "password=correct"), true);

		auto duplicates = first ~ "; " ~ second;
		static if (logout)
		{
			auto response = auth.post("/_/auth/logout", null, duplicates, secure);
			assert(response.status == HttpStatusCode.SeeOther);
			assert(response.headers.getAll("Set-Cookie").length == 2,
				"logout must expire each carried name once");
		}
		else
		{
			auto replacement = sessionCookie(auth.post("/_/auth/login", "password=correct", duplicates, secure));
			assert(auth.get("/_/auth/status", replacement).status == HttpStatusCode.NoContent);
		}
		foreach (token; [first, second, secure])
			assert(auth.get("/_/auth/status", token).status == HttpStatusCode.Unauthorized,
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
	auto locked = auth.get("/_/auth/login");
	assert(locked.status == HttpStatusCode.OK);
	auto body = responseBody(locked);
	assert(body.canFind(`<code class="inline-code">cydo passwd</code>`));
	assert(body.canFind(`<code class="inline-code">cydo open</code>`));
	assert(body.canFind(`href="/login.css"`) && body.canFind(`src="/logo-banner.svg"`));
	assert(body.canFind(`<script src="/login.js"></script>`));
	assert(locked.headers.get("Content-Security-Policy", "") ==
		"default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; " ~
		"img-src 'self'; manifest-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'");
	auto destination = auth.get("/_/auth/login?next=%2Fproject%3Fa%3D%22%26b%3D2");
	assert(responseBody(destination).canFind(`data-next="/project?a=&quot;&amp;b=2"`));
	assert(!body.canFind("<form") && !body.canFind(`type="password"`));

	foreach (attempt; 0 .. 20)
	{
		auto result = auth.post("/_/auth/login", "password=correct");
		assert(result.status == HttpStatusCode.Forbidden);
		assert(responseBody(result) == body);
	}
	assert(verifications == 0);

	auth.gate.setCredential(testPassword());
	assert(responseBody(auth.get("/_/auth/login")).canFind("<form"));
	sessionCookie(auth.post("/_/auth/login", "password=correct"));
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
		eventLoop.runWait({
			gate.setCredential(testPassword(saved.epoch == "first" ? "second" : "first"));
		});
		return true;
	});
	gate = auth.gate;

	foreach (checked; [false, true])
	{
		auto result = auth.post("/_/auth/login", checked ? "password=correct&persistent=on" : "password=correct");
		assert(result.status == HttpStatusCode.Unauthorized);
		assert(result.headers.getAll("Set-Cookie").length == 0);
		assert(responseBody(result).canFind("password was changed"));
		assertKeepSignedIn(result, checked);
	}
}

unittest // The eleventh attempt from the same peer is rejected before verification.
{
	int verifications;
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) {
		verifications++;
		return false;
	});
	foreach (attempt; 0 .. 10)
		assert(auth.post("/_/auth/login", "password=wrong").status == HttpStatusCode.Unauthorized);
	assert(verifications == 10);

	foreach (checked; [false, true])
	{
		auto limited = auth.post("/_/auth/login", checked ? "password=wrong&persistent=on" : "password=wrong");
		assert(limited.status == HttpStatusCode.TooManyRequests);
		assert(limited.headers.get("Retry-After", "").to!int > 0);
		assertKeepSignedIn(limited, checked);
	}
	assert(verifications == 10);
}

unittest // Log out everywhere disconnects a WebSocket authenticated with a different session.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto logoutCookie = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	size_t disconnects;
	auto response = requestOverUnixSocket(true, "/_/ws", auth.host, auth.origin, "GET",
		auth.gate, cookie, null, logoutCookie,
		observer: WebSocketTestObserver(onDisconnected: (Client ws, string reason, DisconnectType type) {
			assert(reason == "session ended", reason);
			disconnects++;
		}));
	assert(response.status == HttpStatusCode.SwitchingProtocols && disconnects == 1);
}

unittest // Only a persistent cookie is refreshed when an ordinary HTTP request touches a session.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	foreach (persistent; [false, true])
	{
		auto cookie = sessionCookie(auth.post("/_/auth/login",
			persistent ? "password=correct&persistent=on" : "password=correct"), false, persistent);
		enum resource = "/_/assets/missing.js";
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
		auto cookie = sessionCookie(auth.post("/_/auth/login",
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
	assertAuthenticatedCachePolicy("/_/assets/app.js", HttpStatusCode.OK, "export {};");
}

unittest // Raw source must not be cached.
{
	assertAuthenticatedCachePolicy("/_/api/raw-source?tid=17&seq=0", HttpStatusCode.OK, `{"event":true}`);
}

@("Raw source history read failures return HTTP 500")
unittest
{
	auto response = requestOverUnixSocket(false, "/_/api/raw-source?tid=17&seq=0", AuthHttpFixture.host,
		rawSourceStatus: RawSourceLookupStatus.historyLoadFailed);
	assert(response.status == HttpStatusCode.InternalServerError);
	assert(responseBody(response) == "Failed to load task history");
}

unittest // Live-file lookup failures must not be cached.
{
	assertAuthenticatedCachePolicy("/_/api/live-file?tid=17&path=/missing", HttpStatusCode.NotFound, "Task not found");
}

unittest // Authenticated Git route validation failures must not be cached.
{
	assertAuthenticatedCachePolicy("/_/api/git-commit?tid=17&hash=xyz", HttpStatusCode.BadRequest);
	assertAuthenticatedCachePolicy("/_/api/git-commit-file?tid=17&repository=/repo&commit=abcd&path=file",
		HttpStatusCode.BadRequest);
	assertAuthenticatedCachePolicy("/_/api/git-commit-subjects?tid=17", HttpStatusCode.NotFound);
}

unittest // Authenticated status must not be cached.
{
	assertAuthenticatedCachePolicy("/_/auth/status", HttpStatusCode.NoContent, null, true);
}

unittest // The login page's authenticated redirect must not be cached.
{
	assertAuthenticatedCachePolicy("/_/auth/login?next=/projects/example", HttpStatusCode.SeeOther,
		null, true, "/projects/example");
}

unittest // Authenticated WebSocket handshake errors must not be cached.
{
	assertAuthenticatedCachePolicy("/_/ws?without-upgrade", HttpStatusCode.BadRequest);
}

unittest // A rejected WebSocket handshake leaves renewal to the next HTTP request.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct&persistent=on"), false, true);
	auth.persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 7200;");

	auto rejected = auth.get("/_/ws?without-upgrade", cookie);
	assert(rejected.status == HttpStatusCode.BadRequest);
	assert(rejected.headers.getAll("Set-Cookie").length == 0);

	auto response = auth.get("/_/assets/missing.js", cookie);
	assert(response.headers.getAll("Set-Cookie") ==
		[cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"]);
}

unittest // Navigation and status can refresh the persistent cookie after a WebSocket touch.
{
	auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
	auto cookie = sessionCookie(auth.post("/_/auth/login", "password=correct&persistent=on"), false, true);
	foreach (resource; ["/_/auth/status", "/"])
	{
		auth.persistence.db.db.exec("UPDATE auth_sessions SET last_seen_at = last_seen_at - 7200;");
		auto upgrade = requestOverUnixSocket(true, "/_/ws", auth.host, auth.origin, "GET", auth.gate, cookie);
		assert(upgrade.status == HttpStatusCode.SwitchingProtocols);
		assert(auth.get("/_/assets/missing.js", cookie).headers.getAll("Set-Cookie").length == 0);
		auto response = auth.get(resource, cookie);
		assert(response.status == (resource == "/" ? HttpStatusCode.OK : HttpStatusCode.NoContent));
		assert(response.headers.getAll("Set-Cookie") ==
			[cookie ~ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800"]);
	}
}

unittest // Launcher links start sessions while locked, expire, and are consumed once.
{
	import core.time : MonoTime;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto now = MonoTime.currTime();
	auto gate = new AuthGate(true, &persistence, Nullable!PasswordCredential.init, null, () => now);

	auto expired = gate.issueLink("/");
	now += 60.seconds;
	auto rejected = requestOverUnixSocket(true, "/_/auth/link?token=" ~ expired, "localhost",
		null, "GET", gate);
	assert(rejected.status == HttpStatusCode.SeeOther);
	assert(rejected.headers.get("Location", "") == "/_/auth/login");

	string previousCookie;
	foreach (tls; [false, true])
	{
		enum next = "/local/project?from=launcher";
		auto token = gate.issueLink(next);
		auto resource = "/_/auth/link?token=" ~ token;
		auto redeemed = requestOverUnixSocket(true, resource, "localhost", null, "GET",
			gate, previousCookie, null, null, null, tls);
		assert(redeemed.headers.get("Location", "") == next);
		assert(redeemed.headers.get("Referrer-Policy", "") == "no-referrer");
		assert(redeemed.headers.get("Cache-Control", "") == "no-store");
		auto cookie = sessionCookie(redeemed, tls, true);
		assert(requestOverUnixSocket(true, "/_/auth/status", "localhost", null, "GET", gate, cookie)
			.status == HttpStatusCode.NoContent);
		if (previousCookie.length)
			assert(requestOverUnixSocket(true, "/_/auth/status", "localhost", null, "GET", gate, previousCookie)
				.status == HttpStatusCode.Unauthorized);
		previousCookie = cookie;
		auto replayed = requestOverUnixSocket(true, resource, "localhost", null, "GET", gate);
		assert(replayed.status == HttpStatusCode.SeeOther);
		assert(replayed.headers.get("Location", "") == "/_/auth/login");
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
	assert(auth.get("/_/auth/sessions").status == HttpStatusCode.Unauthorized);
	assert(auth.post("/_/auth/sessions/revoke", "id=unknown").status == HttpStatusCode.Unauthorized);

	auto current = sessionCookie(auth.post("/_/auth/login", "password=correct"));
	auto other = sessionCookie(auth.post("/_/auth/login", "password=correct&persistent=on"), false, true);
	auto response = auth.get("/_/auth/sessions", current);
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
	assert(auth.post("/_/auth/sessions/revoke", currentId, current).status == HttpStatusCode.NotFound);
	assert(auth.get("/_/auth/status", current).status == HttpStatusCode.NoContent);
	assert(auth.post("/_/auth/sessions/revoke", otherId, current).status == HttpStatusCode.NoContent);
	assert(auth.get("/_/auth/status", other).status == HttpStatusCode.Unauthorized);
	assert(auth.get("/_/auth/status", current).status == HttpStatusCode.NoContent);
	assert(parseJSON(responseBody(auth.get("/_/auth/sessions", current))).array == sessions[0 .. 1]);
}

unittest // The content host routes only scoped files and never enters the app router.
{
	import core.time : minutes;
	import std.string : indexOf;

	enum mainHost = "localhost:3940";
	enum contentHost = "cydo-content.localhost:3940";
	enum preview = "/_/preview?tid=7&path=/w/a%20b/index.html";
	enum wrapperCsp = "default-src 'none'; style-src 'unsafe-inline'; frame-src cydo-content.localhost:3940; "
		~ "base-uri 'none'; form-action 'none'; frame-ancestors 'self'";
	enum contentCsp = "sandbox; default-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; "
		~ "font-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors ";
	enum marker = "<p>file bytes</p>";
	enum frameStart = "src=\"//" ~ contentHost ~ "/";
	auto scratch = TestDir("http");
	auto socketPath = buildPath(scratch.path, "s");

	foreach (authEnabled; [false, true])
	{
		auto auth = new AuthHttpFixture(testPassword(), (password, saved) => true);
		auto gate = authEnabled ? auth.gate : new AuthGate(false, null, Nullable!PasswordCredential.init);
		auto cookie = authEnabled ? sessionCookie(auth.post("/_/auth/login", "password=correct")) : null;
		auto start = MonoTime.currTime;
		auto now = start;
		bool archived;
		string[] lookups;

		auto adapter = new TransportAdapter("", WebSocketCallbacks.init, null,
			(int, string, SandboxReadReady) { assert(0, "The app live-file lookup was called"); },
			McpCallbacks.init, gate, ContentRoutes(
				taskUnavailable: (int tid) => tid != 7 ? "Task not found" : archived ? "The task is archived" : null,
				lookup: (int tid, string root, string relative, ContentFileReady ready) {
					assert(tid == 7 && root == "/w/a b", root);
					lookups ~= relative;
					ready(archived ? ContentFileResult(reason: "The task is archived")
						: ContentFileResult(true, cast(immutable(ubyte)[]) marker));
				},
				clock: () => now));

		HttpResponse exchange(string resource, string host, string method = "GET",
			string[string] fields = null, bool loggedIn = false, string secondHost = null)
		{
			adapter.startHttpServer(null, null);
			auto server = adapter.server;
			server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM,
				cast(ProtocolType) 0, new UnixAddress(socketPath), socketPath)]);
			scope (exit)
				if (exists(socketPath))
					remove(socketPath);

			auto req = new HttpRequest();
			req.resource = resource;
			req.method = method;
			if (host !is null)
				req.headers["Host"] = host;
			if (secondHost !is null)
				req.headers.add("Host", secondHost);
			foreach (name, value; fields)
				req.headers[name] = value;
			if (loggedIn && cookie !is null)
				req.headers["Cookie"] = cookie;
			auto connector = localEndpointConnector(socketPath);
			auto client = new HttpClient(Duration.zero, connector);
			auto guard = HangGuard("content host HTTP response", {
				abortTestConnection(connector.getConnection());
				adapter.stopAuthSweep();
				server.close();
			});
			scope (exit) guard.cancel();
			HttpResponse observed;
			string disconnectReason;
			client.handleResponse = (HttpResponse response, string reason) {
				if (guard.fired)
					return;
				guard.cancel();
				observed = response;
				disconnectReason = reason;
				adapter.stopAuthSweep();
				server.close();
			};
			client.request(req);
			socketManager.loop();
			guard.assertNotFired();
			assert(observed !is null, disconnectReason);
			return observed;
		}

		auto navigation = ["Sec-Fetch-Site": "same-origin", "Sec-Fetch-Dest": "iframe"];
		HttpResponse wrapper(string resource, string host = mainHost)
		{
			return exchange(resource, host, "GET", navigation, true);
		}
		HttpResponse content(string resource, string destination = null)
		{
			return exchange(resource, contentHost, "GET",
				destination is null ? null : ["Sec-Fetch-Dest": destination]);
		}
		void assertNotFound(HttpResponse response)
		{
			assert(response.status == HttpStatusCode.NotFound, response.status.to!string);
			assert(responseBody(response).length == 0);
			assert(response.headers.getAll("Set-Cookie").length == 0);
			foreach (name, value; ["Content-Security-Policy": contentCsp ~ "'none'",
				"Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff",
				"X-DNS-Prefetch-Control": "off", "Cache-Control": "no-store"])
				assert(response.headers.get(name, "") == value, name);
		}
		string documentToken(string html)
		{
			auto offset = html.indexOf(frameStart);
			assert(offset >= 0, html);
			auto begin = offset + frameStart.length;
			assert(html[begin + 43 .. $].startsWith("/index.html\""), html);
			return html[begin .. begin + 43];
		}

		if (authEnabled)
		{
			auto redirect = exchange(preview, mainHost, "GET", navigation);
			assert(redirect.status == HttpStatusCode.SeeOther);
			assert(redirect.headers.get("Location", "").startsWith("/_/auth/login?next=%2F_%2Fpreview%3F"));
			// The HTTP client derives its port after the final colon.
			foreach (badHost; ["a;script-src *", "a b", "a\"b", null, "[bad]", "a.\xFFexample", "[::1\0junk]:3940"])
				assert(wrapper(preview, badHost).status == HttpStatusCode.BadRequest, badHost);
			assert(exchange(preview, mainHost, "GET", navigation, true, "other.example")
				.status == HttpStatusCode.BadRequest);

			foreach (host; ["cydo.example", "[::1]:3940"])
			{
				auto disabled = wrapper(preview, host);
				auto disabledBody = responseBody(disabled);
				assert(disabled.status == HttpStatusCode.OK);
				assert(disabledBody.canFind("CYDO_CONTENT_HOST") && disabledBody.canFind("/_/api/live-file?"));
				assert(!disabledBody.canFind("<iframe"));
				assert(!disabled.headers.get("Content-Security-Policy", "").canFind("frame-src"));
			}
		}
		assert(exchange(preview, mainHost, "GET", null, true).status == HttpStatusCode.Forbidden);
		assert(exchange(preview, mainHost, "GET", ["Sec-Fetch-Site": "cross-site", "Sec-Fetch-Dest": "iframe"], true)
			.status == HttpStatusCode.Forbidden);
		foreach (path; ["relative.html", "/w/../a.html", "/w/a.html/", "/w/a.txt", "/w//a.html", "/w/a%00.html"])
			assert(wrapper("/_/preview?tid=7&path=" ~ path).status == HttpStatusCode.BadRequest, path);
		auto unavailable = responseBody(wrapper("/_/preview?tid=8&path=/w/a.html"));
		assert(unavailable.canFind("Unavailable: Task not found") && !unavailable.canFind("<iframe"));

		auto page = wrapper(preview, "LOCALHOST:3940");
		assert(page.status == HttpStatusCode.OK);
		foreach (name, value; ["Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": wrapperCsp,
			"Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff", "Cache-Control": "no-store"])
			assert(page.headers.get(name, "") == value, name);
		auto html = responseBody(page);
		assert(html.canFind("sandbox=\"\" referrerpolicy=\"no-referrer\" title=\"/w/a b/index.html\""), html);
		auto token = documentToken(html);
		assert(responseBody(wrapper(preview)) == html);
		auto escaped = responseBody(wrapper("/_/preview?tid=7&path=/w/a%20b/%3C%22%26%27.html"));
		assert(escaped.canFind("<title>&lt;&quot;&amp;&apos;.html · CyDo</title>"), escaped);
		assert(escaped.canFind("title=\"/w/a b/&lt;&quot;&amp;&apos;.html\""), escaped);

		auto prefix = "/" ~ token ~ "/";
		auto file = prefix ~ "index.html";
		foreach (resource; ["/", "/index.html", "/_/ws", "/_/api/live-file?tid=1&path=/x",
			"/_/auth/login", "/manifest.json", "/_/assets/x.js"])
			assertNotFound(content(resource));
		assertNotFound(exchange("/_/ws", contentHost, "GET", [
			"Upgrade": "websocket", "Connection": "Upgrade",
			"Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version": "13",
		]));
		assertNotFound(exchange(file, contentHost, "POST"));
		foreach (resource; [prefix, "/" ~ token, prefix ~ "/a", prefix ~ "%2e%2e/a", prefix ~ "./a",
			prefix ~ "a%2Fb", prefix ~ "a%00", prefix ~ "%ff", prefix ~ "x.js", prefix ~ "x.xhtml",
			prefix ~ "x.pdf", prefix ~ "file", "/unknown/a.html"])
			assertNotFound(content(resource));
		auto forged = (token[0] == 'A' ? "B" : "A") ~ token[1 .. $];
		assertNotFound(content("/" ~ forged ~ "/index.html", "iframe"));
		assertNotFound(content("/\xFF" ~ token[1 .. $] ~ "/index.html", "iframe"));
		assertNotFound(content(prefix ~ "\xFF.png"));
		assert(lookups.length == 0);

		auto inlineDoc = content(file ~ "?ignored", "iframe");
		assert(inlineDoc.status == HttpStatusCode.OK && responseBody(inlineDoc) == marker);
		assert(lookups == ["index.html"]);
		foreach (name, value; ["Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": contentCsp ~ mainHost,
			"Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff",
			"X-DNS-Prefetch-Control": "off", "Cache-Control": "no-store"])
			assert(inlineDoc.headers.get(name, "") == value, name);
		foreach (name; ["Content-Disposition", "Cross-Origin-Resource-Policy", "Set-Cookie"])
			assert(inlineDoc.headers.getAll(name).length == 0, name);
		foreach (dest; ["document", null])
			assert(content(file, dest).headers.get("Content-Disposition", "") == "attachment");
		auto svg = content(prefix ~ "a.svg", "image");
		assert(svg.status == HttpStatusCode.OK);
		assert(svg.headers.get("Content-Type", "") == "image/svg+xml");
		assert(svg.headers.getAll("Content-Disposition").length == 0);
		assert(content(prefix ~ "a.svg", "document").headers.get("Content-Disposition", "") == "attachment");
		assert(content(prefix ~ "a.woff2", "font").headers.get("Access-Control-Allow-Origin", "") == "*");
		foreach (asset, expectedType; ["sub/b%20c.png": "image/png", "a.css": "text/css"])
		{
			auto response = content(prefix ~ asset);
			assert(response.status == HttpStatusCode.OK);
			assert(response.headers.get("Content-Type", "") == expectedType);
			assert(response.headers.getAll("Access-Control-Allow-Origin").length == 0);
		}
		assert(lookups.canFind("sub/b c.png"));

		now = start + 29.minutes;
		assert(content(file, "iframe").status == HttpStatusCode.OK);
		now = start + 58.minutes;
		assert(content(file, "iframe").status == HttpStatusCode.OK);
		archived = true;
		assertNotFound(content(file, "iframe"));
		assert(responseBody(wrapper(preview)).canFind("Unavailable: The task is archived"));
		archived = false;
		now = start + 88.minutes;
		assertNotFound(content(file, "iframe"));

		if (authEnabled)
		{
			auto renewedFile = "/" ~ documentToken(responseBody(wrapper(preview))) ~ "/index.html";
			assert(renewedFile != file && content(renewedFile, "iframe").status == HttpStatusCode.OK);
			auto logout = exchange("/_/auth/logout", mainHost, "POST", ["Origin": "http://" ~ mainHost], true);
			assert(logout.status == HttpStatusCode.SeeOther);
			auto previousLookups = lookups.length;
			assertNotFound(content(renewedFile, "iframe"));
			assert(lookups.length == previousLookups);
		}
	}
}
