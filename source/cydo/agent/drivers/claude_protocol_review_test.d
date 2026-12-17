module cydo.agent.drivers.claude_protocol_review_test;

version (unittest):

import std.algorithm.searching : canFind, startsWith;
import std.file : readText;
import std.string : indexOf, join;
import std.typecons : Nullable;

import ae.utils.promise : Promise;

import cydo.agent.drivers.claude : ClaudeCodeSession, ClaudeInit, ClaudeResult,
	ClaudeTaskNotification, ClaudeTaskStarted, ClaudeTaskUpdated, RawStatus,
	claudeDroppedHistoryTypes, claudeDroppedLiveTypes, claudeDroppedSystemSubtypes,
	killAndAwaitExit, translateClaudeHistoryEvent;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt;
import cydo.foundation.json : JSONExtras, JSONName, JSONOptional, JSONPartial,
	getSerializedName, jsonParse;
import cydo.foundation.testing : externalTestsEnabled, requiredPin;
import cydo.protocol : TranslatedEvent;

private enum guide = "See docs/claude-cli-upgrades.md";
private enum reviewJson = import("claude-protocol-review.json");
private enum platforms = ["linux-x64", "linux-arm64"];

private struct Field
{
	@JSONName("class") string class_;
	string[] sources;
	string note;
}

private alias Fields = Field[string];

private struct Stdout
{
	@JSONName("class") string class_;
	string[] sources;
	string note;
	@JSONOptional Nullable!Fields fields;
}

private struct Control
{
	@JSONName("class") string class_;
	string[] sources;
	string direction;
	@JSONOptional string note;
	@JSONOptional Nullable!Fields request, response, echo;
}

private struct Manifest
{
	int schema;
	string claudeCode, agentSdk;
	string[string] binarySha256;
	Stdout[string] stdout;
	Fields[string] stdin;
	Field[string][string] controlEnvelope;
	Control[string] control;
	Field[string] journal;
}

private struct Operation
{
	string[] request, response;
}

private struct Inventory
{
	string claudeCode, agentSdk;
	string[string] binarySha256;
	string[][string] stdout;
	Operation[string] controls;
	string[][string] controlEnvelope;
}

private string[] serializedFields(Probes...)()
{
	string[] result;
	static foreach (Probe; Probes)
		static foreach (field; Probe.tupleof)
			static if (!is(typeof(field) == JSONExtras))
				result ~= getSerializedName!(Probe, __traits(identifier, field));
	return result;
}

private enum translatedFields = [
	"assistant": serializedFields!(ClaudeCodeSession.ClaudeAssistant)(),
	"user": serializedFields!(ClaudeCodeSession.LiveProbe, ClaudeCodeSession.ClaudeUser)(),
	"result/success": serializedFields!ClaudeResult(),
	"result/error_during_execution": serializedFields!ClaudeResult(),
	"result/error_max_budget_usd": serializedFields!ClaudeResult(),
	"result/error_max_structured_output_retries": serializedFields!ClaudeResult(),
	"result/error_max_turns": serializedFields!ClaudeResult(),
	"system/init": serializedFields!ClaudeInit(),
	"system/status": serializedFields!RawStatus(),
	"system/task_started": serializedFields!ClaudeTaskStarted(),
	"system/task_updated": serializedFields!ClaudeTaskUpdated(),
	"system/task_notification": serializedFields!ClaudeTaskNotification(),
];

private string[] checkIdentity(Manifest manifest, Inventory inventory)
{
	string[] problems;
	if (manifest.claudeCode != inventory.claudeCode)
		problems ~= "claudeCode " ~ manifest.claudeCode ~ " differs from SDK " ~ inventory.claudeCode;
	if (manifest.agentSdk != inventory.agentSdk)
		problems ~= "agentSdk " ~ manifest.agentSdk ~ " differs from SDK " ~ inventory.agentSdk;
	foreach (platform; platforms)
	{
		auto reviewed = manifest.binarySha256.get(platform, null);
		auto declared = inventory.binarySha256.get(platform, null);
		if (!reviewed.length || !declared.length || reviewed != declared)
			problems ~= platform ~ " reviewed SHA-256 " ~ reviewed ~ " differs from SDK SHA-256 " ~ declared;
	}
	foreach (platform; manifest.binarySha256.keys)
		if (!platforms.canFind(platform))
			problems ~= "unexpected binarySha256 platform " ~ platform;
	return problems;
}

