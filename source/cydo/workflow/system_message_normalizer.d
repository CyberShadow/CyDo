module cydo.workflow.system_message_normalizer;

import std.logger : warningf;
import std.typecons : Nullable, nullable;

import cydo.foundation.json : jsonParse, toJson;

import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef, byName;
import cydo.foundation.system.framing : CompiledTemplate, ParsedSystemFraming,
	compileTemplate, stripTaskSystemPromptWrapper, tryExtractSubject,
	tryMatchTemplate, tryParseSystemFraming;
import cydo.foundation.system.known_messages : KnownSystemMessageKind,
	KnownSystemMessageMatch, splitMailboxSystemMessages, systemMessageSubject, tryKnownSystemMessageMatch;
import cydo.protocol : AnswerResult, CydoMeta, CydoMetaSeverity, QuestionEvent, QuestionEventRef, translatedEventAs;
version (unittest) import cydo.protocol : translatedEventHead, translatedEventParses;
import cydo.protocol.user_event : UserEventInput, messageText;

package(cydo):

struct SystemMessageNormalizerHost
{
	string delegate() systemKeyword;
	string delegate(int tid) projectPathForTask;
	int delegate(int tid) parentTid;
	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
	string delegate(string templateName, string projectPath) loadTemplateText;
}

CydoMeta buildCydoMeta(string label, string[string] vars = null,
	string bodyVar = null, bool bodyMarkdown = false, CydoMetaSeverity severity = CydoMetaSeverity.none)
{
	return CydoMeta(label, vars, bodyVar, bodyMarkdown, severity);
}

int systemMessageSourceTid(ref const KnownSystemMessageMatch match, string body, int parentTid)
{
	import std.string : indexOf;

	if (!match.tid.isNull)
		return match.tid.get;
	if (match.kind == KnownSystemMessageKind.followUpFromParent)
		return parentTid;
	if (match.kind == KnownSystemMessageKind.subTaskResults && !match.qid.isNull)
	{
		auto newline = body.indexOf('\n');
		if (newline >= 0)
			try
				return jsonParse!AnswerResult(body[cast(size_t) newline + 1 .. $]).tid;
			catch (Exception)
				return 0;
	}
	return 0;
}

Nullable!QuestionEventRef questionSourceEvent(ref const KnownSystemMessageMatch match)
{
	if (match.qid.isNull) return Nullable!QuestionEventRef.init;
	switch (match.kind)
	{
	case KnownSystemMessageKind.questionFromTask:
	case KnownSystemMessageKind.followUpFromParent:
	case KnownSystemMessageKind.subTaskWaitingForAnswer:
		return nullable(QuestionEventRef(match.qid.get, QuestionEvent.question_sent));
	case KnownSystemMessageKind.subTaskResults:
		return nullable(QuestionEventRef(match.qid.get, QuestionEvent.answer_sent));
	default:
		return Nullable!QuestionEventRef.init;
	}
}

class SystemMessageNormalizer
{
private:
	SystemMessageNormalizerHost host_;
	CompiledTemplate[string] compiledTemplateCache_;

public:
	this(SystemMessageNormalizerHost host)
	{
		host_ = host;
	}

	CydoMeta buildKnownSystemMessageMeta(KnownSystemMessageKind kind,
		string subject = null, string[string] vars = null, string bodyVar = null, int tid = 0)
	{
		auto resolvedSubject = subject.length > 0 ? subject : systemMessageSubject(kind);
		KnownSystemMessageMatch match;
		auto label = tryKnownSystemMessageMatch(resolvedSubject, match)
			? match.label
			: resolvedSubject;
		auto meta = buildCydoMeta(label, vars, bodyVar, bodyVar.length != 0 && bodyMarkdownForKind(kind));
		meta.tid = tid == 0 ? systemMessageSourceTid(match, null, 0) : tid;
		meta.source_event = questionSourceEvent(match);
		return meta;
	}

	string normalizeKnownSystemMessageMeta(string translated, int tid = -1)
	{
		auto event = translatedEventAs!UserEventInput(translated);
		auto meta = replayMetaJson(event, tid);
		return meta is null ? translated : translated[0 .. $ - 1] ~ `,"meta":` ~ meta ~ `}`;
	}

