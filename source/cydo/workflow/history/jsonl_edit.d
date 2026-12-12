module cydo.workflow.history.jsonl_edit;

/// Replace text content for editable user-facing messages in JSONL.
/// Supports both type:"user" message lines and queue-operation enqueue lines.
string replaceUserMessageContent(string line, string newContent)
{
	import std.json : parseJSON, JSONValue;
	import cydo.agent.queue_operation : isQueueOperationType;

	auto json = parseJSON(line);
	if ("type" in json && isQueueOperationType(json["type"].str))
	{
		if ("operation" in json && json["operation"].str == "enqueue")
			json["content"] = JSONValue(newContent);
	}
	else if ("message" in json)
		json["message"]["content"] = JSONValue(newContent);
	return json.toString();
}

/// Rewrite a Claude enqueue and the records that describe its absorption.
string replaceClaudeQueueMessageContent(string content, string target,
	string newContent, const bool[int] inactiveLines, string path = null)
{
	import std.array : appender, array;
	import std.format : format;
	import std.range : enumerate;

	import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, toJson;
	import cydo.agent.drivers.claude_history_user : claudeQueueObject, claudeQueueProbe, claudeQueueString;
	import cydo.agent.drivers.claude_queue : ClaudeQueueOutcomeKind, classifyClaudeQueueRecords;
	import cydo.foundation.text.jsonl : jsonlRows;

	auto classification = classifyClaudeQueueRecords(content, inactiveLines, path);
	foreach (enqueueLine, outcome; classification.outcomes)
	{
		if (target != format!"enqueue-%d"(enqueueLine))
			continue;

		auto lines = content.jsonlRows.array;
		auto newText = JSONFragment(toJson(newContent));
		auto enqueue = claudeQueueProbe!(JSONFragment[string])(lines[enqueueLine - 1], enqueueLine, "record");
		enqueue["content"] = newText;
		lines[enqueueLine - 1] = toJson(enqueue);
		if (outcome.kind == ClaudeQueueOutcomeKind.steering)
		{
			auto remove = lines[outcome.line - 1];
			// Legacy steering outcomes are anonymous dequeues with no text.
			auto row = claudeQueueProbe!(JSONFragment[string])(remove, outcome.line, "record");
			if (claudeQueueString(row.get("operation", JSONFragment.init), outcome.line, "operation") == "remove")
			{
				row["content"] = newText;
				lines[outcome.line - 1] = toJson(row);
			}
		}

		// The attachment carries the same command identity, regardless of
		// whether Claude wrote it before or after the corresponding remove.
		if (outcome.kind == ClaudeQueueOutcomeKind.steering && outcome.nativeUuid.length > 0)
		{
			@JSONPartial static struct Row { @JSONOptional JSONFragment type, attachment; }
			@JSONPartial static struct Attachment { @JSONOptional JSONFragment type, source_uuid; }
			foreach (index, ref line; lines)
			{
				auto lineNum = cast(int) index + 1;
				if (lineNum in inactiveLines || !line.length)
					continue;
				auto row = claudeQueueProbe!Row(line, lineNum, "record");
				if (claudeQueueString(row.type, lineNum, "type") != "attachment" || !row.attachment.json.length || row.attachment.json[0] == 'n')
					continue;
				auto attachment = claudeQueueObject!Attachment(row.attachment, lineNum, "attachment");
				if (claudeQueueString(attachment.type, lineNum, "attachment.type") == "queued_command"
					&& claudeQueueString(attachment.source_uuid, lineNum, "attachment.source_uuid") == outcome.nativeUuid)
				{
					auto record = claudeQueueProbe!(JSONFragment[string])(line, lineNum, "record");
					auto fields = claudeQueueProbe!(JSONFragment[string])(row.attachment.json, lineNum, "attachment");
					fields["prompt"] = newText;
					record["attachment"] = JSONFragment(toJson(fields));
					line = toJson(record);
				}
			}
		}
		// Splice the replacements into the original bytes. jsonlRows strips
		// terminators, so taking bytes between its slices also preserves CRLF
		// and an unterminated final row.
		auto rewritten = appender!string;
		size_t previousEnd;
		foreach (index, original; content.jsonlRows.enumerate)
		{
			if (original == lines[index])
				continue;
			auto start = cast(size_t) (original.ptr - content.ptr);
			rewritten.put(content[previousEnd .. start]);
			rewritten.put(lines[index]);
			previousEnd = start + original.length;
		}
		rewritten.put(content[previousEnd .. $]);
		return rewritten.data;
	}
	return null;
}

unittest
{
	import std.json : parseJSON;

	auto updated = parseJSON(replaceUserMessageContent(
		`{"type":"user","uuid":"u1","message":{"content":"a"}}`,
		"updated user message"));
	assert(updated["type"].str == "user");
	assert(updated["uuid"].str == "u1");
	assert(updated["message"]["content"].str == "updated user message");
}

