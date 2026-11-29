module cydo.web.client_hub;

import std.algorithm : remove;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import ae.utils.json : toJson;

import cydo.domain.tasks.model : HistoryOperationsMessage, HistoryReplayDelivery;
import cydo.domain.tasks.history_operations : HistoryOperations;

class ClientHub
{
	private WebSocketAdapter[] clients;
	/// Each subscription records the last history operations sent to that client.
	/// INVARIANT: task history is authoritative; live delivery is only an
	/// optimization for clients that have caught up. History requests for a task
	/// are served in arrival order. Each replay enqueues through task_history_end
	/// before marking the client subscribed. Later live sends enqueue behind that replay on the same socket,
	/// so clients process the task_history_end boundary before later live
	/// events regardless of link or browser speed. A subscribed client may
	/// request a new bundle at any time, and each bundle replaces its task
	/// state. Every task_reload is a hard history-lineage boundary: clients are
	/// unsubscribed and must re-subscribe via request_history.
	private struct Subscription
	{
		Nullable!HistoryOperations operations;
		Nullable!HistoryReplayDelivery delivery;
		bool active;
	}
	private Subscription[int][WebSocketAdapter] clientSubscriptions;

	void add(WebSocketAdapter ws)
	{
		clients ~= ws;
	}

	void remove(WebSocketAdapter ws)
	{
		clients = clients.remove!(c => c is ws);
		clientSubscriptions.remove(ws);
	}

	WebSocketAdapter[] snapshotClients()
	{
		return clients.dup;
	}

	void subscribe(WebSocketAdapter ws, int tid,
		Nullable!HistoryOperations operations = Nullable!HistoryOperations.init)
	{
		auto entry = &clientSubscriptions.require(ws).require(tid);
		entry.operations = operations;
		entry.active = true;
	}

	void recordHistoryDelivery(WebSocketAdapter ws, int tid, ulong generation, size_t length)
	{
		clientSubscriptions.require(ws).require(tid).delivery =
			Nullable!HistoryReplayDelivery(HistoryReplayDelivery(generation, length));
	}

	Nullable!HistoryReplayDelivery lastHistoryDelivery(WebSocketAdapter ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				return entry.delivery;
		return Nullable!HistoryReplayDelivery.init;
	}

	bool isSubscribed(WebSocketAdapter ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				return entry.active;
		return false;
	}

	WebSocketAdapter[] subscribers(int tid)
	{
		WebSocketAdapter[] result;
		foreach (ws; clients)
			if (isSubscribed(ws, tid))
				result ~= ws;
		return result;
	}

	void sendHistoryOperations(int tid, HistoryOperations operations, bool undoHistoryAppended = false)
	{
		Data payload;
		foreach (ws; clients)
			if (auto subs = ws in clientSubscriptions)
				if (auto entry = tid in *subs)
				{
					if (!entry.active || (!undoHistoryAppended && !entry.operations.isNull
						&& entry.operations.get == operations))
						continue;
					if (payload.length == 0)
						payload = Data(toJson(HistoryOperationsMessage(
							"history_operations", tid, operations, undoHistoryAppended)).representation);
					entry.operations = operations;
					ws.send(payload);
				}
	}

	void unsubscribeAll(int tid)
	{
		foreach (ref subs; clientSubscriptions)
			if (auto entry = tid in subs)
				entry.active = false;
	}

	void forgetTask(int tid)
	{
		foreach (ref subs; clientSubscriptions)
			subs.remove(tid);
	}

	void sendToSubscribed(int tid, Data payload)
	{
		foreach (ws; clients)
			if (auto subs = ws in clientSubscriptions)
				if (auto entry = tid in *subs)
					if (entry.active) ws.send(payload);
	}

	void sendToSubscribedExcept(int tid, WebSocketAdapter excludedWs, Data payload)
	{
		foreach (ws; clients)
			if (ws !is excludedWs)
				if (auto subs = ws in clientSubscriptions)
					if (auto entry = tid in *subs)
						if (entry.active) ws.send(payload);
	}

	void sendToSubscribedExcept(int tid, Data payload, scope WebSocketAdapter[] excluded)
	{
		import std.algorithm : canFind;

		foreach (ws; clients)
			if (!excluded.canFind(ws) && isSubscribed(ws, tid))
				ws.send(payload);
	}

	/// Send to one specific client, if it is still connected.
	/// Membership in `clients` is the liveness signal: `remove()` prunes on
	/// disconnect, so a socket absent here has gone away and must not be
	/// sent to. Callers that hold a `ws` across an async continuation use
	/// this instead of `ws.send` directly.
	void sendTo(WebSocketAdapter ws, Data payload)
	{
		foreach (client; clients)
			if (client is ws)
			{
				client.send(payload);
				return;
			}
	}

	void broadcastExcept(WebSocketAdapter excludedWs, Data payload)
	{
		foreach (ws; clients)
			if (ws !is excludedWs)
				ws.send(payload);
	}

	void broadcast(string payload)
	{
		auto data = Data(payload.representation);
		foreach (ws; clients)
			ws.send(data);
	}

	bool hasSubscribers(int tid)
	{
		foreach (ws; clients)
			if (auto subs = ws in clientSubscriptions)
				if (auto entry = tid in *subs)
					if (entry.active) return true;
		return false;
	}
}

unittest
{
	import ae.net.asockets : ConnectionState, DisconnectType, IConnection;
	import ae.sys.dataset : joinData;
	import ae.utils.array : as;

	alias ConnectHandler = void delegate();
	alias ReadDataHandler = void delegate(Data);
	alias DisconnectHandler = void delegate(string, DisconnectType);
	alias BufferFlushedHandler = void delegate();

	class StubWebSocketAdapter : WebSocketAdapter
	{
		string[] sent;

		this()
		{
			super(new class IConnection
			{
				ConnectionState state_ = ConnectionState.connected;
				DisconnectHandler disconnectHandler;

				@property ConnectionState state() { return state_; }
				void send(scope Data[] data, int priority) {}
				void disconnect(string reason, DisconnectType type)
				{
					state_ = ConnectionState.disconnected;
					disconnectHandler(reason, type);
				}
				@property void handleConnect(ConnectHandler value) {}
				@property void handleReadData(ReadDataHandler value) {}
				@property void handleDisconnect(DisconnectHandler value) { disconnectHandler = value; }
				@property void handleBufferFlushed(BufferFlushedHandler value) {}
			});
		}

		override void send(scope Data[] data, int priority)
		{
			sent ~= cast(string) data.joinData().toGC().as!string;
		}
	}

	auto hub = new ClientHub();
	auto excluded = new StubWebSocketAdapter();
	auto included = new StubWebSocketAdapter();
	auto unsubscribed = new StubWebSocketAdapter();
	scope(exit)
	{
		excluded.disconnect("test complete", DisconnectType.requested);
		included.disconnect("test complete", DisconnectType.requested);
		unsubscribed.disconnect("test complete", DisconnectType.requested);
	}
	hub.add(excluded);
	hub.add(included);
	hub.add(unsubscribed);
	hub.subscribe(excluded, 7);
	hub.subscribe(included, 7);

	hub.broadcastExcept(excluded, Data("payload".representation));

	assert(excluded.sent.length == 0);
	assert(included.sent.length == 1);
	assert(included.sent[0] == "payload");
	assert(unsubscribed.sent.length == 1);
	assert(unsubscribed.sent[0] == "payload");
}
