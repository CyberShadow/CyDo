module cydo.ipc_smoke;

import ae.net.asockets : disconnectable, LineBufferedAdapter, WindowsPipeConnection, WindowsProcessExitWaiter, socketManager;
import ae.net.http.client : Connector, HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServer, HttpServerConnection;
import ae.sys.data : Data;
import ae.sys.dataset : joinData;
import ae.utils.array : asBytes;
import core.thread : Thread;
import core.time : seconds;
import cydo.foundation.json : jsonParse, toJson;
import cydo.foundation.platform.local_endpoint : connectLocalEndpoint, listenLocalEndpoint,
	localEndpointConnector, LocalConnectStatus, resolveLocalEndpoint;
import cydo.foundation.platform.signals : ShutdownController;
import cydo.foundation.platform.windows_fs : hasPrivateSecurity, makePrivateDirectory, replacePrivateFileAtomically;
import cydo.foundation.process : prepareWindowsProcessStdio, ProcessSpec, ProcessStream, spawnWindowsProcess;
import cydo.mcp.server : BackendToolCall, runMcpServer;
import cydo.runtime.launch.control_directory : checkDirectories, ControlError, controlDirectory;
import cydo.runtime.launch.types : RuntimeDirBase;
import cydo.web.control : ControlServer, requestShutdown;
import std.exception : assertThrown;
import std.file : exists, getcwd, thisExePath;
import std.path : absolutePath, buildPath;
import std.stdio : stderr, writeln;
import std.string : chomp;

private string bodyText(T)(T message)
{
	return cast(string) message.data[].joinData().toGC();
}

private void controlDirectoryAcl(bool expectPrivate)
{
	auto runtime = absolutePath("directory-runtime");
	auto directory = buildPath(runtime, "control");
	if (expectPrivate)
	{
		makePrivateDirectory(runtime);
		assert(checkDirectories(directory, true), "Could not create the private control directory");
		assert(checkDirectories(directory, false), "The private control directory was rejected");
	}
	else
		assertThrown!ControlError(checkDirectories(directory, false));
}

private void pipeHttp()
{
	auto directory = absolutePath("http-runtime");
	makePrivateDirectory(directory);
	auto endpoint = listenLocalEndpoint(directory, "http.sock", acceptor => new HttpServer(acceptor));
	auto address = resolveLocalEndpoint(buildPath(directory, "http.sock"));
	assert(address !is null && address == endpoint.address, "The rendezvous must publish the listening pipe address");

	endpoint.server.handleRequest = (HttpRequest request, HttpServerConnection connection) {
		assert(request.method == "GET" && request.resource == "/probe");
		auto pipe = cast(WindowsPipeConnection) connection.transport;
		assert(pipe !is null && hasPrivateSecurity(pipe.handle(), address, false),
			"The server pipe must have a current-user-only DACL");
		connection.sendResponse((new HttpResponseEx).serveData("pipe response"));
	};

	auto result = connectLocalEndpoint(address);
	assert(result.status == LocalConnectStatus.connected, result.error);
	size_t received;
	void request(Connector connector, bool connected)
	{
		auto client = new HttpClient(5.seconds, connector);
		client.keepAlive = connected;
		auto request = new HttpRequest;
		request.method = "GET";
		request.resource = "/probe";
		request.headers["Host"] = "localhost";
		client.handleResponse = (HttpResponse response, string reason) {
			assert(response !is null, reason);
			assert(response.status == HttpStatusCode.OK && bodyText(response) == "pipe response");
			if (++received == 2)
				endpoint.close();
		};
		client.request(request);
	}

	request(result.connector, true);
	// The first client owns the only instance and the server loop has yet to
	// dispatch its accept. The second client uses the same connector as MCP.
	auto busy = connectLocalEndpoint(address);
	assert(busy.status == LocalConnectStatus.busy, "The occupied instance must report busy at the deadline");
	request(localEndpointConnector(address), false);
	socketManager.loop();
	assert(received == 2, "Both HTTP requests must survive the listener rearm window");
}

