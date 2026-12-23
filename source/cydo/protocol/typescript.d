/// CTFE-based TypeScript codegen for cydo.protocol structs.
module cydo.protocol.typescript;

import std.algorithm : canFind, sort, uniq;
import std.conv : to;

import std.meta : AliasSeq, Filter, staticIndexOf;
import std.string : indexOf;
import std.typecons : Nullable;
import std.range : walkLength;
import std.traits : EnumMembers, Fields, FieldNameTuple, isArray, ForeachType, OriginalType, Unqual;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONExtras;
import cydo.protocol;

// ---------------------------------------------------------------------------
// Compile-time type name mapping
// ---------------------------------------------------------------------------

private struct TsType
{
	string name;
	/// Why the D type has no faithful TypeScript equivalent.
	string error;
}

private template tsType(T)
{
	static if (!is(T == Unqual!T))
		enum tsType = TsType(null, "qualified type " ~ T.stringof ~ " is not supported");
	else static if (is(T == string))
		enum tsType = TsType("string");
	else static if (is(T == bool))
		enum tsType = TsType("boolean");
	else static if (is(T == int) || is(T == uint) || is(T == double) || is(T == float) || is(T == long) || is(T == ulong))
		enum tsType = TsType("number");
	else static if (is(T == JSONFragment))
		enum tsType = TsType("unknown");
	else static if (is(T == AskExtraFields))
		enum tsType = TsType("Record<string, unknown>");
	else static if (is(T == V[K], V, K))
	{
		static if (is(K == string))
			enum tsType = TsType("Record<string, " ~ tsType!V.name ~ ">", tsType!V.error);
		else
			enum tsType = TsType(null, T.stringof ~ " has non-string keys");
	}
	else static if (is(T == E[], E))
	{
		// Arrays of immutable strings are the one qualified element type in use.
		static if (is(E == immutable(string)))
			enum element = tsType!string;
		else
			enum element = tsType!E;
		enum tsType = TsType(element.name.indexOf(" | ") >= 0 ? "(" ~ element.name ~ ")[]" : element.name ~ "[]",
			element.error);
	}
	else static if (is(T == Nullable!(Nullable!U), U))
		enum tsType = TsType(null, T.stringof ~ " has two null states");
	else static if (is(T == Nullable!U, U))
		enum tsType = TsType(tsType!U.name ~ " | null", tsType!U.error);
	else static if (is(T == enum) || is(T == struct))
	{
		static if (staticIndexOf!(T, EmittedStructs, EmittedEnums, TaskPromptPreview) >= 0)
			enum tsType = TsType(T.stringof);
		else
			enum tsType = TsType(null, T.stringof ~ " is not an emitted struct or enum");
	}
	else
		enum tsType = TsType(null, "unsupported type " ~ T.stringof);
}

// ---------------------------------------------------------------------------
// UDA helpers
// ---------------------------------------------------------------------------

private template hasAttribute(UDA, Attributes...)
{
	enum hasAttribute = (){
		foreach (attr; Attributes)
			static if (is(typeof(attr) == UDA) || is(attr == UDA))
				return true;
			else static if (is(UDA == WireSemantics)
				&& (is(Unqual!(typeof(attr)) == UDA) || is(Unqual!attr == UDA)))
				return true;
		return false;
	}();
}

template hasUDA(alias sym, UDA)
{
	enum hasUDA = hasAttribute!(UDA, __traits(getAttributes, sym));
}

template getJSONName(alias sym)
{
	enum getJSONName = (){
		foreach (attr; __traits(getAttributes, sym))
			static if (is(typeof(attr) == JSONName))
				return attr.name;
		return null;
	}();
}

private template wireSemanticsOf(Attributes...)
{
	enum wireSemanticsOf = (){
		string[] texts;
		foreach (attr; Attributes)
			static if (is(Unqual!attr == WireSemantics))
				static assert(false, "Use @WireSemantics with text");
			else static if (is(Unqual!(typeof(attr)) == WireSemantics))
			{
				static assert(attr.text.length > 0, "Empty @WireSemantics text");
				texts ~= attr.text;
			}
		return texts;
	}();
}

private template rejectWireSemantics(alias member)
{
	static assert(!hasUDA!(member, WireSemantics), "@WireSemantics requires an output site");
	enum rejectWireSemantics = true;
}

