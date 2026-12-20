module cydo.agent.drivers.opencode.server;

import core.time : Duration;

import std.algorithm.searching : startsWith;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.string : indexOf;
import std.typecons : Nullable;

import ae.net.asockets : ConnectionState, DisconnectType, onNextTick, socketManager;
import ae.net.http.client : HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.sse : SseEvent, SseReader, connectSse;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.utils.array : asBytes;
import ae.utils.promise : Promise;

import cydo.agent.process : AgentProcess, FramingMode, SpawnInvocation, ProcessPurpose, ProcessSpec;
import cydo.foundation.json : isOwnedJson, JSONFragment, JSONOptional, JSONRequired, jsonParse, toJson;

/// Explicit event-type subscription list for `GET /api/event?types=...`.
/// `server.connected` is always emitted first by OpenCode regardless of `types`.
immutable string[] subscribedEventTypes = [
	"session.created",
	"session.forked",
	"session.revert.staged",
	"session.revert.cleared",
	"session.revert.committed",
	"session.inbox.enqueued",
	"session.inbox.delivered",
	"session.inbox.cancelled",
	"session.synthetic",
	"session.instructions.updated",
	"session.skill.activated",
	"session.execution.started",
	"session.execution.succeeded",
	"session.execution.failed",
	"session.execution.interrupted",
	"session.step.started",
	"session.step.ended",
	"session.step.failed",
	"session.text.started",
	"session.text.delta",
	"session.text.ended",
	"session.reasoning.started",
	"session.reasoning.delta",
	"session.reasoning.ended",
	"session.tool.input.started",
	"session.tool.input.delta",
	"session.tool.input.ended",
	"session.tool.called",
	"session.tool.progress",
	"session.tool.success",
	"session.tool.failed",
	"session.retry.scheduled",
	"session.compaction.started",
	"session.compaction.delta",
	"session.compaction.ended",
	"session.compaction.failed",
	"permission.asked",
	"permission.replied",
	"form.created",
	"form.replied",
	"form.cancelled",
	"shell.created",
	"shell.exited",
	"shell.deleted",
	"experimental.job.updated",
];

private struct ReadinessLine
{
	@JSONRequired string url;
}

private struct HandshakeLocationRef
{
	@JSONRequired string directory;
}

private struct ServerConnectedData
{
	@JSONOptional string stream;
}

private struct ServerConnectedEvent
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONOptional JSONFragment metadata;
	@JSONOptional Nullable!HandshakeLocationRef location;
	@JSONRequired ServerConnectedData data;
}

/// Decode the first stdout line from `opencode serve --stdio --port 0`.
/// Accepts strictly `{"url":"http://127.0.0.1:<port>"}` and rejects any other
/// scheme, host, path, or extra JSON fields.
string decodeReadinessLine(string line)
{
	auto parsed = jsonParse!ReadinessLine(line);
	enum prefix = "http://127.0.0.1:";
	enforce(parsed.url.startsWith(prefix),
		"Invalid OpenCode readiness URL (must be http://127.0.0.1:<port>): " ~ parsed.url);
	auto portText = parsed.url[prefix.length .. $];
	enforce(portText.length > 0 && portText.length <= 5,
		"Invalid OpenCode readiness port: " ~ parsed.url);
	foreach (c; portText)
		enforce(c >= '0' && c <= '9', "Invalid OpenCode readiness URL: " ~ parsed.url);
	auto port = portText.to!uint;
	enforce(port >= 1 && port <= 65535, "Out-of-range OpenCode readiness port: " ~ parsed.url);
	return parsed.url;
}

/// Build the HTTP Basic Authorization header for `opencode:<password>`.
string basicAuthHeader(string password)
{
	return "Basic " ~ Base64.encode(cast(const(ubyte)[])("opencode:" ~ password)).idup;
}

/// Build the `/api/event?types=...` path for the given subscribed event types.
string eventStreamPath(const(string)[] types = subscribedEventTypes)
{
	if (types.length == 0)
		return "/api/event";
	string path = "/api/event?";
	foreach (i, type; types)
	{
		if (i > 0)
			path ~= "&";
		path ~= "types=" ~ type;
	}
	return path;
}

/// A request abandoned by the owner's explicit close.
final class OpencodeHttpClosed : Exception
{
	this() { super("OpenCode HTTP client closed"); }
}

/// Raised when OpenCode returns a non-2xx HTTP status.
final class OpencodeHttpException : Exception
{
	ushort statusCode;
	string responseBody;

	this(ushort statusCode, string responseBody, string file = __FILE__, size_t line = __LINE__)
	{
		this.statusCode = statusCode;
		this.responseBody = responseBody;
		auto msg = responseBody.length > 0
			? format!"OpenCode HTTP %d: %s"(statusCode, responseBody)
			: format!"OpenCode HTTP %d"(statusCode);
		super(msg, file, line);
	}
}

struct HttpJsonResponse
{
	ushort status;
	string responseBody;
}

static assert(isOwnedJson!HttpJsonResponse);

/// Subclass of ae's `HttpClient` exposing hard abort: clears ae's internal
/// `requestQueue` and disconnects with `DisconnectType.error` so neither
/// buffered writes nor queued requests can reach the wire after `close()`.
private final class CancellableHttpClient : HttpClient
{
	this(Duration timeout)
	{
		super(timeout);
	}

	void abort(string reason)
	{
		handleResponseHeaders = null;
		handleResponse = null;
		handleDisconnect = null;
		requestQueue = null;
		if (conn !is null && conn.state != ConnectionState.disconnected)
			conn.disconnect(reason, DisconnectType.error);
	}
}

/// Authenticated sequential HTTP/1.1 JSON client for a leased OpenCode server.
final class OpencodeHttpClient
{
	private string baseUrl_;
	private string authHeader_;
	private CancellableHttpClient client_;

	private struct PendingRequest
	{
		string method;
		string path;
		string jsonBody;
		string directory;
		void delegate(HttpJsonResponse) onSuccess;
		void delegate(Exception) onError;
	}