	string replayMetaJson(ref const UserEventInput event, int tid = -1)
	{
		if (event.meta.json !is null || event.type != "item/started" ||
			event.item_type != "user_message")
			return null;
		auto text = messageText(event);
		if (auto parts = splitMailboxSystemMessages(host_.systemKeyword(), text))
		{
			CydoMeta[] metas;
			foreach (part; parts)
			{
				auto normalized = normalizedMeta(tid, part);
				assert(!normalized.isNull);
				auto meta = normalized.get;
				meta.text = part;
				metas ~= meta;
			}
			return toJson(metas);
		}
		auto meta = normalizedMeta(tid, text);
		return meta.isNull ? null : toJson([meta.get]);
	}

private:
	bool tryExtractSystemMessageSubject(string text, out string subject)
	{
		return tryExtractSubject(host_.systemKeyword(), text, subject);
	}

	/// Return the template variable name that holds the body content for a given
	/// kind, or null if the kind produces label-only meta.
	static string bodyVarForKind(KnownSystemMessageKind kind)
	{
		switch (kind)
		{
		case KnownSystemMessageKind.taskPrompt:
		case KnownSystemMessageKind.sessionStart:
		case KnownSystemMessageKind.handoff:
			return "task_description";
		case KnownSystemMessageKind.followUpFromParent:
		case KnownSystemMessageKind.questionFromTask:
		case KnownSystemMessageKind.waitEndedByUser:
			return "message";
		case KnownSystemMessageKind.subTaskWaitingForAnswer:
			return "question";
		default:
			return null;
		}
	}

	/// Whether the body of a known-system-message of this kind should be rendered
	/// as Markdown.
	///
	/// Rule: Markdown for content originating from an LLM/agent or a .md prompt
	/// file; plain text for content typed by the user. `sessionStart` and
	/// `waitEndedByUser` are the kinds whose body is user-typed (the user's message
	/// wrapped into a system message); everything else carries agent-generated content.
	/// Undo uses this distinction to recover plain-text bodies from framed rows.
	static bool bodyMarkdownForKind(KnownSystemMessageKind kind)
	{
		final switch (kind)
		{
		case KnownSystemMessageKind.taskPrompt:
		case KnownSystemMessageKind.followUpFromParent:
		case KnownSystemMessageKind.questionFromTask:
		case KnownSystemMessageKind.subTaskWaitingForAnswer:
		case KnownSystemMessageKind.handoff:
		case KnownSystemMessageKind.approveRetry:
		case KnownSystemMessageKind.backgroundWorkReminder:
			return true;
		case KnownSystemMessageKind.sessionStart:
		case KnownSystemMessageKind.waitEndedByUser:
			return false;
		case KnownSystemMessageKind.missingRequiredOutputs:
		case KnownSystemMessageKind.diskCleanupRequest:
		case KnownSystemMessageKind.worktreeBranchRequest:
		case KnownSystemMessageKind.subTaskResults:
		case KnownSystemMessageKind.restartNudge:
		case KnownSystemMessageKind.memoryKillResume:
		case KnownSystemMessageKind.waitEnded:
		case KnownSystemMessageKind.waitEndedByMessage:
		case KnownSystemMessageKind.postCompactionTaskModeReminder:
		case KnownSystemMessageKind.modeSwitch:
		case KnownSystemMessageKind.abortedToolCallCorrection:
			return false;
		}
	}

