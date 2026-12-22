module cydo.workflow.history.operations;

import std.typecons : Nullable;

import cydo.foundation.json : JSONOptional, JSONPartial, isOwnedJson;
import cydo.agent.contract : Agent;
import cydo.agent.drivers.codex.history : CodexHistoryMode;
import cydo.domain.tasks.model : TaskData;
import cydo.domain.tasks.history_operations : HistoryOperation, NativeSessionState;
import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, CompactOperation, CompactionMechanism, HistoryOperationKinds, HistoryOperationMechanism, HistoryOperations;
import cydo.runtime.config : AgentDriver;
import cydo.agent.contract : HistoryAccess;

Nullable!CompactionMechanism compactionMechanism(AgentDriver driver)
{
	final switch (driver)
	{
	case AgentDriver.claude: return Nullable!CompactionMechanism(CompactionMechanism.claude_command);
	case AgentDriver.codex: return Nullable!CompactionMechanism(CompactionMechanism.codex_native);
	case AgentDriver.pi: return Nullable!CompactionMechanism(CompactionMechanism.pi_native);
	case AgentDriver.copilot: return Nullable!CompactionMechanism(CompactionMechanism.copilot_native);
	case AgentDriver.agy:
	case AgentDriver.opencode: return Nullable!CompactionMechanism.init;
	}
}

bool compactionAcceptsInstructions(CompactionMechanism mechanism)
{
	final switch (mechanism)
	{
	case CompactionMechanism.claude_command:
	case CompactionMechanism.pi_native:
	case CompactionMechanism.copilot_native:
		return true;
	case CompactionMechanism.codex_native:
		return false;
	}
}

enum UnjournaledHistoryRecovery { historyRows, none }

/// Whether history loading can reconstruct accepted prompts missing from the native journal.
/// Only Claude supports this recovery.
UnjournaledHistoryRecovery unjournaledHistoryRecovery(AgentDriver driver)
{
	final switch (driver)
	{
	case AgentDriver.claude:
		return UnjournaledHistoryRecovery.historyRows;
	case AgentDriver.copilot:
	case AgentDriver.codex:
	case AgentDriver.pi:
	case AgentDriver.agy:
	case AgentDriver.opencode:
		return UnjournaledHistoryRecovery.none;
	}
}

bool supportsMessageEditing(Agent agent)
{
	return agent.supportsJsonlMessageEditing && supportsRawEventEditing(agent);
}

bool supportsRawEventEditing(Agent agent)
{
	final switch (agent.driver)
	{
	case AgentDriver.claude:
		return HistoryAccess.driverServingHistory(agent) is null;
	case AgentDriver.copilot:
	case AgentDriver.codex:
	case AgentDriver.pi:
	case AgentDriver.agy:
	case AgentDriver.opencode:
		return false;
	}
}

ubyte servedNativeHistoryMode(ref TaskData task)
{
	auto history = &task.history();
	return history.isLoaded && history.isDriverServed ? history.historyMode : 0;
}

string nativeHistoryReadinessRefusal(AgentDriver driver, NativeSessionState session,
	ubyte historyMode, HistoryOperation operation) pure
{
	const busy = session == NativeSessionState.liveBusy || session == NativeSessionState.liveSubtreeBusy;
	if (operation == HistoryOperation.fork)
	{
		if (driver == AgentDriver.opencode && session == NativeSessionState.liveBusy)
			return "Wait for the OpenCode session to become idle before forking";
		if ((driver == AgentDriver.copilot || driver == AgentDriver.codex || driver == AgentDriver.agy) && busy)
			return "Wait for the session to become idle before forking";
	}
	else
	{
		if (driver == AgentDriver.opencode && busy)
			return "Undo needs the OpenCode session and its subagents idle";
		if (driver == AgentDriver.codex && historyMode == CodexHistoryMode.legacy)
			return "Undo needs a Codex thread with indexed history";
	}
	return null;
}

