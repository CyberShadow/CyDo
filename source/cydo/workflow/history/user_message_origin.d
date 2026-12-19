module cydo.workflow.history.user_message_origin;

import std.typecons : Nullable;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial;
version (unittest) import cydo.foundation.json : toJson;

import cydo.foundation.system.framing : ParsedSystemFraming, tryExtractSubject, tryParseSystemFraming;
import cydo.foundation.system.known_messages : KnownSystemMessageKind,
	KnownSystemMessageMatch, knownSystemMessageLabelKind, tryKnownSystemMessageMatch;
import cydo.protocol : translatedEventAs;
import cydo.protocol.user_event : MessageTextFields, messageText;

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

UserMessageOrigin classifyUserMessageOrigin(Head)(const ref Head head, string systemKeyword)
{
	import std.exception : enforce;

	alias Kind = UserMessageOrigin.Kind;
	enforce(head.native_origin.isNull || head.native_origin.get != "human",
		"native_origin must describe a nonhuman origin");

	@JSONPartial static struct Meta
	{
		string label;
		@JSONOptional string[string] vars;
		@JSONOptional Nullable!string bodyVar;
	}

	if (head.meta.json !is null && head.meta.json != "null")
	{
		auto meta = translatedEventAs!(Meta[])(head.meta.json)[0];
		auto kind = knownSystemMessageLabelKind(meta.label);
		auto origin = UserMessageOrigin(Kind.cydoSystem, kind, label: meta.label, hasEvidence: true);
		if ((kind == KnownSystemMessageKind.sessionStart || kind == KnownSystemMessageKind.questionFromTask
			|| kind == KnownSystemMessageKind.subTaskResults) && !meta.bodyVar.isNull)
			if (auto body = meta.bodyVar.get in meta.vars)
				origin.body = *body;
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
		auto origin = UserMessageOrigin(Kind.cydoSystem, Nullable!KnownSystemMessageKind(match.kind),
			label: match.label, hasEvidence: synthetic || !head.native_origin.isNull);
		ParsedSystemFraming framing;
		if ((match.kind == KnownSystemMessageKind.questionFromTask || match.kind == KnownSystemMessageKind.subTaskResults)
			&& tryParseSystemFraming(framingKeyword, text, framing))
			origin.body = framing.body;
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