	/// Resolve (sourceType, edgeName) → prompt-template path using the same
	/// project-scoped task-type config the renderer used.
	/// Returns null when the edge can't be resolved (renamed/removed/legacy).
	string resolveEdgePromptTemplate(string projectPath, KnownSystemMessageKind kind,
		string sourceType, string edgeName)
	{
		switch (kind)
		{
		case KnownSystemMessageKind.taskPrompt:
			if (sourceType.length == 0 || edgeName.length == 0)
				return null;
			auto parentDef = host_.taskTypesForProject(projectPath).byName(sourceType);
			if (parentDef is null)
				return null;
			auto edge = parentDef.creatable_tasks.byName(edgeName);
			return edge !is null ? edge.prompt_template : null;

		case KnownSystemMessageKind.sessionStart:
			if (edgeName.length == 0)
				return null;
			auto ep = host_.entryPointsForProject(projectPath).byName(edgeName);
			return ep !is null ? ep.prompt_template : null;

		case KnownSystemMessageKind.handoff:
		case KnownSystemMessageKind.modeSwitch:
			if (sourceType.length == 0 || edgeName.length == 0)
				return null;
			auto srcDef = host_.taskTypesForProject(projectPath).byName(sourceType);
			if (srcDef is null)
				return null;
			if (edgeName == "on_yield")
				return srcDef.on_yield.prompt_template;
			if (auto contP = edgeName in srcDef.continuations)
				return contP.prompt_template;
			return null;

		case KnownSystemMessageKind.followUpFromParent:
			return "prompts/follow_up_from_parent.md";

		case KnownSystemMessageKind.questionFromTask:
			return "prompts/question_from_task.md";

		case KnownSystemMessageKind.subTaskWaitingForAnswer:
			return "prompts/sub_task_waiting_for_answer.md";

		case KnownSystemMessageKind.waitEndedByUser:
			return "prompts/wait_until_message.md";

		default:
			return null;
		}
	}

	/// Reverse-extract meta from a known-system-message user event by matching
	/// the rendered body against the template that produced it.
	/// tid is used to look up the project path for template resolution.
	Nullable!CydoMeta normalizedMeta(int tid, string text)
	{
		string subject;
		KnownSystemMessageMatch match;
		if (!tryExtractSystemMessageSubject(text, subject) ||
			!tryKnownSystemMessageMatch(subject, match))
			return Nullable!CydoMeta.init;

		ParsedSystemFraming framing;
		auto parsed = tryParseSystemFraming(host_.systemKeyword(), text, framing);
		auto parentTid = match.kind == KnownSystemMessageKind.followUpFromParent ? host_.parentTid(tid) : 0;
		auto meta = CydoMeta(match.label, tid: systemMessageSourceTid(match, framing.body, parentTid),
			source_event: questionSourceEvent(match));
		auto bodyVar = bodyVarForKind(match.kind);
		if (bodyVar is null || !parsed)
			return nullable(meta);

		// The user's own text is never preceded by task prompt framing.
		auto inner = match.kind == KnownSystemMessageKind.waitEndedByUser
			? framing.body : stripTaskSystemPromptWrapper(framing.body);

		auto projectPath = host_.projectPathForTask(tid);
		auto templatePath = resolveEdgePromptTemplate(projectPath, match.kind,
			match.sourceType, match.edgeName);
		if (templatePath.length == 0)
			return nullable(meta);

		auto templateText = host_.loadTemplateText(templatePath, projectPath);
		if (templateText.length == 0)
		{
			warningf("template '%s' not found on prompt search path; falling back to label-only meta",
				templatePath);
			return nullable(meta);
		}

		if (templateText !in compiledTemplateCache_)
			compiledTemplateCache_[templateText] = compileTemplate(templateText);
		auto compiled = compiledTemplateCache_[templateText];

		string[string] vars;
		if (!tryMatchTemplate(compiled, inner, vars))
			return nullable(meta);

		string[string] bodyVars;
		if (auto value = bodyVar in vars)
			bodyVars[bodyVar] = *value;

		meta.vars = bodyVars;
		meta.bodyVar = bodyVar;
		meta.bodyMarkdown = bodyMarkdownForKind(match.kind);
		return nullable(meta);
	}
}

@("system message normalization uses outer event fields and metadata")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.foundation.system.known_messages : wrapKnownSystemMessage;

	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM"));
	enum kind = KnownSystemMessageKind.postCompactionTaskModeReminder;
	auto text = toJson(wrapKnownSystemMessage("SYSTEM", kind, "Task instructions"));
	auto body = `{"pending":false,"text":` ~ text;

	auto tool = body ~ `,"item_type":"tool_use","input":{"type":"item/started","item_type":"user_message"},`
		~ `"type":"item/started"}`;
	auto before = translatedEventParses;
	assert(normalizer.normalizeKnownSystemMessageMeta(tool) == tool);
	assert(translatedEventParses == before + 1);

	foreach (type; [`"item/started"`, `"item\/started"`])
	{
		auto user = body ~ `,"item_type":"user_message","input":{"meta":{"label":"decoy"}},"type":` ~ type ~ "}";
		auto normalized = normalizer.normalizeKnownSystemMessageMeta(user);
		assert(translatedEventHead(normalized).meta.json == toJson([normalizer.buildKnownSystemMessageMeta(kind)]));
	}

	auto withMeta = body ~ `,"item_type":"user_message","meta":[{"label":"existing"}],"type":"item/started"}`;
	assert(normalizer.normalizeKnownSystemMessageMeta(withMeta) == withMeta);
	assertThrown!AssertError(normalizer.normalizeKnownSystemMessageMeta(withMeta[0 .. $ - 1]));
}

