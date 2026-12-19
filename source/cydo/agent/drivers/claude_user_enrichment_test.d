module cydo.agent.drivers.claude_user_enrichment_test;

version (unittest):

import std.algorithm : canFind;
import std.exception : collectException;
import std.string : splitLines;

import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, killAndAwaitExit;
import cydo.agent.drivers.claude_history_user : ClaudeHistoryError, mergePersistedUserMessage;
import cydo.agent.drivers.claude_transcript_fixtures : malformedToolRetryLive, manualCompactionLive, refusalRetryLive;
import cydo.foundation.json : JSONFragment, JSONPartial, jsonParse, toJson;
import cydo.protocol : ContentBlock, CydoMeta, HistoryBoundary, HistoryBoundaryKind,
	ItemStartedEvent, LocalCommandRecovery, LocalCommandRecoveryRole, TranslatedEvent, translatedEventHead;

private auto persisted(string row)
{
	auto probe = ClaudeCodeAgent.parseHistoryRow(row);
	return ClaudeCodeAgent.persistedUserMessage(row, probe);
}

@("Claude manual compaction enriches only the translated summary")
unittest
{
	@JSONPartial static struct Mirror { JSONFragment[] entries; }
	auto lines = manualCompactionLive.splitLines;
	auto rows = jsonParse!Mirror(lines[4]).entries;
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	string[] users;
	session.onOutput = (TranslatedEvent event) {
		auto head = translatedEventHead(event.translated);
		if (head.type == "item/started" && head.item_type == "user_message")
			users ~= event.translated;
	};
	foreach (i, rowIndex; [1, 4, 3])
	{
		users = null;
		session.translateLiveLine(lines[i + 1]);
		auto row = persisted(rows[rowIndex].json.idup);
		if (i == 1) // Compacted is translated as command output.
		{
			assert(users.length == 0 && row.isNull);
			continue;
		}
		assert(users.length == 1 && !row.isNull);
		auto merged = mergePersistedUserMessage(users[0], row.get);
		if (i == 2)
		{
			assert(merged is null);
			continue;
		}
		auto live = jsonParse!ItemStartedEvent(users[0]);
		auto result = jsonParse!ItemStartedEvent(merged);
		assert(!live.isCompactSummary && result.isCompactSummary && result.is_synthetic);
		assert(result.uuid == live.uuid && result.item_id == live.item_id);
		assert(toJson(result.content) == toJson(live.content));
	}
}

private ItemStartedEvent user()
{
	return ItemStartedEvent(item_id: "cc-user-msg", item_type: "user_message", uuid: "prompt",
		content: [ContentBlock("text", "Hello")]);
}

private void rejects(ItemStartedEvent live, ItemStartedEvent disk, string field)
{
	auto error = collectException!ClaudeHistoryError(mergePersistedUserMessage(toJson(live), toJson(disk)));
	assert(error !is null && error.msg.canFind(live.uuid) && error.field == field, field);
}

@("Claude user enrichment rejects a mismatch in each identity field")
unittest
{
	auto live = user();
	static foreach (pair; [
		["type", `"item/completed"`], ["item_id", `"changed"`], ["item_type", `"text"`],
		["name", `"Read"`], ["tool_server", `"server"`], ["tool_source", `"mcp"`],
		["input", `JSONFragment("{}")`], ["text", `"changed"`],
		["content", `live.content ~ [ContentBlock(type: "image", data: "AA==", media_type: "image/png")]`],
		["meta_kinds", `["other"]`], ["uuid", `"other"`], ["parent_tool_use_id", `"tool"`],
		["is_sidechain", "true"], ["native_origin", `"peer"`],
		["local_command_recovery", `LocalCommandRecovery(LocalCommandRecoveryRole.output, "compact")`],
	])
	{{
		auto disk = live;
		mixin("disk." ~ pair[0] ~ " = " ~ pair[1] ~ ";");
		rejects(live, disk, pair[0]);
	}}
}

@("Claude user enrichment keeps projected retry and refusal notices synthetic")
unittest
{
	foreach (fixture; [malformedToolRetryLive, refusalRetryLive])
	{
		auto lines = fixture.splitLines;
		auto session = new ClaudeCodeSession("true");
		scope(exit) killAndAwaitExit(session);
		string[] users;
		size_t retractions;
		session.onOutput = (TranslatedEvent event) {
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started" && head.item_type == "user_message")
				users ~= event.translated;
			if (head.type == "turn/retracted")
				retractions++;
		};
		session.translateLiveLine(lines[0]);
		assert(users.length == 1);
		if (fixture == malformedToolRetryLive)
			assert(retractions == 1);
		auto row = persisted(lines[1]);
		assert(!row.isNull);
		auto live = jsonParse!ItemStartedEvent(users[0]);
		auto disk = jsonParse!ItemStartedEvent(row.get);
		assert(live.is_synthetic && !live.is_meta && disk.is_meta && !disk.is_synthetic);
		assert(mergePersistedUserMessage(users[0], row.get) is null);
	}
}

@("Claude user enrichment rejects unexplained meta differences")
unittest
{
	auto live = user();
	auto disk = live;
	disk.is_meta = true;
	rejects(live, disk, "is_meta");
	rejects(disk, live, "is_meta");
	live.is_synthetic = true;
	assert(mergePersistedUserMessage(toJson(live), toJson(disk)) is null);
}

@("Claude user enrichment rejects contradictory flags and persisted annotations")
unittest
{
	auto live = user();
	static foreach (field; ["is_replay", "is_steering", "is_synthetic", "pending", "native_uuid_ambiguous"])
	{{
		auto disk = live;
		__traits(getMember, disk, field) = true;
		rejects(live, disk, field);
	}}
	auto disk = live;
	live.isCompactSummary = true;
	rejects(live, disk, "isCompactSummary");
}

@("Claude user enrichment retains live CyDo annotations")
unittest
{
	auto disk = user();
	auto live = disk;
	live.correlation_id = "correlation";
	live.browser_nonce = "browser";
	live.meta = [CydoMeta("label"), CydoMeta("second label")];
	live.history_boundary = HistoryBoundary("anchor", HistoryBoundaryKind.user);
	live.native_uuid_ambiguous = true;
	disk.isCompactSummary = true;
	auto enriched = jsonParse!ItemStartedEvent(mergePersistedUserMessage(toJson(live), toJson(disk)));
	live.isCompactSummary = true;
	assert(toJson(enriched) == toJson(live));
}

@("Claude persisted user translation returns only displayable user items")
unittest
{
	enum blocks = `{"type":"user","uuid":"prompt","message":{"role":"user","content":[`
		~ `{"type":"tool_result","tool_use_id":"tool","content":"ok"}`;
	assert(persisted(blocks ~ "]}}").isNull);
	assert(persisted(`{"type":"user","isMeta":true,"message":{"content":"<local-command-caveat>local output</local-command-caveat>"}}`).isNull);
	assert(persisted(`{"type":"user","message":{"content":"<command-name>/model</command-name><command-args></command-args>"}}`).isNull);
	auto mixed = jsonParse!ItemStartedEvent(persisted(blocks ~ `,{"type":"text","text":"Follow up"}]}}`).get);
	assert(mixed.uuid == "prompt" && mixed.content.length == 1 && mixed.content[0].text == "Follow up");
}
