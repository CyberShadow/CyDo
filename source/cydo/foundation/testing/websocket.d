module cydo.foundation.testing.websocket;

version (unittest):

import core.time : MonoTime;
import cydo.foundation.client : Client;
import std.string : representation;

import ae.net.asockets : ConnectionState, DisconnectType, IConnection, onNextTick, socketManager;
import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import ae.sys.dataset : joinData;
import ae.utils.array : as;

final class TestWebSocket : WebSocketAdapter
{
	enum PongDelivery { responsive, silent }

	private static final class Peer : IConnection
	{
		private ConnectionState state_ = ConnectionState.connected;
		private void delegate(string, DisconnectType) disconnectHandler;
		private void delegate(Data) readHandler;
		private PongDelivery delivery;
		size_t pings, pongs;
		string disconnectReason;

		this(PongDelivery delivery)
		{
			this.delivery = delivery;
		}

		@property ConnectionState state() { return state_; }

		void send(scope Data[] data, int priority)
		{
			bool isPing;
			data[0].enter((scope ubyte[] frame) { isPing = frame[0] == 0x89; });
			if (!isPing)
				return;
			++pings;
			// Deliver the pong on the next tick, without re-entering ae's adapters.
			if (delivery == PongDelivery.responsive)
				onNextTick(socketManager, {
					if (state == ConnectionState.connected)
						pong();
				});
		}

		private void pong()
		{
			++pongs;
			readHandler(Data(cast(ubyte[])[0x8A, 0x00]));
		}

		void disconnect(string reason, DisconnectType type)
		{
			assert(state_ == ConnectionState.connected,
				"Attempted to disconnect an already disconnected fake socket");
			state_ = ConnectionState.disconnected;
			disconnectReason = reason;
			disconnectHandler(reason, type);
		}

		@property void handleConnect(void delegate() value) {}
		@property void handleReadData(void delegate(Data) value) { readHandler = value; }
		@property void handleDisconnect(void delegate(string, DisconnectType) value)
		{
			disconnectHandler = value;
		}
		@property void handleBufferFlushed(void delegate() value) {}
	}

	Client client;
	string[] sent;
	private void delegate(string) onSend_;
	private Peer peer;

	this(void delegate(string) onSend = null, PongDelivery delivery = PongDelivery.responsive)
	{
		onSend_ = onSend;
		peer = new Peer(delivery);
		super(peer);
		// ae only forwards raw reads to the adapters once reading is enabled.
		handleReadData = (Data) { assert(false, "Unexpected application data from fake peer"); };
	}

	@property size_t pings() { return peer.pings; }
	@property size_t pongs() { return peer.pongs; }
	@property string disconnectReason() { return peer.disconnectReason; }

	/// Close a peer the fixture still owns, including during unwinding.
	void disconnectIfConnected(string reason = IConnection.defaultDisconnectReason,
		DisconnectType type = DisconnectType.requested)
	{
		if (state == ConnectionState.connected)
			disconnect(reason, type);
	}

	alias send = WebSocketAdapter.send;

	override void send(scope Data[] data, int priority)
	{
		// Mirrors ae's own TcpConnection.send assert: a real disconnected
		// socket would abort the process here, so the fake must too, or a
		// caller that forgets to route through ClientHub's liveness check
		// would pass this test suite while still crashing in production.
		assert(state == ConnectionState.connected,
			"Attempted to send on a disconnected fake socket");
		auto payload = cast(string) data.joinData().toGC().as!string;
		sent ~= payload;
		if (onSend_)
			onSend_(payload);
	}
}

// Force the keepalive deadline through ae's private keepalive, timer and idleTask fields.
void expireWebSocketDeadline(TestWebSocket socket)
{
	auto keepalive = __traits(getMember, socket, "keepalive");
	auto timer = __traits(getMember, keepalive, "timer");
	__traits(getMember, timer, "idleTask").restart(MonoTime.currTime());
}

@("responsive test peers survive a keepalive probe and capture only application data")
unittest
{
	import core.time : minutes;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected();
	const previousNow = socketManager.now;
	scope (exit) socketManager.now = previousNow;
	socketManager.now = MonoTime.currTime() - 2.minutes;
	expireWebSocketDeadline(socket);
	drainNextTicksAndDueTimers();

	assert(socket.state == ConnectionState.connected);
	assert(socket.pings == 1 && socket.pongs == 1);
	assert(socket.sent.length == 0);
	socket.send(Data("application data".representation));
	assert(socket.sent == ["application data"]);
}
