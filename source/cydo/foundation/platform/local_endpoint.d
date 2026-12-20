module cydo.foundation.platform.local_endpoint;

import ae.net.asockets : disconnectable;
import ae.net.http.client : Connector;
import ae.net.http.server : Acceptor, HttpServer;

struct LocalEndpoint
{
	HttpServer server;
	string address;

	void close()
	{
		import std.array : array;

		server.close();
		foreach (c; server.connections.iterator.array)
			if (c.conn.state.disconnectable)
				c.conn.disconnect("shutting down");
		version (Posix)
			remove(address);
	}
}

enum LocalConnectStatus { connected, absent, failed, busy }

struct LocalConnectResult
{
	LocalConnectStatus status;
	Connector connector;
	string error;
}

alias LocalServerFactory = HttpServer delegate(Acceptor);

version (Posix)
{
	import ae.net.asockets : IConnection, SocketConnection;
	import ae.net.http.client : UnixConnector;
	import ae.net.http.server : TcpAcceptor;
	import core.stdc.errno : ECONNREFUSED, ENOENT;
	import std.file : exists, remove;
	import std.path : buildPath;
	import std.socket : AddressFamily, AddressInfo, ProtocolType, Socket, SocketOSException,
		SocketType, UnixAddress;

	LocalEndpoint listenLocalEndpoint(string directory, string name, LocalServerFactory makeServer)
	{
		auto address = buildPath(directory, name);
		if (exists(address))
			remove(address);

		auto acceptor = new TcpAcceptor;
		auto server = makeServer(acceptor);
		server.listen([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType) 0,
			new UnixAddress(address), address)]);
		return LocalEndpoint(server, address);
	}

	string resolveLocalEndpoint(string path)
	{
		return path;
	}

	unittest
	{
		auto path = buildPath("/runtime/control", "control.sock");
		assert(resolveLocalEndpoint(path) == path);
	}

	Connector localEndpointConnector(string address)
	{
		return new UnixConnector(address);
	}

	private final class LocalSocketConnection : SocketConnection
	{
		this(Socket socket)
		{
			super(socket);
		}
	}

	private final class ConnectedLocalSocket : Connector
	{
		private LocalSocketConnection connection;

		this(Socket socket)
		{
			connection = new LocalSocketConnection(socket);
		}

		override IConnection getConnection() { return connection; }
		override void connect(string host, ushort port) { assert(false); }
	}

	LocalConnectResult connectLocalEndpoint(string address)
	{
		auto socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
		socket.blocking = false;
		try
			socket.connect(new UnixAddress(address));
		catch (SocketOSException e)
		{
			socket.close();
			if (e.errorCode == ENOENT || e.errorCode == ECONNREFUSED)
				return LocalConnectResult(LocalConnectStatus.absent);
			return LocalConnectResult(LocalConnectStatus.failed, null, e.msg);
		}
		return LocalConnectResult(LocalConnectStatus.connected, new ConnectedLocalSocket(socket));
	}
}
else version (Windows)
{

	import ae.net.asockets : ConnectionAdapter, ConnectionState, DisconnectType, IConnection, onNextTick,
		socketManager, WindowsPipeConnection;
	import ae.sys.timing : setTimeout, TimerTask;
	import core.time : MonoTime, msecs, seconds;
	import ae.net.http.server : NamedPipeAcceptor;
	import core.sys.windows.windows;
	import cydo.foundation.platform.windows_fs : PrivateSecurity, readEndpointRendezvous, replacePrivateFileAtomically;
	import std.file : FileException, remove;
	import std.path : buildPath;
	import std.utf : toUTF16z;

	pragma (lib, "bcrypt.lib");
	private extern (Windows) int BCryptGenRandom(void*, ubyte*, ULONG, ULONG);

	private enum pipePrefix = `\\.\pipe\cydo-`;
	private enum nonceLength = 16;

	private final class PrivatePipeAcceptor : NamedPipeAcceptor
	{
		private PrivateSecurity security;
		private string rendezvous;

		this(string address, string path)
		{
			security.initialize(false);
			super(address, &security.attributes);
			rendezvous = path;
		}

		override void close()
		{
			super.close();
			remove(rendezvous);
		}
	}

	LocalEndpoint listenLocalEndpoint(string directory, string name, LocalServerFactory makeServer)
	{
		import std.digest : LetterCase, toHexString;
		import std.exception : enforce;

		enum useSystemPreferredRng = 2;
		ubyte[nonceLength] random;
		enforce(BCryptGenRandom(null, random.ptr, random.length, useSystemPreferredRng) == 0,
			"Could not generate private pipe name");
		auto address = pipePrefix ~ toHexString!(LetterCase.lower)(random).idup ~ "-" ~ name;
		auto path = buildPath(directory, name);
		auto acceptor = new PrivatePipeAcceptor(address, path);
		auto listener = makeServer(acceptor);
		// The random per-listen name makes pre-creation squatting infeasible.
		acceptor.listen();
		scope (failure) acceptor.server.close();
		replacePrivateFileAtomically(path, address, "local endpoint address");
		return LocalEndpoint(listener, address);
	}

	string resolveLocalEndpoint(string path)
	{
		import std.algorithm : all, endsWith, startsWith;
		import std.exception : enforce;
		import std.path : baseName;

		string address;
		if (!readEndpointRendezvous(path, address, error => new Exception("Cannot read " ~ path ~ ": " ~ error)))
			return null;
		auto suffix = "-" ~ baseName(path);
		enforce(address.length == pipePrefix.length + nonceLength * 2 + suffix.length
			&& address.startsWith(pipePrefix) && address.endsWith(suffix)
			&& address[pipePrefix.length .. pipePrefix.length + nonceLength * 2]
				.all!(c => c >= '0' && c <= '9' || c >= 'a' && c <= 'f'),
			"Invalid local endpoint address in " ~ path);
		return address;
	}

	private enum pipeConnectTimeout = 1.seconds;

	private HANDLE openLocalPipe(const(wchar)* address)
	{
		return CreateFileW(address, GENERIC_READ | GENERIC_WRITE, 0, null,
			OPEN_EXISTING, FILE_FLAG_OVERLAPPED, null);
	}

	Connector localEndpointConnector(string address)
	{
		return new LocalPipeConnector(address);
	}

	private final class LocalPipeConnector : Connector
	{
		private PendingLocalPipe connection;

		this(string address) { connection = new PendingLocalPipe(address); }

		override IConnection getConnection() { return connection; }
		override void connect(string host, ushort port) { connection.connect(); }
	}

	// An HTTP client may dial from the same loop that has to rearm the listener.
	private final class PendingLocalPipe : ConnectionAdapter
	{
		private string address;
		private TimerTask retry;

		this(string address)
		{
			super(new WindowsPipeConnection);
			this.address = address;
		}

		override @property ConnectionState state()
		{
			return retry ? ConnectionState.connecting : next.state;
		}

		void connect()
		{
			assert(state == ConnectionState.disconnected);
			attempt(MonoTime.currTime + pipeConnectTimeout);
		}

		private void attempt(MonoTime deadline)
		{
			retry = null;
			auto handle = openLocalPipe(address.toUTF16z);
			if (handle == INVALID_HANDLE_VALUE)
			{
				auto error = GetLastError();
				auto remaining = deadline - MonoTime.currTime;
				if (error == ERROR_PIPE_BUSY && remaining > 0.msecs)
				{
					import std.algorithm : min;

					retry = setTimeout(&attempt, min(10.msecs, remaining), deadline);
				}
				else
				{
					retry = setTimeout({
						retry = null;
						onDisconnect((new FileException(address, error)).msg, DisconnectType.error);
					}, 0.msecs);
				}
				return;
			}

			auto pipe = new WindowsPipeConnection(handle);
			next = pipe;
			pipe.handleDisconnect = &onDisconnect;
			pipe.handleBufferFlushed = &onBufferFlushed;
			pipe.handleReadData = readDataHandler ? &onReadData : null;
			onNextTick(socketManager, {
				if (next is pipe && pipe.state == ConnectionState.connected)
					onConnect();
			});
		}

		override void disconnect(string reason, DisconnectType type)
		{
			if (retry)
			{
				retry.cancel();
				retry = null;
				onDisconnect(reason, type);
			}
			else
				super.disconnect(reason, type);
		}
	}

	private final class ConnectedLocalPipe : Connector
	{
		private WindowsPipeConnection connection;

		this(HANDLE handle) { connection = new WindowsPipeConnection(handle); }

		override IConnection getConnection() { return connection; }
		override void connect(string host, ushort port) { assert(false); }
	}

	LocalConnectResult connectLocalEndpoint(string address)
	{
		auto nativeAddress = address.toUTF16z;
		auto deadline = MonoTime.currTime + pipeConnectTimeout;
		DWORD error;
		while (true)
		{
			auto handle = openLocalPipe(nativeAddress);
			if (handle != INVALID_HANDLE_VALUE)
				return LocalConnectResult(LocalConnectStatus.connected, new ConnectedLocalPipe(handle));

			error = GetLastError();
			auto remaining = deadline - MonoTime.currTime;
			if (error != ERROR_PIPE_BUSY || remaining <= 0.msecs)
				break;
			// Synchronous control clients run this outside the socket loop.
			if (!WaitNamedPipeW(nativeAddress, cast(DWORD) remaining.total!"msecs" + 1))
			{
				auto waitError = GetLastError();
				if (waitError != ERROR_SEM_TIMEOUT)
					error = waitError;
				break;
			}
		}

		if (error == ERROR_FILE_NOT_FOUND)
			return LocalConnectResult(LocalConnectStatus.absent);
		auto status = error == ERROR_PIPE_BUSY ? LocalConnectStatus.busy : LocalConnectStatus.failed;
		return LocalConnectResult(status, null, (new FileException(address, error)).msg);
	}
}