private string[] checkVocabulary(Manifest manifest)
{
	string[] problems;
	if (manifest.schema != 1)
		problems ~= "unsupported manifest schema";
	void common(T)(string name, T entry, bool needsNote = true)
	{
		if (needsNote && !entry.note.length)
			problems ~= name ~ " requires a note";
		if (!entry.sources.length)
			problems ~= name ~ " requires sources";
		foreach (source; entry.sources)
			if (!["sdk", "observed", "layout", "source-330"].canFind(source))
				problems ~= name ~ " has invalid source " ~ source;
	}
	void fieldMap(string name, Field[string] fields)
	{
		foreach (key, entry; fields)
		{
			common(name ~ "." ~ key, entry);
			if (entry.class_ != "read" && entry.class_ != "ignored")
				problems ~= name ~ "." ~ key ~ " has invalid field class " ~ entry.class_;
		}
	}
	foreach (name, fields; manifest.stdin)
	{
		fieldMap("stdin " ~ name, fields);
		foreach (key, field; fields)
			if (field.sources.canFind("sdk"))
				problems ~= "stdin " ~ name ~ "." ~ key ~ " has unsupported sdk provenance";
	}
	foreach (name, entry; manifest.stdout)
	{
		common(name, entry);
		if (!["translated", "partial", "ignored"].canFind(entry.class_))
			problems ~= name ~ " has invalid stdout class " ~ entry.class_;
		if ((entry.class_ == "partial") == entry.fields.isNull)
			problems ~= name ~ " requires fields only for partial kinds";
		if (!entry.fields.isNull)
			fieldMap(name, entry.fields.get);
	}
	foreach (name, entry; manifest.control)
	{
		common(name, entry, entry.class_ != "unused");
		if (!["sent", "handled", "unused"].canFind(entry.class_))
			problems ~= name ~ " has invalid control class " ~ entry.class_;
		if (!["host_to_cli", "cli_to_host", "both"].canFind(entry.direction)
			|| (entry.class_ == "sent" && entry.direction != "host_to_cli")
			|| (entry.class_ == "handled" && entry.direction != "cli_to_host"))
			problems ~= name ~ " has invalid direction " ~ entry.direction ~ " for " ~ entry.class_;
		if ((entry.class_ == "sent") == entry.response.isNull
			|| (entry.class_ == "handled") == entry.request.isNull)
			problems ~= name ~ " requires response only for sent and request only for handled controls";
		if (!entry.response.isNull)
			fieldMap(name ~ " response", entry.response.get);
		if (!entry.echo.isNull)
		{
			if (entry.class_ != "handled")
				problems ~= name ~ " allows echoed replies only for handled controls";
			fieldMap(name ~ " echoed response", entry.echo.get);
			foreach (key, field; entry.echo.get)
				if (field.sources.canFind("sdk"))
					problems ~= name ~ " echoed response." ~ key ~ " has unsupported sdk provenance";
		}
		if (!entry.request.isNull)
			fieldMap(name ~ " request", entry.request.get);
	}
	foreach (name, fields; manifest.controlEnvelope)
	{
		if (name != "success" && name != "error")
			problems ~= "invalid control envelope " ~ name;
		fieldMap("control envelope " ~ name, fields);
	}
	foreach (name, entry; manifest.journal)
	{
		common(name, entry);
		if (entry.class_ != "translated" && entry.class_ != "ignored")
			problems ~= name ~ " has invalid journal class " ~ entry.class_;
		if (entry.sources.canFind("sdk"))
			problems ~= "stale sdk source for journal " ~ name;
	}
	return problems;
}

