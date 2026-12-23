module cydo.foundation.system.known_messages;

import std.typecons : Nullable;

import cydo.foundation.system.framing : isSystemFramed, tryExtractSubject, wrapSystemMessage;

enum KnownSystemMessageKind
{
	taskPrompt,
	sessionStart,
	followUpFromParent,
	questionFromTask,
	subTaskWaitingForAnswer,
	missingRequiredOutputs,
	diskCleanupRequest,
	worktreeBranchRequest,
	handoff,
	subTaskResults,
	restartNudge,
	memoryKillResume,
	waitEnded,
	waitEndedByUser,
	waitEndedByMessage,
	postCompactionTaskModeReminder,
	modeSwitch,
	approveRetry,
	backgroundWorkReminder,
	abortedToolCallCorrection,
}

struct KnownSystemMessageMatch
{
	KnownSystemMessageKind kind;
	string label;          // user-friendly collapsed label
	string sourceType;     // populated when subject has "<source> -> <edge>" tail
	string edgeName;       // populated for edge-bearing kinds
	Nullable!int qid;
	Nullable!int tid;
	Nullable!string title;
}

string systemMessageSubject(KnownSystemMessageKind kind)
{
	final switch (kind)
	{
	case KnownSystemMessageKind.taskPrompt:
		return "Task prompt";
	case KnownSystemMessageKind.sessionStart:
		return "Session start";
	case KnownSystemMessageKind.followUpFromParent:
		return "Follow-up question from parent task";
	case KnownSystemMessageKind.questionFromTask:
		return "Question from task";
	case KnownSystemMessageKind.subTaskWaitingForAnswer:
		return "Sub-task waiting for answer";
	case KnownSystemMessageKind.missingRequiredOutputs:
		return "Missing required outputs";
	case KnownSystemMessageKind.diskCleanupRequest:
		return "Disk cleanup request";
	case KnownSystemMessageKind.worktreeBranchRequest:
		return "Worktree branch request";
	case KnownSystemMessageKind.handoff:
		return "Handoff";
	case KnownSystemMessageKind.subTaskResults:
		return "Sub-task results";
	case KnownSystemMessageKind.restartNudge:
		return "Restart nudge";
	case KnownSystemMessageKind.memoryKillResume:
		return "Agent killed for memory";
	case KnownSystemMessageKind.waitEnded:
		return "Wait ended";
	case KnownSystemMessageKind.waitEndedByUser:
		return "Wait ended: user message";
	case KnownSystemMessageKind.waitEndedByMessage:
		return "Wait ended: incoming message";
	case KnownSystemMessageKind.postCompactionTaskModeReminder:
		return "Post-compaction task mode reminder";
	case KnownSystemMessageKind.modeSwitch:
		return "Mode switch";
	case KnownSystemMessageKind.approveRetry:
		return "Approve and retry";
	case KnownSystemMessageKind.backgroundWorkReminder:
		return "Background work still running";
	case KnownSystemMessageKind.abortedToolCallCorrection:
		return "Aborted tool call correction";
	}
}

private string canonicalSystemMessageLabel(KnownSystemMessageKind kind)
{
	switch (kind)
	{
	case KnownSystemMessageKind.followUpFromParent:
		return "Follow-up from parent task";
	case KnownSystemMessageKind.subTaskWaitingForAnswer:
		return "Question pending from sub-task";
	case KnownSystemMessageKind.waitEndedByUser:
	case KnownSystemMessageKind.waitEndedByMessage:
		return systemMessageSubject(KnownSystemMessageKind.waitEnded);
	default:
		return systemMessageSubject(kind);
	}
}

private enum answerLabelPrefix = "Answer to your question ";
private enum answerLabelSuffix = " from task";

string systemMessageLabelWithTid(string label, int tid)
{
	import std.conv : to;

	return tid == 0 ? label : label ~ " " ~ tid.to!string;
}

/// Build the task-prompt subject line encoding the edge identity.
/// When parentType and edgeName are both non-empty, encodes
/// "Task prompt: <parentType> -> <edgeName>". Otherwise degrades to
/// "Task prompt: <edgeName>" (degenerate — no edge traversed).
string taskPromptSubject(string parentType, string edgeName)
{
	if (parentType.length > 0 && edgeName.length > 0)
		return "Task prompt: " ~ parentType ~ " -> " ~ edgeName;
	return "Task prompt: " ~ (edgeName.length > 0 ? edgeName : parentType);
}

