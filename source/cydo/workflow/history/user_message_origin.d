module cydo.workflow.history.user_message_origin;

import std.algorithm : map;
import std.array : join;
import std.typecons : Nullable;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial;
version (unittest) import cydo.foundation.json : toJson;

import cydo.foundation.system.framing : ParsedSystemFraming, tryExtractSubject, tryParseSystemFraming;
import cydo.foundation.system.known_messages : KnownSystemMessageKind,
	KnownSystemMessageMatch, knownSystemMessageLabelKind, splitMailboxSystemMessages, systemMessageLabelWithTid, tryKnownSystemMessageMatch;
import cydo.protocol : translatedEventAs;
import cydo.protocol.user_event : MessageTextFields, messageText;
import cydo.workflow.system_message_normalizer : systemMessageSourceTid;

package(cydo) mixin template UserMessageOriginFields()
{
	import std.typecons : Nullable;

	@JSONOptional JSONFragment meta;
	@JSONOptional string uuid;
	@JSONOptional bool is_meta, is_synthetic, isCompactSummary, is_sidechain;
	@JSONOptional Nullable!string parent_tool_use_id, native_origin;
}

@JSONPartial struct UserMessageOriginHead
{
	mixin UserMessageOriginFields;
	mixin MessageTextFields;
}

struct UserMessageOrigin
{
	enum Kind { human, cydoSystem, synthetic, agentInjected }

	Kind kind;
	Nullable!KnownSystemMessageKind systemKind;
	string nativeKind;
	string body, label;
	bool hasEvidence;

}

package(cydo) bool mergeUserOriginSignals(Target, Claim)(ref Target target, ref const Claim claim)
{
	if (!claim.native_origin.isNull && !target.native_origin.isNull
		&& target.native_origin.get != claim.native_origin.get)
		return false;
	if (claim.meta.json !is null && claim.meta.json != "null"
		&& target.meta.json !is null && target.meta.json != "null" && target.meta.json != claim.meta.json)
		return false;

	target.is_meta |= claim.is_meta;
	target.is_synthetic |= claim.is_synthetic;
	target.isCompactSummary |= claim.isCompactSummary;
	target.is_sidechain |= claim.is_sidechain;
	if (target.parent_tool_use_id.isNull)
		target.parent_tool_use_id = claim.parent_tool_use_id;
	if (!claim.native_origin.isNull)
		target.native_origin = claim.native_origin;
	if (claim.meta.json !is null && claim.meta.json != "null")
		target.meta = claim.meta;
	return true;
}

UserMessageOrigin classifyUserMessageOrigin(Head)(const ref Head head, string systemKeyword, int parentTid = 0)
{
	import std.exception : enforce;

	alias Kind = UserMessageOrigin.Kind;
	enforce(head.native_origin.isNull || head.native_origin.get != "human",
		"native_origin must describe a nonhuman origin");

	@JSONPartial static struct Meta
	{
		string label;
		@JSONOptional int tid;
		@JSONOptional string[string] vars;
		@JSONOptional Nullable!string bodyVar;
	}

	if (head.meta.json !is null && head.meta.json != "null")
	{
		auto metas = translatedEventAs!(Meta[])(head.meta.json);
		auto meta = metas[0];
		auto kind = knownSystemMessageLabelKind(meta.label);
		auto origin = UserMessageOrigin(Kind.cydoSystem, kind,
			label: systemMessageLabelWithTid(meta.label, meta.tid), hasEvidence: true);
		if ((kind == KnownSystemMessageKind.sessionStart || kind == KnownSystemMessageKind.questionFromTask
			|| kind == KnownSystemMessageKind.subTaskResults) && !meta.bodyVar.isNull)
			if (auto body = meta.bodyVar.get in meta.vars)
				origin.body = *body;
		if (metas.length > 1)
			origin.label ~= ", " ~ metas[1 .. $].map!(part => systemMessageLabelWithTid(part.label, part.tid)).join(", ");
		return origin;
	}

	bool synthetic = head.is_meta || head.is_synthetic || head.isCompactSummary
		|| !head.parent_tool_use_id.isNull || head.is_sidechain;
	// Legacy framing can include entry-point instructions in its rendered body.
	string subject;
	KnownSystemMessageMatch match;
	auto text = messageText(head);
	string framingKeyword;
	foreach (keyword; systemKeyword == "SYSTEM" ? ["SYSTEM"] : [systemKeyword, "SYSTEM"])
		if (tryExtractSubject(keyword, text, subject) && tryKnownSystemMessageMatch(subject, match))
		{
			framingKeyword = keyword;
			break;
		}
	if (framingKeyword.length)
	{
		auto parts = splitMailboxSystemMessages(framingKeyword, text);
		ParsedSystemFraming framing;
		tryParseSystemFraming(framingKeyword, parts is null ? text : parts[0], framing);
		auto origin = UserMessageOrigin(Kind.cydoSystem, Nullable!KnownSystemMessageKind(match.kind),
			label: systemMessageLabelWithTid(match.label, systemMessageSourceTid(match, framing.body, parentTid)),
			hasEvidence: synthetic || !head.native_origin.isNull);
		if (match.kind == KnownSystemMessageKind.questionFromTask || match.kind == KnownSystemMessageKind.subTaskResults)
			origin.body = framing.body;

		if (parts !is null)
		{
			string[] labels = [origin.label];
			foreach (part; parts[1 .. $])
			{
				string partSubject;
				KnownSystemMessageMatch partMatch;
				auto recognized = tryExtractSubject(framingKeyword, part, partSubject) &&
					tryKnownSystemMessageMatch(partSubject, partMatch);
				assert(recognized);
				ParsedSystemFraming partFraming;
				tryParseSystemFraming(framingKeyword, part, partFraming);
				auto sourceTid = systemMessageSourceTid(partMatch, partFraming.body, parentTid);
				labels ~= systemMessageLabelWithTid(partMatch.label, sourceTid);
			}
			origin.label = labels.join(", ");
		}
		return origin;
	}
	if (synthetic)
		return UserMessageOrigin(Kind.synthetic, hasEvidence: true);
	if (!head.native_origin.isNull)
		return UserMessageOrigin(Kind.agentInjected, nativeKind: head.native_origin.get, hasEvidence: true);
	return UserMessageOrigin(Kind.human);
}