	private PendingRequest[] queue_;
	private PendingRequest active_;
	private bool inFlight_;
	private bool pumpScheduled_;
	private bool closed_;

	this(string baseUrl, string password)
	{
		this.baseUrl_ = baseUrl;
		this.authHeader_ = basicAuthHeader(password);
	}

	private this() {}

	/// Use a separately cancellable connection for requests that may depend on
	/// native progress. Ordinary requests stay serialized to preserve mutation
	/// and startup order. The EOF wait can depend on permission/form replies.
	OpencodeHttpClient independent()
	{
		auto client = new OpencodeHttpClient;
		client.baseUrl_ = baseUrl_;
		client.authHeader_ = authHeader_;
		return client;
	}

	@property string baseUrl() const { return baseUrl_; }
	@property string authHeader() const { return authHeader_; }
	@property bool closed() const { return closed_; }

	private void enqueue(string method, string path, string jsonBody, string directory,
		void delegate(HttpJsonResponse) onSuccess, void delegate(Exception) onError)
	{
		if (closed_)
			throw new OpencodeHttpClosed;
		queue_ ~= PendingRequest(method, path, jsonBody, directory, onSuccess, onError);
		schedulePump();
	}

	/// Send an authenticated HTTP request. Fails fast if the client is closed.
	/// Rejects with `OpencodeHttpException` on any non-2xx status or with
	/// `Exception` on transport error.
	Promise!HttpJsonResponse request(string method, string path, string jsonBody = null, string directory = null)
	{
		auto promise = new Promise!HttpJsonResponse;
		enqueue(method, path, jsonBody, directory,
			(HttpJsonResponse resp) { promise.fulfill(resp); },
			(Exception e) { promise.reject(e); });
		return promise;
	}

	Promise!HttpJsonResponse contextUsage(string sessionId)
	{
		return request("GET", "/api/experimental/session/" ~ sessionId ~ "/context/usage");
	}

	private void schedulePump()
	{
		if (inFlight_ || pumpScheduled_ || queue_.length == 0)
			return;
		pumpScheduled_ = true;
		onNextTick(socketManager, {
			pumpScheduled_ = false;
			pump();
		});
	}

	/// Synchronously decode a 2xx JSON response inside the transport callback
	/// before settling any caller promise, eliminating intermediate close windows.
	package(cydo) void requestJsonSync(T)(string method, string path, string jsonBody,
		void delegate(T) onSuccess, void delegate(Exception) onError)
	{
		enqueue(method, path, jsonBody, null,
			(HttpJsonResponse resp) {
				T decoded;
				try
					decoded = jsonParse!T(resp.responseBody);
				catch (Exception e)
				{
					onError(e);
					return;
				}
				onSuccess(decoded);
			},
			onError);
	}

	/// Send an authenticated HTTP request and decode the JSON body into `T`.
	Promise!T requestJson(T)(string method, string path, string jsonBody = null)
	{
		auto promise = new Promise!T;
		requestJsonSync!T(method, path, jsonBody,
			(T value) { promise.fulfill(value); },
			(Exception e) { promise.reject(e); });
		return promise;
	}

	/// Serialize `payload` as JSON, send an authenticated POST, and decode `T`.
	Promise!T postJson(T, Req)(string path, auto ref const Req payload)
	{
		return requestJson!T("POST", path, toJson(payload));
	}

	/// Close the active connection and reject in-flight and queued requests.
	/// Idempotent: calling `close()` more than once is a no-op.
	/// Uses `CancellableHttpClient.abort` so no queued or connecting request reaches the wire.
	void close()
	{
		if (closed_)
			return;
		closed_ = true;
		auto wasInFlight = inFlight_;
		auto active = active_;
		inFlight_ = false;
		active_ = PendingRequest.init;

		if (client_ !is null)
		{
			auto c = client_;
			client_ = null;
			c.abort("OpenCode HTTP client closed");
		}
		if (wasInFlight && active.onError !is null)
			active.onError(new OpencodeHttpClosed);

		auto pending = queue_;
		queue_ = null;
		foreach (ref req; pending)
			if (req.onError !is null)
				req.onError(new OpencodeHttpClosed);
	}

	private void pump()
	{
		if (inFlight_ || queue_.length == 0)
			return;
		inFlight_ = true;
		active_ = queue_[0];
		auto current = active_;
		queue_ = queue_[1 .. $];

		// OpenCode can retire idle JSON connections while a turn is still running.
		client_ = new CancellableHttpClient(Duration.zero);

		auto req = new HttpRequest(baseUrl_ ~ current.path);
		req.method = current.method;
		req.headers["Authorization"] = authHeader_;
		if (current.directory.length)
		{
			import std.uri : encodeComponent;
			req.headers["x-opencode-directory"] = encodeComponent(current.directory);
		}
		if (current.jsonBody !is null)
		{
			req.headers["Content-Type"] = "application/json";
			req.data = DataVec(Data(current.jsonBody.asBytes));
		}

		client_.handleResponse = (HttpResponse response, string disconnectReason) {
			inFlight_ = false;
			active_ = PendingRequest.init;
			client_ = null;
			if (response is null)
			{
				current.onError(new Exception(
					"OpenCode HTTP request failed: " ~ disconnectReason));
			}
			else
			{
				auto status = cast(ushort) response.status;
				auto bodyText = cast(string) response.getContent().toGC();
				if (status < 200 || status >= 300)
					current.onError(new OpencodeHttpException(status, bodyText));
				else
					current.onSuccess(HttpJsonResponse(status, bodyText));
			}
			schedulePump();
		};

		client_.request(req);
	}
}

/// Event subscription over ae's `connectSse` + `SseReader`.
/// Requires `server.connected` as the first event, rejects any SSE `event:`
/// type other than `"message"`, and fails on any disconnect while the server
/// process is still alive.
final class OpencodeEventSubscription
{
	void delegate(string streamId) onConnected;
	void delegate(string rawJson) onEvent;
	void delegate(string reason) onStartupError;
	void delegate(string reason) onStreamError;
	void delegate() onClosed;

