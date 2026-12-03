/// Local launcher and credential control over a private Unix socket.
module cydo.web.control;

version (unittest) import core.time : Duration;
version (unittest) import cydo.foundation.testing : HangGuard, ScopedEnv, TestDir;

import cydo.runtime.launch.types : RuntimeDirBase;
import core.stdc.errno : ECONNREFUSED, ENOENT, errno;
import core.sys.posix.sys.stat : S_ISDIR, lstat, stat_t;
import core.sys.posix.unistd : getuid;
import core.time : seconds;
import std.conv : octal, to;
import std.exception : enforce, errnoEnforce;
import std.file : exists, remove;
import std.path : buildPath, dirName;
import std.socket : AddressFamily, AddressInfo, ProtocolType, Socket, SocketOSException, SocketType, UnixAddress;
import std.string : indexOf, toStringz;

version (unittest) import ae.net.asockets : DisconnectType;
import ae.net.asockets : IConnection, SocketConnection, disconnectable, socketManager;
import ae.net.http.client : Connector, HttpClient, UnixConnector;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServer, HttpServerConnection;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec, joinData;
import ae.utils.array : asBytes;
import ae.utils.json : jsonParse, toJson;

import cydo.auth.credential : loadCredential;
import cydo.runtime.launch.sandbox_materialization : makePrivateDirectory, runtimeDir;
import cydo.web.auth_http : AuthGate, sanitizeNext;

package(cydo):

string controlDirectory(RuntimeDirBase runtimeBase)
{
	return buildPath(runtimeDir(runtimeBase), "control");
}

string prepareControlDirectory(RuntimeDirBase runtimeBase)
{
	auto directory = controlDirectory(runtimeBase);
	checkDirectories(directory, true);
	return directory;
}

private bool checkDirectories(string directory, bool create)
{
	auto runtime = dirName(directory);
	stat_t metadata;
	errnoEnforce(lstat(runtime.toStringz, &metadata) == 0, "Cannot inspect " ~ runtime);
	enforce!ControlError(S_ISDIR(metadata.st_mode) && metadata.st_uid == getuid()
		&& !(metadata.st_mode & octal!22),
		"CyDo runtime directory must be owned by the current user and not writable by group or others: " ~ runtime);

	auto path = directory.toStringz;
	if (create)
		makePrivateDirectory(directory);
	if (lstat(path, &metadata) != 0)
	{
		errnoEnforce(!create && errno == ENOENT, "Cannot inspect " ~ directory);
		return false;
	}
	enforce!ControlError(S_ISDIR(metadata.st_mode) && metadata.st_uid == getuid()
		&& (metadata.st_mode & octal!7777) == octal!700,
		"CyDo control directory must be owned by the current user and have mode 0700: " ~ directory);
	return true;
}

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
private struct ErrorReply { string error; }

final class ControlServer
{
	private HttpServer server;
	private string socketPath;

	/// A null listen address describes a Unix-socket web listener.
	this(AuthGate auth, string listenAddress, ushort port, bool tls,
		string directory)
	{
		checkDirectories(directory, true);
		socketPath = buildPath(directory, "control.sock");
		if (exists(socketPath))
			remove(socketPath);

		auto base = listenAddress is null ? null : linkBase(listenAddress, port, tls);
		server = new HttpServer;
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			auto response = new HttpResponseEx;
			response.headers["Cache-Control"] = "no-store";
			switch (request.method ~ " " ~ request.resource)
			{
				case "POST /control/login-link":
					if (base is null)
					{
						response.setStatus(HttpStatusCode.Conflict);
						response.serveJson(ErrorReply(unixSocketError));
						break;
					}
					string next;
					try
						next = sanitizeNext(bodyText(request).jsonParse!LoginLinkRequest.next);
					catch (Exception)
					{
						response.setStatus(HttpStatusCode.BadRequest);
						response.serveJson(ErrorReply("Invalid login link request."));
						break;
					}
					response.serveJson(LoginLinkReply(base ~ (auth.enabled
						? "/auth/link?token=" ~ auth.issueLink(next) : next)));
					break;
				case "POST /control/reload-credentials":
					try
						response.serveJson(ReloadReply(auth.enabled,
							auth.enabled && auth.setCredential(loadCredential())));
					catch (Exception e)
					{
						response.setStatus(HttpStatusCode.InternalServerError);
						response.serveJson(ErrorReply(e.msg));
					}
					break;
				default:
					response.setStatus(HttpStatusCode.NotFound);
					response.serveJson(ErrorReply("Unknown control endpoint."));
					break;
			}
			conn.sendResponse(response);
		};
		server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType) 0,
			new UnixAddress(socketPath), socketPath)]);
	}

	void close()
	{
		import std.array : array;

		server.close();
		foreach (c; server.connections.iterator.array)
			if (c.conn.state.disconnectable)
				c.conn.disconnect("shutting down");
		remove(socketPath);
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

final class ControlError : Exception
{
	this(string message, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line);
	}
}

