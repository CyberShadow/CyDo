module cydo.agent.drivers.copilot_subagents_test;

version (unittest):

import std.algorithm : canFind, count, filter, map, sort, startsWith;
import std.array : array;

import cydo.agent.contract : HistoryTarget;
import cydo.agent.drivers.copilot_translate : CopilotAgentScopes, CopilotHistoryCore;
import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.agent.drivers.copilot_reasoning_test : copilotCapture, feedCopilotCapture;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session : InputState, InputStateObserver;
import cydo.foundation.json : JSONPartial, jsonParse, toJson;
import cydo.foundation.testing : drainNextTicksAndDueTimers;
import cydo.protocol : AgentNoticeEvent, HistoryBoundary, ItemCompletedEvent,
	ItemResultEvent, ItemStartedEvent, TaskResourceKind, TranslatedEvent, TurnEndReason, TurnResultEvent,
	TurnStopEvent, translatedEventHead;

private TranslatedEvent[] replay(SdkEvent[] events)
{
	return (new CopilotAgent).translatePersistedHistory(events, null).events;
}

private auto translated(T)(TranslatedEvent[] rows, string type)
{
	return rows.filter!(row => translatedEventHead(row.translated).type == type)
		.map!(row => jsonParse!T(row.translated));
}

private struct NestedItem
{
	string parent;
	string item;
}

private NestedItem[] nestedItems(TranslatedEvent[] rows)
{
	string[string] thinking;
	NestedItem[] items;
	foreach (item; translated!ItemStartedEvent(rows, "item/started"))
	{
		if (!item.parent_tool_use_id.length)
			continue;
		if (item.item_type == "thinking")
			thinking[item.item_id] = item.parent_tool_use_id;
		else
			items ~= NestedItem(item.parent_tool_use_id, item.item_id);
	}
	foreach (item; translated!ItemCompletedEvent(rows, "item/completed"))
		if (auto parent = item.item_id in thinking)
			items ~= NestedItem(*parent, item.text);
	return items.sort!((a, b) => a.parent == b.parent ? a.item < b.item : a.parent < b.parent).release;
}

private void assertChildAttribution(SdkEvent[] capture, TranslatedEvent[] rows)
{
	@JSONPartial static struct Scope { string toolCallId; }
	string[string] wrappers;
	foreach (event; capture.filter!(event => event.type == "subagent.started"))
		wrappers[event.agentId] = jsonParse!Scope(event.data.toJson()).toolCallId;
	foreach (row; rows)
	{
		if (translatedEventHead(row.translated).type != "item/started")
			continue;
		auto item = jsonParse!ItemStartedEvent(row.translated);
		auto source = jsonParse!SdkEvent(row.raw);
		if (source.agentId.length)
			assert(item.parent_tool_use_id == wrappers[source.agentId], row.translated);
		else
			assert(!item.parent_tool_use_id.length, row.translated);
	}
}

private void assertNoUnknown(TranslatedEvent[] rows)
{
	assert(!rows.canFind!(row => translatedEventHead(row.translated).type == "agent/unrecognized"));
}

unittest // Interleaved sync responses keep their own invocation in both projections.
{
	auto journal = copilotCapture!"clean-history/owner"();
	auto history = replay(journal);
	assertChildAttribution(journal, history);
	auto nested = nestedItems(history);
	assert(nested.canFind(NestedItem("call_Alpha", "view_Alpha")));
	assert(nested.canFind(NestedItem("call_Beta", "view_Beta")));
	assert(nested.canFind(NestedItem("call_Alpha", "Alpha thought")));

	auto live = copilotCapture!"clean-history/live"();
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	TranslatedEvent[] published;
	test.session.onOutput = (row) { published ~= row; };
	foreach (event; live)
	{
		test.feedCopilotCapture(event);
		if (event.type == "session.idle")
			break;
	}
	assertChildAttribution(live, published);
	assert(nestedItems(published) == nested, toJson(nestedItems(published)));

	foreach (answer; translated!ItemCompletedEvent(history, "item/completed"))
		if (answer.text == "Alpha first Alpha last")
		{
			assert(nested.canFind(NestedItem("call_Alpha", answer.item_id)));
			return;
		}
	assert(false, "Missing Alpha's answer");
}