private template checkUnemittedMembers(Decl, Members...)
{
	static foreach (member; Members)
	{
		static if (is(member == struct) || is(member == enum) || is(member == union)
			|| is(member == class) || is(member == interface))
		{
			static if (__traits(isSame, __traits(parent, member), Decl))
				static assert(checkWireSemanticsSites!(member, false, false));
		}
		else
			static assert(rejectWireSemantics!member);
	}
	enum checkUnemittedMembers = true;
}

private template checkWireSemanticsSites(Decl, bool emitsDeclaration, bool emitsMembers)
{
	static if (!emitsDeclaration)
		static assert(rejectWireSemantics!Decl);
	static foreach (name; __traits(allMembers, Decl))
	{
		static if (!emitsMembers || (is(Decl == struct) && staticIndexOf!(name, FieldNameTuple!Decl) < 0))
		{
			static if (is(Decl == enum))
				static assert(!hasAttribute!(WireSemantics, __traits(getAttributes, __traits(getMember, Decl, name))),
					"@WireSemantics requires an output site");
			else static if (__traits(getOverloads, Decl, name, true).length)
			{
				static foreach (overload; __traits(getOverloads, Decl, name, true))
					static assert(rejectWireSemantics!overload);
			}
			else
				static assert(checkUnemittedMembers!(Decl, __traits(getMember, Decl, name)));
		}
	}
	enum checkWireSemanticsSites = true;
}

template fieldTypeName(T, alias field)
{
	static if (hasUDA!(field, TSType))
	{
		static assert(is(T == JSONFragment), "@TSType requires a JSONFragment field");
		enum fieldTypeName = (){
			foreach (attr; __traits(getAttributes, field))
				static if (is(typeof(attr) == TSType))
					return attr.text;
			assert(false);
		}();
	}
	else
	{
		static assert(tsType!T.error is null,
			__traits(parent, field).stringof ~ "." ~ __traits(identifier, field) ~ ": " ~ tsType!T.error);
		enum fieldTypeName = tsType!T.name;
	}
}

private struct InvalidTSTypeField
{
	@TSType("number") string value;
}

static assert(!__traits(compiles, fieldTypeName!(string, InvalidTSTypeField.tupleof[0])));

// ---------------------------------------------------------------------------
// Automatic struct discovery
// ---------------------------------------------------------------------------

// Detect event structs: structs with a `string type` field whose .init
// contains '/' (e.g. "item/started").
template isEventStruct(T)
{
	static if (!is(T == struct))
		enum isEventStruct = false;
	else
		enum isEventStruct = (){
			static foreach (i, FT; Fields!T)
				static if (is(FT == string) && FieldNameTuple!T[i] == "type")
					if (T.init.tupleof[i].length > 0)
						foreach (c; T.init.tupleof[i])
							if (c == '/') return true;
			return false;
		}();
}

// Collect all structs from the protocol module using recursive expansion.
private template _buildProtocolStructList(names...)
{
	static if (names.length == 0)
		alias _buildProtocolStructList = AliasSeq!();
	else
	{
		alias _T = __traits(getMember, cydo.protocol, names[0]);
		static if (is(_T == struct))
			alias _buildProtocolStructList = AliasSeq!(_T, _buildProtocolStructList!(names[1 .. $]));
		else
			alias _buildProtocolStructList = _buildProtocolStructList!(names[1 .. $]);
	}
}

alias allProtocolStructs = _buildProtocolStructList!(__traits(allMembers, cydo.protocol));

private template _buildProtocolEnumList(names...)
{
	static if (names.length == 0)
		alias _buildProtocolEnumList = AliasSeq!();
	else
	{
		alias _T = __traits(getMember, cydo.protocol, names[0]);
		static if (is(_T == enum))
			alias _buildProtocolEnumList = AliasSeq!(_T, _buildProtocolEnumList!(names[1 .. $]));
		else
			alias _buildProtocolEnumList = _buildProtocolEnumList!(names[1 .. $]);
	}
}

alias allProtocolEnums = _buildProtocolEnumList!(__traits(allMembers, cydo.protocol));

// Filter to event structs only.
private template isAgnosticEventStruct(T)
{
	enum isAgnosticEventStruct = isEventStruct!T;
}

alias EventStructs = Filter!(isAgnosticEventStruct, allProtocolStructs);

// ---------------------------------------------------------------------------
// Dependency collection
// ---------------------------------------------------------------------------

// Follow the same containers as tsType to find named DTO dependencies.
template referencesType(FT, T)
{
	static if (is(FT == T))
		enum referencesType = true;
	else static if (is(FT == V[K], V, K))
		enum referencesType = referencesType!(V, T) || referencesType!(K, T);
	else static if (isArray!FT && !is(Unqual!FT == string))
		enum referencesType = referencesType!(ForeachType!FT, T);
	else static if (is(FT == Nullable!U, U))
		enum referencesType = referencesType!(U, T);
	else
		enum referencesType = false;
}