string sessionStartSubject(string entryPointName)
{
	return "Session start: " ~ entryPointName;
}

string followUpFromParentSubject(int qid)
{
	import std.conv : to;
	return systemMessageSubject(KnownSystemMessageKind.followUpFromParent)
		~ " (qid=" ~ to!string(qid) ~ ")";
}

string questionFromTaskSubject(int askerTid, int qid)
{
	import std.conv : to;
	return "Question from task " ~ to!string(askerTid) ~ " (qid=" ~ to!string(qid) ~ ")";
}

string subTaskWaitingForAnswerSubject(string title, int tid, int qid)
{
	import std.conv : to;
	return "Sub-task \"" ~ title ~ "\" (tid=" ~ to!string(tid)
		~ ") is waiting for your answer (qid=" ~ to!string(qid) ~ ")";
}

string modeSwitchSubject(string sourceType, string edgeName)
{
	return "Mode switch: " ~ sourceType ~ " -> " ~ edgeName;
}

string handoffSubject(string sourceType, string edgeName)
{
	return "Handoff: " ~ sourceType ~ " -> " ~ edgeName;
}

string systemMessagePrefix(string systemKeyword, KnownSystemMessageKind kind)
{
	return "[" ~ systemKeyword ~ ": " ~ systemMessageSubject(kind) ~ "]";
}

string wrapKnownSystemMessage(string systemKeyword, KnownSystemMessageKind kind, string body = null,
	string subject = null)
{
	auto resolvedSubject = subject.length > 0 ? subject : systemMessageSubject(kind);
	return wrapSystemMessage(systemKeyword, resolvedSubject, body);
}

/// Whether text is framed by CyDo and carries no message typed by the user.
bool isHarnessFramed(string keyword, string text)
{
	string subject;
	KnownSystemMessageMatch match;
	return isSystemFramed(keyword, text)
		&& !(tryExtractSubject(keyword, text, subject)
			&& tryKnownSystemMessageMatch(subject, match)
			&& match.kind == KnownSystemMessageKind.waitEndedByUser);
}

/// Split a user message containing consecutive mailbox deliveries. A wait
/// cancellation notice may lead them, or one message of another kind.
string[] splitMailboxSystemMessages(string keyword, string text)
{
	import std.ascii : isWhite;
	import std.string : indexOf, stripLeft;

	auto closingTag = "\n\n[/" ~ keyword ~ "]";
	string[] parts;

	bool split(string remaining)
	{
		string subject;
		KnownSystemMessageMatch match;
		if (!tryExtractSubject(keyword, remaining, subject) ||
			!tryKnownSystemMessageMatch(subject, match) ||
			(match.kind != KnownSystemMessageKind.questionFromTask &&
			 match.kind != KnownSystemMessageKind.followUpFromParent &&
			 match.kind != KnownSystemMessageKind.subTaskResults))
			return false;

		bool tryBoundary(size_t end)
		{
			auto next = remaining[end .. $];
			while (next.length && isWhite(next[0]))
				next = next[1 .. $];
			parts ~= remaining[0 .. end];
			if (!next.length || split(next))
				return true;
			parts.length--;
			return false;
		}

		auto headerEnd = keyword.length + subject.length + 4;
		if (tryBoundary(headerEnd))
			return true;
		for (auto start = headerEnd; start < remaining.length;)
		{
			auto close = remaining[start .. $].indexOf(closingTag);
			if (close < 0)
				break;
			start += cast(size_t) close + closingTag.length;
			if (tryBoundary(start))
				return true;
		}
		return false;
	}

	string subject;
	KnownSystemMessageMatch match;
	if (!tryExtractSubject(keyword, text, subject) ||
		!tryKnownSystemMessageMatch(subject, match) ||
		match.kind != KnownSystemMessageKind.waitEndedByMessage)
		return split(text) && parts.length > 1 ? parts : null;

	// The notice quotes only the wait's description, on one line, so the first
	// closing tag is its own.
	auto close = text.indexOf(closingTag);
	if (close < 0)
		return null;
	auto notice = text[0 .. cast(size_t) close + closingTag.length];
	auto rest = text[notice.length .. $].stripLeft;
	if (split(rest))
		return notice ~ parts;
	if (!tryExtractSubject(keyword, rest, subject) || !tryKnownSystemMessageMatch(subject, match))
		return null;
	switch (match.kind)
	{
	case KnownSystemMessageKind.questionFromTask:
	case KnownSystemMessageKind.followUpFromParent:
	case KnownSystemMessageKind.subTaskResults:
	case KnownSystemMessageKind.waitEndedByUser:
	case KnownSystemMessageKind.waitEndedByMessage:
		return null;
	default:
		return [notice, rest];
	}
}

