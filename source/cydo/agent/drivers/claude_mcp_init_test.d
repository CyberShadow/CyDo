module cydo.agent.drivers.claude_mcp_init_test;

version (unittest):

import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, killAndAwaitExit;
import cydo.foundation.json : jsonParse;
import cydo.protocol : McpServerState, McpServerStatus, SessionInitEvent, TranslatedEvent;

private enum initFields = `{"type":"system","subtype":"init","session_id":"fixture-session",`
	~ `"cwd":"/tmp","model":"claude-opus-5-5","claude_code_version":"2.1.348","mcp_servers":[`
	~ `{"name":"cydo","status":"connected","source":"dynamic"},`
	~ `{"name":"account","status":"needs-auth","source":"project"},`
	~ `{"name":"other","status":"future-status","source":"user"}]`;

private void assertInit(TranslatedEvent[] events, string raw)
{
	assert(events.length == 1);
	assert(events[0].raw == raw);
	auto init = jsonParse!SessionInitEvent(events[0].translated);
	assert(init.type == "session/init");
	assert(init.mcp_servers == [
		McpServerStatus(name: "cydo", state: McpServerState.connected,
			native_status: "connected", reserved: true, scope_: "dynamic"),
		McpServerStatus(name: "account", state: McpServerState.needs_auth,
			native_status: "needs-auth", scope_: "project"),
		McpServerStatus(name: "other", state: McpServerState.unknown,
			native_status: "future-status", scope_: "user"),
	], events[0].translated);
}

@("Claude live init emits typed MCP server rows")
unittest
{
	enum raw = initFields ~ "}";
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) { events ~= event; };

	session.translateLiveLine(raw);
	assertInit(events, raw);
}

@("Claude history replay emits typed MCP server rows from init")
unittest
{
	enum raw = initFields ~ `,"timestamp":"2026-12-01T10:00:00.000Z"}`;
	auto replay = (new ClaudeCodeAgent()).createHistoryReplay();

	auto events = replay.translateHistoryLine(raw, 1);
	assertInit(events ~ replay.finishHistoryReplay(), raw);
}