unittest // A grandchild's invocation is nested under the parent invocation.
{
	auto journal = copilotCapture!"nest/owner"();
	auto history = replay(journal);
	assertChildAttribution(journal, history);
	auto nested = nestedItems(history);
	assert(nested.canFind(NestedItem("call_Alpha", "call_Gamma")));
	assert(nested.canFind(NestedItem("call_Gamma", "view_Gamma")), toJson(nested));
}

unittest // Background child activity leaves no nested items or history anchors in the owner.
{
	auto journal = copilotCapture!"interaction-durable/owner"();
	auto history = replay(journal);
	assert(!nestedItems(history).length);
	auto prompts = translated!ItemStartedEvent(history, "item/started")
		.filter!(item => item.item_type == "user_message" && !item.is_meta).array;
	assert(prompts.length == 1 && prompts[0].content[0].text == "SPIKE OWNER run Alpha and Beta");
	auto rootIds = journal.filter!(event => !event.agentId.length).map!(event => event.id).array;
	void checkBoundary(HistoryBoundary boundary)
	{
		if (boundary.anchor.length)
		{
			const anchor = boundary.anchor;
			assert(rootIds.canFind(anchor.startsWith("through:") ? anchor[8 .. $] : anchor), anchor);
		}
	}
	foreach (row; history)
	{
		checkBoundary(row.turnBoundary);
		const type = translatedEventHead(row.translated).type;
		if (type == "turn/stop")
			checkBoundary(jsonParse!TurnStopEvent(row.translated).history_boundary);
		if (type == "item/started")
			checkBoundary(jsonParse!ItemStartedEvent(row.translated).history_boundary);
	}
}

unittest // A live sync child's prompt, turn and model change have no owner lifecycle effects.
{
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	scope (exit)
	{
		test.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}
	string[] published, historyIds;
	InputState[] states;
	test.session.onOutput = (row) { published ~= translatedEventHead(row.translated).type; };
	test.session.onLiveHistoryEvent = (id) { historyIds ~= id; };
	InputStateObserver readiness;
	readiness.bind(test.session.inputState, { states ~= readiness.published; });
	test.session.onPublishedStateChanged = { readiness.update(test.session.inputState); };

	bool sawChildPrompt, sawChildTurn, sawChildModel;
	foreach (event; copilotCapture!"clean-history/live"())
	{
		const childPrompt = event.agentId.length && event.type == "user.message";
		if (childPrompt && !sawChildPrompt)
			test.submit("Queue another owner prompt");
		const beforePending = test.session.pendingSubmissionCountForTest();
		auto beforeOutput = published.length;
		auto beforeHistory = historyIds.length;
		auto beforeStates = states.length;
		test.feedCopilotCapture(event);
		if (!event.agentId.length)
			continue;

		switch (event.type)
		{
			case "user.message":
				assert(beforePending == 1 && test.session.pendingSubmissionCountForTest() == beforePending);
				sawChildPrompt = true;
				break;
			case "assistant.turn_start": sawChildTurn = true; break;
			case "session.model_change": sawChildModel = true; break;
			default: continue;
		}
		auto emitted = published[beforeOutput .. $];
		assert(!emitted.canFind("turn/result"), "Child event ended the owner run: " ~ event.type);
		assert(!emitted.canFind("turn/working"), "Child event started an owner turn: " ~ event.type);
		assert(historyIds.length == beforeHistory, "Child event recorded an owner history ID: " ~ event.type);
		assert(states.length == beforeStates, "Child event changed owner input state: " ~ event.type);
		assert(test.session.imageInputRefusal is null);
		if (sawChildPrompt && sawChildTurn && sawChildModel)
			break;
	}
	assert(sawChildPrompt && sawChildTurn && sawChildModel);
}

