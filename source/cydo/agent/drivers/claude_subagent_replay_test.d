module cydo.agent.drivers.claude_subagent_replay_test;

version (unittest)
{
	import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
	import cydo.agent.contract : HistoryReplay, HistoryTarget;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.protocol : ItemCompletedEvent, ItemResultEvent, ItemStartedEvent,
		TaskResourceKind, TranslatedEvent, TurnStopEvent, extractContentText;

	@JSONPartial private struct EventType
	{
		string type;
	}

	private HistoryReplay subagentReplay(ClaudeCodeAgent agent, string id)
	{
		return agent.createHistoryReplay(HistoryTarget(TaskResourceKind.claude_subagent, id));
	}

	private TranslatedEvent[] replayDisk(HistoryReplay replay, string content)
	{
		TranslatedEvent[] events;
		int lineNumber;
		foreach (row; content.jsonlRows)
			events ~= replay.translateHistoryLine(row, ++lineNumber);
		return events ~ replay.finishHistoryReplay();
	}

	private enum coordinatorMessage = "The coordinator sent a message while you were working:\n"
		~ "continue-marker\n\nAddress this before completing your current task.";
}

@("Claude subagent disk captures replay as root conversations")
unittest
{
	import std.conv : to;

	void check(string fixture)(string id, string[] expected)
	{
		enum content = import("claude-virtual/" ~ fixture ~ ".jsonl");
		auto agent = new ClaudeCodeAgent;
		auto target = HistoryTarget(TaskResourceKind.claude_subagent, id);
		assert(agent.inactiveHistoryLines(content, null, target).length == 0, fixture);
		auto events = replayDisk(agent.createHistoryReplay(target), content);

		string[] conversation;
		string[string] tools;
		foreach (ref event; events)
			switch (jsonParse!EventType(event.translated).type)
			{
				case "item/started":
					auto item = jsonParse!ItemStartedEvent(event.translated);
					assert(!item.is_sidechain && item.parent_tool_use_id is null, fixture);
					if (item.item_type == "user_message")
						conversation ~= "user: " ~ (item.content.length
							? extractContentText(item.content) : item.text);
					else if (item.item_type == "tool_use")
					{
						tools[item.item_id] = item.name;
						conversation ~= "call: " ~ item.name;
					}
					break;
				case "item/completed":
					auto item = jsonParse!ItemCompletedEvent(event.translated);
					if (item.text.length)
						conversation ~= "assistant: " ~ item.text;
					break;
				case "item/result":
					auto result = jsonParse!ItemResultEvent(event.translated);
					assert(!result.is_error, fixture);
					conversation ~= "result: " ~ tools[result.item_id];
					break;
				case "turn/stop":
					auto stop = jsonParse!TurnStopEvent(event.translated);
					assert(!stop.is_sidechain && stop.parent_tool_use_id is null, fixture);
					conversation ~= "stop";
					break;
				default:
					assert(0, fixture ~ ": " ~ event.translated);
			}
		assert(conversation == expected, fixture ~ ": " ~ conversation.to!string);
	}

	check!"bash"("afaa7ab59854c8f71",
		["user: run command echo hello", "call: Bash", "result: Bash", "stop", "assistant: Done.", "stop"]);
	check!"nested-parent"("aa16c6e389830d865",
		["user: spawn task reply with \"nested-done\"", "call: Task", "result: Task", "stop",
			"assistant: Done.", "stop"]);
	check!"nested-child"("af7d5bd0d343db74f",
		["user: reply with \"nested-done\"", "assistant: nested-done", "stop"]);
	check!"revived"("aed2b82bd39699839",
		["user: run command echo hello", "call: Bash", "result: Bash", "stop", "assistant: Done.", "stop",
			"user: " ~ coordinatorMessage, "assistant: " ~ coordinatorMessage, "stop"]);
	check!"steered"("a568ac5be151401a4",
		["user: run command sleep 6", "call: Bash", "result: Bash", "stop", "assistant: Done.", "stop"]);
}

@("Claude subagent mirror captures match disk replay across completed runs")
unittest
{
	import std.json : parseJSON;
	import std.path : baseName;

	@JSONPartial static struct Frame
	{
		string type;
		@JSONOptional string filePath;
		@JSONOptional JSONFragment[] entries;
		@JSONOptional string subtype;
		@JSONOptional string task_id;
		@JSONOptional string status;
	}

	void check(string fixture)(string id, size_t expectedFlushes)
	{
		enum content = import("claude-virtual/" ~ fixture ~ ".jsonl");
		enum frames = import("claude-virtual/" ~ fixture ~ "-frames.jsonl");
		auto agent = new ClaudeCodeAgent;
		auto disk = replayDisk(subagentReplay(agent, id), content);
		auto replay = subagentReplay(agent, id);
		assert(replay.flushHistoryReplay !is null, fixture);

		TranslatedEvent[] streamed;
		bool finished;
		size_t flushes;
		foreach (line; frames.jsonlRows)
		{
			auto frame = jsonParse!Frame(line);
			switch (frame.type)
			{
				case "transcript_mirror":
					assert(baseName(frame.filePath) == "agent-" ~ id ~ ".jsonl", fixture);
					foreach (entry; frame.entries)
						streamed ~= replay.translateHistoryLine(entry.json.idup, 0);
					break;
				case "system":
					assert(frame.subtype == "task_notification" && frame.task_id == id
						&& frame.status == "completed", fixture);
					finished = true;
					break;
				case "result":
					if (finished)
					{
						auto events = replay.flushHistoryReplay();
						assert(events.length == 1, fixture);
						assert(jsonParse!EventType(events[0].translated).type == "turn/stop", fixture);
						streamed ~= events;
						++flushes;
						finished = false;
					}
					break;
				default:
					assert(0, frame.type);
			}
		}
		assert(flushes == expectedFlushes, fixture);
		assert(replay.finishHistoryReplay().length == 0, fixture);
		assert(streamed.length == disk.length, fixture);
		foreach (index, ref event; streamed)
		{
			assert(parseJSON(event.translated) == parseJSON(disk[index].translated),
				fixture ~ ": " ~ event.translated ~ " differs from " ~ disk[index].translated);
			assert(event.ts == disk[index].ts, fixture);
		}
	}

	check!"bash"("afaa7ab59854c8f71", 1);
	check!"nested-parent"("aa16c6e389830d865", 1);
	check!"nested-child"("af7d5bd0d343db74f", 1);
	check!"revived"("aed2b82bd39699839", 2);
}
