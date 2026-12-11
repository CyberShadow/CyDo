/// CTFE-based TypeScript codegen for cydo.protocol structs.
module cydo.protocol.typescript;

import std.conv : to;

import std.meta : AliasSeq, Filter, staticIndexOf;
import std.string : indexOf;
import std.typecons : Nullable;
import std.traits : Fields, FieldNameTuple, isArray, ForeachType, OriginalType, Unqual;
import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONExtras;
import cydo.protocol;

// ---------------------------------------------------------------------------
// Compile-time type name mapping
// ---------------------------------------------------------------------------

template tsTypeName(T)
{
	static if (is(Unqual!T == string))
		enum tsTypeName = "string";
	else static if (is(T == bool))
		enum tsTypeName = "boolean";
	else static if (is(T == int) || is(T == uint) || is(T == double) || is(T == float) || is(T == long) || is(T == size_t))
		enum tsTypeName = "number";
	else static if (is(T == JSONFragment))
		enum tsTypeName = "unknown";
	else static if (is(T == HistoryBoundaryKind))
		enum tsTypeName = `"user" | "provisional_user" | "agent_turn"`;
	else static if (is(T == LocalCommandRecoveryRole))
		enum tsTypeName = `"invocation" | "output"`;
	else static if (is(T == JSONExtras))
		enum tsTypeName = "__jsonextras__";
	else static if (is(T == enum))
		enum tsTypeName = T.stringof;
	else static if (is(T == V[K], V, K))
		enum tsTypeName = "Record<" ~ tsTypeName!K ~ ", " ~ tsTypeName!V ~ ">";
	else static if (isArray!T)
		enum tsTypeName = tsTypeName!(ForeachType!T) ~ "[]";
	else static if (is(T == Nullable!U, U))
		enum tsTypeName = tsTypeName!U ~ " | null";
	else static if (is(T == struct))
		enum tsTypeName = T.stringof;
	else
		enum tsTypeName = "unknown";
}

// ---------------------------------------------------------------------------
// UDA helpers
// ---------------------------------------------------------------------------

template hasUDA(alias sym, UDA)
{
	enum hasUDA = (){
		foreach (attr; __traits(getAttributes, sym))
			static if (is(typeof(attr) == UDA) || is(attr == UDA))
				return true;
		return false;
	}();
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
		enum fieldTypeName = tsTypeName!T;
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
	enum isAgnosticEventStruct = isEventStruct!T
		&& !is(T == BrowserSubmissionDuplicateEvent) && !is(T == BrowserSubmissionRejectedEvent);
}

alias EventStructs = Filter!(isAgnosticEventStruct, allProtocolStructs);

// ---------------------------------------------------------------------------
// Dependency collection
// ---------------------------------------------------------------------------

// Follow the same containers as tsTypeName to find named DTO dependencies.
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
		enum needsStruct = !is(T == TaskPromptPreview) && staticIndexOf!(T, Structs) < 0
			&& dependencyFilter!Structs.matches!T;
	}

	alias Added = Filter!(needsStruct, allProtocolStructs);
	static if (Added.length == 0)
		alias collectDependencies = Structs;
	else
		alias collectDependencies = collectDependencies!(Structs, Added);
}

alias TaskEnvelopes = AliasSeq!(TaskEventEnvelope, TaskEventSeqEnvelope,
	TaskHistoryBoundaryReplacedEnvelope, UnconfirmedUserEventEnvelope, SequencedUserReceipt);
