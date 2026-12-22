/// Local launcher and credential control over a private local endpoint.
module cydo.web.control;

version (unittest) import cydo.foundation.testing : HangGuard, ScopedEnv, TestDir;

import cydo.runtime.launch.types : RuntimeDirBase;
import core.time : Duration, msecs, seconds;
import std.conv : to;
version (unittest) import std.file : exists;
import std.path : buildPath, dirName;
import std.string : indexOf;

version (unittest) import ae.net.asockets : disconnectable, DisconnectType;
import ae.net.asockets : onNextTick, socketManager;
import ae.net.http.client : Connector, HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : Acceptor, HttpServer, HttpServerConnection;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec, joinData;
import ae.utils.array : asBytes;
import cydo.foundation.json : jsonParse, toJson;
import cydo.foundation.platform.local_endpoint : connectLocalEndpoint, listenLocalEndpoint,
	LocalConnectResult, LocalConnectStatus, LocalEndpoint, resolveLocalEndpoint;
version (unittest) import cydo.foundation.platform.local_endpoint : localEndpointConnector;

public import cydo.foundation.platform.signals : ShutdownController; // ControlServer constructor parameter

import cydo.auth.credential : loadCredential;
import cydo.protocol : serverPathPrefix;
import cydo.runtime.launch.control_directory : ControlError, checkDirectories, controlDirectory;
import cydo.web.auth_http : AuthGate, sanitizeNext;

package(cydo):

private string linkBase(string listenAddress, ushort port, bool tls)
{
	if (listenAddress == "*")
		listenAddress = "localhost";
	if (listenAddress.indexOf(':') >= 0)
		listenAddress = "[" ~ listenAddress ~ "]";
	return (tls ? "https://" : "http://") ~ listenAddress ~ ":" ~ port.to!string;
}

private enum unixSocketError = "CyDo is listening on a unix socket (CYDO_LISTEN_SOCKET), so "
	~ "`cydo open` cannot know its address. Open CyDo through your reverse proxy and log in "
	~ "with the password set by `cydo passwd`.";

private struct LoginLinkRequest { string next; }
private struct LoginLinkReply { string url; }
private struct ReloadReply { bool auth_enabled; bool epoch_changed; }
private struct ShutdownRequest { bool force; }
private struct ShutdownReply { bool already_in_progress; }
private struct ErrorReply { string error; }

final class ControlServer
{
	private LocalEndpoint endpoint;
	version (unittest) private string address() { return endpoint.address; }
	version (unittest) package(cydo) HttpServer server() { return endpoint.server; }

	/// A null listen address describes a Unix-socket web listener.
	this(AuthGate auth, string listenAddress, ushort port, bool tls,
		string directory, ShutdownController shutdown)
	{
		checkDirectories(directory, true);
		auto base = listenAddress is null ? null : linkBase(listenAddress, port, tls);
		auto handleRequest = (HttpRequest request, HttpServerConnection conn) {
			auto response = new HttpResponseEx;
			response.headers["Cache-Control"] = "no-store";
			switch (request.method ~ " " ~ request.resource)
			{
				case "POST /control/login-link":
					if (base is null)
					{
						response.setStatus(HttpStatusCode.Conflict);
						response.serveData(toJson(ErrorReply(unixSocketError)), "application/json");
						break;
					}
					string next;
					try
						next = sanitizeNext(bodyText(request).jsonParse!LoginLinkRequest.next);
					catch (Exception)
					{
						response.setStatus(HttpStatusCode.BadRequest);
						response.serveData(toJson(ErrorReply("Invalid login link request.")), "application/json");
						break;
					}
					response.serveData(toJson(LoginLinkReply(base ~ (auth.enabled
						? serverPathPrefix ~ "/auth/link?token=" ~ auth.issueLink(next) : next))), "application/json");
					break;
				case "POST /control/reload-credentials":
					try
						response.serveData(toJson(ReloadReply(auth.enabled,
							auth.enabled && auth.setCredential(loadCredential()))), "application/json");
					catch (Exception e)
					{
						response.setStatus(HttpStatusCode.InternalServerError);
						response.serveData(toJson(ErrorReply(e.msg)), "application/json");
					}
					break;
				case "POST /control/shutdown":
					auto body = bodyText(request);
					ShutdownRequest shutdownRequest;
					try
					{
						if (body.length)
							shutdownRequest = body.jsonParse!ShutdownRequest;
					}
					catch (Exception)
					{
						response.setStatus(HttpStatusCode.BadRequest);
						response.serveData(toJson(ErrorReply("Invalid shutdown request.")), "application/json");
						break;
					}
					response.setStatus(HttpStatusCode.Accepted);
					response.serveData(toJson(ShutdownReply(shutdown.inProgress)), "application/json");
					conn.sendResponse(response);
					onNextTick(socketManager, shutdownRequest.force ? &shutdown.requestForce : &shutdown.requestGraceful);
					return;
				default:
					response.setStatus(HttpStatusCode.NotFound);
					response.serveData(toJson(ErrorReply("Unknown control endpoint.")), "application/json");
					break;
			}
			conn.sendResponse(response);
		};
		endpoint = listenLocalEndpoint(directory, "control.sock", (Acceptor acceptor) {
			auto listener = new HttpServer(acceptor);
			listener.handleRequest = handleRequest;
			return listener;
		});
	}