unittest // Legacy Copilot journals use payload parents and keep the final owner reply.
{
	foreach (events; [copilotCapture!"1.0.9/nested-final-persisted"(), copilotCapture!"1.0.9/custom-persisted"()])
	{
		auto history = replay(events);
		assertNoUnknown(history);
		auto prompts = translated!ItemStartedEvent(history, "item/started")
			.filter!(item => item.item_type == "user_message").array;
		assert(prompts.length == 1 && prompts[0].content[0].text == "Run two explore subagents in parallel.");
		auto nested = nestedItems(history);
		assert(nested.canFind(NestedItem("call_Alpha", "view_Alpha")));
		assert(nested.canFind(NestedItem("call_Beta", "view_Beta")));
		auto replies = translated!ItemCompletedEvent(history, "item/completed")
			.filter!(item => item.text == "Done.").array;
		assert(replies.length == 3);
		foreach (wrapper; ["call_Alpha", "call_Beta"])
			assert(replies[0 .. 2].count!(reply => nested.canFind(NestedItem(wrapper, reply.item_id))) == 1);
		assert(!nested.canFind!(item => item.item == replies[2].item_id));
		assert(translated!TurnResultEvent(history, "turn/result").array[0].result == "Done.");
	}
}

unittest // Child prompts cannot leave a live-owned run or become native turn IDs.
{
	auto journal = copilotCapture!"final-history/owner"();
	const ownerPrompt = journal[2].id;
	auto agent = new CopilotAgent;
	assert(agent.translatePersistedHistory(journal, null).nativeTurnIds == [ownerPrompt]);
	auto skipped = agent.translatePersistedHistory(journal, [ownerPrompt: true]);
	assert(!skipped.nativeTurnIds.length && skipped.events.length == 1);
	assert(!skipped.events.canFind!(row => translatedEventHead(row.translated).type == "item/started"));
}

unittest // A queued steer remains visible through the still-open sync wrapper.
{
	auto history = replay(copilotCapture!"control-steer-sync/owner"());
	auto nested = nestedItems(history);
	auto answers = translated!ItemCompletedEvent(history, "item/completed")
		.filter!(item => item.text == "Child follow-up first Child follow-up last").array;
	assert(answers.length == 1 && nested.canFind(NestedItem("call_Alpha", answers[0].item_id)));
}

unittest // An owner abort settles unfinished wrappers with errors and ends the run interrupted.
{
	auto history = replay(copilotCapture!"abort/owner"());
	assertNoUnknown(history);
	auto results = translated!TurnResultEvent(history, "turn/result").array;
	assert(results.length == 1 && results[0].end_reason == TurnEndReason.interrupted);
	auto errors = translated!ItemResultEvent(history, "item/result").filter!(item => item.is_error).array;
	foreach (id; ["call_Alpha", "call_Beta"])
		assert(errors.count!(item => item.item_id == id) == 1);
}

unittest // The failed wrapper carries the child's error without an owner diagnostic.
{
	auto history = replay(copilotCapture!"model-fail/owner"());
	auto errors = translated!ItemResultEvent(history, "item/result")
		.filter!(item => item.item_id == "call_Beta" && item.is_error).array;
	assert(errors.length == 1 && errors[0].content.toJson().canFind("400 SPIKE child inference error"));
	assert(!translated!AgentNoticeEvent(history, "agent/notice").canFind!(notice => notice.subject == "Copilot error"));
}

unittest // Fork and truncate retain attribution and undo removes it.
{
	auto original = nestedItems(replay(copilotCapture!"final-history/owner"()));
	assert(original.length);
	assert(nestedItems(replay(copilotCapture!"final-history/fork"())) == original);
	assert(nestedItems(replay(copilotCapture!"final-history/truncated"())) == original);
	assert(!nestedItems(replay(copilotCapture!"final-history/undone"())).length);
}

unittest // A late failure for an agent from before restart adds no owner row.
{
	auto journal = copilotCapture!"interaction-durable/after-restart.disk.events"();
	auto failures = journal.filter!(event => event.type == "subagent.failed").array;
	assert(failures.length == 1 && failures[0].agentId.length);
	auto test = new TestCopilotEchoOrder(false);
	size_t published;
	test.session.onOutput = (row) { ++published; };
	test.session.handleEvent(failures[0]);
	assert(published == 0);

	// The disk journal also has the original registration and the later failure.
	foreach (row; replay(journal))
	{
		auto source = jsonParse!SdkEvent(row.raw);
		assert(!source.type.startsWith("subagent."));
		if (source.agentId.length)
			assert(translatedEventHead(row.translated).type != "agent/unrecognized");
	}
}