alias ServerControlMessages = AliasSeq!(
	TaskCreatedMessage, TasksListMessage, TaskUpdatedMessage, TaskPromptsMessage,
	TaskSettingsMessage, TaskReloadMessage, FocusHintMessage, TitleUpdateMessage,
	TaskHistoryStartMessage, TaskHistoryEndMessage, WorkspacesListMessage,
	TaskTypesListMessage, ProjectTaskTypesListMessage, AgentsListMessage,
	HistoryOperationsMessage, BrowserSubmissionDuplicateEvent, BrowserSubmissionRejectedEvent,
	ErrorMessage, UndoPreviewMessage, UndoResultMessage, SuggestionsUpdateMessage,
	AskUserQuestionMessage, AskUserDraftUpdatedMessage, PermissionPromptMessage,
	PermissionPromptTimeoutCancelledMessage, PermissionDraftUpdatedMessage,
	DraftUpdatedMessage, DraftImagesUpdatedMessage, TaskWriteResultMessage,
	ServerStatusMessage, TaskDeletedMessage, NoticesListMessage, AgentUsageMessage, ScanStatusMessage);
alias BrowserRequests = AliasSeq!(RequestHistory, SetDraftRequest, RemoveDraftImagesRequest,
	SetAskUserDraftRequest, SetPermissionDraftRequest, WsMessage, DeniedCall, RetryCommandInput,
	AskUserQuestionResponse, PermissionPromptResponse);
alias HttpPayloads = AliasSeq!(DirectoryListing, GitCommitView, GitFileDiff,
	GitCommitSubjectsRequest, GitCommitSubjects, DraftImageUploadResponse, SessionInfo, RawHistorySource);

alias RootStructs = AliasSeq!(EventStructs, StopHookSummary, HookInfo, TaskEnvelopes,
	ServerControlMessages, BrowserRequests, HttpPayloads, CarrierResult, FailedQuestionResult, AskUserQuestionAnswers, TaskPromptPreview.Variants);
alias EmittedStructs = collectDependencies!RootStructs;

private template isDependencyStruct(T)
{
	enum isDependencyStruct = staticIndexOf!(T, RootStructs) < 0
		&& staticIndexOf!(T, EmittedStructs) >= 0;
}

private template isDependencyEnum(T)
{
	// These enums have inline wire types in tsTypeName.
	enum isDependencyEnum = !is(T == HistoryBoundaryKind) && !is(T == LocalCommandRecoveryRole)
		&& dependencyFilter!EmittedStructs.matches!T;
}

alias DepStructs = Filter!(isDependencyStruct, allProtocolStructs);
alias EmittedEnums = AliasSeq!(Filter!(isDependencyEnum, allProtocolEnums),
	WsRequestType, DraftSaveTrigger);

alias NonWireProtocolDecls = AliasSeq!(
	TSType, Description, TranslatedEventHead, TranslatedEvent, Base, CommandInput,
	TaskPromptOutcome, WorkspaceRouteSegment,
	PermissionAllow, PermissionDeny, QuestionResult, AnswerResult, BatchResultEnvelope);

private template protocolDeclsCovered(Decls...)
{
	static foreach (Decl; Decls)
		static assert(staticIndexOf!(Decl, EmittedStructs, EmittedEnums,
			TaskPromptPreview, HistoryBoundaryKind, LocalCommandRecoveryRole,
			NonWireProtocolDecls) >= 0,
			Decl.stringof ~ " must be generated or listed in NonWireProtocolDecls");

	enum protocolDeclsCovered = true;
}

static assert(protocolDeclsCovered!(allProtocolStructs, allProtocolEnums));

private struct UnregisteredProtocolDecl {}
static assert(!__traits(compiles, protocolDeclsCovered!UnregisteredProtocolDecl));

// ---------------------------------------------------------------------------
// Code generation
// ---------------------------------------------------------------------------