	void close()
	{
		endpoint.close();
	}
}

private string bodyText(T)(T message)
{
	return cast(string) message.data[].joinData().toGC();
}

private HttpRequest controlRequest(string endpoint, string body)
{
	auto request = new HttpRequest;
	request.resource = "/control/" ~ endpoint;
	request.method = "POST";
	request.headers["Host"] = "localhost";
	request.headers["Accept-Encoding"] = "identity";
	request.headers["Content-Type"] = "application/json";
	request.data = DataVec(Data(body.asBytes));
	return request;
}

private LocalConnectResult connectControl(string socketPath, bool waitingForExit = false)
{
	if (!checkDirectories(dirName(socketPath), false))
		return LocalConnectResult(LocalConnectStatus.absent);

	auto address = resolveLocalEndpoint(socketPath);
	if (address is null)
		return LocalConnectResult(LocalConnectStatus.absent);

	auto connection = connectLocalEndpoint(address);
	if (connection.status == LocalConnectStatus.failed ||
		(connection.status == LocalConnectStatus.busy && !waitingForExit))
		throw new ControlError("Could not connect to the CyDo control socket at " ~ socketPath ~ ": " ~ connection.error);
	return connection;
}

private HttpResponse postControl(string socketPath, HttpRequest request, void delegate() onShutdownAccepted = null)
{
	auto connection = connectControl(socketPath);
	if (connection.status == LocalConnectStatus.absent)
		return null;

	HttpResponse result;
	string reason;
	auto client = new HttpClient(onShutdownAccepted is null ? 5.seconds : Duration.zero, connection.connector);
	// The client sends immediately on an already connected socket in keep-alive mode.
	client.keepAlive = true;
	if (onShutdownAccepted is null)
		request.headers["Connection"] = "close";
	client.handleResponse = (HttpResponse response, string disconnectReason) {
		result = response;
		reason = disconnectReason;
		if (onShutdownAccepted !is null && response !is null)
		{
			if (response.status == HttpStatusCode.Accepted)
				onShutdownAccepted();
			else if (client.connected())
				client.disconnect();
		}
	};
	client.request(request);
	socketManager.loop();
	if (result is null)
		throw new ControlError("Could not contact the CyDo control socket at " ~ socketPath ~ ": " ~ reason);
	if (onShutdownAccepted !is null && result.status != HttpStatusCode.Accepted)
		throw new ControlError("CyDo shutdown request returned HTTP " ~ result.status.to!ushort.to!string
			~ " " ~ result.statusMessage);
	if (result.status / 100 != 2)
		throw new ControlError(bodyText(result).jsonParse!ErrorReply.error);
	return result;
}

string requestLoginLink(string next, RuntimeDirBase runtimeBase)
{
	auto path = buildPath(controlDirectory(runtimeBase), "control.sock");
	auto result = postControl(path, controlRequest("login-link", LoginLinkRequest(next).toJson()));
	if (result is null)
		throw new ControlError("CyDo server is not running (no control socket at " ~ path ~ ")");
	return bodyText(result).jsonParse!LoginLinkReply.url;
}