@("Outline selection commutes with replay normalization")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.domain.tasks.outline_text : selectOutlineUser;
	import cydo.foundation.system.known_messages : followUpFromParentSubject, wrapKnownSystemMessage;
	import cydo.protocol.user_event : replayedMeta;

	bool hasTemplate = true;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		parentTid: (int tid) => 5,
		loadTemplateText: (string name, string project) {
			assert(name == "prompts/follow_up_from_parent.md", name);
			return hasTemplate ? "Context: {{ message }}" : "";
		}));
	enum reminderKind = KnownSystemMessageKind.postCompactionTaskModeReminder;
	auto reminder = wrapKnownSystemMessage("SYSTEM", reminderKind, "Private fixture");
	auto followUp = "[SYSTEM: " ~ followUpFromParentSubject(1) ~ "]\n\nContext: Follow-up details\n\n[/SYSTEM]";
	auto quoted = toJson(reminder);
	auto blocks = `[{"type":"text","text":` ~ quoted ~ "}]";
	auto label = systemMessageSubject(reminderKind);
	auto reminderMeta = toJson([CydoMeta(label)]);
	enum followUpLabel = "Follow-up from parent task";
	auto legacyFollowUpMeta = CydoMeta(followUpLabel, ["message": "Follow-up details"], "message", true, tid: 5);
	auto followUpSource = nullable(QuestionEventRef(1, QuestionEvent.question_sent));
	auto normalizedFollowUpMeta = legacyFollowUpMeta;
	normalizedFollowUpMeta.source_event = followUpSource;
	enum header = `{"type":"item/started","item_type":"user_message",`;

	struct Case
	{
		string fields, appendedMeta, body, label;
		bool labelIsPreview, missingTemplate;
	}

	foreach (test; [
		Case(`"meta":null,"content":` ~ blocks, null, reminder),
		Case(`"meta":` ~ toJson([legacyFollowUpMeta]) ~ `,"content":` ~ blocks, null, "Follow-up details", followUpLabel ~ " 5"),
		Case(`"text":` ~ quoted, reminderMeta, label, label, true),
		Case(`"pending":true,"text":` ~ quoted),
		Case(`"result":` ~ quoted, reminderMeta, label, label, true),
		Case(`"delta_type":"text_delta","content":` ~ quoted, reminderMeta, label, label, true),
		Case(`"message":{"content":` ~ quoted ~ "}", reminderMeta, label, label, true),
		Case(`"params":{"item":{"text":` ~ toJson(followUp) ~ "}}", toJson([normalizedFollowUpMeta]), "Follow-up details", followUpLabel ~ " 5"),
		Case(`"content":` ~ blocks, reminderMeta, label, label, true),
		Case(`"message":{"content":` ~ blocks ~ "}", reminderMeta, label, label, true),
		Case(`"text":"Plain text","content":` ~ blocks, null, reminder),
		Case(`"text":` ~ toJson(followUp), toJson([CydoMeta(followUpLabel, tid: 5, source_event: followUpSource)]), followUpLabel ~ " 5", followUpLabel ~ " 5", true, true),
	])
	{
		hasTemplate = !test.missingTemplate;
		auto original = header ~ test.fields ~ "}";
		auto expected = test.appendedMeta is null ? original :
			header ~ test.fields ~ `,"meta":` ~ test.appendedMeta ~ "}";
		auto framed = normalizer.normalizeKnownSystemMessageMeta(original);
		assert(framed == expected, test.fields);
		auto input = jsonParse!UserEventInput(original);
		auto withMeta = jsonParse!UserEventInput(framed);
		auto selected = selectOutlineUser(input, replayedMeta(input, normalizer.replayMetaJson(input)));
		assert(selected == selectOutlineUser(withMeta, withMeta.meta), test.fields);
		assert(selected.text == test.body && selected.label == test.label &&
			selected.labelIsPreview == test.labelIsPreview, test.fields);
	}

	auto receiptEvent = header ~ `"text":` ~ quoted ~ "}";
	auto receiptEnvelope = `{"unconfirmedUserEvent":` ~ receiptEvent ~ "}";
	assert(normalizer.normalizeKnownSystemMessageMeta(receiptEnvelope) == receiptEnvelope);
	auto receipt = jsonParse!UserEventInput(receiptEvent);
	auto selected = selectOutlineUser(receipt, receipt.meta, true);
	assert(selected.text == reminder && selected.label.length == 0);
}

