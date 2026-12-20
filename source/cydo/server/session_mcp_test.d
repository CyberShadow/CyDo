module cydo.server.session_mcp_test;

version (unittest):

import std.typecons : Nullable;

import ae.sys.data : Data;
import ae.utils.promise : Promise;

import cydo.agent.session : AgentSession, McpStatusReply, McpStatusSession;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.client : Client;
import cydo.foundation.json : JSONFragment, jsonParse;
import cydo.foundation.testing : drainNextTicks;
import cydo.protocol : McpServerState, McpServerStatus, McpStatusSnapshot, TaskMcpStatusMessage,
	WsMessage, WsRequestType;
import cydo.server.app_test_support : GatedSubmissionSession;
import cydo.server.session_mcp : SessionMcp, SessionMcpHost;

private final class FakeMcpSession : GatedSubmissionSession, McpStatusSession
{
	Promise!McpStatusReply[] queries;
	string actionServer;
	bool enabled;
	Promise!void action;

	@property string reservedMcpServerName() { return "cydo"; }
	@property string mcpTogglePersistence() { return "profile/.claude.json"; }
	@property void onMcpStatusChanged(void delegate() callback) { assert(false); }

	Promise!McpStatusReply mcpStatus()
	{
		auto query = new Promise!McpStatusReply;
		queries ~= query;
		return query;
	}

	Promise!void mcpReconnect(string name)
	{
		actionServer = name;
		return action = new Promise!void;
	}

	Promise!void mcpToggle(string name, bool enabled)
	{
		this.enabled = enabled;
		return mcpReconnect(name);
	}
}

private final class Fixture
{
	enum tid = 42;
	TaskData task;
	FakeMcpSession session;
	bool ending;
	SessionMcp service;
	TaskMcpStatusMessage[] pushes;
	string[] errors;

	this()
	{
		task = TaskData(tid, "local", "/workspace");
		session = new FakeMcpSession;
		// The driver can expose AgentSession through a different interface than MCP.
		AgentSession mapped(int requested)
		{
			assert(requested == tid);
			GatedSubmissionSession base = session;
			return base;
		}
		assert(mapped(tid) !is cast(McpStatusSession) session);
		service = new SessionMcp(SessionMcpHost(
			getTask: (int requested) { assert(requested == tid); return &task; },
			writableSession: &mapped,
			currentSession: &mapped,
			sessionEnding: (int requested) { assert(requested == tid); return ending; },
			sendToSubscribed: (int requested, Data frame) {
				assert(requested == tid);
				frame.enter((scope const(ubyte)[] bytes) {
					auto push = jsonParse!TaskMcpStatusMessage(cast(const(char)[]) bytes);
					assert(push.type == "task_mcp_status" && push.tid == tid);
					pushes ~= push;
				});
			},
			finishTaskWrite: (Client, WsMessage request, string error) {
				assert(request.tid == tid && request.correlation_id == "test");
				errors ~= error;
			},
		));
	}

	void send(WsRequestType type, string server = null, Nullable!bool enabled = Nullable!bool.init)
	{
		service.handle(null, WsMessage(type: type, tid: tid, correlation_id: "test",
			mcp_server: server, enabled: enabled));
	}

	void invalidate() { service.statusChanged(tid); }
	McpStatusSnapshot snapshot() { return task.mcpStatus.get; }
}

private McpStatusReply inventory(string name)
{
	return McpStatusReply([McpServerStatus(name: name, state: McpServerState.connected, native_status: "connected")],
		JSONFragment(`{"native":true}`));
}

@("MCP actions refuse the reserved server before dispatch")
unittest
{
	auto f = new Fixture;
	f.send(WsRequestType.mcp_reconnect, "cydo");
	f.send(WsRequestType.mcp_toggle, "cydo", Nullable!bool(false));
	enum refusal = "CyDo's own MCP server cannot be reconnected or toggled";
	assert(f.errors == [refusal, refusal]);
	assert(f.session.action is null && f.session.queries.length == 0);
}

@("MCP toggle requires enabled but accepts false")
unittest
{
	auto f = new Fixture;
	f.send(WsRequestType.mcp_toggle, "fixture");
	assert(f.errors == ["An enabled value is required"]);
	assert(f.session.action is null);

	f.send(WsRequestType.mcp_toggle, "fixture", Nullable!bool(false));
	assert(f.session.actionServer == "fixture" && !f.session.enabled);
	assert(f.errors.length == 1 && f.session.queries.length == 0);
	f.session.action.fulfill();
	drainNextTicks();
	assert(f.errors == ["An enabled value is required", null]);
	assert(f.session.queries.length == 1);
}

@("An MCP action failure replies with native text and refreshes")
unittest
{
	auto f = new Fixture;
	f.send(WsRequestType.mcp_reconnect, "fixture");
	assert(f.session.actionServer == "fixture");
	f.session.action.reject(new Exception("Connection closed"));
	drainNextTicks();
	assert(f.errors == ["Connection closed"]);
	assert(f.session.queries.length == 1);
}