enum CredentialReload { serverStopped, applied, authDisabled, unchanged }

CredentialReload requestCredentialReload(RuntimeDirBase runtimeBase)
{
	auto path = buildPath(controlDirectory(runtimeBase), "control.sock");
	auto result = postControl(path, controlRequest("reload-credentials", "{}"));
	if (result is null)
		return CredentialReload.serverStopped;
	auto reply = bodyText(result).jsonParse!ReloadReply;
	if (!reply.auth_enabled)
		return CredentialReload.authDisabled;
	return reply.epoch_changed ? CredentialReload.applied : CredentialReload.unchanged;
}

bool requestShutdown(RuntimeDirBase runtimeBase, bool force, void delegate() onAccepted)
{
	import core.thread : Thread;

	auto path = buildPath(controlDirectory(runtimeBase), "control.sock");
	if (postControl(path, controlRequest("shutdown", ShutdownRequest(force).toJson()), onAccepted) is null)
		return false;

	// An idle connection can close while agents are still draining.
	while (true)
	{
		auto connection = connectControl(path, true);
		if (connection.status == LocalConnectStatus.absent)
			break;
		if (connection.status == LocalConnectStatus.connected)
			connection.connector.getConnection().disconnect();
		Thread.sleep(100.msecs);
	}
	return true;
}

unittest // Control requests use the bound address and the web listener's TLS state.
{
	import std.algorithm : canFind;
	import std.file : rmdirRecurse, tempDir;
	import std.uuid : randomUUID;

	auto scratch = TestDir("w");
	auto root = scratch.path;
	auto directory = buildPath(root, "control");
	auto path = buildPath(directory, "control.sock");
	auto gate = new AuthGate(false, null, typeof(loadCredential()).init);

	import std.typecons : tuple;

	foreach (scenario; [
		tuple("*", false, "http://localhost:3940"),
		tuple("::1", false, "http://[::1]:3940"),
		tuple("localhost", true, "https://localhost:3940"),
		tuple(cast(string) null, false, cast(string) null),
	])
	{
		auto server = new ControlServer(gate, scenario[0], 3940, scenario[1], directory, new ShutdownController({}, {}));
		assert(server.address == path);
		auto response = requestDuringControlTest(server,
			controlRequest("login-link", LoginLinkRequest("/local/project").toJson()));
		assert(!exists(path));
		if (scenario[2] is null)
		{
			assert(response.status == HttpStatusCode.Conflict);
			assert(bodyText(response).jsonParse!ErrorReply.error.canFind("CYDO_LISTEN_SOCKET"));
		}
		else
		{
			assert(response.status == HttpStatusCode.OK);
			assert(bodyText(response).jsonParse!LoginLinkReply.url == scenario[2] ~ "/local/project");
		}
	}
}

version (unittest) private HttpResponse requestDuringControlTest(ControlServer server,
	HttpRequest request)
{
	HttpResponse result;
	string reason;
	auto connector = localEndpointConnector(server.address);
	auto client = new HttpClient(Duration.zero, connector);
	auto guard = HangGuard("control HTTP response", {
		auto connection = connector.getConnection();
		if (connection.state.disconnectable)
			connection.disconnect("control HTTP response timed out", DisconnectType.error);
		server.close();
	});
	scope (exit) guard.cancel();
	client.handleResponse = (HttpResponse response, string disconnectReason) {
		if (guard.fired)
			return;
		result = response;
		reason = disconnectReason;
		guard.cancel();
		server.close();
	};
	client.request(request);
	socketManager.loop();
	guard.assertNotFired();
	assert(result !is null, reason);
	return result;
}

