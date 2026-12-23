module cydo.server.drafts;

import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.logger : infof;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.asockets : DisconnectType;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, JsonKind, jsonParse, OwnedJSONFragment, toJson;

import cydo.domain.tasks.model : TaskData;
import cydo.protocol : DraftSaveTrigger, DraftUpdatedMessage, WsMessage, WsRequestType;
import cydo.workflow.tools.agent_dialogs : isFieldObject;
import cydo.protocol : AgentDialogDraftUpdatedMessage, AskUserDraftUpdatedMessage, AskUserQuestionDraft, AskUserQuestionDraftAnswer, PermissionDraftUpdatedMessage, PermissionPromptDraft;

package(cydo):

struct DraftSyncHost
{
	TaskData* delegate(int tid) lookupTask;
	void delegate(int tid, string draft) persistDraft;
	void delegate(string payload) broadcast;
	void delegate(int tid, Client except, Data payload) sendToSubscribedExcept;
	void delegate(Client ws, WsMessage json, string error) finishTaskWrite;
	Nullable!AskUserQuestionDraft delegate(int tid, string toolUseId,
		AskUserQuestionDraft draft) replaceAskUserDraft;
	Nullable!PermissionPromptDraft delegate(int tid, string toolUseId,
		PermissionPromptDraft draft) replacePermissionDraft;
	Nullable!OwnedJSONFragment delegate(int tid, string dialogId,
		JSONFragment draft) replaceAgentDialogDraft;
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
	private Connection[Client] connections;

	this(DraftSyncHost host)
	{
		this.host = host;
	}

	void connectionOpened(Client ws, string frontendBuildId)
	{
		auto connection = Connection(++nextConnectionId,
			frontendBuildId.length ? frontendBuildId : "-");
		connections[ws] = connection;
		infof("draft-connection event=open conn=%d build=%s", connection.id, connection.buildId);
	}

	void connectionClosed(Client ws, string reason, DisconnectType type)
	{
		if (auto connection = ws in connections)
		{
			infof("draft-connection event=close conn=%d build=%s type=%s reason=%s",
				connection.id, connection.buildId, type, reason);
			connections.remove(ws);
		}
	}

	void setDraft(Client senderWs, WsMessage json)
	{
		enforce(!json.base_rev.isNull, "Draft requires base_rev");
		auto trigger = json.trigger.json is null ? "-" : to!string(jsonParse!DraftSaveTrigger(json.trigger.json));
		string draft = json.content.json !is null ? jsonParse!string(json.content.json) : "";
		auto tid = json.tid;
		TaskData* td;
		if (tid < 0 || (td = host.lookupTask(tid)) is null)
			return host.finishTaskWrite(senderWs, json, "Task does not exist");
		if (json.base_rev.get != td.draftRev)
			return host.finishTaskWrite(senderWs, json, "draft_conflict");
		host.persistDraft(tid, draft);
		auto connection = connections.get(senderWs, Connection(0, "-"));
		auto browser = format!" conn=%d build=%s trigger=%s"(connection.id, connection.buildId, trigger);
		td.updateComposer(draft, "browser", browser);
		host.broadcast(toJson(DraftUpdatedMessage(tid: tid, rev: td.draftRev,
			text: draft, correlation_id: json.correlation_id)));
		host.finishTaskWrite(senderWs, json, null);
	}

	void setPromptDraft(Client ws, WsMessage json)
	{
		if (json.type == WsRequestType.set_ask_user_draft)
			setAskUserDraft(ws, json);
		else if (json.type == WsRequestType.set_permission_draft)
			setPermissionDraft(ws, json);
		else
		{
			assert(json.type == WsRequestType.set_agent_dialog_draft);
			setAgentDialogDraft(ws, json);
		}
	}