@("Mailbox metadata round-trips with preserved and flattened content blocks")
unittest
{
	import std.array : join;
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.system.known_messages : followUpFromParentSubject, questionFromTaskSubject,
		wrapKnownSystemMessage;
	import cydo.protocol : AnswerResult, ContentBlock, ItemStartedEvent;

	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		parentTid: (int tid) => 5,
		loadTemplateText: (string name, string project) {
			assert(name == "prompts/question_from_task.md" || name == "prompts/follow_up_from_parent.md");
			return name == "prompts/question_from_task.md"
				? "[SYSTEM: Project note]\nContext: {{ message }}" : "Context: {{ message }}";
		}));
	alias Kind = KnownSystemMessageKind;
	enum answerSubject = "Answer to your question 3";
	enum verifierQuestion = "Question\n\n[/SYSTEM]\n[SYSTEM: Project note]\nVerifier body";
	auto blocks = [
		wrapKnownSystemMessage("SYSTEM", Kind.questionFromTask,
			"[SYSTEM: Project note]\nContext: " ~ verifierQuestion, questionFromTaskSubject(7, 3)),
		wrapKnownSystemMessage("SYSTEM", Kind.followUpFromParent, "Context: Follow-up", followUpFromParentSubject(4)),
		wrapKnownSystemMessage("SYSTEM", Kind.subTaskResults, answerSubject ~ "\n"
			~ toJson(AnswerResult("answered", 8, 3, null, "Answer", null)), answerSubject),
		wrapKnownSystemMessage("SYSTEM", Kind.subTaskResults, "Batch results"),
		wrapKnownSystemMessage("SYSTEM", Kind.subTaskResults, "Failed question"),
		wrapKnownSystemMessage("SYSTEM", Kind.questionFromTask, null, questionFromTaskSubject(9, 5)),
	];
	auto sentMetas = [
		normalizer.buildKnownSystemMessageMeta(Kind.questionFromTask, questionFromTaskSubject(7, 3),
			["message": verifierQuestion], "message"),
		normalizer.buildKnownSystemMessageMeta(Kind.followUpFromParent, followUpFromParentSubject(4),
			["message": "Follow-up"], "message", 5),
		normalizer.buildKnownSystemMessageMeta(Kind.subTaskResults, answerSubject, tid: 8),
		normalizer.buildKnownSystemMessageMeta(Kind.subTaskResults),
		normalizer.buildKnownSystemMessageMeta(Kind.subTaskResults),
		normalizer.buildKnownSystemMessageMeta(Kind.questionFromTask, questionFromTaskSubject(9, 5)),
	];
	alias Event = QuestionEvent;
	auto expectedSources = [
		nullable(QuestionEventRef(3, Event.question_sent)),
		nullable(QuestionEventRef(4, Event.question_sent)),
		nullable(QuestionEventRef(3, Event.answer_sent)),
		Nullable!QuestionEventRef.init,
		Nullable!QuestionEventRef.init,
		nullable(QuestionEventRef(5, Event.question_sent)),
	];
	ContentBlock[] content;
	foreach (index, text; blocks)
	{
		content ~= ContentBlock("text", text);
		assert(sentMetas[index].source_event == expectedSources[index]);
		sentMetas[index].text = text;
	}
	foreach (representation; [content, [ContentBlock("text", blocks.join(""))],
		[ContentBlock("text", blocks.join("\n"))], [ContentBlock("text", blocks.join("\n\n"))]])
	{
		auto event = ItemStartedEvent(item_type: "user_message", content: representation);
		auto input = jsonParse!UserEventInput(toJson(event));
		assert(normalizer.replayMetaJson(input, 1) == toJson(sentMetas));
	}
}