/// `historyMode` is what the driver said of the history it served, 0 when it
/// served none (a file-backed history, or a conversation that began in this
/// session).
HistoryOperations selectHistoryOperations(AgentDriver driver,
	NativeSessionState session, ubyte historyMode)
{
	HistoryOperations result;
	const busy = session == NativeSessionState.liveBusy || session == NativeSessionState.liveSubtreeBusy;
	final switch (driver)
	{
	case AgentDriver.claude:
		result.fork.user = HistoryOperationMechanism.jsonl;
		result.fork.agent_turn = HistoryOperationMechanism.jsonl;
		result.undo.user = HistoryOperationMechanism.jsonl;
		result.undo.agent_turn = HistoryOperationMechanism.jsonl;
		result.undo.provisional_user = HistoryOperationMechanism.jsonl;
		// rewind_conversation accepts an assistant target only mid-turn,
		// after a tool result, so undoing a response while keeping its
		// prompt stays on the JSONL mechanism.
		if (session == NativeSessionState.liveReady)
			result.undo.user = HistoryOperationMechanism.claude_native;
		result.undo.first_user = busy
			? HistoryOperationMechanism.none : result.undo.user;
		result.fork.first_user = result.fork.user;
		return result;

	case AgentDriver.copilot:
		// The standalone import cell (session-import.spec.ts:551) sends on both
		// sides of a first-prompt cut and verifies each model reply.
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.fork))
			result.fork = HistoryOperationKinds(HistoryOperationMechanism.copilot_native,
				HistoryOperationMechanism.copilot_native, HistoryOperationMechanism.none,
				HistoryOperationMechanism.copilot_native);
		result.undo = HistoryOperationKinds(HistoryOperationMechanism.copilot_native,
			HistoryOperationMechanism.copilot_native, HistoryOperationMechanism.none,
			HistoryOperationMechanism.copilot_native);
		return result;

	case AgentDriver.pi:
		return result;

	case AgentDriver.opencode:
		enum native = HistoryOperationMechanism.opencode_native;
		enum kinds = HistoryOperationKinds(native, native, HistoryOperationMechanism.none, native);
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.fork))
			result.fork = kinds;
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.undo))
			result.undo = kinds;
		return result;

	case AgentDriver.agy:
		// Antigravity forks whole user turns on a separate worker.
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.fork))
		{
			result.fork.user = HistoryOperationMechanism.agy_native;
			result.fork.agent_turn = HistoryOperationMechanism.agy_native;
		}
		result.undo.user = HistoryOperationMechanism.agy_native;
		return result;

	case AgentDriver.codex:
		// Codex forks before a user turn or through an agent turn. A running
		// turn blocks forks, while undo stops it before reverting.
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.fork))
		{
			result.fork.user = HistoryOperationMechanism.codex_native;
			result.fork.agent_turn = HistoryOperationMechanism.codex_native;
		}
		// Codex reverts only the threads it keeps a history index of.
		if (!nativeHistoryReadinessRefusal(driver, session, historyMode, HistoryOperation.undo))
			result.undo.user = HistoryOperationMechanism.codex_native;
		result.fork.first_user = HistoryOperationMechanism.none;
		result.undo.first_user = result.undo.user;
		return result;
	}
}

bool hasPersistedBoundaryOperations(AgentDriver driver)
{
	auto operations = selectHistoryOperations(driver, NativeSessionState.dead, 0);
	foreach (kinds; [operations.fork, operations.undo])
		foreach (mechanism; kinds.tupleof)
			if (mechanism == HistoryOperationMechanism.jsonl)
				return true;
	return false;
}

/// The fields that identify a user message and its optional history boundary.
@JSONPartial
package(cydo) struct HistoryBoundaryEvent
{
	string type;
	@JSONOptional string item_type;
	@JSONOptional string uuid;
	@JSONOptional string item_id;
	@JSONOptional bool is_meta;
	@JSONOptional bool is_synthetic;
	@JSONOptional bool is_sidechain;
	@JSONOptional bool pending;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool ends_root_turn;
	@JSONOptional HistoryBoundary history_boundary;
	@JSONOptional bool native_uuid_ambiguous;
	@JSONOptional bool isCompactSummary;

	bool isConversationUser() const
	{
		return type == "item/started" && item_type == "user_message"
			&& !is_meta && !is_synthetic && !is_sidechain && !pending && parent_tool_use_id.length == 0;
	}
}