private final class ControlConnection : SocketConnection
{
	this(Socket socket)
	{
		super(socket);
	}
}

private final class ConnectedControlSocket : Connector
{
	private ControlConnection connection;

	this(Socket socket)
	{
		connection = new ControlConnection(socket);
	}

	override IConnection getConnection() { return connection; }
	override void connect(string host, ushort port) { assert(false); }
}

/// Return null only when there is no listener.
private HttpResponse postControl(string socketPath, HttpRequest request)
{
	if (!checkDirectories(dirName(socketPath), false))
		return null;

	auto socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	socket.blocking = false;
	try
		socket.connect(new UnixAddress(socketPath));
	catch (SocketOSException e)
	{
		socket.close();
		if (e.errorCode == ENOENT || e.errorCode == ECONNREFUSED)
			return null;
		throw new ControlError("Could not connect to the CyDo control socket at " ~ socketPath ~ ": " ~ e.msg);
	}

	HttpResponse result;
	string reason;
	auto client = new HttpClient(5.seconds, new ConnectedControlSocket(socket));
	// The client sends immediately on an already connected socket in keep-alive mode.
	client.keepAlive = true;
	request.headers["Connection"] = "close";
	client.handleResponse = (HttpResponse response, string disconnectReason) {
		result = response;
		reason = disconnectReason;
	};
	client.request(request);
	socketManager.loop();
	if (result is null)
		throw new ControlError("Could not contact the CyDo control socket at " ~ socketPath ~ ": " ~ reason);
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
		auto server = new ControlServer(gate, scenario[0], 3940, scenario[1], directory);
		auto response = requestDuringControlTest(server, path,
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
	string path, HttpRequest request)
{
	HttpResponse result;
	string reason;
	auto connector = new UnixConnector(path);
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

unittest // Both peers reject unsafe directories.
{
	import core.sys.posix.sys.stat : chmod, umask;
	import std.exception : assertThrown;
	import std.file : rmdirRecurse, tempDir;
	import std.uuid : randomUUID;

	auto scratch = TestDir("w");
	auto root = scratch.path;
	auto directory = buildPath(root, "control");

	foreach (mode; [octal!720, octal!702])
	{
		assert(chmod(root.toStringz, mode) == 0);
		assertThrown(checkDirectories(directory, true));
		assertThrown(checkDirectories(directory, false));
	}
	assert(chmod(root.toStringz, octal!700) == 0);
	{
		auto previousUmask = umask(octal!777);
		scope (exit) umask(previousUmask);
		assert(checkDirectories(directory, true));
	}
	assert(checkDirectories(directory, false));
	assert(chmod(directory.toStringz, octal!750) == 0);
	assertThrown(checkDirectories(directory, true));
	assertThrown(checkDirectories(directory, false));
}

unittest // Reload works through a Unix web listener, and revokes sessions only on an epoch change.
{
	import std.file : rmdirRecurse, tempDir;
	import std.process : environment;
	import std.typecons : Nullable;
	import std.uuid : randomUUID;

	import cydo.auth.credential : PasswordCredential, hashPassword, saveCredential;
	import cydo.auth.sessions : AuthMethod, SessionStore;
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
		auto server = new ControlServer(gate, null, 0, false, directory);
		auto result = requestDuringControlTest(server, buildPath(directory, "control.sock"),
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
