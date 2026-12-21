module cydo.workflow.history.question_events_test;

version (unittest):

import std.format : format;
import std.string : representation;

import ae.sys.data : Data;
import cydo.domain.tasks.model : HistoryStore, Watermark;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, questionFromTaskSubject,
	wrapKnownSystemMessage;
import cydo.foundation.json : toJson;
import cydo.protocol : ContentBlock, ItemStartedEvent, QuestionEvent, QuestionEventRef;
import cydo.protocol.user_event : UserEventInput;
import cydo.workflow.history.outline : historyOutline;
import cydo.workflow.history.question_events : locateQuestionEvent;
import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

private struct Fixture
{
	HistoryStore history;

	void initialize()
	{
		history.reset(Watermark.none());
		history.configureDriver("claude");
	}

	int append(string event)
	{
		auto origin = cast(int) history.length;
		history.appendLive(Data((`{"event":` ~ event ~ "}").representation), null);
		return origin;
	}

	int start(string id, string name, int qid = 0, string flags = "")
	{
		return append(format!(`{"type":"item/started","item_type":"tool_use","item_id":"%s","name":"%s","tool_server":"cydo","input":{"qid":%d}%s}`)
			(id, name, qid, flags));
	}

	void result(string id, string fields)
	{
		append(format!(`{"type":"item/result","item_id":"%s",%s}`)(id, fields));
	}

	void finds(int qid, QuestionEvent event, int origin)
	{
		auto located = locateQuestionEvent(history, QuestionEventRef(qid, event),
			delegate string(ref const UserEventInput input) { return null; });
		assert(!located.isNull && located.get == origin, format!"%s %d expected at %d"(event, qid, origin));
	}
}

@("Question locator resolves live and replayed user deliveries at the outline origin")
unittest
{
	alias Kind = KnownSystemMessageKind;
	alias Event = QuestionEvent;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		loadTemplateText: (string name, string project) => "{{ message }}",
	));
	auto replay = (ref const UserEventInput input) => normalizer.replayMetaJson(input, 1);
	foreach (live; [false, true])
	{
		Fixture f;
		f.initialize();
		auto subject = questionFromTaskSubject(7, 42);
		auto question = wrapKnownSystemMessage("SYSTEM", Kind.questionFromTask, "May I proceed?", subject);
		enum answerSubject = "Answer to your question 43";
		auto answer = wrapKnownSystemMessage("SYSTEM", Kind.subTaskResults,
			answerSubject ~ "\n" ~ `{"status":"answered","qid":43,"tid":7,"message":"Yes"}`, answerSubject);
		auto row = ItemStartedEvent(item_type: "user_message", item_id: "delivery",
			content: [ContentBlock("text", question), ContentBlock("text", answer)]);
		if (live)
		{
			auto first = normalizer.buildKnownSystemMessageMeta(Kind.questionFromTask, subject);
			auto second = normalizer.buildKnownSystemMessageMeta(Kind.subTaskResults, answerSubject, tid: 7);
			first.text = question;
			second.text = answer;
			row.meta = [first, second];
		}
		auto original = f.append(toJson(row));
		row.item_id = "redelivery";
		f.append(toJson(row));
		auto outline = historyOutline(f.history, f.history.length, replay);
		assert(outline[0].origin == original && outline.length == 2);
		assert(locateQuestionEvent(f.history, QuestionEventRef(42, Event.question_received), replay).get
			== outline[0].origin);
		assert(locateQuestionEvent(f.history, QuestionEventRef(43, Event.answer_received), replay).get
			== outline[0].origin);
		assert(locateQuestionEvent(f.history, QuestionEventRef(44, Event.question_received), replay).isNull);
	}
}