@("Standalone mailbox replay preserves live task and question event metadata")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.system.known_messages : followUpFromParentSubject, questionFromTaskSubject,
		subTaskWaitingForAnswerSubject, wrapKnownSystemMessage;
	import cydo.protocol : AnswerResult, ItemStartedEvent;

	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		parentTid: (int tid) => 5,
		projectPathForTask: (int tid) => "",
		loadTemplateText: (string name, string project) => "{{ message }}"));
	alias Kind = KnownSystemMessageKind;
	alias Event = QuestionEvent;
	enum answer = "Answer to your question 3";
	enum answerLabel = "Answer to your question 3 from task";

	struct Case
	{
		Kind kind;
		string subject, body;
		CydoMeta expectedReplay;
		int explicitTid;
	}

	foreach (test; [
		Case(Kind.questionFromTask, questionFromTaskSubject(7, 3), "Question",
			CydoMeta("Question from task", ["message": "Question"], "message", true,
				tid: 7, source_event: nullable(QuestionEventRef(3, Event.question_sent)))),
		Case(Kind.followUpFromParent, followUpFromParentSubject(4), "Follow-up",
			CydoMeta("Follow-up from parent task", ["message": "Follow-up"], "message", true,
				tid: 5, source_event: nullable(QuestionEventRef(4, Event.question_sent))), 5),
		Case(Kind.subTaskWaitingForAnswer, subTaskWaitingForAnswerSubject("Child", 6, 3), "Waiting",
			CydoMeta("Question pending from sub-task", bodyVar: "question", bodyMarkdown: true,
				tid: 6, source_event: nullable(QuestionEventRef(3, Event.question_sent)))),
		Case(Kind.subTaskResults, answer, answer ~ "\n"
			~ toJson(AnswerResult("answered", 8, 3, null, "Answer", null)),
			CydoMeta(answerLabel, tid: 8, source_event: nullable(QuestionEventRef(3, Event.answer_sent))), 8),
		Case(Kind.subTaskResults, answer, answer ~ "\nMalformed",
			CydoMeta(answerLabel, source_event: nullable(QuestionEventRef(3, Event.answer_sent)))),
		Case(Kind.subTaskResults, null, "Failed question delivery", CydoMeta("Sub-task results")),
		Case(Kind.subTaskResults, null, "Batch complete", CydoMeta("Sub-task results")),
	])
	{
		const expected = test.expectedReplay;
		auto live = normalizer.buildKnownSystemMessageMeta(test.kind, test.subject, tid: test.explicitTid);
		assert(live == CydoMeta(expected.label, tid: expected.tid, source_event: expected.source_event), test.body);
		auto text = wrapKnownSystemMessage("SYSTEM", test.kind, test.body, test.subject);
		auto input = jsonParse!UserEventInput(toJson(ItemStartedEvent(item_type: "user_message", text: text)));
		auto replay = normalizer.replayMetaJson(input, 1);
		assert(replay == toJson([test.expectedReplay]), replay);
	}
}

@("live system message metadata distinguishes plain prompts from Markdown deliveries")
unittest
{
	import std.traits : EnumMembers;

	alias Kind = KnownSystemMessageKind;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost.init);
	foreach (kind; EnumMembers!KnownSystemMessageKind)
	{
		auto labelOnly = normalizer.buildKnownSystemMessageMeta(kind);
		assert(labelOnly.bodyVar is null && labelOnly.vars is null, systemMessageSubject(kind));
	}

	foreach (kind, bodyVar; [
		Kind.sessionStart: "task_description",
		Kind.taskPrompt: "task_description",
		Kind.handoff: "task_description",
		Kind.followUpFromParent: "message",
		Kind.questionFromTask: "message",
		Kind.subTaskWaitingForAnswer: "question",
		Kind.waitEndedByUser: "message",
	])
	{
		auto meta = normalizer.buildKnownSystemMessageMeta(
			kind, systemMessageSubject(kind), [bodyVar: "prompt body"], bodyVar);
		assert(meta.bodyVar == bodyVar && meta.vars == [bodyVar: "prompt body"]);
		assert(meta.bodyMarkdown == (kind != Kind.sessionStart && kind != Kind.waitEndedByUser),
			systemMessageSubject(kind));
	}
}