	private enum Lifecycle { initial, started, closed }
	private CancellableHttpClient connectClient_;
	private SseReader reader_;
	private Lifecycle lifecycle_ = Lifecycle.initial;
	private bool connected_;
	private bool processAlive_ = true;

	/// Open `GET <baseUrl>/api/event?types=...` with Basic auth.
	/// Single-use: fails fast if called more than once or after `close()`.
	void connect(string baseUrl, string password, const(string)[] types = subscribedEventTypes)
	{
		enforce(lifecycle_ == Lifecycle.initial,
			lifecycle_ == Lifecycle.started
				? "OpenCode event subscription already started"
				: "OpenCode event subscription already closed");
		lifecycle_ = Lifecycle.started;
		auto req = new HttpRequest(baseUrl ~ eventStreamPath(types));
		req.headers["Authorization"] = basicAuthHeader(password);

		onNextTick(socketManager, {
			if (lifecycle_ == Lifecycle.closed)
				return;
			connectClient_ = new CancellableHttpClient(Duration.zero);
			connectSse(connectClient_, req, &onSseOpen, &onSseConnectError);
		});
	}

	@property bool connected() const { return connected_; }

	/// Mark the owning server process as exited so a subsequent SSE disconnect
	/// is treated as a normal shutdown rather than a protocol failure.
	void markProcessExited()
	{
		processAlive_ = false;
	}

	/// Intentionally close the subscription without raising an error.
	/// Idempotent: calling `close()` more than once is a no-op.
	/// Hard-aborts an in-flight connection if response headers have not yet arrived.
	void close()
	{
		if (lifecycle_ == Lifecycle.closed)
			return;
		lifecycle_ = Lifecycle.closed;
		if (reader_ !is null)
		{
			auto r = reader_;
			reader_ = null;
			r.handleDisconnect = null;
			r.disconnect("OpenCode event subscription closed", DisconnectType.error);
		}
		else if (connectClient_ !is null)
		{
			auto c = connectClient_;
			connectClient_ = null;
			c.abort("OpenCode event subscription closed");
		}
	}

	private void onSseOpen(SseReader sse, HttpResponse response)
	{
		connectClient_ = null;
		reader_ = sse;
		sse.handleEvent = &onSseEvent;
		sse.handleDisconnect = &onSseDisconnect;
	}

	private void onSseConnectError(string reason)
	{
		connectClient_ = null;
		lifecycle_ = Lifecycle.closed;
		if (onStartupError)
			onStartupError(reason);
	}

	private void onSseEvent(SseEvent ev)
	{
		if (ev.type != "message")
		{
			fail("Unexpected OpenCode SSE event type: " ~ ev.type ~ " raw=" ~ ev.data);
			return;
		}
		if (!connected_)
		{
			ServerConnectedEvent first;
			try
				first = jsonParse!ServerConnectedEvent(ev.data);
			catch (Exception e)
			{
				fail("Invalid initial OpenCode event (expected server.connected): " ~ e.msg ~ " raw=" ~ ev.data);
				return;
			}
			if (first.type != "server.connected")
			{
				fail("Expected server.connected as first OpenCode event, got: " ~ first.type ~ " raw=" ~ ev.data);
				return;
			}
			connected_ = true;
			if (onConnected)
				onConnected(first.data.stream);
			return;
		}
		if (onEvent)
			onEvent(ev.data);
	}

	private void onSseDisconnect(string reason, DisconnectType type)
	{
		reader_ = null;
		lifecycle_ = Lifecycle.closed;
		if (processAlive_)
		{
			auto msg = reason.length > 0
				? "OpenCode event stream closed: " ~ reason
				: "OpenCode event stream closed";
			if (!connected_)
			{
				if (onStartupError)
					onStartupError(msg);
			}
			else
			{
				if (onStreamError)
					onStreamError(msg);
			}
		}
		else
		{
			if (onClosed)
				onClosed();
		}
	}

	private void fail(string reason)
	{
		auto wasConnected = connected_;
		lifecycle_ = Lifecycle.closed;
		if (reader_ !is null)
		{
			auto r = reader_;
			reader_ = null;
			r.handleDisconnect = null;
			r.disconnect(reason);
		}
		if (!wasConnected)
		{
			if (onStartupError)
				onStartupError(reason);
		}
		else
		{
			if (onStreamError)
				onStreamError(reason);
		}
	}
}

/// Manages a leased `opencode serve --stdio --port 0` child process via `AgentProcess`.
/// The first stdout line supplies the loopback URL; any subsequent stdout line
/// is surfaced via `onUnexpectedStdout`. Closing stdin ends the lease.
final class OpencodeServerLease
{
	void delegate(string url) onReady;
	void delegate(string reason) onReadyError;
	void delegate(string line) onUnexpectedStdout;
	void delegate(string line) onStderr;
	void delegate(int status) onExit;

	private enum Lifecycle { initial, started, closed }
	private enum Readiness { pending, ready, failed }
	private AgentProcess proc_;
	private Lifecycle lifecycle_ = Lifecycle.initial;
	private Readiness readiness_ = Readiness.pending;
	private bool exited_;

	@property bool alive() const { return proc_ !is null && !exited_; }
	@property inout(AgentProcess) process() inout { return proc_; }

	version (unittest)
	void start(string[] args, string[string] env, string workDir)
	{
		start(SpawnInvocation.directForTest(ProcessSpec(args, env, workDir)));
	}