template dependencyFilter(Structs...)
{
	template matches(T)
	{
		enum matches = (){
			static foreach (S; Structs)
				static foreach (FT; Fields!S)
					static if (referencesType!(FT, T))
						return true;
			return false;
		}();
	}
}

template collectDependencies(Structs...)
{
	template needsStruct(T)
	{
		enum needsStruct = !is(T == TaskPromptPreview)
			&& !is(T == AskExtraFields) && staticIndexOf!(T, Structs) < 0
			&& dependencyFilter!Structs.matches!T;
	}

	alias Added = Filter!(needsStruct, allProtocolStructs);
	static if (Added.length == 0)
		alias collectDependencies = Structs;
	else
		alias collectDependencies = collectDependencies!(Structs, Added);
}

alias TaskEnvelopes = AliasSeq!(TaskEventEnvelope, TaskEventSeqEnvelope,
	UnconfirmedUserEventEnvelope, SequencedUserReceipt);
alias ServerControlMessages = AliasSeq!(
	TaskCreatedMessage, TasksListMessage, TasksResumeMessage, CatalogKeyMessage, TaskUpdatedMessage, TaskCatalogUpdatedMessage, TaskDetailsMessage, TaskPromptsMessage,
	TaskSettingsMessage, TaskReloadMessage, FocusHintMessage, TitleUpdateMessage,
	TaskHistoryStartMessage, TaskHistoryResumeMessage, TaskHistoryEndMessage, WorkspacesListMessage,
	TaskTypesListMessage, ProjectTaskTypesListMessage, AgentsListMessage,
	HistoryOperationsMessage,
	ErrorMessage, UndoPreviewMessage, UndoResultMessage,
	AgentDialogMessage,
	TaskStateMessage, TaskStatusFileMessage, AskUserQuestionClearedMessage, PermissionPromptClearedMessage, AskUserQuestionMessage, AskUserDraftUpdatedMessage, PermissionPromptMessage,
	PermissionPromptTimeoutCancelledMessage, PermissionDraftUpdatedMessage, AgentDialogDraftUpdatedMessage,
	DraftUpdatedMessage, DraftImagesUpdatedMessage, TaskWriteResultMessage, TaskMcpStatusMessage, TaskDiskUsageMessage,
	ServerStatusMessage, TaskDeletedMessage, NoticesListMessage, AgentUsageMessage, ScanStatusMessage, QuestionEventLocationMessage);
alias BrowserRequests = AliasSeq!(AgentDialogResponseRequest, AgentDialogCancelTimeoutRequest, RequestHistory, LocateQuestionEventRequest, UnsubscribeHistory, CreateTaskRequest, SetDraftRequest, SealDraftRequest, RecallOutboxItemRequest, SendNowRequest, RemoveDraftImagesRequest,
	SetAskUserDraftRequest, SetPermissionDraftRequest, SetAgentDialogDraftRequest, WsMessage, DeniedCall, RetryCommandInput,
	AskUserQuestionResponse, AskUserQuestionSubmission, PermissionPromptResponse);
alias HttpPayloads = AliasSeq!(DirectoryListing, GitCommitView, GitFileDiff,
	GitCommitSubjectsRequest, GitCommitSubjects, DraftImageUploadResponse, SessionInfo, RawHistorySource, WebSocketAttemptStatus,
	UsageHistoryResponse, UsageCapacityResponse);

alias ItemInputPayloads = AliasSeq!(CommandInput, CollabAgentInput, SubAgentActivityInput);

alias RootStructs = AliasSeq!(EventStructs, ItemInputPayloads, StopHookSummary, HookInfo, TaskEnvelopes,
	ServerControlMessages, AttentionSnapshotMessage, TaskAttentionMessage, BrowserRequests, HttpPayloads, CarrierResult, FailedQuestionResult, AskUserQuestionAnswers, AskData, TaskPromptPreview.Variants);
alias EmittedStructs = collectDependencies!RootStructs;

private template isDependencyStruct(T)
{
	enum isDependencyStruct = staticIndexOf!(T, RootStructs) < 0
		&& staticIndexOf!(T, EmittedStructs) >= 0;
}

private template isDependencyEnum(T)
{
	enum isDependencyEnum = dependencyFilter!EmittedStructs.matches!T;
}