string generateStruct(S)() pure
{
	string out_ = "export interface " ~ S.stringof ~ " {\n";
	bool hasExtras = false;

	static foreach (i, FT; Fields!S)
	{{
		enum fname = FieldNameTuple!S[i];
		enum fieldType = fieldTypeName!(FT, S.tupleof[i]);
		static if (is(FT == enum) && hasUDA!(S.tupleof[i], JSONOptional))
			enum tsType = "Exclude<" ~ fieldType ~ ", \"" ~ (S.init.tupleof[i]).to!string ~ "\">";
		else
			enum tsType = fieldType;

		// JSONExtras — emit as index signature at end, skip the field itself
		static if (is(FT == JSONExtras))
		{
			hasExtras = true;
		}
		// `extras` fields of type JSONFragment carry opaque key/value pairs (always an object).
		else static if (is(FT == JSONFragment) && fname == "extras" && !hasUDA!(S.tupleof[i], TSType))
		{
			out_ ~= "  extras?: Record<string, unknown>;\n";
		}
		else
		{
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

	if (hasExtras)
		out_ ~= "  [key: string]: unknown;\n";

	out_ ~= "}\n";
	return out_;
}

string generateEnum(E)() pure
{
	string out_ = "export type " ~ E.stringof ~ " = ";
	static foreach (i, member; __traits(allMembers, E))
	{
		static if (is(OriginalType!E == string))
			static assert(cast(string) __traits(getMember, E, member) == member,
				E.stringof ~ "." ~ member ~ " must have its member name as its wire value");
		static if (i > 0)
			out_ ~= " | ";
		out_ ~= `"` ~ member ~ `"`;
	}
	return out_ ~ ";\n";
}

string generateAll() pure
{
	string out_;

	static foreach (E; EmittedEnums)
		out_ ~= generateEnum!E() ~ "\n";

	// Dependency structs first (so they're declared before event structs reference them)
	static foreach (S; DepStructs)
		out_ ~= generateStruct!S() ~ "\n";

	static foreach (S; RootStructs)
		out_ ~= generateStruct!S() ~ "\n";

	out_ ~= "export type TaskPromptPreview = ";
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
static assert(protocolTypeScript.indexOf(`export type TaskDiagnosticSeverity = "info" | "warning" | "error";`) >= 0);
static assert(protocolTypeScript.indexOf("severity: TaskDiagnosticSeverity;") >= 0);

private enum OptionalEnumValues : string { added = "added", deleted = "deleted" }
private struct OptionalEnumDefault
{
	@JSONOptional OptionalEnumValues value = OptionalEnumValues.deleted;
}
static assert(generateStruct!OptionalEnumDefault().indexOf(
	`value?: Exclude<OptionalEnumValues, "deleted">;`) >= 0);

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

string protocolFingerprintOf(string types, int revision) pure
{
	return fnv1a64Hex(types ~ "\nprotocol-revision " ~ revision.to!string);
}

enum protocolFingerprint = protocolFingerprintOf(protocolTypeScript, protocolRevision);
string generateWorkspaceRouteSegments() pure
{
	string out_ = "export const workspaceRouteSegments = {\n";
	static foreach (name; __traits(allMembers, WorkspaceRouteSegment))
		out_ ~= "  " ~ name ~ `: "` ~ cast(string) __traits(getMember, WorkspaceRouteSegment, name) ~ "\",\n";
	return out_ ~ "} as const;\n\n";
}

enum protocolTypeScriptModule = protocolTypeScript ~ generateWorkspaceRouteSegments()
	~ `export const PROTOCOL_FINGERPRINT = "`
	~ protocolFingerprint ~ "\";\n";

unittest
{
	import std.algorithm : all, endsWith;

	assert(fnv1a64Hex("") == "cbf29ce484222325");
	assert(fnv1a64Hex("a") == "af63dc4c8601ec8c");
	assert(protocolFingerprintOf("a", 1) != protocolFingerprintOf("a", 2));
	assert(protocolFingerprintOf("a", 1) != protocolFingerprintOf("b", 1));
	assert(protocolFingerprint.length == 16);
	assert(protocolFingerprint.all!(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')));
	assert(protocolTypeScriptModule.endsWith(
		`export const PROTOCOL_FINGERPRINT = "` ~ protocolFingerprint ~ "\";\n"));
}