	void start(SpawnInvocation launch, ProcessPurpose purpose = ProcessPurpose.agent)
	{
		enforce(lifecycle_ == Lifecycle.initial,
			lifecycle_ == Lifecycle.started
				? "OpenCode server lease already started"
				: "OpenCode server lease already closed");
		lifecycle_ = Lifecycle.started;

		proc_ = new AgentProcess(launch,
			noStdin: false, mode: FramingMode.ndjson, logName: "opencode-serve",
			purpose: purpose);
		proc_.onStdoutLine = &handleStdout;
		proc_.onStderrLine = (string line) {
			if (lifecycle_ == Lifecycle.closed)
				return;
			if (onStderr)
				onStderr(line);
		};
		proc_.onExit = (int status) {
			exited_ = true;
			if (readiness_ == Readiness.pending)
			{
				readiness_ = Readiness.failed;
				if (onReadyError)
					onReadyError(format!"OpenCode server exited before readiness (status %d)"(status));
			}
			if (onExit)
				onExit(status);
		};
	}

	/// End the lease by closing stdin; OpenCode exits cleanly on EOF.
	/// Idempotent: calling `close()` more than once is a no-op.
	/// Terminal: suppresses any further stdout/stderr callbacks, settles pending
	/// readiness once as cancelled, and forbids any later `start()`.
	void close()
	{
		if (lifecycle_ == Lifecycle.closed)
			return;
		lifecycle_ = Lifecycle.closed;
		if (readiness_ == Readiness.pending)
		{
			readiness_ = Readiness.failed;
			if (onReadyError)
				onReadyError("OpenCode server lease closed before readiness");
		}
		if (proc_ !is null && !exited_)
			proc_.closeInput();
	}

	void kill()
	{
		if (proc_ !is null)
			proc_.kill();
	}

	private void handleStdout(string line)
	{
		if (lifecycle_ == Lifecycle.closed)
			return;
		final switch (readiness_)
		{
		case Readiness.pending:
			string url;
			try
				url = decodeReadinessLine(line);
			catch (Exception e)
			{
				readiness_ = Readiness.failed;
				if (onReadyError)
					onReadyError(e.msg);
				close();
				return;
			}
			readiness_ = Readiness.ready;
			if (onReady)
				onReady(url);
			return;

		case Readiness.failed:
			return;

		case Readiness.ready:
			if (onUnexpectedStdout)
				onUnexpectedStdout(line);
			return;
		}
	}
}

// ── Unit tests ───────────────────────────────────────────────────────────────

@("OpenCode readiness line decode accepts 127.0.0.1 http and rejects everything else")
unittest
{
	import std.exception : assertThrown;

	assert(decodeReadinessLine(`{"url":"http://127.0.0.1:41234"}`) == "http://127.0.0.1:41234");
	assert(decodeReadinessLine(`{"url":"http://127.0.0.1:1"}`) == "http://127.0.0.1:1");
	assert(decodeReadinessLine(`{"url":"http://127.0.0.1:65535"}`) == "http://127.0.0.1:65535");

	// Reject wrong scheme, wrong host, path, invalid port, or extra fields.
	assertThrown!Exception(decodeReadinessLine(`{"url":"https://127.0.0.1:41234"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://localhost:41234"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://0.0.0.0:41234"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.2:41234"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.1:41234/api"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.1:0"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.1:70000"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.1"}`));
	assertThrown!Exception(decodeReadinessLine(`{"url":"http://127.0.0.1:41234","extra":1}`));
	assertThrown!Exception(decodeReadinessLine(`not json`));
}

version (unittest)
{
	import core.time : seconds;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.http.sse : SseConnection, startSseResponse;
	import cydo.foundation.testing : HangGuard;

	package struct LoopbackFixture
	{
		HttpServer server;
		ushort port;
		string baseUrl;

		static LoopbackFixture start(void delegate(HttpRequest, HttpServerConnection) handler)
		{
			LoopbackFixture f;
			f.server = new HttpServer(5.seconds);
			f.server.handleRequest = handler;
			f.port = f.server.listen(0, "127.0.0.1");
			f.baseUrl = format!"http://127.0.0.1:%d"(f.port);
			return f;
		}

		void stop()
		{
			if (server !is null)
				server.close();
		}
	}
}

@("OpenCode HTTP client sends Basic auth on each connection, decodes typed JSON, and fails on non-2xx")
unittest
{
	string[] seenAuth;
	string[] seenPaths;
	bool[size_t] seenConnections;

	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		seenAuth ~= req.headers.get("Authorization", "");
		seenPaths ~= req.resource;
		seenConnections[cast(size_t) cast(void*) conn] = true;
		auto resp = new HttpResponse;
		if (req.resource == "/api/ok")
		{
			resp.status = HttpStatusCode.OK;
			resp.headers["Content-Type"] = "application/json";
			resp.data = DataVec(Data(`{"id":"ses_1"}`.asBytes));
		}
		else if (req.resource == "/api/ok2")
		{
			resp.status = HttpStatusCode.OK;
			resp.headers["Content-Type"] = "application/json";
			resp.data = DataVec(Data(`{"id":"ses_2"}`.asBytes));
		}
		else
		{
			resp.status = HttpStatusCode.Unauthorized;
			resp.headers["Content-Type"] = "application/json";
			resp.data = DataVec(Data(`{"error":"bad credentials"}`.asBytes));
		}
		conn.sendResponse(resp);
	});
	scope (exit) fixture.stop();

	struct OkResp { string id; }
	auto client = new OpencodeHttpClient(fixture.baseUrl, "secret-pw");
	auto guard = HangGuard("OpenCode HTTP client test", { client.close(); fixture.stop(); });
	string gotId1, gotId2;
	OpencodeHttpException gotErr;

	client.requestJson!OkResp("GET", "/api/ok").then((OkResp r1) {
		gotId1 = r1.id;
		client.requestJson!OkResp("GET", "/api/ok2").then((OkResp r2) {
			gotId2 = r2.id;
			client.request("GET", "/api/fail").then(
				(HttpJsonResponse) { assert(false, "expected non-2xx rejection"); },
				(Exception e) {
					gotErr = cast(OpencodeHttpException) e;
					guard.cancel();
					client.close();
					fixture.stop();
				},
			);
		});
	});

	socketManager.loop();
	guard.assertNotFired();

	assert(gotId1 == "ses_1");
	assert(gotId2 == "ses_2");
	assert(gotErr !is null);
	assert(gotErr.statusCode == 401);
	assert(gotErr.responseBody == `{"error":"bad credentials"}`);
	// Literal Base64 of "opencode:secret-pw", independent of basicAuthHeader().
	enum expectedAuth = "Basic b3BlbmNvZGU6c2VjcmV0LXB3";
	assert(seenAuth == [expectedAuth, expectedAuth, expectedAuth]);
	assert(seenPaths == ["/api/ok", "/api/ok2", "/api/fail"]);
	assert(seenConnections.length == 3, "expected one connection per JSON request");
}

