module cydo.foundation.platform.local_endpoint;

import ae.net.http.client : Connector;
import ae.net.http.server : Acceptor, HttpServer;

struct LocalEndpoint
{
	HttpServer server;
	string address;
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

	void removeLocalEndpoint(string address)
	{
		remove(address);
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
	LocalEndpoint listenLocalEndpoint(string directory, string name, LocalServerFactory makeServer);
	void removeLocalEndpoint(string address);
	Connector localEndpointConnector(string address);
	LocalConnectResult connectLocalEndpoint(string address);
}