	void setAskUserDraft(Client ws, WsMessage json)
	{
		auto draft = parsePromptDraft!AskUserQuestionDraft(json.draft);
		auto oldDraft = host.replaceAskUserDraft(json.tid, json.tool_use_id, draft);
		finishPromptDraft(ws, json, oldDraft.isNull ? null : toJson(AskUserDraftUpdatedMessage(
			"ask_user_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)),
			"Question is no longer active");
	}

	void setPermissionDraft(Client ws, WsMessage json)
	{
		auto draft = parsePromptDraft!PermissionPromptDraft(json.draft);
		auto oldDraft = host.replacePermissionDraft(json.tid, json.tool_use_id, draft);
		finishPromptDraft(ws, json, oldDraft.isNull ? null : toJson(PermissionDraftUpdatedMessage(
			"permission_draft_updated", json.tid, json.tool_use_id, oldDraft.get, draft)),
			"Permission prompt is no longer active");
	}

	void setAgentDialogDraft(Client ws, WsMessage json)
	{
		enforce(isFieldObject(json.draft, JsonKind.null_, JsonKind.boolean, JsonKind.string),
			"Invalid agent dialog draft");
		auto oldDraft = host.replaceAgentDialogDraft(json.tid, json.dialog_id, json.draft);
		finishPromptDraft(ws, json, oldDraft.isNull ? null : toJson(AgentDialogDraftUpdatedMessage(
			"agent_dialog_draft_updated", json.tid, json.dialog_id,
			JSONFragment(oldDraft.get.json), json.draft)),
			"Form is no longer open");
	}

	/// `update` tells the other subscribers of an applied draft; null when the
	/// draft was stale.
	private void finishPromptDraft(Client ws, WsMessage json, string update, string staleError)
	{
		if (update !is null)
			host.sendToSubscribedExcept(json.tid, ws, Data(update.representation));
		if (json.correlation_id.length)
			host.finishTaskWrite(ws, json, update is null ? staleError : null);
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
		sendToSubscribedExcept: (int, Client, Data) { broadcasts++; },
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
		sendToSubscribedExcept: (int, Client, Data) { broadcasts++; },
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

unittest // Reject malformed form drafts before passing them to the workflow.
{
	import std.exception : assertThrown;

	string[] replacements;
	int broadcasts;
	auto sync = new DraftSync(DraftSyncHost(
		replaceAgentDialogDraft: (int tid, string dialogId, JSONFragment draft) {
			assert(tid == 42 && dialogId == "form");
			replacements ~= draft.json.idup;
			return Nullable!OwnedJSONFragment.init;
		},
		sendToSubscribedExcept: (int, Client, Data) { broadcasts++; },
	));
	foreach (draft; [
		null, `null`, `[]`, `"x"`, `1`, `true`,
		`{"a":1}`, `{"a":{}}`, `{"a":[1]}`, `{"a":[null]}`, `{"a":[["b"]]}`, `{"a":"","b":1.5}`,
	])
		assertThrown(sync.setPromptDraft(null, WsMessage(type: WsRequestType.set_agent_dialog_draft,
			tid: 42, dialog_id: "form", draft: JSONFragment(draft))), draft);
	assert(replacements.length == 0);

	enum accepted = [`{}`, `{"s":"","b":false,"one":null,"many":[]}`, `{"many":["a",""]}`];
	foreach (draft; accepted)
		sync.setPromptDraft(null, WsMessage(type: WsRequestType.set_agent_dialog_draft,
			tid: 42, dialog_id: "form", draft: JSONFragment(draft)));
	assert(replacements == accepted);
	assert(broadcasts == 0);
}

@("A form draft write sends peers the old and new draft, and refuses a closed form")
unittest
{
	import cydo.foundation.client : TestClient;
	import cydo.foundation.json : ownJson;

	auto sender = new TestClient;
	scope (exit) sender.disconnect("test complete", DisconnectType.requested);
	string[] changes;
	auto sync = new DraftSync(DraftSyncHost(
		replaceAgentDialogDraft: (int tid, string dialogId, JSONFragment draft) =>
			dialogId == "form" ? Nullable!OwnedJSONFragment(ownJson(JSONFragment(`{"s":"old"}`)))
				: Nullable!OwnedJSONFragment.init,
		sendToSubscribedExcept: (int tid, Client except, Data data) {
			assert(tid == 42 && except is sender);
			changes ~= cast(string) data.unsafeContents.idup;
		},
		finishTaskWrite: (Client ws, WsMessage json, string error) {
			assert(ws is sender && json.tid == 42);
			changes ~= json.correlation_id ~ ":" ~ error;
		},
	));
	foreach (dialogId; ["form", "closed"])
		sync.setPromptDraft(sender, WsMessage(type: WsRequestType.set_agent_dialog_draft, tid: 42,
			dialog_id: dialogId, correlation_id: dialogId, draft: JSONFragment(`{"s":"new"}`)));
	assert(changes == [
		`{"type":"agent_dialog_draft_updated","tid":42,"dialog_id":"form",`
			~ `"old_draft":{"s":"old"},"new_draft":{"s":"new"}}`,
		"form:",
		"closed:Form is no longer open",
	], changes.to!string);
}

@("Prompt draft writes acknowledge their edit after broadcasting to peers")
unittest
{
	import cydo.foundation.client : TestClient;

	auto sender = new TestClient;
	scope (exit) sender.disconnect("test complete", DisconnectType.requested);
	string[] changes;
	auto sync = new DraftSync(DraftSyncHost(
		replaceAskUserDraft: (int tid, string toolUseId, AskUserQuestionDraft draft) =>
			Nullable!AskUserQuestionDraft(AskUserQuestionDraft.init),
		replacePermissionDraft: (int tid, string toolUseId, PermissionPromptDraft draft) =>
			toolUseId == "permission" ? Nullable!PermissionPromptDraft(PermissionPromptDraft.init)
				: Nullable!PermissionPromptDraft.init,
		sendToSubscribedExcept: (int tid, Client except, Data data) {
			assert(tid == 42 && except is sender);
			changes ~= "peer";
		},
		finishTaskWrite: (Client ws, WsMessage json, string error) {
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
	import cydo.foundation.client : TestClient;

	auto sender = new TestClient;
	scope (exit) sender.disconnect("test complete", DisconnectType.requested);
	auto task = TaskData(42, "", "");
	task.draft = "old";
	string[] events;
	auto sync = new DraftSync(DraftSyncHost(
		lookupTask: (int tid) {
			assert(tid >= 0);
			return tid == task.tid ? &task : null;
		},
		persistDraft: (int tid, string draft) {
			assert(tid == task.tid && draft == "new" && task.draft == "old");
			events ~= "persist";
		},
		broadcast: (string payload) {
			assert(jsonParse!DraftUpdatedMessage(payload)
				== DraftUpdatedMessage(tid: 42, rev: 1, text: "new", correlation_id: "saved"));
			events ~= "broadcast";
		},
		finishTaskWrite: (Client ws, WsMessage request, string error) {
			assert(ws is sender);
			assert(request.tid != task.tid || error is null);
			events ~= format!"receipt tid=%d correlation=%s error=%s"(
				request.tid, request.correlation_id, error);
		},
	));

	foreach (tid; [43, -1])
	{
		events = [];
		sync.setDraft(sender, WsMessage(type: WsRequestType.set_draft, tid: tid,
			correlation_id: "missing", base_rev: Nullable!long(0), content: JSONFragment(`"new"`)));
		assert(events == [format!"receipt tid=%d correlation=missing error=Task does not exist"(tid)]);
		assert(task.draft == "old");
	}

	events = [];
	sync.setDraft(sender, WsMessage(type: WsRequestType.set_draft, tid: task.tid,
		correlation_id: "saved", base_rev: Nullable!long(task.draftRev), content: JSONFragment(`"new"`)));
	assert(task.draft == "new");
	assert(events == ["persist", "broadcast", "receipt tid=42 correlation=saved error="]);
}

@("Draft diagnostics track browser connections")
unittest
{
	import std.algorithm : endsWith;
	import cydo.foundation.client : TestClient;

	auto previousLogger = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLogger;
	auto logger = new DraftTestLogger;
	stdThreadLocalLog = logger;

	auto sender = new TestClient;
	scope (exit) sender.disconnect("test complete", DisconnectType.requested);
	auto unregistered = new TestClient;
	scope (exit) unregistered.disconnect("test complete", DisconnectType.requested);
	auto task = TaskData(42, "", "");
	task.draft = "seed";
	string[] events;
	auto sync = new DraftSync(DraftSyncHost(
		lookupTask: (int tid) => &task,
		persistDraft: (int tid, string draft) {
			assert(tid == task.tid);
			events ~= "persist " ~ draft;
		},
		broadcast: (string payload) {
			auto update = jsonParse!DraftUpdatedMessage(payload);
			assert(update.rev == task.draftRev && update.text == task.draft);
			events ~= update.text.length ? "broadcast write" : "broadcast clear";
		},
		finishTaskWrite: (Client, WsMessage, string error) {
			assert(error is null);
			events ~= "receipt";
		},
	));

	void save(Client ws, string draft, string rawTrigger = null)
	{
		auto writeCount = logger.writes.length;
		events = [];
		sync.setDraft(ws, WsMessage(type: WsRequestType.set_draft, tid: task.tid,
			base_rev: Nullable!long(task.draftRev), content: JSONFragment(toJson(draft)), trigger: JSONFragment(rawTrigger)));
		assert(events == ["persist " ~ draft, "broadcast write", "receipt"]);
		assert(logger.writes.length == writeCount + 1);
	}

	sync.connectionOpened(sender, "b");
	assert(logger.connections == ["draft-connection event=open conn=1 build=b"]);
	save(unregistered, "seed");
	assert(logger.writes[$ - 1].endsWith(" conn=0 build=- trigger=-"));

	save(sender, "seed", `"blur"`);
	assert(logger.writes[$ - 1].endsWith(" conn=1 build=b trigger=blur"));
	import std.exception : assertThrown;
	const revision = task.draftRev;
	events = [];
	assertThrown(save(sender, "replacement", `{"source":"edit"}`));
	assertThrown(save(sender, "replacement", `"unknown"`));
	assert(events.length == 0 && task.draftRev == revision && task.draft == "seed");

	sync.connectionClosed(sender, "test complete", DisconnectType.requested);
	assert(logger.connections == [
		"draft-connection event=open conn=1 build=b",
		"draft-connection event=close conn=1 build=b type=requested reason=test complete",
	]);
	save(sender, "seed");
	assert(logger.writes[$ - 1].endsWith(" conn=0 build=- trigger=-"));
}