private string[] checkSdk(Manifest manifest, Inventory inventory)
{
	string[] problems;
	void coverage(T)(string path, T[string] reviewed, string[] declared)
	{
		foreach (name; declared)
		{
			auto entry = name in reviewed;
			if (entry is null || !entry.sources.canFind("sdk"))
				problems ~= "missing sdk entry for " ~ path ~ name;
		}
		foreach (name, entry; reviewed)
			if (entry.sources.canFind("sdk") && !declared.canFind(name))
				problems ~= "stale sdk source for " ~ path ~ name;
	}

	coverage("stdout ", manifest.stdout, inventory.stdout.keys);
	coverage("control ", manifest.control, inventory.controls.keys);
	foreach (name, entry; manifest.stdout)
		if (!entry.fields.isNull)
			coverage(name ~ ".", entry.fields.get, inventory.stdout.get(name, null));
	foreach (name, entry; manifest.control)
	{
		auto operation = inventory.controls.get(name, Operation.init);
		if (!entry.request.isNull)
			coverage(name ~ " request.", entry.request.get, operation.request);
		if (!entry.response.isNull)
			coverage(name ~ " response.", entry.response.get, operation.response);
	}
	foreach (name; ["success", "error"])
		coverage("control envelope " ~ name ~ ".", manifest.controlEnvelope.get(name, null),
			inventory.controlEnvelope[name]);
	return problems;
}

private string[] checkTranslated(Manifest manifest, Inventory inventory)
{
	string[] problems;
	foreach (name, entry; manifest.stdout)
		if (entry.class_ == "translated" && name !in translatedFields)
			problems ~= "translated kind lacks a D field table: " ~ name;
	foreach (name, serialized; translatedFields)
	{
		auto entry = name in manifest.stdout;
		if (entry is null || entry.class_ != "translated")
			problems ~= "D field table kind must be translated: " ~ name;
		foreach (field; inventory.stdout.get(name, null))
			if (!serialized.canFind(field))
				problems ~= "unclassified D field " ~ name ~ "." ~ field;
	}
	return problems;
}

private string[] checkSanity(Inventory inventory)
{
	string[] problems;
	if (inventory.stdout.length < 40)
		problems ~= "SDK inventory has fewer than 40 stdout kinds";
	if (inventory.controls.length < 30)
		problems ~= "SDK inventory has fewer than 30 control subtypes";
	return problems;
}

private string[] checkDrops(Manifest manifest)
{
	string[] problems;
	foreach (kind, entry; manifest.stdout)
	{
		auto dropped = kind.startsWith("system/")
			? claudeDroppedSystemSubtypes.canFind(kind["system/".length .. $])
			: claudeDroppedLiveTypes.canFind(kind);
		if ((entry.class_ == "ignored") != dropped)
			problems ~= "stdout " ~ kind ~ " disagrees with the driver drop table";
	}
	foreach (row, entry; manifest.journal)
		if ((entry.class_ == "ignored") != claudeDroppedHistoryTypes.canFind(row))
			problems ~= "history " ~ row ~ " disagrees with the driver drop table";
	return problems;
}

