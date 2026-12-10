module cydo.server.drafts;

import std.exception : enforce;
import std.format : format;
import std.logger : infof, warningf;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType;
import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;

import cydo.domain.storage.persistence : draftHash, logDraftWrite;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : DraftSaveTrigger, DraftUpdatedMessage, TaskStatus, WsMessage;
import cydo.protocol : AskUserDraftUpdatedMessage, AskUserQuestionDraft, AskUserQuestionDraftAnswer, PermissionDraftUpdatedMessage, PermissionPromptDraft;

package(cydo):

struct DraftSyncHost
{
	TaskData* delegate(int tid) lookupTask;
	void delegate(int tid, string draft) persistDraft;
	void delegate(WebSocketAdapter except, Data payload) broadcastExcept;
	void delegate(string payload) broadcast;
	void delegate(int tid, WebSocketAdapter except, Data payload) sendToSubscribedExcept;
	void delegate(WebSocketAdapter ws, WsMessage json, string error) finishTaskWrite;
	Nullable!AskUserQuestionDraft delegate(int tid, string toolUseId,
		AskUserQuestionDraft draft) replaceAskUserDraft;
	Nullable!PermissionPromptDraft delegate(int tid, string toolUseId,
		PermissionPromptDraft draft) replacePermissionDraft;
}

final class DraftSync
{
	private DraftSyncHost host;
	private struct Connection
	{
		ulong id;
		string buildId;
	}
	private ulong nextConnectionId;
	private Connection[WebSocketAdapter] connections;
	private ubyte[32][int] acceptanceCleared;

	this(DraftSyncHost host)
	{
		this.host = host;
	}

	void connectionOpened(WebSocketAdapter ws, string frontendBuildId)
	{
		auto connection = Connection(++nextConnectionId,
			frontendBuildId.length ? frontendBuildId : "-");
		connections[ws] = connection;
		infof("draft-connection event=open conn=%d build=%s", connection.id, connection.buildId);
	}

	void connectionClosed(WebSocketAdapter ws, string reason, DisconnectType type)
	{
		if (auto connection = ws in connections)
		{
			infof("draft-connection event=close conn=%d build=%s type=%s reason=%s",
				connection.id, connection.buildId, type, reason);
			connections.remove(ws);
		}
	}

	void setDraft(WebSocketAdapter senderWs, WsMessage json)
	{
		auto tid = json.tid;
		TaskData* td;
		if (tid < 0 || (td = host.lookupTask(tid)) is null)
			return host.finishTaskWrite(senderWs, json, "Task does not exist");
		string draft = json.content.json !is null ? jsonParse!string(json.content.json) : "";
		auto oldDraft = td.draft;
		td.draft = draft;
		host.persistDraft(tid, draft);
		auto connection = connections.get(senderWs, Connection(0, "-"));
		// Diagnostic metadata never prevents saving the draft.
		auto rawTrigger = json.trigger.json;
		string trigger = rawTrigger.length ? "unknown" : "-";
		triggerToken: switch (rawTrigger)
		{
			static foreach (member; __traits(allMembers, DraftSaveTrigger))
			{
				case `"` ~ member ~ `"`:
					trigger = member;
					break triggerToken;
			}
			default: break;
		}
		auto browser = format!" conn=%d build=%s trigger=%s"(connection.id, connection.buildId, trigger);
		logDraftWrite(tid, td.status, "browser", oldDraft, draft, browser);
		if (auto clearedHash = tid in acceptanceCleared)
			if (td.status != TaskStatus.pending && *clearedHash == draftHash(draft))
				warningf("draft-writeback tid=%d status=%s%s", tid, td.status, browser);
		// Broadcast to every other client (not the sender): draft text is task metadata,
		// not history-subscription-only state.
		auto data = Data(toJson(DraftUpdatedMessage("draft_updated", tid, oldDraft, draft)).representation);
		host.broadcastExcept(senderWs, data);
		host.finishTaskWrite(senderWs, json, null);
	}