@("OpenCode HTTP client close cancels in-flight connecting and queued requests before wire")
unittest
{
	import core.time : msecs;
	import ae.sys.timing : setTimeout;

	int serverHits;
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		++serverHits;
		auto resp = new HttpResponse;
		resp.status = HttpStatusCode.OK;
		resp.data = DataVec(Data(`{}`.asBytes));
		conn.sendResponse(resp);
	});
	scope (exit) fixture.stop();

	auto client = new OpencodeHttpClient(fixture.baseUrl, "secret-pw");
	bool firstRejected, secondRejected;
	bool anyFulfilled;

	client.request("POST", "/first", `{"a":1}`).then(
		(HttpJsonResponse) { anyFulfilled = true; },
		(Exception) { firstRejected = true; },
	);
	client.request("POST", "/second", `{"a":2}`).then(
		(HttpJsonResponse) { anyFulfilled = true; },
		(Exception) { secondRejected = true; },
	);
	client.close();

	auto timer = setTimeout({ fixture.stop(); }, 50.msecs);
	scope (exit) if (timer.isWaiting()) timer.cancel();
	socketManager.loop();

	assert(!anyFulfilled, "closed HTTP client must not fulfill requests");
	assert(firstRejected && secondRejected, "closed HTTP client must reject in-flight and queued requests");
	assert(serverHits == 0, "closed HTTP client must not deliver cancelled requests to server");
}

@("OpenCode HTTP client close after ae queues connecting request never reaches wire")
unittest
{
	import core.time : msecs;
	import ae.sys.timing : setTimeout;

	int serverHits;
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		++serverHits;
		auto resp = new HttpResponse;
		resp.status = HttpStatusCode.OK;
		resp.data = DataVec(Data(`{}`.asBytes));
		conn.sendResponse(resp);
	});
	scope (exit) fixture.stop();

	auto client = new OpencodeHttpClient(fixture.baseUrl, "secret-pw");
	bool firstRejected, secondRejected, anyFulfilled;

	client.request("POST", "/first", `{"a":1}`).then(
		(HttpJsonResponse) { anyFulfilled = true; },
		(Exception) { firstRejected = true; },
	);
	client.request("POST", "/second", `{"a":2}`).then(
		(HttpJsonResponse) { anyFulfilled = true; },
		(Exception) { secondRejected = true; },
	);
	// Scheduled after client's own onNextTick dispatch so ae has queued and started connecting.
	onNextTick(socketManager, { client.close(); });

	auto timer = setTimeout({ fixture.stop(); }, 50.msecs);
	scope (exit) if (timer.isWaiting()) timer.cancel();
	socketManager.loop();

	assert(!anyFulfilled, "HTTP client closed during connect must not fulfill");
	assert(firstRejected && secondRejected, "HTTP client closed during connect must reject all promises");
	assert(serverHits == 0, "HTTP client closed during connect must not send request to server");
}

@("OpenCode HTTP client requestJson rejects if closed while in-flight")
unittest
{
	struct OkResp { string id; }

	OpencodeHttpClient client;
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		// Hold response until client closes.
		onNextTick(socketManager, { client.close(); });
	});
	scope (exit) fixture.stop();

	client = new OpencodeHttpClient(fixture.baseUrl, "secret-pw");
	auto guard = HangGuard("OpenCode requestJson close barrier", { client.close(); fixture.stop(); });
	bool fulfilled, rejected;

	client.requestJson!OkResp("GET", "/api/ok").then(
		(OkResp) { fulfilled = true; guard.cancel(); fixture.stop(); },
		(Exception) { rejected = true; guard.cancel(); fixture.stop(); },
	);

	socketManager.loop();
	guard.assertNotFired();

	assert(!fulfilled, "requestJson must not fulfill after client.close()");
	assert(rejected, "requestJson must reject when closed while in-flight");
}

@("OpenCode HTTP client fails fast after close and close() is idempotent")
unittest
{
	import std.exception : assertThrown;

	struct Payload { string x; }
	struct Resp { string ok; }

	auto client = new OpencodeHttpClient("http://127.0.0.1:1", "pw");
	client.close();
	client.close(); // Idempotent no-op.
	assert(client.closed);
	assertThrown!Exception(client.request("GET", "/api/ok"));
	assertThrown!Exception(client.requestJson!Resp("GET", "/api/ok"));
	assertThrown!Exception(client.postJson!Resp("/api/ok", Payload("a")));
}

@("OpenCode SSE subscription sends Basic auth, requires server.connected, and delivers events")
unittest
{
	string seenAuth;
	string seenResource;

	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		seenAuth = req.headers.get("Authorization", "");
		seenResource = req.resource;
		auto sse = startSseResponse(conn);
		sse.sendComment("heartbeat");
		sse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-1"}}`);
		sse.sendEvent(`{"id":"evt_2","type":"session.execution.started","data":{"sessionID":"ses_1"}}`);
	});
	scope (exit) fixture.stop();

	auto sub = new OpencodeEventSubscription;
	auto guard = HangGuard("OpenCode SSE basic test", { sub.close(); fixture.stop(); });
	string connectedStream;
	string[] received;
	string startupErr;
	string streamErr;

	sub.onConnected = (string streamId) { connectedStream = streamId; };
	sub.onEvent = (string raw) {
		received ~= raw;
		guard.cancel();
		sub.close();
		fixture.stop();
	};
	sub.onStartupError = (string r) { startupErr = r; guard.cancel(); fixture.stop(); };
	sub.onStreamError = (string r) { streamErr = r; guard.cancel(); fixture.stop(); };

	sub.connect(fixture.baseUrl, "sse-pw", ["session.execution.started"]);
	socketManager.loop();
	guard.assertNotFired();

	assert(startupErr is null);
	assert(streamErr is null);
	// Literal Base64 of "opencode:sse-pw", independent of basicAuthHeader().
	assert(seenAuth == "Basic b3BlbmNvZGU6c3NlLXB3");
	assert(seenResource == "/api/event?types=session.execution.started");
	assert(connectedStream == "s-1");
	assert(received.length == 1);
	assert(received[0] == `{"id":"evt_2","type":"session.execution.started","data":{"sessionID":"ses_1"}}`);
}