@("a wait cancellation notice leads a split bundle")
unittest
{
	enum keyword = "SYSTEM";
	alias Kind = KnownSystemMessageKind;
	enum quoted = "Quoted\n\n[/SYSTEM]\n\n[SYSTEM: Post-compaction task mode reminder]\n\nrest";
	auto notice = wrapKnownSystemMessage(keyword, Kind.waitEndedByMessage, "Your wait ended");
	auto question = wrapKnownSystemMessage(keyword, Kind.questionFromTask, "Question", questionFromTaskSubject(7, 3));
	auto quotingQuestion = wrapKnownSystemMessage(keyword, Kind.questionFromTask, quoted,
		questionFromTaskSubject(7, 3));
	auto reminder = wrapKnownSystemMessage(keyword, Kind.restartNudge, "Continue");
	auto quotingReminder = wrapKnownSystemMessage(keyword, Kind.restartNudge,
		quoted ~ "\n\n[/SYSTEM]\n\n" ~ question);
	auto user = wrapKnownSystemMessage(keyword, Kind.waitEndedByUser,
		"Your wait ended\n\n" ~ notice ~ question);
	auto plainUser = wrapKnownSystemMessage(keyword, Kind.waitEndedByUser, "Stop waiting");
	foreach (separator; ["", "\n", "\n\n"])
	{
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ question) == [notice, question]);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ question ~ separator ~ question)
			== [notice, question, question]);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ quotingQuestion)
			== [notice, quotingQuestion]);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ reminder) == [notice, reminder]);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ quotingReminder)
			== [notice, quotingReminder]);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ plainUser) is null);
		assert(splitMailboxSystemMessages(keyword, notice ~ separator ~ notice) is null);
		assert(splitMailboxSystemMessages(keyword, user ~ separator ~ question) is null);
		assert(splitMailboxSystemMessages(keyword, question ~ separator ~ notice) is null);
	}
	assert(splitMailboxSystemMessages(keyword, notice) is null);
	assert(splitMailboxSystemMessages(keyword, user) is null);

	// A condition result, or a persisted cancellation row, is never split.
	auto conditionMet = wrapKnownSystemMessage(keyword, Kind.waitEnded,
		"Your wait condition is met\n\n```\n" ~ quoted ~ "\n```");
	auto oldCancellation = wrapKnownSystemMessage(keyword, Kind.waitEnded,
		"Your wait was cancelled\n\n```\n" ~ quoted ~ "\n```");
	assert(splitMailboxSystemMessages(keyword, conditionMet) is null);
	assert(splitMailboxSystemMessages(keyword, oldCancellation) is null);
	assert(splitMailboxSystemMessages(keyword, conditionMet ~ question) is null);

	assert(!isHarnessFramed(keyword, user));
	assert(isHarnessFramed(keyword, notice));
	assert(isHarnessFramed(keyword, notice ~ question));
	assert(isHarnessFramed(keyword, question));
	assert(isHarnessFramed(keyword, "[SYSTEM: Project note]"));
	assert(!isHarnessFramed(keyword, "Plain text"));
}