@("MCP invalidations during a query coalesce into one follow-up query")
unittest
{
	auto f = new Fixture;
	f.invalidate();
	foreach (_; 0 .. 3)
		f.invalidate();
	assert(f.session.queries.length == 1);
	f.session.queries[0].fulfill(inventory("first"));
	drainNextTicks();
	assert(f.session.queries.length == 2);
	f.session.queries[1].fulfill(inventory("second"));
	drainNextTicks();
	assert(f.session.queries.length == 2 && f.pushes.length == 2);
	assert(f.snapshot.servers[0].name == "second");
}

@("An older MCP query cannot overwrite a newer published snapshot")
unittest
{
	auto f = new Fixture;
	f.send(WsRequestType.request_mcp_status);
	f.send(WsRequestType.request_mcp_status);
	assert(f.session.queries.length == 2 && f.errors.length == 0);
	f.session.queries[1].fulfill(inventory("new"));
	drainNextTicks();
	f.session.queries[0].fulfill(inventory("old"));
	drainNextTicks();
	assert(f.pushes.length == 1);
	assert(f.snapshot.servers[0].name == "new");
	assert(f.errors.length == 2 && f.errors[0] is null && f.errors[1] is null);
}

@("An MCP reply from a replaced session is ignored")
unittest
{
	auto f = new Fixture;
	f.invalidate();
	auto oldQuery = f.session.queries[0];
	f.session = new FakeMcpSession;
	f.invalidate();
	oldQuery.fulfill(inventory("old"));
	drainNextTicks();
	assert(f.pushes.length == 0 && f.task.mcpStatus.isNull);
	f.session.queries[0].fulfill(inventory("new"));
	drainNextTicks();
	assert(f.pushes.length == 1 && f.snapshot.servers[0].name == "new");
}

@("Releasing an MCP session publishes its last snapshot with live cleared")
unittest
{
	auto f = new Fixture;
	f.invalidate();
	f.session.queries[0].fulfill(inventory("fixture"));
	drainNextTicks();
	auto expected = f.snapshot;
	assert(expected.live && f.pushes.length == 1);
	expected.live = false;

	f.session = null;
	f.invalidate();
	f.invalidate();
	assert(f.pushes.length == 2);
	assert(f.snapshot == expected && f.pushes[1].snapshot == expected);
}

@("Ending an MCP session preserves the last snapshot despite late refresh settlements")
unittest
{
	foreach (reject; [false, true])
	{
		auto f = new Fixture;
		f.invalidate();
		f.session.queries[0].fulfill(inventory("before End"));
		drainNextTicks();
		auto expected = f.snapshot;
		assert(expected.live && f.pushes.length == 1);

		f.send(WsRequestType.request_mcp_status);
		f.invalidate(); // A dirty refresh must not be sent after End.
		f.send(WsRequestType.mcp_reconnect, "fixture");
		f.ending = true;
		enum transportError = "JSON-RPC connection closed: Connection closed";
		if (reject)
			f.session.queries[1].reject(new Exception(transportError));
		else
			f.session.queries[1].fulfill(inventory("after End"));
		drainNextTicks();
		assert(f.errors == [reject ? transportError : null]);
		assert(f.snapshot == expected && f.pushes.length == 1);

		f.session.action.fulfill();
		f.invalidate();
		drainNextTicks();
		assert(f.session.queries.length == 2 && f.errors.length == 2 && f.errors[1] is null);

		f.session = null;
		f.invalidate();
		expected.live = false;
		assert(f.pushes.length == 2 && f.pushes[1].snapshot == expected);
		assert(f.snapshot == expected && f.snapshot.error is null);
	}
}

@("A failed MCP status refresh retains the last successful observation")
unittest
{
	auto f = new Fixture;
	f.invalidate();
	f.session.queries[0].fulfill(inventory("fixture"));
	drainNextTicks();
	auto expected = f.snapshot;
	assert(expected.observed_at > 0 && expected.servers[0].name == "fixture");

	f.send(WsRequestType.request_mcp_status);
	f.session.queries[1].reject(new Exception("Status unavailable"));
	drainNextTicks();
	expected.error = "Status unavailable";
	assert(f.errors == [expected.error] && f.pushes.length == 2);
	assert(f.snapshot == expected && f.pushes[1].snapshot == expected);
}

@("A failed query from a replacement MCP session retains the ended observation")
unittest
{
	auto f = new Fixture;
	f.invalidate();
	f.session.queries[0].fulfill(inventory("previous"));
	drainNextTicks();

	f.session = null;
	f.invalidate();
	auto expected = f.snapshot;
	assert(!expected.live && f.pushes.length == 2);

	f.session = new FakeMcpSession;
	f.invalidate();
	f.session.queries[0].reject(new Exception("Status unavailable"));
	drainNextTicks();

	expected.error = "Status unavailable";
	assert(f.pushes.length == 3 && f.pushes[2].snapshot == expected);
	assert(f.snapshot == expected && f.snapshot.servers[0].name == "previous");
}