@("OpenCode SSE subscription fails startup on non-200 status or wrong Content-Type")
unittest
{
	foreach (caseIdx; 0 .. 2)
	{
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			auto resp = new HttpResponse;
			if (caseIdx == 0)
			{
				resp.status = HttpStatusCode.Unauthorized;
				resp.headers["Content-Type"] = "text/plain";
				resp.data = DataVec(Data("Unauthorized".asBytes));
			}
			else
			{
				resp.status = HttpStatusCode.OK;
				resp.headers["Content-Type"] = "application/json";
				resp.data = DataVec(Data(`{}`.asBytes));
			}
			conn.sendResponse(resp);
		});

		auto sub = new OpencodeEventSubscription;
		auto guard = HangGuard("OpenCode SSE startup error test", { sub.close(); fixture.stop(); });
		string startupErr;
		sub.onStartupError = (string r) {
			startupErr = r;
			guard.cancel();
			fixture.stop();
		};
		sub.onConnected = (string) { assert(false, "should not connect"); };

		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();

		assert(startupErr.length > 0);
		if (caseIdx == 0)
			assert(startupErr.indexOf("401") >= 0, startupErr);
		else
			assert(startupErr.indexOf("application/json") >= 0, startupErr);
	}
}

@("OpenCode SSE subscription fails when first event is not server.connected")
unittest
{
	auto wrongType = `{"id":"evt_1","type":"session.created","data":{"stream":"s-wrong"}}`;
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		auto sse = startSseResponse(conn);
		sse.sendEvent(wrongType);
	});
	scope (exit) fixture.stop();

	auto sub = new OpencodeEventSubscription;
	auto guard = HangGuard("OpenCode SSE first event test", { sub.close(); fixture.stop(); });
	string startupErr;
	sub.onStartupError = (string r) {
		startupErr = r;
		guard.cancel();
		fixture.stop();
	};
	sub.onConnected = (string) { assert(false, "should not connect"); };

	sub.connect(fixture.baseUrl, "pw");
	socketManager.loop();
	guard.assertNotFired();

	assert(startupErr.indexOf("server.connected") >= 0, startupErr);
	assert(startupErr.indexOf(wrongType) >= 0, startupErr);
}

@("OpenCode SSE subscription accepts server.connected with optional stream, metadata, and location")
unittest
{
	auto handshake = `{"id":"evt_1","type":"server.connected","metadata":{"k":1},"location":{"directory":"/tmp"},"data":{}}`;
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		auto sse = startSseResponse(conn);
		sse.sendEvent(handshake);
	});
	scope (exit) fixture.stop();

	auto sub = new OpencodeEventSubscription;
	auto guard = HangGuard("OpenCode SSE optional stream test", { sub.close(); fixture.stop(); });
	bool gotConnected;
	string gotStream = "unset";
	sub.onConnected = (string s) {
		gotConnected = true;
		gotStream = s;
		sub.close();
		guard.cancel();
		fixture.stop();
	};
	sub.onStartupError = (string r) { assert(false, "unexpected startup error: " ~ r); };

	sub.connect(fixture.baseUrl, "pw");
	socketManager.loop();
	guard.assertNotFired();

	assert(gotConnected);
	assert(gotStream.length == 0);
}

@("OpenCode SSE subscription is single-use, fails fast after close, and drops second frame on close")
unittest
{
	import core.time : msecs;
	import std.exception : assertThrown;
	import ae.sys.timing : setTimeout;

	// 1. connect() after close() throws; repeat close() is idempotent.
	{
		auto sub = new OpencodeEventSubscription;
		sub.close();
		sub.close();
		assertThrown!Exception(sub.connect("http://127.0.0.1:1", "pw"));
	}

	// 2. Second connect() throws and leaves close() owning the single attempt.
	{
		int serverHits;
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			++serverHits;
		});
		scope (exit) fixture.stop();

		auto sub = new OpencodeEventSubscription;
		sub.connect(fixture.baseUrl, "pw");
		assertThrown!Exception(sub.connect(fixture.baseUrl, "pw"));
		sub.close();
		sub.close();

		auto timer = setTimeout({ fixture.stop(); }, 50.msecs);
		scope (exit) if (timer.isWaiting()) timer.cancel();
		socketManager.loop();
		assert(serverHits == 0, "closed single-use subscription must not reach server");
	}

	// 3. Closing inside first onEvent suppresses a second SSE frame delivered in the same burst.
	{
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			auto sse = startSseResponse(conn);
			sse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-burst"}}`);
			sse.sendEvent(`{"id":"evt_2","type":"frame.one","data":{}}`);
			sse.sendEvent(`{"id":"evt_3","type":"frame.two","data":{}}`);
		});
		scope (exit) fixture.stop();

		auto sub = new OpencodeEventSubscription;
		auto guard = HangGuard("OpenCode SSE second frame suppression", { sub.close(); fixture.stop(); });
		string[] received;
		sub.onEvent = (string raw) {
			received ~= raw;
			sub.close();
			guard.cancel();
			fixture.stop();
		};

		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();

		assert(received.length == 1,
			format!"expected 1 event before close, got %d"(received.length));
	}
}