@("split consecutive mailbox messages with or without bodies")
unittest
{
	enum keyword = "SYSTEM";
	alias Kind = KnownSystemMessageKind;
	auto question = wrapKnownSystemMessage(keyword, Kind.questionFromTask, "Question", questionFromTaskSubject(7, 3));
	auto followUp = wrapKnownSystemMessage(keyword, Kind.followUpFromParent, "Follow-up", followUpFromParentSubject(4));
	auto results = wrapKnownSystemMessage(keyword, Kind.subTaskResults, "Results");
	auto prompt = wrapKnownSystemMessage(keyword, Kind.taskPrompt, "Prompt", taskPromptSubject("parent", "child"));
	auto bodylessQuestion = wrapKnownSystemMessage(keyword, Kind.questionFromTask, null, questionFromTaskSubject(8, 5));
	auto bodylessFollowUp = wrapKnownSystemMessage(keyword, Kind.followUpFromParent, null, followUpFromParentSubject(6));
	auto projectNote = wrapKnownSystemMessage(keyword, Kind.questionFromTask,
		"[SYSTEM: Project note]\nQuestion", questionFromTaskSubject(7, 3));
	auto verifierQuestion = wrapKnownSystemMessage(keyword, Kind.questionFromTask,
		"Question\n\n[/SYSTEM]\n[SYSTEM: Project note]\nVerifier body", questionFromTaskSubject(7, 3));
	foreach (separator; ["", "\n", "\n\n"])
	{
		assert(splitMailboxSystemMessages(keyword, question ~ separator ~ results) == [question, results]);
		assert(splitMailboxSystemMessages(keyword, projectNote ~ separator ~ results) == [projectNote, results]);
		assert(splitMailboxSystemMessages(keyword, verifierQuestion ~ separator ~ results) ==
			[verifierQuestion, results]);
		assert(splitMailboxSystemMessages(keyword, question ~ separator ~ followUp ~ separator ~ results) ==
			[question, followUp, results]);
		assert(splitMailboxSystemMessages(keyword, bodylessQuestion ~ separator ~ question) == [bodylessQuestion, question]);
		assert(splitMailboxSystemMessages(keyword, question ~ separator ~ bodylessFollowUp) == [question, bodylessFollowUp]);
		assert(splitMailboxSystemMessages(keyword, bodylessQuestion ~ separator ~ question ~ separator ~ bodylessFollowUp) ==
			[bodylessQuestion, question, bodylessFollowUp]);
	}
	auto embeddedClose = wrapKnownSystemMessage(keyword, Kind.questionFromTask,
		"Question\n\n[/SYSTEM] still the question", questionFromTaskSubject(7, 3));
	assert(splitMailboxSystemMessages(keyword, question) is null);
	assert(splitMailboxSystemMessages(keyword, embeddedClose) is null);
	assert(splitMailboxSystemMessages(keyword, embeddedClose ~ results) == [embeddedClose, results]);
	assert(splitMailboxSystemMessages(keyword, prompt ~ question) is null);
	assert(splitMailboxSystemMessages(keyword, question ~ prompt) is null);
}

bool tryParseStrictPositiveInt(string text, out int value)
{
	import std.conv : to;

	if (text.length == 0)
		return false;
	foreach (ch; text)
		if (ch < '0' || ch > '9')
			return false;
	try
		value = to!int(text);
	catch (Exception)
		return false;
	return true;
}