unittest
{
	import std.json : parseJSON;

	foreach (queueType; ["queue-operation", `queue\/operation`])
	{
		auto updated = parseJSON(replaceUserMessageContent(
			`{"type":"` ~ queueType ~ `","operation":"enqueue","content":"steer"}`,
			"updated steering"));
		assert(updated["operation"].str == "enqueue");
		assert(updated["content"].str == "updated steering");
	}
}

@("Claude queue edits preserve physical row boundaries and unrelated bytes")
unittest
{
	import std.array : array;
	import std.json : parseJSON;
	import cydo.agent.drivers.claude_queue : ClaudeQueueOutcome, ClaudeQueueOutcomeKind, classifyClaudeQueueRecords;
	import cydo.foundation.text.jsonl : jsonlRows;

	enum before = ` {"type":"system","content":"before` ~ "\u0085" ~ `separator"}`;
	enum originalText = "steering\u2028text";
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"`
		~ originalText ~ `"}`;
	enum inactive = ` {"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-000000000011","prompt":"inactive"}}`;
	enum attachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-000000000011","prompt":"`
		~ originalText ~ `"}}`;
	enum remove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000011","content":"`
		~ originalText ~ `"}`;
	enum after = ` {"type":"system","content":"after` ~ "\u2029" ~ `separator"} `;
	enum history = before ~ "\r\n" ~ enqueue ~ "\n" ~ inactive ~ "\r\n"
		~ attachment ~ "\n" ~ remove ~ "\r\n" ~ after;
	const inactiveLines = [3: true];

	auto original = classifyClaudeQueueRecords(history, inactiveLines).outcomes;
	assert(original == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 5, "00000000-0000-4000-8000-000000000011")]);
	enum revised = "edited steering";
	auto rewritten = replaceClaudeQueueMessageContent(history, "enqueue-2", revised, inactiveLines);
	auto lines = rewritten.jsonlRows.array;
	assert(lines.length == 6);
	assert(parseJSON(lines[1])["content"].str == revised);
	assert(parseJSON(lines[3])["attachment"]["prompt"].str == revised);
	assert(parseJSON(lines[4])["content"].str == revised);
	assert(rewritten == before ~ "\r\n" ~ lines[1] ~ "\n" ~ inactive ~ "\r\n"
		~ lines[3] ~ "\n" ~ lines[4] ~ "\r\n" ~ after);
	assert(classifyClaudeQueueRecords(rewritten, inactiveLines).outcomes == original);
}

@("editing a replayed Claude steering prompt updates the remove and attachment")
unittest
{
	import std.array : array, join;
	import std.json : parseJSON;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.agent.drivers.claude_queue : ClaudeQueueOutcomeKind, classifyClaudeQueueRecords;

	// Trimmed from 330-steer-2-False-human, the capture used by the verifier.
	auto rows = [
		`{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"reply with text 1"}`,
		`{"type":"queue-operation","operation":"enqueue","content":"reply with text 2"}`,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":"reply with text 1","source_uuid":"00000000-0000-4000-8000-000000000001"}}`,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"reply with text 1","commandUuid":"00000000-0000-4000-8000-000000000001"}`,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"reply with text 2","commandUuid":"00000000-0000-4000-8000-000000000002"}`,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":"reply with text 2","source_uuid":"00000000-0000-4000-8000-000000000002"}}`,
	];
	enum edited = "edited steering from UI";
	auto history = replaceClaudeQueueMessageContent(rows.join("\n"), "enqueue-1", edited, null);
	auto updated = history.jsonlRows.array;
	assert(parseJSON(updated[0])["content"].str == edited);
	assert(parseJSON(updated[2])["attachment"]["prompt"].str == edited);
	assert(parseJSON(updated[3])["content"].str == edited);
	foreach (index; [1, 4, 5])
		assert(updated[index] == rows[index]);
	auto steering = classifyClaudeQueueRecords(history, null).outcomes[1];
	assert(steering.kind == ClaudeQueueOutcomeKind.steering && steering.line == 4
		&& steering.nativeUuid == "00000000-0000-4000-8000-000000000001");
}

@("editing a Claude merged prompt preserves its send identities")
unittest
{
	import std.json : parseJSON;

	auto updated = parseJSON(replaceUserMessageContent(
		`{"type":"user","uuid":"00000000-0000-4000-8000-000000000002","mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":{"role":"user","content":"reply with text 1\nreply with text 2"}}`,
		"edited merged prompt"));
	assert(updated["uuid"].str == "00000000-0000-4000-8000-000000000002");
	assert(updated["mergedSendUuids"].array.length == 1);
	assert(updated["mergedSendUuids"].array[0].str == "00000000-0000-4000-8000-000000000001");
	assert(updated["message"]["content"].str == "edited merged prompt");
}