@("User message origin resolves every canonical CyDo metadata label")
unittest
{
	import std.traits : EnumMembers;
	import cydo.foundation.system.known_messages : sampleKnownSystemMessageSubject;
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
	foreach (kind; EnumMembers!KnownSystemMessageKind)
	{
		auto meta = normalizer.buildKnownSystemMessageMeta(kind, sampleKnownSystemMessageSubject(kind));
		auto head = UserMessageOriginHead(meta: JSONFragment(toJson([meta])));
		auto origin = classifyUserMessageOrigin(head, "CYDO");
		assert(origin.kind == UserMessageOrigin.Kind.cydoSystem && origin.systemKind == kind, meta.label);
	}

	auto meta = normalizer.buildKnownSystemMessageMeta(KnownSystemMessageKind.subTaskResults,
		"Answer to your question 42");
	auto head = UserMessageOriginHead(meta: JSONFragment(toJson([meta])));
	assert(classifyUserMessageOrigin(head, "CYDO").systemKind == KnownSystemMessageKind.subTaskResults, meta.label);
}

@("User message origin preserves unknown CyDo metadata")
unittest
{
	auto head = UserMessageOriginHead(meta: JSONFragment(`[{"label":"Custom system message"}]`),
		is_synthetic: true, native_origin: Nullable!string("peer"),
		text: JSONFragment(`"[CYDO: Session start: blank]"`));
	auto origin = classifyUserMessageOrigin(head, "CYDO");
	assert(origin.kind == UserMessageOrigin.Kind.cydoSystem);
	assert(origin.systemKind.isNull);
}

@("User message origin recovers session start body from the designated metadata variable")
unittest
{
	auto head = UserMessageOriginHead(
		meta: JSONFragment(`[{"label":"Session start: blank","bodyVar":"prompt","vars":{"prompt":"Typed request","body":"Other text"}}]`),
		text: JSONFragment(`"[CYDO: Session start: blank]\n\nEntry-point instructions\n\nTyped request\n\n[/CYDO]"`));
	auto origin = classifyUserMessageOrigin(head, "CYDO");
	assert(origin.kind == UserMessageOrigin.Kind.cydoSystem);
	assert(origin.systemKind == KnownSystemMessageKind.sessionStart);
	assert(origin.body == "Typed request");

	head.meta = JSONFragment(`[{"label":"Session start: blank","bodyVar":"prompt","vars":{"body":"Other text"}}]`);
	assert(classifyUserMessageOrigin(head, "CYDO").body is null);
}

@("User message origin recognizes legacy session start framing without recovering its rendered body")
unittest
{
	auto head = UserMessageOriginHead(
		text: JSONFragment(`"[CYDO: Session start: blank]\n\nEntry-point instructions\n\nTyped request\n\n[/CYDO]"`));
	auto origin = classifyUserMessageOrigin(head, "CYDO");
	assert(origin.kind == UserMessageOrigin.Kind.cydoSystem);
	assert(origin.systemKind == KnownSystemMessageKind.sessionStart);
	assert(origin.body is null);
	assert(classifyUserMessageOrigin(head, "SYSTEM").kind == UserMessageOrigin.Kind.human);
}

