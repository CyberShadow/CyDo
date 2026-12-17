module cydo.foundation.client;

/// Identity of an accepted WebSocket connection. The transport lives in ClientHub.
class Client {}

version (unittest) class TestClient : Client
{
	import ae.net.asockets : ConnectionState, DisconnectType;
	import ae.sys.data : Data;
	import ae.utils.array : as;

	ConnectionState state = ConnectionState.connected;
	void delegate(string reason, DisconnectType type) handleDisconnect;
	string[] sent;

	void disconnect(string reason = "Requested", DisconnectType type = DisconnectType.requested)
	{
		state = ConnectionState.disconnected;
		if (handleDisconnect)
			handleDisconnect(reason, type);
	}

	void sendForTest(Data data)
	{
		assert(state == ConnectionState.connected,
			"Attempted to send on a disconnected fake socket");
		sent ~= cast(string) data.toGC().as!string;
	}
}