/// Try to match a system-message subject line to a known kind.
///
/// For edge-bearing kinds (taskPrompt, handoff, modeSwitch), the subject
/// encodes `<source> -> <edge>`. The label exposed to the frontend uses only
/// the edge name (e.g. "Mode switch: plan_mode") — the source type is an
/// internal routing detail that the user never sees.
///
/// Legacy subjects without "->" parse with edgeName == "" → label-only meta.
bool tryKnownSystemMessageMatch(string subject, out KnownSystemMessageMatch match,
	bool includeDriverOnlyKinds = false)
{
	import std.algorithm : startsWith, endsWith;
	import std.algorithm.searching : countUntil;
	import std.string : indexOf;

	match = KnownSystemMessageMatch.init;

	/// Parse the suffix of an edge-bearing subject as either
	/// "<source> -> <edge>" or "<single>", populating the match fields.
	static void parseEdgeSuffix(string suffix, ref KnownSystemMessageMatch m, string kindLabel)
	{
		enum arrowSep = " -> ";
		auto arrowIdx = suffix.indexOf(arrowSep);
		if (arrowIdx >= 0)
		{
			m.sourceType = suffix[0 .. cast(size_t) arrowIdx];
			m.edgeName = suffix[cast(size_t) arrowIdx + arrowSep.length .. $];
			m.label = kindLabel ~ ": " ~ m.edgeName;
		}
		else
		{
			// Legacy format or degenerate path — single token, no edge
			m.edgeName = "";
			m.sourceType = "";
			m.label = kindLabel ~ ": " ~ suffix;
		}
	}

	enum taskPromptPrefix = "Task prompt: ";
	if (subject.startsWith(taskPromptPrefix) && subject.length > taskPromptPrefix.length)
	{
		match.kind = KnownSystemMessageKind.taskPrompt;
		parseEdgeSuffix(subject[taskPromptPrefix.length .. $], match, canonicalSystemMessageLabel(match.kind));
		return true;
	}

	enum sessionStartPrefix = "Session start: ";
	if (subject.startsWith(sessionStartPrefix) && subject.length > sessionStartPrefix.length)
	{
		match.kind = KnownSystemMessageKind.sessionStart;
		// Entry points are top-level — no source needed; edgeName is the entry point name
		match.edgeName = subject[sessionStartPrefix.length .. $];
		match.label = subject;
		return true;
	}

	enum modeSwitchPrefix = "Mode switch: ";
	if (subject.startsWith(modeSwitchPrefix) && subject.length > modeSwitchPrefix.length)
	{
		match.kind = KnownSystemMessageKind.modeSwitch;
		parseEdgeSuffix(subject[modeSwitchPrefix.length .. $], match, canonicalSystemMessageLabel(match.kind));
		return true;
	}

	enum handoffPrefix = "Handoff: ";
	if (subject.startsWith(handoffPrefix) && subject.length > handoffPrefix.length)
	{
		match.kind = KnownSystemMessageKind.handoff;
		parseEdgeSuffix(subject[handoffPrefix.length .. $], match, canonicalSystemMessageLabel(match.kind));
		return true;
	}

	enum followUpPrefix = "Follow-up question from parent task (qid=";
	enum followUpSuffix = ")";
	if (subject.startsWith(followUpPrefix) && subject.endsWith(followUpSuffix))
	{
		auto qidText = subject[followUpPrefix.length .. $ - followUpSuffix.length];
		int qid;
		if (!tryParseStrictPositiveInt(qidText, qid))
			return false;
		match.kind = KnownSystemMessageKind.followUpFromParent;
		match.label = canonicalSystemMessageLabel(match.kind);
		match.qid = Nullable!int(qid);
		return true;
	}

	enum questionFromTaskPrefix = "Question from task ";
	if (subject.startsWith(questionFromTaskPrefix) && subject.endsWith(")"))
	{
		// Format: "Question from task <tid> (qid=<qid>)"
		auto tail = subject[questionFromTaskPrefix.length .. $];
		enum qidSep = " (qid=";
		auto qidSepIdx = tail.indexOf(qidSep);
		if (qidSepIdx < 0)
			return false;
		auto tidText = tail[0 .. cast(size_t) qidSepIdx];
		auto qidText = tail[cast(size_t) qidSepIdx + qidSep.length .. $ - 1];
		int tid, qid;
		if (!tryParseStrictPositiveInt(tidText, tid) || !tryParseStrictPositiveInt(qidText, qid))
			return false;
		match.kind = KnownSystemMessageKind.questionFromTask;
		match.label = canonicalSystemMessageLabel(match.kind);
		match.tid = Nullable!int(tid);
		match.qid = Nullable!int(qid);
		return true;
	}

	enum waitingPrefix = "Sub-task \"";
	enum waitingTitleSuffix = "\" (tid=";
	enum waitingMid = ") is waiting for your answer (qid=";
	enum waitingSuffix = ")";
	if (subject.startsWith(waitingPrefix) && subject.endsWith(waitingSuffix))
	{
		auto tail = subject[waitingPrefix.length .. $];
		auto titleEnd = tail.countUntil(waitingTitleSuffix);
		if (titleEnd < 0)
			return false;
		auto titleLen = cast(size_t) titleEnd;
		auto title = tail[0 .. titleLen];
		auto afterTitle = tail[titleLen + waitingTitleSuffix.length .. $];

		auto midPos = afterTitle.countUntil(waitingMid);
		if (midPos < 0)
			return false;
		auto tidText = afterTitle[0 .. cast(size_t) midPos];
		auto qidText = afterTitle[cast(size_t) midPos + waitingMid.length .. $ - waitingSuffix.length];
		int tid, qid;
		if (!tryParseStrictPositiveInt(tidText, tid) || !tryParseStrictPositiveInt(qidText, qid))
			return false;
		match.kind = KnownSystemMessageKind.subTaskWaitingForAnswer;
		match.label = canonicalSystemMessageLabel(match.kind);
		match.tid = Nullable!int(tid);
		match.qid = Nullable!int(qid);
		match.title = Nullable!string(title);
		return true;
	}

	if (subject == systemMessageSubject(KnownSystemMessageKind.missingRequiredOutputs))
	{
		match.kind = KnownSystemMessageKind.missingRequiredOutputs;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.diskCleanupRequest))
	{
		match.kind = KnownSystemMessageKind.diskCleanupRequest;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.worktreeBranchRequest))
	{
		match.kind = KnownSystemMessageKind.worktreeBranchRequest;
		match.label = subject;
		return true;
	}
	if (subject.startsWith(answerLabelPrefix))
	{
		int qid;
		if (!tryParseStrictPositiveInt(subject[answerLabelPrefix.length .. $], qid) || qid <= 0)
			return false;
		match.kind = KnownSystemMessageKind.subTaskResults;
		match.label = subject ~ answerLabelSuffix;
		match.qid = Nullable!int(qid);
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.subTaskResults))
	{
		match.kind = KnownSystemMessageKind.subTaskResults;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.restartNudge))
	{
		match.kind = KnownSystemMessageKind.restartNudge;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.memoryKillResume))
	{
		match.kind = KnownSystemMessageKind.memoryKillResume;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.waitEnded))
	{
		match.kind = KnownSystemMessageKind.waitEnded;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.waitEndedByUser))
	{
		match.kind = KnownSystemMessageKind.waitEndedByUser;
		match.label = canonicalSystemMessageLabel(match.kind);
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.waitEndedByMessage))
	{
		match.kind = KnownSystemMessageKind.waitEndedByMessage;
		match.label = canonicalSystemMessageLabel(match.kind);
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.postCompactionTaskModeReminder))
	{
		match.kind = KnownSystemMessageKind.postCompactionTaskModeReminder;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.approveRetry))
	{
		match.kind = KnownSystemMessageKind.approveRetry;
		match.label = subject;
		return true;
	}
	if (subject == systemMessageSubject(KnownSystemMessageKind.backgroundWorkReminder))
	{
		match.kind = KnownSystemMessageKind.backgroundWorkReminder;
		match.label = subject;
		return true;
	}
	// Copilot also checks native provenance before classifying a framed row.
	if (includeDriverOnlyKinds && subject == systemMessageSubject(KnownSystemMessageKind.abortedToolCallCorrection))
	{
		match.kind = KnownSystemMessageKind.abortedToolCallCorrection;
		match.label = subject;
		return true;
	}
	return false;
}