@("User message origin recognizes each synthetic flag separately")
unittest
{
	foreach (head; [
		UserMessageOriginHead(is_meta: true),
		UserMessageOriginHead(is_synthetic: true),
		UserMessageOriginHead(isCompactSummary: true),
		UserMessageOriginHead(parent_tool_use_id: Nullable!string("tool-1")),
		UserMessageOriginHead(is_sidechain: true),
	])
		assert(classifyUserMessageOrigin(head, "CYDO").kind == UserMessageOrigin.Kind.synthetic);
}

@("User message origin preserves the native injection kind")
unittest
{
	auto head = UserMessageOriginHead(native_origin: Nullable!string("task-notification"));
	auto origin = classifyUserMessageOrigin(head, "CYDO");
	assert(origin.kind == UserMessageOrigin.Kind.agentInjected);
	assert(origin.nativeKind == "task-notification");
}

@("User message origin preserves empty string signals and skips null fields")
unittest
{
	alias Kind = UserMessageOrigin.Kind;
	foreach (fixture; [
		`{"meta":null,"native_origin":"peer","parent_tool_use_id":null,"text":null}`,
		`{"meta":null,"native_origin":"","parent_tool_use_id":null,"content":null}`,
	])
	{
		auto head = translatedEventAs!UserMessageOriginHead(fixture);
		auto origin = classifyUserMessageOrigin(head, "CYDO");
		assert(!head.native_origin.isNull && origin.kind == Kind.agentInjected, fixture);
		assert(origin.nativeKind == head.native_origin.get, fixture);
	}

	auto head = translatedEventAs!UserMessageOriginHead(
		`{"parent_tool_use_id":"","native_origin":"peer"}`);
	assert(classifyUserMessageOrigin(head, "CYDO").kind == Kind.synthetic);
	head = translatedEventAs!UserMessageOriginHead(
		`{"meta":null,"parent_tool_use_id":null,"native_origin":null}`);
	assert(classifyUserMessageOrigin(head, "CYDO").kind == Kind.human);

	head = translatedEventAs!UserMessageOriginHead(
		`{"meta":[{"label":""}],"native_origin":"peer"}`);
	auto origin = classifyUserMessageOrigin(head, "CYDO");
	assert(origin.kind == Kind.cydoSystem && origin.systemKind.isNull);

	head.meta = JSONFragment(`[{"label":"Session start: blank","bodyVar":"","vars":{"":"Typed text"}}]`);
	assert(classifyUserMessageOrigin(head, "CYDO").body == "Typed text");
	head.meta = JSONFragment(`[{"label":"Session start: blank","bodyVar":null,"vars":null}]`);
	assert(classifyUserMessageOrigin(head, "CYDO").body is null);
}

@("User message origin treats plain text without origin signals as human")
unittest
{
	auto head = UserMessageOriginHead(text: JSONFragment(`"<task-notification>Quoted example</task-notification>"`));
	assert(classifyUserMessageOrigin(head, "CYDO").kind == UserMessageOrigin.Kind.human);
}

@("User message origin prioritizes legacy framing over synthetic flags and native origin")
unittest
{
	auto head = UserMessageOriginHead(is_meta: true, native_origin: Nullable!string("peer"),
		text: JSONFragment(`"[CYDO: Session start: blank]"`));
	assert(classifyUserMessageOrigin(head, "CYDO").kind == UserMessageOrigin.Kind.cydoSystem);

	head.text = JSONFragment.init;
	assert(classifyUserMessageOrigin(head, "CYDO").kind == UserMessageOrigin.Kind.synthetic);
}

@("User origin combines the labels of mailbox deliveries")
unittest
{
	import cydo.foundation.system.framing : wrapSystemMessage;

	auto text = wrapSystemMessage("SYSTEM", "Question from task 42 (qid=7)", "Should I retry?")
		~ wrapSystemMessage("SYSTEM", "Sub-task results", "Build passed.");
	auto head = UserMessageOriginHead(text: JSONFragment(toJson(text)));
	foreach (meta; [null, `[{"label":"Question from task","tid":42,"bodyVar":"message","vars":{"message":"Should I retry?"}},{"label":"Sub-task results"}]`])
	{
		head.meta = JSONFragment(meta);
		auto origin = classifyUserMessageOrigin(head, "SYSTEM");
		assert(origin.kind == UserMessageOrigin.Kind.cydoSystem);
		assert(origin.systemKind == KnownSystemMessageKind.questionFromTask);
		assert(origin.body == "Should I retry?");
		assert(origin.label == "Question from task 42, Sub-task results");
	}
}

