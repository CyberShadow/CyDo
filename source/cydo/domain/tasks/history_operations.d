module cydo.domain.tasks.history_operations;

import ae.utils.json : JSONOptional;

enum HistoryOperation { fork, undo }
enum HistoryOperationMechanism { none, jsonl, codex_native, claude_native }
/// Whether the task's agent session is live and, if so, ready for an
/// in-process history operation (no turn running or queued, and the agent
/// supports the operation).
enum NativeSessionState { dead, liveReady, liveBusy }

struct HistoryOperationKinds
{
	@JSONOptional HistoryOperationMechanism user;
	/// A user boundary on the conversation's first user message.
	@JSONOptional HistoryOperationMechanism first_user;
	@JSONOptional HistoryOperationMechanism provisional_user;
	@JSONOptional HistoryOperationMechanism agent_turn;
}

/// How the task's agent compacts its context on request.
enum CompactionMechanism { none, claude_command, codex_native, pi_native }

struct CompactOperation
{
	CompactionMechanism mechanism;
	@JSONOptional bool instructions;
	@JSONOptional bool ready;
}

struct HistoryOperations
{
	HistoryOperationKinds fork;
	HistoryOperationKinds undo;
	@JSONOptional bool edit_message;
	@JSONOptional bool edit_raw_event;
	/// The mapped Codex session's open-turn snapshot for Undo invalidation.
	@JSONOptional string codex_undo_state;
	@JSONOptional CompactOperation compact;
}
