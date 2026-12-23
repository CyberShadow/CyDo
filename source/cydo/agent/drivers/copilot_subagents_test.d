module cydo.agent.drivers.copilot_subagents_test;

version (unittest):

import std.algorithm : canFind, count, filter, find, map, sort, startsWith;
import std.array : array;

import cydo.agent.contract : HistoryTarget;
import cydo.agent.drivers.copilot_translate : CopilotAgentScopes, CopilotHistoryCore, copilotOpenLaunches;
import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
import cydo.agent.drivers.copilot_reasoning_test : copilotCapture, feedCopilotCapture;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session : InputState, InputStateObserver;
import cydo.foundation.json : JSONPartial, jsonParse, toJson;
import cydo.foundation.testing : drainNextTicksAndDueTimers;
import cydo.protocol : AgentNoticeEvent, HistoryBoundary, ItemCompletedEvent,
	ItemResultEvent, ItemStartedEvent, TaskResourceKind, TaskStartedEvent, TaskNotificationEvent, TaskUpdatedEvent, TranslatedEvent, TurnEndReason, TurnResultEvent,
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
	auto launches = translated!TaskStartedEvent(history, "task/started").array;
	assert(launches.length == 2);
	foreach (launch; launches)
		assert(launch.task_id.length && !launch.is_backgrounded);
	assert(launches == translated!TaskStartedEvent(published, "task/started").array);
	auto terminals = translated!TaskNotificationEvent(history, "task/notification").array;
	assert(terminals.length == launches.length);
	assert(terminals == translated!TaskNotificationEvent(published, "task/notification").array);
	foreach (terminal; terminals)
		assert(terminal.status == "completed" &&
			launches.canFind!(launch => launch.task_id == terminal.task_id && launch.tool_use_id == terminal.tool_use_id));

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
		assert(test.session.imageInputCapability.reason is null);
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
		if (source.type.startsWith("subagent."))
		{
			const type = translatedEventHead(row.translated).type;
			assert(type == "task/started" || type == "task/notification");
			assert(source.id != failures[0].id);
		}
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

unittest // The owner card has the same launch, promotion and terminal lifecycle live and in history.
{
	struct CardEvent
	{
		string type;
		string taskId;
		bool backgrounded;
		string status;
		string sourceId;
	}

	struct Case
	{
		string name;
		SdkEvent[] live;
		SdkEvent[] journal;
		string toolId;
		bool backgrounded;
		bool promoted;
		string terminal;
		bool wrapperFailed;
	}

	auto cancelled = copilotCapture!"cancel/owner"();
	auto failed = copilotCapture!"model-fail/owner"();
	auto cases = [
		Case("promoted sync", copilotCapture!"control-promote/live"(),
			copilotCapture!"control-promote/owner"(), "call_Alpha", false, true, "completed"),
		Case("background launch", copilotCapture!"control-idle-bg/live"(),
			copilotCapture!"control-idle-bg/owner"(), "call_Alpha", true, false, "completed"),
		Case("unpromoted sync", copilotCapture!"clean-history/live"(),
			copilotCapture!"clean-history/owner"(), "call_Alpha", false, false, "completed"),
		// These probes retained only the durable SDK events. Feed the original
		// events through the live driver as well as replay.
		Case("failed sync", failed, failed, "call_Beta", false, false, "failed", true),
		Case("cancelled sync", cancelled, cancelled, "call_Beta", false, false, "killed", true),
	];

	foreach (scenario; cases)
	{
		auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
		TranslatedEvent[] live;
		test.session.onOutput = (row) { live ~= row; };
		foreach (event; scenario.live)
		{
			test.feedCopilotCapture(event);
			if (event.id == scenario.journal[$ - 1].id)
				break;
		}

		auto target = childTarget(scenario.journal, scenario.toolId["call_".length .. $]);
		foreach (rows; [live, replay(scenario.journal)])
		{
			CardEvent[] lifecycle;
			string[] wrapperResultSources;
			foreach (row; rows)
			{
				auto head = translatedEventHead(row.translated);
				if (head.type == "task/started")
				{
					auto launch = jsonParse!TaskStartedEvent(row.translated);
					if (launch.tool_use_id == scenario.toolId)
						lifecycle ~= CardEvent(head.type, launch.task_id, launch.is_backgrounded);
				}
				else if (head.type == "task/updated")
				{
					auto update = jsonParse!TaskUpdatedEvent(row.translated);
					lifecycle ~= CardEvent(head.type, update.task_id, update.is_backgrounded,
						update.status, jsonParse!SdkEvent(row.raw).id);
				}
				else if (head.type == "task/notification")
				{
					auto terminal = jsonParse!TaskNotificationEvent(row.translated);
					if (terminal.tool_use_id == scenario.toolId)
						lifecycle ~= CardEvent(head.type, terminal.task_id, false, terminal.status);
				}
				else if (head.type == "item/result" && head.item_id == scenario.toolId)
				{
					auto result = jsonParse!ItemResultEvent(row.translated);
					assert(result.is_error == scenario.wrapperFailed, scenario.name);
					wrapperResultSources ~= jsonParse!SdkEvent(row.raw).id;
				}
			}
			assert(wrapperResultSources.length == 1, scenario.name);
			auto expected = [CardEvent("task/started", target.id, scenario.backgrounded)];
			if (scenario.promoted)
				expected ~= CardEvent("task/updated", target.id, true, null, wrapperResultSources[0]);
			expected ~= CardEvent("task/notification", target.id, false, scenario.terminal);
			assert(lifecycle == expected, scenario.name ~ ": " ~ toJson(lifecycle));
		}
	}
}

