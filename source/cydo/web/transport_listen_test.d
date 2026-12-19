module cydo.web.transport_listen_test;

version (unittest):

import core.exception : AssertError;
import core.time : Duration;
import std.exception : assertThrown;
import std.file : write;
import std.path : buildPath;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType, disconnectable, socketManager;
import ae.net.http.client : HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;

import cydo.auth.credential : PasswordCredential;
import cydo.foundation.platform.local_endpoint : localEndpointConnector;
import cydo.foundation.testing : HangGuard, TestDir;
import cydo.web.auth_http : AuthGate;
import cydo.web.transport : McpCallbacks, TransportAdapter, WebSocketCallbacks;

private TransportAdapter makeAdapter(string webDistDir = "")
{
	return new TransportAdapter(webDistDir, WebSocketCallbacks.init, null, null,
		McpCallbacks.init, new AuthGate(false, null, Nullable!PasswordCredential.init));
}

unittest // Unix listening replaces a regular file and serves HTTP at that path.
{
	auto scratch = TestDir("http");
	auto socketPath = buildPath(scratch.path, "http.sock");
	write(socketPath, "stale file");
	write(buildPath(scratch.path, "manifest.json"), `{"name":"CyDo"}`);

	auto adapter = makeAdapter(scratch.path ~ "/");
	adapter.startHttpServer(null, null);
	auto server = adapter.server;
	scope (failure) server.close();
	assert(adapter.listen(socketPath, null, 0) == 0);

	auto request = new HttpRequest();
	request.method = "GET";
	request.resource = "/manifest.json";
	request.headers["Host"] = "localhost";

	auto connector = localEndpointConnector(socketPath);
	auto connection = connector.getConnection();
	auto client = new HttpClient(Duration.zero, connector);
	auto guard = HangGuard("Unix listener HTTP response", {
		if (connection.state.disconnectable)
			connection.disconnect("test checkpoint timed out", DisconnectType.error);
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
		server.close();
	};
	client.request(request);
	socketManager.loop();
	guard.assertNotFired();

	assert(observed !is null, disconnectReason);
	assert(observed.status == HttpStatusCode.OK);
}

unittest // TCP listening returns the port assigned by the kernel.
{
	auto adapter = makeAdapter();
	adapter.startHttpServer(null, null);
	scope (exit) adapter.server.close();

	assert(adapter.listen(null, "127.0.0.1", 0) != 0);
}

unittest // Listening requires a started HTTP server.
{
	auto adapter = makeAdapter();
	assertThrown!AssertError(adapter.listen(null, "127.0.0.1", 0));
}