	void setAskUserDraft(WebSocketAdapter ws, WsMessage json)
	{
		auto draft = parsePromptDraft!AskUserQuestionDraft(json.draft);
		auto oldDraft = host.replaceAskUserDraft(json.tid, json.tool_use_id, draft);
		if (!oldDraft.isNull)
			host.sendToSubscribedExcept(json.tid, ws, Data(toJson(AskUserDraftUpdatedMessage(
				"ask_user_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)).representation));
		if (json.correlation_id.length)
			host.finishTaskWrite(ws, json, oldDraft.isNull ? "Question is no longer active" : null);
	}

	void setPermissionDraft(WebSocketAdapter ws, WsMessage json)
	{
		auto draft = parsePromptDraft!PermissionPromptDraft(json.draft);
		auto oldDraft = host.replacePermissionDraft(json.tid, json.tool_use_id, draft);
		if (!oldDraft.isNull)
			host.sendToSubscribedExcept(json.tid, ws, Data(toJson(PermissionDraftUpdatedMessage(
				"permission_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)).representation));
		if (json.correlation_id.length)
			host.finishTaskWrite(ws, json, oldDraft.isNull ? "Permission prompt is no longer active" : null);
	}

	void clearOnAcceptance(ref TaskData accepted, string draftAtSubmission)
	{
		auto tid = accepted.tid;
		if (draftAtSubmission.length > 0 && accepted.draft == draftAtSubmission)
		{
			auto oldDraft = accepted.draft;
			accepted.draft = "";
			host.persistDraft(tid, "");
			acceptanceCleared[tid] = draftHash(oldDraft);
			logDraftWrite(tid, accepted.status, "acceptance-clear", oldDraft, "");
			host.broadcast(toJson(DraftUpdatedMessage("draft_updated", tid, oldDraft, "")));
		}
	}

	void forgetTask(int tid)
	{
		acceptanceCleared.remove(tid);
	}
}

// The pinned decoder supplies defaults for omitted struct fields.
private T parsePromptDraft(T)(JSONFragment draft)
{
	import cydo.foundation.json : getSerializedName;
	import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
	import std.traits : FieldNameTuple;

	static void enforceShape(Shape)(ref const JSONValue value)
	{
		static if (is(Shape == string))
			enforce(value.type == JSONType.string, "Expected a string in prompt draft");
		else static if (is(Shape == bool))
			enforce(value.type == JSONType.true_ || value.type == JSONType.false_,
				"Expected a boolean in prompt draft");
		else static if (is(Shape == Element[], Element))
		{
			enforce(value.type == JSONType.array, "Expected an array in prompt draft");
			foreach (ref const element; value.array)
				enforceShape!Element(element);
		}
		else static if (is(Shape == struct))
		{
			enforce(value.type == JSONType.object, "Expected an object in prompt draft");
			auto fields = value.objectNoRef;
			foreach (field; FieldNameTuple!Shape)
			{
				enum name = getSerializedName!(Shape, field);
				auto member = name in fields;
				enforce(member !is null, "Missing prompt draft member: " ~ name);
				enforceShape!(typeof(__traits(getMember, Shape.init, field)))(*member);
			}
			enforce(value.orderedObject.length == FieldNameTuple!Shape.length,
				"Unexpected or duplicate member in prompt draft");
		}
		else
			static assert(false, "Unsupported prompt draft type: " ~ Shape.stringof);
	}

	auto value = parseJSON(draft.json, JSONOptions.strictParsing | JSONOptions.preserveObjectOrder);
	enforceShape!T(value);
	return jsonParse!T(draft.json);
}

version (unittest)
{
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	package(cydo.server) final class DraftTestLogger : Logger
	{
		string[] writes;
		string[] warnings;
		string[] connections;

		this()
		{
			super(LogLevel.all);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			import std.algorithm : startsWith;

			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-write "))
				writes ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.warning && entry.msg.startsWith("draft-writeback "))
				warnings ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-connection "))
				connections ~= entry.msg.idup;
		}
	}
}

unittest // Reject malformed answer drafts before passing them to the workflow.
{
	import std.exception : assertThrown;

	AskUserQuestionDraft[] replacements;
	int broadcasts;
	auto sync = new DraftSync(DraftSyncHost(
		replaceAskUserDraft: (int tid, string toolUseId, AskUserQuestionDraft draft) {
			assert(tid == 42 && toolUseId == "ask");
			replacements ~= draft;
			return Nullable!AskUserQuestionDraft.init;
		},
		sendToSubscribedExcept: (int, WebSocketAdapter, Data) { broadcasts++; },
	));
	foreach (draft; [
		`null`,
		`{"answers":[{"selectedOptions":null,"other":false,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[null],"other":false,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":false,"customText":null}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":null,"customText":""}],"comment":""}`,
		`{"answers":[null],"comment":""}`,
		`{"answers":[{"other":false,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":false}],"comment":""}`,
		`{}`,
		`[]`,
		`{"answers":null,"comment":""}`,
		`{"answers":[]}`,
		`{"answers":[],"comment":null}`,
		`{"answers":[],"comment":1}`,
		`{"answers":[],"comment":"","extra":1}`,
		`{"answers":[],"comment":"","comment":"duplicate"}`,
		`{"answers":[[]],"comment":""}`,
		`{"answers":[{"selectedOptions":{},"other":false,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[false],"other":false,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":0,"customText":""}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":false,"customText":true}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":false,"customText":"","extra":true}],"comment":""}`,
		`{"answers":[{"selectedOptions":[],"other":false,"customText":"","customText":""}],"comment":""}`,
	])
	{
		assertThrown(sync.setAskUserDraft(null,
			WsMessage(tid: 42, tool_use_id: "ask", draft: JSONFragment(draft))));
	}
	assert(replacements.length == 0);
	sync.setAskUserDraft(null, WsMessage(tid: 42, tool_use_id: "ask", draft: JSONFragment(`{"answers":[],"comment":""}`)));
	sync.setAskUserDraft(null, WsMessage(tid: 42, tool_use_id: "ask",
		draft: JSONFragment(`{"answers":[{"selectedOptions":[],"other":false,"customText":""}],"comment":""}`)));
	sync.setAskUserDraft(null, WsMessage(tid: 42, tool_use_id: "ask",
		draft: JSONFragment(`{"answers":[{"selectedOptions":[""],"other":false,"customText":""}],"comment":"x"}`)));
	assert(replacements == [
		AskUserQuestionDraft.init,
		AskUserQuestionDraft([AskUserQuestionDraftAnswer([], false, "")]),
		AskUserQuestionDraft([AskUserQuestionDraftAnswer([""], false, "")], "x"),
	]);
	assert(broadcasts == 0);
}

unittest // Reject malformed permission drafts before passing them to the workflow.
{
	import std.exception : assertThrown;

	PermissionPromptDraft[] replacements;
	int broadcasts;
	auto sync = new DraftSync(DraftSyncHost(
		replacePermissionDraft: (int tid, string toolUseId, PermissionPromptDraft draft) {
			assert(tid == 42 && toolUseId == "permission");
			replacements ~= [draft];
			return Nullable!(PermissionPromptDraft).init;
		},
		sendToSubscribedExcept: (int, WebSocketAdapter, Data) { broadcasts++; },
	));
	foreach (draft; [
		`null`,
		`{"reasonOpen":true,"reason":null}`,
		`{"reasonOpen":null,"reason":""}`,
		`{"reasonOpen":true,"reason":[null]}`,
		`{"reason":""}`,
		`{"reasonOpen":true}`,
		`[]`,
		`{"reasonOpen":1,"reason":""}`,
		`{"reasonOpen":true,"reason":false}`,
		`{"reasonOpen":true,"reason":"","extra":true}`,
		`{"reasonOpen":true,"reason":"","reason":""}`,
	])
	{
		assertThrown(sync.setPermissionDraft(null,
			WsMessage(tid: 42, tool_use_id: "permission", draft: JSONFragment(draft))));
	}
	assert(replacements.length == 0);
	sync.setPermissionDraft(null, WsMessage(tid: 42, tool_use_id: "permission",
		draft: JSONFragment(`{"reasonOpen":true,"reason":""}`)));
	assert(replacements == [PermissionPromptDraft(true, "")]);
	assert(broadcasts == 0);
}

@("Prompt draft writes acknowledge their edit after broadcasting to peers")
unittest
{
	import cydo.foundation.testing.websocket : TestWebSocket;

	auto sender = new TestWebSocket;
	scope (exit) sender.disconnect("test complete", DisconnectType.requested);
	string[] changes;
	auto sync = new DraftSync(DraftSyncHost(
		replaceAskUserDraft: (int tid, string toolUseId, AskUserQuestionDraft draft) =>
			Nullable!AskUserQuestionDraft(AskUserQuestionDraft.init),
		replacePermissionDraft: (int tid, string toolUseId, PermissionPromptDraft draft) =>
			toolUseId == "permission" ? Nullable!PermissionPromptDraft(PermissionPromptDraft.init)
				: Nullable!PermissionPromptDraft.init,
		sendToSubscribedExcept: (int tid, WebSocketAdapter except, Data data) {
			assert(tid == 42 && except is sender);
			changes ~= "peer";
		},
		finishTaskWrite: (WebSocketAdapter ws, WsMessage json, string error) {
			assert(ws is sender && json.tid == 42);
			changes ~= json.correlation_id ~ (error.length ? ":error" : ":ok");
		},
	));
	sync.setAskUserDraft(sender, WsMessage(tid: 42, tool_use_id: "ask", correlation_id: "ask-edit",
		draft: JSONFragment(`{"answers":[],"comment":"new"}`)));
	sync.setPermissionDraft(sender, WsMessage(tid: 42, tool_use_id: "permission", correlation_id: "permission-edit",
		draft: JSONFragment(`{"reasonOpen":true,"reason":"new"}`)));
	sync.setPermissionDraft(sender, WsMessage(tid: 42, tool_use_id: "stale", correlation_id: "stale-edit",
		draft: JSONFragment(`{"reasonOpen":true,"reason":"ignored"}`)));
	assert(changes == ["peer", "ask-edit:ok", "peer", "permission-edit:ok", "stale-edit:error"]);
}

@("Draft writes persist and broadcast before acknowledging the sender")
unittest
{
	import cydo.foundation.testing.websocket : TestWebSocket;

	auto sender = new TestWebSocket;
	scope (exit) sender.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = TaskData(42, "", "");
	task.draft = "old";
	string[] events;
	auto sync = new DraftSync(DraftSyncHost(
		lookupTask: (int tid) {
			assert(tid >= 0);
			return tid == task.tid ? &task : null;
		},
		persistDraft: (int tid, string draft) {
			assert(tid == task.tid && draft == "new" && task.draft == draft);
			events ~= "persist";
		},
		broadcastExcept: (WebSocketAdapter except, Data payload) {
			assert(except is sender);
			assert(jsonParse!DraftUpdatedMessage(cast(string) payload.toGC())
				== DraftUpdatedMessage("draft_updated", 42, "old", "new"));
			events ~= "broadcast";
		},
		finishTaskWrite: (WebSocketAdapter ws, WsMessage request, string error) {
			assert(ws is sender);
			assert(request.tid != task.tid || error is null);
			events ~= format!"receipt tid=%d correlation=%s error=%s"(
				request.tid, request.correlation_id, error);
		},
	));

	foreach (tid; [43, -1])
	{
		events = [];
		sync.setDraft(sender, WsMessage(type: "set_draft", tid: tid,
			correlation_id: "missing", content: JSONFragment(`"new"`)));
		assert(events == [format!"receipt tid=%d correlation=missing error=Task does not exist"(tid)]);
		assert(task.draft == "old");
	}

	events = [];
	sync.setDraft(sender, WsMessage(type: "set_draft", tid: task.tid,
		correlation_id: "saved", content: JSONFragment(`"new"`)));
	assert(task.draft == "new");
	assert(events == ["persist", "broadcast", "receipt tid=42 correlation=saved error="]);
}

@("Draft writeback diagnostics track browser connections and accepted drafts")
unittest
{
	import std.algorithm : endsWith;
	import cydo.foundation.testing.websocket : TestWebSocket;

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	auto sender = new TestWebSocket;
	scope (exit) sender.disconnectIfConnected("test complete", DisconnectType.requested);
	auto unregistered = new TestWebSocket;
	scope (exit) unregistered.disconnectIfConnected("test complete", DisconnectType.requested);
	auto task = TaskData(42, "", "");
	task.status = TaskStatus.active;
	task.draft = "seed";
	string[] events;
	auto sync = new DraftSync(DraftSyncHost(
		lookupTask: (int tid) => &task,
		persistDraft: (int tid, string draft) {
			assert(tid == task.tid && task.draft == draft);
			events ~= "persist " ~ draft;
		},
		broadcast: (string payload) {
			assert(jsonParse!DraftUpdatedMessage(payload)
				== DraftUpdatedMessage("draft_updated", 42, "seed", ""));
			events ~= "broadcast clear";
		},
		broadcastExcept: (WebSocketAdapter, Data) { events ~= "broadcast write"; },
		finishTaskWrite: (WebSocketAdapter, WsMessage, string error) {
			assert(error is null);
			events ~= "receipt";
		},
	));

	void save(WebSocketAdapter ws, string draft, string rawTrigger = null)
	{
		auto writeCount = logger.writes.length;
		events = [];
		sync.setDraft(ws, WsMessage(type: "set_draft", tid: task.tid,
			content: JSONFragment(toJson(draft)), trigger: JSONFragment(rawTrigger)));
		assert(events == ["persist " ~ draft, "broadcast write", "receipt"]);
		assert(logger.writes.length == writeCount + 1);
	}

	sync.connectionOpened(sender, "b");
	assert(logger.connections == ["draft-connection event=open conn=1 build=b"]);
	save(unregistered, "seed");
	assert(logger.writes[$ - 1].endsWith(" conn=0 build=- trigger=-"));
	assert(logger.warnings.length == 0);

	events = [];
	sync.clearOnAcceptance(task, "seed");
	assert(task.draft == "");
	assert(events == ["persist ", "broadcast clear"]);

	save(sender, "seed", `"blur"`);
	assert(logger.writes[$ - 1].endsWith(" conn=1 build=b trigger=blur"));
	auto warning = "draft-writeback tid=42 status=active conn=1 build=b trigger=blur";
	assert(logger.warnings == [warning]);

	task.status = TaskStatus.pending;
	save(sender, "seed", `{"source":"edit"}`);
	assert(logger.writes[$ - 1].endsWith(" conn=1 build=b trigger=unknown"));
	assert(logger.warnings == [warning]);

	task.status = TaskStatus.active;
	sync.forgetTask(task.tid);
	save(sender, "seed");
	assert(logger.writes[$ - 1].endsWith(" conn=1 build=b trigger=-"));
	assert(logger.warnings == [warning]);

	sync.connectionClosed(sender, "test complete", DisconnectType.requested);
	assert(logger.connections == [
		"draft-connection event=open conn=1 build=b",
		"draft-connection event=close conn=1 build=b type=requested reason=test complete",
	]);
	save(sender, "seed");
	assert(logger.writes[$ - 1].endsWith(" conn=0 build=- trigger=-"));
	assert(logger.warnings == [warning]);
}

@("Draft acceptance leaves empty submissions and intervening edits alone")
unittest
{
	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	string[] events;
	auto sync = new DraftSync(DraftSyncHost(
		persistDraft: (int, string) { events ~= "persist"; },
		broadcast: (string) { events ~= "broadcast"; },
	));

	auto task = TaskData(42, "", "");
	task.status = TaskStatus.active;
	sync.clearOnAcceptance(task, "");
	assert(task.draft == "");
	assert(events.length == 0 && logger.writes.length == 0);

	task.draft = "edited";
	sync.clearOnAcceptance(task, "seed");
	assert(task.draft == "edited");
	assert(events.length == 0 && logger.writes.length == 0);
}
