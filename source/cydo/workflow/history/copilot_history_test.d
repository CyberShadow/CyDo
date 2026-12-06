module cydo.workflow.history.copilot_history_test;

version (unittest):

import ae.utils.json : jsonParse;

import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.foundation.testing : TestDir;
import cydo.protocol : ItemStartedEvent;

@("Copilot Undo accepts an echo held before its send reply and removes it from replay")
unittest
{
	import std.file : mkdir, readText, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.workflow.history.jsonl_store : truncateJsonl;

	auto test = new TestCopilotEchoOrder;
	test.echo();
	assert(test.order.length == 0 && test.rejections.length == 0);
	test.session.invalidatePendingSubmittedMessages();
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	test.connection.respond(test.request, test.success());
	drainNextTicks();
	assert(test.order == ["accepted", "user_message"] && test.rejections.length == 0);
	assert(test.session.inFlightMessages.length == 0);

	auto scratch = TestDir("cp");
	auto root = scratch.path;
	auto path = buildPath(root, "events.jsonl");
	enum retained = `{"type":"user.message","id":"first","data":{"content":"retained"}}`;
	enum removed = `{"type":"user.message","id":"native","data":{"content":"prompt"}}`;
	auto agent = new CopilotAgent;
	auto replay = agent.createHistoryReplay();
	assert(replay.translateHistoryLine(removed, 2).length == 1);
	write(path, retained ~ "\n" ~ removed ~ "\n");
	assert(truncateJsonl(path, readText(path), 2, &agent.historyLinesDependentOn) == 1);
	auto replayed = replay.translateHistoryLine(readText(path), 1);
	assert(replayed.length == 1);
	assert(jsonParse!ItemStartedEvent(replayed[0].translated).uuid == "first");
}