unittest // The launch seed includes only invocations still open in replay.
{
	auto promoted = copilotCapture!"crash-promoted/owner"();
	auto resume = promoted.find!(event => event.type == "session.resume");
	auto running = resume.find!(event => event.type == "subagent.completed")[0];
	assert(copilotOpenLaunches(promoted[0 .. $ - resume.length], "SYSTEM")
		== [running.agentId: "call_mock_001"]);

	auto restarted = copilotCapture!"interaction-durable/after-restart.disk.events"();
	resume = restarted.find!(event => event.type == "session.resume");
	assert(resume[0].id.startsWith("d047e39f"));
	assert(!copilotOpenLaunches(restarted[0 .. $ - resume.length], "SYSTEM").length);

	auto background = copilotCapture!"control-idle-bg/owner"();
	auto completed = background.find!(event => event.type == "subagent.completed");
	auto tool = completed[0].data["toolCallId"].deserializeTo!string;
	assert(copilotOpenLaunches(background[0 .. $ - completed.length], "SYSTEM")
		== [completed[0].agentId: tool]);
}

unittest // Native prefix and resumed live rows compose like cold lifecycle replay at every cut.
{
	string[] lifecycle(TranslatedEvent[] rows)
	{
		return rows
			.filter!(row => ["task/started", "task/updated", "task/notification"]
				.canFind(translatedEventHead(row.translated).type))
			.map!(row => row.translated).array;
	}

	void checkCuts(SdkEvent[] journal, size_t start, TranslatedEvent[] live, bool[string] marks)
	{
		auto driver = new CopilotAgent;
		auto cold = lifecycle(replay(journal));
		bool[string] visibleMarks;
		foreach (cut; start .. journal.length + 1)
		{
			if (cut > start && journal[cut - 1].id in marks)
				visibleMarks[journal[cut - 1].id] = true;
			auto prefix = driver.translatePersistedHistory(journal[0 .. cut], visibleMarks).events;
			assert(lifecycle(prefix) ~ lifecycle(live) == cold,
				toJson([cut, journal.length]));
		}
	}

	struct Capture
	{
		SdkEvent[] journal;
		SdkEvent[] live;
	}
	foreach (i, capture; [
		Capture(copilotCapture!"crash-promoted/owner"(), copilotCapture!"crash-promoted/live"()),
		Capture(copilotCapture!"crash-background/owner"(), copilotCapture!"crash-background/live"()),
		Capture(copilotCapture!"interaction-durable/after-restart.disk.events"(), copilotCapture!"interaction-durable/live"()),
	])
	{
		auto journal = capture.journal;
		auto suffix = journal.find!(event => event.type == "session.resume");
		auto start = journal.length - suffix.length;
		auto scopes = new CopilotAgentScopes;
		auto core = CopilotHistoryCore(scopes);
		core.systemKeyword = "SYSTEM";
		core.adoptLaunches(copilotOpenLaunches(journal[0 .. start], "SYSTEM"));
		assert(!scopes.resources().length && scopes.agentForToolCall("call_mock_001") is null);

		TranslatedEvent[] rows;
		bool[string] marks;
		foreach (event; suffix)
		{
			auto emitted = core.feed(event);
			if (emitted.length && (event.type == "subagent.completed" || event.type == "subagent.failed"))
				marks[event.id] = true;
			rows ~= emitted;
		}
		checkCuts(journal, start, rows, marks);

		auto pushes = capture.live.find!(event => event.type == "session.resume");
		auto prompt = pushes.find!(event => event.type == "user.message" && !event.agentId.length);
		auto test = new TestCopilotEchoOrder(false, "SYSTEM", true,
			prompt.length ? prompt[0].data["content"].deserializeTo!string : "unused", journal);
		if (!prompt.length)
			test.reject();
		rows = null;
		marks = null;
		test.session.onOutput = (row) { rows ~= row; };
		test.session.onLiveHistoryEvent = (id) { marks[id] = true; };
		foreach (event; pushes[1 .. $])
			test.feedCopilotCapture(event);
		drainNextTicksAndDueTimers();

		// Copilot writes the background cancellation at shutdown without a push.
		if (i == 1)
			journal = journal[0 .. $ - 2];
		checkCuts(journal, start, rows, marks);
		auto terminals = translated!TaskNotificationEvent(rows, "task/notification").array;
		if (i == 0)
			assert(terminals.length == 1 && terminals[0].status == "killed"
				&& terminals[0].tool_use_id == "call_mock_001");
		else
			assert(!lifecycle(rows).length);
	}
}

