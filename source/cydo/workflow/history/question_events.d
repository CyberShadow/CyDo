module cydo.workflow.history.question_events;

import std.algorithm : any, filter;
import std.array : appender;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.typecons : Nullable, nullable;

import cydo.domain.tasks.model : HistoryStore;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
import cydo.mcp.tools : CarrierTool, isCarrierTool;
import cydo.protocol : CydoMeta, QuestionEvent, QuestionEventRef;
import cydo.protocol.references : EventFlag, EventKind;
import cydo.protocol.user_event : UserEventInput, replayedMeta;
import cydo.workflow.history.outline : foldOutlineUsers, hiddenBlockOrigins, readPayload, selectVisibleUser;

package(cydo):

private struct Outcome
{
	string status;
	int qid;
}

private struct Result
{
	Nullable!Outcome own;
	Outcome[] incoming;
	Outcome direct;

	bool hasOutcome() const
	{
		return !own.isNull || incoming.length != 0 || direct.status == "delivered";
	}
}

@JSONPartial private struct ToolResult
{
	@JSONOptional JSONFragment content, tool_result;
}

private JSONValue parseRecordedJson(const(char)[] input)
{
	if (!input.length) return JSONValue.init;
	try return parseJSON(input);
	catch (JSONException) return JSONValue.init;
}

private JSONValue field(JSONValue value, string name)
{
	return value.type == JSONType.object ? value.object.get(name, JSONValue.init) : JSONValue.init;
}

private string stringValue(JSONValue value)
{
	return value.type == JSONType.string ? value.str : null;
}

private int questionId(JSONValue value)
{
	return value.type == JSONType.integer && value.integer > 0 && value.integer <= int.max
		? cast(int) value.integer : 0;
}

private Nullable!Outcome readOutcome(JSONValue value)
{
	const status = stringValue(field(value, "status"));
	if (!status.length) return Nullable!Outcome.init;
	auto id = field(value, "qid");
	const qid = questionId(id);
	if (id.type != JSONType.null_ && qid == 0) return Nullable!Outcome.init;
	return nullable(Outcome(status, qid));
}

private Result readResult(JSONValue value)
{
	auto result = Result(readOutcome(field(value, "result")), null,
		readOutcome(value).get(Outcome.init));
	void addEvent(JSONValue incoming)
	{
		auto event = readOutcome(incoming);
		if (!event.isNull)
			result.incoming ~= event.get;
		else if (field(incoming, "tasks").type == JSONType.array)
			result.incoming ~= Outcome.init;
	}
	auto events = field(value, "events");
	if (events.type == JSONType.array)
		foreach (event; events.array)
			addEvent(event);
	else
		addEvent(field(value, "incoming_event"));
	return result;
}

private Result resultPayload(ToolResult payload)
{
	auto structured = parseRecordedJson(payload.tool_result.json);
	auto wrapped = field(structured, "structuredContent");
	auto result = readResult(wrapped.type == JSONType.object ? wrapped : structured);
	if (result.hasOutcome()) return result;

	auto content = parseRecordedJson(payload.content.json);
	if (content.type == JSONType.string)
		return readResult(parseRecordedJson(content.str));
	if (content.type != JSONType.array) return Result.init;

	auto text = appender!string();
	foreach (block; content.array)
		if (stringValue(field(block, "type")) == "text")
		{
			auto part = field(block, "text");
			if (part.type != JSONType.string) return Result.init;
			text.put(part.str);
		}
	return readResult(parseRecordedJson(text.data));
}

