module cydo.web.client_hub;

version (unittest) import cydo.foundation.testing.websocket : TestWebSocket;
version (unittest) import ae.net.asockets : DisconnectType;

import std.algorithm : canFind;
import std.string : representation;
import std.typecons : Nullable;

import cydo.foundation.client : Client;
version (unittest) import cydo.foundation.client : TestClient;
import ae.net.asockets : ConnectionState, DisconnectType, disconnectable;
import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.tasks.model : HistoryReplayDelivery;
import cydo.protocol : HistoryOperations, HistoryOperationsMessage, TaskReloadMessage, TaskReloadReason, TaskWriteResultMessage, TitleUpdateMessage, WsMessage;

class ClientHub
{
	private WebSocketAdapter[Client] sockets;
	void delegate() beforeSend;
	version (unittest) void delegate() beforeFakeSend;

	this(void delegate() beforeSend = null)
	{
		this.beforeSend = beforeSend;
	}

	Client register(WebSocketAdapter ws)
	{
		auto client = new Client;
		sockets[client] = ws;
		return client;
	}

	void unregister(Client client)
	{
		sockets.remove(client);
	}

	bool isConnected(Client client)
	{
		version (unittest)
			if (auto fake = cast(TestClient) client)
				return fake.state == ConnectionState.connected;
		return client in sockets && sockets[client].state == ConnectionState.connected;
	}

	void disconnect(Client client, string reason)
	{
		version (unittest)
			if (auto fake = cast(TestClient) client)
			{
				if (fake.state.disconnectable)
					fake.disconnect(reason);
				return;
			}
		if (auto socket = client in sockets)
			if ((*socket).state.disconnectable)
				(*socket).disconnect(reason);
	}

	private void emit(Client client, Data payload)
	{
		version (unittest)
			if (auto fake = cast(TestClient) client)
			{
				if (beforeFakeSend) beforeFakeSend();
				fake.sendForTest(payload);
				return;
			}
		auto socket = client in sockets;
		assert(socket !is null, "WebSocket send requires a registered client");
		(*socket).send(payload);
	}

	/// Synchronous reply while the client is registered. Use sendTo after an await.
	void reply(Client client, Data payload)
	{
		if (beforeSend) beforeSend();
		emit(client, payload);
	}

	void finishTaskWrite(Client ws, WsMessage json, string error = null,
		string errorField = null, string notice = null, bool asynchronous = false)
	{
		if (json.correlation_id.length)
		{
			auto payload = Data(toJson(TaskWriteResultMessage(
				"task_write_result", json.tid, json.correlation_id, error, errorField, notice)).representation);
			if (asynchronous)
				sendTo(ws, payload);
			else
				reply(ws, payload);
		}
	}

	void sendAttentionTo(Client client, Data payload)
	{
		if (beforeSend) beforeSend();
		emit(client, payload);
	}

	private Client[] clients;
	private Client[] attentionClients;
	/// Each subscription records the last history operations sent to that client.
	/// INVARIANT: task history is authoritative; live delivery is only an
	/// optimization for clients that have caught up. History requests for a task
	/// are served in arrival order. Each replay enqueues through task_history_end
	/// before marking the client subscribed. Later live sends enqueue behind that replay on the same socket,
	/// so clients process the task_history_end boundary before later live
	/// events regardless of link or browser speed. A subscribed client may
	/// request a new bundle at any time, and each bundle replaces its task
	/// state. A task_reload ends live delivery. A replay of the current lineage
	/// still admits submissions until the socket requests replacement history.
	private struct Subscription
	{
		Nullable!HistoryOperations operations;
		Nullable!HistoryReplayDelivery delivery;
		ulong generation;
		bool active;
	}
	private Subscription[int][Client] clientSubscriptions;
	void delegate(int tid) onSubscriptionsEnded;
	void delegate(int tid) onSubscriptionStarted;

	void add(Client ws)
	{
		clients ~= ws;
	}

	void remove(Client ws)
	{
		import std.algorithm : countUntil;

		auto index = clients.countUntil!(c => c is ws);
		if (index >= 0)
			clients = clients.length > 1
				? clients[0 .. cast(size_t) index] ~ clients[cast(size_t) index + 1 .. $]
				: null;
		if (auto subs = ws in clientSubscriptions)
			foreach (tid, ref entry; *subs)
				deactivate(tid, entry);
		clientSubscriptions.remove(ws);
	}