static assert(isOwnedJson!HistoryBoundaryEvent);

/// `opensConversation`: no user message precedes `boundary`.
bool allowsOperation(const HistoryBoundary boundary, bool opensConversation,
	const HistoryOperations operations, HistoryOperation operation)
{
	return boundary.anchor.length > 0
		&& operationMechanism(boundary, opensConversation, operations, operation)
			!= HistoryOperationMechanism.none;
}

bool allowsFileRevert(const HistoryBoundary boundary)
{
	return boundary.kind != HistoryBoundaryKind.provisional_user
		&& boundary.checkpoint_uuid.length > 0;
}

HistoryOperationMechanism operationMechanism(const HistoryBoundary boundary,
	bool opensConversation, const HistoryOperations operations, HistoryOperation operation)
{
	auto kinds = operation == HistoryOperation.fork ? operations.fork : operations.undo;
	if (boundary.kind == HistoryBoundaryKind.user)
		return opensConversation ? kinds.first_user : kinds.user;
	if (boundary.kind == HistoryBoundaryKind.provisional_user)
		return kinds.provisional_user;
	return kinds.agent_turn;
}

@("History operation selection preserves existing driver behavior")
unittest
{
	import std.traits : EnumMembers;
	import std.format : format;

	alias Kinds = HistoryOperationKinds;
	alias Ops = HistoryOperations;
	alias Mechanism = HistoryOperationMechanism;
	enum none = Mechanism.none;
	enum jsonl = Mechanism.jsonl;
	enum codex = Mechanism.codex_native;
	enum claude = Mechanism.claude_native;

	// Expected results in dead, liveReady, and busy order.
	enum jsonlFork = Kinds(jsonl, jsonl, none, jsonl);
	enum codexFork = Kinds(codex, none, none, codex);
	enum codexUndo = Kinds(codex, codex, none, none);
	enum claudeInactive = Ops(jsonlFork, Kinds(jsonl, none, jsonl, jsonl));
	enum claudeExpected = [Ops(jsonlFork, Kinds(jsonl, jsonl, jsonl, jsonl)),
		Ops(jsonlFork, Kinds(claude, claude, jsonl, jsonl)), claudeInactive];
	enum copilot = Mechanism.copilot_native;
	enum copilotKinds = Kinds(copilot, copilot, none, copilot);
	enum copilotExpected = [Ops(copilotKinds, copilotKinds), Ops(copilotKinds, copilotKinds),
		Ops(Kinds.init, copilotKinds)];
	enum codexIndexedExpected = [Ops(codexFork, codexUndo),
		Ops(codexFork, codexUndo), Ops(Kinds.init, codexUndo)];
	enum codexLegacyExpected = [Ops(codexFork, Kinds.init),
		Ops(codexFork, Kinds.init), Ops.init];

	enum opencode = Mechanism.opencode_native;
	enum opencodeKinds = Kinds(opencode, opencode, none, opencode);

	foreach (session; [EnumMembers!NativeSessionState])
	{
		auto opencodeExpected = session == NativeSessionState.liveBusy ? Ops.init
			: session == NativeSessionState.liveSubtreeBusy ? Ops(opencodeKinds)
			: Ops(opencodeKinds, opencodeKinds);
		assert(selectHistoryOperations(AgentDriver.opencode, session, 0) == opencodeExpected);
		auto index = session == NativeSessionState.liveSubtreeBusy
			? NativeSessionState.liveBusy : session;
		foreach (mode; [ubyte(0), cast(ubyte) CodexHistoryMode.legacy,
			cast(ubyte) CodexHistoryMode.paginated])
		{
			auto codexExpected = mode == CodexHistoryMode.legacy
				? codexLegacyExpected[index] : codexIndexedExpected[index];
			foreach (driverIndex, driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot])
			{
				auto expected = [claudeExpected[index], codexExpected, copilotExpected[index]][driverIndex];
				auto actual = selectHistoryOperations(driver, session, mode);
				assert(actual == expected, format!"%s, %s, mode %s: expected %s, got %s"(
					driver, session, mode, expected, actual));
			}
		}
	}
}