alias DepStructs = Filter!(isDependencyStruct, allProtocolStructs);
alias EmittedEnums = AliasSeq!(Filter!(isDependencyEnum, allProtocolEnums),
	DraftSaveTrigger, DraftOperation);

alias NonWireProtocolDecls = AliasSeq!(
	TSType, WireSemantics, ProtocolRules, CatalogBase, CatalogKey, CatalogConnect, Description, TranslatedEventHead, TranslatedEvent, Base,
	TaskPromptOutcome, WorkspaceRouteSegment, AskExtraFields,
	PermissionAllow, PermissionDeny, QuestionResult, AnswerResult, BatchResultEnvelope);

private template protocolDeclsCovered(Decls...)
{
	static foreach (Decl; Decls)
	{
		static assert(staticIndexOf!(Decl, EmittedStructs, EmittedEnums,
			TaskPromptPreview,
			NonWireProtocolDecls) >= 0,
			Decl.stringof ~ " must be generated or listed in NonWireProtocolDecls");
		static if (staticIndexOf!(Decl, EmittedStructs, EmittedEnums) < 0)
			static assert(checkWireSemanticsSites!(Decl, is(Decl == ProtocolRules) || is(Decl == TaskPromptPreview), false));
	}

	enum protocolDeclsCovered = true;
}

static assert(protocolDeclsCovered!(allProtocolStructs, allProtocolEnums));

private struct UnregisteredProtocolDecl {}
static assert(!__traits(compiles, protocolDeclsCovered!UnregisteredProtocolDecl));

// ---------------------------------------------------------------------------
// Code generation
// ---------------------------------------------------------------------------

private string jsDoc(string indent, const(string)[] texts) pure
{
	import std.uni : isWhite;
	import std.string : split;

	if (!texts.length)
		return "";

	string result = indent ~ "/**\n";
	foreach (text; texts)
	{
		assert(text.length, "Empty @WireSemantics text");
		assert(text.indexOf("*/") < 0, "@WireSemantics text contains */");
		foreach (line; text.split("\n"))
		{
			dchar last;
			foreach (dchar codePoint; line)
			{
				assert(codePoint != '\r' && codePoint != '\v' && codePoint != '\f'
					&& codePoint != '\u0085' && codePoint != '\u2028' && codePoint != '\u2029',
					"Use only LF line breaks in @WireSemantics text");
				last = codePoint;
			}
			assert(!line.length || !isWhite(last), "Trailing whitespace in @WireSemantics text");
			result ~= indent ~ (line.length ? " * " ~ line : " *") ~ "\n";
		}
	}
	return result ~ indent ~ " */\n";
}

string generateStruct(S)() pure
{
	static assert(checkWireSemanticsSites!(S, true, true));
	string out_ = jsDoc("", wireSemanticsOf!(__traits(getAttributes, S))) ~ "export interface " ~ S.stringof ~ " {\n";
	string extrasSignature;

	static foreach (i, FT; Fields!S)
	{{
		enum fname = FieldNameTuple!S[i];
		// JSONExtras — emit as index signature at end, skip the field itself
		enum docs = jsDoc("  ", wireSemanticsOf!(__traits(getAttributes, S.tupleof[i])));
		static if (is(FT == JSONExtras))
		{
			static assert(staticIndexOf!(JSONExtras, Fields!S[0 .. i]) < 0, "Only one JSONExtras field can be emitted");
			extrasSignature = docs ~ "  [key: string]: unknown;\n";
		}
		// `extras` fields of type JSONFragment carry opaque key/value pairs (always an object).
		else static if (is(FT == JSONFragment) && fname == "extras" && !hasUDA!(S.tupleof[i], TSType))
		{
			out_ ~= docs ~ "  extras?: Record<string, unknown>;\n";
		}
		else
		{
			enum fieldType = fieldTypeName!(FT, S.tupleof[i]);
			static if (is(FT == enum) && hasUDA!(S.tupleof[i], JSONOptional))
				enum tsType = "Exclude<" ~ fieldType ~ ", \"" ~ (S.init.tupleof[i]).to!string ~ "\">";
			else
				enum tsType = fieldType;

			out_ ~= docs;
			// Pass S.tupleof[i] directly to UDA helpers — no alias needed
			enum jsonName = getJSONName!(S.tupleof[i]);
			enum fieldKey = (jsonName !is null && jsonName.length > 0) ? jsonName : fname;
			enum optional = hasUDA!(S.tupleof[i], JSONOptional);

			// Emit string `type` field as a literal type if it has a non-empty default
			static if (is(FT == string) && fname == "type")
			{
				enum defaultVal = S.init.tupleof[i];
				static if (defaultVal.length > 0)
					out_ ~= "  " ~ fieldKey ~ ": \"" ~ defaultVal ~ "\";\n";
				else
					out_ ~= "  " ~ fieldKey ~ (optional ? "?: " : ": ") ~ tsType ~ ";\n";
			}
			else
			{
				out_ ~= "  " ~ fieldKey ~ (optional ? "?: " : ": ") ~ tsType ~ ";\n";
			}
		}
	}}

	return out_ ~ extrasSignature ~ "}\n";
}