	void addAttention(Client ws)
	{
		attentionClients ~= ws;
	}

	void removeAttention(Client ws)
	{
		import std.algorithm : countUntil;

		auto index = attentionClients.countUntil!(c => c is ws);
		if (index >= 0)
			attentionClients = attentionClients.length > 1
				? attentionClients[0 .. cast(size_t) index] ~ attentionClients[cast(size_t) index + 1 .. $]
				: null;
	}

	void sendAttention(Data payload)
	{
		if (beforeSend) beforeSend();
		publishAttention(payload);
	}

	package void publishAttention(Data payload)
	{
		foreach (ws; attentionClients)
			emit(ws, payload);
	}

	Client[] snapshotConnections()
	{
		return clients ~ attentionClients;
	}

	void disconnectAll()
	{
		foreach (ws; snapshotConnections())
		{
			if (ws is null)
				continue;
			remove(ws);
			disconnect(ws, "shutting down");
		}
	}

	void subscribe(Client ws, int tid,
		Nullable!HistoryOperations operations, ulong generation)
	{
		auto entry = &clientSubscriptions.require(ws).require(tid);
		entry.operations = operations;
		entry.generation = generation;
		const starting = !entry.active;
		entry.active = true;
		if (starting && onSubscriptionStarted !is null)
			onSubscriptionStarted(tid);
	}

	void recordHistoryDelivery(Client ws, int tid, HistoryReplayDelivery delivery)
	{
		auto entry = &clientSubscriptions.require(ws).require(tid);
		entry.delivery = Nullable!HistoryReplayDelivery(delivery);
	}

	Nullable!HistoryReplayDelivery lastHistoryDelivery(Client ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				return entry.delivery;
		return Nullable!HistoryReplayDelivery.init;
	}

	bool isSubscribed(Client ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				return entry.active;
		return false;
	}

	Client[] subscribers(int tid)
	{
		Client[] result;
		foreach (ws; clients)
			if (isSubscribed(ws, tid))
				result ~= ws;
		return result;
	}