@("Copilot closes the owner turn when a background child's turn end arrives before idle")
unittest
{
	// Copilot 1.0.123 background interrupt (ledger 7dp). The capture retains
	// the delivery order and native IDs through the owner's session.idle.
	auto events = copilotCapture!"background-interrupt-live"();
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false,
		events[0].data["content"].deserializeTo!string);
	TranslatedEvent[] rows;
	test.session.onOutput = (row) { rows ~= row; };

	foreach (event; events[0 .. $ - 1])
		test.feedCopilotCapture(event);
	drainNextTicksAndDueTimers();
	assert(translated!ItemCompletedEvent(rows, "item/completed")
		.canFind!(item => item.text == "spawn child done"));
	assert(translated!TurnResultEvent(rows, "turn/result").empty);

	auto idle = events[$ - 1];
	test.feedCopilotCapture(idle);
	drainNextTicksAndDueTimers();

	auto results = translated!TurnResultEvent(rows, "turn/result").array;
	assert(results.length == 1,
		"Expected one owner turn/result after session.idle " ~ idle.id
		~ " (parent " ~ idle.parentId ~ "), got " ~ toJson(results));
}

// Copilot 1.0.123 pushed the root session.idle before the child's durable
// subagent.completed that the idle names as its parent.
private TurnResultEvent[] interruptedOwnerResults(bool idleFirst)
{
	auto events = copilotCapture!"background-interrupt-idle-first-live"();
	auto idle = events[$ - 2];
	auto completion = events[$ - 1];
	assert(idle.type == "session.idle" && completion.type == "subagent.completed"
		&& idle.parentId == completion.id);

	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false,
		events[0].data["content"].deserializeTo!string);
	TranslatedEvent[] rows;
	test.session.onOutput = (row) { rows ~= row; };

	foreach (event; events[0 .. $ - 2])
		test.feedCopilotCapture(event);
	drainNextTicksAndDueTimers();
	assert(translated!ItemCompletedEvent(rows, "item/completed")
		.canFind!(item => item.text == "spawn child done"));
	assert(translated!TurnResultEvent(rows, "turn/result").empty);

	foreach (event; idleFirst ? [idle, completion] : [completion, idle])
		test.feedCopilotCapture(event);
	drainNextTicksAndDueTimers();

	auto terminals = translated!TaskNotificationEvent(rows, "task/notification").array;
	assert(terminals.length == 1 && terminals[0].status == "killed"
		&& terminals[0].tool_use_id == "call_mock_001", toJson(terminals));
	return translated!TurnResultEvent(rows, "turn/result").array;
}

@("Copilot closes the owner turn when idle follows the child completion it names")
unittest
{
	auto results = interruptedOwnerResults(false);
	assert(results.length == 1,
		"Parent-first order: expected one owner turn/result, got " ~ toJson(results));
}

@("Copilot closes the owner turn when idle precedes the child completion it names")
unittest
{
	auto results = interruptedOwnerResults(true);
	assert(results.length == 1,
		"Idle-first order: expected one owner turn/result after session.idle and "
		~ "the subagent.completed it names as parent, got " ~ toJson(results));
}