/// Why the enum has no faithful TypeScript union, or null.
private template enumError(E)
{
	static if ([EnumMembers!E].sort.uniq.walkLength == EnumMembers!E.length)
		enum string enumError = null;
	else
		enum enumError = E.stringof ~ " has members with equal values, which serialize under one name";
}

string generateEnum(E)() pure
{
	static assert(checkWireSemanticsSites!(E, true, true));
	static assert(enumError!E is null, enumError!E);
	auto texts = wireSemanticsOf!(__traits(getAttributes, E)).dup;
	string values;
	static foreach (i, member; __traits(allMembers, E))
	{
		{
			// DraftOperation is serialized by its backing string to support the D keyword "return".
			static if (is(E == DraftOperation))
				enum wireValue = cast(string) __traits(getMember, E, member);
			else
			{
				enum wireValue = member;
				static if (is(OriginalType!E == string))
					static assert(cast(string) __traits(getMember, E, member) == wireValue,
						E.stringof ~ "." ~ member ~ " must have its member name as its wire value");
			}
			static if (i > 0)
				values ~= " | ";
			values ~= `"` ~ wireValue ~ `"`;
			foreach (text; wireSemanticsOf!(__traits(getAttributes, __traits(getMember, E, member))))
				texts ~= `- "` ~ wireValue ~ `":` ~ (text[0] == '\n' ? "" : " ") ~ text;
		}
	}
	return jsDoc("", texts) ~ "export type " ~ E.stringof ~ " = " ~ values ~ ";\n";
}

string generateAll() pure
{
	string out_ = jsDoc("", wireSemanticsOf!(__traits(getAttributes, ProtocolRules))) ~ "\n";

	static foreach (E; EmittedEnums)
		out_ ~= generateEnum!E() ~ "\n";

	// Dependency structs first (so they're declared before event structs reference them)
	static foreach (S; DepStructs)
		out_ ~= generateStruct!S() ~ "\n";

	static foreach (S; RootStructs)
		out_ ~= generateStruct!S() ~ "\n";

	out_ ~= jsDoc("", wireSemanticsOf!(__traits(getAttributes, TaskPromptPreview))) ~ "export type TaskPromptPreview = ";
	static foreach (i, Variant; TaskPromptPreview.Variants)
		out_ ~= (i ? " | " : "") ~ Variant.stringof;
	out_ ~= ";\n\n";

	out_ ~= "export type AgnosticEvent = StopHookSummary";
	static foreach (S; EventStructs)
		out_ ~= " | " ~ S.stringof;
	out_ ~= ";\n\n";

	out_ ~= "export type ControlMessage = ";
	static foreach (i, S; ServerControlMessages)
		out_ ~= (i ? " | " : "") ~ S.stringof;
	out_ ~= ";\n\n";

	return out_;
}

// Compute the entire output at compile time.
enum protocolTypeScript = generateAll();
private enum protocolRulesTexts = wireSemanticsOf!(__traits(getAttributes, ProtocolRules));
static assert(protocolRulesTexts.canFind(protocolHandshakeRule), "ProtocolRules must document the handshake");
private enum protocolRulesDoc = jsDoc("", protocolRulesTexts);
static assert(protocolRulesDoc.length && protocolTypeScript[0 .. protocolRulesDoc.length] == protocolRulesDoc);
private enum firstExport = protocolTypeScript.indexOf("\nexport ");
static assert(firstExport >= 0 && protocolRulesDoc.length <= firstExport);
static assert(protocolTypeScript.indexOf(`export type TaskDiagnosticSeverity = "info" | "warning" | "error";`) >= 0);
static assert(protocolTypeScript.indexOf("severity: TaskDiagnosticSeverity;") >= 0);

private struct OptionalEnumDefault
{
	@JSONOptional HistoryOutlineKind value = HistoryOutlineKind.agent;
}
static assert(generateStruct!OptionalEnumDefault().indexOf(
	`value?: Exclude<HistoryOutlineKind, "agent">;`) >= 0);