unittest // Cancelling one sync child reports a wrapper error and the owner still succeeds.
{
	auto history = replay(copilotCapture!"control-cancel-running-sync/owner"());
	assertNoUnknown(history);
	auto errors = translated!ItemResultEvent(history, "item/result")
		.filter!(item => item.item_id == "call_Alpha" && item.is_error).array;
	assert(errors.length == 1);
	auto results = translated!TurnResultEvent(history, "turn/result").array;
	assert(results.length == 1 && !results[0].is_error
		&& results[0].end_reason != TurnEndReason.interrupted
		&& results[0].result == "Owner first Owner last");
}

private HistoryTarget childTarget(SdkEvent[] journal, string name)
{
	auto starts = journal.filter!(event => event.type == "subagent.started"
		&& event.data["toolCallId"].deserializeTo!string == "call_" ~ name).array;
	assert(starts.length == 1 && starts[0].agentId.length, name);
	return HistoryTarget(TaskResourceKind.copilot_subagent, starts[0].agentId);
}

unittest // Each child has its own prompt, tool result and final answer.
{
	auto journal = copilotCapture!"clean-history/owner"();
	foreach (name; ["Alpha", "Beta"])
	{
		auto history = (new CopilotAgent).translatePersistedHistory(journal, null, childTarget(journal, name));
		assert(!history.missingResource, name);
		assertNoUnknown(history.events);
		auto items = translated!ItemStartedEvent(history.events, "item/started").array;
		auto prompts = items.filter!(item => item.item_type == "user_message").array;
		assert(prompts.length == 1 && prompts[0].content[0].text == "SPIKE CHILD " ~ name, name);
		const toolId = "view_" ~ name;
		assert(items.count!(item => item.item_id == toolId) == 1, name);
		assert(translated!ItemResultEvent(history.events, "item/result")
			.count!(item => item.item_id == toolId && !item.is_error) == 1, name);
		assert(!items.canFind!(item => item.parent_tool_use_id.length), name);
		const answer = name ~ " first " ~ name ~ " last";
		assert(translated!ItemCompletedEvent(history.events, "item/completed")
			.count!(item => item.text == answer) == 1, name);
		auto results = translated!TurnResultEvent(history.events, "turn/result").array;
		assert(results.length == 1 && !results[0].is_error && results[0].result == answer, name);
	}
}

unittest // Inference failure terminates Beta's run with the captured diagnostic.
{
	auto journal = copilotCapture!"model-fail/owner"();
	auto history = (new CopilotAgent).translatePersistedHistory(journal, null, childTarget(journal, "Beta"));
	auto results = translated!TurnResultEvent(history.events, "turn/result").array;
	assert(results.length == 1 && results[0].is_error);
	assert(toJson(results[0]).canFind("400 SPIKE child inference error"));
}

unittest // Owner abort and targeted cancellation both interrupt the affected child.
{
	void check(SdkEvent[] journal, string name)
	{
		auto history = (new CopilotAgent).translatePersistedHistory(journal, null, childTarget(journal, name));
		auto results = translated!TurnResultEvent(history.events, "turn/result").array;
		assert(results.length == 1 && results[0].end_reason == TurnEndReason.interrupted, name);
	}
	auto journal = copilotCapture!"abort/owner"();
	check(journal, "Alpha");
	check(journal, "Beta");
	check(copilotCapture!"cancel/owner"(), "Beta");
}