@("Question locator resolves carrier payloads at the tool start")
unittest
{
	alias Event = QuestionEvent;
	Fixture f;
	f.initialize();
	f.start("shell", "Bash");
	f.result("shell", `"content":"{\"incoming_event\":{\"status\":\"question\",\"qid\":41}}"`);
	assert(locateQuestionEvent(f.history, QuestionEventRef(41, Event.question_received),
		delegate string(ref const UserEventInput input) { return null; }).isNull);
	auto task = f.start("task", "Task");
	f.result("task", `"content":[{"type":"text","text":"{\"incoming_event\":"},{"type":"text","text":"{\"status\":\"question\",\"qid\":41}}"}]`);
	f.finds(41, Event.question_received, task);

	auto ask = f.start("ask", "Ask");
	f.result("ask", `"content":"{\"incoming_event\":{\"status\":\"answered\",\"qid\":42}}"`);
	f.finds(42, Event.question_sent, ask);
	f.finds(42, Event.answer_received, ask);

	auto wrapped = f.start("wrapped", "Task");
	f.result("wrapped", `"content":"display text","tool_result":{"structuredContent":{"incoming_event":{"status":"question","qid":47}}}`);
	f.finds(47, Event.question_received, wrapped);

	auto metadataOnly = f.start("metadata-only", "Ask");
	f.result("metadata-only", `"tool_result":{"truncated":false},"content":"{\"incoming_event\":{\"status\":\"answered\",\"qid\":48}}"`);
	f.finds(48, Event.question_sent, metadataOnly);
	f.finds(48, Event.answer_received, metadataOnly);

	auto interruptedAsk = f.start("interrupted-ask", "Ask");
	f.result("interrupted-ask", `"content":"display text","tool_result":{"result":{"status":"open","qid":43},"incoming_event":{"status":"question","qid":44}}`);
	f.finds(43, Event.question_sent, interruptedAsk);
	f.finds(44, Event.question_received, interruptedAsk);

	auto carrier = f.start("carrier", "Answer", 45);
	f.result("carrier", `"content":"display text","tool_result":{"incoming_event":{"status":"answered","qid":46}}`);
	f.finds(45, Event.answer_sent, carrier);
	f.finds(46, Event.answer_received, carrier);
}

@("Question locator resolves Ask and Answer outcomes with unified statuses")
unittest
{
	alias Event = QuestionEvent;
	Fixture f;
	f.initialize();
	auto pending = f.start("pending-ask", "Ask");
	f.result("pending-ask", `"content":"","tool_result":{"interruption":"Returned early.","result":{"status":"in_progress","qid":51,"tid":7,"note":"Question sent."}}`);
	f.finds(51, Event.question_sent, pending);

	auto complete = f.start("complete-ask", "Ask");
	f.result("complete-ask", `"content":"","tool_result":{"interruption":"Returned early.","result":{"status":"complete","qid":52,"tid":7,"note":"Answer arrived."},"incoming_event":{"status":"question","qid":53,"tid":8}}`);
	f.finds(52, Event.question_sent, complete);
	f.finds(53, Event.question_received, complete);

	auto answer = f.start("answer-carrier", "Answer", 53);
	f.result("answer-carrier", `"content":"","tool_result":{"result":{"status":"complete","qid":53,"tid":8,"note":"Answer delivered."}}`);
	f.finds(53, Event.answer_sent, answer);
}

@("Question locator finds events after other entries in a carrier result")
unittest
{
	alias Event = QuestionEvent;
	Fixture f;
	f.initialize();
	auto call = f.start("mixed", "Ask");
	f.result("mixed", `"content":"display text","tool_result":{"structuredContent":{"result":{"status":"in_progress","qid":40},"events":[{"tasks":[{"tid":7,"status":"completed"}]},{"status":"question","qid":41},{"status":"answered","qid":42}]}}`);
	f.finds(40, Event.question_sent, call);
	f.finds(41, Event.question_received, call);
	f.finds(42, Event.answer_received, call);
}

@("Question locator finds pending calls and excludes unrelated scopes and rejected Answers")
unittest
{
	alias Event = QuestionEvent;
	Fixture f;
	f.initialize();
	f.start("rejected", "Answer", 42);
	f.result("rejected", `"content":"Question does not exist","is_error":true`);
	f.start("parent", "Task");
	f.start("nested", "Answer", 42, `,"parent_tool_use_id":"parent"`);
	f.start("sidechain", "Answer", 42, `,"is_sidechain":true`);

	auto delivered = f.start("delivered", "Answer", 42);
	f.result("delivered", `"content":"", "tool_result":{"status":"delivered","qid":42}`);
	f.finds(42, Event.answer_sent, delivered);

	auto carrier = f.start("carrier", "Answer", 43);
	f.result("carrier", `"content":"", "is_error":true,"tool_result":{"incoming_event":{"status":"failed","qid":49}}`);
	f.finds(43, Event.answer_sent, carrier);

	auto batchCarrier = f.start("batch-carrier", "Answer", 49);
	f.result("batch-carrier", `"content":"", "tool_result":{"incoming_event":{"tasks":[{"tid":7,"status":"completed"}]}}`);
	f.finds(49, Event.answer_sent, batchCarrier);

	auto answer = f.start("pending-answer", "Answer", 44);
	f.finds(44, Event.answer_sent, answer);

	auto streamed = f.append(`{"type":"item/started","item_type":"tool_use","item_id":"streamed","name":"Answer","tool_server":"cydo"}`);
	f.append(`{"type":"item/delta","item_id":"streamed","delta_type":"input_json_delta","content":"{\"qid\":46}"}`);
	f.append(`{"type":"item/completed","item_id":"streamed","input":{"qid":46}}`);
	f.result("streamed", `"content":[{"type":"text","text":"{\"status\":\"delivered\",\"qid\":46,\"tid\":2}"}]`);
	f.finds(46, Event.answer_sent, streamed);

	auto ask = f.start("pending-ask", "Ask");
	f.append(`{"type":"cydo/item_enriched","item_id":"pending-ask","qid":45}`);
	f.finds(45, Event.question_sent, ask);
}