private enum CodegenTestEnum : string { added = "added", deleted = "deleted" }
private enum MismatchedWireEnum : string { kill = "stop" }
static assert(!__traits(compiles, generateEnum!MismatchedWireEnum()));
static assert(generateEnum!CodegenTestEnum() == "export type CodegenTestEnum = \"added\" | \"deleted\";\n");

string fnv1a64Hex(string input) pure
{
	ulong hash = 0xcbf29ce484222325UL;
	foreach (ubyte value; cast(const(ubyte)[]) input)
		hash = (hash ^ value) * 0x100000001b3UL;

	enum digits = "0123456789abcdef";
	char[16] hex;
	foreach_reverse (ref digit; hex)
	{
		digit = digits[hash & 0xf];
		hash >>= 4;
	}
	return hex[].idup;
}

string generateWorkspaceRouteSegments() pure
{
	string out_ = "export const workspaceRouteSegments = {\n";
	static foreach (name; __traits(allMembers, WorkspaceRouteSegment))
		out_ ~= "  " ~ name ~ `: "` ~ cast(string) __traits(getMember, WorkspaceRouteSegment, name) ~ "\",\n";
	return out_ ~ "} as const;\n\n";
}

enum protocolTypeScriptBody = protocolTypeScript ~ generateWorkspaceRouteSegments();
enum protocolFingerprint = fnv1a64Hex(protocolTypeScriptBody);
private enum fingerprintLine = `export const PROTOCOL_FINGERPRINT = "` ~ protocolFingerprint ~ "\";\n";
enum protocolTypeScriptModule = protocolTypeScriptBody ~ fingerprintLine;

