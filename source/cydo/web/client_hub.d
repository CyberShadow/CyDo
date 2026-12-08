module cydo.web.client_hub;

version (unittest) import cydo.foundation.testing.websocket : TestWebSocket;
version (unittest) import ae.net.asockets : DisconnectType;

import std.algorithm : canFind;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.tasks.model : HistoryReplayDelivery;
import cydo.protocol : HistoryOperations, HistoryOperationsMessage, TaskReloadMessage, TaskReloadReason;

class ClientHub
{
	private WebSocketAdapter[] clients;
	private WebSocketAdapter[] attentionClients;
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
		bool requestedSinceDelivery;
	}
	private Subscription[int][WebSocketAdapter] clientSubscriptions;
	void delegate(int tid) onSubscriptionsEnded;
	void delegate(int tid) onSubscriptionStarted;

	void add(WebSocketAdapter ws)
	{
		clients ~= ws;
	}

	void remove(WebSocketAdapter ws)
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

	void addAttention(WebSocketAdapter ws)
	{
		attentionClients ~= ws;
	}

	void removeAttention(WebSocketAdapter ws)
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
		foreach (ws; attentionClients)
			ws.send(payload);
	}

	WebSocketAdapter[] snapshotConnections()
	{
		return clients ~ attentionClients;
	}

	void disconnectAll()
	{
		import ae.net.asockets : disconnectable;
		foreach (ws; snapshotConnections())
		{
			if (ws is null)
				continue;
			remove(ws);
			if (ws.state.disconnectable)
				ws.disconnect("shutting down");
		}
	}

	void subscribe(WebSocketAdapter ws, int tid,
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

	void recordHistoryRequest(WebSocketAdapter ws, int tid)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				entry.requestedSinceDelivery = true;
	}

	void recordHistoryDelivery(WebSocketAdapter ws, int tid, HistoryReplayDelivery delivery)
	{
		auto entry = &clientSubscriptions.require(ws).require(tid);
		entry.delivery = Nullable!HistoryReplayDelivery(delivery);
		entry.requestedSinceDelivery = false;
	}

	bool holdsLineage(WebSocketAdapter ws, int tid, ulong lineage)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				return entry.active || (!entry.delivery.isNull
					&& entry.delivery.get.lineage == lineage && !entry.requestedSinceDelivery);
		return false;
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

	void broadcastTaskReload(int tid, TaskReloadReason reason, string undoAnchor,
		scope WebSocketAdapter[] awaitingReply)
	{
		broadcast(toJson(TaskReloadMessage("task_reload", tid, reason, undoAnchor)), awaitingReply);
	}

	void reloadResourceSubscriber(WebSocketAdapter ws, int tid)
	{
		unsubscribe(ws, tid);
		sendTo(ws, Data(toJson(TaskReloadMessage("task_reload", tid,
			TaskReloadReason.history_lineage)).representation));
	}

	void unsubscribeAll(int tid)
	{
		foreach (ref subs; clientSubscriptions)
			if (auto entry = tid in subs)
				deactivate(tid, *entry);
	}

	void unsubscribe(WebSocketAdapter ws, int tid)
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

	void sendToSubscribed(int tid, Data payload)
	{
		sendToSubscribed(tid, payload, Nullable!ulong.init);
	}

	void sendToSubscribed(int tid, Data payload, Nullable!ulong generation,
		scope void delegate() onEnqueued = null)
	{
		foreach (ws; clients)
			if (auto subs = ws in clientSubscriptions)
				if (auto entry = tid in *subs)
					if (entry.active)
					{
						if (!generation.isNull)
							assert(entry.generation == generation.get, "History subscription generation mismatch");
						ws.send(payload);
						if (onEnqueued !is null)
						{
							onEnqueued();
							onEnqueued = null;
						}
					}
	}

	void sendToSubscribedExcept(int tid, WebSocketAdapter excludedWs, Data payload)
	{
		foreach (ws; clients)
			if (ws !is excludedWs)
				if (auto subs = ws in clientSubscriptions)
					if (auto entry = tid in *subs)
						if (entry.active) ws.send(payload);
	}

	void sendToSubscribedExcept(int tid, Data payload, scope WebSocketAdapter[] excluded, ulong generation,
		scope void delegate() onEnqueued = null)
	{
		import std.algorithm : canFind;

		foreach (ws; clients)
			if (!excluded.canFind(ws) && sendSequencedToSubscriber(ws, tid, payload, generation))
				if (onEnqueued !is null)
				{
					onEnqueued();
					onEnqueued = null;
				}
	}

	bool sendSequencedToSubscriber(WebSocketAdapter ws, int tid, Data payload, ulong generation)
	{
		if (auto subs = ws in clientSubscriptions)
			if (auto entry = tid in *subs)
				if (entry.active)
				{
					assert(entry.generation == generation, "History subscription generation mismatch");
					ws.send(payload);
					return true;
				}
		return false;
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
		broadcast(payload, null);
	}

	void broadcast(string payload, scope WebSocketAdapter[] excluded)
	{
		auto data = Data(payload.representation);
		foreach (ws; clients)
			if (!excluded.canFind(ws))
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

version (unittest) package(cydo) void addTestClient(ClientHub hub, TestWebSocket ws)
{
	ws.handleDisconnect = (reason, type) => hub.remove(ws);
	hub.add(ws);
}

unittest
{
	auto hub = new ClientHub();
	auto excluded = new TestWebSocket();
	scope (exit) excluded.disconnectIfConnected("test complete", DisconnectType.requested);
	auto included = new TestWebSocket();
	scope (exit) included.disconnectIfConnected("test complete", DisconnectType.requested);
	auto unsubscribed = new TestWebSocket();
	scope (exit) unsubscribed.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, excluded);
	addTestClient(hub, included);
	addTestClient(hub, unsubscribed);
	hub.subscribe(excluded, 7, Nullable!HistoryOperations.init, 1);
	hub.subscribe(included, 7, Nullable!HistoryOperations.init, 1);

	hub.broadcastExcept(excluded, Data("payload".representation));

	assert(excluded.sent.length == 0);
	assert(included.sent.length == 1);
	assert(included.sent[0] == "payload");
	assert(unsubscribed.sent.length == 1);
	assert(unsubscribed.sent[0] == "payload");
}

@("Removing sockets reports only the last active subscription for each task")
unittest
{
	import std.algorithm : sort;

	auto hub = new ClientHub;
	auto first = new TestWebSocket;
	auto last = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	scope (exit) last.disconnectIfConnected("test complete", DisconnectType.requested);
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
	auto first = new TestWebSocket;
	auto last = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	scope (exit) last.disconnectIfConnected("test complete", DisconnectType.requested);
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
	auto first = new TestWebSocket;
	auto last = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	scope (exit) last.disconnectIfConnected("test complete", DisconnectType.requested);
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
	first.handleDisconnect = (string, DisconnectType) { hub.remove(first); };
	auto survivor = new TestWebSocket;
	scope (exit) first.disconnectIfConnected("test complete", DisconnectType.requested);
	scope (exit) survivor.disconnectIfConnected("test complete", DisconnectType.requested);
	hub.add(first);
	hub.add(survivor);
	auto before = hub.clients;

	hub.broadcast(`{"type":"ping"}`);
	assert(survivor.sent == [`{"type":"ping"}`]);
	assert(hub.snapshotConnections() == [survivor]);
	assert(hub.clients.ptr !is before.ptr);
}