@("OpenCode SSE subscription close before headers cancels connecting or held request")
unittest
{
	import core.time : msecs;
	import ae.sys.timing : setTimeout;

	// 1. Close immediately after connect() -> server never sees the request.
	{
		int serverHits;
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			++serverHits;
		});
		scope (exit) fixture.stop();

		auto sub = new OpencodeEventSubscription;
		bool anyCallback;
		sub.onConnected = (string) { anyCallback = true; };
		sub.onStartupError = (string) { anyCallback = true; };
		sub.onStreamError = (string) { anyCallback = true; };

		sub.connect(fixture.baseUrl, "pw");
		sub.close();

		auto timer = setTimeout({ fixture.stop(); }, 50.msecs);
		scope (exit) if (timer.isWaiting()) timer.cancel();
		socketManager.loop();

		assert(serverHits == 0, "immediately closed SSE subscription must not reach server");
		assert(!anyCallback, "closed SSE subscription must not invoke callbacks");
	}

	// 1b. Close after connect()'s onNextTick has handed the request to ae (during TCP connect).
	{
		int serverHits;
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			++serverHits;
		});
		scope (exit) fixture.stop();

		auto sub = new OpencodeEventSubscription;
		bool anyCallback;
		sub.onConnected = (string) { anyCallback = true; };
		sub.onStartupError = (string) { anyCallback = true; };
		sub.onStreamError = (string) { anyCallback = true; };

		sub.connect(fixture.baseUrl, "pw");
		onNextTick(socketManager, { sub.close(); });

		auto timer = setTimeout({ fixture.stop(); }, 50.msecs);
		scope (exit) if (timer.isWaiting()) timer.cancel();
		socketManager.loop();

		assert(serverHits == 0, "SSE subscription closed during connect must not reach server");
		assert(!anyCallback, "SSE subscription closed during connect must not invoke callbacks");
	}

	// 2. Close after server receives request but holds headers -> client disconnects promptly.
	{
		bool serverSawDisconnect;
		OpencodeEventSubscription sub;
		HttpServerConnection heldConn;
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode SSE close while headers held", { fixture.stop(); });
		fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			heldConn = conn;
			conn.conn.handleReadData = (Data) {};
			conn.conn.handleDisconnect = (string, DisconnectType) {
				serverSawDisconnect = true;
				guard.cancel();
				fixture.stop();
			};
			sub.close();
		});
		scope (exit) fixture.stop();

		sub = new OpencodeEventSubscription;
		bool anyCallback;
		sub.onConnected = (string) { anyCallback = true; };
		sub.onStartupError = (string) { anyCallback = true; };
		sub.onStreamError = (string) { anyCallback = true; };

		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();

		assert(serverSawDisconnect, "closing SSE before headers must disconnect underlying client");
		assert(!anyCallback, "closing SSE before headers must not invoke callbacks");
	}
}

@("OpenCode server lease readiness failure is terminal across malformed->valid and malformed->exit")
unittest
{
	// 1. Malformed first line followed by a valid readiness line -> exactly one onReadyError, zero onReady.
	{
		auto lease = new OpencodeServerLease;
		auto guard = HangGuard("OpenCode lease malformed->valid", { lease.kill(); });
		int readyCount, errorCount, exitCount;
		lease.onReady = (string) { ++readyCount; };
		lease.onReadyError = (string) { ++errorCount; };
		lease.onExit = (int) { ++exitCount; guard.cancel(); };

		lease.start(["sh", "-c", `printf 'broken\n{"url":"http://127.0.0.1:41234"}\n'`], null, null);
		socketManager.loop();
		guard.assertNotFired();

		assert(errorCount == 1, format!"expected 1 onReadyError, got %d"(errorCount));
		assert(readyCount == 0, format!"expected 0 onReady, got %d"(readyCount));
		assert(exitCount == 1);
	}

	// 2. Malformed first line followed by exit -> exactly one onReadyError (not duplicated on exit).
	{
		auto lease = new OpencodeServerLease;
		auto guard = HangGuard("OpenCode lease malformed->exit", { lease.kill(); });
		int readyCount, errorCount, exitCount;
		lease.onReady = (string) { ++readyCount; };
		lease.onReadyError = (string) { ++errorCount; };
		lease.onExit = (int) { ++exitCount; guard.cancel(); };

		lease.start(["sh", "-c", `printf 'broken\n'`], null, null);
		socketManager.loop();
		guard.assertNotFired();

		assert(errorCount == 1, format!"expected 1 onReadyError, got %d"(errorCount));
		assert(readyCount == 0, format!"expected 0 onReady, got %d"(readyCount));
		assert(exitCount == 1);
	}

	// 3. Close while readiness is pending, even with a valid readiness line buffered in stdout.
	{
		auto lease = new OpencodeServerLease;
		auto guard = HangGuard("OpenCode lease close before readiness", { lease.kill(); });
		int readyCount, errorCount, exitCount;
		string lastErr;
		lease.onReady = (string) { ++readyCount; };
		lease.onReadyError = (string r) { ++errorCount; lastErr = r; };
		lease.onExit = (int) { ++exitCount; guard.cancel(); };

		lease.start(["sh", "-c", `printf '{"url":"http://127.0.0.1:41234"}\n'; cat >/dev/null`], null, null);
		lease.close();
		socketManager.loop();
		guard.assertNotFired();

		assert(errorCount == 1, format!"expected 1 onReadyError, got %d"(errorCount));
		assert(readyCount == 0, format!"expected 0 onReady, got %d"(readyCount));
		assert(exitCount == 1);
		assert(lastErr.indexOf("closed before readiness") >= 0, lastErr);
	}
}

