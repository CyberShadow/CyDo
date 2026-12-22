module cydo.server.history_operations_publisher;

import ae.net.asockets : onNextTick, socketManager;

import cydo.agent.contract : TaskHistoryResolution, TaskHistoryResolutionKind;
import cydo.agent.drivers.agy : AgySession;
import cydo.agent.drivers.claude : ClaudeCodeSession;
import cydo.agent.drivers.codex : CodexSession;
import cydo.agent.drivers.copilot : CopilotSession;
import cydo.agent.drivers.pi.session : PiSession;
import cydo.agent.session : AgentSession, NativeHistoryMutationSession;
import cydo.domain.tasks.history_operations : NativeSessionState;
import cydo.domain.tasks.model : TaskData, ownerTid;
import cydo.protocol : CompactOperation, CompactionMechanism, HistoryOperations, TaskResourceKind, TaskStatus;
import cydo.web.client_hub : ClientHub;
import cydo.workflow.history.operations : compactionAcceptsInstructions, compactionMechanism, selectHistoryOperations;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : LiveHistoryBinding, TaskAction, TaskSessionRunner;

package(cydo):

struct HistoryOperationsPublisherHost
{
	ClientHub clientHub;
	TaskSessionRunner delegate() taskSessionRunner;
	HistoryEventPipeline delegate() historyPipeline;
	TaskData* delegate(int tid) getTask;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	bool delegate(ref const TaskData task) effectivelyPaused;
	bool delegate() shuttingDown;
}

final class HistoryOperationsPublisher
{
	private HistoryOperationsPublisherHost host;
	private bool[int] pending;

	this(HistoryOperationsPublisherHost host)
	{
		this.host = host;
	}

	NativeSessionState nativeSessionState(int tid)
	{
		auto row = &task(tid);
		if (row.resource.kind == TaskResourceKind.codex_thread)
			return host.taskSessionRunner().taskAlive(ownerTid(*row, host.getTask))
				&& !row.isRunning(false) && host.taskSessionRunner().resourceSessionForTask(*row) !is null
				? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		auto runner = host.taskSessionRunner();
		if (row.resource.isVirtual && !runner.taskAlive(ownerTid(*row, host.getTask)))
			return NativeSessionState.dead;
		auto session = row.resource.isVirtual ? runner.resourceSessionForTask(*row) : runner.writableSession(tid);
		if (row.resource.isVirtual && session is null)
			return NativeSessionState.liveBusy;
		auto claude = cast(ClaudeCodeSession) session;
		if (claude !is null)
			return claude.canRewindConversation
				? NativeSessionState.liveReady
				: NativeSessionState.liveBusy;
		if (task(tid).nativeUndoBlocksDelivery
			|| host.taskSessionRunner().nativeHistorySourceOperationInProgress(tid))
			return NativeSessionState.liveBusy;
		if (auto native = cast(NativeHistoryMutationSession) session)
		{
			if (!native.nativeHistoryIdle)
				return NativeSessionState.liveBusy;
			return native.nativeHistoryTreeIdle
				? NativeSessionState.liveReady
				: NativeSessionState.liveSubtreeBusy;
		}
		return NativeSessionState.dead;
	}

	private CompactOperation liveCompactOperation(int tid, AgentSession session, const(LiveHistoryBinding)* binding)
	{
		auto canCompact = binding !is null && !binding.manualClaudeCompaction
			&& host.taskSessionRunner().canWrite(tid, session)
			&& !task(tid).paused && !task(tid).nativeUndoBlocksDelivery
			&& !host.taskSessionRunner().nativeHistorySourceOperationInProgress(tid);
		if (auto claude = cast(ClaudeCodeSession) session)
			return CompactOperation(CompactionMechanism.claude_command, true, canCompact && claude.idle);
		if (auto codex = cast(CodexSession) session)
			return CompactOperation(CompactionMechanism.codex_native, false, canCompact && codex.threadIdle);
		if (auto pi = cast(PiSession) session)
			return CompactOperation(CompactionMechanism.pi_native, true, canCompact && pi.idle);
		if (auto copilot = cast(CopilotSession) session)
			return CompactOperation(CompactionMechanism.copilot_native, true, canCompact && copilot.nativeHistoryIdle);
		return CompactOperation.init;
	}