private string[] checkDispatch(Manifest manifest)
{
	@JSONPartial static struct EventProbe
	{
		string type;
		@JSONOptional string reason;
	}

	ClaudeCodeSession.rewindSupportByVersion_["event-coverage-fixture"] = false;
	scope(exit) ClaudeCodeSession.rewindSupportByVersion_.remove("event-coverage-fixture");
	string[] missing;
	string eventLine(string type, string subtype)
	{
		// init and background_tasks_changed have live side effects that
		// require these fields even when checking classification alone.
		switch (type)
		{
			case "control_request":
				return `{"type":"control_request","request_id":"fixture","request":{"subtype":"can_use_tool",`
					~ `"tool_name":"Bash","tool_use_id":"toolu_fixture","input":{}}}`;
			case "control_cancel_request":
				return `{"type":"control_cancel_request","request_id":"fixture"}`;
			case "control_response":
				return `{"type":"control_response","response":{"subtype":"success","request_id":"fixture","response":{}}}`;
			case "stream_event":
				return `{"type":"stream_event","event":{"type":"message_stop"}}`;
			case "user":
				return `{"type":"user","message":{"role":"user","content":"Fixture user"}}`;
			case "result":
				return `{"type":"result","subtype":"` ~ subtype ~ `","is_error":false}`;
			case "command_lifecycle":
				return `{"type":"command_lifecycle","command_uuid":"fixture","state":"started"}`;
			case "rate_limit_event":
				return `{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}`;
			case "assistant":
				return `{"type":"assistant","message":{"id":"msg_fixture","model":"claude-opus-5-5",`
					~ `"content":[{"type":"text","text":"Fixture reply"}]}}`;
			case "queue-operation":
				return `{"type":"queue-operation","operation":"enqueue","content":"Fixture user"}`;
			case "agent_metadata":
				return `{"type":"agent_metadata","agentType":"general-purpose","toolUseId":"toolu_fixture"}`;
			case "last-prompt":
				return `{"type":"last-prompt","rewound":true,"leafUuid":"fixture-row","sessionId":"fixture"}`;
			case "attachment":
				return `{"type":"attachment","attachment":{"type":"hook_cancelled","hookName":"Fixture","hookEvent":"PreToolUse"}}`;
			case "transcript_mirror":
				return `{"type":"transcript_mirror","filePath":"/project/00000000-0000-4000-8000-000000000001.jsonl",`
					~ `"entries":[{"type":"user","uuid":"fixture-row"}]}`;
			case "system":
				switch (subtype)
				{
					case "init":
						return `{"type":"system","subtype":"init","session_id":"00000000-0000-4000-8000-000000000001",`
							~ `"cwd":"/project","model":"claude-opus-5-5","claude_code_version":"event-coverage-fixture"}`;
					case "api_retry":
						return `{"type":"system","subtype":"api_retry","attempt":1,"max_retries":2,"error":"overloaded"}`;
					case "model_fallback":
					case "model_consent_fallback":
					case "model_refusal_fallback":
					case "model_refusal_no_fallback":
						return `{"type":"system","subtype":"` ~ subtype
							~ `","fallback_model":"claude-sonnet-5-5","content":"Fixture notice"}`;
					case "background_tasks_changed":
						return `{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"task-fixture","description":"Fixture"}]}`;
					case "permission_denied":
						return `{"type":"system","subtype":"permission_denied","tool_use_id":"toolu_fixture","decision_reason_type":"rule"}`;
					case "stop_hook_summary":
						return `{"type":"system","subtype":"stop_hook_summary","hookInfos":[]}`;
					case "task_started":
						return `{"type":"system","subtype":"task_started","task_id":"task-fixture","description":"Fixture"}`;
					case "task_updated":
						return `{"type":"system","subtype":"task_updated","task_id":"task-fixture","patch":{}}`;
					case "task_notification":
						return `{"type":"system","subtype":"task_notification","task_id":"task-fixture","status":"completed"}`;
					case "informational":
						return `{"type":"system","subtype":"informational","level":"info","content":"Fixture notice",`
							~ `"tag":"fixture","uuid":"00000000-0000-4000-8000-000000000001","session_id":"fixture"}`;
					case "hook_response":
						return `{"type":"system","subtype":"hook_response","hook_id":"fixture","hook_name":"SessionStart:startup",`
							~ `"hook_event":"SessionStart","output":"","stdout":"","stderr":"","outcome":"error","exit_code":1,`
							~ `"uuid":"00000000-0000-4000-8000-000000000001","session_id":"fixture"}`;
					case "local_command":
						return `{"type":"system","subtype":"local_command","content":"<local-command-stdout>Fixture output</local-command-stdout>"}`;
					case "local_command_output":
						return `{"type":"system","subtype":"local_command_output","content":"Fixture output",`
							~ `"uuid":"00000000-0000-4000-8000-000000000001","session_id":"fixture"}`;
					default:
						break;
				}
				break;
			default:
				break;
		}
		return `{"type":"` ~ type ~ `","subtype":"` ~ subtype
			~ `","session_id":"fixture","claude_code_version":"event-coverage-fixture","tasks":[]}`;
	}

	void checkOutput(string label, TranslatedEvent output)
	{
		auto event = jsonParse!EventProbe(output.translated);
		if (event.type == "agent/unrecognized")
			missing ~= label ~ ": " ~ event.reason;
	}

	void checkStdout(string kind, string type, string subtype, bool ignored)
	{
		auto session = new ClaudeCodeSession("true");
		session.requireValidLiveProbe = true;
		scope(exit) killAndAwaitExit(session);
		session.onToolPermissionRequest = (PermissionPrompt req, PermissionEscalation escalation) => new Promise!string;

		size_t mirroredRows;
		session.onTranscriptRows = (const(string)[] rows) { mirroredRows += rows.length; };
		if (kind != "system/init")
			session.translateLiveLine(eventLine("system", "init"));
		auto label = "stdout " ~ kind;
		bool withdrawn;
		session.onToolPermissionRequestWithdrawn = (string id) { withdrawn = id == "toolu_fixture"; };
		bool projected;
		session.onOutput = (TranslatedEvent output) {
			projected = true;
			checkOutput(label, output);
		};
		try
		{
			if (type == "control_cancel_request")
				session.translateLiveLine(eventLine("control_request", ""));
			if (type == "stream_event")
				session.translateLiveLine(`{"type":"stream_event","event":{"type":"message_start","message":{"id":"fixture"}}}`);
			projected = false;
			session.translateLiveLine(eventLine(type, subtype));
			if (ignored && projected)
				missing ~= label ~ ": ignored kind produced output";
			if (type == "control_cancel_request" && !withdrawn)
				missing ~= label ~ ": fixture permission was not withdrawn";
			if (type == "transcript_mirror" && mirroredRows != 1)
				missing ~= label ~ ": fixture journal row was not delivered";
			if (kind == "system/background_tasks_changed" && session.backgroundWork.length != 1)
				missing ~= label ~ ": fixture background task was not tracked";
			if (kind == "system/hook_response" && !projected)
				missing ~= label ~ ": fixture hook failure was not projected";
		}
		catch (Exception error)
			missing ~= label ~ ": " ~ error.msg;
	}

	void checkHistory(string type, string subtype, bool ignored)
	{
		auto label = "history " ~ type;
		try
		{
			auto outputs = translateClaudeHistoryEvent(eventLine(type, subtype));
			if (ignored && outputs.length)
				missing ~= label ~ ": ignored kind produced output";
			foreach (output; outputs)
				checkOutput(label, output);
			if (type == "attachment" && !outputs.length)
				missing ~= label ~ ": fixture hook attachment was not projected";
		}
		catch (Exception error)
			missing ~= label ~ ": " ~ error.msg;
	}

	foreach (kind, entry; manifest.stdout)
	{
		auto slash = kind.indexOf('/');
		if (kind.startsWith("system/", "result/"))
			checkStdout(kind, kind[0 .. slash], kind[slash + 1 .. $], entry.class_ == "ignored");
		else
			checkStdout(kind, kind, "", entry.class_ == "ignored");
	}
	foreach (row, entry; manifest.journal)
		checkHistory(row, row == "system" ? "compact_boundary" : "", entry.class_ == "ignored");
	return missing;
}