@("OpenCode server lease is single-use, terminal on close, and suppresses post-close output")
unittest
{
	import std.exception : assertThrown;

	// 1. Close before start settles readiness once as cancelled, is idempotent, and forbids start().
	{
		auto lease = new OpencodeServerLease;
		int errorCount;
		lease.onReadyError = (string) { ++errorCount; };
		lease.close();
		lease.close(); // Idempotent no-op.
		assert(errorCount == 1);
		assertThrown!Exception(lease.start(["sh", "-c", "true"], null, null));
		assert(lease.process is null, "start() after close() must not launch a process");
	}

	// 2. Double start fails fast without replacing the first child process.
	{
		auto lease = new OpencodeServerLease;
		auto guard = HangGuard("OpenCode lease double start", { lease.kill(); });
		int exitCount;
		lease.onExit = (int) { ++exitCount; guard.cancel(); };

		lease.start(["sh", "-c", "cat >/dev/null"], null, null);
		auto firstProc = lease.process;
		assert(firstProc !is null);
		assertThrown!Exception(lease.start(["sh", "-c", "true"], null, null));
		assert(lease.process is firstProc, "second start() must not replace the process");

		lease.close();
		socketManager.loop();
		guard.assertNotFired();
		assert(exitCount == 1);
	}

	// 3. Output queued after readiness followed by close() does not reach stdout/stderr callbacks,
	//    while onExit still fires.
	{
		auto lease = new OpencodeServerLease;
		auto guard = HangGuard("OpenCode lease post-close output suppression", { lease.kill(); });
		int readyCount, unexpectedStdoutCount, stderrCount, exitCount;
		lease.onReady = (string) {
			++readyCount;
			lease.close();
		};
		lease.onUnexpectedStdout = (string) { ++unexpectedStdoutCount; };
		lease.onStderr = (string) { ++stderrCount; };
		lease.onExit = (int) { ++exitCount; guard.cancel(); };

		// Write readiness + extra stdout in one burst, wait for stdin EOF (triggered by lease.close()),
		// and only then write stderr so stderr suppression is deterministic regardless of dispatch timing.
		lease.start(["sh", "-c",
			`printf '{"url":"http://127.0.0.1:41234"}\nextra-stdout\n'; cat >/dev/null; printf 'extra-stderr\n' >&2`],
			null, null);
		socketManager.loop();
		guard.assertNotFired();

		assert(readyCount == 1);
		assert(unexpectedStdoutCount == 0,
			format!"expected 0 onUnexpectedStdout after close, got %d"(unexpectedStdoutCount));
		assert(stderrCount == 0,
			format!"expected 0 onStderr after close, got %d"(stderrCount));
		assert(exitCount == 1, "onExit must still fire after close");
	}
}

@("OpenCode SSE subscription fails on non-message SSE event type")
unittest
{
	auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
		auto sse = startSseResponse(conn);
		sse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-1"}}`);
		sse.sendEvent(`{"id":"evt_2","type":"session.created","data":{}}`, "custom-type");
	});
	scope (exit) fixture.stop();

	auto sub = new OpencodeEventSubscription;
	auto guard = HangGuard("OpenCode SSE custom type test", { sub.close(); fixture.stop(); });
	string streamErr;
	sub.onStreamError = (string r) {
		streamErr = r;
		guard.cancel();
		fixture.stop();
	};

	sub.connect(fixture.baseUrl, "pw");
	socketManager.loop();
	guard.assertNotFired();

	assert(streamErr.indexOf("custom-type") >= 0, streamErr);
}

@("OpenCode SSE graceful EOF or dropped connection while alive raises stream closed; after exit is normal")
unittest
{
	// 1. Graceful end of body while process is alive -> "OpenCode event stream closed"
	{
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			auto sse = startSseResponse(conn);
			sse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-1"}}`);
			sse.disconnect("end of body");
		});

		auto sub = new OpencodeEventSubscription;
		auto guard = HangGuard("OpenCode SSE graceful EOF test", { sub.close(); fixture.stop(); });
		string startupErr;
		string streamErr;
		sub.onStartupError = (string r) {
			startupErr = r;
			guard.cancel();
			fixture.stop();
		};
		sub.onStreamError = (string r) {
			streamErr = r;
			guard.cancel();
			fixture.stop();
		};
		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();
		assert(startupErr is null, startupErr);
		assert(streamErr.startsWith("OpenCode event stream closed"), streamErr);
	}

	// 2. Dropped connection while process is alive -> "OpenCode event stream closed"
	{
		import ae.net.asockets : IConnection;

		IConnection rawConn;
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			rawConn = conn.conn;
			auto sse = startSseResponse(conn);
			sse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-1"}}`);
		});

		auto sub = new OpencodeEventSubscription;
		auto guard = HangGuard("OpenCode SSE dropped conn test", { sub.close(); fixture.stop(); });
		string startupErr;
		string streamErr;
		sub.onConnected = (string) {
			// Close the raw TCP connection abruptly without sending chunked terminator.
			rawConn.disconnect("dropped", DisconnectType.error);
		};
		sub.onStartupError = (string r) {
			startupErr = r;
			guard.cancel();
			fixture.stop();
		};
		sub.onStreamError = (string r) {
			streamErr = r;
			guard.cancel();
			fixture.stop();
		};
		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();
		assert(startupErr is null, startupErr);
		assert(streamErr.startsWith("OpenCode event stream closed"), streamErr);
	}

	// 3. Disconnect after markProcessExited() -> normal close, no error
	{
		SseConnection activeSse;
		auto fixture = LoopbackFixture.start((HttpRequest req, HttpServerConnection conn) {
			activeSse = startSseResponse(conn);
			activeSse.sendEvent(`{"id":"evt_1","type":"server.connected","data":{"stream":"s-1"}}`);
		});

		auto sub = new OpencodeEventSubscription;
		auto guard = HangGuard("OpenCode SSE post-exit close test", { sub.close(); fixture.stop(); });
		bool closedNormally;
		string streamErr;
		sub.onConnected = (string) {
			sub.markProcessExited();
			activeSse.disconnect("process exited");
		};
		sub.onStreamError = (string r) { streamErr = r; guard.cancel(); fixture.stop(); };
		sub.onClosed = () { closedNormally = true; guard.cancel(); fixture.stop(); };

		sub.connect(fixture.baseUrl, "pw");
		socketManager.loop();
		guard.assertNotFired();
		assert(streamErr is null, streamErr);
		assert(closedNormally);
	}
}