@("Question locator skips malformed recorded tool data and abandoned origins")
unittest
{
	alias Event = QuestionEvent;
	Fixture f;
	f.initialize();
	f.append(`{"type":"item/started","item_type":"tool_use","item_id":"invalid","name":"Answer","tool_server":"cydo","input":{"qid":"42"}}`);
	f.result("invalid", `"content":"Invalid qid","is_error":true`);
	f.append(`{"type":"item/started","item_type":"tool_use","item_id":"missing","name":"Answer","tool_server":"cydo","input":{}}`);
	f.result("missing", `"content":"Missing qid","is_error":true`);

	f.start("invalid-completion", "Answer");
	f.append(`{"type":"item/completed","item_id":"invalid-completion","input":{"qid":[]}}`);
	f.result("invalid-completion", `"content":"Invalid qid","is_error":true`);

	f.start("abandoned", "Answer");
	f.append(`{"type":"item/completed","item_id":"abandoned","input":{"qid":42}}`);
	f.append(`{"type":"item/abandoned","item_id":"abandoned"}`);

	f.start("bad-result", "Answer", 42);
	f.result("bad-result", `"content":"", "tool_result":{"status":"delivered","qid":"42"}`);
	f.start("bad-block", "Answer", 42);
	f.result("bad-block", `"content":[{"type":"text","text":false}]`);

	auto delivered = f.start("real", "Answer", 42);
	f.result("real", `"content":"", "tool_result":{"status":"delivered","qid":42}`);
	f.finds(42, Event.answer_sent, delivered);

	f.start("bad-ask", "Ask");
	f.append(`{"type":"cydo/item_enriched","item_id":"bad-ask","qid":false}`);
	f.result("bad-ask", `"content":"", "tool_result":{"result":{"status":"open","qid":[]}}`);
	f.start("bad-carrier", "Task");
	f.result("bad-carrier", `"content":"", "tool_result":{"incoming_event":{"status":"answered","qid":{}}}`);
	auto ask = f.start("real-ask", "Ask");
	f.result("real-ask", `"content":"{\"incoming_event\":{\"status\":\"answered\",\"qid\":43}}"`);
	f.finds(43, Event.question_sent, ask);
	f.finds(43, Event.answer_received, ask);
}

@("Question locator prefers an explicit owner to single-event inference")
unittest
{
	foreach (explicitFirst; [false, true])
	foreach (enriched; [false, true])
	{
		Fixture f;
		f.initialize();
		int owner, inferred;
		if (explicitFirst)
		{
			owner = f.start("owner", "Request");
			inferred = f.start("inferred", "Ask");
		}
		else
		{
			inferred = f.start("inferred", "Ask");
			owner = f.start("owner", "Request");
		}
		f.result("inferred", `"content":"","tool_result":{"events":[{"status":"answered","qid":51}]}`);
		if (enriched)
			f.append(`{"type":"cydo/item_enriched","item_id":"owner","qid":51}`);
		else
			f.result("owner", `"content":"","tool_result":{"result":{"status":"in_progress","qid":51},"events":[]}`);
		f.finds(51, QuestionEvent.question_sent, owner);
		f.finds(51, QuestionEvent.answer_received, inferred);
	}
}

@("An explicit owner never infers a different sent question from its events")
unittest
{
	foreach (enriched; [false, true])
	{
		Fixture f;
		f.initialize();
		auto owner = f.start("owner", "Ask");
		if (enriched)
		{
			f.append(`{"type":"cydo/item_enriched","item_id":"owner","qid":51}`);
			f.result("owner", `"content":"","tool_result":{"events":[{"status":"answered","qid":52}]}`);
		}
		else
			f.result("owner", `"content":"","tool_result":{"result":{"status":"in_progress","qid":51},"events":[{"status":"answered","qid":52}]}`);
		f.finds(51, QuestionEvent.question_sent, owner);
		f.finds(52, QuestionEvent.answer_received, owner);
		assert(locateQuestionEvent(f.history, QuestionEventRef(52, QuestionEvent.question_sent),
			delegate string(ref const UserEventInput input) { return null; }).isNull);
	}
}