unittest // Both kinds of follow-up form separate runs in the durable child transcript.
{
	// The earlier owner snapshot ends before the direct follow-up is sent.
	auto journal = copilotCapture!"interaction-durable/after-restart.disk.events"();
	auto history = (new CopilotAgent).translatePersistedHistory(journal, null, childTarget(journal, "Alpha"));
	string[] runSequence;
	foreach (row; history.events)
	{
		const type = translatedEventHead(row.translated).type;
		if (type == "turn/result")
			runSequence ~= type;
		if (type == "item/started")
		{
			auto item = jsonParse!ItemStartedEvent(row.translated);
			if (item.item_type == "user_message")
				runSequence ~= item.content[0].text;
		}
	}
	assert(runSequence == [
		"SPIKE CHILD Alpha", "turn/result",
		"SPIKE CHILD Alpha model-tool follow-up", "turn/result",
		"SPIKE CHILD Alpha follow-up", "turn/result",
	], toJson(runSequence));
}

unittest // A child history carries no fork or undo boundaries.
{
	auto journal = copilotCapture!"control-idle-bg/owner"();
	auto history = (new CopilotAgent).translatePersistedHistory(journal, null, childTarget(journal, "Alpha"));
	assert(translated!ItemStartedEvent(history.events, "item/started")
		.count!(item => item.item_type == "user_message") == 2);
	foreach (row; history.events)
	{
		assert(row.turnBoundary == HistoryBoundary.init, row.translated);
		const type = translatedEventHead(row.translated).type;
		if (type == "item/started")
			assert(jsonParse!ItemStartedEvent(row.translated).history_boundary == HistoryBoundary.init, row.translated);
		if (type == "turn/stop")
			assert(jsonParse!TurnStopEvent(row.translated).history_boundary == HistoryBoundary.init, row.translated);
	}
}

unittest // Durable live events and history replay agree on the child transcript.
{
	void check(SdkEvent[] journal, SdkEvent[] live)
	{
		foreach (name; ["Alpha", "Beta"])
		{
			auto target = childTarget(journal, name);
			auto core = CopilotHistoryCore(new CopilotAgentScopes, target.id);
			TranslatedEvent[] rows;
			bool reachedSnapshotEnd;
			foreach (event; live.filter!(event => !event.ephemeral))
			{
				rows ~= core.feed(event);
				if (event.id == journal[$ - 1].id)
				{
					reachedSnapshotEnd = true;
					break;
				}
			}
			assert(reachedSnapshotEnd);
			auto history = (new CopilotAgent).translatePersistedHistory(journal, null, target);
			assert(rows.length && rows.map!(row => row.translated).array
				== history.events.map!(row => row.translated).array, name);
		}
	}
	check(copilotCapture!"clean-history/owner"(), copilotCapture!"clean-history/live"());
	check(copilotCapture!"interaction-durable/owner"(), copilotCapture!"interaction-durable/live"());
}

unittest // History discovers nested resources by runtime agent ID and invoking tool ID.
{
	auto journal = copilotCapture!"nest/owner"();
	auto agent = new CopilotAgent;
	auto alpha = childTarget(journal, "Alpha");
	foreach (target; [HistoryTarget.init, alpha])
	{
		auto resources = agent.translatePersistedHistory(journal, null, target).resources;
		assert(resources.length == 3);
		foreach (name; ["Alpha", "Beta", "Gamma"])
		{
			auto child = childTarget(journal, name);
			auto matches = resources.filter!(resource => resource.resource.id == child.id).array;
			assert(matches.length == 1, name);
			auto resource = matches[0];
			assert(resource.resource.kind == child.kind && resource.title == name
				&& resource.toolUseId == "call_" ~ name
				&& resource.parentId == (name == "Gamma" ? alpha.id : null), name);
		}
	}
}

unittest // Undo past the invocation leaves the former virtual target missing.
{
	auto journal = copilotCapture!"final-history/owner"();
	auto target = childTarget(journal, "Alpha");
	auto agent = new CopilotAgent;
	assert(!agent.translatePersistedHistory(journal, null, target).missingResource);
	assert(agent.translatePersistedHistory(copilotCapture!"final-history/undone"(), null, target).missingResource);
}

unittest // The live owner cannot attach an agent from a previous process.
{
	import cydo.agent.contract : ResourceDiscovery, TaskResource;

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();
	assert(!test.session.inputClosed);
	auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.copilot_subagent, "old-agent"));
	assert(test.session.attachResource(identity) is null);
}