@("Chip-bearing metadata and framing produce the same suggestion label")
unittest
{
	import cydo.foundation.system.known_messages : followUpFromParentSubject, questionFromTaskSubject,
		subTaskWaitingForAnswerSubject, wrapKnownSystemMessage;
	import cydo.protocol : AnswerResult;
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

	alias Kind = KnownSystemMessageKind;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
	struct Case
	{
		Kind kind;
		string subject, body;
		int tid, explicitTid;
	}
	enum answer = "Answer to your question 3";
	foreach (test; [
		Case(Kind.questionFromTask, questionFromTaskSubject(7, 3), "Question", 7),
		Case(Kind.followUpFromParent, followUpFromParentSubject(4), "Follow-up", 5, 5),
		Case(Kind.subTaskWaitingForAnswer, subTaskWaitingForAnswerSubject("Child", 6, 3), "Waiting", 6),
		Case(Kind.subTaskResults, answer, answer ~ "\n"
			~ toJson(AnswerResult("answered", 8, 3, null, "Answer", null)), 8, 8),
		Case(Kind.subTaskResults, answer, answer ~ "\nMalformed", 0),
	])
	{
		auto meta = normalizer.buildKnownSystemMessageMeta(test.kind, test.subject, tid: test.explicitTid);
		assert(meta.tid == test.tid);
		assert(knownSystemMessageLabelKind(meta.label) == test.kind);
		auto text = wrapKnownSystemMessage("SYSTEM", test.kind, test.body, test.subject);
		auto head = UserMessageOriginHead(text: JSONFragment(toJson(text)));
		auto fromText = classifyUserMessageOrigin(head, "SYSTEM", 5);
		head.meta = JSONFragment(toJson([meta]));
		auto fromMeta = classifyUserMessageOrigin(head, "SYSTEM", 5);
		assert(fromMeta.label == fromText.label);
	}
}

@("Mailbox bundle origin preserves the first delivery kind and body")
unittest
{
	import std.file : readText;

	import cydo.domain.task_types.definition : substituteVars;
	import cydo.foundation.system.known_messages : followUpFromParentSubject, questionFromTaskSubject,
		wrapKnownSystemMessage;
	import cydo.foundation.testing : repositoryTestPath;
	import cydo.protocol : AnswerResult, ContentBlock, CydoMeta;
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

	alias Kind = KnownSystemMessageKind;
	enum keyword = "SYSTEM";
	enum question = "Should I retry?";
	enum answerSubject = "Answer to your question 3";
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);

	struct Delivery
	{
		Kind kind;
		ContentBlock block;
		CydoMeta meta;
	}

	Delivery delivery(Kind kind, string subject, string body,
		string[string] vars = null, string bodyVar = null)
	{
		auto wrapped = wrapKnownSystemMessage(keyword, kind, body, subject);
		return Delivery(kind, ContentBlock("text", wrapped),
			normalizer.buildKnownSystemMessageMeta(kind, subject, vars, bodyVar));
	}

	auto followUpVars = ["message": "Please continue.", "qid": "2"];
	auto questionVars = ["message": question, "qid": "3"];
	auto deliveries = [
		delivery(Kind.followUpFromParent, followUpFromParentSubject(2),
			substituteVars(readText(repositoryTestPath("defs/prompts/follow_up_from_parent.md")), followUpVars),
			["message": followUpVars["message"]], "message"),
		delivery(Kind.questionFromTask, questionFromTaskSubject(7, 3),
			substituteVars(readText(repositoryTestPath("defs/prompts/question_from_task.md")), questionVars),
			["message": question], "message"),
		delivery(Kind.subTaskResults, answerSubject,
			answerSubject ~ "\n" ~ toJson(AnswerResult("answered", 8, 3, null, "Please retry.", null))),
	];

	foreach (index, first; deliveries)
	{
		auto next = deliveries[(index + 1) % deliveries.length];
		auto single = UserMessageOriginHead(content: JSONFragment(toJson([first.block])));
		auto bundle = UserMessageOriginHead(content: JSONFragment(toJson([first.block, next.block])));

		void assertFirstOrigin()
		{
			auto standalone = classifyUserMessageOrigin(single, keyword);
			auto bundled = classifyUserMessageOrigin(bundle, keyword);
			assert(standalone.kind == UserMessageOrigin.Kind.cydoSystem, first.meta.label);
			assert(standalone.systemKind == first.kind, first.meta.label);
			assert(bundled.kind == standalone.kind, first.meta.label);
			assert(bundled.systemKind == standalone.systemKind, first.meta.label);
			assert(bundled.body == standalone.body, first.meta.label);
			assert(bundled.label != standalone.label, first.meta.label);
		}

		assertFirstOrigin();

		single.meta = JSONFragment(toJson([first.meta]));
		first.meta.text = first.block.text;
		next.meta.text = next.block.text;
		bundle.meta = JSONFragment(toJson([first.meta, next.meta]));
		assertFirstOrigin();
	}
}