@("Claude review manifest covers driver dispatch")
unittest
{
	auto manifest = jsonParse!Manifest(reviewJson);
	auto problems = checkVocabulary(manifest) ~ checkDrops(manifest) ~ checkDispatch(manifest);
	assert(problems.length == 0, problems.join("\n") ~ "\n" ~ guide);

	Manifest invalid;
	invalid.stdout["cydo-test-unknown"] = Stdout("translated", ["observed"], "Synthetic unknown kind");
	assert(checkDispatch(invalid) == ["stdout cydo-test-unknown: unknown event type: cydo-test-unknown"]);
	invalid.stdout.remove("cydo-test-unknown");
	invalid.stdout["system/cydo-test-unknown"] = Stdout("translated", ["observed"], "Synthetic unknown subtype");
	assert(checkDispatch(invalid) == ["stdout system/cydo-test-unknown: unknown system subtype: cydo-test-unknown"]);
}

@("Claude review probes ignored stdout kinds")
unittest
{
	Manifest manifest;
	manifest.stdout["system/api_retry"] = Stdout("ignored", ["observed"], "Synthetic consumed kind");
	assert(checkDispatch(manifest) == ["stdout system/api_retry: ignored kind produced output"]);
}

@("Claude review probes ignored history rows")
unittest
{
	Manifest manifest;
	manifest.journal["user"] = Field("ignored", ["observed"], "Synthetic consumed row");
	assert(checkDispatch(manifest) == ["history user: ignored kind produced output"]);
}

@("Claude review accepts an ignored heartbeat")
unittest
{
	Manifest manifest;
	manifest.stdout["keep_alive"] = Stdout("ignored", ["sdk"], "Heartbeat");
	assert(checkDispatch(manifest).length == 0);
}