@("Control shutdown acknowledges before EOF even when the callback closes the server")
unittest
{
	auto scratch = TestDir("w");
	auto directory = buildPath(scratch.path, "control");
	auto gate = new AuthGate(false, null, typeof(loadCredential()).init);

	foreach (body; ["", "{}", `{"force":true}`])
	{
		ControlServer server;
		bool handled;
		bool expectsForce = body == `{"force":true}`;
		string[] events;
		auto shutdown = new ShutdownController({
			events ~= "graceful";
			if (!expectsForce)
			{
				assert(handled);
				server.close();
			}
		}, {
			assert(handled);
			events ~= "force";
			server.close();
		});
		if (expectsForce)
			shutdown.requestGraceful();

		server = new ControlServer(gate, null, 0, false, directory, shutdown);
		auto handleRequest = server.server.handleRequest;
		server.server.handleRequest = (HttpRequest request, HttpServerConnection connection) {
			handleRequest(request, connection);
			handled = true;
		};

		auto connector = localEndpointConnector(server.address);
		auto client = new HttpClient(Duration.zero, connector);
		client.keepAlive = true;
		bool acknowledged, disconnected;
		auto guard = HangGuard("control shutdown", {
			if (client.connected())
				client.disconnect();
			if (exists(server.address))
				server.close();
		});
		scope (exit) guard.cancel();
		client.handleResponse = (HttpResponse response, string reason) {
			assert(response !is null, reason);
			assert(response.status == HttpStatusCode.Accepted);
			assert(bodyText(response).jsonParse!ShutdownReply.already_in_progress == expectsForce);
			acknowledged = true;
		};
		client.handleDisconnect = (string, DisconnectType) {
			assert(acknowledged && !exists(server.address));
			disconnected = true;
			guard.cancel();
		};
		client.request(controlRequest("shutdown", body));
		socketManager.loop();
		guard.assertNotFired();
		assert(disconnected);
		assert(events == (expectsForce ? ["graceful", "force"] : ["graceful"]));
	}
}

@("Control shutdown rejects invalid JSON and force values")
unittest
{
	auto scratch = TestDir("w");
	auto directory = buildPath(scratch.path, "control");
	auto gate = new AuthGate(false, null, typeof(loadCredential()).init);
	auto shutdown = new ShutdownController({ assert(0); }, { assert(0); });

	foreach (body; ["{", `{"force":"true"}`])
	{
		auto server = new ControlServer(gate, null, 0, false, directory, shutdown);
		auto response = requestDuringControlTest(server, controlRequest("shutdown", body));
		assert(response.status == HttpStatusCode.BadRequest);
		assert(bodyText(response).jsonParse!ErrorReply.error == "Invalid shutdown request.");
		assert(!shutdown.inProgress);
	}
}

unittest // Reload works through a Unix web listener, and revokes sessions only on an epoch change.
{
	import std.file : rmdirRecurse, tempDir;
	import std.process : environment;
	import std.typecons : Nullable;
	import std.uuid : randomUUID;

	import cydo.auth.credential : PasswordCredential, hashPassword, saveCredential;
	import cydo.auth.sessions : SessionStore;
import cydo.protocol : AuthMethod;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import std.datetime : Clock;

	auto scratch = TestDir("w");
	auto root = scratch.path;
	auto env = ScopedEnv(["XDG_DATA_HOME": root]);

	auto persistence = Persistence(":memory:", Durability.fast);
	auto gate = new AuthGate(true, &persistence, Nullable!PasswordCredential.init);
	auto sessions = SessionStore(&persistence, () => Clock.currTime());
	auto lockedSession = sessions.create(AuthMethod.login_link, "");

	bool reload()
	{
		auto directory = buildPath(root, "control");
		auto server = new ControlServer(gate, null, 0, false, directory, new ShutdownController({}, {}));
		assert(server.address == buildPath(directory, "control.sock"));
		auto result = requestDuringControlTest(server,
			controlRequest("reload-credentials", "{}"));
		assert(result.status == HttpStatusCode.OK, bodyText(result));
		return bodyText(result).jsonParse!ReloadReply.epoch_changed;
	}

	assert(!reload());
	assert(!sessions.validate(lockedSession, "").isNull);
	auto saved = hashPassword("launcher test");
	saveCredential(saved);
	assert(reload());
	assert(sessions.validate(lockedSession, "").isNull);
	auto current = sessions.create(AuthMethod.password, saved.epoch);
	assert(!reload());
	assert(!sessions.validate(current, saved.epoch).isNull);
}
