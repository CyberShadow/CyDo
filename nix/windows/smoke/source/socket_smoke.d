module socket_smoke;

import std.socket : AddressFamily, ProtocolType, Socket, SocketType;

void smokeSocket()
{
	// On Windows, Phobos initializes WinSock before creating the socket.
	auto socket = new Socket(AddressFamily.INET, SocketType.DGRAM, ProtocolType.UDP);
	socket.close();
}