	HistoryOperations forTask(int tid)
	{
		if (task(tid).status == TaskStatus.importable)
			return HistoryOperations.init;
		auto admission = host.taskSessionRunner().admitTask(task(tid));
		auto fork = admission.decide(TaskAction.fork);
		auto undo = admission.decide(TaskAction.undo);
		auto editMessage = admission.decide(TaskAction.edit_message);
		auto editRawEvent = admission.decide(TaskAction.edit_raw_event);
		auto runtime = admission.runtimeAgent;
		auto operations = runtime is null ? HistoryOperations.init : selectHistoryOperations(runtime.driver,
			nativeSessionState(tid), servedHistoryMode(tid));
		const paused = host.effectivelyPaused(task(tid));
		if (paused || !fork.admitted)
			operations.fork = operations.fork.init;
		if (paused || !undo.admitted)
			operations.undo = operations.undo.init;
		operations.edit_message = !paused && editMessage.admitted;
		operations.edit_raw_event = !paused && editRawEvent.admitted;
		auto session = host.taskSessionRunner().sessionForTask(tid);
		if (session !is null)
			operations.compact = liveCompactOperation(tid, session, host.taskSessionRunner().liveHistoryBinding(tid, session));
		else
		{
			auto configured = admission.displayAgent;
			if (configured !is null)
			{
				auto mechanism = compactionMechanism(configured.driver);
				if (!mechanism.isNull)
					operations.compact = CompactOperation(mechanism.get,
						compactionAcceptsInstructions(mechanism.get), false);
			}
		}
		if (auto codex = cast(CodexSession) session)
		{
			string turn;
			if (!codex.openNativeTurn(turn))
				operations.codex_undo_state = "unbound";
			else
				operations.codex_undo_state = turn.length ? "turn:" ~ turn : "idle";
		}
		if (paused)
			operations.compact.ready = false;
		return operations;
	}

	HistoryOperations forResolution(int tid, const ref TaskHistoryResolution resolution)
	{
		return resolution.kind == TaskHistoryResolutionKind.access
			? forTask(tid)
			: HistoryOperations.init;
	}

	/// Drivers, the runner and history loads can all signal in one transition.
	/// Read the matrix once those synchronous changes have finished.
	void schedule(int tid)
	{
		schedule(tid, false);
	}

	void scheduleUndoHistoryAppended(int tid)
	{
		schedule(tid, true);
	}

	private void schedule(int tid, bool undoHistoryAppended)
	{
		if (host.shuttingDown() || !host.clientHub.hasSubscribers(tid))
			return;
		if (auto scheduled = tid in pending)
		{
			*scheduled |= undoHistoryAppended;
			return;
		}
		pending[tid] = undoHistoryAppended;
		onNextTick(socketManager, () {
			auto appended = pending[tid];
			pending.remove(tid);
			publish(tid, appended);
		});
	}

	/// Publish Undo turn changes immediately so a preview taken while output
	/// is held still receives the transition when that same turn can be named again.
	void publishUndoTurnChange(int tid)
	{
		auto session = host.taskSessionRunner().sessionForTask(tid);
		publish(tid, cast(CopilotSession) session !is null || cast(AgySession) session !is null);
	}

	private void publish(int tid, bool undoHistoryAppended)
	{
		if (host.shuttingDown() || host.getTask(tid) is null || !host.clientHub.hasSubscribers(tid))
			return;
		auto resolution = task(tid).resource.isVirtual
			? host.historyPipeline().resolveResource(tid) : host.resolveTaskHistory(tid);
		if (!host.clientHub.hasSubscribers(tid))
			return;
		auto operations = forResolution(tid, resolution);
		host.clientHub.sendHistoryOperations(tid, operations, undoHistoryAppended);
	}

	/// What the driver said of the history it served for the task: 0 when
	/// it has served none.
	ubyte servedHistoryMode(int tid)
	{
		auto history = &task(tid).history();
		return history.isLoaded && history.isDriverServed ? history.historyMode : 0;
	}

	private ref TaskData task(int tid)
	{
		auto row = host.getTask(tid);
		assert(row !is null);
		return *row;
	}
}