unittest
{
	auto subject = questionFromTaskSubject(42, 999);
	KnownSystemMessageMatch m;
	assert(tryKnownSystemMessageMatch(subject, m), subject);
	assert(m.kind == KnownSystemMessageKind.questionFromTask);
	assert(m.tid.get == 42);
	assert(m.qid.get == 999);
	assert(m.label == "Question from task");

	KnownSystemMessageMatch bad;
	assert(!tryKnownSystemMessageMatch("Question from task abc (qid=1)", bad));
	assert(!tryKnownSystemMessageMatch("Question from task 1 (qid=abc)", bad));
	assert(!tryKnownSystemMessageMatch("Question from task 1 (noqid)", bad));
}

unittest
{
	auto subject = systemMessageSubject(KnownSystemMessageKind.diskCleanupRequest);
	assert(subject == "Disk cleanup request");
	auto wrapped = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.diskCleanupRequest, "Review disk usage");
	assert(wrapped == "[SYSTEM: " ~ subject ~ "]\n\nReview disk usage\n\n[/SYSTEM]");
	KnownSystemMessageMatch match;
	assert(tryKnownSystemMessageMatch(subject, match));
	assert(match.kind == KnownSystemMessageKind.diskCleanupRequest);
	assert(match.label == subject);
	assert(!tryKnownSystemMessageMatch(subject ~ " extra", match));
}