@("Claude review rejects SDK provenance for stdin fields")
unittest
{
	Manifest manifest = Manifest(schema: 1);
	manifest.stdin["user"] = ["type": Field("read", ["sdk"], "Synthetic stdin field")];
	assert(checkVocabulary(manifest) == ["stdin user.type has unsupported sdk provenance"]);
}

@("Claude review agrees with driver drop tables for inventoried kinds")
unittest
{
	Manifest manifest;
	// Uninventoried driver drops are permitted.
	assert(checkDrops(manifest).length == 0);

	manifest.stdout["stream_event"] = Stdout("ignored", ["observed"], "Synthetic consumed kind");
	assert(checkDrops(manifest) == ["stdout stream_event disagrees with the driver drop table"]);
	manifest.stdout.remove("stream_event");
	manifest.stdout["keep_alive"] = Stdout("translated", ["sdk"], "Synthetic dropped kind");
	assert(checkDrops(manifest) == ["stdout keep_alive disagrees with the driver drop table"]);
	manifest.stdout.remove("keep_alive");
	manifest.stdout["system/hook_started"] = Stdout("translated", ["sdk"], "Synthetic dropped subtype");
	assert(checkDrops(manifest) == ["stdout system/hook_started disagrees with the driver drop table"]);
	manifest.stdout.remove("system/hook_started");

	manifest.journal["last-prompt"] = Field("ignored", ["observed"], "Synthetic consumed row");
	assert(checkDrops(manifest) == ["history last-prompt disagrees with the driver drop table"]);
	manifest.journal.remove("last-prompt");
	manifest.journal["tools-used"] = Field("translated", ["observed"], "Synthetic dropped row");
	assert(checkDrops(manifest) == ["history tools-used disagrees with the driver drop table"]);
}

@("Claude review manifest covers the pinned binary and Agent SDK declarations")
unittest
{
	if (!externalTestsEnabled("Claude protocol review"))
		return;
	auto manifest = jsonParse!Manifest(reviewJson);
	auto inventory = jsonParse!Inventory(readText(requiredPin("CYDO_TEST_CLAUDE_SDK_INVENTORY")));
	auto problems = checkIdentity(manifest, inventory) ~ checkSdk(manifest, inventory)
		~ checkTranslated(manifest, inventory) ~ checkSanity(inventory);
	assert(problems.length == 0, problems.join("\n") ~ "\n" ~ guide);
}

@("Claude review rejects stale identities and missing platforms")
unittest
{
	auto manifest = Manifest(claudeCode: "2.1.1", agentSdk: "0.3.1",
		binarySha256: ["linux-x64": "x64", "linux-arm64": "arm64"]);
	auto inventory = Inventory(claudeCode: "2.1.1", agentSdk: "0.3.1",
		binarySha256: ["linux-x64": "x64", "linux-arm64": "arm64"]);
	assert(checkIdentity(manifest, inventory).length == 0);
	manifest.binarySha256["linux-x64"] = "stale";
	assert(checkIdentity(manifest, inventory) == ["linux-x64 reviewed SHA-256 stale differs from SDK SHA-256 x64"]);
	manifest.binarySha256["linux-x64"] = "x64";
	manifest.binarySha256.remove("linux-arm64");
	assert(checkIdentity(manifest, inventory) == ["linux-arm64 reviewed SHA-256  differs from SDK SHA-256 arm64"]);
	manifest.binarySha256["linux-arm64"] = "arm64";
	manifest.agentSdk = "0.3.2";
	assert(checkIdentity(manifest, inventory) == ["agentSdk 0.3.2 differs from SDK 0.3.1"]);
}