	void sendHistoryOperations(int tid, HistoryOperations operations, bool undoHistoryAppended = false)
	{
		if (beforeSend) beforeSend();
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
					emit(ws, payload);
				}
	}

	void broadcastTaskReload(int tid, TaskReloadReason reason, string undoAnchor,
		scope Client[] awaitingReply)
	{
		if (beforeSend) beforeSend();
		broadcastFrame(toJson(TaskReloadMessage("task_reload", tid, reason, undoAnchor)), awaitingReply);
	}

	void reloadResourceSubscriber(Client ws, int tid)
	{
		if (beforeSend) beforeSend();
		unsubscribe(ws, tid);
		sendConnected(ws, Data(toJson(TaskReloadMessage("task_reload", tid,
			TaskReloadReason.history_lineage)).representation));
	}

	void unsubscribeAll(int tid)
	{
		foreach (ref subs; clientSubscriptions)
			if (auto entry = tid in subs)
				deactivate(tid, *entry);
	}

	void unsubscribe(Client ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				deactivate(tid, *entry);
	}

	void forgetTask(int tid)
	{
		unsubscribeAll(tid);
		foreach (ref subs; clientSubscriptions)
			subs.remove(tid);
	}

	private void deactivate(int tid, ref Subscription entry)
	{
		if (!entry.active)
			return;
		entry.active = false;
		if (onSubscriptionsEnded !is null && !hasSubscribers(tid))
			onSubscriptionsEnded(tid);
	}

	void broadcastTitleUpdate(int tid, string title)
	{
		broadcast(toJson(TitleUpdateMessage("title_update", tid, title)));
	}

	void sendToSubscribed(int tid, Data payload)
	{
		sendToSubscribed(tid, payload, Nullable!ulong.init);
	}

	void sendToSubscribed(int tid, Data payload, Nullable!ulong generation,
		scope void delegate() onEnqueued = null)
	{
		if (beforeSend) beforeSend();
		foreach (ws; clients)
			if (auto subs = ws in clientSubscriptions)
				if (auto entry = tid in *subs)
					if (entry.active)
					{
						if (!generation.isNull)
							assert(entry.generation == generation.get, "History subscription generation mismatch");
						emit(ws, payload);
						if (onEnqueued !is null)
						{
							onEnqueued();
							onEnqueued = null;
						}
					}
	}

	void sendToSubscribedExcept(int tid, Client excludedWs, Data payload)
	{
		if (beforeSend) beforeSend();
		foreach (ws; clients)
			if (ws !is excludedWs)
				if (auto subs = ws in clientSubscriptions)
					if (auto entry = tid in *subs)
						if (entry.active) emit(ws, payload);
	}

	void sendToSubscribedExcept(int tid, Data payload, scope Client[] excluded, ulong generation,
		scope void delegate() onEnqueued = null)
	{
		if (beforeSend) beforeSend();
		import std.algorithm : canFind;

		foreach (ws; clients)
			if (!excluded.canFind(ws) && emitSequencedToSubscriber(ws, tid, payload, generation))
				if (onEnqueued !is null)
				{
					onEnqueued();
					onEnqueued = null;
				}
	}

	bool sendSequencedToSubscriber(Client ws, int tid, Data payload, ulong generation)
	{
		if (beforeSend) beforeSend();
		return emitSequencedToSubscriber(ws, tid, payload, generation);
	}

	private bool emitSequencedToSubscriber(Client ws, int tid, Data payload, ulong generation)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				if (entry.active)
				{
					assert(entry.generation == generation, "History subscription generation mismatch");
					emit(ws, payload);
					return true;
				}
		return false;
	}

	/// Send to one specific client, if it is still connected.
	/// Membership in `clients` is the liveness signal: `remove()` prunes on
	/// disconnect, so a socket absent here has gone away and must not be
	/// sent to. Callers that hold a `ws` across an async continuation use
	/// this instead of `ws.send` directly.
	void sendTo(Client ws, Data payload)
	{
		if (beforeSend) beforeSend();
		sendConnected(ws, payload);
	}

	private void sendConnected(Client ws, Data payload)
	{
		foreach (client; clients)
			if (client is ws)
			{
				emit(client, payload);
				return;
			}
	}

	void broadcastExcept(Client excludedWs, Data payload)
	{
		if (beforeSend) beforeSend();
		foreach (ws; clients)
			if (ws !is excludedWs)
				emit(ws, payload);
	}

	void broadcast(string payload)
	{
		if (beforeSend) beforeSend();
		broadcastFrame(payload, null);
	}

	void broadcast(string payload, scope Client[] excluded)
	{
		if (beforeSend) beforeSend();
		broadcastFrame(payload, excluded);
	}

	private void broadcastFrame(string payload, scope Client[] excluded)
	{
		auto data = Data(payload.representation);
		foreach (ws; clients)
			if (!excluded.canFind(ws))
				emit(ws, data);
	}

	package void publishCatalog(string payload)
	{
		broadcastFrame(payload, null);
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

version (unittest) package(cydo) void addTestClient(ClientHub hub, TestWebSocket ws)
{
	ws.client = hub.register(ws);
	ws.handleDisconnect = (reason, type) {
		hub.remove(ws.client);
		hub.unregister(ws.client);
	};
	hub.add(ws.client);
}

unittest
{
	auto excluded = new TestClient;
	auto included = new TestClient;
	auto unsubscribed = new TestClient;
	auto attention = new TestClient;
	Client token = included;
	static assert(!__traits(compiles, token.send(Data.init)));

	int barriers;
	auto hub = new ClientHub({ ++barriers; });
	hub.add(excluded);
	hub.add(included);
	hub.add(unsubscribed);
	hub.addAttention(attention);
	hub.subscribe(excluded, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(included, 7, Nullable!HistoryOperations.init, 1);
	auto payload = Data("payload".representation);

	int expected;
	hub.beforeFakeSend = { assert(barriers == expected); };
	void check(scope void delegate() send, size_t excludedCount, size_t includedCount,
		size_t unsubscribedCount, size_t attentionCount)
	{
		auto counts()
		{
			return [excluded.sent.length, included.sent.length,
				unsubscribed.sent.length, attention.sent.length];
		}

		auto before = counts();
		++expected;
		send();
		assert(barriers == expected);
		auto after = counts();
		assert(after == [before[0] + excludedCount, before[1] + includedCount,
			before[2] + unsubscribedCount, before[3] + attentionCount]);
	}

	check({ hub.broadcastExcept(excluded, payload); }, 0, 1, 1, 0);
	check({ hub.broadcast("payload"); }, 1, 1, 1, 0);
	check({ hub.sendTo(included, payload); }, 0, 1, 0, 0);
	check({ hub.reply(included, payload); }, 0, 1, 0, 0);
	check({ hub.sendToSubscribed(7, payload); }, 1, 1, 0, 0);
	check({ hub.sendToSubscribedExcept(7, excluded, payload); }, 0, 1, 0, 0);
	check({ hub.sendToSubscribedExcept(7, payload, [cast(Client) excluded], 1); }, 0, 1, 0, 0);
	check({ hub.sendAttention(payload); }, 0, 0, 0, 1);
	check({ hub.sendAttentionTo(attention, payload); }, 0, 0, 0, 1);
	check({ hub.sendHistoryOperations(7, HistoryOperations.init); }, 1, 1, 0, 0);
	check({ hub.finishTaskWrite(included, WsMessage(correlation_id: "nonce")); }, 0, 1, 0, 0);
	check({ hub.finishTaskWrite(included, WsMessage(correlation_id: "nonce"), asynchronous: true); }, 0, 1, 0, 0);
	check({ hub.broadcast("payload", [cast(Client) excluded]); }, 0, 1, 1, 0);
	check({ hub.broadcastTaskReload(7, TaskReloadReason.history_lineage, null, [cast(Client) excluded]); }, 0, 1, 1, 0);
	check({ hub.sendToSubscribed(7, payload, Nullable!ulong(1)); }, 1, 1, 0, 0);
	check({ assert(hub.sendSequencedToSubscriber(included, 7, payload, 1)); }, 0, 1, 0, 0);
	check({ hub.reloadResourceSubscriber(included, 7); }, 0, 1, 0, 0);
	assert(!hub.isSubscribed(included, 7));
}

@("Removing sockets reports only the last active subscription for each task")
unittest
{
	import std.algorithm : sort;

	auto hub = new ClientHub;
	auto first = new TestClient;
	auto last = new TestClient;
	scope (exit) first.disconnect("test complete", DisconnectType.requested);
	scope (exit) last.disconnect("test complete", DisconnectType.requested);
	int[] ended;
	hub.onSubscriptionsEnded = (int tid) { ended ~= tid; };
	hub.add(first);
	hub.add(last);
	hub.subscribe(first, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(last, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(last, 8, Nullable!HistoryOperations.init, 1);

	hub.remove(first);
	assert(ended.length == 0);
	hub.remove(last);
	ended.sort();
	assert(ended == [7, 8]);
}

@("Unsubscribing all reports one transition per active subscription cycle")
unittest
{
	auto hub = new ClientHub;
	auto first = new TestClient;
	auto last = new TestClient;
	scope (exit) first.disconnect("test complete", DisconnectType.requested);
	scope (exit) last.disconnect("test complete", DisconnectType.requested);
	int[] ended;
	hub.onSubscriptionsEnded = (int tid) { ended ~= tid; };
	hub.add(first);
	hub.add(last);
	hub.subscribe(first, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(last, 7, Nullable!HistoryOperations.init, 1);

	hub.unsubscribeAll(7);
	assert(ended == [7]);
	hub.unsubscribeAll(7);
	assert(ended == [7]);

	hub.subscribe(last, 7, Nullable!HistoryOperations.init, 1);
	hub.remove(last);
	assert(ended == [7, 7]);
}

@("Forgetting a task reports the end of its active subscriptions once")
unittest
{
	auto hub = new ClientHub;
	auto first = new TestClient;
	auto last = new TestClient;
	scope (exit) first.disconnect("test complete", DisconnectType.requested);
	scope (exit) last.disconnect("test complete", DisconnectType.requested);
	int[] ended;
	hub.onSubscriptionsEnded = (int tid) { ended ~= tid; };
	hub.add(first);
	hub.add(last);
	hub.subscribe(first, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(last, 7, Nullable!HistoryOperations.init, 1);

	hub.forgetTask(7);
	assert(ended == [7]);
	hub.forgetTask(7);
	assert(ended == [7]);
}

@("Disconnecting the first client during broadcast still delivers once to the survivor")
unittest
{
	auto hub = new ClientHub;
	TestWebSocket first;
	first = new TestWebSocket((string) {
		first.disconnect("broken pipe", DisconnectType.error);
	});
	auto survivor = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	scope (exit) survivor.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, first);
	addTestClient(hub, survivor);
	auto before = hub.clients;

	hub.broadcast(`{"type":"ping"}`);
	assert(survivor.sent == [`{"type":"ping"}`]);
	assert(hub.snapshotConnections() == [survivor.client]);
	assert(hub.clients.ptr !is before.ptr);
}