unittest
{
	import std.algorithm : all, endsWith;

	assert(fnv1a64Hex("") == "cbf29ce484222325");
	assert(fnv1a64Hex("a") == "af63dc4c8601ec8c");
	assert(protocolFingerprint.length == 16);
	assert(protocolFingerprint.all!(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')));
	assert(protocolTypeScriptModule.endsWith(fingerprintLine));
	auto body = protocolTypeScriptModule[0 .. $ - fingerprintLine.length];
	assert(protocolFingerprint == fnv1a64Hex(body));
	auto routes = body.indexOf("\nexport const workspaceRouteSegments = {\n");
	assert(routes >= 0);
	assert(body[routes .. $].indexOf("\n  task: \"task\",\n") >= 0);
}

unittest
{
	struct Original
	{
		/// Original implementation documentation.
		@WireSemantics("The server supplies the value.")
		struct Payload
		{
			@WireSemantics("Counts accepted items.")
			int count;
		}
	}

	struct ChangedStruct
	{
		/// Original implementation documentation.
		@WireSemantics("The client supplies the value.")
		struct Payload
		{
			@WireSemantics("Counts accepted items.")
			int count;
		}
	}

	struct ChangedField
	{
		/// Original implementation documentation.
		@WireSemantics("The server supplies the value.")
		struct Payload
		{
			@WireSemantics("Counts rejected items.")
			int count;
		}
	}

	struct ChangedComment
	{
		/// Revised implementation documentation.
		@WireSemantics("The server supplies the value.")
		struct Payload
		{
			@WireSemantics("Counts accepted items.")
			int count;
		}
	}

	enum original = generateStruct!(Original.Payload)();
	enum changedStruct = generateStruct!(ChangedStruct.Payload)();
	enum changedField = generateStruct!(ChangedField.Payload)();
	enum changedComment = generateStruct!(ChangedComment.Payload)();

	assert(original ==
		"/**\n * The server supplies the value.\n */\nexport interface Payload {\n"
		~ "  /**\n   * Counts accepted items.\n   */\n  count: number;\n}\n");
	assert(original != changedStruct);
	assert(fnv1a64Hex(original) != fnv1a64Hex(changedStruct));
	assert(original != changedField);
	assert(fnv1a64Hex(original) != fnv1a64Hex(changedField));
	assert(original == changedComment);
}

unittest
{
	struct Original
	{
		@WireSemantics("Applies to new requests.\nThe server chooses the state.")
		enum State : string
		{
			@WireSemantics("The request is queued.")
			pending = "pending",
		}
	}

	struct ChangedEnum
	{
		@WireSemantics("Applies to retried requests.\nThe server chooses the state.")
		enum State : string
		{
			@WireSemantics("The request is queued.")
			pending = "pending",
		}
	}

	struct ChangedMember
	{
		@WireSemantics("Applies to new requests.\nThe server chooses the state.")
		enum State : string
		{
			@WireSemantics("The request is awaiting approval.")
			pending = "pending",
		}
	}

	enum original = generateEnum!(Original.State)();
	enum changedEnum = generateEnum!(ChangedEnum.State)();
	enum changedMember = generateEnum!(ChangedMember.State)();

	assert(original ==
		"/**\n * Applies to new requests.\n * The server chooses the state.\n"
		~ " * - \"pending\": The request is queued.\n */\nexport type State = \"pending\";\n");
	assert(original != changedEnum);
	assert(fnv1a64Hex(original) != fnv1a64Hex(changedEnum));
	assert(original != changedMember);
	assert(fnv1a64Hex(original) != fnv1a64Hex(changedMember));
}

unittest
{
	static assert(jsDoc("", ["First line.\nSecond line.", "Another annotation."]) ==
		"/**\n * First line.\n * Second line.\n * Another annotation.\n */\n");
	static assert(!__traits(compiles, { enum rendered = jsDoc("", [""]); }));
	static assert(!__traits(compiles, { enum rendered = jsDoc("", ["Closes */ the block."]); }));
	static assert(!__traits(compiles, { enum rendered = jsDoc("", ["Trailing space. \nNext line."]); }));
	static assert(!__traits(compiles, { enum rendered = jsDoc("", ["Trailing tab.\t"]); }));
	static assert(!__traits(compiles, { enum rendered = jsDoc("", ["Trailing NBSP.\u00a0\nNext line."]); }));
	static assert(!__traits(compiles, { enum rendered = jsDoc("", ["Trailing em space.\u2003"]); }));
	static foreach (separator; ["\r", "\v", "\f", "\u0085", "\u2028", "\u2029"])
		static assert(!__traits(compiles, { enum rendered = jsDoc("", ["First line." ~ separator ~ "Next line."]); }));
}

unittest
{
	@WireSemantics
	struct BareAnnotation {}

	@WireSemantics("Route semantics.")
	enum AnnotatedRoute : string { task = "task" }

	enum AnnotatedRouteMember : string
	{
		@WireSemantics("Task route semantics.")
		task = "task",
	}

	@WireSemantics("Internal type semantics.")
	struct AnnotatedInternal {}

	struct AnnotatedInternalField
	{
		@WireSemantics("Internal field semantics.")
		int value;
	}

	static assert(!__traits(compiles, { enum rendered = generateStruct!BareAnnotation(); }));
	static assert(!__traits(compiles, checkWireSemanticsSites!(AnnotatedRoute, false, false)));
	static assert(!__traits(compiles, checkWireSemanticsSites!(AnnotatedRouteMember, false, false)));
	static assert(!__traits(compiles, checkWireSemanticsSites!(AnnotatedInternal, false, false)));
	static assert(!__traits(compiles, checkWireSemanticsSites!(AnnotatedInternalField, true, false)));
}

unittest
{
	struct StaticField
	{
		@(cast(immutable) WireSemantics("No output site."))
		static int value;
	}

	struct AnnotatedOverload
	{
		void action() {}
		@WireSemantics("No output site.")
		void action(int value) {}
	}

	struct NestedEnum
	{
		enum Values
		{
			@WireSemantics("No output site.")
			value,
		}
	}

	struct QualifiedField
	{
		@(cast(immutable) WireSemantics("Qualified wire text."))
		int value;
	}

	struct InvalidQualifiedField
	{
		@(cast(const) WireSemantics("Closes */ the block."))
		int value;
	}

	struct DuplicateExtras
	{
		@WireSemantics("First extras field.")
		JSONExtras first;
		JSONExtras second;
	}

	static assert(!__traits(compiles, { enum rendered = generateStruct!StaticField(); }));
	static assert(!__traits(compiles, { enum rendered = generateStruct!AnnotatedOverload(); }));
	static assert(!__traits(compiles, { enum rendered = generateStruct!NestedEnum(); }));
	static assert(generateStruct!QualifiedField().indexOf(" * Qualified wire text.\n") >= 0);
	static assert(!__traits(compiles, { enum rendered = generateStruct!InvalidQualifiedField(); }));
	static assert(!__traits(compiles, { enum rendered = generateStruct!DuplicateExtras(); }));
}

unittest
{
	struct Original
	{
		enum State
		{
			available,
			@WireSemantics("The agent is missing.")
			not_installed,
		}
	}

	struct Changed
	{
		enum State
		{
			available,
			@WireSemantics("The agent could not be found.")
			not_installed,
		}
	}

	enum original = generateEnum!(Original.State)();
	enum changed = generateEnum!(Changed.State)();
	assert(original ==
		"/**\n * - \"not_installed\": The agent is missing.\n */\n"
		~ "export type State = \"available\" | \"not_installed\";\n");
	assert(original != changed);
	assert(fnv1a64Hex(original) != fnv1a64Hex(changed));
}

unittest
{
	import cydo.foundation.json : toJson;

	struct QualifiedAttributes
	{
		alias QualifiedOptional = const(JSONOptional);
		@QualifiedOptional int field;
		@(cast(const) TSType("number")) JSONFragment fragment;
	}

	enum generated = generateStruct!QualifiedAttributes();
	assert(generated.indexOf("  field: number;\n") >= 0);
	assert(generated.indexOf("  fragment: unknown;\n") >= 0);
	assert(toJson(QualifiedAttributes(0, JSONFragment("null"))) == `{"field":0,"fragment":null}`);
}

unittest
{
	static foreach (E; AliasSeq!(HistoryBoundaryKind, LocalCommandRecoveryRole))
		assert(protocolTypeScriptModule.indexOf(generateEnum!E()) >= 0, E.stringof);

	assert(protocolTypeScriptModule.indexOf("  kind: HistoryBoundaryKind;\n") >= 0);
	assert(protocolTypeScriptModule.indexOf("  role: LocalCommandRecoveryRole;\n") >= 0);
}

unittest
{
	static foreach (S; AliasSeq!(CommandInput, CollabAgentInput, SubAgentActivityInput))
		assert(protocolTypeScriptModule.indexOf(generateStruct!S()) >= 0, S.stringof);
}

@("Session init and metadata wire semantics are included in the fingerprint body")
unittest
{
	import std.algorithm : startsWith;

	static foreach (S; AliasSeq!(SessionInitEvent, SessionMetadataEvent))
	{{
		enum declaration = generateStruct!S();
		assert(declaration.startsWith("/**\n"), S.stringof ~ " needs a wire-semantics annotation");
		assert(protocolTypeScriptBody.indexOf(declaration) >= 0, S.stringof);
	}}
}

unittest
{
	import std.typecons : Tuple;

	enum Unemitted { value }
	struct Field(T) { T value; }

	template rejects(T, string error)
	{
		static assert(tsType!T.error == error, tsType!T.error);
		static assert(!__traits(compiles, generateStruct!(Field!T)()));
		enum rejects = true;
	}

	// The same wrapper compiles for supported types.
	static assert(generateStruct!(Field!(Nullable!(immutable(string)[])))().indexOf("  value: string[] | null;\n") >= 0);
	static assert(generateStruct!(Field!(Nullable!int[]))().indexOf("  value: (number | null)[];\n") >= 0);
	static assert(generateStruct!(Field!JSONFragment)().indexOf("  value: unknown;\n") >= 0);

	static assert(rejects!(const int, "qualified type const(int) is not supported"));
	static assert(rejects!(immutable string, "qualified type immutable(string) is not supported"));
	static assert(rejects!(const(int)[], "qualified type const(int) is not supported"));
	static assert(rejects!(Tuple!(int, string), "Tuple!(int, string) is not an emitted struct or enum"));
	static assert(rejects!(int[2], "unsupported type int[2]"));
	static assert(rejects!(string[int], "string[int] has non-string keys"));
	static assert(rejects!(int[HistoryOutlineKind], "int[HistoryOutlineKind] has non-string keys"));
	static assert(rejects!(Nullable!(Nullable!int), "Nullable!(Nullable!int) has two null states"));
	static assert(rejects!(Unemitted, "Unemitted is not an emitted struct or enum"));
	static assert(rejects!(TSType, "TSType is not an emitted struct or enum"));
	static assert(rejects!(JSONExtras[], tsType!JSONExtras.error));
	static assert(rejects!(char[], "unsupported type char"));
	static foreach (T; AliasSeq!(byte, ubyte, short, ushort, char, wchar, dchar, real, void*, Object))
		static assert(rejects!(T, "unsupported type " ~ T.stringof));
	// Errors propagate through supported containers.
	static assert(rejects!(Nullable!(short[string])[], "unsupported type short"));

	enum Distinct { first = 0, second = 1 }
	enum Duplicate { first = 0, second = 0 }
	static assert(__traits(compiles, generateEnum!Distinct()));
	static assert(enumError!Duplicate == "Duplicate has members with equal values, which serialize under one name");
	static assert(!__traits(compiles, generateEnum!Duplicate()));
}
