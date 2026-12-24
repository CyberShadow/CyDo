module cydo.agent.drivers.agy;

import cydo.agent.history_index : HistoryIndex, HistoryLocatorIndex;
import core.lifetime : move;

import cydo.runtime.launch.types : MemoryKill;

import core.time : Duration, msecs, seconds;

import std.traits : FieldNameTuple;
import std.algorithm : map, startsWith;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.file : attrIsDir, attrIsFile, exists, isDir, mkdirRecurse, rmdirRecurse;
import std.format : format;
import std.logger : warningf;
import std.path : baseName, buildPath, dirName;
import std.string : indexOf, strip;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.sys.timing : setTimeout;
import ae.utils.array : nonNull;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, OwnedJSONFragment, JsonKind, JsonParser, isOwnedJson, jsonCustomDeserializer, jsonParse, jsonView, SerializedObject, toJson;
import ae.utils.vec : Vec;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.promise.await : async, await;
import ae.utils.time.types : AbsTime;

import cydo.agent.acp;
import cydo.agent.drivers.agy_lifecycle;
import cydo.agent.drivers.agy_subagent_routes : AgySubagentHub, AgySubagentRoute;
import cydo.agent.drivers.agy_subagents : AgySubagentRuns, agyChildConversationIds, edgeDiscovery, findAgySubagentParent,
	readAgyOpeningPrompt, readAgySubagentEdges, readKilledAgySubagents, scanAgySubagentTree;
import cydo.agent.contract : ActionState, ActionSupport, Agent, HistoryTarget, ResourceLiveState, DiscoveredSession, DriverHistory, DriverHistoryLaunch, DriverHistoryLockPolicy,
	DriverServedHistoryAgent, HistoryReplay, InterruptedToolCallRepair, NativeSessionMetadataAgent,
	NativeTitleAgent, PersistedHistoryBoundary, RewindResult, SessionConfig, SessionMeta, UncorrelatedMcpAgent;
import cydo.agent.contract : HistoryAccess, ResourceDiscovery;
import cydo.agent.process : AgentProcess, EnvironmentEntry, ExecFailure, FramingMode, SpawnInvocation, ReadinessQueue, TaskSpawnOptions;
import cydo.agent.session : ImageInputCapability, UnsupportedModelEffort, InputState, LiveSwitchStateObserver, LiveSwitchSession, OpenedModelReport, ResourceSessionCallbacks, AgentSession, AgentSubmissionReceipt, BackgroundWork,
	 DeferredProcessSession, DeferredToolCallsSession, EndingCause, EndMode, MessageSource, ModelChange,
	NativeHistoryMutationSession, NativeRunHost, NativeTitleSource, PermissionPromptSession, SessionEnding, SubmissionHistoryCancelled,
	ToolPermissionRequest;
import cydo.agent.session_output : SessionOutput;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt,
	ToolCallDecision, ToolCallRuling;
import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation, TokenUsageProducer, TokenUsageSink, tokenCountForDisplay;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageSource, PlanUsageSourceClosed,
	PlanUsageMeasure, PlanUsageMeasureKind, PlanUsageRow;
import cydo.foundation.platform.path : existingPathAttributes;
import cydo.foundation.system.framing : isSystemFramed, ParsedSystemFraming,
	stripTaskSystemPromptWrapper, tryParseSystemFraming;
import cydo.foundation.system.known_messages : isHarnessFramed, KnownSystemMessageKind, KnownSystemMessageMatch,
	tryKnownSystemMessageMatch;
import cydo.foundation.text.title : truncateTitle;
import cydo.protocol;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.environment : effectiveChildEnvValue, nativeProfileHomeVariable;
import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath, effectiveEnvValue,
	executableMountPaths, prepareProcessLaunch, resolveExecutablePath;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : LaunchLease, NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportRequirement, ProcessLaunch, ResolvedSandbox;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
version (unittest) import cydo.runtime.launch.types : LaunchIsolation, LinuxLaunchRecipe, testLaunch;

// ---------------------------------------------------------------------------
// ACP update -> CyDo TranslatedEvent translator (shared by live & session/load)
// ---------------------------------------------------------------------------

private bool isAgyToolFrame(const ref AcpSessionUpdate update)
{
	return update.sessionUpdate == "tool_call" || update.sessionUpdate == "tool_call_update";
}


private ptrdiff_t agyCompoundToolSeparator(const ref AcpSessionUpdate update)
{
	return isAgyToolFrame(update) ? update.toolCallId.indexOf(':') : -1;
}

private string unknownAgyCompoundTool(string child)
{
	return "Antigravity produced a compound tool id for unknown subagent " ~ child;
}

private final class AgyCutTracker
{
	private string step_;
	private bool disabled_;
	private string systemKeyword_;

	this(string systemKeyword)
	{
		systemKeyword_ = systemKeyword;
	}

	void record(string step)
	{
		if (!disabled_ && step.length > 0)
			step_ = step;
	}

	void clear() { step_ = null; }

	void disable()
	{
		clear();
		disabled_ = true;
	}

	HistoryBoundary takeUserBoundary(string text, bool steering = false)
	{
		scope (exit) clear();
		if (step_.length > 0 && !steering && !isHarnessFramed(systemKeyword_, text))
			return HistoryBoundary("before:" ~ step_, HistoryBoundaryKind.user);
		return HistoryBoundary.init;
	}

	HistoryBoundary turnBoundary() const
	{
		if (step_.length > 0)
			return HistoryBoundary("through:" ~ step_, HistoryBoundaryKind.agent_turn);
		return HistoryBoundary.init;
	}
}

/// Translates ACP `session/update` notifications into CyDo `TranslatedEvent`s
/// for both live turns and `session/load` replay.
///
/// Delimits each inference pass into its own assistant row by emitting an
/// intermediate `turn/stop` before opening the next pass:
/// 1. Non-empty `agent_thought_chunk` / `agent_message_chunk`: when `messageId`
///    is present (Antigravity >=1.5.31), a boundary occurs whenever a row is
///    open with a different step id; without `messageId` (1.5.23), a boundary
///    occurs whenever the open row already has a `tool_call`.
/// 2. `tool_call`: a boundary occurs when the open row already has a `tool_call`
///    and a `usage_update` arrived after that row's last `tool_call`.
///
/// Replay limit: `session/load` omits `usage_update` (and 1.5.23 deduplicates
/// identical `used` counts), so consecutive silent tool-only passes merge into
/// one row in those cases.
package(cydo.agent) final class AgyUpdateTranslator
{
	private enum RowTools { none, called, usageAfterCall }

	private string activeItemId_;
	private string activeItemType_;
	private int nextItemSeq_;
	private enum OpenToolState { running, cancelledBare }
	private struct OpenTool
	{
		string rawToolName;
		OpenToolState state;
		size_t turn;
		bool daemon;
	}
	// A bare failed update leaves a placeholder for one full failed follow-up.
	// Both use the same record as the unfinished tool, regardless of cancellation
	// scope or which root prompt is outstanding.
	private OpenTool[string] openTools_;
	private size_t turn_;
	private bool rowOpen_;
	private string rowStep_;
	private RowTools rowTools_;
	private string model_;
	private string effort_;
	private bool replayMode_;
	private bool replayHasAssistantOutput_;
	private string turnResultText_;
	private AgyCutTracker cuts_;

	this(bool replayMode = false, string initialModel = null, string initialEffort = null, AgyCutTracker cuts = null)
	{
		replayMode_ = replayMode;
		model_ = initialModel;
		effort_ = initialEffort;
		cuts_ = cuts;
	}

	@property string model() const { return model_; }
	@property string effort() const { return effort_; }
	@property void model(string value) { model_ = value; }
	@property void effort(string value) { effort_ = value; }

	private static bool isBareToolUpdate(const ref AcpSessionUpdate upd)
	{
		return upd.rawOutput.json.length == 0 && upd.content.json.length == 0;
	}

	bool hasOpenTool(string callId) const
	{
		if (callId.length == 0)
			return false;
		auto open = callId in openTools_;
		return open !is null && open.state == OpenToolState.running;
	}

	/// Whether a tool proves that the current turn is still running. agy can
	/// finish a turn while a daemon command is still running.
	private bool holdsTurn(const ref OpenTool open) const
	{
		return open.state == OpenToolState.running && open.turn == turn_ && !open.daemon;
	}

	bool hasRunningToolInTurn() const
	{
		foreach (ref open; openTools_.byValue)
			if (holdsTurn(open))
				return true;
		return false;
	}

	string toolName(const ref AcpSessionUpdate update) const
	{
		if (update.name.length)
			return update.name;
		auto open = update.toolCallId in openTools_;
		return open is null ? null : open.rawToolName;
	}

	bool isCurrentTurnOutput(const ref AcpSessionUpdate update) const
	{
		if (startsAgyActivity(update.sessionUpdate))
			return true;
		if (update.sessionUpdate != "tool_call_update")
			return false;
		auto open = update.toolCallId in openTools_;
		return open !is null && holdsTurn(*open);
	}

	private string nextItemId(string prefix)
	{
		return replayMode_
			? format("replay-%s-%d", prefix, ++nextItemSeq_)
			: format("%s-%d", prefix, ++nextItemSeq_);
	}

	private TranslatedEvent[] closeActiveStreamItem(string rawJson = null)
	{
		if (activeItemId_.length == 0)
			return null;
		ItemCompletedEvent ev;
		ev.item_id = activeItemId_;
		activeItemId_ = null;
		activeItemType_ = null;
		return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
	}

	private TranslatedEvent[] closeRow(string rawJson = null, UsageInfo usage = UsageInfo.init,
		HistoryBoundary historyBoundary = HistoryBoundary.init, bool endsRootTurn = false)
	{
		auto out_ = closeActiveStreamItem();
		if (rowOpen_)
		{
			TurnStopEvent stopEv;
			stopEv.model = model_;
			stopEv.usage = usage;
			stopEv.history_boundary = historyBoundary;
			stopEv.ends_root_turn = endsRootTurn;
			stopEv.uuid = historyBoundary.anchor;
			out_ ~= TranslatedEvent(toJson(stopEv), rawJson, AbsTime.init, 0);
		}
		rowOpen_ = false;
		rowStep_ = null;
		rowTools_ = RowTools.none;
		return out_;
	}

	private TranslatedEvent[] translateStreamChunk(string itemType, string deltaType,
		const ref AcpSessionUpdate upd, string rawJson, bool accumulateResult)
	{
		auto item = upd.contentItem();
		if (item.text.length == 0)
			return null;
		if (cuts_ !is null)
			cuts_.record(upd.messageId);
		TranslatedEvent[] out_;
		const bool boundary = upd.messageId.length > 0
			? (rowOpen_ && rowStep_ != upd.messageId)
			: (rowTools_ != RowTools.none);
		if (boundary)
			out_ ~= closeRow(rawJson);
		if (!rowOpen_)
			turnResultText_ = null;
		if (upd.messageId.length > 0)
			rowStep_ = upd.messageId;
		rowOpen_ = true;
		if (accumulateResult && item.type == "text")
			turnResultText_ ~= item.text;
		out_ ~= appendStreamChunk(itemType, deltaType, item.text, rawJson);
		return out_;
	}

	private TranslatedEvent[] appendStreamChunk(string itemType, string deltaType,
		string text, string rawJson)
	{
		if (text.length == 0)
			return null;
		TranslatedEvent[] out_;
		if (activeItemType_ != itemType)
		{
			out_ ~= closeActiveStreamItem();
			activeItemId_ = nextItemId(itemType);
			activeItemType_ = itemType;
			ItemStartedEvent startEv;
			startEv.item_id = activeItemId_;
			startEv.item_type = itemType;
			startEv.is_replay = replayMode_;
			out_ ~= TranslatedEvent(toJson(startEv), rawJson, AbsTime.init, 0);
		}
		if (replayMode_)
			replayHasAssistantOutput_ = true;
		ItemDeltaEvent deltaEv;
		deltaEv.item_id = activeItemId_;
		deltaEv.delta_type = deltaType;
		deltaEv.content = text;
		out_ ~= TranslatedEvent(toJson(deltaEv), rawJson, AbsTime.init, 0);
		return out_;
	}

	void beginTurn()
	{
		++turn_;
		resetTurnText();
	}

	/// Reset accumulated assistant text for a new turn.
	void resetTurnText()
	{
		turnResultText_ = null;
	}

	/// Return and clear the final assistant text accumulated during this turn.
	string takeTurnResultText()
	{
		auto text = turnResultText_;
		turnResultText_ = null;
		return text;
	}

	/// Close any open streaming block and assistant row without emitting a
	/// replay `turn/result`. Leaves openTools_ intact because
	/// background/daemon tool calls can complete in a later turn.
	TranslatedEvent[] closeOpenRow()
	{
		return closeRow();
	}

	/// Close any open streaming block and assistant row (called at end of turn or end of replay).
	/// Leaves openTools_ intact because terminal updates can arrive in a later turn.
	TranslatedEvent[] flushOpenItems(UsageInfo usage = UsageInfo.init, string stopRaw = null)
	{
		auto out_ = closeRow(stopRaw, usage, cuts_ is null ? HistoryBoundary.init : cuts_.turnBoundary(),
			endsRootTurn: cuts_ !is null);
		if (replayMode_ && replayHasAssistantOutput_)
		{
			replayHasAssistantOutput_ = false;
			TurnResultEvent doneEv;
			doneEv.subtype = "success";
			out_ ~= TranslatedEvent(toJson(doneEv), null);
		}
		return out_;
	}

	TranslatedEvent[] closeTurn(TurnResultEvent result)
	{
		auto events = closeOpenRow();
		replayHasAssistantOutput_ = false;
		auto text = takeTurnResultText();
		if (!result.is_error)
		{
			result.result = text;
			result.num_turns = 1;
		}
		return events ~ TranslatedEvent(toJson(result), null);
	}

	void endReplay()
	{
		assert(replayMode_);
		replayMode_ = false;
		resetTurnText();
	}

	TranslatedEvent[] userMessage(const ref AcpSessionUpdate upd, string rawJson, bool midTurn = false)
	{
		auto item = upd.contentItem();
		auto historyBoundary = cuts_ is null
			? HistoryBoundary.init : cuts_.takeUserBoundary(item.text, midTurn);
		if (item.type == "text" && item.text.length > 0)
		{
			ItemStartedEvent ev;
			ev.item_id = nextItemId("user");
			ev.item_type = "user_message";
			ev.text = item.text;
			ev.content = [ContentBlock("text", item.text)];
			ev.is_replay = replayMode_;
			ev.history_boundary = historyBoundary;
			ev.uuid = historyBoundary.anchor;
			return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
		}
		if (item.type == "image" && item.data.length > 0)
		{
			ItemStartedEvent ev;
			ev.item_id = nextItemId("user");
			ev.item_type = "user_message";
			ev.content = [ContentBlock("image", null, null, null, JSONFragment.init,
				item.data, item.mimeType)];
			ev.is_replay = replayMode_;
			ev.history_boundary = historyBoundary;
			ev.uuid = historyBoundary.anchor;
			return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
		}
		return null;
	}

	TranslatedEvent[] translate(JSONFragment rawUpdate)
	{
		auto upd = jsonParse!AcpSessionUpdate(rawUpdate.json);
		return translate(upd, rawUpdate.json.idup);
	}

	TranslatedEvent[] translate(const ref AcpSessionUpdate upd, string rawJson)
	{
		if (isAgyMetadata(upd.sessionUpdate))
		{
			if (upd.sessionUpdate == "usage_update" && rowTools_ == RowTools.called)
				rowTools_ = RowTools.usageAfterCall;
			return null;
		}

		switch (upd.sessionUpdate)
		{
		case "user_message_chunk":
		{
			auto prior = flushOpenItems();
			return prior ~ userMessage(upd, rawJson);
		}

		case "agent_message_chunk":
			return translateStreamChunk("text", "text_delta", upd, rawJson, true);

		case "agent_thought_chunk":
			return translateStreamChunk("thinking", "thinking_delta", upd, rawJson, false);

		case "tool_call":
		{
			enforce(upd.toolCallId.length > 0, "ACP tool_call missing toolCallId");
			enforce(upd.name.length > 0, "ACP tool_call missing name");
			TranslatedEvent[] out_;
			if (rowTools_ == RowTools.usageAfterCall)
				out_ ~= closeRow(rawJson);
			turnResultText_ = null;
			out_ ~= closeActiveStreamItem();
			rowOpen_ = true;
			rowTools_ = RowTools.called;
			auto callId = upd.toolCallId;
			auto rawInput = upd.rawInput.json.length > 0 ? upd.rawInput : JSONFragment("{}");
			string name, toolServer, toolSource;
			JSONFragment inputFrag;
			if (upd.name == "call_mcp_tool")
			{
				if (!tryUnwrapAgyMcpToolCall(rawInput, name, toolServer, toolSource, inputFrag))
				{
					name = upd.name;
					inputFrag = rawInput;
				}
			}
			else
			{
				decomposeToolName(upd.name, name, toolServer, toolSource, "_");
				inputFrag = rawInput;
			}

			if (cuts_ !is null && upd.name == "invoke_subagent")
				cuts_.disable();

			ItemStartedEvent ev;
			ev.item_id = callId;
			ev.item_type = "tool_use";
			ev.name = name;
			ev.tool_server = toolServer;
			ev.tool_source = toolSource;
			ev.input = inputFrag;
			ev.is_replay = replayMode_;
			if (replayMode_)
				replayHasAssistantOutput_ = true;
			out_ ~= TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0);

			if (upd.status == "completed" || upd.status == "failed")
			{
				auto result = extractToolResult(upd, upd.name);
				ItemCompletedEvent compEv;
				compEv.item_id = callId;
				compEv.is_error = result.isError;
				out_ ~= TranslatedEvent(toJson(compEv), rawJson, AbsTime.init, 0);

				ItemResultEvent resEv;
				resEv.item_id = callId;
				resEv.content = result.content;
				resEv.is_error = result.isError;
				resEv.tool_result = result.toolResult;
				out_ ~= TranslatedEvent(toJson(resEv), rawJson, AbsTime.init, 0);
			}
			else
				openTools_[callId] = OpenTool(upd.name, OpenToolState.running, turn_,
					isDaemonCommand(upd.name, rawInput));
			return out_;
		}

		case "tool_call_update":
		{
			if (upd.status != "completed" && upd.status != "failed")
				return null;

			TranslatedEvent[] out_;
			auto callId = upd.toolCallId;
			enforce(callId.length > 0, "ACP terminal tool_call_update missing toolCallId");

			auto open = callId in openTools_;
			enforce(open !is null, "ACP tool_call_update for unknown toolCallId: " ~ callId);
			final switch (open.state)
			{
			case OpenToolState.running:
			{
				auto rawToolName = open.rawToolName;
				if (upd.status == "failed" && isBareToolUpdate(upd))
					open.state = OpenToolState.cancelledBare;
				else
					openTools_.remove(callId);

				auto result = extractToolResult(upd, rawToolName);
				ItemCompletedEvent compEv;
				compEv.item_id = callId;
				compEv.is_error = result.isError;
				out_ ~= TranslatedEvent(toJson(compEv), rawJson, AbsTime.init, 0);

				ItemResultEvent resEv;
				resEv.item_id = callId;
				resEv.content = result.content;
				resEv.is_error = result.isError;
				resEv.tool_result = result.toolResult;
				out_ ~= TranslatedEvent(toJson(resEv), rawJson, AbsTime.init, 0);
				return out_;
			}
			case OpenToolState.cancelledBare:
			{
				enforce(upd.status == "failed" && !isBareToolUpdate(upd),
					"ACP unexpected terminal tool_call_update after cancellation follow-up for toolCallId: " ~ callId);
				auto rawToolName = open.rawToolName;
				openTools_.remove(callId);

				auto result = extractToolResult(upd, rawToolName);
				ItemResultEvent resEv;
				resEv.item_id = callId;
				resEv.content = result.content;
				resEv.is_error = result.isError;
				resEv.tool_result = result.toolResult;
				out_ ~= TranslatedEvent(toJson(resEv), rawJson, AbsTime.init, 0);
				return out_;
			}
			}
		}

		default:
			return [TranslatedEvent(
				makeUnrecognizedEvent("unknown ACP sessionUpdate: " ~ upd.sessionUpdate),
				rawJson, AbsTime.init, 0)];
		}
	}

	private static bool isDaemonCommand(string rawToolName, JSONFragment rawInput)
	{
		@JSONPartial static struct DaemonInput
		{
			bool IsDaemon;
		}

		return (rawToolName == "run_command" || rawToolName == "schedule")
			&& jsonParse!DaemonInput(rawInput.json).IsDaemon;
	}

	private static struct AgyToolResult
	{
		JSONFragment content;
		JSONFragment toolResult;
		bool isError;
	}

	private static AgyToolResult extractToolResult(const ref AcpSessionUpdate upd, string rawToolName)
	{
		AgyToolResult result;
		result.isError = upd.status == "failed";

		Nullable!int exitCode;
		if (rawToolName == "run_command")
			exitCode = extractAgyRunCommandExitCode(upd.rawOutput);

		auto entries = upd.toolCallContent();
		if (entries.length > 0)
		{
			static struct FileDiff
			{
				string type = "diff";
				string path;
				Nullable!string oldText;  // null for a new file
				string newText;
			}
			FileDiff[] diffs;
			foreach (ref entry; entries)
				if (entry.type == "diff" && entry.path.length > 0 && !entry.newText.isNull)
					diffs ~= FileDiff("diff", entry.path,
						entry.oldText is null ? Nullable!string.init : Nullable!string(entry.oldText), entry.newText.get);
			if (diffs.length > 0)
			{
				result.content = JSONFragment(toJson(diffs));
				return result;
			}

			string combined;
			foreach (ref entry; entries)
			{
				if (entry.content.text.length > 0)
				{
					if (combined.length > 0)
						combined ~= "\n";
					combined ~= entry.content.text;
				}
			}
			if (combined.length > 0)
			{
				if (rawToolName == "run_command")
				{
					auto parsed = parseAgyRunCommandWrapper(combined);
					combined = parsed.output;
					if (exitCode.isNull)
						exitCode = parsed.exitCode;
				}
				result.content = JSONFragment(toJson(combined));
			}
		}

		if (result.content.json is null)
		{
			if (upd.rawOutput.json !is null && upd.rawOutput.json.length > 0)
				result.content = upd.rawOutput;
			else
				result.content = JSONFragment(`""`);
		}

		if (rawToolName == "run_command" && !exitCode.isNull)
		{
			if (exitCode.get != 0)
				result.isError = true;
			result.toolResult = JSONFragment(format(`{"exitCode":%d}`, exitCode.get));
		}

		return result;
	}
}

private bool tryUnwrapAgyMcpToolCall(Fragment)(
	const Fragment rawInput,
	out string name,
	out string toolServer,
	out string toolSource,
	out Fragment input)
{
	@JSONPartial static struct CallMcpToolInput
	{
		string ServerName;
		string ToolName;
		Fragment Arguments;
	}
	CallMcpToolInput parsed;
	try
	{
		static if (is(Fragment == OwnedJSONFragment))
		{
			@JSONPartial static struct InputSpans
			{
				JSONFragment ServerName, ToolName, Arguments;
			}
			InputSpans spans;
			auto parser = JsonParser(rawInput.json, 0);
			parser.read(jsonCustomDeserializer(&spans));
			if (!spans.ServerName || !spans.ToolName || !spans.Arguments
				|| jsonView(spans.Arguments.json).type != JsonKind.object)
				return false;
			parsed.ServerName = jsonParse!string(spans.ServerName.json);
			parsed.ToolName = jsonParse!string(spans.ToolName.json);
			// The ACP input is immutable, including the captured argument span.
			auto offset = cast(size_t)(spans.Arguments.json.ptr - rawInput.json.ptr);
			parsed.Arguments = Fragment(rawInput.json[offset .. offset + spans.Arguments.json.length]);
		}
		else
		{
			parsed = jsonParse!CallMcpToolInput(rawInput.json);
			alias BorrowedObject = SerializedObject!(const char);
			if (!parsed.Arguments || jsonParse!BorrowedObject(parsed.Arguments.json).type != BorrowedObject.Type.object)
				return false;
		}
	}
	catch (Exception)
		return false;
	if (parsed.ServerName.length == 0 || parsed.ToolName.length == 0)
		return false;
	name = parsed.ToolName;
	toolServer = parsed.ServerName;
	toolSource = "mcp";
	input = parsed.Arguments;
	return true;
}

private struct ParsedAgyRunCommandOutput
{
	string output;
	Nullable!int exitCode;
}

private Nullable!int extractAgyRunCommandExitCode(JSONFragment rawOutput)
{
	if (rawOutput.json is null || rawOutput.json.length == 0)
		return Nullable!int.init;
	@JSONPartial static struct RawRunCommandOutput
	{
		@JSONOptional Nullable!int exit_code;
	}
	alias SO = SerializedObject!();
	try
	{
		if (jsonParse!SO(rawOutput.json).type != SO.Type.object)
			return Nullable!int.init;
		return jsonParse!RawRunCommandOutput(rawOutput.json).exit_code;
	}
	catch (Exception)
		return Nullable!int.init;
}

private ParsedAgyRunCommandOutput parseAgyRunCommandWrapper(string combined)
{
	import std.array : replace;
	import std.ascii : isDigit;

	auto normalized = combined.replace("\r\n", "\n");
	auto rest = normalized;
	// Antigravity 1.5.31 emits "Duration: ..." before the exit-code header on
	// slower/background commands, and replays 1.5.23 conversations with their
	// original "Created At:" / "Completed At:" timestamp lines.
	while (rest.startsWith("Created At: ") || rest.startsWith("Completed At: ")
		|| rest.startsWith("Duration: "))
	{
		auto nl = rest.indexOf('\n');
		if (nl < 0)
			return ParsedAgyRunCommandOutput(normalized);
		rest = rest[nl + 1 .. $];
	}

	enum exitPrefix = "Command exited with code ";
	if (!rest.startsWith(exitPrefix))
		return ParsedAgyRunCommandOutput(normalized);
	rest = rest[exitPrefix.length .. $];
	size_t pos = 0;
	if (pos < rest.length && rest[pos] == '-')
		pos++;
	size_t digitsStart = pos;
	while (pos < rest.length && isDigit(rest[pos]))
		pos++;
	if (pos == digitsStart || !rest[pos .. $].startsWith(".\n\n"))
		return ParsedAgyRunCommandOutput(normalized);
	Nullable!int exitCode;
	try
		exitCode = to!int(rest[0 .. pos]);
	catch (Exception)
		return ParsedAgyRunCommandOutput(normalized);
	rest = rest[pos + ".\n\n".length .. $];

	enum outputMarker = "Command output:\n";
	if (rest.startsWith(outputMarker))
		return ParsedAgyRunCommandOutput(rest[outputMarker.length .. $], exitCode);
	if (rest == "No output from the command.")
		return ParsedAgyRunCommandOutput("", exitCode);
	return ParsedAgyRunCommandOutput(normalized);
}

private JSONFragment buildAgySystemPromptMeta(string appendSystemPrompt)
{
	if (appendSystemPrompt.length == 0)
		return JSONFragment.init;
	struct SystemPromptMeta { string append; }
	struct AntigravityMeta { SystemPromptMeta systemPrompt; }
	struct MetaEnvelope { AntigravityMeta antigravity; }
	return JSONFragment(toJson(MetaEnvelope(AntigravityMeta(SystemPromptMeta(appendSystemPrompt)))));
}

private AcpMcpServerStdio[] buildAgyMcpServers(int tid, const ref SessionConfig config)
{
	if (config.mcpSocketPath.length == 0)
		return [];
	auto cydoBin = cydoBinaryPath;
	if (cydoBin.length == 0)
		return [];
	return [AcpMcpServerStdio(
		"cydo",
		cydoBin,
		["mcp-server"],
		[
			AcpMcpEnvVar("CYDO_TID", to!string(tid)),
			AcpMcpEnvVar("CYDO_SOCKET", config.mcpSocketPath.nonNull),
			AcpMcpEnvVar("CYDO_TOOL_PLACEHOLDERS", toJson(config.toolPlaceholders)),
			AcpMcpEnvVar("CYDO_INCLUDE_TOOLS",
				config.includeTools is null ? "" : config.includeTools.join(",")),
			AcpMcpEnvVar("CYDO_MCP_ALLOW_EMPTY_CALL_ID", "1"),
		],
	)];
}

package AcpPermissionResult selectAgyPermissionOption(
	const(AcpPermissionRequest.Option)[] options, bool allow)
{
	auto once = allow ? "allow_once" : "reject_once";
	auto always = allow ? "allow_always" : "reject_always";
	foreach (opt; options)
		if (opt.optionId.length > 0 && (opt.kind == once || opt.kind == always))
			return AcpPermissionResult(AcpPermissionOutcome("selected", opt.optionId));
	throw new Exception("Antigravity ACP permission request offers no usable " ~ once ~ " or " ~ always ~ " option");
}

package struct AgyPermissionTool
{
	PermissionPrompt prompt;
	string policyName;
}

package AgyPermissionTool agyPermissionPrompt(string toolUseId, AcpPermissionRequest params)
{
	auto rawToolName = params.toolCall.name.length > 0
		? params.toolCall.name : params.toolName;
	enforce(rawToolName.length > 0, "Antigravity ACP permission request omitted the tool name");
	auto input = params.toolCall.rawInput.json.length > 0
		? params.toolCall.rawInput
		: (params.input.json.length > 0 ? params.input : OwnedJSONFragment(`{}`));
	string toolName, toolServer, toolSource;
	if (rawToolName == "call_mcp_tool")
	{
		OwnedJSONFragment arguments;
		if (tryUnwrapAgyMcpToolCall(input, toolName, toolServer, toolSource, arguments))
			input = arguments;
		else
			toolName = rawToolName;
	}
	else
		decomposeToolName(rawToolName, toolName, toolServer, toolSource, "_");
	auto policyName = toolSource == "mcp" ? "mcp__" ~ toolServer ~ "__" ~ toolName : rawToolName;
	return AgyPermissionTool(PermissionPrompt(toolUseId, toolName, input,
		params.toolCall.title, toolServer, toolSource, allowForSession: false, denyReason: false), policyName);
}

@("Agy MCP permissions share argument bytes with the ACP input")
unittest
{
	import core.memory : GC;

	alias SO = SerializedObject!();
	auto params = jsonParse!SO(`{"toolCall":{"name":"call_mcp_tool","rawInput":
		{"ServerName":"cydo","ToolName":"Task","Arguments":{"prompt":"hello"}}}}`)
		.deserializeTo!AcpPermissionRequest();
	auto permission = agyPermissionPrompt("call", params);
	assert(permission.prompt.input.json == `{"prompt":"hello"}`);
	auto block = GC.addrOf(params.toolCall.rawInput.json.ptr);
	assert(block !is null && GC.addrOf(permission.prompt.input.json.ptr) is block);
	assert(GC.addrOf(permission.prompt.toolName.ptr) !is block);
	assert(GC.addrOf(permission.prompt.toolServer.ptr) !is block);
}

package bool agyPermissionAllowed(string decision)
{
	@JSONPartial static struct DecisionEnvelope { string behavior; }
	return jsonParse!DecisionEnvelope(decision).behavior == "allow";
}

private Exception agyStartupError(Exception error)
{
	if (auto authError = cast(AcpAuthenticateFailed) error)
		return new Exception("Sign in to Antigravity with a Google account by running `agy acp --login` in a terminal, then retry. " ~ authError.msg,
			authError);
	return error;
}

private string[] buildAgyAcpCmd(string exe, string geminiDir, string appDataName, bool bypassPermissions)
{
	string[] cmd = [
		exe, "acp", "--stdio", "--disable-telemetry",
		"--gemini-dir", geminiDir, "--app-data-dir", appDataName,
	];
	if (bypassPermissions)
		cmd ~= "--dangerously-skip-permissions";
	return cmd;
}

private SpawnInvocation agyInvocation(ProcessLaunch launch, string[] argv,
	string memoryScopeSlice = null, bool requireNonInitParent = false,
	EnvironmentEntry[] driverEnv = null)
{
	EnvironmentEntry[] defaults;
	if (!launch.setsEnvironment("BROWSER"))
		defaults = [EnvironmentEntry("BROWSER", "false")];
	return SpawnInvocation.forTask(launch, argv, TaskSpawnOptions(memoryScopeSlice: memoryScopeSlice,
		requireNonInitParent: requireNonInitParent, driverEnv: driverEnv,
		useChildCwdForLauncher: true, driverEnvDefaults: defaults));
}

private AcpProcess spawnAgyAcp(ProcessLaunch launch, AcpWorkerHandler handler,
	string processLabel, string serverLabel,
	string clientCapabilities = `{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}`,
	bool bypassPermissions = true, string disposableProfile = null, void delegate() release = null,
	string memoryScopeSlice = null)
{
	auto profileDir = disposableProfile is null ? launch.nativeHistoryProfile.root : disposableProfile;
	EnvironmentEntry[] driverEnv;
	if (disposableProfile !is null)
		driverEnv ~= EnvironmentEntry("ANTIGRAVITY_APP_DATA_DIR", disposableProfile);

	auto exe = launch.executablePath.length > 0 ? launch.executablePath : launch.requestedExecutable;
	auto cmd = buildAgyAcpCmd(exe, dirName(profileDir), baseName(profileDir), bypassPermissions);

	AcpStartOptions opts;
	opts.serverLabel = serverLabel;
	opts.authMethodId = "oauth-personal";
	opts.initializeParams.protocolVersion = 1;
	opts.initializeParams.clientCapabilities = OwnedJSONFragment(clientCapabilities);
	opts.initializeParams.clientInfo = AcpClientInfo("cydo", "0.1.0");

	// Keep the memory-limit wrapper in the launch prefix so the ACP worker
	// can attribute memory kills for session recovery.
	return new AcpProcess(
		agyInvocation(launch, cmd, memoryScopeSlice, requireNonInitParent: true, driverEnv: driverEnv),
		processLabel, handler, opts, release);
}

version (linux)
private AcpProcess spawnAgyOneShot(ProcessLaunch launch, AcpWorkerHandler handler)
{
	import core.sys.posix.sys.stat : mkdir;
	import std.conv : octal;
	import std.exception : errnoEnforce;
	import std.file : symlink;
	import std.string : toStringz;
	import std.uuid : randomUUID;

	auto root = launch.nativeHistoryProfile.root;
	auto directory = buildPath(dirName(root), "cydo-disposable-" ~ randomUUID().toString());
	errnoEnforce(mkdir(directory.toStringz, octal!700) == 0, "Cannot create " ~ directory);
	LaunchLease workerLease;
	void release()
	{
		if (workerLease !is null)
			workerLease.release();
		rmdirRecurse(directory);
	}
	scope (failure) release();

	enum tokenName = "antigravity-oauth-token";
	auto token = buildPath(root, tokenName);
	if (attrIsFile(existingPathAttributes(token, false)))
		symlink(token, buildPath(directory, tokenName));
	auto sandbox = launch.copyPreProfileSandbox();
	sandbox.paths.require(directory, PathAccess.rw,
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
			"agy", "Antigravity one-shot app-data directory"));
	auto rule = launch.nativeHistoryRule;
	workerLease = prepareProcessLaunch(sandbox, rule, launch.nativeHistoryProfile,
		launch.workDir, launch.requestedExecutable, launch.prefixTempDir);
	return spawnAgyAcp(workerLease.launch, handler, "agy-oneshot", "Antigravity ACP (one-shot)",
		bypassPermissions: false, disposableProfile: directory, release: &release);
}
else version (Windows)
private AcpProcess spawnAgyOneShot(ProcessLaunch launch, AcpWorkerHandler handler)
{
	throw new Exception("Antigravity agent driver is unsupported on Windows");
}

// ---------------------------------------------------------------------------
// AgySession — AgentSession backed by `agy acp`.
// ---------------------------------------------------------------------------

version (linux)
private string ensureAgyLockDirectory(string profileRoot)
{
	import core.stdc.errno : EEXIST, errno;
	import core.sys.posix.sys.stat : mkdir;
	import std.conv : octal;
	import std.exception : errnoEnforce;
	import std.string : toStringz;

	auto path = buildPath(profileRoot, "cydo-locks");
	if (mkdir(path.toStringz, octal!700) != 0)
	{
		errnoEnforce(errno == EEXIST, "Cannot create " ~ path);
		enforce(attrIsDir(existingPathAttributes(path, false)),
			"Antigravity lock path is not a directory: " ~ path);
	}
	return path;
}

private struct AgyLease { void delegate() release; }

version (linux)
private AgyLease acquireAgyWorkerLock(string profileRoot, int tid,
	DriverHistoryLockPolicy policy, bool delegate() abandon = null) @async
{
	import core.stdc.errno : EINTR, EWOULDBLOCK, errno;
	import core.sys.linux.sys.file : flock, LOCK_EX, LOCK_NB;
	import core.sys.posix.fcntl : open, O_CLOEXEC, O_CREAT, O_NOFOLLOW, O_RDWR;
	import core.sys.posix.unistd : close;
	import std.conv : octal;
	import std.exception : errnoEnforce;
	import std.string : toStringz;

	if (abandon !is null && abandon())
		return AgyLease.init;
	auto directory = ensureAgyLockDirectory(profileRoot);
	auto path = buildPath(directory, format("task-%d.lock", tid));
	// The host holds the lock through worker reap. A hard backend SIGKILL
	// can release it just before bwrap's parent-death signal kills the worker.
	auto fd = open(path.toStringz, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, octal!600);
	errnoEnforce(fd >= 0, "Cannot open Antigravity worker lock " ~ path);
	bool acquired;
	scope (exit) if (!acquired) close(fd);
	while (flock(fd, LOCK_EX | LOCK_NB) != 0)
	{
		if (errno == EINTR)
			continue;
		errnoEnforce(errno == EWOULDBLOCK, "Cannot acquire Antigravity worker lock " ~ path);
		enforce(policy == DriverHistoryLockPolicy.wait,
			format("Antigravity task %d has a live or loading worker. Export its history after the worker exits.", tid));
		if (abandon !is null && abandon())
			return AgyLease.init;
		auto delay = new Promise!void;
		setTimeout(() => delay.fulfill(), 50.msecs);
		delay.await;
	}
	acquired = true;
	return AgyLease(() { close(fd); });
}
else version (Windows)
private AgyLease acquireAgyWorkerLock(string profileRoot, int tid,
	DriverHistoryLockPolicy policy, bool delegate() abandon = null) @async
{
	throw new Exception("Antigravity agent driver is unsupported on Windows");
}

@("Antigravity worker locks block replacement readers and reject busy exports")
unittest
{
	import cydo.foundation.testing : TestDir;

	auto dir = TestDir("agy-worker-lock");
	auto profile = buildPath(dir.path, "profile");
	mkdirRecurse(profile);
	bool completed;
	async({
		auto owner = acquireAgyWorkerLock(profile, 1, DriverHistoryLockPolicy.wait).release;
		scope (exit) if (owner !is null) owner();
		auto original = new AgyAgent;
		auto replacement = new AgyAgent;
		auto launch = new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy,
			testLaunch(profile: NativeHistoryProfile(root: profile)).launch, SessionConfig.init);
		const(bool[string]) turnIds() { return null; }
		foreach (agent; [original, replacement])
		{
			Exception failure;
			try
				agent.loadHistory("native", launch.processLaunch.nativeHistoryProfile, () => null,
					&turnIds, () => resolve(launch)).await;
			catch (Exception e)
				failure = e;
			assert(failure !is null && failure.msg.startsWith("Antigravity task 1 has a live or loading worker"));
		}
		// The replacement must wait for the cold reader before spawning.
		replacement.spawnWorkerForTest_ = (AcpWorkerHandler) {
			throw new Exception("Worker launch refused");
		};
		auto session = replacement.createSession(1, "native", launch.processLaunch);
		auto exited = new Promise!void;
		session.onExit = (int status) {
			assert(status == 1);
			exited.fulfill();
		};
		assert(session.startupFailure.length == 0);
		assert(!session.canKill);
		owner();
		owner = null;
		exited.await;
		assert(session.startupFailure == "Worker launch refused");
		completed = true;
	}).then(() {}, (Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(completed);
}

final class AgySession : AgentSession, DeferredProcessSession, DeferredToolCallsSession, AcpWorkerHandler, PlanUsageSource, PermissionPromptSession, NativeTitleSource, LiveSwitchSession, NativeHistoryMutationSession
{
	mixin OpenedModelReport;

	private TokenUsageSink tokenUsageSink_;
	mixin ResourceSessionCallbacks;
	private struct QueuedPrompt
	{
		OwnedJSONFragment content;
		string correlationId;
		Promise!AgentSubmissionReceipt receipt;
	}

	static foreach (field; FieldNameTuple!QueuedPrompt)
		static if (field != "receipt")
			static assert(isOwnedJson!(typeof(__traits(getMember, QueuedPrompt.init, field))));

	private final class PromptRequest
	{
		QueuedPrompt prompt;
		AcpSentRequest sent;
		bool steered;
		/// Prompt texts that agy has not echoed back yet, in send order.
		string[] unechoed;

		bool takeEcho(string text)
		{
			if (!unechoed.length || unechoed[0] != text)
				return false;
			unechoed = unechoed[1 .. $];
			return true;
		}
	}

	static foreach (field; FieldNameTuple!PromptRequest)
		static if (field == "prompt")
			static assert(is(typeof(PromptRequest.prompt) == QueuedPrompt));
		else
			static assert(isOwnedJson!(typeof(__traits(getMember, PromptRequest, field))));

	private PromptRequest owner_, steer_;
	private Exception turnFailure_;
	private AcpProcess server_;
	private AgySubagentHub subagents_;
	private AgySubagentRuns subagentRuns_;
	private ReadinessQueue subagentsReady_;
	private void delegate() releaseWorker_;
	private int tid_;
	private string resumeSessionId_;
	private ProcessLaunch launch_;
	private string workDir_;
	private SessionConfig config_;
	private AgyCutTracker cuts_;
	private AgyUpdateTranslator translator_;
	private ModelSpec freshDefault_;
	private AgyUpdateTranslator replayTranslator_;
	private SessionOutput output_;
	private SessionOutput.Barrier pauseOutput_;
	private SessionEnding ending_;

	private AgyWorkerLifecycle lifecycle_;
	private LiveSwitchStateObserver inputStateObserver_;
	private bool publishedInputClosed_;
	private Vec!(void delegate()) opening_;
	private OwnedJSONFragment[] openingSource_;
	static assert(isOwnedJson!(typeof(openingSource_[0])));
	private TranslatedEvent[] resumedHistoryEvents_;
	private ReadinessQueue historyReady_;
	private string startupFailure_;
	private Nullable!ExecFailure execFailure_;
	private Nullable!MemoryKill memoryKill_;
	private Vec!QueuedPrompt pendingPrompts_;
	/// Matched live echoes that the next prompt row or turn result takes as source.
	private string[] unplacedEchoes_;

	private void delegate() onWorkerSpawned_;
	private void delegate(string) onNativeSessionStarted_;
	private void delegate(string) onNativeSessionPersisted_;
	private void delegate(string) onNativeTitle_;
	private string persistedSessionId_;
	private void delegate(string) onStderr_;
	private void delegate(int) onExit_;
	private void delegate() onReaped_;
	private void delegate() onHeldReaped_;
	private void delegate() onPublishedStateChanged_;
	private void delegate() nativeIdleChanged_, nativeScopeChanged_;
	private bool publishedNativeIdle_, publishedNativeTreeIdle_;
	private bool publishedNativeScopeBound_ = true;
	private bool scopeContentChanged_;
	private void delegate() onToolCallsAbandoned_;
	private void delegate() onToolCallsClosed_;
	private Promise!string delegate(PermissionPrompt, PermissionEscalation) permissionRequestHandler_;
	private void delegate(string toolUseId) permissionRequestWithdrawnHandler_;
	private ToolCallRuling delegate(ToolPermissionRequest) preToolUseHandler_;
	private void delegate()[string] pendingPermissions_;

	private this(int tid, string resumeSessionId, ProcessLaunch launch, SessionConfig config, string systemKeyword,
		AcpProcess delegate(AcpWorkerHandler) spawnWorker, TokenUsageSink tokenUsageSink = null)
	{
		tokenUsageSink_ = tokenUsageSink;
		tid_ = tid;
		resumeSessionId_ = resumeSessionId;
		launch_ = launch;
		workDir_ = launch.workDir;
		config_ = config;
		cuts_ = new AgyCutTracker(systemKeyword);
		translator_ = new AgyUpdateTranslator(false, config.model, config.effort, cuts_);
		output_ = new SessionOutput;
		output_.onQueueSettled = &notifyInputState;
		// agy 1.5.31 native replay emits a single failed tool_call with full output, so no cancel-pair tracking is needed.
		replayTranslator_ = new AgyUpdateTranslator(replayMode: true, cuts: cuts_);
		onNextTick(socketManager, { async({ startSession(spawnWorker); }).ignoreResult(); });
	}

	// ---- Lifecycle setup after ACP initialize + authenticate ----

	private void startSession(AcpProcess delegate(AcpWorkerHandler) spawnWorker) @async
	{
		try
		{
			releaseWorker_ = acquireAgyWorkerLock(launch_.nativeHistoryProfile.root, tid_,
				DriverHistoryLockPolicy.wait, () => lifecycle_.endRequested).release;
			if (lifecycle_.endRequested)
			{
				advance();
				return;
			}
			lifecycle_.leaseGranted();
			server_ = spawnWorker(this);
			server_.onHeldReaped = {
				notifyPublishedStateChanged();
				if (onHeldReaped_)
					onHeldReaped_();
			};
			server_.onReaped = {
				notifyPublishedStateChanged();
				if (onReaped_)
					onReaped_();
			};
			notifyPublishedStateChanged();
			if (onWorkerSpawned_)
				onWorkerSpawned_();
			server_.ready().await;
			if (lifecycle_.phase != AgyPhase.handshake)
				return;
			lifecycle_.handshakeDone();

			queueOpening();
			advance();
		}
		catch (Exception e)
		{
			if (lifecycle_.phase >= AgyPhase.draining)
				return; // ACP owns terminal fanout after transport retirement.
			if (server_ is null)
			{
				beginEnding(EndingCause.startupFailed, e.msg);
				handleServerExit(1, e);
				notifyReaped();
			}
			else
				openingFailed(e);
		}
	}

	private void queueOpening()
	{
		auto mcpServers = buildAgyMcpServers(tid_, config_);
		auto meta = buildAgySystemPromptMeta(config_.appendSystemPrompt);
		openingSource_ = [server_.initializeSource];
		if (resumeSessionId_.length > 0)
			opening_ ~= () => openSession(AgyOp.resumeLoad, "session/load",
				toJson(AcpSessionLoadParams(resumeSessionId_, workDir_, mcpServers, meta)));
		else
		{
			opening_ ~= () => openSession(AgyOp.create, "session/new",
				toJson(AcpSessionNewParams(workDir_, mcpServers)));
			// The system prompt append is a transient overlay on the base session.
			if (meta.json.length > 0)
				opening_ ~= () => openSession(AgyOp.overlayLoad, "session/load",
					toJson(AcpSessionLoadParams(server_.boundSessionId, workDir_, mcpServers, meta)));
		}
		if (config_.model.length > 0)
			opening_ ~= () => configureOpening("model", config_.model);
		if (config_.effort.length > 0)
			opening_ ~= () => configureOpening("thought_level", config_.effort);
	}

	private void openSession(AgyOp op, string method, string params)
	{
		lifecycle_.begin(op);
		server_.request(method, params, (AcpReply reply) {
			lifecycle_.settle(op);
			if (lifecycle_.failed)
			{
				advance();
				return;
			}
			if (auto error = reply.failure())
			{
				openingFailed(error);
				return;
			}
			auto result = reply.decodeResult!AcpSessionResult();
			openingSource_ ~= OwnedJSONFragment(reply.raw);
			if (op == AgyOp.resumeLoad)
				resumedHistoryEvents_ ~= replayTranslator_.flushOpenItems();
			if (op != AgyOp.overlayLoad)
				historyReady_.open();
			auto reported = applyConfigOptions(result.configOptions);
			if (!resumeSessionId_.length && reported.model.length)
				freshDefault_ = reported;
			advance();
		});
	}

	private void openingFailed(Exception error)
	{
		if (lifecycle_.failed)
		{
			advance();
			return;
		}
		startupFailure_ = error.msg;
		if (!historyReady_.isOpen)
			historyReady_.close(error);
		if (lifecycle_.phase < AgyPhase.draining)
		{
			requestEnd(EndMode.terminate);
			rejectPendingPrompts(error);
			advance();
		}
	}

	private void configureOpening(string option, string value)
	{
		lifecycle_.begin(AgyOp.startupConfig);
		server_.request("session/set_config_option",
			toJson(AcpSetConfigOptionParams(server_.boundSessionId, option, value)), (AcpReply reply) {
				lifecycle_.settle(AgyOp.startupConfig);
				if (lifecycle_.failed)
				{
					advance();
					return;
				}
				if (auto error = reply.failure())
				{
					openingFailed(error);
					return;
				}
				applyConfigOptions(reply.decodeResult!AcpSetConfigOptionResult().configOptions);
				openingSource_ ~= OwnedJSONFragment(reply.raw);
				advance();
			});
	}

	private ModelSpec applyConfigOptions(AcpConfigOption[] options)
	{
		ModelSpec reported;
		foreach (ref option; options)
		{
			if (option.id == "model")
				translator_.model = reported.model = option.currentValue;
			else if (option.id == "thought_level")
				translator_.effort = reported.effort = option.currentValue;
		}
		return reported;
	}

	private void finishSessionStart(string rawSource)
	{
		SessionInitEvent initEv;
		initEv.session_id = server_.boundSessionId;
		initEv.model = translator_.model;
		initEv.cwd = workDir_;
		initEv.agent = "agy";
		initEv.agent_name = config_.agentName;
		initEv.agent_version = server_.initializeResult.agentInfo.version_;
		initEv.permission_mode = config_.permissions.policy == "allow"
			? "bypassPermissions" : "default";
		output_.publish(TranslatedEvent(toJson(initEv), rawSource, AbsTime.init, 0));

		if (onNativeSessionStarted_)
			onNativeSessionStarted_(server_.boundSessionId);

		// session/new commits the native database before it returns.
		// In agy 1.5.31 session/load opens at the profile defaults,
		// including when the preceding session ran an explicit selection.
		reportOpenedModel(config_.model.length ? translator_.model : null,
			config_.effort.length ? translator_.effort : null);
		persistedSessionId_ = server_.boundSessionId;
		if (onNativeSessionPersisted_)
			onNativeSessionPersisted_(persistedSessionId_);
	}

	// ---- AgentSession implementation ----

	ModelSpec canonicalDesired(ModelSpec desired)
	{
		if (!desired.model.length)
			desired.model = freshDefault_.model;
		if (!desired.effort.length && desired.model == freshDefault_.model)
			desired.effort = freshDefault_.effort;
		return desired;
	}

	Promise!ModelSpec setModel(ModelChange change)
	{
		assert(modelChangeReady, "Antigravity model changes require an open, idle session");
		if (!change.model.isNull && change.model.get.length == 0)
			return reject!ModelSpec(new Exception("Model can't be cleared on a running task. End the task to clear it."));
		if (!change.effort.isNull && change.effort.get.length == 0)
			return reject!ModelSpec(new Exception("Effort can't be cleared on a running task. End the task to clear it."));

		assert(!change.model.isNull || !change.effort.isNull);

		auto result = new Promise!ModelSpec;
		const previousModel = translator_.model;
		const previousEffort = translator_.effort;
		Exception switchFailure;
		OwnedJSONFragment[] source;
		static assert(isOwnedJson!(typeof(source)));
		AcpSetConfigOptionParams[] changes;
		if (!change.model.isNull)
			changes ~= AcpSetConfigOptionParams(server_.boundSessionId, "model", change.model.get);
		if (!change.effort.isNull)
			changes ~= AcpSetConfigOptionParams(server_.boundSessionId, "thought_level", change.effort.get);

		void applyNext()
		{
			if (lifecycle_.endRequested)
				result.reject(new Exception("Antigravity session ending"));
			else if (inputClosed)
				result.reject(new Exception("Antigravity session input is closed"));
			else if (changes.length == 0)
			{
				SessionMetadataEvent meta;
				meta.model = translator_.model;
				output_.publish(TranslatedEvent(toJson(meta), toJson(source), AbsTime.init, 0));
				if (switchFailure is null)
				{
					if (!change.model.isNull)
						change.model = translator_.model;
					if (!change.effort.isNull)
						change.effort = translator_.effort;
					result.fulfill(modelApplied(change));
				}
				else
					result.reject(new UnsupportedModelEffort(switchFailure.msg));
			}
			else
			{
				auto config = changes[0];
				changes = changes[1 .. $];
				lifecycle_.begin(AgyOp.liveConfig);
				notifyInputState();
				server_.request("session/set_config_option", toJson(config), (AcpReply reply) {
					lifecycle_.settle(AgyOp.liveConfig);
					if (auto error = reply.failure())
					{
						if (reply.kind == AcpReply.Kind.error && !lifecycle_.endRequested)
						{
							if (switchFailure !is null ||
								(source.length > 0 && (previousModel.length == 0 || previousEffort.length == 0)))
							{
								result.reject(switchFailure is null ? error : switchFailure);
								protocolFailure("Antigravity could not restore its previous model and effort: " ~ error.msg,
									reply.raw);
								return;
							}
							if (source.length > 0)
							{
								switchFailure = error;
								// Undo the successful model change first. The old effort may
								// only be available after the previous model is reselected.
								changes = [
									AcpSetConfigOptionParams(server_.boundSessionId, "model", previousModel),
									AcpSetConfigOptionParams(server_.boundSessionId, "thought_level", previousEffort),
								];
								source ~= OwnedJSONFragment(reply.raw);
								applyNext();
								return;
							}
						}
						result.reject(switchFailure is null ? error : switchFailure);
						advance();
						return;
					}
					try
						applyConfigOptions(reply.decodeResult!AcpSetConfigOptionResult().configOptions);
					catch (Exception error)
					{
						result.reject(switchFailure is null ? error : switchFailure);
						throw error;
					}
					source ~= OwnedJSONFragment(reply.raw);
					applyNext();
				});
				return;
			}
			advance();
		}
		applyNext();
		return result;
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null, MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("Antigravity session input is closed"));

		auto receipt = new Promise!AgentSubmissionReceipt;
		auto prompt = QueuedPrompt(OwnedJSONFragment(toJson(content)), correlationId, receipt);
		if (inputState == InputState.ready)
		{
			if (lifecycle_.next(true, true, true) == AgyStep.dispatchPrompt)
				dispatchPrompt(prompt);
			else
				steer(prompt);
			notifyInputState();
		}
		else
		{
			pendingPrompts_ ~= prompt;
			notifyInputState();
			onNextTick(socketManager, { advance(); });
		}
		return receipt;
	}

	/// A queued prompt waits for every unanswered root permission.
	private @property bool promptWritable() const
	{
		return pendingPrompts_.length > 0 && !pendingPermissions_.length;
	}

	private AgyStep advance()
	{
		scope (exit) notifyInputState();
		auto step = lifecycle_.next(server_ !is null && server_.boundSessionId.length > 0,
			server_ !is null && !server_.inputClosed, promptWritable);
		final switch (step)
		{
		case AgyStep.wait:
			break;
		case AgyStep.continueOpening:
			if (opening_.length > 0)
			{
				auto op = opening_.front;
				opening_.popFront();
				op();
			}
			else
			{
				lifecycle_.opened();
				notifyPublishedStateChanged(); // Pause is no longer refused as starting.
				finishSessionStart(toJson(openingSource_));
				openingSource_ = null;
				if (resumeSessionId_.length)
					discoverSubagentTree();
				subagentsReady_.open();
				if (subagents_ !is null)
					subagents_.dispatch();
				if (onPublishedStateChanged_)
					server_.whenLaunchSettled(&notifyPublishedStateChanged);
				advance();
			}
			break;
		case AgyStep.dispatchPrompt:
			// A line-buffered read dispatches all of its frames before the next
			// tick. An update from that read cannot enter a newly queued turn.
			onNextTick(socketManager, {
				if (lifecycle_.next(server_.boundSessionId.length > 0,
					!server_.inputClosed, promptWritable) != AgyStep.dispatchPrompt)
					return;
				auto next = pendingPrompts_.front;
				pendingPrompts_.popFront();
				dispatchPrompt(next);
			});
			break;
		case AgyStep.steerPrompt:
			auto next = pendingPrompts_.front;
			pendingPrompts_.popFront();
			steer(next);
			advance();
			break;
		case AgyStep.sendInterrupt:
			withdrawPendingPermissions();
			if (onToolCallsAbandoned_)
				onToolCallsAbandoned_();
			server_.sendNotification("session/cancel", toJson(AcpSessionCancelParams(server_.boundSessionId)));
			lifecycle_.interruptSent();
			break;
		case AgyStep.abandonLease:
			handleServerExit(0, null);
			notifyReaped();
			break;
		case AgyStep.sendCancel:
			lifecycle_.startShutdown();
			closeTurnTools();
			server_.cancelForShutdown();
			advance();
			break;
		case AgyStep.sendClose:
			closeSession();
			break;
		case AgyStep.closeInput:
			lifecycle_.processRetiring();
			notifyPublishedStateChanged();
			closeTurnTools();
			server_.shutdown();
			break;
		}
		return step;
	}

	private void closeSession()
	{
		lifecycle_.begin(AgyOp.close);
		server_.request("session/close", toJson(AcpSessionCloseParams(server_.boundSessionId)), (AcpReply reply) {
			lifecycle_.settle(AgyOp.close);
			if (auto error = reply.failure())
				warningf("Antigravity session/close failed: %s", error.msg);
			else
				reply.decodeResult!AcpEmptyResult();
			advance();
		});
	}

	private AcpPromptContentBlock[] promptBlocks(const(ContentBlock)[] content)
	{
		AcpPromptContentBlock[] blocks;
		foreach (ref block; content)
		{
			if (block.type == "text")
				blocks ~= AcpPromptContentBlock("text", block.text);
			else if (block.type == "image" && block.data.length > 0)
				blocks ~= AcpPromptContentBlock("image", null, block.data, block.media_type);
		}
		if (blocks.length == 0)
			blocks ~= AcpPromptContentBlock("text", "");

		return blocks;
	}

	private PromptRequest writePrompt(QueuedPrompt prompt)
	{
		auto request = new PromptRequest;
		request.prompt = prompt;
		auto blocks = promptBlocks(jsonParse!(ContentBlock[])(prompt.content.json));
		foreach (ref block; blocks)
			if (block.type == "text" && block.text.length > 0)
				request.unechoed ~= block.text;
		request.sent = server_.request("session/prompt",
			toJson(AcpSessionPromptParams(server_.boundSessionId, blocks)),
			(reply) { onPromptReply(request, reply); });
		return request;
	}

	private void dispatchPrompt(QueuedPrompt prompt)
	{
		// A turn that agy started by itself has no end marker and can leave its
		// row open.
		foreach (ev; translator_.flushOpenItems())
		{
			ev.turnActivity = TranslatedEvent.TurnActivity.notification;
			output_.publish(ev);
		}
		if (resumeSessionId_.length == 0)
			appendReplayAfterHeld(replayTranslator_.flushOpenItems());
		translator_.beginTurn();
		owner_ = writePrompt(prompt);
		lifecycle_.beginPrompt(owner_.sent.id);
		publishPromptEcho(owner_);
	}

	private void steer(QueuedPrompt prompt)
	{
		steer_ = writePrompt(prompt);
		lifecycle_.beginSteer(steer_.sent.id);
	}

	private void settleSubmission(SessionOutput.Barrier barrier,
		Promise!AgentSubmissionReceipt receipt, Exception rejection = null)
	{
		// Queue the App's receipt continuation before releasing the echo
		// and any turn result that arrived in the same transport read.
		output_.afterHeld({
			onNextTick(socketManager, {
				if (rejection is null)
					receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
				else
					receipt.reject(rejection);
				output_.commit(barrier);
			});
		});
		output_.hold(barrier);
	}

	private void publishPromptEcho(PromptRequest request, string handoff = null)
	{
		const steering = handoff.length > 0;
		auto raw = request.sent.raw;
		if (steering)
		{
			raw = toJson([JSONFragment(raw)] ~ unplacedEchoes_.map!(echo => JSONFragment(echo)).array
				~ JSONFragment(handoff));
			unplacedEchoes_ = null;
			foreach (ev; translator_.closeOpenRow())
				output_.publish(ev);
			if (resumeSessionId_.length == 0)
				appendReplayAfterHeld(replayTranslator_.closeOpenRow());
		}

		auto prompt = request.prompt;
		auto barrier = new SessionOutput.Barrier;
		settleSubmission(barrier, prompt.receipt);
		ItemStartedEvent userEv;
		userEv.item_id = format("user-%s", prompt.correlationId.length ? prompt.correlationId : "msg");
		userEv.item_type = "user_message";
		userEv.content = jsonParse!(ContentBlock[])(prompt.content.json);
		userEv.text = extractContentText(userEv.content);
		userEv.correlation_id = prompt.correlationId;
		userEv.is_steering = steering;
		userEv.history_boundary = cuts_.takeUserBoundary(userEv.text, steering);
		userEv.uuid = userEv.history_boundary.anchor;
		auto echo = TranslatedEvent(toJson(userEv), raw, AbsTime.init, 0);
		if (resumeSessionId_.length == 0)
		{
			userEv.is_replay = true;
			appendReplayAfterHeld([TranslatedEvent(toJson(userEv), raw, AbsTime.init, 0)]);
		}
		scopeContentChanged_ = true;
		output_.publish(echo);
		if (!steering)
			output_.publish(TranslatedEvent(toJson(TurnWorkingEvent()), null, AbsTime.init, 0));
	}

	/// Publish a live user message that no CyDo submission accounts for.
	private void publishUnmatchedUserMessage(const ref AcpSessionUpdate upd, string raw,
		TranslatedEvent.TurnActivity activity = TranslatedEvent.TurnActivity.inferred)
	{
		if (resumeSessionId_.length == 0)
			appendReplayAfterHeld(replayTranslator_.closeOpenRow()
				~ replayTranslator_.userMessage(upd, raw, true));
		foreach (ev; translator_.closeOpenRow() ~ translator_.userMessage(upd, raw, true))
		{
			ev.turnActivity = activity;
			output_.publish(ev);
		}
		scopeContentChanged_ = true;
		notifyInputState();
	}

	private void onPromptReply(PromptRequest request, AcpReply reply)
	{
		// Broken frames are retained verbatim on the diagnostic.
		auto rawResponse = reply.kind == AcpReply.Kind.protocolError ? null : reply.raw;
		auto failure = reply.failure();
		Nullable!AcpPromptResult decoded;
		Exception invalid;
		auto kind = AgyPromptReply.failed;
		final switch (reply.kind)
		{
		case AcpReply.Kind.result:
			try
			{
				decoded = reply.decodeResult!AcpPromptResult();
				kind = AgyPromptReply.result;
			}
			catch (Exception error)
			{
				invalid = failure = error;
				rawResponse = null;
			}
			break;
		case AcpReply.Kind.error:
			kind = AgyPromptReply.error;
			break;
		case AcpReply.Kind.lost, AcpReply.Kind.protocolError:
			break;
		}

		if (tokenUsageSink_ !is null && !decoded.isNull && !decoded.get.usage.isNull)
		{
			const usage = decoded.get.usage.get;
			tokenUsageSink_(TokenUsageObservation.delta(translator_.model, TokenCounts(usage.inputTokens,
				usage.cachedReadTokens, usage.cachedWriteTokens, usage.outputTokens, usage.thoughtTokens)));
		}

		auto outcome = lifecycle_.promptReplied(request.sent.id, kind);
		if (outcome.verdict == AgyPromptVerdict.outOfOrder)
			failure = new Exception(format("Antigravity completed session/prompt %s before %s",
				request.sent.id, owner_.sent.id));
		if (outcome.steerSettled)
		{
			settleSubmission(new SessionOutput.Barrier, steer_.prompt.receipt, failure);
			steer_ = null;
		}

		final switch (outcome.verdict)
		{
		case AgyPromptVerdict.handoff:
			owner_ = steer_;
			owner_.steered = true;
			steer_ = null;
			publishPromptEcho(owner_, reply.raw);
			// The predecessor may have ended by itself, leaving this prompt to
			// compete for the next turn. A tool holding the turn shows that it
			// is still running.
			if (!translator_.hasRunningToolInTurn)
				lifecycle_.awaitTurnConfirmation();
			break;
		case AgyPromptVerdict.outOfOrder:
			protocolFailure(failure.msg, reply.raw);
			break;
		case AgyPromptVerdict.failed:
			if (turnFailure_ is null)
				turnFailure_ = failure;
			failure = turnFailure_;
			break;
		case AgyPromptVerdict.completed, AgyPromptVerdict.rejected:
			break;
		}
		if (outcome.settled)
		{
			if (owner_.steered && (failure !is null || decoded.get.stopReason == "cancelled"))
				cuts_.clear();
			owner_ = null;
			turnFailure_ = null;
			completePrompt(failure, decoded, rawResponse, reply.kind == AcpReply.Kind.lost);
		}
		if (invalid !is null)
			throw invalid;
		advance();
	}

	private void completePrompt(Exception failure, Nullable!AcpPromptResult decoded, string rawResponse, bool lost)
	{
		withdrawPendingPermissions();
		if (subagents_ !is null)
			subagents_.clearPermissionDecisions();
		TurnResultEvent result;
		auto stopUsage = failure is null && !decoded.get.usage.isNull
			? UsageInfo(tokenCountForDisplay(decoded.get.usage.get.inputTokens),
				tokenCountForDisplay(decoded.get.usage.get.outputTokens))
			: UsageInfo.init;
		foreach (event; translator_.flushOpenItems(stopUsage, rawResponse))
			output_.publish(event);
		if (resumeSessionId_.length == 0)
			appendReplayAfterHeld(replayTranslator_.flushOpenItems());

		if (failure !is null)
		{
			result.subtype = "error";
			result.is_error = true;
			result.errors = [failure.msg];
		}
		else
		{
			auto pr = decoded.get;
			result.subtype = pr.stopReason == "cancelled" ? "interrupted" : "success";
			result.is_error = false;
			result.num_turns = 1;
			result.result = translator_.takeTurnResultText();
			result.usage = stopUsage;
			if (translator_.model.length > 0)
			{
				ModelUsageInfo mu;
				mu.input_tokens = stopUsage.input_tokens;
				mu.output_tokens = stopUsage.output_tokens;
				result.model_usage[translator_.model] = mu;
			}
			result.stop_reason = pr.stopReason;
			result.end_reason = pr.stopReason == "cancelled"
				? TurnEndReason.interrupted : TurnEndReason.completed;
		}
		if (subagents_ !is null && !lost)
			subagents_.settleAll(result);
		if (unplacedEchoes_.length > 0)
		{
			auto sources = unplacedEchoes_.map!(echo => JSONFragment(echo)).array;
			if (rawResponse.length > 0)
				sources ~= JSONFragment(rawResponse);
			rawResponse = toJson(sources);
			unplacedEchoes_ = null;
		}
		scopeContentChanged_ = true;
		output_.publish(TranslatedEvent(toJson(result), rawResponse));
	}

	private void rejectPendingPrompts(Exception e)
	{
		auto queued = move(pendingPrompts_);
		notifyInputState();
		foreach (ref p; queued[])
			p.receipt.reject(e);
	}

	void invalidatePendingSubmittedMessages()
	{
		rejectPendingPrompts(new SubmissionHistoryCancelled("history lineage changed"));
	}

	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.accepts; }

	void interrupt()
	{
		auto deferred = lifecycle_.interruptPrompt();
		scope (exit) advance();
		withdrawPendingPermissions();
		if (onToolCallsAbandoned_)
			onToolCallsAbandoned_();
		if (!deferred && server_ !is null && server_.boundSessionId.length > 0 && !server_.inputClosed)
		{
			server_.sendNotification("session/cancel", toJson(AcpSessionCancelParams(server_.boundSessionId)));
		}
	}

	void signalScopeKill() { server_.signalScopeKill(); }

	bool kill()
	{
		const killable = canKill;
		const held = frozen;
		if (!killable && !held)
			return false;
		server_.signalScopeKill();
		if (killable)
		{
			requestEnd(EndMode.terminate);
			rejectPendingPrompts(new Exception("Antigravity session killed"));
			withdrawPendingPermissions();
		}
		auto effective = server_.kill();
		if (held)
			releasePauseOutput();
		return effective;
	}

	@property bool canKill() const { return server_ !is null && server_.canKill; }
	@property string pauseUnavailable() const
	{
		return lifecycle_.phase == AgyPhase.ready ? server_.pauseUnavailable : "Task is starting";
	}
	@property bool frozen() const { return server_ !is null && server_.frozen; }
	void setFrozen(bool frozen)
	{
		server_.setFrozen(frozen);
		if (frozen)
		{
			// Prompt writes still queue on the transport, but their local events
			// must wait alongside the worker's held output.
			pauseOutput_ = new SessionOutput.Barrier;
			output_.hold(pauseOutput_);
		}
		else
			releasePauseOutput();
	}

	private void releasePauseOutput()
	{
		output_.commit(pauseOutput_);
		pauseOutput_ = null;
	}

	private void notifyPublishedStateChanged()
	{
		if (onPublishedStateChanged_)
			onPublishedStateChanged_();
	}

	@property void onHeldReaped(void delegate() callback) { onHeldReaped_ = callback; }
	@property void onReaped(void delegate() callback) { onReaped_ = callback; }
	@property string killScope() const { return "process"; }

	void end(EndMode mode)
	{
		if (frozen)
			setFrozen(false);
		if (lifecycle_.phase >= AgyPhase.exited || !requestEnd(mode))
			return;
		applyEnd(new Exception(startupFailure_.length > 0
			? startupFailure_ : "Antigravity session ending"));
	}

	private bool requestEnd(EndMode mode)
	{
		if (!lifecycle_.requestEnd(mode))
			return false;
		notifyInputState();
		return true;
	}

	private void applyEnd(Exception reason)
	{
		rejectPendingPrompts(reason);
		if (lifecycle_.phase != AgyPhase.leasing)
			advance(); // The lock waiter performs the abandonLease step.
	}

	@property void onEnding(void delegate(EndingCause cause, string reason) callback) { ending_.handler = callback; }
	@property void onWorkerSpawned(void delegate() callback) { onWorkerSpawned_ = callback; }
	@property void onNativeSessionStarted(void delegate(string sessionId) callback) { onNativeSessionStarted_ = callback; }
	@property void onOutput(void delegate(TranslatedEvent) dg) { output_.sink = dg; }
	@property void onStderr(void delegate(string line) dg) { onStderr_ = dg; }
	@property bool startupSettled() { return persistedSessionId_.length > 0; }
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return execFailure_; }
	@property void onNativeSessionPersisted(void delegate(string) callback)
	{
		onNativeSessionPersisted_ = callback;
		if (persistedSessionId_.length && callback)
			callback(persistedSessionId_);
	}
	@property void onNativeTitle(void delegate(string) callback) { onNativeTitle_ = callback; }
	private void reportNativeTitle(string title)
	{
		output_.afterHeld({
			if (onNativeTitle_)
				onNativeTitle_(title);
		});
	}
	@property Nullable!MemoryKill memoryKill() { return memoryKill_; }
	@property void onExit(void delegate(int status) dg) { onExit_ = dg; }
	@property void onToolCallsClosed(void delegate() callback) { onToolCallsClosed_ = callback; }

	private void closeTurnTools()
	{
		withdrawPendingPermissions();
		auto closed = onToolCallsClosed_;
		onToolCallsClosed_ = null;
		if (closed)
			closed();
	}

	@property void onToolCallsAbandoned(void delegate() dg) { onToolCallsAbandoned_ = dg; }
	private void appendReplayAfterHeld(TranslatedEvent[] events)
	{
		if (events.length > 0)
			output_.afterHeld({ resumedHistoryEvents_ ~= events; });
	}

	private DriverHistory liveHistory() @async
	{
		auto ready = new Promise!void;
		historyReady_.wait(() => ready.fulfill(), (Exception e) => ready.reject(e));
		ready.await;
		// Resumed owners already deliver their new turns into the history
		// store's live buffer. A fresh owner's replay is maintained locally.
		return DriverHistory(resumedHistoryEvents_, 0);
	}

	private AgySubagentHub subagentHub()
	{
		if (subagents_ is null)
			subagents_ = new AgySubagentHub(this, server_, workDir_, subagentRuns());
		return subagents_;
	}

	private AgySubagentRuns subagentRuns()
	{
		if (subagentRuns_ is null)
		{
			subagentRuns_ = new AgySubagentRuns(&interruptSubagent);
			if (lifecycle_.phase >= AgyPhase.exited)
				subagentRuns_.exit();
		}
		return subagentRuns_;
	}

	@property NativeRunHost resourceRunHost() { return subagentRuns(); }

	private Promise!void interruptSubagent(string child)
	{
		auto result = new Promise!void;
		if (inputClosed || lifecycle_.outstanding != AgyOp.prompt || !subagentRuns_.running(child))
			result.reject(new Exception("Antigravity subagent cannot be interrupted"));
		else
		{
			server_.sendNotification("session/cancel", toJson(AcpSessionCancelParams(child)));
			subagents_.interrupt(child);
			result.fulfill();
		}
		return result;
	}

	package @property bool admitsSubagentRoute()
	{
		return lifecycle_.admitsSubagentRoute && server_ !is null && !server_.inputClosed
			&& server_.canChangeAttachedSessions;
	}

	package @property bool canLoadSubagent()
	{
		return admitsSubagentRoute && lifecycle_.phase == AgyPhase.ready && server_.attachLoadIdle;
	}

	package AgyAdmission admitAgyUpdate(const ref AcpSessionUpdate update)
	{
		return lifecycle_.admit(AgyFrame(AgyFrame.Kind.update, update.sessionUpdate));
	}

	AgentSession attachResource(ResourceDiscovery identity)
	{
		if (identity.resource.kind != TaskResourceKind.agy_subagent || !admitsSubagentRoute)
			return null;
		auto parent = identity.parentId.length ? identity.parentId : server_.boundSessionId;
		auto opening = readAgyOpeningPrompt(launch_.nativeHistoryProfile.root, identity.resource.id, parent);
		return subagentHub().attach(identity, opening);
	}


	package void handleSubagentTool(string parent, const ref AcpSessionUpdate update, string name,
		string raw, bool live, bool delegate(ref ResourceDiscovery) discover)
	{
		if (!isAgyToolFrame(update) || update.status != "completed")
			return;
		if (name == "manage_subagents" && live)
		{
			auto killed = readKilledAgySubagents(launch_.nativeHistoryProfile.root, parent);
			if (subagents_ !is null)
				subagents_.settleKilled(killed);
		}
		if (name != "invoke_subagent")
			return;
		foreach (ref edge; readAgySubagentEdges(launch_.nativeHistoryProfile.root, parent))
			if (edge.toolUseId == update.toolCallId)
			{
				subagentHub().discover(edgeDiscovery(edge, server_.boundSessionId), discover, live);
				return;
			}
		TaskDiagnosticEvent diagnostic;
		diagnostic.severity = TaskDiagnosticSeverity.error;
		diagnostic.subject = "Antigravity subagent discovery failed";
		diagnostic.body = "No launch message matched invoke_subagent call " ~ update.toolCallId
			~ " in conversation " ~ parent;
		auto row = TranslatedEvent(toJson(diagnostic), raw);
		row.retainAcrossReload = true;
		output_.publish(row);
	}

	private void discoverSubagentTree()
	{
		auto root = server_.boundSessionId;
		foreach (ref edge; scanAgySubagentTree(launch_.nativeHistoryProfile.root, root))
			subagentHub().discover(edgeDiscovery(edge, root), resourceDiscovered);
	}

	package AgySubagentRoute routeForCompoundSubagent(string child, string raw)
	{
		auto hub = subagentHub();
		if (auto route = hub.route(child))
			return route;
		if (hub.knows(child))
			return hub.publishDiscovery(child, resourceDiscovered);
		discoverSubagentTree();
		if (hub.knows(child))
			return hub.route(child);
		protocolFailure(unknownAgyCompoundTool(child), raw);
		return null;
	}

	private DriverHistory liveSubagentHistory(string root, string child) @async
	{
		auto ready = new Promise!void;
		subagentsReady_.wait(() => ready.fulfill(), (Exception e) => ready.reject(e));
		ready.await;
		if (subagents_ !is null)
			if (auto route = subagents_.route(child))
				return route.liveHistory();
		if (findAgySubagentParent(launch_.nativeHistoryProfile.root, root, child) is null)
			return DriverHistory(missingResource: true);
		throw new Exception("Antigravity subagent " ~ child ~ " is in the owner's tree but has no attached route");
	}

	// ---- PlanUsageSource implementation ----

	@property void onPlanUsage(void delegate(PlanUsageReport)) {}
	@property void onPlanUsageRejected(void delegate(string)) {}
	@property bool planUsageAvailable() { return !inputClosed && !frozen; }

	@property string planUsageUnsupportedReason()
	{
		auto home = effectiveChildEnvValue(launch_.sandbox, nativeProfileHomeVariable);
		return launch_.nativeHistoryProfile.root == buildPath(home.value, launch_.nativeHistoryRule.homeRelativeDefault)
			? null : "agy can only report quota for its default profile";
	}

	Promise!PlanUsageReport requestPlanUsage()
	{
		if (!planUsageAvailable)
			return reject!(PlanUsageReport, Exception)(new PlanUsageSourceClosed("Antigravity session closed before requesting plan usage"));
		auto promise = new Promise!PlanUsageReport;
		auto exe = launch_.executablePath.length > 0 ? launch_.executablePath : launch_.requestedExecutable;

		AgentProcess proc;
		try
		{
			proc = new AgentProcess(
				agyInvocation(launch_, [exe, "usage", "--json"]),
				noStdin: true, mode: FramingMode.raw,
				logName: format("agy-usage-%d", tid_));
		}
		catch (Exception e)
		{
			promise.reject(new Exception("failed to spawn agy usage: " ~ e.msg));
			return promise;
		}

		string stdoutText;
		string stderrText;
		proc.onStdoutLine = (string chunk) { stdoutText ~= chunk; };
		proc.onStderrLine = (string line) { stderrText ~= line ~ "\n"; };
		proc.onExit = (int status) {
			if (status != 0)
			{
				auto msg = format("agy usage exited with status %d", status);
				auto details = stderrText.strip();
				if (details.length > 0)
					msg ~= ": " ~ details;
				promise.reject(new Exception(msg));
				return;
			}
			try
				promise.fulfill(parseAgyUsageReport(stdoutText.strip()));
			catch (Exception e)
				promise.reject(e);
		};
		return promise;
	}
	@property bool alive() { return lifecycle_.phase < AgyPhase.draining; }
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property InputState inputState()
	{
		if (persistedSessionId_.length == 0)
			return InputState.starting;
		if (inputClosed || pendingPrompts_.length)
			return InputState.busy;
		auto step = lifecycle_.next(true, true, !pendingPermissions_.length);
		return step == AgyStep.dispatchPrompt || step == AgyStep.steerPrompt
			? InputState.ready : InputState.busy;
	}

	@property InputState publishedInputState() { return inputStateObserver_.published; }

	private bool modelChangeAdmissible()
	{
		return lifecycle_.phase == AgyPhase.ready && lifecycle_.outstanding.isNull
			&& !pendingPrompts_.length && !pendingPermissions_.length && !inputClosed && persistedSessionId_.length;
	}

	@property bool modelChangeReady() { return inputStateObserver_.checked(modelChangeAdmissible()); }
	@property void onModelChangeReady(void delegate() callback) { inputStateObserver_.onModelChangeReady = callback; }

	@property void onPublishedStateChanged(void delegate() callback)
	{
		onPublishedStateChanged_ = callback;
		publishedInputClosed_ = inputClosed;
		inputStateObserver_.bind(inputState, modelChangeAdmissible(), callback);
	}

	// Readers see the last announced sample, never a live value nobody published.
	@property bool nativeHistoryIdle() { return publishedNativeIdle_; }
	@property bool nativeHistoryTreeIdle() { return publishedNativeTreeIdle_; }
	@property bool preservesPreUndoHistory() { return true; }
	@property void onNativeHistoryIdleChanged(void delegate() callback) { nativeIdleChanged_ = callback; }
	@property void onNativeUndoScopeChanged(void delegate() callback) { nativeScopeChanged_ = callback; }

	package(cydo) bool nativeUndoScopeBound() const { return publishedNativeScopeBound_; }

	private struct NativeHistoryState
	{
		bool idle, treeIdle, scopeBound;
	}

	private NativeHistoryState sampleNativeHistory()
	{
		const idle = persistedSessionId_.length != 0 && lifecycle_.phase == AgyPhase.ready
			&& !inputClosed && lifecycle_.outstanding.isNull
			&& !pendingPrompts_.length && !output_.hasHeldOutput;
		return NativeHistoryState(idle, idle && (subagentRuns_ is null || !subagentRuns_.anyRunning),
			steer_ is null && !output_.hasHeldOutput);
	}

	void notifyInputState()
	{
		const closed = inputClosed;
		const live = sampleNativeHistory();
		const notifyIdle = live.idle != publishedNativeIdle_ || live.treeIdle != publishedNativeTreeIdle_;
		const notifyScope = live.scopeBound != publishedNativeScopeBound_ || (live.scopeBound && scopeContentChanged_);
		const announce = closed != publishedInputClosed_ || notifyIdle;
		publishedInputClosed_ = closed;
		publishedNativeIdle_ = live.idle;
		publishedNativeTreeIdle_ = live.treeIdle;
		publishedNativeScopeBound_ = live.scopeBound;
		if (live.scopeBound)
			scopeContentChanged_ = false;
		if (announce)
			inputStateObserver_.announce(inputState, modelChangeAdmissible());
		else
			inputStateObserver_.update(inputState, modelChangeAdmissible());
		if (notifyIdle && nativeIdleChanged_)
			output_.afterHeld(nativeIdleChanged_);
		if (notifyScope && nativeScopeChanged_)
			output_.afterHeld(nativeScopeChanged_);
	}

	@property bool inputClosed()
	{
		return lifecycle_.endRequested || lifecycle_.phase >= AgyPhase.draining ||
			(server_ !is null && server_.inputClosed);
	}
	@property bool backgroundWorkObservable() { return false; }
	@property bool toolCallWaitUnbounded() { return false; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }

	// ---- PermissionPromptSession implementation ----

	@property void onToolPermissionRequest(
		Promise!string delegate(PermissionPrompt, PermissionEscalation) dg)
	{
		permissionRequestHandler_ = dg;
	}

	@property void onToolPermissionRequestWithdrawn(void delegate(string toolUseId) dg)
	{
		permissionRequestWithdrawnHandler_ = dg;
	}

	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) dg)
	{
		preToolUseHandler_ = dg;
	}

	private void withdrawPendingPermissions()
	{
		if (subagents_ !is null)
			subagents_.withdrawPermissions();
		auto pending = pendingPermissions_;
		pendingPermissions_ = null;
		notifyInputState();
		foreach (withdraw; pending)
			withdraw();
		if (permissionRequestWithdrawnHandler_ !is null)
			foreach (id; pending.keys)
				permissionRequestWithdrawnHandler_(id);
	}

	// ---- AcpWorkerHandler implementation ----

	void protocolFailure(string message, string raw)
	{
		if (lifecycle_.phase >= AgyPhase.exited || !lifecycle_.fail())
			return;
		notifyInputState();
		auto error = new Exception(message);
		if (!historyReady_.isOpen && startupFailure_.length == 0)
			historyReady_.close(error);
		TaskDiagnosticEvent failure;
		failure.severity = TaskDiagnosticSeverity.error;
		failure.subject = "Antigravity session failed";
		failure.body = message;
		auto row = TranslatedEvent(toJson(failure), raw);
		row.retainAcrossReload = true;
		output_.publish(row);
		if (ending_.begin(EndingCause.lost))
			ending_.notify(message);
		applyEnd(error);
	}

	void handleSessionUpdate(const ref AcpSessionUpdate upd, string raw)
	{
		auto admission = admitAgyUpdate(upd);
		auto compound = agyCompoundToolSeparator(upd);
		if (compound >= 0)
		{
			auto child = upd.toolCallId[0 .. compound];
			if (admission == AgyAdmission.replay)
			{
				if (findAgySubagentParent(launch_.nativeHistoryProfile.root, server_.boundSessionId, child) is null)
					protocolFailure(unknownAgyCompoundTool(child), raw);
			}
			else if (admission != AgyAdmission.ignore)
				routeForCompoundSubagent(child, raw);
			return;
		}
		const confirmsTurn = admission == AgyAdmission.turnOutput && translator_.isCurrentTurnOutput(upd);
		auto toolName = translator_.toolName(upd);
		final switch (admission)
		{
		case AgyAdmission.unsolicited:
			protocolFailure("Antigravity produced turn output without a CyDo prompt (" ~ upd.sessionUpdate ~ ")",
				raw);
			return;
		case AgyAdmission.ignore:
			return;
		case AgyAdmission.consult, AgyAdmission.cancel:
			assert(false, "Permission admission for an ACP update");
		case AgyAdmission.replay:
			resumedHistoryEvents_ ~= replayTranslator_.translate(upd, raw);
			return;
		case AgyAdmission.metadata:
			if (upd.sessionUpdate == "session_info_update")
			{
				if (upd.title.length > 0)
					reportNativeTitle(upd.title);
				return;
			}
			auto op = lifecycle_.outstanding;
			if (!op.isNull && op.get == AgyOp.resumeLoad)
				resumedHistoryEvents_ ~= replayTranslator_.translate(upd, raw);
			if (lifecycle_.phase != AgyPhase.ready)
				return;
			goto case AgyAdmission.turnOutput;
		case AgyAdmission.idleOutput:
			if (upd.sessionUpdate == "user_message_chunk")
			{
				publishUnmatchedUserMessage(upd, raw, TranslatedEvent.TurnActivity.notification);
				return;
			}
			if (resumeSessionId_.length == 0)
				appendReplayAfterHeld(replayTranslator_.translate(upd, raw));
			foreach (ev; translator_.translate(upd, raw))
			{
				ev.turnActivity = TranslatedEvent.TurnActivity.notification;
				output_.publish(ev);
			}
			handleSubagentTool(server_.boundSessionId, upd, toolName, raw, false, resourceDiscovered);
			return;
		case AgyAdmission.turnOutput:
			if (upd.sessionUpdate == "user_message_chunk")
			{
				auto item = upd.contentItem();
				if (owner_.takeEcho(item.text) || (steer_ !is null && steer_.takeEcho(item.text)))
					unplacedEchoes_ ~= raw;
				else
					publishUnmatchedUserMessage(upd, raw);
				break;
			}
			if (resumeSessionId_.length == 0)
				appendReplayAfterHeld(replayTranslator_.translate(upd, raw));
			foreach (ev; translator_.translate(upd, raw))
				output_.publish(ev);
			if (upd.sessionUpdate == "usage_update")
			{
				SessionContextUsageEvent event;
				if (upd.used > 0)
					event.used_tokens = upd.used;
				if (upd.size > 0)
					event.context_window = upd.size;
				output_.publish(TranslatedEvent(toJson(event), raw));
			}
			handleSubagentTool(server_.boundSessionId, upd, toolName, raw, true, resourceDiscovered);
		}
		if (confirmsTurn && !lifecycle_.failed && lifecycle_.confirmTurn())
			advance();
	}

	package bool admitAgyPermission(string rawRequest)
	{
		if (lifecycle_.phase >= AgyPhase.draining || server_.inputClosed)
			return false;
		final switch (lifecycle_.admit(AgyFrame(AgyFrame.Kind.permissionRequest)))
		{
		case AgyAdmission.unsolicited:
			protocolFailure("Antigravity requested tool permission outside a CyDo turn", rawRequest);
			goto case;
		case AgyAdmission.cancel, AgyAdmission.ignore:
			return false;
		case AgyAdmission.metadata, AgyAdmission.replay, AgyAdmission.turnOutput,
			AgyAdmission.idleOutput:
			assert(false, "Update admission for an ACP permission request");
		case AgyAdmission.consult:
			return true;
		}

	}

	AcpPermissionResponse handleDetachedPermissionRequest(AcpPermissionRequest params, string rawRequest)
	{
		return subagentHub().permission(params.sessionId, params.toolCall.toolCallId, params, rawRequest);
	}

	AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest params, string rawRequest)
	{
		auto toolUseId = params.toolCall.toolCallId.length > 0
			? params.toolCall.toolCallId : params.toolUseId;
		auto compound = toolUseId.indexOf(':');
		if (compound >= 0)
			return subagentHub().permission(toolUseId[0 .. compound], toolUseId[compound + 1 .. $],
				params, rawRequest, mirrored: true);

		if (!admitAgyPermission(rawRequest))
			return AcpPermissionResponse(AcpPermissionResult.cancelled);
		auto tool = agyPermissionPrompt(toolUseId, params);
		auto options = params.options;
		AcpPermissionResult answer(bool allowed)
		{
			auto result = selectAgyPermissionOption(options, allowed);
			lifecycle_.awaitTurnConfirmation();
			notifyInputState();
			return result;
		}


		if (preToolUseHandler_ !is null)
		{
			// Antigravity ACP does not distinguish safety escalations from
			// ordinary permission requests, so this is a normal pre-tool check.
			auto ruling = preToolUseHandler_(ToolPermissionRequest(toolUseId, tool.policyName, JSONFragment(tool.prompt.input.json)));
			final switch (ruling.decision)
			{
			case ToolCallDecision.allow, ToolCallDecision.deny:
				return AcpPermissionResponse(answer(ruling.decision == ToolCallDecision.allow));
			case ToolCallDecision.ask:
			case ToolCallDecision.classifier:
				break;
			}
		}

		enforce(permissionRequestHandler_ !is null,
			"Antigravity ACP permission request has no prompt handler");

		bool withdrawn;
		pendingPermissions_[toolUseId] = { withdrawn = true; };
		notifyInputState();
		output_.publish(TranslatedEvent(
			toJson(ItemPermissionEvent("item/permission", toolUseId, ItemPermissionStage.asked)),
			rawRequest, AbsTime.init, 0));

		return AcpPermissionResponse(
			pending: permissionRequestHandler_(tool.prompt, PermissionEscalation.policyAsk),
			finalize: (string decisionJson) {
				if (withdrawn)
					return AcpPermissionResult.cancelled;
				auto admission = lifecycle_.admit(AgyFrame(AgyFrame.Kind.permissionRequest));
				pendingPermissions_.remove(toolUseId);
				notifyInputState();
				if (admission != AgyAdmission.consult)
					return AcpPermissionResult.cancelled;

				auto result = answer(agyPermissionAllowed(decisionJson));
				output_.publish(TranslatedEvent(
					toJson(ItemPermissionEvent("item/permission", toolUseId, ItemPermissionStage.answered)),
					rawRequest, AbsTime.init, 0));
				return result;
			},
			onSent: {
				output_.publish(TranslatedEvent(
					toJson(ItemPermissionEvent("item/permission", toolUseId, ItemPermissionStage.accepted)),
					rawRequest, AbsTime.init, 0));
				advance(); // A prompt can wait for an answer given outside a CyDo turn.
			});
	}

	void handleStderr(string line)
	{
		if (onStderr_)
			onStderr_(line);
	}

	void handleServerExit(int status, Exception startupError)
	{
		lifecycle_.exited();
		notifyPublishedStateChanged();
		if (subagentRuns_ !is null)
			subagentRuns_.exit();
		withdrawPendingPermissions();
		if (subagents_ !is null)
			subagents_.finish(EndingCause.exited, "Antigravity ACP server exited", status);
		if (!subagentsReady_.isOpen)
			subagentsReady_.close(new Exception("Antigravity ACP server exited before subagent routes opened"));
		if (server_ !is null)
		{
			execFailure_ = server_.execFailure;
			memoryKill_ = server_.memoryKill;
		}
		if (startupFailure_.length == 0)
		{
			if (startupError !is null)
				startupFailure_ = agyStartupError(startupError).msg;
			if (!historyReady_.isOpen && !lifecycle_.failed)
				historyReady_.close(new Exception(
					startupFailure_.length > 0 ? startupFailure_ : "Antigravity ACP server exited"));
		}
		rejectPendingPrompts(new Exception("Antigravity ACP server exited"));
		if (onToolCallsAbandoned_)
			onToolCallsAbandoned_();
		if (pauseOutput_ !is null)
			releasePauseOutput();
		output_.afterHeld({
			if (onExit_)
				onExit_(status);
		});
	}

	void beginEnding(EndingCause cause, string reason)
	{
		if (lifecycle_.phase >= AgyPhase.handshake && lifecycle_.phase <= AgyPhase.closing)
		{
			lifecycle_.processRetiring();
			notifyPublishedStateChanged();
		}
		withdrawPendingPermissions();
		if (subagents_ !is null)
			subagents_.beginEnding(cause, reason);
		if (ending_.begin(cause))
			ending_.notify(reason);
		advance();
	}

	void notifyReaped()
	{
		lifecycle_.reaped();
		if (releaseWorker_ !is null)
		{
			releaseWorker_();
			releaseWorker_ = null;
		}
	}
}

// ---------------------------------------------------------------------------
// Transient ACP session handlers (history replay and one-shot completions).
// ---------------------------------------------------------------------------

private abstract class AgyPassiveSessionHandler : AcpWorkerHandler
{
	AcpProcess server;
	Exception failure;

	AcpPermissionResponse handleDetachedPermissionRequest(AcpPermissionRequest, string)
	{
		assert(false, "Antigravity passive ACP handlers do not attach child sessions");
	}

	void protocolFailure(string message, string)
	{
		if (failure !is null)
			return;
		failure = new AcpProtocolFailure(message);
		cancelIfBound();
	}

	private void cancelIfBound()
	{
		if (server.boundSessionId.length > 0 && !server.inputClosed)
			server.cancelForShutdown();
	}

	T invoke(T)(string method, string params, void delegate() settled = null) @async
	{
		if (failure !is null)
			throw failure;
		T value;
		awaitReply(server, method, params, (ref AcpReply reply) {
			if (settled !is null)
				settled();
			if (reply.kind == AcpReply.Kind.result)
				value = reply.decodeResult!T();
		}).await;
		if (failure !is null)
			throw failure;
		return value;
	}

	void finish() @async
	{
		scope (exit)
		{
			if (!server.protocolBroken)
			{
				server.shutdown();
				server.whenExited().await;
			}
			if (failure !is null)
				throw failure;
		}
		if (failure !is null && server.boundSessionId.length > 0 && !server.inputClosed)
		{
			cancelIfBound();
			awaitReply(server, "session/close", toJson(AcpSessionCloseParams(server.boundSessionId)), (ref AcpReply reply) {
				if (reply.kind == AcpReply.Kind.result)
					reply.decodeResult!AcpEmptyResult();
			}).await;
		}
	}

	AcpPermissionResponse handlePermissionRequest(AcpPermissionRequest, string) { return AcpPermissionResponse(AcpPermissionResult.cancelled); }
	void handleStderr(string) {}
	void handleServerExit(int, Exception) {}
	void beginEnding(EndingCause, string) {}
	void notifyReaped() {}
	void notifyInputState() {}
}

private final class AgySessionListHandler : AgyPassiveSessionHandler
{
	override void handleSessionUpdate(const ref AcpSessionUpdate, string raw)
	{
		protocolFailure("Antigravity produced session output while listing sessions", raw);
	}
}

private final class AgyHistoryForkHandler : AgyPassiveSessionHandler
{
	void finishFork() @async
	{
		if (!server.protocolBroken)
		{
			finish();
			return;
		}
		// Keep the protocol error if cleanup also fails.
		try
			server.whenExited().await;
		catch (Exception) {}
	}

	override void handleSessionUpdate(const ref AcpSessionUpdate update, string raw)
	{
		if (!isAgyMetadata(update.sessionUpdate))
			protocolFailure("Antigravity produced session output while forking history", raw);
	}
}

private final class AgyHistoryLoadHandler : AgyPassiveSessionHandler
{
	AgyUpdateTranslator translator;
	TranslatedEvent[] events;
	bool loadSettled;
	void delegate() releaseWorker;
	private string profileRoot;
	private string ownerRoot;

	this(string profileRoot, string ownerRoot, string systemKeyword)
	{
		this.profileRoot = profileRoot;
		this.ownerRoot = ownerRoot;
		// agy 1.5.31 native replay emits a single failed tool_call with full output, so no cancel-pair tracking is needed.
		translator = new AgyUpdateTranslator(replayMode: true,
			cuts: ownerRoot.length > 0 ? new AgyCutTracker(systemKeyword) : null);
	}

	override void handleSessionUpdate(const ref AcpSessionUpdate update, string raw)
	{
		if (failure !is null)
			return;
		if (loadSettled && !isAgyMetadata(update.sessionUpdate))
		{
			protocolFailure("Antigravity produced replay output after session/load settled", raw);
			return;
		}
		auto compound = agyCompoundToolSeparator(update);
		if (ownerRoot.length && compound >= 0)
		{
			auto child = update.toolCallId[0 .. compound];
			if (findAgySubagentParent(profileRoot, ownerRoot, child) is null)
				protocolFailure(unknownAgyCompoundTool(child), raw);
			return;
		}
		events ~= translator.translate(update, raw);
	}
	override void notifyReaped() { releaseWorker(); }
}

private final class AgyOneShotHandler : AgyPassiveSessionHandler
{
	string textBuf;
	bool promptPending;

	override void handleSessionUpdate(const ref AcpSessionUpdate upd, string raw)
	{
		if (failure !is null || isAgyMetadata(upd.sessionUpdate))
			return;
		if (!promptPending)
		{
			protocolFailure("Antigravity produced one-shot output outside a CyDo prompt", raw);
			return;
		}
		if (upd.sessionUpdate == "agent_message_chunk")
		{
			auto item = upd.contentItem();
			if (item.type == "text")
				textBuf ~= item.text;
		}
	}
}

// ---------------------------------------------------------------------------
// AgyAgent — Agent + DriverServedHistoryAgent for Google Antigravity (`agy`).
// ---------------------------------------------------------------------------

final class AgyAgent : DriverServedHistoryAgent, NativeSessionMetadataAgent, UncorrelatedMcpAgent, NativeTitleAgent, TokenUsageProducer
{
	private TokenUsageSink tokenUsageSink_;

	void onTokenUsage(TokenUsageSink sink)
	{
		tokenUsageSink_ = sink;
	}

	@property HistoryLocatorIndex historyLocatorIndex() { return null; }

	private ModelSpec[string] modelAliases_;
	private string systemKeyword_ = "SYSTEM";
	version (unittest)
		private AcpProcess delegate(AcpWorkerHandler) spawnWorkerForTest_;

	void configureSandbox(ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv)
	{
		import std.process : environment;

		auto exe = resolveExecutablePath(executableName(env), env);
		foreach (mountPath; executableMountPaths(exe))
			paths.requireReadVisible(mountPath,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "agy",
					"Antigravity executable"));

		void passthrough(string key)
		{
			version (Posix)
			{
				if (key in env)
					return;
				auto val = environment.get(key, "");
				if (val.length > 0)
					env[key] = val;
			}
		}

		passthrough("PATH");
		passthrough("DBUS_SESSION_BUS_ADDRESS");
		passthrough("XDG_CONFIG_HOME");
		passthrough("XDG_DATA_HOME");
		passthrough("XDG_CACHE_HOME");
		passthrough("HTTPS_PROXY");
		passthrough("HTTP_PROXY");
		passthrough("NO_PROXY");
		passthrough("NODE_TLS_REJECT_UNAUTHORIZED");

		// Mount the D-Bus session bus Unix socket when present so OAuth
		// keyring authentication works inside isolate_filesystem sandboxes.
		version (linux) if (auto dbusAddr = "DBUS_SESSION_BUS_ADDRESS" in env)
		{
			auto socketPath = parseDbusUnixSocketPath(*dbusAddr);
			if (socketPath.length > 0 && exists(socketPath))
				paths.require(socketPath, PathAccess.rw,
					SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "agy",
						"D-Bus session bus for keyring"));
		}
	}

	@property string gitName() { return "Antigravity"; }
	@property string gitEmail() { return "antigravity@google.com"; }
	@property AgentDriver driver() { return AgentDriver.agy; }
	string imageInputRefusal(TaskResourceKind kind) pure { return null; }

	ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		if (kind == TaskResourceKind.agy_subagent)
			return ActionSupport(manage: ActionState.available, interrupt: state.ownerInputClosed
				? ActionState.routeInputClosed : state.resourceRunning ? ActionState.available : ActionState.notRunning,
				respond: !state.ownerAlive ? ActionState.ownerStopped
					: state.routeAttached ? ActionState.available : ActionState.routeDetached);
		assert(kind == TaskResourceKind.whole_session);
		return ActionSupport(
			send: ActionState.available, interrupt: ActionState.available, stop: ActionState.available, resume: ActionState.available, draft: ActionState.available,
			configure: ActionState.available, respond: ActionState.available, manage: ActionState.available, ask_target: ActionState.available,
			fork: ActionState.available, undo: ActionState.available,
		);
	}

	@property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(
			AgentDriver.agy,
			"ANTIGRAVITY_APP_DATA_DIR",
			".gemini/antigravity-cli",
			[
				NativeProfileSupportRequirement(
					".config/antigravity",
					PathAccess.rw,
					"Antigravity fallback credential and plugin secret storage",
				),
				NativeProfileSupportRequirement(
					".gemini/config",
					PathAccess.ro,
					"Antigravity global rules and configuration",
				),
			],
		);
	}

	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return effectiveChildEnvValue(sandbox, "AGY_ADC_AUTH").value.length
			? "Antigravity requires Google account sign-in. Remove AGY_ADC_AUTH from this agent's environment."
			: null;
	}

	string executableName(const string[string] env)
	{
		auto overrideBin = effectiveEnvValue(env, "CYDO_AGY_BIN");
		return overrideBin.length > 0 ? overrideBin : "agy";
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		assert(launch !is null);
		return new AgySession(tid, resumeSessionId, launch, config, systemKeyword_, (AcpWorkerHandler handler) {
			version (unittest)
				if (spawnWorkerForTest_ !is null)
					return spawnWorkerForTest_(handler);
			return spawnAgyAcp(launch, handler, format("agy-%d", tid), "Antigravity ACP",
				bypassPermissions: config.permissions.policy == "allow",
				memoryScopeSlice: launch.sandbox.agentScope.isNull ? null : launch.sandbox.agentScope.get.host.slice);
		}, tokenUsageSink_);
	}

	string extractResultText(string line)
	{
		auto head = translatedEventHead(line);
		if (head.type != "turn/result")
			return "";
		auto ev = translatedEventAs!TurnResultEvent(line);
		return ev.result;
	}

	string extractAssistantText(string line)
	{
		auto head = translatedEventHead(line);
		if (head.type == "item/delta" && head.delta_type == "text_delta")
			return translatedEventAs!ItemDeltaEvent(line).content;
		if (head.type == "item/started" && head.item_type == "text")
			return translatedEventAs!ItemStartedEvent(line).text;
		return "";
	}

	void setModelAliases(ModelSpec[string] aliases) { modelAliases_ = aliases; }
	void setSystemKeyword(string keyword) { systemKeyword_ = keyword; }

	ModelSpec resolveModelSpec(string modelClass)
	{
		if (auto aliasSpec = modelClass in modelAliases_)
			return *aliasSpec;
		switch (modelClass)
		{
		case "small":  return ModelSpec(ModelSpecFields("gemini-4-hydrogen", "low"));
		case "medium": return ModelSpec(ModelSpecFields("gemini-4-neon", "medium"));
		case "large":  return ModelSpec(ModelSpecFields("gemini-4-neon", "high"));
		default:       return ModelSpec(ModelSpecFields(modelClass, ""));
		}
	}

	// History is driver-served via `session/load` (`DriverServedHistoryAgent`).
	string historyPath(string, const ref NativeHistoryProfile, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return null;
	}
	void registerHistoryPath(string, string, const ref NativeHistoryProfile) {}
	string createHistoryForkDestination(string, string, const ref NativeHistoryProfile) { return null; }
	ResourceDiscovery[] discoverResources(const ref HistoryAccess owner, string content)
	{
		assert(owner.target.isSession, "Driver supports only whole-session history");
		return null;
	}

	HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return HistoryReplay.init;
	}
	@property string lastMcpConfigPath() { return null; }

	string rewriteSessionId(string line, string, string) { return line; }
	bool[int] inactiveHistoryLines(string, string = null, HistoryTarget target = HistoryTarget.init)
	{
		assert(target.isSession, "Driver supports only whole-session history");
		return null;
	}
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string, int = 0) { return null; }
	InterruptedToolCallRepair repairInterruptedToolCall(string[], string, string, JSONFragment) { return null; }
	bool forkIdMatchesLine(string, int, string) { return false; }
	bool[int] historyLinesDependentOn(string, scope bool delegate(int), string = null) { return null; }
	@property bool supportsJsonlMessageEditing() const { return false; }
	bool historyRecordIdMatchesLine(string, int, string) { return false; }
	bool isForkableLine(string) { return false; }
	bool isTurnResult(string translated) { return translatedEventHead(translated).type == "turn/result"; }
	bool isHistoryPrompt(string) { return false; }
	Nullable!AbsTime workRecordTime(string) { return Nullable!AbsTime.init; }

	@property bool needsBash() { return false; }
	@property bool supportsFileRevert() { return false; }
	@property bool supportsLiveModelChange() { return true; }
	@property bool supportsSteering() { return true; }
	@property const(string)[] effortLevels() { return null; }
	@property bool supportsDeveloperPrompt() { return true; }

	Promise!RewindResult rewindFiles(string, string, ProcessLaunch launch)
	{
		assert(launch !is null);
		return resolve(RewindResult(false, "Antigravity does not support file revert"));
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		import std.file : DirEntry, SpanMode, dirEntries, isFile, timeLastModified;

		auto brainDir = buildPath(profile.root, "brain");
		if (!exists(brainDir) || !isDir(brainDir))
			return null;

		auto childIds = agyChildConversationIds(profile.root);
		DiscoveredSession[] found;
		foreach (DirEntry entry; dirEntries(brainDir, SpanMode.shallow))
		{
			if (!entry.isDir)
				continue;
			auto sid = baseName(entry.name);
			if (sid in childIds)
				continue;
			auto fullLog = buildPath(entry.name, ".system_generated", "logs", "transcript_full.jsonl");
			auto logPath = exists(fullLog) && isFile(fullLog) ? fullLog
				: buildPath(entry.name, ".system_generated", "logs", "transcript.jsonl");
			if (!exists(logPath) || !isFile(logPath))
				continue;
			found ~= DiscoveredSession(sid, timeLastModified(logPath).stdTime, logPath);
		}
		return found;
	}

	string[string] readSessionNames(const ref NativeHistoryProfile) { return null; }

	SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		import std.stdio : File;

		@JSONPartial
		static struct TranscriptRow
		{
			@JSONOptional string source;
			@JSONOptional string type;
			@JSONOptional string content;
		}

		SessionMeta meta;
		auto f = File(session.exactHistoryPath, "r");
		int linesRead;
		foreach (line; f.byLine())
		{
			if (++linesRead > 50)
				break;
			auto trimmed = strip(cast(string) line.idup);
			if (trimmed.length == 0)
				continue;
			auto row = jsonParse!TranscriptRow(trimmed);
			if (row.type == "USER_INPUT" && row.source == "USER_EXPLICIT" && row.content.length > 0)
			{
				auto text = extractUserRequestBody(row.content);
				if (isSystemFramed(systemKeyword_, text))
				{
					ParsedSystemFraming framing;
					KnownSystemMessageMatch match;
					if (!tryParseSystemFraming(systemKeyword_, text, framing)
						|| !tryKnownSystemMessageMatch(framing.subject, match)
						|| match.kind != KnownSystemMessageKind.sessionStart)
						continue;
					text = stripTaskSystemPromptWrapper(framing.body);
				}
				if (text.length == 0)
					continue;
				meta.title = truncateTitle(text, 80);
				meta.hasMessages = true;
				break;
			}
		}
		return meta;
	}

	Promise!(SessionMeta[string]) listNativeSessionMetadata(ProcessLaunch launch)
	{
		return async({
			auto sink = new AgySessionListHandler;
			sink.server = spawnAgyAcp(launch, sink, "agy-list", "Antigravity ACP (session list)",
				"{}", bypassPermissions: false);
			scope (exit) sink.finish();

			try
				sink.server.ready().await;
			catch (AcpAuthenticateFailed e)
				throw agyStartupError(e);

			auto result = sink.invoke!AcpSessionListResult("session/list", toJson(AcpSessionListParams.init));
			SessionMeta[string] metadata;
			foreach (ref summary; result.sessions)
				metadata[summary.sessionId] = SessionMeta(summary.title.strip, summary.cwd);
			return metadata;
		});
	}

	Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
	{
		assert(launch !is null);
		return async({
			auto spec = resolveModelSpec(modelClass);
			// AgyOneShotHandler cancels every permission request.
			auto sink = new AgyOneShotHandler;
			AcpProcess server;
			version (unittest)
				if (spawnWorkerForTest_ !is null)
					server = spawnWorkerForTest_(sink);
			if (server is null)
				server = spawnAgyOneShot(launch, sink);
			sink.server = server;
			scope (exit) sink.finish();

			try
				server.ready().await;
			catch (AcpAuthenticateFailed e)
				throw agyStartupError(e);

			AcpSessionNewParams newParams;
			newParams.cwd = launch.workDir;
			sink.invoke!AcpSessionResult("session/new", toJson(newParams));
			auto sid = server.boundSessionId;

			if (spec.model.length > 0)
				sink.invoke!AcpSetConfigOptionResult("session/set_config_option",
					toJson(AcpSetConfigOptionParams(sid, "model", spec.model)));
			if (spec.effort.length > 0)
				sink.invoke!AcpSetConfigOptionResult("session/set_config_option",
					toJson(AcpSetConfigOptionParams(sid, "thought_level", spec.effort)));

			sink.promptPending = true;
			sink.invoke!AcpPromptResult("session/prompt",
				toJson(AcpSessionPromptParams(sid, [AcpPromptContentBlock("text", prompt)])),
				{ sink.promptPending = false; });

			return strip(sink.textBuf);
		});
	}

	package(cydo) Promise!string coldForkHistory(string sessionId, HistoryBoundary boundary, ProcessLaunch launch)
	{
		return async({
			string prefix;
			final switch (boundary.kind)
			{
			case HistoryBoundaryKind.user: prefix = "before:"; break;
			case HistoryBoundaryKind.agent_turn: prefix = "through:"; break;
			case HistoryBoundaryKind.provisional_user:
				throw new Exception("Invalid Antigravity fork boundary kind");
			}
			enforce(boundary.anchor.startsWith(prefix) && boundary.anchor.length > prefix.length,
				"Invalid Antigravity fork anchor: " ~ boundary.anchor);

			auto sink = new AgyHistoryForkHandler;
			version (unittest)
				if (spawnWorkerForTest_ !is null)
					sink.server = spawnWorkerForTest_(sink);
			if (sink.server is null)
				sink.server = spawnAgyAcp(launch, sink, "agy-fork", "Antigravity ACP (history fork)", "{}");
			scope (exit) sink.finishFork();

			try
				sink.server.ready().await;
			catch (AcpAuthenticateFailed e)
				throw agyStartupError(e);

			AcpSessionForkParams params;
			params.sessionId = sessionId;
			params.cwd = launch.workDir;
			params._meta.jetbrains.air.fork.messageId = boundary.anchor[prefix.length .. $];
			sink.invoke!AcpSessionResult("session/fork", toJson(params));
			auto forkedId = sink.server.boundSessionId;
			enforce(forkedId.length > 0 && forkedId != sessionId,
				"Antigravity fork did not return a new session ID");
			return forkedId;
		});
	}

	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
	{
		auto isChild = target.kind == TaskResourceKind.agy_subagent;
		assert(target.isSession || isChild, "Unsupported Antigravity history target");
		auto capturedProfile = profile;
		auto profileRoot = capturedProfile.root;
		return async({
			ResourceDiscovery[] discoveries()
			{
				return scanAgySubagentTree(profileRoot, sessionId)
					.map!(edge => edgeDiscovery(edge, sessionId)).array;
			}
			DriverHistory readLive(AgentSession owner) @async
			{
				if (auto route = cast(AgySubagentRoute) owner)
				{
					assert(isChild && route.id == target.id);
					return route.liveHistory();
				}
				auto agyOwner = cast(AgySession) owner;
				enforce(agyOwner !is null, "An Antigravity history belongs to an Antigravity session");
				if (isChild)
					return agyOwner.liveSubagentHistory(sessionId, target.id);
				auto history = agyOwner.liveHistory();
				history.resources = discoveries();
				return history;
			}

			if (auto owner = currentOwner())
				return readLive(owner);

			auto historyLaunch = obtainLaunch().await;
			enforce(historyLaunch.processLaunch.nativeHistoryProfile.sameHistory(capturedProfile),
				"Antigravity history launch must use the captured source profile");
			AgyLease lease;
			for (;;)
			{
				lease = acquireAgyWorkerLock(historyLaunch.processLaunch.nativeHistoryProfile.root,
					historyLaunch.tid, historyLaunch.lockPolicy, () => currentOwner() !is null);
				if (auto owner = currentOwner())
				{
					if (lease.release !is null)
						lease.release();
					return readLive(owner);
				}
				if (lease.release !is null)
					break;
			}
			auto release = lease.release;
			auto launch = historyLaunch.processLaunch;
			AcpProcess server;
			scope (exit)
				if (server is null)
					release();
			TranslatedEvent[] opening;
			if (isChild)
			{
				auto parent = findAgySubagentParent(profileRoot, sessionId, target.id);
				if (parent is null || !exists(buildPath(profileRoot, "brain", target.id)))
					return DriverHistory(missingResource: true);
				opening = readAgyOpeningPrompt(profileRoot, target.id, parent);
			}
			auto sink = new AgyHistoryLoadHandler(profileRoot, isChild ? null : sessionId, systemKeyword_);
			sink.releaseWorker = release;
			version (unittest)
				if (spawnWorkerForTest_ !is null)
					server = spawnWorkerForTest_(sink);
			if (server is null)
				server = spawnAgyAcp(launch, sink,
					"agy-history", "Antigravity ACP (history)", "{}");
			sink.server = server;
			scope (exit) sink.finish();

			try
				server.ready().await;
			catch (AcpAuthenticateFailed e)
				throw agyStartupError(e);

			AcpSessionLoadParams params;
			params.sessionId = isChild ? target.id : sessionId;
			params.cwd = launch.workDir;
			params.mcpServers = [];
			try
				sink.invoke!AcpSessionResult("session/load", toJson(params), { sink.loadSettled = true; });
			catch (JsonRpcException e)
			{
				enum sessionNotFound = -32002;
				if (isChild && e.error.code == sessionNotFound)
					return DriverHistory(missingResource: true);
				throw e;
			}

			sink.events ~= sink.translator.flushOpenItems();
			return DriverHistory(opening ~ sink.events, 0, isChild ? null : discoveries());
		});
	}
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

/// Extract the inner text of `<USER_REQUEST>...</USER_REQUEST>` when present.
private string extractUserRequestBody(string content)
{
	enum openTag = "<USER_REQUEST>";
	enum closeTag = "</USER_REQUEST>";
	auto start = content.indexOf(openTag);
	if (start < 0)
		return strip(content);
	auto bodyStart = start + openTag.length;
	auto end = content.indexOf(closeTag, bodyStart);
	if (end < 0)
		return strip(content[bodyStart .. $]);
	return strip(content[bodyStart .. end]);
}

@("AgyUpdateTranslator translates live ACP chunks, tool calls, and session info")
unittest
{
	auto tr = new AgyUpdateTranslator(false, "gemini-4-neon", "high");

	// Tool call with single-underscore MCP name
	auto evs1 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"mcp_cydo_Task","rawInput":{"prompt":"hi"},"status":"in_progress","kind":"other"}`));
	assert(evs1.length == 1);
	auto started = translatedEventAs!ItemStartedEvent(evs1[0].translated);
	assert(started.item_type == "tool_use" && started.name == "Task"
		&& started.tool_server == "cydo" && started.tool_source == "mcp");
	assert(evs1[0].raw.length > 0);

	// Tool call completion
	auto evs2 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","rawOutput":"done"}`));
	assert(evs2.length == 2);
	auto comp = translatedEventAs!ItemCompletedEvent(evs2[0].translated);
	auto res = translatedEventAs!ItemResultEvent(evs2[1].translated);
	assert(comp.item_id == "call_1" && !comp.is_error);
	assert(res.item_id == "call_1" && res.content.json == `"done"`);

	// Streamed text chunks share one item_id until flushed; transitioning from a
	// tool call closes the tool row with an intermediate turn/stop first.
	auto evs3 = tr.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello "}}`));
	auto evs4 = tr.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}`));
	assert(evs3.length == 3 && evs4.length == 1);
	assert(translatedEventHead(evs3[0].translated).type == "turn/stop");
	assert(translatedEventAs!TurnStopEvent(evs3[0].translated).model == "gemini-4-neon");
	assert(translatedEventAs!ItemStartedEvent(evs3[1].translated).item_type == "text");
	auto d1 = translatedEventAs!ItemDeltaEvent(evs3[2].translated);
	auto d2 = translatedEventAs!ItemDeltaEvent(evs4[0].translated);
	assert(d1.item_id == d2.item_id && d1.content == "hello " && d2.content == "world");

	auto flushed = tr.flushOpenItems();
	assert(flushed.length == 2);
	assert(translatedEventAs!ItemCompletedEvent(flushed[0].translated).item_id == d1.item_id);
	assert(translatedEventHead(flushed[1].translated).type == "turn/stop");
	assert(translatedEventAs!TurnStopEvent(flushed[1].translated).model == "gemini-4-neon");

	// Session info updates are task metadata, not transcript events.
	auto liveInfo = new AgyUpdateTranslator(false);
	auto replayInfo = new AgyUpdateTranslator(true);
	assert(liveInfo.translate(JSONFragment(
		`{"sessionUpdate":"session_info_update","title":"Read hello.txt"}`)).length == 0);
	assert(replayInfo.translate(JSONFragment(
		`{"sessionUpdate":"session_info_update","title":"Read hello.txt"}`)).length == 0);

	// Tool result prefers content text over rawOutput object
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"read_file","rawInput":{"Path":"/tmp/a"},"status":"in_progress","kind":"read"}`));
	auto evs6 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"completed","rawOutput":{"output":"raw","exit_code":0},"content":[{"type":"content","content":{"type":"text","text":"clean text"}}]}`));
	assert(evs6.length == 2);
	auto res6 = translatedEventAs!ItemResultEvent(evs6[1].translated);
	assert(res6.item_id == "call_2" && res6.content.json == `"clean text"` && !res6.is_error
		&& res6.tool_result.json is null);

	// A diff without an old text creates a file, one with "" fills an empty file.
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"diff","name":"write_file","rawInput":{},"status":"in_progress","kind":"edit"}`));
	auto diffs = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"diff","status":"completed","content":[`
			~ `{"type":"diff","path":"/a","newText":"x"},{"type":"diff","path":"/b","oldText":"","newText":"y"}]}`));
	assert(translatedEventAs!ItemResultEvent(diffs[1].translated).content.json
		== `[{"type":"diff","path":"/a","oldText":null,"newText":"x"},{"type":"diff","path":"/b","oldText":"","newText":"y"}]`);

	// tool_call_update for an unknown, missing, or empty toolCallId fails fast
	import std.exception : collectException;
	assert(collectException(tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_unknown","status":"completed","rawOutput":"done"}`))) !is null);
	assert(collectException(tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","status":"completed","rawOutput":"done"}`))) !is null);
	assert(collectException(tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"","status":"failed","rawOutput":"err"}`))) !is null);

	// Replay translator uses distinct item IDs from live translator
	auto live = new AgyUpdateTranslator(false);
	auto replay = new AgyUpdateTranslator(true);
	auto liveEv = translatedEventAs!ItemStartedEvent(live.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}`))[0].translated);
	auto replayEv = translatedEventAs!ItemStartedEvent(replay.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}`))[0].translated);
	assert(liveEv.item_id != replayEv.item_id);

	// Lazy MCP tool call via call_mcp_tool unwraps server, tool name, and arguments
	auto evs7 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_mcp","name":"call_mcp_tool","rawInput":{"ServerName":"cydo","ToolName":"Task","Arguments":{"prompt":"hi"}},"status":"in_progress","kind":"execute"}`));
	assert(evs7.length == 1);
	auto mcpStarted = translatedEventAs!ItemStartedEvent(evs7[0].translated);
	assert(mcpStarted.item_type == "tool_use" && mcpStarted.name == "Task"
		&& mcpStarted.tool_server == "cydo" && mcpStarted.tool_source == "mcp"
		&& mcpStarted.input.json == `{"prompt":"hi"}`);

	// Valid call_mcp_tool with empty Arguments object preserves {}
	auto evs7b = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_mcp_empty","name":"call_mcp_tool","rawInput":{"ServerName":"cydo","ToolName":"Task","Arguments":{}},"status":"in_progress","kind":"execute"}`));
	assert(evs7b.length == 1);
	auto mcpEmpty = translatedEventAs!ItemStartedEvent(evs7b[0].translated);
	assert(mcpEmpty.name == "Task" && mcpEmpty.tool_server == "cydo"
		&& mcpEmpty.tool_source == "mcp" && mcpEmpty.input.json == `{}`);

	// Malformed call_mcp_tool (whether rejected immediately as failed or passed through in_progress)
	// stays as raw call_mcp_tool without unwrapping or terminating the session
	foreach (badInput; [
		`{"ToolName":"Task","Arguments":{}}`,
		`{"ServerName":"cydo","ToolName":"","Arguments":{}}`,
		`{"ServerName":"cydo","ToolName":"Task"}`,
		`{"ServerName":"cydo","ToolName":"Task","Arguments":null}`,
		`{"ServerName":"cydo","ToolName":"Task","Arguments":42}`,
		`{"ServerName":"cydo","ToolName":"Task","Arguments":[]}`,
	])
	{
		auto failedEvs = tr.translate(JSONFragment(
			`{"sessionUpdate":"tool_call","toolCallId":"call_bad","name":"call_mcp_tool","rawInput":` ~ badInput ~ `,"status":"failed","content":[{"type":"content","content":{"type":"text","text":"invalid arguments: bad wrapper"}}]}`));
		assert(failedEvs.length == 3);
		auto badStart = translatedEventAs!ItemStartedEvent(failedEvs[0].translated);
		auto badComp = translatedEventAs!ItemCompletedEvent(failedEvs[1].translated);
		auto badRes = translatedEventAs!ItemResultEvent(failedEvs[2].translated);
		assert(badStart.name == "call_mcp_tool" && badStart.tool_server is null
			&& badStart.tool_source is null && badStart.input.json == badInput);
		assert(badComp.is_error && badRes.is_error);
		assert(badRes.content.json == `"invalid arguments: bad wrapper"`);

		auto liveBadEvs = tr.translate(JSONFragment(
			`{"sessionUpdate":"tool_call","toolCallId":"call_bad_live","name":"call_mcp_tool","rawInput":` ~ badInput ~ `,"status":"in_progress"}`));
		assert(liveBadEvs.length == 1);
		auto liveBadStart = translatedEventAs!ItemStartedEvent(liveBadEvs[0].translated);
		assert(liveBadStart.name == "call_mcp_tool" && liveBadStart.tool_server is null
			&& liveBadStart.tool_source is null && liveBadStart.input.json == badInput);
	}

	// run_command parses both 1.5.31 live wrappers and 1.5.23 replayed wrappers across exit codes
	assert(parseAgyRunCommandWrapper("Command exited with code 0.\n\nCommand output:\nhello\r\nworld") == ParsedAgyRunCommandOutput("hello\nworld", Nullable!int(0)));
	assert(parseAgyRunCommandWrapper("Command exited with code 0.\n\nNo output from the command.") == ParsedAgyRunCommandOutput("", Nullable!int(0)));
	assert(parseAgyRunCommandWrapper("Command exited with code 7.\n\nNo output from the command.") == ParsedAgyRunCommandOutput("", Nullable!int(7)));
	assert(parseAgyRunCommandWrapper("Command exited with code 7.\n\nCommand output:\nretained") == ParsedAgyRunCommandOutput("retained", Nullable!int(7)));
	assert(parseAgyRunCommandWrapper("Command exited with code 0.\n\nCommand output:\nCommand exited with code 0.\n\nCommand output:\nuser-literal") == ParsedAgyRunCommandOutput("Command exited with code 0.\n\nCommand output:\nuser-literal", Nullable!int(0)));
	assert(parseAgyRunCommandWrapper("Created At: 2026-12-15T18:46:01Z\nCompleted At: 2026-12-15T18:46:01Z\nCommand exited with code 0.\n\nNo output from the command.") == ParsedAgyRunCommandOutput("", Nullable!int(0)));
	assert(parseAgyRunCommandWrapper("Created At: 2026-12-15T18:46:01Z\nCompleted At: 2026-12-15T18:46:01Z\nCommand exited with code 7.\n\nNo output from the command.") == ParsedAgyRunCommandOutput("", Nullable!int(7)));
	assert(parseAgyRunCommandWrapper("Created At: 2026-12-15T18:46:01Z\nCompleted At: 2026-12-15T18:46:01Z\nCommand exited with code 7.\n\nCommand output:\nretained") == ParsedAgyRunCommandOutput("retained", Nullable!int(7)));
	assert(parseAgyRunCommandWrapper("Created At: 2026-12-15T18:46:01Z\nCompleted At: 2026-12-15T18:46:01Z\nCommand exited with code 0.\n\nCommand output:\ntext\r\nnext") == ParsedAgyRunCommandOutput("text\nnext", Nullable!int(0)));
	assert(parseAgyRunCommandWrapper("Duration: 6s\nCommand exited with code 9.\n\nCommand output:\nlate\r\nline") == ParsedAgyRunCommandOutput("late\nline", Nullable!int(9)));
	assert(parseAgyRunCommandWrapper("Duration: 4s\nCommand exited with code 9.\n\nNo output from the command.") == ParsedAgyRunCommandOutput("", Nullable!int(9)));
	assert(parseAgyRunCommandWrapper("Tool execution denied") == ParsedAgyRunCommandOutput("Tool execution denied", Nullable!int.init));
	assert(parseAgyRunCommandWrapper("Unwrapped\r\nCRLF") == ParsedAgyRunCommandOutput("Unwrapped\nCRLF", Nullable!int.init));

	// Live run_command with tool_call_update omitting name still tracks run_command,
	// prefers structured rawOutput.exit_code over the text header, marks non-zero as error,
	// and populates tool_result.
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_cmd_fail","name":"run_command","rawInput":{"CommandLine":"exit 13","WaitMsBeforeAsync":5000,"toolSummary":"Run"},"status":"in_progress","kind":"execute"}`));
	auto cmdFailEvs = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_cmd_fail","status":"completed","rawOutput":{"output":"Command exited with code 7.\n\nNo output from the command.","exit_code":13},"content":[{"type":"content","content":{"type":"text","text":"Command exited with code 7.\n\nNo output from the command."}}]}`));
	assert(cmdFailEvs.length == 2);
	auto cmdFailComp = translatedEventAs!ItemCompletedEvent(cmdFailEvs[0].translated);
	auto cmdFailRes = translatedEventAs!ItemResultEvent(cmdFailEvs[1].translated);
	assert(cmdFailComp.is_error && cmdFailRes.is_error);
	assert(cmdFailRes.content.json == `""`);
	assert(cmdFailRes.tool_result.json == `{"exitCode":13}`);

	// Live run_command with exit_code 0 is not an error and still strips wrapper when name is omitted.
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_cmd_ok","name":"run_command","rawInput":{"CommandLine":"echo hi","WaitMsBeforeAsync":5000,"toolSummary":"Run"},"status":"in_progress","kind":"execute"}`));
	auto cmdOkEvs = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_cmd_ok","status":"completed","rawOutput":{"output":"Command exited with code 0.\n\nCommand output:\nhi\r\n","exit_code":0},"content":[{"type":"content","content":{"type":"text","text":"Command exited with code 0.\n\nCommand output:\nhi\r\n"}}]}`));
	assert(cmdOkEvs.length == 2);
	auto cmdOkComp = translatedEventAs!ItemCompletedEvent(cmdOkEvs[0].translated);
	auto cmdOkRes = translatedEventAs!ItemResultEvent(cmdOkEvs[1].translated);
	assert(!cmdOkComp.is_error && !cmdOkRes.is_error);
	assert(cmdOkRes.content.json == `"hi\n"`);
	assert(cmdOkRes.tool_result.json == `{"exitCode":0}`);

	// Cross-turn daemon/background run_command survives flushOpenItems() and completes
	// cleanly in a subsequent turn, while a duplicate terminal update still fails fast.
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_daemon","name":"run_command","rawInput":{"CommandLine":"sleep 4; printf daemon-result; exit 9","IsDaemon":true,"WaitMsBeforeAsync":100,"toolSummary":"Run"},"status":"in_progress","kind":"execute"}`));
	tr.flushOpenItems();
	tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_next_turn","name":"run_command","rawInput":{"CommandLine":"printf second","WaitMsBeforeAsync":5000,"toolSummary":"Run"},"status":"in_progress","kind":"execute"}`));
	auto daemonEvs = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_daemon","status":"completed","rawOutput":{"output":"Duration: 4s\nCommand exited with code 9.\n\nCommand output:\ndaemon-result","exit_code":9},"content":[{"type":"content","content":{"type":"text","text":"Duration: 4s\nCommand exited with code 9.\n\nCommand output:\ndaemon-result"}}]}`));
	assert(daemonEvs.length == 2);
	auto daemonComp = translatedEventAs!ItemCompletedEvent(daemonEvs[0].translated);
	auto daemonRes = translatedEventAs!ItemResultEvent(daemonEvs[1].translated);
	assert(daemonComp.item_id == "call_daemon" && daemonComp.is_error);
	assert(daemonRes.item_id == "call_daemon" && daemonRes.is_error);
	assert(daemonRes.content.json == `"daemon-result"`);
	assert(daemonRes.tool_result.json == `{"exitCode":9}`);
	assert(collectException(tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_daemon","status":"completed","rawOutput":"dup"}`))) !is null);
	auto nextTurnEvs = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_next_turn","status":"completed","rawOutput":{"output":"Command exited with code 0.\n\nCommand output:\nsecond","exit_code":0},"content":[{"type":"content","content":{"type":"text","text":"Command exited with code 0.\n\nCommand output:\nsecond"}}]}`));
	assert(nextTurnEvs.length == 2);
	assert(translatedEventAs!ItemResultEvent(nextTurnEvs[1].translated).content.json == `"second"`);

	// Replay of 1.5.23 run_command without structured rawOutput.exit_code falls back to text header.
	auto replayCmd = new AgyUpdateTranslator(true);
	auto replayCmdEvs = replayCmd.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_cmd_1523","name":"run_command","rawInput":{"CommandLine":"false"},"status":"completed","content":[{"type":"content","content":{"type":"text","text":"Created At: 2026-12-15T18:46:01Z\nCompleted At: 2026-12-15T18:46:01Z\nCommand exited with code 2.\n\nCommand output:\nboom\r\n"}}]}`));
	assert(replayCmdEvs.length == 3);
	auto replayCmdComp = translatedEventAs!ItemCompletedEvent(replayCmdEvs[1].translated);
	auto replayCmdRes = translatedEventAs!ItemResultEvent(replayCmdEvs[2].translated);
	assert(replayCmdComp.is_error && replayCmdRes.is_error);
	assert(replayCmdRes.content.json == `"boom\n"`);
	assert(replayCmdRes.tool_result.json == `{"exitCode":2}`);
}

@("AgyUpdateTranslator replays session/load user_message_chunk with is_replay")
unittest
{
	auto tr = new AgyUpdateTranslator(replayMode: true);
	auto evs = tr.translate(JSONFragment(
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Read hello.txt"}}`));
	assert(evs.length == 1);
	auto started = translatedEventAs!ItemStartedEvent(evs[0].translated);
	assert(started.item_type == "user_message" && started.text == "Read hello.txt" && started.is_replay);
	assert(started.content.length == 1 && started.content[0].type == "text"
		&& started.content[0].text == "Read hello.txt");
}

@("AgyUpdateTranslator separates a user row from the preceding turn boundary")
unittest
{
	enum assistant = `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"answer"}}`;
	enum user = `{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"follow up"}}`;
	enum empty = `{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":""}}`;
	foreach (replay; [false, true])
	{
		auto combined = new AgyUpdateTranslator(replay);
		auto separated = new AgyUpdateTranslator(replay);
		combined.translate(JSONFragment(assistant));
		separated.translate(JSONFragment(assistant));
		auto actual = combined.translate(JSONFragment(user));
		auto userUpdate = jsonParse!AcpSessionUpdate(user);
		auto emptyUpdate = jsonParse!AcpSessionUpdate(empty);
		auto expected = separated.flushOpenItems() ~ separated.userMessage(userUpdate, user);
		assert(actual.length == expected.length);
		foreach (i, event; actual)
			assert(event.translated == expected[i].translated);
		assert(separated.userMessage(emptyUpdate, empty).length == 0);
	}
}

@("Antigravity exposes fork capability only on whole sessions")
unittest
{
	auto agent = new AgyAgent;
	assert(agent.capabilities(TaskResourceKind.whole_session, ResourceLiveState.init).fork);
	assert(!agent.capabilities(TaskResourceKind.agy_subagent, ResourceLiveState.init).fork);
}

version (unittest) private string[] agyEventKinds(const TranslatedEvent[] events)
{
	string[] kinds;
	foreach (ref ev; events)
	{
		auto head = translatedEventHead(ev.translated);
		switch (head.type)
		{
		case "item/started":
			kinds ~= "started:" ~ translatedEventAs!ItemStartedEvent(ev.translated).item_type;
			break;
		case "item/delta":
			kinds ~= "delta";
			break;
		case "item/completed":
			kinds ~= "completed";
			break;
		case "item/result":
			kinds ~= "result";
			break;
		case "turn/stop":
			kinds ~= "stop";
			break;
		default:
			kinds ~= head.type;
			break;
		}
	}
	return kinds;
}

version (unittest) private string stripAgyMessageId(string json)
{
	enum key = `,"messageId":"`;
	auto pos = json.indexOf(key);
	if (pos < 0)
		return json;
	auto end = json.indexOf('"', pos + key.length);
	assert(end > 0);
	return json[0 .. pos] ~ json[end + 1 .. $];
}

@("AgyUpdateTranslator delimits live inference passes across 1.5.31 and 1.5.23 orderings")
unittest
{
	string shape(string json, bool withId)
	{
		return withId ? json : stripAgyMessageId(json);
	}

	TranslatedEvent[] feedAll(AgyUpdateTranslator tr, string[] updates, bool withId)
	{
		TranslatedEvent[] out_;
		foreach (u; updates)
			out_ ~= tr.translate(JSONFragment(shape(u, withId)));
		return out_;
	}

	foreach (withId; [true, false])
	{
		// Ordering 1: thought, text, usage, 2 parallel tools -> one row (no stop).
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			auto evs = feedAll(tr, [
				`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought 1 before parallel"},"messageId":"step-7"}`,
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Checking two things"},"messageId":"step-7"}`,
				`{"sessionUpdate":"usage_update","used":560,"size":100000,"_meta":{"antigravity":{"turnUsage":{"inputTokens":500,"outputTokens":60,"cachedReadTokens":0,"cachedWriteTokens":0,"thoughtTokens":10,"totalTokens":560}}}}`,
				`{"sessionUpdate":"tool_call","toolCallId":"fc_b1","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo p1"}}`,
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_b1","status":"completed","rawOutput":"p1"}`,
				`{"sessionUpdate":"tool_call","toolCallId":"fc_b2","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo p2"}}`,
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_b2","status":"completed","rawOutput":"p2"}`,
			], withId);
			assert(agyEventKinds(evs) == [
				"started:thinking", "delta",
				"completed", "started:text", "delta",
				"completed", "started:tool_use", "completed", "result",
				"started:tool_use", "completed", "result",
			]);
		}

		// Ordering 2: consecutive tool-only passes with usage between -> stop emitted on second tool_call, not usage.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":120,"size":100000}`)).length == 0);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call","toolCallId":"fc_a1","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo step1"}}`)))
				== ["started:tool_use"]);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_a1","status":"completed","rawOutput":"step1"}`)))
				== ["completed", "result"]);
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":280,"size":100000}`)).length == 0);
			enum fcA2 = `{"sessionUpdate":"tool_call","toolCallId":"fc_a2","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo step2"}}`;
			auto secondTool = tr.translate(JSONFragment(fcA2));
			assert(agyEventKinds(secondTool) == ["stop", "started:tool_use"]);
			assert(secondTool[0].raw == fcA2);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_a2","status":"completed","rawOutput":"step2"}`)))
				== ["completed", "result"]);
		}

		// Ordering 3: usage between text deltas of the same pass -> no stop.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			auto evs = feedAll(tr, [
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"final-1 "},"messageId":"step-8"}`,
				`{"sessionUpdate":"usage_update","used":415,"size":100000}`,
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"final-2"},"messageId":"step-8"}`,
			], withId);
			assert(agyEventKinds(evs) == ["started:text", "delta", "delta"]);
		}

		// Ordering 4: tool pass, then usage, thought, text -> one stop emitted with the thought, not at usage.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			feedAll(tr, [
				`{"sessionUpdate":"tool_call","toolCallId":"fc_b3","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo p3"}}`,
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_b3","status":"completed","rawOutput":"p3"}`,
			], withId);
			auto usageEvs = tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":933,"size":100000}`));
			assert(usageEvs.length == 0);
			auto thoughtJson = shape(
				`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought 3 final"},"messageId":"step-12"}`,
				withId);
			auto thoughtEvs = tr.translate(JSONFragment(thoughtJson));
			assert(agyEventKinds(thoughtEvs) == ["stop", "started:thinking", "delta"]);
			auto stopEv = translatedEventAs!TurnStopEvent(thoughtEvs[0].translated);
			assert(stopEv.model == "gemini-4-neon");
			assert(stopEv.usage == UsageInfo.init);
			assert(thoughtEvs[0].raw == thoughtJson);

			auto textEvs = tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nAll done B"},"messageId":"step-12"}`,
				withId)));
			assert(agyEventKinds(textEvs) == ["completed", "started:text", "delta"]);
		}

		// Ordering 5: text, usage, parallel tools -> no stop.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			auto evs = feedAll(tr, [
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Running two"},"messageId":"step-1"}`,
				`{"sessionUpdate":"usage_update","used":300,"size":100000}`,
				`{"sessionUpdate":"tool_call","toolCallId":"rf_1","name":"read_file","status":"in_progress","rawInput":{}}`,
				`{"sessionUpdate":"tool_call","toolCallId":"rf_2","name":"read_file","status":"in_progress","rawInput":{}}`,
			], withId);
			assert(agyEventKinds(evs) == ["started:text", "delta", "completed", "started:tool_use", "started:tool_use"]);
		}

		// Ordering 6: tool, update, tool with no usage (1.5.23 dedup limit) -> merged.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			auto evs = feedAll(tr, [
				`{"sessionUpdate":"tool_call","toolCallId":"fc_1","name":"run_command","status":"in_progress","rawInput":{}}`,
				`{"sessionUpdate":"tool_call_update","toolCallId":"fc_1","status":"completed","rawOutput":"ok"}`,
				`{"sessionUpdate":"tool_call","toolCallId":"fc_2","name":"run_command","status":"in_progress","rawInput":{}}`,
			], withId);
			assert(agyEventKinds(evs) == ["started:tool_use", "completed", "result", "started:tool_use"]);
		}

		// Ordering 7: backgrounded tool -> 1.5.31 yields 4 rows (3 intermediate stops);
		// 1.5.23 yields 3 rows (2 intermediate stops; passes 2+3 merge).
		// Usage updates emit nothing; each stop falls on the new pass's chunk; late bg_1 emits completed + result.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":120,"size":100000}`)).length == 0);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call","toolCallId":"bg_1","name":"run_command","status":"in_progress","rawInput":{}}`)))
				== ["started:tool_use"]);
			assert(agyEventKinds(tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Continuing"},"messageId":"step-3"}`,
				withId)))) == ["stop", "started:text", "delta"]);
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":230,"size":100000}`)).length == 0);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call","toolCallId":"ed_1","name":"edit_file","status":"in_progress","rawInput":{}}`)))
				== ["completed", "started:tool_use"]);
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"ed_1","status":"completed","rawOutput":"edited"}`)))
				== ["completed", "result"]);
			assert(agyEventKinds(tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Waiting"},"messageId":"step-5"}`,
				withId)))) == ["stop", "started:text", "delta"]);
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":310,"size":100000}`)).length == 0);
			auto lateBg = tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"bg_1","status":"completed","rawOutput":"bg done"}`));
			assert(agyEventKinds(lateBg) == ["completed", "result"]);
			assert(translatedEventAs!ItemCompletedEvent(lateBg[0].translated).item_id == "bg_1");
			assert(translatedEventAs!ItemResultEvent(lateBg[1].translated).item_id == "bg_1");
			assert(tr.translate(JSONFragment(`{"sessionUpdate":"usage_update","used":410,"size":100000}`)).length == 0);
			auto wakeUp = tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All finished"},"messageId":"step-7"}`,
				withId)));
			assert(agyEventKinds(wakeUp) == (withId
				? ["completed", "stop", "started:text", "delta"]
				: ["delta"]));
			assert(agyEventKinds(tr.flushOpenItems(UsageInfo(400, 50), `{"stopReason":"end_turn"}`))
				== ["completed", "stop"]);
		}

		// Ordering 8: session-start used:0 and between-prompt model-switch usage_update -> no stop.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			auto evs = feedAll(tr, [
				`{"sessionUpdate":"usage_update","used":0,"size":100000}`,
				`{"sessionUpdate":"tool_call","toolCallId":"t1","name":"run_command","status":"in_progress","rawInput":{}}`,
			], withId);
			assert(agyEventKinds(evs) == ["started:tool_use"]);
			auto flushed = tr.flushOpenItems(UsageInfo(10, 5), `{"raw":"r1"}`);
			assert(agyEventKinds(flushed) == ["stop"]);
			assert(translatedEventAs!TurnStopEvent(flushed[0].translated).usage == UsageInfo(10, 5));
			assert(flushed[0].raw == `{"raw":"r1"}`);
			// Second flush emits nothing, and openTools_ remains intact across flushOpenItems
			// so a background/daemon tool can complete between turns without opening a row.
			assert(tr.flushOpenItems().length == 0);
			assert(tr.hasOpenTool("t1"));
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","rawOutput":"late"}`)))
				== ["completed", "result"]);
			assert(!tr.hasOpenTool("t1"));
			assert(tr.flushOpenItems().length == 0);

			// Model switch usage_update after flush does not arm a boundary for the next tool_call.
			auto nextTurn = feedAll(tr, [
				`{"sessionUpdate":"usage_update","used":410,"size":200000}`,
				`{"sessionUpdate":"tool_call","toolCallId":"t2","name":"run_command","status":"in_progress","rawInput":{}}`,
			], withId);
			assert(agyEventKinds(nextTurn) == ["started:tool_use"]);
			// closeOpenRow also preserves openTools_.
			assert(agyEventKinds(tr.closeOpenRow()) == ["stop"]);
			assert(tr.hasOpenTool("t2"));
			assert(agyEventKinds(tr.translate(JSONFragment(
				`{"sessionUpdate":"tool_call_update","toolCallId":"t2","status":"completed","rawOutput":"after-close"}`)))
				== ["completed", "result"]);
			assert(!tr.hasOpenTool("t2"));
		}

		// Empty-text chunk after a tool -> no events, no boundary.
		{
			auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
			feedAll(tr, [
				`{"sessionUpdate":"tool_call","toolCallId":"t1","name":"run_command","status":"in_progress","rawInput":{}}`,
			], withId);
			auto emptyText = tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":""},"messageId":"step-9"}`,
				withId)));
			assert(emptyText.length == 0);
			auto emptyThought = tr.translate(JSONFragment(shape(
				`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":""},"messageId":"step-9"}`,
				withId)));
			assert(emptyThought.length == 0);
		}
	}

	// Turn result text resets at messageId boundary and on tool_call.
	{
		auto tr = new AgyUpdateTranslator(false, "gemini-4-neon");
		tr.translate(JSONFragment(
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"pass 1"},"messageId":"step-5"}`));
		tr.translate(JSONFragment(
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"pass 2"},"messageId":"step-7"}`));
		assert(tr.takeTurnResultText() == "pass 2");

		tr.translate(JSONFragment(
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"before tool"},"messageId":"step-9"}`));
		tr.translate(JSONFragment(
			`{"sessionUpdate":"tool_call","toolCallId":"t1","name":"run_command","status":"in_progress","rawInput":{}}`));
		assert(tr.takeTurnResultText().length == 0);
	}
}

@("AgyUpdateTranslator replays 1.5.31 and 1.5.23 session/load sequences with pass boundaries")
unittest
{
	enum replay1531 = [
		// Scenario A: two silent tool passes (merge on replay) then text
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Run SCENARIO_A"}}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_a1","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo step1"},"rawOutput":"step1"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_a2","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo step2"},"rawOutput":"step2"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All done A"},"messageId":"step-5"}`,
		// Scenario B: thought+text+2 parallel tools, thought+tool, thought+text
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Run SCENARIO_B"}}`,
		`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought 1 before parallel"},"messageId":"step-7"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Checking two things"},"messageId":"step-7"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_b1","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo p1"},"rawOutput":"p1"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_b2","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo p2"},"rawOutput":"p2"}`,
		`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought 2 after parallel"},"messageId":"step-10"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_b3","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo p3"},"rawOutput":"p3"}`,
		`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought 3 final"},"messageId":"step-12"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nAll done B"},"messageId":"step-12"}`,
		// Scenario C: fc_c1..3 merge on replay, then text
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Run SCENARIO_C"}}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_c1","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo fast"},"rawOutput":"fast"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_c2","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo slow"},"rawOutput":"slow"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_c3","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo after_parallel"},"rawOutput":"after_parallel"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All done C"},"messageId":"step-19"}`,
		// Scenario D: text+tool, text+tool, text
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Run SCENARIO_D"}}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"first pre-tool"},"messageId":"step-21"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_d1","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo d1"},"rawOutput":"d1"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nsecond pre-tool"},"messageId":"step-23"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"fc_d2","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo d2"},"rawOutput":"d2"}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nAll done D"},"messageId":"step-25"}`,
	];

	foreach (withId; [true, false])
	{
		auto tr = new AgyUpdateTranslator(replayMode: true);
		TranslatedEvent[] evs;
		foreach (u; replay1531)
			evs ~= tr.translate(JSONFragment(withId ? u : stripAgyMessageId(u)));
		evs ~= tr.flushOpenItems();

		assert(agyEventKinds(evs) == [
			// Scenario A
			"started:user_message",
			"started:tool_use", "completed", "result",
			"started:tool_use", "completed", "result",
			"stop", "started:text", "delta",
			"completed", "stop", "turn/result",
			// Scenario B
			"started:user_message",
			"started:thinking", "delta",
			"completed", "started:text", "delta",
			"completed", "started:tool_use", "completed", "result",
			"started:tool_use", "completed", "result",
			"stop", "started:thinking", "delta",
			"completed", "started:tool_use", "completed", "result",
			"stop", "started:thinking", "delta",
			"completed", "started:text", "delta",
			"completed", "stop", "turn/result",
			// Scenario C (fc_c1..3 merge)
			"started:user_message",
			"started:tool_use", "completed", "result",
			"started:tool_use", "completed", "result",
			"started:tool_use", "completed", "result",
			"stop", "started:text", "delta",
			"completed", "stop", "turn/result",
			// Scenario D
			"started:user_message",
			"started:text", "delta",
			"completed", "started:tool_use", "completed", "result",
			"stop", "started:text", "delta",
			"completed", "started:tool_use", "completed", "result",
			"stop", "started:text", "delta",
			"completed", "stop", "turn/result",
		]);
	}

	// 1.5.31 messageId change separates consecutive text passes on replay.
	{
		auto tr = new AgyUpdateTranslator(replayMode: true);
		TranslatedEvent[] evs;
		evs ~= tr.translate(JSONFragment(
			`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"bg"}}`));
		evs ~= tr.translate(JSONFragment(
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Waiting"},"messageId":"step-5"}`));
		evs ~= tr.translate(JSONFragment(
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done"},"messageId":"step-7"}`));
		evs ~= tr.flushOpenItems();
		assert(agyEventKinds(evs) == [
			"started:user_message",
			"started:text", "delta",
			"completed", "stop", "started:text", "delta",
			"completed", "stop", "turn/result",
		]);
	}

	// A replayed user turn with no assistant output yields no stop and no turn/result.
	{
		auto tr = new AgyUpdateTranslator(replayMode: true);
		auto evs = tr.translate(JSONFragment(
			`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"unanswered"}}`));
		evs ~= tr.flushOpenItems();
		assert(agyEventKinds(evs) == ["started:user_message"]);
	}
}

@("AgyAgent resolves model specs and honors aliases")
unittest
{
	auto agent = new AgyAgent;
	assert(agent.driver == AgentDriver.agy);
	assert(agent.supportsLiveModelChange);
	assert(agent.supportsDeveloperPrompt);
	assert(agent.resolveModelSpec("small").model == "gemini-4-hydrogen");
	assert(agent.resolveModelSpec("large").model == "gemini-4-neon");
	assert(agent.resolveModelSpec("claude-opus-5-5").model == "claude-opus-5-5");

	agent.setModelAliases(["large": ModelSpec(ModelSpecFields("claude-opus-5-5", "high"))]);
	auto spec = agent.resolveModelSpec("large");
	assert(spec.model == "claude-opus-5-5" && spec.effort == "high");
}

@("Antigravity discovers native transcripts and uses the first user request as the title")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : write;

	auto dir = TestDir("agy-import");
	auto logs = buildPath(dir.path, "brain", "session", ".system_generated", "logs");
	mkdirRecurse(logs);
	auto fullLog = buildPath(logs, "transcript_full.jsonl");
	auto shortLog = buildPath(logs, "transcript.jsonl");
	write(shortLog, `{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Legacy title"}` ~ "\n");
	auto profile = NativeHistoryProfile(AgentDriver.agy, dir.path, true);
	auto agent = new AgyAgent;
	auto sessions = agent.enumerateAllSessions(profile);
	assert(sessions.length == 1 && sessions[0].exactHistoryPath == shortLog);
	assert(agent.readSessionMeta(sessions[0]).title == "Legacy title");

	write(fullLog, `{"type":"OTHER"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"[SYSTEM: Session start]"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\n[SYSTEM: Session start: agentic]\n\n[TASK DESCRIPTION]\nInstructions\n\n[END TASK DESCRIPTION]\n\n[TASK PROMPT]\nFirst prompt\n\n[/SYSTEM]\n</USER_REQUEST>"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Later prompt"}
`);
	sessions = agent.enumerateAllSessions(profile);
	assert(sessions.length == 1 && sessions[0].sessionId == "session"
		&& sessions[0].exactHistoryPath == fullLog);
	auto meta = agent.readSessionMeta(sessions[0]);
	assert(meta.hasMessages && meta.title == "First prompt");
}

@("Antigravity is unavailable only when the effective environment requests ADC")
unittest
{
	import cydo.foundation.testing : ScopedEnv;

	auto hostEnv = ScopedEnv(["AGY_ADC_AUTH": "1"]);
	auto agent = new AgyAgent;
	ResolvedSandbox sandbox;
	enum reason = "Antigravity requires Google account sign-in. Remove AGY_ADC_AUTH from this agent's environment.";
	assert(agent.unavailableReason(sandbox) == reason);
	sandbox.isolate_environment = true;
	assert(agent.unavailableReason(sandbox) is null);
	sandbox.env["AGY_ADC_AUTH"] = "1";
	assert(agent.unavailableReason(sandbox) == reason);
	sandbox.env["AGY_ADC_AUTH"] = "";
	foreach (key; ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
		"GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION"])
		sandbox.env[key] = "fixture";
	assert(agent.unavailableReason(sandbox) is null);
}

@JSONPartial private struct AgyUsageBucket
{
	string id;
	string window;
	double remaining_fraction;
	string reset_time;
}

@JSONPartial private struct AgyUsageGroup
{
	string name;
	AgyUsageBucket[] buckets;
}

@JSONPartial private struct AgyUsageData
{
	AgyUsageGroup[] groups;
}

@JSONPartial private struct AgyUsageCommand
{
	string name;
	AgyUsageData data;
}

@JSONPartial private struct AgyUsageEnvelope
{
	AgyUsageCommand command;
}

static assert(isOwnedJson!PlanUsageReport);

/// Parse a successful `agy usage --json` response. A signed-out CLI exits
/// unsuccessfully, so the subprocess handler rejects before parsing.
PlanUsageReport parseAgyUsageReport(string json)
{
	import core.time : hours, days;
	import std.datetime : SysTime;

	auto env = jsonParse!AgyUsageEnvelope(json);
	enforce(env.command.name == "usage", "Unexpected agy usage response");
	enforce(env.command.data.groups.length > 0, "Antigravity usage response has no quota families");

	PlanUsageReport report;
	bool[string] seen;
	foreach (ref group; env.command.data.groups)
	{
		enforce(group.name.length > 0 && group.buckets.length > 0,
			"Antigravity quota family omitted its name or buckets");
		foreach (ref bucket; group.buckets)
		{
			enforce(bucket.id.length > 0,
				"Antigravity quota bucket omitted its ID");
			enforce(bucket.id !in seen, "Duplicate Antigravity quota bucket: " ~ bucket.id);
			seen[bucket.id] = true;
			enforce(bucket.window == "5h" || bucket.window == "weekly",
				"Unknown Antigravity quota window: " ~ bucket.window);
			enforce(bucket.remaining_fraction >= 0.0 && bucket.remaining_fraction <= 1.0,
				"Antigravity quota remaining fraction is out of range: " ~ bucket.id);

			const weekly = bucket.window == "weekly";
			auto row = PlanUsageRow(id: "model:" ~ bucket.id,
				label: group.name ~ (weekly ? " (Week)" : " (5h)"),
				measure: PlanUsageMeasure(PlanUsageMeasureKind.percent,
					Nullable!double((1.0 - bucket.remaining_fraction) * 100.0)),
				period: Nullable!Duration(weekly ? 7.days : 5.hours));
			// Buckets of an unrecognized family apply to every model.
			if (bucket.id.startsWith("gemini-"))
				row.models = ["gemini"];
			else if (bucket.id.startsWith("3p-"))
				row.models = ["3p"];
			if (bucket.reset_time.length > 0)
				row.resetsAt = SysTime.fromISOExtString(bucket.reset_time).toUnixTime!long;
			report.rows ~= row;
		}
	}
	report.complete = true;
	return report;
}

@("Antigravity quota buckets are usage rows labeled by family")
unittest
{
	import core.time : Duration, days, hours;
	import std.array : replace;
	import std.exception : assertThrown;
	import std.math : isClose;
	import std.datetime : SysTime;
	import std.algorithm : map;
	import std.array : array;

	enum sample = `{
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Gemini Models",
						"buckets": [
							{"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.90, "reset_time": "2026-12-09T21:07:34Z"},
							{"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.95, "reset_time": "2026-12-04T00:53:19Z"}
						]
					},
					{
						"name": "Claude and GPT models",
						"buckets": [
							{"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1},
							{"id": "3p-5h", "window": "5h", "remaining_fraction": 1}
						]
					}
				]
			}
		}
	}`;

	auto report = parseAgyUsageReport(sample);
	assert(report.complete && report.rows.length == 4);
	assert(report.rows.map!(row => row.id).array ==
		["model:gemini-weekly", "model:gemini-5h", "model:3p-weekly", "model:3p-5h"]);
	assert(report.rows.map!(row => row.period.get).array == [7.days, 5.hours, 7.days, 5.hours]);
	assert(report.rows.map!(row => row.models.get).array ==
		[["gemini"], ["gemini"], ["3p"], ["3p"]]);
	foreach (ref row; report.rows)
		assert(row.measure.kind == PlanUsageMeasureKind.percent);
	assert(report.rows[0].label == "Gemini Models (Week)");
	assert(report.rows[1].label == "Gemini Models (5h)");
	assert(report.rows[2].label == "Claude and GPT models (Week)");
	assert(report.rows[3].label == "Claude and GPT models (5h)");
	assert(isClose(report.rows[0].measure.utilization.get, 10.0));
	assert(isClose(report.rows[1].measure.utilization.get, 5.0));
	assert(report.rows[0].resetsAt.get == SysTime.fromISOExtString("2026-12-09T21:07:34Z").toUnixTime!long);
	assert(report.rows[1].resetsAt.get == SysTime.fromISOExtString("2026-12-04T00:53:19Z").toUnixTime!long);
	foreach (ref window; report.rows[2 .. $])
	{
		assert(isClose(window.measure.utilization.get, 0.0));
		assert(window.resetsAt.isNull);
	}

	auto unknown = parseAgyUsageReport(sample.replace(`"3p-`, `"other-`));
	assert(unknown.rows[2].models.isNull && unknown.rows[3].models.isNull);

	assertThrown!Exception(parseAgyUsageReport(sample.replace(`"name": "usage"`, `"name": "other"`)));
}

@("Antigravity usage rejects incomplete or invalid quota reports")
unittest
{
	import std.exception : collectException;
	import std.json : JSONValue, parseJSON;

	enum sample = `{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[
		{"id":"gemini-5h","window":"5h","remaining_fraction":0.95,"reset_time":"2026-12-04T00:53:19Z"}
	]}]}}}`;
	assert(parseAgyUsageReport(sample).rows.length == 1);
	JSONValue[] empty;

	foreach (field; ["groups", "buckets"])
	{
		auto json = parseJSON(sample);
		auto data = &json["command"]["data"];
		auto owner = field == "groups" ? data : &(*data)["groups"][0];
		owner.object.remove(field);
		assert(collectException(parseAgyUsageReport(json.toString)) !is null, "missing " ~ field);
		(*owner)[field] = JSONValue(empty);
		assert(collectException(parseAgyUsageReport(json.toString)) !is null, "empty " ~ field);
	}

	foreach (field; ["id", "window", "remaining_fraction"])
	{
		auto json = parseJSON(sample);
		json["command"]["data"]["groups"][0]["buckets"][0].object.remove(field);
		assert(collectException(parseAgyUsageReport(json.toString)) !is null, "missing " ~ field);
	}

	auto json = parseJSON(sample);
	auto bucket = &json["command"]["data"]["groups"][0]["buckets"][0];
	(*bucket)["window"] = JSONValue("daily");
	assert(collectException(parseAgyUsageReport(json.toString)) !is null, "unsupported window");
	(*bucket)["window"] = JSONValue("5h");
	foreach (fraction; [-0.01, 1.01])
	{
		(*bucket)["remaining_fraction"] = JSONValue(fraction);
		assert(collectException(parseAgyUsageReport(json.toString)) !is null, json.toString);
	}
}

@("selectAgyPermissionOption requires an option matching the permission decision")
unittest
{
	AcpPermissionRequest.Option[] opts = [
		AcpPermissionRequest.Option("allow-1", "allow_once", "Allow once"),
		AcpPermissionRequest.Option("deny-1", "reject_once", "Reject once"),
	];
	auto allowRes = selectAgyPermissionOption(opts, true);
	assert(allowRes.outcome.outcome == "selected" && allowRes.outcome.optionId == "allow-1");
	auto denyRes = selectAgyPermissionOption(opts, false);
	assert(denyRes.outcome.outcome == "selected" && denyRes.outcome.optionId == "deny-1");
	import std.exception : assertThrown;
	assertThrown(selectAgyPermissionOption(opts[0 .. 1], false));
	assertThrown(selectAgyPermissionOption(opts[1 .. $], true));
	opts[0].optionId = null;
	assertThrown(selectAgyPermissionOption(opts, true));
}

private string parseDbusUnixSocketPath(string address)
{
	enum prefix = "unix:path=";
	auto start = address.indexOf(prefix);
	if (start < 0)
		return null;
	auto rest = address[start + prefix.length .. $];
	auto comma = rest.indexOf(',');
	if (comma >= 0)
		rest = rest[0 .. comma];
	auto semi = rest.indexOf(';');
	if (semi >= 0)
		rest = rest[0 .. semi];
	return rest.startsWith("/") ? rest : null;
}

@("parseDbusUnixSocketPath extracts absolute unix:path socket addresses")
unittest
{
	assert(parseDbusUnixSocketPath("unix:path=/run/user/1000/bus") == "/run/user/1000/bus");
	assert(parseDbusUnixSocketPath("unix:path=/run/user/1000/bus,guid=abc") == "/run/user/1000/bus");
	assert(parseDbusUnixSocketPath("unix:abstract=/tmp/dbus-123") is null);
	assert(parseDbusUnixSocketPath("") is null);
}

version (unittest) import cydo.foundation.testing : TestDir;

version (linux) version (unittest)
private void assertAgyBrowserInChild(bool isolated, bool bubblewrap = false, string inherited = null)
{
	import cydo.foundation.platform.process : resolveSpawnExecutable;
	import cydo.foundation.testing : HangGuard, ScopedEnv;
	import std.conv : octal;
	import std.file : readText, setAttributes, write;

	auto scratch = TestDir("agy-browser");
	auto ambient = ScopedEnv(["BROWSER": inherited]);
	auto executable = buildPath(scratch.path, "browser-probe");
	write(executable, "#!" ~ resolveSpawnExecutable("sh") ~ " -e\n" ~ q"SH
		printf '%s' "${BROWSER-unset}" > browser-value
		for result in '{"protocolVersion":1}' '{}'; do
			IFS= read -r request
			id=${request#*'"id":'}
			id=${id%%[!0-9]*}
			printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$result"
		done
		while IFS= read -r line; do :; done
SH");
	setAttributes(executable, octal!700);

	LinuxLaunchRecipe recipe;
	if (bubblewrap)
		recipe.bwrapArgs = [resolveSpawnExecutable("bwrap"), "--dev-bind", "/", "/"];
	const isolation = !isolated ? LaunchIsolation.windowsNative
		: bubblewrap ? LaunchIsolation.bubblewrap : LaunchIsolation.disabledByConfig;

	foreach (configured; [false, true])
	{
		enum browser = "configured browser=fixture";
		auto spec = ProcessSpec(cwd: scratch.path, replaceEnvironment: isolated);
		if (configured)
			spec.env["BROWSER"] = browser;
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.agy, scratch.sub("profile")),
			spec: spec, executable: executable, recipe: recipe, isolation: isolation).launch;
		auto handler = new TestAcpSessionHandler;
		auto server = spawnAgyAcp(launch, handler, "agy-browser", "Antigravity");
		auto guard = HangGuard("Antigravity browser probe", { server.kill(); });
		scope (exit) guard.cancel();
		server.onReady({ server.shutdown(); }, (error) { server.shutdown(); });
		server.onReaped = { guard.cancel(); };
		socketManager.loop();
		guard.assertNotFired();
		assert(handler.startupErrors.length == 0, to!string(handler.startupErrors));
		assert(handler.exits == [0], to!string(handler.exits));
		assert(readText(buildPath(scratch.path, "browser-value")) == (configured ? browser : "false"));
	}
}

version (linux)
@("Antigravity's direct and env-isolated children default BROWSER to false and honor configuration")
unittest
{
	assertAgyBrowserInChild(false);
	assertAgyBrowserInChild(false, false, "inherited-browser");
	assertAgyBrowserInChild(true);
}

version (linux)
@("Antigravity's Bubblewrap child defaults BROWSER to false and honors configuration")
unittest
{
	import cydo.foundation.testing : externalTestsEnabled;

	if (externalTestsEnabled("Antigravity BROWSER in real bwrap"))
		assertAgyBrowserInChild(true, true);
}

version (linux)
@("Antigravity's environment reaches the child only through the environment descriptor")
unittest
{
	import cydo.runtime.launch.invocation : lowerInvocation, SetupPhase;
	import std.algorithm : canFind, find, splitter;
	import std.file : read, thisExePath;

	enum marker = "sentinel-agy-env";
	auto scratch = TestDir("agy-launcher-env");
	foreach (bubblewrap; [false, true])
	{
		LinuxLaunchRecipe recipe;
		if (bubblewrap)
			recipe.bwrapArgs = [thisExePath()];
		auto spec = ProcessSpec(cwd: scratch.path, env: ["CYDO_TEST_TOKEN": marker]);
		auto launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.agy, scratch.sub("profile")),
			spec: spec, recipe: recipe, isolation: bubblewrap
				? LaunchIsolation.bubblewrap : LaunchIsolation.disabledByConfig).launch;

		auto phase = SetupPhase.preparing;
		auto lowered = lowerInvocation(agyInvocation(launch, ["/bin/true"],
				driverEnv: [EnvironmentEntry("ANTIGRAVITY_APP_DATA_DIR", "/disposable-profile")]),
			ProcessSpec.init.stdin, ProcessSpec.init.stdout, ProcessSpec.init.stderr, phase);
		scope (exit) lowered.closeReportPipes();

		assert(lowered.process.env.length == 0, to!string(lowered.process.env.keys));
		auto argv = lowered.process.argv;
		foreach (arg; argv)
			assert(!arg.canFind(marker), arg);
		auto envFd = argv.find("--env-fd")[1];
		auto records = (cast(string) read("/proc/self/fd/" ~ envFd)).splitter('\0');
		assert(records.canFind("CYDO_TEST_TOKEN=" ~ marker));
		assert(records.canFind("BROWSER=false"));
		assert(records.canFind("ANTIGRAVITY_APP_DATA_DIR=/disposable-profile"));
	}
}

version (linux) version (unittest) package(cydo)
void attachAgyUsageScopeFixture(AgySession session, string root, string path, void delegate() onAttached)
{
	import cydo.agent.process : attachMemoryScopeFixture;

	attachMemoryScopeFixture(__traits(getMember, session.server_, "process"), root, path, onAttached);
}

version (linux)
@("Antigravity publishes busy on held reap before exit")
unittest
{
	import cydo.agent.process : FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.file : mkdir, write;

	auto scratch = TestDir("agy-held-reap");
	enum scopePath = "/run-agy.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");

	auto profileRoot = buildPath(scratch.path, "profile");
	mkdirRecurse(profileRoot);
	auto launch = testLaunch(profile: NativeHistoryProfile(root: profileRoot),
		spec: ProcessSpec(cwd: scratch.path)).launch;
	auto fixture = new FixtureProcessCleanup;
	auto agent = new AgyAgent;
	agent.spawnWorkerForTest_ = (AcpWorkerHandler handler) {
		AcpStartOptions options;
		options.initializeParams.protocolVersion = 1;
		auto server = new AcpProcess(SpawnInvocation.wrappedForTest([], ["sh", "-ec", q"SH
			reply() {
				id=${request#*'"id":'}
				id=${id%%[!0-9]*}
				test -n "$id"
				printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$1"
			}
			IFS= read -r request
			case "$request" in *'"method":"initialize"'*) reply '{"protocolVersion":1}' ;; *) exit 10 ;; esac
			IFS= read -r request
			case "$request" in *'"method":"session/new"'*) reply '{"sessionId":"fixture-session"}' ;; *) exit 11 ;; esac
			while IFS= read -r line; do :; done
SH", "agy-peer"]), null, launch.workDir, "agy-peer", handler, options);
		fixture.capture(__traits(getMember, server, "process"), false);
		return server;
	};
	auto session = cast(AgySession) agent.createSession(1, null, launch);
	auto guard = HangGuard("Antigravity held reap", &fixture.kill);
	scope (exit) guard.cancel();
	session.onWorkerSpawned = { attachAgyUsageScopeFixture(session, scratch.path, scopePath, {}); };

	InputState[] changes;
	int[] exits;
	bool heldReaped, publishedHeldReap;
	auto lastInputState = session.inputState;
	session.onPublishedStateChanged = {
		publishedHeldReap |= session.frozen && !session.canKill;
		const state = session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		changes ~= state;
	};
	session.onNativeSessionPersisted = (string) {
		onNextTick(socketManager, {
			assert(session.inputState == InputState.ready);
			session.setFrozen(true);
			fixture.kill();
		});
	};
	session.onHeldReaped = {
		assert(session.frozen && session.alive && exits.length == 0);
		assert(session.inputState == InputState.busy && publishedHeldReap);
		assert(changes == [InputState.ready, InputState.busy], "Expected busy notification while reads are held");
		heldReaped = true;
		session.setFrozen(false);
	};
	session.onExit = (int status) { exits ~= status; guard.cancel(); };
	socketManager.loop();
	guard.assertNotFired();
	assert(heldReaped && exits == [-9]);
}

version (linux)
@("Antigravity reports kernel task memory kill attribution during exit")
unittest
{
	import core.sys.posix.signal : SIGKILL;
	import cydo.agent.process : FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : MemoryKill, MemoryKiller;
	import std.file : mkdir, write;

	auto scratch = TestDir("agy-memory-kill");
	enum scopePath = "/run-agy.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	auto events = dir ~ "/memory.events.local";
	write(events, "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");

	auto profileRoot = buildPath(scratch.path, "profile");
	mkdirRecurse(profileRoot);
	auto launch = testLaunch(profile: NativeHistoryProfile(root: profileRoot),
		spec: ProcessSpec(cwd: scratch.path)).launch;
	auto fixture = new FixtureProcessCleanup;
	auto agent = new AgyAgent;
	agent.spawnWorkerForTest_ = (AcpWorkerHandler handler) {
		auto worker = new AcpProcess(SpawnInvocation.wrappedForTest([], ["sh", "-ec",
			"while read request; do :; done"]), null, launch.workDir, "agy-peer", handler);
		fixture.capture(__traits(getMember, worker, "process"), false);
		return worker;
	};
	auto session = cast(AgySession) agent.createSession(1, null, launch);
	auto guard = HangGuard("Antigravity attributed process exit", &fixture.kill);
	scope (exit) guard.cancel();
	session.onWorkerSpawned = {
		attachAgyUsageScopeFixture(session, scratch.path, scopePath, {
			write(events, "oom 1\noom_kill 1\n");
			fixture.kill();
		});
	};

	int[] exits;
	session.onExit = (int status) {
		guard.cancel();
		exits ~= status;
		assert(status == -SIGKILL);
		const attribution = session.memoryKill;
		assert(!attribution.isNull, "Expected kernel task memory kill attribution in onExit");
		assert(attribution.get == MemoryKill(MemoryKiller.kernelTaskLimit, 1));
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(exits == [-SIGKILL]);
}

@("Ready Antigravity writes the prompt before End can close input")
unittest
{
	auto dir = TestDir("agy-ready-write");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	assert(!f.session.startupSettled);
	f.reply(`{"sessionId":"X"}`);
	assert(f.session.inputState == InputState.ready && f.session.startupSettled);
	f.session.sendMessage([ContentBlock("text", "first sealed prompt")], "probe-id").ignoreResult();
	const writesAtReturn = f.methods.dup;
	f.session.end(EndMode.finishTurn);
	f.conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`);
	f.finish();
	assert(f.exits.length == 1 && f.session.startupSettled);
	assert(writesAtReturn == ["session/new", "session/prompt"]);
}

version (unittest) package(cydo) final class AgyLifecycleFixture
{
	import core.sys.posix.fcntl : O_RDWR, open;
	import core.sys.posix.unistd : close;

	ProcessLaunch launch;
	AgyAgent agent;
	FakeAcpConnection conn, historyConn, oneShotConn, forkConn;
	AcpProcess server, historyServer, oneShotServer, forkServer;
	AgentSession session;
	int[] exits;
	EndingCause[] endings;
	TranslatedEvent[] events;
	TypeInfo_Class[] spawns;

	this(string path, bool handshake = false, bool exitOnRetire = true)
	{
		auto profileRoot = buildPath(path, "profile");
		mkdirRecurse(profileRoot);
		launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.agy, profileRoot),
			spec: ProcessSpec(cwd: path)).launch;
		agent = new AgyAgent;
		agent.spawnWorkerForTest_ = (AcpWorkerHandler handler) {
			auto peer = new FakeAcpConnection;
			AcpStartOptions options;
			options.authMethodId = "oauth-personal";
			auto process = makeTestAcpProcess(peer, handler, options, handshake, exitOnRetire);
			if (cast(AgySession) handler)
			{
				spawns ~= typeid(AgySession);
				conn = peer;
				server = process;
			}
			else if (cast(AgyOneShotHandler) handler)
			{
				spawns ~= typeid(AgyOneShotHandler);
				oneShotConn = peer;
				oneShotServer = process;
			}
			else if (cast(AgyHistoryForkHandler) handler)
			{
				spawns ~= typeid(AgyHistoryForkHandler);
				forkConn = peer;
				forkServer = process;
			}
			else
			{
				assert(cast(AgyHistoryLoadHandler) handler !is null);
				spawns ~= typeid(AgyHistoryLoadHandler);
				historyConn = peer;
				historyServer = process;
			}
			return process;
		};
	}

	void assertWritesComplete()
	{
		foreach (peer; [conn, historyConn, oneShotConn, forkConn])
			if (peer !is null)
				peer.assertWriteComplete();
	}

	void start(string resume = null, string overlay = null, string policy = "default", string effort = null)
	{
		SessionConfig config;
		config.appendSystemPrompt = overlay;
		config.permissions.policy = policy;
		config.effort = effort;
		session = agent.createSession(1, resume, launch, config);
		session.onExit = (int status) { exits ~= status; };
		session.onEnding = (EndingCause cause, string) { endings ~= cause; };
		session.onOutput = (TranslatedEvent event) { events ~= event; };
	}

	int takeLock()
	{
		import core.sys.linux.sys.file : flock, LOCK_EX, LOCK_NB;
		import core.sys.posix.fcntl : O_CREAT;
		import std.conv : octal;
		import std.string : toStringz;

		auto path = buildPath(ensureAgyLockDirectory(launch.nativeHistoryProfile.root), "task-1.lock");
		auto fd = open(path.toStringz, O_RDWR | O_CREAT, octal!600);
		assert(fd >= 0);
		if (flock(fd, LOCK_EX | LOCK_NB) != 0)
		{
			close(fd);
			return -1;
		}
		return fd;
	}

	void confirmExit(int status) { server.confirmedExit(status); }
	void reapBeforeExit() { server.reapBeforeExitForTest(); }

	void assertLeaseFree()
	{
		auto fd = takeLock();
		assert(fd >= 0);
		close(fd);
	}

	string[] methods(FakeAcpConnection peer = null)
	{
		import ae.utils.jsonrpc : JsonRpcRequest;
		import cydo.foundation.json : SerializedObject;
		string[] result;
		foreach (line; (peer is null ? conn : peer).sent)
		{
			auto packet = jsonParse!(SerializedObject!(immutable char))(line);
			if ("method" in packet)
				result ~= packet.deserializeTo!JsonRpcRequest().method;
		}
		return result;
	}

	/// Every native readiness change must be sampled by the time work drains.
	void assertNativeHistorySampled()
	{
		auto owner = cast(AgySession) session;
		if (owner is null)
			return;
		const published = AgySession.NativeHistoryState(owner.nativeHistoryIdle,
			owner.nativeHistoryTreeIdle, owner.nativeUndoScopeBound);
		assert(published == owner.sampleNativeHistory(),
			format("Unsampled native history: published %s, live %s", published, owner.sampleNativeHistory()));
	}

	private static void drainLoop() { socketManager.loop(); }

	void reply(string result = "{}", FakeAcpConnection peer = null, bool error = false,
		void function() drain = &drainLoop)
	{
		import ae.utils.jsonrpc : JsonRpcRequest;
		import cydo.foundation.json : SerializedObject;
		peer = peer is null ? conn : peer;
		foreach_reverse (line; peer.sent)
		{
			auto packet = jsonParse!(SerializedObject!(immutable char))(line);
			if (!("method" in packet))
				continue;
			auto request = packet.deserializeTo!JsonRpcRequest();
			if (!request.isNotification)
			{
				peer.feed(format(`{"jsonrpc":"2.0","id":%s,"%s":%s}`,
					toJson(request.id), error ? "error" : "result", result));
				drain();
				assertNativeHistorySampled();
				return;
			}
		}
		assert(false, "No request to reply to");
	}

	string replyTo(long id, string body, bool error = false)
	{
		auto raw = format(`{"jsonrpc":"2.0","id":%s,"%s":%s}`, id, error ? "error" : "result", body);
		conn.feed(raw);
		socketManager.loop();
		assertNativeHistorySampled();
		return raw;
	}

	string sentLine(long id)
	{
		import cydo.foundation.json : SerializedObject;
		foreach (line; conn.sent)
		{
			auto packet = jsonParse!(SerializedObject!(immutable char))(line);
			if ("method" in packet && "id" in packet && packet["id"].deserializeTo!long() == id)
				return line;
		}
		assert(false, format("No request sent for id %s", id));
	}

	long[] promptIds()
	{
		import cydo.foundation.json : SerializedObject;
		long[] ids;
		foreach (line; conn.sent)
		{
			auto packet = jsonParse!(SerializedObject!(immutable char))(line);
			if ("method" in packet && packet["method"].deserializeTo!string() == "session/prompt")
				ids ~= packet["id"].deserializeTo!long();
		}
		return ids;
	}

	void finish(void function() drain = &drainLoop)
	{
		assert(methods()[$ - 1] == "session/close");
		assert(!server.dead);
		reply(drain: drain);
		assert(server.state == AcpProcess.State.dead && exits.length == 1);
		assertLeaseFree();
	}

	string update(string id)
	{
		enum payload = `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"old reply"}}`;
		auto raw = format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":%s}}`,
			id, payload);
		conn.feed(raw);
		socketManager.loop();
		assertNativeHistorySampled();
		return raw;
	}

	TranslatedEvent[] published(string type)
	{
		TranslatedEvent[] result;
		foreach (event; events)
			if (translatedEventHead(event.translated).type == type)
				result ~= event;
		return result;
	}

	Promise!DriverHistory read(AgentSession delegate() owner)
	{
		const(bool[string]) turnIds() { return null; }
		return agent.loadHistory("R", launch.nativeHistoryProfile, owner, &turnIds,
			() => resolve(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.wait, launch, SessionConfig.init)));
	}
}

@("Antigravity rejects invalid fork anchors before spawning a worker")
unittest
{
	auto dir = TestDir("agy-fork-invalid-anchor");
	auto f = new AgyLifecycleFixture(dir.path);
	foreach (boundary; [
		HistoryBoundary("before:", HistoryBoundaryKind.user),
		HistoryBoundary("through:", HistoryBoundaryKind.agent_turn),
		HistoryBoundary("step-7", HistoryBoundaryKind.user),
		HistoryBoundary("through:step-7", HistoryBoundaryKind.user),
		HistoryBoundary("before:step-7", HistoryBoundaryKind.agent_turn),
		HistoryBoundary("before:step-7", HistoryBoundaryKind.provisional_user),
	])
	{
		Exception failure;
		f.agent.coldForkHistory("source", boundary, f.launch).then(
			(string) { assert(false, "Unexpected fork"); },
			(Exception error) { failure = error; }).ignoreResult();
		socketManager.loop();
		assert(failure !is null && failure.msg.startsWith("Invalid Antigravity fork"), boundary.anchor);
		assert(f.spawns.length == 0, "Invalid anchor spawned a worker: " ~ boundary.anchor);
	}
}

@("Antigravity forks at either boundary while the task lock is held and waits for reap")
unittest
{
	import core.sys.posix.unistd : close;
	import std.json : JSONValue, parseJSON;

	foreach (boundary; [
		HistoryBoundary("before:step-7", HistoryBoundaryKind.user),
		HistoryBoundary("through:step-7", HistoryBoundaryKind.agent_turn),
	])
	{
		auto dir = TestDir("agy-fork-lock");
		auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		auto lock = f.takeLock();
		assert(lock >= 0);
		scope (exit) close(lock);

		string forked;
		f.agent.coldForkHistory("source", boundary, f.launch).then(
			(string id) { forked = id; },
			(Exception error) { assert(false, error.msg); }).ignoreResult();
		socketManager.loop();
		assert(f.spawns == [typeid(AgyHistoryForkHandler)]);
		assert(f.methods(f.forkConn) == ["session/fork"]);
		auto params = parseJSON(f.forkConn.sent[0])["params"];
		auto expected = parseJSON(`{"sessionId":"source","cwd":"","mcpServers":[],"_meta":{"jetbrains":{"air":{"fork":{"messageId":"step-7"}}}}}`);
		expected["cwd"] = JSONValue(f.launch.workDir);
		assert(params == expected, params.toString());

		f.reply(`{"sessionId":"forked"}`, f.forkConn);
		assert(forked is null && f.forkServer.state == AcpProcess.State.retiring);
		f.forkServer.confirmedExit(0);
		socketManager.loop();
		assert(forked == "forked" && f.forkServer.state == AcpProcess.State.dead);
		assert(f.takeLock() == -1);
	}
}

@("Antigravity rejects a same-ID or failed fork reply after the worker is reaped")
unittest
{
	import std.algorithm : endsWith;

	foreach (rpcError; [false, true])
	{
		auto dir = TestDir("agy-fork-failed-reply");
		auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		Exception failure;
		f.agent.coldForkHistory("source", HistoryBoundary("through:step-7", HistoryBoundaryKind.agent_turn),
			f.launch).then((string) { assert(false, "Unexpected fork"); },
			(Exception error) { failure = error; }).ignoreResult();
		socketManager.loop();

		f.reply(rpcError ? `{"code":-32602,"message":"unknown cut"}` : `{"sessionId":"source"}`,
			f.forkConn, error: rpcError);
		assert(failure is null && f.forkServer.state == AcpProcess.State.retiring);
		f.forkServer.confirmedExit(0);
		socketManager.loop();
		assert(failure !is null && f.forkServer.state == AcpProcess.State.dead);
		if (rpcError)
			assert(failure.msg.endsWith("unknown cut"));
		else
			assert(failure.msg == "Antigravity fork did not return a new session ID");
	}
}

@("Antigravity waits for reap and preserves the empty fork ID protocol error when cleanup fails")
unittest
{
	auto dir = TestDir("agy-fork-empty-id");
	auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
	scope (exit) f.assertWritesComplete();
	Exception failure;
	f.agent.coldForkHistory("source", HistoryBoundary("through:step-7", HistoryBoundaryKind.agent_turn),
		f.launch).then((string) { assert(false, "Unexpected fork"); },
		(Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();

	f.reply(`{"sessionId":""}`, f.forkConn);
	assert(f.forkServer.protocolBroken && f.forkServer.state == AcpProcess.State.retiring);
	assert(failure is null, "Fork rejected before confirmed exit");
	auto cleanupError = new Exception("Test cleanup failed");
	f.forkServer.confirmedExit(1, cleanupError);
	socketManager.loop();
	assert(f.forkServer.state == AcpProcess.State.dead);
	assert(cast(AcpProtocolFailure) failure !is null && failure.msg == "Cannot bind ACP worker to session ");
}

version (unittest) package(cydo) void withAgyResumeForTest(
	scope void delegate(AgentSession, void delegate()) run)
{
	auto dir = TestDir("agy-resume-ready");
	auto fixture = new AgyLifecycleFixture(dir.path);
	scope (exit) fixture.assertWritesComplete();
	fixture.start("R");
	socketManager.loop();
	assert(fixture.methods == ["session/load"]);
	run(fixture.session, () { fixture.reply(); });
	fixture.session.end(EndMode.finishTurn);
	fixture.finish();
}

@("Antigravity rejects a mismatched cold history profile before spawning a worker")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto dir = TestDir("agy-history-profile");
	auto agent = new AgyAgent;
	agent.spawnWorkerForTest_ = (AcpWorkerHandler) {
		assert(false, "Mismatched profile reached the Antigravity worker");
	};
	auto profile = NativeHistoryProfile(agent.driver, dir.sub("source"));
	auto launch = testLaunch(profile: NativeHistoryProfile(agent.driver, dir.sub("different"))).launch;
	auto pending = new Promise!DriverHistoryLaunch;
	size_t requests;
	string error;
	const(bool[string]) turnIds() { return null; }
	agent.loadHistory("session", profile, () => null, &turnIds, () {
		++requests;
		return pending;
	}).then((DriverHistory) { assert(false, "Mismatched history launch fulfilled"); },
		(Exception failure) { error = failure.msg; }).ignoreResult();

	drainNextTicks();
	assert(requests == 1 && error is null);
	pending.fulfill(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy, launch, SessionConfig.init));
	drainNextTicks();
	assert(error == "Antigravity history launch must use the captured source profile", error);
}

@("Antigravity reports quota only for its effective HOME profile")
unittest
{
	import cydo.runtime.launch.environment : resolveNativeHistoryProfile;

	auto scratch = TestDir("agy-usage-profile");
	auto defaultRoot = buildPath(scratch.path, ".gemini/antigravity-cli");
	auto customRoot = buildPath(scratch.path, "custom");
	foreach (root; [null, customRoot, defaultRoot])
	{
		auto f = new AgyLifecycleFixture(scratch.path);
		ResolvedSandbox sandbox;
		sandbox.env["HOME"] = scratch.path;
		sandbox.isolate_environment = true;
		auto rule = f.agent.nativeHistoryRule;
		if (root !is null)
			sandbox.env[rule.profileEnvName] = root;
		f.launch = testLaunch(sandbox: sandbox, rule: rule,
			profile: resolveNativeHistoryProfile(sandbox, rule),
			spec: ProcessSpec(cwd: scratch.path)).launch;

		f.start();
		auto usage = cast(PlanUsageSource) f.session;
		assert(usage.planUsageUnsupportedReason == (root == customRoot
			? "agy can only report quota for its default profile" : null));
		f.session.end(EndMode.terminate);
		socketManager.loop();
		assert(f.spawns.length == 0);
	}
}

@("Antigravity reports pause availability after the startup overlay is loaded")
unittest
{
	auto dir = TestDir("agy-pause-availability");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(null, "overlay");
	string[] availability;
	f.session.onPublishedStateChanged = {
		availability ~= f.session.pauseUnavailable;
	};

	assert(f.session.pauseUnavailable == "Task is starting");
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	assert(f.methods == ["session/new", "session/load"]);
	assert(f.session.pauseUnavailable == "Task is starting");
	assert(availability == ["Task is starting"]);
	availability = null;

	f.reply(`{"sessionId":"X"}`);
	assert(f.session.pauseUnavailable == "Agent scope unavailable");
	// Opening the session changes both input readiness and pause availability.
	assert(availability == ["Agent scope unavailable", "Agent scope unavailable", "Agent scope unavailable"]);

	f.session.end(EndMode.terminate);
	f.finish();
}

version (unittest) private enum agyEndTurn = `{"stopReason":"end_turn"}`;
version (unittest) private enum agyCancelled = `{"stopReason":"cancelled"}`;
version (unittest) private enum agySteerRefused = `{"code":-32603,"message":"waiting for a permission"}`;

version (unittest) private void bindAgy(AgyLifecycleFixture f, string policy = "default")
{
	f.start(policy: policy);
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
}

version (unittest) private Promise!AgentSubmissionReceipt sendAgy(AgyLifecycleFixture f, string text)
{
	return f.session.sendMessage([ContentBlock("text", text)], text);
}

version (unittest) private TranslatedEvent[] agyUserRows(TranslatedEvent[] events)
{
	import std.algorithm : filter;
	import std.array : array;
	return events.filter!(event => translatedEventHead(event.translated).type == "item/started"
		&& translatedEventAs!ItemStartedEvent(event.translated).item_type == "user_message").array;
}

version (unittest) private void assertAgyEcho(TranslatedEvent event, string text, string raw, bool steering)
{
	auto row = translatedEventAs!ItemStartedEvent(event.translated);
	assert(row.text == text && row.correlation_id == text && row.is_steering == steering);
	assert(event.raw == raw);
}

version (unittest)
{
	// ACP 1.5.31 update shapes from the fork probes (planner tasks 71442 and 71420).
	// Live and session/load carry the same messageId on assistant chunks.
	private string agyBoundaryChunk(string kind, string text, string step = null)
	{
		auto id = step.length ? `,"messageId":` ~ toJson(step) : "";
		return format(`{"sessionUpdate":"%s_message_chunk","content":{"type":"text","text":%s}%s}`,
			kind, toJson(text), id);
	}

	private void agyBoundaryUpdate(FakeAcpConnection peer, string sessionId, string update)
	{
		peer.feed(format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%s,"update":%s}}`,
			toJson(sessionId), update));
		socketManager.loop();
	}

	private string[] agyBoundaryRows(TranslatedEvent[] events)
	{
		string[] rows;
		foreach (event; events)
		{
			auto head = translatedEventHead(event.translated);
			if (head.type == "item/started")
			{
				auto row = translatedEventAs!ItemStartedEvent(event.translated);
				if (row.item_type != "user_message")
					continue;
				assert(row.uuid == row.history_boundary.anchor);
				if (row.uuid.length)
					assert(row.history_boundary.kind == HistoryBoundaryKind.user);
				rows ~= "user " ~ row.uuid;
			}
			else if (head.type == "turn/stop")
			{
				auto row = translatedEventAs!TurnStopEvent(event.translated);
				assert(row.uuid == row.history_boundary.anchor);
				if (row.uuid.length)
					assert(row.history_boundary.kind == HistoryBoundaryKind.agent_turn);
				rows ~= (row.ends_root_turn ? "root stop " : "stop ") ~ row.uuid;
			}
		}
		return rows;
	}

	private DriverHistory agyBoundaryHistory(AgyLifecycleFixture f, bool cold, string[] updates = null)
	{
		DriverHistory history;
		bool resolved;
		f.read(() => cold ? null : f.session).then((DriverHistory h) {
			history = h;
			resolved = true;
		}, (Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();
		if (cold)
		{
			assert(f.methods(f.historyConn) == ["session/load"]);
			foreach (update; updates)
				agyBoundaryUpdate(f.historyConn, "R", update);
			f.reply("{}", f.historyConn);
		}
		assert(resolved);
		return history;
	}

	private final class AgyBoundaryFixture
	{
		AgyLifecycleFixture f;
		string[] replay;

		this(AgyLifecycleFixture fixture)
		{
			f = fixture;
			bindAgy(f);
		}

		void prompt(string text)
		{
			sendAgy(f, text).ignoreResult();
			socketManager.loop();
			replay ~= agyBoundaryChunk("user", text);
		}

		void update(string live, string cold = null)
		{
			agyBoundaryUpdate(f.conn, "X", live);
			replay ~= cold is null ? live : cold;
		}

		void assistant(string text, string step)
		{
			update(agyBoundaryChunk("agent", text, step));
		}

		void cancel()
		{
			f.session.interrupt();
			assert(f.methods[$ - 1] == "session/cancel");
			f.reply(agyCancelled);
		}

		void check(string[] live, string[] cold = null)
		{
			assert(agyBoundaryRows(f.events) == live, toJson(agyBoundaryRows(f.events)));
			auto fresh = agyBoundaryHistory(f, false);
			assert(agyBoundaryRows(fresh.events) == live, toJson(agyBoundaryRows(fresh.events)));
			f.session.end(EndMode.finishTurn);
			f.finish();
			auto loaded = agyBoundaryHistory(f, true, replay);
			assert(agyBoundaryRows(loaded.events) == (cold is null ? live : cold),
				toJson(agyBoundaryRows(loaded.events)));
		}
	}
}

@("Antigravity boundaries agree on ordinary turns and mark only the terminal pass")
unittest
{
	auto dir = TestDir("agy-boundary-passes");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt(`reply with "A"`);
	stream.assistant("A", "step-1");
	f.reply(agyEndTurn);
	stream.prompt(`reply with "B"`);
	stream.assistant("B", "step-3");
	f.reply(agyEndTurn);
	stream.prompt("probe multiple passes");
	stream.update(`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"FIRST-THOUGHT"},"messageId":"step-5"}`);
	enum tool = `"toolCallId":"call_mock_00001","name":"call_mcp_tool","rawInput":{"Arguments":{},"ServerName":"probe","ToolName":"block"}`;
	enum completed = tool ~ `,"status":"completed","rawOutput":"probe tool result marker"}`;
	stream.update(`{"sessionUpdate":"tool_call",` ~ tool ~ `,"status":"in_progress"}`,
		`{"sessionUpdate":"tool_call",` ~ completed);
	agyBoundaryUpdate(f.conn, "X", `{"sessionUpdate":"tool_call_update",` ~ completed);
	stream.assistant("Done.", "step-7");
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop through:step-1", "user before:step-1", "root stop through:step-3",
		"user before:step-3", "stop ", "root stop through:step-7"]);
}

@("Antigravity thought output defines a boundary before a tool")
unittest
{
	auto dir = TestDir("agy-boundary-thought");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("probe thought then tool");
	stream.update(`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"PARTIAL-THOUGHT "},"messageId":"step-1"}`);
	stream.update(`{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"completed","rawOutput":{"output":"done","exit_code":0}}`);
	f.reply(agyEndTurn);
	stream.prompt("next");
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop through:step-1", "user before:step-1"]);
}

@("Antigravity retains the last output step on cancellation and clears it on a prompt without output")
unittest
{
	foreach (tool; [false, true])
	{
		auto dir = TestDir("agy-boundary-cancel");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		auto stream = new AgyBoundaryFixture(f);
		stream.prompt(tool ? "probe text then tool" : "probe partial text");
		stream.assistant(tool ? "BEFORE-TOOL" : "PARTIAL ", "step-1");
		if (tool)
		{
			// Live has a call plus a failed update. Cold replay carries one failed call.
			enum result = `"status":"failed","rawOutput":{"output":"Command was terminated by signal or canceled.\n\nCommand output:\nstarted\n","exit_code":-1}`;
			stream.update(`{"sessionUpdate":"tool_call","toolCallId":"call_mock_00001","name":"run_command","status":"in_progress"}`,
				`{"sessionUpdate":"tool_call","toolCallId":"call_mock_00001","name":"run_command",` ~ result ~ "}");
			f.session.interrupt();
			assert(f.methods[$ - 1] == "session/cancel");
			agyBoundaryUpdate(f.conn, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"call_mock_00001",` ~ result ~ "}");
			f.reply(agyCancelled);
		}
		else
			stream.cancel();
		stream.prompt("cancel before output");
		stream.cancel();
		stream.prompt(`reply with "NEXT"`);
		stream.assistant("NEXT", "step-4");
		f.reply(agyEndTurn);
		stream.check(["user ", "root stop through:step-1", "user before:step-1", "user ", "root stop through:step-4"]);
	}
}

@("Antigravity stops offering boundaries after the first subagent launch")
unittest
{
	auto dir = TestDir("agy-boundary-subagent");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("setup");
	stream.assistant("ready", "step-1");
	f.reply(agyEndTurn);
	stream.prompt("spawn a child");
	enum tool = `"toolCallId":"call_mock_00001","name":"invoke_subagent","rawInput":{"Prompt":"reply with \"ONLY-CHILD\"","Role":"agy child","TypeName":"self","Workspace":"inherit"}`;
	stream.update(`{"sessionUpdate":"tool_call",` ~ tool ~ `,"status":"in_progress"}`,
		`{"sessionUpdate":"tool_call",` ~ tool ~ `,"status":"completed"}`);
	agyBoundaryUpdate(f.conn, "X", `{"sessionUpdate":"tool_call_update",` ~ tool ~ `,"status":"completed"}`);
	stream.assistant("child started", "step-3");
	f.reply(agyEndTurn);
	stream.prompt("next");
	stream.assistant("done", "step-5");
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop through:step-1", "user before:step-1", "stop ", "root stop ",
		"user ", "root stop "]);
}

@("Antigravity marks a tool-only root turn without a fork boundary")
unittest
{
	auto dir = TestDir("agy-boundary-tool-only");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("run a tool");
	stream.update(`{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"completed","rawOutput":{"output":"done","exit_code":0}}`);
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop "]);
}

@("Antigravity preserves boundaries for MCP tools named invoke_subagent")
unittest
{
	foreach (tool; [
		`"name":"call_mcp_tool","rawInput":{"ServerName":"probe","ToolName":"invoke_subagent","Arguments":{}}`,
		`"name":"mcp_probe_invoke_subagent","rawInput":{}`])
	{
		auto dir = TestDir("agy-boundary-mcp-subagent-name");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		auto stream = new AgyBoundaryFixture(f);
		stream.prompt("call an MCP tool");
		enum call = `"toolCallId":"call_mock_00001",`;
		auto completed = call ~ tool ~ `,"status":"completed","rawOutput":"done"`;
		stream.update(`{"sessionUpdate":"tool_call",` ~ call ~ tool ~ `,"status":"in_progress"}`,
			`{"sessionUpdate":"tool_call",` ~ completed ~ "}");
		agyBoundaryUpdate(f.conn, "X", `{"sessionUpdate":"tool_call_update",` ~ completed ~ "}");
		stream.assistant("done", "step-1");
		f.reply(agyEndTurn);
		stream.prompt("next");
		stream.assistant("ready", "step-3");
		f.reply(agyEndTurn);
		stream.check(["user ", "stop ", "root stop through:step-1", "user before:step-1",
			"root stop through:step-3"]);
	}
}

@("Antigravity system-framed prompts consume the prior cut without exposing it")
unittest
{
	import cydo.foundation.system.known_messages : wrapKnownSystemMessage;

	auto dir = TestDir("agy-boundary-system");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("setup");
	stream.assistant("ready", "step-1");
	f.reply(agyEndTurn);
	stream.prompt("[SYSTEM: Task prompt: a -> b]\n\nreply with \"ONE\"\n\n  two \n\n[/SYSTEM]");
	f.reply(agyEndTurn);
	stream.prompt("next");
	stream.assistant("ready", "step-3");
	f.reply(agyEndTurn);
	stream.prompt(wrapKnownSystemMessage("SYSTEM", KnownSystemMessageKind.waitEnded, "body"));
	stream.assistant("ready", "step-5");
	f.reply(agyEndTurn);
	stream.prompt(wrapKnownSystemMessage("SYSTEM", KnownSystemMessageKind.waitEndedByUser, "body"));
	f.reply(agyEndTurn);
	stream.prompt(wrapKnownSystemMessage("SYSTEM", KnownSystemMessageKind.waitEndedByMessage, "body"));
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop through:step-1", "user ", "user ", "root stop through:step-3",
		"user ", "root stop through:step-5", "user before:step-5", "user "]);
}

@("Antigravity adds a boundary to a steer only on cold replay")
unittest
{
	auto dir = TestDir("agy-boundary-steer");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("probe partial text");
	stream.assistant("PARTIAL ", "step-1");
	sendAgy(f, `reply with "STEER"`).ignoreResult();
	socketManager.loop();
	assert(f.promptIds == [2L, 3]);
	f.replyTo(2, agyEndTurn);
	stream.replay ~= agyBoundaryChunk("user", `reply with "STEER"`);
	stream.assistant("STEER", "step-3");
	f.replyTo(3, agyEndTurn);
	stream.check(["user ", "stop ", "user ", "root stop through:step-3"],
		["user ", "root stop through:step-1", "user before:step-1", "root stop through:step-3"]);
}

@("Antigravity discards late output cuts when a steered turn is cancelled")
unittest
{
	auto dir = TestDir("agy-boundary-steer-cancel");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt("probe partial text");
	stream.assistant("PARTIAL ", "step-1");
	sendAgy(f, `reply with "STEER"`).ignoreResult();
	socketManager.loop();
	assert(f.promptIds == [2L, 3]);
	f.replyTo(2, agyEndTurn);
	stream.replay ~= agyBoundaryChunk("user", `reply with "STEER"`);
	// Exercise the race where an old-pass chunk arrives after the handoff.
	agyBoundaryUpdate(f.conn, "X", agyBoundaryChunk("agent", "REST", "step-1"));
	stream.cancel();
	stream.prompt("after cancellation");
	f.reply(agyEndTurn);
	stream.check(["user ", "stop ", "user ", "root stop ", "user "],
		["user ", "root stop through:step-1", "user before:step-1", "user "]);
}

@("Antigravity resumes boundary tracking from the last loaded output step")
unittest
{
	auto dir = TestDir("agy-boundary-resume");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start("R");
	socketManager.loop();
	assert(f.methods == ["session/load"]);
	agyBoundaryUpdate(f.conn, "R", agyBoundaryChunk("user", `reply with "A"`));
	agyBoundaryUpdate(f.conn, "R", agyBoundaryChunk("agent", "A", "step-1"));
	f.reply();
	auto loaded = agyBoundaryHistory(f, false);
	assert(agyBoundaryRows(loaded.events) == ["user ", "root stop through:step-1"]);
	sendAgy(f, "next").ignoreResult();
	socketManager.loop();
	assert(agyBoundaryRows(f.events) == ["user before:step-1"]);
	f.reply(agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity waits for the owner update before writing a queued steer")
unittest
{
	auto dir = TestDir("agy-input-state");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(null, "overlay");
	assert(f.agent.supportsSteering);

	InputState[] transitions;
	auto lastInputState = f.session.inputState;
	f.session.onPublishedStateChanged = {
		const state = f.session.inputState;
		if (state == lastInputState)
			return;
		lastInputState = state;
		transitions ~= state;
	};
	assert(f.session.inputState == InputState.starting);
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	assert(f.session.inputState == InputState.starting);
	assert(transitions.length == 0);

	f.reply(`{"sessionId":"X"}`);
	assert(f.session.inputState == InputState.ready);
	assert(transitions == [InputState.ready]);

	f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
	assert(f.session.inputState == InputState.busy);
	assert(transitions == [InputState.ready, InputState.busy]);
	socketManager.loop();
	assert(f.session.inputState == InputState.busy);
	assert(f.methods == ["session/new", "session/load", "session/prompt"]);

	f.session.sendMessage([ContentBlock("text", "second")]).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new", "session/load", "session/prompt"]);
	f.update("X");
	assert(f.methods == ["session/new", "session/load", "session/prompt", "session/prompt"]);
	assert(f.session.inputState == InputState.busy);
	assert(transitions == [InputState.ready, InputState.busy]);

	f.reply(`{"code":-32000,"message":"prompt refused"}`, error: true);
	assert(f.session.inputState == InputState.ready);
	f.replyTo(3, agyEndTurn);
	assert(transitions == [InputState.ready, InputState.busy, InputState.ready]);

	f.session.end(EndMode.terminate);
	f.finish();
}

@("Antigravity accepts one steer at handoff and preserves the open tool and replay source")
unittest
{
	auto dir = TestDir("agy-handoff");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	assert(f.session.inputState == InputState.busy);
	enum ownerEcho = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"owner"}}}}`;
	f.conn.feed(ownerEcho);
	f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress"}}}`);
	socketManager.loop();
	f.update("X");
	assert(f.session.inputState == InputState.ready);
	bool accepted;
	sendAgy(f, "steer").then((AgentSubmissionReceipt receipt) {
		assert(receipt == AgentSubmissionReceipt.appServerAccepted);
		accepted = true;
	}).ignoreResult();
	assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
	assert(!accepted && agyUserRows(f.events).length == 1);

	auto before = f.events.length;
	auto handoff = f.replyTo(2, `{"stopReason":"end_turn","usage":{"inputTokens":20,"outputTokens":10}}`);
	assert(accepted && f.session.inputState == InputState.ready);
	assert(agyEventKinds(f.events[before .. $]) == ["completed", "stop", "started:user_message"]);
	auto steerSource = toJson([JSONFragment(f.sentLine(3)), JSONFragment(ownerEcho), JSONFragment(handoff)]);
	assertAgyEcho(f.events[$ - 1], "steer", steerSource, true);
	bool read;
	async({
		auto history = (cast(AgySession) f.session).liveHistory();
		auto rows = agyUserRows(history.events);
		assert(rows.length == 2);
		assertAgyEcho(rows[1], "steer", steerSource, true);
		assert(translatedEventAs!ItemStartedEvent(rows[1].translated).is_replay);
		assert(agyEventKinds(history.events)[$ - 2 .. $] == ["stop", "started:user_message"]);
		read = true;
	}).ignoreResult();
	socketManager.loop();
	assert(read);

	enum finalEcho = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"steer"}}}}`;
	f.conn.feed(finalEcho);
	f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"completed","content":[{"type":"content","content":{"type":"text","text":"done"}}]}}}`);
	socketManager.loop();
	assert(agyUserRows(f.events).length == 2);
	assert(f.published("item/result").length == 1);
	auto finalReply = f.replyTo(3, `{"stopReason":"end_turn","usage":{"inputTokens":31,"outputTokens":11}}`);
	auto results = f.published("turn/result");
	assert(results.length == 1);
	assert(results[0].raw == toJson([JSONFragment(finalEcho), JSONFragment(finalReply)]));
	auto result = translatedEventAs!TurnResultEvent(results[0].translated);
	assert(result.usage.input_tokens == 31 && result.usage.output_tokens == 11);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity queues before bind and writes only one steer per handoff")
unittest
{
	auto dir = TestDir("agy-steer-queue");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	foreach (prompt; ["owner", "first", "second"])
		sendAgy(f, prompt).ignoreResult();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	assert(f.promptIds == [2L] && f.session.inputState == InputState.busy);
	f.update("X");
	assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
	assert(agyUserRows(f.events).length == 1);
	auto handoff2 = f.replyTo(2, agyEndTurn);
	assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
	assertAgyEcho(agyUserRows(f.events)[$ - 1], "first", toJson([JSONFragment(f.sentLine(3)), JSONFragment(handoff2)]), true);
	f.update("X");
	assert(f.promptIds == [2L, 3, 4]);
	auto handoff3 = f.replyTo(3, agyEndTurn);
	assertAgyEcho(agyUserRows(f.events)[$ - 1], "second", toJson([JSONFragment(f.sentLine(4)), JSONFragment(handoff3)]), true);
	f.replyTo(4, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

// agy 1.5.31 captures: three prompts queued before the session was bound. agy
// can omit the echo of a steer, or send it on either side of the reply that
// hands the turn over to that steer.
version (unittest) private enum agyFirstOutput = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"outbox-first"},"messageId":"step-1"}}}`;

version (unittest) private string agyEchoFrame(string text)
{
	return format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":%s}}`,
		agyBoundaryChunk("user", text));
}

version (unittest) private void assertAgyAlive(AgyLifecycleFixture f)
{
	import std.algorithm : canFind, map;
	import std.array : array;

	auto diagnostics = f.published("cydo/task_diagnostic")
		.map!(event => translatedEventAs!TaskDiagnosticEvent(event.translated).body).array;
	assert(diagnostics.length == 0, format("Session failed: %s", diagnostics));
	assert(!f.methods.canFind("session/cancel"));
}

version (unittest) private void startAgyBurst(AgyLifecycleFixture f)
{
	f.start();
	foreach (prompt; ["first", "second", "third"])
		sendAgy(f, prompt).ignoreResult();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	assert(f.promptIds == [2L] && agyUserRows(f.events).length == 1);
	f.conn.feed(agyFirstOutput);
	socketManager.loop();
	assert(f.promptIds == [2L, 3]);
}

/// Returns the replies to the second and third prompts.
version (unittest) private string[2] finishAgyBurst(AgyLifecycleFixture f)
{
	import std.algorithm : map;
	import std.array : array;

	string[2] replies = [f.replyTo(3, agyEndTurn), f.replyTo(4, agyEndTurn)];
	assert(agyUserRows(f.events).map!(row => translatedEventAs!ItemStartedEvent(row.translated).text).array
		== ["first", "second", "third"]);
	assert(f.published("turn/result").length == 1);
	f.session.end(EndMode.finishTurn);
	f.finish();
	return replies;
}

@("Antigravity accepts a steer echo before the handoff reply")
unittest
{
	auto dir = TestDir("agy-steer-echo-before-handoff");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	auto echo = agyEchoFrame("second");
	startAgyBurst(f);
	f.conn.feed(echo);
	socketManager.loop();
	assertAgyAlive(f);
	auto handoff = f.replyTo(2, agyEndTurn);
	f.update("X");
	assert(f.promptIds == [2L, 3, 4]);
	assertAgyEcho(agyUserRows(f.events)[1], "second",
		toJson([JSONFragment(f.sentLine(3)), JSONFragment(echo), JSONFragment(handoff)]), true);
	auto replies = finishAgyBurst(f);
	assert(f.published("turn/result")[0].raw == replies[1]);
}

@("Antigravity accepts a steer echo after the handoff reply with another steer written")
unittest
{
	auto dir = TestDir("agy-steer-echo-after-handoff");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	auto echo = agyEchoFrame("second");
	startAgyBurst(f);
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30"}}`);
	f.replyTo(2, agyEndTurn);
	assert(f.promptIds == [2L, 3, 4]);
	f.conn.feed(echo);
	socketManager.loop();
	assertAgyAlive(f);
	auto replies = finishAgyBurst(f);
	assertAgyEcho(agyUserRows(f.events)[2], "third",
		toJson([JSONFragment(f.sentLine(4)), JSONFragment(echo), JSONFragment(replies[0])]), true);
}

@("Antigravity releases the next steer on the echo of a handed-off prompt")
unittest
{
	auto dir = TestDir("agy-steer-echo-releases");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	auto echo = agyEchoFrame("second");
	startAgyBurst(f);
	f.replyTo(2, agyEndTurn);
	assert(f.promptIds == [2L, 3]);
	f.conn.feed(echo);
	socketManager.loop();
	assert(f.promptIds == [2L, 3, 4]);
	assertAgyAlive(f);
	auto replies = finishAgyBurst(f);
	assertAgyEcho(agyUserRows(f.events)[2], "third",
		toJson([JSONFragment(f.sentLine(4)), JSONFragment(echo), JSONFragment(replies[0])]), true);
}

@("Antigravity matches live echoes to unechoed prompt text")
unittest
{
	import std.algorithm : map;
	import std.array : array;

	static string[] rowTexts(AgyLifecycleFixture f)
	{
		return agyUserRows(f.events).map!(row => translatedEventAs!ItemStartedEvent(row.translated).text).array;
	}

	static void feed(AgyLifecycleFixture f, string[] frames...)
	{
		foreach (frame; frames)
			f.conn.feed(frame);
		socketManager.loop();
		assertAgyAlive(f);
	}

	static AgyLifecycleFixture open(ref TestDir dir, ContentBlock[] content)
	{
		auto f = new AgyLifecycleFixture(dir.path);
		bindAgy(f);
		f.session.sendMessage(content).ignoreResult();
		socketManager.loop();
		return f;
	}

	static void finish(AgyLifecycleFixture f, string[] echoes)
	{
		auto reply = f.replyTo(f.promptIds[$ - 1], agyEndTurn);
		auto sources = echoes.map!(echo => JSONFragment(echo)).array ~ JSONFragment(reply);
		assert(f.published("turn/result")[0].raw == (echoes.length ? toJson(sources) : reply));
		f.session.end(EndMode.finishTurn);
		f.finish();
		f.assertWritesComplete();
	}

	{
		// Owner and steer are both echoed before the handoff.
		auto dir = TestDir("agy-echo-both");
		auto f = new AgyLifecycleFixture(dir.path);
		startAgyBurst(f);
		auto owner = agyEchoFrame("first"), steer = agyEchoFrame("second");
		feed(f, owner, steer);
		assert(rowTexts(f) == ["first"]);
		auto handoff = f.replyTo(2, agyEndTurn);
		assertAgyEcho(agyUserRows(f.events)[1], "second", toJson([JSONFragment(f.sentLine(3)),
			JSONFragment(owner), JSONFragment(steer), JSONFragment(handoff)]), true);
		f.update("X");
		finishAgyBurst(f);
		f.assertWritesComplete();
	}
	{
		// Equal texts are matched once per prompt.
		auto dir = TestDir("agy-echo-equal");
		auto f = open(dir, [ContentBlock("text", "same")]);
		f.update("X");
		sendAgy(f, "same").ignoreResult();
		socketManager.loop();
		feed(f, agyEchoFrame("same"), agyEchoFrame("same"));
		assert(rowTexts(f) == ["same"]);
		feed(f, agyEchoFrame("same"));
		assert(rowTexts(f) == ["same", "same"]);
		f.replyTo(2, agyEndTurn);
		f.replyTo(3, agyEndTurn);
		f.session.end(EndMode.finishTurn);
		f.finish();
		f.assertWritesComplete();
	}
	{
		// Two text blocks around an image.
		auto dir = TestDir("agy-echo-blocks");
		ContentBlock image;
		image.type = "image";
		image.data = "aW1hZ2U=";
		image.media_type = "image/png";
		auto f = open(dir, [ContentBlock("text", "before"), image, ContentBlock("text", "after")]);
		auto echoes = [agyEchoFrame("before"), agyEchoFrame("after")];
		feed(f, echoes);
		assert(rowTexts(f).length == 1);
		finish(f, echoes);
	}
	{
		// agy never echoes images, so an image-only prompt expects no text.
		auto dir = TestDir("agy-echo-image");
		ContentBlock image;
		image.type = "image";
		image.data = "aW1hZ2U=";
		image.media_type = "image/png";
		auto f = open(dir, [image]);
		feed(f, agyEchoFrame("injected"));
		assert(rowTexts(f) == [null, "injected"]);
		finish(f, null);
	}
	{
		// Matching is verbatim.
		auto dir = TestDir("agy-echo-padded");
		auto f = open(dir, [ContentBlock("text", "  x \n")]);
		feed(f, agyEchoFrame("x"));
		assert(rowTexts(f) == ["  x \n", "x"]);
		auto echo = agyEchoFrame("  x \n");
		feed(f, echo);
		assert(rowTexts(f).length == 2);
		finish(f, [echo]);
	}
}

@("Antigravity publishes an unmatched live user message as its own row")
unittest
{
	import std.algorithm : map;
	import std.array : array;

	auto dir = TestDir("agy-unmatched-row");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30"}}`);
	bool accepted;
	sendAgy(f, "steer").then((AgentSubmissionReceipt) { accepted = true; }).ignoreResult();
	socketManager.loop();
	auto injected = agyEchoFrame("injected");
	f.conn.feed(injected);
	socketManager.loop();

	static void assertInjected(TranslatedEvent event, string raw)
	{
		auto row = translatedEventAs!ItemStartedEvent(event.translated);
		assert(row.text == "injected" && !row.correlation_id.length && !row.is_steering);
		assert(event.raw == raw);
	}

	auto rows = agyUserRows(f.events);
	assert(rows.length == 2);
	assertInjected(rows[1], injected);
	assertAgyAlive(f);
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"completed","content":[{"type":"content","content":{"type":"text","text":"done"}}]}`);
	assert(f.published("item/result").length == 1);
	f.replyTo(2, agyEndTurn);
	assert(accepted);

	DriverHistory history;
	f.read(() => f.session).then((DriverHistory h) { history = h; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	auto historyRows = agyUserRows(history.events);
	assert(historyRows.map!(row => translatedEventAs!ItemStartedEvent(row.translated).text).array
		== ["owner", "injected", "steer"]);
	assertInjected(historyRows[1], injected);

	f.replyTo(3, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity keeps fork boundaries around an unmatched user message")
unittest
{
	auto dir = TestDir("agy-boundary-unmatched");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	auto stream = new AgyBoundaryFixture(f);
	stream.prompt(`reply with "ONE"`);
	stream.assistant("ONE", "step-1");
	f.reply(agyEndTurn);
	stream.prompt("probe text then tool");
	stream.assistant("BEFORE-TOOL", "step-3");
	enum tool = `"toolCallId":"call_mock_00001","name":"call_mcp_tool","rawInput":{"Arguments":{},"ServerName":"probe","ToolName":"block"}`;
	enum completed = tool ~ `,"status":"completed","rawOutput":"probe tool result marker"}`;
	stream.update(`{"sessionUpdate":"tool_call",` ~ tool ~ `,"status":"in_progress"}`,
		`{"sessionUpdate":"tool_call",` ~ completed);
	agyBoundaryUpdate(f.conn, "X", `{"sessionUpdate":"tool_call_update",` ~ completed);
	stream.update(agyBoundaryChunk("user", `reply with "HOOKED"`));
	stream.assistant("HOOKED", "step-6");
	f.reply(agyEndTurn);
	stream.prompt(`reply with "THREE"`);
	stream.assistant("THREE", "step-8");
	f.reply(agyEndTurn);
	stream.check(["user ", "root stop through:step-1", "user before:step-1", "stop ", "user ",
			"root stop through:step-6", "user before:step-6", "root stop through:step-8"],
		["user ", "root stop through:step-1", "user before:step-1", "root stop through:step-3",
			"user before:step-3", "root stop through:step-6", "user before:step-6", "root stop through:step-8"]);
}

@("Antigravity shows a user message outside a turn")
unittest
{
	foreach (text; ["unknown", "owner"])
	{
		auto dir = TestDir("agy-user-outside-turn");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		f.replyTo(2, agyEndTurn);
		const beforeIdle = f.events.length;
		f.update("X");
		const beforeEcho = f.events.length;
		auto frame = agyEchoFrame(text);
		f.conn.feed(frame);
		socketManager.loop();
		assert(f.published("cydo/task_diagnostic").length == 0);
		// The echo closes the open row and adds its own.
		assert(f.events[beforeEcho .. $].length > 1);
		foreach (event; f.events[beforeIdle .. $])
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
		auto rows = agyUserRows(f.events);
		assert(rows.length == 2 && rows[1].raw == frame);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity waits for turn output after a handoff without an open tool")
unittest
{
	foreach (output; [
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"next"},"messageId":"step-3"}`,
		`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hmm"},"messageId":"step-3"}`,
		`{"sessionUpdate":"tool_call","toolCallId":"next","name":"read_file","status":"in_progress","rawInput":{}}`,
	])
	{
		auto dir = TestDir("agy-handoff-wait");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (success) f.assertWritesComplete();
		startAgyBurst(f);
		f.replyTo(2, agyEndTurn);
		assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
		feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"usage_update","used":10,"size":100}`);
		assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
		feedAgyRouteUpdate(f, "X", output);
		assert(f.promptIds == [2L, 3, 4]);
		assert(f.published("cydo/task_diagnostic").length == 0);
		finishAgyBurst(f);
	}
}

@("Antigravity does not count a tool from an earlier turn at a handoff")
unittest
{
	auto dir = TestDir("agy-handoff-earlier-tool");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "zero").ignoreResult();
	socketManager.loop();
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"old","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30"}}`);
	f.replyTo(2, agyEndTurn);
	foreach (prompt; ["first", "second", "third"])
		sendAgy(f, prompt).ignoreResult();
	socketManager.loop();
	f.update("X");
	assert(f.promptIds == [2L, 3, 4]);
	f.replyTo(3, agyEndTurn);
	assert(f.promptIds == [2L, 3, 4]);
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"old","status":"completed","content":[{"type":"content","content":{"type":"text","text":"done"}}]}`);
	assert(f.published("item/result").length == 1);
	assert(f.promptIds == [2L, 3, 4]);
	f.update("X");
	assert(f.promptIds == [2L, 3, 4, 5]);
	f.replyTo(4, agyEndTurn);
	f.replyTo(5, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity sends the next steer at once while a root tool is open")
unittest
{
	enum command = `{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30"}}`;
	enum daemon = `{"sessionUpdate":"tool_call","toolCallId":"daemon","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30","IsDaemon":true}}`;
	enum schedule = `{"sessionUpdate":"tool_call","toolCallId":"cron","name":"schedule","status":"in_progress","rawInput":{"CronExpression":"* * * * *","IsDaemon":true}}`;
	enum completed = `{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"completed","content":[{"type":"content","content":{"type":"text","text":"done"}}]}`;

	static struct Case
	{
		string[] updates;
		bool atOnce;
	}

	foreach (testCase; [
		Case([command], true),
		Case([command, completed], false),
		Case([daemon], false),
		Case([schedule], false),
		Case([daemon, command], true),
	])
	{
		auto dir = TestDir("agy-handoff-open-tool");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (success) f.assertWritesComplete();
		startAgyBurst(f);
		foreach (update; testCase.updates)
			feedAgyRouteUpdate(f, "X", update);
		f.replyTo(2, agyEndTurn);
		assert(f.promptIds == (testCase.atOnce ? [2L, 3, 4] : [2L, 3]), testCase.updates.to!string);
		if (!testCase.atOnce)
			f.update("X");
		finishAgyBurst(f);
	}
}

@("Antigravity does not release a steer on a leftover tool's later updates")
unittest
{
	static struct Case
	{
		string[] beforeHandoff;
		string later;
		size_t results;
	}

	foreach (testCase; [
		Case([`{"sessionUpdate":"tool_call","toolCallId":"daemon","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30","IsDaemon":true}}`],
			`{"sessionUpdate":"tool_call_update","toolCallId":"daemon","status":"completed","rawOutput":{"output":"done","exit_code":0}}`,
			1),
		// A bare failed update leaves a placeholder for its full follow-up.
		Case([`{"sessionUpdate":"tool_call","toolCallId":"command","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 30"}}`,
				`{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"failed"}`],
			`{"sessionUpdate":"tool_call_update","toolCallId":"command","status":"failed","rawOutput":{"output":"canceled","exit_code":-1}}`,
			2),
	])
	{
		auto dir = TestDir("agy-handoff-leftover-tool");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (success) f.assertWritesComplete();
		startAgyBurst(f);
		foreach (update; testCase.beforeHandoff)
			feedAgyRouteUpdate(f, "X", update);
		f.replyTo(2, agyEndTurn);
		assert(f.promptIds == [2L, 3]);
		feedAgyRouteUpdate(f, "X", testCase.later);
		assert(f.published("item/result").length == testCase.results);
		assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
		f.update("X");
		assert(f.promptIds == [2L, 3, 4]);
		finishAgyBurst(f);
	}
}

@("Antigravity releases a steer after a daemon permission on the next model output")
unittest
{
	auto dir = TestDir("agy-daemon-permission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	bindAgy(f);
	auto permissions = cast(PermissionPromptSession) f.session;
	permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.allow);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"wire-call","name":"run_command","status":"pending","rawInput":{"CommandLine":"sleep 30","IsDaemon":true}}`);
	f.conn.feed(agyPermissionRequest(9, "run_command"));
	socketManager.loop();
	sendAgy(f, "steer").ignoreResult();
	socketManager.loop();
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"wire-call","status":"in_progress"}`);
	assert(f.promptIds == [2L]);
	f.update("X");
	assert(f.promptIds == [2L, 3]);
	f.replyTo(2, agyEndTurn);
	f.replyTo(3, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity keeps a pending permission confirmation across a handoff with an open tool")
unittest
{
	auto dir = TestDir("agy-handoff-permission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (success) f.assertWritesComplete();
	startAgyBurst(f);
	auto permissions = cast(PermissionPromptSession) f.session;
	permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.allow);
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"wire-call","name":"read_file","status":"pending"}`);
	f.conn.feed(agyPermissionRequest(9));
	socketManager.loop();
	f.replyTo(2, agyEndTurn);
	assert(f.promptIds == [2L, 3] && f.session.inputState == InputState.busy);
	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"wire-call","status":"in_progress"}`);
	assert(f.promptIds == [2L, 3, 4]);
	finishAgyBurst(f);
}

@("Antigravity settles the steer receipt before a later result in the same read")
unittest
{
	import ae.utils.jsonrpc : JsonRpcException;

	foreach (reject; [false, true])
	{
		auto dir = TestDir("agy-steer-receipt-order");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		f.update("X");
		string[] order;
		f.session.onOutput = (event) {
			f.events ~= event;
			if (translatedEventHead(event.translated).type == "turn/result")
				order ~= "result";
		};
		sendAgy(f, "steer").then(
			(AgentSubmissionReceipt receipt) {
				assert(!reject && receipt == AgentSubmissionReceipt.appServerAccepted);
				order ~= "receipt";
			},
			(Exception error) {
				assert(reject && cast(JsonRpcException) error && error.msg == "waiting for a permission");
				order ~= "receipt";
			}).ignoreResult();
		auto first = reject ? format(`{"jsonrpc":"2.0","id":3,"error":%s}`, agySteerRefused)
			: format(`{"jsonrpc":"2.0","id":2,"result":%s}`, agyEndTurn);
		auto last = format(`{"jsonrpc":"2.0","id":%s,"result":%s}`, reject ? 2 : 3, agyEndTurn);
		f.conn.feed(first ~ "\n" ~ last);
		socketManager.loop();
		assert(order == ["receipt", "result"]);
		assert(agyUserRows(f.events).length == (reject ? 1 : 2));
		assert(f.promptIds == [2L, 3]);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity rejects a refused steer without publishing output or retrying")
unittest
{
	import ae.utils.jsonrpc : JsonRpcException;

	auto dir = TestDir("agy-refused-steer");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	f.update("X");
	Exception failure;
	sendAgy(f, "steer").then((AgentSubmissionReceipt) { assert(false, "Steer should be rejected"); },
		(Exception error) { failure = error; }).ignoreResult();
	auto before = f.events.length;
	f.replyTo(3, agySteerRefused, true);
	assert(cast(JsonRpcException) failure && failure.msg == "waiting for a permission");
	assert(f.events.length == before && f.promptIds == [2L, 3]);
	assert(f.session.inputState == InputState.ready);
	f.replyTo(2, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity holds queued steers until agy confirms a root permission answer")
unittest
{
	foreach (queued; [false, true])
	{
		auto dir = TestDir("agy-steer-permission");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		auto permissions = cast(PermissionPromptSession) f.session;
		auto decision = new Promise!string;
		permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.ask);
		permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) => decision;
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"wire-call","name":"run_command","status":"pending"}`);
		assert(f.session.inputState == InputState.ready);
		f.conn.feed(agyPermissionRequest(9));
		socketManager.loop();
		assert(f.session.inputState == InputState.busy);
		if (queued)
			sendAgy(f, "steer").ignoreResult();
		socketManager.loop();
		assert(f.promptIds == [2L]);

		decision.fulfill(`{"behavior":"allow"}`);
		socketManager.loop();
		assert(agyPermissionReply(f.conn, 9).outcome.outcome == "selected");
		assert(f.session.inputState == InputState.busy && f.promptIds == [2L]);
		feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"wire-call","status":"in_progress"}`);
		if (!queued)
		{
			assert(f.session.inputState == InputState.ready);
			sendAgy(f, "steer").ignoreResult();
		}
		assert(f.promptIds == [2L, 3]);
		assert(f.conn.sent[$ - 1] == f.sentLine(3));
		auto handoff2 = f.replyTo(2, agyEndTurn);
		assertAgyEcho(agyUserRows(f.events)[$ - 1], "steer", toJson([JSONFragment(f.sentLine(3)), JSONFragment(handoff2)]), true);
		f.replyTo(3, agyEndTurn);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity waits for confirmation after automatic root permission answers")
unittest
{
	import std.array : replace;

	foreach (allow; [false, true])
	{
		auto dir = TestDir("agy-automatic-steer-permission");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		auto permissions = cast(PermissionPromptSession) f.session;
		permissions.onPreToolUse = (ToolPermissionRequest) =>
			ToolCallRuling(allow ? ToolCallDecision.allow : ToolCallDecision.deny);

		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"wire-call","name":"read_file","status":"pending"}`);
		assert(f.session.inputState == InputState.ready);
		f.conn.feed(agyPermissionRequest(9).replace(`"kind":"allow_once"}`,
			`"kind":"allow_once"},{"optionId":"deny","kind":"reject_once"}`));
		socketManager.loop();
		assert(agyPermissionReply(f.conn, 9).outcome.optionId == (allow ? "allow" : "deny"));
		assert(f.session.inputState == InputState.busy);

		feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call_update","toolCallId":"wire-call","status":"in_progress"}`);
		assert(f.session.inputState == InputState.ready);
		f.replyTo(2, agyEndTurn);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity rejects a malformed first update without releasing a queued steer")
unittest
{
	auto dir = TestDir("agy-rejected-first-update");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	auto steer = sendAgy(f, "queued steer");
	bool rejected;
	steer.then((AgentSubmissionReceipt) { assert(false, "Unexpected steer acceptance"); },
		(Exception) { rejected = true; }).ignoreResult();
	socketManager.loop();
	assert(f.promptIds == [2L]);

	feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","name":"read_file","status":"in_progress"}`);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1);
	assert(translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated).body == "ACP tool_call missing toolCallId");
	assert(f.promptIds == [2L] && rejected);
}

@("Antigravity fails the session when a steer finishes before the owner")
unittest
{
	auto dir = TestDir("agy-steer-out-of-order");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	f.update("X");
	Exception failure;
	sendAgy(f, "steer").then((AgentSubmissionReceipt) { assert(false, "Steer should be rejected"); },
		(Exception error) { failure = error; }).ignoreResult();
	auto raw = f.replyTo(3, agyEndTurn);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1 && diagnostics[0].raw == raw);
	assert(failure.msg == "Antigravity completed session/prompt 3 before 2");
	assert(f.methods[$ - 1] == "session/cancel");
	f.replyTo(2, agyEndTurn);
	assert(f.published("turn/result").length == 1);
	f.finish();
}

@("Antigravity defers Stop until the outstanding steer settles")
unittest
{
	foreach (reject; [false, true])
	{
		auto dir = TestDir("agy-steer-stop");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		auto permissions = cast(PermissionPromptSession) f.session;
		auto decision = new Promise!string;
		string[] withdrawn;
		permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.ask);
		permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) => decision;
		permissions.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
		auto session = cast(AgySession) f.session;
		int abandoned;
		session.onToolCallsAbandoned = { abandoned++; };
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		f.update("X");
		sendAgy(f, "steer").ignoreResult();
		f.conn.feed(agyPermissionRequest(9));
		socketManager.loop();
		f.session.interrupt();
		assert(f.methods[$ - 1] == "session/prompt" && abandoned == 1);
		assert(withdrawn == ["wire-call"] && f.session.inputState == InputState.busy);
		sendAgy(f, "after Stop").ignoreResult();
		if (reject)
			f.replyTo(3, agySteerRefused, true);
		else
		{
			auto handoff2 = f.replyTo(2, agyEndTurn);
			assertAgyEcho(agyUserRows(f.events)[$ - 1], "steer", toJson([JSONFragment(f.sentLine(3)), JSONFragment(handoff2)]), true);
		}
		assert(f.methods[$ - 1] == "session/cancel" && abandoned == 2);
		f.replyTo(reject ? 2 : 3, agyCancelled);
		auto results = f.published("turn/result");
		assert(results.length == 1 && translatedEventAs!TurnResultEvent(results[0].translated).subtype == "interrupted");
		assert(f.promptIds == [2L, 3, 4] && f.published("turn/working").length == 2);
		assertAgyEcho(agyUserRows(f.events)[$ - 1], "after Stop", f.sentLine(4), false);
		f.replyTo(4, agyEndTurn);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity settles a written steer during End and driver failure")
unittest
{
	foreach (fail; [false, true])
	{
		auto dir = TestDir("agy-steer-ending");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		f.update("X");
		bool accepted;
		sendAgy(f, "steer").then((AgentSubmissionReceipt) { accepted = true; }).ignoreResult();
		if (fail)
		{
			feedAgyRouteUpdate(f, "X", `{"sessionUpdate":"tool_call","toolCallId":"unknown:call","name":"read_file","status":"in_progress"}`);
			assert(f.published("cydo/task_diagnostic").length == 1);
			assert(f.methods[$ - 1] == "session/cancel");
		}
		else
		{
			f.session.end(EndMode.cancelTurn);
			assert(f.methods[$ - 1] == "session/prompt");
		}
		auto handoff2 = f.replyTo(2, agyEndTurn);
		assert(accepted && f.methods[$ - 1] == "session/cancel");
		assertAgyEcho(agyUserRows(f.events)[$ - 1], "steer", toJson([JSONFragment(f.sentLine(3)), JSONFragment(handoff2)]), true);
		f.replyTo(3, agyCancelled);
		assert(f.published("turn/result").length == 1);
		f.finish();
	}
}

@("Antigravity settles one failed turn and rejects its steer before exit")
unittest
{
	enum Failure { disconnect, kill, decode }
	foreach (failure; [Failure.disconnect, Failure.kill, Failure.decode])
	{
		auto dir = TestDir("agy-steer-failed");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		sendAgy(f, "owner").ignoreResult();
		socketManager.loop();
		f.update("X");
		bool rejected, exited;
		sendAgy(f, "steer").then((AgentSubmissionReceipt) { assert(false, "Steer should be rejected"); },
			(Exception) { rejected = true; }).ignoreResult();
		f.session.onExit = (int) {
			assert(rejected);
			exited = true;
		};
		final switch (failure)
		{
		case Failure.disconnect:
			f.conn.disconnect();
			break;
		case Failure.kill:
			assert(f.session.kill());
			f.confirmExit(-9);
			break;
		case Failure.decode:
			f.replyTo(2, `{"stopReason":5}`);
			assert(f.published("cydo/task_diagnostic").length == 1);
			break;
		}
		socketManager.loop();
		auto results = f.published("turn/result");
		assert(exited && results.length == 1 && translatedEventAs!TurnResultEvent(results[0].translated).is_error);
		f.assertLeaseFree();
	}
}

@("Antigravity publishes a repeated owner echo as its own row")
unittest
{
	auto dir = TestDir("agy-duplicate-owner-echo");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	sendAgy(f, "owner").ignoreResult();
	socketManager.loop();
	enum raw = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"owner"}}}}`;
	f.conn.feed(raw);
	socketManager.loop();
	assert(agyUserRows(f.events).length == 1);
	// An open undo preview must be refreshed by the new row.
	int scopeChanges;
	(cast(AgySession) f.session).onNativeUndoScopeChanged = () { ++scopeChanges; };
	f.conn.feed(raw);
	socketManager.loop();
	assert(scopeChanges == 1);
	f.assertNativeHistorySampled();
	auto rows = agyUserRows(f.events);
	assert(rows.length == 2 && rows[1].raw == raw);
	assertAgyAlive(f);
	f.replyTo(2, agyEndTurn);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity closes a session created after termination was requested")
unittest
{
	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.session.end(EndMode.terminate);
	assert(f.methods == ["session/new"] && !f.server.dead);
	f.reply(`{"sessionId":"X"}`);
	assert(f.server.boundSessionId == "X");
	assert(f.methods == ["session/new", "session/cancel", "session/close"]);
	f.finish();
}

@("Antigravity retires an unbound worker when session/new fails after terminate")
unittest
{
	auto dir = TestDir("agy-terminated-new-error");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.session.end(EndMode.terminate);
	assert(f.methods == ["session/new"] && !f.server.dead);
	assert(f.exits.length == 0 && f.takeLock() == -1);

	f.reply(`{"code":-32000,"message":"new refused"}`, error: true);
	assert(f.session.startupFailure == "new refused");
	assert(f.methods == ["session/new"]);
	assert(f.server.dead && f.exits.length == 1);
	f.assertLeaseFree();
}

@("Antigravity closes a bound worker when overlay load fails after terminate")
unittest
{
	auto dir = TestDir("agy-terminated-overlay-error");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(null, "overlay");
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	f.session.end(EndMode.terminate);
	assert(f.methods == ["session/new", "session/load", "session/cancel"]);
	assert(!f.server.dead && f.exits.length == 0 && f.takeLock() == -1);

	f.reply(`{"code":-32000,"message":"overlay refused"}`, error: true);
	assert(f.session.startupFailure == "overlay refused");
	assert(f.methods == ["session/new", "session/load", "session/cancel", "session/close"]);
	assert(f.exits.length == 0 && f.takeLock() == -1);
	f.finish();
}

@("Antigravity waits for the bound overlay before closing on end or unsolicited output")
unittest
{
	foreach (unsolicited; [false, true])
	{
		auto dir = TestDir("agy-lifecycle");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start(null, "overlay");
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);
		assert(f.server.boundSessionId == "X");
		assert(f.methods == ["session/new", "session/load"]);
		if (unsolicited)
		{
			auto raw = f.update("X");
			auto failures = f.published("cydo/task_diagnostic");
			assert(failures.length == 1 && failures[0].raw == raw);
			assert(f.endings == [EndingCause.lost]);
		}
		else
			f.session.end(EndMode.terminate);
		assert(f.methods == ["session/new", "session/load", "session/cancel"]);
		assert(!f.server.dead);
		f.reply();
		assert(f.methods == ["session/new", "session/load", "session/cancel", "session/close"]);
		f.finish();
	}
}

@("Antigravity binds before resume replay and waits for load before closing")
unittest
{
	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start("R");
	socketManager.loop();
	assert(f.server.boundSessionId == "R" && f.methods == ["session/load"]);
	f.update("R");
	assert(f.endings.length == 0);
	f.session.end(EndMode.terminate);
	assert(f.methods == ["session/load", "session/cancel"] && !f.server.dead);
	f.reply();
	DriverHistory replay;
	f.read(() => f.session).then((DriverHistory history) { replay = history; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(replay.events.length > 0);
	assert(f.methods == ["session/load", "session/cancel", "session/close"]);
	f.finish();
}

@("Antigravity fails malformed prompt replies and rejects updates for a different native session")
unittest
{
	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	int accepted, rejected;
	foreach (id; ["first", "second"])
		f.session.sendMessage([ContentBlock("text", id)], id).then(
			(AgentSubmissionReceipt) { accepted++; }, (Exception) { rejected++; }).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new", "session/prompt"] && accepted == 1);
	enum malformed = `{"jsonrpc":"2.0","id":2,"result":{"stopReason":5}}`;
	f.conn.feed(malformed);
	socketManager.loop();
	assert(f.methods == ["session/new", "session/prompt", "session/cancel", "session/close"]);
	assert(accepted == 1 && rejected == 1);
	auto diagnostic = f.published("cydo/task_diagnostic");
	assert(diagnostic.length == 1 && diagnostic[0].raw == malformed);
	assert(f.server.state == AcpProcess.State.dead && f.exits.length == 1);
	f.assertLeaseFree();

	auto unroutedDir = TestDir("agy-unrouted");
	auto unrouted = new AgyLifecycleFixture(unroutedDir.path);
	scope (exit) unrouted.assertWritesComplete();
	unrouted.start();
	socketManager.loop();
	unrouted.reply(`{"sessionId":"X"}`);
	auto foreignUpdate = unrouted.update("other");
	auto failures = unrouted.published("cydo/task_diagnostic");
	assert(failures.length == 1 && failures[0].raw == foreignUpdate);
	assert(unrouted.endings == [EndingCause.lost]);
	assert(unrouted.methods == ["session/new", "session/cancel", "session/close"]);
	assert(unrouted.server.state == AcpProcess.State.dead && unrouted.exits.length == 1);
	unrouted.assertLeaseFree();
}

@("Antigravity reports an opening failure and closes the bound session")
unittest
{
	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(null, "overlay");
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	f.reply(`{"code":-32000,"message":"overlay failed"}`, error: true);
	assert(f.session.startupFailure == "overlay failed");
	assert(f.methods == ["session/new", "session/load", "session/cancel", "session/close"]);
	f.finish();
}

@("Antigravity redirects a waiting or newly locked cold read to the mapped owner")
unittest
{
	import core.sys.posix.unistd : close;

	foreach (queued; [true, false])
	{
		auto dir = TestDir("agy-lifecycle");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		auto fd = queued ? f.takeLock() : -1;
		if (queued)
			assert(fd >= 0);
		else
		{
			f.start();
			socketManager.loop();
			f.reply(`{"sessionId":"X"}`);
			f.session.end(EndMode.finishTurn);
			f.finish(); // Keep a ready history source without holding the lease.
		}

		int ownerLookups;
		AgentSession owner = queued ? null : f.session;
		bool resolved;
		f.read({
			ownerLookups++;
			return queued || ownerLookups > 2 ? owner : null;
		}).then((DriverHistory) { resolved = true; },
			(Exception e) { assert(false, e.msg); }).ignoreResult();

		if (queued)
		{
			f.start();
			owner = f.session;
			close(fd);
			socketManager.loop();
			assert(!resolved && f.takeLock() < 0);
			f.reply(`{"sessionId":"X"}`);
		}
		else
			socketManager.loop();

		assert(resolved && f.spawns == [typeid(AgySession)]);
		if (queued)
		{
			f.session.end(EndMode.finishTurn);
			f.finish();
		}
		else
		{
			assert(ownerLookups >= 3);
			f.assertLeaseFree();
		}
	}
}

@("Antigravity holds the cold reader lease through reap before the mapped owner can start")
unittest
{
	import core.sys.posix.unistd : close;
	import cydo.foundation.testing : drainNextTicks;

	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	AgentSession owner;
	int resolved;
	Exception readError;
	scope (exit)
	{
		if (owner !is null && owner.alive)
			owner.end(EndMode.terminate);
		if (f.historyConn !is null && !f.historyServer.dead)
			f.historyConn.disconnect("cold read test teardown");
		if (f.conn !is null && !f.server.dead)
			f.conn.disconnect("owner test teardown");
		socketManager.loop();
	}
	DriverHistory[] histories;
	void observe(Promise!DriverHistory read)
	{
		read.then((DriverHistory history) { resolved++; histories ~= history; },
			(Exception e) { readError = e; }).ignoreResult();
	}
	observe(f.read(() => owner));
	drainNextTicks();
	f.start();
	owner = f.session;
	observe(f.read(() => owner));
	drainNextTicks();
	assert(f.spawns == [typeid(AgyHistoryLoadHandler)]);
	assert(f.methods(f.historyConn) == ["session/load"]);
	auto unexpectedLease = f.takeLock();
	if (unexpectedLease >= 0)
		close(unexpectedLease);
	assert(resolved == 0 && !owner.canKill && unexpectedLease < 0);

	f.historyConn.feed(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"session_info_update","title":"Passive Title"}}}`);
	f.reply("{}", f.historyConn);
	assert(f.historyServer.state == AcpProcess.State.dead);
	assert(f.spawns == [typeid(AgyHistoryLoadHandler), typeid(AgySession)]);
	assert(resolved == 1 && histories.length == 1 && f.methods == ["session/new"]);
	foreach (ev; histories[0].events)
		assert(translatedEventHead(ev.translated).type != "session/summary");
	f.reply(`{"sessionId":"X"}`);
	assert(resolved == 2 && readError is null);
	owner.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity ends a session waiting for the lease without spawning")
unittest
{
	import core.sys.posix.unistd : close;
	foreach (releaseBeforePoll; [false, true])
	{
		auto dir = TestDir("agy-lifecycle");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		auto fd = f.takeLock();
		assert(fd >= 0);
		f.start();
		assert(!f.session.canKill && !f.session.kill());
		f.session.end(EndMode.terminate);
		if (releaseBeforePoll)
			close(fd);
		socketManager.loop();
		assert(f.exits == [0] && f.spawns.length == 0);
		if (!releaseBeforePoll)
			close(fd);
		f.assertLeaseFree();
	}
}

@("Antigravity's cold live-history read excludes a buffered mailbox prompt until output release")
unittest
{
	import std.algorithm : any, canFind;

	auto dir = TestDir("agy-paused-history");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	auto session = cast(AgySession) f.session;
	// Use the same output barrier as Pause with the ACP fixture transport.
	auto pause = new SessionOutput.Barrier;
	session.output_.hold(pause);
	enum prompt = "buffered mailbox question";
	bool accepted;
	session.sendMessage([ContentBlock("text", prompt)], "question:1").then(
		(AgentSubmissionReceipt) { accepted = true; }).ignoreResult();
	socketManager.loop();
	assert(!accepted && f.methods == ["session/new", "session/prompt"]);
	assert(f.published("turn/working").length == 0);

	bool readBefore, readAfter;
	async({
		auto history = session.liveHistory();
		assert(!history.events.any!(event => event.translated.canFind(prompt)));
		readBefore = true;
	}).ignoreResult();
	socketManager.loop();
	assert(readBefore);

	session.output_.commit(pause);
	socketManager.loop();
	async({
		auto history = session.liveHistory();
		assert(history.events.any!(event => event.translated.canFind(prompt)));
		readAfter = true;
	}).ignoreResult();
	socketManager.loop();
	assert(accepted && readAfter && f.published("turn/working").length == 1);
	assert(f.published("item/started")[0].raw == f.conn.sent[$ - 1]);
	f.reply(`{"stopReason":"end_turn"}`);
	session.end(EndMode.finishTurn);
	f.finish();
}

version (linux)
@("Antigravity Kill releases the process before delivering buffered output and exit")
unittest
{
	import core.sys.posix.signal : kill, SIGKILL;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard;
	import std.file : mkdir, readText, write;

	auto scratch = TestDir("agy-kill-paused");
	enum scopePath = "/run-test.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/cgroup.freeze", "0");
	write(dir ~ "/cgroup.kill", "0");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");

	auto agent = new AgyAgent;
	AgentProcess child;
	agent.spawnWorkerForTest_ = (AcpWorkerHandler handler) {
		auto worker = new AcpProcess(SpawnInvocation.wrappedForTest(null,
			["sh", "-ec", "while read request; do :; done"]), null, null, "test-agy", handler);
		child = __traits(getMember, worker, "process");
		return worker;
	};
	auto profileRoot = buildPath(scratch.path, "profile");
	mkdirRecurse(profileRoot);
	auto launch = testLaunch(profile: NativeHistoryProfile(root: profileRoot),
		spec: ProcessSpec(cwd: scratch.path)).launch;
	auto session = cast(AgySession) agent.createSession(1, null, launch);
	auto cleanup = new FixtureProcessCleanup;
	auto guard = HangGuard("Antigravity Kill with buffered output", {
		cleanup.kill();
		if (session.frozen)
			session.setFrozen(false);
	});
	scope (exit) guard.cancel();

	enum buffered = `{"type":"turn/working"}`;
	string[] delivered;
	session.onOutput = (event) {
		assert(event.translated == buffered && !session.frozen);
		delivered ~= "output";
	};
	session.onExit = (status) {
		assert(status == -SIGKILL);
		delivered ~= "exit";
		guard.cancel();
	};
	session.onWorkerSpawned = {
		cleanup.capture(child, false);
		attachMemoryScopeFixture(child, scratch.path, scopePath, {
			session.setFrozen(true);
			session.output_.publish(TranslatedEvent(buffered, null));
			child.beforeReadRelease = {
				assert(session.pauseOutput_ !is null, "Pause output barrier committed before process release");
			};
			auto holder = __traits(getMember, child, "scopeHolder");
			holder.afterKill = {
				assert(delivered.length == 0 && session.frozen);
				assert(kill(child.registeredPid, SIGKILL) == 0);
			};
			session.signalScopeKill();
			session.kill();
		});
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(delivered == ["output", "exit"]);
	assert(readText(dir ~ "/cgroup.freeze") == "1");
}

@("Antigravity waits for live model configuration before dispatching a queued prompt")
unittest
{
	auto dir = TestDir("agy-lifecycle");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	ModelChange change;
	change.model = "gemini-4-neon";
	bool configured;
	f.session.setModel(change).then((ModelSpec) { configured = true; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	bool accepted;
	f.session.sendMessage([ContentBlock("text", "queued")]).then(
		(AgentSubmissionReceipt) { accepted = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new", "session/set_config_option"] && !accepted);
	f.reply(`{"configOptions":[]}`);
	assert(f.methods == ["session/new", "session/set_config_option", "session/prompt"]);
	assert(configured && accepted);
	assert(!f.session.modelChangeReady);
	f.reply(`{"stopReason":"end_turn"}`);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity equates an implicit profile selection only on fresh opening")
unittest
{
	foreach (resume; [null, "X"])
	{
		auto dir = TestDir("agy-profile-selection");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start(resume);
		socketManager.loop();
		f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"high"}]}`);

		auto session = cast(AgySession) f.session;
		assert(session !is null);
		auto profile = ModelSpec(ModelSpecFields("gemini-4-neon", "high"));
		assert(session.satisfies(profile, session.runningModel()) == (resume is null));
		assert(session.satisfies(ModelSpec.init, profile) == (resume is null));
		assert(!session.satisfies(ModelSpec(ModelSpecFields(profile.model, "low")), profile));
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity rejects clearing the live model without changing its configuration")
unittest
{
	foreach (effort; [null, "high"])
	{
		auto dir = TestDir("agy-live-model-clear");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"}]}`);
		auto openingMetadata = f.published("session/metadata").length;

		ModelChange change;
		change.model = "";
		if (effort !is null)
			change.effort = effort;
		string rejection;
		f.session.setModel(change).then((ModelSpec) { assert(false, "Clearing the live model succeeded"); },
			(Exception e) { rejection = e.msg; }).ignoreResult();
		socketManager.loop();
		assert(f.methods == ["session/new"]);
		assert(f.published("session/metadata").length == openingMetadata);
		assert(rejection == "Model can't be cleared on a running task. End the task to clear it.", rejection);

		bool accepted;
		f.session.sendMessage([ContentBlock("text", "follow-up")]).then(
			(AgentSubmissionReceipt) { accepted = true; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();
		assert(accepted && f.methods == ["session/new", "session/prompt"]);
		f.update("X");
		f.reply(`{"stopReason":"end_turn"}`);
		auto stops = f.published("turn/stop");
		assert(stops.length == 1 && translatedEventAs!TurnStopEvent(stops[0].translated).model == "gemini-4-neon");
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity reports effort-only and initial model refusals as ordinary rejections")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import cydo.foundation.json : SerializedObject;

	foreach (withModel; [false, true])
	{
		auto dir = TestDir("agy-live-config-refusal");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"high"}]}`);

		ModelChange change;
		if (withModel)
			change.model = "gemini-3.1-pro";
		change.effort = "xhigh";
		Exception rejection;
		f.session.setModel(change).then((ModelSpec) { assert(false, "Unexpected switch success"); },
			(Exception e) { rejection = e; }).ignoreResult();
		socketManager.loop();
		assert(rejection is null && f.methods == ["session/new", "session/set_config_option"]);
		auto request = jsonParse!(SerializedObject!(immutable char))(f.conn.sent[$ - 1])
			.deserializeTo!JsonRpcRequest();
		auto config = request.params.deserializeTo!AcpSetConfigOptionParams();
		assert(config.configId == (withModel ? "model" : "thought_level"));
		f.reply(`{"code":-32602,"message":"Requested configuration refused"}`, error: true);
		assert(f.methods == ["session/new", "session/set_config_option"]);
		f.session.end(EndMode.finishTurn);
		f.finish();
		assert(rejection !is null && rejection.msg.indexOf("Requested configuration refused") >= 0);
		assert(cast(UnsupportedModelEffort) rejection is null);
	}
}

version (unittest) private void testAgyLiveConfigRestore(bool refuseRestore)
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import cydo.foundation.json : SerializedObject;

	auto dir = TestDir("agy-live-config-restore");
	auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: !refuseRestore);
	scope (exit) f.assertWritesComplete();
	f.start(effort: "xhigh");
	socketManager.loop();
	f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"high"}]}`);
	assert(f.methods == ["session/new", "session/set_config_option"]);
	f.reply(`{"configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"xhigh"}]}`);
	f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"high"}]}}}`);
	socketManager.loop();

	ModelChange change;
	change.model = "gemini-3.1-pro";
	change.effort = "xhigh";
	Exception switchError;
	f.session.setModel(change).then((ModelSpec) { assert(false, "Unexpected switch success"); },
		(Exception e) { switchError = e; }).ignoreResult();
	bool accepted;
	Exception promptError;
	f.session.sendMessage([ContentBlock("text", "queued")]).then(
		(AgentSubmissionReceipt) { accepted = true; },
		(Exception e) { promptError = e; }).ignoreResult();
	socketManager.loop();

	void expectConfig(size_t writes, string option, string value)
	{
		assert(f.conn.sent.length == writes && !accepted && promptError is null && switchError is null);
		auto request = jsonParse!(SerializedObject!(immutable char))(f.conn.sent[$ - 1])
			.deserializeTo!JsonRpcRequest();
		assert(request.method == "session/set_config_option");
		auto config = request.params.deserializeTo!AcpSetConfigOptionParams();
		assert(config.sessionId == "X" && config.configId == option && config.value == value);
	}

	enum incompatible = `{"code":-32602,"message":"xhigh is unavailable on Gemini 3.1 Pro"}`;
	expectConfig(3, "model", "gemini-3.1-pro");
	f.reply(`{"configOptions":[{"id":"model","currentValue":"gemini-3.1-pro"},{"id":"thought_level","currentValue":"high"}]}`);
	expectConfig(4, "thought_level", "xhigh");
	f.reply(incompatible, error: true);
	// The peer only accepts xhigh after the former model is selected.
	expectConfig(5, "model", "gemini-4-neon");
	if (refuseRestore)
	{
		f.reply(`{"code":-32602,"message":"Previous model refused"}`, error: true);
		assert(switchError !is null && switchError.msg.indexOf("xhigh is unavailable") >= 0);
		assert(!accepted && promptError !is null);
		assert(f.methods[5 .. $] == ["session/cancel", "session/close"]);
		f.reply();
		assert(f.server.state == AcpProcess.State.retiring && f.server.inputClosed);
		f.server.confirmedExit(1);
		socketManager.loop();
		assert(f.exits.length == 1 && f.methods[5 .. $] == ["session/cancel", "session/close"]);
		f.assertLeaseFree();
		assert(cast(UnsupportedModelEffort) switchError is null);
		return;
	}

	f.reply(`{"configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"high"}]}`);
	expectConfig(6, "thought_level", "xhigh");
	f.reply(`{"configOptions":[{"id":"model","currentValue":"gemini-4-neon"},{"id":"thought_level","currentValue":"xhigh"}]}`);
	assert(switchError !is null && switchError.msg.indexOf("xhigh is unavailable") >= 0);
	assert(accepted && promptError is null && f.methods[6 .. $] == ["session/prompt"]);
	f.update("X");
	f.reply(`{"stopReason":"end_turn"}`);
	auto stops = f.published("turn/stop");
	assert(stops.length == 1 && translatedEventAs!TurnStopEvent(stops[0].translated).model == "gemini-4-neon");
	f.session.end(EndMode.finishTurn);
	f.finish();
	assert(cast(UnsupportedModelEffort) switchError !is null);
}

@("Antigravity restores the previous pair before reporting unsupported effort and dispatching the queued prompt")
unittest
{
	testAgyLiveConfigRestore(false);
}

@("Antigravity retires a worker that refuses to restore its previous model before dispatching the queued prompt")
unittest
{
	testAgyLiveConfigRestore(true);
}

@("Antigravity reports a pre-spawn refusal after session callbacks are installed")
unittest
{

	auto dir = TestDir("agy-start");
	auto profileRoot = buildPath(dir.path, "profile");
	mkdirRecurse(profileRoot);
	auto launch = testLaunch(profile: NativeHistoryProfile(root: profileRoot),
		spec: ProcessSpec(cwd: dir.path)).launch;

	auto agent = new AgyAgent;
	agent.spawnWorkerForTest_ = (AcpWorkerHandler) {
		throw new Exception("Worker launch refused");
	};
	auto session = agent.createSession(1, null, launch);
	assert(session.alive && !session.canKill && session.startupFailure.length == 0);
	EndingCause[] endings;
	int[] exits;
	session.onEnding = (EndingCause cause, string) { endings ~= cause; };
	session.onExit = (int status) { exits ~= status; };
	socketManager.loop();
	assert(endings == [EndingCause.startupFailed] && exits == [1]);
	assert(session.startupFailure == "Worker launch refused");

	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.assertLeaseFree();
	f.start();
	f.session.end(EndMode.terminate);
	socketManager.loop();
	assert(f.exits == [0] && f.spawns.length == 0);
	f.assertLeaseFree();
}

@("Antigravity settles a disconnected prompt before exit and reap")
unittest
{
	auto dir = TestDir("agy-disconnected-prompt");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new", "session/prompt"]);
	f.conn.disconnect("test transport loss");
	socketManager.loop();
	auto results = f.published("turn/result");
	assert(results.length == 1 && translatedEventAs!TurnResultEvent(results[0].translated).is_error);
	assert(f.exits.length == 1);
	f.assertLeaseFree();
}

@("Antigravity process death settles a prompt queued during opening")
unittest
{
	auto dir = TestDir("agy-death-queued-prompt");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	size_t rejected;
	sendAgy(f, "queued").then((AgentSubmissionReceipt) { assert(false, "A dead process accepted a prompt"); },
		(Exception) { ++rejected; }).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new"] && rejected == 0);
	f.confirmExit(137);
	socketManager.loop();
	assert(rejected == 1 && f.exits == [137]);
	f.assertLeaseFree();
}

@("Antigravity does not admit a post-reply tool into a queued prompt")
unittest
{
	foreach (beforeReply; [false, true])
	{
		auto dir = TestDir("agy-prompt-wire-order");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);
		f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
		socketManager.loop();
		f.session.interrupt();
		int accepted, rejected;
		f.session.sendMessage([ContentBlock("text", "second")]).then(
			(AgentSubmissionReceipt) { accepted++; }, (Exception) { rejected++; }).ignoreResult();
		socketManager.loop();
		assert(f.methods == ["session/new", "session/prompt", "session/cancel"]);
		enum reply = `{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`;
		enum tool = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"tool_call","toolCallId":"wire-tool","name":"read_file","status":"in_progress"}}}`;
		f.conn.feed(beforeReply ? tool ~ "\n" ~ reply : reply ~ "\n" ~ tool);
		assert(f.published("turn/result").length == 1);
		bool startedTool()
		{
			foreach (event; f.published("item/started"))
				if (translatedEventAs!ItemStartedEvent(event.translated).item_id == "wire-tool")
					return true;
			return false;
		}
		assert(startedTool());
		auto diagnostics = f.published("cydo/task_diagnostic");
		if (beforeReply)
		{
			assert(diagnostics.length == 0 && f.methods.length == 3);
			socketManager.loop();
			assert(accepted == 1 && rejected == 0);
			f.reply(`{"stopReason":"end_turn"}`);
			f.session.end(EndMode.finishTurn);
		}
		else
		{
			// The tool belongs to a turn that agy started, not to the queued prompt.
			auto shown = f.published("item/started")[$ - 1];
			assert(shown.raw == tool && shown.turnActivity == TranslatedEvent.TurnActivity.notification);
			assert(diagnostics.length == 0 && f.methods.length == 3);
			socketManager.loop();
			assert(f.methods[$ - 1] == "session/prompt" && accepted == 1 && rejected == 0);
			f.reply(`{"stopReason":"end_turn"}`);
			f.session.end(EndMode.finishTurn);
		}
		f.finish();
	}
}

@("Antigravity admits replay only before the load reply with a prompt queued")
unittest
{
	foreach (beforeReply; [false, true])
	{
		auto dir = TestDir("agy-load-wire-order");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start("R");
		int accepted, rejected;
		f.session.sendMessage([ContentBlock("text", "queued")]).then(
			(AgentSubmissionReceipt) { accepted++; }, (Exception) { rejected++; }).ignoreResult();
		socketManager.loop();
		assert(f.methods == ["session/load"]);
		enum reply = `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"R"}}`;
		enum chunk = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"wire replay"}}}}`;
		f.conn.feed(beforeReply ? chunk ~ "\n" ~ reply : reply ~ "\n" ~ chunk);
		assert(f.methods == ["session/load"] && f.published("cydo/task_diagnostic").length == 0);
		DriverHistory replay;
		f.read(() => f.session).then((DriverHistory history) { replay = history; },
			(Exception error) { assert(false, error.msg); }).ignoreResult();
		socketManager.loop();
		assert((replay.events.length > 0) == beforeReply);
		assert(accepted == 1 && rejected == 0);
		f.reply(`{"stopReason":"end_turn"}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

version (unittest) private string agyPermissionRequest(int id, string name = "read_file")
{
	return format(`{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{"sessionId":"X","toolCall":{"toolCallId":"wire-call","name":"%s"},"options":[{"optionId":"allow","kind":"allow_once"}]}}`,
		id, name);
}

version (unittest) package(cydo) AcpPermissionResult agyPermissionReply(FakeAcpConnection peer, int id)
{
	import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
	import cydo.foundation.json : SerializedObject;
	foreach (line; peer.sent)
	{
		auto packet = jsonParse!(SerializedObject!(immutable char))(line);
		if (!("method" in packet) && packet["id"].deserializeTo!int() == id)
			return packet.deserializeTo!JsonRpcResponse().result.deserializeTo!AcpPermissionResult();
	}
	assert(false, "Missing permission reply");
}

@("Antigravity rejects opening permissions without consulting policy")
unittest
{
	foreach (policy; ["allow", "ask"])
		{
			auto dir = TestDir("agy-opening-permission");
			auto f = new AgyLifecycleFixture(dir.path);
			scope (exit) f.assertWritesComplete();
			f.start(policy: policy);
			auto permissions = cast(PermissionPromptSession) f.session;
			int policyCalls, promptCalls;
			permissions.onPreToolUse = (ToolPermissionRequest) {
				policyCalls++;
				return ToolCallRuling(policy == "allow" ? ToolCallDecision.allow : ToolCallDecision.ask);
			};
			permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) {
				promptCalls++;
				return new Promise!string;
			};
			socketManager.loop();
			auto request = agyPermissionRequest(9);
			f.conn.feed(request ~ "\n" ~ `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"X"}}`);
			auto diagnostics = f.published("cydo/task_diagnostic");
			assert(diagnostics.length == 1 && diagnostics[0].raw == request);
			assert(policyCalls == 0 && promptCalls == 0);
			socketManager.loop();
			assert(agyPermissionReply(f.conn, 9).outcome.outcome == "cancelled");
			assert(policyCalls == 0 && promptCalls == 0);
			assert(f.methods == ["session/new", "session/cancel", "session/close"]);
			f.finish();
		}
}

@("Antigravity consults permission policy during a prompt and cancels after end")
unittest
{
	auto dir = TestDir("agy-prompt-permission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	auto permissions = cast(PermissionPromptSession) f.session;
	int calls;
	permissions.onPreToolUse = (ToolPermissionRequest) {
		calls++;
		return ToolCallRuling(ToolCallDecision.allow);
	};
	f.session.sendMessage([ContentBlock("text", "permission")]).ignoreResult();
	socketManager.loop();
	f.conn.feed(agyPermissionRequest(9));
	assert(calls == 1);
	f.session.end(EndMode.cancelTurn);
	f.conn.feed(agyPermissionRequest(10));
	assert(calls == 1 && f.published("cydo/task_diagnostic").length == 0);
	socketManager.loop();
	assert(agyPermissionReply(f.conn, 9).outcome.outcome == "selected");
	assert(agyPermissionReply(f.conn, 10).outcome.outcome == "cancelled");
	f.reply(`{"stopReason":"cancelled"}`);
	f.finish();
}

@("Antigravity answers an idle permission before a queued prompt")
unittest
{
	foreach (stop; [false, true])
	{
		auto dir = TestDir("agy-idle-permission");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start(policy: "ask");
		auto permissions = cast(PermissionPromptSession) f.session;
		auto decision = new Promise!string;
		permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.ask);
		permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) => decision;
		permissions.onToolPermissionRequestWithdrawn = (string) { decision.fulfill(`{"behavior":"deny"}`); };
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);
		const beforeIdle = f.events.length;
		auto text = f.update("X");
		assert(f.published("item/delta")[$ - 1].raw == text);
		feedAgyRouteUpdate(f, "X",
			`{"sessionUpdate":"tool_call","toolCallId":"wire-call","name":"read_file","status":"pending"}`);
		assert(f.events.length > beforeIdle);
		foreach (event; f.events[beforeIdle .. $])
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
		f.conn.feed(agyPermissionRequest(9));
		f.session.sendMessage([ContentBlock("text", "queued")]).ignoreResult();
		socketManager.loop();
		assert(f.methods == ["session/new"] && f.session.inputState == InputState.busy);
		const beforePrompt = f.events.length;
		if (stop)
			f.session.interrupt();
		else
			decision.fulfill(`{"behavior":"allow"}`);
		socketManager.loop();
		assert(agyPermissionReply(f.conn, 9).outcome.outcome == (stop ? "cancelled" : "selected"));
		assert(f.methods == (stop ? ["session/new", "session/cancel", "session/prompt"]
			: ["session/new", "session/prompt"]));
		// The row of the self-started turn closes before the prompt's row.
		size_t[] stops, userRows;
		foreach (i, event; f.events)
		{
			const type = translatedEventHead(event.translated).type;
			if (type == "turn/stop")
			{
				stops ~= i;
				assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
			}
			else if (type == "item/started"
				&& translatedEventAs!ItemStartedEvent(event.translated).item_type == "user_message")
				userRows ~= i;
		}
		assert(stops.length == 1 && userRows.length == 1);
		assert(beforePrompt <= stops[0] && stops[0] < userRows[0]);
		assert(f.published("cydo/task_diagnostic").length == 0);
		f.reply(`{"stopReason":"end_turn"}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity holds a queued prompt for a permission read with a config reply")
unittest
{
	auto dir = TestDir("agy-permission-config-read");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(policy: "ask");
	auto permissions = cast(PermissionPromptSession) f.session;
	auto decision = new Promise!string;
	permissions.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.ask);
	permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) => decision;
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	ModelChange change;
	change.model = "gemini-4-neon";
	f.session.setModel(change).ignoreResult();
	f.session.sendMessage([ContentBlock("text", "queued")]).ignoreResult();
	socketManager.loop();
	assert(f.methods == ["session/new", "session/set_config_option"]);
	f.conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"configOptions":[]}}` ~ "\n"
		~ agyPermissionRequest(9));
	socketManager.loop();
	assert(f.methods == ["session/new", "session/set_config_option"]);
	const beforeAnswer = f.conn.sent.length;
	decision.fulfill(`{"behavior":"allow"}`);
	socketManager.loop();
	assert(agyPermissionReply(f.conn, 9).outcome.outcome == "selected");
	// The permission response is on the wire before the prompt.
	import std.algorithm : canFind;
	auto written = f.conn.sent[beforeAnswer .. $];
	assert(written.length == 2);
	assert(written[0].canFind(`"outcome"`) && written[1].canFind(`"session/prompt"`));
	f.reply(`{"stopReason":"end_turn"}`);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity closes the replayed row of its own turn before the next prompt")
unittest
{
	auto dir = TestDir("agy-idle-replay-flush");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	f.update("X");
	f.session.sendMessage([ContentBlock("text", "queued")]).ignoreResult();
	socketManager.loop();
	DriverHistory replay;
	f.read(() => f.session).then((DriverHistory history) { replay = history; },
		(Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	string[] order;
	foreach (event; replay.events)
	{
		const type = translatedEventHead(event.translated).type;
		if (type == "turn/stop")
			order ~= "stop";
		else if (type == "item/started"
			&& translatedEventAs!ItemStartedEvent(event.translated).item_type == "user_message")
			order ~= "user";
	}
	assert(order == ["stop", "user"]);
	f.reply(`{"stopReason":"end_turn"}`);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity drops output that arrives while closing")
unittest
{
	auto dir = TestDir("agy-closing-output");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bindAgy(f);
	f.session.end(EndMode.finishTurn);
	assert(f.methods == ["session/new", "session/cancel", "session/close"]);
	const beforeOutput = f.events.length;
	f.update("X");
	feedAgyRouteUpdate(f, "X",
		`{"sessionUpdate":"tool_call","toolCallId":"late-call","name":"read_file","status":"pending"}`);
	assert(f.events.length == beforeOutput);
	assert(f.published("cydo/task_diagnostic").length == 0);
	f.finish();
	assert(f.events.length == beforeOutput);
	assert(f.exits.length == 1 && !f.server.protocolBroken);
}

@("Antigravity cancels an Allow reply when Stop arrives before it goes on the wire")
unittest
{
	auto dir = TestDir("agy-stop-before-permission-reply");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(policy: "ask");
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	auto permissions = cast(PermissionPromptSession) f.session;
	auto decision = new Promise!string;
	string[] requested, withdrawn;
	permissions.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation) {
		requested ~= prompt.toolUseId;
		assert(!prompt.allowForSession && !prompt.denyReason);
		return decision;
	};
	permissions.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
	f.session.sendMessage([ContentBlock("text", "permission")]).ignoreResult();
	socketManager.loop();
	f.conn.feed(agyPermissionRequest(9));
	socketManager.loop();
	assert(requested == ["wire-call"]);
	assert(f.conn.sent.length == 2);

	decision.fulfill(`{"behavior":"allow"}`);
	f.session.interrupt();
	assert(f.methods == ["session/new", "session/prompt", "session/cancel"]);
	socketManager.loop();

	assert(withdrawn == ["wire-call"]);
	assert(agyPermissionReply(f.conn, 9).outcome.outcome == "cancelled");
	f.reply(`{"stopReason":"cancelled"}`);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity diagnoses a rejected host permission promise and fails the worker")
unittest
{
	import cydo.foundation.json : SerializedObject;

	auto dir = TestDir("agy-rejected-permission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start(policy: "ask");
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);

	auto permissions = cast(PermissionPromptSession) f.session;
	auto decision = new Promise!string;
	permissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) => decision;
	f.session.sendMessage([ContentBlock("text", "permission")]).ignoreResult();
	socketManager.loop();
	import std.array : replace;
	auto raw = agyPermissionRequest(9).replace(`"kind":"allow_once"}`,
		`"kind":"allow_once"},{"optionId":"deny","kind":"reject_once"}`);
	f.conn.feed(raw);
	socketManager.loop();

	enum message = "Host permission decision failed";
	decision.reject(new Exception(message));
	socketManager.loop();

	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1 && diagnostics[0].raw == raw);
	assert(translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated).body == message);
	auto stages = f.published("item/permission");
	assert(stages.length == 1);
	assert(translatedEventAs!ItemPermissionEvent(stages[0].translated).stage == ItemPermissionStage.asked);
	size_t replies;
	foreach (line; f.conn.sent)
	{
		auto packet = jsonParse!(SerializedObject!(immutable char))(line);
		if (!("method" in packet) && packet["id"].deserializeTo!int() == 9)
		{
			assert(!("result" in packet));
			assert(packet["error"]["message"].deserializeTo!string() == message);
			replies++;
		}
	}
	assert(replies == 1);
	assert(f.server.state == AcpProcess.State.dead && f.exits.length == 1);
	f.assertLeaseFree();
}

@("Antigravity fails the worker when a permission handler rejects malformed input")
unittest
{
	auto dir = TestDir("agy-malformed-permission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	f.session.sendMessage([ContentBlock("text", "permission")]).ignoreResult();
	socketManager.loop();
	auto raw = agyPermissionRequest(9, "");
	f.conn.feed(raw);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1 && diagnostics[0].raw == raw);
	assert(f.methods == ["session/new", "session/prompt", "session/cancel", "session/close"]);
	socketManager.loop();
	assert(f.server.state == AcpProcess.State.dead && f.exits.length == 1);
	f.assertLeaseFree();
}

@("Antigravity rejects opening admission before a later foreign frame")
unittest
{
	foreach (permissionFirst; [false, true])
	{
		auto dir = TestDir("agy-foreign-opening-frame");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		int started;
		f.session.onNativeSessionStarted = (string) { started++; };
		bool readFailed;
		f.read(() => f.session).then((DriverHistory) { assert(false, "Failed open returned history"); },
			(Exception error) { readFailed = true; }).ignoreResult();
		socketManager.loop();
		enum raw = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"usage_update"}}}`;
		auto first = permissionFirst ? agyPermissionRequest(9) : raw;
		f.conn.feed(first ~ (permissionFirst ? "\n" ~ raw : "")
			~ "\n" ~ `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"X"}}`);
		assert(started == 0 && f.methods == ["session/new", "session/cancel", "session/close"]);
		auto diagnostics = f.published("cydo/task_diagnostic");
		assert(diagnostics.length == 1 && diagnostics[0].raw == first);
		if (permissionFirst)
			assert(agyPermissionReply(f.conn, 9).outcome.outcome == "cancelled");
		socketManager.loop();
		assert(readFailed && f.exits.length == 1);
		f.assertLeaseFree();
	}
}

@("Antigravity fails passive workers on session output after the reply")
unittest
{
	enum chunk = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"late"}}}}`;
	foreach (history; [false, true])
	{
		auto dir = TestDir("agy-passive-order");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bool failed;
		if (history)
			f.read(() => null).then((DriverHistory) { assert(false, "Unexpected history"); },
				(Exception error) { failed = error.msg.indexOf("after session/load settled") >= 0; }).ignoreResult();
		else
			f.agent.completeOneShot("test", "", f.launch, f.launch.workDir).then(
				(string) { assert(false, "Unexpected completion"); },
				(Exception error) { failed = error.msg.indexOf("outside a CyDo prompt") >= 0; }).ignoreResult();
		socketManager.loop();
		auto peer = history ? f.historyConn : f.oneShotConn;
		if (!history)
			f.reply(`{"sessionId":"R"}`, peer);
		auto reply = history ? `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"R"}}`
			: `{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`;
		peer.feed(reply ~ "\n" ~ chunk);
		assert(f.methods(peer)[$ - 1] == "session/cancel");
		socketManager.loop();
		assert(f.methods(peer)[$ - 1] == "session/close" && !failed);
		f.reply("{}", peer);
		assert(failed);
		if (history)
			f.assertLeaseFree();
	}
}

@("Antigravity retires an unbound worker on a malformed opening frame")
unittest
{
	auto dir = TestDir("agy-malformed-opening");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	enum raw = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":5}}`;
	f.conn.feed(raw ~ "\n" ~ `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"X"}}`);
	assert(f.methods == ["session/new"] && f.server.inputClosed && !f.server.boundSessionId.length);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1 && diagnostics[0].raw == raw);
	socketManager.loop();
	assert(f.exits.length == 1);
	f.assertLeaseFree();
}

@("Antigravity reports closed input when its ACP worker is reaped before session ending")
unittest
{
	auto dir = TestDir("agy-reaped-input");
	auto f = new AgyLifecycleFixture(dir.path);
	AcpProcess server;
	f.agent.spawnWorkerForTest_ = (AcpWorkerHandler handler) {
		// Keep both output pipes open until reap closes the input pipe, so
		// output EOF cannot tell the session to end before the reap callback.
		server = new AcpProcess(SpawnInvocation.wrappedForTest([], ["sh", "-c", q"SH
IFS= read -r line || exit 1
exec 3<&0
cat <&3 &
exit 0
SH"]), null, dir.path, "agy-reaped-input", handler);
		assert(!server.inputClosed);
		return server;
	};
	f.start();
	bool observedReap;
	bool sessionInputClosedAtReap;
	f.session.onReaped = {
		assert(f.endings.length == 0);
		assert(server.inputClosed);
		sessionInputClosedAtReap = f.session.inputClosed;
		observedReap = true;
	};
	socketManager.loop();
	assert(observedReap && f.exits == [0]);
	f.assertLeaseFree();
	assert(sessionInputClosedAtReap, "Antigravity still accepts input after its ACP worker was reaped");
}

@("Antigravity waits for a natural prompt reply before starting a finish-turn shutdown")
unittest
{
	auto dir = TestDir("agy-finish-turn");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	f.session.sendMessage([ContentBlock("text", "finish this turn")]).ignoreResult();
	socketManager.loop();
	f.session.end(EndMode.finishTurn);
	assert(f.methods == ["session/new", "session/prompt"]);
	f.conn.feed(`{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`);
	assert(f.published("turn/result").length == 1);
	assert(f.methods == ["session/new", "session/prompt", "session/cancel", "session/close"]);
	f.finish();
}

@("Antigravity rejects a one-shot with a malformed prompt reply")
unittest
{
	foreach (result; [`{"stopReason":5}`, "{}", `{"stopReason":null}`, `{"stopReason":""}`])
	{
		auto dir = TestDir("agy-malformed-one-shot");
		auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		Exception failure;
		int completions;
		f.agent.completeOneShot("test", "", f.launch, f.launch.workDir).then(
			(string) { completions++; },
			(Exception error) { failure = error; }).ignoreResult();
		socketManager.loop();
		auto peer = f.oneShotConn;
		f.reply(`{"sessionId":"R"}`, peer);
		peer.feed(`{"jsonrpc":"2.0","id":2,"result":` ~ result ~ "}");
		assert(f.methods(peer) == ["session/new", "session/prompt", "session/cancel", "session/close"],
			format("Malformed prompt result %s yielded %s", result, f.methods(peer)));
		assert(f.oneShotServer.inputClosed);
		socketManager.loop();
		assert(cast(AcpProtocolFailure) failure !is null && completions == 0);
		assert(f.oneShotServer.state == AcpProcess.State.retiring);
		f.oneShotServer.confirmedExit(1);
		socketManager.loop();
		assert(f.oneShotServer.state == AcpProcess.State.dead && completions == 0);
	}
}

@("Antigravity confirms a resumed worker after both startup config replies")
unittest
{
	auto dir = TestDir("agy-resume-ready");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	SessionConfig config;
	config.model = "gemini-4-neon";
	config.effort = "high";
	f.session = f.agent.createSession(1, "R", f.launch, config);
	assert(f.session.alive && !f.session.canKill);
	bool publishedKillable, publishedExit;
	f.session.onPublishedStateChanged = {
		publishedKillable |= f.session.canKill;
		publishedExit |= !f.session.alive;
	};

	string[] started;
	f.session.onNativeSessionStarted = (string id) {
		assert(f.session.alive && f.session.canKill && !f.session.inputClosed);
		started ~= id;
	};
	string[] persisted;
	f.session.onNativeSessionPersisted = (string id) {
		assert(started == [id]);
		persisted ~= id;
	};
	f.session.onOutput = (TranslatedEvent event) { f.events ~= event; };
	f.session.onExit = (int status) { f.exits ~= status; };
	socketManager.loop();
	assert(f.methods == ["session/load"] && started.length == 0);
	assert(publishedKillable && !publishedExit);
	f.reply(`{"sessionId":"R"}`);
	assert(f.methods == ["session/load", "session/set_config_option"]);
	assert(started.length == 0 && persisted.length == 0 && f.published("session/init").length == 0);
	f.reply(`{"configOptions":[]}`);
	assert(f.methods == ["session/load", "session/set_config_option", "session/set_config_option"]);
	assert(started.length == 0 && persisted.length == 0 && f.published("session/init").length == 0);
	f.reply(`{"configOptions":[]}`);
	assert(started == ["R"] && f.published("session/init").length == 1);
	assert(persisted == ["R"]);
	string lateId;
	f.session.onNativeSessionPersisted = (string id) { lateId = id; };
	assert(lateId == "R");
	assert(f.published("turn/working").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
	assert(publishedExit);
}

@("Antigravity stops a live model and effort change when ending")
unittest
{
	foreach (corruption; ["", `{"id":2,"result":{"configOptions":[]}}`,
		`{"jsonrpc":"2.0","id":2,"result":{}}`,
		`{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"model"}]}}`])
	{
		auto dir = TestDir("agy-end-during-config");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);
		ModelChange change;
		change.model = "gemini-4-neon";
		change.effort = "high";
		int rejected;
		f.session.setModel(change).then((ModelSpec) { assert(false, "Config should fail"); },
			(Exception error) { rejected++; }).ignoreResult();
		assert(f.methods == ["session/new", "session/set_config_option"]);
		if (corruption.length)
			f.conn.feed(corruption);
		else
		{
			f.session.end(EndMode.finishTurn);
			f.reply(`{"configOptions":[]}`);
		}
		socketManager.loop();
		assert(rejected == 1);
		assert(f.methods == ["session/new", "session/set_config_option", "session/cancel", "session/close"]);
		if (corruption.length)
			assert(f.server.state == AcpProcess.State.dead && f.exits.length == 1);
		else
			f.finish();
		f.assertLeaseFree();
	}
}

@("Antigravity rejects passive handshake failures before reap")
unittest
{
	foreach (history; [false, true])
		foreach (authenticate; [false, true])
		{
			auto dir = TestDir("agy-passive-handshake");
			auto f = new AgyLifecycleFixture(dir.path, handshake: true, exitOnRetire: false);
			scope (exit) f.assertWritesComplete();
			Exception failure;
			void rejected(Exception error) { failure = error; }
			if (history)
				f.read(() => null).then((DriverHistory) { assert(false, "Unexpected history"); },
					&rejected).ignoreResult();
			else
				f.agent.completeOneShot("test", "", f.launch, f.launch.workDir).then(
					(string) { assert(false, "Unexpected completion"); }, &rejected).ignoreResult();
			socketManager.loop();
			auto peer = history ? f.historyConn : f.oneShotConn;
			auto server = history ? f.historyServer : f.oneShotServer;
			if (authenticate)
				f.reply(`{"protocolVersion":1}`, peer);
			peer.feed(authenticate ? `{"jsonrpc":"2.0","id":2,"result":[]}`
				: `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":[]}}`);
			socketManager.loop();
			assert(cast(AcpProtocolFailure) failure !is null);
			assert(server.inputClosed && server.state == AcpProcess.State.retiring);
			assert(f.methods(peer) == (authenticate ? ["initialize", "authenticate"] : ["initialize"]));
			if (history)
				assert(f.takeLock() == -1);
			server.confirmedExit(1);
			socketManager.loop();
			assert(server.state == AcpProcess.State.dead);
			if (history)
				f.assertLeaseFree();
		}
}

@("Antigravity settles a sole corrupted live prompt or history reply before reap")
unittest
{
	foreach (history; [false, true])
		foreach (corruption; [`not JSON`, `{}`, `{"id":1,"result":{}}`, `{"id":2,"result":{}}`,
			`{"jsonrpc":"2.0","id":2,"result":{}}`])
		{
			auto dir = TestDir("agy-corrupted-sole-reply");
			auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
			scope (exit) f.assertWritesComplete();
			int rejected;
			if (history)
				f.read(() => null).then((DriverHistory) { assert(false, "Unexpected history"); },
					(Exception e) { assert(cast(AcpProtocolFailure) e); rejected++; }).ignoreResult();
			else
			{
				f.start();
				socketManager.loop();
				f.reply(`{"sessionId":"X"}`);
				f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
				f.session.sendMessage([ContentBlock("text", "queued")]).then(
					(AgentSubmissionReceipt) { assert(false, "Unexpected queued turn"); },
					(Exception) { rejected++; }).ignoreResult();
			}
			socketManager.loop();
			auto peer = history ? f.historyConn : f.conn;
			auto server = history ? f.historyServer : f.server;
			enum usage = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"usage_update","used":42}}}`;
			if (!history)
				peer.feed(usage);
			peer.feed(corruption);
			assert(server.inputClosed && server.state == AcpProcess.State.retiring && f.exits.length == 0);
			assert(f.methods(peer) == (history ? ["session/load", "session/cancel", "session/close"]
				: ["session/new", "session/prompt", "session/cancel", "session/close"]));
			assert(server.boundSessionId == (history ? "R" : "X"));
			socketManager.loop();
			assert(rejected == 1 && f.takeLock() == -1);
			if (!history)
			{
				auto results = f.published("turn/result");
				assert(results.length == 1 && translatedEventAs!TurnResultEvent(results[0].translated).is_error);
				assert(results[0].raw is null,
					format("Malformed prompt frame %s yielded raw source %s", corruption, results[0].raw));
				auto context = f.published("session/context_usage");
				assert(context.length == 1 && context[0].raw == usage);
				auto diagnostics = f.published("cydo/task_diagnostic");
				assert(diagnostics.length == 1 && diagnostics[0].raw == corruption);
			}
			server.confirmedExit(1);
			socketManager.loop();
			assert(server.state == AcpProcess.State.dead && rejected == 1);
			f.assertLeaseFree();
		}
}

@("Antigravity retires after a malformed close reply without sending a second close")
unittest
{
	auto dir = TestDir("agy-malformed-close");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X"}`);
	f.session.end(EndMode.finishTurn);
	f.reply("[]");
	assert(f.methods == ["session/new", "session/cancel", "session/close"]);
	assert(f.server.state == AcpProcess.State.dead && f.exits.length == 1);
	assert(f.published("cydo/task_diagnostic").length == 1);
	f.assertLeaseFree();
}
@("Antigravity reports native titles on fresh and resumed sessions after prompt acceptance without summary events")
unittest
{
	// 1. Fresh session: nonempty title fires once, absent/empty titles do not, and no session/summary is published.
	{
		auto dir = TestDir("agy-native-title-fresh");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);

		string[] titles;
		auto session = cast(AgySession) f.session;
		assert(session !is null);
		session.onNativeTitle = (string title) { titles ~= title; };

		f.session.sendMessage([ContentBlock("text", "hello")]).ignoreResult();
		socketManager.loop();
		assert(f.methods == ["session/new", "session/prompt"]);

		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"session_info_update","title":"T"}}}`);
		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"session_info_update","title":""}}}`);
		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"session_info_update","title":null}}}`);
		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"session_info_update"}}}`);
		socketManager.loop();

		assert(titles == ["T"]);
		assert(f.published("session/summary").length == 0);

		f.reply(`{"stopReason":"end_turn"}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// 2. Ordering: a title frame fed in the same tick as prompt dispatch reaches onNativeTitle after the receipt continuation.
	{
		auto dir = TestDir("agy-native-title-order");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);

		string[] order;
		auto session = cast(AgySession) f.session;
		assert(session !is null);
		session.onNativeTitle = (string title) { order ~= "title:" ~ title; };

		auto receipt = f.session.sendMessage([ContentBlock("text", "hello")]);
		receipt.then((AgentSubmissionReceipt) { order ~= "accepted"; }).ignoreResult();
		// sendMessage schedules advance() on tick 1, which schedules dispatchPrompt() on tick 2.
		// Feed the title frame on tick 2 right after dispatchPrompt(), before tick 3 runs the receipt continuation.
		onNextTick(socketManager, {
			onNextTick(socketManager, {
				f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"session_info_update","title":"Early"}}}`);
			});
		});
		socketManager.loop();

		assert(order == ["accepted", "title:Early"], format("Unexpected order: %s", order));
		f.reply(`{"stopReason":"end_turn"}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// 3. resumeLoad: titles during session/load and late replay after load reply both report without summary rows.
	{
		auto dir = TestDir("agy-native-title-resume");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start("R");
		socketManager.loop();
		assert(f.methods == ["session/load"]);

		string[] titles;
		auto session = cast(AgySession) f.session;
		assert(session !is null);
		session.onNativeTitle = (string title) { titles ~= title; };

		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"session_info_update","title":"DuringLoad"}}}`);
		f.reply(`{}`);
		f.conn.feed(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"R","update":{"sessionUpdate":"session_info_update","title":"LateReplay"}}}`);
		socketManager.loop();

		assert(titles == ["DuringLoad", "LateReplay"]);
		assert(f.published("session/summary").length == 0);
		foreach (ev; session.resumedHistoryEvents_)
			assert(translatedEventHead(ev.translated).type != "session/summary");

		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}
@("Antigravity publishes main-session context usage with its own raw source")
unittest
{
	auto dir = TestDir("agy-context-usage");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"}]}`);
	f.session.sendMessage([ContentBlock("text", "run")]).ignoreResult();
	socketManager.loop();

	foreach (size; [0, 1048576])
	{
		auto raw = format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":{"sessionUpdate":"usage_update","used":4200,"size":%s}}}`, size);
		auto before = f.published("session/context_usage").length;
		f.conn.feed(raw);
		auto events = f.published("session/context_usage");
		assert(events.length == before + 1 && events[$ - 1].raw == raw);
		auto usage = translatedEventAs!SessionContextUsageEvent(events[$ - 1].translated);
		assert(usage.used_tokens.get == 4200);
		assert(usage.context_window.isNull == (size == 0));
		assert(usage.context_window.get(0) == size);
		assert(usage.auto_compact_tokens.isNull);
	}

	enum reply = `{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn","usage":{"inputTokens":200,"outputTokens":30}}}`;
	f.conn.feed(reply);
	socketManager.loop();
	auto results = f.published("turn/result");
	assert(results.length == 1 && results[0].raw == reply);
	auto result = translatedEventAs!TurnResultEvent(results[0].translated);
	auto modelUsage = result.model_usage["gemini-4-neon"];
	assert(modelUsage.input_tokens == 200 && modelUsage.output_tokens == 30);
	assert("contextUsed" !in modelUsage.extras && "contextWindow" !in modelUsage.extras);

	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity publishes per-pass stops live, in liveHistory, and on failed prompts with output")
unittest
{
	auto dir = TestDir("agy-session-pass-stops");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	f.start();
	socketManager.loop();
	f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"}]}`);

	f.session.sendMessage([ContentBlock("text", "run")]).ignoreResult();
	socketManager.loop();

	void feedUpdate(string updateJson)
	{
		f.conn.feed(format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":%s}}`,
			updateJson));
		socketManager.loop();
	}

	feedUpdate(`{"sessionUpdate":"tool_call","toolCallId":"fc_1","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"echo hi"}}`);
	feedUpdate(`{"sessionUpdate":"tool_call_update","toolCallId":"fc_1","status":"completed","rawOutput":"hi"}`);
	feedUpdate(`{"sessionUpdate":"usage_update","used":200,"size":100000}`);
	feedUpdate(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All done"},"messageId":"step-3"}`);
	enum replyResult = `{"stopReason":"end_turn","usage":{"inputTokens":200,"outputTokens":30}}`;
	f.reply(replyResult);

	auto stops = f.published("turn/stop");
	assert(stops.length == 2);
	auto interStop = translatedEventAs!TurnStopEvent(stops[0].translated);
	auto finalStop = translatedEventAs!TurnStopEvent(stops[1].translated);
	assert(interStop.model == "gemini-4-neon" && interStop.usage == UsageInfo.init);
	assert(finalStop.model == "gemini-4-neon" && finalStop.usage == UsageInfo(200, 30));
	assert(stops[1].raw.indexOf(replyResult) >= 0);

	DriverHistory liveHist;
	f.read(() => f.session).then((DriverHistory h) { liveHist = h; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(agyEventKinds(liveHist.events) == [
		"started:user_message",
		"started:tool_use", "completed", "result",
		"stop", "started:text", "delta",
		"completed", "stop", "turn/result",
	]);

	// A failing prompt with an open row publishes a stop before its error turn/result.
	auto beforeFail = f.events.length;
	f.session.sendMessage([ContentBlock("text", "fail")]).ignoreResult();
	socketManager.loop();
	feedUpdate(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"partial"},"messageId":"step-5"}`);
	f.reply(`{"code":-32000,"message":"boom"}`, error: true);

	auto failEvents = f.events[beforeFail .. $];
	assert(agyEventKinds(failEvents) == [
		"started:user_message", "turn/working",
		"started:text", "delta",
		"completed", "stop", "turn/result",
	]);
	auto errResult = translatedEventAs!TurnResultEvent(failEvents[$ - 1].translated);
	assert(errResult.is_error && errResult.subtype == "error");

	// A successful prompt with no assistant output publishes no turn/stop.
	auto beforeEmpty = f.events.length;
	f.session.sendMessage([ContentBlock("text", "empty")]).ignoreResult();
	socketManager.loop();
	f.reply(`{"stopReason":"end_turn"}`);
	auto emptyEvents = f.events[beforeEmpty .. $];
	assert(agyEventKinds(emptyEvents) == ["started:user_message", "turn/working", "turn/result"]);

	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity folds a text or image prompt echo into its turn source")
unittest
{
	import std.algorithm : canFind;

	foreach (withImage; [true, false])
	{
		auto dir = TestDir("agy-live-user-chunk-parity");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"}]}`);

		auto prompt = [ContentBlock("text", "go")];
		if (withImage)
		{
			ContentBlock image;
			image.type = "image";
			image.data = "aW1hZ2U=";
			image.media_type = "image/png";
			prompt ~= image;
		}
		f.session.sendMessage(prompt).ignoreResult();
		socketManager.loop();

		void feedUpdate(string payload)
		{
			f.conn.feed(format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":%s}}`,
				payload));
			socketManager.loop();
		}

		auto beforeTurn = f.events.length;
		feedUpdate(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"first"},"messageId":"step-1"}`);
		feedUpdate(`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"go"}}`);
		feedUpdate(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"second"},"messageId":"step-1"}`);
		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5}}`);

		auto liveKinds = agyEventKinds(f.events[beforeTurn .. $]);
		assert(liveKinds == [
			"started:text", "delta", "delta",
			"completed", "stop", "turn/result",
		]);
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(f.events[$ - 1].raw.canFind("user_message_chunk"));

		DriverHistory liveHist;
		f.read(() => f.session).then((DriverHistory h) { liveHist = h; },
			(Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();
		assert(agyEventKinds(liveHist.events) == [
			"started:user_message",
			"started:text", "delta", "delta",
			"completed", "stop", "turn/result",
		]);

		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity preserves turn result text when user_message_chunk follows final assistant text")
unittest
{
	foreach (withId; [true, false])
	{
		auto dir = TestDir("agy-trailing-user-chunk-result");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"gemini-4-neon"}]}`);

		f.session.sendMessage([ContentBlock("text", "go")]).ignoreResult();
		socketManager.loop();

		void feedUpdate(string updateJson)
		{
			auto payload = withId ? updateJson : stripAgyMessageId(updateJson);
			f.conn.feed(format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":%s}}`,
				payload));
			socketManager.loop();
		}

		feedUpdate(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"final answer"},"messageId":"step-1"}`);
		feedUpdate(`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"trailing"}}`);
		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5}}`);

		assert(f.published("turn/stop").length == 1);
		auto results = f.published("turn/result");
		assert(results.length == 1);
		assert(translatedEventAs!TurnResultEvent(results[0].translated).result == "final answer");

		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

version (unittest) private AgyWorkerLifecycle readyAgyTestLifecycle()
{
	AgyWorkerLifecycle lifecycle;
	lifecycle.leaseGranted();
	lifecycle.handshakeDone();
	lifecycle.opened();
	return lifecycle;
}

@("AgyUpdateTranslator bare and full failure pairing matrix (7bb)")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown, collectException;
	import std.string : indexOf;

	static string toolStart(string id, string name = "run_command")
	{
		return format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"%s","status":"in_progress","rawInput":{"CommandLine":"sleep 60"}}`,
			id, name);
	}

	static string bareFailed(string id)
	{
		return format(`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"failed"}`, id);
	}

	static string fullFailed(string id)
	{
		return format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"failed","rawOutput":{"output":"Command was terminated by signal or canceled.\n\nNo output from the command.","exit_code":-1},"content":[{"type":"content","content":{"type":"text","text":"Command was terminated by signal or canceled.\n\nNo output from the command."}}]}`,
			id);
	}

	static string bareCompleted(string id)
	{
		return format(`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"completed"}`, id);
	}

	static string fullCompleted(string id)
	{
		return format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"completed","rawOutput":{"output":"ok","exit_code":0}}`,
			id);
	}

	static string inProgress(string id)
	{
		return format(`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"in_progress"}`, id);
	}

	static AcpSessionUpdate parseUpdate(string json)
	{
		return jsonParse!AcpSessionUpdate(json);
	}

	static void assertFollowUpResult(TranslatedEvent[] events, string id)
	{
		assert(events.length == 1);
		assert(translatedEventHead(events[0].translated).type == "item/result");
		auto res = translatedEventAs!ItemResultEvent(events[0].translated);
		assert(res.item_id == id && res.is_error);
		assert(res.tool_result.json == `{"exitCode":-1}`);
		assert(res.content.json.indexOf("Command was terminated by signal or canceled.") >= 0);
	}

	// T1: Pair bare and full failures without a cancel. The old cancel gate rejected this.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assert(translatedEventHead(first[0].translated).type == "item/completed");
		assert(translatedEventHead(first[1].translated).type == "item/result");

		auto second = t.translate(JSONFragment(fullFailed("X")));
		assertFollowUpResult(second, "X");
		t.closeTurn(TurnResultEvent.init);
	}

	// T2: as T1, but end before full F(X).
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		t.closeTurn(TurnResultEvent.init);

		auto second = t.translate(JSONFragment(fullFailed("X")));
		assertFollowUpResult(second, "X");
	}

	// T3: A second turn starts before the full failure.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		t.closeTurn(TurnResultEvent.init);

		t.translate(JSONFragment(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"second turn"}}`));
		auto second = t.translate(JSONFragment(fullFailed("X")));
		assertFollowUpResult(second, "X");
		t.closeTurn(TurnResultEvent.init);
	}

	// T4: Close two turns before the full failure. The old expiry rejected it.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		t.closeTurn(TurnResultEvent.init);

		t.closeTurn(TurnResultEvent.init);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
	}

	// T5: T1 or T2, then a third update (bare F, full F, C) -> each throws.
	foreach (endBeforeFollowUp; [false, true])
	{
		foreach (third; [bareFailed("X"), fullFailed("X"), fullCompleted("X")])
		{
			auto t = new AgyUpdateTranslator;
			t.translate(JSONFragment(toolStart("X")));
			t.translate(JSONFragment(bareFailed("X")));
			if (endBeforeFollowUp)
				t.closeTurn(TurnResultEvent.init);
			t.translate(JSONFragment(fullFailed("X")));
			if (!endBeforeFollowUp)
				t.closeTurn(TurnResultEvent.init);
			assertThrown(t.translate(JSONFragment(third)));
		}
	}

	// T6: Completed and full-failed tools reject further failures across a turn boundary.
	foreach (first; [fullCompleted("X"), fullFailed("X")])
	{
		foreach (dup; [bareFailed("X"), fullFailed("X")])
		{
			auto t = new AgyUpdateTranslator;
			t.translate(JSONFragment(toolStart("X")));
			t.translate(JSONFragment(first));
			assertThrown(t.translate(JSONFragment(dup)));
			t.closeTurn(TurnResultEvent.init);
			assertThrown(t.translate(JSONFragment(dup)));
		}
	}
	// The old cancel gate treated a bare failure as final if it preceded cancel.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		t.closeTurn(TurnResultEvent.init);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
	}

	// T7: X, full F(X), then bare F(X) and separately full F(X) -> throws (R8 #2).
	foreach (dup; [bareFailed("X"), fullFailed("X")])
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		auto first = t.translate(JSONFragment(fullFailed("X")));
		assert(first.length == 2);
		assert(translatedEventHead(first[0].translated).type == "item/completed");
		assert(translatedEventHead(first[1].translated).type == "item/result");
		auto error = collectException(t.translate(JSONFragment(dup)));
		assert(error !is null && error.msg == "ACP tool_call_update for unknown toolCallId: X");
		t.closeTurn(TurnResultEvent.init);
		assertThrown(t.translate(JSONFragment(dup)));
	}

	// T8: X, bare C(X), then full F(X) -> throws.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareCompleted("X")));
		assertThrown(t.translate(JSONFragment(fullFailed("X"))));
	}

	// T9: X, bare F(X), then C(X) with output -> throws.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		assertThrown(t.translate(JSONFragment(fullCompleted("X"))));
	}

	// T10: X, bare F(X), then bare F(X) -> throws (decision 2).
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		assertThrown(t.translate(JSONFragment(bareFailed("X"))));
	}

	// T11: A daemon opened in A pairs in B. The old prompt scope rejected the full failure.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.closeTurn(TurnResultEvent.init);

		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
		t.closeTurn(TurnResultEvent.init);
		assertThrown(t.translate(JSONFragment(fullFailed("X"))));
	}

	// T12: A tool from A pairs in B or while idle. The old cancel gate rejected the full failure.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.closeTurn(TurnResultEvent.init);

		t.translate(JSONFragment(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"next turn"}}`));
		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
		t.closeTurn(TurnResultEvent.init);
	}
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.closeTurn(TurnResultEvent.init);

		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
	}

	// T13: Both failures arrive after the turn closes. The old cancel gate rejected the full failure.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.closeTurn(TurnResultEvent.init);

		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
	}

	// T14: begin, X, Y, bare F(X), bare F(Y), end, full F(Y), full F(X) -> accepted once each, repeat throws.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(toolStart("Y")));

		t.translate(JSONFragment(bareFailed("X")));
		t.translate(JSONFragment(bareFailed("Y")));
		t.closeTurn(TurnResultEvent.init);

		assertFollowUpResult(t.translate(JSONFragment(fullFailed("Y"))), "Y");
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
		assertThrown(t.translate(JSONFragment(fullFailed("Y"))));
		assertThrown(t.translate(JSONFragment(fullFailed("X"))));
	}

	// T15: Interleave pairs across two turns. The old expiry rejected the older full failure.
	{
		auto t = new AgyUpdateTranslator;
		t.translate(JSONFragment(toolStart("X")));
		t.translate(JSONFragment(bareFailed("X")));
		t.closeTurn(TurnResultEvent.init);

		t.translate(JSONFragment(toolStart("Y")));

		t.translate(JSONFragment(bareFailed("Y")));
		t.closeTurn(TurnResultEvent.init);

		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("Y"))), "Y");
	}

	// T16: Replay pairs bare and full failures. The old cancel gate rejected the full failure.
	{
		auto t = new AgyUpdateTranslator(true);
		t.translate(JSONFragment(toolStart("X")));
		auto first = t.translate(JSONFragment(bareFailed("X")));
		assert(first.length == 2);
		assertFollowUpResult(t.translate(JSONFragment(fullFailed("X"))), "X");
	}

	// T17: Precondition asserts.
	{
		auto lifecycle = readyAgyTestLifecycle();
		assertThrown!AssertError(lifecycle.settle(AgyOp.prompt));
		lifecycle.beginPrompt(2);
		assertThrown!AssertError(lifecycle.begin(AgyOp.prompt));
		lifecycle.promptReplied(2, AgyPromptReply.result);
		assertThrown!AssertError(lifecycle.settle(AgyOp.prompt));
	}

	// T18: terminal updates for unknown or already closed tools throw.
	{
		auto t = new AgyUpdateTranslator;
		auto emptyUpd = parseUpdate(`{"sessionUpdate":"tool_call_update","toolCallId":"","status":"failed"}`);
		auto unknownUpd = parseUpdate(fullFailed("unknown"));
		assertThrown(t.translate(emptyUpd, ""));
		assertThrown(t.translate(unknownUpd, ""));

		t.translate(JSONFragment(toolStart("R1")));
		t.translate(JSONFragment(toolStart("R2")));
		auto r1InProg = parseUpdate(inProgress("R1"));
		auto r1Comp = parseUpdate(fullCompleted("R1"));
		auto r2Fail = parseUpdate(fullFailed("R2"));
		assert(t.translate(r1InProg, "").length == 0);
		assert(t.translate(r1Comp, "").length == 2);
		assert(t.translate(r2Fail, "").length == 2);

		// cancelledBare tool: no longer open; only a full failure completes the pair.
		t.translate(JSONFragment(toolStart("CB")));
		assert(t.hasOpenTool("CB"));

		t.translate(JSONFragment(bareFailed("CB")));
		assert(!t.hasOpenTool("CB"));
		auto cbInProg = parseUpdate(inProgress("CB"));
		auto cbBare = parseUpdate(bareFailed("CB"));
		auto cbComp = parseUpdate(fullCompleted("CB"));
		auto cbFull = parseUpdate(fullFailed("CB"));
		assert(t.translate(cbInProg, "").length == 0);
		assertThrown(t.translate(cbBare, ""));
		assertThrown(t.translate(cbComp, ""));
		assertFollowUpResult(t.translate(cbFull, ""), "CB");
		t.closeTurn(TurnResultEvent.init);
	}
}

@("Antigravity post-cancel follow-up session matrix (7bb)")
unittest
{
	import std.string : indexOf;

	static string sessionUpdateFrame(string updateJson)
	{
		return format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"X","update":%s}}`,
			updateJson);
	}

	static string toolStart(string id)
	{
		return sessionUpdateFrame(format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"run_command","status":"in_progress","rawInput":{"CommandLine":"sleep 60"}}`,
			id));
	}

	static string bareFailed(string id)
	{
		return sessionUpdateFrame(format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"failed"}`, id));
	}

	static string fullFailed(string id)
	{
		return sessionUpdateFrame(format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"failed","rawOutput":{"output":"Command was terminated by signal or canceled.","exit_code":-1},"content":[{"type":"content","content":{"type":"text","text":"Command was terminated by signal or canceled."}}]}`,
			id));
	}

	static string fullCompleted(string id)
	{
		return sessionUpdateFrame(format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"completed","rawOutput":{"output":"ok","exit_code":0}}`,
			id));
	}

	static size_t countCompletedFor(AgyLifecycleFixture f, string id)
	{
		size_t n = 0;
		foreach (e; f.published("item/completed"))
			if (translatedEventAs!ItemCompletedEvent(e.translated).item_id == id)
				n++;
		return n;
	}

	static TranslatedEvent[] resultsFor(AgyLifecycleFixture f, string id)
	{
		TranslatedEvent[] res;
		foreach (e; f.published("item/result"))
			if (translatedEventAs!ItemResultEvent(e.translated).item_id == id)
				res ~= e;
		return res;
	}

	static AgyLifecycleFixture startSession(string name, out TestDir dir)
	{
		dir = TestDir(name);
		auto f = new AgyLifecycleFixture(dir.path);
		f.start();
		socketManager.loop();
		f.reply(`{"sessionId":"X"}`);
		return f;
	}

	static void assertRetired(AgyLifecycleFixture f)
	{
		assert(f.published("cydo/task_diagnostic").length == 1);
		assert(f.endings == [EndingCause.lost]);
		assert(f.methods[$ - 2 .. $] == ["session/cancel", "session/close"]);
		// The frame broke the protocol, so the worker retires without waiting for the close reply.
		assert(f.server.protocolBroken);
		socketManager.loop();
		assert(f.server.dead);
		assert(f.exits.length == 1);
		f.assertLeaseFree();
	}

	// S1: prompt; X; interrupt; bare F(X); reply cancelled; idle full F(X) without name;
	// verify notification + exitCode -1 + liveHistory; third update retires session.
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s1", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "run slow command")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.interrupt();
		f.conn.feed(bareFailed("call-1"));
		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1 && resultsFor(f, "call-1").length == 1);

		f.conn.feed(fullFailed("call-1"));
		socketManager.loop();
		assert(f.session.alive && f.exits.length == 0 && f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1);
		auto res = resultsFor(f, "call-1");
		assert(res.length == 2);
		assert(res[$ - 1].turnActivity == TranslatedEvent.TurnActivity.notification);
		auto late = translatedEventAs!ItemResultEvent(res[$ - 1].translated);
		assert(late.is_error && late.tool_result.json == `{"exitCode":-1}`);
		assert(late.content.json.indexOf("Command was terminated by signal or canceled.") >= 0);

		bool foundLate;
		async({
			auto hist = (cast(AgySession) f.session).liveHistory();
			foreach (ev; hist.events)
				if (ev.translated.indexOf("Command was terminated by signal or canceled.") >= 0)
					foundLate = true;
		}).ignoreResult();
		socketManager.loop();
		assert(foundLate);

		// Third update retires session without emitting any extra completion or result.
		f.conn.feed(bareFailed("call-1"));
		assertRetired(f);
		assert(countCompletedFor(f, "call-1") == 1 && resultsFor(f, "call-1").length == 2);
	}

	// S2: queued second prompt dispatched right after cancelled reply, then full F(X),
	// then second turn completes with end_turn (R7).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s2", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.interrupt();
		f.session.sendMessage([ContentBlock("text", "queued-second")]).ignoreResult();
		socketManager.loop();
		assert(f.promptIds == [2L]);
		f.conn.feed(bareFailed("call-1"));
		f.replyTo(2, `{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.promptIds == [2L, 3]);
		assert(f.published("turn/result").length == 1);
		assert(f.methods[$ - 1] == "session/prompt");

		f.conn.feed(fullFailed("call-1"));
		assert(f.session.inputState == InputState.busy);
		f.conn.feed(sessionUpdateFrame(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"second-ok"}}`));
		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":1}}`);
		socketManager.loop();

		assert(f.session.alive && f.exits.length == 0 && f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1);
		auto res = resultsFor(f, "call-1");
		assert(res.length == 2);
		assert(translatedEventAs!ItemResultEvent(res[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
		auto turns = f.published("turn/result");
		assert(turns.length == 2);
		auto secondTurn = translatedEventAs!TurnResultEvent(turns[$ - 1].translated);
		assert(secondTurn.subtype == "success" && secondTurn.result == "second-ok");
		assert(f.endings.length == 0);

		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// S3: prompt; X; interrupt; bare F(X); reply is JSON-RPC error; idle full F(X) accepted (R8 #3).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s3", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.interrupt();
		f.conn.feed(bareFailed("call-1"));
		f.reply(`{"code":-32000,"message":"cancelled"}`, null, true);

		auto turns = f.published("turn/result");
		assert(turns.length == 1);
		auto errTurn = translatedEventAs!TurnResultEvent(turns[0].translated);
		assert(errTurn.subtype == "error" && errTurn.is_error);
		assert(errTurn.errors.length == 1 && errTurn.errors[0].indexOf("cancelled") >= 0);
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);

		f.conn.feed(fullFailed("call-1"));
		socketManager.loop();
		assert(f.session.alive && f.exits.length == 0 && f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1);
		auto res = resultsFor(f, "call-1");
		assert(res.length == 2);
		assert(res[$ - 1].turnActivity == TranslatedEvent.TurnActivity.notification);
		assert(translatedEventAs!ItemResultEvent(res[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
		assert(f.endings.length == 0);

		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// S4: shutdown-initiated cancel (EndMode.cancelTurn); bare F(X); reply cancelled -> session/close;
	// full F(X) while closing is ignored without diagnostic.
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s4", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.end(EndMode.cancelTurn);
		assert(f.methods[$ - 1] == "session/cancel");
		f.conn.feed(bareFailed("call-1"));
		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.methods[$ - 1] == "session/close");

		f.conn.feed(fullFailed("call-1"));
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1 && resultsFor(f, "call-1").length == 1);
		assert(f.endings.length == 0);
		f.finish();
	}

	// S5: as S4, but prompt reply is JSON-RPC error -> full F(X) while closing ignored without diagnostic (R8 #3).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s5", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.end(EndMode.cancelTurn);
		assert(f.methods[$ - 1] == "session/cancel");
		f.conn.feed(bareFailed("call-1"));
		f.reply(`{"code":-32000,"message":"cancelled"}`, null, true);
		assert(f.methods[$ - 1] == "session/close");

		f.conn.feed(fullFailed("call-1"));
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1 && resultsFor(f, "call-1").length == 1);
		assert(f.endings.length == 0);
		f.finish();
	}

	// S6: as S4, but full F(X) arrives BEFORE the reply -> accepted as turn output with result only,
	// not tagged as notification; then session closes normally.
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s6", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.end(EndMode.cancelTurn);
		assert(f.methods[$ - 1] == "session/cancel");
		f.conn.feed(bareFailed("call-1"));
		f.conn.feed(fullFailed("call-1"));
		assert(f.published("cydo/task_diagnostic").length == 0);
		auto res = resultsFor(f, "call-1");
		assert(countCompletedFor(f, "call-1") == 1 && res.length == 2);
		assert(res[$ - 1].turnActivity != TranslatedEvent.TurnActivity.notification);

		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.methods[$ - 1] == "session/close");
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(f.endings.length == 0);
		f.finish();
	}

	// S7: prompt A with daemon X ends with end_turn; idle interrupt() writes session/cancel;
	// bare F(X) is ordinary idle output (notification); full F(X) enriches the result (previously retired the session).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s7", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "daemon")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("daemon-1"));
		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":1}}`);

		f.session.interrupt();
		assert(f.methods[$ - 1] == "session/cancel");
		f.conn.feed(bareFailed("daemon-1"));
		socketManager.loop();
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
		auto completed = f.published("item/completed");
		auto res = resultsFor(f, "daemon-1");
		assert(countCompletedFor(f, "daemon-1") == 1 && res.length == 1);
		assert(completed[$ - 1].turnActivity == TranslatedEvent.TurnActivity.notification);
		assert(res[0].turnActivity == TranslatedEvent.TurnActivity.notification);

		f.conn.feed(fullFailed("daemon-1"));
		assert(f.session.alive && !f.server.protocolBroken);
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "daemon-1") == 1);
		auto paired = resultsFor(f, "daemon-1");
		assert(paired.length == 2);
		assert(translatedEventAs!ItemResultEvent(paired[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// S8: prompt A with daemon X ends; prompt B; interrupt(); bare F(X) during B; reply;
	// full F(X) enriches the result (previously retired the session).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s8", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt-a")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("daemon-1"));
		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":1}}`);

		f.session.sendMessage([ContentBlock("text", "prompt-b")]).ignoreResult();
		socketManager.loop();
		f.session.interrupt();
		f.conn.feed(bareFailed("daemon-1"));
		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "daemon-1") == 1 && resultsFor(f, "daemon-1").length == 1);

		f.conn.feed(fullFailed("daemon-1"));
		assert(f.session.alive && !f.server.protocolBroken);
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "daemon-1") == 1);
		auto paired = resultsFor(f, "daemon-1");
		assert(paired.length == 2);
		assert(translatedEventAs!ItemResultEvent(paired[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// S9: prompt; X completes with output; interrupt(); reply cancelled; failed duplicate for X ->
	// retired; X's only result is the original successful one with its output (R7).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s9", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-ok"));
		f.conn.feed(fullCompleted("call-ok"));
		f.session.interrupt();
		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.published("cydo/task_diagnostic").length == 0);

		f.conn.feed(fullFailed("call-ok"));
		assertRetired(f);
		assert(countCompletedFor(f, "call-ok") == 1);
		auto res = resultsFor(f, "call-ok");
		assert(res.length == 1);
		auto orig = translatedEventAs!ItemResultEvent(res[0].translated);
		assert(!orig.is_error && orig.content.json.indexOf("ok") >= 0);
	}

	// S10: prompt; X; interrupt(); full F(X); reply; bare F(X) -> retired;
	// X still has exactly 1 item/result carrying the full output and exit code (R8 #2).
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s10", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.interrupt();
		f.conn.feed(fullFailed("call-1"));
		f.reply(`{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.published("cydo/task_diagnostic").length == 0);

		f.conn.feed(bareFailed("call-1"));
		assertRetired(f);
		assert(countCompletedFor(f, "call-1") == 1);
		auto res = resultsFor(f, "call-1");
		assert(res.length == 1);
		auto orig = translatedEventAs!ItemResultEvent(res[0].translated);
		assert(orig.tool_result.json == `{"exitCode":-1}`);
		assert(orig.content.json.indexOf("Command was terminated by signal or canceled.") >= 0);
	}

	// S11: S2's setup, but the second turn settles before full F(X) arrives.
	// The full failure is accepted, where it previously expired.
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s11", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "first")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		f.session.interrupt();
		f.session.sendMessage([ContentBlock("text", "queued-second")]).ignoreResult();
		socketManager.loop();
		assert(f.promptIds == [2L]);
		f.conn.feed(bareFailed("call-1"));
		f.replyTo(2, `{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.promptIds == [2L, 3]);
		assert(f.published("turn/result").length == 1);
		assert(f.methods[$ - 1] == "session/prompt");

		f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":1}}`);
		socketManager.loop();
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);

		f.conn.feed(fullFailed("call-1"));
		assert(f.session.alive && !f.server.protocolBroken);
		assert(f.published("cydo/task_diagnostic").length == 0);
		assert(countCompletedFor(f, "call-1") == 1);
		auto paired = resultsFor(f, "call-1");
		assert(paired.length == 2);
		assert(translatedEventAs!ItemResultEvent(paired[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}

	// S12: Unknown id and completed for cancelledBare id after cancel each
	// end the session without extra tool events. An in_progress update and text do not.
	// A full failure after an uncancelled end_turn used to fail too. It now completes the pair.
	struct RejectCase
	{
		bool cancelTurn;
		bool retires;
		string frame;
	}
	foreach (tc; [
		RejectCase(true, true, fullFailed("unknown-id")),
		RejectCase(true, false, sessionUpdateFrame(`{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"in_progress"}`)),
		RejectCase(true, true, fullCompleted("call-1")),
		RejectCase(true, false, sessionUpdateFrame(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"unexpected"}}`)),
		RejectCase(false, false, fullFailed("call-1")),
	])
	{
		TestDir dir;
		auto f = startSession("agy-7bb-s12", dir);
		scope (exit) f.assertWritesComplete();

		f.session.sendMessage([ContentBlock("text", "prompt")]).ignoreResult();
		socketManager.loop();
		f.conn.feed(toolStart("call-1"));
		if (tc.cancelTurn)
			f.session.interrupt();
		f.conn.feed(bareFailed("call-1"));
		f.reply(tc.cancelTurn
			? `{"stopReason":"cancelled","usage":{"inputTokens":1,"outputTokens":1}}`
			: `{"stopReason":"end_turn","usage":{"inputTokens":1,"outputTokens":1}}`);
		assert(f.published("cydo/task_diagnostic").length == 0);

		f.conn.feed(tc.frame);
		assert(countCompletedFor(f, "call-1") == 1);
		if (tc.retires)
		{
			assertRetired(f);
			assert(resultsFor(f, "call-1").length == 1 && f.published("item/result").length == 1);
		}
		else if (tc.cancelTurn)
		{
			assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
			f.session.end(EndMode.finishTurn);
			f.finish();
		}
		else
		{
			assert(f.session.alive && !f.server.protocolBroken);
			assert(f.published("cydo/task_diagnostic").length == 0);
			auto paired = resultsFor(f, "call-1");
			assert(paired.length == 2 && f.published("item/result").length == 2);
			assert(translatedEventAs!ItemResultEvent(paired[$ - 1].translated).tool_result.json == `{"exitCode":-1}`);
			f.session.end(EndMode.finishTurn);
			f.finish();
		}
		assert(f.published("item/completed").length == 1);
	}
}

@("buildAgyAcpCmd launches plain ACP server without --worker")
unittest
{
	import std.algorithm.searching : canFind;

	auto base = buildAgyAcpCmd("/bin/agy", "/tmp/gemini", "app-data", false);
	assert(base == [
		"/bin/agy", "acp", "--stdio", "--disable-telemetry",
		"--gemini-dir", "/tmp/gemini", "--app-data-dir", "app-data",
	]);
	assert(!base.canFind("--worker"));
	assert(!base.canFind("--process-per-session"));
	assert(!base.canFind("--dangerously-skip-permissions"));

	auto bypass = buildAgyAcpCmd("/bin/agy", "/tmp/gemini", "app-data", true);
	assert(bypass == base ~ ["--dangerously-skip-permissions"]);
}

version (unittest) import cydo.agent.drivers.agy_subagents_test :
	depthRoot, depthChild, depthGrandchild, restoreAgyDepthFixture,
	parallelRoot, parallelA, parallelB, restoreAgyParallelFixture;

version (unittest) private Promise!DriverHistory readAgyDepthHistory(AgyLifecycleFixture f,
	HistoryTarget target, DriverHistoryLockPolicy policy = DriverHistoryLockPolicy.wait,
	AgentSession owner = null)
{
	return f.agent.loadHistory(depthRoot, f.launch.nativeHistoryProfile, () => owner, delegate const(bool[string])() { return null; },
		() => resolve(new DriverHistoryLaunch(1, policy, f.launch, SessionConfig.init)), target);
}

@("Antigravity enumerates the owner without listing its child or grandchild as importable sessions")
unittest
{
	auto dir = TestDir("agy-enumerate-subagents");
	auto f = new AgyLifecycleFixture(dir.path);
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	assert(f.agent.enumerateAllSessions(f.launch.nativeHistoryProfile).map!(s => s.sessionId).array ==
		[depthRoot]);
}

@("Antigravity stopped subagent history waits on the owner lock and reports the owner for busy exports")
unittest
{
	import core.sys.posix.unistd : close;
	import cydo.foundation.testing : drainNextTicks;

	auto dir = TestDir("agy-child-history-lock");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	auto fd = f.takeLock();
	assert(fd >= 0);
	scope (failure) if (fd >= 0) close(fd);

	enum target = HistoryTarget(TaskResourceKind.agy_subagent, depthGrandchild);
	bool resolved;
	readAgyDepthHistory(f, target).then((DriverHistory h) { resolved = true; },
		(Exception e) { assert(false, e.msg); }).ignoreResult();
	Exception busy;
	readAgyDepthHistory(f, target, DriverHistoryLockPolicy.failIfBusy)
		.then((DriverHistory) { assert(false, "Busy export unexpectedly succeeded"); },
			(Exception e) { busy = e; }).ignoreResult();
	drainNextTicks();
	assert(busy !is null && busy.msg.startsWith("Antigravity task 1 has a live or loading worker"));
	assert(f.spawns.length == 0 && !resolved);

	close(fd);
	fd = -1;
	socketManager.loop();
	assert(f.spawns == [typeid(AgyHistoryLoadHandler)] && !resolved);
	f.reply("{}", f.historyConn);
	assert(resolved);
	f.assertLeaseFree();
}

@("Antigravity loads the stopped owner's subagent with no MCP servers and prepends its opening prompt")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import std.algorithm : canFind;

	foreach (stale; [false, true])
	{
		auto dir = TestDir("agy-child-history");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bool recordedUsage;
		f.agent.onTokenUsage((_) { recordedUsage = true; });
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		if (stale)
			rmdirRecurse(buildPath(f.launch.nativeHistoryProfile.root, "brain", depthGrandchild));
		DriverHistory history;
		auto target = HistoryTarget(TaskResourceKind.agy_subagent, stale ? depthChild : depthGrandchild);
		readAgyDepthHistory(f, target).then((DriverHistory h) { history = h; },
			(Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();

		assert(f.spawns == [typeid(AgyHistoryLoadHandler)]);
		assert(f.methods(f.historyConn) == ["session/load"]);
		auto request = jsonParse!JsonRpcRequest(f.historyConn.sent[0]);
		auto params = request.params.deserializeTo!AcpSessionLoadParams();
		assert(params.sessionId == target.id && params.mcpServers.length == 0);
		assert(toJson(request.params["mcpServers"]) == "[]");

		agyBoundaryUpdate(f.historyConn, target.id, agyBoundaryChunk("user", "old child prompt"));
		agyBoundaryUpdate(f.historyConn, target.id, agyBoundaryChunk("agent", "old child reply", "step-1"));
		agyBoundaryUpdate(f.historyConn, target.id, agyBoundaryChunk("user", "next child prompt"));
		agyBoundaryUpdate(f.historyConn, target.id, agyBoundaryChunk("agent", "next child reply", "step-3"));
		f.reply("{}", f.historyConn);
		assert(!history.missingResource && !recordedUsage);
		assert(history.events.length > 1 && translatedEventHead(history.events[0].translated).type == "item/started");
		assert(translatedEventAs!ItemStartedEvent(history.events[0].translated).text == (stale ? "WIRE_CHILD A" : "WIRE_GRAND"));
		assert(history.events[1 .. $].canFind!(e => e.translated.canFind("old child reply")));
		assert(agyBoundaryRows(history.events) == ["user ", "user ", "stop ", "user ", "stop "]);
		f.assertLeaseFree();
	}
}

@("Antigravity cold child history reports missing directories and unrelated conversations without spawning")
unittest
{
	auto dir = TestDir("agy-missing-child-history");
	auto f = new AgyLifecycleFixture(dir.path);
	auto profile = f.launch.nativeHistoryProfile.root;
	restoreAgyDepthFixture(profile);
	rmdirRecurse(buildPath(profile, "brain", depthGrandchild));

	enum outside = "d169a5d3-6022-4929-842e-1b26dd07c7ff";
	auto outsideDirectory = buildPath(profile, "brain", outside, ".system_generated", "logs");
	mkdirRecurse(outsideDirectory);
	import std.file : write;
	write(buildPath(outsideDirectory, "transcript_full.jsonl"),
		import("agy-subagents/extra-mailbox/" ~ outside ~ "/.system_generated/logs/transcript_full.jsonl"));

	foreach (id; [depthGrandchild, outside])
	{
		bool missing;
		readAgyDepthHistory(f, HistoryTarget(TaskResourceKind.agy_subagent, id))
			.then((DriverHistory h) { missing = h.missingResource; },
				(Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();
		assert(missing && f.spawns.length == 0);
		f.assertLeaseFree();
	}
}

@("Antigravity maps only the worker's session-not-found code to missing subagent history")
unittest
{
	foreach (code; [-32002, -32000])
	{
		auto dir = TestDir("agy-missing-child-load");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		bool missing;
		Exception failure;
		enum target = HistoryTarget(TaskResourceKind.agy_subagent, depthGrandchild);
		readAgyDepthHistory(f, target).then((DriverHistory h) { missing = h.missingResource; },
			(Exception e) { failure = e; }).ignoreResult();
		socketManager.loop();
		assert(f.methods(f.historyConn) == ["session/load"]);
		f.reply(format(`{"code":%s,"message":"Session not found"}`, code), f.historyConn, error: true);
		if (code == -32002)
			assert(missing && failure is null);
		else
		{
			auto rpcFailure = cast(JsonRpcException) failure;
			assert(!missing && rpcFailure !is null && rpcFailure.error.code == code);
		}
		f.assertLeaseFree();
	}
}

@("Antigravity discovers the surviving child of a live or stopped owner")
unittest
{
	import std.datetime : DateTime, SysTime, UTC;

	foreach (live; [false, true])
	{
		auto dir = TestDir("agy-owner-subagents");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		rmdirRecurse(buildPath(f.launch.nativeHistoryProfile.root, "brain", depthGrandchild));
		if (live)
		{
			f.start();
			socketManager.loop();
			f.reply(toJson(AcpSessionResult(depthRoot)));
		}

		DriverHistory history;
		readAgyDepthHistory(f, HistoryTarget.init, DriverHistoryLockPolicy.wait, f.session)
			.then((DriverHistory h) { history = h; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
		socketManager.loop();
		if (live)
		{
			assert(f.spawns == [typeid(AgySession)]);
			f.session.end(EndMode.finishTurn);
			f.finish();
		}
		else
		{
			assert(f.methods(f.historyConn) == ["session/load"]);
			f.reply("{}", f.historyConn);
		}

		assert(history.resources.map!(d => d.resource.id).array == [depthChild]);
		assert(history.resources.map!(d => d.parentId).array == [cast(string) null]);
		auto second = SysTime(DateTime(2026, 12, 17, 5, 45, 27), UTC()).stdTime;
		assert(history.resources[0].createdAt == second + 4_651_523);
		assert(history.resources[0].lastActive == history.resources[0].createdAt);
	}
}

version (unittest) import cydo.agent.contract : TaskResource;

version (unittest)
{
	private enum depthChildCall = "06552c6e-569d-43dd-b399-d65ec35c0a64";
	private enum depthGrandchildCall = "426d9d0a-ed63-4488-819f-0080016b0ee3";

	package(cydo) void feedAgyRouteUpdate(AgyLifecycleFixture f, string id, string update)
	{
		f.conn.feed(format(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":%s}}`,
			id, update));
		socketManager.loop();
		f.assertNativeHistorySampled();
	}

	private void completeAgySpawn(AgyLifecycleFixture f, string parent, string call, string kind)
	{
		if (kind == "tool_call_update")
			feedAgyRouteUpdate(f, parent, format(
				`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"invoke_subagent","title":"Spawn","status":"in_progress"}`,
				call));
		feedAgyRouteUpdate(f, parent, format(
			`{"sessionUpdate":"%s","toolCallId":"%s","name":"invoke_subagent","title":"Spawn","status":"completed"}`,
			kind, call));
	}

	package(cydo) void assertAgyAttach(AgyLifecycleFixture f, string id)
	{
		import ae.utils.jsonrpc : JsonRpcRequest;
		auto request = jsonParse!JsonRpcRequest(f.conn.sent[$ - 1]);
		assert(request.method == "session/load");
		auto params = request.params.deserializeTo!AcpSessionLoadParams();
		assert(params.sessionId == id && params.cwd == f.launch.workDir);
		assert(toJson(request.params["mcpServers"]) == "[]");
		assert("_meta" !in request.params);
	}

	package(cydo) void startAgyRoutePrompt(AgyLifecycleFixture f)
	{
		f.session.sendMessage([ContentBlock("text", "spawn a child")]).ignoreResult();
		socketManager.loop();
		assert(f.methods[$ - 1] == "session/prompt");
	}

	package(cydo) void replyAgyRoutePrompt(AgyLifecycleFixture f, string stopReason = "end_turn")
	{
		import ae.utils.jsonrpc : JsonRpcRequest;
		import cydo.foundation.json : SerializedObject;
		foreach_reverse (line; f.conn.sent)
		{
			auto packet = jsonParse!(SerializedObject!(immutable char))(line);
			if ("method" in packet && packet["method"].deserializeTo!string() == "session/prompt")
			{
				auto request = packet.deserializeTo!JsonRpcRequest();
				f.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"%s"}}`,
					toJson(request.id), stopReason));
				socketManager.loop();
				f.assertNativeHistorySampled();
				return;
			}
		}
		assert(false, "Missing root prompt");
	}
}

@("Antigravity discovers a live child and its grandchild through their parent callbacks")
unittest
{
	foreach (replay; [false, true])
	{
		auto dir = TestDir("agy-live-discovery");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start();
		auto owner = cast(AgySession) f.session;
		ResourceDiscovery[] children, grandchildren;
		AgentSession child;
		owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
			children ~= edge;
			child = owner.attachResource(edge);
			child.onResourceDiscovered = (ref ResourceDiscovery descendant) {
				grandchildren ~= descendant;
				return true;
			};
			return true;
		};
		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
		assert(children.length == 1 && child !is null);
		assert(children[0].resource == TaskResource(TaskResourceKind.agy_subagent, depthChild));
		assert(children[0].parentId is null && children[0].toolUseId == depthChildCall);
		assert(children[0].createdAt == 0 && children[0].lastActive == 0);
		assertAgyAttach(f, depthChild);
		if (!replay)
			f.reply();
		completeAgySpawn(f, depthChild, depthGrandchildCall, "tool_call");
		if (replay)
			f.reply();
		assert(children.length == 1 && grandchildren.length == 1);
		assert(grandchildren[0].resource.id == depthGrandchild);
		assert(grandchildren[0].parentId == depthChild && grandchildren[0].toolUseId == depthGrandchildCall);
		assert(grandchildren[0].createdAt == 0 && grandchildren[0].lastActive == 0);

		replyAgyRoutePrompt(f);
		assert(f.published("cydo/task_diagnostic").length == 0);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity serves replayed child history after opening and serializes resumed child attachments")
unittest
{
	import std.algorithm : canFind;

	auto dir = TestDir("agy-live-child-history");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(depthRoot, effort: "high");
	auto owner = cast(AgySession) f.session;
	string[] discovered;
	AgentSession child, grandchild;
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		assert(edge.createdAt == 0 && edge.lastActive == 0);
		discovered ~= edge.resource.id;
		if (edge.resource.id == depthGrandchild)
			grandchild = owner.attachResource(edge);
		return true;
	};

	enum target = HistoryTarget(TaskResourceKind.agy_subagent, depthChild);
	DriverHistory fromOwner, fromRoute;
	bool ownerResolved;
	readAgyDepthHistory(f, target, DriverHistoryLockPolicy.wait, owner)
		.then((DriverHistory h) { fromOwner = h; ownerResolved = true; },
			(Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(!ownerResolved && discovered.length == 0 && f.methods == ["session/load"]);
	f.reply(toJson(AcpSessionResult(depthRoot)));
	assert(!ownerResolved && f.methods == ["session/load", "session/set_config_option"]);

	// Explicit attachment during configuration must wait for the owner.
	child = owner.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, depthChild)));
	assert(f.methods == ["session/load", "session/set_config_option"]);
	f.reply(`{"configOptions":[]}`);
	assert(discovered == [depthChild, depthGrandchild] && grandchild !is null);
	assert(!ownerResolved && f.methods == ["session/load", "session/set_config_option", "session/load"]);
	assertAgyAttach(f, depthChild);
	f.update(depthChild);
	assert(!ownerResolved);
	f.reply();
	assertAgyAttach(f, depthGrandchild);
	f.reply();

	readAgyDepthHistory(f, target, DriverHistoryLockPolicy.wait, child)
		.then((DriverHistory h) { fromRoute = h; }, (Exception e) { assert(false, e.msg); }).ignoreResult();
	socketManager.loop();
	assert(ownerResolved && fromRoute.events.length > 1);
	assert(fromRoute.events.map!(e => e.translated).array == fromOwner.events.map!(e => e.translated).array);
	assert(translatedEventAs!ItemStartedEvent(fromRoute.events[0].translated).text == "WIRE_CHILD A");
	assert(fromRoute.events[1 .. $].canFind!(e =>
		translatedEventHead(e.translated).type == "item/delta" &&
		translatedEventAs!ItemDeltaEvent(e.translated).content == "old reply"));
	assert(f.spawns == [typeid(AgySession)]);

	int[] childExits, grandchildExits;
	child.onExit = (int status) { childExits ~= status; };
	grandchild.onExit = (int status) { grandchildExits ~= status; };
	f.session.end(EndMode.finishTurn);
	f.finish();
	assert(childExits == f.exits && grandchildExits == f.exits);
}

@("Antigravity rejects live history for an in-tree subagent without an attached route")
unittest
{
	import std.algorithm : endsWith;

	auto dir = TestDir("agy-unattached-child-history");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start();
	socketManager.loop();
	f.reply(toJson(AcpSessionResult(depthRoot)));

	Exception failure;
	enum target = HistoryTarget(TaskResourceKind.agy_subagent, depthGrandchild);
	readAgyDepthHistory(f, target, DriverHistoryLockPolicy.wait, f.session)
		.then((DriverHistory) { assert(false, "Unattached subagent history unexpectedly succeeded"); },
			(Exception e) { failure = e; }).ignoreResult();
	socketManager.loop();
	assert(failure !is null && failure.msg.endsWith("is in the owner's tree but has no attached route"));
	assert(f.spawns == [typeid(AgySession)]);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

version (unittest) private final class AgyDetachedLoadFixture
{
	AgyLifecycleFixture f;
	AgentSession child;
	TranslatedEvent[] childEvents;
	EndingCause[] endings;
	int[] exits;

	this(string path)
	{
		f = new AgyLifecycleFixture(path);
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start();
		f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
			assert(edge.resource.id == depthChild);
			child = f.session.attachResource(edge);
			child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
			child.onEnding = (EndingCause cause, string) { endings ~= cause; };
			child.onExit = (int status) { exits ~= status; };
			return true;
		};
		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
		assertAgyAttach(f, depthChild);
	}

	void detach()
	{
		child.end(EndMode.finishTurn);
		socketManager.loop();
		assertDetached();
	}

	void assertDetached()
	{
		assert(!child.alive && !childEvents.length && endings == [EndingCause.requested] && exits == [0]);
	}
}

@("Antigravity keeps the owner usable after a detached child's load replay tail")
unittest
{
	auto dir = TestDir("agy-detached-load-tail");
	auto fixture = new AgyDetachedLoadFixture(dir.path);
	auto f = fixture.f;
	scope (exit) f.assertWritesComplete();

	f.update(depthChild);
	fixture.detach();
	f.update(depthChild);
	assert(f.session.alive && !f.server.protocolBroken, "Detached child replay retired the owner");
	f.reply();
	replyAgyRoutePrompt(f);

	auto priorRequests = f.methods.length;
	startAgyRoutePrompt(f);
	assert(f.methods.length == priorRequests + 1);
	auto priorResults = f.published("turn/result").length;
	replyAgyRoutePrompt(f);
	auto results = f.published("turn/result");
	assert(results.length == priorResults + 1);
	assert(translatedEventAs!TurnResultEvent(results[$ - 1].translated).subtype == "success");
	assert(f.published("cydo/task_diagnostic").length == 0);

	f.session.end(EndMode.finishTurn);
	f.finish();
	fixture.assertDetached();
}

@("Antigravity ignores detached child traffic after its load reply and rejects unknown sessions")
unittest
{
	import std.algorithm : canFind;

	auto dir = TestDir("agy-detached-after-load");
	auto fixture = new AgyDetachedLoadFixture(dir.path);
	auto f = fixture.f;
	scope (exit) f.assertWritesComplete();

	fixture.detach();
	f.reply();
	assert(f.session.alive && !f.server.protocolBroken && f.exits.length == 0);

	feedAgyRouteUpdate(f, depthChild, `{"sessionUpdate":"usage_update","used":50,"size":1000}`);
	f.update(depthChild);
	assert(f.session.alive && !f.server.protocolBroken && f.exits.length == 0,
		"Detached child traffic after the load reply retired the owner");
	assert(f.published("cydo/task_diagnostic").length == 0);
	replyAgyRoutePrompt(f);
	auto results = f.published("turn/result");
	assert(translatedEventAs!TurnResultEvent(results[$ - 1].translated).subtype == "success");

	enum unknown = "never-bound";
	f.update(unknown);
	assert(!f.session.alive && f.server.protocolBroken && f.exits == [1]);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1);
	auto diagnostic = translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated);
	assert(diagnostic.subject == "Antigravity session failed");
	assert(diagnostic.body.canFind("sent session/update for session " ~ unknown ~ " while bound to " ~ depthRoot));
	assert(diagnostics[0].retainAcrossReload);
	f.assertLeaseFree();
	fixture.assertDetached();
}

@("Antigravity keeps an old load's replay tail out of a reattached child's history")
unittest
{
	auto dir = TestDir("agy-reattached-load-tail");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyParallelFixture(f.launch.nativeHistoryProfile.root);
	f.start();
	socketManager.loop();
	f.reply(toJson(AcpSessionResult(parallelRoot)));
	startAgyRoutePrompt(f);

	auto priorRequests = f.methods.length;
	auto oldChild = f.session.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, parallelA)));
	assertAgyAttach(f, parallelA);
	f.session.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, parallelB)));
	oldChild.end(EndMode.finishTurn);
	socketManager.loop();
	assert(!oldChild.alive);
	auto child = f.session.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, parallelA)));
	assert(child !is null && child !is oldChild);
	assert(f.methods.length == priorRequests + 1);
	f.update(parallelA);
	f.reply();
	assert(f.methods.length == priorRequests + 2);
	assertAgyAttach(f, parallelB);

	feedAgyRouteUpdate(f, parallelA,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"gap chunk"}}`);
	assert(f.session.alive && !f.server.protocolBroken && f.methods.length == priorRequests + 2);
	f.reply();
	assert(f.methods.length == priorRequests + 3);
	assertAgyAttach(f, parallelA);
	feedAgyRouteUpdate(f, parallelA,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"fresh replay"}}`);
	f.reply();

	bool resolved;
	string[] deltas;
	readAgyDepthHistory(f, HistoryTarget(TaskResourceKind.agy_subagent, parallelA), DriverHistoryLockPolicy.wait, child)
		.then((DriverHistory history) {
			resolved = true;
			foreach (event; history.events)
				if (translatedEventHead(event.translated).type == "item/delta")
					deltas ~= translatedEventAs!ItemDeltaEvent(event.translated).content;
		}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	assert(resolved && deltas == ["fresh replay"], "Reattached child inherited replay from before its own load");
	replyAgyRoutePrompt(f);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

version (unittest) private void requestAgyDetachedPermission(AgyLifecycleFixture f, int id,
	bool compound, string call)
{
	auto sid = compound ? depthRoot : depthChild;
	auto wireCall = compound ? depthChild ~ ":" ~ call : call;
	f.conn.feed(format(
		`{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{"sessionId":"%s","toolCall":{"toolCallId":"%s","name":"read_file"},"options":[{"optionId":"allow","kind":"allow_once"}]}}`,
		id, sid, wireCall));
	socketManager.loop();
}

@("Antigravity shares cancellation for both permission addresses while a replacement is queued")
unittest
{
	foreach (rootFirst; [true, false])
	{
		auto dir = TestDir("agy-queued-permission");
		auto fixture = new AgyDetachedLoadFixture(dir.path);
		auto f = fixture.f;
		scope (exit) f.assertWritesComplete();

		fixture.detach();
		auto replacement = f.session.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, depthChild)));
		int policyCalls;
		(cast(PermissionPromptSession) replacement).onPreToolUse = (ToolPermissionRequest) {
			policyCalls++;
			return ToolCallRuling(ToolCallDecision.allow);
		};

		requestAgyDetachedPermission(f, 90, rootFirst, "queued");
		requestAgyDetachedPermission(f, 91, !rootFirst, "queued");
		assert(agyPermissionReply(f.conn, 90).outcome.outcome == "cancelled", "First queued permission was not cancelled");
		assert(agyPermissionReply(f.conn, 91).outcome.outcome == "cancelled", "Mirrored queued permission was not cancelled");
		assert(policyCalls == 0);

		f.reply();
		assertAgyAttach(f, depthChild);
		f.reply();
		requestAgyDetachedPermission(f, 92, !rootFirst, "queued");
		assert(agyPermissionReply(f.conn, 92).outcome.outcome == "cancelled",
			"Queued cancellation was lost when the replacement became eligible");
		requestAgyDetachedPermission(f, 93, rootFirst, "fresh");
		assert(agyPermissionReply(f.conn, 93).outcome.optionId == "allow" && policyCalls == 1);

		replyAgyRoutePrompt(f);
		assert(f.session.alive && !f.server.protocolBroken);
		f.session.end(EndMode.finishTurn);
		f.finish();
		fixture.assertDetached();
	}
}

@("Antigravity preserves a withdrawn child permission cancellation across reattach")
unittest
{
	auto dir = TestDir("agy-reattached-withdrawn-permission");
	auto fixture = new AgyDetachedLoadFixture(dir.path);
	auto f = fixture.f;
	scope (exit) f.assertWritesComplete();

	f.reply();
	auto decision = new Promise!string;
	string[] prompts, withdrawn;
	auto original = cast(PermissionPromptSession) fixture.child;
	original.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation) {
		prompts ~= prompt.toolUseId;
		return decision;
	};
	original.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };

	requestAgyDetachedPermission(f, 90, false, "withdrawn");
	assert(prompts == ["withdrawn"]);
	auto priorWrites = f.conn.sent.length;
	fixture.child.end(EndMode.finishTurn);
	socketManager.loop();
	assert(withdrawn == ["withdrawn"] && agyPermissionReply(f.conn, 90).outcome.outcome == "cancelled");
	assert(f.conn.sent.length == priorWrites + 1);

	auto replacement = f.session.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.agy_subagent, depthChild)));
	int policyCalls;
	(cast(PermissionPromptSession) replacement).onPreToolUse = (ToolPermissionRequest) {
		policyCalls++;
		return ToolCallRuling(ToolCallDecision.allow);
	};
	assertAgyAttach(f, depthChild);
	f.reply();
	requestAgyDetachedPermission(f, 91, true, "withdrawn");
	assert(agyPermissionReply(f.conn, 91).outcome.outcome == "cancelled" && policyCalls == 0,
		"Reattach lost the cancellation for a withdrawn prompt");
	priorWrites = f.conn.sent.length;
	decision.fulfill(`{"behavior":"allow"}`);
	socketManager.loop();
	assert(f.conn.sent.length == priorWrites);

	replyAgyRoutePrompt(f);
	assert(f.session.alive && !f.server.protocolBroken);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity completes a pending replayed child tool after the attach reply")
unittest
{
	auto dir = TestDir("agy-replayed-pending-tool");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start();
	auto owner = cast(AgySession) f.session;
	TranslatedEvent[] childEvents;
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		auto child = owner.attachResource(edge);
		child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
		return true;
	};
	socketManager.loop();
	f.reply(toJson(AcpSessionResult(depthRoot)));
	startAgyRoutePrompt(f);
	completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
	assertAgyAttach(f, depthChild);
	feedAgyRouteUpdate(f, depthChild,
		`{"sessionUpdate":"tool_call","toolCallId":"pending","name":"run_command","status":"pending"}`);
	f.reply();
	feedAgyRouteUpdate(f, depthChild,
		`{"sessionUpdate":"tool_call_update","toolCallId":"pending","status":"completed","rawOutput":{"exit_code":0}}`);
	replyAgyRoutePrompt(f);
	assert(agyEventKinds(childEvents) == ["completed", "result", "turn/result"]);
	assert(translatedEventAs!TurnResultEvent(childEvents[$ - 1].translated).subtype == "success");
	auto result = translatedEventAs!ItemResultEvent(childEvents[1].translated);
	assert(result.item_id == "pending" && !result.is_error);
	assert(result.tool_result.json == `{"exitCode":0}`);
	assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity admits child terminal tool updates after the root prompt until closing")
unittest
{
	enum End { completed, cancelled, closing }
	foreach (end; [End.completed, End.cancelled, End.closing])
	{
		auto dir = TestDir("agy-route-late-completion");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start();
		auto owner = cast(AgySession) f.session;
		TranslatedEvent[] childEvents;
		owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
			auto child = owner.attachResource(edge);
			child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
			return true;
		};
		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
		assertAgyAttach(f, depthChild);
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call","toolCallId":"daemon","name":"read_file","status":"pending"}`);
		f.reply();
		if (end == End.cancelled)
		{
			f.session.interrupt();
			feedAgyRouteUpdate(f, depthChild,
				`{"sessionUpdate":"tool_call_update","toolCallId":"daemon","status":"failed"}`);
			replyAgyRoutePrompt(f, "cancelled");
			assert(agyEventKinds(childEvents) == ["completed", "result", "turn/result"]);
		}
		else
		{
			replyAgyRoutePrompt(f);
			assert(agyEventKinds(childEvents) == ["turn/result"]);
		}
		assert(translatedEventAs!TurnResultEvent(childEvents[$ - 1].translated).subtype ==
			(end == End.cancelled ? "interrupted" : "success"));
		childEvents = null;
		if (end == End.closing)
			f.session.end(EndMode.finishTurn);
		feedAgyRouteUpdate(f, depthChild, format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"daemon","status":"%s","rawOutput":"daemon result"}`,
			end == End.cancelled ? "failed" : "completed"));
		assert(f.published("cydo/task_diagnostic").length == 0);
		if (end == End.closing)
			assert(childEvents.length == 0);
		else
		{
			assert(f.session.alive);
			assert(agyEventKinds(childEvents) ==
				(end == End.cancelled ? ["result"] : ["completed", "result"]));
			foreach (event; childEvents)
				assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
			auto result = translatedEventAs!ItemResultEvent(childEvents[$ - 1].translated);
			assert(result.item_id == "daemon" && result.content.json == `"daemon result"`);
			assert(result.is_error == (end == End.cancelled));
			f.session.end(EndMode.finishTurn);
		}
		f.finish();
	}
}

@("Antigravity suppresses descendant compound tool frames in both owner replay paths")
unittest
{
	foreach (resume; [false, true])
	{
		auto dir = TestDir("agy-compound-replay");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		string[] discoveries;
		if (resume)
		{
			f.start(depthRoot);
			f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
				discoveries ~= edge.resource.id;
				f.session.attachResource(edge);
				return true;
			};
		}
		DriverHistory history;
		bool resolved;
		readAgyDepthHistory(f, HistoryTarget.init, DriverHistoryLockPolicy.wait, f.session)
			.then((DriverHistory h) { history = h; resolved = true; },
				(Exception error) { assert(false, error.msg); }).ignoreResult();
		socketManager.loop();
		auto peer = resume ? f.conn : f.historyConn;
		assert(f.methods(peer) == ["session/load"]);
		peer.feed(format(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":{"sessionUpdate":"tool_call","toolCallId":"%s:mirror","name":"read_file","status":"in_progress"}}}`,
			depthRoot, depthChild));
		peer.feed(format(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":{"sessionUpdate":"tool_call_update","toolCallId":"%s:mirror","status":"completed"}}}`,
			depthRoot, depthChild));
		socketManager.loop();
		assert(discoveries.length == 0 && !resolved);
		assert(f.methods(peer) == ["session/load"]);
		f.reply("{}", peer);
		assert(resolved && history.events.length == 0);
		if (resume)
		{
			assert(discoveries == [depthChild, depthGrandchild]);
			assertAgyAttach(f, depthChild);
			f.reply();
			assertAgyAttach(f, depthGrandchild);
			f.reply();
			f.session.end(EndMode.finishTurn);
			f.finish();
		}
	}
}

@("Antigravity drains serialized child attaches during finishTurn")
unittest
{
	auto dir = TestDir("agy-finish-turn-attach");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start();
	auto owner = cast(AgySession) f.session;
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		auto child = owner.attachResource(edge);
		child.onResourceDiscovered = (ref ResourceDiscovery grandchild) {
			owner.attachResource(grandchild);
			return true;
		};
		return true;
	};
	socketManager.loop();
	f.reply(toJson(AcpSessionResult(depthRoot)));
	startAgyRoutePrompt(f);
	completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
	assertAgyAttach(f, depthChild);
	completeAgySpawn(f, depthChild, depthGrandchildCall, "tool_call");
	assertAgyAttach(f, depthChild);
	f.session.end(EndMode.finishTurn);
	assertAgyAttach(f, depthChild);
	f.reply();
	assertAgyAttach(f, depthGrandchild);
	f.reply();
	replyAgyRoutePrompt(f);
	f.finish();
}

@("Antigravity discovers late spawn completions on both owner and child routes")
unittest
{
	enum Spawn { owner, child, missingLaunch }
	foreach (spawn; [Spawn.owner, Spawn.child, Spawn.missingLaunch])
	{
		auto dir = TestDir("agy-late-spawn");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		if (spawn == Spawn.missingLaunch)
			rmdirRecurse(buildPath(f.launch.nativeHistoryProfile.root, "brain", depthGrandchild,
				".system_generated", "messages"));
		f.start();
		auto owner = cast(AgySession) f.session;
		ResourceDiscovery[] discoveries, childDiscoveries;
		TranslatedEvent[] childEvents;
		owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
			discoveries ~= edge;
			auto child = owner.attachResource(edge);
			child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
			child.onResourceDiscovered = (ref ResourceDiscovery descendant) {
				childDiscoveries ~= descendant;
				return true;
			};
			return true;
		};
		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		if (spawn != Spawn.owner)
		{
			completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
			assertAgyAttach(f, depthChild);
			f.reply();
		}
		auto parent = spawn == Spawn.owner ? depthRoot : depthChild;
		auto call = spawn == Spawn.owner ? depthChildCall : depthGrandchildCall;
		feedAgyRouteUpdate(f, parent, format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"invoke_subagent","status":"in_progress"}`, call));
		replyAgyRoutePrompt(f);
		assert(childDiscoveries.length == 0);
		childEvents = null;
		feedAgyRouteUpdate(f, parent, format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"%s","name":"invoke_subagent","status":"completed"}`, call));
		assert(discoveries.length == 1 && discoveries[0].resource.id == depthChild);
		auto diagnostics = f.published("cydo/task_diagnostic");
		if (spawn == Spawn.owner)
		{
			assert(childDiscoveries.length == 0 && diagnostics.length == 0);
			assertAgyAttach(f, depthChild);
			f.reply();
		}
		else
		{
			assert(agyEventKinds(childEvents) == ["completed", "result"]);
			foreach (event; childEvents)
				assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
			if (spawn == Spawn.child)
			{
				assert(childDiscoveries.length == 1 && diagnostics.length == 0);
				assert(childDiscoveries[0].resource.id == depthGrandchild && childDiscoveries[0].parentId == depthChild);
			}
			else
			{
				assert(childDiscoveries.length == 0 && diagnostics.length == 1);
				auto diagnostic = translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated);
				assert(diagnostic.subject == "Antigravity subagent discovery failed");
				assert(diagnostic.body == "No launch message matched invoke_subagent call " ~ call
					~ " in conversation " ~ parent);
				assert(diagnostics[0].retainAcrossReload);
			}
		}
		assert(f.session.alive);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity reports the confirmed process exit status to every attached route")
unittest
{
	foreach (status; [0, 3])
	{
		auto dir = TestDir("agy-route-confirmed-exit");
		auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start(depthRoot);
		AgentSession[] routes;
		EndingCause[] endings;
		int[] exits;
		f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
			auto route = f.session.attachResource(edge);
			routes ~= route;
			route.onEnding = (EndingCause cause, string) { endings ~= cause; };
			route.onExit = (int code) { exits ~= code; };
			return true;
		};
		socketManager.loop();
		f.reply();
		assert(routes.length == 2);
		assertAgyAttach(f, depthChild);
		f.reply();
		assertAgyAttach(f, depthGrandchild);
		f.reply();
		f.session.end(EndMode.finishTurn);
		f.reply();
		socketManager.loop();
		assert(f.server.state == AcpProcess.State.retiring);
		assert(endings.length == 2 && exits.length == 0 && f.exits.length == 0);
		foreach (route; routes)
			assert(route.inputClosed);
		f.server.confirmedExit(status);
		socketManager.loop();
		assert(endings.length == 2 && exits == [status, status] && f.exits == [status]);
		f.assertLeaseFree();
	}
}

@("Antigravity reports a child attach error and dispatches the next queued load")
unittest
{

	auto dir = TestDir("agy-route-attach-error");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyParallelFixture(f.launch.nativeHistoryProfile.root);
	f.start(parallelRoot);
	TranslatedEvent[] childEvents;
	int[] childExits;
	string[] discovered;
	f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
		assert(edge.parentId is null);
		discovered ~= edge.resource.id;
		auto route = f.session.attachResource(edge);
		if (discovered.length == 1)
		{
			route.onOutput = (TranslatedEvent event) { childEvents ~= event; };
			route.onExit = (int status) { childExits ~= status; };
		}
		return true;
	};
	socketManager.loop();
	f.reply();
	assert(discovered == [parallelA, parallelB] || discovered == [parallelB, parallelA]);
	assertAgyAttach(f, discovered[0]);
	f.reply(`{"code":-32000,"message":"child load failed"}`, error: true);
	assert(childEvents.length == 1 && childExits == [1]);
	auto diagnostic = translatedEventAs!TaskDiagnosticEvent(childEvents[0].translated);
	assert(diagnostic.subject == "Antigravity subagent attachment failed");
	assert(diagnostic.body == "child load failed");
	assertAgyAttach(f, discovered[1]);
	f.reply();
	assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
	assert(childExits == [1]);
}

@("Antigravity routes child output during a prompt and shows idle child output without starting a run")
unittest
{
	import std.algorithm : canFind;

	auto dir = TestDir("agy-route-admission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(depthRoot);
	auto owner = cast(AgySession) f.session;
	AgentSession child;
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		if (edge.resource.id == depthChild)
			child = owner.attachResource(edge);
		return true;
	};
	socketManager.loop();
	f.reply();
	assertAgyAttach(f, depthChild);
	f.reply();
	startAgyRoutePrompt(f);
	TranslatedEvent[] childEvents;
	child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
	auto raw = f.update(depthChild);
	assert(childEvents.canFind!(e => e.raw == raw));
	assert(!f.events.canFind!(e => e.raw == raw));

	replyAgyRoutePrompt(f);
	feedAgyRouteUpdate(f, depthChild, `{"sessionUpdate":"usage_update","used":50,"size":1000}`);
	assert(!childEvents.canFind!(e => translatedEventHead(e.translated).type == "session/context_usage"));
	assert(f.published("session/context_usage").length == 0);
	assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0);
	childEvents = null;
	auto idle = f.update(depthChild);
	assert(childEvents.length && childEvents[$ - 1].raw == idle);
	foreach (event; childEvents)
		assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
	assert(!owner.subagentRuns().running(depthChild));
	assert(f.published("cydo/task_diagnostic").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity suppresses root compound tool frames and fails unknown child prefixes")
unittest
{
	import std.algorithm : canFind;

	auto dir = TestDir("agy-compound-tool-frames");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(depthRoot);
	auto owner = cast(AgySession) f.session;
	int childDiscoveries;
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		if (edge.resource.id != depthChild || ++childDiscoveries == 1)
			return false;
		owner.attachResource(edge);
		return true;
	};
	socketManager.loop();
	f.reply();
	startAgyRoutePrompt(f);

	auto before = f.events.length;
	feedAgyRouteUpdate(f, depthRoot, format(
		`{"sessionUpdate":"tool_call","toolCallId":"%s:call","name":"read_file","status":"in_progress"}`, depthChild));
	assert(f.session.inputState == InputState.busy);
	assert(childDiscoveries == 2);
	assertAgyAttach(f, depthChild);
	f.reply();
	assert(owner.translator_.openTools_.length == 0);
	feedAgyRouteUpdate(f, depthRoot, format(
		`{"sessionUpdate":"tool_call_update","toolCallId":"%s:call","status":"completed"}`, depthChild));
	assert(owner.translator_.openTools_.length == 0);
	assert(childDiscoveries == 2 && f.events.length == before);
	replyAgyRoutePrompt(f);
	assert(!f.events[before .. $].canFind!(e =>
		translatedEventHead(e.translated).item_id == depthChild ~ ":call"));

	startAgyRoutePrompt(f);
	feedAgyRouteUpdate(f, depthRoot,
		`{"sessionUpdate":"tool_call","toolCallId":"unknown:call","name":"read_file","status":"in_progress"}`);
	auto diagnostics = f.published("cydo/task_diagnostic");
	assert(diagnostics.length == 1);
	assert(translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated).body ==
		"Antigravity produced a compound tool id for unknown subagent unknown");
	replyAgyRoutePrompt(f);
	f.finish();
}

@("Antigravity deduplicates subagent permission prompts and answers each RPC with its own option")
unittest
{
	static struct Case
	{
		string name;
		bool rootFirst;
		bool both;
		bool late;
		bool deny;
		bool policyAllow;
		bool interrupt;
		bool grandchild;
		bool exit;
		bool knownUnattached;
		bool interruptAfterDecision;
		bool rejectDecision;
	}
	foreach (tc; [
		Case("root-only", true),
		Case("child-only"),
		Case("root-then-child", true, true),
		Case("child-then-root-late", false, true, true),
		Case("deny", true, true, false, true),
		Case("policy-allow", true, true, false, false, true),
		Case("interrupt", true, true, false, false, false, true),
		Case("discover-grandchild", true, false, false, false, false, false, true),
		Case("owner-exit", true, true, false, false, false, false, false, true),
		Case("known-unattached", true, false, false, false, false, false, false, false, true),
		Case("interrupt-after-decision", true, true, false, false, false, false, false, false, false, true),
		Case("rejected-decision", true, true, false, false, false, false, false, false, false, false, true),
	])
	{
		auto dir = TestDir("agy-route-permission-" ~ tc.name);
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start();
		auto owner = cast(AgySession) f.session;
		auto rootPermissions = cast(PermissionPromptSession) owner;
		rootPermissions.onToolPermissionRequest = (PermissionPrompt, PermissionEscalation) {
			assert(false, "Subagent permission reached the root prompt handler");
			return new Promise!string;
		};
		auto routedId = tc.grandchild ? depthGrandchild : depthChild;
		auto decision = new Promise!string;
		string[] prompts, withdrawn, discovered;
		int policyCalls;
		AgentSession route;
		ItemPermissionStage[] stages;
		ItemResultEvent[] results;
		owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
			assert(edge.createdAt == 0 && edge.lastActive == 0);
			discovered ~= edge.resource.id;
			if (edge.resource.id == routedId)
			{
				if (tc.knownUnattached && discovered.length == 1)
					return false;
				route = owner.attachResource(edge);
				route.onOutput = (TranslatedEvent event) {
					switch (translatedEventHead(event.translated).type)
					{
					case "item/permission":
						auto permission = translatedEventAs!ItemPermissionEvent(event.translated);
						assert(permission.item_id == "call");
						stages ~= permission.stage;
						break;
					case "item/result":
						results ~= translatedEventAs!ItemResultEvent(event.translated);
						break;
					default:
						break;
					}
				};
				auto permissions = cast(PermissionPromptSession) route;
				permissions.onPreToolUse = (ToolPermissionRequest) {
					policyCalls++;
					return ToolCallRuling(tc.policyAllow ? ToolCallDecision.allow : ToolCallDecision.ask);
				};
				permissions.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation) {
					prompts ~= prompt.toolUseId;
					return decision;
				};
				permissions.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
			}
			return true;
		};

		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		void replayPendingTool()
		{
			assertAgyAttach(f, routedId);
			feedAgyRouteUpdate(f, routedId,
				`{"sessionUpdate":"tool_call","toolCallId":"call","name":"read_file","status":"pending"}`);
			f.reply();
		}
		if (!tc.grandchild)
		{
			completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
			assert(discovered == [depthChild]);
			assert((route is null) == tc.knownUnattached);
			if (!tc.knownUnattached)
				replayPendingTool();
		}
		void sendPermission(bool compound)
		{
			auto id = compound ? 90 : 91;
			auto sid = compound ? depthRoot : routedId;
			auto call = compound ? routedId ~ ":call" : "call";
			auto option = compound ? "root" : "child";
			f.conn.feed(format(
				`{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{"sessionId":"%s","toolCall":{"toolCallId":"%s","name":"read_file"},"options":[{"optionId":"%s-allow","kind":"allow_once"},{"optionId":"%s-deny","kind":"reject_once"}]}}`,
				id, sid, call, option, option));
			socketManager.loop();
		}

		sendPermission(tc.rootFirst);
		if (tc.grandchild)
		{
			assert(discovered == [depthChild, depthGrandchild] && route !is null);
			replayPendingTool();
		}
		if (tc.knownUnattached)
		{
			assert(discovered == [depthChild, depthChild] && route !is null);
			replayPendingTool();
		}
		if (tc.both && !tc.late)
			sendPermission(!tc.rootFirst);
		assert(policyCalls == 1, tc.name);
		assert(prompts == (tc.policyAllow ? null : ["call"]), tc.name);

		if (tc.exit)
		{
			int[] routeExits;
			route.onExit = (int status) { routeExits ~= status; };
			f.conn.disconnect("test transport loss");
			socketManager.loop();
			assert(withdrawn == ["call"] && routeExits.length == 1 && f.exits.length == 1);
			assert(stages == [ItemPermissionStage.asked], tc.name);
			f.assertLeaseFree();
			continue;
		}

		if (tc.rejectDecision)
		{
			decision.reject(new Exception("child decision rejected"));
			socketManager.loop();
			auto diagnostics = f.published("cydo/task_diagnostic");
			assert(diagnostics.length == 1 && f.exits.length == 1);
			auto failure = translatedEventAs!TaskDiagnosticEvent(diagnostics[0].translated);
			assert(failure.body == "child decision rejected");
			assert(stages == [ItemPermissionStage.asked] && withdrawn.length == 0);
			f.assertLeaseFree();
			continue;
		}
		if (tc.interrupt)
			f.session.interrupt();
		else if (!tc.policyAllow)
			decision.fulfill(tc.deny ? `{"behavior":"deny"}` : `{"behavior":"allow"}`);
		if (tc.interruptAfterDecision)
			onNextTick(socketManager, {
				assert(stages == [ItemPermissionStage.asked, ItemPermissionStage.answered]);
				f.session.interrupt();
			});
		socketManager.loop();
		if (tc.late)
			sendPermission(!tc.rootFirst);
		assert(policyCalls == 1 && prompts == (tc.policyAllow ? null : ["call"]), tc.name);
		assert(withdrawn == (tc.interrupt ? ["call"] : null), tc.name);
		foreach (compound; [tc.rootFirst, !tc.rootFirst][0 .. (tc.both ? 2 : 1)])
		{
			auto outcome = agyPermissionReply(f.conn, compound ? 90 : 91).outcome;
			if (tc.interrupt)
				assert(outcome.outcome == "cancelled", tc.name);
			else
				assert(outcome.outcome == "selected" &&
					outcome.optionId == (compound ? "root" : "child") ~ (tc.deny ? "-deny" : "-allow"), tc.name);
		}
		const failed = tc.deny || tc.interrupt;
		if (tc.interrupt)
			feedAgyRouteUpdate(f, routedId,
				`{"sessionUpdate":"tool_call_update","toolCallId":"call","status":"failed"}`);
		feedAgyRouteUpdate(f, routedId, format(
			`{"sessionUpdate":"tool_call_update","toolCallId":"call","status":"%s","rawOutput":"tool result"}`,
			failed ? "failed" : "completed"));
		assert(results.length == (tc.interrupt ? 2 : 1), tc.name);
		assert(results[$ - 1].item_id == "call" && results[$ - 1].is_error == failed
			&& results[$ - 1].content.json == `"tool result"`, tc.name);
		if (tc.policyAllow)
			assert(stages.length == 0, tc.name);
		else if (tc.interrupt)
			assert(stages == [ItemPermissionStage.asked], tc.name);
		else
			assert(stages == [ItemPermissionStage.asked, ItemPermissionStage.answered,
				ItemPermissionStage.accepted], tc.name);
		replyAgyRoutePrompt(f);
		assert(f.session.alive && f.published("cydo/task_diagnostic").length == 0, tc.name);
		f.session.end(EndMode.finishTurn);
		f.finish();
	}
}

@("Antigravity drains child output on process reap without opening new permission prompts")
unittest
{
	foreach (attachedBeforeReap; [true, false])
	{
		auto dir = TestDir("agy-route-reap-drain");
		auto f = new AgyLifecycleFixture(dir.path, exitOnRetire: false);
		scope (exit) f.assertWritesComplete();
		restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
		f.start();
		auto owner = cast(AgySession) f.session;
		TranslatedEvent[] childEvents;
		string[] prompts, withdrawn;
		int[] exits;
		AgentSession child;
		owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
			child = owner.attachResource(edge);
			child.onOutput = (TranslatedEvent event) { childEvents ~= event; };
			child.onExit = (int status) { exits ~= status; };
			auto permissions = cast(PermissionPromptSession) child;
			permissions.onToolPermissionRequest = (PermissionPrompt prompt, PermissionEscalation) {
				prompts ~= prompt.toolUseId;
				return new Promise!string;
			};
			permissions.onToolPermissionRequestWithdrawn = (string id) { withdrawn ~= id; };
			return true;
		};
		socketManager.loop();
		f.reply(toJson(AcpSessionResult(depthRoot)));
		startAgyRoutePrompt(f);
		completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
		assertAgyAttach(f, depthChild);
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call","toolCallId":"running","name":"read_file","status":"in_progress"}`);
		if (attachedBeforeReap)
			f.reply();

		void requestPermission(int id, string sid, string call)
		{
			f.conn.feed(format(
				`{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{"sessionId":"%s","toolCall":{"toolCallId":"%s","name":"read_file"},"options":[{"optionId":"allow","kind":"allow_once"}]}}`,
				id, sid, call));
			socketManager.loop();
		}
		requestPermission(90, depthChild, "pending");
		assert(prompts == ["pending"]);
		f.reapBeforeExit();
		socketManager.loop();
		assert(child.inputClosed && exits.length == 0 && f.exits.length == 0);
		assert(withdrawn == ["pending"]);
		auto writes = f.conn.sent.length;
		requestPermission(91, depthChild, "direct");
		requestPermission(92, depthRoot, depthChild ~ ":compound");
		assert(prompts == ["pending"] && f.conn.sent.length == writes);

		if (!attachedBeforeReap)
			f.reply();
		childEvents = null;
		f.update(depthChild);
		feedAgyRouteUpdate(f, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"running","status":"completed","rawOutput":"drained result"}`);
		assert(agyEventKinds(childEvents) == ["started:text", "delta", "completed", "result"]);
		assert(translatedEventAs!ItemDeltaEvent(childEvents[1].translated).content == "old reply");
		auto result = translatedEventAs!ItemResultEvent(childEvents[3].translated);
		assert(result.item_id == "running" && result.content.json == `"drained result"`);
		replyAgyRoutePrompt(f);
		assert(exits.length == 0 && f.published("cydo/task_diagnostic").length == 0);
		f.confirmExit(0);
		socketManager.loop();
		assert(exits == [0] && f.exits == [0]);
		f.assertLeaseFree();
	}
}

version (unittest)
{
	import cydo.agent.session : NativeRunOutcome, NativeRunView, NativeRunWatch;

	private enum agyRunning = NativeRunView(true);
	private enum agySettled = NativeRunView(false, NativeRunOutcome.completed);

	private final class AgySubagentRunFixture
	{
		AgyLifecycleFixture acp;
		NativeRunHost host;
		NativeRunView[][string] views;
		TranslatedEvent[][string] events;
		AgySubagentRoute[string] routes;

		this(string path, bool withSibling = false)
		{
			import cydo.agent.drivers.agy_subagents_test : addAgyDepthSiblingFixture;

			acp = new AgyLifecycleFixture(path);
			restoreAgyDepthFixture(acp.launch.nativeHistoryProfile.root);
			if (withSibling)
				addAgyDepthSiblingFixture(acp.launch.nativeHistoryProfile.root);
			acp.start();
			auto owner = cast(AgySession) acp.session;
			host = owner.resourceRunHost;
			assert(host !is null, "Antigravity owner must expose a native run host");
			bool attach(ref ResourceDiscovery edge)
			{
				auto id = edge.resource.id;
				auto watch = host.watch(id, (NativeRunView view) { views[id] ~= view; });
				assert(watch !is null && views.get(id, null) == [agyRunning],
					"The first watch registered in discovery must synchronously see running");
				auto route = owner.attachResource(edge);
				assert(route !is null && route.resourceRunHost is null);
				routes[id] = cast(AgySubagentRoute) route;
				events[id] = null;
				route.onResourceDiscovered = &attach;
				route.onOutput = (TranslatedEvent event) { events[id] ~= event; };
				return true;
			}
			owner.onResourceDiscovered = &attach;
			socketManager.loop();
			acp.reply(toJson(AcpSessionResult(depthRoot)));
			startAgyRoutePrompt(acp);
		}

		void spawn(string parent, string child, string call)
		{
			beginAttach(parent, child, call);
			acp.reply();
			assert(views[child] == [agyRunning]);
		}

		void beginAttach(string parent, string child, string call)
		{
			completeAgySpawn(acp, parent, call, "tool_call_update");
			assertAgyAttach(acp, child);
		}

		void assertHealthy()
		{
			assert(acp.session.alive && !acp.server.protocolBroken);
			assert(acp.published("cydo/task_diagnostic").length == 0);
		}

		void startCommand(string id, string route = depthChild)
		{
			feedAgyRouteUpdate(acp, route, format(
				`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"run_command","status":"in_progress"}`, id));
		}

		void failCommand(string id, bool full, string route = depthChild)
		{
			feedAgyRouteUpdate(acp, route, format(
				`{"sessionUpdate":"tool_call_update","toolCallId":"%s","status":"failed"%s}`, id,
				full ? `,"rawOutput":{"exit_code":-1}` : ""));
		}

		void attachFromHistory(string child)
		{
			import std.algorithm : filter;
			import std.range : front;

			auto edges = scanAgySubagentTree(acp.launch.nativeHistoryProfile.root, depthRoot);
			auto edge = edges.filter!(edge => edge.descriptor.conversationId == child).front;
			auto route = acp.session.attachResource(edgeDiscovery(edge, depthRoot));
			assert(route !is null);
			route.onOutput = (TranslatedEvent event) { events[child] ~= event; };
			assertAgyAttach(acp, child);
			acp.reply();
			acp.update(child);
			host.watch(child, (NativeRunView view) { views[child] ~= view; });
			assert(views[child] == [agyRunning]);
		}

		void killWithManageTool(string parent, string child, bool completedCall = false)
		{
			import std.array : replace;
			import std.file : readText, write;

			auto path = buildPath(acp.launch.nativeHistoryProfile.root, "brain", parent,
				".system_generated", "subagents", child ~ ".json");
			auto descriptor = readText(path);
			auto killedDescriptor = descriptor.replace("SUBAGENT_STATE_ALIVE", "SUBAGENT_STATE_KILLED");
			assert(descriptor != killedDescriptor);
			write(path, killedDescriptor);
			if (completedCall)
			{
				feedAgyRouteUpdate(acp, parent,
					`{"sessionUpdate":"tool_call","toolCallId":"manage","name":"manage_subagents","status":"completed"}`);
				return;
			}
			feedAgyRouteUpdate(acp, parent,
				`{"sessionUpdate":"tool_call","toolCallId":"manage","name":"manage_subagents","status":"in_progress"}`);
			assert(views[child][$ - 1] == agyRunning);
			feedAgyRouteUpdate(acp, parent,
				`{"sessionUpdate":"tool_call_update","toolCallId":"manage","status":"completed"}`);
		}

		void assertInterruptedStream(string child, size_t since)
		{
			import std.algorithm : canFind, find;

			auto stream = events[child][since .. $];
			auto opening = stream.find!(event => translatedEventHead(event.translated).type == "item/started");
			assert(opening.length >= 4);
			auto start = translatedEventHead(opening[0].translated);
			auto delta = translatedEventHead(opening[1].translated);
			assert(start.item_type == "text" && start.item_id.length);
			assert(delta.type == "item/delta" && delta.item_id == start.item_id);
			assert(opening[2 .. $ - 1].canFind!((event) {
				auto completion = translatedEventHead(event.translated);
				return completion.type == "item/completed" && completion.item_id == start.item_id;
			}));
			auto result = translatedEventAs!TurnResultEvent(opening[$ - 1].translated);
			assert(result.type == "turn/result" && result.subtype == "interrupted");
		}

		void interruptChild()
		{
			bool accepted;
			host.interruptThread(depthChild).then(() { accepted = true; },
				(Exception error) { assert(false, error.msg); }).ignoreResult();
			socketManager.loop();
			assert(accepted);
		}

		void close()
		{
			acp.session.end(EndMode.finishTurn);
			acp.finish();
		}
	}
}

@("Antigravity publishes running at discovery and settles descendants on the root prompt reply")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	foreach (stopReason; ["end_turn", "cancelled", "error"])
	{
		auto dir = TestDir("agy-runs-root-reply");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		auto prompt = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
		f.spawn(depthRoot, depthChild, depthChildCall);
		f.spawn(depthChild, depthGrandchild, depthGrandchildCall);
		if (stopReason == "error")
		{
			f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"root prompt failed"}}`,
				toJson(prompt.id)));
			socketManager.loop();
		}
		else
			replyAgyRoutePrompt(f.acp, stopReason);
		auto settled = stopReason == "error" ? NativeRunView(false, NativeRunOutcome.failed) : agySettled;
		foreach (child; [depthChild, depthGrandchild])
			assert(f.views[child] == [agyRunning, settled], stopReason);
		f.close();
	}
}

@("Antigravity interrupts the requested subagent subtree and leaves its sibling running")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;

	auto dir = TestDir("agy-runs-interrupt-subtree");
	auto f = new AgySubagentRunFixture(dir.path, withSibling: true);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.spawn(depthChild, depthGrandchild, depthGrandchildCall);
	f.spawn(depthRoot, parallelB, "7cef8737-6eb6-49c6-bb61-77b2b23252b6");
	size_t[string] beforeStream;
	foreach (child; [depthChild, depthGrandchild, parallelB])
	{
		beforeStream[child] = f.events.get(child, null).length;
		f.acp.update(child);
	}

	auto writes = f.acp.conn.sent.length;
	f.interruptChild();
	assert(f.acp.conn.sent.length == writes + 1);
	auto cancel = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
	assert(cancel.method == "session/cancel" && cancel.isNotification);
	assert(toJson(cancel.params) == format(`{"sessionId":"%s"}`, depthChild));
	foreach (child; [depthChild, depthGrandchild])
	{
		assert(f.views[child] == [agyRunning, agySettled]);
		f.assertInterruptedStream(child, beforeStream[child]);
	}
	assert(f.views[parallelB] == [agyRunning]);
	foreach (event; f.events[parallelB])
		assert(translatedEventHead(event.translated).type != "turn/result");
	replyAgyRoutePrompt(f.acp);
	f.close();
}

@("Antigravity settles killed subagents on manage_subagents completion and wakes them on live output")
unittest
{
	foreach (onRoute; [false, true])
	{
		auto dir = TestDir("agy-runs-manage");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.spawn(depthRoot, depthChild, depthChildCall);
		f.spawn(depthChild, depthGrandchild, depthGrandchildCall);
		auto parent = onRoute ? depthChild : depthRoot;
		auto killed = onRoute ? depthGrandchild : depthChild;
		f.startCommand("command", killed);
		auto beforeText = f.events[killed].length;
		f.acp.update(killed);
		auto text = f.events[killed][beforeText .. $];
		assert(agyEventKinds(text)[$ - 2 .. $] == ["started:text", "delta"]);
		auto textId = translatedEventHead(text[$ - 2].translated).item_id;
		auto since = f.events[killed].length;
		f.killWithManageTool(parent, killed);
		assert(f.views[killed] == [agyRunning, agySettled]);
		assert(f.views[depthGrandchild] == [agyRunning, agySettled]);
		auto settlement = f.events[killed][since .. $];
		assert(agyEventKinds(settlement) == ["completed", "stop", "turn/result"]);
		assert(translatedEventHead(settlement[0].translated).item_id == textId);
		assert(translatedEventAs!TurnResultEvent(settlement[$ - 1].translated).subtype == "interrupted");
		auto beforeTerminal = f.events[killed].length;
		f.failCommand("command", true, killed);
		auto terminal = f.events[killed][beforeTerminal .. $];
		assert(agyEventKinds(terminal) == ["completed", "result"]);
		foreach (event; terminal)
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
		assert(f.views[killed] == [agyRunning, agySettled]);
		f.assertHealthy();
		if (onRoute)
			assert(f.views[depthChild] == [agyRunning]);
		feedAgyRouteUpdate(f.acp, killed, `{"sessionUpdate":"usage_update","used":50,"size":1000}`);
		assert(f.views[killed] == [agyRunning, agySettled]);
		f.acp.update(killed);
		assert(f.views[killed] == [agyRunning, agySettled, agyRunning]);
		replyAgyRoutePrompt(f.acp);
		f.close();
	}
}

@("Antigravity publishes a manager wake with its child kill already settled")
unittest
{
	auto dir = TestDir("agy-runs-manage-wake");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.spawn(depthChild, depthGrandchild, depthGrandchildCall);
	f.interruptChild();
	f.acp.update(depthGrandchild);
	assert(f.views[depthChild][$ - 1] == agySettled);
	assert(f.views[depthGrandchild][$ - 1] == agyRunning);

	bool woke;
	auto managerWatch = f.host.watch(depthChild, (NativeRunView view) {
		if (view.running)
		{
			woke = true;
			auto childWatch = f.host.watch(depthGrandchild, (NativeRunView childView) {
				assert(childView == agySettled);
			});
			assert(childWatch !is null);
			childWatch.cancel();
		}
	});
	assert(managerWatch !is null);
	f.killWithManageTool(depthChild, depthGrandchild, completedCall: true);
	assert(woke && f.views[depthGrandchild][$ - 1] == agySettled);
	replyAgyRoutePrompt(f.acp);
	f.assertHealthy();
	f.close();
}

@("Antigravity publishes failed and hostGone when the owner exits with a running subagent")
unittest
{
	auto dir = TestDir("agy-runs-exit");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.acp.confirmExit(3);
	socketManager.loop();
	assert(f.views[depthChild] == [agyRunning, NativeRunView(false, NativeRunOutcome.failed, true)]);
	assert(f.acp.exits == [3]);
	f.acp.assertLeaseFree();
}

@("Antigravity late terminal updates leave a settled subagent idle")
unittest
{
	foreach (timing; ["idle", "during next prompt", "after next prompt"])
	{
		auto dir = TestDir("agy-runs-late-terminal");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.spawn(depthRoot, depthChild, depthChildCall);
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"tool_call","toolCallId":"daemon","name":"run_command","status":"in_progress"}`);
		replyAgyRoutePrompt(f.acp);
		assert(f.views[depthChild] == [agyRunning, agySettled]);
		if (timing != "idle")
			startAgyRoutePrompt(f.acp);
		if (timing == "after next prompt")
			replyAgyRoutePrompt(f.acp);
		auto beforeCompletion = f.events[depthChild].length;
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"daemon","status":"completed","rawOutput":{"exit_code":0}}`);
		assert(f.views[depthChild] == [agyRunning, agySettled]);
		auto completion = f.events[depthChild][beforeCompletion .. $];
		assert(completion.length == 2);
		foreach (event; completion)
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
		auto last = f.events[depthChild][$ - 1];
		assert(last.turnActivity == TranslatedEvent.TurnActivity.notification);
		auto result = translatedEventAs!ItemResultEvent(last.translated);
		assert(result.type == "item/result" && result.item_id == "daemon" && !result.is_error);
		assert(f.acp.session.alive && !f.acp.server.protocolBroken);
		assert(f.acp.published("cydo/task_diagnostic").length == 0);
		if (timing == "during next prompt")
			replyAgyRoutePrompt(f.acp);
		f.close();
	}
}

@("Antigravity admits a subagent's bare and full 7bb cancellation updates after child interrupt")
unittest
{
	// Cover the split pair and pairs delivered entirely after root settlement.
	foreach (timing; ["split", "idle", "next prompt"])
	{
		auto dir = TestDir("agy-runs-child-7bb");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.spawn(depthRoot, depthChild, depthChildCall);
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"tool_call","toolCallId":"pending","name":"run_command","status":"in_progress"}`);
		f.interruptChild();
		if (timing != "split")
			replyAgyRoutePrompt(f.acp);
		if (timing == "next prompt")
			startAgyRoutePrompt(f.acp);
		auto beforeBare = f.events[depthChild].length;
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"pending","status":"failed"}`);
		auto bare = f.events[depthChild][beforeBare .. $];
		assert(bare.length == 2, timing);
		foreach (event; bare)
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification, timing);
		assert(f.views[depthChild] == [agyRunning, agySettled], timing);
		if (timing == "split")
			replyAgyRoutePrompt(f.acp);
		auto beforeFull = f.events[depthChild].length;
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"tool_call_update","toolCallId":"pending","status":"failed","rawOutput":{"exit_code":-1}}`);
		assert(f.events[depthChild].length == beforeFull + 1, timing);
		auto last = f.events[depthChild][$ - 1];
		assert(last.turnActivity == TranslatedEvent.TurnActivity.notification, timing);
		auto result = translatedEventAs!ItemResultEvent(last.translated);
		assert(result.type == "item/result" && result.item_id == "pending" && result.is_error, timing);
		assert(result.tool_result.json == `{"exitCode":-1}`, timing);
		assert(f.views[depthChild] == [agyRunning, agySettled], timing);
		assert(f.acp.session.alive && !f.acp.server.protocolBroken, timing);
		assert(f.acp.published("cydo/task_diagnostic").length == 0, timing);
		if (timing == "next prompt")
			replyAgyRoutePrompt(f.acp);
		f.close();
	}
}

@("Antigravity rejects child interrupt after owner input closes")
unittest
{
	auto dir = TestDir("agy-runs-interrupt-closed");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.acp.session.end(EndMode.finishTurn);
	assert(f.acp.session.inputClosed);
	auto writes = f.acp.conn.sent.length;
	bool rejected;
	f.host.interruptThread(depthChild).then(
		() { assert(false, "Child interrupt unexpectedly succeeded"); },
		(Exception error) { rejected = true; }).ignoreResult();
	socketManager.loop();
	assert(rejected && f.acp.conn.sent.length == writes);
	assert(f.views[depthChild] == [agyRunning]);
	replyAgyRoutePrompt(f.acp);
	f.acp.finish();
}

@("Antigravity mode metadata leaves a settled subagent idle during an outstanding root prompt")
unittest
{
	auto dir = TestDir("agy-runs-mode-metadata");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.interruptChild();
	auto eventCount = f.events[depthChild].length;
	feedAgyRouteUpdate(f.acp, depthChild,
		`{"sessionUpdate":"current_mode_update","currentModeId":"fast"}`);
	assert(f.events[depthChild].length == eventCount);
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	replyAgyRoutePrompt(f.acp);
	f.close();
}

@("Antigravity settles a live-discovered sibling while a history-attached child is running")
unittest
{
	foreach (interrupt; [true, false])
	{
		auto dir = TestDir("agy-runs-history-sibling");
		auto f = new AgySubagentRunFixture(dir.path, withSibling: true);
		scope (exit) f.acp.assertWritesComplete();
		f.attachFromHistory(parallelB);
		f.spawn(depthRoot, depthChild, depthChildCall);
		auto historyEventCount = f.events[parallelB].length;
		auto beforeStream = f.events.get(depthChild, null).length;
		f.acp.update(depthChild);
		if (interrupt)
			f.interruptChild();
		else
			f.killWithManageTool(depthRoot, depthChild);
		assert(f.views[depthChild] == [agyRunning, agySettled]);
		f.assertInterruptedStream(depthChild, beforeStream);
		assert(f.views[parallelB] == [agyRunning]);
		assert(f.events[parallelB].length == historyEventCount);
		replyAgyRoutePrompt(f.acp);
		assert(f.views[parallelB] == [agyRunning, agySettled]);
		f.close();
	}
}

@("Antigravity rejects synchronous sibling interrupt from a root settlement watcher")
unittest
{
	auto dir = TestDir("agy-runs-settlement-watcher");
	auto f = new AgySubagentRunFixture(dir.path, withSibling: true);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.spawn(depthRoot, parallelB, "7cef8737-6eb6-49c6-bb61-77b2b23252b6");
	size_t rejected;
	void watchSibling(string child, string sibling)
	{
		auto watch = f.host.watch(child, (NativeRunView view) {
			if (view == agySettled)
			{
				auto snapshot = f.host.watch(sibling, (NativeRunView siblingView) {
					assert(siblingView == agySettled);
				});
				snapshot.cancel();
				f.host.interruptThread(sibling).then(
					() { assert(false, "Sibling interrupt unexpectedly succeeded"); },
					(Exception error) { ++rejected; }).ignoreResult();
			}
		});
		assert(watch !is null);
	}
	watchSibling(depthChild, parallelB);
	watchSibling(parallelB, depthChild);
	auto writes = f.acp.conn.sent.length;
	replyAgyRoutePrompt(f.acp);
	assert(rejected == 2 && f.acp.conn.sent.length == writes);
	foreach (child; [depthChild, parallelB])
		assert(f.views[child] == [agyRunning, agySettled]);
	f.close();
}

@("Antigravity delivers wake and synchronous interrupt to both watchers in order")
unittest
{
	auto dir = TestDir("agy-runs-wake-watcher");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.interruptChild();
	NativeRunView[][2] observed;
	bool interruptRequested, accepted;
	NativeRunWatch watch(size_t observer)
	{
		return f.host.watch(depthChild, (NativeRunView view) {
			observed[observer] ~= view;
			if (view.running && !interruptRequested)
			{
				interruptRequested = true;
				f.host.interruptThread(depthChild).then(() { accepted = true; },
					(Exception error) { assert(false, error.msg); }).ignoreResult();
			}
		});
	}
	assert(watch(0) !is null && watch(1) !is null);

	auto beforeStream = f.events.get(depthChild, null).length;
	f.acp.update(depthChild);
	assert(accepted);
	foreach (views; observed)
		assert(views == [agySettled, agyRunning, agySettled]);
	f.assertInterruptedStream(depthChild, beforeStream);
	replyAgyRoutePrompt(f.acp);
	f.close();
}

@("Antigravity wakes a loaded idle subagent for each new activity kind")
unittest
{
	foreach (kind; ["agent_message_chunk", "agent_thought_chunk", "tool_call", "user_message_chunk"])
	{
		auto dir = TestDir("agy-route-wake-kind");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.spawn(depthRoot, depthChild, depthChildCall);
		f.interruptChild();
		auto before = f.events[depthChild].length;
		if (kind == "tool_call")
			f.startCommand("new");
		else
			feedAgyRouteUpdate(f.acp, depthChild, format(
				`{"sessionUpdate":"%s","content":{"type":"text","text":"new work"}}`, kind));
		assert(f.views[depthChild] == [agyRunning, agySettled, agyRunning], kind);
		auto events = f.events[depthChild][before .. $];
		assert(events.length > 0, kind);
		foreach (event; events)
			assert(event.turnActivity != TranslatedEvent.TurnActivity.notification, kind);
		f.assertHealthy();
		replyAgyRoutePrompt(f.acp);
		f.close();
	}
}

@("Antigravity tool updates and metadata leave a loaded settled subagent idle")
unittest
{
	auto dir = TestDir("agy-route-update-kind");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	foreach (id; ["complete", "paired", "full"])
		f.startCommand(id);
	f.interruptChild();

	foreach (index, update; [
		`{"sessionUpdate":"tool_call_update","toolCallId":"complete","status":"in_progress"}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"complete","status":"completed"}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"paired","status":"failed"}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"paired","status":"failed","rawOutput":{"exit_code":-1}}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"full","status":"failed","rawOutput":{"exit_code":-1}}`,
		`{"sessionUpdate":"session_info_update"}`,
		`{"sessionUpdate":"config_option_update"}`,
		`{"sessionUpdate":"available_commands_update","availableCommands":[]}`,
		`{"sessionUpdate":"current_mode_update","currentModeId":"fast"}`,
		`{"sessionUpdate":"usage_update","used":50,"size":1000}`,
		`{"sessionUpdate":"future_update"}`,
	])
	{
		auto before = f.events[depthChild].length;
		feedAgyRouteUpdate(f.acp, depthChild, update);
		assert(f.views[depthChild] == [agyRunning, agySettled], update);
		auto events = f.events[depthChild][before .. $];
		// In-progress and metadata are silent, while terminal and unknown updates publish.
		auto expectedCounts = [0, 2, 2, 1, 2, 0, 0, 0, 0, 0, 1];
		assert(events.length == expectedCounts[index], update);
		foreach (event; events)
			assert(event.turnActivity == TranslatedEvent.TurnActivity.notification, update);
	}
	f.assertHealthy();
	replyAgyRoutePrompt(f.acp);
	f.close();
}

@("Antigravity completing a replayed tool after a cross-prompt attach leaves the child idle")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	auto dir = TestDir("agy-route-replayed-tool");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.beginAttach(depthRoot, depthChild, depthChildCall);
	auto load = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
	replyAgyRoutePrompt(f.acp);
	startAgyRoutePrompt(f.acp);
	f.startCommand("replayed");
	f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{}}`, toJson(load.id)));
	socketManager.loop();
	assert(f.events[depthChild].length == 0);
	feedAgyRouteUpdate(f.acp, depthChild,
		`{"sessionUpdate":"tool_call_update","toolCallId":"replayed","status":"completed"}`);
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	assert(agyEventKinds(f.events[depthChild]) == ["completed", "result"]);
	foreach (event; f.events[depthChild])
		assert(event.turnActivity == TranslatedEvent.TurnActivity.notification);
	f.assertHealthy();
	replyAgyRoutePrompt(f.acp);
	f.close();
}

@("Antigravity admits late failure pairs on the root and child after root interrupt")
unittest
{
	foreach (route; [depthRoot, depthChild])
	{
		foreach (timing; ["idle", "into next prompt", "out of next prompt"])
		{
			auto dir = TestDir("agy-root-cancel-late-pair");
			auto f = new AgySubagentRunFixture(dir.path);
			scope (exit) f.acp.assertWritesComplete();
			f.spawn(depthRoot, depthChild, depthChildCall);
			f.startCommand("late", route);
			f.acp.session.interrupt();
			replyAgyRoutePrompt(f.acp, "cancelled");
			auto before = route == depthRoot ? f.acp.events.length : f.events[route].length;
			if (timing == "out of next prompt")
				startAgyRoutePrompt(f.acp);
			f.failCommand("late", false, route);
			if (timing == "into next prompt")
				startAgyRoutePrompt(f.acp);
			if (timing == "out of next prompt")
				replyAgyRoutePrompt(f.acp);
			f.failCommand("late", true, route);
			f.assertHealthy();
			assert(f.views[depthChild] == [agyRunning, agySettled], timing);
			auto stream = route == depthRoot ? f.acp.events : f.events[route];
			TranslatedEvent[] updates;
			foreach (event; stream[before .. $])
			{
				auto head = translatedEventHead(event.translated);
				if (head.item_id == "late")
					updates ~= event;
			}
			assert(agyEventKinds(updates) == ["completed", "result", "result"], timing);
			assert(translatedEventAs!ItemResultEvent(updates[$ - 1].translated).tool_result.json ==
				`{"exitCode":-1}`, timing);
			if (timing == "into next prompt")
				replyAgyRoutePrompt(f.acp);
			f.close();
		}
	}
}

@("Antigravity child interrupt pairs failures for current and earlier commands")
unittest
{
	foreach (timing; ["same prompt", "after reply", "after another reply"])
	{
		auto dir = TestDir("agy-child-cancel-retained-command");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.spawn(depthRoot, depthChild, depthChildCall);
		f.spawn(depthChild, depthGrandchild, depthGrandchildCall);
		f.startCommand("daemon");
		replyAgyRoutePrompt(f.acp);
		startAgyRoutePrompt(f.acp);
		auto before = f.events[depthChild].length;
		f.acp.update(depthChild);
		f.acp.update(depthGrandchild);
		f.startCommand("current");
		f.interruptChild();
		auto afterInterrupt = f.events[depthChild].length;
		f.failCommand("daemon", false);
		f.failCommand("current", false);
		f.failCommand("current", true);
		if (timing != "same prompt")
			replyAgyRoutePrompt(f.acp);
		if (timing == "after another reply")
		{
			startAgyRoutePrompt(f.acp);
			replyAgyRoutePrompt(f.acp);
		}
		f.failCommand("daemon", true);
		f.assertHealthy();
		foreach (child; [depthChild, depthGrandchild])
			assert(f.views[child] == [agyRunning, agySettled, agyRunning, agySettled], timing);
		auto stream = f.events[depthChild][before .. $];
		assert(translatedEventAs!TurnResultEvent(f.events[depthChild][afterInterrupt - 1].translated)
			.subtype == "interrupted", timing);
		size_t turnResults;
		string[] fullResults;
		foreach (event; stream)
		{
			auto head = translatedEventHead(event.translated);
			if (head.type == "turn/result")
				++turnResults;
			if (head.type == "item/result")
			{
				auto result = translatedEventAs!ItemResultEvent(event.translated);
				if (result.tool_result.json == `{"exitCode":-1}`)
					fullResults ~= result.item_id;
			}
		}
		assert(turnResults == 1 && fullResults == ["current", "daemon"], timing);
		if (timing == "same prompt")
			replyAgyRoutePrompt(f.acp);
		f.close();
	}
}

version (unittest) private TranslatedEvent[] loadedAgyRouteHistory(AgySubagentRoute route)
{
	DriverHistory history;
	bool resolved;
	async({
		history = route.liveHistory();
		resolved = true;
	}).ignoreResult();
	socketManager.loop();
	assert(resolved);
	return history.events;
}

@("Antigravity preserves an owed interruption across a detached load and reattach")
unittest
{
	auto dir = TestDir("agy-runs-detached-load-owed");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.beginAttach(depthRoot, depthChild, depthChildCall);
	f.interruptChild();
	f.routes[depthChild].end(EndMode.finishTurn);

	auto edge = readAgySubagentEdges(f.acp.launch.nativeHistoryProfile.root, depthRoot)[0];
	auto route = cast(AgySubagentRoute) f.acp.session.attachResource(edgeDiscovery(edge, depthRoot));
	assert(route !is null);
	TranslatedEvent[] live;
	route.onOutput = (TranslatedEvent event) { live ~= event; };

	feedAgyRouteUpdate(f.acp, depthChild,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"old detached replay"}}`);
	f.acp.reply();
	assertAgyAttach(f.acp, depthChild);
	feedAgyRouteUpdate(f.acp, depthChild,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"fresh replay only"}}`);
	f.acp.reply();

	string[] transcript;
	foreach (event; loadedAgyRouteHistory(route))
	{
		auto head = translatedEventHead(event.translated);
		if (head.type == "item/delta")
			transcript ~= translatedEventAs!ItemDeltaEvent(event.translated).content;
		else if (head.type == "turn/result")
			transcript ~= "result=" ~ translatedEventAs!TurnResultEvent(event.translated).subtype;
	}
	assert(transcript == ["fresh replay only", "result=interrupted"], toJson(transcript));
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	replyAgyRoutePrompt(f.acp);
	assert(live.length == 0 && f.events[depthChild].length == 0);
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	f.assertHealthy();
	f.close();
}

@("Antigravity loading children place the actual settlement after all replay")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	foreach (cause; ["interrupt", "kill", "root reply", "root error", "interrupt then root reply"])
	{
		auto dir = TestDir("agy-settle-during-attach");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		auto prompt = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
		f.beginAttach(depthRoot, depthChild, depthChildCall);
		f.acp.update(depthChild);
		switch (cause)
		{
		case "interrupt":
			f.interruptChild();
			break;
		case "interrupt then root reply":
			f.interruptChild();
			assert(f.views[depthChild] == [agyRunning, agySettled]);
			replyAgyRoutePrompt(f.acp);
			break;
		case "kill":
			f.killWithManageTool(depthRoot, depthChild);
			break;
		case "root reply":
			replyAgyRoutePrompt(f.acp);
			break;
		case "root error":
			f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"root failed"}}`,
				toJson(prompt.id)));
			socketManager.loop();
			break;
		default:
			assert(0);
		}
		auto settled = cause == "root error" ? NativeRunView(false, NativeRunOutcome.failed) : agySettled;
		assert(f.views[depthChild] == [agyRunning, settled], cause);
		feedAgyRouteUpdate(f.acp, depthChild,
			`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"last replay chunk"}}`);
		assert(f.events[depthChild].length == 0, cause);
		f.acp.reply();

		auto history = loadedAgyRouteHistory(f.routes[depthChild]);
		auto kinds = agyEventKinds(history);
		assert(kinds.length >= 7 && kinds[0] == "started:user_message", cause);
		assert(kinds[$ - 6 .. $] == ["started:text", "delta", "delta", "completed", "stop", "turn/result"], cause);
		assert(translatedEventHead(history[$ - 3].translated).item_id ==
			translatedEventHead(history[$ - 6].translated).item_id, cause);
		import std.algorithm : canFind, count;
		assert(history[$ - 4].translated.canFind("last replay chunk"), cause);
		assert(kinds.count("turn/result") == 1, cause);
		auto result = translatedEventAs!TurnResultEvent(history[$ - 1].translated);
		auto expected = cause == "root error" ? "error" : cause == "root reply" ? "success" : "interrupted";
		assert(result.subtype == expected, cause);
		if (cause == "interrupt" || cause == "kill")
			replyAgyRoutePrompt(f.acp);
		assert(f.events[depthChild].length == 0, cause);
		f.assertHealthy();
		f.close();
	}
}

@("Antigravity loading a running route leaves its only result for live settlement")
unittest
{
	import std.algorithm : canFind;
	auto dir = TestDir("agy-load-running");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.beginAttach(depthRoot, depthChild, depthChildCall);
	f.acp.update(depthChild);
	f.acp.reply();
	assert(f.views[depthChild] == [agyRunning]);
	auto prefix = agyEventKinds(loadedAgyRouteHistory(f.routes[depthChild]));
	assert(prefix[$ - 4 .. $] == ["started:text", "delta", "completed", "stop"]);
	assert(!prefix.canFind("turn/result"));
	assert(f.events[depthChild].length == 0);
	replyAgyRoutePrompt(f.acp);
	assert(agyEventKinds(f.events[depthChild]) == ["turn/result"]);
	assert(translatedEventAs!TurnResultEvent(f.events[depthChild][0].translated).subtype == "success");
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	f.assertHealthy();
	f.close();
}

@("Antigravity idle resumed owners close historical child replay with success")
unittest
{
	import std.algorithm : count;
	auto dir = TestDir("agy-historical-child-result");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(depthRoot);
	AgySubagentRoute child;
	f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
		if (edge.resource.id == depthChild)
			child = cast(AgySubagentRoute) f.session.attachResource(edge);
		return true;
	};
	socketManager.loop();
	f.reply();
	assert(child !is null);
	assertAgyAttach(f, depthChild);
	f.update(depthChild);
	f.reply();
	auto history = loadedAgyRouteHistory(child);
	assert(agyEventKinds(history).count("turn/result") == 1);
	auto result = translatedEventAs!TurnResultEvent(history[$ - 1].translated);
	assert(result.type == "turn/result" && result.subtype == "success");
	assert(f.session.alive && !f.server.protocolBroken && f.published("cydo/task_diagnostic").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

version (unittest)
{
	private void replayAgyChildUserMessage(AgyLifecycleFixture f, string text)
	{
		feedAgyRouteUpdate(f, depthChild, format(
			`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":%s}}`, toJson(text)));
	}

	private void assertAgyChildResult(TranslatedEvent[] stream, string outcome)
	{
		import std.algorithm : count;
		auto kinds = agyEventKinds(stream);
		assert(kinds.count("turn/result") == 1 && kinds[$ - 1] == "turn/result");
		assert(translatedEventAs!TurnResultEvent(stream[$ - 1].translated).subtype == outcome);
	}
}

@("Antigravity replayed user messages preserve the actual result of a running child")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import std.algorithm : canFind;

	foreach (timing; ["before user message", "after user message", "after load"])
	{
		foreach (cause; ["interrupt", "kill", "root reply", "root error"])
		{
			if (timing == "after load" && cause != "root reply")
				continue;
			auto dir = TestDir("agy-replay-user-boundary");
			auto f = new AgySubagentRunFixture(dir.path);
			scope (exit) f.acp.assertWritesComplete();
			auto prompt = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
			f.beginAttach(depthRoot, depthChild, depthChildCall);
			void settle()
			{
				switch (cause)
				{
				case "interrupt": f.interruptChild(); break;
				case "kill": f.killWithManageTool(depthRoot, depthChild); break;
				case "root reply": replyAgyRoutePrompt(f.acp); break;
				case "root error":
					f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"root failed"}}`,
						toJson(prompt.id)));
					socketManager.loop();
					break;
				default: assert(0);
				}
			}

			f.acp.update(depthChild);
			if (timing == "before user message")
				settle();
			replayAgyChildUserMessage(f.acp, "mid-run delivery");
			if (timing == "after user message")
				settle();
			f.acp.update(depthChild);
			assert(f.events[depthChild].length == 0);
			f.acp.reply();

			auto history = loadedAgyRouteHistory(f.routes[depthChild]);
			auto kinds = agyEventKinds(history);
			auto replay = ["started:text", "delta", "completed", "stop", "started:user_message",
				"started:text", "delta", "completed", "stop"];
			auto running = timing == "after load";
			if (!running)
				replay ~= "turn/result";
			assert(kinds.length >= replay.length && kinds[$ - replay.length .. $] == replay, timing ~ ": " ~ cause);
			auto first = history[$ - replay.length .. $];
			assert(translatedEventHead(first[0].translated).item_id == translatedEventHead(first[2].translated).item_id);
			assert(translatedEventAs!ItemStartedEvent(first[4].translated).text == "mid-run delivery");
			assert(f.events[depthChild].length == 0);
			if (running)
			{
				assert(!kinds.canFind("turn/result"));
				assert(f.views[depthChild] == [agyRunning]);
				settle();
				assert(agyEventKinds(f.events[depthChild]) == ["turn/result"]);
			}
			else
			{
				if (cause == "interrupt" || cause == "kill")
					replyAgyRoutePrompt(f.acp);
				assert(f.events[depthChild].length == 0);
			}
			auto outcome = cause == "root error" ? "error" : cause == "root reply" ? "success" : "interrupted";
			assertAgyChildResult(history ~ f.events[depthChild], outcome);
			f.assertHealthy();
			f.close();
		}
	}
}

@("Antigravity publishes both actual child outcomes when a new root prompt overlaps its load")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;

	auto dir = TestDir("agy-next-root-prompt-during-load");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.beginAttach(depthRoot, depthChild, depthChildCall);
	auto load = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
	f.acp.update(depthChild);
	replyAgyRoutePrompt(f.acp, "cancelled");
	assert(f.views[depthChild] == [agyRunning, agySettled]);

	startAgyRoutePrompt(f.acp);
	replayAgyChildUserMessage(f.acp, "second root prompt");
	f.acp.update(depthChild);
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	assert(f.events[depthChild].length == 0);
	f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{}}`, toJson(load.id)));
	socketManager.loop();
	auto history = loadedAgyRouteHistory(f.routes[depthChild]);
	auto suffix = ["started:user_message", "started:text", "delta", "completed", "stop", "turn/result"];
	assert(agyEventKinds(history)[$ - suffix.length .. $] == suffix);
	assert(translatedEventAs!ItemStartedEvent(history[$ - suffix.length].translated).text == "second root prompt");
	assertAgyChildResult(history, "interrupted");
	assert(f.events[depthChild].length == 0);

	f.acp.update(depthChild);
	assert(f.views[depthChild] == [agyRunning, agySettled, agyRunning]);
	assert(agyEventKinds(f.events[depthChild]) == ["started:text", "delta"]);
	replyAgyRoutePrompt(f.acp);
	assert(f.views[depthChild] == [agyRunning, agySettled, agyRunning, agySettled]);
	assertAgyChildResult(f.events[depthChild], "success");
	f.assertHealthy();
	f.close();
}

@("Antigravity preserves interruption from watches before route attachment")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import cydo.foundation.json : SerializedObject;
	import std.algorithm : count;

	foreach (mode; ["pre-existing", "initial push", "refused discovery"])
	{
		foreach (nested; [false, true])
		{
			if (nested && mode == "refused discovery")
				continue;
			auto dir = TestDir("agy-watch-before-attach");
			auto f = new AgySubagentRunFixture(dir.path);
			scope (exit) f.acp.assertWritesComplete();
			if (nested)
				f.spawn(depthRoot, depthChild, depthChildCall);
			auto parent = nested ? depthChild : depthRoot;
			auto child = nested ? depthGrandchild : depthChild;
			auto call = nested ? depthGrandchildCall : depthChildCall;
			AgentSession source = f.acp.session;
			if (nested)
				source = f.routes[depthChild];
			NativeRunView[] seen;
			bool accepted;
			void watch()
			{
				auto subscription = f.host.watch(child, (NativeRunView view) {
					seen ~= view;
					if (view.running)
						f.host.interruptThread(child).then(() { accepted = true; },
							(Exception error) { assert(false, error.msg); }).ignoreResult();
				});
				assert(subscription !is null);
			}

			AgySubagentRoute route;
			TranslatedEvent[] live;
			size_t writesAtDiscovery;
			int discoveries;
			void attach(ref ResourceDiscovery edge)
			{
				route = cast(AgySubagentRoute) f.acp.session.attachResource(edge);
				assert(route !is null);
				route.onOutput = (TranslatedEvent event) { live ~= event; };
				if (mode == "refused discovery")
					route.onPreToolUse = (ToolPermissionRequest) => ToolCallRuling(ToolCallDecision.allow);
			}

			source.onResourceDiscovered = (ref ResourceDiscovery edge) {
				assert(edge.resource.id == child);
				if (++discoveries == 1)
				{
					if (mode == "initial push")
						watch();
					writesAtDiscovery = f.acp.conn.sent.length;
					if (mode == "refused discovery")
						return false;
				}
				attach(edge);
				return true;
			};
			if (mode != "initial push")
				watch();
			completeAgySpawn(f.acp, parent, call, "tool_call_update");
			auto expected = mode == "initial push" ? [agyRunning, agySettled] : [NativeRunView.init, agyRunning, agySettled];
			assert(accepted && seen == expected && discoveries == 1, mode);
			size_t[] cancels;
			foreach (i, line; f.acp.conn.sent)
			{
				auto packet = jsonParse!(SerializedObject!(immutable char))(line);
				if ("method" !in packet || packet["method"].deserializeTo!string() != "session/cancel")
					continue;
				auto cancel = packet.deserializeTo!JsonRpcRequest();
				assert(cancel.isNotification && toJson(cancel.params) == format(`{"sessionId":"%s"}`, child));
				cancels ~= i;
			}
			assert(cancels.length == 1, mode);
			if (mode == "pre-existing")
				assert(cancels[0] + 1 == writesAtDiscovery);

			if (mode == "refused discovery")
			{
				assert(route is null);
				f.acp.conn.feed(format(
					`{"jsonrpc":"2.0","id":90,"method":"session/request_permission","params":{"sessionId":"%s","toolCall":{"toolCallId":"%s:call","name":"read_file"},"options":[{"optionId":"allow","kind":"allow_once"}]}}`,
					depthRoot, child));
				socketManager.loop();
				assert(discoveries == 2);
			}
			assert(route !is null);
			string loadId;
			foreach (i, line; f.acp.conn.sent)
			{
				auto packet = jsonParse!(SerializedObject!(immutable char))(line);
				if ("method" !in packet || packet["method"].deserializeTo!string() != "session/load")
					continue;
				auto request = packet.deserializeTo!JsonRpcRequest();
				if (request.params.deserializeTo!AcpSessionLoadParams().sessionId == child)
				{
					assert(loadId is null);
					assert(cancels[0] < i, mode);
					loadId = toJson(request.id);
				}
			}
			assert(loadId !is null, mode);
			f.acp.update(child);
			f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{}}`, loadId));
			socketManager.loop();
			f.assertHealthy();
			assertAgyChildResult(loadedAgyRouteHistory(route), "interrupted");
			replyAgyRoutePrompt(f.acp);
			assert(seen == expected && live.length == 0);
			assert(f.acp.methods.count("session/cancel") == 1);
			f.assertHealthy();
			f.close();
		}
	}
}

version (unittest) private void assertAgyNestedSpawnInterrupted(bool manageKill)
{
	import std.algorithm : count;
	import std.array : replace;
	import std.file : readText, write;

	auto dir = TestDir("agy-parent-watch-interrupts-nested-spawn");
	auto f = new AgySubagentRunFixture(dir.path);
	scope (exit) f.acp.assertWritesComplete();
	f.spawn(depthRoot, depthChild, depthChildCall);
	f.interruptChild();
	assert(f.views[depthChild] == [agyRunning, agySettled]);
	auto parentStart = f.views[depthChild].length;
	auto methodStart = f.acp.methods.length;
	bool triggered, accepted;
	NativeRunView[] seen;
	f.host.watch(depthGrandchild, (NativeRunView view) { seen ~= view; });
	f.host.watch(depthChild, (NativeRunView view) {
		if (view.running)
		{
			assert(!triggered);
			triggered = true;
			if (manageKill)
			{
				auto path = buildPath(f.acp.launch.nativeHistoryProfile.root, "brain", depthRoot,
					".system_generated", "subagents", depthChild ~ ".json");
				auto original = readText(path);
				auto killed = original.replace("SUBAGENT_STATE_ALIVE", "SUBAGENT_STATE_KILLED");
				assert(killed != original);
				write(path, killed);
				// Deliver the root tool update synchronously inside the run watch.
				enum update = `{"sessionUpdate":"tool_call","toolCallId":"manage","name":"manage_subagents","status":"completed"}`;
				auto parsed = jsonParse!AcpSessionUpdate(update);
				(cast(AgySession) f.acp.session).handleSessionUpdate(parsed, update);
				accepted = true;
			}
			else
				f.host.interruptThread(depthChild).then(() { accepted = true; },
					(Exception error) { assert(false, error.msg); }).ignoreResult();
		}
	});
	AgySubagentRoute grandchild;
	TranslatedEvent[] live;
	f.routes[depthChild].onResourceDiscovered = (ref ResourceDiscovery edge) {
		assert(edge.parentId == depthChild && edge.resource.id == depthGrandchild);
		assert(grandchild is null);
		grandchild = cast(AgySubagentRoute) f.acp.session.attachResource(edge);
		assert(grandchild !is null);
		grandchild.onOutput = (TranslatedEvent event) { live ~= event; };
		return true;
	};
	// ACP can announce this tool as one completed tool_call. As a new tool
	// it wakes its previously settled parent and announces a child at once.
	completeAgySpawn(f.acp, depthChild, depthGrandchildCall, "tool_call");
	assert(triggered && accepted);
	assert(f.views[depthChild][parentStart .. $] == [agyRunning, agySettled]);
	assert(f.acp.methods[methodStart .. $].count("session/cancel") == (manageKill ? 0 : 1));
	auto expected = [NativeRunView.init, agyRunning, agySettled];
	assert(seen == expected, "The parent settled without settling the grandchild spawned by the same update");
	assert(grandchild !is null);
	assertAgyAttach(f.acp, depthGrandchild);
	f.acp.update(depthGrandchild);
	f.acp.reply();
	assertAgyChildResult(loadedAgyRouteHistory(grandchild), "interrupted");
	assert(live.length == 0);
	replyAgyRoutePrompt(f.acp);
	assert(seen == expected && live.length == 0);
	f.assertHealthy();
	f.close();
}

@("Antigravity interrupts a nested spawn when the waking parent is interrupted by its watch")
unittest
{
	assertAgyNestedSpawnInterrupted(false);
}

@("Antigravity interrupts a nested spawn when the waking parent is killed by a reentrant root tool update")
unittest
{
	assertAgyNestedSpawnInterrupted(true);
}

@("Antigravity idle resumed owners close each finished turn in child replay")
unittest
{
	import std.algorithm : count;
	auto dir = TestDir("agy-historical-child-result");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(depthRoot);
	AgySubagentRoute child;
	f.session.onResourceDiscovered = (ref ResourceDiscovery edge) {
		if (edge.resource.id == depthChild)
			child = cast(AgySubagentRoute) f.session.attachResource(edge);
		return true;
	};
	socketManager.loop();
	f.reply();
	assert(child !is null);
	assertAgyAttach(f, depthChild);
	f.update(depthChild);
	replayAgyChildUserMessage(f, "next historical turn");
	f.update(depthChild);
	f.reply();
	auto history = loadedAgyRouteHistory(child);
	auto kinds = agyEventKinds(history);
	auto suffix = ["turn/result", "started:user_message", "started:text", "delta", "completed", "stop", "turn/result"];
	assert(kinds.count("turn/result") == 2 && kinds[$ - suffix.length .. $] == suffix);
	assert(translatedEventAs!TurnResultEvent(history[$ - suffix.length].translated).subtype == "success");
	auto result = translatedEventAs!TurnResultEvent(history[$ - 1].translated);
	assert(result.type == "turn/result" && result.subtype == "success");
	assert(f.session.alive && !f.server.protocolBroken && f.published("cydo/task_diagnostic").length == 0);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity keeps root and child command results independent across a cancelled child load")
unittest
{
	import ae.utils.jsonrpc : JsonRpcRequest;
	import std.algorithm : count;

	foreach (beforeLoad; [false, true])
	{
		auto dir = TestDir("agy-cancel-shared-tool-id");
		auto f = new AgySubagentRunFixture(dir.path);
		scope (exit) f.acp.assertWritesComplete();
		f.startCommand("same", depthRoot);
		f.beginAttach(depthRoot, depthChild, depthChildCall);
		auto load = jsonParse!JsonRpcRequest(f.acp.conn.sent[$ - 1]);
		f.acp.update(depthChild);
		f.interruptChild();
		f.startCommand("same");
		f.failCommand("same", false);
		f.failCommand("same", false, depthRoot);
		replyAgyRoutePrompt(f.acp);
		startAgyRoutePrompt(f.acp);
		f.failCommand("same", true, depthRoot);
		if (beforeLoad)
			f.failCommand("same", true);
		f.acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{}}`, toJson(load.id)));
		socketManager.loop();
		if (!beforeLoad)
			f.failCommand("same", true);
		auto history = loadedAgyRouteHistory(f.routes[depthChild]);
		assertAgyChildResult(history, "interrupted");
		assert(agyEventKinds(history ~ f.events[depthChild]).count("result") == 2);
		assert(f.views[depthChild] == [agyRunning, agySettled]);
		replyAgyRoutePrompt(f.acp);
		assert(f.views[depthChild] == [agyRunning, agySettled]);
		assert(agyEventKinds(f.events[depthChild]).count("turn/result") == 0);
		f.assertHealthy();
		f.close();
	}
}

@("Antigravity registers routes during bound opening and serializes their loads")
unittest
{
	auto dir = TestDir("agy-owner-route-admission");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	restoreAgyDepthFixture(f.launch.nativeHistoryProfile.root);
	f.start(effort: "high");
	auto owner = cast(AgySession) f.session;
	socketManager.loop();
	f.reply(toJson(AcpSessionResult(depthRoot)));
	assert(f.methods[$ - 1] == "session/set_config_option");
	assert(owner.admitsSubagentRoute && !owner.canLoadSubagent);
	f.reply(`{"configOptions":[]}`);
	assert(owner.admitsSubagentRoute && owner.canLoadSubagent);
	startAgyRoutePrompt(f);
	owner.onResourceDiscovered = (ref ResourceDiscovery edge) {
		assert(owner.attachResource(edge) !is null);
		return true;
	};
	completeAgySpawn(f, depthRoot, depthChildCall, "tool_call_update");
	assertAgyAttach(f, depthChild);
	assert(owner.admitsSubagentRoute && !owner.canLoadSubagent);
	f.reply();
	assert(owner.admitsSubagentRoute && owner.canLoadSubagent);
	f.session.end(EndMode.finishTurn);
	replyAgyRoutePrompt(f);
	assert(!owner.admitsSubagentRoute && !owner.canLoadSubagent);
	f.finish();
	assert(f.server.inputClosed && !owner.admitsSubagentRoute && !owner.canLoadSubagent);
}

@("Antigravity signals model eligibility only after a steerable prompt completes")
unittest
{
	foreach (steer; [false, true])
	{
		auto dir = TestDir("agy-model-eligibility");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		bindAgy(f);
		int ready;
		f.session.onModelChangeReady = () { ++ready; };
		assert(f.session.modelChangeReady);

		sendAgy(f, "Run a turn").ignoreResult();
		socketManager.loop();
		assert(ready == 0 && !f.session.modelChangeReady);

		f.update("X");
		assert(f.session.inputState == InputState.ready);
		assert(ready == 0 && !f.session.modelChangeReady);
		if (steer)
		{
			sendAgy(f, "Steer the turn").ignoreResult();
			socketManager.loop();
			assert(ready == 0 && !f.session.modelChangeReady);
		}
		f.replyTo(2, agyEndTurn);
		if (steer)
		{
			assert(ready == 0 && !f.session.modelChangeReady);
			f.replyTo(3, agyEndTurn);
		}
		assert(ready == 1 && f.session.modelChangeReady);
		f.session.end(EndMode.finishTurn);
		f.finish();
		assert(ready == 1 && !f.session.modelChangeReady);
	}
}

@("Antigravity model eligibility waits for an opened and persisted session")
unittest
{
	foreach (resume; [null, "R"])
	{
		auto dir = TestDir("agy-model-startup");
		auto f = new AgyLifecycleFixture(dir.path);
		scope (exit) f.assertWritesComplete();
		f.start(resume, effort: "high");
		int ready;
		f.session.onModelChangeReady = () { ++ready; };
		assert(!f.session.modelChangeReady);
		socketManager.loop();
		assert(!f.session.modelChangeReady && ready == 0);
		f.reply(`{"sessionId":"` ~ (resume is null ? "X" : resume) ~ `"}`);
		assert(f.methods[$ - 1] == "session/set_config_option");
		assert(!f.session.modelChangeReady && ready == 0);
		f.reply(`{"configOptions":[]}`);
		assert(f.session.modelChangeReady && ready == 1);
		f.session.end(EndMode.finishTurn);
		f.finish();
		assert(!f.session.modelChangeReady && ready == 1);
	}
}

@("Antigravity records native prompt usage with uncached input and inclusive output")
unittest
{
	import cydo.foundation.json : SerializedObject;

	auto dir = TestDir("agy-token-usage");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	TokenUsageObservation[] observations;
	f.agent.onTokenUsage((observation) { observations ~= observation; });
	f.start();
	socketManager.loop();
	enum model = "gemini-4-neon";
	f.reply(`{"sessionId":"X","configOptions":[{"id":"model","currentValue":"` ~ model ~ `"}]}`);

	foreach (i, captured; [import("usage-history/agy-nonzero-cache-reply.json"),
		import("usage-history/agy-nonzero-thought-reply.json")])
	{
		auto reply = jsonParse!(SerializedObject!(immutable char))(captured);
		sendAgy(f, "measure token usage").ignoreResult();
		socketManager.loop();
		assert(f.methods[$ - 1] == "session/prompt");
		f.reply(reply["result"].toJson());
		assert(observations.length == i + 1);
	}

	sendAgy(f, "reply without usage").ignoreResult();
	socketManager.loop();
	assert(f.methods[$ - 1] == "session/prompt");
	f.reply(`{"stopReason":"end_turn"}`);
	assert(observations == [
		TokenUsageObservation.delta(model, TokenCounts(6, 4, 0, 2, 0)),
		TokenUsageObservation.delta(model, TokenCounts(6, 4, 0, 5, 3)),
	]);
	f.session.end(EndMode.finishTurn);
	f.finish();
}

@("Antigravity records no usage from one-shot and history-fork workers")
unittest
{
	auto dir = TestDir("agy-token-usage-workers");
	auto f = new AgyLifecycleFixture(dir.path);
	scope (exit) f.assertWritesComplete();
	bool recordedUsage;
	f.agent.onTokenUsage((_) { recordedUsage = true; });

	bool completed;
	f.agent.completeOneShot("test", "", f.launch, f.launch.workDir).then(
		(string) { completed = true; },
		(Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	f.reply(`{"sessionId":"R"}`, f.oneShotConn);
	f.reply(`{"stopReason":"end_turn","usage":{"inputTokens":6,"outputTokens":2}}`, f.oneShotConn);
	socketManager.loop();
	assert(completed && f.methods(f.oneShotConn) == ["session/new", "session/prompt"]);

	string forked;
	f.agent.coldForkHistory("source", HistoryBoundary("through:step-7", HistoryBoundaryKind.agent_turn),
		f.launch).then((string id) { forked = id; },
		(Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	f.reply(`{"sessionId":"forked"}`, f.forkConn);
	assert(forked == "forked");
	assert(!recordedUsage);
}