unittest
{
	auto subject = systemMessageSubject(KnownSystemMessageKind.worktreeBranchRequest);
	assert(subject == "Worktree branch request");
	auto wrapped = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.worktreeBranchRequest, "Return to the assigned branch");
	assert(wrapped == "[SYSTEM: " ~ subject ~ "]\n\nReturn to the assigned branch\n\n[/SYSTEM]");
	KnownSystemMessageMatch match;
	assert(tryKnownSystemMessageMatch(subject, match));
	assert(match.kind == KnownSystemMessageKind.worktreeBranchRequest);
	assert(match.label == subject);
	assert(!tryKnownSystemMessageMatch(subject ~ " extra", match));
}

unittest
{
	KnownSystemMessageMatch match;
	auto subject = "Answer to your question 42";
	assert(tryKnownSystemMessageMatch(subject, match));
	assert(match.kind == KnownSystemMessageKind.subTaskResults);
	assert(match.label == subject ~ answerLabelSuffix);
	assert(match.qid.get == 42);
	assert(!tryKnownSystemMessageMatch("Answer to your question 0", match));
	assert(!tryKnownSystemMessageMatch("Answer to your question 42 more", match));
}

version (unittest)
private string sampleKnownSystemMessageSubject(KnownSystemMessageKind kind)
{
	final switch (kind)
	{
	case KnownSystemMessageKind.taskPrompt:
		return "Task prompt: parent -> edge";
	case KnownSystemMessageKind.sessionStart:
		return "Session start: agentic";
	case KnownSystemMessageKind.followUpFromParent:
		return "Follow-up question from parent task (qid=1)";
	case KnownSystemMessageKind.questionFromTask:
		return "Question from task 1 (qid=2)";
	case KnownSystemMessageKind.subTaskWaitingForAnswer:
		return "Sub-task \"test\" (tid=1) is waiting for your answer (qid=2)";
	case KnownSystemMessageKind.missingRequiredOutputs:
	case KnownSystemMessageKind.diskCleanupRequest:
	case KnownSystemMessageKind.worktreeBranchRequest:
	case KnownSystemMessageKind.subTaskResults:
	case KnownSystemMessageKind.restartNudge:
	case KnownSystemMessageKind.memoryKillResume:
	case KnownSystemMessageKind.waitEnded:
	case KnownSystemMessageKind.waitEndedByUser:
	case KnownSystemMessageKind.waitEndedByMessage:
	case KnownSystemMessageKind.postCompactionTaskModeReminder:
	case KnownSystemMessageKind.approveRetry:
	case KnownSystemMessageKind.backgroundWorkReminder:
	case KnownSystemMessageKind.abortedToolCallCorrection:
		return systemMessageSubject(kind);
	case KnownSystemMessageKind.handoff:
		return "Handoff: source -> target";
	case KnownSystemMessageKind.modeSwitch:
		return "Mode switch: source -> target";
	}
}

unittest
{
	import std.conv : to;
	import std.path : buildPath;
	import cydo.foundation.testing : repositoryTestPath;
	import std.file : exists;
	import std.traits : EnumMembers;


	foreach (kind; EnumMembers!KnownSystemMessageKind)
	{
		auto subject = sampleKnownSystemMessageSubject(kind);

		KnownSystemMessageMatch m;
		assert(tryKnownSystemMessageMatch(subject, m, true),
			"tryKnownSystemMessageMatch failed for kind " ~ to!string(kind)
			~ " with subject: " ~ subject);
		assert(m.kind == kind,
			"kind mismatch: expected " ~ to!string(kind)
			~ ", got " ~ to!string(m.kind));
	}

	auto defsDir = repositoryTestPath("defs/prompts");

	foreach (templateName; [
		"follow_up_from_parent.md",
		"question_from_task.md",
		"sub_task_waiting_for_answer.md",
		"wait_until_message.md",
	])
	{
		auto fullPath = buildPath(defsDir, templateName);
		assert(exists(fullPath), "template file missing: " ~ fullPath);
	}
}