Nullable!int locateQuestionEvent(ref HistoryStore history, QuestionEventRef target,
	scope string delegate(ref const UserEventInput) replayUserMeta)
{
	Nullable!int found, inferred;
	void match(int seq)
	{
		if (found.isNull || seq < found.get)
			found = nullable(seq);
	}
	if (target.event == QuestionEvent.question_received || target.event == QuestionEvent.answer_received)
	{
		const source = QuestionEventRef(target.qid, target.event == QuestionEvent.question_received
			? QuestionEvent.question_sent : QuestionEvent.answer_sent);
		foreach (origin, user; foldOutlineUsers(history, history.length))
		{
			if (user.pending || user.hidden) continue;
			auto meta = selectVisibleUser!(meta => !meta.isNull)(history, origin, (size_t seq) {
				const receipt = history.factsAt(seq).kind == EventKind.receipt;
				auto readMeta(UserEventInput event)
				{
					auto fragment = receipt ? event.meta : replayedMeta(event, replayUserMeta(event));
					return fragment.json.length ? jsonParse!(Nullable!(CydoMeta[]))(fragment.json)
						: Nullable!(CydoMeta[]).init;
				}
				return receipt ? readPayload!(UserEventInput, "unconfirmedUserEvent", readMeta)(history, seq)
					: readPayload!(UserEventInput, "event", readMeta)(history, seq);
			});
			if (meta.isNull) continue;
			foreach (part; meta.get)
				if (!part.source_event.isNull && part.source_event.get == source)
					match(origin);
		}
	}

	@JSONPartial static struct Start
	{
		string name;
		@JSONOptional string tool_server;
		@JSONOptional JSONFragment input;
	}
	@JSONPartial static struct Enrichment
	{
		string type;
		@JSONOptional JSONFragment qid;
	}
	@JSONPartial static struct Completed
	{
		@JSONOptional JSONFragment input;
	}
	int answerInputQid(JSONFragment input)
	{
		return questionId(field(parseRecordedJson(input.json), "qid"));
	}
	struct Call
	{
		string name;
		int answerQid, enrichedQid;
		bool settled;
		Result payload;
	}
	auto hidden = hiddenBlockOrigins(history);
	Call[int] calls;
	foreach (seq, facts; history.eventFacts)
	{
		const base = history.primaryBaseAt(seq);
		if (facts.kind == EventKind.toolStart && base < 0 &&
			!hidden.hides(cast(int) seq, history.rowBaseAt(seq), facts.flags))
		{
			auto call = readPayload!(Start, "event", (Start start) {
				if (start.tool_server != "cydo" || !isCarrierTool(start.name)) return Call.init;
				const answerQid = start.name == CarrierTool.answer ? answerInputQid(start.input) : 0;
				return Call(name: start.name, answerQid: answerQid);
			})(history, seq);
			if (call.name.length)
				calls[cast(int) seq] = call;
		}
		else if (auto call = base in calls)
		{
			if (call.name == CarrierTool.answer && target.event == QuestionEvent.answer_sent &&
				(facts.kind == EventKind.itemCompleted || facts.kind == EventKind.toolStart) &&
				(facts.flags & EventFlag.hasInput))
				call.answerQid = readPayload!(Completed, "event", (Completed done) => answerInputQid(done.input))(history, seq);
			else if (facts.kind == EventKind.itemResult)
			{
				call.settled = true;
				call.payload = readPayload!(ToolResult, "event", resultPayload)(history, seq);
			}
			else if (facts.kind == EventKind.other && target.event == QuestionEvent.question_sent)
			{
				const qid = readPayload!(Enrichment, "event", (Enrichment event) =>
					event.type == "cydo/item_enriched" && event.qid.json.length
						? nullable(questionId(parseRecordedJson(event.qid.json))) : Nullable!int.init)(history, seq);
				if (!qid.isNull)
					call.enrichedQid = qid.get;
			}
		}
	}
	foreach (origin, call; calls)
	{
		const incoming = call.payload.incoming;
		const outcome = call.payload.own;
		final switch (target.event)
		{
		case QuestionEvent.question_sent:
		{
			if (call.name != CarrierTool.ask && call.name != CarrierTool.request)
				break;
			auto ownQid = call.enrichedQid ? call.enrichedQid : outcome.get(Outcome.init).qid;
			if (ownQid)
			{
				if (ownQid == target.qid) match(origin);
				break;
			}
			auto replies = incoming.filter!(event => event.status == "answered" || event.status == "failed");
			if (!replies.empty && replies.front.qid == target.qid)
			{
				replies.popFront();
				if (replies.empty && (inferred.isNull || origin < inferred.get))
					inferred = nullable(origin);
			}
			break;
		}
		case QuestionEvent.answer_sent:
			if (call.answerQid == target.qid &&
				(!call.settled || !outcome.isNull || incoming.length != 0 ||
					(call.payload.direct.status == "delivered" && call.payload.direct.qid == target.qid)))
				match(origin);
			break;
		case QuestionEvent.question_received:
		case QuestionEvent.answer_received:
			if (incoming.any!(event => event.qid == target.qid &&
				event.status == (target.event == QuestionEvent.question_received ? "question" : "answered")))
				match(origin);
			break;
		}
	}
	return found.isNull ? inferred : found;
}