unittest
{
	auto codex = selectHistoryOperations(AgentDriver.codex, NativeSessionState.dead,
		CodexHistoryMode.paginated);
	auto first = HistoryBoundary("before:first", HistoryBoundaryKind.user, "");
	assert(!allowsOperation(first, true, codex, HistoryOperation.fork),
		"Codex must refuse a fork at the first anchored user message");
	auto later = HistoryBoundary("before:later", HistoryBoundaryKind.user, "");
	assert(allowsOperation(later, false, codex, HistoryOperation.fork));

	foreach (session; [NativeSessionState.dead, NativeSessionState.liveReady,
		NativeSessionState.liveBusy])
	{
		auto forkable = session == NativeSessionState.liveBusy
			? HistoryOperationMechanism.none : HistoryOperationMechanism.codex_native;
		foreach (mode; [ubyte(0), ubyte(CodexHistoryMode.paginated)])
		{
			auto paginated = selectHistoryOperations(AgentDriver.codex, session, mode);
			assert(paginated.fork.user == forkable);
			assert(paginated.fork.first_user == HistoryOperationMechanism.none);
			assert(paginated.fork.agent_turn == forkable);
			assert(paginated.undo.user == HistoryOperationMechanism.codex_native);
			assert(paginated.undo.first_user == HistoryOperationMechanism.codex_native);
			assert(paginated.undo.agent_turn == HistoryOperationMechanism.none);
		}
		auto legacy = selectHistoryOperations(AgentDriver.codex, session,
			CodexHistoryMode.legacy);
		assert(legacy.fork.agent_turn == forkable);
		assert(legacy.fork.user == forkable);
		assert(legacy.fork.first_user == HistoryOperationMechanism.none);
		assert(legacy.undo == HistoryOperationKinds.init);
	}
	auto claude = selectHistoryOperations(AgentDriver.claude,
		NativeSessionState.dead, 0);
	assert(claude.fork.user == HistoryOperationMechanism.jsonl);
	assert(claude.undo.user == HistoryOperationMechanism.jsonl);
	assert(claude.undo.agent_turn == HistoryOperationMechanism.jsonl);
	auto claudeBusy = selectHistoryOperations(AgentDriver.claude,
		NativeSessionState.liveBusy, 0);
	assert(claudeBusy.undo.user == HistoryOperationMechanism.jsonl);
	auto claudeReady = selectHistoryOperations(AgentDriver.claude,
		NativeSessionState.liveReady, 0);
	assert(claudeReady.fork.user == HistoryOperationMechanism.jsonl);
	assert(claudeReady.undo.user == HistoryOperationMechanism.claude_native);
	assert(claudeReady.undo.agent_turn == HistoryOperationMechanism.jsonl);
	assert(claudeReady.undo.provisional_user == HistoryOperationMechanism.jsonl);
	assert(claudeReady.undo.first_user == HistoryOperationMechanism.claude_native);
	assert(claude.undo.first_user == HistoryOperationMechanism.jsonl);
	assert(claudeBusy.undo.first_user == HistoryOperationMechanism.none);
	assert(claude.fork.first_user == HistoryOperationMechanism.jsonl);
	auto opening = HistoryBoundary("first", HistoryBoundaryKind.user, "");
	assert(allowsOperation(opening, true, claude, HistoryOperation.undo));
	assert(allowsOperation(opening, false, claude, HistoryOperation.undo));
	assert(allowsOperation(opening, true, claudeReady, HistoryOperation.undo));
	auto provisional = HistoryBoundary("enqueue-4",
		HistoryBoundaryKind.provisional_user, "");
	assert(!allowsOperation(provisional, false, claude, HistoryOperation.fork),
		"provisional queue boundaries must not be forkable");
	assert(allowsOperation(provisional, false, claude, HistoryOperation.undo),
		"provisional queue boundaries must remain undoable");
	auto boundary = HistoryBoundary("through:t", HistoryBoundaryKind.agent_turn, "");
	assert(allowsOperation(boundary, false, codex, HistoryOperation.fork));
	assert(!allowsOperation(boundary, false, codex, HistoryOperation.undo));
	boundary = HistoryBoundary("before:t", HistoryBoundaryKind.user, "");
	assert(allowsOperation(boundary, false, codex, HistoryOperation.undo));
	assert(!allowsFileRevert(boundary));
	boundary.checkpoint_uuid = "checkpoint";
	assert(allowsFileRevert(boundary));
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;

	auto claude = new ClaudeCodeAgent();
	assert(supportsMessageEditing(claude));
	assert(supportsRawEventEditing(claude));

	auto copilot = new CopilotAgent();
	assert(!supportsMessageEditing(copilot));
	assert(!supportsRawEventEditing(copilot));

	auto codex = new CodexAgent();
	assert(!supportsMessageEditing(codex));
	assert(!supportsRawEventEditing(codex));
}