private void mcpBridge()
{
	import ae.utils.jsonrpc : JsonRpcResponse;

	auto directory = absolutePath("mcp-runtime");
	makePrivateDirectory(directory);
	auto endpoint = listenLocalEndpoint(directory, "mcp.sock", acceptor => new HttpServer(acceptor));

	enum first = `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Ask","arguments":{"question":"held call"},"_meta":{"callId":"held"}}}`;
	enum cancel = `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}`;
	enum second = `{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"Ask","arguments":{"question":"pipe probe"},"_meta":{"callId":"probe-call"}}}`;
	enum result = `{"content":[{"type":"text","text":"reply from the pipe"}]}`;
	struct Arguments { string question; }

	auto spec = ProcessSpec([thisExePath(), "mcp-child"], ["CYDO_SOCKET": endpoint.address, "CYDO_TID": "17"]);
	spec.stdin = ProcessStream.pipe;
	spec.stdout = ProcessStream.pipe;
	auto io = prepareWindowsProcessStdio(spec);
	scope (exit) io.close();
	auto input = new WindowsPipeConnection(io.takeParent(0));
	auto output = new LineBufferedAdapter(new WindowsPipeConnection(io.takeParent(1)), "\n");
	string[] replies;
	size_t forwarded;
	HttpServerConnection held;
	endpoint.server.handleRequest = (HttpRequest req, HttpServerConnection connection) {
		assert(req.method == "POST" && req.resource == "/mcp/call");
		auto call = bodyText(req).jsonParse!BackendToolCall;
		assert(call.tid == "17" && call.tool == "Ask");
		++forwarded;
		if (call.item_id == "held")
		{
			assert(forwarded == 1 && call.args.toJson().jsonParse!Arguments.question == "held call");
			held = connection;
			input.send(Data((cancel ~ "\n" ~ second ~ "\n").asBytes));
			return;
		}
		assert(forwarded == 2 && call.item_id == "probe-call");
		assert(call.args.toJson().jsonParse!Arguments.question == "pipe probe");
		connection.sendResponse((new HttpResponseEx).serveData(result));
	};

	output.handleReadData = (Data data) {
		import ae.sys.timing : setInterval, TimerTask;
		import core.time : msecs;

		replies ~= (cast(string) data.toGC()).chomp;
		assert(replies.length == 1 && replies[0].jsonParse!JsonRpcResponse.id.toJson() == "8",
			"Only the later request may reply");
		TimerTask closed;
		closed = setInterval({
			if (!held.connected)
			{
				closed.cancel();
				input.disconnect();
			}
		}, 5.msecs);
	};
	auto child = spawnWindowsProcess(spec, io);
	scope (exit) child.close();
	int[] exits;
	auto waiter = new WindowsProcessExitWaiter;
	waiter.start(child.process, (int status) {
		exits ~= status;
		if (input.state.disconnectable)
			input.disconnect();
		endpoint.close();
	});
	input.send(Data((first ~ "\n").asBytes));
	socketManager.loop();

	assert(exits == [0], "The MCP child did not exit successfully after stdin EOF");
	assert(forwarded == 2, "The MCP bridge did not forward both HTTP requests");
	assert(!held.connected, "Cancellation did not close the first backend connection");
	assert(replies.length == 1, "The MCP bridge did not return exactly one NDJSON reply");
	auto response = replies[0].jsonParse!JsonRpcResponse;
	assert(!response.isError && response.id.toJson() == "8" && response.result.toJson() == result, replies[0]);
}

private void shutdown()
{
	auto runtime = RuntimeDirBase(getcwd(), "shutdown-runtime");
	makePrivateDirectory(buildPath(runtime.parent, runtime.name));
	auto directory = controlDirectory(runtime);
	auto rendezvous = buildPath(directory, "control.sock");
	assert(checkDirectories(directory, true));
	assert(resolveLocalEndpoint(rendezvous) is null, "An open of a missing rendezvous must report absence");
	assert(!requestShutdown(runtime, false, { assert(false); }));

	ControlServer server;
	size_t shutdowns, acknowledgments;
	auto controller = new ShutdownController({
		++shutdowns;
		server.close();
	}, { assert(false, "Graceful shutdown unexpectedly forced termination"); });
	server = new ControlServer(null, null, 0, false, directory, controller);
	auto address = resolveLocalEndpoint(rendezvous);
	assert(address !is null, "Control server did not publish its listening pipe");
	auto onAccepted = { ++acknowledgments; };
	assert(requestShutdown(runtime, false, onAccepted), "The shutdown client did not find the listener");
	assert(acknowledgments == 1 && shutdowns == 1, "Expected one HTTP 202 and one shutdown callback");

	assert(!exists(rendezvous), "Shutdown left the rendezvous file behind");
	assert(!requestShutdown(runtime, false, onAccepted), "The client did not report absent after close");

	replacePrivateFileAtomically(rendezvous, address, "stale control rendezvous");
	assert(resolveLocalEndpoint(rendezvous) == address, "The stale rendezvous must still resolve to the original address");
	assert(!requestShutdown(runtime, false, onAccepted), "The client did not report absent for a stale pipe");
	assert(acknowledgments == 1 && shutdowns == 1, "An absent listener must not acknowledge or dispatch shutdown");
}

void main(string[] args)
{
	import core.sys.windows.windows : ExitProcess;

	assert(args.length == 2);
	auto testCase = args[1];
	auto watchdog = new Thread({
		Thread.sleep(20.seconds);
		stderr.writeln("Windows IPC smoke timed out in ", testCase);
		stderr.flush();
		ExitProcess(1);
	});
	watchdog.isDaemon = true;
	watchdog.start();

	switch (testCase)
	{
		case "private-directory": controlDirectoryAcl(true); break;
		case "unsafe-directory": controlDirectoryAcl(false); break;
		case "pipe-http": pipeHttp(); break;
		case "mcp-bridge": mcpBridge(); break;
		case "shutdown": shutdown(); break;
		case "mcp-child": runMcpServer(); return;
		default: assert(false, "Unknown smoke case: " ~ testCase);
	}
	writeln("Passed Windows IPC case ", testCase);
}