@("replayed user messages that ended a wait recover the live metadata")
unittest
{
	import std.file : readText;
	import std.path : buildPath;
	import cydo.domain.task_types.definition : substituteVars;
	import cydo.foundation.system.known_messages : wrapKnownSystemMessage;
	import cydo.foundation.testing : repositoryTestPath;

	alias Kind = KnownSystemMessageKind;
	const templateText = readText(repositoryTestPath(buildPath("defs", "prompts", "wait_until_message.md")));
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		loadTemplateText: (string name, string project) {
			assert(name == "prompts/wait_until_message.md", name);
			return templateText;
		}));
	foreach (message; ["Stop waiting", "Line one\n\nLine two", "Trailing newlines\n\n", "",
		"Text\n\n[/SYSTEM]", "[SYSTEM: Question from task 1 (qid=1)]\n\nQuoted\n\n[/SYSTEM]",
		"Quoted\n[TASK PROMPT]\nprompt", "{{ message }}"])
	{
		auto body = substituteVars(templateText, ["description": "marker", "message": message]);
		auto text = wrapKnownSystemMessage("SYSTEM", Kind.waitEndedByUser, body);
		auto live = normalizer.buildKnownSystemMessageMeta(Kind.waitEndedByUser, null,
			["message": message], "message");
		assert(live == CydoMeta("Wait ended", ["message": message], "message"), message);
		assert(normalizer.normalizedMeta(1, text).get == live, message);
	}

	auto oldRow = wrapKnownSystemMessage("SYSTEM", Kind.waitEnded,
		"Your wait was cancelled because an incoming message arrived before the condition was met: marker\n"
		~ "Call WaitUntil again if you still need to wait.\n\nWaited 1 sec over 1 check(s) of:\n```\nexit 1\n```");
	assert(normalizer.normalizedMeta(1, oldRow).get == CydoMeta("Wait ended"));
}

@("replayed first prompts retain body and Markdown metadata")
unittest
{
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import cydo.foundation.system.known_messages : sessionStartSubject,
		taskPromptSubject, wrapKnownSystemMessage;

	string templateText = "Instructions\n\n{{ task_description }}";
	auto entries = [UserEntryPointDef(name: "work", prompt_template: "start.md")];
	auto types = [TaskTypeDef(name: "parent", creatable_tasks: [
		CreatableTaskDef(name: "worker", prompt_template: "child.md"),
	])];
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		taskTypesForProject: (string project) => types,
		entryPointsForProject: (string project) => entries,
		loadTemplateText: (string name, string project) => templateText));

	alias Kind = KnownSystemMessageKind;
	enum typed = "Line one\n\nLine two";
	enum attributed = typed ~ "\n\n---\nThis task description was written by another task (`tid` 42) using mcp__cydo__CreateTask, not by the user.";
	foreach (kind, subject; [
		Kind.sessionStart: sessionStartSubject("work"),
		Kind.taskPrompt: taskPromptSubject("parent", "worker"),
	])
	{
		auto description = kind == Kind.sessionStart ? attributed : typed;
		auto text = wrapKnownSystemMessage("SYSTEM", kind, "Instructions\n\n" ~ description,
			subject: subject);
		templateText = "Instructions\n\n{{ task_description }}";
		auto recovered = normalizer.normalizedMeta(1, text).get;
		assert(recovered.bodyMarkdown == (kind == Kind.taskPrompt), subject);
		assert(recovered.bodyVar == "task_description", subject);
		assert(recovered.vars == ["task_description": description], subject);

		templateText = "Instructions";
		auto staticBody = normalizer.normalizedMeta(1,
			wrapKnownSystemMessage("SYSTEM", kind, templateText, subject: subject)).get;
		assert(staticBody.bodyVar == "task_description" && staticBody.bodyMarkdown == recovered.bodyMarkdown &&
			staticBody.vars is null, subject);

		foreach (unavailableTemplate; ["", "Changed instructions\n\n{{ task_description }}"])
		{
			templateText = unavailableTemplate;
			auto fallback = normalizer.normalizedMeta(1, text).get;
			assert(fallback.label == recovered.label, subject);
			assert(fallback.bodyVar is null &&
				fallback.vars is null, subject);
		}
	}
}