@("Only Claude recovers unjournaled prompts as history rows")
unittest
{
	alias Recovery = UnjournaledHistoryRecovery;
	assert(unjournaledHistoryRecovery(AgentDriver.claude) == Recovery.historyRows);
	assert(unjournaledHistoryRecovery(AgentDriver.codex) == Recovery.none);
	assert(unjournaledHistoryRecovery(AgentDriver.copilot) == Recovery.none);
	assert(unjournaledHistoryRecovery(AgentDriver.pi) == Recovery.none);
}

@("Pi history disables mutations and persisted boundaries in every session state")
unittest
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.agent.contract : ResourceLiveState;
	import cydo.protocol : TaskResourceKind;
	import std.traits : EnumMembers;

	foreach (state; [EnumMembers!NativeSessionState])
		assert(selectHistoryOperations(AgentDriver.pi, state, 0) == HistoryOperations.init);

	auto pi = new PiAgent;
	assert(!supportsMessageEditing(pi));
	assert(!supportsRawEventEditing(pi));
	assert(!pi.capabilities(TaskResourceKind.whole_session, ResourceLiveState.init).file_revert);
	assert(!hasPersistedBoundaryOperations(AgentDriver.pi));
}

unittest
{
	import cydo.foundation.json : toJson;
	import std.json : parseJSON;

	assert(compactionMechanism(AgentDriver.claude).get == CompactionMechanism.claude_command);
	assert(compactionMechanism(AgentDriver.codex).get == CompactionMechanism.codex_native);
	assert(compactionMechanism(AgentDriver.copilot).get == CompactionMechanism.copilot_native);
	assert(compactionMechanism(AgentDriver.pi).get == CompactionMechanism.pi_native);
	assert(compactionAcceptsInstructions(CompactionMechanism.claude_command));
	assert(compactionAcceptsInstructions(CompactionMechanism.pi_native));
	assert(compactionAcceptsInstructions(CompactionMechanism.copilot_native));
	assert(!compactionAcceptsInstructions(CompactionMechanism.codex_native));
	HistoryOperations operations;
	assert("compact" !in parseJSON(toJson(operations)).object);
	operations.compact = CompactOperation(compactionMechanism(AgentDriver.claude).get, true, true);
	assert(parseJSON(toJson(operations))["compact"] ==
		parseJSON(`{"mechanism":"claude_command","instructions":true,"ready":true}`));
}

unittest
{
	import std.traits : EnumMembers;

	foreach (state; [EnumMembers!NativeSessionState])
	{
		HistoryOperations expected;
		if (state == NativeSessionState.dead || state == NativeSessionState.liveReady)
		{
			expected.fork.user = HistoryOperationMechanism.agy_native;
			expected.fork.agent_turn = HistoryOperationMechanism.agy_native;
		}
		expected.undo.user = HistoryOperationMechanism.agy_native;
		assert(selectHistoryOperations(AgentDriver.agy, state, 0) == expected);
		assert((nativeHistoryReadinessRefusal(AgentDriver.agy, state, 0, HistoryOperation.fork) is null)
			== (expected.fork.user == HistoryOperationMechanism.agy_native));
		assert(nativeHistoryReadinessRefusal(AgentDriver.agy, state, 0, HistoryOperation.undo) is null);
	}
	assert(!hasPersistedBoundaryOperations(AgentDriver.agy));
}