@("Claude review checks SDK declaration coverage in both directions")
unittest
{
	auto inventory = Inventory(
		stdout: ["stream_event": ["event"]],
		controls: ["initialize": Operation(["subtype"], ["commands"])],
		controlEnvelope: ["success": ["response"], "error": ["error"]]);
	auto field = Field("read", ["sdk"], "Synthetic declaration");
	auto manifest = Manifest(
		stdout: ["stream_event": Stdout("partial", ["sdk"], "Streaming event",
			Nullable!Fields(["event": field]))],
		control: ["initialize": Control("sent", ["sdk"], "host_to_cli", "Initial handshake",
			Nullable!Fields.init, Nullable!Fields(["commands": field]))],
		controlEnvelope: ["success": ["response": field], "error": ["error": field]]);
	assert(checkSdk(manifest, inventory).length == 0);

	manifest.stdout["stream_event"].fields.get.remove("event");
	assert(checkSdk(manifest, inventory) == ["missing sdk entry for stream_event.event"]);
	manifest.stdout["stream_event"].fields.get["event"] = field;
	manifest.control["initialize"].response.get.remove("commands");
	assert(checkSdk(manifest, inventory) == ["missing sdk entry for initialize response.commands"]);
	manifest.control["initialize"].response.get["commands"] = field;

	inventory.stdout["other"] = ["type"];
	assert(checkSdk(manifest, inventory) == ["missing sdk entry for stdout other"]);
	inventory.stdout.remove("other");
	manifest.stdout["obsolete"] = Stdout("ignored", ["sdk"], "Stale declaration");
	assert(checkSdk(manifest, inventory) == ["stale sdk source for stdout obsolete"]);
}

@("Claude review reflects translated D kinds and fields")
unittest
{
	Manifest manifest;
	foreach (name; translatedFields.keys)
		manifest.stdout[name] = Stdout("translated", ["sdk"], "Full translator");
	auto inventory = Inventory(stdout: ["result/success": ["result"]]);
	assert(checkTranslated(manifest, inventory).length == 0);
	inventory.stdout["result/success"] ~= "new_field";
	assert(checkTranslated(manifest, inventory) == ["unclassified D field result/success.new_field"]);
	inventory.stdout["result/success"] = ["result"];
	manifest.stdout["result/success"].class_ = "ignored";
	assert(checkTranslated(manifest, inventory) == ["D field table kind must be translated: result/success"]);
}

@("Claude review enforces the closed manifest vocabulary")
unittest
{
	auto manifest = Manifest(
		schema: 1,
		stdout: ["keep_alive": Stdout("ignored", ["sdk"], "Heartbeat")],
		control: ["mcp_message": Control("unused", ["sdk"], "both")]);
	assert(checkVocabulary(manifest).length == 0);

	manifest.stdout["keep_alive"].class_ = "unknown";
	assert(checkVocabulary(manifest) == ["keep_alive has invalid stdout class unknown"]);
	manifest.stdout["keep_alive"].class_ = "ignored";
	manifest.stdout["keep_alive"].sources = ["unknown"];
	assert(checkVocabulary(manifest) == ["keep_alive has invalid source unknown"]);
	manifest.stdout["keep_alive"].sources = ["sdk"];
	manifest.stdout["keep_alive"].note = "";
	assert(checkVocabulary(manifest) == ["keep_alive requires a note"]);
	manifest.stdout["keep_alive"].note = "Heartbeat";
	manifest.stdout["keep_alive"].fields = Nullable!Fields(Fields.init);
	assert(checkVocabulary(manifest) == ["keep_alive requires fields only for partial kinds"]);
	manifest.stdout["keep_alive"].fields.nullify();

	manifest.control["mcp_message"].direction = "unknown";
	assert(checkVocabulary(manifest) == ["mcp_message has invalid direction unknown for unused"]);
	manifest.control["mcp_message"] = Control("sent", ["sdk"], "both", "Synthetic sender",
		Nullable!Fields.init, Nullable!Fields(Fields.init));
	assert(checkVocabulary(manifest) == ["mcp_message has invalid direction both for sent"]);
	manifest.control["mcp_message"] = Control("handled", ["sdk"], "both", "Synthetic handler",
		Nullable!Fields(Fields.init));
	assert(checkVocabulary(manifest) == ["mcp_message has invalid direction both for handled"]);
}

@("Claude review rejects implausibly incomplete SDK inventories")
unittest
{
	Inventory inventory;
	assert(checkSanity(inventory).length == 2);
	foreach (i; 0 .. 40)
		inventory.stdout["sample" ~ cast(char)('A' + i)] = ["type"];
	foreach (i; 0 .. 30)
		inventory.controls["sample" ~ cast(char)('A' + i)] = Operation.init;
	assert(checkSanity(inventory).length == 0);
}
